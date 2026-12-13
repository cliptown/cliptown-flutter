import 'package:cliptown_app/cliptown_app.dart';
import 'package:cliptown_app/history/capture_policy.dart';
import 'package:cliptown_app/history/clip_item.dart';
import 'package:cliptown_app/history/clip_repository.dart';
import 'package:cliptown_app/src/clip_store.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

/// Large histories must stay cheap: only rows in frame are built, and a new
/// clip at the top reuses every existing row instead of rebuilding it.
void main() {
  const count = 3000;
  final base = DateTime.utc(2026, 12, 1, 12);
  var now = base;

  Future<ClipStore> bigStore() async {
    final store = ClipStore(
      repository: MemoryClipRepository(
        seed: <ClipItem>[
          for (var i = 0; i < count; i++)
            ClipItem(
              id: 'clip-$i',
              kind: ClipKind.text,
              title: 'Clip $i',
              text: 'payload number $i',
              createdAt: base.subtract(Duration(seconds: i)),
              lastUsedAt: base.subtract(Duration(seconds: i)),
            ),
        ],
      ),
      policy: const CapturePolicy(maxHistoryItems: 5000),
      clock: () => now,
    );
    await store.initialize();
    return store;
  }

  // _ClipCard is private; identify rows by their runtime type and clip id.
  Map<String, Widget> builtCards(WidgetTester tester) => <String, Widget>{
    for (final widget in tester.allWidgets)
      if (widget.runtimeType.toString() == '_ClipCard')
        ((widget as dynamic).clip as ClipItem).id: widget,
  };

  testWidgets('3000 clips: only rows in frame are built', (tester) async {
    tester.view.physicalSize = const Size(1200, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final store = await bigStore();
    expect(store.visibleClips, hasLength(count));

    await tester.pumpWidget(ClipTownApp(store: store));
    await tester.pumpAndSettle();
    final built = builtCards(tester);
    expect(built.length, greaterThan(3));
    expect(built.length, lessThan(40), reason: 'lazy: not $count rows');
  });

  testWidgets('a new clip at the top reuses the rows already on screen', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1200, 3000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final store = await bigStore();
    await tester.pumpWidget(ClipTownApp(store: store));
    await tester.pumpAndSettle();
    final before = builtCards(tester);

    now = base.add(const Duration(minutes: 1));
    await tester.runAsync(() => store.addText('brand new clip'));
    await tester.pumpAndSettle();
    final after = builtCards(tester);

    expect(store.visibleClips.first.text, 'brand new clip');
    expect(after.containsKey(store.visibleClips.first.id), isTrue);
    // Rows 9+ have no quick-copy label and are unselected, so nothing they
    // render changed: the very same widget instances must be reused.
    final stable = <String>[
      for (final id in before.keys)
        if (after.containsKey(id) &&
            store.visibleClips.indexWhere((clip) => clip.id == id) > 9)
          id,
    ];
    expect(stable, isNotEmpty);
    for (final id in stable) {
      expect(identical(before[id], after[id]), isTrue, reason: id);
    }
  });
}
