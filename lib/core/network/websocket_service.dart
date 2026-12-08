import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'package:chat/features/mask_traffic/message_size_tracker.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_dotenv/flutter_dotenv.dart';
import 'package:socks5_proxy/socks_client.dart';
import 'package:uuid/uuid.dart';

/// Computes the proof for the relay's login challenge from the relay's
/// ephemeral public key and the random challenge bytes.
typedef ChallengeSolver =
    Uint8List Function(Uint8List ephemeralPublicKey, Uint8List challenge);

class WebSocketService {
  /// The relay endpoint, overridable with `--dart-define=RELAY_URL=<url>`.
  /// The port is explicit because on the Tor path the SOCKS connection
  /// factory dials the URI's port exactly as given.
  static const _relayUrl = String.fromEnvironment(
    'RELAY_URL',
    defaultValue: 'wss://secure-relay-server-production.up.railway.app:443/ws',
  );

  /// The largest frame sent to the relay, kept below its 128 KB read limit.
  static const maxFrameLength = 120 * 1024;

  /// The most recipients the relay accepts in one group frame.
  static const _maxGroupRecipients = 256;

  /// Creates a [WebSocketService] that records outgoing frame sizes in
  /// [_sizeTracker].
  WebSocketService(this._sizeTracker);

  /// The tracker that shapes cover traffic after real frame sizes.
  final MessageSizeTracker _sizeTracker;

  /// The random source for cover-traffic payloads.
  final _random = Random.secure();

  WebSocket? _socket;

  /// The SOCKS-proxied HTTP client of the current Tor connection, if any.
  HttpClient? _torClient;

  StreamController<Map<String, dynamic>>? _streamController;
  Stream<Map<String, dynamic>>? _broadcastStream;
  final List<Map<String, dynamic>> _messageQueue = [];
  bool _authenticated = false;
  Completer<void>? _authCompleter;

  /// The solver for the current connection's login challenge.
  ChallengeSolver? _solveChallenge;

  Stream<Map<String, dynamic>>? get incomingMessages => _broadcastStream;

  Stream<String>? get ackStream => incomingMessages
      ?.where((msg) => msg['type'] == 'ack')
      .map((msg) => msg['message_id'] as String);

  /// Whether the socket is open and the relay has accepted the login proof.
  bool get isConnected =>
      _authenticated && _socket?.readyState == WebSocket.open;

  /// Connects to the relay as [myPublicKey] and completes once the relay has
  /// confirmed the login proof. When [torProxyPort] is set, the connection
  /// goes through Tor's SOCKS proxy and the hostname is resolved by Tor.
  Future<void> connect(
    String myPublicKey, {
    required ChallengeSolver solveChallenge,
    int? torProxyPort,
  }) async {
    try {
      final HttpClient? torClient;
      if (torProxyPort != null) {
        torClient = HttpClient();
        SocksTCPClient.assignToHttpClient(torClient, [
          ProxySettings(InternetAddress.loopbackIPv4, torProxyPort),
        ]);
      } else {
        torClient = null;
      }
      _torClient = torClient;

      final socket = await WebSocket.connect(
        _relayUrl,
        headers: {
          'X-App-Secret': dotenv.env['APP_SECRET'] ?? '',
          'X-Public-Key': myPublicKey,
        },
        customClient: torClient,
      ).timeout(const Duration(seconds: 60));
      socket.pingInterval = const Duration(seconds: 30);

      final authCompleter = Completer<void>();
      _socket = socket;
      _solveChallenge = solveChallenge;
      _authenticated = false;
      _authCompleter = authCompleter;

      _setupStream(socket);

      await authCompleter.future.timeout(
        const Duration(seconds: 20),
        onTimeout: () => throw TimeoutException('Authentication timed out'),
      );

      debugPrint('WebSocket connected (tor: ${torProxyPort != null})');
    } catch (e) {
      debugPrint('WebSocket connection failed: $e');
      disconnect();
      throw Exception('Failed to connect: $e');
    }
  }

  void _setupStream(WebSocket socket) {
    _streamController = StreamController<Map<String, dynamic>>.broadcast(
      onListen: () {
        for (final msg in _messageQueue) {
          _streamController?.add(msg);
        }
        _messageQueue.clear();
      },
    );

    socket.listen(
      (event) {
        if (event is! String) return;
        Map<String, dynamic> decoded;
        try {
          decoded = jsonDecode(event) as Map<String, dynamic>;
        } catch (e) {
          debugPrint('Failed to decode frame: $e');
          return;
        }

        if (!_authenticated) {
          _handleAuthFrame(socket, decoded);
          return;
        }

        if (_streamController?.hasListener ?? false) {
          _streamController?.add(decoded);
        } else {
          _messageQueue.add(decoded);
        }
      },
      onError: (e) {
        debugPrint('WebSocket error: $e');
        _failAuthentication(e);
        _streamController?.addError(e);
      },
      onDone: () {
        debugPrint('WebSocket closed');
        _failAuthentication(
          Exception('Connection closed during authentication'),
        );
        _streamController?.close();
      },
    );

    _broadcastStream = _streamController?.stream;
  }

  /// Answers the relay's challenge, and marks the connection authenticated
  /// only after the relay confirms the proof with `auth_ok`.
  void _handleAuthFrame(WebSocket socket, Map<String, dynamic> frame) {
    switch (frame['type']) {
      case 'challenge':
        final solver = _solveChallenge;
        try {
          if (solver == null) throw StateError('No challenge solver set.');
          final ephemeralPublicKey = _hexDecode(
            frame['ephemeral_pub'] as String,
          );
          final challenge = _hexDecode(frame['challenge'] as String);
          if (ephemeralPublicKey.length != 32 || challenge.length != 32) {
            throw const FormatException('Malformed login challenge.');
          }
          final proof = solver(ephemeralPublicKey, challenge);
          socket.add(
            jsonEncode({
              'type': 'challenge_response',
              'proof': _hexEncode(proof),
            }),
          );
        } catch (e) {
          _failAuthentication(e);
        }
      case 'auth_ok':
        _authenticated = true;
        final completer = _authCompleter;
        if (completer != null && !completer.isCompleted) completer.complete();
    }
  }

  /// Fails a pending login with [error], if one is still waiting.
  void _failAuthentication(Object error) {
    final completer = _authCompleter;
    if (completer != null && !completer.isCompleted) {
      completer.completeError(error);
    }
  }

  static Uint8List _hexDecode(String hex) {
    if (hex.length.isOdd) throw const FormatException('Invalid hex string.');
    final bytes = Uint8List(hex.length ~/ 2);
    for (var index = 0; index < hex.length; index += 2) {
      bytes[index ~/ 2] = int.parse(hex.substring(index, index + 2), radix: 16);
    }
    return bytes;
  }

  static String _hexEncode(Uint8List bytes) {
    return bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
  }

  void sendMessage({
    required String messageId,
    required String senderPubKey,
    required String recipientPubKey,
    required String encryptedBlob,
  }) {
    _sendFrame(
      jsonEncode({
        'type': 'message',
        'message_id': messageId,
        'sender_pub_key': senderPubKey,
        'recipient_pub_key': recipientPubKey,
        'encrypted_blob': encryptedBlob,
      }),
    );
  }

  /// Sends one ciphertext per recipient. Recipients are split across several
  /// frames sharing [messageId] when one frame would exceed the relay's size
  /// or recipient limits.
  void sendGroupMessage({
    required String messageId,
    required String groupId,
    required String senderPubKey,
    required List<Map<String, String>> recipients,
  }) {
    const envelopeBudget = 512;
    var batch = <Map<String, String>>[];
    var batchLength = envelopeBudget;

    void sendBatch() {
      _sendFrame(
        jsonEncode({
          'type': 'group_message',
          'message_id': messageId,
          'group_id': groupId,
          'sender_pub_key': senderPubKey,
          'recipients': batch,
        }),
      );
    }

    for (final recipient in recipients) {
      final entryLength = jsonEncode(recipient).length + 1;
      final isFull =
          batchLength + entryLength > maxFrameLength ||
          batch.length == _maxGroupRecipients;
      if (batch.isNotEmpty && isFull) {
        sendBatch();
        batch = [];
        batchLength = envelopeBudget;
      }
      batch.add(recipient);
      batchLength += entryLength;
    }
    if (batch.isNotEmpty) sendBatch();
  }

  /// Sends [frame] and records its size for cover traffic.
  void _sendFrame(String frame) {
    final socket = _socket;
    if (socket == null || !isConnected) {
      throw const SocketException('Not connected to the relay.');
    }
    if (frame.length > maxFrameLength) {
      throw ArgumentError('The message is too large to send.');
    }
    socket.add(frame);
    _sizeTracker.record(frame.length);
  }

  /// Sends a cover-traffic frame whose total length is close to
  /// [targetLength]. Like real frames, it carries a fresh message ID and the
  /// relay answers it with an ack.
  void sendDummy(int targetLength) {
    final socket = _socket;
    if (socket == null || !isConnected) return;

    final messageId = const Uuid().v4();
    final overhead = jsonEncode({
      'type': 'dummy',
      'message_id': messageId,
      'blob': '',
    }).length;
    final byteCount = max(0, targetLength - overhead) ~/ 4 * 3;
    final blob = base64Encode(
      List<int>.generate(byteCount, (_) => _random.nextInt(256)),
    );
    socket.add(
      jsonEncode({'type': 'dummy', 'message_id': messageId, 'blob': blob}),
    );
  }

  /// Confirms to the relay that a message from the offline queue was
  /// processed, so the relay can delete its copy.
  void acknowledgeQueued(String messageId) {
    final socket = _socket;
    if (socket == null || !isConnected) return;
    socket.add(jsonEncode({'type': 'received', 'message_id': messageId}));
  }

  Future<void> disconnectGracefully(String publicKeyHex) async {
    final socket = _socket;
    if (socket == null) return;

    try {
      socket.add(
        jsonEncode({'type': 'disconnect', 'sender_pub_key': publicKeyHex}),
      );
      await Future.delayed(const Duration(milliseconds: 200));
    } catch (e) {
      debugPrint('Failed to send disconnect notice: $e');
    } finally {
      disconnect();
    }
  }

  void disconnect() {
    _socket?.close();
    _socket = null;
    _torClient?.close(force: true);
    _torClient = null;
    _streamController?.close();
    _streamController = null;
    _broadcastStream = null;
    _messageQueue.clear();
    _authenticated = false;
    _authCompleter = null;
    _solveChallenge = null;
  }
}
