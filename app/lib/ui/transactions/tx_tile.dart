import 'package:flutter/material.dart';

import '../../app/theme.dart';
import '../../capture/merchant_memory.dart' show shopLabel;
import '../../core/dates.dart';
import '../../data/models/models.dart';
import '../../data/repos/ledger_repo.dart';
import '../widgets/widgets.dart';

/// 一行流水：类别图标（染板块色）+ 商户/类别 + 板块·账户·时间 + 金额。
///
/// 故意不是 `ConsumerWidget`：名字由调用方从 [LedgerData] 里解出来传进来，
/// 长列表里每行都去 watch 一次 provider 不划算，测试也能直接构造。
class TxTile extends StatelessWidget {
  const TxTile({
    super.key,
    required this.tx,
    this.ledger,
    this.onTap,
    this.dated = false,
    this.aboutId,
    this.trailingBelow,
  });

  final Transaction tx;

  /// 用来把 fundId/categoryId 翻成名字与颜色；为 null 就只显示金额与时间。
  final LedgerData? ledger;

  final VoidCallback? onTap;

  /// 这个列表没按天分组（首页最近流水、板块和账户的往来、挑一笔流水）：写上是哪天的，今天的写几点。
  final bool dated;

  /// 这一页说的就是它（板块或账户的 id），行里不再念一遍名字。
  final String? aboutId;

  /// 金额下面再挂一行（例如「92% 可信 · 来自支付宝」）。
  final Widget? trailingBelow;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final data = ledger;
    final fund = data?.fund(tx.fundId);
    final toFund = data?.fund(tx.toFundId);
    final category = data?.category(tx.categoryId);
    final account = data?.account(tx.accountId);
    final toAccount = data?.account(tx.toAccountId);
    // 没有基金的流水不借用别人的身份色，用中性色。
    final index = fund == null ? -1 : (data?.fundIndex(fund.id) ?? 0);
    final color = fund == null
        ? theme.colorScheme.onSurfaceVariant
        : fundColorOf(context, fund, index < 0 ? 0 : index);
    // 金额下面的小标：状态（待上传 / 待确认 / 疑似重复 / 已作废）和「不计余额」可以并列。
    final badges = <Widget>[
      if (tx.pendingSync)
        TxStatusBadge.offline()
      else if (tx.status != 'confirmed')
        TxStatusBadge(status: tx.status),
      if (tx.offBalance) TxStatusBadge.offBalance(),
    ];

    return ListTile(
      onTap: onTap,
      // 48dp 触控目标（ListTile 默认高度已经够，这里只保证紧凑模式也不缩）。
      minVerticalPadding: 12,
      contentPadding: const EdgeInsets.symmetric(
        horizontal: LedgerLayout.pagePadding,
        vertical: 4,
      ),
      leading: CategoryIcon(
        tx.isTransfer ? 'swap_horiz' : category?.icon,
        background: true,
        color: color,
      ),
      title: Text(
        _title(category, toFund, toAccount),
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: theme.textTheme.bodyLarge,
      ),
      subtitle: _Subtitle(
        tx: tx,
        fundName: fund?.id == aboutId ? null : fund?.name,
        fundColor: color,
        accountName: account?.id == aboutId ? null : account?.name,
        dated: dated,
      ),
      trailing: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        crossAxisAlignment: CrossAxisAlignment.end,
        mainAxisSize: MainAxisSize.min,
        children: [
          TxAmount(tx),
          // 状态小标挂在金额下面，不挤副标题：副标题里「基金 · 账户 · 时间」本来就只有一行的地方，
          // 再塞一个标签，时间就被截成「15:…」。
          if (trailingBelow != null) ...[
            const SizedBox(height: 2),
            trailingBelow!,
          ] else if (badges.isNotEmpty) ...[
            const SizedBox(height: 2),
            Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                for (var i = 0; i < badges.length; i++) ...[
                  if (i > 0) const SizedBox(width: 4),
                  badges[i],
                ],
              ],
            ),
          ],
        ],
      ),
    );
  }

  /// 标题优先说「谁收了钱」，没有商户就退回类别名，再退回类型。
  String _title(TxCategory? category, Fund? toFund, Account? toAccount) {
    final merchant = shopLabel(tx.merchant);
    if (merchant.isNotEmpty) return merchant;
    if (tx.isTransfer) {
      final to = toFund?.name ?? toAccount?.name;
      return to == null ? '转账' : '转入 $to';
    }
    if (category != null) return category.name;
    final note = tx.note;
    if (note != null && note.isNotEmpty) return note;
    return tx.typeLabel;
  }
}

/// 这笔多少钱：按它自己的币种显示（美元户的就是 $），「换算」时折过去。通知里没写多少的直说，不写成 ¥0.00。
class TxAmount extends StatelessWidget {
  const TxAmount(this.tx, {super.key});

  final Transaction tx;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final muted = theme.colorScheme.onSurfaceVariant;
    if (tx.needsAmount) return Text('没写金额', style: theme.textTheme.bodyMedium?.copyWith(color: muted));
    return MultiCurrencyAmount(
      tx.isExpense ? -tx.amountCents : tx.amountCents,
      currency: tx.currency,
      signed: tx.isIncome,
      color: tx.status == 'void' ? muted : null,
    );
  }
}

class _Subtitle extends StatelessWidget {
  const _Subtitle({
    required this.tx,
    required this.fundColor,
    required this.dated,
    this.fundName,
    this.accountName,
  });

  final Transaction tx;
  final String? fundName;
  final Color fundColor;
  final String? accountName;
  final bool dated;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    // 一行放不下从后面省：按天分了组的，几点最不要紧；没分组的，哪天比哪个账户要紧。
    final parts = <String>[
      if (dated) Dates.whenLabel(tx.occurredAt),
      if (accountName != null) accountName!,
      if (!dated) Dates.timeLabel(tx.occurredAt),
    ];
    final style = theme.textTheme.bodySmall;
    // 一整段富文本、一个省略号：之前基金名和「账户 · 时间」是两个 Flexible，各占一半宽，
    // 基金名短也不让出空间，「15:17」就被截成「15:…」。
    return Padding(
      padding: const EdgeInsets.only(top: 2),
      child: Text.rich(
        TextSpan(
          children: [
            if (fundName != null) ...[
              WidgetSpan(
                alignment: PlaceholderAlignment.middle,
                child: Padding(
                  padding: const EdgeInsets.only(right: 6),
                  child: FundDot(color: fundColor),
                ),
              ),
              TextSpan(text: fundName),
              if (parts.isNotEmpty) const TextSpan(text: ' · '),
            ],
            TextSpan(text: parts.join(' · ')),
          ],
        ),
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: style,
      ),
    );
  }
}

/// 状态小标：待确认 / 疑似重复 / 已作废 / 待上传 / 不计余额。
class TxStatusBadge extends StatelessWidget {
  const TxStatusBadge({super.key, required this.status});

  factory TxStatusBadge.offline({Key? key}) =>
      TxStatusBadge(key: key, status: 'offline');

  /// 「不计入账户余额」的流水（账单导入进来的那种）：中性色，不是要处理的状态。
  factory TxStatusBadge.offBalance({Key? key}) =>
      TxStatusBadge(key: key, status: 'offBalance');

  final String status;

  static const Map<String, String> _labels = {
    'pending': '待确认',
    'duplicate': '疑似重复',
    'void': '已作废',
    'offline': '待上传',
    'offBalance': '不计余额',
  };

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final ledger = LedgerColors.of(context);
    final (bg, fg) = switch (status) {
      'pending' || 'offline' => (ledger.warningContainer, theme.colorScheme.onSurface),
      'duplicate' => (theme.colorScheme.errorContainer, theme.colorScheme.onErrorContainer),
      _ => (ledger.surface3, theme.colorScheme.onSurfaceVariant),
    };
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(LedgerShapes.chip),
      ),
      child: Text(
        _labels[status] ?? status,
        style: theme.textTheme.labelSmall?.copyWith(color: fg),
      ),
    );
  }
}
