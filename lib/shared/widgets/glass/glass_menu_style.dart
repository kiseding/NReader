import 'package:flutter/material.dart';

/// 菜单项图标位置：统一在这里切换左侧图标或右侧图标。
enum GlassMenuIconPosition { leading, trailing }

/// 全 App 弹出菜单的统一视觉配置组件（单一修改入口）。
///
/// 后续想要统一调整菜单宽度、行高、圆角、内边距、图标位置、是否显示行分隔线、
/// 选中高亮等，只需要修改 [GlassMenuStyle.standard] 即可让全应用所有菜单同步生效。
@immutable
class GlassMenuStyle {
  const GlassMenuStyle({
    this.width = 228.0,
    this.borderRadius = const BorderRadius.all(Radius.circular(18)),
    this.contentPadding = const EdgeInsets.all(6),
    this.itemBorderRadius = const BorderRadius.all(Radius.circular(12)),
    this.itemPadding = const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
    this.itemMinHeight = 46.0,
    this.itemTallMinHeight = 60.0,
    this.iconPosition = GlassMenuIconPosition.leading,
    this.iconSize = 20.0,
    this.iconGap = 12.0,
    this.showRowSeparators = false,
    this.rowSeparatorIndent = 44.0,
    this.sectionDividerHeight = 11.0,
    this.sectionDividerInset = 10.0,
    this.tintOpacity = 0.95,
    this.highlightSelectedItem = true,
    this.labelFontSize = 15.0,
    this.labelFontWeight = FontWeight.w500,
    this.subtitleFontSize = 12.5,
  });

  /// 全 App 默认统一菜单样式。
  static const GlassMenuStyle standard = GlassMenuStyle();

  /// 菜单卡片宽度。
  final double width;

  /// 菜单卡片外圆角。
  final BorderRadius borderRadius;

  /// 菜单卡片内容区内边距（让选项呈圆角浮层排布，不贴死外框）。
  final EdgeInsets contentPadding;

  /// 单个菜单项的圆角（用于按压水波纹与选中态底色）。
  final BorderRadius itemBorderRadius;

  /// 单个菜单项的内边距。
  final EdgeInsets itemPadding;

  /// 普通单行菜单项最小高度。
  final double itemMinHeight;

  /// 带副标题菜单项最小高度。
  final double itemTallMinHeight;

  /// 图标放在文字左侧或右侧。
  final GlassMenuIconPosition iconPosition;

  /// 图标与色点尺寸。
  final double iconSize;

  /// 图标与文字间距。
  final double iconGap;

  /// 同组相邻菜单项之间是否显示细分隔线（默认关闭，视觉更清爽）。
  final bool showRowSeparators;

  /// 行分隔线左侧缩进（仅 [showRowSeparators] 为 true 时生效）。
  final double rowSeparatorIndent;

  /// 分组分隔线占位总高度。
  final double sectionDividerHeight;

  /// 分组分隔线左右缩进。
  final double sectionDividerInset;

  /// 玻璃背景不透明度。
  final double tintOpacity;

  /// 勾选/选中项是否带轻微主题色胶囊底纹。
  final bool highlightSelectedItem;

  /// 主标题字号与字重。
  final double labelFontSize;
  final FontWeight labelFontWeight;

  /// 副标题字号。
  final double subtitleFontSize;

  GlassMenuStyle copyWith({
    double? width,
    BorderRadius? borderRadius,
    EdgeInsets? contentPadding,
    BorderRadius? itemBorderRadius,
    EdgeInsets? itemPadding,
    double? itemMinHeight,
    double? itemTallMinHeight,
    GlassMenuIconPosition? iconPosition,
    double? iconSize,
    double? iconGap,
    bool? showRowSeparators,
    double? rowSeparatorIndent,
    double? sectionDividerHeight,
    double? sectionDividerInset,
    double? tintOpacity,
    bool? highlightSelectedItem,
    double? labelFontSize,
    FontWeight? labelFontWeight,
    double? subtitleFontSize,
  }) => GlassMenuStyle(
    width: width ?? this.width,
    borderRadius: borderRadius ?? this.borderRadius,
    contentPadding: contentPadding ?? this.contentPadding,
    itemBorderRadius: itemBorderRadius ?? this.itemBorderRadius,
    itemPadding: itemPadding ?? this.itemPadding,
    itemMinHeight: itemMinHeight ?? this.itemMinHeight,
    itemTallMinHeight: itemTallMinHeight ?? this.itemTallMinHeight,
    iconPosition: iconPosition ?? this.iconPosition,
    iconSize: iconSize ?? this.iconSize,
    iconGap: iconGap ?? this.iconGap,
    showRowSeparators: showRowSeparators ?? this.showRowSeparators,
    rowSeparatorIndent: rowSeparatorIndent ?? this.rowSeparatorIndent,
    sectionDividerHeight: sectionDividerHeight ?? this.sectionDividerHeight,
    sectionDividerInset: sectionDividerInset ?? this.sectionDividerInset,
    tintOpacity: tintOpacity ?? this.tintOpacity,
    highlightSelectedItem:
        highlightSelectedItem ?? this.highlightSelectedItem,
    labelFontSize: labelFontSize ?? this.labelFontSize,
    labelFontWeight: labelFontWeight ?? this.labelFontWeight,
    subtitleFontSize: subtitleFontSize ?? this.subtitleFontSize,
  );
}
