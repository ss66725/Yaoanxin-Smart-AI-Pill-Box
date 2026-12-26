import 'dart:typed_data';

import 'package:image_picker/image_picker.dart';
import 'package:material_ui/material_ui.dart';

import '../api/api_client.dart';
import '../app_state.dart';
import '../models.dart';
import '../widgets/reminder_times_editor.dart';
import '../widgets/state_views.dart';

/// 拍照识药：相机/相册选图 → POST /api/vision → 可编辑 name/spec/usage → 确认后 POST /api/medicines。
class VisionPage extends StatefulWidget {
  const VisionPage({super.key, required this.appState});

  final AppState appState;

  @override
  State<VisionPage> createState() => _VisionPageState();
}

class _VisionPageState extends State<VisionPage> {
  final TextEditingController _nameCtrl = TextEditingController();
  final TextEditingController _specCtrl = TextEditingController();
  final TextEditingController _usageCtrl = TextEditingController();
  final List<String> _times = <String>[];
  int _slot = 1;

  Uint8List? _imageBytes;
  String _imageName = 'medicine.jpg';
  String _contentType = 'image/jpeg';

  bool _picking = false;
  bool _recognizing = false;
  bool _saving = false;

  VisionResult? _result;
  String? _error;
  String? _errorRaw;
  String? _formError;

  @override
  void dispose() {
    _nameCtrl.dispose();
    _specCtrl.dispose();
    _usageCtrl.dispose();
    super.dispose();
  }

  /// 根据图片魔数确定文件名/类型，保证发给网关的字段是 jpg/png/webp 之一。
  ({String fileName, String contentType}) _describeImage(Uint8List b) {
    if (b.length >= 8 &&
        b[0] == 0x89 &&
        b[1] == 0x50 &&
        b[2] == 0x4E &&
        b[3] == 0x47) {
      return (fileName: 'medicine.png', contentType: 'image/png');
    }
    if (b.length >= 12 &&
        b[0] == 0x52 &&
        b[1] == 0x49 &&
        b[2] == 0x46 &&
        b[3] == 0x46 &&
        b[8] == 0x57 &&
        b[9] == 0x45 &&
        b[10] == 0x42 &&
        b[11] == 0x50) {
      return (fileName: 'medicine.webp', contentType: 'image/webp');
    }
    return (fileName: 'medicine.jpg', contentType: 'image/jpeg');
  }

  Future<void> _pickImage(ImageSource source) async {
    if (_picking || _recognizing || _saving) return;
    setState(() {
      _picking = true;
      _error = null;
      _errorRaw = null;
      _formError = null;
    });
    try {
      final XFile? file = await ImagePicker().pickImage(
        source: source,
        maxWidth: 1600,
        imageQuality: 85,
        preferredCameraDevice: CameraDevice.rear,
      );
      if (file == null) {
        if (mounted) setState(() => _picking = false);
        return;
      }
      final bytes = await file.readAsBytes();
      if (!mounted) return;
      if (bytes.isEmpty) {
        setState(() {
          _picking = false;
          _error = '选到的图片是空的，请重新拍照或选择。';
        });
        return;
      }
      if (bytes.length > ApiClient.maxVisionBytes) {
        setState(() {
          _picking = false;
          _error =
              '图片过大（${(bytes.length / 1024 / 1024).toStringAsFixed(1)} MB），契约要求不超过 8 MB，请重新拍照或选择更小的图片。';
        });
        return;
      }
      final desc = _describeImage(bytes);
      setState(() {
        _picking = false;
        _imageBytes = bytes;
        _imageName = desc.fileName;
        _contentType = desc.contentType;
        _result = null;
        _error = null;
        _errorRaw = null;
        _formError = null;
        _nameCtrl.clear();
        _specCtrl.clear();
        _usageCtrl.clear();
        _times.clear();
        _slot = 1;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _picking = false;
        _error = source == ImageSource.camera
            ? '打开相机失败：$e\n请确认设备有可用相机并允许相机权限，也可以改用“从相册选择”。'
            : '选择图片失败：$e';
      });
    }
  }

  Future<void> _recognize() async {
    final bytes = _imageBytes;
    if (bytes == null || _recognizing || _saving) return;
    setState(() {
      _recognizing = true;
      _result = null;
      _error = null;
      _errorRaw = null;
      _formError = null;
    });
    try {
      final result = await widget.appState.api.recognizeMedicine(
        bytes,
        filename: _imageName,
        contentType: _contentType,
      );
      if (!mounted) return;
      setState(() {
        _recognizing = false;
        _result = result;
        _nameCtrl.text = result.name?.trim() ?? '';
        _specCtrl.text = result.spec?.trim() ?? '';
        _usageCtrl.text = result.usage?.trim() ?? '';
      });
    } on ApiException catch (e) {
      if (!mounted) return;
      setState(() {
        _recognizing = false;
        _error = e.message;
        _errorRaw = e.raw;
      });
    }
  }

  Future<void> _save() async {
    if (_saving) return;
    final name = _nameCtrl.text.trim();
    if (name.isEmpty) {
      setState(() => _formError = '药品名称必填：AI 看不清的字段不会编造，请手动填写后再保存。');
      return;
    }
    setState(() {
      _saving = true;
      _formError = null;
    });
    try {
      final created = await widget.appState.api.createMedicine(
        name: name,
        spec: _specCtrl.text.trim(),
        usage: _usageCtrl.text.trim(),
        times: List<String>.from(_times),
        slot: _slot,
        active: true,
      );
      if (!mounted) return;
      Navigator.of(context).pop<Medicine>(created);
    } on ApiException catch (e) {
      if (!mounted) return;
      setState(() {
        _saving = false;
        _formError = '保存失败：${e.message}';
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final bytes = _imageBytes;
    final busy = _picking || _recognizing || _saving;

    return Scaffold(
      appBar: AppBar(title: const Text('拍照识药')),
      body: SafeArea(
        child: ListView(
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 28),
          children: <Widget>[
            BannerMessage(
              icon: Icons.privacy_tip_outlined,
              text:
                  '拍一张药盒正面或药片标签的清晰照片，App 只把图片发给电脑端网关（POST /api/vision）。'
                  'AI 结果仅作参考，不做诊断/剂量建议；看不清的字段会留空，必须由你核对后再确认保存。',
            ),
            const SizedBox(height: 12),
            InfoCard(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: <Widget>[
                  if (bytes == null) ...<Widget>[
                    EmptyView(
                      icon: Icons.add_a_photo_outlined,
                      title: '还没有选择图片',
                      message: '拍照或从相册选择（jpg / png / webp，≤ 8 MB）。',
                      action: Wrap(
                        alignment: WrapAlignment.center,
                        spacing: 8,
                        runSpacing: 8,
                        children: <Widget>[
                          FilledButton.icon(
                            key: const Key('vision_camera_button'),
                            onPressed: _picking
                                ? null
                                : () => _pickImage(ImageSource.camera),
                            icon: const Icon(Icons.photo_camera_outlined),
                            label: const Text('拍照'),
                          ),
                          OutlinedButton.icon(
                            key: const Key('vision_gallery_button'),
                            onPressed: _picking
                                ? null
                                : () => _pickImage(ImageSource.gallery),
                            icon: const Icon(Icons.photo_library_outlined),
                            label: const Text('从相册选择'),
                          ),
                        ],
                      ),
                    ),
                  ] else ...<Widget>[
                    ClipRRect(
                      borderRadius: BorderRadius.circular(12),
                      child: Image.memory(
                        bytes,
                        height: 200,
                        width: double.infinity,
                        fit: BoxFit.contain,
                        errorBuilder:
                            (
                              BuildContext context,
                              Object error,
                              StackTrace? stackTrace,
                            ) {
                              return Container(
                                height: 120,
                                alignment: Alignment.center,
                                color: cs.surfaceContainerHighest,
                                child: const Text('图片预览不可用，但仍可尝试识别'),
                              );
                            },
                      ),
                    ),
                    const SizedBox(height: 8),
                    Text(
                      '已选图片：$_imageName · ${(bytes.length / 1024).toStringAsFixed(0)} KB',
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: cs.onSurfaceVariant,
                      ),
                    ),
                    const SizedBox(height: 10),
                    Row(
                      children: <Widget>[
                        Expanded(
                          child: OutlinedButton.icon(
                            key: const Key('vision_camera_button'),
                            onPressed: busy
                                ? null
                                : () => _pickImage(ImageSource.camera),
                            icon: const Icon(Icons.photo_camera_outlined),
                            label: const Text('重新拍照'),
                          ),
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: OutlinedButton.icon(
                            key: const Key('vision_gallery_button'),
                            onPressed: busy
                                ? null
                                : () => _pickImage(ImageSource.gallery),
                            icon: const Icon(Icons.photo_library_outlined),
                            label: const Text('从相册换一张'),
                          ),
                        ),
                      ],
                    ),
                  ],
                  if (_picking) ...<Widget>[
                    const SizedBox(height: 10),
                    const LinearProgressIndicator(),
                  ],
                ],
              ),
            ),
            if (bytes != null) ...<Widget>[
              const SizedBox(height: 12),
              FilledButton.icon(
                key: const Key('vision_recognize_button'),
                onPressed: busy ? null : _recognize,
                icon: _recognizing
                    ? const SizedBox(
                        width: 18,
                        height: 18,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : const Icon(Icons.auto_awesome),
                label: Text(
                  _recognizing
                      ? 'AI 识别中，最多等待 60 秒…'
                      : ((_result == null && _error == null) ? '开始识别' : '重新识别'),
                ),
              ),
            ],
            if (_recognizing) ...<Widget>[
              const SizedBox(height: 12),
              const InfoCard(
                child: Row(
                  children: <Widget>[
                    SizedBox(
                      width: 24,
                      height: 24,
                      child: CircularProgressIndicator(strokeWidth: 2.5),
                    ),
                    SizedBox(width: 12),
                    Expanded(child: Text('正在上传图片并等待识别结果（POST /api/vision）…')),
                  ],
                ),
              ),
            ],
            if (_error != null) ...<Widget>[
              const SizedBox(height: 12),
              ErrorView(
                title: '识别失败',
                message: _error!,
                onRetry: _imageBytes == null || _recognizing
                    ? null
                    : _recognize,
                retryLabel: '重试识别',
              ),
              if ((_errorRaw ?? '').trim().isNotEmpty) ...<Widget>[
                const SizedBox(height: 8),
                InfoCard(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 12,
                    vertical: 4,
                  ),
                  child: ExpansionTile(
                    tilePadding: EdgeInsets.zero,
                    title: const Text('查看模型原始输出（raw）'),
                    children: <Widget>[
                      Padding(
                        padding: const EdgeInsets.only(bottom: 12),
                        child: SelectableText(
                          _errorRaw!.trim(),
                          style: theme.textTheme.bodySmall?.copyWith(
                            height: 1.45,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ],
            if (_result != null) ...<Widget>[
              const SizedBox(height: 12),
              BannerMessage(
                icon: _result!.hasAnyField
                    ? Icons.fact_check_outlined
                    : Icons.help_outline,
                text: _result!.hasAnyField
                    ? '识别完成（need_confirm=${_result!.needConfirm}）：请逐项核对、按说明书或医嘱修改，确认后才会保存到药品库。'
                    : 'AI 没能识别出药名/规格/用法（图片可能不清晰或不是药品标签）。请手动填写，看不清的字段不要猜。',
                background: _result!.hasAnyField ? null : cs.tertiaryContainer,
                foreground: _result!.hasAnyField
                    ? null
                    : cs.onTertiaryContainer,
              ),
              const SizedBox(height: 12),
              InfoCard(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: <Widget>[
                    Text(
                      '识别结果（可编辑）',
                      style: theme.textTheme.titleMedium?.copyWith(
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    const SizedBox(height: 12),
                    TextField(
                      key: const Key('vision_name_field'),
                      controller: _nameCtrl,
                      enabled: !_saving,
                      textInputAction: TextInputAction.next,
                      decoration: const InputDecoration(
                        labelText: '药品名称 *',
                        hintText: '例如：阿司匹林肠溶片',
                        prefixIcon: Icon(Icons.medication_outlined),
                      ),
                    ),
                    const SizedBox(height: 12),
                    TextField(
                      key: const Key('vision_spec_field'),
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
                    TextField(
                      key: const Key('vision_usage_field'),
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
                    const SizedBox(height: 12),
                    DropdownButtonFormField<int>(
                      key: const Key('vision_slot_field'),
                      // ignore: deprecated_member_use
                      value: _slot,
                      decoration: const InputDecoration(
                        labelText: '所在仓位',
                        prefixIcon: Icon(Icons.inventory_2_outlined),
                        helperText: '开仓时功放会播报这个仓位的名称；可在首页“仓位管理”改名',
                      ),
                      items: <int>[1, 2, 3]
                          .map(
                            (int slot) => DropdownMenuItem<int>(
                              value: slot,
                              child: Text(
                                '${widget.appState.slotName(slot)}（$slot 号仓）',
                              ),
                            ),
                          )
                          .toList(growable: false),
                      onChanged: _saving
                          ? null
                          : (int? value) => setState(() => _slot = value ?? 1),
                    ),
                    const SizedBox(height: 16),
                    Text(
                      '服药提醒时间（可选）',
                      style: theme.textTheme.titleMedium?.copyWith(
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    const SizedBox(height: 8),
                    ReminderTimesEditor(
                      key: const Key('vision_times_editor'),
                      times: _times,
                      enabled: !_saving,
                      addButtonKey: const Key('vision_time_add_button'),
                      emptyHint: '还没有提醒时间：只保存药品，不参与“下次服药”和提醒。',
                      onChanged: (List<String> next) {
                        setState(() {
                          _times
                            ..clear()
                            ..addAll(next);
                        });
                      },
                    ),
                  ],
                ),
              ),
              if ((_result!.raw ?? '').trim().isNotEmpty) ...<Widget>[
                const SizedBox(height: 8),
                InfoCard(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 12,
                    vertical: 4,
                  ),
                  child: ExpansionTile(
                    tilePadding: EdgeInsets.zero,
                    title: const Text('查看模型原始输出（raw）'),
                    children: <Widget>[
                      Padding(
                        padding: const EdgeInsets.only(bottom: 12),
                        child: SelectableText(
                          _result!.raw!.trim(),
                          style: theme.textTheme.bodySmall?.copyWith(
                            height: 1.45,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ],
              if (_formError != null) ...<Widget>[
                const SizedBox(height: 12),
                BannerMessage(
                  icon: Icons.error_outline,
                  text: _formError!,
                  background: cs.errorContainer,
                  foreground: cs.onErrorContainer,
                ),
              ],
              const SizedBox(height: 12),
              FilledButton.icon(
                key: const Key('vision_save_button'),
                onPressed: _saving ? null : _save,
                icon: _saving
                    ? const SizedBox(
                        width: 18,
                        height: 18,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : const Icon(Icons.save_outlined),
                label: Text(_saving ? '正在保存…' : '确认并保存到药品库'),
              ),
              const SizedBox(height: 6),
              Text(
                '保存会调用 POST /api/medicines，把上面填写的内容写入网关药品库。',
                style: theme.textTheme.bodySmall?.copyWith(
                  color: cs.onSurfaceVariant,
                ),
                textAlign: TextAlign.center,
              ),
            ],
          ],
        ),
      ),
    );
  }
}
