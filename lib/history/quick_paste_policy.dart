/// Pure quick-paste policy. The platform adapter owns actual clipboard writes.
/// Version tokens identify immutable clip revisions, not plaintext content.
class QuickPasteSnapshot {
  QuickPasteSnapshot(Iterable<String> recent, this.surpriseVersion)
      : items = List.unmodifiable(_boundedUnique(recent));

  // The storage adapter supplies a finite, bounded metadata page. The
  // accumulator never contains more than five IDs.
  static List<String> _boundedUnique(Iterable<String> recent) =>
      recent.fold<List<String>>(
        const [],
        (items, id) => items.length == 5 || items.contains(id)
            ? items
            : [...items, id],
      );

  final List<String> items;
  final String? surpriseVersion;

  String? atNumber(int number) =>
      number >= 1 && number <= items.length ? items[number - 1] : null;

  int? move(int index, int delta) {
    if (items.isEmpty) return null;
    if (index < 0 || index >= items.length) return 0;
    return (index + delta) % items.length;
  }
}

class QuickPastePolicy {
  const QuickPastePolicy({this.pending});
  final String? pending;

  /// Reconciliation must reject replayed operations before admission.
  QuickPastePolicy admittedRemoteCandidate(String version) =>
      QuickPastePolicy(pending: version);

  QuickPastePolicy localCopy() => const QuickPastePolicy();

  bool interceptOrdinaryPaste() => pending != null;

  QuickPasteSnapshot open(Iterable<String> recent) =>
      QuickPasteSnapshot(recent, pending);

  /// Call only after the platform adapter has successfully committed a paste.
  /// Cancellation and failure leave this immutable state unchanged.
  QuickPastePolicy commitSelection(QuickPasteSnapshot snapshot, int number) =>
      snapshot.atNumber(number) != null && pending == snapshot.surpriseVersion
          ? const QuickPastePolicy()
          : this;
}
