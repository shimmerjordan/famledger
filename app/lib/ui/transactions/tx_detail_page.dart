import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../app/providers.dart';
import '../../app/shell.dart';
import '../../app/theme.dart';
import '../../capture/pipeline.dart' show kTransferNote;
import '../../core/dates.dart';
import '../../core/ids.dart';
import '../../core/money.dart';
import '../../data/models/models.dart';
import '../../data/repos/ledger_repo.dart';
import '../../data/repos/recurring_repo.dart';
import '../add_tx/account_picker.dart';
import '../add_tx/category_grid.dart';
import '../add_tx/date_time_buttons.dart';
import '../add_tx/fund_picker.dart';
import '../add_tx/member_picker.dart';
import '../add_tx/picker_field.dart';
import '../add_tx/transfer_sides.dart';
import '../assets/asset_providers.dart';
import '../debts/debt_widgets.dart';
import '../recurring/period_picker.dart';
import '../recurring/recurring_form.dart';
import '../widgets/widgets.dart';
import 'tx_actions.dart';
import 'tx_learning.dart';
import 'tx_providers.dart';
import 'tx_source.dart';
import 'tx_tile.dart';

/// 流水详情 = 编辑页：一行一项的摘要，点哪项改哪项。
///
/// 底部只有一个主按钮：待确认的是「确认」、疑似重复的是「不是重复」，都连同改动一起存；
/// 其余的平时没有按钮，动过东西才冒出「保存」。删除立刻生效，底部可以撤销。
/// 「疑似转账」的，按钮上直说记成什么（「记成支出」）：写「确认」，人会当成「对，是转账」，结果算成花掉了。
class TxDetailPage extends ConsumerStatefulWidget {
  const TxDetailPage(this.id, {super.key});

  final String id;

  @override
  ConsumerState<TxDetailPage> createState() => _TxDetailPageState();
}

class _TxDetailPageState extends ConsumerState<TxDetailPage> {
  final TextEditingController _amount = TextEditingController();
  final TextEditingController _merchant = TextEditingController();
  final TextEditingController _note = TextEditingController();

  /// 跨币种转账的到账金额（转入那一侧的币）。
  final TextEditingController _toAmount = TextEditingController();

  /// 没挂账户的流水（只走板块）自己选的币种；挂了账户的跟着账户走。
  String? _currency;

  /// 已经把哪条流水灌进输入框了（避免每次 build 都覆盖用户正在改的字）。
  String? _bound;

  String? _type;
  DateTime? _occurredAt;

  /// 「计入账户余额」改成的值；null = 沿用这笔原来的。
  bool? _offBalance;

  /// 用户亲手改过的那些字段。key 在 map 里 = 改过（值可以是 null，
  /// 表示「这一侧就是不填」——转账从「账户+基金两对」改成只留一对时要用到）。
  final Map<String, String?> _picked = {};

  static const String _kFund = 'fund';
  static const String _kToFund = 'toFund';
  static const String _kAccount = 'account';
  static const String _kToAccount = 'toAccount';
  static const String _kCategory = 'category';
  static const String _kMember = 'member';

  /// 改过就用改过的，没改过就用这条流水原来的值。
  String? _value(String key, String? original) =>
      _picked.containsKey(key) ? _picked[key] : original;

  void _pick(String key, String? value) => setState(() {
    _picked[key] = value;
    _error = null;
  });

  /// 选了「重复」：保存之后照这笔建一条周期账单。
  String? _repeat;

  String? _error;
  bool _busy = false;

  /// 正展开着改的那一段（一次只展开一段）；null = 全收着，页面就是一份摘要。
  String? _open;

  void _toggle(String key) => setState(() => _open = _open == key ? null : key);

  @override
  void dispose() {
    _amount.dispose();
    _merchant.dispose();
    _note.dispose();
    _toAmount.dispose();
    super.dispose();
  }

  void _bind(Transaction tx) {
    if (_bound == tx.id) return;
    _bound = tx.id;
    _amount.text = tx.needsAmount ? '' : Money.plain(tx.amountCents);
    _merchant.text = tx.merchant ?? '';
    _note.text = _noteOf(tx);
    _toAmount.text = tx.toAmountCents == null ? '' : Money.input(tx.toAmountCents!);
    if (tx.isPending) _open = _needsLook(tx);
  }

  /// 系统标的「疑似转账」，还没人选过是转账还是收支。
  static bool _maybeTransfer(Transaction tx) => tx.status != 'confirmed' && tx.note == kTransferNote;

  /// 备注框里的字。那个标记不是谁写的备注，不放进去。
  static String _noteOf(Transaction tx) => _maybeTransfer(tx) ? '' : tx.note ?? '';

  /// 待确认的一打开就摊开最该看的那一项：可能是转账的看类型，没归类的挑类别，其余看原文对不对。
  static String? _needsLook(Transaction tx) {
    if (tx.isTransfer || _maybeTransfer(tx)) return 'type';
    if (tx.categoryId == null) return _kCategory;
    return (tx.rawText ?? '').isEmpty ? null : 'source';
  }

  /// 有没有动过东西（动过又改回原样的不算）。
  bool _isDirty(Transaction tx) {
    final original = {
      _kFund: tx.fundId,
      _kToFund: tx.toFundId,
      _kAccount: tx.accountId,
      _kToAccount: tx.toAccountId,
      _kCategory: tx.categoryId,
      _kMember: tx.memberId,
    };
    return _repeat != null ||
        (Money.tryParse(_amount.text) ?? 0) != tx.amountCents ||
        Money.tryParse(_toAmount.text) != tx.toAmountCents ||
        _merchant.text.trim() != (tx.merchant ?? '') ||
        _note.text.trim() != _noteOf(tx) ||
        (_type ?? tx.type) != tx.type ||
        (_currency ?? tx.currency) != tx.currency ||
        (_offBalance ?? tx.offBalance) != tx.offBalance ||
        !(_occurredAt ?? tx.occurredAt).isAtSameMomentAs(tx.occurredAt) ||
        _picked.entries.any((e) => e.value != original[e.key]);
  }

  /// 这笔现在是什么币：挂了账户跟账户，没挂就是自己选的（默认原来的）。
  String _currencyOf(Transaction tx, LedgerData? ledger, String? accountId) =>
      (accountId == null ? null : ledger?.account(accountId)?.currency) ?? _currency ?? tx.currency;

  /// 转入那一侧的币：转入账户的币；没有转入账户就和转出同币。
  String _toCurrencyOf(Transaction tx, LedgerData? ledger, String? accountId, String? toAccountId) =>
      (toAccountId == null ? null : ledger?.account(toAccountId)?.currency) ?? _currencyOf(tx, ledger, accountId);

  /// 选择器里的候选：在用的那些，加上这笔原来选的（归档了、或是债务的内部账户）——不然改走了就选不回来。
  List<Fund> _fundsWith(LedgerData ledger, Iterable<String?> keep) => [
    ...ledger.activeFunds,
    for (final id in keep.toSet())
      if (id != null && !ledger.activeFunds.any((f) => f.id == id)) ?ledger.fund(id),
  ];

  List<Account> _accountsWith(LedgerData ledger, Iterable<String?> keep) => [
    ...ledger.activeAccounts,
    for (final id in keep.toSet())
      if (id != null && !ledger.activeAccounts.any((a) => a.id == id)) ?ledger.account(id),
  ];

  String _typeOf(Transaction tx) => _type ?? tx.type;
  DateTime _timeOf(Transaction tx) => _occurredAt ?? tx.occurredAt;

  /// 跑一个写操作：转圈、成功提示、失败行内说明，一处写完。
  /// [action] 可以返回一句更贴切的提示（例如离线时的「已离线保存」）；[done] 不给就是 action 自己提示过了。
  Future<void> _run(
    Future<String?> Function() action, {
    String? done,
    bool pop = false,
  }) async {
    final container = ProviderScope.containerOf(context, listen: false);
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final message = await action();
      // 页面已经关掉了也要刷新：列表和首页还等着看结果。
      refreshTxViews(container);
      if (!mounted) return;
      if (message ?? done case final text?) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(text)));
      }
      if (pop && context.canPop()) context.pop();
    } catch (error) {
      if (!mounted) return;
      setState(() => _error = describeError(error));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  /// 换收支类型。类别分两套，换了要重挑：显式置空，PATCH 里才会送 null（remove 只是退回原来的类别）；换回来还是原来的。
  /// 改成转账、从转账改回来，账户跟着钱的方向挪；板块只有一头的转账服务端不收，先不动板块。
  void _setType(Transaction tx, String type) => setState(() {
    final was = _typeOf(tx);
    final back = type == tx.type;
    final transfer = type == Transaction.typeTransfer;
    if (transfer != (was == Transaction.typeTransfer)) {
      final (:from, :to) = accountsFor(
        type,
        was: was,
        from: _value(_kAccount, tx.accountId),
        to: _value(_kToAccount, tx.toAccountId),
      );
      const [_kFund, _kToFund, _kAccount, _kToAccount].forEach(_picked.remove);
      if (!back) {
        _picked.addAll({_kAccount: from, _kToAccount: to, if (transfer) _kFund: null, _kToFund: null});
        // 接着就挑缺的那一头。
        if (transfer) _open = from == null ? _kAccount : _kToAccount;
      }
    }
    back ? _picked.remove(_kCategory) : _picked[_kCategory] = null;
    _type = type;
    _error = null;
  });

  /// 主按钮上的字。
  String _submitLabel(Transaction tx) {
    final type = _typeOf(tx);
    final asMoney = _maybeTransfer(tx) && type != Transaction.typeTransfer ? '记成${_typeLabels[type]}' : null;
    if (tx.isPending) return asMoney ?? '确认';
    return tx.isDuplicate ? '不是重复，${asMoney ?? '照记'}' : '保存';
  }

  /// 待确认、疑似重复的一起把状态改成已确认；其余的只存改动。
  Future<void> _submit(Transaction tx) async {
    final settle = tx.isPending || tx.isDuplicate;
    if (tx.isPending && !_isDirty(tx) && !_maybeTransfer(tx) && !tx.needsAmount) {
      final repo = ref.read(transactionsRepoProvider);
      return _run(
        () async => await wentToOutbox(repo, () => repo.confirm(tx.id)) ? '已离线保存，联网后自动上传' : null,
        done: '已确认',
        pop: true,
      );
    }
    return _save(tx, confirm: settle);
  }

  Future<void> _save(Transaction tx, {required bool confirm}) async {
    final cents = Money.tryParse(_amount.text);
    if (cents == null || cents <= 0) {
      setState(() => _error = _amount.text.trim().isEmpty ? '填一下多少钱，例如 35.50' : '金额填得不对，例如 35.50');
      return;
    }
    final type = _typeOf(tx);
    final isTransfer = type == Transaction.typeTransfer;
    final fundId = _value(_kFund, tx.fundId);
    final toFundId = _value(_kToFund, tx.toFundId);
    final accountId = _value(_kAccount, tx.accountId);
    final toAccountId = _value(_kToAccount, tx.toAccountId);

    final problem = isTransfer
        ? transferProblem(accountId: accountId, toAccountId: toAccountId, fundId: fundId, toFundId: toFundId)
        : (fundId == null ? '请选择一个板块' : null);
    if (problem != null) {
      setState(() => _error = problem);
      return;
    }

    final ledger = ref.read(ledgerProvider).valueOrNull;
    final currency = _currencyOf(tx, ledger, accountId);
    final cross = isTransfer && toAccountId != null && _toCurrencyOf(tx, ledger, accountId, toAccountId) != currency;
    int? toCents;
    if (cross) {
      toCents = Money.tryParse(_toAmount.text);
      if (toCents == null || toCents <= 0) {
        setState(() => _error = '两边币种不同，填一下到账多少，例如 669.40');
        return;
      }
    }

    final patch = <String, dynamic>{
      'type': type,
      'amountCents': cents,
      if (accountId == null && currency != tx.currency) 'currency': currency,
      if (cross) 'toAmountCents': toCents,
      // 服务端要带时区偏移的 ISO（不带就 400）。
      'occurredAt': Dates.isoLocal(_timeOf(tx)),
      'merchant': _merchant.text.trim(),
      'note': _note.text.trim(),
      'memberId': _value(_kMember, tx.memberId),
      'fundId': fundId,
      'accountId': accountId,
      'categoryId': isTransfer ? null : _value(_kCategory, tx.categoryId),
      'toFundId': isTransfer ? toFundId : null,
      'toAccountId': isTransfer ? toAccountId : null,
      if (_offBalance != null) 'offBalance': _offBalance,
      if (confirm) 'status': 'confirmed',
      // 打开着、或者断网排着队的工夫，它可能已经并进了别的一笔：改留下的那笔，别翻成「不是重复」。
      if (!tx.isDuplicate) 'followDuplicate': true,
    };
    final categoryId = patch['categoryId'] as String?;
    final done = confirm ? '已确认' : '已保存';
    // 存的工夫里人可能已经退出去了，后面几步要用的先拿在手上。
    final container = ProviderScope.containerOf(context, listen: false);
    final messenger = ScaffoldMessenger.of(context);
    final repo = ref.read(transactionsRepoProvider);
    final recurring = ref.read(recurringRepoProvider);
    await _run(
      () async {
        final saved = await repo.update(tx.id, patch);
        teachModel(
          repo,
          [saved],
          categoryId: categoryId == tx.categoryId ? null : categoryId,
          fundId: isTransfer || fundId == tx.fundId ? null : fundId,
        );
        showSaved(container, messenger, repo, saved, await _afterSave(saved, recurring, done));
        return null;
      },
      pop: true,
    );
  }

  /// 存好之后说的那句话。选了「重复」的在这里顺手建好周期账单；改动已经存好了，建不成只说明白，不当成保存失败。
  Future<String> _afterSave(Transaction saved, RecurringRepo recurring, String done) async {
    // 断网时 update 不再抛异常，而是先记在本地队列里。
    if (saved.pendingSync) {
      return _repeat == null ? '已离线保存，联网后自动上传' : '已离线保存。「重复」要联网后再设一次';
    }
    // 替下的那笔本来就是周期账单记的，不用再建一条。
    if (_repeat == null || saved.replaced?.recurringId != null) return savedText(saved, done);
    final text = savedText(saved, '已保存');
    try {
      final rule = await recurring.createFrom(saved.id, period: _repeat);
      _repeat = null;
      return '$text，以后${rule.scheduleLabel}自动记一笔';
    } catch (error) {
      return '$text，但没设成重复：${describeError(error)}';
    }
  }

  /// 这笔能不能当债务往来：支出 / 收入、走了账户、已确认（待确认的余额里没有它）、账户不是哪笔债务的内部账户
  /// （那就已经是往来了）、也没被人情关联过（那段改成说明）。
  static bool _canLinkDebt(Transaction tx, LedgerData ledger) =>
      (tx.isExpense || tx.isIncome) &&
      tx.accountId != null &&
      tx.status == 'confirmed' &&
      ledger.account(tx.accountId)?.isDebt != true &&
      ledger.favorLinkedDebt(tx.id) == null;

  /// 支出能接：借出的债务（再借给）、借入的债务（还钱）；收入能接：借入的（又借了）、借出的（还回来）。
  /// 人情按同样的方向：随礼是支出、收礼是收入。
  static ({bool add, String label}) _debtOption(Debt d, {required bool expense}) {
    final cp = d.counterparty;
    if (d.isFavor) {
      if (expense) return d.isLend ? (add: true, label: '又随了 $cp 的礼') : (add: false, label: '还了 $cp 的人情');
      return d.isLend ? (add: false, label: '$cp 回礼了') : (add: true, label: '又收了 $cp 的礼');
    }
    if (expense) return d.isLend ? (add: true, label: '再借给 $cp') : (add: false, label: '还 $cp');
    return d.isLend ? (add: false, label: '$cp 还回来') : (add: true, label: '又借了 $cp 的');
  }

  /// 「关联到已有债务」：列出能接这笔钱的债务（同币种；还钱 / 收回的要还欠着这么多），每行写清会发生什么，
  /// 点了就按这笔的金额、日期记成那笔债务的往来 —— 服务端把这笔改成转账，账户不会扣两次。
  Future<void> _linkDebt(Transaction tx, LedgerData ledger) async {
    // 还剩多少在总览里：等它回来再筛（取不到就不筛，服务端的 over_settle 会拦）。
    StatsOverview? overview;
    try {
      overview = await ref.read(statsProvider(Dates.currentMonth()).future);
    } catch (_) {
      overview = ref.read(debtBalancesProvider);
    }
    if (!mounted) return;
    final options = <({Debt debt, bool add, String label})>[];
    for (final d in ledger.activeDebts) {
      if (d.currency.toUpperCase() != tx.currency.toUpperCase()) continue;
      final option = _debtOption(d, expense: tx.isExpense);
      final left = outstandingOf(d, overview);
      if (!option.add && left != null && left < tx.amountCents) continue;
      options.add((debt: d, add: option.add, label: option.label));
    }
    final money = Money.format(tx.amountCents, currency: tx.currency);
    final picked = await showModalBottomSheet<({Debt debt, bool add, String label})>(
      useRootNavigator: true,
      context: context,
      showDragHandle: true,
      useSafeArea: true,
      builder: (sheet) => ListView(
        shrinkWrap: true,
        padding: const EdgeInsets.only(bottom: LedgerLayout.pagePadding),
        children: [
          SectionHeader('这 $money 是哪笔债务的往来'),
          if (options.isEmpty)
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: LedgerLayout.pagePadding),
              child: Text(
                '没有能接这笔钱的债务（要同币种，还钱 / 收回的要还欠着这么多）。可以「记成一笔新债务」。',
                style: Theme.of(sheet).textTheme.bodySmall,
              ),
            ),
          for (final o in options)
            ListTile(
              key: ValueKey('link-debt-${o.debt.id}'),
              leading: Icon(debtIcon(o.debt)),
              title: Text(o.label),
              subtitle: Text(
                [o.debt.title, o.debt.kindLabel, if (outstandingOf(o.debt, overview) case final left?) '还剩 ${Money.format(left, currency: o.debt.currency)}'].join(' · '),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
              onTap: () => Navigator.of(sheet).pop(o),
            ),
        ],
      ),
    );
    if (picked == null || !mounted) return;
    await _run(
      () async {
        await ref.read(debtsRepoProvider).move(
          picked.debt.id,
          add: picked.add,
          amountCents: tx.amountCents,
          occurredOn: Dates.isoDate(tx.occurredAt),
          transactionId: tx.id,
          clientId: newClientId(),
        );
        refreshMoneyViews(ref);
        return picked.debt.isFavor ? '已记成「${picked.label}」' : '已记成「${picked.label}」，这笔流水变成了转账';
      },
      done: '已关联',
    );
  }

  Future<void> _delete(Transaction tx) => _run(
    () async {
      await deleteTxWithUndo(context, ref, tx);
      return null;
    },
    pop: true,
  );

  @override
  Widget build(BuildContext context) {
    final async = ref.watch(txDetailProvider(widget.id));
    final ledger = ref.watch(ledgerProvider).valueOrNull;
    final tx = async.valueOrNull;
    if (tx != null) _bind(tx);
    final dirty = tx != null && _isDirty(tx);

    return DiscardGuard(
      canPop: !dirty,
      title: '改动还没保存',
      message: '现在离开，刚才改的就没了。',
      child: Scaffold(
        appBar: AppBar(
          title: const Text('流水详情'),
          actions: [
            if (tx != null)
              IconButton(
                tooltip: '删除',
                onPressed: _busy ? null : () => _delete(tx),
                icon: const Icon(Icons.delete_outline),
              ),
          ],
        ),
        body: AsyncValueView<Transaction>(
          value: async,
          loading: const SkeletonList(rows: 6),
          onRetry: () => ref.invalidate(txDetailProvider(widget.id)),
          errorPadding: const EdgeInsets.all(LedgerLayout.pagePadding),
          data: (tx) => _form(tx, ledger),
        ),
        bottomNavigationBar: tx == null || !(dirty || tx.isPending || tx.isDuplicate || _error != null)
            ? null
            : _actionBar(tx, dirty: dirty),
      ),
    );
  }

  /// 底部唯一的主按钮，出错就写在它上面。
  Widget _actionBar(Transaction tx, {required bool dirty}) {
    final theme = Theme.of(context);
    return ConstrainedBottomBar(
      maxWidth: 720,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (_error != null)
            Padding(
              padding: const EdgeInsets.only(bottom: 8),
              child: Text(
                _error!,
                style: theme.textTheme.bodyMedium?.copyWith(color: theme.colorScheme.error),
              ),
            ),
          FilledButton(
            key: const ValueKey('tx-submit'),
            onPressed: _busy || !(dirty || tx.isPending || tx.isDuplicate) ? null : () => _submit(tx),
            child: Text(_submitLabel(tx)),
          ),
        ],
      ),
    );
  }

  Widget _form(Transaction tx, LedgerData? ledger) {
    final theme = Theme.of(context);
    final type = _typeOf(tx);
    final isTransfer = type == Transaction.typeTransfer;
    final categories = ledger == null
        ? const <TxCategory>[]
        : (type == Transaction.typeIncome
              ? ledger.incomeCategories()
              : ledger.expenseCategories());
    final categoryId = _value(_kCategory, tx.categoryId);
    final fundId = _value(_kFund, tx.fundId);
    final toFundId = _value(_kToFund, tx.toFundId);
    final accountId = _value(_kAccount, tx.accountId);
    final toAccountId = _value(_kToAccount, tx.toAccountId);
    final memberId = _value(_kMember, tx.memberId);
    final merchant = _merchant.text.trim();
    final note = _note.text.trim();
    final currency = _currencyOf(tx, ledger, accountId);
    final toCurrency = _toCurrencyOf(tx, ledger, accountId, toAccountId);
    final cross = isTransfer && toAccountId != null && toCurrency != currency;

    // 一行一项的摘要，点哪一项就在它下面展开选择器：看一笔账不用滚过 15 个类别图标和
    // 三排芯片；要改哪个就点哪个。
    return ReadableListView(
      maxWidth: 720,
      padding: const EdgeInsets.only(bottom: LedgerLayout.groupGap),
      children: [
        _Header(
          tx: tx,
          amount: _amount,
          type: type,
          currency: currency,
          onChanged: () => setState(() => _error = null),
        ),
        if (cross)
          PickerField(
            key: const ValueKey('tx-to-amount-field'),
            label: '到账多少（${currencyName(toCurrency)}）',
            topGap: LedgerLayout.itemGap,
            trailing: Text('两边币种不同', style: theme.textTheme.bodySmall),
            child: TextField(
              key: const ValueKey('tx-to-amount'),
              controller: _toAmount,
              onChanged: (_) => setState(() => _error = null),
              keyboardType: const TextInputType.numberWithOptions(decimal: true),
              decoration: InputDecoration(prefixText: '${Money.symbolFor(toCurrency).trim()} ', hintText: '669.40'),
            ),
          ),
        const SizedBox(height: 8),
        _section(
          key: 'note',
          label: '商户与备注',
          value: SummaryText([if (merchant.isNotEmpty) merchant, if (note.isNotEmpty) note].join(' · ')),
          child: Column(
            children: [
              TextField(
                controller: _merchant,
                onChanged: (_) => setState(() {}),
                decoration: const InputDecoration(hintText: '商户'),
              ),
              const SizedBox(height: 8),
              TextField(
                controller: _note,
                maxLines: 2,
                onChanged: (_) => setState(() {}),
                decoration: const InputDecoration(hintText: '备注'),
              ),
            ],
          ),
        ),
        if (ledger == null)
          const SkeletonList(rows: 3)
        else ...[
          if (!isTransfer)
            _section(
              key: _kCategory,
              label: '类别',
              value: SummaryCategory(ledger.category(categoryId)),
              child: CategoryGrid(
                categories: categories,
                selectedId: categoryId,
                onSelected: (id) => _pick(_kCategory, id),
              ),
            ),
          _section(
            key: _kFund,
            label: isTransfer ? '从哪个板块转出' : '板块',
            value: SummaryFund(ledger, fundId),
            flush: true,
            child: FundPicker(
              funds: _fundsWith(ledger, [tx.fundId, fundId]),
              selectedId: fundId,
              onSelected: (id) => _pick(_kFund, id),
            ),
          ),
          if (isTransfer)
            _section(
              key: _kToFund,
              label: '转入哪个板块',
              value: SummaryFund(ledger, toFundId),
              flush: true,
              child: FundPicker(
                funds: _fundsWith(ledger, [tx.toFundId, toFundId]),
                keyPrefix: 'to-fund',
                selectedId: toFundId,
                onSelected: (id) => _pick(_kToFund, id),
              ),
            ),
          _section(
            key: _kAccount,
            label: isTransfer ? '从哪个账户转出' : '账户',
            value: SummaryText(ledger.account(accountId)?.name, empty: isTransfer ? '不走账户' : '没填'),
            child: AccountPicker(
              accounts: _accountsWith(ledger, [tx.accountId, accountId]),
              selectedId: accountId,
              onSelected: (id) => _pick(_kAccount, id),
            ),
          ),
          if (isTransfer)
            _section(
              key: _kToAccount,
              label: '转入哪个账户',
              value: SummaryText(ledger.account(toAccountId)?.name, empty: '不走账户'),
              child: AccountPicker(
                accounts: _accountsWith(ledger, [tx.toAccountId, toAccountId]),
                selectedId: toAccountId,
                keyPrefix: 'to-account',
                onSelected: (id) => _pick(_kToAccount, id),
              ),
            ),
          _section(
            key: _kMember,
            label: '成员',
            value: SummaryText(ledger.member(memberId)?.label),
            child: MemberPicker(
              members: ledger.activeMembers,
              selectedId: memberId,
              onSelected: (id) => _pick(_kMember, id),
            ),
          ),
        ],
        _section(
          key: 'time',
          label: '时间',
          value: SummaryText(Dates.dateTimeLabel(_timeOf(tx))),
          child: DateTimeButtons(value: _timeOf(tx), onChanged: (at) => setState(() => _occurredAt = at)),
        ),
        _section(
          key: 'type',
          label: '类型',
          value: SummaryText(_typeLabels[type]),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              SegmentedButton<String>(
                segments: [
                  for (final MapEntry(:key, :value) in _typeLabels.entries) ButtonSegment(value: key, label: Text(value)),
                ],
                selected: {type},
                showSelectedIcon: false,
                style: SegmentedButton.styleFrom(minimumSize: const Size(0, 48)),
                onSelectionChanged: (values) => _setType(tx, values.first),
              ),
              if (_maybeTransfer(tx) && !isTransfer) ...[
                const SizedBox(height: 8),
                Text(
                  '像是转账。还信用卡、充值、提现这类，钱还是自己的：选「转账・拨款」，不算${_typeLabels[type]}。',
                  style: theme.textTheme.bodySmall,
                ),
              ],
            ],
          ),
        ),
        // 没挂账户的流水（只走板块）：币种自己选；挂了账户的跟着账户走，不用选。
        if (accountId == null)
          _section(
            key: 'currency',
            label: '币种',
            value: SummaryText(currencyName(currency)),
            child: Align(
              alignment: Alignment.centerLeft,
              child: CurrencyDropdown(
                keyPrefix: 'tx-currency',
                value: currency,
                onChanged: (c) => setState(() => _currency = c),
              ),
            ),
          ),
        // 走了账户的流水才有「计不计入账户余额」可说（账单导入进来的默认不计入：余额在账户里校准）。
        if (isTransfer ? (accountId != null || toAccountId != null) : accountId != null)
          _section(
            key: 'balance',
            label: '账户余额',
            value: SummaryText((_offBalance ?? tx.offBalance) ? '不计入' : '计入'),
            child: SwitchListTile(
              key: const ValueKey('tx-off-balance'),
              contentPadding: EdgeInsets.zero,
              value: !(_offBalance ?? tx.offBalance),
              onChanged: (v) => setState(() => _offBalance = !v),
              title: const Text('计入账户余额'),
              subtitle: const Text('关掉后这笔只进收支统计、板块和预算，不加减账户余额 —— 余额在账户里直接校准'),
            ),
          ),
        if (ledger != null) ..._repeatRow(tx, ledger, accountId, toAccountId),
        // 借出、收回、借入、还款的钱常常先被自动记账 / 导入记成了支出 / 收入：从这里把它交给债务，不再记第二笔。
        if (ledger != null && _canLinkDebt(tx, ledger))
          _section(
            key: 'debt',
            label: '债务',
            value: const SummaryText(null, empty: '没关联'),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  '借出、收回、借入、还款的钱：关联后变成账户和债务之间的转账，不再算${tx.isExpense ? '支出' : '收入'}，账户也不会扣两次。',
                  style: theme.textTheme.bodySmall,
                ),
                const SizedBox(height: 8),
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    OutlinedButton.icon(
                      key: const ValueKey('tx-link-debt'),
                      onPressed: _busy ? null : () => _linkDebt(tx, ledger),
                      icon: const Icon(Icons.handshake_outlined, size: 18),
                      label: const Text('关联到已有债务'),
                    ),
                    OutlinedButton.icon(
                      key: const ValueKey('tx-new-debt'),
                      onPressed: _busy ? null : () => context.push('/assets/debts/new?txId=${tx.id}'),
                      icon: const Icon(Icons.add, size: 18),
                      label: const Text('记成一笔新债务'),
                    ),
                  ],
                ),
              ],
            ),
          ),
        // 已经作为人情关联过的：这一段改成说明，别再邀请用户点第二次（服务端也会拒）。
        if (ledger?.favorLinkedDebt(tx.id) case final linked? when tx.isExpense || tx.isIncome)
          SummaryRow(
            key: const ValueKey('tx-favor-linked'),
            label: '债务',
            value: SummaryText('人情「${linked.counterparty}」的往来，钱就是这笔'),
            onTap: () => context.push('/assets/debts/${linked.id}'),
            trailing: _chevron(context),
          ),
        if (tx.source != 'manual' || tx.rawText != null)
          _section(
            key: 'source',
            label: '来源',
            value: SummaryText(
              [
                txSourceName(tx),
                if (tx.confidence case final confidence? when confidence > 0) '${(confidence * 100).round()}% 可信',
              ].join(' · '),
            ),
            child: _Provenance(tx: tx),
          ),
      ],
    );
  }

  static const Map<String, String> _typeLabels = {
    Transaction.typeExpense: '支出',
    Transaction.typeIncome: '收入',
    // 间隔号用全角「・」(U+30FB) 而不是「·」(U+00B7)：后者在 Roboto 里，网页版会把标签切成中英两段
    // 字体，SegmentedButton 按文字本来宽度定尺寸时量窄了、折成两行。
    Transaction.typeTransfer: '转账・拨款',
  };

  static Widget _chevron(BuildContext context) => Icon(
    Icons.chevron_right,
    size: 20,
    color: Theme.of(context).colorScheme.onSurfaceVariant,
  );

  /// 「重复」：已经属于某条周期账单的点进去改那条；其余的在这里选个周期，保存时照这笔建一条。
  List<Widget> _repeatRow(Transaction tx, LedgerData ledger, String? accountId, String? toAccountId) {
    if (ledger.recurringOf(tx.recurringId) case final rule?) {
      return [
        SummaryRow(
          key: const ValueKey('tx-section-repeat'),
          label: '重复',
          value: SummaryText(rule.name == tx.merchant ? rule.scheduleLabel : '${rule.scheduleLabel} · ${rule.name}'),
          onTap: () => showRecurringForm(context, existing: rule),
          trailing: _chevron(context),
        ),
      ];
    }
    // 记重了的不是真的一笔；债务的内部账户不能拿来定期进出（服务端也会拒）。
    if (tx.isDuplicate ||
        tx.source == 'recurring' ||
        ledger.account(accountId)?.isDebt == true ||
        ledger.account(toAccountId)?.isDebt == true) {
      return const [];
    }
    final repeat = _repeat;
    return [
      _section(
        key: 'repeat',
        label: '重复',
        value: SummaryText(
          repeat == null ? null : Recurring.scheduleLabelOf(repeat, Dates.isoDate(_timeOf(tx))),
          empty: '不重复',
        ),
        child: RecurringPeriodPicker(value: repeat, onChanged: (v) => setState(() => _repeat = v)),
      ),
    ];
  }

  Widget _section({
    required String key,
    required String label,
    required Widget value,
    required Widget child,
    bool flush = false,
  }) => SummarySection(
    rowKey: ValueKey('tx-section-$key'),
    label: label,
    value: value,
    expanded: _open == key,
    onToggle: () => _toggle(key),
    flush: flush,
    child: child,
  );
}

/// 顶部：当前状态 + 可改的金额。
class _Header extends StatelessWidget {
  const _Header({
    required this.tx,
    required this.amount,
    required this.type,
    required this.currency,
    required this.onChanged,
  });

  final Transaction tx;
  final TextEditingController amount;
  final String type;

  /// 现在选的账户的币（改了账户就跟着变）。
  final String currency;
  final VoidCallback onChanged;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final ledger = LedgerColors.of(context);
    return Container(
      // 手机上接着顶栏铺满一条；宽屏正文是限宽的，垫底色会比顶栏窄一截，就不垫了。
      color: widthClassOf(context) == WidthClass.compact ? ledger.surface2 : null,
      padding: const EdgeInsets.fromLTRB(
        LedgerLayout.pagePadding,
        LedgerLayout.itemGap,
        LedgerLayout.pagePadding,
        LedgerLayout.pagePadding,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Text(
                _TxDetailPageState._typeLabels[type]!,
                style: theme.textTheme.bodySmall,
              ),
              const Spacer(),
              if (tx.status != 'confirmed') TxStatusBadge(status: tx.status),
            ],
          ),
          const SizedBox(height: 4),
          TextField(
            controller: amount,
            // 通知里没写多少，点开就是来填这个的。
            autofocus: tx.isPending && tx.needsAmount,
            onChanged: (_) => onChanged(),
            keyboardType: const TextInputType.numberWithOptions(decimal: true),
            style: theme.textTheme.headlineMedium,
            decoration: InputDecoration(
              hintText: tx.needsAmount ? '通知里没写，填多少钱' : null,
              // 这笔记的是什么币就写什么符号（美元户的流水是 $）。
              prefixText: Money.symbolFor(currency),
              prefixStyle: theme.textTheme.headlineMedium,
              filled: false,
              contentPadding: EdgeInsets.zero,
              border: InputBorder.none,
              enabledBorder: InputBorder.none,
            ),
          ),
        ],
      ),
    );
  }
}

/// 机器记的账从哪来：什么时候记的、原文是什么（哪个应用在摘要行上）。
class _Provenance extends StatelessWidget {
  const _Provenance({required this.tx});

  final Transaction tx;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (tx.createdAt != null)
          Text('记于 ${Dates.dateTimeLabel(tx.createdAt!)}', style: theme.textTheme.bodySmall),
        if (tx.rawText != null && tx.rawText!.isNotEmpty) ...[
          const SizedBox(height: 8),
          Container(
            width: double.infinity,
            padding: const EdgeInsets.all(LedgerLayout.itemGap),
            decoration: BoxDecoration(
              color: LedgerColors.of(context).surface3,
              borderRadius: BorderRadius.circular(LedgerShapes.control),
            ),
            child: Text(tx.rawText!, style: theme.textTheme.bodySmall),
          ),
        ],
      ],
    );
  }
}
