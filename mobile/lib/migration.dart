import 'dart:async';
import 'dart:convert';

import 'package:sqlite3/sqlite3.dart';

import 'migration_db.dart';
import 'verification.dart';

export 'migration_db.dart';

/// Schema objects as `'table entry'` or `'index name'` to the SQL SQLite stored.
/// Indexes that SQLite makes for a constraint have no SQL and map to ''.
typedef Schema = Map<String, String>;

/// A table that a step creates, and what it must contain afterwards.
class NewTable {
  /// No rows.
  const NewTable.empty() : source = null, columns = const {}, added = const {};

  /// One row for each row of [source], with [columns] (source column to new
  /// column) copied exactly. [added] gives a condition for each other column.
  const NewTable.copiedFrom(
    String this.source,
    this.columns, {
    this.added = const {},
  });

  final String? source;
  final Map<String, String> columns;
  final Map<String, String> added;
}

/// How an existing table may change. Anything not declared must stay the same.
class TableChange {
  const TableChange({
    this.kept = const {},
    this.added = const {},
    this.unique = const [],
  });

  /// Old column to new column, for every old column. Values and their types are
  /// copied exactly; a row may not be lost, duplicated or altered.
  final Map<String, String> kept;

  /// New column to an SQL condition that must be true in every row.
  final Map<String, String> added;

  /// Columns that must be filled in and different in every row.
  final List<String> unique;
}

/// The work of one step. The `Null` return type means an `async`, `async*` or
/// `sync*` function cannot be one: it does not compile, and forced in through
/// `dynamic` it throws a [TypeError].
typedef MigrationStep = Null Function(MigrationDb db);

/// One schema step and its contract.
class Migration {
  const Migration({
    required this.from,
    required this.to,
    required this.apply,
    required this.schema,
    this.changes = const {},
    this.tables = const {},
    this.creates = const {},
  });

  final int from, to;

  final MigrationStep apply;

  /// The complete schema of version [to].
  final Schema schema;

  /// The schema objects this step may create, alter or remove. Removing a
  /// table is not supported.
  final Set<String> changes;

  /// Existing tables whose rows or columns change.
  final Map<String, TableChange> tables;

  /// Every table that [schema] has and the version before it does not.
  final Map<String, NewTable> creates;
}

/// Never edit or reorder a released step; only append.
///
/// The next step must give the full new `schema`, list every object it touches
/// in `changes`, give each table it creates a [NewTable], and give each table it
/// rewrites a [TableChange]: where each old column goes, what each new column
/// must contain and which columns are unique.
const List<Migration> diaryMigrations = [
  Migration(
    from: 0,
    to: 1,
    apply: _createEntry,
    // Also the schema of an unversioned diary, so those keep their table as is.
    schema: {
      'table entry':
          'CREATE TABLE entry (id INTEGER PRIMARY KEY, day TEXT NOT NULL, '
          'name TEXT NOT NULL, grams REAL, nutrients TEXT NOT NULL)',
    },
    changes: {'table entry'},
    creates: {'entry': NewTable.empty()},
  ),
  // Version 2 only adds columns and an index, so no existing value is
  // rewritten. The columns are empty in existing rows: nothing is guessed.
  Migration(
    from: 1,
    to: 2,
    apply: _addEntryDetails,
    schema: {
      'table entry':
          'CREATE TABLE entry (id INTEGER PRIMARY KEY, day TEXT NOT NULL, '
          'name TEXT NOT NULL, grams REAL, nutrients TEXT NOT NULL, '
          "meal TEXT NOT NULL DEFAULT 'unspecified', logged_at TEXT, "
          'utc_offset_min INTEGER, origin TEXT, serving_label TEXT, '
          'serving_qty REAL, serving_grams REAL, per_100g TEXT, '
          'food_source TEXT, food_source_id TEXT, food_dataset TEXT, '
          'food_release TEXT, food_name TEXT, original TEXT, '
          'created_at TEXT, updated_at TEXT, deleted_at TEXT)',
      'index entry_day':
          'CREATE INDEX entry_day ON entry (day) WHERE deleted_at IS NULL',
    },
    changes: {'table entry', 'index entry_day'},
    tables: {
      'entry': TableChange(
        kept: {
          'id': 'id',
          'day': 'day',
          'name': 'name',
          'grams': 'grams',
          'nutrients': 'nutrients',
        },
        added: {
          'meal': "meal IS 'unspecified'",
          'logged_at': 'logged_at IS NULL',
          'utc_offset_min': 'utc_offset_min IS NULL',
          'origin': 'origin IS NULL',
          'serving_label': 'serving_label IS NULL',
          'serving_qty': 'serving_qty IS NULL',
          'serving_grams': 'serving_grams IS NULL',
          'per_100g': 'per_100g IS NULL',
          'food_source': 'food_source IS NULL',
          'food_source_id': 'food_source_id IS NULL',
          'food_dataset': 'food_dataset IS NULL',
          'food_release': 'food_release IS NULL',
          'food_name': 'food_name IS NULL',
          'original': 'original IS NULL',
          'created_at': 'created_at IS NULL',
          'updated_at': 'updated_at IS NULL',
          'deleted_at': 'deleted_at IS NULL',
        },
      ),
    },
  ),
];

Null _createEntry(MigrationDb db) {
  db.execute(
    'CREATE TABLE IF NOT EXISTS entry ('
    'id INTEGER PRIMARY KEY, day TEXT NOT NULL, name TEXT NOT NULL, '
    'grams REAL, nutrients TEXT NOT NULL)',
  );
}

Schema schemaOf(Database db) => {
  for (final row in db.select(
    'SELECT type, name, sql FROM sqlite_master ORDER BY type, name',
  ))
    '${row['type']} ${row['name']}': row['sql'] as String? ?? '',
};

bool sameSchema(Schema a, Schema b) =>
    a.length == b.length && a.keys.every((name) => a[name] == b[name]);

void checkIntegrity(Database db) {
  final rows = db.select('PRAGMA integrity_check');
  if (rows.length != 1 || rows.first.values.first != 'ok') {
    throw StateError('Diary failed its integrity check');
  }
}

/// The columns of each table that [schema] declares.
Map<String, Set<String>> _columns(Schema schema) {
  final db = sqlite3.openInMemory();
  try {
    final columns = <String, Set<String>>{};
    for (final MapEntry(:key, value: sql) in schema.entries) {
      // SQLite makes its own tables and refuses to create them by hand.
      if (!key.startsWith('table ') || key.startsWith('table sqlite_')) {
        continue;
      }
      final name = key.substring('table '.length);
      db.execute(sql);
      columns[name] = {
        for (final c in db.select('SELECT name FROM pragma_table_xinfo(?)', [
          name,
        ]))
          c['name'] as String,
      };
    }
    return columns;
  } finally {
    db.close();
  }
}

/// Refuses a contract that is incomplete or that could let a row or value go
/// unchecked. Uses only the declared schemas, never the diary.
void _validate(List<Migration> migrations) {
  var before = <String, Set<String>>{};
  for (final step in migrations) {
    final after = _columns(step.schema);
    Never fail(String what) =>
        throw StateError('Migration contract to ${step.to} $what');
    bool same(Iterable<String> a, Set<String> b) =>
        a.length == b.length && b.containsAll(a);

    // Each column of the result is filled from exactly one declaration.
    void checkColumns(
      String table,
      Iterable<String> targets,
      Iterable<String> conditions,
    ) {
      if (targets.toSet().length != targets.length) {
        fail('fills a column of $table twice');
      }
      if (!same(targets, after[table]!)) {
        fail('does not account for every column of $table');
      }
      if (conditions.any((c) => c.trim().isEmpty)) {
        fail('has an empty condition for $table');
      }
    }

    if (!after.keys.toSet().containsAll(before.keys)) fail('removes a table');
    final created = after.keys.where((t) => !before.containsKey(t)).toSet();
    if (!same(step.creates.keys, created)) {
      fail('does not declare exactly the tables it creates');
    }
    for (final MapEntry(key: name, value: table) in step.creates.entries) {
      if (!step.changes.contains('table $name')) fail('does not list $name');
      final source = table.source;
      if (source == null) continue;
      final from = before[source];
      if (from == null) fail('copies from a missing table: $source');
      if (table.columns.isEmpty || !from.containsAll(table.columns.keys)) {
        fail('copies missing columns of $source');
      }
      checkColumns(name, [
        ...table.columns.values,
        ...table.added.keys,
      ], table.added.values);
    }
    for (final MapEntry(key: name, value: change) in step.tables.entries) {
      final old = before[name];
      if (old == null || !after.containsKey(name)) {
        fail('rewrites a table that is not there: $name');
      }
      if (!same(change.kept.keys, old)) {
        fail('does not account for every column of $name');
      }
      final targets = [...change.kept.values, ...change.added.keys];
      checkColumns(name, targets, change.added.values);
      if (!targets.toSet().containsAll(change.unique)) {
        fail('names a missing identifier in $name');
      }
    }
    for (final MapEntry(key: name, value: old) in before.entries) {
      if (!step.tables.containsKey(name) && !same(old, after[name]!)) {
        fail('changes the columns of $name without saying how');
      }
    }
    before = after;
  }
}

/// Runs [apply] and refuses one that leaves work for later: a callback given to
/// a future or a stream (which is also what `await` does), a microtask or a
/// timer. Such a callback is replaced, so its code never runs.
///
/// Not seen: work started outside the step's zone, or through something that
/// does not register with it, such as a port.
void _runSynchronously(MigrationStep apply, MigrationDb db) {
  var deferred = false;
  // A future or stream made outside the step can still call the replacement,
  // which does nothing. Where a value is required it fails instead.
  runZoned(
    () => apply(db),
    zoneSpecification: ZoneSpecification(
      registerCallback: <R>(self, parent, zone, callback) {
        deferred = true;
        return parent.registerCallback<R>(zone, () => null as R);
      },
      registerUnaryCallback: <R, T>(self, parent, zone, callback) {
        deferred = true;
        return parent.registerUnaryCallback<R, T>(zone, (_) => null as R);
      },
      registerBinaryCallback: <R, T1, T2>(self, parent, zone, callback) {
        deferred = true;
        return parent.registerBinaryCallback<R, T1, T2>(
          zone,
          (_, _) => null as R,
        );
      },
      scheduleMicrotask: (self, parent, zone, task) => deferred = true,
      createTimer: (self, parent, zone, duration, task) {
        deferred = true;
        return parent.createTimer(zone, duration, () {})..cancel();
      },
      createPeriodicTimer: (self, parent, zone, period, task) {
        deferred = true;
        return parent.createPeriodicTimer(zone, period, (_) {})..cancel();
      },
    ),
  );
  if (deferred) throw StateError('Migration step put work off until later');
}

/// Runs the missing steps in one transaction, checking each against its
/// contract. Commits only if everything holds; otherwise the caller must close
/// [db], which rolls back.
void migrate(Database db, List<Migration> migrations) {
  // The caller holds the write lock, taken before any backup was made.
  if (db.autocommit) throw StateError('Migration needs a transaction');
  _validate(migrations);
  for (var v = db.userVersion; v < migrations.length; v++) {
    final step = migrations[v];
    final before = _capture(db, step);
    // A second guard: any commit while the step runs becomes a rollback.
    db.commitFilter = () => false;
    final handle = MigrationDb(db);
    try {
      _runSynchronously(step.apply, handle);
    } finally {
      handle.finish();
    }
    if (db.autocommit) {
      throw StateError('Migration ended the transaction');
    }
    db.commitFilter = null;
    // A caught error can still leave the statement half done.
    if (handle.failed) {
      throw StateError('Migration step caught a failed statement');
    }
    // They would outlive the step and are not part of any contract.
    if (db.select('SELECT 1 FROM sqlite_temp_master').isNotEmpty) {
      throw StateError('Migration left a temporary object');
    }
    _verify(db, step, before);
    db.userVersion = step.to;
  }
  checkIntegrity(db);
  if (db.select('PRAGMA foreign_key_check').isNotEmpty) {
    throw StateError('Diary has broken references');
  }
  db.execute('COMMIT');
}

/// A table, or some of its columns, as [fingerprint] saw it.
typedef _Print = ({
  String table,
  List<String?> columns,
  List<int> key,
  String digest,
});

_Print _print(Database db, String table, List<String?> columns) {
  final key = keyOf(db, table, columns);
  return (
    table: table,
    columns: columns,
    key: key,
    digest: fingerprint(db, table, columns, key: key),
  );
}

/// What [_verify] needs to remember from before a step. The rows themselves are
/// not kept, only a fingerprint of each table.
typedef _Before = ({
  List<Object?> header,
  Schema schema,
  Map<String, TableShape> tables,
  // The columns that must survive: all of them, or a rewritten table's old ones.
  Map<String, _Print> rows,
  // For each table copied from another: the columns it takes from its source.
  Map<String, _Print> sources,
});

_Before _capture(Database db, Migration step) {
  final tables = tablesOf(db);
  return (
    header: headerOf(db),
    schema: schemaOf(db),
    tables: tables,
    rows: {
      for (final MapEntry(key: name, value: table) in tables.entries)
        name: _print(
          db,
          name,
          step.tables[name]?.kept.keys.toList() ?? table.columns,
        ),
    },
    sources: {
      for (final MapEntry(key: name, value: table) in step.creates.entries)
        if (table.source case final source?)
          name: _print(db, source, table.columns.keys.toList()),
    },
  );
}

void _verify(Database db, Migration step, _Before before) {
  Never fail(String what) => throw StateError('Migration $what');

  final header = headerOf(db), schema = schemaOf(db), tables = tablesOf(db);
  if (jsonEncode(before.header) != jsonEncode(header)) {
    fail('changed the version or header');
  }
  if (before.tables.keys.any((t) => !tables.containsKey(t))) {
    fail('dropped a table');
  }
  for (final name in {...before.schema.keys, ...schema.keys}) {
    if (before.schema[name] != schema[name] && !step.changes.contains(name)) {
      fail('made an undeclared schema change: $name');
    }
  }
  if (!sameSchema(schema, step.schema)) {
    fail('did not produce the declared schema');
  }

  // The declared columns must have arrived, row for row, in [name].
  void checkCopy(_Print from, List<String?> columns, String name) {
    final arrived = fingerprint(
      db,
      name,
      columns,
      key: from.key,
      asTable: from.table,
      asColumns: from.columns,
    );
    if (arrived != from.digest) fail('lost or altered records in $name');
  }

  bool any(String name, String condition) => db
      .select('SELECT 1 FROM ${quoted(name)} WHERE $condition LIMIT 1')
      .isNotEmpty;

  void checkAdded(Map<String, String> added, String name) {
    for (final condition in added.values) {
      if (any(name, '($condition) IS NOT 1')) {
        fail('set a wrong new value in $name');
      }
    }
  }

  for (final MapEntry(key: name, value: table) in tables.entries) {
    final old = before.tables[name];
    if (old == null) {
      final created = step.creates[name];
      if (created?.source == null) {
        if (any(name, '1')) fail('added undeclared records to $name');
      } else {
        checkCopy(before.sources[name]!, [...created!.columns.values], name);
        checkAdded(created.added, name);
      }
      continue;
    }
    final change = step.tables[name];
    if (change == null) {
      final was = before.rows[name]!;
      if (jsonEncode(old.columns) != jsonEncode(table.columns) ||
          fingerprint(db, name, table.columns, key: was.key) != was.digest) {
        fail('changed an undeclared table: $name');
      }
      continue;
    }
    checkCopy(before.rows[name]!, [...change.kept.values], name);
    checkAdded(change.added, name);
    for (final column in change.unique) {
      final value = quoted(column);
      // Grouped in SQLite, so that no list of identifiers is held here.
      final twice = db.select(
        'SELECT 1 FROM ${quoted(name)} '
        'GROUP BY typeof($value), $value COLLATE BINARY '
        'HAVING count(*) > 1 LIMIT 1',
      );
      if (twice.isNotEmpty || any(name, '$value IS NULL')) {
        fail('left an empty or duplicate identifier in $name');
      }
    }
  }
}

Null _addEntryDetails(MigrationDb db) {
  for (final column in const [
    "meal TEXT NOT NULL DEFAULT 'unspecified'",
    'logged_at TEXT',
    'utc_offset_min INTEGER',
    'origin TEXT',
    'serving_label TEXT',
    'serving_qty REAL',
    'serving_grams REAL',
    'per_100g TEXT',
    'food_source TEXT',
    'food_source_id TEXT',
    'food_dataset TEXT',
    'food_release TEXT',
    'food_name TEXT',
    'original TEXT',
    'created_at TEXT',
    'updated_at TEXT',
    'deleted_at TEXT',
  ]) {
    db.execute('ALTER TABLE entry ADD COLUMN $column');
  }
  db.execute('CREATE INDEX entry_day ON entry (day) WHERE deleted_at IS NULL');
}
