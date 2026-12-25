import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../app/providers.dart';
import '../../app/theme.dart';
import '../../core/dates.dart';
import '../../core/ids.dart';
import '../../core/money.dart';
import '../../data/models/models.dart';
import '../../data/repos/ledger_repo.dart';
import '../add_tx/add_tx_memory.dart';
import '../add_tx/picker_field.dart';
import '../assets/asset_providers.dart';
import '../assets/asset_widgets.dart';
import '../assets/record_target.dart';
import '../transactions/pick_tx_sheet.dart';
import '../widgets/widgets.dart';
import 'debt_widgets.dart';

/// 记一笔 / 编辑债务：别人欠我还是我欠别人、借款还是人情、对方、多少、哪天、约定哪天还。
///
/// 新建时流水怎么办三选一（[_Booking]），默认「记一笔」（一个多月以前的旧账默认「不记」）：借款记成真账户和这笔债务之间的转账（不算支出），
/// 人情记成一笔支出 / 收入（类别「人情」）。平时金额经详情页的「收回 / 再借」改；记错了在编辑页直接改总额、
/// 还剩多少（校准，留一行备忘），还没有往来流水时方向、币种也能改。
/// 新建时能顺带填「已经收回 / 已经还了」多少（以前的账收回过一部分），存的时候一起记，不用建完再去点「收回」。
/// 从流水详情「记成一笔新债务」进来时（[txId]）直接按那笔预填并关联。不常填的几项收在「更多」里。
class DebtFormPage extends ConsumerStatefulWidget {
  const DebtFormPage({super.key, this.id, this.txId});

  final String? id;

  /// 新建时按这笔流水预填（金额、日期、方向、币种）并关联它。
  final String? txId;

  @override
  ConsumerState<DebtFormPage> createState() => _DebtFormPageState();
}

/// 新建债务时那笔钱的流水：现在记一笔；已经被自动记账 / 导入记过了，选那笔（服务端把它改成转账，账户不会
/// 扣两次）；不记，只记个数（以前的旧账）。
enum _Booking { record, linked, none }

class _DebtFormPageState extends ConsumerState<DebtFormPage> {
  final TextEditingController _counterparty = TextEditingController();
  final TextEditingController _amount = TextEditingController();
  final TextEditingController _settled = TextEditingController();
  final TextEditingController _note = TextEditingController();

  /// 编辑时的「还剩多少」：改了就是校准（服务端按差额改内部账户、留一行「校准」）。
  final TextEditingController _remaining = TextEditingController();
  bool _remainingTouched = false;
  int? _origRemaining;
  int _origTotal = 0;
  String _origDirection = Debt.lend;
  String _origCurrency = 'CNY';

  /// 家里谁的（null = 家庭共用）。新建默认是自己；编辑时原样带回去（不带会被清掉）。
  late String? _memberId = _me;

  String _direction = Debt.lend;

  /// 这笔债是什么币；只在新建时定（服务端建好后不让改）。钱经过的账户只列同币种的。
  late String _currency = ref.read(baseCurrencyProvider);
  String _kind = Debt.kindLoan;
  late DateTime _startedOn = _today();
  DateTime? _dueOn;
  bool _counted = true;

  /// 用户亲手点过「计入净资产」：换类型时不再按类型改它。
  bool _countedTouched = false;

  /// 流水怎么办：亲手选过的听人的；没选过的，一个多月以前的旧账默认「不记」（见 [RecordSwitch]）。
  _Booking? _picked;
  _Booking get _booking => _picked ?? (RecordSwitch.longPast(_startedOn, _today()) ? _Booking.none : _Booking.record);
  final GuessedChoice _account = GuessedChoice();

  /// [_Booking.linked] 选中的那笔支出 / 收入。
  Transaction? _linkedTx;
  bool _txLoading = false;
  String? _txError;
  bool _bound = false;
  bool _busy = false;
  String? _error;
  final String _clientId = newClientId();

  bool get _editing => widget.id != null;
  bool get _favor => _kind == Debt.kindFavor;
  bool get _lend => _direction == Debt.lend;
  String? get _me => ref.read(sessionProvider)?.me.id;

  /// 那笔钱是支出还是收入：借出（随礼）是花出去的钱，借入（收礼）是收进来的钱。
  String get _txType => _lend ? Transaction.typeExpense : Transaction.typeIncome;
  String get _txTypeLabel => Transaction.typeLabels[_txType]!;

  /// 人情是情分不是钱：默认不进净资产。
  bool get _countedByDefault => !_favor;

  /// 钱从哪个账户走：没挑过就是上次记支出 / 收入用的那个（同币种的才算）。
  String? _accountIn(LedgerData ledger, AddTxMemory memory) => _account.resolve(
    accountsIn(ledger, _currency).map((a) => a.id),
    guess: memory.forType(_txType).accountId,
  );

  DateTime _today() {
    final now = ref.read(assetClockProvider)();
    return DateTime(now.year, now.month, now.day);
  }

  @override
  void initState() {
    super.initState();
    final txId = widget.txId;
    if (txId != null && !_editing) unawaited(_prefillFrom(txId));
  }

  /// 从流水详情「记成一笔新债务」进来：按那笔预填金额、日期、方向、币种，流水直接是「已经记过」。
  Future<void> _prefillFrom(String txId) async {
    setState(() {
      _txLoading = true;
      _picked = _Booking.linked;
    });
    try {
      final tx = await ref.read(transactionsRepoProvider).get(txId);
      if (!mounted) return;
      setState(() {
        _txLoading = false;
        _linkedTx = tx;
        _direction = tx.isIncome ? Debt.borrow : Debt.lend;
        _currency = tx.currency;
        _amount.text = Money.input(tx.amountCents);
        _startedOn = DateTime(tx.occurredAt.year, tx.occurredAt.month, tx.occurredAt.day);
      });
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _txLoading = false;
        _txError = describeError(error);
      });
    }
  }

  Future<void> _pickTx() async {
    final tx = await showPickTransactionSheet(
      context,
      type: _txType,
      currency: _currency,
      amountCents: parseMoneyField(_amount.text),
    );
    if (tx == null || !mounted) return;
    setState(() {
      _linkedTx = tx;
      _amount.text = Money.input(tx.amountCents);
      _error = null;
    });
  }

  @override
  void dispose() {
    _counterparty.dispose();
    _amount.dispose();
    _settled.dispose();
    _note.dispose();
    _remaining.dispose();
    super.dispose();
  }

  void _bind(Debt d) {
    if (_bound) return;
    _bound = true;
    _direction = d.direction;
    _kind = d.kind;
    _counterparty.text = d.counterparty;
    _note.text = d.note ?? '';
    _startedOn = localDate(d.startedOn) ?? _startedOn;
    _dueOn = localDate(d.dueOn);
    _counted = d.counted;
    _countedTouched = true;
    _memberId = d.memberId;
    _currency = d.currency;
    _origCurrency = d.currency;
    _origDirection = d.direction;
    _origTotal = d.amountCents;
    _amount.text = Money.input(d.amountCents);
    _origRemaining = outstandingOf(d, ref.read(debtBalancesProvider));
    if (_origRemaining != null) _remaining.text = Money.input(_origRemaining!);
  }

  /// 编辑时改总额：还剩多少没亲手改过就跟着挪同样多（起始那笔记错了，两个数一起错）。
  void _onTotalChanged(String text) {
    if (!_editing || _remainingTouched || _origRemaining == null) return;
    final total = Money.tryParse(text);
    if (total == null) return;
    _remaining.text = Money.input(_origRemaining! + total - _origTotal);
  }

  void _setKind(String kind) => setState(() {
    _kind = kind;
    // 用户自己改过就听用户的。
    if (!_countedTouched) _counted = _countedByDefault;
  });

  /// 「已经收回」那一栏怎么叫：借出是收回，借入是还；人情是收回 / 还的人情。
  String get _settledLabel => switch ((_lend, _favor)) {
    (true, false) => '已经收回',
    (false, false) => '已经还了',
    (true, true) => '已经收回的人情',
    (false, true) => '已经还的人情',
  };

  String get _accountLabel => _lend ? '付款账户' : '收款账户';

  String get _bookingHint => switch (_booking) {
    _Booking.record when _favor => '礼金记成一笔人情$_txTypeLabel',
    _Booking.record => '记成转账：钱从账户${_lend ? '出去' : '进来'}，不算$_txTypeLabel',
    _Booking.linked when _favor => '自动记账、导入的那笔$_txTypeLabel，选它就不再记一遍',
    _Booking.linked => '自动记账、导入的那笔$_txTypeLabel，选它就改成转账，账户不会扣两次',
    _Booking.none => '账户不动，只记个数。以前的旧账选这个',
  };

  Future<void> _save() async {
    final counterparty = _counterparty.text.trim();
    if (counterparty.isEmpty) {
      setState(() => _error = '对方是谁？例如「张三」「小王」');
      return;
    }
    final repo = ref.read(debtsRepoProvider);
    final dueOn = _dueOn == null ? null : Dates.isoDate(_dueOn!);
    if (_editing) {
      final total = parseMoneyField(_amount.text);
      if (total == null || total <= 0) {
        setState(() => _error = '总额填得不对，例如 5000');
        return;
      }
      int? remaining;
      if (_remaining.text.trim().isNotEmpty) {
        remaining = Money.tryParse(_remaining.text);
        if (remaining == null) {
          setState(() => _error = '还剩多少填得不对，例如 2000（多还了写负数）');
          return;
        }
      }
      final calibrate = remaining != null && remaining != _origRemaining;
      return _submit(() async {
        await repo.edit(
          widget.id!,
          kind: _kind,
          counterparty: counterparty,
          startedOn: Dates.isoDate(_startedOn),
          dueOn: dueOn,
          counted: _counted,
          memberId: _memberId,
          note: _note.text.trim(),
          amountCents: total != _origTotal ? total : null,
          remainingCents: calibrate ? remaining : null,
          direction: _direction != _origDirection ? _direction : null,
          currency: _currency != _origCurrency ? _currency : null,
        );
        if (calibrate) refreshMoneyViews(ref);
        return calibrate ? '已保存，还剩 ${Money.format(remaining!, currency: _currency)}' : '已保存';
      });
    }
    // 关联已有流水时金额跟着那笔走：先问选了没有，再看金额。
    final linking = _booking == _Booking.linked;
    if (linking && _linkedTx == null) {
      setState(() => _error = '选一下是哪笔流水；没记过就改成「记一笔」');
      return;
    }
    final amount = parseMoneyField(_amount.text);
    if (amount == null || amount <= 0) {
      setState(() => _error = '多少钱？例如 5000');
      return;
    }
    final settled = parseMoneyField(_settled.text);
    if (settled == -1) {
      setState(() => _error = '「$_settledLabel」填得不对，例如 2000');
      return;
    }
    if (settled != null && settled > amount) {
      setState(() => _error = switch ((_lend, _favor)) {
        (true, false) => '收回的不能比借出去的还多',
        (false, false) => '还掉的不能比借来的还多',
        (true, true) => '收回的人情不能比随出去的还多',
        (false, true) => '还的人情不能比收下的还多',
      });
      return;
    }
    final ledger = ref.read(ledgerProvider).valueOrNull;
    final accountId = _booking == _Booking.record && ledger != null
        ? _accountIn(ledger, ref.read(addTxMemoryProvider))
        : null;
    if (_booking == _Booking.record && accountId == null) {
      setState(() => _error = '选一个$_accountLabel；账户不用动就改成「不记」');
      return;
    }
    return _submit(() async {
      final made = await repo.create(
        direction: _direction,
        kind: _kind,
        counterparty: counterparty,
        amountCents: amount,
        startedOn: Dates.isoDate(_startedOn),
        dueOn: dueOn,
        counted: _counted,
        memberId: _memberId,
        note: _note.text.trim(),
        accountId: accountId,
        accountGuessed: _account.guessed(accountId),
        transactionId: linking ? _linkedTx!.id : null,
        settledCents: settled,
        currency: _currency == ref.read(baseCurrencyProvider) ? null : _currency,
        clientId: _clientId,
      );
      refreshMoneyViews(ref);
      final back = settled ?? 0;
      String money(int cents) => Money.format(cents, currency: _currency);
      return [
        '记好了',
        if (linking)
          _favor ? '那笔$_txTypeLabel算作这份人情的钱，没再记一笔' : '那笔流水变成了转账，账户不会扣两次'
        else if (accountId != null)
          made.alreadyRecorded
              ? alreadyOnBooks
              : back > 0
              ? '记了 ${money(amount)} 和 ${money(back)} 两笔流水'
              : '也记了一笔 ${money(amount)}',
        if (back > 0) back == amount ? '已结清' : '还剩 ${money(amount - back)}',
      ].join('，');
    });
  }

  Future<void> _submit(Future<String> Function() action) async {
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final done = await action();
      refreshNetWorth(ref);
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(done)));
      if (context.canPop()) {
        context.pop();
      } else {
        context.go('/assets?tab=debts');
      }
    } catch (error) {
      if (!mounted) return;
      setState(() => _error = describeWriteError(error));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final ledger = ref.watch(ledgerProvider).valueOrNull;
    final debt = _editing ? ledger?.debt(widget.id) : null;
    if (debt != null) _bind(debt);
    // 总览晚到一步：到了再补上「还剩多少」的初值。
    if (debt != null && _origRemaining == null) {
      _origRemaining = outstandingOf(debt, ref.watch(debtBalancesProvider));
      if (_origRemaining != null) _remaining.text = Money.input(_origRemaining! + (Money.tryParse(_amount.text) ?? _origTotal) - _origTotal);
    }
    final title = _editing ? '编辑债务' : '记一笔债务';
    if (ledger == null) {
      return Scaffold(appBar: AppBar(title: Text(title)), body: const SkeletonList(rows: 5));
    }
    if (_editing && debt == null) {
      return Scaffold(appBar: AppBar(title: Text(title)), body: const InlineError(message: '这笔债务已经不在了。'));
    }

    return Scaffold(
      appBar: AppBar(title: Text(title)),
      // 宽屏两列：左边「谁欠谁、多少、哪天」，右边约定还款、流水怎么记和不常填的几项。
      body: FormColumns(
        main: [
          PickerField(
              label: '方向',
              topGap: LedgerLayout.pagePadding,
              trailing: _editing ? Text('有往来流水时不能改', style: theme.textTheme.bodySmall) : null,
              child: SegmentedButton<String>(
                key: const ValueKey('debt-direction'),
                segments: [
                  ButtonSegment(value: Debt.lend, label: Text(directionLabel(Debt.lend, favor: _favor))),
                  ButtonSegment(value: Debt.borrow, label: Text(directionLabel(Debt.borrow, favor: _favor))),
                ],
                selected: {_direction},
                showSelectedIcon: false,
                onSelectionChanged: (s) => setState(() {
                  _direction = s.first;
                  // 方向换了，要关联的就从支出换成收入（或反过来），原来选的那笔不算数。
                  _linkedTx = null;
                }),
              ),
            ),
          PickerField(
            label: '类型',
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    for (final k in Debt.kinds)
                      ChoiceChip(
                        key: ValueKey('debt-kind-$k'),
                        selected: _kind == k,
                        onSelected: (_) => _setKind(k),
                        label: Text(Debt.kindLabels[k]!),
                      ),
                  ],
                ),
                const SizedBox(height: 6),
                Text(
                  switch (_kind) {
                    Debt.kindLoan => '借钱给人、找人借钱',
                    Debt.kindCredit => '赊账、垫付、代付，回头要结的钱',
                    Debt.kindFavor => '份子钱、礼金往来，记着以后还；默认不算进净资产',
                    _ => '别的往来',
                  },
                  style: theme.textTheme.bodySmall,
                ),
              ],
            ),
          ),
          PickerField(
            label: '对方',
            child: TextField(
              key: const ValueKey('debt-counterparty'),
              controller: _counterparty,
              textInputAction: TextInputAction.next,
              decoration: const InputDecoration(hintText: '例如「张三」「小王」「李阿姨」'),
            ),
          ),
          PickerField(
              label: _editing ? (_favor ? '礼金总额' : '总额') : (_favor ? '礼金' : '金额'),
              trailing: _editing ? Text('借出 / 借入一共多少', style: theme.textTheme.bodySmall) : null,
              child: Row(
                children: [
                  Expanded(
                    child: TextField(
                      key: const ValueKey('debt-amount'),
                      controller: _amount,
                      onChanged: _onTotalChanged,
                      // 关联了已有流水：金额跟着那笔走（服务端要求一样），改金额就换一笔。
                      readOnly: _linkedTx != null,
                      keyboardType: const TextInputType.numberWithOptions(decimal: true),
                      decoration: InputDecoration(
                        prefixText: '${Money.symbolFor(_currency).trim()} ',
                        hintText: '5000',
                        helperText: _linkedTx == null ? null : '金额跟着那笔流水；改金额就换一笔',
                      ),
                    ),
                  ),
                  const SizedBox(width: 12),
                  // 编辑时有往来流水服务端不让改（409，原话照显示）。
                  CurrencyDropdown(
                    key: const ValueKey('debt-currency'),
                    value: _currency,
                    keyPrefix: 'debt-currency',
                    onChanged: (c) => setState(() {
                      _currency = c;
                      _linkedTx = null;
                    }),
                  ),
                ],
              ),
            ),
          if (_editing && _origRemaining != null)
            PickerField(
              label: '还剩多少',
              trailing: Text('和实际对不上就直接改；留一行「校准」备忘', style: theme.textTheme.bodySmall),
              child: TextField(
                key: const ValueKey('debt-remaining'),
                controller: _remaining,
                onChanged: (_) => _remainingTouched = true,
                keyboardType: const TextInputType.numberWithOptions(decimal: true, signed: true),
                decoration: InputDecoration(prefixText: '${Money.symbolFor(_currency).trim()} '),
              ),
            ),
          PickerField(
            label: '哪天',
            child: DayButton(
              day: _startedOn,
              onPressed: () async {
                final picked = await pickPastDay(context, initial: _startedOn, help: '哪天的事');
                if (picked != null) setState(() => _startedOn = picked);
              },
            ),
          ),
        ],
        side: [
          PickerField(
            label: '约定哪天还',
            topGap: LedgerLayout.pagePadding,
            child: Row(
              children: [
                Expanded(
                  child: OutlinedButton.icon(
                    key: const ValueKey('debt-due'),
                    onPressed: () async {
                      final picked = await pickAnyDay(
                        context,
                        initial: _dueOn ?? _startedOn.add(const Duration(days: 30)),
                        first: _startedOn,
                        help: '约定哪天还',
                      );
                      if (picked != null) setState(() => _dueOn = picked);
                    },
                    icon: const Icon(Icons.event_outlined, size: 18),
                    label: Text(_dueOn == null ? '没约定' : Dates.dayLabel(_dueOn!)),
                  ),
                ),
                if (_dueOn != null)
                  IconButton(
                    tooltip: '不约定了',
                    onPressed: () => setState(() => _dueOn = null),
                    icon: const Icon(Icons.close),
                  ),
              ],
            ),
          ),
          if (!_editing) ..._bookingFields(theme, ledger),
          const SizedBox(height: LedgerLayout.itemGap),
          _more(theme, ledger),
        ],
        bottom: [
          const SizedBox(height: LedgerLayout.itemGap),
          FormSubmit(label: _editing ? '保存' : '记好了', busy: _busy, error: _error, onPressed: _save),
        ],
      ),
    );
  }

  /// 流水：现在记一笔（选账户）、已经记过（选那笔）、不记。
  List<Widget> _bookingFields(ThemeData theme, LedgerData ledger) => [
    PickerField(
      label: '流水',
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          SegmentedButton<_Booking>(
            key: const ValueKey('debt-booking'),
            segments: const [
              ButtonSegment(value: _Booking.record, label: Text('记一笔')),
              ButtonSegment(value: _Booking.linked, label: Text('已经记过')),
              ButtonSegment(value: _Booking.none, label: Text('不记')),
            ],
            selected: {_booking},
            showSelectedIcon: false,
            onSelectionChanged: (s) => setState(() {
              _picked = s.first;
              _linkedTx = null;
              _error = null;
            }),
          ),
          const SizedBox(height: 6),
          Text(_bookingHint, style: theme.textTheme.bodySmall),
        ],
      ),
    ),
    const SizedBox(height: LedgerLayout.itemGap),
    if (_booking == _Booking.record)
      AccountSection(
        keyPrefix: 'debt-account',
        label: _accountLabel,
        accounts: accountsIn(ledger, _currency),
        selectedId: _accountIn(ledger, ref.watch(addTxMemoryProvider)),
        emptyHint: '没有${currencyName(_currency)}账户；账户不用动就改成「不记」',
        onSelected: (id) => setState(() {
          _account.pick(id);
          _picked ??= _Booking.record;
        }),
      ),
    if (_booking == _Booking.linked)
      Padding(
        padding: const EdgeInsets.symmetric(horizontal: LedgerLayout.pagePadding),
        child: _linkedTx != null
            ? LinkedTxRow(key: const ValueKey('debt-linked-tx'), tx: _linkedTx!, ledger: ledger, onTap: _pickTx)
            : Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  OutlinedButton.icon(
                    key: const ValueKey('debt-pick-tx'),
                    onPressed: _txLoading ? null : _pickTx,
                    icon: const Icon(Icons.receipt_long_outlined, size: 18),
                    label: Text(_txLoading ? '正在读那笔流水…' : '选那笔$_txTypeLabel'),
                  ),
                  if (_txError != null)
                    Padding(
                      padding: const EdgeInsets.only(top: 6),
                      child: Text(
                        '那笔流水读不出来：$_txError',
                        style: theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.error),
                      ),
                    ),
                ],
              ),
      ),
  ];

  /// 不常填的：已经收回的、家里谁的、计不计入净资产、备注。和默认不一样时一打开就摊开。
  Widget _more(ThemeData theme, LedgerData ledger) {
    final members = ledger.activeMembers;
    return MoreSection(
      key: const ValueKey('debt-more'),
      summary: [
        if (!_editing) _settledLabel,
        if (members.length > 1) '家里谁的',
        '计入净资产',
        '备注',
      ].join('、'),
      initiallyExpanded:
          formIsTwoColumn(context) || _note.text.isNotEmpty || _counted != _countedByDefault || _memberId != _me,
      children: [
        if (!_editing)
          PickerField(
            label: _settledLabel,
            topGap: LedgerLayout.itemGap,
            // 钱怎么走跟着上面的「流水」：记了借出那笔，收回的也经同一个账户记，账户才对得上。
            trailing: Text(_booking == _Booking.none ? '只调还剩多少，不记账' : '也经选的账户记一笔', style: theme.textTheme.bodySmall),
            child: TextField(
              key: const ValueKey('debt-settled'),
              controller: _settled,
              keyboardType: const TextInputType.numberWithOptions(decimal: true),
              decoration: InputDecoration(
                prefixText: '${Money.symbolFor(_currency).trim()} ',
                hintText: _lend ? '以前收回过一部分就填' : '以前还过一部分就填',
              ),
            ),
          ),
        if (members.length > 1)
          PickerField(
            label: '家里谁的',
            topGap: _editing ? LedgerLayout.itemGap : LedgerLayout.groupGap,
            child: Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                ChoiceChip(
                  key: const ValueKey('debt-member-none'),
                  selected: _memberId == null,
                  onSelected: (_) => setState(() => _memberId = null),
                  label: const Text('家庭共用'),
                ),
                for (final m in members)
                  ChoiceChip(
                    key: ValueKey('debt-member-${m.id}'),
                    selected: _memberId == m.id,
                    onSelected: (_) => setState(() => _memberId = m.id),
                    label: Text(m.label),
                  ),
              ],
            ),
          ),
        const SizedBox(height: LedgerLayout.itemGap),
        SwitchListTile(
          key: const ValueKey('debt-counted'),
          value: _counted,
          onChanged: (v) => setState(() {
            _counted = v;
            _countedTouched = true;
          }),
          title: const Text('计入净资产'),
          subtitle: Text(_favor ? '人情默认不算：是情分，不一定按钱还' : '别人欠我的算资产、我欠别人的算负债'),
        ),
        PickerField(
          label: '备注',
          topGap: LedgerLayout.itemGap,
          child: TextField(
            key: const ValueKey('debt-note'),
            controller: _note,
            maxLines: 2,
            decoration: const InputDecoration(hintText: '借条、利息、谁经手的'),
          ),
        ),
      ],
    );
  }
}
