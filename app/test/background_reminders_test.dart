import 'package:flutter_test/flutter_test.dart';
import 'package:medbox_app/app_state.dart';
import 'package:medbox_app/models.dart';
import 'package:medbox_app/services/reminder_notification_service.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:timezone/timezone.dart' as tz;

class _SchedulingBackend implements ReminderNotificationBackend, ScheduledDoseNotificationBackend {
  int scheduleCalls = 0;
  List<ScheduledDoseReminder> lastScheduled = <ScheduledDoseReminder>[];
  ScheduledReminderSyncResult result = const ScheduledReminderSyncResult();
  bool permissionsRequested = false;

  final List<int> dueShown = <int>[];
  final List<int> missedShown = <int>[];
  final List<int> takenShown = <int>[];

  @override
  Future<void> initialize() async {}

  @override
  Future<bool> showDueReminder(DueReminder reminder) async {
    dueShown.add(reminder.id);
    return true;
  }

  @override
  Future<void> cancelReminder(int reminderId) async {}

  @override
  Future<bool> showTakenEvent(EventRecord event) async {
    takenShown.add(event.id);
    return true;
  }

  @override
  Future<bool> showMissedEvent(EventRecord event) async {
    missedShown.add(event.id);
    return true;
  }

  @override
  Future<bool> showEnvironmentAlert(
    EnvironmentStatus environment,
    int alertId,
  ) async => true;

  @override
  Future<ScheduledReminderSyncResult> syncScheduledDoseReminders(
    List<ScheduledDoseReminder> reminders,
  ) async {
    scheduleCalls++;
    lastScheduled = List<ScheduledDoseReminder>.of(reminders);
    return result;
  }

  @override
  Future<bool> requestBackgroundReminderPermissions() async {
    permissionsRequested = true;
    return true;
  }
}

class _PlainBackend implements ReminderNotificationBackend {
  final List<int> dueShown = <int>[];

  @override
  Future<void> initialize() async {}

  @override
  Future<bool> showDueReminder(DueReminder reminder) async {
    dueShown.add(reminder.id);
    return true;
  }

  @override
  Future<void> cancelReminder(int reminderId) async {}

  @override
  Future<bool> showTakenEvent(EventRecord event) async => false;

  @override
  Future<bool> showMissedEvent(EventRecord event) async => false;

  @override
  Future<bool> showEnvironmentAlert(
    EnvironmentStatus environment,
    int alertId,
  ) async => false;
}

Medicine _med({
  int id = 1,
  String name = '降压药',
  List<String> times = const <String>['08:00'],
  bool active = true,
}) {
  return Medicine(
    id: id,
    name: name,
    spec: '5mg',
    usage: '饭后服用',
    times: times,
    active: active,
  );
}

void main() {
  test('buildScheduledDoseReminders：只安排启用且有合法时间的药，按时间升序', () {
    final List<ScheduledDoseReminder> list = buildScheduledDoseReminders(
      <Medicine>[
        _med(times: <String>['20:00', '08:00', '08:00', '25:00']),
        _med(id: 2, name: '停用药', times: <String>['09:00'], active: false),
        _med(id: 3, name: '空时间', times: <String>[]),
        _med(id: 4, name: '坏时间', times: <String>['8:00', '09:60', '']),
      ],
      missedGraceSeconds: 600,
    );
    expect(list.map((ScheduledDoseReminder r) => r.key).toList(), <String>[
      '1|08:00',
      '1|20:00',
    ]);
    expect(list.first.medicineName, '降压药');
    expect(list.first.usage, '饭后服用');
    expect(list.first.missedGraceSeconds, 600);
    expect(list.first.dailyId, greaterThanOrEqualTo(kScheduledDueIdBase));
    expect(list.first.followUpId, greaterThanOrEqualTo(kScheduledMissedIdBase));
    expect(list.first.dailyId, isNot(list.first.followUpId));
    expect(list.first.dailyBody, contains('降压药'));
    expect(list.first.dailyBody, contains('08:00'));
    expect(list.first.dailyBody, contains('饭后服用'));
    expect(list.first.followUpTitle, '漏服提醒 · 药安心');
    expect(list.first.followUpBody, contains('若还未服用'));
    expect(list.first.followUpBody, contains('08:00'));

    final List<ScheduledDoseReminder> zeroGrace =
        buildScheduledDoseReminders(<Medicine>[_med()], missedGraceSeconds: 0);
    expect(zeroGrace.single.missedGraceSeconds, 0);
    expect(buildScheduledDoseReminders(const <Medicine>[], missedGraceSeconds: 600), isEmpty);
  });

  test('合法 IANA 本机时区 + 下一次到点/漏服时间计算', () async {
    await configureNotificationLocalTimezone();
    // 不能是自造的 device-local：Android ZoneId.of 会拒绝，导致系统闹钟全部排失败。
    expect(tz.local.name, isNot('device-local'));
    expect(tz.local.name, isNotEmpty);
    expect(
      tz.TZDateTime.now(tz.local).timeZoneOffset,
      DateTime.now().timeZoneOffset,
    );
    final tz.TZDateTime now = tz.TZDateTime(tz.local, 2026, 12, 26, 8, 30);
    // 还没到 → 今天；等于/已经过 → 明天。
    expect(
      nextDailyNotificationTime(9, 0, now: now),
      tz.TZDateTime(tz.local, 2026, 12, 26, 9, 0),
    );
    expect(
      nextDailyNotificationTime(8, 0, now: now),
      tz.TZDateTime(tz.local, 2026, 12, 27, 8, 0),
    );
    expect(
      nextDailyNotificationTime(8, 30, now: now),
      tz.TZDateTime(tz.local, 2026, 12, 27, 8, 30),
    );
    // 08:30 + 10 分钟宽限 = 今天 08:40（还没到）；08:00 + 宽限 = 明天 08:10。
    expect(
      nextDailyNotificationTime(8, 30, addSeconds: 600, now: now),
      tz.TZDateTime(tz.local, 2026, 12, 26, 8, 40),
    );
    expect(
      nextDailyNotificationTime(8, 0, addSeconds: 600, now: now),
      tz.TZDateTime(tz.local, 2026, 12, 27, 8, 10),
    );
  });

  test('AppState：系统定时提醒覆盖的 due/missed 不再由前台轮询重复弹', () async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    final _SchedulingBackend backend = _SchedulingBackend()
      ..result = const ScheduledReminderSyncResult(
        dueKeys: <String>{'1|08:00'},
        followUpKeys: <String>{'1|08:00'},
        exactAlarmAllowed: true,
      );
    final AppState state = AppState(notifications: backend);
    final List<Medicine> meds = <Medicine>[_med(), _med(id: 2, name: '维生素', times: <String>['09:00'])];
    await state.syncScheduledDoseReminders(meds);
    expect(backend.scheduleCalls, 1);
    expect(backend.lastScheduled, hasLength(2));
    expect(state.scheduledDoseReminderCount, 1);
    expect(state.scheduledFollowUpReminderCount, 1);
    expect(state.exactAlarmAllowed, isTrue);

    // 同列表再次调用：签名相同不重复安排。
    await state.syncScheduledDoseReminders(meds);
    expect(backend.scheduleCalls, 1);

    // 已被系统提醒覆盖的药/时间：前台不再重复弹。
    await state.syncDueReminderNotifications(<DueReminder>[
      const DueReminder(
        id: 501,
        medicineId: 1,
        medicineName: '降压药',
        scheduledTime: '08:00',
        status: 'pending',
      ),
      const DueReminder(
        id: 502,
        medicineId: 2,
        medicineName: '维生素',
        scheduledTime: '09:00',
        status: 'pending',
      ),
    ]);
    expect(backend.dueShown, <int>[502]);

    await state.syncEventNotifications(const <EventRecord>[
      EventRecord(
        id: 11,
        type: 'missed',
        medicineId: 1,
        medicineName: '降压药',
        scheduledAt: '2026-12-26T08:00:00+08:00',
      ),
      EventRecord(
        id: 12,
        type: 'missed',
        medicineId: 2,
        medicineName: '维生素',
        scheduledAt: '2026-12-26T09:00:00+08:00',
      ),
      EventRecord(
        id: 13,
        type: 'taken',
        medicineId: 1,
        medicineName: '降压药',
        scheduledAt: '2026-12-26T08:02:00+08:00',
      ),
    ]);
    expect(backend.missedShown, <int>[12]);
    expect(backend.takenShown, <int>[13]);

    // 宽限期改了 → 重排（missedGraceSeconds 传给后端）。
    state.applyMissedGraceSeconds(120);
    await state.syncScheduledDoseReminders(meds);
    expect(backend.scheduleCalls, 2);
    expect(backend.lastScheduled.first.missedGraceSeconds, 120);

    // 改时间后后端返回空（例如权限被撤销）：不再压制前台通知，轮询兜底。
    backend
      ..result = const ScheduledReminderSyncResult()
      ..dueShown.clear();
    await state.syncScheduledDoseReminders(<Medicine>[_med(times: <String>['10:00'])]);
    expect(state.scheduledDoseReminderCount, 0);
    await state.syncDueReminderNotifications(<DueReminder>[
      const DueReminder(
        id: 503,
        medicineId: 1,
        medicineName: '降压药',
        scheduledTime: '10:00',
        status: 'pending',
      ),
    ]);
    expect(backend.dueShown, <int>[503]);

    expect(await state.requestBackgroundReminderPermissions(), isTrue);
    expect(backend.permissionsRequested, isTrue);
  });

  test('不支持系统定时的旧后端仍按原方式弹前台提醒（兼容回退）', () async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    final _PlainBackend backend = _PlainBackend();
    final AppState state = AppState(notifications: backend);
    await state.syncScheduledDoseReminders(<Medicine>[_med()]);
    expect(state.scheduledDoseReminderCount, 0);
    await state.syncDueReminderNotifications(<DueReminder>[
      const DueReminder(
        id: 601,
        medicineId: 1,
        medicineName: '降压药',
        scheduledTime: '08:00',
        status: 'pending',
      ),
    ]);
    expect(backend.dueShown, <int>[601]);
  });
}
