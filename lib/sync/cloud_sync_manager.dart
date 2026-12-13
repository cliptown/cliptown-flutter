import 'dart:async';

import 'package:rxdart/rxdart.dart';

import '../history/feed/local_feed.dart';
import '../history/storage/local_clip_database.dart';
import '../settings/app_settings.dart';
import '../src/clip_store.dart';
import 'cloud_sync.dart';
import 'sync_crypto.dart';

/// Runs the background [CloudSync] job while cloud backup is on and a sync key
/// exists, and restarts it when the key or endpoint changes. SQLite stays the
/// source of truth; the worker writes D1 first and archives to Neon, and pulled
/// clips flow back through the feed into SQLite and memory.
final class CloudSyncManager {
  CloudSyncManager({
    required this.settings,
    required this.store,
    required this.database,
    required this.feed,
    this.transport,
    this.interval = const Duration(minutes: 1),
  });

  final SettingsRepository settings;
  final ClipStore store;
  final LocalClipDatabase database;
  final LocalFeed feed;
  final SyncTransport? transport;
  final Duration interval;

  final BehaviorSubject<CloudSyncStatus> _status =
      BehaviorSubject<CloudSyncStatus>.seeded(const CloudSyncStatus());
  CloudSync? _sync;
  StreamSubscription<CloudSyncStatus>? _statusSubscription;
  String? _activeConfig;
  Future<void> _pending = Future<void>.value();
  bool _disposed = false;

  ValueStream<CloudSyncStatus> get status => _status.stream;

  void start() {
    settings.addListener(_onSettings);
    _onSettings();
  }

  /// "Sync now": no-op while backup is off.
  void syncNow() => _sync?.kick();

  void _onSettings() {
    if (_disposed) return;
    final s = settings.settings;
    final key = settings.syncKey;
    final endpoint = s.cloudEndpoint ?? defaultSyncEndpoint;
    final config = s.cloudBackupEnabled && key != null
        ? '$endpoint\n$key'
        : null;
    if (config == _activeConfig) return;
    _activeConfig = config;
    _pending = _pending.then((_) => _apply(config, key, endpoint));
  }

  Future<void> _apply(String? config, String? key, String endpoint) async {
    await _stop();
    if (config == null || key == null || _disposed) {
      if (!_disposed) _status.add(const CloudSyncStatus());
      return;
    }
    try {
      final credentials = await SyncCredentials.derive(key);
      if (_disposed || config != _activeConfig) return;
      final sync = CloudSync(
        store: store,
        database: database,
        feed: feed,
        credentials: credentials,
        endpoint: Uri.parse(endpoint),
        transport: transport,
        interval: interval,
      );
      _sync = sync;
      _statusSubscription = sync.status.listen(_status.add);
      sync.start();
    } on FormatException catch (error) {
      _status.add(CloudSyncStatus(enabled: true, lastError: error.message));
    }
  }

  Future<void> _stop() async {
    await _statusSubscription?.cancel();
    _statusSubscription = null;
    final sync = _sync;
    _sync = null;
    await sync?.dispose();
  }

  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    settings.removeListener(_onSettings);
    await _pending;
    await _stop();
    await _status.close();
  }
}
