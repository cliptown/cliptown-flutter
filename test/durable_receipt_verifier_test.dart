import 'dart:convert';

import 'package:cliptown_app/sync/durable_receipt_verifier.dart';
import 'package:cryptography/cryptography.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  final claim = <String, Object?>{
    'key_id': 'test-key',
    'epoch': 'test-epoch',
    'owner': 'a' * 64,
    'clip': 'test-clip',
    'seq': 9,
    'digest': 'b' * 64,
    'bytes': 42,
    'archive': 'test-archive',
    'until': 1000,
  };

  test('canonical bytes match the Node reference order', () {
    final expected =
        '["cliptown.durable-archive-claim.v1","test-key",'
        '"test-epoch","${'a' * 64}","test-clip",9,"${'b' * 64}",42,'
        '"test-archive",1000]';
    expect(utf8.decode(canonicalDurableClaim(claim)!), expected);
    expect(
      canonicalDurableClaim(Map.fromEntries(claim.entries.toList().reversed)),
      canonicalDurableClaim(claim),
    );
  });

  test('canonicalization rejects malformed claims', () {
    for (final field in claim.keys) {
      final missing = Map<String, Object?>.of(claim)..remove(field);
      expect(canonicalDurableClaim(missing), isNull, reason: field);
    }
    expect(canonicalDurableClaim({...claim, 'extra': true}), isNull);
    expect(canonicalDurableClaim({...claim, 'seq': 0}), isNull);
    expect(canonicalDurableClaim({...claim, 'bytes': 42.0}), isNull);
    expect(canonicalDurableClaim({...claim, 'owner': 'A' * 64}), isNull);
  });

  test(
    'verify exact binding and reject changed claims, trust or expiry',
    () async {
      final algorithm = Ed25519();
      final pair = await algorithm.newKeyPair();
      final publicKey = await pair.extractPublicKey();
      final other = await (await algorithm.newKeyPair()).extractPublicKey();
      final signed = await algorithm.sign(
        canonicalDurableClaim(claim)!,
        keyPair: pair,
      );

      Future<bool> check({
        Map<String, Object?>? candidate,
        Map<String, Object?>? expected,
        SimplePublicKey? key,
        List<int>? signature,
        String epoch = 'test-epoch',
        int now = 999,
      }) => verifyDurableClaim(
        claim: candidate ?? claim,
        signature: signature ?? signed.bytes,
        expected: expected ?? claim,
        trustedKeyId: 'test-key',
        trustedEpoch: epoch,
        trustedPublicKey: key ?? publicKey,
        now: now,
      );

      expect(await check(), isTrue);
      for (final entry in claim.entries) {
        final value = entry.value;
        final changed = value is int
            ? value + 1
            : entry.key == 'owner' || entry.key == 'digest'
            ? 'c' * 64
            : '$value-changed';
        expect(
          await check(candidate: {...claim, entry.key: changed}),
          isFalse,
          reason: entry.key,
        );
      }
      expect(await check(key: other), isFalse);
      expect(await check(epoch: 'rotated'), isFalse);
      expect(await check(now: 1000), isFalse);
      expect(await check(now: -1), isFalse);
      expect(await check(expected: {...claim, 'seq': 10}), isFalse);
      expect(await check(candidate: {...claim, 'extra': true}), isFalse);
      expect(
        await check(candidate: {...claim, 'seq': 9007199254740992}),
        isFalse,
      );
      expect(
        await check(candidate: {...claim, 'clip': 'test-clip\n'}),
        isFalse,
      );
      expect(await check(signature: signed.bytes.sublist(1)), isFalse);
      expect(await check(signature: List<int>.filled(64, 0)), isFalse);
    },
  );
}
