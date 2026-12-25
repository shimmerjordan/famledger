/// 同一次付款，手机上可能收到好几遍；也可能真的又付了一次。分清这两样只在这里。
///
/// 收到好几遍的有四种：系统重新接上监听时把还挂着的再给一遍；应用自己刷新一下；同一句话前后脚弹两条；
/// 微信单独弹一条、又在折叠的那条里写一遍。都不是的，就是又付了一次 —— 哪怕一个字都不差：给两个人买票，两分钟里各付 2 块。
///
/// 几个应用各说一遍的（微信、银行、短信）不归这里管，由服务端合成一笔（server/src/lib/same_money.js）。
library;

import 'dart:convert';

/// 同一句话隔这么近又来一遍，是同一条。
const Duration kEchoWindow = Duration(seconds: 15);

/// 微信折叠的那条，最晚隔这么久还会跟着单独的那条更新。
const Duration kSummaryWindow = Duration(seconds: 60);

/// 应用自己刷新、同一段文字又贴了一遍：这么久以内都算同一条。
const Duration kRepeatWindow = Duration(minutes: 10);

/// 隔了多久才到的还算数：监听断过、重新接上时往回补的（原生那边 Notices.CATCH_UP_MS 一样长），短信 App 又弹了一遍的。
const Duration kLateWindow = Duration(hours: 24);

/// 看过的记多久。比 [kLateWindow] 长，不然补回来的会当成头一回见。
const Duration kSightingsTtl = Duration(days: 2);
const int kMaxSightings = 400;

/// 看过的一条付款通知。
class Sighting {
  const Sighting({
    required this.captureId,
    required this.app,
    required this.at,
    required this.text,
    required this.phrase,
    this.key = '',
    this.type = 'expense',
    this.amountCents,
    this.isSummary = false,
    this.isFresh = false,
    this.isOwnTime = false,
    this.isDated = false,
    this.isPaired = false,
    this.isUndone = false,
    this.tellsLeft = false,
  });

  /// [said] 是归一化以后的原文。
  factory Sighting.of({
    required String captureId,
    required String app,
    required DateTime at,
    required String said,
    String key = '',
    String type = 'expense',
    int? amountCents,
    bool isSummary = false,
    bool isFresh = false,
    bool isOwnTime = false,
  }) => Sighting(
    captureId: captureId,
    app: app,
    at: at,
    text: captureHash(app, said),
    phrase: captureHash(app, said.replaceFirst(_count, '')),
    key: key,
    type: type,
    amountCents: amountCents,
    isSummary: isSummary,
    isFresh: isFresh,
    isOwnTime: isOwnTime,
    isDated: _dated.hasMatch(said),
    tellsLeft: _left.hasMatch(said),
  );

  /// 「12月25日10:01」「2026-12-25 10:01:05」。
  static final RegExp _dated = RegExp(r'\d[月\-/.]\d{1,2}[日号]?\s*\d{1,2}[:时点]\d');

  /// 「余额984.00元」「可用额度:人民币35224.32元」。是 0 的不算：钱放在理财里、用多少转多少的卡，付几次都是 0。
  static final RegExp _left = RegExp(r'(?:余额|额度|结余|结存)[^\d,;。]{0,8}(?!0+(?:\.0+)?(?![.\d]))\d');

  /// 几条没看的叠在一起：「微信 [2条]微信支付: 已支付¥2.00」，小米的短信也这么写。
  static final RegExp _count = RegExp(r'\[\d+条\]\s*');

  /// 算在哪一笔上。
  final String captureId;
  final String app;

  /// 通知上的时间；粘贴、分享进来的没有，就是收到的那一刻。
  final DateTime at;

  /// 原文，和去掉「[2条]」以后的原文。只存哈希。
  final String text;
  final String phrase;

  /// 系统给这条通知的编号；粘贴、分享进来的没有。
  final String key;
  final String type;

  /// 没写多少的是 null。
  final int? amountCents;

  /// 是折叠的那条，不是单独的那条。
  final bool isSummary;

  /// 同一个编号上一回弹的已经收走了，这是新弹的，不是刷新。
  final bool isFresh;

  /// [at] 是短信自己写的时间：刷新了、重弹了都不变，变了就是另一条短信。
  final bool isOwnTime;

  /// 写着几月几日几点付的。
  final bool isDated;

  /// 写着付完还剩多少。
  final bool tellsLeft;

  /// 折叠的那条和单独的那条已经配成一对：折叠的那条再写一遍，说的就是下一笔。
  final bool isPaired;

  /// 撤销过。粘贴、分享进来的，同样的话再来一遍就重记；通知再弹还是那一条，不重记。
  final bool isUndone;

  Sighting copyWith({String? captureId, bool? isPaired, bool? isUndone}) => Sighting(
    captureId: captureId ?? this.captureId,
    app: app,
    at: at,
    text: text,
    phrase: phrase,
    key: key,
    type: type,
    amountCents: amountCents,
    isSummary: isSummary,
    isFresh: isFresh,
    isOwnTime: isOwnTime,
    isDated: isDated,
    tellsLeft: tellsLeft,
    isPaired: isPaired ?? this.isPaired,
    isUndone: isUndone ?? this.isUndone,
  );

  /// 同一条通知又给了一遍：同一刻的，编号一样，或者（短信 App 重新弹的，编号会变）说的是同一句话。
  /// 折叠的那条和单独的那条也会在同一刻，那是一对，不是又给了一遍：不配上，下一笔会被它领走。
  bool _isRedeliveryOf(Sighting s) =>
      key.isNotEmpty && s.app == app && s.at == at && (s.key == key || (s.isSummary == isSummary && s.phrase == phrase));

  bool _repeats(Sighting s) {
    if (s.app != app || (s.isUndone && key.isEmpty)) return false;
    final gap = at.difference(s.at).abs();
    if (s.text == text) {
      if (gap <= kEchoWindow) return true;
      // 没收走、原样又贴了一遍，是刷新。连余额都一样的，换了编号也是同一次：付过钱，余额一定变。
      if (gap < kRepeatWindow && (tellsLeft || (s.key == key && !isFresh && !isOwnTime))) return true;
      // 写着几点付的，隔了半天又来一遍，说的还是那一次。十分钟以内的说不准：同一分钟里可以付两次，短信一字不差。
      if (isDated && gap >= kRepeatWindow) return true;
    }
    return s.isSummary != isSummary && !s.isPaired && s.amountCents == amountCents && s.type == type && gap <= kSummaryWindow;
  }

  Map<String, dynamic> toJson() => {
    'id': captureId,
    'app': app,
    'at': at.millisecondsSinceEpoch,
    'text': text,
    'phrase': phrase,
    if (key.isNotEmpty) 'key': key,
    'type': type,
    if (amountCents != null) 'cents': amountCents,
    if (isSummary) 'summary': true,
    if (isPaired) 'paired': true,
    if (isUndone) 'undone': true,
  };

  /// 形状不对（坏文件、老版本留下的）回 null。
  static Sighting? fromJson(Object? json) {
    if (json is! Map) return null;
    final at = json['at'];
    final id = json['id'];
    if (at is! int || id is! String) return null;
    return Sighting(
      captureId: id,
      app: '${json['app'] ?? ''}',
      at: DateTime.fromMillisecondsSinceEpoch(at),
      text: '${json['text'] ?? ''}',
      phrase: '${json['phrase'] ?? ''}',
      key: '${json['key'] ?? ''}',
      type: '${json['type'] ?? 'expense'}',
      amountCents: (json['cents'] as num?)?.toInt(),
      isSummary: json['summary'] == true,
      isPaired: json['paired'] == true,
      isUndone: json['undone'] == true,
    );
  }
}

/// 新来的一条怎么算。
class Recognition {
  const Recognition({this.same, this.isQuiet = false, this.apartFrom = const []});

  /// 说的是同一次付款的那条；头一回见是 null。
  final Sighting? same;

  /// 还是那条通知（又给了一遍、刷新了一下、折叠的那条跟着写了一遍），不是又弹了一条：没有新的事，提都不用提。
  final bool isQuiet;

  /// 同一句话、确实又弹了一次的那几笔：这是又付了一次，服务端别把它们并成一笔。
  final List<String> apartFrom;
}

/// 拿新来的 [now] 和 [seen]（旧的在前）比，顺手把它记进去，过期的丢掉。
Recognition recognize(Sighting now, List<Sighting> seen) {
  seen.removeWhere((s) => now.at.difference(s.at).abs() > kSightingsTtl);
  if (seen.length >= kMaxSightings) seen.removeRange(0, seen.length - kMaxSightings + 1);

  final again = seen.where(now._isRedeliveryOf).firstOrNull;
  if (again != null) return Recognition(same: again, isQuiet: true);

  final i = seen.lastIndexWhere(now._repeats);
  if (i >= 0) {
    final same = seen[i];
    final isPair = same.isSummary != now.isSummary;
    final mine = now.copyWith(captureId: same.captureId, isPaired: isPair || same.isPaired);
    if (isPair) seen[i] = same.copyWith(isPaired: true);
    if (!isPair && same.key == now.key) {
      seen[i] = mine; // 刷新过了，挂着的就是新的这条
    } else {
      seen.add(mine);
    }
    return Recognition(same: same, isQuiet: isPair || same.key == now.key);
  }

  seen.add(now);
  return Recognition(apartFrom: apartFrom(now.captureId, seen));
}

/// 和 [captureId] 那条一样的话、却是又弹了一次的那几笔，不管比它早还是比它晚。
List<String> apartFrom(String captureId, List<Sighting> seen) => {
  for (final mine in seen)
    if (mine.captureId == captureId && mine.key.isNotEmpty)
      for (final s in seen)
        if (s.captureId != captureId &&
            s.key.isNotEmpty &&
            !s.isUndone &&
            s.phrase == mine.phrase &&
            mine.at.difference(s.at).abs() < kRepeatWindow)
          s.captureId,
}.take(20).toList();

/// 哈希：16 位十六进制，由两轮**32 位** FNV-1a 拼成。
///
/// 刻意不写 64 位常量：dart2js 的 int 是 double，`0xcbf29ce484222325`
/// 这样的字面量根本编译不过（integer literal can't be represented exactly
/// in JavaScript），`flutter build web` 会直接失败。这里所有中间值都 < 2^53，
/// VM / AOT / dart2js 三处结果完全一致。
String captureHash(String packageName, String normalizedText) {
  final bytes = utf8.encode('$packageName|$normalizedText');
  final first = _fnv1a32(bytes, _fnvOffset32);
  final second = _fnv1a32(bytes, _fnvOffset32 ^ 0xFFFFFFFF);
  return '${_hex8(first)}${_hex8(second)}';
}

const int _fnvOffset32 = 0x811C9DC5;
const int _fnvPrime32 = 0x01000193;

int _fnv1a32(List<int> bytes, int seed) {
  var hash = seed;
  for (final byte in bytes) {
    hash = (hash ^ byte) & 0xFFFFFFFF;
    hash = _mul32(hash, _fnvPrime32);
  }
  return hash;
}

/// `(a * b) mod 2^32`，拆成 16 位半字相乘，中间值最大 ~2^33，
/// 不碰 JS 那条 2^53 的精度红线。
int _mul32(int a, int b) {
  final aLo = a & 0xFFFF;
  final aHi = (a >> 16) & 0xFFFF;
  final bLo = b & 0xFFFF;
  final bHi = (b >> 16) & 0xFFFF;
  final low = aLo * bLo;
  final mid = (aHi * bLo + aLo * bHi) & 0xFFFF;
  return ((mid * 0x10000) + low) & 0xFFFFFFFF;
}

String _hex8(int value) => value.toRadixString(16).padLeft(8, '0');
