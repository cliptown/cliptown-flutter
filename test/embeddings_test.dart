import 'dart:math';
import 'dart:typed_data';

import 'package:cliptown_app/history/clip_item.dart';
import 'package:cliptown_app/history/embeddings/embedding_provider.dart';
import 'package:cliptown_app/history/embeddings/provider_embedding_index.dart';
import 'package:cliptown_app/history/embeddings/score_fusion.dart';
import 'package:cliptown_app/history/storage/local_clip_database.dart';
import 'package:cliptown_app/settings/app_settings.dart';
import 'package:flutter_test/flutter_test.dart';

/// Deterministic fake "model": a bag-of-letters vector of [dims] dimensions.
List<double> fakeEmbedding(String text, int dims) {
  final v = List<double>.filled(dims, 0.01);
  for (final unit in text.toLowerCase().codeUnits) {
    v[unit % dims] += 1;
  }
  return v;
}

void main() {
  group('providers', () {
    test('OpenAI-compatible request, ordering and normalisation', () async {
      late Uri seenUri;
      late Map<String, String> seenHeaders;
      late Map<String, Object?> seenBody;
      final provider = createEmbeddingProvider(
        id: EmbeddingProviderId.openai,
        apiKey: 'sk-test-EXAMPLE',
        post: (uri, headers, body) async {
          seenUri = uri;
          seenHeaders = headers;
          seenBody = body;
          final inputs = (body['input']! as List<Object?>).cast<String>();
          return <String, Object?>{
            'data': <Object?>[
              // Out of order on purpose: `index` decides placement.
              for (final i in <int>[1, 0])
                <String, Object?>{
                  'index': i,
                  'embedding': fakeEmbedding(inputs[i], 1536),
                },
            ],
          };
        },
      )!;
      expect(provider.space, 'openai/text-embedding-3-small/1536');
      final vectors = await provider.embed(<String>['alpha', 'beta']);
      expect(seenUri.toString(), 'https://api.openai.com/v1/embeddings');
      expect(seenHeaders['authorization'], 'Bearer sk-test-EXAMPLE');
      expect(seenBody['dimensions'], 1536);
      expect(vectors, hasLength(2));
      final norm = sqrt(vectors[0].fold<double>(0, (s, v) => s + v * v));
      expect(norm, closeTo(1, 1e-5));
      expect(
        dot(vectors[0], normalizeVector(fakeEmbedding('alpha', 1536))),
        closeTo(1, 1e-5),
      );
    });

    test('Gemini uses task types and output dimensionality', () async {
      late Map<String, Object?> body;
      final provider = createEmbeddingProvider(
        id: EmbeddingProviderId.gemini,
        apiKey: 'g-test-EXAMPLE',
        post: (uri, headers, b) async {
          body = b;
          expect(headers['x-goog-api-key'], 'g-test-EXAMPLE');
          expect(uri.path, endsWith('gemini-embedding-001:batchEmbedContents'));
          return <String, Object?>{
            'embeddings': <Object?>[
              <String, Object?>{'values': fakeEmbedding('q', 1536)},
            ],
          };
        },
      )!;
      await provider.embed(<String>['q'], purpose: EmbeddingPurpose.query);
      final request =
          (body['requests']! as List<Object?>).single! as Map<String, Object?>;
      expect(request['taskType'], 'RETRIEVAL_QUERY');
      expect(request['outputDimensionality'], 1536);
    });

    test('Voyage (for Anthropic users) sends input_type', () async {
      late Map<String, Object?> body;
      final provider = createEmbeddingProvider(
        id: EmbeddingProviderId.voyage,
        apiKey: 'pa-test-EXAMPLE',
        post: (uri, headers, b) async {
          body = b;
          return <String, Object?>{
            'data': <Object?>[
              <String, Object?>{'embedding': fakeEmbedding('x', 1024)},
            ],
          };
        },
      )!;
      await provider.embed(<String>['x']);
      expect(body['input_type'], 'document');
      expect(provider.space, 'voyage/voyage-3.5/1024');
    });

    test('custom providers need a model and base URL; no key, no provider', () {
      expect(
        createEmbeddingProvider(id: EmbeddingProviderId.openai, apiKey: ''),
        isNull,
      );
      expect(
        createEmbeddingProvider(id: EmbeddingProviderId.kimi, apiKey: 'k'),
        isNull,
      );
      expect(
        createEmbeddingProvider(
          id: EmbeddingProviderId.kimi,
          apiKey: 'k',
          modelOverride: 'some-embedding-model',
        )!.space,
        'kimi/some-embedding-model',
      );
      expect(
        createEmbeddingProvider(
          id: EmbeddingProviderId.custom,
          apiKey: null,
          modelOverride: 'nomic-embed-text',
          baseUrlOverride: 'http://localhost:11434/v1',
        ),
        isNotNull,
        reason: 'local servers may need no key',
      );
    });

    test('vectors over 2048 dimensions or non-finite are rejected', () {
      expect(
        () => normalizeVector(List<double>.filled(2049, 1)),
        throwsA(isA<EmbeddingException>()),
      );
      expect(
        () => normalizeVector(<double>[0, 0]),
        throwsA(isA<EmbeddingException>()),
      );
      expect(
        () => normalizeVector(<double>[double.nan]),
        throwsA(isA<EmbeddingException>()),
      );
      expect(normalizeVector(List<double>.filled(2048, 1)).length, 2048);
    });

    test('provider URLs must be HTTPS or local', () {
      expect(isSafeProviderUrl('https://api.example.com/v1'), isTrue);
      expect(isSafeProviderUrl('http://localhost:11434/v1'), isTrue);
      expect(isSafeProviderUrl('http://api.example.com/v1'), isFalse);
      expect(isSafeProviderUrl('https://user:pass@api.example.com'), isFalse);
    });
  });

  group('score fusion', () {
    test(
      'calibration is invariant to positive affine rescaling of a model',
      () {
        final random = Random(7);
        final raw = <ScoredId>[
          for (var i = 0; i < 200; i++) ScoredId('c$i', random.nextDouble()),
        ];
        // A different model with a compressed, shifted scale (e.g. 0.6..0.8).
        final shifted = <ScoredId>[
          for (final s in raw) ScoredId(s.id, 0.6 + s.score * 0.2),
        ];
        final a = calibrate(raw);
        final b = calibrate(shifted);
        for (var i = 0; i < raw.length; i++) {
          expect(a[i].score, closeTo(b[i].score, 1e-9));
        }
      },
    );

    test('few samples or no spread give no evidence', () {
      expect(calibrate(const <ScoredId>[ScoredId('a', 0.9)]).single.score, 0.5);
      expect(
        calibrate(<ScoredId>[
          for (var i = 0; i < 10; i++) ScoredId('c$i', 0.3),
        ]).every((s) => s.score == 0.5),
        isTrue,
      );
    });

    test('normal CDF matches known values', () {
      expect(normalCdf(0), closeTo(0.5, 1e-7));
      expect(normalCdf(1.96), closeTo(0.975, 1e-3));
      expect(normalCdf(-1.96), closeTo(0.025, 1e-3));
    });

    test('RRF rewards agreement and is deterministic', () {
      final fused = reciprocalRankFusion(<List<String>>[
        <String>['a', 'b', 'c'],
        <String>['b', 'a', 'd'],
      ]);
      expect(fused.take(2).map((s) => s.id).toSet(), <String>{'a', 'b'});
      expect(fused.last.id, isIn(<String>['c', 'd']));
      expect(
        reciprocalRankFusion(<List<String>>[
          <String>['x'],
          <String>['y'],
        ]).map((s) => s.id),
        <String>['x', 'y'],
        reason: 'ties break by id',
      );
    });

    test('comparing vectors from different spaces is refused', () {
      expect(() => dot(Float32List(3), Float32List(4)), throwsArgumentError);
    });
  });

  test('index embeds pending clips once and finds the related one', () async {
    final db = LocalClipDatabase.memory();
    final texts = <String, String>{
      for (var i = 0; i < 30; i++) 'filler$i': 'zzzz qqqq $i xxxx',
      'target': 'apple banana cherry',
    };
    await db.save(<ClipItem>[
      for (final (i, MapEntry(:key, :value)) in texts.entries.indexed)
        ClipItem(
          id: key,
          kind: ClipKind.text,
          title: key,
          text: value,
          createdAt: DateTime.utc(2026).add(Duration(minutes: i)),
          lastUsedAt: DateTime.utc(2026).add(Duration(minutes: i)),
        ),
    ]);
    var calls = 0;
    final provider = createEmbeddingProvider(
      id: EmbeddingProviderId.mistral,
      apiKey: 'm-test-EXAMPLE',
      post: (uri, headers, body) async {
        calls += 1;
        final inputs = (body['input']! as List<Object?>).cast<String>();
        return <String, Object?>{
          'data': <Object?>[
            for (final (i, text) in inputs.indexed)
              <String, Object?>{
                'index': i,
                'embedding': fakeEmbedding(text, 64),
              },
          ],
        };
      },
    )!;
    final index = ProviderEmbeddingIndex(
      database: db,
      provider: provider,
      batchSize: 8,
    );
    expect(await index.indexPending(), 31);
    final callsAfterIndex = calls;
    expect(await index.indexPending(), 0, reason: 'nothing is embedded twice');
    expect(calls, callsAfterIndex);
    final hits = await index.search('banana apple cherry');
    expect(hits.first.id, 'target');
    await db.close();
  });
}
