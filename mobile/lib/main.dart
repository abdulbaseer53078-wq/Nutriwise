import 'dart:io';
import 'dart:math';

import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:http/http.dart' as http;
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import 'diary.dart';
import 'screens.dart';

// All three protect the diary key: a storage or cipher error must only fail, never
// reset or rewrite what is stored. Both migrate options can delete it in 11.2.0.
const secureStorage = FlutterSecureStorage(
  aOptions: AndroidOptions(
    resetOnError: false,
    migrateOnAlgorithmChange: false,
    migrateWithBackup: false,
  ),
);

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  final client = http.Client();
  runApp(
    Startup(
      client: client,
      open: () async => openDiary(
        (await getApplicationSupportDirectory()).path,
        readKey: () => secureStorage.read(key: 'diary_key'),
        writeKey: (key) => secureStorage.write(key: 'diary_key', value: key),
        readMarker: () => secureStorage.read(key: 'diary_installed'),
        writeMarker: () =>
            secureStorage.write(key: 'diary_installed', value: 'yes'),
      ),
    ),
  );
}

/// Opens the diary, creating one only on a new installation. Any `diary.*` file
/// (diary, journal, backup or marker) or the secure-storage marker means this is
/// not one. The key alone does not, as it is saved before the diary exists.
/// Throws rather than delete or replace anything.
Future<Diary> openDiary(
  String directory, {
  required Future<String?> Function() readKey,
  required Future<void> Function(String key) writeKey,
  required Future<String?> Function() readMarker,
  required Future<void> Function() writeMarker,
}) async {
  final file = File(p.join(directory, 'diary.db'));
  // A failed listing or marker read throws: it is not proof of a new install.
  final names = [
    for (final f in Directory(directory).listSync()) p.basename(f.path),
  ];
  final marked = await readMarker() != null;
  final existing = marked || names.any((name) => name.startsWith('diary.'));
  // Checked before SQLite touches anything: opening an empty file can remove
  // its journal.
  if (existing && (!names.contains('diary.db') || file.lengthSync() == 0)) {
    throw StateError('Diary is missing or empty');
  }
  var key = await readKey();
  if (key == null) {
    // Never replace the key of an existing diary.
    if (existing) throw StateError('Diary key is missing');
    final random = Random.secure();
    key = List.generate(
      32,
      (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0'),
    ).join();
    await writeKey(key);
    // A diary encrypted with a key that was not saved could never be reopened.
    if (await readKey() != key) throw StateError('Diary key was not saved');
  }
  if (!existing) {
    // Built under another name, so that diary.db only ever appears complete.
    // Leftovers of an interrupted first run never held any entries.
    final fresh = File(p.join(directory, 'new-diary.tmp'));
    for (final leftover in [fresh, File('${fresh.path}-journal')]) {
      if (leftover.existsSync()) leftover.deleteSync();
    }
    Diary.open(fresh.path, key).close();
    fresh.renameSync(file.path);
  }
  final diary = Diary.open(file.path, key, mustExist: true);
  try {
    // Written only once the diary has opened; also adds them to older installs.
    final marker = File(p.join(directory, 'diary.installed'));
    if (!marker.existsSync()) marker.writeAsStringSync('', flush: true);
    if (!marked) await writeMarker();
  } catch (_) {
    diary.close();
    rethrow;
  }
  return diary;
}

/// Shows the diary once it opens, or an error that can be retried.
class Startup extends StatefulWidget {
  const Startup({super.key, required this.open, required this.client});

  final Future<Diary> Function() open;
  final http.Client client;

  @override
  State<Startup> createState() => _StartupState();
}

class _StartupState extends State<Startup> {
  late Future<Diary> _diary = _open();

  Future<Diary> _open() async {
    try {
      return await widget.open();
    } catch (error) {
      // Type only: messages may contain sensitive details.
      debugPrint('Could not open the diary: ${error.runtimeType}');
      rethrow;
    }
  }

  @override
  Widget build(BuildContext context) => FutureBuilder<Diary>(
    future: _diary,
    builder: (context, snapshot) {
      final done = snapshot.connectionState == ConnectionState.done;
      if (done && snapshot.hasData) {
        return KinesisApp(diary: snapshot.data!, client: widget.client);
      }
      return MaterialApp(
        title: 'Kinesis',
        home: Scaffold(
          body: Center(
            child: !done
                ? const CircularProgressIndicator(
                    semanticsLabel: 'Opening your diary',
                  )
                : Padding(
                    padding: const EdgeInsets.all(24),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        const Text(
                          'Could not open your food diary. The app has not '
                          'deleted or replaced it. Try again, or close and '
                          'reopen the app.',
                          textAlign: TextAlign.center,
                        ),
                        const SizedBox(height: 16),
                        FilledButton(
                          onPressed: () => setState(() {
                            _diary = _open();
                          }),
                          child: const Text('Try again'),
                        ),
                      ],
                    ),
                  ),
          ),
        ),
      );
    },
  );
}

class KinesisApp extends StatelessWidget {
  const KinesisApp({
    super.key,
    required this.diary,
    required this.client,
    this.now = DateTime.now,
  });

  final Diary diary;
  final http.Client client;
  final DateTime Function() now;

  @override
  Widget build(BuildContext context) => MaterialApp(
    title: 'Kinesis',
    home: DiaryScreen(diary: diary, client: client, now: now),
  );
}
