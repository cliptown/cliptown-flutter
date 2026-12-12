/// Pure quick-paste policy. The platform adapter owns actual clipboard writes.
/// Version tokens identify immutable clip revisions, not plaintext content.
class QuickPasteSnapshot {
  QuickPasteSnapshot(Iterable<String> recent, this.surpriseVersion)
      : items = List.unmodifiable(_boundedUnique(recent));
  static List<String> _boundedUnique(Iterable<String> recent) {
    final items = <String>[];
    for (final id in recent) {
      if (!items.contains(id)) {
        items.add(id);
        if (items.length == 5) break;
      }
    }
    return items;
  }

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
  String? _pending;
  String? get pending => _pending;

  /// Called only after authenticated reconciliation admits a new remote
  /// revision that would otherwise become the effective paste candidate.
  /// The reconciler must filter replayed operations before calling this.
  void admittedRemoteCandidate(String version) {
    _pending = version;
  }

  /// An explicit local copy supersedes a remote surprise.
  void localCopy() {
    _pending = null;
  }

  bool get interceptOrdinaryPaste => _pending != null;

  QuickPasteSnapshot open(Iterable<String> recent) =>
      QuickPasteSnapshot(recent, _pending);

  /// Consume a confirmation only after the platform adapter has successfully
  /// committed the selected paste. Cancel/failure never calls this method.
  /// A later remote revision is not cleared by an older snapshot.
  bool commitSelection(QuickPasteSnapshot snapshot, int number) {
    if (snapshot.atNumber(number) == null) return false;
    if (_pending == snapshot.surpriseVersion) _pending = null;
    return true;
  }
}
