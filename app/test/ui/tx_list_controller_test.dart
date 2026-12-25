import 'dart:async';
import 'dart:convert';

import 'package:famledger/app/providers.dart';
import 'package:famledger/data/api/api_client.dart';
import 'package:famledger/data/local/local_store.dart';
import 'package:famledger/data/local/secure_store.dart';
import 'package:famledger/data/models/models.dart';
import 'package:famledger/data/repos/session_repo.dart';
import 'package:famledger/ui/funds/fund_providers.dart';
import 'package:famledger/ui/transactions/tx_actions.dart';
import 'package:famledger/ui/transactions/tx_providers.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

/// 按 limit / cursor 翻页的服务端：一共 [total] 笔，第 1 笔最新；游标就是已经给出去多少条。
class _Server {
  _Server(this.total);

  int total;
  final List<Uri> asked = [];

  /// 非空时，要第二页起的请求先等着它。
  Completer<void>? hold;

  /// 要第二页起的请求都失败。
  bool broken = false;

  Iterable<Uri> get lists => asked.where((u) => u.path == '/api/v1/transactions');

  late final http.Client client = MockClient((req) async {
    asked.add(req.url);
    Object body = const <String, dynamic>{};
    if (req.url.path == '/api/v1/transactions') {
      final q = req.url.queryParameters;
      final from = int.parse(q['cursor'] ?? '0');
      if (from > 0) {
        await hold?.future;
        if (broken) return http.Response('{"error":{"code":"internal","message":"出错了"}}', 500);
      }
      final to = (from + int.parse(q['limit']!)).clamp(0, total);
      final tag = q['type'] ?? '';
      body = {
        'items': [
          for (var i = from; i < to; i++)
            {
              'id': '$tag${total - i}',
              'clientId': 'c$tag${total - i}',
              'type': 'expense',
              'amountCents': 100,
              'occurredAt': '2026-09-12T12:30:00+08:00',
              'status': 'confirmed',
            },
        ],
        if (to < total) 'nextCursor': '$to',
      };
    }
    return http.Response(jsonEncode(body), 200, headers: {'content-type': 'application/json; charset=utf-8'});
  });
}

ProviderContainer _boot(_Server server) {
  final secure = MemorySecureStore();
  final container = ProviderContainer(
    overrides: [
      localStoreProvider.overrideWithValue(MemoryLocalStore()),
      secureStoreProvider.overrideWithValue(secure),
      sessionRepoProvider.overrideWithValue(SessionRepo(secure: secure)),
      apiProvider.overrideWithValue(ApiClient(baseUrl: 'https://x.dev', token: 'tok', inner: server.client)),
    ],
  );
  addTearDown(container.dispose);
  return container;
}

void main() {
  late _Server server;
  late ProviderContainer container;

  TxListController list() => container.read(txListProvider.notifier);
  TxListState shown() => container.read(txListProvider).requireValue;

  /// 记了一笔 / 别处动过流水之后的重取，等它取完。
  Future<void> reload() async {
    refreshTxLists(container);
    await container.read(txListProvider.future);
  }

  setUp(() async {
    server = _Server(95);
    container = _boot(server)..listen(txListProvider, (_, _) {});
    await container.read(txListProvider.future);
  });

  test('翻了两页以后记了一笔：新的那笔在最上面，列表还停在翻到的地方', () async {
    await list().loadMore();
    await list().loadMore();
    expect(shown().items, hasLength(90));

    server.total = 96;
    server.asked.clear();
    await reload();
    expect(shown().items, hasLength(90));
    expect(shown().items.first.id, '96');
    expect({for (final tx in shown().items) tx.id}, hasLength(90), reason: '前后两截对得上，没有重复的');
    expect(server.lists, hasLength(2), reason: '第一页 + 剩下的一次取回，不是一页一页重翻');

    await list().loadMore();
    expect(shown().items, hasLength(96));
    expect(shown().hasMore, isFalse);
  });

  test('没往下翻过的重取：只要第一页', () async {
    server.asked.clear();
    await reload();
    expect(shown().items, hasLength(TxListController.pageSize));
    expect(server.lists, hasLength(1));
  });

  test('换了条件就从头来', () async {
    await list().loadMore();
    await list().setFilter(const TxFilter(type: 'expense'));
    await container.read(txListProvider.future);
    expect(shown().items, hasLength(TxListController.pageSize));
    expect(shown().items.first.id, 'expense95');
  });

  test('后面的没取到：先给第一页，往下翻还能接着取', () async {
    await list().loadMore();
    server.broken = true;
    await reload();
    expect(shown().items, hasLength(TxListController.pageSize));
    expect(shown().hasMore, isTrue);

    server.broken = false;
    await list().loadMore();
    expect(shown().items, hasLength(60));
  });

  test('翻页的工夫里换了条件：旧条件的那一页不要', () async {
    server.hold = Completer<void>();
    final more = list().loadMore();
    await list().setFilter(const TxFilter(type: 'income'));
    await container.read(txListProvider.future);
    server.hold!.complete();
    await more;
    expect(shown().items, hasLength(TxListController.pageSize));
    expect(shown().items.map((tx) => tx.id), everyElement(startsWith('income')));
    expect(shown().loadingMore, isFalse);
  });

  test('流水动过：板块详情、账户往来的数也都重取，正开着的那一笔不动', () async {
    container
      ..listen(accountTxProvider('debt'), (_, _) {})
      ..listen(fundStatsProvider('home'), (_, _) {})
      ..listen(fundTrendProvider('home'), (_, _) {})
      ..listen(txDetailProvider('t1'), (_, _) {});
    Future<void> settled() => Future.wait<Object?>([
      container.read(accountTxProvider('debt').future),
      container.read(fundStatsProvider('home').future),
      container.read(fundTrendProvider('home').future),
      container.read(txDetailProvider('t1').future),
    ]);
    await settled();
    final before = [for (final url in server.asked) url.toString()];

    server.asked.clear();
    refreshTxLists(container);
    await settled();
    final again = [for (final url in server.asked) url.toString()];
    expect(again, contains(contains('accountId=debt')));
    expect(again.where((url) => url.contains('home')), hasLength(before.where((url) => url.contains('home')).length));
    expect(again, isNot(contains(contains('/transactions/t1'))));

    refreshTxViews(container);
    await settled();
    expect([for (final url in server.asked) url.toString()], contains(contains('/transactions/t1')));
  });
}
