import 'dart:async';

import '../storage/local_clip_database.dart';
import 'embedding_provider.dart';
import 'score_fusion.dart';

/// Keeps `clip_vectors` filled for the configured provider and answers
/// semantic queries from it (item 2).
///
/// * Indexing runs in small batches, newest clips first, and only for text
///   clips whose current content lacks a vector in the provider's space.
/// * Text sent to a provider is capped at [maxCharacters] per clip.
/// * Failures (bad key, offline, quota) pause indexing with a fixed message;
///   they never affect capture or local search.
final class ProviderEmbeddingIndex {
  ProviderEmbeddingIndex({
    required this.database,
    required this.provider,
    this.batchSize = 32,
    this.maxCharacters = 8000,
  });

  final LocalClipDatabase database;
  final EmbeddingProvider provider;
  final int batchSize;
  final int maxCharacters;
  String? _lastError;
  Future<int>? _running;
  bool _stopped = false;

  String? get lastError => _lastError;

  /// Indexes up to [maxBatches] batches. Returns the number of new vectors.
  Future<int> indexPending({int maxBatches = 8}) =>
      _running ??= _index(maxBatches).whenComplete(() => _running = null);

  Future<int> _index(int maxBatches) async {
    var indexed = 0;
    for (var batch = 0; batch < maxBatches && !_stopped; batch++) {
      final pending = database.missingVectors(provider.space, limit: batchSize);
      if (pending.isEmpty) break;
      try {
        final vectors = await provider.embed(<String>[
          for (final (_, text, _) in pending)
            text.length > maxCharacters
                ? text.substring(0, maxCharacters)
                : text,
        ]);
        for (final (index, (id, _, sha)) in pending.indexed) {
          database.putVector(
            clipId: id,
            space: provider.space,
            vector: vectors[index],
            sourceSha256: sha,
          );
        }
        indexed += pending.length;
        _lastError = null;
      } on EmbeddingException catch (error) {
        _lastError = error.message;
        break;
      } on Object {
        // A clip deleted mid-batch (foreign key) or similar: retry later.
        break;
      }
    }
    return indexed;
  }

  /// Clip ids ranked by calibrated relevance in this provider's space.
  Future<List<ScoredId>> search(String query, {int limit = 20}) async {
    final trimmed = query.trim();
    if (trimmed.isEmpty) return const <ScoredId>[];
    final vector = (await provider.embed(<String>[
      trimmed,
    ], purpose: EmbeddingPurpose.query)).single;
    return calibratedSpaceHits(
      vector,
      database.vectorsInSpace(provider.space),
      limit: limit,
    );
  }

  void stop() => _stopped = true;
}
