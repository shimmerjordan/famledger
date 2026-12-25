import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/providers.dart';
import '../../app/theme.dart';
import '../../core/colors.dart';
import '../../core/dates.dart';
import '../../core/money.dart';
import '../../data/models/models.dart';
import '../../data/repos/ledger_repo.dart';
import '../widgets/widgets.dart';
import 'budget_form.dart';
import 'manage_widgets.dart';

/// 预算：给类别和板块定每月上限，看这个月花到哪儿了。
///
/// 只列定过的。一条都没定过时，按最近三个月花的摆一份清单，勾一勾就一次定好。
class BudgetsPage extends ConsumerStatefulWidget {
  const BudgetsPage({super.key});

  @override
  ConsumerState<BudgetsPage> createState() => _BudgetsPageState();
}

class _BudgetsPageState extends ConsumerState<BudgetsPage> {
  /// 清单最多摆几条、默认勾几条：花得最多的几类管住了，剩下的不值得一上来就盯。
  static const int _maxSuggestions = 8;
  static const int _defaultPicks = 5;

  String _month = Dates.currentMonth();

  /// 清单里勾着的类别 id；null = 还没动过，按默认勾。
  Set<String>? _picked;

  bool _creating = false;

  /// 一次定好几条期间停在清单上：每定成一条本机就多一行，不停住的话页面会一条一条地跳。
  bool _hold = false;

  /// 断在半路时没定成的那几条，和为什么。
  List<Budget> _left = const [];
  String? _createError;

  @override
  Widget build(BuildContext context) {
    final ledger = ref.watch(ledgerProvider);
    final stats = ref.watch(statsProvider(_month));
    // 弹层里也要用，开着页面就一直留着它。
    final suggestions = ref.watch(budgetSuggestionsProvider);
    final data = ledger.valueOrNull;
    // 一条都没定过时，要按的都在正文里，右下角不再摆一个。
    final canAdd = data != null && _hasTargets(data) && !_starting(data);
    final inAppBar = addButtonInAppBar(context);

    return Scaffold(
      appBar: AppBar(
        title: const Text('预算'),
        actions: [
          MonthSwitcher(month: _month, onChanged: (value) => setState(() => _month = value)),
          if (canAdd && inAppBar) AppBarAddButton(label: '添加预算', onPressed: () => _add(data)),
        ],
      ),
      floatingActionButton: canAdd && !inAppBar
          ? FloatingActionButton.extended(
              onPressed: () => _add(data),
              icon: const Icon(Icons.add),
              label: const Text('添加预算'),
            )
          : null,
      body: AsyncValueView<LedgerData>(
        value: ledger,
        onRetry: () => ref.read(ledgerProvider.notifier).sync(),
        data: (data) => _body(data, stats, suggestions),
      ),
    );
  }

  static bool _hasTargets(LedgerData data) =>
      data.activeFunds.isNotEmpty || data.expenseCategories().isNotEmpty;

  /// 一条都没定过（或者正在一次定好几条）：页面是那份清单。
  bool _starting(LedgerData data) =>
      _hold ||
      !(data.categories.any((c) => _limitOf(data, Budget.scopeCategory, c.id) != null) ||
          data.activeFunds.any((f) => _limitOf(data, Budget.scopeFund, f.id) != null));

  Widget _body(LedgerData data, AsyncValue<StatsOverview> stats, AsyncValue<List<Budget>> suggestions) {
    if (!_hasTargets(data)) {
      return const EmptyState(
        title: '还没有可以定预算的东西',
        message: '先建几个板块或支出类别，再回来给它们定上限。',
        icon: Icons.pie_chart_outline,
      );
    }

    if (_starting(data)) return _starter(data, suggestions);

    final overview = stats.valueOrNull;
    final categories = _categoryLines(data, overview?.month);
    final funds = _fundLines(data, overview?.month);

    // 统计没回来又没报错 = 还在路上，画骨架；取不到就写「—」，不能拿 0 冒充「这个月一分没花」。
    final loading = overview == null && !stats.hasError;
    void retry() => ref.read(statsProvider(_month).notifier).refresh();
    final both = categories.isNotEmpty && funds.isNotEmpty;
    return ReadableListView(
      padding: const EdgeInsets.only(bottom: 96),
      children: [
        if (overview?.stale ?? false)
          OfflineNotice(onRetry: retry)
        else if (stats.hasError && overview == null)
          InlineError(message: '这个月的花销没取到，下面只显示预算金额。', onRetry: retry),
        if (_createError != null)
          InlineError(message: _createError!, onRetry: _creating ? null : () => _create(_left)),
        const SizedBox(height: 8),
        if (both) const SectionHeader('类别'),
        for (final line in categories) _row(data, line, loading),
        if (both) const SizedBox(height: LedgerLayout.itemGap),
        if (both) const SectionHeader('板块'),
        for (final line in funds) _row(data, line, loading),
      ],
    );
  }

  Widget _row(LedgerData data, _Line line, bool loading) => _BudgetRow(
    key: ValueKey('budget-${line.scope}-${line.refId}'),
    line: line,
    currency: ref.watch(baseCurrencyProvider),
    loading: loading,
    onTap: () => _edit(data, line.scope, line.refId, line.label),
  );

  // —— 定过的 ——

  List<_Line> _categoryLines(LedgerData data, MonthStats? stats) {
    final palette = LedgerColors.of(context);
    return [
      for (final (i, c) in data.categories.indexed)
        if (_limitOf(data, Budget.scopeCategory, c.id) case final limit?)
          _Line(
            scope: Budget.scopeCategory,
            refId: c.id,
            label: c.name,
            icon: c.icon,
            color: hexColor(c.color) ?? palette.fundColor(i),
            limitCents: limit,
            spentCents: _spentOf(stats, Budget.scopeCategory, c.id),
            monthOnly: data.budgetRow(Budget.scopeCategory, c.id, _month) != null,
          ),
    ];
  }

  List<_Line> _fundLines(LedgerData data, MonthStats? stats) => [
    for (final f in data.activeFunds)
      if (_limitOf(data, Budget.scopeFund, f.id) case final limit?)
        _Line(
          scope: Budget.scopeFund,
          refId: f.id,
          label: f.name,
          icon: f.icon,
          color: fundColorOf(context, f, data.fundIndex(f.id)),
          limitCents: limit,
          spentCents: _spentOf(stats, Budget.scopeFund, f.id),
          monthOnly: data.budgetRow(Budget.scopeFund, f.id, _month) != null,
        ),
  ];

  /// 这个月生效的上限，没定过是 null。和服务端同一个次序：这个月单独定的 > 每月默认 > 板块自己填的。
  int? _limitOf(LedgerData data, String scope, String refId) {
    final cents = data.budgetRow(scope, refId, _month) ?? data.monthlyBudgetOf(scope, refId);
    return cents != null && cents > 0 ? cents : null;
  }

  /// 这个月花了多少；统计没取到是 null。
  static int? _spentOf(MonthStats? stats, String scope, String refId) {
    if (stats == null) return null;
    for (final b in stats.budgets) {
      if (b.scope == scope && b.refId == refId) return b.spentCents;
    }
    if (scope == Budget.scopeFund) {
      for (final f in stats.byFund) {
        if (f.fundId == refId) return f.expenseCents;
      }
    } else {
      for (final c in stats.byCategory) {
        if (c.categoryId == refId) return c.expenseCents;
      }
    }
    return 0;
  }

  // —— 一条都没定过 ——

  Widget _starter(LedgerData data, AsyncValue<List<Budget>> suggestions) {
    final found = suggestions.valueOrNull;
    if (found == null) return const SkeletonList(rows: 4);
    final items =
        [
          for (final b in found)
            if (b.scope == Budget.scopeCategory && b.amountCents > 0 && data.category(b.refId) != null) b,
        ]..sort((a, b) => b.amountCents.compareTo(a.amountCents));
    final shown = items.take(_maxSuggestions).toList();
    if (shown.isEmpty) {
      return EmptyState(
        title: '还没有预算',
        message: '给类别或板块定个每月上限，快花完了首页会提醒。',
        icon: Icons.pie_chart_outline,
        actionLabel: '添加预算',
        onAction: () => _add(data),
      );
    }

    final theme = Theme.of(context);
    final picked = _picked ?? {for (final b in shown.take(_defaultPicks)) b.refId};
    final picks = [
      for (final b in shown)
        if (picked.contains(b.refId)) b,
    ];
    return ReadableListView(
      padding: const EdgeInsets.only(bottom: 96),
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(LedgerLayout.pagePadding, LedgerLayout.pagePadding, LedgerLayout.pagePadding, 8),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text('还没有预算', style: theme.textTheme.titleMedium),
              const SizedBox(height: 4),
              Text(
                '按最近三个月每月花的，给花得最多的几类定个上限。定完随时能改。',
                style: theme.textTheme.bodyMedium?.copyWith(color: theme.colorScheme.onSurfaceVariant),
              ),
            ],
          ),
        ),
        for (final b in shown)
          CheckboxListTile(
            key: ValueKey('budget-suggest-${b.refId}'),
            // 勾选框自带 11 的空白，左边少留一点才和上面的字对齐。
            contentPadding: const EdgeInsets.only(left: LedgerLayout.pagePadding - 11, right: LedgerLayout.pagePadding),
            controlAffinity: ListTileControlAffinity.leading,
            value: picked.contains(b.refId),
            onChanged: _creating
                ? null
                : (on) => setState(() => _picked = on! ? {...picked, b.refId} : ({...picked}..remove(b.refId))),
            title: Text(data.category(b.refId)!.name),
            secondary: MoneyText(b.amountCents, currency: ref.watch(baseCurrencyProvider)),
          ),
        Padding(
          padding: const EdgeInsets.all(LedgerLayout.pagePadding),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (_createError != null) ...[
                Text(_createError!, style: theme.textTheme.bodyMedium?.copyWith(color: theme.colorScheme.error)),
                const SizedBox(height: LedgerLayout.itemGap),
              ],
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  FilledButton(
                    key: const ValueKey('budget-create-all'),
                    onPressed: _creating || picks.isEmpty ? null : () => _create(picks, hold: true),
                    child: Text(
                      _creating
                          ? '正在定…'
                          : picks.isEmpty
                          ? '先勾几条'
                          : '定下这 ${picks.length} 条',
                    ),
                  ),
                  TextButton(
                    key: const ValueKey('budget-add-own'),
                    onPressed: _creating ? null : () => _add(data),
                    child: const Text('自己定一条'),
                  ),
                ],
              ),
            ],
          ),
        ),
      ],
    );
  }

  /// 逐条写成每月默认。断在半路就留着没定成的，再点一次只补剩下的。
  Future<void> _create(List<Budget> picks, {bool hold = false}) async {
    setState(() {
      _creating = true;
      _hold = hold;
      _createError = null;
    });
    final repo = ref.read(ledgerRepoProvider);
    final affected = _affected();
    final left = [...picks];
    String? error;
    while (left.isNotEmpty) {
      final b = left.first;
      try {
        await repo.setBudget(scope: b.scope, refId: b.refId, month: Budget.everyMonth, amountCents: b.amountCents);
        left.removeAt(0);
      } catch (e) {
        error = '还有 ${left.length} 条没定成：${describeError(e)}';
        break;
      }
    }
    if (left.length < picks.length) _recount(affected);
    if (!mounted) return;
    setState(() {
      _creating = false;
      _hold = false;
      _left = left;
      _createError = error;
    });
  }

  // —— 添加、修改 ——

  /// 上限变了要重算的月份：正看着的，和当月（首页的提醒看的是它）。先取好，页面关掉了也照样刷得到。
  List<StatsController> _affected() => [
    for (final month in {_month, Dates.currentMonth()}) ref.read(statsProvider(month).notifier),
  ];

  void _recount(List<StatsController> affected) {
    for (final stats in affected) {
      stats.refresh();
    }
  }

  Future<void> _edit(LedgerData data, String scope, String refId, String label) async {
    final affected = _affected();
    final changed = await showBudgetForm(
      context,
      data: data,
      scope: scope,
      refId: refId,
      label: label,
      month: _month,
    );
    if (changed) _recount(affected);
  }

  /// 还没定过的类别、板块列出来挑一个。
  Future<void> _add(LedgerData data) async {
    bool open(String scope, String refId) => _limitOf(data, scope, refId) == null;
    final categories = [
      for (final c in data.expenseCategories())
        if (open(Budget.scopeCategory, c.id)) c,
    ];
    final funds = [
      for (final f in data.activeFunds)
        if (open(Budget.scopeFund, f.id)) f,
    ];
    if (categories.isEmpty && funds.isEmpty) {
      manageToast(context, '类别和板块都定过预算了，点一条就能改。');
      return;
    }

    final suggestions = ref.read(budgetSuggestionsProvider).valueOrNull;
    final base = ref.read(baseCurrencyProvider);
    final picked = await showManageSheet<_Target>(context, (context) {
      final theme = Theme.of(context);
      ListTile tile(_Target target, String? icon, Color? color) {
        final cents = suggestedBudgetOf(suggestions, target.scope, target.refId);
        return ListTile(
          leading: CategoryIcon(icon, color: color),
          title: Text(target.label),
          trailing: cents == null
              ? null
              : Text('建议 ${Money.format(cents, currency: base)}', style: theme.textTheme.bodySmall),
          onTap: () => Navigator.of(context).pop(target),
        );
      }

      return SafeArea(
        child: ListView(
          shrinkWrap: true,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(LedgerLayout.pagePadding, 0, LedgerLayout.pagePadding, 8),
              child: Text('给哪个定预算？', style: theme.textTheme.titleMedium),
            ),
            for (final c in categories)
              tile((scope: Budget.scopeCategory, refId: c.id, label: c.name), c.icon, hexColor(c.color)),
            if (categories.isNotEmpty && funds.isNotEmpty) const Divider(),
            for (final f in funds)
              tile(
                (scope: Budget.scopeFund, refId: f.id, label: f.name),
                f.icon,
                fundColorOf(context, f, data.fundIndex(f.id)),
              ),
          ],
        ),
      );
    });
    if (picked == null || !mounted) return;
    await _edit(data, picked.scope, picked.refId, picked.label);
  }
}

typedef _Target = ({String scope, String refId, String label});

/// 定过的一条上限，和这个月花到哪儿了。
class _Line {
  const _Line({
    required this.scope,
    required this.refId,
    required this.label,
    required this.icon,
    required this.color,
    required this.limitCents,
    required this.spentCents,
    required this.monthOnly,
  });

  final String scope;
  final String refId;
  final String label;
  final String? icon;
  final Color color;
  final int limitCents;

  /// 统计还没回来、取不到都是 null。
  final int? spentCents;
  final bool monthOnly;
}

class _BudgetRow extends StatelessWidget {
  const _BudgetRow({
    super.key,
    required this.line,
    required this.currency,
    required this.loading,
    required this.onTap,
  });

  final _Line line;
  final String currency;
  final bool loading;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    String money(int cents) => Money.format(cents, currency: currency);

    final spent = line.spentCents;
    final progress = BudgetProgress(
      scope: line.scope,
      refId: line.refId,
      budgetCents: line.limitCents,
      spentCents: spent ?? 0,
    );
    return InkWell(
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: LedgerLayout.pagePadding, vertical: LedgerLayout.itemGap),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                CategoryIcon(line.icon, size: 18, color: line.color),
                const SizedBox(width: 8),
                Expanded(
                  child: Row(
                    children: [
                      Flexible(
                        child: Text(
                          line.label,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: theme.textTheme.bodyLarge,
                        ),
                      ),
                      if (line.monthOnly) ...[const SizedBox(width: 8), const ManageTag('仅本月')],
                    ],
                  ),
                ),
                const SizedBox(width: 8),
                if (spent != null)
                  Text(
                    progress.isOver
                        ? '超支 ${money(spent - line.limitCents)}'
                        : '还剩 ${money(progress.remainCents)}',
                    style: theme.textTheme.bodyLarge?.copyWith(
                      color: progress.isOver ? scheme.error : null,
                      fontFeatures: const [FontFeature.tabularFigures()],
                    ),
                  )
                else if (loading)
                  const Skeleton(width: 88, height: 16)
                else
                  Text('—', style: theme.textTheme.bodyLarge),
              ],
            ),
            if (spent != null) ...[
              const SizedBox(height: 8),
              LinearProgressIndicator(
                value: progress.ratio.clamp(0, 1).toDouble(),
                minHeight: 6,
                borderRadius: BorderRadius.circular(4),
                backgroundColor: LedgerColors.of(context).surface3,
                color: progress.isOver
                    ? scheme.error
                    : progress.isNear
                    ? LedgerColors.of(context).warning
                    : scheme.primary,
              ),
            ],
            const SizedBox(height: 4),
            Text(
              spent == null ? '上限 ${money(line.limitCents)}' : '花了 ${money(spent)} / ${money(line.limitCents)}',
              style: theme.textTheme.bodySmall,
            ),
          ],
        ),
      ),
    );
  }
}
