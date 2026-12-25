import 'package:flutter/material.dart';

import '../../app/theme.dart';
import '../../core/colors.dart';
import '../../data/models/models.dart';
import '../../data/repos/ledger_repo.dart';
import 'category_icon.dart';
import 'fund_dot.dart';

/// 一行一项的摘要：平时只看见「名目 + 当前的值」，点开才露出改它的选择器。
///
/// 记一笔与流水详情共用：值大多是自动填好的，一屏先看得完，要改哪项点哪项。
/// 点开的那段露在屏幕外面时自己滚进来（记一笔的表单夹在金额和九宫格中间，只有小半屏）。
class SummarySection extends StatefulWidget {
  const SummarySection({
    super.key,
    required this.label,
    required this.value,
    required this.expanded,
    required this.onToggle,
    required this.child,
    this.flush = false,
    this.rowKey,
  });

  final String label;
  final Widget value;
  final bool expanded;
  final VoidCallback onToggle;

  /// 展开时露出的选择器。
  final Widget child;

  /// 选择器自带左右边距（横滑芯片行要出血到屏幕边）。
  final bool flush;

  /// 摘要那一行的 key（整段的 key 点下去会落到选择器上）。
  final Key? rowKey;

  @override
  State<SummarySection> createState() => _SummarySectionState();
}

class _SummarySectionState extends State<SummarySection> {
  @override
  void didUpdateWidget(SummarySection old) {
    super.didUpdateWidget(old);
    if (widget.expanded && !old.expanded) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _reveal());
    }
  }

  void _reveal() {
    if (!mounted) return;
    final viewport = Scrollable.maybeOf(context)?.position;
    final box = context.findRenderObject();
    if (viewport == null || box is! RenderBox || !box.hasSize) return;
    // 一屏放不下就从名目那一行看起，放得下就只滚到刚好看全。
    final tall = box.size.height > viewport.viewportDimension;
    Scrollable.ensureVisible(
      context,
      duration: MediaQuery.disableAnimationsOf(context) ? Duration.zero : const Duration(milliseconds: 200),
      curve: Curves.easeOut,
      alignmentPolicy: tall
          ? ScrollPositionAlignmentPolicy.explicit
          : ScrollPositionAlignmentPolicy.keepVisibleAtEnd,
    );
  }

  @override
  Widget build(BuildContext context) {
    final inset = widget.flush ? 0.0 : LedgerLayout.pagePadding;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        SummaryRow(
          key: widget.rowKey,
          label: widget.label,
          value: widget.value,
          onTap: widget.onToggle,
          trailing: Icon(
            widget.expanded ? Icons.expand_less : Icons.expand_more,
            size: 20,
            color: Theme.of(context).colorScheme.onSurfaceVariant,
            semanticLabel: widget.expanded ? '收起' : '展开修改',
          ),
        ),
        if (widget.expanded)
          Padding(
            padding: EdgeInsets.fromLTRB(inset, 0, inset, LedgerLayout.itemGap),
            child: widget.child,
          ),
      ],
    );
  }
}

/// 摘要行：左边名目，右边当前的值，末尾一个小图标。整行可点。
class SummaryRow extends StatelessWidget {
  const SummaryRow({
    super.key,
    required this.label,
    required this.value,
    required this.onTap,
    required this.trailing,
  });

  final String label;
  final Widget value;
  final VoidCallback? onTap;
  final Widget trailing;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return InkWell(
      onTap: onTap,
      child: ConstrainedBox(
        constraints: const BoxConstraints(minHeight: 48),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: LedgerLayout.pagePadding, vertical: 10),
          child: Row(
            children: [
              SizedBox(
                width: 104,
                child: Text(
                  label,
                  style: theme.textTheme.bodyMedium?.copyWith(
                    color: theme.colorScheme.onSurfaceVariant,
                  ),
                ),
              ),
              Expanded(child: value),
              trailing,
            ],
          ),
        ),
      ),
    );
  }
}

/// 摘要行里的一段文字；空着时用淡色写 [empty]。
class SummaryText extends StatelessWidget {
  const SummaryText(this.text, {super.key, this.empty = '没填'});

  final String? text;
  final String empty;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final filled = text != null && text!.isNotEmpty;
    return Text(
      filled ? text! : empty,
      maxLines: 2,
      overflow: TextOverflow.ellipsis,
      style: theme.textTheme.bodyLarge?.copyWith(
        color: filled ? null : theme.colorScheme.onSurfaceVariant,
      ),
    );
  }
}

/// 摘要行里的类别：图标 + 名字。
class SummaryCategory extends StatelessWidget {
  const SummaryCategory(this.category, {super.key});

  final TxCategory? category;

  @override
  Widget build(BuildContext context) {
    final category = this.category;
    if (category == null) return const SummaryText(null, empty: '未分类');
    return Row(
      children: [
        CategoryIcon(category.icon, size: 18, color: hexColor(category.color)),
        const SizedBox(width: 8),
        Flexible(child: SummaryText(category.name)),
      ],
    );
  }
}

/// 摘要行里的板块：身份色点 + 名字。
class SummaryFund extends StatelessWidget {
  const SummaryFund(this.ledger, this.fundId, {super.key, this.empty = '没填'});

  final LedgerData ledger;
  final String? fundId;
  final String empty;

  @override
  Widget build(BuildContext context) {
    final fund = ledger.fund(fundId);
    if (fund == null) return SummaryText(null, empty: empty);
    return Row(
      children: [
        FundDot.of(context, fund: fund, index: ledger.fundIndex(fund.id)),
        const SizedBox(width: 8),
        Flexible(child: SummaryText(fund.name)),
      ],
    );
  }
}
