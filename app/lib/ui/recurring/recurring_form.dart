import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/providers.dart';
import '../../core/dates.dart';
import '../../core/ids.dart';
import '../../core/money.dart';
import '../../data/api/api_client.dart';
import '../../data/models/models.dart';
import '../../data/repos/ledger_repo.dart';
import '../add_tx/add_tx_memory.dart';
import '../add_tx/transfer_sides.dart';
import '../assets/asset_widgets.dart' show DayButton, defaultFundId, localDate, pickAnyDay;
import '../settings/manage_widgets.dart';
import '../transactions/tx_actions.dart';
import '../widgets/widgets.dart';
import 'period_picker.dart';

/// 新建 / 编辑一条周期账单：到日子服务端自己记上，不用谁点。
///
/// 多数规则是从流水详情、记一笔或识别建议里一步建成的，这张表单主要用来改；结束日期、成员、备注收在「更多」。
Future<void> showRecurringForm(BuildContext context, {Recurring? existing}) =>
    showManageSheet<void>(context, (context) => RecurringFormSheet(existing: existing));

class RecurringFormSheet extends ConsumerStatefulWidget {
  const RecurringFormSheet({super.key, this.existing});

  final Recurring? existing;

  @override
  ConsumerState<RecurringFormSheet> createState() => _RecurringFormSheetState();
}

class _RecurringFormSheetState extends ConsumerState<RecurringFormSheet> {
  late final Recurring? _was = widget.existing;
  late final TextEditingController _name = TextEditingController(text: _was?.name ?? '');
  late final TextEditingController _amount = TextEditingController(
    text: _was == null || _was.amountCents == 0 ? '' : Money.input(_was.amountCents),
  );
  late final TextEditingController _note = TextEditingController(text: _was?.note ?? '');

  late String _type = _was?.type ?? Transaction.typeExpense;
  late bool _varies = _was?.amountVaries ?? false;
  late String _period = _was?.period ?? Recurring.month;
  late DateTime _nextOn = localDate(_was?.nextOn) ?? DateTime.now();
  late DateTime? _endOn = localDate(_was?.endOn);
  late bool _enabled = _was?.enabled ?? true;

  late String? _categoryId = _was?.categoryId;
  late String? _accountId = _was?.accountId ?? _remembered.accountId;
  late String? _toAccountId = _was?.toAccountId;
  late String? _toFundId = _was?.toFundId;
  late String? _memberId = _was?.memberId;

  /// 新建时没碰过板块就用上次记账的那个，再不然是默认板块（主数据可能晚一步才到，所以现取）。
  String? _fundPicked;
  bool _fundTouched = false;

  /// 上次记这类账时选的账户、板块。
  late final AddTxChoice _remembered = _was != null
      ? AddTxChoice.empty
      : ref.read(addTxMemoryProvider).forType(_type);

  /// 幂等键：同一张表单点两次保存只建一条。
  late final String _clientId = newClientId();

  bool _busy = false;
  String? _error;

  /// 服务端说已经有一条一样的了（409 recurring_exists）时填的是什么。原样再点一次保存 = 真有两笔，照建；改过了就重新问。
  Map<String, dynamic>? _toldSame;

  bool get _isNew => _was == null;
  bool get _isTransfer => _type == Transaction.typeTransfer;

  @override
  void dispose() {
    _name.dispose();
    _amount.dispose();
    _note.dispose();
    super.dispose();
  }

  String? _fundId(LedgerData? ledger) {
    if (_fundTouched) return _fundPicked;
    if (_was != null && _was.type == _type) return _was.fundId;
    if (_isTransfer || ledger == null) return null;
    final remembered = _remembered.fundId;
    return ledger.activeFunds.any((f) => f.id == remembered) ? remembered : defaultFundId(ledger);
  }

  /// 换收支类型：换了就要重挑类别，换回来还是原来的。改成转账、从转账改回来，账户跟着钱的方向挪，板块重来。
  void _setType(String type) => setState(() {
    final back = type == _was?.type;
    if ((type == Transaction.typeTransfer) != _isTransfer) {
      final (:from, :to) = back
          ? (from: _was?.accountId, to: _was?.toAccountId)
          : accountsFor(type, was: _type, from: _accountId, to: _toAccountId);
      _accountId = from;
      _toAccountId = to;
      _toFundId = back ? _was?.toFundId : null;
      _fundTouched = false;
    }
    _categoryId = back ? _was?.categoryId : null;
    _type = type;
    _error = null;
  });

  Future<void> _pickNext() async {
    final now = DateTime.now();
    final today = DateTime(now.year, now.month, now.day);
    final picked = await pickAnyDay(
      context,
      initial: _nextOn,
      first: _nextOn.isBefore(today) ? _nextOn : today,
      help: '下一次是哪天',
    );
    if (picked != null) setState(() => _nextOn = picked);
  }

  Future<void> _pickEnd() async {
    final picked = await pickAnyDay(context, initial: _endOn ?? _nextOn, first: _nextOn, help: '记到哪天为止');
    if (picked != null) setState(() => _endOn = picked);
  }

  Future<void> _submit(LedgerData? ledger) async {
    void fail(String message) => setState(() => _error = message);
    final name = _name.text.trim();
    if (name.isEmpty) return fail('起个名字，例如「房贷」');
    final raw = _amount.text.trim();
    // 每次不一样的可以先不填：到日子记一笔待确认，等真账单来了再替换。
    final cents = raw.isEmpty && _varies ? 0 : Money.tryParse(raw);
    if (cents == null || cents < 0 || (cents == 0 && !_varies)) return fail('金额填得不对，例如 5200');
    final fundId = _fundId(ledger);
    if (_isTransfer) {
      final problem = transferProblem(
        accountId: _accountId,
        toAccountId: _toAccountId,
        fundId: fundId,
        toFundId: _toFundId,
      );
      if (problem != null) return fail(problem);
    } else if (fundId == null) {
      return fail('请选择一个板块');
    }

    final now = <String, dynamic>{
      'name': name,
      'type': _type,
      'amountCents': cents,
      'amountVaries': _varies,
      'period': _period,
      'nextOn': Dates.isoDate(_nextOn),
      'fundId': fundId,
      'toFundId': _isTransfer ? _toFundId : null,
      'accountId': _accountId,
      'toAccountId': _isTransfer ? _toAccountId : null,
      'categoryId': _isTransfer ? null : _categoryId,
      'memberId': _memberId,
      'note': _note.text.trim(),
      'endOn': _endOn == null ? null : Dates.isoDate(_endOn!),
      'enabled': _enabled,
    };
    await _run(form: now, (messenger) async {
      final repo = ref.read(recurringRepoProvider);
      if (_was == null) {
        final rule = await repo.create(
          name: name,
          type: _type,
          amountCents: cents,
          amountVaries: _varies,
          period: _period,
          nextOn: now['nextOn'] as String,
          fundId: fundId,
          toFundId: now['toFundId'] as String?,
          accountId: _accountId,
          toAccountId: now['toAccountId'] as String?,
          categoryId: now['categoryId'] as String?,
          memberId: _memberId,
          note: now['note'] as String,
          endOn: now['endOn'] as String?,
          clientId: _clientId,
          allowSame: mapEquals(now, _toldSame),
        );
        messenger.showSnackBar(SnackBar(content: Text('以后${rule.scheduleLabel}自动记一笔')));
        return;
      }
      // 只发改过的：没动日期就不会把「下一次」重新算一遍。
      final was = {..._was.toJson(), 'note': _was.note ?? ''};
      final patch = {
        for (final MapEntry(:key, :value) in now.entries)
          if (value != was[key]) key: value,
      };
      if (patch.isNotEmpty) await repo.update(_was.id, patch);
    });
  }

  Future<void> _delete() async {
    final ok = await confirmDestructive(
      context,
      title: '删掉「${_was!.name}」？',
      message: '以后不再自动记；已经记下的流水都留着。',
      confirmLabel: '删掉',
    );
    if (!ok || !mounted) return;
    await _run((_) => ref.read(recurringRepoProvider).delete(_was.id));
  }

  /// 写成功就关掉弹层并刷新账单、首页；不成在按钮上面写原因。
  Future<void> _run(
    Future<void> Function(ScaffoldMessengerState messenger) action, {
    Map<String, dynamic>? form,
  }) async {
    final navigator = Navigator.of(context);
    final messenger = ScaffoldMessenger.of(context);
    final container = ProviderScope.containerOf(context, listen: false);
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await action(messenger);
      refreshTxViews(container);
      navigator.pop();
    } catch (error) {
      if (mounted) {
        setState(() {
          _busy = false;
          _error = describeError(error);
          if (error is ApiException && error.code == 'recurring_exists') {
            _toldSame = form;
            _error = '$_error。真是两笔就再点一次保存';
          }
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final ledger = ref.watch(ledgerProvider).valueOrNull;
    final base = ref.watch(baseCurrencyProvider);
    final currency = ledger?.account(_accountId)?.currency ?? _was?.currency ?? base;
    final categories = ledger == null
        ? const <TxCategory>[]
        : (_type == Transaction.typeIncome ? ledger.incomeCategories() : ledger.expenseCategories());

    // 归档了的也留着：正用着它的规则，下拉里得看得见。
    final accounts = <(String?, String)>[
      (null, '不走账户'),
      for (final a in ledger?.accounts ?? const <Account>[])
        if (!a.isDebt && (!a.archived || a.id == _accountId || a.id == _toAccountId)) (a.id, a.name),
    ];
    final fundId = _fundId(ledger);
    final funds = <(String?, String)>[
      if (_isTransfer) (null, '不走板块') else if (fundId == null) (null, '选一个板块'),
      for (final f in ledger?.funds ?? const <Fund>[])
        if (!f.archived || f.id == fundId || f.id == _toFundId) (f.id, f.name),
    ];

    return ManageSheet(
      title: _isNew ? '新建周期账单' : '编辑周期账单',
      busy: _busy,
      error: _error,
      onSubmit: () => _submit(ledger),
      secondaryLabel: _isNew ? null : '删除',
      onSecondary: _isNew ? null : _delete,
      children: [
        ManageField(
          label: '名称',
          child: TextField(
            key: const ValueKey('recurring-name'),
            controller: _name,
            autofocus: _isNew,
            decoration: const InputDecoration(
              hintText: '房贷、工资、话费…',
              helperText: '和账单里的商户名一致，真账单来了才认得出是同一笔',
              helperMaxLines: 2,
            ),
          ),
        ),
        ManageField(
          label: '类型',
          child: SegmentedButton<String>(
            segments: const [
              ButtonSegment(value: Transaction.typeExpense, label: Text('支出')),
              ButtonSegment(value: Transaction.typeIncome, label: Text('收入')),
              ButtonSegment(value: Transaction.typeTransfer, label: Text('转账・拨款')),
            ],
            selected: {_type},
            showSelectedIcon: false,
            style: SegmentedButton.styleFrom(minimumSize: const Size(0, 48)),
            onSelectionChanged: (values) => _setType(values.first),
          ),
        ),
        ManageField(
          label: _varies ? '大约多少' : '金额',
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              TextField(
                key: const ValueKey('recurring-amount'),
                controller: _amount,
                keyboardType: const TextInputType.numberWithOptions(decimal: true),
                decoration: InputDecoration(prefixText: '${Money.symbolFor(currency).trim()} ', hintText: '0.00'),
              ),
              SwitchListTile(
                key: const ValueKey('recurring-varies'),
                contentPadding: EdgeInsets.zero,
                value: _varies,
                onChanged: (v) => setState(() => _varies = v),
                title: const Text('每次金额不一样'),
                subtitle: _varies ? const Text('先按上次的数记成待确认，真账单来了自动换成实际的') : null,
              ),
            ],
          ),
        ),
        ManageField(
          label: '多久一次',
          child: RecurringPeriodPicker(
            value: _period,
            allowNone: false,
            onChanged: (v) => setState(() => _period = v!),
          ),
        ),
        ManageField(
          label: '下一次',
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              DayButton(key: const ValueKey('recurring-next'), day: _nextOn, onPressed: _pickNext),
              const SizedBox(height: 6),
              Text(
                '${Recurring.scheduleLabelOf(_period, Dates.isoDate(_nextOn))}自动记',
                style: theme.textTheme.bodySmall,
              ),
            ],
          ),
        ),
        if (!_isTransfer)
          ManagePicker<String>(
            key: const ValueKey('recurring-category'),
            label: '类别',
            value: _categoryId,
            options: [
              (null, '未分类'),
              for (final c in categories) (c.id, c.name),
            ],
            onChanged: (v) => setState(() => _categoryId = v),
          ),
        ManagePicker<String>(
          key: const ValueKey('recurring-fund'),
          label: _isTransfer ? '从哪个板块转出' : '板块',
          value: fundId,
          options: funds,
          onChanged: (v) => setState(() {
            _fundTouched = true;
            _fundPicked = v;
          }),
        ),
        if (_isTransfer)
          ManagePicker<String>(
            key: const ValueKey('recurring-to-fund'),
            label: '转入哪个板块',
            value: _toFundId,
            options: funds,
            onChanged: (v) => setState(() => _toFundId = v),
          ),
        ManagePicker<String>(
          key: const ValueKey('recurring-account'),
          label: _isTransfer ? '从哪个账户转出' : '账户',
          value: _accountId,
          options: accounts,
          onChanged: (v) => setState(() => _accountId = v),
        ),
        if (_isTransfer)
          ManagePicker<String>(
            key: const ValueKey('recurring-to-account'),
            label: '转入哪个账户',
            value: _toAccountId,
            options: accounts,
            onChanged: (v) => setState(() => _toAccountId = v),
          ),
        MoreSection(
          key: const ValueKey('recurring-more'),
          summary: '谁花的、记到哪天为止、备注',
          padding: EdgeInsets.zero,
          initiallyExpanded: _was?.memberId != null || _was?.endOn != null || (_was?.note ?? '').isNotEmpty,
          children: [
            ManagePicker<String>(
              label: _type == Transaction.typeIncome ? '谁的收入' : '谁花的',
              value: _memberId,
              options: [
                (null, '不指定'),
                for (final m in ledger?.activeMembers ?? const <Member>[]) (m.id, m.label),
              ],
              onChanged: (v) => setState(() => _memberId = v),
            ),
            ManageField(
              label: '记到哪天为止',
              child: Row(
                children: [
                  Expanded(
                    child: OutlinedButton.icon(
                      key: const ValueKey('recurring-end'),
                      onPressed: _pickEnd,
                      icon: const Icon(Icons.event_outlined, size: 18),
                      label: Text(_endOn == null ? '一直记下去' : Dates.dayLabel(_endOn!)),
                    ),
                  ),
                  if (_endOn != null)
                    IconButton(
                      tooltip: '不设结束日期',
                      onPressed: () => setState(() => _endOn = null),
                      icon: const Icon(Icons.close),
                    ),
                ],
              ),
            ),
            ManageField(
              label: '备注',
              child: TextField(key: const ValueKey('recurring-note'), controller: _note),
            ),
          ],
        ),
        if (!_isNew)
          SwitchListTile(
            key: const ValueKey('recurring-enabled'),
            contentPadding: EdgeInsets.zero,
            value: _enabled,
            onChanged: (v) => setState(() => _enabled = v),
            title: const Text('到日子自动记'),
            subtitle: _enabled ? null : const Text('先停着，想恢复时再打开'),
          ),
      ],
    );
  }
}
