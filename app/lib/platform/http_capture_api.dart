import '../capture/pipeline.dart';
import '../data/api/api_client.dart';

/// [CaptureApi] 的真实现：走 [ApiClient]（同一个 baseUrl + Bearer 令牌）。
///
/// * `ApiException` 的网络错误 → [CaptureNetworkException]；
/// * 其余（服务端明确回了状态码）→ [CaptureApiException]，管线按 4xx / 5xx 分流。
class HttpCaptureApi implements CaptureApi {
  HttpCaptureApi(this.api, {this.aiEnabled = false, this.providerId});

  /// null = 登录过期了：一个请求都不发，全照断网的办。
  final ApiClient? api;

  /// 家庭设置里的「归类时问 AI」不是关闭状态；关着时 [aiClassify] 直接返回
  /// null，不打网络。
  final bool aiEnabled;

  /// 等 AI 多久。服务端自己等 12 秒就放弃，别比它先断：那样钱花了、答案没等到。
  static const Duration aiTimeout = Duration(seconds: 15);

  /// 归类专用渠道；null = 跟聊天/月报一样用服务端默认渠道。
  final String? providerId;

  @override
  Future<CaptureApiResult> createTransaction(Map<String, dynamic> body) async =>
      CaptureApiResult.fromJson(await _guard((api) => api.post('/transactions', body)));

  /// 通知上回的是这笔钱，不是那一行：它这会儿可能已经并进了别的一笔（标成重复），那就改留下的那笔 ——
  /// 不带 `followDuplicate`，`status: confirmed` 会被当成「不是重复，照记」，又算一遍。确认接口本来就这样，不用带。
  @override
  Future<void> patchTransaction(String id, Map<String, dynamic> patch) =>
      _guard((api) => api.patch('/transactions/$id', {...patch, 'followDuplicate': true}));

  @override
  Future<void> confirmTransaction(String id) =>
      _guard((api) => api.post('/transactions/$id/confirm', null));

  @override
  Future<void> deleteTransaction(String id) => _guard((api) => api.delete('/transactions/$id'));

  @override
  Future<void> learn(List<LearnSample> samples) =>
      learnJson(samples.where((s) => !s.isEmpty).map((s) => s.toJson()).toList());

  /// 已经是 `LearnSample.toJson()` 形状的样本（离线队列重放用）。空列表不发请求。
  Future<void> learnJson(List<Map<String, dynamic>> samples) {
    if (samples.isEmpty) return Future.value();
    return _guard((api) => api.post('/model/learn', {'samples': samples}));
  }

  /// 管线给的是扁平的 `{text, type, merchant, amountCents, occurredAt, categories, funds}`，
  /// 服务端 `POST /ai/classify` 要的候选包在 `candidates:{categories, funds}` 里。
  @override
  Future<Map<String, dynamic>?> aiClassify(Map<String, dynamic> input) async {
    if (!aiEnabled) return null;
    final text = '${input['text'] ?? ''}';
    if (text.trim().isEmpty) return null;
    final res = await _guard(
      (api) => api.post('/ai/classify', {
        'text': text,
        for (final key in const ['type', 'merchant', 'amountCents', 'occurredAt'])
          if ('${input[key] ?? ''}'.isNotEmpty) key: input[key],
        if (providerId != null && providerId!.isNotEmpty) 'providerId': providerId,
        'candidates': {
          'categories': input['categories'] ?? const <Object>[],
          'funds': input['funds'] ?? const <Object>[],
        },
      }, timeout: aiTimeout),
    );
    return {
      'categoryId': res['categoryId'],
      'fundId': res['fundId'],
      'confidence': (res['confidence'] as num?)?.toDouble() ?? 0.0,
    };
  }

  /// `GET /model` → `{version, category:{…}, fund:{…}}`。
  Future<Map<String, dynamic>> fetchModel() => _guard((api) => api.get('/model'));

  Future<T> _guard<T>(Future<T> Function(ApiClient api) run) async {
    final api = this.api;
    if (api == null) throw const CaptureNetworkException('登录已过期');
    try {
      return await run(api);
    } on ApiException catch (e) {
      if (e.isNetwork) throw CaptureNetworkException(e.message, maybeSent: e.maybeSent);
      throw CaptureApiException(e.status, e.code, e.message);
    }
  }
}
