import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:kinesis/diary.dart';
import 'package:kinesis/main.dart';

const key = '0000000000000000000000000000000000000000000000000000000000000001';

final first = DateTime(2026, 3, 1);
final second = DateTime(2026, 3, 2);

void main() {
  late Directory directory;
  late Diary diary;
  late DateTime clock;
  late int reads;

  setUp(() {
    directory = Directory.systemTemp.createTempSync('kinesis-day');
    diary = Diary.open('${directory.path}/diary.db', key);
    clock = DateTime(2026, 3, 1, 23, 59);
    reads = 0;
  });
  tearDown(() {
    diary.close();
    directory.deleteSync(recursive: true);
  });

  void add(DateTime day, String name, double kcal) => diary.add(
    day,
    name,
    100,
    {'energy_kcal': kcal},
    origin: EntryOrigin.food,
  );

  Future<void> show(WidgetTester tester) {
    add(first, 'Dinner', 500);
    add(second, 'Breakfast', 300);
    return tester.pumpWidget(
      KinesisApp(
        diary: diary,
        client: MockClient((_) async => http.Response('', 500)),
        now: () {
          reads++;
          return clock;
        },
      ),
    );
  }

  // Moves the clock and the test's timers together.
  Future<void> wait(WidgetTester tester, Duration time) async {
    clock = clock.add(time);
    await tester.pump(time);
  }

  Future<void> background(WidgetTester tester) async {
    for (final state in [
      AppLifecycleState.inactive,
      AppLifecycleState.hidden,
      AppLifecycleState.paused,
    ]) {
      tester.binding.handleAppLifecycleStateChanged(state);
    }
  }

  Future<void> resume(WidgetTester tester) async {
    for (final state in [
      AppLifecycleState.hidden,
      AppLifecycleState.inactive,
      AppLifecycleState.resumed,
    ]) {
      tester.binding.handleAppLifecycleStateChanged(state);
    }
    await tester.pump();
  }

  void expectDay(String name, String kcal) {
    expect(find.text(name), findsOneWidget);
    expect(find.text('100 g · $kcal'), findsOneWidget);
    expect(find.text(kcal), findsOneWidget); // The total.
    expect(find.byIcon(Icons.delete_outline), findsOneWidget);
  }

  testWidgets('midnight passes while Today is open', (tester) async {
    await show(tester);
    expectDay('Dinner', '500 kcal');
    await wait(tester, const Duration(seconds: 59));
    expectDay('Dinner', '500 kcal');
    await wait(tester, const Duration(seconds: 1));
    expectDay('Breakfast', '300 kcal');
    // And again the next night.
    add(DateTime(2026, 3, 3), 'Lunch', 700);
    await wait(tester, const Duration(days: 1));
    expectDay('Lunch', '700 kcal');
  });

  testWidgets('the app is resumed after midnight', (tester) async {
    await show(tester);
    await background(tester);
    // A sleeping device: the clock moves on, timers do not.
    clock = DateTime(2026, 3, 2, 7);
    await resume(tester);
    expectDay('Breakfast', '300 kcal');
  });

  testWidgets('no timer runs while the app is hidden', (tester) async {
    await show(tester);
    await background(tester);
    final before = reads;
    await wait(tester, const Duration(days: 2));
    expect(reads, before);
  });

  testWidgets('a changed device date is picked up on return', (tester) async {
    await show(tester);
    await background(tester);
    clock = second;
    await resume(tester);
    expectDay('Breakfast', '300 kcal');
    // And backwards again.
    await background(tester);
    clock = first;
    await resume(tester);
    expectDay('Dinner', '500 kcal');
  });

  testWidgets('the timer follows a clock that was set back', (tester) async {
    await show(tester);
    clock = DateTime(2026, 3, 1, 12);
    // The old timer fires early, finds the same date and waits again.
    await tester.pump(const Duration(minutes: 1));
    expectDay('Dinner', '500 kcal');
    await wait(tester, const Duration(hours: 12));
    expectDay('Breakfast', '300 kcal');
  });

  testWidgets('returning on the same date does not read again', (tester) async {
    await show(tester);
    add(first, 'Snack', 50);
    await background(tester);
    await resume(tester);
    // Not rebuilt, so the row added behind its back is not there.
    expect(find.text('Snack'), findsNothing);
  });

  testWidgets('repeated returns leave one timer', (tester) async {
    await show(tester);
    for (var i = 0; i < 5; i++) {
      await background(tester);
      await resume(tester);
    }
    reads = 0;
    await wait(tester, const Duration(minutes: 1));
    // One read by the single timer and one by the rebuild.
    expect(reads, 2);
  });

  testWidgets('closing the screen stops the timer and listener', (
    tester,
  ) async {
    await show(tester);
    await tester.pumpWidget(const SizedBox());
    reads = 0;
    await background(tester);
    await resume(tester);
    await wait(tester, const Duration(days: 2));
    expect(reads, 0);
  });

  testWidgets('entries keep their dates', (tester) async {
    await show(tester);
    await wait(tester, const Duration(minutes: 1));
    expect(diary.entries(first).single.name, 'Dinner');
    expect(diary.entries(second).single.name, 'Breakfast');
    expect(diary.undatedEntries(), isEmpty);
  });
}
