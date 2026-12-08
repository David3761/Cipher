import 'dart:math';

import 'package:flutter_riverpod/flutter_riverpod.dart';

/// Records the lengths of real outgoing frames so cover traffic can copy
/// their size distribution.
class MessageSizeTracker {
  final List<int> _observedSizes = [];
  final Random _random = Random.secure();
  static const int _maxSamples = 100;

  /// The shortest frame a real message produces: a short `profile_sync`.
  static const _minFrameLength = 370;

  /// The longest frame mimicked, so rare large frames such as profile
  /// pictures don't make every dummy expensive.
  static const _maxFrameLength = 4096;

  void record(int size) {
    _observedSizes.add(size);
    if (_observedSizes.length > _maxSamples) {
      _observedSizes.removeAt(0);
    }
  }

  int realisticSize() {
    if (_observedSizes.length < 10) {
      return _fallbackSize();
    }

    final base = _observedSizes[_random.nextInt(_observedSizes.length)];
    final noise = (base * 0.15).round();
    final result = base + _random.nextInt(noise * 2 + 1) - noise;
    return result.clamp(_minFrameLength, _maxFrameLength);
  }

  /// Returns a frame length typical of short text messages, used until
  /// enough real frames have been seen.
  int _fallbackSize() {
    final roll = _random.nextDouble();
    if (roll < 0.50) return 400 + _random.nextInt(80);
    if (roll < 0.80) return 480 + _random.nextInt(120);
    return 600 + _random.nextInt(300);
  }
}

final messageSizeTrackerProvider = Provider<MessageSizeTracker>((ref) {
  return MessageSizeTracker();
});
