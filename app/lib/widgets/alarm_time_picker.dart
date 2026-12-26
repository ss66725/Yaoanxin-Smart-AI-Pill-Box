import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

/// 类似手机闹钟编辑的上下滑动时间选择器（小时/分钟双滚轮）。
///
/// - 默认滚轮模式：上下滑动小时、分钟，选中的一行用高亮带标出；
/// - 点「键盘输入」可切到两个数字输入框（保留 24 小时制键盘输入方式）；
/// - 点「滑动选择」切回滚轮，当前选中的时间会带回滚轮；
/// - 点「确定」返回 [TimeOfDay]，取消/下滑关闭返回 null。
Future<TimeOfDay?> showAlarmTimePicker(
  BuildContext context, {
  TimeOfDay? initialTime,
  String title = '选择提醒时间',
}) {
  final TimeOfDay initial = initialTime ?? TimeOfDay.now();
  return showModalBottomSheet<TimeOfDay>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    showDragHandle: true,
    builder: (BuildContext sheetContext) => _AlarmTimePickerSheet(
      initialHour: initial.hour,
      initialMinute: initial.minute,
      title: title,
    ),
  );
}

class _AlarmTimePickerSheet extends StatefulWidget {
  const _AlarmTimePickerSheet({
    required this.initialHour,
    required this.initialMinute,
    required this.title,
  });

  final int initialHour;
  final int initialMinute;
  final String title;

  @override
  State<_AlarmTimePickerSheet> createState() => _AlarmTimePickerSheetState();
}

class _AlarmTimePickerSheetState extends State<_AlarmTimePickerSheet> {
  late int _hour;
  late int _minute;
  late FixedExtentScrollController _hourScroll;
  late FixedExtentScrollController _minuteScroll;
  late final TextEditingController _hourText;
  late final TextEditingController _minuteText;
  bool _keyboardMode = false;
  String? _inputError;

  static String _two(int value) => value.toString().padLeft(2, '0');

  @override
  void initState() {
    super.initState();
    _hour = widget.initialHour.clamp(0, 23);
    _minute = widget.initialMinute.clamp(0, 59);
    _hourScroll = FixedExtentScrollController(initialItem: _hour);
    _minuteScroll = FixedExtentScrollController(initialItem: _minute);
    _hourText = TextEditingController(text: _two(_hour));
    _minuteText = TextEditingController(text: _two(_minute));
  }

  @override
  void dispose() {
    _hourScroll.dispose();
    _minuteScroll.dispose();
    _hourText.dispose();
    _minuteText.dispose();
    super.dispose();
  }

  TimeOfDay? _readKeyboard() {
    final int? hour = int.tryParse(_hourText.text.trim());
    final int? minute = int.tryParse(_minuteText.text.trim());
    if (hour == null || minute == null) return null;
    if (hour < 0 || hour > 23 || minute < 0 || minute > 59) return null;
    return TimeOfDay(hour: hour, minute: minute);
  }

  void _toggleMode() {
    if (_keyboardMode) {
      final TimeOfDay? typed = _readKeyboard();
      if (typed == null) {
        setState(() => _inputError = '请输入有效时间：小时 00–23，分钟 00–59');
        return;
      }
      _hour = typed.hour;
      _minute = typed.minute;
      // 回到滚轮模式时把当前值作为滚轮初始值，避免再从旧位置开始。
      _hourScroll.dispose();
      _minuteScroll.dispose();
      _hourScroll = FixedExtentScrollController(initialItem: _hour);
      _minuteScroll = FixedExtentScrollController(initialItem: _minute);
      setState(() {
        _keyboardMode = false;
        _inputError = null;
      });
    } else {
      _hourText.text = _two(_hour);
      _minuteText.text = _two(_minute);
      setState(() {
        _keyboardMode = true;
        _inputError = null;
      });
    }
  }

  void _confirm() {
    if (_keyboardMode) {
      final TimeOfDay? typed = _readKeyboard();
      if (typed == null) {
        setState(() => _inputError = '请输入有效时间：小时 00–23，分钟 00–59');
        return;
      }
      Navigator.of(context).pop(typed);
      return;
    }
    Navigator.of(context).pop(TimeOfDay(hour: _hour, minute: _minute));
  }

  Widget _numberWheel({
    required Key key,
    required int count,
    required int selected,
    required FixedExtentScrollController controller,
    required ValueChanged<int> onChanged,
    required String semanticLabel,
  }) {
    final ThemeData theme = Theme.of(context);
    final ColorScheme cs = theme.colorScheme;
    return Semantics(
      label: semanticLabel,
      child: SizedBox(
        width: 84,
        height: 198,
        child: ListWheelScrollView.useDelegate(
          key: key,
          controller: controller,
          itemExtent: 44,
          diameterRatio: 1.8,
          perspective: 0.002,
          squeeze: 1.05,
          physics: const FixedExtentScrollPhysics(),
          onSelectedItemChanged: onChanged,
          childDelegate: ListWheelChildBuilderDelegate(
            childCount: count,
            builder: (BuildContext context, int index) {
              final bool isSelected = index == selected;
              return Center(
                child: Text(
                  _two(index),
                  style: isSelected
                      ? theme.textTheme.headlineMedium?.copyWith(
                          fontWeight: FontWeight.w700,
                          color: cs.primary,
                        )
                      : theme.textTheme.titleMedium?.copyWith(
                          color: cs.onSurfaceVariant.withValues(alpha: 0.65),
                        ),
                ),
              );
            },
          ),
        ),
      ),
    );
  }

  Widget _buildWheels(ThemeData theme) {
    final ColorScheme cs = theme.colorScheme;
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        SizedBox(
          height: 198,
          child: Stack(
            alignment: Alignment.center,
            children: <Widget>[
              IgnorePointer(
                child: Container(
                  height: 46,
                  margin: const EdgeInsets.symmetric(horizontal: 28),
                  decoration: BoxDecoration(
                    color: cs.primaryContainer.withValues(alpha: 0.55),
                    borderRadius: BorderRadius.circular(12),
                  ),
                ),
              ),
              Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: <Widget>[
                  _numberWheel(
                    key: const Key('time_wheel_hour'),
                    count: 24,
                    selected: _hour,
                    controller: _hourScroll,
                    semanticLabel: '小时',
                    onChanged: (int value) {
                      if (_hour == value) return;
                      setState(() => _hour = value);
                    },
                  ),
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 8),
                    child: Text(
                      ':',
                      style: theme.textTheme.headlineMedium?.copyWith(
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ),
                  _numberWheel(
                    key: const Key('time_wheel_minute'),
                    count: 60,
                    selected: _minute,
                    controller: _minuteScroll,
                    semanticLabel: '分钟',
                    onChanged: (int value) {
                      if (_minute == value) return;
                      setState(() => _minute = value);
                    },
                  ),
                ],
              ),
            ],
          ),
        ),
        const SizedBox(height: 2),
        Row(
          mainAxisAlignment: MainAxisAlignment.center,
          children: <Widget>[
            SizedBox(
              width: 84,
              child: Center(
                child: Text(
                  '时',
                  style: theme.textTheme.labelMedium?.copyWith(
                    color: theme.colorScheme.onSurfaceVariant,
                  ),
                ),
              ),
            ),
            const SizedBox(width: 32),
            SizedBox(
              width: 84,
              child: Center(
                child: Text(
                  '分',
                  style: theme.textTheme.labelMedium?.copyWith(
                    color: theme.colorScheme.onSurfaceVariant,
                  ),
                ),
              ),
            ),
          ],
        ),
      ],
    );
  }

  Widget _buildKeyboardInputs(ThemeData theme) {
    final ColorScheme cs = theme.colorScheme;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 12),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: <Widget>[
              SizedBox(
                width: 88,
                child: TextField(
                  key: const Key('time_picker_hour_input'),
                  controller: _hourText,
                  autofocus: true,
                  enabled: true,
                  keyboardType: TextInputType.number,
                  textAlign: TextAlign.center,
                  maxLength: 2,
                  inputFormatters: <TextInputFormatter>[
                    FilteringTextInputFormatter.digitsOnly,
                  ],
                  style: theme.textTheme.headlineSmall,
                  onChanged: (_) {
                    if (_inputError != null) {
                      setState(() => _inputError = null);
                    }
                  },
                  decoration: const InputDecoration(
                    counterText: '',
                    hintText: '00',
                    helperText: '小时 00–23',
                  ),
                ),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(10, 0, 10, 18),
                child: Text(
                  ':',
                  style: theme.textTheme.headlineMedium?.copyWith(
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
              SizedBox(
                width: 88,
                child: TextField(
                  key: const Key('time_picker_minute_input'),
                  controller: _minuteText,
                  keyboardType: TextInputType.number,
                  textAlign: TextAlign.center,
                  maxLength: 2,
                  inputFormatters: <TextInputFormatter>[
                    FilteringTextInputFormatter.digitsOnly,
                  ],
                  style: theme.textTheme.headlineSmall,
                  onChanged: (_) {
                    if (_inputError != null) {
                      setState(() => _inputError = null);
                    }
                  },
                  onSubmitted: (_) => _confirm(),
                  decoration: const InputDecoration(
                    counterText: '',
                    hintText: '00',
                    helperText: '分钟 00–59',
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 6),
          Text(
            '键盘输入同样使用 24 小时制；点「滑动选择」可切回滚轮。',
            style: theme.textTheme.bodySmall?.copyWith(
              color: cs.onSurfaceVariant,
              height: 1.4,
            ),
            textAlign: TextAlign.center,
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final ColorScheme cs = theme.colorScheme;
    return Padding(
      padding: EdgeInsets.fromLTRB(
        20,
        0,
        20,
        16 + MediaQuery.of(context).viewInsets.bottom,
      ),
      child: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            Row(
              children: <Widget>[
                Expanded(
                  child: Text(
                    widget.title,
                    style: theme.textTheme.titleLarge?.copyWith(
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
                TextButton.icon(
                  key: const Key('time_picker_mode_toggle'),
                  onPressed: _toggleMode,
                  icon: Icon(
                    _keyboardMode
                        ? Icons.touch_app_outlined
                        : Icons.keyboard_outlined,
                    size: 18,
                  ),
                  label: Text(_keyboardMode ? '滑动选择' : '键盘输入'),
                ),
              ],
            ),
            const SizedBox(height: 2),
            Text(
              _keyboardMode
                  ? '直接输入 24 小时制的时间（例如 07:35）'
                  : '上下滑动选择小时和分钟；每天重复',
              style: theme.textTheme.bodySmall?.copyWith(
                color: cs.onSurfaceVariant,
                height: 1.4,
              ),
            ),
            const SizedBox(height: 4),
            if (_keyboardMode)
              _buildKeyboardInputs(theme)
            else
              _buildWheels(theme),
            if (_inputError != null) ...<Widget>[
              const SizedBox(height: 6),
              Text(
                _inputError!,
                key: const Key('time_picker_error'),
                style: theme.textTheme.bodySmall?.copyWith(
                  color: cs.error,
                  fontWeight: FontWeight.w600,
                ),
                textAlign: TextAlign.center,
              ),
            ],
            const SizedBox(height: 12),
            Row(
              children: <Widget>[
                Expanded(
                  child: OutlinedButton(
                    key: const Key('time_picker_cancel'),
                    onPressed: () => Navigator.of(context).pop(),
                    child: const Text('取消'),
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: FilledButton(
                    key: const Key('time_picker_confirm'),
                    onPressed: _confirm,
                    child: const Text('确定'),
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}
