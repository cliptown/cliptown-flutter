/// Bring-your-own-key embedding providers for semantic search (item 2).
///
/// Every provider returns L2-normalised float32 vectors of at most
/// [maxVectorDimensions] (2048) dimensions. Providers whose native size is
/// larger are asked for a reduced size where their API supports it
/// (Matryoshka-trained models: OpenAI text-embedding-3, Gemini). Vectors are
/// stored per *embedding space* — `provider/model/dims` — and are never
/// compared across spaces; see `score_fusion.dart` for how results from
/// different providers are put on a common scale.
///
/// Notes on providers:
/// * **Anthropic** does not offer an embeddings API; Anthropic's documentation
///   recommends Voyage AI, listed here as "Voyage AI (Anthropic's
///   recommendation)".
/// * **Kimi (Moonshot)** and any other OpenAI-compatible service are reached
///   through the OpenAI-compatible adapter with a user-chosen base URL and
///   model; the user picks an embedding model their account offers.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import '../storage/local_clip_database.dart' show maxVectorDimensions;

enum EmbeddingProviderId {
  none,
  openai,
  gemini,
  qwen,
  voyage,
  mistral,
  kimi,
  custom,
}

enum EmbeddingPurpose { document, query }

final class EmbeddingProviderSpec {
  const EmbeddingProviderSpec({
    required this.id,
    required this.label,
    required this.defaultModel,
    required this.defaultDimensions,
    required this.baseUrl,
    this.note,
    this.requiresModel = false,
    this.requiresBaseUrl = false,
  });

  final EmbeddingProviderId id;
  final String label;
  final String defaultModel;
  final int defaultDimensions;
  final String baseUrl;
  final String? note;
  final bool requiresModel;
  final bool requiresBaseUrl;
}

const Map<EmbeddingProviderId, EmbeddingProviderSpec> embeddingProviderSpecs =
    <EmbeddingProviderId, EmbeddingProviderSpec>{
      EmbeddingProviderId.openai: EmbeddingProviderSpec(
        id: EmbeddingProviderId.openai,
        label: 'OpenAI',
        defaultModel: 'text-embedding-3-small',
        defaultDimensions: 1536,
        baseUrl: 'https://api.openai.com/v1',
      ),
      EmbeddingProviderId.gemini: EmbeddingProviderSpec(
        id: EmbeddingProviderId.gemini,
        label: 'Google Gemini',
        defaultModel: 'gemini-embedding-001',
        defaultDimensions: 1536,
        baseUrl: 'https://generativelanguage.googleapis.com/v1beta',
      ),
      EmbeddingProviderId.qwen: EmbeddingProviderSpec(
        id: EmbeddingProviderId.qwen,
        label: 'Qwen (Alibaba Cloud Model Studio)',
        defaultModel: 'text-embedding-v4',
        defaultDimensions: 1024,
        baseUrl: 'https://dashscope-intl.aliyuncs.com/compatible-mode/v1',
      ),
      EmbeddingProviderId.voyage: EmbeddingProviderSpec(
        id: EmbeddingProviderId.voyage,
        label: "Voyage AI (Anthropic's recommendation)",
        defaultModel: 'voyage-3.5',
        defaultDimensions: 1024,
        baseUrl: 'https://api.voyageai.com/v1',
        note: 'Anthropic has no embeddings API and recommends Voyage AI.',
      ),
      EmbeddingProviderId.mistral: EmbeddingProviderSpec(
        id: EmbeddingProviderId.mistral,
        label: 'Mistral',
        defaultModel: 'mistral-embed',
        defaultDimensions: 1024,
        baseUrl: 'https://api.mistral.ai/v1',
      ),
      EmbeddingProviderId.kimi: EmbeddingProviderSpec(
        id: EmbeddingProviderId.kimi,
        label: 'Kimi / Moonshot (OpenAI-compatible)',
        defaultModel: '',
        defaultDimensions: 0,
        baseUrl: 'https://api.moonshot.ai/v1',
        note: 'Enter an embedding model available to your Moonshot account.',
        requiresModel: true,
      ),
      EmbeddingProviderId.custom: EmbeddingProviderSpec(
        id: EmbeddingProviderId.custom,
        label: 'Other OpenAI-compatible service',
        defaultModel: '',
        defaultDimensions: 0,
        baseUrl: '',
        note:
            'Any /v1/embeddings endpoint (for example a local Ollama server).',
        requiresModel: true,
        requiresBaseUrl: true,
      ),
    };

final class EmbeddingException implements Exception {
  const EmbeddingException(this.message);

  /// Content-free, safe to show (never includes clip text or the API key).
  final String message;

  @override
  String toString() => 'EmbeddingException: $message';
}

abstract interface class EmbeddingProvider {
  /// `provider/model/dims`: vectors are only comparable within one space.
  String get space;

  Future<List<Float32List>> embed(
    List<String> texts, {
    EmbeddingPurpose purpose = EmbeddingPurpose.document,
  });
}

/// Minimal JSON-over-HTTPS transport, injectable for tests.
typedef JsonPost =
    Future<Map<String, Object?>> Function(
      Uri uri,
      Map<String, String> headers,
      Map<String, Object?> body,
    );

Future<Map<String, Object?>> defaultJsonPost(
  Uri uri,
  Map<String, String> headers,
  Map<String, Object?> body,
) async {
  final client = HttpClient()..connectionTimeout = const Duration(seconds: 15);
  try {
    final request = await client
        .postUrl(uri)
        .timeout(const Duration(seconds: 15));
    request.headers.contentType = ContentType.json;
    headers.forEach(request.headers.set);
    request.add(utf8.encode(jsonEncode(body)));
    final response = await request.close().timeout(const Duration(seconds: 60));
    final text = await response
        .transform(utf8.decoder)
        .join()
        .timeout(const Duration(seconds: 60));
    if (response.statusCode == 401 || response.statusCode == 403) {
      throw const EmbeddingException('The provider rejected the API key');
    }
    if (response.statusCode == 429) {
      throw const EmbeddingException('The provider is rate limiting requests');
    }
    if (response.statusCode >= 400) {
      throw EmbeddingException(
        'The provider returned HTTP ${response.statusCode}',
      );
    }
    final decoded = jsonDecode(text);
    if (decoded is! Map<String, Object?>) {
      throw const EmbeddingException('Unexpected provider response');
    }
    return decoded;
  } on EmbeddingException {
    rethrow;
  } on TimeoutException {
    throw const EmbeddingException('The provider did not respond in time');
  } on Object {
    throw const EmbeddingException('Could not reach the provider');
  } finally {
    client.close(force: true);
  }
}

/// L2-normalises [values] into float32. Throws on empty, zero or non-finite
/// vectors, and on more than [maxVectorDimensions] dimensions.
Float32List normalizeVector(List<num> values) {
  if (values.isEmpty || values.length > maxVectorDimensions) {
    throw EmbeddingException(
      'Embedding has ${values.length} dimensions; 1 to $maxVectorDimensions are supported',
    );
  }
  var sum = 0.0;
  for (final value in values) {
    final v = value.toDouble();
    if (!v.isFinite) throw const EmbeddingException('Embedding is not finite');
    sum += v * v;
  }
  if (sum == 0) throw const EmbeddingException('Embedding is all zeros');
  final norm = math.sqrt(sum);
  return Float32List.fromList(<double>[
    for (final v in values) v.toDouble() / norm,
  ]);
}

/// OpenAI `/v1/embeddings` and the many services that copy it (Qwen
/// compatible mode, Mistral, Kimi/Moonshot, Ollama, ...).
final class OpenAiCompatibleEmbeddingProvider implements EmbeddingProvider {
  OpenAiCompatibleEmbeddingProvider({
    required this.providerName,
    required this.baseUrl,
    required this.apiKey,
    required this.model,
    this.dimensions,
    JsonPost? post,
  }) : _post = post ?? defaultJsonPost;

  final String providerName;
  final String baseUrl;
  final String apiKey;
  final String model;

  /// Requested output size, for APIs that accept `dimensions`.
  final int? dimensions;
  final JsonPost _post;

  /// Stable for the provider's lifetime (the stored rows record the actual
  /// dimensions), so indexing never loses track of its own vectors.
  @override
  String get space => dimensions == null
      ? '$providerName/$model'
      : '$providerName/$model/$dimensions';

  @override
  Future<List<Float32List>> embed(
    List<String> texts, {
    EmbeddingPurpose purpose = EmbeddingPurpose.document,
  }) async {
    if (texts.isEmpty) return const <Float32List>[];
    final response = await _post(
      Uri.parse('${baseUrl.replaceAll(RegExp(r'/+$'), '')}/embeddings'),
      <String, String>{'authorization': 'Bearer $apiKey'},
      <String, Object?>{
        'model': model,
        'input': texts,
        if (dimensions != null) 'dimensions': dimensions,
        'encoding_format': 'float',
      },
    );
    final data = response['data'];
    if (data is! List<Object?> || data.length != texts.length) {
      throw const EmbeddingException('Unexpected provider response');
    }
    final ordered = List<Float32List?>.filled(texts.length, null);
    for (final (position, entry) in data.indexed) {
      if (entry is! Map<String, Object?> ||
          entry['embedding'] is! List<Object?>) {
        throw const EmbeddingException('Unexpected provider response');
      }
      final index = entry['index'] is int ? entry['index'] as int : position;
      if (index < 0 || index >= texts.length) {
        throw const EmbeddingException('Unexpected provider response');
      }
      ordered[index] = normalizeVector(
        (entry['embedding'] as List<Object?>).cast<num>(),
      );
    }
    return ordered.cast<Float32List>();
  }
}

final class GeminiEmbeddingProvider implements EmbeddingProvider {
  GeminiEmbeddingProvider({
    required this.apiKey,
    this.model = 'gemini-embedding-001',
    this.dimensions = 1536,
    this.baseUrl = 'https://generativelanguage.googleapis.com/v1beta',
    JsonPost? post,
  }) : _post = post ?? defaultJsonPost;

  final String apiKey;
  final String model;
  final int dimensions;
  final String baseUrl;
  final JsonPost _post;

  @override
  String get space => 'gemini/$model/$dimensions';

  @override
  Future<List<Float32List>> embed(
    List<String> texts, {
    EmbeddingPurpose purpose = EmbeddingPurpose.document,
  }) async {
    if (texts.isEmpty) return const <Float32List>[];
    final response = await _post(
      Uri.parse('$baseUrl/models/$model:batchEmbedContents'),
      <String, String>{'x-goog-api-key': apiKey},
      <String, Object?>{
        'requests': <Object?>[
          for (final text in texts)
            <String, Object?>{
              'model': 'models/$model',
              'content': <String, Object?>{
                'parts': <Object?>[
                  <String, Object?>{'text': text},
                ],
              },
              'taskType': purpose == EmbeddingPurpose.query
                  ? 'RETRIEVAL_QUERY'
                  : 'RETRIEVAL_DOCUMENT',
              'outputDimensionality': dimensions,
            },
        ],
      },
    );
    final embeddings = response['embeddings'];
    if (embeddings is! List<Object?> || embeddings.length != texts.length) {
      throw const EmbeddingException('Unexpected provider response');
    }
    return <Float32List>[
      for (final entry in embeddings)
        if (entry is Map<String, Object?> && entry['values'] is List<Object?>)
          normalizeVector((entry['values'] as List<Object?>).cast<num>())
        else
          throw const EmbeddingException('Unexpected provider response'),
    ];
  }
}

final class VoyageEmbeddingProvider implements EmbeddingProvider {
  VoyageEmbeddingProvider({
    required this.apiKey,
    this.model = 'voyage-3.5',
    this.dimensions = 1024,
    this.baseUrl = 'https://api.voyageai.com/v1',
    JsonPost? post,
  }) : _post = post ?? defaultJsonPost;

  final String apiKey;
  final String model;
  final int dimensions;
  final String baseUrl;
  final JsonPost _post;

  @override
  String get space => 'voyage/$model/$dimensions';

  @override
  Future<List<Float32List>> embed(
    List<String> texts, {
    EmbeddingPurpose purpose = EmbeddingPurpose.document,
  }) async {
    if (texts.isEmpty) return const <Float32List>[];
    final response = await _post(
      Uri.parse('$baseUrl/embeddings'),
      <String, String>{'authorization': 'Bearer $apiKey'},
      <String, Object?>{
        'model': model,
        'input': texts,
        'input_type': purpose == EmbeddingPurpose.query ? 'query' : 'document',
        'output_dimension': dimensions,
      },
    );
    final data = response['data'];
    if (data is! List<Object?> || data.length != texts.length) {
      throw const EmbeddingException('Unexpected provider response');
    }
    return <Float32List>[
      for (final entry in data)
        if (entry is Map<String, Object?> &&
            entry['embedding'] is List<Object?>)
          normalizeVector((entry['embedding'] as List<Object?>).cast<num>())
        else
          throw const EmbeddingException('Unexpected provider response'),
    ];
  }
}

/// Builds the configured provider, or null when none is configured/usable.
EmbeddingProvider? createEmbeddingProvider({
  required EmbeddingProviderId id,
  required String? apiKey,
  String? modelOverride,
  String? baseUrlOverride,
  JsonPost? post,
}) {
  if (id == EmbeddingProviderId.none) return null;
  final spec = embeddingProviderSpecs[id]!;
  final key = apiKey?.trim() ?? '';
  final model = (modelOverride?.trim().isNotEmpty ?? false)
      ? modelOverride!.trim()
      : spec.defaultModel;
  final baseUrl = (baseUrlOverride?.trim().isNotEmpty ?? false)
      ? baseUrlOverride!.trim()
      : spec.baseUrl;
  // Local OpenAI-compatible servers (Ollama) may need no key.
  final local =
      Uri.tryParse(baseUrl)?.host == 'localhost' ||
      Uri.tryParse(baseUrl)?.host == '127.0.0.1';
  if ((key.isEmpty && !local) || model.isEmpty || baseUrl.isEmpty) return null;
  return switch (id) {
    EmbeddingProviderId.gemini => GeminiEmbeddingProvider(
      apiKey: key,
      model: model,
      dimensions: spec.defaultDimensions,
      post: post,
    ),
    EmbeddingProviderId.voyage => VoyageEmbeddingProvider(
      apiKey: key,
      model: model,
      dimensions: spec.defaultDimensions,
      post: post,
    ),
    _ => OpenAiCompatibleEmbeddingProvider(
      providerName: id.name,
      baseUrl: baseUrl,
      apiKey: key,
      model: model,
      // OpenAI and Qwen accept an output size; others use their native size.
      dimensions: switch (id) {
        EmbeddingProviderId.openai ||
        EmbeddingProviderId.qwen => spec.defaultDimensions,
        _ => null,
      },
      post: post,
    ),
  };
}
