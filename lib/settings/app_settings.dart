/// Persistent application settings and user-supplied API keys (item 12).
///
/// Both live as JSON files next to the local history
/// (`<Application Support>/ClipTown/settings.json` and `api-keys.json`),
/// written atomically and restricted to the user (mode 0600 where the OS
/// supports it). They are deliberately **not** in the macOS Keychain: Keychain
/// access from ad-hoc signed builds is what caused repeated password prompts
/// (item 10). API keys are only ever sent to the provider they belong to.
library;

import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';

import '../history/embeddings/embedding_provider.dart';
import '../history/storage/eviction_planner.dart';

@immutable
final class AppSettings {
  const AppSettings({
    this.captureEnabled = true,
    this.captureLikelySensitive = false,
    this.ignoredApplications = const <String>{},
    this.maxHistoryItems = 1000,
    this.maxStorageBytes = StorageBudget.defaultMaxBytes,
    this.embeddingProvider = EmbeddingProviderId.none,
    this.embeddingModel,
    this.embeddingBaseUrl,
    this.cloudBackupEnabled = false,
    this.cloudEndpoint,
  });

  final bool captureEnabled;
  final bool captureLikelySensitive;
  final Set<String> ignoredApplications;
  final int maxHistoryItems;
  final int maxStorageBytes;
  final EmbeddingProviderId embeddingProvider;

  /// Overrides the provider's default model, when set.
  final String? embeddingModel;

  /// Base URL for OpenAI-compatible providers (Kimi, custom, self-hosted).
  final String? embeddingBaseUrl;
  final bool cloudBackupEnabled;
  final String? cloudEndpoint;

  static const int minStorageBytes = 64 << 20;
  static const int maxStorageBytesLimit = 64000000000;

  StorageBudget get storageBudget =>
      StorageBudget(maxItems: maxHistoryItems, maxBytes: maxStorageBytes);

  AppSettings copyWith({
    bool? captureEnabled,
    bool? captureLikelySensitive,
    Set<String>? ignoredApplications,
    int? maxHistoryItems,
    int? maxStorageBytes,
    EmbeddingProviderId? embeddingProvider,
    String? embeddingModel,
    bool clearEmbeddingModel = false,
    String? embeddingBaseUrl,
    bool clearEmbeddingBaseUrl = false,
    bool? cloudBackupEnabled,
    String? cloudEndpoint,
  }) => AppSettings(
    captureEnabled: captureEnabled ?? this.captureEnabled,
    captureLikelySensitive:
        captureLikelySensitive ?? this.captureLikelySensitive,
    ignoredApplications: ignoredApplications ?? this.ignoredApplications,
    maxHistoryItems: maxHistoryItems ?? this.maxHistoryItems,
    maxStorageBytes: maxStorageBytes ?? this.maxStorageBytes,
    embeddingProvider: embeddingProvider ?? this.embeddingProvider,
    embeddingModel: clearEmbeddingModel
        ? null
        : embeddingModel ?? this.embeddingModel,
    embeddingBaseUrl: clearEmbeddingBaseUrl
        ? null
        : embeddingBaseUrl ?? this.embeddingBaseUrl,
    cloudBackupEnabled: cloudBackupEnabled ?? this.cloudBackupEnabled,
    cloudEndpoint: cloudEndpoint ?? this.cloudEndpoint,
  );

  Map<String, Object?> toJson() => <String, Object?>{
    'schema': 1,
    'capture_enabled': captureEnabled,
    'capture_likely_sensitive': captureLikelySensitive,
    'ignored_applications': ignoredApplications.toList()..sort(),
    'max_history_items': maxHistoryItems,
    'max_storage_bytes': maxStorageBytes,
    'embedding_provider': embeddingProvider.name,
    if (embeddingModel != null) 'embedding_model': embeddingModel,
    if (embeddingBaseUrl != null) 'embedding_base_url': embeddingBaseUrl,
    'cloud_backup_enabled': cloudBackupEnabled,
    if (cloudEndpoint != null) 'cloud_endpoint': cloudEndpoint,
  };

  /// Lenient: unknown or invalid fields fall back to defaults, so a damaged
  /// settings file never stops the app.
  factory AppSettings.fromJson(Map<String, Object?> json) {
    const defaults = AppSettings();
    T pick<T>(String key, T fallback, bool Function(T) valid) {
      final value = json[key];
      return value is T && valid(value) ? value : fallback;
    }

    return AppSettings(
      captureEnabled: pick<bool>('capture_enabled', true, (_) => true),
      captureLikelySensitive: pick<bool>(
        'capture_likely_sensitive',
        false,
        (_) => true,
      ),
      ignoredApplications: (json['ignored_applications'] is List<Object?>)
          ? (json['ignored_applications'] as List<Object?>)
                .whereType<String>()
                .where((value) => value.isNotEmpty && value.length <= 256)
                .take(256)
                .toSet()
          : const <String>{},
      maxHistoryItems: pick<int>(
        'max_history_items',
        defaults.maxHistoryItems,
        (value) => value >= 1 && value <= 100000,
      ),
      maxStorageBytes: pick<int>(
        'max_storage_bytes',
        defaults.maxStorageBytes,
        (value) => value >= minStorageBytes && value <= maxStorageBytesLimit,
      ),
      embeddingProvider: EmbeddingProviderId.values.firstWhere(
        (value) => value.name == json['embedding_provider'],
        orElse: () => EmbeddingProviderId.none,
      ),
      embeddingModel: pick<String?>(
        'embedding_model',
        null,
        (value) => value != null && value.length <= 200,
      ),
      embeddingBaseUrl: pick<String?>(
        'embedding_base_url',
        null,
        (value) => value != null && isSafeProviderUrl(value),
      ),
      cloudBackupEnabled: pick<bool>(
        'cloud_backup_enabled',
        false,
        (_) => true,
      ),
      cloudEndpoint: pick<String?>(
        'cloud_endpoint',
        null,
        (value) => value != null && isSafeProviderUrl(value),
      ),
    );
  }
}

/// Only HTTPS (or plain HTTP to this machine, for local model servers).
bool isSafeProviderUrl(String value) {
  final uri = Uri.tryParse(value);
  if (uri == null || uri.host.isEmpty || uri.userInfo.isNotEmpty) return false;
  if (uri.scheme == 'https') return true;
  return uri.scheme == 'http' &&
      (uri.host == 'localhost' || uri.host == '127.0.0.1' || uri.host == '::1');
}

/// Atomic JSON file with owner-only permissions.
final class PrivateJsonFile {
  PrivateJsonFile(this.path);

  final String path;

  Map<String, Object?>? read() {
    final file = File(path);
    if (!file.existsSync()) return null;
    try {
      if (file.lengthSync() > 1 << 20) return null;
      final decoded = jsonDecode(file.readAsStringSync());
      return decoded is Map<String, Object?> ? decoded : null;
    } on Object {
      return null;
    }
  }

  void write(Map<String, Object?> value) {
    final file = File(path);
    file.parent.createSync(recursive: true);
    final next = File('$path.next');
    next.writeAsStringSync(
      const JsonEncoder.withIndent('  ').convert(value),
      flush: true,
    );
    restrictToOwner(next.path);
    next.renameSync(path);
  }

  void delete() {
    final file = File(path);
    if (file.existsSync()) file.deleteSync();
  }
}

/// Best-effort `chmod 600`. Windows ACLs already scope AppData to the user.
void restrictToOwner(String path) {
  if (Platform.isWindows) return;
  try {
    Process.runSync('/bin/chmod', <String>['600', path]);
  } on Object {
    // Sandboxed or unusual systems: the file stays in the per-user container.
  }
}

/// Settings plus API keys, with change notification for the UI.
final class SettingsRepository extends ChangeNotifier {
  SettingsRepository({required String directory})
    : this._files(
        PrivateJsonFile('$directory${Platform.pathSeparator}settings.json'),
        PrivateJsonFile('$directory${Platform.pathSeparator}api-keys.json'),
        PrivateJsonFile('$directory${Platform.pathSeparator}sync-key.json'),
      );

  SettingsRepository._files(
    PrivateJsonFile settingsFile,
    PrivateJsonFile keysFile,
    PrivateJsonFile syncKeyFile,
  ) : _settingsFile = settingsFile,
      _keysFile = keysFile,
      _syncKeyFile = syncKeyFile {
    final syncKey = syncKeyFile.read()?['key'];
    _syncKey = syncKey is String && syncKey.isNotEmpty ? syncKey : null;
    final raw = settingsFile.read();
    _settings = raw == null ? const AppSettings() : AppSettings.fromJson(raw);
    final keys = keysFile.read();
    if (keys != null) {
      for (final entry in keys.entries) {
        final provider = EmbeddingProviderId.values.where(
          (p) => p.name == entry.key,
        );
        if (provider.isNotEmpty && entry.value is String) {
          _apiKeys[provider.single] = entry.value as String;
        }
      }
    }
  }

  /// In-memory only, for tests and environments without a data directory.
  SettingsRepository.memory([AppSettings initial = const AppSettings()])
    : _settingsFile = null,
      _keysFile = null,
      _syncKeyFile = null,
      _settings = initial;

  final PrivateJsonFile? _settingsFile;
  final PrivateJsonFile? _keysFile;
  final PrivateJsonFile? _syncKeyFile;
  String? _syncKey;
  late AppSettings _settings;
  final Map<EmbeddingProviderId, String> _apiKeys =
      <EmbeddingProviderId, String>{};

  AppSettings get settings => _settings;

  /// The cloud sync key (pairing secret): owner-only file, never in
  /// settings.json. Null when cloud backup was never set up.
  String? get syncKey => _syncKey;

  void setSyncKey(String? key) {
    final trimmed = key?.trim();
    _syncKey = trimmed == null || trimmed.isEmpty ? null : trimmed;
    final file = _syncKeyFile;
    if (file != null) {
      final value = _syncKey;
      if (value == null) {
        file.delete();
      } else {
        file.write(<String, Object?>{'key': value});
      }
    }
    notifyListeners();
  }

  void update(AppSettings next) {
    _settings = next;
    _settingsFile?.write(next.toJson());
    notifyListeners();
  }

  bool hasApiKey(EmbeddingProviderId provider) =>
      (_apiKeys[provider] ?? '').isNotEmpty;

  String? apiKey(EmbeddingProviderId provider) => _apiKeys[provider];

  /// Last four characters only, for display.
  String? apiKeyHint(EmbeddingProviderId provider) {
    final key = _apiKeys[provider];
    if (key == null || key.length < 8) return key == null ? null : '••••';
    return '••••${key.substring(key.length - 4)}';
  }

  void setApiKey(EmbeddingProviderId provider, String? key) {
    final trimmed = key?.trim();
    if (trimmed == null || trimmed.isEmpty) {
      _apiKeys.remove(provider);
    } else {
      if (trimmed.length > 512 || trimmed.contains(RegExp(r'\s'))) {
        throw const FormatException('That does not look like an API key');
      }
      _apiKeys[provider] = trimmed;
    }
    _keysFile?.write(<String, Object?>{
      for (final entry in _apiKeys.entries) entry.key.name: entry.value,
    });
    notifyListeners();
  }
}
