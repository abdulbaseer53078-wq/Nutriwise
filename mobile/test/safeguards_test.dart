import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:kinesis/api.dart';
import 'package:kinesis/diary.dart';
import 'package:kinesis/main.dart';
import 'package:kinesis/nutrition.dart';
import 'package:sqlite3/sqlite3.dart' hide Row;

const key = '0000000000000000000000000000000000000000000000000000000000000001';
const commaHint =
    'Use a comma only before 1 or 2 decimals, like 1,5. '
    'No thousands separators.';

void main() {
  late Directory directory;
  late String path;
  late Diary diary;
  final today = DateTime.now();

  setUp(() {
    directory = Directory.systemTemp.createTempSync('kinesis-safe');
    path = '${directory.path}/diary.db';
    diary = Diary.open(path, key);
  });
  tearDown(() {
    diary.close();
    directory.deleteSync(recursive: true);
  });

  Database open() => sqlite3.open(path)..execute("PRAGMA key = '$key'");

  List<List<Object?>> rows() {
    final db = open();
    try {
      return [for (final r in db.select('SELECT * FROM entry')) r.values];
    } finally {
      db.close();
    }
  }

  void add(Nutrients nutrients, {double? grams = 100, String name = 'Rice'}) =>
      diary.add(today, name, grams, nutrients, origin: EntryOrigin.food);

  test('decimal points and one or two comma decimals are read', () {
    for (final (text, value) in [
      ('1.5', 1.5),
      ('1,5', 1.5),
      ('1,50', 1.5),
      (' ,5 ', 0.5),
      ('1.500', 1.5),
      ('1500', 1500.0),
    ]) {
      expect(parseAmount(text, max: 5000), value, reason: text);
    }
  });

  test('other commas are refused and explained', () {
    for (final text in [
      '1,500',
      '2,500',
      '1,000.5',
      '1.000,5',
      '1,00,000',
      '1,2,3',
      '1,',
      ',',
    ]) {
      expect(parseAmount(text, max: 1e9), isNull, reason: text);
      expect(amountError(text, 'range'), commaHint, reason: text);
    }
    // A good comma that is merely out of range is not blamed on the comma.
    expect(amountError('20000,5', 'range'), 'range');
  });

  test('negative zero becomes zero', () {
    for (final text in ['-0', '-0.0', '-0,0']) {
      expect(parseAmount(text, max: 10)!.isNegative, isFalse, reason: text);
    }
    add({'energy_kcal': -0.0}, grams: -0.0);
    final entry = diary.entries(today).single;
    expect(entry.grams!.isNegative, isFalse);
    expect(entry.nutrients!['energy_kcal']!.isNegative, isFalse);
  });

  test('add refuses anything that is not an amount and stores nothing', () {
    for (final bad in [-1.0, double.nan, double.infinity, -double.infinity]) {
      expect(() => add({}, grams: bad), throwsArgumentError);
      expect(() => add({'energy_kcal': bad}), throwsArgumentError);
      expect(
        () => add({'energy_kcal': 1, 'iron_mg': bad}),
        throwsArgumentError,
      );
    }
    expect(() => add({'energy': 1}), throwsArgumentError);
    expect(rows(), isEmpty);
  });

  test('every nutrient of the USDA importer is supported, and no other', () {
    final importer = File('../backend/app/import_usda.py').readAsStringSync();
    final imported = {
      for (final m in RegExp(
        r'^    "(\w+)": \(',
        multiLine: true,
      ).allMatches(importer))
        m[1]!,
    };
    expect(imported, hasLength(28));
    expect(nutrientKeys, imported);
    expect(nutrientKeys, containsAll(editableNutrients.keys));
  });

  test(
    'every supported nutrient is searched, saved, rescaled and summed',
    () async {
      final all = {for (final k in nutrientKeys) k: 2.0};
      final client = MockClient(
        (_) async => http.Response(
          jsonEncode({
            'items': [
              {'name': 'All', 'per_100g': all},
            ],
          }),
          200,
        ),
      );
      final food = (await searchFoods(client, 'all')).single;
      expect(food.per100g, all);
      add(food.per100g);
      diary.update(1, grams: 200);
      final stored = diary.entries(today).single.nutrients!;
      expect(stored, {for (final k in nutrientKeys) k: 4.0});
      expect(totals([stored, stored]).keys, nutrientKeys);
      for (final k in nutrientKeys) {
        expect(label(k), isNotEmpty);
        expect(amount(k, 4), startsWith('4.0 '));
      }
    },
  );

  test('add refuses a nutrient that is not supported', () {
    for (final k in ['caffeine_mg', 'protein_mg', 'Energy_kcal', 'fat_kg']) {
      expect(() => add({k: 1}), throwsArgumentError, reason: k);
    }
    expect(rows(), isEmpty);
  });

  test('an old entry with another nutrient stays readable and keeps it', () {
    add({});
    final db = open()
      ..execute("UPDATE entry SET nutrients = '{\"caffeine_mg\":5}'");
    db.close();
    diary.update(1, name: 'Dal', grams: 200);
    expect(diary.entries(today).single.nutrients, {'caffeine_mg': 10});
  });

  test('a portion is never cut off at the largest integer', () {
    expect(portion(150.4), '150 g');
    expect(portion(2.5), '2.5 g');
    for (final (grams, shown) in [
      (0.0, '0 g'),
      (1e-320, '<0.1 g'),
      (0.04, '<0.1 g'),
      (0.099, '<0.1 g'),
      (0.1, '0.1 g'),
      (0.49, '0.5 g'),
      (0.5, '0.5 g'),
      (1.0, '1 g'),
      (9.94, '9.9 g'),
      (9.96, '10 g'),
      (10.4, '10 g'),
      (10.5, '11 g'),
    ]) {
      expect(portion(grams), shown, reason: '$grams');
    }
    expect(portion(-0.0), '0 g');
    expect(portion(1e19), '10000000000000000000 g');
    expect(portion(1e300), '1e+300 g');
  });

  test('an old entry keeps any nutrient with a known unit', () {
    add({});
    final db = open()
      ..execute(
        "UPDATE entry SET nutrients = "
        "'{\"caffeine_mg\":5,\"energy_kj\":1}'",
      );
    db.close();
    // A unit the app never knew still marks the entry as unreadable.
    expect(diary.entries(today).single.problems, ['nutrients']);
    final other = open()
      ..execute(
        "UPDATE entry SET nutrients = "
        "'{\"caffeine_mg\":5,\"omega3_g\":1,\"energy_kcal\":7}'",
      );
    other.close();
    final entry = diary.entries(today).single;
    expect(entry.problems, isEmpty);
    final sums = totals([entry.nutrients!]);
    expect(sums['caffeine_mg'], (sum: 5.0, known: 1));
    expect(sums['omega3_g'], (sum: 1.0, known: 1));
    expect(() => add({'omega3_g': 1}), throwsArgumentError);
    expect(rows(), hasLength(1));
  });

  test('add keeps zero and leaves unknown unknown', () {
    add({'energy_kcal': 0, 'iron_mg': 0}, grams: 0);
    add({}, grams: null);
    final [first, second] = diary.entries(today);
    expect(first.grams, 0);
    expect(first.nutrients, {'energy_kcal': 0, 'iron_mg': 0});
    expect(second.grams, isNull);
    expect(second.nutrients, isEmpty);
  });

  test('bad server values are unknown and the rest is kept', () async {
    final client = MockClient(
      (_) async => http.Response(
        '{"items":[{"name":"Mixed","per_100g":{"energy_kcal":-5,'
        '"protein_g":"3","fat_g":1e999,"carbohydrate_g":null,"fiber_g":true,'
        '"sugars_g":[1],"calcium_mg":{},"unitless":1,"caffeine_mg":5,"iron_mg":0,'
        '"zinc_mg":2}},{"name":"No map","per_100g":"x"},{"name":"None"}]}',
        200,
      ),
    );
    final foods = await searchFoods(client, 'x');
    expect(foods.map((f) => f.name), ['Mixed', 'No map', 'None']);
    expect(foods[0].per100g, {'iron_mg': 0, 'zinc_mg': 2});
    expect(foods[1].per100g, isEmpty);
    expect(foods[2].per100g, isEmpty);
  });

  test('rescaling up to the limits is allowed, micronutrients have none', () {
    add({
      'energy_kcal': 200,
      'protein_g': 20,
      'carbohydrate_g': 20,
      'fat_g': 20,
      'iron_mg': 1000,
    });
    diary.update(1, grams: 5000);
    expect(diary.entries(today).single.nutrients, {
      'energy_kcal': 10000,
      'protein_g': 1000,
      'carbohydrate_g': 1000,
      'fat_g': 1000,
      'iron_mg': 50000,
    });
  });

  for (final (nutrient, value) in [
    ('energy_kcal', 201.0),
    ('protein_g', 20.1),
    ('carbohydrate_g', 20.1),
    ('fat_g', 20.1),
    ('iron_mg', 1e308),
  ]) {
    test('rescaling $nutrient too far changes nothing at all', () {
      add({nutrient: value});
      final before = rows();
      expect(
        () => diary.update(1, name: 'Dal', grams: 5000),
        throwsArgumentError,
      );
      expect(rows(), before);
    });
  }

  test('a typed amount replaces one that would exceed its limit', () {
    add({'energy_kcal': 9000}, grams: 100);
    diary.update(1, grams: 200, nutrients: {'energy_kcal': 500});
    expect(diary.entries(today).single.nutrients, {'energy_kcal': 500});
  });

  test('an old amount over the limit survives a change of name', () {
    add({'energy_kcal': 20000});
    diary.update(1, name: 'Dal');
    expect(diary.entries(today).single.nutrients, {'energy_kcal': 20000});
  });

  test('a zero portion changes grams and keeps the amounts', () {
    add({'energy_kcal': 100}, grams: 0);
    diary.update(1, grams: 200);
    final entry = diary.entries(today).single;
    expect(entry.grams, 200.0);
    expect(entry.nutrients, {'energy_kcal': 100.0});
  });

  group('on the screen', () {
    Future<void> show(WidgetTester tester, [String search = '']) async {
      await tester.pumpWidget(
        KinesisApp(
          diary: diary,
          client: MockClient((_) async => http.Response(search, 200)),
        ),
      );
    }

    Finder field(String label) => find.widgetWithText(TextFormField, label);

    Future<void> press(WidgetTester tester, String button) async {
      await tester.tap(find.widgetWithText(FilledButton, button));
      await tester.pumpAndSettle();
    }

    Future<void> tap(WidgetTester tester, Finder finder) async {
      await tester.tap(finder);
      await tester.pumpAndSettle();
    }

    Future<void> pickFood(WidgetTester tester) async {
      await show(
        tester,
        '{"items":[{"name":"Dal","per_100g":{"energy_kcal":100,'
        '"protein_g":-1}}]}',
      );
      await tap(tester, find.text('Add food'));
      await tester.enterText(find.byType(TextField), 'dal');
      await tester.testTextInput.receiveAction(TextInputAction.search);
      await tester.pumpAndSettle();
      await tap(tester, find.text('Dal'));
    }

    testWidgets('quick entry explains a thousands separator', (tester) async {
      await show(tester);
      await tap(tester, find.byTooltip('Quick entry'));
      await tester.enterText(field('Name'), 'Thali');
      await tester.enterText(field('Calories (kcal)'), '1,500');
      await press(tester, 'Add');
      expect(find.text(commaHint), findsOneWidget);
      expect(rows(), isEmpty);
    });

    testWidgets('a failed quick entry says so and can be retried', (
      tester,
    ) async {
      await show(tester);
      await tap(tester, find.byTooltip('Quick entry'));
      await tester.enterText(field('Name'), 'Chai');
      await tester.enterText(field('Calories (kcal)'), '90');
      final other = open()..execute('BEGIN IMMEDIATE');
      await press(tester, 'Add');
      other.close();
      expect(find.text('Could not save. Nothing was added.'), findsOneWidget);
      expect(rows(), isEmpty);
      await press(tester, 'Add');
      expect(rows(), hasLength(1));
      expect(find.text('Quick entry'), findsNothing);
    });

    testWidgets('a portion refuses a thousands separator', (tester) async {
      await pickFood(tester);
      await tester.enterText(field('Grams'), '1,500');
      await press(tester, 'Add');
      expect(find.text(commaHint), findsOneWidget);
      expect(rows(), isEmpty);
    });

    testWidgets('a failed portion says so; bad values stay unknown', (
      tester,
    ) async {
      await pickFood(tester);
      await tester.enterText(field('Grams'), '1,5');
      final other = open()..execute('BEGIN IMMEDIATE');
      await press(tester, 'Add');
      other.close();
      expect(find.text('Could not save. Nothing was added.'), findsOneWidget);
      expect(rows(), isEmpty);
      await press(tester, 'Add');
      final entry = diary.entries(today).single;
      expect(entry.grams, 1.5);
      expect(entry.nutrients, {'energy_kcal': 1.5});
    });

    testWidgets('grams past a limit are explained', (tester) async {
      add({'energy_kcal': 9000}, grams: 1);
      final before = rows();
      await show(tester);
      await tap(tester, find.text('Rice'));
      await tester.enterText(field('Grams'), '1,500');
      await press(tester, 'Save');
      expect(find.text(commaHint), findsOneWidget);
      await tester.enterText(field('Grams'), '5000');
      await press(tester, 'Save');
      expect(
        find.textContaining('more than 10000 kcal or 1000 g'),
        findsOneWidget,
      );
      expect(rows(), before);
    });

    testWidgets('huge old portions show as stored, on both lists', (
      tester,
    ) async {
      add({'energy_kcal': 1}, grams: 1e19, name: 'Big');
      add({'energy_kcal': 1}, grams: 1e300, name: 'Undated');
      final db = open()..execute("UPDATE entry SET day = 'x' WHERE id = 2");
      db.close();
      final before = rows();
      await show(tester);
      expect(find.text('10000000000000000000 g · 1.0 kcal'), findsOneWidget);
      await tap(tester, find.textContaining('unreadable date'));
      expect(find.textContaining('1e+300 g'), findsOneWidget);
      expect(find.textContaining('9223372036854775807'), findsNothing);
      expect(rows(), before);
    });

    testWidgets('an old nutrient is shown in the totals', (tester) async {
      add({'energy_kcal': 7});
      final db = open()
        ..execute("UPDATE entry SET nutrients = '{\"caffeine_mg\":5}'");
      db.close();
      await show(tester);
      expect(find.text('Caffeine'), findsOneWidget);
      expect(find.text('5.0 mg'), findsOneWidget);
    });

    Future<void> askToDelete(WidgetTester tester, String name) async {
      await tap(tester, find.byTooltip('Delete $name'));
      expect(find.text('Delete this entry?'), findsOneWidget);
    }

    for (final undated in [false, true]) {
      testWidgets(
        'deleting ${undated ? 'an undated' : 'a readable'} entry asks first '
        'and reports a failure',
        (tester) async {
          add({'energy_kcal': 1});
          if (undated) {
            final db = open()..execute("UPDATE entry SET day = 'x'");
            db.close();
          }
          final before = rows();
          await show(tester);
          if (undated) {
            await tap(tester, find.textContaining('unreadable date'));
          }

          await askToDelete(tester, 'Rice');
          expect(rows(), before);
          await tap(tester, find.widgetWithText(TextButton, 'Cancel'));
          expect(rows(), before);

          // Dismissing the dialog is not a confirmation either.
          await askToDelete(tester, 'Rice');
          await tester.tapAt(const Offset(5, 5));
          await tester.pumpAndSettle();
          expect(find.text('Delete this entry?'), findsNothing);
          expect(rows(), before);

          await askToDelete(tester, 'Rice');
          final other = open()..execute('BEGIN IMMEDIATE');
          await press(tester, 'Delete');
          other.close();
          expect(
            find.text('Could not delete. The entry is still there.'),
            findsOneWidget,
          );
          expect(rows(), before);
          expect(find.text('Rice'), findsOneWidget);

          await askToDelete(tester, 'Rice');
          await press(tester, 'Delete');
          expect(rows(), isEmpty);
          expect(find.text('Rice'), findsNothing);
        },
      );
    }

    testWidgets('a zero portion says it will not rescale', (tester) async {
      add({'energy_kcal': 100}, grams: 0);
      await show(tester);
      await tap(tester, find.text('Rice'));
      expect(find.textContaining('recorded portion is 0 g'), findsOneWidget);
      await tester.enterText(field('Grams'), '200');
      await press(tester, 'Save');
      expect(find.text('200 g · 100 kcal'), findsOneWidget);
    });

    testWidgets('an overflowing total is unavailable, not Infinity', (
      tester,
    ) async {
      add({'energy_kcal': 1e308, 'iron_mg': 1}, name: 'A');
      add({'energy_kcal': 1e308, 'iron_mg': 1}, name: 'B');
      add({}, name: 'C');
      final before = rows();
      await show(tester);
      await tester.scrollUntilVisible(find.text('2.0 mg'), 200);
      expect(find.text('Unavailable'), findsOneWidget);
      expect(
        find.text(
          'Unavailable: numeric overflow\nIncomplete: known for 2 of 3 entries',
        ),
        findsOneWidget,
      );
      expect(find.textContaining('Infinity'), findsNothing);
      expect(rows(), before);
    });
  });
}
