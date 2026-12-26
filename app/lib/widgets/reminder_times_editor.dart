import 'package:material_ui/material_ui.dart';

import 'alarm_time_picker.dart';

/// 提醒时间编辑器：像手机闹钟一样「一行一个时间」，点“添加提醒时间”用上下滑动滚轮选择
/// （可切到「键盘输入」）。不再使用时钟表盘式 TimePicker。
///
/// - 每个时间每天重复（药品计划目前都是每日计划，不单独做周几选择）；
/// - 多个时间按升序显示，每行可删除；
/// - 不添加时间 = 只保存药品、不参与提醒（不默认补 08:00）。
class ReminderTimesEditor extends StatelessWidget {
  const ReminderTimesEditor({
    super.key,
    required this.times,
    required this.onChanged,
    this.enabled = true,
    this.addButtonKey = const Key('reminder_time_add_button'),
    this.emptyHint = '还没有提醒时间：只保存药品，不参与提醒。',
  });

  final List<String> times;
  final ValueChanged<List<String>> onChanged;
  final bool enabled;
  final Key addButtonKey;
  final String emptyHint;

  Future<void> _addTime(BuildContext context) async {
    if (!enabled) return;
    final TimeOfDay? picked = await showAlarmTimePicker(
      context,
      initialTime: TimeOfDay.now(),
      title: '选择服药提醒时间',
    );
    if (picked == null) return;
    if (!context.mounted) return;
    final String value =
        '${picked.hour.toString().padLeft(2, '0')}:${picked.minute.toString().padLeft(2, '0')}';
    if (times.contains(value)) {
      ScaffoldMessenger.maybeOf(context)?.showSnackBar(
        SnackBar(content: Text('$value 已经在提醒时间里了')),
      );
      return;
    }
    final List<String> next = <String>[...times, value]..sort();
    onChanged(next);
  }

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final ColorScheme cs = theme.colorScheme;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        if (times.isEmpty)
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 14),
            decoration: BoxDecoration(
              color: cs.surfaceContainerHighest.withValues(alpha: 0.45),
              borderRadius: BorderRadius.circular(14),
            ),
            child: Text(
              emptyHint,
              style: theme.textTheme.bodySmall?.copyWith(
                color: cs.onSurfaceVariant,
                height: 1.4,
              ),
            ),
          )
        else
          Container(
            decoration: BoxDecoration(
              color: cs.surfaceContainerHighest.withValues(alpha: 0.45),
              borderRadius: BorderRadius.circular(14),
            ),
            child: Column(
              children: <Widget>[
                for (int i = 0; i < times.length; i++) ...<Widget>[
                  if (i > 0) Divider(height: 1, color: cs.outlineVariant.withValues(alpha: 0.4)),
                  Padding(
                    key: ValueKey<String>('reminder_time_row_${times[i]}'),
                    padding: const EdgeInsets.fromLTRB(14, 8, 6, 8),
                    child: Row(
                      children: <Widget>[
                        Icon(Icons.alarm, color: cs.primary, size: 22),
                        const SizedBox(width: 10),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: <Widget>[
                              Text(
                                times[i],
                                style: theme.textTheme.headlineSmall?.copyWith(
                                  fontWeight: FontWeight.w700,
                                ),
                              ),
                              Text(
                                '每天',
                                style: theme.textTheme.bodySmall?.copyWith(
                                  color: cs.onSurfaceVariant,
                                ),
                              ),
                            ],
                          ),
                        ),
                        IconButton(
                          key: ValueKey<String>('reminder_time_remove_${times[i]}'),
                          tooltip: '删除 ${times[i]}',
                          onPressed: enabled
                              ? () => onChanged(<String>[...times]..remove(times[i]))
                              : null,
                          icon: const Icon(Icons.close),
                        ),
                      ],
                    ),
                  ),
                ],
              ],
            ),
          ),
        const SizedBox(height: 10),
        OutlinedButton.icon(
          key: addButtonKey,
          onPressed: enabled ? () => _addTime(context) : null,
          icon: const Icon(Icons.add_alarm),
          label: const Text('添加提醒时间'),
        ),
        const SizedBox(height: 6),
        Text(
          '像手机闹钟一样添加多个时间：上下滑动选时/分，也可切「键盘输入」；每天按这些时间提醒。'
          '不添加时间则只保存、不提醒。',
          style: theme.textTheme.bodySmall?.copyWith(color: cs.onSurfaceVariant, height: 1.4),
        ),
      ],
    );
  }
}
