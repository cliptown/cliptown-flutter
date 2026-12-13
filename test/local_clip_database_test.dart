import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:cliptown_app/history/clip_item.dart';
import 'package:cliptown_app/history/storage/eviction_planner.dart';
import 'package:cliptown_app/history/storage/local_clip_database.dart';
import 'package:flutter_test/flutter_test.dart';

ClipItem textClip(String id, String text, {int at = 0, bool pinned = false}) {
  final time = DateTime.utc(2026, 1, 1).add(Duration(minutes: at));
  return ClipItem(
    id: id,
    kind: ClipKind.text,
    title: text.length > 20 ? text.substring(0, 20) : text,
    text: text,
    createdAt: time,
    lastUsedAt: time,
    pinned: pinned,
  );
}

ClipItem imageClip(String id, int bytes, {int at = 0}) {
  final time = DateTime.utc(2026, 1, 1).add(Duration(minutes: at));
  return ClipItem(
    id: id,
    kind: ClipKind.image,
    title: 'Image $id',
    dataBase64: base64Encode(Uint8List(bytes)),
    mimeType: 'image/png',
    createdAt: time,
    lastUsedAt: time,
  );
}

void main() {
  group('LocalClipDatabase', () {
    late LocalClipDatabase db;
    setUp(() => db = LocalClipDatabase.memory());

    test('search results are capped by payload bytes', () async {
      await db.applyChanges(
        upserts: <ClipItem>[
          for (var i = 0; i < 60; i++) imageClip('shot$i', 1 << 20, at: i),
        ],
        deletedIds: const <String>{},
        current: const <ClipItem>[],
      );
      final hits = await db.fullTextSearch('image', limit: 500);
      final bytes = hits.fold<int>(0, (sum, clip) => sum + clip.byteLength);
      expect(hits, isNotEmpty);
      expect(bytes, lessThanOrEqualTo(maxSearchBytes));
      expect(hits.length, lessThan(60));
      final window = await db.loadWindow(maxItems: 5000, maxBytes: 8 << 20);
      expect(window.length, lessThanOrEqualTo(8));
    });
    tearDown(() => db.close());

    test('round-trips text and binary clips, newest first', () async {
      await db.applyChanges(
        upserts: <ClipItem>[
          textClip('a', 'alpha', at: 1),
          imageClip('b', 64, at: 2),
        ],
        deletedIds: const <String>{},
        current: const <ClipItem>[],
      );
      final loaded = await db.load();
      expect(loaded.map((clip) => clip.id), <String>['b', 'a']);
      expect(base64Decode(loaded.first.dataBase64!).length, 64);
      expect(loaded.last.text, 'alpha');
    });

    test('incremental changes touch only the named rows', () async {
      await db.save(<ClipItem>[
        textClip('a', 'alpha'),
        textClip('b', 'beta', at: 1),
      ]);
      await db.applyChanges(
        upserts: <ClipItem>[
          textClip('a', 'alpha', at: 5).copyWith(pinned: true),
        ],
        deletedIds: const <String>{'b'},
        current: const <ClipItem>[],
      );
      final loaded = await db.load();
      expect(loaded.single.id, 'a');
      expect(loaded.single.pinned, isTrue);
    });

    test('full-text search covers items outside the loaded window', () async {
      await db.save(<ClipItem>[
        for (var i = 0; i < 50; i++)
          textClip('c$i', 'filler text number $i', at: i),
        textClip('needle', 'the quick brown giraffe', at: -100),
      ]);
      final window = await db.loadWindow(maxItems: 10, maxBytes: 1 << 30);
      expect(window.any((clip) => clip.id == 'needle'), isFalse);
      final hits = await db.fullTextSearch('giraf');
      expect(hits.single.id, 'needle');
      expect(await db.fullTextSearch('*)"('), isEmpty);
    });

    test('editing content refreshes the full-text index', () async {
      await db.save(<ClipItem>[textClip('a', 'original words')]);
      await db.save(<ClipItem>[textClip('a', 'replacement words')]);
      expect(await db.fullTextSearch('original'), isEmpty);
      expect((await db.fullTextSearch('replacement')).single.id, 'a');
    });

    test(
      'window respects the byte budget but always includes pinned',
      () async {
        await db.save(<ClipItem>[
          imageClip('big1', 1000, at: 3),
          imageClip('big2', 1000, at: 2),
          textClip('pin', 'pinned', at: 0, pinned: true),
        ]);
        final window = await db.loadWindow(maxItems: 10, maxBytes: 1500);
        expect(window.map((clip) => clip.id), <String>['pin', 'big1']);
      },
    );

    test('vectors accept 1..2048 dimensions and are dropped on edit', () async {
      await db.save(<ClipItem>[textClip('a', 'alpha')]);
      final vector = Float32List(2048)..[0] = 1;
      db.putVector(
        clipId: 'a',
        space: 'test/m/2048',
        vector: vector,
        sourceSha256: 'x',
      );
      expect(db.vectorsInSpace('test/m/2048').single.$2.length, 2048);
      expect(
        () => db.putVector(
          clipId: 'a',
          space: 's',
          vector: Float32List(2049),
          sourceSha256: 'x',
        ),
        throwsRangeError,
      );
      await db.save(<ClipItem>[textClip('a', 'changed')]);
      expect(db.vectorsInSpace('test/m/2048'), isEmpty);
    });

    test('receipts only count for the current content digest', () async {
      final clip = textClip('a', 'alpha');
      await db.save(<ClipItem>[clip]);
      final digest = clipContentSha256(clip);
      final now = DateTime.utc(2026);
      expect(db.recordCloudReceipt('a', CloudTarget.d1, 'stale', now), isFalse);
      expect(db.recordCloudReceipt('a', CloudTarget.d1, digest, now), isTrue);
      expect(db.stats().backedUpToBoth, 0);
      db.recordCloudReceipt('a', CloudTarget.neon, digest, now);
      expect(db.stats().backedUpToBoth, 1);
      expect(db.pendingUploads(CloudTarget.neon), isEmpty);
      // Editing content invalidates both receipts.
      await db.save(<ClipItem>[textClip('a', 'beta')]);
      expect(db.stats().backedUpToBoth, 0);
    });

    test('enforceBudget preserves history even with both cloud observations', () async {
      await db.save(<ClipItem>[
        imageClip('old-small', 2 << 20, at: 0),
        imageClip('new-large', 3 << 20, at: 5),
        textClip('recent', 'hello', at: 9),
      ]);
      final large = (await db.findById('new-large'))!;
      for (final target in CloudTarget.values) {
        db.recordCloudReceipt(
          large.id,
          target,
          clipContentSha256(large),
          DateTime.utc(2026),
        );
      }
      final retired = await db.enforceBudget(
        const StorageBudget(
          maxItems: 100,
          maxBytes: 4 << 20,
          softMaxBytes: 4 << 20,
        ),
      );
      expect(retired, isEmpty);
      expect(await db.findById('new-large'), isNotNull);
      expect(await db.findById('old-small'), isNotNull);
      expect(await db.findById('recent'), isNotNull);
    });

    test('directory lock excludes a second history owner until close', () async {
      final dir = await Directory.systemTemp.createTemp('cliptown-lock');
      addTearDown(() => dir.delete(recursive: true));
      final path = '${dir.path}/$localClipDatabaseFileName';
      final first = LocalClipDatabase(path);
      final second = LocalClipDatabase(path);
      addTearDown(first.close);
      addTearDown(second.close);
      await first.save(<ClipItem>[textClip('a', 'alpha')]);
      await expectLater(second.load(), throwsA(anything));
      await first.close();
      expect((await second.load()).single.id, 'a');
      await expectLater(first.load(), throwsStateError);
    });

    test('file database persists across reopen', () async {
      final dir = await Directory.systemTemp.createTemp('cliptown-db');
      addTearDown(() => dir.delete(recursive: true));
      final path = '${dir.path}/$localClipDatabaseFileName';
      final first = LocalClipDatabase(path);
      await first.save(<ClipItem>[textClip('a', 'alpha')]);
      await first.close();
      final second = LocalClipDatabase(path);
      expect((await second.load()).single.id, 'a');
      await second.close();
    });
  });

  group('planRetention', () {
    const mb = 1 << 20;

    test('pinned items are never retired', () {
      final plan = planRetention(const <RetentionCandidate>[
        RetentionCandidate(
          id: 'p',
          bytes: 50 * mb,
          sortAtMs: 0,
          pinned: true,
          backedUpToBoth: true,
        ),
      ], const StorageBudget(maxItems: 1, maxBytes: 10 * mb));
      expect(plan.isEmpty, isTrue);
      expect(plan.overBudgetWithPinnedOnly, isTrue);
    });

    test('count cap previews only matching observations, oldest first', () {
      final plan = planRetention(<RetentionCandidate>[
        for (var i = 0; i < 5; i++)
          RetentionCandidate(
            id: 'i$i',
            bytes: 1,
            sortAtMs: i,
            pinned: false,
            backedUpToBoth: i == 1 || i == 3,
          ),
      ], const StorageBudget(maxItems: 3, maxBytes: 10 * mb));
      expect(plan.retirements.map((r) => r.id), <String>['i1', 'i3']);
    });

    test('soft limit never retires items missing a backup', () {
      final plan = planRetention(
        const <RetentionCandidate>[
          RetentionCandidate(
            id: 'unsynced',
            bytes: 9 * mb,
            sortAtMs: 0,
            pinned: false,
            backedUpToBoth: false,
          ),
        ],
        const StorageBudget(
          maxItems: 10,
          maxBytes: 10 * mb,
          softMaxBytes: 1 * mb,
        ),
      );
      expect(plan.isEmpty, isTrue);
    });

    test(
      'hard and count limits preserve unmatched items',
      () {
        final plan = planRetention(const <RetentionCandidate>[
          RetentionCandidate(
            id: 'old',
            bytes: 6 * mb,
            sortAtMs: 0,
            pinned: false,
            backedUpToBoth: false,
          ),
          RetentionCandidate(
            id: 'new',
            bytes: 6 * mb,
            sortAtMs: 9,
            pinned: false,
            backedUpToBoth: false,
          ),
        ], const StorageBudget(maxItems: 1, maxBytes: 10 * mb));
        expect(plan.isEmpty, isTrue);
        expect(plan.remainingItems, 2);
        expect(plan.remainingBytes, 12 * mb);
        expect(plan.overBudgetWithPinnedOnly, isFalse);
      },
    );

    test('randomised invariants', () {
      final random = Random(42);
      for (var round = 0; round < 500; round++) {
        final items = <RetentionCandidate>[
          for (var i = 0; i < random.nextInt(40); i++)
            RetentionCandidate(
              id: 'r$i',
              bytes: random.nextInt(4 * mb),
              sortAtMs: random.nextInt(1000),
              pinned: random.nextInt(8) == 0,
              backedUpToBoth: random.nextBool(),
            ),
        ];
        final budget = StorageBudget(
          maxItems: 1 + random.nextInt(30),
          maxBytes: mb + random.nextInt(40 * mb),
        );
        final plan = planRetention(items, budget);
        final byId = {for (final item in items) item.id: item};
        final retired = plan.retirements.map((r) => r.id).toSet();
        expect(retired.length, plan.retirements.length, reason: 'no repeats');
        for (final r in plan.retirements) {
          final item = byId[r.id]!;
          expect(item.pinned, isFalse, reason: 'pinned retired');
          expect(item.backedUpToBoth, isTrue, reason: 'unmatched retired');
          if (r.reason == RetirementReason.softLimitBackedUp) {
            expect(item.backedUpToBoth, isTrue);
            expect(item.bytes, greaterThanOrEqualTo(budget.largeItemBytes));
          }
        }
        final survivors = items.where((item) => !retired.contains(item.id));
        final unpinned = survivors.where((item) => !item.pinned).length;
        if (unpinned > budget.maxItems) {
          expect(
            survivors.any((item) => !item.pinned && item.backedUpToBoth),
            isFalse,
          );
        }
        final bytes = survivors.fold<int>(0, (sum, item) => sum + item.bytes);
        expect(bytes, plan.remainingBytes);
        if (bytes > budget.maxBytes) {
          expect(
            survivors.any((item) => !item.pinned && item.backedUpToBoth),
            isFalse,
          );
        }
        // Determinism.
        expect(
          planRetention(items.reversed, budget).retirements.map((r) => r.id),
          plan.retirements.map((r) => r.id),
        );
      }
    });
  });
}
