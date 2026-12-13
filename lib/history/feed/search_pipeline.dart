import 'dart:async';

import 'package:rxdart/rxdart.dart';

import '../clip_item.dart';
import '../embeddings/score_fusion.dart';

/// What one backend found: ranked ids, plus the items it loaded for ids that
/// are not in the in-memory window (so they can still be shown).
final class SearchHits {
  const SearchHits(this.ids, {this.items = const <String, ClipItem>{}});

  factory SearchHits.fromItems(List<ClipItem> items) => SearchHits(
    <String>[for (final item in items) item.id],
    items: <String, ClipItem>{for (final item in items) item.id: item},
  );

  static const SearchHits none = SearchHits(<String>[]);

  final List<String> ids;
  final Map<String, ClipItem> items;
}

/// A search source: local full-text, local or provider embeddings, or a
/// remote index (D1/Neon). Each has its own debounce, so cheap local search
/// answers on the first keystroke while network search waits for a pause.
final class SearchBackend {
  const SearchBackend({
    required this.name,
    required this.search,
    this.debounce = Duration.zero,
    this.minQueryLength = 1,
  });

  final String name;
  final Future<SearchHits> Function(String query) search;
  final Duration debounce;
  final int minQueryLength;
}

/// The fused result for one query, updated as each backend answers.
final class SearchOutcome {
  const SearchOutcome({
    required this.query,
    required this.ids,
    required this.items,
    required this.answered,
    required this.pending,
  });

  factory SearchOutcome.empty(String query) => SearchOutcome(
    query: query,
    ids: const <String>[],
    items: const <String, ClipItem>{},
    answered: const <String>{},
    pending: 0,
  );

  final String query;

  /// Ids ranked by reciprocal rank fusion across the answered backends.
  final List<String> ids;
  final Map<String, ClipItem> items;
  final Set<String> answered;
  final int pending;

  bool get complete => pending == 0;
}

/// queries ─map(trim)─distinct─switchMap( merge(per-backend timer → search)
///   ─scan(accumulate)─map(RRF) )─► outcomes
///
/// `switchMap` is the point: a new keystroke cancels the previous query's
/// timers and drops its late answers, so a slow network result can never
/// overwrite a newer query's results. A failing backend counts as empty.
Stream<SearchOutcome> searchPipeline(
  Stream<String> queries,
  List<SearchBackend> Function() backends,
) => queries.map((query) => query.trim()).distinct().switchMap((query) {
  if (query.isEmpty) {
    return Stream<SearchOutcome>.value(SearchOutcome.empty(query));
  }
  final active = <SearchBackend>[
    for (final backend in backends())
      if (query.length >= backend.minQueryLength) backend,
  ];
  if (active.isEmpty) {
    return Stream<SearchOutcome>.value(SearchOutcome.empty(query));
  }
  final answers = Rx.merge<(String, SearchHits)>(<Stream<(String, SearchHits)>>[
    for (final backend in active)
      _afterDelay(
        backend.debounce,
        () => backend.search(query),
      ).onErrorReturn(SearchHits.none).map((hits) => (backend.name, hits)),
  ]);
  return answers
      .scan<Map<String, SearchHits>>(
        (acc, answer, _) => <String, SearchHits>{...acc, answer.$1: answer.$2},
        const <String, SearchHits>{},
      )
      .map((byBackend) {
        final items = <String, ClipItem>{
          for (final hits in byBackend.values) ...hits.items,
        };
        final fused = byBackend.length == 1
            ? byBackend.values.single.ids
            : <String>[
                for (final scored in reciprocalRankFusion(<List<String>>[
                  for (final hits in byBackend.values) hits.ids,
                ]))
                  scored.id,
              ];
        return SearchOutcome(
          query: query,
          ids: fused,
          items: items,
          answered: byBackend.keys.toSet(),
          pending: active.length - byBackend.length,
        );
      });
});

/// Runs [search] after [delay], unless the listener cancels first (a newer
/// query arrived): then the timer is cancelled and the search never starts,
/// so a superseded query costs no network call.
Stream<SearchHits> _afterDelay(
  Duration delay,
  Future<SearchHits> Function() search,
) {
  Timer? timer;
  late final StreamController<SearchHits> controller;
  void run() {
    if (controller.isClosed) return;
    search()
        .then(
          (hits) {
            if (!controller.isClosed) controller.add(hits);
          },
          onError: (Object error, StackTrace stack) {
            if (!controller.isClosed) controller.addError(error, stack);
          },
        )
        .whenComplete(() {
          if (!controller.isClosed) unawaited(controller.close());
        });
  }

  controller = StreamController<SearchHits>(
    onListen: () {
      if (delay == Duration.zero) {
        run();
      } else {
        timer = Timer(delay, run);
      }
    },
    onCancel: () {
      timer?.cancel();
      // A future from this zone (not the root-zone null future) keeps
      // switchMap's cancel-then-switch on the caller's event loop.
      return Future<void>.value();
    },
  );
  return controller.stream;
}
