import 'package:flutter/material.dart';
import 'package:night_reader/shared/theme/app_chrome.dart';
import 'package:night_reader/shared/theme/app_tokens.dart';
import 'package:night_reader/shared/widgets/lists/grouped_row.dart';

import 'app_surface_card.dart';

/// 通用快捷入口动作，用于 [AppPageBanner] 底部快捷操作条。
class AppQuickAction {
  const AppQuickAction({
    required this.label,
    required this.icon,
    required this.tint,
    required this.onTap,
  });

  final String label;
  final IconData icon;
  final AppTint tint;
  final VoidCallback onTap;
}

/// 通用页面顶部概览横幅：大图标徽章 + 标题/副标题 + 可选快捷入口胶囊栏。
class AppPageBanner extends StatelessWidget {
  const AppPageBanner({
    super.key,
    required this.icon,
    required this.title,
    this.subtitle,
    this.tint = AppTint.gold,
    this.trailing,
    this.quickActions = const [],
    this.margin,
  });

  final IconData icon;
  final String title;
  final String? subtitle;
  final AppTint tint;
  final Widget? trailing;
  final List<AppQuickAction> quickActions;
  final EdgeInsetsGeometry? margin;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final isDark = theme.brightness == Brightness.dark;
    final effectiveMargin =
        margin ??
        const EdgeInsets.fromLTRB(
          AppGrouped.margin,
          4,
          AppGrouped.margin,
          AppGrouped.sectionGap - 2,
        );

    return AppSurfaceCard(
      margin: effectiveMargin,
      padding: const EdgeInsets.fromLTRB(18, 18, 18, 16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            children: [
              GroupedIconTile(icon, tint: tint),
              const SizedBox(width: 14),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.titleMedium?.copyWith(
                        fontWeight: FontWeight.w700,
                        letterSpacing: 0.2,
                      ),
                    ),
                    if (subtitle case final sub? when sub.isNotEmpty) ...[
                      const SizedBox(height: 3),
                      Text(
                        sub,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: colors.onSurfaceVariant,
                        ),
                      ),
                    ],
                  ],
                ),
              ),
              if (trailing != null) ...[
                const SizedBox(width: 8),
                trailing!,
              ],
            ],
          ),
          if (quickActions.isNotEmpty) ...[
            const SizedBox(height: 14),
            Row(
              children: [
                for (var i = 0; i < quickActions.length; i++) ...[
                  if (i > 0) const SizedBox(width: 8),
                  Expanded(
                    child: _QuickActionChip(
                      action: quickActions[i],
                      isDark: isDark,
                    ),
                  ),
                ],
              ],
            ),
          ],
        ],
      ),
    );
  }
}

class _QuickActionChip extends StatelessWidget {
  const _QuickActionChip({required this.action, required this.isDark});

  final AppQuickAction action;
  final bool isDark;

  @override
  Widget build(BuildContext context) {
    final accent = action.tint.color;
    final colors = Theme.of(context).colorScheme;
    final bg = isDark
        ? Colors.white.withValues(alpha: 0.06)
        : Colors.black.withValues(alpha: 0.04);
    final fg = isDark ? Color.lerp(accent, Colors.white, 0.2)! : accent;

    return Material(
      color: bg,
      borderRadius: AppRadius.cardMd,
      child: InkWell(
        borderRadius: AppRadius.cardMd,
        onTap: action.onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 11),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Icon(action.icon, size: 16, color: fg),
              const SizedBox(width: 6),
              Flexible(
                child: Text(
                  action.label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: Theme.of(context).textTheme.labelMedium?.copyWith(
                    color: colors.onSurface,
                    fontWeight: FontWeight.w500,
                    letterSpacing: -0.1,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
