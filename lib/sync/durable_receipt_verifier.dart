import 'dart:convert';

import 'package:cryptography/cryptography.dart';

/// Wire authentication only. A valid signature is NOT proof of a recoverable
/// hold and MUST NOT authorize local deletion. No issuer is configured here.
const durableClaimDomain = 'cliptown.durable-archive-claim.v1';
const _fields = <String>[
  'key_id',
  'epoch',
  'owner',
  'clip',
  'seq',
  'digest',
  'bytes',
  'archive',
  'until',
];
const _binding = <String>['owner', 'clip', 'seq', 'digest', 'bytes', 'archive'];
const _maxSafeInteger = 9007199254740991;

bool _matches(Object? value, String pattern) {
  if (value is! String) return false;
  final match = RegExp(pattern).matchAsPrefix(value);
  return match != null && match.end == value.length;
}

bool _safePositive(Object? value) =>
    value is int && value > 0 && value <= _maxSafeInteger;

/// Canonical UTF-8 JSON array, interoperable with the Worker reference.
/// ASCII-only identifiers avoid ambiguities in escaping and normalization.
/// Returns null for invalid claims; callers must not sign or verify them.
List<int>? canonicalDurableClaim(Map<String, Object?> claim) {
  if (claim.length != _fields.length ||
      !_fields.every(claim.containsKey) ||
      ![
        'key_id',
        'epoch',
        'clip',
        'archive',
      ].every((k) => _matches(claim[k], r'[A-Za-z0-9_.:-]{1,128}')) ||
      !['owner', 'digest'].every((k) => _matches(claim[k], r'[0-9a-f]{64}')) ||
      !['seq', 'bytes', 'until'].every((k) => _safePositive(claim[k]))) {
    return null;
  }
  return utf8.encode(
    jsonEncode(<Object?>[
      durableClaimDomain,
      for (final field in _fields) claim[field],
    ]),
  );
}

/// Verify an independently trusted issuer and expected ciphertext revision.
/// The caller must obtain trust and expected values locally, not from the
/// received envelope. [now] and 'until' use the same agreed integer clock
/// units; the reference uses ticks until a production time contract exists.
Future<bool> verifyDurableClaim({
  required Map<String, Object?> claim,
  required List<int> signature,
  required Map<String, Object?> expected,
  required String trustedKeyId,
  required String trustedEpoch,
  required SimplePublicKey trustedPublicKey,
  required int now,
}) async {
  try {
    final snapshot = Map<String, Object?>.of(claim);
    final canonical = canonicalDurableClaim(snapshot);
    if (canonical == null ||
        now < 0 ||
        now > _maxSafeInteger ||
        snapshot['key_id'] != trustedKeyId ||
        snapshot['epoch'] != trustedEpoch ||
        (snapshot['until'] as int) <= now ||
        !_binding.every((key) => snapshot[key] == expected[key]) ||
        trustedPublicKey.type != KeyPairType.ed25519 ||
        trustedPublicKey.bytes.length != 32 ||
        signature.length != 64 ||
        signature.any((byte) => byte < 0 || byte > 255)) {
      return false;
    }
    return await Ed25519().verify(
      canonical,
      signature: Signature(
        List<int>.of(signature),
        publicKey: trustedPublicKey,
      ),
    );
  } on Object {
    return false;
  }
}
