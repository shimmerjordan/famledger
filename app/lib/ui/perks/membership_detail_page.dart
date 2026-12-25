import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../app/providers.dart';
import '../../app/theme.dart';
import '../../core/dates.dart';
import '../../core/money.dart';
import '../../data/api/api_client.dart';
import '../../data/models/models.dart';
import '../../data/repos/ledger_repo.dart';
import '../assets/asset_providers.dart';
import '../assets/asset_widgets.dart';
import '../perk_import/ai_inferred_dot.dart';
import '../perk_import/perk_import_providers.dart';
import '../widgets/widgets.dart';
import 'perk_actions.dart';
import 'perk_progress.dart';
import 'perk_providers.dart';
import 'perk_widgets.dart';

/// 会员详情（`/assets/memberships/:id`）：还有几天到期、续了一期 / 归档、明细、本期回本（回本条、潜在额度）、
/// 权益列表（「去优酷领」、限制条件、有效期、面值、领取链接、本期进度）、收起来的「已归档」权益、
/// 「AI 补充权益」（粘贴说明，识别出的都归到这张卡）、打卡记录（点开能改、可删、能撤销）；编辑和删除在右上角。
/// 字段旁的「AI 推断」小点点一下能确认或去改。
class MembershipDetailPage extends StatelessWidget {
  const MembershipDetailPage(this.id, {super.key});

  final String id;

  @override
  Widget build(BuildContext context) => MembershipDetailView(
    id: id,
    onDeleted: () {
      if (!context.mounted) return;
      context.canPop() ? context.pop() : context.go('/assets?tab=perks');
    },
  );
}

/// 会员详情本身：手机上是整页，宽屏是会员权益 tab 的右栏（[embedded]：没有标题栏，名字和右上角的按钮在第一行）。
class MembershipDetailView extends ConsumerStatefulWidget {
  const MembershipDetailView({super.key, required this.id, required this.onDeleted, this.embedded = false});

  final String id;
  final VoidCallback onDeleted;
  final bool embedded;

  @override
  ConsumerState<MembershipDetailView> createState() => _MembershipDetailViewState();
}

class _MembershipDetailViewState extends ConsumerState<MembershipDetailView> {
  bool _busy = false;
  String? _error;

  /// 删掉时本地先拿掉、同步完才退出去，这中间照旧画删之前的样子，不闪「已经不在了」。
  bool _deleting = false;
  Membership? _last;

  /// 打卡记录默认只列最近这么多条。
  static const int _historyPreview = 10;

  /// 行首、行尾的文字按钮：字和这一页别的内容对齐。
  static const double _buttonEdge = LedgerLayout.pagePadding - LedgerLayout.textButtonPadding;
  bool _allHistory = false;

  Future<void> _archive(Membership m) async {
    setState(() {
      _busy = true;
      _error = null;
    });
    // 先拿到 messenger：宽屏右栏里这一栏可能在请求途中被换掉，提示照样要出来。
    final messenger = ScaffoldMessenger.of(context);
    try {
      await ref.read(perksRepoProvider).updateMembership(m.id, {'archived': !m.archived});
      messenger.showSnackBar(
        SnackBar(content: Text(m.archived ? '已取消归档' : '已归档：不进本期、不提醒')),
      );
    } catch (error) {
      if (mounted) setState(() => _error = describeError(error));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  /// [what] 是「它名下的 2 项权益」这种说法；null = 本地看它名下没有权益。
  Future<bool> _confirmDelete(Membership m, String? what, {bool changed = false}) async {
    final message = what == null
        ? '删掉后找不回来。'
        : '${changed ? '别的设备刚给它加了权益。' : ''}$what和打卡记录会一起删掉；'
              '由这些权益带出来的别的卡会留着，只是不再关联。';
    final ok = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text('删掉「${m.title}」？'),
        content: Text(message),
        actions: [
          TextButton(onPressed: () => Navigator.of(context).pop(false), child: const Text('算了')),
          FilledButton(onPressed: () => Navigator.of(context).pop(true), child: const Text('删掉')),
        ],
      ),
    );
    return ok == true;
  }

  /// 删卡时连带删掉的权益，和页面上「权益 · N 项」同一个数法（N 选 1 本身不算、算它的选项），
  /// 收在「已归档」里的另外说。只剩空的 N 选 1 分组时不报数。
  static String? _benefitsPhrase(LedgerData data, Membership m) {
    final rows = data.benefits.where((b) => b.membershipId == m.id).length;
    if (rows == 0) return null;
    final items = perkItemCount(benefitTree(m.id, data.benefits));
    final archived = perkItemCount(archivedBenefitTree(m.id, data.benefits));
    final parts = [if (items > 0) '$items 项权益', if (archived > 0) '$archived 项已归档的权益'];
    return parts.isEmpty ? '它名下的权益' : '它名下的 ${parts.join('、')}';
  }

  Future<void> _delete(LedgerData data, Membership m) async {
    final rows = data.benefits.where((b) => b.membershipId == m.id).length;
    if (!await _confirmDelete(m, _benefitsPhrase(data, m)) || !mounted) return;
    setState(() {
      _busy = true;
      _deleting = true;
      _error = null;
    });
    final repo = ref.read(perksRepoProvider);
    // 宽屏右栏里删掉这张卡，列表一更新这一栏就被换掉了（卸载）；提示和 onDeleted 不能因此丢掉。
    final messenger = ScaffoldMessenger.of(context);
    final onDeleted = widget.onDeleted;
    try {
      try {
        await repo.deleteMembership(m.id, cascade: rows > 0);
      } on ApiException catch (e) {
        // 本地以为没有权益、服务端却有（别的设备刚加的）：按服务端的数再问一次，不静默删掉。
        if (e.code != 'has_children' || !mounted) rethrow;
        final n = e.details['benefits'] is int ? e.details['benefits'] as int : 1;
        if (!await _confirmDelete(m, '它名下的 $n 项权益（含选项）', changed: true)) {
          if (mounted) {
            setState(() {
              _busy = false;
              _deleting = false;
            });
          }
          return;
        }
        await repo.deleteMembership(m.id, cascade: true);
      }
      messenger.showSnackBar(const SnackBar(content: Text('已删掉')));
      onDeleted();
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _deleting = false;
        _error = describeError(error);
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final data = ref.watch(ledgerProvider).valueOrNull;
    final live = data?.membership(widget.id);
    if (live != null) _last = live;
    final m = live ?? (_deleting ? _last : null);
    final actions = data == null || m == null ? const <Widget>[] : _actions(context, data, m);
    final body = data == null
        ? const SkeletonList(rows: 5)
        : m == null
        ? const InlineError(message: '这张卡已经不在了。')
        : _content(context, data, m, actions);
    if (widget.embedded) return body;
    return Scaffold(
      appBar: AppBar(
        title: Text(m?.title ?? '会员', maxLines: 1, overflow: TextOverflow.ellipsis),
        actions: actions,
      ),
      body: body,
    );
  }

  List<Widget> _actions(BuildContext context, LedgerData data, Membership m) => [
    IconButton(
      tooltip: '编辑',
      icon: const Icon(Icons.edit_outlined),
      onPressed: () => context.push('/assets/memberships/${m.id}/edit'),
    ),
    IconButton(
      key: const ValueKey('membership-delete'),
      tooltip: '删除',
      icon: const Icon(Icons.delete_outline),
      onPressed: _busy ? null : () => _delete(data, m),
    ),
  ];

  Widget _content(BuildContext context, LedgerData data, Membership m, List<Widget> actions) {
    final now = ref.watch(assetClockProvider)();
    final today = localDay(now);
    final platform = data.platform(m.platformId);
    final tree = benefitTree(m.id, data.benefits);
    final archivedTree = archivedBenefitTree(m.id, data.benefits);
    final theme = Theme.of(context);
    final statuses = {for (final node in tree) node.benefit.id: data.statusOf(node, m, today)};
    final payback = data.paybackOf(m, today);
    final term = effectiveTerm(m, today);
    // 已经提前续上了下一期（还没开始）就不再给「续了一期」：再点就是一口气续两期，还在跑的这一期也跟着算不出来。
    final renewable = !m.archived && renewPeriodMonths.containsKey(m.feePeriod) && term.nextStart == null;
    final renewing = ref.watch(perkBusyProvider).contains(perkCardBusyKey(m.id));
    final about = [
      platformLabel(platform),
      m.kindLabel,
      holderLabel(data, m),
      if (m.archived) '已归档',
    ].join(' · ');
    final info = _info(context, data, m, term);

    return LayoutBuilder(
      builder: (context, box) => ListView(
        padding: (widget.embedded ? EdgeInsets.zero : readableInsets(box.maxWidth, maxWidth: 720)).copyWith(bottom: 96),
        children: [
          if (widget.embedded)
            ListTile(
              contentPadding: const EdgeInsets.fromLTRB(LedgerLayout.pagePadding, 8, 4, 0),
              leading: PlatformAvatar(platform, muted: m.archived),
              title: Text(m.title, style: theme.textTheme.titleMedium),
              subtitle: Text(about),
              trailing: Row(mainAxisSize: MainAxisSize.min, children: actions),
            )
          else
            Padding(
              padding: const EdgeInsets.fromLTRB(LedgerLayout.pagePadding, LedgerLayout.pagePadding, LedgerLayout.pagePadding, 0),
              child: Row(
                children: [
                  PlatformAvatar(platform, muted: m.archived),
                  const SizedBox(width: LedgerLayout.itemGap),
                  Expanded(child: Text(about, style: theme.textTheme.bodyMedium)),
                ],
              ),
            ),
          Padding(
            padding: const EdgeInsets.fromLTRB(
              LedgerLayout.pagePadding,
              LedgerLayout.itemGap,
              LedgerLayout.pagePadding,
              LedgerLayout.groupGap,
            ),
            child: Wrap(
              spacing: 8,
              runSpacing: 4,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                _withDot(m, Text(expiryLabel(m, now), style: theme.textTheme.headlineMedium), const ['expiresOn']),
                if (m.isTrial) const TagLabel('试用中'),
              ],
            ),
          ),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: LedgerLayout.pagePadding),
            child: Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                if (renewable)
                  FilledButton.tonal(
                    key: const ValueKey('membership-renew'),
                    onPressed: _busy || renewing ? null : () => renewNow(context, ref, m),
                    child: const Text('续了一期'),
                  ),
                OutlinedButton(
                  key: const ValueKey('membership-archive'),
                  onPressed: _busy ? null : () => _archive(m),
                  child: Text(m.archived ? '取消归档' : '归档'),
                ),
              ],
            ),
          ),
          if (_error != null)
            Padding(
              padding: const EdgeInsets.fromLTRB(LedgerLayout.pagePadding, LedgerLayout.itemGap, LedgerLayout.pagePadding, 0),
              child: Text(_error!, style: theme.textTheme.bodyMedium?.copyWith(color: theme.colorScheme.error)),
            ),
          if (info.isNotEmpty) ...[
            const SizedBox(height: LedgerLayout.groupGap),
            const SectionHeader('明细'),
            ...info,
          ],
          if (paybackWorthShowing(payback) || payback.potentialCents > 0) ...[
            const SizedBox(height: LedgerLayout.groupGap),
            ..._payback(context, payback),
          ],
          const SizedBox(height: LedgerLayout.groupGap),
          SectionHeader(
            '权益 · ${perkItemCount(tree)} 项',
            actionLabel: '加一项',
            onAction: () => context.push('/assets/memberships/${m.id}/benefits/new'),
          ),
          if (tree.isEmpty)
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: LedgerLayout.pagePadding),
              child: Text('还没有权益：年卡、券、贵宾厅……每一样记一项，写清去哪领。', style: theme.textTheme.bodySmall),
            ),
          if (statuses.values.any((st) => st.anchorFallback) || (term.guessedStart && tree.isNotEmpty))
            Padding(
              padding: const EdgeInsets.fromLTRB(LedgerLayout.pagePadding, 0, _buttonEdge, 0),
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      statuses.values.any((st) => st.anchorFallback)
                          ? '有权益按会员本期起算，这张卡没填本期开始，先按自然周期算'
                          : '这张卡没填本期开始，本期先按到期日往前推一期算',
                      style: theme.textTheme.bodySmall?.copyWith(color: LedgerColors.of(context).warning),
                    ),
                  ),
                  TextButton(
                    key: const ValueKey('anchor-fallback-fix'),
                    onPressed: () => context.push('/assets/memberships/${m.id}/edit'),
                    child: const Text('去补'),
                  ),
                ],
              ),
            ),
          for (final node in tree) ...[
            BenefitTile(data: data, node: node, membership: m, detailed: true, status: statuses[node.benefit.id]),
            if (node.benefit.isChoice)
              Padding(
                padding: const EdgeInsets.only(left: _buttonEdge),
                child: Align(
                  alignment: Alignment.centerLeft,
                  child: TextButton.icon(
                    key: ValueKey('add-option-${node.benefit.id}'),
                    onPressed: () => context.push('/assets/memberships/${m.id}/benefits/new?parentId=${node.benefit.id}'),
                    icon: const Icon(Icons.add, size: 18),
                    label: const Text('加一个选项'),
                  ),
                ),
              ),
          ],
          if (!m.archived)
            Padding(
              padding: const EdgeInsets.only(left: _buttonEdge),
              child: Align(
                alignment: Alignment.centerLeft,
                child: TextButton.icon(
                  key: const ValueKey('membership-ai-import'),
                  onPressed: () => context.push(perkImportLocation(membershipId: m.id)),
                  icon: const Icon(Icons.auto_awesome_outlined, size: 18),
                  label: const Text('AI 补充权益'),
                ),
              ),
            ),
          if (archivedTree.isNotEmpty)
            ExpansionTile(
              key: const ValueKey('benefits-archived'),
              shape: const Border(),
              collapsedShape: const Border(),
              tilePadding: const EdgeInsets.symmetric(horizontal: LedgerLayout.pagePadding),
              expansionAnimationStyle: MediaQuery.disableAnimationsOf(context)
                  ? AnimationStyle.noAnimation
                  : AnimationStyle(duration: const Duration(milliseconds: 200), curve: Easing.emphasizedDecelerate),
              title: Text('已归档 · ${perkItemCount(archivedTree)} 项'),
              subtitle: const Text('不在列表和本期里显示；点开一项能取消归档'),
              children: [
                for (final node in archivedTree) BenefitTile(data: data, node: node, membership: m, detailed: true),
              ],
            ),
          ..._history(context, data, m),
        ],
      ),
    );
  }

  /// 本期回本：回本条（叠加时间进度）、潜在额度，以及「含面值估算」「N 项未估值」「按自动续费推算」这几句。
  List<Widget> _payback(BuildContext context, PerkPayback p) => [
    const SectionHeader('本期回本'),
    Padding(
      padding: const EdgeInsets.symmetric(horizontal: LedgerLayout.pagePadding),
      child: PaybackBar(p, key: const ValueKey('detail-payback')),
    ),
    if (p.potentialCents > 0)
      InfoRow('还能再享', PerkMoneyText(Money.format(p.potentialCents)), key: const ValueKey('detail-potential')),
    if (p.usesFaceValue || p.unvalued > 0 || p.projected)
      Padding(
        padding: const EdgeInsets.fromLTRB(LedgerLayout.pagePadding, 8, LedgerLayout.pagePadding, 0),
        child: Wrap(
          spacing: 6,
          runSpacing: 6,
          children: [
            if (p.usesFaceValue) const TagLabel('含面值估算'),
            if (p.unvalued > 0) TagLabel('${p.unvalued} 项未估值', tone: TagTone.warning),
            if (p.projected) const TagLabel('按自动续费推算的本期', tone: TagTone.warning),
          ],
        ),
      ),
  ];

  /// 打卡记录（这张卡所有权益的，新的在前），每条能删、删了能撤销。
  List<Widget> _history(BuildContext context, LedgerData data, Membership m) {
    final byId = {
      for (final b in data.benefits)
        if (b.membershipId == m.id) b.id: b,
    };
    // 本地缓存按日子排好了（新的在前）。
    final history = [
      for (final e in data.benefitEvents)
        if (byId.containsKey(e.benefitId)) e,
    ];
    if (history.isEmpty) return const [];
    final shown = _allHistory ? history : history.take(_historyPreview);
    return [
      const SizedBox(height: LedgerLayout.groupGap),
      SectionHeader('打卡记录 · ${history.length} 条'),
      for (final e in shown) _eventTile(context, e, byId[e.benefitId]!, byId),
      if (!_allHistory && history.length > _historyPreview)
        Padding(
          padding: const EdgeInsets.only(left: _buttonEdge),
          child: Align(
            alignment: Alignment.centerLeft,
            child: TextButton(
              key: const ValueKey('history-more'),
              onPressed: () => setState(() => _allHistory = true),
              child: Text('再看 ${history.length - _historyPreview} 条'),
            ),
          ),
        ),
    ];
  }

  Widget _eventTile(BuildContext context, BenefitEvent e, Benefit b, Map<String, Benefit> byId) {
    final day = parseDay(e.occurredOn);
    final unit = perkUnitValue(b, parent: byId[b.parentId], override: e.valueCents);
    final what = switch (e.kind) {
      'skip' => '本期跳过',
      'use' => '用了',
      _ => '领了',
    };
    return ListTile(
      key: ValueKey('event-${e.id}'),
      onTap: () => showCheckInEditSheet(context, e, currency: ref.read(baseCurrencyProvider)),
      visualDensity: VisualDensity.compact,
      contentPadding: const EdgeInsets.only(left: LedgerLayout.pagePadding, right: 4),
      title: Text(b.name, maxLines: 1, overflow: TextOverflow.ellipsis),
      subtitle: Text(
        [
          day == null ? e.occurredOn : perkShortDay(day),
          e.count > 1 ? '$what ×${e.count}' : what,
          // 只有计额度的那种才写价值（和回本一个算法）：先领再用的「领了」不算钱，「用了」才算。
          if (e.kind == countedKind(b) && unit.known) Money.format(unit.cents * e.count),
        ].join(' · '),
        style: Theme.of(context).textTheme.bodySmall?.copyWith(fontFeatures: const [FontFeature.tabularFigures()]),
      ),
      trailing: IconButton(
        key: ValueKey('event-delete-${e.id}'),
        tooltip: '删掉这条',
        icon: const Icon(Icons.delete_outline),
        onPressed: () => deleteCheckIn(context, ref, e),
      ),
    );
  }

  /// 值后面跟一个「AI 推断」小点（这几个字段里有还没确认的时候）。
  Widget _withDot(Membership m, Widget value, List<String> fields) {
    final pending = inferredOf(m.origin, fields);
    if (pending.isEmpty) return value;
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Flexible(child: value),
        AiInferredDot(
          key: ValueKey('ai-dot-${pending.first}'),
          fields: pending,
          origin: m.origin,
          onConfirm: (ref, origin) => ref.read(perksRepoProvider).updateMembership(m.id, {'origin': origin}),
          onEdit: () => context.push('/assets/memberships/${m.id}/edit'),
        ),
      ],
    );
  }

  /// 明细：只列填过的、抬头没说过的。
  List<Widget> _info(BuildContext context, LedgerData data, Membership m, PerkTerm effective) {
    String? span(String? from, String? until) => switch ((from, until)) {
      (null, null) => null,
      (final from?, null) => '$from 起',
      (null, final until?) => '至 $until',
      (final from?, final until?) => '$from 至 $until',
    };
    // 到期前就续上了：眼下还在跑的是上一期，存的那一期写成「下一期」。
    final running = effective.nextStart != null && effective.start != null && effective.end != null;
    final term = running
        ? span(Dates.isoDate(effective.start!), Dates.isoDate(effective.end!))
        : span(m.termStartOn, m.expiresOn);
    final source = data.benefit(m.sourceBenefitId);
    final sourceCard = source == null ? null : data.membership(source.membershipId);
    final fee = feeLabel(m);
    final renewal = m.autoRenew == 'unknown' ? null : Membership.autoRenewLabels[m.autoRenew];
    final paid = m.termPaidCents;

    return [
      if (term != null) InfoRow('本期', _withDot(m, InfoText(term), const ['termStartOn'])),
      if (running) InfoRow('下一期', InfoText(span(m.termStartOn, m.expiresOn)!), key: const ValueKey('membership-next-term')),
      if (fee != null || renewal != null)
        InfoRow(
          fee == null ? '续费' : '费用',
          _withDot(m, InfoText([?fee, ?renewal].join(' · ')), const ['feeCents', 'feePeriod', 'autoRenew']),
        ),
      // 和续费价一样就不用再说一遍。
      if (paid != null && paid != m.feeCents) InfoRow('本期实付', InfoText(paid == 0 ? '免费' : Money.format(paid))),
      if (m.remindDays case final days?) InfoRow('到期提醒', InfoText(days == 0 ? '不提醒' : '提前 $days 天')),
      if (m.kind == 'credit_card' && m.accountId != null)
        InfoRow('关联账户', InfoText(data.account(m.accountId)?.name ?? '账户已删除')),
      if (source != null)
        if (sourceCard == null)
          InfoRow('来自', InfoText('已删除的卡 · ${source.name}'))
        else
          InfoLinkRow(
            '来自',
            key: const ValueKey('membership-source'),
            text: '${sourceCard.title} · ${source.name}',
            // 宽屏右栏里就地换成那张卡，不盖一整页上来。
            onTap: () => widget.embedded
                ? ref.read(selectedMembershipProvider.notifier).state = sourceCard.id
                : context.push('/assets/memberships/${sourceCard.id}'),
          ),
      if (m.note != null) InfoRow('备注', InfoText(m.note!)),
    ];
  }
}
