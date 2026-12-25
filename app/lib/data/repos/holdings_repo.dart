import '../api/api_client.dart';
import '../local/local_store.dart';
import '../models/models.dart';
import 'ledger_repo.dart';

/// 交易方向：加仓 / 存入、减仓 / 取出 / 到期、分红 / 付息（服务端 holdings.js 的 side）。
enum TradeSide { buy, sell, income }

/// 有没有要拉行情的持仓：开了自动行情、有代码、还没清仓。
bool wantsAutoQuotes(Iterable<Holding> holdings) => holdings.any(
  (h) => !h.archived && !h.isCleared && h.isAuto && (h.code?.isNotEmpty ?? false),
);

/// 一只没拉到行情的持仓。
class QuoteFailure {
  const QuoteFailure({required this.id, this.code, required this.message});

  final String id;
  final String? code;
  final String message;

  factory QuoteFailure.fromJson(Map<String, dynamic> json) => QuoteFailure(
    id: jsonString(json['id']),
    code: jsonStringOrNull(json['code']),
    message: jsonString(json['message'], '没拿到行情'),
  );
}

/// `POST /holdings/refresh` 的结果。节流中服务端原样回上次结果并带 `throttled: true`。
class QuoteRefresh {
  const QuoteRefresh({
    this.updated = 0,
    this.failed = const [],
    this.refreshedAt,
    this.throttled = false,
  });

  final int updated;
  final List<QuoteFailure> failed;
  final DateTime? refreshedAt;
  final bool throttled;

  factory QuoteRefresh.fromJson(Map<String, dynamic> json) => QuoteRefresh(
    updated: jsonInt(json['updated']),
    failed: jsonList(json['failed'], QuoteFailure.fromJson),
    refreshedAt: jsonDateOrNull(json['refreshedAt']),
    throttled: jsonBool(json['throttled']),
  );
}

/// 加仓/减仓的结果：持仓的新样子 + 同时记下的流水（转账、盈亏）。
class TradeResult {
  const TradeResult({
    required this.holding,
    this.transactions = const [],
    this.replayed = false,
  });

  final Holding holding;
  final List<Transaction> transactions;

  /// 服务端认出这是同一个 clientId 的重发：上次其实已经记上了，这次回的是那一次的结果。
  final bool replayed;
}

/// 把持仓并进股票账户的结果：账户的新样子、归档后的持仓、记下的「移仓」转账。
class AbsorbResult {
  const AbsorbResult({required this.account, this.holdings = const [], this.transactions = const [], this.replayed = false});

  final Account account;
  final List<Holding> holdings;
  final List<Transaction> transactions;
  final bool replayed;
}

/// 持仓的增删改、加减仓、刷新行情（`server/src/modules/holdings.js`）。
///
/// 写成功后同 [AssetsRepo]：先落本地，再增量同步。
class HoldingsRepo {
  HoldingsRepo({
    required ApiClient api,
    required LedgerRepo ledger,
    required LocalStore store,
  }) : _api = api,
       _ledger = ledger,
       _store = store;

  /// 本机上次真正拉到行情的时刻（被节流的不算）。
  static const String lastRefreshKey = 'holdings_refreshed_at';

  /// 进投资页时距上次刷新超过这么久就自动刷一次。服务端还有 10 分钟的全局节流兜底。
  static const Duration autoRefreshEvery = Duration(hours: 1);

  final ApiClient _api;
  final LedgerRepo _ledger;
  final LocalStore _store;

  /// [fromAccountId] 非空 = 同时记一笔转账（从它转到 [accountId]），这时 [accountId] 必填。
  /// 有成本又挂了投资账户就必须给（服务端 400 `holding_needs_transfer`）：净资产只给挂账户的
  /// 持仓补浮盈，成本得先以转账的形式记进那个账户。
  ///
  /// [realizedCents]：记账前已经到手的分红（份额类）/ 利息（定期类），只算进已实现收益（定期估值扣掉它），不记流水；
  /// 按金额记的品类不发。
  ///
  /// [clientId] 是幂等键：同一张表单重试时沿用同一个，回应丢了再发也只开一次仓、只记一笔。
  Future<Holding> create({
    required String name,
    String? kind,
    String? code,
    String market = 'other',
    int quantityE4 = Holding.heldE4,
    required int costCents,
    required String openedOn,
    bool autoPrice = false,
    int? priceE4,
    String? accountId,
    String? institution,
    int? rateE6,
    int? rateMaxE6,
    String? maturesOn,
    int? valueCents,
    int? realizedCents,
    String? currency,
    String? note,
    String? fromAccountId,
    bool fromAccountGuessed = false,
    String? clientId,
  }) async {
    // 没说品类就按市场推（同服务端）：场外基金是基金，其余是股票。
    final resolved = kind ?? (market == 'fund' ? Holding.kindFund : Holding.kindStock);
    final unit = Holding.modeOf(resolved) == InvestMode.unit;
    final body = <String, dynamic>{
      'name': name,
      'kind': resolved,
      'market': unit ? market : 'other',
      'costCents': costCents,
      'openedOn': openedOn,
      'priceSource': unit && autoPrice ? Holding.sourceAuto : Holding.sourceManual,
    };
    if (unit) body['quantityE4'] = quantityE4;
    if (code != null && code.isNotEmpty) body['code'] = code;
    if (unit) putIfNotNull(body, 'priceE4', priceE4);
    putIfNotNull(body, 'accountId', accountId);
    if (institution != null && institution.isNotEmpty) body['institution'] = institution;
    if (!unit) {
      putIfNotNull(body, 'rateE6', rateE6);
      putIfNotNull(body, 'rateMaxE6', rateMaxE6);
      putIfNotNull(body, 'maturesOn', maturesOn);
      putIfNotNull(body, 'valueCents', valueCents);
    }
    if (Holding.modeOf(resolved) != InvestMode.balance && realizedCents != null && realizedCents > 0) {
      body['realizedCents'] = realizedCents;
    }
    putIfNotNull(body, 'currency', currency);
    if (note != null && note.isNotEmpty) body['note'] = note;
    if (fromAccountId != null) {
      body['recordTransaction'] = {'fromAccountId': fromAccountId, if (fromAccountGuessed) 'accountGuessed': true};
    }
    putIfNotNull(body, 'clientId', clientId);
    return _apply(await _api.post('/holdings', body));
  }

  /// 改基础信息。份额与成本服务端只认加仓/减仓，这里不让传。
  ///
  /// 有成本的持仓换投资账户时服务端的规矩（成本必须一直记在挂的账户里）：
  /// 原来没挂 → 挂上要给 [fromAccountId]，补记一笔成本从它转进来的转账；
  /// 从一个投资账户换到另一个 → 服务端自动补一笔移仓转账；直接解绑 → 400 `holding_account_locked`。
  Future<Holding> edit(
    String id, {
    required String name,
    String? kind,
    String? code,
    String market = 'other',
    bool autoPrice = false,
    required String openedOn,
    String? accountId,
    String? institution,
    int? rateE6,
    int? rateMaxE6,
    String? maturesOn,
    String? note,
    String? fromAccountId,
    int? quantityE4,
    int? costCents,
    int? realizedCents,
    int? valueCents,
  }) {
    final unit = kind == null || Holding.modeOf(kind) == InvestMode.unit;
    return _patch(id, {
      // 手动校准：只发改了的（null = 不动）。服务端只改持仓上的数，不补记流水。
      if (quantityE4 != null) 'quantityE4': quantityE4,
      if (costCents != null) 'costCents': costCents,
      if (realizedCents != null) 'realizedCents': realizedCents,
      if (valueCents != null) 'valueCents': valueCents,
      'name': name,
      if (kind != null) 'kind': kind,
      'code': code == null || code.isEmpty ? null : code,
      if (unit) 'market': market,
      if (unit) 'priceSource': autoPrice ? Holding.sourceAuto : Holding.sourceManual,
      'openedOn': openedOn,
      'accountId': accountId,
      'institution': institution == null || institution.isEmpty ? null : institution,
      if (!unit) 'rateE6': rateE6,
      if (!unit) 'rateMaxE6': rateMaxE6,
      if (!unit) 'maturesOn': maturesOn,
      'note': note == null || note.isEmpty ? null : note,
      if (fromAccountId != null) 'recordTransaction': {'fromAccountId': fromAccountId},
    });
  }

  /// 手动改价。服务端会顺手清掉昨收（手填的价没有可比的昨收）。
  Future<Holding> setPrice(String id, int priceE4) =>
      _patch(id, {'priceE4': priceE4});

  /// 金额类（活期、银行理财、保险……）更新当前金额；[valueOn] 是哪天的数（`YYYY-MM-DD`，默认今天）。
  Future<Holding> setValue(String id, int valueCents, {String? valueOn}) =>
      _patch(id, {'valueCents': valueCents, if (valueOn != null) 'valueOn': valueOn});

  Future<void> delete(String id) async {
    await _api.delete('/holdings/$id');
    await _ledger.dropHolding(id);
    await _syncQuietly();
  }

  /// [accountId] 非空 = 同时记一笔转账（加仓：它 → 投资账户；减仓：投资账户 → 它），
  /// 减仓还会按盈亏再记一笔收入/支出。[accountGuessed] = 它是弹层替人猜的，没人点过：
  /// 扣款通知说的是别的账户时，服务端听通知的。
  ///
  /// [clientId] 是幂等键，弹层开着期间的每次重试都沿用同一个：份额、移动平均成本、已实现盈亏
  /// 只能经交易改，重复一次就没法手工改回来。
  Future<TradeResult> trade(
    String id, {
    required TradeSide side,
    int? quantityE4,
    required int amountCents,
    required String occurredOn,
    String? accountId,
    bool accountGuessed = false,
    String? clientId,
  }) async {
    final body = <String, dynamic>{
      'side': side.name,
      'amountCents': amountCents,
      'occurredOn': occurredOn,
    };
    putIfNotNull(body, 'quantityE4', quantityE4);
    if (accountId != null) {
      body['recordTransaction'] = {'accountId': accountId, if (accountGuessed) 'accountGuessed': true};
    }
    putIfNotNull(body, 'clientId', clientId);
    final res = await _api.post('/holdings/$id/trade', body);
    final holding = await _apply(res);
    return TradeResult(
      holding: holding,
      transactions: jsonList(res['transactions'], Transaction.fromJson),
      replayed: jsonBool(res['replayed']),
    );
  }

  /// 把逐只记的持仓并进一个股票账户（`POST /accounts/:id/absorb`，server/src/modules/accounts.js）：
  /// 挂着账户的成本记一笔「移仓」转账到股票账户、没挂的进股票账户期初，持仓归档；给了 [valueCents] 顺手把市值写上。
  /// [clientId] 是幂等键：回应丢了再发也只移仓一次。
  Future<AbsorbResult> absorbHoldings(
    String accountId, {
    required List<String> holdingIds,
    int? valueCents,
    String? valueOn,
    String? clientId,
  }) async {
    final body = <String, dynamic>{'holdingIds': holdingIds};
    putIfNotNull(body, 'valueCents', valueCents);
    if (valueCents != null) putIfNotNull(body, 'valueOn', valueOn);
    putIfNotNull(body, 'clientId', clientId);
    final res = await _api.post('/accounts/$accountId/absorb', body);
    final account = Account.fromJson(unwrap(res, 'account'));
    final holdings = jsonList(res['holdings'], Holding.fromJson);
    await _ledger.putAccount(account);
    for (final h in holdings) {
      await _ledger.putHolding(h);
    }
    await _syncQuietly();
    return AbsorbResult(
      account: account,
      holdings: holdings,
      transactions: jsonList(res['transactions'], Transaction.fromJson),
      replayed: jsonBool(res['replayed']),
    );
  }

  /// 刷新行情并记下时刻；有持仓价格变了就同步回来。
  ///
  /// 被节流时回的是上一次的结果，之后新加的持仓并没有拉到价，不能算刷过：
  /// 否则一小时内进投资页都不会再补。
  Future<QuoteRefresh> refresh({DateTime? now}) async {
    final result = QuoteRefresh.fromJson(await _api.post('/holdings/refresh', const {}));
    if (!result.throttled) {
      await _store.write(lastRefreshKey, (now ?? DateTime.now()).toIso8601String());
    }
    if (result.updated > 0) await _syncQuietly();
    return result;
  }

  Future<DateTime?> lastRefreshAt() async =>
      jsonDateOrNull(await _store.read<String>(lastRefreshKey));

  /// 进投资页时调：没有自动行情的持仓、或一小时内刷过，就不打扰服务端，返回 null。
  Future<QuoteRefresh?> refreshIfStale({DateTime? now}) async {
    final at = now ?? DateTime.now();
    if (!wantsAutoQuotes(_ledger.holdings)) return null;
    final last = await lastRefreshAt();
    if (last != null && at.difference(last) < autoRefreshEvery) return null;
    return refresh(now: at);
  }

  Future<Holding> _patch(String id, Map<String, dynamic> patch) async =>
      _apply(await _api.patch('/holdings/$id', patch));

  Future<Holding> _apply(Map<String, dynamic> res) async {
    final holding = Holding.fromJson({...unwrap(res, 'holding'), 'alreadyRecorded': res['alreadyRecorded']});
    await _ledger.putHolding(holding);
    await _syncQuietly();
    return holding;
  }

  Future<void> _syncQuietly() async {
    try {
      await _ledger.sync();
    } catch (_) {
      // 写已经成功了；同步失败等下拉刷新再补。
    }
  }
}
