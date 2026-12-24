import 'dart:convert';
import 'dart:io';

import 'package:sqlite3/sqlite3.dart';

import 'migration.dart';
import 'nutrition.dart';
import 'verification.dart';

export 'migration.dart'
    show
        Migration,
        MigrationDb,
        MigrationStep,
        NewTable,
        Schema,
        TableChange,
        diaryMigrations,
        schemaOf;

/// A stored entry. [problems] names what of it cannot be read ("name",
/// "portion", "nutrients"); such a value is null here and unchanged on disk.
/// An entry with problems must be left out of totals. A null [grams] without a
/// problem means that no portion was recorded.
typedef Entry = ({
  int id,
  String? name,
  double? grams,
  Nutrients? nutrients,
  List<String> problems,
});

/// How an entry was made, stored by name. Entries from before version 2 of the
/// diary have none.
enum EntryOrigin {
  /// A food picked in the food search, with a portion in grams.
  food,

  /// Numbers typed by the user.
  manual,
}

/// The file operations behind a backup, replaceable to test their failures.
class BackupFiles {
  const BackupFiles();

  /// Has SQLite write a copy, encrypted with the same key. Never read the
  /// diary file directly while it is locked: on Android and iOS, closing that
  /// handle would release the lock.
  void copy(Database from, File to) {
    from.execute('VACUUM INTO ?', [to.path]);
    // SQLite does not flush this file to storage itself.
    to.openSync(mode: FileMode.append)
      ..flushSync()
      ..closeSync();
  }

  void rename(File file, String path) => file.renameSync(path);
}

/// The nutrients a user can type or correct, with the largest value accepted.
const editableNutrients = <String, double>{
  'energy_kcal': 10000,
  'protein_g': 1000,
  'carbohydrate_g': 1000,
  'fat_g': 1000,
};

/// A stored `day` as it is: its SQLite type ("text" or "blob") and its bytes.
typedef UndatedEntry = ({Entry entry, String dayType, List<int> day});

/// True only for the text of a real `YYYY-MM-DD` date. Spelled out rather than
/// left to `date()`, whose handling of dates like 30 February varies between
/// SQLite versions. The byte length rules out anything after a NUL.
const _isDate = '''
typeof(day) = 'text' AND length(CAST(day AS BLOB)) = 10
AND day GLOB '[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]'
AND substr(day, 6, 2) BETWEEN '01' AND '12'
AND substr(day, 9, 2) BETWEEN '01' AND CASE
  WHEN substr(day, 6, 2) IN ('04', '06', '09', '11') THEN '30'
  WHEN substr(day, 6, 2) <> '02' THEN '31'
  WHEN substr(day, 1, 4) % 4 = 0
    AND (substr(day, 1, 4) % 100 <> 0 OR substr(day, 1, 4) % 400 = 0) THEN '29'
  ELSE '28'
END''';

/// The food log, stored encrypted on the device.
class Diary {
  Diary._(this._db);

  final Database _db;

  /// [key] is a 64-character hex string. Throws if it does not open the file,
  /// or if the file cannot be checked, backed up and migrated. Nothing is ever
  /// deleted, and a failed migration leaves the diary at its old version.
  /// With [mustExist], a file without a diary table is refused, not filled in.
  factory Diary.open(
    String path,
    String key, {
    bool mustExist = false,
    List<Migration> migrations = diaryMigrations,
    BackupFiles backups = const BackupFiles(),
  }) {
    if (!RegExp(r'^[0-9a-f]{64}$').hasMatch(key)) {
      throw ArgumentError('Invalid database key');
    }
    for (var i = 0; i < migrations.length; i++) {
      if (migrations[i].from != i || migrations[i].to != i + 1) {
        throw ArgumentError('Migration steps are out of order');
      }
    }
    final db = _connect(path, key);
    try {
      // Locked before anything is read for a migration, and until it commits,
      // so that no other connection can write in between.
      if (db.userVersion < migrations.length) db.execute('BEGIN IMMEDIATE');
      final version = db.userVersion;
      if (version > migrations.length) {
        throw StateError('Diary was written by a newer version of the app');
      }
      // shortcut: checks the whole file on every open; check only before
      // migrating if a large diary makes startup slow.
      checkIntegrity(db);
      final schema = schemaOf(db);
      if (mustExist && !schema.containsKey('table entry')) {
        throw StateError('Diary table is missing');
      }
      // Version 0 is either empty or already shaped like version 1.
      final expected = migrations[version == 0 ? 0 : version - 1].schema;
      if (schema.isEmpty && version == 0) {
        if (File('$path.v0.bak').existsSync()) {
          throw StateError('Diary is empty but a backup exists');
        }
      } else if (!sameSchema(schema, expected)) {
        throw StateError('Unknown diary schema');
      }
      if (version < migrations.length) {
        if (schema.isNotEmpty) {
          tablesOf(db); // Refused before anything is copied.
          _backUp(path, key, version, db, backups);
        }
        migrate(db, migrations);
      } else if (!db.autocommit) {
        db.execute('ROLLBACK'); // Another connection migrated it first.
      }
    } catch (_) {
      // Closing also rolls back an unfinished migration.
      db.close();
      rethrow;
    }
    return Diary._(db);
  }

  static Database _connect(
    String path,
    String key, {
    OpenMode mode = OpenMode.readWriteCreate,
  }) {
    final db = sqlite3.open(path, mode: mode);
    try {
      // Fail closed: plain SQLite would silently ignore PRAGMA key.
      if (db.select('PRAGMA cipher').isEmpty) {
        throw StateError('SQLite has no encryption support');
      }
      db.execute("PRAGMA key = '$key'");
    } catch (_) {
      db.close();
      rethrow;
    }
    return db;
  }

  /// Whether [file] opens with the key, is undamaged and holds exactly what
  /// [source] does. Opened read-only, so that a candidate is never changed.
  static bool _isCopy(File file, String key, Database source) {
    Database? db;
    try {
      if (file.lengthSync() == 0) return false;
      db = _connect(file.path, key, mode: OpenMode.readOnly);
      checkIntegrity(db);
      return sameDatabase(source, db);
    } catch (_) {
      return false;
    } finally {
      db?.close();
    }
  }

  /// Whether the name is in use. SQLite would read a stray sidecar as part of
  /// a database given that name.
  static bool _isTaken(String path) => [
    '',
    '-wal',
    '-shm',
    '-journal',
  ].any((suffix) => File('$path$suffix').existsSync());

  /// Leaves a verified, still encrypted copy next to the diary, or throws.
  /// An earlier backup is reused if it is an exact copy, never replaced.
  static void _backUp(
    String path,
    String key,
    int version,
    Database source,
    BackupFiles files,
  ) {
    var backup = File('$path.v$version.bak');
    for (var n = 1; _isTaken(backup.path); n++) {
      if (_isCopy(backup, key, source)) return;
      backup = File('$path.v$version.bak.$n');
    }
    // A name of its own, so that nothing left by an earlier attempt applies.
    var partial = File('$path.backup-tmp');
    for (var n = 1; _isTaken(partial.path); n++) {
      partial = File('$path.backup-tmp.$n');
    }
    // VACUUM cannot run in a transaction, so a second connection reads for it.
    final reader = _connect(path, key, mode: OpenMode.readOnly);
    try {
      files.copy(reader, partial);
    } finally {
      reader.close();
    }
    if (!_isCopy(partial, key, source)) {
      throw StateError('Diary backup could not be verified');
    }
    files.rename(partial, backup.path);
    if (!_isCopy(backup, key, source)) {
      throw StateError('Diary backup could not be verified');
    }
  }

  /// Throws, storing nothing, if [grams] or a nutrient is not an amount, or a
  /// nutrient is not one of [nutrientKeys].
  ///
  /// Logs an entry at [loggedAt], by default now. Timestamps are stored in UTC
  /// as `2026-01-02T03:04:05.006Z`, with the local offset of that moment in
  /// minutes beside them. The meal and food source columns stay at their
  /// defaults, as the app does not know them.
  void add(
    DateTime day,
    String name,
    double? grams,
    Nutrients nutrients, {
    required EntryOrigin origin,
    DateTime? loggedAt,
  }) {
    if (grams != null && !(grams >= 0 && grams.isFinite)) {
      throw ArgumentError.value(grams, 'grams', 'is not an amount');
    }
    for (final MapEntry(:key, :value) in nutrients.entries) {
      if (!nutrientKeys.contains(key) || !_isAmount(key, value)) {
        throw ArgumentError.value(value, key, 'is not an amount');
      }
    }
    final now = loggedAt ?? DateTime.now();
    final stamp = _stamp(now);
    _db.execute(
      'INSERT INTO entry (day, name, grams, nutrients, origin, logged_at, '
      'utc_offset_min, created_at, updated_at) '
      'VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)',
      [
        _day(day),
        name,
        grams == 0 ? 0.0 : grams,
        jsonEncode(toNutrients(nutrients)),
        origin.name,
        stamp,
        now.toLocal().timeZoneOffset.inMinutes,
        stamp,
        stamp,
      ],
    );
  }

  /// Changes a readable entry that is not deleted. Pass only what the user
  /// changed: a null argument, and a nutrient left out of [nutrients], keeps
  /// the stored value; a null nutrient value makes that nutrient unknown.
  ///
  /// New [grams] rescale the other nutrients in proportion to the old portion,
  /// if that is above zero, and are refused if an [editableNutrients] amount
  /// would then exceed its limit.
  /// The entry as it was before its first edit is kept in `original`.
  ///
  /// Throws, leaving the row unchanged, if the entry cannot be edited, a value
  /// is invalid or the write fails.
  void update(
    int id, {
    String? name,
    double? grams,
    Map<String, double?> nutrients = const {},
    DateTime? editedAt,
  }) {
    if (name != null && name.trim().isEmpty) {
      throw ArgumentError.value(name, 'name', 'is empty');
    }
    if (grams != null && !(grams >= 0.1 && grams <= 5000)) {
      throw ArgumentError.value(grams, 'grams', 'is not 0.1 to 5000');
    }
    for (final MapEntry(:key, :value) in nutrients.entries) {
      final max = editableNutrients[key];
      if (max == null || value != null && !(value >= 0 && value <= max)) {
        throw ArgumentError.value(value, key, 'cannot be set');
      }
    }
    final found = _read('id = ?', [id]);
    if (found.isEmpty || found.single.problems.isNotEmpty) {
      throw StateError('Entry $id cannot be edited');
    }
    final old = found.single;
    if (name == null && grams == null && nutrients.isEmpty) return;

    Nutrients? changed;
    final rescale = grams != null && (old.grams ?? 0) > 0;
    if (rescale || nutrients.isNotEmpty) {
      changed = rescale
          ? scale(old.nutrients!, grams / old.grams! * 100)
          : {...old.nutrients!};
      for (final MapEntry(:key, :value) in nutrients.entries) {
        value == null ? changed.remove(key) : changed[key] = value;
      }
      if (!changed.values.every((v) => v.isFinite) ||
          rescale &&
              editableNutrients.entries.any(
                (e) => (changed![e.key] ?? 0) > e.value,
              )) {
        throw ArgumentError.value(grams, 'grams', 'gives impossible amounts');
      }
    }
    // One statement, so it is all or nothing. The right-hand sides see the row
    // as it was.
    _db.execute(
      'UPDATE entry SET original = coalesce(original, json_object('
      "'name', name, 'grams', grams, 'nutrients', json(nutrients))), "
      'name = coalesce(?, name), grams = coalesce(?, grams), '
      'nutrients = coalesce(?, nutrients), updated_at = ? '
      'WHERE id = ? AND deleted_at IS NULL',
      [
        name?.trim(),
        grams,
        changed == null ? null : jsonEncode(changed),
        _stamp(editedAt ?? DateTime.now()),
        id,
      ],
    );
  }

  static String _stamp(DateTime time) => DateTime.fromMillisecondsSinceEpoch(
    time.millisecondsSinceEpoch,
    isUtc: true,
  ).toIso8601String();

  /// The entries of [day] that are not deleted. A row that cannot be read is
  /// returned with its problems, never skipped or repaired.
  List<Entry> entries(DateTime day) => _read('day = ?', [_day(day)]);

  /// The entries whose `day` is not a date, so no day ever shows them. They
  /// belong to no total. Nothing is changed by reading them.
  List<UndatedEntry> undatedEntries() => [
    for (final row in _select('NOT ($_isDate)', const []))
      (
        entry: _entry(row),
        dayType: row[7] as String,
        day: row[8] as List<int>? ?? const [],
      ),
  ];

  List<Entry> _read(String where, List<Object> arguments) => [
    for (final row in _select(where, arguments)) _entry(row),
  ];

  // Text is read as bytes: stored text need not be valid UTF-8, and reading it
  // as text would fail for every row.
  List<List<Object?>> _select(String where, List<Object> arguments) => [
    for (final row in _db.select(
      'SELECT id, typeof(name), CAST(name AS BLOB), typeof(grams), '
      "CASE WHEN typeof(grams) IN ('integer', 'real') THEN grams END, "
      'typeof(nutrients), CAST(nutrients AS BLOB), '
      'typeof(day), CAST(day AS BLOB) FROM entry '
      'WHERE ($where) AND deleted_at IS NULL ORDER BY id',
      arguments,
    ))
      row.values,
  ];

  static Entry _entry(List<Object?> row) {
    final [
      id,
      nameType,
      name,
      gramsType,
      grams,
      nutrientsType,
      nutrients,
      ...,
    ] = row;
    String? text(Object? type, Object? bytes) {
      if (type != 'text') return null;
      try {
        return utf8.decode(bytes as List<int>? ?? const []);
      } on FormatException {
        return null;
      }
    }

    final portion = grams is num && grams.isFinite && grams >= 0
        ? grams.toDouble()
        : null;
    final readName = text(nameType, name);
    final readNutrients = _stored(text(nutrientsType, nutrients));
    return (
      id: id as int,
      name: readName,
      grams: portion,
      nutrients: readNutrients,
      problems: [
        if (readName == null) 'name',
        if (portion == null && gramsType != 'null') 'portion',
        if (readNutrients == null) 'nutrients',
      ],
    );
  }

  /// Stored nutrients, or null unless every one is a known kind of amount.
  static Nutrients? _stored(String? json) {
    if (json == null) return null;
    final Object? decoded;
    try {
      decoded = jsonDecode(json);
    } on FormatException {
      return null;
    }
    if (decoded is! Map<String, dynamic>) return null;
    final valid = decoded.entries.every((e) => _isAmount(e.key, e.value));
    return valid ? toNutrients(decoded) : null;
  }

  void delete(int id) => _db.execute('DELETE FROM entry WHERE id = ?', [id]);

  void close() => _db.close();

  static String _day(DateTime d) => d.toIso8601String().substring(0, 10);
}

final _unit = RegExp(r'^\w+_(kcal|g|mg|ug)$');

bool _isAmount(Object? key, Object? value) =>
    key is String &&
    _unit.hasMatch(key) &&
    value is num &&
    value.isFinite &&
    value >= 0;

/// The amounts in [json]. Anything that is not one is left out, so it is
/// unknown, never zero.
Nutrients toNutrients(Object? json) => {
  if (json is Map)
    for (final MapEntry(:key, :value) in json.entries)
      if (_isAmount(key, value))
        key as String: value == 0 ? 0.0 : (value as num).toDouble(),
};
