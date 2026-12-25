import 'dart:convert';
import 'dart:io';

import 'package:famledger/capture/pipeline.dart';
import 'package:famledger/data/local/local_store.dart';
import 'package:famledger/data/local/secure_store.dart';
import 'package:famledger/data/repos/ledger_repo.dart';
import 'package:famledger/data/repos/session_repo.dart';
import 'package:famledger/data/repos/settings_repo.dart';
import 'package:famledger/platform/capture_runtime.dart';
import 'package:famledger/platform/file_capture_store.dart';
import 'package:flutter_test/flutter_test.dart';

import 'fake_server.dart';

/// 微信：先弹这一条，没说是哪家店。
Map<String, Object> wechat(String text, {int sec = 0, bool summary = false, List<String> more = const []}) => {
  'id': summary ? '0|com.tencent.mm|summary|null|10102' : '0|com.tencent.mm|7|null|10102',
  'package': 'com.tencent.mm',
  'title': '微信支付',
  'text': text,
  'bigText': '',
  'postedAt': DateTime(2026, 9, 12, 12, 30, sec).millisecondsSinceEpoch,
  if (summary) 'summary': true,
  if (more.isNotEmpty) 'more': more,
};

Map<String, Object> bankSms(int sec) => {
  'id': '0|com.android.mms|3|null|10103',
  'package': 'com.android.mms',
  'title': '95555',
  'text': '【招商银行】您尾号1234的卡消费16.00元，商户：巷口面馆',
  'bigText': '',
  'postedAt': DateTime(2026, 9, 12, 12, 30, sec).millisecondsSinceEpoch,
};

Map<String, Object> notification({String text = '你有一笔35.00元的支出，来自美团'}) => {
  'id': '0|com.eg.android.AlipayGphone|1|null|10101',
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
  late MemoryLocalStore cache;
  late FileCaptureStore store;
  late CaptureRuntime runtime;

  Future<void> login() async {
    secure.data[SessionRepo.baseUrlKey] = 'https://x.dev';
    secure.data[SessionRepo.sessionKey] = jsonEncode({
      'baseUrl': 'https://x.dev',
      'token': 'tok',
      'deviceId': 'dev',
      'me': {'id': 'm1', 'username': 'mama', 'displayName': '妈妈', 'role': 'admin'},
    });
  }

  setUp(() async {
    dir = Directory.systemTemp.createTempSync('fl-capture-runtime-');
    server = FakeServer();
    secure = MemorySecureStore();
    cache = MemoryLocalStore();
    store = FileCaptureStore(dir);
    runtime = CaptureRuntime(
      secure: secure,
      cache: cache,
      store: store,
      httpClient: server.client,
      autoReplay: false, // 这组测试只看单次调用的行为，重放另有专门测试
      now: () => DateTime(2026, 9, 12, 12, 31),
    );
    await login();
  });

  tearDown(() => dir.deleteSync(recursive: true));

  test('通知 → 建流水 → 结果 map（含 captureId / transactionId / 动作）→ 日志', () async {
    final out = await runtime.handleNotification(notification());

    expect(out['decision'], anyOf('recorded', 'pending'));
    expect(out['captureId'], isNotNull);
    expect(out['transactionId'], 't1');
    expect(out['title'], contains('支付宝 −¥35.00'));
    expect(out['actions'], ['confirm', 'edit', 'undo'], reason: '刚记下时三个动作都要有，自动入账的也能点「正确」');

    final posted = server.bodyOf('POST /api/v1/transactions');
    expect(posted['amountCents'], 3500);
    expect(posted['type'], 'expense');
    expect(posted['source'], 'notification');
    expect(posted['sourceApp'], 'com.eg.android.AlipayGphone');
    expect(posted['memberId'], 'm1');
    expect(posted['merchant'], '美团');
    expect(posted['captureId'], out['captureId']);
    expect((posted['occurredAt'] as String), matches(RegExp(r'[+-]\d{2}:\d{2}$')));
    // 主数据与设置是从服务端拉的
    expect(server.calls, contains('GET /api/v1/changes'));
    expect(server.calls, contains('GET /api/v1/settings'));

    final log = await store.recent();
    expect(log.single.transactionId, 't1');
    expect(log.single.package, 'com.eg.android.AlipayGphone');
    expect(log.single.amountCents, 3500);
  });

  test('没登录：不打网络，回 error 结论', () async {
    secure.data.clear();
    final out = await runtime.handleNotification(notification());
    expect(out['decision'], 'error');
    expect(out['title'], '家账还没登录');
    expect(server.seen, isEmpty);
  });

  test('噪声通知：ignored，不建流水', () async {
    final out = await runtime.handleNotification(notification(text: '【支付宝】验证码 123456，请勿泄露'));
    expect(out['decision'], 'ignored');
    expect(out.containsKey('captureId'), isFalse);
    expect(server.calls.where((c) => c == 'POST /api/v1/transactions'), isEmpty);
  });

  test('快捷回复「宠物」→ PATCH 改基金 → 「已更新」，剩下 edit / undo', () async {
    final first = await runtime.handleNotification(notification());
    final captureId = first['captureId'] as String;

    final out = await runtime.handleAction({'captureId': captureId, 'action': 'reply', 'text': '宠物'});
    expect(out['title'], startsWith('已更新：'));
    expect(out['actions'], ['edit', 'undo']);
    expect(out['transactionId'], 't1');

    final patch = server.bodyOf('PATCH /api/v1/transactions/t1');
    expect(patch['fundId'], 'f2');
    expect(patch['status'], 'confirmed');
    expect(server.calls, contains('POST /api/v1/model/learn'));
    expect(server.transactions['t1']!['fundId'], 'f2');

    final log = await store.recent();
    expect(log.single.decision, 'recorded');
  });

  test('正确 → confirm；撤销 → DELETE，没有动作，日志变已撤销', () async {
    final first = await runtime.handleNotification(notification());
    final captureId = first['captureId'] as String;

    final confirmed = await runtime.handleAction({'captureId': captureId, 'action': 'confirm'});
    expect(confirmed['title'], startsWith('已确认：'));
    expect(server.calls, contains('POST /api/v1/transactions/t1/confirm'));

    final undone = await runtime.handleAction({'captureId': captureId, 'action': 'undo'});
    expect(undone['title'], '已撤销');
    expect(undone['actions'], isEmpty);
    expect(server.calls, contains('DELETE /api/v1/transactions/t1'));
    expect(server.transactions, isEmpty);
    expect((await store.recent()).single.decision, 'undone');
  });

  test('疑似转账：没有「正确」，点了旧通知上的也不会算成花掉', () async {
    final first = await runtime.handleNotification(notification(text: '花呗还款成功 1,299.00元'));
    expect(first['decision'], 'pending');
    expect(first['actions'], ['edit', 'undo']);

    final out = await runtime.handleAction({'captureId': first['captureId'], 'action': 'confirm'});
    expect(out['title'], '还没改：转账要选从哪到哪');
    expect(out['actions'], ['edit', 'undo']);
    expect(server.calls.where((c) => c.endsWith('/confirm')), isEmpty);
    expect(server.transactions['t1']!['status'], 'pending');
  });

  test('微信和银行各推一条：只有一笔，回应里带着先弹的那条该怎么改，日志里也跟着改', () async {
    final first = await runtime.handleNotification(wechat('已支付¥16.00'));
    expect((first['decision'], first.containsKey('update')), ('pending', false));

    server.kept = {'id': 't1', 'status': 'confirmed', 'merchant': '巷口面馆', 'categoryId': 'c1', 'fundId': 'f1'};
    final second = await runtime.handleNotification(bankSms(2));
    expect((second['decision'], second.containsKey('captureId'), '${second['actions']}'), ('duplicate', false, '[]'));
    expect(second['update'], {
      'decision': 'recorded',
      'title': '微信 −¥16.00 · 餐饮 → 家庭公共',
      'body': anything,
      'captureId': first['captureId'],
      'transactionId': 't1',
      'actions': ['confirm', 'edit', 'undo'],
    });

    final log = await store.recent();
    expect([for (final e in log) e.decision], ['duplicate', 'recorded'], reason: '新的在前');
    expect(log.last.title, '微信 −¥16.00 · 餐饮 → 家庭公共');
  });

  test('微信折叠的那条跟着又写了一遍：不建第二笔，日志里也不多一行', () async {
    await runtime.handleNotification(wechat('已支付¥16.00'));
    final again = await runtime.handleNotification(wechat('[2条]微信支付: 已支付¥16.00', sec: 1, summary: true));
    expect((again['decision'], '${again['actions']}'), ('duplicate', '[]'));
    expect(server.calls.where((c) => c == 'POST /api/v1/transactions'), hasLength(1));
    expect(await store.recent(), hasLength(1));
  });

  test('正文没写多少，展开以后的那几行里有：照着记', () async {
    final out = await runtime.handleNotification(wechat('微信支付凭证', more: ['微信支付: 已支付¥16.00']));
    expect(out['title'], contains('¥16.00'));
  });

  test('没写金额：没有「正确」可点；点了旧通知上的也不算数；回个数就记上', () async {
    final first = await runtime.handleNotification(wechat('微信支付凭证'));
    expect((first['decision'], first['title'], '${first['actions']}'), ('pending', '微信 · 没写金额', '[edit, undo]'));
    expect((await store.recent()).single.amountCents, 0);

    final confirmed = await runtime.handleAction({'captureId': first['captureId'], 'action': 'confirm'});
    expect((confirmed['title'], '${confirmed['actions']}'), ('还没记上：这条没写金额', '[edit, undo]'));
    expect(server.calls.where((c) => c.endsWith('/confirm')), isEmpty);

    final replied = await runtime.handleAction({'captureId': first['captureId'], 'action': 'reply', 'text': '16 餐饮'});
    expect(replied['title'], '已更新：微信 −¥16.00 · 餐饮 → 家庭公共');
    expect((server.transactions['t1']!['amountCents'], server.transactions['t1']!['status']), (1600, 'confirmed'));
  });

  test('空回复：什么都不改，记录仍待确认，三个动作都保留', () async {
    server.threshold = 0.999; // 一定进待确认
    final first = await runtime.handleNotification(notification());
    expect(first['decision'], 'pending');
    expect(first['actions'], ['confirm', 'edit', 'undo']);
    final out = await runtime.handleAction({'captureId': first['captureId'], 'action': 'reply', 'text': '   '});
    expect(out['title'], '没有收到修改内容');
    expect(out['actions'], ['confirm', 'edit', 'undo']);
    expect(server.calls.where((c) => c.startsWith('PATCH')), isEmpty);
  });

  test('拉共享模型：版本更新才替换本地，并让管线重装', () async {
    await runtime.handleNotification(notification()); // 先有本地种子模型
    final seed = await store.loadModel(kCategoryModelKey);
    expect(seed, isNotNull);

    server.modelVersion = 9;
    final synced = await runtime.syncModel();
    expect(synced['ok'], isTrue);
    expect(synced['updated'], isTrue);
    final local = await store.loadModel(kCategoryModelKey);
    expect(local!['version'], 9);
    expect((local['classes'] as Map).keys, ['c2']);

    final again = await runtime.syncModel();
    expect(again['updated'], isFalse);
  });

  test('断网时本地留档，联网后 retryPending 用 clientId 幂等补传', () async {
    // 先联网一次把主数据拉好，再拔线
    await runtime.syncModel();
    server.offline = true;
    final out = await runtime.handleNotification(notification());
    expect(out['decision'], anyOf('recorded', 'pending'));
    expect(out.containsKey('transactionId'), isFalse);
    expect((await store.pendingUploads()).length, 1);

    server.offline = false;
    final n = await runtime.retryPending();
    expect(n, 1);
    expect(await store.pendingUploads(), isEmpty);
    final record = await store.loadCapture(out['captureId'] as String);
    expect(record!.transactionId, 't1');
    expect(record.synced, isTrue);
    expect((await store.recent()).single.transactionId, 't1');
  });

  test('没读的银行短信又弹了一遍（手机重启、读掉了别的短信）：还是那一条，不再记，也不提；一天以前的老短信不管', () async {
    final first = bankSms(0);
    Map<String, Object> again(int hours, {String id = '0|com.android.mms|3|null|10103'}) => {
      ...first,
      'id': id,
      'postedAt': (first['postedAt']! as int) + hours * 3600000,
      'when': first['postedAt']!,
      'fresh': true,
    };
    final out = await runtime.handleNotification(first);
    expect(out['transactionId'], 't1');

    expect((await runtime.handleNotification(again(3)))['decision'], 'duplicate');
    expect((await runtime.handleNotification(again(20, id: '0|com.android.mms|99|null|10103')))['decision'], 'duplicate');
    expect((await runtime.handleNotification(again(24 * 5)))['decision'], 'ignored');
    expect(server.calls.where((c) => c == 'POST /api/v1/transactions'), hasLength(1));
    expect(await store.recent(), hasLength(1));
  });

  // 照着模拟器上 AOSP「信息」发出来的样子：来一条新的，每个号码没读的都跟着重弹一遍，再加一条折叠的。
  test('银行短信攒着几条没读，新来一条全都重弹：只记新来的那条；开始自动记账以前的不记', () async {
    final start = DateTime(2026, 9, 12, 12, 30);
    final unread = <String, List<(DateTime, String)>>{
      '95588': [(start.subtract(const Duration(hours: 3)), '【工商银行】您尾号6666的储蓄卡支出66.00元，商户：物美超市')],
    };
    var index = 0;
    Future<void> arrive(Duration after, String from, String text) async {
      final at = start.add(after);
      (unread[from] ??= []).add((at, text));
      final newest = '$from： $text';
      Map<String, Object> told(String id, DateTime when, String title, String text, Map<String, Object> rest) => {
        'id': '0|com.android.mms|0|sms:$id|10103', 'package': 'com.android.mms', 'title': title, 'text': text, 'bigText': '',
        'postedAt': at.add(Duration(milliseconds: 200 + ++index)).millisecondsSinceEpoch, 'when': when.millisecondsSinceEpoch,
        'since': start.millisecondsSinceEpoch, ...rest,
      };
      await runtime.handleNotification(told('', at, '${unread.length} 条新信息', unread.keys.join('、 '), {
        'summary': true,
        'ticker': newest,
        'more': [for (final MapEntry(:key, :value) in unread.entries) '$key  ${value.last.$2}'],
      }));
      for (final MapEntry(:key, :value) in unread.entries) {
        final (own, last) = value.last;
        await runtime.handleNotification(told(':$key', own, key, last, {
          'bigText': [for (final (_, text) in value) text].join('\n'),
          'ticker': '$key： $last',
        }));
      }
    }

    await arrive(const Duration(minutes: 5), '10690000', '【菜鸟驿站】您的快递到了，取件码 3-2-1024');
    await arrive(const Duration(minutes: 20), '95588', '【工商银行】您尾号6666的储蓄卡支出35.00元，商户：老王面馆');
    await arrive(const Duration(minutes: 50), '95555', '【招商银行】您尾号1234的信用卡消费人民币8.00元，商户：小卖部');
    await arrive(const Duration(minutes: 54), '95555', '【招商银行】您尾号1234的信用卡消费人民币8.00元，商户：小卖部'); // 又买了一瓶
    await arrive(const Duration(minutes: 80), '10690000', '【菜鸟驿站】您有 2 个快递还没取');

    final sent = server.bodiesOf('POST /api/v1/transactions');
    expect([for (final b in sent) (b['amountCents'], b['merchant'])], [(3500, '老王面馆'), (800, '小卖部'), (800, '小卖部')]);
    expect(sent.last['apartFrom'], [sent[1]['clientId']]);
  });

  test('断网时存着的那条，补传时才知道别处已经记过：日志改口，下次不再传；它的通知还挂着，按钮还得管用', () async {
    await runtime.syncModel();
    server.offline = true;
    final out = await runtime.handleNotification(bankSms(2));
    server
      ..offline = false
      ..kept = {'id': 't9', 'type': 'expense', 'amountCents': 1600, 'status': 'confirmed', 'merchant': '巷口面馆'};
    expect(await runtime.retryPending(), 1);
    expect(await store.pendingUploads(), isEmpty);
    final line = (await store.recent()).single;
    expect((line.decision, line.body), ('duplicate', '账上已经有这一笔（巷口面馆），没有再记'));

    final undone = await runtime.handleAction({'captureId': out['captureId'], 'action': 'undo'});
    expect(undone['title'], '已撤销');
    expect(server.calls, contains('DELETE /api/v1/transactions/t1'));
  });

  test('调试登录：走 SessionRepo，会话落进安全存储', () async {
    secure.data.clear();
    final out = await runtime.e2eLogin({'baseUrl': 'http://127.0.0.1:48123', 'username': 'e2e', 'password': 'secret'});
    expect(out['ok'], isTrue, reason: '$out');
    expect(out['member'], 'e2e');
    final session = Session.fromJson(jsonDecode(secure.data[SessionRepo.sessionKey]!) as Map<String, dynamic>);
    expect(session.token, 'tok-e2e');
    expect(session.baseUrl, 'http://127.0.0.1:48123');
    expect(server.bodyOf('POST /api/v1/auth/login')['username'], 'e2e');
  });

  test('主数据缓存只读：后台同步不改主引擎写的缓存文件', () async {
    await cache.write(LedgerRepo.cacheKey, {'funds': <Object>[], 'seq': 0});
    await cache.write(SettingsRepo.cacheKey, {'capture': {'autoConfirmThreshold': 0.3}});
    await runtime.handleNotification(notification());
    final ledger = await cache.read<Map<String, dynamic>>(LedgerRepo.cacheKey);
    expect(ledger!['seq'], 0, reason: '缓存文件不该被 headless 引擎改写');
    final settings = await cache.read<Map<String, dynamic>>(SettingsRepo.cacheKey);
    expect((settings!['capture'] as Map)['autoConfirmThreshold'], 0.3);
  });
}
