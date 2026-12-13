import 'dart:async';

import '../../settings/app_settings.dart';
import '../cache/minilm_semantic_clip_repository.dart';
import '../storage/local_clip_database.dart';
import 'embedding_provider.dart';
import 'provider_embedding_index.dart';

/// Applies the Settings provider choice to semantic search and keeps the
/// provider's vectors up to date in the background.
final class EmbeddingCoordinator {
  EmbeddingCoordinator({
    required this.settings,
    required this.database,
    required this.semantic,
    this.interval = const Duration(minutes: 1),
  }) {
    settings.addListener(_apply);
    _apply();
    _timer = Timer.periodic(interval, (_) => unawaited(_tick()));
  }

  final SettingsRepository settings;
  final LocalClipDatabase database;
  final MiniLmSemanticClipRepository semantic;
  final Duration interval;
  Timer? _timer;
  String? _configuration;

  void _apply() {
    final current = settings.settings;
    final key = settings.apiKey(current.embeddingProvider);
    final configuration = <Object?>[
      current.embeddingProvider,
      current.embeddingModel,
      current.embeddingBaseUrl,
      key,
    ].join('|');
    if (configuration == _configuration) return;
    _configuration = configuration;
    semantic.providerIndex?.stop();
    final provider = createEmbeddingProvider(
      id: current.embeddingProvider,
      apiKey: key,
      modelOverride: current.embeddingModel,
      baseUrlOverride: current.embeddingBaseUrl,
    );
    semantic.providerIndex = provider == null
        ? null
        : ProviderEmbeddingIndex(database: database, provider: provider);
    unawaited(_tick());
  }

  Future<void> _tick() async {
    try {
      await semantic.providerIndex?.indexPending();
    } on Object {
      // Reported through ProviderEmbeddingIndex.lastError; never fatal.
    }
  }

  void dispose() {
    _timer?.cancel();
    settings.removeListener(_apply);
    semantic.providerIndex?.stop();
  }
}
