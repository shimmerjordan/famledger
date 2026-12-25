import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../app/providers.dart';
import '../../app/shell.dart';
import '../../app/theme.dart';
import '../../capture/merchant_memory.dart';
import '../../core/dates.dart';
import '../../core/ids.dart';
import '../../core/money.dart';
import '../../data/api/api_client.dart';
import '../../data/models/models.dart';
import '../../data/repos/ledger_repo.dart';
import '../../data/repos/recurring_repo.dart';
import '../../data/repos/transactions_repo.dart';
import '../recurring/period_picker.dart';
import '../transactions/tx_actions.dart';
import '../transactions/tx_learning.dart';
import '../widgets/widgets.dart';
import 'account_picker.dart';
import 'add_tx_memory.dart';
import 'amount_keypad.dart';
import 'category_grid.dart';
import 'date_time_buttons.dart';
import 'fund_picker.dart';
import 'member_picker.dart';
import 'picker_field.dart';
import 'transfer_sides.dart';

/// 记一笔：金额 → 商户 → 类别 → 其余各项一行一个摘要（板块、账户、成员、时间、备注、重复）。
///
/// 家里记过的商户再记一次，类别、板块、账户都照上次的带出来；没记过的用这一类上次选的。
/// 所以常规的一笔只要敲金额、点一下商户、保存。
class AddTxPage extends ConsumerStatefulWidget {
  const AddTxPage({super.key, this.retry});

  /// 断网时记下、服务器没收的那一笔：照原样填好，改好存下后就把它从被拒记录里去掉。
  final OutboxFailure? retry;

  @override
  ConsumerState<AddTxPage> createState() => _AddTxPageState();
}

class _AddTxPageState extends ConsumerState<AddTxPage> {
  /// 金额的原始输入（只含数字和一个小数点），展示时才格式化。
  String _raw = '';
  String _type = Transaction.typeExpense;

  /// 用户亲手点过的选择。key 在 map 里 = 碰过（值可以是 null，表示「就是不填」），
  /// 不在 map 里 = 没碰过，那才轮到 [_resolve] 替他猜。
  final Map<String, String?> _picked = {};

  String? get _toFundId => _picked[_kToFund];
  String? get _toAccountId => _picked[_kToAccount];

  static const String _kFund = 'fund';
  static const String _kToFund = 'toFund';
  static const String _kAccount = 'account';
  static const String _kToAccount = 'toAccount';
  static const String _kCategory = 'category';
  static const String _kMember = 'member';

  /// 正展开着改的那一行（一次只展开一行）。null = 还没动过，那时必填却空着的板块自己摊开；
  /// 空串 = 人把它收起来了。
  String? _open;

  DateTime _occurredAt = DateTime.now();

  /// 多久重复一次；null = 不重复。
  String? _period;

  /// 金额是跟着商户带出来的（[_raw] 还等于它就算没人改过）：再敲数字是重输，换个商户是换掉。
  String? _filledRaw;

  final TextEditingController _merchant = TextEditingController();
  final TextEditingController _note = TextEditingController();

  /// 跨币种转账的到账金额（按转入账户的币种）。空着就按今日汇率算（输入框里的提示就是那个数）。
  final TextEditingController _toAmount = TextEditingController();

  /// 实体键盘（网页、平板外接键盘）：数字和小数点直接进金额，Backspace 退格，Delete 清空，
  /// Enter 保存。焦点在商户/备注输入框里时不出手（那时 [FocusNode.hasPrimaryFocus] 为假）。
  final FocusNode _keys = FocusNode(debugLabel: 'add-tx-keys');

  /// 桌面（电脑上的网页、桌面端）：有实体键盘，金额就是个输入框，不画手机那种九宫格。
  /// 平板、手机上的网页还是键盘——没有实体键盘，九宫格比系统键盘好点。
  static bool get _desktop => const {
    TargetPlatform.linux,
    TargetPlatform.macOS,
    TargetPlatform.windows,
  }.contains(defaultTargetPlatform);

  /// 桌面金额框的文字和 [_raw] 保持一致（键盘快捷键、保存后清空都要同步过去）。
  final TextEditingController _amountField = TextEditingController();
  final FocusNode _amountFocus = FocusNode(debugLabel: 'add-tx-amount');

  String? _amountError;
  String? _fundError;
  String? _transferError;
  String? _saveError;
  bool _saving = false;

  static const int _maxYuanDigits = 9;

  @override
  void initState() {
    super.initState();
    _fillFromRetry();
    // 商户记忆先用手上那份，再静默拉一次：上一笔刚记的商户，这回就认得。头一次用到时它自己会拉。
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && ref.read(merchantMemoryProvider).hasValue) {
        unawaited(ref.read(merchantMemoryProvider.notifier).refresh());
      }
    });
  }

  @override
  void dispose() {
    _merchant.dispose();
    _note.dispose();
    _toAmount.dispose();
    _keys.dispose();
    _amountField.dispose();
    _amountFocus.dispose();
    super.dispose();
  }

  void _fillFromRetry() {
    final failed = widget.retry;
    final tx = failed?.draft;
    if (failed == null || tx == null) return;
    _type = tx.type;
    _raw = Money.input(tx.amountCents);
    _occurredAt = tx.occurredAt;
    _merchant.text = tx.merchant ?? '';
    _note.text = tx.note ?? '';
    if (tx.toAmountCents case final cents?) _toAmount.text = Money.input(cents);
    final picked = {
      _kFund: tx.fundId,
      _kToFund: tx.toFundId,
      // 上次也是猜的，这次接着猜，不当成人点过。
      _kAccount: failed.payload['accountGuessed'] == true ? null : tx.accountId,
      _kToAccount: tx.toAccountId,
      _kCategory: tx.categoryId,
      _kMember: tx.memberId,
    };
    _picked.addAll({
      for (final MapEntry(:key, :value) in picked.entries)
        if (value != null) key: value,
    });
    _saveError = '上次没传上去：${failed.message}';
    _syncAmountField();
  }

  void _syncAmountField() {
    if (_amountField.text == _raw) return;
    _amountField.value = TextEditingValue(
      text: _raw,
      selection: TextSelection.collapsed(offset: _raw.length),
    );
  }

  /// 桌面金额框里敲的：只留数字和一个小数点，最多两位小数、整数 [_maxYuanDigits] 位，
  /// 多敲的当场扔掉——和九宫格的规矩一样。
  void _onAmountTyped(String text) {
    final buf = StringBuffer();
    var dot = false;
    var intDigits = 0;
    var decimals = 0;
    for (final ch in text.split('')) {
      if (ch == '.') {
        if (dot) continue;
        dot = true;
        if (buf.isEmpty) buf.write('0');
        buf.write('.');
        continue;
      }
      if (!'0123456789'.contains(ch)) continue;
      if (dot) {
        if (decimals >= 2) continue;
        decimals++;
      } else {
        if (intDigits >= _maxYuanDigits) continue;
        intDigits++;
      }
      buf.write(ch);
    }
    setState(() {
      _amountError = null;
      _raw = buf.toString();
    });
    _syncAmountField();
  }

  KeyEventResult _onKey(FocusNode node, KeyEvent event) {
    if (!_keys.hasPrimaryFocus || event is KeyUpEvent) return KeyEventResult.ignored;
    final key = event.logicalKey;
    final ch = event.character;
    if (ch != null && ch.length == 1 && '0123456789.'.contains(ch)) {
      _onDigit(ch);
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.backspace) {
      _onBackspace();
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.delete) {
      _onClear();
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.enter ||
        key == LogicalKeyboardKey.numpadEnter) {
      final data = ref.read(ledgerProvider).valueOrNull;
      if (data != null && !_saving) _save(data);
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  /// 点过屏幕键盘之后把焦点收回来：之前点进商户框的话，接着敲实体键盘的数字该进金额，不该进商户。
  void _focusKeys() {
    if (_desktop) {
      if (!_amountFocus.hasPrimaryFocus) _amountFocus.requestFocus();
      return;
    }
    if (!_keys.hasPrimaryFocus) _keys.requestFocus();
  }

  int get _cents => Money.tryParse(_raw) ?? 0;

  bool get _isTransfer => _type == Transaction.typeTransfer;

  /// 挡住保存的那个错误（本地校验或保存失败），在保存键正上方说，见 [_BottomError]。
  String? get _blockingError =>
      _amountError ?? _fundError ?? _transferError ?? _saveError;

  void _onDigit(String ch) {
    setState(() {
      _amountError = null;
      if (_amountIsFilled) _raw = '';
      _filledRaw = null;
      if (ch == '.') {
        if (_raw.contains('.')) return;
        _raw = _raw.isEmpty ? '0.' : '$_raw.';
        return;
      }
      final dot = _raw.indexOf('.');
      if (dot >= 0) {
        if (_raw.length - dot > 2) return; // 最多两位小数
      } else if (_raw.length >= _maxYuanDigits) {
        return;
      }
      _raw = _raw == '0' ? ch : '$_raw$ch';
    });
    _syncAmountField();
  }

  void _onBackspace() {
    if (_raw.isEmpty) return;
    setState(() => _raw = _raw.substring(0, _raw.length - 1));
    _syncAmountField();
  }

  void _onClear() {
    setState(() => _raw = '');
    _syncAmountField();
  }

  void _setType(String type) {
    if (type == _type) return;
    setState(() {
      _type = type;
      // 类别按 kind 分家，换了类型旧的就不作数了。
      _picked.remove(_kCategory);
      if (type == Transaction.typeTransfer) {
        // 支出/收入选的基金与账户是「单边」的，转账要的是成对的两侧。
        // 把单边的留着会凑出「fundId 有、toFundId 没有」的半对 —— 服务端直接
        // 400 invalid_transfer。宁可让用户重挑一遍，也不发一笔注定被拒的。
        _picked.remove(_kFund);
        _picked.remove(_kAccount);
      } else {
        // 回到支出/收入，「转入」那一侧没有意义了。
        _picked.remove(_kToFund);
        _picked.remove(_kToAccount);
      }
      _transferError = null;
      _fundError = null;
      _open = null;
    });
  }

  bool get _amountIsFilled => _filledRaw != null && _raw == _filledRaw;

  /// 商户栏里的名字，家里以前怎么记的。转账没有商户。
  MerchantHabit? get _habit => _isTransfer
      ? null
      : (ref.read(merchantMemoryProvider).valueOrNull ?? MerchantMemory.empty).find(_type, _merchant.text);

  /// 点了一个常记 / 联想出来的商户：名字填上，每次都是同一个数的连金额也带上。
  void _useHabit(LedgerData ledger, MerchantHabit habit) {
    setState(() {
      _merchant.text = habit.label;
      _open = null;
      if (_raw.isNotEmpty && !_amountIsFilled) return;
      final cents = habit.amountCents;
      final same = habit.currency.toUpperCase() == _currencyOf(ledger).toUpperCase();
      // 整数不带「.00」：多半还要接着敲退格改。
      _raw = _filledRaw = cents == null || !same ? '' : Money.input(cents).replaceFirst(RegExp(r'\.00$'), '');
      if (_raw.isNotEmpty) _amountError = null;
    });
    _syncAmountField();
    _focusKeys();
  }

  List<TxCategory> _categoriesOf(LedgerData ledger) =>
      _type == Transaction.typeIncome ? ledger.incomeCategories() : ledger.expenseCategories();

  /// 这笔账各项现在的值：亲手点的（含「点掉了」）> 同名商户以前怎么记的 > 这一类上次选的 >
  /// 默认板块 / 当前成员。已经归档、删掉的不带。
  ({String? fundId, String? accountId, String? categoryId, String? memberId}) _resolve(LedgerData ledger) {
    final last = ref.read(addTxMemoryProvider).forType(_type);
    final habit = _habit;
    String? choose(String key, Iterable<String> ids, List<String?> guesses) {
      final picked = _picked[key];
      if (_picked.containsKey(key) && (picked == null || ids.contains(picked))) return picked;
      for (final id in guesses) {
        if (id != null && ids.contains(id)) return id;
      }
      return null;
    }

    return (
      // 转账不替人猜板块和账户：两边要成对，没点就是没选。
      fundId: _isTransfer
          ? _picked[_kFund]
          : choose(_kFund, ledger.activeFunds.map((f) => f.id), [
              habit?.fundId,
              last.fundId,
              for (final fund in ledger.activeFunds)
                if (fund.isDefault) fund.id,
            ]),
      accountId: _isTransfer
          ? _picked[_kAccount]
          : choose(_kAccount, ledger.activeAccounts.map((a) => a.id), [habit?.accountId, last.accountId]),
      categoryId: _isTransfer
          ? null
          : choose(_kCategory, _categoriesOf(ledger).map((c) => c.id), [habit?.categoryId, last.categoryId]),
      memberId: choose(_kMember, ledger.activeMembers.map((m) => m.id), [
        last.memberId,
        ref.read(sessionProvider)?.me.id,
      ]),
    );
  }

  /// 这笔的币种：跟着选中的账户走（转账看转出账户）；没选账户就用家庭基准币。
  String _currencyOf(LedgerData ledger) =>
      ledger.account(_resolve(ledger).accountId)?.currency ?? ref.read(baseCurrencyProvider);

  /// 转账两头的账户币种不同时，转入账户的币种；否则 null。
  String? _crossCurrency(LedgerData ledger, String? accountId) {
    if (!_isTransfer || accountId == null || _toAccountId == null) return null;
    final from = ledger.account(accountId)?.currency;
    final to = ledger.account(_toAccountId)?.currency;
    if (from == null || to == null || from.toUpperCase() == to.toUpperCase()) return null;
    return to;
  }

  /// 到账金额的建议值：按今日汇率把转出金额折成转入币种；没汇率是 null。
  int? _suggestedToAmount(LedgerData ledger, String accountId, String toCurrency) {
    final String base = ref.read(baseCurrencyProvider);
    final String from = ledger.account(accountId)?.currency ?? base;
    return ref.read(fxRatesProvider).convert(_cents, from, toCurrency);
  }

  /// 保存：准备阶段（挑默认板块、账户、组请求体）出了意外也要说出来 —— 不能只进控制台、按钮点了没反应。
  Future<void> _save(LedgerData ledger) async {
    try {
      await _saveInner(ledger);
    } catch (e) {
      if (!mounted) return;
      HapticFeedback.mediumImpact();
      setState(() {
        _saving = false;
        _saveError = describeError(e);
      });
    }
  }

  Future<void> _saveInner(LedgerData ledger) async {
    final (:fundId, :accountId, :categoryId, :memberId) = _resolve(ledger);

    final amountError = _cents <= 0 ? '请输入金额' : null;
    String? fundError;
    String? transferError;
    if (_isTransfer) {
      transferError = transferProblem(
        accountId: accountId,
        toAccountId: _toAccountId,
        fundId: fundId,
        toFundId: _toFundId,
      );
    } else if (fundId == null) {
      fundError = '请选择一个板块';
    }

    // 跨币种转账：到账多少按转入账户的币种。没填就按今日汇率；没汇率又没填，就得让人填。
    int? toAmount;
    final toCurrency = transferError == null ? _crossCurrency(ledger, accountId) : null;
    if (toCurrency != null) {
      final raw = _toAmount.text.trim();
      final typed = raw.isEmpty ? null : Money.tryParse(raw);
      if (raw.isNotEmpty && (typed == null || typed < 0)) {
        transferError = '到账金额填得不对，例如 669.40';
      } else {
        toAmount = typed ?? _suggestedToAmount(ledger, accountId!, toCurrency);
        if (toAmount == null) transferError = '两边币种不同，还没有汇率：填一下到账多少';
      }
    }

    setState(() {
      _amountError = amountError;
      _fundError = fundError;
      _transferError = transferError;
      _saveError = null;
      if (fundError != null) _open = _kFund;
    });
    if (amountError != null || fundError != null || transferError != null) {
      HapticFeedback.mediumImpact();
      return;
    }

    final draft = TransactionDraft(
      clientId: newClientId(),
      type: _type,
      amountCents: _cents,
      occurredAt: _occurredAt,
      currency: _currencyOf(ledger),
      toAmountCents: toAmount,
      toCurrency: toCurrency,
      fundId: fundId,
      toFundId: _isTransfer ? _toFundId : null,
      accountId: accountId,
      toAccountId: _isTransfer ? _toAccountId : null,
      categoryId: categoryId,
      memberId: memberId,
      // 转账没有商户框；先当支出敲过又切过来的不跟着走。
      merchant: _isTransfer || _merchant.text.trim().isEmpty ? null : _merchant.text.trim(),
      note: _note.text.trim().isEmpty ? null : _note.text.trim(),
      // 转账的两边都得亲手选，没有猜的。
      accountGuessed: accountId != null && accountId != _picked[_kAccount],
    );

    // 存的工夫里人可能已经退出去了，后面几步要用的先拿在手上。
    final container = ProviderScope.containerOf(context, listen: false);
    final messenger = ScaffoldMessenger.of(context);
    final repo = ref.read(transactionsRepoProvider);
    final recurring = ref.read(recurringRepoProvider);
    final memory = ref.read(addTxMemoryProvider.notifier);

    setState(() => _saving = true);
    try {
      final saved = await repo.create(draft);
      if (widget.retry case final failed?) await repo.dropFailed(failed.clientId);
      await memory.remember(
        _type,
        fundId: fundId,
        accountId: accountId,
        categoryId: categoryId,
        memberId: memberId,
      );
      // 只教亲手点过的：照着上次带出来的，模型本来就是这么想的。
      teachModel(repo, [saved], categoryId: _picked[_kCategory], fundId: _picked[_kFund]);
      final message = await _afterSave(saved, recurring);
      refreshTxViews(container);
      if (saved.replaced != null || saved.sameAs != null) {
        // 替下了自动记的，或者早就记过、没有再记：多半就是同一笔。真是两笔的，这里一下就能都留。
        showActionSnackBar(
          messenger,
          SnackBar(
            content: Text(message),
            action: SnackBarAction(
              label: '两笔都留',
              onPressed: () => undoTx(
                container,
                messenger,
                () => repo.restore(saved.replaced?.id ?? saved.id),
                done: '两笔都留着了',
                failed: '没留成',
              ),
            ),
          ),
        );
      } else {
        messenger.showSnackBar(SnackBar(content: Text(message)));
      }
      if (!mounted) return;
      if (context.canPop()) {
        context.pop();
      } else {
        context.go('/home');
      }
    } on ApiException catch (e) {
      if (!mounted) return;
      HapticFeedback.mediumImpact();
      setState(() => _saveError = e.message);
    } catch (e) {
      if (!mounted) return;
      HapticFeedback.mediumImpact();
      setState(() => _saveError = describeError(e));
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  /// 存好之后说的那句话。选了「重复」的在这里顺手建好周期账单；账已经记下了，建不成只说明白。
  Future<String> _afterSave(Transaction saved, RecurringRepo recurring) async {
    final period = _period;
    if (saved.pendingSync) {
      return period == null ? '已离线保存，联网后自动上传' : '已离线保存。「重复」要联网后再设一次';
    }
    String named(TxRef tx, String other) => tx.name.isEmpty ? other : '「${tx.name}」';
    final done = [
      if (saved.sameAs case final old?)
        '${named(old, '这笔钱')}已经记过了，没有再记'
      else
        '已记下 ${Money.format(saved.amountCents, currency: saved.currency)}',
      if (saved.replaced case final old?) '替下了自动记的${named(old, '那笔')}',
      if (saved.balanceHeld) balanceHeldNote,
    ].join('，');
    // 替下的那笔本来就是周期账单记的，不用再建一条。
    if (period == null || saved.replaced?.recurringId != null) return done;
    try {
      final rule = await recurring.createFrom(saved.id, period: period);
      return '$done，以后${rule.scheduleLabel}自动记一笔';
    } catch (error) {
      return '$done，但没设成重复：${describeError(error)}';
    }
  }

  @override
  Widget build(BuildContext context) {
    final ledger = ref.watch(ledgerProvider);
    // [_resolve] 用 read 取这几样，在这里订阅：读到盘、拉到新的就重画。
    ref
      ..watch(addTxMemoryProvider)
      ..watch(merchantMemoryProvider)
      ..watch(baseCurrencyProvider);
    // 系统键盘弹起来时把自绘键盘收掉，两个键盘叠着没法用。
    final systemKeyboard = MediaQuery.viewInsetsOf(context).bottom > 0;
    final width = widthClassOf(context);

    return Scaffold(
      appBar: AppBar(
        title: const Text('记一笔'),
        actions: [
          // 一屏只有一个「保存」：九宫格自带一个，系统键盘把九宫格顶掉时才挪到这里。
          if (!_desktop && systemKeyboard)
            TextButton(
              key: const ValueKey('save-tx-appbar'),
              onPressed: _saving || !ledger.hasValue
                  ? null
                  : () => _save(ledger.requireValue),
              child: const Text('保存'),
            ),
        ],
      ),
      body: Focus(
        focusNode: _keys,
        // 桌面上焦点给金额框（它自己 autofocus），不然两个都抢。
        autofocus: !_desktop,
        onKeyEvent: _onKey,
        child: AsyncValueView<LedgerData>(
          value: ledger,
          onRetry: () => ref.invalidate(ledgerProvider),
          loading: const SkeletonList(rows: 6),
          data: (data) => data.activeFunds.isEmpty
              ? EmptyState(
                  title: '还没有板块',
                  message: '每一笔钱都要落到一个板块里，先建一个再记账。',
                  icon: Icons.savings_outlined,
                  actionLabel: '新建板块',
                  onAction: () => context.push('/funds/new'),
                )
              : switch (width) {
                  WidthClass.compact => _compactLayout(data, systemKeyboard),
                  // 平板竖放：还是手机的上下结构，只是别把键盘拉到 700 宽。
                  WidthClass.medium => ReadableBox(
                    maxWidth: 600,
                    child: _compactLayout(data, systemKeyboard),
                  ),
                  WidthClass.expanded => _wideLayout(data, systemKeyboard),
                },
        ),
      ),
    );
  }

  Widget _header(LedgerData data) {
    final currency = _currencyOf(data);
    return _AmountHeader(
      type: _type,
      onType: _setType,
      cents: _cents,
      currency: currency,
      invalid: _amountError != null,
      onTap: _focusKeys,
      amountField: _desktop ? _amountInput(data, currency) : null,
    );
  }

  /// 桌面的金额框：大字、自动聚焦，回车就保存。没填时的 0.00 和货币符号也是大字，和手机上的一样。
  Widget _amountInput(LedgerData data, String currency) {
    final theme = Theme.of(context);
    final style = theme.textTheme.displaySmall;
    return TextField(
      key: const ValueKey('amount-field'),
      controller: _amountField,
      focusNode: _amountFocus,
      autofocus: true,
      keyboardType: const TextInputType.numberWithOptions(decimal: true),
      textInputAction: TextInputAction.done,
      onChanged: _onAmountTyped,
      onSubmitted: (_) {
        if (!_saving) _save(data);
      },
      style: style,
      decoration: InputDecoration(
        prefixText: Money.symbolFor(currency),
        prefixStyle: style,
        hintText: '0.00',
        hintStyle: style?.copyWith(color: theme.colorScheme.onSurfaceVariant),
      ),
    );
  }

  /// 桌面没有九宫格，金额框下面直接一个保存键。
  Widget _desktopSave(LedgerData data) => Padding(
    padding: const EdgeInsets.fromLTRB(
      LedgerLayout.pagePadding,
      LedgerLayout.itemGap,
      LedgerLayout.pagePadding,
      LedgerLayout.pagePadding,
    ),
    child: SizedBox(
      width: double.infinity,
      height: 48,
      child: FilledButton(
        key: const ValueKey('save-tx-desktop'),
        onPressed: _saving ? null : () => _save(data),
        child: _saving
            ? const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2))
            : const Text('保存'),
      ),
    ),
  );

  Widget _keypad(LedgerData data) => AmountKeypad(
    onDigit: (ch) {
      _focusKeys();
      _onDigit(ch);
    },
    onBackspace: () {
      _focusKeys();
      _onBackspace();
    },
    onClear: _onClear,
    onSave: () => _save(data),
    busy: _saving,
  );

  /// 手机：金额在上、表单在中间滚、键盘贴底。
  Widget _compactLayout(LedgerData data, bool systemKeyboard) => Column(
    children: [
      _header(data),
      Expanded(child: _form(data)),
      if (_blockingError != null) _BottomError(_blockingError!),
      if (_desktop) _desktopSave(data) else if (!systemKeyboard) _keypad(data),
    ],
  );

  /// 宽屏（≥ 840）：左边是表单，右边一块固定 360 宽的「计算器」—— 类型、金额、键盘靠在一起，
  /// 眼睛不用在整屏上来回找；整体限宽 1040，再宽也不把类别格拉成 280 一格。
  Widget _wideLayout(LedgerData data, bool systemKeyboard) => ReadableBox(
    maxWidth: 1040,
    child: Row(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Expanded(child: _form(data)),
        SizedBox(
          width: 360,
          child: Column(
            children: [
              _header(data),
              if (_blockingError != null) _BottomError(_blockingError!),
              if (_desktop) _desktopSave(data) else if (!systemKeyboard) _keypad(data),
            ],
          ),
        ),
      ],
    ),
  );

  Widget _form(LedgerData ledger) => ListView(
    padding: const EdgeInsets.only(bottom: LedgerLayout.groupGap),
    children: [
      if (_isTransfer) ..._transferPickers(ledger) else ..._entryFields(ledger),
      ..._details(ledger),
    ],
  );

  /// 支出、收入：商户在最前（认出来的话后面几项都不用选），然后类别、板块、账户。
  List<Widget> _entryFields(LedgerData ledger) {
    final (:fundId, :accountId, :categoryId, memberId: _) = _resolve(ledger);
    final categories = _categoriesOf(ledger);
    final habit = _habit;
    final grid = CategoryGrid(
      categories: categories,
      selectedId: categoryId,
      onSelected: (id) => setState(() => _picked[_kCategory] = id),
    );
    return [
      Padding(
        padding: const EdgeInsets.fromLTRB(LedgerLayout.pagePadding, 16, LedgerLayout.pagePadding, 0),
        child: TextField(
          key: const ValueKey('merchant-field'),
          controller: _merchant,
          textInputAction: TextInputAction.done,
          onChanged: (_) => setState(() {}),
          onSubmitted: (_) => _focusKeys(),
          decoration: const InputDecoration(hintText: '商户，例如「巷口面馆」'),
        ),
      ),
      if (habit == null) _suggestions(ledger),
      // 以前每次都归在同一类的，收成一行，给别的让地方；没记过、归得不一致的铺开让人挑。
      if (habit != null && habit.stable && categories.any((c) => c.id == habit.categoryId)) ...[
        const SizedBox(height: 8),
        _section(
          key: _kCategory,
          label: '类别',
          value: SummaryCategory(ledger.category(categoryId)),
          child: grid,
        ),
      ] else ...[
        PickerField(label: '类别', topGap: 16, child: grid),
        const SizedBox(height: 8),
      ],
      _section(
        key: _kFund,
        label: '板块',
        value: SummaryFund(ledger, fundId, empty: '选一个'),
        flush: true,
        child: FundPicker(
          funds: ledger.activeFunds,
          selectedId: fundId,
          onSelected: (id) => setState(() {
            _picked[_kFund] = id;
            _open = _kFund;
            _fundError = null;
          }),
        ),
      ),
      _section(
        key: _kAccount,
        label: '账户',
        value: SummaryText(ledger.account(accountId)?.name),
        child: AccountPicker(
          accounts: ledger.activeAccounts,
          selectedId: accountId,
          onSelected: (id) => setState(() => _picked[_kAccount] = id),
        ),
      ),
    ];
  }

  /// 商户框下面那排：空着给常记的，在敲给对得上的。点一下，这家以前怎么记的全带出来。
  Widget _suggestions(LedgerData ledger) {
    final memory = ref.read(merchantMemoryProvider).valueOrNull ?? MerchantMemory.empty;
    final text = _merchant.text.trim();
    final items = text.isEmpty ? memory.frequent(_type) : memory.suggest(_type, text);
    if (items.isEmpty) return const SizedBox.shrink();
    return SingleChildScrollView(
      scrollDirection: Axis.horizontal,
      padding: const EdgeInsets.fromLTRB(LedgerLayout.pagePadding, 8, LedgerLayout.pagePadding, 0),
      child: Row(
        children: [
          for (final (index, habit) in items.indexed) ...[
            if (index > 0) const SizedBox(width: 8),
            ActionChip(
              key: ValueKey('merchant-${habit.key}'),
              label: Text(habit.label),
              onPressed: () => _useHabit(ledger, habit),
            ),
          ],
        ],
      ),
    );
  }

  /// 转账、拨款：板块一对、账户一对，至少填满一对；两边币种不同再问到账多少。
  List<Widget> _transferPickers(LedgerData ledger) {
    final (:fundId, :accountId, categoryId: _, memberId: _) = _resolve(ledger);
    void pick(String key, String? id) => setState(() {
      _picked[key] = id;
      _fundError = null;
      _transferError = null;
    });
    return [
      PickerField(
        label: '从哪个板块转出',
        topGap: 16,
        contentPadding: EdgeInsets.zero,
        child: FundPicker(
          funds: ledger.activeFunds,
          selectedId: fundId,
          onSelected: (id) => pick(_kFund, id),
        ),
      ),
      PickerField(
        label: '转入哪个板块',
        topGap: LedgerLayout.itemGap,
        contentPadding: EdgeInsets.zero,
        child: FundPicker(
          funds: ledger.activeFunds,
          keyPrefix: 'to-fund',
          selectedId: _toFundId,
          onSelected: (id) => pick(_kToFund, id),
        ),
      ),
      PickerField(
        label: '从哪个账户转出',
        child: AccountPicker(
          accounts: ledger.activeAccounts,
          selectedId: accountId,
          onSelected: (id) => pick(_kAccount, id),
        ),
      ),
      PickerField(
        label: '转入哪个账户',
        topGap: LedgerLayout.itemGap,
        child: AccountPicker(
          accounts: ledger.activeAccounts,
          selectedId: _toAccountId,
          keyPrefix: 'to-account',
          onSelected: (id) => pick(_kToAccount, id),
        ),
      ),
      if (_crossCurrency(ledger, accountId) case final toCurrency?)
        PickerField(
          label: '到账金额',
          topGap: LedgerLayout.itemGap,
          trailing: Text('两边币种不同；空着就按今日汇率', style: Theme.of(context).textTheme.bodySmall),
          child: TextField(
            key: const ValueKey('to-amount'),
            controller: _toAmount,
            keyboardType: const TextInputType.numberWithOptions(decimal: true),
            decoration: InputDecoration(
              prefixText: '${Money.symbolFor(toCurrency).trim()} ',
              hintText: switch (_suggestedToAmount(ledger, accountId!, toCurrency)) {
                final v? => '约 ${Money.plain(v)}（按今日汇率）',
                null => '还没有汇率，填一下到账多少',
              },
            ),
          ),
        ),
      const SizedBox(height: 16),
    ];
  }

  /// 哪种账都有、又大多不用动的几项。
  List<Widget> _details(LedgerData ledger) {
    final memberId = _resolve(ledger).memberId;
    final note = _note.text.trim();
    final period = _period;
    return [
      if (ledger.activeMembers.length > 1)
        _section(
          key: _kMember,
          label: '成员',
          value: SummaryText(ledger.member(memberId)?.label),
          child: MemberPicker(
            members: ledger.activeMembers,
            selectedId: memberId,
            onSelected: (id) => setState(() => _picked[_kMember] = id),
          ),
        ),
      _section(
        key: 'time',
        label: '时间',
        value: SummaryText(Dates.dateTimeLabel(_occurredAt)),
        child: DateTimeButtons(value: _occurredAt, onChanged: (at) => setState(() => _occurredAt = at)),
      ),
      _section(
        key: 'note',
        label: '备注',
        value: SummaryText(note),
        child: TextField(
          controller: _note,
          autofocus: true,
          maxLines: 2,
          onChanged: (_) => setState(() {}),
          decoration: const InputDecoration(hintText: '备注'),
        ),
      ),
      _section(
        key: 'repeat',
        label: '重复',
        value: SummaryText(
          period == null ? null : Recurring.scheduleLabelOf(period, Dates.isoDate(_occurredAt)),
          empty: '不重复',
        ),
        child: RecurringPeriodPicker(value: period, onChanged: (v) => setState(() => _period = v)),
      ),
    ];
  }

  Widget _section({
    required String key,
    required String label,
    required Widget value,
    required Widget child,
    bool flush = false,
  }) {
    final open = _openSection;
    return SummarySection(
      rowKey: ValueKey('tx-section-$key'),
      label: label,
      value: value,
      expanded: open == key,
      onToggle: () => setState(() => _open = open == key ? '' : key),
      flush: flush,
      child: child,
    );
  }

  /// 板块是必填的：还没人动过、又猜不出来，就自己摊开。
  String? get _openSection {
    if (_open != null || _isTransfer) return _open;
    final ledger = ref.read(ledgerProvider).valueOrNull;
    return ledger != null && _resolve(ledger).fundId == null ? _kFund : null;
  }
}

/// 顶部：类型分段 + 实时格式化的大金额。填错了金额变红，为什么错在保存键上方说（[_BottomError]）。
class _AmountHeader extends StatelessWidget {
  const _AmountHeader({
    required this.type,
    required this.onType,
    required this.cents,
    this.currency = 'CNY',
    this.invalid = false,
    this.onTap,
    this.amountField,
  });

  final String type;
  final ValueChanged<String> onType;
  final int cents;

  /// 这笔金额的币种（跟着选中的账户）：决定大金额的货币符号。
  final String currency;
  final bool invalid;

  /// 桌面：金额是输入框，不是只读的大数字。
  final Widget? amountField;

  /// 点一下金额区把实体键盘的焦点收回来（见 _AddTxPageState._focusKeys）。
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final ledger = LedgerColors.of(context);
    return GestureDetector(
      onTap: onTap,
      behavior: HitTestBehavior.opaque,
      child: Container(
        width: double.infinity,
        // 手机上接着顶栏铺满一条；宽屏正文是限宽的，垫底色会比顶栏窄一截，就不垫了。
        color: widthClassOf(context) == WidthClass.compact ? ledger.surface2 : null,
        padding: const EdgeInsets.fromLTRB(
          LedgerLayout.pagePadding,
          12,
          LedgerLayout.pagePadding,
          16,
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            SegmentedButton<String>(
              segments: const [
                ButtonSegment(
                  value: Transaction.typeExpense,
                  label: Text('支出'),
                ),
                ButtonSegment(value: Transaction.typeIncome, label: Text('收入')),
                // 间隔号用全角「・」(U+30FB) 而不是「·」(U+00B7)：后者在 Roboto 里，网页版会把标签切成中英两段
                // 字体，SegmentedButton 按文字本来宽度定尺寸时量窄了、折成两行。
                ButtonSegment(
                  value: Transaction.typeTransfer,
                  label: Text('转账・拨款'),
                ),
              ],
              selected: {type},
              showSelectedIcon: false,
              style: SegmentedButton.styleFrom(minimumSize: const Size(0, 48)),
              onSelectionChanged: (values) => onType(values.first),
            ),
            const SizedBox(height: 12),
            amountField ??
                Text(
                  Money.format(cents, currency: currency),
                  style: theme.textTheme.displaySmall?.copyWith(
                    color: invalid ? theme.colorScheme.error : null,
                  ),
                  maxLines: 1,
                ),
          ],
        ),
      ),
    );
  }
}

/// 底部保存键正上方的行内错误横幅（DESIGN.md：错误用行内说明，不用错误 Snackbar）。
/// 保存键在屏幕下半区，错误只在顶部刷出来用户看不到，体感就是「点不动」。
class _BottomError extends StatelessWidget {
  const _BottomError(this.message);

  final String message;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final error = theme.colorScheme.error;
    return Container(
      key: const ValueKey('save-tx-error'),
      width: double.infinity,
      color: error.withValues(alpha: 0.12),
      padding: const EdgeInsets.symmetric(
        horizontal: LedgerLayout.pagePadding,
        vertical: 10,
      ),
      child: Row(
        children: [
          Icon(Icons.error_outline, size: 18, color: error),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              message,
              style: theme.textTheme.bodyMedium?.copyWith(color: error),
            ),
          ),
        ],
      ),
    );
  }
}
