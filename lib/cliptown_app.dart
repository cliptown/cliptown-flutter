import 'dart:convert';
import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'clipboard/clipboard_controller.dart';
import 'clipboard/clipboard_service.dart';
import 'desktop/desktop_lifecycle_host.dart';
import 'desktop/desktop_shell.dart';
import 'desktop/desktop_shortcuts.dart';
import 'history/clip_drop.dart';
import 'history/clip_content_preview.dart';
import 'history/clip_formatting.dart';
import 'history/clip_item.dart';
import 'history/clipboard_snapshot.dart';
import 'history/new_clip_dialog.dart';
import 'history/text_transform.dart';
import 'proximity/nearby_share_page.dart';
import 'settings/settings_page.dart';
import 'quick_paste/quick_paste_controller.dart';
import 'quick_paste/quick_paste_overlay.dart';
import 'settings/settings_services.dart';
import 'src/clip_store.dart';
import 'state/app_state_machine.dart';
import 'ui/thumbnail_cache.dart';
import 'ui/tooltip_accelerator.dart';

class ClipTownApp extends StatefulWidget {
  const ClipTownApp({
    super.key,
    this.store,
    this.stateMachine,
    this.runtimeKind = AppRuntimeKind.mobile,
    this.disposeStateMachine = false,
    this.clipboardController,
    this.desktopLifecycleHost,
    this.desktopShell,
    this.desktopBackgroundEnabled = false,
    this.desktopHotKeyEnabled = false,
    this.settingsServices,
    this.quickPaste,
  });

  /// The quick-paste panel (items 5 and 6); desktop only.
  final QuickPasteController? quickPaste;

  /// Settings storage and hooks; defaults to in-memory settings.
  final SettingsServices? settingsServices;

  final ClipStore? store;
  final AppStateMachine? stateMachine;
  final AppRuntimeKind runtimeKind;
  final bool disposeStateMachine;
  final ClipboardController? clipboardController;
  final DesktopLifecycleHost? desktopLifecycleHost;

  /// Defaults to [desktopLifecycleHost]; tests inject a fake shell.
  final DesktopShell? desktopShell;
  final bool desktopBackgroundEnabled;
  final bool desktopHotKeyEnabled;

  @override
  State<ClipTownApp> createState() => _ClipTownAppState();
}

class _ClipTownAppState extends State<ClipTownApp> with WidgetsBindingObserver {
  late final ClipStore store = widget.store ?? ClipStore();
  late final bool ownsStore = widget.store == null;
  late final SettingsServices settingsServices =
      widget.settingsServices ?? SettingsServices();
  late final AppStateMachine stateMachine =
      widget.stateMachine ??
      widget.clipboardController?.stateMachine ??
      widget.desktopLifecycleHost?.controller.stateMachine ??
      _newStateMachine();
  late final bool ownsStateMachine =
      (widget.stateMachine == null &&
          widget.clipboardController == null &&
          widget.desktopLifecycleHost == null) ||
      (widget.stateMachine != null && widget.disposeStateMachine);
  late final ClipboardController clipboardController =
      widget.clipboardController ??
      ClipboardController(
        store: store,
        service: MemoryClipClipboardService(),
        stateMachine: stateMachine,
      );
  late final bool ownsClipboardController = widget.clipboardController == null;

  AppStateMachine _newStateMachine() {
    if (!store.initialized) return AppStateMachine.initial(widget.runtimeKind);
    return store.vaultLocked
        ? AppStateMachine.vaultUnavailable(widget.runtimeKind)
        : AppStateMachine.localReady(
            widget.runtimeKind,
            captureRequested: store.captureEnabled,
          );
  }

  @override
  void initState() {
    super.initState();
    _validateSingleTransitionAuthority();
    WidgetsBinding.instance.addObserver(this);
    unawaited(_initialize());
  }

  void _validateSingleTransitionAuthority() {
    final suppliedAuthorities = <AppStateMachine?>[
      widget.stateMachine,
      widget.clipboardController?.stateMachine,
      widget.desktopLifecycleHost?.controller.stateMachine,
    ].whereType<AppStateMachine>();
    if (suppliedAuthorities.any((authority) => authority != stateMachine)) {
      throw StateError(
        'ClipTown requires one shared app state machine for UI, clipboard, and desktop lifecycle effects',
      );
    }
  }

  Future<void> _initialize() async {
    if (!store.initialized) await store.initialize();
    if (!mounted) return;
    if (widget.stateMachine == null &&
        widget.clipboardController == null &&
        widget.desktopLifecycleHost == null &&
        stateMachine.state.lifecycle == AppLifecyclePhase.starting) {
      stateMachine.dispatch(
        store.vaultLocked
            ? AppEvent.bootVaultUnavailable
            : store.captureEnabled
            ? AppEvent.bootLocalReadyCaptureOn
            : AppEvent.bootLocalReadyCaptureOff,
      );
    }
    await clipboardController.initialize();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState lifecycleState) {
    final event = appEventForFlutterLifecycle(
      runtime: stateMachine.state.runtime,
      lifecycleState: lifecycleState,
    );
    if (event != null) stateMachine.dispatch(event);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    if (ownsClipboardController) clipboardController.dispose();
    if (ownsStateMachine) stateMachine.dispose();
    if (ownsStore) store.dispose();
    unawaited(widget.desktopLifecycleHost?.dispose());
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      debugShowCheckedModeBanner: false,
      title: 'ClipTown',
      builder: (context, child) => QuickPasteLayer(
        controller: widget.quickPaste,
        child: TooltipAccelerator(child: child ?? const SizedBox.shrink()),
      ),
      theme: ThemeData(
        colorScheme: ColorScheme.fromSeed(
          seedColor: const Color(0xff42d3ff),
          brightness: Brightness.dark,
        ),
        scaffoldBackgroundColor: const Color(0xff030914),
        cardTheme: const CardThemeData(
          color: Color(0xff0b1424),
          margin: EdgeInsets.zero,
        ),
        inputDecorationTheme: const InputDecorationTheme(
          filled: true,
          fillColor: Color(0xff0b1424),
          border: OutlineInputBorder(),
        ),
        useMaterial3: true,
      ),
      home: ClipTownHome(
        store: store,
        stateMachine: stateMachine,
        clipboardController: clipboardController,
        desktopShell: widget.desktopShell ?? widget.desktopLifecycleHost,
        desktopBackgroundEnabled: widget.desktopBackgroundEnabled,
        desktopHotKeyEnabled: widget.desktopHotKeyEnabled,
        settingsServices: settingsServices,
      ),
    );
  }
}

/// Translates Flutter's platform lifecycle into the app's finite event alphabet.
///
/// Desktop window/tray transitions are owned by [DesktopLifecycleController],
/// so Flutter lifecycle notifications are intentionally ignored there. Mobile
/// inactive, hidden, and paused states all fail closed through the same formal
/// background transition. A detached engine starts the controlled shutdown
/// path.
AppEvent? appEventForFlutterLifecycle({
  required AppRuntimeKind runtime,
  required AppLifecycleState lifecycleState,
}) {
  if (runtime == AppRuntimeKind.desktop) return null;

  return switch (lifecycleState) {
    AppLifecycleState.resumed => AppEvent.foregroundRequested,
    AppLifecycleState.inactive ||
    AppLifecycleState.hidden ||
    AppLifecycleState.paused => AppEvent.backgroundRequested,
    AppLifecycleState.detached => AppEvent.shutdownRequested,
  };
}

class ClipTownHome extends StatefulWidget {
  const ClipTownHome({
    super.key,
    required this.store,
    required this.stateMachine,
    required this.clipboardController,
    this.desktopShell,
    this.desktopBackgroundEnabled = false,
    this.desktopHotKeyEnabled = false,
    this.settingsServices,
  });

  final SettingsServices? settingsServices;

  final ClipStore store;
  final AppStateMachine stateMachine;
  final ClipboardController clipboardController;
  final DesktopShell? desktopShell;
  final bool desktopBackgroundEnabled;
  final bool desktopHotKeyEnabled;

  @override
  State<ClipTownHome> createState() => _ClipTownHomeState();
}

class _ClipTownHomeState extends State<ClipTownHome> {
  ClipStore get store => widget.store;
  AppStateMachine get stateMachine => widget.stateMachine;
  ClipboardController get clipboardController => widget.clipboardController;
  DesktopShell? get desktopShell => widget.desktopShell;

  final FocusNode _rootFocus = FocusNode(debugLabel: 'clip-home');
  final FocusNode _searchFocus = FocusNode(debugLabel: 'clip-search');
  final TextEditingController _searchController = TextEditingController();

  /// One stable key per visible clip row: keeps row state (expansion
  /// animation) across selection changes and lets the selection scroll into
  /// view.
  final Map<String, GlobalKey> _rowKeys = <String, GlobalKey>{};

  GlobalKey _rowKeyFor(String id) => _rowKeys.putIfAbsent(id, () {
    final key = GlobalKey(debugLabel: 'clip-row');
    _rowIds[key] = id;
    return key;
  });

  final Expando<String> _rowIds = Expando<String>('clip-row-id');

  String? _rowIdForKey(Key key) => key is GlobalKey ? _rowIds[key] : null;

  int _selectedIndex = 0;
  List<ClipItem> _visibleClips = const <ClipItem>[];

  bool get _isApple =>
      defaultTargetPlatform == TargetPlatform.macOS ||
      defaultTargetPlatform == TargetPlatform.iOS;

  @override
  void initState() {
    super.initState();
    _attachShell(desktopShell);
    store.addListener(_syncTrayMenu);
    stateMachine.addListener(_syncTrayMenu);
    _syncTrayMenu();
    store.addListener(_onStoreStatus);
    WidgetsBinding.instance.addPostFrameCallback((_) => _onStoreStatus());
    // macOS application menu "Settings…" (⌘,), see AppMenuChannel in
    // macos/Runner/MainFlutterWindow.swift.
    _appMenuChannel.setMethodCallHandler((call) async {
      if (call.method == 'openSettings') await _openSettings();
    });
  }

  static const MethodChannel _appMenuChannel = MethodChannel(
    'cliptown/app_menu',
  );

  @override
  void didUpdateWidget(ClipTownHome oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.desktopShell != desktopShell) {
      oldWidget.desktopShell?.summonCount.removeListener(_onSummoned);
      _attachShell(desktopShell);
      _syncTrayMenu();
    }
    if (oldWidget.store != store) {
      oldWidget.store.removeListener(_syncTrayMenu);
      store.addListener(_syncTrayMenu);
      oldWidget.store.removeListener(_onStoreStatus);
      store.addListener(_onStoreStatus);
    }
    if (oldWidget.stateMachine != stateMachine) {
      oldWidget.stateMachine.removeListener(_syncTrayMenu);
      stateMachine.addListener(_syncTrayMenu);
    }
  }

  @override
  void dispose() {
    _appMenuChannel.setMethodCallHandler(null);
    desktopShell?.summonCount.removeListener(_onSummoned);
    store.removeListener(_onStoreStatus);
    store.removeListener(_syncTrayMenu);
    stateMachine.removeListener(_syncTrayMenu);
    _rootFocus.dispose();
    _searchFocus.dispose();
    _searchController.dispose();
    super.dispose();
  }

  /// How long a status toast stays up unless closed with its ✕.
  static const Duration statusToastDuration = Duration(seconds: 4);
  bool _undoSnackBarOpen = false;

  /// One-off store results ("Existing item moved to the top", "Copied …")
  /// become a toast with a close button, then are cleared from the store.
  void _onStoreStatus() {
    final message = store.statusMessage;
    if (message == null || !mounted || _undoSnackBarOpen) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || store.statusMessage != message) return;
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(
          SnackBar(
            key: const Key('status-toast'),
            content: Text(message),
            duration: statusToastDuration,
            behavior: SnackBarBehavior.floating,
            width: 420,
            showCloseIcon: true,
          ),
        );
      store.setStatusMessage(null);
    });
  }

  void _attachShell(DesktopShell? shell) {
    if (shell == null) return;
    shell.summonCount.addListener(_onSummoned);
    shell.setTrayHandlers(
      DesktopTrayHandlers(
        onRecentClipSelected: _copyFromTray,
        onToggleCapture: () => _run(
          () => clipboardController.setCaptureEnabled(
            !stateMachine.state.captureRequested,
          ),
        ),
        onOpenSettings: () => unawaited(_openSettings()),
      ),
    );
  }

  /// Summoned via the global shortcut or tray: start a fresh keyboard search.
  void _onSummoned() {
    if (!mounted) return;
    setState(() => _selectedIndex = 0);
    _searchFocus.requestFocus();
    _searchController.selection = TextSelection(
      baseOffset: 0,
      extentOffset: _searchController.text.length,
    );
  }

  bool _traySyncScheduled = false;

  /// Coalesces bursts of store/state notifications into one tray update.
  void _syncTrayMenu() {
    if (desktopShell == null || _traySyncScheduled) return;
    _traySyncScheduled = true;
    scheduleMicrotask(() {
      _traySyncScheduled = false;
      if (mounted) _pushTrayMenu();
    });
  }

  void _pushTrayMenu() {
    final shell = desktopShell;
    if (shell == null) return;
    final state = stateMachine.state;
    final recent = state.permitsLocalWork
        ? store.mostRecent(trayRecentClipLimit)
        : const <ClipItem>[];
    shell.updateTrayMenu(
      DesktopTrayMenuModel.fromClips(
        recent,
        captureOn: state.captureRequested,
        captureAvailable: state.permitsLocalWork || state.captureRequested,
      ),
    );
  }

  void _copyFromTray(String id) {
    final clip = store.findById(id);
    if (clip == null) return;
    unawaited(_run(() => clipboardController.copy(clip)));
  }

  ClipItem? get _selectedClip => _visibleClips.isEmpty
      ? null
      : _visibleClips[_selectedIndex.clamp(0, _visibleClips.length - 1)];

  void _moveSelection(int delta) {
    if (_visibleClips.isEmpty) return;
    final next = (_selectedIndex + delta).clamp(0, _visibleClips.length - 1);
    if (next == _selectedIndex) return;
    setState(() => _selectedIndex = next);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final selectedId = _selectedClip?.id;
      final rowContext = selectedId == null
          ? null
          : _rowKeys[selectedId]?.currentContext;
      if (rowContext == null || !rowContext.mounted) return;
      Scrollable.ensureVisible(
        rowContext,
        duration: const Duration(milliseconds: 90),
        alignmentPolicy: delta > 0
            ? ScrollPositionAlignmentPolicy.keepVisibleAtEnd
            : ScrollPositionAlignmentPolicy.keepVisibleAtStart,
      );
    });
  }

  /// Copy, then get out of the way so the user can paste where they were.
  Future<void> _copyAndDismiss(ClipItem clip) async {
    if (await _run(() => clipboardController.copy(clip))) {
      await desktopShell?.dismiss();
    }
  }

  void _copySelected() {
    final clip = _selectedClip;
    if (clip != null) unawaited(_copyAndDismiss(clip));
  }

  void _copyAt(int index) {
    if (index < _visibleClips.length) {
      unawaited(_copyAndDismiss(_visibleClips[index]));
    }
  }

  /// Opens the whole clip in a modal viewer (item 7).
  Future<void> _openClipViewer(ClipItem clip) => showDialog<void>(
    context: context,
    barrierColor: Colors.black.withValues(alpha: 0.6),
    builder: (context) => _ClipViewerDialog(
      clip: clip,
      onCopy: () => _run(() => clipboardController.copy(clip)),
    ),
  );

  void _onEscape() {
    if (_searchController.text.isNotEmpty) {
      _searchController.clear();
      _onQueryChanged('');
      return;
    }
    unawaited(desktopShell?.dismiss());
  }

  void _onQueryChanged(String value) {
    store.setQuery(value);
    setState(() => _selectedIndex = 0);
  }

  /// Arrow/Page/Return drive the clip picker only while the search field (or
  /// nothing more specific) has focus. When a button, chip or menu is focused
  /// those keys fall through, so keyboard users can still activate controls.
  bool get _pickerHasFocus {
    final focused = FocusManager.instance.primaryFocus;
    return focused == null || focused == _searchFocus || focused == _rootFocus;
  }

  /// Option/Alt+Backspace deletes a word while there is search text to edit;
  /// only an empty (or unfocused) search turns it into "delete selected clip".
  bool get _deleteShortcutApplies =>
      !(_searchFocus.hasFocus && _searchController.text.isNotEmpty);

  List<_KeyBinding> get _keyBindings {
    final quickCopyKeys = <LogicalKeyboardKey>[
      LogicalKeyboardKey.digit1,
      LogicalKeyboardKey.digit2,
      LogicalKeyboardKey.digit3,
      LogicalKeyboardKey.digit4,
      LogicalKeyboardKey.digit5,
      LogicalKeyboardKey.digit6,
      LogicalKeyboardKey.digit7,
      LogicalKeyboardKey.digit8,
      LogicalKeyboardKey.digit9,
    ];
    bool picker() => _pickerHasFocus;
    return <_KeyBinding>[
      _KeyBinding(
        const SingleActivator(LogicalKeyboardKey.arrowDown),
        () => _moveSelection(1),
        when: picker,
      ),
      _KeyBinding(
        const SingleActivator(LogicalKeyboardKey.arrowUp),
        () => _moveSelection(-1),
        when: picker,
      ),
      _KeyBinding(
        const SingleActivator(LogicalKeyboardKey.pageDown),
        () => _moveSelection(5),
        when: picker,
      ),
      _KeyBinding(
        const SingleActivator(LogicalKeyboardKey.pageUp),
        () => _moveSelection(-5),
        when: picker,
      ),
      _KeyBinding(
        const SingleActivator(LogicalKeyboardKey.enter),
        _copySelected,
        when: picker,
      ),
      _KeyBinding(
        const SingleActivator(LogicalKeyboardKey.numpadEnter),
        _copySelected,
        when: picker,
      ),
      // Ctrl+C (and ⌘C on macOS) copies the selected row and hides ClipTown,
      // like Enter, unless text is selected in the search field: that copy
      // stays an ordinary text copy.
      for (final activator in <SingleActivator>[
        const SingleActivator(LogicalKeyboardKey.keyC, control: true),
        if (_isApple)
          const SingleActivator(LogicalKeyboardKey.keyC, meta: true),
      ])
        _KeyBinding(
          activator,
          _copySelected,
          when: () =>
              _selectedClip != null &&
              (!_searchController.selection.isValid ||
                  _searchController.selection.isCollapsed),
        ),
      _KeyBinding(const SingleActivator(LogicalKeyboardKey.escape), _onEscape),
      _KeyBinding(dismissActivator, () => unawaited(desktopShell?.dismiss())),
      _KeyBinding(
        SingleActivator(
          LogicalKeyboardKey.comma,
          meta: _isApple,
          control: !_isApple,
        ),
        () => unawaited(_openSettings()),
      ),
      _KeyBinding(
        const SingleActivator(LogicalKeyboardKey.keyP, alt: true),
        () {
          final clip = _selectedClip;
          if (clip != null) _runLocal(() => store.togglePinned(clip.id));
        },
      ),
      _KeyBinding(
        const SingleActivator(LogicalKeyboardKey.backspace, alt: true),
        () {
          final clip = _selectedClip;
          if (clip != null) unawaited(_deleteWithUndo(clip));
        },
        when: () => _deleteShortcutApplies,
      ),
      _KeyBinding(
        SingleActivator(
          LogicalKeyboardKey.keyF,
          meta: _isApple,
          control: !_isApple,
        ),
        _searchFocus.requestFocus,
      ),
      for (final (index, key) in quickCopyKeys.indexed)
        _KeyBinding(
          SingleActivator(key, meta: _isApple, control: !_isApple),
          () => _copyAt(index),
        ),
    ];
  }

  KeyEventResult _onKeyEvent(FocusNode node, KeyEvent event) {
    if (event is KeyUpEvent) return KeyEventResult.ignored;
    for (final binding in _keyBindings) {
      if (binding.activator.accepts(event, HardwareKeyboard.instance) &&
          (binding.when?.call() ?? true)) {
        binding.onKey();
        return KeyEventResult.handled;
      }
    }
    return KeyEventResult.ignored;
  }

  /// Deletion is the one destructive action reachable from the keyboard, so
  /// it is always undoable.
  Future<void> _deleteWithUndo(ClipItem clip) async {
    final deleted = await _runLocal(() => store.delete(clip.id));
    if (!deleted || !mounted) return;
    final messenger = ScaffoldMessenger.of(context)..hideCurrentSnackBar();
    _undoSnackBarOpen = true;
    final controller = messenger.showSnackBar(
      SnackBar(
        key: const Key('clip-deleted-snackbar'),
        content: Text('Deleted "${clip.title}"'),
        behavior: SnackBarBehavior.floating,
        width: 420,
        showCloseIcon: true,
        action: SnackBarAction(
          key: const Key('undo-delete'),
          label: 'Undo',
          onPressed: () => _runLocal(() => store.restore(clip)),
        ),
      ),
    );
    // While Undo is offered, status toasts wait rather than replace it.
    unawaited(
      controller.closed.then((_) {
        _undoSnackBarOpen = false;
        if (mounted) _onStoreStatus();
      }),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Focus(
      focusNode: _rootFocus,
      autofocus: true,
      onKeyEvent: _onKeyEvent,
      child: _buildScaffold(context),
    );
  }

  Widget _buildScaffold(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        centerTitle: false,
        titleSpacing: 16,
        title: const _AppTitle(),
        actions: <Widget>[
          IconButton(
            key: const Key('nearby-share'),
            tooltip: 'Nearby encrypted sharing',
            onPressed: () => Navigator.of(context).push<void>(
              MaterialPageRoute<void>(builder: (_) => const NearbySharePage()),
            ),
            icon: const Icon(Icons.bluetooth),
          ),
          IconButton(
            key: const Key('privacy-settings'),
            tooltip: 'Privacy and capture settings',
            onPressed: _showPrivacySettings,
            icon: const Icon(Icons.shield_outlined),
          ),
          if (MediaQuery.sizeOf(context).width >= 600)
            Padding(
              padding: const EdgeInsets.only(right: 16),
              child: Center(
                child: ListenableBuilder(
                  listenable: Listenable.merge(<Listenable>[
                    store,
                    stateMachine,
                  ]),
                  builder: (context, _) => ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 440),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.end,
                      children: <Widget>[
                        Text(
                          _desktopStatus,
                          key: const Key('desktop-background-status'),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: Theme.of(context).textTheme.labelMedium,
                        ),
                        Text(
                          stateMachine.statusLabel,
                          key: const Key('formal-state-status'),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: Theme.of(context).textTheme.labelSmall,
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
        ],
      ),
      // Item 12: Settings bottom-left, opposite "New clip" bottom-right.
      floatingActionButtonLocation: FloatingActionButtonLocation.centerFloat,
      floatingActionButton: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16),
        child: LayoutBuilder(
          builder: (context, constraints) => Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: <Widget>[
              // On a phone-width window Settings drops its label so both
              // buttons fit side by side.
              if (constraints.maxWidth < 420)
                FloatingActionButton(
                  key: const Key('open-settings'),
                  heroTag: 'open-settings',
                  tooltip: 'Settings',
                  onPressed: () => unawaited(_openSettings()),
                  child: const Icon(Icons.settings_outlined),
                )
              else
                FloatingActionButton.extended(
                  key: const Key('open-settings'),
                  heroTag: 'open-settings',
                  tooltip: 'Settings (${_isApple ? '⌘' : 'Ctrl+'},)',
                  onPressed: () => unawaited(_openSettings()),
                  icon: const Icon(Icons.settings_outlined),
                  label: const Text('Settings'),
                ),
              ListenableBuilder(
                listenable: stateMachine,
                builder: (context, _) => FloatingActionButton.extended(
                  key: const Key('add-manual-clip'),
                  heroTag: 'add-manual-clip',
                  tooltip:
                      'Type or paste a clip by hand. It is stored only in your '
                      'local history on this device.',
                  onPressed: stateMachine.state.permitsLocalWork
                      ? _addManualClip
                      : null,
                  icon: const Icon(Icons.add),
                  label: const Text('New clip'),
                ),
              ),
            ],
          ),
        ),
      ),
      body: SafeArea(
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 1180),
            child: Padding(
              padding: const EdgeInsets.fromLTRB(20, 16, 20, 20),
              child: ListenableBuilder(
                listenable: Listenable.merge(<Listenable>[
                  store,
                  clipboardController,
                  stateMachine,
                ]),
                builder: (context, _) => _buildBody(context),
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildBody(BuildContext context) {
    final localWorkAllowed = stateMachine.state.permitsLocalWork;
    final clips = localWorkAllowed ? store.visibleClips : const <ClipItem>[];
    _visibleClips = clips;
    // Forget keys of rows that are no longer in the list.
    final indexById = <String, int>{
      for (final (index, clip) in clips.indexed) clip.id: index,
    };
    _rowKeys.removeWhere((id, _) => !indexById.containsKey(id));
    final selectedIndex = clips.isEmpty
        ? -1
        : _selectedIndex.clamp(0, clips.length - 1);
    // Minute resolution: relative times ("5m ago") only change per minute,
    // so rows can be reused between rebuilds within the same minute.
    final wall = DateTime.now();
    final now = DateTime(
      wall.year,
      wall.month,
      wall.day,
      wall.hour,
      wall.minute,
    );
    final queuedIds = store.queuedIds.toSet();
    // The capture switch already shows on/paused, so the status line appears
    // only when something needs attention (an error, or capture is switched
    // on but blocked). The tagline lives in the app bar (see _AppTitle).
    final statusMessage =
        clipboardController.errorMessage ??
        (!localWorkAllowed
            ? 'Local history could not be opened. Capture remains off.'
            : stateMachine.state.captureRequested &&
                  !stateMachine.state.permitsCaptureWork
            ? 'Capture paused — existing history remains searchable'
            : null);
    final header = statusMessage == null
        ? const SizedBox.shrink()
        : Padding(
            padding: const EdgeInsets.only(bottom: 10),
            child: _StatusBanner(
              message: statusMessage,
              isError:
                  !localWorkAllowed || clipboardController.errorMessage != null,
            ),
          );
    // Headline, status, capture bar, search and filters stay pinned above
    // the list, in that order. Inside the scroll view
    // the search field was unmounted when scrolled away and, on refocus
    // (window activation, summon, autofocus), scrolled the list back to the
    // top, which made clicks on rows lower down appear to jump.
    final controls = Column(
      key: const Key('clip-controls'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        header,
        _buildCaptureBar(),
        const SizedBox(height: 10),
        _buildSearchAndFilters(),
        if (store.queueLength > 0) ...<Widget>[
          const SizedBox(height: 10),
          _buildQueueBar(),
        ],
        const SizedBox(height: 12),
      ],
    );

    return ClipDropZone(
      enabled: localWorkAllowed,
      onDropped: (snapshots) => unawaited(_addDropped(snapshots)),
      child: LayoutBuilder(
        builder: (context, constraints) {
          // Desktop-height windows pin the header; short screens (phones)
          // scroll it with the list so the clips keep room.
          final pinHeader = constraints.maxHeight >= pinnedHeaderMinHeight;
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              if (pinHeader) controls,
              Expanded(
                child: CustomScrollView(
                  key: const Key('clip-history-scroll'),
                  slivers: <Widget>[
                    if (!pinHeader) SliverToBoxAdapter(child: controls),
                    if (clips.isEmpty)
                      SliverFillRemaining(
                        hasScrollBody: false,
                        child: _EmptyHistory(
                          hasQuery: store.query.trim().isNotEmpty,
                        ),
                      )
                    else
                      SliverPadding(
                        padding: const EdgeInsets.only(bottom: 88),
                        sliver: SliverList(
                          key: const Key('clip-history-list'),
                          delegate: SliverChildBuilderDelegate(
                            // With 1000s of rows only those in frame are
                            // built. When an item arrives at the top, this
                            // maps each existing row to its new index so its
                            // element (and memoised widget) is kept instead
                            // of rebuilt.
                            findChildIndexCallback: (key) {
                              final id = _rowIdForKey(key);
                              final index = id == null ? null : indexById[id];
                              return index == null ? null : index * 2;
                            },
                            (context, index) {
                              if (index.isOdd) return const SizedBox(height: 8);
                              final clipIndex = index ~/ 2;
                              final clip = clips[clipIndex];
                              final selected = clipIndex == selectedIndex;
                              final queued = queuedIds.contains(clip.id);
                              final quickCopyLabel = clipIndex < 9
                                  ? '${_isApple ? '⌘' : 'Ctrl+'}${clipIndex + 1}'
                                  : null;
                              return _MemoRow(
                                key: _rowKeyFor(clip.id),
                                // Item 9: a row whose inputs did not change
                                // reuses its widget, so a change to one clip
                                // rebuilds one row, not the whole list.
                                // Not the absolute index: an insert above
                                // would otherwise rebuild every visible row.
                                memoKey: (
                                  clip,
                                  quickCopyLabel,
                                  selected,
                                  queued,
                                  now.millisecondsSinceEpoch,
                                ),
                                builder: (context) => _ClipCard(
                                  clip: clip,
                                  now: now,
                                  selected: selected,
                                  quickCopyLabel: quickCopyLabel,
                                  // Item 7: a click selects; a click on the
                                  // selected row expands (or shrinks) it. A
                                  // double-click is exactly select + expand,
                                  // with no double-tap recogniser delaying
                                  // single clicks or the row's own buttons.
                                  onSelect: () => setState(() {
                                    if (selected) {
                                      unawaited(_openClipViewer(clip));
                                    } else {
                                      // Resolved at tap time: a memoised row
                                      // may have moved since it was built.
                                      final index = _visibleClips.indexWhere(
                                        (item) => item.id == clip.id,
                                      );
                                      if (index >= 0) _selectedIndex = index;
                                    }
                                  }),
                                  queued: queued,
                                  onCopy: () => _run(
                                    () => clipboardController.copy(clip),
                                  ),
                                  onToggleQueued: () => _runLocal(
                                    () => store.toggleQueued(clip.id),
                                  ),
                                  onTogglePinned: () => _runLocal(
                                    () => store.togglePinned(clip.id),
                                  ),
                                  onAction: (action) =>
                                      _handleClipAction(clip, action),
                                ),
                              );
                            },
                            childCount: clips.length * 2 - 1,
                          ),
                        ),
                      ),
                  ],
                ),
              ),
            ],
          );
        },
      ),
    );
  }

  /// Filters (Pinned only, All types, collections) on the left and search on
  /// the right, in one row; stacked when the window is too narrow.
  Widget _buildSearchAndFilters() {
    return LayoutBuilder(
      builder: (context, constraints) {
        if (constraints.maxWidth < 640) {
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              _buildFilters(),
              const SizedBox(height: 10),
              _buildSearch(),
            ],
          );
        }
        return Row(
          children: <Widget>[
            _buildFilters(),
            const SizedBox(width: 16),
            Expanded(child: _buildSearch()),
          ],
        );
      },
    );
  }

  Widget _buildSearch() {
    return TextField(
      key: const Key('clip-search'),
      controller: _searchController,
      focusNode: _searchFocus,
      autofocus: desktopShell != null,
      onChanged: _onQueryChanged,
      decoration: const InputDecoration(
        prefixIcon: Tooltip(
          message:
              'Searches text, titles, tags, collections, source apps and '
              'related meaning. Esc clears.',
          child: Icon(Icons.search),
        ),
        labelText: 'Search content, related text, tags, collections, and apps',
      ),
    );
  }

  Widget _buildFilters() {
    final collectionValues = store.collections.toList()..sort();
    return Wrap(
      spacing: 8,
      runSpacing: 8,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: <Widget>[
        FilterChip(
          key: const Key('pinned-only'),
          label: const Text('Pinned only'),
          tooltip: store.pinnedOnly
              ? 'Showing pinned clips only. Click to show everything.'
              : 'Show only pinned clips. Pinned clips are never pruned by the '
                    'history limit.',
          selected: store.pinnedOnly,
          onSelected: store.setPinnedOnly,
        ),
        Tooltip(
          message: 'Filter history by content type',
          child: DropdownButton<ClipKind?>(
            key: const Key('kind-filter'),
            value: store.kindFilter,
            hint: const Text('All types'),
            items: <DropdownMenuItem<ClipKind?>>[
              const DropdownMenuItem<ClipKind?>(
                value: null,
                child: Text('All types'),
              ),
              ...ClipKind.values.map(
                (kind) => DropdownMenuItem<ClipKind?>(
                  value: kind,
                  child: Text(kind.label),
                ),
              ),
            ],
            onChanged: store.setKindFilter,
          ),
        ),
        if (collectionValues.isNotEmpty)
          Tooltip(
            message: 'Filter history by collection',
            child: DropdownButton<String?>(
              key: const Key('collection-filter'),
              value: store.collectionFilter,
              hint: const Text('All collections'),
              items: <DropdownMenuItem<String?>>[
                const DropdownMenuItem<String?>(
                  value: null,
                  child: Text('All collections'),
                ),
                ...collectionValues.map(
                  (value) => DropdownMenuItem<String?>(
                    value: value,
                    child: Text(value),
                  ),
                ),
              ],
              onChanged: store.setCollectionFilter,
            ),
          ),
      ],
    );
  }

  /// Capture controls get their own bar above the search box, so they are not
  /// mistaken for search or filter options.
  Widget _buildCaptureBar() {
    return DecoratedBox(
      key: const Key('capture-bar'),
      decoration: BoxDecoration(
        color: const Color(0xff0b1424),
        borderRadius: BorderRadius.circular(10),
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
        child: Wrap(
          spacing: 12,
          runSpacing: 4,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: <Widget>[
            Tooltip(
              message: stateMachine.state.captureRequested
                  ? 'Capture is on: everything you copy is saved to your '
                        'local history (likely secrets are skipped). '
                        'Switch off to pause.'
                  : 'Capture is paused: nothing you copy is saved. Existing '
                        'history stays searchable. Switch on to resume.',
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: <Widget>[
                  Switch(
                    key: const Key('capture-toggle'),
                    value: stateMachine.state.captureRequested,
                    onChanged:
                        !stateMachine.state.permitsLocalWork &&
                            !stateMachine.state.captureRequested
                        ? null
                        : (value) => _run(
                            () => clipboardController.setCaptureEnabled(value),
                          ),
                  ),
                  Text(
                    stateMachine.state.captureRequested
                        ? 'Capture on'
                        : 'Capture off',
                  ),
                ],
              ),
            ),
            _buildSaveClipboardButton(),
          ],
        ),
      ),
    );
  }

  /// Always visible next to the capture controls (not the search row, where it
  /// read as a search action). Greyed out whenever saving would do nothing; the
  /// tooltip says what it does and why it is unavailable.
  Widget _buildSaveClipboardButton() {
    final status = clipboardController.saveStatus;
    final saved = status.availability == ClipboardSaveAvailability.alreadySaved;
    return Tooltip(
      key: const Key('capture-now-tooltip'),
      message: status.tooltip,
      child: OutlinedButton.icon(
        key: const Key('capture-now'),
        onPressed: status.enabled
            ? () => _run(clipboardController.captureNow)
            : null,
        icon: Icon(
          saved ? Icons.check_circle_outline : Icons.content_paste_go,
          size: 18,
        ),
        label: const Text('Save clipboard now'),
      ),
    );
  }

  Widget _buildQueueBar() {
    return Card(
      color: const Color(0xff122342),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
        child: Row(
          children: <Widget>[
            const Icon(Icons.playlist_add_check),
            const SizedBox(width: 10),
            Expanded(
              child: Text(
                '${store.queueLength} item${store.queueLength == 1 ? '' : 's'} in the paste queue',
              ),
            ),
            Tooltip(
              message:
                  'Copy the next queued clip to the clipboard (in the order '
                  'you queued them), then paste it wherever you need it.',
              child: FilledButton.tonalIcon(
                key: const Key('copy-next-queued'),
                onPressed: () => _run(clipboardController.copyNextQueued),
                icon: const Icon(Icons.skip_next),
                label: const Text('Copy next'),
              ),
            ),
          ],
        ),
      ),
    );
  }

  String get _desktopStatus {
    if (!stateMachine.state.permitsLocalWork) {
      return 'Vault ${stateMachine.state.vault.name} • capture off';
    }
    final pieces = <String>[
      widget.desktopBackgroundEnabled ? 'Tray active' : 'Foreground mode',
      if (widget.desktopHotKeyEnabled)
        '${summonShortcutLabel(isMacOS: _isApple)} opens • '
            '${trayShortcutLabel(isMacOS: _isApple)} tray • '
            '${dismissShortcutLabel(isMacOS: _isApple)} hides',
      if (widget.desktopBackgroundEnabled && !widget.desktopHotKeyEnabled)
        '${summonShortcutLabel(isMacOS: _isApple)} shortcut unavailable',
      stateMachine.state.captureRequested ? 'capture on' : 'capture paused',
    ];
    return pieces.join(' • ');
  }

  Future<void> _handleClipAction(ClipItem clip, _ClipAction action) async {
    switch (action) {
      case _ClipAction.rename:
        await _renameClip(clip);
      case _ClipAction.editText:
        await _editClipText(clip);
      case _ClipAction.tags:
        await _editTags(clip);
      case _ClipAction.collection:
        await _assignCollection(clip);
      case _ClipAction.delete:
        await _deleteWithUndo(clip);
      case _ClipAction.plainText:
        await _run(
          () => clipboardController.copy(
            clip,
            transform: TextTransform.plainText,
          ),
        );
      case _ClipAction.trim:
        await _run(
          () => clipboardController.copy(
            clip,
            transform: TextTransform.trimWhitespace,
          ),
        );
      case _ClipAction.prettyJson:
        await _run(
          () => clipboardController.copy(
            clip,
            transform: TextTransform.prettyJson,
          ),
        );
      case _ClipAction.uppercase:
        await _run(
          () => clipboardController.copy(
            clip,
            transform: TextTransform.uppercase,
          ),
        );
      case _ClipAction.lowercase:
        await _run(
          () => clipboardController.copy(
            clip,
            transform: TextTransform.lowercase,
          ),
        );
      case _ClipAction.sortUniqueLines:
        await _run(
          () => clipboardController.copy(
            clip,
            transform: TextTransform.sortUniqueLines,
          ),
        );
    }
  }

  Future<void> _addDropped(List<ClipboardSnapshot> snapshots) async {
    for (final snapshot in snapshots) {
      await _runLocal(() => store.addManual(snapshot));
    }
  }

  /// New clip: typed text, whatever is on the clipboard now, an image file or
  /// files. Manual additions work even while automatic capture is paused.
  Future<void> _addManualClip() async {
    final request = await showNewClipDialog(context);
    if (request == null || !mounted) return;
    switch (request) {
      case NewTextClip(:final text) when text.trim().isNotEmpty:
        await _runLocal(
          () => store.addManual(ClipboardSnapshot.text(text: text)),
        );
      case NewTextClip():
        return;
      case NewClipFromClipboard():
        final snapshot = await clipboardController.service.read();
        if (snapshot == null) {
          store.setStatusMessage('Nothing on the clipboard ClipTown can save');
          return;
        }
        await _runLocal(() => store.addManual(snapshot));
      case NewImageClip():
        final snapshot = await pickImageSnapshot();
        if (snapshot == null) return;
        await _runLocal(() => store.addManual(snapshot));
      case NewFilesClip():
        final snapshot = await pickFilesSnapshot();
        if (snapshot == null) return;
        await _runLocal(() => store.addManual(snapshot));
      case NewDroppedClips(:final snapshots):
        await _addDropped(snapshots);
    }
  }

  Future<void> _renameClip(ClipItem clip) async {
    var value = clip.title;
    final title = await showDialog<String>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Rename clip'),
        content: TextFormField(
          key: const Key('rename-clip-title'),
          initialValue: value,
          autofocus: true,
          maxLength: 512,
          onChanged: (newValue) => value = newValue,
        ),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, value),
            child: const Text('Rename'),
          ),
        ],
      ),
    );
    if (title != null) await _runLocal(() => store.rename(clip.id, title));
  }

  Future<void> _editClipText(ClipItem clip) async {
    var value = clip.text ?? '';
    final text = await showDialog<String>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Edit clip'),
        content: SizedBox(
          width: 560,
          child: TextFormField(
            key: const Key('edit-clip-text'),
            initialValue: value,
            autofocus: true,
            minLines: 4,
            maxLines: 16,
            onChanged: (newValue) => value = newValue,
          ),
        ),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('Cancel'),
          ),
          FilledButton(
            key: const Key('save-edited-clip'),
            onPressed: () => Navigator.pop(context, value),
            child: const Text('Save'),
          ),
        ],
      ),
    );
    if (text != null && text.trim().isNotEmpty) {
      await _runLocal(() => store.editText(clip.id, text));
    }
  }

  Future<void> _editTags(ClipItem clip) async {
    var value = (clip.tags.toList()..sort()).join(', ');
    final tags = await showDialog<String>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Tags'),
        content: TextFormField(
          key: const Key('clip-tags'),
          initialValue: value,
          autofocus: true,
          onChanged: (newValue) => value = newValue,
          decoration: const InputDecoration(
            labelText: 'Tags',
            helperText: 'Comma-separated. Tags are searchable.',
          ),
        ),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('Cancel'),
          ),
          FilledButton(
            key: const Key('save-clip-tags'),
            onPressed: () => Navigator.pop(context, value),
            child: const Text('Apply'),
          ),
        ],
      ),
    );
    if (tags == null) return;
    await _runLocal(
      () => store.setTags(
        clip.id,
        tags.split(',').map((tag) => tag.trim().replaceFirst('#', '')).toSet(),
      ),
    );
  }

  Future<void> _assignCollection(ClipItem clip) async {
    var value = clip.collection ?? '';
    final collection = await showDialog<String>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Collection'),
        content: TextFormField(
          key: const Key('clip-collection-name'),
          initialValue: value,
          autofocus: true,
          maxLength: 160,
          onChanged: (newValue) => value = newValue,
          decoration: const InputDecoration(
            labelText: 'Collection name',
            helperText: 'Leave empty to remove the current collection.',
          ),
        ),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, value),
            child: const Text('Apply'),
          ),
        ],
      ),
    );
    if (collection != null) {
      await _runLocal(() => store.setCollection(clip.id, collection));
    }
  }

  bool _settingsOpen = false;

  /// Opens Settings (item 12) from the button, the app menu or the tray.
  Future<void> _openSettings() async {
    if (_settingsOpen || !mounted) return;
    _settingsOpen = true;
    final services = widget.settingsServices ?? SettingsServices();
    try {
      await Navigator.of(context).push<void>(
        MaterialPageRoute<void>(
          builder: (_) => SettingsPage(
            settings: services.settings,
            store: store,
            captureOn: stateMachine.state.captureRequested,
            onCaptureChanged: clipboardController.setCaptureEnabled,
            storageStats: services.storageStats,
            onRetryLegacyImport: services.retryLegacyImport,
            cloudSync: services.cloudSync,
          ),
        ),
      );
    } finally {
      _settingsOpen = false;
    }
  }

  Future<void> _showPrivacySettings() async {
    final launchAtLogin = desktopShell?.launchAtLogin;
    bool? openAtLogin;
    if (launchAtLogin != null) {
      try {
        openAtLogin = await launchAtLogin.isEnabled();
      } on Object {
        openAtLogin = null;
      }
      if (!mounted) return;
    }
    final initialOpenAtLogin = openAtLogin;
    var captureSensitive = store.captureLikelySensitive;
    var ignoredApplications = store.policy.ignoredApplications.join(', ');
    var historyLimit = store.policy.maxHistoryItems.toString();
    final result = await showDialog<_PrivacySettingsResult>(
      context: context,
      builder: (context) => StatefulBuilder(
        builder: (context, setDialogState) => AlertDialog(
          title: const Text('Privacy and capture'),
          content: SizedBox(
            width: 560,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: <Widget>[
                if (openAtLogin != null)
                  SwitchListTile(
                    key: const Key('open-at-login-toggle'),
                    contentPadding: EdgeInsets.zero,
                    value: openAtLogin ?? false,
                    onChanged: (value) =>
                        setDialogState(() => openAtLogin = value),
                    title: const Text('Open ClipTown at login'),
                    subtitle: const Text(
                      'Starts quietly in the tray so history is captured from the moment you log in.',
                    ),
                  ),
                SwitchListTile(
                  key: const Key('capture-sensitive-toggle'),
                  contentPadding: EdgeInsets.zero,
                  value: captureSensitive,
                  onChanged: (value) =>
                      setDialogState(() => captureSensitive = value),
                  title: const Text('Keep likely sensitive text'),
                  subtitle: const Text(
                    'Off by default. Private keys, tokens, card numbers, and one-time-code-shaped values are otherwise rejected before persistence.',
                  ),
                ),
                const SizedBox(height: 8),
                TextFormField(
                  key: const Key('ignored-applications'),
                  initialValue: ignoredApplications,
                  onChanged: (value) => ignoredApplications = value,
                  decoration: const InputDecoration(
                    labelText: 'Excluded application identifiers',
                    helperText:
                        'Comma-separated. Enforced when a native source-app adapter supplies an identifier.',
                  ),
                ),
                const SizedBox(height: 12),
                TextFormField(
                  key: const Key('history-item-limit'),
                  initialValue: historyLimit,
                  keyboardType: TextInputType.number,
                  onChanged: (value) => historyLimit = value,
                  decoration: const InputDecoration(
                    labelText: 'Saved unpinned items',
                    helperText:
                        'Between 1 and 100,000. Pinned clips are retained separately.',
                  ),
                ),
                const SizedBox(height: 12),
                Text(
                  'Retention: ${store.policy.retention.inDays} days • Unpinned limit: ${store.policy.maxHistoryItems} • Per-item limit: ${store.policy.maxItemBytes ~/ (1024 * 1024)} MiB',
                ),
              ],
            ),
          ),
          actions: <Widget>[
            TextButton(
              onPressed: () => Navigator.pop(context),
              child: const Text('Cancel'),
            ),
            TextButton(
              key: const Key('clear-unpinned'),
              onPressed: () => Navigator.pop(
                context,
                const _PrivacySettingsResult(clearUnpinned: true),
              ),
              child: const Text('Clear unpinned'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(
                context,
                _PrivacySettingsResult(
                  captureSensitive: captureSensitive,
                  ignoredApplications: ignoredApplications,
                  historyLimit: int.tryParse(historyLimit),
                ),
              ),
              child: const Text('Save'),
            ),
          ],
        ),
      ),
    );
    if (result == null) return;
    if ((launchAtLogin, openAtLogin) case (
      final login?,
      final enabled?,
    ) when enabled != initialOpenAtLogin && !result.clearUnpinned) {
      await _run(() => login.setEnabled(enabled));
    }
    if (result.clearUnpinned) {
      await _runLocal(store.clearUnpinned);
      return;
    }
    await _runLocal(() async {
      store.setCaptureLikelySensitive(result.captureSensitive ?? false);
      store.setIgnoredApplications(
        (result.ignoredApplications ?? '')
            .split(',')
            .map((value) => value.trim())
            .where((value) => value.isNotEmpty)
            .toSet(),
      );
      if (result.historyLimit case final historyLimit?) {
        await store.setHistoryLimit(historyLimit);
      }
      return null;
    });
  }

  /// Like [_run], but only while local history may be touched.
  Future<bool> _runLocal(FutureOr<Object?> Function() action) async {
    final authorizedRevision = stateMachine.state.revision;
    if (!stateMachine.state.permitsLocalWork) {
      store.setStatusMessage('Local history is locked in this app state');
      return false;
    }
    return _run(() {
      if (stateMachine.state.revision != authorizedRevision ||
          !stateMachine.state.permitsLocalWork) {
        throw StateError('stale local operation authorization');
      }
      return action();
    });
  }

  /// Runs [action]; on failure shows a user-safe message. Returns whether the
  /// action completed.
  Future<bool> _run(FutureOr<Object?> Function() action) async {
    try {
      await action();
      return true;
    } on Object catch (error) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            key: const Key('operation-failed-snackbar'),
            content: Text(userFacingFailure(error)),
          ),
        );
      }
      return false;
    }
  }
}

class _ClipCard extends StatelessWidget {
  const _ClipCard({
    required this.clip,
    required this.now,
    required this.selected,
    required this.onSelect,
    this.quickCopyLabel,
    required this.queued,
    required this.onCopy,
    required this.onToggleQueued,
    required this.onTogglePinned,
    required this.onAction,
  });

  final ClipItem clip;
  final DateTime now;
  final bool selected;
  final VoidCallback onSelect;

  final String? quickCopyLabel;
  final bool queued;
  final VoidCallback onCopy;
  final VoidCallback onToggleQueued;
  final VoidCallback onTogglePinned;
  final ValueChanged<_ClipAction> onAction;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return Card(
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(12),
        side: selected
            ? BorderSide(color: colors.primary, width: 1.5)
            : clip.pinned
            ? BorderSide(color: pinnedAccent.withValues(alpha: 0.55))
            : BorderSide.none,
      ),
      color: selected ? const Color(0xff12223a) : null,
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onSelect,
        child: Padding(
          padding: const EdgeInsets.all(12),
          child: LayoutBuilder(
            builder: (context, constraints) {
              final preview = ClipContentPreview(
                key: Key('clip-preview-${clip.id}'),
                text: clip.summary,
                style: clip.kind == ClipKind.code
                    ? const TextStyle(fontFamily: 'monospace')
                    : null,
              );
              final details = Column(
                key: Key('clip-${clip.id}'),
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Text(
                    clip.title,
                    style: Theme.of(context).textTheme.titleMedium,
                  ),
                  const SizedBox(height: 4),
                  preview,
                  const SizedBox(height: 8),
                  Wrap(
                    spacing: 6,
                    runSpacing: 4,
                    children: <Widget>[
                      if (clip.pinned)
                        const _MetaChip(
                          key: Key('pinned-chip'),
                          label: '📌 Pinned',
                          color: pinnedAccent,
                          tooltip:
                              'Pinned clips stay at the top and are never '
                              'removed by the history limit.',
                        ),
                      _MetaChip(
                        label: clip.kind.label,
                        tooltip: 'Detected content type. Filter by type above.',
                      ),
                      if (clip.collection case final collection?)
                        _MetaChip(
                          label: collection,
                          tooltip:
                              'Collection. Change it with ⋯ → Move to collection.',
                        ),
                      if (clip.sourceApplication case final source?)
                        _MetaChip(
                          label: source,
                          tooltip: 'Application this was copied from',
                        ),
                      ...clip.tags.map(
                        (tag) => _MetaChip(
                          label: '#$tag',
                          tooltip:
                              'Tag. Search for it, or change tags with ⋯ → Edit tags.',
                        ),
                      ),
                      _MetaChip(
                        label: relativeTimeLabel(clip.sortTimestamp, now),
                        tooltip:
                            'Last copied ${_formatTimestamp(clip.sortTimestamp)}\n'
                            'First saved ${_formatTimestamp(clip.createdAt)}',
                      ),
                      _MetaChip(
                        label: clipSizeLabel(
                          text: clip.text,
                          byteLength: clip.byteLength,
                        ),
                        tooltip: 'Size of this clip',
                      ),
                      if (quickCopyLabel case final shortcut?)
                        _MetaChip(
                          label: shortcut,
                          tooltip:
                              'Press $shortcut to copy this clip and hide ClipTown',
                        ),
                    ],
                  ),
                ],
              );
              final actions = <Widget>[
                IconButton(
                  key: Key('copy-${clip.id}'),
                  tooltip: 'Copy ${clip.title}',
                  onPressed: onCopy,
                  icon: const Icon(Icons.copy),
                ),
                IconButton(
                  key: Key('queue-${clip.id}'),
                  tooltip: queued
                      ? 'Remove from paste queue'
                      : 'Add to paste queue',
                  onPressed: onToggleQueued,
                  icon: Icon(
                    queued ? Icons.playlist_remove : Icons.playlist_add,
                  ),
                ),
                IconButton(
                  key: Key('pin-${clip.id}'),
                  tooltip: clip.pinned
                      ? 'Pinned: kept at the top and never pruned. Click to unpin.'
                      : 'Pin: keep at the top and never prune',
                  onPressed: onTogglePinned,
                  icon: Icon(
                    clip.pinned ? Icons.push_pin : Icons.push_pin_outlined,
                    color: clip.pinned ? pinnedAccent : null,
                  ),
                ),
                PopupMenuButton<_ClipAction>(
                  key: Key('actions-${clip.id}'),
                  tooltip: 'More actions',
                  onSelected: onAction,
                  itemBuilder: (context) => <PopupMenuEntry<_ClipAction>>[
                    const PopupMenuItem(
                      value: _ClipAction.rename,
                      child: Text('Rename'),
                    ),
                    if (clip.text != null && clip.kind != ClipKind.files)
                      const PopupMenuItem(
                        value: _ClipAction.editText,
                        child: Text('Edit text'),
                      ),
                    const PopupMenuItem(
                      value: _ClipAction.tags,
                      child: Text('Edit tags'),
                    ),
                    const PopupMenuItem(
                      value: _ClipAction.collection,
                      child: Text('Move to collection'),
                    ),
                    if (clip.text != null) ...<PopupMenuEntry<_ClipAction>>[
                      const PopupMenuDivider(),
                      const PopupMenuItem(
                        value: _ClipAction.plainText,
                        child: Text('Copy as plain text'),
                      ),
                      const PopupMenuItem(
                        value: _ClipAction.trim,
                        child: Text('Trim and copy'),
                      ),
                      const PopupMenuItem(
                        value: _ClipAction.prettyJson,
                        child: Text('Pretty-print JSON and copy'),
                      ),
                      const PopupMenuItem(
                        value: _ClipAction.uppercase,
                        child: Text('Uppercase and copy'),
                      ),
                      const PopupMenuItem(
                        value: _ClipAction.lowercase,
                        child: Text('Lowercase and copy'),
                      ),
                      const PopupMenuItem(
                        value: _ClipAction.sortUniqueLines,
                        child: Text('Sort unique lines and copy'),
                      ),
                    ],
                    const PopupMenuDivider(),
                    const PopupMenuItem(
                      value: _ClipAction.delete,
                      child: Text('Delete'),
                    ),
                  ],
                ),
              ];
              if (constraints.maxWidth < 560) {
                return Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: <Widget>[
                    Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: <Widget>[
                        _ClipPreview(clip: clip),
                        const SizedBox(width: 12),
                        Expanded(child: details),
                      ],
                    ),
                    const SizedBox(height: 4),
                    Align(
                      alignment: Alignment.centerRight,
                      child: Wrap(spacing: 2, children: actions),
                    ),
                  ],
                );
              }
              return Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  _ClipPreview(clip: clip),
                  const SizedBox(width: 12),
                  Expanded(child: details),
                  ...actions,
                ],
              );
            },
          ),
        ),
      ),
    );
  }
}

class _ClipPreview extends StatelessWidget {
  const _ClipPreview({required this.clip});

  final ClipItem clip;

  @override
  Widget build(BuildContext context) {
    if (clip.kind == ClipKind.color) {
      if (parseHexColor(clip.text) case final swatch?) {
        return Tooltip(
          message: 'Colour ${clip.text?.trim()}',
          child: Container(
            key: Key('color-swatch-${clip.id}'),
            width: 40,
            height: 40,
            decoration: BoxDecoration(
              color: swatch,
              shape: BoxShape.circle,
              border: Border.all(color: Colors.white24, width: 2),
            ),
          ),
        );
      }
    }
    if (clip.kind == ClipKind.image && clip.dataBase64 != null) {
      final bytes = thumbnailBytes(clip);
      // Decode at thumbnail size: a full-resolution decode of a 5K
      // screenshot is ~59 MB of pixels for a 56 px square.
      final cacheSize = (56 * MediaQuery.devicePixelRatioOf(context)).ceil();
      return ClipRRect(
        borderRadius: BorderRadius.circular(8),
        child: Image.memory(
          bytes,
          width: 56,
          height: 56,
          cacheWidth: cacheSize,
          gaplessPlayback: true,
          fit: BoxFit.cover,
          errorBuilder: (_, _, _) =>
              const _KindAvatar(label: 'I', tooltip: 'Image'),
        ),
      );
    }
    return _KindAvatar(
      label: clip.kind.label.characters.first,
      tooltip: clip.kind.label,
    );
  }
}

class _KindAvatar extends StatelessWidget {
  const _KindAvatar({required this.label, required this.tooltip});

  final String label;
  final String tooltip;

  @override
  Widget build(BuildContext context) => Tooltip(
    message: tooltip,
    child: CircleAvatar(child: Text(label)),
  );
}

class _MetaChip extends StatelessWidget {
  const _MetaChip({super.key, required this.label, this.tooltip, this.color});

  final String label;
  final String? tooltip;

  /// Accent for emphasised chips (e.g. pinned); defaults to the neutral tone.
  final Color? color;

  @override
  Widget build(BuildContext context) {
    final chip = _chip(context);
    final message = tooltip;
    return message == null ? chip : Tooltip(message: message, child: chip);
  }

  Widget _chip(BuildContext context) {
    final accent = color;
    final style = Theme.of(context).textTheme.labelSmall;
    return DecoratedBox(
      decoration: BoxDecoration(
        color: accent == null
            ? Theme.of(context).colorScheme.surfaceContainerHighest
            : accent.withValues(alpha: 0.18),
        border: accent == null ? null : Border.all(color: accent),
        borderRadius: BorderRadius.circular(999),
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
        child: Text(
          label,
          style: accent == null
              ? style
              : style?.copyWith(color: accent, fontWeight: FontWeight.w600),
        ),
      ),
    );
  }
}

class _StatusBanner extends StatelessWidget {
  const _StatusBanner({required this.message, required this.isError});

  final String message;
  final bool isError;

  @override
  Widget build(BuildContext context) => Tooltip(
    message: isError
        ? 'Something needs attention. Clipboard contents are never shown in '
              'errors.'
        : 'What ClipTown last did with your clipboard. History is encrypted '
              'on this device.',
    child: DecoratedBox(
      decoration: BoxDecoration(
        color: isError ? const Color(0xff4a1721) : const Color(0xff10243a),
        borderRadius: BorderRadius.circular(10),
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
        child: Row(
          children: <Widget>[
            Icon(isError ? Icons.lock : Icons.privacy_tip_outlined, size: 18),
            const SizedBox(width: 8),
            Expanded(
              child: Text(message, key: const Key('capture-status-message')),
            ),
          ],
        ),
      ),
    ),
  );
}

class _EmptyHistory extends StatelessWidget {
  const _EmptyHistory({required this.hasQuery});

  final bool hasQuery;

  @override
  Widget build(BuildContext context) => Center(
    child: Column(
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        const Icon(Icons.content_paste_search, size: 52),
        const SizedBox(height: 12),
        Text(
          hasQuery
              ? 'No clips match this search.'
              : 'No clipboard history yet.',
          key: const Key('empty-history'),
          style: Theme.of(context).textTheme.titleMedium,
        ),
        const SizedBox(height: 6),
        Text(
          hasQuery
              ? 'Try a different search or clear a filter.'
              : 'Copy something and it appears here, or add a local clip.',
        ),
      ],
    ),
  );
}

enum _ClipAction {
  rename,
  editText,
  tags,
  collection,
  plainText,
  trim,
  prettyJson,
  uppercase,
  lowercase,
  sortUniqueLines,
  delete,
}

class _PrivacySettingsResult {
  const _PrivacySettingsResult({
    this.captureSensitive,
    this.ignoredApplications,
    this.historyLimit,
    this.clearUnpinned = false,
  });

  final bool? captureSensitive;
  final String? ignoredApplications;
  final int? historyLimit;
  final bool clearUnpinned;
}

String _formatTimestamp(DateTime timestamp) {
  final local = timestamp.toLocal();
  String two(int value) => value.toString().padLeft(2, '0');
  return '${local.year}-${two(local.month)}-${two(local.day)} '
      '${two(local.hour)}:${two(local.minute)}';
}

@immutable
class _KeyBinding {
  const _KeyBinding(this.activator, this.onKey, {this.when});

  final ShortcutActivator activator;
  final VoidCallback onKey;

  /// Extra condition; when false the key is left for the focused widget.
  final bool Function()? when;
}

/// The message shown for a failed operation. Only messages known to be fixed
/// strings are surfaced; anything else (e.g. a JSON decode error that quotes
/// its input) could contain clipboard content and is replaced.
@visibleForTesting
String userFacingFailure(Object error) => switch (error) {
  ClipInputException(:final message) => message,
  PlatformException(code: 'requires_approval') =>
    'Approve ClipTown in System Settings → General → Login Items to finish '
        'turning on Open at login.',
  PlatformException(code: 'unsupported') =>
    'Open at login needs macOS 13 or later.',
  _ => 'The operation failed without exposing clipboard data.',
};

/// App bar brand mark: the ClipTown icon beside the name.
class _AppTitle extends StatelessWidget {
  const _AppTitle();

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, constraints) =>
        _row(context, showTagline: constraints.maxWidth >= 220),
  );

  Widget _row(BuildContext context, {required bool showTagline}) => Row(
    mainAxisSize: MainAxisSize.min,
    children: <Widget>[
      Tooltip(
        message: 'ClipTown — private, searchable clipboard history',
        child: ClipRRect(
          borderRadius: BorderRadius.circular(7),
          child: Image.asset(
            'assets/icon/app_icon_256.png',
            key: const Key('app-logo'),
            width: 30,
            height: 30,
            filterQuality: FilterQuality.medium,
            semanticLabel: 'ClipTown logo',
          ),
        ),
      ),
      const SizedBox(width: 10),
      const Flexible(
        child: Text('ClipTown', maxLines: 1, overflow: TextOverflow.clip),
      ),
      if (showTagline) const SizedBox(width: 12),
      // Item 11: the tagline sits beside the name, small, left of the
      // app-bar actions (Bluetooth first), instead of on its own line.
      if (showTagline)
        Flexible(
          flex: 3,
          child: Tooltip(
            key: const Key('security-boundary-copy'),
            message:
                'History is stored only on this device. Likely secrets are '
                'skipped by default. Anything sent over the internet is '
                'encrypted.',
            child: Text(
              'Your clipboard, private and useful.',
              key: const Key('app-headline'),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: Theme.of(context).textTheme.bodySmall?.copyWith(
                color: Theme.of(context).colorScheme.onSurfaceVariant,
              ),
            ),
          ),
        ),
    ],
  );
}

/// A history row that reuses its built widget while its inputs are unchanged
/// (item 9).
///
/// [memoKey] captures everything the row renders (the immutable clip,
/// selection, queue state and the minute used for relative times). When the
/// list rebuilds for an unrelated change, the row returns the same widget
/// instance and Flutter skips its subtree.
class _MemoRow extends StatefulWidget {
  const _MemoRow({super.key, required this.memoKey, required this.builder});

  final Object memoKey;
  final WidgetBuilder builder;

  @override
  State<_MemoRow> createState() => _MemoRowState();
}

class _MemoRowState extends State<_MemoRow> {
  Object? _cachedKey;
  Widget? _cached;

  @override
  Widget build(BuildContext context) {
    final cached = _cached;
    if (cached != null && _cachedKey == widget.memoKey) return cached;
    _cachedKey = widget.memoKey;
    return _cached = widget.builder(context);
  }
}

/// Background of the clip viewer: lighter and bluer than the rows and the
/// page, so the open clip stands out from the dimmed history behind it.
const Color clipViewerBackground = Color(0xff1d3358);

/// The whole clip in a modal (item 7), opened by a double-click or a click on
/// the selected row. Sized to its content between 50% and 80% of the window
/// width, and at most 75% of its height; long lines stay whole and the text
/// scrolls down and sideways. Esc or a click outside closes it.
class _ClipViewerDialog extends StatefulWidget {
  const _ClipViewerDialog({required this.clip, required this.onCopy});

  final ClipItem clip;
  final VoidCallback onCopy;

  @override
  State<_ClipViewerDialog> createState() => _ClipViewerDialogState();
}

class _ClipViewerDialogState extends State<_ClipViewerDialog> {
  final ScrollController _vertical = ScrollController();
  final ScrollController _horizontal = ScrollController();
  final TextEditingController _search = TextEditingController();
  final FocusNode _searchFocus = FocusNode(debugLabel: 'clip-viewer-search');

  /// Long lines may run this far past the visible width (sideways scroll),
  /// then they wrap.
  static const double overscrollFactor = 1.2;

  /// Highlighting thousands of matches would only slow the dialog down.
  static const int maxMatches = 2000;

  late final String _text = _initialText();
  List<int> _matches = const <int>[];
  int _current = 0;
  double _wrapWidth = 0;
  TextStyle? _style;

  @override
  void dispose() {
    _vertical.dispose();
    _horizontal.dispose();
    _search.dispose();
    _searchFocus.dispose();
    super.dispose();
  }

  String _initialText() {
    final text = widget.clip.text ?? widget.clip.summary;
    if (text.length <= maxPreviewCharacters) return text;
    final cut = safePreviewCut(text, maxPreviewCharacters);
    return '${text.substring(0, cut)}\n… ${text.length - cut} more characters '
        '(copy the clip to get all of it)';
  }

  void _onQueryChanged(String query) {
    final needle = query.toLowerCase();
    final matches = <int>[];
    if (needle.isNotEmpty) {
      final haystack = _text.toLowerCase();
      var from = 0;
      while (matches.length < maxMatches) {
        final at = haystack.indexOf(needle, from);
        if (at < 0) break;
        matches.add(at);
        from = at + needle.length;
      }
    }
    setState(() {
      _matches = matches;
      _current = 0;
    });
    _revealCurrent();
  }

  void _step(int delta) {
    if (_matches.isEmpty) return;
    setState(() {
      _current = (_current + delta) % _matches.length;
      if (_current < 0) _current += _matches.length;
    });
    _revealCurrent();
  }

  TextSpan _span(TextStyle style) {
    final length = _search.text.length;
    if (_matches.isEmpty || length == 0) {
      return TextSpan(text: _text, style: style);
    }
    final children = <TextSpan>[];
    var at = 0;
    for (final (index, start) in _matches.indexed) {
      if (start > at) children.add(TextSpan(text: _text.substring(at, start)));
      final current = index == _current;
      children.add(
        TextSpan(
          text: _text.substring(start, start + length),
          style: TextStyle(
            color: Colors.black,
            backgroundColor: current
                ? const Color(0xffff9f1c)
                : const Color(0xfffff176),
          ),
        ),
      );
      at = start + length;
    }
    if (at < _text.length) children.add(TextSpan(text: _text.substring(at)));
    return TextSpan(style: style, children: children);
  }

  /// Scrolls (both ways) so the current match is in view.
  void _revealCurrent() {
    if (_matches.isEmpty) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final style = _style;
      if (!mounted ||
          style == null ||
          !_vertical.hasClients ||
          !_horizontal.hasClients) {
        return;
      }
      final start = _matches[_current];
      final painter = TextPainter(
        text: TextSpan(text: _text, style: style),
        textDirection: Directionality.of(context),
        textScaler: MediaQuery.textScalerOf(context),
      )..layout(maxWidth: _wrapWidth);
      final boxes = painter.getBoxesForSelection(
        TextSelection(
          baseOffset: start,
          extentOffset: start + _search.text.length,
        ),
      );
      painter.dispose();
      if (boxes.isEmpty) return;
      final box = boxes.first;
      void reveal(ScrollController controller, double from, double to) {
        final position = controller.position;
        final view = position.viewportDimension;
        final offset = position.pixels;
        if (from >= offset && to <= offset + view) return;
        final target = (from - view / 3).clamp(0.0, position.maxScrollExtent);
        controller.jumpTo(target);
      }

      reveal(_vertical, box.top, box.bottom);
      reveal(_horizontal, box.left, box.right);
    });
  }

  @override
  Widget build(BuildContext context) {
    final clip = widget.clip;
    final theme = Theme.of(context);
    final window = MediaQuery.sizeOf(context);
    final minWidth = window.width * 0.5;
    final maxWidth = window.width * 0.8;
    final maxHeight = window.height * 0.75;
    const padding = 20.0;
    const textRightPadding = 16.0;

    final style = theme.textTheme.bodyMedium!.merge(
      clip.kind == ClipKind.code
          ? const TextStyle(fontFamily: 'monospace')
          : null,
    );
    _style = style;
    final image = clip.kind == ClipKind.image && clip.dataBase64 != null;
    // Natural (unwrapped) width of the text decides the dialog width,
    // clamped to 50%..80% of the window.
    final painter = TextPainter(
      text: TextSpan(text: _text, style: style),
      textDirection: Directionality.of(context),
      textScaler: MediaQuery.textScalerOf(context),
    )..layout();
    final natural = painter.width;
    painter.dispose();
    final width = image
        ? maxWidth
        : (natural + padding * 2 + textRightPadding + 1).clamp(
            minWidth,
            maxWidth,
          );

    final Widget body;
    if (image) {
      body = Center(
        child: Image.memory(
          base64Decode(clip.dataBase64!),
          fit: BoxFit.contain,
          gaplessPlayback: true,
        ),
      );
    } else {
      body = LayoutBuilder(
        builder: (context, constraints) {
          final visible = constraints.maxWidth - textRightPadding;
          // Wrap where the line would run more than 20% past the edge.
          _wrapWidth = (natural + 1).clamp(0.0, visible * overscrollFactor);
          return Scrollbar(
            controller: _vertical,
            thumbVisibility: true,
            child: Scrollbar(
              key: const Key('clip-viewer-horizontal-scrollbar'),
              controller: _horizontal,
              thumbVisibility: true,
              notificationPredicate: (notification) => notification.depth == 1,
              child: SingleChildScrollView(
                key: const Key('clip-viewer-vertical'),
                controller: _vertical,
                primary: false,
                child: SingleChildScrollView(
                  key: const Key('clip-viewer-horizontal'),
                  controller: _horizontal,
                  scrollDirection: Axis.horizontal,
                  primary: false,
                  child: Padding(
                    padding: const EdgeInsets.only(
                      right: textRightPadding,
                      bottom: 16,
                    ),
                    child: SizedBox(
                      width: _wrapWidth,
                      child: SelectableText.rich(
                        _span(style),
                        key: const Key('clip-viewer-text'),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          );
        },
      );
    }

    final query = _search.text;
    final searchBar = CallbackShortcuts(
      bindings: <ShortcutActivator, VoidCallback>{
        const SingleActivator(LogicalKeyboardKey.enter): () => _step(1),
        const SingleActivator(LogicalKeyboardKey.enter, shift: true): () =>
            _step(-1),
        const SingleActivator(LogicalKeyboardKey.arrowDown): () => _step(1),
        const SingleActivator(LogicalKeyboardKey.arrowUp): () => _step(-1),
      },
      child: TextField(
        key: const Key('clip-viewer-search'),
        controller: _search,
        focusNode: _searchFocus,
        autofocus: true,
        onChanged: _onQueryChanged,
        decoration: InputDecoration(
          isDense: true,
          prefixIcon: const Icon(Icons.search, size: 20),
          hintText: 'Find in this clip',
          suffixIcon: query.isEmpty
              ? null
              : Row(
                  mainAxisSize: MainAxisSize.min,
                  children: <Widget>[
                    Text(
                      _matches.isEmpty
                          ? 'No matches'
                          : '${_current + 1} of ${_matches.length}'
                                '${_matches.length >= maxMatches ? '+' : ''}',
                      key: const Key('clip-viewer-match-count'),
                      style: theme.textTheme.bodySmall,
                    ),
                    IconButton(
                      key: const Key('clip-viewer-previous'),
                      tooltip: 'Previous match (Shift+Return)',
                      icon: const Icon(Icons.keyboard_arrow_up),
                      onPressed: _matches.isEmpty ? null : () => _step(-1),
                    ),
                    IconButton(
                      key: const Key('clip-viewer-next'),
                      tooltip: 'Next match (Return)',
                      icon: const Icon(Icons.keyboard_arrow_down),
                      onPressed: _matches.isEmpty ? null : () => _step(1),
                    ),
                  ],
                ),
        ),
      ),
    );

    return Dialog(
      key: const Key('clip-viewer'),
      backgroundColor: clipViewerBackground,
      surfaceTintColor: Colors.transparent,
      insetPadding: EdgeInsets.zero,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(14),
        side: BorderSide(color: theme.colorScheme.primary, width: 1.5),
      ),
      child: ConstrainedBox(
        key: const Key('clip-viewer-panel'),
        constraints: BoxConstraints(
          minWidth: width,
          maxWidth: width,
          maxHeight: maxHeight,
        ),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(padding, 14, padding, padding),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              Row(
                children: <Widget>[
                  Expanded(
                    child: Text(
                      clip.title,
                      key: const Key('clip-viewer-title'),
                      style: theme.textTheme.titleMedium,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                  Text(
                    '${clip.kind.label} · ${clipSizeLabel(text: clip.text, byteLength: clip.byteLength)}',
                    style: theme.textTheme.bodySmall,
                  ),
                  const SizedBox(width: 8),
                  IconButton(
                    key: const Key('clip-viewer-copy'),
                    tooltip: 'Copy',
                    icon: const Icon(Icons.copy),
                    onPressed: () {
                      Navigator.of(context).pop();
                      widget.onCopy();
                    },
                  ),
                  IconButton(
                    key: const Key('clip-viewer-close'),
                    tooltip: 'Close (Esc)',
                    icon: const Icon(Icons.close),
                    onPressed: () => Navigator.of(context).pop(),
                  ),
                ],
              ),
              if (!image) ...<Widget>[const SizedBox(height: 8), searchBar],
              const SizedBox(height: 10),
              Flexible(child: body),
            ],
          ),
        ),
      ),
    );
  }
}

/// Brand pink used to make pinned clips stand out (icon, chip, row edge).
const Color pinnedAccent = Color(0xffff2e97);

/// Below this body height (phones) the header scrolls with the list instead
/// of being pinned, so the clips keep room.
const double pinnedHeaderMinHeight = 560;
