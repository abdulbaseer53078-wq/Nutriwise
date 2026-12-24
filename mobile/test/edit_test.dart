import 'dart:io';

import 'package:flutter/material.dart' hide Row;
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:kinesis/diary.dart';
import 'package:kinesis/main.dart';
import 'package:sqlite3/sqlite3.dart';

const key = '0000000000000000000000000000000000000000000000000000000000000001';

final day = DateTime(2026, 3, 1);
final logged = DateTime.utc(2026, 3, 1, 8);
final edited = DateTime.utc(2026, 3, 2, 9, 30);

void main() {
  late Directory directory;
  late String path;
  late Diary diary;

  setUp(() {
    directory = Directory.systemTemp.createTempSync('kinesis-edit');
    path = '${directory.path}/diary.db';
    diary = Diary.open(path, key);
  });
  tearDown(() {
    diary.close();
    directory.deleteSync(recursive: true);
  });

  Database open() => sqlite3.open(path)..execute("PRAGMA key = '$key'");

  T raw<T>(T Function(Database db) use) {
    final db = open();
    try {
      return use(db);
    } finally {
      db.close();
    }
  }

  Row row([int id = 1]) =>
      raw((db) => db.select('SELECT * FROM entry WHERE id = $id').single);
  List<Object?> stored([int id = 1]) => row(id).values;

  void rice() => diary.add(
    day,
    'Rice',
    150,
    {'energy_kcal': 195, 'protein_g': 4, 'iron_mg': 0.3},
    origin: EntryOrigin.food,
    loggedAt: logged,
  );

  // A row as a version 1 diary held it, with [values] as SQL.
  void legacy(String name, String grams, String nutrients, [String? date]) =>
      raw(
        (db) => db.execute(
          'INSERT INTO entry (day, name, grams, nutrients) VALUES '
          "('${date ?? '2026-03-01'}', $name, $grams, $nutrients)",
        ),
      );

  const kept = [
    'id',
    'day',
    'meal',
    'logged_at',
    'utc_offset_min',
    'origin',
    'serving_label',
    'serving_qty',
    'serving_grams',
    'per_100g',
    'food_source',
    'food_source_id',
    'food_dataset',
    'food_release',
    'food_name',
    'created_at',
    'deleted_at',
  ];

  test('an edit changes values and updated_at only', () {
    rice();
    // Metadata the app does not write yet must survive too.
    raw(
      (db) => db.execute(
        "UPDATE entry SET meal = 'x', serving_label = 'cup', per_100g = 'p', "
        "food_source = 'USDA', food_source_id = '1', food_release = 'r'",
      ),
    );
    final before = row();
    diary.update(
      1,
      name: ' Brown rice ',
      nutrients: {'protein_g': 5},
      editedAt: edited,
    );
    final after = row();
    for (final c in kept) {
      expect(after[c], before[c], reason: c);
    }
    expect(after['name'], 'Brown rice');
    expect(after['grams'], 150);
    expect(after['updated_at'], '2026-03-02T09:30:00.000Z');
    expect(after['created_at'], '2026-03-01T08:00:00.000Z');
    expect(diary.entries(day).single.nutrients, {
      'energy_kcal': 195,
      'protein_g': 5,
      'iron_mg': 0.3,
    });
  });

  test('new grams rescale what is not typed', () {
    rice();
    diary.update(1, grams: 300, nutrients: {'protein_g': 9});
    final entry = diary.entries(day).single;
    expect(entry.grams, 300);
    expect(entry.nutrients, {
      'energy_kcal': closeTo(390, 1e-9),
      'protein_g': 9,
      'iron_mg': closeTo(0.6, 1e-9),
    });
  });

  test('a blank nutrient becomes unknown, zero stays zero', () {
    rice();
    diary.update(1, nutrients: {'energy_kcal': null, 'protein_g': 0});
    expect(diary.entries(day).single.nutrients, {
      'protein_g': 0,
      'iron_mg': 0.3,
    });
  });

  test('a change of name leaves the nutrient text as it was', () {
    legacy("'Rice'", '150', "'{\"energy_kcal\":195}'");
    diary.update(1, name: 'Dal');
    expect(row()['nutrients'], '{"energy_kcal":195}');
    expect(row()['grams'], 150);
    for (final c in ['origin', 'created_at', 'logged_at', 'utc_offset_min']) {
      expect(row()[c], isNull, reason: c);
    }
    expect(row()['updated_at'], isNotNull);
  });

  test('original keeps the entry from before the first edit', () {
    rice();
    final nutrients = row()['nutrients'] as String;
    diary.update(1, name: 'Dal');
    final original = row()['original'] as String;
    expect(original, '{"name":"Rice","grams":150.0,"nutrients":$nutrients}');
    diary.update(1, grams: 10);
    expect(row()['original'], original);
  });

  test('nothing changed is not an edit', () {
    rice();
    final before = stored();
    diary.update(1, editedAt: edited);
    expect(stored(), before);
  });

  test('edits survive reopening the diary', () {
    rice();
    diary.update(1, name: 'Dal', grams: 200, editedAt: edited);
    final before = stored();
    diary.close();
    diary = Diary.open(path, key);
    final entry = diary.entries(day).single;
    expect((entry.name, entry.grams), ('Dal', 200.0));
    expect(stored(), before);
  });

  final invalid = <String, void Function()>{
    'an empty name': () => diary.update(1, name: '  '),
    'zero grams': () => diary.update(1, grams: 0),
    'too many grams': () => diary.update(1, grams: 5001),
    'grams that are not a number': () => diary.update(1, grams: double.nan),
    'a negative amount': () => diary.update(1, nutrients: {'protein_g': -1}),
    'too many calories': () =>
        diary.update(1, nutrients: {'energy_kcal': 10001}),
    'an infinite amount': () =>
        diary.update(1, nutrients: {'fat_g': double.infinity}),
    'a nutrient that cannot be typed': () =>
        diary.update(1, nutrients: {'iron_mg': 1}),
    'a valid name with an invalid amount': () =>
        diary.update(1, name: 'Dal', nutrients: {'fat_g': -1}),
  };
  for (final MapEntry(key: what, value: change) in invalid.entries) {
    test('$what is refused and nothing changes', () {
      rice();
      final before = stored();
      expect(change, throwsArgumentError);
      expect(stored(), before);
    });
  }

  test('a portion too small to rescale from is refused', () {
    legacy("'n'", '1e-320', "'{\"energy_kcal\":1}'");
    final before = stored();
    expect(() => diary.update(1, grams: 100), throwsArgumentError);
    expect(stored(), before);
  });

  for (final (what, name, grams, nutrients) in [
    ('name', "x'80'", '1', "'{}'"),
    ('portion', "'n'", "'abc'", "'{}'"),
    ('nutrients', "'n'", '1', "'not json'"),
  ]) {
    test('an entry with unreadable $what cannot be edited', () {
      legacy(name, grams, nutrients);
      final before = stored();
      expect(() => diary.update(1, name: 'New'), throwsStateError);
      expect(stored(), before);
    });
  }

  test('a deleted or missing entry cannot be edited', () {
    rice();
    raw((db) => db.execute("UPDATE entry SET deleted_at = 'x'"));
    final before = stored();
    expect(() => diary.update(1, name: 'New'), throwsStateError);
    expect(() => diary.update(2, name: 'New'), throwsStateError);
    expect(stored(), before);
  });

  test('a write that fails leaves the entry as it was', () {
    rice();
    final before = stored();
    final other = open()..execute('BEGIN IMMEDIATE');
    try {
      expect(
        () => diary.update(1, name: 'Dal', grams: 10),
        throwsA(isA<SqliteException>()),
      );
    } finally {
      other.close();
    }
    expect(stored(), before);
    diary.update(1, name: 'Dal');
    expect(row()['name'], 'Dal');
  });

  group('on the screen', () {
    final today = DateTime.now().toIso8601String().substring(0, 10);

    Future<void> show(WidgetTester tester) => tester.pumpWidget(
      KinesisApp(
        diary: diary,
        client: MockClient((_) async => http.Response('', 500)),
      ),
    );

    Finder field(String label) => find.widgetWithText(TextFormField, label);

    Future<void> save(WidgetTester tester) async {
      await tester.tap(find.widgetWithText(FilledButton, 'Save'));
      await tester.pumpAndSettle();
    }

    testWidgets('an edit is saved and shown', (tester) async {
      legacy("'Rice'", '100', "'{\"energy_kcal\":130}'", today);
      await show(tester);
      await tester.tap(find.text('Rice'));
      await tester.pumpAndSettle();
      await tester.enterText(field('Grams'), '200');
      await save(tester);
      expect(find.text('200 g · 260 kcal'), findsOneWidget);
      expect(find.text('260 kcal'), findsOneWidget);
    });

    testWidgets('saving untouched values writes nothing', (tester) async {
      // Values that would not be accepted if typed today.
      legacy("''", '0', "'{\"energy_kcal\":20000}'", today);
      final before = stored();
      await show(tester);
      await tester.tap(find.text('No name'));
      await tester.pumpAndSettle();
      await save(tester);
      expect(find.text('Edit entry'), findsNothing);
      expect(stored(), before);
    });

    testWidgets('invalid values keep the form and the entry', (tester) async {
      legacy("'Rice'", '100', "'{\"energy_kcal\":130}'", today);
      final before = stored();
      await show(tester);
      await tester.tap(find.text('Rice'));
      await tester.pumpAndSettle();
      await tester.enterText(field('Name'), ' ');
      await tester.enterText(field('Grams'), '0');
      await tester.enterText(field('Fat (g)'), 'x');
      await save(tester);
      expect(find.text('Required'), findsOneWidget);
      expect(find.text('Enter 0.1 to 5000'), findsOneWidget);
      expect(find.text('Enter 0 to 1000, or leave blank'), findsOneWidget);
      expect(stored(), before);
    });

    testWidgets('a failed save says so and can be retried', (tester) async {
      legacy("'Rice'", 'NULL', "'{}'", today);
      final before = stored();
      await show(tester);
      await tester.tap(find.text('Rice'));
      await tester.pumpAndSettle();
      expect(field('Grams'), findsNothing);
      await tester.enterText(field('Name'), 'Dal');
      final other = open()..execute('BEGIN IMMEDIATE');
      await save(tester);
      other.close();
      expect(
        find.text('Could not save. The entry is unchanged.'),
        findsOneWidget,
      );
      expect(stored(), before);
      await save(tester);
      expect(find.text('Dal'), findsOneWidget);
      expect(find.text('Edit entry'), findsNothing);
    });

    testWidgets('an unreadable entry does not open', (tester) async {
      legacy("'Dal'", "'abc'", "'{}'", today);
      await show(tester);
      await tester.tap(find.text('Dal'));
      await tester.pumpAndSettle();
      expect(find.text('Edit entry'), findsNothing);
    });
  });
}
