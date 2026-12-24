import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:kinesis/diary.dart';
import 'package:kinesis/main.dart';
import 'package:kinesis/nutrition.dart';

const key = '0000000000000000000000000000000000000000000000000000000000000001';

void main() {
  late Directory directory;
  late String path;

  setUp(() {
    directory = Directory.systemTemp.createTempSync('kinesis');
    path = '${directory.path}/diary.db';
  });
  tearDown(() => directory.deleteSync(recursive: true));

  test('totals keep unknown apart from zero', () {
    final sums = totals([
      scale({'energy_kcal': 130, 'iron_mg': 1}, 200),
      {'energy_kcal': 100},
    ]);
    expect(sums['energy_kcal'], (sum: 360.0, known: 2));
    expect(sums['iron_mg'], (sum: 2.0, known: 1));
    expect(parseAmount('NaN', max: 10), isNull);
    expect(parseAmount('2,5', max: 10), 2.5);
  });

  test('diary is encrypted and needs the right key', () {
    Diary.open(path, key)
      ..add(DateTime(2026, 1, 2), 'Secret lunch', 100, {
        'energy_kcal': 1,
      }, origin: EntryOrigin.food)
      ..close();

    final bytes = String.fromCharCodes(File(path).readAsBytesSync());
    expect(bytes, isNot(startsWith('SQLite format 3')));
    expect(bytes, isNot(contains('Secret lunch')));
    expect(() => Diary.open(path, key.replaceAll('1', '2')), throwsException);

    final diary = Diary.open(path, key);
    expect(diary.entries(DateTime(2026, 1, 2)).single.name, 'Secret lunch');
    expect(diary.entries(DateTime(2026, 1, 3)), isEmpty);
    diary.close();
  });

  testWidgets('search, log a portion, delete it', (tester) async {
    final diary = Diary.open(path, key);
    addTearDown(diary.close);
    final client = MockClient(
      (request) async => http.Response(
        '{"items":[{"name":"Rice, cooked","per_100g":{"energy_kcal":130}}]}',
        200,
      ),
    );
    await tester.pumpWidget(KinesisApp(diary: diary, client: client));

    await tester.tap(find.text('Add food'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), 'rice');
    await tester.testTextInput.receiveAction(TextInputAction.search);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Rice, cooked'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextFormField), '200');
    await tester.tap(find.widgetWithText(FilledButton, 'Add'));
    await tester.pumpAndSettle();

    expect(find.text('200 g · 260 kcal'), findsOneWidget);

    await tester.tap(find.byTooltip('Delete Rice, cooked'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilledButton, 'Delete'));
    await tester.pumpAndSettle();
    expect(find.text('Nothing logged today'), findsOneWidget);
  });

  testWidgets('quick entry', (tester) async {
    final diary = Diary.open(path, key);
    addTearDown(diary.close);
    final client = MockClient((_) async => http.Response('', 500));
    await tester.pumpWidget(KinesisApp(diary: diary, client: client));

    await tester.tap(find.byTooltip('Quick entry'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextFormField).at(0), 'Chai');
    await tester.enterText(find.byType(TextFormField).at(1), '90');
    await tester.tap(find.widgetWithText(FilledButton, 'Add'));
    await tester.pumpAndSettle();

    expect(diary.entries(DateTime.now()).single.nutrients, {'energy_kcal': 90});
  });
}
