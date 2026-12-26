import 'dart:convert';
import 'dart:typed_data';

import 'package:famledger/app/providers.dart';
import 'package:famledger/app/theme.dart';
import 'package:famledger/data/local/secure_store.dart';
import 'package:famledger/data/repos/session_repo.dart';
import 'package:famledger/platform/perk_notifications.dart';
import 'package:famledger/ui/auth/connect_page.dart';
import 'package:famledger/ui/auth/login_page.dart';
import 'package:famledger/ui/auth/setup_page.dart';
import 'package:famledger/ui/import/import_providers.dart';
import 'package:famledger/ui/widgets/widgets.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

/// 第一次打开走的三页：连接、首启、登录。
class _Server {
  bool needsSetup = true;
  bool offline = false;

  /// 服务器设了初始化口令；空着就是没设。
  String setupToken = '';
  final List<http.Request> requests = [];

  Iterable<String> get paths => requests.map((r) => '${r.url.origin}${r.url.path}');

  Map<String, dynamic> body(String path) =>
      jsonDecode(requests.lastWhere((r) => r.url.path == path).body) as Map<String, dynamic>;

  http.Client get client => MockClient((req) async {
    requests.add(req);
    if (offline) throw http.ClientException('Connection refused');
    http.Response reply(int status, Object body) =>
        http.Response(jsonEncode(body), status, headers: {'content-type': 'application/json; charset=utf-8'});
    switch (req.url.path) {
      case '/healthz':
        return reply(200, {'ok': true});
      case '/api/v1/setup/status':
        return reply(200, {'needsSetup': needsSetup, if (!needsSetup) 'householdName': '测试家庭'});
      case '/api/v1/setup/import':
        if (setupToken.isNotEmpty && req.headers['x-setup-token'] != setupToken) {
          return reply(403, {'error': {'code': 'forbidden', 'message': '初始化令牌不正确'}});
        }
        needsSetup = false;
        return reply(200, {'ok': true, 'full': true});
      case '/api/v1/setup':
        final sent = (jsonDecode(req.body) as Map)['setupToken'] ?? '';
        if (setupToken.isNotEmpty && sent != setupToken) {
          return reply(403, {'error': {'code': 'forbidden', 'message': '初始化令牌不正确'}});
        }
        return reply(200, {
          'token': 'tok-new',
          'deviceId': 'dev',
          'member': {'id': 'm1', 'username': 'mama', 'displayName': '妈妈', 'role': 'admin'},
        });
    }
    return reply(404, {'error': {'code': 'not_found', 'message': '没有'}});
  });
}

Future<void> _pump(
  WidgetTester tester,
  _Server server, {
  String at = '/connect',
  String? origin,
  String? remembered,
  double textScale = 1,
  ImportFilePicker? pick,
}) async {
  tester.view.physicalSize = const Size(390, 844);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  final secure = MemorySecureStore();
  if (remembered != null) secure.data[SessionRepo.baseUrlKey] = remembered;
  final session = SessionRepo(secure: secure, httpClient: server.client);
  await session.restore();
  final router = GoRouter(
    initialLocation: at,
    routes: [
      GoRoute(path: '/connect', builder: (_, _) => const ConnectPage()),
      GoRoute(path: '/setup', builder: (_, _) => const SetupPage()),
      GoRoute(path: '/login', builder: (_, _) => const LoginPage()),
      GoRoute(path: '/home', builder: (_, _) => const Scaffold(body: Text('首页'))),
    ],
  );
  addTearDown(router.dispose);
  await tester.pumpWidget(
    ProviderScope(
      overrides: [
        secureStoreProvider.overrideWithValue(secure),
        sessionRepoProvider.overrideWithValue(session),
        pageOriginProvider.overrideWithValue(origin),
        if (pick != null) packageFilePickerProvider.overrideWithValue(pick),
        perkNotificationSchedulerProvider.overrideWithValue(
          const UnsupportedPerkNotificationScheduler(PerkPushBlock.desktop),
        ),
      ],
      child: MaterialApp.router(
        theme: buildTheme(Brightness.light),
        routerConfig: router,
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(context).copyWith(textScaler: TextScaler.linear(textScale)),
          child: child!,
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

Finder _field(String label) => find.widgetWithText(TextField, label);

bool _focused(WidgetTester tester, String label) => tester
    .widget<EditableText>(find.descendant(of: _field(label), matching: find.byType(EditableText)))
    .focusNode
    .hasFocus;

void main() {
  group('连接', () {
    testWidgets('网页头一次打开：自己连上打开网页的那个地址，直接到首启向导', (tester) async {
      final server = _Server();
      await _pump(tester, server, origin: 'http://nas.local:48090');
      expect(find.text('建立你们家的账本'), findsOneWidget);
      expect(server.paths, contains('http://nas.local:48090/healthz'));
      expect(_focused(tester, '你的称呼'), isTrue, reason: '到了就能打字');
    });

    testWidgets('已经建好账本的，自己连上之后到登录页', (tester) async {
      await _pump(tester, _Server()..needsSetup = false, origin: 'http://nas.local:48090');
      expect(find.text('登录「测试家庭」'), findsOneWidget);
      expect(_focused(tester, '用户名'), isTrue);
    });

    testWidgets('网页放在别处、那个地址不是服务器：不报错，地址留着等人改', (tester) async {
      final server = _Server()..offline = true;
      await _pump(tester, server, origin: 'https://pages.example.com');
      expect(find.text('连接你的家账服务器'), findsOneWidget);
      expect(find.byIcon(Icons.error_outline), findsNothing);
      final field = tester.widget<TextField>(find.byType(TextField)).controller!;
      expect(field.text, 'https://pages.example.com');
      expect(field.selection.textInside(field.text), field.text, reason: '选中着，直接打字就换掉');

      server.offline = false;
      await tester.enterText(find.byType(TextField), '192.168.1.5');
      await tester.tap(find.text('连接'));
      await tester.pumpAndSettle();
      expect(find.text('建立你们家的账本'), findsOneWidget);
      expect(server.paths, contains('http://192.168.1.5:48090/healthz'));
    });

    testWidgets('记着服务器、来换一台的：不替人连', (tester) async {
      final server = _Server();
      await _pump(tester, server, origin: 'http://nas.local:48090', remembered: 'http://old.local:48090');
      expect(find.text('连接你的家账服务器'), findsOneWidget);
      expect(server.requests, isEmpty);
      // 这一组离场时会关掉正开着的输入连接：这页要是也算一组，跳到下一页光标就没了。
      expect(find.byType(AutofillGroup), findsNothing);
    });

    testWidgets('地址多打了东西：说人话，不去连', (tester) async {
      final server = _Server();
      await _pump(tester, server);
      await tester.enterText(find.byType(TextField), '192.168.1.5:80a');
      await tester.tap(find.text('连接'));
      await tester.pumpAndSettle();
      expect(find.text('这个地址不对，看看是不是多打、漏打了什么。'), findsOneWidget);
      expect(server.requests, isEmpty);
    });

    testWidgets('框底下只有一句：空着说能省什么，补全过的说会连到哪儿，写全了就不说', (tester) async {
      await _pump(tester, _Server());
      expect(find.text('不用写 http:// 和端口，会自动补上'), findsOneWidget);
      await tester.enterText(find.byType(TextField), '192.168.1.5');
      await tester.pumpAndSettle();
      expect(find.text('会连到 http://192.168.1.5:48090'), findsOneWidget);
      await tester.enterText(find.byType(TextField), 'https://ledger.example.com');
      await tester.pumpAndSettle();
      expect(find.textContaining('会连到'), findsNothing);
      expect(find.textContaining('自动补上'), findsNothing);
    });
  });

  group('首启', () {
    testWidgets('家庭名称先填好，再填三样就建成', (tester) async {
      final server = _Server();
      await _pump(tester, server, at: '/setup', remembered: 'http://nas.local:48090');
      expect(find.byType(TextField), findsNWidgets(4));
      expect(find.text('我们家'), findsOneWidget);
      expect(find.textContaining('口令'), findsNothing);

      await tester.enterText(_field('你的称呼'), '妈妈');
      await tester.enterText(_field('登录用户名'), 'mama');
      await tester.enterText(_field('密码'), 'demo1234');
      await tester.tap(find.text('创建家庭'));
      await tester.pumpAndSettle();
      expect(find.text('首页'), findsOneWidget);
      expect(server.body('/api/v1/setup'), {
        'householdName': '我们家',
        'username': 'mama',
        'password': 'demo1234',
        'displayName': '妈妈',
      });
    });

    testWidgets('服务器设了初始化口令：它要了才亮出那一格，别的都不用重填', (tester) async {
      final server = _Server()..setupToken = 's3cret';
      await _pump(tester, server, at: '/setup', remembered: 'http://nas.local:48090');
      await tester.enterText(_field('你的称呼'), '妈妈');
      await tester.enterText(_field('登录用户名'), 'mama');
      await tester.enterText(_field('密码'), 'demo1234');
      await tester.tap(find.text('创建家庭'));
      await tester.pumpAndSettle();
      expect(find.text('这台服务器设了初始化口令，填上再试。'), findsOneWidget);
      final token = tester.widget<TextField>(_field('初始化口令'));
      expect(token.focusNode!.hasFocus, isTrue);

      await tester.enterText(_field('初始化口令'), 'wrong');
      await tester.testTextInput.receiveAction(TextInputAction.go);
      await tester.pumpAndSettle();
      expect(find.text('初始化口令不对，看看服务器上设的 SETUP_TOKEN。'), findsOneWidget);

      await tester.enterText(_field('初始化口令'), 's3cret');
      await tester.tap(find.text('创建家庭'));
      await tester.pumpAndSettle();
      expect(find.text('首页'), findsOneWidget);
      expect(server.body('/api/v1/setup')['displayName'], '妈妈');
    });

    testWidgets('从旧服务器搬过来：选导出文件传上去，回登录页说一声', (tester) async {
      final server = _Server()..setupToken = 's3cret';
      await _pump(
        tester,
        server,
        at: '/setup',
        remembered: 'http://nas.local:48090',
        pick: () async => PickedImportFile(name: 'famledger-all.json.gz', bytes: Uint8List.fromList([31, 139, 1])),
      );
      Future<void> tapImport() async {
        final button = find.byKey(const ValueKey('setup-import'));
        await tester.ensureVisible(button);
        await tester.tap(button);
        await tester.pumpAndSettle();
      }

      await tapImport();
      expect(find.text('这台服务器设了初始化口令，填上再试。'), findsOneWidget);

      await tester.enterText(_field('初始化口令'), 's3cret');
      await tapImport();
      final sent = server.requests.lastWhere((r) => r.url.path == '/api/v1/setup/import');
      expect(sent.bodyBytes, [31, 139, 1]);
      expect(sent.headers['x-setup-token'], 's3cret');
      expect(find.text('数据导入好了，用原来的账号密码登录'), findsOneWidget);
    });

    testWidgets('窄屏大字号不溢出', (tester) async {
      await _pump(tester, _Server(), at: '/setup', remembered: 'http://nas.local:48090', textScale: 2);
      expect(tester.takeException(), isNull);
    });
  });

  testWidgets('密码框：小眼睛点一下看得见，再点遮回去', (tester) async {
    await _pump(tester, _Server()..needsSetup = false, at: '/login', remembered: 'http://nas.local:48090');
    bool hidden() => tester.widget<TextField>(_field('密码')).obscureText;
    expect(hidden(), isTrue);
    await tester.tap(find.byTooltip('显示密码'));
    await tester.pumpAndSettle();
    expect(hidden(), isFalse);
    await tester.tap(find.byTooltip('隐藏密码'));
    await tester.pumpAndSettle();
    expect(hidden(), isTrue);
  });

  testWidgets('密码框：按「下一项」到下一格，不落在小眼睛上', (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Column(
            children: [
              PasswordField(
                controller: TextEditingController(),
                labelText: '当前密码',
                autofocus: true,
                textInputAction: TextInputAction.next,
              ),
              PasswordField(controller: TextEditingController(), labelText: '新密码'),
            ],
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.testTextInput.receiveAction(TextInputAction.next);
    await tester.pump();
    expect(_focused(tester, '新密码'), isTrue);
  });

  testWidgets('登录那两格交给密码管理器认；别的口令不给它填', (tester) async {
    await _pump(tester, _Server()..needsSetup = false, at: '/login', remembered: 'http://nas.local:48090');
    expect(tester.widget<TextField>(_field('用户名')).autofillHints, [AutofillHints.username]);
    expect(tester.widget<TextField>(_field('密码')).autofillHints, [AutofillHints.password]);
    expect(find.byType(AutofillGroup), findsOneWidget);
    expect(PasswordField(controller: TextEditingController()).autofillHints, isNull);
  });

  testWidgets('输入框的标签整个待在灰底框里面，不压在边上', (tester) async {
    await _pump(tester, _Server());
    final box = tester.getRect(find.byType(TextField));
    final label = tester.getRect(find.text('服务器地址'));
    expect(label.top, greaterThanOrEqualTo(box.top + 4));
  });
}
