import 'dart:async';
import 'dart:math';

import 'package:chat/core/providers.dart';
import 'package:chat/features/mask_traffic/message_size_tracker.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

class TrafficMaskingService {
  Timer? _timer;
  final Random _random = Random.secure();
  final Ref _ref;

  TrafficMaskingService(this._ref);

  Duration get _randomInterval => Duration(seconds: 30 + _random.nextInt(91));

  void start() {
    _scheduleNext();
  }

  void stop() {
    _timer?.cancel();
    _timer = null;
  }

  void _scheduleNext() {
    _timer?.cancel();
    _timer = Timer(_randomInterval, () {
      _sendDummy();
      _scheduleNext();
    });
  }

  void _sendDummy() {
    final tracker = _ref.read(messageSizeTrackerProvider);
    _ref.read(webSocketServiceProvider).sendDummy(tracker.realisticSize());
  }
}

final trafficMaskingServiceProvider = Provider<TrafficMaskingService>((ref) {
  final service = TrafficMaskingService(ref);
  ref.onDispose(() => service.stop());
  return service;
});
