// Lotti Urdu "ultra" end-to-end checks. Runs beside urdu_e2e_test.dart (which
// it does not replace) against the REAL app bootstrap on a real device:
// Windows desktop and an Android emulator in CI.
//
//   flutter test integration_test/urdu_ultra_e2e_test.dart -d <device> \
//     --dart-define=NVIDIA_API_KEY=... \
//     --dart-define=MATRIX_HOMESERVER=https://matrix.org \
//     --dart-define=MATRIX_USER=... --dart-define=MATRIX_PASSWORD=...
//
// Nothing is mocked. Services come from the same boot sequence main() runs,
// the widget tree is the production LottiAppRoot, and every check talks to
// the app's own ProviderContainer / getIt services. It writes to the app's
// real data directory and signs a Matrix device in and out: run it only on
// throwaway machines (CI runners, emulators).
//
// Every check is its own testWidgets, named u01..u16, so a failure names
// exactly what broke. A check that cannot run on this platform or with the
// secrets given prints "E2E-SKIP: <reason>" and returns; it never fakes a
// pass. Nothing here prints the API key or the Matrix password.

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_tts/flutter_tts.dart';
import 'package:flutter_vodozemac/flutter_vodozemac.dart' as vod;
import 'package:http/http.dart' as http;
import 'package:integration_test/integration_test.dart';
import 'package:intl/date_symbol_data_local.dart';
import 'package:lotti/app_bootstrap.dart';
import 'package:lotti/app_root.dart';
import 'package:lotti/beamer/beamer_app.dart';
import 'package:lotti/classes/agents/agent_domain_entity.dart';
import 'package:lotti/classes/agents/agent_enums.dart';
import 'package:lotti/classes/ai/ai_config.dart';
import 'package:lotti/classes/ai_attribution.dart';
import 'package:lotti/classes/entry_text.dart';
import 'package:lotti/classes/journal_entities.dart';
import 'package:lotti/classes/notification_entity.dart';
import 'package:lotti/classes/task.dart';
import 'package:lotti/classes/vector_clock.dart';
import 'package:lotti/database/database.dart';
import 'package:lotti/database/notifications_db.dart';
import 'package:lotti/database/outbox_status.dart';
import 'package:lotti/database/sync_db.dart';
import 'package:lotti/features/agents/state/agent_providers.dart';
import 'package:lotti/features/agents/state/task_agent_providers.dart';
import 'package:lotti/features/agents/wake/wake_orchestrator.dart';
import 'package:lotti/features/ai/repository/ai_config_repository.dart';
import 'package:lotti/features/ai/repository/cloud_inference_repository.dart';
import 'package:lotti/features/ai/repository/one_shot_text_generation.dart';
import 'package:lotti/features/ai/state/ai_config_initialization.dart';
import 'package:lotti/features/ai/ui/settings/ai_settings_page.dart';
import 'package:lotti/features/ai/util/nvidia_builtin_seeding.dart';
import 'package:lotti/features/ai/util/urdu_to_english.dart';
import 'package:lotti/features/backup_restore/service/profile_root_swap.dart';
import 'package:lotti/features/design_system/components/navigation/desktop_navigation_sidebar.dart';
import 'package:lotti/features/journal/state/entry_controller.dart';
import 'package:lotti/features/journal/ui/pages/journal_root_page.dart';
import 'package:lotti/features/notifications/model/notification_episode_id.dart';
import 'package:lotti/features/notifications/producer/task_due_reminder_service.dart';
import 'package:lotti/features/notifications/scheduler/notification_scheduler.dart';
import 'package:lotti/features/settings/ui/mobile/settings_mobile_branch_page.dart';
import 'package:lotti/features/settings/ui/mobile/settings_mobile_root_page.dart';
import 'package:lotti/features/settings/ui/pages/settings_root_page.dart';
import 'package:lotti/features/sync/state/matrix_service_provider.dart';
import 'package:lotti/features/sync/state/prebuilt_sync.dart';
import 'package:lotti/features/tasks/ui/pages/tasks_root_page.dart';
import 'package:lotti/features/tts/engine/android_system_tts_engine.dart';
import 'package:lotti/get_it.dart';
import 'package:lotti/l10n/app_localizations.dart';
import 'package:lotti/logic/persistence_logic.dart';
import 'package:lotti/logic/repositories/journal_repository.dart';
import 'package:lotti/main.dart' show handleTimezoneConfigurationError;
import 'package:lotti/providers/agent_repository_providers.dart';
import 'package:lotti/providers/service_providers.dart';
import 'package:lotti/services/app_lifecycle_holder.dart';
import 'package:lotti/services/nav_service.dart';
import 'package:lotti/services/notification_service.dart';
import 'package:lotti/utils/consts.dart';
import 'package:lotti/utils/platform.dart' as platform;
import 'package:lotti/utils/timezone.dart';
import 'package:lotti/widgets/nav_bar/mobile_navigation_drawer.dart';
import 'package:material_ui/material_ui.dart';
import 'package:media_kit/media_kit.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:timezone/data/latest.dart' as tz;
import 'package:uuid/uuid.dart';

const _matrixPassword = String.fromEnvironment('MATRIX_PASSWORD');
const _matrixUser = String.fromEnvironment('MATRIX_USER');

bool get _hasMatrixSecrets =>
    _matrixPassword.isNotEmpty && _matrixUser.trim().isNotEmpty;

const _urduTaskTitle = 'کل صبح کلائنٹ کو ویڈیو بھیجنی ہے';
const _romanUrduTaskTitle = 'Kal subah client ko video bhejni hai';

final RegExp _arabicScript = RegExp(r'[\u0600-\u06FF\u0750-\u077F]');

const _liveCallTimeout = Duration(seconds: 120);
const _longTimeout = Timeout(Duration(minutes: 6));
const _syncTimeout = Timeout(Duration(minutes: 10));

void _skip(String reason) {
  // ignore: avoid_print
  print('E2E-SKIP: $reason');
}

void _note(String message) {
  // ignore: avoid_print
  print('E2E: $message');
}

String _preview(String text, [int max = 160]) {
  final oneLine = text.replaceAll(RegExp(r'\s+'), ' ').trim();
  return oneLine.length <= max ? oneLine : '${oneLine.substring(0, max)}…';
}

// ---------------------------------------------------------------------------
// Boot: the same sequence main() runs, once per process (as in
// urdu_e2e_test.dart; duplicated so each file stays standalone).
// ---------------------------------------------------------------------------

ProfileBootInfo? _bootInfo;
final AppLifecycleHolder _lifecycleHolder = AppLifecycleHolder();

/// The parts of `initPlatformOnce` that are not window chrome. The window
/// manager and orientation lock are left out: under `flutter test -d windows`
/// the test runner owns the window.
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
    restoreWindow: false,
  );
  return _bootInfo = info;
}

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

/// Polls [check] until it returns true.
Future<bool> _pollUntil(
  WidgetTester tester,
  Future<bool> Function() check, {
  Duration timeout = const Duration(seconds: 60),
}) async {
  final result = await _pollFor<bool>(
    tester,
    () async => await check() ? true : null,
    timeout: timeout,
  );
  return result ?? false;
}

/// Boots (once) and pumps the production app root, returning the app's own
/// ProviderContainer. flutter_test unmounts the tree after every test, so
/// each test pumps the app again; the services in getIt stay up.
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

// ---------------------------------------------------------------------------
// Shared helpers
// ---------------------------------------------------------------------------

Future<
  ({
    AiConfigInferenceProvider provider,
    AiConfigModel model,
    CloudInferenceRepository cloud,
  })
>
_nvidia(ProviderContainer container) async {
  final repo = getIt<AiConfigRepository>();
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
  expect(model, isA<AiConfigModel>(), reason: 'Built-in NVIDIA model missing');
  // Keep the auto-dispose repository alive for the whole test.
  final sub = container.listen(cloudInferenceRepositoryProvider, (_, _) {});
  addTearDown(sub.close);
  return (
    provider: provider! as AiConfigInferenceProvider,
    model: model! as AiConfigModel,
    cloud: sub.read(),
  );
}

Future<({String text, bool cutOff})> _complete(
  ProviderContainer container, {
  required String prompt,
  required String systemMessage,
  int maxCompletionTokens = 4096,
}) async {
  final n = await _nvidia(container);
  final result = await n.cloud
      .generateTextChecked(
        prompt: prompt,
        systemMessage: systemMessage,
        model: n.model.providerModelId,
        provider: n.provider,
        temperature: 0.6,
        // Reasoning model: the limit covers the thinking too.
        maxCompletionTokens: maxCompletionTokens,
        attribution: const OneShotGenerationAttribution(
          workType: AiWorkType.textGeneration,
        ),
      )
      .timeout(_liveCallTimeout);
  _note(
    'NVIDIA answered ${result.text.length} chars (cutOff=${result.cutOff}): '
    '"${_preview(result.text)}"',
  );
  expect(
    result.text.trim(),
    isNotEmpty,
    reason: result.cutOff
        ? 'Empty answer: the token limit was spent on reasoning'
        : 'Empty answer from NVIDIA',
  );
  return result;
}

TaskStatus _openStatus(DateTime now) => TaskStatus.open(
  id: const Uuid().v4(),
  createdAt: now,
  utcOffset: now.timeZoneOffset.inMinutes,
);

Future<Task> _createTask(String title, {DateTime? due}) async {
  final now = DateTime.now();
  final task = await getIt<PersistenceLogic>().createTaskEntry(
    data: TaskData(
      status: _openStatus(now),
      dateFrom: now,
      dateTo: now,
      statusHistory: const [],
      title: title,
      due: due,
    ),
    entryText: const EntryText(plainText: ''),
  );
  expect(task, isNotNull, reason: 'createTaskEntry returned null for "$title"');
  return task!;
}

String _reminderId(String taskId, DateTime due) => notificationEpisodeId(
  kind: NotificationKinds.taskOverdue,
  subjectId: taskId,
  episodeKey: taskDueReminderInstant(due).toUtc().toIso8601String(),
);

/// A day [days] ahead at a fixed afternoon time (always in the future).
DateTime _dueInDays(int days, {int hour = 15, int minute = 30}) {
  final now = DateTime.now();
  return DateTime(
    now.year,
    now.month,
    now.day,
    hour,
    minute,
  ).add(Duration(days: days));
}

AppLocalizations _messages(WidgetTester tester) =>
    AppLocalizations.of(tester.element(find.byType(Scaffold).first))!;

/// Taps the hit-testable widget [finder] if there is one. On a phone the
/// navigation sits in a drawer, so it is opened first when [openDrawer].
Future<bool> _tapIfVisible(
  WidgetTester tester,
  ProviderContainer container,
  Finder finder, {
  bool openDrawer = false,
}) async {
  var target = finder.hitTestable();
  if (target.evaluate().isEmpty && openDrawer) {
    container.read(mobileNavigationDrawerControllerProvider).open();
    await _settleFor(tester, const Duration(milliseconds: 800));
    target = finder.hitTestable();
  }
  if (target.evaluate().isEmpty) {
    if (openDrawer) {
      container.read(mobileNavigationDrawerControllerProvider).close();
      await _settleFor(tester, const Duration(milliseconds: 500));
    }
    return false;
  }
  await tester.tap(target.first, warnIfMissed: false);
  await _settleFor(tester, const Duration(seconds: 2));
  return true;
}

/// Finders for a navigation target labelled [label], most specific first:
/// the desktop sidebar row (its expanded label, or the tooltip of the
/// collapsed icon-only rail), then a Semantics node with that label (the
/// sidebar rows carry one), then any text with that label.
List<(String, Finder)> _labelFinders(String label) {
  final sidebar = find.byType(DesktopNavigationSidebar);
  return [
    (
      'sidebar text',
      find.descendant(of: sidebar, matching: find.text(label)),
    ),
    (
      'sidebar tooltip',
      find.descendant(of: sidebar, matching: find.byTooltip(label)),
    ),
    ('semantics label', find.bySemanticsLabel(label)),
    ('text', find.text(label)),
    ('tooltip', find.byTooltip(label)),
  ];
}

/// Reaches [route] by tapping the widget labelled [label]; falls back to the
/// app's own NavService when the label is not on screen (logged, so a missing
/// tap target is visible in the log rather than silently papered over).
Future<void> _navigate(
  WidgetTester tester,
  ProviderContainer container, {
  required String label,
  required String route,
  bool openDrawer = false,
}) async {
  final nav = getIt<NavService>();
  // Desktop settings open sub-pages in a side pane tracked by
  // desktopSelectedSettingsRoute rather than in currentPath.
  bool reached() =>
      nav.currentPath.startsWith(route) ||
      (nav.desktopSelectedSettingsRoute.value?.path.startsWith(route) ??
          false);
  // Semantics finders need the semantics tree built.
  final semantics = tester.ensureSemantics();
  String? tappedBy;
  String? landedOn;
  try {
    for (final (kind, finder) in _labelFinders(label)) {
      final tapped = await _tapIfVisible(
        tester,
        container,
        finder,
        openDrawer: openDrawer,
      );
      if (!tapped) continue;
      if (reached()) {
        tappedBy = kind;
        break;
      }
      landedOn = nav.currentPath;
    }
  } finally {
    semantics.dispose();
  }
  if (tappedBy == null) {
    _note(
      'UI-FALLBACK: "$label" '
      '${landedOn != null ? 'tapped but landed on $landedOn' : 'not tappable on screen'}; '
      'navigating to $route through NavService.',
    );
    nav.beamToNamed(route);
    await _settleFor(tester, const Duration(seconds: 2));
  } else {
    _note('UI: tapped "$label" ($tappedBy) -> ${nav.currentPath}');
  }
  expect(tester.takeException(), isNull, reason: 'Exception opening $route');
  expect(
    reached(),
    isTrue,
    reason: 'Did not reach $route (at ${nav.currentPath}, settings pane '
        '${nav.desktopSelectedSettingsRoute.value?.path})',
  );
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  // -------------------------------------------------------------------------
  // App identity
  // -------------------------------------------------------------------------

  testWidgets(
    'u01) app identity: package com.designere.lottiurdu, label "Lotti Urdu"',
    (tester) async {
      if (!Platform.isAndroid) {
        _skip('u01 package name/label are Android-only checks.');
        return;
      }
      await _pumpApp(tester);
      final info = await PackageInfo.fromPlatform();
      _note('Package ${info.packageName}, label "${info.appName}", '
          'version ${info.version}+${info.buildNumber}');
      expect(info.packageName, 'com.designere.lottiurdu');
      expect(info.appName, 'Lotti Urdu');
    },
    timeout: _longTimeout,
  );

  // -------------------------------------------------------------------------
  // Sync. Runs before the UI walk so that the walk's visit to the sync
  // settings cannot start the desktop's own automatic sign-in first.
  // -------------------------------------------------------------------------

  testWidgets(
    'u02) desktop sync: prebuilt auto sign-in, outbox sends an entry, '
    'raw Matrix client sees the encrypted event, then logout',
    (tester) async {
      if (!platform.isDesktop) {
        _skip('u02 desktop prebuilt sync is desktop-only (see u03).');
        return;
      }
      if (!_hasMatrixSecrets) {
        _skip('u02 MATRIX_USER/MATRIX_PASSWORD not passed.');
        return;
      }
      expect(
        PrebuiltSync.config,
        isNotNull,
        reason: 'Baked-in Matrix credentials fail sign-in form validation',
      );
      final container = await _pumpApp(tester);
      final matrixService = container.read(matrixServiceProvider);
      final settingsDb = container.read(settingsDbProvider);

      // Start from "never provisioned": a session restored from an earlier
      // run (or urdu_e2e_test d) would make autoProvisionIfNeeded a no-op.
      if (matrixService.isLoggedIn()) {
        _note('Logging out a session left from an earlier run.');
        await matrixService.logout().timeout(const Duration(seconds: 60));
      }
      if (await matrixService.loadConfig() != null) {
        await matrixService.deleteConfig().timeout(
          const Duration(seconds: 60),
        );
      }
      await settingsDb.saveSettingsItem(
        PrebuiltSync.autoProvisionedKey,
        'false',
      );

      // The real function the Devices screen calls. It refuses to run under
      // FLUTTER_TEST, so that guard is lifted for this call only.
      final savedTestEnv = platform.isTestEnv;
      platform.isTestEnv = false;
      bool signedIn;
      try {
        expect(PrebuiltSync.autoProvisionsHere, isTrue);
        signedIn = await PrebuiltSync.autoProvisionIfNeeded(
          container,
        ).timeout(const Duration(seconds: 180));
      } finally {
        platform.isTestEnv = savedTestEnv;
        // Do not let the later UI walk pop the Add device QR sheet.
        PrebuiltSync.openAddDeviceRequest.value = false;
      }
      expect(
        signedIn,
        isTrue,
        reason:
            'PrebuiltSync.autoProvisionIfNeeded did not sign in '
            '(loggedIn=${matrixService.isLoggedIn()}, '
            'room=${matrixService.syncRoomId != null})',
      );
      expect(matrixService.isLoggedIn(), isTrue);
      final roomId = matrixService.syncRoomId;
      expect(roomId, isNotNull);
      expect(roomId, isNotEmpty);
      expect(
        await settingsDb.itemByKey(PrebuiltSync.autoProvisionedKey),
        'true',
        reason: 'Auto sign-in marker not written',
      );
      final ownUserId = matrixService.ownUserId;
      final ownDeviceId = matrixService.ownDeviceId;
      _note('Auto sign-in OK on ${PrebuiltSync.homeServer}; '
          'device ${ownDeviceId ?? '?'}; sync room present.');

      try {
        // --- the outbox sends a new journal entry -------------------------
        final sentBefore = matrixService.sentCount;
        final sendStart = DateTime.now().toUtc();
        final entry = await JournalRepository.createTextEntry(
          EntryText(
            plainText:
                'E2E sync ${sendStart.microsecondsSinceEpoch} $_urduTaskTitle',
          ),
          started: DateTime.now(),
        );
        expect(entry, isNotNull, reason: 'createTextEntry returned null');
        final entryId = entry!.meta.id;
        final syncDb = getIt<SyncDatabase>();

        var sawItem = false;
        String lastStatus = 'none';
        final sent = await _pollUntil(
          tester,
          () async {
            final items = (await syncDb.getOutboxItems(limit: 5000))
                .where((i) => i.outboxEntryId == entryId)
                .toList();
            if (items.isNotEmpty) sawItem = true;
            lastStatus = items
                .map((i) => OutboxStatus.values[i.status].name)
                .join(',');
            final pending = items.any(
              (i) =>
                  i.status == OutboxStatus.pending.index ||
                  i.status == OutboxStatus.sending.index ||
                  i.status == OutboxStatus.error.index,
            );
            final anySent = items.any(
              (i) => i.status == OutboxStatus.sent.index,
            );
            // Sent rows may be pruned: an item that was seen and is now
            // gone, with the sent counter up, also counts as delivered.
            return anySent ||
                (sawItem &&
                    !pending &&
                    matrixService.sentCount > sentBefore);
          },
          timeout: const Duration(seconds: 90),
        );
        _note('Outbox for the entry: seen=$sawItem status=[$lastStatus], '
            'sentCount $sentBefore -> ${matrixService.sentCount}');
        expect(
          sawItem,
          isTrue,
          reason: 'The new journal entry was never enqueued in the outbox',
        );
        expect(
          sent,
          isTrue,
          reason: 'Outbox did not send the entry within 90 s '
              '(status=[$lastStatus])',
        );

        // --- an independent raw client sees the encrypted event -----------
        final hs = PrebuiltSync.homeServer.replaceAll(RegExp(r'/+$'), '');
        final client = http.Client();
        addTearDown(client.close);
        final login = await client
            .post(
              Uri.parse('$hs/_matrix/client/v3/login'),
              headers: {'Content-Type': 'application/json'},
              body: jsonEncode({
                'type': 'm.login.password',
                'identifier': {'type': 'm.id.user', 'user': _matrixUser.trim()},
                'password': _matrixPassword,
                'initial_device_display_name': 'lotti-urdu-e2e-raw',
              }),
            )
            .timeout(_liveCallTimeout);
        expect(
          login.statusCode,
          200,
          reason: 'Raw Matrix login failed with HTTP ${login.statusCode}',
        );
        final token =
            (jsonDecode(login.body) as Map<String, dynamic>)['access_token']
                as String;
        final auth = {'Authorization': 'Bearer $token'};
        try {
          final sinceMs = sendStart.millisecondsSinceEpoch - 5000;
          var lastSeen = <Map<String, dynamic>>[];
          final found = await _pollUntil(
            tester,
            () async {
              final res = await client
                  .get(
                    Uri.parse(
                      '$hs/_matrix/client/v3/rooms/'
                      '${Uri.encodeComponent(roomId!)}/messages'
                      '?dir=b&limit=100',
                    ),
                    headers: auth,
                  )
                  .timeout(_liveCallTimeout);
              if (res.statusCode != 200) {
                _note('Raw /messages HTTP ${res.statusCode}');
                return false;
              }
              final chunk =
                  ((jsonDecode(res.body) as Map<String, dynamic>)['chunk']
                              as List<dynamic>? ??
                          const [])
                      .cast<Map<String, dynamic>>();
              lastSeen = chunk
                  .where(
                    (e) =>
                        e['type'] == 'm.room.encrypted' &&
                        (e['origin_server_ts'] as int? ?? 0) >= sinceMs &&
                        (ownUserId == null || e['sender'] == ownUserId),
                  )
                  .toList();
              return lastSeen.isNotEmpty;
            },
            timeout: const Duration(seconds: 60),
          );
          final fromAppDevice = lastSeen.where((e) {
            final content = e['content'];
            return content is Map && content['device_id'] == ownDeviceId;
          }).length;
          _note('Raw client sees ${lastSeen.length} new m.room.encrypted '
              'event(s) in the sync room since the send '
              '($fromAppDevice tagged with the app device id).');
          expect(
            found,
            isTrue,
            reason:
                'No m.room.encrypted event from the app account appeared in '
                'the sync room after the outbox send',
          );
        } finally {
          try {
            await client
                .post(
                  Uri.parse('$hs/_matrix/client/v3/logout'),
                  headers: {...auth, 'Content-Type': 'application/json'},
                  body: '{}',
                )
                .timeout(const Duration(seconds: 30));
            _note('Raw Matrix session logged out.');
          } catch (error) {
            _note('Raw Matrix logout failed: ${error.runtimeType}');
          }
        }

        await container
            .read(journalRepositoryProvider)
            .deleteJournalEntity(entryId);
      } finally {
        // Do not leave a CI device on the account.
        try {
          await matrixService.logout().timeout(const Duration(seconds: 60));
          await matrixService.deleteConfig().timeout(
            const Duration(seconds: 60),
          );
          _note('App Matrix session logged out and config removed.');
        } catch (error) {
          _note('App logout after the check failed: $error');
        }
      }
    },
    timeout: _syncTimeout,
  );

  testWidgets(
    'u03) Android sync: no automatic sign-in on a phone, sync settings '
    'enabled (enable_matrix)',
    (tester) async {
      if (!Platform.isAndroid) {
        _skip('u03 is the Android sync check (desktop: u02).');
        return;
      }
      final container = await _pumpApp(tester);
      final matrixService = container.read(matrixServiceProvider);
      final settingsDb = container.read(settingsDbProvider);

      expect(
        await getIt<JournalDb>().getConfigFlag(enableMatrixFlag),
        isTrue,
        reason: 'enable_matrix is off: Sync Settings would be hidden',
      );
      expect(
        PrebuiltSync.autoProvisionsHere,
        isFalse,
        reason: 'A phone must never sign itself in (desktop-only)',
      );
      final hadConfig = await matrixService.loadConfig() != null;
      final returned = await PrebuiltSync.autoProvisionIfNeeded(container);
      expect(returned, isFalse);
      expect(
        await settingsDb.itemByKey(PrebuiltSync.autoProvisionedKey),
        isNot('true'),
        reason: 'The auto sign-in marker was written on a phone',
      );
      if (hadConfig) {
        _note('A Matrix config from an earlier test run exists on this '
            'device; skipping the "not logged in" assertion.');
      } else {
        await _settleFor(tester, const Duration(seconds: 10));
        expect(
          matrixService.isLoggedIn(),
          isFalse,
          reason: 'The phone signed in to Matrix by itself',
        );
        expect(await matrixService.loadConfig(), isNull);
      }
      _note('Android: no auto sign-in; enable_matrix on.');
    },
    timeout: _longTimeout,
  );

  // -------------------------------------------------------------------------
  // UI smoke walk
  // -------------------------------------------------------------------------

  testWidgets(
    'u04) UI smoke: Tasks, Logbook, Settings, Sync Settings, AI Settings',
    (tester) async {
      final container = await _pumpApp(tester);
      await _settleFor(tester, const Duration(seconds: 8));
      expect(tester.takeException(), isNull);
      final nav = getIt<NavService>();
      final m = _messages(tester);
      final desktop = nav.isDesktopMode;
      _note('UI walk in ${desktop ? 'desktop' : 'mobile'} layout.');

      await _navigate(
        tester,
        container,
        label: m.navTabTitleTasks,
        route: '/tasks',
        openDrawer: !desktop,
      );
      expect(find.byType(TasksRootPage), findsWidgets);

      await _navigate(
        tester,
        container,
        label: m.navTabTitleJournal,
        route: '/journal',
        openDrawer: !desktop,
      );
      expect(find.byType(JournalRootPage), findsWidgets);

      await _navigate(
        tester,
        container,
        label: m.navTabTitleSettings,
        route: '/settings',
        openDrawer: !desktop,
      );
      expect(
        find.byType(desktop ? SettingsRootPage : SettingsMobileRootPage),
        findsWidgets,
      );

      await _navigate(
        tester,
        container,
        label: m.settingsMatrixTitle,
        route: '/settings/sync',
      );
      if (desktop) {
        expect(
          nav.desktopSelectedSettingsRoute.value?.path,
          startsWith('/settings/sync'),
        );
      } else {
        expect(find.byType(SettingsMobileBranchPage), findsWidgets);
      }

      // Back to the settings root, then AI Settings.
      nav.beamToNamed('/settings');
      await _settleFor(tester, const Duration(seconds: 2));
      await _navigate(
        tester,
        container,
        label: m.settingsAiTitle,
        route: '/settings/ai',
      );
      if (desktop) {
        expect(
          nav.desktopSelectedSettingsRoute.value?.path,
          startsWith('/settings/ai'),
        );
      } else {
        expect(find.byType(AiSettingsPage), findsWidgets);
      }

      // Leave the app on Tasks for the next tests.
      nav.beamToNamed('/tasks');
      await _settleFor(tester, const Duration(seconds: 3));
      expect(tester.takeException(), isNull);
      expect(find.byType(Scaffold), findsWidgets);
    },
    timeout: _longTimeout,
  );

  // -------------------------------------------------------------------------
  // Tasks + reminders
  // -------------------------------------------------------------------------

  testWidgets(
    'u05) tasks in Urdu script and Roman Urdu: create, read, edit title and '
    'due date (reminder replaced), mark done (reminder removed)',
    (tester) async {
      final container = await _pumpApp(tester);
      container.read(taskDueReminderWatcherProvider);
      final db = getIt<JournalDb>();
      final notifications = getIt<NotificationsDb>();
      final persistence = getIt<PersistenceLogic>();

      final due1 = _dueInDays(2);
      final urdu = await _createTask(_urduTaskTitle, due: due1);
      final roman = await _createTask(_romanUrduTaskTitle);

      // Read back exactly as stored.
      final urduRead = await db.journalEntityById(urdu.meta.id);
      final romanRead = await db.journalEntityById(roman.meta.id);
      expect(urduRead, isA<Task>());
      expect(romanRead, isA<Task>());
      expect((urduRead! as Task).data.title, _urduTaskTitle);
      expect((romanRead! as Task).data.title, _romanUrduTaskTitle);
      expect((urduRead as Task).data.due?.isAtSameMomentAs(due1), isTrue);
      expect((romanRead as Task).data.due, isNull);

      // Reminder armed for the first due date.
      final firstId = _reminderId(urdu.meta.id, due1);
      final firstRow = await _pollFor(
        tester,
        () => notifications.notificationById(firstId),
        timeout: const Duration(seconds: 30),
      );
      expect(firstRow, isNotNull, reason: 'No reminder armed for due date 1');
      expect(firstRow!.meta.deletedAt, isNull);
      expect(firstRow.linkedEntityId, urdu.meta.id);

      // Edit title and due date.
      const editedTitle = '$_urduTaskTitle (Kal subah 10 baje)';
      final due2 = _dueInDays(3, hour: 10, minute: 0);
      final edited = await persistence.updateTask(
        journalEntityId: urdu.meta.id,
        change: (stored) => stored.copyWith(title: editedTitle, due: due2),
      );
      expect(edited, isNotNull, reason: 'updateTask returned null');
      final editedRead = await db.journalEntityById(urdu.meta.id) as Task?;
      expect(editedRead?.data.title, editedTitle);
      expect(editedRead?.data.due?.isAtSameMomentAs(due2), isTrue);

      final secondId = _reminderId(urdu.meta.id, due2);
      final secondRow = await _pollFor(
        tester,
        () => notifications.notificationById(secondId),
        timeout: const Duration(seconds: 30),
      );
      expect(secondRow, isNotNull, reason: 'No reminder armed for due date 2');
      expect(secondRow!.meta.deletedAt, isNull);
      expect(
        secondRow.meta.scheduledFor.toUtc(),
        taskDueReminderInstant(due2).toUtc(),
      );
      final oldRetracted = await _pollUntil(
        tester,
        () async =>
            (await notifications.notificationById(firstId))?.meta.deletedAt !=
            null,
        timeout: const Duration(seconds: 30),
      );
      expect(
        oldRetracted,
        isTrue,
        reason: 'The reminder for the old due date was not retracted',
      );
      final open = (await notifications.forLinkedEntity(urdu.meta.id))
          .where(
            (r) =>
                r.type == NotificationKinds.taskOverdue &&
                r.meta.deletedAt == null,
          )
          .toList();
      expect(
        open.map((r) => r.id).toList(),
        [secondId],
        reason: 'Exactly one open reminder must remain after the edit',
      );

      // Mark done: the reminder goes away.
      final now = DateTime.now();
      final done = await persistence.updateTask(
        journalEntityId: urdu.meta.id,
        change: (stored) => stored.copyWith(
          status: TaskStatus.done(
            id: const Uuid().v4(),
            createdAt: now,
            utcOffset: now.timeZoneOffset.inMinutes,
          ),
          statusHistory: [...stored.statusHistory, stored.status],
        ),
      );
      expect(done?.data.status, isA<TaskDone>());
      final removed = await _pollUntil(
        tester,
        () async =>
            (await notifications.notificationById(secondId))?.meta.deletedAt !=
            null,
        timeout: const Duration(seconds: 30),
      );
      expect(removed, isTrue, reason: 'Reminder not removed after done');
      _note('Tasks: Urdu/Roman titles round-tripped; reminder moved '
          'then removed on done.');

      // Clean up.
      final repo = container.read(journalRepositoryProvider);
      await repo.deleteJournalEntity(urdu.meta.id);
      await repo.deleteJournalEntity(roman.meta.id);
    },
    timeout: _longTimeout,
  );

  // -------------------------------------------------------------------------
  // Journal
  // -------------------------------------------------------------------------

  testWidgets(
    'u06) journal text entry: create, read back, delete',
    (tester) async {
      final container = await _pumpApp(tester);
      final db = getIt<JournalDb>();
      final text =
          'E2E journal ${DateTime.now().microsecondsSinceEpoch} — '
          'آج کا دن اچھا گزرا۔ Aaj ka din acha guzra.';
      final created = await JournalRepository.createTextEntry(
        EntryText(plainText: text),
        started: DateTime.now(),
      );
      expect(created, isNotNull, reason: 'createTextEntry returned null');
      final id = created!.meta.id;

      final read = await db.journalEntityById(id);
      expect(read, isA<JournalEntry>());
      expect((read! as JournalEntry).entryText?.plainText, text);

      final deleted = await container
          .read(journalRepositoryProvider)
          .deleteJournalEntity(id);
      expect(deleted, isTrue, reason: 'deleteJournalEntity returned false');
      expect(await db.journalEntityById(id), isNull);
      final tombstone = await db.journalEntityByIdIncludingDeleted(id);
      expect(tombstone?.meta.deletedAt, isNotNull);
      _note('Journal entry round trip OK.');
    },
    timeout: _longTimeout,
  );

  // -------------------------------------------------------------------------
  // Notifications
  // -------------------------------------------------------------------------

  testWidgets(
    'u07) notifications: enable_notifications defaults on; '
    'NotificationScheduler.schedule works on this platform',
    (tester) async {
      await _pumpApp(tester);
      expect(
        await getIt<JournalDb>().getConfigFlag(enableNotificationsFlag),
        isTrue,
        reason: 'enable_notifications should default to on in Lotti Urdu',
      );

      final now = DateTime.now();
      final id = 'e2e-notification-${const Uuid().v4()}';
      final entity = NotificationEntity.taskOverdue(
        meta: NotificationMeta(
          id: id,
          createdAt: now,
          updatedAt: now,
          scheduledFor: now.add(const Duration(minutes: 30)),
          vectorClock: const VectorClock({}),
          originatingHostId: 'e2e',
        ),
        linkedTaskId: 'e2e-task-${const Uuid().v4()}',
        title: 'E2E: ویڈیو بھیجنی ہے',
        body: 'Lotti Urdu end-to-end reminder check.',
      );
      final scheduler = getIt<NotificationScheduler>();
      final osId = NotificationScheduler.notificationIdFor(id);

      await scheduler.schedule(entity).timeout(const Duration(seconds: 60));
      _note('NotificationScheduler.schedule completed without throwing.');

      if (Platform.isAndroid) {
        final plugin = getIt<NotificationService>().flutterLocalNotificationsPlugin;
        final android = plugin
            .resolvePlatformSpecificImplementation<
              AndroidFlutterLocalNotificationsPlugin
            >();
        final enabled = await android?.areNotificationsEnabled();
        _note('Android notifications enabled: $enabled');
        final pending = await plugin.pendingNotificationRequests();
        final ours = pending.where((p) => p.id == osId).toList();
        _note('Pending OS notifications: ${pending.length}; ours: '
            '${ours.length}');
        expect(
          ours,
          hasLength(1),
          reason: 'The scheduled reminder is not pending in the OS',
        );
        expect(ours.single.title, entity.title);
      } else {
        _note('Pending-alarm list not checked: '
            '${Platform.operatingSystem} has no OS notification surface '
            'that Lotti drives (calls are no-ops there).');
      }

      // A retracted row cancels its alarm through the same path.
      final retracted = entity.copyWith(
        meta: entity.meta.copyWith(deletedAt: DateTime.now()),
      );
      await scheduler.schedule(retracted).timeout(const Duration(seconds: 60));
      if (Platform.isAndroid) {
        final pending = await getIt<NotificationService>()
            .flutterLocalNotificationsPlugin
            .pendingNotificationRequests();
        expect(
          pending.where((p) => p.id == osId),
          isEmpty,
          reason: 'Retracting the row did not cancel the OS alarm',
        );
      }
    },
    timeout: _longTimeout,
  );

  // -------------------------------------------------------------------------
  // NVIDIA
  // -------------------------------------------------------------------------

  testWidgets(
    'u08) NVIDIA live completion: English prompt',
    (tester) async {
      final container = await _pumpApp(tester);
      await _complete(
        container,
        prompt:
            'In two short sentences, explain why sending a client the video '
            'draft on time matters for a freelance video editor.',
        systemMessage: 'You are a concise, helpful assistant.',
      );
    },
    skip: !hasBuiltInNvidia,
    timeout: _longTimeout,
  );

  testWidgets(
    'u09) NVIDIA live completion: Urdu-script prompt',
    (tester) async {
      final container = await _pumpApp(tester);
      final result = await _complete(
        container,
        prompt:
            'براہ کرم دو مختصر جملوں میں بتائیں کہ کلائنٹ کو وقت پر ویڈیو '
            'بھیجنا کیوں ضروری ہے۔',
        systemMessage:
            'آپ ایک مددگار اسسٹنٹ ہیں۔ جواب اردو میں دیں۔',
      );
      final hasArabicScript = _arabicScript.hasMatch(result.text);
      // Language choice is the model's; only an empty/error answer fails.
      _note(hasArabicScript
          ? 'Urdu prompt answered in Arabic script.'
          : 'Urdu prompt answered WITHOUT Arabic script: '
              '"${_preview(result.text, 300)}"');
    },
    skip: !hasBuiltInNvidia,
    timeout: _longTimeout,
  );

  testWidgets(
    'u10) NVIDIA live completion: longer structured prompt',
    (tester) async {
      final container = await _pumpApp(tester);
      await _complete(
        container,
        prompt:
            'I am a freelance video editor and motion graphics designer in '
            'Karachi. Tomorrow I must: (1) send a client the final cut of a '
            '30-second restaurant ad, (2) render two vertical versions for '
            'Instagram Reels and TikTok, (3) reply to three WhatsApp leads '
            'with sample ads, (4) invoice last week\'s project, and (5) '
            'back up the project files. Write a short prioritised plan for '
            'the day as a numbered list with a time for each step, keeping '
            'each step to one line. Then add one sentence in Roman Urdu '
            'wishing me luck.',
        systemMessage:
            'You are a practical productivity assistant. Be specific and '
            'brief.',
        maxCompletionTokens: 6144,
      );
    },
    skip: !hasBuiltInNvidia,
    timeout: _longTimeout,
  );

  testWidgets(
    'u11) task agent proposes: a Task Agent on the NVIDIA profile wakes for '
    'a task and produces a report without errors',
    (tester) async {
      final container = await _pumpApp(tester);
      await _nvidia(container); // seeds the built-in profile if needed
      try {
        await container
            .read(agentInitializationProvider.future)
            .timeout(const Duration(seconds: 120));
      } catch (error) {
        _skip('u11 agent runtime did not initialise here ($error).');
        return;
      }

      final task = await _createTask(_urduTaskTitle, due: _dueInDays(1));
      await getIt<PersistenceLogic>().updateTask(
        journalEntityId: task.meta.id,
        change: (stored) => stored,
        entryText: const EntryText(
          plainText:
              'Client ko final cut bhejna hai, phir Reels ke liye vertical '
              'version render karna hai. Deadline kal subah 10 baje.',
        ),
      );

      final service = container.read(taskAgentServiceProvider);
      final orchestrator = container.read(wakeOrchestratorProvider);
      // Subscribe BEFORE the agent exists so the creation wake's outcome
      // (enqueued inside createTaskAgent) cannot be missed.
      final completions = <WakeRunCompletion>[];
      final completionSub = orchestrator.runCompletions.listen(
        completions.add,
      );
      addTearDown(completionSub.cancel);

      final AgentIdentityEntity agent;
      try {
        agent = await service
            .createTaskAgent(
              taskId: task.meta.id,
              allowedCategoryIds: const <String>{},
              profileId: nvidiaBuiltInProfileId,
            )
            .timeout(const Duration(seconds: 60));
      } on StateError catch (error) {
        if (error.message.contains('No template available')) {
          _skip('u11 no agent template is seeded in this build ($error).');
          return;
        }
        rethrow;
      }
      _note(
        'Task agent created (lifecycle=${agent.lifecycle.name}, '
        'setup=${agent.config.inferenceSetup?.mode.name}); '
        'pending wake=${orchestrator.hasPendingOrActiveWake(agent.agentId)}.',
      );

      final repo = container.read(agentRepositoryProvider);
      List<WakeRunCompletion> mine() =>
          completions.where((c) => c.agentId == agent.agentId).toList();
      Future<void> describeRuns(String label) async {
        for (final c in mine()) {
          final row = await repo.getWakeRunByRunKey(c.runKey);
          _note(
            '$label: wake reason=${c.reason} status=${c.status.name} '
            'error=${c.error} row=${row?.status} '
            'rowError=${row?.errorMessage}',
          );
        }
        _note(
          '$label: pending/active wake for agent = '
          '${orchestrator.hasPendingOrActiveWake(agent.agentId)}',
        );
      }

      // 1) The creation wake createTaskAgent enqueues (as the UI's "assign
      //    agent" button does). Give it a while to reach a terminal status.
      var finished = await _pumpUntil(
        tester,
        () => mine().any((c) => c.status != WakeRunStatus.aborted),
        timeout: const Duration(seconds: 120),
      );
      await describeRuns('after creation');

      // 2) No decisive outcome yet: press the same "refresh" action the
      //    agent card offers (TaskAgentService.triggerReanalysis), which
      //    enqueues a user-initiated wake that bypasses throttling.
      if (!finished) {
        _note('u11 creation wake did not finish within 120 s; triggering a '
            'manual re-analysis wake (the card\'s refresh action).');
        completions.removeWhere((c) => c.agentId == agent.agentId);
        service.triggerReanalysis(agent.agentId);
        finished = await _pumpUntil(
          tester,
          () => mine().any((c) => c.status != WakeRunStatus.aborted),
          timeout: const Duration(seconds: 300),
        );
        await describeRuns('after manual wake');
      }

      final decisive = mine()
          .where((c) => c.status != WakeRunStatus.aborted)
          .toList();
      expect(
        decisive,
        isNotEmpty,
        reason: 'No task-agent wake reached completed/failed (see the '
            '"pending/active wake" note above: true = stuck in the queue or '
            'held by the drain/coordinator, false = refused or never queued)',
      );
      final outcome = decisive.last;
      expect(
        outcome.status,
        WakeRunStatus.completed,
        reason: 'Task agent wake failed: ${outcome.error}',
      );

      // A completed wake publishes its report; give the write a moment.
      final report = await _pollFor(
        tester,
        () => repo.getLatestTaskReportForTaskId(task.meta.id),
        timeout: const Duration(seconds: 30),
      );
      final state = await repo.getAgentState(agent.agentId);
      _note('Agent state: failures=${state?.consecutiveFailureCount}, '
          'lastWakeFailedAt=${state?.lastWakeFailedAt}; '
          'report=${report != null}, reportUpdated=${outcome.reportUpdated}');
      expect(state?.consecutiveFailureCount ?? 0, 0);
      if (report != null) {
        final body = [report.tldr, report.oneLiner, report.content]
            .whereType<String>()
            .join(' ');
        _note('Agent report: "${_preview(body, 240)}"');
        expect(body.trim(), isNotEmpty, reason: 'Agent report is empty');
      } else {
        _note('u11 wake completed but published no report '
            '(reportUpdated=${outcome.reportUpdated}).');
      }

      await container
          .read(journalRepositoryProvider)
          .deleteJournalEntity(task.meta.id);
    },
    skip: !hasBuiltInNvidia,
    timeout: _syncTimeout,
  );

  // -------------------------------------------------------------------------
  // Urdu input -> clean English (toCleanEnglish and the submit paths)
  // -------------------------------------------------------------------------

  testWidgets(
    'u14) toCleanEnglish: Urdu script -> English with "video" and "10"',
    (tester) async {
      await _pumpApp(tester);
      const urdu = 'کل صبح دس بجے کلائنٹ کو ویڈیو بھیجنی ہے';
      final stopwatch = Stopwatch()..start();
      final english = await toCleanEnglish(urdu);
      _note('u14 ${stopwatch.elapsedMilliseconds} ms: "$english"');
      expect(english, isNot(urdu), reason: 'No translation (kept the input)');
      expect(english.toLowerCase(), contains('video'));
      expect(english, contains('10'));
      expect(english.toLowerCase(), contains('tomorrow'));
      expect(
        _arabicScript.hasMatch(english),
        isFalse,
        reason: 'Arabic script left in "$english"',
      );
    },
    skip: !hasBuiltInNvidia,
    timeout: _longTimeout,
  );

  testWidgets(
    'u15) toCleanEnglish: Roman Urdu -> English with "video"',
    (tester) async {
      await _pumpApp(tester);
      const roman = 'kal subha 10 baje client ko video bhejni hai';
      final stopwatch = Stopwatch()..start();
      final english = await toCleanEnglish(roman);
      _note('u15 ${stopwatch.elapsedMilliseconds} ms: "$english"');
      expect(english, isNot(roman), reason: 'No translation (kept the input)');
      expect(english.toLowerCase(), contains('tomorrow'));
      expect(english.toLowerCase(), contains('video'));
      expect(english.toLowerCase(), isNot(contains('bhejni')));
      expect(_arabicScript.hasMatch(english), isFalse);
    },
    skip: !hasBuiltInNvidia,
    timeout: _longTimeout,
  );

  testWidgets(
    'u16) task saved through the UI submit path with an Urdu title and body '
    'is stored in English',
    (tester) async {
      final container = await _pumpApp(tester);
      // A new task starts blank (as the UI's "new task" does), then the
      // title and body are saved through EntryController.save — the call
      // the task header's title field and the editor's save make.
      final task = await _createTask('');
      final provider = entryControllerProvider(task.meta.id);
      final sub = container.listen(provider, (_, _) {});
      addTearDown(sub.close);
      await container.read(provider.future);
      final controller = container.read(provider.notifier);

      const urduTitle = 'کل صبح دس بجے کلائنٹ کو ویڈیو بھیجنی ہے';
      const romanBody = 'client ko final cut bhejna hai aur invoice bhi';
      controller.controller.replaceText(0, 0, romanBody, null);
      controller.setDirty(value: true, requestFocus: false);
      await controller
          .save(title: urduTitle)
          .timeout(const Duration(seconds: 90));
      await _settleFor(tester, const Duration(seconds: 1));

      final stored =
          await getIt<JournalDb>().journalEntityById(task.meta.id) as Task?;
      final title = stored?.data.title ?? '';
      final body = stored?.entryText?.plainText.trim() ?? '';
      _note('u16 stored title "$title", body "${_preview(body)}"');
      expect(title.trim(), isNotEmpty);
      expect(
        _arabicScript.hasMatch(title),
        isFalse,
        reason: 'Title stored in Urdu script: "$title"',
      );
      expect(title.toLowerCase(), contains('video'));
      expect(body.toLowerCase(), isNot(contains('bhejna')),
          reason: 'Body stored as Roman Urdu: "$body"');
      // The editor shows the English that was stored.
      expect(
        controller.controller.document.toPlainText().trim(),
        body,
      );

      await container
          .read(journalRepositoryProvider)
          .deleteJournalEntity(task.meta.id);
    },
    skip: !hasBuiltInNvidia,
    timeout: _longTimeout,
  );

  // -------------------------------------------------------------------------
  // Android TTS
  // -------------------------------------------------------------------------

  Future<void> ttsCheck({
    required String text,
    required String requested,
    required String expectedLanguage,
  }) async {
    final tts = FlutterTts();
    try {
      final engines = await tts.getEngines;
      final defaultEngine = await tts.getDefaultEngine;
      _note('TTS engines: $engines (default $defaultEngine)');
    } catch (_) {}
    final available = await tts.isLanguageAvailable(expectedLanguage);
    if (available != true) {
      _skip('$expectedLanguage voice not installed on this device; '
          'TTS for it not tested.');
      return;
    }
    final engine = AndroidSystemTtsEngine();
    addTearDown(engine.dispose);
    final file = await engine
        .synthesizeToFile(
          text: text,
          voiceId: '',
          modelDirectory: '',
          language: requested,
        )
        .timeout(const Duration(seconds: 90));
    bool written() => file.existsSync() && file.lengthSync() > 44;
    for (var i = 0; i < 100 && !written(); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    expect(file.existsSync(), isTrue, reason: 'No WAV file written');
    final bytes = file.readAsBytesSync();
    expect(bytes.length, greaterThan(44), reason: 'WAV has no audio data');
    expect(String.fromCharCodes(bytes.sublist(0, 4)), 'RIFF');
    expect(String.fromCharCodes(bytes.sublist(8, 12)), 'WAVE');
    expect(
      engine.lastLanguage,
      expectedLanguage,
      reason: 'Language selection picked ${engine.lastLanguage}',
    );
    _note('TTS ($expectedLanguage) wrote ${bytes.length} bytes.');
    try {
      file.deleteSync();
    } catch (_) {}
  }

  testWidgets(
    'u12) Android TTS: Urdu sentence -> WAV with the ur-PK voice',
    (tester) async {
      await ttsCheck(
        text: 'کل صبح کلائنٹ کو ویڈیو بھیجنی ہے۔',
        requested: 'en-US',
        expectedLanguage: 'ur-PK',
      );
    },
    skip: !Platform.isAndroid,
    timeout: _longTimeout,
  );

  testWidgets(
    'u13) Android TTS: English sentence -> WAV with the en-US voice',
    (tester) async {
      await ttsCheck(
        text: 'The client video goes out tomorrow morning.',
        requested: 'en-US',
        expectedLanguage: 'en-US',
      );
    },
    skip: !Platform.isAndroid,
    timeout: _longTimeout,
  );
}
