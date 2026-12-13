import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:path_provider/path_provider.dart';
import 'package:sqlite3/sqlite3.dart';

import '../clip_item.dart';
import '../clip_repository.dart';
import '../local_embedding.dart';
import 'minilm_embedder.dart';
import '../embeddings/provider_embedding_index.dart';
import '../embeddings/score_fusion.dart';
import '../storage/eviction_planner.dart';
import '../storage/local_clip_database.dart';

/// A disposable local derivative index. Clipboard history and its encryption
/// remain owned by [history]. Only clip IDs, SHA-256s and vectors are stored
/// here; deleting history also erases the derived index.
final class MiniLmSemanticClipRepository
    implements
        ClipRepository,
        SemanticClipRepository,
        SemanticClipRepositoryUpdates,
        IncrementalClipRepository,
        FullTextClipSearch,
        ClosableClipRepository {
  MiniLmSemanticClipRepository({
    required this.history,
    required this.indexPath,
    required this.model,
  });

  final ClipRepository history;
  final String indexPath;
  final LocalTextEmbeddingModel model;

  final LinkedHashMap<String, (String, String)> _pending =
      LinkedHashMap<String, (String, String)>();
  final StreamController<void> _changes = StreamController<void>.broadcast();
  Database? _database;
  Future<void>? _indexing;
  Future<void>? _closing;
  int _generation = 0;
  bool _indexAvailable = true;

  /// Notification allows an already-visible query to refresh as indexing
  /// progresses, instead of requiring the user to retype it.
  @override
  Stream<void> get indexUpdates => _changes.stream;

  @override
  Future<List<ClipItem>> load() async {
    final clips = await history.load();
    _tryReconcile(clips);
    return clips;
  }

  @override
  Future<void> save(List<ClipItem> clips) async {
    // History is authoritative: an optional search index must never make
    // clipboard capture fail or downgrade the existing encrypted vault.
    await history.save(clips);
    _tryReconcile(clips);
  }

  @override
  Future<void> applyChanges({
    required List<ClipItem> upserts,
    required Set<String> deletedIds,
    required List<ClipItem> current,
  }) async {
    final inner = history;
    if (inner is IncrementalClipRepository) {
      await (inner as IncrementalClipRepository).applyChanges(
        upserts: upserts,
        deletedIds: deletedIds,
        current: current,
      );
    } else {
      await inner.save(current);
    }
    // Incremental: re-hashing and reconciling the whole window on every
    // capture was O(history) work per copy.
    _guardIndex(() => _reconcileChanges(upserts, deletedIds));
  }

  @override
  Future<List<ClipItem>> loadWindow({
    required int maxItems,
    required int maxBytes,
  }) async {
    final inner = history;
    final clips = inner is IncrementalClipRepository
        ? await (inner as IncrementalClipRepository).loadWindow(
            maxItems: maxItems,
            maxBytes: maxBytes,
          )
        : await inner.load();
    _tryReconcile(clips);
    return clips;
  }

  @override
  Future<List<Retirement>> enforceBudget(StorageBudget budget) async {
    final inner = history;
    return inner is IncrementalClipRepository
        ? (inner as IncrementalClipRepository).enforceBudget(budget)
        : const <Retirement>[];
  }

  @override
  Future<List<ClipItem>> fullTextSearch(String query, {int limit = 50}) async {
    final inner = history;
    return inner is FullTextClipSearch
        ? (inner as FullTextClipSearch).fullTextSearch(query, limit: limit)
        : const <ClipItem>[];
  }

  void _tryReconcile(List<ClipItem> clips) =>
      _guardIndex(() => _reconcile(clips));

  void _guardIndex(void Function() work) {
    if (!_indexAvailable) return;
    try {
      work();
    } on Object {
      _indexAvailable = false;
      _pending.clear();
      _database?.close();
      _database = null;
    }
  }

  Database _open() {
    if (_database case final database?) return database;
    final parent = Directory(File(indexPath).parent.path);
    parent.createSync(recursive: true);
    final database = sqlite3.open(indexPath);
    try {
      database.execute('PRAGMA journal_mode = WAL');
      database.execute('PRAGMA foreign_keys = ON');
      database.execute('PRAGMA trusted_schema = OFF');
      database.execute('''
        CREATE TABLE IF NOT EXISTS vectors (
          clip_id TEXT PRIMARY KEY,
          source_hash TEXT NOT NULL,
          model_id TEXT NOT NULL,
          dimensions INTEGER NOT NULL CHECK (dimensions = 384),
          embedding BLOB,
          indexed_at TEXT
        ) STRICT
      ''');
      database.execute('''
        CREATE TEMP TABLE IF NOT EXISTS _active_clip_ids (
          clip_id TEXT PRIMARY KEY
        )
      ''');
    } on Object {
      database.close();
      rethrow;
    }
    _database = database;
    return database;
  }

  /// Applies one write's changes to the index: O(changed items).
  void _reconcileChanges(List<ClipItem> upserts, Set<String> deletedIds) {
    if (upserts.isEmpty && deletedIds.isEmpty) return;
    final db = _open();
    final remove = db.prepare('DELETE FROM vectors WHERE clip_id = ?');
    final upsert = db.prepare('''
      INSERT INTO vectors (
        clip_id, source_hash, model_id, dimensions, embedding, indexed_at
      ) VALUES (?, ?, ?, ?, NULL, NULL)
      ON CONFLICT(clip_id) DO UPDATE SET
        source_hash = excluded.source_hash,
        model_id = excluded.model_id,
        dimensions = excluded.dimensions,
        embedding = NULL,
        indexed_at = NULL
      WHERE vectors.source_hash != excluded.source_hash
         OR vectors.model_id != excluded.model_id
         OR vectors.dimensions != excluded.dimensions
    ''');
    final missing = db.prepare(
      'SELECT 1 FROM vectors WHERE clip_id = ? AND embedding IS NULL',
    );
    db.execute('BEGIN IMMEDIATE');
    try {
      for (final id in deletedIds) {
        remove.execute(<Object?>[id]);
        _pending.remove(id);
      }
      for (final clip in upserts) {
        final text = clip.text;
        if (text == null || text.trim().isEmpty) {
          remove.execute(<Object?>[clip.id]);
          _pending.remove(clip.id);
          continue;
        }
        final hash = sha256.convert(utf8.encode(text)).toString();
        upsert.execute(<Object?>[
          clip.id,
          hash,
          model.modelId,
          localEmbeddingDimensions,
        ]);
        if (missing.select(<Object?>[clip.id]).isNotEmpty) {
          _pending[clip.id] = (text, hash);
        } else {
          _pending.remove(clip.id);
        }
      }
      db.execute('COMMIT');
    } on Object {
      db.execute('ROLLBACK');
      rethrow;
    } finally {
      remove.close();
      upsert.close();
      missing.close();
    }
    // In-flight embeddings stay valid: their UPDATE matches on source_hash,
    // so a stale one cannot overwrite a changed clip. No generation bump.
    _startIndexing();
  }

  void _reconcile(List<ClipItem> clips) {
    final desired = <String, (String, String)>{};
    for (final clip in clips) {
      if (clip.text case final text?) {
        if (text.trim().isNotEmpty) {
          desired[clip.id] = (
            text,
            sha256.convert(utf8.encode(text)).toString(),
          );
        }
      }
    }
    final db = _open();
    db.execute('BEGIN IMMEDIATE');
    try {
      _applyDesiredIndex(db, desired);
      db.execute('COMMIT');
    } on Object {
      db.execute('ROLLBACK');
      rethrow;
    }
    // Invalidate query and indexing work started against an older clip set.
    _generation += 1;
    _startIndexing();
  }

  void _applyDesiredIndex(Database db, Map<String, (String, String)> desired) {
    final active = db.prepare(
      'INSERT INTO _active_clip_ids (clip_id) VALUES (?)',
    );
    final upsert = db.prepare('''
      INSERT INTO vectors (
        clip_id, source_hash, model_id, dimensions, embedding, indexed_at
      ) VALUES (?, ?, ?, ?, NULL, NULL)
      ON CONFLICT(clip_id) DO UPDATE SET
        source_hash = excluded.source_hash,
        model_id = excluded.model_id,
        dimensions = excluded.dimensions,
        embedding = NULL,
        indexed_at = NULL
      WHERE vectors.source_hash != excluded.source_hash
         OR vectors.model_id != excluded.model_id
         OR vectors.dimensions != excluded.dimensions
    ''');
    try {
      db.execute('DELETE FROM _active_clip_ids');
      for (final id in desired.keys) {
        active.execute(<Object?>[id]);
      }
      db.execute(
        'DELETE FROM vectors WHERE clip_id NOT IN '
        '(SELECT clip_id FROM _active_clip_ids)',
      );
      // Rebuild truncated/corrupt blobs even if the clip text was unchanged.
      db.execute(
        'UPDATE vectors SET embedding = NULL, indexed_at = NULL '
        'WHERE embedding IS NOT NULL AND length(embedding) != ?',
        <Object?>[localEmbeddingDimensions * Float32List.bytesPerElement],
      );
      _pending.clear();
      for (final entry in desired.entries) {
        upsert.execute(<Object?>[
          entry.key,
          entry.value.$2,
          model.modelId,
          localEmbeddingDimensions,
        ]);
      }
      // One query replaces a SELECT per clip, keeping 100k-item vaults viable.
      final missingIds = db
          .select('SELECT clip_id FROM vectors WHERE embedding IS NULL')
          .map((row) => row['clip_id'] as String)
          .toSet();
      for (final entry in desired.entries) {
        if (missingIds.contains(entry.key)) {
          _pending[entry.key] = entry.value;
        }
      }
    } finally {
      active.close();
      upsert.close();
    }
  }

  void _startIndexing() {
    if (_indexing != null || _pending.isEmpty || !_indexAvailable) return;
    final work = _drain();
    _indexing = work;
    unawaited(
      work.whenComplete(() {
        _indexing = null;
        if (_pending.isNotEmpty) _startIndexing();
      }),
    );
  }

  Future<void> _drain() async {
    final generation = _generation;
    var indexed = 0;
    while (_pending.isNotEmpty && generation == _generation) {
      final entry = _pending.entries.first;
      _pending.remove(entry.key);
      try {
        final embedding = await model.embed(entry.value.$1);
        if (generation != _generation || !_indexAvailable) break;
        _database?.execute(
          '''
          UPDATE vectors SET embedding = ?, indexed_at = ?
          WHERE clip_id = ? AND source_hash = ?
            AND model_id = ? AND embedding IS NULL
        ''',
          <Object?>[
            encodeLocalEmbedding(embedding),
            DateTime.now().toUtc().toIso8601String(),
            entry.key,
            entry.value.$2,
            model.modelId,
          ],
        );
        indexed += 1;
        if (indexed % 8 == 0 && !_changes.isClosed) _changes.add(null);
      } on Object {
        // Model unavailable/offline: leave rows pending for restart or the
        // next mutation. Never replace semantic results with hash embeddings.
        _pending.clear();
        break;
      }
    }
    if (indexed > 0 && !_changes.isClosed) _changes.add(null);
  }

  /// Test seam: await the current backfill without performing network I/O
  /// when a fake embedding model is injected.
  Future<void> waitForIndexing() async {
    while (_indexing != null) {
      await _indexing;
    }
  }

  /// A successful query can recover an earlier offline-first backfill.
  /// Read plaintext only from the already-unlocked authoritative vault.
  Future<void> _resumeUnindexedAfterRecovery(int generation) async {
    if (!_indexAvailable || _indexing != null || _pending.isNotEmpty) return;
    final db = _database;
    if (db == null ||
        db
            .select('SELECT 1 FROM vectors WHERE embedding IS NULL LIMIT 1')
            .isEmpty) {
      return;
    }
    // Bounded: never pull a whole (possibly multi-GB) history into memory
    // just to find unindexed text.
    final inner = history;
    final clips = inner is IncrementalClipRepository
        ? await (inner as IncrementalClipRepository).loadWindow(
            maxItems: 5000,
            maxBytes: 64 << 20,
          )
        : await inner.load();
    if (generation != _generation ||
        !_indexAvailable ||
        _indexing != null ||
        _pending.isNotEmpty) {
      return;
    }
    _tryReconcile(clips);
  }

  Future<List<SqliteMiniLmSearchResult>> vectorSearch(
    String query, {
    int limit = 20,
  }) async {
    if (limit < 1 || limit > 1000) {
      throw const FormatException('vector search limit is out of bounds');
    }
    if (!_indexAvailable || query.trim().isEmpty) return const [];
    final generation = _generation;
    final queryVector = await model.embed(query);
    if (generation != _generation) return const [];
    await _resumeUnindexedAfterRecovery(generation);
    if (generation != _generation || !_indexAvailable) return const [];
    final rows = _open().select(
      'SELECT clip_id, embedding FROM vectors '
      'WHERE model_id = ? AND dimensions = ? AND embedding IS NOT NULL',
      <Object?>[model.modelId, localEmbeddingDimensions],
    );
    final matches = <SqliteMiniLmSearchResult>[];
    for (final row in rows) {
      try {
        final vector = decodeLocalEmbedding(row['embedding'] as Uint8List);
        if (vector.any((value) => !value.isFinite)) continue;
        final distance = localEmbeddingCosineDistance(queryVector, vector);
        if (!distance.isFinite) continue;
        matches.add(
          SqliteMiniLmSearchResult(
            clipId: row['clip_id'] as String,
            distance: distance.clamp(0.0, 2.0).toDouble(),
          ),
        );
      } on FormatException {
        // A damaged derived vector never blocks the encrypted history.
      }
    }
    matches.sort((a, b) {
      final distance = a.distance.compareTo(b.distance);
      return distance != 0 ? distance : a.clipId.compareTo(b.clipId);
    });
    return matches.take(limit).toList(growable: false);
  }

  /// Optional bring-your-own-key provider index (item 2). When set, its
  /// calibrated hits are fused with on-device MiniLM hits by rank (RRF), so
  /// neither model's raw score scale is compared with the other's.
  ProviderEmbeddingIndex? providerIndex;

  @override
  Future<List<String>> semanticSearchIds(String query, {int limit = 20}) async {
    final local = await _localSemanticIds(query, limit: limit);
    final remote = providerIndex;
    if (remote == null) return local;
    List<String> provider;
    try {
      provider = (await remote.search(
        query,
        limit: limit,
      )).map((hit) => hit.id).toList(growable: false);
    } on Object {
      return local;
    }
    return reciprocalRankFusion(<List<String>>[
      provider,
      local,
    ], limit: limit).map((hit) => hit.id).toList(growable: false);
  }

  Future<List<String>> _localSemanticIds(String query, {int limit = 20}) async {
    if (!_indexAvailable) return const <String>[];
    final matches = await vectorSearch(query, limit: limit);
    // Conservative threshold; tune with evaluation fixtures, not token hashes.
    return matches
        .where((match) => match.distance <= 0.54)
        .map((match) => match.clipId)
        .toList(growable: false);
  }

  /// Close native SQLite resources without erasing the persisted index.
  @override
  Future<void> close() => _closing ??= _closeOnce();

  Future<void> _closeOnce() async {
    _indexAvailable = false;
    _generation += 1;
    _pending.clear();
    await _indexing;
    _database?.close();
    _database = null;
    await _changes.close();
    if (model case final DisposableLocalTextEmbeddingModel disposable) {
      await disposable.dispose();
    }
  }

  Future<int> embeddingCount() async =>
      (_open()
              .select(
                'SELECT count(*) AS count FROM vectors WHERE embedding IS NOT NULL',
              )
              .single['count']
          as int);

  @override
  Future<void> clear() async {
    if (_closing case final pending?) await pending;
    await history.clear();
    _generation += 1;
    _pending.clear();
    _database?.close();
    _database = null;
    for (final suffix in <String>['', '-wal', '-shm']) {
      final file = File('$indexPath$suffix');
      if (await file.exists()) await file.delete();
    }
    if (!_changes.isClosed) _changes.add(null);
  }
}

Future<MiniLmSemanticClipRepository> createPlatformMiniLmRepository(
  ClipRepository history,
) async {
  final support = await getApplicationSupportDirectory();
  final root = Directory('${support.path}${Platform.pathSeparator}ClipTown');
  return MiniLmSemanticClipRepository(
    history: history,
    indexPath: '${root.path}${Platform.pathSeparator}semantic-minilm-v1.db',
    model: MiniLmOnDeviceEmbedder(
      modelDirectory: Directory(
        '${root.path}${Platform.pathSeparator}models'
        '${Platform.pathSeparator}minilm-l6-v2-q4',
      ),
    ),
  );
}

final class SqliteMiniLmSearchResult {
  const SqliteMiniLmSearchResult({
    required this.clipId,
    required this.distance,
  });

  final String clipId;
  final double distance;
}
