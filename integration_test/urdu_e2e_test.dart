// Lotti Urdu end-to-end checks, run against the REAL app bootstrap on a real
// device (Windows desktop in CI, optionally an Android emulator):
//
//   flutter test integration_test/urdu_e2e_test.dart -d windows \
//     --dart-define=NVIDIA_API_KEY=... \
//     --dart-define=MATRIX_HOMESERVER=https://matrix.org \
//     --dart-define=MATRIX_USER=... --dart-define=MATRIX_PASSWORD=...
//
// Unlike the tutorial harness tests, nothing here is mocked: the services are
// registered by the same `registerProcessLogging` → `resolveActiveProfile` →
// `bootstrapProfileServices` sequence `main()` runs, the widget tree is the
// production `LottiAppRoot`, and every check reads the app's own
// ProviderContainer. It therefore writes to the app's real data directory —
// run it on a throwaway machine/profile (CI runners, emulators), never on a
// machine whose Lotti data you care about.
//
// Each check is its own testWidgets so a failure names exactly what broke.
// Checks that cannot run in an environment are skipped with a printed reason
// ("E2E-SKIP: ...") instead of being faked.
//
// Secrets: nothing here prints the API key or the Matrix password.

import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_tts/flutter_tts.dart';
import 'package:flutter_vodozemac/flutter_vodozemac.dart' as vod;
import 'package:integration_test/integration_test.dart';
import 'package:intl/date_symbol_data_local.dart';
import 'package:lotti/app_bootstrap.dart';
import 'package:lotti/app_root.dart';
import 'package:lotti/beamer/beamer_app.dart';
import 'package:lotti/classes/ai/ai_config.dart';
import 'package:lotti/classes/ai_attribution.dart';
import 'package:lotti/classes/entry_text.dart';
import 'package:lotti/classes/notification_entity.dart';
import 'package:lotti/classes/task.dart';
import 'package:lotti/database/notifications_db.dart';
import 'package:lotti/features/ai/repository/ai_config_repository.dart';
import 'package:lotti/features/ai/repository/cloud_inference_repository.dart';
import 'package:lotti/features/ai/repository/one_shot_text_generation.dart';
import 'package:lotti/features/ai/state/ai_config_initialization.dart';
import 'package:lotti/features/ai/util/nvidia_builtin_seeding.dart';
import 'package:lotti/features/backup_restore/service/profile_root_swap.dart';
import 'package:lotti/features/notifications/model/notification_episode_id.dart';
import 'package:lotti/features/notifications/producer/task_due_reminder_service.dart';
import 'package:lotti/features/sync/state/matrix_service_provider.dart';
import 'package:lotti/features/sync/state/prebuilt_sync.dart';
import 'package:lotti/features/sync/state/provisioning_controller.dart';
import 'package:lotti/features/tts/engine/android_system_tts_engine.dart';
import 'package:lotti/get_it.dart';
import 'package:lotti/logic/persistence_logic.dart';
import 'package:lotti/main.dart' show handleTimezoneConfigurationError;
import 'package:lotti/services/app_lifecycle_holder.dart';
import 'package:lotti/utils/timezone.dart';
import 'package:material_ui/material_ui.dart';
import 'package:media_kit/media_kit.dart';
import 'package:timezone/data/latest.dart' as tz;
import 'package:uuid/uuid.dart';

const _matrixPassword = String.fromEnvironment('MATRIX_PASSWORD');
const _matrixUser = String.fromEnvironment('MATRIX_USER');

/// Roman Urdu prompt for the live completion check.
const _romanUrduPrompt =
    'Mujhe ek chhota sa jumla Roman Urdu mein likh kar batao ke aaj ka din '
    'acha kaise guzara ja sakta hai.';

void _skip(String reason) {
  // ignore: avoid_print
  print('E2E-SKIP: $reason');
}

void _note(String message) {
  // ignore: avoid_print
  print('E2E: $message');
}

// ---------------------------------------------------------------------------
// Boot: the same sequence main() runs, once per process.
// ---------------------------------------------------------------------------

ProfileBootInfo? _bootInfo;
final AppLifecycleHolder _lifecycleHolder = AppLifecycleHolder();

/// The parts of [initPlatformOnce] that are not window chrome. The window
/// manager and orientation lock are left out: under `flutter test -d windows`
/// the test runner owns the window, and `waitUntilReadyToShow` would wait for
/// a show that never comes.
Future<void> _initPlatformForTest() async {
  final deviceLocale = ui.PlatformDispatcher.instance.locale.toString();
  try {
    await initializeDateFormatting(deviceLocale);
  } catch (_) {
    await initializeDateFormatting('en_US');
  }
  try {
    MediaKit.ensureInitialized();
  } catch (error) {
    _note('MediaKit init failed ($error); continuing without media.');
  }
  tz.initializeTimeZones();
  await configureLocalTimezone(onError: handleTimezoneConfigurationError);
  await vod.init();
}

Future<ProfileBootInfo> _bootOnce() async {
  final existing = _bootInfo;
  if (existing != null) return existing;
  registerProcessLogging();
  await _initPlatformForTest();
  final info = await resolveActiveProfile();
  ProfileRootSwap.recover(info.activeRoot);
  await bootstrapProfileServices(
    info,
    lifecycleHolder: _lifecycleHolder,
    // No window_manager in the test runner (see _initPlatformForTest).
    restoreWindow: false,
  );
  return _bootInfo = info;
}

/// Pumps real frames for [duration] (the integration binding is live, so
/// awaited futures and network I/O progress in real time).
Future<void> _settleFor(WidgetTester tester, Duration duration) async {
  final end = DateTime.now().add(duration);
  while (DateTime.now().isBefore(end)) {
    await tester.pump(const Duration(milliseconds: 100));
    await Future<void>.delayed(const Duration(milliseconds: 100));
  }
}

Future<bool> _pumpUntil(
  WidgetTester tester,
  bool Function() condition, {
  Duration timeout = const Duration(seconds: 60),
}) async {
  final end = DateTime.now().add(timeout);
  while (DateTime.now().isBefore(end)) {
    if (condition()) return true;
    await tester.pump(const Duration(milliseconds: 100));
    await Future<void>.delayed(const Duration(milliseconds: 100));
  }
  return condition();
}

/// Boots (once) and pumps the production app root, then returns the app's
/// own ProviderContainer. flutter_test unmounts the tree after every test,
/// so every test pumps the app again; the services in getIt stay up.
Future<ProviderContainer> _pumpApp(WidgetTester tester) async {
  final info = await _bootOnce();
  await tester.pumpWidget(
    LottiAppRoot(
      registry: info.registry,
      lifecycleHolder: _lifecycleHolder,
    ),
  );
  final booted = await _pumpUntil(
    tester,
    () => find.byType(MyBeamerApp).evaluate().isNotEmpty,
  );
  expect(booted, isTrue, reason: 'MyBeamerApp never mounted');
  return ProviderScope.containerOf(
    tester.element(find.byType(MyBeamerApp).first),
  );
}

/// Polls [read] with real delays until it returns a non-null value.
Future<T?> _pollFor<T>(
  WidgetTester tester,
  Future<T?> Function() read, {
  Duration timeout = const Duration(seconds: 60),
}) async {
  final end = DateTime.now().add(timeout);
  while (true) {
    final value = await read();
    if (value != null || DateTime.now().isAfter(end)) return value;
    await tester.pump(const Duration(milliseconds: 200));
    await Future<void>.delayed(const Duration(milliseconds: 500));
  }
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  const longTimeout = Timeout(Duration(minutes: 6));

  testWidgets(
    'a) app boots to its main screen without exceptions',
    (tester) async {
      await _pumpApp(tester);
      // Let startup work (seeding, agent init, sync start) run while frames
      // render; any FlutterError or uncaught zone error fails this test.
      await _settleFor(tester, const Duration(seconds: 15));
      expect(tester.takeException(), isNull);
      expect(find.byType(MyBeamerApp), findsOneWidget);
      expect(
        find.byType(ProfileSwitchSplash),
        findsNothing,
        reason: 'Still on the profile-switch splash, not the main screen',
      );
      expect(
        find.byType(Scaffold),
        findsWidgets,
        reason: 'No Scaffold rendered: the main screen never appeared',
      );
    },
    timeout: longTimeout,
  );

  testWidgets(
    'b) built-in NVIDIA provider/model/profile is seeded and default',
    (tester) async {
      final container = await _pumpApp(tester);
      final repo = getIt<AiConfigRepository>();

      // First give the app's own startup path (agent initialization) time to
      // seed; if it did not run (agents off), use the other production entry
      // point, aiConfigInitializationProvider, which also seeds.
      var profile = await _pollFor(
        tester,
        () => repo.getConfigById(nvidiaBuiltInProfileId),
        timeout: const Duration(seconds: 45),
      );
      if (profile == null) {
        _note(
          'NVIDIA profile not seeded by startup within 45s; '
          'running aiConfigInitializationProvider.',
        );
        await container.read(aiConfigInitializationProvider.future);
        profile = await repo.getConfigById(nvidiaBuiltInProfileId);
      }

      final provider = await repo.getConfigById(nvidiaBuiltInProviderId);
      final model = await repo.getConfigById(nvidiaBuiltInModelId);

      expect(provider, isA<AiConfigInferenceProvider>());
      provider as AiConfigInferenceProvider;
      expect(provider.baseUrl, nvidiaBuiltInBaseUrl);
      expect(
        provider.inferenceProviderType,
        InferenceProviderType.genericOpenAi,
      );
      expect(
        provider.apiKey.isNotEmpty,
        isTrue,
        reason: 'Seeded provider has no API key',
      );

      expect(model, isA<AiConfigModel>());
      model as AiConfigModel;
      expect(model.providerModelId, nvidiaBuiltInProviderModelId);
      expect(model.inferenceProviderId, nvidiaBuiltInProviderId);

      expect(profile, isA<AiConfigInferenceProfile>());
      profile as AiConfigInferenceProfile;
      expect(profile.chatModelId, nvidiaBuiltInModelId);
      expect(profile.thinkingModelId, nvidiaBuiltInModelId);

      expect(
        await repo.getDefaultProfileId(),
        nvidiaBuiltInProfileId,
        reason:
            'The built-in NVIDIA profile is not the device default on a '
            'fresh install',
      );
    },
    skip: !hasBuiltInNvidia,
    timeout: longTimeout,
  );

  testWidgets(
    'c) live NVIDIA chat completion answers a Roman Urdu prompt',
    (tester) async {
      final container = await _pumpApp(tester);
      final repo = getIt<AiConfigRepository>();

      // Make sure seeding has happened (b may have been filtered out).
      var provider = await repo.getConfigById(nvidiaBuiltInProviderId);
      if (provider == null) {
        await container.read(aiConfigInitializationProvider.future);
        provider = await repo.getConfigById(nvidiaBuiltInProviderId);
      }
      expect(
        provider,
        isA<AiConfigInferenceProvider>(),
        reason: 'Built-in NVIDIA provider missing',
      );
      final model = await repo.getConfigById(nvidiaBuiltInModelId);
      expect(model, isA<AiConfigModel>());

      // Keep the auto-dispose repository alive for the whole call.
      final sub = container.listen(
        cloudInferenceRepositoryProvider,
        (_, _) {},
      );
      addTearDown(sub.close);
      final cloud = sub.read();

      final result = await cloud
          .generateTextChecked(
            prompt: _romanUrduPrompt,
            systemMessage:
                'Tum ek madadgar assistant ho. Jawab Roman Urdu mein do.',
            model: (model! as AiConfigModel).providerModelId,
            provider: provider! as AiConfigInferenceProvider,
            temperature: 0.6,
            // Reasoning model: the limit covers the thinking too.
            maxCompletionTokens: 4096,
            attribution: const OneShotGenerationAttribution(
              workType: AiWorkType.textGeneration,
            ),
          )
          .timeout(const Duration(seconds: 120));

      _note(
        'NVIDIA answered ${result.text.length} chars '
        '(cutOff=${result.cutOff}).',
      );
      expect(
        result.text.trim(),
        isNotEmpty,
        reason: result.cutOff
            ? 'Empty answer: the token limit was spent on reasoning'
            : 'Empty answer from NVIDIA',
      );
    },
    skip: !hasBuiltInNvidia,
    timeout: longTimeout,
  );

  testWidgets(
    'd) prebuilt Matrix sign-in to matrix.org succeeds and a sync room exists',
    (tester) async {
      if (_matrixPassword.isEmpty || _matrixUser.trim().isEmpty) {
        _skip('MATRIX_USER/MATRIX_PASSWORD not passed; sign-in not tested.');
        return;
      }
      final config = PrebuiltSync.config;
      expect(
        config,
        isNotNull,
        reason: 'Baked-in Matrix credentials fail the sign-in form validation',
      );

      final container = await _pumpApp(tester);
      final matrixService = container.read(matrixServiceProvider);

      if (matrixService.isLoggedIn() && matrixService.syncRoomId != null) {
        // Already signed in (e.g. a desktop that auto-provisioned): do not
        // switch or log out a session this test did not create.
        _note('Already signed in with a sync room; checking it only.');
        expect(matrixService.syncRoomId, isNotEmpty);
        return;
      }

      // Hold the auto-dispose controller for the whole sign-in and drive it
      // exactly as PrebuiltSync.autoProvisionIfNeeded does.
      final sub = container.listen(
        provisioningControllerProvider,
        (_, _) {},
      );
      addTearDown(sub.close);
      await container
          .read(provisioningControllerProvider.notifier)
          .configureFromCredentials(config!)
          .timeout(const Duration(seconds: 150));

      final ok = await _pumpUntil(
        tester,
        () => matrixService.isLoggedIn() && matrixService.syncRoomId != null,
        timeout: const Duration(seconds: 30),
      );
      final state = container.read(provisioningControllerProvider);
      expect(
        ok,
        isTrue,
        reason:
            'Matrix sign-in did not complete '
            '(loggedIn=${matrixService.isLoggedIn()}, '
            'room=${matrixService.syncRoomId != null}, state=$state)',
      );
      expect(matrixService.syncRoomId, isNotEmpty);
      _note('Signed in to ${PrebuiltSync.homeServer}; sync room present.');

      // Do not leave a stale CI device on the account.
      try {
        await matrixService.logout().timeout(const Duration(seconds: 30));
      } catch (error) {
        _note('Logout after the check failed: $error');
      }
    },
    timeout: longTimeout,
  );

  testWidgets(
    'e) a task with a future due date arms a due reminder row',
    (tester) async {
      final container = await _pumpApp(tester);
      // The app root listens to this watcher; reading it here guarantees it
      // is started in this container even if the root has not built yet.
      container.read(taskDueReminderWatcherProvider);

      final now = DateTime.now();
      final due = DateTime(now.year, now.month, now.day, 15, 30)
          .add(const Duration(days: 3));
      final statusId = const Uuid().v4();
      final task = await getIt<PersistenceLogic>().createTaskEntry(
        data: TaskData(
          status: TaskStatus.open(
            id: statusId,
            createdAt: now,
            utcOffset: now.timeZoneOffset.inMinutes,
          ),
          dateFrom: now,
          dateTo: now,
          statusHistory: const [],
          title: 'E2E reminder ${now.microsecondsSinceEpoch}',
          due: due,
        ),
        entryText: const EntryText(plainText: ''),
      );
      expect(task, isNotNull, reason: 'createTaskEntry returned null');

      final expectedId = notificationEpisodeId(
        kind: NotificationKinds.taskOverdue,
        subjectId: task!.meta.id,
        episodeKey: taskDueReminderInstant(due).toUtc().toIso8601String(),
      );
      final row = await _pollFor(
        tester,
        () => getIt<NotificationsDb>().notificationById(expectedId),
        timeout: const Duration(seconds: 30),
      );
      expect(
        row,
        isNotNull,
        reason: 'No taskOverdue reminder row was armed for the new task',
      );
      expect(row!.type, NotificationKinds.taskOverdue);
      expect(row.linkedEntityId, task.meta.id);
      expect(
        row.meta.scheduledFor.toUtc(),
        taskDueReminderInstant(due).toUtc(),
      );
      expect(row.meta.deletedAt, isNull);
      // The OS alarm itself (flutter_local_notifications) is not asserted:
      // the scheduler is reached right after this row is written, but the
      // platform's pending-alarm list is not observable on every OS.
      _note('Reminder armed for ${row.meta.scheduledFor.toIso8601String()}');
    },
    timeout: longTimeout,
  );

  testWidgets(
    'f) Android system TTS synthesizes an Urdu sentence to a WAV file',
    (tester) async {
      final tts = FlutterTts();
      final available = await tts.isLanguageAvailable('ur-PK');
      if (available != true) {
        _skip('ur-PK voice not installed on this device; TTS not tested.');
        return;
      }
      final engine = AndroidSystemTtsEngine();
      addTearDown(engine.dispose);
      final file = await engine
          .synthesizeToFile(
            text: 'آج موسم بہت اچھا ہے۔',
            voiceId: '',
            modelDirectory: '',
            language: 'ur-PK',
          )
          .timeout(const Duration(seconds: 60));
      // Writing may finish shortly after the callback.
      bool written() => file.existsSync() && file.lengthSync() > 44;
      for (var i = 0; i < 50 && !written(); i++) {
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
      expect(file.existsSync(), isTrue);
      final bytes = file.readAsBytesSync();
      expect(bytes.length, greaterThan(44), reason: 'WAV has no audio data');
      expect(String.fromCharCodes(bytes.sublist(0, 4)), 'RIFF');
      _note('Urdu TTS wrote ${bytes.length} bytes.');
    },
    skip: !Platform.isAndroid,
    timeout: longTimeout,
  );
}
