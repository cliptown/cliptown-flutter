import 'dart:async';

import 'package:rxdart/rxdart.dart';

import '../../src/clip_store.dart';
import '../clip_item.dart';
import 'clip_feed.dart';

/// Joins the local store to the [ClipFeed]: the store is the feed's
/// `memory` source, and clips that arrive only remotely (a nearby Mac over
/// Bluetooth, D1, Neon) are written into local history, keeping their ids
/// and capture times. Local SQLite stays the single source of truth the UI
/// reads; remote sources only ever add to it through [ClipStore.ingestRemote].
final class LocalFeed {
  LocalFeed(this.store, {ClipFeed? feed}) : feed = feed ?? ClipFeed() {
    this.feed.attach(store.localEvents);
    _subscription = this.feed.remoteArrivals
        // One ingestion at a time, in arrival order.
        .asyncMap(_ingest)
        .where((entries) => entries.isNotEmpty)
        .listen(_ingested.add, onError: (Object _) {});
  }

  final ClipStore store;
  final ClipFeed feed;
  final PublishSubject<List<FeedEntry>> _ingested =
      PublishSubject<List<FeedEntry>>();
  late final StreamSubscription<List<FeedEntry>> _subscription;

  /// Clips that were just added to local history from another origin. Item 6
  /// listens for [ClipOrigin.bluetooth] arrivals here.
  Stream<List<FeedEntry>> get ingested => _ingested.stream;

  /// Adds a source (Bluetooth peer, D1 or Neon pull).
  void attach(Stream<ClipSourceEvent> source) => feed.attach(source);

  Future<List<FeedEntry>> _ingest(List<FeedEntry> entries) async {
    final origins = <ClipOrigin>{for (final e in entries) e.origin};
    final label = origins.length == 1
        ? switch (origins.single) {
            ClipOrigin.bluetooth => 'a nearby device',
            ClipOrigin.d1 || ClipOrigin.neon => 'your cloud backup',
            ClipOrigin.memory || ClipOrigin.sqlite => 'this device',
          }
        : 'other devices';
    final count = entries.length;
    final added = await store.ingestRemote(
      <ClipItem>[for (final e in entries) e.item],
      statusMessage: count == 1
          ? 'A clip arrived from $label'
          : '$count clips arrived from $label',
    );
    final ids = added.toSet();
    return <FeedEntry>[
      for (final e in entries)
        if (ids.contains(e.id)) e,
    ];
  }

  Future<void> dispose() async {
    await _subscription.cancel();
    await _ingested.close();
    await feed.dispose();
  }
}
