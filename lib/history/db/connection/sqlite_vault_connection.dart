import 'dart:async';
import 'dart:io';

import 'package:sqlite3/sqlite3.dart';

import '../../clip_repository.dart';
import 'storage_lifetime_lock.dart';

/// Effect boundary owning one encrypted vault connection and its admission
/// guard. The repository supplies key preparation and database configuration.
/// All callers must use [serialize] for open, operations, close and clear.
final class SqliteVaultConnection {
  SqliteVaultConnection({required this.path, required this.useLifetimeLock});

  final String path;
  final bool useLifetimeLock;
  Database? _database;
  bool _failedOpenHandle = false;
  StorageLifetimeLock? _lifetimeLock;
  Future<void> _accessTail = Future<void>.value();

  Future<T> serialize<T>(FutureOr<T> Function() action) {
    final result = _accessTail.then<T>((_) => action());
    _accessTail = result.then<void>(
      (_) {},
      onError: (Object _, StackTrace _) {},
    );
    return result;
  }

  Future<Database> open<T>({
    required Future<T> Function() prepare,
    required void Function(Database, T) initialize,
  }) async {
    if (_failedOpenHandle) {
      throw const ClipRepositoryException(
        'failed SQLite handle must be closed before reopening',
      );
    }
    if (_database case final database?) return database;
    try {
      _acquireLifetimeLock();
      final prepared = await prepare();
      await File(path).parent.create(recursive: true);
      final database = sqlite3.open(path);
      // Adopt the handle before initialization. If cleanup fails, retain
      // both the unready handle and the lock for an explicit close.
      _database = database;
      _failedOpenHandle = true;
      initialize(database, prepared);
      _failedOpenHandle = false;
      return database;
    } on Object {
      _closeDatabase();
      _releaseLifetimeLock();
      rethrow;
    }
  }

  void close() {
    _closeDatabase();
    _releaseLifetimeLock();
  }

  Future<void> deleteVault(Future<void> Function() deleteKey) async {
    _acquireLifetimeLock();
    _closeDatabase();
    // Explicit clear retains the guard across deletion of files and key.
    // Never delete the sentinel itself.
    try {
      for (final suffix in <String>['', '-wal', '-shm']) {
        final file = File('$path$suffix');
        if (await file.exists()) await file.delete();
      }
      await deleteKey();
    } finally {
      _releaseLifetimeLock();
    }
  }

  void _closeDatabase() {
    _database?.close();
    _database = null;
    _failedOpenHandle = false;
  }

  void _releaseLifetimeLock() {
    _lifetimeLock?.close();
    _lifetimeLock = null;
  }

  void _acquireLifetimeLock() {
    if (!useLifetimeLock || _lifetimeLock != null) return;
    final directory = File(path).parent;
    directory.createSync(recursive: true);
    _lifetimeLock = StorageLifetimeLock.acquire(directory.path);
  }
}
