import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/providers.dart';
import '../../core/money.dart';
import '../../data/models/models.dart';
import '../../data/repos/transactions_repo.dart';
import '../funds/fund_providers.dart';
import '../widgets/widgets.dart';
import 'tx_providers.dart';

/// 流水动过之后，凡是从它算出来的都过期了：详情、列表、首页那几段、看板、板块和账户各自的那几笔。
/// 没在屏上的不会真去取，所以不用挑着刷。
///
/// 收 [ProviderContainer] 而不是 `ref`：「撤销」往往在原来的页面关掉以后才点。
void refreshTxViews(ProviderContainer container) {
  container.invalidate(txDetailProvider);
  refreshTxLists(container);
}

/// 同上，但不动正开着的那一笔：人可能正改到一半，底下的原值换了，没动过的也会变成「改过」。
void refreshTxLists(ProviderContainer container) => container
  ..invalidate(txListProvider)
  ..invalidate(recentTxProvider)
  ..invalidate(pendingTxProvider)
  ..invalidate(failedUploadsProvider)
  ..invalidate(accountTxProvider)
  ..invalidate(fundStatsProvider)
  ..invalidate(fundTrendProvider)
  ..invalidate(statsProvider);

/// 记、改、删一笔旧账，余额却没动时接在后面说的话（见 [Transaction.balanceHeld]）。
const String balanceHeldNote = '账户余额是后来填准的，没再动它';

/// 存好之后说的那句话。[done] 是「已记下 ¥35.00」「已确认」；早就记过的不这么说，替下了自动记的也说清楚。
String savedText(Transaction saved, String done) {
  String named(TxRef tx, String other) => tx.name.isEmpty ? other : '「${tx.name}」';
  return [
    if (saved.sameAs case final old?) '${named(old, '这笔钱')}已经记过了，没有再记' else done,
    if (saved.replaced case final old?) '替下了自动记的${named(old, '那笔')}',
    if (saved.balanceHeld) balanceHeldNote,
  ].join('，');
}

/// 说一声存好了。替下了自动记的，或者早就记过、没有再记：多半就是同一笔；真是两笔的，这里一下就能都留。
void showSaved(
  ProviderContainer container,
  ScaffoldMessengerState messenger,
  TransactionsRepo repo,
  Transaction saved,
  String text,
) {
  if (saved.replaced == null && saved.sameAs == null) {
    messenger.showSnackBar(SnackBar(content: Text(text)));
    return;
  }
  showActionSnackBar(
    messenger,
    SnackBar(
      content: Text(text),
      action: SnackBarAction(
        label: '两笔都留',
        onPressed: () => undoTx(
          container,
          messenger,
          () => repo.restore(saved.replaced?.id ?? saved.id),
          done: '两笔都留着了',
          failed: '没留成',
        ),
      ),
    ),
  );
}

/// 删一笔：立刻删，底部留一个「撤销」。删不掉就抛，由页面说明。
Future<void> deleteTxWithUndo(BuildContext context, WidgetRef ref, Transaction tx) async {
  final container = ProviderScope.containerOf(context, listen: false);
  final messenger = ScaffoldMessenger.of(context);
  final repo = ref.read(transactionsRepoProvider);
  late final ({Future<void> Function() undo, bool balanceHeld}) deleted;
  final offline = await wentToOutbox(repo, () async => deleted = await repo.deleteWithUndo(tx.id));
  refreshTxViews(container);
  final what = tx.needsAmount ? '这笔' : ' ${Money.format(tx.amountCents, currency: tx.currency)}';
  showActionSnackBar(
    messenger,
    SnackBar(
      content: Text(
        ['已删除$what', if (offline) '联网后同步' else if (deleted.balanceHeld) balanceHeldNote].join('，'),
      ),
      action: SnackBarAction(
        label: '撤销',
        onPressed: () => undoTx(container, messenger, deleted.undo, done: '已恢复$what'),
      ),
    ),
  );
}

/// 待确认的一次全确认掉，拿不准的留着（见 [TransactionsRepo.confirmAll]）。没做成就抛，由页面说明。
Future<void> confirmAllPending(BuildContext context, WidgetRef ref) async {
  final container = ProviderScope.containerOf(context, listen: false);
  final messenger = ScaffoldMessenger.of(context);
  final (:confirmed, :left) = await ref.read(transactionsRepoProvider).confirmAll();
  refreshTxViews(container);
  messenger
    ..hideCurrentSnackBar()
    ..showSnackBar(SnackBar(content: Text(_confirmedText(confirmed, left))));
}

String _confirmedText(int confirmed, int left) => switch ((confirmed, left)) {
  (0, 0) => '没有待确认的了',
  (_, 0) => '确认了 $confirmed 笔',
  (0, _) => '这 $left 笔拿不准，点进去看一眼',
  _ => '确认了 $confirmed 笔，剩下 $left 笔拿不准，点进去看一眼',
};

/// 「撤销」「两笔都留」这类 SnackBar 动作的执行：做完刷新，不成就说为什么。
Future<void> undoTx(
  ProviderContainer container,
  ScaffoldMessengerState messenger,
  Future<void> Function() action, {
  required String done,
  String failed = '没撤销成',
}) async {
  String message;
  try {
    await action();
    refreshTxViews(container);
    message = done;
  } catch (error) {
    message = '$failed：${describeError(error)}';
  }
  messenger
    ..hideCurrentSnackBar()
    ..showSnackBar(SnackBar(content: Text(message)));
}
