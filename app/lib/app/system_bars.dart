import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

bool get _isAndroid => !kIsWeb && defaultTargetPlatform == TargetPlatform.android;

/// 内容铺满全屏，状态栏和导航条画在内容上面。安卓 15 起系统强制这样，10–14 在这里打开；更老的系统做不到，照旧。
void goEdgeToEdge() {
  if (_isAndroid) SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
}

/// 系统栏透明，图标的深浅跟着主题。
///
/// 手势导航只有一道细线，内容从它底下过去。三键导航那一条高，按钮压在字上，看不清也点不到：单独留出来，颜色和底栏一样；
/// 横过来以后，左右两边的导航条、挖孔也这样。包在 MaterialApp 的 builder 里，每一页、每个弹层都不用自己管。
class SystemBars extends StatelessWidget {
  const SystemBars({super.key, required this.child});

  final Widget child;

  /// 手势导航的那一道最多这么高，三键导航都比它高。
  static const double _gestureBar = 32;

  @override
  Widget build(BuildContext context) {
    if (!_isAndroid) return child;
    final mq = MediaQuery.of(context);
    final scheme = Theme.of(context).colorScheme;
    final icons = scheme.brightness == Brightness.dark ? Brightness.light : Brightness.dark;
    final bars = mq.viewPadding;
    final kept = EdgeInsets.only(
      left: bars.left,
      right: bars.right,
      bottom: bars.bottom > _gestureBar ? bars.bottom : 0,
    );
    // 没铺满全屏的老系统，导航条是一条黑的：别去动它，深色的图标在上面看不见。
    final isOver = bars.left + bars.right + bars.bottom > 0;
    return AnnotatedRegion<SystemUiOverlayStyle>(
      value: SystemUiOverlayStyle(
        statusBarColor: Colors.transparent,
        statusBarIconBrightness: icons,
        systemNavigationBarColor: isOver ? Colors.transparent : null,
        systemNavigationBarIconBrightness: isOver ? icons : null,
        systemNavigationBarContrastEnforced: isOver ? false : null,
      ),
      child: ColoredBox(
        color: scheme.surfaceContainer,
        child: Padding(
          padding: kept,
          child: MediaQuery(
            data: mq.removeViewPadding(removeLeft: true, removeRight: true, removeBottom: kept.bottom > 0).copyWith(
              size: Size(mq.size.width - kept.horizontal, mq.size.height - kept.bottom),
              viewInsets: mq.viewInsets.copyWith(bottom: math.max(0, mq.viewInsets.bottom - kept.bottom)),
            ),
            child: child,
          ),
        ),
      ),
    );
  }
}
