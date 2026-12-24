import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:kinesis/diary.dart';
import 'package:kinesis/main.dart';
import 'package:sqlite3/sqlite3.dart';

/// Test double for secure storage. Does not model the Android KeyStore.
class FakeStore {
  String? key;
  String? marker;
  int writes = 0;
  bool failMarkerRead = false,
      failMarkerWrite = false,
      failRead = false,
      failReadBack = false,
      failWrite = false,
      dropWrite = false;

  Future<String?> read() async {
    if (failRead || (failReadBack && writes > 0)) {
      throw Exception('read failed');
    }
    return key;
  }

  Future<String?> readMarker() async =>
      failMarkerRead ? throw Exception('marker read failed') : marker;

  Future<void> writeMarker() async {
    if (failMarkerWrite) throw Exception('marker write failed');
    marker = 'yes';
  }

  Future<void> write(String value) async {
    writes++;
    if (failWrite) throw Exception('write failed');
    if (!dropWrite) key = value;
  }
}

void main() {
  late Directory directory;
  late File file;
  late FakeStore store;

  Future<Diary> open() => openDiary(
    directory.path,
    readKey: store.read,
    writeKey: store.write,
    readMarker: store.readMarker,
    writeMarker: store.writeMarker,
  );

  File inDirectory(String name) => File('${directory.path}/$name');

  Map<String, List<int>> files() => {
    for (final f in directory.listSync().whereType<File>())
      f.uri.pathSegments.last: f.readAsBytesSync(),
  };

  // Refuses, without a key write and without creating or changing any file.
  Future<void> expectRefusal() async {
    final before = files();
    final key = store.key, writes = store.writes;
    await expectLater(open(), throwsA(anything));
    expect((store.writes, store.key), (writes, key));
    expect(files(), before);
  }

  Future<List<int>> createDiary() async {
    (await open())
      ..add(DateTime(2026, 1, 2), 'Lunch', 100, {
        'energy_kcal': 1,
      }, origin: EntryOrigin.food)
      ..close();
    return file.readAsBytesSync();
  }

  setUp(() {
    directory = Directory.systemTemp.createTempSync('kinesis');
    file = File('${directory.path}/diary.db');
    store = FakeStore();
  });
  tearDown(() => directory.deleteSync(recursive: true));

  test('secure storage never resets or migrates on error', () {
    final options = secureStorage.aOptions.toMap();
    expect(options['resetOnError'], 'false');
    expect(options['migrateOnAlgorithmChange'], 'false');
    expect(options['migrateWithBackup'], 'false');
  });

  test('first run creates a key once, later runs reuse it', () async {
    await createDiary();
    final key = store.key;
    expect(key, matches(RegExp(r'^[0-9a-f]{64}$')));

    final diary = await open();
    expect(diary.entries(DateTime(2026, 1, 2)).single.name, 'Lunch');
    diary.close();
    expect((store.writes, store.key), (1, key));
  });

  test('read failure changes nothing, and a retry succeeds', () async {
    final before = await createDiary();
    store.failRead = true;
    await expectLater(open(), throwsException);
    expect(store.writes, 1);
    expect(file.readAsBytesSync(), before);

    store.failRead = false;
    (await open()).close();
  });

  test('read failure on first run writes no key', () async {
    store.failRead = true;
    await expectLater(open(), throwsException);
    expect((store.writes, file.existsSync()), (0, false));
  });

  test('write failure creates no diary', () async {
    store.failWrite = true;
    await expectLater(open(), throwsException);
    expect(file.existsSync(), false);
  });

  test('a key that was not saved creates no diary', () async {
    store.dropWrite = true;
    await expectLater(open(), throwsStateError);
    expect(file.existsSync(), false);
  });

  test('a read-back that throws creates no diary', () async {
    store.failReadBack = true;
    await expectLater(open(), throwsException);
    expect((store.writes, file.existsSync()), (1, false));

    // The saved key is reused on the next attempt, not replaced.
    final saved = store.key;
    store.failReadBack = false;
    (await open()).close();
    expect((store.writes, store.key), (1, saved));
  });

  for (final (name, bad) in [
    ('missing', null),
    ('the reset message', 'Data has been reset'),
    ('wrong', 'f' * 64),
  ]) {
    test('existing diary with $name key is left untouched', () async {
      final before = await createDiary();
      final original = store.key;
      store.key = bad;
      await expectLater(open(), throwsA(anything));
      expect((store.writes, store.key), (1, bad));
      expect(file.readAsBytesSync(), before);

      store.key = original;
      (await open()).close();
    });
  }

  test('a new installation creates a diary, then both markers', () async {
    await createDiary();
    expect(files().keys.toSet(), {'diary.db', 'diary.installed'});
    expect(store.marker, isNotNull);
  });

  test('a saved key alone does not block a new installation', () async {
    store.key = 'a' * 64;
    (await open()).close();
    expect((store.writes, file.existsSync()), (0, true));
  });

  test('leftovers of an interrupted first run are replaced', () async {
    store.key = 'a' * 64;
    inDirectory('new-diary.tmp').writeAsStringSync('half a diary');
    inDirectory('new-diary.tmp-journal').writeAsStringSync('journal');
    (await open()).close();
    expect(files().keys.toSet(), {'diary.db', 'diary.installed'});
  });

  // Each is the only surviving sign of an earlier installation. The key is
  // removed too in one variant, so that no replacement may be written.
  for (final evidence in [
    'secure marker',
    'diary.installed',
    'diary.db-journal',
    'diary.db.backup-tmp',
    'diary.db.v0.bak',
    'diary.db.v0.bak.1',
    'diary.db.v1.bak',
    'diary.db.v7.bak.12',
  ]) {
    for (final keyKept in [true, false]) {
      test('missing diary, only $evidence, key kept: $keyKept', () async {
        if (keyKept) store.key = 'a' * 64;
        if (evidence == 'secure marker') {
          store.marker = 'yes';
        } else {
          inDirectory(evidence).writeAsStringSync('old');
        }
        await expectRefusal();
        expect(file.existsSync(), false);
      });
    }
  }

  test('a zero-byte diary is refused, even with no other evidence', () async {
    store.key = 'a' * 64;
    file.writeAsBytesSync([]);
    await expectRefusal();
  });

  test('a zero-byte diary and its journal are left as they are', () async {
    await createDiary();
    file.writeAsBytesSync([]);
    inDirectory('diary.db-journal').writeAsStringSync('journal');
    await expectRefusal();
  });

  test('a diary without its table is not filled in', () async {
    await createDiary();
    final db = sqlite3.open(file.path)..execute("PRAGMA key = '${store.key}'");
    db
      ..execute('DROP TABLE entry')
      ..userVersion = 0
      ..close();
    await expectRefusal();
  });

  test('a damaged diary is refused, not replaced', () async {
    final bytes = await createDiary();
    bytes[bytes.length - 100] ^= 0xff;
    file.writeAsBytesSync(bytes);
    await expectRefusal();
  });

  test('a marker that cannot be read is not a new installation', () async {
    store.failMarkerRead = true;
    await expectRefusal();
    expect(store.key, isNull);
    expect(files(), isEmpty);
  });

  test('a directory that cannot be listed is not a new installation', () async {
    await expectLater(
      openDiary(
        '${directory.path}/absent',
        readKey: store.read,
        writeKey: store.write,
        readMarker: store.readMarker,
        writeMarker: store.writeMarker,
      ),
      throwsA(isA<FileSystemException>()),
    );
    expect(store.writes, 0);
  });

  test('a diary without markers opens and gains them', () async {
    await createDiary();
    inDirectory('diary.installed').deleteSync();
    store.marker = null;
    final diary = await open();
    expect(diary.entries(DateTime(2026, 1, 2)).single.name, 'Lunch');
    diary.close();
    expect(inDirectory('diary.installed').existsSync(), true);
    expect(store.marker, isNotNull);
  });

  test('stopped before the markers, the diary file still protects', () async {
    store.failMarkerWrite = true;
    await expectLater(open(), throwsException);
    // As if stopped before either marker was written.
    inDirectory('diary.installed').deleteSync();
    expect((store.marker, file.existsSync()), (null, true));

    final bytes = file.readAsBytesSync();
    final key = store.key;
    store.key = null;
    await expectRefusal();
    file.writeAsBytesSync([]);
    store.key = key;
    await expectRefusal();

    file.writeAsBytesSync(bytes);
    store.failMarkerWrite = false;
    (await open()).close();
    expect(store.marker, isNotNull);
  });

  testWidgets('shows a retryable error, then opens the diary', (tester) async {
    await createDiary();
    store.failRead = true;
    Diary? diary;
    addTearDown(() => diary?.close());
    await tester.pumpWidget(
      Startup(
        client: MockClient((_) async => http.Response('', 500)),
        open: () async => diary = await open(),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.textContaining('has not deleted or replaced'), findsOneWidget);

    store.failRead = false;
    await tester.tap(find.widgetWithText(FilledButton, 'Try again'));
    await tester.pumpAndSettle();
    expect(find.text('Today'), findsOneWidget);
  });
}
