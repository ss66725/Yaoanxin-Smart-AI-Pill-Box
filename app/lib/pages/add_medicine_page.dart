import 'package:material_ui/material_ui.dart';

import '../api/api_client.dart';
import '../app_state.dart';
import '../models.dart';
import '../widgets/reminder_times_editor.dart';
import '../widgets/state_views.dart';

/// 添加/编辑药品表单：name / spec / usage / slot / times（多个 HH:MM，闹钟式选择）。
///
/// 传入 [initial] 时进入编辑模式：预填全部字段，保存走 PATCH /api/medicines/{id}，
/// 保留原 id、启用状态和多时间；成功返回更新后的 [Medicine]。
class AddMedicinePage extends StatefulWidget {
  const AddMedicinePage({super.key, required this.appState, this.initial});

  final AppState appState;

  /// 为 null 表示新增；非 null 表示编辑已有药品。
  final Medicine? initial;

  bool get isEditing => initial != null;

  @override
  State<AddMedicinePage> createState() => _AddMedicinePageState();
}

class _AddMedicinePageState extends State<AddMedicinePage> {
  final GlobalKey<FormState> _formKey = GlobalKey<FormState>();
  late final TextEditingController _nameCtrl;
  late final TextEditingController _specCtrl;
  late final TextEditingController _usageCtrl;
  late final List<String> _times;
  late int _slot;

  bool _saving = false;
  String? _submitError;

  bool get _isEditing => widget.initial != null;

  @override
  void initState() {
    super.initState();
    final Medicine? initial = widget.initial;
    _nameCtrl = TextEditingController(text: initial?.name ?? '');
    _specCtrl = TextEditingController(text: initial?.spec ?? '');
    _usageCtrl = TextEditingController(text: initial?.usage ?? '');
    _times = <String>[...?initial?.times];
    _slot = initial?.slot ?? 1;
  }

  @override
  void dispose() {
    _nameCtrl.dispose();
    _specCtrl.dispose();
    _usageCtrl.dispose();
    super.dispose();
  }

  Future<void> _save() async {
    if (_saving) return;
    if (!(_formKey.currentState?.validate() ?? false)) return;
    setState(() {
      _saving = true;
      _submitError = null;
    });
    try {
      final Medicine saved;
      if (_isEditing) {
        saved = await widget.appState.api.updateMedicine(
          widget.initial!.id,
          name: _nameCtrl.text.trim(),
          spec: _specCtrl.text.trim(),
          usage: _usageCtrl.text.trim(),
          times: List<String>.from(_times),
          slot: _slot,
          active: widget.initial!.active,
        );
      } else {
        saved = await widget.appState.api.createMedicine(
          name: _nameCtrl.text.trim(),
          spec: _specCtrl.text.trim(),
          usage: _usageCtrl.text.trim(),
          times: List<String>.from(_times),
          slot: _slot,
          active: true,
        );
      }
      if (!mounted) return;
      Navigator.of(context).pop<Medicine>(saved);
    } on ApiException catch (e) {
      if (!mounted) return;
      setState(() {
        _saving = false;
        _submitError = '保存失败：${e.message}';
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _saving = false;
        _submitError = '保存失败：$e';
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final ColorScheme cs = theme.colorScheme;

    return Scaffold(
      appBar: AppBar(title: Text(_isEditing ? '编辑药品' : '添加药品')),
      body: SafeArea(
        child: Form(
          key: _formKey,
          child: ListView(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 28),
            children: <Widget>[
              Text(
                '药品名称必填；规格、用法请按医嘱或说明书填写（本 App 不做诊断和剂量建议）。'
                '给药品选一个仓位；提醒时间像闹钟一样逐个添加，不添加时间则只保存、不提醒。',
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
              const SizedBox(height: 16),
              DropdownButtonFormField<int>(
                key: const Key('add_slot_field'),
                // ignore: deprecated_member_use
                value: _slot,
                decoration: InputDecoration(
                  labelText: '所在仓位',
                  prefixIcon: const Icon(Icons.inventory_2_outlined),
                  helperText: '到点开仓/首页按钮会打开这个仓位；功放播报使用这里的仓位名称',
                  helperMaxLines: 2,
                ),
                items: <int>[1, 2, 3]
                    .map(
                      (int slot) => DropdownMenuItem<int>(
                        value: slot,
                        child: Text('${widget.appState.slotName(slot)}（$slot 号仓）'),
                      ),
                    )
                    .toList(growable: false),
                onChanged: _saving
                    ? null
                    : (int? value) => setState(() => _slot = value ?? 1),
              ),
              const SizedBox(height: 20),
              Row(
                children: <Widget>[
                  Expanded(
                    child: Text(
                      '服药提醒时间（可选）',
                      style: theme.textTheme.titleMedium?.copyWith(
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                  Text(
                    '每天重复',
                    style: theme.textTheme.labelMedium?.copyWith(
                      color: cs.onSurfaceVariant,
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 10),
              ReminderTimesEditor(
                times: _times,
                enabled: !_saving,
                addButtonKey: const Key('add_time_button'),
                emptyHint: '还没有提醒时间：只保存药品，不参与“下次服药”和提醒，也不会自动补 08:00。',
                onChanged: (List<String> next) {
                  setState(() {
                    _times
                      ..clear()
                      ..addAll(next);
                  });
                },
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
                    : Icon(_isEditing ? Icons.save_as_outlined : Icons.save_outlined),
                label: Text(
                  _saving
                      ? '正在保存…'
                      : (_isEditing ? '保存修改' : '保存药品'),
                ),
              ),
              const SizedBox(height: 8),
              Text(
                _isEditing
                    ? '保存会调用 PATCH /api/medicines/${widget.initial!.id}；原多时间、仓位与启用状态会一起保存。'
                    : '保存会调用 POST /api/medicines；成功后返回并刷新药品列表。',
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
