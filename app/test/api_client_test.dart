import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:medbox_app/api/api_client.dart';
import 'package:medbox_app/models.dart';
import 'package:medbox_app/services/reminder_notification_service.dart';

void main() {
  ApiClient clientWith(
    Future<http.Response> Function(http.Request request) handler,
  ) {
    return ApiClient(
      baseUrl: 'http://192.168.43.1:8000/',
      client: MockClient(handler),
    );
  }

  http.Response jsonResponse(Map<String, dynamic> body, [int status = 200]) {
    return http.Response(
      jsonEncode(body),
      status,
      headers: <String, String>{
        'content-type': 'application/json; charset=utf-8',
      },
    );
  }

  test('health 解析版本与 mock 标记，并带 /api/health 路径', () async {
    late Uri seen;
    final api = clientWith((http.Request request) async {
      seen = request.url;
      return jsonResponse(<String, dynamic>{
        'ok': true,
        'version': '0.1.0',
        'mock_device': true,
        'tokenhub_mock': false,
      });
    });
    final h = await api.health();
    expect(seen.toString(), 'http://192.168.43.1:8000/api/health');
    expect(h.version, '0.1.0');
    expect(h.mockDevice, isTrue);
    expect(h.tokenhubMock, isFalse);
  });

  test('HTTP 4xx/5xx 读取 error 字段并转中文提示', () async {
    final api = clientWith((http.Request request) async {
      return jsonResponse(<String, dynamic>{
        'ok': false,
        'error': '缺少必填字段 name',
      }, 400);
    });
    expect(
      () => api.createMedicine(
        name: '',
        spec: '',
        usage: '',
        times: const <String>[],
      ),
      throwsA(
        isA<ApiException>()
            .having((ApiException e) => e.statusCode, 'statusCode', 400)
            .having(
              (ApiException e) => e.message,
              'message',
              contains('保存药品失败（HTTP 400）：缺少必填字段 name'),
            ),
      ),
    );
  });

  test('HTTP 200 但 ok=false 也当失败', () async {
    final api = clientWith((http.Request request) async {
      return jsonResponse(<String, dynamic>{'ok': false, 'error': '没有可提醒的药品'});
    });
    expect(
      () => api.triggerReminder(),
      throwsA(
        isA<ApiException>().having(
          (ApiException e) => e.message,
          'message',
          contains('没有可提醒的药品'),
        ),
      ),
    );
  });

  test('非 JSON 响应（例如地址填错返回 HTML）给出中文提示', () async {
    final api = clientWith((http.Request request) async {
      return http.Response('<html>404 Not Found</html>', 404);
    });
    expect(
      () => api.fetchDashboard(),
      throwsA(
        isA<ApiException>()
            .having((ApiException e) => e.statusCode, 'statusCode', 404)
            .having(
              (ApiException e) => e.message,
              'message',
              contains('不是 JSON'),
            ),
      ),
    );
  });

  test('FastAPI 风格的 detail 错误（字符串与 422 列表）也能转成中文提示', () async {
    final api = clientWith((http.Request request) async {
      if (request.url.path == '/api/events') {
        return jsonResponse(<String, dynamic>{
          'detail': <dynamic>[
            <String, dynamic>{
              'loc': <String>['body', 'type'],
              'msg': 'Field required',
            },
          ],
        }, 422);
      }
      return jsonResponse(<String, dynamic>{'detail': '药品不存在'}, 404);
    });
    expect(
      () => api.deleteMedicine(9),
      throwsA(
        isA<ApiException>()
            .having((ApiException e) => e.statusCode, 'statusCode', 404)
            .having(
              (ApiException e) => e.message,
              'message',
              contains('删除药品失败（HTTP 404）：药品不存在'),
            ),
      ),
    );
    expect(
      () => api.createEvent(type: 'taken'),
      throwsA(
        isA<ApiException>().having(
          (ApiException e) => e.message,
          'message',
          contains('Field required'),
        ),
      ),
    );
  });

  test('SocketException → 中文无法连接提示', () async {
    final api = clientWith((http.Request request) async {
      throw const SocketException('Connection refused');
    });
    expect(
      () => api.fetchDashboard(),
      throwsA(
        isA<ApiException>().having(
          (ApiException e) => e.message,
          'message',
          allOf(contains('无法连接网关'), contains('http://192.168.43.1:8000')),
        ),
      ),
    );
  });

  test('ClientException → 中文无法连接提示', () async {
    final api = clientWith((http.Request request) async {
      throw http.ClientException(
        'Connection closed before full header was received',
      );
    });
    expect(
      () => api.health(),
      throwsA(
        isA<ApiException>().having(
          (ApiException e) => e.message,
          'message',
          contains('无法连接网关'),
        ),
      ),
    );
  });

  test('请求体：开盖、事件、提醒、添加/删除药品符合契约', () async {
    final calls = <String, Map<String, dynamic>>{};
    final api = clientWith((http.Request request) async {
      final path = request.url.path;
      if (request.method == 'POST' || request.method == 'PUT') {
        calls['${request.method} $path'] =
            jsonDecode(request.body) as Map<String, dynamic>;
      } else {
        calls['${request.method} $path'] = request.url.queryParameters.map(
          (String k, String v) => MapEntry<String, dynamic>(k, v),
        );
      }
      switch (path) {
        case '/api/device/open':
          return jsonResponse(<String, dynamic>{'ok': true, 'command_id': 123});
        case '/api/events':
          if (request.method == 'GET') {
            return jsonResponse(<String, dynamic>{
              'ok': true,
              'items': <dynamic>[],
            });
          }
          return jsonResponse(<String, dynamic>{
            'ok': true,
            'item': <String, dynamic>{
              'id': 5,
              'medicine_id': 1,
              'type': 'taken',
              'scheduled_at': null,
              'created_at': '2026-12-23T23:00:00+08:00',
            },
          });
        case '/api/reminders/trigger':
          return jsonResponse(<String, dynamic>{
            'ok': true,
            'medicine': <String, dynamic>{'id': 1, 'name': '示例药'},
            'text': '该吃药了，示例药，请按医嘱。',
            'audio_url': '/api/audio/tts_1.mp3',
          });
        case '/api/medicines':
          if (request.method == 'GET') {
            return jsonResponse(<String, dynamic>{
              'ok': true,
              'items': <dynamic>[],
            });
          }
          return jsonResponse(<String, dynamic>{
            'ok': true,
            'item': <String, dynamic>{
              'id': 9,
              'name': '示例药',
              'spec': '100mg',
              'usage': '按医嘱',
              'times': <String>['08:00'],
              'active': true,
            },
          }, 201);
        default:
          if (request.method == 'DELETE') {
            return jsonResponse(<String, dynamic>{'ok': true, 'deleted': 1});
          }
          return jsonResponse(<String, dynamic>{
            'ok': false,
            'error': 'not found',
          }, 404);
      }
    });

    final commandId = await api.openDevice(reason: 'manual', medicineId: null);
    expect(commandId, 123);
    expect(calls['POST /api/device/open'], <String, dynamic>{
      'reason': 'manual',
      'medicine_id': null,
      'user_id': 1,
    });

    final created = await api.createMedicine(
      name: '示例药',
      spec: '100mg',
      usage: '按医嘱',
      times: const <String>['08:00'],
    );
    expect(created.id, 9);
    expect(calls['POST /api/medicines'], <String, dynamic>{
      'name': '示例药',
      'spec': '100mg',
      'usage': '按医嘱',
      'times': <String>['08:00'],
      'slot': 1,
      'active': true,
      'user_id': 1,
    });

    await api.deleteMedicine(9);
    expect(calls.containsKey('DELETE /api/medicines/9'), isTrue);

    final events = await api.fetchEvents(limit: 50);
    expect(events, isEmpty);
    expect(calls['GET /api/events'], <String, dynamic>{
      'limit': '50',
      'user_id': '1',
    });

    final record = await api.createEvent(medicineId: 1, type: 'taken');
    expect(record.id, 5);
    expect(calls['POST /api/events'], <String, dynamic>{
      'medicine_id': 1,
      'type': 'taken',
      'scheduled_at': null,
      'user_id': 1,
    });

    final reminder = await api.triggerReminder();
    expect(calls['POST /api/reminders/trigger'], <String, dynamic>{
      'user_id': 1,
    });
    expect(reminder.text, '该吃药了，示例药，请按医嘱。');
    expect(reminder.audioUrl, '/api/audio/tts_1.mp3');
    expect(reminder.medicineName, '示例药');
  });

  test(
    'POST /api/vision：multipart 字段名 file、文件名与类型正确，解析 medicine/raw/need_confirm',
    () async {
      late http.Request captured;
      final api = clientWith((http.Request request) async {
        captured = request;
        return jsonResponse(<String, dynamic>{
          'ok': true,
          'medicine': <String, dynamic>{
            'name': '阿司匹林肠溶片',
            'spec': '100mg',
            'usage': '每日一次，每次1片',
          },
          'raw': '{"name":"阿司匹林肠溶片"}',
          'need_confirm': true,
        });
      });
      final bytes = Uint8List.fromList(<int>[
        0x89,
        0x50,
        0x4E,
        0x47,
        1,
        2,
        3,
        4,
      ]);
      final result = await api.recognizeMedicine(
        bytes,
        filename: 'medicine.png',
        contentType: 'image/png',
      );
      expect(result.name, '阿司匹林肠溶片');
      expect(result.spec, '100mg');
      expect(result.usage, '每日一次，每次1片');
      expect(result.needConfirm, isTrue);
      expect(result.raw, contains('阿司匹林'));
      expect(captured.method, 'POST');
      expect(captured.url.path, '/api/vision');
      expect(captured.url.queryParameters['user_id'], '1');
      expect(
        captured.headers['content-type'],
        startsWith('multipart/form-data; boundary='),
      );
      final body = latin1.decode(captured.bodyBytes);
      expect(body, contains('name="file"'));
      expect(body, contains('filename="medicine.png"'));
      expect(body, contains('content-type: image/png'));
      expect(body, contains('name="user_id"'));
    },
  );

  test('POST /api/vision 解析失败时保留模型 raw 原文', () async {
    final api = clientWith((http.Request request) async {
      return jsonResponse(<String, dynamic>{
        'ok': false,
        'error': '识药结果解析失败',
        'raw': '模型返回了一段无法解析的文本',
      });
    });
    expect(
      () => api.recognizeMedicine(
        Uint8List.fromList(<int>[1, 2, 3]),
        filename: 'medicine.jpg',
        contentType: 'image/jpeg',
      ),
      throwsA(
        isA<ApiException>()
            .having(
              (ApiException e) => e.message,
              'message',
              contains('识药结果解析失败'),
            )
            .having((ApiException e) => e.raw, 'raw', '模型返回了一段无法解析的文本'),
      ),
    );
  });

  test('超过 8MB 的图片在本地就被拒绝（不发起请求）', () async {
    var requested = false;
    final api = clientWith((http.Request request) async {
      requested = true;
      return jsonResponse(<String, dynamic>{'ok': true});
    });
    final big = Uint8List(ApiClient.maxVisionBytes + 1);
    expect(
      () => api.recognizeMedicine(
        big,
        filename: 'medicine.jpg',
        contentType: 'image/jpeg',
      ),
      throwsA(
        isA<ApiException>().having(
          (ApiException e) => e.message,
          'message',
          contains('8 MB'),
        ),
      ),
    );
    expect(requested, isFalse);
  });

  test('请求超时 60 秒由 ApiClient 统一设置', () {
    expect(ApiClient.requestTimeout, const Duration(seconds: 60));
  });

  test('userId 切换后 GET / DELETE 请求都带 user_id 查询参数', () async {
    final seen = <String, Uri>{};
    final api = clientWith((http.Request request) async {
      seen['${request.method} ${request.url.path}'] = request.url;
      final path = request.url.path;
      if (request.method == 'DELETE' && path == '/api/chat/messages') {
        return jsonResponse(<String, dynamic>{'ok': true, 'cleared': 2});
      }
      if (request.method == 'DELETE') {
        return jsonResponse(<String, dynamic>{'ok': true, 'deleted': 1});
      }
      if (request.method == 'POST') {
        return jsonResponse(<String, dynamic>{
          'ok': true,
          'item': <String, dynamic>{
            'id': 5,
            'name': '示例药',
            'spec': '100mg',
            'usage': '按医嘱',
            'times': <String>['08:00'],
            'active': true,
            'user_id': 2,
            'deleted_at': null,
          },
        });
      }
      switch (path) {
        case '/api/dashboard':
          return jsonResponse(<String, dynamic>{
            'ok': true,
            'device': <String, dynamic>{
              'id': 'medbox-01',
              'lid': 'closed',
              'online': true,
              'mode': 'mock',
            },
            'medicines_count': 0,
            'next': null,
            'today_events': <dynamic>[],
          });
        case '/api/device/state':
          return jsonResponse(<String, dynamic>{
            'ok': true,
            'device': <String, dynamic>{
              'id': 'medbox-01',
              'lid': 'closed',
              'online': true,
              'mode': 'mock',
            },
          });
        case '/api/medicines/deleted':
          return jsonResponse(<String, dynamic>{
            'ok': true,
            'items': <dynamic>[
              <String, dynamic>{
                'id': 9,
                'user_id': 2,
                'name': '已删药',
                'spec': '',
                'usage': '',
                'times': <String>[],
                'active': true,
                'deleted_at': '2026-12-24T10:00:00+08:00',
              },
            ],
          });
        case '/api/medicines':
        case '/api/events':
        case '/api/chat/messages':
          return jsonResponse(<String, dynamic>{
            'ok': true,
            'items': <dynamic>[],
          });
        case '/api/summary':
          return jsonResponse(<String, dynamic>{
            'ok': true,
            'user': <String, dynamic>{'id': 2, 'name': '李四', 'relation': '家人'},
            'days': 30,
            'since': '2026-11-25',
            'until': '2026-12-24',
            'totals': <String, dynamic>{
              'taken': 3,
              'missed': 1,
              'reminder': 2,
              'opened': 1,
            },
            'recorded_count': 4,
            'taken_rate': 0.75,
            'by_medicine': <dynamic>[],
            'daily': <dynamic>[],
            'text': 'ok',
            'disclaimer': 'd',
          });
        default:
          return jsonResponse(<String, dynamic>{
            'ok': false,
            'error': 'not found',
          }, 404);
      }
    });
    api.userId = 2;

    await api.fetchDashboard();
    await api.fetchDeviceState();
    await api.fetchMedicines();
    final deleted = await api.fetchDeletedMedicines();
    expect(deleted.single.deletedAt, '2026-12-24T10:00:00+08:00');
    expect(deleted.single.userId, 2);
    await api.fetchEvents(limit: 20);
    await api.fetchChatMessages(limit: 100);
    final summary = await api.fetchSummary(days: 30);
    expect(summary.takenRate, 0.75);
    await api.deleteMedicine(5);
    final restored = await api.restoreMedicine(5);
    expect(restored.id, 5);
    expect(await api.clearChatMessages(), 2);

    expect(seen['GET /api/dashboard']!.queryParameters['user_id'], '2');
    expect(seen['GET /api/device/state']!.queryParameters['user_id'], '2');
    expect(seen['GET /api/medicines']!.queryParameters['user_id'], '2');
    expect(seen['GET /api/medicines/deleted']!.queryParameters['user_id'], '2');
    expect(seen['GET /api/events']!.queryParameters, <String, String>{
      'limit': '20',
      'user_id': '2',
    });
    expect(seen['GET /api/chat/messages']!.queryParameters, <String, String>{
      'limit': '100',
      'user_id': '2',
    });
    expect(seen['GET /api/summary']!.queryParameters, <String, String>{
      'days': '30',
      'user_id': '2',
    });
    expect(seen['DELETE /api/medicines/5']!.queryParameters, <String, String>{
      'user_id': '2',
    });
    expect(
      seen['POST /api/medicines/5/restore']!.queryParameters,
      <String, String>{'user_id': '2'},
    );
    expect(seen['DELETE /api/chat/messages']!.queryParameters, <String, String>{
      'user_id': '2',
    });
    expect(api.userId, 2);
  });

  test('userId 切换后 JSON 请求体都带 user_id（开盖/药品/事件/提醒/对话）', () async {
    final bodies = <String, Map<String, dynamic>>{};
    final api = clientWith((http.Request request) async {
      final path = request.url.path;
      final body = jsonDecode(request.body) as Map<String, dynamic>;
      bodies['${request.method} $path'] = body;
      switch (path) {
        case '/api/device/open':
          return jsonResponse(<String, dynamic>{'ok': true, 'command_id': 1});
        case '/api/medicines':
          if (request.method == 'PATCH') {
            return jsonResponse(<String, dynamic>{
              'ok': true,
              'item': <String, dynamic>{
                'id': 5,
                'name': '示例药',
                'active': body['active'],
                'user_id': 2,
              },
            });
          }
          return jsonResponse(<String, dynamic>{
            'ok': true,
            'item': <String, dynamic>{
              'id': 5,
              'name': '示例药',
              'active': true,
              'user_id': 2,
            },
          }, 201);
        case '/api/medicines/5':
          if (request.method == 'PATCH') {
            return jsonResponse(<String, dynamic>{
              'ok': true,
              'item': <String, dynamic>{
                'id': 5,
                'name': '示例药',
                'active': body['active'],
                'user_id': 2,
              },
            });
          }
          return jsonResponse(<String, dynamic>{
            'ok': false,
            'error': 'not found',
          }, 404);
        case '/api/events':
          return jsonResponse(<String, dynamic>{
            'ok': true,
            'item': <String, dynamic>{'id': 7, 'type': 'taken', 'user_id': 2},
          });
        case '/api/reminders/trigger':
          return jsonResponse(<String, dynamic>{
            'ok': true,
            'text': '该吃药了',
            'audio_url': '',
            'medicine': null,
          });
        case '/api/chat':
          return jsonResponse(<String, dynamic>{
            'ok': true,
            'reply': '好的',
            'user_message_id': 11,
            'assistant_message_id': 12,
          });
        default:
          return jsonResponse(<String, dynamic>{
            'ok': false,
            'error': 'not found',
          }, 404);
      }
    });
    api.userId = 2;
    await api.openDevice(reason: 'manual');
    await api.createMedicine(
      name: '示例药',
      spec: '',
      usage: '',
      times: const <String>[],
    );
    await api.updateMedicineActive(5, false);
    await api.createEvent(medicineId: 5, type: 'taken');
    await api.triggerReminder(medicineId: 5);
    final reply = await api.sendChatMessage('今天吃了吗？');
    expect(reply.reply, '好的');
    expect(reply.userMessageId, 11);
    expect(reply.assistantMessageId, 12);

    expect(bodies['POST /api/device/open']!['user_id'], 2);
    expect(bodies['POST /api/medicines']!['user_id'], 2);
    expect(bodies['PATCH /api/medicines/5'], <String, dynamic>{
      'active': false,
      'user_id': 2,
    });
    expect(bodies['POST /api/events']!['user_id'], 2);
    expect(bodies['POST /api/reminders/trigger'], <String, dynamic>{
      'user_id': 2,
      'medicine_id': 5,
    });
    expect(bodies['POST /api/chat'], <String, dynamic>{
      'message': '今天吃了吗？',
      'user_id': 2,
    });

    api.userId = 0;
    expect(api.userId, 1);
  });

  test('用药人接口：GET/POST/PATCH /api/users 解析与请求体', () async {
    final calls = <String, Map<String, dynamic>>{};
    final api = clientWith((http.Request request) async {
      final path = request.url.path;
      final body = request.body.trim().isEmpty
          ? <String, dynamic>{}
          : jsonDecode(request.body) as Map<String, dynamic>;
      if (request.method == 'GET') {
        calls['GET $path'] = request.url.queryParameters.map(
          (String k, String v) => MapEntry<String, dynamic>(k, v),
        );
        return jsonResponse(<String, dynamic>{
          'ok': true,
          'default_user_id': 1,
          'items': <dynamic>[
            <String, dynamic>{
              'id': 1,
              'name': '张三',
              'relation': '本人',
              'created_at': '2026-12-24T09:00:00+08:00',
              'updated_at': '2026-12-24T09:00:00+08:00',
            },
            <String, dynamic>{'id': 2, 'name': '李四', 'relation': '家人'},
          ],
        });
      }
      calls['${request.method} $path'] = body;
      return jsonResponse(<String, dynamic>{
        'ok': true,
        'item': <String, dynamic>{
          'id': 3,
          'name': body['name'] ?? '李四',
          'relation': body['relation'] ?? '家人',
        },
      });
    });
    final users = await api.fetchUsers();
    expect(users, hasLength(2));
    expect(users.first.name, '张三');
    expect(users.first.relation, '本人');
    expect(users.first.displayName, '张三');
    expect(users[1].id, 2);
    expect(calls['GET /api/users'], isEmpty);

    final created = await api.createUser(name: '王五', relation: '邻居');
    expect(created.id, 3);
    expect(calls['POST /api/users'], <String, dynamic>{
      'name': '王五',
      'relation': '邻居',
    });

    final updated = await api.updateUser(3, name: '王五五');
    expect(updated.name, '王五五');
    expect(calls['PATCH /api/users/3'], <String, dynamic>{'name': '王五五'});
    expect(
      () => api.updateUser(3),
      throwsA(
        isA<ApiException>().having(
          (ApiException e) => e.message,
          'message',
          contains('没有需要修改的内容'),
        ),
      ),
    );
    expect(UserInfo.fromJson(<String, dynamic>{'id': 9}).displayName, '用药人 #9');
  });

  test('Chat：历史消息解析、role 标记，清空返回 cleared', () async {
    final api = clientWith((http.Request request) async {
      if (request.method == 'GET') {
        return jsonResponse(<String, dynamic>{
          'ok': true,
          'items': <dynamic>[
            <String, dynamic>{
              'id': 1,
              'user_id': 1,
              'role': 'user',
              'content': '今天吃药了吗？',
              'created_at': '2026-12-24T10:00:00+08:00',
            },
            <String, dynamic>{
              'id': 2,
              'user_id': 1,
              'role': 'assistant',
              'content': '今天还没有记录。',
              'created_at': '2026-12-24T10:00:02+08:00',
            },
          ],
        });
      }
      if (request.method == 'DELETE') {
        return jsonResponse(<String, dynamic>{'ok': true, 'cleared': '2'});
      }
      return jsonResponse(<String, dynamic>{
        'ok': false,
        'error': 'unexpected',
      }, 500);
    });
    final items = await api.fetchChatMessages();
    expect(items.map((ChatMessage m) => m.content).toList(), <String>[
      '今天吃药了吗？',
      '今天还没有记录。',
    ]);
    expect(items.first.isUser, isTrue);
    expect(items.last.isUser, isFalse);
    expect(items.last.roleLabel, 'AI 助手');
    expect(await api.clearChatMessages(), 2);
  });

  test('Summary：taken_rate 为 null、缺省列表时安全解析', () async {
    final api = clientWith((http.Request request) async {
      return jsonResponse(<String, dynamic>{
        'ok': true,
        'user': <String, dynamic>{'id': 1, 'name': '张三', 'relation': '本人'},
        'days': 7,
        'since': '2026-12-18',
        'until': '2026-12-24',
        'totals': <String, dynamic>{
          'taken': 0,
          'missed': 0,
          'reminder': 1,
          'opened': 0,
        },
        'recorded_count': 0,
        'taken_rate': null,
        'text': '暂无足够记录',
        'disclaimer': '仅作提醒参考，不构成医疗建议',
      });
    });
    final s = await api.fetchSummary(days: 7);
    expect(s.takenRate, isNull);
    expect(s.recordedCount, 0);
    expect(s.byMedicine, isEmpty);
    expect(s.daily, isEmpty);
    expect(s.totals.reminder, 1);
    expect(s.disclaimer, contains('不构成医疗建议'));
    expect(s.user?.displayName, '张三');
  });

  test('fetchCameraSnapshot 请求 snapshot.png、带时间戳并返回 PNG 字节', () async {
    late Uri seen;
    final png = <int>[0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 1, 2, 3];
    final api = clientWith((http.Request request) async {
      seen = request.url;
      expect(request.headers['Accept'], 'image/png');
      return http.Response.bytes(
        png,
        200,
        headers: <String, String>{'content-type': 'image/png'},
      );
    });

    final bytes = await api.fetchCameraSnapshot();

    expect(seen.path, '/api/camera/snapshot.png');
    expect(seen.queryParameters['t'], isNotEmpty);
    expect(bytes, png);
  });

  test('fetchCameraSnapshot 把网关 502 JSON 转成中文错误', () async {
    final api = clientWith((http.Request request) async {
      return jsonResponse(<String, dynamic>{
        'ok': false,
        'error': '读取板子画面失败：板子未响应或网络不通',
      }, 502);
    });

    expect(
      () => api.fetchCameraSnapshot(),
      throwsA(
        isA<ApiException>()
            .having((ApiException e) => e.statusCode, 'statusCode', 502)
            .having(
              (ApiException e) => e.message,
              'message',
              contains('读取摄像头画面失败（HTTP 502）：读取板子画面失败：板子未响应或网络不通'),
            ),
      ),
    );
  });

  test('fetchCameraSnapshot 拒绝 HTTP 200 但不是 PNG 的内容', () async {
    final api = clientWith((http.Request request) async {
      return http.Response('<html>not an image</html>', 200);
    });

    expect(
      () => api.fetchCameraSnapshot(),
      throwsA(
        isA<ApiException>().having(
          (ApiException e) => e.message,
          'message',
          contains('不是 PNG 图片'),
        ),
      ),
    );
  });

  test('fetchCameraSnapshot 网络异常给出手机/电脑同网提示', () async {
    final api = clientWith((http.Request request) async {
      throw const SocketException('connection refused');
    });

    expect(
      () => api.fetchCameraSnapshot(),
      throwsA(
        isA<ApiException>().having(
          (ApiException e) => e.message,
          'message',
          contains('手机与电脑在同一 WiFi/热点'),
        ),
      ),
    );
  });

  test('commandServo POST 正确的 slot/action JSON 并返回 command_id', () async {
    late http.Request seen;
    final api = clientWith((http.Request request) async {
      seen = request;
      return jsonResponse(<String, dynamic>{'ok': true, 'command_id': 42});
    });

    final id = await api.commandServo(slot: 2, action: 'open');

    expect(id, 42);
    expect(seen.method, 'POST');
    expect(seen.url.toString(), 'http://192.168.43.1:8000/api/device/servo');
    expect(seen.headers['Content-Type'], contains('application/json'));
    expect(jsonDecode(seen.body), <String, dynamic>{
      'slot': 2,
      'action': 'open',
    });
  });

  test('commandServo 的 ok 不为 true / 缺 command_id 都转中文错误', () async {
    final notOk = clientWith((http.Request request) async {
      return jsonResponse(<String, dynamic>{'ok': false, 'error': '仓位忙'});
    });
    expect(
      () => notOk.commandServo(slot: 1, action: 'open'),
      throwsA(
        isA<ApiException>().having(
          (ApiException e) => e.message,
          'message',
          contains('开合药仓失败：仓位忙'),
        ),
      ),
    );

    // ok=true 但没有 command_id：无法确认命令已入队。
    final noId = clientWith((http.Request request) async {
      return jsonResponse(<String, dynamic>{'ok': true});
    });
    expect(
      () => noId.commandServo(slot: 1, action: 'close'),
      throwsA(
        isA<ApiException>().having(
          (ApiException e) => e.message,
          'message',
          contains('缺少 command_id'),
        ),
      ),
    );

    // 网关明确报错（SQLite 以字符串返回 command_id 也要能解析）。
    final httpError = clientWith((http.Request request) async {
      return jsonResponse(<String, dynamic>{'detail': '舵机命令入队失败：设备未连接'}, 503);
    });
    expect(
      () => httpError.commandServo(slot: 3, action: 'open'),
      throwsA(
        isA<ApiException>()
            .having((ApiException e) => e.statusCode, 'statusCode', 503)
            .having(
              (ApiException e) => e.message,
              'message',
              contains('开合药仓失败（HTTP 503）：舵机命令入队失败：设备未连接'),
            ),
      ),
    );

    final stringId = clientWith((http.Request request) async {
      return jsonResponse(<String, dynamic>{'ok': true, 'command_id': '77'});
    });
    expect(await stringId.commandServo(slot: 1, action: 'open'), 77);
  });

  test('commandServo 本地校验仓位与动作，非法参数不发请求', () async {
    var requested = false;
    final api = clientWith((http.Request request) async {
      requested = true;
      return jsonResponse(<String, dynamic>{'ok': true, 'command_id': 1});
    });

    expect(
      () => api.commandServo(slot: 0, action: 'open'),
      throwsA(
        isA<ApiException>().having(
          (ApiException e) => e.message,
          'message',
          contains('仓位编号'),
        ),
      ),
    );
    expect(
      () => api.commandServo(slot: 4, action: 'open'),
      throwsA(
        isA<ApiException>().having(
          (ApiException e) => e.message,
          'message',
          contains('仓位编号'),
        ),
      ),
    );
    expect(
      () => api.commandServo(slot: 1, action: 'toggle'),
      throwsA(
        isA<ApiException>().having(
          (ApiException e) => e.message,
          'message',
          contains('动作只能是 open'),
        ),
      ),
    );
    expect(requested, isFalse);
  });

  test(
    'fetchDashboard 解析 servo_states / environment / environment_alerts',
    () async {
      final api = clientWith((http.Request request) async {
        return jsonResponse(<String, dynamic>{
          'ok': true,
          'device': <String, dynamic>{
            'id': 'medbox-01',
            'lid': 'closed',
            'online': true,
            'mode': 'device',
          },
          'medicines_count': 2,
          'next': null,
          'today_events': <dynamic>[],
          'servo_states': <dynamic>[
            <String, dynamic>{
              'slot': 1,
              'state': 'open',
              'angle': 90,
              'updated_at': '2026-12-25T10:00:00+08:00',
            },
            <String, dynamic>{'slot': 2, 'state': 'closed', 'angle': '0'},
            // 越界角度当成无效读数，避免界面显示 999°。
            <String, dynamic>{'slot': 3, 'state': 'closed', 'angle': 999},
          ],
          'environment': <String, dynamic>{
            'temp_c': '26.5',
            'humidity_pct': 55,
            'alert': true,
            'reasons': <dynamic>['温度 26.5 ℃ 高于上限 25.0 ℃', ''],
            'updated_at': '2026-12-25T10:00:00+08:00',
            'thresholds': <String, dynamic>{
              'temp_min_c': 18,
              'temp_max_c': 25,
              'humidity_min_pct': 40,
              'humidity_max_pct': 70,
            },
          },
          'environment_alerts': <dynamic>[
            <String, dynamic>{
              'id': 7,
              'kind': 'temp_high',
              'message': '温度 26.5 ℃ 超过上限 25.0 ℃',
              'created_at': '2026-12-25T09:00:00+08:00',
            },
            <String, dynamic>{
              'id': 8,
              'kind': 'humidity_low',
              'message': '湿度过低',
            },
          ],
        });
      });

      final dashboard = await api.fetchDashboard();

      expect(dashboard.servoStates, hasLength(3));
      final left = dashboard.servoStates.first;
      expect(left.slot, 1);
      expect(left.slotLabel, '左仓');
      expect(left.isOpen, isTrue);
      expect(left.stateLabel, '已打开');
      expect(left.angle, 90);
      expect(left.updatedAt, '2026-12-25T10:00:00+08:00');
      expect(dashboard.servoStates[1].angle, 0);
      expect(dashboard.servoStates[2].angle, isNull);
      expect(servoSlotLabel(2), '中仓');
      expect(servoSlotLabel(3), '右仓');

      final env = dashboard.environment!;
      expect(env.tempC, 26.5);
      expect(env.humidityPct, 55);
      expect(env.alert, isTrue);
      expect(env.reasons, hasLength(1));
      expect(env.reasons.single, contains('高于上限'));
      expect(env.thresholds.tempMinC, 18);
      expect(env.thresholds.tempMaxC, 25);
      expect(env.thresholds.humidityMinPct, 40);
      expect(env.thresholds.humidityMaxPct, 70);
      expect(env.hasReading, isTrue);

      expect(dashboard.environmentAlerts, hasLength(2));
      expect(dashboard.environmentAlerts.first.id, 7);
      expect(dashboard.environmentAlerts.first.kindLabel, '温度过高');
      expect(dashboard.environmentAlerts[1].kindLabel, '湿度过低');
    },
  );

  test('旧版 dashboard 缺少/类型不符的 servo、environment 字段时安全降级', () async {
    final api = clientWith((http.Request request) async {
      return jsonResponse(<String, dynamic>{
        'ok': true,
        'device': <String, dynamic>{'id': 'medbox-01', 'lid': 'closed'},
        'medicines_count': 0,
        // 字段类型不符（不是列表/对象）也不能崩。
        'servo_states': 'not-a-list',
        'environment': 42,
        'environment_alerts': <String, dynamic>{'id': 1},
      });
    });

    final dashboard = await api.fetchDashboard();

    expect(dashboard.device.id, 'medbox-01');
    expect(dashboard.servoStates, isEmpty);
    expect(dashboard.environment, isNull);
    expect(dashboard.environmentAlerts, isEmpty);
    // copyWith（刷新设备状态时使用）不能丢掉这三个字段。
    final copied = dashboard.copyWith(
      device: DeviceInfo.fromJson(<String, dynamic>{'id': 'x', 'lid': 'open'}),
    );
    expect(copied.servoStates, isEmpty);
    expect(copied.environment, isNull);
    expect(copied.environmentAlerts, isEmpty);
  });

  test('ChatMessage source：voice 解析，缺失/异常回退 text，旧构造兼容', () {
    expect(
      const ChatMessage(id: 1, role: 'user', content: '旧构造').source,
      'text',
    );
    final voice = ChatMessage.fromJson(<String, dynamic>{
      'id': 1,
      'role': 'user',
      'content': '语音来的',
      'source': 'voice',
    });
    expect(voice.source, 'voice');
    expect(voice.isVoice, isTrue);
    expect(voice.voiceLabel, '语音提问');
    expect(voice.roleLabel, '我');
    final reply = ChatMessage.fromJson(<String, dynamic>{
      'id': 2,
      'role': 'assistant',
      'content': '语音回的',
      'source': ' Voice ',
    });
    expect(reply.source, 'voice');
    expect(reply.voiceLabel, '语音回复');
    expect(reply.roleLabel, 'AI 助手');
    final missing = ChatMessage.fromJson(<String, dynamic>{
      'id': 3,
      'role': 'assistant',
      'content': '旧数据',
    });
    expect(missing.source, 'text');
    expect(missing.isVoice, isFalse);
    expect(missing.voiceLabel, '');
    for (final dynamic bad in <dynamic>[
      null,
      123,
      true,
      <String>['voice'],
      <String, String>{'x': 'voice'},
      'audio',
      '',
    ]) {
      final msg = ChatMessage.fromJson(<String, dynamic>{
        'id': 4,
        'role': 'user',
        'content': 'x',
        'source': bad,
      });
      expect(msg.source, 'text', reason: '非法 source=$bad 应回退 text');
    }
    expect(
      const ChatMessage(
        id: 5,
        role: 'user',
        content: 'x',
        source: 'voice',
      ).voiceLabel,
      '语音提问',
    );
  });

  test(
    'ackReminder POST /api/reminders/ack 只带 id；非法 id 本地拒绝；404 中文报错',
    () async {
      final List<http.Request> requests = <http.Request>[];
      final api = clientWith((http.Request request) async {
        requests.add(request);
        final body = jsonDecode(request.body) as Map<String, dynamic>;
        if (body['id'] == 404) {
          return jsonResponse(<String, dynamic>{
            'ok': false,
            'error': '提醒不存在',
          }, 404);
        }
        return jsonResponse(<String, dynamic>{
          'ok': true,
          'id': body['id'],
          'status': 'acked',
        });
      });
      await api.ackReminder(7);
      expect(requests, hasLength(1));
      expect(requests.single.method, 'POST');
      expect(requests.single.url.path, '/api/reminders/ack');
      expect(jsonDecode(requests.single.body), <String, dynamic>{'id': 7});

      expect(
        () => api.ackReminder(0),
        throwsA(
          isA<ApiException>().having(
            (ApiException e) => e.message,
            'message',
            contains('id 无效'),
          ),
        ),
      );
      expect(requests, hasLength(1), reason: '非法 id 不发请求');
      expect(
        () => api.ackReminder(404),
        throwsA(
          isA<ApiException>()
              .having((ApiException e) => e.statusCode, 'statusCode', 404)
              .having(
                (ApiException e) => e.message,
                'message',
                allOf(contains('确认提醒失败（HTTP 404）'), contains('提醒不存在')),
              ),
        ),
      );
    },
  );

  test('fetchDashboard 解析 due_reminders、copyWith 保留；缺字段/类型不符安全降级', () async {
    final api = clientWith((http.Request request) async {
      return jsonResponse(<String, dynamic>{
        'ok': true,
        'device': <String, dynamic>{'id': 'medbox-01', 'lid': 'closed'},
        'medicines_count': 2,
        'next': null,
        'today_events': <dynamic>[],
        'due_reminders': <dynamic>[
          <String, dynamic>{
            'id': 11,
            'user_id': 1,
            'medicine_id': 3,
            'name': '降压药',
            'scheduled_for': '2026-12-26T08:00:00+08:00',
            'scheduled_time': '08:00',
            'text': '该吃药了，降压药，请按医嘱。',
            'audio_url': '/api/audio/tts_11.mp3',
            'status': 'pending',
            'created_at': '2026-12-26T08:00:01+08:00',
            'acked_at': null,
          },
          // 兼容 medicine_name 与字符串 id / 数字 medicine_id；时间从 scheduled_for 取。
          <String, dynamic>{
            'id': '12',
            'medicine_id': '4',
            'medicine_name': '补钙药',
            'scheduled_for': '2026-12-26T20:30:00+08:00',
            'status': 'pending',
          },
          'bad-item',
          // 没有有效 id：保留（id=0），显示退回“药品 #id”，界面禁用确认。
          <String, dynamic>{'medicine_id': 5, 'name': '', 'status': 'pending'},
        ],
      });
    });
    final dashboard = await api.fetchDashboard();
    expect(dashboard.dueReminders, hasLength(3));
    final first = dashboard.dueReminders.first;
    expect(first.id, 11);
    expect(first.userId, 1);
    expect(first.medicineId, 3);
    expect(first.medicineName, '降压药');
    expect(first.displayName, '降压药');
    expect(first.scheduledTime, '08:00');
    expect(first.timeLabel, '08:00');
    expect(first.text, contains('请按医嘱'));
    expect(first.audioUrl, '/api/audio/tts_11.mp3');
    expect(first.status, 'pending');
    expect(first.isPending, isTrue);
    expect(first.statusLabel, '待确认');
    expect(first.createdAt, isNotNull);
    final second = dashboard.dueReminders[1];
    expect(second.id, 12);
    expect(second.medicineId, 4);
    expect(second.medicineName, '补钙药');
    expect(second.scheduledTime, '');
    expect(second.timeLabel, '20:30');
    final third = dashboard.dueReminders[2];
    expect(third.id, 0);
    expect(third.displayName, '药品 #5');

    final copied = dashboard.copyWith(
      device: DeviceInfo.fromJson(<String, dynamic>{'id': 'x', 'lid': 'open'}),
    );
    expect(copied.dueReminders, same(dashboard.dueReminders));
    expect(copied.dueReminders.first.displayName, '降压药');

    // 旧版网关完全没有 due_reminders，或字段类型不对 → 空列表。
    expect(
      DashboardData.fromJson(<String, dynamic>{
        'device': <String, dynamic>{'id': 'x'},
      }).dueReminders,
      isEmpty,
    );
    for (final dynamic bad in <dynamic>[
      'not-a-list',
      42,
      <String, dynamic>{'id': 1},
      null,
    ]) {
      final d = DashboardData.fromJson(<String, dynamic>{
        'device': <String, dynamic>{},
        'due_reminders': bad,
      });
      expect(d.dueReminders, isEmpty, reason: 'due_reminders=$bad 应降级为空');
    }
    final mixed = DashboardData.fromJson(<String, dynamic>{
      'device': <String, dynamic>{},
      'due_reminders': <dynamic>[
        null,
        'x',
        3,
        <String, dynamic>{'id': 5, 'name': '仅名字'},
      ],
    });
    expect(mixed.dueReminders.map((DueReminder r) => r.id).toList(), <int>[5]);
  });

  test('本地通知正文包含药名/计划时间/提醒文本（纯函数，不触碰插件）', () {
    final reminder = DueReminder.fromJson(<String, dynamic>{
      'id': 1,
      'name': '降压药',
      'scheduled_time': '08:00',
      'text': '该吃药了，降压药，请按医嘱。',
      'status': 'pending',
    });
    expect(kDueReminderNotificationTitle, '该吃药了 · 药安心');
    final body = buildDueReminderNotificationBody(reminder);
    expect(body, contains('降压药'));
    expect(body, contains('08:00'));
    expect(body, contains('请按医嘱'));
    final noText = DueReminder.fromJson(<String, dynamic>{
      'id': 2,
      'medicine_id': 9,
      'status': 'pending',
    });
    expect(buildDueReminderNotificationBody(noText), contains('药品 #9'));
  });

  test('PATCH 编辑药品 / PUT 仓位命名：请求体与解析符合新契约', () async {
    final Map<String, Map<String, dynamic>> calls =
        <String, Map<String, dynamic>>{};
    final api = clientWith((http.Request request) async {
      final String key = '${request.method} ${request.url.path}';
      calls[key] = jsonDecode(request.body) as Map<String, dynamic>;
      if (request.method == 'PATCH') {
        return jsonResponse(<String, dynamic>{
          'ok': true,
          'item': <String, dynamic>{
            'id': 9,
            'user_id': 1,
            'slot': 3,
            'name': '示例药-改',
            'spec': '20mg',
            'usage': '饭后服用',
            'times': <String>['08:00', '20:00'],
            'active': true,
          },
        });
      }
      final dynamic items = calls[key]!['items'];
      return jsonResponse(<String, dynamic>{'ok': true, 'items': items});
    });

    final updated = await api.updateMedicine(
      9,
      name: '示例药-改',
      spec: '20mg',
      usage: '饭后服用',
      times: const <String>['08:00', '20:00'],
      slot: 3,
      active: true,
    );
    expect(calls['PATCH /api/medicines/9'], <String, dynamic>{
      'name': '示例药-改',
      'spec': '20mg',
      'usage': '饭后服用',
      'times': <String>['08:00', '20:00'],
      'slot': 3,
      'user_id': 1,
      'active': true,
    });
    expect(updated.slot, 3);
    expect(updated.times, <String>['08:00', '20:00']);

    final names = await api.updateSlotNames(<int, String>{
      1: '降压药',
      2: '维生素',
      3: '胃药',
    });
    expect(calls['PUT /api/slot_names'], <String, dynamic>{
      'items': <Map<String, dynamic>>[
        <String, dynamic>{'slot': 1, 'name': '降压药'},
        <String, dynamic>{'slot': 2, 'name': '维生素'},
        <String, dynamic>{'slot': 3, 'name': '胃药'},
      ],
    });
    expect(names, <int, String>{1: '降压药', 2: '维生素', 3: '胃药'});
  });

  test('模型解析：Medicine.slot 默认 1、Dashboard.slotNames 默认左/中/右', () {
    final Medicine oldMedicine = Medicine.fromJson(<String, dynamic>{
      'id': 1,
      'name': '旧药',
      'spec': '',
      'usage': '',
      'times': <String>[],
      'active': true,
    });
    expect(oldMedicine.slot, 1);
    final Medicine weired = Medicine.fromJson(<String, dynamic>{
      'id': 2,
      'name': '坏 slot',
      'times': <String>[],
      'slot': 9,
    });
    expect(weired.slot, 1);
    final DashboardData d = DashboardData.fromJson(<String, dynamic>{
      'device': <String, dynamic>{'id': 'medbox-01'},
      'slot_names': <Map<String, dynamic>>[
        <String, dynamic>{'slot': 1, 'name': '降压药'},
        <String, dynamic>{'slot': 2, 'name': ' '},
      ],
    });
    expect(d.slotNames[1], '降压药');
    expect(d.slotNames[2], '中仓');
    expect(d.slotNames[3], '右仓');
    expect(
      DashboardData.fromJson(<String, dynamic>{
        'device': <String, dynamic>{'id': 'x'},
      }).slotNames[1],
      '左仓',
    );
  });
}
