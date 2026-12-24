import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:medbox_app/models.dart';
import 'package:medbox_app/utils/format_utils.dart';

void main() {
  group('网关地址校验/规范化', () {
    test('合法地址', () {
      expect(validateBaseUrl('http://192.168.43.1:8000'), isNull);
      expect(validateBaseUrl(' 192.168.43.1:8000 '), isNull);
      expect(validateBaseUrl('http://192.168.43.1:8000/'), isNull);
      expect(validateBaseUrl('https://example.com:8443'), isNull);
      expect(
        normalizeBaseUrl(' 192.168.43.1:8000/ '),
        'http://192.168.43.1:8000',
      );
      expect(
        normalizeBaseUrl('http://192.168.43.1:8000///'),
        'http://192.168.43.1:8000',
      );
    });

    test('非法地址给出中文提示', () {
      expect(validateBaseUrl(''), contains('请输入网关地址'));
      expect(validateBaseUrl('http://192.168.43.1:8000/api'), contains('/api'));
      expect(validateBaseUrl('ftp://192.168.43.1:8000'), contains('http'));
      expect(validateBaseUrl('http://192.168.43.1:8000?a=1'), contains('?'));
      expect(validateBaseUrl('http://192.168.43.1:8000/#x'), contains('#'));
      expect(validateBaseUrl('http://'), contains('IP'));
      expect(validateBaseUrl('http://192.168.43.1:8000/ x'), contains('空格'));
    });

    test('resolveUrl 拼接网关相对路径', () {
      const base = 'http://192.168.43.1:8000';
      expect(
        resolveUrl(base, '/api/audio/tts_1.mp3'),
        'http://192.168.43.1:8000/api/audio/tts_1.mp3',
      );
      expect(resolveUrl('$base/', 'api/audio/a.mp3'), '$base/api/audio/a.mp3');
      expect(resolveUrl(base, 'http://other/x.mp3'), 'http://other/x.mp3');
    });
  });

  group('服药时间解析', () {
    test('解析多个 HH:MM、补零、去重、排序', () {
      expect(parseTimesInput(''), isEmpty);
      expect(parseTimesInput('  '), isEmpty);
      expect(parseTimesInput('8:00, 20:00，08:00 12:30；21:05'), <String>[
        '08:00',
        '12:30',
        '20:00',
        '21:05',
      ]);
      expect(isValidHhmm('23:59'), isTrue);
      expect(isValidHhmm('24:00'), isFalse);
      expect(isValidHhmm('8:00'), isFalse);
      expect(normalizeHhmm('8:05'), '08:05');
      expect(normalizeHhmm('24:00'), isNull);
    });

    test('非法时间抛出中文 FormatException', () {
      expect(() => parseTimesInput('25:00'), throwsA(isA<FormatException>()));
      expect(() => parseTimesInput('08:60'), throwsA(isA<FormatException>()));
      expect(() => parseTimesInput('abc'), throwsA(isA<FormatException>()));
      try {
        parseTimesInput('8点');
        fail('应当抛出 FormatException');
      } on FormatException catch (e) {
        expect(e.message, contains('HH:MM'));
      }
    });

    test('兼容全角冒号、全角数字与全角分隔符（NFKC 等价转换）', () {
      expect(toHalfWidth('ＡＢＣ１２３：'), 'ABC123:');
      expect(normalizeHhmm('８：０５'), '08:05');
      expect(normalizeHhmm('２０：３０'), '20:30');
      expect(normalizeHhmm('7：05'), '07:05');
      expect(normalizeHhmm('８：５'), isNull);
      expect(isValidHhmm('０８：００'), isTrue);
      expect(parseTimesInput('０８：００，２０：３０；９：０５、１２：００'), <String>[
        '08:00',
        '09:05',
        '12:00',
        '20:30',
      ]);
      expect(parseTimesInput('０８：００　２０：００'), <String>['08:00', '20:00']);
      expect(parseTimesInput('8：00'), <String>['08:00']);
      expect(() => parseTimesInput('２５：００'), throwsA(isA<FormatException>()));
      expect(() => parseTimesInput('０８：６０'), throwsA(isA<FormatException>()));
    });
  });

  group('中文时间与标签', () {
    test('describeInMinutes', () {
      expect(describeInMinutes(null), '时间待定');
      expect(describeInMinutes(0), '已到服药时间');
      expect(describeInMinutes(-3), '已到服药时间');
      expect(describeInMinutes(5), '约 5 分钟后');
      expect(describeInMinutes(60), '约 1 小时后');
      expect(describeInMinutes(120), '约 2 小时后');
      expect(describeInMinutes(90), '约 1 小时 30 分钟后');
      expect(describeInMinutes(3 * 24 * 60), '约 3 天后');
    });

    test('formatDateTime 本地时间格式化', () {
      final now = DateTime(2026, 12, 23, 12, 0);
      expect(formatDateTime('2026-12-23T08:05:00', now: now), '12-23 08:05');
      expect(
        formatDateTime('2025-01-02T03:04:05', now: now),
        '2025-01-02 03:04',
      );
      expect(formatDateTime(null, now: now), '时间未知');
      expect(formatDateTime('  ', now: now), '时间未知');
      expect(formatDateTime('not-a-date', now: now), 'not-a-date');
    });

    test('eventTypeLabel', () {
      expect(eventTypeLabel('taken'), '已服用');
      expect(eventTypeLabel('missed'), '漏服');
      expect(eventTypeLabel('reminder'), '提醒');
      expect(eventTypeLabel('opened'), '开盖');
      expect(eventTypeLabel('other'), 'other');
    });

    test('formatTakenRate：null 显示暂无足够记录，比例转百分比且不除零', () {
      expect(formatTakenRate(null), '暂无足够记录');
      expect(formatTakenRate(0), '0%');
      expect(formatTakenRate(0.5), '50%');
      expect(formatTakenRate(0.755), '75.5%');
      expect(formatTakenRate(1), '100%');
      expect(formatTakenRate(80), '80%');
      expect(formatTakenRate(-1), '暂无足够记录');
    });

    test('formatDateOnly 只保留日期部分', () {
      expect(formatDateOnly('2026-12-24'), '2026-12-24');
      expect(formatDateOnly('2026-12-24T08:00:00'), '2026-12-24');
      expect(formatDateOnly(null), '时间未知');
      expect(formatDateOnly('not-a-date'), 'not-a-date');
    });
  });

  group('模型解析（按 API_CONTRACT.md 示例）', () {
    test('DashboardData / DeviceInfo / NextDose / EventRecord', () {
      final json = jsonDecode('''
      {
        "ok": true,
        "device": {"id": "medbox-01", "lid": "closed", "online": true, "mode": "mock", "last_seen": "2026-12-23T23:00:00+08:00"},
        "medicines_count": 1,
        "next": {"medicine_id": 1, "name": "示例药", "spec": "100mg", "usage": "请按医嘱", "time": "08:00", "in_minutes": 120},
        "today_events": [{"id": 1, "medicine_id": 1, "type": "taken", "scheduled_at": "2026-12-24T08:00:00+08:00", "created_at": "2026-12-23T23:00:00+08:00"}]
      }
      ''') as Map<String, dynamic>;
      final d = DashboardData.fromJson(json);
      expect(d.device.id, 'medbox-01');
      expect(d.device.lid, 'closed');
      expect(d.device.isOpen, isFalse);
      expect(d.device.lidLabel, '已关闭');
      expect(d.device.online, isTrue);
      expect(d.device.mode, 'mock');
      expect(d.device.modeLabel, '模拟设备（MOCK）');
      expect(d.medicinesCount, 1);
      expect(d.next, isNotNull);
      expect(d.next!.medicineId, 1);
      expect(d.next!.name, '示例药');
      expect(d.next!.time, '08:00');
      expect(d.next!.inMinutes, 120);
      expect(d.todayEvents, hasLength(1));
      expect(d.todayEvents.first.type, 'taken');
      expect(d.todayEvents.first.typeLabel, '已服用');
    });

    test('next 为 null、today_events 为空也能解析', () {
      final d = DashboardData.fromJson(<String, dynamic>{
        'device': <String, dynamic>{
          'id': 'medbox-01',
          'lid': 'open',
          'online': false,
          'mode': 'device',
        },
        'medicines_count': 0,
        'next': null,
        'today_events': <dynamic>[],
      });
      expect(d.next, isNull);
      expect(d.device.isOpen, isTrue);
      expect(d.device.lidLabel, '已打开');
      expect(d.device.modeLabel, '真机（S3）');
      expect(d.device.online, isFalse);
      expect(d.todayEvents, isEmpty);
    });

    test('Medicine 解析（id 字符串、times 缺失、active 缺省）', () {
      final m = Medicine.fromJson(<String, dynamic>{
        'id': '7',
        'name': '阿司匹林肠溶片',
        'spec': '100mg',
        'usage': '请按医嘱',
        'times': <dynamic>['08:00', '20:00'],
      });
      expect(m.id, 7);
      expect(m.times, <String>['08:00', '20:00']);
      expect(m.active, isTrue);
      final m2 = Medicine.fromJson(<String, dynamic>{
        'id': 2,
        'name': '维生素C',
        'active': false,
      });
      expect(m2.times, isEmpty);
      expect(m2.active, isFalse);
      expect(m2.spec, '');
    });

    test('HealthInfo / VisionResult', () {
      final h = HealthInfo.fromJson(<String, dynamic>{
        'ok': true,
        'version': '0.1.0',
        'mock_device': true,
        'tokenhub_mock': false,
      });
      expect(h.version, '0.1.0');
      expect(h.mockDevice, isTrue);
      expect(h.tokenhubMock, isFalse);
      final v = VisionResult(
        name: null,
        spec: '100mg',
        usage: null,
        raw: 'raw text',
        needConfirm: true,
      );
      expect(v.hasAnyField, isTrue);
      expect(const VisionResult(needConfirm: true).hasAnyField, isFalse);
    });

    test('UserInfo / ChatMessage / 回收站字段 / EventRecord 药名快照', () {
      final u = UserInfo.fromJson(<String, dynamic>{
        'id': '2',
        'name': '李四',
        'relation': '家人',
        'created_at': '2026-12-24T09:00:00+08:00',
      });
      expect(u.id, 2);
      expect(u.displayName, '李四');
      expect(u.relation, '家人');
      expect(const UserInfo(id: 3, name: '  ').displayName, '用药人 #3');

      final msg = ChatMessage.fromJson(<String, dynamic>{
        'id': 7,
        'user_id': 2,
        'role': 'assistant',
        'content': '你好',
        'created_at': '2026-12-24T10:00:00+08:00',
      });
      expect(msg.isUser, isFalse);
      expect(msg.roleLabel, 'AI 助手');
      expect(msg.content, '你好');
      expect(msg.userId, 2);

      final m = Medicine.fromJson(<String, dynamic>{
        'id': 9,
        'name': '已删药',
        'user_id': 2,
        'deleted_at': '2026-12-24T10:00:00+08:00',
      });
      expect(m.userId, 2);
      expect(m.deletedAt, '2026-12-24T10:00:00+08:00');

      final e = EventRecord.fromJson(<String, dynamic>{
        'id': 3,
        'medicine_id': 9,
        'medicine_name': '已删药',
        'type': 'taken',
        'user_id': 2,
      });
      expect(e.medicineName, '已删药');
      expect(e.userId, 2);
      expect(e.typeLabel, '已服用');
    });

    test('MedicationSummary 解析 totals / by_medicine / daily / taken_rate', () {
      final s = MedicationSummary.fromJson(<String, dynamic>{
        'user': <String, dynamic>{'id': 1, 'name': '张三', 'relation': '本人'},
        'days': 7,
        'since': '2026-12-18',
        'until': '2026-12-24',
        'totals': <String, dynamic>{
          'taken': 5,
          'missed': 1,
          'reminder': 3,
          'opened': 2,
        },
        'recorded_count': 6,
        'taken_rate': 0.833,
        'by_medicine': <dynamic>[
          <String, dynamic>{
            'medicine_id': 1,
            'name': '示例药',
            'taken': 5,
            'missed': 1,
            'reminder': 3,
            'opened': 2,
          },
        ],
        'daily': <dynamic>[
          <String, dynamic>{
            'date': '2026-12-24',
            'taken': 2,
            'missed': 0,
            'reminder': 1,
            'opened': 1,
          },
        ],
        'text': '本周小结文字',
        'disclaimer': '不构成诊断或用药建议',
      });
      expect(s.days, 7);
      expect(s.since, '2026-12-18');
      expect(s.until, '2026-12-24');
      expect(s.takenRate, closeTo(0.833, 1e-9));
      expect(s.totals.taken, 5);
      expect(s.totals.missed, 1);
      expect(s.totals.reminder, 3);
      expect(s.totals.opened, 2);
      expect(s.totals.isEmpty, isFalse);
      expect(s.recordedCount, 6);
      expect(s.byMedicine.single.medicineId, 1);
      expect(s.byMedicine.single.name, '示例药');
      expect(s.daily.single.date, '2026-12-24');
      expect(s.daily.single.opened, 1);
      expect(s.text, contains('小结'));
      expect(s.disclaimer, contains('不构成诊断'));
      expect(s.user?.name, '张三');

      final empty = MedicationSummary.fromJson(<String, dynamic>{
        'ok': true,
        'days': 30,
      });
      expect(empty.takenRate, isNull);
      expect(empty.totals.isEmpty, isTrue);
      expect(empty.byMedicine, isEmpty);
      expect(empty.daily, isEmpty);
      expect(empty.recordedCount, 0);
    });
  });
}
