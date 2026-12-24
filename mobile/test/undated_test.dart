import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:kinesis/diary.dart';
import 'package:kinesis/main.dart';
import 'package:kinesis/screens.dart';
import 'package:sqlite3/sqlite3.dart';

const key = '0000000000000000000000000000000000000000000000000000000000000001';

const v1Schema =
    'CREATE TABLE entry (id INTEGER PRIMARY KEY, day TEXT NOT NULL, '
    'name TEXT NOT NULL, grams REAL, nutrients TEXT NOT NULL)';

// `day` values as SQL.
const malformed = [
  "''", "' '", "'   '", "char(9)", "' 2026-03-01'", "'2026-03-01 '",
  "'2026-03-01' || char(10)", "'2026-03-01T10:00:00'", "'2026-3-1'",
  "'20260301'", "'01-03-2026'", "'2026/03/01'", "'+012026-03-01'",
  "'-001-03-01'", "'now'", "'२०२६-०३-०१'", "'2026-02-29'", "'2026-02-30'",
  "'1900-02-29'", "'2026-04-31'", "'2026-06-31'", "'2026-09-31'",
  "'2026-11-31'", "'2026-01-32'", "'2026-01-00'", "'2026-00-10'",
  "'2026-13-01'", "'aaaa-bb-cc'",
  // Numbers, blobs, invalid UTF-8 and embedded NUL.
  '20260301', '2461101.5', '-1', '9e999', "x''", "x'00'",
  "x'323032362d30332d3031'", "CAST(x'80ff' AS TEXT)",
  "CAST(x'323032362d30332d30310078' AS TEXT)",
  "CAST(x'323032362d30332d3000' AS TEXT)",
];

const valid = [
  "'0000-01-01'",
  "'0001-01-01'",
  "'1970-01-01'",
  "'2000-02-29'",
  "'2024-02-29'",
  "'2026-02-28'",
  "'2026-03-01'",
  "'2026-04-30'",
  "'2026-12-31'",
  "'9999-12-31'",
];

void main() {
  late Directory directory;
  late String path;
  late Diary diary;
  final now = DateTime.now().toIso8601String().substring(0, 10);

  setUp(() {
    directory = Directory.systemTemp.createTempSync('kinesis-undated');
    path = '${directory.path}/diary.db';
    diary = Diary.open(path, key);
  });
  tearDown(() {
    diary.close();
    directory.deleteSync(recursive: true);
  });

  T raw<T>(T Function(Database db) use, [String? at]) {
    final db = sqlite3.open(at ?? path)..execute("PRAGMA key = '$key'");
    try {
      return use(db);
    } finally {
      db.close();
    }
  }

  void insert(
    String day, {
    String name = "'n'",
    String grams = '100',
    String nutrients = "'{\"energy_kcal\":500}'",
  }) => raw(
    (db) => db.execute(
      'INSERT INTO entry (day, name, grams, nutrients) '
      'VALUES ($day, $name, $grams, $nutrients)',
    ),
  );

  // Every column that existed in version 1, by type and bytes.
  List<List<Object?>> stored([String? at]) => raw(
    (db) => db
        .select(
          'SELECT ${[
            for (final c in ['id', 'day', 'name', 'grams', 'nutrients']) 'typeof($c), hex($c)',
          ].join(', ')} FROM entry ORDER BY id',
        )
        .rows,
    at,
  );

  Set<int> undated() => {for (final u in diary.undatedEntries()) u.entry.id};

  for (final value in malformed) {
    test('$value is not a date', () {
      insert(value);
      final before = stored();
      final found = diary.undatedEntries().single;
      final hex = [
        for (final b in found.day) b.toRadixString(16).padLeft(2, '0'),
      ].join().toUpperCase();
      expect((found.dayType, hex), (before.single[2], before.single[3]));
      for (final day in [DateTime(2026, 3, 1), DateTime.now()]) {
        expect(diary.entries(day), isEmpty);
      }
      expect(stored(), before);
    });
  }

  for (final value in [...valid, "'$now'"]) {
    test('$value is a date', () {
      insert(value);
      expect(undated(), isEmpty);
    });
  }

  test('the date rule agrees with the calendar', () {
    final expected = <int>{};
    var id = 0;
    final db = sqlite3.open(path)..execute("PRAGMA key = '$key'");
    db.execute('BEGIN');
    for (final year in [0, 1, 4, 100, 400, 1900, 2000, 2024, 2026, 2100]) {
      for (var month = 0; month <= 13; month++) {
        for (var day = 0; day <= 32; day++) {
          final date = DateTime.utc(year, month, day);
          id++;
          if (date.year != year || date.month != month || date.day != day) {
            expected.add(id);
          }
          final text =
              '${'$year'.padLeft(4, '0')}-'
              '${'$month'.padLeft(2, '0')}-${'$day'.padLeft(2, '0')}';
          db.execute(
            "INSERT INTO entry (day, name, nutrients) VALUES (?, 'n', '{}')",
            [text],
          );
        }
      }
    }
    db
      ..execute('COMMIT')
      ..close();
    expect(undated(), expected);
  });

  test('deleted rows are left out', () {
    insert("''");
    insert("'x'");
    raw((db) => db.execute("UPDATE entry SET deleted_at = '' WHERE id = 1"));
    expect(undated(), {2});
  });

  test('other unreadable fields do not hide an entry', () {
    insert("x'00'", name: "x'80'", grams: "'abc'", nutrients: "'x'");
    final found = diary.undatedEntries().single.entry;
    expect(found.problems, ['name', 'portion', 'nutrients']);
    diary.delete(found.id);
    expect(stored(), isEmpty);
  });

  test('a stored date is shown as text only when it can be read', () {
    expect(storedDate('text', ' 2026-02-30'.codeUnits), '" 2026-02-30"');
    expect(storedDate('text', []), '""');
    expect(storedDate('text', [0x80, 0xff]), 'text, 2 bytes: 80 ff');
    expect(storedDate('text', [0x31, 0]), 'text, 2 bytes: 31 00');
    // A right-to-left override would disguise what is stored.
    expect(storedDate('text', [0xe2, 0x80, 0xae]), 'text, 3 bytes: e2 80 ae');
    expect(storedDate('blob', [0x31]), 'binary, 1 bytes: 31');
    expect(
      storedDate('blob', List.filled(1000, 0)),
      'binary, 1000 bytes: ${List.filled(64, '00').join(' ')} …',
    );
  });

  test('upgrading from version 1 and reopening keep the values', () {
    final old = '${directory.path}/old.db';
    raw((db) {
      db
        ..execute(v1Schema)
        ..userVersion = 1;
      for (final value in [...malformed, ...valid]) {
        db.execute(
          'INSERT INTO entry (day, name, nutrients) '
          "VALUES ($value, 'n', '{}')",
        );
      }
    }, old);
    final before = stored(old);
    for (var open = 0; open < 2; open++) {
      final upgraded = Diary.open(old, key);
      expect(upgraded.undatedEntries(), hasLength(malformed.length));
      upgraded.close();
      expect(stored(old), before);
    }
    expect(stored('$old.v1.bak'), before);
  });

  group('on the screen', () {
    Future<void> show(WidgetTester tester) => tester.pumpWidget(
      KinesisApp(
        diary: diary,
        client: MockClient((_) async => http.Response('', 500)),
      ),
    );

    testWidgets('no notice without malformed dates', (tester) async {
      insert("'$now'");
      insert("'2020-01-01'");
      await show(tester);
      expect(find.textContaining('unreadable date'), findsNothing);
    });

    testWidgets('one entry is counted in the singular', (tester) async {
      insert("''");
      await show(tester);
      expect(
        find.text('Needs attention: 1 entry with an unreadable date'),
        findsOneWidget,
      );
    });

    testWidgets('entries are listed apart and deleted one by one', (
      tester,
    ) async {
      insert("'$now'", name: "'Rice'", nutrients: "'{\"energy_kcal\":130}'");
      insert("'2026-02-30'", name: "'Dal'");
      insert("x'00ff'", name: "x'80'", nutrients: "'x'");
      final before = stored();
      await show(tester);

      final notice = find.text(
        'Needs attention: 2 entries with an unreadable date',
      );
      expect(notice, findsOneWidget);
      expect(find.text('Dal'), findsNothing);
      // Today's total counts Rice alone.
      expect(find.text('130 kcal'), findsOneWidget);
      expect(find.text('100 g · 130 kcal'), findsOneWidget);

      await tester.tap(notice);
      await tester.pumpAndSettle();
      expect(find.text('Rice'), findsNothing);
      expect(
        find.text('100 g · Calories 500 kcal\nStored date: "2026-02-30"'),
        findsOneWidget,
      );
      expect(
        find.text(
          '100 g\nCannot read name, nutrients.\n'
          'Stored date: binary, 2 bytes: 00 ff',
        ),
        findsOneWidget,
      );
      // Looking does not open an editor.
      await tester.tap(find.text('Dal'));
      await tester.pumpAndSettle();
      expect(find.text('Edit entry'), findsNothing);
      expect(stored(), before);

      await tester.tap(find.byTooltip('Delete Dal'));
      await tester.pumpAndSettle();
      expect(find.text('Delete this entry?'), findsOneWidget);
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      expect(stored(), before);

      await tester.tap(find.byTooltip('Delete Dal'));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(FilledButton, 'Delete'));
      await tester.pumpAndSettle();
      expect(stored(), [before[0], before[2]]);

      await tester.pageBack();
      await tester.pumpAndSettle();
      expect(
        find.text('Needs attention: 1 entry with an unreadable date'),
        findsOneWidget,
      );
      expect(find.text('130 kcal'), findsOneWidget);
    });
  });
}
