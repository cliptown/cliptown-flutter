import 'dart:io';

import 'package:sqlite3/sqlite3.dart';

/// Cross-language candidate protocol: a separate, persistent, empty SQLite
/// database in the canonical history directory. Hold BEGIN EXCLUSIVE in
/// rollback-journal mode for the complete lifetime of the history connection.
/// Never unlink, rename, vacuum, or replace this file. Local filesystems only.
const storageLifetimeLockName = '.cliptown-storage-lock-v1.sqlite3';

final class StorageLifetimeLock {
  StorageLifetimeLock._(this._connection);

  final Database _connection;

  static StorageLifetimeLock acquire(String directory) {
    final canonical = Directory(directory).resolveSymbolicLinksSync();
    final path = '$canonical${Platform.pathSeparator}$storageLifetimeLockName';
    final kind = FileSystemEntity.typeSync(path, followLinks: false);
    if (kind != FileSystemEntityType.notFound &&
        kind != FileSystemEntityType.file) {
      throw StateError('invalid storage lifetime lock file');
    }
    final connection = sqlite3.open(path);
    try {
      connection.execute('PRAGMA busy_timeout = 0');
      final mode = connection.select('PRAGMA journal_mode').single.columnAt(0);
      if (mode != 'delete') {
        throw StateError('storage lifetime lock requires delete journal mode');
      }
      connection.execute('BEGIN EXCLUSIVE');
      return StorageLifetimeLock._(connection);
    } on Object {
      connection.close();
      rethrow;
    }
  }

  /// SQLite closes and rolls back the empty transaction, releasing OS locks.
  void close() => _connection.close();
}
