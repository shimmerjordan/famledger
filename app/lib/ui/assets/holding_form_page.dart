import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../app/providers.dart';
import '../../app/theme.dart';
import '../../core/dates.dart';
import '../../core/ids.dart';
import '../../core/money.dart';
import '../../data/models/market_guess.dart';
import '../../data/models/models.dart';
import '../../data/repos/ledger_repo.dart';
import '../add_tx/add_tx_memory.dart';
import '../add_tx/picker_field.dart';
import '../settings/account_form.dart';
import '../widgets/widgets.dart';
import 'asset_providers.dart';
import 'asset_widgets.dart';
import 'invest_tab.dart';
import 'record_target.dart';

/// 服务端对代码的限制（会拼进行情 URL）。
final RegExp _codePattern = RegExp(r'^[0-9A-Za-z._-]{1,20}$');

/// 新建 / 编辑一笔理财。品类先照最近一笔的来（第一笔才一上来就摊开挑），下面的字段跟着记法变：
/// 份额类填份额、成本、价格；定期类填本金、年化、到期日；金额类填本金和当前金额。
/// 新建时默认「同时记一笔转账」：买理财是把钱挪到投资账户，不是花掉；两个账户先替人选好。
/// 市场按代码认；不常填的（市场、自动行情、在哪买的、备注……）收在「更多」里。
///
/// 平时份额、本金在详情页存取 / 加减仓；记错了在编辑页「数额」一节直接改（份额、成本 / 本金、已实现收益、
/// 当前金额、是否结清），只改这笔理财上的数，不补记流水。
/// 新建时能顺带填记账前已经到手的分红（基金、股票）/ 利息（定期类），不用建完再去详情里一笔笔补；不记流水。
///
/// 投资账户跟着转账走：净资产只给挂了账户的持仓补浮盈，前提是成本已经以转账记进那个账户
/// （`server/src/modules/holdings.js`）。所以新建时关掉转账就不让挂账户；编辑时有成本的持仓
/// 挂上要说清成本从哪个账户转进来、换账户会补一笔移仓转账、不能直接解绑。
class HoldingFormPage extends ConsumerStatefulWidget {
  const HoldingFormPage({super.key, this.id});

  final String? id;

  @override
  ConsumerState<HoldingFormPage> createState() => _HoldingFormPageState();
}

class _HoldingFormPageState extends ConsumerState<HoldingFormPage> {
  final TextEditingController _name = TextEditingController();
  final TextEditingController _code = TextEditingController();
  final TextEditingController _quantity = TextEditingController();
  final TextEditingController _cost = TextEditingController();
  final TextEditingController _price = TextEditingController();
  final TextEditingController _note = TextEditingController();
  final TextEditingController _institution = TextEditingController();
  final TextEditingController _rate = TextEditingController();
  final TextEditingController _rateMax = TextEditingController();
  final TextEditingController _value = TextEditingController();
  final TextEditingController _realized = TextEditingController();

  String _kind = Holding.kindFund;
  bool _kindOpen = false;
  DateTime? _maturesOn;

  /// 亲手点过的市场；没点过就按代码认（[_market]）。
  String? _pickedMarket;
  final FocusNode _codeFocus = FocusNode();
  bool _auto = true;
  DateTime _openedOn = DateTime.now();
  final RecordSwitch _recordSwitch = RecordSwitch();
  bool get _record => _recordSwitch.on(_openedOn, DateTime.now());

  /// 投资账户、转出账户：先替人选好，点过的听人的。
  final GuessedChoice _invest = GuessedChoice();
  final GuessedChoice _from = GuessedChoice();

  /// 编辑时：非份额类标成「已结清」（份额置 0）。
  bool _cleared = false;

  /// 这笔理财是什么币（美股、港股按当地币记）；新建默认家庭基准币，两个账户只在这个币种里挑。
  late String _currency = ref.read(baseCurrencyProvider);

  /// 编辑前挂着、而且账户还在的那个；账户删了就当没挂（服务端也这么算）。
  String? _boundAccountId;

  /// 编辑时：原来记着的那笔。
  Holding? _saved;
  bool _bound = false;

  /// 幂等键：这张表单的每次重试都沿用它，回应丢了再点保存也只开一次仓。
  final String _clientId = newClientId();
  bool _busy = false;
  String? _error;

  bool get _editing => widget.id != null;

  InvestMode get _mode => Holding.modeOf(_kind);

  bool get _canAuto =>
      _mode == InvestMode.unit &&
      _kind != Holding.kindGold &&
      Holding.autoMarkets.contains(_market) &&
      _code.text.trim().isNotEmpty;

  /// 份额类各品类能选的市场：基金是场外 / 场内，股票是沪深北和其他（港美股），黄金不选。
  List<String> get _marketsForKind => switch (_kind) {
    Holding.kindFund => const ['fund', 'sh', 'sz'],
    Holding.kindStock => const ['sh', 'sz', 'bj', 'other'],
    _ => const ['other'],
  };

  /// 市场：点过的听人的；编辑时品类和代码都没动就还是原来记的；其余按代码认。
  String get _market {
    final picked = _pickedMarket;
    if (picked != null && _marketsForKind.contains(picked)) return picked;
    final code = _code.text.trim();
    final saved = _saved;
    if (saved != null && saved.kind == _kind && (saved.code ?? '') == code) {
      return Holding.markets.contains(saved.market) ? saved.market : 'other';
    }
    return guessMarket(_kind, code) ?? (_kind == Holding.kindFund ? 'fund' : 'other');
  }

  String _marketName(String m) =>
      _kind == Holding.kindFund && m != 'fund' ? '场内（${Holding.marketLabels[m]}）' : Holding.marketLabels[m]!;

  /// 代码还没打完、认不出：先不急着说「没有行情」，也别让现价那一栏跟着闪。
  bool get _typingCode =>
      _codeFocus.hasFocus &&
      _pickedMarket == null &&
      _code.text.trim().isNotEmpty &&
      guessMarket(_kind, _code.text) == null;

  /// 代码右边那句：认成了哪个市场、价格是不是自动更新。
  String get _codeHint {
    if (_code.text.trim().isEmpty || _typingCode) return '填了就自动更新价格';
    if (_auto && _canAuto) return '${_marketName(_market)}，价格自动更新';
    return _market == 'other' ? '没有行情，现价自己填' : '${_marketName(_market)}，现价自己填';
  }

  /// 现价：有自动行情就不用填；代码和名称都还空着时先不摆出来。
  bool get _needsPrice =>
      _kind == Holding.kindGold ||
      (!(_auto && _canAuto) && !_typingCode && (_code.text.trim().isNotEmpty || _name.text.trim().isNotEmpty));

  @override
  void initState() {
    super.initState();
    _codeFocus.addListener(() {
      if (mounted) setState(() {});
    });
  }

  @override
  void dispose() {
    _codeFocus.dispose();
    for (final c in [_name, _code, _quantity, _cost, _price, _note, _institution, _rate, _rateMax, _value, _realized]) {
      c.dispose();
    }
    super.dispose();
  }

  /// 换品类：市场由 [_market] 跟着换；跨记法时份额类的字段不带过去（没用）。选完就收起来。
  void _setKind(String kind) {
    setState(() {
      _kind = kind;
      _kindOpen = false;
      _error = null;
    });
  }

  /// 期限预设：定期按月，逆回购按天；点了从起息日往后推。
  static const Map<String, int> _termMonths = {'3 个月': 3, '6 个月': 6, '1 年': 12, '2 年': 24, '3 年': 36, '5 年': 60};
  static const Map<String, int> _repoDays = {'1 天': 1, '2 天': 2, '3 天': 3, '7 天': 7, '14 天': 14, '28 天': 28, '91 天': 91};

  DateTime _addMonths(DateTime from, int months) {
    final total = from.year * 12 + from.month - 1 + months;
    final year = total ~/ 12;
    final month = total % 12 + 1;
    final last = DateTime(year, month + 1, 0).day;
    return DateTime(year, month, from.day > last ? last : from.day);
  }

  void _bind(Holding h, LedgerData ledger) {
    if (_bound) return;
    _bound = true;
    _saved = h;
    _kind = h.kind;
    _currency = h.currency;
    _institution.text = h.institution ?? '';
    _rate.text = h.rateE6 == null ? '' : formatRateE6(h.rateE6!).replaceAll('%', '');
    _rateMax.text = h.rateMaxE6 == null ? '' : formatRateE6(h.rateMaxE6!).replaceAll('%', '');
    _maturesOn = localDate(h.maturesOn);
    _name.text = h.name;
    _code.text = h.code ?? '';
    // 原来没代码的，补上代码就跟新建一样自动更新价格。
    _auto = h.isAuto || (h.code ?? '').isEmpty;
    _openedOn = localDate(h.openedOn) ?? DateTime.now();
    _boundAccountId = ledger.account(h.accountId) == null ? null : h.accountId;
    _note.text = h.note ?? '';
    // 「数额」一节的初值：就是现在记着的数，改哪个发哪个。
    _quantity.text = formatE4(h.quantityE4);
    _cost.text = Money.input(h.costCents);
    _realized.text = Money.input(h.realizedCents);
    _value.text = h.valueCents == null ? '' : Money.input(h.valueCents!);
    _cleared = h.isCleared;
  }

  /// 最近的一笔理财（按买入日）；[kind] 给了就只看这一类的。
  Holding? _latest(LedgerData ledger, {String? kind}) {
    Holding? found;
    for (final h in ledger.holdings) {
      if (kind != null && h.kind != kind) continue;
      if (found == null || h.openedOn.compareTo(found.openedOn) > 0) found = h;
    }
    return found;
  }

  /// 新建：品类先照最近一笔理财的来；一笔都没有就一上来摊开让人挑。
  void _prefill(LedgerData ledger) {
    if (_bound) return;
    _bound = true;
    final last = _latest(ledger);
    if (last == null) {
      _kindOpen = true;
    } else {
      _kind = last.kind;
    }
  }

  /// 能挂的投资账户。新建时只列这个币种的（钱要从同币种的账户走，服务端也这么拦）；
  /// 编辑时连原来挂着、后来归档了的那个也列上，才看得出现在挂在哪。
  List<Account> _investAccounts(LedgerData ledger) => _editing
      ? [
          for (final a in ledger.accounts)
            if (a.id == _boundAccountId || (a.kind == 'invest' && !a.archived)) a,
        ]
      : [
          for (final a in accountsIn(ledger, _currency))
            if (a.kind == 'invest') a,
        ];

  /// 投资账户：编辑时是原来挂的；新建时同类理财上次挂哪个就是哪个，再不然只有一个就是它。
  String? _investIn(LedgerData ledger) {
    final ids = [for (final a in _investAccounts(ledger)) a.id];
    final guesses = _editing
        ? [_boundAccountId]
        : [_latest(ledger, kind: _kind)?.accountId, if (ids.length == 1) ids.single];
    return _invest.resolve(ids, guess: guesses.where(ids.contains).firstOrNull);
  }

  List<Account> _fromAccounts(LedgerData ledger) {
    final invest = _investIn(ledger);
    return [
      for (final a in accountsIn(ledger, _currency))
        if (a.kind != 'invest' && a.id != invest) a,
    ];
  }

  /// 转出账户：新建时照上次记转账（没有就记支出）用的那个；编辑时补挂的是旧账，不替人猜。
  String? _fromIn(LedgerData ledger, AddTxMemory memory) {
    final ids = [for (final a in _fromAccounts(ledger)) a.id];
    final guesses = _editing
        ? const <String?>[]
        : [memory.forType(Transaction.typeTransfer).accountId, memory.forType(Transaction.typeExpense).accountId];
    return _from.resolve(ids, guess: guesses.where(ids.contains).firstOrNull);
  }

  /// 编辑页的「数额」：记错了直接改成对的数（服务端 PATCH，只改持仓、不补记流水）。
  List<Widget> _calibrateFields(ThemeData theme, Holding h) {
    final unit = _mode == InvestMode.unit;
    final gold = _kind == Holding.kindGold;
    final insurance = _kind == Holding.kindInsurance;
    return [
      const SizedBox(height: LedgerLayout.groupGap),
      const SectionHeader('数额（记错了直接改）'),
      Padding(
        padding: const EdgeInsets.symmetric(horizontal: LedgerLayout.pagePadding),
        child: Text(
          '只改这笔理财上的数，不补记流水${h.accountId == null ? '' : '；挂着投资账户的，账户余额要到「账户」里另外校准'}。',
          style: theme.textTheme.bodySmall,
        ),
      ),
      if (unit)
        PickerField(
          key: const ValueKey('holding-field-quantity'),
          label: gold ? '克数' : '份额',
          child: TextField(
            key: const ValueKey('holding-quantity'),
            controller: _quantity,
            keyboardType: const TextInputType.numberWithOptions(decimal: true),
            decoration: InputDecoration(suffixText: gold ? '克' : '份'),
          ),
        ),
      PickerField(
        key: const ValueKey('holding-field-cost'),
        label: unit ? '成本' : insurance ? '已交保费' : '本金',
        trailing: Text(unit ? '还持有的那部分花了多少' : '还在里面的本金', style: theme.textTheme.bodySmall),
        child: TextField(
          key: const ValueKey('holding-cost'),
          controller: _cost,
          keyboardType: const TextInputType.numberWithOptions(decimal: true),
          decoration: InputDecoration(prefixText: '$_sym '),
        ),
      ),
      if (_mode == InvestMode.balance)
        PickerField(
          key: const ValueKey('holding-field-value'),
          label: insurance ? '现金价值' : '当前金额',
          trailing: Text('空着 = 按本金', style: theme.textTheme.bodySmall),
          child: TextField(
            key: const ValueKey('holding-value'),
            controller: _value,
            keyboardType: const TextInputType.numberWithOptions(decimal: true),
            decoration: InputDecoration(prefixText: '$_sym '),
          ),
        ),
      PickerField(
        key: const ValueKey('holding-field-realized'),
        label: _mode == InvestMode.deposit ? '已领利息' : '已实现收益',
        trailing: Text(
          _mode == InvestMode.deposit ? '估值会扣掉它' : '卖出赚的、分红；亏了写负数',
          style: theme.textTheme.bodySmall,
        ),
        child: TextField(
          key: const ValueKey('holding-realized'),
          controller: _realized,
          keyboardType: const TextInputType.numberWithOptions(decimal: true, signed: true),
          decoration: InputDecoration(prefixText: '$_sym '),
        ),
      ),
      if (!unit)
        SwitchListTile(
          key: const ValueKey('holding-cleared'),
          value: _cleared,
          onChanged: (v) => setState(() => _cleared = v),
          title: const Text('已结清'),
          subtitle: const Text('取完了 / 到期了；关掉就是还持有着'),
        ),
    ];
  }

  /// 编辑有成本的持仓时，这次换账户要不要补转账、补哪种。
  _AccountChange _changeFor(Holding? h, String? accountId) {
    if (h == null || h.costCents <= 0 || accountId == _boundAccountId) {
      return _AccountChange.none;
    }
    if (accountId == null) return _AccountChange.detach;
    return _boundAccountId == null
        ? _AccountChange.attach
        : _AccountChange.move;
  }

  Future<void> _pickDate() async {
    final picked = await pickPastDay(context, initial: _openedOn, help: _openedLabel);
    if (picked != null) setState(() => _openedOn = picked);
  }

  Future<void> _pickMaturity() async {
    final picked = await pickAnyDay(
      context,
      initial: _maturesOn ?? _addMonths(_openedOn, 12),
      first: _openedOn,
      help: '哪天到期',
    );
    if (picked != null) setState(() => _maturesOn = picked);
  }

  String get _openedLabel => switch (_mode) {
    InvestMode.unit => '哪天买的',
    InvestMode.deposit => '起息日',
    InvestMode.balance => '哪天存的',
  };

  /// 年化输入框：空 = 不填；填了就得认得出。返回 (值, 错误)。
  (int?, String?) _readRate(TextEditingController c, String what) {
    final t = c.text.trim();
    if (t.isEmpty) return (null, null);
    final v = parseRateE6(t);
    if (v == null || v > 1000000) return (null, '$what填得不对，例如 2.15');
    return (v, null);
  }

  void _fail(String message) => setState(() => _error = message);

  /// 金额输入框前面的币种符号。
  String get _sym => Money.symbolFor(_currency).trim();

  /// 成本 / 本金那一栏：右边带币种下拉（美股、港股按当地币记），和金额同一行，不多占地方。
  /// 换了币种，两个账户跟着只在同币种里挑。
  Widget _withCurrency(Widget field) => Row(
    children: [
      Expanded(child: field),
      const SizedBox(width: 12),
      CurrencyDropdown(
        key: const ValueKey('holding-currency'),
        value: _currency,
        keyPrefix: 'holding-currency',
        onChanged: (c) => setState(() => _currency = c),
      ),
    ],
  );

  /// 「已领分红 / 已领利息」：基金、股票（黄金没有分红）和定期类才有；按金额记的当前金额就是全部。
  bool get _hasRealized => switch (_mode) {
    InvestMode.unit => _kind != Holding.kindGold,
    InvestMode.deposit => true,
    InvestMode.balance => false,
  };

  String get _realizedLabel => _mode == InvestMode.deposit ? '已领利息' : '已领分红';

  /// 新建时那一栏：记账前已经到手的分红 / 利息。
  Widget _realizedField(ThemeData theme) => PickerField(
    key: const ValueKey('holding-field-realized'),
    label: _realizedLabel,
    trailing: Text(
      _mode == InvestMode.deposit ? '按月、按季付息已经到手的；估值会扣掉它' : '记账前就到手的，算进已实现收益',
      style: theme.textTheme.bodySmall,
    ),
    child: TextField(
      key: const ValueKey('holding-realized'),
      controller: _realized,
      keyboardType: const TextInputType.numberWithOptions(decimal: true),
      decoration: InputDecoration(prefixText: '$_sym ', hintText: '没有就空着；不另记账'),
    ),
  );

  Future<void> _save() async {
    final name = _name.text.trim();
    final code = _code.text.trim();
    final unit = _mode == InvestMode.unit;
    if (unit) {
      if (name.isEmpty && code.isEmpty) return _fail('名称和代码至少填一个');
      if (code.isNotEmpty && !_codePattern.hasMatch(code)) {
        return _fail('代码只能是字母和数字，例如 161725');
      }
    } else if (name.isEmpty) {
      return _fail('起个名字，例如「招行三年定期」「余额宝」');
    }
    final (rate, rateError) = _readRate(_rate, '年化');
    if (rateError != null) return _fail(rateError);
    final (rateMax, rateMaxError) = _readRate(_rateMax, '最高年化');
    if (rateMaxError != null) return _fail(rateMaxError);
    if (rate != null && rateMax != null && rateMax < rate) return _fail('最高年化不能低于保底');
    if (_mode == InvestMode.deposit) {
      if (_maturesOn == null) return _fail('选一下到期日');
      if (_maturesOn!.isBefore(_openedOn)) return _fail('到期日不能早于起息日');
    }
    final maturesOn = _mode == InvestMode.deposit ? Dates.isoDate(_maturesOn!) : null;
    final auto = _auto && _canAuto;
    final note = _note.text.trim();
    final institution = _institution.text.trim();
    final repo = ref.read(holdingsRepoProvider);
    final ledger = ref.read(ledgerProvider).valueOrNull ?? const LedgerData();
    final investId = _investIn(ledger);
    final fromId = _fromIn(ledger, ref.read(addTxMemoryProvider));

    if (_editing) {
      final holding = ledger.holding(widget.id);
      final change = _changeFor(holding, investId);
      if (change == _AccountChange.detach) {
        return _fail('这笔理财的成本记在投资账户里，不能直接解绑；可以换一个投资账户');
      }
      if (change == _AccountChange.attach && fromId == null) {
        return _fail('挂上投资账户要选成本从哪个账户转进来');
      }
      final cost = holding?.costCents ?? 0;
      // 「数额」：和现在记着的不一样才发。
      int? quantity;
      int? newCost;
      int? realized;
      int? value;
      if (holding != null) {
        if (unit) {
          final q = parseE4(_quantity.text);
          if (q == null) return _fail(_kind == Holding.kindGold ? '克数填得不对，例如 20' : '份额填得不对，例如 1000');
          if (q != holding.quantityE4) quantity = q;
        } else {
          final want = _cleared ? 0 : Holding.heldE4;
          if (want != holding.quantityE4) quantity = want;
        }
        final c = parseMoneyField(_cost.text);
        if (c == null || c < 0) return _fail(unit ? '成本填得不对，例如 10000' : '本金填得不对，例如 50000');
        if (c != holding.costCents) newCost = c;
        final r = _realized.text.trim().isEmpty ? 0 : Money.tryParse(_realized.text);
        if (r == null) return _fail('${_mode == InvestMode.deposit ? '已领利息' : '已实现收益'}填得不对，例如 120（亏了写 -120）');
        if (r != holding.realizedCents) realized = r;
        if (_mode == InvestMode.balance && _value.text.trim().isNotEmpty) {
          final v = parseMoneyField(_value.text);
          if (v == null || v < 0) return _fail('当前金额填得不对，例如 10230.55');
          if (v != holding.valueCents) value = v;
        }
      }
      final numbersChanged = quantity != null || newCost != null || realized != null || value != null;
      return _submit(() async {
        await repo.edit(
          widget.id!,
          name: name,
          kind: _kind,
          code: unit ? code : null,
          market: _market,
          autoPrice: auto,
          openedOn: Dates.isoDate(_openedOn),
          accountId: investId,
          institution: institution,
          rateE6: rate,
          rateMaxE6: _kind == Holding.kindStructured ? rateMax : null,
          maturesOn: maturesOn,
          note: note,
          fromAccountId: change == _AccountChange.attach ? fromId : null,
          quantityE4: quantity,
          costCents: newCost,
          realizedCents: realized,
          valueCents: value,
        );
        if (numbersChanged) refreshNetWorth(ref);
        if (change == _AccountChange.none) return numbersChanged ? '已保存，数额改好了' : '已保存';
        refreshMoneyViews(ref);
        return change == _AccountChange.attach
            ? '已保存，也记了一笔 ${Money.format(cost, currency: _currency)} 的转账'
            : '已保存，成本 ${Money.format(cost, currency: _currency)} 跟着转到了新账户';
      });
    }

    int quantity = Holding.heldE4;
    int? price;
    if (unit) {
      final q = parseE4(_quantity.text);
      if (q == null || q <= 0) return _fail(_kind == Holding.kindGold ? '克数填得不对，例如 20' : '份额填得不对，例如 1000');
      quantity = q;
    }
    final cost = parseMoneyField(_cost.text);
    if (cost == null || cost < 0 || (_mode == InvestMode.deposit && cost == 0)) {
      return _fail(switch (_mode) {
        InvestMode.unit => '成本填得不对，总共花了多少，例如 10000',
        InvestMode.deposit => '本金填得不对，例如 50000',
        InvestMode.balance => '本金填得不对，存了多少，例如 10000',
      });
    }
    if (unit && !auto && _price.text.trim().isNotEmpty) {
      price = parseE4(_price.text);
      if (price == null) return _fail('现价填得不对，例如 1.0230');
    }
    int? value;
    if (_mode == InvestMode.balance && _value.text.trim().isNotEmpty) {
      value = parseMoneyField(_value.text);
      if (value == null || value < 0) return _fail('当前金额填得不对，例如 10230.55');
    }
    int? realized;
    if (_hasRealized && _realized.text.trim().isNotEmpty) {
      realized = parseMoneyField(_realized.text);
      if (realized == null || realized < 0) return _fail('$_realizedLabel填得不对，例如 120');
    }
    if (_record) {
      if (investId == null) return _fail('选一个投资账户，或关掉「同时记一笔转账」');
      if (fromId == null) return _fail('选一下钱从哪个账户转出');
    }

    return _submit(() async {
      final made = await repo.create(
        name: name,
        kind: _kind,
        code: unit ? code : null,
        market: _market,
        quantityE4: quantity,
        costCents: cost,
        openedOn: Dates.isoDate(_openedOn),
        autoPrice: auto,
        priceE4: price,
        // 不记转账就不挂：挂了账户的理财净资产只补收益，成本没进账户就会凭空少一份。
        accountId: _record ? investId : null,
        institution: institution,
        rateE6: rate,
        rateMaxE6: _kind == Holding.kindStructured ? rateMax : null,
        maturesOn: maturesOn,
        valueCents: value,
        realizedCents: realized,
        currency: _currency == ref.read(baseCurrencyProvider) ? null : _currency,
        note: note,
        fromAccountId: _record ? fromId : null,
        fromAccountGuessed: _from.guessed(fromId),
        clientId: _clientId,
      );
      if (_record && cost > 0) {
        refreshMoneyViews(ref);
        // 从哪个账户买的，下回记转账、再买还是先给它。
        unawaited(ref.read(addTxMemoryProvider.notifier).remember(Transaction.typeTransfer, accountId: fromId));
      }
      refreshNetWorth(ref);
      // 刚加的自动行情持仓还没价格，后台顺手拉一次：行情源慢起来要好几秒，不让保存按钮陪着转。
      if (auto) {
        final last = ref.read(quoteRefreshProvider.notifier);
        unawaited(
          repo
              .refresh(now: ref.read(assetClockProvider)())
              .then<void>((result) => last.state = result)
              .catchError((Object _) {}),
        );
      }
      return _record && cost > 0
          ? made.alreadyRecorded
                ? '记好了，$alreadyOnBooks'
                : '记好了，也记了一笔 ${Money.format(cost, currency: _currency)} 的转账'
          : '记好了';
    });
  }

  Future<void> _submit(Future<String> Function() action) async {
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final done = await action();
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(done)));
      if (context.canPop()) {
        context.pop();
      } else {
        context.go('/assets?tab=invest');
      }
    } catch (error) {
      if (!mounted) return;
      setState(() => _error = describeWriteError(error));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Widget _codeField(ThemeData theme) => PickerField(
    key: const ValueKey('holding-field-code'),
    label: '代码',
    trailing: Text(_codeHint, key: const ValueKey('holding-code-hint'), style: theme.textTheme.bodySmall),
    child: TextField(
      key: const ValueKey('holding-code'),
      controller: _code,
      focusNode: _codeFocus,
      textInputAction: TextInputAction.next,
      onChanged: (_) => setState(() {}),
      decoration: InputDecoration(hintText: _kind == Holding.kindFund ? '005827' : '600036'),
    ),
  );

  Widget _nameField(ThemeData theme) => PickerField(
    key: const ValueKey('holding-field-name'),
    label: '名称',
    trailing: _mode == InvestMode.unit && _kind != Holding.kindGold
        ? Text('填了代码可以留空', style: theme.textTheme.bodySmall)
        : null,
    child: TextField(
      key: const ValueKey('holding-name'),
      controller: _name,
      textInputAction: TextInputAction.next,
      onChanged: (_) => setState(() {}),
      decoration: InputDecoration(
        hintText: switch (_kind) {
          Holding.kindFund => '例如「易方达蓝筹精选」',
          Holding.kindStock => '例如「招商银行」「沪深300ETF」',
          Holding.kindDemand => '例如「余额宝」「零钱通」',
          Holding.kindFixed => '例如「招行三年定期」',
          Holding.kindStructured => '例如「招行结构性存款 91 天」',
          Holding.kindWealth => '例如「朝朝宝」「招银理财稳健」',
          Holding.kindBond => '例如「2026 年第一期储蓄国债」',
          Holding.kindRepo => '例如「GC007」',
          Holding.kindInsurance => '例如「增额终身寿」「教育金」',
          Holding.kindGold => '例如「积存金」「金条」',
          _ => '起个名字',
        },
      ),
    ),
  );

  /// 份额类：份额、成本、现价（没有自动行情才要）、买入日。
  List<Widget> _unitFields(ThemeData theme) {
    final gold = _kind == Holding.kindGold;
    return [
      if (!_editing) ...[
        PickerField(
          key: const ValueKey('holding-field-quantity'),
          label: gold ? '克数' : '份额',
          child: TextField(
            key: const ValueKey('holding-quantity'),
            controller: _quantity,
            keyboardType: const TextInputType.numberWithOptions(decimal: true),
            decoration: InputDecoration(hintText: gold ? '20' : '1000.00', suffixText: gold ? '克' : '份'),
          ),
        ),
        PickerField(
          key: const ValueKey('holding-field-cost'),
          label: '成本',
          trailing: Text('总共花了多少，含手续费', style: theme.textTheme.bodySmall),
          child: _withCurrency(TextField(
            key: const ValueKey('holding-cost'),
            controller: _cost,
            keyboardType: const TextInputType.numberWithOptions(decimal: true),
            decoration: InputDecoration(prefixText: '$_sym ', hintText: '10000'),
          )),
        ),
        // 现价跟着代码出没，带 key 才不会让前后输入框的状态错位。
        if (_needsPrice)
          PickerField(
            key: const ValueKey('holding-field-price'),
            label: gold ? '金价' : '现价',
            trailing: Text('不填就先不算市值', style: theme.textTheme.bodySmall),
            child: TextField(
              key: const ValueKey('holding-price'),
              controller: _price,
              keyboardType: const TextInputType.numberWithOptions(decimal: true),
              decoration: InputDecoration(hintText: gold ? '560.00' : '1.0230', suffixText: gold ? '元/克' : null),
            ),
          ),
      ],
      PickerField(
        key: const ValueKey('holding-field-opened'),
        label: _openedLabel,
        child: DayButton(day: _openedOn, onPressed: _pickDate),
      ),
    ];
  }

  /// 定期类：本金、年化（结构性多一个最高）、起息日、期限 / 到期日。
  List<Widget> _depositFields(ThemeData theme) {
    final structured = _kind == Holding.kindStructured;
    final repo = _kind == Holding.kindRepo;
    final presets = repo ? _repoDays : _termMonths;
    return [
      if (!_editing)
        PickerField(
          key: const ValueKey('holding-field-cost'),
          label: '本金',
          child: _withCurrency(TextField(
            key: const ValueKey('holding-cost'),
            controller: _cost,
            keyboardType: const TextInputType.numberWithOptions(decimal: true),
            decoration: InputDecoration(prefixText: '$_sym ', hintText: '50000'),
          )),
        ),
      PickerField(
        label: structured ? '年化（保底 ~ 最高）' : repo ? '年化' : '年利率',
        trailing: Text('按天算利息', style: theme.textTheme.bodySmall),
        child: Row(
          children: [
            Expanded(
              child: TextField(
                key: const ValueKey('holding-rate'),
                controller: _rate,
                keyboardType: const TextInputType.numberWithOptions(decimal: true),
                decoration: InputDecoration(hintText: structured ? '保底 1.50' : '2.15', suffixText: '%'),
              ),
            ),
            if (structured) ...[
              const Padding(padding: EdgeInsets.symmetric(horizontal: 8), child: Text('~')),
              Expanded(
                child: TextField(
                  key: const ValueKey('holding-rate-max'),
                  controller: _rateMax,
                  keyboardType: const TextInputType.numberWithOptions(decimal: true),
                  decoration: const InputDecoration(hintText: '最高 3.00', suffixText: '%'),
                ),
              ),
            ],
          ],
        ),
      ),
      PickerField(
        label: _openedLabel,
        child: DayButton(day: _openedOn, onPressed: _pickDate),
      ),
      PickerField(
        label: '到期日',
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                for (final e in presets.entries)
                  ChoiceChip(
                    key: ValueKey('holding-term-${e.value}'),
                    selected: _maturesOn != null &&
                        _maturesOn == (repo ? _openedOn.add(Duration(days: e.value)) : _addMonths(_openedOn, e.value)),
                    onSelected: (_) => setState(
                      () => _maturesOn = repo ? _openedOn.add(Duration(days: e.value)) : _addMonths(_openedOn, e.value),
                    ),
                    label: Text(e.key),
                  ),
              ],
            ),
            const SizedBox(height: 8),
            SizedBox(
              width: double.infinity,
              child: OutlinedButton.icon(
                key: const ValueKey('holding-matures'),
                onPressed: _pickMaturity,
                icon: const Icon(Icons.event_outlined, size: 18),
                label: Text(_maturesOn == null ? '选到期日' : Dates.dayLabel(_maturesOn!)),
              ),
            ),
          ],
        ),
      ),
    ];
  }

  /// 金额类：本金、（保险的）现金价值、存入日；当前金额和年化在「更多」里，不填就按本金算。
  List<Widget> _balanceFields(ThemeData theme) {
    final insurance = _kind == Holding.kindInsurance;
    return [
      if (!_editing) ...[
        PickerField(
          key: const ValueKey('holding-field-cost'),
          label: insurance ? '已交保费' : '本金',
          trailing: Text(insurance ? '到今天一共交了多少' : '存了多少', style: theme.textTheme.bodySmall),
          child: _withCurrency(TextField(
            key: const ValueKey('holding-cost'),
            controller: _cost,
            keyboardType: const TextInputType.numberWithOptions(decimal: true),
            decoration: InputDecoration(prefixText: '$_sym ', hintText: '10000'),
          )),
        ),
        if (insurance) _valueField(theme),
      ],
      PickerField(
        key: const ValueKey('holding-field-opened'),
        label: _openedLabel,
        child: DayButton(day: _openedOn, onPressed: _pickDate),
      ),
    ];
  }

  /// 新建时的当前金额 / 现金价值。
  Widget _valueField(ThemeData theme) {
    final insurance = _kind == Holding.kindInsurance;
    return PickerField(
      key: const ValueKey('holding-field-value'),
      label: insurance ? '现金价值' : '当前金额',
      trailing: Text(insurance ? '不填就按已交的保费' : '不填就按本金，回头在详情里更新', style: theme.textTheme.bodySmall),
      child: TextField(
        key: const ValueKey('holding-value'),
        controller: _value,
        keyboardType: const TextInputType.numberWithOptions(decimal: true),
        decoration: InputDecoration(prefixText: '$_sym ', hintText: '10230.55'),
      ),
    );
  }

  /// 不常填的，平时收着；里面已经有值、或者能自动更新却关着的，一打开就摊开。
  Widget _more(ThemeData theme) {
    final unit = _mode == InvestMode.unit;
    final balance = _mode == InvestMode.balance;
    final quoted = unit && _kind != Holding.kindGold;
    final withValue = !_editing && balance && _kind != Holding.kindInsurance;
    final withRealized = !_editing && _hasRealized;
    return MoreSection(
      key: const ValueKey('holding-more'),
      summary: [
        if (quoted) ...['市场', '自动行情'],
        if (withValue) '当前金额',
        if (balance) '年化',
        if (withRealized) _realizedLabel,
        if (!unit) '在哪买的',
        '备注',
      ].join('、'),
      initiallyExpanded:
          formIsTwoColumn(context) ||
          _note.text.isNotEmpty ||
          (!unit && _institution.text.isNotEmpty) ||
          (balance && _rate.text.isNotEmpty) ||
          (_editing && _canAuto && !_auto),
      children: [
        if (quoted) ...[
          PickerField(
            label: '市场',
            topGap: LedgerLayout.itemGap,
            child: Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                for (final m in _marketsForKind)
                  ChoiceChip(
                    key: ValueKey('holding-market-$m'),
                    selected: _market == m,
                    onSelected: (_) => setState(() => _pickedMarket = m),
                    label: Text(_marketName(m)),
                  ),
              ],
            ),
          ),
          const SizedBox(height: LedgerLayout.itemGap),
          SwitchListTile(
            key: const ValueKey('holding-auto'),
            value: _auto && _canAuto,
            onChanged: _canAuto ? (v) => setState(() => _auto = v) : null,
            title: const Text('自动行情'),
            subtitle: Text(
              _canAuto ? '进理财页时自动拉最新价（基金是上一交易日净值）' : '填了代码、选了场外基金或沪深北市场才能自动拉价',
            ),
          ),
        ],
        if (withValue) _valueField(theme),
        if (balance)
          PickerField(
            label: _kind == Holding.kindDemand ? '七日年化' : '年化',
            trailing: Text('只是看看，收益按金额算', style: theme.textTheme.bodySmall),
            child: TextField(
              key: const ValueKey('holding-rate'),
              controller: _rate,
              keyboardType: const TextInputType.numberWithOptions(decimal: true),
              decoration: const InputDecoration(hintText: '1.80', suffixText: '%'),
            ),
          ),
        if (withRealized) _realizedField(theme),
        if (!unit)
          PickerField(
            label: '在哪买的',
            child: TextField(
              key: const ValueKey('holding-institution'),
              controller: _institution,
              textInputAction: TextInputAction.next,
              decoration: const InputDecoration(hintText: '例如「招商银行」「支付宝」'),
            ),
          ),
        PickerField(
          key: const ValueKey('holding-field-note'),
          label: '备注',
          child: TextField(
            key: const ValueKey('holding-note'),
            controller: _note,
            maxLines: 2,
            decoration: const InputDecoration(hintText: '定投、谁的'),
          ),
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final ledger = ref.watch(ledgerProvider).valueOrNull;
    final holding = _editing ? ledger?.holding(widget.id) : null;
    if (holding != null && ledger != null) _bind(holding, ledger);
    if (!_editing && ledger != null) _prefill(ledger);
    final title = _editing ? '编辑理财' : '添加理财';

    if (ledger == null) {
      return Scaffold(
        appBar: AppBar(title: Text(title)),
        body: const SkeletonList(rows: 5),
      );
    }
    if (_editing && holding == null) {
      return Scaffold(
        appBar: AppBar(title: Text(title)),
        body: const InlineError(message: '这笔理财已经不在了。'),
      );
    }

    final investAccounts = _investAccounts(ledger);
    final investId = _investIn(ledger);
    final change = _changeFor(holding, investId);
    final cost = holding?.costCents ?? 0;
    // 有成本、挂着还在的账户：再点一下选中的芯片不是解绑，只能换到另一个。
    final locked = _editing && cost > 0 && _boundAccountId != null;
    final amount = Money.format(cost, currency: _currency);
    final unit = _mode == InvestMode.unit;

    final investField = investAccounts.isEmpty
        ? Padding(
            padding: const EdgeInsets.symmetric(horizontal: LedgerLayout.pagePadding),
            child: _NoInvestAccount(
              message: ledger.activeAccounts.any((a) => a.kind == 'invest')
                  ? '没有${currencyName(_currency)}的「投资」账户，建一个才能记转账'
                  : '还没有「投资」类型的账户，建一个才能记转账',
              // 就地建：建完只有它一个，回来就已经选好了。
              onCreate: () => showAccountForm(context, initialKind: 'invest'),
            ),
          )
        : AccountSection(
            keyPrefix: 'invest-account',
            label: '投资账户',
            accounts: investAccounts,
            selectedId: investId,
            emptyLabel: _editing ? '没挂' : null,
            emptyHint: '还没有投资账户',
            onSelected: (id) {
              if (id == null && locked) return;
              setState(() {
                _invest.pick(id);
                _recordSwitch.want();
              });
            },
          );
    final fromField = AccountSection(
      keyPrefix: 'from-account',
      label: '转出账户',
      accounts: _fromAccounts(ledger),
      selectedId: _fromIn(ledger, ref.watch(addTxMemoryProvider)),
      emptyHint: '没有别的${currencyName(_currency)}账户',
      onSelected: (id) => setState(() {
        _from.pick(id);
        _recordSwitch.want();
      }),
    );
    final editHint = !_editing || cost <= 0
        ? null
        : switch (change) {
            _AccountChange.attach =>
              '挂上会补记一笔 $amount 的转账，把成本从下面选的账户转进来。'
                  '早就持有、钱不是从账本里的账户出的，就别挂',
            _AccountChange.move => '换账户会补记一笔 $amount 的移仓转账，成本跟着挪过去',
            _ when locked => '成本记在这个账户里，不能直接解绑，可以换一个投资账户',
            _ => '没挂账户时市值整份算进净资产；挂上要补记成本从哪转进来',
          };

    return Scaffold(
      appBar: AppBar(title: Text(title)),
      // 宽屏两列：左边是这笔理财本身（品类、名称、金额、利率、日期），右边是挂账户、转账和不常填的。
      body: FormColumns(
        main: [
          const SizedBox(height: 4),
          SummarySection(
            rowKey: const ValueKey('holding-kind'),
            label: '品类',
            value: SummaryText(Holding.kindLabels[_kind]),
            expanded: _kindOpen,
            onToggle: () => setState(() => _kindOpen = !_kindOpen),
            child: Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                for (final kind in Holding.kinds)
                  // 编辑时只能在同一种记法里换（服务端也拦）。
                  if (!_editing || Holding.modeOf(kind) == Holding.modeOf(holding!.kind))
                    ChoiceChip(
                      key: ValueKey('holding-kind-$kind'),
                      selected: _kind == kind,
                      onSelected: (_) => _setKind(kind),
                      // 选中时不换成对勾：图标就是这个品类的记号，底色变了已经说明选中了。
                      showCheckmark: false,
                      avatar: Icon(holdingIcon(kind), size: 16),
                      label: Text(Holding.kindLabels[kind]!),
                    ),
              ],
            ),
          ),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: LedgerLayout.pagePadding),
            child: Text(
              Holding.kindHints[_kind] ?? '',
              key: const ValueKey('holding-kind-hint'),
              style: theme.textTheme.bodySmall,
            ),
          ),
          if (unit && _kind != Holding.kindGold) _codeField(theme),
          _nameField(theme),
          if (unit) ..._unitFields(theme),
          if (_mode == InvestMode.deposit) ..._depositFields(theme),
          if (_mode == InvestMode.balance) ..._balanceFields(theme),
          if (_editing && holding != null) ..._calibrateFields(theme, holding),
        ],
        side: [
          if (_editing) ...[
            const SizedBox(height: LedgerLayout.groupGap),
            investField,
            if (editHint != null)
              Padding(
                key: const ValueKey('holding-account-hint'),
                padding: const EdgeInsets.fromLTRB(LedgerLayout.pagePadding, 4, LedgerLayout.pagePadding, 8),
                child: Text(editHint, style: theme.textTheme.bodySmall),
              ),
            if (change == _AccountChange.attach) fromField,
          ] else ...[
            const SizedBox(height: LedgerLayout.itemGap),
            SwitchListTile(
              key: const ValueKey('holding-record'),
              value: _record,
              onChanged: (v) => setState(() => _recordSwitch.pick(v)),
              title: const Text('同时记一笔转账'),
              subtitle: Text(
                _recordSwitch.offByAge(_openedOn, DateTime.now())
                    ? '$longPastHint；市值整份算进净资产'
                    : !_record
                    ? '不记就不挂投资账户，市值整份算进净资产'
                    : investAccounts.isEmpty
                    ? '要先有一个投资账户，不记就关掉'
                    : '成本从转出账户挪到投资账户，不算支出',
              ),
            ),
            if (_record) ...[investField, fromField],
          ],
          _more(theme),
        ],
        bottom: [
          const SizedBox(height: LedgerLayout.itemGap),
          FormSubmit(label: _editing ? '保存' : '记好了', busy: _busy, error: _error, onPressed: _save),
        ],
      ),
    );
  }
}

class _NoInvestAccount extends StatelessWidget {
  const _NoInvestAccount({required this.message, required this.onCreate});

  final String message;
  final VoidCallback onCreate;

  @override
  Widget build(BuildContext context) => Row(
    children: [
      Expanded(
        child: Text(
          message,
          style: Theme.of(context).textTheme.bodySmall,
        ),
      ),
      TextButton(onPressed: onCreate, child: const Text('去建一个')),
    ],
  );
}

/// 编辑时换投资账户的几种情形（只对有成本的持仓有意义）。
enum _AccountChange { none, attach, move, detach }
