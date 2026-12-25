import 'dart:convert';

import 'package:famledger/app/providers.dart';
import 'package:famledger/app/theme.dart';
import 'package:famledger/core/dates.dart';
import 'package:famledger/data/api/api_client.dart';
import 'package:famledger/data/local/local_store.dart';
import 'package:famledger/data/local/secure_store.dart';
import 'package:famledger/data/models/rule.dart';
import 'package:famledger/data/repos/session_repo.dart';
import 'package:famledger/ui/funds/fund_form_page.dart';
import 'package:famledger/ui/settings/accounts_page.dart';
import 'package:famledger/ui/settings/budgets_page.dart';
import 'package:famledger/ui/settings/categories_page.dart';
import 'package:famledger/ui/settings/members_page.dart';
import 'package:famledger/ui/settings/rule_form.dart';
import 'package:famledger/ui/widgets/widgets.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

final String thisMonth = Dates.currentMonth();

http.Response jsonOk(Object body) => http.Response(
  jsonEncode(body),
  200,
  headers: {'content-type': 'application/json; charset=utf-8'},
);

final Map<String, dynamic> changesBody = {
  'since': 0,
  'next': 12,
  'more': false,
  'members': [
    {
      'id': 'm1',
      'username': 'mama',
      'displayName': '妈妈',
      'role': 'admin',
      'avatarEmoji': '👩',
    },
    {'id': 'm2', 'username': 'baba', 'displayName': '爸爸', 'role': 'member'},
  ],
  'accounts': [
    {
      'id': 'a1',
      'name': '工行储蓄卡',
      'kind': 'bank',
      'sortOrder': 0,
      'ownerMemberId': 'm1',
      'matchHints': {
        'cardTails': ['6688'],
      },
    },
    {'id': 'a2', 'name': '招行储蓄卡', 'kind': 'bank', 'sortOrder': 1},
    {'id': 'a3', 'name': '我的支付宝', 'kind': 'alipay', 'sortOrder': 2},
    {'id': 'a4', 'name': '钱包', 'kind': 'cash', 'sortOrder': 3, 'archived': true},
  ],
  'funds': [
    {'id': 'f1', 'name': '家庭公共', 'kind': 'shared', 'sortOrder': 0},
    {'id': 'f2', 'name': '个人零花', 'kind': 'personal', 'sortOrder': 1},
    {'id': 'f3', 'name': '旅行基金', 'kind': 'goal', 'sortOrder': 2},
  ],
  'categories': [
    {'id': 'c1', 'name': '餐饮', 'kind': 'expense', 'sortOrder': 0},
    {'id': 'c1a', 'name': '早餐', 'kind': 'expense', 'parentId': 'c1', 'sortOrder': 1},
    {'id': 'c3', 'name': '交通', 'kind': 'expense', 'sortOrder': 2},
    {'id': 'c2', 'name': '工资', 'kind': 'income', 'sortOrder': 0},
  ],
  'transactions': [],
  'budgets': [
    {'id': 'b1', 'scope': 'fund', 'refId': 'f1', 'month': '*', 'amountCents': 200000},
    // f2 只有「仅本月」那一行，f3 什么都没有。
    {'id': 'b2', 'scope': 'fund', 'refId': 'f2', 'month': thisMonth, 'amountCents': 100000},
  ],
  'rules': [
    {
      'id': 'r1',
      'priority': 10,
      'field': 'merchant',
      'op': 'contains',
      'pattern': '星巴克',
      'categoryId': 'c1',
      'enabled': true,
    },
  ],
};

Map<String, dynamic> overviewBody() => {
  'netWorthCents': 350000,
  'assetsCents': 350000,
  'cashCents': 350000,
  'liabilitiesCents': 0,
  'pendingCount': 0,
  'funds': [],
  'accounts': [
    {'accountId': 'a1', 'balanceCents': 100000},
    {'accountId': 'a2', 'balanceCents': 200000},
    {'accountId': 'a3', 'balanceCents': 50000},
  ],
  'month': {
    'expenseCents': 210000,
    'incomeCents': 0,
    'byFund': [
      {'fundId': 'f1', 'expenseCents': 210000},
    ],
    'byCategory': [],
    'byMember': [],
    'budgets': [
      {'scope': 'fund', 'refId': 'f1', 'budgetCents': 200000, 'spentCents': 210000},
    ],
  },
};

/// 假服务器。`PUT /*/reorder` 会像真服务端那样按下标改写 sortOrder，
/// 下一次 `/changes` 就带着新顺序回来 —— 不这么做就测不出「拖完真的存住了」。
///
/// [changes] 盖掉主数据里的同名表；[suggestions] 是预算建议；[failWhen] 命中的请求回「存不上」。
MockClient settingsApi({
  List<http.Request>? seen,
  bool statsFail = false,
  bool reorderFail = false,
  Map<String, dynamic> changes = const {},
  List<Map<String, dynamic>> suggestions = const [],
  bool Function(http.Request request)? failWhen,
}) {
  final sortOverride = <String, int>{};

  List<Map<String, dynamic>> rowsOf(String key) => [
    for (final row in changesBody[key] as List)
      {
        ...Map<String, dynamic>.from(row as Map),
        if (sortOverride.containsKey((row)['id']))
          'sortOrder': sortOverride[(row)['id']],
      },
  ];

  return MockClient((request) async {
    seen?.add(request);
    final path = request.url.path;
    if (failWhen?.call(request) ?? false) return boom('存不上');
    if (path.endsWith('/reorder')) {
      if (reorderFail) return boom('排序存不上');
      final ids = ((jsonDecode(request.body) as Map)['ids'] as List)
          .cast<String>();
      for (var i = 0; i < ids.length; i++) {
        sortOverride[ids[i]] = i;
      }
      return jsonOk(const {'items': []});
    }
    if (path.endsWith('/changes')) {
      return jsonOk({
        ...changesBody,
        'accounts': rowsOf('accounts'),
        'categories': rowsOf('categories'),
        ...changes,
      });
    }
    if (path.endsWith('/budgets/suggestions')) {
      return jsonOk({'months': const [], 'items': suggestions});
    }
    if (path.endsWith('/budgets') && request.method == 'PUT') {
      final body = bodyOf(request);
      return jsonOk({
        'budget': body['amountCents'] == null ? null : {'id': 'new-${body['refId']}', ...body},
      });
    }
    if (path.endsWith('/stats/overview')) {
      return statsFail ? boom('统计算不出来') : jsonOk(overviewBody());
    }
    // 其他写操作回什么无所谓，用例断言的是「发了什么请求」。
    return jsonOk(const {'id': 'x', 'name': 'x', 'kind': 'bank', 'scope': 'fund'});
  });
}

http.Response boom(String message) => http.Response(
  jsonEncode({
    'error': {'code': 'boom', 'message': message},
  }),
  500,
  headers: {'content-type': 'application/json'},
);

/// 请求体里那个 JSON。
Map<String, dynamic> bodyOf(http.Request request) =>
    jsonDecode(request.body) as Map<String, dynamic>;

http.Request? lastWhere(
  List<http.Request> seen,
  String method,
  String pathEnd,
) {
  for (final request in seen.reversed) {
    if (request.method == method && request.url.path.endsWith(pathEnd)) {
      return request;
    }
  }
  return null;
}

Future<ProviderContainer> boot(
  MockClient client, {
  String role = 'admin',
}) async {
  final secure = MemorySecureStore();
  secure.data[SessionRepo.baseUrlKey] = 'https://x.dev';
  secure.data[SessionRepo.sessionKey] = jsonEncode({
    'baseUrl': 'https://x.dev',
    'token': 'tok',
    'deviceId': 'dev',
    'me': {
      'id': role == 'admin' ? 'm1' : 'm2',
      'username': role == 'admin' ? 'mama' : 'baba',
      'displayName': role == 'admin' ? '妈妈' : '爸爸',
      'role': role,
    },
  });
  final repo = SessionRepo(secure: secure);
  await repo.restore();
  return ProviderContainer(
    overrides: [
      localStoreProvider.overrideWithValue(MemoryLocalStore()),
      secureStoreProvider.overrideWithValue(secure),
      sessionRepoProvider.overrideWithValue(repo),
      apiProvider.overrideWithValue(
        ApiClient(baseUrl: 'https://x.dev', token: 'tok', inner: client),
      ),
    ],
  );
}

/// 骨架是永动动画，不能 pumpAndSettle；手动推帧等请求落地。
Future<void> pumpPage(
  WidgetTester tester,
  ProviderContainer container,
  Widget page, {
  Size size = const Size(800, 1200),
}) async {
  addTearDown(container.dispose);
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  await tester.pumpWidget(
    UncontrolledProviderScope(
      container: container,
      child: MaterialApp(theme: buildTheme(Brightness.light), home: page),
    ),
  );
  for (var i = 0; i < 10; i++) {
    await tester.pump(const Duration(milliseconds: 100));
  }
}

/// 推几帧：弹层/对话框是滑上来的，一帧 pump 只够它开始动，点不到里面的按钮。
Future<void> settle(WidgetTester tester, {int frames = 6}) async {
  for (var i = 0; i < frames; i++) {
    await tester.pump(const Duration(milliseconds: 100));
  }
}

/// 把第 [from] 项挪到第 [to] 个位置。
///
/// 直接调 `ReorderableListView.onReorder`，不去模拟像素拖拽 —— 手势落点和动画
/// 时序跟机器负载有关，并发跑测试时会偶发失败（真出过）。这里要验的是「挪完
/// 之后顺序对不对、发出去的 ids 对不对」，跟手指怎么动没关系。
Future<void> reorderVia(WidgetTester tester, int from, int to) async {
  final list = tester.widget<ReorderableListView>(
    find.byType(ReorderableListView),
  );
  list.onReorder(from, to);
  await settle(tester);
}

/// 列表当前显示的顺序（按 widget 树的顺序读，不看坐标）。
List<String> listedTitles(WidgetTester tester) => [
  for (final tile in tester.widgetList<ListTile>(find.byType(ListTile)))
    if (tile.title case final Text text) text.data ?? '',
];

void main() {
  group('账户', () {
    testWidgets('现金流一组、合计写在标题上，每行带类型和余额；归档的折在最底下', (tester) async {
      await pumpPage(tester, await boot(settingsApi()), const AccountsPage());

      expect(find.text('现金流'), findsOneWidget);
      expect(find.text('投资账户'), findsNothing);
      expect(find.text('工行储蓄卡'), findsOneWidget);
      expect(find.text('招行储蓄卡'), findsOneWidget);
      expect(find.text('我的支付宝'), findsOneWidget);

      // 余额来自 /stats/overview 的 accounts
      expect(find.text('¥1,000.00'), findsOneWidget);
      expect(find.text('¥2,000.00'), findsOneWidget);
      // 合计就是净资产里的「现金流」，不再按银行卡、支付宝各报一遍小计。
      expect(find.text('¥3,500.00'), findsOneWidget);
      expect(find.text('¥3,000.00'), findsNothing);

      expect(find.text('钱包'), findsNothing);
      await tester.tap(find.text('已归档（1）'));
      await settle(tester);
      expect(find.text('钱包'), findsOneWidget);
    });

    testWidgets('账户行的副标题写类型、归属与识别线索', (tester) async {
      await pumpPage(tester, await boot(settingsApi()), const AccountsPage());
      expect(find.text('银行卡 · 妈妈 · 尾号 6688'), findsOneWidget);
      expect(find.text('支付宝 · 家庭共用'), findsOneWidget);
    });

    testWidgets('投资、股票账户另起一组，不写合计；只有一个账户时不立标题', (tester) async {
      Map<String, dynamic> account(String id, String name, String kind) => {'id': id, 'name': name, 'kind': kind};
      await pumpPage(
        tester,
        await boot(settingsApi(changes: {
          'accounts': [
            account('a1', '工行储蓄卡', 'bank'),
            account('s1', '华泰证券', 'stock'),
            account('i1', '余额理财', 'invest'),
          ],
        })),
        const AccountsPage(),
      );
      expect(find.text('现金流'), findsOneWidget);
      final invest = find.ancestor(of: find.text('投资账户'), matching: find.byType(SectionHeader));
      expect(tester.widget<SectionHeader>(invest).trailing, isNull);
      expect(listedTitles(tester), ['工行储蓄卡', '华泰证券', '余额理财']);

      await tester.pumpWidget(const SizedBox());
      await pumpPage(
        tester,
        await boot(settingsApi(changes: {
          'accounts': [account('a1', '工行储蓄卡', 'bank')],
        })),
        const AccountsPage(),
      );
      expect(find.text('工行储蓄卡'), findsOneWidget);
      expect(find.text('现金流'), findsNothing);
    });
  });

  group('账户表单', () {
    Future<List<http.Request>> open(WidgetTester tester, String? name) async {
      final seen = <http.Request>[];
      await pumpPage(
        tester,
        await boot(settingsApi(seen: seen)),
        const AccountsPage(),
        size: const Size(800, 1800),
      );
      await tester.tap(find.text(name ?? '添加账户'));
      await settle(tester);
      return seen;
    }

    Future<void> tapKey(WidgetTester tester, String key) async {
      await tester.tap(find.byKey(ValueKey(key)));
      await settle(tester);
    }

    Future<void> save(WidgetTester tester) async {
      await tester.tap(find.text('保存'));
      await settle(tester);
    }

    testWidgets('平时只摆常用的几项，图标、颜色、线索收进「更多」', (tester) async {
      await open(tester, null);
      expect(find.byKey(const ValueKey('account-initial-balance')), findsOneWidget);
      expect(find.byKey(const ValueKey('account-tails')), findsOneWidget, reason: '银行卡靠尾号认卡，直接问');
      expect(find.text('图标'), findsNothing);
      expect(find.text('关键字'), findsNothing);
      expect(find.text('图标、颜色、识别线索'), findsOneWidget);

      await tapKey(tester, 'account-kind-cash');
      expect(find.byKey(const ValueKey('account-tails')), findsNothing);
      await tester.tap(find.text('更多'));
      await settle(tester);
      expect(find.text('图标'), findsOneWidget);
      expect(find.byKey(const ValueKey('account-tails')), findsOneWidget);
    });

    testWidgets('编辑时外面是「现在余额」，初始余额退到「更多」里', (tester) async {
      await open(tester, '工行储蓄卡');
      expect(find.byKey(const ValueKey('account-current-balance')), findsOneWidget);
      expect(find.byKey(const ValueKey('account-initial-balance')), findsNothing);
      expect(find.text('初始余额、币种、图标、颜色、识别线索'), findsOneWidget);
    });

    for (final (what, kind, typed, hint, sent) in [
      ('问现在有多少，照实发', 'bank', '1234.5', '照实填现在有多少', {'currentBalanceCents': 123450}),
      ('空着就是从零开始记', 'bank', '', '照实填现在有多少', {'initialBalanceCents': 0}),
      ('欠着的填负数', 'credit', '-800', '已欠的钱填负数', {'currentBalanceCents': -80000}),
      ('投资账户只填现金：买了的理财另外记，填市值就算了两遍', 'invest', '500', '只填里面的现金；买了的理财另外记，别算进来', {'currentBalanceCents': 50000}),
      ('股票账户问的是投进去的本金', 'stock', '20000', '开始记之前已经投进去的本金', {'initialBalanceCents': 2000000}),
    ]) {
      testWidgets('新建账户：$what', (tester) async {
        final seen = await open(tester, null);
        await tester.enterText(find.byType(TextField).first, '新的');
        await tapKey(tester, 'account-kind-$kind');
        await tester.enterText(find.byKey(const ValueKey('account-initial-balance')), typed);
        await settle(tester);
        expect(find.textContaining(hint), findsOneWidget);
        await save(tester);
        final body = bodyOf(lastWhere(seen, 'POST', '/accounts')!);
        expect({for (final k in ['currentBalanceCents', 'initialBalanceCents']) if (body.containsKey(k)) k: body[k]}, sent);
      });
    }

    testWidgets('只改个名字：余额一个字都不带，不算重新填准', (tester) async {
      final seen = await open(tester, '工行储蓄卡');
      await tester.enterText(find.byType(TextField).first, '工行卡');
      await save(tester);
      final body = bodyOf(lastWhere(seen, 'PATCH', '/accounts/a1')!);
      expect(body['name'], '工行卡');
      expect(body.keys.where((k) => k.contains('Balance')), isEmpty);
    });

    testWidgets('新建支付宝账户：支付宝的通知默认就算它，不用手抄包名', (tester) async {
      final seen = await open(tester, null);
      await tester.enterText(find.byType(TextField).first, '我的支付宝');
      await tapKey(tester, 'account-kind-alipay');
      await tester.tap(find.text('更多'));
      await settle(tester);
      expect(find.text('支付宝的通知都算这个账户'), findsOneWidget);
      expect(find.byKey(const ValueKey('account-packages')), findsNothing);
      await save(tester);
      expect(bodyOf(lastWhere(seen, 'POST', '/accounts')!)['matchHints'], {
        'packages': ['com.eg.android.AlipayGphone'],
      });
    });

    testWidgets('新建支付宝账户但关掉那一项：什么线索都不带', (tester) async {
      final seen = await open(tester, null);
      await tester.enterText(find.byType(TextField).first, '我的支付宝');
      await tapKey(tester, 'account-kind-alipay');
      await tester.tap(find.text('更多'));
      await settle(tester);
      await tapKey(tester, 'account-own-app');
      await save(tester);
      expect(bodyOf(lastWhere(seen, 'POST', '/accounts')!)['matchHints'], isEmpty);
    });

    testWidgets('已有的支付宝账户没勾过就还是没勾，存一次不会悄悄打开', (tester) async {
      final seen = await open(tester, '我的支付宝');
      await tester.tap(find.text('更多'));
      await settle(tester);
      expect(tester.widget<SwitchListTile>(find.byKey(const ValueKey('account-own-app'))).value, isFalse);
      await save(tester);
      expect(bodyOf(lastWhere(seen, 'PATCH', '/accounts/a3')!)['matchHints'], isEmpty);
    });

    testWidgets('已有的支付宝账户在「更多」里勾上，存的就是支付宝的包名', (tester) async {
      final seen = await open(tester, '我的支付宝');
      await tester.tap(find.text('更多'));
      await settle(tester);
      await tapKey(tester, 'account-own-app');
      await save(tester);
      expect(bodyOf(lastWhere(seen, 'PATCH', '/accounts/a3')!)['matchHints'], {
        'packages': ['com.eg.android.AlipayGphone'],
      });
    });
  });

  group('成员', () {
    testWidgets('非管理员看不到任何写操作', (tester) async {
      await pumpPage(
        tester,
        await boot(settingsApi(), role: 'member'),
        const MembersPage(),
      );

      expect(find.text('妈妈'), findsOneWidget);
      expect(find.text('爸爸'), findsOneWidget);
      expect(find.text('添加成员'), findsNothing);
      expect(find.byType(FloatingActionButton), findsNothing);
      expect(find.byIcon(Icons.chevron_right), findsNothing);
      expect(find.text('只有管理员能添加成员、改角色或重置密码。'), findsOneWidget);

      // 点一下也不该弹出编辑表单
      await tester.tap(find.text('妈妈'));
      await settle(tester);
      expect(find.text('编辑成员'), findsNothing);
    });

    testWidgets('管理员能添加、能点开编辑', (tester) async {
      await pumpPage(tester, await boot(settingsApi()), const MembersPage());

      expect(find.text('添加成员'), findsOneWidget);
      await tester.tap(find.text('爸爸'));
      await settle(tester);
      expect(find.text('编辑成员'), findsOneWidget);
      expect(find.text('@baba'), findsOneWidget);
      // 管理员可以归档别人
      expect(find.text('归档'), findsOneWidget);
    });

    testWidgets('管理员改不了自己的角色，也归档不了自己', (tester) async {
      await pumpPage(tester, await boot(settingsApi()), const MembersPage());

      await tester.tap(find.text('妈妈'));
      await settle(tester);
      expect(find.text('这是你自己：角色与归档只能由别的管理员改。'), findsOneWidget);
      expect(find.text('归档'), findsNothing);
    });
  });

  group('类别', () {
    testWidgets('两个页签，子类别挂在父类别下面', (tester) async {
      await pumpPage(tester, await boot(settingsApi()), const CategoriesPage());

      expect(find.text('支出'), findsWidgets);
      expect(find.text('收入'), findsWidgets);
      expect(find.text('餐饮'), findsOneWidget);
      expect(find.text('早餐'), findsOneWidget);
      // 收入类别不该出现在支出页签里
      expect(find.text('工资'), findsNothing);
    });
  });

  group('预算', () {
    /// 主数据里一条预算都没有。
    const none = {'budgets': <Map<String, dynamic>>[]};

    /// 发出去的 `PUT /budgets`，按先后。
    List<Map<String, dynamic>> puts(List<http.Request> seen) => [
      for (final r in seen)
        if (r.method == 'PUT' && r.url.path.endsWith('/budgets')) bodyOf(r),
    ];

    Map<String, dynamic> advice(String refId, int cents, {String scope = 'category'}) => {
      'scope': scope,
      'refId': refId,
      'amountCents': cents,
    };

    testWidgets('先说还剩多少或超了多少，再说花了多少；没定过的不占地方', (tester) async {
      await pumpPage(tester, await boot(settingsApi()), const BudgetsPage());

      expect(find.text(Dates.monthLabel(thisMonth)), findsOneWidget);
      expect(find.text('家庭公共'), findsOneWidget);
      // 2100 花掉 / 2000 上限
      expect(find.text('超支 ¥100.00'), findsOneWidget);
      expect(find.text('花了 ¥2,100.00 / ¥2,000.00'), findsOneWidget);
      // f2 这个月单独定过 1000，一分没花
      expect(find.text('还剩 ¥1,000.00'), findsOneWidget);
      // f3 没定过预算：不列，要加走「添加预算」
      expect(find.text('旅行基金'), findsNothing);
      // 只有板块定过，用不着分组标题
      expect(find.text('板块'), findsNothing);
      expect(find.text('添加预算'), findsOneWidget);
    });

    testWidgets('窄屏大字号：月份切换不把标题挤没，也不撑破顶栏', (tester) async {
      tester.platformDispatcher.textScaleFactorTestValue = 1.5;
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      final container = await boot(settingsApi());
      await pumpPage(tester, container, const BudgetsPage(), size: const Size(360, 800));

      expect(tester.takeException(), isNull);
      final title = find.descendant(of: find.byType(AppBar), matching: find.text('预算'));
      expect(tester.getSize(title).width, greaterThan(40), reason: '「预算」两个字还看得见');
      expect(tester.getRect(find.byType(MonthSwitcher)).right, lessThanOrEqualTo(360));
    });

    testWidgets('点一条预算能改金额，默认每个月都按它', (tester) async {
      await pumpPage(tester, await boot(settingsApi()), const BudgetsPage());

      await tester.tap(find.text('家庭公共'));
      await settle(tester);
      expect(find.text('家庭公共 的预算'), findsOneWidget);
      expect(find.text('每月上限'), findsOneWidget);
      expect(find.text('只用在 ${Dates.monthLabel(thisMonth)}'), findsOneWidget);
      expect(
        tester.widget<SwitchListTile>(find.byKey(const ValueKey('budget-month-only'))).value,
        isFalse,
      );
      expect(find.text('删除预算'), findsOneWidget);
    });

    testWidgets('类别和板块都定过时分两组，类别在前', (tester) async {
      await pumpPage(
        tester,
        await boot(
          settingsApi(
            changes: {
              'budgets': [
                ...changesBody['budgets'] as List,
                {'id': 'b3', 'scope': 'category', 'refId': 'c1', 'month': '*', 'amountCents': 80000},
              ],
            },
          ),
        ),
        const BudgetsPage(),
      );

      double top(String text) => tester.getTopLeft(find.text(text)).dy;
      expect(top('类别'), lessThan(top('餐饮')));
      expect(top('餐饮'), lessThan(top('板块')));
      expect(top('板块'), lessThan(top('家庭公共')));
    });

    testWidgets('一条都没定过：按近三个月摆一份勾选清单，点一下全定成每月默认', (tester) async {
      final seen = <http.Request>[];
      await pumpPage(
        tester,
        await boot(
          settingsApi(
            seen: seen,
            changes: none,
            suggestions: [
              advice('c3', 30000),
              advice('c1', 260000),
              advice('c1a', 45000),
              // 板块不进清单：和类别一起定，同一笔钱要提醒两遍。
              advice('f1', 500000, scope: 'fund'),
              // 本机还没同步到的类别说不出名字，也不列。
              advice('gone', 90000),
            ],
          ),
        ),
        const BudgetsPage(),
      );

      expect(find.text('还没有预算'), findsOneWidget);
      // 花得多的在前
      expect(
        [
          for (final tile in tester.widgetList<CheckboxListTile>(find.byType(CheckboxListTile)))
            (tile.title! as Text).data,
        ],
        ['餐饮', '早餐', '交通'],
      );
      expect(find.text('¥2,600.00'), findsOneWidget);
      expect(find.text('家庭公共'), findsNothing);
      // 要按的都在清单底下，顶栏和右下角不再各摆一个
      expect(find.text('添加预算'), findsNothing);
      expect(find.text('自己定一条'), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey('budget-suggest-c1a')));
      await settle(tester);
      await tester.tap(find.text('定下这 2 条'));
      await settle(tester);

      expect(puts(seen), [
        {'scope': 'category', 'refId': 'c1', 'month': '*', 'amountCents': 260000},
        {'scope': 'category', 'refId': 'c3', 'month': '*', 'amountCents': 30000},
      ]);
      // 定完就是平常那份清单
      expect(find.byKey(const ValueKey('budget-create-all')), findsNothing);
      expect(find.byKey(const ValueKey('budget-category-c1')), findsOneWidget);
      expect(find.byKey(const ValueKey('budget-category-c3')), findsOneWidget);
      expect(find.text('还剩 ¥2,600.00'), findsOneWidget);
      expect(find.text('添加预算'), findsOneWidget);
    });

    testWidgets('清单里没有想管的：「自己定一条」照样挑得到板块', (tester) async {
      await pumpPage(
        tester,
        await boot(settingsApi(changes: none, suggestions: [advice('c1', 260000)])),
        const BudgetsPage(),
      );

      await tester.tap(find.text('自己定一条'));
      await settle(tester);
      final sheet = find.byType(BottomSheet);
      expect(find.descendant(of: sheet, matching: find.text('家庭公共')), findsOneWidget);
      expect(find.descendant(of: sheet, matching: find.text('餐饮')), findsOneWidget);
    });

    testWidgets('清单只默认勾前五条，一条都不勾就点不动', (tester) async {
      await pumpPage(
        tester,
        await boot(
          settingsApi(
            changes: {
              ...none,
              'categories': [
                for (var i = 0; i < 9; i++) {'id': 'k$i', 'name': '类别$i', 'kind': 'expense', 'sortOrder': i},
              ],
            },
            suggestions: [for (var i = 0; i < 9; i++) advice('k$i', 100000 - i * 5000)],
          ),
        ),
        const BudgetsPage(),
      );

      expect(find.byType(CheckboxListTile), findsNWidgets(8), reason: '最多摆八条');
      expect(find.text('定下这 5 条'), findsOneWidget);
      for (var i = 0; i < 5; i++) {
        await tester.tap(find.byKey(ValueKey('budget-suggest-k$i')));
        await settle(tester, frames: 2);
      }
      expect(find.text('先勾几条'), findsOneWidget);
      expect(tester.widget<FilledButton>(find.byKey(const ValueKey('budget-create-all'))).onPressed, isNull);
    });

    testWidgets('定到一半断了：说清还差几条，重试只补剩下的', (tester) async {
      final seen = <http.Request>[];
      var down = true;
      await pumpPage(
        tester,
        await boot(
          settingsApi(
            seen: seen,
            changes: none,
            suggestions: [advice('c1', 260000), advice('c1a', 45000), advice('c3', 30000)],
            failWhen: (r) =>
                down && r.method == 'PUT' && r.url.path.endsWith('/budgets') && bodyOf(r)['refId'] == 'c1a',
          ),
        ),
        const BudgetsPage(),
      );

      await tester.tap(find.text('定下这 3 条'));
      await settle(tester);
      expect(find.text('还有 2 条没定成：存不上'), findsOneWidget);
      expect(find.byKey(const ValueKey('budget-category-c1')), findsOneWidget, reason: '定成的那条已经算数');

      down = false;
      seen.clear();
      await tester.tap(find.text('重试'));
      await settle(tester);
      expect([for (final p in puts(seen)) p['refId']], ['c1a', 'c3'], reason: '定成的不再发一遍');
      expect(find.textContaining('没定成'), findsNothing);
      expect(find.byKey(const ValueKey('budget-category-c3')), findsOneWidget);
    });

    testWidgets('一条都没定过、也算不出建议：说清楚定了有什么用', (tester) async {
      await pumpPage(
        tester,
        await boot(settingsApi(changes: none)),
        const BudgetsPage(),
      );

      expect(find.text('还没有预算'), findsOneWidget);
      expect(find.text('给类别或板块定个每月上限，快花完了首页会提醒。'), findsOneWidget);
      expect(find.byType(CheckboxListTile), findsNothing);
      expect(find.text('添加预算'), findsOneWidget, reason: '只有正文里那一个');
      expect(find.widgetWithText(FilledButton, '添加预算'), findsOneWidget);
    });

    testWidgets('「添加预算」只列没定过的，挑一个就带着建议的金额打开', (tester) async {
      final seen = <http.Request>[];
      await pumpPage(
        tester,
        await boot(settingsApi(seen: seen, suggestions: [advice('c1', 260000)])),
        const BudgetsPage(),
      );

      await tester.tap(find.text('添加预算'));
      await settle(tester);
      final sheet = find.byType(BottomSheet);
      expect(find.descendant(of: sheet, matching: find.text('家庭公共')), findsNothing, reason: '定过的不列');
      expect(find.descendant(of: sheet, matching: find.text('旅行基金')), findsOneWidget);
      expect(find.text('建议 ¥2,600.00'), findsOneWidget);
      await tester.tap(find.text('餐饮'));
      await settle(tester);

      TextField amount() => tester.widget<TextField>(find.byKey(const ValueKey('budget-amount')));
      expect(find.text('餐饮 的预算'), findsOneWidget);
      expect(amount().controller!.text, '2600.00');
      expect(find.text('填上'), findsNothing, reason: '已经是这个数了');

      await tester.enterText(find.byKey(const ValueKey('budget-amount')), '3000');
      await settle(tester);
      await tester.tap(find.text('填上'));
      await settle(tester);
      expect(amount().controller!.text, '2600.00');

      await tester.tap(find.text('保存'));
      await settle(tester);
      expect(puts(seen), [
        {'scope': 'category', 'refId': 'c1', 'month': '*', 'amountCents': 260000},
      ]);
    });

    testWidgets('金额没填就说清楚要填什么，不发请求', (tester) async {
      final seen = <http.Request>[];
      await pumpPage(tester, await boot(settingsApi(seen: seen)), const BudgetsPage());

      await tester.tap(find.text('家庭公共'));
      await settle(tester);
      await tester.enterText(find.byKey(const ValueKey('budget-amount')), '');
      await tester.tap(find.text('保存'));
      await settle(tester);
      expect(find.text('填一个大于 0 的金额，比如 1500。'), findsOneWidget);
      expect(puts(seen), isEmpty);
    });
  });

  group('识别规则', () {
    Future<void> openMore(WidgetTester tester) async {
      await tester.tap(find.text('更多'));
      await tester.pumpAndSettle();
    }

    testWidgets('平时只有三样：商户包含什么、归到哪个类别、哪个板块', (tester) async {
      final seen = <http.Request>[];
      await pumpPage(
        tester,
        await boot(settingsApi(seen: seen)),
        const Scaffold(body: RuleFormSheet()),
      );

      expect(find.text('商户包含'), findsOneWidget);
      expect(find.text('归到类别'), findsOneWidget);
      expect(find.text('归到板块'), findsOneWidget);
      expect(find.byType(SegmentedButton<String>), findsNothing);
      expect(find.text('优先级'), findsNothing);

      await tester.enterText(find.byType(TextField), '星巴克');
      await tester.tap(find.text('保存'));
      await settle(tester);
      expect(find.text('命中之后要填什么？至少选一个类别、板块、账户或成员。'), findsOneWidget);
      expect(lastWhere(seen, 'POST', '/rules'), isNull);
    });

    testWidgets('「更多」里有改过的项就摊开；停用着的规则存完还是停用', (tester) async {
      final seen = <http.Request>[];
      await pumpPage(
        tester,
        await boot(settingsApi(seen: seen)),
        const Scaffold(
          body: RuleFormSheet(
            rule: Rule(
              id: 'r1',
              priority: 5,
              field: 'text',
              op: 'contains',
              pattern: '美团',
              accountId: 'a1',
              enabled: false,
            ),
          ),
        ),
      );

      expect(find.text('原文包含'), findsOneWidget);
      expect(find.text('优先级'), findsOneWidget);
      await tester.ensureVisible(find.text('保存'));
      await tester.tap(find.text('保存'));
      await settle(tester);
      final body = bodyOf(lastWhere(seen, 'PATCH', '/rules/r1')!);
      expect(body['enabled'], false);
      expect(body['priority'], 5);
      expect(body['field'], 'text');
    });

    testWidgets('「测试匹配」用的就是自动记账那套匹配', (tester) async {
      await pumpPage(
        tester,
        await boot(settingsApi()),
        const Scaffold(body: RuleFormSheet()),
      );

      await tester.enterText(find.byType(TextField), '星巴克');
      await openMore(tester);
      final sample = find.byKey(const ValueKey('rule-sample'));
      await tester.ensureVisible(sample);
      await tester.enterText(sample, '星巴克咖啡 支付 35 元');
      await tester.pump();
      expect(find.text('命中，会按这条规则填'), findsOneWidget);

      await tester.enterText(sample, '肯德基 支付 35 元');
      await tester.pump();
      expect(find.text('没命中'), findsOneWidget);
    });

    testWidgets('正则写错了当场说，不等到半夜', (tester) async {
      await pumpPage(
        tester,
        await boot(settingsApi()),
        const Scaffold(body: RuleFormSheet()),
      );

      await openMore(tester);
      await tester.tap(find.text('正则'));
      await tester.pump();
      expect(find.text('商户匹配正则'), findsOneWidget);
      await tester.enterText(find.byType(TextField).at(0), '[未闭合');
      await tester.pump();
      expect(
        find.textContaining('正则不对'),
        findsOneWidget,
        reason: '正则编译不过要在输入框下面直接说',
      );
    });
  });

  group('归档（回归：以前发的是 DELETE）', () {
    testWidgets('归档账户走 PATCH archived，不发 DELETE', (tester) async {
      final seen = <http.Request>[];
      await pumpPage(
        tester,
        await boot(settingsApi(seen: seen)),
        const AccountsPage(),
      );

      await tester.tap(find.text('工行储蓄卡'));
      await settle(tester);
      // 表单多了「现在余额」「看流水 / 删除」，归档按钮在下面：先滚过去。
      await tester.ensureVisible(find.text('归档'));
      await settle(tester);
      await tester.tap(find.text('归档'));
      await settle(tester);
      // 二次确认
      await tester.tap(find.widgetWithText(FilledButton, '归档'));
      await settle(tester);

      final patch = lastWhere(seen, 'PATCH', '/accounts/a1');
      expect(patch, isNotNull, reason: '归档应该是 PATCH {archived:true}');
      expect(bodyOf(patch!)['archived'], true);
      // DELETE 是软删打墓碑：行会从各设备消失，还会被 409 挡，绝不能用。
      expect(seen.any((r) => r.method == 'DELETE'), isFalse);
    });

    testWidgets('编辑账户填「现在余额」= 校准：发 currentBalanceCents，不发初始余额；初始余额跟着联动显示', (tester) async {
      final seen = <http.Request>[];
      await pumpPage(
        tester,
        await boot(settingsApi(seen: seen)),
        const AccountsPage(),
      );

      await tester.tap(find.text('工行储蓄卡'));
      await settle(tester);
      final current = find.byKey(const ValueKey('account-current-balance'));
      expect(tester.widget<TextField>(current).controller!.text, '1000.00');
      await tester.enterText(current, '1234.56');
      await settle(tester);
      await tester.ensureVisible(find.text('更多'));
      await tester.tap(find.text('更多'));
      await settle(tester);
      final initial = tester.widget<TextField>(find.byKey(const ValueKey('account-initial-balance'))).controller!.text;
      await tester.ensureVisible(find.text('保存'));
      await settle(tester);
      await tester.tap(find.text('保存'));
      await settle(tester);

      final patch = lastWhere(seen, 'PATCH', '/accounts/a1');
      expect(bodyOf(patch!)['currentBalanceCents'], 123456);
      expect(bodyOf(patch).containsKey('initialBalanceCents'), isFalse);
      // 联动：初始余额 = 现在余额 − 流水合计（初始 0、现在 1000 → 流水合计 1000）。
      expect(initial, '234.56');
    });

    testWidgets('已归档的账户给的是「取消归档」，一步收回', (tester) async {
      final seen = <http.Request>[];
      await pumpPage(
        tester,
        await boot(settingsApi(seen: seen)),
        const AccountsPage(),
      );

      await tester.tap(find.text('已归档（1）'));
      await settle(tester);
      await tester.tap(find.text('钱包'));
      await settle(tester);
      expect(find.text('取消归档'), findsOneWidget);
      expect(find.text('归档'), findsNothing);

      await tester.ensureVisible(find.text('取消归档'));
      await settle(tester);
      await tester.tap(find.text('取消归档'));
      await settle(tester);

      final patch = lastWhere(seen, 'PATCH', '/accounts/a4');
      expect(bodyOf(patch!)['archived'], false);
    });

    testWidgets('归档类别也走 PATCH，不发 DELETE', (tester) async {
      final seen = <http.Request>[];
      await pumpPage(
        tester,
        await boot(settingsApi(seen: seen)),
        const CategoriesPage(),
      );

      await tester.tap(find.text('餐饮'));
      await settle(tester);
      await tester.tap(find.text('归档'));
      await settle(tester);
      await tester.tap(find.widgetWithText(FilledButton, '归档'));
      await settle(tester);

      final patch = lastWhere(seen, 'PATCH', '/categories/c1');
      expect(bodyOf(patch!)['archived'], true);
      expect(seen.any((r) => r.method == 'DELETE'), isFalse);
    });
  });

  group('成员 PATCH（回归：以前会被服务端 400）', () {
    testWidgets('没设颜色/头像的成员，PATCH 里不带这两个字段', (tester) async {
      final seen = <http.Request>[];
      await pumpPage(
        tester,
        await boot(settingsApi(seen: seen)),
        const MembersPage(),
      );

      await tester.tap(find.text('爸爸'));
      await settle(tester);
      await tester.tap(find.text('保存'));
      await settle(tester);

      final patch = lastWhere(seen, 'PATCH', '/members/m2');
      expect(patch, isNotNull);
      final body = bodyOf(patch!);
      expect(body['displayName'], '爸爸');
      // color: null 会被 members.js 的 required 校验 400；avatarEmoji: null 服务端
      // 当「不改」。两个都没值就别发。
      expect(body.containsKey('color'), isFalse);
      expect(body.containsKey('avatarEmoji'), isFalse);
    });

    testWidgets('编辑成员时不摆「自动配色」这个存不进去的选项', (tester) async {
      final handle = tester.ensureSemantics();
      await pumpPage(tester, await boot(settingsApi()), const MembersPage());

      await tester.tap(find.text('爸爸'));
      await settle(tester);
      expect(find.bySemanticsLabel('自动配色'), findsNothing);

      await tester.tap(find.text('取消'));
      await settle(tester);
      // 新建时可以交给服务端按顺序取色，那一格就该在。
      await tester.tap(find.text('添加成员'));
      await settle(tester);
      expect(find.bySemanticsLabel('自动配色'), findsOneWidget);
      // 语义句柄得在测试体里关掉，tearDown 太晚了。
      handle.dispose();
    });
  });

  group('排序（回归：以前只发一部分 id）', () {
    testWidgets('账户排序发全量 id，归档的垫底', (tester) async {
      final seen = <http.Request>[];
      await pumpPage(
        tester,
        await boot(settingsApi(seen: seen)),
        const AccountsPage(),
      );

      await tester.tap(find.text('排序'));
      await settle(tester);
      // 把「工行储蓄卡」挪到「招行储蓄卡」后面
      await reorderVia(tester, 0, 2);

      final put = lastWhere(seen, 'PUT', '/accounts/reorder');
      expect(put, isNotNull);
      final ids = (bodyOf(put!)['ids'] as List).cast<String>();
      // 服务端按下标写 sort_order，漏发的行就会和别人撞号。
      expect(ids.toSet(), {'a1', 'a2', 'a3', 'a4'});
      expect(ids.last, 'a4', reason: '归档的排最后');
      expect(ids, ['a2', 'a1', 'a3', 'a4'], reason: '顺序确实变了');
      // 假服务器按提交的 ids 写回 sortOrder，同步回来后界面就是新顺序。
      expect(listedTitles(tester), ['招行储蓄卡', '工行储蓄卡', '我的支付宝']);
    });

    testWidgets('排序存不上就摆回原顺序并行内报错', (tester) async {
      await pumpPage(
        tester,
        await boot(settingsApi(reorderFail: true)),
        const AccountsPage(),
      );

      await tester.tap(find.text('排序'));
      await settle(tester);
      await reorderVia(tester, 0, 2);

      expect(find.textContaining('顺序没存上'), findsOneWidget);
      expect(
        listedTitles(tester),
        ['工行储蓄卡', '招行储蓄卡', '我的支付宝'],
        reason: '写失败了就得摆回去，不能让界面显示一个服务端没有的顺序',
      );
    });

    testWidgets('类别排序发的是两个页签 + 子类别 + 归档的全量 id', (tester) async {
      final seen = <http.Request>[];
      await pumpPage(
        tester,
        await boot(settingsApi(seen: seen)),
        const CategoriesPage(),
      );

      await tester.tap(find.text('排序'));
      await settle(tester);
      // 把「餐饮」挪到「交通」后面
      await reorderVia(tester, 0, 2);

      final put = lastWhere(seen, 'PUT', '/categories/reorder');
      expect(put, isNotNull);
      final ids = (bodyOf(put!)['ids'] as List).cast<String>();
      expect(ids.toSet(), {'c1', 'c1a', 'c3', 'c2'});
      // 子类别永远紧跟着自己的父类别
      expect(ids.indexOf('c1a'), ids.indexOf('c1') + 1);
      // 收入页签那条也在里面，不然它的 sort_order 会被支出那几行撞掉
      expect(ids.contains('c2'), isTrue);
      expect(ids, ['c3', 'c1', 'c1a', 'c2'], reason: '顺序确实变了');
      expect(listedTitles(tester), ['交通', '餐饮']);
    });
  });

  group('预算（回归）', () {
    testWidgets('统计取不到时花销写「—」，不画进度条', (tester) async {
      await pumpPage(
        tester,
        await boot(settingsApi(statsFail: true)),
        const BudgetsPage(),
      );

      expect(find.text('这个月的花销没取到，下面只显示预算金额。'), findsOneWidget);
      // 以前这里会写 ¥0.00 / 已用 0%，等于告诉用户「这个月一分没花」。
      expect(find.text('—'), findsWidgets);
      expect(find.textContaining('¥0.00'), findsNothing);
      expect(find.textContaining('花了'), findsNothing);
      expect(find.byType(LinearProgressIndicator), findsNothing);
      // 预算金额本身还是能看的
      expect(find.text('上限 ¥2,000.00'), findsOneWidget);
    });

    testWidgets('「删除预算」删的是真实存在的那一行，和开关拨在哪边无关', (tester) async {
      final seen = <http.Request>[];
      await pumpPage(
        tester,
        await boot(settingsApi(seen: seen)),
        const BudgetsPage(),
      );

      // f1 只有「每月默认」那一行
      await tester.tap(find.text('家庭公共'));
      await settle(tester);
      // 故意把开关拨到「只用在这个月」，看它会不会把删除带偏
      await tester.tap(find.byKey(const ValueKey('budget-month-only')));
      await settle(tester);
      await tester.tap(find.text('删除预算'));
      await settle(tester);
      await tester.tap(find.widgetWithText(FilledButton, '删除预算'));
      await settle(tester);

      final put = lastWhere(seen, 'PUT', '/budgets');
      expect(put, isNotNull);
      final body = bodyOf(put!);
      expect(body['month'], '*', reason: '真实存在的是每月默认那一行');
      expect(body['amountCents'], isNull);
    });

    testWidgets('从「仅本月」改回「每月默认」会把本月的覆盖一起清掉', (tester) async {
      final seen = <http.Request>[];
      await pumpPage(
        tester,
        await boot(settingsApi(seen: seen)),
        const BudgetsPage(),
      );

      // f2 只有「仅本月」那一行，行上应该挂着标签
      expect(find.text('仅本月'), findsOneWidget);
      await tester.tap(find.text('个人零花'));
      await settle(tester);
      await tester.tap(find.byKey(const ValueKey('budget-month-only')));
      await settle(tester);
      expect(find.text('${Dates.monthLabel(thisMonth)} 原来的单独上限会一起去掉'), findsOneWidget);
      await tester.tap(find.text('保存'));
      await settle(tester);

      final puts = seen
          .where((r) => r.method == 'PUT' && r.url.path.endsWith('/budgets'))
          .map(bodyOf)
          .toList();
      expect(puts.length, 2, reason: '先写默认值，再把本月的覆盖删掉');
      expect(puts[0]['month'], '*');
      expect(puts[1]['month'], thisMonth);
      expect(puts[1]['amountCents'], isNull);
    });

    testWidgets('上限只填在板块自己身上的也列出来，删除时把板块那份清掉', (tester) async {
      final seen = <http.Request>[];
      await pumpPage(
        tester,
        await boot(
          settingsApi(
            seen: seen,
            changes: {
              'funds': [
                {'id': 'f3', 'name': '旅行基金', 'kind': 'goal', 'sortOrder': 2, 'monthlyBudgetCents': 150000},
              ],
              'budgets': <Map<String, dynamic>>[],
            },
          ),
        ),
        const BudgetsPage(),
      );

      expect(find.text('还剩 ¥1,500.00'), findsOneWidget);
      await tester.tap(find.text('旅行基金'));
      await settle(tester);
      await tester.tap(find.text('删除预算'));
      await settle(tester);
      await tester.tap(find.widgetWithText(FilledButton, '删除预算'));
      await settle(tester);

      expect(lastWhere(seen, 'PUT', '/budgets'), isNull, reason: '预算表里本来就没有这一行');
      final patch = lastWhere(seen, 'PATCH', '/funds/f3');
      expect(patch, isNotNull);
      expect(bodyOf(patch!), {'monthlyBudgetCents': null});
    });

    testWidgets('编辑板块看到、改到的是真正生效的月预算', (tester) async {
      final seen = <http.Request>[];
      await pumpPage(
        tester,
        await boot(
          settingsApi(
            seen: seen,
            changes: {
              'funds': [
                // 板块自己记着 500，预算页后来定的 2000 压着它。
                {'id': 'f1', 'name': '家庭公共', 'kind': 'shared', 'sortOrder': 0, 'monthlyBudgetCents': 50000},
              ],
            },
          ),
        ),
        const FundFormPage(id: 'f1'),
      );

      final budget = find.byKey(const ValueKey('fund-budget'));
      expect(tester.widget<TextField>(budget).controller!.text, '2000.00');
      await tester.enterText(budget, '1800');
      await tester.tap(find.text('保存'));
      await settle(tester);

      expect(bodyOf(lastWhere(seen, 'PATCH', '/funds/f1')!)['monthlyBudgetCents'], 180000);
      // 预算页那一行不去掉，刚改的 1800 就不生效。
      expect(bodyOf(lastWhere(seen, 'PUT', '/budgets')!), {
        'scope': 'fund',
        'refId': 'f1',
        'month': '*',
        'amountCents': null,
      });
    });

    testWidgets('这个月在预算页单独定过：板块表单说清楚这个月先按哪个', (tester) async {
      await pumpPage(tester, await boot(settingsApi()), const FundFormPage(id: 'f2'));
      expect(find.text('${Dates.monthLabel(thisMonth)}单独定过 ¥1,000.00，这个月先按它'), findsOneWidget);
    });
  });

  group('板块表单', () {
    testWidgets('平时花的板块把目标金额收进「更多」，攒钱的摆在外面', (tester) async {
      await pumpPage(tester, await boot(settingsApi()), const FundFormPage(), size: const Size(400, 1600));

      expect(find.text('目标金额'), findsNothing);
      expect(find.text('颜色'), findsNothing);
      expect(find.text('目标、颜色、图标、说明、默认板块'), findsOneWidget);

      await tester.tap(find.widgetWithText(ChoiceChip, '目标'));
      await settle(tester);
      expect(find.text('目标金额'), findsOneWidget);
      expect(find.text('颜色、图标、说明、默认板块'), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey('fund-more')));
      await settle(tester);
      expect(find.text('颜色'), findsOneWidget);
      expect(find.text('设为默认板块'), findsOneWidget);
    });

    testWidgets('原来就有目标金额的，换成别的类型也不藏起来', (tester) async {
      await pumpPage(
        tester,
        await boot(
          settingsApi(
            changes: {
              'funds': [
                {'id': 'f3', 'name': '旅行基金', 'kind': 'goal', 'sortOrder': 2, 'targetCents': 5000000},
              ],
            },
          ),
        ),
        const FundFormPage(id: 'f3'),
        size: const Size(400, 1600),
      );

      expect(find.text('目标金额'), findsOneWidget);
      await tester.tap(find.widgetWithText(ChoiceChip, '个人'));
      await settle(tester);
      expect(find.text('目标金额'), findsOneWidget);
    });

    testWidgets('宽屏两列时「更多」直接摊开', (tester) async {
      await pumpPage(tester, await boot(settingsApi()), const FundFormPage(), size: const Size(1200, 1200));
      expect(find.text('颜色'), findsOneWidget);
      expect(find.text('设为默认板块'), findsOneWidget);
    });
  });
}
