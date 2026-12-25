/// 商户记忆：同一家店以前记在哪个类别、板块、账户。
///
/// 由服务端从历史流水里算好（`GET /transactions/merchants`，server/src/lib/merchant_memory.js），
/// 客户端缓存一份，记一笔时带出来、通知自动记账时优先于模型用。商户名的归一化两端必须一致：
/// 同一组黄金数据（server/test/fixtures/merchant_golden.json）两边各测一遍。
library;

const int _maxLabel = 40;

/// 支付渠道自己加的前缀：「财付通-中国移动」说的是中国移动。
const String _payNames = '财付通|支付宝|微信支付|京东支付|云闪付|银联|美团支付|抖音支付|快捷支付|网上支付';
final RegExp _payPrefix = RegExp('^(?:$_payNames)\\s*[-_—–:：·|/（(]\\s*');

/// 给人看时去掉的那一截。带括号的不算，那是公司全名：「支付宝（中国）网络技术有限公司」。
final RegExp _payTag = RegExp('^(?:(?:$_payNames)\\s*[-_—–:：·|/]\\s*){1,2}(?=\\S)');
final RegExp _edge = RegExp(r'[\s\p{P}]', unicode: true);
final RegExp _separators = RegExp(r'[\s\p{P}]+', unicode: true);
final RegExp _longDigits = RegExp(r'\d{5,}');
final RegExp _spaces = RegExp(r'\s+');

/// 商户名 → 比对用的键 + 显示用的名字；空的、全是标点或长数字的认不出来，返回 null。
/// 与 server/src/lib/subscription_detect.js 的 merchantOf 同一口径（只看商户，不看备注）。
({String key, String label})? merchantNameOf(String? raw) {
  var s = _cut((raw ?? '').trim(), 200);
  if (s.isEmpty) return null;
  s = _halfWidth(s);
  for (var i = 0; i < 2 && _payPrefix.hasMatch(s); i++) {
    s = s.replaceFirst(_payPrefix, '');
  }
  final label = _cut(_trimEdges(s.replaceAll(_longDigits, '')).replaceAll(_spaces, ' '), _maxLabel);
  final key = _cut(merchantKeyOf(label), _maxLabel);
  return key.isEmpty ? null : (key: key, label: label);
}

/// 店名给人看的样子：「财付通-巷口面馆」就是巷口面馆。
/// 存的还是原话：同一笔钱几条通知都说一遍，服务端靠它分得出走的是哪个渠道（server/src/lib/same_money.js）。
String shopLabel(String? merchant) => (merchant ?? '').trim().replaceFirst(_payTag, '');

/// 只写了走哪个渠道、或者这是一条什么通知，没说是哪家店：「财付通」「支付宝（中国）网络技术有限公司」「交易提醒」「微信支付凭证」。
/// 拿它当店，改过一次类别，以后走支付宝的每一笔都会跟着归过去。与 server/src/lib/subscription_detect.js 的 NOT_A_SHOP 同一口径。
final RegExp _notAShop = RegExp(
  r'^(?:(?:支付宝|财付通|微信|京东|云闪付|银联|美团|抖音|快捷|网上|alipay)?(?:支付|付款|收款)(?:科技|有限公司)*'
  r'|(?:支付宝|财付通|微信|云闪付|银联|alipay)(?:中国|网络技术|科技|有限公司)*|中国网络技术有限公司'
  r'|交易|扣款|扣费|消费|支出|收入|到账|入账|退款|转账|还款|缴费|账单|账户|资金|余额|动账|变动|订单|生活|服务|系统|安全|新'
  r'|通知|提醒|消息|动态|信息|助手|凭证|成功|完成|结果|详情|明细|中心|管家)+$',
);

/// [name] 不是店名（空的也算）。
bool isNoticeLabel(String? name) {
  final key = merchantKeyOf(merchantNameOf(name)?.label ?? '');
  return key.isEmpty || _notAShop.hasMatch(key);
}

/// 只做大小写、空格、标点的归一：联想时拿用户敲到一半的字去比。
String merchantKeyOf(String s) => _halfWidth(s).toLowerCase().replaceAll(_separators, '');

String _cut(String s, int max) => s.length > max ? s.substring(0, max) : s;

/// 全角转半角。服务端用的是 NFKC，商户名里会碰到的就是这一段。
String _halfWidth(String s) => String.fromCharCodes([
  for (final c in s.codeUnits)
    if (c >= 0xFF01 && c <= 0xFF5E) c - 0xFEE0 else if (c == 0x3000) 0x20 else c,
]);

/// 收尾的括号 → 它的另一半（全角圆括号已经转成半角）。
const Map<String, String> _opener = {
  ')': '(', ']': '[', '}': '{', '】': '【', '」': '「', '』': '『', '》': '《', '〉': '〈', //
};

/// 去掉两头的空白和标点。末尾的括号在里面有另一半的留着：「盒马鲜生(浦东店)」不能收成「盒马鲜生(浦东店」。
String _trimEdges(String s) {
  final chars = [for (final r in s.runes) String.fromCharCode(r)];
  var start = 0;
  var end = chars.length;
  while (start < end && _edge.hasMatch(chars[start])) {
    start++;
  }
  while (end > start &&
      _edge.hasMatch(chars[end - 1]) &&
      !chars.sublist(start, end - 1).contains(_opener[chars[end - 1]])) {
    end--;
  }
  return chars.sublist(start, end).join();
}

/// 一家店（按收支方向各算各的）以前一直怎么记。
class MerchantHabit {
  const MerchantHabit({
    required this.key,
    required this.label,
    this.type = 'expense',
    this.categoryId,
    this.fundId,
    this.accountId,
    this.amountCents,
    this.currency = 'CNY',
    this.count = 1,
    this.stable = false,
    this.lastOn = '',
  });

  final String key;
  final String label;

  /// expense | income
  final String type;
  final String? categoryId;
  final String? fundId;
  final String? accountId;

  /// 每次都是这个数（月费、固定车票）才有。
  final int? amountCents;
  final String currency;
  final int count;

  /// 以前记的都一致：可以直接信。
  final bool stable;
  final String lastOn;

  factory MerchantHabit.fromJson(Map<String, dynamic> json) => MerchantHabit(
    key: json['key']?.toString() ?? '',
    label: json['label']?.toString() ?? '',
    type: json['type']?.toString() ?? 'expense',
    categoryId: json['categoryId']?.toString(),
    fundId: json['fundId']?.toString(),
    accountId: json['accountId']?.toString(),
    amountCents: (json['amountCents'] as num?)?.toInt(),
    currency: json['currency']?.toString() ?? 'CNY',
    count: (json['count'] as num?)?.toInt() ?? 1,
    stable: json['stable'] == true,
    lastOn: json['lastOn']?.toString() ?? '',
  );
}

/// 整份记忆，最近用过的在前。
class MerchantMemory {
  MerchantMemory(List<MerchantHabit> items) : items = List.unmodifiable(items);

  /// `{items: [...]}`；形状不对的当没有。
  factory MerchantMemory.fromJson(Map<String, dynamic> json) {
    final raw = json['items'];
    return MerchantMemory([
      if (raw is List)
        for (final e in raw)
          if (e is Map) MerchantHabit.fromJson(e.cast<String, dynamic>()),
    ]);
  }

  static final MerchantMemory empty = MerchantMemory(const []);

  /// 以前记得都一致的，和不一致的：给自动记账当置信度用（与服务端 STABLE/UNSTABLE_CONFIDENCE 一致）。
  static const double stableConfidence = 0.9;
  static const double unstableConfidence = 0.6;

  final List<MerchantHabit> items;

  late final Map<String, MerchantHabit> _byKey = {
    for (final h in items.reversed) '${h.type}|${h.key}': h,
  };

  bool get isEmpty => items.isEmpty;

  MerchantHabit? find(String type, String? merchant) {
    if (items.isEmpty) return null;
    final name = merchantNameOf(merchant);
    return name == null ? null : _byKey['$type|${name.key}'];
  }

  /// 敲了几个字之后的联想：开头对得上的在前，其余按最近用过排。已经敲全的不再给。
  List<MerchantHabit> suggest(String type, String input, {int limit = 4}) {
    final typed = merchantKeyOf(input);
    if (typed.isEmpty) return const [];
    final head = <MerchantHabit>[];
    final rest = <MerchantHabit>[];
    for (final h in items) {
      if (h.type != type || h.key == typed) continue;
      if (h.key.startsWith(typed)) {
        head.add(h);
      } else if (h.key.contains(typed)) {
        rest.add(h);
      }
    }
    return [...head, ...rest].take(limit).toList();
  }

  /// 「常记」：记过至少 [minCount] 次的，次数多的在前。
  List<MerchantHabit> frequent(String type, {int limit = 4, int minCount = 2}) {
    final list = [
      for (final h in items)
        if (h.type == type && h.count >= minCount) h,
    ];
    // 次数一样的保持原来的次序（最近用过的在前）；List.sort 不保证稳定，带上下标比。
    final order = {for (var i = 0; i < list.length; i++) list[i]: i};
    list.sort((a, b) => a.count != b.count ? b.count.compareTo(a.count) : order[a]!.compareTo(order[b]!));
    return list.take(limit).toList();
  }

  /// 内容变没变：自动记账的管线拿它判断要不要重新装配。
  late final String fingerprint = items.isEmpty
      ? ''
      : '${items.length}:${Object.hashAll([
          for (final h in items) Object.hash(h.type, h.key, h.categoryId, h.fundId, h.accountId, h.stable),
        ])}';
}
