import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../app/providers.dart';
import '../../capture/source_profiles.dart';
import '../../core/colors.dart';
import '../../core/dates.dart';
import '../../core/money.dart';
import '../../data/models/models.dart';
import '../assets/asset_widgets.dart' show DayButton, localDate, pickPastDay;
import '../transactions/tx_providers.dart';
import '../widgets/widgets.dart';
import 'manage_widgets.dart';

/// 新建/编辑账户。问的都是「现在余额」：照实填一次，以前的账再补进来也不会动它（差额进初始余额，不多记流水）。
/// 编辑时还能看这个账户的流水、删掉没流水的账户。
/// 股票账户（kind = stock）多一栏「当前市值」：照券商 App 填，浮盈 = 市值 − 投入。
/// [initialKind] 给新建时预选的类型（理财段的「新建股票账户」）。
Future<void> showAccountForm(BuildContext context, {Account? account, String? initialKind}) =>
    showManageSheet<void>(
      context,
      (context) => AccountFormSheet(account: account, initialKind: initialKind),
    );

class AccountFormSheet extends ConsumerStatefulWidget {
  const AccountFormSheet({super.key, this.account, this.initialKind});

  final Account? account;

  /// 新建时预选的类型。
  final String? initialKind;

  @override
  ConsumerState<AccountFormSheet> createState() => _AccountFormSheetState();
}

class _AccountFormSheetState extends ConsumerState<AccountFormSheet> {
  late final TextEditingController _name = TextEditingController(
    text: widget.account?.name ?? '',
  );
  late final TextEditingController _balance = TextEditingController(
    text: widget.account == null
        ? ''
        : Money.plain(widget.account!.initialBalanceCents),
  );
  late final TextEditingController _tails = TextEditingController(
    text: _hintText('cardTails'),
  );
  late final TextEditingController _packages = TextEditingController(
    text: _hintText('packages', except: _ownApp?.packages ?? const {}),
  );
  late final TextEditingController _keywords = TextEditingController(
    text: _hintText('keywords'),
  );

  late String _kind = widget.account?.kind ?? widget.initialKind ?? 'bank';

  /// 支付宝、微信账户各有一个「自己的」应用，别的类型没有。
  SourceProfile? get _ownApp => switch (_kind) {
    'alipay' => SourceProfile.alipay,
    'wechat' => SourceProfile.wechat,
    _ => null,
  };

  /// 它自己那个应用的通知算不算这个账户：新建默认算，已有的照原来的来（悄悄打开会让余额自己变）。
  late bool _takesOwnApp = _isNew || _hints('packages').any((p) => _ownApp?.packages.contains(p) ?? false);

  /// 银行卡、信用卡：尾号是认卡的唯一依据，直接摆在外面。
  bool get _isCard => _kind == 'bank' || _kind == 'credit';

  /// 股票账户的「当前市值」：照券商 App 填；留空 = 不填（按投入算）。
  late final TextEditingController _value = TextEditingController(
    text: widget.account?.valueCents == null ? '' : Money.input(widget.account!.valueCents!),
  );
  late DateTime _valueOn = localDate(widget.account?.valueOn) ?? DateTime.now();

  /// 新建默认家庭基准币；有流水后服务端不让改（409 currency_locked，错误照常显示）。
  late String _currency = widget.account?.currency ?? ref.read(baseCurrencyProvider);
  late String? _owner = widget.account?.ownerMemberId;
  late String? _icon = widget.account?.icon;
  late String? _color = widget.account?.color;

  bool _busy = false;
  String? _error;

  bool get _isNew => widget.account == null;

  /// 「现在余额」：编辑时才有（要总览里的余额）。和初始余额联动：差的那一截是这个账户的流水合计。
  late final int? _now = _isNew
      ? null
      : ref.read(statsProvider(Dates.currentMonth())).valueOrNull?.accounts
          .where((a) => a.accountId == widget.account!.id)
          .firstOrNull
          ?.balanceCents;
  late final TextEditingController _current = TextEditingController(text: _now == null ? '' : Money.input(_now));

  /// 最后改的是「现在余额」：保存时发 currentBalanceCents，让服务端按当下的流水算初始余额（别用这边可能过时的差额）。
  bool _calibrating = false;

  /// 最后改的是初始余额才发它：表单开着的工夫，晚到的旧账可能已经让服务端挪过它，原样带回去会盖掉。
  bool _initialTouched = false;
  bool _syncing = false;

  int get _flows => (_now ?? 0) - widget.account!.initialBalanceCents;

  void _onCurrentChanged(String text) {
    if (_syncing) return;
    final cents = Money.tryParse(text);
    _calibrating = true;
    _initialTouched = false;
    if (cents == null) return;
    _syncing = true;
    _balance.text = Money.input(cents - _flows);
    _syncing = false;
  }

  void _onInitialChanged(String text) {
    if (_syncing) return;
    final cents = Money.tryParse(text);
    _calibrating = false;
    _initialTouched = true;
    if (cents == null || _now == null) return;
    _syncing = true;
    _current.text = Money.input(cents + _flows);
    _syncing = false;
  }

  List<String> _hints(String key) {
    final raw = widget.account?.matchHints[key];
    return raw is List ? [for (final e in raw) '$e'] : const [];
  }

  String _hintText(String key, {Set<String> except = const {}}) =>
      _hints(key).where((e) => !except.contains(e)).join('，');

  /// 「6688，1234」「6688, 1234」都认，空的丢掉。
  List<String> _splitHints(TextEditingController controller) => controller.text
      .split(RegExp(r'[,，\s]+'))
      .map((e) => e.trim())
      .where((e) => e.isNotEmpty)
      .toList();

  @override
  void dispose() {
    _name.dispose();
    _balance.dispose();
    _current.dispose();
    _value.dispose();
    _tails.dispose();
    _packages.dispose();
    _keywords.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    final name = _name.text.trim();
    if (name.isEmpty) {
      setState(() => _error = '账户得有个名字，比如「工行储蓄卡」。');
      return;
    }
    final raw = _balance.text.trim();
    final cents = raw.isEmpty ? 0 : Money.tryParse(raw);
    if (cents == null) {
      setState(() => _error = '$_initialLabel看不懂：$raw');
      return;
    }
    final current = _calibrating ? Money.tryParse(_current.text) : (_asksNow && raw.isNotEmpty ? cents : null);
    if (_calibrating && current == null) {
      setState(() => _error = '现在余额看不懂：${_current.text}（欠着就写负数）');
      return;
    }

    // 市值只有股票账户有：填了（或原来有、现在清空了）才发；没动过就不发，免得每次改名都给今天记一条市值。
    final valuePatch = <String, dynamic>{};
    if (_kind == Account.kindStock) {
      final raw = _value.text.trim();
      final was = widget.account?.valueCents;
      if (raw.isEmpty) {
        if (was != null) valuePatch['valueCents'] = null;
      } else {
        final value = Money.tryParse(raw);
        if (value == null || value < 0) {
          setState(() => _error = '市值看不懂：$raw');
          return;
        }
        final on = Dates.isoDate(_valueOn);
        if (value != was || on != widget.account?.valueOn) {
          valuePatch['valueCents'] = value;
          valuePatch['valueOn'] = on;
        }
      }
    }

    final hints = <String, dynamic>{};
    final tails = _splitHints(_tails);
    final packages = [if (_takesOwnApp) ...?_ownApp?.packages, ..._splitHints(_packages)];
    final keywords = _splitHints(_keywords);
    if (tails.isNotEmpty) hints['cardTails'] = tails;
    if (packages.isNotEmpty) hints['packages'] = packages;
    if (keywords.isNotEmpty) hints['keywords'] = keywords;

    final body = <String, dynamic>{
      'name': name,
      'kind': _kind,
      'ownerMemberId': _owner,
      if (current != null) 'currentBalanceCents': current else if (_isNew || _initialTouched) 'initialBalanceCents': cents,
      // 币种只在不是基准币（新建）或真改了（编辑）时才发：请求干净，也不会因为原样带回去碰到「有流水不能改」。
      if (_isNew ? _currency != ref.read(baseCurrencyProvider) : _currency != widget.account!.currency) 'currency': _currency,
      'icon': _icon,
      'color': _color,
      'matchHints': hints,
      ...valuePatch,
    };

    setState(() {
      _busy = true;
      _error = null;
    });
    final navigator = Navigator.of(context);
    final repo = ref.read(ledgerRepoProvider);
    try {
      if (_isNew) {
        await repo.createAccount(body);
      } else {
        await repo.updateAccount(widget.account!.id, body);
      }
      navigator.pop();
    } catch (e) {
      if (mounted) {
        setState(() {
          _busy = false;
          _error = describeError(e);
        });
      }
    }
  }

  /// 删账户：只有没流水的能删（服务端 409 account_in_use，原话照显示）；有流水的用「归档」。
  Future<void> _delete() async {
    final account = widget.account!;
    final ok = await confirmDestructive(
      context,
      title: '删掉「${account.name}」？',
      message: '只能删还没有流水的账户；有流水的请用「归档」，余额和流水都留着。',
      confirmLabel: '删掉',
    );
    if (!ok || !mounted) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    final navigator = Navigator.of(context);
    try {
      await ref.read(ledgerRepoProvider).deleteAccount(account.id);
      ref.invalidate(ledgerProvider);
      navigator.pop();
    } catch (e) {
      if (mounted) {
        setState(() {
          _busy = false;
          _error = describeError(e);
        });
      }
    }
  }

  /// 去账单页只看这个账户（账单是底部 tab：先关弹层再切过去）。
  void _showTransactions() {
    final id = widget.account!.id;
    final router = GoRouter.of(context);
    ref.read(txFilterProvider.notifier).state = TxFilter(accountId: id, limit: TxListController.pageSize);
    Navigator.of(context).pop();
    router.go('/transactions');
  }

  /// 归档 = `PATCH {archived}`，不是 `DELETE`。
  ///
  /// `DELETE /accounts/:id` 是软删（打墓碑，同步给各设备后这行就消失了），
  /// 而且账户下有已确认流水时服务端直接 409。归档要的是「记账时别再出现，
  /// 历史和余额都留着，随时能收回」—— 那是 `archived` 字段的事。
  Future<void> _setArchived(bool archived) async {
    final account = widget.account;
    if (account == null) return;
    if (archived) {
      final ok = await confirmDestructive(
        context,
        title: '归档「${account.name}」？',
        message: '归档后记账时不再出现，已有流水与余额都保留，随时可以取消归档。',
        confirmLabel: '归档',
      );
      if (!ok || !mounted) return;
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    final navigator = Navigator.of(context);
    try {
      await ref.read(ledgerRepoProvider).updateAccount(account.id, {
        'archived': archived,
      });
      navigator.pop();
    } catch (e) {
      if (mounted) {
        setState(() {
          _busy = false;
          _error = describeError(e);
        });
      }
    }
  }

  /// 新建时这一栏问的就是「现在有多少」；股票账户问投进去多少，编辑时才是初始余额。
  bool get _asksNow => _isNew && _kind != Account.kindStock;
  String get _initialLabel => _asksNow ? '现在余额' : '初始余额';

  /// 投资账户的余额是本金不是市值：把市值填进来，涨跌就算了两遍。
  String get _nowHint => switch (_kind) {
    'credit' => '已欠的钱填负数',
    'invest' when _isNew => '只填里面的现金；买了的理财另外记，别算进来',
    'invest' => '现金加上理财的本金；涨跌算在理财上，别照市值填',
    _ => '照实填现在有多少',
  };

  Widget _initialBalance() => ManageField(
    label: _initialLabel,
    child: Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Expanded(
          child: TextField(
            key: const ValueKey('account-initial-balance'),
            controller: _balance,
            onChanged: _onInitialChanged,
            keyboardType: const TextInputType.numberWithOptions(decimal: true, signed: true),
            decoration: InputDecoration(
              prefixText: '${Money.symbolFor(_currency).trim()} ',
              hintText: '0.00',
              helperText: [
                if (_asksNow)
                  _nowHint
                else if (_kind == Account.kindStock)
                  '开始记之前已经投进去的本金'
                else
                  _kind == 'credit' ? '开始记账那天已欠的，填负数' : '开始记账那天这个账户里有多少',
                // 有流水后服务端不让改币种（409 currency_locked，错误照常显示）。
                if (!_isNew) '记过流水后币种不能改',
              ].join('；'),
              helperMaxLines: 2,
            ),
          ),
        ),
        const SizedBox(width: 12),
        Padding(
          padding: const EdgeInsets.only(top: 12),
          child: CurrencyDropdown(
            key: const ValueKey('account-currency'),
            value: _currency,
            keyPrefix: 'account-currency',
            onChanged: (c) => setState(() => _currency = c),
          ),
        ),
      ],
    ),
  );

  /// 识别线索：自动记账、导入账单时怎么认出这个账户。卡尾号已经在外面的（银行卡、信用卡）这里不再放一遍。
  List<Widget> _hintFields(ThemeData theme) {
    final app = _ownApp;
    return [
      Padding(
        padding: const EdgeInsets.only(bottom: 8),
        child: Text('识别线索', style: theme.textTheme.titleMedium),
      ),
      if (app != null)
        SwitchListTile(
          key: const ValueKey('account-own-app'),
          contentPadding: EdgeInsets.zero,
          title: Text('${app.displayName}的通知都算这个账户'),
          subtitle: const Text('自动记账认不出别的线索时，就记到这儿'),
          value: _takesOwnApp,
          onChanged: (on) => setState(() => _takesOwnApp = on),
        ),
      if (app != null) const SizedBox(height: 16),
      if (!_isCard)
        ManageField(
          label: '卡尾号',
          child: TextField(
            key: const ValueKey('account-tails'),
            controller: _tails,
            decoration: const InputDecoration(hintText: '6688，1234'),
          ),
        ),
      ManageField(
        label: '关键字',
        child: TextField(
          controller: _keywords,
          decoration: const InputDecoration(
            hintText: '工商银行，余额宝',
            helperText: '通知、账单里出现这些字，就算这个账户；多个用逗号隔开',
            helperMaxLines: 2,
          ),
        ),
      ),
      // 支付宝、微信就是上面那个开关；手写过别的包名的才把这一栏摆出来。
      if (app == null || _packages.text.trim().isNotEmpty)
        ManageField(
          label: '来源应用包名',
          child: TextField(
            key: const ValueKey('account-packages'),
            controller: _packages,
            decoration: const InputDecoration(hintText: 'com.icbc'),
          ),
        ),
    ];
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final members = ref.watch(ledgerProvider).valueOrNull?.activeMembers ?? [];
    final tint = hexColor(_color);
    // 编辑时日常要对的是「现在余额」；初始余额是另一头，收进「更多」。总览还没来、股票账户就只有初始余额可填。
    final calibrates = _now != null && _kind != Account.kindStock;

    return ManageSheet(
      title: _isNew ? '添加账户' : '编辑账户',
      busy: _busy,
      error: _error,
      onSubmit: _submit,
      secondaryLabel: _isNew
          ? null
          : (widget.account!.archived ? '取消归档' : '归档'),
      onSecondary: _isNew
          ? null
          : () => _setArchived(!widget.account!.archived),
      secondaryDestructive: !(widget.account?.archived ?? false),
      children: [
        ManageField(
          label: '名称',
          child: TextField(
            controller: _name,
            autofocus: _isNew,
            decoration: const InputDecoration(hintText: '工行储蓄卡、我的支付宝…'),
          ),
        ),
        ManageField(
          label: '类型',
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  for (final kind in Account.kinds)
                    ChoiceChip(
                      key: ValueKey('account-kind-$kind'),
                      label: Text(Account.kindLabels[kind] ?? kind),
                      selected: _kind == kind,
                      onSelected: (_) => setState(() => _kind = kind),
                    ),
                ],
              ),
              if (_kind == Account.kindStock)
                Padding(
                  padding: const EdgeInsets.only(top: 6),
                  child: Text(
                    '只记整户市值，不逐只记股票；转进转出的钱记成转账，浮盈 = 市值 − 投入',
                    style: theme.textTheme.bodySmall,
                  ),
                ),
            ],
          ),
        ),
        if (_kind == Account.kindStock)
          ManageField(
            label: '当前市值',
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                TextField(
                  key: const ValueKey('account-value'),
                  controller: _value,
                  keyboardType: const TextInputType.numberWithOptions(decimal: true),
                  decoration: InputDecoration(
                    prefixText: '${Money.symbolFor(_currency).trim()} ',
                    hintText: '照券商 App 上的总市值填；留空就按投入算',
                  ),
                ),
                const SizedBox(height: 8),
                DayButton(
                  key: const ValueKey('account-value-on'),
                  day: _valueOn,
                  onPressed: () async {
                    final picked = await pickPastDay(context, initial: _valueOn, help: '市值是哪天的');
                    if (picked != null) setState(() => _valueOn = picked);
                  },
                ),
              ],
            ),
          ),
        // 股票账户的余额是「投入」，不是能照着券商 App 抄的数（那是上面的市值）：不给校准栏，免得把投入改成市值、浮盈归零。
        if (calibrates)
          ManageField(
            label: '现在余额',
            child: TextField(
              key: const ValueKey('account-current-balance'),
              controller: _current,
              onChanged: _onCurrentChanged,
              keyboardType: const TextInputType.numberWithOptions(decimal: true, signed: true),
              decoration: InputDecoration(
                prefixText: '${Money.symbolFor(_currency).trim()} ',
                helperText: _kind == 'invest'
                    ? _nowHint
                    : '和实际对不上就直接改成实际的数，不多记流水；以前的账再补进来，也不会动它',
                helperMaxLines: 2,
              ),
            ),
          )
        else
          _initialBalance(),
        if (_isCard)
          ManageField(
            label: '卡尾号',
            child: TextField(
              key: const ValueKey('account-tails'),
              controller: _tails,
              decoration: const InputDecoration(
                hintText: '6688',
                helperText: '自动记账、导入账单靠它认出是哪张卡；几张卡用逗号隔开',
                helperMaxLines: 2,
              ),
            ),
          ),
        if (members.length > 1 || _owner != null)
          ManagePicker<String>(
            label: '归属成员',
            value: _owner,
            options: [
              (null, '家庭共用'),
              for (final m in members) (m.id, m.label),
            ],
            onChanged: (value) => setState(() => _owner = value),
          ),
        MoreSection(
          padding: EdgeInsets.zero,
          summary: [if (calibrates) '初始余额、币种', '图标', '颜色', '识别线索'].join('、'),
          children: [
            if (calibrates) _initialBalance(),
            ManageIconPicker(
              value: _icon,
              color: tint,
              onChanged: (value) => setState(() => _icon = value),
            ),
            ManageColorPicker(
              value: _color,
              onChanged: (value) => setState(() => _color = value),
            ),
            ..._hintFields(theme),
          ],
        ),
        if (!_isNew)
          Wrap(
            spacing: 8,
            children: [
              TextButton.icon(
                key: const ValueKey('account-transactions'),
                onPressed: _busy ? null : _showTransactions,
                icon: const Icon(Icons.receipt_long_outlined, size: 18),
                label: const Text('看这个账户的流水'),
              ),
              TextButton.icon(
                key: const ValueKey('account-delete'),
                onPressed: _busy ? null : _delete,
                icon: Icon(Icons.delete_outline, size: 18, color: theme.colorScheme.error),
                label: Text('删除账户', style: TextStyle(color: theme.colorScheme.error)),
              ),
            ],
          ),
      ],
    );
  }
}
