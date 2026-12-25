import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../app/providers.dart';
import '../../app/shell.dart';
import '../../app/theme.dart';
import '../../core/money.dart';
import '../../data/models/models.dart';
import '../../data/repos/ledger_repo.dart';
import '../assets/asset_providers.dart';
import '../assets/asset_widgets.dart';
import '../widgets/widgets.dart';
import 'debt_detail_page.dart';
import 'debt_widgets.dart';

/// 资产 › 债务：别人欠我、我欠别人、人情，各一组；还清了的收在最后。
/// 顶上一行小结：净额（计入净资产的那部分）；两边各多少看下面的分组。
class DebtsTab extends ConsumerStatefulWidget {
  const DebtsTab({super.key});

  @override
  ConsumerState<DebtsTab> createState() => _DebtsTabState();
}

class _DebtsTabState extends ConsumerState<DebtsTab> {
  Object? _syncError;

  Future<void> _sync() async {
    Object? error;
    try {
      await ref.read(ledgerProvider.notifier).sync();
      if (mounted) refreshNetWorth(ref);
    } catch (e) {
      error = e;
    }
    if (mounted) setState(() => _syncError = error);
  }

  @override
  Widget build(BuildContext context) {
    final ledger = ref.watch(ledgerProvider);
    final overview = ref.watch(debtBalancesProvider);
    final now = ref.watch(assetClockProvider)();
    final banner = SyncErrorBanner(error: _syncError, onRetry: _sync);
    // ≥ 840：左边列表、右边嵌着选中那笔的详情页。
    final twoPane = widthClassOf(context) == WidthClass.expanded;
    final all = ledger.valueOrNull?.debts ?? const <Debt>[];
    final selected = ref.watch(selectedDebtProvider);
    final shown = twoPane ? (all.any((d) => d.id == selected) ? selected : all.firstOrNull?.id) : null;
    if (twoPane && shown != selected) pinSelection(ref, selectedDebtProvider, shown);
    void open(Debt d) {
      if (twoPane) {
        ref.read(selectedDebtProvider.notifier).state = d.id;
      } else {
        context.push('/assets/debts/${d.id}');
      }
    }

    final list = RefreshIndicator(
      onRefresh: _sync,
      child: LayoutBuilder(
        builder: (context, box) => AsyncValueView<LedgerData>(
          value: ledger,
          loading: ListView(children: const [SkeletonList(rows: 5)]),
          onRetry: () => ref.invalidate(ledgerProvider),
          data: (data) {
            final debts = data.debts;
            if (debts.isEmpty) {
              return ListView(
                children: [
                  banner,
                  const SizedBox(height: 40),
                  EmptyState(
                    title: '还没有债务',
                    message: '借给别人的、欠别人的、人情往来都能记。借款算进净资产，人情默认不算。',
                    icon: Icons.handshake_outlined,
                    actionLabel: '记一笔债务',
                    onAction: () => context.push('/assets/debts/new'),
                  ),
                ],
              );
            }
            bool done(Debt d) => d.archived || isSettled(d, overview);
            final open_ = debts.where((d) => !done(d)).toList();
            final groups = <String, List<Debt>>{
              '别人欠我': [for (final d in open_) if (d.isLend && !d.isFavor) d],
              '我欠别人': [for (final d in open_) if (!d.isLend && !d.isFavor) d],
              '人情': [for (final d in open_) if (d.isFavor) d],
            };
            final settled = debts.where(done).toList();
            return ListView(
              padding: (twoPane ? EdgeInsets.zero : readableInsets(box.maxWidth)).copyWith(bottom: 96),
              children: [
                banner,
                _Summary(overview: overview, debts: open_),
                for (final e in groups.entries)
                  if (e.value.isNotEmpty) ...[
                    SectionHeader(e.key, trailing: _groupTotal(e.value, overview)),
                    for (final d in e.value)
                      DebtTile(debt: d, overview: overview, now: now, selected: d.id == shown, onTap: () => open(d)),
                    const SizedBox(height: LedgerLayout.itemGap),
                  ],
                if (settled.isNotEmpty) ...[
                  const SizedBox(height: LedgerLayout.itemGap),
                  const SectionHeader('已结清'),
                  for (final d in settled)
                    DebtTile(debt: d, overview: overview, now: now, selected: d.id == shown, onTap: () => open(d)),
                ],
              ],
            );
          },
        ),
      ),
    );
    if (!twoPane) return list;
    return AdaptiveTwoPane(
      main: list,
      sideWidth: LedgerLayout.detailPaneWidth,
      side: shown == null
          ? null
          : DetailPane(key: ValueKey('debt-pane-$shown'), child: DebtDetailPage(shown)),
    );
  }
}

/// 这一组还剩多少，按币种分开（美元的债按美元算）。只有一笔时就是下面那一行，不写两遍；
/// 有一笔还不知道剩多少（总览没回来）也不写。
Widget? _groupTotal(List<Debt> debts, StatsOverview? overview) {
  if (debts.length < 2) return null;
  var total = const CurrencyAmounts();
  for (final d in debts) {
    final left = outstandingOf(d, overview);
    if (left == null) return null;
    total = total.add(d.currency, left);
  }
  return CurrencyTotal(total, size: MoneySize.small, muted: true);
}

class _Summary extends StatelessWidget {
  const _Summary({required this.overview, required this.debts});

  final StatsOverview? overview;

  /// 还没结清的那些。
  final List<Debt> debts;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final s = overview?.debts;
    // 有没算进净额的才说一声，不然净额和下面几笔对不上。
    final skipped = debts.where((d) => !d.counted);
    return SegmentSummary(
      key: const ValueKey('debts-summary'),
      label: '净额',
      value: s == null
          ? Text('—', style: theme.textTheme.titleLarge)
          : CurrencyTotal(overview!.amountsBy((b) => b.debtsNetCents), size: MoneySize.title, signed: true),
      lines: [
        if (skipped.isNotEmpty)
          Text(
            skipped.every((d) => d.isFavor) ? '人情往来不算在内' : '标了「不计入净资产」的不算在内',
            style: theme.textTheme.bodySmall,
          ),
      ],
    );
  }
}

/// 一笔债务：对方、类型和原始金额、约定日子；右边还剩多少。
class DebtTile extends StatelessWidget {
  const DebtTile({
    super.key,
    required this.debt,
    required this.overview,
    required this.now,
    this.onTap,
    this.selected = false,
  });

  final Debt debt;
  final StatsOverview? overview;
  final DateTime now;
  final VoidCallback? onTap;
  final bool selected;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final d = debt;
    final left = outstandingOf(d, overview);
    final settled = left == 0;
    final due = settled ? null : dueLabel(d, now);
    final overdue = due != null && due.startsWith('逾期');
    final sub = [
      d.kindLabel,
      '${d.isFavor ? (d.isLend ? '随了' : '收了') : (d.isLend ? '借出' : '借入')} ${Money.format(d.amountCents, currency: d.currency)}',
      if (due != null) due,
      if (!d.counted && !d.isFavor) '不计入净资产',
    ].join(' · ');
    return ListTile(
      key: ValueKey('debt-${d.id}'),
      selected: selected,
      onTap: onTap ?? () => GoRouter.of(context).push('/assets/debts/${d.id}'),
      contentPadding: const EdgeInsets.symmetric(horizontal: LedgerLayout.pagePadding, vertical: 4),
      leading: AssetAvatar(debtIcon(d), muted: settled || d.archived),
      title: Row(
        children: [
          Flexible(
            child: Text(d.counterparty, maxLines: 1, overflow: TextOverflow.ellipsis, style: theme.textTheme.bodyLarge),
          ),
          if (overdue) ...[
            const SizedBox(width: 6),
            const TagLabel('逾期', tone: TagTone.warning),
          ],
        ],
      ),
      subtitle: Padding(
        padding: const EdgeInsets.only(top: 2),
        child: Text(sub, maxLines: 2, overflow: TextOverflow.ellipsis, style: theme.textTheme.bodySmall),
      ),
      trailing: Column(
        mainAxisSize: MainAxisSize.min,
        mainAxisAlignment: MainAxisAlignment.center,
        crossAxisAlignment: CrossAxisAlignment.end,
        children: [
          if (left == null)
            Text('—', style: theme.textTheme.bodyLarge)
          else
            MultiCurrencyAmount(left, currency: d.currency),
          const SizedBox(height: 2),
          Text(settled ? '已结清' : '还剩', style: theme.textTheme.bodySmall),
        ],
      ),
    );
  }
}
