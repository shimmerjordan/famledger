import 'dart:async';
import 'dart:io';

import 'package:famledger/capture/accuracy_stats.dart';
import 'package:famledger/capture/capture_types.dart';
import 'package:famledger/capture/classifier.dart';
import 'package:famledger/capture/merchant_memory.dart';
import 'package:famledger/capture/naive_bayes.dart';
import 'package:famledger/capture/parser.dart';
import 'package:famledger/capture/pipeline.dart';
import 'package:famledger/capture/seed_dataset.dart';
import 'package:famledger/capture/sightings.dart';
import 'package:famledger/capture/source_profiles.dart';
import 'package:flutter_test/flutter_test.dart';

class FakeStore implements CaptureStore {
  final List<Sighting> sightings = <Sighting>[];

  /// 下一次存记录失败一回：手机满了。
  bool failNextSave = false;
  final Map<String, CaptureRecord> captures = <String, CaptureRecord>{};
  final Map<String, Map<String, dynamic>> models =
      <String, Map<String, dynamic>>{};

  @override
  Future<T> withSightings<T>(T Function(List<Sighting> seen) visit) async => visit(sightings);

  @override
  Future<String?> captureIdForTransaction(String transactionId) async =>
      captures.values.where((r) => r.transactionId == transactionId).firstOrNull?.captureId;

  @override
  Future<void> saveCapture(CaptureRecord record) async {
    if (failNextSave) {
      failNextSave = false;
      throw const FileSystemException('No space left on device');
    }
    captures[record.captureId] = record;
  }

  @override
  Future<CaptureRecord?> loadCapture(String captureId) async =>
      captures[captureId];

  @override
  Future<void> deleteCapture(String captureId) async =>
      captures.remove(captureId);

  @override
  Future<Map<String, dynamic>?> loadModel(String key) async => models[key];

  @override
  Future<void> saveModel(String key, Map<String, dynamic> json) async =>
      models[key] = json;
}

class FakeApi implements CaptureApi {
  final List<Map<String, dynamic>> created = <Map<String, dynamic>>[];
  final List<List<dynamic>> patched = <List<dynamic>>[];
  final List<String> confirmed = <String>[];
  final List<String> deleted = <String>[];
  final List<LearnSample> learned = <LearnSample>[];
  final List<Map<String, dynamic>> aiCalls = <Map<String, dynamic>>[];

  bool reportDuplicate = false;

  /// [reportDuplicate] 时账上留着的那一笔；null = 老服务端，不带。
  KeptPayment? kept;

  /// 断网，没送出去：值得重试。
  bool throwOnCreate = false;

  /// 服务端记下了，回应丢了。
  bool loseReply = false;

  /// 给了就先按住回应：请求已经到了服务端。
  Completer<void>? createHold;

  /// 服务端明确拒绝：重试也没用。
  CaptureApiException? rejectCreate;
  CaptureApiException? rejectWrites;
  bool throwOnWrites = false;
  Map<String, dynamic>? aiResponse;

  /// 给了就等它，再回 [aiResponse]：AI 要想好几秒。
  Completer<void>? aiHold;

  /// 服务端存成的样子（规则在服务端又跑了一遍、顶掉了周期账单…）；null = 不带。
  ({String status, String? categoryId, String? fundId})? stored;

  /// 和真服务端一样，同一个 clientId 只记一笔。
  final Map<String, String> _idOf = <String, String>{};

  void _guardWrites() {
    if (rejectWrites != null) throw rejectWrites!;
    if (throwOnWrites) throw const SocketException('offline');
  }

  @override
  Future<CaptureApiResult> createTransaction(Map<String, dynamic> body) async {
    if (rejectCreate != null) throw rejectCreate!;
    if (throwOnCreate) throw const CaptureNetworkException('连不上服务器');
    created.add(body);
    final id = _idOf.putIfAbsent('${body['clientId']}', () => 'tx-${_idOf.length + 1}');
    await createHold?.future;
    if (loseReply) throw const CaptureNetworkException('等不到回应', maybeSent: true);
    return CaptureApiResult(
      id: id,
      duplicate: reportDuplicate,
      status: stored?.status,
      categoryId: stored?.categoryId,
      fundId: stored?.fundId,
      kept: reportDuplicate ? kept : null,
    );
  }

  @override
  Future<void> patchTransaction(String id, Map<String, dynamic> patch) async {
    _guardWrites();
    patched.add(<dynamic>[id, patch]);
  }

  @override
  Future<void> confirmTransaction(String id) async {
    _guardWrites();
    confirmed.add(id);
  }

  @override
  Future<void> deleteTransaction(String id) async {
    _guardWrites();
    deleted.add(id);
  }

  @override
  Future<void> learn(List<LearnSample> samples) async =>
      learned.addAll(samples);

  @override
  Future<Map<String, dynamic>?> aiClassify(Map<String, dynamic> input) async {
    aiCalls.add(input);
    await aiHold?.future;
    return aiResponse;
  }
}

final _categories = kSeedCategoryNames
    .map((n) => ClassifierCandidate(id: 'cat-$n', name: n, kind: kIncomeSeedCategories.contains(n) ? 'income' : 'expense'))
    .toList();

const _funds = <ClassifierCandidate>[
  ClassifierCandidate(id: 'fund-public', name: '家庭公共基金'),
  ClassifierCandidate(id: 'fund-pet', name: '宠物基金', aliases: <String>['宠物']),
];

const _accounts = <CaptureAccount>[
  CaptureAccount(
    id: 'acc-alipay',
    name: '支付宝余额',
    kind: 'wallet',
    matchHints: <String, dynamic>{
      'packages': <String>['com.eg.android.AlipayGphone'],
    },
  ),
];

/// 商户特征足够强，种子模型就能高置信命中「交通」。
RawNotification _didi() => RawNotification(
      packageName: 'com.eg.android.AlipayGphone',
      title: '支付宝',
      text: '交易成功 ¥45.00 商户：滴滴出行',
      bigText: '',
      postedAt: DateTime(2026, 9, 12, 12, 30),
    );

/// 两字商户，种子模型证据不足 → 首次进 pending。
RawNotification _meituan() => RawNotification(
      packageName: 'com.eg.android.AlipayGphone',
      title: '支付宝',
      text: '你有一笔35.00元的支出，来自美团',
      bigText: '',
      postedAt: DateTime(2026, 9, 12, 12, 30),
    );

/// 系统推来的一条（带编号）。
RawNotification _posted(
  String text, {
  String app = 'com.tencent.mm',
  String title = '微信支付',
  String key = 'k1',
  int sec = 0,
  bool summary = false,
}) => RawNotification(
      packageName: app,
      title: title,
      text: text,
      postedAt: DateTime(2026, 9, 12, 12, 30).add(Duration(seconds: sec)),
      key: key,
      isSummary: summary,
    );

class _Harness {
  _Harness({
    bool trained = true,
    double threshold = 0.75,
    AiTrigger aiTrigger = AiTrigger.off,
    bool aiAutoConfirm = false,
    List<CaptureRule> rules = const <CaptureRule>[],
    MerchantMemory? memory,
  }) {
    final categoryModel = NaiveBayes.empty();
    if (trained) trainSeedCategoryModel(categoryModel, _categories);
    classifier = Classifier(
      categoryModel: categoryModel,
      fundModel: NaiveBayes.empty(),
      rules: rules,
      categories: _categories,
      funds: _funds,
      accounts: _accounts,
      defaultFundId: 'fund-public',
      defaultAccountId: 'acc-alipay',
      memory: memory,
    );
    pipeline = CapturePipeline(
      store: store,
      api: api,
      classifier: classifier,
      config: CapturePipelineConfig(
        threshold: threshold,
        memberId: 'member-1',
        aiTrigger: aiTrigger,
        aiAutoConfirm: aiAutoConfirm,
      ),
      now: () => clock,
      idGenerator: () => 'cap-${++_ids}',
    );
  }

  final FakeStore store = FakeStore();
  final FakeApi api = FakeApi();
  late final Classifier classifier;
  late final CapturePipeline pipeline;
  DateTime clock = DateTime(2026, 9, 12, 12, 30);
  int _ids = 0;
}

void main() {
  group('handle', () {
    test('高置信度 → recorded + status confirmed + 中文结果文案', () async {
      final h = _Harness();
      final out = await h.pipeline.handle(_didi());

      expect(out.decision, CaptureDecision.recorded);
      expect(out.captureId, 'cap-1');
      final draft = out.draft!;
      expect(draft.type, 'expense');
      expect(draft.amountCents, 4500);
      expect(draft.categoryId, 'cat-交通');
      expect(draft.fundId, 'fund-public');
      expect(draft.accountId, 'acc-alipay');
      expect(draft.memberId, 'member-1');
      expect(draft.source, 'notification');
      expect(draft.status, 'confirmed');
      expect(draft.sourceApp, 'com.eg.android.AlipayGphone');
      expect(draft.captureId, 'cap-1');
      expect(draft.merchant, '滴滴出行');
      expect(draft.rawText, contains('滴滴出行'));
      expect(draft.confidence, 0.92);

      expect(out.title, '支付宝 −¥45.00 · 交通 → 家庭公共基金');
      expect(out.body, '92% 可信 · 滴滴出行 · 点击修改');

      expect(h.api.created, hasLength(1));
      final body = h.api.created.single;
      expect(body['clientId'], isNotEmpty);
      expect(body['occurredAt'], isA<String>());
      expect(body['status'], 'confirmed');
      expect(h.store.captures['cap-1']!.transactionId, 'tx-1');
    });

    test('低置信度 → pending，草稿 status=pending', () async {
      final h = _Harness(trained: false);
      final out = await h.pipeline.handle(_didi());

      expect(out.decision, CaptureDecision.pending);
      expect(out.draft!.status, 'pending');
      expect(out.draft!.categoryId, isNull);
      expect(out.body, contains('待确认'));
      expect(h.api.created, hasLength(1));
    });

    test('同一通知 10 分钟内第二次 → duplicate 且不再落库', () async {
      final h = _Harness();
      final first = await h.pipeline.handle(_didi());
      expect(first.decision, CaptureDecision.recorded);

      h.clock = h.clock.add(const Duration(minutes: 3));
      final second = await h.pipeline.handle(_didi());
      expect(second.decision, CaptureDecision.duplicate);
      expect(h.api.created, hasLength(1));
      expect(h.store.captures, hasLength(1));
      expect(second.title, contains('重复'));
    });

    test('超过 10 分钟窗口后视为新流水', () async {
      final h = _Harness();
      await h.pipeline.handle(_didi());
      h.clock = h.clock.add(const Duration(minutes: 11));
      final again = await h.pipeline.handle(_didi());
      expect(again.decision, CaptureDecision.recorded);
      expect(h.api.created, hasLength(2));
    });

    test('服务端报 duplicate → decision duplicate', () async {
      final h = _Harness();
      h.api.reportDuplicate = true;
      final out = await h.pipeline.handle(_didi());
      expect(out.decision, CaptureDecision.duplicate);
    });

    test('噪声通知 → ignored，不调用任何接口', () async {
      final h = _Harness();
      final out = await h.pipeline.handle(RawNotification(
        packageName: 'com.miui.mms',
        title: '招商银行',
        text: '【招商银行】您的验证码是123456，请勿泄露。',
        bigText: '',
        postedAt: DateTime(2026, 9, 12, 9, 12),
      ));
      expect(out.decision, CaptureDecision.ignored);
      expect(out.draft, isNull);
      expect(out.captureId, isNull);
      expect(h.api.created, isEmpty);
      expect(h.store.captures, isEmpty);
      expect(h.store.sightings, isEmpty);
    });

    test('接口异常不影响本地记录（等待 outbox 重试）', () async {
      final h = _Harness();
      h.api.throwOnCreate = true;
      final out = await h.pipeline.handle(_didi());
      expect(out.decision, CaptureDecision.recorded);
      final record = h.store.captures['cap-1']!;
      expect(record.transactionId, isNull);
      expect(record.synced, isFalse);
    });

    test('自动模式：低于阈值调用 /ai/classify，但默认不能自己拍板，仍停在待确认', () async {
      final h = _Harness(trained: false, aiTrigger: AiTrigger.auto);
      h.api.aiResponse = <String, dynamic>{
        'categoryId': 'cat-餐饮',
        'fundId': 'fund-public',
        'confidence': 0.9,
      };
      final out = await h.pipeline.handle(_didi());
      expect(h.api.aiCalls, hasLength(1));
      final offered = [for (final c in h.api.aiCalls.single['categories'] as List) (c as Map)['name']];
      expect(offered, allOf(contains('餐饮'), isNot(contains('工资'))), reason: '花出去的钱，只给支出的类别挑');
      expect(out.decision, CaptureDecision.pending);
      expect(out.draft!.status, 'pending');
      expect(out.draft!.categoryId, 'cat-餐饮');
      expect(out.draft!.confidence, 0.9);
      expect(h.store.captures['cap-1']!.source, 'ai');
    });

    test('自动模式 + 开了「AI 结果可以自动入账」：够阈值就直接 recorded', () async {
      final h = _Harness(trained: false, aiTrigger: AiTrigger.auto, aiAutoConfirm: true);
      h.api.aiResponse = <String, dynamic>{
        'categoryId': 'cat-餐饮',
        'fundId': 'fund-public',
        'confidence': 0.9,
      };
      final out = await h.pipeline.handle(_didi());
      expect(out.decision, CaptureDecision.recorded);
      expect(out.draft!.status, 'confirmed');
    });

    test('关闭（默认）时不调用 AI', () async {
      final h = _Harness(trained: false);
      await h.pipeline.handle(_didi());
      expect(h.api.aiCalls, isEmpty);
    });

    test('手动模式：低于阈值也不自动调用，等用户在快捷回复里叫它', () async {
      final h = _Harness(trained: false, aiTrigger: AiTrigger.manual);
      final out = await h.pipeline.handle(_didi());
      expect(h.api.aiCalls, isEmpty);
      expect(out.decision, CaptureDecision.pending);
    });

    test('短商户首次 pending，用户确认一次后同一笔即可自动入账', () async {
      final h = _Harness();
      final first = await h.pipeline.handle(_meituan());
      expect(first.decision, CaptureDecision.pending);
      expect(first.draft!.categoryId, 'cat-餐饮'); // 方向对，只是证据不足

      await h.pipeline.confirm('cap-1');

      h.clock = h.clock.add(const Duration(minutes: 11));
      final second = await h.pipeline.handle(_meituan());
      expect(second.decision, CaptureDecision.recorded);
      expect(second.draft!.categoryId, 'cat-餐饮');
    });

    test('iOS 导入：通知抬头用来源名而不是渠道名', () async {
      final h = _Harness();
      final out = await h.pipeline.handle(RawNotification(
        packageName: kIosClipboardSource,
        title: '',
        text: '交易成功 ¥45.00 商户：滴滴出行',
        bigText: '',
        postedAt: DateTime(2026, 9, 13, 10),
      ));
      expect(out.decision, CaptureDecision.recorded);
      expect(out.title, '剪贴板 −¥45.00 · 交通 → 家庭公共基金');
      expect(out.draft!.sourceApp, kIosClipboardSource);
      expect(out.draft!.confidence, 0.85);
    });

    test('收入方向的文案用 + 号', () async {
      final h = _Harness();
      final out = await h.pipeline.handle(RawNotification(
        packageName: 'com.eg.android.AlipayGphone',
        title: '支付宝',
        text: '支付宝到账 88.00元',
        bigText: '',
        postedAt: DateTime(2026, 9, 12, 11, 11),
      ));
      expect(out.draft!.type, 'income');
      expect(out.title, startsWith('支付宝 +¥88.00 · '));
    });
  });

  group('花在了什么上：人没定过的都问 AI', () {
    /// [answer] 是 AI 说的；local = 种子模型对「滴滴出行」有 0.92 的把握是交通。
    Future<(CaptureOutcome, _Harness)> ask(
      Map<String, dynamic>? answer, {
      bool auto = true,
      RawNotification? said,
      List<CaptureRule> rules = const [],
      MerchantMemory? memory,
      bool trained = true,
    }) async {
      final h = _Harness(aiTrigger: AiTrigger.auto, aiAutoConfirm: auto, rules: rules, memory: memory, trained: trained);
      h.api.aiResponse = answer;
      return (await h.pipeline.handle(said ?? _didi()), h);
    }

    Map<String, dynamic> says(String? category, double sure, {String? fund}) =>
        {'categoryId': category == null ? null : 'cat-$category', 'fundId': fund, 'confidence': sure};

    test('没写是哪家店的，也问；把几点、多少钱、支出还是收入都告诉它', () async {
      final (out, h) = await ask(says('餐饮', 0.8), said: _posted('已支付¥16.00'));
      expect((out.draft!.categoryId, out.decision), ('cat-餐饮', CaptureDecision.recorded));
      final asked = h.api.aiCalls.single;
      expect((asked['type'], asked['merchant'], asked['amountCents']), ('expense', '', 1600));
      expect(asked['occurredAt'], startsWith('2026-09-12T12:30:00'));
      expect(asked.keys, isNot(anyOf(contains('channel'), contains('direction'))));
    });

    for (final (what, answer, auto, category, confidence, decision, source) in [
      ('和本地说的不一样：听 AI 的', says('旅行', 0.8), true, 'cat-旅行', 0.8, CaptureDecision.recorded, 'ai'),
      ('…… 设置里不让 AI 拍板：等人确认', says('旅行', 0.8), false, 'cat-旅行', 0.8, CaptureDecision.pending, 'ai'),
      ('和本地说的一样：本地自己就够格，不会因为多问了一句反倒要人确认', says('交通', 0.99), false, 'cat-交通', 0.92, CaptureDecision.recorded, 'nb'),
      ('AI 自己也没把握：猜的那个填上，等人确认', says('旅行', 0.4), true, 'cat-旅行', 0.4, CaptureDecision.pending, 'ai'),
      ('AI 说看不出来：本地猜的留着给人参考，不自己入账', says(null, 0.0), true, 'cat-交通', 0.5, CaptureDecision.pending, 'nb'),
      ('没配渠道、断网、超时：照本地的', null, true, 'cat-交通', 0.92, CaptureDecision.recorded, 'nb'),
      ('AI 满口答应，解析本身只有 0.92 的把握：以少的为准', says('旅行', 1.0), true, 'cat-旅行', 0.92, CaptureDecision.recorded, 'ai'),
    ]) {
      test(what, () async {
        final (out, h) = await ask(answer, auto: auto);
        expect((out.draft!.categoryId, out.draft!.confidence, out.decision), (category, confidence, decision));
        expect(h.store.captures[out.captureId]!.source, source);
      });
    }

    test('规则写了类别、这家店一直这么记的：不问，省一次', () async {
      const rule = CaptureRule(id: 'r1', priority: 1, field: 'merchant', op: 'contains', pattern: '滴滴', categoryId: 'cat-旅行');
      final memory = MerchantMemory(const [MerchantHabit(key: '滴滴出行', label: '滴滴出行', categoryId: 'cat-旅行', count: 5, stable: true)]);
      for (final (rules, memory) in [(const [rule], null), (const <CaptureRule>[], memory)]) {
        final (out, h) = await ask(says('餐饮', 1), rules: rules, memory: memory);
        expect((out.draft!.categoryId, h.api.aiCalls.length), ('cat-旅行', 0));
      }
    });

    test('板块：人定过的不改，没定过的听 AI 的', () async {
      const rule = CaptureRule(id: 'r1', priority: 1, field: 'merchant', op: 'contains', pattern: '滴滴', fundId: 'fund-public');
      for (final (rules, fund) in [(const [rule], 'fund-public'), (const <CaptureRule>[], 'fund-pet')]) {
        final (out, _) = await ask(says('宠物', 0.9, fund: 'fund-pet'), rules: rules);
        expect(out.draft!.fundId, fund);
      }
    });

    test('在等 AI 的工夫，同一条又来了一遍：不会记两笔；这时候也已经存了一份，被系统杀掉也补得上', () async {
      final h = _Harness(aiTrigger: AiTrigger.auto, aiAutoConfirm: true);
      h.api
        ..aiHold = Completer<void>()
        ..aiResponse = says('餐饮', 0.9);
      final first = h.pipeline.handle(_posted('已支付¥16.00'));
      await pumpEventQueue();
      final waiting = h.store.captures.values.single;
      expect((waiting.needsRetry, waiting.transactionId, CapturePipeline.isDeciding(waiting.captureId)), (true, null, true));

      final again = await h.pipeline.handle(_posted('已支付¥16.00', summary: true, key: 's', sec: 1));
      expect((again.decision, again.isQuiet), (CaptureDecision.duplicate, true));
      h.api.aiHold!.complete();
      expect((await first).draft!.categoryId, 'cat-餐饮');
      expect(h.api.created, hasLength(1));
      expect(CapturePipeline.isDeciding(waiting.captureId), isFalse);
    });
  });

  group('付是付了，通知里没写多少', () {
    Future<_Harness> untold({AiTrigger trigger = AiTrigger.off}) async {
      final h = _Harness(aiTrigger: trigger, aiAutoConfirm: true);
      final out = await h.pipeline.handle(_posted('微信支付凭证'));
      expect(out.decision, CaptureDecision.pending);
      expect((out.title, out.body), ('微信 · 没写金额', '待确认 · 点击补上金额，或直接回个数'));
      expect((h.api.created.single['amountCents'], h.api.created.single['status']), (0, 'pending'));
      return h;
    }

    test('记成待确认；店名、金额一样都没有，不去问 AI', () async {
      final h = await untold(trigger: AiTrigger.auto);
      expect(h.api.aiCalls, isEmpty);
    });

    test('光说一句「正确」不算数', () async {
      final h = await untold();
      final r = await h.pipeline.confirm('cap-1');
      expect(r.title, '还没记上：这条没写金额');
      expect(h.api.confirmed, isEmpty);
      expect(h.store.captures['cap-1']!.decision, CaptureDecision.pending);
    });

    test('回个数就记上了', () async {
      final h = await untold();
      final r = await h.pipeline.applyQuickReply('cap-1', '16 餐饮');
      expect(r.title, '已更新：微信 −¥16.00 · 餐饮 → 家庭公共基金');
      expect(h.api.patched.single[1], {'categoryId': 'cat-餐饮', 'amountCents': 1600, 'status': 'confirmed'});
      expect(h.store.captures['cap-1']!.decision, CaptureDecision.recorded);
    });

    test('只回了类别：存下来，还等着金额', () async {
      final h = await untold();
      final r = await h.pipeline.applyQuickReply('cap-1', '餐饮');
      expect((r.title, r.body), ('还差金额', '待确认 · 点击补上金额，或直接回个数'));
      expect(h.api.patched.single[1], {'categoryId': 'cat-餐饮'});
      final record = h.store.captures['cap-1']!;
      expect((record.decision, record.draft.categoryId), (CaptureDecision.pending, 'cat-餐饮'));
      expect(h.api.learned, isEmpty);
    });
  });

  group('同一笔钱，几个应用各推一条', () {
    const bank = '【招商银行】您尾号1234的卡消费16.00元，商户：巷口面馆';
    RawNotification sms({int sec = 2}) => _posted(bank, app: 'com.miui.mms', title: '95555', key: 'sms', sec: sec);
    const kept = KeptPayment(
      id: 'tx-1', type: 'expense', amountCents: 1600, status: 'confirmed', merchant: '巷口面馆', categoryId: 'cat-餐饮', fundId: 'fund-public');

    test('微信先说付了 16 块，银行后说是哪家店：先弹的那条照合起来的样子改，后来的不留', () async {
      final h = _Harness();
      final first = await h.pipeline.handle(_posted('已支付¥16.00'));
      expect((first.decision, first.body), (CaptureDecision.pending, '待确认 · 没写是哪家店 · 点击选类别'));

      h.api
        ..reportDuplicate = true
        ..kept = kept;
      final second = await h.pipeline.handle(sms());
      expect((second.decision, second.title), (CaptureDecision.duplicate, '银行短信 −¥16.00 · 同一笔'));
      expect(second.body, '和「微信」说的是同一笔，只记了一次');
      expect(second.captureId, isNull);
      final update = second.first!;
      expect((update.captureId, update.transactionId, update.decision), ('cap-1', 'tx-1', CaptureDecision.recorded));
      expect(update.title, '微信 −¥16.00 · 餐饮 → 家庭公共基金');
      expect(update.body, contains('巷口面馆'));
      expect(h.store.captures.keys, ['cap-1']);
      expect(h.store.captures['cap-1']!.draft.merchant, '巷口面馆');
    });

    test('合起来以后有多大把握：类别是哪条认出来的就报哪条的；两条说的都不是它（家里别人改过了）就不报', () async {
      for (final (categoryId, body) in [
        ('cat-交通', '95% 可信 · 滴滴出行 · 点击修改'),
        ('cat-购物', '滴滴出行 · 点击修改'),
      ]) {
        final h = _Harness();
        await h.pipeline.handle(_posted('已支付¥16.00'));
        h.api
          ..reportDuplicate = true
          ..kept = KeptPayment(
              id: 'tx-1', type: 'expense', amountCents: 1600, status: 'confirmed', merchant: '滴滴出行', categoryId: categoryId, fundId: 'fund-public');
        final second = await h.pipeline.handle(
            _posted('【招商银行】您尾号1234的卡消费16.00元，商户：滴滴出行', app: 'com.miui.mms', title: '95555', key: 'sms', sec: 2));
        expect(second.first!.body, body, reason: '先来的那条什么都没认出来，照它的说就成了「0% 可信」');
      }
    });

    test('银行写的「财付通-」是走的哪个渠道，不是店名：给人看的不带，存的还是原话', () async {
      final h = _Harness();
      final out = await h.pipeline.handle(_posted('【招商银行】您尾号1234的卡消费16.00元，商户：财付通-巷口面馆', app: 'com.miui.mms', title: '95555'));
      expect(out.body, contains('· 巷口面馆 ·'));
      expect(out.body, isNot(contains('财付通')));
      expect(h.api.created.single['merchant'], '财付通-巷口面馆');

      h.api
        ..reportDuplicate = true
        ..kept = const KeptPayment(id: 'tx-other', type: 'expense', amountCents: 1700, status: 'confirmed', merchant: '财付通-巷口面馆');
      final again = await h.pipeline.handle(_posted('已支付¥17.00', sec: 60));
      expect(again.body, '账上已经有这一笔（巷口面馆），没有再记');
    });

    test('前后脚到、各自问完 AI 才送：后一条也等前一条存好了，认得出和谁是同一笔', () async {
      final h = _Harness(aiTrigger: AiTrigger.auto);
      h.api.aiHold = Completer<void>();
      final both = [h.pipeline.handle(_posted('已支付¥16.00')), h.pipeline.handle(sms())];
      await pumpEventQueue();
      expect(h.api.created, isEmpty);
      h.api.aiHold!.complete();
      await both.first;
      // 第二条已经在路上了：服务端这时才说它是重复。
      h.api
        ..reportDuplicate = true
        ..kept = kept;
      await both.last;
      expect(h.api.created, hasLength(2));
    });

    test('不是在这台手机上记的那笔：照样只说一句，没有可改的通知', () async {
      final h = _Harness();
      h.api
        ..reportDuplicate = true
        ..kept = const KeptPayment(id: 'tx-other', type: 'expense', amountCents: 1600, status: 'confirmed', merchant: '巷口面馆');
      final out = await h.pipeline.handle(sms());
      expect((out.body, out.first), ('账上已经有这一笔（巷口面馆），没有再记', null));
      expect(h.store.captures, isEmpty);
    });

    test('两头各推一条的，合起来是转账', () async {
      final h = _Harness();
      await h.pipeline.handle(_posted('零钱提现到账 ¥300.00', key: 'a'));
      h.api
        ..reportDuplicate = true
        ..kept = const KeptPayment(id: 'tx-1', type: 'transfer', amountCents: 30000, status: 'confirmed');
      final out = await h.pipeline.handle(_posted('【招商银行】您尾号1234的卡入账300.00元', app: 'com.miui.mms', title: '95555', key: 'b', sec: 5));
      expect(out.first!.title, '微信 ¥300.00 · 转账');
      expect(h.store.captures['cap-1']!.draft.note, '');
    });

    test('断网时改过、还没推上去的那条不动：服务端那份比手上的旧', () async {
      final h = _Harness();
      await h.pipeline.handle(_posted('已支付¥16.00'));
      h.api.throwOnWrites = true;
      await h.pipeline.applyQuickReply('cap-1', '宠物 给猫买粮');
      h.api
        ..reportDuplicate = true
        ..kept = kept;
      final out = await h.pipeline.handle(sms());
      expect((out.decision, out.first), (CaptureDecision.duplicate, null));
      expect(h.store.captures['cap-1']!.draft.note, '给猫买粮');
    });

    test('断网存着的那条，补发时才知道是重复：它的通知已经弹过了，按钮还得管用，记录留着', () async {
      final h = _Harness()..api.throwOnCreate = true;
      final offline = await h.pipeline.handle(sms());
      h.api
        ..throwOnCreate = false
        ..reportDuplicate = true
        ..kept = const KeptPayment(id: 'tx-other', type: 'expense', amountCents: 1600, status: 'confirmed');
      final sent = (await h.pipeline.resend(offline.captureId!))!;
      expect(sent.decision, CaptureDecision.duplicate);
      final record = h.store.captures[offline.captureId]!;
      expect((record.decision, record.transactionId, record.needsRetry), (CaptureDecision.duplicate, 'tx-1', false));
    });

    test('两分钟里付了两次一样的钱：都记，还告诉服务端别并成一笔', () async {
      final h = _Harness();
      await h.pipeline.handle(_posted('微信支付: 已支付¥2.00'));
      final second = await h.pipeline.handle(_posted('[2条]微信支付: 已支付¥2.00', sec: 90));
      expect(second.decision, isNot(CaptureDecision.duplicate));
      expect(h.api.created, hasLength(2));
      expect(h.api.created.first.containsKey('apartFrom'), isFalse);
      expect(h.api.created.last['apartFrom'], ['cap-1']);
    });

    test('先付的那条反而后送到（断网时存着的、AI 想得久的）：也说清楚它不是后来付的那笔', () async {
      final h = _Harness()..api.throwOnCreate = true;
      final first = await h.pipeline.handle(_posted('微信支付: 已支付¥2.00'));
      h.api.throwOnCreate = false;
      await h.pipeline.handle(_posted('[2条]微信支付: 已支付¥2.00', sec: 50));
      await h.pipeline.resend(first.captureId!);
      expect([for (final b in h.api.created) '${b['clientId']} 不是 ${b['apartFrom']}'], ['cap-2 不是 [cap-1]', 'cap-1 不是 [cap-2]']);

      final ai = _Harness(aiTrigger: AiTrigger.auto)..api.aiHold = Completer<void>();
      final slow = ai.pipeline.handle(_posted('微信支付: 已支付¥2.00'));
      final quick = ai.pipeline.handle(_posted('[2条]微信支付: 已支付¥2.00', sec: 9));
      await pumpEventQueue();
      ai.api.aiHold!.complete();
      await Future.wait([slow, quick]);
      expect({for (final b in ai.api.created) '${b['clientId']} 不是 ${b['apartFrom']}'}, {'cap-1 不是 [cap-2]', 'cap-2 不是 [cap-1]'});
    });
  });

  group('服务端存成的样子写回本地', () {
    test('存成已确认、类别换了：通知文案、本地记录都跟着它', () async {
      final h = _Harness(trained: false);
      h.api.stored = (status: 'confirmed', categoryId: 'cat-交通', fundId: 'fund-pet');
      final outcome = await h.pipeline.handle(_didi());
      expect(h.api.created.single['status'], 'pending', reason: '本机没把握');
      expect(outcome.decision, CaptureDecision.recorded);
      expect(outcome.title, contains('交通'));
      final saved = h.store.captures[outcome.captureId]!;
      expect(saved.decision, CaptureDecision.recorded);
      expect(saved.draft.categoryId, 'cat-交通');
      expect(saved.draft.fundId, 'fund-pet');
      expect(saved.draft.status, 'confirmed');
      expect(saved.transactionId, 'tx-1');
      expect(saved.synced, isTrue);
    });

    test('服务端没带这些字段（老版本）：还按本机判断的来', () async {
      final h = _Harness();
      final outcome = await h.pipeline.handle(_didi());
      expect(outcome.decision, CaptureDecision.recorded);
      expect(h.store.captures[outcome.captureId]!.draft.categoryId, 'cat-交通');
    });

    test('断网的那条补发时一样写回', () async {
      final h = _Harness(trained: false)..api.throwOnCreate = true;
      final offline = await h.pipeline.handle(_didi());
      expect(offline.offline, isTrue);
      h.api
        ..throwOnCreate = false
        ..stored = (status: 'confirmed', categoryId: 'cat-交通', fundId: 'fund-public');
      final sent = (await h.pipeline.resend(offline.captureId!))!;
      expect(sent.decision, CaptureDecision.recorded);
      expect(sent.title, contains('交通'));
      expect(sent.transactionId, 'tx-1');
      expect(h.store.captures[offline.captureId]!.draft.categoryId, 'cat-交通');
    });
  });

  group('applyQuickReply', () {
    test('改基金 + 备注 → patch 流水、learn 模型、写回本地', () async {
      final h = _Harness();
      final out = await h.pipeline.handle(_didi());
      final before = h.classifier.fundModel.totalDocs;

      final result = await h.pipeline.applyQuickReply('cap-1', '宠物 给猫买粮');

      expect(h.api.patched, hasLength(1));
      final patch = h.api.patched.single[1] as Map<String, dynamic>;
      expect(h.api.patched.single[0], 'tx-1');
      expect(patch['fundId'], 'fund-pet');
      expect(patch['note'], '给猫买粮');
      expect(patch['status'], 'confirmed');

      final record = h.store.captures['cap-1']!;
      expect(record.draft.fundId, 'fund-pet');
      expect(record.draft.note, '给猫买粮');
      expect(record.draft.status, 'confirmed');

      expect(h.classifier.fundModel.totalDocs, greaterThan(before));
      expect(h.api.learned, isNotEmpty);
      expect(h.api.learned.any((s) => s.fundId == 'fund-pet'), isTrue);
      expect(h.store.models.containsKey(kFundModelKey), isTrue);
      expect(result.title, contains('已更新'));
      expect(result.title, contains('宠物基金')); // 标题里能看到改后的基金
      expect(result.body, startsWith('100% 可信'));
      expect(out.captureId, 'cap-1');
    });

    test('改金额与方向（金额要带「元」或整条就是数字）', () async {
      final h = _Harness();
      await h.pipeline.handle(_didi());
      await h.pipeline.applyQuickReply('cap-1', '收入 50元');
      final draft = h.store.captures['cap-1']!.draft;
      expect(draft.amountCents, 5000);
      expect(draft.type, 'income');
      expect(draft.categoryId, isNull, reason: '原来归在「交通」，收入不能留着支出的类别');
      expect((h.api.patched.single[1] as Map)['amountCents'], 5000);
    });

    test('改类别会把纠正样本喂给类别模型', () async {
      final h = _Harness();
      await h.pipeline.handle(_didi());
      await h.pipeline.applyQuickReply('cap-1', '宠物基金 宠物');
      expect(h.api.learned.any((s) => s.categoryId == 'cat-宠物'), isTrue);
      expect(h.store.models.containsKey(kCategoryModelKey), isTrue);
    });

    test('无法识别的回复 → 不 patch，提示原文', () async {
      final h = _Harness();
      await h.pipeline.handle(_didi());
      final r = await h.pipeline.applyQuickReply('cap-1', '   ');
      expect(h.api.patched, isEmpty);
      expect(r.title, contains('未识别'));
    });

    test('captureId 不存在 → 安全返回', () async {
      final h = _Harness();
      final r = await h.pipeline.applyQuickReply('nope', '宠物');
      expect(r.title, contains('找不到'));
      expect(h.api.patched, isEmpty);
    });
  });

  group('AI 手动复核（快捷回复回「AI」/「再想想」）', () {
    test('手动模式下回「AI」触发一次复核，更新草稿并记一次未命中', () async {
      final h = _Harness(trained: false, aiTrigger: AiTrigger.manual);
      final out = await h.pipeline.handle(_didi());
      expect(out.decision, CaptureDecision.pending);

      h.api.aiResponse = <String, dynamic>{
        'categoryId': 'cat-餐饮',
        'fundId': 'fund-public',
        'confidence': 0.9,
      };
      final result = await h.pipeline.applyQuickReply('cap-1', 'AI');

      expect(h.api.aiCalls, hasLength(1));
      final record = h.store.captures['cap-1']!;
      expect(record.draft.categoryId, 'cat-餐饮');
      expect(record.source, 'ai');
      // 没开「AI 结果可以自动入账」，还是待确认。
      expect(record.draft.status, 'pending');
      expect(result.title, contains('AI 复核'));
    });

    test('回「再想想」等价于回「AI」，且不分大小写', () async {
      final h = _Harness(trained: false, aiTrigger: AiTrigger.manual);
      await h.pipeline.handle(_didi());
      h.api.aiResponse = <String, dynamic>{'categoryId': 'cat-餐饮', 'confidence': 0.9};
      await h.pipeline.applyQuickReply('cap-1', ' 再想想 ');
      expect(h.api.aiCalls, hasLength(1));
    });

    test('自动模式下也能手动叫一次（不是只有手动模式才行）', () async {
      final h = _Harness(trained: false, aiTrigger: AiTrigger.auto);
      await h.pipeline.handle(_didi()); // 没配 aiResponse，自动那次兜底静默失败，留在本地
      h.api.aiResponse = <String, dynamic>{'categoryId': 'cat-餐饮', 'confidence': 0.9};
      await h.pipeline.applyQuickReply('cap-1', 'AI');
      expect(h.store.captures['cap-1']!.draft.categoryId, 'cat-餐饮');
    });

    test('AI 关闭时，回「AI」不触发复核，走普通快捷回复解析（当备注处理）', () async {
      final h = _Harness(); // 默认 off
      await h.pipeline.handle(_didi());
      final result = await h.pipeline.applyQuickReply('cap-1', 'AI');
      expect(h.api.aiCalls, isEmpty);
      expect(h.store.captures['cap-1']!.draft.note, 'AI');
      expect(result.title, contains('已更新'));
    });

    test('AI 没给出结果（渠道没配好/暂时联系不上）：明确提示，草稿不变', () async {
      final h = _Harness(trained: false, aiTrigger: AiTrigger.manual);
      await h.pipeline.handle(_didi());
      final result = await h.pipeline.applyQuickReply('cap-1', 'AI');
      expect(result.title, 'AI 没给出结果');
      expect(h.store.captures['cap-1']!.draft.status, 'pending');
    });
  });

  group('命中率记录', () {
    test('confirm 记一次命中', () async {
      final h = _Harness(trained: false); // reason=default → fallback 桶
      await h.pipeline.handle(_didi());
      expect(h.store.captures['cap-1']!.source, 'fallback');

      await h.pipeline.confirm('cap-1');
      expect(h.pipeline.accuracyStats.sampleCountOf(AccuracySource.fallback), 1);
    });

    test('只改备注/金额，不碰类别基金 → 20 次全记命中', () async {
      final h = _Harness();
      for (var i = 0; i < 20; i++) {
        await h.pipeline.handle(_didi());
        await h.pipeline.applyQuickReply('cap-${i + 1}', '备注$i');
        h.clock = h.clock.add(const Duration(minutes: 11));
      }
      expect(h.pipeline.accuracyStats.hitRateOf(AccuracySource.nb), 1.0);
    });

    test('真的改了基金 → 20 次全记未命中', () async {
      final h = _Harness();
      for (var i = 0; i < 20; i++) {
        await h.pipeline.handle(_didi());
        await h.pipeline.applyQuickReply('cap-${i + 1}', '宠物');
        h.clock = h.clock.add(const Duration(minutes: 11));
      }
      expect(h.pipeline.accuracyStats.hitRateOf(AccuracySource.nb), 0.0);
    });

    test('老数据（source 是空串）不计入任何桶', () async {
      final h = _Harness();
      await h.pipeline.handle(_didi());
      await h.store.saveCapture(h.store.captures['cap-1']!.copyWith(source: ''));
      await h.pipeline.confirm('cap-1');
      for (final s in AccuracySource.values) {
        expect(h.pipeline.accuracyStats.sampleCountOf(s), 0);
      }
    });
  });

  group('转账（服务端要求成对，管线永远不发 transfer）', () {
    test('还款类 → 支出草稿 + 待确认 + 备注；不猜类别，也不去问 AI', () async {
      final h = _Harness(aiTrigger: AiTrigger.auto);
      final out = await h.pipeline.handle(RawNotification(
        packageName: 'com.eg.android.AlipayGphone',
        title: '支付宝',
        text: '花呗还款成功 1,299.00元',
        bigText: '',
        postedAt: DateTime(2026, 9, 10, 9),
      ));
      expect(out.decision, CaptureDecision.pending);
      expect(out.draft!.type, 'expense');
      expect(out.draft!.amountCents, 129900);
      expect(out.draft!.status, 'pending');
      expect(out.draft!.note, kTransferNote);
      expect(out.draft!.confidence, lessThanOrEqualTo(kTransferConfidenceCap));
      expect(out.draft!.categoryId, isNull);
      expect(h.api.aiCalls, isEmpty);
      expect(out.body, contains('疑似转账'));
      expect(h.api.created.single['type'], 'expense');
    });

    test('转入类 → 收入草稿', () async {
      final h = _Harness();
      final out = await h.pipeline.handle(RawNotification(
        packageName: 'com.tencent.mm',
        title: '微信支付',
        text: '零钱通转入成功 ¥300.00',
        bigText: '',
        postedAt: DateTime(2026, 9, 12, 20, 10),
      ));
      expect(out.draft!.type, 'income');
      expect(out.decision, CaptureDecision.pending);
      expect(out.draft!.note, kTransferNote);
    });

    test('「已被接收」是对方收下了我转的钱 → 支出草稿', () async {
      final h = _Harness();
      final out = await h.pipeline.handle(RawNotification(
        packageName: 'com.tencent.mm',
        title: '微信支付',
        text: '转账已被接收 ¥300.00',
        bigText: '',
        postedAt: DateTime(2026, 9, 12, 20, 10),
      ));
      expect(out.draft!.type, 'expense');
      expect(out.decision, CaptureDecision.pending);
    });

    RawNotification repay() => RawNotification(
          packageName: 'com.eg.android.AlipayGphone',
          title: '支付宝',
          text: '花呗还款成功 1,299.00元',
          bigText: '',
          postedAt: DateTime(2026, 9, 10, 9),
        );

    test('入账门槛拉到最低也不自动入账：当成支出，还花呗就把消费又算了一遍', () async {
      final h = _Harness(threshold: 0.5);
      final out = await h.pipeline.handle(repay());
      expect(out.decision, CaptureDecision.pending);
      expect(h.api.created.single['status'], 'pending');
    });

    test('「正确」说不清对的是哪样：什么都不发，请人点开选', () async {
      final h = _Harness();
      await h.pipeline.handle(repay());
      final r = await h.pipeline.confirm('cap-1');
      expect(r.title, '还没改：转账要选从哪到哪');
      expect(r.body, '点击打开处理 · 真花掉了就回类别名');
      expect(h.api.confirmed, isEmpty);
      final record = h.store.captures['cap-1']!;
      expect(record.decision, CaptureDecision.pending);
      expect(record.draft.note, kTransferNote);
    });

    test('只回一句「还信用卡」，或者直说「转账」：也不当成花掉了', () async {
      for (final text in ['还信用卡', '转账', '1299']) {
        final h = _Harness();
        await h.pipeline.handle(repay());
        final r = await h.pipeline.applyQuickReply('cap-1', text);
        expect(r.title, '还没改：转账要选从哪到哪', reason: text);
        expect(h.api.patched, isEmpty, reason: text);
        expect(h.store.captures['cap-1']!.decision, CaptureDecision.pending, reason: text);
      }
    });

    test('平常的一笔回「转账」：通知里选不了账户，不改成一笔存不上的', () async {
      final h = _Harness();
      await h.pipeline.handle(_didi());
      final r = await h.pipeline.applyQuickReply('cap-1', '转账');
      expect(r.title, '还没改：转账要选从哪到哪');
      expect(h.api.patched, isEmpty);
      expect(h.store.captures['cap-1']!.draft.type, 'expense');
    });

    test('回了「支出」或类别名，就是选过了：确认，那句标记也去掉', () async {
      for (final text in ['支出', '餐饮']) {
        final h = _Harness();
        await h.pipeline.handle(repay());
        final r = await h.pipeline.applyQuickReply('cap-1', text);
        expect(r.title, startsWith('已更新'), reason: text);
        expect((h.api.patched.single[1] as Map)['status'], 'confirmed', reason: text);
        final draft = h.store.captures['cap-1']!.draft;
        expect((draft.status, draft.note), ('confirmed', ''), reason: text);
      }
    });

    test('叫 AI 再看一眼：它猜的是类别，照样等人选', () async {
      final h = _Harness(aiTrigger: AiTrigger.manual, aiAutoConfirm: true);
      await h.pipeline.handle(repay());
      h.api.aiResponse = <String, dynamic>{'categoryId': 'cat-餐饮', 'confidence': 0.99};
      await h.pipeline.applyQuickReply('cap-1', 'AI');
      expect((h.api.patched.single[1] as Map).containsKey('status'), isFalse);
      expect(h.store.captures['cap-1']!.decision, CaptureDecision.pending);
    });
  });

  group('接口失败分流', () {
    test('4xx → pending + syncError + 「记账未成功」', () async {
      final h = _Harness();
      h.api.rejectCreate = const CaptureApiException(
          400, 'invalid_transfer', '转账至少要填一对：账户→账户，或基金→基金');
      final out = await h.pipeline.handle(_didi());

      expect(out.decision, CaptureDecision.pending);
      expect(out.title, '记账未成功');
      expect(out.body, contains('转账至少要填一对'));
      expect(out.body, endsWith('点击打开处理'));
      final record = h.store.captures['cap-1']!;
      expect(record.syncError, contains('转账至少要填一对'));
      expect(record.synced, isFalse);
      expect(record.needsRetry, isFalse, reason: '4xx 不该无限重试');
      expect(record.draft.status, 'pending');
    });

    test('5xx 当作临时故障，仍按离线处理并等待重试', () async {
      final h = _Harness();
      h.api.rejectCreate =
          const CaptureApiException(503, 'unavailable', '服务暂时不可用');
      final out = await h.pipeline.handle(_didi());
      expect(out.decision, CaptureDecision.recorded);
      final record = h.store.captures['cap-1']!;
      expect(record.syncError, isNull);
      expect(record.needsRetry, isTrue);
    });

    test('429 限流当作临时故障，等重试', () async {
      final h = _Harness();
      h.api.rejectCreate =
          const CaptureApiException(429, 'rate_limited', '请求太频繁');
      final out = await h.pipeline.handle(_didi());
      expect(out.decision, CaptureDecision.recorded);
      final record = h.store.captures['cap-1']!;
      expect(record.syncError, isNull);
      expect(record.needsRetry, isTrue);
    });

    test('CaptureApiException 的 4xx / 临时故障判定', () {
      const rejected = CaptureApiException(400, 'bad', 'x');
      const limited = CaptureApiException(429, 'rate_limited', 'x');
      const broken = CaptureApiException(503, 'unavailable', 'x');
      expect(rejected.isClientError, isTrue);
      expect(rejected.isTransient, isFalse);
      expect(limited.isClientError, isFalse);
      expect(limited.isTransient, isTrue);
      expect(broken.isTransient, isTrue);
    });

    test('断网 → recorded + 等待 outbox 重试', () async {
      final h = _Harness();
      h.api.throwOnCreate = true;
      final out = await h.pipeline.handle(_didi());
      expect(out.decision, CaptureDecision.recorded);
      final record = h.store.captures['cap-1']!;
      expect(record.transactionId, isNull);
      expect(record.synced, isFalse);
      expect(record.needsRetry, isTrue);
    });

    test('断网时的快捷回复：本地已改、已学，等联网重试', () async {
      final h = _Harness();
      await h.pipeline.handle(_didi());
      h.api.throwOnWrites = true;

      final result = await h.pipeline.applyQuickReply('cap-1', '宠物 给猫买粮');

      final record = h.store.captures['cap-1']!;
      expect(record.draft.fundId, 'fund-pet');
      expect(record.draft.note, '给猫买粮');
      expect(record.draft.status, 'confirmed');
      expect(record.synced, isFalse);
      expect(record.needsRetry, isTrue);
      expect(h.classifier.fundModel.totalDocs, greaterThan(0));
      expect(h.store.models.containsKey(kFundModelKey), isTrue);
      expect(h.api.patched, isEmpty);
      expect(result.title, contains('已更新'));
    });

    test('快捷回复被服务端拒绝：本地保留，文案说清楚', () async {
      final h = _Harness();
      await h.pipeline.handle(_didi());
      h.api.rejectWrites =
          const CaptureApiException(400, 'invalid_amount', '金额必须大于 0');

      final result = await h.pipeline.applyQuickReply('cap-1', '宠物');

      final record = h.store.captures['cap-1']!;
      expect(record.draft.fundId, 'fund-pet', reason: '本地改动不能丢');
      expect(record.syncError, '金额必须大于 0');
      expect(record.needsRetry, isFalse);
      expect(result.title, '改动未同步');
      expect(result.body, contains('金额必须大于 0'));
    });

    test('断网时的确认：本地已确认并学习', () async {
      final h = _Harness(trained: false);
      await h.pipeline.handle(_didi());
      h.api.throwOnWrites = true;
      await h.pipeline.confirm('cap-1');
      final record = h.store.captures['cap-1']!;
      expect(record.draft.status, 'confirmed');
      expect(record.decision, CaptureDecision.recorded);
      expect(record.synced, isFalse);
      expect(h.api.confirmed, isEmpty);
    });
  });

  group('confirm / undo', () {
    test('confirm → 调用 confirm 接口并转为 confirmed', () async {
      final h = _Harness(trained: false);
      final out = await h.pipeline.handle(_didi());
      expect(out.decision, CaptureDecision.pending);

      final r = await h.pipeline.confirm('cap-1');
      expect(h.api.confirmed, <String>['tx-1']);
      expect(h.store.captures['cap-1']!.draft.status, 'confirmed');
      expect(h.store.captures['cap-1']!.decision, CaptureDecision.recorded);
      expect(r.title, contains('已确认'));
    });

    test('undo → 删除流水与本地记录', () async {
      final h = _Harness();
      await h.pipeline.handle(_didi());
      final r = await h.pipeline.undo('cap-1');
      expect(h.api.deleted, <String>['tx-1']);
      expect(h.store.captures, isEmpty);
      expect(r.title, contains('已撤销'));
    });

    test('还没同步就撤销 → 留一条作废墓碑，避免 outbox 把它建出来', () async {
      final h = _Harness();
      h.api.throwOnCreate = true;
      await h.pipeline.handle(_didi());
      expect(h.store.captures['cap-1']!.transactionId, isNull);

      final r = await h.pipeline.undo('cap-1');
      expect(h.api.deleted, isEmpty);
      final tomb = h.store.captures['cap-1']!;
      expect(tomb.decision, CaptureDecision.ignored);
      expect(tomb.needsRetry, isFalse);
      expect(r.title, '已撤销');
      expect(r.body, contains('还没同步'));
    });

    test('删除请求断网 → 本地已撤销，等联网重试', () async {
      final h = _Harness();
      await h.pipeline.handle(_didi());
      h.api.throwOnWrites = true;
      final r = await h.pipeline.undo('cap-1');
      expect(h.api.deleted, isEmpty);
      expect(h.store.captures['cap-1']!.decision, CaptureDecision.ignored);
      expect(r.body, contains('重试'));
    });

    test('undo 后同一通知不再被当作重复', () async {
      final h = _Harness();
      await h.pipeline.handle(_didi());
      await h.pipeline.undo('cap-1');
      h.clock = h.clock.add(const Duration(minutes: 1));
      final again = await h.pipeline.handle(_didi());
      expect(again.decision, CaptureDecision.recorded);
    });
  });

  group('付钱那会儿没问到 AI（断网、登录过期），补传前再问一次', () {
    const answer = <String, dynamic>{'categoryId': 'cat-餐饮', 'fundId': null, 'confidence': 0.9};

    /// 断网时付的，本地不认识这家店。
    Future<_Harness> unasked() async {
      final h = _Harness(trained: false, aiTrigger: AiTrigger.auto, aiAutoConfirm: true)..api.throwOnCreate = true;
      final out = await h.pipeline.handle(_meituan());
      expect((out.offline, out.decision, out.draft!.categoryId), (true, CaptureDecision.pending, null));
      h.api.throwOnCreate = false;
      return h;
    }

    test('这回答上来了：照它的记，够格的直接入账', () async {
      final h = await unasked();
      h.api.aiResponse = answer;
      await h.pipeline.askLate('cap-1');
      final out = (await h.pipeline.resend('cap-1'))!;
      expect((out.decision, out.title), (CaptureDecision.recorded, '支付宝 −¥35.00 · 餐饮 → 家庭公共基金'));
      final sent = h.api.created.single;
      expect((sent['clientId'], sent['categoryId'], sent['status']), ('cap-1', 'cat-餐饮', 'confirmed'));
      expect(h.api.aiCalls, hasLength(2));
      expect(h.api.aiCalls.last, h.api.aiCalls.first, reason: '问的和当时一样');

      await h.pipeline.askLate('cap-1');
      expect(h.api.aiCalls, hasLength(2), reason: '送到了的不用再问');
    });

    test('还是没答上来：照本地的送，不耽误', () async {
      final h = await unasked();
      await h.pipeline.askLate('cap-1');
      final out = (await h.pipeline.resend('cap-1'))!;
      expect((out.decision, out.offline), (CaptureDecision.pending, false));
      expect(h.api.created.single['categoryId'], isNull);
    });

    test('当时就答上来了的，断网也只是没送出去，不用再问', () async {
      final h = _Harness(trained: false, aiTrigger: AiTrigger.auto)
        ..api.aiResponse = answer
        ..api.throwOnCreate = true;
      await h.pipeline.handle(_meituan());
      await h.pipeline.askLate('cap-1');
      expect(h.api.aiCalls, hasLength(1));
    });

    test('撤销了的、人自己挑了类别的：听人的，不问', () async {
      final acts = <Future<Object?> Function(CapturePipeline)>[
        (p) => p.undo('cap-1'),
        (p) => p.applyQuickReply('cap-1', '交通'),
      ];
      for (final act in acts) {
        final h = await unasked();
        h.api
          ..throwOnCreate = true
          ..aiResponse = answer;
        await act(h.pipeline);
        await h.pipeline.askLate('cap-1');
        expect(h.api.aiCalls, hasLength(1));
      }
    });

    test('点了「正确」、只改了金额的，上面写着「未分类」：照他改过的问，只把类别填上', () async {
      final acts = <(String, Future<Object?> Function(CapturePipeline), int, String)>[
        ('正确', (p) => p.confirm('cap-1'), 3500, 'fund-public'),
        ('改金额', (p) => p.applyQuickReply('cap-1', '64.5'), 6450, 'fund-public'),
        ('改板块', (p) => p.applyQuickReply('cap-1', '宠物'), 3500, 'fund-pet'),
      ];
      for (final (name, act, cents, fundId) in acts) {
        final h = await unasked();
        h.api
          ..throwOnCreate = true
          ..aiResponse = {...answer, 'fundId': 'fund-travel'};
        await act(h.pipeline);
        await h.pipeline.askLate('cap-1');
        expect(h.api.aiCalls, hasLength(2), reason: name);
        expect(h.api.aiCalls.last['amountCents'], cents, reason: name);
        h.api.throwOnCreate = false;
        final out = (await h.pipeline.resend('cap-1'))!;
        expect((out.decision, out.isActed, out.draft!.categoryId, out.draft!.amountCents, out.draft!.fundId), (CaptureDecision.recorded, true, 'cat-餐饮', cents, fundId), reason: name);
        expect(out.title, '已更新：支付宝 −¥${formatYuan(cents)} · 餐饮 → ${fundId == 'fund-pet' ? '宠物基金' : '家庭公共基金'}');
        expect(out.body, '100% 可信 · 美团 · 已记入账本');
        // 上一回其实送到了的，服务端认的是旧的那份：类别也得跟着补推
        expect(h.api.patched.single.last, containsPair('categoryId', 'cat-餐饮'), reason: name);
        expect(h.api.patched.single.last, containsPair('status', 'confirmed'), reason: name);
      }
    });

    test('AI 没把握，或者设置里不让它拍板：类别空着，不替人填', () async {
      for (final (auto, sure) in [(true, 0.6), (false, 0.95)]) {
        final h = _Harness(trained: false, aiTrigger: AiTrigger.auto, aiAutoConfirm: auto)..api.throwOnCreate = true;
        await h.pipeline.handle(_meituan());
        await h.pipeline.confirm('cap-1');
        h.api.aiResponse = {...answer, 'confidence': sure};
        await h.pipeline.askLate('cap-1');
        h.api.throwOnCreate = false;
        final out = (await h.pipeline.resend('cap-1'))!;
        expect((out.draft!.categoryId, out.title), (null, '已确认：支付宝 −¥35.00 · 未分类 → 家庭公共基金'));
      }
    });

    test('AI 还在想，人点了「修改」：听人的', () async {
      final h = await unasked();
      h.api
        ..aiResponse = answer
        ..aiHold = Completer<void>()
        ..throwOnCreate = true;
      final late = h.pipeline.askLate('cap-1');
      await h.pipeline.applyQuickReply('cap-1', '交通');
      h.api.aiHold!.complete();
      await late;
      h.api.throwOnCreate = false;
      expect((await h.pipeline.resend('cap-1'))!.draft!.categoryId, 'cat-交通');
    });
  });

  group('流水 id 还没拿到就点了按钮', () {
    /// 记下一条：[lost] 服务端记上了、回应丢了，不然就是压根没送出去。
    Future<_Harness> shown({required bool lost, bool trained = false}) async {
      final h = _Harness(trained: trained);
      lost ? h.api.loseReply = true : h.api.throwOnCreate = true;
      final out = await h.pipeline.handle(_didi());
      expect((out.offline, out.transactionId), (true, null));
      expect(h.store.captures['cap-1']!.mayExist, lost, reason: '说不定已经送到了的，要记着');
      h.api
        ..loseReply = false
        ..throwOnCreate = false;
      return h;
    }

    test('回应丢了又撤销：服务端已经记上的那笔也要删掉', () async {
      final h = await shown(lost: true);
      final r = await h.pipeline.undo('cap-1');
      expect(h.api.deleted, ['tx-1']);
      expect(r.body, '这笔自动记账已删除');
      expect(h.store.captures, isEmpty);
    });

    test('撤销的时候也连不上：先作废，联网后把那边的删掉，不会又冒出来', () async {
      final h = await shown(lost: true);
      h.api.throwOnCreate = true;
      final r = await h.pipeline.undo('cap-1');
      expect((r.title, r.body), ('已撤销', '删除请求会在联网后重试'));
      final waiting = h.store.captures['cap-1']!;
      expect((waiting.decision, waiting.needsUpload), (CaptureDecision.ignored, true));
      expect((await h.pipeline.confirm('cap-1')).title, '找不到这笔自动记账', reason: '撤销了的，别的按钮不管用');

      h.api.throwOnCreate = false;
      final sent = (await h.pipeline.resend('cap-1'))!;
      expect((sent.decision, sent.offline), (CaptureDecision.ignored, false));
      expect(h.api.deleted, ['tx-1']);
      expect(h.store.captures['cap-1']!.needsUpload, isFalse);
    });

    test('撤销了的，服务端说压根不收：那边本来就没有，到此为止', () async {
      final h = await shown(lost: true);
      h.api.rejectCreate = const CaptureApiException(400, 'invalid_amount', '金额不对');
      final r = await h.pipeline.undo('cap-1');
      expect(r.title, '已撤销');
      expect(h.api.deleted, isEmpty);
      expect(h.store.captures['cap-1']?.needsUpload ?? false, isFalse);
    });

    for (final lost in [true, false]) {
      final how = lost ? '回应丢了' : '没送出去';
      test('$how，点「正确」：重发认回来以后，确认也补推上去', () async {
        final h = await shown(lost: lost);
        final r = await h.pipeline.confirm('cap-1');
        expect(r.title, startsWith('已确认：'));
        expect(r.body, endsWith('已记入账本'));
        expect(h.api.confirmed, ['tx-1'], reason: '重发时服务端认的是头一次那份，光重发一遍确认不上');
        final record = h.store.captures['cap-1']!;
        expect((record.decision, record.transactionId, record.owed, record.synced), (CaptureDecision.recorded, 'tx-1', null, true));
      });

      test('$how，回「宠物 给猫买粮」：改动也补推上去', () async {
        final h = await shown(lost: lost);
        await h.pipeline.applyQuickReply('cap-1', '宠物 给猫买粮');
        expect(h.api.patched.single, ['tx-1', {'fundId': 'fund-pet', 'note': '给猫买粮', 'status': 'confirmed'}]);
        expect(h.store.captures['cap-1']!.draft.fundId, 'fund-pet');
      });
    }

    test('点的时候还是连不上：说清楚只存在本地；点过几样都记着，联网后一起补推', () async {
      final h = await shown(lost: false);
      h.api.throwOnCreate = true;
      final ok = await h.pipeline.confirm('cap-1');
      expect(ok.body, endsWith('已存本地，联网后自动同步'));
      await h.pipeline.applyQuickReply('cap-1', '宠物');
      await h.pipeline.applyQuickReply('cap-1', '50元');
      final waiting = CaptureRecord.fromJson(h.store.captures['cap-1']!.toJson());
      expect(waiting.owed, {'fundId': 'fund-pet', 'amountCents': 5000, 'status': 'confirmed'}, reason: '进程被杀也丢不了');

      h.api.throwOnCreate = false;
      final sent = (await h.pipeline.resend('cap-1'))!;
      expect((sent.decision, sent.transactionId), (CaptureDecision.recorded, 'tx-1'));
      expect(h.api.patched.single, ['tx-1', waiting.owed]);
      expect(h.store.captures['cap-1']!.owed, isNull);
    });

    test('补传还在路上就点了：排着队来，后点的不会被补传那份旧的盖掉', () async {
      for (final (button, check) in <(Future<CaptureActionResult> Function(CapturePipeline), void Function(_Harness))>[
        ((p) => p.undo('cap-1'), (h) => expect((h.api.deleted.single, h.store.captures.length), ('tx-1', 0))),
        ((p) => p.confirm('cap-1'), (h) => expect((h.api.confirmed.single, h.store.captures['cap-1']!.decision), ('tx-1', CaptureDecision.recorded))),
        ((p) => p.applyQuickReply('cap-1', '宠物'), (h) => expect((h.api.patched.single[0], h.store.captures['cap-1']!.draft.fundId), ('tx-1', 'fund-pet'))),
      ]) {
        final h = await shown(lost: false);
        h.api.createHold = Completer<void>();
        final resent = h.pipeline.resend('cap-1');
        await pumpEventQueue();
        expect(h.api.created, hasLength(1), reason: '请求到了，回应还在路上');
        final pressed = button(h.pipeline);
        await pumpEventQueue();
        h.api.createHold!.complete();
        await Future.wait([resent, pressed]);
        expect(h.api.created, hasLength(1));
        check(h);
      }
    });

    test('断网时改过，补发时才知道和别的一条是同一笔：改的是留下的那笔，先来的通知也照着说', () async {
      final h = _Harness();
      await h.pipeline.handle(_posted('已支付¥16.00'));
      h.api.throwOnCreate = true;
      await h.pipeline.handle(_posted('【招商银行】您尾号1234的卡消费16.00元，商户：巷口面馆', app: 'com.miui.mms', title: '95555', key: 'sms', sec: 2));
      await h.pipeline.applyQuickReply('cap-2', '宠物 给猫买粮');
      h.api
        ..throwOnCreate = false
        ..reportDuplicate = true
        ..kept = const KeptPayment(id: 'tx-1', type: 'expense', amountCents: 1600, status: 'pending', merchant: '巷口面馆');
      final sent = (await h.pipeline.resend('cap-2'))!;
      expect(sent.decision, CaptureDecision.duplicate);
      expect(h.api.patched.single, ['tx-2', {'fundId': 'fund-pet', 'note': '给猫买粮', 'status': 'confirmed'}], reason: '服务端会落到留下的那笔上');
      expect(sent.first!.decision, CaptureDecision.recorded);
      final first = h.store.captures['cap-1']!.draft;
      expect((first.fundId, first.note, first.merchant), ('fund-pet', '给猫买粮', '巷口面馆'));
    });

    test('服务端出错、不认识的错误：都当说不定已经记上了；限流、登录过期的肯定没有', () async {
      for (final (status, may) in [(500, true), (503, true), (429, false), (401, false)]) {
        final h = _Harness()..api.rejectCreate = CaptureApiException(status, 'x', 'x');
        await h.pipeline.handle(_didi());
        final record = h.store.captures['cap-1']!;
        expect((record.needsUpload, record.mayExist, record.syncError), (true, may, null), reason: '$status');
      }
    });
  });

  test('没存下来（手机满了）：当没看过，这条再来一遍还认', () async {
    final h = _Harness();
    h.store.failNextSave = true;
    await expectLater(h.pipeline.handle(_didi()), throwsA(isA<FileSystemException>()));
    expect(h.store.sightings, isEmpty);
    final again = await h.pipeline.handle(_didi());
    expect((again.decision, h.api.created.length), (CaptureDecision.recorded, 1));
  });

  test('叫 AI 再看一眼要等几秒：这当口来的通知、点的按钮照常走', () async {
    final h = _Harness(trained: false, aiTrigger: AiTrigger.manual);
    await h.pipeline.handle(_didi());
    h.api
      ..aiHold = Completer<void>()
      ..aiResponse = {'categoryId': 'cat-交通', 'fundId': null, 'confidence': 0.9};
    final asked = h.pipeline.applyQuickReply('cap-1', 'AI');
    await pumpEventQueue();
    expect((await h.pipeline.handle(_meituan())).transactionId, 'tx-2');
    await h.pipeline.undo('cap-1');
    h.api.aiHold!.complete();
    expect((await asked).title, '找不到这笔自动记账', reason: '等的工夫撤销了，答案就不用了');
    expect(h.api.patched, isEmpty);
  });

  group('bootstrap', () {
    test('无本地模型时用种子训练并落盘', () async {
      final store = FakeStore();
      final api = FakeApi();
      final pipeline = await CapturePipeline.bootstrap(
        store: store,
        api: api,
        config: const CapturePipelineConfig(memberId: 'member-1'),
        categories: _categories,
        funds: _funds,
        accounts: _accounts,
        defaultFundId: 'fund-public',
        defaultAccountId: 'acc-alipay',
      );
      expect(store.models.containsKey(kCategoryModelKey), isTrue);
      final out = await pipeline.handle(_didi());
      expect(out.draft!.categoryId, 'cat-交通');
    });

    test('已有本地模型时直接复用，不重复种子训练', () async {
      final store = FakeStore();
      final seeded = NaiveBayes.empty();
      // 故意和种子给出不同的答案（滴滴出行 → 购物），且够两类够样本才可信
      seeded.learn(NaiveBayes.tokenize('滴滴出行'), 'cat-购物');
      seeded.learn(NaiveBayes.tokenize('滴滴出行'), 'cat-购物');
      seeded.learn(NaiveBayes.tokenize('美团外卖'), 'cat-其他');
      store.models[kCategoryModelKey] = seeded.toJson();

      final pipeline = await CapturePipeline.bootstrap(
        store: store,
        api: FakeApi(),
        config: const CapturePipelineConfig(memberId: 'member-1'),
        categories: _categories,
        funds: _funds,
        accounts: _accounts,
      );
      final out = await pipeline.handle(_didi());
      expect(out.draft!.categoryId, 'cat-购物');
    });

    test('本地模型里的类别、板块一个都不认得（服务器重建过、换了一家）：照种子重来，等着拉服务端那份', () async {
      NaiveBayes learned(List<String> labels) {
        final model = NaiveBayes.empty()..version = 40;
        for (final label in [...labels, ...labels]) {
          model.learn(NaiveBayes.tokenize('滴滴出行'), label);
        }
        return model;
      }

      Future<FakeStore> boot(List<String> categories, List<String> funds) async {
        final store = FakeStore()
          ..models[kCategoryModelKey] = learned(categories).toJson()
          ..models[kFundModelKey] = learned(funds).toJson();
        final pipeline = await CapturePipeline.bootstrap(
          store: store,
          api: FakeApi(),
          config: const CapturePipelineConfig(memberId: 'member-1'),
          categories: _categories,
          funds: _funds,
          accounts: _accounts,
          defaultFundId: 'fund-public',
        );
        final out = await pipeline.handle(_didi());
        expect((out.draft!.categoryId, out.draft!.fundId, out.decision), ('cat-交通', 'fund-public', CaptureDecision.recorded), reason: '$categories');
        return store;
      }

      final store = await boot(['old-1', 'old-2'], ['old-fund']);
      expect((store.models[kCategoryModelKey]!['version'] as int), 0, reason: '不然要等服务端的版本号追上来才肯换');
    });
  });

  test('LearnSample 的 JSON 与服务端 /model/learn 的字段一致', () async {
    final h = _Harness();
    await h.pipeline.handle(_didi());
    await h.pipeline.applyQuickReply('cap-1', '宠物基金 宠物');

    expect(h.api.learned, hasLength(1));
    final json = h.api.learned.single.toJson();
    expect(json['text'], '滴滴出行'); // 与本地喂模型的是同一份文本
    expect(json['merchant'], '滴滴出行');
    expect(json['direction'], 'expense');
    expect(json.containsKey('channel'), isFalse, reason: '怎么付的，和花在什么上没关系');
    expect(json['amountCents'], 4500);
    expect(json['hour'], 12);
    expect(json['weekday'], 6);
    expect(json['memberId'], 'member-1');
    expect(json['categoryId'], 'cat-宠物');
    expect(json['fundId'], 'fund-pet');
    expect(json.containsKey('tokens'), isFalse, reason: '服务端自己分词');
  });

  test('默认阈值为 0.75', () {
    expect(const CapturePipelineConfig(memberId: 'm').threshold, 0.75);
  });
}
