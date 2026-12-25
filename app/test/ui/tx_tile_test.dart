import 'dart:async';

import 'package:famledger/app/providers.dart';
import 'package:famledger/app/theme.dart';
import 'package:famledger/capture/pipeline.dart' show kTransferNote;
import 'package:famledger/data/api/api_client.dart';
import 'package:famledger/data/local/local_store.dart';
import 'package:famledger/data/local/outbox.dart';
import 'package:famledger/data/local/secure_store.dart';
import 'package:famledger/data/models/models.dart';
import 'package:famledger/data/repos/ledger_repo.dart';
import 'package:famledger/data/repos/recurring_repo.dart';
import 'package:famledger/data/repos/session_repo.dart';
import 'package:famledger/data/repos/transactions_repo.dart';
import 'package:famledger/ui/transactions/tx_detail_page.dart';
import 'package:famledger/ui/transactions/tx_providers.dart';
import 'package:famledger/ui/transactions/transactions_page.dart';
import 'package:famledger/ui/transactions/tx_tile.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';

Widget wrap(Widget child, {Brightness brightness = Brightness.light}) =>
    ProviderScope(
      child: MaterialApp(
        theme: buildTheme(brightness),
        home: Scaffold(body: child),
      ),
    );

final LedgerData ledger = const LedgerData(
  funds: [Fund(id: 'f1', name: '家庭公共', color: '#c36a4f')],
  categories: [Category(id: 'c1', name: '餐饮', icon: 'restaurant')],
  accounts: [Account(id: 'a1', name: '微信', kind: 'wechat')],
);

Transaction tx({
  String type = Transaction.typeExpense,
  int amountCents = 3550,
  String status = 'confirmed',
  String source = 'manual',
  bool pendingSync = false,
  String? merchant = '巷口面馆',
  String? note,
  DateTime? occurredAt,
}) => Transaction(
  id: 't1',
  clientId: 'c-1',
  type: type,
  amountCents: amountCents,
  occurredAt: occurredAt ?? DateTime(2026, 9, 12, 12, 30),
  fundId: 'f1',
  accountId: 'a1',
  categoryId: 'c1',
  merchant: merchant,
  note: note,
  status: status,
  source: source,
  pendingSync: pendingSync,
);

void main() {
  testWidgets('支出行的金额是 −¥35.50，减号是 U+2212', (tester) async {
    await tester.pumpWidget(wrap(TxTile(tx: tx(), ledger: ledger)));

    expect(find.text('−¥35.50'), findsOneWidget);
    final text = tester.widget<Text>(find.text('−¥35.50'));
    // 支出不着色，只靠符号（DESIGN.md）。
    expect(text.style?.color, buildTheme(Brightness.light).colorScheme.onSurface);
  });

  testWidgets('收入行带 + 号并用收入色', (tester) async {
    await tester.pumpWidget(
      wrap(
        TxTile(
          tx: tx(type: Transaction.typeIncome, amountCents: 120000),
          ledger: ledger,
        ),
      ),
    );

    expect(find.text('+¥1,200.00'), findsOneWidget);
    final text = tester.widget<Text>(find.text('+¥1,200.00'));
    expect(text.style?.color, LedgerColors.light.income);
  });

  testWidgets('通知里没写多少钱：直说「没写金额」，不写成 −¥0.00；真的 0 元照写', (tester) async {
    await tester.pumpWidget(
      wrap(
        Column(
          children: [
            TxTile(tx: tx(amountCents: 0, status: 'pending'), ledger: ledger),
            TxTile(tx: tx(amountCents: 0), ledger: ledger),
          ],
        ),
      ),
    );
    expect(find.text('没写金额'), findsOneWidget);
    expect(find.textContaining('¥0.00'), findsOneWidget);
  });

  testWidgets('转账不带正负号', (tester) async {
    await tester.pumpWidget(
      wrap(
        TxTile(
          tx: tx(type: Transaction.typeTransfer, merchant: null),
          ledger: ledger,
        ),
      ),
    );

    expect(find.text('¥35.50'), findsOneWidget);
  });

  testWidgets('副标题带基金名、账户与时间', (tester) async {
    await tester.pumpWidget(wrap(TxTile(tx: tx(), ledger: ledger)));

    expect(find.text('巷口面馆'), findsOneWidget);
    // 基金名、账户、时间是一整段富文本（一个省略号），不再是三个 Text。
    expect(find.textContaining('家庭公共 · 微信 · 12:30'), findsOneWidget);
  });

  testWidgets('没按天分组的列表：写上是哪天的，放在账户前面；今天的写几点', (tester) async {
    final now = DateTime.now();
    final today = DateTime(now.year, now.month, now.day, 8, 5);
    await tester.pumpWidget(
      wrap(
        Column(
          children: [
            TxTile(tx: tx(occurredAt: today), ledger: ledger, dated: true),
            TxTile(tx: tx(occurredAt: today.subtract(const Duration(hours: 12))), ledger: ledger, dated: true),
            TxTile(tx: tx(occurredAt: DateTime(2020, 9, 12, 12, 30)), ledger: ledger, dated: true),
          ],
        ),
      ),
    );

    expect(find.textContaining('家庭公共 · 08:05 · 微信'), findsOneWidget);
    expect(find.textContaining('家庭公共 · 昨天 · 微信'), findsOneWidget);
    expect(find.textContaining('家庭公共 · 2020年9月12日 · 微信'), findsOneWidget);
    expect(find.textContaining('12:30'), findsNothing);
  });

  testWidgets('这一页说的就是某个板块或账户时，行里不再念它的名字', (tester) async {
    await tester.pumpWidget(
      wrap(
        Column(
          children: [
            TxTile(key: const ValueKey('fund'), tx: tx(), ledger: ledger, aboutId: 'f1'),
            TxTile(key: const ValueKey('account'), tx: tx(), ledger: ledger, aboutId: 'a1'),
          ],
        ),
      ),
    );

    Finder inRow(String key, String text) =>
        find.descendant(of: find.byKey(ValueKey(key)), matching: find.textContaining(text));
    expect(inRow('fund', '微信 · 12:30'), findsOneWidget);
    expect(inRow('fund', '家庭公共'), findsNothing);
    expect(inRow('account', '家庭公共 · 12:30'), findsOneWidget);
    expect(inRow('account', '微信'), findsNothing);
  });

  testWidgets('自动记的那笔，列表里不写来源（点进详情才看得到）', (tester) async {
    await tester.pumpWidget(wrap(TxTile(tx: tx(source: 'notification'), ledger: ledger)));
    expect(find.textContaining('家庭公共 · 微信 · 12:30'), findsOneWidget);
    expect(find.textContaining('通知'), findsNothing);
  });

  testWidgets('银行写的「财付通-巷口面馆」：列表里就写巷口面馆', (tester) async {
    await tester.pumpWidget(wrap(TxTile(tx: tx(merchant: '财付通-巷口面馆'), ledger: ledger)));
    expect(find.text('巷口面馆'), findsOneWidget);
    expect(find.textContaining('财付通'), findsNothing);
  });

  testWidgets('没有商户时退回类别名', (tester) async {
    await tester.pumpWidget(
      wrap(TxTile(tx: tx(merchant: null), ledger: ledger)),
    );

    expect(find.text('餐饮'), findsOneWidget);
  });

  testWidgets('待确认与待上传各有一个状态小标', (tester) async {
    await tester.pumpWidget(
      wrap(
        Column(
          children: [
            TxTile(tx: tx(status: 'pending'), ledger: ledger),
            TxTile(tx: tx(pendingSync: true), ledger: ledger),
          ],
        ),
      ),
    );

    expect(find.text('待确认'), findsOneWidget);
    expect(find.text('待上传'), findsOneWidget);
  });

  testWidgets('点一下会回调', (tester) async {
    var tapped = 0;
    await tester.pumpWidget(
      wrap(TxTile(tx: tx(), ledger: ledger, onTap: () => tapped++)),
    );

    await tester.tap(find.text('巷口面馆'));
    expect(tapped, 1);
  });

  group('账单页', transactionsPageTests);
  group('groupByDay', groupByDayTests);
  group('筛选条件', filterProviderTests);
  group('流水详情', detailPageTests);
}

class FakeLedger extends LedgerController {
  FakeLedger(this.data);

  final LedgerData data;

  @override
  Future<LedgerData> build() async => data;

  @override
  Future<void> sync({bool full = false}) async {}
}

class FakeTxList extends TxListController {
  FakeTxList(this.data);

  final TxListState data;

  @override
  Future<TxListState> build() async => data;

  @override
  Future<void> refresh() async {}

  @override
  Future<void> loadMore() async {}
}

/// 账单页的冒烟测试：分组头、当日合计、到底提示。
void transactionsPageTests() {
  Future<void> pumpPage(WidgetTester tester, TxListState state) async {
    tester.view.physicalSize = const Size(390, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          localStoreProvider.overrideWithValue(MemoryLocalStore()),
          secureStoreProvider.overrideWithValue(MemorySecureStore()),
          sessionRepoProvider.overrideWithValue(
            SessionRepo(secure: MemorySecureStore()),
          ),
          ledgerProvider.overrideWith(() => FakeLedger(ledger)),
          txListProvider.overrideWith(() => FakeTxList(state)),
        ],
        child: MaterialApp(
          theme: buildTheme(Brightness.light),
          home: const TransactionsPage(),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  testWidgets('按日分组，组头带当日收支合计', (tester) async {
    final now = DateTime.now();
    final today = DateTime(now.year, now.month, now.day, 12, 30);
    await pumpPage(
      tester,
      TxListState(
        items: [
          tx().copyWith(id: 't1', occurredAt: today),
          tx(
            type: Transaction.typeIncome,
            amountCents: 120000,
            merchant: '工资',
          ).copyWith(id: 't2', occurredAt: today),
          tx().copyWith(
            id: 't3',
            occurredAt: today.subtract(const Duration(days: 1)),
          ),
        ],
      ),
    );

    expect(find.text('今天'), findsOneWidget);
    expect(find.text('昨天'), findsOneWidget);
    // 两条支出行 + 两个组头的当日支出合计
    expect(find.text('\u2212¥35.50'), findsNWidgets(4));
    expect(find.text('+¥1,200.00'), findsNWidgets(2));
    expect(find.text('没有更多了'), findsOneWidget);
  });

  testWidgets('一条都没有时给空态与主操作', (tester) async {
    await pumpPage(tester, const TxListState());

    expect(find.text('还没有流水'), findsOneWidget);
    expect(find.widgetWithText(FilledButton, '记一笔'), findsOneWidget);
    expect(find.widgetWithText(TextButton, '导入账单'), findsOneWidget, reason: '一条都没有时，最省事的是把旧账单一次导进来');
  });

  testWidgets('换筛选条件时有一条细进度条（骨架被 skipLoadingOnReload 跳过了）', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(390, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final repo = GatedTxRepo();
    final container = ProviderContainer(
      overrides: [
        localStoreProvider.overrideWithValue(MemoryLocalStore()),
        secureStoreProvider.overrideWithValue(MemorySecureStore()),
        sessionRepoProvider.overrideWithValue(
          SessionRepo(secure: MemorySecureStore()),
        ),
        ledgerProvider.overrideWith(() => FakeLedger(ledger)),
        transactionsRepoProvider.overrideWithValue(repo),
      ],
    );
    addTearDown(container.dispose);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          theme: buildTheme(Brightness.light),
          home: const TransactionsPage(),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.byType(LinearProgressIndicator), findsNothing);

    // 卡住下一次请求，模拟「换了条件、还在拉」。
    final gate = Completer<TxPage>();
    repo.gate = gate;
    unawaited(
      container
          .read(txListProvider.notifier)
          .setFilter(const TxFilter(fundId: 'f1')),
    );
    await tester.pump();

    expect(find.byType(LinearProgressIndicator), findsOneWidget);

    gate.complete(TxPage.empty);
    await tester.pumpAndSettle();

    expect(find.byType(LinearProgressIndicator), findsNothing);
  });
}

/// `groupByDay` 的纯函数行为（翻页时组头的合计只算已加载的部分）。
void groupByDayTests() {
  test('按自然日切段并各自合计，作废的不计入', () {
    final day1 = DateTime(2026, 9, 12, 20, 0);
    final day2 = DateTime(2026, 9, 11, 8, 0);
    final groups = groupByDay([
      tx().copyWith(id: '1', occurredAt: day1),
      tx(type: Transaction.typeIncome, amountCents: 100000)
          .copyWith(id: '2', occurredAt: day1),
      tx(status: 'void').copyWith(id: '3', occurredAt: day1),
      tx().copyWith(id: '4', occurredAt: day2),
    ]);

    expect(groups.length, 2);
    expect(groups[0].items.length, 3);
    expect(groups[0].expenseCents, 3550);
    expect(groups[0].incomeCents, 100000);
    expect(groups[1].expenseCents, 3550);
  });
}

/// 能把某一次 `list` 卡住，用来观察「正在重拉」的那一帧。
class GatedTxRepo extends TransactionsRepo {
  GatedTxRepo()
    : super(
        api: ApiClient(baseUrl: 'http://127.0.0.1'),
        outbox: Outbox(MemoryLocalStore()),
      );

  Completer<TxPage>? gate;

  @override
  Future<TxPage> list(TxFilter filter, {String? cursor}) {
    final pending = gate;
    if (pending == null) return Future.value(TxPage.empty);
    gate = null;
    return pending.future;
  }
}

/// 每次 `list` 都记下来，用来看重新加载时带的是哪套条件。
class RecordingTxRepo extends TransactionsRepo {
  RecordingTxRepo()
    : super(
        api: ApiClient(baseUrl: 'http://127.0.0.1'),
        outbox: Outbox(MemoryLocalStore()),
      );

  final List<TxFilter> calls = [];

  @override
  Future<TxPage> list(TxFilter filter, {String? cursor}) async {
    calls.add(filter);
    return TxPage.empty;
  }
}

/// 筛选条件不能挂在列表的 notifier 实例上：记一笔 / 改一笔 / 拨款都会
/// `invalidate(txListProvider)`，那会把 notifier 整个换掉。
void filterProviderTests() {
  test('invalidate 列表之后，重新加载用的还是同一套筛选条件', () async {
    final repo = RecordingTxRepo();
    final container = ProviderContainer(
      overrides: [transactionsRepoProvider.overrideWithValue(repo)],
    );
    addTearDown(container.dispose);

    await container.read(txListProvider.future);
    expect(repo.calls.single.fundId, isNull);

    await container
        .read(txListProvider.notifier)
        .setFilter(const TxFilter(fundId: 'f1', q: '面馆'));
    await container.pump();
    await container.read(txListProvider.future);
    expect(repo.calls.last.fundId, 'f1');

    // 模拟「记完一笔」之后的刷新。
    container.invalidate(txListProvider);
    await container.pump();
    await container.read(txListProvider.future);

    expect(container.read(txFilterProvider).fundId, 'f1');
    expect(container.read(txFilterProvider).q, '面馆');
    expect(repo.calls.last.fundId, 'f1');
    expect(repo.calls.last.q, '面馆');
    // 每页条数也没丢。
    expect(repo.calls.last.limit, TxListController.pageSize);
  });
}

/// 详情页用的假仓库：记下 PATCH 的内容，并能模拟「断网只入队」。
class DetailRepo extends TransactionsRepo {
  DetailRepo({this.offline = false})
    : super(
        api: ApiClient(baseUrl: 'http://127.0.0.1'),
        outbox: Outbox(MemoryLocalStore()),
      );

  final bool offline;
  Map<String, dynamic>? lastPatch;
  final List<String> confirmed = [];
  final List<String> deleted = [];
  int queued = 0;

  @override
  Future<int> pendingCount() async => queued;

  @override
  Future<Transaction> update(
    String id,
    Map<String, dynamic> patch, {
    Transaction? current,
  }) async {
    lastPatch = patch;
    if (offline) queued++;
    return tx().copyWith(pendingSync: offline, balanceHeld: held, sameAs: sameAs, replaced: replaced);
  }

  /// 服务端说和账上哪笔是同一笔。
  TxRef? sameAs;
  TxRef? replaced;

  @override
  Future<void> confirm(String id) async {
    confirmed.add(id);
    if (offline) queued++;
  }

  /// 服务端说账户余额没跟着动。
  bool held = false;

  @override
  Future<bool> delete(String id) async {
    deleted.add(id);
    if (offline) queued++;
    return held;
  }

  final List<String> restored = [];

  @override
  Future<Transaction> restore(String id) async {
    restored.add(id);
    return tx();
  }

  final List<Map<String, dynamic>> learned = [];

  @override
  Future<void> learn(List<Map<String, dynamic>> samples) async => learned.addAll(samples);
}

void detailPageTests() {
  Future<void> pumpDetail(
    WidgetTester tester,
    Transaction detail,
    DetailRepo repo, {
    LedgerData? data,
    RecurringRepo? recurring,
  }) async {
    tester.view.physicalSize = const Size(390, 1200);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final router = GoRouter(
      initialLocation: '/detail',
      routes: [
        GoRoute(
          path: '/detail',
          builder: (context, state) => const TxDetailPage('t1'),
        ),
      ],
    );
    addTearDown(router.dispose);
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          localStoreProvider.overrideWithValue(MemoryLocalStore()),
          secureStoreProvider.overrideWithValue(MemorySecureStore()),
          sessionRepoProvider.overrideWithValue(
            SessionRepo(secure: MemorySecureStore()),
          ),
          ledgerProvider.overrideWith(() => FakeLedger(data ?? ledger)),
          txDetailProvider.overrideWith((ref, id) async => detail),
          transactionsRepoProvider.overrideWithValue(repo),
          if (recurring != null) recurringRepoProvider.overrideWithValue(recurring),
        ],
        child: MaterialApp.router(
          theme: buildTheme(Brightness.light),
          routerConfig: router,
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  testWidgets('把支出改成收入时，旧的支出类别会被明确清掉', (tester) async {
    final repo = DetailRepo();
    await pumpDetail(tester, tx(), repo);

    await tester.tap(find.byKey(const ValueKey('tx-section-type')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('收入'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('tx-submit')));
    await tester.pumpAndSettle();

    expect(repo.lastPatch, isNotNull);
    expect(repo.lastPatch!['type'], Transaction.typeIncome);
    expect(repo.lastPatch!['followDuplicate'], isTrue, reason: '开着这一页的工夫它要是并进了别的一笔，改留下的那笔');
    // 留着 c1（餐饮）就是一笔挂着支出类别的收入 —— 服务端不拦，是脏数据。
    expect(repo.lastPatch!.containsKey('categoryId'), isTrue);
    expect(repo.lastPatch!['categoryId'], isNull);
  });

  group('改成转账', () {
    final submit = find.byKey(const ValueKey('tx-submit'));
    Finder label(String text) => find.descendant(of: submit, matching: find.text(text));
    Future<void> tap(WidgetTester tester, Finder finder) async {
      await tester.tap(finder);
      await tester.pumpAndSettle();
    }

    Future<void> chooseType(WidgetTester tester, String name) async {
      if (find.byType(SegmentedButton<String>).evaluate().isEmpty) {
        await tap(tester, find.byKey(const ValueKey('tx-section-type')));
      }
      await tap(tester, find.descendant(of: find.byType(SegmentedButton<String>), matching: find.text(name)));
    }

    testWidgets('疑似转账的支出：按钮直说「记成支出」，点了带着类型去存，不走 confirm', (tester) async {
      final repo = DetailRepo();
      await pumpDetail(tester, tx(status: 'pending', note: kTransferNote), repo, data: twoAccounts);

      expect(label('记成支出'), findsOneWidget, reason: '写「确认」，人会当成「对，是转账」');
      expect(find.textContaining('像是转账。还信用卡、充值、提现这类'), findsOneWidget);
      expect(find.textContaining(kTransferNote), findsNothing, reason: '那是系统的标记，不是谁写的备注');
      await tap(tester, submit);

      expect(repo.confirmed, isEmpty);
      expect(repo.lastPatch!['type'], Transaction.typeExpense);
      expect(repo.lastPatch!['status'], 'confirmed');
      expect(repo.lastPatch!['note'], '');
    });

    testWidgets('支出：账户是转出的那头，接着就挑转到哪；板块不留半对', (tester) async {
      final repo = DetailRepo();
      await pumpDetail(tester, tx(status: 'pending', note: kTransferNote), repo, data: twoAccounts);

      await chooseType(tester, '转账・拨款');
      expect(label('确认'), findsOneWidget);
      await tap(tester, submit);
      expect(find.text('账户只填了一边：两边都填，或者都留空'), findsOneWidget);
      expect(repo.lastPatch, isNull);

      await tap(tester, find.byKey(const ValueKey('to-account-a2')));
      await tap(tester, submit);
      final sent = repo.lastPatch!;
      expect((sent['type'], sent['status']), (Transaction.typeTransfer, 'confirmed'));
      expect((sent['accountId'], sent['toAccountId']), ('a1', 'a2'));
      expect((sent['fundId'], sent['toFundId'], sent['categoryId']), (null, null, null));
    });

    testWidgets('收入：账户是转入的那头，接着就挑从哪来；钱不会走反', (tester) async {
      final repo = DetailRepo();
      await pumpDetail(tester, tx(type: Transaction.typeIncome, status: 'pending', note: kTransferNote), repo, data: twoAccounts);

      expect(label('记成收入'), findsOneWidget);
      await chooseType(tester, '转账・拨款');
      await tap(tester, find.byKey(const ValueKey('account-a2')));
      await tap(tester, submit);
      expect((repo.lastPatch!['accountId'], repo.lastPatch!['toAccountId']), ('a2', 'a1'));
    });

    testWidgets('点错了改回支出：账户、板块、类别都还是原来的', (tester) async {
      final repo = DetailRepo();
      await pumpDetail(tester, tx(), repo, data: twoAccounts);

      await chooseType(tester, '转账・拨款');
      expect(submit, findsOneWidget);
      await chooseType(tester, '支出');
      expect(submit, findsNothing, reason: '和原来一样，没有要存的');
    });

    testWidgets('原来就是转账的，改成收入：留下进来的那头', (tester) async {
      final repo = DetailRepo();
      final moved = tx(type: Transaction.typeTransfer).copyWith(toAccountId: 'a2');
      await pumpDetail(tester, moved, repo, data: twoAccounts);

      await chooseType(tester, '收入');
      await tap(tester, submit);
      final sent = repo.lastPatch!;
      expect((sent['type'], sent['accountId'], sent['toAccountId']), (Transaction.typeIncome, 'a2', null));
      expect((sent['fundId'], sent['toFundId']), ('f1', null));
    });

    testWidgets('记重了的疑似转账：说「不是重复」也要说清记成什么', (tester) async {
      final repo = DetailRepo();
      await pumpDetail(tester, tx(status: 'duplicate', note: kTransferNote), repo, data: twoAccounts);
      expect(label('不是重复，记成支出'), findsOneWidget);
      await chooseType(tester, '转账・拨款');
      expect(label('不是重复，照记'), findsOneWidget);
    });
  });

  testWidgets('没写金额的待确认：点开光标就在金额上；没填不能确认，填了一起存', (tester) async {
    final repo = DetailRepo();
    await pumpDetail(tester, tx(status: 'pending', amountCents: 0), repo);
    final field = find.widgetWithText(TextField, '通知里没写，填多少钱');
    expect(tester.widget<TextField>(field).controller!.text, '');
    expect(tester.testTextInput.hasAnyClients, isTrue, reason: '一打开就能打字');

    final submit = find.byKey(const ValueKey('tx-submit'));
    await tester.tap(submit);
    await tester.pumpAndSettle();
    expect(find.text('填一下多少钱，例如 35.50'), findsOneWidget);
    expect(repo.confirmed, isEmpty);
    expect(repo.lastPatch, isNull);

    await tester.enterText(field, '16');
    await tester.tap(submit);
    await tester.pumpAndSettle();
    expect((repo.lastPatch!['amountCents'], repo.lastPatch!['status']), (1600, 'confirmed'));
    expect(find.text('已确认'), findsOneWidget);
  });

  testWidgets('补上金额才认出账上早有这笔：说一声没有再记；真是两笔的点「两笔都留」', (tester) async {
    for (final (sameAs, replaced, said, kept) in [
      (const TxRef(id: 'bank', name: '招商银行'), null, '「招商银行」已经记过了，没有再记', 't1'),
      (null, const TxRef(id: 'rent', name: '房贷', recurringId: 'r1'), '已确认，替下了自动记的「房贷」', 'rent'),
    ]) {
      final repo = DetailRepo()
        ..sameAs = sameAs
        ..replaced = replaced;
      await pumpDetail(tester, tx(status: 'pending', amountCents: 0), repo);
      await tester.enterText(find.widgetWithText(TextField, '通知里没写，填多少钱'), '16');
      await tester.tap(find.byKey(const ValueKey('tx-submit')));
      await tester.pumpAndSettle();
      expect(find.text(said), findsOneWidget);
      await tester.tap(find.text('两笔都留'));
      await tester.pumpAndSettle();
      expect(repo.restored, [kept]);
      expect(find.text('两笔都留着了'), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
    }
  });

  testWidgets('离线确认：详情页也说「已离线保存」', (tester) async {
    final repo = DetailRepo(offline: true);
    await pumpDetail(tester, tx(status: 'pending'), repo);

    await tester.tap(find.byKey(const ValueKey('tx-submit')));
    await tester.pumpAndSettle();

    expect(repo.confirmed, ['t1']);
    expect(find.text('已离线保存，联网后自动上传'), findsOneWidget);
  });

  testWidgets('在线确认还是说「已确认」', (tester) async {
    final repo = DetailRepo();
    await pumpDetail(tester, tx(status: 'pending'), repo);

    await tester.tap(find.byKey(const ValueKey('tx-submit')));
    await tester.pumpAndSettle();

    expect(find.text('已确认'), findsOneWidget);
  });

  testWidgets('删除立刻生效，后悔了点「撤销」找回来', (tester) async {
    final repo = DetailRepo();
    await pumpDetail(tester, tx(), repo);

    await tester.tap(find.byTooltip('删除'));
    await tester.pumpAndSettle();

    expect(repo.deleted, ['t1'], reason: '不再先弹一个框问一遍');
    expect(find.text('已删除 ¥35.50'), findsOneWidget);

    await tester.tap(find.text('撤销'));
    await tester.pumpAndSettle();
    expect(repo.restored, ['t1']);
    expect(find.text('已恢复 ¥35.50'), findsOneWidget);
  });

  testWidgets('余额是后来填准的：删旧账不动它，说一声', (tester) async {
    await pumpDetail(tester, tx(), DetailRepo()..held = true);
    await tester.tap(find.byTooltip('删除'));
    await tester.pumpAndSettle();
    expect(find.text('已删除 ¥35.50，账户余额是后来填准的，没再动它'), findsOneWidget);
  });

  testWidgets('余额是后来填准的：改旧账也一样', (tester) async {
    await pumpDetail(tester, tx(), DetailRepo()..held = true);
    await tester.tap(find.byKey(const ValueKey('tx-section-type')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('收入'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('tx-submit')));
    await tester.pumpAndSettle();
    expect(find.text('已保存，账户余额是后来填准的，没再动它'), findsOneWidget);
  });

  testWidgets('离线删除说清楚：联网后才同步', (tester) async {
    final repo = DetailRepo(offline: true);
    await pumpDetail(tester, tx(), repo);

    await tester.tap(find.byTooltip('删除'));
    await tester.pumpAndSettle();

    expect(repo.deleted, ['t1']);
    expect(find.text('已删除 ¥35.50，联网后同步'), findsOneWidget);
  });

  testWidgets('没动过就没有「保存」；动过才出现，改回去又收起来', (tester) async {
    final repo = DetailRepo();
    await pumpDetail(tester, tx(), repo);
    final submit = find.byKey(const ValueKey('tx-submit'));
    expect(submit, findsNothing);

    await tester.tap(find.byKey(const ValueKey('tx-section-note')));
    await tester.pumpAndSettle();
    await tester.enterText(find.widgetWithText(TextField, '巷口面馆'), '巷口面馆二店');
    await tester.pumpAndSettle();
    expect(submit, findsOneWidget);
    expect(find.descendant(of: submit, matching: find.text('保存')), findsOneWidget);

    await tester.enterText(find.widgetWithText(TextField, '巷口面馆二店'), '巷口面馆');
    await tester.pumpAndSettle();
    expect(submit, findsNothing);
  });

  testWidgets('待确认的改了类别：点一次「确认」，改动和确认一起存，并拿去教模型', (tester) async {
    final repo = DetailRepo();
    await pumpDetail(tester, tx(status: 'pending'), repo, data: twoCategories);

    expect(find.byKey(const ValueKey('tx-submit')), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('tx-section-category')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('category-c2')));
    await tester.pumpAndSettle();
    expect(find.text('保存'), findsNothing, reason: '一屏只有一个主按钮');
    await tester.tap(find.byKey(const ValueKey('tx-submit')));
    await tester.pumpAndSettle();

    expect(repo.lastPatch!['categoryId'], 'c2');
    expect(repo.lastPatch!['status'], 'confirmed');
    expect(repo.confirmed, isEmpty, reason: '不用先保存再确认');
    expect(find.text('已确认'), findsOneWidget);
    expect(repo.learned, hasLength(1));
    expect(repo.learned.single['categoryId'], 'c2');
    expect(repo.learned.single['text'], '巷口面馆');
    expect(repo.learned.single.containsKey('fundId'), isFalse, reason: '没动过的板块不教');
  });

  testWidgets('没改类别只点确认：不拿去教模型（模型自己猜的不能当成人说的）', (tester) async {
    final repo = DetailRepo();
    await pumpDetail(tester, tx(status: 'pending'), repo);

    await tester.tap(find.byKey(const ValueKey('tx-submit')));
    await tester.pumpAndSettle();

    expect(repo.confirmed, ['t1']);
    expect(repo.learned, isEmpty);
  });

  testWidgets('疑似重复的：主按钮是「不是重复，照记」', (tester) async {
    final repo = DetailRepo();
    await pumpDetail(tester, tx(status: 'duplicate'), repo);

    expect(find.text('不是重复，照记'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('tx-submit')));
    await tester.pumpAndSettle();

    expect(repo.lastPatch?['status'], 'confirmed');
    expect(repo.confirmed, isEmpty, reason: '确认接口说的是留下的那笔，不是这一条');
    expect(repo.lastPatch!.containsKey('followDuplicate'), isFalse);
  });

  testWidgets('选了「重复」：保存时顺手建一条周期账单，那笔算第一期', (tester) async {
    final repo = DetailRepo();
    final recurring = FakeRecurringRepo();
    await pumpDetail(tester, tx(), repo, recurring: recurring);

    await tester.tap(find.byKey(const ValueKey('tx-section-repeat')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('repeat-month')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('tx-submit')));
    await tester.pumpAndSettle();

    expect(recurring.createdFrom, [('t1', Recurring.month)]);
    expect(find.text('已保存，以后每月 12 号自动记一笔'), findsOneWidget);
  });

  testWidgets('有没保存的改动就离开：先问一声', (tester) async {
    final repo = DetailRepo();
    await pumpDetail(tester, tx(), repo);
    await tester.tap(find.byKey(const ValueKey('tx-section-note')));
    await tester.pumpAndSettle();
    await tester.enterText(find.widgetWithText(TextField, '巷口面馆'), '别的店');
    await tester.pumpAndSettle();

    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.text('改动还没保存'), findsOneWidget);
    await tester.tap(find.text('接着改'));
    await tester.pumpAndSettle();
    expect(find.widgetWithText(TextField, '别的店'), findsOneWidget);
  });
}

/// 两个支出类别：测「改类别」用。
final LedgerData twoAccounts = LedgerData(
  funds: ledger.funds,
  categories: ledger.categories,
  accounts: [...ledger.accounts, const Account(id: 'a2', name: '招行', kind: 'bank')],
);

final LedgerData twoCategories = LedgerData(
  funds: ledger.funds,
  categories: const [
    Category(id: 'c1', name: '餐饮', icon: 'restaurant'),
    Category(id: 'c2', name: '交通', icon: 'directions_bus'),
  ],
  accounts: ledger.accounts,
);

/// 记下「从哪笔流水、按什么周期」建的规则。
class FakeRecurringRepo implements RecurringRepo {
  final List<(String, String?)> createdFrom = [];

  @override
  Future<Recurring> createFrom(
    String transactionId, {
    String? name,
    String? period,
    bool? amountVaries,
    String? nextOn,
    String? endOn,
  }) async {
    createdFrom.add((transactionId, period));
    return Recurring(
      id: 'r1',
      name: '巷口面馆',
      amountCents: 3550,
      accountId: 'a1',
      fundId: 'f1',
      period: period ?? Recurring.month,
      nextOn: '2026-10-12',
    );
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
