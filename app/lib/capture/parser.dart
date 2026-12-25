import 'merchant_memory.dart' show isNoticeLabel;
import 'normalizer.dart';
import 'sightings.dart' show kLateWindow;
import 'source_profiles.dart';

/// 交易方向。transfer = 自己的钱换个地方放，或者转给了谁、说不准：通知只看得见一边，一律等人确认。
enum PayDirection { expense, income, transfer, unknown }

/// 原始通知（由原生 `CaptureListenerService` 透传）。
class RawNotification {
  const RawNotification({
    required this.packageName,
    required this.title,
    required this.text,
    this.bigText = '',
    required this.postedAt,
    this.transactionSource = 'notification',
    this.key = '',
    this.isSummary = false,
    this.isFresh = false,
    this.isOld = false,
    this.isOwnTime = false,
    this.ticker = '',
    this.more = const <String>[],
  });

  final String packageName;
  final String title;
  final String text;
  final String bigText;
  final DateTime postedAt;

  /// 记成流水时的 `source`。服务端只对 notification/share 按「同金额 180 秒内」查重，
  /// 粘贴导入一次进来好几段、没写日期的都落在同一刻，得换成不查重的 `import`。
  final String transactionSource;

  /// 系统给这条通知的编号：同一条刷新了还是它。粘贴、分享进来的没有。
  final String key;

  /// 几条折叠成的那一条。微信常常只在这里写金额。
  final bool isSummary;

  /// 同一个编号上一回弹的已经收走了，这是新弹的。
  final bool isFresh;

  /// 短信 App 又弹出来的老短信：一天以前的，或者开始自动记账以前就在的。记没记都是那时候的事，不管它。
  final bool isOld;

  /// [postedAt] 是短信自己写的时间，不是弹出来的时间：再弹几遍也不变。
  final bool isOwnTime;

  /// 状态栏上滚过的那句。短信靠它认出新来的是哪一条，别的应用不用单看，[more] 里有。
  final String ticker;

  /// 通知上别处的字：展开以后的几行、横幅上滚过的那句。正文没写多少钱时才看。
  final List<String> more;

  /// MethodChannel 传来的 map（`{id,package,title,text,bigText,ticker,postedAt,when,since,summary,fresh,more}`）。
  ///
  /// `postedAt` 是什么时候弹出来的，`when` 是通知自己写的时间，`since` 是从哪一刻开始自动记账的。
  /// 没读的短信会被重新弹出来（手机重启、升级，读掉了别的短信，又来了一条新的），弹出来的时间是新的，短信自己的没变：
  /// 短信认它自己的，才知道是看过的那条。别的应用不一定写对，不看。
  factory RawNotification.fromMap(Map<dynamic, dynamic> map) {
    final package = (map['package'] ?? map['packageName'] ?? '') as String;
    final raw = map['postedAt'];
    final posted = raw is int
        ? DateTime.fromMillisecondsSinceEpoch(raw)
        : raw is String
            ? DateTime.parse(raw)
            : DateTime.now();
    final written = map['when'];
    final own = kSmsPackages.contains(package) && written is int && written > 0 && written <= posted.millisecondsSinceEpoch
        ? DateTime.fromMillisecondsSinceEpoch(written)
        : null;
    final since = map['since'];
    final isBefore = own != null && since is int && own.millisecondsSinceEpoch < since - _clockSlack.inMilliseconds;
    return RawNotification(
      packageName: package,
      title: (map['title'] ?? '') as String,
      text: (map['text'] ?? '') as String,
      bigText: (map['bigText'] ?? '') as String,
      postedAt: own ?? posted,
      transactionSource: (map['source'] ?? 'notification') as String,
      key: '${map['id'] ?? ''}',
      isSummary: map['summary'] == true,
      isFresh: map['fresh'] == true,
      isOld: isBefore || (own != null && posted.difference(own) > kLateWindow),
      isOwnTime: own != null,
      ticker: (map['ticker'] ?? '') as String,
      more: [for (final line in (map['more'] as List?) ?? const <Object>[]) '$line'],
    );
  }

  /// 存下来以后照样能 [fromMap] 回来再看一遍。[key]、[isFresh] 这些只管查重，存的时候已经查过了。
  Map<String, dynamic> toMap() => <String, dynamic>{
        'package': packageName,
        'title': title,
        'text': text,
        'bigText': bigText,
        'postedAt': postedAt.millisecondsSinceEpoch,
        'source': transactionSource,
        'summary': isSummary,
        'ticker': ticker,
        'more': more,
      };

  /// 短信上写的时间可能是短信中心的，和手机差一点：刚开始记就付的那笔，不能当成以前的丢了。
  static const Duration _clockSlack = Duration(minutes: 2);

  /// 正文：bigText 更完整时优先，且不重复拼接。
  String get body {
    final big = bigText.trim();
    final small = text.trim();
    if (big.isEmpty) return small;
    if (small.isEmpty || big.contains(small)) return big;
    return '$small $big';
  }

  /// 标题 + 正文，抽金额/商户/卡号时用。
  String get combinedText => <String>[title.trim(), body]
      .where((s) => s.isNotEmpty)
      .join(' ');
}

/// 解析结果。[isPayment] 为 false 表示噪声，直接丢弃。
class ParsedPayment {
  const ParsedPayment({
    required this.amountCents,
    required this.direction,
    required this.merchant,
    required this.channel,
    required this.cardTail,
    required this.occurredAt,
    required this.parseConfidence,
    required this.isPayment,
    required this.sourceApp,
    this.normalizedText = '',
    this.moneyIn = false,
    this.fromBank = false,
  });

  /// 是一笔付款、但通知里没说多少，就是 null（[needsAmount]）。
  final int? amountCents;
  final PayDirection direction;

  /// 对通知说的这个账户来说，钱是进来了还是出去了。[PayDirection.transfer] 先记成收入还是支出看它。
  final bool moneyIn;
  final String merchant;

  /// 先记成哪种流水。通知能看到的永远是单边，所以只会是 expense / income。
  ///
  /// 方向识别不出来时按支出处理（占绝大多数）；识别成转账时先落在钱是进是出的那一边，一定会进待确认。
  /// 落对了边，另一头的通知来了服务端才能把两条合成一笔转账（同是支出就成了重复的两条）。
  String get type => switch (direction) {
    PayDirection.income => 'income',
    PayDirection.transfer when moneyIn => 'income',
    _ => 'expense',
  };

  /// 付是付了，没写多少：先记下来，等人补上，或者等银行那条来说。
  bool get needsAmount => isPayment && amountCents == null;

  /// alipay|wechat|unionpay|bank_sms|unknown
  final String channel;
  final String? cardTail;

  /// 银行说的（粘贴进来的短信也算）。
  final bool fromBank;

  /// 说的是一张卡上的钱，不是钱包里的余额：银行说的，或者写着卡尾号。
  bool get onCard => fromBank || cardTail != null;
  final DateTime occurredAt;
  final double parseConfidence;
  final bool isPayment;

  /// 来源包名，规则 `field:'app'` 与账户 `matchHints.packages` 要用。
  final String sourceApp;

  /// 归一化后的「标题 + 正文」，管线拿它当 rawText 与去重哈希的输入，
  /// 免得同一段文本被归一化两次、两处结果不一致。
  final String normalizedText;
}

class _AmountHit {
  const _AmountHit(this.cents, this.score, this.start, this.end, this.sign);

  final int cents;
  final int score;

  /// 数字在归一化文本里的起止下标，方向判断按「离金额最近」取词。
  final int start;
  final int end;

  /// 金额自己带的符号：-1 = 出（银行 App 的「交易金额：-128.00」），1 = 进，0 = 没写。
  final int sign;

  bool get isStrong => score >= 2;
}

/// 通知 → 支付要素。
class NotificationParser {
  const NotificationParser();

  ParsedPayment parse(RawNotification n) {
    if (kSmsPackages.contains(n.packageName)) return _parseSms(n);
    final said = _parse(n, n.body);
    if (n.more.isEmpty || !(said.needsAmount || n.body.isEmpty)) return said;
    // 正文说付了、没说多少，或者是空的：别处写着的也算，得说的是同一个数 —— 折叠的那条里会带着前几笔。
    final told = [for (final line in n.more) _parse(n, line)].where((p) => p.isPayment && p.amountCents != null).toList();
    final isOne = {for (final p in told) (p.amountCents, p.direction)}.length == 1;
    return isOne ? told.firstWhere((p) => p.merchant.isNotEmpty, orElse: () => told.first) : said;
  }

  /// 一条短信通知里常常不止一条短信：同一个号码没读的几条，短信 App 全写进展开的那段，老的在前。
  /// 要的只是新来的那条，不然刚付的 35 会记成没读的那条 66。正文多半就是它；正文写的是「2 条新信息」「95588、95555」的，
  /// 看状态栏上滚过的那句；再没有，看展开那段的最后一行。
  ParsedPayment _parseSms(RawNotification n) {
    final text = n.text.trim();
    final big = n.bigText.trim();
    final said = _parse(n, text);
    if (said.isPayment) return said;
    final isNewest = text.isNotEmpty && big.contains(text);
    return [n.ticker, if (!isNewest) big.split('\n').last]
        .map((s) => _parse(n, s))
        .firstWhere((p) => p.isPayment, orElse: () => said);
  }

  ParsedPayment _parse(RawNotification n, String rawBody) {
    final profile = SourceProfile.forPackage(n.packageName);
    final title = TextNormalizer.normalize(n.title);
    final body = TextNormalizer.normalize(rawBody);
    // 分别归一化再拼，位置才和标题长度对得上（方向判断要跳过标题）。
    final combined =
        <String>[title, body].where((s) => s.isNotEmpty).join(' ');
    final bodyStart = title.isEmpty ? 0 : title.length + 1;
    // 下面两份都和 combined 一样长，下标通用。
    final text = _dropAds(combined);
    final said = _plain(text);
    // 分享、粘贴进来的也可能是银行短信。
    final bank = profile.isBank || (!profile.isWallet && _bankSignRe.hasMatch(combined));

    ParsedPayment noise() => ParsedPayment(
          amountCents: null,
          direction: PayDirection.unknown,
          merchant: '',
          channel: profile.channel,
          cardTail: null,
          occurredAt: n.postedAt,
          parseConfidence: 0,
          isPayment: false,
          sourceApp: n.packageName,
          normalizedText: combined,
        );

    if (_hardNoiseRe.any((re) => re.hasMatch(text))) return noise();
    if (said.contains('红包') && !(bank ? _bankRedPacketRe : _redPacketBackRe).hasMatch(said)) {
      return noise();
    }
    if (_notYetRe.hasMatch(text) || _notDoneRe.any((re) => re.hasMatch(said))) {
      return noise();
    }
    if (profile.paymentMarkers.isNotEmpty &&
        !profile.paymentMarkers.any(combined.contains)) {
      return noise();
    }
    if (profile.requiredMarkers.isNotEmpty &&
        !profile.requiredMarkers.any(combined.contains)) {
      return noise();
    }

    final amount = _findAmount(text);
    // 营销词只有在「没有付款动词 + 金额」时才算噪声：真实付款通知也会带
    // 「（已立减 2 元）」这种尾巴，那时立减金额已经被排除在候选之外了。
    if (_marketingRe.hasMatch(text) &&
        !(amount != null && _paymentVerbRe.hasMatch(text))) {
      return noise();
    }
    if (amount == null) {
      if (!_paidUntold(title, body, profile)) return noise();
      return ParsedPayment(
        amountCents: null,
        direction: PayDirection.expense,
        merchant: _merchant(combined, title, profile),
        channel: profile.channel,
        cardTail: _cardTail(combined, moneyIn: false),
        occurredAt: n.postedAt,
        parseConfidence: 0.5,
        isPayment: true,
        sourceApp: n.packageName,
        normalizedText: combined,
      );
    }
    // 通用兜底来源噪声多，必须带货币符号才认。
    if (profile.id == 'generic' && !amount.isStrong) return noise();

    final direction = _direction(text, said, bodyStart, amount, bank);
    final moneyIn = direction == PayDirection.income ||
        (direction == PayDirection.transfer && _comesIn(said, amount, bank));
    final merchant = _merchant(combined, title, profile);

    var confidence = profile.baseConfidence;
    if (!amount.isStrong) confidence -= 0.15;
    if (direction == PayDirection.unknown) confidence -= 0.30;
    if (merchant.isEmpty && profile.penalizeMissingMerchant) confidence -= 0.05;
    confidence = confidence.clamp(0.0, 1.0).toDouble();

    return ParsedPayment(
      amountCents: amount.cents,
      direction: direction,
      moneyIn: moneyIn,
      fromBank: bank,
      merchant: merchant,
      channel: profile.channel,
      cardTail: _cardTail(combined, moneyIn: moneyIn),
      occurredAt: _extractOccurredAt(combined, amount, n),
      parseConfidence: (confidence * 100).round() / 100,
      isPayment: true,
      sourceApp: n.packageName,
      normalizedText: combined,
    );
  }

  // ---------------------------------------------------------------- 噪声
  //
  // 归一化以后逗号、分号、括号都是半角的；句号「。」、顿号「、」、「【】」不变。
  // 下面的 `[^,;。!¥]` 就是「同一句里」。

  /// 「【招商银行】」「[建设银行]」：银行短信的落款。
  static final RegExp _bankSignRe = RegExp(r'【[^】]*(?:银行|信用卡)[^】]*】|\[[^\]]*银行\]');

  /// 一票否决：这些词出现就不可能是一笔真实流水。
  static final List<RegExp> _hardNoiseRe = <RegExp>[
    RegExp(r'验证码|校验码|动态密码|动态码'),
    RegExp(r'账单提醒|账单已出|应还|请及时还款|还款提醒|最低还款|待还金额'),
  ];

  /// 红包多半是拉人领的。没人领、退回来的那笔是真的；银行说「支出（微信红包）」也是真付出去了。
  static final RegExp _redPacketBackRe = RegExp(r'红包[^,;。!¥]{0,4}退[款回还]');
  static final RegExp _bankRedPacketRe = RegExp(
    r'红包[^,;。!¥]{0,4}退[款回还]|(?:支付|扣款|支出|消费)[^,;。!¥领抢送得返赢抽]{0,12}红包',
  );

  /// 拉人领红包的半句：「付款成功 ¥35，领积分换话费红包」真付了 35，后半句不算数。
  static final RegExp _clauseRe = RegExp(r'[^,;。!]+');
  static final RegExp _realRe = RegExp(r'支付(?!宝)|付款|扣款|消费|支出|收款|到账|退');
  static final RegExp _couponRe = RegExp(r'红包(?:抵扣|立减|抵用|优惠)[^,;。!]{0,10}');

  static String _dropAds(String text) => !text.contains('红包')
      ? text
      : text
          .replaceAllMapped(_couponRe, _blank)
          .replaceAllMapped(_clauseRe, (m) =>
              m[0]!.contains('红包') && !_realRe.hasMatch(m[0]!) ? _blank(m) : m[0]!);

  static String _blank(Match m) => '_' * m[0]!.length;

  /// 还没付、还没扣、还没收的：「将于 26 日自动扣款」「请尽快支付」「待付款」。
  /// 前面已经说了付款成功、到账的不算：「付款成功 ¥35，奖励待领取」。
  static final RegExp _notYetRe = RegExp(
    r'^(?:(?!消费|支出|到账|入账|(?:支付|付款|扣款|扣费|交易|缴费|收款)成功|成功支付|已(?:扣|付|支付)).)*'
    r'(?:(?:即将|预计|将(?=[于在会从按由扣续]|自动))[^,;。!¥]{0,16}(?:扣款|扣费|续费|代扣|支付|付款|还款)'
    r'|请(?:[您你]?(?:尽快|尽早|及时|按时|立即|前往|点击|登录|打开|确认|[于在去到])[^,;。!¥]{0,16})?(?:支付|付款|缴费|缴纳|还款)'
    r'|[待未](?:付款|支付|扣款|缴费|收款|接收|领取))',
  );

  /// 没成的、还在路上的、早就记过的（看的是 [_plain] 过的）。
  static final List<RegExp> _notDoneRe = <RegExp>[
    // 没付成。钱退回来了的另算：「转账失败，35 元已退回」。
    RegExp(
      r'^(?!.*(?:退回|退还|返还)).*(?:支付|付款|扣款|扣费|代扣|交易|消费|转账|还款|提现|充值|缴费|续费|退款)'
      r'[^,;。!]{0,12}(?:失败|未成功|不成功|被拒)',
    ),
    // 预授权只是冻结一笔，真结账时另有一条。
    RegExp(r'预授权(?!完成)|冻结|买家已?付款'),
    // 退款刚发起，到了会再来一条。
    RegExp(
      r'^(?!.*(?:已(?:到账|入账|存入|退|原路)|退款(?:成功|到账))).*'
      r'(?:退款[^,;。!]{0,14}(?:发起|受理|处理中|审核|申请|提交)|(?:申请|发起|同意|受理)[^,;。!]{0,6}退款)',
    ),
    // 已经记过的那笔改成分期还。「可办理账单分期」只是推销。
    RegExp(r'(?:账单|消费|交易)分期[^,;。!]{0,6}(?:成功|生效|受理)'),
    // 钱包、银行卡自己在里头挪，哪个账户都没动。
    RegExp('(?:$_pocket)[^,;。!¥]{0,4}自动(?:转入|转出|攒|赎回)|转账收款到余额宝'),
  ];

  /// 营销词：只有在没有「付款动词 + 金额」时才判噪声（见 parse）。
  static final RegExp _marketingRe = RegExp(
    r'积分即将过期|积分兑换|领取好礼|限时优惠|优惠券|抽奖|点击领取|立减|满减|折扣券',
  );

  static final RegExp _paymentVerbRe = RegExp(
    r'消费|支付|付款|收款|到账|支出|收入|转账|退款|交易|还款|取款|提现|缴费|扣款|扣费|代扣|收益|入账',
  );

  /// 钱包只说付了、没说多少：「微信支付凭证」「支付成功」。微信把几条折成一条、或者关了「通知显示消息详情」就是这样。
  static final RegExp _saysPaidRe = RegExp(
    r'(?:支付|付款|扣款|扣费|缴费)成功(?![后率页时即才就可再领])|已(?:支付|付款|扣款|扣费)(?!后)|成功(?:支付|付款)(?!后)'
    r'|支付凭证|一笔(?:新的?)?(?:支出|消费|付款)',
  );
  static final RegExp _speakerRe = RegExp(r'^(?:\[\d+条\])?\s*([^:]{1,20}):');

  /// 短的才是通知。得是应用自己说的：标题是个人名、群名，或者写着「张三: …」，就是聊天。退款、还款没写金额的不记。
  static bool _paidUntold(String title, String body, SourceProfile profile) {
    if (!profile.isWallet || body.runes.length > 60) return false;
    bool byApp(String who) => isNoticeLabel(_withoutAppName(who, profile));
    final speaker = _speakerRe.firstMatch(body)?[1] ?? '';
    return byApp(title) &&
        (byApp(speaker) || _saysPaidRe.hasMatch(speaker)) &&
        _saysPaidRe.hasMatch(body) &&
        !_refundRe.hasMatch(body) &&
        !_ownMoveRe.hasMatch(body);
  }

  // ---------------------------------------------------------------- 金额

  /// spec §6 的金额正则：可选货币前缀 + 可选负号 + 千分位 + 两位小数 + 可选「元」。
  /// 负号是银行 App 的「交易金额：-128.00」写法，不能当成「这不是金额」。
  static final RegExp _amountRe = RegExp(
    r'(¥|人民币|rmb)?\s*(-)?\s*(\d{1,3}(?:,\d{3})+|\d+)(?:\.(\d{1,2}))?\s*(元|块|\(?人民币)?',
    caseSensitive: false,
  );

  /// 紧挨在数字前面时说明这不是交易金额。
  static const List<String> _excludeBefore = <String>[
    '余额', '结余', '结存', '可用', '额度', '积分', '验证码', '尾号', '卡号', '单号', '订单',
    '编号', '优惠', '立减', '满减', '剩余', '折扣', '返现', '共计笔', '第',
    '领取', '赠送', '奖励', '券', '满', '减', '省', '抵扣', '最高', '价值',
    '限额', '原价', '低至', '每期',
  ];

  /// 一条里写了好几个数的，真正付的是这个：「订单 50 元，优惠 5 元，实付 45 元」。
  static final RegExp _paidRe = RegExp(r'(?:实付|实际支付|实际付款|实际扣款|实际)(?:金额|款)?$');

  /// 「本月已支出」「今日收款 3 笔，合计」：好几笔加起来的数，每一笔当时都各记过了。「本月话费共 38 元，已扣款」是一笔。
  static final RegExp _sumRe = RegExp(
    r'(?:[本上当]月|[本上]周|今年|本年|年度|[昨今]日|近\d+[天日])[^¥]*(?:累计|合计|共计|总计|总额|共)[^,;。!¥]{0,6}$'
    r'|(?:[本上当]月|[本上]周|今年|本年|昨日)(?:已|共|累计|总)*(?:支出|消费|收入|收款|花费|花了|花)$',
  );

  static final RegExp _settledRe = RegExp(r'(?:支付|付款|扣款|扣费|缴费|交易)成功|已(?:自动)?(?:扣|支付|付款|缴)');

  /// 农业银行：「完成支付宝交易人民币-35.00」是出，没带负号的是进。
  static final RegExp _abcRe = RegExp(r'完成[^,;。!¥]{0,16}交易人民币\s*$');

  /// 紧跟在数字后面时说明这是日期、时间、比例，或者在数东西：「[2条]微信支付凭证」「2张电影票」。
  static const String _excludeAfter = '月日号时分秒年天%折期次件位岁笔条张份杯人';

  /// 紧跟在「金额 + 元」后面时说明这是张券/个红包，不是交易金额。
  static const String _excludeAfterUnit = '券包卡礼红';

  static final RegExp _amountContextRe = RegExp(
    r'消费|支付|付款|收款|到账|支出|收入|转账|退款|交易|金额|还款|取款|提现|缴费|扣款|扣费|收益|入账|出账|一笔',
  );

  // 负号不在其中：它是金额自己的符号，不是「别的数字的一部分」。「交易金额:128.56」的冒号也不是。
  static final RegExp _numberTailRe = RegExp(r'\d[.:/]?$|[./]$');
  static final RegExp _currencyTailRe =
      RegExp(r'(¥|人民币|rmb)\s*$', caseSensitive: false);
  static final RegExp _fillerTailRe = RegExp(r'[\s:为是的]+$');

  _AmountHit? _findAmount(String text) {
    _AmountHit? best;
    final settled = _settledRe.hasMatch(text);
    for (final m in _amountRe.allMatches(text)) {
      final prefix = m.group(1);
      final digits = m.group(3)!;
      final frac = m.group(4);
      final suffix = m.group(5);

      final numStart = text.indexOf(digits, m.start);
      if (numStart < 0) continue;
      final numEnd =
          numStart + digits.length + (frac == null ? 0 : frac.length + 1);

      // 负号紧贴数字时算金额的符号，再往前才是「是不是别的数字」的判断。
      var boundary = numStart;
      var sign = 0;
      if (boundary > 0 && (text[boundary - 1] == '-' || text[boundary - 1] == '+')) {
        sign = text[boundary - 1] == '-' ? -1 : 1;
        boundary -= 1;
      }
      final lead = text.substring(0, boundary);
      if (_numberTailRe.hasMatch(lead)) continue; // 别的数字的一部分（时间、长数字、区间）
      if (suffix == null && numEnd < text.length) {
        if (_excludeAfter.contains(text[numEnd])) continue;
        if (text[numEnd] == ':') continue;
      }
      // 「8 元券」：单位后面还跟着「券/包/卡」，这是营销物不是流水金额。
      if (m.end < text.length && _excludeAfterUnit.contains(text[m.end])) {
        continue;
      }

      var before =
          text.substring(boundary - 8 < 0 ? 0 : boundary - 8, boundary);
      before = before.replaceFirst(_currencyTailRe, '');
      final context = before.replaceFirst(_fillerTailRe, '');
      if (_excludeBefore.any(context.endsWith)) continue;
      if (!settled && _sumRe.hasMatch(lead
          .replaceFirst(_currencyTailRe, '')
          .replaceFirst(_fillerTailRe, ''))) {
        continue;
      }
      if (sign == 0 && _abcRe.hasMatch(lead)) sign = 1;

      var score = _paidRe.hasMatch(context) ? 2 : 0;
      if (prefix != null || suffix != null) score += 2;
      if (_amountContextRe.hasMatch(context)) score += 1;
      if (score == 0) continue; // 既无货币符号又无交易上下文 → 不是金额

      final cents = int.parse(digits.replaceAll(',', '')) * 100 +
          (frac == null
              ? 0
              : frac.length == 1
                  ? int.parse(frac) * 10
                  : int.parse(frac));
      if (cents <= 0) continue;
      if (best == null || score > best.score) {
        best = _AmountHit(cents, score, numStart, numEnd, sign);
      }
    }
    return best;
  }

  // ---------------------------------------------------------------- 方向
  //
  // 方向读反比漏记更糟：退款读成支出，该加的反而又扣一次；自己的钱挪个地方读成收入，凭空多一笔。
  // 所以按这个次序看：退款 → 自己的钱挪地方 → 别人给我的 → 离金额最近的词。

  /// 名字和条款里也有「支付」「退款」「还款」，说的不是这笔钱：
  /// 支付宝、微信支付、付款方；「支持七天无理由退款」「本期还款日」「提现手续费」；「网上支付转出」就是支付。
  static final RegExp _nameRe = RegExp(
    r'微信支付|京东支付|银联支付|支付(?:机构|平台|中心|方式|凭证|助手|科技)'
    r'|[收付]款(?:方式|方|人|账户|账号|码|二维码)|收付款|(?:对方|商家|卖家|店家)[^,;。!¥]{0,8}(?:收款|收到|到账|入账)|收到[您你]的'
    r'|(?:可|不可|不支持|支持|不能|不予|概不)(?:申请|随时|全额|免费|无理由|七天|7天|极速|在线|无条件)*退[款货换]'
    r'|(?:七天|7天)?无理由退[款货换]|(?:如需|若需|如要|若要|需要|如果)[^,;。!¥]{0,4}退[款货换]'
    r'|退[款货](?:规则|政策|说明|须知|条件|保障|请|险|包?运费|手续费)|退(?:票|改签|改)费|退换货'
    r'|(?:分期|免息)?还款(?:日|期|优惠|方案|计划|方式|金|券)|请[^,;。!¥]{0,16}还款|(?:提现|转账|取款|还款)的?(?=手续费|服务费)'
    r'|(?:如果|如遇|如有|如扣款|如支付|若)[^,;。!]{0,8}(?:失败|不成功)'
    r'|(?:医保|统筹|社保|慈善|发展|公益)基金|基金会',
  );
  static final RegExp _payOutRe = RegExp(r'((?:支付|消费)[^,;。!¥\d]{0,4})转出');

  /// 抹掉 [_nameRe] 那些，长度不变。「支付宝」留个影子：「支付宝充值」还得认得出来。
  static String _plain(String text) => text
      .replaceAll('支付宝', 'ZFB')
      .replaceAllMapped(_nameRe, _blank)
      .replaceAllMapped(_payOutRe, (m) => '${m[1]}__');

  static final RegExp _refundRe = RegExp(r'退款|退回|退还|退货|退票|退税|返还|撤销|冲正|冲回|冲销');
  static final RegExp _payVerbRe = RegExp(r'消费|支付|付款|扣款|扣费|支出');
  static final RegExp _rightAfterRe = RegExp(r'^\s*(?:元|\(?人民币\)?)?\s*[^,;。!¥\s]{0,6}$');

  static final RegExp _breakRe = RegExp(r'[,;。!]');
  static final RegExp _fieldRe = RegExp(r'^\s*(?:交易)?(?:商户|对方|摘要|用途|收款|对象|备注|附言|地址|类型|说明|时间|名称)');

  /// 说的是这笔钱：写在金额前面、和金额同一句，或者单独列着「商户:」「交易类型:」。
  /// 付完款后面跟的「记得按时还款」「余额可免费提现」「有疑问联系客服退款」不算。
  static bool _inPoint(String said, _AmountHit amount, int at) {
    if (at < amount.end) return true;
    final after = said.substring(amount.end, at);
    final cut = after.lastIndexOf(_breakRe);
    return cut < 0 || _fieldRe.hasMatch(after.substring(cut + 1));
  }

  static bool _says(RegExp re, String said, _AmountHit amount) =>
      re.allMatches(said).any((m) => _inPoint(said, amount, m.start));

  /// 钱退回来了。金额前面说的是付款，后面才提到退款的不算；「消费 35 元已冲正」紧跟着金额，算。
  static bool _isRefund(String said, _AmountHit amount) {
    final paid = _payVerbRe.firstMatch(said);
    final paidFirst = paid != null && paid.start < amount.start;
    return _refundRe.allMatches(said).any((m) =>
        m.start < amount.start ||
        (paidFirst
            ? _rightAfterRe.hasMatch(said.substring(amount.end, m.start))
            : _inPoint(said, amount, m.start)));
  }

  /// 钱放在这里还是自己的。
  static const String _pocket =
      '余额宝|余利宝|零钱通|朝朝[宝盈]|日日[宝盈]|活期宝|小荷包|笔笔攒|理财|基金|大额存单|定期存款|积存金';

  /// 花的时候已经记过，还的时候不能再算一次花钱。
  static const String _credit = '花呗|借呗|白条|微粒贷|网商贷|月付(?!款)|金条';

  /// 还款、提现、取现、充到零钱余额、赎回、借到的钱。
  static final RegExp _ownMoveRe = RegExp(
    r'还款|提现|取款|支取现金|取现金|ATM[^,;。!¥]{0,6}支取|现金存入|存现|银证|转账到银行卡'
    r'|(?:零钱|ZFB-?(?:余额)?)充值|充值[^,;。!¥\d]{0,6}(?:零钱|余额)|充值.*(?:到账|存入|转入)[^,;。!¥\d]{0,6}(?:零钱|余额)'
    r'|(?:赎回|卖出)[^,;。!¥\d]{0,6}(?:到账|入账|成功)|放款|借款[^,;。!¥\d]{0,6}(?:成功|到账|入账|发放)'
    '|(?:$_credit)[^,;。!¥\\d]{0,8}(?:扣款|代扣|还清|结清)',
  );
  static final RegExp _pocketMoveRe = RegExp(
    '(?:$_pocket)[^,;。!¥\\d]{0,12}(?:转入|转出|存入|申购|认购|购买|买入|定投|赎回|卖出|扣款|到期)'
    '|(?:转入|转出|存入|转到|申购|认购|购买|买入|定投|赎回|卖出)[^,;。!¥\\d]{0,12}(?:$_pocket)',
  );

  /// 银行写的收款方就是它们：「支付宝-余额宝」「支付宝-花呗」「财付通-理财通」。
  static final RegExp _bankMoveRe = RegExp('$_pocket|$_credit|证券');

  /// 付完款才提到的还款，得是还给它们的：「扣款 2000 元，商户:支付宝-花呗还款」。
  static final RegExp _repaidToRe = RegExp('(?:$_credit|信用卡)[^,;。!¥]{0,12}还款');

  /// 余额宝的收益、基金分红是真进账；「本金及收益」到期不是。
  static final RegExp _yieldRe = RegExp(r'收益|分红|利息|[结派]息');

  /// 信用卡「存入」「入账」是还进来的钱，不是收入。
  static final RegExp _creditCardRe = RegExp(r'信用卡');
  static final RegExp _cardFedRe = RegExp(r'存入|入账|到账');
  static final RegExp _cardOwnRe = RegExp(r'消费|支出|支付|返现|储蓄卡|借记卡');

  static bool _isOwnMove(String said, _AmountHit amount, bool bank) {
    bool says(RegExp re) => _says(re, said, amount);
    if (says(_ownMoveRe) || _repaidToRe.hasMatch(said)) return true;
    if (bank && says(_creditCardRe) && says(_cardFedRe) && !_cardOwnRe.hasMatch(said)) return true;
    // 「收款 50 元已存入零钱通」是收款。
    if (said.contains('收款') || said.contains('收到')) return false;
    if (says(_yieldRe) && !said.contains('本金') && !said.contains('本息')) return false;
    return says(_pocketMoveRe) || (bank && says(_bankMoveRe));
  }

  /// 别人给我的：「收到一笔付款」「向您转账」「转账收入」。
  static final RegExp _toMeRe = RegExp(
    r'收到[^,;。!¥]{0,16}(?:付款|转账|汇款|打款)'
    r'|[向给][您你](?:的?(?:账户|尾号|银行|储蓄|借记|卡)[^,;。!¥]{0,16})?(?:付款|转账|汇款|打款)'
    r'|转账(?:收款|收入|到账|入账|存入)|[他跨]行(?:转入|汇入)',
  );

  /// 转给了别人，还是转到自己另一张卡，银行不知道：「转账支出」「转出支出」「支出（微信转账）」。
  static final RegExp _sentRe = RegExp(
    r'转账[^,;。!¥\d]{0,6}(?:支出|转出|付款|扣款|汇款)|转出[^,;。!¥\d]{0,2}支出|(?:支出|扣款)[^,;。!¥\d]{0,16}转账',
  );

  static final RegExp _incomeRe = RegExp(
    r'收款|收到|到账|入账|进账|收益|收入|转入|汇入|返现|存入|工资|薪酬|薪金|奖金|实发|代发|报销|分红|[结派]息|存款利息',
  );
  static final RegExp _transferRe = RegExp(r'转出|转账|汇款|汇出');
  static final RegExp _expenseRe = RegExp(
    r'消费|支出|出账|付款|支付|支取|扣款|扣费|扣收|收取|代扣|缴费|购买|交易成功|手续费|服务费',
  );

  static PayDirection _direction(
      String text, String said, int bodyStart, _AmountHit amount, bool bank) {
    if (_isRefund(said, amount)) return PayDirection.income;
    if (_isOwnMove(said, amount, bank)) return PayDirection.transfer;
    if (_says(_toMeRe, said, amount)) return PayDirection.income;
    if (_says(_sentRe, said, amount)) return PayDirection.transfer;
    // 只认正文里的词：标题多是 App 名，「某某支付」会把一切推成支出。
    final cue = _nearest(said, bodyStart, amount.start);
    if (cue != null) return cue;
    if (amount.sign != 0) return amount.sign < 0 ? PayDirection.expense : PayDirection.income;
    return _nearest(text, bodyStart, amount.start) ?? PayDirection.unknown;
  }

  /// **离金额最近**的那个方向词；一样近的，支出优先。
  static PayDirection? _nearest(String text, int from, int anchor) {
    PayDirection? hit;
    var least = text.length + 1;
    for (final (re, direction) in [
      (_expenseRe, PayDirection.expense),
      (_incomeRe, PayDirection.income),
      (_transferRe, PayDirection.transfer),
    ]) {
      for (final m in re.allMatches(text, from)) {
        final away = (m.start - anchor).abs();
        if (away < least) (hit, least) = (direction, away);
      }
    }
    return hit;
  }

  static final RegExp _intoRe = RegExp(r'入账|到账|收入|存入|转入|汇入|充值|赎回|卖出|到期|放款|借款|收到');
  static final RegExp _outOfBankRe = RegExp(
    '支出|出账|支付|消费|扣款|扣费|代扣|转出|取款|支取|购买|申购|认购|买入|定投'
    '|(?:转入|存入|充值)[^,;。!¥\\d]{0,8}(?:$_pocket|零钱)',
  );
  static final RegExp _outOfWalletRe =
      RegExp(r'还款|提现|取款|转出|转账|扣款|代扣|购买|申购|认购|买入|定投');

  /// 「您尾号 5678 的信用卡还款成功」：说话的就是被还的那张卡。
  static final RegExp _cardRepaidRe = RegExp(
    r'(?:^|[,;。!】\]\s])(?:(?![向给至为])[^,;。!¥]){0,12}尾号\d{4}的?(?:(?!储蓄|借记|账户)[^,;。!¥\d]){0,6}信用卡[^。!¥]{0,20}还款',
  );

  /// 自己的钱挪地方，通知只说了一边：是进了这个账户，还是从这儿出去。同样写着「充值」「提现」，银行和钱包说的正相反。
  static bool _comesIn(String said, _AmountHit amount, bool bank) {
    if (amount.sign != 0) return amount.sign > 0;
    if (bank && _cardRepaidRe.hasMatch(said)) return true;
    return !(bank ? _outOfBankRe : _outOfWalletRe).hasMatch(said) && _intoRe.hasMatch(said);
  }

  // ---------------------------------------------------------------- 商户

  static final List<RegExp> _merchantRe = <RegExp>[
    // 招商银行「在【财付通-美团】发生快捷支付扣款」，工商银行「支出(消费支付宝-淘宝)35元」。
    RegExp(r'在\s*【([^】]+)】'),
    RegExp(r'支出\((?:消费|快捷支付|网上支付)([^)]+)\)'),
    RegExp(r'商户全名[:：]?\s*([^，,。；;\s]+)'),
    RegExp(r'商户名称[:：]?\s*([^，,。；;\s]+)'),
    RegExp(r'商户[:：]\s*([^，,。；;\s]+)'),
    RegExp(r'商家[:：]?\s*(?!已|会|将)([^，,。；;\s]+)'),
    RegExp(r'收款方[:：]?\s*([^，,。；;\s]+)'),
    RegExp(r'收款人[:：]?\s*([^，,。；;\s]+)'),
    RegExp(r'向\s*(?![您你]|尾号|账户)(.+?)\s*(?:付款|转账|支付)'),
    RegExp(r'(?:付款|支付|转账)[^给]{0,12}给\s*([^，,。；;\s]+)'),
    RegExp(r'在\s*(.+?)\s*(?:成功|已)?(?:快捷支付|网上支付|消费|付款|支付)'),
    RegExp(r'来自\s*([^，,。；;\s]+)'),
  ];

  static final RegExp _merchantTrimRe = RegExp(r'^[-:：，,。.、\s]+|[-:：，,。.、\s]+$');
  static final RegExp _digitsOnlyRe = RegExp(r'^[\d.,¥]+$');

  /// 商户名到括号为止：「肯德基（已立减2元）」的门店/活动后缀不是商户的一部分。
  static const String _merchantStopChars = '()（）【】[]{}<>《》';

  String _merchant(String combined, String title, SourceProfile profile) {
    for (final re in _merchantRe) {
      final m = re.firstMatch(combined);
      final raw = m?.group(1);
      final cleaned = _cleanMerchant(raw);
      if (cleaned.isNotEmpty) return cleaned;
    }
    if (!profile.titleFallbackMerchant) return '';
    // 「交易提醒」「支付凭证」说的是这是一条什么通知，不是哪家店：当成店名，改过一次类别，以后每一笔都会跟着归过去。
    final fallback = _withoutAppName(title, profile);
    return isNoticeLabel(fallback) ? '' : _cleanMerchant(fallback);
  }

  static String _withoutAppName(String s, SourceProfile profile) =>
      profile.appTitleNames.fold(s, (rest, name) => rest.replaceAll(name, ''));

  /// 「(特约)美团」：开头括号里的是标注。
  static final RegExp _merchantTagRe = RegExp(r'^\([^)]*\)');

  String _cleanMerchant(String? raw) {
    if (raw == null) return '';
    var s = raw.trim().replaceFirst(_merchantTagRe, '');
    for (var i = 0; i < s.length; i++) {
      if (_merchantStopChars.contains(s[i])) {
        s = s.substring(0, i);
        break;
      }
    }
    s = s.replaceAll(_merchantTrimRe, '').trim();
    if (s.isEmpty || _digitsOnlyRe.hasMatch(s)) return '';
    if (s.runes.length > 30) {
      s = String.fromCharCodes(s.runes.take(30));
    }
    return s;
  }

  // ---------------------------------------------------------------- 卡号

  static final List<RegExp> _cardTailRe = <RegExp>[
    RegExp(r'尾号\s*:?\s*\*?(\d{4})(?!\d)'),
    RegExp(r'卡号\s*:?\s*\**(\d{4})(?!\d)'),
    RegExp(r'\*{2,}\s*(\d{4})(?!\d)'),
    RegExp(r'\((\d{4})\)'),
    RegExp(r'(?:账户|账号|借记卡|储蓄卡|信用卡)\s*\*?(\d{4})(?![\d年月日.:/\-])'),
  ];

  /// 「您尾号 1234 的卡」：说的就是我这张。
  static final RegExp _mineRe = RegExp(r'[您你](?:(?![向给至到往转])[^,;。!\d]){0,14}$');

  /// 「向尾号 8888 的账户转账」「提现到招商银行(6876)」：是钱去的那一头，不是付款的这张卡。
  static final RegExp _theirsRe = RegExp(r'(?:[向给至往]|到(?![账期])|转入|存入|对方)[^,;。!\d]{0,14}$');

  String? _cardTail(String text, {required bool moneyIn}) {
    final tails = [for (final re in _cardTailRe) ...re.allMatches(text)];
    String before(Match m) => text.substring(0, m.start);
    final mine = tails.where((m) => _mineRe.hasMatch(before(m))).firstOrNull ??
        tails.where((m) => moneyIn || !_theirsRe.hasMatch(before(m))).firstOrNull;
    return mine?.group(1);
  }

  // ---------------------------------------------------------------- 时间

  /// 「12月24日10:01」「12月24日10时1分」「2026-12-24 10:01:05」；没写年份的「12-24」后面得跟着几点，不然是「分期 3/12」。
  static final RegExp _dateTimeRe = RegExp(
    r'(?:(20\d\d)[年\-/.])?(\d{1,2})([月\-/.])(\d{1,2})[日号]?\s*(?:(\d{1,2})[:时点](\d{1,2})(?:[:分](\d{1,2})(?!\d))?)?',
  );

  /// 这个日子说的是别的事：「本期还款日 01 月 05 日」「请于 05 日前」。
  static final RegExp _otherDayRe = RegExp(r'(?:还款日|到期日?|有效期|截[止至]|账单日|出账日|生效|将于|预计|最迟)[^,;。!\d]{0,4}$');
  static final RegExp _deadlineRe = RegExp(r'前|到期|截止|起');

  /// 银行短信常带交易时间。只写了日子的（中国银行）：当天的就是通知来的这一刻，不能记成 0 点 —— 同一次付款，
  /// 支付宝那条是 10:01，差这么多就认不出是同一笔，要记两遍；不是当天的写中午 12 点，服务端知道那是「只有日子」。
  DateTime _extractOccurredAt(String text, _AmountHit amount, RawNotification n) {
    final postedAt = n.postedAt;
    // 通知是付完就推的，隔了好多天的日期说的不是它；分享、粘贴进来的可以是去年的。
    final days = kIosImportSources.contains(n.packageName) ? 366 : 7;
    final oldest = postedAt.subtract(Duration(days: days));
    final newest = postedAt.add(const Duration(minutes: 10));
    for (final m in _dateTimeRe.allMatches(text)) {
      final timed = m[5] != null;
      if (m[3] != '月' && m[1] == null && (m[3] == '.' || !timed)) continue;
      final before = text.substring(0, m.start);
      if (_numberTailRe.hasMatch(before) || _otherDayRe.hasMatch(before)) continue;
      if (!_inPoint(text, amount, m.start)) continue;
      if (_deadlineRe.matchAsPrefix(text, m.end) != null) continue;
      final [month, day] = [int.parse(m[2]!), int.parse(m[4]!)];
      final [hour, minute, second] = timed
          ? [int.parse(m[5]!), int.parse(m[6]!), int.parse(m[7] ?? '0')]
          : [12, 0, 0];
      if (month < 1 || month > 12 || day < 1 || day > 31) continue;
      if (hour > 23 || minute > 59 || second > 59) continue;
      for (final year in m[1] == null ? [postedAt.year, postedAt.year - 1] : [int.parse(m[1]!)]) {
        final when = DateTime(year, month, day, hour, minute, second);
        final sameDay = when.year == postedAt.year && when.month == postedAt.month && when.day == postedAt.day;
        if (!timed && sameDay) return postedAt;
        if (!when.isAfter(newest) && !when.isBefore(oldest)) return when;
      }
    }
    return postedAt;
  }
}
