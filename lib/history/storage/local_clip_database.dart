/// Plain (unencrypted) local SQLite clip store, schema v2.
///
/// Local history is intentionally not encrypted at rest: the OS account and
/// disk encryption protect it, and dropping the Keychain-held vault key removes
/// the "Encrypted history is locked" failure and the repeated macOS password
/// prompts. Data leaving the machine is encrypted in transit (TLS) and
/// end-to-end before upload (see `lib/cloud/`).
///
/// Design goals:
/// * **Incremental writes.** [applyChanges] touches only changed rows.
/// * **Bounded memory.** [loadWindow] loads the newest items up to an item and
///   byte budget; binary payloads live in `clip_blobs`, not in the row.
/// * **Indexed search.** FTS5 (`clips_fts`) plus B-tree indexes for ordering,
///   de-duplication and retention.
/// * **Flexible vectors.** `clip_vectors` stores L2-normalised float32 vectors
///   of 1..[maxVectorDimensions] dimensions per embedding *space*
///   (provider/model/dimensions); see `lib/history/embeddings/`.
/// * **Safe retention.** Items are retired one at a time per
///   [planRetention]; early retirement requires D1 *and* Neon receipts for the
///   item's current content digest.
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:sqlite3/sqlite3.dart';

import '../clip_item.dart';
import '../clip_repository.dart';
import 'eviction_planner.dart';
import 'storage_lifetime_lock.dart';

const int localClipSchemaVersion = 2;
const int maxVectorDimensions = 2048;

/// Payload cap for one full-text search result set.
const int maxSearchBytes = 32 << 20;
const String localClipDatabaseFileName = 'clip-history.v2.db';

/// Repository that can persist a change set instead of the whole history.
abstract interface class IncrementalClipRepository {
  /// Persists [upserts] and deletes [deletedIds] atomically. [current] is the
  /// in-memory window after the change (used by derived indexes).
  Future<void> applyChanges({
    required List<ClipItem> upserts,
    required Set<String> deletedIds,
    required List<ClipItem> current,
  });

  /// Loads the newest items, newest first, bounded by [maxItems] and
  /// [maxBytes] of payload. Pinned items are always included first.
  Future<List<ClipItem>> loadWindow({
    required int maxItems,
    required int maxBytes,
  });

  /// Retires items one at a time until [budget] holds. Returns retired ids.
  Future<List<Retirement>> enforceBudget(StorageBudget budget);
}

/// Full-text search over the whole local history, not just the loaded window.
abstract interface class FullTextClipSearch {
  Future<List<ClipItem>> fullTextSearch(String query, {int limit = 50});
}

enum CloudTarget { d1, neon }

final class LocalStorageStats {
  const LocalStorageStats({
    required this.items,
    required this.pinnedItems,
    required this.payloadBytes,
    required this.fileBytes,
    required this.backedUpToBoth,
    required this.backedUpToD1,
    required this.backedUpToNeon,
  });

  final int items;
  final int pinnedItems;
  final int payloadBytes;
  final int fileBytes;
  final int backedUpToBoth;
  final int backedUpToD1;
  final int backedUpToNeon;
}

/// Content digest bound by cloud receipts. Covers everything that defines the
/// clip's content (not title/pin/tags, which are metadata).
String clipContentSha256(ClipItem clip) {
  final digest = sha256.convert(
    utf8.encode(
      jsonEncode(<Object?>[
        clip.kind.name,
        clip.text,
        clip.html,
        clip.mimeType,
        clip.dataBase64,
        clip.fileUris,
      ]),
    ),
  );
  return digest.toString();
}

/// Per-row staging result, never a certificate for original cleanup.
enum LegacyStageOutcome { copied, alreadyPresent, conflict, overBudget, unrepresentable }

base class LocalClipDatabase
    implements
        ClipRepository,
        IncrementalClipRepository,
        FullTextClipSearch,
        ClosableClipRepository {
  LocalClipDatabase(this.path);

  /// In-memory database, for tests.
  LocalClipDatabase.memory() : path = ':memory:';

  final String path;
  Database? _database;
  StorageLifetimeLock? _lifetimeLock;
  bool _closed = false;

  Database get database => _open();

  Database _open() {
    if (_closed) throw StateError('local history connection is closed');
    if (_database case final database?) return database;
    StorageLifetimeLock? lock;
    Database? opened;
    try {
      if (path != ':memory:') {
        final directory = File(path).parent;
        directory.createSync(recursive: true);
        lock = StorageLifetimeLock.acquire(directory.path);
      }
      final database = path == ':memory:'
          ? sqlite3.openInMemory()
          : sqlite3.open(path);
      opened = database;
      final version =
          database.select('PRAGMA user_version').single.columnAt(0) as int;
      if (version > localClipSchemaVersion) {
        throw ClipRepositoryException(
          'local history schema $version is newer than this app supports',
        );
      }
      if (version == 0) {
        // Must precede table creation to take effect.
        database.execute('PRAGMA auto_vacuum = INCREMENTAL');
      }
      database.execute('PRAGMA journal_mode = WAL');
      database.execute('PRAGMA synchronous = NORMAL');
      database.execute('PRAGMA foreign_keys = ON');
      database.execute('PRAGMA trusted_schema = OFF');
      database.execute('PRAGMA busy_timeout = 5000');
      // Cap SQLite's page cache (~32 MiB) so the window, not the cache,
      // dominates memory.
      database.execute('PRAGMA cache_size = -32768');
      database.execute('PRAGMA journal_size_limit = 67108864');
      _createSchema(database);
      database.execute('PRAGMA user_version = $localClipSchemaVersion');
      _database = database;
      _lifetimeLock = lock;
      return database;
    } on Object {
      opened?.close();
      lock?.close();
      rethrow;
    }
  }

  static void _createSchema(Database db) {
    db.execute('''
      CREATE TABLE IF NOT EXISTS meta (
        key TEXT PRIMARY KEY,
        value TEXT NOT NULL
      ) STRICT;

      CREATE TABLE IF NOT EXISTS clips (
        rowid INTEGER PRIMARY KEY,
        clip_id TEXT NOT NULL UNIQUE,
        kind TEXT NOT NULL,
        title TEXT NOT NULL,
        body TEXT,
        html TEXT,
        mime_type TEXT,
        file_uris TEXT NOT NULL DEFAULT '[]',
        source_application TEXT,
        created_at INTEGER NOT NULL,
        last_used_at INTEGER NOT NULL,
        sort_at INTEGER NOT NULL,
        pinned INTEGER NOT NULL DEFAULT 0 CHECK (pinned IN (0, 1)),
        collection TEXT,
        tags TEXT NOT NULL DEFAULT '[]',
        byte_size INTEGER NOT NULL CHECK (byte_size >= 0),
        content_sha256 TEXT NOT NULL,
        d1_sha256 TEXT,
        d1_synced_at INTEGER,
        neon_sha256 TEXT,
        neon_synced_at INTEGER
      ) STRICT;

      CREATE INDEX IF NOT EXISTS clips_by_recency
        ON clips (pinned DESC, sort_at DESC, clip_id);
      CREATE INDEX IF NOT EXISTS clips_by_created
        ON clips (created_at DESC, clip_id);
      CREATE INDEX IF NOT EXISTS clips_by_content
        ON clips (content_sha256);
      CREATE INDEX IF NOT EXISTS clips_by_kind
        ON clips (kind, sort_at DESC);
      CREATE INDEX IF NOT EXISTS clips_by_collection
        ON clips (collection) WHERE collection IS NOT NULL;
      CREATE INDEX IF NOT EXISTS clips_unsynced
        ON clips (sort_at DESC)
        WHERE d1_sha256 IS NOT content_sha256
           OR neon_sha256 IS NOT content_sha256;

      CREATE TABLE IF NOT EXISTS clip_blobs (
        clip_id TEXT PRIMARY KEY
          REFERENCES clips (clip_id) ON DELETE CASCADE,
        data BLOB NOT NULL
      ) STRICT, WITHOUT ROWID;

      CREATE TABLE IF NOT EXISTS clip_vectors (
        clip_id TEXT NOT NULL
          REFERENCES clips (clip_id) ON DELETE CASCADE,
        space TEXT NOT NULL,
        dims INTEGER NOT NULL CHECK (dims BETWEEN 1 AND $maxVectorDimensions),
        vector BLOB NOT NULL CHECK (length(vector) = dims * 4),
        source_sha256 TEXT NOT NULL,
        created_at INTEGER NOT NULL,
        PRIMARY KEY (clip_id, space)
      ) STRICT, WITHOUT ROWID;
      CREATE INDEX IF NOT EXISTS clip_vectors_by_space
        ON clip_vectors (space);

      CREATE VIRTUAL TABLE IF NOT EXISTS clips_fts USING fts5 (
        title, body, extra,
        content = '',
        contentless_delete = 1,
        tokenize = 'unicode61 remove_diacritics 2'
      );
    ''');
  }

  // ---------------------------------------------------------------- reads

  @override
  Future<List<ClipItem>> load() async =>
      loadWindow(maxItems: 1000000, maxBytes: 1 << 62);

  @override
  Future<List<ClipItem>> loadWindow({
    required int maxItems,
    required int maxBytes,
  }) async {
    return _collectWithin(
      '''
      SELECT c.*, b.data AS blob
      FROM clips c LEFT JOIN clip_blobs b USING (clip_id)
      ORDER BY c.pinned DESC, c.sort_at DESC, c.clip_id
      LIMIT ?
      ''',
      <Object?>[maxItems],
      maxBytes,
    );
  }

  /// Reads rows one at a time and stops at [maxBytes] of payload, so a large
  /// history is never materialised in memory just to be trimmed (a plain
  /// `select` loads every row, blobs included, before returning).
  List<ClipItem> _collectWithin(
    String sql,
    List<Object?> parameters,
    int maxBytes,
  ) {
    final statement = _open().prepare(sql);
    try {
      final cursor = statement.selectCursor(parameters);
      final result = <ClipItem>[];
      var bytes = 0;
      while (cursor.moveNext()) {
        final row = cursor.current;
        final size = row['byte_size'] as int;
        final pinned = row['pinned'] == 1;
        if (!pinned && result.isNotEmpty && bytes + size > maxBytes) break;
        bytes += size;
        result.add(_clipFromRow(row));
      }
      return result;
    } finally {
      statement.close();
    }
  }

  Future<ClipItem?> findById(String id) async {
    final rows = _open().select(
      '''
      SELECT c.*, b.data AS blob
      FROM clips c LEFT JOIN clip_blobs b USING (clip_id)
      WHERE c.clip_id = ?
      ''',
      <Object?>[id],
    );
    return rows.isEmpty ? null : _clipFromRow(rows.single);
  }

  @override
  Future<List<ClipItem>> fullTextSearch(String query, {int limit = 50}) async {
    final match = ftsMatchExpression(query);
    if (match == null) return const <ClipItem>[];
    // Search results are capped at 32 MiB of payload: a query matching many
    // large images must not spike memory.
    return _collectWithin(
      '''
      SELECT c.*, b.data AS blob
      FROM clips_fts f
      JOIN clips c ON c.rowid = f.rowid
      LEFT JOIN clip_blobs b USING (clip_id)
      WHERE clips_fts MATCH ?
      ORDER BY bm25(clips_fts, 4.0, 1.0, 0.5), c.sort_at DESC
      LIMIT ?
      ''',
      <Object?>[match, limit.clamp(1, 500)],
      maxSearchBytes,
    );
  }

  /// Turns free text into a safe FTS5 prefix query (`"foo"* "bar"*`), or null.
  static String? ftsMatchExpression(String query) {
    final terms = RegExp(
      r'[\p{L}\p{N}_]+',
      unicode: true,
    ).allMatches(query).map((match) => match.group(0)!).take(16).toList();
    if (terms.isEmpty) return null;
    return terms.map((term) => '"$term"*').join(' ');
  }

  LocalStorageStats stats() {
    final db = _open();
    final row = db.select('''
      SELECT count(*) AS items,
             coalesce(sum(pinned), 0) AS pinned,
             coalesce(sum(byte_size), 0) AS bytes,
             coalesce(sum(d1_sha256 = content_sha256
                          AND neon_sha256 = content_sha256), 0) AS both_clouds,
             coalesce(sum(d1_sha256 = content_sha256), 0) AS d1,
             coalesce(sum(neon_sha256 = content_sha256), 0) AS neon
      FROM clips
    ''').single;
    return LocalStorageStats(
      items: row['items'] as int,
      pinnedItems: row['pinned'] as int,
      payloadBytes: row['bytes'] as int,
      fileBytes: _fileBytes(),
      backedUpToBoth: row['both_clouds'] as int,
      backedUpToD1: row['d1'] as int,
      backedUpToNeon: row['neon'] as int,
    );
  }

  int _fileBytes() {
    if (path == ':memory:') return 0;
    var total = 0;
    for (final suffix in const <String>['', '-wal', '-shm']) {
      final file = File('$path$suffix');
      if (file.existsSync()) total += file.lengthSync();
    }
    return total;
  }

  // --------------------------------------------------------------- writes

  @override
  Future<void> save(List<ClipItem> clips) async {
    // Full replacement, kept for the ClipRepository contract (tests, restore).
    final db = _open();
    final existing = db
        .select('SELECT clip_id FROM clips')
        .map((row) => row['clip_id'] as String)
        .toSet();
    final keep = clips.map((clip) => clip.id).toSet();
    await applyChanges(
      upserts: clips,
      deletedIds: existing.difference(keep),
      current: clips,
    );
  }

  @override
  Future<void> applyChanges({
    required List<ClipItem> upserts,
    required Set<String> deletedIds,
    required List<ClipItem> current,
  }) async {
    if (upserts.isEmpty && deletedIds.isEmpty) return;
    for (final clip in upserts) {
      clip.validate();
    }
    final db = _open();
    _transaction(db, () {
      for (final id in deletedIds) {
        _deleteRow(db, id);
      }
      for (final clip in upserts) {
        _upsertRow(db, clip);
      }
    });
  }

  /// Stage a legacy row without overwriting any existing ID, even when
  /// payload digests coincide. Check budget and identity in the write
  /// transaction. Compare every serializable field after reading back.
  LegacyStageOutcome stageLegacyClip(ClipItem clip, StorageBudget budget) {
    clip.validate();
    budget.validate();
    // v2 has millisecond timestamps. Refuse lossy staging of a row rather
    // than claiming exact equality after truncation.
    if (clip.createdAt.microsecondsSinceEpoch % 1000 != 0 ||
        clip.lastUsedAt.microsecondsSinceEpoch % 1000 != 0 ||
        (clip.dataBase64 != null &&
            base64Encode(base64Decode(clip.dataBase64!)) != clip.dataBase64)) {
      return LegacyStageOutcome.unrepresentable;
    }
    final db = _open();
    late LegacyStageOutcome outcome;
    final canonical = jsonEncode(clip.toJson());
    List<Row> readBack() => db.select(
      'SELECT c.*, b.data AS blob FROM clips c '
      'LEFT JOIN clip_blobs b USING (clip_id) WHERE c.clip_id = ?',
      <Object?>[clip.id],
    );
    _transaction(db, () {
      final existing = readBack();
      if (existing.isNotEmpty) {
        outcome = jsonEncode(_clipFromRow(existing.single).toJson()) == canonical
            ? LegacyStageOutcome.alreadyPresent
            : LegacyStageOutcome.conflict;
        return;
      }
      final usage = db.select(
        'SELECT coalesce(sum(1-pinned),0) AS unpinned, '
        'coalesce(sum(byte_size),0) AS bytes FROM clips',
      ).single;
      if (!clip.pinned &&
          ((usage['unpinned'] as int) >= budget.maxItems ||
              (usage['bytes'] as int) + clip.byteLength > budget.softMaxBytes)) {
        outcome = LegacyStageOutcome.overBudget;
        return;
      }
      _upsertRow(db, clip);
      final stored = readBack();
      if (stored.length != 1 ||
          jsonEncode(_clipFromRow(stored.single).toJson()) != canonical) {
        throw StateError('legacy row readback mismatch');
      }
      outcome = LegacyStageOutcome.copied;
    });
    return outcome;
  }

  void _upsertRow(Database db, ClipItem clip) {
    final digest = clipContentSha256(clip);
    final existing = db.select(
      'SELECT rowid, content_sha256 FROM clips WHERE clip_id = ?',
      <Object?>[clip.id],
    );
    final values = <Object?>[
      clip.kind.name,
      clip.title,
      clip.text,
      clip.html,
      clip.mimeType,
      jsonEncode(clip.fileUris),
      clip.sourceApplication,
      clip.createdAt.toUtc().millisecondsSinceEpoch,
      clip.lastUsedAt.toUtc().millisecondsSinceEpoch,
      clip.sortTimestamp.toUtc().millisecondsSinceEpoch,
      clip.pinned ? 1 : 0,
      clip.collection,
      jsonEncode(clip.tags.toList()..sort()),
      clip.byteLength,
      digest,
    ];
    int rowid;
    if (existing.isEmpty) {
      db.execute(
        '''
        INSERT INTO clips (
          kind, title, body, html, mime_type, file_uris, source_application,
          created_at, last_used_at, sort_at, pinned, collection, tags,
          byte_size, content_sha256, clip_id
        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
        ''',
        <Object?>[...values, clip.id],
      );
      rowid = db.lastInsertRowId;
    } else {
      rowid = existing.single['rowid'] as int;
      final contentChanged = existing.single['content_sha256'] != digest;
      db.execute(
        '''
        UPDATE clips SET
          kind = ?, title = ?, body = ?, html = ?, mime_type = ?,
          file_uris = ?, source_application = ?, created_at = ?,
          last_used_at = ?, sort_at = ?, pinned = ?, collection = ?, tags = ?,
          byte_size = ?, content_sha256 = ?
        WHERE clip_id = ?
        ''',
        <Object?>[...values, clip.id],
      );
      if (contentChanged) {
        // Stale vectors and blobs must not survive a content edit.
        db.execute('DELETE FROM clip_vectors WHERE clip_id = ?', <Object?>[
          clip.id,
        ]);
      }
      db.execute('DELETE FROM clips_fts WHERE rowid = ?', <Object?>[rowid]);
    }
    if (clip.dataBase64 case final data?) {
      db.execute(
        'INSERT OR REPLACE INTO clip_blobs (clip_id, data) VALUES (?, ?)',
        <Object?>[clip.id, base64Decode(data)],
      );
    } else {
      db.execute('DELETE FROM clip_blobs WHERE clip_id = ?', <Object?>[
        clip.id,
      ]);
    }
    db.execute(
      'INSERT INTO clips_fts (rowid, title, body, extra) VALUES (?, ?, ?, ?)',
      <Object?>[
        rowid,
        clip.title,
        clip.text ?? '',
        <String>[
          clip.kind.label,
          clip.sourceApplication ?? '',
          clip.collection ?? '',
          ...clip.tags,
          ...clip.fileUris,
        ].join(' '),
      ],
    );
  }

  void _deleteRow(Database db, String id) {
    final rows = db.select(
      'SELECT rowid FROM clips WHERE clip_id = ?',
      <Object?>[id],
    );
    if (rows.isEmpty) return;
    db.execute('DELETE FROM clips_fts WHERE rowid = ?', <Object?>[
      rows.single['rowid'],
    ]);
    db.execute('DELETE FROM clips WHERE clip_id = ?', <Object?>[id]);
  }

  void _transaction(Database db, void Function() body) {
    db.execute('BEGIN IMMEDIATE');
    try {
      body();
      db.execute('COMMIT');
    } on Object {
      try {
        db.execute('ROLLBACK');
      } on Object {
        // Keep the original error.
      }
      rethrow;
    }
  }

  @override
  Future<void> clear() async {
    final db = _open();
    _transaction(db, () {
      db.execute('DELETE FROM clips_fts');
      db.execute('DELETE FROM clips');
    });
    db.execute('PRAGMA incremental_vacuum');
  }

  // ------------------------------------------------------------ retention

  List<RetentionCandidate> retentionCandidates() => _open()
      .select('''
        SELECT clip_id, byte_size, sort_at, pinned,
               (d1_sha256 = content_sha256 AND neon_sha256 = content_sha256)
                 AS backed_up
        FROM clips
      ''')
      .map(
        (row) => RetentionCandidate(
          id: row['clip_id'] as String,
          bytes: row['byte_size'] as int,
          sortAtMs: row['sort_at'] as int,
          pinned: row['pinned'] == 1,
          backedUpToBoth: row['backed_up'] == 1,
        ),
      )
      .toList(growable: false);

  @override
  Future<List<Retirement>> enforceBudget(StorageBudget budget) async {
    // The planner is advisory. Digest readbacks are observations, not
    // authenticated, durable retention commitments. Do not delete local rows
    // to satisfy a storage budget until the receipt and lifetime-lock contract
    // is implemented. This does not enforce a hard admission cap.
    return const <Retirement>[];
  }

  // -------------------------------------------------------- cloud receipts

  /// Records a point-in-time cloud observation, never deletion authority.
  /// Ignored when [contentSha256] is not the
  /// item's current digest (the content changed after upload).
  bool recordCloudReceipt(
    String id,
    CloudTarget target,
    String contentSha256,
    DateTime at,
  ) {
    final column = target == CloudTarget.d1 ? 'd1' : 'neon';
    final db = _open();
    db.execute(
      '''
      UPDATE clips SET ${column}_sha256 = ?, ${column}_synced_at = ?
      WHERE clip_id = ? AND content_sha256 = ?
      ''',
      <Object?>[
        contentSha256,
        at.toUtc().millisecondsSinceEpoch,
        id,
        contentSha256,
      ],
    );
    return db.updatedRows == 1;
  }

  /// Items whose current content is not yet confirmed by [target], newest first.
  List<(String id, String sha256)> pendingUploads(
    CloudTarget target, {
    int limit = 100,
  }) {
    final column = target == CloudTarget.d1 ? 'd1_sha256' : 'neon_sha256';
    return _open()
        .select(
          '''
          SELECT clip_id, content_sha256 FROM clips
          WHERE $column IS NOT content_sha256
          ORDER BY sort_at DESC LIMIT ?
          ''',
          <Object?>[limit],
        )
        .map(
          (row) => (row['clip_id'] as String, row['content_sha256'] as String),
        )
        .toList(growable: false);
  }

  // --------------------------------------------------------------- vectors

  void putVector({
    required String clipId,
    required String space,
    required Float32List vector,
    required String sourceSha256,
  }) {
    if (vector.isEmpty || vector.length > maxVectorDimensions) {
      throw RangeError.range(vector.length, 1, maxVectorDimensions, 'dims');
    }
    _open().execute(
      '''
      INSERT OR REPLACE INTO clip_vectors
        (clip_id, space, dims, vector, source_sha256, created_at)
      VALUES (?, ?, ?, ?, ?, ?)
      ''',
      <Object?>[
        clipId,
        space,
        vector.length,
        vector.buffer.asUint8List(vector.offsetInBytes, vector.lengthInBytes),
        sourceSha256,
        DateTime.now().toUtc().millisecondsSinceEpoch,
      ],
    );
  }

  /// All vectors of one embedding space. Vectors of different spaces are
  /// never compared directly (see `lib/history/embeddings/score_fusion.dart`).
  Iterable<(String clipId, Float32List vector)> vectorsInSpace(String space) =>
      _open()
          .select(
            'SELECT clip_id, vector FROM clip_vectors WHERE space = ?',
            <Object?>[space],
          )
          .map((row) {
            final bytes = row['vector'] as Uint8List;
            return (
              row['clip_id'] as String,
              Float32List.fromList(
                bytes.buffer.asFloat32List(
                  bytes.offsetInBytes,
                  bytes.lengthInBytes ~/ 4,
                ),
              ),
            );
          });

  /// Text clips that still need a vector in [space], newest first.
  List<(String id, String text, String sha256)> missingVectors(
    String space, {
    int limit = 64,
  }) => _open()
      .select(
        '''
            SELECT c.clip_id, c.body, c.content_sha256 FROM clips c
            WHERE c.body IS NOT NULL AND length(trim(c.body)) > 0
              AND NOT EXISTS (
                SELECT 1 FROM clip_vectors v
                WHERE v.clip_id = c.clip_id AND v.space = ?
              )
            ORDER BY c.sort_at DESC LIMIT ?
            ''',
        <Object?>[space, limit],
      )
      .map(
        (row) => (
          row['clip_id'] as String,
          row['body'] as String,
          row['content_sha256'] as String,
        ),
      )
      .toList(growable: false);

  // ------------------------------------------------------------------ meta

  String? meta(String key) {
    final rows = _open().select(
      'SELECT value FROM meta WHERE key = ?',
      <Object?>[key],
    );
    return rows.isEmpty ? null : rows.single['value'] as String;
  }

  void setMeta(String key, String value) => _open().execute(
    'INSERT OR REPLACE INTO meta (key, value) VALUES (?, ?)',
    <Object?>[key, value],
  );

  @override
  Future<void> close() async {
    _closed = true;
    _database?.close();
    _database = null;
    _lifetimeLock?.close();
    _lifetimeLock = null;
  }

  static ClipItem _clipFromRow(Row row) {
    final blob = row['blob'] as Uint8List?;
    final item = ClipItem(
      id: row['clip_id'] as String,
      kind: ClipKind.values.byName(row['kind'] as String),
      title: row['title'] as String,
      text: row['body'] as String?,
      html: row['html'] as String?,
      dataBase64: blob == null ? null : base64Encode(blob),
      mimeType: row['mime_type'] as String?,
      fileUris: (jsonDecode(row['file_uris'] as String) as List<Object?>)
          .cast<String>(),
      sourceApplication: row['source_application'] as String?,
      createdAt: DateTime.fromMillisecondsSinceEpoch(
        row['created_at'] as int,
        isUtc: true,
      ),
      lastUsedAt: DateTime.fromMillisecondsSinceEpoch(
        row['last_used_at'] as int,
        isUtc: true,
      ),
      pinned: row['pinned'] == 1,
      collection: row['collection'] as String?,
      tags: (jsonDecode(row['tags'] as String) as List<Object?>)
          .cast<String>()
          .toSet(),
    );
    return item;
  }
}
