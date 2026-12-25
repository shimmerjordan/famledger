import 'package:flutter/material.dart';

import '../../app/theme.dart';
import '../../data/models/models.dart';
import '../widgets/widgets.dart';

/// 本月支出（大字）+ 收入 / 结余。一屏的第一眼就是钱（DESIGN.md）。
/// 有外币流水时按币种分开（[expense] / [income]，人民币、美元常驻，其他收起）；没给就是单币种的老样子。
class MonthSummary extends StatelessWidget {
  const MonthSummary({super.key, required this.stats, this.expense, this.income});

  final MonthStats stats;

  /// 按币种分开的本月支出 / 收入（原生，不折算）。
  final CurrencyAmounts? expense;
  final CurrencyAmounts? income;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.fromLTRB(
        LedgerLayout.pagePadding,
        8,
        LedgerLayout.pagePadding,
        LedgerLayout.groupGap,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text('本月支出', style: theme.textTheme.bodySmall),
          const SizedBox(height: 2),
          if (expense == null)
            MoneyText(stats.expenseCents, size: MoneySize.display)
          else
            CurrencyTotal(expense!, size: MoneySize.display),
          const SizedBox(height: LedgerLayout.itemGap),
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                child: LabeledCell(
                  '收入',
                  income == null
                      ? MoneyText(stats.incomeCents, signed: true)
                      : CurrencyTotal(income!, signed: true),
                ),
              ),
              Expanded(
                child: LabeledCell(
                  '结余',
                  income == null || expense == null
                      ? MoneyText(stats.netCents, signed: true)
                      : CurrencyTotal(income! - expense!, signed: true),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

/// 首页加载中的骨架：先把「大金额 + 两个小数字」的形占住，别跳版。
class MonthSummarySkeleton extends StatelessWidget {
  const MonthSummarySkeleton({super.key});

  @override
  Widget build(BuildContext context) => const Padding(
    padding: EdgeInsets.fromLTRB(
      LedgerLayout.pagePadding,
      8,
      LedgerLayout.pagePadding,
      LedgerLayout.groupGap,
    ),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Skeleton(width: 56, height: 12),
        SizedBox(height: 10),
        Skeleton(width: 180, height: 30),
        SizedBox(height: LedgerLayout.itemGap),
        Row(
          children: [
            Skeleton(width: 96, height: 18),
            SizedBox(width: 32),
            Skeleton(width: 96, height: 18),
          ],
        ),
      ],
    ),
  );
}
