import 'package:material_ui/material_ui.dart';

import '../api/api_client.dart';
import '../app_state.dart';
import '../models.dart';
import '../utils/format_utils.dart';
import '../widgets/state_views.dart';
import 'add_medicine_page.dart';

/// 药品页：GET /api/medicines 列表、添加表单、删除（确认）。
class MedicinesPage extends StatefulWidget {
  const MedicinesPage({super.key, required this.appState});

  final AppState appState;

  @override
  State<MedicinesPage> createState() => _MedicinesPageState();
}

class _MedicinesPageState extends State<MedicinesPage> {
  List<Medicine> _items = const <Medicine>[];
  bool _loading = true;
  String? _error;
  int? _deletingId;
  int? _togglingId;
  int? _restoringId;

  @override
  void initState() {
    super.initState();
    _load();
  }

  void _showSnack(String message, {SnackBarAction? action}) {
    if (!mounted) return;
    final messenger = ScaffoldMessenger.of(context);
    messenger.hideCurrentSnackBar();
    messenger.showSnackBar(SnackBar(content: Text(message), action: action));
  }

  Future<void> _load({bool showSpinner = true}) async {
    if (showSpinner && mounted) {
      setState(() {
        _loading = true;
        _error = null;
      });
    }
    try {
      final items = await widget.appState.api.fetchMedicines();
      if (!mounted) return;
      setState(() {
        _items = items;
        _loading = false;
        _error = null;
      });
      // 药品新增/编辑/启停/删除/恢复后都经过这里：重排系统每日提醒。
      await widget.appState.syncScheduledDoseReminders(items);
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
        _error = '加载药品失败：$e';
      });
    }
  }

  Future<void> _openAdd() async {
    final created = await Navigator.of(context).push<Medicine>(
      MaterialPageRoute<Medicine>(
        builder: (_) => AddMedicinePage(appState: widget.appState),
      ),
    );
    if (!mounted || created == null) return;
    _showSnack('已添加药品：${created.name}（id=${created.id}）');
    await _load(showSpinner: false);
  }

  /// 打开编辑页：复用 AddMedicinePage（initial 非空），保存走 PATCH。
  Future<void> _openEdit(Medicine medicine) async {
    final Medicine? updated = await Navigator.of(context).push<Medicine>(
      MaterialPageRoute<Medicine>(
        builder: (_) => AddMedicinePage(
          appState: widget.appState,
          initial: medicine,
        ),
      ),
    );
    if (!mounted || updated == null) return;
    _showSnack('已保存修改：${updated.name}');
    await _load(showSpinner: false);
  }

  Future<void> _confirmDelete(Medicine m) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (BuildContext ctx) => AlertDialog(
        title: const Text('删除药品？'),
        content: Text(
          '将删除“${m.name}”（id=${m.id}）。\n\n'
          '删除后它不再出现在药品列表和首页“下次服药”中，并会进入“回收站”，可随时恢复。\n\n'
          '历史事件记录仍会保留，并继续显示药名“${m.name}”。',
        ),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(
              backgroundColor: Theme.of(ctx).colorScheme.error,
              foregroundColor: Theme.of(ctx).colorScheme.onError,
            ),
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text('删除'),
          ),
        ],
      ),
    );
    if (ok != true || !mounted) return;

    setState(() => _deletingId = m.id);
    try {
      await widget.appState.api.deleteMedicine(m.id);
      if (!mounted) return;
      setState(() => _deletingId = null);
      _showSnack(
        '已删除：${m.name}（已移入回收站，可恢复）',
        action: SnackBarAction(
          key: const Key('medicine_undo_action'),
          label: '撤销',
          onPressed: () => _restore(m),
        ),
      );
      await _load(showSpinner: false);
    } on ApiException catch (e) {
      if (!mounted) return;
      setState(() => _deletingId = null);
      _showSnack('删除失败：${e.message}');
    }
  }

  /// POST /api/medicines/{id}/restore：从回收站恢复（删除后的“撤销”也走这里）。
  Future<void> _restore(Medicine m) async {
    if (_restoringId != null) return;
    setState(() => _restoringId = m.id);
    try {
      final restored = await widget.appState.api.restoreMedicine(m.id);
      if (!mounted) return;
      setState(() => _restoringId = null);
      final name = restored.name.trim().isEmpty ? m.name : restored.name;
      _showSnack('已恢复：$name');
      await _load(showSpinner: false);
    } on ApiException catch (e) {
      if (!mounted) return;
      setState(() => _restoringId = null);
      _showSnack('恢复失败：${e.message}');
    } catch (e) {
      if (!mounted) return;
      setState(() => _restoringId = null);
      _showSnack('恢复失败：$e');
    }
  }

  Future<void> _openRecycleBin() async {
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (BuildContext ctx) => _RecycleBinSheet(
        appState: widget.appState,
        onRestored: () => _load(showSpinner: false),
      ),
    );
  }

  Future<void> _toggleActive(Medicine m) async {
    if (_togglingId != null) return;
    setState(() => _togglingId = m.id);
    try {
      final updated = await widget.appState.api.updateMedicineActive(
        m.id,
        !m.active,
      );
      if (!mounted) return;
      setState(() {
        _togglingId = null;
        _items = <Medicine>[
          for (final item in _items)
            if (item.id == updated.id) updated else item,
        ];
      });
      await widget.appState.syncScheduledDoseReminders(_items);
      _showSnack(
        updated.active
            ? '已启用：${updated.name}，会重新参与提醒/下次服药'
            : '已停用：${updated.name}，不再参与提醒/下次服药（记录保留）',
      );
    } on ApiException catch (e) {
      if (!mounted) return;
      setState(() => _togglingId = null);
      _showSnack('更新失败：${e.message}');
    } catch (e) {
      if (!mounted) return;
      setState(() => _togglingId = null);
      _showSnack('更新失败：$e');
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);

    if (_loading && _items.isEmpty) {
      return const LoadingView(message: '正在加载药品列表…');
    }
    if (_error != null && _items.isEmpty) {
      return ListView(
        padding: const EdgeInsets.all(16),
        children: <Widget>[
          ErrorView(title: '无法加载药品列表', message: _error!, onRetry: _load),
        ],
      );
    }

    return RefreshIndicator(
      onRefresh: () => _load(showSpinner: false),
      child: ListView(
        physics: const AlwaysScrollableScrollPhysics(),
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 24),
        children: <Widget>[
          Row(
            children: <Widget>[
              Expanded(
                child: Text(
                  '共 ${_items.length} 种药品',
                  style: theme.textTheme.titleMedium?.copyWith(
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              TextButton.icon(
                key: const Key('recycle_bin_button'),
                onPressed: _openRecycleBin,
                icon: const Icon(Icons.delete_sweep_outlined, size: 18),
                label: const Text('回收站'),
              ),
              const SizedBox(width: 4),
              FilledButton.icon(
                key: const Key('add_medicine_button'),
                onPressed: _openAdd,
                icon: const Icon(Icons.add),
                label: const Text('添加药品'),
              ),
            ],
          ),
          const SizedBox(height: 10),
          if (_error != null) ...<Widget>[
            ErrorView(
              title: '刷新失败（显示的是上次数据）',
              message: _error!,
              onRetry: () => _load(showSpinner: false),
            ),
            const SizedBox(height: 10),
          ],
          if (_items.isEmpty)
            EmptyView(
              icon: Icons.medication_outlined,
              title: '还没有药品',
              message:
                  '点右上角“添加药品”手动录入；也可以回首页用“拍照识药”识别后确认保存。\n'
                  '时间格式为 24 小时制 HH:MM（如 08:00、20:00），也支持全角数字/冒号；删除的药品可在“回收站”恢复。',
            )
          else
            for (final m in _items) ...<Widget>[
              _buildMedicineCard(theme, m),
              const SizedBox(height: 10),
            ],
        ],
      ),
    );
  }

  Widget _buildMedicineCard(ThemeData theme, Medicine m) {
    final cs = theme.colorScheme;
    final deleting = _deletingId == m.id;
    return InfoCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Row(
            crossAxisAlignment: CrossAxisAlignment.center,
            children: <Widget>[
              Expanded(
                child: Text(
                  m.name.trim().isEmpty ? '（未命名药品）' : m.name,
                  style: theme.textTheme.titleMedium?.copyWith(
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              const SizedBox(width: 6),
              IconButton(
                key: Key('medicine_edit_${m.id}'),
                tooltip: '编辑药品',
                onPressed: deleting ? null : () => _openEdit(m),
                icon: const Icon(Icons.edit_outlined),
              ),
              Tooltip(
                message: m.active ? '点一下停用（不再参与提醒）' : '点一下启用',
                child: FilterChip(
                  key: Key('medicine_toggle_${m.id}'),
                  selected: m.active,
                  showCheckmark: false,
                  onSelected: _togglingId == null
                      ? (_) => _toggleActive(m)
                      : null,
                  label: Text(
                    _togglingId == m.id ? '处理中' : (m.active ? '已启用' : '已停用'),
                  ),
                  labelStyle: TextStyle(
                    fontSize: 12,
                    color: m.active
                        ? cs.onPrimaryContainer
                        : cs.onSurfaceVariant,
                    fontWeight: FontWeight.w600,
                  ),
                  selectedColor: cs.primaryContainer,
                  backgroundColor: cs.surfaceContainerHighest,
                  side: BorderSide.none,
                  visualDensity: VisualDensity.compact,
                  materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  padding: const EdgeInsets.symmetric(horizontal: 2),
                ),
              ),
              const SizedBox(width: 2),
              IconButton(
                key: Key('medicine_delete_${m.id}'),
                tooltip: '删除药品',
                onPressed: deleting ? null : () => _confirmDelete(m),
                icon: deleting
                    ? const SizedBox(
                        width: 18,
                        height: 18,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : Icon(Icons.delete_outline, color: cs.error),
              ),
            ],
          ),
          Text(
            '规格：${m.spec.trim().isEmpty ? '未填写' : m.spec.trim()}',
            style: theme.textTheme.bodyMedium,
          ),
          const SizedBox(height: 4),
          Text(
            '用法：${m.usage.trim().isEmpty ? '未填写' : m.usage.trim()}',
            style: theme.textTheme.bodyMedium?.copyWith(height: 1.4),
          ),
          const SizedBox(height: 4),
          Row(
            children: <Widget>[
              Icon(Icons.inventory_2_outlined, size: 16, color: cs.primary),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  '仓位：${widget.appState.slotName(m.slot)}（${m.slot} 号仓）',
                  style: theme.textTheme.bodyMedium,
                ),
              ),
            ],
          ),
          const SizedBox(height: 10),
          if (m.times.isEmpty)
            Text(
              '未设置服药时间：仅保存，不参与提醒。',
              style: theme.textTheme.bodySmall?.copyWith(
                color: cs.onSurfaceVariant,
              ),
            )
          else
            Wrap(
              spacing: 6,
              runSpacing: 6,
              children: <Widget>[
                for (final t in m.times)
                  StatusBadge(
                    label: t,
                    icon: Icons.schedule,
                    background: cs.secondaryContainer,
                    foreground: cs.onSecondaryContainer,
                  ),
              ],
            ),
          const SizedBox(height: 8),
          Text(
            'id=${m.id}${(m.createdAt ?? '').trim().isNotEmpty ? ' · 创建于 ${formatDateTime(m.createdAt)}' : ''}',
            style: theme.textTheme.bodySmall?.copyWith(
              color: cs.onSurfaceVariant,
            ),
          ),
        ],
      ),
    );
  }
}

/// 回收站弹层：GET /api/medicines/deleted，逐条 POST /api/medicines/{id}/restore。
class _RecycleBinSheet extends StatefulWidget {
  const _RecycleBinSheet({required this.appState, required this.onRestored});

  final AppState appState;
  final Future<void> Function() onRestored;

  @override
  State<_RecycleBinSheet> createState() => _RecycleBinSheetState();
}

class _RecycleBinSheetState extends State<_RecycleBinSheet> {
  List<Medicine> _items = const <Medicine>[];
  bool _loading = true;
  String? _error;
  int? _restoringId;

  @override
  void initState() {
    super.initState();
    _load();
  }

  void _showSnack(String message) {
    if (!mounted) return;
    final messenger = ScaffoldMessenger.of(context);
    messenger.hideCurrentSnackBar();
    messenger.showSnackBar(SnackBar(content: Text(message)));
  }

  Future<void> _load() async {
    if (mounted) {
      setState(() {
        _loading = true;
        _error = null;
      });
    }
    try {
      final items = await widget.appState.api.fetchDeletedMedicines();
      if (!mounted) return;
      setState(() {
        _items = items;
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
        _error = '加载回收站失败：$e';
      });
    }
  }

  Future<void> _restore(Medicine m) async {
    if (_restoringId != null) return;
    setState(() => _restoringId = m.id);
    try {
      await widget.appState.api.restoreMedicine(m.id);
      if (!mounted) return;
      setState(() {
        _restoringId = null;
        _items = _items
            .where((Medicine item) => item.id != m.id)
            .toList(growable: false);
      });
      final name = m.name.trim().isEmpty ? '药品 #${m.id}' : m.name.trim();
      _showSnack('已恢复：$name');
      await widget.onRestored();
    } on ApiException catch (e) {
      if (!mounted) return;
      setState(() => _restoringId = null);
      _showSnack('恢复失败：${e.message}');
    } catch (e) {
      if (!mounted) return;
      setState(() => _restoringId = null);
      _showSnack('恢复失败：$e');
    }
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
        child: ConstrainedBox(
          constraints: BoxConstraints(
            maxHeight: MediaQuery.of(context).size.height * 0.72,
          ),
          child: Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: <Widget>[
                Row(
                  children: <Widget>[
                    Icon(Icons.delete_sweep_outlined, color: cs.primary),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text('回收站', style: theme.textTheme.titleLarge),
                    ),
                    IconButton(
                      key: const Key('recycle_bin_refresh_button'),
                      tooltip: '刷新回收站',
                      onPressed: _loading ? null : _load,
                      icon: const Icon(Icons.refresh),
                    ),
                  ],
                ),
                Text(
                  '这里列出当前用药人已删除的药品（GET /api/medicines/deleted）。恢复后会重新出现在药品列表并参与提醒。',
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: cs.onSurfaceVariant,
                    height: 1.4,
                  ),
                ),
                const SizedBox(height: 10),
                Flexible(child: _buildBody(theme)),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildBody(ThemeData theme) {
    final cs = theme.colorScheme;
    if (_loading && _items.isEmpty) {
      return const Padding(
        padding: EdgeInsets.symmetric(vertical: 28),
        child: LoadingView(message: '正在加载回收站…'),
      );
    }
    if (_error != null && _items.isEmpty) {
      return SingleChildScrollView(
        child: ErrorView(title: '无法加载回收站', message: _error!, onRetry: _load),
      );
    }
    if (_items.isEmpty) {
      return const EmptyView(
        icon: Icons.delete_outline,
        title: '回收站是空的',
        message: '删除的药品会在这里保留，可随时恢复；暂时没有可恢复的药品。',
      );
    }
    final restoring = _restoringId;
    return ListView(
      shrinkWrap: true,
      children: <Widget>[
        if (_error != null) ...<Widget>[
          ErrorView(title: '刷新失败（显示的是上次数据）', message: _error!, onRetry: _load),
          const SizedBox(height: 8),
        ],
        for (final m in _items) ...<Widget>[
          InfoCard(
            padding: const EdgeInsets.all(12),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Row(
                  children: <Widget>[
                    Expanded(
                      child: Text(
                        m.name.trim().isEmpty ? '（未命名药品）' : m.name.trim(),
                        style: theme.textTheme.titleMedium?.copyWith(
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    FilledButton.tonalIcon(
                      key: Key('restore_medicine_${m.id}'),
                      onPressed: restoring != null ? null : () => _restore(m),
                      icon: restoring == m.id
                          ? const SizedBox(
                              width: 16,
                              height: 16,
                              child: CircularProgressIndicator(strokeWidth: 2),
                            )
                          : const Icon(Icons.restore, size: 18),
                      label: Text(restoring == m.id ? '恢复中…' : '恢复'),
                    ),
                  ],
                ),
                const SizedBox(height: 4),
                Text(
                  '规格：${m.spec.trim().isEmpty ? '未填写' : m.spec.trim()} · 用法：${m.usage.trim().isEmpty ? '未填写' : m.usage.trim()}',
                  style: theme.textTheme.bodySmall?.copyWith(height: 1.4),
                ),
                const SizedBox(height: 2),
                Text(
                  '服药时间：${m.times.isEmpty ? '未设置（不参与提醒）' : m.times.join(' / ')}',
                  style: theme.textTheme.bodySmall,
                ),
                if ((m.deletedAt ?? '').trim().isNotEmpty)
                  Padding(
                    padding: const EdgeInsets.only(top: 2),
                    child: Text(
                      '删除时间：${formatDateTime(m.deletedAt)}',
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: cs.onSurfaceVariant,
                      ),
                    ),
                  ),
              ],
            ),
          ),
          const SizedBox(height: 8),
        ],
      ],
    );
  }
}
