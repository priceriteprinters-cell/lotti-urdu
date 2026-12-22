import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:lotti/classes/journal_entities.dart';
import 'package:lotti/classes/notification_entity.dart';
import 'package:lotti/classes/task.dart';
import 'package:lotti/database/database.dart';
import 'package:lotti/features/notifications/producer/notification_episode_producer.dart';
import 'package:lotti/features/notifications/repository/notification_repository.dart';
import 'package:lotti/get_it.dart';
import 'package:lotti/providers/service_providers.dart';
import 'package:lotti/providers/update_notifications_providers.dart';
import 'package:lotti/services/db_notification.dart';
import 'package:lotti/services/domain_logging.dart';

/// Local hour a due date without a time of day is reminded at.
const taskDueReminderHour = 9;

/// The local instant a task due at [due] is reminded at: the due time itself,
/// or [taskDueReminderHour] on the due day when the due date carries no time
/// of day (the date picker stores midnight).
DateTime taskDueReminderInstant(DateTime due) {
  final local = due.toLocal();
  final hasTimeOfDay =
      local.hour != 0 ||
      local.minute != 0 ||
      local.second != 0 ||
      local.millisecond != 0;
  if (hasTimeOfDay) return local;
  return DateTime(local.year, local.month, local.day, taskDueReminderHour);
}

/// Whether [task] is still waiting to be done.
bool _isOpenTask(Task task) => switch (task.data.status) {
  TaskDone() || TaskRejected() => false,
  _ => true,
};

/// Lotti Urdu: a reminder when a task is due, through the shared episode
/// choreography (ADR 0072). Reuses the existing `taskOverdue` row kind, so no
/// new synced variant is introduced; its OS alert is governed by the task
/// suggestions preference.
///
/// The episode is the reminder instant: moving the due date arms a new
/// episode and retracts the old one; finishing, rejecting or deleting the
/// task, or clearing its due date, retracts it.
class TaskDueReminderService extends NotificationEpisodeProducer<Task, DateTime> {
  TaskDueReminderService({
    required super.notificationRepository,
    required super.domainLogger,
  });

  @override
  String get kind => NotificationKinds.taskOverdue;

  @override
  String get logSubDomain => 'taskDueReminder';

  @override
  String subjectIdOf(Task subject) => subject.meta.id;

  @override
  String episodeKeyOf(DateTime derivation) =>
      derivation.toUtc().toIso8601String();

  @override
  DateTime scheduledInstantOf(DateTime derivation) => derivation;

  @override
  String? categoryOf(Task subject) => subject.meta.categoryId;

  @override
  NotificationEntity buildRow({
    required Task subject,
    required DateTime derivation,
    required NotificationMeta meta,
  }) {
    final title = subject.data.title.trim();
    return NotificationEntity.taskOverdue(
      meta: meta,
      linkedTaskId: subject.meta.id,
      title: title.isEmpty ? 'Task due' : 'Task due: $title',
      body: 'This task is due now.',
    );
  }

  /// Arms, moves or retracts [task]'s reminder to match its current state.
  Future<void> syncTask(Task task) {
    final due = task.data.due;
    if (task.meta.deletedAt != null || due == null || !_isOpenTask(task)) {
      return clearFor(task.meta.id);
    }
    return arm(subject: task, derivation: taskDueReminderInstant(due));
  }
}

/// Watches entity updates and keeps every changed task's due reminder in
/// step. Started from the app root; best-effort, never throws.
class TaskDueReminderWatcher {
  TaskDueReminderWatcher({
    required this.journalDb,
    required this.service,
    required this.updateNotifications,
    required this.domainLogger,
  });

  final JournalDb journalDb;
  final TaskDueReminderService service;
  final UpdateNotifications updateNotifications;
  final DomainLogger domainLogger;

  StreamSubscription<Set<String>>? _subscription;
  final Set<String> _pending = <String>{};
  bool _draining = false;

  void start() {
    // All origins, including agent writes (UI-only) and sync: episode ids
    // are deterministic, so two devices arming the same reminder converge.
    _subscription ??= updateNotifications.updateStream.listen((ids) {
      _pending.addAll(ids);
      unawaited(_drain());
    });
  }

  Future<void> _drain() async {
    if (_draining) return;
    _draining = true;
    try {
      while (_pending.isNotEmpty) {
        final id = _pending.first;
        _pending.remove(id);
        await _handle(id);
      }
    } finally {
      _draining = false;
    }
  }

  Future<void> _handle(String id) async {
    try {
      final entity = await journalDb.journalEntityByIdIncludingDeleted(id);
      if (entity is Task) {
        await service.syncTask(entity);
      }
    } catch (error, stackTrace) {
      domainLogger.error(
        LogDomain.notifications,
        error,
        stackTrace: stackTrace,
        subDomain: 'taskDueReminder.watch',
      );
    }
  }

  Future<void> dispose() async {
    await _subscription?.cancel();
    _subscription = null;
  }
}

/// Lotti Urdu: keeps task due-date reminders armed. Listen to it from the
/// app root to start it.
final taskDueReminderWatcherProvider = Provider<TaskDueReminderWatcher>((ref) {
  final watcher = TaskDueReminderWatcher(
    journalDb: ref.watch(journalDbProvider),
    service: TaskDueReminderService(
      notificationRepository: getIt<NotificationRepository>(),
      domainLogger: ref.watch(domainLoggerProvider),
    ),
    updateNotifications: ref.watch(updateNotificationsProvider),
    domainLogger: ref.watch(domainLoggerProvider),
  )..start();
  ref.onDispose(() => unawaited(watcher.dispose()));
  return watcher;
}, name: 'taskDueReminderWatcherProvider');
