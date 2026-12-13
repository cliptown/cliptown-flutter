/// One-time import of the legacy *encrypted* history into the plain v2 store.
///
/// Background (item 10, "Encrypted history is locked. Capture remains off."):
/// v1 kept history in a SQLCipher database whose key lived in the macOS login
/// Keychain. Ad-hoc signed builds get a new code signature on every rebuild, so
/// macOS asked for the login password on launch; dismissing that prompt left
/// the vault locked and capture off. v2 stores history unencrypted locally, so
/// the Keychain is consulted **only here**, only while a legacy file remains,
/// and at most [maxImportAttempts] launches.
///
/// Guarantees:
/// * Never blocks startup: the app opens the v2 store and captures at once.
/// * Never deletes legacy files. After a complete import the file is renamed
///   with an `.imported` suffix; `cliptown-storage-doctor legacy` reports and
///   removes it on request.
/// * Streams rows newest first and stops at the storage budget, so a 10 GB
///   legacy vault never has to fit in memory.
library;

import 'dart:convert';
import 'dart:io';

import 'package:sqlite3/sqlite3.dart';

import '../clip_item.dart';
import '../encrypted_clip_repository.dart';
import 'eviction_planner.dart';
import 'local_clip_database.dart';

const int maxImportAttempts = 3;
const String legacySqliteKeyName = 'cliptown.clip-history.sqlite.v1.key';
const String legacySqliteFileName = 'clip-history.v1.db';
const String legacyJsonFileName = 'clip-history.v1.json';
const String importedSuffix = '.imported';

enum LegacyImportStatus {
  /// No legacy file exists.
  none,

  /// Every legacy item was imported (or skipped as duplicate/over budget).
  imported,

  /// The Keychain key could not be read (prompt denied, item missing).
  keyUnavailable,

  /// Gave up after [maxImportAttempts] launches; retry from Settings or CLI.
  gaveUp,

  /// The legacy file could not be decrypted or parsed.
  failed,
}

final class LegacyImportResult {
  const LegacyImportResult(
    this.status, {
    this.imported = 0,
    this.skipped = 0,
    this.legacyPath,
    this.legacyBytes = 0,
  });

  final LegacyImportStatus status;
  final int imported;
  final int skipped;
  final String? legacyPath;
  final int legacyBytes;

  /// Fixed, content-free text for the status line.
  String? get userMessage => switch (status) {
    LegacyImportStatus.none => null,
    LegacyImportStatus.imported =>
      imported == 0
          ? null
          : 'Imported $imported items from your old encrypted history',
    LegacyImportStatus.keyUnavailable =>
      'Old encrypted history was not unlocked, so it is kept unchanged. New '
          'clips are saved normally. To import it, use Retry import in Settings.',
    LegacyImportStatus.gaveUp =>
      'Old encrypted history was kept unchanged. Retry the import in Settings.',
    LegacyImportStatus.failed =>
      'Old encrypted history could not be read; it is kept unchanged.',
  };
}

typedef LegacyRowSource = Iterable<ClipItem> Function();

final class LegacyVaultImporter {
  LegacyVaultImporter({
    required this.directory,
    required this.target,
    required this.secretStore,
    required this.budget,
  });

  final String directory;
  final LocalClipDatabase target;
  final VaultSecretStore secretStore;
  final StorageBudget budget;

  String get _sqlitePath =>
      '$directory${Platform.pathSeparator}$legacySqliteFileName';
  String get _jsonPath =>
      '$directory${Platform.pathSeparator}$legacyJsonFileName';

  bool get hasLegacyData =>
      File(_sqlitePath).existsSync() || File(_jsonPath).existsSync();

  Future<LegacyImportResult> run({bool force = false}) async {
    if (!hasLegacyData) {
      return const LegacyImportResult(LegacyImportStatus.none);
    }
    final legacyFile = File(_sqlitePath).existsSync()
        ? File(_sqlitePath)
        : File(_jsonPath);
    final legacyBytes = legacyFile.lengthSync();
    final attempts =
        int.tryParse(target.meta('legacy_import_attempts') ?? '') ?? 0;
    // A cancelled Keychain prompt is a choice: do not ask again on every
    // launch (item 10). Only "Retry import" in Settings (force) asks again.
    final declined = target.meta('legacy_import_status') == 'key_unavailable';
    if (!force && (declined || attempts >= maxImportAttempts)) {
      return LegacyImportResult(
        LegacyImportStatus.gaveUp,
        legacyPath: legacyFile.path,
        legacyBytes: legacyBytes,
      );
    }
    target.setMeta('legacy_import_attempts', '${attempts + 1}');

    var imported = 0;
    var skipped = 0;
    for (final path in <String>[_sqlitePath, _jsonPath]) {
      if (!File(path).existsSync()) continue;
      try {
        final source = path == _sqlitePath
            ? await _sqliteRows(path)
            : await _jsonRows(path);
        if (source == null) {
          target.setMeta('legacy_import_status', 'key_unavailable');
          return LegacyImportResult(
            LegacyImportStatus.keyUnavailable,
            legacyPath: path,
            legacyBytes: legacyBytes,
          );
        }
        final counts = await _importNewestFirst(source);
        imported += counts.$1;
        skipped += counts.$2;
        // Keep the file; mark it so it is not imported again.
        File(path).renameSync('$path$importedSuffix');
        for (final suffix in const <String>['-wal', '-shm']) {
          final sidecar = File('$path$suffix');
          if (sidecar.existsSync()) {
            sidecar.renameSync('$path$importedSuffix$suffix');
          }
        }
      } on Object {
        return LegacyImportResult(
          LegacyImportStatus.failed,
          legacyPath: path,
          legacyBytes: legacyBytes,
        );
      }
    }
    target.setMeta('legacy_import_status', 'imported');
    return LegacyImportResult(
      LegacyImportStatus.imported,
      imported: imported,
      skipped: skipped,
      legacyBytes: legacyBytes,
    );
  }

  Future<(int, int)> _importNewestFirst(Iterable<ClipItem> rows) async {
    final existingDigests = target.database
        .select('SELECT content_sha256 FROM clips')
        .map((row) => row['content_sha256'] as String)
        .toSet();
    final stats = target.stats();
    var count = stats.items - stats.pinnedItems;
    var bytes = stats.payloadBytes;
    var imported = 0;
    var skipped = 0;
    final batch = <ClipItem>[];
    Future<void> flush() async {
      if (batch.isEmpty) return;
      await target.applyChanges(
        upserts: List<ClipItem>.of(batch),
        deletedIds: const <String>{},
        current: const <ClipItem>[],
      );
      batch.clear();
    }

    for (final clip in rows) {
      final digest = clipContentSha256(clip);
      final overBudget =
          !clip.pinned &&
          (count >= budget.maxItems ||
              bytes + clip.byteLength > budget.softMaxBytes);
      if (overBudget || !existingDigests.add(digest)) {
        skipped += 1;
        continue;
      }
      batch.add(clip);
      if (!clip.pinned) count += 1;
      bytes += clip.byteLength;
      imported += 1;
      if (batch.length >= 100) await flush();
    }
    await flush();
    return (imported, skipped);
  }

  /// Streams v1 SQLCipher rows newest first, or null when the key is missing.
  Future<Iterable<ClipItem>?> _sqliteRows(String path) async {
    final encoded = await secretStore.read(legacySqliteKeyName);
    if (encoded == null) return null;
    final key = base64Decode(encoded);
    if (key.length != 32) throw const FormatException('legacy key is invalid');
    final keyHex = key
        .map((byte) => byte.toRadixString(16).padLeft(2, '0'))
        .join();
    return _pagedRows(path, keyHex);
  }

  Iterable<ClipItem> _pagedRows(String path, String keyHex) sync* {
    final db = sqlite3.open(path, mode: OpenMode.readOnly);
    try {
      db.execute("PRAGMA cipher = 'sqlcipher'");
      db.execute("PRAGMA key = \"x'$keyHex'\"");
      db.select('SELECT count(*) FROM clips');
      (String, String)? cursor;
      while (true) {
        final rows = cursor == null
            ? db.select(
                'SELECT clip_id, clip_json, sort_timestamp FROM clips '
                'ORDER BY sort_timestamp DESC, clip_id LIMIT 200',
              )
            : db.select(
                'SELECT clip_id, clip_json, sort_timestamp FROM clips '
                'WHERE sort_timestamp < ? OR (sort_timestamp = ? AND clip_id > ?) '
                'ORDER BY sort_timestamp DESC, clip_id LIMIT 200',
                <Object?>[cursor.$1, cursor.$1, cursor.$2],
              );
        if (rows.isEmpty) return;
        for (final row in rows) {
          try {
            final decoded = jsonDecode(row['clip_json'] as String);
            yield ClipItem.fromJson(
              (decoded as Map<Object?, Object?>).cast<String, Object?>(),
            );
          } on FormatException {
            // Skip a single corrupt row rather than the whole import.
          }
        }
        cursor = (
          rows.last['sort_timestamp'] as String,
          rows.last['clip_id'] as String,
        );
      }
    } finally {
      db.close();
    }
  }

  Future<Iterable<ClipItem>?> _jsonRows(String path) async {
    final repository = EncryptedClipRepository(
      secretStore: secretStore,
      fileStore: FileVaultFileStore(path),
    );
    try {
      final clips = await repository.load();
      return clips.toList()
        ..sort((a, b) => b.sortTimestamp.compareTo(a.sortTimestamp));
    } on Object catch (error) {
      if ('$error'.contains('key is unavailable')) return null;
      rethrow;
    }
  }
}
