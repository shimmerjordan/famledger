import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/providers.dart';
import '../../app/theme.dart';
import '../../core/dates.dart';
import '../../core/money.dart';
import '../../data/api/api_client.dart';
import '../../data/models/models.dart';
import '../../data/repos/ledger_repo.dart';
import '../widgets/widgets.dart';

export '../widgets/readable.dart' show readableInsets;

const Map<String, IconData> kAssetCategoryIcons = {
  'digital': Icons.devices_other_outlined,
  'appliance': Icons.kitchen_outlined,
  'furniture': Icons.chair_outlined,
  'clothing': Icons.checkroom_outlined,
  'vehicle': Icons.directions_car_outlined,
  'luxury': Icons.shopping_bag_outlined,
  'jewelry': Icons.diamond_outlined,
  'sports': Icons.sports_basketball_outlined,
  'other': Icons.inventory_2_outlined,
};

IconData assetCategoryIcon(String category) =>
    kAssetCategoryIcons[category] ?? Icons.inventory_2_outlined;

/// 圆底图标，和流水行的类别图标一个样子。
class AssetAvatar extends StatelessWidget {
  const AssetAvatar(this.icon, {super.key, this.muted = false});

  final IconData icon;

  /// 退役/卖出/清仓的，退到背景里。
  final bool muted;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final color = muted ? scheme.onSurfaceVariant : scheme.primary;
    return Container(
      width: 40,
      height: 40,
      alignment: Alignment.center,
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.12),
        shape: BoxShape.circle,
      ),
      child: Icon(icon, size: 20, color: color),
    );
  }
}

enum TagTone { neutral, warning }

/// 行内小标签：「闲置」「手动价」「行情过期」。
class TagLabel extends StatelessWidget {
  const TagLabel(this.text, {super.key, this.tone = TagTone.neutral});

  final String text;
  final TagTone tone;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final ledger = LedgerColors.of(context);
    final warning = tone == TagTone.warning;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
      decoration: BoxDecoration(
        color: warning ? ledger.warningContainer : ledger.surface3,
        borderRadius: BorderRadius.circular(LedgerShapes.chip - 2),
      ),
      child: Text(
        text,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: theme.textTheme.labelSmall?.copyWith(
          color: warning
              ? theme.colorScheme.onSurface
              : theme.colorScheme.onSurfaceVariant,
        ),
      ),
    );
  }
}

/// 资产 tab 每一段顶上的小结：「估值合计 ¥42,285.10」一行 + 下面一两行小字。
///
/// 故意不用大字：净资产条已经是这一页唯一的大数字，四段再各顶一个 36sp 的合计，
/// 手机上首屏四分之一都是数字、列表反而看不见（DESIGN.md「一屏一个英雄指标」）。
class SegmentSummary extends StatelessWidget {
  const SegmentSummary({
    super.key,
    required this.label,
    required this.value,
    this.lines = const [],
    this.action,
    this.children = const [],
  });

  final String label;

  /// 通常是 [MoneyText]（`MoneySize.title`）；加载中传骨架。
  final Widget value;

  /// 下面的小字，一行一条。
  final List<Widget> lines;

  /// 第一行右边的一个图标按钮（例如「刷新行情」）。它有 48 高，叠在这一行上面、不占行高，
  /// 不然有按钮的那一段比别的段松一截；图标的右缘和下面列表的金额对齐。
  final Widget? action;

  /// 小字之后再接的东西（提示、错误）。
  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final content = Padding(
      padding: const EdgeInsets.fromLTRB(
        LedgerLayout.pagePadding,
        LedgerLayout.itemGap,
        LedgerLayout.pagePadding,
        LedgerLayout.itemGap,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Text(label, style: theme.textTheme.bodySmall),
              const SizedBox(width: 8),
              Flexible(child: value),
              if (action != null) const SizedBox(width: 40),
            ],
          ),
          for (final line in lines) ...[const SizedBox(height: 2), line],
          ...children,
        ],
      ),
    );
    if (action == null) return content;
    return Stack(
      children: [
        // 撑满整行，按钮才贴得到右边。
        SizedBox(width: double.infinity, child: content),
        Positioned(top: 2, right: LedgerLayout.pagePadding - 12, child: action!),
      ],
    );
  }
}

/// 宽屏右栏里嵌一整页（带自己 AppBar 的详情页）：把 MediaQuery 的宽度改成栏宽，页面里的
/// widthClassOf 才按「窄」排版，不会在 420 宽里再分两栏；顶部安全区也去掉（外层顶栏已经让过了）。
/// 详情页自己的 push / go 照常走根 navigator，编辑表单仍是整屏打开。
class DetailPane extends StatelessWidget {
  const DetailPane({super.key, required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, box) {
      final mq = MediaQuery.of(context);
      return MediaQuery(
        data: mq.copyWith(
          size: Size(box.maxWidth, mq.size.height),
          padding: mq.padding.copyWith(top: 0),
          viewPadding: mq.viewPadding.copyWith(top: 0),
        ),
        child: child,
      );
    },
  );
}

/// 列表里的 id 不在了（删了、归档了）就退回第一条；画完这一帧再写回 provider（build 里不能改 provider）。
void pinSelection(WidgetRef ref, StateProvider<String?> provider, String? shown) {
  WidgetsBinding.instance.addPostFrameCallback((_) {
    if (!ref.context.mounted) return;
    final selected = ref.read(provider.notifier);
    if (selected.state != shown) selected.state = shown;
  });
}

/// 「¥16.43/天」。分以下四舍五入，只在展示时做。
class DailyMoney extends StatelessWidget {
  const DailyMoney(
    this.cents, {
    super.key,
    this.size = MoneySize.body,
    this.signed = false,
    this.muted = false,
    this.currency = 'CNY',
  });

  final double cents;
  final MoneySize size;
  final bool signed;
  final bool muted;
  final String currency;

  @override
  Widget build(BuildContext context) {
    final whole = cents.round();
    return Text.rich(
      TextSpan(
        children: [
          TextSpan(
            text: Money.format(whole, signed: signed, currency: currency),
            style: MoneyText.styleFor(context, whole, signed: signed, size: size, muted: muted),
          ),
          TextSpan(text: '/天', style: Theme.of(context).textTheme.bodySmall),
        ],
      ),
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
    );
  }
}

String dailyLabel(double cents, {bool signed = false, String currency = 'CNY'}) =>
    '${Money.format(cents.round(), signed: signed, currency: currency)}/天';

/// 列表行第二行：「估值 ¥5,895.88 · −2%」；较原价不到 1%（或原价 0）只写估值。
String assetValueLine(Asset asset, DateTime now) {
  final value = currentValue(asset, now);
  final change = valueChangeLabel(value, asset.priceCents);
  final head = '估值 ${Money.format(value, currency: asset.currency)}';
  return change == null ? head : '$head · $change';
}

/// 详情页里的一行「名目 …… 数」。值折成几行时，名目跟着第一行。
class InfoRow extends StatelessWidget {
  const InfoRow(this.label, this.value, {super.key});

  final String label;
  final Widget value;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.symmetric(
      horizontal: LedgerLayout.pagePadding,
      vertical: 8,
    ),
    child: Row(
      crossAxisAlignment: CrossAxisAlignment.baseline,
      textBaseline: TextBaseline.alphabetic,
      children: [
        _InfoLabel(label),
        const SizedBox(width: LedgerLayout.pagePadding),
        Expanded(
          child: Align(alignment: Alignment.centerRight, child: value),
        ),
      ],
    ),
  );
}

/// 能点开的一行：「买入那笔支出 ›」。整行都是热区。
class InfoLinkRow extends StatelessWidget {
  const InfoLinkRow(this.label, {super.key, this.text, required this.onTap});

  final String label;

  /// 点开的是谁；名目已经说清楚就不用写。
  final String? text;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) => InkWell(
    onTap: onTap,
    child: ConstrainedBox(
      constraints: const BoxConstraints(minHeight: 48),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: LedgerLayout.pagePadding, vertical: 8),
        child: Row(
          children: [
            _InfoLabel(label),
            const SizedBox(width: LedgerLayout.pagePadding),
            Expanded(
              child: Align(
                alignment: Alignment.centerRight,
                child: text == null ? null : InfoText(text!),
              ),
            ),
            Icon(Icons.chevron_right, size: 20, color: Theme.of(context).colorScheme.onSurfaceVariant),
          ],
        ),
      ),
    ),
  );
}

class _InfoLabel extends StatelessWidget {
  const _InfoLabel(this.text);

  final String text;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Text(
      text,
      style: theme.textTheme.bodyMedium?.copyWith(color: theme.colorScheme.onSurfaceVariant),
    );
  }
}

/// 文字写成的值（「¥88.00/年 · 自动续费」）。一行放得下就贴右边；放不下（长备注、大字号）整段折行，行首对齐。
class InfoText extends StatelessWidget {
  const InfoText(this.text, {super.key});

  final String text;

  @override
  Widget build(BuildContext context) => Text(
    text,
    textWidthBasis: TextWidthBasis.longestLine,
    style: Theme.of(context).textTheme.bodyMedium?.copyWith(fontFeatures: const [FontFeature.tabularFigures()]),
  );
}

/// `YYYY-MM-DD` → 本地那天 0 点（给日期选择器用）。
DateTime? localDate(String? day) {
  final d = parseDay(day);
  return d == null ? null : DateTime(d.year, d.month, d.day);
}

/// 选一天，最晚到今天：还没发生的事不记账（服务端也拦）。
Future<DateTime?> pickPastDay(
  BuildContext context, {
  required DateTime initial,
  DateTime? first,
  String? help,
}) {
  final now = DateTime.now();
  final last = DateTime(now.year, now.month, now.day);
  final firstDate = first ?? DateTime(2000);
  var start = initial.isAfter(last) ? last : initial;
  if (start.isBefore(firstDate)) start = firstDate;
  return showDatePicker(
    context: context,
    initialDate: start,
    firstDate: firstDate,
    lastDate: last,
    helpText: help,
  );
}

/// 选一天，可以是将来：会员到期日、权益有效期这些本来就在前面的日子（服务端也允许）。
/// [first] / [last] 缺省是 2000 年到 2100 年底；[initial] 超出范围时夹到边上。
Future<DateTime?> pickAnyDay(
  BuildContext context, {
  required DateTime initial,
  DateTime? first,
  DateTime? last,
  String? help,
}) {
  final firstDate = first ?? DateTime(2000);
  final lastDate = last ?? DateTime(2100, 12, 31);
  var start = DateTime(initial.year, initial.month, initial.day);
  if (start.isBefore(firstDate)) start = firstDate;
  if (start.isAfter(lastDate)) start = lastDate;
  return showDatePicker(
    context: context,
    initialDate: start,
    firstDate: firstDate,
    lastDate: lastDate,
    helpText: help,
  );
}

/// 日期按钮：显示「今天 / 9月12日 周五」，点开日历。
class DayButton extends StatelessWidget {
  const DayButton({super.key, required this.day, required this.onPressed});

  final DateTime day;
  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) => SizedBox(
    width: double.infinity,
    child: OutlinedButton.icon(
      onPressed: onPressed,
      icon: const Icon(Icons.today_outlined, size: 18),
      label: Text(Dates.dayLabel(day)),
    ),
  );
}

/// 表单底部：行内错误 + 主按钮。
class FormSubmit extends StatelessWidget {
  const FormSubmit({
    super.key,
    required this.label,
    required this.busy,
    required this.onPressed,
    this.error,
  });

  final String label;
  final bool busy;
  final VoidCallback onPressed;
  final String? error;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.fromLTRB(
        LedgerLayout.pagePadding,
        LedgerLayout.itemGap,
        LedgerLayout.pagePadding,
        0,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (error != null) ...[
            Text(
              error!,
              style: theme.textTheme.bodyMedium?.copyWith(
                color: theme.colorScheme.error,
              ),
            ),
            const SizedBox(height: LedgerLayout.itemGap),
          ],
          FilledButton(
            onPressed: busy ? null : onPressed,
            child: busy
                ? const SizedBox(
                    width: 18,
                    height: 18,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                : Text(label),
          ),
        ],
      ),
    );
  }
}

/// 同步失败的横幅（同基金页：下拉失败要看得见，不能只让圈圈转完）。
class SyncErrorBanner extends ConsumerStatefulWidget {
  /// key 是定死的：上面多一行少一行（断网提示）时，列表还认得是这一条，[_outdated] 不会丢。
  const SyncErrorBanner({required this.error, required this.onRetry, this.silent = false})
    : super(key: const ValueKey('sync-error'));

  final Object? error;
  final VoidCallback onRetry;

  /// 这一屏上别处已经说了连不上，就不再说一遍。
  final bool silent;

  @override
  ConsumerState<SyncErrorBanner> createState() => _SyncErrorBannerState();
}

class _SyncErrorBannerState extends ConsumerState<SyncErrorBanner> {
  /// 这次没成之后又同步上了（改完一笔、回到前台那次）：这句过时了。
  bool _outdated = false;

  @override
  void didUpdateWidget(SyncErrorBanner old) {
    super.didUpdateWidget(old);
    if (!identical(old.error, widget.error)) _outdated = false;
  }

  @override
  Widget build(BuildContext context) {
    ref.listen(ledgerProvider, (_, next) {
      if (next.hasValue && widget.error != null && !_outdated) setState(() => _outdated = true);
    });
    final error = widget.error;
    if (error == null || _outdated || widget.silent) return const SizedBox.shrink();
    return InlineError(
      message: '同步失败：${describeError(error)}',
      onRetry: widget.onRetry,
      padding: const EdgeInsets.fromLTRB(
        LedgerLayout.pagePadding,
        LedgerLayout.itemGap,
        LedgerLayout.pagePadding,
        0,
      ),
    );
  }
}

/// 默认基金（没有就 null，交给服务端兜底）。
String? defaultFundId(LedgerData ledger) {
  for (final fund in ledger.activeFunds) {
    if (fund.isDefault) return fund.id;
  }
  return null;
}

/// 表单里的金额输入：空 = null，填错 = -1（调用方据此给行内提示）。
int? parseMoneyField(String text) {
  final t = text.trim();
  if (t.isEmpty) return null;
  final cents = Money.tryParse(t);
  return cents == null || cents < 0 ? -1 : cents;
}

/// 表单里的百分数：空 = null（跟随类别），填错或超出 0~[maxBp] 基点 = -1。`12.5`、`12.5%` 都认。
int? parsePercentBp(String text, {required int maxBp}) {
  final t = text.replaceAll('%', '').replaceAll('％', '').trim();
  if (t.isEmpty) return null;
  final pct = double.tryParse(t);
  if (pct == null || !pct.isFinite || pct < 0) return -1;
  final bp = (pct * 100).round();
  return bp > maxBp ? -1 : bp;
}

/// 开仓、加减仓、记物品、卖物品失败时给用户的话。
///
/// 这几个请求都带 clientId，服务端认得出重发（`server/src/lib/idempotency.js`）。
/// 「同时记一笔」时发现这笔钱付款那会儿就记过了（抓到的通知、导进来的账单）：认的是那一笔。
const String alreadyOnBooks = '这笔钱之前已经在账上，没有重复记';

/// 请求可能已经送到（超时、半路断线）时要说清楚：不确定记上没有，但再点一次不会重复记 ——
/// 否则用户对着「请求超时」只能猜，猜错了就是一笔记两遍。
String describeWriteError(Object error) {
  if (error is ApiException && error.maybeSent) {
    return '没等到服务器回应，不确定记上没有。再点一次也不会重复记。';
  }
  return describeError(error);
}
