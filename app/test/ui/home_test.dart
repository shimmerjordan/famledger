import 'dart:convert';

import 'package:famledger/app/providers.dart';
import 'package:famledger/app/theme.dart';
import 'package:famledger/capture/pipeline.dart' show kTransferNote;
import 'package:famledger/core/dates.dart';
import 'package:famledger/data/api/api_client.dart';
import 'package:famledger/data/local/local_store.dart';
import 'package:famledger/data/local/outbox.dart';
import 'package:famledger/data/local/secure_store.dart';
import 'package:famledger/data/models/models.dart';
import 'package:famledger/data/repos/backup_repo.dart';
import 'package:famledger/data/repos/inbox_repo.dart';
import 'package:famledger/data/repos/ledger_repo.dart';
import 'package:famledger/data/repos/session_repo.dart';
import 'package:famledger/data/repos/transactions_repo.dart';
import 'package:famledger/platform/capture_channel.dart';
import 'package:famledger/platform/capture_providers.dart';
import 'package:famledger/ui/home/home_page.dart';
import 'package:famledger/ui/perks/perk_providers.dart' show PerkDismissedController;
import 'package:famledger/ui/transactions/tx_providers.dart';
import 'package:flutter/foundation.dart' show debugDefaultTargetPlatformOverride;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';

const LedgerData ledgerData = LedgerData(
  funds: [
    Fund(
      id: 'f1',
      name: '家庭公共',
      color: '#c36a4f',
      monthlyBudgetCents: 200000,
    ),
    Fund(id: 'f2', name: '旅行基金', color: '#bb6690', targetCents: 1000000),
  ],
  accounts: [Account(id: 'a1', name: '微信', kind: 'wechat')],
  categories: [
    Category(id: 'c1', name: '餐饮', icon: 'restaurant'),
    Category(id: 'c2', name: '交通', icon: 'directions_bus'),
  ],
  members: [Member(id: 'm1', username: 'mama', displayName: '妈妈')],
);

const BudgetProgress nearBudget = BudgetProgress(
  scope: 'fund',
  refId: 'f1',
  budgetCents: 200000,
  spentCents: 180000,
);

StatsOverview overviewOf({int pending = 0, List<BudgetProgress> budgets = const [], bool stale = false}) =>
    StatsOverview(
      netWorthCents: 5000000,
      assetsCents: 5200000,
      liabilitiesCents: 200000,
      pendingCount: pending,
      funds: const [
        FundBalance(fundId: 'f1', balanceCents: 1200000),
        FundBalance(fundId: 'f2', balanceCents: 620000),
      ],
      month: MonthStats(
        expenseCents: 321000,
        incomeCents: 800000,
        byFund: const [FundAmount(fundId: 'f1', expenseCents: 180000)],
        budgets: budgets,
      ),
      stale: stale,
    );

final StatsOverview overview = overviewOf(pending: 1, budgets: const [nearBudget]);

Transaction pendingTx({
  String id = 'p1',
  String merchant = '巷口面馆',
  String? categoryId = 'c1',
  String source = 'notification',
  String? sourceApp = 'com.eg.android.AlipayGphone',
  double? confidence = 0.92,
  String? note,
  int amountCents = 3550,
}) => Transaction(
  id: id,
  clientId: 'c$id',
  type: Transaction.typeExpense,
  amountCents: amountCents,
  occurredAt: DateTime(2026, 9, 12, 12, 30),
  fundId: 'f1',
  categoryId: categoryId,
  merchant: merchant,
  note: note,
  status: 'pending',
  source: source,
  sourceApp: sourceApp,
  confidence: confidence,
);

final Transaction recentTx = Transaction(
  id: 'r1',
  clientId: 'cr1',
  type: Transaction.typeExpense,
  amountCents: 8800,
  occurredAt: DateTime(2026, 9, 12, 9, 5),
  fundId: 'f1',
  categoryId: 'c1',
  merchant: '菜市场',
);

const RecurringSuggestion rent = RecurringSuggestion(
  key: 'rent|expense',
  name: '翠湖物业',
  amountCents: 32000,
  count: 4,
  nextOn: '2027-01-05',
  transactionId: 't-rent',
);

const RecurringSuggestion phone = RecurringSuggestion(
  key: 'phone|expense',
  name: '中国移动',
  amountCents: 9900,
  count: 5,
  nextOn: '2027-01-08',
  transactionId: 't-phone',
);

final OutboxFailure failedUpload = OutboxFailure(
  clientId: 'c-off',
  code: 'invalid_amount',
  message: '金额不对',
  at: DateTime(2026, 9, 12),
);

const ApiException offlineError = ApiException(0, 'network', '连不上服务器');

class FakeLedger extends LedgerController {
  FakeLedger(this.data);

  final LedgerData data;

  @override
  Future<LedgerData> build() async => data;

  @override
  Future<void> sync({bool full = false}) async {}
}

class FakeStats extends StatsController {
  FakeStats(this.data, [this.error]);

  final StatsOverview data;
  final Object? error;

  @override
  Future<StatsOverview> build(String month) async => error == null ? data : throw error!;

  @override
  Future<void> refresh() async {}
}

/// `confirm()` 断网时不抛异常，只是把这条塞进 outbox —— 队列长度是唯一的信号。
class FakeConfirmRepo extends TransactionsRepo {
  FakeConfirmRepo({this.offline = false, this.fail, this.all = (confirmed: 2, left: 1)})
    : super(
        api: ApiClient(baseUrl: 'http://127.0.0.1'),
        outbox: Outbox(MemoryLocalStore()),
      );

  final bool offline;
  Object? fail;
  final ({int confirmed, int left}) all;
  int queued = 0;
  int allCalls = 0;
  final List<String> confirmed = [];
  final List<TxFilter> listed = [];

  @override
  Future<int> pendingCount() async => queued;

  @override
  Future<TxPage> list(TxFilter filter, {String? cursor}) async {
    listed.add(filter);
    return TxPage(items: [recentTx]);
  }

  @override
  Future<void> confirm(String id) async {
    if (fail != null) throw fail!;
    confirmed.add(id);
    if (offline) queued++;
  }

  @override
  Future<({int confirmed, int left})> confirmAll() async {
    allCalls++;
    if (fail != null) throw fail!;
    return all;
  }
}

Future<SessionRepo> sessionOf(String role) async {
  final secure = MemorySecureStore();
  secure.data[SessionRepo.sessionKey] = jsonEncode({
    'baseUrl': 'https://x.dev',
    'token': 'tok',
    'deviceId': 'dev',
    'me': {'id': 'm1', 'username': 'mama', 'displayName': '妈妈', 'role': role},
  });
  final repo = SessionRepo(secure: secure);
  await repo.restore();
  return repo;
}

/// 能自动记账的手机。
class _Android extends UnsupportedCapturePlatform {
  @override
  bool get isSupported => true;
}

/// 首页 + 它会跳去的几页（只写个名字，看跳没跳对）。
Future<void> pumpHome(
  WidgetTester tester, {
  StatsOverview? stats,
  Object? statsError,
  List<Transaction> pending = const [],
  List<Transaction> recent = const [],
  Object? recentError,
  List<RecurringSuggestion> suggestions = const [],
  List<OutboxFailure> failures = const [],
  BackupStatus backup = const BackupStatus(),
  String? role,
  ListenerState? listener,
  Inbox? inbox,
  LocalStore? store,
  Size size = const Size(390, 900),
  TransactionsRepo? repo,
}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  final session = role == null ? SessionRepo(secure: MemorySecureStore()) : await sessionOf(role);
  Widget stub(String name) => Scaffold(appBar: AppBar(), body: Text(name));
  final router = GoRouter(
    initialLocation: '/home',
    routes: [
      GoRoute(path: '/home', builder: (_, _) => const HomePage()),
      GoRoute(path: '/transactions', builder: (_, _) => stub('账单页')),
      GoRoute(path: '/transactions/:id', builder: (_, s) => stub('流水 ${s.pathParameters['id']}')),
      GoRoute(path: '/settings/:page', builder: (_, s) => stub('设置 ${s.pathParameters['page']}')),
    ],
  );
  addTearDown(router.dispose);
  await tester.pumpWidget(
    ProviderScope(
      overrides: [
        localStoreProvider.overrideWithValue(store ?? MemoryLocalStore()),
        secureStoreProvider.overrideWithValue(MemorySecureStore()),
        sessionRepoProvider.overrideWithValue(session),
        ledgerProvider.overrideWith(() => FakeLedger(ledgerData)),
        statsProvider.overrideWith(() => FakeStats(stats ?? overview, statsError)),
        pendingTxProvider.overrideWith((ref) async => pending),
        recentTxProvider.overrideWith((ref) async => recentError == null ? recent : throw recentError),
        recurringSuggestionsProvider.overrideWith((ref) async => suggestions),
        failedUploadsProvider.overrideWith((ref) async => failures),
        backupStatusProvider.overrideWith((ref) async => backup),
        if (listener != null) ...[
          capturePlatformProvider.overrideWithValue(_Android()),
          listenerStateProvider.overrideWith((ref) async => listener),
        ],
        if (inbox != null) inboxProvider.overrideWith((ref) async => inbox),
        if (repo != null) transactionsRepoProvider.overrideWithValue(repo),
      ],
      child: MaterialApp.router(theme: buildTheme(Brightness.light), routerConfig: router),
    ),
  );
  await tester.pumpAndSettle();
}

Finder byKey(String key) => find.byKey(ValueKey(key));

double topOf(WidgetTester tester, String key) => tester.getTopLeft(byKey(key)).dy;

/// 待确认那一行的第二行字（几段颜色拼的）。
Finder facts(String text) => find.textContaining(text, findRichText: true);

void main() {
  testWidgets('本月合计：支出大字 + 收入 + 结余', (tester) async {
    await pumpHome(tester, recent: [recentTx]);

    expect(find.text('本月支出'), findsOneWidget);
    expect(find.text('¥3,210.00'), findsOneWidget);
    expect(find.text('+¥8,000.00'), findsOneWidget);
    // 结余 = 8000 − 3210
    expect(find.text('+¥4,790.00'), findsOneWidget);
  });

  testWidgets('月份头默认当月，点 ‹ 回到上一月', (tester) async {
    await pumpHome(tester);

    final month = Dates.currentMonth();
    expect(find.text(Dates.monthLabel(month)), findsOneWidget);

    await tester.tap(find.byTooltip('上一月'));
    await tester.pumpAndSettle();

    expect(find.text(Dates.monthLabel(Dates.shiftMonth(month, -1))), findsOneWidget);
  });

  testWidgets('板块卡片显示余额与预算进度', (tester) async {
    await pumpHome(tester);

    expect(find.text('家庭公共'), findsWidgets);
    expect(find.text('¥12,000.00'), findsOneWidget);
    // 预算 2000，已花 1800
    expect(find.text('本月预算还剩 ¥200.00'), findsOneWidget);
    // 目标 10000，余额 6200 → 62%
    expect(find.text('目标 ¥10,000.00 · 62%'), findsOneWidget);
  });

  group('待处理', () {
    testWidgets('没有事就整段不出现', (tester) async {
      await pumpHome(tester, stats: overviewOf(), recent: [recentTx]);

      expect(byKey('home-todo'), findsNothing);
      expect(find.text('待处理'), findsNothing);
    });

    testWidgets('待确认一行：归到哪、多确定、从哪来都写着；点整行去改', (tester) async {
      await pumpHome(tester, pending: [pendingTx()]);

      expect(find.text('巷口面馆'), findsOneWidget);
      expect(facts('餐饮 · 92% 可信 · 来自支付宝'), findsOneWidget);
      expect(byKey('todo-confirm-p1'), findsOneWidget);
      expect(byKey('todo-confirm-all'), findsNothing, reason: '只有一笔，点它自己的勾就行');

      await tester.tap(find.text('巷口面馆'));
      await tester.pumpAndSettle();
      expect(find.text('流水 p1'), findsOneWidget);
    });

    testWidgets('拿不准的是哪一点，写在最前面', (tester) async {
      await pumpHome(
        tester,
        stats: overviewOf(pending: 3),
        pending: [
          pendingTx(id: 'p1', merchant: '小雨', note: kTransferNote),
          pendingTx(id: 'p2', merchant: '7-ELEVEN', categoryId: null, confidence: 0.31),
          pendingTx(id: 'p3', merchant: '国家电网', source: 'recurring', sourceApp: null, confidence: null),
        ],
      );

      expect(facts('疑似转账 · 92% 可信 · 来自支付宝'), findsOneWidget);
      expect(facts('没归类 · 31% 可信 · 来自支付宝'), findsOneWidget);
      expect(facts('金额按上次估的 · '), findsOneWidget);

      expect(byKey('todo-confirm-p1'), findsNothing, reason: '点一下就算花掉了，还信用卡会把消费又算一遍');
      expect(byKey('todo-confirm-p2'), findsOneWidget);
      expect(byKey('todo-confirm-p3'), findsOneWidget);
      await tester.tap(find.descendant(of: byKey('todo-tx-p1'), matching: find.byIcon(Icons.chevron_right)));
      await tester.pumpAndSettle();
      expect(find.text('流水 p1'), findsOneWidget, reason: '点进去选');
    });

    testWidgets('没写金额的：不写成 ¥0.00，也不报「0% 可信」；没有勾，点进去补', (tester) async {
      await pumpHome(
        tester,
        pending: [pendingTx(merchant: '', categoryId: null, amountCents: 0, confidence: 0, sourceApp: 'com.tencent.mm')],
      );

      expect(facts('没写金额 · 来自微信'), findsOneWidget);
      expect(find.descendant(of: byKey('todo-tx-p1'), matching: find.textContaining('0.00')), findsNothing);
      expect(byKey('todo-confirm-p1'), findsNothing);
      await tester.tap(find.byTooltip('补上金额'));
      await tester.pumpAndSettle();
      expect(find.text('流水 p1'), findsOneWidget);
    });

    testWidgets('点勾就是确认：这一行收走，不另弹提示', (tester) async {
      final repo = FakeConfirmRepo();
      await pumpHome(tester, stats: overviewOf(pending: 1), pending: [pendingTx()], repo: repo);

      await tester.tap(byKey('todo-confirm-p1'));
      await tester.pumpAndSettle();

      expect(repo.confirmed, ['p1']);
      expect(find.text('巷口面馆'), findsNothing);
      expect(byKey('home-todo'), findsNothing, reason: '最后一件做完，整段也收走');
      expect(find.byType(SnackBar), findsNothing);
      expect(find.text('流水 p1'), findsNothing, reason: '点勾不会漏到整行上');
    });

    testWidgets('离线确认：说清楚是「离线保存」，条目也不再挂着等人再点一次', (tester) async {
      await pumpHome(tester, pending: [pendingTx()], repo: FakeConfirmRepo(offline: true));

      await tester.tap(byKey('todo-confirm-p1'));
      await tester.pumpAndSettle();

      expect(find.text('已离线保存，联网后自动上传'), findsOneWidget);
      expect(find.text('巷口面馆'), findsNothing);
    });

    testWidgets('没确认成：原因写在这一行里，再点一次能成', (tester) async {
      final repo = FakeConfirmRepo(fail: const ApiException(409, 'conflict', '这笔已经被改过了'));
      await pumpHome(tester, pending: [pendingTx()], repo: repo);

      await tester.tap(byKey('todo-confirm-p1'));
      await tester.pumpAndSettle();
      expect(find.text('没确认成：这笔已经被改过了'), findsOneWidget);

      repo.fail = null;
      await tester.tap(byKey('todo-confirm-p1'));
      await tester.pumpAndSettle();
      expect(repo.confirmed, ['p1']);
      expect(find.text('巷口面馆'), findsNothing);
    });

    testWidgets('全部确认：一次点完，留下几笔拿不准的说清楚；没成写在标题下面', (tester) async {
      final repo = FakeConfirmRepo(fail: const ApiException(500, 'internal', '服务器出错了'));
      await pumpHome(
        tester,
        stats: overviewOf(pending: 3),
        pending: [
          for (final id in ['p1', 'p2', 'p3']) pendingTx(id: id, merchant: '商户 $id'),
        ],
        repo: repo,
      );

      await tester.tap(byKey('todo-confirm-all'));
      await tester.pumpAndSettle();
      expect(find.text('没确认成：服务器出错了'), findsOneWidget);
      expect(find.text('商户 p1'), findsOneWidget);

      repo.fail = null;
      await tester.tap(byKey('todo-confirm-all'));
      await tester.pumpAndSettle();
      expect(repo.allCalls, 2);
      expect(find.text('没确认成：服务器出错了'), findsNothing);
      expect(find.text('确认了 2 笔，剩下 1 笔拿不准，点进去看一眼'), findsOneWidget);
    });

    testWidgets('手上这几笔全是拿不准的：不给「全部确认」，点了也确认不了一笔；后面还有没看到的就给', (tester) async {
      final unsure = [
        for (final id in ['p1', 'p2']) pendingTx(id: id, merchant: '', categoryId: null, amountCents: 0, confidence: 0),
      ];
      for (final (total, pending, shown) in [
        (2, unsure, false),
        (2, [unsure.first, pendingTx(id: 'p3')], true),
        (9, unsure, true),
      ]) {
        await tester.pumpWidget(const SizedBox());
        await pumpHome(tester, stats: overviewOf(pending: total), pending: pending);
        expect(byKey('home-todo'), findsOneWidget);
        expect(byKey('todo-confirm-all'), shown ? findsOneWidget : findsNothing, reason: '$total 笔');
      }
    });

    testWidgets('最多露三笔，其余一行带过；点进去是账单页、只看待确认', (tester) async {
      await pumpHome(
        tester,
        stats: overviewOf(pending: 7),
        pending: [
          for (final id in ['p1', 'p2', 'p3', 'p4', 'p5']) pendingTx(id: id, merchant: '商户 $id'),
        ],
        repo: FakeConfirmRepo(),
      );

      expect(find.text('商户 p3'), findsOneWidget);
      expect(find.text('商户 p4'), findsNothing);
      expect(find.text('还有 4 笔待确认'), findsOneWidget);

      // 点掉一笔，后面的补上来，剩下的笔数跟着少。
      await tester.tap(byKey('todo-confirm-p1'));
      await tester.pumpAndSettle();
      expect(find.text('商户 p4'), findsOneWidget);
      expect(find.text('还有 3 笔待确认'), findsOneWidget);

      await tester.tap(byKey('todo-more-pending'));
      await tester.pumpAndSettle();
      final page = find.text('账单页');
      expect(page, findsOneWidget);
      expect(ProviderScope.containerOf(tester.element(page)).read(txFilterProvider).status, 'pending');
    });

    testWidgets('待确认的列表没取到：靠总览的笔数也给个入口', (tester) async {
      await pumpHome(tester, stats: overviewOf(pending: 2));
      expect(find.text('2 笔待确认'), findsOneWidget);
    });

    testWidgets('预算快到了、超了各说一次；点进去改预算；「知道了」就不再说', (tester) async {
      await pumpHome(
        tester,
        stats: overviewOf(
          budgets: const [
            nearBudget,
            BudgetProgress(scope: 'category', refId: 'c1', budgetCents: 100000, spentCents: 126000),
            BudgetProgress(scope: 'category', refId: 'c2', budgetCents: 100000, spentCents: 30000),
          ],
        ),
      );

      final near = find.text('家庭公共 预算只剩 ¥200.00');
      final over = find.text('餐饮 超预算 ¥260.00');
      expect(near, findsOneWidget);
      expect(over, findsOneWidget);
      expect(tester.getTopLeft(over).dy, lessThan(tester.getTopLeft(near).dy), reason: '超了的排前面');
      expect(find.textContaining('交通'), findsNothing);

      await tester.tap(find.descendant(of: find.ancestor(of: over, matching: find.byType(ListTile)), matching: find.byTooltip('知道了')));
      await tester.pumpAndSettle();
      expect(over, findsNothing);

      await tester.tap(near);
      await tester.pumpAndSettle();
      expect(find.text('设置 budgets'), findsOneWidget);
    });

    testWidgets('认出来的固定收支：一行说完，点进去是周期账单；「知道了」就不再提', (tester) async {
      await pumpHome(tester, stats: overviewOf(), suggestions: const [rent, phone]);

      expect(find.text('发现 2 笔固定收支，可以自动记'), findsOneWidget);
      expect(find.text('翠湖物业、中国移动'), findsOneWidget);

      await tester.tap(byKey('todo-recurring'));
      await tester.pumpAndSettle();
      expect(find.text('设置 recurring'), findsOneWidget);
      await tester.tap(find.byType(BackButton));
      await tester.pumpAndSettle();

      await tester.tap(find.byTooltip('知道了'));
      await tester.pumpAndSettle();
      expect(byKey('home-todo'), findsNothing);
    });

    testWidgets('没传上去的排最前面，点进去看原因', (tester) async {
      await pumpHome(tester, pending: [pendingTx()], failures: [failedUpload]);

      expect(find.text('1 笔没传上去'), findsOneWidget);
      expect(topOf(tester, 'todo-failed'), lessThan(topOf(tester, 'todo-tx-p1')));

      await tester.tap(byKey('todo-failed'));
      await tester.pumpAndSettle();
      expect(find.text('设置 server'), findsOneWidget);
    });

    testWidgets('上次备份没成：告诉管理员；知道了就收走，下一次又没成再说', (tester) async {
      final store = MemoryLocalStore();
      BackupStatus failed(String id) => BackupStatus(
        lastRun: BackupRun(id: id, ok: false, finishedAt: DateTime(2026, 9, 12, 3), message: '401'),
      );
      await pumpHome(tester, stats: overviewOf(), role: 'admin', backup: failed('b1'), store: store);
      expect(find.text('上次备份没成'), findsOneWidget);
      await tester.tap(find.byTooltip('知道了'));
      await tester.pumpAndSettle();
      expect(byKey('home-todo'), findsNothing);

      await tester.pumpWidget(const SizedBox());
      await pumpHome(tester, stats: overviewOf(), role: 'admin', backup: failed('b1'), store: store);
      expect(find.text('上次备份没成'), findsNothing, reason: '同一次不再提');

      await tester.pumpWidget(const SizedBox());
      await pumpHome(tester, stats: overviewOf(), role: 'admin', backup: failed('b2'), store: store);
      expect(find.text('上次备份没成'), findsOneWidget);
      await tester.tap(byKey('todo-backup'));
      await tester.pumpAndSettle();
      expect(find.text('设置 backup'), findsOneWidget);
    });

    testWidgets('备份没成不告诉普通成员；备份成了谁都不说', (tester) async {
      const failed = BackupStatus(lastRun: BackupRun(id: 'b1', ok: false));
      await pumpHome(tester, stats: overviewOf(), role: 'member', backup: failed);
      expect(byKey('home-todo'), findsNothing);

      await tester.pumpWidget(const SizedBox());
      await pumpHome(
        tester,
        stats: overviewOf(),
        role: 'admin',
        backup: const BackupStatus(lastRun: BackupRun(id: 'b1', ok: true)),
      );
      expect(byKey('home-todo'), findsNothing);
    });

    testWidgets('自动记账没开：说一句，点进去打开；知道了就收走', (tester) async {
      final store = MemoryLocalStore();
      await pumpHome(tester, stats: overviewOf(), listener: ListenerState.off, store: store);
      expect(find.text('自动记账还没开'), findsOneWidget);
      await tester.tap(byKey('todo-capture'));
      await tester.pumpAndSettle();
      expect(find.text('设置 capture'), findsOneWidget);

      await tester.pumpWidget(const SizedBox());
      await pumpHome(tester, stats: overviewOf(), listener: ListenerState.off, store: store);
      await tester.tap(find.byTooltip('知道了'));
      await tester.pumpAndSettle();
      expect(byKey('home-todo'), findsNothing);
    });

    testWidgets('在记、可小米没给自启动：说一句随时会停；知道了就收走，不和「还没开」混在一起', (tester) async {
      final store = MemoryLocalStore();
      await pumpHome(tester, stats: overviewOf(), listener: ListenerState.fragile, store: store);
      expect(find.text('自动记账随时会停'), findsOneWidget);
      await tester.tap(find.byTooltip('知道了'));
      await tester.pumpAndSettle();
      expect(byKey('home-todo'), findsNothing);

      await tester.pumpWidget(const SizedBox());
      await pumpHome(tester, stats: overviewOf(), listener: ListenerState.fragile, store: store);
      expect(byKey('home-todo'), findsNothing);
      await tester.pumpWidget(const SizedBox());
      await pumpHome(tester, stats: overviewOf(), listener: ListenerState.off, store: store);
      expect(find.text('自动记账还没开'), findsOneWidget);
    });

    testWidgets('本来在记、现在停了：收起过「还没开」也照说；收起来只管这个月', (tester) async {
      final store = MemoryLocalStore();
      await pumpHome(tester, stats: overviewOf(), listener: ListenerState.off, store: store);
      await tester.tap(find.byTooltip('知道了'));
      await tester.pumpAndSettle();
      expect(byKey('home-todo'), findsNothing);

      for (final (state, title) in [
        (ListenerState.stopped, '自动记账停了'),
        (ListenerState.disconnected, '自动记账断开了'),
      ]) {
        await tester.pumpWidget(const SizedBox());
        await pumpHome(tester, stats: overviewOf(), listener: state, store: store);
        expect(find.text(title), findsOneWidget);
        await tester.tap(find.byTooltip('知道了'));
        await tester.pumpAndSettle();
        expect(byKey('home-todo'), findsNothing);
      }
      final dismissed = await store.read<Map<String, dynamic>>(PerkDismissedController.storeKey);
      expect(dismissed!.keys, contains('capture-stopped:${Dates.currentMonth()}'));
    });

    testWidgets('iPhone 上看快捷指令：没连上、连上了却好久没动静才说', (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      final address = Uri.parse('https://x.dev/api/v1/inbox/t');
      final now = DateTime.now();
      for (final (usedAt, title) in [
        (null, '自动记账还没开'),
        (now.subtract(const Duration(days: 9)), '自动记账断开了'),
        (now, null),
      ]) {
        await tester.pumpWidget(const SizedBox());
        await pumpHome(tester, stats: overviewOf(), inbox: Inbox(address: address, usedAt: usedAt));
        if (title == null) {
          expect(byKey('home-todo'), findsNothing);
        } else {
          expect(find.text(title), findsOneWidget);
        }
      }
      expect(find.textContaining('系统没把通知交过来'), findsNothing);
      debugDefaultTargetPlatformOverride = null;
    });

    testWidgets('自动记账开着、或者这台设备本来就不支持：都不说', (tester) async {
      await pumpHome(tester, stats: overviewOf(), listener: ListenerState.on);
      expect(byKey('home-todo'), findsNothing);

      await tester.pumpWidget(const SizedBox());
      await pumpHome(tester, stats: overviewOf());
      expect(byKey('home-todo'), findsNothing);
    });

    testWidgets('除了待确认还有五件：先露三件，「还有 2 件」点开全露；四件就不折叠', (tester) async {
      BudgetProgress over(String scope, String id, int spent) =>
          BudgetProgress(scope: scope, refId: id, budgetCents: 100000, spentCents: spent);
      final four = [
        over('fund', 'f1', 150000),
        over('fund', 'f2', 140000),
        over('category', 'c1', 130000),
        over('category', 'c2', 120000),
      ];
      await pumpHome(tester, stats: overviewOf(budgets: four), suggestions: const [rent], size: const Size(390, 1200));

      // 板块卡片上也写着自己超了多少：只数「待处理」里的。
      final overs = find.descendant(of: byKey('home-todo'), matching: find.textContaining('超预算'));
      expect(overs, findsNWidgets(3));
      expect(find.text('还有 2 件'), findsOneWidget);
      await tester.tap(byKey('todo-more'));
      await tester.pumpAndSettle();
      expect(overs, findsNWidgets(4));
      expect(byKey('todo-recurring'), findsOneWidget);
      expect(byKey('todo-more'), findsNothing);

      await tester.pumpWidget(const SizedBox());
      await pumpHome(tester, stats: overviewOf(budgets: four), size: const Size(390, 1200));
      expect(overs, findsNWidgets(4));
      expect(byKey('todo-more'), findsNothing);
    });

    testWidgets('看着别的月份时，待处理说的还是现在', (tester) async {
      await pumpHome(tester, pending: [pendingTx()]);
      await tester.tap(find.byTooltip('上一月'));
      await tester.pumpAndSettle();
      expect(byKey('todo-tx-p1'), findsOneWidget);
    });
  });

  group('连不上服务器：一屏只说一次', () {
    testWidgets('有上次的数：顶上说一行，数照样在', (tester) async {
      await pumpHome(tester, stats: overviewOf(stale: true), recentError: offlineError);

      expect(find.textContaining('连不上服务器'), findsOneWidget);
      expect(find.text('¥3,210.00'), findsOneWidget);
      expect(find.text('最近流水'), findsNothing, reason: '没取到又没缓存：不再摆一个空段');
    });

    testWidgets('一个数都没有：在本月合计那里说，带重试；流水那段不再重复', (tester) async {
      await pumpHome(tester, statsError: offlineError, recentError: offlineError);
      await tester.scrollUntilVisible(byKey('assets-card'), 200, scrollable: find.byType(Scrollable).first);

      expect(find.textContaining('连不上服务器', skipOffstage: false), findsOneWidget);
      expect(find.text('重试', skipOffstage: false), findsOneWidget);
      expect(find.text('最近流水', skipOffstage: false), findsNothing);
    });

    testWidgets('只有流水没取到：在流水那段说', (tester) async {
      await pumpHome(tester, stats: overviewOf(), recentError: const ApiException(500, 'internal', '服务器出错了'));
      await tester.scrollUntilVisible(find.text('服务器出错了'), 200, scrollable: find.byType(Scrollable).first);
      expect(find.text('最近流水'), findsOneWidget);
    });
  });

  testWidgets('最近流水为空时教一句并给主操作', (tester) async {
    await pumpHome(tester);
    // 首页上面还有资产概览，最近流水在下面：滚过去看。
    await tester.scrollUntilVisible(find.text('这个月还没有流水'), 300, scrollable: find.byType(Scrollable).first);

    expect(find.text('这个月还没有流水'), findsOneWidget);
    expect(find.widgetWithText(FilledButton, '记一笔'), findsOneWidget);
    expect(find.widgetWithText(TextButton, '导入账单'), findsOneWidget);
  });

  testWidgets('最近流水按 TxTile 渲染金额', (tester) async {
    await pumpHome(tester, recent: [recentTx]);
    await tester.scrollUntilVisible(find.text('菜市场'), 300, scrollable: find.byType(Scrollable).first);

    expect(find.text('菜市场'), findsOneWidget);
    expect(find.text('−¥88.00'), findsOneWidget);
    expect(find.textContaining(Dates.whenLabel(recentTx.occurredAt)), findsWidgets, reason: '没按天分组，每行自己说是哪天的');
  });

  test('最近流水只要确认过的：待确认的在上面「待处理」里，不列两遍', () async {
    final repo = FakeConfirmRepo();
    final container = ProviderContainer(overrides: [transactionsRepoProvider.overrideWithValue(repo)]);
    addTearDown(container.dispose);
    container.listen(recentTxProvider, (_, _) {});
    await container.read(recentTxProvider.future);
    expect(repo.listed.single.status, 'confirmed');
  });

  testWidgets('宽屏：财富搬到右栏，待处理留在主栏、排在资产前面', (tester) async {
    await pumpHome(tester, pending: [pendingTx()], recent: [recentTx], size: const Size(1400, 1000));

    expect(find.text('财富'), findsOneWidget);
    expect(tester.getTopLeft(find.text('财富')).dx, greaterThan(800));
    expect(tester.getTopLeft(find.text('待处理')).dx, lessThan(800));
    expect(topOf(tester, 'home-todo'), lessThan(topOf(tester, 'assets-card')));
  });

  testWidgets('长辈的大字号（1.3×）：手机宽度上板块卡、待处理的几种行都不溢出', (tester) async {
    tester.platformDispatcher.textScaleFactorTestValue = 1.3;
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    await pumpHome(
      tester,
      pending: [pendingTx(merchant: '北京市朝阳区某某连锁便利店（望京 SOHO 店）')],
      recent: [recentTx],
      suggestions: const [rent, phone],
      failures: [failedUpload],
      role: 'admin',
      backup: BackupStatus(lastRun: BackupRun(id: 'b1', ok: false, finishedAt: DateTime(2026, 9, 12, 3))),
      size: const Size(360, 780),
    );

    expect(tester.takeException(), isNull, reason: '不能有 RenderFlex overflow');
    expect(find.text('本月支出'), findsOneWidget);
    expect(byKey('todo-confirm-p1'), findsOneWidget);
    await tester.scrollUntilVisible(byKey('todo-recurring'), 200, scrollable: find.byType(Scrollable).first);
    expect(tester.takeException(), isNull);
  });
}
