import 'dart:async';
import 'dart:convert';

import 'package:chat/core/database/app_database.dart';
import 'package:chat/core/database/tables.dart';
import 'package:chat/features/profile/profile_picture_controller.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:uuid/uuid.dart';
import '../../core/providers.dart';
import '../key_management/key_controller.dart';

class ContactRequestController extends Notifier<Contact?> {
  @override
  Contact? build() => null;

  void showRequest(Contact contact) {
    state = contact;
  }

  /// Accepts [contact]'s request. The contact becomes active only after the
  /// acceptance has been handed to the relay, so both sides end up in the
  /// same state. Returns `false` if it couldn't be sent.
  Future<bool> accept(Contact contact) async {
    state = null;

    final contactsRepo = ref.read(contactsRepositoryProvider);
    final keyState = ref.read(keyControllerProvider);
    final secretKey = keyState.activeSecretKey;
    final cryptoService = ref.read(cryptoServiceProvider);
    final wsService = ref.read(webSocketServiceProvider);
    final storageService = ref.read(secureStorageProvider);

    if (contactsRepo == null || secretKey == null) return false;
    final myPubKey = await storageService.getLastActiveAccount();
    if (myPubKey == null) return false;

    final myNickname = keyState.nickname ?? 'User${myPubKey.substring(0, 5)}';

    try {
      final encryptedBlob = cryptoService.encryptMessage(
        plainText: jsonEncode({
          'type': 'contact_request_accepted',
          'nickname': myNickname,
        }),
        mySecretKey: secretKey,
        theirPublicKeyHex: contact.publicKey,
      );

      wsService.sendMessage(
        messageId: const Uuid().v4(),
        senderPubKey: myPubKey,
        recipientPubKey: contact.publicKey,
        encryptedBlob: encryptedBlob,
      );
    } catch (e) {
      debugPrint('Failed to send the contact acceptance: $e');
      return false;
    }

    await contactsRepo.updateContactStatus(contact.id, ContactStatus.active);

    unawaited(
      ref
          .read(profilePictureControllerProvider)
          .sendMyProfilePicTo(contact.publicKey),
    );
    return true;
  }

  Future<void> decline(Contact contact) async {
    final contactsRepo = ref.read(contactsRepositoryProvider);
    if (contactsRepo == null) return;
    await contactsRepo.deleteContact(contact.id);
    state = null;
  }

  Future<void> block(Contact contact) async {
    final contactsRepo = ref.read(contactsRepositoryProvider);
    if (contactsRepo == null) return;
    await contactsRepo.updateContactStatus(contact.id, ContactStatus.blocked);
    state = null;
  }
}

final contactRequestControllerProvider =
    NotifierProvider<ContactRequestController, Contact?>(
      ContactRequestController.new,
    );
