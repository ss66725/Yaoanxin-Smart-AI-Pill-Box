import '../utils/format_utils.dart';

/// 容错解析工具（契约字段类型以 JSON 为准，这里对 null / 数字字符串做兼容）。
int? _asInt(dynamic v) {
  if (v == null) return null;
  if (v is int) return v;
  if (v is num) return v.toInt();
  if (v is String) return int.tryParse(v.trim());
  return null;
}

String _asString(dynamic v, [String fallback = '']) {
  if (v == null) return fallback;
  return v.toString();
}

double? _asDouble(dynamic v) {
  if (v == null) return null;
  if (v is num) return v.toDouble();
  if (v is String) return double.tryParse(v.trim());
  return null;
}

String? _asNullableString(dynamic v) {
  if (v == null) return null;
  final s = v.toString().trim();
  return s.isEmpty ? null : s;
}

List<String> _asStringList(dynamic v) {
  if (v is List) {
    return v.map((e) => e.toString()).toList(growable: false);
  }
  return const <String>[];
}

Map<String, dynamic> _asMap(dynamic v) {
  if (v is Map) return Map<String, dynamic>.from(v);
  return const <String, dynamic>{};
}

/// GET /api/health
class HealthInfo {
  const HealthInfo({
    required this.version,
    required this.mockDevice,
    required this.tokenhubMock,
  });

  final String version;
  final bool mockDevice;
  final bool tokenhubMock;

  factory HealthInfo.fromJson(Map<String, dynamic> json) {
    return HealthInfo(
      version: _asString(json['version'], '未知'),
      mockDevice: json['mock_device'] == true,
      tokenhubMock: json['tokenhub_mock'] == true,
    );
  }
}

/// 三仓默认名称（1=左仓、2=中仓、3=右仓）。用户可在首页“仓位管理”里改名。
const Map<int, String> kDefaultSlotNames = <int, String>{
  1: '左仓',
  2: '中仓',
  3: '右仓',
};

/// 归一化仓位编号：只接受 1/2/3，其余回落到 1 号仓。
int normalizeSlot(dynamic raw, {int fallback = 1}) {
  final int? value = _asInt(raw);
  if (value == null || value < 1 || value > 3) return fallback;
  return value;
}

/// 解析 `slot_names`：兼容 `[{slot,name}]` 列表和 `{ "1": "左仓" }` 映射两种形态。
Map<int, String> parseSlotNames(dynamic raw) {
  final Map<int, String> names = Map<int, String>.of(kDefaultSlotNames);
  if (raw is List) {
    for (final dynamic entry in raw) {
      if (entry is! Map) continue;
      final Map<String, dynamic> m = Map<String, dynamic>.from(entry);
      final int? slot = _asInt(m['slot']);
      if (slot == null || slot < 1 || slot > 3) continue;
      final String name = _asString(m['name']).trim();
      if (name.isNotEmpty) names[slot] = name;
    }
  } else if (raw is Map) {
    raw.forEach((dynamic key, dynamic value) {
      final int? slot = _asInt(key);
      final String name = _asString(value).trim();
      if (slot != null && slot >= 1 && slot <= 3 && name.isNotEmpty) {
        names[slot] = name;
      }
    });
  }
  return names;
}

/// 取某仓位的显示名；没有自定义名称时回落到默认 左/中/右仓。
String slotDisplayName(int slot, Map<int, String> names) {
  final String custom = (names[slot] ?? '').trim();
  if (custom.isNotEmpty) return custom;
  return kDefaultSlotNames[slot] ?? servoSlotLabel(slot);
}

/// 药品对象（GET/POST /api/medicines 的 item）。
class Medicine {
  const Medicine({
    required this.id,
    required this.name,
    required this.spec,
    required this.usage,
    required this.times,
    required this.active,
    this.slot = 1,
    this.createdAt,
    this.userId,
    this.deletedAt,
  });

  final int id;
  final String name;
  final String spec;
  final String usage;
  final List<String> times;
  final bool active;
  /// 仓位编号：1=左仓、2=中仓、3=右仓；旧网关没返回时默认 1 号仓。
  final int slot;
  final String? createdAt;
  final int? userId;

  /// 回收站条目上才有（GET /api/medicines/deleted）。
  final String? deletedAt;

  factory Medicine.fromJson(Map<String, dynamic> json) {
    return Medicine(
      id: _asInt(json['id']) ?? 0,
      name: _asString(json['name']),
      spec: _asString(json['spec']),
      usage: _asString(json['usage']),
      times: _asStringList(json['times']),
      active: json['active'] != false,
      slot: normalizeSlot(json['slot']),
      createdAt: _asNullableString(json['created_at']),
      userId: _asInt(json['user_id']),
      deletedAt: _asNullableString(json['deleted_at']),
    );
  }
}

/// 用药人（GET/POST/PATCH /api/users）。
class UserInfo {
  const UserInfo({
    required this.id,
    required this.name,
    this.relation = '',
    this.createdAt,
    this.updatedAt,
  });

  final int id;
  final String name;
  final String relation;
  final String? createdAt;
  final String? updatedAt;

  String get displayName => name.trim().isEmpty ? '用药人 #$id' : name.trim();

  factory UserInfo.fromJson(Map<String, dynamic> json) {
    return UserInfo(
      id: _asInt(json['id']) ?? 0,
      name: _asString(json['name']),
      relation: _asString(json['relation']),
      createdAt: _asNullableString(json['created_at']),
      updatedAt: _asNullableString(json['updated_at']),
    );
  }
}

/// 设备状态（/api/dashboard.device 与 /api/device/state.device）。
class DeviceInfo {
  const DeviceInfo({
    required this.id,
    required this.lid,
    required this.online,
    required this.mode,
    this.lastSeen,
  });

  final String id;
  final String lid;
  final bool online;
  final String mode;
  final String? lastSeen;

  bool get isOpen => lid == 'open';

  String get lidLabel => lid == 'open'
      ? '已打开'
      : (lid == 'closed' ? '已关闭' : (lid.isEmpty ? '未知' : lid));

  String get modeLabel {
    switch (mode) {
      case 'mock':
        return '模拟设备（MOCK）';
      case 'device':
        return '真机（S3）';
      default:
        return mode.isEmpty ? '未知' : mode;
    }
  }

  factory DeviceInfo.fromJson(Map<String, dynamic> json) {
    return DeviceInfo(
      id: _asString(json['id'], 'medbox-01'),
      lid: _asString(json['lid'], 'closed'),
      online: json['online'] == true,
      mode: _asString(json['mode']),
      lastSeen: _asNullableString(json['last_seen']),
    );
  }
}

/// 首页“下次服药”。
class NextDose {
  const NextDose({
    this.medicineId,
    required this.name,
    required this.spec,
    required this.usage,
    required this.time,
    this.inMinutes,
  });

  final int? medicineId;
  final String name;
  final String spec;
  final String usage;
  final String time;
  final int? inMinutes;

  factory NextDose.fromJson(Map<String, dynamic> json) {
    return NextDose(
      medicineId: _asInt(json['medicine_id']),
      name: _asString(json['name']),
      spec: _asString(json['spec']),
      usage: _asString(json['usage']),
      time: _asString(json['time']),
      inMinutes: _asInt(json['in_minutes']),
    );
  }
}

/// 事件记录（/api/events、/api/dashboard.today_events）。
class EventRecord {
  const EventRecord({
    required this.id,
    this.medicineId,
    required this.type,
    this.scheduledAt,
    this.createdAt,
    this.medicineName,
    this.userId,
    this.snapshotUrls = const <String>[],
  });

  final int id;
  final int? medicineId;
  final String type;
  final String? scheduledAt;
  final String? createdAt;

  /// 药名快照：即使药品被删除，记录仍能显示当时的药名（旧版网关可能为空）。
  final String? medicineName;
  final int? userId;

  /// 按下药盒确认按钮时抓拍的图片 URL（网关相对路径；旧版网关/其它事件为空）。
  final List<String> snapshotUrls;

  String get typeLabel => eventTypeLabel(type);

  factory EventRecord.fromJson(Map<String, dynamic> json) {
    final List<String> snapshots = <String>[];
    final Object? rawSnapshots = json['snapshots'];
    if (rawSnapshots is List) {
      for (final Object? entry in rawSnapshots) {
        if (entry is Map) {
          final String url = _asString(entry['url']);
          if (url.isNotEmpty) snapshots.add(url);
        }
      }
    }
    return EventRecord(
      id: _asInt(json['id']) ?? 0,
      medicineId: _asInt(json['medicine_id']),
      type: _asString(json['type']),
      scheduledAt: _asNullableString(json['scheduled_at']),
      createdAt: _asNullableString(json['created_at']),
      medicineName: _asNullableString(json['medicine_name']),
      userId: _asInt(json['user_id']),
      snapshotUrls: snapshots,
    );
  }
}

/// 仓位中文名：1=左仓、2=中仓、3=右仓（契约固定三仓，其他编号原样提示）。
String servoSlotLabel(int slot) {
  switch (slot) {
    case 1:
      return '左仓';
    case 2:
      return '中仓';
    case 3:
      return '右仓';
    default:
      return slot > 0 ? '仓位 #$slot' : '未知仓位';
  }
}

/// 三仓舵机状态（GET /api/dashboard 的 `servo_states` item）。
///
/// 旧版网关没有该字段；字段缺失/类型不符时安全降级（[angle] 为 null、[state] 为空串），
/// 界面显示“未知/未上报”，不会崩。
class ServoState {
  const ServoState({
    required this.slot,
    required this.state,
    this.angle,
    this.updatedAt,
  });

  /// 仓位编号：1=左、2=中、3=右。
  final int slot;

  /// 原始状态：契约是 `open` / `closed`，其他值原样保留由界面展示。
  final String state;

  /// 舵机角度 0~180；缺失或越界时为 null（界面显示“角度未知”）。
  final int? angle;

  /// 最近一次状态更新时间（ISO 字符串，可为 null）。
  final String? updatedAt;

  bool get isOpen => state == 'open';

  String get stateLabel {
    switch (state) {
      case 'open':
        return '已打开';
      case 'closed':
        return '已关闭';
      default:
        return state.trim().isEmpty ? '未知' : state.trim();
    }
  }

  String get slotLabel => servoSlotLabel(slot);

  factory ServoState.fromJson(Map<String, dynamic> json) {
    final angle = _asInt(json['angle']);
    return ServoState(
      slot: _asInt(json['slot']) ?? 0,
      state: _asString(json['state']).trim(),
      // 越界角度不当成有效读数，避免界面显示 999°。
      angle: (angle != null && angle >= 0 && angle <= 180) ? angle : null,
      updatedAt: _asNullableString(json['updated_at']),
    );
  }
}

/// 温湿度阈值（GET /api/dashboard.environment.thresholds）。
class EnvironmentThresholds {
  const EnvironmentThresholds({
    this.tempMinC,
    this.tempMaxC,
    this.humidityMinPct,
    this.humidityMaxPct,
  });

  final double? tempMinC;
  final double? tempMaxC;
  final double? humidityMinPct;
  final double? humidityMaxPct;

  bool get hasTemp => tempMinC != null || tempMaxC != null;

  bool get hasHumidity => humidityMinPct != null || humidityMaxPct != null;

  bool get isEmpty => !hasTemp && !hasHumidity;

  factory EnvironmentThresholds.fromJson(Map<String, dynamic> json) {
    return EnvironmentThresholds(
      tempMinC: _asDouble(json['temp_min_c']),
      tempMaxC: _asDouble(json['temp_max_c']),
      humidityMinPct: _asDouble(json['humidity_min_pct']),
      humidityMaxPct: _asDouble(json['humidity_max_pct']),
    );
  }
}

/// 温湿度环境状态（GET /api/dashboard 的 `environment`，可能为 null）。
class EnvironmentStatus {
  const EnvironmentStatus({
    this.tempC,
    this.humidityPct,
    this.alert = false,
    this.reasons = const <String>[],
    this.updatedAt,
    this.thresholds = const EnvironmentThresholds(),
  });

  final double? tempC;
  final double? humidityPct;

  /// 网关判定是否超出设定范围（只做环境提示，不是医疗诊断）。
  final bool alert;

  /// 越界原因（中文短句，可能为空）。
  final List<String> reasons;

  /// 数据更新时间（ISO 字符串，可为 null）。
  final String? updatedAt;

  final EnvironmentThresholds thresholds;

  bool get hasReading => tempC != null || humidityPct != null;

  factory EnvironmentStatus.fromJson(Map<String, dynamic> json) {
    final rawReasons = _asStringList(json['reasons'])
        .map((String e) => e.trim())
        .where((String e) => e.isNotEmpty)
        .toList(growable: false);
    return EnvironmentStatus(
      tempC: _asDouble(json['temp_c']),
      humidityPct: _asDouble(json['humidity_pct']),
      alert: json['alert'] == true,
      reasons: rawReasons,
      updatedAt: _asNullableString(json['updated_at']),
      thresholds: EnvironmentThresholds.fromJson(_asMap(json['thresholds'])),
    );
  }
}

/// 环境告警条目（GET /api/dashboard 的 `environment_alerts` item）。
class EnvironmentAlert {
  const EnvironmentAlert({
    required this.id,
    required this.kind,
    required this.message,
    this.createdAt,
  });

  final int id;

  /// 告警类型（契约只约定 `kind`，未知值原样展示）。
  final String kind;

  /// 告警文案（中文，可能为空）。
  final String message;

  final String? createdAt;

  /// 网关只发 `alert` / `recovered`；旧版本/其他来源的细分值继续兼容。
  bool get isRecovered => kind == 'recovered';

  String get kindLabel {
    switch (kind) {
      case 'alert':
        return '环境告警';
      case 'recovered':
        return '环境已恢复正常';
      case 'temp':
        return '温度告警';
      case 'temp_high':
        return '温度过高';
      case 'temp_low':
        return '温度过低';
      case 'humidity':
        return '湿度告警';
      case 'humidity_high':
        return '湿度过高';
      case 'humidity_low':
        return '湿度过低';
      default:
        return kind.trim().isEmpty ? '环境告警' : kind.trim();
    }
  }

  factory EnvironmentAlert.fromJson(Map<String, dynamic> json) {
    return EnvironmentAlert(
      id: _asInt(json['id']) ?? 0,
      kind: _asString(json['kind']).trim(),
      message: _asString(json['message']).trim(),
      createdAt: _asNullableString(json['created_at']),
    );
  }
}

/// GET /api/dashboard
/// 最近一次人脸识别上报（网关 `face_checkins`）。识别到人不等于已服药。
class FaceCheckin {
  const FaceCheckin({
    required this.id,
    required this.faceId,
    required this.name,
    required this.similarity,
    this.createdAt,
  });

  final int id;
  final int faceId;
  final String name;
  final double similarity;
  final String? createdAt;

  String get displayName => name.trim().isNotEmpty ? name.trim() : 'ID $faceId';

  factory FaceCheckin.fromJson(Map<String, dynamic> json) {
    final String created = _asString(json['created_at']);
    return FaceCheckin(
      id: _asInt(json['id']) ?? 0,
      faceId: _asInt(json['face_id']) ?? 0,
      name: _asString(json['name']),
      similarity: _asDouble(json['similarity']) ?? 0,
      createdAt: created.isEmpty ? null : created,
    );
  }
}

/// 到点自动提醒（GET /api/dashboard 的 `due_reminders` item）。
///
/// 网关字段与 `db.list_due_reminders` 一致，另带药品当前名 `name`；旧版网关没有
/// 该列表。单个字段缺失或类型不符时按空值处理，不会抛异常。
/// 这里只描述提醒本身：ack 只关闭提醒，**不等于已服用**。
class DueReminder {
  const DueReminder({
    required this.id,
    this.userId,
    this.medicineId,
    this.medicineName = '',
    this.scheduledTime = '',
    this.text = '',
    this.scheduledFor,
    this.audioUrl,
    this.status = '',
    this.createdAt,
    this.ackedAt,
  });

  final int id;
  final int? userId;
  final int? medicineId;

  /// 药品名：优先网关的 `name`，兼容 `medicine_name`；药被删/老数据可能为空。
  final String medicineName;

  /// 计划时间 HH:MM（如 "08:00"）。
  final String scheduledTime;

  /// 网关生成的提醒文本（中文，可能为空）。
  final String text;

  /// 计划日期时间（ISO 字符串，可为 null）。
  final String? scheduledFor;

  /// 网关 TTS 音频（相对路径，可为 null；App 本地通知不播放它）。
  final String? audioUrl;

  /// pending / acked / 其他（未知值原样展示）。
  final String status;
  final String? createdAt;
  final String? ackedAt;

  bool get isPending => status.trim().toLowerCase() == 'pending';

  /// 显示用药品名：没有名字时退回“药品 #id”，避免出现空白标题。
  String get displayName {
    final n = medicineName.trim();
    if (n.isNotEmpty) return n;
    if (medicineId != null) return '药品 #$medicineId';
    return '未命名药品';
  }

  /// 显示/通知用计划时间：优先 scheduled_time，否则从 scheduled_for 取 HH:mm。
  String get timeLabel {
    final t = scheduledTime.trim();
    if (t.isNotEmpty) return t;
    final raw = scheduledFor;
    if (raw == null) return '';
    final match = RegExp(r'[T ](\d{1,2}):(\d{2})').firstMatch(raw);
    if (match == null) return '';
    return '${match.group(1)!.padLeft(2, '0')}:${match.group(2)}';
  }

  String get statusLabel {
    switch (status.trim().toLowerCase()) {
      case 'pending':
        return '待确认';
      case 'acked':
        return '已确认';
      case 'taken':
        return '已服用';
      case 'missed':
        return '已漏服';
      default:
        return status.trim();
    }
  }

  factory DueReminder.fromJson(Map<String, dynamic> json) {
    String pickName() {
      for (final String key in const <String>['name', 'medicine_name']) {
        final v = json[key];
        if (v == null) continue;
        final s = v.toString().trim();
        if (s.isNotEmpty) return s;
      }
      return '';
    }

    return DueReminder(
      id: _asInt(json['id']) ?? 0,
      userId: _asInt(json['user_id']),
      medicineId: _asInt(json['medicine_id']),
      medicineName: pickName(),
      scheduledTime: _asString(json['scheduled_time']).trim(),
      text: _asString(json['text']).trim(),
      scheduledFor: _asNullableString(json['scheduled_for']),
      audioUrl: _asNullableString(json['audio_url']),
      status: _asString(json['status']).trim(),
      createdAt: _asNullableString(json['created_at']),
      ackedAt: _asNullableString(json['acked_at']),
    );
  }
}

class DashboardData {
  const DashboardData({
    required this.device,
    required this.medicinesCount,
    required this.next,
    required this.todayEvents,
    this.servoStates = const <ServoState>[],
    this.environment,
    this.environmentAlerts = const <EnvironmentAlert>[],
    this.lastFaceCheckin,
    this.dueReminders = const <DueReminder>[],
    this.slotNames = kDefaultSlotNames,
    this.missedGraceSeconds = 600,
  });

  final DeviceInfo device;
  final int medicinesCount;
  final NextDose? next;
  final List<EventRecord> todayEvents;

  /// 三仓舵机状态（左/中/右）。旧版网关没有 `servo_states` 时为空列表。
  final List<ServoState> servoStates;

  /// 温湿度环境状态；旧版网关没有 `environment`（或未上报）时为 null。
  final EnvironmentStatus? environment;

  /// 最近的环境告警（旧版网关没有 `environment_alerts` 时为空列表）。
  final List<EnvironmentAlert> environmentAlerts;

  /// 最近一次人脸识别（旧版网关/从未识别时为 null）。仅表示“识别到谁”，不代表已服药。
  final FaceCheckin? lastFaceCheckin;

  /// 今天待确认的到点自动提醒（旧版网关没有 `due_reminders` 时为空列表）。
  final List<DueReminder> dueReminders;

  /// 全局仓位名称（1/2/3）；旧网关没有 `slot_names` 时使用默认 左/中/右仓。
  final Map<int, String> slotNames;

  /// 到点后多久未确认算漏服（秒）；旧网关没有该字段时按 600 秒。
  final int missedGraceSeconds;

  DashboardData copyWith({
    DeviceInfo? device,
    List<ServoState>? servoStates,
    EnvironmentStatus? environment,
    List<EnvironmentAlert>? environmentAlerts,
    FaceCheckin? lastFaceCheckin,
    List<DueReminder>? dueReminders,
    Map<int, String>? slotNames,
    int? missedGraceSeconds,
  }) {
    return DashboardData(
      device: device ?? this.device,
      medicinesCount: medicinesCount,
      next: next,
      todayEvents: todayEvents,
      servoStates: servoStates ?? this.servoStates,
      environment: environment ?? this.environment,
      environmentAlerts: environmentAlerts ?? this.environmentAlerts,
      lastFaceCheckin: lastFaceCheckin ?? this.lastFaceCheckin,
      dueReminders: dueReminders ?? this.dueReminders,
      slotNames: slotNames ?? this.slotNames,
      missedGraceSeconds: missedGraceSeconds ?? this.missedGraceSeconds,
    );
  }

  factory DashboardData.fromJson(Map<String, dynamic> json) {
    final nextRaw = json['next'];
    final servoRaw = json['servo_states'];
    final environmentRaw = json['environment'];
    final alertsRaw = json['environment_alerts'];
    final dueRaw = json['due_reminders'];
    return DashboardData(
      device: DeviceInfo.fromJson(_asMap(json['device'])),
      medicinesCount: _asInt(json['medicines_count']) ?? 0,
      next: nextRaw is Map ? NextDose.fromJson(_asMap(nextRaw)) : null,
      todayEvents: (json['today_events'] is List)
          ? (json['today_events'] as List)
                .whereType<Map>()
                .map((e) => EventRecord.fromJson(_asMap(e)))
                .toList(growable: false)
          : const <EventRecord>[],
      servoStates: servoRaw is List
          ? servoRaw
                .whereType<Map>()
                .map((e) => ServoState.fromJson(_asMap(e)))
                .toList(growable: false)
          : const <ServoState>[],
      environment: environmentRaw is Map
          ? EnvironmentStatus.fromJson(_asMap(environmentRaw))
          : null,
      environmentAlerts: alertsRaw is List
          ? alertsRaw
                .whereType<Map>()
                .map((e) => EnvironmentAlert.fromJson(_asMap(e)))
                .toList(growable: false)
          : const <EnvironmentAlert>[],
      lastFaceCheckin: json['last_face_checkin'] is Map
          ? FaceCheckin.fromJson(_asMap(json['last_face_checkin']))
          : null,
      dueReminders: dueRaw is List
          ? dueRaw
                .whereType<Map>()
                .map((e) => DueReminder.fromJson(_asMap(e)))
                .toList(growable: false)
          : const <DueReminder>[],
      slotNames: parseSlotNames(json['slot_names']),
      missedGraceSeconds: (_asInt(json['missed_grace_seconds']) ?? 600)
          .clamp(0, 86400)
          .toInt(),
    );
  }
}

/// POST /api/reminders/trigger 的返回。
class ReminderResult {
  const ReminderResult({
    required this.text,
    required this.audioUrl,
    this.medicineName,
  });

  final String text;
  final String audioUrl;
  final String? medicineName;
}

/// POST /api/vision 的返回（need_confirm 恒为 true；字段可能为 null）。
class VisionResult {
  const VisionResult({
    this.name,
    this.spec,
    this.usage,
    this.raw,
    required this.needConfirm,
  });

  final String? name;
  final String? spec;
  final String? usage;
  final String? raw;
  final bool needConfirm;

  bool get hasAnyField => name != null || spec != null || usage != null;
}

/// AI 对话消息（GET /api/chat/messages 的 item）。
class ChatMessage {
  const ChatMessage({
    required this.id,
    this.userId,
    required this.role,
    required this.content,
    this.createdAt,
    this.source = 'text',
  });

  final int id;
  final int? userId;
  final String role;
  final String content;
  final String? createdAt;

  /// 消息来源：`text`（文字输入）或 `voice`（手机语音提问/设备语音回复）。
  /// 旧网关没有该字段，默认按 text 处理；未知/异常值也回退 text。
  final String source;

  bool get isUser => role == 'user';

  String get roleLabel => isUser ? '我' : 'AI 助手';

  bool get isVoice => source == 'voice';

  /// 语音消息的来源标签；文字消息返回空串（界面不显示标签）。
  String get voiceLabel => isVoice ? (isUser ? '语音提问' : '语音回复') : '';

  factory ChatMessage.fromJson(Map<String, dynamic> json) {
    return ChatMessage(
      id: _asInt(json['id']) ?? 0,
      userId: _asInt(json['user_id']),
      role: _asString(json['role']),
      content: _asString(json['content']),
      createdAt: _asNullableString(json['created_at']),
      source: _normalizeChatSource(json['source']),
    );
  }
}

/// 对话来源容错：仅识别字符串 `voice`（忽略大小写/空白），其他一律回退 `text`。
String _normalizeChatSource(dynamic value) {
  if (value is String && value.trim().toLowerCase() == 'voice') return 'voice';
  return 'text';
}

/// POST /api/chat 的返回。
class ChatReply {
  const ChatReply({
    required this.reply,
    this.userMessageId,
    this.assistantMessageId,
  });

  final String reply;
  final int? userMessageId;
  final int? assistantMessageId;
}

/// 小结里的 totals。
class SummaryTotals {
  const SummaryTotals({
    this.taken = 0,
    this.missed = 0,
    this.reminder = 0,
    this.opened = 0,
  });

  final int taken;
  final int missed;
  final int reminder;
  final int opened;

  bool get isEmpty => taken == 0 && missed == 0 && reminder == 0 && opened == 0;

  factory SummaryTotals.fromJson(Map<String, dynamic> json) {
    return SummaryTotals(
      taken: _asInt(json['taken']) ?? 0,
      missed: _asInt(json['missed']) ?? 0,
      reminder: _asInt(json['reminder']) ?? 0,
      opened: _asInt(json['opened']) ?? 0,
    );
  }
}

/// 按药统计（GET /api/summary 的 by_medicine item）。
class MedicineSummaryStat {
  const MedicineSummaryStat({
    this.medicineId,
    required this.name,
    this.taken = 0,
    this.missed = 0,
    this.reminder = 0,
    this.opened = 0,
  });

  final int? medicineId;
  final String name;
  final int taken;
  final int missed;
  final int reminder;
  final int opened;

  factory MedicineSummaryStat.fromJson(Map<String, dynamic> json) {
    return MedicineSummaryStat(
      medicineId: _asInt(json['medicine_id']),
      name: _asString(json['name']),
      taken: _asInt(json['taken']) ?? 0,
      missed: _asInt(json['missed']) ?? 0,
      reminder: _asInt(json['reminder']) ?? 0,
      opened: _asInt(json['opened']) ?? 0,
    );
  }
}

/// 每日统计（GET /api/summary 的 daily item）。
class DailySummaryStat {
  const DailySummaryStat({
    required this.date,
    this.taken = 0,
    this.missed = 0,
    this.reminder = 0,
    this.opened = 0,
  });

  final String date;
  final int taken;
  final int missed;
  final int reminder;
  final int opened;

  factory DailySummaryStat.fromJson(Map<String, dynamic> json) {
    return DailySummaryStat(
      date: _asString(json['date']),
      taken: _asInt(json['taken']) ?? 0,
      missed: _asInt(json['missed']) ?? 0,
      reminder: _asInt(json['reminder']) ?? 0,
      opened: _asInt(json['opened']) ?? 0,
    );
  }
}

/// GET /api/summary 的完整返回。
class MedicationSummary {
  const MedicationSummary({
    this.user,
    this.days = 7,
    this.since = '',
    this.until = '',
    this.totals = const SummaryTotals(),
    this.recordedCount = 0,
    this.takenRate,
    this.byMedicine = const <MedicineSummaryStat>[],
    this.daily = const <DailySummaryStat>[],
    this.text = '',
    this.disclaimer = '',
  });

  final UserInfo? user;
  final int days;
  final String since;
  final String until;
  final SummaryTotals totals;
  final int recordedCount;
  final double? takenRate;
  final List<MedicineSummaryStat> byMedicine;
  final List<DailySummaryStat> daily;
  final String text;
  final String disclaimer;

  factory MedicationSummary.fromJson(Map<String, dynamic> json) {
    final totals = SummaryTotals.fromJson(_asMap(json['totals']));
    final userRaw = json['user'];
    return MedicationSummary(
      user: userRaw is Map ? UserInfo.fromJson(_asMap(userRaw)) : null,
      days: _asInt(json['days']) ?? 7,
      since: _asString(json['since']),
      until: _asString(json['until']),
      totals: totals,
      recordedCount:
          _asInt(json['recorded_count']) ?? (totals.taken + totals.missed),
      takenRate: _asDouble(json['taken_rate']),
      byMedicine: (json['by_medicine'] is List)
          ? (json['by_medicine'] as List)
                .whereType<Map>()
                .map((e) => MedicineSummaryStat.fromJson(_asMap(e)))
                .toList(growable: false)
          : const <MedicineSummaryStat>[],
      daily: (json['daily'] is List)
          ? (json['daily'] as List)
                .whereType<Map>()
                .map((e) => DailySummaryStat.fromJson(_asMap(e)))
                .toList(growable: false)
          : const <DailySummaryStat>[],
      text: _asString(json['text']),
      disclaimer: _asString(json['disclaimer']),
    );
  }
}
