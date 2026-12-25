import 'dart:convert';

import 'package:famledger/app/ledger_gate.dart';
import 'package:famledger/app/providers.dart';
import 'package:famledger/app/theme.dart';
import 'package:famledger/data/api/api_client.dart';
import 'package:famledger/data/local/local_store.dart';
import 'package:famledger/data/models/models.dart';
import 'package:famledger/data/repos/ledger_repo.dart';
import 'package:famledger/ui/widgets/widgets.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

const LedgerData _synced = LedgerData(seq: 7, members: [Member(id: 'm1', username: 'mama', displayName: '妈妈')]);

/// 先给一份什么都没有的主数据；[sync] 照 [next] 来：给数据就换上，给错误就抛。
class _Ledger extends LedgerController {
  _Ledger(this.initial, [this.next]);

  final LedgerData initial;
  Object? next;
  int syncs = 0;

  @override
  Future<LedgerData> build() async => initial;

  @override
  Future<void> sync({bool full = false}) async {
    syncs++;
    final result = next;
    if (result is LedgerData) {
      state = AsyncData(result);
      ref.read(ledgerSyncErrorProvider.notifier).state = null;
    } else if (result != null) {
      ref.read(ledgerSyncErrorProvider.notifier).state = result;
      throw result;
    }
  }
}

Future<void> _pump(WidgetTester tester, _Ledger ledger, {Object? error, bool enabled = true}) async {
  await tester.pumpWidget(
    ProviderScope(
      overrides: [
        ledgerProvider.overrideWith(() => ledger),
        ledgerSyncErrorProvider.overrideWith((ref) => error),
      ],
      child: MaterialApp(
        theme: buildTheme(Brightness.light),
        home: LedgerGate(
          enabled: enabled,
          child: const Scaffold(body: Text('还没有板块')),
        ),
      ),
    ),
  );
  await tester.pump();
}

final _offline = ApiException(0, 'network', '连不上服务器');

void main() {
  testWidgets('一次都没同步下来、还没有结果：画骨架，不说「还没有板块」', (tester) async {
    await _pump(tester, _Ledger(const LedgerData()));
    expect(find.byType(SkeletonList), findsOneWidget);
    expect(find.text('还没有板块'), findsNothing);
    expect(find.text('账本还没同步下来'), findsNothing);
  });

  testWidgets('没同步成：说原因，重试成了就放行', (tester) async {
    final ledger = _Ledger(const LedgerData(), _offline);
    await _pump(tester, ledger, error: _offline);
    expect(find.text('账本还没同步下来'), findsOneWidget);
    expect(find.text('连不上服务器。看看网络和服务器，通了会自己接上。'), findsOneWidget);
    expect(find.text('还没有板块'), findsNothing);

    // 还是连不上：留在原地，不抛到外面。
    await tester.tap(find.text('重试'));
    await tester.pumpAndSettle();
    expect(ledger.syncs, 1);
    expect(find.text('账本还没同步下来'), findsOneWidget);

    ledger.next = _synced;
    await tester.tap(find.text('重试'));
    await tester.pumpAndSettle();
    expect(ledger.syncs, 2);
    expect(find.text('还没有板块'), findsOneWidget, reason: '这回是真的没有');
  });

  testWidgets('第一次就连不上：隔几秒自己再试，通了自己进来，中间不闪骨架', (tester) async {
    var offline = true;
    var asked = 0;
    final client = MockClient((req) async {
      asked++;
      if (offline) throw http.ClientException('connection refused');
      return http.Response(
        jsonEncode({
          'since': 0,
          'next': 3,
          'more': false,
          'members': [
            {'id': 'm1', 'username': 'mama', 'displayName': 'mama'},
          ],
        }),
        200,
        headers: {'content-type': 'application/json; charset=utf-8'},
      );
    });
    final repo = LedgerRepo(
      api: ApiClient(baseUrl: 'https://x.dev', inner: client),
      store: MemoryLocalStore(),
    );
    addTearDown(repo.dispose);
    await tester.pumpWidget(
      ProviderScope(
        overrides: [ledgerRepoProvider.overrideWithValue(repo)],
        child: MaterialApp(
          theme: buildTheme(Brightness.light),
          home: const LedgerGate(child: Scaffold(body: Text('还没有板块'))),
        ),
      ),
    );
    await tester.pump();
    await tester.pump();
    expect(find.text('账本还没同步下来'), findsOneWidget);
    expect(asked, 1);

    // 3 秒后再试，还是不通：说明一直在，没有换成骨架。
    await tester.pump(const Duration(seconds: 3));
    expect(asked, 2);
    expect(find.text('账本还没同步下来'), findsOneWidget);
    await tester.pump();
    expect(find.text('账本还没同步下来'), findsOneWidget);

    // 下一次隔得久一点；这回通了。
    offline = false;
    await tester.pump(const Duration(seconds: 3));
    expect(asked, 2);
    await tester.pump(const Duration(seconds: 3));
    await tester.pump();
    expect(asked, 3);
    expect(find.text('还没有板块'), findsOneWidget);

    // 同步下来就不再问了。
    await tester.pump(const Duration(minutes: 2));
    expect(asked, 3);
  });

  testWidgets('同步过的（哪怕现在断着网）和不靠主数据的页面都直接放行', (tester) async {
    await _pump(tester, _Ledger(_synced), error: _offline);
    expect(find.text('还没有板块'), findsOneWidget);

    await tester.pumpWidget(const SizedBox());
    await _pump(tester, _Ledger(const LedgerData()), error: _offline, enabled: false);
    expect(find.text('还没有板块'), findsOneWidget);
  });

  testWidgets('三种宽度、大字号都装得下', (tester) async {
    addTearDown(tester.view.reset);
    tester.view.devicePixelRatio = 1.0;
    tester.platformDispatcher.textScaleFactorTestValue = 1.5;
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    for (final size in const [Size(360, 640), Size(800, 1000), Size(1400, 900)]) {
      tester.view.physicalSize = size;
      await tester.pumpWidget(const SizedBox());
      await _pump(tester, _Ledger(const LedgerData()), error: _offline);
      expect(tester.takeException(), isNull, reason: '$size');
      expect(find.text('重试'), findsOneWidget);
    }
  });

  test('哪些地址不拦：连不上时正要去那几页看原因、换地址', () {
    for (final open in ['/settings', '/settings/server', '/settings/about', '/settings/backup', '/settings/ai']) {
      expect(LedgerGate.needs(open), isFalse, reason: open);
    }
    for (final gated in ['/home', '/transactions/t1', '/funds', '/settings/members', '/settings/recurring', '/assets?tab=debts']) {
      expect(LedgerGate.needs(gated), isTrue, reason: gated);
    }
    expect(LedgerGate.needs('/settings/server?from=home'), isFalse, reason: '查询参数不算');
  });
}
