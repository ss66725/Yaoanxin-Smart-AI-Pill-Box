// 网关接口冒烟脚本（和 App 共用 ApiClient；只用标准 Dart，不依赖 Flutter）。
//
// 用法（在 medbox-app 目录）：
//   dart run tool/gateway_smoke.dart http://127.0.0.1:8000            # 只读检查
//   dart run tool/gateway_smoke.dart http://127.0.0.1:8000 --write    # 额外做增删/事件/提醒/开盖
//
// 注意：--write 会在网关数据库产生记录（临时药品会在最后删除，但事件不会删除）。
import 'dart:convert';
import 'dart:io';

import 'package:medbox_app/api/api_client.dart';

Future<void> main(List<String> args) async {
  final base = args.where((String a) => !a.startsWith('--')).isNotEmpty ? args.firstWhere((String a) => !a.startsWith('--')) : 'http://127.0.0.1:8000';
  final write = args.contains('--write');
  final api = ApiClient(baseUrl: base);
  var failures = 0;

  Future<void> check(String name, Future<void> Function() body) async {
    try {
      await body();
    } on ApiException catch (e) {
      failures++;
      stdout.writeln('FAIL $name: ${e.message}');
    } catch (e) {
      failures++;
      stdout.writeln('FAIL $name: $e');
    }
  }

  try {
    stdout.writeln('== 只读检查 $base ==');
    await check('GET /api/health', () async {
      final h = await api.health();
      stdout.writeln('OK health: version=${h.version} mock_device=${h.mockDevice} tokenhub_mock=${h.tokenhubMock}');
    });
    await check('GET /api/dashboard', () async {
      final d = await api.fetchDashboard();
      stdout.writeln(
        'OK dashboard: device=${d.device.id} lid=${d.device.lid} online=${d.device.online} mode=${d.device.mode} '
        'medicines_count=${d.medicinesCount} next=${d.next == null ? 'null' : '${d.next!.name}@${d.next!.time}(${d.next!.inMinutes}min)'} '
        'today_events=${d.todayEvents.length}',
      );
    });
    await check('GET /api/medicines', () async {
      final meds = await api.fetchMedicines();
      stdout.writeln('OK medicines: count=${meds.length} items=${meds.map((m) => '${m.id}:${m.name}@${m.times.join('/')}').toList()}');
    });
    await check('GET /api/events?limit=5', () async {
      final evs = await api.fetchEvents(limit: 5);
      stdout.writeln('OK events: count=${evs.length} types=${evs.map((e) => e.type).toList()}');
    });
    await check('GET /api/device/state', () async {
      final s = await api.fetchDeviceState();
      stdout.writeln('OK device/state: lid=${s.lid} online=${s.online} mode=${s.mode}');
    });

    if (write) {
      stdout.writeln('== 写入检查（--write） ==');
      int? tempId;
      await check('POST/GET/DELETE /api/medicines', () async {
        final created = await api.createMedicine(name: 'App冒烟测试药', spec: '10mg', usage: '仅用于接口冒烟，请忽略', times: const <String>['08:00', '20:00']);
        tempId = created.id;
        stdout.writeln('OK createMedicine: id=${created.id} name=${created.name} times=${created.times}');
        final after = await api.fetchMedicines();
        if (!after.any((m) => m.id == created.id)) {
          throw ApiException('新增后列表里没有找到 id=${created.id}');
        }
        stdout.writeln('OK medicines contains new id');
      });
      if (tempId != null) {
        await check('DELETE /api/medicines/$tempId', () async {
          await api.deleteMedicine(tempId!);
          final after = await api.fetchMedicines();
          if (after.any((m) => m.id == tempId)) {
            throw ApiException('删除后列表里仍有 id=$tempId');
          }
          stdout.writeln('OK deleteMedicine: id=$tempId');
        });
      }
      await check('POST /api/events (taken, 不关联药品)', () async {
        final ev = await api.createEvent(type: 'taken');
        stdout.writeln('OK createEvent: id=${ev.id} type=${ev.type} created_at=${ev.createdAt}');
      });
      await check('POST /api/vision（1x1 PNG，字段 file）', () async {
        final png = base64Decode('iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNkYPhfDwAChwGA60e6kgAAAABJRU5ErkJggg==');
        final v = await api.recognizeMedicine(png, filename: 'medicine.png', contentType: 'image/png');
        stdout.writeln('OK vision: name=${v.name} spec=${v.spec} usage=${v.usage} need_confirm=${v.needConfirm} raw=${v.raw}');
      });
      await check('POST /api/reminders/trigger', () async {
        final r = await api.triggerReminder();
        stdout.writeln('OK triggerReminder: medicine=${r.medicineName} text=${r.text} audio_url=${r.audioUrl}');
      });
      await check('POST /api/device/open + poll GET /api/device/state', () async {
        final cmd = await api.openDevice();
        stdout.writeln('OK openDevice: command_id=$cmd');
        var sawOpen = false;
        for (var i = 0; i < 8; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 700));
          final s = await api.fetchDeviceState();
          stdout.writeln('   t=${((i + 1) * 0.7).toStringAsFixed(1)}s lid=${s.lid} online=${s.online}');
          if (s.isOpen) {
            sawOpen = true;
            break;
          }
        }
        if (!sawOpen) {
          stdout.writeln('WARN 5.6 秒内未见 lid=open（mock 可能已自动回关，或真机未上报）');
        }
      });
    }
  } finally {
    api.close();
  }

  if (failures > 0) {
    stdout.writeln('SMOKE FAILED: $failures 项失败');
    exitCode = 1;
  } else {
    stdout.writeln('SMOKE OK${write ? '（含写入）' : '（只读）'}');
  }
}
