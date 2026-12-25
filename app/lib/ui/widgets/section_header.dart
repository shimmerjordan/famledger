import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../../app/theme.dart';

/// 分组标题 + 右侧次要操作（「查看全部」之类）。
class SectionHeader extends StatelessWidget {
  const SectionHeader(
    this.title, {
    super.key,
    this.actionLabel,
    this.onAction,
    this.trailing,
    this.padding,
  });

  final String title;
  final String? actionLabel;
  final VoidCallback? onAction;
  final Widget? trailing;
  final EdgeInsetsGeometry? padding;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final inset =
        (padding ?? const EdgeInsets.fromLTRB(LedgerLayout.pagePadding, 0, LedgerLayout.pagePadding, 8)).resolve(
          Directionality.of(context),
        );
    final action =
        trailing ??
        (actionLabel != null && onAction != null ? TextButton(onPressed: onAction, child: Text(actionLabel!)) : null);
    // 文字按钮左右自带内边距：往外让一让，让「全部」的字和下面金额的右缘对齐。
    // 先从右边距里让，右边距不够（已经在卡片、分栏里缩过了）就把按钮挪出去一点。
    final right = action is TextButton ? inset.right - LedgerLayout.textButtonPadding : inset.right;
    return Padding(
      padding: inset.copyWith(right: math.max(0, right)),
      child: Row(
        children: [
          Expanded(
            // 自成一个节点、标成标题：读屏能按标题跳着走；底下只有一行时也不会和那一行念成一个按钮。
            child: Semantics(
              container: true,
              header: true,
              child: Text(title, style: theme.textTheme.titleMedium),
            ),
          ),
          if (action != null)
            right < 0 ? Transform.translate(offset: Offset(-right, 0), child: action) : action,
        ],
      ),
    );
  }
}
