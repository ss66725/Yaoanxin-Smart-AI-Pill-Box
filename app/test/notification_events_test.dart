import 'package:flutter_test/flutter_test.dart';
import 'package:medbox_app/app_state.dart';
import 'package:medbox_app/models.dart';
import 'package:medbox_app/services/reminder_notification_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _RecordingNotifications implements ReminderNotificationBackend {
  final List<EventRecord> taken = <EventRecord>[];
  final List<EventRecord> missed = <EventRecord>[];
  final List<int> environmentAlerts = <int>[];
  bool failTaken = false;

  @override
  Future<void> initialize() async {}

  @override
  Future<bool> showDueReminder(DueReminder reminder) async => true;

  @override
  Future<void> cancelReminder(int reminderId) async {}

  @override
  Future<bool> showTakenEvent(EventRecord event) async {
    if (failTaken) return false;
    taken.add(event);
    return true;
  }

  @override
  Future<bool> showMissedEvent(EventRecord event) async {
    missed.add(event);
    return true;
  }

  @override
  Future<bool> showEnvironmentAlert(
    EnvironmentStatus environment,
    int alertId,
  ) async {
    environmentAlerts.add(alertId);
    return true;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('已服用/漏服通知正文包含药名与时间', () {
    const EventRecord taken = EventRecord(
      id: 1,
      type: 'taken',
      medicineId: 3,
      medicineName: '示例药',
      createdAt: '2026-12-26T08:00:05+08:00',
    );
    expect(buildTakenEventNotificationBody(taken), contains('已服用：示例药'));
    expect(buildTakenEventNotificationBody(taken), contains('08:00'));

    const EventRecord missed = EventRecord(
      id: 2,
      type: 'missed',
      medicineId: 3,
      medicineName: '示例药',
      scheduledAt: '2026-12-26T08:00:00+08:00',
    );
    final String body = buildMissedEventNotificationBody(missed);
    expect(body, contains('示例药'));
    expect(body, contains('08:00'));
    expect(body, contains('未在计划时间'));
    expect(body, contains('\n'));
    // 药名为空时不要太难看
    const EventRecord noName = EventRecord(
      id: 3,
      type: 'missed',
      medicineId: 3,
      scheduledAt: '2026-12-26T08:00:00+08:00',
    );
    expect(buildMissedEventNotificationBody(noName), contains('未指定药品'));
  });

  test('环境异常通知正文包含越界原因，正常原因空时有兜底', () {
    const EnvironmentStatus hot = EnvironmentStatus(
      tempC: 35,
      humidityPct: 50,
      alert: true,
      reasons: <String>['温度偏高：35℃ > 30℃'],
    );
    expect(buildEnvironmentAlertNotificationBody(hot), contains('温度偏高'));
    expect(buildEnvironmentAlertNotificationBody(hot), contains('请检查药盒环境'));
    const EnvironmentStatus empty = EnvironmentStatus(alert: true);
    expect(buildEnvironmentAlertNotificationBody(empty), contains('超出设定范围'));
  });

  test('syncEnvironmentAlertNotification：新 alert id 通知一次，恢复/重复不弹', () async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    final _RecordingNotifications backend = _RecordingNotifications();
    final AppState state = AppState(notifications: backend);
    const EnvironmentStatus hot = EnvironmentStatus(
      tempC: 35,
      humidityPct: 50,
      alert: true,
      reasons: <String>['温度偏高：35℃ > 30℃'],
    );
    const List<EnvironmentAlert> alerts = <EnvironmentAlert>[
      EnvironmentAlert(id: 8, kind: 'alert', message: '温度偏高'),
      EnvironmentAlert(id: 5, kind: 'recovered', message: ''),
    ];
    await state.syncEnvironmentAlertNotification(hot, alerts);
    expect(backend.environmentAlerts, <int>[8]);
    // 持续越界 + 同一 id：每 3 秒轮询不会重复弹
    await state.syncEnvironmentAlertNotification(hot, alerts);
    expect(backend.environmentAlerts, <int>[8]);
    // 恢复正常：不弹
    const EnvironmentStatus normal = EnvironmentStatus(tempC: 25, humidityPct: 50);
    await state.syncEnvironmentAlertNotification(normal, const <EnvironmentAlert>[
      EnvironmentAlert(id: 9, kind: 'recovered', message: ''),
    ]);
    expect(backend.environmentAlerts, <int>[8]);
    // 再次越界产生新 alert id：再弹一次
    const List<EnvironmentAlert> newer = <EnvironmentAlert>[
      EnvironmentAlert(id: 11, kind: 'alert', message: '温度偏低'),
      EnvironmentAlert(id: 9, kind: 'recovered', message: ''),
    ];
    await state.syncEnvironmentAlertNotification(hot, newer);
    expect(backend.environmentAlerts, <int>[8, 11]);
    final SharedPreferences prefs = await SharedPreferences.getInstance();
    expect(prefs.getInt(AppState.notifiedEnvAlertPrefsKey), 11);
  });

  test('syncEventNotifications：只对新的 taken/missed 通知一次，reminder/opened 不发', () async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    final _RecordingNotifications backend = _RecordingNotifications();
    final AppState state = AppState(notifications: backend);
    const List<EventRecord> events = <EventRecord>[
      EventRecord(
        id: 11,
        type: 'taken',
        medicineName: '示例药',
        createdAt: '2026-12-26T08:00:05+08:00',
      ),
      EventRecord(
        id: 12,
        type: 'missed',
        medicineName: '示例药',
        scheduledAt: '2026-12-26T08:00:00+08:00',
      ),
      EventRecord(
        id: 13,
        type: 'reminder',
        medicineName: '示例药',
        scheduledAt: '2026-12-26T08:00:00+08:00',
      ),
      EventRecord(id: 14, type: 'opened'),
    ];

    await state.syncEventNotifications(events);
    expect(backend.taken.map((EventRecord e) => e.id), <int>[11]);
    expect(backend.missed.map((EventRecord e) => e.id), <int>[12]);

    // 再刷同一批：不重复弹
    await state.syncEventNotifications(events);
    expect(backend.taken.length, 1);
    expect(backend.missed.length, 1);

    // 新事件仍会弹
    final EventRecord newer = EventRecord(
      id: 15,
      type: 'taken',
      medicineName: '新药',
      createdAt: '2026-12-26T09:00:05+08:00',
    );
    await state.syncEventNotifications(<EventRecord>[newer]);
    expect(backend.taken.map((EventRecord e) => e.id), <int>[11, 15]);

    // 发送失败不记为已通知：下轮还会重试
    backend.failTaken = true;
    final EventRecord failed = EventRecord(
      id: 16,
      type: 'taken',
      medicineName: '示例药',
      createdAt: '2026-12-26T10:00:05+08:00',
    );
    await state.syncEventNotifications(<EventRecord>[failed]);
    expect(backend.taken.map((EventRecord e) => e.id), <int>[11, 15]);
    backend.failTaken = false;
    await state.syncEventNotifications(<EventRecord>[failed]);
    expect(backend.taken.map((EventRecord e) => e.id), <int>[11, 15, 16]);

    final SharedPreferences prefs = await SharedPreferences.getInstance();
    final List<String> saved = prefs.getStringList(AppState.notifiedEventPrefsKey) ?? const <String>[];
    expect(saved.toSet(), containsAll(<String>['11', '12', '15', '16']));
  });

  test('EventRecord 解析网关附带的 snapshots URL 列表', () {
    final EventRecord e = EventRecord.fromJson(<String, dynamic>{
      'id': 67,
      'user_id': 2,
      'medicine_id': 9,
      'medicine_name': '氨咖黄敏胶囊',
      'type': 'taken',
      'created_at': '2026-12-26T13:42:10+08:00',
      'snapshots': <dynamic>[
        <String, dynamic>{'url': '/api/confirm_snapshots/67/frame_0_0000ms.png', 'offset_ms': 0},
        <String, dynamic>{'url': '/api/confirm_snapshots/67/frame_1_0500ms.png', 'offset_ms': 500},
        <String, dynamic>{'url': ''},
        'bad',
      ],
    });
    expect(e.snapshotUrls, <String>[
      '/api/confirm_snapshots/67/frame_0_0000ms.png',
      '/api/confirm_snapshots/67/frame_1_0500ms.png',
    ]);

    final EventRecord old = EventRecord.fromJson(<String, dynamic>{
      'id': 1,
      'type': 'taken',
    });
    expect(old.snapshotUrls, isEmpty);
  });
}