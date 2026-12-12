import 'package:cliptown_app/history/quick_paste_policy.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('empty, short, duplicate and long snapshots are bounded', () {
    final policy = QuickPastePolicy();
    expect(policy.open([]).move(0, 1), isNull);
    final short = policy.open(['a', 'a', 'b']);
    expect(short.items, ['a', 'b']);
    expect(short.atNumber(0), isNull);
    expect(short.atNumber(3), isNull);
    expect(short.move(0, -1), 1);
    expect(short.move(1, 1), 0);
    expect(policy.open(['a', 'b', 'c', 'd', 'e', 'f']).items.length, 5);
  });

  test('remote confirmation is consumed only by a valid committed selection', () {
    final policy = QuickPastePolicy()..admittedRemoteCandidate('remote-1');
    final snapshot = policy.open(['remote-1', 'local']);
    expect(policy.interceptOrdinaryPaste, isTrue);
    expect(policy.commitSelection(snapshot, 5), isFalse);
    expect(policy.interceptOrdinaryPaste, isTrue);
    expect(policy.commitSelection(snapshot, 2), isTrue);
    expect(policy.interceptOrdinaryPaste, isFalse);
  });

  test('old picker cannot consume a newer remote revision', () {
    final policy = QuickPastePolicy()..admittedRemoteCandidate('r1');
    final snapshot = policy.open(['r1']);
    policy.admittedRemoteCandidate('r2');
    expect(policy.commitSelection(snapshot, 1), isTrue);
    expect(policy.pending, 'r2');
    policy.localCopy();
    expect(policy.interceptOrdinaryPaste, isFalse);
  });
}
