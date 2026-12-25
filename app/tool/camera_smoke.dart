// 只读冒烟：用 App 的 ApiClient 从真实网关取一次 ESP32 快照（不写库）。
// 用法：dart run tool/camera_smoke.dart http://10.164.233.166:8000 [次数]
import 'dart:io';
import 'package:medbox_app/api/api_client.dart';

Future<void> main(List<String> args) async {
  final base = args.isNotEmpty ? args.first : 'http://10.164.233.166:8000';
  final count = args.length > 1 ? int.tryParse(args[1]) ?? 1 : 1;
  final api = ApiClient(baseUrl: base);
  final sw = Stopwatch()..start();
  for (var i = 0; i < count; i++) {
    if (i > 0) await Future<void>.delayed(const Duration(seconds: 3));
    final bytes = await api.fetchCameraSnapshot();
    final isPng = bytes.length >= 8 && bytes[0] == 0x89 && bytes[1] == 0x50;
    stdout.writeln('snapshot ${i + 1}: ${bytes.length} bytes png=$isPng elapsed=${sw.elapsedMilliseconds}ms');
  }
  api.close();
}
