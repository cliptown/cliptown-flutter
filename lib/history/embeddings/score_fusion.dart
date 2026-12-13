/// Comparing semantic-search results across embedding providers (item 2).
///
/// Raw similarity scores are **not** comparable across models: cosine values
/// from one model may cluster around 0.2-0.5 while another's cluster around
/// 0.6-0.9, and dimensions differ. ClipTown therefore never compares raw
/// scores across embedding spaces. Instead, per query and per space:
///
/// 1. **Within a space**, vectors are L2-normalised, so the dot product is the
///    cosine similarity.
/// 2. **Calibrate** each space's scores against that same query's score
///    distribution over the space's whole corpus: z = (s - mean) / std, then
///    map z to (0, 1) with the standard normal CDF. A calibrated 0.99 means
///    "better than ~99% of this history *according to this model*", which is
///    meaningful across providers. The mapping is invariant to any positive
///    affine rescaling of a model's scores, which is exactly the
///    apples-to-apples property needed.
/// 3. **Fuse** rankings from several spaces (and the lexical FTS5 ranking)
///    with Reciprocal Rank Fusion (RRF, k = 60), which needs no score scale at
///    all and is robust to one source being much noisier than another.
library;

import 'dart:math' as math;
import 'dart:typed_data';

final class ScoredId {
  const ScoredId(this.id, this.score);

  final String id;
  final double score;

  @override
  String toString() => 'ScoredId($id, ${score.toStringAsFixed(4)})';
}

double dot(Float32List a, Float32List b) {
  if (a.length != b.length) {
    throw ArgumentError('vectors from different spaces cannot be compared');
  }
  var sum = 0.0;
  for (var i = 0; i < a.length; i++) {
    sum += a[i] * b[i];
  }
  return sum;
}

/// Cosine similarity of [query] against every vector of one space.
List<ScoredId> rawSimilarities(
  Float32List query,
  Iterable<(String, Float32List)> vectors,
) => <ScoredId>[
  for (final (id, vector) in vectors) ScoredId(id, dot(query, vector)),
];

/// Standard normal CDF (Abramowitz-Stegun 7.1.26, |error| < 1.5e-7).
double normalCdf(double z) {
  final t = 1 / (1 + 0.3275911 * z.abs() / math.sqrt2);
  final poly =
      t *
      (0.254829592 +
          t *
              (-0.284496736 +
                  t * (1.421413741 + t * (-1.453152027 + t * 1.061405429))));
  final erf = 1 - poly * math.exp(-(z * z) / 2);
  return z >= 0 ? (1 + erf) / 2 : (1 - erf) / 2;
}

/// Maps one space's raw scores to calibrated relevance in (0, 1).
///
/// With fewer than [minSamples] scores, or no spread, there is no reliable
/// distribution; every score maps to 0.5 (no evidence either way).
List<ScoredId> calibrate(List<ScoredId> raw, {int minSamples = 8}) {
  if (raw.length < minSamples) {
    return <ScoredId>[for (final s in raw) ScoredId(s.id, 0.5)];
  }
  final mean = raw.fold<double>(0, (sum, s) => sum + s.score) / raw.length;
  final variance =
      raw.fold<double>(
        0,
        (sum, s) => sum + (s.score - mean) * (s.score - mean),
      ) /
      raw.length;
  final std = math.sqrt(variance);
  if (std < 1e-9) return <ScoredId>[for (final s in raw) ScoredId(s.id, 0.5)];
  return <ScoredId>[
    for (final s in raw) ScoredId(s.id, normalCdf((s.score - mean) / std)),
  ];
}

/// Top [limit] by score, ties by id, keeping only scores >= [threshold].
List<ScoredId> topK(List<ScoredId> scores, int limit, {double threshold = 0}) {
  final kept = scores.where((s) => s.score >= threshold).toList()
    ..sort((a, b) {
      final byScore = b.score.compareTo(a.score);
      return byScore != 0 ? byScore : a.id.compareTo(b.id);
    });
  return kept.take(limit).toList(growable: false);
}

/// Reciprocal Rank Fusion of several ranked id lists (best first).
List<ScoredId> reciprocalRankFusion(
  List<List<String>> rankings, {
  int k = 60,
  int? limit,
}) {
  final scores = <String, double>{};
  for (final ranking in rankings) {
    for (final (rank, id) in ranking.indexed) {
      scores[id] = (scores[id] ?? 0) + 1 / (k + rank + 1);
    }
  }
  final fused =
      <ScoredId>[
        for (final entry in scores.entries) ScoredId(entry.key, entry.value),
      ]..sort((a, b) {
        final byScore = b.score.compareTo(a.score);
        return byScore != 0 ? byScore : a.id.compareTo(b.id);
      });
  return limit == null ? fused : fused.take(limit).toList(growable: false);
}

/// Semantic hits for one space: calibrated relevance above [threshold]
/// (default: better than 97.5% of the corpus for this query, i.e. z > ~1.96).
List<ScoredId> calibratedSpaceHits(
  Float32List query,
  Iterable<(String, Float32List)> vectors, {
  int limit = 20,
  double threshold = 0.975,
}) => topK(
  calibrate(rawSimilarities(query, vectors)),
  limit,
  threshold: threshold,
);
