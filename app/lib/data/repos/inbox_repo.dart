import '../../core/hosts.dart';
import '../api/api_client.dart';
import '../models/models.dart';

/// 快捷指令送来的一条，记成了什么。
class InboxItem {
  const InboxItem({
    required this.at,
    required this.app,
    required this.decision,
    required this.title,
    this.transactionId,
  });

  factory InboxItem.fromJson(Map<String, dynamic> json) => InboxItem(
    at: jsonDate(json['receivedAt']),
    app: jsonString(json['app']),
    decision: jsonString(json['decision']),
    title: jsonString(json['title']),
    transactionId: jsonStringOrNull(json['transactionId']),
  );

  final DateTime at;

  /// 和安卓一样是包名；名单外的就是应用的名字。
  final String app;

  /// recorded | pending | duplicate | ignored | error
  final String decision;
  final String title;
  final String? transactionId;
}

/// iPhone 的收件地址（`server/src/modules/inbox.js`）：快捷指令把付款通知送到这儿，服务端照安卓那一套认、记。
class Inbox {
  const Inbox({required this.address, this.usedAt, this.items = const []});

  final Uri address;

  /// 最近一次收到东西；还没连上是 null。
  final DateTime? usedAt;

  /// 最近收到的，新的在前。
  final List<InboxItem> items;

  /// 连上过，却一个礼拜没动静：多半是快捷指令那头关了。
  bool isSilent(DateTime now) {
    final last = usedAt;
    return last != null && now.difference(last) > const Duration(days: 7);
  }

  /// 家里的地址，出了门就送不到。
  bool get isHomeOnly => isHomeHost(address.host);
}

class InboxRepo {
  const InboxRepo(this._api);

  final ApiClient _api;

  /// 我的地址；头一回问，服务端就给开一个。
  Future<Inbox> fetch() async => _of(await _api.get('/inbox'));

  /// 换一个地址，旧的当场作废。
  Future<Inbox> rotate() async => _of(await _api.post('/inbox/rotate', null));

  Inbox _of(Map<String, dynamic> json) => Inbox(
    address: _api.uri('/inbox/${jsonString(json['token'])}'),
    usedAt: jsonDateOrNull(json['usedAt']),
    items: jsonList(json['items'], InboxItem.fromJson),
  );
}
