import 'dart:convert';

import 'package:famledger/data/api/api_client.dart';
import 'package:famledger/data/local/local_store.dart';
import 'package:famledger/data/repos/stats_repo.dart';
import 'package:flutter_test/flutter_test.dart';

import 'transactions_repo_test.dart' show FakeServer, reject;

const String _overview = 'GET /api/v1/stats/overview';

Map<String, dynamic> _body(int expenseCents) => {
  'month': {'month': '2026-12', 'expenseCents': expenseCents, 'incomeCents': 0},
};

StatsRepo _repoWith(FakeServer server, LocalStore? store) => StatsRepo(
  ApiClient(baseUrl: 'http://ledger.test', inner: server.client),
  store,
);

/// 读能读、写就抛：配额满了的浏览器存储。
class _FullStore extends MemoryLocalStore {
  @override
  Future<void> write(String key, Object? value) async => throw StateError('quota');
}

void main() {
  test('取到了就顺手存一份，断网时拿它顶着并标明是旧的', () async {
    final server = FakeServer({_overview: (_) => _body(12300)});
    final store = MemoryLocalStore();
    final repo = _repoWith(server, store);

    final fresh = await repo.overview('2026-12');
    expect(fresh.month.expenseCents, 12300);
    expect(fresh.stale, isFalse);

    server.offline = true;
    final kept = await repo.overview('2026-12');
    expect(kept.month.expenseCents, 12300);
    expect(kept.stale, isTrue);

    // 回到网上：又是新的。
    server
      ..offline = false
      ..routes[_overview] = (_) => _body(45600);
    final back = await repo.overview('2026-12');
    expect(back.month.expenseCents, 45600);
    expect(back.stale, isFalse);
  });

  test('没看过的月份断网时照实报错，不拿别的月顶', () async {
    final server = FakeServer({_overview: (_) => _body(12300)});
    final repo = _repoWith(server, MemoryLocalStore());
    await repo.overview('2026-12');

    server.offline = true;
    await expectLater(
      repo.overview('2026-11'),
      throwsA(isA<ApiException>().having((e) => e.isNetwork, '网络错误', isTrue)),
    );
  });

  test('服务器回了错误（登录过期、500）就是错误，不拿旧数糊弄', () async {
    final server = FakeServer({_overview: (_) => _body(12300)});
    final repo = _repoWith(server, MemoryLocalStore());
    await repo.overview('2026-12');

    server.routes[_overview] = (_) => reject(401, 'unauthorized', '请重新登录');
    await expectLater(
      repo.overview('2026-12'),
      throwsA(isA<ApiException>().having((e) => e.status, '状态码', 401)),
    );
  });

  test('本机存不下不影响这次看数；没有本机缓存也能用', () async {
    final server = FakeServer({_overview: (_) => _body(12300)});
    expect((await _repoWith(server, _FullStore()).overview('2026-12')).month.expenseCents, 12300);

    final bare = _repoWith(server, null);
    expect((await bare.overview('2026-12')).month.expenseCents, 12300);
    server.offline = true;
    await expectLater(bare.overview('2026-12'), throwsA(isA<ApiException>()));
  });

  test('缓存按月份分开放，键带统一前缀（登出、换服务器时一起清）', () async {
    final server = FakeServer({
      _overview: (req) => _body(req.url.queryParameters['month'] == '2026-11' ? 1100 : 1200),
    });
    final store = MemoryLocalStore();
    final repo = _repoWith(server, store);
    await repo.overview('2026-11');
    await repo.overview('2026-12');

    for (final (month, cents) in [('2026-11', 1100), ('2026-12', 1200)]) {
      final kept = await store.read<Map<String, dynamic>>('${StatsRepo.overviewCachePrefix}$month');
      expect(jsonDecode(jsonEncode(kept)), containsPair('month', containsPair('expenseCents', cents)));
    }
  });
}
