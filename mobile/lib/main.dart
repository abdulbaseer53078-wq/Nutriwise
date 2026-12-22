import 'dart:io';
import 'dart:math';

import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:http/http.dart' as http;
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import 'diary.dart';
import 'screens.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  try {
    runApp(NutriwiseApp(diary: await _openDiary(), client: http.Client()));
  } catch (error) {
    // The file is left untouched so that nothing is lost.
    debugPrint('Could not open the diary: ${error.runtimeType}');
    runApp(
      const MaterialApp(
        home: Scaffold(
          body: Center(child: Text('Could not open your food diary.')),
        ),
      ),
    );
  }
}

Future<Diary> _openDiary() async {
  final directory = await getApplicationSupportDirectory();
  final file = File(p.join(directory.path, 'diary.db'));
  const storage = FlutterSecureStorage();
  var key = await storage.read(key: 'diary_key');
  if (key == null) {
    // Never replace the key of an existing diary.
    if (file.existsSync()) throw StateError('Diary key is missing');
    final random = Random.secure();
    key = List.generate(
      32,
      (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0'),
    ).join();
    await storage.write(key: 'diary_key', value: key);
  }
  return Diary.open(file.path, key);
}

class NutriwiseApp extends StatelessWidget {
  const NutriwiseApp({super.key, required this.diary, required this.client});

  final Diary diary;
  final http.Client client;

  @override
  Widget build(BuildContext context) => MaterialApp(
    title: 'Nutriwise',
    home: DiaryScreen(diary: diary, client: client),
  );
}
