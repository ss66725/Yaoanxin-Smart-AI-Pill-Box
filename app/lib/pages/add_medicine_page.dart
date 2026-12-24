import 'package:material_ui/material_ui.dart';

import '../api/api_client.dart';
import '../app_state.dart';
import '../models.dart';
import '../widgets/state_views.dart';

/// 添加药品表单：name（必填）/ spec / usage / times（多个 HH:MM）。
class AddMedicinePage extends StatefulWidget {
  const AddMedicinePage({super.key, required this.appState});

  final AppState appState;

  @override
  State<AddMedicinePage> createState() => _AddMedicinePageState();
}

class _AddMedicinePageState extends State<AddMedicinePage> {
  final GlobalKey<FormState> _formKey = GlobalKey<FormState>();
  final TextEditingController _nameCtrl = TextEditingController();
  final TextEditingController _specCtrl = TextEditingController();
  final TextEditingController _usageCtrl = TextEditingController();
  final List<String> _times = <String>[];

  bool _saving = false;
  String? _submitError;

  @override
  void dispose() {
    _nameCtrl.dispose();
    _specCtrl.dispose();
    _usageCtrl.dispose();
    super.dispose();
  }

  Future<void> _addTime() async {
    if (_saving) return;
    final picked = await showTimePicker(
      context: context,
      initialTime: TimeOfDay.now(),
      helpText: '选择服药时间（24 小时制）',
      cancelText: '取消',
      confirmText: '确定',
      builder: (BuildContext ctx, Widget? child) {
        return MediaQuery(
          data: MediaQuery.of(ctx).copyWith(alwaysUse24HourFormat: true),
          child: child ?? const SizedBox.shrink(),
        );
      },
    );
    if (picked == null || !mounted) return;
    final value =
        '${picked.hour.toString().padLeft(2, '0')}:${picked.minute.toString().padLeft(2, '0')}';
    setState(() {
      if (!_times.contains(value)) {
        _times.add(value);
        _times.sort();
      }
    });
  }

  Future<void> _save() async {
    if (_saving) return;
    if (!(_formKey.currentState?.validate() ?? false)) return;
    setState(() {
      _saving = true;
      _submitError = null;
    });
    try {
      final created = await widget.appState.api.createMedicine(
        name: _nameCtrl.text.trim(),
        spec: _specCtrl.text.trim(),
        usage: _usageCtrl.text.trim(),
        times: List<String>.from(_times),
        active: true,
      );
      if (!mounted) return;
      Navigator.of(context).pop<Medicine>(created);
    } on ApiException catch (e) {
      if (!mounted) return;
      setState(() {
        _saving = false;
        _submitError = '保存失败：${e.message}';
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;

    return Scaffold(
      appBar: AppBar(title: const Text('添加药品')),
      body: SafeArea(
        child: Form(
          key: _formKey,
          child: ListView(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 28),
            children: <Widget>[
              Text(
                '药品名称必填；规格、用法请按医嘱或说明书填写（本 App 不做诊断和剂量建议）。'
                '服药时间用 24 小时制 HH:MM，可添加多个；不添加时间则只保存、不参与提醒（不会默认设置 08:00）。',
                style: theme.textTheme.bodySmall?.copyWith(
                  color: cs.onSurfaceVariant,
                  height: 1.45,
                ),
              ),
              const SizedBox(height: 14),
              TextFormField(
                key: const Key('add_name_field'),
                controller: _nameCtrl,
                enabled: !_saving,
                textInputAction: TextInputAction.next,
                decoration: const InputDecoration(
                  labelText: '药品名称 *',
                  hintText: '例如：阿司匹林肠溶片',
                  prefixIcon: Icon(Icons.medication_outlined),
                ),
                validator: (String? v) =>
                    (v == null || v.trim().isEmpty) ? '请输入药品名称' : null,
              ),
              const SizedBox(height: 12),
              TextFormField(
                key: const Key('add_spec_field'),
                controller: _specCtrl,
                enabled: !_saving,
                textInputAction: TextInputAction.next,
                decoration: const InputDecoration(
                  labelText: '规格',
                  hintText: '例如：100mg',
                  prefixIcon: Icon(Icons.straighten_outlined),
                ),
              ),
              const SizedBox(height: 12),
              TextFormField(
                key: const Key('add_usage_field'),
                controller: _usageCtrl,
                enabled: !_saving,
                minLines: 1,
                maxLines: 3,
                decoration: const InputDecoration(
                  labelText: '用法用量（请按医嘱）',
                  hintText: '例如：每日一次，每次 1 片',
                  prefixIcon: Icon(Icons.description_outlined),
                ),
              ),
              const SizedBox(height: 18),
              Row(
                children: <Widget>[
                  Expanded(
                    child: Text(
                      '服药时间（可选）',
                      style: theme.textTheme.titleMedium?.copyWith(
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                  OutlinedButton.icon(
                    key: const Key('add_time_button'),
                    onPressed: _saving ? null : _addTime,
                    icon: const Icon(Icons.add_alarm),
                    label: const Text('添加时间'),
                  ),
                ],
              ),
              const SizedBox(height: 10),
              if (_times.isEmpty)
                Text(
                  '还没有添加时间：只保存药品，不参与“下次服药”和提醒，也不会自动补一个默认时间。',
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: cs.onSurfaceVariant,
                  ),
                )
              else
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: <Widget>[
                    for (final t in _times)
                      InputChip(
                        label: Text(t),
                        avatar: const Icon(Icons.schedule, size: 16),
                        onDeleted: _saving
                            ? null
                            : () => setState(() => _times.remove(t)),
                        deleteButtonTooltipMessage: '移除 $t',
                      ),
                  ],
                ),
              const SizedBox(height: 6),
              Text(
                '提示：时间须为 00:00–23:59 的 HH:MM（用上方“添加时间”选择）；在拍照识药页手动输入时间时，也支持全角数字/冒号。',
                style: theme.textTheme.bodySmall?.copyWith(
                  color: cs.onSurfaceVariant,
                ),
              ),
              if (_submitError != null) ...<Widget>[
                const SizedBox(height: 12),
                BannerMessage(
                  icon: Icons.error_outline,
                  text: _submitError!,
                  background: cs.errorContainer,
                  foreground: cs.onErrorContainer,
                ),
              ],
              const SizedBox(height: 16),
              FilledButton.icon(
                key: const Key('add_save_button'),
                onPressed: _saving ? null : _save,
                icon: _saving
                    ? const SizedBox(
                        width: 18,
                        height: 18,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : const Icon(Icons.save_outlined),
                label: Text(_saving ? '正在保存…' : '保存药品'),
              ),
              const SizedBox(height: 8),
              Text(
                '保存会调用 POST /api/medicines；成功后返回并刷新药品列表。',
                style: theme.textTheme.bodySmall?.copyWith(
                  color: cs.onSurfaceVariant,
                ),
                textAlign: TextAlign.center,
              ),
            ],
          ),
        ),
      ),
    );
  }
}
