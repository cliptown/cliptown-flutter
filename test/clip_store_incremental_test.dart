import 'package:cliptown_app/history/clip_item.dart';
import 'package:cliptown_app/history/storage/eviction_planner.dart';
import 'package:cliptown_app/history/storage/local_clip_database.dart';
import 'package:cliptown_app/src/clip_store.dart';
import 'package:flutter_test/flutter_test.dart';

/// Records every incremental write the store makes.
final class _RecordingDatabase extends LocalClipDatabase {
  _RecordingDatabase() : super.memory();

  final List<(List<String> upserts, Set<String> deletes)> writes = [];

  @override
  Future<void> applyChanges({
    required List<ClipItem> upserts,
    required Set<String> deletedIds,
    required List<ClipItem> current,
  }) {
    writes.add((upserts.map((clip) => clip.id).toList(), deletedIds));
    return super.applyChanges(
      upserts: upserts,
      deletedIds: deletedIds,
      current: current,
    );
  }
}

void main() {
  late DateTime now;
  late _RecordingDatabase db;
  late ClipStore store;

  setUp(() async {
    now = DateTime.utc(2026, 12, 1, 9);
    db = _RecordingDatabase();
    store = ClipStore(repository: db, clock: () => now);
    await store.initialize();
    for (final text in <String>['one', 'two', 'three', 'four', 'five']) {
      now = now.add(const Duration(minutes: 1));
      await store.addText(text);
    }
    db.writes.clear();
  });

  List<String?> order() => store.visibleClips.map((clip) => clip.text).toList();

  test('re-copying a middle item keeps the order and writes one row', () async {
    final before = order();
    expect(before, <String>['five', 'four', 'three', 'two', 'one']);
    now = now.add(const Duration(minutes: 1));
    final result = await store.addText('three');
    expect(result.refreshedExisting, isTrue);
    expect(order(), before, reason: 'no jump to the top');
    expect(db.writes, hasLength(1));
    expect(db.writes.single.$1, hasLength(1));
    expect(db.writes.single.$2, isEmpty);
    // Quick paste still sees it as the most recently used item.
    expect(store.mostRecent(1).single.text, 'three');
  });

  test('a watcher echo of our own write changes nothing', () async {
    now = now.add(const Duration(minutes: 1));
    await store.addText('two');
    db.writes.clear();
    final revision = store.revision;
    await store.addText('two');
    expect(db.writes, isEmpty);
    expect(store.revision, revision);
  });

  test('the visible list is memoised across unrelated notifications', () {
    final first = store.visibleClips;
    store.setStatusMessage('unrelated');
    expect(identical(store.visibleClips, first), isTrue);
    store.setQuery('fo');
    expect(identical(store.visibleClips, first), isFalse);
  });

  test('unchanged items keep their identity after a change', () async {
    final before = {for (final clip in store.clips) clip.id: clip};
    final target = store.clips.firstWhere((clip) => clip.text == 'two');
    await store.togglePinned(target.id);
    for (final clip in store.clips) {
      expect(identical(before[clip.id], clip), clip.id != target.id);
    }
    expect(db.writes.single.$1, <String>[target.id]);
  });

  test('budget retires one item at a time and updates the window', () async {
    await store.setHistoryLimit(3);
    await store.enforceStorageBudget();
    expect(store.clips, hasLength(3));
    expect(order(), <String>['five', 'four', 'three']);
    expect(store.storageBudget.maxItems, 3);
    expect(
      planRetention(db.retentionCandidates(), store.storageBudget).isEmpty,
      isTrue,
    );
  });

  test('restart loads the same history from SQLite', () async {
    final reopened = ClipStore(repository: db, clock: () => now);
    await reopened.initialize();
    expect(reopened.visibleClips.map((clip) => clip.text), <String>[
      'five',
      'four',
      'three',
      'two',
      'one',
    ]);
  });
}
