import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

import 'package:flutter_test/flutter_test.dart';
import 'package:kinesis/verification.dart';
import 'package:sqlite3/sqlite3.dart';

const base = [
  'CREATE TABLE t (id INTEGER PRIMARY KEY, v)',
  'CREATE TABLE loose (v)',
  'CREATE TABLE empty (v TEXT)',
  'CREATE TABLE keyed (a TEXT, b INTEGER, PRIMARY KEY (b, a)) WITHOUT ROWID',
  "INSERT INTO t VALUES (1, 'दाल'), (2, 1), (3, 1.5), (4, x'00ff'), (5, NULL)",
  "INSERT INTO loose VALUES ('same'), ('same'), ('other')",
  "INSERT INTO keyed VALUES ('x', 2), ('y', 1)",
];

Database build([List<String> more = const []]) {
  final db = sqlite3.openInMemory();
  [...base, ...more].forEach(db.execute);
  return db;
}

bool same(List<String> change, [List<String> start = const []]) {
  final a = build(start), b = build([...start, ...change]);
  try {
    return sameDatabase(a, b);
  } finally {
    a.close();
    b.close();
  }
}

/// The documented fingerprint input, written out independently.
List<int> framed(
  String table,
  List<String?> columns,
  List<List<Object?>> rows,
) {
  final out = BytesBuilder();
  List<int> eight(void Function(ByteData) set) {
    final data = ByteData(8);
    set(data);
    return data.buffer.asUint8List();
  }

  void item(String tag, [List<int> bytes = const []]) => out
    ..add(utf8.encode(tag))
    ..add(eight((d) => d.setUint64(0, bytes.length)))
    ..add(bytes);
  item('t', utf8.encode(table));
  for (final c in columns) {
    c == null ? item('h') : item('c', utf8.encode(c));
  }
  for (final row in rows) {
    item('r');
    for (final v in row) {
      switch (v) {
        case null:
          item('N');
        case int():
          item('I', eight((d) => d.setInt64(0, v)));
        case double():
          item('R', eight((d) => d.setFloat64(0, v)));
        case String():
          item('T', utf8.encode(v));
        default:
          item('B', v as List<int>);
      }
    }
  }
  item('e', eight((d) => d.setInt64(0, rows.length)));
  return out.takeBytes();
}

String of(Database db, String table, List<String?> columns) =>
    fingerprint(db, table, columns, key: keyOf(db, table, columns));

void main() {
  final inputs = <String, List<Object?>>{
    'an empty table': [],
    'a short row': ['abc'],
    'every storage type': [null, -5, 1.5, 'दाल\u0000x', Uint8List(3)],
    'many blocks': [for (var i = 0; i < 200; i++) 'value $i'],
    'large values': ['a' * 200000, Uint8List(3000000)..[2999999] = 1],
  };
  for (final MapEntry(key: name, value: values) in inputs.entries) {
    test('the fingerprint of $name is SHA-256 of the documented input', () {
      final db = sqlite3.openInMemory()
        ..execute('CREATE TABLE t (id INTEGER PRIMARY KEY, v)');
      for (final (i, v) in values.indexed) {
        db.execute('INSERT INTO t VALUES (?, ?)', [i, v]);
      }
      final expected = sha256.convert(
        framed(
          't',
          ['id', 'v'],
          [
            for (final (i, v) in values.indexed) [i, v],
          ],
        ),
      );
      expect(of(db, 't', ['id', 'v']), expected.toString());
      expect(of(db, 't', ['id', 'v']), expected.toString());
      db.close();
    });
  }

  test('a fingerprint holds the table, column names and their order', () {
    final db = sqlite3.openInMemory();
    for (final table in [
      'a (id INTEGER PRIMARY KEY, x, y)',
      'b (id INTEGER '
          'PRIMARY KEY, x, y)',
      'c (id INTEGER PRIMARY KEY, p, q)',
    ]) {
      db.execute('CREATE TABLE $table');
      db.execute("INSERT INTO ${table[0]} VALUES (1, 'same', 'same')");
    }
    final a = of(db, 'a', ['id', 'x', 'y']);
    expect(of(db, 'b', ['id', 'x', 'y']), isNot(a));
    expect(of(db, 'c', ['id', 'p', 'q']), isNot(a));
    expect(of(db, 'a', ['id', 'y', 'x']), isNot(a));
    expect(of(db, 'a', [null, 'x', 'y']), isNot(a));
    // Named as where the data came from, the same data matches.
    expect(
      fingerprint(
        db,
        'c',
        ['id', 'p', 'q'],
        key: [0],
        asTable: 'a',
        asColumns: ['id', 'x', 'y'],
      ),
      a,
    );
    db.close();
  });

  test('only a key that needs no sorting orders the rows', () {
    final db = build([
      'CREATE TABLE named (a TEXT PRIMARY KEY, v)',
      'CREATE TABLE down (id INTEGER PRIMARY KEY DESC, v)',
    ]);
    expect(keyOf(db, 't', ['v', 'id']), [1]);
    expect(keyOf(db, 'loose', ['v', null]), [1]);
    expect(keyOf(db, 'keyed', ['a', 'b']), [1, 0]);
    for (final (table, columns) in [
      ('t', ['v']),
      ('loose', ['v']),
      ('keyed', ['a']),
      ('named', ['a', 'v']),
      ('down', ['id', 'v']),
    ]) {
      expect(() => keyOf(db, table, columns), throwsStateError);
    }
    // The order the comparison asks for is the order the table is stored in.
    final plan = db.select(
      'EXPLAIN QUERY PLAN SELECT typeof(`id`), `v` FROM t ORDER BY `id`',
    );
    expect('${plan.rows}', isNot(contains('TEMP B-TREE')));
    db.close();
  });

  test('a large blob is compared to its last byte', () {
    Database blob(int last) => sqlite3.openInMemory()
      ..execute('CREATE TABLE t (id INTEGER PRIMARY KEY, v BLOB)')
      ..execute('INSERT INTO t VALUES (1, ?)', [
        Uint8List(8000000)..[7999999] = last,
      ]);
    final a = blob(1), same = blob(1), other = blob(2);
    expect(sameDatabase(a, same), true);
    expect(sameDatabase(a, other), false);
    expect(of(same, 't', ['id', 'v']), of(a, 't', ['id', 'v']));
    expect(of(other, 't', ['id', 'v']), isNot(of(a, 't', ['id', 'v'])));
    for (final db in [a, same, other]) {
      db.close();
    }
  });

  test('identical databases are equal, empty tables included', () {
    expect(same([]), true);
  });

  test('the order rows were written in does not matter', () {
    final a = build(), b = build(['DELETE FROM keyed']);
    b.execute("INSERT INTO keyed VALUES ('y', 1), ('x', 2)");
    expect(sameDatabase(a, b), true);
    a.close();
    b.close();
  });

  final differences = <String, List<String>>{
    'a changed value': ["UPDATE t SET v = 'दाल ' WHERE id = 1"],
    'a missing row': ['DELETE FROM t WHERE id = 5'],
    'a missing first row': ['DELETE FROM t WHERE id = 1'],
    'an extra row': ["INSERT INTO t VALUES (6, 'x')"],
    'a duplicated row': ["INSERT INTO loose VALUES ('same')"],
    'one duplicate swapped for another': [
      "UPDATE loose SET v = 'other' WHERE rowid = 2",
    ],
    'a changed row number': ['UPDATE t SET id = 9 WHERE id = 5'],
    'a changed hidden row number': [
      'UPDATE loose SET rowid = 9 WHERE rowid = 3',
    ],
    'an integer turned into a real': ['UPDATE t SET v = 1.0 WHERE id = 2'],
    'an integer turned into text': ["UPDATE t SET v = '1' WHERE id = 2"],
    'an integer turned into a blob': ["UPDATE t SET v = x'31' WHERE id = 2"],
    'one changed byte of a blob': ["UPDATE t SET v = x'00fe' WHERE id = 4"],
    'a blob turned into text': [
      "UPDATE t SET v = CAST(x'00ff' AS TEXT) WHERE id = 4",
    ],
    'null turned into empty text': ["UPDATE t SET v = '' WHERE id = 5"],
    'text after a zero byte': [
      "UPDATE t SET v = CAST(x'610062' AS TEXT) WHERE id = 1",
    ],
    'a row in a table that was empty': ["INSERT INTO empty VALUES ('x')"],
    'a changed row of a table without row numbers': [
      "UPDATE keyed SET a = 'z' WHERE b = 1",
    ],
    'another version': ['PRAGMA user_version = 3'],
    'another application id': ['PRAGMA application_id = 3'],
    'another table': ['CREATE TABLE more (v)'],
    'another index': ['CREATE INDEX i ON t (v)'],
    'another view': ['CREATE VIEW w AS SELECT v FROM t'],
  };
  for (final MapEntry(key: name, value: change) in differences.entries) {
    test('$name is detected, from either side', () {
      final a = build(), b = build(change);
      expect(sameDatabase(a, b), false);
      expect(sameDatabase(b, a), false);
      a.close();
      b.close();
    });
  }

  test('a fingerprint ignores insert order but counts every copy', () {
    String print(List<Object?> values) {
      final db = sqlite3.openInMemory()..execute('CREATE TABLE t (v)');
      for (final v in values) {
        db.execute('INSERT INTO t VALUES (?)', [v]);
      }
      final result = of(db, 't', [null, 'v']);
      db.close();
      return result;
    }

    expect(print(['a', 'b']), isNot(print(['b', 'a']))); // Row numbers count.
    expect(print(['a', 'a']), print(['a', 'a']));
    final all = [
      <Object?>[],
      [null],
      ['a'],
      ['a', 'a'],
      ['a', 'b'],
      ['a', 'a', 'b'],
      ['a', 'b', 'b'],
      [1],
      [1.0],
      ['1'],
    ].map(print).toList();
    expect(all.toSet(), hasLength(all.length));
  });

  test('a fingerprint of a missing column is an error, not text', () {
    final db = build();
    expect(
      () => fingerprint(db, 't', ['gone'], key: [0]),
      throwsA(isA<SqliteException>()),
    );
    db.close();
  });

  Database large(int rows) => sqlite3.openInMemory()
    ..execute('CREATE TABLE t (id INTEGER PRIMARY KEY, v TEXT)')
    ..execute(
      'WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n '
      'WHERE i < $rows) INSERT INTO t SELECT i, printf(\'entry %d\', i) FROM n',
    );

  for (final size in [1000, 10000, 20000]) {
    test('compares $size rows and finds a difference in the last', () {
      final a = large(size), b = large(size);
      final first = of(a, 't', ['id', 'v']);
      expect(sameDatabase(a, b), true);
      expect(of(b, 't', ['id', 'v']), first);
      b.execute("UPDATE t SET v = 'x' WHERE id = $size");
      expect(sameDatabase(a, b), false);
      expect(of(b, 't', ['id', 'v']), isNot(first));
      b.execute('DELETE FROM t WHERE id = $size');
      expect(sameDatabase(a, b), false);
      a.close();
      b.close();
    });
  }

  // The generated column fails on row 9, after earlier rows were read. It is
  // added last, as SQLite computes it when a row is inserted.
  Database failing() => sqlite3.openInMemory()
    ..execute('CREATE TABLE t (id INTEGER PRIMARY KEY)')
    ..execute('INSERT INTO t VALUES (1), (2), (9)')
    ..execute(
      'ALTER TABLE t ADD COLUMN bad INTEGER AS '
      '(CASE WHEN id = 9 THEN abs(-9223372036854775807 - 1) END)',
    );

  // SQLite refuses to drop a table while a statement still reads it.
  void expectClosed(Database db) {
    db.execute('DROP TABLE t');
    db.close();
  }

  test('a failure while reading throws and closes the statements', () {
    final a = failing(), b = failing();
    expect(() => of(a, 't', ['id', 'bad']), throwsA(isA<SqliteException>()));
    expect(() => sameDatabase(a, b), throwsA(isA<SqliteException>()));
    expectClosed(a);
    expectClosed(b);
  });

  test('statements are closed after equal and unequal comparisons', () {
    for (final change in [false, true]) {
      final a = large(10), b = large(10);
      if (change) b.execute("UPDATE t SET v = 'x' WHERE id = 1");
      of(a, 't', ['id']);
      expect(sameDatabase(a, b), !change);
      expectClosed(a);
      expectClosed(b);
    }
  });
}
