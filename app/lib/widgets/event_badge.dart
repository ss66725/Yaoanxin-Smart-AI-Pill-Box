import 'package:material_ui/material_ui.dart';

import '../utils/format_utils.dart';

/// 事件类型徽标：已服用 / 漏服 / 提醒 / 开盖，带中文标签与语义色。
class EventTypeBadge extends StatelessWidget {
  const EventTypeBadge({super.key, required this.type, this.labelOverride});

  final String type;
  final String? labelOverride;

  static ({Color background, Color foreground}) colorsOf(ColorScheme cs, String type) {
    switch (type) {
      case 'taken':
        return (background: cs.primaryContainer, foreground: cs.onPrimaryContainer);
      case 'missed':
        return (background: cs.errorContainer, foreground: cs.onErrorContainer);
      case 'reminder':
        return (background: cs.secondaryContainer, foreground: cs.onSecondaryContainer);
      case 'opened':
        return (background: cs.tertiaryContainer, foreground: cs.onTertiaryContainer);
      default:
        return (background: cs.surfaceContainerHighest, foreground: cs.onSurfaceVariant);
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = colorsOf(theme.colorScheme, type);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
      decoration: BoxDecoration(color: colors.background, borderRadius: BorderRadius.circular(999)),
      child: Text(
        labelOverride ?? eventTypeLabel(type),
        style: theme.textTheme.labelMedium?.copyWith(color: colors.foreground, fontWeight: FontWeight.w600),
      ),
    );
  }
}
