import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as hashing;
import 'package:cryptography/cryptography.dart';

import '../history/clip_item.dart';

/// Everything derived from the user's 32-byte sync key. The key itself never
/// leaves the device; the server sees only [ownerId], the bearer [secret]
/// (stored hashed) and ciphertext.
final class SyncCredentials {
  SyncCredentials._(
    this.ownerId,
    this.secret,
    this._contentKey,
    this._nonceKey,
  );

  final String ownerId;
  final String secret;
  final SecretKey _contentKey;
  final List<int> _nonceKey;

  static final Hkdf _hkdf = Hkdf(hmac: Hmac.sha256(), outputLength: 32);
  static final AesGcm _aes = AesGcm.with256bits();

  /// A new random sync key, base64url (43 chars, no padding).
  static String generateKey([Random? random]) {
    final r = random ?? Random.secure();
    return base64Url
        .encode(List<int>.generate(32, (_) => r.nextInt(256)))
        .replaceAll('=', '');
  }

  static List<int> decodeKey(String key) {
    final trimmed = key.trim();
    if (!RegExp(r'^[A-Za-z0-9_-]{43}$').hasMatch(trimmed)) {
      throw const FormatException('A sync key is 43 letters, digits, - or _');
    }
    return base64Url.decode('$trimmed=');
  }

  static Future<SyncCredentials> derive(String key) async {
    final secretKey = SecretKey(decodeKey(key));
    Future<List<int>> part(String info) async => (await _hkdf.deriveKey(
      secretKey: secretKey,
      nonce: utf8.encode('cliptown-sync-v1'),
      info: utf8.encode(info),
    )).extractBytes();
    final owner = await part('owner');
    final auth = await part('auth');
    return SyncCredentials._(
      owner.map((b) => b.toRadixString(16).padLeft(2, '0')).join(),
      base64Url.encode(auth).replaceAll('=', ''),
      SecretKey(await part('content')),
      await part('nonce'),
    );
  }

  Map<String, String> get headers => <String, String>{
    'x-cliptown-owner': ownerId,
    'authorization': 'Bearer $secret',
  };

  /// Envelope: `0x01 | nonce(12) | ciphertext | tag(16)`, AES-256-GCM with
  /// the owner and clip id as associated data. The nonce is derived from the
  /// plaintext (HMAC), so the same clip encrypts to the same bytes: uploads
  /// are idempotent and a pulled clip never comes back as a new version.
  Future<Uint8List> seal(ClipItem clip) async {
    final plaintext = utf8.encode(jsonEncode(clip.toJson()));
    final nonce = hashing.Hmac(hashing.sha256, _nonceKey)
        .convert(<int>[...utf8.encode(clip.id), 0, ...plaintext])
        .bytes
        .sublist(0, 12);
    final box = await _aes.encrypt(
      plaintext,
      secretKey: _contentKey,
      nonce: nonce,
      aad: _aad(clip.id),
    );
    return Uint8List.fromList(<int>[
      1,
      ...nonce,
      ...box.cipherText,
      ...box.mac.bytes,
    ]);
  }

  /// Decrypts and validates an envelope for [clipId]. Throws on tampering.
  Future<ClipItem> open(String clipId, List<int> envelope) async {
    if (envelope.length < 1 + 12 + 16 || envelope.first != 1) {
      throw const FormatException('unknown envelope');
    }
    final nonce = envelope.sublist(1, 13);
    final cipherText = envelope.sublist(13, envelope.length - 16);
    final mac = Mac(envelope.sublist(envelope.length - 16));
    final plaintext = await _aes.decrypt(
      SecretBox(cipherText, nonce: nonce, mac: mac),
      secretKey: _contentKey,
      aad: _aad(clipId),
    );
    final clip = ClipItem.fromJson(
      jsonDecode(utf8.decode(plaintext)) as Map<String, Object?>,
    );
    if (clip.id != clipId) throw const FormatException('clip id mismatch');
    clip.validate();
    return clip;
  }

  List<int> _aad(String clipId) =>
      utf8.encode('cliptown-clip-v1|$ownerId|$clipId');
}

String sha256Hex(List<int> bytes) => hashing.sha256.convert(bytes).toString();
