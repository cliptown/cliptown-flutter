import 'package:cliptown_app/cliptown_app.dart';
import 'package:cliptown_app/history/clip_item.dart';
import 'package:cliptown_app/history/clip_repository.dart';
import 'package:cliptown_app/history/feed/clip_feed.dart';
import 'package:cliptown_app/quick_paste/quick_paste_controller.dart';
import 'package:cliptown_app/src/clip_store.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

final DateTime _now = DateTime.utc(2026, 12, 12, 12);

ClipItem _clip(String id, int minutesAgo) {
  final at = _now.subtract(Duration(minutes: minutesAgo));
  return ClipItem(
    id: id,
    kind: ClipKind.text,
    title: id,
    text: 'text of $id',
    createdAt: at,
    lastUsedAt: at,
  );
}

final class _FakePanel implements QuickPastePanelPort {
  int enters = 0;
  final List<bool> exits = <bool>[];
  bool focusedBefore = false;

  @override
  Future<bool> enter() async {
    enters += 1;
    return focusedBefore;
  }

  @override
  Future<void> exit({required bool returnFocus}) async =>
      exits.add(returnFocus);
}

void main() {
  late ClipStore store;
  late List<String> copied;
  late _FakePanel panel;
  late QuickPasteController quick;

  Future<void> setUpWith(int count) async {
    store = ClipStore(
      repository: MemoryClipRepository(
        seed: <ClipItem>[for (var i = 0; i < count; i++) _clip('c$i', i + 1)],
      ),
      clock: () => _now,
    );
    await store.initialize();
    copied = <String>[];
    panel = _FakePanel();
    quick = QuickPasteController(
      store: store,
      copy: (clip) async => copied.add(clip.id),
      panel: panel,
      clock: () => _now,
    );
  }

  tearDown(() {
    quick.dispose();
    store.dispose();
  });

  test('offers the five most recent, newest first', () async {
    await setUpWith(8);
    expect(await quick.open(QuickPasteTrigger.shortcut), isTrue);
    expect(quick.items.map((c) => c.id), <String>[
      'c0',
      'c1',
      'c2',
      'c3',
      'c4',
    ]);
    expect(quick.index, 0);
    expect(panel.enters, 1);
  });

  test('fewer than five items, and none: never opens empty', () async {
    await setUpWith(2);
    await quick.open(QuickPasteTrigger.shortcut);
    expect(quick.items, hasLength(2));
    expect(await quick.choose(3), isFalse, reason: 'no item 3');
    expect(quick.isOpen, isTrue);
    await quick.dismiss();

    await setUpWith(0);
    expect(await quick.open(QuickPasteTrigger.shortcut), isFalse);
    expect(quick.isOpen, isFalse);
    expect(panel.enters, 0);
  });

  test('number keys choose; arrows wrap like a carousel', () async {
    await setUpWith(3);
    await quick.open(QuickPasteTrigger.shortcut);
    quick.move(-1);
    expect(quick.index, 2, reason: 'wraps backwards');
    quick.move(1);
    expect(quick.index, 0, reason: 'wraps forwards');
    expect(await quick.choose(2), isTrue);
    expect(copied, <String>['c1']);
    expect(quick.isOpen, isFalse);
    expect(panel.exits, <bool>[true], reason: 'focus back to previous app');
  });

  test('the shortcut again while open moves on', () async {
    await setUpWith(4);
    await quick.open(QuickPasteTrigger.shortcut);
    await quick.open(QuickPasteTrigger.shortcut);
    expect(quick.index, 1);
    expect(panel.enters, 1);
  });

  test(
    'a snapshot: history changing while open does not change the pick',
    () async {
      await setUpWith(3);
      await quick.open(QuickPasteTrigger.shortcut);
      await store.addText('something newer');
      await quick.choose(1);
      expect(copied, <String>['c0']);
    },
  );

  test(
    'a fresh arrival arms one surprise, shown first, consumed once',
    () async {
      await setUpWith(6);
      final arrival = _clip('from-other-mac', 4);
      await store.ingestRemote(<ClipItem>[arrival]);
      quick.noteArrivals(<FeedEntry>[
        FeedEntry(
          item: arrival,
          origin: ClipOrigin.bluetooth,
          presentIn: const <ClipOrigin>{ClipOrigin.bluetooth},
          contentKey: 'k',
        ),
      ]);
      expect(quick.armed, isTrue);

      await quick.open(QuickPasteTrigger.surprise);
      expect(quick.armed, isFalse, reason: 'exactly once');
      expect(quick.items.first.id, 'from-other-mac');
      expect(quick.items, hasLength(5));
      await quick.dismiss();
      expect(quick.armed, isFalse, reason: 'cancelling still consumes it');
    },
  );

  test('stale arrivals (a backfill) never surprise', () async {
    await setUpWith(2);
    quick.noteArrivals(<FeedEntry>[
      FeedEntry(
        item: _clip('old', 60 * 24),
        origin: ClipOrigin.neon,
        presentIn: const <ClipOrigin>{ClipOrigin.neon},
        contentKey: 'k',
      ),
    ]);
    expect(quick.armed, isFalse);
  });

  test('a local copy after the arrival cancels the surprise', () async {
    await setUpWith(2);
    quick.noteArrivals(<FeedEntry>[
      FeedEntry(
        item: _clip('remote', 1),
        origin: ClipOrigin.bluetooth,
        presentIn: const <ClipOrigin>{ClipOrigin.bluetooth},
        contentKey: 'k',
      ),
    ]);
    expect(quick.armed, isTrue);
    await store.addText('copied here after');
    await pumpEventQueue();
    expect(quick.armed, isFalse);
  });

  test('when ClipTown had focus, focus stays in ClipTown', () async {
    await setUpWith(2);
    panel.focusedBefore = true;
    await quick.open(QuickPasteTrigger.shortcut);
    await quick.dismiss();
    expect(panel.exits, <bool>[false]);
  });

  testWidgets('the overlay shows numbered tiles and handles keys', (
    tester,
  ) async {
    await tester.runAsync(() => setUpWith(3));
    tester.view.physicalSize = const Size(800, 260);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(ClipTownApp(store: store, quickPaste: quick));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('quick-paste-panel')), findsNothing);

    await tester.runAsync(() => quick.open(QuickPasteTrigger.shortcut));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('quick-paste-panel')), findsOneWidget);
    expect(find.byKey(const Key('quick-paste-item-3')), findsOneWidget);
    expect(find.byKey(const Key('quick-paste-item-4')), findsNothing);
    expect(tester.takeException(), isNull);

    await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
    await tester.pump();
    expect(quick.index, 1);
    await tester.sendKeyEvent(LogicalKeyboardKey.digit3);
    await tester.pumpAndSettle();
    expect(copied, <String>['c2']);
    expect(find.byKey(const Key('quick-paste-panel')), findsNothing);
  });
}
