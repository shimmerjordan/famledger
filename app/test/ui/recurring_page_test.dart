import 'package:famledger/app/providers.dart';
import 'package:famledger/app/theme.dart';
import 'package:famledger/data/api/api_client.dart';
import 'package:famledger/data/local/local_store.dart';
import 'package:famledger/data/local/secure_store.dart';
import 'package:famledger/data/models/models.dart';
import 'package:famledger/data/repos/ledger_repo.dart';
import 'package:famledger/data/repos/recurring_repo.dart';
import 'package:famledger/data/repos/session_repo.dart';
import 'package:famledger/ui/assets/asset_providers.dart';
import 'package:famledger/ui/recurring/recurring_page.dart';
import 'package:famledger/ui/widgets/widgets.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';

import 'add_tx_test.dart' show FakeLedger;
import 'assets_harness.dart' show kWidths, settle, tapVisible;

final DateTime _now = DateTime(2026, 12, 23, 10);

const List<Fund> _funds = [
  Fund(id: 'f1', name: '家庭公共', color: '#c36a4f', isDefault: true),
  Fund(id: 'f2', name: '旅行', color: '#4f7ac3'),
];

const LedgerData _base = LedgerData(
  seq: 3,
  funds: _funds,
  accounts: [Account(id: 'a1', name: '招行卡', kind: 'bank'), Account(id: 'a2', name: '微信', kind: 'wechat')],
  categories: [
    Category(id: 'c1', name: '居家', icon: 'home'),
    Category(id: 'c9', name: '工资', icon: 'payments', kind: 'income'),
  ],
);

LedgerData _with(List<Recurring> recurring, {List<Fund> funds = _funds}) => LedgerData(
  seq: _base.seq,
  funds: funds,
  accounts: _base.accounts,
  categories: _base.categories,
  recurring: recurring,
);

const Recurring _mortgage = Recurring(
  id: 'r1',
  name: '房贷',
  amountCents: 520000,
  accountId: 'a1',
  fundId: 'f1',
  categoryId: 'c1',
  nextOn: '2027-01-05',
);

const Recurring _insurance = Recurring(
  id: 'r2',
  name: '车险',
  amountCents: 360000,
  accountId: 'a1',
  fundId: 'f1',
  period: 'year',
  nextOn: '2027-06-18',
);

const Recurring _salary = Recurring(
  id: 'r3',
  name: '工资',
  type: 'income',
  amountCents: 1850000,
  accountId: 'a1',
  fundId: 'f1',
  categoryId: 'c9',
  nextOn: '2026-12-24',
);

const RecurringSuggestion _rent = RecurringSuggestion(
  key: 'k-rent',
  name: '翠湖物业',
  amountCents: 32000,
  accountId: 'a1',
  fundId: 'f1',
  categoryId: 'c1',
  count: 4,
  nextOn: '2027-01-08',
  transactionId: 't-rent',
);

const RecurringSuggestion _power = RecurringSuggestion(
  key: 'k-power',
  name: '国家电网',
  amountCents: 18350,
  amountVaries: true,
  fundId: 'f1',
  count: 3,
  nextOn: '2027-01-15',
  transactionId: 't-power',
);

const _offline = ApiException(0, 'network', '连不上服务器');

/// 建议从内存给；建好的、忽略的从建议里拿走，和服务端一个样子。
class _Repo implements RecurringRepo {
  _Repo([List<RecurringSuggestion> found = const []]) : found = List.of(found);

  final List<RecurringSuggestion> found;

  /// 这些键建不成。
  final Set<String> broken = {};
  Object? ignoreError;

  final List<Map<Symbol, dynamic>> created = [];
  final List<(String, bool)> ignored = [];

  @override
  Future<List<RecurringSuggestion>> suggestions() async => List.of(found);

  @override
  Future<void> ignore(String key, {bool ignored = true}) async {
    if (ignoreError != null) throw ignoreError!;
    this.ignored.add((key, ignored));
    if (ignored) {
      found.removeWhere((s) => s.key == key);
    } else {
      found.add(key == _rent.key ? _rent : _power);
    }
  }

  @override
  dynamic noSuchMethod(Invocation invocation) {
    if (invocation.memberName != #createFrom) return super.noSuchMethod(invocation);
    final id = invocation.positionalArguments.single as String;
    final s = found.firstWhere((s) => s.transactionId == id);
    if (broken.contains(s.key)) return Future<Recurring>.error(_offline);
    created.add({#transactionId: id, ...invocation.namedArguments});
    found.remove(s);
    return Future.value(
      Recurring(id: 'new-${s.key}', name: s.name, amountCents: s.amountCents, period: s.period, nextOn: s.nextOn),
    );
  }
}

/// 同步会失败的主数据。
class _BrokenLedger extends FakeLedger {
  _BrokenLedger(super.data);

  @override
  Future<void> sync({bool full = false}) async => throw _offline;
}

Future<void> _pump(
  WidgetTester tester, {
  LedgerData data = _base,
  _Repo? repo,
  LedgerController? ledger,
  Size size = const Size(390, 1400),
  double textScale = 1,
}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1.0;
  tester.platformDispatcher.textScaleFactorTestValue = textScale;
  addTearDown(tester.view.reset);
  addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
  final router = GoRouter(
    initialLocation: '/settings/recurring',
    routes: [
      GoRoute(path: '/settings/recurring', builder: (_, _) => const RecurringPage()),
      GoRoute(
        path: '/funds/:id/edit',
        builder: (_, state) => Scaffold(body: Text('改板块 ${state.pathParameters['id']}')),
      ),
    ],
  );
  addTearDown(router.dispose);
  await tester.pumpWidget(
    ProviderScope(
      key: UniqueKey(),
      overrides: [
        localStoreProvider.overrideWithValue(MemoryLocalStore()),
        secureStoreProvider.overrideWithValue(MemorySecureStore()),
        sessionRepoProvider.overrideWithValue(SessionRepo(secure: MemorySecureStore())),
        ledgerProvider.overrideWith(() => ledger ?? FakeLedger(data)),
        recurringRepoProvider.overrideWithValue(repo ?? _Repo()),
        assetClockProvider.overrideWithValue(() => _now),
      ],
      child: MaterialApp.router(theme: buildTheme(Brightness.light), routerConfig: router),
    ),
  );
  await settle(tester);
}

Finder _key(String key) => find.byKey(ValueKey(key));

Finder _in(String key, String text) => find.descendant(of: _key(key), matching: find.text(text));
Finder _says(String key, String part) => find.descendant(of: _key(key), matching: find.textContaining(part));

double _top(WidgetTester tester, String key) => tester.getTopLeft(_key(key)).dy;

void main() {
  testWidgets('一条都没有：说清楚是干什么的，给一个新建的按钮', (tester) async {
    await _pump(tester);
    expect(find.text('还没有周期账单'), findsOneWidget);
    expect(find.text('认出来的'), findsNothing);
    expect(find.text('每月固定支出'), findsNothing);

    await tapVisible(tester, find.widgetWithText(FilledButton, '新建周期账单'));
    expect(_key('recurring-name'), findsOneWidget, reason: '新建表单打开了');
  });

  testWidgets('小结：按年的摊到每个月，收入另写一句，转账和停用的不算', (tester) async {
    await _pump(
      tester,
      data: _with(const [
        _mortgage,
        _insurance,
        _salary,
        Recurring(
          id: 'r4',
          name: '每月存旅行',
          type: 'transfer',
          amountCents: 200000,
          fundId: 'f1',
          toFundId: 'f2',
          nextOn: '2027-01-01',
        ),
        Recurring(id: 'r5', name: '健身房', amountCents: 30000, nextOn: '2027-01-02', enabled: false),
      ]),
    );
    expect(find.text('每月固定支出'), findsOneWidget);
    // 5200 + 3600 / 12。
    expect(find.text('¥5,500.00'), findsOneWidget);
    expect(find.text('固定收入 +¥18,500.00'), findsOneWidget);
  });

  testWidgets('只有收入时，小结说的是每月固定收入', (tester) async {
    await _pump(tester, data: _with(const [_salary]));
    expect(find.text('每月固定收入'), findsOneWidget);
    expect(find.text('每月固定支出'), findsNothing);
  });

  testWidgets('一行一条：多久一次、下次哪天、走哪个账户；停用和到期的写明白，沉在底下', (tester) async {
    await _pump(
      tester,
      data: _with(const [
        Recurring(id: 'r5', name: '健身房', amountCents: 30000, nextOn: '2026-12-25', enabled: false),
        _insurance,
        _mortgage,
        _salary,
        Recurring(
          id: 'r4',
          name: '每月存旅行',
          type: 'transfer',
          amountCents: 200000,
          fundId: 'f1',
          toFundId: 'f2',
          nextOn: '2027-01-01',
        ),
        Recurring(
          id: 'r6',
          name: '话费',
          amountCents: 9900,
          amountVaries: true,
          nextOn: '2027-01-20',
          endOn: '2026-12-31',
        ),
        Recurring(id: 'r7', name: '水费', amountVaries: true, period: 'quarter', nextOn: '2027-02-10'),
      ]),
    );
    expect(_in('recurring-r3', '每月 · 下次 明天 · 招行卡'), findsOneWidget);
    expect(_in('recurring-r4', '每月 · 下次 1月1日 · 家庭公共 → 旅行'), findsOneWidget);
    expect(_in('recurring-r1', '每月 · 下次 1月5日 · 招行卡'), findsOneWidget);
    expect(_in('recurring-r2', '每年 · 下次 6月18日 · 招行卡'), findsOneWidget);
    expect(_in('recurring-r6', '每月 · 已经到期'), findsOneWidget);
    expect(_in('recurring-r6', '约 '), findsOneWidget);
    expect(_in('recurring-r7', '金额不定'), findsOneWidget);
    expect(_in('recurring-r5', '每月 · 已停用'), findsOneWidget);

    final order = ['r3', 'r4', 'r1', 'r6', 'r7', 'r2', 'r5'];
    final tops = [for (final id in order) _top(tester, 'recurring-$id')];
    expect(tops, orderedEquals([...tops]..sort()), reason: '按下一次的日子排，停用的最后');
    expect(find.text('已在自动记'), findsNothing, reason: '没有认出来的就不用分两段');
  });

  testWidgets('板块上挂着的每月固定进账也在这里，点进去改板块', (tester) async {
    await _pump(
      tester,
      data: _with(const [_mortgage], funds: const [
        Fund(id: 'f1', name: '家庭公共', monthlyIncomeCents: 800000, incomeDay: 10, incomeAccountId: 'a1'),
        Fund(id: 'f2', name: '旅行', monthlyIncomeCents: 100000, incomeDay: 25, incomeAccountId: 'a1'),
      ]),
    );
    // 10 号已经过了 → 下个月；25 号还没到 → 这个月。
    expect(_in('recurring-fund-f1', '每月 · 下次 1月10日 · 板块固定进账'), findsOneWidget);
    expect(_in('recurring-fund-f2', '每月 · 下次 12月25日 · 板块固定进账'), findsOneWidget);
    expect(find.text('固定收入 +¥9,000.00'), findsOneWidget);
    expect(_top(tester, 'recurring-fund-f2'), lessThan(_top(tester, 'recurring-r1')));

    await tapVisible(tester, _key('recurring-fund-f1'));
    expect(find.text('改板块 f1'), findsOneWidget);
  });

  testWidgets('点一行就是改这一条', (tester) async {
    await _pump(tester, data: _with(const [_mortgage]));
    await tapVisible(tester, _key('recurring-r1'));
    expect(find.text('编辑周期账单'), findsOneWidget);
    expect(tester.widget<TextField>(_key('recurring-name')).controller!.text, '房贷');
  });

  testWidgets('认出来的一条：点「自动记」就生效，说清楚以后哪天记', (tester) async {
    final repo = _Repo(const [_rent]);
    await _pump(tester, data: _with(const [_mortgage]), repo: repo);
    expect(find.text('认出来的'), findsOneWidget);
    expect(find.text('已在自动记'), findsOneWidget);
    expect(_says('suggestion-k-rent', ' · 每月 8 号 · 记过 4 次'), findsOneWidget);
    expect(_key('recurring-accept-all'), findsNothing, reason: '只有一条，不需要「全部」');
    expect(_top(tester, 'suggestion-k-rent'), lessThan(_top(tester, 'recurring-r1')), reason: '要点头的在上面');

    await tapVisible(tester, _key('suggestion-accept-k-rent'));
    expect(repo.created.single, {
      #transactionId: 't-rent',
      #name: '翠湖物业',
      #period: 'month',
      #amountVaries: false,
      #nextOn: '2027-01-08',
      #endOn: null,
    });
    expect(_key('suggestion-k-rent'), findsNothing);
    expect(find.text('以后每月 8 号自动记一笔'), findsOneWidget);
  });

  testWidgets('全部自动记：有一条没成，写在那一行上，不影响别的', (tester) async {
    final repo = _Repo(const [_rent, _power])..broken.add('k-rent');
    await _pump(tester, repo: repo);
    expect(_says('suggestion-k-power', '约 −¥'), findsOneWidget, reason: '每次不一样的写「约」');

    await tapVisible(tester, _key('recurring-accept-all'));
    expect([for (final c in repo.created) c[#transactionId]], ['t-power']);
    expect(_key('suggestion-k-power'), findsNothing);
    expect(_in('suggestion-k-rent', '没建成：连不上服务器'), findsOneWidget);
    expect(find.text('以后每月 15 号自动记一笔'), findsOneWidget);

    // 网好了，再点一次就成。
    repo.broken.clear();
    await tapVisible(tester, _key('suggestion-accept-k-rent'));
    expect(_key('suggestion-k-rent'), findsNothing);
  });

  testWidgets('全部都成：一句话说一共几笔', (tester) async {
    final repo = _Repo(const [_rent, _power]);
    await _pump(tester, repo: repo);
    await tapVisible(tester, _key('recurring-accept-all'));
    expect(repo.created, hasLength(2));
    expect(find.text('以后这 2 笔都自动记'), findsOneWidget);
    expect(find.text('认出来的'), findsNothing);
  });

  testWidgets('不是固定的：收走，能撤销；没记下就写在行里', (tester) async {
    final repo = _Repo(const [_rent])..ignoreError = _offline;
    await _pump(tester, repo: repo);

    await tapVisible(tester, _key('suggestion-ignore-k-rent'));
    expect(_in('suggestion-k-rent', '没记下：连不上服务器'), findsOneWidget);

    repo.ignoreError = null;
    await tapVisible(tester, _key('suggestion-ignore-k-rent'));
    expect(repo.ignored, [('k-rent', true)]);
    expect(_key('suggestion-k-rent'), findsNothing);
    expect(find.text('不再提醒「翠湖物业」'), findsOneWidget);

    await tester.tap(find.text('撤销'));
    await settle(tester, frames: 12);
    expect(repo.ignored.last, ('k-rent', false));
    expect(_key('suggestion-k-rent'), findsOneWidget);
    expect(find.text('「翠湖物业」放回来了'), findsOneWidget);
  });

  testWidgets('下拉同步没成：顶上说一句，列表还在', (tester) async {
    await _pump(tester, ledger: _BrokenLedger(_with(const [_mortgage])), size: const Size(390, 800));
    await tester.fling(_key('recurring-r1'), const Offset(0, 400), 1200);
    await settle(tester, frames: 20);
    expect(find.text('同步失败：连不上服务器'), findsOneWidget);
    expect(_key('recurring-r1'), findsOneWidget);
  });

  testWidgets('宽屏的新建在顶栏，手机是右下角的按钮', (tester) async {
    await _pump(tester, data: _with(const [_mortgage]), size: kWidths.last);
    expect(find.byType(FloatingActionButton), findsNothing);
    expect(find.descendant(of: find.byType(AppBar), matching: find.text('新建周期账单')), findsOneWidget);

    await _pump(tester, data: _with(const [_mortgage]), size: kWidths.first);
    expect(find.widgetWithText(FloatingActionButton, '新建周期账单'), findsOneWidget);
  });

  testWidgets('三种宽度 × 大字号都不溢出，按钮够大', (tester) async {
    for (final size in [const Size(360, 720), ...kWidths]) {
      for (final scale in [1.0, 1.5]) {
        await _pump(
          tester,
          data: _with(const [_mortgage, _insurance, _salary]),
          repo: _Repo(const [
            _rent,
            RecurringSuggestion(
              key: 'k-long',
              name: '一个名字特别特别长的物业管理有限责任公司',
              amountCents: 123456789,
              amountVaries: true,
              count: 12,
              nextOn: '2027-01-28',
              transactionId: 't-long',
            ),
          ]),
          size: size,
          textScale: scale,
        );
        expect(tester.takeException(), isNull, reason: '$size × $scale');
        for (final key in ['suggestion-accept-k-long', 'suggestion-ignore-k-long']) {
          final box = tester.getSize(_key(key));
          expect(box.height, greaterThanOrEqualTo(48), reason: '$key $size × $scale');
          expect(box.width, greaterThanOrEqualTo(48), reason: '$key $size × $scale');
        }
        expect(find.byType(SectionHeader), findsNWidgets(2));
      }
    }
  });
}
