import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:material_ui/material_ui.dart';
import 'package:medbox_app/api/api_client.dart';
import 'package:medbox_app/app_state.dart';
import 'package:medbox_app/main.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 内存版假网关：按 API_CONTRACT.md v0.2 返回固定/可变数据，记录收到的请求。
/// 支持多用户（每个 user_id 独立的药品/回收站/事件/对话数据）、chat 失败注入与 summary 空占比。
class _FakeGateway {
  _FakeGateway() {
    _medicinesByUser[1] = <Map<String, dynamic>>[
      <String, dynamic>{
        'id': 1,
        'user_id': 1,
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
  bool summaryNullRate = false;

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
        if (body?['active'] != null) meds[idx]['active'] = body!['active'];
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
      };
      final String reply = '收到：$message。AI 只做用药提醒与记录。';
      final Map<String, dynamic> assistantMessage = <String, dynamic>{
        'id': nextId++,
        'user_id': uid,
        'role': 'assistant',
        'content': reply,
        'created_at': now,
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

Future<({_FakeGateway gateway, AppState appState})> _pumpApp(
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
  return (gateway: gateway, appState: appState);
}

void main() {
  testWidgets('首页显示下次服药/设备状态/今日记录，并可切换到药品、记录、设置页', (WidgetTester tester) async {
    final env = await _pumpApp(tester);

    expect(find.text('下次服药'), findsOneWidget);
    expect(find.text('示例药'), findsWidgets);
    expect(find.text('规格：100mg'), findsOneWidget);
    expect(find.text('模拟设备（MOCK）'), findsOneWidget);
    expect(find.text('在线'), findsOneWidget);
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
    expect(find.text('连接提示'), findsOneWidget);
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

    final openButton = find.widgetWithText(FilledButton, '开盖');
    await tester.ensureVisible(openButton);
    await tester.tap(openButton);
    await tester.pumpAndSettle();
    expect(find.text('确认打开药盒？'), findsOneWidget);

    await tester.tap(find.text('确认开盖'));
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
    expect(find.textContaining('药盒已打开'), findsOneWidget);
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

    // 不填名称直接保存 → 表单校验拦截
    await tester.tap(find.byKey(const Key('add_save_button')));
    await tester.pumpAndSettle();
    expect(find.text('请输入药品名称'), findsOneWidget);
    expect(
      env.gateway.bodies.where(
        (Map<String, dynamic> b) => b['path'] == '/api/medicines',
      ),
      isEmpty,
    );

    await tester.enterText(find.byKey(const Key('add_name_field')), '阿司匹林肠溶片');
    await tester.enterText(find.byKey(const Key('add_spec_field')), '100mg');
    await tester.enterText(
      find.byKey(const Key('add_usage_field')),
      '每日一次，每次 1 片',
    );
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
    expect(sent['active'], isTrue);
    expect(sent['user_id'], 1);
    // 未设置时间：只保存、不参与提醒（不默认 08:00）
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
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    await tester.pump();
    await tester.pump(const Duration(seconds: 5));
    expect(snapshotCalls(), 2);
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
}
