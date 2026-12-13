import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:rxdart/rxdart.dart';

import '../history/clip_item.dart';
import '../history/feed/clip_feed.dart';
import '../history/feed/local_feed.dart';
import '../history/storage/local_clip_database.dart';
import '../src/clip_store.dart';
import 'sync_crypto.dart';

/// Default endpoint (the dev deployment of cliptown-infra's cliptown-sync).
const String defaultSyncEndpoint =
    'https://cliptown-sync-dev.alexander-d-mills.workers.dev';

/// One HTTP exchange; injectable for tests.
typedef SyncTransport =
    Future<(int status, Map<String, Object?> body)> Function(
      String method,
      Uri uri,
      Map<String, String> headers,
      Map<String, Object?>? body,
    );

Future<(int, Map<String, Object?>)> httpSyncTransport(
  String method,
  Uri uri,
  Map<String, String> headers,
  Map<String, Object?>? body,
) async {
  final client = HttpClient()..connectionTimeout = const Duration(seconds: 15);
  try {
    final request = await client.openUrl(method, uri);
    headers.forEach(request.headers.set);
    if (body != null) {
      request.headers.contentType = ContentType.json;
      request.add(utf8.encode(jsonEncode(body)));
    }
    final response = await request.close().timeout(const Duration(minutes: 2));
    final text = await utf8.decodeStream(response);
    final decoded = text.isEmpty ? null : jsonDecode(text);
    return (
      response.statusCode,
      decoded is Map<String, Object?> ? decoded : const <String, Object?>{},
    );
  } finally {
    client.close(force: true);
  }
}

final class SyncException implements Exception {
  const SyncException(this.message, {this.status});
  final String message;
  final int? status;
  @override
  String toString() => message;
}

/// Progress, for the Settings page.
@immutable
final class CloudSyncStatus {
  const CloudSyncStatus({
    this.enabled = false,
    this.running = false,
    this.lastSuccess,
    this.lastError,
    this.uploaded = 0,
    this.pulled = 0,
  });

  final bool enabled;
  final bool running;
  final DateTime? lastSuccess;
  final String? lastError;
  final int uploaded;
  final int pulled;

  CloudSyncStatus copyWith({
    bool? enabled,
    bool? running,
    DateTime? lastSuccess,
    String? lastError,
    bool clearError = false,
    int? uploaded,
    int? pulled,
  }) => CloudSyncStatus(
    enabled: enabled ?? this.enabled,
    running: running ?? this.running,
    lastSuccess: lastSuccess ?? this.lastSuccess,
    lastError: clearError ? null : lastError ?? this.lastError,
    uploaded: uploaded ?? this.uploaded,
    pulled: pulled ?? this.pulled,
  );
}

/// The background sync job (items 3 and 4):
///
///   memory ─► SQLite      ClipStore persists every change (already).
///   SQLite ─► D1 + Neon   push: clips without both receipts are encrypted,
///                         uploaded, and receipts recorded once the Worker has
///                         read back and re-hashed them from each store.
///   D1 ─► Neon            the Worker's cron re-archives anything Neon lacks.
///   D1 ─► feed ─► SQLite  pull: other devices' clips enter the RxDart feed
///                         (origin d1) and are ingested in place.
///
/// Triggers are merged with RxDart and run through `exhaustMap`, so passes
/// never overlap; failures back off exponentially (30 s .. 15 min). Memory is
/// bounded: one clip is loaded and encrypted at a time, batches ≤ 8 MiB.
final class CloudSync {
  CloudSync({
    required this.store,
    required this.database,
    required this.feed,
    required this.credentials,
    required this.endpoint,
    SyncTransport? transport,
    DateTime Function()? clock,
    this.interval = const Duration(minutes: 1),
  }) : _transport = transport ?? httpSyncTransport,
       _clock = clock ?? DateTime.now {
    // Pulled clips enter the feed as origin d1 (attached up front, so a
    // manual pass before start() is not lost).
    feed.attach(_remote.stream);
  }

  final ClipStore store;
  final LocalClipDatabase database;
  final LocalFeed feed;
  final SyncCredentials credentials;
  final Uri endpoint;
  final Duration interval;
  final SyncTransport _transport;
  final DateTime Function() _clock;

  static const int maxBatchBytes = 8 << 20;
  static const int maxBatchItems = 50;
  static const String cursorKey = 'sync_pull_cursor';

  final BehaviorSubject<CloudSyncStatus> _status =
      BehaviorSubject<CloudSyncStatus>.seeded(
        const CloudSyncStatus(enabled: true),
      );
  final PublishSubject<void> _kick = PublishSubject<void>();
  final PublishSubject<ClipSourceEvent> _remote =
      PublishSubject<ClipSourceEvent>();
  StreamSubscription<void>? _loop;
  DateTime _notBefore = DateTime.fromMillisecondsSinceEpoch(0);
  int _failures = 0;

  ValueStream<CloudSyncStatus> get status => _status.stream;

  void start() {
    if (_loop != null) return;
    final triggers = Rx.merge<void>(<Stream<void>>[
      Stream<void>.value(null),
      Stream<void>.periodic(interval),
      // Local changes: push soon after a burst of captures settles.
      store.localEvents
          .where((e) => e is ClipSourceUpsert)
          .debounceTime(const Duration(seconds: 5))
          .map((_) {}),
      _kick.stream,
    ]);
    _loop = triggers
        .where((_) => !_clock().isBefore(_notBefore))
        .exhaustMap((_) => Stream<void>.fromFuture(syncOnce()))
        .listen((_) {});
  }

  /// Runs a pass now (e.g. "Sync now" in Settings).
  void kick() {
    _notBefore = DateTime.fromMillisecondsSinceEpoch(0);
    _kick.add(null);
  }

  /// One push + pull pass. Never throws; records errors in [status].
  Future<void> syncOnce() async {
    _status.add(_status.value.copyWith(running: true));
    try {
      final uploaded = await _push();
      final pulled = await _pull();
      _failures = 0;
      _status.add(
        _status.value.copyWith(
          running: false,
          lastSuccess: _clock(),
          clearError: true,
          uploaded: _status.value.uploaded + uploaded,
          pulled: _status.value.pulled + pulled,
        ),
      );
    } on Object catch (error) {
      _failures += 1;
      final seconds = min(900, 30 * pow(2, _failures - 1).toInt());
      _notBefore = _clock().add(Duration(seconds: seconds));
      _status.add(
        _status.value.copyWith(
          running: false,
          lastError: error is SyncException
              ? error.message
              : 'Cloud backup is unreachable; retrying in ${seconds}s',
        ),
      );
    }
  }

  Future<Map<String, Object?>> _call(
    String method,
    String path, {
    Map<String, Object?>? body,
    Map<String, String>? query,
  }) async {
    final uri = endpoint.replace(path: path, queryParameters: query);
    final (status, response) = await _transport(
      method,
      uri,
      credentials.headers,
      body,
    );
    if (status == 401) {
      throw const SyncException(
        'Cloud backup rejected this sync key',
        status: 401,
      );
    }
    if (status == 507) {
      throw const SyncException('Cloud backup is full (2 GB)', status: 507);
    }
    if (status < 200 || status >= 300) {
      throw SyncException('Cloud backup error ($status)', status: status);
    }
    return response;
  }

  /// SQLite -> Worker (D1 + Neon). Returns clips newly backed up.
  Future<int> _push() async {
    var done = 0;
    // Anything missing either receipt; D1's list covers most, Neon's the rest.
    final pending = <String, String>{
      for (final (id, sha) in database.pendingUploads(
        CloudTarget.d1,
        limit: 200,
      ))
        id: sha,
      for (final (id, sha) in database.pendingUploads(
        CloudTarget.neon,
        limit: 200,
      ))
        id: sha,
    };
    final ids = pending.keys.toList();
    var index = 0;
    while (index < ids.length) {
      final batch = <Map<String, Object?>>[];
      final contentShaById = <String, String>{};
      var bytes = 0;
      while (index < ids.length && batch.length < maxBatchItems) {
        final clip = await database.findById(ids[index]);
        if (clip == null) {
          index += 1;
          continue;
        }
        final sealed = await credentials.seal(clip);
        if (batch.isNotEmpty && bytes + sealed.length > maxBatchBytes) break;
        index += 1;
        if (sealed.length > 12 << 20) {
          continue; // over the Worker's per-clip cap
        }
        bytes += sealed.length;
        contentShaById[clip.id] = clipContentSha256(clip);
        batch.add(<String, Object?>{
          'id': clip.id,
          'sha256': sha256Hex(sealed),
          'data': base64Encode(sealed),
          'created_at': clip.createdAt.millisecondsSinceEpoch,
        });
      }
      if (batch.isEmpty) continue;
      final response = await _call(
        'PUT',
        '/v1/clips',
        body: <String, Object?>{'items': batch},
      );
      final now = _clock().toUtc();
      for (final receipt
          in (response['receipts'] as List<Object?>? ?? const <Object?>[])
              .whereType<Map<String, Object?>>()) {
        final id = receipt['id'] as String?;
        final contentSha = id == null ? null : contentShaById[id];
        if (contentSha == null) continue;
        // Bound to the content uploaded: ignored if the clip changed since.
        if (receipt['d1'] == true) {
          database.recordCloudReceipt(id!, CloudTarget.d1, contentSha, now);
        }
        if (receipt['neon'] == true) {
          database.recordCloudReceipt(id!, CloudTarget.neon, contentSha, now);
        }
        if (receipt['d1'] == true && receipt['neon'] == true) done += 1;
      }
    }
    return done;
  }

  /// Worker (D1) -> feed -> SQLite. Returns clips received.
  Future<int> _pull() async {
    var received = 0;
    var cursor = int.tryParse(database.meta(cursorKey) ?? '') ?? 0;
    for (var page = 0; page < 20; page++) {
      final response = await _call(
        'GET',
        '/v1/clips',
        query: <String, String>{'after': '$cursor', 'limit': '100'},
      );
      final items = (response['items'] as List<Object?>? ?? const <Object?>[])
          .whereType<Map<String, Object?>>()
          .toList();
      final clips = <ClipItem>[];
      final removed = <String>{};
      final shas = <String, String>{};
      for (final item in items) {
        final id = item['id'] as String?;
        if (id == null) continue;
        if (item['deleted'] == true) {
          removed.add(id);
          continue;
        }
        try {
          final envelope = base64Decode(item['data'] as String);
          if (sha256Hex(envelope) != item['sha256']) continue;
          clips.add(await credentials.open(id, envelope));
          shas[id] = item['sha256'] as String;
        } on Object {
          // Not decryptable with this key (or corrupt): skip, never ingest.
        }
      }
      if (clips.isNotEmpty) {
        _remote.add(ClipSourceUpsert(ClipOrigin.d1, clips));
        received += clips.length;
        await _recordPulledReceipts(clips, shas);
      }
      if (removed.isNotEmpty) {
        _remote.add(ClipSourceRemove(ClipOrigin.d1, removed));
      }
      final next = (response['cursor'] as num?)?.toInt() ?? cursor;
      if (next <= cursor) break;
      cursor = next;
      database.setMeta(cursorKey, '$cursor');
      if (response['more'] != true) break;
    }
    return received;
  }

  /// A clip pulled from D1 is held there by construction; Neon is checked.
  /// Without this, every pulled clip would be uploaded straight back.
  Future<void> _recordPulledReceipts(
    List<ClipItem> clips,
    Map<String, String> ciphertextShas,
  ) async {
    // Let the feed ingest them first (its batch window is 16 ms).
    // If ingestion has not landed yet the receipt update matches no row; the
    // next pass then re-uploads identical ciphertext, a server-side no-op.
    await Future<void>.delayed(const Duration(milliseconds: 300));
    final verify = await _call(
      'POST',
      '/v1/clips/verify',
      body: <String, Object?>{
        'items': <Map<String, Object?>>[
          for (final clip in clips)
            <String, Object?>{'id': clip.id, 'sha256': ciphertextShas[clip.id]},
        ],
      },
    );
    final now = _clock().toUtc();
    final byId = <String, ClipItem>{for (final clip in clips) clip.id: clip};
    for (final row
        in (verify['items'] as List<Object?>? ?? const <Object?>[])
            .whereType<Map<String, Object?>>()) {
      final clip = byId[row['id']];
      if (clip == null) continue;
      final contentSha = clipContentSha256(clip);
      if (row['d1'] == true) {
        database.recordCloudReceipt(clip.id, CloudTarget.d1, contentSha, now);
      }
      if (row['neon'] == true) {
        database.recordCloudReceipt(clip.id, CloudTarget.neon, contentSha, now);
      }
    }
  }

  Future<void> dispose() async {
    await _loop?.cancel();
    _loop = null;
    await _kick.close();
    await _remote.close();
    await _status.close();
  }
}
