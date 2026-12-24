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

/// GET /api/dashboard
class DashboardData {
  const DashboardData({
    required this.device,
    required this.medicinesCount,
    required this.next,
    required this.todayEvents,
  });

  final DeviceInfo device;
  final int medicinesCount;
  final NextDose? next;
  final List<EventRecord> todayEvents;

  DashboardData copyWith({DeviceInfo? device}) {
    return DashboardData(
      device: device ?? this.device,
      medicinesCount: medicinesCount,
      next: next,
      todayEvents: todayEvents,
    );
  }

  factory DashboardData.fromJson(Map<String, dynamic> json) {
    final nextRaw = json['next'];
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
