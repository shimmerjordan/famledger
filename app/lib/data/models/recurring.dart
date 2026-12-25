import 'json_utils.dart';

/// 周期账单：每周 / 每月 / 每季 / 每年固定的一笔收支或转账，到日子服务端自己记上
/// （server/src/modules/recurring.js）。真的那笔账（通知、导入、手动）来了会把自动记的替下去，不会记两遍。
class Recurring {
  const Recurring({
    required this.id,
    required this.name,
    this.type = 'expense',
    this.amountCents = 0,
    this.amountVaries = false,
    this.currency = 'CNY',
    this.accountId,
    this.toAccountId,
    this.fundId,
    this.toFundId,
    this.categoryId,
    this.memberId,
    this.note,
    this.offBalance = false,
    this.period = month,
    this.nextOn = '',
    this.endOn,
    this.enabled = true,
  });

  static const String week = 'week';
  static const String month = 'month';
  static const String quarter = 'quarter';
  static const String year = 'year';

  static const List<String> periods = [week, month, quarter, year];

  static const Map<String, String> periodLabels = {
    week: '每周',
    month: '每月',
    quarter: '每季',
    year: '每年',
  };

  final String id;

  /// 名字，也是自动记的那笔的商户。和账单里的商户名一致，才认得出是同一笔。
  final String name;

  /// expense | income | transfer
  final String type;
  final int amountCents;

  /// 金额每期不一样（水电费）：按上一期估着记，记成待确认。
  final bool amountVaries;
  final String currency;
  final String? accountId;
  final String? toAccountId;
  final String? fundId;
  final String? toFundId;
  final String? categoryId;
  final String? memberId;
  final String? note;
  final bool offBalance;

  /// [week] | [month] | [quarter] | [year]
  final String period;

  /// 下一次记在哪天，`YYYY-MM-DD`。
  final String nextOn;

  /// 到这天为止（含），`YYYY-MM-DD`；null = 一直记下去。
  final String? endOn;
  final bool enabled;

  bool get isExpense => type == 'expense';
  bool get isIncome => type == 'income';
  bool get isTransfer => type == 'transfer';

  String get periodLabel => periodLabels[period] ?? '每月';

  /// 摊到一个月是多少：周按 52/12、季除以 3、年除以 12，四舍五入到分。页头「每月固定」合计用。
  int get monthlyCents => switch (period) {
    week => (amountCents * 52 / 12).round(),
    quarter => (amountCents / 3).round(),
    year => (amountCents / 12).round(),
    _ => amountCents,
  };

  /// 「每月 5 号」「每周五」「每季 5 号」「每年 3 月 5 日」。[nextOn] 不像样时只剩周期。
  String get scheduleLabel => scheduleLabelOf(period, nextOn);

  static String scheduleLabelOf(String period, String nextOn) {
    final label = periodLabels[period] ?? '每月';
    final on = DateTime.tryParse(nextOn);
    if (on == null) return label;
    return switch (period) {
      week => '每周${const ['一', '二', '三', '四', '五', '六', '日'][on.weekday - 1]}',
      year => '每年 ${on.month} 月 ${on.day} 日',
      _ => '$label ${on.day} 号',
    };
  }

  factory Recurring.fromJson(Map<String, dynamic> json) => Recurring(
    id: jsonString(json['id']),
    name: jsonString(json['name']),
    type: jsonString(json['type'], 'expense'),
    amountCents: jsonInt(json['amountCents']),
    amountVaries: jsonBool(json['amountVaries']),
    currency: jsonString(json['currency'], 'CNY'),
    accountId: jsonStringOrNull(json['accountId']),
    toAccountId: jsonStringOrNull(json['toAccountId']),
    fundId: jsonStringOrNull(json['fundId']),
    toFundId: jsonStringOrNull(json['toFundId']),
    categoryId: jsonStringOrNull(json['categoryId']),
    memberId: jsonStringOrNull(json['memberId']),
    note: jsonStringOrNull(json['note']),
    offBalance: jsonBool(json['offBalance']),
    period: jsonString(json['period'], month),
    nextOn: jsonString(json['nextOn']),
    endOn: jsonStringOrNull(json['endOn']),
    enabled: jsonBool(json['enabled'], true),
  );

  Map<String, dynamic> toJson() {
    final json = <String, dynamic>{
      'id': id,
      'name': name,
      'type': type,
      'amountCents': amountCents,
      'amountVaries': amountVaries,
      'currency': currency,
      'offBalance': offBalance,
      'period': period,
      'nextOn': nextOn,
      'enabled': enabled,
    };
    putIfNotNull(json, 'accountId', accountId);
    putIfNotNull(json, 'toAccountId', toAccountId);
    putIfNotNull(json, 'fundId', fundId);
    putIfNotNull(json, 'toFundId', toFundId);
    putIfNotNull(json, 'categoryId', categoryId);
    putIfNotNull(json, 'memberId', memberId);
    putIfNotNull(json, 'note', note);
    putIfNotNull(json, 'endOn', endOn);
    return json;
  }
}

/// 从历史流水里认出来的一笔固定收支（`GET /recurring/suggestions`）：只是建议，点了「设为周期账单」才生效。
class RecurringSuggestion {
  const RecurringSuggestion({
    required this.key,
    required this.name,
    this.type = 'expense',
    this.amountCents = 0,
    this.amountVaries = false,
    this.currency = 'CNY',
    this.accountId,
    this.toAccountId,
    this.fundId,
    this.toFundId,
    this.categoryId,
    this.memberId,
    this.period = Recurring.month,
    this.count = 0,
    this.lastOn = '',
    this.nextOn = '',
    required this.transactionId,
  });

  /// 忽略时回给服务端的键。
  final String key;
  final String name;
  final String type;
  final int amountCents;
  final bool amountVaries;
  final String currency;
  final String? accountId;
  final String? toAccountId;
  final String? fundId;
  final String? toFundId;
  final String? categoryId;
  final String? memberId;
  final String period;

  /// 出现过几个月。
  final int count;
  final String lastOn;
  final String nextOn;

  /// 最近那一笔：建规则时照抄它的板块、账户、类别。
  final String transactionId;

  bool get isIncome => type == 'income';
  bool get isTransfer => type == 'transfer';

  String get scheduleLabel => Recurring.scheduleLabelOf(period, nextOn);

  factory RecurringSuggestion.fromJson(Map<String, dynamic> json) => RecurringSuggestion(
    key: jsonString(json['key']),
    name: jsonString(json['name']),
    type: jsonString(json['type'], 'expense'),
    amountCents: jsonInt(json['amountCents']),
    amountVaries: jsonBool(json['amountVaries']),
    currency: jsonString(json['currency'], 'CNY'),
    accountId: jsonStringOrNull(json['accountId']),
    toAccountId: jsonStringOrNull(json['toAccountId']),
    fundId: jsonStringOrNull(json['fundId']),
    toFundId: jsonStringOrNull(json['toFundId']),
    categoryId: jsonStringOrNull(json['categoryId']),
    memberId: jsonStringOrNull(json['memberId']),
    period: jsonString(json['period'], Recurring.month),
    count: jsonInt(json['count']),
    lastOn: jsonString(json['lastOn']),
    nextOn: jsonString(json['nextOn']),
    transactionId: jsonString(json['transactionId']),
  );
}
