import 'dart:async';

import 'package:audioplayers/audioplayers.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../api/api_client.dart';
import '../app_state.dart';
import '../models.dart';
import '../utils/format_utils.dart';
import '../widgets/event_badge.dart';
import '../widgets/state_views.dart';
import 'camera_preview_page.dart';
import 'chat_page.dart';
import 'summary_page.dart';
import 'vision_page.dart';

/// 首页：下次服药、设备状态（开盖/刷新）、模拟提醒（TTS 播放）、拍照识药、标记已服用。
class HomePage extends StatefulWidget {
  const HomePage({
    super.key,
    required this.appState,
    required this.onNavigateTab,
  });

  final AppState appState;
  final ValueChanged<int> onNavigateTab;

  @override
  State<HomePage> createState() => _HomePageState();
}

class _HomePageState extends State<HomePage> {
  // 播放器懒创建：不点“模拟提醒”就不触碰原生音频插件。
  AudioPlayer? _player;
  StreamSubscription<void>? _completeSub;

  DashboardData? _data;
  bool _loading = true;
  String? _error;

  // 设备刷新/开盖
  bool _opening = false;
  bool _deviceBusy = false;
  String? _deviceError;
  String? _openStatus;
  Timer? _pollTimer;
  bool _pollBusy = false;
  bool _sawOpen = false;
  int _pollCount = 0;
  static const int _maxPollTicks = 15;

  // 模拟提醒
  bool _reminding = false;
  String? _reminderText;
  String? _reminderAudioUrl;
  String? _reminderMedicineName;
  bool _playing = false;
  String? _audioError;

  // 标记已服用
  bool _markingTaken = false;

  // 三仓舵机（POST /api/device/servo，只入队）
  int? _servoBusySlot;
  String? _servoBusyAction;
  String? _servoStatus;

  static const ButtonStyle _servoButtonStyle = ButtonStyle(
    minimumSize: WidgetStatePropertyAll<Size>(Size(0, 40)),
    padding: WidgetStatePropertyAll<EdgeInsetsGeometry>(
      EdgeInsets.symmetric(horizontal: 8),
    ),
    visualDensity: VisualDensity.compact,
  );

  @override
  void initState() {
    super.initState();
    _load();
  }

  AudioPlayer _ensurePlayer() {
    var player = _player;
    if (player == null) {
      player = AudioPlayer();
      _player = player;
      _completeSub = player.onPlayerComplete.listen((_) {
        if (mounted) {
          setState(() => _playing = false);
        }
      });
    }
    return player;
  }

  @override
  void dispose() {
    _pollTimer?.cancel();
    _completeSub?.cancel();
    _player?.dispose();
    super.dispose();
  }

  void _showSnack(String message) {
    if (!mounted) return;
    final messenger = ScaffoldMessenger.of(context);
    messenger.hideCurrentSnackBar();
    messenger.showSnackBar(SnackBar(content: Text(message)));
  }

  // ---------------------------------------------------------------------------
  // 数据加载
  // ---------------------------------------------------------------------------

  Future<void> _load({bool showSpinner = true}) async {
    if (showSpinner && mounted) {
      setState(() {
        _loading = true;
        _error = null;
      });
    }
    try {
      final data = await widget.appState.api.fetchDashboard();
      if (!mounted) return;
      setState(() {
        _data = data;
        _loading = false;
        _error = null;
      });
    } on ApiException catch (e) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = e.message;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = '加载首页失败：$e';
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
      final device = await widget.appState.api.fetchDeviceState();
      if (!mounted) return;
      setState(() {
        _deviceBusy = false;
        final data = _data;
        if (data != null) _data = data.copyWith(device: device);
      });
    } on ApiException catch (e) {
      if (!mounted) return;
      setState(() {
        _deviceBusy = false;
        _deviceError = e.message;
      });
    }
  }

  // ---------------------------------------------------------------------------
  // 开盖：POST /api/device/open → 轮询 GET /api/device/state
  // ---------------------------------------------------------------------------

  Future<void> _openLid() async {
    if (_opening) return;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (BuildContext ctx) => AlertDialog(
        title: const Text('确认打开药盒？'),
        content: const Text(
          '将调用 POST /api/device/open，把“开盖”命令加入网关队列，由设备轮询执行。\n\n'
          'mock 模式会自动模拟开盖并在几秒后回关；真机模式需要 S3 在线拉取命令并上报状态。\n\n'
          '开盖只用于取药，不会自动标记为已服用。',
        ),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text('确认开盖'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;

    setState(() {
      _opening = true;
      _deviceError = null;
      _openStatus = '正在发送开盖指令…';
      _sawOpen = false;
      _pollCount = 0;
    });

    try {
      final commandId = await widget.appState.api.openDevice(reason: 'manual');
      if (!mounted) return;
      setState(() {
        _openStatus =
            '开盖指令已发送${commandId != null ? '（命令 #$commandId）' : ''}，正在等待药盒状态更新…';
      });
      _startPolling();
    } on ApiException catch (e) {
      if (!mounted) return;
      setState(() {
        _opening = false;
        _openStatus = null;
        _deviceError = e.message;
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
      final device = await widget.appState.api.fetchDeviceState();
      if (!mounted) return;
      final opened = device.isOpen;
      if (opened) _sawOpen = true;
      setState(() {
        final data = _data;
        if (data != null) _data = data.copyWith(device: device);
        _deviceError = null;
        if (opened) {
          _openStatus = '药盒已打开（${device.modeLabel}），几秒后会自动关闭，正在等待合盖…';
        } else if (_sawOpen) {
          _openStatus = '药盒已关闭，开盖流程完成。';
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
            '已发送开盖指令，但 $_maxPollTicks 秒内没有看到“已打开”：mock 模式请稍后重试；'
            '真机模式需 S3 轮询 /api/device/command 并上报 /api/device/state。';
      }
    });
    // 开盖会产生 opened 事件，顺带刷新今日记录。
    unawaited(_load(showSpinner: false));
  }

  // ---------------------------------------------------------------------------
  // 三仓舵机：POST /api/device/servo（只入队，等 dashboard 的 servo_states 更新）
  // ---------------------------------------------------------------------------

  bool get _servoBusy => _servoBusySlot != null;

  Future<void> _commandServo(int slot, String action) async {
    if (_servoBusy) return;
    setState(() {
      _servoBusySlot = slot;
      _servoBusyAction = action;
      _servoStatus = null;
    });
    try {
      final commandId = await widget.appState.api.commandServo(
        slot: slot,
        action: action,
      );
      if (!mounted) return;
      setState(() {
        _servoBusySlot = null;
        _servoBusyAction = null;
        // 只提示“已发送”，不把本地状态改成已打开；真实状态等药盒回报。
        _servoStatus =
            '命令已发送，等待药盒执行（${servoSlotLabel(slot)} · '
            '${action == 'open' ? '打开' : '关闭'}，命令 #$commandId）。'
            '下拉刷新可查看最新仓位状态。';
      });
    } on ApiException catch (e) {
      if (!mounted) return;
      setState(() {
        _servoBusySlot = null;
        _servoBusyAction = null;
        _servoStatus = null;
      });
      _showSnack(e.message);
    }
  }

  // ---------------------------------------------------------------------------
  // 模拟提醒：POST /api/reminders/trigger → 播放 TTS
  // ---------------------------------------------------------------------------

  Future<void> _triggerReminder() async {
    if (_reminding) return;
    setState(() {
      _reminding = true;
      _audioError = null;
    });
    try {
      final result = await widget.appState.api.triggerReminder();
      if (!mounted) return;
      setState(() {
        _reminderText = result.text.trim().isEmpty
            ? '该吃药了'
            : result.text.trim();
        _reminderAudioUrl = result.audioUrl;
        _reminderMedicineName = result.medicineName;
        _reminding = false;
      });
      unawaited(_load(showSpinner: false));
      await _playReminder();
    } on ApiException catch (e) {
      if (!mounted) return;
      setState(() => _reminding = false);
      _showSnack(e.message);
    }
  }

  Future<void> _playReminder() async {
    final path = _reminderAudioUrl ?? '';
    if (path.isEmpty) {
      if (mounted) {
        setState(() {
          _playing = false;
          _audioError = '网关未返回 audio_url，无法播放语音；可查看上方提醒文本。';
        });
      }
      return;
    }
    final url = resolveUrl(widget.appState.api.baseUrl, path);
    try {
      final player = _ensurePlayer();
      await player.stop();
      await player.play(UrlSource(url));
      if (!mounted) return;
      setState(() {
        _playing = true;
        _audioError = null;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _playing = false;
        _audioError = '语音播放失败：$e\n可点“复制音频地址”，在浏览器或播放器中打开：$url';
      });
    }
  }

  Future<void> _stopAudio() async {
    try {
      await _player?.stop();
    } catch (_) {
      // 忽略停止失败。
    }
    if (mounted) setState(() => _playing = false);
  }

  Future<void> _copyAudioUrl() async {
    final path = _reminderAudioUrl ?? '';
    if (path.isEmpty) {
      _showSnack('网关没有返回 audio_url，没有可复制的地址。');
      return;
    }
    final url = resolveUrl(widget.appState.api.baseUrl, path);
    await Clipboard.setData(ClipboardData(text: url));
    if (mounted) _showSnack('已复制音频地址：$url');
  }

  // ---------------------------------------------------------------------------
  // 拍照识药
  // ---------------------------------------------------------------------------

  Future<void> _openVision() async {
    final created = await Navigator.of(context).push<Medicine>(
      MaterialPageRoute<Medicine>(
        builder: (_) => VisionPage(appState: widget.appState),
      ),
    );
    if (!mounted) return;
    if (created != null) {
      _showSnack('已保存药品：${created.name}（id=${created.id}）');
      unawaited(_load(showSpinner: false));
    }
  }

  Future<void> _openCameraPreview() async {
    await Navigator.of(context).push<void>(
      MaterialPageRoute<void>(
        builder: (_) => CameraPreviewPage(appState: widget.appState),
      ),
    );
  }

  Future<void> _openChat() async {
    await Navigator.of(context).push<void>(
      MaterialPageRoute<void>(
        builder: (_) => ChatPage(appState: widget.appState),
      ),
    );
  }

  Future<void> _openSummary() async {
    await Navigator.of(context).push<void>(
      MaterialPageRoute<void>(
        builder: (_) => SummaryPage(appState: widget.appState),
      ),
    );
  }

  // ---------------------------------------------------------------------------
  // 标记已服用：选择药品 → POST /api/events type=taken
  // ---------------------------------------------------------------------------

  Future<void> _markTaken() async {
    if (_markingTaken) return;
    setState(() => _markingTaken = true);
    List<Medicine> meds;
    try {
      meds = await widget.appState.api.fetchMedicines();
    } on ApiException catch (e) {
      if (!mounted) return;
      setState(() => _markingTaken = false);
      _showSnack('无法加载药品列表：${e.message}');
      return;
    }
    if (!mounted) return;
    setState(() => _markingTaken = false);
    if (meds.isEmpty) {
      _showSnack('还没有药品：请先到“药品”页添加，或用“拍照识药”确认保存。');
      return;
    }

    var selectedId = _data?.next?.medicineId ?? meds.first.id;
    if (!meds.any((Medicine m) => m.id == selectedId)) {
      selectedId = meds.first.id;
    }

    final ok = await showModalBottomSheet<bool>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (BuildContext sheetCtx) {
        return StatefulBuilder(
          builder: (BuildContext context, StateSetter setSheetState) {
            final theme = Theme.of(context);
            return SafeArea(
              child: Padding(
                padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: <Widget>[
                    Text('标记为已服用', style: theme.textTheme.titleLarge),
                    const SizedBox(height: 4),
                    Text(
                      '选择药品后写入一条 taken 记录（POST /api/events）。仅作人工记录，不代表设备检测结果。',
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: theme.colorScheme.onSurfaceVariant,
                        height: 1.4,
                      ),
                    ),
                    const SizedBox(height: 12),
                    ConstrainedBox(
                      constraints: const BoxConstraints(maxHeight: 300),
                      child: ListView.builder(
                        shrinkWrap: true,
                        itemCount: meds.length,
                        itemBuilder: (BuildContext context, int i) {
                          final m = meds[i];
                          final selected = m.id == selectedId;
                          final subtitle = <String>[
                            if (m.spec.trim().isNotEmpty) m.spec.trim(),
                            if (m.times.isNotEmpty) m.times.join(' / '),
                          ].join(' · ');
                          return ListTile(
                            contentPadding: EdgeInsets.zero,
                            selected: selected,
                            leading: Icon(
                              selected
                                  ? Icons.radio_button_checked
                                  : Icons.radio_button_unchecked,
                              color: selected
                                  ? theme.colorScheme.primary
                                  : null,
                            ),
                            title: Text(m.name),
                            subtitle: subtitle.isEmpty ? null : Text(subtitle),
                            onTap: () => setSheetState(() => selectedId = m.id),
                          );
                        },
                      ),
                    ),
                    const SizedBox(height: 12),
                    FilledButton.icon(
                      onPressed: () => Navigator.of(sheetCtx).pop(true),
                      icon: const Icon(Icons.check_circle),
                      label: const Text('确认已服用'),
                    ),
                  ],
                ),
              ),
            );
          },
        );
      },
    );
    if (ok != true || !mounted) return;

    setState(() => _markingTaken = true);
    try {
      final record = await widget.appState.api.createEvent(
        medicineId: selectedId,
        type: 'taken',
      );
      if (!mounted) return;
      final name = meds
          .firstWhere(
            (Medicine m) => m.id == selectedId,
            orElse: () => meds.first,
          )
          .name;
      setState(() => _markingTaken = false);
      _showSnack('已记录：已服用 · $name（事件 #${record.id}）');
      unawaited(_load(showSpinner: false));
    } on ApiException catch (e) {
      if (!mounted) return;
      setState(() => _markingTaken = false);
      _showSnack('记录失败：${e.message}');
    }
  }

  // ---------------------------------------------------------------------------
  // UI
  // ---------------------------------------------------------------------------

  @override
  Widget build(BuildContext context) {
    if (_loading && _data == null) {
      return const LoadingView(message: '正在加载首页数据…');
    }
    if (_error != null && _data == null) {
      return ListView(
        padding: const EdgeInsets.all(16),
        children: <Widget>[
          ErrorView(
            title: '无法加载首页',
            message: _error!,
            onRetry: _load,
            extraAction: OutlinedButton.icon(
              onPressed: () => widget.onNavigateTab(3),
              icon: const Icon(Icons.settings),
              label: const Text('去设置网关'),
            ),
          ),
          const SizedBox(height: 12),
          Text(
            '当前网关：${widget.appState.baseUrl}',
            style: Theme.of(context).textTheme.bodySmall,
            textAlign: TextAlign.center,
          ),
        ],
      );
    }

    final data = _data;
    if (data == null) {
      return const SizedBox.shrink();
    }
    final theme = Theme.of(context);

    return RefreshIndicator(
      onRefresh: () => _load(showSpinner: false),
      child: ListView(
        physics: const AlwaysScrollableScrollPhysics(),
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 24),
        children: <Widget>[
          Text(
            '网关：${widget.appState.baseUrl}',
            style: theme.textTheme.bodySmall?.copyWith(
              color: theme.colorScheme.onSurfaceVariant,
            ),
          ),
          const SizedBox(height: 8),
          if (_error != null) ...<Widget>[
            ErrorView(
              title: '刷新失败（显示的是上次数据）',
              message: _error!,
              onRetry: () => _load(showSpinner: false),
            ),
            const SizedBox(height: 12),
          ],
          _buildDeviceCard(theme, data),
          const SizedBox(height: 12),
          _buildNextDoseCard(theme, data),
          const SizedBox(height: 12),
          _buildAssistantCard(theme),
          const SizedBox(height: 12),
          _buildActions(theme),
          if (_reminderText != null) ...<Widget>[
            const SizedBox(height: 12),
            _buildReminderCard(theme),
          ],
          const SizedBox(height: 12),
          _buildServoCard(theme, data),
          const SizedBox(height: 12),
          _buildEnvironmentCard(theme, data),
          const SizedBox(height: 12),
          _buildTodayEvents(theme, data),
        ],
      ),
    );
  }

  Widget _buildDeviceCard(ThemeData theme, DashboardData data) {
    final DeviceInfo device = data.device;
    final FaceCheckin? face = data.lastFaceCheckin;
    final cs = theme.colorScheme;
    return InfoCard(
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
                'mock 模拟设备：开盖后 lid 变 open，几秒后自动回 closed。',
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
                  onPressed: _opening ? null : _openLid,
                  icon: _opening
                      ? const SizedBox(
                          width: 18,
                          height: 18,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : const Icon(Icons.lock_open),
                  label: Text(_opening ? '开盖中…' : '开盖'),
                ),
              ),
              const SizedBox(width: 8),
              OutlinedButton.icon(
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
            BannerMessage(icon: Icons.info_outline, text: _openStatus!),
          ],
          if (_deviceError != null) ...<Widget>[
            const SizedBox(height: 10),
            BannerMessage(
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

  /// “药盒三仓”：左/中/右各一行，显示 state/角度，按钮只发命令不本地改状态。
  Widget _buildServoCard(ThemeData theme, DashboardData data) {
    final cs = theme.colorScheme;
    final states = data.servoStates;
    final bySlot = <int, ServoState>{
      for (final ServoState s in states) s.slot: s,
    };
    final slots = <int>{
      1,
      2,
      3,
      ...bySlot.keys,
    }.where((int s) => s > 0).toList(growable: false)..sort();
    final hasData = states.isNotEmpty;
    return InfoCard(
      key: const Key('home_servo_card'),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Row(
            children: <Widget>[
              Icon(Icons.view_in_ar_outlined, color: cs.primary),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  '药盒三仓',
                  style: theme.textTheme.titleMedium?.copyWith(
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              if (_servoBusy)
                const StatusBadge(label: '提交中', icon: Icons.upload_outlined),
            ],
          ),
          const SizedBox(height: 4),
          Text(
            '左/中/右三个药仓由舵机控制。命令只加入网关队列，真实开合以药盒回报为准'
            '（不会在 App 里假装已打开）。',
            style: theme.textTheme.bodySmall?.copyWith(
              color: cs.onSurfaceVariant,
              height: 1.45,
            ),
          ),
          if (!hasData)
            Padding(
              padding: const EdgeInsets.only(top: 8),
              child: Text(
                '网关未上报仓位状态（servo_states 为空）：旧版网关不支持三仓舵机，'
                '这里暂不能发送开合命令。',
                style: theme.textTheme.bodySmall?.copyWith(
                  color: cs.onSurfaceVariant,
                  height: 1.45,
                ),
              ),
            )
          else
            for (final int slot in slots)
              _buildServoRow(theme, slot, bySlot[slot], canSend: !_servoBusy),
          if (_servoStatus != null) ...<Widget>[
            const SizedBox(height: 10),
            BannerMessage(
              key: const Key('servo_status_banner'),
              icon: Icons.schedule_send_outlined,
              text: _servoStatus!,
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildServoRow(
    ThemeData theme,
    int slot,
    ServoState? state, {
    required bool canSend,
  }) {
    final cs = theme.colorScheme;
    final isOpen = state?.isOpen ?? false;
    final busyOpen = _servoBusySlot == slot && _servoBusyAction == 'open';
    final busyClose = _servoBusySlot == slot && _servoBusyAction == 'close';
    final angleText = state?.angle == null ? '角度未知' : '角度 ${state!.angle}°';
    return Padding(
      padding: const EdgeInsets.only(top: 10),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Row(
            children: <Widget>[
              Icon(
                isOpen ? Icons.lock_open : Icons.lock_outline,
                size: 16,
                color: isOpen ? cs.tertiary : cs.onSurfaceVariant,
              ),
              const SizedBox(width: 6),
              Text(
                state?.slotLabel ?? servoSlotLabel(slot),
                style: theme.textTheme.bodyMedium?.copyWith(
                  fontWeight: FontWeight.w600,
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  state?.stateLabel ?? '未上报',
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.bodyMedium?.copyWith(
                    color: isOpen ? cs.tertiary : cs.onSurfaceVariant,
                  ),
                ),
              ),
              const SizedBox(width: 8),
              Text(
                angleText,
                style: theme.textTheme.bodySmall?.copyWith(
                  color: cs.onSurfaceVariant,
                ),
              ),
            ],
          ),
          const SizedBox(height: 6),
          Row(
            children: <Widget>[
              Expanded(
                child: FilledButton.tonalIcon(
                  key: Key('servo_open_$slot'),
                  onPressed: canSend ? () => _commandServo(slot, 'open') : null,
                  style: _servoButtonStyle,
                  icon: busyOpen
                      ? _tinySpinner()
                      : const Icon(Icons.lock_open, size: 18),
                  label: Text(busyOpen ? '发送中…' : '打开'),
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: OutlinedButton.icon(
                  key: Key('servo_close_$slot'),
                  onPressed: canSend
                      ? () => _commandServo(slot, 'close')
                      : null,
                  style: _servoButtonStyle,
                  icon: busyClose
                      ? _tinySpinner()
                      : const Icon(Icons.lock_outline, size: 18),
                  label: Text(busyClose ? '发送中…' : '关闭'),
                ),
              ),
            ],
          ),
          if (state?.updatedAt != null)
            Padding(
              padding: const EdgeInsets.only(top: 2),
              child: Text(
                '更新：${formatDateTime(state!.updatedAt)}',
                style: theme.textTheme.bodySmall?.copyWith(
                  color: cs.onSurfaceVariant,
                ),
              ),
            ),
        ],
      ),
    );
  }

  /// “温湿度”：读数/阈值/更新时间 + 越界告警 + 最近 3 条环境告警。
  Widget _buildEnvironmentCard(ThemeData theme, DashboardData data) {
    final cs = theme.colorScheme;
    final env = data.environment;
    final allAlerts = data.environmentAlerts;
    final alerts = _latestAlerts(allAlerts, 3);
    final isAlert = env?.alert ?? false;
    final tempText = env?.tempC == null
        ? '尚未上报'
        : '${_formatDecimal(env?.tempC)} ℃';
    final humidityText = env?.humidityPct == null
        ? '尚未上报'
        : '${_formatDecimal(env?.humidityPct)} %';
    return InfoCard(
      key: const Key('home_environment_card'),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Row(
            children: <Widget>[
              Icon(Icons.thermostat_outlined, color: cs.primary),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  '温湿度',
                  style: theme.textTheme.titleMedium?.copyWith(
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              if (env == null || !env.hasReading)
                StatusBadge(
                  label: '尚未上报',
                  icon: Icons.cloud_off_outlined,
                  background: cs.surfaceContainerHighest,
                  foreground: cs.onSurfaceVariant,
                )
              else
                StatusBadge(
                  label: isAlert ? '超出范围' : '正常',
                  icon: isAlert
                      ? Icons.warning_amber_rounded
                      : Icons.check_circle_outline,
                  background: isAlert ? cs.errorContainer : cs.primaryContainer,
                  foreground: isAlert
                      ? cs.onErrorContainer
                      : cs.onPrimaryContainer,
                ),
            ],
          ),
          const SizedBox(height: 8),
          InfoRow(label: '温度', value: tempText),
          InfoRow(label: '湿度', value: humidityText),
          InfoRow(label: '设定范围', value: _thresholdLabel(env?.thresholds)),
          InfoRow(
            label: '更新时间',
            value: env?.updatedAt == null
                ? '尚未上报'
                : formatDateTime(env!.updatedAt),
          ),
          if (env == null) ...<Widget>[
            Padding(
              padding: const EdgeInsets.only(top: 4),
              child: Text(
                '网关还没有温湿度数据（environment 为 null）：旧版网关或传感器未上报。',
                style: theme.textTheme.bodySmall?.copyWith(
                  color: cs.onSurfaceVariant,
                  height: 1.45,
                ),
              ),
            ),
          ] else ...<Widget>[
            if (!env.hasReading)
              Padding(
                padding: const EdgeInsets.only(top: 4),
                child: Text(
                  '网关只返回了环境配置，还没有温度/湿度读数。',
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: cs.onSurfaceVariant,
                    height: 1.45,
                  ),
                ),
              ),
            if (isAlert) ...<Widget>[
              const SizedBox(height: 8),
              BannerMessage(
                key: const Key('environment_alert_banner'),
                icon: Icons.warning_amber_rounded,
                text: _environmentAlertText(env),
                background: cs.errorContainer,
                foreground: cs.onErrorContainer,
              ),
            ],
          ],
          const SizedBox(height: 12),
          Text(
            '最近告警',
            style: theme.textTheme.titleSmall?.copyWith(
              fontWeight: FontWeight.w600,
            ),
          ),
          const SizedBox(height: 2),
          if (alerts.isEmpty)
            Text(
              '暂无告警',
              style: theme.textTheme.bodyMedium?.copyWith(
                color: cs.onSurfaceVariant,
              ),
            )
          else ...<Widget>[
            for (final EnvironmentAlert alert in alerts)
              _buildEnvironmentAlertRow(theme, alert),
            if (allAlerts.length > alerts.length)
              Padding(
                padding: const EdgeInsets.only(top: 4),
                child: Text(
                  '共 ${allAlerts.length} 条告警，仅显示最近 ${alerts.length} 条。',
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: cs.onSurfaceVariant,
                  ),
                ),
              ),
          ],
        ],
      ),
    );
  }

  Widget _buildEnvironmentAlertRow(ThemeData theme, EnvironmentAlert alert) {
    final cs = theme.colorScheme;
    return Padding(
      padding: const EdgeInsets.only(top: 6),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Icon(
            alert.isRecovered
                ? Icons.check_circle_outline
                : Icons.report_problem_outlined,
            size: 16,
            color: alert.isRecovered ? cs.primary : cs.error,
          ),
          const SizedBox(width: 6),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Text(
                  '${alert.kindLabel} · ${formatDateTime(alert.createdAt)}',
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: cs.onSurfaceVariant,
                  ),
                ),
                Text(
                  alert.message.trim().isEmpty ? '（网关未提供告警说明）' : alert.message,
                  style: theme.textTheme.bodyMedium?.copyWith(height: 1.35),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  /// 告警固定文案：只提示存放环境，不做诊断。
  String _environmentAlertText(EnvironmentStatus env) {
    const String base = '环境超出设定范围，请检查药盒存放环境（非诊断）';
    if (env.reasons.isEmpty) return base;
    return '$base\n原因：${env.reasons.join('；')}';
  }

  /// 阈值文案：只展示网关给出的一半区间也照常显示，未提供时说明不判断越界。
  String _thresholdLabel(EnvironmentThresholds? t) {
    if (t == null || t.isEmpty) {
      return '网关未提供（不判断是否越界）';
    }
    final List<String> parts = <String>[];
    if (t.hasTemp) {
      final String min = t.tempMinC == null ? '—' : _formatDecimal(t.tempMinC);
      final String max = t.tempMaxC == null ? '—' : _formatDecimal(t.tempMaxC);
      parts.add('温度 $min ~ $max ℃');
    }
    if (t.hasHumidity) {
      final String min = t.humidityMinPct == null
          ? '—'
          : _formatDecimal(t.humidityMinPct);
      final String max = t.humidityMaxPct == null
          ? '—'
          : _formatDecimal(t.humidityMaxPct);
      parts.add('湿度 $min ~ $max %');
    }
    return parts.join('；');
  }

  /// 取最近 N 条告警：按 created_at 倒序（无法解析时间的保持原顺序）。
  List<EnvironmentAlert> _latestAlerts(
    List<EnvironmentAlert> alerts,
    int limit,
  ) {
    if (alerts.length <= limit) return alerts;
    final List<EnvironmentAlert> sorted = List<EnvironmentAlert>.of(alerts);
    sorted.sort((EnvironmentAlert a, EnvironmentAlert b) {
      final DateTime? ta = DateTime.tryParse(a.createdAt ?? '');
      final DateTime? tb = DateTime.tryParse(b.createdAt ?? '');
      if (ta == null && tb == null) return 0;
      if (ta == null) return 1;
      if (tb == null) return -1;
      return tb.compareTo(ta);
    });
    return sorted.take(limit).toList(growable: false);
  }

  Widget _tinySpinner() => const SizedBox(
    width: 16,
    height: 16,
    child: CircularProgressIndicator(strokeWidth: 2),
  );

  /// 读数保留 1 位小数（整数则不显示 .0）。
  String _formatDecimal(double? value) {
    if (value == null || value.isNaN || value.isInfinite) return '—';
    final double rounded = value.roundToDouble();
    return value == rounded
        ? value.toStringAsFixed(0)
        : value.toStringAsFixed(1);
  }

  Widget _buildNextDoseCard(ThemeData theme, DashboardData data) {
    final cs = theme.colorScheme;
    final next = data.next;
    return InfoCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Row(
            children: <Widget>[
              Icon(Icons.alarm, color: cs.primary),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  '下次服药',
                  style: theme.textTheme.titleMedium?.copyWith(
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              if (next != null)
                StatusBadge(
                  label: describeInMinutes(next.inMinutes),
                  icon: Icons.hourglass_bottom,
                  background: cs.secondaryContainer,
                  foreground: cs.onSecondaryContainer,
                ),
            ],
          ),
          const SizedBox(height: 12),
          if (next == null) ...<Widget>[
            Text(
              data.medicinesCount == 0
                  ? '还没有药品。可以先“拍照识药”，或到“药品”页手动添加并设置服药时间（HH:MM）。'
                  : '暂无待服用的服药计划。请确认药品已启用，并且至少设置了一个服药时间（HH:MM）。',
              style: theme.textTheme.bodyMedium?.copyWith(height: 1.5),
            ),
            const SizedBox(height: 12),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: <Widget>[
                FilledButton.tonalIcon(
                  onPressed: _openVision,
                  icon: const Icon(Icons.camera_alt_outlined),
                  label: const Text('拍照识药'),
                ),
                OutlinedButton.icon(
                  onPressed: () => widget.onNavigateTab(1),
                  icon: const Icon(Icons.add),
                  label: const Text('去添加药品'),
                ),
              ],
            ),
          ] else ...<Widget>[
            Row(
              crossAxisAlignment: CrossAxisAlignment.end,
              children: <Widget>[
                Text(
                  next.time.isEmpty ? '--:--' : next.time,
                  style: theme.textTheme.displaySmall?.copyWith(
                    color: cs.primary,
                    fontWeight: FontWeight.w700,
                    height: 1.0,
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: <Widget>[
                      Text(
                        next.name.isEmpty ? '（未命名药品）' : next.name,
                        style: theme.textTheme.titleLarge?.copyWith(
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        '规格：${next.spec.trim().isEmpty ? '未填写' : next.spec.trim()}',
                        style: theme.textTheme.bodyMedium?.copyWith(
                          color: cs.onSurfaceVariant,
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
            const SizedBox(height: 10),
            Text(
              '用法：${next.usage.trim().isEmpty ? '未填写（请按医嘱）' : next.usage.trim()}',
              style: theme.textTheme.bodyMedium?.copyWith(height: 1.45),
            ),
            const SizedBox(height: 4),
            Text(
              '共 ${data.medicinesCount} 种药品在库；下次服药时间按网关本地时间计算（跨天顺延到次日）。',
              style: theme.textTheme.bodySmall?.copyWith(
                color: cs.onSurfaceVariant,
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildActions(ThemeData theme) {
    final cs = theme.colorScheme;
    return InfoCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Text(
            '快捷操作',
            style: theme.textTheme.titleMedium?.copyWith(
              fontWeight: FontWeight.w600,
            ),
          ),
          const SizedBox(height: 12),
          Row(
            children: <Widget>[
              Expanded(
                child: FilledButton.tonalIcon(
                  key: const Key('home_reminder_button'),
                  onPressed: _reminding ? null : _triggerReminder,
                  icon: _reminding
                      ? const SizedBox(
                          width: 18,
                          height: 18,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : const Icon(Icons.notifications_active_outlined),
                  label: Text(_reminding ? '生成提醒中…' : '模拟提醒'),
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: FilledButton.tonalIcon(
                  key: const Key('home_vision_button'),
                  onPressed: _openVision,
                  icon: const Icon(Icons.camera_alt_outlined),
                  label: const Text('拍照识药'),
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),
          FilledButton.icon(
            key: const Key('home_taken_button'),
            onPressed: _markingTaken ? null : _markTaken,
            icon: _markingTaken
                ? const SizedBox(
                    width: 18,
                    height: 18,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                : const Icon(Icons.check_circle_outline),
            label: Text(_markingTaken ? '处理中…' : '标记已服用'),
          ),
          const SizedBox(height: 8),
          OutlinedButton.icon(
            key: const Key('home_camera_preview_button'),
            onPressed: _openCameraPreview,
            icon: const Icon(Icons.videocam_outlined),
            label: const Text('查看摄像头（按需打开）'),
          ),
          const SizedBox(height: 8),
          Text(
            '“模拟提醒”会生成 TTS 语音并播放，同时写入一条 reminder 记录，但不会自动把药标记为已服用。',
            style: theme.textTheme.bodySmall?.copyWith(
              color: cs.onSurfaceVariant,
              height: 1.4,
            ),
          ),
        ],
      ),
    );
  }

  /// AI 对话 / 用药小结入口：v0.2 新增，放在首页显著位置，不改变底部 4 个页签。
  Widget _buildAssistantCard(ThemeData theme) {
    final cs = theme.colorScheme;
    final user = widget.appState.currentUser;
    return InfoCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Row(
            children: <Widget>[
              Icon(Icons.auto_awesome, color: cs.primary),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  'AI 用药助手',
                  style: theme.textTheme.titleMedium?.copyWith(
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),
          Text(
            '当前用药人：${user.displayName}。可以用文字回顾记录，或查看 7 / 30 天用药小结；'
            'AI 只做用药提醒与记录，不是医生，不做诊断/剂量建议。',
            style: theme.textTheme.bodySmall?.copyWith(
              color: cs.onSurfaceVariant,
              height: 1.45,
            ),
          ),
          const SizedBox(height: 10),
          Row(
            children: <Widget>[
              Expanded(
                child: FilledButton.tonalIcon(
                  key: const Key('home_chat_button'),
                  onPressed: _openChat,
                  icon: const Icon(Icons.chat_bubble_outline),
                  label: const Text('AI 对话'),
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: FilledButton.tonalIcon(
                  key: const Key('home_summary_button'),
                  onPressed: _openSummary,
                  icon: const Icon(Icons.insights_outlined),
                  label: const Text('用药小结'),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildReminderCard(ThemeData theme) {
    final cs = theme.colorScheme;
    final hasAudio = (_reminderAudioUrl ?? '').trim().isNotEmpty;
    final audioUrl = hasAudio
        ? resolveUrl(widget.appState.api.baseUrl, _reminderAudioUrl!)
        : '';
    return InfoCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Row(
            children: <Widget>[
              Icon(Icons.campaign_outlined, color: cs.primary),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  '模拟提醒已生成',
                  style: theme.textTheme.titleMedium?.copyWith(
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              if (_playing)
                const StatusBadge(label: '播放中', icon: Icons.volume_up),
            ],
          ),
          const SizedBox(height: 10),
          SelectableText(
            _reminderText ?? '',
            style: theme.textTheme.titleMedium?.copyWith(height: 1.5),
          ),
          if ((_reminderMedicineName ?? '').isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(top: 4),
              child: Text(
                '药品：$_reminderMedicineName',
                style: theme.textTheme.bodySmall?.copyWith(
                  color: cs.onSurfaceVariant,
                ),
              ),
            ),
          const SizedBox(height: 8),
          Text(
            hasAudio ? '语音地址：$audioUrl' : '网关未返回 audio_url（只显示文本）。',
            style: theme.textTheme.bodySmall?.copyWith(
              color: cs.onSurfaceVariant,
              height: 1.4,
            ),
          ),
          if (_audioError != null) ...<Widget>[
            const SizedBox(height: 8),
            BannerMessage(
              icon: Icons.volume_off_outlined,
              text: _audioError!,
              background: cs.errorContainer,
              foreground: cs.onErrorContainer,
            ),
          ],
          const SizedBox(height: 10),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: <Widget>[
              if (_playing)
                OutlinedButton.icon(
                  onPressed: _stopAudio,
                  icon: const Icon(Icons.stop),
                  label: const Text('停止播放'),
                ),
              FilledButton.tonalIcon(
                onPressed: _playReminder,
                icon: const Icon(Icons.play_arrow),
                label: Text(_playing ? '重新播放' : '播放语音'),
              ),
              OutlinedButton.icon(
                onPressed: hasAudio ? _copyAudioUrl : null,
                icon: const Icon(Icons.copy),
                label: const Text('复制音频地址'),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildTodayEvents(ThemeData theme, DashboardData data) {
    final cs = theme.colorScheme;
    final events = data.todayEvents;
    return InfoCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Row(
            children: <Widget>[
              Icon(Icons.today_outlined, color: cs.primary),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  '今日记录（${events.length}）',
                  style: theme.textTheme.titleMedium?.copyWith(
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              TextButton(
                onPressed: () => widget.onNavigateTab(2),
                child: const Text('全部记录'),
              ),
            ],
          ),
          if (events.isEmpty)
            Padding(
              padding: const EdgeInsets.only(top: 4),
              child: Text(
                '今天还没有记录。服药、提醒、开盖后这里会显示。',
                style: theme.textTheme.bodyMedium?.copyWith(
                  color: cs.onSurfaceVariant,
                ),
              ),
            )
          else
            for (final e in events.take(5))
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 4),
                child: Row(
                  children: <Widget>[
                    EventTypeBadge(type: e.type),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        _eventLabel(e),
                        style: theme.textTheme.bodyMedium,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                    Text(
                      formatDateTime(e.createdAt ?? e.scheduledAt),
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: cs.onSurfaceVariant,
                      ),
                    ),
                  ],
                ),
              ),
          if (events.length > 5)
            Padding(
              padding: const EdgeInsets.only(top: 4),
              child: Text(
                '仅显示最近 5 条，共 ${events.length} 条今日记录。',
                style: theme.textTheme.bodySmall?.copyWith(
                  color: cs.onSurfaceVariant,
                ),
              ),
            ),
        ],
      ),
    );
  }

  /// 优先用药名快照（删药后仍显示原名）；旧版网关没有 medicine_name 时退回药品 #id。
  String _eventLabel(EventRecord e) {
    final snapshot = (e.medicineName ?? '').trim();
    final String? name = snapshot.isNotEmpty
        ? snapshot
        : (e.medicineId != null ? '药品 #${e.medicineId}' : null);
    return '事件 #${e.id}${name != null ? ' · $name' : ''}';
  }
}
