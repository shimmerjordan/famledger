import 'package:flutter/material.dart';

import '../../data/models/models.dart';
import '../../data/repos/assets_repo.dart';
import '../../data/repos/ledger_repo.dart';
import '../add_tx/account_picker.dart';
import '../add_tx/add_tx_memory.dart';
import '../add_tx/category_grid.dart';
import '../add_tx/fund_picker.dart';
import '../widgets/widgets.dart';
import 'asset_widgets.dart';

/// 表单先替人猜好的一项：亲手点过的（含「点掉了」）听人的，没点过的用猜的。
/// 两样都得在现在能选的范围里才算数 —— 换了币种，原来点的账户不在里面了，就重新猜。
class GuessedChoice {
  String? _picked;
  bool _touched = false;

  void pick(String? id) {
    _picked = id;
    _touched = true;
  }

  String? resolve(Iterable<String> ids, {String? guess}) {
    if (_touched && (_picked == null || ids.contains(_picked))) return _picked;
    return guess != null && ids.contains(guess) ? guess : null;
  }

  /// [resolve] 给的 [id] 是猜的，不是人亲手点的。
  bool guessed(String? id) => id != null && !(_touched && id == _picked);
}

/// 「同时记一笔」的开关。亲手拨过的听人的；没拨过的，一个多月以前的事默认不记：钱早就动过了，余额里已经算着，再记就是第二遍。
class RecordSwitch {
  bool? _picked;

  void pick(bool on) => _picked = on;

  /// 挑了账户、板块，就是要记。
  void want() => _picked ??= true;

  bool on(DateTime day, DateTime now) => _picked ?? !longPast(day, now);

  /// 因为日子久才替人关上的：底下说一声 [longPastHint]。
  bool offByAge(DateTime day, DateTime now) => _picked == null && longPast(day, now);

  static bool longPast(DateTime day, DateTime now) => now.difference(day).inDays > 31;
}

const String longPastHint = '一个多月以前的钱，余额里早就算着了，默认不再记';

/// 「同时记一笔」记到哪个账户、板块、类别。
class RecordTarget {
  final GuessedChoice account = GuessedChoice();
  final GuessedChoice fund = GuessedChoice();
  final GuessedChoice category = GuessedChoice();

  /// 现在各项的值。[guess] 是表单猜的，板块没猜就是默认板块。[currency] 给了就只认这个币种的账户。
  AssetRecord resolve(LedgerData ledger, {required bool income, required AddTxChoice guess, String? currency}) {
    final accountId = account.resolve(accountsIn(ledger, currency).map((a) => a.id), guess: guess.accountId);
    return AssetRecord(
      accountId: accountId,
      accountGuessed: account.guessed(accountId),
      fundId: fund.resolve(ledger.activeFunds.map((f) => f.id), guess: guess.fundId ?? defaultFundId(ledger)),
      categoryId: category.resolve(_categories(ledger, income).map((c) => c.id), guess: guess.categoryId),
    );
  }
}

/// 在用的、[currency] 币种的账户（钱要从同币种的账户走，服务端也是这么拦的）；null = 不限币种。
List<Account> accountsIn(LedgerData ledger, String? currency) => [
  for (final a in ledger.activeAccounts)
    if (currency == null || a.currency.toUpperCase() == currency.toUpperCase()) a,
];

List<TxCategory> _categories(LedgerData ledger, bool income) =>
    income ? ledger.incomeCategories() : ledger.expenseCategories();

/// 「同时记一笔」底下的三行：账户、板块、类别。平时只看见填好的值，要改哪项点哪项。
/// 都能不选：板块空着走默认板块，类别空着也记得进去。
class RecordTargetFields extends StatefulWidget {
  const RecordTargetFields({
    super.key,
    required this.ledger,
    required this.income,
    required this.target,
    required this.value,
    required this.onChanged,
    this.currency,
  });

  final LedgerData ledger;
  final bool income;

  /// 点了哪项就记进去，再 [onChanged] 让表单重画。
  final RecordTarget target;

  /// 现在各项的值（[RecordTarget.resolve] 给的）。
  final AssetRecord value;
  final VoidCallback onChanged;

  /// 只列这个币种的账户；null = 不限。
  final String? currency;

  @override
  State<RecordTargetFields> createState() => _RecordTargetFieldsState();
}

class _RecordTargetFieldsState extends State<RecordTargetFields> {
  String? _open;

  void _pick(GuessedChoice choice, String? id) {
    choice.pick(id);
    widget.onChanged();
  }

  Widget _section(String key, String label, {required Widget value, required Widget child, bool flush = false}) =>
      SummarySection(
        rowKey: ValueKey('record-$key'),
        label: label,
        value: value,
        expanded: _open == key,
        onToggle: () => setState(() => _open = _open == key ? null : key),
        flush: flush,
        child: child,
      );

  @override
  Widget build(BuildContext context) {
    final ledger = widget.ledger;
    final value = widget.value;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _section(
          'account',
          widget.income ? '收款账户' : '付款账户',
          value: SummaryText(ledger.account(value.accountId)?.name),
          child: AccountPicker(
            accounts: accountsIn(ledger, widget.currency),
            selectedId: value.accountId,
            onSelected: (id) => _pick(widget.target.account, id),
            emptyHint: widget.currency == null ? '还没有账户' : '没有${currencyName(widget.currency!)}账户，先空着也行',
          ),
        ),
        _section(
          'fund',
          '板块',
          value: SummaryFund(ledger, value.fundId, empty: '默认板块'),
          flush: true,
          child: FundPicker(
            funds: ledger.activeFunds,
            selectedId: value.fundId,
            onSelected: (id) => _pick(widget.target.fund, id),
          ),
        ),
        _section(
          'category',
          '类别',
          value: SummaryCategory(ledger.category(value.categoryId)),
          child: CategoryGrid(
            categories: _categories(ledger, widget.income),
            selectedId: value.categoryId,
            onSelected: (id) => _pick(widget.target.category, id == value.categoryId ? null : id),
          ),
        ),
      ],
    );
  }
}

/// 一行账户：平时只看见选的是哪个，点开才列出来挑；必填的还没有（猜不出）就自己摊开。
/// 控件 key：那一行 [keyPrefix]，里面的账户 `<keyPrefix>-<id>`。
class AccountSection extends StatefulWidget {
  const AccountSection({
    super.key,
    required this.keyPrefix,
    required this.label,
    required this.accounts,
    required this.selectedId,
    required this.onSelected,
    required this.emptyHint,
    this.emptyLabel,
  });

  final String keyPrefix;
  final String label;
  final List<Account> accounts;
  final String? selectedId;
  final ValueChanged<String?> onSelected;

  /// 一个能选的账户都没有时说的话。
  final String emptyHint;

  /// 可以空着的，空着时写这个（「没挂」），也不自己摊开；null = 必填。
  final String? emptyLabel;

  @override
  State<AccountSection> createState() => _AccountSectionState();
}

class _AccountSectionState extends State<AccountSection> {
  /// null = 没亲手开合过。
  bool? _open;

  @override
  Widget build(BuildContext context) {
    final selected = widget.accounts.where((a) => a.id == widget.selectedId).firstOrNull;
    final open = _open ?? (selected == null && widget.emptyLabel == null);
    return SummarySection(
      rowKey: ValueKey(widget.keyPrefix),
      label: widget.label,
      value: SummaryText(selected?.name, empty: widget.emptyLabel ?? '选一个'),
      expanded: open,
      onToggle: () => setState(() => _open = !open),
      child: AccountPicker(
        keyPrefix: widget.keyPrefix,
        accounts: widget.accounts,
        selectedId: widget.selectedId,
        onSelected: widget.onSelected,
        emptyHint: widget.emptyHint,
      ),
    );
  }
}
