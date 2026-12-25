import 'dart:convert';

import 'package:famledger/app/providers.dart';
import 'package:famledger/app/theme.dart';
import 'package:famledger/capture/capture_types.dart';
import 'package:famledger/capture/classifier.dart';
import 'package:famledger/capture/pipeline.dart';
import 'package:famledger/data/api/api_client.dart';
import 'package:famledger/data/local/local_store.dart';
import 'package:famledger/data/local/secure_store.dart';
import 'package:famledger/data/repos/session_repo.dart';
import 'package:famledger/platform/capture_channel.dart';
import 'package:famledger/platform/capture_providers.dart';
import 'package:famledger/platform/file_capture_store.dart';
import 'package:famledger/platform/share_import.dart';
import 'package:famledger/ui/settings/capture_page.dart';
import 'package:famledger/ui/settings/settings_page.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

class FakeCapturePlatform implements CapturePlatform {
  FakeCapturePlatform({
    this.listener = ListenerState.off,
    this.permission = NotificationPermission.denied,
    this.allowed = const ['com.eg.android.AlipayGphone', 'com.tencent.mm'],
    this.device = const DeviceInfo(manufacturer: 'Xiaomi', brand: 'Redmi', sdkInt: 33, debug: true),
  });

  ListenerState listener;
  NotificationPermission permission;
  List<String> allowed;
  DeviceInfo device;
  int openedListenerSettings = 0;
  int openedAppDetails = 0;
  int requestedPermission = 0;
  int testNotifications = 0;

  @override
  bool get isSupported => true;

  @override
  Stream<String> get openCapture => const Stream.empty();

  @override
  Future<ListenerState> listenerState() async => listener;

  @override
  Future<void> openListenerSettings() async => openedListenerSettings++;

  @override
  Future<void> openAppDetails() async => openedAppDetails++;

  @override
  Future<List<String>> getAllowedPackages() async => allowed;

  @override
  Future<void> setAllowedPackages(List<String> packages) async => allowed = packages;

  @override
  Future<List<InstalledApp>> getInstalledApps() async => const [
    InstalledApp(package: 'com.eg.android.AlipayGphone', label: '支付宝'),
    InstalledApp(package: 'com.tencent.mm', label: '微信'),
    InstalledApp(package: 'com.unionpay', label: '云闪付'),
  ];

  @override
  Future<bool> postTestNotification(String title, String text) async {
    testNotifications++;
    return true;
  }

  @override
  Future<NotificationPermission> notificationPermission() async => permission;

  @override
  Future<void> requestNotificationPermission() async => requestedPermission++;

  @override
  Future<DeviceInfo> deviceInfo() async => device;

  @override
  Future<void> sendWaiting() async {}
}

/// 假的分享导入服务：剪贴板里有什么由测试决定。
class FakeShareImport extends ShareImportService {
  FakeShareImport(this.outcome)
    : super(pipeline: () async => null, observeLifecycle: false, deepLinksEnabled: false);

  final CaptureOutcome? outcome;
  int calls = 0;

  @override
  Future<CaptureOutcome?> importFromClipboard() async {
    calls++;
    return outcome;
  }
}

http.Response jsonOk(Object body) => http.Response(
  jsonEncode(body),
  200,
  headers: {'content-type': 'application/json; charset=utf-8'},
);

const Map<String, dynamic> changesBody = {
  'since': 0,
  'next': 3,
  'more': false,
  'members': [{'id': 'm1', 'username': 'mama', 'displayName': '妈妈', 'role': 'admin'}],
  'accounts': [{'id': 'a1', 'name': '我的支付宝', 'kind': 'alipay'}],
  'funds': [
    {'id': 'f1', 'name': '家庭公共', 'isDefault': true},
    {'id': 'f2', 'name': '宠物'},
  ],
  'categories': [
    {'id': 'c1', 'name': '餐饮', 'kind': 'expense'},
    {'id': 'c2', 'name': '交通', 'kind': 'expense'},
  ],
  'rules': [],
  'budgets': [],
  'transactions': [],
};

MockClient api({
  List<http.Request>? seen,
  double threshold = 0.75,
  String aiTrigger = 'off',
  List<Map<String, dynamic>> providers = const [],
  String? aiSays,
  http.Response Function(http.Request request)? inbox,
}) => MockClient((request) async {
  seen?.add(request);
  final path = request.url.path;
  if (path.contains('/inbox')) return inbox?.call(request) ?? jsonOk(const {'token': 'tok-1', 'usedAt': null, 'items': []});
  if (path.endsWith('/changes')) return jsonOk(changesBody);
  if (path.endsWith('/settings')) {
    final patch = request.method == 'PATCH' ? jsonDecode(request.body) as Map<String, dynamic> : const {};
    final capture = <String, dynamic>{
      'defaultFundId': null,
      'defaultAccountId': null,
      'autoConfirmThreshold': threshold,
      'aiTrigger': aiTrigger,
      'aiAutoConfirm': false,
      'aiProviderId': null,
      ...?(patch['capture'] as Map<String, dynamic>?),
    };
    return jsonOk({'name': '测试家庭', 'currency': 'CNY', 'capture': capture, 'ui': {'firstDayOfMonth': 1}});
  }
  if (path.endsWith('/ai/providers')) return jsonOk({'items': providers});
  if (path.endsWith('/ai/classify')) return jsonOk({'categoryId': aiSays, 'fundId': null, 'confidence': 0.8});
  return jsonOk(const {});
});

Future<ProviderContainer> boot({
  required CapturePlatform platform,
  required LocalCaptureStore store,
  MockClient? client,
  String role = 'admin',
  ShareImportService? shareImport,
  String baseUrl = 'https://x.dev',
}) async {
  final secure = MemorySecureStore();
  secure.data[SessionRepo.baseUrlKey] = 'https://x.dev';
  secure.data[SessionRepo.sessionKey] = jsonEncode({
    'baseUrl': 'https://x.dev',
    'token': 'tok',
    'deviceId': 'dev',
    'me': {'id': 'm1', 'username': 'mama', 'displayName': '妈妈', 'role': role},
  });
  final repo = SessionRepo(secure: secure);
  await repo.restore();
  return ProviderContainer(
    overrides: [
      localStoreProvider.overrideWithValue(MemoryLocalStore()),
      secureStoreProvider.overrideWithValue(secure),
      sessionRepoProvider.overrideWithValue(repo),
      apiProvider.overrideWithValue(ApiClient(baseUrl: baseUrl, token: 'tok', inner: client ?? api())),
      capturePlatformProvider.overrideWithValue(platform),
      captureStoreProvider.overrideWith((ref) async => store),
      if (shareImport != null) shareImportProvider.overrideWithValue(shareImport),
    ],
  );
}

Future<void> pumpPage(
  WidgetTester tester,
  ProviderContainer container, {
  Widget page = const CapturePage(),
}) async {
  addTearDown(container.dispose);
  tester.view.physicalSize = const Size(800, 1600);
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

/// 阈值、默认值、AI 归类、试一条通知都折在「高级」里。
Future<void> openAdvanced(WidgetTester tester) async {
  await tester.tap(find.text('高级'));
  await tester.pumpAndSettle();
}

Finder rowOf(String key) => find.byKey(ValueKey(key));

DropdownButton<String?> triggerOf(WidgetTester tester) => tester.widget<DropdownButton<String?>>(
  find.descendant(of: rowOf('capture-ai-trigger'), matching: find.byType(DropdownButton<String?>)),
);

void main() {
  // 用内存存储：testWidgets 跑在 FakeAsync 里，真实文件 IO 永远等不到回调。
  late MemoryCaptureStore store;

  setUp(() => store = MemoryCaptureStore());

  testWidgets('没开：说清没开什么，按钮直接去开；小米上查不出自启动开没开的，多一行提醒', (tester) async {
    final platform = FakeCapturePlatform();
    await pumpPage(tester, await boot(platform: platform, store: store));

    expect(find.text('自动记账还没开'), findsOneWidget);
    await tester.tap(find.text('去开启'));
    await tester.pump();
    expect(platform.openedListenerSettings, 1);

    expect(find.text('通知权限没开'), findsOneWidget);
    await tester.tap(find.text('允许'));
    await tester.pump();
    expect(platform.requestedPermission, 1);

    await tester.tap(find.text('打开「自启动」'));
    await tester.pump();
    expect(platform.openedAppDetails, 1);
  });

  testWidgets('小米没给自启动：照样在记，另说一句什么时候会停，按钮去应用信息；开了两行都没有', (tester) async {
    const xiaomi = 'Xiaomi';
    final platform = FakeCapturePlatform(
      listener: ListenerState.fragile,
      permission: NotificationPermission.granted,
      device: const DeviceInfo(manufacturer: xiaomi, brand: 'Redmi', sdkInt: 33, autoStart: false),
    );
    await pumpPage(tester, await boot(platform: platform, store: store));
    expect(find.text('正在自动记账'), findsOneWidget);
    expect(find.text('自启动没开'), findsOneWidget);
    expect(find.text('打开「自启动」'), findsNothing, reason: '同一件事不说两遍');
    await tester.tap(find.text('去开启'));
    expect(platform.openedAppDetails, 1);
    expect(platform.openedListenerSettings, 0);

    platform
      ..listener = ListenerState.on
      ..device = const DeviceInfo(manufacturer: xiaomi, brand: 'Redmi', sdkInt: 33, autoStart: true);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pumpAndSettle();
    expect(find.text('正在自动记账'), findsOneWidget);
    expect(find.text('自启动没开'), findsNothing);
    expect(find.text('打开「自启动」'), findsNothing);
  });

  testWidgets('结果通知被别的应用收走了：说是谁干的、怎么办；好了就不说', (tester) async {
    final platform = FakeCapturePlatform(
      listener: ListenerState.on,
      permission: NotificationPermission.granted,
      device: const DeviceInfo(manufacturer: 'Google', brand: 'google', sdkInt: 35, resultsTaken: true),
    );
    await pumpPage(tester, await boot(platform: platform, store: store));
    expect(find.text('结果通知被别的应用收走了'), findsOneWidget);

    platform.device = const DeviceInfo(manufacturer: 'Google', brand: 'google', sdkInt: 35);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pumpAndSettle();
    expect(find.text('结果通知被别的应用收走了'), findsNothing);
  });

  testWidgets('先看过一次这页，离开以后结果通知才被收走：再进来就说', (tester) async {
    const android = DeviceInfo(manufacturer: 'Google', brand: 'google', sdkInt: 35);
    final platform = FakeCapturePlatform(listener: ListenerState.on, permission: NotificationPermission.granted, device: android);
    final container = await boot(platform: platform, store: store);
    await pumpPage(tester, container);
    expect(find.text('结果通知被别的应用收走了'), findsNothing);

    await pumpPage(tester, container, page: const SizedBox());
    platform.device = const DeviceInfo(manufacturer: 'Google', brand: 'google', sdkInt: 35, resultsTaken: true);
    await pumpPage(tester, container);
    expect(find.text('结果通知被别的应用收走了'), findsOneWidget);
  });

  testWidgets('停了、断开了：说的不是「还没开」，按钮都是去系统里那个开关', (tester) async {
    final platform = FakeCapturePlatform(listener: ListenerState.stopped, permission: NotificationPermission.granted);
    await pumpPage(tester, await boot(platform: platform, store: store));
    expect(find.text('自动记账停了'), findsOneWidget);
    expect(find.text('系统收回了「通知使用权」，重新打开就接着记'), findsOneWidget);
    await tester.tap(find.text('去开启'));

    platform.listener = ListenerState.disconnected;
    await tester.drag(find.text('自动记账停了'), const Offset(0, 400));
    await tester.pumpAndSettle();
    expect(find.text('自动记账断开了'), findsOneWidget);
    expect(find.text('正在自动记账'), findsNothing);
    await tester.tap(find.text('去设置'));
    expect(platform.openedListenerSettings, 2);
  });

  testWidgets('安卓 13 起安装包装的会被锁：去过一趟回来还没开，才说怎么解锁；开了就不说了', (tester) async {
    final platform = FakeCapturePlatform(permission: NotificationPermission.granted);
    await pumpPage(tester, await boot(platform: platform, store: store));
    expect(find.text('开关打不开？'), findsNothing, reason: '还没去试过');

    await tester.tap(find.text('去开启'));
    await tester.pumpAndSettle();
    expect(find.textContaining('最下面的「高级设置」里点「允许受限制的设置」'), findsOneWidget, reason: '小米把它挪到了这儿');
    await tester.tap(find.text('应用信息'));
    expect(platform.openedAppDetails, 1);

    platform.listener = ListenerState.on;
    await tester.drag(find.text('开关打不开？'), const Offset(0, 400));
    await tester.pumpAndSettle();
    expect(find.text('正在自动记账'), findsOneWidget);
    expect(find.text('开关打不开？'), findsNothing);
  });

  testWidgets('别的手机上，解锁在应用信息右上角', (tester) async {
    final platform = FakeCapturePlatform(
      permission: NotificationPermission.granted,
      device: const DeviceInfo(manufacturer: 'Google', brand: 'google', sdkInt: 35),
    );
    await pumpPage(tester, await boot(platform: platform, store: store));
    await tester.tap(find.text('去开启'));
    await tester.pumpAndSettle();
    expect(find.textContaining('右上角 ⋮ 里点「允许受限制的设置」'), findsOneWidget);
  });

  testWidgets('安卓 12 没有这道锁：不说', (tester) async {
    final platform = FakeCapturePlatform(
      permission: NotificationPermission.granted,
      device: const DeviceInfo(manufacturer: 'Google', brand: 'google', sdkInt: 32),
    );
    await pumpPage(tester, await boot(platform: platform, store: store));
    await tester.tap(find.text('去开启'));
    await tester.pumpAndSettle();
    expect(find.text('开关打不开？'), findsNothing);
  });

  testWidgets('「我的」里那一行：没开写「没开」，停了写「停了」，会停的写「自启动没开」；开着、或者这台设备不支持都不写', (tester) async {
    Finder note(String text) => find.descendant(
      of: rowOf('settings-entry-/settings/capture'),
      matching: find.text(text),
    );
    Future<void> open(CapturePlatform platform) async {
      await tester.pumpWidget(const SizedBox());
      await pumpPage(tester, await boot(platform: platform, store: store), page: const SettingsPage());
    }

    await open(FakeCapturePlatform());
    expect(note('没开'), findsOneWidget);
    for (final state in [ListenerState.stopped, ListenerState.disconnected]) {
      await open(FakeCapturePlatform(listener: state));
      expect(note('停了'), findsOneWidget);
    }
    await open(FakeCapturePlatform(listener: ListenerState.fragile));
    expect(note('自启动没开'), findsOneWidget);
    await open(FakeCapturePlatform(listener: ListenerState.on));
    expect(note('没开'), findsNothing);
    expect(note('停了'), findsNothing);
    expect(note('自启动没开'), findsNothing);
    await open(const UnsupportedCapturePlatform());
    expect(rowOf('settings-entry-/settings/capture'), findsOneWidget);
    expect(note('没开'), findsNothing);

    // iPhone 上看快捷指令连上了没有。
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    await open(const UnsupportedCapturePlatform());
    expect(note('没开'), findsOneWidget);
    debugDefaultTargetPlatformOverride = null;
  });

  testWidgets('一切正常只剩一行「正在自动记账」；看哪些应用用名字说', (tester) async {
    final platform = FakeCapturePlatform(
      listener: ListenerState.on,
      permission: NotificationPermission.granted,
      device: const DeviceInfo(manufacturer: 'Google', brand: 'google', sdkInt: 35, debug: false),
    );
    await pumpPage(tester, await boot(platform: platform, store: store));

    expect(find.byIcon(Icons.check_circle), findsOneWidget);
    expect(find.text('正在自动记账'), findsOneWidget);
    expect(find.text('去开启'), findsNothing);
    expect(find.text('通知权限没开'), findsNothing);
    expect(find.text('只看支付宝、微信的通知'), findsOneWidget);
    expect(find.text('打开「自启动」'), findsNothing, reason: '不是小米');
  });

  testWidgets('开了监听却一个应用都没选：等于没开，直接给「去选」', (tester) async {
    final platform = FakeCapturePlatform(
      listener: ListenerState.on,
      permission: NotificationPermission.granted,
      allowed: const [],
    );
    await pumpPage(tester, await boot(platform: platform, store: store));

    expect(find.text('正在自动记账'), findsNothing);
    expect(find.text('还没选应用'), findsOneWidget);
    await tester.tap(find.text('去选'));
    await tester.pumpAndSettle();
    expect(find.text('已选 0'), findsOneWidget);
  });

  testWidgets('下拉重新查一遍：在系统里开好了，这里跟着变', (tester) async {
    final platform = FakeCapturePlatform(permission: NotificationPermission.granted);
    await pumpPage(tester, await boot(platform: platform, store: store));
    expect(find.text('自动记账还没开'), findsOneWidget);

    platform.listener = ListenerState.on;
    await tester.drag(find.text('自动记账还没开'), const Offset(0, 400));
    await tester.pumpAndSettle();
    expect(find.text('正在自动记账'), findsOneWidget);
  });

  testWidgets('参数默认折着，摘要就是现在的设置；规则是其中一行', (tester) async {
    await pumpPage(tester, await boot(platform: FakeCapturePlatform(), store: store));

    expect(find.byType(Slider), findsNothing);
    expect(find.text('通知正文'), findsNothing);
    expect(find.text('可信度 75% 以上直接入账，AI 归类：关闭'), findsOneWidget);
    expect(rowOf('capture-rules'), findsOneWidget);

    await openAdvanced(tester);
    expect(find.byType(Slider), findsOneWidget);
    expect(find.text('通知正文'), findsOneWidget);
  });

  testWidgets('阈值滑条取自家庭设置，松手后 PATCH /settings', (tester) async {
    final seen = <http.Request>[];
    await pumpPage(
      tester,
      await boot(platform: FakeCapturePlatform(), store: store, client: api(seen: seen, threshold: 0.8)),
    );
    await openAdvanced(tester);

    final slider = tester.widget<Slider>(find.byType(Slider));
    expect(slider.value, closeTo(0.8, 1e-9));
    expect(find.text('80%'), findsOneWidget);
    expect(slider.onChanged, isNotNull, reason: '管理员可以改');

    slider.onChangeEnd!(0.6);
    for (var i = 0; i < 5; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }
    final patch = seen.lastWhere((r) => r.method == 'PATCH');
    expect(patch.url.path, '/api/v1/settings');
    expect(jsonDecode(patch.body), {'capture': {'autoConfirmThreshold': 0.6}});
  });

  testWidgets('非管理员看得到但改不了', (tester) async {
    await pumpPage(tester, await boot(platform: FakeCapturePlatform(), store: store, role: 'member'));
    await openAdvanced(tester);
    expect(tester.widget<Slider>(find.byType(Slider)).onChanged, isNull);
    expect(find.text('只有管理员能改识别设置。'), findsOneWidget);
    expect(triggerOf(tester).onChanged, isNull);
  });

  testWidgets('AI 归类关着：没有自动入账开关和渠道，也不催着去加', (tester) async {
    await pumpPage(tester, await boot(platform: FakeCapturePlatform(), store: store));
    expect(rowOf('capture-no-ai'), findsNothing);
    await openAdvanced(tester);
    expect(triggerOf(tester).value, 'off');
    expect(find.text('AI 结果可以自动入账'), findsNothing);
    expect(find.text('用哪个 AI 渠道'), findsNothing);
  });

  testWidgets('选「自动」→ PATCH aiTrigger，出现自动入账开关；一个渠道都没有就引去加', (tester) async {
    final seen = <http.Request>[];
    await pumpPage(
      tester,
      await boot(platform: FakeCapturePlatform(), store: store, client: api(seen: seen)),
    );
    await openAdvanced(tester);

    triggerOf(tester).onChanged!('auto');
    await tester.pumpAndSettle();

    final patch = seen.lastWhere((r) => r.method == 'PATCH');
    expect(jsonDecode(patch.body), {'capture': {'aiTrigger': 'auto'}});
    expect(find.text('AI 结果可以自动入账'), findsOneWidget);
    expect(find.text('用哪个 AI 渠道'), findsOneWidget);
    expect(find.text('先配一个 AI 渠道'), findsOneWidget);

    final autoConfirm = tester.widget<SwitchListTile>(
      find.widgetWithText(SwitchListTile, 'AI 结果可以自动入账'),
    );
    expect(autoConfirm.value, isFalse);
    autoConfirm.onChanged!(true);
    await tester.pumpAndSettle();
    final second = seen.lastWhere((r) => r.method == 'PATCH');
    expect(jsonDecode(second.body), {'capture': {'aiAutoConfirm': true}});
  });

  testWidgets('渠道只有一个能用时没得选，不占一行；两个才给选', (tester) async {
    Map<String, dynamic> provider(String id, {bool enabled = true}) => {
      'id': id, 'name': '渠道 $id', 'kind': 'openai', 'baseUrl': 'https://ai.dev', 'model': 'm',
      'isDefault': id == 'p1', 'enabled': enabled,
    };
    Future<void> pumpWith(List<Map<String, dynamic>> providers) async {
      await pumpPage(
        tester,
        await boot(
          platform: FakeCapturePlatform(),
          store: store,
          client: api(aiTrigger: 'auto', providers: providers),
        ),
      );
      await openAdvanced(tester);
    }

    await pumpWith([provider('p1'), provider('p2', enabled: false)]);
    expect(find.text('AI 结果可以自动入账'), findsOneWidget);
    expect(find.text('用哪个 AI 渠道'), findsNothing);

    await tester.pumpWidget(const SizedBox());
    await pumpWith([provider('p1'), provider('p2')]);
    expect(find.text('用哪个 AI 渠道'), findsOneWidget);
    expect(find.text('渠道 p1'), findsOneWidget);
  });

  testWidgets('归类要问 AI、却一个渠道都没有：页面上说一声；配了就不说，不是管理员的加不了也不说', (tester) async {
    const provider = {'id': 'p1', 'name': '渠道', 'kind': 'openai', 'baseUrl': 'https://ai.dev', 'model': 'm', 'enabled': true};
    for (final (providers, role, shown) in [
      (const <Map<String, dynamic>>[], 'admin', true),
      (const [provider], 'admin', false),
      (const <Map<String, dynamic>>[], 'member', false),
    ]) {
      await tester.pumpWidget(const SizedBox());
      await pumpPage(
        tester,
        await boot(platform: FakeCapturePlatform(), store: store, client: api(aiTrigger: 'auto', providers: providers), role: role),
      );
      expect(rowOf('capture-no-ai'), shown ? findsOneWidget : findsNothing, reason: '${providers.length} 个渠道，$role');
    }
  });

  testWidgets('试一条：真去问 AI，写明类别是谁定的；不记账', (tester) async {
    final seen = <http.Request>[];
    await pumpPage(
      tester,
      await boot(platform: FakeCapturePlatform(), store: store, client: api(seen: seen, aiTrigger: 'auto', aiSays: 'c2')),
    );
    await openAdvanced(tester);
    await tester.enterText(find.widgetWithText(TextField, '通知正文'), '你有一笔23.00元的支出');
    await tester.tap(find.text('看看会怎么记'));
    await tester.pumpAndSettle();

    expect(find.text('支付宝 −¥23.00 · 交通 → 家庭公共'), findsOneWidget);
    expect(find.text('AI 分析'), findsOneWidget);
    expect(find.text('渠道'), findsNothing);
    final asked = seen.where((r) => r.method == 'POST').toList();
    expect(asked.map((r) => r.url.path), ['/api/v1/ai/classify']);
    expect((jsonDecode(asked.single.body) as Map)['type'], 'expense');
  });

  testWidgets('最近识别情况：有样本才显示，样本不够写「样本还不够」', (tester) async {
    await store.saveModel(kAccuracyModelKey, {
      'nb': [for (var i = 0; i < 25; i++) i >= 5], // 5 次未命中 + 20 次命中 = 80%
      'ai': List<bool>.filled(5, true),
    });
    await pumpPage(tester, await boot(platform: FakeCapturePlatform(), store: store));
    await openAdvanced(tester);
    expect(find.text('最近识别情况'), findsOneWidget);
    expect(find.textContaining('80% 准'), findsOneWidget); // 20/25
    expect(find.textContaining('样本还不够（5/20）'), findsOneWidget); // ai 只有 5 条
    expect(find.text('本地规则'), findsNothing); // rule 桶一条没有，不显示这一行
  });

  testWidgets('没有任何识别记录时不显示「最近识别情况」', (tester) async {
    await pumpPage(tester, await boot(platform: FakeCapturePlatform(), store: store));
    await openAdvanced(tester);
    expect(find.text('最近识别情况'), findsNothing);
  });

  testWidgets('最近捕获：显示日志与结论芯片；空态有说明', (tester) async {
    await store.appendLog(
      CaptureLogEntry(
        at: DateTime.now(),
        package: 'com.eg.android.AlipayGphone',
        title: '支付宝 −¥35.00 · 餐饮 → 家庭公共',
        body: '92% 可信 · 美团',
        decision: 'recorded',
        captureId: 'cap-1',
        transactionId: 't1',
      ),
    );
    await pumpPage(tester, await boot(platform: FakeCapturePlatform(), store: store));
    expect(find.text('支付宝 −¥35.00 · 餐饮 → 家庭公共'), findsOneWidget);
    expect(find.text('已入账'), findsOneWidget);
    expect(find.text('还没有捕获记录'), findsNothing);
  });

  testWidgets('试一条通知：粘贴正文 → 说出金额、商户与结论', (tester) async {
    await pumpPage(tester, await boot(platform: FakeCapturePlatform(), store: store));
    await openAdvanced(tester);

    await tester.enterText(find.widgetWithText(TextField, '通知正文'), '你有一笔35.00元的支出，来自美团');
    await tester.tap(find.text('看看会怎么记'));
    for (var i = 0; i < 10; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }

    expect(find.text('¥35.00'), findsOneWidget);
    expect(find.text('美团'), findsOneWidget);
    expect(find.textContaining('支付宝 −¥35.00'), findsOneWidget);
    expect(find.text('餐饮'), findsWidgets);
  });

  group('网页、iPhone：由快捷指令送过来', () {
    final now = DateTime.now().toUtc();
    Map<String, dynamic> box({DateTime? usedAt, List<Map<String, dynamic>> items = const []}) =>
        {'token': 'tok-1', 'usedAt': usedAt?.toIso8601String(), 'items': items};
    Map<String, dynamic> got(String app, String decision, String title, [String? tx]) => {
      'id': title, 'receivedAt': now.toIso8601String(), 'app': app, 'decision': decision, 'title': title, 'transactionId': tx, //
    };
    Future<void> open(WidgetTester tester, MockClient client, {String baseUrl = 'https://x.dev'}) async => pumpPage(
      tester,
      await boot(platform: const UnsupportedCapturePlatform(), store: store, client: client, baseUrl: baseUrl),
    );

    testWidgets('没连上：给地址，步骤摊着；复制的就是要粘贴的那一串', (tester) async {
      final copied = <Object?>[];
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
        if (call.method == 'Clipboard.setData') copied.add((call.arguments as Map)['text']);
        return null;
      });
      await open(tester, api());
      expect(find.text('iPhone 还没连上'), findsOneWidget);
      expect(find.text('https://x.dev/api/v1/inbox/tok-1'), findsOneWidget);
      expect(find.textContaining('家里的地址'), findsNothing);
      expect(find.textContaining('我收到通知时'), findsWidgets);
      await tester.tap(find.text('复制'));
      await tester.pump();
      expect(copied, ['https://x.dev/api/v1/inbox/tok-1']);

      // 安卓那边的东西一样都没有；规则、「高级」照样有。
      expect(find.text('安卓手机不用照上面设'), findsOneWidget);
      expect(find.textContaining('通知使用权'), findsNothing);
      expect(rowOf('capture-apps'), findsNothing);
      expect(rowOf('capture-rules'), findsOneWidget);
      expect(find.text('最近收到'), findsNothing);
      await openAdvanced(tester);
      expect(find.byType(Slider), findsOneWidget);
    });

    testWidgets('手机上一运行，开着的这一页自己变成「连上了」；来了第一条就不再问了', (tester) async {
      final seen = <http.Request>[];
      var now_ = box();
      await open(tester, api(seen: seen, inbox: (_) => jsonOk(now_)));
      Future<void> wait() async {
        await tester.pump(const Duration(seconds: 5));
        await tester.pump();
        await tester.pump();
      }

      now_ = box(usedAt: now);
      await wait();
      expect(find.text('连上了'), findsOneWidget);
      now_ = box(usedAt: now, items: [got('com.tencent.mm', 'recorded', '微信 −¥35.00 · 餐饮 → 家庭公共', 't1')]);
      await wait();
      expect(find.text('iPhone 正在自动记账'), findsOneWidget);
      final asked = seen.where((r) => r.url.path.endsWith('/inbox')).length;
      await wait();
      expect(seen.where((r) => r.url.path.endsWith('/inbox')).length, asked);
    });

    testWidgets('连上了：步骤收着，最近收到的每条写着记成了什么', (tester) async {
      await open(tester, api(inbox: (_) => jsonOk(box(usedAt: now, items: [
        got('com.android.mms', 'duplicate', '银行短信 −¥35.00 · 同一笔', 't1'),
        got('光大银行', 'pending', '光大银行 −¥12.00 · 未分类 → 家庭公共', 't2'),
        got('com.tencent.mm', 'ignored', '不是付款通知'),
        got('ios.notification', 'error', '还没有板块'),
      ]))));
      expect(find.textContaining('「快捷指令 › 自动化」'), findsNothing);
      expect(find.text('最近收到'), findsOneWidget);
      for (final (title, chip, app, opens) in [
        ('银行短信 −¥35.00 · 同一笔', '重复', '短信', true),
        ('光大银行 −¥12.00 · 未分类 → 家庭公共', '待确认', '光大银行', true),
        ('不是付款通知', '已忽略', '微信', false),
        ('还没有板块', '出错', '通知', false),
      ]) {
        final row = find.ancestor(of: find.text(title), matching: find.byType(ListTile));
        expect(find.descendant(of: row, matching: find.text(chip)), findsOneWidget, reason: title);
        expect(find.descendant(of: row, matching: find.textContaining(' · $app')), findsOneWidget, reason: title);
        expect(tester.widget<ListTile>(row).onTap != null, opens, reason: title);
      }
    });

    testWidgets('一个礼拜没动静：说一声去哪看', (tester) async {
      await open(tester, api(inbox: (_) => jsonOk(box(usedAt: now.subtract(const Duration(days: 8))))));
      expect(find.text('一个礼拜没动静了'), findsOneWidget);
    });

    testWidgets('家里的地址出了门送不到：写明；组网的地址不说', (tester) async {
      for (final (host, warns) in [('192.168.1.8', true), ('nas.lan', true), ('100.80.1.2', false)]) {
        await tester.pumpWidget(const SizedBox());
        await open(tester, api(), baseUrl: 'http://$host:48090');
        expect(find.textContaining('家里的地址'), warns ? findsOneWidget : findsNothing, reason: host);
      }
    });

    testWidgets('换地址先问一声；换好了显示新的', (tester) async {
      var token = 'tok-1';
      await open(tester, api(inbox: (request) {
        if (request.method == 'POST') token = 'tok-2';
        return jsonOk({...box(), 'token': token});
      }));
      Future<void> rotate(String answer) async {
        await tester.tap(find.text('换一个收件地址'));
        await tester.pumpAndSettle();
        await tester.tap(find.text(answer));
        await tester.pumpAndSettle();
      }

      await rotate('取消');
      expect(find.textContaining('tok-1'), findsOneWidget);
      await rotate('换一个');
      expect(find.textContaining('tok-2'), findsOneWidget);
      expect(find.textContaining('tok-1'), findsNothing);
    });

    testWidgets('服务器还是旧版：说要升级，规则和「高级」照样能用', (tester) async {
      await open(tester, api(inbox: (_) => http.Response(jsonEncode({'error': {'code': 'not_found', 'message': '资源不存在'}}), 404,
          headers: {'content-type': 'application/json; charset=utf-8'})));
      expect(find.textContaining('服务器还是旧版'), findsOneWidget);
      expect(rowOf('capture-rules'), findsOneWidget);
    });
  });

  group('iOS 剪贴板导入', () {
    // 平台覆盖必须在测试体结束前复原（binding 会在 tearDown 之前检查这些全局量）。
    testWidgets('剪贴板是空的 → 提示，不出结果面板', (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      final share = FakeShareImport(null);
      await pumpPage(
        tester,
        await boot(platform: const UnsupportedCapturePlatform(), store: store, shareImport: share),
      );
      expect(find.text('iPhone 还没连上'), findsOneWidget);
      expect(find.text('安卓手机不用照上面设'), findsNothing);
      expect(find.text('从剪贴板导入'), findsOneWidget);
      expect(find.textContaining('docs/ios.md'), findsOneWidget);

      await tester.tap(find.text('从剪贴板导入'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(share.calls, 1);
      expect(find.text('剪贴板是空的'), findsOneWidget);
      expect(find.text('打开'), findsNothing);
      debugDefaultTargetPlatformOverride = null;
    });

    testWidgets('导入成功 → 显示结论与标题，有流水 id 就给「打开」', (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      await store.saveCapture(
        CaptureRecord(
          captureId: 'cap-1',
          decision: CaptureDecision.recorded,
          draft: CaptureDraft(
            clientId: 'cap-1',
            type: 'expense',
            amountCents: 3500,
            occurredAt: DateTime(2026, 9, 12, 12, 30),
            memberId: 'm1',
            merchant: '美团',
            status: 'confirmed',
            confidence: 0.92,
            rawText: '你有一笔35.00元的支出，来自美团',
            sourceApp: 'ios.clipboard',
            captureId: 'cap-1',
          ),
          learnText: '美团',
          features: const CaptureFeatures(hour: 12, weekday: 5),
          createdAt: DateTime(2026, 9, 12, 12, 30),
          transactionId: 't1',
          synced: true,
        ),
      );
      final share = FakeShareImport(
        const CaptureOutcome(
          decision: CaptureDecision.recorded,
          title: '剪贴板 −¥35.00 · 餐饮 → 家庭公共',
          body: '92% 可信 · 美团 · 点击修改',
          captureId: 'cap-1',
        ),
      );
      await pumpPage(
        tester,
        await boot(platform: const UnsupportedCapturePlatform(), store: store, shareImport: share),
      );
      await tester.tap(find.text('从剪贴板导入'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.text('剪贴板 −¥35.00 · 餐饮 → 家庭公共'), findsOneWidget);
      expect(find.text('92% 可信 · 美团 · 点击修改'), findsOneWidget);
      expect(find.text('已入账'), findsOneWidget);
      expect(find.widgetWithText(FilledButton, '打开'), findsOneWidget);
      debugDefaultTargetPlatformOverride = null;
    });
  });
}
