import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../app/providers.dart';
import '../../app/shell.dart';
import '../../app/theme.dart';
import '../../core/dates.dart';
import '../../data/models/models.dart';
import '../../data/repos/backup_repo.dart';
import '../../data/repos/ledger_repo.dart';
import '../assets/asset_widgets.dart' show SyncErrorBanner;
import '../transactions/tx_providers.dart';
import '../widgets/widgets.dart';
import 'assets_card.dart';
import 'fund_carousel.dart';
import 'month_summary.dart';
import 'recent_list.dart';
import 'todo_section.dart';

/// 首页看的是哪个月（‹ › 切换，默认当月）。
final homeMonthProvider = StateProvider<String>((ref) => Dates.currentMonth());

/// 首页：本月合计 → 待处理 → 财富 → 资产 → 最近流水。
///
/// 宽屏时财富搬到右侧栏，其余顺序不变：要人点头的事始终紧跟在数字后面，不压到栏底。
class HomePage extends ConsumerStatefulWidget {
  const HomePage({super.key});

  @override
  ConsumerState<HomePage> createState() => _HomePageState();
}

class _HomePageState extends ConsumerState<HomePage> {
  /// 下拉同步失败的原因。`LedgerController.state` 是 protected，页面没法把错误写回 ledger 的 AsyncValue，
  /// 所以自己记着，在页面顶上说清楚 + 给重试。
  Object? _syncError;

  @override
  Widget build(BuildContext context) {
    final month = ref.watch(homeMonthProvider);
    final stats = ref.watch(statsProvider(month));
    final overview = stats.valueOrNull;
    final recent = ref.watch(recentTxProvider);
    final data = ref.watch(ledgerProvider).valueOrNull;
    final wide = widthClassOf(context) == WidthClass.expanded;
    // 连不上服务器一屏只说一次：有上次的数就在顶上说一行，一个数都没有就在本月合计那里说。
    final offline = overview?.stale ?? false;
    final told = offline || stats.hasError;

    return Scaffold(
      appBar: AppBar(
        titleSpacing: LedgerLayout.pagePadding - 8,
        title: MonthSwitcher(
          month: month,
          onChanged: (next) => ref.read(homeMonthProvider.notifier).state = next,
        ),
        actions: const [CurrencyMenuButton(), ThemeModeButton()],
      ),
      body: AdaptiveTwoPane(
        main: RefreshIndicator(
          onRefresh: () => _refresh(month),
          child: ListView(
            padding: const EdgeInsets.only(bottom: 96),
            children: [
              if (offline) OfflineNotice(onRetry: () => _refresh(month)),
              SyncErrorBanner(error: _syncError, silent: told, onRetry: () => _refresh(month)),
              AsyncValueView<StatsOverview>(
                value: stats,
                loading: const MonthSummarySkeleton(),
                onRetry: () => _refresh(month),
                errorPadding: const EdgeInsets.all(LedgerLayout.pagePadding),
                data: (value) => MonthSummary(
                  stats: value.month,
                  expense: value.amountsBy((b) => b.monthExpenseCents),
                  income: value.amountsBy((b) => b.monthIncomeCents),
                ),
              ),
              const TodoSection(),
              if (!wide) ..._funds(context, data, overview),
              const AssetsHomeCard(),
              if (!(told && recent.hasError)) ...[
                SectionHeader(
                  '最近流水',
                  actionLabel: '全部',
                  onAction: () => context.go('/transactions'),
                ),
                AsyncValueView<List<Transaction>>(
                  value: recent,
                  loading: const SkeletonList(rows: 4),
                  onRetry: () => ref.invalidate(recentTxProvider),
                  errorPadding: const EdgeInsets.all(LedgerLayout.pagePadding),
                  data: (items) => RecentList(
                    items: items.take(wide ? 10 : 5).toList(),
                    ledger: data,
                    onTap: (tx) => context.push('/transactions/${tx.id}'),
                    onAdd: () => context.push('/transactions/new'),
                    onImport: () => context.push('/import'),
                  ),
                ),
              ],
            ],
          ),
        ),
        side: wide
            ? ListView(
                // 主栏的行一直铺到右边缘（待处理的 ✓ ✕ 就在那儿），两栏之间得留一道空。
                padding: const EdgeInsets.fromLTRB(LedgerLayout.widePagePadding, 8, 0, 96),
                children: [
                  SectionHeader(
                    '财富',
                    padding: const EdgeInsets.only(bottom: 8),
                    actionLabel: '全部',
                    onAction: () => context.push('/funds'),
                  ),
                  if (data == null)
                    const SkeletonList(rows: 4, padding: EdgeInsets.zero)
                  else if (data.activeFunds.isEmpty)
                    const _NoFunds(compact: true)
                  else
                    FundBalanceList(
                      funds: data.activeFunds,
                      stats: overview,
                      onTap: (fund) => context.push('/funds/${fund.id}'),
                    ),
                ],
              )
            : null,
      ),
    );
  }

  /// 下拉刷新 = 补发离线时记的 + 主数据增量同步 + 统计、待处理、最近流水重取。
  ///
  /// 同步失败不清空已经画出来的首页，但要在页面顶上说出来并给重试。
  Future<void> _refresh(String month) async {
    Object? error;
    try {
      // 补发排在前面：不然刚取回来的数里还没有离线时记的那几笔。断网时它自己忍着，不抛。
      await ref.read(transactionsRepoProvider).flushOutbox();
      await ref.read(ledgerProvider.notifier).sync();
    } catch (e) {
      error = e;
    }
    if (!mounted) return;
    ref.invalidate(pendingTxProvider);
    ref.invalidate(recentTxProvider);
    ref.invalidate(failedUploadsProvider);
    ref.invalidate(backupStatusProvider);
    // 待处理说的是「现在」：看着别的月份时，当月那份也要跟着重取。
    final current = Dates.currentMonth();
    await Future.wait([
      ref.read(statsProvider(month).notifier).refresh(),
      if (month != current) ref.read(statsProvider(current).notifier).refresh(),
    ]);
    if (!mounted) return;
    setState(() => _syncError = error);
  }

  List<Widget> _funds(BuildContext context, LedgerData? data, StatsOverview? stats) => [
    SectionHeader('财富', actionLabel: '全部', onAction: () => context.push('/funds')),
    if (data == null)
      const Padding(
        padding: EdgeInsets.symmetric(horizontal: LedgerLayout.pagePadding),
        child: Skeleton(height: 132, radius: LedgerShapes.card),
      )
    else if (data.activeFunds.isEmpty)
      const _NoFunds()
    else
      FundCarousel(
        funds: data.activeFunds,
        stats: stats,
        onTap: (fund) => context.push('/funds/${fund.id}'),
      ),
    const SizedBox(height: LedgerLayout.groupGap),
  ];
}

class _NoFunds extends StatelessWidget {
  const _NoFunds({this.compact = false});

  final bool compact;

  @override
  Widget build(BuildContext context) => EmptyState(
    title: '还没有板块',
    message: '先从模板建一个，钱才有地方归。',
    icon: Icons.savings_outlined,
    compact: compact,
    actionLabel: '新建板块',
    onAction: () => context.push('/funds/new'),
  );
}
