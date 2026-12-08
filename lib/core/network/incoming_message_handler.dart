import 'dart:async';
import 'dart:convert';

import 'package:chat/core/database/app_database.dart';
import 'package:chat/core/database/tables.dart';
import 'package:chat/core/providers.dart';
import 'package:chat/core/security/crypto_service.dart';
import 'package:chat/features/chat/chat_controller.dart';
import 'package:chat/features/contacts/contact_request_controller.dart';
import 'package:chat/features/groups/group_controller.dart';
import 'package:chat/features/groups/group_repository.dart';
import 'package:chat/features/key_management/key_controller.dart';
import 'package:chat/features/profile/profile_picture_controller.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

class IncomingMessageHandler {
  /// The longest alias a contact or group member may have.
  static const _maxAliasLength = 50;

  final Ref _ref;
  IncomingMessageHandler(this._ref);

  /// Applies a decrypted 1:1 payload from [senderPubKey]. [contact] is `null`
  /// for senders that aren't in the contact list; only contact and group
  /// join requests are accepted from them.
  Future<void> handle({
    required String messageId,
    required String senderPubKey,
    required Map<String, dynamic> data,
    required Contact? contact,
  }) async {
    final chatRepo = _ref.read(chatRepositoryProvider);
    final contactsRepo = _ref.read(contactsRepositoryProvider);
    if (chatRepo == null || contactsRepo == null) return;

    final isActive = contact?.status == ContactStatus.active;

    switch (data['type']) {
      case 'text':
        final content = data['content'];
        if (contact == null || !isActive || content is! String) return;
        await chatRepo.saveMessage(
          messageId: messageId,
          contactId: contact.id,
          content: content,
          isFromMe: false,
        );
      case 'contact_request':
        final requester = contact ?? await _addPendingContact(senderPubKey);
        if (requester == null) return;

        if (requester.status == ContactStatus.pendingIn &&
            requester.isQrInitiated) {
          return;
        }

        final isQrInitiated = data['qr_initiated'] == true;
        await contactsRepo.updateQrInitiated(requester.id, isQrInitiated);
        await _adoptNickname(requester, data['nickname']);

        if (isQrInitiated) {
          final updated = await contactsRepo.getContactByPublicKey(
            senderPubKey,
          );
          _ref
              .read(contactRequestControllerProvider.notifier)
              .showRequest(updated ?? requester);
        }
      case 'contact_request_accepted':
        // Only someone this user asked to connect with can accept; anyone
        // else could otherwise make themselves an active contact.
        if (contact == null || contact.status != ContactStatus.pendingOut) {
          return;
        }
        await contactsRepo.updateContactStatus(
          contact.id,
          ContactStatus.active,
        );
        await _adoptNickname(contact, data['nickname']);

        await _ref
            .read(chatControllerProvider(contact.id).notifier)
            .flushPendingMessages(contact);
        unawaited(
          _ref
              .read(profilePictureControllerProvider)
              .sendMyProfilePicTo(contact.publicKey),
        );
      case 'profile_sync':
        final requester = contact ?? await _addPendingContact(senderPubKey);
        if (requester == null) return;
        await _adoptNickname(requester, data['nickname']);
      case 'messages_read':
        final messageIds = data['message_ids'];
        if (contact == null || !isActive || messageIds is! List) return;
        await chatRepo.markOutgoingAsRead(
          contact.id,
          messageIds.whereType<String>().toList(),
          DateTime.now(),
        );
      case 'profile_pic_update':
        if (!isActive) return;
        final picBase64 = data['pic_base64'];
        final bytes = picBase64 is String ? base64Decode(picBase64) : null;
        if (bytes != null && bytes.length > maxProfilePictureBytes) return;
        await contactsRepo.updateContactProfilePicture(senderPubKey, bytes);
      case 'group_invite':
        await _acceptGroupInvite(senderPubKey, data, isActive);
      case 'group_join_request':
        await _handleJoinRequest(senderPubKey, data, contact);
      default:
        debugPrint('Ignored a message of unknown type.');
    }
  }

  /// Adds an unknown sender as an incoming contact request.
  Future<Contact?> _addPendingContact(String publicKey) async {
    final contactsRepo = _ref.read(contactsRepositoryProvider);
    final myPubKey = _ref.read(keyControllerProvider).publicKeyHex;
    if (contactsRepo == null || myPubKey == null) return null;

    final defaultSeconds = await _ref
        .read(secureStorageProvider)
        .getDefaultDisappearingSeconds(myPubKey);
    final shortKey =
        '${publicKey.substring(0, 4)}...${publicKey.substring(publicKey.length - 4)}';

    await contactsRepo.addContact(
      alias: 'Unknown ($shortKey)',
      publicKey: publicKey,
      disappearingAfterSeconds: defaultSeconds,
      status: ContactStatus.pendingIn,
    );
    return contactsRepo.getContactByPublicKey(publicKey);
  }

  /// Replaces [contact]'s alias with the [nickname] they chose, unless the
  /// user already named the contact themselves.
  Future<void> _adoptNickname(Contact contact, Object? nickname) async {
    final alias = _toAlias(nickname);
    if (alias == null) return;

    final hasPlaceholderAlias =
        contact.alias.startsWith('Unknown (') ||
        (contact.alias.length == 8 &&
            contact.publicKey.startsWith(contact.alias));
    if (!hasPlaceholderAlias) return;

    await _ref.read(contactsRepositoryProvider)?.updateAlias(contact.id, alias);
  }

  /// Returns [value] trimmed and cut to the alias length limit, or `null` if
  /// it isn't a non-empty string.
  String? _toAlias(Object? value) {
    if (value is! String) return null;
    final trimmed = value.trim();
    if (trimmed.isEmpty) return null;
    return trimmed.length > _maxAliasLength
        ? trimmed.substring(0, _maxAliasLength)
        : trimmed;
  }

  /// Joins the group described by an invite, if it comes from the group's
  /// admin and the admin is an active contact or the recipient of a QR join
  /// request this account sent.
  Future<void> _acceptGroupInvite(
    String senderPubKey,
    Map<String, dynamic> data,
    bool isFromActiveContact,
  ) async {
    final groupId = data['group_id'];
    final rawMembers = data['members'];
    if (groupId is! String ||
        rawMembers is! List ||
        data['admin_pub_key'] != senderPubKey) {
      return;
    }

    final myPubKey = _ref.read(keyControllerProvider).publicKeyHex;
    final groupRepo = _ref.read(groupRepositoryProvider);
    if (myPubKey == null || groupRepo == null) return;

    final storage = _ref.read(secureStorageProvider);
    final pendingJoins = await storage.getPendingGroupJoins(myPubKey);
    final isExpected = pendingJoins[groupId] == senderPubKey;
    if (!isFromActiveContact && !isExpected) return;

    if (await groupRepo.getGroupById(groupId) != null) return;

    final members = <({String publicKey, String alias})>[];
    for (final member in rawMembers) {
      if (member case {
        'pub_key': final String publicKey,
        'alias': final String alias,
      } when CryptoService.isPublicKeyHex(publicKey)) {
        members.add((
          publicKey: publicKey,
          alias: _toAlias(alias) ?? publicKey.substring(0, 8),
        ));
      }
    }
    if (!members.any((member) => member.publicKey == senderPubKey)) return;

    final groupName = data['group_name'];
    await groupRepo.createGroup(
      groupId: groupId,
      name: groupName is String ? groupName : null,
    );
    for (final member in members) {
      await groupRepo.addMember(
        groupId: groupId,
        publicKey: member.publicKey,
        alias: member.alias,
        isAdmin: member.publicKey == senderPubKey,
      );
    }

    if (isExpected) {
      await storage.removePendingGroupJoin(myPubKey, groupId);
    }
  }

  /// Adds the sender of a QR join request to a group this account
  /// administers, if the request carries the group's current invite token.
  Future<void> _handleJoinRequest(
    String senderPubKey,
    Map<String, dynamic> data,
    Contact? contact,
  ) async {
    final groupId = data['group_id'];
    final token = data['token'];
    if (groupId is! String || token is! String) return;

    final groupRepo = _ref.read(groupRepositoryProvider);
    if (groupRepo == null) return;

    final group = await groupRepo.getGroupById(groupId);
    final inviteToken = group?.inviteToken;
    if (group == null || inviteToken == null || inviteToken != token) return;

    final myPubKey = _ref.read(keyControllerProvider).publicKeyHex;
    final members = await groupRepo.getMembersForGroup(groupId);
    final amAdmin = members.any(
      (member) => member.publicKey == myPubKey && member.isAdmin,
    );
    if (!amAdmin) return;
    if (members.any((member) => member.publicKey == senderPubKey)) return;

    final alias =
        _toAlias(data['nickname']) ??
        contact?.alias ??
        'Unknown (${senderPubKey.substring(0, 4)}...)';

    await groupRepo.addMember(
      groupId: groupId,
      publicKey: senderPubKey,
      alias: alias,
      isAdmin: false,
    );

    final allMembers = await groupRepo.getMembersForGroup(groupId);
    final groupController = _ref.read(
      groupChatControllerProvider(groupId).notifier,
    );

    await groupController.sendGroupInvite(
      recipientPubKey: senderPubKey,
      groupName: group.name,
      members: allMembers,
    );

    await groupController.sendGroupUpdate({
      'update_type': 'member_added',
      'pub_key': senderPubKey,
      'alias': alias,
    });
  }
}

final incomingMessageHandlerProvider = Provider<IncomingMessageHandler>((ref) {
  return IncomingMessageHandler(ref);
});
