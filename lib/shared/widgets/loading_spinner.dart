import 'dart:ui' show SemanticsRole;

import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';

/// 小轉圈（CupertinoActivityIndicator）：「載入更多」與列內的小狀態。
///
/// 系統要求移除動畫（`MediaQuery.disableAnimations`）時停在靜止狀態。
class LoadingSpinner extends StatelessWidget {
  const LoadingSpinner({
    super.key,
    this.size,
    this.strokeWidth,
    this.color,
    this.semanticsLabel,
  });

  /// 外框邊長；沒給時是 [defaultSize]。
  final double? size;

  /// 保留欄位以相容既有呼叫端。
  final double? strokeWidth;

  /// 沒給時照進度圈主題或主色。
  final Color? color;

  /// 讀屏念的標籤。
  final String? semanticsLabel;

  static const double defaultSize = 24;

  @override
  Widget build(BuildContext context) {
    final theme = ProgressIndicatorTheme.of(context);
    final box = size ?? defaultSize;
    final effectiveColor =
        color ?? theme.color ?? Theme.of(context).colorScheme.primary;
    final animating = !MediaQuery.disableAnimationsOf(context);
    return Semantics(
      label: semanticsLabel,
      role: SemanticsRole.loadingSpinner,
      child: SizedBox.square(
        dimension: box,
        child: Center(
          child: CupertinoActivityIndicator(
            radius: (box / 2).clamp(6.0, 20.0),
            color: effectiveColor,
            animating: animating,
          ),
        ),
      ),
    );
  }
}
