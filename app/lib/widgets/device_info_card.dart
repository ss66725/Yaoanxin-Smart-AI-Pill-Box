import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../api/api_client.dart';
import '../app_state.dart';
import '../models.dart';
import '../utils/format_utils.dart';
import 'state_views.dart';

/// 药盒设备信息 + 打开药盒盖 + 刷新状态。
///
/// 本轮从首页移到「设置」页；首页顶部保留网关连接状态小标签即可。
/// 打开药盒盖仍走旧接口 `POST /api/device/open`，随后每秒轮询 `GET /api/device/state`
/// 直到看到已打开再自动回关；只用于取药，不写 taken。药仓开合仍在首页「药仓打开」卡片。
class DeviceInfoCard extends StatefulWidget {
  const DeviceInfoCard({super.key, required this.appState});

  final AppState appState;

  @override
  State<DeviceInfoCard> createState() => _DeviceInfoCardState();
}

class _DeviceInfoCardState extends State<DeviceInfoCard> {
  DeviceInfo? _device;
  FaceCheckin? _face;
  bool _loading = true;
  String? _loadError;

  bool _opening = false;
  bool _deviceBusy = false;
  String? _deviceError;
  String? _openStatus;
  Timer? _pollTimer;
  bool _pollBusy = false;
  bool _sawOpen = false;
  int _pollCount = 0;
  static const int _maxPollTicks = 15;

  @override
  void initState() {
    super.initState();
    _load(showLoading: true);
  }

  @override
  void dispose() {
    _pollTimer?.cancel();
    super.dispose();
  }

  Future<void> _load({bool showLoading = false}) async {
    if (showLoading && mounted) {
      setState(() {
        _loading = true;
        _loadError = null;
      });
    }
    try {
      final DashboardData data = await widget.appState.api.fetchDashboard();
      if (!mounted) return;
      setState(() {
        _device = data.device;
        _face = data.lastFaceCheckin;
        _loading = false;
        _loadError = null;
      });
    } on ApiException catch (e) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _loadError = e.message;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _loadError = '加载设备信息失败：$e';
      });
    }
  }

  Future<void> _refreshDevice() async {
    if (_deviceBusy || _opening) return;
    setState(() {
      _deviceBusy = true;
      _deviceError = null;
    });
    try {
      final DeviceInfo device = await widget.appState.api.fetchDeviceState();
      if (!mounted) return;
      setState(() {
        _deviceBusy = false;
        _device = device;
      });
    } on ApiException catch (e) {
      if (!mounted) return;
      setState(() {
        _deviceBusy = false;
        _deviceError = e.message;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _deviceBusy = false;
        _deviceError = '刷新设备状态失败：$e';
      });
    }
  }

  // ---------------------------------------------------------------------------
  // 打开药盒盖（旧接口 /api/device/open）：POST → 轮询 GET /api/device/state
  // ---------------------------------------------------------------------------

  Future<void> _openLid() async {
    if (_opening) return;
    final bool? confirmed = await showDialog<bool>(
      context: context,
      builder: (BuildContext ctx) => AlertDialog(
        title: const Text('确认打开药盒盖？'),
        content: const Text(
          '将向药盒发送“打开药盒盖”指令，由设备执行。\n\n'
          '演示模式会自动模拟盒盖打开并在几秒后回关；真机需要 S3 在线并上报状态。\n\n'
          '打开药盒盖只用于取药，不会自动标记为已服用。\n'
          '如果要打开某个药仓，请回首页「药仓打开」卡片操作。',
        ),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text('确认打开药盒盖'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;

    setState(() {
      _opening = true;
      _deviceError = null;
      _openStatus = '正在发送打开药盒盖指令…';
      _sawOpen = false;
      _pollCount = 0;
    });

    try {
      final int? commandId = await widget.appState.api.openDevice(
        reason: 'manual',
      );
      if (!mounted) return;
      setState(() {
        _openStatus =
            '打开药盒盖指令已发送${commandId != null ? '（命令 #$commandId）' : ''}，正在等待药盒状态更新…';
      });
      _startPolling();
    } on ApiException catch (e) {
      if (!mounted) return;
      setState(() {
        _opening = false;
        _openStatus = null;
        _deviceError = e.message;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _opening = false;
        _openStatus = null;
        _deviceError = '打开药盒盖失败：$e';
      });
    }
  }

  void _startPolling() {
    _pollTimer?.cancel();
    _pollTick();
    _pollTimer = Timer.periodic(const Duration(seconds: 1), (_) => _pollTick());
  }

  Future<void> _pollTick() async {
    if (_pollBusy || !mounted) return;
    _pollBusy = true;
    _pollCount++;
    try {
      final DeviceInfo device = await widget.appState.api.fetchDeviceState();
      if (!mounted) return;
      final bool opened = device.isOpen;
      if (opened) _sawOpen = true;
      setState(() {
        _device = device;
        _deviceError = null;
        if (opened) {
          _openStatus = '药盒盖已打开（${device.modeLabel}），几秒后会自动关闭，正在等待合盖…';
        } else if (_sawOpen) {
          _openStatus = '药盒盖已关闭，打开药盒盖流程完成。';
        } else {
          _openStatus = '正在等待药盒上报“已打开”…（第 $_pollCount 次检查）';
        }
      });
      if (_sawOpen && !opened) {
        _stopPolling(timedOut: false);
      } else if (_pollCount >= _maxPollTicks) {
        _stopPolling(timedOut: !_sawOpen);
      }
    } on ApiException catch (e) {
      if (!mounted) return;
      if (_pollCount >= _maxPollTicks) {
        setState(() => _deviceError = '轮询设备状态失败：${e.message}');
        _stopPolling(timedOut: !_sawOpen);
      }
    } finally {
      _pollBusy = false;
    }
  }

  void _stopPolling({required bool timedOut}) {
    _pollTimer?.cancel();
    _pollTimer = null;
    if (!mounted) return;
    setState(() {
      _opening = false;
      if (timedOut) {
        _openStatus =
            '已发送打开药盒盖指令，但 $_maxPollTicks 秒内没有看到“已打开”：演示模式请稍后重试；'
            '真机模式需 S3 轮询 /api/device/command 并上报 /api/device/state。';
      }
    });
    // 打开药盒盖会产生 opened 事件；顺带刷新设备信息/最近人脸识别。
    unawaited(_load(showLoading: false));
  }

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final ColorScheme cs = theme.colorScheme;
    final DeviceInfo? device = _device;

    if (_loading && device == null) {
      return InfoCard(
        key: const Key('settings_device_card'),
        child: Row(
          children: <Widget>[
            const SizedBox(
              width: 20,
              height: 20,
              child: CircularProgressIndicator(strokeWidth: 2.4),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: Text(
                '正在加载药盒设备信息…',
                style: theme.textTheme.bodyMedium,
              ),
            ),
          ],
        ),
      );
    }

    if (device == null) {
      return InfoCard(
        key: const Key('settings_device_card'),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Row(
              children: <Widget>[
                Icon(Icons.sensors, color: cs.primary),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    '药盒设备',
                    style: theme.textTheme.titleMedium?.copyWith(
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 8),
            Text(
              _loadError ?? '暂未获取到药盒设备信息。',
              style: theme.textTheme.bodySmall?.copyWith(
                color: cs.onSurfaceVariant,
                height: 1.4,
              ),
            ),
            const SizedBox(height: 8),
            OutlinedButton.icon(
              key: const Key('settings_device_retry_button'),
              onPressed: () => _load(showLoading: true),
              icon: const Icon(Icons.refresh),
              label: const Text('重新加载设备信息'),
            ),
          ],
        ),
      );
    }

    final FaceCheckin? face = _face;
    return InfoCard(
      key: const Key('settings_device_card'),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Row(
            children: <Widget>[
              Icon(Icons.sensors, color: cs.primary),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  '药盒设备',
                  style: theme.textTheme.titleMedium?.copyWith(
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              StatusBadge(
                label: device.online ? '在线' : '离线',
                icon: device.online ? Icons.wifi : Icons.wifi_off,
                background: device.online
                    ? cs.primaryContainer
                    : cs.errorContainer,
                foreground: device.online
                    ? cs.onPrimaryContainer
                    : cs.onErrorContainer,
              ),
            ],
          ),
          const SizedBox(height: 6),
          Text(
            '设备信息已从首页移到这里；首页只保留顶部连接状态标签。',
            style: theme.textTheme.bodySmall?.copyWith(
              color: cs.onSurfaceVariant,
              height: 1.4,
            ),
          ),
          const SizedBox(height: 10),
          InfoRow(label: '设备 ID', value: device.id),
          InfoRow(label: '盒盖', value: device.lidLabel),
          InfoRow(label: '模式', value: device.modeLabel),
          InfoRow(label: '最后上报', value: lastSeenLabel(device.lastSeen)),
          InfoRow(
            label: '最近人脸识别',
            value: face == null
                ? '暂无（识别到人只作提醒，不代表已服药）'
                : '${face.displayName} · 相似度 ${(face.similarity * 100).toStringAsFixed(0)}% · ${formatDateTime(face.createdAt)}',
          ),
          Padding(
            padding: const EdgeInsets.only(top: 4),
            child: Row(
              children: <Widget>[
                Icon(
                  device.isOpen ? Icons.lock_open : Icons.lock_outline,
                  size: 16,
                  color: device.isOpen ? cs.tertiary : cs.onSurfaceVariant,
                ),
                const SizedBox(width: 6),
                Text(
                  device.isOpen ? '盒盖当前：已打开' : '盒盖当前：${device.lidLabel}',
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: device.isOpen ? cs.tertiary : cs.onSurfaceVariant,
                  ),
                ),
              ],
            ),
          ),
          if (device.mode == 'mock')
            Padding(
              padding: const EdgeInsets.only(top: 4),
              child: Text(
                '演示模式（Mock）：打开药盒盖后 lid 变 open，几秒后自动回 closed。',
                style: theme.textTheme.bodySmall?.copyWith(
                  color: cs.onSurfaceVariant,
                ),
              ),
            ),
          const SizedBox(height: 12),
          Row(
            children: <Widget>[
              Expanded(
                child: FilledButton.icon(
                  key: const Key('settings_open_lid_button'),
                  onPressed: _opening ? null : _openLid,
                  icon: _opening
                      ? const SizedBox(
                          width: 18,
                          height: 18,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : const Icon(Icons.lock_open),
                  label: Text(_opening ? '正在打开…' : '打开药盒盖'),
                ),
              ),
              const SizedBox(width: 8),
              OutlinedButton.icon(
                key: const Key('settings_device_refresh_button'),
                onPressed: (_opening || _deviceBusy) ? null : _refreshDevice,
                icon: _deviceBusy
                    ? const SizedBox(
                        width: 18,
                        height: 18,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : const Icon(Icons.refresh),
                label: const Text('刷新状态'),
              ),
            ],
          ),
          if (_openStatus != null) ...<Widget>[
            const SizedBox(height: 10),
            BannerMessage(
              key: const Key('settings_device_open_status'),
              icon: Icons.info_outline,
              text: _openStatus!,
            ),
          ],
          if (_deviceError != null) ...<Widget>[
            const SizedBox(height: 10),
            BannerMessage(
              key: const Key('settings_device_error'),
              icon: Icons.error_outline,
              text: _deviceError!,
              background: cs.errorContainer,
              foreground: cs.onErrorContainer,
            ),
          ],
        ],
      ),
    );
  }
}
