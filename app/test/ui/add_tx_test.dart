import 'package:famledger/app/providers.dart';
import 'package:famledger/app/theme.dart';
import 'package:famledger/capture/merchant_memory.dart';
import 'package:famledger/data/api/api_client.dart';
import 'package:famledger/data/local/local_store.dart';
import 'package:famledger/data/local/outbox.dart';
import 'package:famledger/data/local/secure_store.dart';
import 'package:famledger/data/models/models.dart';
import 'package:famledger/data/repos/ledger_repo.dart';
import 'package:famledger/data/repos/recurring_repo.dart';
import 'package:famledger/data/repos/session_repo.dart';
import 'package:famledger/data/repos/transactions_repo.dart';
import 'package:famledger/ui/add_tx/add_tx_page.dart';
import 'package:flutter/foundation.dart' show debugDefaultTargetPlatformOverride;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';

/// 没有默认基金、没有「上次选择」——所以进页面时是「一个基金都没选中」的状态。
const LedgerData ledgerData = LedgerData(
  funds: [
    Fund(id: 'f1', name: '家庭公共', color: '#c36a4f'),
    Fund(id: 'f2', name: '个人零花', color: '#8678c9'),
  ],
  accounts: [
    Account(id: 'a1', name: '微信', kind: 'wechat'),
    Account(id: 'a2', name: '招行', kind: 'bank'),
  ],
  categories: [
    Category(id: 'c1', name: '餐饮', icon: 'restaurant'),
    Category(id: 'c2', name: '交通', icon: 'directions_bus'),
    Category(id: 'c9', name: '工资', kind: 'income', icon: 'payments'),
  ],
  members: [Member(id: 'm1', username: 'mama', displayName: '妈妈')],
);

class FakeLedger extends LedgerController {
  FakeLedger(this.data);

  final LedgerData data;

  @override
  Future<LedgerData> build() async => data;

  @override
  Future<void> sync({bool full = false}) async {}
}

/// 商户记忆：只给定好的几条，不去问服务端。
class FakeMemory extends MerchantMemoryController {
  FakeMemory([this.items = const []]);

  final List<MerchantHabit> items;

  @override
  Future<MerchantMemory> build() async => MerchantMemory(items);

  @override
  Future<void> refresh() async {}
}

/// 只记下草稿，不发网络；保存成功后页面会 pop，所以测试要带个路由。
class RecordingTxRepo extends TransactionsRepo {
  RecordingTxRepo({this.replaced, this.sameAs, this.held = false, this.offline = false})
    : super(
        api: ApiClient(baseUrl: 'http://127.0.0.1'),
        outbox: Outbox(MemoryLocalStore()),
      );

  /// 服务端说这笔顶掉了自动记的那一笔 / 早就记过了。
  final TxRef? replaced;
  final TxRef? sameAs;

  /// 账户余额是后来填准的，这笔旧账没动它。
  final bool held;
  final bool offline;

  TransactionDraft? lastDraft;
  final List<String> restored = [];
  final List<Map<String, dynamic>> learned = [];

  @override
  Future<Transaction> create(TransactionDraft draft) async {
    lastDraft = draft;
    final saved = draft.toOptimisticTransaction();
    return offline ? saved : saved.copyWith(pendingSync: false, replaced: replaced, sameAs: sameAs, balanceHeld: held);
  }

  @override
  Future<Transaction> restore(String id) async {
    restored.add(id);
    return lastDraft!.toOptimisticTransaction();
  }

  @override
  Future<void> learn(List<Map<String, dynamic>> samples) async => learned.addAll(samples);
}

/// 只记下「从哪一笔、按什么周期」建的。
class RecordingRecurringRepo implements RecurringRepo {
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
      name: '房贷',
      amountCents: 520000,
      period: period ?? Recurring.month,
      nextOn: '2026-10-05',
    );
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// 巷口面馆：每次都记得一样；翠湖超市：一会儿餐饮一会儿交通；城西健身：月费，每次同一个数。
const MerchantHabit noodles = MerchantHabit(
  key: '巷口面馆', label: '巷口面馆', type: 'expense', categoryId: 'c1', fundId: 'f1', accountId: 'a1', //
  count: 6, stable: true, lastOn: '2026-10-01',
);
const MerchantHabit market = MerchantHabit(
  key: '翠湖超市', label: '翠湖超市', type: 'expense', categoryId: 'c2', fundId: 'f2', accountId: 'a2', //
  count: 4, stable: false, lastOn: '2026-10-02',
);
const MerchantHabit gym = MerchantHabit(
  key: '城西健身', label: '城西健身', type: 'expense', categoryId: 'c1', fundId: 'f2', accountId: 'a2', //
  amountCents: 19900, count: 3, stable: true, lastOn: '2026-10-03',
);

/// 某一行摘要里写着什么。
Finder inRow(String name, String text) => find.descendant(
  of: find.byKey(ValueKey('tx-section-$name')),
  matching: find.text(text),
);

/// 表单比一屏长：先滚到看得见再点。
Future<void> tapShown(WidgetTester tester, Finder finder) async {
  await tester.ensureVisible(finder);
  await tester.pumpAndSettle();
  await tester.tap(finder);
  await tester.pumpAndSettle();
}

Future<void> pumpAddTx(
  WidgetTester tester, {
  LedgerData data = ledgerData,
  List<MerchantHabit> habits = const [],
}) async {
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
        ledgerProvider.overrideWith(() => FakeLedger(data)),
        merchantMemoryProvider.overrideWith(() => FakeMemory(habits)),
      ],
      child: MaterialApp(
        theme: buildTheme(Brightness.light),
        home: const AddTxPage(),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

Future<void> tapKeys(WidgetTester tester, String keys) async {
  for (final key in keys.split('')) {
    await tester.tap(find.byKey(ValueKey('key-$key')));
    await tester.pump();
  }
}

/// req1：保存失败时错误文案要出现在键盘上方的底部错误条（key: save-tx-error）里，
/// 不只是控制台。
Finder bottomError(String message) => find.descendant(
  of: find.byKey(const ValueKey('save-tx-error')),
  matching: find.text(message),
);

/// 带路由的版本：用来测「保存」之后真正发出去的草稿长什么样。
Future<void> pumpAddTxRouted(
  WidgetTester tester,
  RecordingTxRepo repo, {
  LedgerData data = ledgerData,
  List<MerchantHabit> habits = const [],
  RecurringRepo? recurring,
  OutboxFailure? retry,
}) async {
  tester.view.physicalSize = const Size(390, 900);
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  final router = GoRouter(
    initialLocation: '/add',
    routes: [
      GoRoute(path: '/add', builder: (context, state) => AddTxPage(retry: retry)),
      GoRoute(
        path: '/home',
        builder: (context, state) =>
            const Scaffold(body: Center(child: Text('回到首页'))),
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
        ledgerProvider.overrideWith(() => FakeLedger(data)),
        merchantMemoryProvider.overrideWith(() => FakeMemory(habits)),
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

void main() {
  testWidgets('敲 35.5 就显示 ¥35.50（两位小数当场补齐）', (tester) async {
    await pumpAddTx(tester);

    expect(find.text('¥0.00'), findsOneWidget);
    await tapKeys(tester, '35.5');

    expect(find.text('¥35.50'), findsOneWidget);
  });

  testWidgets('退格与小数位上限', (tester) async {
    await pumpAddTx(tester);

    await tapKeys(tester, '12.345');
    // 第三位小数按不进去。
    expect(find.text('¥12.34'), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('key-⌫')));
    await tester.pump();
    expect(find.text('¥12.30'), findsOneWidget);
  });

  testWidgets('没选基金就点保存，行内出校验提示', (tester) async {
    await pumpAddTx(tester);

    await tapKeys(tester, '35.5');
    await tester.tap(find.byKey(const ValueKey('save-tx')));
    await tester.pump();

    expect(bottomError('请选择一个板块'), findsOneWidget);
  });

  testWidgets('没输金额就点保存，提示先输金额', (tester) async {
    await pumpAddTx(tester);

    await tester.tap(find.byKey(const ValueKey('save-tx')));
    await tester.pump();

    expect(bottomError('请输入金额'), findsOneWidget);
  });

  testWidgets('选了基金之后校验提示就不再出现', (tester) async {
    await pumpAddTx(tester);

    await tapKeys(tester, '35.5');
    await tester.tap(find.byKey(const ValueKey('save-tx')));
    await tester.pump();
    expect(bottomError('请选择一个板块'), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('fund-f1')));
    await tester.pump();

    expect(find.text('请选择一个板块'), findsNothing);
  });

  testWidgets('默认基金会自动选中，收成一行', (tester) async {
    await pumpAddTx(
      tester,
      data: const LedgerData(
        funds: [Fund(id: 'f1', name: '家庭公共', isDefault: true)],
        categories: [Category(id: 'c1', name: '餐饮', icon: 'restaurant')],
      ),
    );

    expect(inRow('fund', '家庭公共'), findsOneWidget);
    expect(find.byKey(const ValueKey('fund-f1')), findsNothing, reason: '不用选就不铺开');

    await tapShown(tester, find.byKey(const ValueKey('tx-section-fund')));
    final chip = tester.widget<ChoiceChip>(
      find.byKey(const ValueKey('fund-f1')),
    );
    expect(chip.selected, isTrue);
  });

  testWidgets('切到收入后类别网格换成收入类别', (tester) async {
    await pumpAddTx(tester);

    expect(find.text('餐饮'), findsOneWidget);
    expect(find.text('工资'), findsNothing);

    await tester.tap(find.text('收入'));
    await tester.pumpAndSettle();

    expect(find.text('工资'), findsOneWidget);
    expect(find.text('餐饮'), findsNothing);
  });

  group('桌面（电脑上的网页、桌面端）', () {
    const desktopData = LedgerData(
      funds: [Fund(id: 'f1', name: '家庭公共', isDefault: true)],
      accounts: [Account(id: 'a1', name: '微信', kind: 'wechat')],
      categories: [Category(id: 'c1', name: '餐饮', icon: 'restaurant')],
    );

    // 测试框架在用例结束时检查平台覆盖已经还原（比 tearDown 早），所以在用例里自己收。
    Future<void> onDesktop(Future<void> Function() body) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.linux;
      try {
        await body();
      } finally {
        debugDefaultTargetPlatformOverride = null;
      }
    }

    testWidgets('金额是输入框、没有九宫格；敲进去的只留数字和两位小数；点保存按敲的数记', (tester) async {
      await onDesktop(() async {
        final repo = RecordingTxRepo();
        await pumpAddTxRouted(tester, repo, data: desktopData);

        final field = find.byKey(const ValueKey('amount-field'));
        expect(field, findsOneWidget);
        expect(find.byKey(const ValueKey('key-1')), findsNothing, reason: '有实体键盘不画九宫格');
        expect(find.byKey(const ValueKey('save-tx')), findsNothing);

        await tester.enterText(field, '1a2.345');
        await tester.pump();
        expect(tester.widget<TextField>(field).controller!.text, '12.34');

        await tester.tap(find.byKey(const ValueKey('save-tx-desktop')));
        await tester.pumpAndSettle();
        expect(repo.lastDraft?.amountCents, 1234);
      });
    });

    testWidgets('回车就保存', (tester) async {
      await onDesktop(() async {
        final repo = RecordingTxRepo();
        await pumpAddTxRouted(tester, repo, data: desktopData);
        await tester.enterText(find.byKey(const ValueKey('amount-field')), '12.5');
        await tester.testTextInput.receiveAction(TextInputAction.done);
        await tester.pumpAndSettle();
        expect(repo.lastDraft?.amountCents, 1250);
        expect(find.text('回到首页'), findsOneWidget);
      });
    });
  });

  testWidgets('转账只填账户对时，默认基金不许偷偷塞进去', (tester) async {
    final repo = RecordingTxRepo();
    await pumpAddTxRouted(
      tester,
      repo,
      // 存在一个「默认基金」：支出/收入会自动选中它，转账绝不能跟着带上。
      data: const LedgerData(
        funds: [Fund(id: 'f1', name: '家庭公共', isDefault: true)],
        accounts: [
          Account(id: 'a1', name: '微信', kind: 'wechat'),
          Account(id: 'a2', name: '招行', kind: 'bank'),
        ],
        categories: [Category(id: 'c1', name: '餐饮', icon: 'restaurant')],
      ),
    );

    await tester.tap(find.text('转账・拨款'));
    await tester.pumpAndSettle();
    await tapKeys(tester, '100');
    await tester.tap(find.byKey(const ValueKey('account-a1')));
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('to-account-a2')));
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('save-tx')));
    await tester.pumpAndSettle();

    final draft = repo.lastDraft;
    expect(draft, isNotNull);
    expect(draft!.type, Transaction.typeTransfer);
    expect(draft.amountCents, 10000);
    expect(draft.accountId, 'a1');
    expect(draft.toAccountId, 'a2');
    // 半对基金（fundId 有、toFundId 没有）会让服务端回 400 invalid_transfer。
    expect(draft.fundId, isNull);
    expect(draft.toFundId, isNull);
  });

  testWidgets('从支出切到转账：单边选的基金不会残留成半对', (tester) async {
    final repo = RecordingTxRepo();
    await pumpAddTxRouted(
      tester,
      repo,
      data: const LedgerData(
        funds: [Fund(id: 'f1', name: '家庭公共')],
        accounts: [
          Account(id: 'a1', name: '微信', kind: 'wechat'),
          Account(id: 'a2', name: '招行', kind: 'bank'),
        ],
        categories: [Category(id: 'c1', name: '餐饮', icon: 'restaurant')],
      ),
    );

    // 先在支出模式下挑一个基金（单边），再切到转账。
    await tester.tap(find.byKey(const ValueKey('fund-f1')));
    await tester.pump();
    await tester.tap(find.text('转账・拨款'));
    await tester.pumpAndSettle();

    // 切过来之后那一边应该已经没选中了。
    expect(
      tester.widget<ChoiceChip>(find.byKey(const ValueKey('fund-f1'))).selected,
      isFalse,
    );

    await tapKeys(tester, '100');
    await tester.tap(find.byKey(const ValueKey('account-a1')));
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('to-account-a2')));
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('save-tx')));
    await tester.pumpAndSettle();

    expect(repo.lastDraft!.fundId, isNull);
    expect(repo.lastDraft!.toFundId, isNull);
  });

  testWidgets('转账只填了基金的一边：本地就说清楚，不等服务端 400', (tester) async {
    await pumpAddTx(tester);

    await tester.tap(find.text('转账・拨款'));
    await tester.pumpAndSettle();
    await tapKeys(tester, '100');
    // 账户填了完整一对，基金只填转出那一边。
    await tester.tap(find.byKey(const ValueKey('account-a1')));
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('to-account-a2')));
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('fund-f1')));
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('save-tx')));
    await tester.pump();

    expect(bottomError('板块只填了一边：两边都填，或者都留空'), findsOneWidget);
  });

  testWidgets('芯片再点一下可以取消选择', (tester) async {
    await pumpAddTx(tester);

    await tester.tap(find.byKey(const ValueKey('fund-f1')));
    await tester.pump();
    expect(
      tester.widget<ChoiceChip>(find.byKey(const ValueKey('fund-f1'))).selected,
      isTrue,
    );

    await tester.tap(find.byKey(const ValueKey('fund-f1')));
    await tester.pump();
    expect(
      tester.widget<ChoiceChip>(find.byKey(const ValueKey('fund-f1'))).selected,
      isFalse,
    );

    // 取消之后保存，校验提示要回来（不能被「上次记住的」偷偷补上）。
    await tapKeys(tester, '10');
    await tester.tap(find.byKey(const ValueKey('save-tx')));
    await tester.pump();
    expect(bottomError('请选择一个板块'), findsOneWidget);
  });

  testWidgets('转账模式两对都没填时说清楚要填什么', (tester) async {
    await pumpAddTx(tester);

    await tester.tap(find.text('转账・拨款'));
    await tester.pumpAndSettle();
    await tapKeys(tester, '100');
    await tester.tap(find.byKey(const ValueKey('save-tx')));
    await tester.pump();

    expect(bottomError('转账至少要填一对：账户→账户，或板块→板块'), findsOneWidget);
  });

  group('同名商户以前怎么记，这回就怎么带出来', () {
    testWidgets('点一下常记的商户：名字、类别、板块、账户都填好，敲个金额就能保存', (tester) async {
      final repo = RecordingTxRepo();
      await pumpAddTxRouted(tester, repo, habits: const [noodles, market]);

      await tester.tap(find.byKey(const ValueKey('merchant-巷口面馆')));
      await tester.pumpAndSettle();
      expect(tester.widget<TextField>(find.byKey(const ValueKey('merchant-field'))).controller!.text, '巷口面馆');
      expect(inRow('category', '餐饮'), findsOneWidget, reason: '以前都记成餐饮：收成一行，不铺类别格');
      expect(find.byKey(const ValueKey('category-c2')), findsNothing);
      expect(inRow('fund', '家庭公共'), findsOneWidget);
      expect(inRow('account', '微信'), findsOneWidget);
      expect(find.byKey(const ValueKey('merchant-翠湖超市')), findsNothing, reason: '认出来了就不再给联想');

      await tapKeys(tester, '18');
      await tester.tap(find.byKey(const ValueKey('save-tx')));
      await tester.pumpAndSettle();
      final draft = repo.lastDraft!;
      expect(draft.amountCents, 1800);
      expect(draft.merchant, '巷口面馆');
      expect((draft.categoryId, draft.fundId, draft.accountId), ('c1', 'f1', 'a1'));
      expect(repo.learned, isEmpty, reason: '都是带出来的，不拿自己猜的去教自己');
      expect(find.text('回到首页'), findsOneWidget);
    });

    testWidgets('敲几个字就联想；记过不止一次的才进「常记」', (tester) async {
      const once = MerchantHabit(
        key: '翠湖花店', label: '翠湖花店', type: 'expense', categoryId: 'c1', count: 1, stable: true, lastOn: '2026-10-04', //
      );
      await pumpAddTx(tester, habits: const [once, noodles, market]);
      expect(find.byKey(const ValueKey('merchant-巷口面馆')), findsOneWidget);
      expect(find.byKey(const ValueKey('merchant-翠湖花店')), findsNothing);

      await tester.enterText(find.byKey(const ValueKey('merchant-field')), '翠湖');
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('merchant-翠湖花店')), findsOneWidget);
      expect(find.byKey(const ValueKey('merchant-翠湖超市')), findsOneWidget);
      expect(find.byKey(const ValueKey('merchant-巷口面馆')), findsNothing);
    });

    testWidgets('以前记得不一样的商户：类别还铺着，只是先选上次那个', (tester) async {
      await pumpAddTx(tester, habits: const [market]);
      await tester.enterText(find.byKey(const ValueKey('merchant-field')), '翠湖超市');
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('tx-section-category')), findsNothing);
      expect(find.byKey(const ValueKey('category-c1')), findsOneWidget);
      expect(inRow('fund', '个人零花'), findsOneWidget);
    });

    testWidgets('亲手点过的不被商户盖掉；点过的类别才拿去教自动识别', (tester) async {
      final repo = RecordingTxRepo();
      await pumpAddTxRouted(tester, repo, habits: const [noodles]);
      await tapShown(tester, find.byKey(const ValueKey('category-c2')));
      await tapShown(tester, find.byKey(const ValueKey('fund-f2')));
      // 表单是按需建的：滚回顶上，常记的那一排才在。
      await tester.drag(find.byKey(const ValueKey('fund-f2')), const Offset(0, 900));
      await tester.pumpAndSettle();
      await tapShown(tester, find.byKey(const ValueKey('merchant-巷口面馆')));
      expect(inRow('category', '交通'), findsOneWidget);
      expect(inRow('fund', '个人零花'), findsOneWidget);
      expect(inRow('account', '微信'), findsOneWidget, reason: '没点过的账户还是跟着商户');

      await tapKeys(tester, '9');
      await tester.tap(find.byKey(const ValueKey('save-tx')));
      await tester.pumpAndSettle();
      expect((repo.lastDraft!.categoryId, repo.lastDraft!.fundId, repo.lastDraft!.accountId), ('c2', 'f2', 'a1'));
      expect(repo.learned, hasLength(1));
      expect(repo.learned.single['categoryId'], 'c2');
      expect(repo.learned.single['fundId'], 'f2');
    });

    testWidgets('删掉、归档了的板块账户类别不带', (tester) async {
      const stale = MerchantHabit(
        key: '巷口面馆', label: '巷口面馆', type: 'expense', categoryId: '没了', fundId: 'f2', accountId: '没了', //
        count: 6, stable: true, lastOn: '2026-10-01',
      );
      final repo = RecordingTxRepo();
      await pumpAddTxRouted(
        tester,
        repo,
        habits: const [stale],
        data: const LedgerData(
          funds: [
            Fund(id: 'f1', name: '家庭公共', isDefault: true),
            Fund(id: 'f2', name: '旧钱袋', archived: true),
          ],
          accounts: [Account(id: 'a1', name: '微信', kind: 'wechat')],
          categories: [Category(id: 'c1', name: '餐饮', icon: 'restaurant')],
        ),
      );
      await tester.tap(find.byKey(const ValueKey('merchant-巷口面馆')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('category-c1')), findsOneWidget, reason: '类别没了就还得自己选');
      expect(inRow('fund', '家庭公共'), findsOneWidget);
      await tapKeys(tester, '18');
      await tester.tap(find.byKey(const ValueKey('save-tx')));
      await tester.pumpAndSettle();
      expect((repo.lastDraft!.categoryId, repo.lastDraft!.fundId, repo.lastDraft!.accountId), (null, 'f1', null));
    });

    testWidgets('月费这种每次一个数的连金额也带上；再敲数字是重输，换个商户就换掉', (tester) async {
      await pumpAddTx(tester, habits: const [noodles, gym]);
      await tester.tap(find.byKey(const ValueKey('merchant-城西健身')));
      await tester.pumpAndSettle();
      expect(find.text('¥199.00'), findsOneWidget);

      await tapKeys(tester, '25');
      expect(find.text('¥25.00'), findsOneWidget, reason: '不是接在 199 后面');

      await tester.enterText(find.byKey(const ValueKey('merchant-field')), '');
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('merchant-城西健身')));
      await tester.pumpAndSettle();
      expect(find.text('¥25.00'), findsOneWidget, reason: '自己敲的金额不动');
    });

    testWidgets('带出来的金额没人改过：换成别的商户就清掉', (tester) async {
      await pumpAddTx(tester, habits: const [noodles, gym]);
      await tester.tap(find.byKey(const ValueKey('merchant-城西健身')));
      await tester.pumpAndSettle();
      await tester.enterText(find.byKey(const ValueKey('merchant-field')), '');
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('merchant-巷口面馆')));
      await tester.pumpAndSettle();
      expect(find.text('¥0.00'), findsOneWidget);
    });
  });

  group('一屏只露要填的', () {
    testWidgets('商户在最上面；只有一个成员时不问是谁；备注、时间、重复都收成一行', (tester) async {
      await pumpAddTx(tester);
      tester.view.physicalSize = const Size(390, 1500);
      await tester.pumpAndSettle();
      final merchant = tester.getTopLeft(find.byKey(const ValueKey('merchant-field'))).dy;
      expect(merchant, lessThan(tester.getTopLeft(find.byKey(const ValueKey('category-c1'))).dy));
      expect(find.byKey(const ValueKey('tx-section-member')), findsNothing);
      for (final name in ['account', 'time', 'note', 'repeat']) {
        expect(find.byKey(ValueKey('tx-section-$name')), findsOneWidget);
      }
      expect(inRow('account', '没填'), findsOneWidget);
      expect(inRow('repeat', '不重复'), findsOneWidget);
      expect(find.byKey(const ValueKey('account-a1')), findsNothing);
    });

    testWidgets('有两个成员就有「成员」一行', (tester) async {
      await pumpAddTx(
        tester,
        data: const LedgerData(
          funds: [Fund(id: 'f1', name: '家庭公共', isDefault: true)],
          categories: [Category(id: 'c1', name: '餐饮', icon: 'restaurant')],
          members: [
            Member(id: 'm1', username: 'mama', displayName: '妈妈'),
            Member(id: 'm2', username: 'baba', displayName: '爸爸'),
          ],
        ),
      );
      await tapShown(tester, find.byKey(const ValueKey('tx-section-member')));
      await tapShown(tester, find.byKey(const ValueKey('member-m2')));
      expect(inRow('member', '爸爸'), findsOneWidget);
    });

    testWidgets('「保存」只有一个：平时在九宫格里，系统键盘把九宫格盖住时才到顶栏', (tester) async {
      await pumpAddTx(tester);
      expect(find.byKey(const ValueKey('save-tx')), findsOneWidget);
      expect(find.byKey(const ValueKey('save-tx-appbar')), findsNothing);

      tester.view.viewInsets = const FakeViewPadding(bottom: 300);
      addTearDown(tester.view.resetViewInsets);
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('save-tx')), findsNothing);
      expect(find.byKey(const ValueKey('save-tx-appbar')), findsOneWidget);
    });
  });

  group('重复：记这一笔，以后自动记', () {
    Future<void> fillMonthly(WidgetTester tester) async {
      await tapKeys(tester, '5200');
      await tapShown(tester, find.byKey(const ValueKey('fund-f1')));
      await tapShown(tester, find.byKey(const ValueKey('tx-section-repeat')));
      await tapShown(tester, find.byKey(const ValueKey('repeat-month')));
      await tester.tap(find.byKey(const ValueKey('save-tx')));
      await tester.pumpAndSettle();
    }

    testWidgets('选了每月：存完从这一笔建规则，并且说一声', (tester) async {
      final repo = RecordingTxRepo();
      final recurring = RecordingRecurringRepo();
      await pumpAddTxRouted(tester, repo, recurring: recurring);
      await fillMonthly(tester);
      expect(repo.lastDraft?.amountCents, 520000);
      expect(recurring.createdFrom, hasLength(1));
      expect(recurring.createdFrom.single.$2, Recurring.month);
      expect(find.textContaining('以后每月 5 号自动记一笔'), findsOneWidget);
    });

    testWidgets('这笔钱早就记过了，也选了每月：照样建，一句话说清', (tester) async {
      final recurring = RecordingRecurringRepo();
      await pumpAddTxRouted(tester, RecordingTxRepo(sameAs: const TxRef(id: 'm1', name: '爱奇艺会员')), recurring: recurring);
      await fillMonthly(tester);
      expect(recurring.createdFrom, hasLength(1));
      expect(find.textContaining('「爱奇艺会员」已经记过了，没有再记，以后每月'), findsOneWidget);
    });

    for (final (what, replaced, rules) in [
      ('替下的本来就是周期账单记的：不用再建一条', const TxRef(id: 'auto1', recurringId: 'r1', name: '房贷'), 0),
      ('替下的是付款时抓到的那条：照样建', const TxRef(id: 'cap1', name: '王先生'), 1),
    ]) {
      testWidgets(what, (tester) async {
        final recurring = RecordingRecurringRepo();
        await pumpAddTxRouted(tester, RecordingTxRepo(replaced: replaced), recurring: recurring);
        await fillMonthly(tester);
        expect(recurring.createdFrom, hasLength(rules));
        expect(find.textContaining('替下了自动记的「${replaced.name}」'), findsOneWidget);
        expect(find.text('两笔都留'), findsOneWidget);
      });
    }

    testWidgets('断网：账先存着，说清楚重复没设上', (tester) async {
      final repo = RecordingTxRepo(offline: true);
      final recurring = RecordingRecurringRepo();
      await pumpAddTxRouted(tester, repo, recurring: recurring);
      await fillMonthly(tester);
      expect(recurring.createdFrom, isEmpty);
      expect(find.text('已离线保存。「重复」要联网后再设一次'), findsOneWidget);
    });
  });

  testWidgets('带着没传上去的一笔打开：照原样填好；其中已经没有了的板块重新猜', (tester) async {
    final repo = RecordingTxRepo();
    await pumpAddTxRouted(
      tester,
      repo,
      data: LedgerData(
        funds: const [Fund(id: 'f1', name: '家庭公共', isDefault: true)],
        accounts: ledgerData.accounts,
        categories: ledgerData.categories,
        members: ledgerData.members,
      ),
      retry: OutboxFailure(
        clientId: 'old',
        code: 'bad_request',
        message: '板块不存在',
        at: DateTime(2026, 9, 12),
        payload: const {
          'clientId': 'old',
          'type': 'income',
          'amountCents': 880000,
          'currency': 'CNY',
          'occurredAt': '2026-09-10T09:00:00+08:00',
          'fundId': 'gone',
          'accountId': 'a2',
          'categoryId': 'c9',
          'merchant': '公司',
          'note': '九月工资',
        },
      ),
    );
    expect(bottomError('上次没传上去：板块不存在'), findsOneWidget);
    await tapShown(tester, find.byKey(const ValueKey('save-tx')));

    final sent = repo.lastDraft!;
    expect(sent.type, Transaction.typeIncome);
    expect(sent.amountCents, 880000);
    expect(sent.fundId, 'f1');
    expect((sent.accountId, sent.categoryId, sent.merchant, sent.note), ('a2', 'c9', '公司', '九月工资'));
    expect(sent.occurredAt.toUtc(), DateTime.utc(2026, 9, 10, 1));
    expect(sent.clientId, isNot('old'));
  });

  testWidgets('手动记的顶掉了自动记的那一笔：说一声，点「两笔都留」就恢复', (tester) async {
    final repo = RecordingTxRepo(replaced: const TxRef(id: 'auto1', recurringId: 'r1', name: '房贷'));
    await pumpAddTxRouted(tester, repo);
    await tapKeys(tester, '5200');
    await tapShown(tester, find.byKey(const ValueKey('fund-f1')));
    await tester.tap(find.byKey(const ValueKey('save-tx')));
    await tester.pumpAndSettle();
    expect(find.textContaining('替下了自动记的「房贷」'), findsOneWidget);
    await tester.tap(find.text('两笔都留'));
    await tester.pumpAndSettle();
    expect(repo.restored, ['auto1']);
    expect(find.text('两笔都留着了'), findsOneWidget);
  });

  testWidgets('登记物品时已经记过这笔钱：说一声没有再记，点「两笔都留」就照记', (tester) async {
    final repo = RecordingTxRepo(sameAs: const TxRef(id: 'asset1', name: '洗衣机'));
    await pumpAddTxRouted(tester, repo);
    await tapKeys(tester, '3999');
    await tapShown(tester, find.byKey(const ValueKey('fund-f1')));
    await tester.tap(find.byKey(const ValueKey('save-tx')));
    await tester.pumpAndSettle();
    expect(find.text('「洗衣机」已经记过了，没有再记'), findsOneWidget);
    await tester.tap(find.text('两笔都留'));
    await tester.pumpAndSettle();
    expect(repo.restored, [repo.lastDraft!.clientId], reason: '留的是刚手记的这条');
    expect(find.text('两笔都留着了'), findsOneWidget);
  });

  testWidgets('补一笔填准余额之前的旧账：说一声余额没再动', (tester) async {
    await pumpAddTxRouted(tester, RecordingTxRepo(held: true));
    await tapKeys(tester, '35');
    await tapShown(tester, find.byKey(const ValueKey('fund-f1')));
    await tester.tap(find.byKey(const ValueKey('save-tx')));
    await tester.pumpAndSettle();
    expect(find.text('已记下 ¥35.00，账户余额是后来填准的，没再动它'), findsOneWidget);
  });

  testWidgets('大字号（1.3×）：金额区、类别格、键盘在 360 宽上都不溢出，键盘还能点', (tester) async {
    tester.platformDispatcher.textScaleFactorTestValue = 1.3;
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    await pumpAddTx(tester);
    expect(tester.takeException(), isNull, reason: '不能有 RenderFlex overflow');
    await tapKeys(tester, '35.5');
    expect(find.text('¥35.50'), findsOneWidget);
  });

}
