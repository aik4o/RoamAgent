import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as std_crypto;
import 'package:cryptography/cryptography.dart';

/// AgentBridge E2EE v2 cryptographic primitives:
/// - RFC 8439 ChaCha20-Poly1305 AEAD with explicit AAD context binding
/// - RFC 5869 HKDF-SHA256 key derivation
/// - RFC 7748 X25519 ephemeral Diffie-Hellman for bilateral Perfect Forward Secrecy (PFS)
class E2eeV2 {
  static final Chacha20 _aead = Chacha20.poly1305Aead();
  static final Hkdf _hkdf = Hkdf(hmac: Hmac.sha256(), outputLength: 32);
  static final X25519 _x25519 = X25519();
  static final Random _rng = Random.secure();

  static String randomNonceHex([int byteLen = 12]) {
    final buf = StringBuffer();
    for (var i = 0; i < byteLen; i++) {
      buf.write(_rng.nextInt(256).toRadixString(16).padLeft(2, '0'));
    }
    return buf.toString();
  }

  static Uint8List randomBytes(int len) =>
      Uint8List.fromList(List<int>.generate(len, (_) => _rng.nextInt(256)));

  static Uint8List sha256Bytes(List<int> data) =>
      Uint8List.fromList(std_crypto.sha256.convert(data).bytes);

  static String sha256Hex(String input) =>
      std_crypto.sha256.convert(utf8.encode(input)).toString();

  static String hmacSha256Hex(List<int> key, String msg) =>
      std_crypto.Hmac(std_crypto.sha256, key).convert(utf8.encode(msg)).toString();

  static bool ctEqAscii(String a, String b) {
    if (a.length != b.length) return false;
    var diff = 0;
    for (var i = 0; i < a.length; i++) {
      diff |= a.codeUnitAt(i) ^ b.codeUnitAt(i);
    }
    return diff == 0;
  }

  static Future<Uint8List> hkdfSha256(
    List<int> ikm, {
    List<int> salt = const <int>[],
    required List<int> info,
  }) async {
    final key = await _hkdf.deriveKey(
      secretKey: SecretKey(ikm),
      nonce: salt,
      info: info,
    );
    return Uint8List.fromList(await key.extractBytes());
  }

  static String deriveDeviceKeyId(String tokenHash) =>
      sha256Hex('ab-did-v1:$tokenHash').substring(0, 16);

  static Uint8List deriveDeviceMasterKey(String tokenHash, String relaySecret) =>
      sha256Bytes(utf8.encode('ab-e2ee-v2:$tokenHash:$relaySecret'));

  static Future<(Uint8List, Uint8List)> derivePairKeys(String pairToken) async {
    final ikm = sha256Bytes(utf8.encode('ab-pair-v2:$pairToken'));
    final kReq = await hkdfSha256(ikm, info: utf8.encode('ab2:pair:req'));
    final kResp = await hkdfSha256(ikm, info: utf8.encode('ab2:pair:resp'));
    return (kReq, kResp);
  }

  static Future<Uint8List> deriveRpcReqKey(Uint8List master) =>
      hkdfSha256(master, info: utf8.encode('ab2:rpc:req'));

  static Future<Uint8List> deriveRpcRespKey(
    Uint8List dhShared,
    Uint8List master,
    String reqNonce,
  ) async {
    final ikm = Uint8List(64)
      ..setRange(0, 32, dhShared)
      ..setRange(32, 64, master);
    return hkdfSha256(
      ikm,
      salt: utf8.encode(reqNonce),
      info: utf8.encode('ab2:rpc:resp'),
    );
  }

  static Future<Uint8List> deriveWsAuthKey(Uint8List master) =>
      hkdfSha256(master, info: utf8.encode('ab2:ws:auth'));

  static Future<(Uint8List, Uint8List)> deriveWsSessionKeys(
    Uint8List dhShared,
    Uint8List master,
    String kid,
    int ts,
    String nonce,
  ) async {
    final ikm = Uint8List(64)
      ..setRange(0, 32, dhShared)
      ..setRange(32, 64, master);
    final salt = utf8.encode('ab2-ws:$kid:$ts:$nonce');
    final kC2s = await hkdfSha256(ikm, salt: salt, info: utf8.encode('ab2:ws:c2s'));
    final kS2c = await hkdfSha256(ikm, salt: salt, info: utf8.encode('ab2:ws:s2c'));
    return (kC2s, kS2c);
  }

  static String deriveRelayTopic(String relaySecret) {
    final hex = sha256Hex('ab-topic-v1:$relaySecret');
    return 'ab-${hex.substring(0, 24)}';
  }

  static Future<Uint8List> deriveRelayKey(String relaySecret) =>
      hkdfSha256(utf8.encode(relaySecret), info: utf8.encode('ab2:relay:v2'));

  static Future<SimpleKeyPair> generateEphemeralX25519({List<int>? seed32}) async {
    if (seed32 != null) {
      return await _x25519.newKeyPairFromSeed(seed32);
    }
    return await _x25519.newKeyPair();
  }

  static Future<String> extractPublicKeyB64(SimpleKeyPair kp) async {
    final pub = await kp.extractPublicKey();
    return base64Url.encode(pub.bytes).replaceAll('=', '');
  }

  static Future<Uint8List?> computeX25519Shared(
    SimpleKeyPair myKeyPair,
    String remotePubB64,
  ) async {
    try {
      final remoteBytes = base64Url.decode(base64Url.normalize(remotePubB64.trim()));
      if (remoteBytes.length != 32) return null;
      final secret = await _x25519.sharedSecretKey(
        keyPair: myKeyPair,
        remotePublicKey: SimplePublicKey(remoteBytes, type: KeyPairType.x25519),
      );
      final bytes = Uint8List.fromList(await secret.extractBytes());
      if (bytes.every((b) => b == 0)) return null;
      return bytes;
    } catch (_) {
      return null;
    }
  }

  static Future<String> aeadSeal(
    Uint8List key,
    List<int> aad,
    List<int> plaintext, {
    Uint8List? fixedNonce,
  }) async {
    final nonce = fixedNonce ?? randomBytes(12);
    final box = await _aead.encrypt(
      plaintext,
      secretKey: SecretKey(key),
      nonce: nonce,
      aad: aad,
    );
    final wire = Uint8List(12 + box.cipherText.length + box.mac.bytes.length)
      ..setRange(0, 12, nonce)
      ..setRange(12, 12 + box.cipherText.length, box.cipherText)
      ..setRange(12 + box.cipherText.length, 12 + box.cipherText.length + box.mac.bytes.length, box.mac.bytes);
    return 'ab2.${base64Url.encode(wire).replaceAll('=', '')}';
  }

  static Future<Uint8List?> aeadOpen(
    Uint8List key,
    List<int> aad,
    String encoded,
  ) async {
    final trimmed = encoded.trim();
    if (!trimmed.startsWith('ab2.')) return null;
    try {
      final wire = base64Url.decode(base64Url.normalize(trimmed.substring(4)));
      if (wire.length < 12 + 16) return null;
      final nonce = wire.sublist(0, 12);
      final ct = wire.sublist(12, wire.length - 16);
      final tag = wire.sublist(wire.length - 16);
      final plain = await _aead.decrypt(
        SecretBox(ct, nonce: nonce, mac: Mac(tag)),
        secretKey: SecretKey(key),
        aad: aad,
      );
      return Uint8List.fromList(plain);
    } catch (_) {
      return null;
    }
  }

  static String signWsAuthV2(
    Uint8List wsAuthKey,
    String kid,
    int ts,
    String nonce,
    String clientEpk,
  ) =>
      hmacSha256Hex(wsAuthKey, 'ws-auth-v2:$kid:$ts:$nonce:$clientEpk');

  static bool verifyWsServerHsV2(
    Uint8List wsAuthKey,
    String kid,
    int ts,
    String nonce,
    String clientEpk,
    String serverEpk,
    String sigHex,
  ) {
    final expected =
        hmacSha256Hex(wsAuthKey, 'ws-hs-v2:$kid:$ts:$nonce:$clientEpk:$serverEpk');
    return ctEqAscii(expected, sigHex.trim().toLowerCase());
  }

  static Future<String> sealWsFrame(
    Uint8List key,
    String direction,
    String kid,
    int seq,
    List<int> plaintext,
  ) async {
    final aad = utf8.encode('ab2:ws:$direction:$kid:$seq');
    final sealed = await aeadSeal(key, aad, plaintext);
    final b64 = sealed.substring(4);
    return 'ab2.$seq.$b64';
  }

  static Future<(int, Uint8List)?> openWsFrame(
    Uint8List key,
    String direction,
    String kid,
    int lastSeq,
    String raw,
  ) async {
    final trimmed = raw.trim();
    if (!trimmed.startsWith('ab2.')) return null;
    final rest = trimmed.substring(4);
    final dot = rest.indexOf('.');
    if (dot <= 0) return null;
    final seq = int.tryParse(rest.substring(0, dot));
    if (seq == null || seq <= lastSeq) return null;
    final b64 = rest.substring(dot + 1);
    final aad = utf8.encode('ab2:ws:$direction:$kid:$seq');
    final plain = await aeadOpen(key, aad, 'ab2.$b64');
    if (plain == null) return null;
    return (seq, plain);
  }
}

/// Per-connection WebSocket E2EE v2 state machine with bilateral X25519 PFS,
/// directional keys (`kC2s` / `kS2c`), strict monotonic anti-replay, and zero plaintext fallback.
class E2eeWsClientState {
  final String kid;
  final int ts;
  final String nonce;
  final String clientEpk;
  final Uint8List masterKey;
  final Uint8List wsAuthKey;
  SimpleKeyPair? _clientKeyPair;

  Uint8List? _kC2s;
  Uint8List? _kS2c;
  int _c2sSeq = 0;
  int _lastS2cSeq = 0;
  bool _ready = false;

  bool get isReady => _ready;

  E2eeWsClientState({
    required this.kid,
    required this.ts,
    required this.nonce,
    required this.clientEpk,
    required this.masterKey,
    required this.wsAuthKey,
    required SimpleKeyPair clientKeyPair,
  }) : _clientKeyPair = clientKeyPair;

  Future<bool> completeServerHandshake(String rawFrame) async {
    if (_ready || _clientKeyPair == null) return false;
    try {
      final map = jsonDecode(rawFrame);
      if (map is! Map<String, dynamic> || map['ab2_hs'] != 1) return false;
      final spk = map['spk']?.toString() ?? '';
      final sig = map['sig']?.toString() ?? '';
      if (spk.isEmpty || sig.isEmpty) return false;
      if (!E2eeV2.verifyWsServerHsV2(wsAuthKey, kid, ts, nonce, clientEpk, spk, sig)) {
        return false;
      }
      final dh = await E2eeV2.computeX25519Shared(_clientKeyPair!, spk);
      if (dh == null) return false;
      final (c2s, s2c) = await E2eeV2.deriveWsSessionKeys(dh, masterKey, kid, ts, nonce);
      _kC2s = c2s;
      _kS2c = s2c;
      _clientKeyPair = null; // Wipe ephemeral private key after DH completes
      _ready = true;
      return true;
    } catch (_) {
      return false;
    }
  }

  Future<String?> sealOutgoing(String plainJson) async {
    final key = _kC2s;
    if (!_ready || key == null) return null;
    _c2sSeq += 1;
    return E2eeV2.sealWsFrame(key, 'c2s', kid, _c2sSeq, utf8.encode(plainJson));
  }

  /// Strictly decrypts incoming `ab2.<seq>.<ct>` frames. NEVER accepts plaintext!
  Future<String?> openIncoming(String rawFrame) async {
    final key = _kS2c;
    if (!_ready || key == null) return null;
    final opened = await E2eeV2.openWsFrame(key, 's2c', kid, _lastS2cSeq, rawFrame);
    if (opened == null) return null;
    _lastS2cSeq = opened.$1;
    return utf8.decode(opened.$2);
  }
}
