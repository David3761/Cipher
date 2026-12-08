import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

/// Whether this build includes a Tor client. When `false`, the Tor setting is
/// hidden and the app always connects to the relay directly.
const torAvailable = false;

enum TorStatus { stopped, bootstrapping, ready, error }

class TorNotifier extends AsyncNotifier<TorStatus> {
  /// The bootstrap in progress, shared by concurrent callers.
  Future<void>? _starting;

  @override
  Future<TorStatus> build() async => TorStatus.stopped;

  /// Starts Tor unless it is already running, and completes once it is ready
  /// or has failed. Concurrent calls wait for the same bootstrap.
  Future<void> ensureStarted() {
    if (isReady) return Future.value();
    return _starting ??= _start().whenComplete(() => _starting = null);
  }

  /// Reports a failed start, since this build has no Tor client.
  Future<void> _start() async {
    debugPrint('Tor is not available in this build.');
    state = const AsyncData(TorStatus.error);
  }

  /// Marks Tor as stopped.
  Future<void> stop() async {
    state = const AsyncData(TorStatus.stopped);
  }

  bool get isReady => state.value == TorStatus.ready;

  /// The SOCKS port of the Tor client, which is `0` without one.
  int get port => 0;
}

final torProvider = AsyncNotifierProvider<TorNotifier, TorStatus>(
  TorNotifier.new,
);
