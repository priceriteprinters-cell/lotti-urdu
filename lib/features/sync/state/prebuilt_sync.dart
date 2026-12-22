import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:lotti/classes/config.dart';
import 'package:lotti/database/logging_types.dart';
import 'package:lotti/features/sync/models/matrix_credentials_input.dart';
import 'package:lotti/features/sync/state/matrix_service_provider.dart';
import 'package:lotti/features/sync/state/provisioning_controller.dart';
import 'package:lotti/providers/service_providers.dart';
import 'package:lotti/services/domain_logging.dart';
import 'package:lotti/utils/platform.dart';

/// Lotti Urdu: a Matrix account baked into the build with `--dart-define`, so
/// a desktop can become the sync "first device" with no typing, and a phone
/// joins by scanning that desktop's Add device QR (which carries the same
/// credentials as a handover bundle).
///
///   --dart-define=MATRIX_HOMESERVER=https://matrix.org
///   --dart-define=MATRIX_USER=@name:matrix.org
///   --dart-define=MATRIX_PASSWORD=...
///
/// With MATRIX_USER or MATRIX_PASSWORD empty, nothing here does anything.
///
/// Only desktops sign in by themselves. A phone never does: if both devices
/// signed in independently, both would be "first devices" and neither would
/// have been verified by the other.
abstract final class PrebuiltSync {
  static const String _homeServer = String.fromEnvironment('MATRIX_HOMESERVER');
  static const String _user = String.fromEnvironment('MATRIX_USER');
  static const String _password = String.fromEnvironment('MATRIX_PASSWORD');

  /// SettingsDb marker written after a successful automatic sign-in. Once set,
  /// the automatic sign-in never runs again on this install — so a user who
  /// later disconnects sync on purpose is not silently signed back in.
  static const String autoProvisionedKey = 'lotti_urdu_prebuilt_sync_done';

  /// Whether the build carries a usable account at all.
  static bool get hasCredentials =>
      _user.trim().isNotEmpty && _password.isNotEmpty;

  static String get homeServer =>
      _homeServer.trim().isEmpty ? 'https://matrix.org' : _homeServer.trim();

  static String get user => _user.trim();

  static String get password => _password;

  /// The baked-in account as a normalized config, or null when there is none
  /// or it does not pass the same validation the manual sign-in form applies.
  static MatrixConfig? get config {
    if (!hasCredentials) return null;
    final input = MatrixCredentialsInput.normalize(
      homeServer: homeServer,
      user: user,
      password: password,
    );
    return switch (input) {
      MatrixCredentialsValid(:final config) => config,
      MatrixCredentialsInvalid() => null,
    };
  }

  /// Desktops only (Windows, macOS, Linux), never under `flutter test`.
  static bool get autoProvisionsHere =>
      hasCredentials && isDesktop && !isTestEnv;

  /// Guards against two Devices screens starting the sign-in at once. A
  /// failed attempt (offline, wrong password) is retried the next time the
  /// setup screen opens; a successful one never runs again (marker).
  static bool _running = false;

  /// Raised after a successful automatic sign-in and lowered by the Devices
  /// screen when it opens Add device (the QR the phone scans) for it. A
  /// notifier rather than a flag because the roster replaces the setup screen
  /// as soon as the sync room is saved — slightly before this is raised.
  static final ValueNotifier<bool> openAddDeviceRequest = ValueNotifier(false);

  /// Signs this desktop in with the baked-in account, exactly as the manual
  /// "Sign in with a Matrix account" page does (via
  /// [ProvisioningController.configureFromCredentials]): login, find or create
  /// the encrypted sync room, persist it. No password rotation.
  ///
  /// Never runs when:
  /// * this is not a desktop, or the build has no account;
  /// * a previous automatic sign-in already succeeded on this install;
  /// * any Matrix config is already persisted (the device is configured, or
  ///   is still connecting from a restored session).
  ///
  /// Returns true when this call signed the device in.
  ///
  /// Takes the [ProviderContainer] rather than a widget ref, because the
  /// widget that starts it is replaced by the roster as soon as the sync room
  /// is saved — before this future completes.
  static Future<bool> autoProvisionIfNeeded(ProviderContainer container) async {
    if (!autoProvisionsHere || _running) return false;
    final config = PrebuiltSync.config;
    if (config == null) return false;
    _running = true;

    try {
      final settingsDb = container.read(settingsDbProvider);
      if (await settingsDb.itemByKey(autoProvisionedKey) == 'true') {
        return false;
      }

      final matrixService = container.read(matrixServiceProvider);
      if (matrixService.isLoggedIn()) return false;
      if (await matrixService.loadConfig() != null) return false;

      // Read the notifier and call it in the same synchronous step:
      // configureFromCredentials takes a keepAlive link before its first
      // await, so the auto-dispose controller survives the whole sign-in.
      await container
          .read(provisioningControllerProvider.notifier)
          .configureFromCredentials(config);

      final ok =
          matrixService.isLoggedIn() && matrixService.syncRoomId != null;
      if (ok) {
        await settingsDb.saveSettingsItem(autoProvisionedKey, 'true');
        openAddDeviceRequest.value = true;
      }
      container
          .read(domainLoggerProvider)
          .log(
            LogDomain.sync,
            ok
                ? 'Prebuilt account signed in; this desktop is the first device'
                : 'Prebuilt account sign-in did not complete',
            subDomain: 'prebuiltSync',
            level: ok ? InsightLevel.info : InsightLevel.warn,
          );
      return ok;
    } catch (error, stackTrace) {
      try {
        container
            .read(domainLoggerProvider)
            .error(
              LogDomain.sync,
              error,
              stackTrace: stackTrace,
              subDomain: 'prebuiltSync',
            );
      } catch (_) {}
      return false;
    } finally {
      _running = false;
    }
  }
}
