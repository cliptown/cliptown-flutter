import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:rxdart/rxdart.dart';

import '../history/cache/semantic_search_controller.dart';
import '../history/capture_policy.dart';
import '../history/clip_item.dart';
import '../history/clip_repository.dart';
import '../history/clipboard_snapshot.dart';
import '../history/storage/eviction_planner.dart';
import '../history/storage/local_clip_database.dart';
import '../history/feed/clip_feed.dart';
import '../history/feed/search_pipeline.dart';
import '../history/text_dedupe.dart';
import 'clip_store_types.dart';

export 'clip_store_types.dart';

class ClipStore extends ChangeNotifier {
  ClipStore({
    ClipRepository? repository,
    CapturePolicy? policy,
    DateTime Function()? clock,
  }) : _repository = repository ?? MemoryClipRepository(),
       _policy = policy ?? const CapturePolicy(),
       _clock = clock ?? DateTime.now;

  /// Upper bound on clips held in memory (item 1: memory cap). Older items stay
  /// on disk and are reachable through full-text search.
  static const int maxWindowItems = 5000;

  /// Upper bound on clip payload bytes held in memory (~128 MiB of the
  /// 0.8 GB process budget; see `lib/startup/memory_guard.dart`).
  static const int maxWindowBytes = 128 << 20;

  final ClipRepository _repository;
  final DateTime Function() _clock;
  final List<ClipItem> _clips = <ClipItem>[];

  /// Bumped on every change to [_clips]; keys the [visibleClips] memo.
  int _revision = 0;
  int get revision => _revision;
  (int, String, bool, ClipKind?, String?, int)? _visibleKey;
  List<ClipItem> _visibleMemo = const <ClipItem>[];
  List<ClipItem> _searchExtras = const <ClipItem>[];

  int _maxStorageBytes = StorageBudget.defaultMaxBytes;

  /// Storage budget for local retention (items 1 and 8): the unpinned item
  /// limit and the local disk limit (~2 GB by default).
  StorageBudget get storageBudget => StorageBudget(
    maxItems: _policy.maxHistoryItems,
    maxBytes: _maxStorageBytes,
  );

  int get maxStorageBytes => _maxStorageBytes;

  /// Sets the local disk limit and retires items (one at a time) if needed.
  Future<void> setMaxStorageBytes(int bytes) async {
    if (bytes < 64 << 20) {
      throw const ClipInputException('Local storage must be at least 64 MB');
    }
    if (bytes == _maxStorageBytes) return;
    _maxStorageBytes = bytes;
    await enforceStorageBudget();
  }

  final List<String> _queuedIds = <String>[];
  late final SemanticSearchController _semanticSearch =
      SemanticSearchController(
        repository: _repository,
        onChanged: notifyListeners,
      );
  Future<void> _operationTail = Future<void>.value();
  CapturePolicy _policy;
  String _query = '';
  bool _pinnedOnly = false;
  ClipKind? _kindFilter;
  String? _collectionFilter;
  bool _initialized = false;
  bool _vaultLocked = false;
  String? _statusMessage;
  int _idCounter = 0;

  bool get initialized => _initialized;
  bool get vaultLocked => _vaultLocked;
  bool get captureEnabled => _policy.captureEnabled && !_vaultLocked;
  bool get captureLikelySensitive => _policy.captureLikelySensitive;
  String get query => _query;
  bool get pinnedOnly => _pinnedOnly;
  ClipKind? get kindFilter => _kindFilter;
  String? get collectionFilter => _collectionFilter;
  String? get statusMessage => _statusMessage;
  CapturePolicy get policy => _policy;
  List<ClipItem> get clips => List<ClipItem>.unmodifiable(_clips);
  List<String> get queuedIds => List<String>.unmodifiable(_queuedIds);
  int get queueLength => _queuedIds.length;

  Set<String> get collections => _clips
      .map((clip) => clip.collection)
      .whereType<String>()
      .where((value) => value.isNotEmpty)
      .toSet();

  /// Filtered and ordered history. Memoised: recomputed only when the
  /// history, query, filters or semantic ranking change, so unrelated
  /// notifications (status text, queue) do not re-sort the whole list.
  List<ClipItem> get visibleClips {
    final key = (
      _revision,
      _query,
      _pinnedOnly,
      _kindFilter,
      _collectionFilter,
      _semanticSearch.revision,
    );
    if (key == _visibleKey) return _visibleMemo;
    _visibleMemo = List<ClipItem>.unmodifiable(_computeVisibleClips());
    _visibleKey = key;
    return _visibleMemo;
  }

  List<ClipItem> _computeVisibleClips() {
    final normalized = _query.trim().toLowerCase();
    final inMemory = <String>{for (final clip in _clips) clip.id};
    final source = normalized.isEmpty
        ? _clips
        : <ClipItem>[
            ..._clips,
            ..._searchExtras.where((clip) => !inMemory.contains(clip.id)),
          ];
    final extraIds = <String>{for (final clip in _searchExtras) clip.id};
    final result = source
        .where((clip) => !(_pinnedOnly && !clip.pinned))
        .where((clip) => _kindFilter == null || clip.kind == _kindFilter)
        .where(
          (clip) =>
              _collectionFilter == null || clip.collection == _collectionFilter,
        )
        .where(
          (clip) =>
              normalized.isEmpty ||
              extraIds.contains(clip.id) ||
              clip.searchableText.contains(normalized) ||
              _semanticSearch.matches(clip.id),
        )
        .toList(growable: false);
    result.sort((a, b) {
      final pinOrder = (b.pinned ? 1 : 0).compareTo(a.pinned ? 1 : 0);
      if (pinOrder != 0) return pinOrder;
      if (normalized.isNotEmpty) {
        final aExact = a.searchableText.contains(normalized);
        final bExact = b.searchableText.contains(normalized);
        if (aExact != bExact) return aExact ? -1 : 1;
        final aRank = _semanticSearch.rankOf(a.id);
        final bRank = _semanticSearch.rankOf(b.id);
        if (aRank != null && bRank != null) {
          final relevance = aRank.compareTo(bRank);
          if (relevance != 0) return relevance;
        }
      }
      // Display order is capture order. Re-copying or using an item updates
      // its lastUsedAt (which quick paste uses) but never moves its row.
      return compareDisplayOrder(a, b);
    });
    return result;
  }

  Future<void> initialize() => _enqueue(() async {
    if (_initialized) return;
    try {
      await _reloadWindow();
      final before = List<ClipItem>.of(_clips);
      _prune(_clock().toUtc());
      if (_clips.length != before.length) await _persist(before);
      _initialized = true;
      _vaultLocked = false;
      _statusMessage = null;
      _semanticSearch.activate();
    } on Object {
      _clips.clear();
      _queuedIds.clear();
      _initialized = true;
      _vaultLocked = true;
      _policy = _policy.copyWith(captureEnabled: false);
      _statusMessage =
          'Local history could not be opened. Capture is paused until it can.';
    }
    _revision += 1;
    notifyListeners();
  });

  int _windowBytes = maxWindowBytes;

  Future<void> _reloadWindow() async {
    final repository = _repository;
    final loaded = repository is IncrementalClipRepository
        ? await (repository as IncrementalClipRepository).loadWindow(
            maxItems: maxWindowItems.clamp(1, _policy.maxHistoryItems + 512),
            maxBytes: _windowBytes,
          )
        : await repository.load();
    _clips
      ..clear()
      ..addAll(loaded);
  }

  /// Shrinks the in-memory window to [maxBytes] of payload (memory pressure).
  /// Items beyond it stay on disk and in full-text search.
  Future<void> trimWindow({required int maxBytes}) => _enqueue(() async {
    if (_vaultLocked || maxBytes >= _windowBytes) return;
    _windowBytes = maxBytes;
    await _reloadWindow();
    _revision += 1;
    notifyListeners();
  });

  /// Reloads the in-memory window, e.g. after a background legacy import or
  /// a cloud restore wrote rows directly to the database.
  Future<void> reload({String? statusMessage}) => _enqueue(() async {
    if (_vaultLocked) return;
    await _reloadWindow();
    _revision += 1;
    if (statusMessage != null) _statusMessage = statusMessage;
    notifyListeners();
  });

  void setQuery(String value) {
    if (_query == value) return;
    _query = value;
    _semanticSearch.setQuery(value);
    if (value.trim() != _searchedQuery) {
      _searchedQuery = value.trim();
      _searchExtras = const <ClipItem>[];
      _searchSubscription ??= searchPipeline(
        _queries.stream,
        () => <SearchBackend>[
          if (_repository case final FullTextClipSearch fts)
            // Older items that are not in memory are found through FTS5.
            SearchBackend(
              name: 'fts',
              search: (query) async =>
                  SearchHits.fromItems(await fts.fullTextSearch(query)),
            ),
          ..._searchBackends,
        ],
      ).listen(_onSearchOutcome);
      _queries.add(value);
    }
    notifyListeners();
  }

  // Item 9 (RxDart): queries flow through a switchMap pipeline, so a newer
  // query cancels an older one's pending (and slow remote) searches.
  final PublishSubject<String> _queries = PublishSubject<String>();
  StreamSubscription<SearchOutcome>? _searchSubscription;
  String _searchedQuery = '';
  final List<SearchBackend> _searchBackends = <SearchBackend>[];

  /// Adds a search source (e.g. a D1/Neon index) whose hits for items not
  /// in memory are shown alongside local ones.
  void addSearchBackend(SearchBackend backend) {
    _searchBackends.add(backend);
  }

  void _onSearchOutcome(SearchOutcome outcome) {
    if (outcome.query != _searchedQuery || outcome.query.isEmpty) return;
    _searchExtras = List<ClipItem>.unmodifiable(outcome.items.values);
    _revision += 1;
    notifyListeners();
  }

  // ---------------------------------------------------------------------------
  // Feed source (RxDart): this store's window as ClipSourceEvents.

  final PublishSubject<ClipSourceEvent> _localEvents =
      PublishSubject<ClipSourceEvent>(sync: true);
  Map<String, ClipItem>? _published;
  int _publishedRevision = -1;

  /// The in-memory history as a [ClipFeed] source: a reset with the current
  /// window for each new listener, then only what changed (by identity),
  /// once per revision. Costs nothing while nobody listens.
  late final Stream<ClipSourceEvent> localEvents = Rx.defer(() {
    _published = <String, ClipItem>{for (final clip in _clips) clip.id: clip};
    _publishedRevision = _revision;
    return _localEvents.stream.startWith(
      ClipSourceReset(ClipOrigin.memory, List<ClipItem>.of(_clips)),
    );
  }, reusable: true);

  void _publishLocal() {
    final published = _published;
    if (published == null || _publishedRevision == _revision) return;
    if (!_localEvents.hasListener) {
      _published = null;
      return;
    }
    _publishedRevision = _revision;
    final previous = Map<String, ClipItem>.of(published);
    final upserts = <ClipItem>[];
    for (final clip in _clips) {
      if (!identical(previous.remove(clip.id), clip)) {
        upserts.add(clip);
        published[clip.id] = clip;
      }
    }
    previous.keys.forEach(published.remove);
    if (previous.isNotEmpty) {
      _localEvents.add(
        ClipSourceRemove(ClipOrigin.memory, previous.keys.toSet()),
      );
    }
    if (upserts.isNotEmpty) {
      _localEvents.add(ClipSourceUpsert(ClipOrigin.memory, upserts));
    }
  }

  @override
  void notifyListeners() {
    _publishLocal();
    super.notifyListeners();
  }

  /// Adds clips that arrived from another device or the cloud, keeping
  /// their ids and capture times (so they slot into place rather than jump
  /// to the top). Clips already here, by id or content, are skipped.
  /// Returns the ids added.
  Future<List<String>> ingestRemote(
    List<ClipItem> items, {
    String? statusMessage,
  }) => _enqueue(() async {
    if (_vaultLocked || items.isEmpty) return const <String>[];
    final ids = <String>{for (final clip in _clips) clip.id};
    final keys = <String>{
      for (final clip in _clips) ClipFeedReducer.contentKey(clip),
    };
    final added = <ClipItem>[];
    for (final item in items) {
      final key = ClipFeedReducer.contentKey(item);
      if (ids.contains(item.id) || keys.contains(key)) continue;
      try {
        item.validate();
      } on Object {
        continue;
      }
      ids.add(item.id);
      keys.add(key);
      added.add(item);
    }
    if (added.isEmpty) return const <String>[];
    await _commit(() {
      _clips.addAll(added);
      if (statusMessage != null) _statusMessage = statusMessage;
    });
    return <String>[for (final item in added) item.id];
  });

  void setPinnedOnly(bool value) {
    if (_pinnedOnly == value) return;
    _pinnedOnly = value;
    notifyListeners();
  }

  void setKindFilter(ClipKind? value) {
    if (_kindFilter == value) return;
    _kindFilter = value;
    notifyListeners();
  }

  void setCollectionFilter(String? value) {
    if (_collectionFilter == value) return;
    _collectionFilter = value;
    notifyListeners();
  }

  void setCaptureEnabled(bool value) {
    if (_vaultLocked || _policy.captureEnabled == value) return;
    _policy = _policy.copyWith(captureEnabled: value);
    _statusMessage = value
        ? 'Clipboard capture resumed'
        : 'Clipboard capture paused';
    notifyListeners();
  }

  void setCaptureLikelySensitive(bool value) {
    if (_policy.captureLikelySensitive == value) return;
    _policy = _policy.copyWith(captureLikelySensitive: value);
    notifyListeners();
  }

  void setIgnoredApplications(Set<String> applications) {
    _policy = _policy.copyWith(
      ignoredApplications: Set<String>.of(applications),
    );
    notifyListeners();
  }

  Future<void> setHistoryLimit(int value) => _enqueue(() async {
    if (value < 1 || value > 100000) {
      throw const ClipInputException(
        'History limit must be between 1 and 100,000 items',
      );
    }
    if (_policy.maxHistoryItems == value) return;
    final previous = _policy;
    _policy = _policy.copyWith(maxHistoryItems: value);
    try {
      await _commit(() {
        _statusMessage = 'History limit updated to $value items';
      });
    } on Object {
      _policy = previous.copyWith(captureEnabled: false);
      rethrow;
    }
  });

  void setStatusMessage(String? message) {
    if (_statusMessage == message) return;
    _statusMessage = message;
    notifyListeners();
  }

  Future<CaptureResult> capture(
    ClipboardSnapshot snapshot, {
    bool userInitiated = false,
  }) => _enqueue(() async {
    if (_vaultLocked) {
      return const CaptureResult.rejected(
        CaptureRejectionReason.vaultUnavailable,
      );
    }
    final policy = userInitiated
        ? _policy.copyWith(captureEnabled: true)
        : _policy;
    final rejection = policy.evaluate(snapshot);
    if (rejection != null) {
      _statusMessage = captureRejectionLabel(rejection);
      notifyListeners();
      return CaptureResult.rejected(rejection);
    }

    final now = _clock().toUtc();
    final encodedData = snapshot.data == null
        ? null
        : base64Encode(snapshot.data!);
    // Text: every clip whose text is verbatim equal is a duplicate (see
    // text_dedupe.dart). Images/files: only an identical fingerprint.
    final textKey = snapshotTextKey(snapshot);
    final duplicates =
        _clips
            .where(
              (clip) => textKey != null
                  ? clipTextKey(clip) == textKey
                  : clip.fingerprintMaterial == snapshot.fingerprintMaterial,
            )
            .toList()
          ..sort(compareYoungestFirst);
    final existing = duplicates.isEmpty ? null : duplicates.first;
    if (existing != null) {
      // Re-copy of an item already in history (often the user copying a row
      // from ClipTown itself). Keep its row where it is: only lastUsedAt moves,
      // so one row is persisted and nothing is re-sorted or re-rendered
      // beyond that row. Older duplicates fold into it.
      // A richer copy (e.g. the same text now with HTML) refreshes the
      // content in place; the id, row position, title and user metadata stay.
      final sameContent =
          existing.fingerprintMaterial == snapshot.fingerprintMaterial ||
          (existing.text == snapshot.text &&
              existing.html == snapshot.html &&
              snapshot.data == null &&
              existing.dataBase64 == null);
      final refreshed = sameContent
          ? existing.copyWith(lastUsedAt: now)
          : ClipItem(
              id: existing.id,
              kind: snapshot.kind,
              title: existing.title,
              text: snapshot.text,
              html: snapshot.html,
              dataBase64: encodedData,
              mimeType: snapshot.mimeType,
              fileUris: List<String>.of(snapshot.fileUris),
              sourceApplication:
                  snapshot.sourceApplication ?? existing.sourceApplication,
              createdAt: existing.createdAt,
              lastUsedAt: now,
              pinned: existing.pinned,
              collection: existing.collection,
              tags: existing.tags,
            );
      final touched = mergeDuplicateMetadata(refreshed, duplicates.skip(1));
      touched.validate();
      final removedIds = duplicates.skip(1).map((clip) => clip.id).toSet();
      if (removedIds.isEmpty &&
          now.difference(existing.lastUsedAt).abs() <
              const Duration(seconds: 1)) {
        // The watcher echoed our own write; nothing changed.
        return CaptureResult.accepted(existing, refreshedExisting: true);
      }
      await _commit(() {
        _clips.removeWhere((clip) => removedIds.contains(clip.id));
        _queuedIds.removeWhere(removedIds.contains);
        final index = _clips.indexWhere((clip) => clip.id == existing.id);
        _clips[index] = touched;
        _statusMessage = 'Already in history';
      });
      return CaptureResult.accepted(touched, refreshedExisting: true);
    }
    final captured = ClipItem(
      id: existing?.id ?? _nextId(now),
      kind: snapshot.kind,
      title:
          existing?.title ??
          defaultClipTitle(
            snapshot.kind,
            text: snapshot.text,
            fileUris: snapshot.fileUris,
          ),
      text: snapshot.text,
      html: snapshot.html,
      dataBase64: encodedData,
      mimeType: snapshot.mimeType,
      fileUris: List<String>.of(snapshot.fileUris),
      sourceApplication: snapshot.sourceApplication,
      createdAt: now,
      lastUsedAt: now,
      pinned: existing?.pinned ?? false,
      collection: existing?.collection,
      tags: existing?.tags ?? const <String>{},
    );
    // The new copy is the youngest; it keeps what the user set on any of
    // the older copies, which are removed.
    final item = duplicates.length > 1
        ? mergeDuplicateMetadata(captured, duplicates.skip(1))
        : captured;
    item.validate();
    final removedIds = duplicates.map((clip) => clip.id).toSet();

    await _commit(() {
      _clips.removeWhere((clip) => removedIds.contains(clip.id));
      _queuedIds.removeWhere((id) => removedIds.contains(id) && id != item.id);
      _clips.add(item);
      _statusMessage = duplicates.isNotEmpty
          ? 'Existing item moved to the top'
          : '${item.kind.label} captured';
    });
    return CaptureResult.accepted(
      item,
      refreshedExisting: duplicates.isNotEmpty,
    );
  });

  Future<CaptureResult> addText(String text) =>
      capture(ClipboardSnapshot.text(text: text));

  /// A clip the user added by hand (text, image or files); see [capture].
  Future<CaptureResult> addManual(ClipboardSnapshot snapshot) =>
      capture(snapshot, userInitiated: true);

  Future<void> togglePinned(String id) => _enqueue(() async {
    await _commit(() {
      final index = _indexOf(id);
      _clips[index] = _clips[index].copyWith(pinned: !_clips[index].pinned);
    });
  });

  Future<void> rename(String id, String title) => _enqueue(() async {
    final trimmed = title.trim();
    if (trimmed.isEmpty || trimmed.length > 512) {
      throw const ClipInputException('Titles must be 1 to 512 characters');
    }
    await _commit(() {
      final index = _indexOf(id);
      _clips[index] = _clips[index].copyWith(title: trimmed);
    });
  });

  Future<void> setCollection(String id, String? collection) =>
      _enqueue(() async {
        final normalized = collection?.trim();
        if (normalized != null && normalized.length > 160) {
          throw const ClipInputException(
            'Collection names must be at most 160 characters',
          );
        }
        await _commit(() {
          final index = _indexOf(id);
          _clips[index] = _clips[index].copyWith(
            collection: normalized,
            clearCollection: normalized == null || normalized.isEmpty,
          );
        });
      });

  Future<void> setTags(String id, Set<String> tags) => _enqueue(() async {
    final normalized = tags
        .map((tag) => tag.trim())
        .where((tag) => tag.isNotEmpty)
        .toSet();
    if (normalized.length > 32 || normalized.any((tag) => tag.length > 80)) {
      throw const ClipInputException(
        'Use at most 32 tags of up to 80 characters each',
      );
    }
    await _commit(() {
      final index = _indexOf(id);
      _clips[index] = _clips[index].copyWith(tags: normalized);
    });
  });

  /// Replaces the text of a text-like clip. The edited text goes through the
  /// same size and likely-secret policy as captured text (but not the pause
  /// switch: editing is an explicit user action). An auto-generated title is
  /// regenerated; a title the user chose is kept.
  Future<void> editText(String id, String text) => _enqueue(() async {
    final index = _indexOf(id);
    final existing = _clips[index];
    if (existing.text == null || existing.kind == ClipKind.files) {
      throw const ClipInputException('Only text clips can be edited');
    }
    if (text == existing.text) return;
    final duplicate = _clips.indexWhere(
      (clip) => clip.id != id && clipTextKey(clip) == text,
    );
    if (duplicate >= 0) {
      // Two clips with identical content would break capture de-duplication.
      throw const ClipInputException(
        'An identical clip is already in your history',
      );
    }
    final snapshot = ClipboardSnapshot.text(
      text: text,
      sourceApplication: existing.sourceApplication,
    );
    final rejection = _policy.copyWith(captureEnabled: true).evaluate(snapshot);
    if (rejection != null) {
      _statusMessage = captureRejectionLabel(rejection);
      notifyListeners();
      throw ClipInputException(captureRejectionLabel(rejection));
    }
    final autoTitle =
        existing.title ==
        defaultClipTitle(
          existing.kind,
          text: existing.text,
          fileUris: existing.fileUris,
        );
    final edited = ClipItem(
      id: existing.id,
      kind: snapshot.kind,
      title: autoTitle
          ? defaultClipTitle(snapshot.kind, text: text)
          : existing.title,
      text: text,
      sourceApplication: existing.sourceApplication,
      createdAt: existing.createdAt,
      lastUsedAt: _clock().toUtc(),
      pinned: existing.pinned,
      collection: existing.collection,
      tags: existing.tags,
    );
    edited.validate();
    await _commit(() {
      _clips[index] = edited;
      _statusMessage = 'Clip updated';
    });
  });

  Future<void> delete(String id) => _enqueue(() async {
    await _commit(() {
      final index = _indexOf(id);
      _clips.removeAt(index);
      _queuedIds.remove(id);
    });
  });

  Future<void> clearUnpinned() => _enqueue(() async {
    await _commit(() {
      final removedIds = _clips
          .where((clip) => !clip.pinned)
          .map((clip) => clip.id)
          .toSet();
      _clips.removeWhere((clip) => !clip.pinned);
      _queuedIds.removeWhere(removedIds.contains);
      _statusMessage = 'Unpinned history cleared';
    });
  });

  Future<void> markUsed(String id) => _enqueue(() async {
    await _commit(() {
      final index = _indexOf(id);
      _clips[index] = _clips[index].copyWith(lastUsedAt: _clock().toUtc());
    });
  });

  void toggleQueued(String id) {
    _indexOf(id);
    if (_queuedIds.contains(id)) {
      _queuedIds.remove(id);
    } else {
      _queuedIds.add(id);
    }
    notifyListeners();
  }

  ClipItem? takeNextQueued() {
    while (_queuedIds.isNotEmpty) {
      final id = _queuedIds.removeAt(0);
      final index = _clips.indexWhere((clip) => clip.id == id);
      if (index >= 0) {
        notifyListeners();
        return _clips[index];
      }
    }
    notifyListeners();
    return null;
  }

  ClipItem itemById(String id) => _clips[_indexOf(id)];

  /// Lookup without copying the history (unlike [clips]).
  ClipItem? findById(String id) {
    for (final clip in _clips) {
      if (clip.id == id) return clip;
    }
    return null;
  }

  /// The [limit] most recently used clips, newest first, without sorting or
  /// copying the whole history.
  List<ClipItem> mostRecent(int limit) => mostRecentOf(_clips, limit);

  /// Background de-duplication sweep: removes older verbatim-text duplicates
  /// (keeping the youngest, with merged pin/tags/collection). Duplicates can
  /// predate this rule, arrive by restore/import, or be created by edits on
  /// another device. Returns how many clips were removed.
  Future<int> dedupeText() => _enqueue(() async {
    if (_vaultLocked || !_initialized) return 0;
    final plan = planTextDedupe(_clips);
    if (plan.isEmpty) return 0;
    await _commit(() {
      _clips.removeWhere((clip) => plan.removedIds.contains(clip.id));
      for (final (index, clip) in _clips.indexed) {
        final keeper = plan.keepers[clip.id];
        if (keeper != null) _clips[index] = keeper;
      }
      _queuedIds.removeWhere(plan.removedIds.contains);
    });
    return plan.removedIds.length;
  });

  /// Undo for [delete]: puts a removed clip back unless an identical clip
  /// was captured in the meantime.
  Future<void> restore(ClipItem clip) => _enqueue(() async {
    final textKey = clipTextKey(clip);
    if (_clips.any(
      (existing) =>
          existing.id == clip.id ||
          (textKey != null && clipTextKey(existing) == textKey) ||
          existing.fingerprintMaterial == clip.fingerprintMaterial,
    )) {
      return;
    }
    clip.validate();
    await _commit(() {
      _clips.add(clip);
      _statusMessage = 'Clip restored';
    });
  });

  Future<void> eraseVault() => _enqueue(() async {
    await _repository.clear();
    _clips.clear();
    _queuedIds.clear();
    _vaultLocked = false;
    _policy = _policy.copyWith(captureEnabled: false);
    _revision += 1;
    _statusMessage = 'Local history erased. Capture remains paused.';
    notifyListeners();
  });

  Future<void> _commit(VoidCallback mutation) async {
    if (_vaultLocked) {
      throw const ClipRepositoryException('local history is unavailable');
    }
    final before = List<ClipItem>.of(_clips);
    final beforeQueue = List<String>.of(_queuedIds);
    final beforeStatus = _statusMessage;
    mutation();
    _prune(_clock().toUtc());
    _revision += 1;
    notifyListeners();
    try {
      await _persist(before);
      _scheduleBudget();
    } on Object {
      _clips
        ..clear()
        ..addAll(before);
      _queuedIds
        ..clear()
        ..addAll(beforeQueue);
      _statusMessage = beforeStatus;
      _vaultLocked = true;
      _policy = _policy.copyWith(captureEnabled: false);
      _statusMessage = 'Local history write failed. Capture is paused.';
      _revision += 1;
      notifyListeners();
      throw const ClipRepositoryException('local history write failed');
    }
  }

  /// Writes only what changed between [before] and the current window,
  /// comparing items by identity (ClipItem is immutable, so an unchanged item
  /// is the same object).
  Future<void> _persist(List<ClipItem> before) async {
    final repository = _repository;
    if (repository is! IncrementalClipRepository) {
      await repository.save(List<ClipItem>.of(_clips));
      return;
    }
    final previous = <String, ClipItem>{
      for (final clip in before) clip.id: clip,
    };
    final upserts = <ClipItem>[];
    for (final clip in _clips) {
      if (!identical(previous.remove(clip.id), clip)) upserts.add(clip);
    }
    if (upserts.isEmpty && previous.isEmpty) return;
    await (repository as IncrementalClipRepository).applyChanges(
      upserts: upserts,
      deletedIds: previous.keys.toSet(),
      current: List<ClipItem>.unmodifiable(_clips),
    );
  }

  bool _budgetScheduled = false;

  /// Retires items one at a time until the storage budget holds (items 1/8).
  /// Coalesced: a burst of captures schedules one pass.
  void _scheduleBudget() {
    final repository = _repository;
    if (_budgetScheduled || repository is! IncrementalClipRepository) return;
    _budgetScheduled = true;
    unawaited(
      _enqueue(() async {
        _budgetScheduled = false;
        if (_vaultLocked) return;
        final retired = await (repository as IncrementalClipRepository)
            .enforceBudget(storageBudget);
        if (retired.isEmpty) return;
        final ids = retired.map((r) => r.id).toSet();
        _clips.removeWhere((clip) => ids.contains(clip.id));
        _queuedIds.removeWhere(ids.contains);
        _revision += 1;
        notifyListeners();
      }).catchError((Object _) {}),
    );
  }

  /// Applies the storage budget now, e.g. after the user lowers the limit.
  Future<List<Retirement>> enforceStorageBudget() => _enqueue(() async {
    final repository = _repository;
    if (_vaultLocked || repository is! IncrementalClipRepository) {
      return const <Retirement>[];
    }
    final retired = await (repository as IncrementalClipRepository)
        .enforceBudget(storageBudget);
    final ids = retired.map((r) => r.id).toSet();
    if (ids.isNotEmpty) {
      _clips.removeWhere((clip) => ids.contains(clip.id));
      _queuedIds.removeWhere(ids.contains);
      _revision += 1;
      notifyListeners();
    }
    return retired;
  });

  void _prune(DateTime now) {
    final cutoff = now.subtract(_policy.retention);
    final removed = _clips
        .where((clip) => !clip.pinned && clip.createdAt.isBefore(cutoff))
        .map((clip) => clip.id)
        .toSet();
    _clips.removeWhere((clip) => removed.contains(clip.id));

    final unpinned = _clips.where((clip) => !clip.pinned).toList()
      ..sort((a, b) => b.sortTimestamp.compareTo(a.sortTimestamp));
    if (unpinned.length > _policy.maxHistoryItems) {
      removed.addAll(
        unpinned.skip(_policy.maxHistoryItems).map((clip) => clip.id),
      );
      _clips.removeWhere((clip) => removed.contains(clip.id));
    }
    _queuedIds.removeWhere(removed.contains);
  }

  int _indexOf(String id) {
    final index = _clips.indexWhere((clip) => clip.id == id);
    if (index < 0) throw StateError('clip not found');
    return index;
  }

  String _nextId(DateTime now) {
    _idCounter += 1;
    return '${now.microsecondsSinceEpoch.toRadixString(36)}-${_idCounter.toRadixString(36)}';
  }

  @override
  void dispose() {
    _semanticSearch.dispose();
    unawaited(_searchSubscription?.cancel());
    unawaited(_queries.close());
    unawaited(_localEvents.close());
    if (_repository case final ClosableClipRepository closable) {
      unawaited(closable.close());
    }
    super.dispose();
  }

  Future<T> _enqueue<T>(Future<T> Function() operation) {
    final completer = Completer<T>();
    _operationTail = _operationTail.then((_) async {
      try {
        completer.complete(await operation());
      } on Object catch (error, stackTrace) {
        completer.completeError(error, stackTrace);
      }
    });
    return completer.future;
  }
}
