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

/// 药品对象（GET/POST /api/medicines 的 item）。
class Medicine {
  const Medicine({
    required this.id,
    required this.name,
    required this.spec,
    required this.usage,
    required this.times,
    required this.active,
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
  });

  final int id;
  final int? medicineId;
  final String type;
  final String? scheduledAt;
  final String? createdAt;

  /// 药名快照：即使药品被删除，记录仍能显示当时的药名（旧版网关可能为空）。
  final String? medicineName;
  final int? userId;

  String get typeLabel => eventTypeLabel(type);

  factory EventRecord.fromJson(Map<String, dynamic> json) {
    return EventRecord(
      id: _asInt(json['id']) ?? 0,
      medicineId: _asInt(json['medicine_id']),
      type: _asString(json['type']),
      scheduledAt: _asNullableString(json['scheduled_at']),
      createdAt: _asNullableString(json['created_at']),
      medicineName: _asNullableString(json['medicine_name']),
      userId: _asInt(json['user_id']),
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

  DashboardData copyWith({
    DeviceInfo? device,
    List<ServoState>? servoStates,
    EnvironmentStatus? environment,
    List<EnvironmentAlert>? environmentAlerts,
    FaceCheckin? lastFaceCheckin,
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
    );
  }

  factory DashboardData.fromJson(Map<String, dynamic> json) {
    final nextRaw = json['next'];
    final servoRaw = json['servo_states'];
    final environmentRaw = json['environment'];
    final alertsRaw = json['environment_alerts'];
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
  });

  final int id;
  final int? userId;
  final String role;
  final String content;
  final String? createdAt;

  bool get isUser => role == 'user';

  String get roleLabel => isUser ? '我' : 'AI 助手';

  factory ChatMessage.fromJson(Map<String, dynamic> json) {
    return ChatMessage(
      id: _asInt(json['id']) ?? 0,
      userId: _asInt(json['user_id']),
      role: _asString(json['role']),
      content: _asString(json['content']),
      createdAt: _asNullableString(json['created_at']),
    );
  }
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
