import 'package:cliptown_app/history/quick_paste_policy.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('empty, short, duplicate and long snapshots are bounded', () {
    const policy = QuickPastePolicy();
    expect(policy.open([]).move(0, 1), isNull);
    final short = policy.open(['a', 'a', 'b']);
    expect(short.items, ['a', 'b']);
    expect(short.atNumber(0), isNull);
    expect(short.atNumber(3), isNull);
    expect(short.move(0, -1), 1);
    expect(short.move(1, 1), 0);
    expect(policy.open(['a', 'b', 'c', 'd', 'e', 'f']).items.length, 5);
  });

  test(
    'remote confirmation is consumed only by a valid committed selection',
    () {
      final policy = const QuickPastePolicy().admittedRemoteCandidate(
        'remote-1',
      );
      final snapshot = policy.open(['remote-1', 'local']);
      expect(policy.interceptOrdinaryPaste(), isTrue);
      expect(policy.commitSelection(snapshot, 5), same(policy));
      final committed = policy.commitSelection(snapshot, 2);
      expect(committed.interceptOrdinaryPaste(), isFalse);
      expect(policy.interceptOrdinaryPaste(), isTrue);
    },
  );

  test('old picker cannot consume a newer remote revision', () {
    final policy = const QuickPastePolicy().admittedRemoteCandidate('r1');
    final snapshot = policy.open(['r1']);
    final newer = policy.admittedRemoteCandidate('r2');
    expect(newer.commitSelection(snapshot, 1), same(newer));
    expect(newer.pending, 'r2');
    expect(newer.localCopy().interceptOrdinaryPaste(), isFalse);
  });
}
