import 'dart:async';
import 'package:chat/core/providers.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

class DisappearingMessagesService {
  /// How often expired messages are swept while the app runs. Short enough
  /// that a message outlives its timer by well under a minute.
  static const _sweepInterval = Duration(seconds: 30);

  Timer? _timer;
  final Ref _ref;

  DisappearingMessagesService(this._ref);

  Future<void> start() async {
    _timer?.cancel();
    _timer = Timer.periodic(_sweepInterval, (_) => purgeNow());
    await purgeNow();
  }

  void stop() {
    _timer?.cancel();
    _timer = null;
  }

  /// Deletes the active account's messages whose contact timer has expired.
  /// Does nothing while no account database is open.
  Future<void> purgeNow() async {
    try {
      final contactsRepo = _ref.read(contactsRepositoryProvider);
      final messagesRepo = _ref.read(chatRepositoryProvider);
      if (contactsRepo == null || messagesRepo == null) return;

      final contacts = await contactsRepo.getContactsWithDisappearing();

      for (final contact in contacts) {
        final seconds = contact.disappearingAfterSeconds;
        if (seconds == null) continue;

        final cutoff = DateTime.now().subtract(Duration(seconds: seconds));
        await messagesRepo.deleteMessagesOlderThan(contact.id, cutoff);
      }
    } catch (e) {
      debugPrint('Disappearing messages purge failed: $e');
    }
  }
}

final disappearingMessagesServiceProvider =
    Provider<DisappearingMessagesService>((ref) {
      final service = DisappearingMessagesService(ref);
      ref.onDispose(() => service.stop());
      return service;
    });
