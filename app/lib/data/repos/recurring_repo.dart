import '../api/api_client.dart';
import '../models/models.dart';
import 'ledger_repo.dart';

/// 周期账单的增删改，和「从历史流水里认出来的」建议（`server/src/modules/recurring.js`）。
///
/// 建一条会连带把已经到日子的那几期记上：写成功后先落本地，再增量同步把流水和账户余额拉回来。
class RecurringRepo {
  RecurringRepo({required ApiClient api, required LedgerRepo ledger}) : _api = api, _ledger = ledger;

  final ApiClient _api;
  final LedgerRepo _ledger;

  /// 从零建一条。[clientId] 是幂等键，同一张表单重试时沿用。
  Future<Recurring> create({
    required String name,
    required String type,
    required int amountCents,
    required String nextOn,
    bool amountVaries = false,
    String period = Recurring.month,
    String? accountId,
    String? toAccountId,
    String? fundId,
    String? toFundId,
    String? categoryId,
    String? memberId,
    String? note,
    String? endOn,
    String? clientId,
    bool allowSame = false,
  }) async {
    final body = <String, dynamic>{
      'name': name,
      'type': type,
      'amountCents': amountCents,
      'nextOn': nextOn,
      'period': period,
      if (amountVaries) 'amountVaries': true,
      if (allowSame) 'allowSame': true,
    };
    putIfNotNull(body, 'accountId', accountId);
    putIfNotNull(body, 'toAccountId', toAccountId);
    putIfNotNull(body, 'fundId', fundId);
    putIfNotNull(body, 'toFundId', toFundId);
    putIfNotNull(body, 'categoryId', categoryId);
    putIfNotNull(body, 'memberId', memberId);
    if (note != null && note.isNotEmpty) body['note'] = note;
    putIfNotNull(body, 'endOn', endOn);
    putIfNotNull(body, 'clientId', clientId);
    return _apply(await _api.post('/recurring', body));
  }

  /// 照一笔已有的流水建：板块、账户、类别都照抄，那笔算第一期。不给 [nextOn] 就从下一期开始。
  Future<Recurring> createFrom(
    String transactionId, {
    String? name,
    String? period,
    bool? amountVaries,
    String? nextOn,
    String? endOn,
  }) async {
    final body = <String, dynamic>{'transactionId': transactionId};
    putIfNotNull(body, 'name', name);
    putIfNotNull(body, 'period', period);
    putIfNotNull(body, 'amountVaries', amountVaries);
    putIfNotNull(body, 'nextOn', nextOn);
    putIfNotNull(body, 'endOn', endOn);
    return _apply(await _api.post('/recurring', body));
  }

  Future<Recurring> update(String id, Map<String, dynamic> patch) async =>
      _apply(await _api.patch('/recurring/$id', patch));

  /// 只删规则，已经记下的流水留着。
  Future<void> delete(String id) async {
    await _api.delete('/recurring/$id');
    await _ledger.dropRecurring(id);
    await _syncQuietly();
  }

  Future<List<RecurringSuggestion>> suggestions() async {
    final res = await _api.get('/recurring/suggestions');
    return jsonList(res['items'], RecurringSuggestion.fromJson);
  }

  /// 忽略一条建议；[ignored] = false 是撤销。
  Future<void> ignore(String key, {bool ignored = true}) async {
    await _api.post('/recurring/ignore', {'key': key, 'ignored': ignored});
  }

  Future<Recurring> _apply(Map<String, dynamic> res) async {
    final item = Recurring.fromJson(unwrap(res, 'recurring'));
    await _ledger.putRecurring(item);
    await _syncQuietly();
    return item;
  }

  /// 写已经成功了，同步失败不该让这次操作看起来像失败 —— 下次同步会补齐。
  Future<void> _syncQuietly() async {
    try {
      await _ledger.sync();
    } catch (_) {
      // 静默：首屏进来还会再同步一次。
    }
  }
}
