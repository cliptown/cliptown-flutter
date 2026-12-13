/// Pure, deterministic local-retention planner.
///
/// The same rules are implemented by the `cliptown-storage-doctor` CLI
/// (`cliptown-cli`), and both are checked against the shared vectors in
/// `test/fixtures/eviction_vectors.json`, so the desktop app and the offline
/// cleanup tool always retire the same items in the same order.
///
/// Rules, applied in order, one item at a time:
///
/// 1. Pinned items are never retired.
/// 2. **Count cap.** While more than [StorageBudget.maxItems] unpinned items
///    remain, retire the oldest unpinned item.
/// 3. **Soft byte limit.** While the total exceeds
///    [StorageBudget.softMaxBytes], retire the *largest* item that is at least
///    [StorageBudget.largeItemBytes] and is backed up to **both** Cloudflare D1
///    and Neon. Items that are not backed up to both are never retired early.
/// 4. **Hard byte limit.** While the total exceeds [StorageBudget.maxBytes]:
///    retire the largest item backed up to both clouds if there is one,
///    otherwise (cloud sync could not keep up) the oldest unpinned item.
///
/// Ties break by older `sortAtMs`, then by `id`, so the plan is a total order.
library;

import 'package:flutter/foundation.dart';

@immutable
final class StorageBudget {
  const StorageBudget({
    this.maxItems = 1000,
    this.maxBytes = defaultMaxBytes,
    int? softMaxBytes,
    this.largeItemBytes = defaultLargeItemBytes,
  }) : softMaxBytes = softMaxBytes ?? (maxBytes * 4) ~/ 5;

  /// Roughly 2 GB of local clip payload.
  static const int defaultMaxBytes = 2000000000;

  /// Items of at least 1 MiB are "large" for early retirement.
  static const int defaultLargeItemBytes = 1 << 20;

  final int maxItems;
  final int maxBytes;
  final int softMaxBytes;
  final int largeItemBytes;

  void validate() {
    if (maxItems < 1 || maxItems > 1000000) {
      throw RangeError.range(maxItems, 1, 1000000, 'maxItems');
    }
    if (maxBytes < 1 << 20) {
      throw RangeError.value(maxBytes, 'maxBytes', 'must be at least 1 MiB');
    }
    if (softMaxBytes < 0 || softMaxBytes > maxBytes) {
      throw RangeError.range(softMaxBytes, 0, maxBytes, 'softMaxBytes');
    }
    if (largeItemBytes < 0) {
      throw RangeError.value(largeItemBytes, 'largeItemBytes');
    }
  }
}

@immutable
final class RetentionCandidate {
  const RetentionCandidate({
    required this.id,
    required this.bytes,
    required this.sortAtMs,
    required this.pinned,
    required this.backedUpToBoth,
  });

  final String id;
  final int bytes;
  final int sortAtMs;
  final bool pinned;

  /// True only when the current content digest is confirmed by both D1 and
  /// Neon receipts.
  final bool backedUpToBoth;
}

enum RetirementReason {
  countCap,
  softLimitBackedUp,
  hardLimitBackedUp,
  hardLimitUnsynced,
}

@immutable
final class Retirement {
  const Retirement(this.id, this.reason, this.bytes);

  final String id;
  final RetirementReason reason;
  final int bytes;

  @override
  String toString() => 'Retirement($id, ${reason.name}, $bytes)';
}

@immutable
final class RetentionPlan {
  const RetentionPlan({
    required this.retirements,
    required this.remainingItems,
    required this.remainingBytes,
    required this.overBudgetWithPinnedOnly,
  });

  /// In execution order. Execute one at a time.
  final List<Retirement> retirements;
  final int remainingItems;
  final int remainingBytes;

  /// The hard byte limit is still exceeded and only pinned items remain.
  final bool overBudgetWithPinnedOnly;

  bool get isEmpty => retirements.isEmpty;
}

int _olderFirst(RetentionCandidate a, RetentionCandidate b) {
  final byAge = a.sortAtMs.compareTo(b.sortAtMs);
  return byAge != 0 ? byAge : a.id.compareTo(b.id);
}

int _largerFirst(RetentionCandidate a, RetentionCandidate b) {
  final bySize = b.bytes.compareTo(a.bytes);
  return bySize != 0 ? bySize : _olderFirst(a, b);
}

RetentionPlan planRetention(
  Iterable<RetentionCandidate> candidates,
  StorageBudget budget,
) {
  budget.validate();
  final all = candidates.toList(growable: false);
  final ids = <String>{};
  var totalBytes = 0;
  for (final item in all) {
    if (item.bytes < 0) throw ArgumentError.value(item.bytes, 'bytes');
    if (!ids.add(item.id)) throw ArgumentError.value(item.id, 'duplicate id');
    totalBytes += item.bytes;
  }

  // Unpinned items, oldest first, and the backed-up subset, largest first.
  final byAge = all.where((item) => !item.pinned).toList()..sort(_olderFirst);
  final backedUpBySize = byAge.where((item) => item.backedUpToBoth).toList()
    ..sort(_largerFirst);
  final retired = <String>{};
  final retirements = <Retirement>[];
  var unpinnedCount = byAge.length;
  var ageCursor = 0;
  var sizeCursor = 0;

  void retire(RetentionCandidate item, RetirementReason reason) {
    retired.add(item.id);
    retirements.add(Retirement(item.id, reason, item.bytes));
    totalBytes -= item.bytes;
    unpinnedCount -= 1;
  }

  RetentionCandidate? nextOldest() {
    while (ageCursor < byAge.length && retired.contains(byAge[ageCursor].id)) {
      ageCursor += 1;
    }
    return ageCursor < byAge.length ? byAge[ageCursor] : null;
  }

  RetentionCandidate? nextLargestBackedUp({int minimumBytes = 0}) {
    while (sizeCursor < backedUpBySize.length &&
        retired.contains(backedUpBySize[sizeCursor].id)) {
      sizeCursor += 1;
    }
    if (sizeCursor >= backedUpBySize.length) return null;
    final item = backedUpBySize[sizeCursor];
    // Sorted largest first: if the largest is too small, all are.
    return item.bytes >= minimumBytes ? item : null;
  }

  while (unpinnedCount > budget.maxItems) {
    retire(nextOldest()!, RetirementReason.countCap);
  }

  while (totalBytes > budget.softMaxBytes) {
    final item = nextLargestBackedUp(minimumBytes: budget.largeItemBytes);
    if (item == null) break;
    retire(item, RetirementReason.softLimitBackedUp);
  }

  while (totalBytes > budget.maxBytes) {
    final backedUp = nextLargestBackedUp();
    if (backedUp != null) {
      retire(backedUp, RetirementReason.hardLimitBackedUp);
      continue;
    }
    final oldest = nextOldest();
    if (oldest == null) break;
    retire(oldest, RetirementReason.hardLimitUnsynced);
  }

  return RetentionPlan(
    retirements: List<Retirement>.unmodifiable(retirements),
    remainingItems: all.length - retirements.length,
    remainingBytes: totalBytes,
    overBudgetWithPinnedOnly: totalBytes > budget.maxBytes,
  );
}
