import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:sodium_libs/sodium_libs.dart';
import '../../core/providers.dart';

//The private key is sometimes stored as a simple string in RAM and I can't do anything about it
//What i can do is make sure it exists for the shortest amount of time possible by removing all references to it and let the gc sweep it
//Also, storing it in state as SecureKey seems the most reasonable approach
//I can't read it from secure storage every time i need it becase it would mean
//having it stored as plain String in RAM every time i send a message
//I prefer one SecureKey ranther than 50 String keys in RAM
//If there is any safer way to do this, please let me know
class KeyState {
  final bool isLoading;
  final String? errorMessage;
  final bool isKeySetupComplete;
  final SecureKey? activeSecretKey;
  final String? publicKeyHex;
  final String? nickname;

  KeyState({
    this.isLoading = true,
    this.errorMessage,
    this.isKeySetupComplete = false,
    this.activeSecretKey,
    this.publicKeyHex,
    this.nickname,
  });
}

class KeyController extends Notifier<KeyState> {
  @override
  KeyState build() {
    _checkExistingKeys();

    ref.onDispose(() {
      state.activeSecretKey?.dispose();
    });

    return KeyState(isLoading: true);
  }

  Future<void> _checkExistingKeys() async {
    state = KeyState(isLoading: true);

    try {
      final storage = ref.read(secureStorageProvider);
      final lastActive = await storage.getLastActiveAccount();

      if (lastActive != null && lastActive.isNotEmpty) {
        await login(lastActive);
      } else {
        state = KeyState(isKeySetupComplete: false, isLoading: false);
      }
    } catch (e) {
      state = KeyState(
        isKeySetupComplete: false,
        isLoading: false,
        errorMessage: 'Failed to log in: $e',
      );
    }
  }

  Future<void> login(String publicKeyHex) async {
    // Switching accounts replaces the key in memory, so wipe the old one.
    state.activeSecretKey?.dispose();
    state = KeyState(isLoading: true);
    SecureKey? secureKey;

    try {
      final crypto = ref.read(cryptoServiceProvider);
      final storage = ref.read(secureStorageProvider);

      final privateKey = await storage.getPrivateKey(publicKeyHex);
      final nickname = await storage.getNickname(publicKeyHex);

      if (privateKey != null && privateKey.isNotEmpty) {
        secureKey = crypto.createSecureKeyFromHex(privateKey);
        await storage.setLastActiveAccount(publicKeyHex);

        state = KeyState(
          isKeySetupComplete: true,
          isLoading: false,
          activeSecretKey: secureKey,
          publicKeyHex: publicKeyHex,
          nickname: nickname,
        );
      } else {
        throw Exception("Private key not found for this account.");
      }
    } catch (e) {
      secureKey?.dispose();
      state = KeyState(
        isKeySetupComplete: false,
        isLoading: false,
        errorMessage: 'Login failed: $e',
      );
    }
  }

  Future<void> generateAndSaveKey() async {
    state.activeSecretKey?.dispose();
    state = KeyState(isLoading: true);
    KeyPair? keyPair;

    try {
      final crypto = ref.read(cryptoServiceProvider);
      final storage = ref.read(secureStorageProvider);

      keyPair = crypto.generateNewKeyPair();
      final pubKeyHex = crypto.hexEncode(keyPair.publicKey);

      String privKeyHex = '';
      keyPair.secretKey.runUnlockedSync((keyBytes) {
        privKeyHex = crypto.hexEncode(keyBytes);
      });

      final nickname = "User${pubKeyHex.substring(0, 5)}";
      await storage.saveKeyPair(publicKey: pubKeyHex, privateKey: privKeyHex);
      await storage.setLastActiveAccount(pubKeyHex);
      await storage.saveNickname(pubKeyHex, nickname);

      state = KeyState(
        isKeySetupComplete: true,
        isLoading: false,
        activeSecretKey: keyPair.secretKey,
        publicKeyHex: pubKeyHex,
        nickname: nickname,
      );
    } catch (e) {
      //if an error occurs between creating the key and storing in state
      keyPair?.secretKey.dispose();

      state = KeyState(
        errorMessage: 'Failed to generate key: $e',
        isLoading: false,
      );
    }
  }

  /// Restores an account from its X25519 secret key, in the same hex format
  /// [generateAndSaveKey] stores. The public key is derived from the secret
  /// key, so the imported identity matches the original one.
  Future<void> importAndSaveKey(String hexPrivateKey) async {
    state.activeSecretKey?.dispose();
    state = KeyState(isLoading: true);
    SecureKey? secretKey;

    try {
      final crypto = ref.read(cryptoServiceProvider);
      final storage = ref.read(secureStorageProvider);
      final normalizedHex = hexPrivateKey.trim().toLowerCase();

      secretKey = crypto.createSecureKeyFromHex(normalizedHex);
      final pubKeyHex = crypto.hexEncode(crypto.derivePublicKey(secretKey));
      final nickname = "User${pubKeyHex.substring(0, 5)}";

      await storage.saveKeyPair(
        publicKey: pubKeyHex,
        privateKey: normalizedHex,
      );
      await storage.setLastActiveAccount(pubKeyHex);
      await storage.saveNickname(pubKeyHex, nickname);

      state = KeyState(
        isKeySetupComplete: true,
        isLoading: false,
        activeSecretKey: secretKey,
        publicKeyHex: pubKeyHex,
        nickname: nickname,
      );
    } catch (e) {
      secretKey?.dispose();

      state = KeyState(errorMessage: 'Invalid private key.', isLoading: false);
    }
  }

  Future<void> updateNickname(String newNickname) async {
    final pubKey = state.publicKeyHex;
    if (pubKey == null) throw Exception('Public key is null.');

    try {
      await ref.read(secureStorageProvider).saveNickname(pubKey, newNickname);

      state = KeyState(
        isKeySetupComplete: state.isKeySetupComplete,
        isLoading: false,
        activeSecretKey: state.activeSecretKey,
        publicKeyHex: state.publicKeyHex,
        nickname: newNickname,
      );
    } catch (e) {
      debugPrint('Updating the nickname failed.');
    }
  }

  Future<void> logout() async {
    state.activeSecretKey?.dispose();
    await ref.read(secureStorageProvider).removeLastActiveAccount();
    state = KeyState(isLoading: false, isKeySetupComplete: false);
  }

  Future<void> deleteAccount(String publicKey) async {
    final isDeletingActiveAccount = state.publicKeyHex == publicKey;

    state = KeyState(
      isLoading: true,
      isKeySetupComplete: state.isKeySetupComplete,
      activeSecretKey: state.activeSecretKey,
      publicKeyHex: state.publicKeyHex,
      nickname: state.nickname,
    );

    try {
      await ref.read(secureStorageProvider).wipeAccountData(publicKey);

      if (isDeletingActiveAccount) {
        // Logging out first closes the account's database before its file
        // is deleted.
        state.activeSecretKey?.dispose();
        state = KeyState(isLoading: false, isKeySetupComplete: false);
      }

      final dbFolder = await getApplicationDocumentsDirectory();
      final dbPath = p.join(dbFolder.path, 'secure_chat_$publicKey.sqlite');
      for (final suffix in ['', '-journal', '-wal', '-shm']) {
        final file = File('$dbPath$suffix');
        if (await file.exists()) {
          await file.delete();
        }
      }

      if (!isDeletingActiveAccount) {
        state = KeyState(
          isKeySetupComplete: true,
          isLoading: false,
          activeSecretKey: state.activeSecretKey,
          publicKeyHex: state.publicKeyHex,
          nickname: state.nickname,
        );
      }
    } catch (e) {
      state = KeyState(
        errorMessage: 'Failed to delete account: $e',
        isLoading: false,
        isKeySetupComplete: state.isKeySetupComplete,
        activeSecretKey: state.activeSecretKey,
        publicKeyHex: state.publicKeyHex,
        nickname: state.nickname,
      );
    }
  }
}

final keyControllerProvider = NotifierProvider<KeyController, KeyState>(
  KeyController.new,
);
