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

/// 首页：下次服药 → AI 用药助手 → 药仓打开 → 快捷操作 → 其余卡片。
/// 药盒设备信息/打开药盒盖已移至设置页（`DeviceInfoCard`）。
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

class _HomePageState extends State<HomePage> with WidgetsBindingObserver {
  // 播放器懒创建：不点“模拟提醒”就不触碰原生音频插件。
  AudioPlayer? _player;
  StreamSubscription<void>? _completeSub;

  DashboardData? _data;
  List<Medicine> _medicines = const <Medicine>[];
  Map<int, String> _slotNames = Map<int, String>.of(kDefaultSlotNames);
  final Map<int, TextEditingController> _slotNameCtrls =
      <int, TextEditingController>{};
  bool _slotNamesDirty = false;
  bool _savingSlotNames = false;
  bool _envExpanded = false;
  DateTime? _lastLoadedAt;
  bool _loading = true;
  String? _error;

  // 首页静默刷新（每 3 秒，仅正式启动开启）：到点提醒/已服用/漏服通知靠它出现。
  Timer? _dashboardTimer;
  bool _dashboardRefreshBusy = false;

  // 模拟提醒
  bool _reminding = false;
  String? _reminderText;
  String? _reminderAudioUrl;
  String? _reminderMedicineName;
  bool _playing = false;
  String? _audioError;

  // 标记已服用
  bool _markingTaken = false;

  // 到点提醒确认（POST /api/reminders/ack，只关闭提醒，不等于已服用）
  int? _ackingReminderId;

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
    for (final int slot in <int>[1, 2, 3]) {
      _slotNameCtrls[slot] = TextEditingController(
        text: kDefaultSlotNames[slot] ?? servoSlotLabel(slot),
      );
    }
    WidgetsBinding.instance.addObserver(this);
    _load();
    if (widget.appState.autoRefreshEnabled) {
      _dashboardTimer = Timer.periodic(
        const Duration(seconds: 3),
        (_) => _pollDashboard(),
      );
    }
  }

  Future<void> _pollDashboard() async {
    if (_dashboardRefreshBusy || !mounted) return;
    _dashboardRefreshBusy = true;
    try {
      await _load(showSpinner: false);
    } finally {
      _dashboardRefreshBusy = false;
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // 回到前台时静默刷新 dashboard：顺带检查新到点的 due_reminders（本地通知）。
    if (state == AppLifecycleState.resumed && mounted) {
      unawaited(_load(showSpinner: false));
    }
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
    WidgetsBinding.instance.removeObserver(this);
    _dashboardTimer?.cancel();
    _completeSub?.cancel();
    _player?.dispose();
    for (final TextEditingController ctrl in _slotNameCtrls.values) {
      ctrl.dispose();
    }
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
      // 仓位对应关系需要药品列表；失败时保留上一次成功的数据，不影响首页其余内容。
      List<Medicine>? medicines;
      try {
        medicines = await widget.appState.api.fetchMedicines();
      } catch (_) {
        medicines = null;
      }
      if (!mounted) return;
      final Map<int, String> names = data.slotNames;
      if (!_slotNamesDirty) {
        for (final int slot in <int>[1, 2, 3]) {
          final String nextName = slotDisplayName(slot, names);
          final TextEditingController ctrl = _slotNameCtrls[slot]!;
          if (ctrl.text != nextName) ctrl.text = nextName;
        }
      }
      widget.appState.applySlotNames(names);
      setState(() {
        _data = data;
        if (medicines != null) _medicines = medicines;
        _slotNames = Map<int, String>.of(names);
        _lastLoadedAt = DateTime.now();
        _loading = false;
        _error = null;
      });
      // 先把「每日到点 + 漏服自查」交给 Android 系统闹钟（App 关闭/熄屏仍会响），
      // 再同步前台本地通知；已由系统闹钟覆盖的 reminder/missed 不会重复弹。
      widget.appState.applyMissedGraceSeconds(data.missedGraceSeconds);
      await widget.appState.syncScheduledDoseReminders(_medicines);
      // 按 reminder id 去重地发本地通知（不是远程推送；失败不影响页面）。
      unawaited(
        widget.appState.syncDueReminderNotifications(data.dueReminders),
      );
      unawaited(widget.appState.syncEventNotifications(data.todayEvents));
      unawaited(
        widget.appState.syncEnvironmentAlertNotification(
          data.environment,
          data.environmentAlerts,
        ),
      );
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

  // ---------------------------------------------------------------------------
  // 三仓舵机：POST /api/device/servo（只入队，等 dashboard 的 servo_states 更新）
  // ---------------------------------------------------------------------------

  bool get _servoBusy => _servoBusySlot != null;

  /// 仓位名用于按钮/提示文案：默认“左仓”保持原样；自定义“降压药”补成“降压药仓”，
  /// 避免出现“左仓药仓”这种叠字。
  String _slotPhrase(String name) =>
      name.contains('仓') ? name : '$name仓';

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
      final String slotName = slotDisplayName(slot, _slotNames);
      final String slotPhrase = _slotPhrase(slotName);
      setState(() {
        _servoBusySlot = null;
        _servoBusyAction = null;
        // 只提示“已发送”，不把本地状态改成已打开；真实状态等药盒回报。
        _servoStatus = action == 'open'
            ? '已发送“打开$slotPhrase”命令（命令 #$commandId）；'
                  '功放会播报“$slotName已打开”，真实状态等药盒回报。'
            : '已发送“关闭$slotPhrase”命令（命令 #$commandId）；'
                  '功放会播报“$slotName已关闭”，真实状态等药盒回报。';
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
  // 到点自动提醒：POST /api/reminders/ack（只关闭提醒，不写 taken 记录）
  // ---------------------------------------------------------------------------

  Future<void> _ackDueReminder(DueReminder reminder) async {
    if (_ackingReminderId != null) return;
    if (reminder.id <= 0) {
      _showSnack('这条提醒缺少有效 id，无法确认；请下拉刷新后重试。');
      return;
    }
    setState(() => _ackingReminderId = reminder.id);
    try {
      await widget.appState.api.ackReminder(reminder.id);
      if (!mounted) return;
      setState(() => _ackingReminderId = null);
      unawaited(widget.appState.cancelReminderNotification(reminder.id));
      _showSnack('已确认提醒：${reminder.displayName}（只关闭提醒，不算已服药）');
      unawaited(_load(showSpinner: false));
    } on ApiException catch (e) {
      if (!mounted) return;
      setState(() => _ackingReminderId = null);
      _showSnack(e.message);
    } catch (e) {
      if (!mounted) return;
      setState(() => _ackingReminderId = null);
      _showSnack('确认提醒失败：$e');
    }
  }

  // ---------------------------------------------------------------------------
  // UI
  // ---------------------------------------------------------------------------

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    if (_loading && _data == null) {
      return const LoadingView(message: '正在加载首页数据…');
    }
    if (_error != null && _data == null) {
      return ListView(
        padding: const EdgeInsets.all(16),
        children: <Widget>[
          Align(
            alignment: Alignment.centerLeft,
            child: _buildGatewayStatusPill(theme),
          ),
          const SizedBox(height: 10),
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
        ],
      );
    }

    final data = _data;
    if (data == null) {
      return const SizedBox.shrink();
    }
    return RefreshIndicator(
      onRefresh: () => _load(showSpinner: false),
      child: ListView(
        physics: const AlwaysScrollableScrollPhysics(),
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 24),
        children: <Widget>[
          Align(
            alignment: Alignment.centerLeft,
            child: _buildGatewayStatusPill(theme),
          ),
          const SizedBox(height: 10),
          if (_error != null) ...<Widget>[
            ErrorView(
              title: '刷新失败（显示的是上次数据）',
              message: _error!,
              onRetry: () => _load(showSpinner: false),
            ),
            const SizedBox(height: 12),
          ],
          if (data.dueReminders.isNotEmpty) ...<Widget>[
            _buildDueRemindersCard(theme, data),
            const SizedBox(height: 12),
          ],
          _buildNextDoseCard(theme, data),
          const SizedBox(height: 12),
          _buildAssistantCard(theme),
          const SizedBox(height: 12),
          _buildServoCard(theme, data),
          const SizedBox(height: 12),
          _buildActions(theme),
          if (_reminderText != null) ...<Widget>[
            const SizedBox(height: 12),
            _buildReminderCard(theme),
          ],
          const SizedBox(height: 12),
          _buildSlotManageCard(theme),
          const SizedBox(height: 12),
          _buildEnvironmentCard(theme, data),
          const SizedBox(height: 12),
          _buildTodayEvents(theme, data),
        ],
      ),
    );
  }

  /// 首页顶部只留一个小状态标签：● 已连接 / ● 演示模式（Mock） / ● 离线。
  /// 网关 URL、端口和 Mock 细节收进点开的详情或设置页，避免首行噪音。
  ({String label, Color background, Color foreground}) _gatewayStatus(
    ThemeData theme,
  ) {
    final ColorScheme cs = theme.colorScheme;
    if (_error != null) {
      return (
        label: '● 离线',
        background: cs.errorContainer,
        foreground: cs.onErrorContainer,
      );
    }
    if (_data?.device.mode == 'mock') {
      return (
        label: '● 演示模式（Mock）',
        background: cs.tertiaryContainer,
        foreground: cs.onTertiaryContainer,
      );
    }
    return (
      label: '● 已连接',
      background: cs.primaryContainer,
      foreground: cs.onPrimaryContainer,
    );
  }

  Widget _buildGatewayStatusPill(ThemeData theme) {
    final status = _gatewayStatus(theme);
    return Tooltip(
      message: '点开查看网关地址与连接信息',
      child: InkWell(
        key: const Key('home_gateway_status_badge'),
        borderRadius: BorderRadius.circular(999),
        onTap: _showGatewayDetails,
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 3),
          child: StatusBadge(
            label: status.label,
            background: status.background,
            foreground: status.foreground,
          ),
        ),
      ),
    );
  }

  void _showGatewayDetails() {
    final ThemeData theme = Theme.of(context);
    final status = _gatewayStatus(theme);
    showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      isScrollControlled: true,
      builder: (BuildContext ctx) {
        return SafeArea(
          child: Padding(
            padding: EdgeInsets.fromLTRB(
              20,
              4,
              20,
              20 + MediaQuery.of(ctx).viewInsets.bottom,
            ),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: <Widget>[
                Text(
                  '网关与连接',
                  style: theme.textTheme.titleLarge?.copyWith(
                    fontWeight: FontWeight.w600,
                  ),
                ),
                const SizedBox(height: 8),
                InfoRow(label: '网关地址', value: widget.appState.baseUrl),
                InfoRow(
                  label: '连接状态',
                  value: status.label.replaceFirst('● ', ''),
                ),
                InfoRow(
                  label: '药盒设备信息',
                  value: '已移至「设置」页的“药盒设备”卡片',
                ),
                InfoRow(
                  label: '最后刷新',
                  value: _lastLoadedAt == null
                      ? '尚未成功刷新'
                      : formatDateTime(_lastLoadedAt!.toIso8601String()),
                ),
                const SizedBox(height: 6),
                Text(
                  '首页只显示连接状态标签；网关地址、端口、Mock 标识和药盒设备详情都收在“设置”页。'
                  '需要改网关地址请去设置。',
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: theme.colorScheme.onSurfaceVariant,
                    height: 1.4,
                  ),
                ),
                const SizedBox(height: 12),
                Row(
                  children: <Widget>[
                    TextButton(
                      key: const Key('home_gateway_details_close'),
                      onPressed: () => Navigator.of(ctx).pop(),
                      child: const Text('关闭'),
                    ),
                    const Spacer(),
                    FilledButton.icon(
                      key: const Key('home_gateway_details_settings'),
                      onPressed: () {
                        Navigator.of(ctx).pop();
                        widget.onNavigateTab(3);
                      },
                      icon: const Icon(Icons.settings_outlined),
                      label: const Text('去设置'),
                    ),
                  ],
                ),
              ],
            ),
          ),
        );
      },
    );
  }

  Future<void> _saveSlotNames() async {
    if (_savingSlotNames) return;
    final Map<int, String> next = <int, String>{};
    for (final int slot in <int>[1, 2, 3]) {
      final String name = _slotNameCtrls[slot]!.text.trim();
      if (name.isEmpty) {
        _showSnack('仓位 $slot 的名称不能为空');
        return;
      }
      if (name.length > 20) {
        _showSnack('仓位名称最多 20 个字');
        return;
      }
      next[slot] = name;
    }
    setState(() => _savingSlotNames = true);
    try {
      final Map<int, String> saved =
          await widget.appState.api.updateSlotNames(next);
      if (!mounted) return;
      setState(() {
        _savingSlotNames = false;
        _slotNames = Map<int, String>.of(saved);
        _slotNamesDirty = false;
        for (final int slot in <int>[1, 2, 3]) {
          final String name = slotDisplayName(slot, saved);
          if (_slotNameCtrls[slot]!.text != name) {
            _slotNameCtrls[slot]!.text = name;
          }
        }
      });
      widget.appState.applySlotNames(saved);
      _showSnack('仓位名称已保存；开仓时功放会播报新名称');
      unawaited(_load(showSpinner: false));
    } on ApiException catch (e) {
      if (!mounted) return;
      setState(() => _savingSlotNames = false);
      _showSnack('保存仓位名称失败：${e.message}');
    } catch (e) {
      if (!mounted) return;
      setState(() => _savingSlotNames = false);
      _showSnack('保存仓位名称失败：$e');
    }
  }

  /// 顶部“该吃药了”提醒卡：展示 dashboard.due_reminders（今天待确认的自动提醒）。
  /// 每条“知道了”只调用 /api/reminders/ack 关闭提醒；不会写 taken，
  /// 已服药仍走下方“标记已服用”→ POST /api/events（type=taken）。
  Widget _buildDueRemindersCard(ThemeData theme, DashboardData data) {
    final cs = theme.colorScheme;
    final reminders = data.dueReminders;
    return Container(
      key: const Key('home_due_reminders_card'),
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: cs.errorContainer,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: cs.error.withValues(alpha: 0.35)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Row(
            children: <Widget>[
              Icon(Icons.notifications_active, color: cs.onErrorContainer),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  '用药提醒（${reminders.length}）',
                  style: theme.textTheme.titleMedium?.copyWith(
                    color: cs.onErrorContainer,
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                decoration: BoxDecoration(
                  color: cs.error,
                  borderRadius: BorderRadius.circular(999),
                ),
                child: Text(
                  '待确认',
                  style: theme.textTheme.labelSmall?.copyWith(
                    color: cs.onError,
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 4),
          Text(
            '来自网关的到点提醒。点“知道了”只关闭提醒，不会记为已服药；'
            '服药后请在下方用“标记已服用”单独记录。',
            style: theme.textTheme.bodySmall?.copyWith(
              color: cs.onErrorContainer,
              height: 1.4,
            ),
          ),
          for (final DueReminder reminder in reminders)
            _buildDueReminderRow(theme, reminder),
        ],
      ),
    );
  }

  Widget _buildDueReminderRow(ThemeData theme, DueReminder reminder) {
    final cs = theme.colorScheme;
    final bool busy = _ackingReminderId == reminder.id;
    final bool disabled = _ackingReminderId != null;
    final String time = reminder.timeLabel;
    final String text = reminder.text.trim();
    return Padding(
      key: Key('due_reminder_${reminder.id}'),
      padding: const EdgeInsets.only(top: 12),
      child: Container(
        padding: const EdgeInsets.all(12),
        decoration: BoxDecoration(
          color: cs.surface,
          borderRadius: BorderRadius.circular(12),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Icon(Icons.medication_outlined, size: 20, color: cs.error),
                const SizedBox(width: 6),
                Expanded(
                  child: Text(
                    '该吃药了：${reminder.displayName}',
                    style: theme.textTheme.titleMedium?.copyWith(
                      fontWeight: FontWeight.w700,
                      color: cs.onSurface,
                    ),
                  ),
                ),
              ],
            ),
            if (time.isNotEmpty) ...<Widget>[
              const SizedBox(height: 4),
              Text(
                '计划时间：$time',
                style: theme.textTheme.bodySmall?.copyWith(
                  color: cs.onSurfaceVariant,
                ),
              ),
            ],
            if (text.isNotEmpty) ...<Widget>[
              const SizedBox(height: 4),
              Text(
                text,
                style: theme.textTheme.bodyMedium?.copyWith(height: 1.4),
              ),
            ],
            const SizedBox(height: 8),
            Align(
              alignment: Alignment.centerRight,
              child: FilledButton.icon(
                key: Key('due_reminder_ack_${reminder.id}'),
                onPressed: disabled ? null : () => _ackDueReminder(reminder),
                icon: busy ? _tinySpinner() : const Icon(Icons.done, size: 18),
                label: Text(busy ? '确认中…' : '知道了'),
                style: FilledButton.styleFrom(
                  backgroundColor: cs.error,
                  foregroundColor: cs.onError,
                  minimumSize: const Size(0, 40),
                  padding: const EdgeInsets.symmetric(horizontal: 12),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// 药仓（三仓并排一行）：每个仓位一张小卡 + 一个按钮，显示对应药品；只发命令不本地改状态。
  Widget _buildServoCard(ThemeData theme, DashboardData data) {
    final ColorScheme cs = theme.colorScheme;
    final Map<int, ServoState> bySlot = <int, ServoState>{
      for (final ServoState s in data.servoStates) s.slot: s,
    };
    final bool hasData = data.servoStates.isNotEmpty;
    final Map<int, List<String>> medsBySlot = <int, List<String>>{
      1: <String>[],
      2: <String>[],
      3: <String>[],
    };
    for (final Medicine m in _medicines) {
      final int slot = m.slot;
      if (slot < 1 || slot > 3) continue;
      final String name = m.name.trim().isEmpty ? '未命名药品' : m.name.trim();
      medsBySlot[slot]!.add(m.active ? name : '$name（停用）');
    }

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
                  '药仓打开',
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
            '三个药仓并排显示，每仓一个开关按钮；卡上写明对应药品，开仓时功放会播报仓位名称。',
            style: theme.textTheme.bodySmall?.copyWith(
              color: cs.onSurfaceVariant,
              height: 1.4,
            ),
          ),
          const SizedBox(height: 10),
          if (!hasData)
            Padding(
              padding: const EdgeInsets.only(top: 4),
              child: Text(
                '网关未上报仓位状态（servo_states 为空）：旧版网关不支持三仓舵机，暂不能发送开合命令。',
                style: theme.textTheme.bodySmall?.copyWith(
                  color: cs.onSurfaceVariant,
                  height: 1.45,
                ),
              ),
            )
          else
            IntrinsicHeight(
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: <Widget>[
                  for (final int slot in <int>[1, 2, 3]) ...<Widget>[
                    if (slot > 1) const SizedBox(width: 8),
                    Expanded(
                      child: _buildServoSlotCard(
                        theme,
                        slot: slot,
                        state: bySlot[slot],
                        medicineNames: medsBySlot[slot]!,
                        canSend: !_servoBusy,
                      ),
                    ),
                  ],
                ],
              ),
            ),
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

  Widget _buildServoSlotCard(
    ThemeData theme, {
    required int slot,
    required ServoState? state,
    required List<String> medicineNames,
    required bool canSend,
  }) {
    final ColorScheme cs = theme.colorScheme;
    final bool isOpen = state?.isOpen ?? false;
    final bool busyOpen = _servoBusySlot == slot && _servoBusyAction == 'open';
    final bool busyClose = _servoBusySlot == slot && _servoBusyAction == 'close';
    final String stateText = state == null ? '未上报' : (isOpen ? '已开' : '已关');
    final String name = slotDisplayName(slot, _slotNames);
    final String medText = medicineNames.isEmpty
        ? '暂无药品'
        : medicineNames.join('、');

    return Container(
      key: Key('home_servo_slot_$slot'),
      padding: const EdgeInsets.fromLTRB(8, 10, 8, 8),
      decoration: BoxDecoration(
        color: cs.surfaceContainerHighest.withValues(alpha: 0.45),
        borderRadius: BorderRadius.circular(12),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          Text(
            name,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            textAlign: TextAlign.center,
            style: theme.textTheme.titleSmall?.copyWith(
              fontWeight: FontWeight.w700,
            ),
          ),
          const SizedBox(height: 3),
          Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: <Widget>[
              Icon(
                isOpen ? Icons.lock_open : Icons.lock_outline,
                size: 14,
                color: isOpen ? cs.tertiary : cs.onSurfaceVariant,
              ),
              const SizedBox(width: 3),
              Text(
                stateText,
                style: theme.textTheme.labelMedium?.copyWith(
                  color: isOpen ? cs.tertiary : cs.onSurfaceVariant,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),
          Tooltip(
            message: isOpen ? '关闭${_slotPhrase(name)}' : '打开${_slotPhrase(name)}',
            child: SizedBox(
              width: double.infinity,
              child: isOpen
                  ? OutlinedButton(
                      key: Key('servo_close_$slot'),
                      onPressed: canSend
                          ? () => _commandServo(slot, 'close')
                          : null,
                      style: _servoButtonStyle,
                      child: busyClose
                          ? _tinySpinner()
                          : const Text('关闭', style: TextStyle(fontSize: 12)),
                    )
                  : FilledButton.tonal(
                      key: Key('servo_open_$slot'),
                      onPressed: canSend
                          ? () => _commandServo(slot, 'open')
                          : null,
                      style: _servoButtonStyle,
                      child: busyOpen
                          ? _tinySpinner()
                          : const Text('打开', style: TextStyle(fontSize: 12)),
                    ),
            ),
          ),
          const SizedBox(height: 6),
          Text(
            medText,
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            textAlign: TextAlign.center,
            style: theme.textTheme.labelSmall?.copyWith(
              color: cs.onSurfaceVariant,
              height: 1.25,
            ),
          ),
        ],
      ),
    );
  }

  /// 仓位管理：给 1/2/3 号仓改名；开仓播报使用此名称。名称全局生效（只有一个药盒）。
  Widget _buildSlotManageCard(ThemeData theme) {
    final ColorScheme cs = theme.colorScheme;
    return InfoCard(
      key: const Key('home_slot_manage_card'),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Row(
            children: <Widget>[
              Icon(Icons.edit_note, color: cs.primary),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  '仓位管理',
                  style: theme.textTheme.titleMedium?.copyWith(
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              if (_slotNamesDirty)
                StatusBadge(
                  label: '未保存',
                  background: cs.tertiaryContainer,
                  foreground: cs.onTertiaryContainer,
                ),
            ],
          ),
          const SizedBox(height: 4),
          Text(
            '给三个仓位起名字；首页药仓卡片显示新名称，开仓时功放播报“{名称}已打开”。'
            '名称全局生效（只有一个药盒）。',
            style: theme.textTheme.bodySmall?.copyWith(
              color: cs.onSurfaceVariant,
              height: 1.4,
            ),
          ),
          const SizedBox(height: 10),
          for (final int slot in <int>[1, 2, 3]) ...<Widget>[
            Padding(
              padding: const EdgeInsets.only(bottom: 8),
              child: TextField(
                key: Key('slot_name_field_$slot'),
                controller: _slotNameCtrls[slot],
                enabled: !_savingSlotNames,
                maxLength: 20,
                textInputAction: TextInputAction.next,
                onChanged: (_) {
                  if (!_slotNamesDirty) {
                    setState(() => _slotNamesDirty = true);
                  }
                },
                decoration: InputDecoration(
                  labelText: '$slot 号仓名称',
                  counterText: '',
                  isDense: true,
                  prefixIcon: const Icon(Icons.label_outline),
                ),
              ),
            ),
          ],
          FilledButton.tonalIcon(
            key: const Key('slot_names_save_button'),
            onPressed: _savingSlotNames ? null : _saveSlotNames,
            icon: _savingSlotNames ? _tinySpinner() : const Icon(Icons.save_outlined),
            label: Text(_savingSlotNames ? '保存中…' : '保存仓位名称'),
          ),
          const SizedBox(height: 4),
          Text(
            '默认名：左仓 / 中仓 / 右仓；最多 20 个字。保存后会用于首页和功放播报。',
            style: theme.textTheme.bodySmall?.copyWith(
              color: cs.onSurfaceVariant,
              height: 1.4,
            ),
          ),
        ],
      ),
    );
  }

  /// 温湿度：默认只占一个摘要行；有读数时点开才显示阈值、更新时间和最近告警。
  /// 无读数只显示“未接传感器 · 暂无读数”，不再重复“尚未上报”，也不出现 null/开发术语。
  Widget _buildEnvironmentCard(ThemeData theme, DashboardData data) {
    final ColorScheme cs = theme.colorScheme;
    final EnvironmentStatus? env = data.environment;
    final bool hasReading = env?.hasReading ?? false;
    final bool isAlert = env?.alert ?? false;
    final List<EnvironmentAlert> alerts = _latestAlerts(data.environmentAlerts, 3);
    final String summaryText = hasReading
        ? '🌡 ${_formatDecimal(env?.tempC)}℃   💧 ${_formatDecimal(env?.humidityPct)}%'
        : '未接传感器 · 暂无读数';

    return InfoCard(
      key: const Key('home_environment_card'),
      padding: EdgeInsets.zero,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          InkWell(
            key: const Key('home_environment_summary'),
            borderRadius: BorderRadius.circular(16),
            onTap: hasReading
                ? () => setState(() => _envExpanded = !_envExpanded)
                : null,
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: Row(
                children: <Widget>[
                  Icon(
                    hasReading
                        ? Icons.thermostat_outlined
                        : Icons.sensors_off_outlined,
                    color: isAlert ? cs.error : cs.primary,
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Text(
                      summaryText,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.titleSmall?.copyWith(
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                  if (hasReading) ...<Widget>[
                    const SizedBox(width: 8),
                    StatusBadge(
                      label: isAlert ? '超出范围' : '正常',
                      icon: isAlert
                          ? Icons.warning_amber_rounded
                          : Icons.check_circle_outline,
                      background: isAlert
                          ? cs.errorContainer
                          : cs.primaryContainer,
                      foreground: isAlert
                          ? cs.onErrorContainer
                          : cs.onPrimaryContainer,
                    ),
                    const SizedBox(width: 2),
                    Icon(
                      _envExpanded ? Icons.expand_less : Icons.expand_more,
                      color: cs.onSurfaceVariant,
                    ),
                  ],
                ],
              ),
            ),
          ),
          if (hasReading && _envExpanded) ...<Widget>[
            Divider(
              height: 1,
              color: cs.outlineVariant.withValues(alpha: 0.5),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 4, 16, 16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  InfoRow(
                    label: '设定范围',
                    value: _thresholdLabel(env?.thresholds),
                  ),
                  InfoRow(
                    label: '更新时间',
                    value: env?.updatedAt == null
                        ? '暂无'
                        : formatDateTime(env!.updatedAt),
                  ),
                  if (isAlert) ...<Widget>[
                    const SizedBox(height: 6),
                    BannerMessage(
                      key: const Key('environment_alert_banner'),
                      icon: Icons.warning_amber_rounded,
                      text: _environmentAlertText(env!),
                      background: cs.errorContainer,
                      foreground: cs.onErrorContainer,
                    ),
                  ],
                  const SizedBox(height: 10),
                  Text(
                    '最近告警',
                    style: theme.textTheme.titleSmall?.copyWith(
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  if (alerts.isEmpty)
                    Padding(
                      padding: const EdgeInsets.only(top: 6),
                      child: Text(
                        '最近没有环境告警。',
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: cs.onSurfaceVariant,
                        ),
                      ),
                    )
                  else
                    for (final EnvironmentAlert alert in alerts)
                      _buildEnvironmentAlertRow(theme, alert),
                  if (data.environmentAlerts.length > alerts.length)
                    Padding(
                      padding: const EdgeInsets.only(top: 4),
                      child: Text(
                        '共 ${data.environmentAlerts.length} 条告警，仅显示最近 ${alerts.length} 条。',
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: cs.onSurfaceVariant,
                        ),
                      ),
                    ),
                ],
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
      key: const Key('home_next_dose_card'),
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
      key: const Key('home_actions_card'),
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
      key: const Key('home_assistant_card'),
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
                '今天还没有记录。服药、提醒、打开药盒盖后这里会显示。',
                style: theme.textTheme.bodyMedium?.copyWith(
                  color: cs.onSurfaceVariant,
                ),
              ),
            )
          else
            for (final e in events.take(5))
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 4),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Row(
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
                    if (e.snapshotUrls.isNotEmpty)
                      Padding(
                        padding: const EdgeInsets.only(top: 6, left: 4),
                        child: Row(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: <Widget>[
                            Padding(
                              padding: const EdgeInsets.only(top: 18, right: 6),
                              child: Text(
                                '按钮抓拍',
                                style: theme.textTheme.bodySmall?.copyWith(
                                  color: cs.onSurfaceVariant,
                                ),
                              ),
                            ),
                            Expanded(
                              child: Wrap(
                                spacing: 6,
                                runSpacing: 6,
                                children: <Widget>[
                                  for (final String url
                                      in e.snapshotUrls.take(3))
                                    _buildSnapshotThumb(url),
                                ],
                              ),
                            ),
                          ],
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

  /// 把网关返回的相对图片地址拼成 App 当前网关地址下的完整 URL。
  String _snapshotUrl(String raw) {
    final String t = raw.trim();
    if (t.startsWith('http://') || t.startsWith('https://')) return t;
    final String base = widget.appState.baseUrl.replaceFirst(
      RegExp(r'/+$'),
      '',
    );
    return t.startsWith('/') ? '$base$t' : '$base/$t';
  }

  Widget _buildSnapshotThumb(String raw) {
    final String url = _snapshotUrl(raw);
    return Tooltip(
      message: '按下按钮时的抓拍，点开看大图',
      child: InkWell(
        borderRadius: BorderRadius.circular(8),
        onTap: () => _showSnapshotPreview(url),
        child: ClipRRect(
          borderRadius: BorderRadius.circular(8),
          child: Image.network(
            url,
            width: 64,
            height: 64,
            fit: BoxFit.cover,
            errorBuilder: (BuildContext context, Object error, StackTrace? st) {
              return Container(
                width: 64,
                height: 64,
                color: const Color(0xFFE6E9E7),
                alignment: Alignment.center,
                child: const Icon(Icons.broken_image_outlined, size: 22),
              );
            },
          ),
        ),
      ),
    );
  }

  void _showSnapshotPreview(String url) {
    showDialog<void>(
      context: context,
      builder: (BuildContext dialogContext) {
        return Dialog(
          child: Padding(
            padding: const EdgeInsets.all(12),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                ConstrainedBox(
                  constraints: const BoxConstraints(
                    maxWidth: 320,
                    maxHeight: 360,
                  ),
                  child: Image.network(
                    url,
                    fit: BoxFit.contain,
                    errorBuilder:
                        (BuildContext context, Object error, StackTrace? st) {
                          return const Padding(
                            padding: EdgeInsets.all(24),
                            child: Text('照片加载失败，请检查与网关的连接'),
                          );
                        },
                  ),
                ),
                const SizedBox(height: 8),
                TextButton(
                  onPressed: () => Navigator.of(dialogContext).pop(),
                  child: const Text('关闭'),
                ),
              ],
            ),
          ),
        );
      },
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
