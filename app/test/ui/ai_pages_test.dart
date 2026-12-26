import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:famledger/app/providers.dart';
import 'package:famledger/app/theme.dart';
import 'package:famledger/core/dates.dart';
import 'package:famledger/data/api/api_client.dart';
import 'package:famledger/data/local/local_store.dart';
import 'package:famledger/data/local/secure_store.dart';
import 'package:famledger/data/models/models.dart';
import 'package:famledger/data/repos/ai_repo.dart';
import 'package:famledger/data/repos/backup_repo.dart';
import 'package:famledger/data/repos/session_repo.dart';
import 'package:famledger/ui/ai/ai_controls.dart';
import 'package:famledger/ui/ai/ai_report_page.dart';
import 'package:famledger/ui/ai/ai_chat_page.dart';
import 'package:famledger/ui/ai/simple_markdown.dart';
import 'package:famledger/ui/import/import_providers.dart';
import 'package:famledger/ui/settings/ai_provider_form.dart';
import 'package:famledger/ui/settings/ai_providers_page.dart';
import 'package:famledger/ui/settings/backup_page.dart';
import 'package:famledger/ui/widgets/widgets.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

/// 配好了一个渠道：问 AI、月报能用的前提。
const oneChannel = [
  AiProvider(
    id: 'p1',
    name: '硅基流动',
    baseUrl: 'https://api.siliconflow.cn/v1',
    model: 'deepseek-ai/DeepSeek-V3',
    isDefault: true,
    hasKey: true,
  ),
];

/// 假的 AI 仓库：对话走测试自己控制的流，渠道/预设给固定几条。
class FakeAiRepo extends AiRepo {
  FakeAiRepo({
    this.chatStream,
    this.providerList = const [],
    this.presetList = const [],
    this.testResult,
    this.reportStream,
    this.reportList = const [],
    this.visionResult,
  }) : super(
         ApiClient(
           baseUrl: 'https://x.dev',
           inner: MockClient((_) async => http.Response('{}', 200)),
         ),
       );

  final Stream<String>? chatStream;
  final List<AiProvider> providerList;
  final List<AiPreset> presetList;
  final AiProviderTest? testResult;
  final Stream<String>? reportStream;

  /// 服务端存着的月报；写完一份之后测试自己换掉它。
  List<AiReport> reportList;

  /// 看图探测回什么；带着 provider 时，之后的渠道列表换成它（像服务端写进了 extra.vision）。
  final AiVisionTest? visionResult;
  late List<AiProvider> _providers = [...providerList];
  final List<String> visionTested = [];

  List<AiChatMessage> lastMessages = const [];
  String? lastMonth;
  String? lastReportMonth;

  @override
  Stream<String> chat(
    List<AiChatMessage> messages, {
    String? providerId,
    String? month,
  }) {
    lastMessages = messages;
    lastMonth = month;
    return chatStream ?? const Stream<String>.empty();
  }

  @override
  Stream<String> report(String month, {String? providerId}) {
    lastReportMonth = month;
    return reportStream ?? const Stream<String>.empty();
  }

  @override
  Future<List<AiReport>> reports({String? month}) async => reportList;

  @override
  Future<List<AiProvider>> providers() async => _providers;

  @override
  Future<AiVisionTest> testVision(String id) async {
    visionTested.add(id);
    final result = visionResult ?? const AiVisionTest();
    final updated = result.provider;
    if (updated != null) _providers = [for (final p in _providers) p.id == updated.id ? updated : p];
    return result;
  }

  @override
  Future<List<AiPreset>> presets() async => presetList;

  @override
  Future<AiProviderTest> test(String id) async =>
      testResult ?? const AiProviderTest(ok: true);
}

Widget wrap(Widget child, {List<Override> overrides = const []}) => ProviderScope(
  overrides: overrides,
  child: MaterialApp(theme: buildTheme(Brightness.light), home: child),
);

/// 假的备份仓库：不碰网络，只回固定的配置/列表/状态。
class FakeBackupRepo extends BackupRepo {
  FakeBackupRepo({
    required this.config_,
    this.items = const [],
    this.status_,
    this.configAfterRestore,
  }) : super(
        ApiClient(
          baseUrl: 'https://x.dev',
          inner: MockClient((_) async => http.Response('{}', 200)),
        ),
      );

  final BackupConfig config_;
  final List<BackupItem> items;
  final BackupStatus? status_;

  /// 恢复之后服务端那边的配置（配置本身也住在被换掉的那个库里）。
  final BackupConfig? configAfterRestore;

  String? restored;

  /// 「导入全部数据」传上来的字节。
  List<int>? imported;

  @override
  Future<void> importAll(List<int> bytes) async => imported = bytes;

  /// 最近一次「测试连接」收到的表单值。
  Map<String, String>? tested;

  /// 每次「保存」收到的表单值。
  final List<Map<String, Object?>> saves = [];
  BackupConfig? _saved;

  /// 「备份」跑了几次；[runFails] 给了就照它失败，[recordsFailure] = 服务器有没有把失败记进状态。
  int runs = 0;
  ApiException? runFails;

  /// 「网盘上的备份」拉不下来时的原因。
  ApiException? listFails;
  bool recordsFailure = true;
  BackupStatus? _afterRun;

  @override
  Future<BackupConfig> saveConfig({
    required String url,
    required String username,
    required String password,
    required String remoteDir,
    required bool scheduleEnabled,
    required int hour,
    required int keep,
    required bool encryptionEnabled,
    required String passphrase,
  }) async {
    saves.add({
      'url': url,
      'username': username,
      'password': password,
      'remoteDir': remoteDir,
      'scheduleEnabled': scheduleEnabled,
      'hour': hour,
      'keep': keep,
      'encryptionEnabled': encryptionEnabled,
      'passphrase': passphrase,
    });
    return _saved = BackupConfig(
      webdav: WebdavConfig(
        url: url,
        username: username,
        remoteDir: remoteDir,
        hasPassword: password.isNotEmpty || (_saved ?? config_).webdav.hasPassword,
      ),
      schedule: BackupSchedule(enabled: scheduleEnabled, hour: hour, keep: keep),
      encryption: BackupEncryption(enabled: encryptionEnabled, hasPassphrase: encryptionEnabled),
    );
  }

  @override
  Future<BackupRunResult> run() async {
    runs++;
    final failure = runFails;
    if (failure != null) {
      if (recordsFailure) {
        final run = BackupRun(id: 'r$runs', ok: false, finishedAt: DateTime.now(), message: '手动备份失败：${failure.message}');
        _afterRun = BackupStatus(lastRun: run, history: [run, ...?status_?.history]);
      }
      throw failure;
    }
    final run = BackupRun(id: 'r$runs', ok: true, finishedAt: DateTime.now(), bytes: 2048, message: '手动备份成功');
    _afterRun = BackupStatus(lastRun: run, history: [run]);
    return const BackupRunResult(name: 'famledger-now.db.gz', bytes: 2048, tookMs: 1200);
  }

  @override
  Future<BackupTestResult> test({
    required String url,
    required String username,
    required String password,
    required String remoteDir,
  }) async {
    tested = {'url': url, 'username': username, 'password': password, 'remoteDir': remoteDir};
    return const BackupTestResult(ok: true, message: '连接成功：/famledger 下已有 0 个备份');
  }

  @override
  Future<BackupConfig> config() async =>
      restored == null ? (_saved ?? config_) : (configAfterRestore ?? config_);

  @override
  Future<List<BackupItem>> list() async => listFails == null ? items : throw listFails!;

  @override
  Future<BackupStatus> status() async => _afterRun ?? status_ ?? const BackupStatus();

  @override
  Future<BackupRestoreResult> restore(String name) async {
    restored = name;
    return BackupRestoreResult(
      ok: true,
      restoredFrom: name,
      preRestoreCopy: 'pre-restore-20260913-101500.db',
    );
  }
}

/// 带一个已登录成员的容器（渠道页与备份页都要看角色）。
Future<ProviderContainer> boot({
  String role = 'admin',
  List<Override> overrides = const [],
}) async {
  final secure = MemorySecureStore();
  secure.data[SessionRepo.baseUrlKey] = 'https://x.dev';
  secure.data[SessionRepo.sessionKey] = jsonEncode({
    'baseUrl': 'https://x.dev',
    'token': 'tok',
    'deviceId': 'dev',
    'me': {'id': 'm1', 'username': 'mama', 'displayName': '妈妈', 'role': role},
  });
  final session = SessionRepo(secure: secure);
  await session.restore();
  return ProviderContainer(
    overrides: [
      localStoreProvider.overrideWithValue(MemoryLocalStore()),
      secureStoreProvider.overrideWithValue(secure),
      sessionRepoProvider.overrideWithValue(session),
      ...overrides,
    ],
  );
}

Future<void> pumpIn(
  WidgetTester tester,
  ProviderContainer container,
  Widget home,
) async {
  addTearDown(container.dispose);
  await tester.pumpWidget(
    UncontrolledProviderScope(
      container: container,
      child: MaterialApp(theme: buildTheme(Brightness.light), home: home),
    ),
  );
}

void main() {
  group('问 AI', () {
    testWidgets('空态说清楚能问什么，并给三个例子', (tester) async {
      final repo = FakeAiRepo(providerList: oneChannel);
      await tester.pumpWidget(
        wrap(const AiChatPage(), overrides: [aiRepoProvider.overrideWithValue(repo)]),
      );
      await tester.pump();

      expect(find.text('问点什么'), findsOneWidget);
      for (final example in AiChatPage.examples) {
        expect(find.text(example), findsOneWidget);
      }
    });

    testWidgets('两段 delta 拼成一条回答，流式时有停止按钮', (tester) async {
      final controller = StreamController<String>();
      addTearDown(() async {
        if (!controller.isClosed) await controller.close();
      });
      final repo = FakeAiRepo(providerList: oneChannel, chatStream: controller.stream);
      await tester.pumpWidget(
        wrap(const AiChatPage(), overrides: [aiRepoProvider.overrideWithValue(repo)]),
      );
      await tester.pump();

      await tester.tap(find.text(AiChatPage.examples.first));
      await tester.pump();

      // 问题以「自己说的」出现，并带上了月份上下文。
      expect(find.text(AiChatPage.examples.first), findsOneWidget);
      expect(repo.lastMessages.single.content, AiChatPage.examples.first);
      expect(repo.lastMonth, isNotNull);

      controller.add('本月支出 3,210 元，');
      await tester.pump();
      expect(find.textContaining('本月支出 3,210 元，'), findsOneWidget);
      expect(find.byTooltip('停止'), findsOneWidget);

      controller.add('比上月少 8%。');
      await controller.close();
      await tester.pump();
      await tester.pump();

      expect(find.text('本月支出 3,210 元，比上月少 8%。'), findsOneWidget);
      expect(find.byTooltip('停止'), findsNothing);
      expect(find.byTooltip('发送'), findsOneWidget);
    });

    testWidgets('回答到一半换上下文月份 → 停在当场，后面的 delta 不再续写', (tester) async {
      final controller = StreamController<String>();
      addTearDown(() async {
        if (!controller.isClosed) await controller.close();
      });
      final repo = FakeAiRepo(providerList: oneChannel, chatStream: controller.stream);
      await tester.pumpWidget(
        wrap(const AiChatPage(), overrides: [aiRepoProvider.overrideWithValue(repo)]),
      );
      await tester.pump();

      await tester.tap(find.text(AiChatPage.examples.first));
      await tester.pump();
      controller.add('这个月主要花在餐饮，');
      await tester.pump();

      final previous = Dates.shiftMonth(Dates.currentMonth(), -1);
      await tester.tap(find.byType(AiMonthChip));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      await tester.tap(find.text(Dates.monthLabel(previous)).last);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));

      controller.add('这段是旧月份的续写');
      await tester.pump();

      expect(find.textContaining('这段是旧月份的续写'), findsNothing);
      expect(find.text('这个月主要花在餐饮，'), findsOneWidget, reason: '已经说出口的留着');
      expect(find.byTooltip('停止'), findsNothing);
    });

    testWidgets('出错时行内说明 + 重试', (tester) async {
      final repo = FakeAiRepo(
        providerList: oneChannel,
        chatStream: Stream<String>.error(
          const ApiException(0, 'ai_error', '渠道余额不足'),
        ),
      );
      await tester.pumpWidget(
        wrap(const AiChatPage(), overrides: [aiRepoProvider.overrideWithValue(repo)]),
      );
      await tester.pump();

      await tester.tap(find.text(AiChatPage.examples.last));
      await tester.pump();
      await tester.pump();

      expect(find.text('渠道余额不足'), findsOneWidget);
      expect(find.text('重试'), findsOneWidget);
    });

    testWidgets('从哪个月进来就问哪个月；只有一个渠道时不摆渠道选择', (tester) async {
      final repo = FakeAiRepo(providerList: oneChannel);
      await tester.pumpWidget(
        wrap(const AiChatPage(month: '2026-09'), overrides: [aiRepoProvider.overrideWithValue(repo)]),
      );
      await tester.pump();
      await tester.pump();

      expect(find.byType(AiProviderChip), findsNothing);
      expect(find.text('它看得到2026年9月的收支、板块余额和预算。'), findsOneWidget);
      await tester.tap(find.text(AiChatPage.examples.first));
      await tester.pump();
      expect(repo.lastMonth, '2026-09');
    });

    testWidgets('「写一份月报」：带着月份过去，直接写', (tester) async {
      final repo = FakeAiRepo(providerList: oneChannel);
      final container = await boot(overrides: [aiRepoProvider.overrideWithValue(repo)]);
      addTearDown(container.dispose);
      final router = GoRouter(
        initialLocation: '/ai/chat',
        routes: [
          GoRoute(path: '/ai/chat', builder: (_, _) => const AiChatPage(month: '2026-09')),
          GoRoute(
            path: '/ai/report',
            builder: (_, state) => Scaffold(
              body: Text('月报 ${state.uri.queryParameters['month']} ${state.extra}'),
            ),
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
      await tester.pumpAndSettle();

      await tester.tap(find.text('写一份2026年9月的月报'));
      await tester.pumpAndSettle();

      expect(find.text('月报 2026-09 ${AiReportPage.write}'), findsOneWidget);
    });

    testWidgets('一个渠道都没有：整页说一句，管理员直接去加；不摆没用的输入框', (tester) async {
      final repo = FakeAiRepo();
      await pumpIn(
        tester,
        await boot(overrides: [aiRepoProvider.overrideWithValue(repo)]),
        const AiChatPage(),
      );
      await tester.pumpAndSettle();

      expect(find.text('还没有 AI 渠道'), findsOneWidget);
      expect(find.text('添加渠道'), findsOneWidget);
      expect(find.byType(TextField), findsNothing);
      expect(find.text(AiChatPage.examples.first), findsNothing);
    });

    testWidgets('一个渠道都没有、又不是管理员：说清楚该找谁，不给按了会被拒的按钮', (tester) async {
      final repo = FakeAiRepo();
      await pumpIn(
        tester,
        await boot(role: 'member', overrides: [aiRepoProvider.overrideWithValue(repo)]),
        const AiChatPage(),
      );
      await tester.pumpAndSettle();

      expect(find.textContaining('让管理员'), findsOneWidget);
      expect(find.text('添加渠道'), findsNothing);
    });
  });

  group('渠道表单', () {
    testWidgets('选预设自动填地址、模型，并给出 cc-trans 的填法提示', (tester) async {
      final repo = FakeAiRepo(
        presetList: const [
          AiPreset(
            key: 'cc-trans',
            name: 'cc-trans（自建反代）',
            kind: 'anthropic',
            baseUrl: 'http://nas:8787',
            model: 'claude-sonnet-4',
          ),
          AiPreset(
            key: 'siliconflow',
            name: '硅基流动',
            baseUrl: 'https://api.siliconflow.cn/v1',
            model: 'deepseek-ai/DeepSeek-V3',
          ),
        ],
      );
      await tester.pumpWidget(
        wrap(
          const Scaffold(body: AiProviderFormSheet()),
          overrides: [aiRepoProvider.overrideWithValue(repo)],
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.byType(DropdownButton<String?>));
      await tester.pumpAndSettle();
      await tester.tap(find.text('cc-trans（自建反代）').last);
      await tester.pumpAndSettle();

      // 弹层里的输入框顺序：名称 / 接口地址 / 密钥 / 模型。
      final baseUrl = tester.widget<TextField>(find.byType(TextField).at(1));
      final model = tester.widget<TextField>(find.byType(TextField).at(3));
      expect(baseUrl.controller?.text, 'http://nas:8787');
      expect(model.controller?.text, 'claude-sonnet-4');
      expect(
        find.text(AiProviderFormSheet.fallbackHints['cc-trans']!),
        findsOneWidget,
      );
    });

    testWidgets('编辑已有渠道时密钥框写明已保存的尾号', (tester) async {
      final repo = FakeAiRepo();
      await tester.pumpWidget(
        wrap(
          const Scaffold(
            body: AiProviderFormSheet(
              provider: AiProvider(
                id: 'p1',
                name: '硅基流动',
                baseUrl: 'https://api.siliconflow.cn/v1',
                model: 'deepseek-ai/DeepSeek-V3',
                hasKey: true,
                keyTail: '3f9a',
              ),
            ),
          ),
          overrides: [aiRepoProvider.overrideWithValue(repo)],
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('已保存 …3f9a，留空表示不修改'), findsOneWidget);
    });

    testWidgets('「高级」：附加请求参数和导入输出上限写进 extra，原来别的键留着；不是 JSON 对象就行内说、不发请求', (tester) async {
      final seen = <http.Request>[];
      final repo = AiRepo(
        ApiClient(
          baseUrl: 'https://x.dev',
          inner: MockClient((req) async {
            seen.add(req);
            final body = req.url.path.endsWith('/ai/presets')
                ? {'items': <Object>[]}
                : {
                    'provider': {'id': 'p1', 'name': '硅基流动'},
                  };
            return http.Response(jsonEncode(body), 200, headers: {'content-type': 'application/json; charset=utf-8'});
          }),
        ),
      );
      tester.view.physicalSize = const Size(800, 2000);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        wrap(
          const Scaffold(
            body: AiProviderFormSheet(
              provider: AiProvider(
                id: 'p1',
                name: '硅基流动',
                baseUrl: 'https://api.siliconflow.cn/v1',
                model: 'Qwen/Qwen3-32B',
                hasKey: true,
                keyTail: '3f9a',
                extra: {
                  'vision': true,
                  'requestExtras': {'temperature': 0.3},
                },
              ),
            ),
          ),
          overrides: [aiRepoProvider.overrideWithValue(repo)],
        ),
      );
      await tester.pumpAndSettle();
      final extras = find.byKey(const ValueKey('ai-provider-extras'));
      expect(extras, findsOneWidget, reason: '有值时「高级」默认展开');
      expect(tester.widget<TextField>(extras).controller!.text, '{"temperature":0.3}');

      await tester.enterText(extras, 'enable_thinking=false');
      await tester.tap(find.text('保存'));
      await tester.pumpAndSettle();
      expect(find.text('附加请求参数要写成 JSON 对象，比如 {"enable_thinking": false}'), findsOneWidget);
      expect(seen.where((r) => r.method == 'PATCH'), isEmpty);

      await tester.enterText(extras, '{"enable_thinking": false}');
      await tester.enterText(find.byKey(const ValueKey('ai-provider-import-max')), '8000');
      await tester.tap(find.text('保存'));
      await tester.pumpAndSettle();
      final patch = seen.lastWhere((r) => r.method == 'PATCH');
      expect(patch.url.path, '/api/v1/ai/providers/p1');
      expect((jsonDecode(patch.body) as Map)['extra'], {
        'vision': true,
        'requestExtras': {'enable_thinking': false},
        'importMaxTokens': 8000,
      });
    });
  });

  group('渠道列表', () {
    testWidgets('默认渠道有标记，测试按钮给出延迟与样例', (tester) async {
      final repo = FakeAiRepo(
        providerList: const [
          AiProvider(
            id: 'p1',
            name: '硅基流动',
            baseUrl: 'https://api.siliconflow.cn/v1',
            model: 'deepseek-ai/DeepSeek-V3',
            isDefault: true,
            hasKey: true,
            keyTail: '3f9a',
          ),
        ],
        testResult: const AiProviderTest(
          ok: true,
          model: 'deepseek-ai/DeepSeek-V3',
          latencyMs: 321,
          sample: '你好，我在。',
        ),
      );
      await pumpIn(
        tester,
        await boot(overrides: [aiRepoProvider.overrideWithValue(repo)]),
        const AiProvidersPage(),
      );
      await tester.pumpAndSettle();

      expect(find.text('硅基流动'), findsOneWidget);
      expect(find.text('默认'), findsOneWidget);
      expect(find.textContaining('密钥 …3f9a'), findsOneWidget);

      await tester.tap(find.text('测试'));
      await tester.pumpAndSettle();

      expect(find.textContaining('321ms'), findsOneWidget);
      expect(find.textContaining('你好，我在。'), findsOneWidget);
    });

    testWidgets('非管理员只看不改：没有开关、没有「测试」，一句话说明为什么', (tester) async {
      final repo = FakeAiRepo(
        providerList: const [
          AiProvider(
            id: 'p1',
            name: '硅基流动',
            model: 'deepseek-ai/DeepSeek-V3',
            isDefault: true,
            hasKey: true,
            keyTail: '3f9a',
          ),
        ],
      );
      await pumpIn(
        tester,
        await boot(
          role: 'member',
          overrides: [aiRepoProvider.overrideWithValue(repo)],
        ),
        const AiProvidersPage(),
      );
      await tester.pumpAndSettle();

      expect(find.text('硅基流动'), findsOneWidget);
      expect(find.text('渠道配置由管理员维护。'), findsOneWidget);
      expect(find.text('已启用'), findsOneWidget);
      // `POST /ai/providers/:id/test` 是 admin-only，普通成员按下去只会拿到 403。
      expect(find.text('测试'), findsNothing);
      expect(find.byType(Switch), findsNothing);
      expect(find.byIcon(Icons.add), findsNothing);
    });
  });

  group('看图探测', () {
    const blind = AiProvider(id: 'p1', name: 'DeepSeek', model: 'deepseek-chat', hasKey: true, isDefault: true);

    testWidgets('测过的渠道名字旁边写「支持看图 / 看不了图」，没测过的不写；普通成员也看得到标记、没有「测看图」', (tester) async {
      final repo = FakeAiRepo(providerList: const [
        AiProvider(id: 'a', name: 'cc-trans', model: 'claude-sonnet-5', hasKey: true, extra: {'vision': true}),
        AiProvider(id: 'b', name: 'DeepSeek', model: 'deepseek-chat', hasKey: true, extra: {'vision': false}),
        AiProvider(id: 'c', name: '硅基流动', model: 'Qwen/Qwen3-32B', hasKey: true),
      ]);
      await pumpIn(tester, await boot(role: 'member', overrides: [aiRepoProvider.overrideWithValue(repo)]), const AiProvidersPage());
      await tester.pumpAndSettle();
      expect(find.text('支持看图'), findsOneWidget);
      expect(find.text('看不了图'), findsOneWidget);
      expect(find.byKey(const ValueKey('ai-vision-tag')), findsNWidgets(2));
      expect(find.text('测看图'), findsNothing);
    });

    testWidgets('管理员点「测看图」→ 测出能看图：写一句结果，名字旁边出现「支持看图」', (tester) async {
      final repo = FakeAiRepo(
        providerList: const [blind],
        visionResult: const AiVisionTest(
          vision: true,
          sample: '红色',
          latencyMs: 210,
          provider: AiProvider(id: 'p1', name: 'DeepSeek', model: 'deepseek-chat', hasKey: true, isDefault: true, extra: {'vision': true}),
        ),
      );
      await pumpIn(tester, await boot(overrides: [aiRepoProvider.overrideWithValue(repo)]), const AiProvidersPage());
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('ai-vision-tag')), findsNothing);
      await tester.tap(find.byKey(const ValueKey('ai-vision-test-p1')));
      await tester.pumpAndSettle();
      expect(repo.visionTested, ['p1']);
      expect(find.text('支持看图 · 210ms'), findsOneWidget, reason: '结果和「测试」的结果放同一个位置，叫法和标签一致');
      expect(find.text('支持看图'), findsOneWidget);
    });

    testWidgets('测出看不了图：结果写原因（正文色，不是报错色），名字旁边变成「看不了图」；再点「测试」，看图的结果让位', (tester) async {
      final repo = FakeAiRepo(
        providerList: const [blind],
        visionResult: const AiVisionTest(
          vision: false,
          sample: '蓝色',
          message: '它说「蓝色」，看起来没看到图',
          provider: AiProvider(id: 'p1', name: 'DeepSeek', model: 'deepseek-chat', hasKey: true, isDefault: true, extra: {'vision': false}),
        ),
      );
      await pumpIn(tester, await boot(overrides: [aiRepoProvider.overrideWithValue(repo)]), const AiProvidersPage());
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('ai-vision-test-p1')));
      await tester.pumpAndSettle();
      final note = tester.widget<Text>(find.byKey(const ValueKey('ai-vision-note-p1')));
      expect(note.data, '看不了图：它说「蓝色」，看起来没看到图');
      final context = tester.element(find.byKey(const ValueKey('ai-vision-note-p1')));
      expect(note.style?.color, Theme.of(context).colorScheme.onSurface);
      expect(find.text('看不了图'), findsOneWidget, reason: '名字旁边的标记');
      await tester.tap(find.text('测试'));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('ai-vision-note-p1')), findsNothing, reason: '一个位置只放最近那次的结果');
      expect(find.textContaining('通了'), findsOneWidget);
    });

    for (final width in [400.0, 800.0, 1400.0]) {
      testWidgets('宽 $width、字号 1.5 倍：两种标记、默认标记和看图结果都不溢出', (tester) async {
        tester.view.physicalSize = Size(width, 900);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);
        tester.platformDispatcher.textScaleFactorTestValue = 1.5;
        addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
        final repo = FakeAiRepo(
          providerList: const [
            AiProvider(id: 'a', name: '家里自建的 cc-trans 反向代理', model: 'claude-sonnet-5', hasKey: true, isDefault: true, extra: {'vision': true}),
            AiProvider(id: 'b', name: 'DeepSeek', model: 'deepseek-chat', hasKey: true, extra: {'vision': false}),
          ],
          visionResult: const AiVisionTest(message: '上游返回 500：fake is unhappy，过一会儿再测一次看看'),
        );
        await pumpIn(tester, await boot(overrides: [aiRepoProvider.overrideWithValue(repo)]), const AiProvidersPage());
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const ValueKey('ai-vision-test-b')));
        await tester.pumpAndSettle();
        expect(find.byKey(const ValueKey('ai-vision-note-b')), findsOneWidget);
        expect(tester.takeException(), isNull);
      });
    }

    testWidgets('判断不了（连不上、没回答）：写原因，标记不变', (tester) async {
      final repo = FakeAiRepo(providerList: const [blind], visionResult: const AiVisionTest(message: '上游返回 500：fake is unhappy'));
      await pumpIn(tester, await boot(overrides: [aiRepoProvider.overrideWithValue(repo)]), const AiProvidersPage());
      await tester.pumpAndSettle();
      await tester.tap(find.text('测看图'));
      await tester.pumpAndSettle();
      expect(find.text('上游返回 500：fake is unhappy'), findsOneWidget);
      expect(find.byKey(const ValueKey('ai-vision-tag')), findsNothing);
    });
  });

  group('AI 月报', () {
    /// 打开月报页，等列表和渠道都回来。
    Future<void> pumpReport(WidgetTester tester, FakeAiRepo repo, {bool writeNow = false, String? month}) async {
      await pumpIn(
        tester,
        await boot(overrides: [aiRepoProvider.overrideWithValue(repo)]),
        AiReportPage(month: month, writeNow: writeNow),
      );
      // 正在写时光标一直闪，pumpAndSettle 等不到头，按帧推。
      for (var i = 0; i < 6; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
    }

    final saved = AiReport(
      id: 'r1',
      month: '2026-09',
      content: '本月支出 3,210 元。',
      createdAt: DateTime(2026, 9, 30, 20, 5),
    );

    testWidgets('打开就是写好的那份，以前写的折在下面', (tester) async {
      await pumpReport(
        tester,
        FakeAiRepo(
          providerList: oneChannel,
          reportList: [
            saved,
            AiReport(id: 'r0', month: '2026-09', content: '头一版。', createdAt: DateTime(2026, 9, 29, 9)),
          ],
        ),
        month: '2026-09',
      );

      expect(find.text('本月支出 3,210 元。'), findsOneWidget);
      expect(find.text('重新写'), findsOneWidget);
      expect(find.text('写一份'), findsNothing);
      expect(find.text('以前写的'), findsOneWidget);
      expect(find.text('头一版。'), findsOneWidget, reason: '折叠着也给一行摘要');
    });

    testWidgets('这个月还没写过：一句话加一个「写一份」', (tester) async {
      final repo = FakeAiRepo(providerList: oneChannel);
      await pumpReport(tester, repo, month: '2026-09');

      expect(find.text('2026年9月还没有月报'), findsOneWidget);
      expect(repo.lastReportMonth, isNull, reason: '光打开不写，写一份要花钱');
      await tester.tap(find.text('写一份'));
      await tester.pump();
      expect(repo.lastReportMonth, '2026-09');
    });

    testWidgets('点「写一份…的月报」进来就开始写；写完换成存下来的那份', (tester) async {
      final controller = StreamController<String>();
      addTearDown(() async {
        if (!controller.isClosed) await controller.close();
      });
      final repo = FakeAiRepo(providerList: oneChannel, reportStream: controller.stream);
      await pumpReport(tester, repo, month: '2026-09', writeNow: true);

      expect(repo.lastReportMonth, '2026-09');
      expect(find.text('正在写…'), findsOneWidget);
      controller.add(saved.content);
      await tester.pump();
      expect(find.textContaining(saved.content), findsOneWidget);

      repo.reportList = [saved];
      await controller.close();
      await tester.pumpAndSettle();

      expect(find.text('${Dates.dateTimeLabel(saved.createdAt!)} 写的'), findsOneWidget);
      expect(find.text(saved.content), findsOneWidget, reason: '不能手里一份、存下来的又一份');
      expect(find.text('以前写的'), findsNothing);
    });

    testWidgets('已经写过了：进来给看那份，不再花一次钱', (tester) async {
      final repo = FakeAiRepo(providerList: oneChannel, reportList: [saved]);
      await pumpReport(tester, repo, month: '2026-09', writeNow: true);

      expect(repo.lastReportMonth, isNull);
      expect(find.text(saved.content), findsOneWidget);
    });

    testWidgets('写到一半断了：写出来的留着，说清楚，只给一个「重试」', (tester) async {
      final controller = StreamController<String>();
      addTearDown(() async {
        if (!controller.isClosed) await controller.close();
      });
      await pumpReport(
        tester,
        FakeAiRepo(providerList: oneChannel, reportStream: controller.stream),
        month: '2026-09',
      );
      await tester.tap(find.text('写一份'));
      await tester.pump();
      controller.add('开头几句');
      await tester.pump();
      controller.addError(const ApiException(0, 'ai_error', '渠道余额不足'));
      await tester.pumpAndSettle();

      expect(find.text('渠道余额不足'), findsOneWidget);
      expect(find.text('开头几句'), findsOneWidget);
      expect(find.text('没写完'), findsOneWidget);
      expect(find.text('重试'), findsOneWidget);
      expect(find.text('重新写'), findsNothing);
    });

    testWidgets('没有渠道：以前写的照样能看，只是写不了新的', (tester) async {
      await pumpReport(tester, FakeAiRepo(reportList: [saved]), month: '2026-09');

      expect(find.text(saved.content), findsOneWidget);
      expect(tester.widget<TextButton>(find.widgetWithText(TextButton, '重新写')).onPressed, isNull);
      expect(find.text('还没有 AI 渠道'), findsNothing);
    });

    testWidgets('没有渠道也没有月报：说该先加渠道', (tester) async {
      await pumpReport(tester, FakeAiRepo(), month: '2026-09');

      expect(find.text('还没有 AI 渠道'), findsOneWidget);
      expect(find.text('写一份'), findsNothing);
    });

    testWidgets('月报的时间按本地时区显示，不是服务端的 UTC', (tester) async {
      final createdAt = DateTime.utc(2026, 9, 30, 20, 5);
      final repo = FakeAiRepo(
        reportList: [
          AiReport(
            id: 'r1',
            month: '2026-09',
            content: '# 九月月报\n\n本月支出 3,210 元。',
            createdAt: createdAt,
          ),
        ],
      );
      await tester.pumpWidget(
        wrap(
          const AiReportPage(),
          overrides: [aiRepoProvider.overrideWithValue(repo)],
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('${Dates.dateTimeLabel(createdAt.toLocal())} 写的'), findsOneWidget);
      if (DateTime.now().timeZoneOffset != Duration.zero) {
        expect(
          find.text('${Dates.dateTimeLabel(createdAt)} 写的'),
          findsNothing,
          reason: '直接读 UTC 的小时会差出一个时区（东八区差 8 小时、还会串到前一天）',
        );
      }
    });

    testWidgets('生成到一半换月份 → 掐掉旧月份的流，迟到的内容不再往下写', (tester) async {
      final controller = StreamController<String>();
      addTearDown(() async {
        if (!controller.isClosed) await controller.close();
      });
      final repo = FakeAiRepo(providerList: oneChannel, reportStream: controller.stream);
      await tester.pumpWidget(
        wrap(
          const AiReportPage(),
          overrides: [aiRepoProvider.overrideWithValue(repo)],
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.text('写一份'));
      await tester.pump();
      controller.add('九月：支出 3,210 元。');
      await tester.pump();
      expect(find.textContaining('九月：支出 3,210 元。'), findsOneWidget);

      final previous = Dates.shiftMonth(Dates.currentMonth(), -1);
      await tester.tap(find.byType(AiMonthChip));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      await tester.tap(find.text(Dates.monthLabel(previous)).last);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));

      controller.add('八月：这段属于上一次请求');
      await tester.pump();

      expect(find.textContaining('九月：支出 3,210 元。'), findsNothing);
      expect(find.textContaining('八月：这段属于上一次请求'), findsNothing);
      expect(find.text('${Dates.monthLabel(previous)}还没有月报'), findsOneWidget);
    });
  });

  group('轻量 Markdown', () {
    testWidgets('标题加粗、列表带记号、行内代码不带反引号', (tester) async {
      await tester.pumpWidget(
        wrap(
          const Scaffold(
            body: SimpleMarkdown(
              '## 九月小结\n\n本月**超支** 320 元。\n\n- 餐饮 1,200 元\n'
              '- 交通 300 元\n\n1. 少点外卖\n\n用 `basicStats` 看细项。',
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('九月小结'), findsOneWidget);
      expect(find.text('本月超支 320 元。'), findsOneWidget);
      expect(find.text('餐饮 1,200 元'), findsOneWidget);
      expect(find.text('·'), findsNWidgets(2));
      expect(find.text('1.'), findsOneWidget);
      expect(find.text('用 basicStats 看细项。'), findsOneWidget);
    });
  });

  group('备份页', () {
    const config = BackupConfig(
      webdav: WebdavConfig(
        url: 'https://dav.jianguoyun.com/dav',
        username: 'mama@example.com',
        hasPassword: true,
        remoteDir: '/famledger',
      ),
      schedule: BackupSchedule(enabled: true, hour: 3, keep: 14),
      encryption: BackupEncryption(enabled: true, hasPassphrase: true),
    );

    /// 昨天夜里备成过一次。
    final fine = BackupStatus(
      lastRun: BackupRun(id: 'b1', ok: true, bytes: 1258291, finishedAt: DateTime(2026, 9, 12, 3)),
      nextRun: DateTime(2026, 9, 13, 3),
      history: [BackupRun(id: 'b1', ok: true, bytes: 1258291, finishedAt: DateTime(2026, 9, 12, 3))],
    );

    Finder field(String label) => find.ancestor(of: find.text(label), matching: find.byType(TextField));

    Future<void> open(WidgetTester tester, FakeBackupRepo repo, {String role = 'admin', Size size = const Size(400, 1600)}) async {
      tester.view.physicalSize = size;
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      await pumpIn(
        tester,
        await boot(role: role, overrides: [backupRepoProvider.overrideWithValue(repo)]),
        const BackupPage(),
      );
      await tester.pumpAndSettle();
    }

    Future<void> openSettings(WidgetTester tester) async {
      await tester.tap(find.text('备份设置'));
      await tester.pumpAndSettle();
    }

    testWidgets('没配过：只问地址、用户名、口令，其余收着；存完当场备第一份', (tester) async {
      final repo = FakeBackupRepo(config_: const BackupConfig());
      await open(tester, repo);

      expect(find.byType(TextField), findsNWidgets(3));
      expect(find.text('每天 03:00 · 保留 14 份 · 不加密'), findsOneWidget);
      expect(find.text('网盘上的备份'), findsNothing);

      // 地址没填就按：说缺什么，不往外发
      await tester.tap(find.text('保存并备份'));
      await tester.pumpAndSettle();
      expect(find.text('先填网盘的 WebDAV 地址。'), findsOneWidget);
      expect(repo.saves, isEmpty);

      await tester.enterText(field('地址'), 'https://dav.jianguoyun.com/dav/');
      await tester.enterText(field('用户名'), 'mama@example.com');
      await tester.enterText(field('口令'), 'app-pass');
      await tester.tap(find.text('保存并备份'));
      await tester.pumpAndSettle();

      expect(repo.saves.single, {
        'url': 'https://dav.jianguoyun.com/dav/',
        'username': 'mama@example.com',
        'password': 'app-pass',
        'remoteDir': '',
        'scheduleEnabled': true,
        'hour': 3,
        'keep': 14,
        'encryptionEnabled': false,
        'passphrase': '',
      });
      expect(repo.runs, 1);
      expect(find.textContaining('上次备份：今天'), findsOneWidget);
      expect(find.text('备份设置'), findsOneWidget);
      expect(find.byType(TextField), findsNothing, reason: '备好了，设置就收起来');
    });

    testWidgets('「每天自动备份」是替人先开着的，关掉就听人的', (tester) async {
      final repo = FakeBackupRepo(config_: const BackupConfig());
      await open(tester, repo);
      await tester.tap(find.text('更多'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('每天自动备份'));
      await tester.pumpAndSettle();
      expect(find.text('时间'), findsNothing, reason: '不自动备份就没有几点');

      await tester.enterText(field('地址'), 'https://nas.example.com/dav');
      await tester.tap(find.text('保存并备份'));
      await tester.pumpAndSettle();
      expect(repo.saves.single['scheduleEnabled'], isFalse);
    });

    testWidgets('第一份就没备成：说清原因，设置摊开着好改；改好再存又备一次', (tester) async {
      const denied = ApiException(502, 'webdav_error', '用户名或口令不对（401）');
      final repo = FakeBackupRepo(config_: const BackupConfig())
        ..runFails = denied
        ..listFails = denied;
      await open(tester, repo);
      await tester.enterText(field('地址'), 'https://nas.example.com/dav');
      await tester.enterText(field('口令'), 'wrong');
      await tester.tap(find.text('保存并备份'));
      await tester.pumpAndSettle();

      expect(find.textContaining('没备份成'), findsOneWidget);
      expect(find.textContaining('用户名或口令不对'), findsOneWidget, reason: '原因只说一遍，列表不再报一次');
      expect(find.text('网盘上的备份'), findsNothing);
      expect(field('口令'), findsOneWidget);
      expect(find.text('保存并备份'), findsOneWidget);

      repo
        ..runFails = null
        ..listFails = null;
      await tester.enterText(field('口令'), 'right');
      await tester.tap(find.text('保存并备份'));
      await tester.pumpAndSettle();
      expect(repo.runs, 2);
      expect(find.textContaining('上次备份：今天'), findsOneWidget);
      expect(find.text('网盘上的备份'), findsOneWidget);
    });

    testWidgets('备份好好的、只是列表拉不下来：在列表那儿说，能重试', (tester) async {
      final repo = FakeBackupRepo(config_: config, status_: fine)
        ..listFails = const ApiException(502, 'webdav_error', '连接 WebDAV 失败：请求超时');
      await open(tester, repo);

      expect(find.text('网盘上的备份'), findsOneWidget);
      expect(find.textContaining('请求超时'), findsOneWidget);

      repo.listFails = null;
      await tester.tap(find.text('重试'));
      await tester.pumpAndSettle();
      expect(find.textContaining('请求超时'), findsNothing);
    });

    testWidgets('配好了：先说备得怎么样，设置收着，只写要紧的几项', (tester) async {
      await open(tester, FakeBackupRepo(config_: config, status_: fine));

      expect(find.text('上次备份：${Dates.dateTimeLabel(DateTime(2026, 9, 12, 3))}'), findsOneWidget);
      expect(find.text('1.2 MB · 下次：${Dates.dateTimeLabel(DateTime(2026, 9, 13, 3))}'), findsOneWidget);
      expect(find.text('dav.jianguoyun.com · 每天 03:00 · 保留 14 份 · 加密'), findsOneWidget);
      expect(find.byType(TextField), findsNothing);

      await openSettings(tester);
      expect(tester.widget<TextField>(field('地址')).controller?.text, 'https://dav.jianguoyun.com/dav');
      expect(find.text('已保存，不填则保持不变'), findsNWidgets(2));
    });

    testWidgets('备成过、这次没成：说原因和上一次成功，设置不自己摊开', (tester) async {
      final failed = BackupRun(id: 'b2', ok: false, finishedAt: DateTime(2026, 9, 13, 3), message: '定时备份失败：网盘空间不够');
      await open(
        tester,
        FakeBackupRepo(
          config_: config,
          status_: BackupStatus(lastRun: failed, nextRun: DateTime(2026, 9, 14, 3), history: [failed, ...fine.history]),
        ),
      );

      expect(find.text('${Dates.dateTimeLabel(DateTime(2026, 9, 13, 3))} 没备份成'), findsOneWidget);
      expect(find.textContaining('网盘空间不够'), findsOneWidget);
      expect(find.textContaining('定时备份失败'), findsNothing);
      expect(find.textContaining('上次成功：${Dates.dateTimeLabel(DateTime(2026, 9, 12, 3))}'), findsOneWidget);
      expect(find.byType(TextField), findsNothing);
    });

    testWidgets('改时间、份数只是保存；改了连到哪儿才当场再备一份', (tester) async {
      final repo = FakeBackupRepo(config_: config, status_: fine);
      await open(tester, repo);
      await openSettings(tester);

      await tester.enterText(field('保留份数'), '30');
      await tester.pumpAndSettle();
      await tester.tap(find.text('保存设置'));
      await tester.pumpAndSettle();
      expect(repo.saves.single['keep'], 30);
      expect(find.text('已保存'), findsOneWidget);
      expect(repo.runs, 0);

      await tester.enterText(field('网盘里的目录'), '/fam');
      await tester.pumpAndSettle();
      await tester.tap(find.text('保存并备份'));
      await tester.pumpAndSettle();
      expect(repo.saves.last['remoteDir'], '/fam');
      expect(repo.runs, 1);
    });

    testWidgets('立即备份没连上：服务器没记到的失败也要说出来', (tester) async {
      final repo = FakeBackupRepo(config_: config, status_: fine)
        ..runFails = const ApiException(0, 'network', '连不上服务器')
        ..recordsFailure = false;
      await open(tester, repo);
      await tester.tap(find.text('立即备份'));
      await tester.pumpAndSettle();
      expect(find.text(describeError(repo.runFails!)), findsOneWidget);
      expect(find.textContaining('上次备份：'), findsOneWidget, reason: '上次备成的还是那一次');
    });

    testWidgets('备份列表按时间说，先列 5 份', (tester) async {
      await open(
        tester,
        FakeBackupRepo(
          config_: config,
          status_: fine,
          items: [
            for (var day = 12; day > 4; day--)
              BackupItem(
                name: 'famledger-202609${day.toString().padLeft(2, '0')}-030000.db.gz.enc',
                bytes: 1258291,
                modifiedAt: DateTime(2026, 9, day, 3),
                encrypted: true,
              ),
          ],
        ),
      );

      expect(find.text(Dates.dateTimeLabel(DateTime(2026, 9, 12, 3))), findsOneWidget);
      expect(find.text('1.2 MB · 已加密'), findsNWidgets(5));
      expect(find.textContaining('famledger-'), findsNothing);
      await tester.tap(find.text('再看 3 份'));
      await tester.pumpAndSettle();
      expect(find.text('恢复'), findsNWidgets(8));
      expect(find.textContaining('再看'), findsNothing);
    });

    testWidgets('测试连接用表单里现在填的值，不用先保存；口令框留空就传空', (tester) async {
      final repo = FakeBackupRepo(config_: config, status_: fine);
      await open(tester, repo);
      await openSettings(tester);

      // 改了地址和目录，不保存直接测
      await tester.enterText(field('地址'), '  https://nas-webdav.example.com/Web/  ');
      await tester.enterText(field('网盘里的目录'), '/fam');
      await tester.tap(find.text('测试连接'));
      await tester.pumpAndSettle();

      expect(repo.tested, {
        'url': 'https://nas-webdav.example.com/Web/',
        'username': 'mama@example.com',
        'password': '',
        'remoteDir': '/fam',
      });
      expect(find.text('连接成功：/famledger 下已有 0 个备份'), findsOneWidget);

      // 这次填了口令就一起带上
      await tester.enterText(field('口令'), 'app-pass');
      await tester.tap(find.text('测试连接'));
      await tester.pumpAndSettle();
      expect(repo.tested?['password'], 'app-pass');
      expect(repo.saves, isEmpty);
    });

    testWidgets('恢复前先说清楚会留一份 pre-restore 副本', (tester) async {
      final repo = FakeBackupRepo(
        config_: config,
        status_: fine,
        items: [BackupItem(name: 'famledger-20260913-030000.db.gz', bytes: 1024, modifiedAt: DateTime(2026, 9, 13, 3))],
      );
      await open(tester, repo);

      await tester.tap(find.text('恢复'));
      await tester.pumpAndSettle();

      expect(find.text('用「${Dates.dateTimeLabel(DateTime(2026, 9, 13, 3))}」这份备份换掉现在的数据？'), findsOneWidget);
      expect(find.textContaining('pre-restore-*.db'), findsOneWidget);
      expect(find.textContaining('famledger-20260913-030000.db.gz'), findsOneWidget);
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();
      expect(repo.restored, isNull);
    });

    testWidgets('恢复成功后表单按恢复出来的那个库重填', (tester) async {
      final repo = FakeBackupRepo(
        config_: config,
        status_: fine,
        items: [
          const BackupItem(name: 'famledger-20260913-030000.db.gz', bytes: 1024),
        ],
        configAfterRestore: const BackupConfig(
          webdav: WebdavConfig(
            url: 'https://dav.other.com/dav',
            username: 'baba@example.com',
            hasPassword: true,
            remoteDir: '/old-famledger',
          ),
          schedule: BackupSchedule(enabled: false, hour: 5, keep: 7),
          encryption: BackupEncryption(),
        ),
      );
      await open(tester, repo);

      await tester.tap(find.text('恢复'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('确认恢复'));
      await tester.pumpAndSettle();

      expect(repo.restored, 'famledger-20260913-030000.db.gz');
      expect(find.textContaining('pre-restore-20260913-101500.db'), findsOneWidget);
      // 备份配置就存在被换掉的那个库里，摘要和表单都得跟着换
      expect(find.text('dav.other.com · 不自动备份 · 保留 7 份 · 不加密'), findsOneWidget);
      await openSettings(tester);
      expect(tester.widget<TextField>(field('地址')).controller?.text, 'https://dav.other.com/dav');
    });

    testWidgets('窄屏大字号不溢出', (tester) async {
      tester.platformDispatcher.textScaleFactorTestValue = 2;
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      final repo = FakeBackupRepo(
        config_: config,
        status_: fine,
        items: [BackupItem(name: 'a.db.gz.enc', bytes: 1024, modifiedAt: DateTime(2026, 9, 13, 3), encrypted: true)],
      );
      await open(tester, repo, size: const Size(320, 3200));
      await openSettings(tester);
      expect(tester.takeException(), isNull);
      expect(find.text('测试连接'), findsOneWidget);
    });

    testWidgets('导入全部数据：说清楚会换掉什么，确认了才传，传完退出登录并说一声', (tester) async {
      final repo = FakeBackupRepo(config_: config, status_: fine);
      final container = await boot(
        overrides: [
          backupRepoProvider.overrideWithValue(repo),
          packageFilePickerProvider.overrideWithValue(
            () async => PickedImportFile(name: 'famledger-all-1.json.gz', bytes: Uint8List.fromList([1, 2, 3])),
          ),
        ],
      );
      tester.view.physicalSize = const Size(400, 1600);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      await pumpIn(tester, container, const BackupPage());
      await tester.pumpAndSettle();
      expect(find.text('导出全部数据'), findsOneWidget);

      await tester.tap(find.text('导入全部数据'));
      await tester.pumpAndSettle();
      expect(find.textContaining('famledger-all-1.json.gz'), findsOneWidget);
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();
      expect(repo.imported, isNull);

      await tester.tap(find.text('导入全部数据'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('确认导入'));
      await tester.pumpAndSettle();
      expect(repo.imported, [1, 2, 3]);
      expect(container.read(sessionProvider), isNull);
      expect(container.read(sessionNoticeProvider), '数据导入好了，用导出那台服务器上的账号密码登录');
    });

    testWidgets('不是管理员就直说「只有管理员能配置备份」', (tester) async {
      await open(tester, FakeBackupRepo(config_: config), role: 'member');

      expect(find.text('只有管理员能配置备份'), findsOneWidget);
      expect(find.text('保存设置'), findsNothing);
    });
  });
}
