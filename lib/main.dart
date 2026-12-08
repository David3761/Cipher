import 'package:chat/core/app_router.dart';
import 'package:chat/core/database/app_database.dart';
import 'package:chat/core/providers.dart';
import 'package:chat/core/security/crypto_service.dart';
import 'package:chat/core/theme/theme.dart';
import 'package:chat/features/app_lock/app_lock_service.dart';
import 'package:chat/features/contacts/contact_request_controller.dart';
import 'package:chat/features/contacts/contact_request_modal.dart';
import 'package:chat/features/disappearing_messages/disappearing_service.dart';
import 'package:chat/features/mask_traffic/mask_traffic_provider.dart';
import 'package:chat/features/mask_traffic/traffic_masking_service.dart';
import 'package:chat/features/tor/tor_bootstrapping_dialog.dart';
import 'package:chat/features/tor/tor_service.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_dotenv/flutter_dotenv.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

void main() async {
  WidgetsFlutterBinding.ensureInitialized();

  // Release builds keep debugPrint output in the device log, where other
  // tools can read it; silence it so no message metadata ends up there.
  if (kReleaseMode) {
    debugPrint = (String? message, {int? wrapWidth}) {};
  }

  await SystemChrome.setPreferredOrientations([DeviceOrientation.portraitUp]);

  await dotenv.load(fileName: '.env');

  final cryptoService = CryptoService();
  await cryptoService.init();

  runApp(
    ProviderScope(
      overrides: [cryptoServiceProvider.overrideWithValue(cryptoService)],
      child: const AppEntry(),
    ),
  );
}

class AppEntry extends ConsumerStatefulWidget {
  const AppEntry({super.key});

  @override
  ConsumerState<AppEntry> createState() => _AppEntryState();
}

class _AppEntryState extends ConsumerState<AppEntry>
    with WidgetsBindingObserver {
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      ref.read(disappearingMessagesServiceProvider).start();
    });

    // Cover traffic follows the active account's setting, including after
    // a restart or an account switch.
    ref.listenManual(maskTrafficProvider, (_, next) {
      final service = ref.read(trafficMaskingServiceProvider);
      if (next.value ?? false) {
        service.start();
      } else {
        service.stop();
      }
    }, fireImmediately: true);

    // Purge expired messages as soon as an account's database opens rather
    // than waiting for the next periodic sweep.
    ref.listenManual(chatRepositoryProvider, (_, repository) {
      if (repository != null) {
        ref.read(disappearingMessagesServiceProvider).purgeNow();
      }
    }, fireImmediately: true);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState lifecycleState) {
    final appLock = ref.read(appLockProvider.notifier);
    switch (lifecycleState) {
      case AppLifecycleState.inactive:
        appLock.onAppInactive();
      case AppLifecycleState.hidden || AppLifecycleState.paused:
        appLock.onAppBackgrounded();
      case AppLifecycleState.resumed:
        appLock.onAppResumed();
      case AppLifecycleState.detached:
        break;
    }
  }

  void _showRequestModal(BuildContext context, Contact contact) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final navigatorContext = AppRouter.navigatorKey.currentContext;
      if (navigatorContext == null) return;

      showModalBottomSheet(
        context: navigatorContext,
        isDismissible: false,
        backgroundColor: Colors.transparent,
        builder: (_) => ContactRequestModal(contact: contact),
      );
    });
  }

  @override
  Widget build(BuildContext context) {
    ref.listen(contactRequestControllerProvider, (previous, contact) {
      if (contact != null && previous == null) {
        _showRequestModal(context, contact);
      }
    });

    ref.listen(torProvider, (previous, next) {
      final status = next.value;
      final prevStatus = previous?.value;

      if (status == TorStatus.bootstrapping &&
          prevStatus != TorStatus.bootstrapping) {
        showDialog(
          context: AppRouter.navigatorKey.currentContext!,
          barrierDismissible: false,
          builder: (_) => const TorBootstrappingDialog(),
        );
      } else if (status != TorStatus.bootstrapping &&
          prevStatus == TorStatus.bootstrapping) {
        final ctx = AppRouter.navigatorKey.currentContext;
        if (ctx != null) Navigator.of(ctx, rootNavigator: true).pop();
      }
    });

    return MaterialApp(
      debugShowCheckedModeBanner: false,
      title: 'Cipher',
      theme: AppTheme.lightTheme,
      initialRoute: AppRouter.authWrapper,
      onGenerateRoute: AppRouter.generateRoute,
      navigatorKey: AppRouter.navigatorKey,
      builder: (context, child) {
        final lockAsync = ref.watch(appLockProvider);
        final lockState = lockAsync.value;

        // Fail closed: while the lock state is loading or unreadable, cover
        // the app unless the lock is known to be off.
        final isUnknown = lockAsync.isLoading || lockAsync.hasError;
        final shouldCover = isUnknown
            ? lockState?.isEnabled ?? true
            : lockState?.shouldCover ?? false;
        final canUnlock =
            lockAsync.hasError ||
            (!isUnknown && (lockState?.isLocked ?? false));

        return Stack(
          children: [
            if (child != null) ...[
              ExcludeSemantics(excluding: shouldCover, child: child),
            ],
            if (shouldCover) ...[
              _LockCover(
                onUnlock: canUnlock
                    ? ref.read(appLockProvider.notifier).authenticate
                    : null,
              ),
            ],
          ],
        );
      },
    );
  }
}

/// A widget that hides the app's content while it is locked or in the
/// background.
class _LockCover extends StatelessWidget {
  /// Creates a [_LockCover].
  const _LockCover({this.onUnlock});

  /// Called when the user asks to unlock. When `null`, no button is shown.
  final VoidCallback? onUnlock;

  @override
  Widget build(BuildContext context) {
    final unlock = onUnlock;
    return Material(
      color: Theme.of(context).scaffoldBackgroundColor,
      child: Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Icon(Icons.lock_outline, size: 48),
            if (unlock != null) ...[
              const SizedBox(height: 16),
              FilledButton(onPressed: unlock, child: const Text('Unlock')),
            ],
          ],
        ),
      ),
    );
  }
}
