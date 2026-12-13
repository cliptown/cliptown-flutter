import '../history/storage/local_clip_database.dart';
import '../sync/cloud_sync_manager.dart';
import 'app_settings.dart';

/// What the Settings page needs from the running app.
final class SettingsServices {
  SettingsServices({
    SettingsRepository? settings,
    this.storageStats,
    this.retryLegacyImport,
    this.cloudSync,
  }) : settings = settings ?? SettingsRepository.memory();

  final SettingsRepository settings;
  final LocalStorageStats? Function()? storageStats;

  /// Retries the one-time import of old encrypted history; returns an error
  /// message, or null on success.
  final Future<String?> Function()? retryLegacyImport;

  /// Background cloud backup (D1 + Neon); null without local storage.
  final CloudSyncManager? cloudSync;
}
