import 'dart:convert';

import 'package:sodium_libs/sodium_libs_sumo.dart';
import 'package:flutter/foundation.dart';

class CryptoService {
  /// The domain-separation label of the relay login proof. It must match the
  /// relay's `authContext`.
  static const _authContext = 'cipher-auth-v1';

  /// Matches a lowercase hex-encoded 32-byte key.
  static final _publicKeyPattern = RegExp(r'^[0-9a-f]{64}$');

  /// Whether [value] is a lowercase hex-encoded 32-byte public key.
  static bool isPublicKeyHex(String value) => _publicKeyPattern.hasMatch(value);

  late SodiumSumo _sodium;

  Future<void> init() async {
    _sodium = await SodiumSumoInit.init();
  }

  KeyPair generateNewKeyPair() {
    return _sodium.crypto.box.keyPair();
  }

  //Should only be called ONCE (on user login).
  SecureKey createSecureKeyFromHex(String hexPrivateKey) {
    Uint8List? secretKeyBytes;
    try {
      secretKeyBytes = _hexDecode(hexPrivateKey);
      return SecureKey.fromList(_sodium, secretKeyBytes);
    } finally {
      secretKeyBytes?.fillRange(0, secretKeyBytes.length, 0);
    }
  }

  /// Returns the X25519 public key that belongs to [secretKey].
  Uint8List derivePublicKey(SecureKey secretKey) =>
      _sodium.crypto.scalarmult.base(n: secretKey);

  Uint8List _hexDecode(String hexStr) {
    hexStr = hexStr.replaceAll(' ', '').toLowerCase();
    final result = Uint8List(hexStr.length ~/ 2);
    for (int i = 0; i < hexStr.length; i += 2) {
      final hexPart = hexStr.substring(i, i + 2);
      result[i ~/ 2] = int.parse(hexPart, radix: 16);
    }
    return result;
  }

  String hexEncode(Uint8List bytes) {
    return bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join('');
  }

  String encryptMessage({
    required String plainText,
    required SecureKey mySecretKey,
    required String theirPublicKeyHex,
  }) {
    Uint8List? messageBytes;

    try {
      final theirPublicKey = _hexDecode(theirPublicKeyHex);

      messageBytes = Uint8List.fromList(utf8.encode(plainText));

      final nonce = _sodium.randombytes.buf(_sodium.crypto.box.nonceBytes);

      final cipherText = _sodium.crypto.box.easy(
        message: messageBytes,
        nonce: nonce,
        publicKey: theirPublicKey,
        secretKey: mySecretKey,
      );

      final encryptedBlob = Uint8List.fromList([...nonce, ...cipherText]);

      return base64Encode(encryptedBlob);
    } finally {
      messageBytes?.fillRange(0, messageBytes.length, 0);
    }
  }

  /// Returns the proof that answers the relay's login [challenge].
  ///
  /// Both sides derive crypto_kx session keys for the relay's ephemeral key
  /// and this account's key, and the proof is a keyed BLAKE2b MAC of the
  /// challenge. Nothing the relay sends is ever decrypted, so the handshake
  /// can't be abused to recover message plaintext.
  Uint8List computeAuthProof({
    required Uint8List serverEphemeralPublicKey,
    required Uint8List challenge,
    required String myPublicKeyHex,
    required SecureKey mySecretKey,
  }) {
    final sessionKeys = _sodium.crypto.kx.clientSessionKeys(
      clientPublicKey: _hexDecode(myPublicKeyHex),
      clientSecretKey: mySecretKey,
      serverPublicKey: serverEphemeralPublicKey,
    );
    try {
      return _sodium.crypto.genericHash(
        message: Uint8List.fromList([
          ...utf8.encode(_authContext),
          ...challenge,
        ]),
        outLen: 32,
        key: sessionKeys.tx,
      );
    } finally {
      sessionKeys.dispose();
    }
  }

  String decryptMessage({
    required String encryptedBase64,
    required SecureKey mySecretKey,
    required String theirPublicKeyHex,
  }) {
    Uint8List? decryptedBytes;

    try {
      final blob = base64Decode(encryptedBase64);
      final theirPublicKey = _hexDecode(theirPublicKeyHex);
      final nonceBytes = _sodium.crypto.box.nonceBytes;

      if (blob.length < nonceBytes) {
        throw Exception(
          'Encrypted payload is too short to contain a valid nonce.',
        );
      }

      final nonce = blob.sublist(0, nonceBytes);
      final cipherText = blob.sublist(nonceBytes);

      decryptedBytes = _sodium.crypto.box.openEasy(
        cipherText: cipherText,
        nonce: nonce,
        publicKey: theirPublicKey,
        secretKey: mySecretKey,
      );

      return utf8.decode(decryptedBytes);
    } catch (e) {
      throw Exception(
        'Decryption failed. The message may have been tampered with or keys do not match. Error: $e',
      );
    } finally {
      decryptedBytes?.fillRange(0, decryptedBytes.length, 0);
    }
  }
}
