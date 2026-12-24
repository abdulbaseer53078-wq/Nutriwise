import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:kinesis/diary.dart';
import 'package:sqlite3/sqlite3.dart';

const key = '0000000000000000000000000000000000000000000000000000000000000001';

// Frozen copy of the schema shipped before versioning. Do not update it.
const unversionedSchema =
    'CREATE TABLE entry (id INTEGER PRIMARY KEY, day TEXT NOT NULL, '
    'name TEXT NOT NULL, grams REAL, nutrients TEXT NOT NULL)';

const rows = <List<Object?>>[
  [1, '2026-01-02', 'Rice, cooked', 150.0, '{"energy_kcal":195.0,"iron_mg":0}'],
  [2, '2026-01-02', 'Chai', null, '{"energy_kcal":90.0}'],
  [7, '2026-02-28', 'दाल 🥣', 0.1, '{"protein_g":0.30000000000000004}'],
  [9, '2026-03-01', 'Damaged entry', null, 'not json'],
];

// Records what reaches SQLite, and passes nothing on.
class SpyDatabase implements Database {
  final calls = <Symbol>[];

  @override
  bool get autocommit => false;

  @override
  dynamic noSuchMethod(Invocation invocation) {
    calls.add(invocation.memberName);
    return super.noSuchMethod(invocation);
  }
}

// The whole database in memory: slow, but independent of the code under test.
/// A table's columns (null is the hidden row number) and its rows, sorted, with
/// each cell encoded with its type.
typedef _Table = ({List<String?> columns, List<List<String>> rows});

typedef Snapshot = ({
  List<Object?> header,
  Schema schema,
  Map<String, _Table> tables,
});

/// The whole logical database: version, header settings, every schema object
/// and every row. Only reads. Throws on anything it cannot compare exactly.
// shortcut: held in memory; compare row by row if a diary grows very large.
Snapshot snapshotOf(Database db) {
  String quoted(String name) => '"${name.replaceAll('"', '""')}"';
  Object? pragma(String name) => db.select('PRAGMA $name').first.values.first;

  // Virtual tables keep data where a row by row comparison cannot see it.
  final unsupported = db.select(
    "SELECT 1 FROM pragma_table_list WHERE schema = 'main' "
    "AND type IN ('virtual', 'shadow')",
  );
  if (unsupported.isNotEmpty) {
    throw StateError('Diary has tables that cannot be compared');
  }
  final tables = <String, _Table>{};
  for (final object in db.select(
    "SELECT name FROM sqlite_master WHERE type = 'table' ORDER BY name",
  )) {
    final name = object['name'] as String;
    final columns = [
      for (final c in db.select('PRAGMA table_xinfo(${quoted(name)})'))
        c['name'] as String,
    ];
    final withoutRowid = db.select(
      "SELECT wr FROM pragma_table_list WHERE schema = 'main' AND name = ?",
      [name],
    ).first['wr'];
    final names = <String?>[...columns];
    final selected = columns.map(quoted).toList();
    if (withoutRowid == 0) {
      // The hidden row number is data too, under whichever name is free.
      final taken = columns.map((c) => c.toLowerCase()).toSet();
      names.insert(0, null);
      selected.insert(
        0,
        ['_rowid_', 'rowid', 'oid'].firstWhere((n) => !taken.contains(n)),
      );
    }
    // Text and blobs as hex, so that no byte is lost in conversion.
    final values = [
      for (final c in selected)
        "typeof($c), CASE WHEN typeof($c) IN ('text', 'blob') "
            'THEN hex($c) ELSE $c END',
    ].join(', ');
    final rows = [
      for (final row in db.select('SELECT $values FROM ${quoted(name)}').rows)
        [
          for (var i = 0; i < row.length; i += 2)
            jsonEncode(['${row[i]}', '${row[i + 1]}']),
        ],
    ];
    tables[name] = (columns: names, rows: _sorted(rows));
  }
  return (
    header: [db.userVersion, pragma('application_id'), pragma('encoding')],
    schema: schemaOf(db),
    tables: tables,
  );
}

/// One string for a snapshot, equal only for logically equal databases.
String encodeSnapshot(Snapshot s) => jsonEncode([
  s.header,
  s.schema,
  {
    for (final MapEntry(:key, :value) in s.tables.entries)
      key: [value.columns, value.rows],
  },
]);

List<List<String>> _sorted(List<List<String>> rows) {
  final keyed = [for (final row in rows) (jsonEncode(row), row)]
    ..sort((a, b) => a.$1.compareTo(b.$1));
  return [for (final (_, row) in keyed) row];
}

// A step for tests. Unless told otherwise it declares no change at all.
Migration step(
  int from,
  MigrationStep apply, {
  Schema? schema,
  Set<String> changes = const {},
  Map<String, TableChange> tables = const {},
  Map<String, NewTable> creates = const {},
}) => Migration(
  from: from,
  to: from + 1,
  apply: apply,
  schema: schema ?? version1.single.schema,
  // A replacement for the first step declares what that one does.
  changes: from == 0 ? version1.single.changes : changes,
  tables: tables,
  creates: from == 0 ? version1.single.creates : creates,
);

// A step whose new tables are all declared empty.
Migration declaring(int from, Schema schema, List<String> created) => step(
  from,
  (db) {},
  schema: schema,
  changes: {for (final t in created) 'table $t'},
  creates: {for (final t in created) t: const NewTable.empty()},
);

// The schema that results from running [statements] on a current diary.
Schema schemaAfter(List<String> statements, {List<String> first = const []}) {
  final db = sqlite3.openInMemory();
  try {
    for (final sql in [unversionedSchema, ...first, ...statements]) {
      db.execute(sql);
    }
    return schemaOf(db);
  } finally {
    db.close();
  }
}

// Test-only stand-in for the planned version 2: renames id and day, adds meal.
// It is deliberately loose, so that only the contract can reject bad rows.
const rebuiltEntry =
    'CREATE TABLE entry_new (id TEXT NOT NULL, legacy_id INTEGER, '
    'local_date TEXT NOT NULL, name TEXT NOT NULL, grams REAL, '
    'nutrients TEXT NOT NULL, meal TEXT NOT NULL)';
const copyRows =
    "SELECT 'e' || id, id, day, name, grams, nutrients, 'unspecified' "
    'FROM entry';
const kept = {
  'id': 'legacy_id',
  'day': 'local_date',
  'name': 'name',
  'grams': 'grams',
  'nutrients': 'nutrients',
};

List<String> rebuild({String table = rebuiltEntry, String rows = copyRows}) => [
  table,
  'INSERT INTO entry_new $rows',
  'DROP TABLE entry',
  'ALTER TABLE entry_new RENAME TO entry',
];

Migration rename(
  List<String> statements, {
  Map<String, String> columns = kept,
  String idRule = "id = 'e' || legacy_id",
  Map<String, String>? added,
}) => step(
  1,
  (db) {
    statements.forEach(db.execute);
  },
  schema: schemaAfter(rebuild()),
  changes: {'table entry'},
  tables: {
    'entry': TableChange(
      kept: columns,
      added: added ?? {'id': idRule, 'meal': "meal = 'unspecified'"},
      unique: const ['id', 'legacy_id'],
    ),
  },
);

class FakeFiles extends BackupFiles {
  const FakeFiles({this.onCopy, this.onRename});

  final void Function(File from, File to)? onCopy;
  final void Function(File file, String path)? onRename;

  @override
  void copy(Database from, File to) {
    if (onCopy == null) return super.copy(from, to);
    final source = from.select('PRAGMA database_list').first['file'];
    onCopy!(File(source as String), to);
  }

  @override
  void rename(File file, String path) => (onRename ?? super.rename)(file, path);
}

/// Calls [at] before and after each file step of a backup.
class Watching extends BackupFiles {
  const Watching(this.at);

  final void Function() at;

  @override
  void copy(Database from, File to) {
    at();
    super.copy(from, to);
    at();
  }

  @override
  void rename(File file, String path) {
    super.rename(file, path);
    at();
  }
}

// These tests were written for version 1 as the latest; version 2 has its own.
final version1 = diaryMigrations.sublist(0, 1);

void main() {
  late Directory directory;
  late String path;
  late File file, backup;

  setUp(() {
    directory = Directory.systemTemp.createTempSync('kinesis');
    path = '${directory.path}/diary.db';
    file = File(path);
    backup = File('$path.v0.bak');
  });
  tearDown(() => directory.deleteSync(recursive: true));

  T raw<T>(T Function(Database db) use, [String? at]) {
    final db = sqlite3.open(at ?? path)..execute("PRAGMA key = '$key'");
    try {
      return use(db);
    } finally {
      db.close();
    }
  }

  void createUnversioned() => raw((db) {
    db.execute(unversionedSchema);
    for (final row in rows) {
      db.execute('INSERT INTO entry VALUES (?, ?, ?, ?, ?)', row);
    }
  });

  List<List<Object?>> stored([String? at]) =>
      raw((db) => db.select('SELECT * FROM entry ORDER BY id').rows, at);
  int version([String? at]) => raw((db) => db.userVersion, at);
  void open({List<Migration>? migrations}) =>
      Diary.open(path, key, migrations: migrations ?? version1).close();
  List<String> names() =>
      [for (final f in directory.listSync()) f.uri.pathSegments.last]..sort();

  test('a new diary is created at the current version without a backup', () {
    open();
    expect(version(), 1);
    expect(stored(), isEmpty);
    expect(names(), ['diary.db']);
  });

  test('an unversioned diary keeps every record and value', () {
    createUnversioned();
    open();
    expect(version(), 1);
    expect(stored(), rows);

    // The app reads entries from the current schema only.
    final diary = Diary.open(path, key);
    expect(diary.entries(DateTime(2026, 1, 2)).map((e) => e.nutrients), [
      {'energy_kcal': 195.0, 'iron_mg': 0.0},
      {'energy_kcal': 90.0},
    ]);
    diary.close();
  });

  test('the backup is a verified, encrypted copy of the old diary', () {
    createUnversioned();
    open();
    expect(version(backup.path), 0);
    expect(stored(backup.path), rows);
    expect(
      String.fromCharCodes(backup.readAsBytesSync()),
      allOf(isNot(startsWith('SQLite format 3')), isNot(contains('Chai'))),
    );
    expect(names(), ['diary.db', 'diary.db.v0.bak']);
  });

  test('if the backup cannot be written, nothing is migrated', () {
    createUnversioned();
    final before = file.readAsBytesSync();
    Directory('$path.backup-tmp').createSync();
    expect(open, throwsA(isA<SqliteException>()));
    expect(file.readAsBytesSync(), before);
    expect(backup.existsSync(), false);
  });

  for (final (name, bad) in <(String, MigrationStep)>[
    ('throws', (db) => throw StateError('boom')),
    (
      'changes a value',
      (db) {
        db.execute('UPDATE entry SET grams = 1');
      },
    ),
    (
      'drops a record',
      (db) {
        db.execute('DELETE FROM entry WHERE id = 7');
      },
    ),
    (
      'drops the table',
      (db) {
        db.execute('DROP TABLE entry');
      },
    ),
  ]) {
    test('a step that $name is rolled back, and a retry succeeds', () {
      createUnversioned();
      expect(
        () => open(migrations: [...version1, step(1, bad)]),
        throwsStateError,
      );
      expect(version(), 0);
      expect(stored(), rows);
      expect(stored(backup.path), rows);

      open();
      expect(version(), 1);
      expect(stored(), rows);
    });
  }

  test('later steps run once, in order, from any earlier version', () {
    final ran = <int>[];
    final steps = <Migration>[
      ...version1,
      step(1, (db) {
        ran.add(2);
      }),
      step(2, (db) {
        ran.add(3);
      }),
    ];
    createUnversioned();
    open();
    open(migrations: steps);
    open(migrations: steps);
    expect(ran, [2, 3]);
    expect(version(), 3);
    expect(version('$path.v1.bak'), 1);
    expect(stored(), rows);
  });

  test('repeated failed attempts keep one backup', () {
    createUnversioned();
    for (var i = 0; i < 3; i++) {
      expect(
        () => open(migrations: [step(0, (db) => throw StateError('boom'))]),
        throwsStateError,
      );
    }
    expect(names(), ['diary.db', 'diary.db.v0.bak']);
  });

  test('a backup that does not match is kept, not overwritten', () {
    createUnversioned();
    backup.writeAsStringSync('something else');
    open();
    expect(backup.readAsStringSync(), 'something else');
    expect(stored('$path.v0.bak.1'), rows);
  });

  Matcher stateError(String text) =>
      isA<StateError>().having((e) => e.message, 'message', contains(text));
  final unverified = stateError('could not be verified');

  // Changes the freshly written copy, as a faulty write or disk would.
  BackupFiles corrupting(void Function(Database db) change) => FakeFiles(
    onCopy: (from, to) {
      from.copySync(to.path);
      raw(change, to.path);
    },
  );

  // Nothing may be migrated, published or changed.
  void expectNoMigration(BackupFiles backups) {
    final before = file.readAsBytesSync();
    var ran = false;
    expect(
      () => Diary.open(
        path,
        key,
        migrations: [
          ...version1,
          step(1, (db) {
            ran = true;
          }),
        ],
        backups: backups,
      ),
      throwsA(anyOf(unverified, isA<FileSystemException>())),
    );
    expect(ran, false);
    expect(file.readAsBytesSync(), before);
    expect(names().where((n) => n.contains('.bak')), isEmpty);
  }

  final copyFailures = <String, void Function(File from, File to)>{
    'cannot be written': (from, to) => throw const FileSystemException('full'),
    'stops half way': (from, to) {
      to.writeAsBytesSync(from.readAsBytesSync().sublist(0, 100));
      throw const FileSystemException('full');
    },
    'is never created': (from, to) {},
    'is empty': (from, to) => to.writeAsBytesSync([]),
    'is cut short': (from, to) =>
        to.writeAsBytesSync(from.readAsBytesSync().sublist(0, 100)),
    'is not a database': (from, to) => to.writeAsStringSync('x' * 4096),
    'has a damaged page': (from, to) {
      final bytes = from.readAsBytesSync();
      bytes[bytes.length - 100] ^= 0xff;
      to.writeAsBytesSync(bytes);
    },
    'uses another key': (from, to) {
      final db = sqlite3.open(to.path)..execute("PRAGMA key = '${'f' * 64}'");
      db
        ..execute(unversionedSchema)
        ..close();
    },
  };
  for (final MapEntry(key: name, value: copy) in copyFailures.entries) {
    test('no migration if the new backup $name', () {
      createUnversioned();
      expectNoMigration(FakeFiles(onCopy: copy));
    });
  }

  final differences = <String, String>{
    'a changed value': "UPDATE entry SET name = 'Tea' WHERE id = 2",
    'a changed type': 'UPDATE entry SET grams = X\'00\' WHERE id = 2',
    'a last digit of a number':
        'UPDATE entry SET grams = 0.10000000000000002 WHERE id = 7',
    'a missing record': 'DELETE FROM entry WHERE id = 9',
    'an extra record':
        "INSERT INTO entry VALUES (10, '2026-03-02', 'x', 1, '{}')",
    'a changed row number': 'UPDATE entry SET id = 8 WHERE id = 7',
    'another schema version': 'PRAGMA user_version = 1',
    'another application id': 'PRAGMA application_id = 7',
    'an extra table': 'CREATE TABLE extra (x)',
    'an extra column': 'ALTER TABLE entry ADD COLUMN note TEXT',
    'an extra index': 'CREATE INDEX entry_day ON entry(day)',
    'an extra view': 'CREATE VIEW days AS SELECT day FROM entry',
    'an extra trigger':
        'CREATE TRIGGER t AFTER INSERT ON entry BEGIN SELECT 1; END',
  };
  for (final MapEntry(key: name, value: sql) in differences.entries) {
    test('no migration if the new backup has $name', () {
      createUnversioned();
      expectNoMigration(corrupting((db) => db.execute(sql)));
    });
  }

  test('no migration if the backup cannot be renamed', () {
    createUnversioned();
    expectNoMigration(
      FakeFiles(onRename: (f, to) => throw const FileSystemException('denied')),
    );
  });

  // A version 2 diary with the kinds of object a later version may add.
  void createLater() {
    createUnversioned();
    raw((db) {
      for (final sql in [
        'PRAGMA user_version = 2',
        'CREATE TABLE food (id INTEGER PRIMARY KEY AUTOINCREMENT, '
            'name TEXT NOT NULL UNIQUE CHECK (length(name) > 0), data BLOB)',
        "INSERT INTO food (name, data) VALUES ('दाल', X'00FF'), ('b', NULL)",
        'CREATE TABLE "odd ""name" (rowid TEXT, x REAL) ',
        'INSERT INTO "odd ""name" VALUES (\'a\', 9e999), (NULL, -0.0)',
        'CREATE TABLE setting (k TEXT PRIMARY KEY, v) WITHOUT ROWID',
        "INSERT INTO setting VALUES ('n', 9223372036854775807)",
        'CREATE INDEX food_name ON food(name)',
        'CREATE VIEW foods AS SELECT name FROM food',
        'CREATE TRIGGER t AFTER DELETE ON food BEGIN SELECT 1; END',
      ]) {
        db.execute(sql);
      }
    });
  }

  // Declares whatever createLater made as versions 2 and 3.
  List<Migration> version3() {
    final schema = raw(schemaOf);
    return [
      ...version1,
      declaring(1, schema, ['food', 'odd "name', 'setting']),
      step(2, (db) {}, schema: schema),
    ];
  }

  final laterDifferences = <String, String>{
    'a record in another table': "UPDATE food SET data = X'00FE' WHERE id = 1",
    'a value in an odd table': 'DELETE FROM "odd ""name" WHERE x = 0',
    'a value in a table without row numbers': 'UPDATE setting SET v = 1',
    'a missing index': 'DROP INDEX food_name',
    'a changed view': 'DROP VIEW foods',
    'a missing trigger': 'DROP TRIGGER t',
    'another next id': 'UPDATE sqlite_sequence SET seq = 99',
  };
  for (final MapEntry(key: name, value: sql) in laterDifferences.entries) {
    test('no migration if a later backup differs in $name', () {
      createLater();
      final before = file.readAsBytesSync();
      expect(
        () => Diary.open(
          path,
          key,
          migrations: version3(),
          backups: corrupting((db) => db.execute(sql)),
        ),
        throwsA(unverified),
      );
      expect(file.readAsBytesSync(), before);
      expect(File('$path.v2.bak').existsSync(), false);
    });
  }

  test('an exact backup of every kind of object is accepted', () {
    createLater();
    open(migrations: version3());
    expect(version(), 3);
    expect(version('$path.v2.bak'), 2);
  });

  test('a diary with a virtual table is not migrated', () {
    createLater();
    raw((db) => db.execute('CREATE VIRTUAL TABLE search USING fts5(name)'));
    final before = file.readAsBytesSync();
    expect(
      () => open(migrations: version3()),
      throwsA(stateError('cannot be compared')),
    );
    expect(file.readAsBytesSync(), before);
    expect(File('$path.v2.bak').existsSync(), false);
  });

  test('an earlier backup is reused only if every table matches', () {
    createLater();
    file.copySync('$path.v2.bak');
    raw((db) => db.execute('UPDATE setting SET v = 1'), '$path.v2.bak');
    final stale = File('$path.v2.bak').readAsBytesSync();

    open(migrations: version3());
    expect(File('$path.v2.bak').readAsBytesSync(), stale);
    expect(File('$path.v2.bak.1').existsSync(), true);
  });

  test('a failed copy leaves earlier invalid backups alone', () {
    createUnversioned();
    backup.writeAsStringSync('unreadable');
    File('$path.v0.bak.1').writeAsBytesSync([]);
    final before = file.readAsBytesSync();
    expect(
      () => Diary.open(
        path,
        key,
        backups: FakeFiles(onCopy: (from, to) => to.writeAsStringSync('bad')),
        migrations: version1,
      ),
      throwsA(unverified),
    );
    expect(file.readAsBytesSync(), before);
    expect(backup.readAsStringSync(), 'unreadable');
    expect(File('$path.v0.bak.1').lengthSync(), 0);
    expect(File('$path.v0.bak.2').existsSync(), false);
  });

  test('an interrupted migration is undone on the next open', () {
    createUnversioned();
    final before = file.readAsBytesSync();
    final killed = Directory('${directory.path}/killed')..createSync();
    final copy = '${killed.path}/diary.db';
    final noJournal = '${killed.path}/no-journal.db';

    // Changes records, writes past the page cache, then keeps what is on disk at that moment,
    // which is what a killed process would leave behind.
    Null interrupt(MigrationDb db) {
      db.execute("UPDATE entry SET name = 'half done'");
      db.execute('DELETE FROM entry WHERE id = 7');
      db.execute('CREATE TABLE scratch (x BLOB)');
      for (var i = 0; i < 20; i++) {
        db.execute('INSERT INTO scratch VALUES (randomblob(1000000))');
      }
      file.copySync(copy);
      file.copySync(noJournal);
      File('$path-journal').copySync('$copy-journal');
      throw StateError('killed');
    }

    expect(() => open(migrations: [step(0, interrupt)]), throwsStateError);
    expect(File(copy).lengthSync(), greaterThan(before.length));
    // Without the journal the unfinished changes are on disk.
    expect(stored(noJournal), isNot(rows));
    File('$copy.backup-tmp').writeAsStringSync('half a backup');

    // With it they are undone, before anything migrates.
    expect(stored(copy), rows);
    expect(version(copy), 0);
    Diary.open(copy, key, migrations: version1).close();
    expect(version(copy), 1);
    expect(stored(copy), rows);
  });

  // A real [suffix] file left by another copy of the diary.
  List<int> leftover(String suffix) {
    final source = '${directory.path}/leftover-source';
    file.copySync(source);
    return raw((db) {
      if (suffix == '-journal') {
        db
          ..execute('PRAGMA cache_size = 1')
          ..execute('BEGIN')
          ..execute('CREATE TABLE scratch (x BLOB)');
        for (var i = 0; i < 8; i++) {
          db.execute('INSERT INTO scratch VALUES (randomblob(500000))');
        }
      } else {
        db
          ..execute('PRAGMA journal_mode = wal')
          ..execute('PRAGMA wal_autocheckpoint = 0');
      }
      db.execute('DELETE FROM entry');
      final bytes = File('$source$suffix').readAsBytesSync();
      if (suffix == '-journal') db.execute('ROLLBACK');
      return bytes;
    }, source);
  }

  for (final suffix in ['-wal', '-shm', '-journal']) {
    test('a stale temporary $suffix does not block the backup', () {
      createUnversioned();
      final stale = File('$path.backup-tmp$suffix')
        ..writeAsBytesSync(leftover(suffix));
      final bytes = stale.readAsBytesSync();
      open();
      expect(version(), 1);
      expect(stored(backup.path), rows);
      expect(stale.readAsBytesSync(), bytes);
    });

    test('a backup name with only a stale $suffix is not used', () {
      createUnversioned();
      open();
      final stale = File('$path.v1.bak$suffix')
        ..writeAsBytesSync(leftover(suffix));
      final bytes = stale.readAsBytesSync();
      String contents([String? at]) =>
          raw((db) => encodeSnapshot(snapshotOf(db)), at);
      final before = contents();

      open(migrations: [...version1, step(1, (db) {})]);

      expect(version(), 2);
      expect(File('$path.v1.bak').existsSync(), false);
      expect(stale.readAsBytesSync(), bytes);
      expect(contents('$path.v1.bak.1'), before);
    });
  }

  test('a stale sidecar also reserves a numbered backup name', () {
    createUnversioned();
    backup.writeAsStringSync('something else');
    File('$path.v0.bak.1-wal').writeAsStringSync('old');
    open();
    expect(backup.readAsStringSync(), 'something else');
    expect(File('$path.v0.bak.1').existsSync(), false);
    expect(File('$path.v0.bak.1-wal').readAsStringSync(), 'old');
    expect(stored('$path.v0.bak.2'), rows);
  });

  test('a failed temporary copy is never reused or published', () {
    createUnversioned();
    final used = <String>[];
    for (var i = 0; i < 2; i++) {
      final bad = FakeFiles(
        onCopy: (from, to) {
          used.add(to.path);
          to.writeAsStringSync('bad $i');
        },
      );
      expect(
        () => Diary.open(path, key, backups: bad, migrations: version1),
        throwsA(unverified),
      );
      expect(backup.existsSync(), false);
    }
    open();
    expect(used.toSet(), hasLength(2));
    expect(
      [for (final f in used) File(f).readAsStringSync()],
      ['bad 0', 'bad 1'],
    );
    expect(stored(backup.path), rows);
  });

  test('no migration if the backup is wrong at its final name', () {
    createUnversioned();
    final before = file.readAsBytesSync();
    final changed = FakeFiles(
      onRename: (tmp, to) {
        tmp.renameSync(to);
        File(to).writeAsStringSync('changed');
      },
    );
    expect(
      () => Diary.open(path, key, backups: changed, migrations: version1),
      throwsA(unverified),
    );
    expect(file.readAsBytesSync(), before);
    open();
    expect(backup.readAsStringSync(), 'changed');
    expect(stored('$path.v0.bak.1'), rows);
  });

  // [count] entries in a current diary.
  void seed(int count) {
    createUnversioned();
    open();
    raw(
      (db) => db
        ..execute('DELETE FROM entry')
        ..execute(
          'WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n '
          'WHERE i < $count) INSERT INTO entry SELECT i, \'2026-01-02\', '
          'printf(\'food %d\', i), i % 7, \'{"energy_kcal":1.5}\' FROM n',
        ),
    );
  }

  for (final size in [1000, 10000, 20000]) {
    test('migrates and verifies a diary of $size entries', () {
      seed(size);
      String contents([String? at]) =>
          raw((db) => encodeSnapshot(snapshotOf(db)), at);
      final before = contents();
      final bytes = file.readAsBytesSync();
      for (final bad in [
        'UPDATE entry SET grams = 99 WHERE id = $size',
        'DELETE FROM entry WHERE id = $size',
        "INSERT INTO entry VALUES (${size + 1}, 'd', 'n', 1, '{}')",
      ]) {
        final steps = [
          ...version1,
          step(1, (db) {
            db.execute(bad);
          }),
        ];
        expect(
          () => open(migrations: steps),
          throwsA(stateError('changed an undeclared table')),
        );
        expect(file.readAsBytesSync(), bytes);
      }
      open(migrations: [...version1, step(1, (db) {})]);
      expect(version(), 2);
      expect(contents('$path.v1.bak'), before);
    });
  }

  test('a failure while reading rows rolls the migration back', () {
    createUnversioned();
    open();
    const add =
        'ALTER TABLE entry ADD COLUMN extra INTEGER AS '
        '(CASE WHEN id = 9 THEN abs(-9223372036854775807 - 1) END)';
    final schema = schemaAfter([add]);
    var added = false, reached = false;
    final steps = [
      ...version1,
      // Accepts the column without ever reading it.
      step(
        1,
        (db) {
          db.execute(add);
          added = true;
        },
        schema: schema,
        changes: {'table entry'},
        tables: {
          'entry': const TableChange(
            kept: {
              'id': 'id',
              'day': 'day',
              'name': 'name',
              'grams': 'grams',
              'nutrients': 'nutrients',
            },
            added: {'extra': '1'},
          ),
        },
      ),
      // Every column is read before this step, which fails on the last row.
      step(2, (db) {
        reached = true;
      }, schema: schema),
    ];
    final before = file.readAsBytesSync();
    expect(() => open(migrations: steps), throwsA(isA<SqliteException>()));
    expect((added, reached, version()), (true, false, 1));
    expect(file.readAsBytesSync(), before);
    expect(stored('$path.v1.bak'), rows);
  });

  test('a damaged diary is refused and left as it is', () {
    createUnversioned();
    final bytes = file.readAsBytesSync();
    bytes[bytes.length - 100] ^= 0xff;
    file.writeAsBytesSync(bytes);

    expect(open, throwsA(anything));
    expect(file.readAsBytesSync(), bytes);
    expect(backup.existsSync(), false);
  });

  test('a diary from a newer app is refused and left as it is', () {
    createUnversioned();
    raw((db) => db.userVersion = 2);
    final before = file.readAsBytesSync();
    expect(open, throwsStateError);
    expect(file.readAsBytesSync(), before);
  });

  test('an unknown schema is refused and left as it is', () {
    raw((db) => db.execute('CREATE TABLE entry (id INTEGER, other TEXT)'));
    final before = file.readAsBytesSync();
    expect(open, throwsStateError);
    expect(file.readAsBytesSync(), before);
  });

  test('a diary that vanished is not replaced while a backup exists', () {
    createUnversioned();
    open();
    file.writeAsBytesSync([]);
    expect(open, throwsStateError);
    expect(file.lengthSync(), 0);
    expect(stored(backup.path), rows);
  });

  // A current diary with entries, an empty table, a filled one and each other
  // kind of schema object. Returns the steps that lead to it.
  List<Migration> createObjects() {
    createUnversioned();
    const objects = [
      'CREATE TABLE note (x)',
      'CREATE TABLE food (name TEXT)',
      "INSERT INTO food VALUES ('rice')",
      'CREATE INDEX food_name ON food(name)',
      'CREATE VIEW foods AS SELECT name FROM food',
      'CREATE TRIGGER t AFTER DELETE ON food BEGIN SELECT 1; END',
    ];
    raw((db) {
      objects.forEach(db.execute);
      db.userVersion = 2;
    });
    return [
      ...version1,
      declaring(1, raw(schemaOf), ['note', 'food']),
    ];
  }

  // The step must be refused with nothing committed.
  void expectRejected(List<Migration> steps, Object error) {
    final before = file.readAsBytesSync();
    final from = version();
    final records = raw((db) => '${db.select('SELECT * FROM entry').rows}');
    expect(() => open(migrations: steps), throwsA(error));
    expect(file.readAsBytesSync(), before);
    expect(version(), from);
    for (final at in [path, '$path.v$from.bak']) {
      expect(
        raw((db) => '${db.select('SELECT * FROM entry').rows}', at),
        records,
      );
    }
  }

  final undeclared = <String, (String, List<String>)>{
    'drops an empty table': ('dropped a table', ['DROP TABLE note']),
    'drops the entry table': ('dropped a table', ['DROP TABLE entry']),
    'changes an unchanged table': (
      'undeclared table: food',
      ["UPDATE food SET name = 'dal'"],
    ),
    'adds a record to an empty table': (
      'undeclared table: note',
      ['INSERT INTO note VALUES (1)'],
    ),
    'drops an index': ('undeclared schema', ['DROP INDEX food_name']),
    'changes an index': (
      'undeclared schema',
      ['DROP INDEX food_name', 'CREATE INDEX food_name ON food(name DESC)'],
    ),
    'changes a trigger': (
      'undeclared schema',
      [
        'DROP TRIGGER t',
        'CREATE TRIGGER t AFTER DELETE ON food BEGIN SELECT 2; END',
      ],
    ),
    'changes a view': (
      'undeclared schema',
      ['DROP VIEW foods', 'CREATE VIEW foods AS SELECT 1 AS name'],
    ),
    'alters an entry constraint': (
      'undeclared schema',
      rebuild(
        table:
            'CREATE TABLE entry_new (id INTEGER PRIMARY KEY, day TEXT, '
            'name TEXT NOT NULL, grams REAL, nutrients TEXT NOT NULL)',
        rows: 'SELECT * FROM entry',
      ),
    ),
    'adds a table with records': (
      'undeclared schema',
      ['CREATE TABLE extra (x)', 'INSERT INTO extra VALUES (1)'],
    ),
  };
  for (final MapEntry(key: name, value: (message, sql)) in undeclared.entries) {
    test('rejects a step that $name', () {
      final steps = createObjects();
      final bad = step(2, (db) {
        sql.forEach(db.execute);
      }, schema: steps.last.schema);
      expectRejected([...steps, bad], stateError(message));
    });
  }

  for (final (name, empty) in [('unversioned', 0), ('version 1', 1)]) {
    test('rejects dropping the empty entry table of a $name diary', () {
      raw((db) {
        db.execute(unversionedSchema);
        db.userVersion = empty;
      });
      final drop = step(1, (db) {
        db.execute('DROP TABLE entry');
      });
      expectRejected([...version1, drop], stateError('dropped a table'));
    });
  }

  test('rejects a declared change that gives another schema', () {
    final steps = createObjects();
    final bad = step(
      2,
      (db) {
        db.execute('DROP INDEX food_name');
      },
      schema: steps.last.schema,
      changes: {'index food_name'},
    );
    expectRejected([...steps, bad], stateError('declared schema'));
  });

  test('a declared rename keeps every record', () {
    createUnversioned();
    open();
    open(migrations: [...version1, rename(rebuild())]);
    expect(version(), 2);
    expect(
      raw(
        (db) => db
            .select(
              'SELECT legacy_id, local_date, name, grams, nutrients '
              'FROM entry ORDER BY legacy_id',
            )
            .rows,
      ),
      rows,
    );
    expect(stored('$path.v1.bak'), rows);
  });

  final badRenames = <String, (String, Migration)>{
    'loses a record': (
      'lost or altered',
      rename(rebuild(rows: '$copyRows WHERE id <> 7')),
    ),
    'duplicates a record': (
      'lost or altered',
      rename(rebuild(rows: '$copyRows UNION ALL $copyRows WHERE id = 2')),
    ),
    'alters a value': (
      'lost or altered',
      rename(rebuild(rows: copyRows.replaceFirst('name', 'upper(name)'))),
    ),
    'changes the type of a value': (
      'lost or altered',
      rename(
        rebuild(rows: copyRows.replaceFirst('name', 'CAST(name AS BLOB)')),
      ),
    ),
    'sets a wrong default': (
      'wrong new value',
      rename(rebuild(rows: copyRows.replaceFirst('unspecified', 'lunch'))),
    ),
    'duplicates an identifier': (
      'duplicate identifier',
      rename(
        rebuild(rows: copyRows.replaceFirst("'e' || id", "'same'")),
        idRule: '1',
      ),
    ),
    'gives another column definition': (
      'declared schema',
      rename(
        rebuild(
          table: rebuiltEntry.replaceFirst('meal TEXT NOT NULL', 'meal TEXT'),
        ),
      ),
    ),
    'leaves an old column unmapped': (
      'every column',
      rename(rebuild(), columns: {...kept}..remove('grams')),
    ),
    'leaves a new column undeclared': (
      'every column',
      rename(rebuild(), added: {'id': '1'}),
    ),
  };
  for (final MapEntry(key: name, value: (message, bad)) in badRenames.entries) {
    test('rejects a rename that $name', () {
      createUnversioned();
      open();
      expectRejected([...version1, bad], stateError(message));
      expect(stored(), rows);
      expect(stored('$path.v1.bak'), rows);
    });
  }

  // A current diary at version 1.
  void current() {
    createUnversioned();
    open();
  }

  // Writes first, so that a refusal has something to roll back.
  Migration writing(void Function(MigrationDb db) then) => step(1, (db) {
    db.execute('UPDATE entry SET grams = 1');
    then(db);
  });

  final reaches = <String, (Matcher, void Function(dynamic db))>{
    'clears the commit filter': (
      isA<NoSuchMethodError>(),
      (db) => db.commitFilter = null,
    ),
    'replaces the commit filter': (
      isA<NoSuchMethodError>(),
      (db) => db.commitFilter = () => true,
    ),
    'asks for the connection': (isA<NoSuchMethodError>(), (db) => db.database),
    'asks for the private connection': (
      isA<NoSuchMethodError>(),
      (db) => db._db,
    ),
    'casts to a connection': (isA<TypeError>(), (db) => db as Database),
  };
  for (final MapEntry(key: name, value: (error, reach)) in reaches.entries) {
    test('a step that $name is stopped', () {
      current();
      expectRejected([...version1, writing(reach)], error);
    });
  }

  final notAllowed = stateError('not allowed');
  final statements = <String, Matcher>{
    'BEGIN': notAllowed,
    'COMMIT': notAllowed,
    'END': notAllowed,
    'ROLLBACK': notAllowed,
    'SAVEPOINT a': notAllowed,
    'RELEASE a': notAllowed,
    'PRAGMA application_id = 7': notAllowed,
    'PRAGMA user_version = 9': notAllowed,
    "ATTACH ':memory:' AS other": notAllowed,
    'DETACH other': notAllowed,
    'VACUUM': notAllowed,
    'SELECT 1': notAllowed,
    '-- note\nCOMMIT': notAllowed,
    ' /* note */ commit': notAllowed,
    '; COMMIT': notAllowed,
    'UPDATE entry SET grams = 2; PRAGMA ignore_check_constraints = 1':
        notAllowed,
    'UPDATE entry SET grams = 2; COMMIT': isA<ArgumentError>(),
  };
  for (final MapEntry(key: sql, value: error) in statements.entries) {
    test('a step may not run ${jsonEncode(sql)}', () {
      current();
      expectRejected([...version1, writing((db) => db.execute(sql))], error);
    });
  }

  const conflict =
      "INSERT OR ROLLBACK INTO entry VALUES (1, 'd', 'n', 1, '{}')";
  test('a statement that rolls back ends the migration', () {
    current();
    expectRejected([
      ...version1,
      writing((db) => db.execute(conflict)),
    ], isA<SqliteException>());
  });

  test('a step cannot write on after its transaction was rolled back', () {
    current();
    expectRejected([
      ...version1,
      writing((db) {
        try {
          db.execute(conflict);
        } on SqliteException catch (_) {}
        db.execute('DELETE FROM entry');
      }),
    ], stateError('ended the transaction'));
  });

  test('a step may not leave a temporary object', () {
    current();
    expectRejected([
      ...version1,
      writing(
        (db) => db.execute(
          'CREATE TEMP TRIGGER t AFTER INSERT ON entry BEGIN SELECT 1; END',
        ),
      ),
    ], stateError('temporary object'));
  });

  test('a step cannot write after it has returned', () {
    late MigrationDb kept;
    open(
      migrations: [
        ...version1,
        step(1, (db) {
          kept = db;
        }),
      ],
    );
    expect(
      () => kept.execute('DELETE FROM entry'),
      throwsA(stateError('already finished')),
    );
  });

  const namesTable = 'CREATE TABLE names (entry_id INTEGER, name TEXT)';
  const fill = 'INSERT INTO names SELECT id, name FROM entry';
  const copy = {'id': 'entry_id', 'name': 'name'};
  Migration addNames(
    List<String> sql, {
    NewTable? declared = const NewTable.copiedFrom('entry', copy),
  }) => step(
    1,
    (db) {
      sql.forEach(db.execute);
    },
    schema: schemaAfter([namesTable]),
    changes: {'table names'},
    creates: {'names': ?declared},
  );

  test('a new table filled as declared is accepted', () {
    current();
    open(
      migrations: [
        ...version1,
        addNames([namesTable, fill]),
      ],
    );
    expect(version(), 2);
    expect(
      raw((db) => db.select('SELECT * FROM names ORDER BY entry_id').rows),
      [
        for (final row in rows) [row[0], row[2]],
      ],
    );
  });

  for (final (name, sql) in [
    ('left empty', [namesTable]),
    ('partly filled', [namesTable, '$fill WHERE id <> 7']),
    ('filled twice', [namesTable, fill, fill]),
    (
      'filled with other values',
      [namesTable, "INSERT INTO names SELECT id, 'x' FROM entry"],
    ),
  ]) {
    test('rejects a new table that should be filled but is $name', () {
      current();
      expectRejected([
        ...version1,
        addNames(sql),
      ], stateError('lost or altered'));
    });
  }

  // Every contract mistake is refused before the step runs.
  final entryColumns = {for (final c in kept.keys) c: c};
  Migration rewriting(Map<String, TableChange> tables, {Schema? schema}) =>
      step(
        1,
        (db) => throw UnsupportedError('the step ran'),
        schema: schema,
        tables: tables,
      );
  final contracts = <String, (String, Migration Function())>{
    'maps two columns to one': (
      'twice',
      () => rewriting({
        'entry': TableChange(kept: {...entryColumns, 'nutrients': 'name'}),
      }),
    ),
    'both keeps and adds a column': (
      'twice',
      () => rewriting({
        'entry': TableChange(kept: entryColumns, added: {'name': '1'}),
      }),
    ),
    'leaves a column unmapped': (
      'every column',
      () => rewriting({
        'entry': TableChange(kept: {...entryColumns}..remove('grams')),
      }),
    ),
    'maps a column that is not there': (
      'every column',
      () => rewriting({
        'entry': TableChange(kept: {...entryColumns, 'meal': 'meal'}),
      }),
    ),
    'maps to a column that is not there': (
      'every column',
      () => rewriting({
        'entry': TableChange(kept: {...entryColumns, 'grams': 'weight'}),
      }),
    ),
    'names a missing identifier': (
      'missing identifier',
      () => rewriting({
        'entry': TableChange(kept: entryColumns, unique: ['uuid']),
      }),
    ),
    'rewrites a table that is not there': (
      'not there',
      () => rewriting({'food': const TableChange()}),
    ),
    'changes columns without saying how': (
      'without saying how',
      () => rewriting(
        {},
        schema: schemaAfter(['ALTER TABLE entry ADD COLUMN meal TEXT']),
      ),
    ),
    'creates a table without declaring it': (
      'tables it creates',
      () => addNames([namesTable], declared: null),
    ),
    'copies from a missing table': (
      'missing table',
      () => addNames([], declared: const NewTable.copiedFrom('food', copy)),
    ),
    'copies a missing column': (
      'missing columns',
      () => addNames(
        [],
        declared: const NewTable.copiedFrom('entry', {'uuid': 'entry_id'}),
      ),
    ),
    'copies two columns into one': (
      'twice',
      () => addNames(
        [],
        declared: const NewTable.copiedFrom('entry', {
          'id': 'name',
          'name': 'name',
        }),
      ),
    ),
    'leaves a column of a new table unfilled': (
      'every column',
      () => addNames(
        [],
        declared: const NewTable.copiedFrom('entry', {'id': 'entry_id'}),
      ),
    ),
  };
  for (final MapEntry(key: name, value: (message, bad)) in contracts.entries) {
    test('rejects a contract that $name', () {
      current();
      expectRejected([...version1, bad()], stateError(message));
    });
  }

  // Adds a column to entry, then fills it with [value].
  Migration addColumn(String definition, int value) {
    final add = 'ALTER TABLE entry ADD COLUMN extra $definition';
    return step(
      1,
      (db) {
        db
          ..execute(add)
          ..execute('UPDATE entry SET extra = $value');
      },
      schema: schemaAfter([add]),
      changes: {'table entry'},
      tables: {
        'entry': const TableChange(
          kept: {
            'id': 'id',
            'day': 'day',
            'name': 'name',
            'grams': 'grams',
            'nutrients': 'nutrients',
          },
          added: {'extra': 'extra IS NOT NULL'},
        ),
      },
    );
  }

  test('broken references roll the migration back', () {
    current();
    const definition = 'INTEGER REFERENCES entry(id)';
    expectRejected([
      ...version1,
      addColumn(definition, 999),
    ], stateError('references'));

    open(migrations: [...version1, addColumn(definition, 1)]);
    expect(version(), 2);
  });

  test('a diary that fails its integrity check is not migrated', () {
    current();
    raw((db) {
      db
        ..execute('CREATE TABLE checked (x INTEGER CHECK (x > 0))')
        ..execute('PRAGMA ignore_check_constraints = 1')
        ..execute('INSERT INTO checked VALUES (-1)');
    });
    var ran = false;
    final before = file.readAsBytesSync();
    expect(
      () => open(
        migrations: [
          ...version1,
          step(1, (db) {
            ran = true;
          }),
        ],
      ),
      throwsA(stateError('integrity check')),
    );
    expect((ran, version()), (false, 1));
    expect(file.readAsBytesSync(), before);
  });

  test('a current diary with its declared schema opens', () {
    final steps = createObjects();
    open(migrations: steps);
    expect(version(), 2);
    expect(names(), ['diary.db']);
  });

  const changedSchemas = <String, List<String>>{
    'an extra column': ['ALTER TABLE entry ADD COLUMN note TEXT'],
    'an extra index': ['CREATE INDEX i ON entry(day)'],
    'an extra view': ['CREATE VIEW v AS SELECT day FROM entry'],
    'an extra trigger': [
      'CREATE TRIGGER t AFTER INSERT ON entry BEGIN SELECT 1; END',
    ],
    'an extra table': ['CREATE TABLE extra (x)'],
    'a missing constraint': [
      'DROP TABLE entry',
      'CREATE TABLE entry (id INTEGER PRIMARY KEY, day TEXT, name TEXT, '
          'grams REAL, nutrients TEXT)',
    ],
    'no entry table': ['DROP TABLE entry'],
  };
  for (final MapEntry(key: name, value: sql) in changedSchemas.entries) {
    for (final from in [0, 1]) {
      test('a version $from diary with $name is refused', () {
        createUnversioned();
        raw((db) {
          sql.forEach(db.execute);
          db.userVersion = from;
        });
        // Dropping the only table of version 0 leaves an empty database.
        if (from == 0 && name == 'no entry table') {
          expect(
            () => Diary.open(path, key, mustExist: true, migrations: version1),
            throwsStateError,
          );
          return;
        }
        // Refused on opening, so no backup is made.
        final before = file.readAsBytesSync();
        expect(open, throwsA(stateError('diary schema')));
        expect(file.readAsBytesSync(), before);
        expect(backup.existsSync(), false);
      });
    }
  }

  // Each would be accepted as a `void` callback and commit too early.
  Future<void> namedFuture(MigrationDb db) async {}
  void namedVoid(MigrationDb db) async {}
  Stream<void> namedStream(MigrationDb db) async* {}
  Iterable<void> namedIterable(MigrationDb db) sync* {}
  for (final (name, dynamic bad) in <(String, dynamic)>[
    ('an async closure', (MigrationDb db) async {}),
    ('a named async function', namedFuture),
    ('a named async void function', namedVoid),
    ('an async* function', namedStream),
    ('a sync* function', namedIterable),
    ('a void function', (MigrationDb db) => db.execute('DELETE FROM entry')),
  ]) {
    test('$name cannot be a migration step', () {
      expect(
        () => Migration(from: 1, to: 2, apply: bad, schema: const {}),
        throwsA(isA<TypeError>()),
      );
    });
  }

  Future<void> later(MigrationDb db) async {
    await null;
    db.execute('UPDATE entry SET grams = 2');
  }

  final deferrals = <String, void Function(MigrationDb)>{
    'calls an async helper': later,
    'loops with an async body': (db) {
      Future<void> one(int _) async => later(db);
      [1, 2].forEach(one);
    },
    'schedules a microtask': (db) {
      Future<void>.microtask(() => db.execute('DELETE FROM entry'));
    },
    'starts a future': (db) {
      Future<void>(() => db.execute('DELETE FROM entry'));
    },
    'delays work': (db) {
      Future<void>.delayed(
        const Duration(seconds: 1),
        () => db.execute('DELETE FROM entry'),
      );
    },
    'starts a periodic timer': (db) {
      Timer.periodic(const Duration(seconds: 1), (_) {});
    },
  };
  for (final MapEntry(key: name, value: defer) in deferrals.entries) {
    test('rejects a step that $name', () {
      current();
      expectRejected([...version1, writing(defer)], stateError('later'));
    });
  }

  // Fails on the last row, after the earlier rows were updated.
  const stop =
      'CREATE TRIGGER stop BEFORE UPDATE ON entry WHEN old.id = 9 BEGIN '
      "SELECT RAISE(FAIL, 'stop'); END";
  const addExtra = 'ALTER TABLE entry ADD COLUMN extra INTEGER';

  test('the failing trigger leaves its statement half done', () {
    final db = sqlite3.openInMemory()
      ..execute(unversionedSchema)
      ..execute("INSERT INTO entry VALUES (1, 'd', 'n', 1, '{}')")
      ..execute("INSERT INTO entry VALUES (9, 'd', 'n', 1, '{}')")
      ..execute(stop);
    expect(
      () => db.execute('UPDATE entry SET grams = 5'),
      throwsA(isA<SqliteException>()),
    );
    expect(db.select('SELECT grams FROM entry ORDER BY id').rows, [
      [5.0],
      [1.0],
    ]);
    db.close();
  });

  // Its condition accepts the half-filled column, so only the failure stops it.
  Migration filling(void Function(MigrationDb db, String update) run) => step(
    1,
    (db) {
      db
        ..execute(addExtra)
        ..execute(stop);
      run(db, 'UPDATE entry SET extra = id');
      db.execute('DROP TRIGGER stop');
    },
    schema: schemaAfter([addExtra]),
    changes: {'table entry'},
    tables: {
      'entry': TableChange(
        kept: entryColumns,
        added: {'extra': 'extra IS NULL OR extra = id'},
      ),
    },
  );

  test('a caught statement failure cannot commit, and a retry works', () {
    current();
    var caught = 0;
    expectRejected([
      ...version1,
      filling((db, update) {
        try {
          db.execute(update);
        } on SqliteException catch (_) {
          caught++;
        }
      }),
    ], stateError('caught a failed statement'));
    expect(caught, 1);
    final backup = File('$path.v1.bak').readAsBytesSync();

    open(
      migrations: [
        ...version1,
        filling((db, update) {
          db.execute('DROP TRIGGER stop');
          db.execute(update);
          db.execute(stop);
        }),
      ],
    );
    expect(version(), 2);
    expect(File('$path.v1.bak').readAsBytesSync(), backup);
    expect(File('$path.v1.bak.1').existsSync(), false);
  });

  test('an uncaught failure after successful writes rolls back', () {
    current();
    expectRejected([
      ...version1,
      filling((db, update) => db.execute(update)),
    ], isA<SqliteException>());
  });

  test('a caught refusal cannot commit', () {
    current();
    expectRejected([
      ...version1,
      writing((db) {
        try {
          db.execute('VACUUM');
        } on StateError catch (_) {}
      }),
    ], stateError('caught a failed statement'));
  });

  // Each source exists before the step runs, so nothing about it is guarded.
  // [fire] makes it deliver afterwards.
  for (final (name, make)
      in <
        (
          String,
          ({void Function(void Function()) wait, void Function() fire})
          Function(),
        )
      >[
        (
          'calls then on a completed future',
          () {
            final done = Future<void>.value();
            return (wait: (work) => done.then((_) => work()), fire: () {});
          },
        ),
        (
          'awaits a completed future',
          () {
            final done = Future<void>.value();
            return (
              wait: (work) {
                Future<void> later() async {
                  await done;
                  work();
                }

                later();
              },
              fire: () {},
            );
          },
        ),
        (
          'awaits a future that completes later',
          () {
            final source = Completer<void>();
            return (
              wait: (work) {
                Future<void> later() async {
                  await source.future;
                  work();
                }

                later();
              },
              fire: source.complete,
            );
          },
        ),
        (
          'calls then on a future that fails later',
          () {
            final source = Completer<void>();
            return (
              wait: (work) => source.future.then(
                (_) => work(),
                onError: (Object _) => work(),
              ),
              fire: () => source.completeError(StateError('outside')),
            );
          },
        ),
        (
          'listens to a stream',
          () {
            final source = StreamController<void>.broadcast();
            return (
              wait: (work) => source.stream.listen((_) => work()),
              fire: () => source.add(null),
            );
          },
        ),
        (
          'listens to a stream that delivers at once',
          () {
            final source = StreamController<void>.broadcast(sync: true);
            return (
              wait: (work) {
                source.stream.listen((_) => work());
                source.add(null);
              },
              fire: () => source.add(null),
            );
          },
        ),
      ]) {
    test('a step that $name is refused and its work never runs', () async {
      current();
      final source = make();
      var ran = false;
      // The condition accepts the unfilled column: only the guard stops this.
      final bad = step(
        1,
        (db) {
          db.execute(addExtra);
          source.wait(() {
            ran = true;
            db.execute('UPDATE entry SET extra = id');
          });
        },
        schema: schemaAfter([addExtra]),
        changes: {'table entry'},
        tables: {
          'entry': TableChange(
            kept: entryColumns,
            added: {'extra': 'extra IS NULL OR extra = id'},
          ),
        },
      );
      final before = file.readAsBytesSync();
      expectRejected([...version1, bad], stateError('later'));
      final backup = File('$path.v1.bak').readAsBytesSync();

      source.fire();
      await Future<void>.delayed(Duration.zero);

      expect(ran, false);
      open();
      expect(version(), 1);
      expect(file.readAsBytesSync(), before);
      expect(File('$path.v1.bak').readAsBytesSync(), backup);
    });
  }

  test('a callback made outside the step cannot write afterwards', () async {
    current();
    final handle = Completer<MigrationDb>();
    Object? refused;
    handle.future.then((db) {
      try {
        db.execute('DELETE FROM entry');
      } catch (e) {
        refused = e;
      }
    });
    // Accepted: the step leaves nothing of its own behind.
    open(
      migrations: [
        ...version1,
        step(1, (db) {
          handle.complete(db);
        }),
      ],
    );
    final after = file.readAsBytesSync();

    await Future<void>.delayed(Duration.zero);

    expect(refused, stateError('already finished'));
    expect(file.readAsBytesSync(), after);
  });

  // These use a stand-in database: SQL that got past the check would be seen
  // by it, and never reaches SQLite.
  void expectNotPassedOn(String sql) {
    final spy = SpyDatabase();
    final db = MigrationDb(spy);
    expect(() => db.execute(sql), throwsA(stateError('not allowed')));
    expect(spy.calls, isEmpty);
    expect(db.failed, true);
  }

  test('the stand-in sees a statement that is allowed', () {
    final spy = SpyDatabase();
    expect(
      () => MigrationDb(spy).execute('DELETE FROM entry'),
      throwsNoSuchMethodError,
    );
    expect(spy.calls, [#prepare]);
  });

  for (final sql in [
    'UPDATE entry SET grams = 9;\u0000 DELETE FROM entry',
    'UPDATE entry SET grams = 9\u0000 DELETE FROM entry',
    'UPDATE entry SET grams = 9;\u0000',
    'UPDATE entry SET grams = 9\u0000',
    "UPDATE entry SET name = '\u0000'",
    '\u0000UPDATE entry SET grams = 9',
  ]) {
    test('never passes on NUL in ${jsonEncode(sql)}', () {
      expectNotPassedOn(sql);
    });
  }

  for (final sql in [
    "UPDATE entry SET grams = sqlite3mc_config('cipher')",
    "UPDATE entry SET grams = SQLite3MC_Config ('cipher', 'aes256cbc')",
    "UPDATE entry SET grams = \"sqlite3mc_config\"('cipher')",
    "UPDATE entry SET grams = [sqlite3mc_config]('cipher')",
    "UPDATE entry SET grams = `sqlite3mc_config`/**/('cipher')",
    "DELETE FROM entry WHERE sqlite3mc_config('cipher') IS NULL",
    'CREATE TRIGGER t AFTER INSERT ON entry BEGIN '
        "SELECT sqlite3mc_config('cipher'); END",
    "CREATE VIEW v AS SELECT sqlite3mc_config('cipher')",
    'CREATE TABLE t (x DEFAULT (sqlite3mc_version()))',
  ]) {
    test('never passes on ${jsonEncode(sql)}', () {
      expectNotPassedOn(sql);
    });
  }

  test('every encryption function the library lists is refused', () {
    final memory = sqlite3.openInMemory();
    final names = {
      for (final row in memory.select(
        'SELECT name FROM pragma_function_list '
        "WHERE name LIKE '%sqlite3mc%' OR name LIKE '%cipher%' "
        "OR name LIKE '%key%' OR name LIKE '%codec%'",
      ))
        row['name'] as String,
    };
    memory.close();
    expect(names, containsAll(['sqlite3mc_config', 'sqlite3mc_codec_data']));
    for (final name in names) {
      expectNotPassedOn('UPDATE entry SET grams = $name()');
    }
  });

  test('a refused encryption call leaves the diary as it was', () {
    current();
    expectRejected([
      ...version1,
      writing(
        (db) =>
            db.execute("UPDATE entry SET grams = sqlite3mc_config('cipher')"),
      ),
    ], stateError('not allowed'));
  });

  test('steps that are out of order are refused', () {
    expect(() => open(migrations: [step(1, (db) {})]), throwsArgumentError);
    expect(file.existsSync(), false);
  });

  const writes = [
    "INSERT INTO entry VALUES (20, 'd', 'other', 1, '{}')",
    "UPDATE entry SET name = 'changed'",
    'DELETE FROM entry',
  ];

  // What another connection gets when it tries to write: 5 is "busy".
  List<int> attempts() => [
    for (final sql in writes)
      raw((db) {
        try {
          db.execute(sql);
          return 0;
        } on SqliteException catch (e) {
          return e.resultCode;
        }
      }),
  ];

  void write() => raw((db) => db.execute(writes.first));

  test('nothing else can write from before the backup until the commit', () {
    createUnversioned();
    open();
    final seen = <List<int>>[];
    Diary.open(
      path,
      key,
      backups: Watching(() => seen.add(attempts())),
      migrations: [
        ...version1,
        step(1, (db) {
          seen.add(attempts());
        }),
      ],
    ).close();
    // Before the copy, after it, after the rename and inside the step.
    expect(seen, List.filled(4, [5, 5, 5]));
    expect(stored('$path.v1.bak'), rows);
    expect(stored(), rows);
    write();
    expect(stored(), hasLength(rows.length + 1));
  });

  for (final (name, backups, migrate) in [
    (
      'the step fails',
      const BackupFiles(),
      (MigrationDb db) => throw StateError('x'),
    ),
    (
      'the backup cannot be verified',
      FakeFiles(onCopy: (from, to) => to.writeAsStringSync('bad')),
      (MigrationDb db) {},
    ),
  ]) {
    test('another connection can write again after $name', () {
      createUnversioned();
      expect(
        () => Diary.open(
          path,
          key,
          backups: backups,
          migrations: [
            step(0, (db) {
              migrate(db);
            }),
          ],
        ),
        throwsStateError,
      );
      expect(version(), 0);
      expect(stored(), rows);
      write();
    });
  }

  test('no migration while another connection holds the write lock', () {
    createUnversioned();
    final other = sqlite3.open(path)..execute("PRAGMA key = '$key'");
    other.execute('BEGIN IMMEDIATE');
    expect(open, throwsA(isA<SqliteException>()));
    expect(names().where((n) => n.contains('.bak')), isEmpty);
    other
      ..execute('ROLLBACK')
      ..close();
    expect(version(), 0);
    open();
    expect(version(), 1);
  });

  test('no commit while another connection is still reading', () {
    createUnversioned();
    final other = sqlite3.open(path)..execute("PRAGMA key = '$key'");
    other
      ..execute('BEGIN')
      ..select('SELECT * FROM entry');
    expect(open, throwsA(isA<SqliteException>()));
    other
      ..execute('COMMIT')
      ..close();
    expect(version(), 0);
    expect(stored(), rows);
    write();
  });

  test('the diary uses a rollback journal', () {
    open();
    expect(
      raw((db) => db.select('PRAGMA journal_mode').first.values.first),
      'delete',
    );
  });

  test('a backup holds records that are still only in the WAL', () {
    createUnversioned();
    final other = sqlite3.open(path)..execute("PRAGMA key = '$key'");
    other
      ..execute('PRAGMA journal_mode = wal')
      ..execute('PRAGMA wal_autocheckpoint = 0')
      ..execute(writes.first);
    expect(File('$path-wal').lengthSync(), greaterThan(0));
    final before = other.select('SELECT * FROM entry ORDER BY id').rows;
    open();
    other.close();
    expect(before, hasLength(rows.length + 1));
    expect(stored('$path.v0.bak'), before);
    expect(stored(), before);
  });
}
