import '../../core/dates.dart';
import 'json_utils.dart';

/// 一笔流水。金额永远是正数，方向由 [type] 决定。
class Transaction {
  const Transaction({
    required this.id,
    required this.clientId,
    required this.type,
    required this.amountCents,
    required this.occurredAt,
    this.currency = 'CNY',
    this.toAmountCents,
    this.toCurrency,
    this.accountId,
    this.toAccountId,
    this.fundId,
    this.toFundId,
    this.categoryId,
    this.memberId,
    this.merchant,
    this.note,
    this.tags = const [],
    this.source = 'manual',
    this.status = 'confirmed',
    this.confidence,
    this.rawText,
    this.sourceApp,
    this.captureId,
    this.duplicateOfId,
    this.createdBy,
    this.createdAt,
    this.updatedAt,
    this.deletedAt,
    this.seq,
    this.offBalance = false,
    this.pendingSync = false,
    this.sameAs,
    this.replaced,
    this.balanceHeld = false,
    this.recurringId,
  });

  static const String typeExpense = 'expense';
  static const String typeIncome = 'income';
  static const String typeTransfer = 'transfer';

  static const Map<String, String> typeLabels = {
    typeExpense: '支出',
    typeIncome: '收入',
    typeTransfer: '转账',
  };

  static const Map<String, String> sourceLabels = {
    'manual': '手动',
    'notification': '通知',
    'share': '分享',
    'import': '导入',
    'recurring': '周期',
  };

  static const Map<String, String> statusLabels = {
    'confirmed': '已确认',
    'pending': '待确认',
    'duplicate': '疑似重复',
    'void': '已作废',
  };

  final String id;
  final String clientId;

  /// expense | income | transfer
  final String type;
  final int amountCents;
  final String currency;

  /// 跨币种转账：转入一侧到账多少、什么币（转入账户的币种）。同币种转账是 null。
  final int? toAmountCents;
  final String? toCurrency;
  final DateTime occurredAt;
  final String? accountId;
  final String? toAccountId;
  final String? fundId;
  final String? toFundId;
  final String? categoryId;
  final String? memberId;
  final String? merchant;
  final String? note;
  final List<String> tags;

  /// manual | notification | share | import | recurring
  final String source;

  /// confirmed | pending | duplicate | void
  final String status;
  final double? confidence;
  final String? rawText;
  final String? sourceApp;
  final String? captureId;
  final String? duplicateOfId;
  final String? createdBy;
  final DateTime? createdAt;
  final DateTime? updatedAt;
  final DateTime? deletedAt;
  final int? seq;

  /// 不计入账户余额：照常进收支统计、板块余额和预算，只是不加减真账户的余额
  /// （余额靠账户里的「现在余额」校准）。账单导入默认这样记。老服务端没这个字段时当 false。
  final bool offBalance;

  /// 仅客户端：还在 outbox 里等着发给服务端。
  final bool pendingSync;

  /// 仅本次响应：这笔钱登记物品、借还的时候已经记过了，手记的这条标成重复、没有再算（`POST /transactions` 顶层
  /// `sameAs`）。不入 JSON —— 它是一次性的提示，不是行的属性；需要持久判断重复看 `status == 'duplicate'`。
  final TxRef? sameAs;

  /// 仅本次响应：手记的这笔替下了自动记的那一笔 —— 周期账单到日子记的，或者付款时抓到的（顶层 `replaced`）。不入 JSON。
  final TxRef? replaced;

  /// 仅本次响应：账户余额是后来照实填过的，早把这笔旧账算在里面了，没再动它（顶层 `balanceHeld`）。不入 JSON。
  final bool balanceHeld;

  /// 仅本次响应：这笔属于哪条周期账单（`GET /transactions/:id` 顶层 `recurringId`）。不入 JSON。
  final String? recurringId;

  bool get isExpense => type == typeExpense;
  bool get isIncome => type == typeIncome;
  bool get isTransfer => type == typeTransfer;
  bool get isDeleted => deletedAt != null;
  bool get isPending => status == 'pending';
  bool get isDuplicate => status == 'duplicate';

  /// 自动记下的，通知里只说付了、没说多少：等人补上才算数。
  bool get needsAmount => amountCents == 0 && status != 'confirmed';

  /// 支出为负、收入为正；转账不带方向（由两侧账户/基金自己决定）。
  int get signedAmountCents => isExpense ? -amountCents : amountCents;

  String get typeLabel => typeLabels[type] ?? type;
  String get sourceLabel => sourceLabels[source] ?? source;
  String get statusLabel => statusLabels[status] ?? status;

  /// 归到哪一天（分组用）。
  String get dayKey => Dates.isoDate(occurredAt);

  factory Transaction.fromJson(Map<String, dynamic> json) => Transaction(
    id: jsonString(json['id']),
    clientId: jsonString(json['clientId']),
    type: jsonString(json['type'], typeExpense),
    amountCents: jsonInt(json['amountCents']),
    currency: jsonString(json['currency'], 'CNY'),
    toAmountCents: jsonIntOrNull(json['toAmountCents']),
    toCurrency: jsonStringOrNull(json['toCurrency']),
    occurredAt: jsonDate(json['occurredAt']),
    accountId: jsonStringOrNull(json['accountId']),
    toAccountId: jsonStringOrNull(json['toAccountId']),
    fundId: jsonStringOrNull(json['fundId']),
    toFundId: jsonStringOrNull(json['toFundId']),
    categoryId: jsonStringOrNull(json['categoryId']),
    memberId: jsonStringOrNull(json['memberId']),
    merchant: jsonStringOrNull(json['merchant']),
    note: jsonStringOrNull(json['note']),
    tags: jsonStringList(json['tags']),
    source: jsonString(json['source'], 'manual'),
    status: jsonString(json['status'], 'confirmed'),
    confidence: jsonDoubleOrNull(json['confidence']),
    rawText: jsonStringOrNull(json['rawText']),
    sourceApp: jsonStringOrNull(json['sourceApp']),
    captureId: jsonStringOrNull(json['captureId']),
    duplicateOfId: jsonStringOrNull(json['duplicateOfId']),
    createdBy: jsonStringOrNull(json['createdBy']),
    createdAt: jsonDateOrNull(json['createdAt']),
    updatedAt: jsonDateOrNull(json['updatedAt']),
    deletedAt: jsonDateOrNull(json['deletedAt']),
    seq: jsonIntOrNull(json['seq']),
    offBalance: jsonBool(json['offBalance']),
    pendingSync: jsonBool(json['pendingSync']),
  );

  /// 只用于**本地缓存**（发给服务端的请求体来自 [TransactionDraft.toJson]）。
  /// 时间写成带偏移的本地串，精度到秒 —— 毫秒对账本没有意义，换来的是
  /// 「换台设备/换个时区读缓存也不会偏一天」。
  Map<String, dynamic> toJson() {
    final json = <String, dynamic>{
      'id': id,
      'clientId': clientId,
      'type': type,
      'amountCents': amountCents,
      'currency': currency,
      'occurredAt': Dates.isoLocal(occurredAt),
    };
    putIfNotNull(json, 'toAmountCents', toAmountCents);
    putIfNotNull(json, 'toCurrency', toCurrency);
    putIfNotNull(json, 'accountId', accountId);
    putIfNotNull(json, 'toAccountId', toAccountId);
    putIfNotNull(json, 'fundId', fundId);
    putIfNotNull(json, 'toFundId', toFundId);
    putIfNotNull(json, 'categoryId', categoryId);
    putIfNotNull(json, 'memberId', memberId);
    putIfNotNull(json, 'merchant', merchant);
    putIfNotNull(json, 'note', note);
    json['tags'] = tags;
    json['source'] = source;
    json['status'] = status;
    putIfNotNull(json, 'confidence', confidence);
    putIfNotNull(json, 'rawText', rawText);
    putIfNotNull(json, 'sourceApp', sourceApp);
    putIfNotNull(json, 'captureId', captureId);
    putIfNotNull(json, 'duplicateOfId', duplicateOfId);
    putIfNotNull(json, 'createdBy', createdBy);
    putIfNotNull(json, 'createdAt', createdAt == null ? null : Dates.isoLocal(createdAt!));
    putIfNotNull(json, 'updatedAt', updatedAt == null ? null : Dates.isoLocal(updatedAt!));
    putIfNotNull(json, 'deletedAt', deletedAt == null ? null : Dates.isoLocal(deletedAt!));
    putIfNotNull(json, 'seq', seq);
    if (offBalance) json['offBalance'] = true;
    if (pendingSync) json['pendingSync'] = true;
    return json;
  }

  Transaction copyWith({
    String? id,
    String? type,
    int? amountCents,
    DateTime? occurredAt,
    String? accountId,
    String? toAccountId,
    String? fundId,
    String? toFundId,
    String? categoryId,
    String? memberId,
    String? merchant,
    String? note,
    List<String>? tags,
    String? source,
    String? status,
    double? confidence,
    DateTime? deletedAt,
    bool? offBalance,
    bool? pendingSync,
    TxRef? sameAs,
    TxRef? replaced,
    bool? balanceHeld,
    String? recurringId,
  }) => Transaction(
    id: id ?? this.id,
    clientId: clientId,
    type: type ?? this.type,
    amountCents: amountCents ?? this.amountCents,
    currency: currency,
    toAmountCents: toAmountCents,
    toCurrency: toCurrency,
    occurredAt: occurredAt ?? this.occurredAt,
    accountId: accountId ?? this.accountId,
    toAccountId: toAccountId ?? this.toAccountId,
    fundId: fundId ?? this.fundId,
    toFundId: toFundId ?? this.toFundId,
    categoryId: categoryId ?? this.categoryId,
    memberId: memberId ?? this.memberId,
    merchant: merchant ?? this.merchant,
    note: note ?? this.note,
    tags: tags ?? this.tags,
    source: source ?? this.source,
    status: status ?? this.status,
    confidence: confidence ?? this.confidence,
    rawText: rawText,
    sourceApp: sourceApp,
    captureId: captureId,
    duplicateOfId: duplicateOfId,
    createdBy: createdBy,
    createdAt: createdAt,
    updatedAt: updatedAt,
    deletedAt: deletedAt ?? this.deletedAt,
    seq: seq,
    offBalance: offBalance ?? this.offBalance,
    pendingSync: pendingSync ?? this.pendingSync,
    sameAs: sameAs ?? this.sameAs,
    replaced: replaced ?? this.replaced,
    balanceHeld: balanceHeld ?? this.balanceHeld,
    recurringId: recurringId ?? this.recurringId,
  );
}

/// 回应里提到的另一笔：被替下的（[Transaction.replaced]）、早就记过的（[Transaction.sameAs]）。
class TxRef {
  const TxRef({required this.id, this.recurringId, this.name = ''});

  final String id;

  /// 它是哪条周期账单记的；不是就没有。
  final String? recurringId;

  /// 周期账单、物品的名字（「房贷」「洗衣机」），或者商户。
  final String name;

  static TxRef? of(Object? raw) {
    final json = jsonMap(raw);
    final id = jsonStringOrNull(json['id']);
    if (id == null) return null;
    return TxRef(
      id: id,
      recurringId: jsonStringOrNull(json['recurringId']),
      name: jsonString(json['name']),
    );
  }
}

/// 记一笔的请求体（`POST /transactions`，带 clientId 幂等）。
class TransactionDraft {
  const TransactionDraft({
    required this.clientId,
    required this.type,
    required this.amountCents,
    required this.occurredAt,
    this.currency = 'CNY',
    this.toAmountCents,
    this.toCurrency,
    this.accountId,
    this.toAccountId,
    this.fundId,
    this.toFundId,
    this.categoryId,
    this.memberId,
    this.merchant,
    this.note,
    this.tags = const [],
    this.source = 'manual',
    this.status = 'confirmed',
    this.confidence,
    this.rawText,
    this.sourceApp,
    this.captureId,
    this.offBalance = false,
    this.accountGuessed = false,
    this.toAccountGuessed = false,
  });

  final String clientId;
  final String type;
  final int amountCents;
  final DateTime occurredAt;
  final String currency;

  /// 跨币种转账的到账金额（按转入账户的币种）；同币种不发。
  final int? toAmountCents;
  final String? toCurrency;
  final String? accountId;
  final String? toAccountId;
  final String? fundId;
  final String? toFundId;
  final String? categoryId;
  final String? memberId;
  final String? merchant;
  final String? note;
  final List<String> tags;
  final String source;
  final String status;
  final double? confidence;
  final String? rawText;
  final String? sourceApp;
  final String? captureId;

  /// 不计入账户余额（见 [Transaction.offBalance]）；只在为真时写进请求体。
  final bool offBalance;

  /// 账户（转账是转出、转入那边各说各的）是替人猜的，没人点过；只在为真时写进请求体。
  /// 付款通知说的是别的账户时，服务端就知道该听通知的，还认得出是同一笔。
  final bool accountGuessed;
  final bool toAccountGuessed;

  Map<String, dynamic> toJson() {
    final json = <String, dynamic>{
      'clientId': clientId,
      'type': type,
      'amountCents': amountCents,
      'currency': currency,
      // 本地墙上时间 + 偏移：服务端按字符串前缀算月/日归属。
      'occurredAt': Dates.isoLocal(occurredAt),
    };
    putIfNotNull(json, 'toAmountCents', toAmountCents);
    putIfNotNull(json, 'toCurrency', toCurrency);
    putIfNotNull(json, 'accountId', accountId);
    putIfNotNull(json, 'toAccountId', toAccountId);
    putIfNotNull(json, 'fundId', fundId);
    putIfNotNull(json, 'toFundId', toFundId);
    putIfNotNull(json, 'categoryId', categoryId);
    putIfNotNull(json, 'memberId', memberId);
    putIfNotNull(json, 'merchant', merchant);
    putIfNotNull(json, 'note', note);
    json['source'] = source;
    json['status'] = status;
    putIfNotNull(json, 'confidence', confidence);
    putIfNotNull(json, 'rawText', rawText);
    putIfNotNull(json, 'sourceApp', sourceApp);
    putIfNotNull(json, 'captureId', captureId);
    json['tags'] = tags;
    if (offBalance) json['offBalance'] = true;
    if (accountGuessed) json['accountGuessed'] = true;
    if (toAccountGuessed) json['toAccountGuessed'] = true;
    return json;
  }

  factory TransactionDraft.fromJson(Map<String, dynamic> json) => TransactionDraft(
    clientId: jsonString(json['clientId']),
    type: jsonString(json['type'], Transaction.typeExpense),
    amountCents: jsonInt(json['amountCents']),
    occurredAt: jsonDate(json['occurredAt']),
    currency: jsonString(json['currency'], 'CNY'),
    toAmountCents: jsonIntOrNull(json['toAmountCents']),
    toCurrency: jsonStringOrNull(json['toCurrency']),
    accountId: jsonStringOrNull(json['accountId']),
    toAccountId: jsonStringOrNull(json['toAccountId']),
    fundId: jsonStringOrNull(json['fundId']),
    toFundId: jsonStringOrNull(json['toFundId']),
    categoryId: jsonStringOrNull(json['categoryId']),
    memberId: jsonStringOrNull(json['memberId']),
    merchant: jsonStringOrNull(json['merchant']),
    note: jsonStringOrNull(json['note']),
    tags: jsonStringList(json['tags']),
    source: jsonString(json['source'], 'manual'),
    status: jsonString(json['status'], 'confirmed'),
    confidence: jsonDoubleOrNull(json['confidence']),
    rawText: jsonStringOrNull(json['rawText']),
    sourceApp: jsonStringOrNull(json['sourceApp']),
    captureId: jsonStringOrNull(json['captureId']),
    offBalance: jsonBool(json['offBalance']),
    accountGuessed: jsonBool(json['accountGuessed']),
    toAccountGuessed: jsonBool(json['toAccountGuessed']),
  );

  /// 离线记账时先给 UI 一条「本地存在」的流水，id 借用 clientId。
  Transaction toOptimisticTransaction() => Transaction(
    id: clientId,
    clientId: clientId,
    type: type,
    amountCents: amountCents,
    currency: currency,
    toAmountCents: toAmountCents,
    toCurrency: toCurrency,
    occurredAt: occurredAt,
    accountId: accountId,
    toAccountId: toAccountId,
    fundId: fundId,
    toFundId: toFundId,
    categoryId: categoryId,
    memberId: memberId,
    merchant: merchant,
    note: note,
    tags: tags,
    source: source,
    status: status,
    confidence: confidence,
    rawText: rawText,
    sourceApp: sourceApp,
    captureId: captureId,
    createdAt: DateTime.now(),
    offBalance: offBalance,
    pendingSync: true,
  );
}

/// 账单页筛选条件。
class TxFilter {
  const TxFilter({
    this.from,
    this.to,
    this.type,
    this.fundId,
    this.accountId,
    this.categoryId,
    this.memberId,
    this.status,
    this.source,
    this.offBalance,
    this.q,
    this.limit,
  });

  final DateTime? from;
  final DateTime? to;
  final String? type;
  final String? fundId;
  final String? accountId;
  final String? categoryId;
  final String? memberId;
  final String? status;
  final String? source;

  /// 账户余额：true = 只看不计入的，false = 只看计入的，null = 不限。
  final bool? offBalance;
  final String? q;
  final int? limit;

  bool get isEmpty =>
      from == null &&
      to == null &&
      type == null &&
      fundId == null &&
      accountId == null &&
      categoryId == null &&
      memberId == null &&
      status == null &&
      source == null &&
      offBalance == null &&
      (q == null || q!.isEmpty);

  /// 除时间范围外还剩几个筛选项（UI 上显示「筛选 · 2」）。
  int get activeCount => [
    type,
    fundId,
    accountId,
    categoryId,
    memberId,
    status,
    source,
    offBalance,
    (q?.isEmpty ?? true) ? null : q,
  ].where((e) => e != null).length;

  Map<String, String> toQuery() {
    final q0 = <String, String>{};
    if (from != null) q0['from'] = Dates.isoDate(from!);
    if (to != null) q0['to'] = Dates.isoDate(to!);
    if (type != null) q0['type'] = type!;
    if (fundId != null) q0['fundId'] = fundId!;
    if (accountId != null) q0['accountId'] = accountId!;
    if (categoryId != null) q0['categoryId'] = categoryId!;
    if (memberId != null) q0['memberId'] = memberId!;
    if (status != null) q0['status'] = status!;
    if (source != null) q0['source'] = source!;
    if (offBalance != null) q0['offBalance'] = offBalance! ? '1' : '0';
    if (q != null && q!.isNotEmpty) q0['q'] = q!;
    if (limit != null) q0['limit'] = '$limit';
    return q0;
  }

  TxFilter copyWith({
    DateTime? from,
    DateTime? to,
    String? type,
    String? fundId,
    String? accountId,
    String? categoryId,
    String? memberId,
    String? status,
    String? source,
    bool? offBalance,
    String? q,
    int? limit,
    bool clearRange = false,
    bool clearFacets = false,
  }) => TxFilter(
    from: clearRange ? null : (from ?? this.from),
    to: clearRange ? null : (to ?? this.to),
    type: clearFacets ? null : (type ?? this.type),
    fundId: clearFacets ? null : (fundId ?? this.fundId),
    accountId: clearFacets ? null : (accountId ?? this.accountId),
    categoryId: clearFacets ? null : (categoryId ?? this.categoryId),
    memberId: clearFacets ? null : (memberId ?? this.memberId),
    status: clearFacets ? null : (status ?? this.status),
    source: clearFacets ? null : (source ?? this.source),
    offBalance: clearFacets ? null : (offBalance ?? this.offBalance),
    q: clearFacets ? null : (q ?? this.q),
    limit: limit ?? this.limit,
  );
}

/// 一页流水 + 下一页游标。
class TxPage {
  const TxPage({required this.items, this.nextCursor, this.stale = false});

  final List<Transaction> items;
  final String? nextCursor;

  /// 断网时从本机缓存顶上的一页（上次联网拿到的那份）：UI 要说一声，也别再往下翻。
  final bool stale;

  bool get hasMore => !stale && nextCursor != null && nextCursor!.isNotEmpty;
  bool get isEmpty => items.isEmpty;

  static const TxPage empty = TxPage(items: []);

  factory TxPage.fromJson(Map<String, dynamic> json, {bool stale = false}) => TxPage(
    items: jsonList(json['items'], Transaction.fromJson),
    nextCursor: jsonStringOrNull(json['nextCursor']),
    stale: stale,
  );

  TxPage append(TxPage next) =>
      TxPage(items: [...items, ...next.items], nextCursor: next.nextCursor, stale: stale || next.stale);
}
