import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart' show setEquals;
import 'package:flutter/material.dart';

import '../clipboard/clipboard_controller.dart';
import '../clipboard/clipboard_service.dart';
import '../cliptown_app.dart';
import '../desktop/desktop_lifecycle_host.dart';
import '../desktop/launch_at_login.dart';
import '../desktop/linux_desktop_entry.dart';
import '../history/clip_item.dart';
import '../history/clip_repository.dart';
import '../history/text_dedupe_worker.dart';
import '../history/feed/local_feed.dart';
import '../quick_paste/quick_paste_controller.dart';
import '../quick_paste/quick_paste_panel.dart';
import '../history/storage/local_clip_database.dart';
import '../history/storage/legacy_import_runner.dart';
import '../history/minilm_semantic_clip_repository.dart';
import '../src/clip_store.dart';
import 'memory_guard.dart';
import '../history/capture_policy.dart';
import '../history/embeddings/embedding_coordinator.dart';
import '../history/storage/legacy_vault_import.dart';
import '../settings/app_settings.dart';
import '../settings/settings_services.dart';
import '../sync/cloud_sync_manager.dart';
import '../state/app_state_machine.dart';

typedef ClipTownStartup = Future<ClipTownStartupResources> Function();

final class ClipTownStartupResources {
  const ClipTownStartupResources({
    required this.store,
    required this.stateMachine,
    required this.runtimeKind,
    required this.clipboardController,
    required this.desktopLifecycleHost,
    required this.desktopBackgroundEnabled,
    required this.desktopHotKeyEnabled,
    this.textDedupeWorker,
    this.memoryGuard,
    this.settingsServices,
    this.embeddingCoordinator,
    this.localFeed,
    this.quickPaste,
  });

  /// The ⌃⇧V quick-paste panel and one-time surprise (items 5 and 6).
  final QuickPasteController? quickPaste;

  /// Merges local history with remote sources (Bluetooth, D1, Neon) via
  /// RxDart and ingests what only exists remotely.
  final LocalFeed? localFeed;

  /// Settings storage and hooks for the Settings page (item 12).
  final SettingsServices? settingsServices;

  /// Bring-your-own-key semantic indexing (item 2).
  final EmbeddingCoordinator? embeddingCoordinator;

  /// Keeps resident memory under the 0.8 GB budget.
  final MemoryGuard? memoryGuard;

  final ClipStore store;
  final AppStateMachine stateMachine;
  final AppRuntimeKind runtimeKind;
  final ClipboardController clipboardController;
  final DesktopLifecycleHost? desktopLifecycleHost;
  final bool desktopBackgroundEnabled;
  final bool desktopHotKeyEnabled;

  /// Background verbatim-text de-duplication (see TextDedupeWorker).
  final TextDedupeWorker? textDedupeWorker;

  void disposeFlutterOwned() {
    unawaited(settingsServices?.cloudSync?.dispose());
    quickPaste?.dispose();
    unawaited(localFeed?.dispose());
    memoryGuard?.dispose();
    embeddingCoordinator?.dispose();
    unawaited(textDedupeWorker?.dispose());
    clipboardController.dispose();
    store.dispose();
  }

  Future<void> disposeAll() async {
    await settingsServices?.cloudSync?.dispose();
    quickPaste?.dispose();
    await localFeed?.dispose();
    memoryGuard?.dispose();
    embeddingCoordinator?.dispose();
    await textDedupeWorker?.dispose();
    clipboardController.dispose();
    stateMachine.dispose();
    store.dispose();
    await desktopLifecycleHost?.dispose();
  }
}

Future<ClipTownStartupResources> bootstrapClipTownRuntime({
  List<String> arguments = const <String>[],
}) async {
  final isDesktop = Platform.isMacOS || Platform.isWindows || Platform.isLinux;
  ClipRepository repository;
  LocalClipDatabase? localDatabase;
  String? historyDirectory;
  try {
    historyDirectory = await clipTownDataDirectory();
    // Plain local SQLite (no Keychain): opening history never prompts for
    // a password and cannot be "locked" (item 10).
    localDatabase = LocalClipDatabase(
      '$historyDirectory${Platform.pathSeparator}$localClipDatabaseFileName',
    );
    localDatabase.database;
    repository = localDatabase;
  } on Object {
    repository = const _UnavailableClipRepository();
  }
  if (isDesktop && repository is LocalClipDatabase) {
    // Optional on-device semantic search: if it cannot start, history and
    // capture still work (never a reason to turn capture off).
    try {
      repository = await createPlatformMiniLmRepository(repository);
    } on Object {
      // Keep plain local history.
    }
  }

  // Persisted settings (item 12) are applied before history loads, so the
  // item limit and capture choice hold from the first frame.
  final settings = historyDirectory == null
      ? SettingsRepository.memory()
      : SettingsRepository(directory: historyDirectory);
  final saved = settings.settings;
  final store = ClipStore(
    repository: repository,
    policy: CapturePolicy(
      captureEnabled: saved.captureEnabled,
      captureLikelySensitive: saved.captureLikelySensitive,
      ignoredApplications: saved.ignoredApplications,
      maxHistoryItems: saved.maxHistoryItems,
    ),
  );
  AppStateMachine? stateMachine;
  ClipboardController? clipboardController;
  DesktopLifecycleHost? desktopLifecycleHost;
  try {
    await store.initialize();
    if (!store.vaultLocked) {
      await store.setMaxStorageBytes(saved.maxStorageBytes);
    }
    // Choices made from the tray or the privacy dialog persist too.
    store.addListener(() => _persistStorePolicy(store, settings));

    final runtime = isDesktop ? AppRuntimeKind.desktop : AppRuntimeKind.mobile;
    stateMachine = store.vaultLocked
        ? AppStateMachine.vaultUnavailable(runtime)
        : AppStateMachine.localReady(
            runtime,
            captureRequested: store.captureEnabled,
          );

    var desktopBackgroundEnabled = false;
    var desktopHotKeyEnabled = false;
    if (isDesktop) {
      unawaited(registerLinuxDesktopEntryForCurrentProcess());
      final candidate = DesktopLifecycleHost(
        stateMachine: stateMachine,
        startHidden: await launchedAtLogin(arguments),
      );
      try {
        desktopBackgroundEnabled = await candidate.initialize();
        desktopHotKeyEnabled = candidate.hotKeyReady;
        desktopLifecycleHost = candidate;
      } on Object {
        await candidate.dispose();
      }
    }

    clipboardController = ClipboardController(
      store: store,
      service: SystemClipClipboardService(),
      automaticCaptureSupported: isDesktop,
      stateMachine: stateMachine,
    );
    await clipboardController.initialize();
    final textDedupeWorker = TextDedupeWorker(store)..start();
    final memoryGuard = MemoryGuard(store: store)..start();
    final localFeed = LocalFeed(store);
    final host = desktopLifecycleHost;
    final quickPaste = host == null
        ? null
        : QuickPasteController(
            store: store,
            copy: clipboardController.copy,
            panel: platformQuickPastePanel(),
          );
    if (host != null && quickPaste != null) {
      // Item 6: a clip that just arrived from another machine makes the next
      // ordinary paste open the panel, once.
      localFeed.ingested.listen(quickPaste.noteArrivals);
      await host.attachQuickPaste(quickPaste);
    }
    final semantic = repository;
    final embeddingCoordinator =
        localDatabase != null && semantic is MiniLmSemanticClipRepository
        ? EmbeddingCoordinator(
            settings: settings,
            database: localDatabase,
            semantic: semantic,
          )
        : null;
    final database = localDatabase;
    final directory = historyDirectory;
    final cloudSync = database == null
        ? null
        : (CloudSyncManager(
            settings: settings,
            store: store,
            database: database,
            feed: localFeed,
          )..start());
    final settingsServices = SettingsServices(
      settings: settings,
      cloudSync: cloudSync,
      storageStats: database?.stats,
      retryLegacyImport: database == null || directory == null
          ? null
          : () async {
              final result = await importLegacyHistoryInBackground(
                store: store,
                database: database,
                directory: directory,
                delay: Duration.zero,
                force: true,
              );
              return result.status == LegacyImportStatus.imported ||
                      result.status == LegacyImportStatus.none
                  ? null
                  : result.userMessage;
            },
    );
    if (localDatabase != null &&
        historyDirectory != null &&
        !store.vaultLocked) {
      unawaited(
        importLegacyHistoryInBackground(
          store: store,
          database: localDatabase,
          directory: historyDirectory,
        ),
      );
    }

    return ClipTownStartupResources(
      localFeed: localFeed,
      quickPaste: quickPaste,
      textDedupeWorker: textDedupeWorker,
      memoryGuard: memoryGuard,
      settingsServices: settingsServices,
      embeddingCoordinator: embeddingCoordinator,
      store: store,
      stateMachine: stateMachine,
      runtimeKind: runtime,
      clipboardController: clipboardController,
      desktopLifecycleHost: desktopLifecycleHost,
      desktopBackgroundEnabled: desktopBackgroundEnabled,
      desktopHotKeyEnabled: desktopHotKeyEnabled,
    );
  } catch (_) {
    clipboardController?.dispose();
    stateMachine?.dispose();
    store.dispose();
    await desktopLifecycleHost?.dispose();
    rethrow;
  }
}

class ClipTownBootstrapApp extends StatefulWidget {
  const ClipTownBootstrapApp({
    super.key,
    this.startup,
    this.arguments = const <String>[],
    this.startupTimeout = const Duration(seconds: 15),
  });

  final ClipTownStartup? startup;
  final List<String> arguments;
  final Duration startupTimeout;

  @override
  State<ClipTownBootstrapApp> createState() => _ClipTownBootstrapAppState();
}

enum _StartupPhase { starting, ready, failed }

class _ClipTownBootstrapAppState extends State<ClipTownBootstrapApp> {
  _StartupPhase _phase = _StartupPhase.starting;
  ClipTownStartupResources? _resources;
  String? _failureMessage;
  int _attempt = 0;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) unawaited(_start());
    });
  }

  Future<void> _start() async {
    final attempt = ++_attempt;
    if (mounted) {
      setState(() {
        _phase = _StartupPhase.starting;
        _failureMessage = null;
      });
    }

    final source =
        widget.startup?.call() ??
        bootstrapClipTownRuntime(arguments: widget.arguments);
    try {
      final resources = await source.timeout(widget.startupTimeout);
      _accept(resources, attempt);
    } on TimeoutException {
      _fail(
        attempt,
        'ClipTown is still opening your local history. It continues on its own.',
      );
      unawaited(_acceptLateCompletion(source, attempt));
    } catch (_) {
      _fail(
        attempt,
        'ClipTown could not open its local history. Clipboard capture remains off.',
      );
    }
  }

  Future<void> _acceptLateCompletion(
    Future<ClipTownStartupResources> source,
    int attempt,
  ) async {
    try {
      final resources = await source;
      _accept(resources, attempt);
    } catch (_) {
      // The bounded failure state remains visible and retryable.
    }
  }

  void _accept(ClipTownStartupResources resources, int attempt) {
    if (!mounted || attempt != _attempt) {
      unawaited(resources.disposeAll());
      return;
    }
    _resources?.disposeFlutterOwned();
    setState(() {
      _resources = resources;
      _phase = _StartupPhase.ready;
      _failureMessage = null;
    });
  }

  void _fail(int attempt, String message) {
    if (!mounted || attempt != _attempt) return;
    setState(() {
      _phase = _StartupPhase.failed;
      _failureMessage = message;
    });
  }

  @override
  void dispose() {
    _attempt += 1;
    _resources?.disposeFlutterOwned();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final resources = _resources;
    if (_phase == _StartupPhase.ready && resources != null) {
      return ClipTownApp(
        store: resources.store,
        stateMachine: resources.stateMachine,
        runtimeKind: resources.runtimeKind,
        disposeStateMachine: true,
        clipboardController: resources.clipboardController,
        desktopLifecycleHost: resources.desktopLifecycleHost,
        desktopBackgroundEnabled: resources.desktopBackgroundEnabled,
        desktopHotKeyEnabled: resources.desktopHotKeyEnabled,
        settingsServices: resources.settingsServices,
        quickPaste: resources.quickPaste,
      );
    }
    return _StartupSurface(
      failed: _phase == _StartupPhase.failed,
      message: _failureMessage,
      onRetry: _start,
    );
  }
}

class _StartupSurface extends StatelessWidget {
  const _StartupSurface({
    required this.failed,
    required this.message,
    required this.onRetry,
  });

  final bool failed;
  final String? message;
  final Future<void> Function() onRetry;

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'ClipTown',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        colorScheme: ColorScheme.fromSeed(
          seedColor: const Color(0xff42d3ff),
          brightness: Brightness.dark,
        ),
        scaffoldBackgroundColor: const Color(0xff030914),
        useMaterial3: true,
      ),
      home: Scaffold(
        body: SafeArea(
          child: Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 480),
              child: Padding(
                padding: const EdgeInsets.all(28),
                child: Column(
                  key: const ValueKey('cliptown-startup-surface'),
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    const Icon(Icons.content_paste_go_outlined, size: 68),
                    const SizedBox(height: 18),
                    Text(
                      'ClipTown',
                      style: Theme.of(context).textTheme.headlineMedium,
                    ),
                    const SizedBox(height: 10),
                    Text(
                      failed
                          ? message ?? 'Encrypted startup failed safely.'
                          : 'Opening your encrypted clipboard vault…',
                      key: ValueKey(
                        failed
                            ? 'cliptown-startup-error'
                            : 'cliptown-startup-loading',
                      ),
                      textAlign: TextAlign.center,
                    ),
                    const SizedBox(height: 20),
                    if (failed)
                      FilledButton.icon(
                        key: const ValueKey('cliptown-startup-retry'),
                        onPressed: () => unawaited(onRetry()),
                        icon: const Icon(Icons.refresh),
                        label: const Text('Retry'),
                      )
                    else
                      const SizedBox(
                        width: 28,
                        height: 28,
                        child: CircularProgressIndicator(strokeWidth: 3),
                      ),
                    const SizedBox(height: 16),
                    const Text(
                      'Clipboard monitoring and sync stay off until the vault is ready.',
                      textAlign: TextAlign.center,
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _UnavailableClipRepository implements ClipRepository {
  const _UnavailableClipRepository();

  @override
  Future<void> clear() =>
      Future<void>.error(const ClipRepositoryException('vault unavailable'));

  @override
  Future<List<ClipItem>> load() => Future<List<ClipItem>>.error(
    const ClipRepositoryException('vault unavailable'),
  );

  @override
  Future<void> save(List<ClipItem> clips) =>
      Future<void>.error(const ClipRepositoryException('vault unavailable'));
}

/// Mirrors policy changes made outside Settings (tray, privacy dialog) into
/// the persisted settings file.
void _persistStorePolicy(ClipStore store, SettingsRepository settings) {
  final policy = store.policy;
  final current = settings.settings;
  if (store.vaultLocked) return;
  final next = current.copyWith(
    captureEnabled: policy.captureEnabled,
    captureLikelySensitive: policy.captureLikelySensitive,
    ignoredApplications: policy.ignoredApplications,
    maxHistoryItems: policy.maxHistoryItems,
    maxStorageBytes: store.maxStorageBytes,
  );
  if (next.captureEnabled == current.captureEnabled &&
      next.captureLikelySensitive == current.captureLikelySensitive &&
      setEquals(next.ignoredApplications, current.ignoredApplications) &&
      next.maxHistoryItems == current.maxHistoryItems &&
      next.maxStorageBytes == current.maxStorageBytes) {
    return;
  }
  settings.update(next);
}
