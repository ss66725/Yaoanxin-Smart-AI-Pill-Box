import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../api/api_client.dart';
import '../app_state.dart';
import '../models.dart';
import '../widgets/state_views.dart';
import 'home_page.dart';
import 'medicines_page.dart';
import 'records_page.dart';
import 'settings_page.dart';

/// 底部导航外壳：首页 / 药品 / 记录 / 设置。
///
/// - 切换页签时重建页面，进入即拉取最新数据；
/// - AppBar 右侧显示当前用药人，点按可切换/新增（设置页里也有“用药人”卡片）；
/// - 监听 AppState：切换用药人后用 ValueKey(userId) 重建当前页，各页面会重新拉取
///   该用药人的首页、药品、记录等数据。
class RootShell extends StatefulWidget {
  const RootShell({super.key, required this.appState});

  final AppState appState;

  @override
  State<RootShell> createState() => _RootShellState();
}

class _RootShellState extends State<RootShell> {
  int _index = 0;
  Timer? _notificationPollTimer;
  bool _notificationPollBusy = false;

  static const List<String> _titles = <String>['首页', '药品', '记录', '设置'];

  @override
  void initState() {
    super.initState();
    _syncNotificationPolling();
  }

  @override
  void dispose() {
    _notificationPollTimer?.cancel();
    super.dispose();
  }

  /// 首页自己有 3 秒轮询（同时刷新界面和通知）；切到其他 tab 后首页会被销毁，
  /// 由外壳接力每 3 秒只拉 dashboard 同步本地通知，避免“切到别的 tab 收不到提醒”。
  void _syncNotificationPolling() {
    final bool shouldPoll = widget.appState.autoRefreshEnabled && _index != 0;
    if (shouldPoll) {
      _notificationPollTimer ??= Timer.periodic(
        const Duration(seconds: 3),
        (_) => _pollNotifications(),
      );
    } else {
      _notificationPollTimer?.cancel();
      _notificationPollTimer = null;
    }
  }

  Future<void> _pollNotifications() async {
    if (_notificationPollBusy || !mounted) return;
    _notificationPollBusy = true;
    try {
      await widget.appState.pollDashboardForNotifications();
    } finally {
      _notificationPollBusy = false;
    }
  }

  void _goTab(int index) {
    if (index == _index) return;
    setState(() => _index = index);
    _syncNotificationPolling();
  }

  Future<void> _openUserSwitcher() async {
    final appState = widget.appState;
    final result = await showModalBottomSheet<({UserInfo user, bool created})>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (BuildContext ctx) => _UserSwitcherSheet(appState: appState),
    );
    if (result == null || !mounted) return;
    if (!result.created && result.user.id == appState.currentUserId) {
      return;
    }
    final messenger = ScaffoldMessenger.of(context);
    await appState.selectUser(result.user.id);
    messenger.hideCurrentSnackBar();
    messenger.showSnackBar(
      SnackBar(
        content: Text(
          result.created
              ? '已新增并切换到用药人：${result.user.displayName}'
              : '已切换到用药人：${result.user.displayName}',
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: widget.appState,
      builder: (BuildContext context, Widget? _) {
        final appState = widget.appState;
        final user = appState.currentUser;
        final Widget page;
        switch (_index) {
          case 0:
            page = HomePage(appState: appState, onNavigateTab: _goTab);
          case 1:
            page = MedicinesPage(appState: appState);
          case 2:
            page = RecordsPage(appState: appState);
          default:
            page = SettingsPage(appState: appState);
        }

        return Scaffold(
          appBar: AppBar(
            title: Row(
              children: <Widget>[
                Icon(
                  Icons.medication,
                  color: Theme.of(context).colorScheme.primary,
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    'AI 智能药盒 · ${_titles[_index]}',
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
              ],
            ),
            actions: <Widget>[
              Padding(
                padding: const EdgeInsets.only(right: 8),
                child: TextButton.icon(
                  key: const Key('current_user_button'),
                  onPressed: _openUserSwitcher,
                  icon: const Icon(Icons.person_outline, size: 18),
                  label: ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 84),
                    child: Text(
                      user.displayName,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                  style: TextButton.styleFrom(
                    visualDensity: VisualDensity.compact,
                    padding: const EdgeInsets.symmetric(horizontal: 8),
                  ),
                ),
              ),
            ],
          ),
          body: SafeArea(
            top: false,
            child: KeyedSubtree(
              key: ValueKey<String>(
                'page-user-${appState.currentUserId}-$_index',
              ),
              child: page,
            ),
          ),
          bottomNavigationBar: NavigationBar(
            selectedIndex: _index,
            onDestinationSelected: _goTab,
            destinations: const <NavigationDestination>[
              NavigationDestination(
                icon: Icon(Icons.dashboard_outlined),
                selectedIcon: Icon(Icons.dashboard),
                label: '首页',
              ),
              NavigationDestination(
                icon: Icon(Icons.medication_outlined),
                selectedIcon: Icon(Icons.medication),
                label: '药品',
              ),
              NavigationDestination(
                icon: Icon(Icons.history_outlined),
                selectedIcon: Icon(Icons.history),
                label: '记录',
              ),
              NavigationDestination(
                icon: Icon(Icons.settings_outlined),
                selectedIcon: Icon(Icons.settings),
                label: '设置',
              ),
            ],
          ),
        );
      },
    );
  }
}

/// AppBar 上的用药人切换/新增弹层。
class _UserSwitcherSheet extends StatefulWidget {
  const _UserSwitcherSheet({required this.appState});

  final AppState appState;

  @override
  State<_UserSwitcherSheet> createState() => _UserSwitcherSheetState();
}

class _UserSwitcherSheetState extends State<_UserSwitcherSheet> {
  final TextEditingController _nameCtrl = TextEditingController();
  final TextEditingController _relationCtrl = TextEditingController();
  bool _adding = false;
  String? _error;

  @override
  void dispose() {
    _nameCtrl.dispose();
    _relationCtrl.dispose();
    super.dispose();
  }

  Future<void> _refresh() async {
    if (widget.appState.usersLoading) return;
    setState(() => _error = null);
    await widget.appState.refreshUsers(reconcile: true);
  }

  Future<void> _add() async {
    if (_adding) return;
    final name = _nameCtrl.text.trim();
    if (name.isEmpty) {
      setState(() => _error = '请输入用药人姓名/称呼');
      return;
    }
    setState(() {
      _adding = true;
      _error = null;
    });
    try {
      final created = await widget.appState.addUser(
        name: name,
        relation: _relationCtrl.text.trim(),
      );
      if (!mounted) return;
      Navigator.of(context).pop((user: created, created: true));
    } on ApiException catch (e) {
      if (!mounted) return;
      setState(() {
        _adding = false;
        _error = '新增失败：${e.message}';
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _adding = false;
        _error = '新增失败：$e';
      });
    }
  }

  Widget _userTile(ThemeData theme, UserInfo user) {
    final selected = user.id == widget.appState.currentUserId;
    final relation = user.relation.trim();
    final subtitle = relation.isEmpty
        ? 'user_id=${user.id}'
        : '$relation · user_id=${user.id}';
    return ListTile(
      key: Key('user_option_${user.id}'),
      contentPadding: EdgeInsets.zero,
      selected: selected,
      leading: Icon(
        selected ? Icons.radio_button_checked : Icons.radio_button_unchecked,
        color: selected ? theme.colorScheme.primary : null,
      ),
      title: Text(user.displayName, overflow: TextOverflow.ellipsis),
      subtitle: Text(subtitle, overflow: TextOverflow.ellipsis),
      trailing: selected ? const StatusBadge(label: '当前') : null,
      onTap: () => Navigator.of(context).pop((user: user, created: false)),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    return Padding(
      padding: EdgeInsets.only(
        bottom: MediaQuery.of(context).viewInsets.bottom,
      ),
      child: SafeArea(
        child: SingleChildScrollView(
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
          child: AnimatedBuilder(
            animation: widget.appState,
            builder: (BuildContext context, Widget? _) {
              final appState = widget.appState;
              return Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: <Widget>[
                  Text('切换用药人', style: theme.textTheme.titleLarge),
                  const SizedBox(height: 4),
                  Text(
                    '每位用药人的药品、记录、提醒与 AI 对话相互分开。',
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: cs.onSurfaceVariant,
                      height: 1.4,
                    ),
                  ),
                  const SizedBox(height: 6),
                  if (appState.usersError != null) ...<Widget>[
                    BannerMessage(
                      icon: Icons.info_outline,
                      text: '暂时无法从网关读取用药人列表：${appState.usersError}',
                      background: cs.tertiaryContainer,
                      foreground: cs.onTertiaryContainer,
                    ),
                    const SizedBox(height: 6),
                  ],
                  for (final user in appState.users) _userTile(theme, user),
                  const SizedBox(height: 6),
                  Row(
                    children: <Widget>[
                      Expanded(
                        child: Text(
                          '新增用药人',
                          style: theme.textTheme.titleMedium?.copyWith(
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                      TextButton.icon(
                        key: const Key('user_switcher_refresh'),
                        onPressed: appState.usersLoading ? null : _refresh,
                        icon: appState.usersLoading
                            ? const SizedBox(
                                width: 16,
                                height: 16,
                                child: CircularProgressIndicator(
                                  strokeWidth: 2,
                                ),
                              )
                            : const Icon(Icons.refresh, size: 18),
                        label: const Text('刷新'),
                      ),
                    ],
                  ),
                  const SizedBox(height: 4),
                  TextField(
                    key: const Key('user_switcher_name_field'),
                    controller: _nameCtrl,
                    enabled: !_adding,
                    textInputAction: TextInputAction.next,
                    decoration: const InputDecoration(
                      labelText: '姓名/称呼 *',
                      hintText: '例如：张三、妈妈',
                      prefixIcon: Icon(Icons.person_add_alt_1_outlined),
                    ),
                  ),
                  const SizedBox(height: 8),
                  TextField(
                    key: const Key('user_switcher_relation_field'),
                    controller: _relationCtrl,
                    enabled: !_adding,
                    textInputAction: TextInputAction.done,
                    onSubmitted: (_) => _add(),
                    decoration: const InputDecoration(
                      labelText: '关系（可选）',
                      hintText: '例如：本人、妈妈、孩子',
                      prefixIcon: Icon(Icons.diversity_1_outlined),
                    ),
                  ),
                  if (_error != null) ...<Widget>[
                    const SizedBox(height: 8),
                    BannerMessage(
                      icon: Icons.error_outline,
                      text: _error!,
                      background: cs.errorContainer,
                      foreground: cs.onErrorContainer,
                    ),
                  ],
                  const SizedBox(height: 10),
                  FilledButton.icon(
                    key: const Key('user_switcher_add_button'),
                    onPressed: _adding ? null : _add,
                    icon: _adding
                        ? const SizedBox(
                            width: 18,
                            height: 18,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                        : const Icon(Icons.person_add_alt_1),
                    label: Text(_adding ? '正在新增…' : '新增并切换'),
                  ),
                ],
              );
            },
          ),
        ),
      ),
    );
  }
}
