import 'package:flutter/material.dart';
import 'package:night_reader/shared/theme/app_chrome.dart';
import 'package:night_reader/shared/theme/app_tokens.dart';

/// 通用内容卡片容器：统一圆角、主题自适应底色、微描边与浅色微阴影，支持点击反馈。
class AppSurfaceCard extends StatelessWidget {
  const AppSurfaceCard({
    super.key,
    required this.child,
    this.padding = const EdgeInsets.all(14),
    this.margin,
    this.borderRadius,
    this.accent,
    this.onTap,
  });

  final Widget child;
  final EdgeInsetsGeometry padding;
  final EdgeInsetsGeometry? margin;
  final BorderRadius? borderRadius;
  final Color? accent;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final chrome = AppChrome.of(context);
    final theme = Theme.of(context);
    final isDark = theme.brightness == Brightness.dark;
    final radius = borderRadius ?? AppGrouped.cardRadius;
    final borderColor = accent != null
        ? accent!.withValues(alpha: isDark ? 0.36 : 0.26)
        : chrome.separator.withValues(alpha: isDark ? 0.65 : 0.55);

    Widget body = Padding(padding: padding, child: child);
    if (onTap != null) {
      body = InkWell(borderRadius: radius, onTap: onTap, child: body);
    }

    final card = DecoratedBox(
      decoration: BoxDecoration(
        color: chrome.groupedSurface,
        borderRadius: radius,
        border: Border.all(color: borderColor, width: 0.8),
        boxShadow: isDark
            ? null
            : [
                BoxShadow(
                  color: Colors.black.withValues(alpha: 0.035),
                  blurRadius: 12,
                  offset: const Offset(0, 4),
                ),
              ],
      ),
      child: ClipRRect(
        borderRadius: radius,
        child: Material(type: MaterialType.transparency, child: body),
      ),
    );

    if (margin == null) return card;
    return Padding(padding: margin!, child: card);
  }
}
