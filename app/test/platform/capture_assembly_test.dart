import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:famledger/capture/pipeline.dart';
import 'package:famledger/data/api/api_client.dart';
import 'package:famledger/data/local/local_store.dart';
import 'package:famledger/data/local/secure_store.dart';
import 'package:famledger/data/repos/ledger_repo.dart';
import 'package:famledger/data/repos/session_repo.dart';
import 'package:famledger/data/repos/settings_repo.dart';
import 'package:famledger/platform/capture_runtime.dart';
import 'package:famledger/platform/file_capture_store.dart';
import 'package:flutter_test/flutter_test.dart';

import 'fake_server.dart';

/// 第一次读缓存就炸（模拟坏掉的缓存文件 / 磁盘抽风），之后正常。
class FlakyLocalStore extends MemoryLocalStore {
  int failuresLeft = 1;
  int reads = 0;

  @override
  Future<T?> read<T>(String key) async {
    reads++;
    if (failuresLeft > 0) {
      failuresLeft--;
      throw const FileSystemException('read failed', 'cache/ledger.json');
    }
    return super.read<T>(key);
  }
}

Map<String, Object> notification(String text) => {
  'id': 'key-${text.hashCode}',
  'package': 'com.eg.android.AlipayGphone',
  'title': '支付宝',
  'text': text,
  'bigText': '',
  'postedAt': DateTime(2026, 9, 12, 12, 30).millisecondsSinceEpoch,
};

void main() {
  late Directory dir;
  late FakeServer server;
  late MemorySecureStore secure;

  /// 告诉原生那头要改的通知。
  final told = <Map<String, dynamic>>[];

  void login(String token) {
    secure.data[SessionRepo.baseUrlKey] = 'https://x.dev';
    secure.data[SessionRepo.sessionKey] = jsonEncode({
      'baseUrl': 'https://x.dev',
      'token': token,
      'deviceId': 'dev',
      'me': {'id': 'm1', 'username': 'mama', 'displayName': '妈妈', 'role': 'admin'},
    });
  }

  setUp(() {
    told.clear();
    dir = Directory.systemTemp.createTempSync('fl-capture-assembly-');
    server = FakeServer();
    secure = MemorySecureStore();
    login('tok');
  });

  tearDown(() => dir.deleteSync(recursive: true));

  /// 打开过家账：主数据、设置在手机里存着一份。
  Future<LocalStore> opened() async {
    final cache = MemoryLocalStore();
    final api = ApiClient(baseUrl: 'https://x.dev', token: 'tok', inner: server.client);
    final ledger = LedgerRepo(api: api, store: cache);
    await ledger.sync();
    ledger.dispose();
    await SettingsRepo(api: api, store: cache).fetch();
    return cache;
  }

  /// 服务端不认这个令牌了：什么请求都是 401。
  void expire() {
    for (final path in ['changes', 'settings', 'model', 'merchants']) {
      server.statusOverrides['GET /api/v1/$path'] = 401;
    }
    server.statusOverrides['POST /api/v1/transactions'] = 401;
    server.statusOverrides['POST /api/v1/model/learn'] = 401;
  }

  CaptureRuntime build(LocalStore cache) => CaptureRuntime(
    onUpdated: told.add,
    secure: secure,
    cache: cache,
    store: FileCaptureStore(dir),
    httpClient: server.client,
    autoReplay: false,
    now: () => DateTime(2026, 9, 12, 12, 31),
  );

  test('冷启动时两条通知同时到：都记上，装配与主数据同步只做一遍', () async {
    final runtime = build(MemoryLocalStore());
    final results = await Future.wait([
      runtime.handleNotification(notification('你有一笔35.00元的支出，来自美团')),
      runtime.handleNotification(notification('你有一笔42.00元的支出，来自滴滴出行')),
    ]);
    for (final out in results) {
      expect(out['decision'], anyOf('recorded', 'pending'), reason: '$out');
      expect(out['transactionId'], isNotNull, reason: '$out');
    }
    expect(server.transactions.length, 2);
    expect(server.calls.where((c) => c == 'GET /api/v1/changes').length, 1, reason: '并发调用共用同一次装配');
    expect(server.calls.where((c) => c == 'GET /api/v1/settings').length, 1);
  });

  test('第一次装配失败（读缓存炸了）不留半成品：报错而不是「未登录」，下一条重新装配成功', () async {
    final cache = FlakyLocalStore();
    final runtime = build(cache);

    final first = await runtime.handleNotification(notification('你有一笔35.00元的支出，来自美团'));
    expect(first['decision'], 'error');
    expect(first['title'], '自动记账出错');
    expect(server.calls.where((c) => c.startsWith('POST /api/v1/transactions')), isEmpty);

    final second = await runtime.handleNotification(notification('你有一笔42.00元的支出，来自滴滴出行'));
    expect(second['decision'], anyOf('recorded', 'pending'), reason: '$second');
    expect(second['transactionId'], isNotNull);
    expect(server.transactions.length, 1);
  });

  test('拉模型：版本涨了但内容没变 → 不重写、不算更新；内容变了才算', () async {
    final runtime = build(MemoryLocalStore());
    server.modelVersion = 9;
    final first = await runtime.syncModel();
    expect(first['updated'], isTrue);
    final store = FileCaptureStore(dir);
    final saved = await store.loadModel(kCategoryModelKey);
    expect(saved!['version'], 9);
    final fundStamp = File('${dir.path}/model_fund.json').lastModifiedSync();
    final categoryStamp = File('${dir.path}/model_category.json').lastModifiedSync();

    await Future<void>.delayed(const Duration(milliseconds: 20));
    server.modelVersion = 10; // 只是版本动了
    final second = await runtime.syncModel();
    expect(second['ok'], isTrue);
    expect(second['updated'], isFalse);
    expect((await store.loadModel(kCategoryModelKey))!['version'], 9, reason: '没重写');
    expect(File('${dir.path}/model_fund.json').lastModifiedSync(), fundStamp, reason: '基金模型也没重写');
    expect(File('${dir.path}/model_category.json').lastModifiedSync(), categoryStamp);

    server.categoryClasses = {
      ...server.categoryClasses,
      'c1': {'docs': 1, 'tokens': 2, 'counts': {'美': 1, '美团': 1}},
    };
    server.modelVersion = 11;
    final third = await runtime.syncModel();
    expect(third['updated'], isTrue);
    final latest = await store.loadModel(kCategoryModelKey);
    expect(latest!['version'], 11);
    expect((latest['classes'] as Map).keys, containsAll(['c1', 'c2']));
  });

  test('拉模型：服务端类别模型是空的就跳过，本地种子与版本号都不动', () async {
    final runtime = build(MemoryLocalStore());
    await runtime.handleNotification(notification('你有一笔35.00元的支出，来自美团')); // 先有本地种子
    final store = FileCaptureStore(dir);
    final seed = (await store.loadModel(kCategoryModelKey))!;
    server.categoryClasses = {};
    server.modelVersion = 9;
    final out = await runtime.syncModel();
    expect(out['ok'], isTrue);
    final after = (await store.loadModel(kCategoryModelKey))!;
    expect(after['version'], seed['version']);
    expect(after['totalDocs'], seed['totalDocs']);
  });

  group('登录过期以后付的钱', () {
    const hint = '登录过期了 · 打开家账重新登录，这笔会自动补上';

    test('先记在手机上，说清楚；点了什么也记着；重新登录以后一起补上', () async {
      final cache = await opened();
      final runtime = build(cache);
      expire();

      final first = await runtime.handleNotification(notification('你有一笔35.00元的支出，来自美团'));
      expect(first['decision'], anyOf('recorded', 'pending'));
      expect((first['body'], first['transactionId']), (hint, null));
      expect(first['title'], '支付宝 −¥35.00 · 餐饮 → 家庭公共', reason: '照样归类');
      expect(secure.data.containsKey(SessionRepo.sessionKey), isFalse);

      final asked = server.calls.length;
      final cold = build(cache); // 后来又被系统杀过一回
      final second = await cold.handleNotification(notification('你有一笔42.00元的支出，来自滴滴出行'));
      expect(second['body'], hint);
      final changed = await cold.handleAction({'captureId': second['captureId'], 'action': 'reply', 'text': '旅行'});
      expect(changed['title'], startsWith('已更新：'));
      expect(changed['body'], hint);
      expect(server.calls.length, asked, reason: '没登录就一个请求都不发');
      final store = FileCaptureStore(dir);
      expect((await store.recent()).map((e) => e.body).toSet(), {hint});
      expect((await cold.replayPending())['reason'], 'no_session');

      server.statusOverrides.clear();
      login('tok2');
      final synced = await cold.syncModel();
      expect((synced['replayed'] as Map)['created'], 2);
      expect({for (final t in server.transactions.values) t['merchant']: (t['amountCents'], t['fundId'])}, {
        '美团': (3500, 'f1'),
        '滴滴出行': (4200, 'f3'),
      });
      expect(await store.pendingUploads(), isEmpty);
      expect(await store.pendingLearn(), isEmpty, reason: '改过的那回也学了');
      expect(told.map((n) => n['captureId']), [first['captureId'], second['captureId']]);
      expect(told.first['actions'], ['confirm', 'edit', 'undo']);
      expect(told.last, {
        'decision': 'recorded',
        'title': '已更新：支付宝 −¥42.00 · 交通 → 旅行',
        'body': '100% 可信 · 滴滴出行 · 已记入账本',
        'captureId': second['captureId'],
        'transactionId': 't2',
        'actions': ['edit', 'undo'],
      }, reason: '人改过的那条照他改的说，不再写「自动补上」');
      expect((await store.recent()).map((e) => e.body), isNot(contains(hint)));
    });

    test('那会儿没问到 AI 的：重新登录以后补着问，记好了，还挂着的通知也跟着改', () async {
      server.aiTrigger = 'auto';
      final runtime = build(await opened());
      expire();
      final out = await runtime.handleNotification(notification('你有一笔35.00元的支出，来自老王记'));
      expect((out['decision'], out['body']), ('pending', hint));
      expect(told, isEmpty);

      server.statusOverrides.clear();
      server.aiAnswer = {'categoryId': 'c3', 'fundId': null, 'confidence': 0.95};
      login('tok2');
      await build(await opened()).syncModel(); // 存着的是一份文件，换个进程也接着来
      final tx = server.transactions.values.single;
      expect((tx['categoryId'], tx['status'], tx['memberId']), ('c3', 'confirmed', 'm1'));
      expect(told, hasLength(1));
      expect(told.single, {
        'decision': 'recorded',
        'title': '支付宝 −¥35.00 · 宠物 → 家庭公共',
        'body': '92% 可信 · 老王记 · 点击修改',
        'captureId': out['captureId'],
        'transactionId': 't1',
        'actions': ['confirm', 'edit', 'undo'],
      });
    });

    test('补上才知道和别的是同一笔：还挂着的那条说清楚，不再给按钮', () async {
      final runtime = build(await opened());
      expire();
      final out = await runtime.handleNotification(notification('你有一笔35.00元的支出，来自美团'));
      server.statusOverrides.clear();
      server.kept = {'id': 'bank', 'type': 'expense', 'amountCents': 3500, 'merchant': '美团外卖', 'note': '', 'status': 'confirmed', 'fundId': 'f1'};
      login('tok2');
      await runtime.syncModel();
      expect(told, hasLength(1));
      expect((told.single['captureId'], told.single['title']), (out['captureId'], '支付宝 −¥35.00 · 同一笔'));
      expect((told.single['body'], told.single['actions'].toString()), ('账上已经有这一笔（美团外卖），没有再记', '[]'));
    });

    test('攒了好几笔：几笔一起问，不一股脑全发出去，也不一笔一笔干等', () async {
      server.aiTrigger = 'auto';
      final runtime = build(await opened());
      expire();
      for (var i = 1; i <= 7; i++) {
        await runtime.handleNotification(notification('你有一笔$i.00元的支出，来自老王记$i号'));
      }
      server.statusOverrides.clear();
      server.aiAnswer = {'categoryId': 'c1', 'fundId': null, 'confidence': 0.95};
      login('tok2');
      const ask = 'POST /api/v1/ai/classify';
      final before = server.calls.length;
      final hold = server.holds[ask] = Completer<void>();
      final replay = runtime.replayPending();
      int asked() => server.calls.skip(before).where((c) => c == ask).length;
      while (asked() < 5) {
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect((asked(), server.transactions.length), (5, 0));
      hold.complete();
      expect((await replay)['created'], 7);
      expect(asked(), 7);
      expect({for (final t in server.transactions.values) t['categoryId']}, {'c1'});
    });

    test('不是付款的：一声不吭，不往「最近捕获」里写', () async {
      final runtime = build(await opened());
      secure.data.remove(SessionRepo.sessionKey);
      final chat = await runtime.handleNotification({...notification('晚上吃什么'), 'package': 'com.tencent.mm', 'title': '妈妈'});
      expect((chat['decision'], chat['captureId']), ('ignored', null));
      expect(await FileCaptureStore(dir).recent(), isEmpty);
    });

    test('自己退出登录的（主数据跟着清掉了）：不记，说还没登录', () async {
      final runtime = build(MemoryLocalStore());
      secure.data.remove(SessionRepo.sessionKey);
      final out = await runtime.handleNotification(notification('你有一笔35.00元的支出，来自美团'));
      expect(out['title'], '家账还没登录');
      expect(await FileCaptureStore(dir).pendingUploads(), isEmpty);
      expect(server.calls, isEmpty);
    });

    test('旧令牌的 401 回来得晚，这时已经重新登录了：不能把新的登录踢掉', () async {
      final runtime = build(await opened());
      await runtime.handleNotification(notification('你有一笔35.00元的支出，来自美团'));
      const create = 'POST /api/v1/transactions';
      server.statusOverrides[create] = 401;
      final hold = server.holds[create] = Completer<void>();
      final late = runtime.handleNotification(notification('你有一笔42.00元的支出，来自滴滴出行'));
      while (server.calls.where((c) => c == create).length < 2) {
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
      login('tok2');
      server.holds.clear();
      server.statusOverrides.clear();
      hold.complete();
      await late;
      await Future<void>.delayed(Duration.zero);
      expect(secure.data[SessionRepo.sessionKey], contains('tok2'));
      expect((await runtime.replayPending())['created'], 1);
      expect(server.transactions, hasLength(2));
    });
  });

  test('令牌被服务端 401 打回：删掉安全存储里的会话（地址留着），下一条通知变成「还没登录」、不再带令牌去请求', () async {
    final runtime = build(MemoryLocalStore());
    server.statusOverrides['POST /api/v1/transactions'] = 401;

    final first = await runtime.handleNotification(notification('你有一笔35.00元的支出，来自美团'));
    expect(first['decision'], isNot('error'), reason: '401 不能让后台管线崩：$first');
    expect(secure.data.containsKey(SessionRepo.sessionKey), isFalse, reason: '会话删了');
    expect(secure.data[SessionRepo.baseUrlKey], 'https://x.dev', reason: '服务器地址留着');
    final callsBefore = server.calls.length;

    final second = await runtime.handleNotification(notification('你有一笔42.00元的支出，来自滴滴出行'));
    expect(second['title'], '家账还没登录');
    expect(server.calls.length, callsBefore, reason: '没登录就一个请求都不发');
  });
}
