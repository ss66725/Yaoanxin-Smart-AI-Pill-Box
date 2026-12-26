import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:material_ui/material_ui.dart';
import 'package:medbox_app/api/api_client.dart';
import 'package:medbox_app/app_state.dart';
import 'package:medbox_app/main.dart';
import 'package:medbox_app/models.dart';
import 'package:medbox_app/services/reminder_notification_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 内存版假网关：按 API_CONTRACT.md v0.2 返回固定/可变数据，记录收到的请求。
/// 支持多用户（每个 user_id 独立的药品/回收站/事件/对话数据）、chat 失败注入与 summary 空占比。
class _FakeGateway {
  _FakeGateway() {
    _medicinesByUser[1] = <Map<String, dynamic>>[
      <String, dynamic>{
        'id': 1,
        'user_id': 1,
        'slot': 1,
        'name': '示例药',
        'spec': '100mg',
        'usage': '请按医嘱',
        'times': <String>['08:00'],
        'active': true,
        'created_at': '2026-12-23T08:00:00+08:00',
        'deleted_at': null,
      },
    ];
    _medicinesByUser[2] = <Map<String, dynamic>>[
      <String, dynamic>{
        'id': 201,
        'user_id': 2,
        'slot': 2,
        'name': '维生素C',
        'spec': '100mg',
        'usage': '每日一次',
        'times': <String>['20:00'],
        'active': true,
        'created_at': '2026-12-23T08:00:00+08:00',
        'deleted_at': null,
      },
    ];
    _eventsByUser[1] = <Map<String, dynamic>>[
      <String, dynamic>{
        'id': 1,
        'user_id': 1,
        'medicine_id': 1,
        'medicine_name': '示例药',
        'type': 'taken',
        'scheduled_at': '2026-12-23T08:00:00+08:00',
        'created_at': '2026-12-23T08:01:00+08:00',
      },
    ];
    _eventsByUser[2] = <Map<String, dynamic>>[
      <String, dynamic>{
        'id': 101,
        'user_id': 2,
        'medicine_id': 201,
        'medicine_name': '维生素C',
        'type': 'missed',
        'scheduled_at': null,
        'created_at': '2026-12-23T09:00:00+08:00',
      },
    ];
  }

  final Map<int, List<Map<String, dynamic>>> _medicinesByUser =
      <int, List<Map<String, dynamic>>>{};
  final Map<int, List<Map<String, dynamic>>> _deletedByUser =
      <int, List<Map<String, dynamic>>>{};
  final Map<int, List<Map<String, dynamic>>> _eventsByUser =
      <int, List<Map<String, dynamic>>>{};
  final Map<int, List<Map<String, dynamic>>> _chatByUser =
      <int, List<Map<String, dynamic>>>{};
  final List<Map<String, dynamic>> dueReminders = <Map<String, dynamic>>[];

  final List<Map<String, dynamic>> users = <Map<String, dynamic>>[
    <String, dynamic>{
      'id': 1,
      'name': '张三',
      'relation': '本人',
      'created_at': '2026-12-24T09:00:00+08:00',
      'updated_at': '2026-12-24T09:00:00+08:00',
    },
    <String, dynamic>{
      'id': 2,
      'name': '李四',
      'relation': '家人',
      'created_at': '2026-12-24T09:00:00+08:00',
      'updated_at': '2026-12-24T09:00:00+08:00',
    },
  ];

  /// 模拟旧版网关：/api/users 返回 404。
  bool usersUnsupported = false;
  int chatLoadFailuresRemaining = 0;
  int chatSendFailuresRemaining = 0;
  int ackFailuresRemaining = 0;
  bool summaryNullRate = false;
  Map<int, String> slotNames = <int, String>{1: '左仓', 2: '中仓', 3: '右仓'};

  int nextId = 100;
  int nextUserId = 10;
  String lid = 'closed';
  bool online = true;
  final List<String> calls = <String>[];
  final List<Map<String, dynamic>> bodies = <Map<String, dynamic>>[];
  final List<Uri> urls = <Uri>[];

  List<Map<String, dynamic>> get medicines => _medicinesByUser[1]!;
  List<Map<String, dynamic>> get deletedMedicines =>
      _deletedByUser[1] ??= <Map<String, dynamic>>[];
  List<Map<String, dynamic>> get events => _eventsByUser[1]!;
  List<Map<String, dynamic>> get chatMessages =>
      _chatByUser[1] ??= <Map<String, dynamic>>[];

  http.Response _json(Map<String, dynamic> body, [int status = 200]) {
    return http.Response(
      jsonEncode(body),
      status,
      headers: <String, String>{
        'content-type': 'application/json; charset=utf-8',
      },
    );
  }

  http.Response _notFound() =>
      _json(<String, dynamic>{'ok': false, 'error': '接口不存在'}, 404);

  Map<String, dynamic> get _device => <String, dynamic>{
    'id': 'medbox-01',
    'lid': lid,
    'online': online,
    'mode': 'mock',
    'last_seen': '2026-12-23T23:00:00+08:00',
  };

  int _userIdOf(http.Request request, Map<String, dynamic>? body) {
    final raw =
        request.url.queryParameters['user_id'] ?? body?['user_id']?.toString();
    return int.tryParse(raw ?? '') ?? 1;
  }

  Map<String, dynamic>? _findUser(int id) {
    for (final Map<String, dynamic> u in users) {
      if (u['id'] == id) return u;
    }
    return null;
  }

  Future<http.Response> handle(http.Request request) async {
    final String path = request.url.path;
    final String method = request.method;
    calls.add('$method $path');
    urls.add(request.url);

    Map<String, dynamic>? body;
    if (request.body.isNotEmpty && method != 'GET' && method != 'DELETE') {
      try {
        final decoded = jsonDecode(request.body);
        if (decoded is Map) {
          body = Map<String, dynamic>.from(decoded);
          bodies.add(<String, dynamic>{'path': path, ...body});
        }
      } catch (_) {
        // 非 JSON 请求体（如 multipart）忽略。
      }
    }

    final int uid = _userIdOf(request, body);
    final List<Map<String, dynamic>> meds = _medicinesByUser[uid] ??=
        <Map<String, dynamic>>[];
    final List<Map<String, dynamic>> deleted = _deletedByUser[uid] ??=
        <Map<String, dynamic>>[];
    final List<Map<String, dynamic>> evts = _eventsByUser[uid] ??=
        <Map<String, dynamic>>[];
    final List<Map<String, dynamic>> chats = _chatByUser[uid] ??=
        <Map<String, dynamic>>[];

    if (usersUnsupported &&
        (path == '/api/users' || path.startsWith('/api/users/'))) {
      return _notFound();
    }

    if (path == '/api/health') {
      return _json(<String, dynamic>{
        'ok': true,
        'version': '0.2.0',
        'mock_device': true,
        'tokenhub_mock': true,
      });
    }

    if (path == '/api/camera/snapshot.png') {
      // 1x1 透明 PNG（合法 PNG 头），足够验证 Image.memory 能显示。
      return http.Response.bytes(
        base64Decode(
          'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=',
        ),
        200,
        headers: <String, String>{'content-type': 'image/png'},
      );
    }

    if (path == '/api/users') {
      if (method == 'GET') {
        return _json(<String, dynamic>{
          'ok': true,
          'items': users,
          'default_user_id': 1,
        });
      }
      if (method == 'POST') {
        final Map<String, dynamic> item = <String, dynamic>{
          'id': nextUserId++,
          'name': body?['name'] ?? '',
          'relation': body?['relation'] ?? '',
          'created_at': '2026-12-24T22:00:00+08:00',
          'updated_at': '2026-12-24T22:00:00+08:00',
        };
        users.add(item);
        return _json(<String, dynamic>{'ok': true, 'item': item});
      }
    }

    final RegExpMatch? userMatch = RegExp(r'^/api/users/(\d+)$')
        .firstMatch(path);
    if (userMatch != null && method == 'PATCH') {
      final int id = int.parse(userMatch.group(1)!);
      final Map<String, dynamic>? user = _findUser(id);
      if (user == null) {
        return _json(<String, dynamic>{'ok': false, 'error': '用药人不存在'}, 404);
      }
      if (body?['name'] != null) user['name'] = body!['name'];
      if (body?['relation'] != null) user['relation'] = body!['relation'];
      user['updated_at'] = '2026-12-24T22:05:00+08:00';
      return _json(<String, dynamic>{'ok': true, 'item': user});
    }

    if (path == '/api/dashboard') {
      final List<Map<String, dynamic>> active = meds
          .where(
            (Map<String, dynamic> m) =>
                m['deleted_at'] == null && m['active'] != false,
          )
          .toList();
      final Map<String, dynamic>? first = active.isEmpty ? null : active.first;
      final List<String> firstTimes = first == null
          ? const <String>[]
          : (first['times'] as List<dynamic>? ?? const <dynamic>[])
                .map((dynamic e) => e.toString())
                .toList();
      return _json(<String, dynamic>{
        'ok': true,
        'device': _device,
        'medicines_count': meds
            .where((Map<String, dynamic> m) => m['deleted_at'] == null)
            .length,
        'next': first == null
            ? null
            : <String, dynamic>{
                'medicine_id': first['id'],
                'name': first['name'],
                'spec': first['spec'],
                'usage': first['usage'],
                'time': firstTimes.isEmpty ? null : firstTimes.first,
                'in_minutes': 120,
              },
        'today_events': evts,
        'slot_names': <Map<String, dynamic>>[
          for (final int slot in <int>[1, 2, 3])
            <String, dynamic>{'slot': slot, 'name': slotNames[slot] ?? ''},
        ],
        'due_reminders': dueReminders
            .where(
              (Map<String, dynamic> r) =>
                  (r['user_id'] ?? 1) == uid && r['status'] == 'pending',
            )
            .toList(),
      });
    }

    if (path == '/api/device/state') {
      return _json(<String, dynamic>{'ok': true, 'device': _device});
    }

    if (path == '/api/device/open') {
      lid = 'open';
      evts.insert(0, <String, dynamic>{
        'id': nextId++,
        'user_id': uid,
        'medicine_id': null,
        'medicine_name': '',
        'type': 'opened',
        'scheduled_at': null,
        'created_at': '2026-12-23T23:05:00+08:00',
      });
      return _json(<String, dynamic>{'ok': true, 'command_id': 123});
    }

    if (path == '/api/medicines') {
      if (method == 'POST') {
        final Map<String, dynamic> item = <String, dynamic>{
          'id': nextId++,
          'user_id': uid,
          'slot': body?['slot'] ?? 1,
          'name': body?['name'],
          'spec': body?['spec'] ?? '',
          'usage': body?['usage'] ?? '',
          'times': body?['times'] ?? <String>[],
          'active': body?['active'] ?? true,
          'created_at': '2026-12-23T23:10:00+08:00',
          'deleted_at': null,
        };
        meds.add(item);
        return _json(<String, dynamic>{'ok': true, 'item': item}, 201);
      }
      return _json(<String, dynamic>{
        'ok': true,
        'items': meds
            .where((Map<String, dynamic> m) => m['deleted_at'] == null)
            .toList(),
      });
    }

    if (path == '/api/medicines/deleted' && method == 'GET') {
      return _json(<String, dynamic>{'ok': true, 'items': deleted});
    }

    final RegExpMatch? restoreMatch = RegExp(r'^/api/medicines/(\d+)/restore$')
        .firstMatch(path);
    if (restoreMatch != null && method == 'POST') {
      final int id = int.parse(restoreMatch.group(1)!);
      final int idx = deleted.indexWhere(
        (Map<String, dynamic> m) => m['id'] == id,
      );
      if (idx < 0) {
        return _json(<String, dynamic>{'ok': false, 'error': '回收站里没有该药品'}, 404);
      }
      final Map<String, dynamic> item = deleted.removeAt(idx);
      item['deleted_at'] = null;
      meds.add(item);
      return _json(<String, dynamic>{'ok': true, 'item': item});
    }

    final RegExpMatch? medMatch = RegExp(r'^/api/medicines/(\d+)$')
        .firstMatch(path);
    if (medMatch != null) {
      final int id = int.parse(medMatch.group(1)!);
      final int idx = meds.indexWhere(
        (Map<String, dynamic> m) => m['id'] == id,
      );
      if (method == 'PATCH') {
        if (idx < 0) {
          return _json(<String, dynamic>{'ok': false, 'error': '药品不存在'}, 404);
        }
        for (final String key in <String>[
          'name',
          'spec',
          'usage',
          'times',
          'active',
          'slot',
        ]) {
          if (body != null && body.containsKey(key)) {
            meds[idx][key] = body[key];
          }
        }
        return _json(<String, dynamic>{'ok': true, 'item': meds[idx]});
      }
      if (method == 'DELETE') {
        if (idx < 0) {
          return _json(<String, dynamic>{'ok': false, 'error': '药品不存在'}, 404);
        }
        final Map<String, dynamic> item = meds.removeAt(idx);
        item['deleted_at'] = '2026-12-24T21:00:00+08:00';
        deleted.insert(0, item);
        return _json(<String, dynamic>{'ok': true, 'deleted': 1});
      }
    }

    if (path == '/api/events') {
      if (method == 'POST') {
        final dynamic mid = body?['medicine_id'];
        String name = '';
        if (mid != null) {
          for (final Map<String, dynamic> m in <Map<String, dynamic>>[
            ...meds,
            ...deleted,
          ]) {
            if (m['id'] == mid) {
              name = (m['name'] ?? '').toString();
              break;
            }
          }
          if (name.isEmpty) name = '药品 #$mid';
        }
        final Map<String, dynamic> item = <String, dynamic>{
          'id': nextId++,
          'user_id': uid,
          'medicine_id': mid,
          'medicine_name': name,
          'type': body?['type'],
          'scheduled_at': body?['scheduled_at'],
          'created_at': '2026-12-23T23:11:00+08:00',
        };
        evts.insert(0, item);
        return _json(<String, dynamic>{'ok': true, 'item': item});
      }
      final int limit =
          int.tryParse(request.url.queryParameters['limit'] ?? '50') ?? 50;
      return _json(<String, dynamic>{
        'ok': true,
        'items': evts.take(limit).toList(),
      });
    }

    if (path == '/api/reminders/trigger') {
      return _json(<String, dynamic>{
        'ok': true,
        'medicine': null,
        'text': '该吃药了，请按医嘱。',
        'audio_url': '',
      });
    }

    if (path == '/api/reminders/ack' && method == 'POST') {
      if (ackFailuresRemaining > 0) {
        ackFailuresRemaining--;
        return _json(<String, dynamic>{
          'ok': false,
          'error': '模拟：确认提醒暂时失败',
        }, 500);
      }
      final int? id = int.tryParse('${body?['id'] ?? ''}');
      if (id == null) {
        return _json(<String, dynamic>{'ok': false, 'error': '缺少必填字段 id'}, 422);
      }
      final int idx = dueReminders.indexWhere(
        (Map<String, dynamic> r) => r['id'] == id,
      );
      if (idx < 0) {
        return _json(<String, dynamic>{'ok': false, 'error': '提醒不存在'}, 404);
      }
      dueReminders[idx]['status'] = 'acked';
      return _json(<String, dynamic>{'ok': true, 'id': id, 'status': 'acked'});
    }

    if (path == '/api/chat/messages') {
      if (method == 'GET') {
        if (chatLoadFailuresRemaining > 0) {
          chatLoadFailuresRemaining--;
          return _json(<String, dynamic>{
            'ok': false,
            'error': '模拟：对话历史暂时不可用',
          }, 500);
        }
        final int limit =
            int.tryParse(request.url.queryParameters['limit'] ?? '100') ?? 100;
        return _json(<String, dynamic>{
          'ok': true,
          'items': chats.take(limit).toList(),
        });
      }
      if (method == 'DELETE') {
        final int n = chats.length;
        chats.clear();
        return _json(<String, dynamic>{'ok': true, 'cleared': n});
      }
    }

    if (path == '/api/chat' && method == 'POST') {
      if (chatSendFailuresRemaining > 0) {
        chatSendFailuresRemaining--;
        return _json(<String, dynamic>{
          'ok': false,
          'error': '模拟：AI 暂时不可用',
        }, 503);
      }
      final String message = (body?['message'] ?? '').toString();
      const String now = '2026-12-24T22:00:00+08:00';
      final Map<String, dynamic> userMessage = <String, dynamic>{
        'id': nextId++,
        'user_id': uid,
        'role': 'user',
        'content': message,
        'created_at': now,
        'source': 'text',
      };
      final String reply = '收到：$message。AI 只做用药提醒与记录。';
      final Map<String, dynamic> assistantMessage = <String, dynamic>{
        'id': nextId++,
        'user_id': uid,
        'role': 'assistant',
        'content': reply,
        'created_at': now,
        'source': 'text',
      };
      chats.addAll(<Map<String, dynamic>>[userMessage, assistantMessage]);
      return _json(<String, dynamic>{
        'ok': true,
        'reply': reply,
        'user_message_id': userMessage['id'],
        'assistant_message_id': assistantMessage['id'],
      });
    }

    if (path == '/api/summary') {
      final int days =
          int.tryParse(request.url.queryParameters['days'] ?? '7') ?? 7;
      final Map<String, int> totals = <String, int>{
        'taken': 0,
        'missed': 0,
        'reminder': 0,
        'opened': 0,
      };
      final Map<String, Map<String, dynamic>> byMed =
          <String, Map<String, dynamic>>{};
      final Map<String, Map<String, dynamic>> dailyMap =
          <String, Map<String, dynamic>>{};
      for (final Map<String, dynamic> e in evts) {
        final String type = (e['type'] ?? '').toString();
        if (totals.containsKey(type)) totals[type] = totals[type]! + 1;

        final String rawName = (e['medicine_name'] ?? '').toString().trim();
        final String name = rawName.isNotEmpty
            ? rawName
            : (e['medicine_id'] == null ? '未关联药品' : '药品 #${e['medicine_id']}');
        final String key = '${e['medicine_id'] ?? 'none'}|$name';
        final Map<String, dynamic> medRow = byMed.putIfAbsent(
          key,
          () => <String, dynamic>{
            'medicine_id': e['medicine_id'],
            'name': name,
            'taken': 0,
            'missed': 0,
            'reminder': 0,
            'opened': 0,
          },
        );
        if (medRow.containsKey(type)) medRow[type] = (medRow[type] as int) + 1;

        final String created = (e['created_at'] ?? '').toString();
        final String date = created.length >= 10
            ? created.substring(0, 10)
            : '时间未知';
        final Map<String, dynamic> dayRow = dailyMap.putIfAbsent(
          date,
          () => <String, dynamic>{
            'date': date,
            'taken': 0,
            'missed': 0,
            'reminder': 0,
            'opened': 0,
          },
        );
        if (dayRow.containsKey(type)) dayRow[type] = (dayRow[type] as int) + 1;
      }
      final List<Map<String, dynamic>> daily = dailyMap.values.toList()
        ..sort(
          (Map<String, dynamic> a, Map<String, dynamic> b) =>
              (a['date'] as String).compareTo(b['date'] as String),
        );
      final int taken = totals['taken']!;
      final int missed = totals['missed']!;
      final Map<String, dynamic>? user = _findUser(uid);
      return _json(<String, dynamic>{
        'ok': true,
        'user': user,
        'days': days,
        'since': days == 30 ? '2026-11-25' : '2026-12-18',
        'until': '2026-12-24',
        'totals': totals,
        'recorded_count': taken + missed,
        'taken_rate': summaryNullRate || (taken + missed) == 0
            ? null
            : taken / (taken + missed),
        'by_medicine': byMed.values.toList(),
        'daily': daily,
        'text': '近 $days 天共记录已服用 $taken 次、漏服 $missed 次。',
        'disclaimer': '本小结仅根据 App 内记录生成，不构成诊断或用药建议；请遵医嘱。',
      });
    }

    return _notFound();
  }
}

/// 假通知后端：只记录调用，不触碰系统通知/插件。
class _FakeReminderNotifications
    implements ReminderNotificationBackend, ScheduledDoseNotificationBackend {
  final List<DueReminder> shown = <DueReminder>[];
  final List<int> canceled = <int>[];
  int initializeCalls = 0;
  bool failInitialize = false;
  bool failShow = false;
  int scheduleCalls = 0;
  List<ScheduledDoseReminder> scheduledDoseReminders =
      <ScheduledDoseReminder>[];
  ScheduledReminderSyncResult scheduledResult =
      const ScheduledReminderSyncResult();
  bool reminderPermissionsRequested = false;

  @override
  Future<void> initialize() async {
    initializeCalls++;
    if (failInitialize) {
      throw StateError('模拟：通知初始化/权限请求失败');
    }
  }

  @override
  Future<bool> showDueReminder(DueReminder reminder) async {
    if (failShow) {
      throw StateError('模拟：本地通知发送失败');
    }
    shown.add(reminder);
    return true;
  }

  @override
  Future<void> cancelReminder(int reminderId) async {
    canceled.add(reminderId);
  }

  @override
  Future<ScheduledReminderSyncResult> syncScheduledDoseReminders(
    List<ScheduledDoseReminder> reminders,
  ) async {
    scheduleCalls++;
    scheduledDoseReminders = List<ScheduledDoseReminder>.of(reminders);
    return scheduledResult;
  }

  @override
  Future<bool> requestBackgroundReminderPermissions() async {
    reminderPermissionsRequested = true;
    return true;
  }

  final List<EventRecord> takenShown = <EventRecord>[];
  final List<EventRecord> missedShown = <EventRecord>[];
  final List<int> envAlertShown = <int>[];

  @override
  Future<bool> showTakenEvent(EventRecord event) async {
    if (failShow) {
      throw StateError('模拟：本地通知发送失败');
    }
    takenShown.add(event);
    return true;
  }

  @override
  Future<bool> showMissedEvent(EventRecord event) async {
    if (failShow) {
      throw StateError('模拟：本地通知发送失败');
    }
    missedShown.add(event);
    return true;
  }

  @override
  Future<bool> showEnvironmentAlert(
    EnvironmentStatus environment,
    int alertId,
  ) async {
    if (failShow) {
      throw StateError('模拟：本地通知发送失败');
    }
    envAlertShown.add(alertId);
    return true;
  }
}

Map<String, dynamic> _dueReminderJson({
  int id = 501,
  int userId = 1,
  int medicineId = 1,
  String name = '示例药',
  String scheduledTime = '08:00',
  String text = '该吃药了，示例药，请按医嘱。',
  String status = 'pending',
}) {
  return <String, dynamic>{
    'id': id,
    'user_id': userId,
    'medicine_id': medicineId,
    'name': name,
    'scheduled_for': '2026-12-26T$scheduledTime:00+08:00',
    'scheduled_time': scheduledTime,
    'text': text,
    'audio_url': '/api/audio/tts_$id.mp3',
    'status': status,
    'created_at': '2026-12-26T08:00:05+08:00',
    'acked_at': null,
  };
}

Future<({_FakeGateway gateway, AppState appState})> _pumpApp(
  WidgetTester tester, {
  void Function(_FakeGateway gateway)? configure,
  ReminderNotificationBackend? notifications,
  Map<String, Object> initialPrefs = const <String, Object>{},
  bool autoRefresh = false,
}) async {
  SharedPreferences.setMockInitialValues(initialPrefs);
  final _FakeGateway gateway = _FakeGateway();
  configure?.call(gateway);
  final AppState appState = AppState(
    api: ApiClient(
      baseUrl: 'http://192.168.43.1:8000',
      client: MockClient(gateway.handle),
    ),
    notifications: notifications,
  );
  appState.autoRefreshEnabled = autoRefresh;
  await appState.load();
  await tester.pumpWidget(MedboxApp(appState: appState));
  await tester.pumpAndSettle();
  return (gateway: gateway, appState: appState);
}

void main() {
  testWidgets('首页显示下次服药/设备状态/今日记录，并可切换到药品、记录、设置页', (WidgetTester tester) async {
    final env = await _pumpApp(tester);

    expect(find.text('下次服药'), findsOneWidget);
    expect(find.text('示例药'), findsWidgets);
    expect(find.text('规格：100mg'), findsOneWidget);
    // 药盒设备信息已从首页移走，只在设置页展示。
    expect(find.text('药盒设备'), findsNothing);
    expect(env.gateway.calls, contains('GET /api/dashboard'));
    expect(env.gateway.calls, contains('GET /api/users'));
    // AppBar 显示当前用药人（来自 /api/users）。
    expect(find.text('张三'), findsOneWidget);

    // “今日记录”在首页下方，滚动到可见位置再断言。
    await tester.scrollUntilVisible(
      find.text('今日记录（1）'),
      250,
      scrollable: find.byType(Scrollable).first,
    );
    expect(find.text('今日记录（1）'), findsOneWidget);
    // 事件带 medicine_name 快照，优先显示药名。
    expect(find.text('事件 #1 · 示例药'), findsOneWidget);

    // 药品页
    await tester.tap(find.text('药品'));
    await tester.pumpAndSettle();
    expect(find.text('共 1 种药品'), findsOneWidget);
    expect(find.text('规格：100mg'), findsOneWidget);
    expect(env.gateway.calls, contains('GET /api/medicines'));
    expect(
      env.gateway.urls
          .lastWhere((Uri u) => u.path == '/api/medicines')
          .queryParameters['user_id'],
      '1',
    );

    // 记录页
    await tester.tap(find.text('记录'));
    await tester.pumpAndSettle();
    expect(find.text('最近 1 条记录（limit=50）'), findsOneWidget);
    expect(find.text('已服用'), findsOneWidget);
    expect(find.text('示例药'), findsOneWidget);

    // 设置页
    await tester.tap(find.text('设置'));
    await tester.pumpAndSettle();
    expect(find.text('网关连接'), findsOneWidget);
    await tester.scrollUntilVisible(
      find.byKey(const Key('settings_device_card')),
      250,
      scrollable: find.byType(Scrollable).first,
    );
    expect(find.byKey(const Key('settings_device_card')), findsOneWidget);
    expect(find.text('药盒设备'), findsOneWidget);
    expect(find.text('模拟设备（MOCK）'), findsOneWidget);
    expect(find.text('在线'), findsOneWidget);
    await tester.scrollUntilVisible(
      find.text('连接提示'),
      250,
      scrollable: find.byType(Scrollable).first,
    );
    expect(find.text('连接提示'), findsOneWidget);
  });

  testWidgets('后台系统提醒：首页加载药品后交给系统；设置页可看数量、重排、申请权限', (
    WidgetTester tester,
  ) async {
    final _FakeReminderNotifications notifications =
        _FakeReminderNotifications()
          ..scheduledResult = const ScheduledReminderSyncResult(
            dueKeys: <String>{'1|08:00'},
            followUpKeys: <String>{'1|08:00'},
            exactAlarmAllowed: true,
          );
    await _pumpApp(tester, notifications: notifications);
    expect(notifications.scheduleCalls, 1);
    expect(notifications.scheduledDoseReminders, hasLength(1));
    final ScheduledDoseReminder plan =
        notifications.scheduledDoseReminders.single;
    expect(plan.medicineName, '示例药');
    expect(plan.time, '08:00');
    expect(plan.missedGraceSeconds, 600);
    expect(plan.dailyTitle, '该吃药了 · 药安心');
    expect(plan.followUpTitle, '漏服提醒 · 药安心');

    await tester.tap(find.text('设置'));
    await tester.pumpAndSettle();
    await tester.scrollUntilVisible(
      find.byKey(const Key('settings_background_reminder_card')),
      250,
      scrollable: find.byType(Scrollable).first,
    );
    expect(find.text('后台用药提醒'), findsOneWidget);
    expect(find.text('已交给系统 1 个'), findsNWidgets(2));
    expect(
      find.byKey(const Key('settings_reschedule_reminders_button')),
      findsOneWidget,
    );
    expect(
      find.byKey(const Key('settings_reminder_permissions_button')),
      findsOneWidget,
    );

    final Finder reschedule = find.byKey(
      const Key('settings_reschedule_reminders_button'),
    );
    await tester.ensureVisible(reschedule);
    await tester.pumpAndSettle();
    await tester.tap(reschedule);
    await tester.pumpAndSettle();
    expect(notifications.scheduleCalls, 2);
    expect(find.textContaining('已重新安排 1 条后台系统提醒'), findsOneWidget);

    final Finder permissions = find.byKey(
      const Key('settings_reminder_permissions_button'),
    );
    await tester.ensureVisible(permissions);
    await tester.pumpAndSettle();
    await tester.tap(permissions);
    await tester.pumpAndSettle();
    expect(notifications.reminderPermissionsRequested, isTrue);
    expect(notifications.scheduleCalls, 3);
  });

  testWidgets('设置页：测试连接 GET /api/health 并保存网关到 shared_preferences', (
    WidgetTester tester,
  ) async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    final _FakeGateway gateway = _FakeGateway();
    final AppState appState = AppState(
      api: ApiClient(
        baseUrl: 'http://192.168.43.1:8000',
        client: MockClient(gateway.handle),
      ),
    );
    await appState.load();
    await tester.pumpWidget(MedboxApp(appState: appState));
    await tester.pumpAndSettle();

    await tester.tap(find.text('设置'));
    await tester.pumpAndSettle();

    // 非法地址不发起请求并显示中文校验提示
    await tester.enterText(
      find.byKey(const Key('settings_url_field')),
      'http://192.168.43.1:8000/api',
    );
    await tester.tap(find.byKey(const Key('settings_test_button')));
    await tester.pumpAndSettle();
    expect(find.textContaining('只填到端口'), findsOneWidget);

    // 合法地址（不带协议、带末尾斜杠）→ 测试连接成功
    await tester.enterText(
      find.byKey(const Key('settings_url_field')),
      '192.168.43.2:8000/',
    );
    await tester.tap(find.byKey(const Key('settings_test_button')));
    await tester.pumpAndSettle();
    expect(find.text('连接测试结果'), findsOneWidget);
    expect(find.textContaining('连接成功'), findsOneWidget);
    expect(find.text('模拟设备（MOCK_DEVICE=1）'), findsOneWidget);
    expect(find.text('模拟调用（TOKENHUB_MOCK=1）'), findsOneWidget);
    expect(gateway.calls, contains('GET /api/health'));
    // 测试不保存
    expect(appState.baseUrl, 'http://192.168.43.1:8000');

    // 保存 → 规范化并持久化
    await tester.tap(find.byKey(const Key('settings_save_button')));
    await tester.pumpAndSettle();
    expect(appState.baseUrl, 'http://192.168.43.2:8000');
    expect(appState.api.baseUrl, 'http://192.168.43.2:8000');
    expect(
      find.textContaining('网关地址已保存：http://192.168.43.2:8000'),
      findsOneWidget,
    );
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getString('gateway_base_url'), 'http://192.168.43.2:8000');
  });

  testWidgets('开盖：二次确认后 POST /api/device/open，轮询设备状态到“已打开”', (
    WidgetTester tester,
  ) async {
    final env = await _pumpApp(tester);
    // 设备信息/打开药盒盖已移到设置页。
    await tester.tap(find.text('设置'));
    await tester.pumpAndSettle();
    await tester.scrollUntilVisible(
      find.byKey(const Key('settings_device_card')),
      250,
      scrollable: find.byType(Scrollable).first,
    );
    expect(find.text('药盒设备'), findsOneWidget);
    expect(find.text('设备 ID'), findsOneWidget);
    expect(find.text('最近人脸识别'), findsOneWidget);

    final openButton = find.byKey(const Key('settings_open_lid_button'));
    await tester.scrollUntilVisible(
      openButton,
      200,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.ensureVisible(openButton);
    await tester.pumpAndSettle();
    await tester.tap(openButton);
    await tester.pumpAndSettle();
    expect(find.text('确认打开药盒盖？'), findsOneWidget);

    await tester.tap(find.text('确认打开药盒盖'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    await tester.pump(const Duration(milliseconds: 1100));

    expect(env.gateway.calls, contains('POST /api/device/open'));
    expect(env.gateway.lid, 'open');
    expect(
      env.gateway.calls
          .where((String c) => c == 'GET /api/device/state')
          .length,
      greaterThanOrEqualTo(1),
    );
    expect(find.text('盒盖当前：已打开'), findsOneWidget);
    expect(find.textContaining('药盒盖已打开'), findsOneWidget);
    // 开盖事件写入当前用户
    final body = env.gateway.bodies.lastWhere(
      (Map<String, dynamic> b) => b['path'] == '/api/device/open',
    );
    expect(body['user_id'], 1);

    // 卸载页面，取消轮询定时器。
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
  });

  testWidgets('药品页：添加表单校验、POST /api/medicines、列表刷新', (
    WidgetTester tester,
  ) async {
    final env = await _pumpApp(tester);
    await tester.tap(find.text('药品'));
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const Key('add_medicine_button')));
    await tester.pumpAndSettle();
    expect(find.text('添加药品'), findsOneWidget);

    // 不填名称直接保存 → 表单校验拦截（表单变长，先滚到保存按钮）
    await tester.scrollUntilVisible(
      find.byKey(const Key('add_save_button')),
      300,
      scrollable: find.byType(Scrollable).last,
    );
    await tester.ensureVisible(find.byKey(const Key('add_save_button')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('add_save_button')));
    await tester.pumpAndSettle();
    expect(find.text('请输入药品名称'), findsOneWidget);
    expect(
      env.gateway.bodies.where(
        (Map<String, dynamic> b) => b['path'] == '/api/medicines',
      ),
      isEmpty,
    );

    await tester.ensureVisible(find.byKey(const Key('add_name_field')));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const Key('add_name_field')), '阿司匹林肠溶片');
    await tester.enterText(find.byKey(const Key('add_spec_field')), '100mg');
    await tester.enterText(
      find.byKey(const Key('add_usage_field')),
      '每日一次，每次 1 片',
    );
    // 选择仓位：中仓（2 号仓）→ POST body 带 slot=2
    await tester.ensureVisible(find.byKey(const Key('add_slot_field')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('add_slot_field')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('中仓（2 号仓）').last);
    await tester.pumpAndSettle();
    await tester.scrollUntilVisible(
      find.byKey(const Key('add_save_button')),
      300,
      scrollable: find.byType(Scrollable).last,
    );
    await tester.ensureVisible(find.byKey(const Key('add_save_button')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('add_save_button')));
    await tester.pumpAndSettle();

    expect(find.text('共 2 种药品'), findsOneWidget);
    expect(find.text('阿司匹林肠溶片'), findsOneWidget);
    final sent = env.gateway.bodies.lastWhere(
      (Map<String, dynamic> b) => b['path'] == '/api/medicines',
    );
    expect(sent['name'], '阿司匹林肠溶片');
    expect(sent['spec'], '100mg');
    expect(sent['usage'], '每日一次，每次 1 片');
    expect(sent['times'], <String>[]);
    expect(sent['slot'], 2);
    expect(sent['active'], isTrue);
    expect(sent['user_id'], 1);
    // 未设置时间：只保存、不参与提醒（不默认 08:00）
    expect(sent['times'], isEmpty);
  });

  testWidgets('药品页：编辑已有药品可改名称/仓位，保留多时间并 PATCH', (
    WidgetTester tester,
  ) async {
    final env = await _pumpApp(tester);
    await tester.tap(find.text('药品'));
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const Key('medicine_edit_1')));
    await tester.pumpAndSettle();
    expect(find.text('编辑药品'), findsOneWidget);
    // 表单预填 + 原提醒时间以闹钟行展示；没有旧自由文本时间输入框。
    expect(find.text('示例药'), findsWidgets);
    expect(find.byKey(const ValueKey<String>('reminder_time_row_08:00')), findsOneWidget);
    expect(find.byKey(const Key('add_time_button')), findsOneWidget);

    await tester.enterText(find.byKey(const Key('add_name_field')), '示例药-改');
    await tester.ensureVisible(find.byKey(const Key('add_slot_field')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('add_slot_field')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('右仓（3 号仓）').last);
    await tester.pumpAndSettle();

    final Finder save = find.byKey(const Key('add_save_button'));
    await tester.scrollUntilVisible(
      save,
      300,
      scrollable: find.byType(Scrollable).last,
    );
    await tester.ensureVisible(save);
    await tester.pumpAndSettle();
    await tester.tap(save);
    await tester.pumpAndSettle();

    final Map<String, dynamic> sent = env.gateway.bodies.lastWhere(
      (Map<String, dynamic> b) => b['path'] == '/api/medicines/1',
    );
    expect(sent['name'], '示例药-改');
    expect(sent['slot'], 3);
    expect(sent['times'], <String>['08:00']);
    expect(sent['active'], isTrue);
    expect(sent['user_id'], 1);
    expect(find.text('示例药-改'), findsWidgets);
    expect(find.textContaining('仓位：右仓（3 号仓）'), findsOneWidget);
  });

  testWidgets('提醒时间闹钟式编辑：可删除已有时间，保存空时间不提醒', (
    WidgetTester tester,
  ) async {
    final env = await _pumpApp(tester);
    await tester.tap(find.text('药品'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('medicine_edit_1')));
    await tester.pumpAndSettle();
    final Finder remove = find.byKey(
      const ValueKey<String>('reminder_time_remove_08:00'),
    );
    await tester.ensureVisible(remove);
    await tester.tap(remove);
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey<String>('reminder_time_row_08:00')), findsNothing);
    expect(find.textContaining('还没有提醒时间'), findsOneWidget);

    final Finder save = find.byKey(const Key('add_save_button'));
    await tester.scrollUntilVisible(
      save,
      300,
      scrollable: find.byType(Scrollable).last,
    );
    await tester.ensureVisible(save);
    await tester.pumpAndSettle();
    await tester.tap(save);
    await tester.pumpAndSettle();
    final Map<String, dynamic> sent = env.gateway.bodies.lastWhere(
      (Map<String, dynamic> b) => b['path'] == '/api/medicines/1',
    );
    expect(sent['times'], isEmpty);
  });

  testWidgets('药品页：删除需确认，确认后 DELETE /api/medicines/{id} 并刷新', (
    WidgetTester tester,
  ) async {
    final env = await _pumpApp(tester);
    await tester.tap(find.text('药品'));
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const Key('medicine_delete_1')));
    await tester.pumpAndSettle();
    expect(find.text('删除药品？'), findsOneWidget);

    // 先取消：不删除
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(env.gateway.medicines, hasLength(1));

    await tester.tap(find.byKey(const Key('medicine_delete_1')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('删除'));
    await tester.pumpAndSettle();
    expect(env.gateway.medicines, isEmpty);
    expect(env.gateway.deletedMedicines, hasLength(1));
    expect(env.gateway.calls, contains('DELETE /api/medicines/1'));
    expect(
      env.gateway.urls
          .lastWhere(
            (Uri u) =>
                u.path == '/api/medicines/1' &&
                u.queryParameters.containsKey('user_id'),
          )
          .queryParameters['user_id'],
      '1',
    );
    expect(find.text('共 0 种药品'), findsOneWidget);
    expect(find.text('还没有药品'), findsOneWidget);
    // 删除后 SnackBar 提供“撤销”
    expect(find.byKey(const Key('medicine_undo_action')), findsOneWidget);
  });

  testWidgets('记录页：手动记录漏服（POST /api/events type=missed）并刷新列表', (
    WidgetTester tester,
  ) async {
    final env = await _pumpApp(tester);
    await tester.tap(find.text('记录'));
    await tester.pumpAndSettle();
    expect(find.text('最近 1 条记录（limit=50）'), findsOneWidget);

    await tester.tap(find.byKey(const Key('record_add_button')));
    await tester.pumpAndSettle();
    expect(find.text('类型'), findsOneWidget);
    expect(find.text('手动记录'), findsWidgets);

    await tester.tap(find.byKey(const Key('record_type_missed')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('record_submit_button')));
    await tester.pumpAndSettle();

    final sent = env.gateway.bodies.lastWhere(
      (Map<String, dynamic> b) => b['path'] == '/api/events',
    );
    expect(sent['type'], 'missed');
    expect(sent['medicine_id'], 1);
    expect(sent['user_id'], 1);
    expect(sent.containsKey('scheduled_at'), isTrue);
    expect(find.text('最近 2 条记录（limit=50）'), findsOneWidget);
    expect(find.text('漏服'), findsOneWidget);
  });

  testWidgets('切换用药人后，药品/记录/AI 对话/用药小结都跟随当前用户', (WidgetTester tester) async {
    final env = await _pumpApp(tester);
    expect(find.text('张三'), findsOneWidget);
    await tester.tap(find.text('药品'));
    await tester.pumpAndSettle();
    expect(find.text('示例药'), findsOneWidget);
    expect(find.text('维生素C'), findsNothing);

    // AppBar 用药人按钮 → 切换弹层
    await tester.tap(find.byKey(const Key('current_user_button')));
    await tester.pumpAndSettle();
    expect(find.text('切换用药人'), findsOneWidget);
    expect(find.text('李四'), findsOneWidget);
    await tester.tap(find.byKey(const Key('user_option_2')));
    await tester.pumpAndSettle();

    expect(env.appState.currentUserId, 2);
    expect(env.appState.api.userId, 2);
    expect(find.text('李四'), findsOneWidget);
    expect(find.text('维生素C'), findsOneWidget);
    expect(find.text('示例药'), findsNothing);
    expect(
      env.gateway.urls
          .lastWhere((Uri u) => u.path == '/api/medicines')
          .queryParameters['user_id'],
      '2',
    );
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getInt('current_user_id'), 2);

    // 记录页跟随 user 2
    await tester.tap(find.text('记录'));
    await tester.pumpAndSettle();
    expect(find.text('维生素C'), findsOneWidget);
    expect(find.text('漏服'), findsOneWidget);

    // 首页 AI 入口：对话跟随 user 2
    await tester.tap(find.text('首页'));
    await tester.pumpAndSettle();
    await tester.scrollUntilVisible(
      find.byKey(const Key('home_chat_button')),
      250,
      scrollable: find.byType(Scrollable).first,
    );
    // 首页新增三仓/温湿度卡片后整体变长，确保按钮真的在视口内再点。
    await tester.ensureVisible(find.byKey(const Key('home_chat_button')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('home_chat_button')));
    await tester.pumpAndSettle();
    expect(find.textContaining('当前用药人：李四'), findsOneWidget);
    expect(
      env.gateway.urls
          .lastWhere((Uri u) => u.path == '/api/chat/messages')
          .queryParameters['user_id'],
      '2',
    );
    await tester.tap(find.byType(BackButton));
    await tester.pumpAndSettle();

    // 用药小结跟随 user 2
    await tester.scrollUntilVisible(
      find.byKey(const Key('home_summary_button')),
      250,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.tap(find.byKey(const Key('home_summary_button')));
    await tester.pumpAndSettle();
    expect(find.textContaining('当前用药人：李四'), findsOneWidget);
    expect(
      env.gateway.urls
          .lastWhere((Uri u) => u.path == '/api/summary')
          .queryParameters['user_id'],
      '2',
    );
    expect(
      env.gateway.urls
          .lastWhere((Uri u) => u.path == '/api/summary')
          .queryParameters['days'],
      '7',
    );
    expect(find.text('0%'), findsOneWidget);
  });

  testWidgets('启动读取 current_user_id；设置页可新增用药人并自动切换', (
    WidgetTester tester,
  ) async {
    SharedPreferences.setMockInitialValues(<String, Object>{
      'current_user_id': 2,
    });
    final _FakeGateway gateway = _FakeGateway();
    final AppState appState = AppState(
      api: ApiClient(
        baseUrl: 'http://192.168.43.1:8000',
        client: MockClient(gateway.handle),
      ),
    );
    await appState.load();
    await tester.pumpWidget(MedboxApp(appState: appState));
    await tester.pumpAndSettle();

    expect(appState.currentUserId, 2);
    expect(appState.api.userId, 2);
    expect(appState.currentUser.name, '李四');
    expect(
      gateway.urls
          .firstWhere((Uri u) => u.path == '/api/dashboard')
          .queryParameters['user_id'],
      '2',
    );

    await tester.tap(find.text('设置'));
    await tester.pumpAndSettle();
    await tester.scrollUntilVisible(
      find.byKey(const Key('settings_user_name_field')),
      300,
      scrollable: find.byType(Scrollable).first,
    );
    // 姓名必填校验
    await tester.ensureVisible(
      find.byKey(const Key('settings_add_user_button')),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('settings_add_user_button')));
    await tester.pumpAndSettle();
    expect(find.text('请输入用药人姓名/称呼'), findsOneWidget);

    await tester.enterText(
      find.byKey(const Key('settings_user_name_field')),
      '王五',
    );
    await tester.enterText(
      find.byKey(const Key('settings_user_relation_field')),
      '邻居',
    );
    await tester.scrollUntilVisible(
      find.byKey(const Key('settings_add_user_button')),
      200,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.ensureVisible(
      find.byKey(const Key('settings_add_user_button')),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('settings_add_user_button')));
    await tester.pumpAndSettle();

    final sent = gateway.bodies.lastWhere(
      (Map<String, dynamic> b) => b['path'] == '/api/users',
    );
    expect(sent['name'], '王五');
    expect(sent['relation'], '邻居');
    expect(
      gateway.users.any((Map<String, dynamic> u) => u['name'] == '王五'),
      isTrue,
    );
    expect(appState.currentUserId, greaterThan(2));
    expect(appState.currentUser.name, '王五');
    expect(appState.api.userId, appState.currentUserId);
    expect(find.textContaining('已新增并切换到用药人：王五'), findsOneWidget);
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getInt('current_user_id'), appState.currentUserId);
  });

  testWidgets('旧版网关没有 /api/users 时优雅回退默认用户，页面仍可用', (WidgetTester tester) async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    final _FakeGateway gateway = _FakeGateway()..usersUnsupported = true;
    final AppState appState = AppState(
      api: ApiClient(
        baseUrl: 'http://192.168.43.1:8000',
        client: MockClient(gateway.handle),
      ),
    );
    await appState.load();
    await tester.pumpWidget(MedboxApp(appState: appState));
    await tester.pumpAndSettle();

    expect(appState.currentUserId, 1);
    expect(appState.users, hasLength(1));
    expect(appState.usersFromGateway, isFalse);
    expect(appState.usersError, isNotNull);
    expect(find.text('下次服药'), findsOneWidget);

    await tester.tap(find.text('药品'));
    await tester.pumpAndSettle();
    expect(find.text('共 1 种药品'), findsOneWidget);
    expect(
      gateway.urls
          .lastWhere((Uri u) => u.path == '/api/medicines')
          .queryParameters['user_id'],
      '1',
    );

    await tester.tap(find.text('设置'));
    await tester.pumpAndSettle();
    await tester.scrollUntilVisible(
      find.textContaining('暂时无法从网关读取用药人列表'),
      300,
      scrollable: find.byType(Scrollable).first,
    );
    expect(find.textContaining('暂时无法从网关读取用药人列表'), findsOneWidget);
    expect(find.textContaining('user_id=1'), findsWidgets);
  });

  testWidgets('删除后 SnackBar 撤销可恢复药品', (WidgetTester tester) async {
    final env = await _pumpApp(tester);
    await tester.tap(find.text('药品'));
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const Key('medicine_delete_1')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('删除'));
    await tester.pumpAndSettle();
    expect(env.gateway.medicines, isEmpty);
    expect(env.gateway.deletedMedicines, hasLength(1));
    expect(find.textContaining('已移入回收站'), findsOneWidget);

    await tester.tap(find.byKey(const Key('medicine_undo_action')));
    await tester.pumpAndSettle();

    expect(env.gateway.deletedMedicines, isEmpty);
    expect(env.gateway.medicines, hasLength(1));
    expect(env.gateway.calls, contains('POST /api/medicines/1/restore'));
    expect(
      env.gateway.urls
          .lastWhere((Uri u) => u.path == '/api/medicines/1/restore')
          .queryParameters['user_id'],
      '1',
    );
    expect(find.text('示例药'), findsOneWidget);
    expect(find.textContaining('已恢复：示例药'), findsOneWidget);
  });

  testWidgets('删药后旧记录仍显示药名；回收站列出并恢复', (WidgetTester tester) async {
    final env = await _pumpApp(tester);
    await tester.tap(find.text('药品'));
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const Key('medicine_delete_1')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('删除'));
    await tester.pumpAndSettle();
    expect(env.gateway.medicines, isEmpty);

    // 等 SnackBar 消失，避免遮挡/干扰后续断言
    await tester.pump(const Duration(seconds: 5));
    await tester.pumpAndSettle();

    // 删药后记录页仍显示药名快照（不是“药品 #1（已删除或未知）”）
    await tester.tap(find.text('记录'));
    await tester.pumpAndSettle();
    expect(find.text('示例药'), findsOneWidget);
    expect(find.textContaining('药品 #1'), findsNothing);

    await tester.tap(find.text('药品'));
    await tester.pumpAndSettle();
    expect(find.text('共 0 种药品'), findsOneWidget);

    await tester.tap(find.byKey(const Key('recycle_bin_button')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('restore_medicine_1')), findsOneWidget);
    expect(find.text('示例药'), findsWidgets);
    expect(find.textContaining('删除时间：'), findsOneWidget);

    await tester.tap(find.byKey(const Key('restore_medicine_1')));
    await tester.pumpAndSettle();
    expect(env.gateway.deletedMedicines, isEmpty);
    expect(env.gateway.medicines, hasLength(1));
    expect(env.gateway.calls, contains('POST /api/medicines/1/restore'));
    expect(find.textContaining('已恢复：示例药'), findsOneWidget);

    // 点击遮罩关闭回收站弹层，药品列表已刷新
    await tester.tapAt(const Offset(10, 10));
    await tester.pumpAndSettle();
    expect(find.text('共 1 种药品'), findsOneWidget);
  });

  testWidgets('AI 对话：首页进入、显示当前用户与免责声明、发送消息、清空', (WidgetTester tester) async {
    final env = await _pumpApp(tester);
    await tester.scrollUntilVisible(
      find.byKey(const Key('home_chat_button')),
      250,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.tap(find.byKey(const Key('home_chat_button')));
    await tester.pumpAndSettle();

    expect(find.text('AI 对话'), findsOneWidget);
    expect(find.byKey(const Key('chat_disclaimer')), findsOneWidget);
    expect(
      find.textContaining('AI 只是用药提醒与记录助手，不是医生，不做诊断/剂量建议'),
      findsOneWidget,
    );
    expect(find.textContaining('当前用药人：张三'), findsOneWidget);
    expect(find.text('还没有对话'), findsOneWidget);
    expect(
      env.gateway.urls
          .lastWhere((Uri u) => u.path == '/api/chat/messages')
          .queryParameters,
      <String, String>{'limit': '100', 'user_id': '1'},
    );

    await tester.enterText(
      find.byKey(const Key('chat_input_field')),
      '今天吃药了吗？',
    );
    await tester.tap(find.byKey(const Key('chat_send_button')));
    await tester.pumpAndSettle();

    final sent = env.gateway.bodies.lastWhere(
      (Map<String, dynamic> b) => b['path'] == '/api/chat',
    );
    expect(sent['message'], '今天吃药了吗？');
    expect(sent['user_id'], 1);
    expect(find.text('今天吃药了吗？'), findsOneWidget);
    expect(find.textContaining('收到：今天吃药了吗？'), findsOneWidget);
    expect(env.gateway.chatMessages, hasLength(2));

    // 清空需要确认：取消不请求；确认后 DELETE 并显示空态
    await tester.tap(find.byKey(const Key('chat_clear_button')));
    await tester.pumpAndSettle();
    expect(find.text('清空对话？'), findsOneWidget);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(env.gateway.chatMessages, hasLength(2));

    await tester.tap(find.byKey(const Key('chat_clear_button')));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilledButton, '清空'));
    await tester.pumpAndSettle();
    expect(env.gateway.chatMessages, isEmpty);
    expect(env.gateway.calls, contains('DELETE /api/chat/messages'));
    expect(
      env.gateway.urls
          .lastWhere(
            (Uri u) =>
                u.path == '/api/chat/messages' &&
                u.queryParameters.containsKey('user_id'),
          )
          .queryParameters['user_id'],
      '1',
    );
    expect(find.text('还没有对话'), findsOneWidget);
    expect(find.textContaining('已清空 2 条对话记录'), findsOneWidget);
  });

  testWidgets('AI 对话：加载失败可重试；发送失败保留文本并可重试发送', (WidgetTester tester) async {
    final env = await _pumpApp(tester);
    env.gateway.chatLoadFailuresRemaining = 1;
    await tester.scrollUntilVisible(
      find.byKey(const Key('home_chat_button')),
      250,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.tap(find.byKey(const Key('home_chat_button')));
    await tester.pumpAndSettle();

    expect(find.text('无法加载 AI 对话'), findsOneWidget);
    expect(find.textContaining('加载 AI 对话失败（HTTP 500）'), findsOneWidget);
    await tester.tap(find.widgetWithText(FilledButton, '重试'));
    await tester.pumpAndSettle();
    expect(find.text('还没有对话'), findsOneWidget);

    env.gateway.chatSendFailuresRemaining = 1;
    await tester.enterText(find.byKey(const Key('chat_input_field')), '你好');
    await tester.tap(find.byKey(const Key('chat_send_button')));
    await tester.pumpAndSettle();
    expect(find.textContaining('发送失败：'), findsOneWidget);
    expect(find.byKey(const Key('chat_retry_send_button')), findsOneWidget);
    expect(find.text('你好'), findsNothing);

    await tester.tap(find.byKey(const Key('chat_retry_send_button')));
    await tester.pumpAndSettle();
    expect(find.textContaining('发送失败：'), findsNothing);
    expect(find.text('你好'), findsOneWidget);
    expect(find.textContaining('收到：你好'), findsOneWidget);
  });

  testWidgets('用药小结：7/30 天切换、展示统计与文字；taken_rate 为 null 显示暂无足够记录', (
    WidgetTester tester,
  ) async {
    final env = await _pumpApp(tester);
    await tester.scrollUntilVisible(
      find.byKey(const Key('home_summary_button')),
      250,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.tap(find.byKey(const Key('home_summary_button')));
    await tester.pumpAndSettle();

    expect(find.text('用药小结'), findsWidgets);
    expect(find.textContaining('当前用药人：张三'), findsOneWidget);
    expect(
      env.gateway.urls
          .lastWhere((Uri u) => u.path == '/api/summary')
          .queryParameters,
      <String, String>{'days': '7', 'user_id': '1'},
    );
    expect(find.text('用药概况'), findsOneWidget);
    expect(find.text('已记录服用占比'), findsOneWidget);
    expect(find.text('100%'), findsOneWidget);
    expect(find.textContaining('统计周期：7 天'), findsOneWidget);
    expect(find.textContaining('已记录 1 次'), findsOneWidget);

    // 切到 30 天 → 重新请求
    await tester.tap(find.byKey(const Key('summary_days_30')));
    await tester.pumpAndSettle();
    expect(
      env.gateway.urls
          .lastWhere((Uri u) => u.path == '/api/summary')
          .queryParameters,
      <String, String>{'days': '30', 'user_id': '1'},
    );
    expect(find.textContaining('统计周期：30 天'), findsOneWidget);

    // taken_rate 为 null：显示“暂无足够记录”，不除零/不显示 NaN
    env.gateway.summaryNullRate = true;
    await tester.tap(find.byKey(const Key('summary_refresh_button')));
    await tester.pumpAndSettle();
    expect(find.text('暂无足够记录'), findsOneWidget);
    expect(find.textContaining('NaN'), findsNothing);

    await tester.scrollUntilVisible(
      find.byKey(const Key('summary_text')),
      250,
      scrollable: find.byType(Scrollable).first,
    );
    expect(find.textContaining('近 30 天共记录已服用 1 次'), findsOneWidget);

    await tester.scrollUntilVisible(
      find.text('按药统计'),
      250,
      scrollable: find.byType(Scrollable).first,
    );
    expect(find.text('按药统计'), findsOneWidget);
    expect(find.text('示例药'), findsOneWidget);
    expect(find.textContaining('已服用 1 · 漏服 0'), findsWidgets);

    await tester.scrollUntilVisible(
      find.text('每日统计'),
      250,
      scrollable: find.byType(Scrollable).first,
    );
    expect(find.text('每日统计'), findsOneWidget);
    expect(find.text('2026-12-23'), findsOneWidget);

    await tester.scrollUntilVisible(
      find.byKey(const Key('summary_disclaimer')),
      250,
      scrollable: find.byType(Scrollable).first,
    );
    expect(find.byKey(const Key('summary_disclaimer')), findsOneWidget);
    expect(find.textContaining('不构成诊断或用药建议'), findsOneWidget);
  });

  testWidgets('摄像头预览按需打开：首页默认不请求，离开/暂停后停止取帧', (WidgetTester tester) async {
    final env = await _pumpApp(tester);
    int snapshotCalls() => env.gateway.calls
        .where((String c) => c == 'GET /api/camera/snapshot.png')
        .length;

    // 首页默认不打开预览：没有任何 camera snapshot 请求。
    expect(snapshotCalls(), 0);

    final entry = find.byKey(const Key('home_camera_preview_button'));
    await tester.scrollUntilVisible(
      entry,
      250,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.ensureVisible(entry);
    await tester.pumpAndSettle();
    await tester.tap(entry);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pump(const Duration(milliseconds: 100));

    expect(find.text('ESP32 实时预览'), findsOneWidget);
    expect(snapshotCalls(), 1);
    expect(find.byKey(const Key('camera_snapshot_image')), findsOneWidget);
    // 只取预览图，不调用识药模型（没有 /api/device/medicine_scan 等额外请求）。
    expect(
      env.gateway.calls.where((String c) => c.contains('medicine_scan')),
      isEmpty,
    );

    // 上一张完成后约 3 秒才取下一张。
    await tester.pump(const Duration(seconds: 3));
    await tester.pump(const Duration(milliseconds: 100));
    expect(snapshotCalls(), 2);

    // App 切到后台时停止自动取帧；回到前台后立即恢复。
    // Flutter 3.50 的 AppLifecycleListener 要求按合法状态机逐级过渡：
    // resumed → inactive → hidden → paused；恢复时反向。
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    await tester.pump();
    await tester.pump(const Duration(seconds: 5));
    expect(snapshotCalls(), 2);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pump(const Duration(milliseconds: 100));
    expect(snapshotCalls(), 3);
    await tester.pump(const Duration(seconds: 3));
    await tester.pump(const Duration(milliseconds: 100));
    expect(snapshotCalls(), 4);

    // 暂停后不再自动取帧。
    await tester.tap(find.byKey(const Key('camera_pause_button')));
    await tester.pump();
    await tester.pump(const Duration(seconds: 5));
    expect(snapshotCalls(), 4);
    expect(find.textContaining('已暂停'), findsOneWidget);

    // 暂停时手动刷新只取一张，并保持暂停（不会重新自动轮询）。
    await tester.tap(find.byKey(const Key('camera_refresh_button')));
    await tester.pump(const Duration(milliseconds: 100));
    expect(snapshotCalls(), 5);
    await tester.pump(const Duration(seconds: 5));
    expect(snapshotCalls(), 5);

    // 继续预览会立刻刷新并恢复每张完成后再等 3 秒的节拍。
    await tester.tap(find.byKey(const Key('camera_pause_button')));
    await tester.pump(const Duration(milliseconds: 100));
    expect(snapshotCalls(), 6);
    await tester.pump(const Duration(seconds: 3));
    await tester.pump(const Duration(milliseconds: 100));
    expect(snapshotCalls(), 7);

    // 离开预览页后停止，不再请求摄像头快照。
    await tester.tap(find.byType(BackButton));
    await tester.pumpAndSettle();
    final afterBack = snapshotCalls();
    await tester.pump(const Duration(seconds: 5));
    expect(snapshotCalls(), afterBack);
  });

  testWidgets('首页到点提醒：显示药名/时间/文本与“知道了”，POST ack 后刷新消失且不写 taken', (
    WidgetTester tester,
  ) async {
    final fake = _FakeReminderNotifications();
    final env = await _pumpApp(
      tester,
      notifications: fake,
      configure: (_FakeGateway g) {
        g.dueReminders.add(
          _dueReminderJson(
            id: 501,
            name: '降压药',
            scheduledTime: '08:00',
            text: '该吃药了，降压药，请按医嘱。',
          ),
        );
      },
    );

    expect(find.byKey(const Key('home_due_reminders_card')), findsOneWidget);
    expect(find.text('用药提醒（1）'), findsOneWidget);
    expect(find.text('该吃药了：降压药'), findsOneWidget);
    expect(find.text('计划时间：08:00'), findsOneWidget);
    expect(find.text('该吃药了，降压药，请按医嘱。'), findsOneWidget);
    expect(find.text('知道了'), findsOneWidget);
    expect(find.textContaining('只关闭提醒，不会记为已服药'), findsOneWidget);
    // 首页拉取 dashboard 后，对新 pending 提醒发一条本地通知（同 id 只一次）。
    expect(fake.initializeCalls, 1);
    expect(fake.shown.map((DueReminder r) => r.id).toList(), <int>[501]);
    expect(fake.shown.single.displayName, '降压药');
    expect(fake.shown.single.timeLabel, '08:00');
    expect(
      env.gateway.calls.where((String c) => c.startsWith('POST /api/events')),
      isEmpty,
    );

    // 点“知道了”：只 POST /api/reminders/ack {"id":501}，不写 taken。
    await tester.tap(find.byKey(const Key('due_reminder_ack_501')));
    await tester.pumpAndSettle();
    final ack = env.gateway.bodies.lastWhere(
      (Map<String, dynamic> b) => b['path'] == '/api/reminders/ack',
    );
    expect(ack['id'], 501);
    expect(ack.containsKey('type'), isFalse);
    expect(
      env.gateway.calls.where((String c) => c == 'POST /api/reminders/ack'),
      hasLength(1),
    );
    expect(env.gateway.dueReminders.single['status'], 'acked');
    expect(env.gateway.events, hasLength(1), reason: '原有 taken 事件数量不变');
    expect(
      env.gateway.calls.where((String c) => c.startsWith('POST /api/events')),
      isEmpty,
    );
    expect(find.byKey(const Key('home_due_reminders_card')), findsNothing);
    expect(find.textContaining('已确认提醒：降压药'), findsOneWidget);
    expect(fake.canceled, <int>[501]);
    // 刷新后的 dashboard 不再有该提醒，也不会重复通知。
    expect(fake.shown.map((DueReminder r) => r.id).toList(), <int>[501]);
  });

  testWidgets('首页到点提醒：只通知新的 pending；同一 reminder id 刷新后不重复', (
    WidgetTester tester,
  ) async {
    final fake = _FakeReminderNotifications();
    final env = await _pumpApp(
      tester,
      notifications: fake,
      configure: (_FakeGateway g) {
        g.dueReminders.addAll(<Map<String, dynamic>>[
          _dueReminderJson(id: 601, name: '药A', scheduledTime: '08:00'),
          _dueReminderJson(id: 602, name: '药B', scheduledTime: '09:00'),
          _dueReminderJson(id: 603, name: '药C', status: 'acked'),
          <String, dynamic>{'id': 604, 'name': '药D', 'status': 'pending'},
        ]);
      },
    );
    expect(fake.shown.map((DueReminder r) => r.id).toList(), <int>[
      601,
      602,
      604,
    ]);
    expect(fake.shown.map((DueReminder r) => r.displayName).toList(), <String>[
      '药A',
      '药B',
      '药D',
    ]);
    expect(find.text('该吃药了：药C'), findsNothing);
    expect(find.text('该吃药了：药D'), findsOneWidget);

    // 下拉刷新：重新拉 dashboard，但同 id 不再发通知。
    final int before = env.gateway.calls
        .where((String c) => c == 'GET /api/dashboard')
        .length;
    await tester.fling(
      find.byType(Scrollable).first,
      const Offset(0, 500),
      1200,
    );
    await tester.pumpAndSettle();
    final int after = env.gateway.calls
        .where((String c) => c == 'GET /api/dashboard')
        .length;
    expect(after, greaterThan(before), reason: '下拉刷新应重新拉取 dashboard');
    expect(fake.shown.map((DueReminder r) => r.id).toList(), <int>[
      601,
      602,
      604,
    ]);
  });

  testWidgets('本地通知：已通知过的 reminder id 重启后仍不重复；新 id 正常通知并持久化', (
    WidgetTester tester,
  ) async {
    final fake = _FakeReminderNotifications();
    await _pumpApp(
      tester,
      notifications: fake,
      initialPrefs: <String, Object>{
        AppState.notifiedReminderPrefsKey: <String>['601'],
      },
      configure: (_FakeGateway g) {
        g.dueReminders.addAll(<Map<String, dynamic>>[
          _dueReminderJson(id: 601, name: '上次已通知的药'),
          _dueReminderJson(id: 602, name: '新提醒的药'),
        ]);
      },
    );
    expect(fake.shown.map((DueReminder r) => r.id).toList(), <int>[602]);
    expect(find.text('该吃药了：上次已通知的药'), findsOneWidget);
    final prefs = await SharedPreferences.getInstance();
    expect(
      prefs.getStringList(AppState.notifiedReminderPrefsKey),
      containsAll(<String>['601', '602']),
    );
  });

  testWidgets('本地通知：初始化/发送异常不阻断首页显示，提醒卡仍可见', (WidgetTester tester) async {
    final fake = _FakeReminderNotifications()
      ..failInitialize = true
      ..failShow = true;
    await _pumpApp(
      tester,
      notifications: fake,
      configure: (_FakeGateway g) {
        g.dueReminders.add(_dueReminderJson(id: 701, name: '降压药'));
      },
    );
    expect(fake.initializeCalls, 1);
    expect(fake.shown, isEmpty);
    expect(find.byKey(const Key('home_due_reminders_card')), findsOneWidget);
    expect(find.text('该吃药了：降压药'), findsOneWidget);
    await tester.scrollUntilVisible(
      find.text('下次服药'),
      200,
      scrollable: find.byType(Scrollable).first,
    );
    expect(find.text('下次服药'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('首页到点提醒：ack 失败弹 SnackBar、卡片保留，可重试成功且不重复通知', (
    WidgetTester tester,
  ) async {
    final fake = _FakeReminderNotifications();
    final env = await _pumpApp(
      tester,
      notifications: fake,
      configure: (_FakeGateway g) {
        g.ackFailuresRemaining = 1;
        g.dueReminders.add(_dueReminderJson(id: 801, name: '降压药'));
      },
    );
    await tester.tap(find.byKey(const Key('due_reminder_ack_801')));
    await tester.pumpAndSettle();
    expect(find.textContaining('确认提醒失败（HTTP 500）'), findsOneWidget);
    expect(find.byKey(const Key('home_due_reminders_card')), findsOneWidget);
    expect(env.gateway.dueReminders.single['status'], 'pending');
    expect(fake.canceled, isEmpty);
    expect(fake.shown.map((DueReminder r) => r.id).toList(), <int>[801]);
    expect(
      env.gateway.calls.where((String c) => c.startsWith('POST /api/events')),
      isEmpty,
    );

    await tester.tap(find.byKey(const Key('due_reminder_ack_801')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('home_due_reminders_card')), findsNothing);
    expect(env.gateway.dueReminders.single['status'], 'acked');
    expect(fake.canceled, <int>[801]);
    expect(fake.shown.map((DueReminder r) => r.id).toList(), <int>[801]);
  });

  testWidgets('首页到点提醒：320 宽窄屏长药名/长文本不溢出，确认按钮可用', (WidgetTester tester) async {
    await tester.binding.setSurfaceSize(const Size(320, 780));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final fake = _FakeReminderNotifications();
    await _pumpApp(
      tester,
      notifications: fake,
      configure: (_FakeGateway g) {
        g.dueReminders.add(
          _dueReminderJson(
            id: 901,
            name: '苯磺酸氨氯地平片（超长药品名称，用于验证 320 像素窄屏自动换行）',
            text: '该吃药了，请按医嘱服用。这是一段很长的提醒文本，用来检查窄屏不会出现 RenderFlex 溢出问题。',
          ),
        );
      },
    );
    expect(tester.takeException(), isNull);
    expect(find.byKey(const Key('home_due_reminders_card')), findsOneWidget);
    final ackButton = find.byKey(const Key('due_reminder_ack_901'));
    await tester.scrollUntilVisible(
      ackButton,
      200,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.ensureVisible(ackButton);
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    await tester.tap(ackButton);
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('home_due_reminders_card')), findsNothing);
    expect(fake.canceled, <int>[901]);
    expect(tester.takeException(), isNull);
  });

  testWidgets('切到药品/设置等其他 tab：外壳仍每 3 秒轮询并弹到点本地通知', (
    WidgetTester tester,
  ) async {
    final _FakeReminderNotifications notifications =
        _FakeReminderNotifications();
    final env = await _pumpApp(
      tester,
      notifications: notifications,
      autoRefresh: true,
    );
    int dashCalls() => env.gateway.calls
        .where((String c) => c == 'GET /api/dashboard')
        .length;

    // 切到药品页：首页被销毁，由 RootShell 的外壳轮询接力。
    await tester.tap(find.text('药品'));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('add_medicine_button')), findsOneWidget);

    env.gateway.dueReminders.add(_dueReminderJson(id: 901));
    final int beforeMedicineTab = dashCalls();
    await tester.pump(const Duration(seconds: 3));
    await tester.pumpAndSettle();
    expect(dashCalls(), greaterThan(beforeMedicineTab));
    expect(
      notifications.shown.map((DueReminder r) => r.id),
      contains(901),
    );
    // 轮询只发本地通知，不把用户从当前 tab 强制带走。
    expect(find.byKey(const Key('add_medicine_button')), findsOneWidget);

    // 设置页同样继续轮询（不是只有首页才有定时器）。
    await tester.tap(find.text('设置'));
    await tester.pumpAndSettle();
    env.gateway.dueReminders.add(_dueReminderJson(id: 902));
    final int beforeSettingsTab = dashCalls();
    await tester.pump(const Duration(seconds: 3));
    await tester.pumpAndSettle();
    expect(dashCalls(), greaterThan(beforeSettingsTab));
    expect(
      notifications.shown.map((DueReminder r) => r.id),
      contains(902),
    );

    // 清理 RootShell 的全局轮询定时器。
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
  });

  testWidgets('AI 对话：source=voice 显示“语音提问/语音回复”标签；旧数据与文字消息不显示', (
    WidgetTester tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(400, 1200));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final env = await _pumpApp(
      tester,
      configure: (_FakeGateway g) {
        g.chatMessages.addAll(<Map<String, dynamic>>[
          <String, dynamic>{
            'id': 1,
            'user_id': 1,
            'role': 'user',
            'content': '语音问：今天吃药了吗？',
            'created_at': '2026-12-26T08:00:00+08:00',
            'source': 'voice',
          },
          <String, dynamic>{
            'id': 2,
            'user_id': 1,
            'role': 'assistant',
            'content': '语音答：今天还没有记录。',
            'created_at': '2026-12-26T08:00:02+08:00',
            'source': 'voice',
          },
          <String, dynamic>{
            'id': 3,
            'user_id': 1,
            'role': 'user',
            'content': '旧数据没有 source',
            'created_at': '2026-12-26T08:01:00+08:00',
          },
          <String, dynamic>{
            'id': 4,
            'user_id': 1,
            'role': 'assistant',
            'content': '文字回复',
            'created_at': '2026-12-26T08:01:02+08:00',
            'source': 'text',
          },
        ]);
      },
    );
    await tester.scrollUntilVisible(
      find.byKey(const Key('home_chat_button')),
      250,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.tap(find.byKey(const Key('home_chat_button')));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);

    // 两条语音消息各有清晰标签与图标。
    expect(find.text('语音提问'), findsOneWidget);
    expect(find.text('语音回复'), findsOneWidget);
    expect(find.byIcon(Icons.mic_rounded), findsOneWidget);
    expect(find.byIcon(Icons.record_voice_over_rounded), findsOneWidget);
    expect(
      find.descendant(
        of: find.byKey(const Key('chat_message_1')),
        matching: find.text('语音提问'),
      ),
      findsOneWidget,
    );
    expect(
      find.descendant(
        of: find.byKey(const Key('chat_message_2')),
        matching: find.text('语音回复'),
      ),
      findsOneWidget,
    );
    expect(
      find.descendant(
        of: find.byKey(const Key('chat_message_1')),
        matching: find.text('我'),
      ),
      findsOneWidget,
    );
    expect(
      find.descendant(
        of: find.byKey(const Key('chat_message_2')),
        matching: find.text('AI 助手'),
      ),
      findsOneWidget,
    );
    expect(find.byKey(const Key('chat_voice_label_1')), findsOneWidget);
    expect(find.byKey(const Key('chat_voice_label_2')), findsOneWidget);

    // 旧数据（无 source）与 source=text 不显示语音标签。
    for (final int id in <int>[3, 4]) {
      final bubble = find.byKey(Key('chat_message_$id'));
      expect(bubble, findsOneWidget);
      expect(
        find.descendant(of: bubble, matching: find.text('语音提问')),
        findsNothing,
      );
      expect(
        find.descendant(of: bubble, matching: find.text('语音回复')),
        findsNothing,
      );
      expect(find.byKey(Key('chat_voice_label_$id')), findsNothing);
    }

    // 通过输入框发送文字：本地追加/刷新后的文字消息仍不带语音标签。
    await tester.enterText(
      find.byKey(const Key('chat_input_field')),
      '新发的文字消息',
    );
    await tester.tap(find.byKey(const Key('chat_send_button')));
    await tester.pumpAndSettle();
    expect(find.text('新发的文字消息'), findsOneWidget);
    expect(find.text('语音提问'), findsOneWidget);
    expect(find.text('语音回复'), findsOneWidget);
    expect(find.byIcon(Icons.mic_rounded), findsOneWidget);
    expect(env.gateway.chatMessages, hasLength(6));
    expect(tester.takeException(), isNull);
  });
}
