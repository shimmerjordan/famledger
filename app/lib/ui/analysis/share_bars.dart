import 'package:flutter/material.dart';

import '../../app/theme.dart';
import '../widgets/widgets.dart';
import 'chart_legend.dart';

/// 横条排行最多单列几项，多出来的并成一行「其他 N 项」，点开再看。
const int kMaxShareBars = 8;

/// 横条排行：类别、成员、板块三段同一个样子，名字、占比、金额和条都在一行里。
///
/// 底槽是全部支出，填色是这一项占掉的那段，和右边写的百分数是同一个数；
/// 颜色只是身份标识，不承载数值（DESIGN.md）。
class ShareBars extends StatefulWidget {
  const ShareBars({
    super.key,
    required this.items,
    required this.totalCents,
    this.currency = 'CNY',
    this.onOpen,
  });

  /// 按金额从大到小。
  final List<AnalysisSlice> items;
  final int totalCents;
  final String currency;

  /// 点一行：去看那几笔。没有 id 的（未分类、未指定）筛不出来，点了没反应。
  final ValueChanged<AnalysisSlice>? onOpen;

  @override
  State<ShareBars> createState() => _ShareBarsState();
}

class _ShareBarsState extends State<ShareBars> {
  bool _expanded = false;

  @override
  Widget build(BuildContext context) {
    // 只多一项就直接列出来：换成「其他 1 项」一样占一行，还得多点一下。
    final all = widget.items.length <= kMaxShareBars + 1;
    final shown = all ? widget.items : widget.items.take(kMaxShareBars).toList();
    final rest = all ? const <AnalysisSlice>[] : widget.items.skip(kMaxShareBars).toList();
    final restCents = rest.fold<int>(0, (sum, s) => sum + s.cents);

    Widget bar({required String label, required int cents, required Color color, String? icon, String? note, bool? expanded, VoidCallback? onTap}) =>
        _Bar(
          label: label,
          cents: cents,
          currency: widget.currency,
          color: color,
          share: widget.totalCents <= 0 ? 0 : cents / widget.totalCents,
          icon: icon,
          note: note,
          expanded: expanded,
          onTap: onTap,
        );

    Widget row(AnalysisSlice s) => bar(
      label: s.label,
      cents: s.cents,
      color: s.color,
      icon: s.icon,
      note: momLabel(s.cents, s.previousCents),
      onTap: widget.onOpen == null || s.id.isEmpty ? null : () => widget.onOpen!(s),
    );

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        for (final item in shown) row(item),
        if (rest.isNotEmpty)
          bar(
            label: '其他 ${rest.length} 项',
            cents: restCents,
            color: Theme.of(context).colorScheme.onSurfaceVariant,
            expanded: _expanded,
            onTap: () => setState(() => _expanded = !_expanded),
          ),
        if (_expanded)
          for (final item in rest) row(item),
      ],
    );
  }
}

class _Bar extends StatelessWidget {
  const _Bar({
    required this.label,
    required this.cents,
    required this.currency,
    required this.color,
    required this.share,
    this.icon,
    this.note,
    this.expanded,
    this.onTap,
  });

  final String label;
  final int cents;
  final String currency;
  final Color color;

  /// 0..1，占全部支出的多少。
  final double share;
  final String? icon;

  /// 跟在名字后面的小字，例如「环比 +12%」。
  final String? note;

  /// 「其他 N 项」那一行展开了没有；普通行是 null。
  final bool? expanded;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final small = theme.textTheme.bodySmall;

    return InkWell(
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: LedgerLayout.pagePadding, vertical: 10),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                if (icon != null) ...[CategoryIcon(icon, size: 18, color: color), const SizedBox(width: 8)],
                Expanded(
                  // 名字和环比是一段文字：放不下时先省掉后面的环比，再省名字。
                  child: Text.rich(
                    TextSpan(
                      text: label,
                      children: [
                        if (note != null) TextSpan(text: '  $note', style: small),
                        if (expanded != null)
                          WidgetSpan(
                            alignment: PlaceholderAlignment.middle,
                            child: Icon(expanded! ? Icons.expand_less : Icons.expand_more, size: 20),
                          ),
                      ],
                    ),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.bodyMedium,
                  ),
                ),
                const SizedBox(width: 8),
                Text('${(share * 100).round()}%', style: small),
                const SizedBox(width: 8),
                MoneyText(cents, currency: currency),
              ],
            ),
            const SizedBox(height: 6),
            SizedBox(
              height: 8,
              child: Stack(
                fit: StackFit.expand,
                children: [
                  DecoratedBox(
                    decoration: BoxDecoration(
                      color: LedgerColors.of(context).surface3,
                      borderRadius: BorderRadius.circular(4),
                    ),
                  ),
                  FractionallySizedBox(
                    alignment: Alignment.centerLeft,
                    widthFactor: share.clamp(0.0, 1.0),
                    child: DecoratedBox(
                      decoration: BoxDecoration(color: color, borderRadius: BorderRadius.circular(4)),
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}
