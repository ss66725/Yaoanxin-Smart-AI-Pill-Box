import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:material_ui/material_ui.dart';
import 'package:medbox_app/api/api_client.dart';
import 'package:medbox_app/app_state.dart';
import 'package:medbox_app/main.dart';
import 'package:medbox_app/widgets/state_views.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 只覆盖首页需要的假网关：dashboard（servo_states / environment /
/// environment_alerts）、POST /api/device/servo、设备状态与用药人。
///
/// [servoSupported] 为 false 时模拟旧版网关：dashboard 完全不返回这三个字段，
/// 且 /api/device/servo 返回 404。
class _FakeGateway {
  bool servoSupported = true;
  bool servoFails = false;
  Map<String, dynamic>? environment;
  List<Map<String, dynamic>> servoStates = <Map<String, dynamic>>[];
  List<Map<String, dynamic>> environmentAlerts = <Map<String, dynamic>>[];
  Map<String, dynamic>? lastFaceCheckin;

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
    'mode': 'mock',
    'last_seen': '2026-12-25T10:00:00+08:00',
  };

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
        // 非 JSON 请求体忽略。
      }
    }

    if (path == '/api/health') {
      return _json(<String, dynamic>{
        'ok': true,
        'version': '0.3.0',
        'mock_device': true,
        'tokenhub_mock': true,
      });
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
      final Map<String, dynamic> payload = <String, dynamic>{
        'ok': true,
        'device': _device,
        'medicines_count': 0,
        'next': null,
        'today_events': <dynamic>[],
      };
      if (servoSupported) {
        payload['servo_states'] = servoStates;
        payload['environment'] = environment;
        payload['environment_alerts'] = environmentAlerts;
        payload['last_face_checkin'] = lastFaceCheckin;
      }
      return _json(payload);
    }

    if (path == '/api/device/state') {
      return _json(<String, dynamic>{'ok': true, 'device': _device});
    }

    if (path == '/api/device/servo' && method == 'POST') {
      if (!servoSupported) {
        return _json(<String, dynamic>{'ok': false, 'error': '接口不存在'}, 404);
      }
      if (servoFails) {
        return _json(<String, dynamic>{
          'ok': false,
          'error': '舵机命令入队失败：设备未连接',
        }, 500);
      }
      return _json(<String, dynamic>{'ok': true, 'command_id': 77});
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
        'state': 'open',
        'angle': 90,
        'updated_at': '2026-12-25T10:00:00+08:00',
      },
      <String, dynamic>{'slot': 2, 'state': 'closed', 'angle': 0},
      <String, dynamic>{'slot': 3, 'state': 'closed', 'angle': 180},
    ]
    ..environment = <String, dynamic>{
      'temp_c': 31.5,
      'humidity_pct': 72,
      'alert': true,
      'reasons': <dynamic>['温度 31.5 ℃ 高于上限 25.0 ℃', '湿度 72.0 % 高于上限 70.0 %'],
      'updated_at': '2026-12-25T10:00:00+08:00',
      'thresholds': <String, dynamic>{
        'temp_min_c': 15,
        'temp_max_c': 25,
        'humidity_min_pct': 40,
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
  testWidgets('首页显示药盒三仓（state/角度）与温湿度（读数/阈值/告警）', (WidgetTester tester) async {
    final _FakeGateway gateway = await _pumpApp(
      tester,
      gateway: _fullGateway(),
    );

    // 三仓卡片
    await _scrollTo(tester, find.text('药盒三仓'));
    final Finder servoCard = find.byKey(const Key('home_servo_card'));
    expect(servoCard, findsOneWidget);
    Finder inServo(String text) =>
        find.descendant(of: servoCard, matching: find.text(text));
    expect(inServo('左仓'), findsOneWidget);
    expect(inServo('中仓'), findsOneWidget);
    expect(inServo('右仓'), findsOneWidget);
    expect(inServo('已打开'), findsOneWidget);
    expect(inServo('已关闭'), findsNWidgets(2));
    expect(inServo('角度 90°'), findsOneWidget);
    expect(inServo('角度 0°'), findsOneWidget);
    expect(inServo('角度 180°'), findsOneWidget);
    await _scrollTo(tester, find.byKey(const Key('servo_open_1')));
    expect(find.byKey(const Key('servo_open_1')), findsOneWidget);
    expect(find.byKey(const Key('servo_close_1')), findsOneWidget);
    expect(find.byKey(const Key('servo_close_3')), findsOneWidget);

    // 温湿度卡片
    await _scrollTo(tester, find.text('温湿度'));
    expect(find.byKey(const Key('home_environment_card')), findsOneWidget);
    expect(find.text('31.5 ℃'), findsOneWidget);
    expect(find.text('72 %'), findsOneWidget);
    expect(find.text('温度 15 ~ 25 ℃；湿度 40 ~ 70 %'), findsOneWidget);
    expect(find.text('超出范围'), findsOneWidget);

    // 告警醒目底色 + 固定中文文案（含 reasons）
    final Finder banner = find.byKey(const Key('environment_alert_banner'));
    await _scrollTo(tester, banner);
    expect(banner, findsOneWidget);
    final BuildContext ctx = tester.element(
      find.byKey(const Key('home_environment_card')),
    );
    final ColorScheme cs = Theme.of(ctx).colorScheme;
    final BannerMessage bannerWidget = tester.widget<BannerMessage>(banner);
    expect(bannerWidget.background, cs.errorContainer);
    expect(bannerWidget.foreground, cs.onErrorContainer);
    expect(find.textContaining('环境超出设定范围，请检查药盒存放环境（非诊断）'), findsOneWidget);
    expect(find.textContaining('原因：温度 31.5 ℃ 高于上限 25.0 ℃'), findsOneWidget);

    // 最近 3 条告警（乱序给出的 4 条按时间倒序取前 3 条）
    await _scrollTo(tester, find.text('最近告警'));
    expect(find.text('温度 31.5 ℃ 超过上限 25.0 ℃'), findsOneWidget);
    // 时间文案随本地时区/年份格式变化，只断言“类型 · 时间”的结构。
    expect(find.textContaining('温度过高 · '), findsOneWidget);
    expect(find.textContaining('湿度过高 · '), findsOneWidget);
    expect(find.textContaining('温度过低 · '), findsOneWidget);
    expect(find.text('更早的一条告警不应显示'), findsNothing);
    expect(find.text('共 4 条告警，仅显示最近 3 条。'), findsOneWidget);
    expect(find.text('暂无告警'), findsNothing);

    // 只是在展示 dashboard，没有发过任何命令
    expect(
      gateway.calls.where((String c) => c == 'POST /api/device/servo'),
      isEmpty,
    );
  });

  testWidgets('点击“打开/关闭”POST /api/device/servo，body 正确且只提示命令已发送', (
    WidgetTester tester,
  ) async {
    final _FakeGateway gateway = await _pumpApp(
      tester,
      gateway: _fullGateway(),
    );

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
    // 契约只要 slot/action，不额外塞 user_id 等字段。
    expect(sent.single.keys.toSet(), <String>{'path', 'slot', 'action'});

    // 只提示“命令已发送，等待药盒执行”，不本地把状态改成已打开。
    expect(find.textContaining('命令已发送，等待药盒执行（左仓 · 打开'), findsOneWidget);
    expect(find.textContaining('命令 #77'), findsOneWidget);
    final Finder servoCard = find.byKey(const Key('home_servo_card'));
    expect(
      find.descendant(of: servoCard, matching: find.text('已关闭')),
      findsNWidgets(2),
    );
    expect(
      find.descendant(of: servoCard, matching: find.text('已打开')),
      findsOneWidget,
    );
    // 不新增定时器/自动刷新：仍只有启动时那一次 dashboard 请求。
    expect(
      gateway.calls.where((String c) => c == 'GET /api/dashboard'),
      hasLength(1),
    );

    // 关闭右仓：action=close（左仓已打开的本地显示保持不变）
    final Finder closeRight = find.byKey(const Key('servo_close_3'));
    await _scrollTo(tester, closeRight);
    await tester.tap(closeRight);
    await tester.pumpAndSettle();

    final List<Map<String, dynamic>> sent2 = gateway.bodies
        .where((Map<String, dynamic> b) => b['path'] == '/api/device/servo')
        .toList();
    expect(sent2, hasLength(2));
    expect(sent2.last['slot'], 3);
    expect(sent2.last['action'], 'close');
    expect(find.textContaining('命令已发送，等待药盒执行（右仓 · 关闭'), findsOneWidget);
  });

  testWidgets('舵机命令失败时弹中文 SnackBar，且不显示“命令已发送”', (WidgetTester tester) async {
    final _FakeGateway gateway = _fullGateway()..servoFails = true;
    await _pumpApp(tester, gateway: gateway);

    final Finder openLeft = find.byKey(const Key('servo_open_1'));
    await _scrollTo(tester, openLeft);
    await tester.tap(openLeft);
    await tester.pumpAndSettle();

    expect(find.textContaining('舵机命令入队失败：设备未连接'), findsOneWidget);
    expect(find.textContaining('命令已发送，等待药盒执行'), findsNothing);
    // 失败不改本地状态
    expect(
      find.descendant(
        of: find.byKey(const Key('home_servo_card')),
        matching: find.text('已关闭'),
      ),
      findsNWidgets(2),
    );
  });

  testWidgets('旧版网关没有 servo_states/environment 字段时不崩，显示降级文案', (
    WidgetTester tester,
  ) async {
    final _FakeGateway gateway = _FakeGateway()..servoSupported = false;
    await _pumpApp(tester, gateway: gateway);

    await _scrollTo(tester, find.text('药盒三仓'));
    expect(find.byKey(const Key('home_servo_card')), findsOneWidget);
    expect(find.textContaining('网关未上报仓位状态'), findsOneWidget);
    expect(find.byKey(const Key('servo_open_1')), findsNothing);

    await _scrollTo(tester, find.text('温湿度'));
    expect(find.byKey(const Key('home_environment_card')), findsOneWidget);
    expect(find.text('尚未上报'), findsWidgets);
    expect(find.textContaining('网关还没有温湿度数据'), findsOneWidget);
    expect(find.text('暂无告警'), findsOneWidget);
    expect(find.byKey(const Key('environment_alert_banner')), findsNothing);

    // 旧版网关的页面仍可用
    expect(find.byType(ErrorView), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('320px 窄屏首页不溢出（三仓按钮 + 温湿度告警都在）', (WidgetTester tester) async {
    tester.view.physicalSize = const Size(320, 780);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    await _pumpApp(tester, gateway: _fullGateway());

    final Finder list = find.byType(ListView).first;
    // 1) 滚到温湿度卡片（含越界告警条）
    await _scrollTo(tester, find.byKey(const Key('home_environment_card')));
    expect(find.byKey(const Key('home_environment_card')), findsOneWidget);
    expect(find.byKey(const Key('environment_alert_banner')), findsOneWidget);
    expect(tester.takeException(), isNull);

    // 2) 继续滚到列表底部：任何一屏出现 RenderFlex 溢出都会让测试失败。
    for (var i = 0; i < 6; i++) {
      await tester.drag(list, const Offset(0, -260));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    }
  });

  testWidgets('设备卡显示最近人脸识别；无记录时提示不代表已服药', (WidgetTester tester) async {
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
    expect(find.textContaining('最近人脸识别'), findsWidgets);

    gateway.lastFaceCheckin = <String, dynamic>{
      'id': 9,
      'device_id': 'medbox-01',
      'face_id': 1,
      'name': 'TAN BOWEN',
      'similarity': 0.82,
      'created_at': '2026-12-25T10:11:52+08:00',
    };
    await tester.fling(find.byType(ListView).first, const Offset(0, 300), 800);
    await tester.pumpAndSettle();
    expect(find.textContaining('TAN BOWEN'), findsWidgets);
    expect(find.textContaining('82%'), findsWidgets);
  });
}
