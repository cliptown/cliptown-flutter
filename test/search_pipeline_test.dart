import 'dart:async';

import 'package:cliptown_app/history/clip_item.dart';
import 'package:cliptown_app/history/clip_repository.dart';
import 'package:cliptown_app/history/feed/clip_feed.dart';
import 'package:cliptown_app/history/feed/search_pipeline.dart';
import 'package:cliptown_app/src/clip_store.dart';
import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';

final DateTime _base = DateTime.utc(2026, 12, 1);

ClipItem _clip(String id, String text, int minute) => ClipItem(
  id: id,
  kind: ClipKind.text,
  title: text,
  text: text,
  createdAt: _base.add(Duration(minutes: minute)),
  lastUsedAt: _base.add(Duration(minutes: minute)),
);

void main() {
  group('searchPipeline', () {
    test('a newer query cancels a slow older one', () {
      fakeAsync((async) {
        final queries = StreamController<String>();
        final outcomes = <SearchOutcome>[];
        final calls = <String>[];
        searchPipeline(
          queries.stream,
          () => <SearchBackend>[
            SearchBackend(
              name: 'remote',
              debounce: const Duration(milliseconds: 300),
              search: (query) async {
                calls.add(query);
                await Future<void>.delayed(const Duration(seconds: 2));
                return SearchHits(<String>['hit-for-$query']);
              },
            ),
          ],
        ).listen(outcomes.add);

        queries.add('ab');
        async.elapse(const Duration(milliseconds: 100));
        queries.add('abc'); // before the debounce: 'ab' never searched
        async.elapse(const Duration(milliseconds: 400));
        queries.add('abcd'); // while 'abc' is in flight: its answer dropped
        async.elapse(const Duration(seconds: 5));

        expect(calls, <String>['abc', 'abcd']);
        expect(outcomes.map((o) => o.query), <String>['abcd']);
        expect(outcomes.single.ids, <String>['hit-for-abcd']);
        unawaited(queries.close());
      });
    });

    test('fast local results arrive first, then fuse with slower ones', () {
      fakeAsync((async) {
        final queries = StreamController<String>();
        final outcomes = <SearchOutcome>[];
        searchPipeline(
          queries.stream,
          () => <SearchBackend>[
            SearchBackend(
              name: 'fts',
              search: (_) async => const SearchHits(<String>['a', 'b']),
            ),
            SearchBackend(
              name: 'semantic',
              debounce: const Duration(milliseconds: 150),
              search: (_) async => const SearchHits(<String>['b', 'c']),
            ),
          ],
        ).listen(outcomes.add);

        queries.add('query');
        async.flushMicrotasks();
        expect(outcomes.single.ids, <String>['a', 'b']);
        expect(outcomes.single.complete, isFalse);

        async.elapse(const Duration(milliseconds: 200));
        expect(outcomes, hasLength(2));
        expect(outcomes.last.complete, isTrue);
        expect(outcomes.last.ids.first, 'b', reason: 'found by both');
        expect(outcomes.last.ids.toSet(), <String>{'a', 'b', 'c'});
        unawaited(queries.close());
      });
    });

    test('a failing backend counts as empty, others still answer', () {
      fakeAsync((async) {
        final queries = StreamController<String>();
        final outcomes = <SearchOutcome>[];
        searchPipeline(
          queries.stream,
          () => <SearchBackend>[
            SearchBackend(
              name: 'broken',
              search: (_) async => throw StateError('offline'),
            ),
            SearchBackend(
              name: 'fts',
              search: (_) async => const SearchHits(<String>['x']),
            ),
          ],
        ).listen(outcomes.add, onError: (Object e) => fail('$e'));
        queries.add('x');
        async.flushMicrotasks();
        expect(outcomes.last.ids, <String>['x']);
        expect(outcomes.last.complete, isTrue);
        unawaited(queries.close());
      });
    });

    test('minQueryLength skips a backend for short queries', () {
      fakeAsync((async) {
        final queries = StreamController<String>();
        final outcomes = <SearchOutcome>[];
        var semanticCalls = 0;
        searchPipeline(
          queries.stream,
          () => <SearchBackend>[
            SearchBackend(
              name: 'semantic',
              minQueryLength: 3,
              search: (_) async {
                semanticCalls += 1;
                return SearchHits.none;
              },
            ),
          ],
        ).listen(outcomes.add);
        queries.add('ab');
        async.flushMicrotasks();
        expect(semanticCalls, 0);
        expect(outcomes.single.ids, isEmpty);
        unawaited(queries.close());
      });
    });
  });

  group('ClipStore as a feed source', () {
    Future<ClipStore> store(List<ClipItem> seed) async {
      final s = ClipStore(
        repository: MemoryClipRepository(seed: seed),
        clock: () => _base.add(const Duration(hours: 1)),
      );
      await s.initialize();
      return s;
    }

    test('emits a reset, then only what changed', () async {
      final s = await store(<ClipItem>[_clip('a', 'one', 1)]);
      final events = <ClipSourceEvent>[];
      final sub = s.localEvents.listen(events.add);
      await pumpEventQueue();
      expect(events.single, isA<ClipSourceReset>());

      await s.addText('two');
      await pumpEventQueue();
      final upsert = events.last as ClipSourceUpsert;
      expect(upsert.items.map((c) => c.text), <String>['two']);

      await s.delete('a');
      await pumpEventQueue();
      expect((events.last as ClipSourceRemove).ids, <String>{'a'});
      await sub.cancel();
      s.dispose();
    });

    test('a feed over the store tracks it incrementally', () async {
      final s = await store(<ClipItem>[
        for (var i = 0; i < 20; i++) _clip('c$i', 'text $i', i),
      ]);
      final feed = ClipFeed(frame: Duration.zero)..attach(s.localEvents);
      await pumpEventQueue();
      expect(feed.current.entries, hasLength(20));
      await s.togglePinned('c3');
      await pumpEventQueue();
      expect(feed.current.diff.updated, <String>['c3']);
      expect(feed.current['c3']!.item.pinned, isTrue);
      await feed.dispose();
      s.dispose();
    });

    test('remote arrivals are ingested in place, once', () async {
      final s = await store(<ClipItem>[
        _clip('a', 'newest', 30),
        _clip('b', 'oldest', 1),
      ]);
      final feed = ClipFeed(frame: Duration.zero)..attach(s.localEvents);
      final ingested = <String>[];
      final sub = feed.remoteArrivals.listen((entries) async {
        ingested.addAll(
          await s.ingestRemote(<ClipItem>[for (final e in entries) e.item]),
        );
      });
      final peer = StreamController<ClipSourceEvent>();
      feed.attach(peer.stream);
      peer.add(
        ClipSourceUpsert(ClipOrigin.bluetooth, <ClipItem>[
          _clip('p', 'from the other mac', 10),
          _clip('dup', 'newest', 30),
        ]),
      );
      await pumpEventQueue();
      expect(ingested, <String>['p']);
      expect(s.visibleClips.map((c) => c.id), <String>['a', 'p', 'b']);
      expect(feed.current['p']!.presentIn, contains(ClipOrigin.memory));
      expect(await s.ingestRemote(<ClipItem>[_clip('p', 'x', 10)]), isEmpty);
      await sub.cancel();
      await peer.close();
      await feed.dispose();
      s.dispose();
    });
  });
}
