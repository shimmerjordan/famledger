import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/providers.dart';
import '../../core/dates.dart';
import '../../core/money.dart';
import '../../data/models/models.dart';
import '../../data/repos/ledger_repo.dart';
import '../widgets/widgets.dart';
import 'manage_widgets.dart';

/// [suggestions] 里给 [refId] 的建议上限；没有建议（花得太少、服务端没这个接口）是 null。
int? suggestedBudgetOf(List<Budget>? suggestions, String scope, String refId) {
  for (final b in suggestions ?? const <Budget>[]) {
    if (b.scope == scope && b.refId == refId && b.amountCents > 0) return b.amountCents;
  }
  return null;
}

/// 给一个板块或类别定上限。存过、删过返回 true。
Future<bool> showBudgetForm(
  BuildContext context, {
  required LedgerData data,
  required String scope,
  required String refId,
  required String label,
  required String month,
}) async =>
    await showManageSheet<bool>(
      context,
      (_) => BudgetFormSheet(data: data, scope: scope, refId: refId, label: label, month: month),
    ) ??
    false;

/// 预算弹层：一个金额，默认每个月都按它；要单独定这个月就打开下面那个开关。
class BudgetFormSheet extends ConsumerStatefulWidget {
  const BudgetFormSheet({
    super.key,
    required this.data,
    required this.scope,
    required this.refId,
    required this.label,
    required this.month,
  });

  final LedgerData data;
  final String scope;
  final String refId;
  final String label;

  /// 正在看的月份 `YYYY-MM`：「只用在这个月」说的就是它。
  final String month;

  @override
  ConsumerState<BudgetFormSheet> createState() => _BudgetFormSheetState();
}

class _BudgetFormSheetState extends ConsumerState<BudgetFormSheet> {
  /// 「仅本月」那一行的金额，null = 没这行。
  late final int? _monthRow = widget.data.budgetRow(widget.scope, widget.refId, widget.month);

  /// 预算表里「每月默认」那一行的金额，null = 没这行（上限可能记在板块自己身上）。
  late final int? _everyRow = widget.data.budgetRow(widget.scope, widget.refId, Budget.everyMonth);

  /// 每月默认现在是多少，不管记在哪儿。
  late final int? _monthly = widget.data.monthlyBudgetOf(widget.scope, widget.refId);

  late final TextEditingController _amount = TextEditingController(
    text: _input(
      _monthRow ??
          _monthly ??
          suggestedBudgetOf(ref.read(budgetSuggestionsProvider).valueOrNull, widget.scope, widget.refId),
    ),
  );

  /// 开着的时候按「现在到底有没有本月那一行」来定，不是瞎猜。
  late bool _monthOnly = _monthRow != null;

  bool _busy = false;
  String? _error;

  static String _input(int? cents) => cents == null || cents <= 0 ? '' : Money.input(cents);

  @override
  void dispose() {
    _amount.dispose();
    super.dispose();
  }

  Future<void> _run(Future<void> Function(LedgerRepo repo) action) async {
    setState(() {
      _busy = true;
      _error = null;
    });
    final navigator = Navigator.of(context);
    final repo = ref.read(ledgerRepoProvider);
    try {
      await action(repo);
      navigator.pop(true);
    } catch (e) {
      if (mounted) {
        setState(() {
          _busy = false;
          _error = describeError(e);
        });
      }
    }
  }

  Future<void> _put(LedgerRepo repo, String month, int? cents) =>
      repo.setBudget(scope: widget.scope, refId: widget.refId, month: month, amountCents: cents);

  Future<void> _save() async {
    final cents = Money.tryParse(_amount.text.trim());
    if (cents == null || cents <= 0) {
      setState(() => _error = '填一个大于 0 的金额，比如 1500。');
      return;
    }
    await _run((repo) async {
      await _put(repo, _monthOnly ? widget.month : Budget.everyMonth, cents);
      // 从「只用在这个月」改回每月默认时，这个月那一行还在的话会盖住新的默认值——
      // 存完默认值顺手把它删掉，不然看着像没保存上。
      if (!_monthOnly && _monthRow != null) await _put(repo, widget.month, null);
    });
  }

  Future<void> _remove() async {
    final month = Dates.monthLabel(widget.month);
    final monthly = _monthly;
    final ok = await confirmDestructive(
      context,
      title: '删除「${widget.label}」的预算？',
      message: _monthRow == null
          ? '每月默认的上限会被去掉，之后不再提醒超支。'
          : monthly == null
          ? '只去掉 $month 这一个月的上限。'
          : '去掉 $month 的单独上限，这个月会回到每月默认的 ${_money(monthly)}。',
      confirmLabel: '删除预算',
    );
    if (!ok || !mounted) return;
    await _run((repo) async {
      // 删的是真实存在的那一行，和上面的开关拨在哪边无关。
      if (_monthRow != null) return _put(repo, widget.month, null);
      if (_everyRow != null) await _put(repo, Budget.everyMonth, null);
      // 板块自己也记着一个月预算：不一起清掉，删了预算表那行又会退回到它，等于没删。
      if (widget.scope == Budget.scopeFund && widget.data.fund(widget.refId)?.monthlyBudgetCents != null) {
        await repo.updateFund(widget.refId, const {'monthlyBudgetCents': null});
      }
    });
  }

  String _money(int cents) => Money.format(cents, currency: ref.read(baseCurrencyProvider));

  @override
  Widget build(BuildContext context) {
    final month = Dates.monthLabel(widget.month);
    final monthly = _monthly;
    final suggested = suggestedBudgetOf(
      ref.watch(budgetSuggestionsProvider).valueOrNull,
      widget.scope,
      widget.refId,
    );
    final removable = _monthRow != null || monthly != null;
    return ManageSheet(
      title: '${widget.label} 的预算',
      busy: _busy,
      error: _error,
      onSubmit: _save,
      secondaryLabel: removable ? '删除预算' : null,
      onSecondary: removable ? _remove : null,
      children: [
        ManageField(
          label: _monthOnly ? '$month的上限' : '每月上限',
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              TextField(
                key: const ValueKey('budget-amount'),
                controller: _amount,
                autofocus: true,
                keyboardType: const TextInputType.numberWithOptions(decimal: true),
                decoration: InputDecoration(
                  prefixText: '${Money.symbolFor(ref.watch(baseCurrencyProvider))} ',
                  hintText: '1500',
                ),
              ),
              if (suggested != null) _suggestion(context, suggested),
            ],
          ),
        ),
        SwitchListTile(
          key: const ValueKey('budget-month-only'),
          contentPadding: EdgeInsets.zero,
          title: Text('只用在 $month'),
          subtitle: _scopeNote(month, monthly),
          value: _monthOnly,
          onChanged: _busy ? null : (value) => setState(() => _monthOnly = value),
        ),
      ],
    );
  }

  /// 开关拨过去会怎样，只在和平时不一样的时候说。
  Widget? _scopeNote(String month, int? monthly) => _monthOnly
      ? Text(monthly == null ? '其他月份没有上限' : '其他月份还按每月默认的 ${_money(monthly)}')
      : _monthRow == null
      ? null
      : Text('$month 原来的单独上限会一起去掉');

  /// 「按最近三个月，建议 ¥X」，和框里填的不一样时才给「填上」。
  Widget _suggestion(BuildContext context, int cents) => ConstrainedBox(
    constraints: const BoxConstraints(minHeight: 48),
    child: Row(
      children: [
        Flexible(
          child: Text('按最近三个月，建议 ${_money(cents)}', style: Theme.of(context).textTheme.bodySmall),
        ),
        ValueListenableBuilder(
          valueListenable: _amount,
          builder: (context, value, _) => Money.tryParse(value.text.trim()) == cents
              ? const SizedBox.shrink()
              : TextButton(onPressed: () => _amount.text = Money.input(cents), child: const Text('填上')),
        ),
      ],
    ),
  );
}
