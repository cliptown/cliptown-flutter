import 'dart:async';

import 'package:rxdart/rxdart.dart';

import '../../src/clip_store_types.dart';
import '../clip_item.dart';
import '../storage/local_clip_database.dart' show clipContentSha256;
import '../text_dedupe.dart';

/// Where a clip came from. Declaration order is priority: when the same clip
/// (by id, or by content) is known to several origins, the earliest wins.
///
/// - [memory]: the in-memory window of local history (ClipStore).
/// - [sqlite]: local rows loaded outside that window (older pages, search).
/// - [bluetooth]: a nearby device.
/// - [d1], [neon]: the cloud copies (D1 primary, Neon archive).
enum ClipOrigin { memory, sqlite, bluetooth, d1, neon }

/// Origins that are this device's own history.
const Set<ClipOrigin> localOrigins = <ClipOrigin>{
  ClipOrigin.memory,
  ClipOrigin.sqlite,
};

/// One change reported by a source. Sources emit these on a stream; the
/// feed merges every source (RxDart) and reduces them into one ordered view.
sealed class ClipSourceEvent {
  const ClipSourceEvent(this.origin);
  final ClipOrigin origin;
}

/// Replaces everything [origin] contributed with [items].
final class ClipSourceReset extends ClipSourceEvent {
  const ClipSourceReset(super.origin, this.items);
  final List<ClipItem> items;
}

/// Adds or replaces [items] (matched by id) for [origin].
final class ClipSourceUpsert extends ClipSourceEvent {
  const ClipSourceUpsert(super.origin, this.items);
  final List<ClipItem> items;
}

/// Removes [ids] from [origin].
final class ClipSourceRemove extends ClipSourceEvent {
  const ClipSourceRemove(super.origin, this.ids);
  final Set<String> ids;
}

/// A visible clip: the winning copy plus every origin that holds the same
/// content (used to tell whether an item is backed up to D1 and Neon).
final class FeedEntry {
  const FeedEntry({
    required this.item,
    required this.origin,
    required this.presentIn,
    required this.contentKey,
  });

  final ClipItem item;
  final ClipOrigin origin;
  final Set<ClipOrigin> presentIn;
  final String contentKey;

  String get id => item.id;
  bool get isLocal => presentIn.any(localOrigins.contains);
  bool get backedUpEverywhere =>
      presentIn.contains(ClipOrigin.d1) && presentIn.contains(ClipOrigin.neon);
}

/// What changed in one emission, by id. Lets a list widget update only the
/// rows involved instead of diffing (or rebuilding) the whole list.
final class ClipFeedDiff {
  const ClipFeedDiff({
    this.inserted = const <String>[],
    this.removed = const <String>[],
    this.updated = const <String>[],
  });

  final List<String> inserted;
  final List<String> removed;
  final List<String> updated;

  bool get isEmpty => inserted.isEmpty && removed.isEmpty && updated.isEmpty;
}

/// An immutable, ordered view of every source.
final class ClipFeedSnapshot {
  ClipFeedSnapshot._(this.revision, this.entries, this.diff);

  static final ClipFeedSnapshot empty = ClipFeedSnapshot._(
    0,
    const <FeedEntry>[],
    const ClipFeedDiff(),
  );

  final int revision;

  /// In display order (newest capture first; see [compareDisplayOrder]).
  final List<FeedEntry> entries;
  final ClipFeedDiff diff;

  Map<String, FeedEntry>? _byId;
  FeedEntry? operator [](String id) =>
      (_byId ??= <String, FeedEntry>{for (final e in entries) e.id: e})[id];

  List<ClipItem> get items => <ClipItem>[for (final e in entries) e.item];
}

typedef _Member = (ClipOrigin, String);

/// Deterministic, incremental reducer behind [ClipFeed].
///
/// Invariants (checked by `test/clip_feed_test.dart`):
/// 1. Visible ids are unique: an id held by a higher-priority origin hides
///    that id in every lower one, even if the content differs (a local edit
///    beats a stale cloud copy).
/// 2. Visible content is unique: copies with the same content key collapse to
///    one entry, the highest-priority copy; [FeedEntry.presentIn] lists all.
/// 3. [ClipFeedSnapshot.entries] is always sorted by [compareDisplayOrder];
///    an item never moves because another source reported it.
/// 4. Applying the same events in any batching yields the same entries.
///
/// Cost per event is O(k log n) comparisons for k touched items (plus one
/// list copy per emission), never a full re-sort.
final class ClipFeedReducer {
  final Map<ClipOrigin, Map<String, ClipItem>> _byOrigin =
      <ClipOrigin, Map<String, ClipItem>>{
        for (final origin in ClipOrigin.values) origin: <String, ClipItem>{},
      };
  final Map<_Member, String> _memberKey = <_Member, String>{};
  final Map<String, Set<_Member>> _groups = <String, Set<_Member>>{};
  final Map<String, FeedEntry> _entryByKey = <String, FeedEntry>{};
  final List<FeedEntry> _ordered = <FeedEntry>[];
  int _revision = 0;

  static final Expando<String> _keyCache = Expando<String>('clip-content-key');

  /// Text dedupes by its normalised text; images and files by a digest.
  /// Cached per (immutable) item, so a large image is hashed once.
  static String contentKey(ClipItem item) => _keyCache[item] ??=
      clipTextKey(item) ?? 'sha256:${clipContentSha256(item)}';

  ClipFeedSnapshot snapshot = ClipFeedSnapshot.empty;

  /// Applies [events] as one batch and returns the new snapshot (the same
  /// object if nothing visible changed).
  ClipFeedSnapshot applyAll(Iterable<ClipSourceEvent> events) {
    final touched = <String>{};
    for (final event in events) {
      switch (event) {
        case ClipSourceReset(:final origin, :final items):
          final next = <String>{for (final item in items) item.id};
          for (final id in _byOrigin[origin]!.keys.toList()) {
            if (!next.contains(id)) _detach(origin, id, touched);
          }
          for (final item in items) {
            _attach(origin, item, touched);
          }
        case ClipSourceUpsert(:final origin, :final items):
          for (final item in items) {
            _attach(origin, item, touched);
          }
        case ClipSourceRemove(:final origin, :final ids):
          for (final id in ids) {
            _detach(origin, id, touched);
          }
      }
    }
    if (touched.isEmpty) return snapshot;

    final inserted = <String>[];
    final removed = <String>[];
    final updated = <String>[];
    // Remove every touched entry first, then insert the new winners, so an
    // id that moves between content groups is reported once, as an update.
    final oldById = <String, FeedEntry>{};
    final oldByKey = <String, FeedEntry>{};
    for (final key in touched) {
      final old = _entryByKey.remove(key);
      if (old == null) continue;
      _removeOrdered(old);
      oldById[old.id] = old;
      oldByKey[key] = old;
    }
    final newById = <String, FeedEntry>{};
    for (final key in touched) {
      final winner = _winner(key, oldByKey[key]);
      if (winner == null) continue;
      _entryByKey[key] = winner;
      _insertOrdered(winner);
      newById[winner.id] = winner;
    }
    for (final MapEntry(key: id, value: entry) in newById.entries) {
      final old = oldById.remove(id);
      if (old == null) {
        inserted.add(id);
      } else if (!identical(old.item, entry.item) ||
          old.origin != entry.origin ||
          !_sameSet(old.presentIn, entry.presentIn)) {
        updated.add(id);
      }
    }
    removed.addAll(oldById.keys);
    final diff = ClipFeedDiff(
      inserted: inserted,
      removed: removed,
      updated: updated,
    );
    if (diff.isEmpty) return snapshot;
    _revision += 1;
    return snapshot = ClipFeedSnapshot._(
      _revision,
      List<FeedEntry>.unmodifiable(_ordered),
      diff,
    );
  }

  ClipFeedSnapshot apply(ClipSourceEvent event) =>
      applyAll(<ClipSourceEvent>[event]);

  void _attach(ClipOrigin origin, ClipItem item, Set<String> touched) {
    final items = _byOrigin[origin]!;
    final previous = items[item.id];
    if (identical(previous, item)) return;
    final member = (origin, item.id);
    final key = contentKey(item);
    final oldKey = _memberKey[member];
    if (oldKey != null && oldKey != key) {
      _groups[oldKey]?.remove(member);
      if (_groups[oldKey]?.isEmpty ?? false) _groups.remove(oldKey);
      touched.add(oldKey);
    }
    items[item.id] = item;
    _memberKey[member] = key;
    (_groups[key] ??= <_Member>{}).add(member);
    touched.add(key);
    // A new id here may hide (or a changed copy un-hide) the same id in the
    // other origins: their groups need a new winner too.
    if (previous == null) _touchSameId(origin, item.id, touched);
  }

  void _detach(ClipOrigin origin, String id, Set<String> touched) {
    if (_byOrigin[origin]!.remove(id) == null) return;
    final member = (origin, id);
    final key = _memberKey.remove(member);
    if (key != null) {
      _groups[key]?.remove(member);
      if (_groups[key]?.isEmpty ?? false) _groups.remove(key);
      touched.add(key);
    }
    _touchSameId(origin, id, touched);
  }

  void _touchSameId(ClipOrigin origin, String id, Set<String> touched) {
    for (final other in ClipOrigin.values) {
      if (other == origin) continue;
      final key = _memberKey[(other, id)];
      if (key != null) touched.add(key);
    }
  }

  bool _hidden(_Member member) {
    final (origin, id) = member;
    for (final higher in ClipOrigin.values) {
      if (higher.index >= origin.index) return false;
      if (_byOrigin[higher]!.containsKey(id)) return true;
    }
    return false;
  }

  FeedEntry? _winner(String key, FeedEntry? previous) {
    final group = _groups[key];
    if (group == null || group.isEmpty) return null;
    _Member? best;
    ClipItem? bestItem;
    final presentIn = <ClipOrigin>{};
    for (final member in group) {
      final (origin, id) = member;
      presentIn.add(origin);
      if (_hidden(member)) continue;
      final item = _byOrigin[origin]![id]!;
      if (best == null ||
          origin.index < best.$1.index ||
          (origin == best.$1 && _earlier(item, bestItem!))) {
        best = member;
        bestItem = item;
      }
    }
    if (best == null) return null;
    final presence = Set<ClipOrigin>.unmodifiable(presentIn);
    if (previous != null &&
        identical(previous.item, bestItem) &&
        _sameSet(previous.presentIn, presence)) {
      return previous;
    }
    return FeedEntry(
      item: bestItem!,
      origin: best.$1,
      presentIn: presence,
      contentKey: key,
    );
  }

  /// Within one origin, the first capture of duplicated content wins.
  static bool _earlier(ClipItem a, ClipItem b) {
    final byTime = a.createdAt.compareTo(b.createdAt);
    return byTime != 0 ? byTime < 0 : a.id.compareTo(b.id) < 0;
  }

  static int _compare(FeedEntry a, FeedEntry b) =>
      compareDisplayOrder(a.item, b.item);

  int _lowerBound(FeedEntry entry) {
    var low = 0;
    var high = _ordered.length;
    while (low < high) {
      final mid = (low + high) >> 1;
      if (_compare(_ordered[mid], entry) < 0) {
        low = mid + 1;
      } else {
        high = mid;
      }
    }
    return low;
  }

  void _insertOrdered(FeedEntry entry) =>
      _ordered.insert(_lowerBound(entry), entry);

  void _removeOrdered(FeedEntry entry) {
    final index = _lowerBound(entry);
    if (index < _ordered.length && identical(_ordered[index], entry)) {
      _ordered.removeAt(index);
      return;
    }
    // Unreachable while invariant 3 holds; kept as a safe fallback.
    _ordered.removeWhere((candidate) => identical(candidate, entry));
  }

  static bool _sameSet(Set<ClipOrigin> a, Set<ClipOrigin> b) =>
      a.length == b.length && a.containsAll(b);
}

/// Merges any number of clip sources into one ordered, deduplicated stream.
///
/// ```text
///  store (memory) ─┐
///  sqlite pages ───┤  mergeMap   burst batch   reduce         replay
///  bluetooth ──────┼──────────► (frame) ──────► + distinct ──► snapshots
///  D1 / Neon ──────┘                                          └► remoteArrivals
/// ```
///
/// Sources can be attached at any time (e.g. cloud sync after sign-in).
/// Events arriving within one [frame] are reduced as one batch, so a burst of
/// thousands of rows from a cloud pull produces one emission, not thousands.
final class ClipFeed {
  ClipFeed({this.frame = const Duration(milliseconds: 16)}) {
    final events = _sources.stream.flatMap((source) => source);
    final batches = frame == Duration.zero
        ? events.map((event) => <ClipSourceEvent>[event])
        : events.transform(_BurstBatcher<ClipSourceEvent>(frame));
    _subscription = batches
        .map(_reducer.applyAll)
        .distinct((a, b) => identical(a, b))
        .listen(_snapshots.add, onError: _snapshots.addError);
  }

  final Duration frame;
  final ClipFeedReducer _reducer = ClipFeedReducer();
  final PublishSubject<Stream<ClipSourceEvent>> _sources =
      PublishSubject<Stream<ClipSourceEvent>>();
  final BehaviorSubject<ClipFeedSnapshot> _snapshots =
      BehaviorSubject<ClipFeedSnapshot>.seeded(ClipFeedSnapshot.empty);
  late final StreamSubscription<ClipFeedSnapshot> _subscription;

  /// Adds a source. Its events are merged with every other source.
  void attach(Stream<ClipSourceEvent> source) => _sources.add(source);

  /// The latest ordered view, replayed to new listeners.
  ValueStream<ClipFeedSnapshot> get snapshots => _snapshots.stream;

  ClipFeedSnapshot get current => _snapshots.value;

  /// Newly visible clips that exist only remotely (Bluetooth or cloud): what
  /// should be ingested into local history.
  Stream<List<FeedEntry>> get remoteArrivals => _snapshots.stream
      .skip(1)
      .map(
        (snapshot) => <FeedEntry>[
          for (final id in snapshot.diff.inserted)
            if (snapshot[id] case final entry? when !entry.isLocal) entry,
        ],
      )
      .where((entries) => entries.isNotEmpty);

  /// Where the clip with [id] is held, updated as sources report it.
  Stream<Set<ClipOrigin>> presenceOf(String id) => _snapshots.stream
      .map((snapshot) => snapshot[id]?.presentIn ?? const <ClipOrigin>{})
      .distinct(ClipFeedReducer._sameSet);

  Future<void> dispose() async {
    await _subscription.cancel();
    await _sources.close();
    await _snapshots.close();
  }
}

/// Collects events for [window] after the first event of a burst, then emits
/// them as one list. Unlike `bufferTime`, no timer runs while idle, so an
/// app sitting in the menu bar is not woken 60 times a second.
final class _BurstBatcher<T> extends StreamTransformerBase<T, List<T>> {
  const _BurstBatcher(this.window);

  final Duration window;

  @override
  Stream<List<T>> bind(Stream<T> stream) {
    late final StreamController<List<T>> controller;
    StreamSubscription<T>? subscription;
    Timer? timer;
    var pending = <T>[];
    void flush() {
      timer = null;
      if (pending.isEmpty) return;
      final batch = pending;
      pending = <T>[];
      controller.add(batch);
    }

    controller = StreamController<List<T>>(
      sync: true,
      onListen: () {
        subscription = stream.listen(
          (event) {
            pending.add(event);
            timer ??= Timer(window, flush);
          },
          onError: controller.addError,
          onDone: () {
            timer?.cancel();
            flush();
            unawaited(controller.close());
          },
        );
      },
      onPause: () => subscription?.pause(),
      onResume: () => subscription?.resume(),
      onCancel: () {
        timer?.cancel();
        return subscription?.cancel();
      },
    );
    return controller.stream;
  }
}
