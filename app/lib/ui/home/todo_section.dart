import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../app/providers.dart';
import '../../app/theme.dart';
import '../../capture/merchant_memory.dart' show shopLabel;
import '../../capture/pipeline.dart' show kTransferNote;
import '../../core/dates.dart';
import '../../core/money.dart';
import '../../data/models/models.dart';
import '../../data/repos/backup_repo.dart';
import '../../data/repos/ledger_repo.dart';
import '../../data/repos/transactions_repo.dart';
import '../../platform/capture_channel.dart';
import '../../platform/capture_providers.dart';
import '../assets/asset_providers.dart';
import '../perks/perk_actions.dart';
import '../perks/perk_alert_tile.dart';
import '../perks/perk_providers.dart';
import '../transactions/tx_actions.dart';
import '../transactions/tx_providers.dart';
import '../transactions/tx_source.dart';
import '../transactions/tx_tile.dart';
import '../widgets/widgets.dart';

/// 行尾是 48dp 的按钮：右边只留 4，图标的右缘正好落在页边距上。
const EdgeInsets _rowPadding = EdgeInsets.only(left: LedgerLayout.pagePadding, right: 4);

/// 首页「待处理」：拿不准的、快出事的、认出来的，一行一件事；没有事就整段不出现。
///
/// 从急到缓：没传上去的、备份没成的、自动记账没开的（不说就丢了、漏了）→ 待确认（最多三行）→ 预算 → 会员 →
/// 认出来的固定收支。
/// 说的都是「现在」，和首页正在看哪个月无关。
class TodoSection extends ConsumerStatefulWidget {
  const TodoSection({super.key});

  @override
  ConsumerState<TodoSection> createState() => _TodoSectionState();
}

class _TodoSectionState extends ConsumerState<TodoSection> {
  /// 待确认、其余的事各先露几行：首页是看一眼的地方，不是清单。
  static const int _maxShown = 3;

  /// 点过勾的那几条：服务端列表还没回来之前先拿掉，免得按钮点完没反应（离线时那次确认压根没发出去）。
  final Set<String> _confirmed = {};
  final Set<String> _busy = {};
  final Map<String, String> _errors = {};

  /// 总览里的笔数是哪一份数的、那之后又点了几个勾：新的一份取回来就按新的算，「还有 N 笔」才不会跳来跳去。
  StatsOverview? _counted;
  int _sinceCounted = 0;

  bool _confirmingAll = false;
  String? _allError;
  bool _expanded = false;

  @override
  Widget build(BuildContext context) {
    final data = ref.watch(ledgerProvider).valueOrNull;
    final stats = ref.watch(statsProvider(Dates.currentMonth())).valueOrNull;
    if (!identical(stats, _counted)) {
      _counted = stats;
      _sinceCounted = 0;
    }

    final pending = [
      for (final tx in ref.watch(pendingTxProvider).valueOrNull ?? const <Transaction>[])
        if (!_confirmed.contains(tx.id)) tx,
    ];
    // 列表取不到时也靠总览知道还有几笔。
    final total = math.max((stats?.pendingCount ?? 0) - _sinceCounted, pending.length);
    final shown = pending.take(_maxShown).toList();
    final rest = total - shown.length;
    // 全是拿不准的（没写金额、没类别……）就不给：点了也确认不了一笔。
    final canConfirmAll = total > 1 && (total > pending.length || !pending.every(TransactionsRepo.needsLook));

    final others = <Widget>[..._budgets(data, stats), ..._perks(data), ?_suggestions()];
    // 只藏一件就不藏了：「还有 1 件」那一行照样占地方。
    final folded = !_expanded && others.length > _maxShown + 1;

    final rows = <Widget>[
      ?_failedUploads(),
      ?_failedBackup(),
      ?_captureOff(),
      for (final tx in shown)
        _PendingRow(
          tx: tx,
          ledger: data,
          busy: _busy.contains(tx.id),
          error: _errors[tx.id],
          onConfirm: () => _confirm(tx),
        ),
      if (rest > 0)
        _TodoRow(
          key: const ValueKey('todo-more-pending'),
          title: shown.isEmpty ? '$rest 笔待确认' : '还有 $rest 笔待确认',
          onTap: _openPending,
        ),
      ...(folded ? others.take(_maxShown) : others),
      if (folded)
        _TodoRow(
          key: const ValueKey('todo-more'),
          title: '还有 ${others.length - _maxShown} 件',
          trailing: Icons.expand_more,
          onTap: () => setState(() => _expanded = true),
        ),
    ];

    final body = rows.isEmpty
        ? const SizedBox(width: double.infinity)
        : Column(
            key: const ValueKey('home-todo'),
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              SectionHeader(
                '待处理',
                trailing: !canConfirmAll
                    ? null
                    : TextButton(
                        key: const ValueKey('todo-confirm-all'),
                        onPressed: _confirmingAll ? null : _confirmAll,
                        child: const Text('全部确认'),
                      ),
              ),
              if (_allError != null)
                InlineError(
                  message: _allError!,
                  onRetry: _confirmAll,
                  padding: const EdgeInsets.fromLTRB(LedgerLayout.pagePadding, 0, LedgerLayout.pagePadding, 8),
                ),
              ...rows,
              const SizedBox(height: LedgerLayout.groupGap),
            ],
          );
    // 做完一件收一行：高度跟着收，别一下子跳上来。系统关了动画就直接画。
    if (MediaQuery.disableAnimationsOf(context)) return body;
    return AnimatedSize(
      duration: const Duration(milliseconds: 200),
      curve: Easing.emphasizedDecelerate,
      alignment: Alignment.topCenter,
      child: body,
    );
  }

  void _openPending() {
    ref.read(txFilterProvider.notifier).state = const TxFilter(status: 'pending', limit: TxListController.pageSize);
    context.go('/transactions');
  }

  void _dismiss(String key) => ref.read(perkDismissedProvider.notifier).dismiss(key, ref.read(assetClockProvider)());

  /// 确认一笔。断网时 `confirm()` 不抛异常、只是悄悄入队，所以要看队列有没有变长。
  Future<void> _confirm(Transaction tx) async {
    if (_busy.contains(tx.id)) return;
    final container = ProviderScope.containerOf(context, listen: false);
    final messenger = ScaffoldMessenger.of(context);
    final repo = ref.read(transactionsRepoProvider);
    setState(() {
      _busy.add(tx.id);
      _errors.remove(tx.id);
    });
    try {
      final offline = await wentToOutbox(repo, () => repo.confirm(tx.id));
      if (mounted) {
        setState(() {
          _confirmed.add(tx.id);
          _sinceCounted++;
        });
      }
      // 在线确认成功不弹提示：这一行收起来、下面最近流水里出现，就是反馈。
      if (offline) {
        messenger
          ..hideCurrentSnackBar()
          ..showSnackBar(const SnackBar(content: Text('已离线保存，联网后自动上传')));
      } else {
        refreshTxViews(container);
      }
    } catch (error) {
      if (mounted) setState(() => _errors[tx.id] = '没确认成：${describeError(error)}');
    } finally {
      if (mounted) setState(() => _busy.remove(tx.id));
    }
  }

  Future<void> _confirmAll() async {
    if (_confirmingAll) return;
    setState(() {
      _confirmingAll = true;
      _allError = null;
    });
    try {
      await confirmAllPending(context, ref);
    } catch (error) {
      if (mounted) setState(() => _allError = '没确认成：${describeError(error)}');
    } finally {
      if (mounted) setState(() => _confirmingAll = false);
    }
  }

  Widget? _failedUploads() {
    final failed = ref.watch(failedUploadsProvider).valueOrNull ?? const <OutboxFailure>[];
    if (failed.isEmpty) return null;
    return _TodoRow(
      key: const ValueKey('todo-failed'),
      icon: Icons.cloud_off_outlined,
      color: Theme.of(context).colorScheme.error,
      title: '${failed.length} 笔没传上去',
      detail: '服务器没收下，点进去改好再记',
      onTap: () => context.push('/settings/server'),
    );
  }

  /// 备份是到点自己跑的，没跑成得有人告诉管理员；下一次成了自己就没了。
  Widget? _failedBackup() {
    if (!(ref.watch(sessionProvider)?.me.isAdmin ?? false)) return null;
    final run = ref.watch(backupStatusProvider).valueOrNull?.lastRun;
    if (run == null || run.ok != false) return null;
    final key = 'backup:${run.id}';
    if (ref.watch(perkDismissedProvider).contains(key)) return null;
    return _TodoRow(
      key: const ValueKey('todo-backup'),
      icon: Icons.backup_outlined,
      color: Theme.of(context).colorScheme.error,
      title: '上次备份没成',
      detail: [if (run.at case final at?) Dates.dateTimeLabel(at), '点进去看原因'].join(' · '),
      onTap: () => context.push('/settings/backup'),
      onDismiss: () => _dismiss(key),
    );
  }

  /// 能自动记账的手机上没打开，或者本来在记、现在停了、随时会停：不说的话，人会以为都在记着。
  Widget? _captureOff() {
    final state = ref.watch(captureStateProvider).valueOrNull;
    final (key, title, detail) = switch (state) {
      ListenerState.off => ('capture-off', '自动记账还没开', '打开后，支付通知一到就自己记上'),
      ListenerState.fragile => ('capture-fragile', '自动记账随时会停', '「自启动」没开，划掉后台就不记了'),
      // 停了要紧得多：收起来也只管这个月，下个月还停着就再说一次。
      ListenerState.stopped => ('capture-stopped:${Dates.currentMonth()}', '自动记账停了', '权限被系统收回了，付的钱没记上'),
      ListenerState.disconnected => (
        'capture-lost:${Dates.currentMonth()}',
        '自动记账断开了',
        ref.watch(capturePlatformProvider).isSupported ? '系统没把通知交过来，付的钱没记上' : '一个礼拜没收到付款通知，看看快捷指令还开着没有',
      ),
      ListenerState.on || null => (null, '', ''),
    };
    if (key == null || ref.watch(perkDismissedProvider).contains(key)) return null;
    return _TodoRow(
      key: const ValueKey('todo-capture'),
      icon: Icons.notifications_off_outlined,
      color: state == ListenerState.off || state == ListenerState.fragile ? null : Theme.of(context).colorScheme.error,
      title: title,
      detail: detail,
      onTap: () => context.push('/settings/capture'),
      onDismiss: () => _dismiss(key),
    );
  }

  List<Widget> _budgets(LedgerData? data, StatsOverview? stats) {
    if (data == null || stats == null) return const [];
    final dismissed = ref.watch(perkDismissedProvider);
    final alerts = stats.month.budgets.where((b) => b.isOver || b.isNear).toList()
      ..sort((a, b) => b.ratio.compareTo(a.ratio));
    final rows = <Widget>[];
    for (final b in alerts) {
      // 快到了 → 超了是另一件事，会再说一次；下个月也重新说。
      final key = 'budget:${b.scope}:${b.refId}:${Dates.currentMonth()}:${b.isOver ? 'over' : 'near'}';
      final name = b.scope == Budget.scopeFund ? data.fund(b.refId)?.name : data.category(b.refId)?.name;
      if (name == null || dismissed.contains(key)) continue;
      rows.add(
        _TodoRow(
          key: ValueKey('todo-$key'),
          icon: b.isOver ? Icons.error_outline : Icons.data_usage,
          color: b.isOver ? Theme.of(context).colorScheme.error : LedgerColors.of(context).warning,
          title: b.isOver
              ? '$name 超预算 ${Money.format(-b.remainCents, currency: stats.fx.base)}'
              : b.remainCents == 0
              ? '$name 预算用完了'
              : '$name 预算只剩 ${Money.format(b.remainCents, currency: stats.fx.base)}',
          onTap: () => context.push('/settings/budgets'),
          onDismiss: () => _dismiss(key),
        ),
      );
    }
    return rows;
  }

  /// 只看「我的」加上全家共用的，和会员权益 tab 的「待处理」同一个口径。
  List<Widget> _perks(LedgerData? data) {
    if (data == null) return const [];
    final today = localDay(ref.watch(assetClockProvider)());
    final dismissed = ref.watch(perkDismissedProvider);
    return [
      for (final alert in data.perkAlerts(today, memberId: ref.watch(perkMeProvider)))
        if (!dismissed.contains(alert.key)) PerkAlertTile(alert: alert, data: data, padding: _rowPadding),
    ];
  }

  Widget? _suggestions() {
    final dismissed = ref.watch(perkDismissedProvider);
    final found = [
      for (final s in ref.watch(recurringSuggestionsProvider).valueOrNull ?? const <RecurringSuggestion>[])
        if (!dismissed.contains('recurring:${s.key}')) s,
    ];
    if (found.isEmpty) return null;
    return _TodoRow(
      key: const ValueKey('todo-recurring'),
      icon: Icons.event_repeat,
      title: '发现 ${found.length} 笔固定收支，可以自动记',
      detail: found.map((s) => s.name).join('、'),
      onTap: () => context.push('/settings/recurring'),
      onDismiss: () {
        for (final s in found) {
          _dismiss('recurring:${s.key}');
        }
      },
    );
  }
}

/// 拿不准的是哪一点：说出来，点进去才知道改什么。
String? _doubtOf(Transaction tx) {
  if (tx.needsAmount) return '没写金额';
  if (tx.note == kTransferNote) return '疑似转账';
  if (tx.source == 'recurring') return '金额按上次估的';
  if (!tx.isTransfer && tx.categoryId == null) return '没归类';
  return null;
}

/// 待确认的一行。机器记下的每一笔都标出「有多确定、从哪来」；点整行去改，点勾就是「对」。
/// 两种没有勾，得点进去：没写金额的要补个数；「疑似转账」点一下就成了花掉的，还信用卡会把消费又算一遍。
class _PendingRow extends StatelessWidget {
  const _PendingRow({
    required this.tx,
    required this.ledger,
    required this.busy,
    required this.error,
    required this.onConfirm,
  });

  final Transaction tx;
  final LedgerData? ledger;
  final bool busy;
  final String? error;
  final VoidCallback onConfirm;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final category = ledger?.category(tx.categoryId);
    final fund = ledger?.fund(tx.fundId);
    final index = fund == null ? -1 : ledger!.funds.indexWhere((f) => f.id == fund.id);
    final merchant = shopLabel(tx.merchant);
    final doubt = _doubtOf(tx);
    void open() => context.push('/transactions/${tx.id}');
    final facts = [
      if (merchant.isNotEmpty && doubt == null && category != null) category.name,
      if ((tx.confidence ?? 0) > 0) '${(tx.confidence! * 100).round()}% 可信',
      if (tx.source != 'recurring' && tx.source != 'manual') '来自${txSourceName(tx)}',
      '${Dates.shortDay(tx.occurredAt)} ${Dates.timeLabel(tx.occurredAt)}',
    ].join(' · ');
    return ListTile(
      key: ValueKey('todo-tx-${tx.id}'),
      contentPadding: _rowPadding,
      leading: CategoryIcon(
        tx.isTransfer ? 'swap_horiz' : category?.icon,
        background: true,
        color: fund == null ? scheme.onSurfaceVariant : fundColorOf(context, fund, index < 0 ? 0 : index),
      ),
      title: Row(
        children: [
          Expanded(
            child: Text(
              merchant.isNotEmpty ? merchant : category?.name ?? tx.typeLabel,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
          ),
          if (!tx.needsAmount) ...[const SizedBox(width: 8), TxAmount(tx)],
        ],
      ),
      subtitle: error != null
          ? Text(error!, style: theme.textTheme.bodySmall?.copyWith(color: scheme.error))
          : Text.rich(
              TextSpan(
                children: [
                  if (doubt != null)
                    TextSpan(text: '$doubt · ', style: TextStyle(color: LedgerColors.of(context).warning)),
                  TextSpan(text: facts),
                ],
              ),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
      // 忙时转圈、再点不做事；不真的置灰：置灰的按钮不接点击，这一下会漏到整行上去打开详情。
      // 箭头也用按钮：和勾一样宽，几行的金额才对得齐。
      trailing: tx.needsAmount || tx.note == kTransferNote
          ? IconButton(tooltip: tx.needsAmount ? '补上金额' : '点开选', icon: const Icon(Icons.chevron_right), onPressed: open)
          : IconButton(
              key: ValueKey('todo-confirm-${tx.id}'),
              tooltip: '确认',
              icon: busy ? const PerkBusySpinner() : const Icon(Icons.check),
              onPressed: onConfirm,
            ),
      onTap: open,
    );
  }
}

/// 别的事一行一件：点进去处理；能放着不管的，行尾 ✕「知道了」。
class _TodoRow extends StatelessWidget {
  const _TodoRow({
    super.key,
    this.icon,
    this.color,
    required this.title,
    this.detail,
    required this.onTap,
    this.onDismiss,
    this.trailing = Icons.chevron_right,
  });

  final IconData? icon;
  final Color? color;
  final String title;
  final String? detail;
  final VoidCallback onTap;
  final VoidCallback? onDismiss;
  final IconData trailing;

  @override
  Widget build(BuildContext context) => ListTile(
    contentPadding: onDismiss == null
        ? const EdgeInsets.symmetric(horizontal: LedgerLayout.pagePadding)
        : _rowPadding,
    leading: SizedBox(width: 40, child: icon == null ? null : Icon(icon, color: color)),
    title: Text(title, maxLines: 2, overflow: TextOverflow.ellipsis),
    subtitle: detail == null ? null : Text(detail!, maxLines: 1, overflow: TextOverflow.ellipsis),
    trailing: onDismiss == null
        ? Icon(trailing, size: 20)
        : IconButton(tooltip: '知道了', icon: const Icon(Icons.close, size: 20), onPressed: onDismiss),
    onTap: onTap,
  );
}
