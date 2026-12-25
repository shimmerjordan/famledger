import 'package:famledger/data/local/local_store.dart';
import 'package:famledger/data/models/models.dart';
import 'package:famledger/data/repos/ledger_repo.dart';
import 'package:famledger/data/repos/merchants_repo.dart';
import 'package:famledger/data/repos/recurring_repo.dart';
import 'package:famledger/data/api/api_client.dart';
import 'package:flutter_test/flutter_test.dart';

import 'perks_rig.dart' show ScriptedServer, api, apiError;

Map<String, dynamic> recurringRow(
  String id, {
  String name = '房贷',
  String type = 'expense',
  int amountCents = 520000,
  String period = 'month',
  String nextOn = '2027-01-05',
  bool enabled = true,
  String? endOn,
  String? deletedAt,
}) => {
  'id': id,
  'name': name,
  'matchKey': name,
  'type': type,
  'amountCents': amountCents,
  'amountVaries': false,
  'currency': 'CNY',
  'accountId': 'a1',
  'toAccountId': null,
  'fundId': 'f1',
  'toFundId': null,
  'categoryId': 'c1',
  'memberId': 'm1',
  'note': null,
  'offBalance': false,
  'period': period,
  'anchorOn': nextOn,
  'nextOn': nextOn,
  'endOn': endOn,
  'enabled': enabled,
  'deletedAt': deletedAt,
};

Map<String, dynamic> changes(List<Map<String, dynamic>> recurring, {int next = 10}) => {
  'since': 0,
  'next': next,
  'more': false,
  'recurring': recurring,
};

class Rig {
  Rig(Map<String, List<Object>> handlers) : server = ScriptedServer(handlers), store = MemoryLocalStore() {
    client = ApiClient(baseUrl: 'https://x.dev', inner: server.client);
    ledger = LedgerRepo(api: client, store: store);
    repo = RecurringRepo(api: client, ledger: ledger);
  }

  final ScriptedServer server;
  final LocalStore store;
  late final ApiClient client;
  late final LedgerRepo ledger;
  late final RecurringRepo repo;
}

void main() {
  group('Recurring', () {
    test('排期说人话：每周五、每月 5 号、每季 5 号、每年 3 月 5 日；日子不像样时只剩周期', () {
      expect(Recurring.scheduleLabelOf('week', '2026-12-25'), '每周五');
      expect(Recurring.scheduleLabelOf('month', '2027-01-05'), '每月 5 号');
      expect(Recurring.scheduleLabelOf('quarter', '2027-01-05'), '每季 5 号');
      expect(Recurring.scheduleLabelOf('year', '2027-03-05'), '每年 3 月 5 日');
      expect(Recurring.scheduleLabelOf('month', ''), '每月');
    });

    test('摊到每月：周按 52/12、季除 3、年除 12', () {
      int monthly(String period) =>
          Recurring(id: 'r', name: 'x', amountCents: 12000, period: period).monthlyCents;
      expect(monthly('month'), 12000);
      expect(monthly('week'), 52000);
      expect(monthly('quarter'), 4000);
      expect(monthly('year'), 1000);
    });

    test('存进缓存再读回来一样；没写的字段有兜底', () {
      final item = Recurring.fromJson(recurringRow('r1', endOn: '2027-12-31', enabled: false));
      final again = Recurring.fromJson(item.toJson());
      expect(again.toJson(), item.toJson());
      expect(again.enabled, isFalse);
      expect(again.endOn, '2027-12-31');
      final bare = Recurring.fromJson(const {'id': 'r2', 'name': '会费'});
      expect((bare.type, bare.period, bare.enabled, bare.currency), ('expense', 'month', true, 'CNY'));
    });
  });

  group('LedgerRepo 同步周期账单', () {
    test('启用的在前、近的在前；删掉的（墓碑）拿走；缓存重开还在', () async {
      final rig = Rig({
        'GET $api/changes': [
          changes([
            recurringRow('off', name: '停用的', nextOn: '2026-12-01', enabled: false),
            recurringRow('late', name: '房贷', nextOn: '2027-01-05'),
            recurringRow('soon', name: '话费', nextOn: '2026-12-28'),
          ]),
          changes([recurringRow('late', deletedAt: '2026-12-23T00:00:00Z')], next: 11),
        ],
      });
      await rig.ledger.sync();
      expect([for (final r in rig.ledger.snapshot.recurring) r.id], ['soon', 'late', 'off']);
      expect(rig.ledger.snapshot.recurringOf('late')?.name, '房贷');

      await rig.ledger.sync();
      expect([for (final r in rig.ledger.snapshot.recurring) r.id], ['soon', 'off']);

      final reopened = LedgerRepo(api: rig.client, store: rig.store);
      await reopened.load();
      expect([for (final r in reopened.snapshot.recurring) r.id], ['soon', 'off']);
      expect(reopened.seq, 11);
    });

    test('老服务端的 /changes 里没有这张表：当成一条都没有', () async {
      final rig = Rig({
        'GET $api/changes': [
          {'since': 0, 'next': 3, 'more': false},
        ],
      });
      await rig.ledger.sync();
      expect(rig.ledger.snapshot.recurring, isEmpty);
    });

    test('缺这张表的老缓存从头拉一遍，不会漏掉以前建的', () async {
      final rig = Rig({
        'GET $api/changes': [
          changes([recurringRow('r1')], next: 60),
        ],
      });
      await rig.store.write(LedgerRepo.cacheKey, {
        for (final key in const [
          'assets', 'holdings', 'platforms', 'memberships', 'benefits', 'benefit_events', 'debts', //
        ])
          key: <Object>[],
        'seq': 42,
      });
      await rig.ledger.load();
      await rig.ledger.sync();
      expect(rig.server.all('GET', '$api/changes').first.url.queryParameters['since'], '0');
      expect(rig.ledger.snapshot.recurring.single.id, 'r1');
    });
  });

  group('RecurringRepo', () {
    test('从零建：只发填了的字段；写成功就落本地，同步失败不算没建成', () async {
      final rig = Rig({
        'POST $api/recurring': [
          {'recurring': recurringRow('r1')},
        ],
      });
      final item = await rig.repo.create(
        name: '房贷',
        type: 'expense',
        amountCents: 520000,
        nextOn: '2027-01-05',
        accountId: 'a1',
        note: '',
        clientId: 'cid-1',
      );
      expect(item.id, 'r1');
      expect(rig.server.bodyOf('POST', '$api/recurring'), {
        'name': '房贷', 'type': 'expense', 'amountCents': 520000, 'nextOn': '2027-01-05',
        'period': 'month', 'accountId': 'a1', 'clientId': 'cid-1',
      });
      expect(rig.ledger.snapshot.recurring.single.id, 'r1');
    });

    test('照流水建：只发流水 id 和改过的', () async {
      final rig = Rig({
        'POST $api/recurring': [
          {'recurring': recurringRow('r1')},
        ],
      });
      await rig.repo.createFrom('t1', period: 'year');
      expect(rig.server.bodyOf('POST', '$api/recurring'), {'transactionId': 't1', 'period': 'year'});
    });

    test('改、删都落本地；服务端拒了就原样抛出来', () async {
      final rig = Rig({
        'GET $api/changes': [
          changes([recurringRow('r1')]),
          {'since': 10, 'next': 10, 'more': false},
        ],
        'PATCH $api/recurring/r1': [
          {'recurring': recurringRow('r1', amountCents: 510000)},
          apiError(400, 'invalid_nextOn', '下次日期不能早于今天'),
        ],
        'DELETE $api/recurring/r1': [
          {'recurring': recurringRow('r1', deletedAt: '2026-12-23T00:00:00Z')},
        ],
      });
      await rig.ledger.sync();
      await rig.repo.update('r1', {'amountCents': 510000});
      expect(rig.ledger.snapshot.recurring.single.amountCents, 510000);
      await expectLater(
        rig.repo.update('r1', {'nextOn': '2020-01-01'}),
        throwsA(isA<ApiException>().having((e) => e.message, 'message', '下次日期不能早于今天')),
      );
      await rig.repo.delete('r1');
      expect(rig.ledger.snapshot.recurring, isEmpty);
    });

    test('建议：解析、忽略、撤销忽略', () async {
      final rig = Rig({
        'GET $api/recurring/suggestions': [
          {
            'items': [
              {
                'key': 'expense|CNY|招商银行房贷', 'name': '招商银行 房贷', 'type': 'expense',
                'amountCents': 520000, 'amountVaries': false, 'currency': 'CNY', 'accountId': 'a1',
                'period': 'month', 'count': 6, 'lastOn': '2026-12-05', 'nextOn': '2027-01-05', 'transactionId': 't9',
              },
            ],
          },
        ],
        'POST $api/recurring/ignore': [
          {'ok': true},
        ],
      });
      final s = (await rig.repo.suggestions()).single;
      expect((s.name, s.count, s.scheduleLabel, s.transactionId), ('招商银行 房贷', 6, '每月 5 号', 't9'));
      await rig.repo.ignore(s.key);
      expect(rig.server.bodyOf('POST', '$api/recurring/ignore'), {'key': s.key, 'ignored': true});
      await rig.repo.ignore(s.key, ignored: false);
      expect(rig.server.bodyOf('POST', '$api/recurring/ignore'), {'key': s.key, 'ignored': false});
    });
  });

  test('预算建议：按月问，解析成预算行', () async {
    final rig = Rig({
      'GET $api/budgets/suggestions': [
        {
          'months': ['2026-09', '2026-10', '2026-11'],
          'items': [
            {'scope': 'category', 'refId': 'c1', 'amountCents': 260000},
          ],
        },
      ],
    });
    final items = await rig.ledger.budgetSuggestions('2026-12');
    expect(rig.server.seen.single.url.queryParameters['month'], '2026-12');
    expect((items.single.scope, items.single.refId, items.single.amountCents), ('category', 'c1', 260000));
  });

  test('商户记忆仓库：拉到就缓存；拉不到就抛，缓存照样能读', () async {
    final rig = Rig({
      'GET $api/transactions/merchants': [
        {
          'items': [
            {'key': '全家', 'label': '全家', 'type': 'expense', 'categoryId': 'c1', 'count': 3, 'stable': true},
          ],
        },
        apiError(500, 'boom', '服务器出错了'),
      ],
    });
    final repo = MerchantsRepo(api: rig.client, store: rig.store);
    expect(await repo.cached(), isNull);
    expect((await repo.fetch()).find('expense', '全家')?.categoryId, 'c1');
    await expectLater(repo.fetch(), throwsA(isA<ApiException>()));
    expect((await repo.cached())?.find('expense', '全家')?.categoryId, 'c1');
  });
}
