import 'dart:convert';

import 'package:famledger/app/providers.dart';
import 'package:famledger/app/router.dart';
import 'package:famledger/app/theme.dart';
import 'package:famledger/data/api/api_client.dart';
import 'package:famledger/data/local/local_store.dart';
import 'package:famledger/data/local/outbox.dart';
import 'package:famledger/data/local/secure_store.dart';
import 'package:famledger/data/repos/session_repo.dart';
import 'package:famledger/data/repos/transactions_repo.dart';
import 'package:famledger/ui/settings/server_page.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

import 'assets_harness.dart' show AssetsBackend, bootAssets, sessionAs, settle, tapVisible;

/// 只替掉「待上传 / 未能上传」这几件事，其余沿用真实实现。
class FakeTxRepo extends TransactionsRepo {
  FakeTxRepo(this._failed)
    : super(
        api: ApiClient(
          baseUrl: 'https://x.dev',
          inner: MockClient((req) async => http.Response('{}', 200)),
        ),
        outbox: Outbox(MemoryLocalStore()),
      );

  List<OutboxFailure> _failed;
  bool cleared = false;

  /// 还没传上去的几笔；点「立即上传」之后剩 [leftAfterFlush] 笔（null = 一笔没传成）。
  int pending = 0;
  int? leftAfterFlush;

  /// 设了就让对应的一步抛出来（模拟本地存储读不出 / 写不进）。
  Object? loadError;
  Object? clearError;

  @override
  List<OutboxFailure> get failedItems => _failed;

  @override
  Future<List<OutboxFailure>> loadFailed() async {
    if (loadError != null) throw loadError!;
    return _failed;
  }

  @override
  Future<void> clearFailed() async {
    if (clearError != null) throw clearError!;
    cleared = true;
    _failed = const [];
  }

  @override
  Future<int> pendingCount() async => pending;

  @override
  Future<void> flushOutbox() async => pending = leftAfterFlush ?? pending;
}

OutboxFailure failure(String clientId, int cents, String message) => OutboxFailure(
  clientId: clientId,
  code: 'bad_request',
  message: message,
  at: DateTime(2026, 9, 12, 20, 30),
  payload: {
    'clientId': clientId,
    'type': 'expense',
    'amountCents': cents,
    'currency': 'CNY',
    'occurredAt': '2026-09-11T12:15:00+08:00',
    'merchant': '巷口面馆 $clientId',
  },
);

Future<ProviderContainer> boot(FakeTxRepo repo, {http.Client? client}) async {
  final secure = MemorySecureStore();
  secure.data[SessionRepo.baseUrlKey] = 'https://ledger.example.com';
  secure.data[SessionRepo.sessionKey] = jsonEncode({
    'baseUrl': 'https://ledger.example.com',
    'token': 'tok',
    'deviceId': 'dev',
    'me': {'id': 'm1', 'username': 'mama', 'displayName': '妈妈', 'role': 'admin'},
  });
  final session = SessionRepo(secure: secure, httpClient: client);
  await session.restore();
  return ProviderContainer(
    overrides: [
      localStoreProvider.overrideWithValue(MemoryLocalStore()),
      secureStoreProvider.overrideWithValue(secure),
      sessionRepoProvider.overrideWithValue(session),
      transactionsRepoProvider.overrideWithValue(repo),
    ],
  );
}

Future<void> pump(WidgetTester tester, ProviderContainer container) async {
  addTearDown(container.dispose);
  await tester.pumpWidget(
    UncontrolledProviderScope(
      container: container,
      child: MaterialApp(
        theme: buildTheme(Brightness.light),
        home: const ServerPage(),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('改密码：出了错写在那一格下面、填好的不丢，改好了才关', (tester) async {
    final sent = <Map<String, dynamic>>[];
    final client = MockClient((req) async {
      final body = jsonDecode(req.body) as Map<String, dynamic>;
      sent.add(body);
      final ok = body['oldPassword'] == 'demo1234';
      return http.Response(
        jsonEncode(ok ? {'ok': true} : {'error': {'code': 'invalid_credentials', 'message': '当前密码不正确'}}),
        ok ? 200 : 401,
        headers: {'content-type': 'application/json; charset=utf-8'},
      );
    });
    await pump(tester, await boot(FakeTxRepo(const []), client: client));
    expect(find.text('手机丢了就改，别的设备都会退出'), findsOneWidget);
    await tester.tap(find.text('修改密码'));
    await tester.pumpAndSettle();
    final fields = find.byType(TextField);
    expect(fields, findsNWidgets(2));
    String text(int i) => tester.widget<TextField>(fields.at(i)).controller!.text;
    String? error(int i) => tester.widget<TextField>(fields.at(i)).decoration!.errorText;

    // 太短：不发请求。
    await tester.enterText(fields.at(1), '12345');
    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();
    expect((error(0), error(1)), ('填一下现在用的密码', '新密码至少 6 位'));
    expect(sent, isEmpty);

    // 当前密码不对：弹层还在，新密码不用重打，人也没被登出。
    await tester.enterText(fields.at(0), 'wrong');
    await tester.enterText(fields.at(1), 'newpass1');
    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();
    expect((error(0), error(1), text(1)), ('当前密码不正确', null, 'newpass1'));
    expect(find.byType(SnackBar), findsNothing);

    await tester.enterText(fields.at(0), 'demo1234');
    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();
    expect(fields, findsNothing);
    expect(find.text('密码已更新，别的设备要重新登录'), findsOneWidget);
    expect(sent.last, {'oldPassword': 'demo1234', 'newPassword': 'newpass1'});
  });

  testWidgets('没有要传的、也没出错：这一段一行都不占', (tester) async {
    await pump(tester, await boot(FakeTxRepo(const [])));
    expect(find.textContaining('上传'), findsNothing);
    expect(find.textContaining('传上去'), findsNothing);
    expect(find.byType(Divider), findsOneWidget);
    // 正常内容还在。
    expect(find.text('服务器地址'), findsOneWidget);
    expect(find.text('修改密码'), findsOneWidget);
  });

  testWidgets('还没传上去的说一句；点「立即上传」传完，这一行就没了', (tester) async {
    final repo = FakeTxRepo(const [])
      ..pending = 2
      ..leftAfterFlush = 0;
    await pump(tester, await boot(repo));
    expect(find.text('2 笔等着上传'), findsOneWidget);
    expect(find.text('连上服务器会自动补传'), findsOneWidget);

    await tester.tap(find.text('立即上传'));
    await tester.pumpAndSettle();
    expect(find.textContaining('等着上传'), findsNothing);
    expect(find.byType(SnackBar), findsNothing);
  });

  testWidgets('还是连不上：就在那一行里说，不弹提示', (tester) async {
    await pump(tester, await boot(FakeTxRepo(const [])..pending = 2));
    await tester.tap(find.text('立即上传'));
    await tester.pumpAndSettle();
    expect(find.text('2 笔等着上传'), findsOneWidget);
    expect(find.text('还是没传上去，连上服务器会自动再试'), findsOneWidget);
    expect(find.byType(SnackBar), findsNothing);
  });

  testWidgets('服务器没收下的直接列出来：记的什么、多少钱、哪天、为什么；清除前问一句', (tester) async {
    final repo = FakeTxRepo([
      failure('c1', 3250, '板块不存在'),
      failure('c2', 990, '金额不对'),
    ]);
    await pump(tester, await boot(repo));

    expect(find.text('2 笔没传上去'), findsOneWidget);
    expect(find.text('服务器没收下，点一笔改好再记'), findsOneWidget);
    final row = find.byKey(const ValueKey('failed-c1'));
    expect(find.descendant(of: row, matching: find.text('巷口面馆 c1')), findsOneWidget);
    expect(find.descendant(of: row, matching: find.text('¥32.50')), findsOneWidget);
    expect(find.descendant(of: row, matching: find.textContaining('9月11日')), findsOneWidget);
    expect(find.descendant(of: row, matching: find.textContaining('板块不存在')), findsOneWidget);
    // 错误码、编号是给开发看的，不往上摆。
    expect(find.textContaining('bad_request'), findsNothing);

    await tester.tap(find.text('清除'));
    await tester.pumpAndSettle();
    expect(find.text('清除这 2 笔？'), findsOneWidget);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(repo.cleared, isFalse);

    await tester.tap(find.text('清除'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilledButton, '清除'));
    await tester.pumpAndSettle();
    expect(repo.cleared, isTrue);
    expect(find.textContaining('没传上去'), findsNothing);
  });

  testWidgets('没收下的是一处改动：照样列出来，但没有整笔内容可填，点不开', (tester) async {
    final repo = FakeTxRepo([
      OutboxFailure(
        clientId: 'c3',
        code: 'not_found',
        message: '这笔流水不存在',
        at: DateTime(2026, 9, 12, 20, 30),
        payload: const {'id': 'tx9', 'note': '改个备注'},
      ),
    ]);
    await pump(tester, await boot(repo));
    expect(find.text('服务器没收下'), findsOneWidget);
    final row = tester.widget<ListTile>(find.byKey(const ValueKey('failed-c3')));
    expect((row.title as Text).data, '一处改动');
    expect(row.onTap, isNull);
  });

  testWidgets('点没传上去的一笔：带着原来的内容打开记一笔，存好就从这里去掉', (tester) async {
    final backend = AssetsBackend();
    final store = MemoryLocalStore();
    await store.write(TransactionsRepo.failedKey, [
      failure('c1', 3250, '板块不存在').toJson(),
      failure('c2', 990, '金额不对').toJson(),
    ]);
    final container = bootAssets(backend, store: store, session: await sessionAs('admin'));
    addTearDown(container.dispose);
    tester.view.physicalSize = const Size(400, 1600);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    final router = container.read(routerProvider);
    router.go('/settings/server');
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp.router(theme: buildTheme(Brightness.light), routerConfig: router),
      ),
    );
    await settle(tester);

    await tapVisible(tester, find.byKey(const ValueKey('failed-c1')));
    expect(find.text('记一笔'), findsOneWidget);
    expect(find.text('¥32.50'), findsOneWidget);
    expect(find.widgetWithText(TextField, '巷口面馆 c1'), findsOneWidget);
    // 上次为什么没收下，也带过来。
    expect(find.text('上次没传上去：板块不存在'), findsOneWidget);

    await tapVisible(tester, find.byKey(const ValueKey('save-tx')));
    final sent = backend.lastBody('POST', '/transactions');
    expect(sent['amountCents'], 3250);
    expect(sent['merchant'], '巷口面馆 c1');
    expect(sent['occurredAt'], startsWith('2026-09-11T'));
    expect(sent['clientId'], isNot('c1'));

    // 回到服务器页，只剩另一笔。
    expect(find.text('1 笔没传上去'), findsOneWidget);
    expect(find.byKey(const ValueKey('failed-c1')), findsNothing);
    expect(find.byKey(const ValueKey('failed-c2')), findsOneWidget);
    expect((await store.read<List<dynamic>>(TransactionsRepo.failedKey))!.length, 1);
  });

  testWidgets('读本地队列失败：页面不崩、行内提示、能重试', (tester) async {
    final repo = FakeTxRepo([failure('c1', 3250, '板块不存在')])
      ..pending = 2
      ..loadError = Exception('磁盘读不出来');
    await pump(tester, await boot(repo));

    // 出错要说出来，不能装作都传完了；其余内容照常。
    expect(find.textContaining('磁盘读不出来'), findsOneWidget);
    expect(find.text('服务器地址'), findsOneWidget);
    expect(find.text('修改密码'), findsOneWidget);
    expect(tester.takeException(), isNull);

    // 存储恢复后点「重试」能读出来，错误提示消失。
    repo.loadError = null;
    await tester.tap(find.text('重试'));
    await tester.pumpAndSettle();
    expect(find.textContaining('磁盘读不出来'), findsNothing);
    expect(find.text('2 笔等着上传'), findsOneWidget);
    expect(find.text('1 笔没传上去'), findsOneWidget);
  });

  testWidgets('清除失败：行内提示，那几笔还在', (tester) async {
    final repo = FakeTxRepo([failure('c1', 3250, '板块不存在')])
      ..clearError = Exception('写不进去');
    await pump(tester, await boot(repo));

    await tester.tap(find.text('清除'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilledButton, '清除'));
    await tester.pumpAndSettle();

    expect(tester.takeException(), isNull);
    expect(find.textContaining('写不进去'), findsOneWidget);
    expect(find.text('1 笔没传上去'), findsOneWidget);
    expect(repo.cleared, isFalse);
  });

  testWidgets('退出登录会清掉还没传上去的：等着传的和没收下的都算上，先问一句', (tester) async {
    final repo = FakeTxRepo([failure('c1', 3250, '板块不存在')])..pending = 2;
    await pump(tester, await boot(repo));
    await tester.scrollUntilVisible(find.text('退出登录'), 100, scrollable: find.byType(Scrollable).first);
    await tapVisible(tester, find.text('退出登录'));
    expect(find.text('还有 3 笔没传上去'), findsOneWidget);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(find.text('退出登录'), findsOneWidget);
  });
}
