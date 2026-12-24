// 纯函数工具：网关地址校验/规范化、服药时间解析、中文时间格式化。

/// 默认提示地址（手机热点网关常见地址；实际以电脑 ipconfig 为准）。
const String kDefaultBaseUrl = 'http://192.168.43.1:8000';

/// 校验用户输入的网关地址；合法返回 null，否则返回中文错误提示。
String? validateBaseUrl(String raw) {
  final s = raw.trim();
  if (s.isEmpty) {
    return '请输入网关地址，例如 http://192.168.43.1:8000';
  }
  if (RegExp(r'\s').hasMatch(s)) {
    return '网关地址不能包含空格或换行';
  }
  final candidate = normalizeBaseUrl(s);
  final uri = Uri.tryParse(candidate);
  if (uri == null) {
    return '网关地址格式不正确，例如 http://192.168.43.1:8000';
  }
  if (uri.scheme != 'http' && uri.scheme != 'https') {
    return '只支持 http:// 或 https:// 开头的地址（本地网关一般用 http）';
  }
  if (uri.host.isEmpty) {
    return '缺少电脑 IP/主机名，例如 http://192.168.43.1:8000';
  }
  if (uri.hasQuery || uri.hasFragment) {
    return '地址不要带 ? 或 # 参数，只填到端口即可';
  }
  if (uri.path.isNotEmpty && uri.path != '/') {
    return '只填到端口即可，不要带 /api 等路径，例如 http://192.168.43.1:8000';
  }
  return null;
}

/// 规范化网关地址：去空白、缺协议补 http://、去掉末尾的 /。
String normalizeBaseUrl(String raw) {
  var s = raw.trim();
  if (s.isEmpty) {
    throw const FormatException('网关地址不能为空');
  }
  if (!s.contains('://')) {
    s = 'http://$s';
  }
  while (s.endsWith('/')) {
    s = s.substring(0, s.length - 1);
  }
  return s;
}

/// 把网关返回的相对路径（如 /api/audio/tts_1.mp3）解析成完整 URL。
String resolveUrl(String baseUrl, String pathOrUrl) {
  final p = pathOrUrl.trim();
  if (p.startsWith('http://') || p.startsWith('https://')) {
    return p;
  }
  final base = baseUrl.endsWith('/')
      ? baseUrl.substring(0, baseUrl.length - 1)
      : baseUrl;
  if (p.isEmpty) {
    return base;
  }
  return p.startsWith('/') ? '$base$p' : '$base/$p';
}

final RegExp _hhmm = RegExp(r'^([01]\d|2[0-3]):[0-5]\d$');

/// 把全角 ASCII 字符（０-９、：、Ａ-Ｚ 等）和全角空格转成半角。
/// 等价于 NFKC 对常见输入字符的规范化，用于服药时间等纯文本输入的容错。
String toHalfWidth(String input) {
  final buffer = StringBuffer();
  for (final rune in input.runes) {
    if (rune == 0x3000) {
      buffer.write(' ');
    } else if (rune >= 0xFF01 && rune <= 0xFF5E) {
      buffer.writeCharCode(rune - 0xFEE0);
    } else {
      buffer.writeCharCode(rune);
    }
  }
  return buffer.toString();
}

/// 校验单个 HH:MM（24 小时制）。
bool isValidHhmm(String value) => _hhmm.hasMatch(toHalfWidth(value).trim());

/// 把 "8:00" 这类输入补零成 "08:00"；非法返回 null。
/// 兼容全角数字与全角冒号（如 "８：０５" → "08:05"）。
String? normalizeHhmm(String raw) {
  var s = toHalfWidth(raw).trim();
  if (RegExp(r'^\d{1,2}:\d{2}$').hasMatch(s)) {
    final parts = s.split(':');
    s = '${parts[0].padLeft(2, '0')}:${parts[1]}';
  }
  return _hhmm.hasMatch(s) ? s : null;
}

/// 解析逗号/空格/顿号分隔的多个 HH:MM；空字符串返回空列表。
/// 兼容全角数字、全角冒号、全角逗号/分号/空格。
/// 非法时抛 [FormatException]（中文提示）。
List<String> parseTimesInput(String raw) {
  final input = toHalfWidth(raw).trim();
  if (input.isEmpty) {
    return <String>[];
  }
  final parts = input
      .split(RegExp(r'[,，;；、\s]+'))
      .map((e) => e.trim())
      .where((e) => e.isNotEmpty);
  final result = <String>[];
  for (final part in parts) {
    final normalized = normalizeHhmm(part);
    if (normalized == null) {
      throw FormatException(
        '时间“$part”格式不对，应为 24 小时制 HH:MM（例如 08:00、20:00、23:30；支持全角数字与全角冒号）',
      );
    }
    if (!result.contains(normalized)) {
      result.add(normalized);
    }
  }
  result.sort();
  return result;
}

String _two(int n) => n.toString().padLeft(2, '0');

/// 把 DateTime 格式化成 HH:MM。
String formatHhmm(DateTime dt) => '${_two(dt.hour)}:${_two(dt.minute)}';

/// 把 ISO 时间格式化为本地时间 "yyyy-MM-dd HH:mm"（当年只显示 MM-dd HH:mm）。
String formatDateTime(String? iso, {DateTime? now}) {
  if (iso == null || iso.trim().isEmpty) {
    return '时间未知';
  }
  final parsed = DateTime.tryParse(iso.trim());
  if (parsed == null) {
    return iso.trim();
  }
  final local = parsed.toLocal();
  final ref = now ?? DateTime.now();
  final date = local.year == ref.year
      ? '${_two(local.month)}-${_two(local.day)}'
      : '${local.year}-${_two(local.month)}-${_two(local.day)}';
  return '$date ${_two(local.hour)}:${_two(local.minute)}';
}

/// 只取日期部分，格式化为 "yyyy-MM-dd"；无法解析时原样返回。
String formatDateOnly(String? iso) {
  if (iso == null || iso.trim().isEmpty) {
    return '时间未知';
  }
  final text = iso.trim();
  final parsed = DateTime.tryParse(text);
  if (parsed == null) {
    return text;
  }
  final local = parsed.toLocal();
  return '${local.year}-${_two(local.month)}-${_two(local.day)}';
}

/// 格式化“已记录服用占比”：按 0~1 的比例转百分比（也兼容网关直接给 0~100）。
/// 为 null / 非法值时显示“暂无足够记录”，不做除零计算。
String formatTakenRate(num? rate) {
  if (rate == null) {
    return '暂无足够记录';
  }
  final value = rate.toDouble();
  if (value.isNaN || value.isInfinite || value < 0) {
    return '暂无足够记录';
  }
  final percent = value <= 1 ? value * 100 : value;
  final rounded = percent.roundToDouble();
  final text = percent == rounded
      ? percent.toStringAsFixed(0)
      : percent.toStringAsFixed(1);
  return '$text%';
}

/// 把“还有多少分钟”转成中文描述。
String describeInMinutes(int? minutes) {
  if (minutes == null) {
    return '时间待定';
  }
  if (minutes <= 0) {
    return '已到服药时间';
  }
  if (minutes < 60) {
    return '约 $minutes 分钟后';
  }
  if (minutes < 24 * 60) {
    final h = minutes ~/ 60;
    final m = minutes % 60;
    return m == 0 ? '约 $h 小时后' : '约 $h 小时 $m 分钟后';
  }
  final days = minutes / (24 * 60);
  final text = days >= 10 || days == days.roundToDouble()
      ? days.toStringAsFixed(0)
      : days.toStringAsFixed(1);
  return '约 $text 天后';
}

String eventTypeLabel(String type) {
  switch (type) {
    case 'taken':
      return '已服用';
    case 'missed':
      return '漏服';
    case 'reminder':
      return '提醒';
    case 'opened':
      return '开盖';
    default:
      return type.isEmpty ? '未知' : type;
  }
}

String lastSeenLabel(String? iso) {
  if (iso == null || iso.trim().isEmpty) {
    return '暂无上报';
  }
  final parsed = DateTime.tryParse(iso.trim());
  if (parsed == null) {
    return iso.trim();
  }
  return formatDateTime(iso);
}
