import 'dart:async';
import 'dart:io';

import 'package:flutter/painting.dart';

import '../src/clip_store.dart';

/// Keeps ClipTown's resident memory under ~0.8 GB (item 1).
///
/// Budget, by construction:
/// * clip window: [ClipStore.maxWindowBytes] (256 MiB) of payload;
/// * decoded images: [imageCacheBytes] (64 MiB);
/// * SQLite page cache: 32 MiB (`PRAGMA cache_size` in LocalClipDatabase);
/// * Flutter engine, Dart heap and the MiniLM model take the rest.
///
/// As a backstop the guard samples RSS and, above [softLimitBytes], drops the
/// image cache and halves the in-memory window (older items stay on disk and
/// remain searchable through FTS5). It never deletes stored data.
final class MemoryGuard {
  MemoryGuard({
    required this.store,
    this.softLimitBytes = 700 << 20,
    this.hardLimitBytes = 800 << 20,
    this.interval = const Duration(seconds: 20),
    int Function()? readRss,
  }) : _readRss = readRss ?? (() => ProcessInfo.currentRss);

  static const int imageCacheBytes = 64 << 20;

  final ClipStore store;
  final int softLimitBytes;
  final int hardLimitBytes;
  final Duration interval;
  final int Function() _readRss;
  Timer? _timer;
  int _windowBytes = ClipStore.maxWindowBytes;

  int get windowBytes => _windowBytes;

  void start() {
    final cache = PaintingBinding.instance.imageCache;
    cache.maximumSizeBytes = imageCacheBytes;
    cache.maximumSize = 200;
    _timer ??= Timer.periodic(interval, (_) => unawaited(check()));
  }

  Future<void> check() async {
    final rss = _readRss();
    if (rss < softLimitBytes) return;
    PaintingBinding.instance.imageCache
      ..clear()
      ..clearLiveImages();
    if (rss >= hardLimitBytes || _windowBytes > 16 << 20) {
      _windowBytes = (_windowBytes ~/ 2).clamp(
        16 << 20,
        ClipStore.maxWindowBytes,
      );
      await store.trimWindow(maxBytes: _windowBytes);
    }
  }

  void dispose() {
    _timer?.cancel();
    _timer = null;
  }
}
