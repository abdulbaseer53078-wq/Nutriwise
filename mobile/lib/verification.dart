/// Compares databases one row at a time, so that memory does not grow with the
/// number of rows. Only reads. Every statement is closed, also on failure.
library;

import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:sqlite3/sqlite3.dart';

/// A table's columns (null is the hidden row number), the matching SQL to select
/// them and the order that puts its rows the same way every time.
typedef TableShape = ({
  List<String?> columns,
  List<String> select,
  String orderBy,
});

/// A name as SQL. Backticks, so that a missing column is an error: SQLite would
/// read a missing "name" as text.
String quoted(String name) => '`${name.replaceAll('`', '``')}`';

/// Version and header settings.
List<Object?> headerOf(Database db) => [
  db.userVersion,
  for (final name in ['application_id', 'encoding'])
    db.select('PRAGMA $name').first.values.first,
];

/// Every table by name. Throws on anything that cannot be compared exactly.
Map<String, TableShape> tablesOf(Database db) {
  // Virtual tables keep data where a row by row comparison cannot see it.
  final unsupported = db.select(
    "SELECT 1 FROM pragma_table_list WHERE schema = 'main' "
    "AND type IN ('virtual', 'shadow')",
  );
  if (unsupported.isNotEmpty) {
    throw StateError('Diary has tables that cannot be compared');
  }
  final tables = <String, TableShape>{};
  for (final object in db.select(
    "SELECT name FROM sqlite_master WHERE type = 'table' ORDER BY name",
  )) {
    final name = object['name'] as String;
    final info = db.select('PRAGMA table_xinfo(${quoted(name)})');
    final columns = [for (final c in info) c['name'] as String];
    final withoutRowid = db.select(
      "SELECT wr FROM pragma_table_list WHERE schema = 'main' AND name = ?",
      [name],
    ).first['wr'];
    if (withoutRowid == 0) {
      // The hidden row number is data too.
      final rowid = _rowid(columns);
      tables[name] = (
        columns: [null, ...columns],
        select: [rowid, ...columns.map(quoted)],
        orderBy: rowid,
      );
    } else {
      final key = info.where((c) => c['pk'] != 0).toList()
        ..sort((a, b) => (a['pk'] as int).compareTo(b['pk'] as int));
      tables[name] = (
        columns: columns,
        select: columns.map(quoted).toList(),
        orderBy: [for (final c in key) quoted(c['name'] as String)].join(', '),
      );
    }
  }
  return tables;
}

/// A name under which SQLite gives the hidden row number of a table with
/// [columns]. Throws if the columns have taken all of them.
String _rowid(Iterable<String?> columns) {
  final taken = {for (final c in columns) c?.toLowerCase()};
  return ['_rowid_', 'rowid', 'oid'].firstWhere((n) => !taken.contains(n));
}

/// [columns] as SQL; null is the hidden row number.
List<String> _select(Database db, String table, List<String?> columns) {
  if (!columns.contains(null)) {
    return [for (final c in columns) quoted(c!)];
  }
  final all = db.select('PRAGMA table_xinfo(${quoted(table)})');
  final rowid = _rowid([for (final c in all) c['name'] as String]);
  return [for (final c in columns) c == null ? rowid : quoted(c)];
}

/// The positions in [columns] of values that are never empty or repeated: the
/// hidden row number, an integer primary key, or the primary key of a table
/// without row numbers. Throws if [columns] holds none, as rows could then
/// only be put in order by sorting them all in memory.
List<int> keyOf(Database db, String table, List<String?> columns) {
  if (columns.contains(null)) return [columns.indexOf(null)];
  final key = db.select(
    'SELECT name FROM pragma_table_xinfo(?) WHERE pk > 0 ORDER BY pk',
    [table],
  );
  final positions = [for (final c in key) columns.indexOf(c['name'] as String)];
  final withoutRowid = db.select(
    "SELECT wr FROM pragma_table_list WHERE schema = 'main' AND name = ?",
    [table],
  ).first['wr'];
  // A primary key with no index of its own is the row number itself.
  final isRowid =
      positions.length == 1 &&
      db.select("SELECT 1 FROM pragma_index_list(?) WHERE origin = 'pk'", [
        table,
      ]).isEmpty;
  if ((withoutRowid != 1 && !isRowid) ||
      positions.isEmpty ||
      positions.contains(-1)) {
    throw StateError('Diary table $table has no key to compare rows by');
  }
  return positions;
}

/// Each value with its storage type; text as its stored bytes, so that nothing
/// is lost in conversion.
String _sql(String table, List<String> select) {
  final values = [
    for (final c in select)
      "typeof($c), CASE WHEN typeof($c) = 'text' "
          'THEN CAST($c AS BLOB) ELSE $c END',
  ].join(', ');
  return 'SELECT $values FROM ${quoted(table)}';
}

/// SHA-256 over a table: its name, its column names in order, then every value
/// of every row in the order of [key], and the number of rows. Each item is a
/// tag, a length and that many bytes, so that different tables never give the
/// same input. SHA-256 makes it practically impossible to find two inputs with
/// one digest; it does not rule it out.
///
/// [columns] and [key] are as in [keyOf]. [asTable] and [asColumns] name the
/// data in place of the real names, to compare it with where it came from.
String fingerprint(
  Database db,
  String table,
  List<String?> columns, {
  required List<int> key,
  String? asTable,
  List<String?>? asColumns,
}) {
  late Digest digest;
  final sink = sha256.startChunkedConversion(
    ChunkedConversionSink<Digest>.withCallback((d) => digest = d.single),
  );
  final number = ByteData(8);
  void add(String tag, [List<int> bytes = const []]) {
    final header = ByteData(9)
      ..setUint8(0, tag.codeUnitAt(0))
      ..setUint64(1, bytes.length);
    sink.add(header.buffer.asUint8List());
    // In pieces, so that the hash holds no second copy of a large value.
    for (var i = 0; i < bytes.length; i += 65536) {
      final end = min(i + 65536, bytes.length);
      sink.add(
        bytes is Uint8List
            ? Uint8List.sublistView(bytes, i, end)
            : bytes.sublist(i, end),
      );
    }
  }

  void addNumber(String tag) => add(tag, number.buffer.asUint8List());

  add('t', utf8.encode(asTable ?? table));
  for (final column in asColumns ?? columns) {
    column == null ? add('h') : add('c', utf8.encode(column));
  }
  final select = _select(db, table, columns);
  final statement = db.prepare(
    '${_sql(table, select)} ORDER BY ${[for (final i in key) select[i]].join(', ')}',
  );
  var rows = 0;
  try {
    final cursor = statement.selectCursor();
    while (cursor.moveNext()) {
      final values = cursor.current.values;
      add('r');
      for (var i = 0; i < values.length; i += 2) {
        final value = values[i + 1];
        switch (values[i]) {
          case 'null':
            add('N');
          case 'integer':
            number.setInt64(0, value as int);
            addNumber('I');
          case 'real':
            number.setFloat64(0, value as double);
            addNumber('R');
          case 'text':
            add('T', value as Uint8List);
          default:
            add('B', value as Uint8List);
        }
      }
      rows++;
    }
  } finally {
    statement.close();
  }
  number.setInt64(0, rows);
  addNumber('e');
  sink.close();
  return digest.toString();
}

bool _sameValue(Object? a, Object? b) {
  if (a is Uint8List) {
    if (b is! Uint8List || a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }
  // As text, so that 0.0 and -0.0 differ.
  return a is double ? b is double && '$a' == '$b' : a == b;
}

bool _sameRows(Database a, Database b, String sql) {
  final first = a.prepare(sql);
  try {
    final second = b.prepare(sql);
    try {
      final one = first.selectCursor(), two = second.selectCursor();
      while (true) {
        final more = one.moveNext();
        if (two.moveNext() != more) return false;
        if (!more) return true;
        final x = one.current.values, y = two.current.values;
        for (var i = 0; i < x.length; i++) {
          if (!_sameValue(x[i], y[i])) return false;
        }
      }
    } finally {
      second.close();
    }
  } finally {
    first.close();
  }
}

/// Whether [a] and [b] are logically equal: version, header settings, every
/// schema object and every row with its row number.
bool sameDatabase(Database a, Database b) {
  if (jsonEncode(headerOf(a)) != jsonEncode(headerOf(b))) return false;
  String schema(Database db) => jsonEncode([
    for (final row in db.select(
      'SELECT type, name, tbl_name, sql FROM sqlite_master '
      'ORDER BY type, name',
    ))
      row.values,
  ]);
  if (schema(a) != schema(b)) return false;
  final tables = tablesOf(a);
  final others = tablesOf(b);
  if (tables.length != others.length) return false;
  for (final MapEntry(key: name, value: table) in tables.entries) {
    final other = others[name];
    if (other == null ||
        jsonEncode(table.columns) != jsonEncode(other.columns) ||
        !_sameRows(
          a,
          b,
          '${_sql(name, table.select)} ORDER BY ${table.orderBy}',
        )) {
      return false;
    }
  }
  return true;
}
