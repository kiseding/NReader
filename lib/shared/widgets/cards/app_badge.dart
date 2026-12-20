import 'package:flutter/material.dart';
import 'package:night_reader/shared/theme/app_chrome.dart';
import 'package:night_reader/shared/theme/app_tokens.dart';

/// 通用胶囊标签/徽章组件：统一全 App 状态标签、数量徽标、作品类型标签的配色、圆角与字号。
class AppBadge extends StatelessWidget {
  const AppBadge({
    super.key,
    required this.label,
    this.tint,
    this.color,
    this.icon,
    this.compact = false,
    this.filled = false,
  });

  final String label;
  final AppTint? tint;
  final Color? color;
  final IconData? icon;
  final bool compact;
  final bool filled;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final isDark = theme.brightness == Brightness.dark;
    final colors = theme.colorScheme;
    final accent = color ?? tint?.color ?? colors.primary;
    final bg = filled
        ? accent
        : accent.withValues(alpha: isDark ? 0.16 : 0.10);
    final fg = filled
        ? colors.onPrimary
        : (isDark ? Color.lerp(accent, Colors.white, 0.24)! : accent);

    return DecoratedBox(
      decoration: BoxDecoration(
        color: bg,
        borderRadius: AppRadius.pillShape,
      ),
      child: Padding(
        padding: EdgeInsets.symmetric(
          horizontal: compact ? 7 : 9,
          vertical: compact ? 2 : 3.5,
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (icon != null) ...[
              Icon(icon, size: compact ? 11 : 12.5, color: fg),
              const SizedBox(width: 3),
            ],
            Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: theme.textTheme.labelSmall?.copyWith(
                color: fg,
                fontWeight: FontWeight.w600,
                fontSize: compact ? 10.5 : 11.5,
                height: 1.15,
                fontFeatures: const [FontFeature.tabularFigures()],
              ),
            ),
          ],
        ),
      ),
    );
  }
}
