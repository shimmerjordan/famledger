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
import '../settings/account_form.dart';
import '../transactions/tx_providers.dart';
import '../transactions/tx_tile.dart';
import '../widgets/widgets.dart';
import 'asset_providers.dart';
import 'asset_widgets.dart';
import 'record_target.dart';

/// 股票账户详情：市值（照券商 App 填）、投入（转进去的本金）、浮盈；只有三个动作 —— 更新市值、转入、转出；
/// 下面是历次市值和最近流水。股票不逐只记，整户就这一个数。
class StockAccountPage extends ConsumerStatefulWidget {
  const StockAccountPage(this.id, {super.key});

  final String id;

  @override
  ConsumerState<StockAccountPage> createState() => _StockAccountPageState();
}

class _StockAccountPageState extends ConsumerState<StockAccountPage> {
  /// 去账单页只看这个账户（账单是底部 tab，要 go）。
  void _showTransactions(Account a) {
    ref.read(txFilterProvider.notifier).state = TxFilter(accountId: a.id, limit: TxListController.pageSize);
    context.go('/transactions');
  }

  @override
  Widget build(BuildContext context) {
    final ledger = ref.watch(ledgerProvider).valueOrNull;
    if (ledger == null) {
      return Scaffold(appBar: AppBar(title: const Text('股票账户')), body: const SkeletonList(rows: 5));
    }
    final a = ledger.account(widget.id);
    if (a == null) {
      return Scaffold(appBar: AppBar(title: const Text('股票账户')), body: const InlineError(message: '这个账户已经不在了。'));
    }
    final theme = Theme.of(context);
    final overview = ref.watch(statsProvider(Dates.currentMonth())).valueOrNull;
    final now = ref.watch(assetClockProvider)();
    final m = stockAccountMetrics(a, overview?.balanceOf(a.id), now);
    final gain = m.gainCents;
    final valuedOn = m.valuedOn;

    return Scaffold(
      appBar: AppBar(
        title: Text(a.name, maxLines: 1, overflow: TextOverflow.ellipsis),
        actions: [
          IconButton(
            key: const ValueKey('stock-edit'),
            tooltip: '编辑账户',
            icon: const Icon(Icons.edit_outlined),
            onPressed: () => showAccountForm(context, account: a),
          ),
        ],
      ),
      body: RefreshIndicator(
        onRefresh: () async {
          ref.invalidate(statsProvider);
          ref.invalidate(accountTxProvider);
          await ref.read(ledgerProvider.notifier).sync();
        },
        child: LayoutBuilder(
          builder: (context, box) => ListView(
            padding: readableInsets(box.maxWidth, maxWidth: 720).copyWith(bottom: 96),
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(
                  LedgerLayout.pagePadding,
                  LedgerLayout.pagePadding,
                  LedgerLayout.pagePadding,
                  LedgerLayout.groupGap,
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Wrap(
                      spacing: 8,
                      runSpacing: 4,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: [
                        Text(
                          valuedOn == null ? '投入（还没填市值）' : '市值 · ${Dates.shortDay(valuedOn, now: now)}更新',
                          style: theme.textTheme.bodySmall,
                        ),
                        if (m.stale) const TagLabel('该更新了', tone: TagTone.warning),
                      ],
                    ),
                    const SizedBox(height: 2),
                    MultiCurrencyAmount(m.marketCents, currency: a.currency, size: MoneySize.display),
                    // 没填过市值时，上面那个数就是投入，底下说怎么让它有浮盈就够了。
                    if (gain == null) ...[
                      const SizedBox(height: 4),
                      Text('照券商 App 填一个市值，浮盈就有了', style: theme.textTheme.bodySmall),
                    ] else ...[
                      const SizedBox(height: LedgerLayout.itemGap),
                      Row(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Expanded(
                            child: LabeledCell('投入', MultiCurrencyAmount(m.investedCents, currency: a.currency)),
                          ),
                          Expanded(
                            child: LabeledCell(
                              '浮盈',
                              // 金额和收益率放不下一行（窄屏、右栏）就折到下一行，别溢出。
                              Wrap(
                                spacing: 4,
                                crossAxisAlignment: WrapCrossAlignment.center,
                                children: [
                                  MultiCurrencyAmount(gain, currency: a.currency, signed: true),
                                  if (m.gainRate != null) _Rate(m.gainRate!),
                                ],
                              ),
                            ),
                          ),
                        ],
                      ),
                    ],
                  ],
                ),
              ),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: LedgerLayout.pagePadding),
                child: Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    FilledButton.tonal(
                      key: const ValueKey('stock-set-value'),
                      onPressed: () => showStockValueSheet(context, a),
                      child: const Text('更新市值'),
                    ),
                    OutlinedButton(
                      key: const ValueKey('stock-transfer-in'),
                      onPressed: () => showStockTransferSheet(context, a, into: true),
                      child: const Text('转入'),
                    ),
                    OutlinedButton(
                      key: const ValueKey('stock-transfer-out'),
                      onPressed: () => showStockTransferSheet(context, a, into: false),
                      child: const Text('转出'),
                    ),
                  ],
                ),
              ),
              // 只填过一次的，上面已经写着了。
              if (a.valueLog.length > 1) ...[
                const SizedBox(height: LedgerLayout.groupGap),
                const SectionHeader('历次市值'),
                _ValueLog(account: a, now: now),
              ],
              const SizedBox(height: LedgerLayout.groupGap),
              _Recent(account: a, ledger: ledger, onAll: () => _showTransactions(a)),
            ],
          ),
        ),
      ),
    );
  }
}

/// 收益率：正数用收入色带 +，负数只带 −（同金额，不靠红绿）。
class _Rate extends StatelessWidget {
  const _Rate(this.rate);

  final double rate;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final text = formatRate(rate);
    return Text(
      text,
      style: theme.textTheme.bodySmall?.copyWith(
        color: rate > 0 && text != '0.00%' ? LedgerColors.of(context).income : theme.colorScheme.onSurfaceVariant,
        fontFeatures: const [FontFeature.tabularFigures()],
      ),
    );
  }
}

/// 历次市值，新的在前；每行带和上一次的差。
class _ValueLog extends StatelessWidget {
  const _ValueLog({required this.account, required this.now});

  final Account account;
  final DateTime now;

  String _dayText(String on) {
    final day = localDate(on);
    return day == null ? on : Dates.shortDay(day, now: now);
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final log = account.valueLog;
    return Column(
      children: [
        for (var i = log.length - 1; i >= 0; i--)
          ListTile(
            key: ValueKey('stock-value-${log[i].on}'),
            contentPadding: const EdgeInsets.symmetric(horizontal: LedgerLayout.pagePadding),
            leading: const AssetAvatar(Icons.show_chart),
            title: MultiCurrencyAmount(log[i].valueCents, currency: account.currency),
            subtitle: Text(_dayText(log[i].on), style: theme.textTheme.bodySmall),
            trailing: i == 0
                ? null
                : MultiCurrencyAmount(
                    log[i].valueCents - log[i - 1].valueCents,
                    currency: account.currency,
                    signed: true,
                    size: MoneySize.small,
                  ),
          ),
      ],
    );
  }
}

/// 最近的转入转出；一笔都没有时不给「全部」，点过去也是空的。
class _Recent extends ConsumerWidget {
  const _Recent({required this.account, required this.ledger, required this.onAll});

  final Account account;
  final LedgerData ledger;
  final VoidCallback onAll;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final items = ref.watch(accountTxProvider(account.id)).valueOrNull;
    final some = items != null && items.isNotEmpty;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        SectionHeader('最近流水', actionLabel: some ? '全部' : null, onAction: some ? onAll : null),
        if (items == null)
          const SkeletonList(rows: 2)
        else if (items.isEmpty)
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: LedgerLayout.pagePadding),
            child: Text('还没有转入转出', style: Theme.of(context).textTheme.bodySmall),
          )
        else
          for (final tx in items)
            TxTile(
              tx: tx,
              ledger: ledger,
              dated: true,
              aboutId: account.id,
              onTap: () => context.push('/transactions/${tx.id}'),
            ),
      ],
    );
  }
}

/// 更新市值：现在值多少、哪天的数 → `PATCH /accounts/:id {valueCents, valueOn}`。成功返回 true。
Future<bool?> showStockValueSheet(BuildContext context, Account account) => showModalBottomSheet<bool>(
  useRootNavigator: true,
  context: context,
  isScrollControlled: true,
  builder: (context) => _ValueSheet(account: account),
);

class _ValueSheet extends ConsumerStatefulWidget {
  const _ValueSheet({required this.account});

  final Account account;

  @override
  ConsumerState<_ValueSheet> createState() => _ValueSheetState();
}

class _ValueSheetState extends ConsumerState<_ValueSheet> {
  late final TextEditingController _amount = TextEditingController(
    text: widget.account.valueCents == null ? '' : Money.input(widget.account.valueCents!),
  );
  late DateTime _day = _today();
  bool _busy = false;
  String? _error;

  DateTime _today() {
    final now = ref.read(assetClockProvider)();
    return DateTime(now.year, now.month, now.day);
  }

  @override
  void dispose() {
    _amount.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    final cents = parseMoneyField(_amount.text);
    if (cents == null || cents < 0) {
      setState(() => _error = '填一下现在的总市值，例如 52000');
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await ref.read(ledgerRepoProvider).updateAccount(widget.account.id, {
        'valueCents': cents,
        'valueOn': Dates.isoDate(_day),
      });
      refreshNetWorth(ref);
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('市值更新为 ${Money.format(cents, currency: widget.account.currency)}')),
      );
      Navigator.of(context).pop(true);
    } catch (error) {
      if (!mounted) return;
      setState(() => _error = describeError(error));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) => SafeArea(
    child: Padding(
      padding: EdgeInsets.only(bottom: MediaQuery.viewInsetsOf(context).bottom),
      child: SingleChildScrollView(
        padding: const EdgeInsets.only(bottom: LedgerLayout.pagePadding),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            SectionHeader('更新市值 · ${widget.account.name}'),
            PickerField(
              label: '现在值多少',
              topGap: 0,
              trailing: Text('照券商 App 上的总市值', style: Theme.of(context).textTheme.bodySmall),
              child: TextField(
                key: const ValueKey('stock-value-amount'),
                controller: _amount,
                autofocus: true,
                keyboardType: const TextInputType.numberWithOptions(decimal: true),
                decoration: InputDecoration(prefixText: '${Money.symbolFor(widget.account.currency).trim()} ', hintText: '52000'),
              ),
            ),
            PickerField(
              label: '哪天的数',
              child: DayButton(
                key: const ValueKey('stock-value-day'),
                day: _day,
                onPressed: () async {
                  final picked = await pickPastDay(context, initial: _day, help: '市值是哪天的');
                  if (picked != null) setState(() => _day = picked);
                },
              ),
            ),
            FormSubmit(key: const ValueKey('stock-value-submit'), label: '更新', busy: _busy, error: _error, onPressed: _submit),
          ],
        ),
      ),
    ),
  );
}

/// 转入（[into] 为真：别的账户 → 这个股票账户）/ 转出：记一笔普通转账。成功返回 true。
Future<bool?> showStockTransferSheet(BuildContext context, Account account, {required bool into}) =>
    showModalBottomSheet<bool>(
      useRootNavigator: true,
      context: context,
      isScrollControlled: true,
      builder: (context) => _TransferSheet(account: account, into: into),
    );

class _TransferSheet extends ConsumerStatefulWidget {
  const _TransferSheet({required this.account, required this.into});

  final Account account;
  final bool into;

  @override
  ConsumerState<_TransferSheet> createState() => _TransferSheetState();
}

class _TransferSheetState extends ConsumerState<_TransferSheet> {
  final TextEditingController _amount = TextEditingController();
  final TextEditingController _note = TextEditingController();
  late DateTime _day = _today();
  final GuessedChoice _counter = GuessedChoice();
  bool _busy = false;
  String? _error;

  /// 幂等键：弹层开着期间的每次重试都沿用它，回应丢了再点也只记一笔。
  final String _clientId = newClientId();

  DateTime _today() {
    final now = ref.read(assetClockProvider)();
    return DateTime(now.year, now.month, now.day);
  }

  @override
  void dispose() {
    _amount.dispose();
    _note.dispose();
    super.dispose();
  }

  /// 钱从哪来 / 回哪去，先照上次转账用的那个；没有就照上次支出（转入）、收入（转出）的。
  String? _counterIn(List<Account> accounts, AddTxMemory memory) {
    final ids = [for (final a in accounts) a.id];
    final guesses = [
      memory.forType(Transaction.typeTransfer).accountId,
      memory.forType(widget.into ? Transaction.typeExpense : Transaction.typeIncome).accountId,
    ];
    return _counter.resolve(ids, guess: guesses.where(ids.contains).firstOrNull);
  }

  Future<void> _submit(List<Account> accounts, String? counter) async {
    final cents = parseMoneyField(_amount.text);
    if (cents == null || cents <= 0) {
      setState(() => _error = '多少钱？例如 10000');
      return;
    }
    if (counter == null) {
      setState(() => _error = widget.into ? '钱从哪个账户转进来？' : '转到哪个账户？');
      return;
    }
    final a = widget.account;
    final counterName = accounts.where((x) => x.id == counter).firstOrNull?.name ?? '账户';
    final memory = ref.read(addTxMemoryProvider.notifier);
    // 今天的记成现在，补记的只知道是哪天，按中午算。
    final now = ref.read(assetClockProvider)();
    final at = DateUtils.isSameDay(_day, now) ? now : DateTime(_day.year, _day.month, _day.day, 12);
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await ref.read(transactionsRepoProvider).create(
        TransactionDraft(
          clientId: _clientId,
          type: Transaction.typeTransfer,
          amountCents: cents,
          occurredAt: at,
          currency: a.currency,
          accountId: widget.into ? counter : a.id,
          toAccountId: widget.into ? a.id : counter,
          accountGuessed: widget.into && _counter.guessed(counter),
          toAccountGuessed: !widget.into && _counter.guessed(counter),
          merchant: widget.into ? '转入 ${a.name}' : '转出到 $counterName',
          note: _note.text.trim().isEmpty ? null : _note.text.trim(),
        ),
      );
      refreshMoneyViews(ref);
      refreshNetWorth(ref);
      if (widget.into) unawaited(memory.remember(Transaction.typeTransfer, accountId: counter));
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('已记一笔转账：${widget.into ? '转入' : '转出'} ${Money.format(cents, currency: a.currency)}')),
      );
      Navigator.of(context).pop(true);
    } catch (error) {
      if (!mounted) return;
      setState(() => _error = describeWriteError(error));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final a = widget.account;
    final theme = Theme.of(context);
    final accounts = [
      for (final x in ref.watch(ledgerProvider).valueOrNull?.activeAccounts ?? const <Account>[])
        if (x.id != a.id && x.currency.toUpperCase() == a.currency.toUpperCase()) x,
    ];
    final counter = _counterIn(accounts, ref.watch(addTxMemoryProvider));
    return SafeArea(
      child: Padding(
        padding: EdgeInsets.only(bottom: MediaQuery.viewInsetsOf(context).bottom),
        child: SingleChildScrollView(
          padding: const EdgeInsets.only(bottom: LedgerLayout.pagePadding),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              SectionHeader('${widget.into ? '转入' : '转出'} · ${a.name}'),
              PickerField(
                label: '多少',
                topGap: 0,
                trailing: Text('记成转账，不算支出', style: theme.textTheme.bodySmall),
                child: TextField(
                  key: const ValueKey('stock-transfer-amount'),
                  controller: _amount,
                  autofocus: true,
                  keyboardType: const TextInputType.numberWithOptions(decimal: true),
                  decoration: InputDecoration(prefixText: '${Money.symbolFor(a.currency).trim()} ', hintText: '10000'),
                ),
              ),
              PickerField(
                label: '哪天',
                child: DayButton(
                  key: const ValueKey('stock-transfer-day'),
                  day: _day,
                  onPressed: () async {
                    final picked = await pickPastDay(context, initial: _day, help: '哪天转的');
                    if (picked != null) setState(() => _day = picked);
                  },
                ),
              ),
              const SizedBox(height: LedgerLayout.itemGap),
              AccountSection(
                keyPrefix: 'stock-transfer-account',
                label: widget.into ? '转出账户' : '收款账户',
                accounts: accounts,
                selectedId: counter,
                emptyHint: '没有别的${currencyName(a.currency)}账户',
                onSelected: (id) => setState(() => _counter.pick(id)),
              ),
              PickerField(
                label: '备注（选填）',
                child: TextField(
                  key: const ValueKey('stock-transfer-note'),
                  controller: _note,
                  decoration: const InputDecoration(hintText: '例如「追加投入」「卖股提现」'),
                ),
              ),
              FormSubmit(
                key: const ValueKey('stock-transfer-submit'),
                label: widget.into ? '转入' : '转出',
                busy: _busy,
                error: _error,
                onPressed: () => _submit(accounts, counter),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
