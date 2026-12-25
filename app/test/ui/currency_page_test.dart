import 'dart:async';
import 'dart:convert';

import 'package:famledger/app/providers.dart';
import 'package:famledger/app/theme.dart';
import 'package:famledger/core/dates.dart';
import 'package:famledger/data/api/api_client.dart';
import 'package:famledger/data/local/local_store.dart';
import 'package:famledger/data/local/secure_store.dart';
import 'package:famledger/ui/settings/currency_page.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

import 'assets_harness.dart';

/// 只有设置、总览里的 `fx`、几个汇率接口的假服务端（口径照 server/src/modules/fx.js）。
class _FxServer {
  Map<String, dynamic> settings = {
    'name': '小明家',
    'currency': 'CNY',
    'ui': <String, dynamic>{},
  };

  /// 1 基准币 = 多少个这种外币（× 1e6）；键是 `基准币/外币`。
  Map<String, int> stored = {'CNY/USD': 140845};
  final Set<String> manual = {};

  /// 账本里用到、但抓不到的币种。
  List<String> missing = [];

  /// 刷新时才拿得到的汇率；不在里面的算没抓到。
  Map<String, int> market = {'CNY/USD': 140000, 'CNY/EUR': 128205, 'USD/CNY': 7100000};
  String? asOf = '2026-09-23T03:00:00.000Z';

  /// 下一次写操作回 500。
  bool failNext = false;

  /// 设了就让写操作等着，直到放行（模拟网慢）。
  Completer<void>? gate;
  final List<String> writes = [];
  final List<Map<String, dynamic>> patches = [];

  String get base => settings['currency'] as String;

  List<String> get display =>
      ((settings['ui'] as Map)['displayCurrencies'] as List?)?.cast<String>() ?? const ['CNY', 'USD'];

  Map<String, dynamic> get fx => {
    'base': base,
    'asOf': asOf,
    'rates': {
      for (final e in stored.entries)
        if (e.key.startsWith('$base/')) e.key.split('/')[1]: e.value,
    },
    'manual': [...manual],
    'missing': [
      for (final c in missing)
        if (!stored.containsKey('$base/$c')) c,
    ],
  };

  http.Response _json(Object body, [int status = 200]) =>
      http.Response(jsonEncode(body), status, headers: {'content-type': 'application/json; charset=utf-8'});

  http.Client get client => MockClient((req) async {
    final path = req.url.path.replaceFirst('/api/v1', '');
    final body = req.body.isEmpty ? const <String, dynamic>{} : jsonDecode(req.body) as Map<String, dynamic>;
    if (req.method != 'GET') {
      writes.add('${req.method} $path');
      await gate?.future;
      if (failNext) {
        failNext = false;
        return _json({
          'error': {'code': 'internal', 'message': '服务器出错了'},
        }, 500);
      }
    }
    switch ('${req.method} ${path.startsWith('/fx/rates/') ? '/fx/rates' : path}') {
      case 'GET /settings':
        return _json(settings);
      case 'PATCH /settings':
        patches.add(body);
        settings = {
          ...settings,
          ...body,
          'ui': {...settings['ui'] as Map<String, dynamic>, ...?body['ui'] as Map<String, dynamic>?},
        };
        return _json(settings);
      case 'GET /stats/overview':
        return _json({'netWorthCents': 0, 'month': <String, dynamic>{}, 'fx': fx});
      case 'POST /fx/refresh':
        final failed = <Map<String, dynamic>>[];
        var updated = 0;
        for (final c in {...display, ...missing}) {
          if (c == base) continue;
          final rate = market['$base/$c'];
          if (rate == null) {
            failed.add({'currency': c, 'message': '没拿到汇率'});
          } else if (!manual.contains(c)) {
            stored['$base/$c'] = rate;
            updated++;
          }
        }
        return _json({'base': base, 'asOf': asOf, 'updated': updated, 'failed': failed, 'cached': false});
      case 'PUT /fx/rates':
        final c = path.split('/').last;
        stored['$base/$c'] = body['rateE6'] as int;
        manual.add(c);
        return _json(fx);
      case 'DELETE /fx/rates':
        final c = path.split('/').last;
        manual.remove(c);
        stored['$base/$c'] = market['$base/$c']!;
        return _json(fx);
      default:
        return _json(const <String, dynamic>{});
    }
  });
}

Future<ProviderContainer> _pump(
  WidgetTester tester,
  _FxServer server, {
  String role = 'admin',
  Size size = const Size(400, 900),
  double textScale = 1,
}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  final session = await sessionAs(role);
  final container = ProviderContainer(
    overrides: [
      localStoreProvider.overrideWithValue(MemoryLocalStore()),
      secureStoreProvider.overrideWithValue(MemorySecureStore()),
      sessionRepoProvider.overrideWithValue(session),
      apiProvider.overrideWithValue(ApiClient(baseUrl: 'https://x.dev', token: 'tok', inner: server.client)),
    ],
  );
  addTearDown(container.dispose);
  await tester.pumpWidget(
    UncontrolledProviderScope(
      container: container,
      child: MaterialApp(
        theme: lightTheme,
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(context).copyWith(textScaler: TextScaler.linear(textScale)),
          child: child!,
        ),
        home: const CurrencyPage(),
      ),
    ),
  );
  await tester.pumpAndSettle();
  return container;
}

Finder _chip(String code) => find.byKey(ValueKey('display-$code'));

bool _selected(WidgetTester tester, String code) => tester.widget<FilterChip>(_chip(code)).selected;

/// 一行汇率的全部文字：标题、小字、行尾。
List<String> _rate(WidgetTester tester, String code) => [
  for (final t in tester.widgetList<Text>(
    find.descendant(of: find.byKey(ValueKey('rate-$code')), matching: find.byType(Text)),
  ))
    t.data!,
];

Future<void> _pickBase(WidgetTester tester, String name) async {
  await tester.tap(find.byKey(const ValueKey('base-currency')));
  await tester.pumpAndSettle();
  await tester.tap(find.text(name).last);
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('平时只列用得着的币种，汇率写成「1 美元 = 多少人民币」', (tester) async {
    await _pump(tester, _FxServer());

    expect(_selected(tester, 'CNY'), isTrue);
    expect(_selected(tester, 'USD'), isTrue);
    expect(_chip('EUR'), findsNothing);
    expect(_rate(tester, 'USD'), ['1 美元', '7.1000 人民币']);
    expect(tester.getTopRight(find.text('7.1000 人民币')).dx, 400 - 16, reason: '数字和别的行尾一样，停在页边距上');
    expect(
      find.text('每 6 小时自动更新 · 上次 ${Dates.dateTimeLabel(DateTime.parse('2026-09-23T03:00:00.000Z').toLocal())}'),
      findsOneWidget,
    );

    await tester.tap(find.byKey(const ValueKey('display-more')));
    await tester.pumpAndSettle();
    expect(_chip('EUR'), findsOneWidget);
    expect(_chip('THB'), findsOneWidget);
    expect(find.byKey(const ValueKey('display-more')), findsNothing);
  });

  testWidgets('换了基准币，接着就按新的抓一遍汇率', (tester) async {
    final server = _FxServer();
    await _pump(tester, server);

    await _pickBase(tester, '美元');

    expect(server.writes, ['PATCH /settings', 'POST /fx/refresh']);
    expect(server.settings['currency'], 'USD');
    expect(_rate(tester, 'CNY'), ['1 人民币', '0.1408 美元']);
    expect(find.byKey(const ValueKey('rate-USD')), findsNothing);
  });

  testWidgets('基准币没存上：退回原来的，话写在那一行底下，也不去抓汇率', (tester) async {
    final server = _FxServer()..failNext = true;
    await _pump(tester, server);

    await _pickBase(tester, '美元');

    expect(server.writes, ['PATCH /settings']);
    expect(find.textContaining('没改成：'), findsOneWidget);
    expect(find.descendant(of: find.byKey(const ValueKey('base-currency')), matching: find.text('人民币')), findsWidgets);
    expect(_rate(tester, 'USD'), ['1 美元', '7.1000 人民币']);
  });

  testWidgets('添一个还没有汇率的币种，汇率自己跟上；取消了还留在原处', (tester) async {
    final server = _FxServer();
    await _pump(tester, server);

    await tester.tap(find.byKey(const ValueKey('display-more')));
    await tester.pumpAndSettle();
    await tester.tap(_chip('EUR'));
    await tester.pumpAndSettle();

    expect(server.display, ['CNY', 'USD', 'EUR']);
    expect(server.writes, ['PATCH /settings', 'POST /fx/refresh']);
    expect(_rate(tester, 'EUR'), ['1 欧元', '7.8000 人民币']);

    // 取消一个已经有汇率的：只是存设置。
    await tester.tap(_chip('USD'));
    await tester.pumpAndSettle();
    expect(server.display, ['CNY', 'EUR']);
    expect(server.writes.length, 3);
    expect(_selected(tester, 'USD'), isFalse);
  });

  testWidgets('连着点几个都算数，最后存的是最后的样子', (tester) async {
    final server = _FxServer();
    await _pump(tester, server);
    await tester.tap(find.byKey(const ValueKey('display-more')));
    await tester.pumpAndSettle();

    server.gate = Completer<void>();
    for (final c in ['EUR', 'USD', 'HKD']) {
      await tester.tap(_chip(c));
      await tester.pumpAndSettle();
    }
    // 还没存完就已经照点的显示了。
    expect([for (final c in ['CNY', 'USD', 'EUR', 'HKD']) _selected(tester, c)], [true, false, true, true]);
    server.gate!.complete();
    await tester.pumpAndSettle();

    expect(server.display, ['CNY', 'EUR', 'HKD']);
    expect(server.patches.length, 2);
    expect([for (final c in ['CNY', 'USD', 'EUR', 'HKD']) _selected(tester, c)], [true, false, true, true]);
  });

  testWidgets('最后一个取消不掉', (tester) async {
    final server = _FxServer()
      ..settings['ui'] = <String, dynamic>{
        'displayCurrencies': ['CNY'],
      };
    await _pump(tester, server);

    await tester.tap(_chip('CNY'));
    await tester.pumpAndSettle();

    expect(find.text('至少留一个。'), findsOneWidget);
    expect(_selected(tester, 'CNY'), isTrue);
    expect(server.writes, isEmpty);
  });

  testWidgets('没抓到的列在同一个列表里，点一下手填；手填的可以恢复自动', (tester) async {
    final server = _FxServer()..missing = ['JPY'];
    await _pump(tester, server);

    expect(_rate(tester, 'JPY'), ['1 日元', '没抓到', '合计里先按 0 算，点一下手填']);

    await tester.tap(find.byKey(const ValueKey('rate-JPY')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('rate-auto')), findsNothing);
    await tester.enterText(find.byKey(const ValueKey('rate-input')), '0');
    await tester.tap(find.byKey(const ValueKey('rate-save')));
    await tester.pumpAndSettle();
    expect(find.text('汇率填个正数，例如 7.10'), findsOneWidget);
    expect(server.writes, isEmpty);

    await tester.enterText(find.byKey(const ValueKey('rate-input')), '0.048');
    await tester.tap(find.byKey(const ValueKey('rate-save')));
    await tester.pumpAndSettle();
    expect(server.writes, ['PUT /fx/rates/JPY']);
    expect(server.stored['CNY/JPY'], 20833333);
    expect(_rate(tester, 'JPY'), ['1 日元', '0.04800 人民币', '手填的，不跟着更新']);

    // 手填的行点开能退回自动。
    server.market['CNY/JPY'] = 20000000;
    await tester.tap(find.byKey(const ValueKey('rate-JPY')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('rate-auto')));
    await tester.pumpAndSettle();
    expect(server.writes.last, 'DELETE /fx/rates/JPY');
    expect(_rate(tester, 'JPY'), ['1 日元', '0.05000 人民币']);
  });

  testWidgets('刷新：抓到的换新的；没抓到又有旧价的说一声，手填的和从没抓到过的不重复说', (tester) async {
    final server = _FxServer()
      ..settings['ui'] = <String, dynamic>{
        'displayCurrencies': ['CNY', 'USD', 'EUR', 'GBP'],
      }
      ..stored = {'CNY/USD': 140845, 'CNY/EUR': 128205, 'CNY/GBP': 110000}
      ..market = {'CNY/USD': 140000}
      ..missing = ['JPY']
      ..manual.add('GBP');
    await _pump(tester, server);

    await tester.tap(find.byKey(const ValueKey('rates-refresh')));
    await tester.pumpAndSettle();

    expect(_rate(tester, 'USD'), ['1 美元', '7.1429 人民币']);
    expect(find.text('欧元这次没抓到，先用旧的。'), findsOneWidget);
    expect(_rate(tester, 'EUR'), ['1 欧元', '7.8000 人民币']);
  });

  testWidgets('只用一种币：没有可刷新的，也就没有「刷新」', (tester) async {
    final server = _FxServer()
      ..settings['ui'] = <String, dynamic>{
        'displayCurrencies': ['CNY'],
      }
      ..stored = {}
      ..asOf = null;
    await _pump(tester, server);

    expect(find.text('现在只用到人民币，用到外币时会自动取汇率。'), findsOneWidget);
    expect(find.byKey(const ValueKey('rates-refresh')), findsNothing);
  });

  testWidgets('成员只能看：没有下拉、没有 chip，汇率点不开', (tester) async {
    final server = _FxServer()..missing = ['JPY'];
    await _pump(tester, server, role: 'member');

    expect(find.text('只有管理员能改。'), findsOneWidget);
    expect(find.byType(DropdownButton<String>), findsNothing);
    expect(find.byType(FilterChip), findsNothing);
    expect(find.text('人民币、美元'), findsOneWidget);
    expect(find.byKey(const ValueKey('rates-refresh')), findsNothing);
    expect(_rate(tester, 'JPY'), ['1 日元', '没抓到', '合计里先按 0 算']);
    await tester.tap(find.byKey(const ValueKey('rate-USD')));
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsNothing);
  });

  testWidgets('窄屏大字号不溢出', (tester) async {
    final server = _FxServer()
      ..missing = ['SGD']
      ..manual.add('USD');
    await _pump(tester, server, size: const Size(320, 1600), textScale: 2);
    expect(tester.takeException(), isNull);
    await tester.tap(find.byKey(const ValueKey('rate-USD')));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });
}
