import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:material_ui/material_ui.dart';
import 'package:medbox_app/api/api_client.dart';
import 'package:medbox_app/app_state.dart';
import 'package:medbox_app/main.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 只覆盖首页需要的假网关：dashboard（servo_states / environment /
/// environment_alerts / slot_names / medicines）、POST /api/device/servo、
/// PUT /api/slot_names、设备状态与用药人。
class _FakeGateway {
  bool servoSupported = true;
  bool servoFails = false;
  bool dashboardFails = false;
  String deviceMode = 'mock';
  Map<String, dynamic>? environment;
  List<Map<String, dynamic>> servoStates = <Map<String, dynamic>>[];
  List<Map<String, dynamic>> environmentAlerts = <Map<String, dynamic>>[];
  Map<int, String> slotNames = <int, String>{1: '左仓', 2: '中仓', 3: '右仓'};
  List<Map<String, dynamic>> medicines = <Map<String, dynamic>>[];

  final List<String> calls = <String>[];
  final List<Map<String, dynamic>> bodies = <Map<String, dynamic>>[];
  final List<Uri> urls = <Uri>[];

  http.Response _json(Map<String, dynamic> body, [int status = 200]) {
    return http.Response(
      jsonEncode(body),
      status,
      headers: <String, String>{
        'content-type': 'application/json; charset=utf-8',
      },
    );
  }

  Map<String, dynamic> get _device => <String, dynamic>{
    'id': 'medbox-01',
    'lid': 'closed',
    'online': true,
    'mode': deviceMode,
    'last_seen': '2026-12-25T10:00:00+08:00',
  };

  List<Map<String, dynamic>> _slotNameItems() => <Map<String, dynamic>>[
    for (final int slot in <int>[1, 2, 3])
      <String, dynamic>{'slot': slot, 'name': slotNames[slot] ?? ''},
  ];

  Future<http.Response> handle(http.Request request) async {
    final String path = request.url.path;
    final String method = request.method;
    calls.add('$method $path');
    urls.add(request.url);

    Map<String, dynamic>? body;
    if (request.body.isNotEmpty && method != 'GET' && method != 'DELETE') {
      try {
        final dynamic decoded = jsonDecode(request.body);
        if (decoded is Map) {
          body = Map<String, dynamic>.from(decoded);
          bodies.add(<String, dynamic>{'path': path, ...body});
        }
      } catch (_) {
        // 非 JSON 请求体忽略。
      }
    }

    if (path == '/api/users') {
      return _json(<String, dynamic>{
        'ok': true,
        'items': <Map<String, dynamic>>[
          <String, dynamic>{'id': 1, 'name': '张三', 'relation': '本人'},
        ],
        'default_user_id': 1,
      });
    }

    if (path == '/api/dashboard') {
      if (dashboardFails) {
        return _json(<String, dynamic>{'ok': false, 'error': '模拟网关不可达'}, 503);
      }
      final Map<String, dynamic> payload = <String, dynamic>{
        'ok': true,
        'device': _device,
        'medicines_count': medicines.length,
        'next': null,
        'today_events': <dynamic>[],
      };
      if (servoSupported) {
        payload['servo_states'] = servoStates;
        payload['environment'] = environment;
        payload['environment_alerts'] = environmentAlerts;
        payload['slot_names'] = _slotNameItems();
        payload['last_face_checkin'] = null;
      }
      return _json(payload);
    }

    if (path == '/api/medicines' && method == 'GET') {
      return _json(<String, dynamic>{
        'ok': true,
        'items': medicines
            .where((Map<String, dynamic> m) => m['deleted_at'] == null)
            .toList(),
      });
    }

    if (path == '/api/device/servo' && method == 'POST') {
      if (!servoSupported) {
        return _json(<String, dynamic>{'ok': false, 'error': '接口不存在'}, 404);
      }
      if (servoFails) {
        return _json(<String, dynamic>{
          'ok': false,
          'error': '舵机命令入队失败：设备未连接',
        }, 503);
      }
      return _json(<String, dynamic>{'ok': true, 'command_id': 77});
    }

    if (path == '/api/slot_names' && method == 'PUT') {
      final List<dynamic> raw = (body?['items'] as List<dynamic>?) ?? <dynamic>[];
      for (final dynamic item in raw) {
        if (item is Map) {
          final int? slot = int.tryParse('${item['slot']}');
          if (slot != null && slot >= 1 && slot <= 3) {
            slotNames[slot] = '${item['name'] ?? ''}'.trim();
          }
        }
      }
      return _json(<String, dynamic>{'ok': true, 'items': _slotNameItems()});
    }

    if (path == '/api/device/state') {
      return _json(<String, dynamic>{'ok': true, 'device': _device});
    }

    return _json(<String, dynamic>{'ok': false, 'error': '接口不存在'}, 404);
  }
}

Future<_FakeGateway> _pumpApp(
  WidgetTester tester, {
  _FakeGateway? gateway,
}) async {
  SharedPreferences.setMockInitialValues(<String, Object>{});
  final _FakeGateway fake = gateway ?? _FakeGateway();
  final AppState appState = AppState(
    api: ApiClient(
      baseUrl: 'http://192.168.43.1:8000',
      client: MockClient(fake.handle),
    ),
  );
  await appState.load();
  await tester.pumpWidget(MedboxApp(appState: appState));
  await tester.pumpAndSettle();
  return fake;
}

Future<void> _scrollTo(WidgetTester tester, Finder finder) async {
  await tester.scrollUntilVisible(
    finder,
    240,
    scrollable: find.byType(Scrollable).first,
  );
  await tester.ensureVisible(finder);
  await tester.pumpAndSettle();
}

_FakeGateway _fullGateway() {
  return _FakeGateway()
    ..servoStates = <Map<String, dynamic>>[
      <String, dynamic>{
        'slot': 1,
        'state': 'closed',
        'angle': 0,
        'updated_at': '2026-12-25T10:00:00+08:00',
      },
      <String, dynamic>{
        'slot': 2,
        'state': 'open',
        'angle': 90,
        'updated_at': '2026-12-25T10:01:00+08:00',
      },
      <String, dynamic>{'slot': 3, 'state': 'closed', 'angle': 0},
    ]
    ..medicines = <Map<String, dynamic>>[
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
      <String, dynamic>{
        'id': 2,
        'user_id': 1,
        'slot': 2,
        'name': '维生素C',
        'spec': '100mg',
        'usage': '每日一次',
        'times': <String>['20:00'],
        'active': true,
        'created_at': '2026-12-23T08:00:00+08:00',
        'deleted_at': null,
      },
      <String, dynamic>{
        'id': 3,
        'user_id': 1,
        'slot': 3,
        'name': '胃药',
        'spec': '10mg',
        'usage': '饭后服用',
        'times': <String>['12:00'],
        'active': true,
        'created_at': '2026-12-23T08:00:00+08:00',
        'deleted_at': null,
      },
    ]
    ..environment = <String, dynamic>{
      'temp_c': 22.5,
      'humidity_pct': 48,
      'alert': false,
      'reasons': <dynamic>[],
      'updated_at': '2026-12-25T10:00:00+08:00',
      'thresholds': <String, dynamic>{
        'temp_min_c': 2,
        'temp_max_c': 30,
        'humidity_min_pct': 20,
        'humidity_max_pct': 70,
      },
    }
    ..environmentAlerts = <Map<String, dynamic>>[
      <String, dynamic>{
        'id': 3,
        'kind': 'temp_high',
        'message': '温度 31.5 ℃ 超过上限 25.0 ℃',
        'created_at': '2026-12-25T10:01:00+08:00',
      },
      <String, dynamic>{
        'id': 2,
        'kind': 'humidity_high',
        'message': '湿度 72.0 % 超过上限 70.0 %',
        'created_at': '2026-12-25T09:50:00+08:00',
      },
      <String, dynamic>{
        'id': 1,
        'kind': 'temp_low',
        'message': '温度 8.0 ℃ 低于下限 15.0 ℃',
        'created_at': '2026-12-25T08:00:00+08:00',
      },
      <String, dynamic>{
        'id': 0,
        'kind': 'temp_high',
        'message': '更早的一条告警不应显示',
        'created_at': '2026-12-24T20:00:00+08:00',
      },
    ];
}

void main() {
  testWidgets('首页：状态标签、三仓一行+药品映射、温湿度摘要单行/展开', (
    WidgetTester tester,
  ) async {
    await _pumpApp(tester, gateway: _fullGateway());
    // 顶部只留状态标签，不再直接显示网关 URL。
    expect(find.byKey(const Key('home_gateway_status_badge')), findsOneWidget);
    expect(find.text('● 演示模式（Mock）'), findsOneWidget);
    expect(find.textContaining('http://192.168.43.1'), findsNothing);

    await _scrollTo(tester, find.byKey(const Key('home_servo_card')));
    final Finder servoCard = find.byKey(const Key('home_servo_card'));
    expect(servoCard, findsOneWidget);
    Finder inServo(String text) =>
        find.descendant(of: servoCard, matching: find.text(text));
    expect(inServo('左仓'), findsOneWidget);
    expect(inServo('中仓'), findsOneWidget);
    expect(inServo('右仓'), findsOneWidget);
    expect(inServo('已关'), findsNWidgets(2));
    expect(inServo('已开'), findsOneWidget);
    // 仓位对应药品
    expect(inServo('示例药'), findsOneWidget);
    expect(inServo('维生素C'), findsOneWidget);
    expect(inServo('胃药'), findsOneWidget);
    // 每仓只显示一个按钮：左关=打开、中开=关闭、右关=打开
    expect(find.byKey(const Key('servo_open_1')), findsOneWidget);
    expect(find.byKey(const Key('servo_close_2')), findsOneWidget);
    expect(find.byKey(const Key('servo_open_3')), findsOneWidget);
    expect(find.byKey(const Key('servo_close_1')), findsNothing);

    await _scrollTo(tester, find.byKey(const Key('home_environment_card')));
    expect(find.byKey(const Key('home_environment_card')), findsOneWidget);
    expect(find.textContaining('22.5'), findsOneWidget);
    expect(find.textContaining('48%'), findsOneWidget);
    expect(find.text('正常'), findsOneWidget);
    // 未展开前不显示阈值/告警
    expect(find.textContaining('设定范围'), findsNothing);
    expect(find.textContaining('最近告警'), findsNothing);
    expect(find.text('尚未上报'), findsNothing);
    expect(find.textContaining('null'), findsNothing);

    await tester.tap(find.byKey(const Key('home_environment_summary')));
    await tester.pumpAndSettle();
    await _scrollTo(tester, find.textContaining('设定范围'));
    expect(find.text('温度 2 ~ 30 ℃；湿度 20 ~ 70 %'), findsOneWidget);
    expect(find.textContaining('最近告警'), findsOneWidget);
    await _scrollTo(tester, find.text('温度 31.5 ℃ 超过上限 25.0 ℃'));
    expect(find.text('更早的一条告警不应显示'), findsNothing);
    expect(find.text('共 4 条告警，仅显示最近 3 条。'), findsOneWidget);
    expect(find.byKey(const Key('environment_alert_banner')), findsNothing);

  });

  testWidgets('温湿度无读数：只显示“未接传感器 · 暂无读数”，不重复/不写 null', (
    WidgetTester tester,
  ) async {
    final _FakeGateway gateway = _FakeGateway()
      ..servoStates = <Map<String, dynamic>>[
        <String, dynamic>{'slot': 1, 'state': 'closed', 'angle': 0},
        <String, dynamic>{'slot': 2, 'state': 'closed', 'angle': 0},
        <String, dynamic>{'slot': 3, 'state': 'closed', 'angle': 0},
      ];
    await _pumpApp(tester, gateway: gateway);
    await _scrollTo(tester, find.byKey(const Key('home_environment_card')));
    expect(find.text('未接传感器 · 暂无读数'), findsOneWidget);
    expect(find.text('尚未上报'), findsNothing);
    expect(find.textContaining('null'), findsNothing);
    expect(find.textContaining('尚未上报'), findsNothing);
    expect(find.textContaining('设定范围'), findsNothing);
    expect(find.textContaining('最近告警'), findsNothing);
  });

  testWidgets('点击仓位按钮：POST /api/device/servo 的 slot/action 正确，提示新播报文案', (
    WidgetTester tester,
  ) async {
    final _FakeGateway gateway = await _pumpApp(tester, gateway: _fullGateway());

    final Finder openLeft = find.byKey(const Key('servo_open_1'));
    await _scrollTo(tester, openLeft);
    await tester.tap(openLeft);
    await tester.pumpAndSettle();

    final List<Map<String, dynamic>> sent = gateway.bodies
        .where((Map<String, dynamic> b) => b['path'] == '/api/device/servo')
        .toList();
    expect(sent, hasLength(1));
    expect(sent.single['slot'], 1);
    expect(sent.single['action'], 'open');
    expect(sent.single.keys.toSet(), <String>{'path', 'slot', 'action'});
    expect(find.textContaining('已发送“打开左仓”命令'), findsOneWidget);
    expect(find.textContaining('功放会播报“左仓已打开”'), findsOneWidget);
    // 只提示已发送，不本地把状态改成已打开
    final Finder servoCard = find.byKey(const Key('home_servo_card'));
    expect(
      find.descendant(of: servoCard, matching: find.text('已开')),
      findsOneWidget,
    );

    final Finder closeMiddle = find.byKey(const Key('servo_close_2'));
    await _scrollTo(tester, closeMiddle);
    await tester.tap(closeMiddle);
    await tester.pumpAndSettle();
    final List<Map<String, dynamic>> sent2 = gateway.bodies
        .where((Map<String, dynamic> b) => b['path'] == '/api/device/servo')
        .toList();
    expect(sent2, hasLength(2));
    expect(sent2.last['slot'], 2);
    expect(sent2.last['action'], 'close');
    expect(find.textContaining('已发送“关闭中仓”命令'), findsOneWidget);
  });

  testWidgets('仓位管理：改名保存 PUT /api/slot_names，首页与药品映射使用新名称', (
    WidgetTester tester,
  ) async {
    final _FakeGateway gateway = await _pumpApp(tester, gateway: _fullGateway());
    final Finder field1 = find.byKey(const Key('slot_name_field_1'));
    await _scrollTo(tester, field1);
    await tester.enterText(field1, '降压药');
    await tester.pumpAndSettle();
    expect(find.text('未保存'), findsOneWidget);

    final Finder save = find.byKey(const Key('slot_names_save_button'));
    await _scrollTo(tester, save);
    await tester.tap(save);
    await tester.pumpAndSettle();

    final List<Map<String, dynamic>> puts = gateway.bodies
        .where((Map<String, dynamic> b) => b['path'] == '/api/slot_names')
        .toList();
    expect(puts, hasLength(1));
    final List<dynamic> items = puts.single['items'] as List<dynamic>;
    expect(items, hasLength(3));
    expect(
      items.map((dynamic e) => (e as Map)['name']).toList(),
      <String>['降压药', '中仓', '右仓'],
    );
    expect(find.textContaining('仓位名称已保存'), findsOneWidget);

    final Finder servoCard = find.byKey(const Key('home_servo_card'));
    // 保存后可能停在页面下方；先滚回顶部再找伺服卡片。
    await tester.fling(
      find.byType(Scrollable).first,
      const Offset(0, 2400),
      2500,
    );
    await tester.pumpAndSettle();
    await _scrollTo(tester, servoCard);
    expect(
      find.descendant(of: servoCard, matching: find.text('降压药')),
      findsOneWidget,
    );
    expect(
      find.descendant(of: servoCard, matching: find.text('示例药')),
      findsOneWidget,
    );
  });

  testWidgets('舵机命令失败弹中文 SnackBar，不显示“已发送”', (
    WidgetTester tester,
  ) async {
    final _FakeGateway gateway = _fullGateway()..servoFails = true;
    await _pumpApp(tester, gateway: gateway);
    final Finder openLeft = find.byKey(const Key('servo_open_1'));
    await _scrollTo(tester, openLeft);
    await tester.tap(openLeft);
    await tester.pumpAndSettle();
    expect(find.textContaining('舵机命令入队失败：设备未连接'), findsOneWidget);
    expect(find.textContaining('已发送“打开左仓”命令'), findsNothing);
  });

  testWidgets('旧版网关没有 servo_states：不显示按钮、给降级文案', (
    WidgetTester tester,
  ) async {
    final _FakeGateway gateway = _FakeGateway()
      ..servoSupported = false
      ..environment = null
      ..medicines = <Map<String, dynamic>>[];
    await _pumpApp(tester, gateway: gateway);
    await _scrollTo(tester, find.byKey(const Key('home_servo_card')));
    expect(find.textContaining('servo_states 为空'), findsOneWidget);
    expect(find.byKey(const Key('servo_open_1')), findsNothing);
    expect(find.byKey(const Key('servo_close_1')), findsNothing);
    // 没有 environment 字段时也不显示 null/尚未上报
    await _scrollTo(tester, find.byKey(const Key('home_environment_card')));
    expect(find.text('未接传感器 · 暂无读数'), findsOneWidget);
    expect(find.textContaining('null'), findsNothing);
  });

  testWidgets('环境告警：摘要显示超出范围，点开显示告警横幅，不常驻阈值', (
    WidgetTester tester,
  ) async {
    final _FakeGateway gateway = _fullGateway()
      ..environment = <String, dynamic>{
        'temp_c': 31.5,
        'humidity_pct': 72,
        'alert': true,
        'reasons': <dynamic>['温度 31.5 ℃ 高于上限 30.0 ℃', '湿度 72.0 % 高于上限 70.0 %'],
        'updated_at': '2026-12-25T10:00:00+08:00',
        'thresholds': <String, dynamic>{
          'temp_min_c': 2,
          'temp_max_c': 30,
          'humidity_min_pct': 20,
          'humidity_max_pct': 70,
        },
      };
    await _pumpApp(tester, gateway: gateway);
    await _scrollTo(tester, find.byKey(const Key('home_environment_card')));
    expect(find.text('超出范围'), findsOneWidget);
    expect(find.textContaining('31.5'), findsOneWidget);
    expect(find.byKey(const Key('environment_alert_banner')), findsNothing);
    await tester.tap(find.byKey(const Key('home_environment_summary')));
    await tester.pumpAndSettle();
    await _scrollTo(tester, find.byKey(const Key('environment_alert_banner')));
    expect(find.byKey(const Key('environment_alert_banner')), findsOneWidget);
    expect(
      find.textContaining('环境超出设定范围，请检查药盒存放环境（非诊断）'),
      findsOneWidget,
    );
  });

  testWidgets('离线状态标签与网关详情', (WidgetTester tester) async {
    final _FakeGateway offline = _FakeGateway()..dashboardFails = true;
    await _pumpApp(tester, gateway: offline);
    expect(find.text('● 离线'), findsOneWidget);
    expect(find.textContaining('无法加载首页'), findsOneWidget);
    expect(find.textContaining('http://192.168.43.1'), findsNothing);
    await tester.tap(find.byKey(const Key('home_gateway_status_badge')));
    await tester.pumpAndSettle();
    expect(find.text('网关与连接'), findsOneWidget);
    expect(find.text('http://192.168.43.1:8000'), findsOneWidget);
    expect(find.text('网关地址'), findsOneWidget);
    expect(find.text('药盒设备信息'), findsOneWidget);
    expect(find.text('设备模式'), findsNothing);
    await tester.tap(find.byKey(const Key('home_gateway_details_close')));
    await tester.pumpAndSettle();
  });

  testWidgets('已连接状态标签与网关详情（真实设备模式）', (WidgetTester tester) async {
    final _FakeGateway connected = _fullGateway()..deviceMode = 'device';
    await _pumpApp(tester, gateway: connected);
    expect(find.text('● 已连接'), findsOneWidget);
    await tester.tap(find.byKey(const Key('home_gateway_status_badge')));
    await tester.pumpAndSettle();
    expect(find.text('药盒设备信息'), findsOneWidget);
    await tester.tap(find.byKey(const Key('home_gateway_details_close')));
    await tester.pumpAndSettle();
    // 设备详情现在只在设置页。
    await tester.tap(find.text('设置'));
    await tester.pumpAndSettle();
    await _scrollTo(tester, find.byKey(const Key('settings_device_card')));
    expect(find.text('药盒设备'), findsOneWidget);
    expect(find.textContaining('真机（S3）'), findsOneWidget);
  });

  testWidgets('320px 窄屏首页不溢出（三仓一行 + 温湿度告警）', (WidgetTester tester) async {
    await tester.binding.setSurfaceSize(const Size(320, 900));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final _FakeGateway gateway = _fullGateway()
      ..environment = <String, dynamic>{
        'temp_c': 31.5,
        'humidity_pct': 72,
        'alert': true,
        'reasons': <dynamic>['温度 31.5 ℃ 高于上限 30.0 ℃'],
        'updated_at': '2026-12-25T10:00:00+08:00',
        'thresholds': <String, dynamic>{
          'temp_min_c': 2,
          'temp_max_c': 30,
          'humidity_min_pct': 20,
          'humidity_max_pct': 70,
        },
      };
    await _pumpApp(tester, gateway: gateway);
    await _scrollTo(tester, find.byKey(const Key('home_servo_card')));
    expect(tester.takeException(), isNull);
    await _scrollTo(tester, find.byKey(const Key('home_slot_manage_card')));
    expect(tester.takeException(), isNull);
    await _scrollTo(tester, find.byKey(const Key('home_environment_card')));
    await tester.tap(find.byKey(const Key('home_environment_summary')));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.byKey(const Key('environment_alert_banner')), findsOneWidget);
  });

  testWidgets('首页自上而下：下次服药 → AI 用药助手 → 药仓打开 → 快捷操作；设备卡已移走', (
    WidgetTester tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(430, 2600));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await _pumpApp(tester, gateway: _fullGateway());
    final List<Key> order = <Key>[
      const Key('home_next_dose_card'),
      const Key('home_assistant_card'),
      const Key('home_servo_card'),
      const Key('home_actions_card'),
    ];
    final List<double> ys = <double>[];
    for (final Key key in order) {
      expect(find.byKey(key), findsOneWidget, reason: '缺少卡片 $key');
      ys.add(tester.getTopLeft(find.byKey(key)).dy);
    }
    expect(ys[0] < ys[1] && ys[1] < ys[2] && ys[2] < ys[3], isTrue,
        reason: '卡片顺序应为 下次服药→AI 用药助手→药仓打开→快捷操作，实际 y=$ys');
    // 药盒设备信息只在设置页；首页不再出现设备卡。
    expect(find.byKey(const Key('settings_device_card')), findsNothing);
    expect(find.text('药盒设备'), findsNothing);
    expect(find.byKey(const Key('home_servo_card')), findsOneWidget);
    expect(find.text('药仓打开'), findsOneWidget);
  });

  testWidgets('开启 autoRefresh 后首页每 3 秒轮询 dashboard（到点提醒能自动出现）', (
    WidgetTester tester,
  ) async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    final _FakeGateway gateway = _fullGateway();
    final AppState appState = AppState(
      api: ApiClient(
        baseUrl: 'http://192.168.43.1:8000',
        client: MockClient(gateway.handle),
      ),
    );
    appState.autoRefreshEnabled = true;
    await appState.load();
    await tester.pumpWidget(MedboxApp(appState: appState));
    await tester.pumpAndSettle();
    int dashCalls() =>
        gateway.calls.where((String c) => c == 'GET /api/dashboard').length;
    expect(dashCalls(), 1);

    await tester.pump(const Duration(seconds: 3));
    await tester.pumpAndSettle();
    expect(dashCalls(), greaterThanOrEqualTo(2));

    // 轮询拿到新的温湿度后，摘要行随之更新（无需手动下拉）。
    gateway.environment = <String, dynamic>{
      'temp_c': 26.5,
      'humidity_pct': 49,
      'alert': false,
      'reasons': <dynamic>[],
      'updated_at': '2026-12-25T10:05:00+08:00',
      'thresholds': <String, dynamic>{
        'temp_min_c': 2,
        'temp_max_c': 30,
        'humidity_min_pct': 20,
        'humidity_max_pct': 70,
      },
    };
    await tester.pump(const Duration(seconds: 3));
    await tester.pumpAndSettle();
    await _scrollTo(tester, find.byKey(const Key('home_environment_card')));
    expect(find.textContaining('26.5'), findsOneWidget);
    expect(find.textContaining('49%'), findsOneWidget);

    // 清理首页轮询定时器，避免影响后续测试。
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
  });
}
