import 'package:cliptown_app/cliptown_app.dart';
import 'package:cliptown_app/history/feed/local_feed.dart';
import 'package:cliptown_app/history/embeddings/embedding_provider.dart';
import 'package:cliptown_app/history/storage/local_clip_database.dart';
import 'package:cliptown_app/settings/app_settings.dart';
import 'package:cliptown_app/settings/settings_services.dart';
import 'package:cliptown_app/src/clip_store.dart';
import 'package:cliptown_app/sync/cloud_sync_manager.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'test_support.dart';

void main() {
  Future<void> desktop(WidgetTester tester) async {
    tester.view.physicalSize = const Size(1200, 1400);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
  }

  testWidgets('Settings button (bottom left) opens Settings', (tester) async {
    await desktop(tester);
    final store = await createDemoStore();
    await tester.pumpWidget(ClipTownApp(store: store));
    await tester.pumpAndSettle();

    final settings = tester.getCenter(find.byKey(const Key('open-settings')));
    final newClip = tester.getCenter(find.byKey(const Key('add-manual-clip')));
    expect(settings.dx, lessThan(newClip.dx), reason: 'opposite New clip');
    expect((settings.dy - newClip.dy).abs(), lessThan(1));

    await tester.tap(find.byKey(const Key('open-settings')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('settings-page')), findsOneWidget);
    expect(find.byKey(const Key('settings-capture-toggle')), findsOneWidget);
    expect(find.byKey(const Key('settings-history-limit')), findsOneWidget);
    expect(find.byKey(const Key('settings-provider')), findsOneWidget);
  });

  testWidgets('Settings button keeps an icon on a phone-width window', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final store = await createDemoStore();
    await tester.pumpWidget(ClipTownApp(store: store));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.byKey(const Key('open-settings')), findsOneWidget);
    expect(
      find.descendant(
        of: find.byKey(const Key('open-settings')),
        matching: find.text('Settings'),
      ),
      findsNothing,
    );
  });

  testWidgets('saving history limits applies them to the store and settings', (
    tester,
  ) async {
    await desktop(tester);
    final store = await createDemoStore();
    final services = SettingsServices();
    await tester.pumpWidget(
      ClipTownApp(store: store, settingsServices: services),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('open-settings')));
    await tester.pumpAndSettle();

    await tester.enterText(
      find.byKey(const Key('settings-history-limit')),
      '50',
    );
    await tester.enterText(find.byKey(const Key('settings-storage-gb')), '1.5');
    await tester.tap(find.byKey(const Key('settings-save-history')));
    await tester.pumpAndSettle();

    expect(store.policy.maxHistoryItems, 50);
    expect(store.maxStorageBytes, 1500000000);
    expect(services.settings.settings.maxHistoryItems, 50);
    expect(services.settings.settings.maxStorageBytes, 1500000000);

    await tester.enterText(
      find.byKey(const Key('settings-history-limit')),
      '0',
    );
    await tester.tap(find.byKey(const Key('settings-save-history')));
    await tester.pumpAndSettle();
    expect(find.text('Keep between 1 and 100,000 items.'), findsOneWidget);
    expect(store.policy.maxHistoryItems, 50);
  });

  testWidgets('an API key is stored but never shown back in full', (
    tester,
  ) async {
    await desktop(tester);
    final store = await createDemoStore();
    final repository = SettingsRepository.memory();
    repository.update(
      repository.settings.copyWith(
        embeddingProvider: EmbeddingProviderId.openai,
      ),
    );
    await tester.pumpWidget(
      ClipTownApp(
        store: store,
        settingsServices: SettingsServices(settings: repository),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('open-settings')));
    await tester.pumpAndSettle();

    const key = 'sk-test-EXAMPLE-0000000000001234';
    await tester.enterText(find.byKey(const Key('settings-api-key')), key);
    await tester.tap(find.byKey(const Key('settings-save-provider')));
    await tester.pumpAndSettle();

    expect(repository.apiKey(EmbeddingProviderId.openai), key);
    expect(find.textContaining(key), findsNothing);
    final field = tester.widget<TextField>(
      find.byKey(const Key('settings-api-key')),
    );
    expect(field.controller!.text, isEmpty, reason: 'cleared after saving');
    expect(field.obscureText, isTrue);
  });

  testWidgets('a provider URL must be https (or localhost)', (tester) async {
    await desktop(tester);
    final store = await createDemoStore();
    final repository = SettingsRepository.memory();
    repository.update(
      repository.settings.copyWith(
        embeddingProvider: EmbeddingProviderId.custom,
      ),
    );
    await tester.pumpWidget(
      ClipTownApp(
        store: store,
        settingsServices: SettingsServices(settings: repository),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('open-settings')));
    await tester.pumpAndSettle();

    await tester.enterText(
      find.byKey(const Key('settings-base-url')),
      'http://example.com/v1',
    );
    await tester.tap(find.byKey(const Key('settings-save-provider')));
    await tester.pumpAndSettle();
    expect(
      find.text('Use an https:// URL (or http://localhost).'),
      findsOneWidget,
    );
    expect(repository.settings.embeddingBaseUrl, isNull);
  });

  testWidgets('turning on cloud backup creates a sync key, shown masked', (
    tester,
  ) async {
    await desktop(tester);
    final database = LocalClipDatabase.memory();
    final store = ClipStore(repository: database);
    await tester.runAsync(store.initialize);
    final feed = LocalFeed(store);
    final repository = SettingsRepository.memory();
    final manager = CloudSyncManager(
      settings: repository,
      store: store,
      database: database,
      feed: feed,
      transport: (method, uri, headers, body) async =>
          (503, const <String, Object?>{}),
    )..start();
    await tester.pumpWidget(
      ClipTownApp(
        store: store,
        settingsServices: SettingsServices(
          settings: repository,
          cloudSync: manager,
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('open-settings')));
    await tester.pumpAndSettle();

    expect(repository.syncKey, isNull);
    await tester.scrollUntilVisible(
      find.byKey(const Key('settings-cloud-toggle')),
      200,
      scrollable: find.byType(Scrollable).last,
    );
    await tester.tap(find.byKey(const Key('settings-cloud-toggle')));
    await tester.pump();

    final key = repository.syncKey;
    expect(key, isNotNull);
    expect(key, hasLength(43));
    expect(repository.settings.cloudBackupEnabled, isTrue);
    expect(find.textContaining(key!), findsNothing, reason: 'masked');
    expect(find.text('••••••••${key.substring(39)}'), findsOneWidget);

    await tester.runAsync(() async {
      await manager.dispose();
      await feed.dispose();
    });
    await tester.pumpWidget(const SizedBox());
    store.dispose();
  });
}
