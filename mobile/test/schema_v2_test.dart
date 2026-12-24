import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:kinesis/diary.dart';
import 'package:sqlite3/sqlite3.dart';

const key = '0000000000000000000000000000000000000000000000000000000000000001';

const v1Schema =
    'CREATE TABLE entry (id INTEGER PRIMARY KEY, day TEXT NOT NULL, '
    'name TEXT NOT NULL, grams REAL, nutrients TEXT NOT NULL)';

const index = 'CREATE INDEX entry_day ON entry (day) WHERE deleted_at IS NULL';

// The approved columns: name, type, NOT NULL, default.
const added = <(String, String, int, String?)>[
  ('meal', 'TEXT', 1, "'unspecified'"),
  ('logged_at', 'TEXT', 0, null),
  ('utc_offset_min', 'INTEGER', 0, null),
  ('origin', 'TEXT', 0, null),
  ('serving_label', 'TEXT', 0, null),
  ('serving_qty', 'REAL', 0, null),
  ('serving_grams', 'REAL', 0, null),
  ('per_100g', 'TEXT', 0, null),
  ('food_source', 'TEXT', 0, null),
  ('food_source_id', 'TEXT', 0, null),
  ('food_dataset', 'TEXT', 0, null),
  ('food_release', 'TEXT', 0, null),
  ('food_name', 'TEXT', 0, null),
  ('original', 'TEXT', 0, null),
  ('created_at', 'TEXT', 0, null),
  ('updated_at', 'TEXT', 0, null),
  ('deleted_at', 'TEXT', 0, null),
];

// Rows a careless migration would change or refuse.
const legacy = [
  "(1, '2026-03-01', 'Rice', 150.5, '{\"energy_kcal\":195}')",
  "(2, '2026-03-01', 'दाल, quick', NULL, '{}')",
  "(-5, '', '', 0, '')",
  "(3, 'not a date', 'negative', -1, 'not json')",
  "(4, '2026-03-02', 'text portion', 'abc', '{\"energy_kcal\":null}')",
  "(5, '2026-03-02', 'infinite', 9e999, x'00ff')",
  "(6, '2026-03-03', CAST(x'80ff00' AS TEXT), -0.0, '{}')",
  "(9223372036854775807, '2026-03-03', 'last id', 1, '{}')",
];

void main() {
  late Directory directory;
  late String path;

  setUp(() {
    directory = Directory.systemTemp.createTempSync('kinesis-v2');
    path = '${directory.path}/diary.db';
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

  void create(int version, [List<String> rows = legacy]) => raw((db) {
    db
      ..execute(v1Schema)
      ..userVersion = version;
    for (final row in rows) {
      db.execute('INSERT INTO entry VALUES $row');
    }
  });

  int version([String? at]) => raw((db) => db.userVersion, at);

  // The five original columns, each value with its storage type and bytes.
  List<List<Object?>> original([String? at]) => raw(
    (db) => db
        .select(
          'SELECT ${[
            // Numbers in full; text and blobs as bytes, maybe not UTF-8.
            for (final c in ['id', 'day', 'name', 'grams', 'nutrients']) "typeof($c), CASE WHEN typeof($c) IN ('integer', 'real') "
                  'THEN quote($c) ELSE hex($c) END',
          ].join(', ')} FROM entry ORDER BY id',
        )
        .rows,
    at,
  );

  void expectVersion2() => raw((db) {
    expect(db.userVersion, 2);
    final columns = db.select('PRAGMA table_xinfo(entry)');
    expect(
      [for (final c in columns) c['name']],
      ['id', 'day', 'name', 'grams', 'nutrients', for (final a in added) a.$1],
    );
    expect([
      for (final c in columns.skip(5))
        (c['name'], c['type'], c['notnull'], c['dflt_value']),
    ], added);
    final definitions = schemaOf(db);
    expect(definitions.keys, ['index entry_day', 'table entry']);
    expect(definitions['index entry_day'], index);
    expect(
      definitions['table entry'],
      '${v1Schema.substring(0, v1Schema.length - 1)}, ${[for (final (name, type, notNull, byDefault) in added) '$name $type${notNull == 1 ? ' NOT NULL DEFAULT $byDefault' : ''}'].join(', ')})',
    );
    // Existing rows got the defaults and nothing else.
    final wrong = db.select(
      'SELECT count(*) FROM entry WHERE NOT (${["meal IS 'unspecified'", for (final a in added.skip(1)) '${a.$1} IS NULL'].join(' AND ')})',
    );
    expect(wrong.first.values.first, 0);
  });

  for (final from in [0, 1]) {
    test('a version $from diary keeps every value and storage type', () {
      create(from);
      final before = original();
      Diary.open(path, key).close();
      expectVersion2();
      expect(original(), before);
      expect(version('$path.v$from.bak'), from);
      expect(original('$path.v$from.bak'), before);
    });
  }

  test('an empty version 1 diary is upgraded', () {
    create(1, []);
    Diary.open(path, key).close();
    expectVersion2();
  });

  test('a new diary has the same schema and no backup', () {
    Diary.open(path, key).close();
    expectVersion2();
    expect(directory.listSync(), hasLength(1));
  });

  test('the app can add, read, delete and reopen after upgrading', () {
    create(1, [legacy.first]);
    final day = DateTime(2026, 3, 1);
    Diary.open(path, key)
      ..add(day, 'Tea', null, {'energy_kcal': 2}, origin: EntryOrigin.manual)
      ..close();
    final diary = Diary.open(path, key);
    expect(diary.entries(day).map((e) => e.name), ['Rice', 'Tea']);
    diary.delete(2);
    expect(diary.entries(day).map((e) => e.name), ['Rice']);
    diary.close();
    expectVersion2();
    expect(File('$path.v1.bak.1').existsSync(), false);
    expect(File('$path.v2.bak').existsSync(), false);
  });

  test('the day query can use the partial index', () {
    Diary.open(path, key).close();
    final plan = raw(
      (db) => db
          .select(
            'EXPLAIN QUERY PLAN SELECT * FROM entry '
            "WHERE day = '2026-03-01' AND deleted_at IS NULL",
          )
          .rows,
    );
    expect('$plan', contains('entry_day'));
  });

  test('the step promises exact values for every column', () {
    final step = diaryMigrations[1];
    expect((step.from, step.to), (1, 2));
    expect(step.creates, isEmpty);
    final change = step.tables['entry']!;
    expect(change.kept, {
      for (final c in ['id', 'day', 'name', 'grams', 'nutrients']) c: c,
    });
    expect(change.added, {
      'meal': "meal IS 'unspecified'",
      for (final a in added.skip(1)) a.$1: '${a.$1} IS NULL',
    });
  });

  // The released contract, with a different step behind it.
  Migration instead(MigrationStep apply) {
    final real = diaryMigrations[1];
    return Migration(
      from: 1,
      to: 2,
      apply: apply,
      schema: real.schema,
      changes: real.changes,
      tables: real.tables,
    );
  }

  void expectRefused(MigrationStep apply, [List<String> rows = legacy]) {
    create(1, rows);
    final before = File(path).readAsBytesSync();
    expect(
      () => Diary.open(
        path,
        key,
        migrations: [diaryMigrations.first, instead(apply)],
      ),
      // Without deleted_at, SQLite itself refuses the index.
      throwsA(anyOf(isStateError, isA<SqliteException>())),
    );
    expect(version(), 1);
    expect(File(path).readAsBytesSync(), before);
  }

  final statements = [
    for (final (name, type, notNull, byDefault) in added)
      'ALTER TABLE entry ADD COLUMN $name $type'
          '${notNull == 1 ? ' NOT NULL DEFAULT $byDefault' : ''}',
    index,
  ];
  for (final (i, statement) in statements.indexed) {
    test('a step without "$statement" is rolled back', () {
      expectRefused((db) {
        [...statements]
          ..removeAt(i)
          ..forEach(db.execute);
      });
    });
  }

  test('a step that stops part way is rolled back', () {
    expectRefused((db) {
      statements.take(5).forEach(db.execute);
      throw StateError('stopped');
    });
  });

  for (final sql in [
    "UPDATE entry SET name = 'x' WHERE id = 1",
    "UPDATE entry SET meal = 'lunch' WHERE id = 1",
    "UPDATE entry SET origin = 'manual' WHERE id = 1",
    'UPDATE entry SET per_100g = nutrients',
    'DELETE FROM entry WHERE id = 1',
    "INSERT INTO entry (day, name, nutrients) VALUES ('d', 'n', '{}')",
  ]) {
    test('a step that also runs "$sql" is rolled back', () {
      expectRefused((db) {
        statements.forEach(db.execute);
        db.execute(sql);
      }, [legacy.first, legacy[1]]);
    });
  }
}
