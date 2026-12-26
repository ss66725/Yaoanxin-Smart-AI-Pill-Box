import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:http/http.dart' as http;
import 'package:http_parser/http_parser.dart';

import '../models.dart';
import '../utils/format_utils.dart';

int? _intOrNull(dynamic v) {
  if (v is int) return v;
  if (v is num) return v.toInt();
  if (v is String) return int.tryParse(v.trim());
  return null;
}

/// 网络/业务错误：message 一律是可直接展示给用户的中文提示。
class ApiException implements Exception {
  ApiException(this.message, {this.statusCode, this.raw});

  /// 中文错误提示。
  final String message;

  /// HTTP 状态码（连接失败/超时为 null）。
  final int? statusCode;

  /// 额外原文（例如识药接口解析失败时的模型 raw 文本）。
  final String? raw;

  @override
  String toString() => message;
}

/// medbox-gateway 客户端。
///
/// - 统一 base URL（来自设置页，可热更新）；
/// - 60 秒超时；
/// - 捕获 SocketException / Timeout / HTTP 错误并转成中文提示；
/// - 只连接电脑端网关，不持有、不发送任何 TokenHub / 模型 key。
class ApiClient {
  ApiClient({required String baseUrl, http.Client? client})
    : _baseUrl = normalizeBaseUrl(baseUrl),
      _client = client ?? http.Client();

  static const Duration requestTimeout = Duration(seconds: 60);
  static const Duration snapshotTimeout = Duration(seconds: 12);
  static const int maxVisionBytes = 8 * 1024 * 1024;
  static const int defaultUserId = 1;
  static const List<int> _pngSignature = <int>[
    0x89,
    0x50,
    0x4E,
    0x47,
    0x0D,
    0x0A,
    0x1A,
    0x0A,
  ];

  String _baseUrl;
  final http.Client _client;

  /// 当前用药人 id（默认 1）。所有用户相关请求都会自动带上 user_id。
  int _userId = defaultUserId;

  String get baseUrl => _baseUrl;

  set baseUrl(String value) {
    _baseUrl = normalizeBaseUrl(value);
  }

  int get userId => _userId;

  set userId(int value) {
    _userId = value > 0 ? value : defaultUserId;
  }

  void close() {
    _client.close();
  }

  /// 复用同一个底层 [http.Client] 的副本，只换 base URL（用于“测试连接”别的地址，不影响当前 baseUrl）。
  /// 副本与本体共享连接，不需要（也不应该）单独 [close]。
  ApiClient copyWithBaseUrl(String baseUrl) =>
      ApiClient(baseUrl: baseUrl, client: _client);

  // ---------------------------------------------------------------------------
  // 基础请求
  // ---------------------------------------------------------------------------

  Uri _uri(String path, [Map<String, String>? query]) {
    final uri = Uri.parse('$_baseUrl$path');
    return query == null || query.isEmpty
        ? uri
        : uri.replace(queryParameters: query);
  }

  /// 用户相关 GET / DELETE 的查询参数：保留业务参数并附加当前 user_id。
  Map<String, String> _userQuery([Map<String, String>? extra]) {
    return <String, String>{...?extra, 'user_id': '$_userId'};
  }

  static const Map<String, String> _acceptJson = <String, String>{
    'Accept': 'application/json',
  };
  static const Map<String, String> _jsonHeaders = <String, String>{
    'Accept': 'application/json',
    'Content-Type': 'application/json; charset=utf-8',
  };

  Future<Map<String, dynamic>> _send(
    Future<http.Response> Function() run, {
    required String action,
  }) async {
    final http.Response response;
    try {
      response = await run().timeout(requestTimeout);
    } on TimeoutException {
      throw ApiException(
        '$action超时（60 秒）：请确认手机与电脑在同一 WiFi/热点、网关地址正确且网关已启动，电脑防火墙已放行 8000 端口。',
      );
    } on HandshakeException {
      throw ApiException('HTTPS 握手失败：本演示网关是 http，请检查网关地址是否误填成 https://。');
    } on SocketException catch (e) {
      throw ApiException(
        '无法连接网关 $_baseUrl（${e.osError?.message ?? e.message}）：请确认手机与电脑在同一 WiFi/热点、地址中的电脑 IP 正确、网关已启动且防火墙放行 8000 端口。',
      );
    } on http.ClientException catch (e) {
      throw ApiException(
        '无法连接网关 $_baseUrl（${e.message}）：请确认手机与电脑在同一 WiFi/热点、地址中的电脑 IP 正确、网关已启动且防火墙放行 8000 端口。',
      );
    } on ArgumentError catch (e) {
      throw ApiException(
        '网关地址无效：${e.message}。请到“设置”页检查地址，例如 http://192.168.43.1:8000',
      );
    } on FormatException {
      throw ApiException(
        '网关地址格式不正确：$_baseUrl。请到“设置”页检查，例如 http://192.168.43.1:8000',
      );
    } catch (e) {
      throw ApiException('$action失败：$e');
    }

    final status = response.statusCode;
    final body = utf8.decode(response.bodyBytes, allowMalformed: true);

    Map<String, dynamic>? data;
    if (body.trim().isNotEmpty) {
      try {
        final decoded = jsonDecode(body);
        if (decoded is Map) {
          data = Map<String, dynamic>.from(decoded);
        }
      } catch (_) {
        // 非 JSON，下面统一处理。
      }
    }

    if (data == null) {
      throw ApiException(
        '$action失败（HTTP $status）：网关返回的不是 JSON。请确认地址和端口指向 medbox-gateway，且接口路径正确。',
        statusCode: status,
        raw: body,
      );
    }

    if (status < 200 || status >= 300) {
      throw ApiException(
        '$action失败（HTTP $status）：${_errorText(data) ?? '网关未说明错误原因'}',
        statusCode: status,
        raw: body,
      );
    }

    if (data['ok'] == false) {
      throw ApiException(
        '$action失败：${_errorText(data) ?? '网关返回 ok=false'}',
        statusCode: status,
        raw: body,
      );
    }

    return data;
  }

  String? _errorText(Map<String, dynamic> data) {
    for (final key in const ['error', 'detail', 'message']) {
      final v = data[key];
      if (v == null) continue;
      if (v is String && v.trim().isNotEmpty) return v;
      if (v is Map) {
        final inner = v['message'] ?? v['error'] ?? v['detail'];
        if (inner != null) return inner.toString();
      }
      if (v is List) {
        // FastAPI 422 校验错误：detail 是 [{loc, msg, ...}]，只取可读的 msg。
        final parts = <String>[];
        for (final item in v) {
          if (item is Map && item['msg'] != null) {
            parts.add(item['msg'].toString());
          } else if (item != null) {
            parts.add(item.toString());
          }
        }
        if (parts.isNotEmpty) return parts.join('；');
      }
      if (v != null && v is! String) return v.toString();
    }
    return null;
  }

  // ---------------------------------------------------------------------------
  // ESP32 摄像头：按需取当前一帧（网关把板子 240x240 RGB565 转成 PNG）
  // ---------------------------------------------------------------------------

  /// 读取电脑网关的 `GET /api/camera/snapshot.png`。
  ///
  /// 只应在用户主动打开预览、且页面可见时调用；返回一帧 PNG 字节。
  /// 网关 502（板子不在线/超时）或内容不是 PNG 时抛 [ApiException]。
  Future<Uint8List> fetchCameraSnapshot() async {
    final uri = _uri('/api/camera/snapshot.png', <String, String>{
      't': '${DateTime.now().millisecondsSinceEpoch}',
    });
    final http.Response response;
    try {
      response = await _client
          .get(uri, headers: const <String, String>{'Accept': 'image/png'})
          .timeout(snapshotTimeout);
    } on TimeoutException {
      throw ApiException(
        '读取摄像头画面超时（${snapshotTimeout.inSeconds} 秒）：请确认开发板已在线、电脑网关已启动，手机与电脑在同一 WiFi/热点。',
      );
    } on HandshakeException {
      throw ApiException('HTTPS 握手失败：本演示网关是 http，请检查网关地址是否误填成 https://。');
    } on SocketException catch (e) {
      throw ApiException(
        '无法连接网关 $_baseUrl（${e.osError?.message ?? e.message}）：请确认手机与电脑在同一 WiFi/热点、地址中的电脑 IP 正确、网关已启动且防火墙放行 8000 端口。',
      );
    } on http.ClientException catch (e) {
      throw ApiException(
        '无法连接网关 $_baseUrl（${e.message}）：请确认手机与电脑在同一 WiFi/热点、地址中的电脑 IP 正确、网关已启动且防火墙放行 8000 端口。',
      );
    } on ArgumentError catch (e) {
      throw ApiException('网关地址无效：${e.message}。请到“设置”页检查网关地址。');
    } on FormatException {
      throw ApiException('网关地址格式不正确：$_baseUrl。请到“设置”页检查网关地址。');
    } catch (e) {
      throw ApiException('读取摄像头画面失败：$e');
    }

    final status = response.statusCode;
    final bytes = response.bodyBytes;
    if (status < 200 || status >= 300) {
      String? detail;
      final text = utf8.decode(bytes, allowMalformed: true);
      try {
        final decoded = jsonDecode(text);
        if (decoded is Map) {
          detail = _errorText(Map<String, dynamic>.from(decoded));
        }
      } catch (_) {
        // 非 JSON 错误体，只保留状态码即可。
      }
      throw ApiException(
        '读取摄像头画面失败（HTTP $status）${detail == null || detail.isEmpty ? '' : '：$detail'}',
        statusCode: status,
        raw: detail == null ? text : null,
      );
    }

    var isPng = bytes.length >= _pngSignature.length;
    if (isPng) {
      for (var i = 0; i < _pngSignature.length; i++) {
        if (bytes[i] != _pngSignature[i]) {
          isPng = false;
          break;
        }
      }
    }
    if (!isPng) {
      throw ApiException(
        '读取摄像头画面失败：网关返回的不是 PNG 图片。请确认地址和端口指向 medbox-gateway，且板子预览接口可用。',
        statusCode: status,
      );
    }
    return bytes;
  }

  // ---------------------------------------------------------------------------
  // 1. 健康检查
  // ---------------------------------------------------------------------------

  Future<HealthInfo> health() async {
    final data = await _send(
      () => _client.get(_uri('/api/health'), headers: _acceptJson),
      action: '连接测试',
    );
    return HealthInfo.fromJson(data);
  }

  // ---------------------------------------------------------------------------
  // 用药人（多用户）
  // ---------------------------------------------------------------------------

  /// GET /api/users：用药人列表（旧版网关没有该接口时由 AppState 回退默认用户）。
  Future<List<UserInfo>> fetchUsers() async {
    final data = await _send(
      () => _client.get(_uri('/api/users'), headers: _acceptJson),
      action: '加载用药人',
    );
    final items = data['items'];
    if (items is! List) {
      throw ApiException('加载用药人失败：网关响应缺少 items 列表。');
    }
    return items
        .whereType<Map>()
        .map((e) => UserInfo.fromJson(Map<String, dynamic>.from(e)))
        .toList(growable: false);
  }

  /// POST /api/users：新增用药人。
  Future<UserInfo> createUser({
    required String name,
    String relation = '',
  }) async {
    final data = await _send(
      () => _client.post(
        _uri('/api/users'),
        headers: _jsonHeaders,
        body: jsonEncode(<String, dynamic>{'name': name, 'relation': relation}),
      ),
      action: '新增用药人',
    );
    final item = data['item'];
    if (item is! Map) {
      throw ApiException('新增用药人失败：网关响应缺少 item。');
    }
    return UserInfo.fromJson(Map<String, dynamic>.from(item));
  }

  /// PATCH /api/users/{id}：修改用药人姓名/关系（只发送传入的字段）。
  Future<UserInfo> updateUser(int id, {String? name, String? relation}) async {
    final Map<String, dynamic> body = <String, dynamic>{};
    if (name != null) body['name'] = name;
    if (relation != null) body['relation'] = relation;
    if (body.isEmpty) {
      throw ApiException('更新用药人失败：没有需要修改的内容。');
    }
    final data = await _send(
      () => _client.patch(
        _uri('/api/users/$id'),
        headers: _jsonHeaders,
        body: jsonEncode(body),
      ),
      action: '更新用药人',
    );
    final item = data['item'];
    if (item is! Map) {
      throw ApiException('更新用药人失败：网关响应缺少 item。');
    }
    return UserInfo.fromJson(Map<String, dynamic>.from(item));
  }

  // ---------------------------------------------------------------------------
  // 2. 首页 / 设备状态
  // ---------------------------------------------------------------------------

  Future<DashboardData> fetchDashboard() async {
    final data = await _send(
      () => _client.get(
        _uri('/api/dashboard', _userQuery()),
        headers: _acceptJson,
      ),
      action: '加载首页',
    );
    return DashboardData.fromJson(data);
  }

  Future<DeviceInfo> fetchDeviceState() async {
    final data = await _send(
      () => _client.get(
        _uri('/api/device/state', _userQuery()),
        headers: _acceptJson,
      ),
      action: '刷新设备状态',
    );
    final device = data['device'];
    if (device is! Map) {
      throw ApiException('刷新设备状态失败：网关响应缺少 device 字段。');
    }
    return DeviceInfo.fromJson(Map<String, dynamic>.from(device));
  }

  /// POST /api/device/open（只入队命令，由网关/设备侧执行）。返回 command_id。
  Future<int?> openDevice({String reason = 'manual', int? medicineId}) async {
    final data = await _send(
      () => _client.post(
        _uri('/api/device/open'),
        headers: _jsonHeaders,
        body: jsonEncode(<String, dynamic>{
          'reason': reason,
          'medicine_id': medicineId,
          'user_id': _userId,
        }),
      ),
      action: '开盖',
    );
    final id = data['command_id'];
    if (id is int) return id;
    if (id is num) return id.toInt();
    if (id is String) return int.tryParse(id);
    return null;
  }

  /// POST /api/device/servo：把“打开/关闭某个药仓”的命令加入网关队列。
  ///
  /// 只入队，命令由设备轮询执行；真实开合状态要等 `GET /api/dashboard` 的
  /// `servo_states` 更新（App 不本地假装已打开）。成功返回 command_id。
  Future<int> commandServo({required int slot, required String action}) async {
    if (slot < 1 || slot > 3) {
      throw ApiException('开合药仓失败：仓位编号只能是 1（左仓）、2（中仓）、3（右仓）。');
    }
    if (action != 'open' && action != 'close') {
      throw ApiException('开合药仓失败：动作只能是 open（打开）或 close（关闭）。');
    }
    final data = await _send(
      () => _client.post(
        _uri('/api/device/servo'),
        headers: _jsonHeaders,
        body: jsonEncode(<String, dynamic>{'slot': slot, 'action': action}),
      ),
      action: '开合药仓',
    );
    if (data['ok'] != true) {
      throw ApiException(
        '开合药仓失败：网关未确认命令已入队（ok 不是 true）。',
        raw: jsonEncode(data),
      );
    }
    final commandId = _intOrNull(data['command_id']);
    if (commandId == null) {
      throw ApiException(
        '开合药仓失败：网关响应缺少 command_id，无法确认命令已入队。',
        raw: jsonEncode(data),
      );
    }
    return commandId;
  }

  // ---------------------------------------------------------------------------
  // 3. 药品
  // ---------------------------------------------------------------------------

  Future<List<Medicine>> fetchMedicines() async {
    final data = await _send(
      () => _client.get(
        _uri('/api/medicines', _userQuery()),
        headers: _acceptJson,
      ),
      action: '加载药品',
    );
    final items = data['items'];
    if (items is! List) {
      throw ApiException('加载药品失败：网关响应缺少 items 列表。');
    }
    return items
        .whereType<Map>()
        .map((e) => Medicine.fromJson(Map<String, dynamic>.from(e)))
        .toList(growable: false);
  }

  Future<Medicine> createMedicine({
    required String name,
    required String spec,
    required String usage,
    required List<String> times,
    int slot = 1,
    bool active = true,
  }) async {
    final data = await _send(
      () => _client.post(
        _uri('/api/medicines'),
        headers: _jsonHeaders,
        body: jsonEncode(<String, dynamic>{
          'name': name,
          'spec': spec,
          'usage': usage,
          'times': times,
          'slot': slot,
          'active': active,
          'user_id': _userId,
        }),
      ),
      action: '保存药品',
    );
    final item = data['item'];
    if (item is! Map) {
      throw ApiException('保存药品失败：网关响应缺少 item。');
    }
    return Medicine.fromJson(Map<String, dynamic>.from(item));
  }

  Future<void> deleteMedicine(int id) async {
    await _send(
      () => _client.delete(
        _uri('/api/medicines/$id', _userQuery()),
        headers: _acceptJson,
      ),
      action: '删除药品',
    );
  }

  /// GET /api/medicines/deleted：当前用药人的回收站（已软删除但可恢复的药品）。
  Future<List<Medicine>> fetchDeletedMedicines() async {
    final data = await _send(
      () => _client.get(
        _uri('/api/medicines/deleted', _userQuery()),
        headers: _acceptJson,
      ),
      action: '加载回收站',
    );
    final items = data['items'];
    if (items is! List) {
      throw ApiException('加载回收站失败：网关响应缺少 items 列表。');
    }
    return items
        .whereType<Map>()
        .map((e) => Medicine.fromJson(Map<String, dynamic>.from(e)))
        .toList(growable: false);
  }

  /// POST /api/medicines/{id}/restore：从回收站恢复药品。
  Future<Medicine> restoreMedicine(int id) async {
    final data = await _send(
      () => _client.post(
        _uri('/api/medicines/$id/restore', _userQuery()),
        headers: _acceptJson,
      ),
      action: '恢复药品',
    );
    final item = data['item'];
    if (item is! Map) {
      throw ApiException('恢复药品失败：网关响应缺少 item。');
    }
    return Medicine.fromJson(Map<String, dynamic>.from(item));
  }

  Future<Medicine> updateMedicineActive(int id, bool active) async {
    final data = await _send(
      () => _client.patch(
        _uri('/api/medicines/$id'),
        headers: _jsonHeaders,
        body: jsonEncode(<String, dynamic>{
          'active': active,
          'user_id': _userId,
        }),
      ),
      action: '更新药品状态',
    );
    final item = data['item'];
    if (item is! Map) {
      throw ApiException('更新药品状态失败：网关响应缺少 item。');
    }
    return Medicine.fromJson(Map<String, dynamic>.from(item));
  }

  /// PATCH /api/medicines/{id}：完整编辑药品（名称/规格/用法/多时间/仓位/启用状态）。
  /// 成功后返回更新后的药品；后端会校验 times 并过滤重复时间。
  Future<Medicine> updateMedicine(
    int id, {
    required String name,
    required String spec,
    required String usage,
    required List<String> times,
    required int slot,
    bool? active,
  }) async {
    final Map<String, dynamic> body = <String, dynamic>{
      'name': name,
      'spec': spec,
      'usage': usage,
      'times': times,
      'slot': slot,
      'user_id': _userId,
    };
    if (active != null) body['active'] = active;
    final data = await _send(
      () => _client.patch(
        _uri('/api/medicines/$id'),
        headers: _jsonHeaders,
        body: jsonEncode(body),
      ),
      action: '保存药品修改',
    );
    final item = data['item'];
    if (item is! Map) {
      throw ApiException('保存药品修改失败：网关响应缺少 item。');
    }
    return Medicine.fromJson(Map<String, dynamic>.from(item));
  }

  /// PUT /api/slot_names：整体保存 1/2/3 三个仓位名称（首页“仓位管理”用）。
  Future<Map<int, String>> updateSlotNames(Map<int, String> names) async {
    final data = await _send(
      () => _client.put(
        _uri('/api/slot_names'),
        headers: _jsonHeaders,
        body: jsonEncode(<String, dynamic>{
          'items': <Map<String, dynamic>>[
            for (final int slot in <int>[1, 2, 3])
              <String, dynamic>{'slot': slot, 'name': names[slot] ?? ''},
          ],
        }),
      ),
      action: '保存仓位名称',
    );
    return parseSlotNames(data['items']);
  }

  // ---------------------------------------------------------------------------
  // 4. 提醒（TTS）
  // ---------------------------------------------------------------------------

  Future<ReminderResult> triggerReminder({int? medicineId}) async {
    final Map<String, dynamic> body = <String, dynamic>{'user_id': _userId};
    if (medicineId != null) {
      body['medicine_id'] = medicineId;
    }
    final data = await _send(
      () => _client.post(
        _uri('/api/reminders/trigger'),
        headers: _jsonHeaders,
        body: jsonEncode(body),
      ),
      action: '模拟提醒',
    );
    final medicine = data['medicine'];
    String? medicineName;
    if (medicine is Map) {
      final n = medicine['name'];
      if (n != null) medicineName = n.toString();
    }
    return ReminderResult(
      text: (data['text'] ?? '').toString(),
      audioUrl: (data['audio_url'] ?? '').toString(),
      medicineName: medicineName,
    );
  }

  /// POST /api/reminders/ack：确认（关闭）一条到点自动提醒。
  ///
  /// 请求体按契约只有 `{"id": 提醒id}`；只关闭提醒，**不会写入 taken 记录**，
  /// 已服用仍需用户通过“标记已服用”调用 POST /api/events（type=taken）。
  Future<void> ackReminder(int id) async {
    if (id <= 0) {
      throw ApiException('确认提醒失败：提醒 id 无效（$id）。');
    }
    final data = await _send(
      () => _client.post(
        _uri('/api/reminders/ack'),
        headers: _jsonHeaders,
        body: jsonEncode(<String, dynamic>{'id': id}),
      ),
      action: '确认提醒',
    );
    if (data['ok'] != true) {
      throw ApiException(
        '确认提醒失败：网关未确认提醒已关闭（ok 不是 true）。',
        raw: jsonEncode(data),
      );
    }
  }

  // ---------------------------------------------------------------------------
  // 5. 事件记录
  // ---------------------------------------------------------------------------

  Future<List<EventRecord>> fetchEvents({int limit = 50}) async {
    final data = await _send(
      () => _client.get(
        _uri('/api/events', _userQuery(<String, String>{'limit': '$limit'})),
        headers: _acceptJson,
      ),
      action: '加载记录',
    );
    final items = data['items'];
    if (items is! List) {
      throw ApiException('加载记录失败：网关响应缺少 items 列表。');
    }
    return items
        .whereType<Map>()
        .map((e) => EventRecord.fromJson(Map<String, dynamic>.from(e)))
        .toList(growable: false);
  }

  Future<EventRecord> createEvent({
    int? medicineId,
    required String type,
    DateTime? scheduledAt,
  }) async {
    final data = await _send(
      () => _client.post(
        _uri('/api/events'),
        headers: _jsonHeaders,
        body: jsonEncode(<String, dynamic>{
          'medicine_id': medicineId,
          'type': type,
          'scheduled_at': scheduledAt?.toIso8601String(),
          'user_id': _userId,
        }),
      ),
      action: '记录事件',
    );
    final item = data['item'];
    if (item is! Map) {
      throw ApiException('记录事件失败：网关响应缺少 item。');
    }
    return EventRecord.fromJson(Map<String, dynamic>.from(item));
  }

  // ---------------------------------------------------------------------------
  // AI 对话（文字）
  // ---------------------------------------------------------------------------

  /// GET /api/chat/messages?user_id=&limit=：当前用药人的历史消息（时间正序）。
  Future<List<ChatMessage>> fetchChatMessages({int limit = 100}) async {
    final data = await _send(
      () => _client.get(
        _uri(
          '/api/chat/messages',
          _userQuery(<String, String>{'limit': '$limit'}),
        ),
        headers: _acceptJson,
      ),
      action: '加载 AI 对话',
    );
    final items = data['items'];
    if (items is! List) {
      throw ApiException('加载 AI 对话失败：网关响应缺少 items 列表。');
    }
    return items
        .whereType<Map>()
        .map((e) => ChatMessage.fromJson(Map<String, dynamic>.from(e)))
        .toList(growable: false);
  }

  /// POST /api/chat：发送一条文字消息，返回 AI 回复与消息 id。
  Future<ChatReply> sendChatMessage(String message) async {
    final data = await _send(
      () => _client.post(
        _uri('/api/chat'),
        headers: _jsonHeaders,
        body: jsonEncode(<String, dynamic>{
          'message': message,
          'user_id': _userId,
        }),
      ),
      action: '发送对话',
    );
    return ChatReply(
      reply: (data['reply'] ?? '').toString(),
      userMessageId: _intOrNull(data['user_message_id']),
      assistantMessageId: _intOrNull(data['assistant_message_id']),
    );
  }

  /// DELETE /api/chat/messages?user_id=：清空当前用药人的对话，返回清除条数。
  Future<int> clearChatMessages() async {
    final data = await _send(
      () => _client.delete(
        _uri('/api/chat/messages', _userQuery()),
        headers: _acceptJson,
      ),
      action: '清空对话',
    );
    return _intOrNull(data['cleared']) ?? 0;
  }

  // ---------------------------------------------------------------------------
  // 用药小结
  // ---------------------------------------------------------------------------

  /// GET /api/summary?user_id=&days=：按周期统计并生成小结（taken_rate 可能为 null）。
  Future<MedicationSummary> fetchSummary({int days = 7}) async {
    final data = await _send(
      () => _client.get(
        _uri('/api/summary', _userQuery(<String, String>{'days': '$days'})),
        headers: _acceptJson,
      ),
      action: '加载用药小结',
    );
    return MedicationSummary.fromJson(data);
  }

  // ---------------------------------------------------------------------------
  // 6. 拍照识药（multipart/form-data，字段名 file）
  // ---------------------------------------------------------------------------

  Future<VisionResult> recognizeMedicine(
    Uint8List bytes, {
    required String filename,
    required String contentType,
  }) async {
    if (bytes.isEmpty) {
      throw ApiException('图片内容为空，请重新拍照或选择图片。');
    }
    if (bytes.length > maxVisionBytes) {
      throw ApiException(
        '图片过大（${(bytes.length / 1024 / 1024).toStringAsFixed(1)} MB），契约要求不超过 8 MB，请重新选择更小的图片。',
      );
    }
    try {
      final data = await _send(() async {
        final request = http.MultipartRequest(
          'POST',
          _uri('/api/vision', _userQuery()),
        );
        request.headers.addAll(_acceptJson);
        request.fields['user_id'] = '$_userId';
        request.files.add(
          http.MultipartFile.fromBytes(
            'file',
            bytes,
            filename: filename,
            contentType: MediaType.parse(contentType),
          ),
        );
        final streamed = await _client.send(request);
        return http.Response.fromStream(streamed);
      }, action: '拍照识药');
      final medicine = data['medicine'];
      String? name;
      String? spec;
      String? usage;
      if (medicine is Map) {
        final m = Map<String, dynamic>.from(medicine);
        final n = m['name'];
        final s = m['spec'];
        final u = m['usage'];
        name = n?.toString();
        spec = s?.toString();
        usage = u?.toString();
      }
      final raw = data['raw'];
      return VisionResult(
        name: name,
        spec: spec,
        usage: usage,
        raw: raw?.toString(),
        needConfirm: data['need_confirm'] != false,
      );
    } on ApiException catch (e) {
      // 识药解析失败时，网关会把模型原文放在 raw 字段里；提取出来展示。
      String? modelRaw;
      final body = e.raw;
      if (body != null && body.trim().startsWith('{')) {
        try {
          final decoded = jsonDecode(body);
          if (decoded is Map && decoded['raw'] is String) {
            modelRaw = decoded['raw'] as String;
          }
        } catch (_) {
          // 保留原异常。
        }
      }
      if (modelRaw != null && modelRaw != e.raw) {
        throw ApiException(e.message, statusCode: e.statusCode, raw: modelRaw);
      }
      rethrow;
    }
  }
}
