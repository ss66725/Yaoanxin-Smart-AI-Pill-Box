import 'package:flutter/foundation.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:flutter_timezone/flutter_timezone.dart';
import 'package:timezone/data/latest.dart' as tzdata;
import 'package:timezone/timezone.dart' as tz;

import '../models.dart';

/// 本地提醒通知后端接口。
///
/// 真实实现是 [LocalReminderNotificationBackend]（flutter_local_notifications）；
/// 测试/降级使用 [NoopReminderNotificationBackend] 或注入的假实现，不触碰系统通知。
abstract class ReminderNotificationBackend {
  /// 初始化通知渠道，并在 Android 13+ 请求通知权限。实现须自行捕获异常，
  /// 失败不能阻断 App。
  Future<void> initialize();

  /// 为新出现的 pending 提醒发一条本地通知。
  /// 返回 true 表示已交给系统（调用方据此记为“已通知”）；失败返回 false。
  Future<bool> showDueReminder(DueReminder reminder);

  /// 用户确认提醒后取消对应系统通知（不改变服药记录）。
  Future<void> cancelReminder(int reminderId);

  /// 新出现的「已服用」事件弹一条本地通知。默认空实现（旧测试假实现无需改动）。
  Future<bool> showTakenEvent(EventRecord event) async => false;

  /// 新出现的「漏服」事件弹一条本地通知。默认空实现。
  Future<bool> showMissedEvent(EventRecord event) async => false;

  /// 温湿度超出设定范围（environment.alert=true）时弹一条本地通知。默认空实现。
  Future<bool> showEnvironmentAlert(EnvironmentStatus environment, int alertId) async => false;
}

/// 可选能力：把每日用药计划注册为 **Android 系统定时闹钟**（`zonedSchedule`）。
///
/// 与 `showDueReminder`（App 运行时轮询到点后立即显示）不同，这里交给系统的
/// AlarmManager 每天重复触发，因此 App 被切后台、熄屏、甚至进程被回收后仍能响
/// （用户强行停止 App / 撤销闹钟权限 / 厂商省电限制除外）。
///
/// 作为独立可选接口，旧测试里的 `ReminderNotificationBackend` 假实现无需改动。
abstract class ScheduledDoseNotificationBackend {
  /// 用 [reminders] 整体替换系统里已安排的每日提醒；返回实际成功的 key。
  Future<ScheduledReminderSyncResult> syncScheduledDoseReminders(
    List<ScheduledDoseReminder> reminders,
  );

  /// 请求通知权限与精确闹钟权限（已被系统允许时不会弹窗）。返回精确闹钟是否可用。
  Future<bool> requestBackgroundReminderPermissions();
}

/// 后台系统提醒安排结果。
class ScheduledReminderSyncResult {
  const ScheduledReminderSyncResult({
    this.dueKeys = const <String>{},
    this.followUpKeys = const <String>{},
    this.exactAlarmAllowed = true,
  });

  /// 成功安排每日到点提醒的 `medicineId|HH:MM`。
  final Set<String> dueKeys;

  /// 成功安排“到点后宽限期仍未确认 → 漏服自查”的 `medicineId|HH:MM`。
  final Set<String> followUpKeys;

  /// Android 精确闹钟是否可用（false 时降级为系统不精确闹钟，可能延迟）。
  final bool exactAlarmAllowed;
}

/// 一条交给 Android 系统闹钟的每日提醒计划。
class ScheduledDoseReminder {
  const ScheduledDoseReminder({
    required this.dailyId,
    required this.followUpId,
    required this.medicineId,
    required this.medicineName,
    required this.usage,
    required this.time,
    required this.missedGraceSeconds,
  });

  final int dailyId;
  final int followUpId;
  final int medicineId;
  final String medicineName;
  final String usage;

  /// 计划时间 HH:MM（24 小时制）。
  final String time;
  final int missedGraceSeconds;

  /// 与网关 `due_reminders` / `events` 对齐用的 key：`medicineId|HH:MM`。
  String get key => '$medicineId|$time';

  String get dailyTitle => kDueReminderNotificationTitle;

  String get dailyBody {
    final String n = medicineName.trim().isEmpty ? '药品 #$medicineId' : medicineName.trim();
    final String u = usage.trim();
    return '$n · 计划 $time\n${u.isEmpty ? '请按医嘱服药' : u}';
  }

  String get followUpTitle => kMissedFollowUpNotificationTitle;

  String get followUpBody {
    final String n = medicineName.trim().isEmpty ? '药品 #$medicineId' : medicineName.trim();
    return '若还未服用 $n（计划 $time），请尽快处理；如已服用请打开 App 确认。';
  }
}

const String kMissedFollowUpNotificationTitle = '漏服提醒 · 药安心';

/// 后台定时提醒使用独立的高优先级渠道（App 关闭时由系统闹钟触发）。
const String kScheduledDoseChannelId = 'scheduled_medication_alarms';
const String kScheduledDoseChannelName = '后台定时用药提醒';
const String kScheduledDoseChannelDescription =
    'Android 系统定时触发的到点用药提醒与漏服自查提醒（App 关闭或熄屏时也会响）';

/// 系统定时提醒 ID 区间：避开普通到点提醒（小整数）、事件（500000+/600000+）、环境（700000+）。
const int kScheduledDueIdBase = 10000000;
const int kScheduledMissedIdBase = 20000000;
const int kScheduledIdCeiling = 30000000;

bool _timeZoneDatabaseReady = false;

/// 手机当前偏移对应的合法 IANA 时区名（仅当系统时区名不可用时兜底）。
/// 注意：Android 插件会对这个字符串调用 Java `ZoneId.of()`，**必须是真实 IANA 名**
/// （如 `Asia/Shanghai` / `Etc/GMT-8`），不能自造 `device-local` 这样的名字。
String _ianaZoneForOffset(Duration offset) {
  final int minutes = offset.inMinutes;
  if (minutes == 0) return 'UTC';
  if (minutes % 60 == 0) {
    final int hours = minutes ~/ 60;
    // IANA Etc/GMT 的符号与 UTC 偏移相反：UTC+8 → Etc/GMT-8。
    return 'Etc/GMT${hours > 0 ? '-' : '+'}${hours.abs()}';
  }
  const Map<int, String> halfHourZones = <int, String>{
    330: 'Asia/Kolkata',
    345: 'Asia/Kathmandu',
    570: 'Australia/Darwin',
    270: 'Asia/Kabul',
    210: 'Asia/Tehran',
    -210: 'America/St_Johns',
  };
  return halfHourZones[minutes] ?? 'Asia/Shanghai';
}

/// 用设备真实的 IANA 时区初始化 `timezone` 本地位置。
///
/// 必须使用 Android 能识别的合法 ZoneId（`Asia/Shanghai` 等）；此前自造
/// `device-local` 会让插件 Java 侧 `ZoneId.of()` 抛异常，导致 `zonedSchedule`
/// 系统闹钟全部安排失败。flutter_timezone 取不到时按当前 UTC 偏移映射合法 IANA 名兜底。
Future<void> configureNotificationLocalTimezone() async {
  if (!_timeZoneDatabaseReady) {
    tzdata.initializeTimeZones();
    _timeZoneDatabaseReady = true;
  }
  String zoneName = _ianaZoneForOffset(DateTime.now().timeZoneOffset);
  try {
    final String detected =
        (await FlutterTimezone.getLocalTimezone()).identifier.trim();
    if (detected.isNotEmpty) {
      try {
        tz.getLocation(detected);
        zoneName = detected;
      } catch (_) {
        // 某些 ROM 返回 GMT+08:00 之类非 IANA 名：保留按偏移兜底。
      }
    }
  } catch (_) {
    // 测试/插件不可用：保留按偏移兜底的合法 IANA 名称。
  }
  tz.setLocalLocation(tz.getLocation(zoneName));
}

/// 下一次本地 `hour:minute`（可选加 `addSeconds` 偏移）；已过则为明天。
/// 单独抽成纯函数便于单测；[now] 仅测试注入，默认当前时间。
tz.TZDateTime nextDailyNotificationTime(
  int hour,
  int minute, {
  int addSeconds = 0,
  tz.TZDateTime? now,
}) {
  final tz.TZDateTime base = now ?? tz.TZDateTime.now(tz.local);
  tz.TZDateTime target = tz.TZDateTime(
    tz.local,
    base.year,
    base.month,
    base.day,
    hour,
    minute,
  );
  if (addSeconds > 0) target = target.add(Duration(seconds: addSeconds));
  if (!target.isAfter(base)) {
    target = target.add(const Duration(days: 1));
  }
  return target;
}

/// 根据当前用药人启用的药品构造每日系统提醒计划。
///
/// - 只安排 `active=true` 且有合法 `times` 的药品；每个药每个时间一条；
/// - 到点提醒每天重复；
/// - `missedGraceSeconds > 0` 时，再安排一条 `time + grace` 的“漏服自查”每日提醒；
/// - 通知 ID 由 `medicineId * 100 + timeIndex` 决定，编辑保存后会整体取消重排。
List<ScheduledDoseReminder> buildScheduledDoseReminders(
  List<Medicine> medicines, {
  required int missedGraceSeconds,
}) {
  final List<ScheduledDoseReminder> list = <ScheduledDoseReminder>[];
  for (final Medicine med in medicines) {
    if (!med.active) continue;
    final List<String> times = med.times
        .map((String t) => t.trim())
        .where((String t) => RegExp(r'^([01]\d|2[0-3]):[0-5]\d$').hasMatch(t))
        .toSet()
        .toList()
      ..sort();
    if (times.isEmpty) continue;
    for (int i = 0; i < times.length; i++) {
      final int offset = (med.id % 100000) * 100 + i;
      list.add(
        ScheduledDoseReminder(
          dailyId: kScheduledDueIdBase + offset,
          followUpId: kScheduledMissedIdBase + offset,
          medicineId: med.id,
          medicineName: med.name,
          usage: med.usage,
          time: times[i],
          missedGraceSeconds: missedGraceSeconds < 0
              ? 0
              : missedGraceSeconds,
        ),
      );
    }
  }
  return list;
}

/// 空实现：测试默认使用，不做任何平台调用。
class NoopReminderNotificationBackend implements ReminderNotificationBackend {
  const NoopReminderNotificationBackend();

  @override
  Future<void> initialize() async {}

  @override
  Future<bool> showDueReminder(DueReminder reminder) async => false;

  @override
  Future<void> cancelReminder(int reminderId) async {}

  @override
  Future<bool> showTakenEvent(EventRecord event) async => false;

  @override
  Future<bool> showMissedEvent(EventRecord event) async => false;

  @override
  Future<bool> showEnvironmentAlert(EnvironmentStatus environment, int alertId) async => false;
}

/// 本地通知标题（不是远程推送）。
const String kDueReminderNotificationTitle = '该吃药了 · 药安心';

const String kDueReminderChannelId = 'due_medication_reminders';
const String kDueReminderChannelName = '用药提醒';
const String kDueReminderChannelDescription = '来自局域网网关的到点用药提醒（App 打开或刷新时检查）';

/// 通知小图标：android/app/src/main/res/drawable/ic_stat_medication.xml。
const String kDueReminderNotificationIcon = 'ic_stat_medication';

/// 服药动态（按下药盒按钮后的“已服用” / 超时“漏服”）本地通知渠道。
const String kMedicationUpdateChannelId = 'medication_updates';
const String kMedicationUpdateChannelName = '服药动态';
const String kMedicationUpdateChannelDescription = '按下药盒确认按钮后的已服用通知，以及到点未确认的漏服提醒（App 打开时检查）';

/// 事件里的药名快照；为空时给出兜底文案。
String eventDisplayName(EventRecord event) {
  final String name = (event.medicineName ?? '').trim();
  return name.isEmpty ? '未指定药品' : name;
}

/// 事件时间（HH:mm）；优先计划时间，其次记录时间。
String eventNotificationTime(EventRecord event) {
  final String raw = (event.scheduledAt ?? event.createdAt ?? '').trim();
  if (raw.isEmpty) return '';
  final DateTime? parsed = DateTime.tryParse(raw)?.toLocal();
  if (parsed == null) return '';
  final String hh = parsed.hour.toString().padLeft(2, '0');
  final String mm = parsed.minute.toString().padLeft(2, '0');
  return '$hh:$mm';
}

/// “已服用”通知正文。
String buildTakenEventNotificationBody(EventRecord event) {
  final String time = eventNotificationTime(event);
  final String name = eventDisplayName(event);
  return time.isEmpty ? '已服用：$name' : '已服用：$name · $time';
}

/// “漏服”通知正文。
String buildMissedEventNotificationBody(EventRecord event) {
  final String time = eventNotificationTime(event);
  final String name = eventDisplayName(event);
  if (time.isEmpty) return '$name 未按时服药。如已服用请打开 App 补记。';
  return '$name 未在计划时间 $time 确认服药。\n如已服用请打开 App 补记。';
}

/// 环境异常告警通知渠道（温湿度越界）。
const String kEnvironmentAlertChannelId = 'environment_alerts';
const String kEnvironmentAlertChannelName = '环境告警';
const String kEnvironmentAlertChannelDescription = '药盒温湿度超出设定范围时的本地告警（App 打开时检查）';

/// 环境告警通知正文：优先用网关给出的越界原因。
String buildEnvironmentAlertNotificationBody(EnvironmentStatus environment) {
  final List<String> reasons = environment.reasons
      .map((String e) => e.trim())
      .where((String e) => e.isNotEmpty)
      .toList(growable: false);
  if (reasons.isEmpty) return '药盒温湿度超出设定范围，请检查药盒环境。';
  return '${reasons.join('；')}。请检查药盒环境。';
}

/// 通知正文：药品名 + 计划时间 + 网关提醒文本。
String buildDueReminderNotificationBody(DueReminder reminder) {
  final String name = reminder.displayName;
  final String time = reminder.timeLabel;
  final String text = reminder.text.trim();
  final List<String> lines = <String>[
    time.isEmpty ? name : '$name · 计划 $time',
    if (text.isNotEmpty) text,
  ];
  return lines.join('\n');
}

/// 基于 flutter_local_notifications 的本地通知实现（仅 Android 打包验证）。
///
/// 只负责“显示/取消通知”，是否该发、同 id 去重由 AppState 协调。
/// 所有异常都在这里吞掉并 debugPrint，避免通知插件问题影响 App 主流程。
class LocalReminderNotificationBackend
    implements ReminderNotificationBackend, ScheduledDoseNotificationBackend {
  LocalReminderNotificationBackend({FlutterLocalNotificationsPlugin? plugin})
    : _plugin = plugin ?? FlutterLocalNotificationsPlugin();

  final FlutterLocalNotificationsPlugin _plugin;
  bool _initialized = false;
  bool _exactAlarmAllowed = true;

  @override
  Future<void> initialize() async {
    try {
      final bool? ready = await _plugin.initialize(
        settings: const InitializationSettings(
          android: AndroidInitializationSettings(kDueReminderNotificationIcon),
        ),
      );
      _initialized = ready ?? false;
      if (!_initialized) return;
      final AndroidFlutterLocalNotificationsPlugin? android = _plugin
          .resolvePlatformSpecificImplementation<
            AndroidFlutterLocalNotificationsPlugin
          >();
      // 预先建好渠道（show 时也会创建；后台系统提醒首次触发时渠道已存在更稳）。
      if (android != null) {
        await android.createNotificationChannel(
          const AndroidNotificationChannel(
            kScheduledDoseChannelId,
            kScheduledDoseChannelName,
            description: kScheduledDoseChannelDescription,
            importance: Importance.max,
            playSound: true,
            enableVibration: true,
          ),
        );
        await android.createNotificationChannel(
          const AndroidNotificationChannel(
            kDueReminderChannelId,
            kDueReminderChannelName,
            description: kDueReminderChannelDescription,
            importance: Importance.high,
          ),
        );
        await android.createNotificationChannel(
          const AndroidNotificationChannel(
            kMedicationUpdateChannelId,
            kMedicationUpdateChannelName,
            description: kMedicationUpdateChannelDescription,
            importance: Importance.high,
          ),
        );
        await android.createNotificationChannel(
          const AndroidNotificationChannel(
            kEnvironmentAlertChannelId,
            kEnvironmentAlertChannelName,
            description: kEnvironmentAlertChannelDescription,
            importance: Importance.max,
          ),
        );
      }
      // Android 13（API 33）起需要运行时权限；旧版本是 no-op。
      // 用户拒绝/系统异常都不抛出，App 仍可正常使用。
      await android?.requestNotificationsPermission();
      _exactAlarmAllowed =
          (await android?.canScheduleExactNotifications()) ?? true;
    } catch (e) {
      _initialized = false;
      debugPrint('本地通知初始化失败（不影响 App 其他功能）：$e');
    }
  }

  @override
  Future<bool> showDueReminder(DueReminder reminder) async {
    if (!_initialized || reminder.id <= 0) return false;
    try {
      await _plugin.show(
        id: reminder.id,
        title: kDueReminderNotificationTitle,
        body: buildDueReminderNotificationBody(reminder),
        notificationDetails: const NotificationDetails(
          android: AndroidNotificationDetails(
            kDueReminderChannelId,
            kDueReminderChannelName,
            channelDescription: kDueReminderChannelDescription,
            icon: kDueReminderNotificationIcon,
            importance: Importance.high,
            priority: Priority.high,
            category: AndroidNotificationCategory.reminder,
          ),
        ),
        payload: 'due_reminder:${reminder.id}',
      );
      return true;
    } catch (e) {
      debugPrint('本地通知发送失败（不影响 App 其他功能）：$e');
      return false;
    }
  }

  @override
  Future<void> cancelReminder(int reminderId) async {
    if (!_initialized || reminderId <= 0) return;
    try {
      await _plugin.cancel(id: reminderId);
    } catch (e) {
      debugPrint('本地通知取消失败（不影响 App 其他功能）：$e');
    }
  }

  Future<bool> _showMedicationUpdate(
    EventRecord event, {
    required int id,
    required String title,
    required String body,
    required String payload,
  }) async {
    if (!_initialized || event.id <= 0) return false;
    try {
      await _plugin.show(
        id: id,
        title: title,
        body: body,
        notificationDetails: const NotificationDetails(
          android: AndroidNotificationDetails(
            kMedicationUpdateChannelId,
            kMedicationUpdateChannelName,
            channelDescription: kMedicationUpdateChannelDescription,
            icon: kDueReminderNotificationIcon,
            importance: Importance.high,
            priority: Priority.high,
            category: AndroidNotificationCategory.reminder,
          ),
        ),
        payload: payload,
      );
      return true;
    } catch (e) {
      debugPrint('服药动态本地通知发送失败（不影响 App 其他功能）：$e');
      return false;
    }
  }

  @override
  Future<bool> showTakenEvent(EventRecord event) {
    // 与 due reminder 的 id 分开编号：正数提示 id 1..N；事件用 500000+eventId。
    return _showMedicationUpdate(
      event,
      id: 500000 + event.id,
      title: '已服用 · 药安心',
      body: buildTakenEventNotificationBody(event),
      payload: 'taken_event:${event.id}',
    );
  }

  @override
  Future<bool> showMissedEvent(EventRecord event) {
    // 漏服通知用 600000+eventId，避免与已服用/到点提醒的通知 id 冲突。
    return _showMedicationUpdate(
      event,
      id: 600000 + event.id,
      title: '漏服提醒 · 药安心',
      body: buildMissedEventNotificationBody(event),
      payload: 'missed_event:${event.id}',
    );
  }

  @override
  Future<bool> showEnvironmentAlert(EnvironmentStatus environment, int alertId) async {
    if (!_initialized || alertId <= 0) return false;
    try {
      await _plugin.show(
        // 环境告警单独编号：700000+environment_alerts.id，不与提醒/已服用冲突。
        id: 700000 + alertId,
        title: '环境异常 · 药安心',
        body: buildEnvironmentAlertNotificationBody(environment),
        notificationDetails: const NotificationDetails(
          android: AndroidNotificationDetails(
            kEnvironmentAlertChannelId,
            kEnvironmentAlertChannelName,
            channelDescription: kEnvironmentAlertChannelDescription,
            icon: kDueReminderNotificationIcon,
            importance: Importance.max,
            priority: Priority.high,
            category: AndroidNotificationCategory.reminder,
          ),
        ),
        payload: 'environment_alert:$alertId',
      );
      return true;
    } catch (e) {
      debugPrint('环境告警本地通知发送失败（不影响 App 其他功能）：$e');
      return false;
    }
  }

  // ---------------------------------------------------------------------------
  // 后台系统定时提醒（App 关闭/熄屏仍由 Android AlarmManager 触发）
  // ---------------------------------------------------------------------------

  static const NotificationDetails _scheduledNotificationDetails =
      NotificationDetails(
        android: AndroidNotificationDetails(
          kScheduledDoseChannelId,
          kScheduledDoseChannelName,
          channelDescription: kScheduledDoseChannelDescription,
          icon: kDueReminderNotificationIcon,
          importance: Importance.max,
          priority: Priority.high,
          category: AndroidNotificationCategory.reminder,
          visibility: NotificationVisibility.public,
          playSound: true,
          enableVibration: true,
        ),
      );

  @override
  Future<ScheduledReminderSyncResult> syncScheduledDoseReminders(
    List<ScheduledDoseReminder> reminders,
  ) async {
    if (!_initialized) {
      return ScheduledReminderSyncResult(
        exactAlarmAllowed: _exactAlarmAllowed,
      );
    }
    try {
      await configureNotificationLocalTimezone();
      final AndroidFlutterLocalNotificationsPlugin? android = _plugin
          .resolvePlatformSpecificImplementation<
            AndroidFlutterLocalNotificationsPlugin
          >();
      _exactAlarmAllowed =
          (await android?.canScheduleExactNotifications()) ?? true;
      // 先清掉本 App 安排过的旧系统提醒，再按最新药品整体重排。
      try {
        final List<PendingNotificationRequest> pending =
            await _plugin.pendingNotificationRequests();
        for (final PendingNotificationRequest request in pending) {
          if (request.id >= kScheduledDueIdBase &&
              request.id < kScheduledIdCeiling) {
            await _plugin.cancel(id: request.id);
          }
        }
      } catch (e) {
        debugPrint('清理旧的后台系统提醒失败（继续重排）：$e');
      }
      final AndroidScheduleMode mode = _exactAlarmAllowed
          ? AndroidScheduleMode.exactAllowWhileIdle
          : AndroidScheduleMode.inexactAllowWhileIdle;
      // 如果用户关闭了本 App 的通知权限：仍把系统闹钟排好（用户之后允许权限即可生效），
      // 但不告诉 AppState“已由系统覆盖”，这样 App 在前台时仍走原有通知兜底/提示路径。
      final bool notificationsEnabled =
          (await android?.areNotificationsEnabled()) ?? true;
      final Set<String> dueKeys = <String>{};
      final Set<String> followUpKeys = <String>{};
      for (final ScheduledDoseReminder reminder in reminders) {
        final List<String> parts = reminder.time.split(':');
        if (parts.length != 2) continue;
        final int? hour = int.tryParse(parts[0]);
        final int? minute = int.tryParse(parts[1]);
        if (hour == null ||
            minute == null ||
            hour < 0 ||
            hour > 23 ||
            minute < 0 ||
            minute > 59) {
          continue;
        }
        try {
          await _plugin.zonedSchedule(
            id: reminder.dailyId,
            title: reminder.dailyTitle,
            body: reminder.dailyBody,
            scheduledDate: nextDailyNotificationTime(hour, minute),
            matchDateTimeComponents: DateTimeComponents.time,
            notificationDetails: _scheduledNotificationDetails,
            payload: 'scheduled_due:${reminder.medicineId}:${reminder.time}',
            androidScheduleMode: mode,
          );
          dueKeys.add(reminder.key);
        } catch (e) {
          debugPrint('安排每日到点系统提醒失败（${reminder.key}）：$e');
        }

        if (reminder.missedGraceSeconds > 0) {
          try {
            await _plugin.zonedSchedule(
              id: reminder.followUpId,
              title: reminder.followUpTitle,
              body: reminder.followUpBody,
              scheduledDate: nextDailyNotificationTime(
                hour,
                minute,
                addSeconds: reminder.missedGraceSeconds,
              ),
              matchDateTimeComponents: DateTimeComponents.time,
              notificationDetails: _scheduledNotificationDetails,
              payload:
                  'scheduled_missed:${reminder.medicineId}:${reminder.time}',
              androidScheduleMode: mode,
            );
            followUpKeys.add(reminder.key);
          } catch (e) {
            debugPrint('安排漏服自查系统提醒失败（${reminder.key}）：$e');
          }
        }
      }
      return ScheduledReminderSyncResult(
        dueKeys: notificationsEnabled ? dueKeys : const <String>{},
        followUpKeys: notificationsEnabled ? followUpKeys : const <String>{},
        exactAlarmAllowed: _exactAlarmAllowed,
      );
    } catch (e) {
      debugPrint('后台系统定时提醒安排失败（不影响 App）：$e');
      return const ScheduledReminderSyncResult(exactAlarmAllowed: false);
    }
  }

  @override
  Future<bool> requestBackgroundReminderPermissions() async {
    if (!_initialized) return false;
    try {
      final AndroidFlutterLocalNotificationsPlugin? android = _plugin
          .resolvePlatformSpecificImplementation<
            AndroidFlutterLocalNotificationsPlugin
          >();
      await android?.requestNotificationsPermission();
      bool allowed = (await android?.canScheduleExactNotifications()) ?? true;
      if (!allowed) {
        await android?.requestExactAlarmsPermission();
        allowed = (await android?.canScheduleExactNotifications()) ?? false;
      }
      _exactAlarmAllowed = allowed;
      return allowed;
    } catch (e) {
      debugPrint('请求后台提醒权限失败：$e');
      return false;
    }
  }
}
