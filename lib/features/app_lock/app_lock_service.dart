import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:local_auth/local_auth.dart';
import '../../core/providers.dart';
import '../key_management/key_controller.dart';

class AppLockState {
  final bool isEnabled;
  final bool isLocked;
  final int timeoutSeconds;

  /// Whether the app has left the foreground, so its content is covered
  /// before the OS takes an app switcher snapshot.
  final bool isInBackground;

  const AppLockState({
    this.isEnabled = false,
    this.isLocked = false,
    this.timeoutSeconds = 60,
    this.isInBackground = false,
  });

  /// Whether the app's content must be hidden.
  bool get shouldCover => isEnabled && (isLocked || isInBackground);

  AppLockState copyWith({
    bool? isEnabled,
    bool? isLocked,
    int? timeoutSeconds,
    bool? isInBackground,
  }) => AppLockState(
    isEnabled: isEnabled ?? this.isEnabled,
    isLocked: isLocked ?? this.isLocked,
    timeoutSeconds: timeoutSeconds ?? this.timeoutSeconds,
    isInBackground: isInBackground ?? this.isInBackground,
  );
}

class AppLockNotifier extends AsyncNotifier<AppLockState> {
  /// The channel that toggles Android's FLAG_SECURE in `MainActivity`.
  static const _screenSecurityChannel = MethodChannel('cipher/screen_security');

  final LocalAuthentication _auth = LocalAuthentication();
  DateTime? _backgroundedAt;

  /// Whether an authentication prompt is showing, so prompts never stack.
  var _isAuthenticating = false;

  @override
  Future<AppLockState> build() async {
    final storage = ref.read(secureStorageProvider);
    final pubKey = ref.watch(
      keyControllerProvider.select((s) => s.publicKeyHex),
    );

    if (pubKey == null) {
      await _setScreenSecurity(false);
      return const AppLockState();
    }

    final enabled = await storage.getAppLockEnabled(pubKey);
    final timeout = await storage.getAppLockTimeout(pubKey);
    await _setScreenSecurity(enabled);

    if (enabled) {
      Future.delayed(const Duration(milliseconds: 500), authenticate);
    }

    return AppLockState(
      isEnabled: enabled,
      isLocked: enabled,
      timeoutSeconds: timeout,
    );
  }

  /// Turns the lock on or off. Turning it off requires authenticating, so
  /// someone holding the unlocked phone can't simply disable it.
  Future<void> toggleEnabled() async {
    final storage = ref.read(secureStorageProvider);
    final pubKey = ref.read(keyControllerProvider).publicKeyHex;
    if (pubKey == null) return;

    final current = state.value ?? const AppLockState();
    final next = !current.isEnabled;
    final canAuth =
        await _auth.canCheckBiometrics || await _auth.isDeviceSupported();

    if (next && !canAuth) {
      debugPrint('Device does not support local authentication');
      return;
    }
    if (!next && canAuth) {
      try {
        final confirmed = await _auth.authenticate(
          localizedReason: 'Confirm to turn off app lock',
          biometricOnly: false,
          persistAcrossBackgrounding: true,
        );
        if (!confirmed) return;
      } on LocalAuthException catch (e) {
        debugPrint('App lock change not confirmed: ${e.code}');
        return;
      }
    }

    await storage.setAppLockEnabled(pubKey, next);
    await _setScreenSecurity(next);
    state = AsyncData(current.copyWith(isEnabled: next, isLocked: false));
  }

  Future<void> setTimeout(int seconds) async {
    final storage = ref.read(secureStorageProvider);
    final pubKey = ref.read(keyControllerProvider).publicKeyHex;
    if (pubKey == null) return;

    await storage.setAppLockTimeout(pubKey, seconds);
    state = AsyncData(
      (state.value ?? const AppLockState()).copyWith(timeoutSeconds: seconds),
    );
  }

  /// Covers the content as soon as the app stops being interactive, which
  /// happens before the OS captures the app switcher snapshot.
  void onAppInactive() {
    final current = state.value;
    if (current == null || !current.isEnabled) return;
    state = AsyncData(current.copyWith(isInBackground: true));
  }

  void onAppBackgrounded() {
    _backgroundedAt ??= DateTime.now();
    onAppInactive();
  }

  void onAppResumed() {
    final current = state.value;
    final backgroundedAt = _backgroundedAt;
    _backgroundedAt = null;
    if (current == null || !current.isEnabled) return;

    final timedOut =
        backgroundedAt != null &&
        DateTime.now().difference(backgroundedAt).inSeconds >=
            current.timeoutSeconds;

    state = AsyncData(
      current.copyWith(
        isInBackground: false,
        isLocked: current.isLocked || timedOut,
      ),
    );
    if (timedOut) {
      Future.delayed(const Duration(milliseconds: 300), authenticate);
    }
  }

  /// Shows the device authentication prompt and unlocks on success. A
  /// cancelled or failed prompt leaves the app locked; the lock screen
  /// offers a button to try again.
  Future<void> authenticate() async {
    if (_isAuthenticating) return;
    _isAuthenticating = true;

    try {
      final canAuth =
          await _auth.canCheckBiometrics || await _auth.isDeviceSupported();

      // A device without any biometric or screen lock can never pass the
      // prompt; locking it would make the account unreachable.
      if (!canAuth) {
        _unlock();
        return;
      }

      final authenticated = await _auth.authenticate(
        localizedReason: 'Unlock to access your messages',
        biometricOnly: false,
        persistAcrossBackgrounding: true,
      );

      if (authenticated) _unlock();
    } on LocalAuthException catch (e) {
      debugPrint('LocalAuthException: ${e.code}');

      if (e.code == LocalAuthExceptionCode.noBiometricHardware ||
          e.code == LocalAuthExceptionCode.noCredentialsSet) {
        _unlock();
      }
    } catch (e) {
      debugPrint('Unexpected auth error: $e');
    } finally {
      _isAuthenticating = false;
    }
  }

  void _unlock() {
    state = AsyncData(
      (state.value ?? const AppLockState()).copyWith(isLocked: false),
    );
  }

  /// Sets Android's FLAG_SECURE, which blanks the app in the recents screen
  /// and blocks screenshots while the lock is enabled.
  Future<void> _setScreenSecurity(bool enabled) async {
    if (!Platform.isAndroid) return;
    try {
      await _screenSecurityChannel.invokeMethod<void>('setSecure', enabled);
    } on PlatformException catch (e) {
      debugPrint('Could not change screen security: ${e.code}');
    } on MissingPluginException {
      debugPrint('Screen security channel unavailable.');
    }
  }
}

final appLockProvider = AsyncNotifierProvider<AppLockNotifier, AppLockState>(
  AppLockNotifier.new,
);
