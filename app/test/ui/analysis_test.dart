import 'dart:convert';

import 'package:famledger/app/providers.dart';
import 'package:famledger/app/shell.dart';
import 'package:famledger/app/theme.dart';
import 'package:famledger/core/dates.dart';
import 'package:famledger/core/money.dart';
import 'package:famledger/data/api/api_client.dart';
import 'package:famledger/data/local/local_store.dart';
import 'package:famledger/data/local/secure_store.dart';
import 'package:famledger/data/repos/session_repo.dart';
import 'package:famledger/ui/analysis/analysis_page.dart';
import 'package:famledger/ui/analysis/share_bars.dart';
import 'package:famledger/ui/analysis/trend_chart.dart';
import 'package:famledger/ui/transactions/tx_providers.dart';
import 'package:famledger/ui/widgets/widgets.dart';
import 'package:fl_chart/fl_chart.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

final String thisMonth = Dates.currentMonth();
final String lastMonth = Dates.shiftMonth(thisMonth, -1);

http.Response jsonOk(Object body) => http.Response(
  jsonEncode(body),
  200,
  headers: {'content-type': 'application/json; charset=utf-8'},
);

/// 主数据：两个成员、两个基金、两个类别。
const Map<String, dynamic> ledgerChanges = {
  'since': 0,
  'next': 7,
  'more': false,
  'members': [
    {'id': 'm1', 'username': 'mama', 'displayName': '妈妈', 'role': 'admin'},
    {'id': 'm2', 'username': 'baba', 'displayName': '爸爸', 'role': 'member'},
  ],
  'accounts': [],
  'funds': [
    {'id': 'f1', 'name': '家庭公共', 'kind': 'shared', 'sortOrder': 0},
    {'id': 'f2', 'name': '个人零花', 'kind': 'personal', 'sortOrder': 1},
  ],
  'categories': [
    {'id': 'c1', 'name': '餐饮', 'kind': 'expense', 'icon': 'restaurant'},
    {'id': 'c2', 'name': '交通', 'kind': 'expense', 'icon': 'directions_bus'},
  ],
  'transactions': [],
  'budgets': [],
  'rules': [],
};

/// 本月：餐饮 1200、交通 300；上月：餐饮 1000（环比 +20%）、交通 300（持平）。
Map<String, dynamic> overviewFor(String month) {
  final isThisMonth = month == thisMonth;
  return {
    'netWorthCents': 5000000,
    'assetsCents': 5000000,
    'liabilitiesCents': 0,
    'pendingCount': 0,
    'funds': [],
    'accounts': [],
    'month': {
      'expenseCents': isThisMonth ? 150000 : 130000,
      'incomeCents': isThisMonth ? 800000 : 800000,
      'byFund': [
        {'fundId': 'f1', 'expenseCents': isThisMonth ? 120000 : 100000},
        {'fundId': 'f2', 'expenseCents': 30000},
      ],
      'byCategory': [
        {'categoryId': 'c1', 'expenseCents': isThisMonth ? 120000 : 100000},
        {'categoryId': 'c2', 'expenseCents': 30000},
      ],
      'byMember': [
        {'memberId': 'm1', 'expenseCents': isThisMonth ? 90000 : 80000},
        {'memberId': 'm2', 'expenseCents': 60000},
      ],
      'budgets': [],
    },
  };
}

/// 最近 12 个月，金额逐月递增，好认。
Map<String, dynamic> trendBody() => {
  'series': [
    for (var i = 11; i >= 0; i--)
      {
        'month': Dates.shiftMonth(thisMonth, -i),
        'expenseCents': 100000 + (11 - i) * 1000,
        'incomeCents': 800000,
      },
  ],
};

/// [count] 个类别，金额各不相同：用来验「超过 8 项的并成一行『其他』」。
Map<String, dynamic> manyCategoriesChanges([int count = 10]) => {
  ...ledgerChanges,
  'categories': [
    for (var i = 0; i < count; i++)
      {'id': 'k$i', 'name': '类别${i + 1}', 'kind': 'expense', 'icon': 'restaurant'},
  ],
};

int manyCents(int i) => 100000 - i * 7000;

Map<String, dynamic> manyCategoriesOverview([int count = 10]) {
  final rows = [
    for (var i = 0; i < count; i++)
      {'categoryId': 'k$i', 'expenseCents': manyCents(i)},
  ];
  final total = rows.fold<int>(0, (sum, r) => sum + (r['expenseCents']! as int));
  return {
    'netWorthCents': 0,
    'assetsCents': 0,
    'liabilitiesCents': 0,
    'pendingCount': 0,
    'funds': [],
    'accounts': [],
    'month': {
      'expenseCents': total,
      'incomeCents': 0,
      'byFund': [],
      'byCategory': rows,
      'byMember': [],
      'budgets': [],
    },
  };
}

/// [down] 为真时像断网一样抛；[settings] 是家庭设置（默认空，基准币就是人民币）。
MockClient analysisApi({
  List<Uri>? seen,
  Map<String, dynamic> changes = ledgerChanges,
  Map<String, dynamic> Function(String month) overview = overviewFor,
  Map<String, dynamic> settings = const {},
  bool Function()? down,
  Map<String, dynamic> Function() trend = trendBody,
}) => MockClient((request) async {
  if (down?.call() ?? false) throw http.ClientException('断网了');
  seen?.add(request.url);
  final path = request.url.path;
  final month = request.url.queryParameters['month'] ?? thisMonth;
  if (path.endsWith('/changes')) return jsonOk(changes);
  if (path.endsWith('/stats/overview')) return jsonOk(overview(month));
  if (path.endsWith('/stats/trend')) return jsonOk(trend());
  if (path.endsWith('/settings')) return jsonOk(settings);
  return jsonOk(const {});
});

Future<ProviderContainer> boot(MockClient client) async {
  final secure = MemorySecureStore();
  secure.data[SessionRepo.baseUrlKey] = 'https://x.dev';
  secure.data[SessionRepo.sessionKey] = jsonEncode({
    'baseUrl': 'https://x.dev',
    'token': 'tok',
    'deviceId': 'dev',
    'me': {'id': 'm1', 'username': 'mama', 'displayName': '妈妈', 'role': 'admin'},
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

/// 骨架块是永动动画，不能用 pumpAndSettle，手动推几帧让请求落地。
Future<void> frames(WidgetTester tester, [int count = 6]) async {
  for (var i = 0; i < count; i++) {
    await tester.pump(const Duration(milliseconds: 100));
  }
}

/// 账单页、问 AI 用占位页顶着：只看从这里去了哪、带了什么。
Future<void> pumpAnalysis(
  WidgetTester tester,
  ProviderContainer container, {
  Size size = const Size(800, 1200),
}) async {
  addTearDown(container.dispose);
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  final router = GoRouter(
    initialLocation: '/analysis',
    routes: [
      GoRoute(path: '/analysis', builder: (_, _) => const AnalysisPage()),
      GoRoute(path: '/transactions', builder: (_, _) => const Scaffold(body: Text('账单页'))),
      GoRoute(
        path: '/ai/chat',
        builder: (_, state) => Scaffold(body: Text('问 AI ${state.uri.queryParameters['month']}')),
      ),
    ],
  );
  addTearDown(router.dispose);
  await tester.pumpWidget(
    UncontrolledProviderScope(
      container: container,
      child: MaterialApp.router(theme: buildTheme(Brightness.light), routerConfig: router),
    ),
  );
  await frames(tester, 10);
}

void main() {
  testWidgets('趋势图把 12 个月都画成柱子', (tester) async {
    await pumpAnalysis(tester, await boot(analysisApi()));

    expect(find.byType(TrendChart), findsOneWidget);
    final chart = tester.widget<BarChart>(find.byType(BarChart));
    // 12 个月，每个月两根（支出 + 收入）。
    expect(chart.data.barGroups.length, 12);
    expect(chart.data.barGroups.first.barRods.length, 2);
    // 最右边那个月的支出 = 1110 元，收入 = 8000 元。
    expect(chart.data.barGroups.last.barRods[0].toY, 111000);
    expect(chart.data.barGroups.last.barRods[1].toY, 800000);
    // 最右边（当月）的刻度一定有标签。
    expect(
      find.text('${int.parse(thisMonth.split('-')[1])}月'),
      findsOneWidget,
    );
    // 图例给出两条的名字与合计，不靠颜色猜。
    expect(find.text('支出 合计'), findsOneWidget);
    expect(find.text('收入 合计'), findsOneWidget);
  });

  testWidgets('类别一行说全：名字、环比、占比、金额；本月支出只说一遍', (tester) async {
    await pumpAnalysis(tester, await boot(analysisApi()));

    final bars = tester.widget<ShareBars>(find.byType(ShareBars).first);
    expect(bars.items.map((s) => s.label).toList(), ['餐饮', '交通']);
    expect(bars.totalCents, 150000);
    // 环比来自上个月的第二次 overview 请求：1200 vs 1000。
    expect(find.text('餐饮  环比 +20%'), findsOneWidget);
    expect(find.text('交通  环比持平'), findsOneWidget);
    // 金额用 MoneyText，等宽 + 千分位（类别、板块各一行是这个数）。
    expect(find.text('¥1,200.00'), findsNWidgets(2));
    expect(find.text('80%'), findsNWidgets(2));
    // 同一份数不画两遍：没有环图，合计也只在顶上那格。
    expect(find.byType(PieChart), findsNothing);
    expect(find.text('¥1,500.00'), findsOneWidget);
  });

  testWidgets('上个月的总览是单独请求的', (tester) async {
    final seen = <Uri>[];
    await pumpAnalysis(tester, await boot(analysisApi(seen: seen)));

    final months = seen
        .where((u) => u.path.endsWith('/stats/overview'))
        .map((u) => u.queryParameters['month'])
        .toSet();
    expect(months, {thisMonth, lastMonth});
  });

  testWidgets('类别、成员、板块各一组横条，带名字和金额', (tester) async {
    await pumpAnalysis(tester, await boot(analysisApi()));

    expect(find.byType(ShareBars), findsNWidgets(3));
    expect(find.text('妈妈'), findsOneWidget);
    expect(find.text('爸爸'), findsOneWidget);
    expect(find.text('家庭公共'), findsOneWidget);
    expect(find.text('个人零花'), findsOneWidget);
    expect(find.text('¥900.00'), findsOneWidget);
  });

  testWidgets('条画多长就是占全部支出的多少，和旁边写的百分数对得上', (tester) async {
    await pumpAnalysis(tester, await boot(analysisApi()));

    final widths = tester
        .widgetList<FractionallySizedBox>(
          find.descendant(of: find.byType(ShareBars), matching: find.byType(FractionallySizedBox)),
        )
        .map((b) => (b.widthFactor! * 100).round());
    final percents = tester
        .widgetList<Text>(
          find.descendant(of: find.byType(ShareBars), matching: find.textContaining(RegExp(r'^\d+%$'))),
        )
        .map((t) => int.parse(t.data!.replaceAll('%', '')));
    expect(widths, isNotEmpty);
    expect(widths, percents);
  });

  testWidgets('只有一个人、一个板块在花时，那两段不出现', (tester) async {
    await pumpAnalysis(
      tester,
      await boot(
        analysisApi(
          overview: (month) {
            final body = overviewFor(month);
            final stats = body['month'] as Map<String, dynamic>;
            return {
              ...body,
              'month': {
                ...stats,
                'byFund': [
                  {'fundId': 'f1', 'expenseCents': 150000},
                ],
                'byMember': [
                  {'memberId': 'm1', 'expenseCents': 150000},
                  {'memberId': 'm2', 'expenseCents': 0},
                ],
              },
            };
          },
        ),
      ),
    );

    expect(find.byType(ShareBars), findsOneWidget);
    expect(find.text('成员'), findsNothing);
    expect(find.text('板块'), findsNothing);
  });

  testWidgets('没有支出的月份：说清楚，不画一排空条', (tester) async {
    await pumpAnalysis(
      tester,
      await boot(
        analysisApi(
          overview: (month) => {
            ...overviewFor(month),
            'month': {
              'expenseCents': 0,
              'incomeCents': 0,
              'byFund': <Object>[],
              'byCategory': <Object>[],
              'byMember': <Object>[],
              'budgets': <Object>[],
            },
          },
        ),
      ),
    );

    expect(find.text('这个月还没有支出'), findsOneWidget);
    expect(find.byType(ShareBars), findsNothing);
    expect(find.byType(TrendChart), findsOneWidget, reason: '往月有数，趋势照画');
  });

  testWidgets('一年里一笔都没有（刚建好的账本）：不画一副空坐标轴', (tester) async {
    await pumpAnalysis(
      tester,
      await boot(
        analysisApi(
          trend: () => {
            'series': [
              for (var i = 11; i >= 0; i--)
                {'month': Dates.shiftMonth(thisMonth, -i), 'expenseCents': 0, 'incomeCents': 0},
            ],
          },
        ),
      ),
    );

    expect(find.byType(TrendChart), findsNothing);
    expect(find.text('最近 12 个月'), findsNothing);
  });

  testWidgets('宽屏分成两栏：趋势在左，类别在右', (tester) async {
    await pumpAnalysis(
      tester,
      await boot(analysisApi()),
      size: const Size(1400, 1000),
    );
    expect(find.byType(AdaptiveTwoPane), findsOneWidget);
    expect(find.byType(BarChart), findsOneWidget);
    expect(
      tester.getTopLeft(find.text('类别')).dx,
      greaterThan(tester.getTopRight(find.byType(BarChart)).dx),
    );
  });

  testWidgets('家庭基准币不是人民币：这一页的数跟着换符号', (tester) async {
    await pumpAnalysis(
      tester,
      await boot(analysisApi(settings: const {'currency': 'USD'})),
    );

    expect(find.text(Money.format(150000, currency: 'USD')), findsOneWidget);
    expect(find.text(Money.format(30000, currency: 'USD')), findsNWidgets(2));
    expect(find.textContaining('¥'), findsNothing);
  });

  group('点一行去账单页看那几笔', () {
    testWidgets('带上类别、支出和这个月的头尾', (tester) async {
      final container = await boot(analysisApi());
      await pumpAnalysis(tester, container);

      await tester.tap(find.text('餐饮  环比 +20%'));
      await frames(tester);

      expect(find.text('账单页'), findsOneWidget);
      final filter = container.read(txFilterProvider);
      final start = Dates.monthStart(thisMonth);
      expect(filter.categoryId, 'c1');
      expect(filter.type, 'expense');
      expect(filter.from, start);
      // 服务端两头都含：到当月最后一天，不能是下个月 1 号。
      expect(filter.to, DateTime(start.year, start.month + 1, 0));
      expect(filter.limit, TxListController.pageSize);
    });

    testWidgets('成员、板块也一样', (tester) async {
      final container = await boot(analysisApi());
      await pumpAnalysis(tester, container);

      await tester.tap(find.text('爸爸'));
      await frames(tester);
      expect(container.read(txFilterProvider).memberId, 'm2');
      expect(container.read(txFilterProvider).categoryId, isNull);
    });
  });

  testWidgets('问 AI 只有一个入口，带着正在看的月份', (tester) async {
    await pumpAnalysis(tester, await boot(analysisApi()), size: const Size(400, 900));

    await tester.tap(find.byTooltip('上一月'));
    await frames(tester);
    await tester.tap(find.byKey(const ValueKey('analysis-ai')));
    await frames(tester);

    expect(find.text('问 AI $lastMonth'), findsOneWidget);
  });

  testWidgets('月份选择器往前翻会重新取那个月的数据', (tester) async {
    final seen = <Uri>[];
    await pumpAnalysis(tester, await boot(analysisApi(seen: seen)));
    seen.clear();

    await tester.tap(find.byTooltip('上一月'));
    await frames(tester);

    expect(find.text(Dates.monthLabel(lastMonth)), findsOneWidget);
    // 趋势也跟着走，标题说清楚截到哪。
    expect(find.text('截至 ${Dates.monthLabel(lastMonth)} 的 12 个月'), findsOneWidget);
    final months = seen
        .where((u) => u.path.endsWith('/stats/overview'))
        .map((u) => u.queryParameters['month'])
        .toSet();
    expect(months.contains(Dates.shiftMonth(lastMonth, -1)), isTrue);
  });

  testWidgets('点月份直接挑一个，不用一下一下翻', (tester) async {
    final target = Dates.shiftMonth(thisMonth, -5);
    await pumpAnalysis(tester, await boot(analysisApi()));

    await tester.tap(find.byTooltip('选择月份'));
    await frames(tester);
    await tester.tap(find.text(Dates.monthLabel(target)).last);
    await frames(tester);

    expect(find.text(Dates.monthLabel(target)), findsOneWidget);
    expect(find.text('截至 ${Dates.monthLabel(target)} 的 12 个月'), findsOneWidget);
  });

  testWidgets('断网：上次的数还在，顶上只说一次', (tester) async {
    var offline = false;
    await pumpAnalysis(tester, await boot(analysisApi(down: () => offline)));
    expect(find.byType(OfflineNotice), findsNothing);

    offline = true;
    await tester.runAsync(
      () => tester.widget<RefreshIndicator>(find.byType(RefreshIndicator)).onRefresh(),
    );
    await frames(tester);

    expect(find.byType(OfflineNotice), findsOneWidget);
    expect(find.text('餐饮  环比 +20%'), findsOneWidget);
    // 趋势也取不到，但同一件事不说第二遍。
    expect(find.byType(InlineError), findsNothing);
    expect(find.textContaining('连不上服务器'), findsOneWidget);
  });

  testWidgets('取不到统计时行内报错并能重试', (tester) async {
    var calls = 0;
    final client = MockClient((request) async {
      final path = request.url.path;
      if (path.endsWith('/changes')) return jsonOk(ledgerChanges);
      if (path.endsWith('/stats/trend')) return jsonOk(trendBody());
      calls++;
      return http.Response(
        jsonEncode({
          'error': {'code': 'boom', 'message': '统计算不出来'},
        }),
        500,
        headers: {'content-type': 'application/json'},
      );
    });
    await pumpAnalysis(tester, await boot(client));

    expect(find.text('统计算不出来'), findsOneWidget);
    final before = calls;
    await tester.tap(find.text('重试'));
    await frames(tester);
    expect(calls, greaterThan(before));
  });

  testWidgets('类别超过 8 个：多出来的并成一行「其他」，点开再列', (tester) async {
    await pumpAnalysis(
      tester,
      await boot(
        analysisApi(
          changes: manyCategoriesChanges(),
          overview: (_) => manyCategoriesOverview(),
        ),
      ),
      size: const Size(800, 2400),
    );

    expect(find.text('类别1  环比持平'), findsOneWidget);
    expect(find.text('类别8  环比持平'), findsOneWidget);
    expect(find.textContaining('类别9'), findsNothing);
    expect(find.textContaining('类别10'), findsNothing);
    // 8、9 两项加起来的那个数，跟着「其他」走。
    expect(find.textContaining('其他 2 项'), findsOneWidget);
    expect(find.text(Money.format(manyCents(8) + manyCents(9))), findsOneWidget);

    await tester.tap(find.textContaining('其他 2 项'));
    await frames(tester);
    expect(find.textContaining('类别9'), findsOneWidget);
    expect(find.textContaining('类别10'), findsOneWidget);
  });

  testWidgets('只多出一项就直接列着，不换成「其他 1 项」', (tester) async {
    await pumpAnalysis(
      tester,
      await boot(
        analysisApi(
          changes: manyCategoriesChanges(9),
          overview: (_) => manyCategoriesOverview(9),
        ),
      ),
      size: const Size(800, 2400),
    );

    expect(find.textContaining('类别9'), findsOneWidget);
    expect(find.textContaining('其他'), findsNothing);
  });
}
