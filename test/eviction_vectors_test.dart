import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:cliptown_app/history/storage/eviction_planner.dart';
import 'package:flutter_test/flutter_test.dart';

/// Golden retention vectors shared with the offline storage CLI
/// (cliptown-cli `cliptown-storage`, `tests/fixtures/eviction_vectors.json`),
/// so the app and the CLI retire exactly the same items in the same order.
///
/// Regenerate after an intentional planner change:
///   UPDATE_EVICTION_VECTORS=1 flutter test test/eviction_vectors_test.dart
const String _path = 'test/fixtures/eviction_vectors.json';

List<Map<String, Object?>> _generate() {
  final random = Random(20261212);
  final vectors = <Map<String, Object?>>[];
  for (var v = 0; v < 120; v++) {
    final count = random.nextInt(40);
    final candidates = <RetentionCandidate>[
      for (var i = 0; i < count; i++)
        RetentionCandidate(
          id: 'c${random.nextInt(1000)}-$i',
          bytes: random.nextInt(10) == 0
              ? 1000000 + random.nextInt(4000000)
              : random.nextInt(200000),
          // Collisions on purpose: ties must break the same way.
          sortAtMs: random.nextInt(50),
          pinned: random.nextInt(8) == 0,
          backedUpToBoth: random.nextBool(),
        ),
    ];
    final maxBytes = (1 << 20) + random.nextInt(8000000);
    final budget = StorageBudget(
      maxItems: 1 + random.nextInt(30),
      maxBytes: maxBytes,
      softMaxBytes: random.nextBool() ? null : random.nextInt(maxBytes + 1),
      largeItemBytes: 500000 + random.nextInt(1500000),
    );
    final plan = planRetention(candidates, budget);
    vectors.add(<String, Object?>{
      'budget': <String, Object?>{
        'max_items': budget.maxItems,
        'max_bytes': budget.maxBytes,
        'soft_max_bytes': budget.softMaxBytes,
        'large_item_bytes': budget.largeItemBytes,
      },
      'candidates': <Map<String, Object?>>[
        for (final c in candidates)
          <String, Object?>{
            'id': c.id,
            'bytes': c.bytes,
            'sort_at_ms': c.sortAtMs,
            'pinned': c.pinned,
            'backed_up_to_both': c.backedUpToBoth,
          },
      ],
      'expected': <String, Object?>{
        'retirements': <Map<String, Object?>>[
          for (final r in plan.retirements)
            <String, Object?>{
              'id': r.id,
              'reason': r.reason.name,
              'bytes': r.bytes,
            },
        ],
        'remaining_items': plan.remainingItems,
        'remaining_bytes': plan.remainingBytes,
        'over_budget_with_pinned_only': plan.overBudgetWithPinnedOnly,
      },
    });
  }
  return vectors;
}

void main() {
  test('retention golden vectors match the planner', () {
    final generated = const JsonEncoder.withIndent(
      ' ',
    ).convert(<String, Object?>{'schema_version': 1, 'vectors': _generate()});
    final file = File(_path);
    if (Platform.environment['UPDATE_EVICTION_VECTORS'] == '1' ||
        !file.existsSync()) {
      file.writeAsStringSync('$generated\n');
    }
    expect(file.readAsStringSync().trim(), generated.trim());
  });
}
