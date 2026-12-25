import 'dart:math' as math;

import 'capture_types.dart';
import 'merchant_memory.dart';
import 'naive_bayes.dart';
import 'parser.dart';
import 'seed_dataset.dart';
import 'source_profiles.dart';

/// 模型还太薄（单类 / 样本不足）却又必须给个答案时，置信度的上限。
/// 低于默认阈值 0.75 → 一定进待确认，由用户来教。
const double kThinModelConfidenceCap = 0.5;

/// 模型猜类别，把握低于这条线就空着，等人来挑：那多半是错的（小馆 → 育儿），「全部确认」会原样记下。
/// 和导账单同一条线（server/src/modules/imports.js 的 MIN_GUESS）。
const double kMinGuess = 0.2;

/// 可被分类到的候选项（类别或基金）。
class ClassifierCandidate {
  const ClassifierCandidate({
    required this.id,
    required this.name,
    this.aliases = const <String>[],
    this.kind,
  });

  final String id;
  final String name;
  final List<String> aliases;

  /// 支出的类别还是收入的类别（expense | income）；板块不分，是 null。
  final String? kind;

  /// [type] 这种流水能不能归到这里：支出只归支出的类别，收入只归收入的。
  bool fits(String type) => kind == null || kind == type;

  /// 名称 + 别名，长的排前面，匹配时先长后短。
  List<String> get allNames =>
      <String>[name, ...aliases].where((s) => s.isNotEmpty).toList()
        ..sort((a, b) => b.length.compareTo(a.length));
}

/// 一条样本的「非文本特征」。
///
/// 本地把它展开成 extras 喂给 [NaiveBayes]，同步时把**原始字段**发给
/// `POST /model/learn`（服务端用 `nb.extrasFor` 自己再展开一遍）。
/// 两边的取舍规则必须完全一致：`m:`/`dir:`/`mem:` 只在有值时出现，`amt:` 只在
/// 金额非空时出现，`h:`/`wd:` 恒有 —— 与 `server/src/lib/nb.js` 的 `extrasFor` 逐行对应。
///
/// 走哪个钱包、哪家银行付的不算特征：类别说的是花在了什么上，不是怎么付的。
class CaptureFeatures {
  const CaptureFeatures({
    this.merchant = '',
    this.direction = '',
    this.amountCents,
    required this.hour,
    required this.weekday,
    this.memberId = '',
  });

  factory CaptureFeatures.of(ClassifyInput input) {
    final p = input.payment;
    return CaptureFeatures(
      merchant: isNoticeLabel(p.merchant) ? '' : p.merchant,
      // unknown 不是一个特征，发出去只会变成一个谁都有的噪声 token。
      direction:
          p.direction == PayDirection.unknown ? '' : p.direction.name,
      amountCents: p.amountCents,
      hour: p.occurredAt.hour,
      weekday: p.occurredAt.weekday,
      memberId: input.memberId ?? '',
    );
  }

  final String merchant;

  /// expense|income|transfer（unknown 与空串一样，不产生特征）
  final String direction;
  final int? amountCents;
  final int hour;

  /// `DateTime.weekday`，1=周一 … 7=周日（服务端原样接收，不做换算）。
  final int weekday;
  final String memberId;

  List<String> get extras => <String>[
        if (merchant.isNotEmpty) 'm:$merchant',
        if (direction.isNotEmpty) 'dir:$direction',
        if (amountCents != null) 'amt:${Classifier.amountBucket(amountCents!)}',
        'h:$hour',
        'wd:$weekday',
        if (memberId.isNotEmpty) 'mem:$memberId',
      ];

  Map<String, dynamic> toJson() => <String, dynamic>{
        if (merchant.isNotEmpty) 'merchant': merchant,
        if (direction.isNotEmpty) 'direction': direction,
        if (amountCents != null) 'amountCents': amountCents,
        'hour': hour,
        'weekday': weekday,
        if (memberId.isNotEmpty) 'memberId': memberId,
      };

  factory CaptureFeatures.fromJson(Map<String, dynamic> json) =>
      CaptureFeatures(
        merchant: (json['merchant'] as String?) ?? '',
        direction: (json['direction'] as String?) ?? '',
        amountCents: (json['amountCents'] as num?)?.toInt(),
        hour: (json['hour'] as num?)?.toInt() ?? 0,
        weekday: (json['weekday'] as num?)?.toInt() ?? 1,
        memberId: (json['memberId'] as String?) ?? '',
      );
}

class ClassifyInput {
  const ClassifyInput({
    required this.payment,
    required this.rawText,
    this.memberId,
  });

  final ParsedPayment payment;
  final String rawText;
  final String? memberId;
}

class ClassifyResult {
  const ClassifyResult({
    this.categoryId,
    this.fundId,
    this.accountId,
    this.accountGuessed = false,
    required this.confidence,
    required this.reason,
    this.settled = false,
    this.fundSettled = false,
  });

  final String? categoryId;
  final String? fundId;
  final String? accountId;

  /// 账户是照习惯、照哪个应用推的填的：通知里没写，也没有规则说过。
  final bool accountGuessed;
  final double confidence;

  /// `rule:<id>` | `memory` | `nb` | `ai` | `default`
  final String reason;

  /// 类别是人定过的：规则写着，或者这家店一直这么记。不用再问 AI。
  final bool settled;

  /// 板块是人定过的：AI 说的是别的也不改。
  final bool fundSettled;

  ClassifyResult copyWith({
    String? categoryId,
    String? fundId,
    String? accountId,
    double? confidence,
    String? reason,
  }) =>
      ClassifyResult(
        categoryId: categoryId ?? this.categoryId,
        fundId: fundId ?? this.fundId,
        accountId: accountId ?? this.accountId,
        accountGuessed: accountId == null && accountGuessed,
        confidence: confidence ?? this.confidence,
        reason: reason ?? this.reason,
        settled: settled,
        fundSettled: fundSettled,
      );
}

/// 规则 → 商户记忆 → 朴素贝叶斯 → 默认值。
class Classifier {
  Classifier({
    required this.categoryModel,
    required this.fundModel,
    required List<CaptureRule> rules,
    required this.categories,
    required this.funds,
    required this.accounts,
    this.defaultFundId,
    this.defaultAccountId,
    this.memory,
  }) : rules = List<CaptureRule>.unmodifiable(
          <CaptureRule>[...rules]..sort((a, b) {
            final byPriority = b.priority.compareTo(a.priority);
            return byPriority != 0 ? byPriority : a.id.compareTo(b.id);
          }),
        );

  final NaiveBayes categoryModel;
  final NaiveBayes fundModel;

  /// 已按优先级降序排好。
  final List<CaptureRule> rules;
  final List<ClassifierCandidate> categories;
  final List<ClassifierCandidate> funds;
  final List<CaptureAccount> accounts;
  final String? defaultFundId;
  final String? defaultAccountId;

  /// 同一家店以前记在哪；没有（老服务端、还没拉到）就跳过这一步。
  final MerchantMemory? memory;

  /// NB 特征：商户、方向、金额桶、小时、星期、成员。
  static List<String> featureExtras(ClassifyInput input) =>
      CaptureFeatures.of(input).extras;

  /// b0 <10 元、b1 <50、b2 <200、b3 <1000、b4 ≥1000（与 `nb.js` 同一套阈值）。
  static String amountBucket(int amountCents) {
    final n = amountCents.abs();
    if (n < 1000) return 'b0';
    if (n < 5000) return 'b1';
    if (n < 20000) return 'b2';
    if (n < 100000) return 'b3';
    return 'b4';
  }

  /// 这个类别是另一边的：支出挂到「转账收入」、收入挂到「餐饮」。不认得的 id 不算。
  bool isWrongSide(String? categoryId, String type) => categories.any((c) => c.id == categoryId && !c.fits(type));

  ClassifyResult classify(ClassifyInput input) {
    final type = input.payment.type;
    String? categoryId;
    String? fundId;
    String? accountId;
    String? ruleId;

    for (final rule in rules) {
      if (!rule.matches(
        merchant: input.payment.merchant,
        text: input.rawText,
        app: input.payment.sourceApp,
      )) {
        continue;
      }
      ruleId ??= rule.id;
      if (!isWrongSide(rule.categoryId, type)) categoryId ??= rule.categoryId;
      fundId ??= rule.fundId;
      accountId ??= rule.accountId;
    }

    final said = modelText(input);
    // 一个说得清花在哪的字都没有，就不问模型：剩下的几点、多少钱，问出来的只是「平时记得最多的那类」。
    final tokens = said.isEmpty ? const <String>[] : NaiveBayes.tokenize(said, featureExtras(input));
    List<Prediction> ask(NaiveBayes model) =>
        tokens.isNotEmpty && model.isReliable ? model.predict(tokens) : const <Prediction>[];
    // 逐字段置信度：规则给的字段是 1.0（用户自己写的），模型给的字段用后验，
    // 设置里的默认基金不是「猜的」也算 1.0。只有规则钉死了**类别**，
    // 整条才可能满信；规则只指定账户时，低置信的类别照样进待确认。
    var categoryConfidence = categoryId == null ? 0.0 : 1.0;
    var fundConfidence = 1.0;
    var settled = categoryId != null;
    var fundSettled = fundId != null;
    var usedModel = false;
    var usedMemory = false;

    // 这家店以前一直记在哪：都一致就直接信；不一致的只当个参考，模型更有把握时让给模型。
    final habit = _habit(input);
    final trust = habit == null || !habit.stable ? MerchantMemory.unstableConfidence : MerchantMemory.stableConfidence;

    // 薄模型（单类 / 样本不足）的后验没有意义，宁可不分类让用户来确认，
    // 也不能让一个常量分类器把每一笔都「满信」塞进同一个类别/基金。
    if (input.payment.direction == PayDirection.transfer) {
      // 疑似转账等人来选转到哪，没有类别可猜。规则写了的照旧。
      categoryConfidence = 1.0;
    } else if (categoryId == null) {
      final usable = categories.where((c) => c.fits(type)).toList();
      final known = _known(habit?.categoryId, usable);
      final preds = [
        for (final p in ask(categoryModel))
          if (_known(p.label, usable) != null) p,
      ];
      if (known != null && (habit!.stable || preds.isEmpty || preds.first.p <= trust)) {
        categoryId = known;
        categoryConfidence = trust;
        settled = habit.stable;
        usedMemory = true;
      } else if (preds.isNotEmpty) {
        categoryConfidence = preds.first.p;
        if (preds.first.p >= kMinGuess) {
          categoryId = preds.first.label;
          usedModel = true;
        }
      }
    }
    if (fundId == null) {
      final known = _known(habit?.fundId, funds);
      final best = ask(fundModel).take(1);
      final preds = [
        for (final p in best)
          if (_known(p.label, funds) != null) p, // 学的那个板块没了，就当它没说，用默认的
      ];
      if (known != null && (habit!.stable || preds.isEmpty || preds.first.p <= trust)) {
        fundId = known;
        fundConfidence = trust;
        fundSettled = habit.stable;
        usedMemory = true;
      } else if (preds.isNotEmpty) {
        fundId = preds.first.label;
        fundConfidence = preds.first.p;
        usedModel = true;
      } else if (fundModel.isReliable) {
        fundId = defaultFundId;
      } else {
        fundId = defaultFundId;
        if (_thinModelWouldDisagree(fundModel, defaultFundId)) {
          fundConfidence = math.min(fundConfidence, kThinModelConfidenceCap);
        }
      }
    }
    // 账户选错不影响「这笔记得对不对」，不进 min。
    // 说得准的：规则写了的、通知里写着的（卡尾号、关键词）、银行自家 App 推的（说的只会是自家的卡）。
    // 都没有就猜，记忆排在前面：微信付的钱也可能走银行卡，改过一次之后该听记忆的。猜的要跟服务端说一声：
    // 同一笔钱银行也推了一条、或者人自己登记过，账户就听那边的，不会两个账户各扣一次。
    // 猜也不乱猜：写着一张没登记过的卡，就空着，收支照记，哪个余额都不动。
    final ofApp = _accountOfApp(input);
    accountId ??= _accountNamed(input) ?? (input.payment.channel == 'bank_app' ? ofApp : null);
    final accountKnown = accountId != null;
    final usual = accounts.any((a) => a.id == habit?.accountId) ? habit!.accountId : null;
    accountId ??= [usual, ofApp, defaultAccountId].where((id) => id != null && !_ruledOut(id, input.payment)).firstOrNull;

    final confidence = <double>[
      input.payment.parseConfidence,
      categoryConfidence,
      fundConfidence,
    ].reduce(math.min);

    final reasons = <String>[
      if (ruleId != null) 'rule:$ruleId',
      if (usedMemory) 'memory',
      if (usedModel) 'nb',
    ];

    return ClassifyResult(
      categoryId: categoryId,
      fundId: fundId,
      accountId: accountId,
      accountGuessed: !accountKnown && accountId != null,
      confidence: (confidence * 1000).round() / 1000,
      reason: reasons.isEmpty ? 'default' : reasons.join('+'),
      settled: settled,
      fundSettled: fundSettled,
    );
  }

  /// 转账不查：通知里只看得到一头，「以前记在哪个类别」帮不上忙。
  MerchantHabit? _habit(ClassifyInput input) => switch (input.payment.direction) {
    PayDirection.transfer => null,
    PayDirection.income => memory?.find('income', input.payment.merchant),
    _ => memory?.find('expense', input.payment.merchant),
  };

  /// 缓存里的记忆、学过的模型可能比主数据旧：指向的类别 / 板块已经归档、删掉了，或者服务器重建过，就当没有。
  static String? _known(String? id, Iterable<ClassifierCandidate> among) =>
      id != null && among.any((c) => c.id == id) ? id : null;

  /// 薄模型是否「指着另一个地方」。
  ///
  /// 空模型不算：那只是「还没学过」，退回设置里的默认基金是天经地义的，
  /// 不该因此把每一笔都打成待确认。只有一个类别、而且那个类别恰好就是默认
  /// 基金时同理 —— 结果反正一样，没什么可问用户的（单基金家庭就是这种）。
  /// 剩下的情况（学过别的基金、或几条样本分散在多个类）才压低置信度。
  static bool _thinModelWouldDisagree(NaiveBayes model, String? fallbackId) {
    if (model.isEmpty) return false;
    if (model.classCount == 1 &&
        fallbackId != null &&
        model.hasLabel(fallbackId)) {
      return false;
    }
    return true;
  }

  /// 钱包说的转账，点名的银行、信用卡是另一头：「提现到招商银行」「信用卡还款 招商银行(3377)」。
  static bool _namesOtherEnd(ParsedPayment payment) =>
      payment.direction == PayDirection.transfer && SourceProfile.forPackage(payment.sourceApp).isWallet;

  /// 通知里写明的账户：卡尾号 → 文本关键词（由具体到笼统）。
  String? _accountNamed(ClassifyInput input) {
    final otherEnd = _namesOtherEnd(input.payment);
    final tail = input.payment.cardTail;
    if (tail != null) {
      for (final a in accounts) {
        if (a.cardTails.contains(tail) && !(otherEnd && a.kind == 'credit')) return a.id;
      }
    }
    if (otherEnd) return null;
    for (final a in accounts) {
      if (a.keywords.any(input.rawText.contains)) return a.id;
    }
    return null;
  }

  /// 说的是一张卡上的钱（[ParsedPayment.onCard]），就不会是它：钱包余额、现金，登记着别的尾号的卡。
  bool _ruledOut(String accountId, ParsedPayment payment) => payment.onCard && !_namesOtherEnd(payment) && accounts.any((a) =>
      a.id == accountId &&
      (const {'alipay', 'wechat', 'cash'}.contains(a.kind) || (payment.cardTail != null && a.cardTails.isNotEmpty)));

  /// 说好「这个应用的通知都算它」的账户。
  String? _accountOfApp(ClassifyInput input) =>
      accounts.where((a) => a.packages.contains(input.payment.sourceApp)).firstOrNull?.id;

  /// 喂给 NB 的文本：哪家店。
  ///
  /// 没写店名的，只挑原文里说得清花在哪的词（「话费充值」「停车费」「工资」）。整条拿去不行：「支付」「成功」「尾号」
  /// 说的是怎么付的，压得过真正有用的那个词。一个都没有就是空串 —— 不猜，问 AI，再不行等人来挑。
  static String modelText(ClassifyInput input) {
    final payment = input.payment;
    if (!isNoticeLabel(payment.merchant)) return payment.merchant;
    final text = input.rawText.toLowerCase().replaceAll('交通银行', '');
    final words = payment.type == 'income' ? _incomeWords : _expenseWords;
    return words.where(text.contains).join(' ');
  }

  static final Set<String> _incomeWords = _wordsOf(kIncomeSeedCategories.contains);
  static final Set<String> _expenseWords = _wordsOf((c) => c != '其他' && !kIncomeSeedCategories.contains(c));

  static Set<String> _wordsOf(bool Function(String category) isMine) {
    final seeds = kCaptureSeedSamples.where((s) => isMine(s.category)).toList();
    return {
      for (final s in seeds) s.text.toLowerCase(),
      // 类别名也算，得是种子里也只这么用的（「工资」「宠物」）；「医疗险」归在保险，光写着「医疗」就说不准。
      for (final name in kSeedCategoryNames)
        if (seeds.any((s) => s.text.contains(name)) && seeds.every((s) => s.category == name || !s.text.contains(name))) name,
    };
  }

  void learn(ClassifyInput input, {String? categoryId, String? fundId}) =>
      learnRaw(
        rawText: modelText(input),
        extras: featureExtras(input),
        categoryId: categoryId,
        fundId: fundId,
      );

  /// 从本地捕获记录（只存了文本 + extras）回放学习。
  void learnRaw({
    required String rawText,
    required List<String> extras,
    String? categoryId,
    String? fundId,
  }) {
    if (rawText.isEmpty) return;
    final tokens = NaiveBayes.tokenize(rawText, extras);
    if (categoryId != null) categoryModel.learn(tokens, categoryId);
    if (fundId != null) fundModel.learn(tokens, fundId);
  }
}

/// 用种子样本训练类别模型：种子里只有类别名，这里按候选的 name/aliases
/// 映射成 id；映射不到的类别直接跳过（用户删掉的类别不会污染模型）。
void trainSeedCategoryModel(
  NaiveBayes model,
  List<ClassifierCandidate> categories, {
  List<SeedSample> samples = kCaptureSeedSamples,
}) {
  final idByName = <String, String>{};
  for (final c in categories) {
    idByName.putIfAbsent(c.name, () => c.id);
    for (final alias in c.aliases) {
      idByName.putIfAbsent(alias, () => c.id);
    }
  }
  for (final sample in samples) {
    final id = idByName[sample.category];
    if (id == null) continue;
    model.learn(NaiveBayes.tokenize(sample.text), id);
  }
}
