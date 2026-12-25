import '../api/api_client.dart';
import '../local/local_store.dart';
import '../models/models.dart';

/// 统计只读。月总览落一份在本机，断网时拿上次的顶着；趋势、板块明细不缓存（失败有重试按钮）。
class StatsRepo {
  const StatsRepo(this._api, [this._store]);

  final ApiClient _api;
  final LocalStore? _store;

  /// 每个看过的月份一份，换服务器、登出时随本机缓存一起清。
  static const String overviewCachePrefix = 'stats:';

  Future<StatsOverview> overview(String month) async {
    final key = '$overviewCachePrefix$month';
    final Map<String, dynamic> res;
    try {
      res = await _api.get('/stats/overview', query: {'month': month});
    } on ApiException catch (e) {
      if (!e.isNetwork) rethrow;
      final cached = await _store?.read<Map<String, dynamic>>(key);
      if (cached == null) rethrow;
      return StatsOverview.fromJson(cached, stale: true);
    }
    try {
      await _store?.write(key, res);
    } catch (_) {
      // 本机存不下（配额、权限）不影响这次看数。
    }
    return StatsOverview.fromJson(res);
  }

  /// [endMonth]（`YYYY-MM`，含）往前数 [months] 个月；不传就是截至当月。
  Future<TrendSeries> trend({
    int months = 12,
    String? endMonth,
    String? fundId,
    String? categoryId,
  }) async {
    final query = {'months': '$months'};
    if (endMonth != null) query['endMonth'] = endMonth;
    if (fundId != null) query['fundId'] = fundId;
    if (categoryId != null) query['categoryId'] = categoryId;
    return TrendSeries.fromJson(await _api.get('/stats/trend', query: query));
  }

  Future<FundStats> fund(String id, {String? month}) async => FundStats.fromJson(
    await _api.get('/stats/fund/$id', query: month == null ? null : {'month': month}),
  );

  Future<List<CalendarDay>> calendar(String month) async {
    final res = await _api.get('/stats/calendar', query: {'month': month});
    return jsonList(res['days'], CalendarDay.fromJson);
  }
}
