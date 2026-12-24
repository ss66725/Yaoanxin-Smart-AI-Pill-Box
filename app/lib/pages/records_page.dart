import 'package:material_ui/material_ui.dart';

import '../api/api_client.dart';
import '../app_state.dart';
import '../models.dart';
import '../utils/format_utils.dart';
import '../widgets/event_badge.dart';
import '../widgets/state_views.dart';

/// 记录页：GET /api/events?limit=50，显示时间/药名/类型；可手动记录 taken / missed。
class RecordsPage extends StatefulWidget {
  const RecordsPage({super.key, required this.appState});

  final AppState appState;

  @override
  State<RecordsPage> createState() => _RecordsPageState();
}

class _RecordsPageState extends State<RecordsPage> {
  List<EventRecord> _events = const <EventRecord>[];
  Map<int, String> _medNames = const <int, String>{};
  bool _loading = true;
  String? _error;
  bool _saving = false;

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

  Future<void> _load({bool showSpinner = true}) async {
    if (showSpinner && mounted) {
      setState(() {
        _loading = true;
        _error = null;
      });
    }
    try {
      final events = await widget.appState.api.fetchEvents(limit: 50);
      var names = <int, String>{};
      try {
        final meds = await widget.appState.api.fetchMedicines();
        names = <int, String>{for (final m in meds) m.id: m.name};
      } on ApiException {
        // 药品名称加载失败不影响记录列表显示（药名退化为“药品 #id”）。
      }
      if (!mounted) return;
      setState(() {
        _events = events;
        _medNames = names;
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
        _error = '加载记录失败：$e';
      });
    }
  }

  String _medicineLabel(EventRecord e) {
    // 优先使用事件里的药名快照：药品被删除/恢复后记录仍显示当时的药名。
    final snapshot = (e.medicineName ?? '').trim();
    if (snapshot.isNotEmpty) return snapshot;
    final id = e.medicineId;
    if (id == null) return '未关联药品';
    final name = _medNames[id];
    if (name != null && name.trim().isNotEmpty) return name.trim();
    return '药品 #$id（已删除或未知）';
  }

  Future<void> _openAddRecord() async {
    if (_saving) return;
    List<Medicine> meds;
    try {
      meds = await widget.appState.api.fetchMedicines();
    } on ApiException catch (e) {
      _showSnack('无法加载药品列表：${e.message}');
      return;
    }
    if (!mounted) return;

    var type = 'taken';
    int? selectedId = meds.isNotEmpty ? meds.first.id : null;

    final result = await showModalBottomSheet<({String type, int? medicineId})>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (BuildContext sheetCtx) {
        return StatefulBuilder(
          builder: (BuildContext context, StateSetter setSheetState) {
            final theme = Theme.of(context);
            final cs = theme.colorScheme;
            return SafeArea(
              child: Padding(
                padding: EdgeInsets.fromLTRB(
                  16,
                  0,
                  16,
                  16 + MediaQuery.of(context).viewInsets.bottom,
                ),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: <Widget>[
                    Text('手动记录', style: theme.textTheme.titleLarge),
                    const SizedBox(height: 4),
                    Text(
                      '写入一条事件（POST /api/events）。类型选 taken（已服用）或 missed（漏服）；'
                      '不选药品则 medicine_id 为空，只记录事件。',
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: cs.onSurfaceVariant,
                        height: 1.4,
                      ),
                    ),
                    const SizedBox(height: 14),
                    Text(
                      '类型',
                      style: theme.textTheme.titleSmall?.copyWith(
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    const SizedBox(height: 8),
                    Wrap(
                      spacing: 8,
                      runSpacing: 8,
                      children: <Widget>[
                        ChoiceChip(
                          key: const Key('record_type_taken'),
                          label: const Text('已服用 taken'),
                          selected: type == 'taken',
                          onSelected: (_) =>
                              setSheetState(() => type = 'taken'),
                        ),
                        ChoiceChip(
                          key: const Key('record_type_missed'),
                          label: const Text('漏服 missed'),
                          selected: type == 'missed',
                          onSelected: (_) =>
                              setSheetState(() => type = 'missed'),
                        ),
                      ],
                    ),
                    const SizedBox(height: 14),
                    Text(
                      '药品',
                      style: theme.textTheme.titleSmall?.copyWith(
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    const SizedBox(height: 4),
                    ConstrainedBox(
                      constraints: const BoxConstraints(maxHeight: 260),
                      child: ListView(
                        shrinkWrap: true,
                        children: <Widget>[
                          ListTile(
                            contentPadding: EdgeInsets.zero,
                            selected: selectedId == null,
                            leading: Icon(
                              selectedId == null
                                  ? Icons.radio_button_checked
                                  : Icons.radio_button_unchecked,
                              color: selectedId == null ? cs.primary : null,
                            ),
                            title: const Text('不关联药品'),
                            subtitle: const Text('只记录事件，不关联具体药品'),
                            onTap: () => setSheetState(() => selectedId = null),
                          ),
                          for (final m in meds)
                            Builder(
                              builder: (BuildContext context) {
                                final selected = selectedId == m.id;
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
                                    color: selected ? cs.primary : null,
                                  ),
                                  title: Text(m.name),
                                  subtitle: subtitle.isEmpty
                                      ? null
                                      : Text(subtitle),
                                  onTap: () =>
                                      setSheetState(() => selectedId = m.id),
                                );
                              },
                            ),
                        ],
                      ),
                    ),
                    const SizedBox(height: 12),
                    FilledButton.icon(
                      key: const Key('record_submit_button'),
                      onPressed: () =>
                          Navigator.of(sheetCtx)
                              .pop((type: type, medicineId: selectedId)),
                      icon: const Icon(Icons.save_outlined),
                      label: const Text('保存记录'),
                    ),
                  ],
                ),
              ),
            );
          },
        );
      },
    );
    if (result == null || !mounted) return;

    setState(() => _saving = true);
    try {
      final created = await widget.appState.api.createEvent(
        medicineId: result.medicineId,
        type: result.type,
      );
      if (!mounted) return;
      String? name;
      if (result.medicineId != null) {
        for (final m in meds) {
          if (m.id == result.medicineId) {
            name = m.name;
            break;
          }
        }
      }
      setState(() => _saving = false);
      _showSnack(
        '已记录：${eventTypeLabel(result.type)}${name == null ? '' : ' · $name'}（事件 #${created.id}）',
      );
      await _load(showSpinner: false);
    } on ApiException catch (e) {
      if (!mounted) return;
      setState(() => _saving = false);
      _showSnack('记录失败：${e.message}');
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);

    if (_loading && _events.isEmpty) {
      return const LoadingView(message: '正在加载记录…');
    }
    if (_error != null && _events.isEmpty) {
      return ListView(
        padding: const EdgeInsets.all(16),
        children: <Widget>[
          ErrorView(title: '无法加载记录', message: _error!, onRetry: _load),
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
                  '最近 ${_events.length} 条记录（limit=50）',
                  style: theme.textTheme.titleMedium?.copyWith(
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              FilledButton.tonalIcon(
                key: const Key('record_add_button'),
                onPressed: _saving ? null : _openAddRecord,
                icon: _saving
                    ? const SizedBox(
                        width: 18,
                        height: 18,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : const Icon(Icons.edit_note),
                label: Text(_saving ? '保存中…' : '手动记录'),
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
          if (_events.isEmpty)
            EmptyView(
              icon: Icons.history,
              title: '还没有记录',
              message: '服药（taken）、漏服（missed）、提醒（reminder）、开盖（opened）事件会显示在这里。\n也可以点“手动记录”补记已服用或漏服。',
              action: OutlinedButton.icon(
                onPressed: _saving ? null : _openAddRecord,
                icon: const Icon(Icons.add),
                label: const Text('手动记录一条'),
              ),
            )
          else
            for (final e in _events) ...<Widget>[
              _buildEventCard(theme, e),
              const SizedBox(height: 8),
            ],
        ],
      ),
    );
  }

  Widget _buildEventCard(ThemeData theme, EventRecord e) {
    final cs = theme.colorScheme;
    final scheduled = (e.scheduledAt ?? '').trim();
    final created = (e.createdAt ?? '').trim();
    final primaryTime = created.isNotEmpty ? created : scheduled;
    return InfoCard(
      padding: const EdgeInsets.all(12),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          EventTypeBadge(type: e.type),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Text(
                  _medicineLabel(e),
                  style: theme.textTheme.titleMedium?.copyWith(
                    fontWeight: FontWeight.w600,
                  ),
                ),
                const SizedBox(height: 3),
                Text(
                  '记录时间：${formatDateTime(primaryTime)}',
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: cs.onSurfaceVariant,
                  ),
                ),
                if (scheduled.isNotEmpty)
                  Padding(
                    padding: const EdgeInsets.only(top: 2),
                    child: Text(
                      '计划时间：${formatDateTime(scheduled)}',
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: cs.onSurfaceVariant,
                      ),
                    ),
                  ),
              ],
            ),
          ),
          const SizedBox(width: 6),
          Text(
            '#${e.id}',
            style: theme.textTheme.bodySmall?.copyWith(
              color: cs.onSurfaceVariant,
            ),
          ),
        ],
      ),
    );
  }
}
