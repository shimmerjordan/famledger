import 'dart:math' as math;

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/providers.dart';
import '../../data/models/models.dart';
import '../../data/repos/transactions_repo.dart';

/// 首页「待处理」里的待确认：自动记账抓到但还没人点头的几笔。
final pendingTxProvider = FutureProvider.autoDispose<List<Transaction>>((
  ref,
) async {
  final page = await ref
      .watch(transactionsRepoProvider)
      .list(const TxFilter(status: 'pending', limit: 5));
  return page.items;
});

/// 首页「最近流水」：服务端最近 10 条 + 还压在 outbox 里没发出去的本地条目。
/// 待确认的在上面「待处理」里，这里不再列一遍。
final recentTxProvider = FutureProvider.autoDispose<List<Transaction>>((
  ref,
) async {
  final repo = ref.watch(transactionsRepoProvider);
  final local = await repo.pendingLocal();
  final page = await repo.list(const TxFilter(status: 'confirmed', limit: 10));
  if (local.isEmpty) return page.items;
  final ids = {for (final tx in page.items) tx.clientId};
  return [
    ...local.where((tx) => !ids.contains(tx.clientId)),
    ...page.items,
  ]..sort((a, b) => b.occurredAt.compareTo(a.occurredAt));
});

/// 断网时记下、联网后服务端没收的几笔：不说出来就等于丢了。
final failedUploadsProvider = FutureProvider.autoDispose<List<OutboxFailure>>(
  (ref) => ref.watch(transactionsRepoProvider).loadFailed(),
);

/// 单条流水（详情页）。
final txDetailProvider = FutureProvider.autoDispose
    .family<Transaction, String>(
      (ref, id) => ref.watch(transactionsRepoProvider).get(id),
    );

/// 某个账户最近的流水：债务详情的「往来」、股票账户的「最近流水」。同步到新数据就重取。
final accountTxProvider = FutureProvider.autoDispose
    .family<List<Transaction>, String>((ref, accountId) async {
      ref.watch(ledgerProvider.select((l) => l.valueOrNull?.seq));
      final page = await ref
          .watch(transactionsRepoProvider)
          .list(TxFilter(accountId: accountId, limit: 50));
      return page.items;
    });

/// 账单页的一页页流水：首屏 + 游标翻页 + 当前筛选条件。
class TxListState {
  const TxListState({
    this.items = const [],
    this.cursor,
    this.loadingMore = false,
    this.moreError,
    this.stale = false,
  });

  final List<Transaction> items;

  /// 下一页游标；为空表示到底了。
  final String? cursor;

  /// 首屏是断网时从本机缓存顶上的（见 [TransactionsRepo.list]）：页面顶上说一声。
  final bool stale;

  /// 正在加载下一页（首屏加载看外层的 `AsyncValue`）。
  final bool loadingMore;

  /// 翻页失败：首屏还在，行内提示重试就行。
  final Object? moreError;

  bool get hasMore => cursor != null && cursor!.isNotEmpty;

  TxListState copyWith({
    List<Transaction>? items,
    String? cursor,
    bool? loadingMore,
    Object? moreError,
    bool? stale,
    bool clearCursor = false,
    bool clearError = false,
  }) => TxListState(
    items: items ?? this.items,
    cursor: clearCursor ? null : (cursor ?? this.cursor),
    loadingMore: loadingMore ?? this.loadingMore,
    moreError: clearError ? null : (moreError ?? this.moreError),
    stale: stale ?? this.stale,
  );
}

/// 账单页当前的筛选条件。**独立于列表存放**：记完一笔 / 改完一笔 / 拨完款都会
/// `ref.invalidate(txListProvider)`，那只该让列表重拉，不该顺手把用户挑的条件
/// 清掉（搜索框和筛选角标还显示着旧条件，列表却已经是全部了）。
final txFilterProvider = StateProvider<TxFilter>(
  (ref) => const TxFilter(limit: TxListController.pageSize),
);

final txListProvider = AsyncNotifierProvider<TxListController, TxListState>(
  TxListController.new,
);

class TxListController extends AsyncNotifier<TxListState> {
  /// 一页 30 条：够填满一屏还能预读一点，又不至于让弱网等太久。
  static const int pageSize = 30;

  /// 服务端一次最多给这么多条。
  static const int _maxLimit = 200;

  /// 在哪个条件下翻到了第几条：重取（记了一笔、别的设备改过）时还停在那儿，别把人甩回第一页。
  TxFilter? _reachedIn;
  int _reached = 0;

  TxFilter get filter => ref.read(txFilterProvider);

  @override
  Future<TxListState> build() {
    // watch：条件一变就自动重拉第一页；invalidate 列表时条件原样还在。
    ref.watch(txFilterProvider);
    return _load();
  }

  /// 换筛选条件。改的是 [txFilterProvider]，[build] 会自己跑一遍。
  Future<void> setFilter(TxFilter filter) async {
    final next = filter.copyWith(limit: pageSize);
    ref.read(txFilterProvider.notifier).state = next;
  }

  /// 下拉刷新：保留旧内容，失败了才换成错误。
  Future<void> refresh() async {
    state = const AsyncLoading<TxListState>().copyWithPrevious(state);
    state = await AsyncValue.guard(_load);
  }

  /// 滚到底再拿一页。失败只记在 [TxListState.moreError] 里，列表不塌。
  Future<void> loadMore() async {
    final current = state.valueOrNull;
    if (current == null || !current.hasMore || current.loadingMore) return;
    final filter = this.filter;
    final loading = current.copyWith(loadingMore: true, clearError: true);
    // 翻页的工夫里列表重取过（换了条件、记了一笔）：这一页接不上了，不要。
    bool outdated() => !identical(state.valueOrNull, loading);
    state = AsyncData(loading);
    try {
      final page = await ref
          .read(transactionsRepoProvider)
          .list(filter, cursor: current.cursor);
      if (outdated()) return;
      final items = [...current.items, ...page.items];
      _reachedIn = filter;
      _reached = items.length;
      state = AsyncData(TxListState(items: items, cursor: page.nextCursor));
    } catch (error) {
      if (outdated()) return;
      state = AsyncData(current.copyWith(loadingMore: false, moreError: error));
    }
  }

  /// 第一页；条件没换过、原来往下翻过的，再一次取回到原来的地方。
  Future<TxListState> _load() async {
    final filter = this.filter;
    final repo = ref.read(transactionsRepoProvider);
    final page = await repo.list(filter);
    // 缓存顶上的那页不给游标：翻下一页要联网，联不上只会报错。
    final first = TxListState(items: page.items, cursor: page.stale ? null : page.nextCursor, stale: page.stale);
    final rest = identical(filter, _reachedIn) ? _reached - first.items.length : 0;
    if (rest <= 0 || !first.hasMore) return first;
    try {
      final more = await repo.list(filter.copyWith(limit: math.min(rest, _maxLimit)), cursor: first.cursor);
      return TxListState(items: [...first.items, ...more.items], cursor: more.nextCursor);
    } catch (_) {
      return first; // 后面的没取到：先给第一页，往下翻会接着取。
    }
  }
}

/// 一天的流水 + 当天合计（只统计已加载的那些，翻页边界上会先少后补）。
class TxDayGroup {
  const TxDayGroup({
    required this.date,
    required this.items,
    required this.expenseCents,
    required this.incomeCents,
    this.expense = const CurrencyAmounts(),
    this.income = const CurrencyAmounts(),
  });

  final DateTime date;
  final List<Transaction> items;

  /// 当天的支出 / 收入（所有币种的分直接加，只在单币种时有意义；显示用 [expense] / [income]）。
  final int expenseCents;
  final int incomeCents;

  /// 当天的支出 / 收入，按币种分开。
  final CurrencyAmounts expense;
  final CurrencyAmounts income;
}

/// 按自然日切段，顺序沿用传入的顺序（服务端已按时间倒序）。
List<TxDayGroup> groupByDay(List<Transaction> items) {
  final groups = <String, List<Transaction>>{};
  final order = <String>[];
  for (final tx in items) {
    final key = tx.dayKey;
    final day = groups[key];
    if (day == null) {
      groups[key] = [tx];
      order.add(key);
    } else {
      day.add(tx);
    }
  }
  return [
    for (final key in order)
      TxDayGroup(
        date: groups[key]!.first.occurredAt,
        items: groups[key]!,
        expenseCents: groups[key]!
            .where((tx) => tx.isExpense && tx.status != 'void')
            .fold(0, (sum, tx) => sum + tx.amountCents),
        incomeCents: groups[key]!
            .where((tx) => tx.isIncome && tx.status != 'void')
            .fold(0, (sum, tx) => sum + tx.amountCents),
        expense: groups[key]!
            .where((tx) => tx.isExpense && tx.status != 'void')
            .fold(const CurrencyAmounts(), (sum, tx) => sum.add(tx.currency, tx.amountCents)),
        income: groups[key]!
            .where((tx) => tx.isIncome && tx.status != 'void')
            .fold(const CurrencyAmounts(), (sum, tx) => sum.add(tx.currency, tx.amountCents)),
      ),
  ];
}

/// 跑一个「不抛异常、但可能悄悄落进 outbox」的写操作（confirm / delete），
/// 用队列长度的变化判断这一次到底有没有真的发出去。
///
/// `TransactionsRepo.confirm/delete` 返回的是 `void`，断网时只是入队 —— 不这么
/// 看一眼，UI 就会理直气壮地说「已确认」，而服务器上什么都没发生。
Future<bool> wentToOutbox(
  TransactionsRepo repo,
  Future<void> Function() action,
) async {
  final before = await repo.pendingCount();
  await action();
  return await repo.pendingCount() > before;
}
