import 'package:sqlite3/sqlite3.dart';

/// All a migration step can do: run one statement that changes the schema or
/// rows. A library of its own, so that no step can reach the connection.
///
/// This stops mistakes in migration code, not hostile code.
final class MigrationDb {
  MigrationDb(Database db) : _db = db;

  Database? _db;
  var _failed = false;

  /// Whether any statement failed, even one whose error the step caught.
  bool get failed => _failed;

  static final _comments = RegExp(r'^(\s|--[^\n]*\n|/\*.*?\*/)*', dotAll: true);
  static final _allowed = RegExp(
    r'^(CREATE|ALTER|DROP|INSERT|UPDATE|DELETE)\b',
    caseSensitive: false,
  );
  // Refused anywhere: some pragmas act as soon as SQLite reads them, even in a
  // second statement that is never run.
  static final _pragma = RegExp(r'\bpragma\b', caseSensitive: false);

  // The library's encryption functions. SQL has no way to call a function
  // without writing its name, so this refuses every call, quoted or not.
  static final _cipher = RegExp('sqlite3mc', caseSensitive: false);

  void execute(String sql) {
    try {
      _execute(sql);
    } catch (_) {
      _failed = true;
      rethrow;
    }
  }

  void _execute(String sql) {
    final db = _db;
    if (db == null) throw StateError('Migration step has already finished');
    // After a statement rolled back, the next one would commit on its own.
    if (db.autocommit) throw StateError('Migration ended the transaction');
    // NUL first: the package never returns from some SQL that contains one.
    if (sql.contains('\u0000') ||
        !_allowed.hasMatch(sql.replaceFirst(_comments, '')) ||
        _pragma.hasMatch(sql) ||
        _cipher.hasMatch(sql)) {
      throw StateError('Migration statement is not allowed');
    }
    // checkNoTail refuses a second statement.
    final statement = db.prepare(sql, checkNoTail: true);
    try {
      statement.execute();
    } finally {
      statement.close();
    }
  }

  /// Called by the runner, so that a step cannot write after it returns.
  void finish() => _db = null;
}
