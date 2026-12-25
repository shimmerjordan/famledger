import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../app/providers.dart';
import '../../app/shell.dart';
import '../../app/theme.dart';
import '../../core/colors.dart';
import '../../core/dates.dart';
import '../../data/models/models.dart';
import '../../data/repos/ledger_repo.dart';
import '../transactions/tx_providers.dart';
import '../widgets/widgets.dart';
import 'chart_legend.dart';
import 'share_bars.dart';
import 'trend_chart.dart';

/// 截至某个月（含）往前 12 个月的收支趋势，跟着月份选择器走：翻到去年某月，
/// 柱状图也切到以那个月收尾的 12 根，而不是永远画「最近 12 个月」。
final trendProvider = FutureProvider.autoDispose.family<TrendSeries, String>(
  (ref, endMonth) => ref.watch(statsRepoProvider).trend(endMonth: endMonth),
);

/// 分析：这个月钱去哪了、跟上个月比怎么样、谁花的、哪个板块花的。
///
/// 每个数只说一遍：三格是合计，下面每一行是它的一部分，点一行去账单页看那几笔。
class AnalysisPage extends ConsumerStatefulWidget {
  const AnalysisPage({super.key});

  @override
  ConsumerState<AnalysisPage> createState() => _AnalysisPageState();
}

class _AnalysisPageState extends ConsumerState<AnalysisPage> {
  String _month = Dates.currentMonth();

  Future<void> _refresh() async {
    ref.invalidate(trendProvider(_month));
    await Future.wait([
      ref.read(statsProvider(_month).notifier).refresh(),
      ref.read(statsProvider(Dates.shiftMonth(_month, -1)).notifier).refresh(),
    ]);
  }

  /// 点一行：去账单页看这个月的那几笔支出。
  void _open(TxFilter filter) {
    final start = Dates.monthStart(_month);
    ref.read(txFilterProvider.notifier).state = filter.copyWith(
      type: 'expense',
      from: start,
      // 服务端两头都含，所以是当月最后一天（Dates.monthEnd 给的是下个月 1 号）。
      to: DateTime(start.year, start.month + 1, 0),
      limit: TxListController.pageSize,
    );
    context.go('/transactions');
  }

  void _askAi() => context.push('/ai/chat?month=$_month');

  @override
  Widget build(BuildContext context) {
    final stats = ref.watch(statsProvider(_month));
    final previous = ref.watch(statsProvider(Dates.shiftMonth(_month, -1))).valueOrNull;
    final trend = ref.watch(trendProvider(_month));
    final ledger = ref.watch(ledgerProvider).valueOrNull ?? const LedgerData();
    final overview = stats.valueOrNull;
    // 这一页的数都是服务端折好的：各币种合成基准币一个数，才谈得上占比和趋势。
    final base = ref.watch(baseCurrencyProvider);
    final wide = widthClassOf(context) == WidthClass.expanded;
    // 连不上服务器一屏只说一次，和首页一个写法：有上次的数就在顶上说一行，没有就在合计那里说。
    final offline = overview?.stale ?? false;
    final told = offline || stats.hasError;

    final total = overview?.month.expenseCents ?? 0;
    final members = overview == null ? const <AnalysisSlice>[] : _memberSlices(context, ledger, overview);
    final funds = overview == null ? const <AnalysisSlice>[] : _fundSlices(context, ledger, overview);

    final summary = [
      if (offline) OfflineNotice(onRetry: _refresh),
      AsyncValueView<StatsOverview>(
        value: stats,
        loading: const _Summary(),
        onRetry: _refresh,
        errorPadding: const EdgeInsets.all(LedgerLayout.pagePadding),
        data: (data) => _Summary(month: data.month, currency: base),
      ),
      const SizedBox(height: LedgerLayout.groupGap),
    ];

    final categories = [
      if (!stats.hasError) ...[
        const SectionHeader('类别'),
        if (overview == null)
          const SkeletonList(rows: 4)
        else if (total <= 0)
          const EmptyState(
            title: '这个月还没有支出',
            message: '记一笔之后，这里会列出钱都花在哪了。',
            icon: Icons.donut_small_outlined,
            compact: true,
          )
        else
          ShareBars(
            items: _categorySlices(context, ledger, overview, previous),
            totalCents: total,
            currency: base,
            onOpen: (s) => _open(TxFilter(categoryId: s.id)),
          ),
        const SizedBox(height: LedgerLayout.groupGap),
      ],
    ];

    // 一年里一笔都没有（刚建好的账本），画出来只是一副空坐标轴，整段不出现。
    final blank = trend.valueOrNull?.maxCents == 0;

    final rest = [
      if (!blank && !(told && trend.hasError)) ...[
        SectionHeader(
          _month == Dates.currentMonth() ? '最近 12 个月' : '截至 ${Dates.monthLabel(_month)} 的 12 个月',
        ),
        AsyncValueView<TrendSeries>(
          value: trend,
          loading: const _ChartSkeleton(height: 180),
          onRetry: () => ref.invalidate(trendProvider(_month)),
          data: (data) => TrendChart(series: data.series, currency: base),
        ),
        const SizedBox(height: LedgerLayout.groupGap),
      ],
      // 只有一个人、一个板块在花就没什么可比的，整段不出现。
      if (members.length > 1) ...[
        const SectionHeader('成员'),
        ShareBars(
          items: members,
          totalCents: total,
          currency: base,
          onOpen: (s) => _open(TxFilter(memberId: s.id)),
        ),
        const SizedBox(height: LedgerLayout.groupGap),
      ],
      if (funds.length > 1) ...[
        const SectionHeader('板块'),
        ShareBars(
          items: funds,
          totalCents: total,
          currency: base,
          onOpen: (s) => _open(TxFilter(fundId: s.id)),
        ),
        const SizedBox(height: LedgerLayout.groupGap),
      ],
    ];

    Widget scroll(List<Widget> children) => RefreshIndicator(
      onRefresh: _refresh,
      child: ListView(
        // 手机底下留出「记一笔」的位置。
        padding: EdgeInsets.only(bottom: addButtonInAppBar(context) ? LedgerLayout.groupGap : 96),
        children: children,
      ),
    );

    return Scaffold(
      appBar: AppBar(
        titleSpacing: LedgerLayout.pagePadding - 8,
        title: MonthSwitcher(month: _month, onChanged: (value) => setState(() => _month = value)),
        actions: [
          if (addButtonInAppBar(context))
            AppBarAddButton(
              key: const ValueKey('analysis-ai'),
              label: '问 AI',
              icon: Icons.auto_awesome_outlined,
              onPressed: _askAi,
            )
          else
            IconButton(
              key: const ValueKey('analysis-ai'),
              tooltip: '问 AI',
              onPressed: _askAi,
              icon: const Icon(Icons.auto_awesome_outlined),
            ),
          const ThemeModeButton(),
        ],
      ),
      body: wide
          ? AdaptiveTwoPane(
              main: scroll([...summary, ...rest]),
              side: ListView(children: categories),
            )
          : scroll([...summary, ...categories, ...rest]),
    );
  }
}

/// 本月支出 / 收入 / 结余三格；[month] 还没来时画骨架。
class _Summary extends StatelessWidget {
  const _Summary({this.month, this.currency = 'CNY'});

  final MonthStats? month;
  final String currency;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.fromLTRB(LedgerLayout.pagePadding, 8, LedgerLayout.pagePadding, 0),
    child: Row(
      children: [
        _SummaryCell(label: '支出', cents: month?.expenseCents, currency: currency),
        _SummaryCell(label: '收入', cents: month?.incomeCents, currency: currency, signed: true),
        _SummaryCell(label: '结余', cents: month?.netCents, currency: currency, signed: true),
      ],
    ),
  );
}

class _SummaryCell extends StatelessWidget {
  const _SummaryCell({
    required this.label,
    required this.cents,
    required this.currency,
    this.signed = false,
  });

  final String label;
  final int? cents;
  final String currency;
  final bool signed;

  @override
  Widget build(BuildContext context) => Expanded(
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(label, style: Theme.of(context).textTheme.bodySmall),
        const SizedBox(height: 4),
        if (cents == null)
          const Skeleton(width: 72, height: 18)
        else
          MoneyText(cents!, signed: signed, currency: currency),
      ],
    ),
  );
}

/// 图表加载时的骨架：一块和图表一样高的灰面，不用转圈。
class _ChartSkeleton extends StatelessWidget {
  const _ChartSkeleton({required this.height});

  final double height;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.symmetric(horizontal: LedgerLayout.pagePadding),
    child: Skeleton(height: height, radius: LedgerShapes.card),
  );
}

/// 类别按金额从大到小，颜色优先用类别自己的，否则按排名取 12 色盘。
List<AnalysisSlice> _categorySlices(
  BuildContext context,
  LedgerData ledger,
  StatsOverview overview,
  StatsOverview? previous,
) {
  final palette = LedgerColors.of(context);
  final prevById = <String, int>{
    if (previous != null)
      for (final c in previous.month.byCategory) c.categoryId: c.expenseCents,
  };
  final rows = overview.month.byCategory
      .where((c) => c.expenseCents > 0)
      .toList()
    ..sort((a, b) => b.expenseCents.compareTo(a.expenseCents));

  return [
    for (var i = 0; i < rows.length; i++)
      () {
        final category = ledger.category(rows[i].categoryId);
        return AnalysisSlice(
          id: rows[i].categoryId,
          label: category?.name ?? '未分类',
          cents: rows[i].expenseCents,
          color: hexColor(category?.color) ?? palette.fundColor(i),
          icon: category?.icon,
          previousCents:
              previous == null ? null : (prevById[rows[i].categoryId] ?? 0),
        );
      }(),
  ];
}

List<AnalysisSlice> _memberSlices(
  BuildContext context,
  LedgerData ledger,
  StatsOverview overview,
) {
  final palette = LedgerColors.of(context);
  final rows = overview.month.byMember
      .where((m) => m.expenseCents > 0)
      .toList()
    ..sort((a, b) => b.expenseCents.compareTo(a.expenseCents));

  return [
    for (var i = 0; i < rows.length; i++)
      () {
        final member = ledger.member(rows[i].memberId);
        return AnalysisSlice(
          id: rows[i].memberId,
          label: member?.label ?? '未指定成员',
          cents: rows[i].expenseCents,
          color: hexColor(member?.color) ?? palette.fundColor(i),
        );
      }(),
  ];
}

List<AnalysisSlice> _fundSlices(
  BuildContext context,
  LedgerData ledger,
  StatsOverview overview,
) {
  final rows = overview.month.byFund
      .where((f) => f.expenseCents > 0)
      .toList()
    ..sort((a, b) => b.expenseCents.compareTo(a.expenseCents));

  return [
    for (final row in rows)
      () {
        final fund = ledger.fund(row.fundId);
        final index = ledger.fundIndex(row.fundId);
        return AnalysisSlice(
          id: row.fundId,
          label: fund?.name ?? '未指定板块',
          cents: row.expenseCents,
          color: fundColorOf(context, fund, index < 0 ? 0 : index),
          icon: fund?.icon,
        );
      }(),
  ];
}
