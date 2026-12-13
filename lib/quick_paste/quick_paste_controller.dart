import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart' show KeyEventResult;

import '../history/clip_item.dart';
import '../history/feed/clip_feed.dart';
import '../src/clip_store.dart';

/// How the quick-paste panel was opened.
enum QuickPasteTrigger {
  /// Control+Shift+V (item 5).
  shortcut,

  /// The first ordinary paste after a clip arrived from another machine
  /// (item 6). Happens at most once per arrival.
  surprise,
}

/// Shows and hides the floating panel. macOS uses a native channel (a
/// borderless, transparent, floating window that hands focus back to the
/// previous app); tests use a fake.
abstract interface class QuickPastePanelPort {
  /// Shows the panel. Returns whether ClipTown's own window was the key
  /// window before (then focus stays in ClipTown on exit).
  Future<bool> enter();

  /// Restores the main window. With [returnFocus], re-activates the app that
  /// was frontmost before [enter] so a ⌘V pastes there.
  Future<void> exit({required bool returnFocus});
}

/// The quick-paste state machine (items 5 and 6).
///
/// States: closed (armed or not) and open. Invariants, tested in
/// `test/quick_paste_controller_test.dart`:
/// - At most [size] unique items are offered, most recent first; fewer when
///   history is short; the panel never opens on an empty history.
/// - The selection index is always within the offered items.
/// - A surprise is consumed by the first open after it was armed, whether the
///   user picks or cancels; a local copy in between cancels it.
/// - Choosing copies exactly the item shown at that position, even if
///   history changed while the panel was open (items are a snapshot).
final class QuickPasteController extends ChangeNotifier {
  QuickPasteController({
    required this.store,
    required this.copy,
    this.panel,
    DateTime Function()? clock,
  }) : _clock = clock ?? DateTime.now {
    _localSubscription = store.localEvents.listen(_onLocalEvent);
  }

  static const int size = 5;

  /// Arrivals older than this (e.g. a cloud backfill) never surprise.
  static const Duration freshArrival = Duration(minutes: 10);

  final ClipStore store;
  final Future<void> Function(ClipItem clip) copy;
  final QuickPastePanelPort? panel;
  final DateTime Function() _clock;
  late final StreamSubscription<ClipSourceEvent> _localSubscription;

  bool _open = false;
  List<ClipItem> _items = const <ClipItem>[];
  int _index = 0;
  QuickPasteTrigger? _trigger;
  bool _returnFocus = true;
  String? _armedId;
  DateTime? _armedAt;
  bool _busy = false;

  bool get isOpen => _open;
  List<ClipItem> get items => _items;
  int get index => _index;
  QuickPasteTrigger? get trigger => _trigger;

  /// Whether the next ordinary paste should open the panel instead (item 6).
  bool get armed => _armedId != null;
  String? get armedClipId => _armedId;

  /// Arms the one-time surprise for clips that just arrived from another
  /// machine. Stale arrivals (a backfill) are ignored.
  void noteArrivals(Iterable<FeedEntry> entries) {
    final now = _clock();
    FeedEntry? newest;
    for (final entry in entries) {
      if (entry.origin == ClipOrigin.memory ||
          entry.origin == ClipOrigin.sqlite) {
        continue;
      }
      if (now.difference(entry.item.createdAt) > freshArrival) continue;
      if (newest == null ||
          entry.item.createdAt.isAfter(newest.item.createdAt)) {
        newest = entry;
      }
    }
    if (newest == null) return;
    _armedId = newest.id;
    _armedAt = now;
    notifyListeners();
  }

  void disarm() {
    if (_armedId == null) return;
    _armedId = null;
    _armedAt = null;
    notifyListeners();
  }

  /// A local copy after the arrival means the next paste is meant for that
  /// copy: the surprise no longer applies.
  void _onLocalEvent(ClipSourceEvent event) {
    final armedAt = _armedAt;
    if (armedAt == null || event is! ClipSourceUpsert) return;
    for (final clip in event.items) {
      if (clip.id == _armedId) continue;
      if (!clip.lastUsedAt.isBefore(armedAt) ||
          !clip.createdAt.isBefore(armedAt)) {
        disarm();
        return;
      }
    }
  }

  /// Opens the panel. Returns false (and stays closed) when there is
  /// nothing to offer. Pressing the shortcut again while open moves on.
  Future<bool> open(QuickPasteTrigger trigger) async {
    if (_open) {
      move(1);
      return true;
    }
    if (_busy) return false;
    // An arrival is shown first and consumed by this open, whichever way it
    // was opened and whatever happens next (exactly once).
    final surpriseId = _armedId;
    disarm();
    final items = _offer(surpriseId);
    if (items.isEmpty) return false;
    _items = List<ClipItem>.unmodifiable(items);
    _index = 0;
    _trigger = trigger;
    _open = true;
    notifyListeners();
    _busy = true;
    try {
      final wasFocused = await panel?.enter() ?? false;
      _returnFocus = !wasFocused;
    } on Object {
      _returnFocus = true;
    } finally {
      _busy = false;
    }
    return true;
  }

  List<ClipItem> _offer(String? surpriseId) {
    final recent = store.mostRecent(size + 1);
    final offered = <ClipItem>[];
    if (surpriseId != null) {
      final arrival = store.clips.where((clip) => clip.id == surpriseId);
      if (arrival.isNotEmpty) offered.add(arrival.first);
    }
    for (final clip in recent) {
      if (offered.length == size) break;
      if (offered.any((existing) => existing.id == clip.id)) continue;
      offered.add(clip);
    }
    return offered;
  }

  /// Moves the selection, wrapping around (the carousel).
  void move(int delta) {
    if (!_open || _items.isEmpty) return;
    _index = (_index + delta) % _items.length;
    if (_index < 0) _index += _items.length;
    notifyListeners();
  }

  /// Copies the item at [number] (1-based) or the selected one, then closes.
  Future<bool> choose([int? number]) async {
    if (!_open) return false;
    final position = number == null ? _index : number - 1;
    if (position < 0 || position >= _items.length) return false;
    final clip = _items[position];
    _index = position;
    var copied = true;
    try {
      await copy(clip);
    } on Object {
      copied = false;
    }
    await _close();
    return copied;
  }

  Future<void> dismiss() => _close();

  Future<void> _close() async {
    if (!_open) return;
    _open = false;
    _trigger = null;
    notifyListeners();
    try {
      await panel?.exit(returnFocus: _returnFocus);
    } on Object {
      // The panel is best effort; the main window can always be reopened.
    }
  }

  /// Keys while open: 1–5 choose, arrows move, Return chooses, Escape closes.
  KeyEventResult handleKey(KeyEvent event) {
    if (!_open || event is KeyUpEvent) return KeyEventResult.ignored;
    final key = event.logicalKey;
    final digit = _digits[key];
    if (digit != null) {
      if (event is KeyDownEvent && digit <= _items.length) {
        unawaited(choose(digit));
      }
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.arrowRight ||
        key == LogicalKeyboardKey.arrowDown ||
        key == LogicalKeyboardKey.tab) {
      move(1);
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.arrowLeft ||
        key == LogicalKeyboardKey.arrowUp) {
      move(-1);
      return KeyEventResult.handled;
    }
    if (event is! KeyDownEvent) return KeyEventResult.handled;
    if (key == LogicalKeyboardKey.enter ||
        key == LogicalKeyboardKey.numpadEnter ||
        key == LogicalKeyboardKey.space) {
      unawaited(choose());
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.escape) {
      unawaited(dismiss());
      return KeyEventResult.handled;
    }
    return KeyEventResult.handled;
  }

  static final Map<LogicalKeyboardKey, int> _digits = <LogicalKeyboardKey, int>{
    LogicalKeyboardKey.digit1: 1,
    LogicalKeyboardKey.digit2: 2,
    LogicalKeyboardKey.digit3: 3,
    LogicalKeyboardKey.digit4: 4,
    LogicalKeyboardKey.digit5: 5,
    LogicalKeyboardKey.numpad1: 1,
    LogicalKeyboardKey.numpad2: 2,
    LogicalKeyboardKey.numpad3: 3,
    LogicalKeyboardKey.numpad4: 4,
    LogicalKeyboardKey.numpad5: 5,
  };

  @override
  void dispose() {
    unawaited(_localSubscription.cancel());
    super.dispose();
  }
}
