/// 服务端的入口。iPhone 上的付款通知由快捷指令送到服务端（server/src/modules/inbox.js），认法就是手机上这条管线，不另写一套。
///
/// 编成 JS 放在 server/src/vendor/capture.js。改了 lib/capture 要重新生成：`node server/scripts/gen-capture.js`，
/// 忘了的话服务端的测试会说。库和 AI 都在服务端那头，要什么、存什么经 [_Host] 问它；来回都是 JSON。
library;

import 'dart:convert';
import 'dart:js_interop';

import 'capture_types.dart';
import 'classifier.dart';
import 'iphone_notice.dart';
import 'merchant_memory.dart';
import 'pipeline.dart';
import 'sightings.dart';

@JS('handleNotice')
external set _handleNotice(JSFunction handler);

void main() => _handleNotice = ((String input, _Host host) => _handle(jsonDecode(input) as _Json, host).toJS).toJS;

typedef _Json = Map<String, dynamic>;

extension type _Host(JSObject _) implements JSObject {
  /// 这个人看过的通知，和存回去。
  external String seen();
  external void saveSeen(String json);

  /// 人写的正则在那头跑，带超时：写坏了一条，不能把全家卡住。
  external bool matches(String pattern, String text);

  /// 记一笔，回 `POST /transactions` 的响应；不收的回 `{error: {status, code, message}}`。
  external String create(String json);

  /// 问 AI；没有渠道、没答上来回空串。
  external JSPromise<JSString> classify(String json);
}

Future<JSString> _handle(_Json input, _Host host) async {
  final notice = input['notice'] as _Json;
  final settings = input['settings'] as _Json;
  final at = DateTime.fromMillisecondsSinceEpoch(notice['at'] as int);
  List<T> all<T>(String key, T Function(_Json) of) => [for (final row in input[key] as List) of((row as Map).cast())];
  ClassifierCandidate candidate(_Json row) =>
      ClassifierCandidate(id: row['id'] as String, name: row['name'] as String, kind: row['kind'] as String?);

  final pipeline = await CapturePipeline.bootstrap(
    store: _Store(host, (input['models'] as Map).cast()),
    api: _Api(host),
    config: CapturePipelineConfig(
      memberId: input['memberId'] as String,
      threshold: (settings['autoConfirmThreshold'] as num).toDouble(),
      aiTrigger: AiTrigger.values.asNameMap()[settings['aiTrigger']] ?? AiTrigger.off,
      aiAutoConfirm: settings['aiAutoConfirm'] == true,
    ),
    categories: all('categories', candidate),
    funds: all('funds', candidate),
    accounts: all('accounts', CaptureAccount.fromJson),
    rules: all('rules', (row) => _Rule(CaptureRule.fromJson(row), host)),
    defaultFundId: settings['defaultFundId'] as String?,
    defaultAccountId: settings['defaultAccountId'] as String?,
    memory: MerchantMemory.fromJson({'items': input['memory']}),
    now: () => at,
    idGenerator: () => notice['id'] as String,
  );
  final raw = iphoneNotice(
    id: notice['id'] as String,
    at: at,
    app: '${notice['app'] ?? ''}',
    title: '${notice['title'] ?? ''}',
    body: '${notice['body'] ?? ''}',
  );
  final outcome = await pipeline.handle(raw);
  return jsonEncode({
    'app': raw.packageName,
    'decision': outcome.decision.name,
    'title': outcome.title,
    'body': outcome.body,
    // 只用来回那句话，流水早就按原话存好了。
    'shop': shopLabel(outcome.draft?.merchant),
    'transactionId': outcome.transactionId,
  }).toJS;
}

class _Rule extends CaptureRule {
  _Rule(CaptureRule r, this._host)
    : super(
        id: r.id,
        priority: r.priority,
        field: r.field,
        op: r.op,
        pattern: r.pattern,
        categoryId: r.categoryId,
        fundId: r.fundId,
        accountId: r.accountId,
        enabled: r.enabled,
      );

  final _Host _host;

  @override
  bool hits(String subject) => op == 'regex' ? _host.matches(pattern, subject) : super.hits(subject);
}

class _Api implements CaptureApi {
  _Api(this._host);

  final _Host _host;

  @override
  Future<CaptureApiResult> createTransaction(_Json body) async {
    final res = jsonDecode(_host.create(jsonEncode(body))) as _Json;
    if (res['error'] case final Map<String, dynamic> e) {
      throw CaptureApiException(e['status'] as int, '${e['code']}', '${e['message']}');
    }
    return CaptureApiResult.fromJson(res);
  }

  @override
  Future<_Json?> aiClassify(_Json input) async {
    final answer = (await _host.classify(jsonEncode(input)).toDart).toDart;
    return answer.isEmpty ? null : jsonDecode(answer) as _Json;
  }

  // 改、删、学都是人在 App 里做的，走接口，不经过这里。
  @override
  Future<void> patchTransaction(String id, _Json patch) async {}
  @override
  Future<void> confirmTransaction(String id) async {}
  @override
  Future<void> deleteTransaction(String id) async {}
  @override
  Future<void> learn(List<LearnSample> samples) async {}
}

/// 记下的都在流水表里，这里只有「看过的」要存。
class _Store implements CaptureStore {
  _Store(this._host, this._models);

  final _Host _host;
  final _Json _models;

  @override
  Future<T> withSightings<T>(T Function(List<Sighting> seen) visit) async {
    final seen = [for (final row in jsonDecode(_host.seen()) as List) ?Sighting.fromJson(row)];
    final result = visit(seen);
    _host.saveSeen(jsonEncode([for (final s in seen) s.toJson()]));
    return result;
  }

  @override
  Future<_Json?> loadModel(String key) async => _models[key] as _Json?;
  @override
  Future<void> saveModel(String key, _Json json) async {}
  @override
  Future<void> saveCapture(CaptureRecord record) async {}
  @override
  Future<CaptureRecord?> loadCapture(String captureId) async => null;
  @override
  Future<void> deleteCapture(String captureId) async {}
  @override
  Future<String?> captureIdForTransaction(String transactionId) async => null;
}
