import 'dart:convert';

import 'package:sqlite3/sqlite3.dart';

import 'nutrition.dart';

typedef Entry = ({int id, String name, double? grams, Nutrients nutrients});

/// The food log, stored encrypted on the device.
class Diary {
  Diary._(this._db);

  final Database _db;

  /// [key] is a 64-character hex string. Throws if it does not open the file.
  factory Diary.open(String path, String key) {
    if (!RegExp(r'^[0-9a-f]{64}$').hasMatch(key)) {
      throw ArgumentError('Invalid database key');
    }
    final db = sqlite3.open(path);
    try {
      // Fail closed: plain SQLite would silently ignore PRAGMA key.
      if (db.select('PRAGMA cipher').isEmpty) {
        throw StateError('SQLite has no encryption support');
      }
      db.execute("PRAGMA key = '$key'");
      db.execute(
        'CREATE TABLE IF NOT EXISTS entry ('
        'id INTEGER PRIMARY KEY, day TEXT NOT NULL, name TEXT NOT NULL, '
        'grams REAL, nutrients TEXT NOT NULL)',
      );
    } catch (_) {
      db.close();
      rethrow;
    }
    return Diary._(db);
  }

  void add(DateTime day, String name, double? grams, Nutrients nutrients) {
    _db.execute(
      'INSERT INTO entry (day, name, grams, nutrients) VALUES (?, ?, ?, ?)',
      [_day(day), name, grams, jsonEncode(nutrients)],
    );
  }

  List<Entry> entries(DateTime day) => [
    for (final row in _db.select(
      'SELECT id, name, grams, nutrients FROM entry WHERE day = ? ORDER BY id',
      [_day(day)],
    ))
      (
        id: row['id'] as int,
        name: row['name'] as String,
        grams: row['grams'] as double?,
        nutrients: toNutrients(jsonDecode(row['nutrients'] as String)),
      ),
  ];

  void delete(int id) => _db.execute('DELETE FROM entry WHERE id = ?', [id]);

  void close() => _db.close();

  static String _day(DateTime d) => d.toIso8601String().substring(0, 10);
}

Nutrients toNutrients(Object? json) => {
  for (final e in (json as Map).entries)
    e.key as String: (e.value as num).toDouble(),
};
