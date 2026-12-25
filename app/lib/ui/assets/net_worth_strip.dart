import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../app/providers.dart';
import '../../app/theme.dart';
import '../../core/dates.dart';
import '../../data/models/models.dart';
import '../widgets/widgets.dart';

/// 「现金流」：现金、银行卡、支付宝这些账户的余额合计（信用卡欠款已减），不含投资账户和债务。按币种分开。
CurrencyAmounts cashFlowAmounts(StatsOverview o) => o.amountsBy((b) => b.cashCents);

/// 目标、储备两类板块（旅行、应急、养老这种专款）里攒着的钱：各币种正余额之和。
/// 超支（负余额）的钱早从账户里花出去、账户净额里已经减掉，这里不再减一次。
CurrencyAmounts reservedAmounts(StatsOverview o, Iterable<Fund> funds) {
  final saving = {
    for (final f in funds)
      if (Fund.savingKinds.contains(f.kind)) f.id,
  };
  var sum = const CurrencyAmounts();
  for (final b in o.funds) {
    if (saving.contains(b.fundId)) sum += b.amounts(o.fx.base).map((v) => v > 0 ? v : 0);
  }
  return sum;
}

/// 「可支配现金流」= 现金流 − 专款里攒着的钱：真能随便花的部分（同一个币种里相减）。
CurrencyAmounts disposableAmounts(StatsOverview o, Iterable<Fund> funds) =>
    cashFlowAmounts(o) - reservedAmounts(o, funds);

/// 有没有债务这一段：服务端给了汇总、而且记过债务。
bool _hasDebts(StatsOverview o) => (o.debts?.count ?? 0) > 0;

/// 有没有理财这一段：理财对净资产有贡献，或者有估值。
bool _hasInvest(StatsOverview o) => o.investTotalCents != 0 || (o.investMarketCents ?? 0) > 0;

/// 总览里的一项：名目、数（按币种分开）、一句口径。宽屏排成一行格子，窄屏展开后一行一项。
/// 口径只写一行：宽屏一格不到 180 宽，写长了就折成两三行、几格参差不齐；别处已经列着的数不再抄一遍。
class _Figure {
  const _Figure({
    required this.key,
    required this.label,
    required this.amounts,
    required this.note,
    this.signed = false,
  });

  final String key;
  final String label;
  final CurrencyAmounts amounts;
  final String note;
  final bool signed;
}

/// 净资产的几段，按「现金流 → 可支配 → 理财 → 债务 → 实物」排：先说手头有多少钱、多少能动，再说别的。
///
/// 现金流、理财、债务、实物计入加起来就是净资产（可支配是现金流的一部分，不另外加）。
/// 「理财」= 投资账户里的钱 + 持仓相对成本的补差（口径在 stats.js），也就是各品类估值加上投资账户里的闲钱。
/// 「债务」只算计入净资产的（人情默认不算）。「实物计入」是计入额，不是物品页的估值合计。
/// 没有理财、没有债务、没有在用的物品时那一段不写。
List<_Figure> _figures(StatsOverview o, CurrencyAmounts reserved, {String? convertTo}) {
  final base = o.fx.base;
  String f(CurrencyAmounts a) => formatAmounts(a, base: base, convertTo: convertTo, fx: o.fx);
  final cash = cashFlowAmounts(o);
  final invest = o.amountsBy((b) => b.investTotalCents);
  final p = o.physical;
  final d = o.debts;
  String investNote() {
    if (o.investAccountsCents == null) return '账户余额以外的那部分';
    if (o.investMarketCents == null) return '各品类估值合计';
    final idle = invest - o.amountsBy((b) => b.investMarketCents);
    return idle.isZero ? '各品类估值合计' : '含投资账户里的 ${f(idle)}';
  }

  // 有没算进来的（人情默认不计）就说这个，不然净额和债务页的几笔对不上。
  final skipped =
      d != null &&
      (d.receivableCents != d.countedReceivableCents || d.payableCents != d.countedPayableCents);

  return [
    _Figure(
      key: 'cash',
      label: '现金流',
      amounts: cash,
      note: o.cashCents == null ? '全部账户，已减信用卡欠款' : '已减信用卡欠款',
    ),
    // 目标、储备板块没攒着钱时可支配就等于现金流，不重复列。
    if (!reserved.isZero)
      _Figure(
        key: 'disposable',
        label: '可支配现金流',
        amounts: cash - reserved,
        note: '已扣目标、储备里攒的',
      ),
    if (_hasInvest(o)) _Figure(key: 'invest', label: '理财', amounts: invest, note: investNote()),
    if (_hasDebts(o))
      _Figure(
        key: 'debts',
        label: '债务',
        amounts: o.amountsBy((b) => b.debtsNetCents),
        note: skipped ? '不含人情往来' : '别人欠的减去欠别人的',
        signed: true,
      ),
    if (p != null && p.count > 0)
      p.counted
          ? _Figure(
              key: 'physical',
              label: '实物计入',
              amounts: o.amountsBy((b) => b.physicalIncludedCents),
              note: '总估值 ${f(o.amountsBy((b) => b.physicalValueCents))}',
            )
          : _Figure(
              key: 'physical',
              label: '实物估值',
              amounts: o.amountsBy((b) => b.physicalValueCents),
              note: '没计入净资产',
            ),
  ];
}

/// 净资产格子下面那句：它由哪几段加起来。
String _netWorthNote(List<_Figure> figures) {
  final parts = [
    for (final f in figures)
      if (f.key == 'cash') '现金流'
      else if (f.key == 'invest') '理财'
      else if (f.key == 'debts') '债务'
      else if (f.key == 'physical' && f.label == '实物计入') '实物计入',
  ];
  return parts.length == 1 ? '只有账户里的钱' : parts.join(' + ');
}

/// 资产页 Tab 上方的净资产总览（spec §5）：窄屏只有一行总数，宽屏是总数和分项一排格子；
/// 点一下展开明细，里面有「实物计入净资产」的全局开关。
///
/// 数字全用服务端 `GET /stats/overview`（口径在 stats.js，这里不再算一遍）。本地数据一同步
/// （[LedgerData.seq] 变了：物品、持仓、账户有改动）就重取，改完估值这一行不会停在旧数上；
/// 下拉刷新时也重取（[refreshNetWorth]）。连不上服务器时先用本机留的上次那份、旁边说一声；
/// 一份都没留过才是一行「暂时算不出来」和重试，下面的物品、理财照常看。
class NetWorthStrip extends ConsumerStatefulWidget {
  const NetWorthStrip({super.key});

  @override
  ConsumerState<NetWorthStrip> createState() => _NetWorthStripState();
}

class _NetWorthStripState extends ConsumerState<NetWorthStrip> {
  bool _expanded = false;
  bool _saving = false;

  /// 开关刚改成的值，新的总览还没取回来：开关先翻过去，不然 PATCH 完、总览回来前看着像没生效。
  bool? _pending;
  String? _error;

  Future<void> _setCounted(String month, bool value) async {
    setState(() {
      _saving = true;
      _pending = value;
      _error = null;
    });
    try {
      await ref.read(settingsProvider.notifier).patch({
        'assets': {'netWorthIncludesPhysical': value},
      });
    } catch (error) {
      if (mounted) {
        setState(() {
          _saving = false;
          _pending = null;
          _error = describeError(error);
        });
      }
      return;
    }
    if (!mounted) return;
    // 各月的总览都含净资产，全作废；当月这份等它回来再放开开关，数字和开关一起翻。
    ref.invalidate(statsProvider);
    try {
      await ref.read(statsProvider(month).future);
    } catch (_) {
      // 没取回来：旧数字旁边有「没刷新上」和重试；设置已经存上了，开关照新值显示。
    }
    if (mounted) setState(() => _saving = false);
  }

  @override
  Widget build(BuildContext context) {
    final month = Dates.currentMonth();
    ref.listen<int?>(
      ledgerProvider.select((ledger) => ledger.valueOrNull?.seq),
      (previous, next) {
        if (previous != null && next != null && previous != next) {
          ref.invalidate(statsProvider(month));
        }
      },
    );
    // 新总览到了，开关改回跟着它走（watch 本来就会重画，不用 setState）。重取途中 Riverpod 给的
    // 也是带旧值的 AsyncData（isLoading 为真），得等它真回来。
    ref.listen<AsyncValue<StatsOverview>>(statsProvider(month), (_, next) {
      if (next.hasValue && !next.isLoading && !next.hasError) _pending = null;
    });
    final stats = ref.watch(statsProvider(month));
    final canEdit = ref.watch(sessionProvider)?.me.isAdmin ?? false;
    // 「可支配」要知道哪些基金是目标/储备：基金本身在主数据里，余额在总览里。
    final funds = ref.watch(ledgerProvider.select((ledger) => ledger.valueOrNull?.funds)) ?? const <Fund>[];
    final overview = stats.valueOrNull;
    final retry = stats.isLoading ? null : () => ref.invalidate(statsProvider(month));
    // 这一条和下面的 Tab、四段一样宽：宽屏上分项排成一行格子铺满，不像整屏页那样收窄居中——
    // 不然「净资产」缩在中间、两边空着，和铺满的列表、右栏对不齐。
    return LayoutBuilder(
      builder: (context, box) {
        final wide = LedgerLayout.isExpanded(box.maxWidth);
        if (overview != null) {
          return _content(
            context,
            overview,
            wide: wide,
            reserved: reservedAmounts(overview, funds),
            canEdit: canEdit,
            month: month,
            stale: switch (stats.error) {
              final error? => describeError(error),
              null => overview.stale ? '连不上服务器' : null,
            },
            onRetry: retry,
          );
        }
        if (stats.hasError) return _StripError(reason: describeError(stats.error!), onRetry: retry);
        return const _StripSkeleton();
      },
    );
  }

  Widget _content(
    BuildContext context,
    StatsOverview o, {
    required bool wide,
    required CurrencyAmounts reserved,
    required bool canEdit,
    required String month,
    required String? stale,
    required VoidCallback? onRetry,
  }) {
    final theme = Theme.of(context);
    final convertTo = ref.watch(displayCurrencyOverrideProvider);
    final figures = _figures(o, reserved, convertTo: convertTo);
    final details = _expanded
        ? _details(context, o, figures, wide: wide, canEdit: canEdit, month: month)
        : const SizedBox(width: double.infinity);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        InkWell(
          key: const ValueKey('net-worth-strip'),
          onTap: () => setState(() => _expanded = !_expanded),
          child: Padding(
            padding: const EdgeInsets.fromLTRB(
              LedgerLayout.pagePadding,
              8,
              LedgerLayout.pagePadding,
              8,
            ),
            child: Row(
              children: [
                Expanded(
                  child: wide ? _cells(context, o, figures) : _compactHead(context, o),
                ),
                Icon(
                  _expanded ? Icons.expand_less : Icons.expand_more,
                  semanticLabel: _expanded ? '收起明细' : '展开明细',
                ),
              ],
            ),
          ),
        ),
        if (stale != null)
          Padding(
            key: const ValueKey('net-worth-stale'),
            padding: const EdgeInsets.fromLTRB(LedgerLayout.pagePadding, 0, 8, 0),
            child: Row(
              children: [
                Expanded(
                  child: Text(
                    '没刷新上（$stale），先显示之前的数',
                    style: theme.textTheme.bodySmall,
                  ),
                ),
                TextButton(onPressed: onRetry, child: const Text('重试')),
              ],
            ),
          ),
        // DESIGN.md：系统关了动画就瞬切 —— 直接换，不套 AnimatedSize（零时长的 AnimatedSize
        // 会在布局途中通知重排，Flutter 直接报错）。
        if (MediaQuery.disableAnimationsOf(context))
          details
        else
          AnimatedSize(
            duration: const Duration(milliseconds: 200),
            curve: Easing.emphasizedDecelerate,
            alignment: Alignment.topCenter,
            child: details,
          ),
      ],
    );
  }

  /// 窄屏折叠时只有一行总数：分项点开才列，下面各段的小结里也各有一份。
  /// 这一条压在四段上面，它每多一行，下面的列表就少露一行。
  Widget _compactHead(BuildContext context, StatsOverview o) => ConstrainedBox(
    constraints: const BoxConstraints(minHeight: 32),
    child: Row(
      children: [
        Text('净资产', style: Theme.of(context).textTheme.bodySmall),
        const SizedBox(width: 8),
        Flexible(child: CurrencyTotal(o.amountsBy((b) => b.netWorthCents), size: MoneySize.title)),
      ],
    ),
  );

  /// 宽屏：净资产和它的几段排成一行格子，每格「名目 / 数 / 一句口径」，不用展开就知道每个数是什么。
  /// 顶对齐：名目一行、数一行，像一张表；有外币的那格数会多一行，口径跟着它往下走。
  Widget _cells(BuildContext context, StatsOverview o, List<_Figure> figures) => Row(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      Expanded(
        flex: 5,
        child: _Cell(
          key: const ValueKey('net-worth-figure-total'),
          label: '净资产',
          value: CurrencyTotal(o.amountsBy((b) => b.netWorthCents), size: MoneySize.title),
          note: _netWorthNote(figures),
        ),
      ),
      for (final f in figures)
        Expanded(
          flex: 4,
          child: _Cell(
            key: ValueKey('net-worth-figure-${f.key}'),
            label: f.label,
            value: CurrencyTotal(f.amounts, signed: f.signed),
            note: f.note,
          ),
        ),
    ],
  );

  Widget _details(
    BuildContext context,
    StatsOverview o,
    List<_Figure> figures, {
    required bool wide,
    required bool canEdit,
    required String month,
  }) {
    final theme = Theme.of(context);
    final p = o.physical;
    const hintPadding = EdgeInsets.fromLTRB(
      LedgerLayout.pagePadding,
      0,
      LedgerLayout.pagePadding,
      LedgerLayout.itemGap,
    );
    const manage = Padding(
      padding: EdgeInsets.symmetric(horizontal: LedgerLayout.pagePadding - 12),
      child: _ManageAccounts(),
    );
    final ValueChanged<bool>? onSwitch = p != null && canEdit && !_saving ? (v) => _setCounted(month, v) : null;
    final switchOn = p == null ? false : _pending ?? p.counted;
    return Column(
      key: const ValueKey('net-worth-details'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (wide)
          // 格子里已经把每段说清了，展开只剩两个动作：管账户、开关实物。两端对齐：
          // 「管理账户」顶左，开关连着它的说明顶右，中间不夹一块悬空的文字。
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              manage,
              if (p != null) Flexible(child: _InlineSwitch(value: switchOn, onChanged: onSwitch)),
            ],
          )
        else ...[
          for (final f in figures) ...[
            _FigureRow(f, o.fx.base),
            if (f.key == 'cash') manage,
          ],
          if (p != null)
            SwitchListTile(
              key: const ValueKey('net-worth-switch'),
              value: switchOn,
              onChanged: onSwitch,
              title: const Text(_InlineSwitch.title),
              subtitle: const Text(_InlineSwitch.subtitle),
            ),
        ],
        if (p != null && !canEdit)
          Padding(
            padding: hintPadding,
            child: Text('只有管理员能改这个开关。', style: theme.textTheme.bodySmall),
          ),
        if (p != null && _error != null)
          Padding(
            padding: hintPadding,
            child: Text(
              _error!,
              style: theme.textTheme.bodyMedium?.copyWith(color: theme.colorScheme.error),
            ),
          ),
      ],
    );
  }
}

/// 宽屏那一行里的一格：名目 / 数 / 一句口径。
class _Cell extends StatelessWidget {
  const _Cell({super.key, required this.label, required this.value, required this.note});

  final String label;
  final Widget value;
  final String note;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.only(right: LedgerLayout.pagePadding),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(label, style: theme.textTheme.bodySmall),
          const SizedBox(height: 2),
          value,
          const SizedBox(height: 2),
          Text(note, maxLines: 1, overflow: TextOverflow.ellipsis, style: theme.textTheme.bodySmall),
        ],
      ),
    );
  }
}

/// 宽屏展开后右边那个开关：说明紧挨着开关（不是 SwitchListTile 那种说明在左、开关在最右、
/// 中间空半屏），整块可点。
class _InlineSwitch extends StatelessWidget {
  const _InlineSwitch({required this.value, required this.onChanged});

  static const String title = '实物计入净资产';
  static const String subtitle = '数码、出行、箱包/奢侈品、首饰按类别计入，其余不计；单件在物品里改';

  final bool value;
  final ValueChanged<bool>? onChanged;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final enabled = onChanged != null;
    return InkWell(
      onTap: enabled ? () => onChanged!(!value) : null,
      borderRadius: BorderRadius.circular(10),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(12, 4, 8, 4),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Flexible(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(title, style: theme.textTheme.bodyLarge),
                  Text(subtitle, style: theme.textTheme.bodySmall),
                ],
              ),
            ),
            const SizedBox(width: 12),
            Switch(key: const ValueKey('net-worth-switch'), value: value, onChanged: onChanged),
          ],
        ),
      ),
    );
  }
}

/// 窄屏展开后的一行：左边名目和一句口径，右边数。
class _FigureRow extends StatelessWidget {
  const _FigureRow(this.figure, this.currency);

  final _Figure figure;
  final String currency;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Padding(
      key: ValueKey('net-worth-figure-${figure.key}'),
      padding: const EdgeInsets.symmetric(horizontal: LedgerLayout.pagePadding, vertical: 6),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  figure.label,
                  style: theme.textTheme.bodyMedium?.copyWith(color: theme.colorScheme.onSurfaceVariant),
                ),
                const SizedBox(height: 2),
                Text(figure.note, style: theme.textTheme.bodySmall),
              ],
            ),
          ),
          const SizedBox(width: LedgerLayout.pagePadding),
          Flexible(child: CurrencyTotal(figure.amounts, signed: figure.signed, alignEnd: true)),
        ],
      ),
    );
  }
}

/// 总览一次都没取到（离线、服务器出错）：留着「净资产」标签、说清是什么没取到，行内一个重试；
/// 不用通用的大块报错，免得像整页都坏了。
class _StripError extends StatelessWidget {
  const _StripError({required this.reason, required this.onRetry});

  final String reason;
  final VoidCallback? onRetry;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Padding(
      key: const ValueKey('net-worth-error'),
      padding: const EdgeInsets.fromLTRB(
        LedgerLayout.pagePadding,
        LedgerLayout.itemGap,
        8,
        LedgerLayout.itemGap,
      ),
      child: Row(
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text('净资产', style: theme.textTheme.bodySmall),
                const SizedBox(height: 2),
                Text('暂时算不出来：$reason', style: theme.textTheme.bodyMedium),
              ],
            ),
          ),
          TextButton(onPressed: onRetry, child: const Text('重试')),
        ],
      ),
    );
  }
}

/// 和窄屏折叠态一样高的一行，总览回来时下面的列表不往下跳。
class _StripSkeleton extends StatelessWidget {
  const _StripSkeleton();

  @override
  Widget build(BuildContext context) => const Padding(
    padding: EdgeInsets.symmetric(horizontal: LedgerLayout.pagePadding, vertical: 12),
    child: Row(
      children: [
        Skeleton(width: 40, height: 12),
        SizedBox(width: 8),
        Skeleton(width: 160, height: 24),
      ],
    ),
  );
}

/// 展开的明细里跟在「现金流」后面：余额本来就是净资产的第一项，看到不对的数就近去改。
class _ManageAccounts extends StatelessWidget {
  const _ManageAccounts();

  @override
  Widget build(BuildContext context) => Align(
    alignment: Alignment.centerLeft,
    child: TextButton.icon(
      key: const ValueKey('net-worth-accounts'),
      onPressed: () => context.push('/settings/accounts'),
      icon: const Icon(Icons.account_balance_wallet_outlined, size: 18),
      label: const Text('管理账户'),
    ),
  );
}
