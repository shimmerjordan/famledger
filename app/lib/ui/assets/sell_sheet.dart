import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/providers.dart';
import '../../app/theme.dart';
import '../../core/dates.dart';
import '../../core/ids.dart';
import '../../core/money.dart';
import '../../data/models/models.dart';
import '../../data/repos/assets_repo.dart';
import '../../data/repos/ledger_repo.dart';
import '../add_tx/add_tx_memory.dart';
import '../add_tx/picker_field.dart';
import '../widgets/widgets.dart';
import 'asset_providers.dart';
import 'asset_widgets.dart';
import 'record_target.dart';

/// 卖出一件物品：卖出价、日期，默认同时记一笔收入。成功返回 true。
Future<bool?> showSellSheet(BuildContext context, Asset asset) =>
    showModalBottomSheet<bool>(
      useRootNavigator: true,
      context: context,
      isScrollControlled: true,
      builder: (context) => SellSheet(asset: asset),
    );

class SellSheet extends ConsumerStatefulWidget {
  const SellSheet({super.key, required this.asset});

  final Asset asset;

  @override
  ConsumerState<SellSheet> createState() => _SellSheetState();
}

class _SellSheetState extends ConsumerState<SellSheet> {
  final TextEditingController _price = TextEditingController();
  late DateTime _day = _today();
  final RecordSwitch _recordSwitch = RecordSwitch();
  bool get _record => _recordSwitch.on(_day, _today());
  final RecordTarget _target = RecordTarget();
  bool _busy = false;
  String? _error;

  /// 幂等键：弹层开着期间的每次重试都沿用它，回应丢了再点也只记一笔收入。
  final String _clientId = newClientId();

  DateTime _today() {
    final now = ref.read(assetClockProvider)();
    return DateTime(now.year, now.month, now.day);
  }

  @override
  void dispose() {
    _price.dispose();
    super.dispose();
  }

  Future<void> _pickDay() async {
    final picked = await pickPastDay(
      context,
      initial: _day,
      first: localDate(widget.asset.purchasedOn),
      help: '哪天卖的',
    );
    if (picked != null) setState(() => _day = picked);
  }

  AssetRecord _recordTo(LedgerData ledger, AddTxMemory memory) => _target.resolve(
    ledger,
    income: true,
    currency: widget.asset.currency,
    guess: AddTxChoice(accountId: memory.forType(Transaction.typeIncome).accountId),
  );

  Future<void> _submit() async {
    final price = parseMoneyField(_price.text);
    if (price == null || price < 0) {
      setState(() => _error = '卖了多少钱？送人了就填 0');
      return;
    }
    final ledger = ref.read(ledgerProvider).valueOrNull;
    final withIncome = _record && price > 0;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final sold = await ref.read(assetsRepoProvider).sell(
        widget.asset.id,
        saleCents: price,
        endedOn: Dates.isoDate(_day),
        record: withIncome ? _recordTo(ledger ?? const LedgerData(), ref.read(addTxMemoryProvider)) : null,
        clientId: _clientId,
      );
      if (withIncome) refreshMoneyViews(ref);
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            !withIncome
                ? '已卖出'
                : sold.alreadyRecorded
                ? '已卖出，$alreadyOnBooks'
                : '已卖出，记了一笔 ${Money.format(price, currency: widget.asset.currency)} 的收入',
          ),
        ),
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
    final ledger = ref.watch(ledgerProvider).valueOrNull;
    final price = parseMoneyField(_price.text);
    return SafeArea(
      child: Padding(
        padding: EdgeInsets.only(bottom: MediaQuery.viewInsetsOf(context).bottom),
        child: SingleChildScrollView(
          padding: const EdgeInsets.only(bottom: LedgerLayout.pagePadding),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              SectionHeader('卖出「${widget.asset.name}」'),
              PickerField(
                label: '卖了多少',
                topGap: 0,
                child: TextField(
                  key: const ValueKey('sell-price'),
                  controller: _price,
                  autofocus: true,
                  keyboardType: const TextInputType.numberWithOptions(decimal: true),
                  onChanged: (_) => setState(() {}),
                  decoration: InputDecoration(prefixText: '${Money.symbolFor(widget.asset.currency).trim()} ', hintText: '800'),
                ),
              ),
              PickerField(
                label: '哪天卖的',
                child: DayButton(day: _day, onPressed: _pickDay),
              ),
              const SizedBox(height: LedgerLayout.itemGap),
              SwitchListTile(
                key: const ValueKey('sell-record'),
                value: _record,
                onChanged: (v) => setState(() => _recordSwitch.pick(v)),
                title: const Text('同时记一笔收入'),
                subtitle: price == 0
                    ? const Text('卖出价是 0，不用记账')
                    : _recordSwitch.offByAge(_day, _today())
                    ? const Text(longPastHint)
                    : null,
              ),
              if (_record && price != 0 && ledger != null)
                RecordTargetFields(
                  ledger: ledger,
                  income: true,
                  currency: widget.asset.currency,
                  target: _target,
                  value: _recordTo(ledger, ref.watch(addTxMemoryProvider)),
                  onChanged: () => setState(_recordSwitch.want),
                ),
              FormSubmit(
                label: '卖出',
                busy: _busy,
                error: _error,
                onPressed: _submit,
              ),
            ],
          ),
        ),
      ),
    );
  }
}
