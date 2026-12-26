import 'package:material_ui/material_ui.dart';

import '../api/api_client.dart';
import '../app_state.dart';
import '../models.dart';
import '../utils/format_utils.dart';
import '../widgets/device_info_card.dart';
import '../widgets/state_views.dart';

/// 设置页：编辑/保存网关 URL（shared_preferences）、测试连接 GET /api/health、连接提示。
class SettingsPage extends StatefulWidget {
  const SettingsPage({super.key, required this.appState});

  final AppState appState;

  @override
  State<SettingsPage> createState() => _SettingsPageState();
}

class _SettingsPageState extends State<SettingsPage> {
  late final TextEditingController _controller;
  final TextEditingController _userNameCtrl = TextEditingController();
  final TextEditingController _userRelationCtrl = TextEditingController();

  bool _saving = false;
  bool _testing = false;
  String? _validError;

  bool _addingUser = false;
  String? _userFormError;
  bool _reschedulingReminders = false;
  bool _requestingReminderPermissions = false;

  String? _testedUrl;
  HealthInfo? _health;
  String? _testError;

  @override
  void initState() {
    super.initState();
    _controller = TextEditingController(text: widget.appState.baseUrl);
  }

  @override
  void dispose() {
    _controller.dispose();
    _userNameCtrl.dispose();
    _userRelationCtrl.dispose();
    super.dispose();
  }

  void _showSnack(String message) {
    if (!mounted) return;
    final messenger = ScaffoldMessenger.of(context);
    messenger.hideCurrentSnackBar();
    messenger.showSnackBar(SnackBar(content: Text(message)));
  }

  /// 校验输入框；合法返回 null。
  String? _validateInput() {
    final err = validateBaseUrl(_controller.text);
    setState(() => _validError = err);
    return err;
  }

  Future<void> _save() async {
    if (_saving || _testing) return;
    final err = _validateInput();
    if (err != null) return;
    setState(() => _saving = true);
    try {
      final result = await widget.appState.saveBaseUrl(_controller.text);
      if (!mounted) return;
      _controller.text = result.baseUrl;
      _controller.selection = TextSelection.collapsed(
        offset: _controller.text.length,
      );
      setState(() => _saving = false);
      _showSnack(
        result.persisted
            ? '网关地址已保存：${result.baseUrl}'
            : '网关地址已生效（本机持久化不可用，仅本次运行有效）：${result.baseUrl}',
      );
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _saving = false;
        _validError = '保存失败：$e';
      });
    }
  }

  Future<void> _test() async {
    if (_testing || _saving) return;
    final err = _validateInput();
    if (err != null) return;
    final normalized = normalizeBaseUrl(_controller.text);
    setState(() {
      _testing = true;
      _testError = null;
      _health = null;
      _testedUrl = normalized;
    });
    final tester = widget.appState.api.copyWithBaseUrl(normalized);
    try {
      final h = await tester.health();
      if (!mounted) return;
      setState(() {
        _health = h;
        _testing = false;
      });
    } on ApiException catch (e) {
      if (!mounted) return;
      setState(() {
        _testError = e.message;
        _testing = false;
      });
    }
  }

  Future<void> _refreshUsers() async {
    final ok = await widget.appState.refreshUsers(reconcile: true);
    if (!mounted) return;
    _showSnack(
      ok ? '已刷新用药人列表' : '刷新用药人失败：${widget.appState.usersError ?? '网关未返回用药人'}',
    );
  }

  Future<void> _rescheduleReminders() async {
    if (_reschedulingReminders || _requestingReminderPermissions) return;
    setState(() => _reschedulingReminders = true);
    final int count = await widget.appState.refreshScheduledDoseReminders();
    if (!mounted) return;
    setState(() => _reschedulingReminders = false);
    _showSnack(
      count > 0
          ? '已重新安排 $count 条后台系统提醒；App 关闭/熄屏时由系统闹钟触发'
          : '未能安排后台提醒：请确认已连接网关、药品有提醒时间，并允许通知/闹钟权限',
    );
  }

  Future<void> _requestReminderPermissions() async {
    if (_reschedulingReminders || _requestingReminderPermissions) return;
    setState(() => _requestingReminderPermissions = true);
    final bool exactOk = await widget.appState
        .requestBackgroundReminderPermissions();
    final int count = await widget.appState.refreshScheduledDoseReminders();
    if (!mounted) return;
    setState(() => _requestingReminderPermissions = false);
    _showSnack(
      exactOk
          ? '权限已就绪，已重新安排 $count 条后台系统提醒'
          : '精确闹钟权限未开启：后台提醒可能延迟；请在系统设置允许本 App 的“闹钟和提醒”与通知',
    );
  }

  Future<void> _selectUser(UserInfo user) async {
    if (user.id == widget.appState.currentUserId) return;
    final messenger = ScaffoldMessenger.of(context);
    await widget.appState.selectUser(user.id);
    messenger.hideCurrentSnackBar();
    messenger.showSnackBar(
      SnackBar(content: Text('已切换到用药人：${user.displayName}')),
    );
  }

  Future<void> _addUser() async {
    if (_addingUser) return;
    final name = _userNameCtrl.text.trim();
    if (name.isEmpty) {
      setState(() => _userFormError = '请输入用药人姓名/称呼');
      return;
    }
    setState(() {
      _addingUser = true;
      _userFormError = null;
    });
    final messenger = ScaffoldMessenger.of(context);
    try {
      final created = await widget.appState.addUser(
        name: name,
        relation: _userRelationCtrl.text.trim(),
      );
      if (!mounted) return;
      _userNameCtrl.clear();
      _userRelationCtrl.clear();
      setState(() => _addingUser = false);
      await widget.appState.selectUser(created.id);
      messenger.hideCurrentSnackBar();
      messenger.showSnackBar(
        SnackBar(content: Text('已新增并切换到用药人：${created.displayName}')),
      );
    } on ApiException catch (e) {
      if (!mounted) return;
      setState(() {
        _addingUser = false;
        _userFormError = '新增失败：${e.message}';
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _addingUser = false;
        _userFormError = '新增失败：$e';
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final busy = _saving || _testing;

    return ListView(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 28),
      children: <Widget>[
        InfoCard(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              Row(
                children: <Widget>[
                  Icon(Icons.wifi_tethering, color: cs.primary),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      '网关连接',
                      style: theme.textTheme.titleMedium?.copyWith(
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 12),
              TextField(
                key: const Key('settings_url_field'),
                controller: _controller,
                enabled: !busy,
                keyboardType: TextInputType.url,
                autocorrect: false,
                enableSuggestions: false,
                textInputAction: TextInputAction.done,
                onSubmitted: (_) => _test(),
                onChanged: (_) {
                  if (_validError != null) {
                    setState(() => _validError = null);
                  }
                },
                decoration: InputDecoration(
                  labelText: '网关 Base URL',
                  hintText: kDefaultBaseUrl,
                  helperText:
                      '提示地址 $kDefaultBaseUrl（手机热点常见网关）；实际以电脑 ipconfig 为准',
                  helperMaxLines: 2,
                  errorText: _validError,
                  errorMaxLines: 3,
                  prefixIcon: const Icon(Icons.link),
                ),
              ),
              const SizedBox(height: 12),
              Row(
                children: <Widget>[
                  Expanded(
                    child: FilledButton.icon(
                      key: const Key('settings_save_button'),
                      onPressed: busy ? null : _save,
                      icon: _saving
                          ? const SizedBox(
                              width: 18,
                              height: 18,
                              child: CircularProgressIndicator(strokeWidth: 2),
                            )
                          : const Icon(Icons.save_outlined),
                      label: Text(_saving ? '保存中…' : '保存'),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: OutlinedButton.icon(
                      key: const Key('settings_test_button'),
                      onPressed: busy ? null : _test,
                      icon: _testing
                          ? const SizedBox(
                              width: 18,
                              height: 18,
                              child: CircularProgressIndicator(strokeWidth: 2),
                            )
                          : const Icon(Icons.network_check),
                      label: Text(_testing ? '测试中…' : '测试连接'),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              Text(
                '“测试连接”只请求当前输入地址的 GET /api/health，不会保存；点“保存”后各页面才会使用新地址。',
                style: theme.textTheme.bodySmall?.copyWith(
                  color: cs.onSurfaceVariant,
                  height: 1.4,
                ),
              ),
            ],
          ),
        ),
        if (_testedUrl != null &&
            (_testing || _health != null || _testError != null)) ...<Widget>[
          const SizedBox(height: 12),
          InfoCard(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: <Widget>[
                Text(
                  '连接测试结果',
                  style: theme.textTheme.titleMedium?.copyWith(
                    fontWeight: FontWeight.w600,
                  ),
                ),
                const SizedBox(height: 4),
                Text(
                  '测试地址：$_testedUrl',
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: cs.onSurfaceVariant,
                  ),
                ),
                const SizedBox(height: 10),
                if (_testing)
                  const Row(
                    children: <Widget>[
                      SizedBox(
                        width: 20,
                        height: 20,
                        child: CircularProgressIndicator(strokeWidth: 2.5),
                      ),
                      SizedBox(width: 10),
                      Expanded(child: Text('正在请求 GET /api/health …')),
                    ],
                  )
                else if (_health != null) ...<Widget>[
                  BannerMessage(
                    icon: Icons.check_circle_outline,
                    text: '连接成功：/api/health 返回 ok=true。',
                    background: cs.primaryContainer,
                    foreground: cs.onPrimaryContainer,
                  ),
                  const SizedBox(height: 8),
                  InfoRow(label: '网关版本', value: _health!.version),
                  InfoRow(
                    label: '设备模式',
                    value: _health!.mockDevice
                        ? '模拟设备（MOCK_DEVICE=1）'
                        : '真机模式（S3）',
                  ),
                  InfoRow(
                    label: 'TokenHub',
                    value: _health!.tokenhubMock
                        ? '模拟调用（TOKENHUB_MOCK=1）'
                        : '真实调用（key 仅保存在电脑端网关）',
                  ),
                ] else if (_testError != null)
                  ErrorView(
                    title: '连接失败',
                    message: _testError!,
                    onRetry: _test,
                    retryLabel: '重新测试',
                  ),
              ],
            ),
          ),
        ],
        const SizedBox(height: 12),
        DeviceInfoCard(appState: widget.appState),
        const SizedBox(height: 12),
        _buildBackgroundReminderCard(theme),
        const SizedBox(height: 12),
        InfoCard(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              Row(
                children: <Widget>[
                  Icon(Icons.school_outlined, color: cs.primary),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      '连接提示',
                      style: theme.textTheme.titleMedium?.copyWith(
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 10),
              _bullet(theme, Icons.wifi, '手机与电脑要连接同一 WiFi，或电脑连到手机开的热点。'),
              _bullet(
                theme,
                Icons.lan_outlined,
                '电脑 IP 以电脑上运行 ipconfig 的结果为准（看无线局域网适配器的 IPv4 地址）；手机热点下常见 192.168.43.x，端口默认 8000。',
              ),
              _bullet(
                theme,
                Icons.dns_outlined,
                '先在电脑上启动 medbox-gateway（监听 0.0.0.0:8000），并让 Windows 防火墙放行 8000 端口入站。',
              ),
              _bullet(
                theme,
                Icons.key_off_outlined,
                '这里只填网关地址，不要填任何 API Key / Token：模型 key 只保存在电脑端网关的 .env，App 不接触也不发送 key。',
              ),
              _bullet(
                theme,
                Icons.medical_information_outlined,
                '本 App 只做提醒与记录，不做诊断、不自动配药、不自动给剂量建议；识药结果必须由你核对确认后才保存。',
              ),
            ],
          ),
        ),
        const SizedBox(height: 12),
        _buildUsersCard(theme),
        const SizedBox(height: 12),
        InfoCard(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              Row(
                children: <Widget>[
                  Icon(Icons.info_outline, color: cs.primary),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      '当前生效',
                      style: theme.textTheme.titleMedium?.copyWith(
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 10),
              InfoRow(label: '网关地址', value: widget.appState.baseUrl),
              InfoRow(
                label: '当前用药人',
                value:
                    '${widget.appState.currentUser.displayName}（user_id=${widget.appState.currentUserId}）',
              ),
              InfoRow(
                label: '保存方式',
                value: widget.appState.prefsAvailable
                    ? 'shared_preferences 本机持久化（重启后仍生效）'
                    : '仅内存保存（本机持久化不可用，重启后需重填）',
              ),
              const InfoRow(
                label: '数据位置',
                value: '药品/事件/设备状态都在电脑端网关的 SQLite；App 只在本机保存网关地址',
              ),
              const InfoRow(
                label: '多用户数据',
                value: '药品、记录、AI 对话与用药小结按 user_id 在网关侧分开保存；切换用药人后各页面自动重新加载',
              ),
              const InfoRow(label: '版本', value: 'AI 智能药盒 App 1.0.0（演示版）'),
            ],
          ),
        ),
      ],
    );
  }

  /// 说明 + 诊断后台系统闹钟：App 关闭/熄屏时靠 Android AlarmManager 触发。
  /// 不是远程推送；如不响，通常需要允许通知、闹钟和提醒、后台运行。
  Widget _buildBackgroundReminderCard(ThemeData theme) {
    final ColorScheme cs = theme.colorScheme;
    final int scheduled = widget.appState.scheduledDoseReminderCount;
    final int followUps = widget.appState.scheduledFollowUpReminderCount;
    final bool exact = widget.appState.exactAlarmAllowed;
    final int grace = widget.appState.missedGraceSeconds;
    final String graceText = grace <= 0
        ? '未开启'
        : (grace % 60 == 0 ? '${grace ~/ 60} 分钟' : '$grace 秒');
    final bool busy =
        _reschedulingReminders || _requestingReminderPermissions;
    return InfoCard(
      key: const Key('settings_background_reminder_card'),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Row(
            children: <Widget>[
              Icon(Icons.notifications_active_outlined, color: cs.primary),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  '后台用药提醒',
                  style: theme.textTheme.titleMedium?.copyWith(
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              StatusBadge(
                label: scheduled > 0 ? '已安排' : '未安排',
                icon: scheduled > 0
                    ? Icons.alarm_on_outlined
                    : Icons.alarm_off_outlined,
                background: scheduled > 0
                    ? cs.primaryContainer
                    : cs.surfaceContainerHighest,
                foreground: scheduled > 0
                    ? cs.onPrimaryContainer
                    : cs.onSurfaceVariant,
              ),
            ],
          ),
          const SizedBox(height: 6),
          Text(
            'App 关闭/熄屏后，由 Android 系统闹钟每天触发用药提醒（不是远程推送）。'
            '到点后 $graceText 未确认时，再发一条“漏服自查”提醒。',
            style: theme.textTheme.bodySmall?.copyWith(
              color: cs.onSurfaceVariant,
              height: 1.45,
            ),
          ),
          const SizedBox(height: 8),
          InfoRow(
            label: '每日到点提醒',
            value: scheduled > 0 ? '已交给系统 $scheduled 个' : '尚未安排',
          ),
          InfoRow(
            label: '漏服自查提醒',
            value: followUps > 0 ? '已交给系统 $followUps 个' : '未安排',
          ),
          if (!exact) ...<Widget>[
            const SizedBox(height: 6),
            BannerMessage(
              icon: Icons.warning_amber_rounded,
              text: '精确闹钟权限未开启：后台提醒可能延迟。请点下方按钮申请，'
                  '或到系统设置允许本 App 的“闹钟和提醒”。',
              background: cs.errorContainer,
              foreground: cs.onErrorContainer,
            ),
          ],
          const SizedBox(height: 8),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: <Widget>[
              FilledButton.tonalIcon(
                key: const Key('settings_reschedule_reminders_button'),
                onPressed: busy ? null : _rescheduleReminders,
                icon: _reschedulingReminders
                    ? const SizedBox(
                        width: 16,
                        height: 16,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : const Icon(Icons.alarm_add_outlined, size: 18),
                label: Text(_reschedulingReminders ? '安排中…' : '重新安排后台提醒'),
              ),
              OutlinedButton.icon(
                key: const Key('settings_reminder_permissions_button'),
                onPressed: busy ? null : _requestReminderPermissions,
                icon: const Icon(Icons.notifications_outlined, size: 18),
                label: Text(_requestingReminderPermissions ? '请求中…' : '允许通知 / 闹钟'),
              ),
            ],
          ),
          const SizedBox(height: 6),
          Text(
            '如果熄屏后仍不响：请在系统设置允许本 App 的“通知”“闹钟和提醒”，'
            '关闭电池省电限制/后台限制；部分手机还需允许自启动。',
            style: theme.textTheme.bodySmall?.copyWith(
              color: cs.onSurfaceVariant,
              height: 1.45,
            ),
          ),
        ],
      ),
    );
  }

  Widget _bullet(ThemeData theme, IconData icon, String text) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Padding(
            padding: const EdgeInsets.only(top: 2),
            child: Icon(icon, size: 16, color: theme.colorScheme.primary),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              text,
              style: theme.textTheme.bodySmall?.copyWith(
                height: 1.5,
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
          ),
        ],
      ),
    );
  }

  /// 用药人卡片：当前用户选择、刷新、新增姓名/关系（不删除用户）。
  Widget _buildUsersCard(ThemeData theme) {
    final appState = widget.appState;
    final cs = theme.colorScheme;
    final users = appState.users;
    final current = appState.currentUser;
    final adding = _addingUser;
    return InfoCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Row(
            children: <Widget>[
              Icon(Icons.group_outlined, color: cs.primary),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  '用药人',
                  style: theme.textTheme.titleMedium?.copyWith(
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              if (appState.usersLoading)
                const Padding(
                  padding: EdgeInsets.all(8),
                  child: SizedBox(
                    width: 18,
                    height: 18,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  ),
                )
              else
                TextButton.icon(
                  key: const Key('settings_users_refresh_button'),
                  onPressed: _refreshUsers,
                  icon: const Icon(Icons.refresh, size: 18),
                  label: const Text('刷新'),
                ),
            ],
          ),
          const SizedBox(height: 4),
          Text(
            '当前用药人：${current.displayName}（user_id=${current.id}）。切换后首页、药品、记录、AI 对话与用药小结都会跟随；'
            '各用药人的数据相互分开。',
            style: theme.textTheme.bodySmall?.copyWith(
              color: cs.onSurfaceVariant,
              height: 1.4,
            ),
          ),
          const SizedBox(height: 6),
          for (final user in users)
            ListTile(
              key: Key('settings_user_option_${user.id}'),
              contentPadding: EdgeInsets.zero,
              dense: true,
              selected: user.id == appState.currentUserId,
              leading: Icon(
                user.id == appState.currentUserId
                    ? Icons.radio_button_checked
                    : Icons.radio_button_unchecked,
                color: user.id == appState.currentUserId ? cs.primary : null,
              ),
              title: Text(user.displayName, overflow: TextOverflow.ellipsis),
              subtitle: Text(
                '${user.relation.trim().isEmpty ? '未填写关系' : user.relation.trim()} · user_id=${user.id}',
                overflow: TextOverflow.ellipsis,
              ),
              trailing: user.id == appState.currentUserId
                  ? const StatusBadge(label: '当前')
                  : null,
              onTap: adding ? null : () => _selectUser(user),
            ),
          if (users.isEmpty)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 6),
              child: Text(
                '正在加载用药人…',
                style: theme.textTheme.bodySmall?.copyWith(
                  color: cs.onSurfaceVariant,
                ),
              ),
            ),
          if (!appState.usersFromGateway || appState.usersError != null)
            Padding(
              padding: const EdgeInsets.only(top: 6, bottom: 2),
              child: BannerMessage(
                icon: Icons.info_outline,
                text: appState.usersError != null
                    ? '暂时无法从网关读取用药人列表（可能是旧版网关或网络问题）：${appState.usersError}\n'
                          '当前暂用“${current.displayName}”（user_id=${current.id}）；若网关为旧版，新增用药人不可用，其他功能仍可使用。'
                    : '当前用药人来自本机回退，暂未从网关同步列表。',
                background: cs.tertiaryContainer,
                foreground: cs.onTertiaryContainer,
              ),
            ),
          const SizedBox(height: 10),
          Text(
            '新增用药人',
            style: theme.textTheme.titleSmall?.copyWith(
              fontWeight: FontWeight.w600,
            ),
          ),
          const SizedBox(height: 6),
          TextField(
            key: const Key('settings_user_name_field'),
            controller: _userNameCtrl,
            enabled: !adding,
            textInputAction: TextInputAction.next,
            onChanged: (_) {
              if (_userFormError != null) setState(() => _userFormError = null);
            },
            decoration: const InputDecoration(
              labelText: '姓名/称呼 *',
              hintText: '例如：张三、妈妈',
              prefixIcon: Icon(Icons.person_add_alt_1_outlined),
              isDense: true,
            ),
          ),
          const SizedBox(height: 8),
          TextField(
            key: const Key('settings_user_relation_field'),
            controller: _userRelationCtrl,
            enabled: !adding,
            textInputAction: TextInputAction.done,
            onSubmitted: (_) => _addUser(),
            decoration: const InputDecoration(
              labelText: '关系（可选）',
              hintText: '例如：本人、妈妈、孩子',
              prefixIcon: Icon(Icons.diversity_1_outlined),
              isDense: true,
            ),
          ),
          if (_userFormError != null) ...<Widget>[
            const SizedBox(height: 8),
            BannerMessage(
              icon: Icons.error_outline,
              text: _userFormError!,
              background: cs.errorContainer,
              foreground: cs.onErrorContainer,
            ),
          ],
          const SizedBox(height: 10),
          FilledButton.icon(
            key: const Key('settings_add_user_button'),
            onPressed: adding ? null : _addUser,
            icon: adding
                ? const SizedBox(
                    width: 18,
                    height: 18,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                : const Icon(Icons.person_add_alt_1),
            label: Text(adding ? '正在新增…' : '新增并切换'),
          ),
          const SizedBox(height: 6),
          Text(
            '新增调用 POST /api/users（name、relation），成功后自动切换到新用药人；不会删除已有用药人。',
            style: theme.textTheme.bodySmall?.copyWith(
              color: cs.onSurfaceVariant,
              height: 1.4,
            ),
          ),
        ],
      ),
    );
  }
}
