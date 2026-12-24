import 'package:material_ui/material_ui.dart';

import '../api/api_client.dart';
import '../app_state.dart';
import '../models.dart';
import '../utils/format_utils.dart';
import '../widgets/state_views.dart';

/// 网关没有返回 disclaimer 时的兜底提示。
const String kSummaryDefaultDisclaimer =
    '本小结仅根据 App 内记录生成，供用药提醒与复诊沟通参考，不构成诊断或用药建议；请遵医嘱。';

/// 用药小结页：GET /api/summary?user_id=&days=7|30。
/// 展示周期、totals、已记录服用占比（taken_rate 为 null 时显示“暂无足够记录”）、
/// 按药统计、每日统计、文字小结与免责声明。
class SummaryPage extends StatefulWidget {
  const SummaryPage({super.key, required this.appState});

  final AppState appState;

  @override
  State<SummaryPage> createState() => _SummaryPageState();
}

class _SummaryPageState extends State<SummaryPage> {
  int _days = 7;
  int _requestId = 0;

  MedicationSummary? _data;
  bool _loading = true;
  String? _error;

  late final int _userId;
  late final String _userName;

  @override
  void initState() {
    super.initState();
    _userId = widget.appState.currentUserId;
    _userName = widget.appState.currentUser.displayName;
    _load();
  }

  Future<void> _load({bool showSpinner = true}) async {
    final requestId = ++_requestId;
    final days = _days;
    if (showSpinner && mounted) {
      setState(() {
        _loading = true;
        _error = null;
      });
    }
    try {
      final data = await widget.appState.api.fetchSummary(days: days);
      if (!mounted || requestId != _requestId) return;
      setState(() {
        _data = data;
        _loading = false;
        _error = null;
      });
    } on ApiException catch (e) {
      if (!mounted || requestId != _requestId) return;
      setState(() {
        _loading = false;
        _error = e.message;
      });
    } catch (e) {
      if (!mounted || requestId != _requestId) return;
      setState(() {
        _loading = false;
        _error = '加载用药小结失败：$e';
      });
    }
  }

  void _selectDays(int days) {
    if (days == _days || _loading) return;
    setState(() {
      _days = days;
      _data = null;
      _error = null;
      _loading = true;
    });
    _load(showSpinner: false);
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Scaffold(
      appBar: AppBar(
        title: const Text('用药小结'),
        actions: <Widget>[
          IconButton(
            key: const Key('summary_refresh_button'),
            tooltip: '刷新小结',
            onPressed: _loading ? null : () => _load(showSpinner: false),
            icon: const Icon(Icons.refresh),
          ),
        ],
      ),
      body: SafeArea(
        top: false,
        child: RefreshIndicator(
          onRefresh: () => _load(showSpinner: false),
          child: ListView(
            physics: const AlwaysScrollableScrollPhysics(),
            padding: const EdgeInsets.fromLTRB(16, 12, 16, 28),
            children: <Widget>[
              _buildHeader(theme),
              const SizedBox(height: 12),
              if (_loading && _data == null)
                const Padding(
                  padding: EdgeInsets.symmetric(vertical: 36),
                  child: LoadingView(message: '正在生成用药小结…'),
                )
              else if (_error != null && _data == null)
                ErrorView(
                  title: '无法加载用药小结',
                  message: _error!.contains('HTTP 404')
                      ? '${_error!}\n\n当前网关可能为旧版（v0.1），不支持用药小结接口；请升级网关后重试，其他页面仍可使用。'
                      : _error!,
                  onRetry: () => _load(),
                  retryLabel: '重试',
                )
              else if (_data != null)
                ..._buildContent(theme, _data!),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildHeader(ThemeData theme) {
    final cs = theme.colorScheme;
    return InfoCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Row(
            children: <Widget>[
              Icon(Icons.insights_outlined, color: cs.primary),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  '用药小结',
                  style: theme.textTheme.titleMedium?.copyWith(
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 6),
          Text(
            '当前用药人：$_userName（user_id=$_userId）',
            style: theme.textTheme.bodySmall?.copyWith(
              color: cs.onSurfaceVariant,
            ),
          ),
          const SizedBox(height: 10),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: <Widget>[
              ChoiceChip(
                key: const Key('summary_days_7'),
                label: const Text('近 7 天'),
                selected: _days == 7,
                onSelected: _loading ? null : (_) => _selectDays(7),
              ),
              ChoiceChip(
                key: const Key('summary_days_30'),
                label: const Text('近 30 天'),
                selected: _days == 30,
                onSelected: _loading ? null : (_) => _selectDays(30),
              ),
            ],
          ),
        ],
      ),
    );
  }

  List<Widget> _buildContent(ThemeData theme, MedicationSummary data) {
    final cs = theme.colorScheme;
    return <Widget>[
      if (_error != null) ...<Widget>[
        ErrorView(
          title: '刷新失败（显示的是上次小结）',
          message: _error!,
          onRetry: () => _load(showSpinner: false),
        ),
        const SizedBox(height: 12),
      ],
      _buildOverviewCard(theme, data),
      const SizedBox(height: 12),
      _buildTextCard(theme, data),
      const SizedBox(height: 12),
      _buildByMedicineCard(theme, data),
      const SizedBox(height: 12),
      _buildDailyCard(theme, data),
      const SizedBox(height: 12),
      BannerMessage(
        key: const Key('summary_disclaimer'),
        icon: Icons.health_and_safety_outlined,
        text: data.disclaimer.trim().isEmpty
            ? kSummaryDefaultDisclaimer
            : data.disclaimer.trim(),
      ),
      const SizedBox(height: 8),
      Text(
        '数据来自电脑端网关 GET /api/summary（user_id=$_userId，days=${data.days}）。',
        style: theme.textTheme.bodySmall?.copyWith(color: cs.onSurfaceVariant),
        textAlign: TextAlign.center,
      ),
    ];
  }

  Widget _buildOverviewCard(ThemeData theme, MedicationSummary data) {
    final cs = theme.colorScheme;
    final totals = data.totals;
    final rateText = formatTakenRate(data.takenRate);
    final rateEmpty = rateText == '暂无足够记录';
    final period = (data.since.trim().isEmpty && data.until.trim().isEmpty)
        ? ''
        : '（${formatDateOnly(data.since)} ~ ${formatDateOnly(data.until)}）';

    return InfoCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Text(
            '用药概况',
            style: theme.textTheme.titleMedium?.copyWith(
              fontWeight: FontWeight.w600,
            ),
          ),
          const SizedBox(height: 4),
          Text(
            '统计周期：${data.days} 天$period · 已记录 ${data.recordedCount} 次',
            style: theme.textTheme.bodySmall?.copyWith(
              color: cs.onSurfaceVariant,
              height: 1.4,
            ),
          ),
          const SizedBox(height: 12),
          Row(
            children: <Widget>[
              Expanded(
                child: _statTile(
                  theme,
                  '已服用',
                  totals.taken,
                  cs.primaryContainer,
                  cs.onPrimaryContainer,
                ),
              ),
              const SizedBox(width: 6),
              Expanded(
                child: _statTile(
                  theme,
                  '漏服',
                  totals.missed,
                  cs.errorContainer,
                  cs.onErrorContainer,
                ),
              ),
              const SizedBox(width: 6),
              Expanded(
                child: _statTile(
                  theme,
                  '提醒',
                  totals.reminder,
                  cs.secondaryContainer,
                  cs.onSecondaryContainer,
                ),
              ),
              const SizedBox(width: 6),
              Expanded(
                child: _statTile(
                  theme,
                  '开盖',
                  totals.opened,
                  cs.tertiaryContainer,
                  cs.onTertiaryContainer,
                ),
              ),
            ],
          ),
          const SizedBox(height: 12),
          Container(
            width: double.infinity,
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(
              color: cs.surfaceContainerLow,
              borderRadius: BorderRadius.circular(12),
              border: Border.all(color: cs.outlineVariant),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Text(
                  '已记录服用占比',
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: cs.onSurfaceVariant,
                  ),
                ),
                const SizedBox(height: 2),
                Text(
                  rateText,
                  key: const Key('summary_taken_rate'),
                  style: theme.textTheme.headlineSmall?.copyWith(
                    fontWeight: FontWeight.w700,
                    color: rateEmpty ? cs.onSurfaceVariant : cs.primary,
                  ),
                ),
                const SizedBox(height: 4),
                Text(
                  rateEmpty
                      ? '还没有足够的已服用/漏服记录，暂不计算占比（不会除以零）。'
                      : '按已记录的服用/漏服事件计算，仅供参考；无记录或样本不足时显示“暂无足够记录”。',
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: cs.onSurfaceVariant,
                    height: 1.4,
                  ),
                ),
              ],
            ),
          ),
          if (totals.isEmpty) ...<Widget>[
            const SizedBox(height: 12),
            const EmptyView(
              icon: Icons.inbox_outlined,
              title: '这个周期还没有用药记录',
              message: '可通过首页“标记已服用”或记录页“手动记录”补记；没有记录时不会计算服用占比。',
            ),
          ],
        ],
      ),
    );
  }

  Widget _statTile(
    ThemeData theme,
    String label,
    int value,
    Color background,
    Color foreground,
  ) {
    return Container(
      padding: const EdgeInsets.symmetric(vertical: 10, horizontal: 4),
      decoration: BoxDecoration(
        color: background,
        borderRadius: BorderRadius.circular(12),
      ),
      child: Column(
        children: <Widget>[
          Text(
            '$value',
            style: theme.textTheme.titleLarge?.copyWith(
              color: foreground,
              fontWeight: FontWeight.w700,
              height: 1.1,
            ),
          ),
          const SizedBox(height: 2),
          Text(
            label,
            style: theme.textTheme.labelSmall?.copyWith(color: foreground),
          ),
        ],
      ),
    );
  }

  Widget _buildTextCard(ThemeData theme, MedicationSummary data) {
    final cs = theme.colorScheme;
    final text = data.text.trim();
    return InfoCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Row(
            children: <Widget>[
              Icon(Icons.auto_awesome_outlined, color: cs.primary, size: 20),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  '小结',
                  style: theme.textTheme.titleMedium?.copyWith(
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),
          SelectableText(
            text.isEmpty ? '这个周期暂时没有可展示的小结文字。' : text,
            key: const Key('summary_text'),
            style: theme.textTheme.bodyMedium?.copyWith(height: 1.6),
          ),
        ],
      ),
    );
  }

  Widget _buildByMedicineCard(ThemeData theme, MedicationSummary data) {
    final cs = theme.colorScheme;
    return InfoCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Text(
            '按药统计',
            style: theme.textTheme.titleMedium?.copyWith(
              fontWeight: FontWeight.w600,
            ),
          ),
          const SizedBox(height: 6),
          if (data.byMedicine.isEmpty)
            Text(
              '该周期内还没有按药统计。',
              style: theme.textTheme.bodySmall?.copyWith(
                color: cs.onSurfaceVariant,
              ),
            )
          else
            for (final item in data.byMedicine)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 6),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Text(
                      item.name.trim().isEmpty ? '未命名药品' : item.name.trim(),
                      style: theme.textTheme.titleSmall?.copyWith(
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      '已服用 ${item.taken} · 漏服 ${item.missed} · 提醒 ${item.reminder} · 开盖 ${item.opened}',
                      style: theme.textTheme.bodySmall?.copyWith(height: 1.4),
                    ),
                  ],
                ),
              ),
        ],
      ),
    );
  }

  Widget _buildDailyCard(ThemeData theme, MedicationSummary data) {
    final cs = theme.colorScheme;
    return InfoCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Text(
            '每日统计',
            style: theme.textTheme.titleMedium?.copyWith(
              fontWeight: FontWeight.w600,
            ),
          ),
          const SizedBox(height: 6),
          if (data.daily.isEmpty)
            Text(
              '该周期内还没有每日统计。',
              style: theme.textTheme.bodySmall?.copyWith(
                color: cs.onSurfaceVariant,
              ),
            )
          else
            for (final day in data.daily)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 5),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    SizedBox(
                      width: 86,
                      child: Text(
                        formatDateOnly(day.date),
                        style: theme.textTheme.bodySmall?.copyWith(
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        '已服用 ${day.taken} · 漏服 ${day.missed} · 提醒 ${day.reminder} · 开盖 ${day.opened}',
                        style: theme.textTheme.bodySmall?.copyWith(height: 1.4),
                      ),
                    ),
                  ],
                ),
              ),
        ],
      ),
    );
  }
}
