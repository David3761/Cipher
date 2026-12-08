import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:uuid/uuid.dart';

import 'package:chat/core/database/app_database.dart';
import 'package:chat/core/database/tables.dart';
import 'package:chat/core/network/incoming_message_handler.dart';
import 'package:chat/core/security/crypto_service.dart';
import 'package:chat/features/groups/group_repository.dart';
import 'package:chat/features/profile/profile_picture_controller.dart';
import 'package:chat/features/tor/tor_service.dart';
import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../features/key_management/key_controller.dart';
import '../providers.dart';

enum ConnectionState {
  disconnected,
  connecting,
  connected,
  error,

  /// Tor is enabled for the account but not ready, so the app stays offline
  /// instead of connecting directly.
  waitingForTor,
}

class ConnectionController extends Notifier<ConnectionState> {
  /// The longest wait between reconnection attempts.
  static const _maxReconnectDelay = Duration(seconds: 60);

  /// The group updates only a group admin may send.
  static const _adminOnlyUpdates = {
    'rename',
    'member_added',
    'member_removed',
    'profile_pic',
  };

  StreamSubscription<Map<String, dynamic>>? _messageSubscription;
  StreamSubscription<List<ConnectivityResult>>? _connectivitySubscription;
  Future<void> _processingChain = Future.value();

  /// The queue of connection attempts, which run one at a time.
  Future<void> _connectionChain = Future.value();

  /// Identifies the current build, so work started for a previous account
  /// can tell it is stale.
  var _generation = 0;

  /// The pending reconnection attempt, if any.
  Timer? _reconnectTimer;

  /// The number of consecutive failed connection attempts.
  var _failedAttempts = 0;

  /// The random source for reconnection jitter.
  final _random = Random();

  @override
  ConnectionState build() {
    final wsService = ref.read(webSocketServiceProvider);
    final generation = ++_generation;
    _failedAttempts = 0;

    ref.onDispose(() {
      _reconnectTimer?.cancel();
      _messageSubscription?.cancel();
      _connectivitySubscription?.cancel();
      wsService.disconnect();
    });

    final activeKey = ref.watch(
      keyControllerProvider.select((state) => state.publicKeyHex),
    );

    if (activeKey != null) {
      Future.microtask(() {
        _setupConnectivityListener(activeKey, generation);
        _enqueueConnect(activeKey, generation);
      });
      return ConnectionState.connecting;
    } else {
      Future.microtask(() {
        _messageSubscription?.cancel();
        _connectivitySubscription?.cancel();
        _disconnect();
      });
      return ConnectionState.disconnected;
    }
  }

  Future<void> _waitForRepository() async {
    const maxWait = Duration(seconds: 5);
    const interval = Duration(milliseconds: 100);
    final deadline = DateTime.now().add(maxWait);

    while (DateTime.now().isBefore(deadline)) {
      final repo = ref.read(contactsRepositoryProvider);
      if (repo != null) return;
      await Future.delayed(interval);
    }
  }

  void _setupConnectivityListener(String pubKey, int generation) {
    _connectivitySubscription?.cancel();

    _connectivitySubscription = Connectivity().onConnectivityChanged.listen((
      results,
    ) {
      final hasConnection = results.any((r) => r != ConnectivityResult.none);

      if (hasConnection && !ref.read(webSocketServiceProvider).isConnected) {
        _failedAttempts = 0;
        _enqueueConnect(pubKey, generation);
      } else if (!hasConnection) {
        state = ConnectionState.disconnected;
      }
    });
  }

  /// Queues a connection attempt behind any attempt already running, so two
  /// attempts never share the socket.
  void _enqueueConnect(String pubKey, int generation) {
    _connectionChain = _connectionChain
        .then((_) => _connect(pubKey, generation))
        .catchError((Object e) => debugPrint('Connection attempt failed: $e'));
  }

  Future<void> _connect(String pubKey, int generation) async {
    final wsService = ref.read(webSocketServiceProvider);
    if (generation != _generation || wsService.isConnected) return;

    _reconnectTimer?.cancel();
    state = ConnectionState.connecting;

    await _waitForRepository();
    if (generation != _generation) return;

    final torEnabled =
        torAvailable &&
        await ref.read(secureStorageProvider).getTorEnabled(pubKey);
    final torNotifier = ref.read(torProvider.notifier);
    int? torPort;
    if (torEnabled) {
      await torNotifier.ensureStarted();
      final port = torNotifier.port;
      if (!torNotifier.isReady || port <= 0) {
        if (generation == _generation) {
          state = ConnectionState.waitingForTor;
          _scheduleReconnect(pubKey, generation);
        }
        return;
      }
      torPort = port;
    } else {
      await torNotifier.stop();
    }
    if (generation != _generation) return;

    final cryptoService = ref.read(cryptoServiceProvider);
    try {
      await wsService.connect(
        pubKey,
        torProxyPort: torPort,
        solveChallenge: (ephemeralPublicKey, challenge) {
          final secretKey = ref.read(keyControllerProvider).activeSecretKey;
          if (secretKey == null) {
            throw StateError('Private key not loaded in memory.');
          }
          return cryptoService.computeAuthProof(
            serverEphemeralPublicKey: ephemeralPublicKey,
            challenge: challenge,
            myPublicKeyHex: pubKey,
            mySecretKey: secretKey,
          );
        },
      );
    } catch (e) {
      if (generation == _generation) {
        state = ConnectionState.error;
        _scheduleReconnect(pubKey, generation);
      }
      return;
    }

    if (generation != _generation) {
      wsService.disconnect();
      return;
    }

    _failedAttempts = 0;
    state = ConnectionState.connected;
    _setupMessageListener(pubKey, generation);
    ref.read(chatRepositoryProvider)?.dropExpiredPendingMessages();
  }

  /// Retries after an exponentially growing, jittered delay capped at
  /// [_maxReconnectDelay], so an outage doesn't hammer the relay's per-IP
  /// rate limit.
  void _scheduleReconnect(String pubKey, int generation) {
    _reconnectTimer?.cancel();
    final exponent = min(_failedAttempts, 5);
    _failedAttempts++;
    final backoff = Duration(seconds: 3 * (1 << exponent));
    final delay = backoff > _maxReconnectDelay ? _maxReconnectDelay : backoff;
    final jitter = Duration(milliseconds: _random.nextInt(1000));
    _reconnectTimer = Timer(
      delay + jitter,
      () => _enqueueConnect(pubKey, generation),
    );
  }

  void _disconnect() {
    final currentKey = ref.read(keyControllerProvider).publicKeyHex;
    final wsService = ref.read(webSocketServiceProvider);

    if (currentKey != null) {
      wsService.disconnectGracefully(currentKey);
    } else {
      wsService.disconnect();
    }

    state = ConnectionState.disconnected;
  }

  void _setupMessageListener(String pubKey, int generation) {
    final wsService = ref.read(webSocketServiceProvider);

    _messageSubscription?.cancel();

    _messageSubscription = wsService.incomingMessages?.listen(
      (payload) {
        if (payload['type'] != 'message') return;
        _processingChain = _processingChain
            .then((_) => _processIncoming(payload))
            .catchError((Object e) {
              debugPrint('Message processing error: $e');
            });
      },
      onError: (Object e) {
        debugPrint('WebSocket stream error: $e');
        if (generation == _generation) state = ConnectionState.error;
      },
      onDone: () {
        if (generation != _generation) return;
        state = ConnectionState.disconnected;
        _scheduleReconnect(pubKey, generation);
      },
    );
  }

  /// Processes one relayed frame and, if it came from the offline queue,
  /// tells the relay it can delete its copy.
  Future<void> _processIncoming(Map<String, dynamic> payload) async {
    final groupId = payload['group_id'];
    try {
      if (groupId is String && groupId.isNotEmpty) {
        await _processIncomingGroupMessage(payload, groupId);
      } else {
        await _processIncomingMessage(payload);
      }
    } finally {
      final messageId = payload['message_id'];
      if (payload['queued'] == true && messageId is String) {
        ref.read(webSocketServiceProvider).acknowledgeQueued(messageId);
      }
    }
  }

  Future<void> _processIncomingMessage(Map<String, dynamic> payload) async {
    final senderPubKey = payload['sender_pub_key'];
    final encryptedBlob = payload['encrypted_blob'];
    final messageId = payload['message_id'];
    if (senderPubKey is! String ||
        encryptedBlob is! String ||
        messageId is! String) {
      return;
    }

    final keyState = ref.read(keyControllerProvider);
    final secretKey = keyState.activeSecretKey;
    if (secretKey == null || senderPubKey == keyState.publicKeyHex) return;

    try {
      final contactsRepo = ref.read(contactsRepositoryProvider);
      if (contactsRepo == null) return;

      final contact = await contactsRepo.getContactByPublicKey(senderPubKey);
      if (contact?.status == ContactStatus.blocked) return;

      // Decrypt before anything is stored: a frame that doesn't open with
      // the claimed sender's key never creates a contact or a message.
      final plaintext = ref
          .read(cryptoServiceProvider)
          .decryptMessage(
            encryptedBase64: encryptedBlob,
            mySecretKey: secretKey,
            theirPublicKeyHex: senderPubKey,
          );

      Object? decoded;
      try {
        decoded = jsonDecode(plaintext);
      } on FormatException {
        decoded = null;
      }

      if (decoded is! Map<String, dynamic>) {
        if (contact != null && contact.status == ContactStatus.active) {
          await ref
              .read(chatRepositoryProvider)
              ?.saveMessage(
                messageId: messageId,
                contactId: contact.id,
                content: plaintext,
                isFromMe: false,
              );
        }
        return;
      }

      await ref
          .read(incomingMessageHandlerProvider)
          .handle(
            messageId: messageId,
            senderPubKey: senderPubKey,
            data: decoded,
            contact: contact,
          );
    } catch (e) {
      debugPrint('Dropped an incoming message that could not be processed: $e');
    }
  }

  Future<void> _processIncomingGroupMessage(
    Map<String, dynamic> payload,
    String groupId,
  ) async {
    final senderPubKey = payload['sender_pub_key'];
    final encryptedBlob = payload['encrypted_blob'];
    final messageId = payload['message_id'];
    if (senderPubKey is! String ||
        encryptedBlob is! String ||
        messageId is! String) {
      return;
    }

    final keyState = ref.read(keyControllerProvider);
    final secretKey = keyState.activeSecretKey;
    if (secretKey == null || senderPubKey == keyState.publicKeyHex) return;

    try {
      final groupRepo = ref.read(groupRepositoryProvider);
      if (groupRepo == null) return;
      if (await groupRepo.getGroupById(groupId) == null) return;

      final sender = await groupRepo.getMember(groupId, senderPubKey);
      if (sender == null) return;

      final plaintext = ref
          .read(cryptoServiceProvider)
          .decryptMessage(
            encryptedBase64: encryptedBlob,
            mySecretKey: secretKey,
            theirPublicKeyHex: senderPubKey,
          );
      final data = jsonDecode(plaintext);
      if (data is! Map<String, dynamic>) return;

      // The relay-visible group ID isn't authenticated; the one inside the
      // ciphertext is. A mismatch means the frame was moved between groups.
      if (data['group_id'] != groupId) return;

      switch (data['type']) {
        case 'group_text':
          final content = data['content'];
          if (content is! String) return;
          final senderContact = await ref
              .read(contactsRepositoryProvider)
              ?.getContactByPublicKey(senderPubKey);
          if (senderContact?.status == ContactStatus.blocked) return;
          await groupRepo.saveGroupMessage(
            messageId: messageId,
            groupId: groupId,
            senderPubKey: senderPubKey,
            content: content,
            isFromMe: false,
          );
        case 'group_update':
          await _applyGroupUpdate(
            groupRepo,
            groupId,
            sender,
            data,
            keyState.publicKeyHex,
          );
      }
    } catch (e) {
      debugPrint('Failed to process incoming group message: $e');
    }
  }

  /// Applies a group change from [sender]. Membership and naming changes
  /// are accepted only from an admin, and a member can only announce their
  /// own departure.
  Future<void> _applyGroupUpdate(
    GroupRepository groupRepo,
    String groupId,
    GroupMember sender,
    Map<String, dynamic> data,
    String? myPubKey,
  ) async {
    final updateType = data['update_type'];
    if (_adminOnlyUpdates.contains(updateType) && !sender.isAdmin) return;

    switch (updateType) {
      case 'rename':
        final name = data['name'];
        await groupRepo.updateGroupName(groupId, name is String ? name : null);
      case 'member_added':
        final addedKey = data['pub_key'];
        final addedAlias = data['alias'];
        if (addedKey is! String ||
            !CryptoService.isPublicKeyHex(addedKey) ||
            addedAlias is! String) {
          return;
        }
        await groupRepo.addMember(
          groupId: groupId,
          publicKey: addedKey,
          alias: addedAlias,
          isAdmin: false,
        );
        await _saveSystemMessage(
          groupRepo,
          groupId,
          '$addedAlias was added to the group',
        );
      case 'member_removed':
        final removedKey = data['pub_key'];
        if (removedKey is! String) return;
        final removed = await groupRepo.getMember(groupId, removedKey);
        if (removed == null) return;
        await groupRepo.removeMember(groupId, removedKey);
        await _saveSystemMessage(
          groupRepo,
          groupId,
          removedKey == myPubKey
              ? 'You were removed from this group'
              : '${removed.alias} was removed from the group',
        );
      case 'member_left':
        if (data['pub_key'] != sender.publicKey) return;
        await groupRepo.removeMember(groupId, sender.publicKey);
        await _saveSystemMessage(
          groupRepo,
          groupId,
          '${sender.alias} has left',
        );
      case 'read_receipt':
        final lastReadMessageId = data['last_read_message_id'];
        if (lastReadMessageId is! String) return;
        await groupRepo.upsertReadReceipt(
          groupId: groupId,
          memberPubKey: sender.publicKey,
          lastReadMessageId: lastReadMessageId,
        );
      case 'profile_pic':
        final picBase64 = data['pic_base64'];
        final bytes = picBase64 is String ? base64Decode(picBase64) : null;
        if (bytes != null && bytes.length > maxProfilePictureBytes) return;
        await groupRepo.updateGroupProfilePicture(groupId, bytes);
    }
  }

  /// Saves a locally generated notice, such as a membership change, in the
  /// group's history.
  Future<void> _saveSystemMessage(
    GroupRepository groupRepo,
    String groupId,
    String content,
  ) {
    return groupRepo.saveGroupMessage(
      messageId: const Uuid().v4(),
      groupId: groupId,
      senderPubKey: 'system',
      content: content,
      isFromMe: false,
    );
  }
}

final connectionControllerProvider =
    NotifierProvider<ConnectionController, ConnectionState>(
      ConnectionController.new,
    );
