import 'dart:convert';

import 'package:cliptown_app/history/clip_item.dart';
import 'package:cliptown_app/history/feed/clip_feed.dart';
import 'package:cliptown_app/history/feed/local_feed.dart';
import 'package:cliptown_app/history/storage/local_clip_database.dart';
import 'package:cliptown_app/settings/app_settings.dart';
import 'package:cliptown_app/src/clip_store.dart';
import 'package:cliptown_app/sync/cloud_sync.dart';
import 'package:cliptown_app/sync/cloud_sync_manager.dart';
import 'package:cliptown_app/sync/sync_crypto.dart';
import 'package:flutter_test/flutter_test.dart';

/// An in-memory stand-in for the cliptown-sync Worker (same protocol).
final class _FakeWorker {
  final Map<String, Map<String, Object?>> rows =
      <String, Map<String, Object?>>{};
  int seq = 0;
  int puts = 0;
  bool neonUp = true;

  Future<(int, Map<String, Object?>)> call(
    String method,
    Uri uri,
    Map<String, String> headers,
    Map<String, Object?>? body,
  ) async {
    if (!RegExp(
      r'^[0-9a-f]{64}$',
    ).hasMatch(headers['x-cliptown-owner'] ?? '')) {
      return (401, const <String, Object?>{});
    }
    switch ((method, uri.path)) {
      case ('PUT', '/v1/clips'):
        final receipts = <Map<String, Object?>>[];
        for (final item
            in (body!['items'] as List).cast<Map<String, Object?>>()) {
          final data = base64Decode(item['data'] as String);
          if (sha256Hex(data) != item['sha256']) {
            return (422, const <String, Object?>{});
          }
          final id = item['id'] as String;
          final existing = rows[id];
          if (existing == null || existing['sha256'] != item['sha256']) {
            puts += 1;
            rows[id] = <String, Object?>{...item, 'seq': ++seq, 'neon': neonUp};
          }
          receipts.add(<String, Object?>{
            'id': id,
            'sha256': item['sha256'],
            'd1': true,
            'neon': rows[id]!['neon'],
          });
        }
        return (200, <String, Object?>{'receipts': receipts});
      case ('GET', '/v1/clips'):
        final after = int.parse(uri.queryParameters['after']!);
        final page =
            rows.values.where((r) => (r['seq'] as int) > after).toList()
              ..sort((a, b) => (a['seq'] as int).compareTo(b['seq'] as int));
        return (
          200,
          <String, Object?>{
            'items': page,
            'cursor': page.isEmpty ? after : page.last['seq'],
            'more': false,
          },
        );
      case ('POST', '/v1/clips/verify'):
        return (
          200,
          <String, Object?>{
            'items': <Map<String, Object?>>[
              for (final item
                  in (body!['items'] as List).cast<Map<String, Object?>>())
                <String, Object?>{
                  'id': item['id'],
                  'd1': rows[item['id']]?['sha256'] == item['sha256'],
                  'neon':
                      rows[item['id']]?['sha256'] == item['sha256'] &&
                      rows[item['id']]!['neon'] == true,
                },
            ],
          },
        );
    }
    return (404, const <String, Object?>{});
  }
}

final class _Device {
  _Device(this.store, this.database, this.feed, this.sync);
  final ClipStore store;
  final LocalClipDatabase database;
  final LocalFeed feed;
  final CloudSync sync;

  static Future<_Device> create(_FakeWorker worker, String key) async {
    final database = LocalClipDatabase.memory();
    final store = ClipStore(repository: database);
    await store.initialize();
    final feed = LocalFeed(store, feed: ClipFeed(frame: Duration.zero));
    final sync = CloudSync(
      store: store,
      database: database,
      feed: feed,
      credentials: await SyncCredentials.derive(key),
      endpoint: Uri.parse('https://sync.test'),
      transport: worker.call,
    );
    feed.attach(const Stream<ClipSourceEvent>.empty());
    return _Device(store, database, feed, sync);
  }

  Future<void> dispose() async {
    await sync.dispose();
    await feed.dispose();
    store.dispose();
  }
}

void main() {
  test('derivation is stable and keys are validated', () async {
    final key = SyncCredentials.generateKey();
    final a = await SyncCredentials.derive(key);
    final b = await SyncCredentials.derive(key);
    expect(a.ownerId, b.ownerId);
    expect(a.ownerId, hasLength(64));
    expect(a.secret, hasLength(43));
    expect(
      a.ownerId,
      isNot(
        (await SyncCredentials.derive(SyncCredentials.generateKey())).ownerId,
      ),
    );
    expect(() => SyncCredentials.decodeKey('short'), throwsFormatException);
  });

  test('sealing is deterministic and tamper-evident', () async {
    final creds = await SyncCredentials.derive(SyncCredentials.generateKey());
    final clip = ClipItem(
      id: 'x1',
      kind: ClipKind.text,
      title: 't',
      text: 'secret text',
      createdAt: DateTime.utc(2026),
      lastUsedAt: DateTime.utc(2026),
    );
    final one = await creds.seal(clip);
    expect(await creds.seal(clip), one, reason: 'idempotent uploads');
    expect(
      utf8.decode(one, allowMalformed: true),
      isNot(contains('secret text')),
    );
    expect((await creds.open('x1', one)).text, 'secret text');
    final tampered = List<int>.of(one)..[20] ^= 1;
    expect(() => creds.open('x1', tampered), throwsA(anything));
    expect(
      () => creds.open('other-id', one),
      throwsA(anything),
      reason: 'id is bound',
    );
    final stranger = await SyncCredentials.derive(
      SyncCredentials.generateKey(),
    );
    expect(() => stranger.open('x1', one), throwsA(anything));
  });

  test(
    'push backs up with receipts; another device pulls; no ping-pong',
    () async {
      final worker = _FakeWorker();
      final key = SyncCredentials.generateKey();
      final a = await _Device.create(worker, key);
      final b = await _Device.create(worker, key);

      await a.store.addText('from mac A');
      await a.store.addText('second clip');
      await a.sync.syncOnce();
      expect(a.sync.status.value.lastError, isNull);
      expect(worker.rows, hasLength(2));
      expect(a.database.pendingUploads(CloudTarget.d1), isEmpty);
      expect(a.database.pendingUploads(CloudTarget.neon), isEmpty);
      expect(a.database.stats().backedUpToBoth, 2);

      await b.sync.syncOnce();
      await pumpEventQueue(times: 50);
      expect(
        b.store.clips.map((c) => c.text),
        containsAll(<String>['from mac A', 'second clip']),
      );

      final putsBefore = worker.puts;
      await b.sync.syncOnce();
      await a.sync.syncOnce();
      expect(
        worker.puts,
        putsBefore,
        reason: 'pulled clips are not re-uploaded as new versions',
      );

      await a.dispose();
      await b.dispose();
    },
  );

  test('without Neon, items are not counted as backed up to both', () async {
    final worker = _FakeWorker()..neonUp = false;
    final a = await _Device.create(worker, SyncCredentials.generateKey());
    await a.store.addText('only in d1');
    await a.sync.syncOnce();
    expect(a.database.pendingUploads(CloudTarget.d1), isEmpty);
    expect(a.database.pendingUploads(CloudTarget.neon), hasLength(1));
    expect(a.database.stats().backedUpToBoth, 0);
    await a.dispose();
  });

  test('failures are reported and back off', () async {
    Future<(int, Map<String, Object?>)> down(
      String m,
      Uri u,
      Map<String, String> h,
      Map<String, Object?>? b,
    ) async => (503, const <String, Object?>{});
    final database = LocalClipDatabase.memory();
    final store = ClipStore(repository: database);
    await store.initialize();
    await store.addText('x');
    final feed = LocalFeed(store, feed: ClipFeed(frame: Duration.zero));
    final sync = CloudSync(
      store: store,
      database: database,
      feed: feed,
      credentials: await SyncCredentials.derive(SyncCredentials.generateKey()),
      endpoint: Uri.parse('https://sync.test'),
      transport: down,
    );
    await sync.syncOnce();
    expect(sync.status.value.lastError, contains('503'));
    expect(database.pendingUploads(CloudTarget.d1), hasLength(1));
    await sync.dispose();
    await feed.dispose();
    store.dispose();
  });

  test('the manager runs sync only while backup is on with a key', () async {
    final worker = _FakeWorker();
    final database = LocalClipDatabase.memory();
    final store = ClipStore(repository: database);
    await store.initialize();
    await store.addText('backed up when enabled');
    final feed = LocalFeed(store, feed: ClipFeed(frame: Duration.zero));
    final settings = SettingsRepository.memory();
    final manager = CloudSyncManager(
      settings: settings,
      store: store,
      database: database,
      feed: feed,
      transport: worker.call,
    )..start();

    Future<void> until(bool Function() done) async {
      for (var i = 0; i < 200 && !done(); i++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      expect(done(), isTrue);
    }

    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(worker.rows, isEmpty, reason: 'off by default');
    expect(manager.status.value.enabled, isFalse);

    // Enabled without a key: still off (Settings generates one first).
    settings.update(settings.settings.copyWith(cloudBackupEnabled: true));
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(worker.rows, isEmpty);

    settings.setSyncKey(SyncCredentials.generateKey());
    await until(() => worker.rows.length == 1);
    await until(() => manager.status.value.lastSuccess != null);
    expect(database.pendingUploads(CloudTarget.d1), isEmpty);

    settings.update(settings.settings.copyWith(cloudBackupEnabled: false));
    await until(() => !manager.status.value.enabled);
    await store.addText('local only now');
    manager.syncNow();
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(worker.rows, hasLength(1), reason: 'stopped when turned off');

    await manager.dispose();
    await feed.dispose();
    store.dispose();
  });
}
