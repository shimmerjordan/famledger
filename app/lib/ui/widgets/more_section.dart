import 'package:flutter/material.dart';

import '../../app/theme.dart';

/// 表单里不常填的那些项收在「更多」里：平时折着，[summary] 说清里面有什么。
///
/// 里面已经有填过的值、或两列排版时右边那列就是给它的 —— 由调用方用 [initiallyExpanded] 摊开。
class MoreSection extends StatefulWidget {
  const MoreSection({
    super.key,
    required this.summary,
    required this.children,
    this.icon,
    this.title = '更多',
    this.initiallyExpanded = false,
    this.padding = const EdgeInsets.symmetric(horizontal: LedgerLayout.pagePadding),
  });

  /// 和上下带图标的列表行排在一起时才给，字头好对齐。
  final IconData? icon;
  final String title;
  final String summary;
  final List<Widget> children;
  final bool initiallyExpanded;

  /// 标题那一行的边距；外壳自己有边距的（底部弹层）给零。
  final EdgeInsets padding;

  @override
  State<MoreSection> createState() => _MoreSectionState();
}

class _MoreSectionState extends State<MoreSection> {
  late bool _open = widget.initiallyExpanded;

  @override
  Widget build(BuildContext context) => ExpansionTile(
    initiallyExpanded: widget.initiallyExpanded,
    onExpansionChanged: (open) => setState(() => _open = open),
    expansionAnimationStyle: MediaQuery.disableAnimationsOf(context)
        ? AnimationStyle.noAnimation
        : AnimationStyle(duration: const Duration(milliseconds: 200), curve: Easing.emphasizedDecelerate),
    shape: const Border(),
    collapsedShape: const Border(),
    tilePadding: widget.padding,
    expandedCrossAxisAlignment: CrossAxisAlignment.stretch,
    leading: widget.icon == null ? null : Icon(widget.icon),
    title: Text(widget.title),
    // 摊开了就都看得见，不再念一遍里面有什么。
    // 折着时 ExpansionTile 会把标题的颜色也套给副标题，说明就和正文一样重了：明着写。
    subtitle: _open ? null : Text(widget.summary, style: Theme.of(context).textTheme.bodySmall),
    children: widget.children,
  );
}
