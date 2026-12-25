import '../../capture/merchant_memory.dart';
import '../api/api_client.dart';
import '../local/local_store.dart';

/// 商户记忆（`GET /transactions/merchants`）：拉下来缓存一份，断网时记一笔和自动记账照样用得上。
class MerchantsRepo {
  MerchantsRepo({required ApiClient api, required LocalStore store}) : _api = api, _store = store;

  static const String cacheKey = 'merchants';

  final ApiClient _api;
  final LocalStore _store;

  Future<MerchantMemory?> cached() async {
    final raw = await _store.read<Map<String, dynamic>>(cacheKey);
    return raw == null ? null : MerchantMemory.fromJson(raw);
  }

  Future<MerchantMemory> fetch() async {
    final res = await _api.get('/transactions/merchants');
    await _store.write(cacheKey, res);
    return MerchantMemory.fromJson(res);
  }
}
