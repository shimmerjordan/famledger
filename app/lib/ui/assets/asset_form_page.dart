import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../app/providers.dart';
import '../../app/theme.dart';
import '../../core/dates.dart';
import '../../core/ids.dart';
import '../../core/money.dart';
import '../../data/models/asset_category_guess.dart';
import '../../data/models/models.dart';
import '../../data/repos/assets_repo.dart';
import '../../data/repos/ledger_repo.dart';
import '../add_tx/add_tx_memory.dart';
import '../add_tx/picker_field.dart';
import '../widgets/widgets.dart';
import 'asset_providers.dart';
import 'asset_widgets.dart';
import 'record_target.dart';
import 'valuation_fields.dart';

/// 新建 / 编辑物品。新建时默认「同时记一笔支出」：买东西本来就是一笔账。
///
/// 填名字和买价就能存：分类按名字猜，支出记到哪按分类和上次的选择给好。
/// 估值、打算用多久、备注收着：大多数东西跟随类别自动折旧就够了。
class AssetFormPage extends ConsumerStatefulWidget {
  const AssetFormPage({super.key, this.id});

  /// null = 新建。
  final String? id;

  @override
  ConsumerState<AssetFormPage> createState() => _AssetFormPageState();
}

class _AssetFormPageState extends ConsumerState<AssetFormPage> {
  static const Map<int, String> _presets = {
    365: '1 年',
    730: '2 年',
    1095: '3 年',
    1825: '5 年',
  };

  final TextEditingController _name = TextEditingController();
  final TextEditingController _price = TextEditingController();
  final TextEditingController _expected = TextEditingController();
  final TextEditingController _note = TextEditingController();
  final ValuationEditor _valuation = ValuationEditor();

  /// 已退役 / 卖出的：结束日期、卖出价（编辑时才有）。
  DateTime? _endedOn;
  final TextEditingController _sale = TextEditingController();

  String _category = 'digital';

  /// 亲手点过分类，就不再跟着名字猜。
  bool _categoryTouched = false;

  /// 买价是什么币（美元买的就记美元，估值也按美元算）；新建默认家庭基准币。
  late String _currency = ref.read(baseCurrencyProvider);

  /// 默认「今天」取 [assetClockProvider]，和估值用的是同一个时钟（测试里是固定的那天）。
  late DateTime _purchasedOn = ref.read(assetClockProvider)();
  final RecordSwitch _recordSwitch = RecordSwitch();
  final RecordTarget _target = RecordTarget();
  bool _bound = false;
  bool _busy = false;
  String? _error;

  /// 幂等键：这张表单的每次重试都沿用它，回应丢了再点保存也只记一件、一笔支出。
  final String _clientId = newClientId();

  bool get _editing => widget.id != null;
  bool get _record => _recordSwitch.on(_purchasedOn, ref.read(assetClockProvider)());

  @override
  void dispose() {
    _name.dispose();
    _price.dispose();
    _expected.dispose();
    _note.dispose();
    _valuation.dispose();
    _sale.dispose();
    super.dispose();
  }

  void _bind(Asset asset) {
    if (_bound) return;
    _bound = true;
    _name.text = asset.name;
    _price.text = Money.plain(asset.priceCents).replaceAll(',', '');
    _expected.text = asset.expectedDays?.toString() ?? '';
    _note.text = asset.note ?? '';
    _category = Asset.categories.contains(asset.category) ? asset.category : 'other';
    _currency = asset.currency;
    _purchasedOn = localDate(asset.purchasedOn) ?? ref.read(assetClockProvider)();
    _valuation.bind(asset);
    _endedOn = localDate(asset.endedOn);
    _sale.text = asset.saleCents == null ? '' : Money.input(asset.saleCents!);
  }

  /// 买价填对了才预估「现在约多少」。
  int? get _pricePreview {
    final cents = parseMoneyField(_price.text);
    return cents == null || cents < 0 ? null : cents;
  }

  int? get _expectedPreview {
    final days = int.tryParse(_expected.text.trim());
    return days == null || days < 1 ? null : days;
  }

  Future<void> _pickDate() async {
    final picked = await pickPastDay(
      context,
      initial: _purchasedOn,
      help: '哪天买的',
    );
    if (picked != null) setState(() => _purchasedOn = picked);
  }

  void _onName(String name) {
    if (_editing || _categoryTouched) return;
    final guess = guessAssetCategory(name);
    if (guess != null && guess != _category) setState(() => _category = guess);
  }

  AssetRecord _recordTo(LedgerData ledger, AddTxMemory memory) => _target.resolve(
    ledger,
    income: false,
    currency: _currency,
    guess: AddTxChoice(
      accountId: memory.forType(Transaction.typeExpense).accountId,
      categoryId: _expenseCategoryFor(ledger, _category),
    ),
  );

  Future<void> _save(LedgerData ledger) async {
    final name = _name.text.trim();
    if (name.isEmpty) {
      setState(() => _error = '给它起个名字');
      return;
    }
    final price = parseMoneyField(_price.text);
    if (price == null || price < 0) {
      setState(() => _error = '买价填得不对，例如 5999');
      return;
    }
    int? expected;
    final rawExpected = _expected.text.trim();
    if (rawExpected.isNotEmpty) {
      expected = int.tryParse(rawExpected);
      if (expected == null || expected < 1 || expected > 36500) {
        setState(() => _error = '打算用多少天填个整数，例如 1095');
        return;
      }
    }
    final valuation = _valuation.read(
      category: _category,
      purchasedOn: _purchasedOn,
      today: ref.read(assetClockProvider)(),
    );
    if (valuation.error != null) {
      setState(() => _error = valuation.error);
      return;
    }

    final existing = _editing ? ledger.asset(widget.id) : null;
    String? endedOn;
    int? sale;
    if (existing != null && existing.isEnded && _endedOn != null) {
      if (_endedOn!.isBefore(_purchasedOn)) {
        setState(() => _error = '结束日期不能早于买入日期');
        return;
      }
      final iso = Dates.isoDate(_endedOn!);
      if (iso != existing.endedOn) endedOn = iso;
      if (existing.status == Asset.statusSold && _sale.text.trim().isNotEmpty) {
        sale = parseMoneyField(_sale.text);
        if (sale == null || sale < 0) {
          setState(() => _error = '卖出价填得不对，例如 2000');
          return;
        }
        if (sale == existing.saleCents) sale = null;
      }
    }

    var booked = '也记了一笔支出';
    setState(() {
      _busy = true;
      _error = null;
    });
    final repo = ref.read(assetsRepoProvider);
    final day = Dates.isoDate(_purchasedOn);
    final note = _note.text.trim();
    try {
      if (_editing) {
        await repo.edit(
          widget.id!,
          name: name,
          category: _category,
          priceCents: price,
          purchasedOn: day,
          expectedDays: expected,
          note: note,
          valuation: valuation.input,
          currency: _currency == ledger.asset(widget.id)?.currency ? null : _currency,
          endedOn: endedOn,
          saleCents: sale,
        );
        if (endedOn != null || sale != null) refreshNetWorth(ref);
      } else {
        final made = await repo.create(
          name: name,
          category: _category,
          priceCents: price,
          purchasedOn: day,
          expectedDays: expected,
          note: note,
          valuation: valuation.input,
          currency: _currency == ref.read(baseCurrencyProvider) ? null : _currency,
          record: _record && price > 0 ? _recordTo(ledger, ref.read(addTxMemoryProvider)) : null,
          clientId: _clientId,
        );
        if (made.alreadyRecorded) booked = alreadyOnBooks;
        if (_record && price > 0) refreshMoneyViews(ref);
      }
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            _editing ? '已保存' : (_record && price > 0 ? '记好了，$booked' : '记好了'),
          ),
        ),
      );
      if (context.canPop()) {
        context.pop();
      } else {
        context.go('/assets?tab=items');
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
    final asset = _editing ? ledger?.asset(widget.id) : null;
    if (asset != null) _bind(asset);
    final title = _editing ? '编辑物品' : '记一件物品';

    if (ledger == null) {
      return Scaffold(
        appBar: AppBar(title: Text(title)),
        body: const SkeletonList(rows: 5),
      );
    }
    if (_editing && asset == null) {
      return Scaffold(
        appBar: AppBar(title: Text(title)),
        body: const InlineError(message: '这件物品已经不在了。'),
      );
    }

    return Scaffold(
      appBar: AppBar(title: Text(title)),
      // 宽屏两列：左边是「这是什么、花了多少」，右边是「同时记一笔」、估值和不常填的。
      body: FormColumns(
        main: [
            PickerField(
              label: '名称',
              topGap: LedgerLayout.pagePadding,
              child: TextField(
                key: const ValueKey('asset-name'),
                controller: _name,
                textInputAction: TextInputAction.next,
                onChanged: _onName,
                decoration: const InputDecoration(hintText: '例如「iPhone 16」「洗衣机」'),
              ),
            ),
            PickerField(
              label: '分类',
              child: Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  for (final c in Asset.categories)
                    ChoiceChip(
                      key: ValueKey('asset-category-$c'),
                      selected: _category == c,
                      onSelected: (_) => setState(() {
                        _category = c;
                        _categoryTouched = true;
                      }),
                      label: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(assetCategoryIcon(c), size: 16),
                          const SizedBox(width: 6),
                          Text(Asset.categoryLabels[c]!),
                        ],
                      ),
                    ),
                ],
              ),
            ),
            PickerField(
              label: '买价',
              child: Row(
                children: [
                  Expanded(
                    child: TextField(
                      key: const ValueKey('asset-price'),
                      controller: _price,
                      keyboardType: const TextInputType.numberWithOptions(decimal: true),
                      onChanged: (_) => setState(() {}),
                      decoration: InputDecoration(prefixText: '${Money.symbolFor(_currency).trim()} ', hintText: '5999'),
                    ),
                  ),
                  const SizedBox(width: 12),
                  // 海外买的按当地币记。
                  CurrencyDropdown(
                    key: const ValueKey('asset-currency'),
                    value: _currency,
                    keyPrefix: 'asset-currency',
                    onChanged: (c) => setState(() => _currency = c),
                  ),
                ],
              ),
            ),
            PickerField(
              label: '哪天买的',
              child: DayButton(day: _purchasedOn, onPressed: _pickDate),
            ),
          if (asset != null && asset.isEnded) ...[
            PickerField(
              label: asset.status == Asset.statusSold ? '哪天卖的' : '哪天退役的',
              child: Align(
                alignment: Alignment.centerLeft,
                child: DayButton(
                  key: const ValueKey('asset-ended-on'),
                  day: _endedOn ?? ref.read(assetClockProvider)(),
                  onPressed: () async {
                    final picked = await pickPastDay(
                      context,
                      initial: _endedOn ?? ref.read(assetClockProvider)(),
                      first: _purchasedOn,
                      help: asset.status == Asset.statusSold ? '哪天卖的' : '哪天退役的',
                    );
                    if (picked != null) setState(() => _endedOn = picked);
                  },
                ),
              ),
            ),
            if (asset.status == Asset.statusSold)
              PickerField(
                label: '卖了多少',
                trailing: asset.saleTransactionId == null
                    ? null
                    : Text('卖出时记的那笔收入在账单里另外改', style: theme.textTheme.bodySmall),
                child: TextField(
                  key: const ValueKey('asset-sale'),
                  controller: _sale,
                  keyboardType: const TextInputType.numberWithOptions(decimal: true),
                  decoration: InputDecoration(prefixText: '${Money.symbolFor(_currency).trim()} '),
                ),
              ),
          ],
        ],
        side: [
            if (!_editing) ...[
              const SizedBox(height: LedgerLayout.itemGap),
              SwitchListTile(
                key: const ValueKey('asset-record'),
                value: _record,
                onChanged: (v) => setState(() => _recordSwitch.pick(v)),
                title: const Text('同时记一笔支出'),
                subtitle: _pricePreview == 0
                    ? const Text('买价是 0，不用记账')
                    : _recordSwitch.offByAge(_purchasedOn, ref.read(assetClockProvider)())
                    ? const Text(longPastHint)
                    : null,
              ),
              if (_record && _pricePreview != 0)
                RecordTargetFields(
                  ledger: ledger,
                  income: false,
                  currency: _currency,
                  target: _target,
                  value: _recordTo(ledger, ref.watch(addTxMemoryProvider)),
                  onChanged: () => setState(_recordSwitch.want),
                ),
            ],
            ValuationFields(
              editor: _valuation,
              category: _category,
              priceCents: _pricePreview,
              purchasedOn: _purchasedOn,
              expectedDays: _expectedPreview,
              now: ref.watch(assetClockProvider)(),
              status: asset?.status ?? Asset.statusInUse,
              netWorthSwitchOn:
                  ref.watch(settingsProvider).valueOrNull?.assets.netWorthIncludesPhysical ?? true,
              initiallyExpanded: _editing && _valuation.customized,
            ),
            MoreSection(
              key: const ValueKey('asset-more'),
              summary: '打算用多久、备注',
              initiallyExpanded:
                  formIsTwoColumn(context) || _expected.text.isNotEmpty || _note.text.isNotEmpty,
              children: [
                PickerField(
                  label: '打算用多久',
                  topGap: LedgerLayout.itemGap,
                  trailing: Text('算目标日均用', style: theme.textTheme.bodySmall),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      TextField(
                        key: const ValueKey('asset-expected'),
                        controller: _expected,
                        keyboardType: TextInputType.number,
                        onChanged: (_) => setState(() {}),
                        decoration: const InputDecoration(
                          hintText: '1095',
                          suffixText: '天',
                        ),
                      ),
                      const SizedBox(height: 8),
                      Wrap(
                        spacing: 8,
                        runSpacing: 8,
                        children: [
                          for (final entry in _presets.entries)
                            ChoiceChip(
                              selected: _expected.text.trim() == '${entry.key}',
                              onSelected: (_) => setState(
                                () => _expected.text = '${entry.key}',
                              ),
                              label: Text(entry.value),
                            ),
                        ],
                      ),
                      // 匀速折旧的年限也用这个天数（spec §2），填的时候就得知道它会动估值。
                      ListenableBuilder(
                        listenable: _valuation,
                        builder: (context, _) =>
                            _valuation.effectiveMethod(_category) == Asset.methodStraight
                            ? Padding(
                                padding: const EdgeInsets.only(top: 8),
                                child: Text(
                                  '这件按匀速折旧估值，折旧年限也按这个天数算；'
                                  '不填按类别默认 ${categoryValuation(_category).years} 年',
                                  key: const ValueKey('asset-expected-life-hint'),
                                  style: theme.textTheme.bodySmall,
                                ),
                              )
                            : const SizedBox.shrink(),
                      ),
                    ],
                  ),
                ),
                PickerField(
                  label: '备注',
                  child: TextField(
                    key: const ValueKey('asset-note'),
                    controller: _note,
                    maxLines: 2,
                    decoration: const InputDecoration(hintText: '在哪买的、保修到哪天'),
                  ),
                ),
              ],
            ),
        ],
        bottom: [
            const SizedBox(height: LedgerLayout.itemGap),
            FormSubmit(
              label: _editing ? '保存' : '记好了',
              busy: _busy,
              error: _error,
              onPressed: () => _save(ledger),
            ),
        ],
      ),
    );
  }
}

/// 买这类东西算哪个支出类别：按种子类别的名字找，改过名的就不猜。
String? _expenseCategoryFor(LedgerData ledger, String category) {
  final name = switch (category) {
    'appliance' || 'furniture' => '居家',
    'vehicle' => '交通',
    _ => '购物',
  };
  return ledger.expenseCategories().where((c) => c.name == name).firstOrNull?.id;
}
