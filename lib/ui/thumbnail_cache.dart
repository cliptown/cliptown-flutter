import 'dart:convert';

import 'package:flutter/foundation.dart';

import '../history/clip_item.dart';

/// Decoded thumbnail sources, by clip id (most recent last). Reusing the same
/// bytes object keeps the image cache key stable, so a rebuild hits the cache
/// instead of decoding (and caching) another copy. Bounded: only rows near
/// the viewport (and the quick-paste panel) need it.
final Map<String, (ClipItem, Uint8List)> _sources =
    <String, (ClipItem, Uint8List)>{};
const int _maxSources = 48;

Uint8List thumbnailBytes(ClipItem clip) {
  final cached = _sources.remove(clip.id);
  if (cached != null && identical(cached.$1.dataBase64, clip.dataBase64)) {
    _sources[clip.id] = cached;
    return cached.$2;
  }
  final bytes = base64Decode(clip.dataBase64!);
  _sources[clip.id] = (clip, bytes);
  while (_sources.length > _maxSources) {
    _sources.remove(_sources.keys.first);
  }
  return bytes;
}
