import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../app/providers.dart';
import '../../app/theme.dart';
import '../../core/dates.dart';
import '../../core/money.dart';
import '../../data/models/models.dart';
import '../../data/repos/ledger_repo.dart';
import '../assets/asset_providers.dart';
import '../assets/asset_widgets.dart' show SegmentSummary, SyncErrorBanner;
import '../transactions/tx_actions.dart';
import '../widgets/widgets.dart';
import 'recurring_form.dart';

/// 行尾是 48dp 的按钮：右边只留 4，图标的右缘正好落在页边距上。
const EdgeInsets _actionRowPadding = EdgeInsets.only(left: LedgerLayout.pagePadding, right: 4);

/// 周期账单：房租、工资、会员费这类到点就有的，到日子服务端自己记上。
///
/// 从上往下：每月固定花多少 → 从历史流水里认出来的（点一下就生效）→ 已经在自动记的，按下一次的日子排。
class RecurringPage extends ConsumerStatefulWidget {
  const RecurringPage({super.key});

  @override
  ConsumerState<RecurringPage> createState() => _RecurringPageState();
}

class _RecurringPageState extends ConsumerState<RecurringPage> {
  Object? _syncError;

  /// 建好的、说了「不是固定的」的：新的建议取回来之前先拿掉。
  final Set<String> _gone = {};
  final Set<String> _busy = {};
  final Map<String, String> _errors = {};

  void _add() => showRecurringForm(context);

  Future<void> _refresh() async {
    Object? error;
    try {
      await ref.read(ledgerProvider.notifier).sync();
    } catch (e) {
      error = e;
    }
    if (!mounted) return;
    ref.invalidate(recurringSuggestionsProvider);
    setState(() => _syncError = error);
  }

  /// 照着认出来的建，一条一条来：有一条没建成，写在那一行上，不影响别的。
  Future<void> _accept(List<RecurringSuggestion> suggestions) async {
    final todo = [
      for (final s in suggestions)
        if (!_busy.contains(s.key)) s,
    ];
    if (todo.isEmpty) return;
    final container = ProviderScope.containerOf(context, listen: false);
    final messenger = ScaffoldMessenger.of(context);
    final repo = ref.read(recurringRepoProvider);
    setState(() {
      for (final s in todo) {
        _busy.add(s.key);
        _errors.remove(s.key);
      }
    });
    final made = <Recurring>[];
    for (final s in todo) {
      try {
        made.add(
          await repo.createFrom(
            s.transactionId,
            name: s.name,
            period: s.period,
            amountVaries: s.amountVaries,
            nextOn: s.nextOn,
          ),
        );
        if (mounted) setState(() => _gone.add(s.key));
      } catch (error) {
        if (mounted) setState(() => _errors[s.key] = '没建成：${describeError(error)}');
      } finally {
        if (mounted) setState(() => _busy.remove(s.key));
      }
    }
    if (made.isEmpty) return;
    refreshTxViews(container);
    messenger
      ..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(
          content: Text(made.length == 1 ? '以后${made.single.scheduleLabel}自动记一笔' : '以后这 ${made.length} 笔都自动记'),
        ),
      );
  }

  Future<void> _ignore(RecurringSuggestion s) async {
    if (_busy.contains(s.key)) return;
    final container = ProviderScope.containerOf(context, listen: false);
    final messenger = ScaffoldMessenger.of(context);
    final repo = ref.read(recurringRepoProvider);
    setState(() {
      _busy.add(s.key);
      _errors.remove(s.key);
    });
    try {
      await repo.ignore(s.key);
      if (mounted) setState(() => _gone.add(s.key));
      container.invalidate(recurringSuggestionsProvider);
      showActionSnackBar(
        messenger,
        SnackBar(
          content: Text('不再提醒「${s.name}」'),
          action: SnackBarAction(
            label: '撤销',
            onPressed: () => undoTx(container, messenger, () async {
              await repo.ignore(s.key, ignored: false);
              container.invalidate(recurringSuggestionsProvider);
            }, done: '「${s.name}」放回来了'),
          ),
        ),
      );
    } catch (error) {
      if (mounted) setState(() => _errors[s.key] = '没记下：${describeError(error)}');
    } finally {
      if (mounted) setState(() => _busy.remove(s.key));
    }
  }

  @override
  Widget build(BuildContext context) {
    ref.listen(recurringSuggestionsProvider, (_, next) {
      if (_gone.isNotEmpty && !next.isLoading) setState(_gone.clear);
    });
    final inAppBar = addButtonInAppBar(context);
    return Scaffold(
      appBar: AppBar(
        title: const Text('周期账单'),
        actions: [
          if (inAppBar) AppBarAddButton(label: '新建周期账单', onPressed: _add),
        ],
      ),
      floatingActionButton: inAppBar
          ? null
          : FloatingActionButton.extended(onPressed: _add, icon: const Icon(Icons.add), label: const Text('新建周期账单')),
      body: AsyncValueView<LedgerData>(
        value: ref.watch(ledgerProvider),
        onRetry: _refresh,
        data: (data) => RefreshIndicator(onRefresh: _refresh, child: _content(data)),
      ),
    );
  }

  Widget _content(LedgerData data) {
    final suggestions = ref.watch(recurringSuggestionsProvider);
    final found = [
      for (final s in suggestions.valueOrNull ?? const <RecurringSuggestion>[])
        if (!_gone.contains(s.key)) s,
    ];
    final items = _items(data);
    final banner = SyncErrorBanner(error: _syncError, onRetry: _refresh);
    if (items.isEmpty && found.isEmpty) {
      return ListView(
        children: [
          banner,
          // 还在认的时候先别说「没有」：下一秒可能就冒出来几条。
          if (suggestions.isLoading && !suggestions.hasValue)
            const SkeletonList(rows: 4)
          else
            EmptyState(
              title: '还没有周期账单',
              message: '房租、工资、话费这类到点就有的，建一条以后自动记；同一笔记够三次，也会在这里提醒你。',
              icon: Icons.event_repeat,
              actionLabel: '新建周期账单',
              onAction: _add,
            ),
        ],
      );
    }
    return ReadableListView(
      padding: const EdgeInsets.only(bottom: 96),
      children: [
        banner,
        ?_summary(data),
        if (found.isNotEmpty) ...[
          SectionHeader(
            '认出来的',
            padding: const EdgeInsets.fromLTRB(LedgerLayout.pagePadding, LedgerLayout.itemGap, LedgerLayout.pagePadding, 0),
            trailing: found.length < 2
                ? null
                : TextButton(
                    key: const ValueKey('recurring-accept-all'),
                    onPressed: _busy.isEmpty ? () => _accept(found) : null,
                    child: const Text('全部自动记'),
                  ),
          ),
          for (final s in found)
            _SuggestionTile(
              suggestion: s,
              data: data,
              busy: _busy.contains(s.key),
              error: _errors[s.key],
              onAccept: () => _accept([s]),
              onIgnore: () => _ignore(s),
            ),
          if (items.isNotEmpty)
            const SectionHeader(
              '已在自动记',
              padding: EdgeInsets.fromLTRB(LedgerLayout.pagePadding, LedgerLayout.groupGap, LedgerLayout.pagePadding, 4),
            ),
        ],
        for (final item in items) _ItemTile(item: item),
      ],
    );
  }

  /// 每月固定花多少、进多少：按季、按年的摊到每个月；转账只是挪地方，不算。
  Widget? _summary(LedgerData data) {
    var expense = const CurrencyAmounts();
    var income = const CurrencyAmounts();
    for (final r in data.recurring.where((r) => r.enabled)) {
      if (r.isExpense) expense = expense.add(r.currency, r.monthlyCents);
      if (r.isIncome) income = income.add(r.currency, r.monthlyCents);
    }
    for (final f in data.activeFunds.where((f) => f.hasMonthlyIncome)) {
      income = income.add(data.account(f.incomeAccountId)?.currency ?? 'CNY', f.monthlyIncomeCents!);
    }
    if (expense.isZero && income.isZero) return null;
    if (expense.isZero) {
      return SegmentSummary(
        label: '每月固定收入',
        value: CurrencyTotal(income, size: MoneySize.title, signed: true),
      );
    }
    return SegmentSummary(
      label: '每月固定支出',
      value: CurrencyTotal(expense, size: MoneySize.title),
      lines: [
        if (!income.isZero)
          Text(
            '固定收入 ${formatAmounts(
              income,
              base: ref.watch(baseCurrencyProvider),
              signed: true,
              convertTo: ref.watch(displayCurrencyOverrideProvider),
              fx: ref.watch(fxRatesProvider),
            )}',
            style: Theme.of(context).textTheme.bodySmall,
          ),
      ],
    );
  }

  /// 周期账单，加上板块自己挂着的每月固定进账：停用的沉底，其余按下一次的日子排。
  List<_Item> _items(LedgerData data) {
    final today = ref.watch(assetClockProvider)();
    Color colorOf(Fund? fund) => fund == null
        ? Theme.of(context).colorScheme.onSurfaceVariant
        : fundColorOf(context, fund, data.funds.indexWhere((f) => f.id == fund.id));

    return [
      for (final r in data.recurring)
        _Item(
          key: 'recurring-${r.id}',
          icon: r.isTransfer ? 'swap_horiz' : data.category(r.categoryId)?.icon,
          color: colorOf(data.fund(r.fundId)),
          name: r.name,
          type: r.type,
          cents: r.amountCents,
          currency: r.currency,
          varies: r.amountVaries,
          nextOn: r.nextOn,
          enabled: r.enabled,
          facts: [
            r.periodLabel,
            if (!r.enabled)
              '已停用'
            else if (r.endOn != null && r.endOn!.compareTo(r.nextOn) < 0)
              '已经到期'
            else
              '下次 ${_dayOf(r.nextOn, today)}',
            ?_route(data, r),
          ],
          onTap: () => showRecurringForm(context, existing: r),
        ),
      for (final f in data.activeFunds.where((f) => f.hasMonthlyIncome))
        _Item(
          key: 'recurring-fund-${f.id}',
          icon: data.category(f.incomeCategoryId)?.icon ?? 'savings',
          color: colorOf(f),
          name: f.name,
          type: 'income',
          cents: f.monthlyIncomeCents!,
          currency: data.account(f.incomeAccountId)?.currency ?? 'CNY',
          nextOn: _nextIncomeOn(f, today),
          facts: ['每月', '下次 ${_dayOf(_nextIncomeOn(f, today), today)}', '板块固定进账'],
          onTap: () => context.push('/funds/${f.id}/edit'),
        ),
    ]..sort((a, b) => a.enabled == b.enabled ? a.nextOn.compareTo(b.nextOn) : (a.enabled ? -1 : 1));
  }

  /// 走哪个账户；转账写「从 → 到」，没填账户就写板块。
  String? _route(LedgerData data, Recurring r) {
    if (!r.isTransfer) return data.account(r.accountId)?.name;
    final from = data.account(r.accountId)?.name ?? data.fund(r.fundId)?.name;
    final to = data.account(r.toAccountId)?.name ?? data.fund(r.toFundId)?.name;
    return from == null || to == null ? from ?? to : '$from → $to';
  }

  /// 板块进账的下一次：这个月的日子还没到就是这个月，否则下个月；还没开始的从开始那个月算。
  static String _nextIncomeOn(Fund fund, DateTime today) {
    final day = fund.incomeDay ?? 1;
    var month = Dates.monthKey(DateTime(today.year, today.month + (today.day < day ? 0 : 1)));
    final start = fund.incomeStartMonth;
    if (start != null && start.compareTo(month) > 0) month = start;
    return '$month-${day.toString().padLeft(2, '0')}';
  }

  /// 「今天」「明天」「1月5日」。说的都是往后的事，一年以内不写年份。
  static String _dayOf(String iso, DateTime today) {
    final day = DateTime.tryParse(iso);
    if (day == null) return '没填';
    final days = DateTime(day.year, day.month, day.day).difference(DateTime(today.year, today.month, today.day)).inDays;
    if (days == 0 || days == 1 || days > 365) return Dates.dayLabel(day, now: today);
    return '${day.month}月${day.day}日';
  }
}

/// 列表里的一行：一条周期账单，或者板块上挂着的每月固定进账。
class _Item {
  const _Item({
    required this.key,
    required this.icon,
    required this.color,
    required this.name,
    required this.type,
    required this.cents,
    required this.currency,
    this.varies = false,
    required this.nextOn,
    this.enabled = true,
    required this.facts,
    required this.onTap,
  });

  final String key;
  final String? icon;
  final Color color;
  final String name;
  final String type;
  final int cents;
  final String currency;
  final bool varies;
  final String nextOn;
  final bool enabled;
  final List<String> facts;
  final VoidCallback onTap;
}

class _ItemTile extends StatelessWidget {
  const _ItemTile({required this.item});

  final _Item item;

  @override
  Widget build(BuildContext context) => ListTile(
    key: ValueKey(item.key),
    leading: CategoryIcon(
      item.icon,
      background: true,
      color: item.enabled ? item.color : Theme.of(context).colorScheme.onSurfaceVariant,
    ),
    title: Text(
      item.name,
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      style: item.enabled ? null : TextStyle(color: Theme.of(context).colorScheme.onSurfaceVariant),
    ),
    subtitle: Text(item.facts.join(' · '), maxLines: 1, overflow: TextOverflow.ellipsis),
    trailing: _Amount(
      type: item.type,
      cents: item.cents,
      currency: item.currency,
      varies: item.varies,
      muted: !item.enabled,
    ),
    onTap: item.onTap,
  );
}

/// 认出来的一条：点「自动记」就生效，✕ 是「不是固定的」。
class _SuggestionTile extends ConsumerWidget {
  const _SuggestionTile({
    required this.suggestion,
    required this.data,
    required this.busy,
    required this.error,
    required this.onAccept,
    required this.onIgnore,
  });

  final RecurringSuggestion suggestion;
  final LedgerData data;
  final bool busy;
  final String? error;
  final VoidCallback onAccept;
  final VoidCallback onIgnore;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final theme = Theme.of(context);
    final s = suggestion;
    final fund = data.fund(s.fundId);
    final cents = s.type == Transaction.typeExpense ? -s.amountCents : s.amountCents;
    final target = ref.watch(displayCurrencyOverrideProvider);
    // 缺汇率就照原币写，符号说得清是哪种钱。
    final converted = target == null ? null : ref.watch(fxRatesProvider).convert(cents, s.currency, target);
    final amount = Money.format(
      converted ?? cents,
      currency: converted == null ? s.currency : target!,
      signed: s.isIncome,
    );
    return ListTile(
      key: ValueKey('suggestion-${s.key}'),
      contentPadding: _actionRowPadding,
      leading: CategoryIcon(
        s.isTransfer ? 'swap_horiz' : data.category(s.categoryId)?.icon,
        background: true,
        color: fund == null
            ? theme.colorScheme.onSurfaceVariant
            : fundColorOf(context, fund, data.funds.indexWhere((f) => f.id == fund.id)),
      ),
      title: Text(s.name, maxLines: 1, overflow: TextOverflow.ellipsis),
      subtitle: error != null
          ? Text(error!, style: theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.error))
          : Text.rich(
              TextSpan(
                children: [
                  if (s.amountVaries) const TextSpan(text: '约 '),
                  TextSpan(
                    text: amount,
                    style: MoneyText.styleFor(context, cents, signed: s.isIncome, size: MoneySize.small),
                  ),
                  TextSpan(text: ' · ${s.scheduleLabel} · 记过 ${s.count} 次'),
                ],
              ),
            ),
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          TextButton(
            key: ValueKey('suggestion-accept-${s.key}'),
            onPressed: busy ? null : onAccept,
            child: const Text('自动记'),
          ),
          IconButton(
            key: ValueKey('suggestion-ignore-${s.key}'),
            tooltip: '不是固定的',
            icon: const Icon(Icons.close, size: 20),
            onPressed: busy ? null : onIgnore,
          ),
        ],
      ),
    );
  }
}

/// 一笔的金额，和流水列表同一套正负号；每次不一样的前面写「约」，还没有数的写「金额不定」。
class _Amount extends StatelessWidget {
  const _Amount({
    required this.type,
    required this.cents,
    required this.currency,
    required this.varies,
    this.muted = false,
  });

  final String type;
  final int cents;
  final String currency;
  final bool varies;
  final bool muted;

  @override
  Widget build(BuildContext context) {
    final small = Theme.of(context).textTheme.bodySmall;
    if (cents == 0) return Text('金额不定', style: small);
    final money = MultiCurrencyAmount(
      type == Transaction.typeExpense ? -cents : cents,
      currency: currency,
      signed: type == Transaction.typeIncome,
      muted: muted,
    );
    if (!varies) return money;
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [Text('约 ', style: small), Flexible(child: money)],
    );
  }
}
