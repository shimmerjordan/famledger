import 'package:famledger/capture/capture_types.dart';
import 'package:famledger/capture/classifier.dart';
import 'package:famledger/capture/merchant_memory.dart';
import 'package:famledger/capture/naive_bayes.dart';
import 'package:famledger/capture/parser.dart';
import 'package:famledger/capture/seed_dataset.dart';
import 'package:flutter_test/flutter_test.dart';

List<ClassifierCandidate> _categories() => kSeedCategoryNames
    .map((n) => ClassifierCandidate(id: 'cat-$n', name: n, kind: kIncomeSeedCategories.contains(n) ? 'income' : 'expense'))
    .toList();

final _funds = <ClassifierCandidate>[
  const ClassifierCandidate(id: 'fund-public', name: '家庭公共基金'),
  const ClassifierCandidate(
      id: 'fund-pet', name: '宠物基金', aliases: <String>['宠物', '猫主子']),
  const ClassifierCandidate(id: 'fund-travel', name: '旅行基金'),
];

ParsedPayment _payment({
  String merchant = '美团',
  PayDirection direction = PayDirection.expense,
  String channel = 'alipay',
  int amountCents = 3500,
  String? cardTail,
  bool fromBank = false,
  String sourceApp = 'com.eg.android.AlipayGphone',
  double parseConfidence = 0.92,
}) =>
    ParsedPayment(
      amountCents: amountCents,
      direction: direction,
      merchant: merchant,
      channel: channel,
      cardTail: cardTail,
      fromBank: fromBank,
      occurredAt: DateTime(2026, 9, 12, 12, 30),
      parseConfidence: parseConfidence,
      isPayment: true,
      sourceApp: sourceApp,
    );

Classifier _classifier({
  List<CaptureRule> rules = const <CaptureRule>[],
  List<CaptureAccount> accounts = const <CaptureAccount>[],
  NaiveBayes? categoryModel,
  NaiveBayes? fundModel,
  String? defaultFundId = 'fund-public',
  String? defaultAccountId = 'acc-default',
  MerchantMemory? memory,
}) =>
    Classifier(
      categoryModel: categoryModel ?? NaiveBayes.empty(),
      fundModel: fundModel ?? NaiveBayes.empty(),
      rules: rules,
      categories: _categories(),
      funds: _funds,
      accounts: accounts,
      defaultFundId: defaultFundId,
      defaultAccountId: defaultAccountId,
      memory: memory,
    );

MerchantMemory _remember({
  String? categoryId = 'cat-餐饮',
  String? fundId = 'fund-pet',
  String? accountId = 'acc-cmb',
  bool stable = true,
}) =>
    MerchantMemory(<MerchantHabit>[
      MerchantHabit(
        key: '美团',
        label: '美团',
        type: 'expense',
        categoryId: categoryId,
        fundId: fundId,
        accountId: accountId,
        currency: 'CNY',
        count: 4,
        stable: stable,
        lastOn: '2026-09-10',
      ),
    ]);

void main() {
  group('种子数据集', () {
    test('至少 300 条且类别齐全', () {
      expect(kCaptureSeedSamples.length, greaterThanOrEqualTo(300));
      expect(kSeedCategoryNames.length, greaterThanOrEqualTo(20));
      for (final name in <String>[
        '餐饮', '交通', '购物', '居家', '水电', '通讯', '医疗', '教育', '育儿',
        '宠物', '娱乐', '人情', '旅行', '保险', '其他',
        '工资', '奖金', '理财', '退款', '转账收入',
      ]) {
        expect(kSeedCategoryNames, contains(name));
        expect(
          kCaptureSeedSamples.where((s) => s.category == name).length,
          greaterThanOrEqualTo(10),
          reason: '$name 样本数',
        );
      }
    });

    test('样本类别全部在类别名单内，且不含 id', () {
      for (final s in kCaptureSeedSamples) {
        expect(kSeedCategoryNames, contains(s.category));
        expect(s.text.trim(), isNotEmpty);
      }
    });

    test('种子训练把类别名映射成候选 id', () {
      final model = NaiveBayes.empty();
      trainSeedCategoryModel(model, _categories());
      expect(model.totalDocs, kCaptureSeedSamples.length);
      final preds = model.predict(NaiveBayes.tokenize('美团外卖'));
      expect(preds.first.label, 'cat-餐饮');
    });

    test('候选别名也能匹配种子类别名', () {
      final model = NaiveBayes.empty();
      trainSeedCategoryModel(model, <ClassifierCandidate>[
        const ClassifierCandidate(
            id: 'c1', name: '吃饭', aliases: <String>['餐饮']),
      ]);
      expect(model.totalDocs,
          kCaptureSeedSamples.where((s) => s.category == '餐饮').length);
      expect(model.predict(NaiveBayes.tokenize('肯德基')).first.label, 'c1');
    });
  });

  group('规则优先', () {
    test('命中规则 → 规则字段满信，整体仍受 parseConfidence 限制', () {
      final c = _classifier(rules: <CaptureRule>[
        const CaptureRule(
          id: 'r1',
          priority: 10,
          field: 'merchant',
          op: 'contains',
          pattern: '美团',
          categoryId: 'cat-餐饮',
          fundId: 'fund-public',
        ),
      ]);
      final r = c.classify(ClassifyInput(
          payment: _payment(), rawText: '你有一笔35.00元的支出，来自美团'));
      expect(r.categoryId, 'cat-餐饮');
      expect(r.fundId, 'fund-public');
      // 类别与基金都由规则钉死（各 1.0），整体取 min(parseConfidence, 1, 1)
      expect(r.confidence, 0.92);
      expect(r.reason, 'rule:r1');
    });

    test('优先级高的规则先命中', () {
      final c = _classifier(rules: <CaptureRule>[
        const CaptureRule(
            id: 'low',
            priority: 1,
            field: 'text',
            op: 'contains',
            pattern: '美团',
            categoryId: 'cat-其他'),
        const CaptureRule(
            id: 'high',
            priority: 99,
            field: 'text',
            op: 'contains',
            pattern: '美团',
            categoryId: 'cat-餐饮'),
      ]);
      final r = c.classify(
          ClassifyInput(payment: _payment(), rawText: '来自美团'));
      expect(r.categoryId, 'cat-餐饮');
      expect(r.reason, 'rule:high');
    });

    test('regex 规则与 app 字段', () {
      final c = _classifier(rules: <CaptureRule>[
        const CaptureRule(
            id: 'rx',
            priority: 5,
            field: 'text',
            op: 'regex',
            pattern: r'地铁|公交',
            categoryId: 'cat-交通'),
        const CaptureRule(
            id: 'app',
            priority: 1,
            field: 'app',
            op: 'contains',
            pattern: 'com.unionpay',
            accountId: 'acc-union'),
      ]);
      expect(
        c
            .classify(ClassifyInput(
                payment: _payment(merchant: ''), rawText: '地铁乘车码扣费 3.00元'))
            .categoryId,
        'cat-交通',
      );
      expect(
        c
            .classify(ClassifyInput(
                payment: _payment(sourceApp: 'com.unionpay'),
                rawText: '消费128.00元'))
            .accountId,
        'acc-union',
      );
    });

    test('只指定账户的规则不会把低置信的类别抬过阈值（逐字段置信度）', () {
      final model = NaiveBayes.empty();
      trainSeedCategoryModel(model, _categories());
      final c = _classifier(
        categoryModel: model,
        rules: <CaptureRule>[
          const CaptureRule(
            id: 'acc-only',
            priority: 10,
            field: 'app',
            op: 'contains',
            pattern: 'com.eg.android.AlipayGphone',
            accountId: 'acc-alipay',
          ),
        ],
      );
      final r = c.classify(ClassifyInput(
          payment: _payment(merchant: '美团'), rawText: '你有一笔35.00元的支出，来自美团'));
      expect(r.accountId, 'acc-alipay');
      expect(r.categoryId, 'cat-餐饮');
      expect(r.confidence, lessThan(0.75), reason: '类别仍然来自低后验的模型');
      expect(r.reason, 'rule:acc-only+nb');
    });

    test('规则钉死类别时才是满信', () {
      final model = NaiveBayes.empty();
      trainSeedCategoryModel(model, _categories());
      final c = _classifier(
        categoryModel: model,
        rules: <CaptureRule>[
          const CaptureRule(
            id: 'cat-rule',
            priority: 10,
            field: 'merchant',
            op: 'contains',
            pattern: '美团',
            categoryId: 'cat-餐饮',
          ),
        ],
      );
      final r = c.classify(ClassifyInput(
          payment: _payment(merchant: '美团'), rawText: '来自美团'));
      expect(r.confidence, 0.92, reason: 'min(parseConfidence, 1.0, 1.0)');
      expect(r.reason, 'rule:cat-rule');
    });

    test('基金模型给出低后验时也会拉低整体置信度', () {
      final categoryModel = NaiveBayes.empty();
      trainSeedCategoryModel(categoryModel, _categories());
      final fundModel = NaiveBayes.empty();
      fundModel.learn(NaiveBayes.tokenize('滴滴出行'), 'fund-public');
      fundModel.learn(NaiveBayes.tokenize('滴滴出行'), 'fund-pet');
      final c = _classifier(
          categoryModel: categoryModel, fundModel: fundModel);
      final r = c.classify(ClassifyInput(
          payment: _payment(merchant: '滴滴出行'),
          rawText: '交易成功 ¥45.00 商户：滴滴出行'));
      expect(r.confidence, lessThanOrEqualTo(0.5), reason: '两个基金五五开');
    });

    test('停用的规则不参与匹配', () {
      final c = _classifier(rules: <CaptureRule>[
        const CaptureRule(
            id: 'off',
            priority: 10,
            field: 'merchant',
            op: 'contains',
            pattern: '美团',
            categoryId: 'cat-餐饮',
            enabled: false),
      ]);
      final r = c.classify(
          ClassifyInput(payment: _payment(), rawText: '来自美团'));
      expect(r.reason, isNot(startsWith('rule:')));
    });
  });

  group('朴素贝叶斯分类', () {
    test('confidence = min(parseConfidence, topP)，reason=nb', () {
      final model = NaiveBayes.empty();
      trainSeedCategoryModel(model, _categories());
      final c = _classifier(categoryModel: model);
      final r = c.classify(ClassifyInput(
        payment: _payment(merchant: '滴滴出行', parseConfidence: 0.92),
        rawText: '交易成功 ¥45.00 商户：滴滴出行',
      ));
      expect(r.categoryId, 'cat-交通');
      expect(r.reason, 'nb');
      // topP≈0.99 → 取 parseConfidence
      expect(r.confidence, 0.92);

      final low = c.classify(ClassifyInput(
        payment: _payment(merchant: '滴滴出行', parseConfidence: 0.3),
        rawText: '交易成功 ¥45.00 商户：滴滴出行',
      ));
      expect(low.confidence, 0.3);
    });

    test('短商户在种子模型下证据不足 → 置信度低（等用户确认后再学）', () {
      final model = NaiveBayes.empty();
      trainSeedCategoryModel(model, _categories());
      final c = _classifier(categoryModel: model);
      final input = ClassifyInput(
          payment: _payment(merchant: '美团'), rawText: '你有一笔35.00元的支出，来自美团');
      final r = c.classify(input);
      expect(r.categoryId, 'cat-餐饮'); // 方向对
      expect(r.confidence, lessThan(0.75)); // 但不足以自动入账
      // 用户确认一次后，同一商户+场景立刻变得笃定
      c.learn(input, categoryId: 'cat-餐饮');
      expect(c.classify(input).confidence, greaterThan(0.9));
    });

    test('空模型 → reason=default，confidence=0，回落默认基金/账户', () {
      final c = _classifier();
      final r = c.classify(
          ClassifyInput(payment: _payment(), rawText: '来自美团'));
      expect(r.categoryId, isNull);
      expect(r.reason, 'default');
      expect(r.confidence, 0.0);
      expect(r.fundId, 'fund-public');
      expect(r.accountId, 'acc-default');
    });

    test('基金模型可独立预测', () {
      final fundModel = NaiveBayes.empty();
      for (var i = 0; i < 5; i++) {
        fundModel.learn(NaiveBayes.tokenize('宠物医院猫粮'), 'fund-pet');
        fundModel.learn(NaiveBayes.tokenize('美团外卖'), 'fund-public');
      }
      final c = _classifier(fundModel: fundModel);
      final r = c.classify(ClassifyInput(
          payment: _payment(merchant: '宠物医院'), rawText: '宠物医院消费200.00元'));
      expect(r.fundId, 'fund-pet');
    });

    test('模型学过、可现在已经没了的类别和板块（删了、归档了、换过库）：不再往上面归', () {
      final categoryModel = NaiveBayes.empty();
      final fundModel = NaiveBayes.empty();
      for (var i = 0; i < 8; i++) {
        categoryModel
          ..learn(NaiveBayes.tokenize('老王面馆'), 'cat-gone')
          ..learn(NaiveBayes.tokenize('宠物医院'), 'cat-宠物');
        fundModel
          ..learn(NaiveBayes.tokenize('老王面馆'), 'fund-gone')
          ..learn(NaiveBayes.tokenize('宠物医院'), 'fund-pet');
      }
      final c = _classifier(categoryModel: categoryModel, fundModel: fundModel);
      final gone = c.classify(ClassifyInput(payment: _payment(merchant: '老王面馆'), rawText: '老王面馆'));
      expect((gone.categoryId, gone.fundId), (null, 'fund-public'));
      expect(gone.confidence, lessThan(0.1), reason: '没归上类，不能自称有把握');
      final here = c.classify(ClassifyInput(payment: _payment(merchant: '宠物医院'), rawText: '宠物医院'));
      expect((here.categoryId, here.fundId), ('cat-宠物', 'fund-pet'));
    });

    test('learn 之后分类结果随之改变', () {
      final model = NaiveBayes.empty();
      trainSeedCategoryModel(model, _categories());
      final c = _classifier(categoryModel: model);
      final input = ClassifyInput(
          payment: _payment(merchant: '张记杂货'), rawText: '向张记杂货付款12.00元');
      // 基金模型要有两个类别才可信（单类模型是常量分类器）
      c.learn(
          ClassifyInput(payment: _payment(merchant: '滴滴出行'), rawText: '滴滴出行'),
          fundId: 'fund-public');
      c.learn(
          ClassifyInput(payment: _payment(merchant: '滴滴出行'), rawText: '滴滴出行'),
          fundId: 'fund-public');
      for (var i = 0; i < 8; i++) {
        c.learn(input, categoryId: 'cat-宠物', fundId: 'fund-pet');
      }
      final r = c.classify(input);
      expect(r.categoryId, 'cat-宠物');
      expect(r.fundId, 'fund-pet');
    });
  });

  test('一成把握的猜测不预填：等人来挑，「全部确认」不会记错', () {
    final model = NaiveBayes.empty();
    trainSeedCategoryModel(model, _categories());
    ClassifyResult read(String shop) => _classifier(categoryModel: model)
        .classify(ClassifyInput(payment: _payment(merchant: shop), rawText: '付款35.00元 $shop'));
    final vague = read('支付宝-巷子里小馆');
    expect((vague.categoryId, vague.confidence < kMinGuess, vague.confidence > 0), (null, true, true));
    expect(read('滴滴出行').categoryId, 'cat-交通');
  });

  group('没写是哪家店：看花在了什么上，不看怎么付的', () {
    late final model = NaiveBayes.empty();
    setUpAll(() => trainSeedCategoryModel(model, _categories()));

    for (final (said, direction, words, category) in [
      ('支付宝 你有一笔12.50元的支出', PayDirection.expense, '', null),
      ('微信支付 已支付¥16.00', PayDirection.expense, '', null),
      ('【交通银行】您尾号1234的卡于12月25日10:01支付35.00元', PayDirection.expense, '', null),
      ('支付宝 话费充值成功 50.00元', PayDirection.expense, '话费充值', 'cat-通讯'),
      ('ETC通行费扣款成功 32.00元', PayDirection.expense, 'etc通行费', 'cat-交通'),
      ('【招商银行】您账户1234入账工资人民币8000.00', PayDirection.income, '工资', 'cat-工资'),
      ('支付宝 退款 35.00元 已到账', PayDirection.income, '退款', 'cat-退款'),
      ('花了35.00元，有其它疑问请联系客服，工资卡也能付', PayDirection.expense, '', null),
    ]) {
      test(said, () {
        final input = ClassifyInput(payment: _payment(merchant: '', direction: direction), rawText: said);
        expect(Classifier.modelText(input), words);
        final r = _classifier(categoryModel: model).classify(input);
        expect(r.categoryId, category);
        if (category == null) expect((r.confidence, r.fundId), (0.0, 'fund-public'));
      });
    }

    test('店名认错成「交易提醒」的（老记录），也当没写', () {
      final input = ClassifyInput(payment: _payment(merchant: '交易提醒'), rawText: '交易提醒 你有一笔12.50元的支出');
      expect(Classifier.modelText(input), '');
    });

    test('改过一次没写店名的，不会带着以后走支付宝的每一笔都跟过去', () {
      final c = _classifier(categoryModel: NaiveBayes.fromJson(model.toJson()));
      final vague = ClassifyInput(payment: _payment(merchant: ''), rawText: '支付宝 你有一笔12.50元的支出');
      final docs = c.categoryModel.totalDocs;
      for (var i = 0; i < 5; i++) {
        c.learn(vague, categoryId: 'cat-宠物', fundId: 'fund-pet');
      }
      expect(c.categoryModel.totalDocs, docs);
      expect((c.classify(vague).categoryId, c.classify(vague).fundId), (null, 'fund-public'));
    });
  });

  group('人定过的，就不用再问 AI', () {
    const rule = CaptureRule(
      id: 'r1', priority: 1, field: 'merchant', op: 'contains', pattern: '美团', categoryId: 'cat-餐饮');
    for (final (what, rules, memory, settled) in [
      ('规则写了类别，板块还能听 AI 的', [rule], null, (true, false)),
      ('这家店一直这么记', <CaptureRule>[], _remember(), (true, true)),
      ('这家店记得不一致', <CaptureRule>[], _remember(stable: false), (false, false)),
      ('模型猜的', <CaptureRule>[], null, (false, false)),
    ]) {
      test(what, () {
        final model = NaiveBayes.empty();
        trainSeedCategoryModel(model, _categories());
        final r = _classifier(rules: rules, memory: memory, categoryModel: model)
            .classify(ClassifyInput(payment: _payment(), rawText: '来自美团'));
        expect((r.settled, r.fundSettled), settled);
        expect((r.copyWith(reason: 'x').settled, r.copyWith(reason: 'x').fundSettled), settled);
      });
    }
  });

  group('支出、收入的类别是两套，只在自己那边里挑', () {
    // 学歪了的模型：凡是「老王」都说是「转账收入」。
    NaiveBayes skewed() {
      final model = NaiveBayes.empty();
      for (var i = 0; i < 30; i++) {
        model.learn(NaiveBayes.tokenize('老王 $i'), 'cat-转账收入');
      }
      for (var i = 0; i < 6; i++) {
        model.learn(NaiveBayes.tokenize('小馆 $i'), 'cat-餐饮');
      }
      return model;
    }

    String? categoryOf(Classifier c, PayDirection direction) => c
        .classify(ClassifyInput(payment: _payment(merchant: '老王', direction: direction), rawText: '招商银行 老王'))
        .categoryId;

    test('模型说得再有把握，花出去的钱也不会归到「转账收入」', () {
      final c = _classifier(categoryModel: skewed());
      expect(categoryOf(c, PayDirection.expense), isNot('cat-转账收入'));
      expect(categoryOf(c, PayDirection.income), 'cat-转账收入');
    });

    test('规则写的是另一边的类别：类别不用，板块、账户照用', () {
      const rule = CaptureRule(
        id: 'r1', priority: 1, field: 'text', op: 'contains', pattern: '招商银行', categoryId: 'cat-餐饮', fundId: 'fund-pet');
      final c = _classifier(rules: const [rule]);
      final r = c.classify(ClassifyInput(payment: _payment(direction: PayDirection.income), rawText: '招商银行 退款入账'));
      expect((r.categoryId, r.fundId), (null, 'fund-pet'));
      expect(categoryOf(c, PayDirection.expense), 'cat-餐饮');
    });

    test('疑似转账等人来选，不猜类别，也不因为没类别就说没把握', () {
      final r = _classifier(categoryModel: skewed())
          .classify(ClassifyInput(payment: _payment(direction: PayDirection.transfer), rawText: '信用卡还款支出2000元'));
      expect((r.categoryId, r.confidence), (null, 0.92));
    });
  });

  group('薄模型不可信（真机：一次纠正后基金模型只剩一个类别）', () {
    ClassifyInput input() => ClassifyInput(
        payment: _payment(merchant: '滴滴出行'),
        rawText: '交易成功 ¥45.00 商户：滴滴出行');

    test('单类基金模型 → 用默认基金，置信度 ≤ 0.5', () {
      final categoryModel = NaiveBayes.empty();
      trainSeedCategoryModel(categoryModel, _categories());
      final fundModel = NaiveBayes.empty();
      // 用户改过一次「宠物基金」，模型从此对任何输入都返回 p=1.0
      fundModel.learn(NaiveBayes.tokenize('宠物医院'), 'fund-pet');
      expect(fundModel.predict(NaiveBayes.tokenize('滴滴出行')).first.p, 1.0);
      expect(fundModel.isReliable, isFalse);

      final c =
          _classifier(categoryModel: categoryModel, fundModel: fundModel);
      final r = c.classify(input());
      expect(r.fundId, 'fund-public', reason: '不能跟着单类模型走');
      expect(r.confidence, lessThanOrEqualTo(kThinModelConfidenceCap));
      expect(r.reason, 'nb', reason: '类别仍来自可信的类别模型');
    });

    test('样本不足（2 类但只有 2 条）也不可信', () {
      final fundModel = NaiveBayes.empty();
      fundModel.learn(NaiveBayes.tokenize('宠物医院'), 'fund-pet');
      fundModel.learn(NaiveBayes.tokenize('滴滴出行'), 'fund-travel');
      expect(fundModel.classCount, 2);
      expect(fundModel.totalDocs, 2);
      expect(fundModel.isReliable, isFalse);

      final categoryModel = NaiveBayes.empty();
      trainSeedCategoryModel(categoryModel, _categories());
      final r = _classifier(categoryModel: categoryModel, fundModel: fundModel)
          .classify(input());
      expect(r.fundId, 'fund-public');
      expect(r.confidence, lessThanOrEqualTo(kThinModelConfidenceCap));
    });

    test('两个类别 + 足够样本 → 正常用后验', () {
      final categoryModel = NaiveBayes.empty();
      trainSeedCategoryModel(categoryModel, _categories());
      final fundModel = NaiveBayes.empty();
      fundModel.learn(NaiveBayes.tokenize('滴滴出行'), 'fund-travel');
      fundModel.learn(NaiveBayes.tokenize('滴滴出行'), 'fund-travel');
      fundModel.learn(NaiveBayes.tokenize('宠物医院猫粮'), 'fund-pet');
      expect(fundModel.isReliable, isTrue);

      final r = _classifier(categoryModel: categoryModel, fundModel: fundModel)
          .classify(input());
      expect(r.fundId, 'fund-travel');
      expect(r.confidence, greaterThan(kThinModelConfidenceCap));
    });

    test('单基金家庭：薄模型指向的就是默认基金 → 不压低置信度', () {
      final categoryModel = NaiveBayes.empty();
      trainSeedCategoryModel(categoryModel, _categories());
      final fundModel = NaiveBayes.empty();
      fundModel.learn(NaiveBayes.tokenize('滴滴出行'), 'fund-public');
      expect(fundModel.isReliable, isFalse);

      final r = _classifier(categoryModel: categoryModel, fundModel: fundModel)
          .classify(input());
      expect(r.fundId, 'fund-public');
      expect(r.confidence, 0.92, reason: '结果和默认值一样，没什么可问用户的');
    });

    test('空基金模型仍然直接用默认基金（不是「不可信」，是「还没学过」）', () {
      final categoryModel = NaiveBayes.empty();
      trainSeedCategoryModel(categoryModel, _categories());
      final r = _classifier(categoryModel: categoryModel).classify(input());
      expect(r.fundId, 'fund-public');
      expect(r.confidence, 0.92);
    });

    test('薄类别模型 → 不给类别，整条进待确认', () {
      final categoryModel = NaiveBayes.empty();
      categoryModel.learn(NaiveBayes.tokenize('滴滴出行'), 'cat-交通');
      expect(categoryModel.predict(NaiveBayes.tokenize('宠物医院')).first.p, 1.0);

      final r = _classifier(categoryModel: categoryModel).classify(input());
      expect(r.categoryId, isNull);
      expect(r.confidence, 0.0);
      expect(r.reason, 'default');
    });

    test('规则仍然压得住薄模型', () {
      final categoryModel = NaiveBayes.empty();
      categoryModel.learn(NaiveBayes.tokenize('宠物医院'), 'cat-宠物');
      final c = _classifier(
        categoryModel: categoryModel,
        rules: <CaptureRule>[
          const CaptureRule(
              id: 'r-taxi',
              priority: 5,
              field: 'merchant',
              op: 'contains',
              pattern: '滴滴',
              categoryId: 'cat-交通'),
        ],
      );
      final r = c.classify(input());
      expect(r.categoryId, 'cat-交通');
      expect(r.confidence, 0.92);
      expect(r.reason, 'rule:r-taxi');
    });
  });

  group('商户记忆', () {
    const cmb = CaptureAccount(id: 'acc-cmb', name: '招行信用卡', kind: 'credit');
    ClassifyInput input([ParsedPayment? p]) =>
        ClassifyInput(payment: p ?? _payment(), rawText: '消费35.00元');

    /// 一个很有把握的模型：美团 = 购物。
    NaiveBayes shopping() {
      final nb = NaiveBayes.empty();
      final said = NaiveBayes.tokenize(Classifier.modelText(input()), Classifier.featureExtras(input()));
      for (var i = 0; i < 12; i++) {
        nb.learn(said, 'cat-购物');
        nb.learn(NaiveBayes.tokenize('别家小店$i', const <String>[]), 'cat-餐饮');
      }
      return nb;
    }

    test('同一家店一直记在一处：类别、板块、账户都照旧，把握 0.9', () {
      final r = _classifier(memory: _remember(), accounts: const [cmb]).classify(input());
      expect(r.categoryId, 'cat-餐饮');
      expect(r.fundId, 'fund-pet');
      expect(r.accountId, 'acc-cmb');
      expect(r.confidence, closeTo(0.9, 1e-9));
      expect(r.reason, 'memory');
    });

    test('用户规则在它前面；规则没说的那一半还由它补', () {
      final r = _classifier(
        memory: _remember(),
        rules: const <CaptureRule>[
          CaptureRule(
            id: 'r1',
            priority: 10,
            field: 'merchant',
            op: 'contains',
            pattern: '美团',
            categoryId: 'cat-居家',
          ),
        ],
      ).classify(input());
      expect(r.categoryId, 'cat-居家');
      expect(r.fundId, 'fund-pet');
      expect(r.reason, 'rule:r1+memory');
    });

    test('稳定的记忆盖过模型；记得不一致的，模型更有把握就让给模型', () {
      final model = shopping();
      final r = _classifier(memory: _remember(), categoryModel: model).classify(input());
      expect(r.categoryId, 'cat-餐饮');
      final shaky =
          _classifier(memory: _remember(stable: false), categoryModel: model).classify(input());
      expect(shaky.categoryId, 'cat-购物');
      expect(shaky.reason, contains('nb'));
    });

    test('记得不一致又没有模型可问：给出最像的那个，但把握只有 0.6，进待确认', () {
      final r = _classifier(memory: _remember(stable: false)).classify(input());
      expect(r.categoryId, 'cat-餐饮');
      expect(r.confidence, closeTo(0.6, 1e-9));
    });

    test('记忆指着的类别 / 板块 / 账户已经没了：当没记住', () {
      final r = _classifier(
        memory: _remember(categoryId: 'cat-gone', fundId: 'fund-gone', accountId: 'acc-gone'),
        accounts: const [cmb],
      ).classify(input());
      expect(r.categoryId, isNull);
      expect(r.fundId, 'fund-public');
      expect(r.accountId, 'acc-default');
    });

    test('通知里写明的卡比「上次用的卡」准，只知道是哪个应用就听记忆的；方向不同、转账不查', () {
      const alipay = CaptureAccount(
        id: 'acc-alipay',
        name: '支付宝余额',
        kind: 'alipay',
        matchHints: <String, dynamic>{
          'packages': <String>['com.eg.android.AlipayGphone'],
          'cardTails': <String>['8888'],
        },
      );
      final c = _classifier(memory: _remember(), accounts: const [cmb, alipay]);
      expect(c.classify(input(_payment(cardTail: '8888'))).accountId, 'acc-alipay');
      expect(c.classify(input()).accountId, 'acc-cmb');
      expect(_classifier(accounts: const [cmb, alipay]).classify(input()).accountId, 'acc-alipay');
      expect(c.classify(input(_payment(direction: PayDirection.income))).categoryId, isNull);
      expect(c.classify(input(_payment(direction: PayDirection.transfer))).categoryId, isNull);
    });
  });

  group('账户匹配', () {
    final accounts = <CaptureAccount>[
      const CaptureAccount(
        id: 'acc-cmb',
        name: '招行信用卡',
        kind: 'credit',
        matchHints: <String, dynamic>{
          'cardTails': <String>['1234'],
          'keywords': <String>['招商银行'],
          'packages': <String>['cmb.pb'],
        },
      ),
      const CaptureAccount(
        id: 'acc-alipay',
        name: '支付宝余额',
        kind: 'wallet',
        matchHints: <String, dynamic>{
          'packages': <String>['com.eg.android.AlipayGphone'],
        },
      ),
    ];

    for (final (what, payment, text, account, guessed) in [
      ('写着卡尾号', _payment(cardTail: '1234', sourceApp: 'com.miui.mms'), '【招商银行】您尾号1234的信用卡消费35.00元', 'acc-cmb', false),
      ('写着关键词', _payment(sourceApp: 'com.miui.mms'), '【招商银行】消费35.00元', 'acc-cmb', false),
      ('银行自家 App 推的：说的只会是自家的卡', _payment(sourceApp: 'cmb.pb', channel: 'bank_app'), '消费35.00元', 'acc-cmb', false),
      ('支付宝推的：也可能走的绑卡，只算猜的', _payment(), '你有一笔35.00元的支出，来自美团', 'acc-alipay', true),
      ('支付宝说的转账，点名的银行是另一头', _payment(direction: PayDirection.transfer), '提现到招商银行35.00元', 'acc-alipay', true),
      ('什么都没写：默认账户，也是猜的', _payment(sourceApp: 'com.foo'), '消费35.00元', 'acc-default', true),
    ]) {
      test(what, () {
        final r = _classifier(accounts: accounts).classify(ClassifyInput(payment: payment, rawText: text));
        expect((r.accountId, r.accountGuessed), (account, guessed));
      });
    }

    group('说的是一张没登记过的卡：猜也不猜到不可能的头上', () {
      const cards = [
        CaptureAccount(id: 'acc-card', name: '招行', kind: 'bank', matchHints: {'cardTails': ['8021']}),
        CaptureAccount(id: 'acc-credit', name: '信用卡', kind: 'credit', matchHints: {'cardTails': ['3377']}),
        CaptureAccount(id: 'acc-alipay', name: '支付宝', kind: 'alipay', matchHints: {'packages': ['com.eg.android.AlipayGphone']}),
        CaptureAccount(id: 'acc-cash', name: '现金', kind: 'cash'),
        CaptureAccount(id: 'acc-salary', name: '工资卡', kind: 'bank'),
      ];
      final sms = _payment(cardTail: '5678', fromBank: true, channel: 'bank_sms', sourceApp: 'com.miui.mms');
      for (final (what, payment, fallback, usual, account) in [
        ('默认账户是支付宝：不是它，空着', sms, 'acc-alipay', null, null),
        ('这家店以前都从支付宝付：这回不是', sms, null, _remember(accountId: 'acc-alipay'), null),
        ('默认账户是现金：也不是', sms, 'acc-cash', null, null),
        ('默认账户登记的是别的尾号：不是这张', sms, 'acc-card', null, null),
        ('默认账户是张没填尾号的卡：可能就是它', sms, 'acc-salary', null, 'acc-salary'),
        ('银行说的，没写尾号：也不会是支付宝', _payment(fromBank: true, channel: 'bank_app', sourceApp: 'com.icbc'), 'acc-alipay', null, null),
        ('支付宝推的，写着绑的是哪张卡：不扣支付宝的余额', _payment(cardTail: '5678'), 'acc-alipay', null, null),
        ('支付宝推的，没写是哪张卡：照旧猜支付宝', _payment(), null, null, 'acc-alipay'),
        ('支付宝说还了信用卡：卡是收钱的那头，钱从支付宝出', _payment(cardTail: '3377', direction: PayDirection.transfer), null, null, 'acc-alipay'),
      ]) {
        test(what, () {
          final r = _classifier(accounts: cards, defaultAccountId: fallback, memory: usual)
              .classify(ClassifyInput(payment: payment, rawText: '付款35.00元'));
          expect((r.accountId, r.accountGuessed), (account, account != null));
        });
      }
    });
  });

  group('特征抽取', () {
    test('extras 覆盖商户/方向/金额桶/小时/星期/成员，没有「怎么付的」', () {
      final extras = Classifier.featureExtras(ClassifyInput(
        payment: _payment(amountCents: 3500),
        rawText: '来自美团',
        memberId: 'm1',
      ));
      expect(extras, ['m:美团', 'dir:expense', 'amt:b1', 'h:12', 'wd:6', 'mem:m1']);
    });

    test('空值与 unknown 不产生特征 token（与服务端 extrasFor 一致）', () {
      final extras = Classifier.featureExtras(ClassifyInput(
        payment: _payment(
          merchant: '',
          direction: PayDirection.unknown,
        ),
        rawText: '交易 ¥15.00',
      ));
      expect(extras.any((e) => e.startsWith('dir:')), isFalse);
      expect(extras.any((e) => e.startsWith('m:')), isFalse);
      expect(extras.any((e) => e.startsWith('mem:')), isFalse);
      // 金额桶/小时/星期恒有
      expect(extras.where((e) => e.startsWith('amt:')), hasLength(1));
      expect(extras.where((e) => e.startsWith('h:')), hasLength(1));
      expect(extras.where((e) => e.startsWith('wd:')), hasLength(1));
    });

    test('CaptureFeatures 的 JSON 就是 /model/learn 的字段', () {
      final features = CaptureFeatures.of(ClassifyInput(
        payment: _payment(amountCents: 3500),
        rawText: '来自美团',
        memberId: 'm1',
      ));
      expect(features.toJson(), <String, dynamic>{
        'merchant': '美团',
        'direction': 'expense',
        'amountCents': 3500,
        'hour': 12,
        'weekday': 6,
        'memberId': 'm1',
      });
      final bare = CaptureFeatures.of(ClassifyInput(
        payment: _payment(merchant: '', direction: PayDirection.unknown),
        rawText: '',
      ));
      expect(bare.toJson().containsKey('direction'), isFalse);
      expect(CaptureFeatures.fromJson(features.toJson()).extras,
          features.extras);
    });

    test('金额桶边界', () {
      String bucket(int cents) => Classifier.featureExtras(ClassifyInput(
            payment: _payment(amountCents: cents),
            rawText: '',
          )).firstWhere((e) => e.startsWith('amt:'));
      expect(bucket(999), 'amt:b0');
      expect(bucket(1000), 'amt:b1');
      expect(bucket(4999), 'amt:b1');
      expect(bucket(5000), 'amt:b2');
      expect(bucket(19999), 'amt:b2');
      expect(bucket(20000), 'amt:b3');
      expect(bucket(99999), 'amt:b3');
      expect(bucket(100000), 'amt:b4');
    });
  });
}
