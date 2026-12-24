import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:kinesis/diary.dart';
import 'package:kinesis/main.dart';
import 'package:sqlite3/sqlite3.dart';

const key = '0000000000000000000000000000000000000000000000000000000000000001';

final day = DateTime(2026, 3, 1);
const columns =
    'id, day, name, grams, nutrients, meal, logged_at, utc_offset_min, '
    'origin, serving_label, serving_qty, serving_grams, per_100g, '
    'food_source, food_source_id, food_dataset, food_release, food_name, '
    'original, created_at, updated_at, deleted_at';

void main() {
  late Directory directory;
  late String path;

  setUp(() {
    directory = Directory.systemTemp.createTempSync('kinesis-entry');
    path = '${directory.path}/diary.db';
    Diary.open(path, key).close();
  });
  tearDown(() => directory.deleteSync(recursive: true));

  T raw<T>(T Function(Database db) use) {
    final db = sqlite3.open(path)..execute("PRAGMA key = '$key'");
    try {
      return use(db);
    } finally {
      db.close();
    }
  }

  // Every column of every row, with its storage type and bytes.
  List<List<Object?>> stored() => raw(
    (db) => db
        .select(
          'SELECT ${[for (final c in columns.split(', ')) 'typeof($c), hex($c)'].join(', ')} FROM entry ORDER BY id',
        )
        .rows,
  );

  List<Entry> read([DateTime? at]) {
    final diary = Diary.open(path, key);
    try {
      return diary.entries(at ?? day);
    } finally {
      diary.close();
    }
  }

  // A row as a version 1 diary held it, with [values] as SQL.
  void insert(
    String name,
    String grams,
    String nutrients, {
    String date = "'2026-03-01'",
  }) => raw(
    (db) => db.execute(
      'INSERT INTO entry (day, name, grams, nutrients) '
      'VALUES ($date, $name, $grams, $nutrients)',
    ),
  );

  test('a new entry records how and when it was logged', () {
    final at = DateTime.utc(2026, 3, 1, 18, 30, 5, 7, 9).toLocal();
    Diary.open(path, key)
      ..add(
        day,
        'Rice',
        150,
        {'energy_kcal': 195},
        origin: EntryOrigin.food,
        loggedAt: at,
      )
      ..add(day, 'Tea', null, {}, origin: EntryOrigin.manual, loggedAt: at)
      ..close();
    final rows = raw((db) => db.select('SELECT * FROM entry ORDER BY id'));
    expect([for (final r in rows) r['origin']], ['food', 'manual']);
    for (final row in rows) {
      for (final c in ['logged_at', 'created_at', 'updated_at']) {
        expect(row[c], '2026-03-01T18:30:05.007Z');
      }
      expect(row['utc_offset_min'], at.timeZoneOffset.inMinutes);
      expect(row['meal'], 'unspecified');
      // Nothing the app does not know is filled in.
      for (final c in [
        'serving_label',
        'serving_qty',
        'serving_grams',
        'per_100g',
        'food_source',
        'food_source_id',
        'food_dataset',
        'food_release',
        'food_name',
        'original',
        'deleted_at',
      ]) {
        expect(row[c], isNull, reason: c);
      }
    }
  });

  test('timestamps are the present, in one format', () {
    final before = DateTime.now().toUtc();
    Diary.open(path, key)
      ..add(day, 'Tea', null, {}, origin: EntryOrigin.manual)
      ..close();
    final row = raw((db) => db.select('SELECT * FROM entry').single);
    expect(
      row['logged_at'],
      matches(RegExp(r'^\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d\.\d{3}Z$')),
    );
    final logged = DateTime.parse(row['logged_at'] as String);
    expect(logged.difference(before).inSeconds.abs(), lessThan(60));
  });

  test('reading and adding leave legacy rows as they were', () {
    insert("'Rice'", '150.5', "'{\"energy_kcal\":195}'");
    insert('x\'80\'', "'abc'", "'not json'");
    final before = stored();
    final diary = Diary.open(path, key);
    diary.entries(day);
    diary.add(day, 'Tea', null, {}, origin: EntryOrigin.manual);
    diary.close();
    expect(stored().take(2), before);
    final legacy = raw(
      (db) => db.select(
        'SELECT count(*) FROM entry WHERE origin IS NULL AND created_at IS '
        'NULL AND updated_at IS NULL AND logged_at IS NULL',
      ),
    );
    expect(legacy.first.values.first, 2);
  });

  test('soft-deleted entries are not read, and stay stored', () {
    insert("'kept'", '1', "'{}'");
    insert("'gone'", '1', "'{\"energy_kcal\":5}'");
    insert("'gone and unreadable'", '1', "'x'");
    raw((db) => db.execute("UPDATE entry SET deleted_at = '' WHERE id > 1"));
    final before = stored();
    expect(read().map((e) => e.name), ['kept']);
    expect(stored(), before);
  });

  test('delete removes the row', () {
    insert("'one'", '1', "'{}'");
    insert("'two'", '1', "'x'");
    final diary = Diary.open(path, key)..delete(2);
    diary.close();
    expect(stored(), hasLength(1));
  });

  // name, grams and nutrients as SQL, and what cannot be read of them.
  const ok = "'{\"energy_kcal\":1}'";
  final cases = <(String, String, String, List<String>)>[
    ("'Rice'", '150', ok, []),
    ("'quick'", 'NULL', ok, []),
    ("''", '0', "'{\"energy_kcal\":0}'", []),
    ("'unknown'", '0', "'{}'", []),
    ("x'5269'", '1', ok, ['name']),
    ("CAST(x'80ff' AS TEXT)", '1', ok, ['name']),
    ("'n'", "'abc'", ok, ['portion']),
    ("'n'", "x'01'", ok, ['portion']),
    ("'n'", "CAST(x'80' AS TEXT)", ok, ['portion']),
    ("'n'", '-1', ok, ['portion']),
    ("'n'", '9e999', ok, ['portion']),
    ("'n'", '1', "''", ['nutrients']),
    ("'n'", '1', "'not json'", ['nutrients']),
    ("'n'", '1', "'null'", ['nutrients']),
    ("'n'", '1', "'[1]'", ['nutrients']),
    ("'n'", '1', "'7'", ['nutrients']),
    ("'n'", '1', "'{\"energy_kcal\":null}'", ['nutrients']),
    ("'n'", '1', "'{\"energy_kcal\":\"1\"}'", ['nutrients']),
    ("'n'", '1', "'{\"energy_kcal\":-1}'", ['nutrients']),
    ("'n'", '1', "'{\"energy_kcal\":1e999}'", ['nutrients']),
    ("'n'", '1', "'{\"energy\":1}'", ['nutrients']),
    ("'n'", '1', "'{\"_g\":1}'", ['nutrients']),
    ("'n'", '1', "x'7b7d'", ['nutrients']),
    ("'n'", '1', '7', ['nutrients']),
    ("'n'", '1', "CAST(x'ff' AS TEXT)", ['nutrients']),
    ("x'00'", "'a'", "'x'", ['name', 'portion', 'nutrients']),
  ];
  for (final (name, grams, nutrients, problems) in cases) {
    test('reads name $name, grams $grams, nutrients $nutrients', () {
      insert(name, grams, nutrients);
      final before = stored();
      final entry = read().single;
      expect(entry.problems, problems);
      expect(entry.name == null, problems.contains('name'));
      expect(entry.nutrients == null, problems.contains('nutrients'));
      if (problems.contains('portion')) expect(entry.grams, isNull);
      expect(stored(), before);
    });
  }

  test('empty, zero, missing and unreadable stay apart', () {
    insert("''", '0', "'{\"energy_kcal\":0}'");
    insert("'quick'", 'NULL', "'{}'");
    final [zero, missing] = read();
    expect((zero.name, zero.grams), ('', 0.0));
    expect(zero.nutrients, {'energy_kcal': 0.0});
    expect(missing.grams, isNull);
    expect(missing.nutrients, isEmpty);
    expect([...zero.problems, ...missing.problems], isEmpty);
  });

  test('the schema refuses a missing name or nutrients', () {
    for (final (name, nutrients) in [('NULL', "'{}'"), ("'n'", 'NULL')]) {
      expect(
        () => insert(name, '1', nutrients),
        throwsA(isA<SqliteException>()),
      );
    }
  });

  testWidgets('the day screen shows unreadable entries and can delete them', (
    tester,
  ) async {
    final today = DateTime.now().toIso8601String().substring(0, 10);
    void legacy(String name, String grams, String nutrients) =>
        insert(name, grams, nutrients, date: "'$today'");
    legacy("'Rice'", '100', "'{\"energy_kcal\":130}'");
    legacy("'Dal'", "'abc'", "'{\"energy_kcal\":999}'");
    legacy("x'80'", '1', "'not json'");
    legacy("''", '0', "'{\"energy_kcal\":0}'");
    legacy("'Deleted'", '100', "'{\"energy_kcal\":500}'");
    raw((db) => db.execute("UPDATE entry SET deleted_at = 'x' WHERE id = 5"));
    final diary = Diary.open(path, key);
    addTearDown(diary.close);
    final client = MockClient((_) async => http.Response('', 500));
    await tester.pumpWidget(KinesisApp(diary: diary, client: client));

    expect(tester.takeException(), isNull);
    expect(find.text('100 g · 130 kcal'), findsOneWidget);
    expect(find.text('No name'), findsOneWidget);
    expect(find.text('Dal'), findsOneWidget);
    expect(
      find.text('Needs attention: cannot read portion. Not in totals.'),
      findsOneWidget,
    );
    expect(find.text('Needs attention'), findsOneWidget);
    expect(
      find.text('Needs attention: cannot read name, nutrients. Not in totals.'),
      findsOneWidget,
    );
    expect(
      find.text('Entries needing attention, not in totals: 2'),
      findsOneWidget,
    );
    // Only the two readable entries are counted.
    expect(find.text('130 kcal'), findsOneWidget);
    expect(find.textContaining('Incomplete'), findsNothing);
    expect(find.text('Deleted'), findsNothing);

    await tester.tap(find.byTooltip('Delete Dal'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(find.text('Dal'), findsOneWidget);

    await tester.tap(find.byTooltip('Delete unreadable entry'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilledButton, 'Delete'));
    await tester.pumpAndSettle();
    expect(find.text('Needs attention'), findsNothing);
    expect(diary.entries(DateTime.now()).map((e) => e.name), [
      'Rice',
      'Dal',
      '',
    ]);
  });
}
