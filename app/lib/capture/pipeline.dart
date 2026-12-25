import 'dart:math' as math;

import 'accuracy_stats.dart';
import 'capture_types.dart';
import 'classifier.dart';
import 'merchant_memory.dart';
import 'naive_bayes.dart';
import 'parser.dart';
import 'quick_reply.dart';
import 'sightings.dart';
import 'source_profiles.dart';

/// 识别成「转账」时置信度的上限：一定低于默认阈值 0.75，必须人工确认。
const double kTransferConfidenceCap = 0.5;

/// 识别成「转账」时写进草稿的备注。
const String kTransferNote = '疑似转账，请确认类型';

/// 本地模型在 [CaptureStore] 里的键。
const String kCategoryModelKey = 'category';
const String kFundModelKey = 'fund';
const String kAccuracyModelKey = 'accuracy';

/// 一条通知的处理结论。
enum CaptureDecision { recorded, pending, duplicate, ignored }

/// 创建流水的结果。
class CaptureApiResult {
  const CaptureApiResult({
    this.id,
    this.duplicate = false,
    this.status,
    this.categoryId,
    this.fundId,
    this.kept,
  });

  /// `POST /transactions` 的响应。
  factory CaptureApiResult.fromJson(Map<String, dynamic> json) {
    final tx = json['transaction'] as Map?;
    return CaptureApiResult(
      id: tx?['id'] as String?,
      duplicate: json['duplicate'] == true,
      status: tx?['status'] as String?,
      categoryId: tx?['categoryId'] as String?,
      fundId: tx?['fundId'] as String?,
      kept: KeptPayment.fromJson(json['kept']),
    );
  }

  final String? id;

  /// 服务端判定这是重复流水：同一笔钱，别的应用已经说过了。
  final bool duplicate;

  /// 服务端最后存成的样子。它替下周期账单自动记的那笔时，类别、板块、是否确认都跟着那笔走，
  /// 可能和发出去的不一样；通知要照这份说。
  final String? status;
  final String? categoryId;
  final String? fundId;

  /// [duplicate] 时，账上留着的那一笔。
  final KeptPayment? kept;
}

/// 几条通知说的是同一笔钱，账上只留一笔；几家各知道一点（银行知道哪家店，微信知道多少），合起来就是它。
class KeptPayment {
  const KeptPayment({
    required this.id,
    required this.type,
    required this.amountCents,
    required this.status,
    this.merchant = '',
    this.note = '',
    this.categoryId,
    this.fundId,
  });

  final String id;

  /// expense | income | transfer：两头各推一条的，合起来是一笔转账。
  final String type;
  final int amountCents;
  final String status;
  final String merchant;
  final String note;
  final String? categoryId;
  final String? fundId;

  /// 断网时人改过后到的那条（[CaptureRecord.owed]），合起来以后改的就是这一笔。并成了转账的只跟着确认，和服务端一样。
  KeptPayment edited(Map<String, dynamic>? owed) {
    if (owed == null) return this;
    T said<T>(String name, T now) => type == 'transfer' ? now : owed[name] as T? ?? now;
    return KeptPayment(
      id: id,
      type: said('type', type),
      amountCents: said('amountCents', amountCents),
      status: owed['status'] as String? ?? (owed.isEmpty ? 'confirmed' : status),
      merchant: merchant,
      note: said('note', note),
      categoryId: said('categoryId', categoryId),
      fundId: said('fundId', fundId),
    );
  }

  /// 服务端的流水 JSON；老服务端不带，回 null。
  static KeptPayment? fromJson(Object? json) => json is! Map || json['id'] == null
      ? null
      : KeptPayment(
          id: '${json['id']}',
          type: '${json['type'] ?? 'expense'}',
          amountCents: (json['amountCents'] as num?)?.toInt() ?? 0,
          status: '${json['status'] ?? 'pending'}',
          merchant: '${json['merchant'] ?? ''}',
          note: '${json['note'] ?? ''}',
          categoryId: json['categoryId'] as String?,
          fundId: json['fundId'] as String?,
        );
}

/// 请求根本没到（或没等到）服务端。管线把它当作「离线」：本地先留着，稍后重试。
class CaptureNetworkException implements Exception {
  const CaptureNetworkException(this.message, {this.maybeSent = false});

  final String message;

  /// 请求可能已经送到服务端（超时之类），重发靠 clientId 幂等兜底。
  final bool maybeSent;

  @override
  String toString() => 'CaptureNetworkException($message)';
}

/// 服务端明确拒绝（HTTP 4xx/5xx）。管线靠它和 [CaptureNetworkException] 区分「重试有用」和「重试多少次都没用」。
class CaptureApiException implements Exception {
  const CaptureApiException(this.status, this.code, this.message);

  final int status;

  /// 服务端的机器码，如 `invalid_transfer`。
  final String code;

  /// 给人看的中文消息，直接进通知。
  final String message;

  /// 4xx：请求本身有问题，重试只会一直失败。
  ///
  /// 两个例外，请求没毛病，和 5xx 一样归到「临时故障」：429（限流）过一会儿重试就行；
  /// 401（登录过期）重新登录以后再送，这期间的账不能丢。
  bool get isClientError => status >= 400 && status < 500 && status != 401 && status != 429;

  /// 401 / 429 / 5xx：值得重试。
  bool get isTransient => !isClientError;

  @override
  String toString() => 'CaptureApiException($status $code: $message)';
}

/// 一条喂给 `POST /model/learn` 的样本。
///
/// 字段与 `server/src/modules/model.js` 的 `prepare()` 一一对应：服务端拿
/// **原始字段**自己 `tokenize(text, extrasFor(fields))`，所以这里不能发
/// token 列表，`text` 也必须与本地喂给模型的那一份完全一致（[Classifier.modelText]）。
class LearnSample {
  const LearnSample({
    required this.text,
    required this.features,
    this.categoryId,
    this.fundId,
  });

  /// 服务端 `MAX_TEXT`。
  static const int maxTextLength = 500;

  final String text;
  final CaptureFeatures features;
  final String? categoryId;
  final String? fundId;

  bool get isEmpty => categoryId == null && fundId == null;

  Map<String, dynamic> toJson() => <String, dynamic>{
        'text': text.runes.length > maxTextLength
            ? String.fromCharCodes(text.runes.take(maxTextLength))
            : text,
        ...features.toJson(),
        if (categoryId != null) 'categoryId': categoryId,
        if (fundId != null) 'fundId': fundId,
      };
}

/// 本地捕获记录：结果通知的动作（正确/撤销/快捷回复）靠它找回上下文。
class CaptureRecord {
  const CaptureRecord({
    required this.captureId,
    required this.decision,
    required this.draft,
    required this.learnText,
    required this.features,
    required this.createdAt,
    this.transactionId,
    this.synced = false,
    this.syncError,
    this.source = '',
    this.mayExist = false,
    this.owed,
    this.unasked,
  });

  final String captureId;
  final CaptureDecision decision;
  final CaptureDraft draft;

  /// 喂给 NB 的文本（[Classifier.modelText]），纠正时原样回放；看不出花在哪的是空串，不学。
  final String learnText;

  /// 非文本特征，本地展开成 extras、同步时发原始字段。
  final CaptureFeatures features;
  final DateTime createdAt;
  final String? transactionId;

  /// 是否已成功提交到服务端。
  final bool synced;

  /// 服务端明确拒绝的原因（4xx）。非空 = 别再重试，等用户处理。
  final String? syncError;

  /// 这条最初判定用的是哪个 [AccuracySource]（存 `.name`）。
  /// 空串 = 早于这个字段存在的记录，或测试直接构造——不计入命中率统计。
  final String source;

  /// 还没拿到流水 id，但服务端说不定已经记上了：发出去过，没等到回应。撤销时那边的也要删。
  final bool mayExist;

  /// 还没拿到流水 id 的时候人点过什么（PATCH 的写法，空的 = 只点了「正确」），拿到以后补推；没点过是 null。
  /// 光把改好的草稿重发一遍不行：上一次其实送到了的话，服务端认的还是那一份（clientId 幂等）。
  final Map<String, dynamic>? owed;

  /// 该问 AI、还没问到（断网、登录过期、正问着就被系统杀掉）的那条通知，补传前再问（[CapturePipeline.askLate]）。
  final RawNotification? unasked;

  List<String> get extras => features.extras;

  /// outbox 该不该继续重试：没同步成功、且不是被服务端明确拒绝。
  bool get needsRetry => !synced && syncError == null;

  /// 还要把它送去服务端。撤销了的不用送，除非服务端说不定已经有了：得先认回来，才删得掉。
  bool get needsUpload =>
      needsRetry && transactionId == null && (decision != CaptureDecision.ignored || mayExist);

  CaptureRecord copyWith({
    CaptureDecision? decision,
    CaptureDraft? draft,
    String? transactionId,
    bool? synced,
    String? syncError,
    bool clearSyncError = false,
    String? source,
    bool? mayExist,
    Map<String, dynamic>? owed,
    bool clearOwed = false,
    RawNotification? unasked,
  }) =>
      CaptureRecord(
        captureId: captureId,
        decision: decision ?? this.decision,
        draft: draft ?? this.draft,
        learnText: learnText,
        features: features,
        createdAt: createdAt,
        transactionId: transactionId ?? this.transactionId,
        synced: synced ?? this.synced,
        syncError: clearSyncError ? null : (syncError ?? this.syncError),
        source: source ?? this.source,
        mayExist: mayExist ?? this.mayExist,
        owed: clearOwed ? null : (owed ?? this.owed),
        unasked: unasked ?? this.unasked,
      );

  Map<String, dynamic> toJson() => <String, dynamic>{
        'captureId': captureId,
        'decision': decision.name,
        'draft': draft.toJson(),
        'learnText': learnText,
        'features': features.toJson(),
        'createdAt': isoLocal(createdAt),
        if (transactionId != null) 'transactionId': transactionId,
        'synced': synced,
        if (syncError != null) 'syncError': syncError,
        if (source.isNotEmpty) 'source': source,
        if (mayExist) 'mayExist': true,
        if (owed != null) 'owed': owed,
        if (unasked != null && needsUpload) 'unasked': unasked!.toMap(),
      };

  factory CaptureRecord.fromJson(Map<String, dynamic> json) => CaptureRecord(
        captureId: json['captureId'] as String,
        decision: CaptureDecision.values.firstWhere(
          (d) => d.name == json['decision'],
          orElse: () => CaptureDecision.pending,
        ),
        draft: CaptureDraft.fromJson(
            (json['draft'] as Map).cast<String, dynamic>()),
        learnText: (json['learnText'] as String?) ?? '',
        features: CaptureFeatures.fromJson(
            ((json['features'] as Map?) ?? const <String, dynamic>{})
                .cast<String, dynamic>()),
        createdAt: DateTime.parse(json['createdAt'] as String).toLocal(),
        transactionId: json['transactionId'] as String?,
        synced: (json['synced'] as bool?) ?? false,
        syncError: json['syncError'] as String?,
        source: (json['source'] as String?) ?? '',
        mayExist: json['mayExist'] == true,
        owed: (json['owed'] as Map?)?.cast<String, dynamic>(),
        unasked: json['unasked'] is Map ? RawNotification.fromMap(json['unasked'] as Map) : null,
      );
}

/// 本地存储：捕获记录、看过的通知、模型 JSON。
abstract class CaptureStore {
  /// 看过的通知（旧的在前）交给 [visit]，它改了什么就存什么。整个过程排着队：前后脚来的两条，后一条看得见前一条。
  Future<T> withSightings<T>(T Function(List<Sighting> seen) visit);

  Future<void> saveCapture(CaptureRecord record);
  Future<CaptureRecord?> loadCapture(String captureId);
  Future<void> deleteCapture(String captureId);

  /// 这笔流水是哪条捕获记下的；不是在这台手机上记的回 null。
  Future<String?> captureIdForTransaction(String transactionId);
  Future<Map<String, dynamic>?> loadModel(String key);
  Future<void> saveModel(String key, Map<String, dynamic> json);
}

/// 服务端接口（实现方负责 outbox / 重试）。
abstract class CaptureApi {
  Future<CaptureApiResult> createTransaction(Map<String, dynamic> body);
  Future<void> patchTransaction(String id, Map<String, dynamic> patch);
  Future<void> confirmTransaction(String id);
  Future<void> deleteTransaction(String id);

  /// `POST /model/learn`
  Future<void> learn(List<LearnSample> samples);

  /// `POST /ai/classify`，未开启或不可用时返回 null。
  Future<Map<String, dynamic>?> aiClassify(Map<String, dynamic> input);
}

/// 归类要不要问 AI。
enum AiTrigger {
  /// 从不调用 AI 渠道。
  off,

  /// 只标记「可以叫 AI」，等用户在快捷回复里主动要求才真的调用
  /// （见 [CapturePipeline.applyQuickReply]）。
  manual,

  /// 规则没写、这家店也没一直这么记的，都问一声花在了什么上。
  auto,
}

class CapturePipelineConfig {
  const CapturePipelineConfig({
    required this.memberId,
    this.threshold = 0.75,
    this.aiTrigger = AiTrigger.off,
    this.aiAutoConfirm = false,
  });

  /// 记在流水上的成员。
  final String memberId;

  /// ≥ 阈值才自动入账。
  final double threshold;

  /// 要不要调 `/ai/classify`、怎么调。
  final AiTrigger aiTrigger;

  /// AI 给出的结果能不能像本地模型一样参与「够阈值就自动入账」的判断；
  /// 关闭时 AI 的判断永远压进待确认，不管置信度多高。
  final bool aiAutoConfirm;
}

class CaptureOutcome {
  const CaptureOutcome({
    required this.decision,
    required this.title,
    required this.body,
    this.draft,
    this.captureId,
    this.offline = false,
    this.transactionId,
    this.isQuiet = false,
    this.isActed = false,
    this.first,
  });

  final CaptureDecision decision;
  final CaptureDraft? draft;

  /// 还是刚才那条通知，不是又弹了一条：没有新的事，不用写进「最近捕获」。
  final bool isQuiet;

  /// 断网时人点过它的按钮，这会儿连点的也一起推上去了。
  final bool isActed;

  /// [decision] 是 duplicate 时，先来的那条合成以后的样子：它的通知还挂着的话，照这个改。
  final CaptureOutcome? first;

  /// 服务端给这笔流水的 id；送到了才有。通知点开时靠捕获记录去查它，
  /// 粘贴导入页没有通知可点，直接拿它打开那一笔。
  final String? transactionId;

  /// 流水没送到服务端（断网/超时/5xx/429），只在本地留着等重发（[CapturePipeline.resend]）。
  final bool offline;

  /// 结果通知标题，如「支付宝 −¥35.00 · 餐饮 → 家庭公共基金」。
  final String title;

  /// 结果通知正文，如「92% 可信 · 美团 · 点击修改」。
  final String body;

  /// 只有产生了本地捕获记录才有（可对它做 confirm/undo/快捷回复）。
  final String? captureId;
}

/// 通知动作（正确/撤销/快捷回复）的结果，用于更新同一条通知。
class CaptureActionResult {
  const CaptureActionResult({required this.title, required this.body, this.draft});

  final String title;
  final String body;
  final CaptureDraft? draft;
}

/// 通知 → 流水的完整管线。
class CapturePipeline {
  CapturePipeline({
    required this.store,
    required this.api,
    required this.classifier,
    required this.config,
    this.parser = const NotificationParser(),
    this.quickReply = const QuickReplyInterpreter(),
    AccuracyStats? accuracyStats,
    DateTime Function()? now,
    String Function()? idGenerator,
  })  : accuracyStats = accuracyStats ?? AccuracyStats.empty(),
        _now = now ?? DateTime.now,
        _newId = idGenerator ?? newCaptureId;

  final CaptureStore store;
  final CaptureApi api;
  final Classifier classifier;
  final CapturePipelineConfig config;
  final NotificationParser parser;
  final QuickReplyInterpreter quickReply;

  /// 「最近这个来源准不准」，设置页拿它画那块只读小面板。
  final AccuracyStats accuracyStats;
  final DateTime Function() _now;
  final String Function() _newId;

  /// 装配：本地没有模型就用种子训练一份并落盘。
  static Future<CapturePipeline> bootstrap({
    required CaptureStore store,
    required CaptureApi api,
    required CapturePipelineConfig config,
    required List<ClassifierCandidate> categories,
    required List<ClassifierCandidate> funds,
    required List<CaptureAccount> accounts,
    List<CaptureRule> rules = const <CaptureRule>[],
    String? defaultFundId,
    String? defaultAccountId,
    MerchantMemory? memory,
    NotificationParser parser = const NotificationParser(),
    QuickReplyInterpreter quickReply = const QuickReplyInterpreter(),
    DateTime Function()? now,
    String Function()? idGenerator,
  }) async {
    var categoryModel = await _modelOf(store, kCategoryModelKey, categories);
    if (categoryModel == null) {
      categoryModel = NaiveBayes.empty();
      trainSeedCategoryModel(categoryModel, categories);
      await store.saveModel(kCategoryModelKey, categoryModel.toJson());
    }
    final fundModel = await _modelOf(store, kFundModelKey, funds) ?? NaiveBayes.empty();
    final accuracyJson = await store.loadModel(kAccuracyModelKey);
    final accuracyStats = accuracyJson == null
        ? AccuracyStats.empty()
        : AccuracyStats.fromJson(accuracyJson);

    return CapturePipeline(
      store: store,
      api: api,
      classifier: Classifier(
        categoryModel: categoryModel,
        fundModel: fundModel,
        rules: rules,
        categories: categories,
        funds: funds,
        accounts: accounts,
        defaultFundId: defaultFundId,
        defaultAccountId: defaultAccountId,
        memory: memory,
      ),
      config: config,
      parser: parser,
      quickReply: quickReply,
      accuracyStats: accuracyStats,
      now: now,
      idGenerator: idGenerator,
    );
  }

  /// 本地存的模型。里头学过的 [known] 一个都不认得（服务器重建过、换了一家），留着只会答不上来，还挡着服务端那份进来：当没有。
  static Future<NaiveBayes?> _modelOf(CaptureStore store, String key, List<ClassifierCandidate> known) async {
    final json = await store.loadModel(key);
    if (json == null) return null;
    final model = NaiveBayes.fromJson(json);
    final isForeign = !model.isEmpty && known.isNotEmpty && !known.any((c) => model.hasLabel(c.id));
    return isForeign ? null : model;
  }

  // ------------------------------------------------------------ 主流程

  Future<CaptureOutcome> handle(RawNotification notification) async {
    if (notification.isOld) {
      return const CaptureOutcome(decision: CaptureDecision.ignored, title: '已忽略', body: '是以前的短信', isQuiet: true);
    }
    final payment = parser.parse(notification);
    if (!payment.isPayment) {
      return const CaptureOutcome(
        decision: CaptureDecision.ignored,
        title: '已忽略',
        body: '不是支付通知',
      );
    }

    final input = ClassifyInput(
      payment: payment,
      rawText: payment.normalizedText,
      memberId: config.memberId,
    );
    final local = classifier.classify(input);
    final captureId = _newId();
    final now = _now();
    final isPosted = notification.key.isNotEmpty;
    final seen = await store.withSightings((all) => recognize(
          Sighting.of(
            captureId: captureId,
            app: notification.packageName,
            at: isPosted ? notification.postedAt : now,
            said: payment.normalizedText,
            key: notification.key,
            type: payment.type,
            amountCents: payment.amountCents,
            isSummary: notification.isSummary,
            isFresh: notification.isFresh,
            isOwnTime: notification.isOwnTime,
          ),
          all,
        ));
    if (seen.same != null) {
      return CaptureOutcome(
        decision: CaptureDecision.duplicate,
        title: '${_moneyTitle(payment.sourceApp, payment.type, payment.amountCents ?? 0)} · 重复通知',
        body: '刚才已经记过这一条，没有再记',
        isQuiet: seen.isQuiet,
      );
    }

    CaptureRecord recordOf(ClassifyResult result) => _recordOf(notification, input, result, captureId, now, seen.apartFrom);
    _deciding.add(captureId);
    try {
      var record = recordOf(local);
      final isAsking = _shouldAskAi(payment, local);
      if (isAsking) record = record.copyWith(unasked: notification);
      // 问 AI 要等几秒。先存一份：这当口被系统杀掉，联网后也补得上，不会漏记。
      await store.saveCapture(record);
      if (isAsking) {
        final asked = await _askAi(input, local);
        if (asked != null) record = recordOf(asked);
      }
      return await inTurn(() => _send(record));
    } catch (_) {
      // 没存下来（手机满了）：当没看过，这条再来一遍还认。
      await store.withSightings((all) => all.removeWhere((s) => s.captureId == captureId));
      rethrow;
    } finally {
      _deciding.remove(captureId);
    }
  }

  /// 还在归类、马上就要自己送出去的那几条：重发积压的时候先别碰它们（[isDeciding]）。
  static final Set<String> _deciding = <String>{};
  static bool isDeciding(String captureId) => _deciding.contains(captureId);

  /// 正在送的（和排在它后面的）；没人在送是 null。设置一变管线就换一条，所以是大家共用的。
  static Future<void>? _turn;

  /// 往服务端送的、改本地记录的，都排着队一件一件来：
  ///
  ///   · 微信、银行前后脚来，后一条要等前一条存好了，才知道自己和谁是同一笔；
  ///   · 补传断网时记的那条，和人正好点了它的「撤销」「修改」，不能各拿着一份旧的互相盖掉。
  static Future<T> inTurn<T>(Future<T> Function() work) {
    final ahead = _turn;
    final mine = ahead == null ? work() : ahead.then((_) => work());
    final done = mine.then<void>((_) {}, onError: (Object _) {});
    _turn = done;
    done.whenComplete(() {
      if (identical(_turn, done)) _turn = null;
    });
    return mine;
  }

  CaptureRecord _recordOf(
    RawNotification notification,
    ClassifyInput input,
    ClassifyResult result,
    String captureId,
    DateTime now,
    List<String> apartFrom,
  ) {
    final payment = input.payment;
    final suspectedTransfer = payment.direction == PayDirection.transfer;
    // 转账永远不自动入账：服务端要求 transfer 必须成对（账户→账户 或
    // 基金→基金），通知里只看得到单边，硬发只会吃 400 invalid_transfer。
    // 门槛能调到多低都一样：当成支出入了账，还信用卡就把消费又算了一遍。
    final confidence = suspectedTransfer
        ? math.min(result.confidence, kTransferConfidenceCap)
        : result.confidence;
    // AI 的判断默认不能自己拍板：除非显式开了「AI 结果可以自动入账」，
    // 不管这次置信度多高，都要停在待确认等人点头。
    final aiForcedPending = result.reason == 'ai' && !config.aiAutoConfirm;
    final confirmed = !suspectedTransfer &&
        !aiForcedPending &&
        !payment.needsAmount &&
        confidence >= config.threshold;
    return CaptureRecord(
      captureId: captureId,
      decision: confirmed ? CaptureDecision.recorded : CaptureDecision.pending,
      draft: CaptureDraft(
        clientId: captureId,
        type: payment.type,
        amountCents: payment.amountCents ?? 0,
        occurredAt: payment.occurredAt,
        accountId: result.accountId,
        accountGuessed: result.accountGuessed,
        fundId: result.fundId,
        categoryId: result.categoryId,
        memberId: config.memberId,
        merchant: payment.merchant,
        note: suspectedTransfer ? kTransferNote : '',
        source: notification.transactionSource,
        status: confirmed ? 'confirmed' : 'pending',
        confidence: confidence,
        rawText: input.rawText,
        sourceApp: notification.packageName,
        captureId: captureId,
        apartFrom: apartFrom,
      ),
      learnText: Classifier.modelText(input),
      features: CaptureFeatures.of(input),
      createdAt: now,
      source: accuracySourceOfReason(result.reason).name,
      mayExist: true, // 马上就送：送到一半被系统杀掉，就没机会再改这一项了
    );
  }

  /// 送去服务端，把它存成的样子写回本地。没送到的留着，之后用原来的 clientId 再送（[resend]）。
  /// [isShown]：这条已经弹过通知了。
  Future<CaptureOutcome> _send(CaptureRecord record, {bool isShown = false}) async {
    // 送的时候再对一遍：断网时存着的、AI 想得久的，比它晚付的那笔可能先到了。
    final apart = await store.withSightings((seen) => apartFrom(record.captureId, seen));
    final draft = record.draft.copyWith(apartFrom: {...record.draft.apartFrom, ...apart}.take(20).toList());
    // 上一回就说不准送没送到的，这一回连不上，也还是说不准。
    final mayExist = isShown && record.mayExist;
    if (!record.mayExist) await store.saveCapture(record.copyWith(mayExist: true));
    final CaptureApiResult result;
    try {
      result = await api.createTransaction(draft.toJson());
    } catch (e) {
      final after = switch (e) {
        // 服务端没收，重试也没用：交给用户处理；撤销了的正好，那边本来就没有。
        CaptureApiException(isClientError: true) when record.decision == CaptureDecision.ignored =>
          record.copyWith(synced: true, mayExist: false),
        CaptureApiException(isClientError: true, :final message) => record.copyWith(
            decision: CaptureDecision.pending,
            draft: record.draft.copyWith(status: 'pending'),
            syncError: message,
            mayExist: false,
          ),
        // 断网、限流、登录过期、服务端暂时不行：本地先留着，outbox 会重试。
        CaptureNetworkException(:final maybeSent) => record.copyWith(mayExist: mayExist || maybeSent),
        CaptureApiException(:final status) => record.copyWith(mayExist: mayExist || status >= 500),
        _ => record.copyWith(mayExist: true),
      };
      await store.saveCapture(after);
      return outcomeOf(after);
    }
    if (record.decision == CaptureDecision.ignored) {
      // 撤销的时候还没有流水 id，现在认回来了：删掉。
      final gone = await _push(record.copyWith(transactionId: result.id), _erase);
      await store.saveCapture(gone.record);
      return outcomeOf(gone.record);
    }
    if (result.duplicate) return _merged(record, result, isShown: isShown);
    final saved = await _settle(_saved(record, result));
    await store.saveCapture(saved);
    return outcomeOf(saved, acted: record.owed);
  }

  /// 有了流水 id，人先前点过的补推上去。又断网了的由 [api] 那头排队，这里不用再记着。
  Future<CaptureRecord> _settle(CaptureRecord record) async {
    final owed = record.owed;
    if (owed == null) return record;
    final pushed = await _push(record, (id) => owed.isEmpty ? api.confirmTransaction(id) : api.patchTransaction(id, owed));
    return pushed.record.copyWith(clearOwed: true);
  }

  /// 删流水；早就删掉了的也算删成了。
  Future<void> _erase(String id) async {
    try {
      await api.deleteTransaction(id);
    } on CaptureApiException catch (e) {
      if (e.status != 404) rethrow;
    }
  }

  /// 这条本地记录现在该怎么说。[acted] 是断网时人点了什么（PATCH 的写法，空的 = 只点了「正确」），
  /// 现在推上去了：原来写着「联网后自动同步」，换成记好了。
  CaptureOutcome outcomeOf(CaptureRecord record, {Map<String, dynamic>? acted}) {
    final rejected = record.syncError;
    final isPending = record.decision == CaptureDecision.pending;
    final isActed = acted != null && record.synced && !isPending;
    return CaptureOutcome(
      decision: record.decision,
      draft: record.draft,
      captureId: record.captureId,
      title: rejected != null
          ? '记账未成功'
          : '${!isActed ? '' : acted.isEmpty ? '已确认：' : '已更新：'}${_title(record.draft)}',
      body: rejected != null
          ? '$rejected · 点击打开处理'
          : _body(record.draft, pending: isPending, action: isActed ? '已记入账本' : null),
      offline: rejected == null && !record.synced,
      isActed: isActed,
      transactionId: record.transactionId,
    );
  }

  /// 服务端收下了：记下流水 id，类别、板块、是否确认以服务端存的那份为准；人点过的听人的，跟着就补推（[_settle]）。
  static CaptureRecord _saved(CaptureRecord record, CaptureApiResult result) {
    final draft = result.status == null || record.owed != null
        ? record.draft
        : record.draft.copyWith(
            status: result.status,
            categoryId: result.categoryId,
            fundId: result.fundId,
          );
    return record.copyWith(
      decision: _decisionOf(draft),
      draft: draft,
      transactionId: result.id,
      synced: true,
    );
  }

  static CaptureDecision _decisionOf(CaptureDraft draft) =>
      draft.status == 'confirmed' ? CaptureDecision.recorded : CaptureDecision.pending;

  /// 服务端说这笔钱已经记着了：微信、银行、短信各推一条，说的是同一次付款。
  ///
  /// 新来的这条不单独留着 —— 弹过通知的留着，按钮还得管用；先来的那条照合成以后的样子改。
  Future<CaptureOutcome> _merged(CaptureRecord record, CaptureApiResult result, {required bool isShown}) async {
    if (isShown) {
      await store.saveCapture(await _settle(record.copyWith(
        decision: CaptureDecision.duplicate,
        transactionId: result.id,
        synced: true,
      )));
    } else {
      await store.deleteCapture(record.captureId);
    }
    final kept = result.kept?.edited(record.owed);
    final firstId = kept == null ? null : await store.captureIdForTransaction(kept.id);
    var first = firstId == null ? null : await store.loadCapture(firstId);
    // 改过、还没推上去的不动：服务端那份比手上的旧。
    if (first != null && first.synced && first.decision != CaptureDecision.ignored) {
      final draft = first.draft.copyWith(
        type: kept!.type,
        amountCents: kept.amountCents,
        merchant: kept.merchant,
        note: kept.note,
        categoryId: kept.categoryId,
        clearCategory: kept.categoryId == null,
        fundId: kept.fundId,
        status: kept.status,
        // 类别是哪条认出来的，就报哪条的把握；两条说的都不是它（家里别人改过了）就不报。
        confidence: [
          for (final d in [first.draft, record.draft])
            if (d.categoryId == kept.categoryId) d.confidence,
        ].fold<double>(0, math.max),
      );
      first = first.copyWith(draft: draft, decision: _decisionOf(draft));
      await store.saveCapture(first);
    } else {
      first = null;
    }
    final draft = record.draft;
    return CaptureOutcome(
      decision: CaptureDecision.duplicate,
      title: '${_moneyTitle(draft.sourceApp, draft.type, draft.amountCents)} · 同一笔',
      body: first != null
          ? '和「${_sourceName(first.draft.sourceApp)}」说的是同一笔，只记了一次'
          : '账上已经有这一笔${kept == null || kept.merchant.isEmpty ? '' : '（${shopLabel(kept.merchant)}）'}，没有再记',
      first: first == null ? null : outcomeOf(first),
    );
  }

  /// 把 [CaptureOutcome.offline] 的那条用原来的 clientId 再发一次：服务端按它幂等，
  /// 上次其实送到了（超时）也不会记两笔。本地记录已经没了返回 null。
  Future<CaptureOutcome?> resend(String captureId) => inTurn(() async {
        final record = await store.loadCapture(captureId);
        if (record == null) return null;
        // Android 上后台的离线重放可能已经替它补上了。
        return record.needsUpload ? _send(record, isShown: true) : outcomeOf(record);
      });

  /// 离线重放用的 [resend]：轮到它的时候，人点按钮已经顺手送出去了的回 null，那边自己会改通知。
  Future<CaptureOutcome?> resendWaiting(String captureId) => inTurn(() async {
        final record = await store.loadCapture(captureId);
        return record != null && record.needsUpload ? _send(record, isShown: true) : null;
      });

  /// 付钱那会儿没问到 AI 的，补传前按原来那条通知再归一次类。还是没答上来就照本地的送。
  /// 人已经点过按钮的听人的；上面写着「未分类」、他也没挑的，只把类别填上（[_fillCategory]）。
  Future<void> askLate(String captureId) async {
    bool isDue(CaptureRecord? r) => r?.unasked != null && r!.needsUpload && r.decision != CaptureDecision.ignored;
    final record = await store.loadCapture(captureId);
    if (record == null || !isDue(record) || isDeciding(captureId)) return;
    if (record.owed != null) return _fillCategory(record);
    final raw = record.unasked!;
    final payment = parser.parse(raw);
    final input = ClassifyInput(payment: payment, rawText: payment.normalizedText, memberId: config.memberId);
    final asked = await _askAi(input, classifier.classify(input));
    if (asked == null) return;
    await inTurn(() async {
      final now = await store.loadCapture(captureId);
      if (now == null || !isDue(now) || now.owed != null) return;
      final again = _recordOf(raw, input, asked, captureId, now.createdAt, now.draft.apartFrom);
      await store.saveCapture(again.copyWith(mayExist: now.mayExist));
    });
  }

  /// 点了「正确」、改了金额，类别却没人定过：AI 够把握就填上，别的照人说的。不够把握、设置里不让 AI 拍板的，空着等人选。
  Future<void> _fillCategory(CaptureRecord record) async {
    final draft = record.draft;
    if (draft.categoryId != null || !config.aiAutoConfirm) return;
    final answer = await _askAbout(draft);
    final categoryId = answer?['categoryId'] as String?;
    if (categoryId == null || ((answer!['confidence'] as num?) ?? 0) < config.threshold) return;
    await inTurn(() async {
      final now = await store.loadCapture(record.captureId);
      if (now?.owed == null || !now!.needsUpload || now.draft.categoryId != null || now.draft.type != draft.type) return;
      await store.saveCapture(now.copyWith(
        draft: now.draft.copyWith(categoryId: categoryId),
        owed: {
          ...now.owed!,
          'categoryId': categoryId,
          if (now.decision == CaptureDecision.recorded) 'status': 'confirmed',
        },
      ));
    });
  }

  // ------------------------------------------------------------ 问 AI

  /// 人没定过的都问：店名是模型猜的、压根没写店名的。疑似转账要人来选转到哪，AI 帮不上忙；
  /// 店名、金额一样都没有的，问了也没有可看的。
  bool _shouldAskAi(ParsedPayment payment, ClassifyResult local) =>
      config.aiTrigger == AiTrigger.auto &&
      payment.direction != PayDirection.transfer &&
      !local.settled &&
      (!payment.needsAmount || payment.merchant.isNotEmpty);

  /// 拼好候选项打一次 `/ai/classify`；网络/上游出错一律返回 null，
  /// 调用方各自决定「出错了怎么办」——自动路径悄悄保留本地结果，
  /// 手动路径要给用户一句「AI 没回上来」。
  Future<Map<String, dynamic>?> _requestAiClassify({
    required String type,
    required String rawText,
    required String merchant,
    required int? amountCents,
    required DateTime occurredAt,
  }) async {
    try {
      return await api.aiClassify(<String, dynamic>{
        'text': rawText,
        'type': type,
        'merchant': merchant,
        'amountCents': amountCents,
        'occurredAt': isoLocal(occurredAt),
        'categories': <Map<String, String>>[
          for (final c in classifier.categories)
            if (c.fits(type)) <String, String>{'id': c.id, 'name': c.name},
        ],
        'funds': <Map<String, String>>[
          for (final f in classifier.funds)
            <String, String>{'id': f.id, 'name': f.name},
        ],
      });
    } catch (_) {
      return null;
    }
  }

  /// 照这笔现在的样子问：人改过的按改过的。
  Future<Map<String, dynamic>?> _askAbout(CaptureDraft draft) => _requestAiClassify(
        type: draft.type,
        rawText: draft.rawText,
        merchant: draft.merchant,
        amountCents: draft.needsAmount ? null : draft.amountCents,
        occurredAt: draft.occurredAt,
      );

  /// 花在了什么上，听 AI 的：它看得懂店名，也看得见这家人平时这个钟点、这个价位花在哪。
  ///
  ///   · 没答上来（没配渠道、断网、超时）：null，照本地的；
  ///   · 说看不出来：本地猜的留着给人参考，不能自己入账；
  ///   · 和本地说的一样，本地自己也够格：还算本地的 —— 设置里不让 AI 拍板的，不能因为多问了一句反倒要人确认。
  Future<ClassifyResult?> _askAi(ClassifyInput input, ClassifyResult local) async {
    final payment = input.payment;
    final answer = await _requestAiClassify(
      type: payment.type,
      rawText: input.rawText,
      merchant: payment.merchant,
      amountCents: payment.amountCents,
      occurredAt: payment.occurredAt,
    );
    final confidence = (answer?['confidence'] as num?)?.toDouble();
    if (answer == null || confidence == null) return null;
    final categoryId = answer['categoryId'] as String?;
    if (categoryId == null) {
      return local.copyWith(confidence: math.min(local.confidence, kThinModelConfidenceCap));
    }
    final fundId = local.fundSettled ? local.fundId : answer['fundId'] as String? ?? local.fundId;
    final sure = math.min(confidence, payment.parseConfidence);
    final isSame = categoryId == local.categoryId && fundId == local.fundId;
    if (isSame && local.confidence >= math.min(sure, config.threshold)) return local;
    return local.copyWith(categoryId: categoryId, fundId: fundId, confidence: sure, reason: 'ai');
  }

  /// 手动叫一次 AI（快捷回复里回「AI」/「再想想」触发）。它要想好几秒，这当口不占着队，答上来了再排队改。
  Future<CaptureActionResult> _askAgain(String captureId) async {
    final record = await _find(captureId);
    if (record == null) return _notFound();
    // 用户主动要求复核，本身就是在说「这次不太信」——记一次未命中。
    await _recordAccuracy(record, hit: false);

    final answer = await _askAbout(record.draft);
    return inTurn(() => _applyAnswer(captureId, answer));
  }

  Future<CaptureActionResult> _applyAnswer(String captureId, Map<String, dynamic>? answer) async {
    final record = await _find(captureId);
    if (record == null) return _notFound();
    final draft = record.draft;
    if (answer == null) {
      return CaptureActionResult(
        title: 'AI 没给出结果',
        body: '渠道没配好，或者暂时联系不上，稍后再试',
        draft: draft,
      );
    }
    final categoryId = answer['categoryId'] as String?;
    if (categoryId == null) {
      return CaptureActionResult(
        title: 'AI 也看不出来',
        body: '通知里没说花在哪 · 回个类别名就记下了',
        draft: draft,
      );
    }
    final confidence = (answer['confidence'] as num?)?.toDouble() ?? 0.0;
    final fundId = answer['fundId'] as String? ?? draft.fundId;
    // AI 猜得再准，猜的也是类别，不是「这笔算不算花掉了」、花了多少。
    final confirmed = config.aiAutoConfirm && confidence >= config.threshold && draft.note != kTransferNote && !draft.needsAmount;
    final newDraft = draft.copyWith(
      categoryId: categoryId,
      fundId: fundId,
      confidence: confidence,
      status: confirmed ? 'confirmed' : 'pending',
    );
    final patch = <String, dynamic>{
      'categoryId': categoryId,
      'fundId': fundId,
      if (confirmed) 'status': 'confirmed',
    };
    var updated = record.copyWith(
      draft: newDraft,
      decision: confirmed ? CaptureDecision.recorded : CaptureDecision.pending,
      synced: false,
      clearSyncError: true,
      source: AccuracySource.ai.name,
      owed: _owe(record, patch),
    );
    await store.saveCapture(updated);

    final error = await _push(updated, (id) => api.patchTransaction(id, patch));
    updated = error.record;
    await store.saveCapture(updated);
    if (error.message != null) {
      return CaptureActionResult(
        title: 'AI 复核未同步',
        body: '${error.message} · 已存在本地 · 点击打开处理',
        draft: newDraft,
      );
    }

    return CaptureActionResult(
      title: 'AI 复核：${_title(newDraft)}',
      body: _body(
        newDraft,
        pending: !confirmed,
        action: error.ok ? '再次点击可继续修改' : '已存本地，联网后自动同步',
      ),
      draft: newDraft,
    );
  }

  /// 记一次「这个来源准不准」的样本；[CaptureRecord.source] 是空串
  /// （老数据 / 测试直接构造）就什么都不记，不瞎猜桶。
  Future<void> _recordAccuracy(CaptureRecord record, {required bool hit}) async {
    if (record.source.isEmpty) return;
    AccuracySource? source;
    for (final s in AccuracySource.values) {
      if (s.name == record.source) {
        source = s;
        break;
      }
    }
    if (source == null) return;
    accuracyStats.record(source, hit: hit);
    await store.saveModel(kAccuracyModelKey, accuracyStats.toJson());
  }

  // ------------------------------------------------------------ 通知动作

  /// 「修改…」回「AI」或「再想想」（不分大小写）：转去手动叫一次 AI 复核，
  /// 不当普通修改文本解析——这两个字母/三个字凑不成任何候选基金/类别名，
  /// 拦在分词之前处理更干净。
  static final RegExp _aiRecourseRe =
      RegExp(r'^(ai|再想想)$', caseSensitive: false);

  /// 「修改…」的 RemoteInput 文本。
  Future<CaptureActionResult> applyQuickReply(String captureId, String text) =>
      config.aiTrigger != AiTrigger.off && _aiRecourseRe.hasMatch(text.trim())
          ? _askAgain(captureId)
          : inTurn(() => _change(captureId, text));

  /// 「正确」按钮。
  Future<CaptureActionResult> confirm(String captureId) => inTurn(() => _confirm(captureId));

  /// 「撤销」按钮：删流水、删本地记录。同一段文字再贴进来可以重记。
  Future<CaptureActionResult> undo(String captureId) => inTurn(() => _undo(captureId));

  /// 按钮说的是哪条；撤销了的、清理掉了的回 null。
  Future<CaptureRecord?> _find(String captureId) async {
    final record = await store.loadCapture(captureId);
    return record?.decision == CaptureDecision.ignored ? null : record;
  }

  Future<CaptureActionResult> _change(String captureId, String text) async {
    final record = await _find(captureId);
    if (record == null) return _notFound();

    final patch = quickReply.interpret(
      text,
      type: record.draft.type,
      funds: classifier.funds,
      categories: classifier.categories,
    );
    if (patch.isEmpty) {
      return CaptureActionResult(
        title: '未识别的修改',
        body: '可以回复板块名、类别名、金额或备注',
        draft: record.draft,
      );
    }
    final undecided = record.draft.note == kTransferNote && patch.type == null && patch.categoryId == null;
    if (patch.type == 'transfer' || undecided) return _mustChoose(record.draft);

    // 真的碰了类别或基金、且改成不一样的值才算「分类错了」；只改金额/备注/
    // 类型时没提类别基金，没证据说它错，宁可当一次隐性认可，不污染样本。
    final categoryChanged =
        patch.categoryId != null && patch.categoryId != record.draft.categoryId;
    final fundChanged = patch.fundId != null && patch.fundId != record.draft.fundId;
    await _recordAccuracy(record, hit: !(categoryChanged || fundChanged));

    // 通知里没写金额、回的话里也没有：说了的照存，还得等个数目才算数。
    final isDone = !record.draft.needsAmount || patch.amountCents != null;
    final draft = record.draft.copyWith(
      fundId: patch.fundId,
      categoryId: patch.categoryId,
      amountCents: patch.amountCents,
      type: patch.type,
      // 只说了「收入」没说类别：原来那个支出的类别不能留着。
      clearCategory: patch.type != null && classifier.isWrongSide(record.draft.categoryId, patch.type!),
      note: patch.note ?? (record.draft.note == kTransferNote ? '' : null),
      status: isDone ? 'confirmed' : null,
      confidence: isDone ? 1.0 : null,
    );
    final said = <String, dynamic>{...patch.toJson(), if (isDone) 'status': 'confirmed'};
    var updated = record.copyWith(
      draft: draft,
      decision: isDone ? CaptureDecision.recorded : CaptureDecision.pending,
      synced: false,
      clearSyncError: true,
      owed: _owe(record, said),
    );
    // 先落本地、先学：没网也不能把用户的纠正弄丢。
    if (isDone) await _learn(updated);
    await store.saveCapture(updated);

    final error = await _push(updated, (id) => api.patchTransaction(id, said));
    updated = error.record;
    await store.saveCapture(updated);
    if (error.message != null) {
      return CaptureActionResult(
        title: '改动未同步',
        body: '${error.message} · 已存在本地 · 点击打开处理',
        draft: draft,
      );
    }

    if (!isDone) {
      return CaptureActionResult(title: '还差金额', body: _body(draft, pending: true), draft: draft);
    }

    return CaptureActionResult(
      title: '已更新：${_title(draft)}',
      body: _body(
        draft,
        pending: false,
        // 断网 / 5xx：改动已落本地、outbox 会重放，别让用户以为已经同步了。
        action: error.ok ? '再次点击可继续修改' : '已存本地，联网后自动同步',
      ),
      draft: draft,
    );
  }

  Future<CaptureActionResult> _confirm(String captureId) async {
    final record = await _find(captureId);
    if (record == null) return _notFound();
    if (record.draft.note == kTransferNote) return _mustChoose(record.draft);
    if (record.draft.needsAmount) {
      return CaptureActionResult(title: '还没记上：这条没写金额', body: '点击补上金额，或直接回个数', draft: record.draft);
    }
    await _recordAccuracy(record, hit: true);

    final draft = record.draft.copyWith(status: 'confirmed', confidence: 1.0);
    var updated = record.copyWith(
      draft: draft,
      decision: CaptureDecision.recorded,
      synced: false,
      clearSyncError: true,
      owed: _owe(record),
    );
    await _learn(updated);
    await store.saveCapture(updated);

    final error = await _push(updated, api.confirmTransaction);
    updated = error.record;
    await store.saveCapture(updated);
    if (error.message != null) {
      return CaptureActionResult(
        title: '确认未同步',
        body: '${error.message} · 已存在本地 · 点击打开处理',
        draft: draft,
      );
    }

    return CaptureActionResult(
      title: '已确认：${_title(draft)}',
      body: _body(draft, pending: false, action: error.ok ? '已记入账本' : '已存本地，联网后自动同步'),
      draft: draft,
    );
  }

  Future<CaptureActionResult> _undo(String captureId) async {
    final record = await _find(captureId);
    if (record == null) return _notFound();

    // 撤销是用户已经做出的决定，同步失败也不该让这笔「复活」。
    await store.withSightings((seen) {
      for (var i = 0; i < seen.length; i++) {
        if (seen[i].captureId == captureId) seen[i] = seen[i].copyWith(isUndone: true);
      }
    });
    final gone = record.copyWith(
      decision: CaptureDecision.ignored,
      synced: false,
      clearSyncError: true,
      clearOwed: true,
    );
    if (record.transactionId == null && !record.mayExist) {
      // 服务端还没有这笔（离线或被拒）：留一条「已作废」的墓碑，
      // outbox 就不会过一会儿又把它建出来。
      await store.saveCapture(gone.copyWith(synced: true));
      return const CaptureActionResult(title: '已撤销', body: '这笔还没同步，已在本地作废');
    }

    await store.saveCapture(gone);
    final pushed = await _push(gone, _erase);
    if (pushed.ok) {
      await store.deleteCapture(captureId);
      return const CaptureActionResult(title: '已撤销', body: '这笔自动记账已删除');
    }
    await store.saveCapture(pushed.record);
    return pushed.message == null
        ? const CaptureActionResult(title: '已撤销', body: '删除请求会在联网后重试')
        : CaptureActionResult(title: '已撤销（未同步）', body: '${pushed.message} · 点击打开处理');
  }

  /// 人点了什么，流水 id 还没拿到的话先记着（[CaptureRecord.owed]）；拿到了的当场就推，不用记。
  static Map<String, dynamic>? _owe(CaptureRecord record, [Map<String, dynamic> patch = const {}]) =>
      record.transactionId == null ? {...?record.owed, ...patch} : null;

  /// 推一次服务端。
  ///
  /// * 成功 → `ok`，`synced=true`；
  /// * 4xx → `message` 带回中文原因并记进 `syncError`（别再重试）；
  /// * 断网 / 5xx → `ok=false` 且没有 message，`synced=false` 等 outbox 重试；
  /// * 流水还没建（断网时记的）→ 这就再送一次，人点的跟着补推（[_settle]），结果照样是上面三种。
  Future<({CaptureRecord record, String? message, bool ok})> _push(
    CaptureRecord record,
    Future<void> Function(String id) call,
  ) async {
    final id = record.transactionId;
    if (id == null) {
      await _send(record, isShown: true);
      final sent = await store.loadCapture(record.captureId) ?? record;
      return (record: sent, message: sent.syncError, ok: sent.synced);
    }
    try {
      await call(id);
      return (
        record: record.copyWith(synced: true, clearSyncError: true),
        message: null,
        ok: true,
      );
    } on CaptureApiException catch (e) {
      if (!e.isClientError) {
        return (record: record.copyWith(synced: false), message: null, ok: false);
      }
      return (
        record: record.copyWith(synced: false, syncError: e.message),
        message: e.message,
        ok: false,
      );
    } catch (_) {
      return (record: record.copyWith(synced: false), message: null, ok: false);
    }
  }

  CaptureActionResult _notFound() =>
      const CaptureActionResult(title: '找不到这笔自动记账', body: '可能已被撤销或清理');

  /// 转账要选从哪到哪，通知里选不了；「疑似转账」光说一句「对」，也不知道说的是哪样。一样都不改，请人点开选。
  CaptureActionResult _mustChoose(CaptureDraft draft) => CaptureActionResult(
        title: '还没改：转账要选从哪到哪',
        body: '点击打开处理 · 真${draft.type == 'income' ? '收到' : '花掉'}了就回类别名',
        draft: draft,
      );

  /// 用户确认/纠正后的样本：本地模型 + 服务端共享模型都学一份。
  Future<void> _learn(CaptureRecord record) async {
    final categoryId = record.draft.categoryId;
    final fundId = record.draft.fundId;
    if (record.learnText.isEmpty || (categoryId == null && fundId == null)) return;

    classifier.learnRaw(
      rawText: record.learnText,
      extras: record.extras,
      categoryId: categoryId,
      fundId: fundId,
    );
    // 服务端拿原始字段自己分词，所以 text 必须和本地喂模型的是同一份。
    try {
      await api.learn(<LearnSample>[
        LearnSample(
          text: record.learnText,
          features: record.features,
          categoryId: categoryId,
          fundId: fundId,
        ),
      ]);
    } catch (_) {
      // 共享模型晚点再同步，本地已经学到了
    }
    await store.saveModel(kCategoryModelKey, classifier.categoryModel.toJson());
    await store.saveModel(kFundModelKey, classifier.fundModel.toJson());
  }

  // ------------------------------------------------------------ 文案

  /// 通知抬头用**来源**名而不是渠道名：iOS 的三个导入口共用 `share` 渠道，
  /// 但用户看到的应该是「剪贴板」「快捷指令」而不是同一个词。
  String _sourceName(String packageName) =>
      SourceProfile.displayNameOfSource(packageName);

  String _moneyTitle(String sourceApp, String type, int amountCents) => amountCents == 0
      ? '${_sourceName(sourceApp)} · 没写金额'
      : '${_sourceName(sourceApp)} ${_signed(type, amountCents)}';

  String _title(CaptureDraft draft) {
    final money = _moneyTitle(draft.sourceApp, draft.type, draft.amountCents);
    if (draft.type == 'transfer') return '$money · 转账';
    if (draft.needsAmount) return money;
    final fund = _nameOf(classifier.funds, draft.fundId);
    return '$money · ${_nameOf(classifier.categories, draft.categoryId) ?? '未分类'}${fund == null ? '' : ' → $fund'}';
  }

  String _body(CaptureDraft draft, {required bool pending, String? action}) {
    final isTransfer = draft.note == kTransferNote;
    // 等着补一样东西的，直说差什么，不报「0% 可信」。
    final missing = !pending || isTransfer
        ? null
        : draft.needsAmount
            ? '点击补上金额，或直接回个数'
            : draft.categoryId == null
                ? '点击选类别'
                : null;
    return <String>[
      if (missing == null && draft.confidence > 0) '${(draft.confidence * 100).round()}% 可信',
      if (pending) '待确认',
      if (pending && isTransfer) '疑似转账',
      if (draft.merchant.isNotEmpty)
        shopLabel(draft.merchant)
      else if (missing != null && !draft.needsAmount)
        draft.type == 'income' ? '没写是什么钱' : '没写是哪家店',
      action ?? missing ?? '点击修改',
    ].join(' · ');
  }

  String? _nameOf(List<ClassifierCandidate> candidates, String? id) {
    if (id == null) return null;
    for (final c in candidates) {
      if (c.id == id) return c.name;
    }
    return null;
  }

  static String _signed(String type, int amountCents) => switch (type) {
        'income' => '+¥${formatYuan(amountCents)}',
        'transfer' => '¥${formatYuan(amountCents)}',
        _ => '−¥${formatYuan(amountCents)}',
      };
}

/// 分 → 「1,299.00」（金额恒为非负，正负号由调用方按 type 决定）。
String formatYuan(int amountCents) {
  final cents = amountCents.abs();
  final yuan = (cents ~/ 100).toString();
  final frac = (cents % 100).toString().padLeft(2, '0');
  final buf = StringBuffer();
  for (var i = 0; i < yuan.length; i++) {
    if (i > 0 && (yuan.length - i) % 3 == 0) buf.write(',');
    buf.write(yuan[i]);
  }
  return '$buf.$frac';
}

/// 默认 captureId：时间戳 + 随机数，够本地唯一。
String newCaptureId() {
  final rnd = math.Random();
  final a = rnd.nextInt(0xFFFFFFFF).toRadixString(16).padLeft(8, '0');
  final b = rnd.nextInt(0xFFFFFFFF).toRadixString(16).padLeft(8, '0');
  return 'cap-${DateTime.now().millisecondsSinceEpoch.toRadixString(16)}-$a$b';
}
