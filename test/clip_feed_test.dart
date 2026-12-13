import 'dart:async';
import 'dart:math';

import 'package:cliptown_app/history/clip_item.dart';
import 'package:cliptown_app/history/feed/clip_feed.dart';
import 'package:cliptown_app/src/clip_store_types.dart';
import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';

final DateTime _base = DateTime.utc(2026, 12, 1);

ClipItem _clip(String id, String text, int minute, {bool pinned = false}) =>
    ClipItem(
      id: id,
      kind: ClipKind.text,
      title: text,
      text: text,
      createdAt: _base.add(Duration(minutes: minute)),
      lastUsedAt: _base.add(Duration(minutes: minute)),
      pinned: pinned,
    );

List<String> _ids(ClipFeedSnapshot s) => <String>[
  for (final e in s.entries) e.id,
];

/// The specification, computed from scratch: what the incremental reducer
/// must always agree with.
List<(String, ClipOrigin, Set<ClipOrigin>)> _reference(
  Map<ClipOrigin, Map<String, ClipItem>> state,
) {
  final groups = <String, List<(ClipOrigin, ClipItem)>>{};
  for (final origin in ClipOrigin.values) {
    for (final item in state[origin]!.values) {
      groups.putIfAbsent(ClipFeedReducer.contentKey(item), () => []).add((
        origin,
        item,
      ));
    }
  }
  bool hidden(ClipOrigin origin, String id) => ClipOrigin.values
      .where((o) => o.index < origin.index)
      .any((o) => state[o]!.containsKey(id));
  final winners = <(ClipItem, ClipOrigin, Set<ClipOrigin>)>[];
  for (final members in groups.values) {
    final visible = members.where((m) => !hidden(m.$1, m.$2.id)).toList()
      ..sort((a, b) {
        final byOrigin = a.$1.index.compareTo(b.$1.index);
        if (byOrigin != 0) return byOrigin;
        final byTime = a.$2.createdAt.compareTo(b.$2.createdAt);
        return byTime != 0 ? byTime : a.$2.id.compareTo(b.$2.id);
      });
    if (visible.isEmpty) continue;
    winners.add((
      visible.first.$2,
      visible.first.$1,
      {for (final m in members) m.$1},
    ));
  }
  winners.sort((a, b) => compareDisplayOrder(a.$1, b.$1));
  return [for (final w in winners) (w.$1.id, w.$2, w.$3)];
}

void main() {
  group('ClipFeedReducer', () {
    test('merges sources in display order, newest first', () {
      final reducer = ClipFeedReducer();
      reducer.apply(ClipSourceReset(ClipOrigin.memory, [_clip('a', 'one', 3)]));
      final s = reducer.apply(
        ClipSourceUpsert(ClipOrigin.d1, [
          _clip('b', 'two', 5),
          _clip('c', 'three', 1),
        ]),
      );
      expect(_ids(s), ['b', 'a', 'c']);
      expect(s.diff.inserted, unorderedEquals(['b', 'c']));
    });

    test('same content from several origins is one entry, local wins', () {
      final reducer = ClipFeedReducer();
      reducer.apply(
        ClipSourceReset(ClipOrigin.memory, [_clip('local', 'same', 2)]),
      );
      reducer.apply(
        ClipSourceUpsert(ClipOrigin.d1, [_clip('remote-1', 'same', 2)]),
      );
      final s = reducer.apply(
        ClipSourceUpsert(ClipOrigin.neon, [_clip('remote-2', 'same', 2)]),
      );
      expect(_ids(s), ['local']);
      expect(s['local']!.presentIn, {
        ClipOrigin.memory,
        ClipOrigin.d1,
        ClipOrigin.neon,
      });
      expect(s['local']!.backedUpEverywhere, isTrue);
    });

    test('a local edit hides a stale cloud copy with the same id', () {
      final reducer = ClipFeedReducer();
      reducer.apply(ClipSourceUpsert(ClipOrigin.d1, [_clip('x', 'old', 1)]));
      final s = reducer.apply(
        ClipSourceUpsert(ClipOrigin.memory, [_clip('x', 'new', 1)]),
      );
      expect(_ids(s), ['x']);
      expect(s['x']!.item.text, 'new');
      expect(s['x']!.origin, ClipOrigin.memory);
      expect(s.diff.updated, ['x']);
      expect(s.diff.inserted, isEmpty);
    });

    test('an update in place keeps position and reports only that id', () {
      final reducer = ClipFeedReducer();
      final items = [for (var i = 0; i < 5; i++) _clip('c$i', 'text $i', i)];
      reducer.apply(ClipSourceReset(ClipOrigin.memory, items));
      final touched = items[2].copyWith(
        lastUsedAt: _base.add(Duration(days: 1)),
      );
      final s = reducer.apply(ClipSourceUpsert(ClipOrigin.memory, [touched]));
      expect(_ids(s), ['c4', 'c3', 'c2', 'c1', 'c0'], reason: 'no jump to top');
      expect(s.diff.updated, ['c2']);
      expect(s.diff.inserted, isEmpty);
      expect(s.diff.removed, isEmpty);
    });

    test('unchanged entries are the same objects between snapshots', () {
      final reducer = ClipFeedReducer();
      final items = [for (var i = 0; i < 50; i++) _clip('c$i', 't$i', i)];
      final first = reducer.apply(ClipSourceReset(ClipOrigin.memory, items));
      final second = reducer.apply(
        ClipSourceUpsert(ClipOrigin.memory, [_clip('new', 'n', 100)]),
      );
      for (final entry in first.entries) {
        expect(identical(second[entry.id], entry), isTrue);
      }
      expect(
        identical(
          reducer.apply(ClipSourceUpsert(ClipOrigin.memory, [items.first])),
          second,
        ),
        isTrue,
        reason: 'no-op events emit nothing new',
      );
    });

    test('removing the winner promotes the next copy', () {
      final reducer = ClipFeedReducer();
      reducer.apply(ClipSourceReset(ClipOrigin.memory, [_clip('a', 'v', 1)]));
      reducer.apply(ClipSourceUpsert(ClipOrigin.neon, [_clip('n', 'v', 1)]));
      final s = reducer.apply(ClipSourceRemove(ClipOrigin.memory, {'a'}));
      expect(_ids(s), ['n']);
      expect(s['n']!.isLocal, isFalse);
      expect(s.diff.removed, ['a']);
      expect(s.diff.inserted, ['n']);
    });

    test('property: matches the from-scratch spec and is batch-invariant', () {
      final random = Random(20261212);
      for (var run = 0; run < 60; run++) {
        final stepwise = ClipFeedReducer();
        final batched = ClipFeedReducer();
        final state = <ClipOrigin, Map<String, ClipItem>>{
          for (final o in ClipOrigin.values) o: <String, ClipItem>{},
        };
        final events = <ClipSourceEvent>[];
        for (var step = 0; step < 80; step++) {
          final origin =
              ClipOrigin.values[random.nextInt(ClipOrigin.values.length)];
          ClipItem randomItem() => _clip(
            'id${random.nextInt(12)}',
            'text${random.nextInt(8)}',
            random.nextInt(6),
          );
          final ClipSourceEvent event = switch (random.nextInt(4)) {
            0 => ClipSourceReset(origin, [
              for (var i = random.nextInt(4); i > 0; i--) randomItem(),
            ]),
            1 || 2 => ClipSourceUpsert(origin, [
              for (var i = 1 + random.nextInt(3); i > 0; i--) randomItem(),
            ]),
            _ => ClipSourceRemove(origin, {
              for (var i = random.nextInt(3); i >= 0; i--)
                'id${random.nextInt(12)}',
            }),
          };
          switch (event) {
            case ClipSourceReset(:final items):
              state[origin] = {for (final item in items) item.id: item};
            case ClipSourceUpsert(:final items):
              for (final item in items) {
                state[origin]![item.id] = item;
              }
            case ClipSourceRemove(:final ids):
              ids.forEach(state[origin]!.remove);
          }
          events.add(event);
          final snapshot = stepwise.apply(event);
          final actual = [
            for (final e in snapshot.entries) (e.id, e.origin, e.presentIn),
          ];
          final expected = _reference(state);
          expect(actual.length, expected.length, reason: 'run $run step $step');
          for (var i = 0; i < actual.length; i++) {
            expect(actual[i].$1, expected[i].$1, reason: 'run $run step $step');
            expect(actual[i].$2, expected[i].$2, reason: 'run $run step $step');
            expect(actual[i].$3, expected[i].$3, reason: 'run $run step $step');
          }
          // Visible ids are unique.
          expect(actual.map((e) => e.$1).toSet().length, actual.length);
        }
        // Batching any way gives the same view.
        var i = 0;
        while (i < events.length) {
          final size = 1 + random.nextInt(10);
          batched.applyAll(events.skip(i).take(size));
          i += size;
        }
        expect(_ids(batched.snapshot), _ids(stepwise.snapshot));
      }
    });

    test('5000 items, then 200 single inserts, stays fast', () {
      final reducer = ClipFeedReducer();
      reducer.apply(
        ClipSourceReset(ClipOrigin.memory, [
          for (var i = 0; i < 5000; i++) _clip('c$i', 'payload $i', i),
        ]),
      );
      final watch = Stopwatch()..start();
      for (var i = 0; i < 200; i++) {
        reducer.apply(
          ClipSourceUpsert(ClipOrigin.d1, [_clip('r$i', 'remote $i', i * 7)]),
        );
      }
      watch.stop();
      expect(reducer.snapshot.entries, hasLength(5200));
      // ~O(log n) placement plus one list copy per emission.
      expect(watch.elapsedMilliseconds, lessThan(500));
    });
  });

  group('ClipFeed (RxDart)', () {
    test('an idle feed runs no timers; a burst runs exactly one', () {
      fakeAsync((async) {
        final feed = ClipFeed();
        final source = StreamController<ClipSourceEvent>();
        feed.attach(source.stream);
        async.elapse(const Duration(seconds: 1));
        expect(async.pendingTimers, isEmpty, reason: 'no wakeups when idle');
        for (var i = 0; i < 50; i++) {
          source.add(ClipSourceUpsert(ClipOrigin.d1, [_clip('d$i', 'x$i', i)]));
        }
        async.flushMicrotasks();
        expect(async.pendingTimers, hasLength(1));
        async.elapse(const Duration(milliseconds: 20));
        expect(async.pendingTimers, isEmpty);
        expect(feed.current.entries, hasLength(50));
      });
    });

    test('merges attached sources into one ordered stream', () async {
      final feed = ClipFeed(frame: Duration.zero);
      final local = StreamController<ClipSourceEvent>();
      final cloud = StreamController<ClipSourceEvent>();
      feed.attach(local.stream);
      feed.attach(cloud.stream);

      local.add(ClipSourceReset(ClipOrigin.memory, [_clip('a', 'one', 1)]));
      cloud.add(ClipSourceUpsert(ClipOrigin.d1, [_clip('b', 'two', 2)]));
      await pumpEventQueue();
      expect(_ids(feed.current), ['b', 'a']);
      await local.close();
      await cloud.close();
      await feed.dispose();
    });

    test('a burst within one frame is one emission', () async {
      final feed = ClipFeed(frame: const Duration(milliseconds: 5));
      final emissions = <ClipFeedSnapshot>[];
      final sub = feed.snapshots.skip(1).listen(emissions.add);
      final source = StreamController<ClipSourceEvent>();
      feed.attach(source.stream);
      for (var i = 0; i < 1000; i++) {
        source.add(
          ClipSourceUpsert(ClipOrigin.neon, [_clip('n$i', 'pull $i', i)]),
        );
      }
      await Future<void>.delayed(const Duration(milliseconds: 40));
      expect(emissions, hasLength(1));
      expect(emissions.single.entries, hasLength(1000));
      await sub.cancel();
      await source.close();
      await feed.dispose();
    });

    test('remoteArrivals reports only clips this device lacks', () async {
      final feed = ClipFeed(frame: Duration.zero);
      final arrivals = <List<String>>[];
      final sub = feed.remoteArrivals.listen(
        (entries) => arrivals.add([for (final e in entries) e.id]),
      );
      final local = StreamController<ClipSourceEvent>();
      final peer = StreamController<ClipSourceEvent>();
      feed.attach(local.stream);
      feed.attach(peer.stream);
      local.add(ClipSourceReset(ClipOrigin.memory, [_clip('a', 'mine', 1)]));
      await pumpEventQueue();
      peer.add(
        ClipSourceUpsert(ClipOrigin.bluetooth, [
          _clip('p1', 'mine', 1), // same content: already local
          _clip('p2', 'from the other mac', 2),
        ]),
      );
      await pumpEventQueue();
      expect(arrivals, [
        ['p2'],
      ]);
      await sub.cancel();
      await local.close();
      await peer.close();
      await feed.dispose();
    });
  });
}
