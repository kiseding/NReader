import 'package:flutter/material.dart';
import 'package:night_reader/shared/theme/app_chrome.dart';
import 'package:night_reader/shared/theme/app_tokens.dart';

/// 通用单条统计项，用于 [AppStatCard]。
class AppStatItem {
  const AppStatItem({
    required this.label,
    required this.value,
    this.tint,
    this.color,
    this.icon,
    this.onTap,
  });

  final String label;
  final String value;
  final AppTint? tint;
  final Color? color;
  final IconData? icon;
  final VoidCallback? onTap;
}

/// 通用概览统计卡片：多列数据均分展示，自带主题自适应底色、微边框与等宽数字排版。
///
/// 适用于分组概览、书源统计、阅读统计、下载队列汇总等需要一眼查看多项指标的页面。
class AppStatCard extends StatelessWidget {
  const AppStatCard({
    super.key,
    required this.items,
    this.margin,
    this.padding = const EdgeInsets.symmetric(vertical: 14, horizontal: 12),
  });

  final List<AppStatItem> items;
  final EdgeInsetsGeometry? margin;
  final EdgeInsetsGeometry padding;

  @override
  Widget build(BuildContext context) {
    if (items.isEmpty) return const SizedBox.shrink();
    final chrome = AppChrome.of(context);
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final text = theme.textTheme;
    final isDark = theme.brightness == Brightness.dark;
    final effectiveMargin =
        margin ??
        const EdgeInsets.fromLTRB(
          AppGrouped.margin,
          4,
          AppGrouped.margin,
          AppGrouped.sectionGap - 4,
        );

    final children = <Widget>[];
    for (var i = 0; i < items.length; i++) {
      if (i > 0) {
        children.add(
          Container(
            width: 0.75,
            height: 28,
            color: chrome.separator.withValues(alpha: isDark ? 0.65 : 0.75),
          ),
        );
      }
      final item = items[i];
      final accent =
          item.color ?? item.tint?.color ?? colors.onSurfaceVariant;
      final content = Padding(
        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Row(
              mainAxisSize: MainAxisSize.min,
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                if (item.icon != null) ...[
                  Icon(item.icon, size: 15, color: accent),
                  const SizedBox(width: 4),
                ],
                Flexible(
                  child: Text(
                    item.value,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: text.titleLarge?.copyWith(
                      fontWeight: FontWeight.w700,
                      color: accent,
                      height: 1.15,
                      fontFeatures: const [FontFeature.tabularFigures()],
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 4),
            Text(
              item.label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: text.labelSmall?.copyWith(
                color: colors.onSurfaceVariant,
                letterSpacing: 0.2,
              ),
            ),
          ],
        ),
      );
      children.add(
        Expanded(
          child: item.onTap == null
              ? content
              : InkWell(
                  borderRadius: AppRadius.cardMd,
                  onTap: item.onTap,
                  child: content,
                ),
        ),
      );
    }

    return Padding(
      padding: effectiveMargin,
      child: DecoratedBox(
        decoration: BoxDecoration(
          color: chrome.groupedSurface,
          borderRadius: AppGrouped.cardRadius,
          border: Border.all(
            color: chrome.separator.withValues(alpha: isDark ? 0.55 : 0.45),
            width: 0.6,
          ),
        ),
        child: Padding(
          padding: padding,
          child: Row(children: children),
        ),
      ),
    );
  }
}
