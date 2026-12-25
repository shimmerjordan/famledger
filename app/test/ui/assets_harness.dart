import 'dart:convert';

import 'package:famledger/app/providers.dart';
import 'package:famledger/app/theme.dart';
import 'package:famledger/data/api/api_client.dart';
import 'package:famledger/data/local/local_store.dart';
import 'package:famledger/data/local/secure_store.dart';
import 'package:famledger/data/repos/session_repo.dart';
import 'package:famledger/ui/assets/asset_providers.dart';
import 'package:famledger/ui/assets/asset_routes.dart';
import 'package:famledger/ui/assets/assets_add.dart';
import 'package:famledger/ui/assets/assets_page.dart';
import 'package:famledger/ui/funds/funds_page.dart';
import 'package:famledger/ui/widgets/widgets.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

import 'import_fake.dart';
import 'perks_fake.dart';

// 资产页 widget 测试共用：一个记得住状态的假服务端（写完再 /changes 能拿到新样子），
// 加上真的 LedgerRepo / AssetsRepo / HoldingsRepo 和 go_router 路由。

/// 测试里的「现在」：本地 2026-09-23 上午十点。
final DateTime testNow = DateTime(2026, 9, 23, 10);

/// 三种要验「不溢出」的宽度：手机、中等、网页宽屏。
const List<Size> kWidths = [Size(400, 860), Size(800, 1000), Size(1400, 900)];

Map<String, dynamic> assetJson(
  String id, {
  String name = 'iPhone 16',
  String category = 'digital',
  int price = 599900,
  String purchasedOn = '2026-09-01',
  String status = 'in_use',
  String? endedOn,
  int? saleCents,
  int? expectedDays,
  String? note,
  String? transactionId,
  String? saleTransactionId,
  int sort = 0,
  String? valuationMethod,
  int? rateBp,
  int? residualBp,
  int? manualValueCents,
  String? manualValueOn,
  String? netWorth,
}) => {
  'id': id,
  'name': name,
  'category': category,
  'icon': null,
  'priceCents': price,
  'purchasedOn': purchasedOn,
  'status': status,
  'endedOn': endedOn,
  'saleCents': saleCents,
  'expectedDays': expectedDays,
  'note': note,
  'memberId': null,
  'transactionId': transactionId,
  'saleTransactionId': saleTransactionId,
  'sortOrder': sort,
  'archived': false,
  'deletedAt': null,
  // 估值字段：不给就不带这个键 —— 和 005 之前写下的老行一个样子，客户端得按 auto 兜底。
  if (valuationMethod != null) 'valuationMethod': valuationMethod,
  if (rateBp != null) 'rateBp': rateBp,
  if (residualBp != null) 'residualBp': residualBp,
  if (manualValueCents != null) 'manualValueCents': manualValueCents,
  if (manualValueOn != null) 'manualValueOn': manualValueOn,
  if (netWorth != null) 'netWorth': netWorth,
};

/// 物品接口认的估值字段（server/src/modules/assets.js）。
const List<String> kValuationKeys = [
  'valuationMethod',
  'rateBp',
  'residualBp',
  'manualValueCents',
  'manualValueOn',
  'netWorth',
];

Map<String, dynamic> holdingJson(
  String id, {
  String name = '招商中证白酒',
  String? code = '161725',
  String market = 'fund',
  int qty = 10000000,
  int cost = 100000,
  int? price = 12000,
  int? prev = 11000,
  String source = 'auto',
  DateTime? priceAt,
  String openedOn = '2026-09-14',
  String? accountId = 'inv',
  int realized = 0,
  int sort = 0,
}) => {
  'id': id,
  'name': name,
  'code': code,
  'market': market,
  'quantityE4': qty,
  'costCents': cost,
  'priceE4': price,
  'prevCloseE4': prev,
  'priceSource': source,
  'priceAt': price == null
      ? null
      : (priceAt ?? testNow.subtract(const Duration(hours: 1)))
            .toUtc()
            .toIso8601String(),
  'openedOn': openedOn,
  'accountId': accountId,
  'realizedCents': realized,
  'note': null,
  'sortOrder': sort,
  'archived': false,
  'deletedAt': null,
};

const List<Map<String, dynamic>> defaultAccounts = [
  {'id': 'bank', 'name': '工行卡', 'kind': 'bank', 'sortOrder': 0},
  {'id': 'inv', 'name': '证券户', 'kind': 'invest', 'sortOrder': 1},
  {'id': 'wx', 'name': '微信', 'kind': 'wechat', 'sortOrder': 2},
];

/// 记得住状态的假服务端：只实现资产页会碰到的接口，行为照 server/src/modules/*.js。
class AssetsBackend {
  AssetsBackend({
    List<Map<String, dynamic>> assets = const [],
    List<Map<String, dynamic>> holdings = const [],
    List<Map<String, dynamic>> accounts = defaultAccounts,
    this.members = const [],
    PerksFake? perks,
    ImportFake? imports,
  }) : accounts = [for (final a in accounts) {...a}],
       perks = perks ?? PerksFake(),
       imports = imports ?? ImportFake() {
    for (final a in assets) {
      this.assets[a['id'] as String] = {...a};
    }
    for (final h in holdings) {
      this.holdings[h['id'] as String] = {...h};
    }
  }

  final Map<String, Map<String, dynamic>> assets = {};
  final Map<String, Map<String, dynamic>> holdings = {};

  /// 债务（modules/debts.js）：每笔背后一个 kind = 'debt' 的内部账户，余额记在 [accountBalances] 里。
  final Map<String, Map<String, dynamic>> debts = {};

  /// 流水（债务「关联已有流水」、流水详情用）：`GET /transactions?type=&accountId=` 按这里筛，`GET /transactions/:id`
  /// 取一条；关联进债务时照 debts.js 把那笔改成转账。平时为空（债务详情的「往来」也就回空）。
  final List<Map<String, dynamic>> transactions = [];
  final List<Map<String, dynamic>> accounts;

  /// `/changes` 里的家庭成员（会员卡的持有人 chip 用）。
  final List<Map<String, dynamic>> members;

  /// 「数码」「二手」之外再给几个类别。
  List<Map<String, dynamic>> extraCategories = const [];

  /// 会员权益那几张表和接口（test/ui/perks_fake.dart）。
  final PerksFake perks;

  /// AI 渠道列表和 AI 导入的两个接口（test/ui/import_fake.dart）。
  final ImportFake imports;
  final List<Map<String, dynamic>> _tombstones = [];
  final List<http.Request> seen = [];

  /// 下一次打到这个 `METHOD /path`（不带 /api/v1）就回这个错误。
  final Map<String, (int, String, String)> failNext = {};

  /// 打到这个 `METHOD /path` 一直回这个错误，拿掉之前每次都是（重试也是）。
  final Map<String, (int, String, String)> failAlways = {};

  /// 打到这个 `METHOD /path` 一直连不上（网络错误），拿掉之前每次都是。
  final Set<String> offline = {};

  /// 下一次打到这个 `METHOD /path` 先等这么久再回（看「请求还在路上」那几帧）。
  final Map<String, Duration> delayNext = {};

  /// 为真时 `/changes` 的 next 不往前走 —— 像真服务端那样「没有新数据」。
  bool frozenSeq = false;

  /// 下一次打到这个 `METHOD /path` 时照常处理、落库，但回应丢在路上（连接被重置）——
  /// App 那边拿到的是「可能已经送到」的网络错误。
  final Set<String> dropResponseNext = {};

  /// 照 server/src/lib/idempotency.js：同一个接口、同一个 clientId 再来，回第一次的结果并标 replayed。
  final Map<String, Map<String, dynamic>> _replies = {};

  /// `GET /stats/overview` 按下面几样现拼（照 server/src/modules/stats.js 的口径）。
  Map<String, int> accountBalances = {'bank': 1000000};
  int investNetCents = 0;

  /// overview 里各基金的余额（fundId → 分）；没写的基金不出现在 `funds` 里。
  Map<String, int> fundBalances = {};

  /// 同步给客户端的基金，默认只有家庭公共和个人零花两只；要试目标/储备基金就往这里加。
  List<Map<String, dynamic>> extraFunds = [];

  /// 老服务端：总览里没有 cashCents / investAccountsCents / investNetCents 这些分项。
  bool legacyOverview = false;

  /// 持仓总市值；null = 不回这个键。比 [investNetCents] 大出来的就是挂了账户的持仓成本。
  int? investMarketCents;

  /// `{valueCents, includedCents, count}`；null = 老服务端，不回 physical / netWorthExPhysicalCents。
  Map<String, dynamic>? physical;

  /// `GET /settings` 回它，`PATCH /settings` 一层深合并进来。
  final Map<String, dynamic> settings = {
    'name': '小明家',
    'currency': 'CNY',
    'capture': <String, dynamic>{},
    'ui': <String, dynamic>{'firstDayOfMonth': 1},
    'assets': <String, dynamic>{'netWorthIncludesPhysical': true},
  };

  /// `POST /holdings/refresh` 回什么。
  Map<String, dynamic> refreshResult = {
    'updated': 0,
    'failed': <Object>[],
    'refreshedAt': testNow.toUtc().toIso8601String(),
    'throttled': false,
  };

  int _seq = 0;
  int _ids = 0;

  List<http.Request> requests(String method, String path) => [
    for (final r in seen)
      if (r.method == method && r.url.path == '/api/v1$path') r,
  ];

  Map<String, dynamic> lastBody(String method, String path) =>
      jsonDecode(requests(method, path).last.body) as Map<String, dynamic>;

  http.Client get client => MockClient((req) async {
    seen.add(req);
    final path = req.url.path.replaceFirst('/api/v1', '');
    final key = '${req.method} $path';
    final delay = delayNext.remove(key);
    if (delay != null) await Future<void>.delayed(delay);
    if (offline.contains(key)) {
      throw http.ClientException('Network is unreachable', req.url);
    }
    final fail = failNext.remove(key) ?? failAlways[key];
    if (fail != null) return _error(fail.$1, fail.$2, fail.$3);
    final body = req.body.isEmpty
        ? <String, dynamic>{}
        : jsonDecode(req.body) as Map<String, dynamic>;
    final seg = path.split('/').where((s) => s.isNotEmpty).toList();

    final clientId = body['clientId'];
    final replyKey = clientId is String ? '${req.method} $path|$clientId' : null;
    final first = replyKey == null ? null : _replies[replyKey];
    if (first != null) return _ok({...perks.reread(path, first), 'replayed': true});

    final http.Response res;
    if (req.method == 'GET' && path == '/changes') {
      res = _ok(_changes());
    } else if (req.method == 'GET' && path == '/stats/overview') {
      res = _ok(overview());
    } else if (path == '/settings') {
      res = _settings(req.method, body);
    } else if (seg.isNotEmpty && seg.first == 'assets') {
      res = _assets(req.method, seg, body);
    } else if (seg.isNotEmpty && seg.first == 'holdings') {
      res = _holdings(req.method, seg, body);
    } else if (seg.isNotEmpty && seg.first == 'debts') {
      res = _debts(req.method, seg, body);
    } else if (seg.isNotEmpty && seg.first == 'accounts') {
      res = _accounts(req.method, seg, body);
    } else if (seg.isNotEmpty && seg.first == 'funds') {
      // 板块：只管新建 / 修改（每月进账规则跟着请求体原样存下）。
      if (req.method == 'POST' && seg.length == 1) {
        final row = {'id': 'f-new${++_fundIds}', 'kind': 'custom', 'color': '#c36a4f', ...body}..remove('clientId');
        fundRows[row['id'] as String] = row;
        res = _ok({'fund': row}, 201);
      } else if (req.method == 'PATCH' && seg.length == 2 && fundRows.containsKey(seg[1])) {
        res = _ok({'fund': fundRows[seg[1]]!..addAll(body)});
      } else {
        res = _error(404, 'not_found', '板块不存在');
      }
    } else if (req.method == 'GET' && path == '/transactions') {
      // 按类型 / 账户筛 [transactions]（平时为空：债务详情的「往来」就回空）。
      final q = req.url.queryParameters;
      res = _ok({
        'items': [
          for (final t in transactions)
            if ((q['type'] == null || t['type'] == q['type']) &&
                (q['accountId'] == null || t['accountId'] == q['accountId'] || t['toAccountId'] == q['accountId']))
              t,
        ],
      });
    } else if (req.method == 'GET' && seg.length == 2 && seg.first == 'transactions') {
      final t = transactions.where((t) => t['id'] == seg[1]).firstOrNull;
      res = t == null ? _error(404, 'not_found', '这笔流水不存在') : _ok({'transaction': t});
    } else if (req.method == 'POST' && path == '/transactions') {
      // 记一笔（股票账户的转入 / 转出）：存进 [transactions]，转账两头的余额跟着动。
      final row = <String, dynamic>{'id': _id('tx'), 'status': 'confirmed', 'source': 'manual', 'currency': 'CNY', ...body};
      transactions.add(row);
      if (row['type'] == 'transfer') {
        final amount = row['amountCents'] as int;
        accountBalances[row['accountId'] as String] = (accountBalances[row['accountId']] ?? 0) - amount;
        accountBalances[row['toAccountId'] as String] = (accountBalances[row['toAccountId']] ?? 0) + amount;
      }
      res = _ok({'transaction': row}, 201);
    } else if (seg.isNotEmpty && PerksFake.resources.contains(seg.first)) {
      res = perks.handle(req.method, seg, body, req.url.queryParameters);
    } else if (seg.isNotEmpty && ImportFake.resources.contains(seg.first)) {
      res = imports.handle(req.method, seg, body, this);
    } else {
      res = _error(404, 'not_found', '没有这个接口 $path');
    }
    if (replyKey != null && res.statusCode < 300) {
      _replies[replyKey] = jsonDecode(res.body) as Map<String, dynamic>;
    }
    if (dropResponseNext.remove('${req.method} $path')) {
      throw http.ClientException('Connection reset by peer', req.url);
    }
    return res;
  });

  /// 撤销导入（test/ui/import_fake.dart）用：删掉这件物品并留墓碑。
  void buryAsset(String id) {
    final row = assets.remove(id);
    if (row != null) _tombstones.add({...row, 'deletedAt': testNow.toUtc().toIso8601String(), 'kind': 'asset'});
  }

  Map<String, dynamic> _changes() => {
    'since': 0,
    'next': frozenSeq ? _seq : ++_seq,
    'more': false,
    'members': members,
    'accounts': accounts,
    'funds': [
      {'id': 'f1', 'name': '家庭公共', 'kind': 'shared', 'isDefault': true, 'sortOrder': 0},
      {'id': 'f2', 'name': '个人零花', 'kind': 'personal', 'sortOrder': 1},
      ...extraFunds,
    ],
    'categories': [
      {'id': 'c1', 'name': '数码', 'kind': 'expense', 'sortOrder': 0},
      {'id': 'c2', 'name': '二手', 'kind': 'income', 'sortOrder': 1},
      ...extraCategories,
    ],
    'assets': [...assets.values, ..._tombstones.where((t) => t['kind'] == 'asset')],
    'debts': [
      ...debts.values,
      ..._tombstones.where((t) => t['kind'] == 'debtRow'),
    ],
    'holdings': [
      ...holdings.values,
      ..._tombstones.where((t) => t['kind'] == 'holding'),
    ],
    ...perks.changes(),
  };

  Map<String, dynamic> overview() {
    final accountsNet = accountBalances.values.fold<int>(0, (sum, v) => sum + v);
    // 分项照 stats.js：现金流 = 非投资账户，投资账户单列（这个假服务端还没有债务账户）。
    final kindOf = {for (final a in accounts) a['id']: a['kind']};
    var cash = 0;
    var investAccounts = 0;
    accountBalances.forEach((id, v) {
      if (kindOf[id] == 'debt') return;
      if (kindOf[id] == 'invest' || kindOf[id] == 'stock') {
        investAccounts += v;
      } else {
        cash += v;
      }
    });
    // 股票账户（stats.js 第 4 条）：填过市值的补浮盈（市值 − 余额），市值进估值。
    var stockNet = 0;
    var stockMarket = 0;
    for (final a in accounts) {
      if (a['kind'] != 'stock' || a['valueCents'] == null) continue;
      final value = a['valueCents'] as int;
      stockNet += value - (accountBalances[a['id']] ?? 0);
      stockMarket += value;
    }
    // 债务：按方向分应收应付，只有计入净资产的进净资产（stats.js 第 6 条）。
    var receivable = 0, payable = 0, countedReceivable = 0, countedPayable = 0;
    for (final d in debts.values) {
      final bal = accountBalances[d['accountId']] ?? 0;
      final r = bal > 0 ? bal : 0;
      final pay = bal < 0 ? -bal : 0;
      receivable += r;
      payable += pay;
      if (d['counted'] == true) {
        countedReceivable += r;
        countedPayable += pay;
      }
    }
    final uncountedDebts = (receivable - countedReceivable) - (payable - countedPayable);
    final exPhysical = accountsNet - uncountedDebts + investNetCents + stockNet;
    final counted = (settings['assets'] as Map)['netWorthIncludesPhysical'] == true;
    final p = physical;
    final included = p == null || !counted ? 0 : p['includedCents'] as int;
    return {
      'netWorthCents': exPhysical + included,
      'assetsCents': exPhysical + included,
      'liabilitiesCents': 0,
      'month': {
        'expenseCents': 0,
        'incomeCents': 0,
        'byFund': <Object>[],
        'byCategory': <Object>[],
        'byMember': <Object>[],
        'budgets': <Object>[],
      },
      'pendingCount': 0,
      'funds': [
        for (final e in fundBalances.entries)
          {'fundId': e.key, 'balanceCents': e.value},
      ],
      'accounts': [
        for (final e in accountBalances.entries)
          {'accountId': e.key, 'balanceCents': e.value},
      ],
      if (investMarketCents != null || stockMarket > 0) 'investMarketCents': (investMarketCents ?? 0) + stockMarket,
      if (!legacyOverview) ...{
        'cashCents': cash,
        'investAccountsCents': investAccounts,
        'investNetCents': investNetCents + stockNet,
        if (debts.isNotEmpty)
          'debts': {
            'receivableCents': receivable,
            'payableCents': payable,
            'countedReceivableCents': countedReceivable,
            'countedPayableCents': countedPayable,
            'count': debts.length,
          },
      },
      if (p != null) 'netWorthExPhysicalCents': exPhysical,
      if (p != null) 'physical': {...p, 'counted': counted},
    };
  }

  http.Response _settings(String method, Map<String, dynamic> body) {
    if (method == 'PATCH') {
      body.forEach((key, value) {
        final current = settings[key];
        if (value is Map && current is Map) {
          current.addAll(value);
        } else {
          settings[key] = value;
        }
      });
    }
    return _ok(settings);
  }

  String _id(String prefix) => '$prefix-new${++_ids}';

  /// 债务按 d1、d2…… 编号，测试里好指。
  int _debtIds = 0;

  /// 板块（POST /funds 建的）。
  final Map<String, Map<String, dynamic>> fundRows = {};
  int _fundIds = 0;

  /// 真服务端会先认付款时就在账上的那笔（transactions.js 的 recordOnce），认了就在回应里说一声。
  bool alreadyRecorded = false;

  Map<String, dynamic> get _already => {if (alreadyRecorded) 'alreadyRecorded': true};

  http.Response _assets(String method, List<String> seg, Map<String, dynamic> body) {
    if (method == 'POST' && seg.length == 1) {
      final price = body['priceCents'] as int;
      final record = body['recordTransaction'] != null && price > 0;
      final row = assetJson(
        _id('a'),
        name: body['name'] as String,
        category: body['category'] as String? ?? 'other',
        price: price,
        purchasedOn: body['purchasedOn'] as String,
        expectedDays: body['expectedDays'] as int?,
        note: body['note'] as String?,
        transactionId: record ? 'tx-buy' : null,
        sort: assets.length,
      );
      for (final key in kValuationKeys) {
        if (body.containsKey(key)) row[key] = body[key];
      }
      assets[row['id'] as String] = row;
      return _ok({'asset': row, if (record) ..._already}, 201);
    }
    final row = assets[seg[1]];
    if (row == null) return _error(404, 'not_found', '物品不存在');
    if (method == 'PATCH') {
      row.addAll(body);
      if (row['status'] == 'in_use' || row['status'] == 'idle') {
        row['endedOn'] = null;
        row['saleCents'] = null;
      }
      return _ok({'asset': row});
    }
    if (method == 'POST' && seg.length == 3 && seg[2] == 'sell') {
      if (row['status'] == 'sold') return _error(409, 'already_sold', '这件已经卖出了');
      final sale = body['saleCents'] as int;
      row
        ..['status'] = 'sold'
        ..['endedOn'] = body['endedOn']
        ..['saleCents'] = sale
        ..['saleTransactionId'] =
            body['recordTransaction'] != null && sale > 0 ? 'tx-sale' : null;
      return _ok({'asset': row, ..._already});
    }
    if (method == 'DELETE') {
      assets.remove(seg[1]);
      final gone = {...row, 'deletedAt': testNow.toUtc().toIso8601String(), 'kind': 'asset'};
      _tombstones.add(gone);
      return _ok({'asset': gone});
    }
    return _error(404, 'not_found', '没有这个接口');
  }

  http.Response _holdings(String method, List<String> seg, Map<String, dynamic> body) {
    if (method == 'POST' && seg.length == 2 && seg[1] == 'refresh') {
      return _ok(refreshResult);
    }
    if (method == 'POST' && seg.length == 1) {
      final row = holdingJson(
        _id('h'),
        name: body['name'] as String? ?? '',
        code: body['code'] as String?,
        market: body['market'] as String? ?? 'other',
        // 非份额类（定期、活期……）不发份额：服务端记一份（invest.js 的 HELD_E4）。
        qty: body['quantityE4'] as int? ?? 10000,
        cost: body['costCents'] as int,
        price: body['priceE4'] as int?,
        prev: null,
        source: body['priceSource'] as String? ?? 'manual',
        openedOn: body['openedOn'] as String,
        accountId: body['accountId'] as String?,
        sort: holdings.length,
      );
      for (final k in ['kind', 'institution', 'rateE6', 'rateMaxE6', 'maturesOn', 'valueCents', 'realizedCents']) {
        if (body.containsKey(k)) row[k] = body[k];
      }
      holdings[row['id'] as String] = row;
      return _ok({'holding': row}, 201);
    }
    final row = holdings[seg[1]];
    if (row == null) return _error(404, 'not_found', '持仓不存在');
    if (method == 'PATCH') {
      row.addAll(body);
      if (body.containsKey('valueCents')) row['valueOn'] = '2026-09-23';
      if (body.containsKey('priceE4')) {
        row['prevCloseE4'] = null;
        row['priceAt'] = testNow.toUtc().toIso8601String();
      }
      return _ok({'holding': row});
    }
    if (method == 'POST' && seg.length == 3 && seg[2] == 'trade') {
      final amount = body['amountCents'] as int;
      var qty = row['quantityE4'] as int;
      var cost = row['costCents'] as int;
      var realized = 0;
      final kind = row['kind'] as String? ?? (row['market'] == 'fund' ? 'fund' : 'stock');
      final unit = const {'fund', 'stock', 'gold'}.contains(kind);
      final deposit = const {'fixed', 'structured', 'bond', 'repo'}.contains(kind);
      if (body['side'] == 'income') {
        realized = amount;
      } else if (deposit) {
        // 定期：取出就是结清（holdings.js）。
        realized = amount - cost;
        cost = 0;
        qty = 0;
      } else if (!unit) {
        final value = row['valueCents'] as int?;
        final current = value ?? cost;
        if (body['side'] == 'buy') {
          cost += amount;
          if (value != null) row['valueCents'] = value + amount;
        } else {
          final prop = amount == current ? cost : (cost * amount * 2 + current) ~/ (2 * current);
          realized = amount - prop;
          cost -= prop;
          if (value != null) row['valueCents'] = value - amount;
          if (amount == current) qty = 0;
        }
      } else if (body['side'] == 'buy') {
        final q = body['quantityE4'] as int;
        qty += q;
        cost += amount;
      } else {
        final q = body['quantityE4'] as int;
        if (q > qty) {
          return _error(400, 'insufficient_quantity', '卖出份额超过了持有份额');
        }
        final prop = q == qty ? cost : (cost * q * 2 + qty) ~/ (2 * qty);
        realized = amount - prop;
        qty -= q;
        cost -= prop;
      }
      row
        ..['quantityE4'] = qty
        ..['costCents'] = cost
        ..['realizedCents'] = (row['realizedCents'] as int) + realized;
      final txs = body['recordTransaction'] == null
          ? <Object>[]
          : [
              {
                'id': 'tx-trade',
                'clientId': 'tx-trade',
                'type': 'transfer',
                'amountCents': amount,
                'occurredAt': '${body['occurredOn']}T12:00:00+08:00',
              },
            ];
      return _ok({'holding': row, 'transactions': txs});
    }
    if (method == 'DELETE') {
      holdings.remove(seg[1]);
      final gone = {...row, 'deletedAt': testNow.toUtc().toIso8601String(), 'kind': 'holding'};
      _tombstones.add(gone);
      return _ok({'holding': gone});
    }
    return _error(404, 'not_found', '没有这个接口');
  }

  /// 照 debts.js 的「关联已有流水」：借款类把那笔支出 / 收入改成真账户和内部账户之间的转账
  /// （effect > 0 钱出真账户，< 0 钱进真账户），类别、板块清掉；人情不改那笔。返回改后的那笔（人情 null）。
  Map<String, dynamic>? _linkTx(String id, String internalId, int effect, {required bool favor}) {
    final t = transactions.firstWhere((t) => t['id'] == id);
    if (favor) return null;
    final real = t['accountId'] as String;
    t['type'] = 'transfer';
    t['accountId'] = effect > 0 ? real : internalId;
    t['toAccountId'] = effect > 0 ? internalId : real;
    t['categoryId'] = null;
    t['fundId'] = null;
    t['toFundId'] = null;
    return t;
  }

  http.Response _debts(String method, List<String> seg, Map<String, dynamic> body) {
    if (method == 'POST' && seg.length == 1) {
      final id = 'd${++_debtIds}';
      final accountId = 'acct-$id';
      final lend = body['direction'] == 'lend';
      final kind = body['kind'] as String? ?? 'loan';
      final amount = body['amountCents'] as int;
      final cp = body['counterparty'] as String;
      final rt = body['recordTransaction'] as Map?;
      final via = rt?['accountId'] as String?;
      final linkId = rt?['transactionId'] as String?;
      final settled = body['settledCents'] as int? ?? 0;
      final sign = lend ? 1 : -1;
      accounts.add({
        'id': accountId,
        'name': kind == 'favor' ? '人情 $cp' : (lend ? '借给 $cp' : '欠 $cp'),
        'kind': 'debt',
        'sortOrder': 99,
      });
      // 记账前已经收回 / 还掉的部分：按不记流水收回一次（debts.js）。
      accountBalances[accountId] = sign * (amount - settled);
      if (via != null) accountBalances[via] = (accountBalances[via] ?? 0) - sign * amount;
      // 关联已有流水：真账户早被那笔扣过了，只把那笔改成转账。
      if (linkId != null) _linkTx(linkId, accountId, sign, favor: kind == 'favor');
      final row = <String, dynamic>{
        'id': id,
        'accountId': accountId,
        'direction': body['direction'],
        'kind': kind,
        'counterparty': cp,
        'amountCents': amount,
        'startedOn': body['startedOn'],
        'dueOn': body['dueOn'],
        'counted': body['counted'] ?? kind != 'favor',
        'memberId': body['memberId'],
        'note': body['note'],
        'currency': body['currency'] ?? 'CNY',
        'memoLog': [
          if ((via == null && linkId == null) || kind == 'favor')
            {'on': body['startedOn'], 'amountCents': sign * amount, 'note': '起始', 'recorded': via != null || linkId != null},
          if (settled > 0)
            {'on': '2026-09-23', 'amountCents': -sign * settled, 'note': lend ? '之前已收回' : '之前已还', 'recorded': false, 'action': 'settle'},
        ],
        'sortOrder': debts.length,
        'archived': false,
      };
      debts[id] = row;
      return _ok({'debt': row}, 201);
    }
    final row = debts[seg[1]];
    if (row == null) return _error(404, 'not_found', '债务不存在');
    // 备忘行：PATCH / DELETE /debts/:id/memo/:index（金额跟着原来那行的正负号）。
    if (seg.length == 4 && seg[2] == 'memo') {
      final log = [...(row['memoLog'] as List).cast<Map>()].map((m) => Map<String, dynamic>.from(m)).toList();
      final i = int.parse(seg[3]);
      if (i >= log.length) return _error(404, 'not_found', '这行备忘不存在了');
      if (method == 'DELETE') {
        log.removeAt(i);
      } else {
        final old = log[i];
        final sign = (old['amountCents'] as int) < 0 ? -1 : 1;
        if (body['amountCents'] != null) old['amountCents'] = sign * (body['amountCents'] as int);
        if (body['on'] != null) old['on'] = body['on'];
        if (body['note'] != null) old['note'] = body['note'];
      }
      row['memoLog'] = log;
      return _ok({'debt': row});
    }
    if (method == 'PATCH') {
      row.addAll(body);
      return _ok({'debt': row});
    }
    if (method == 'POST' && seg.length == 3 && seg[2] == 'settle') {
      final add = body['action'] == 'add';
      final amount = body['amountCents'] as int;
      final sign = row['direction'] == 'lend' ? 1 : -1;
      final accountId = row['accountId'] as String;
      final outstanding = sign * (accountBalances[accountId] ?? 0);
      if (!add && amount > outstanding) return _error(400, 'over_settle', '比还剩的多了');
      final effect = add ? sign : -sign;
      accountBalances[accountId] = (accountBalances[accountId] ?? 0) + effect * amount;
      final via = body['accountId'] as String?;
      final linkId = body['transactionId'] as String?;
      if (via != null && linkId != null) return _error(400, 'invalid_transactionId', 'accountId 和 transactionId 只能给一个');
      if (via != null) accountBalances[via] = (accountBalances[via] ?? 0) - effect * amount;
      final linked = linkId == null ? null : _linkTx(linkId, accountId, effect, favor: row['kind'] == 'favor');
      if (add) row['amountCents'] = (row['amountCents'] as int) + amount;
      if ((via == null && linkId == null) || row['kind'] == 'favor') {
        row['memoLog'] = [
          ...(row['memoLog'] as List),
          {
            'on': body['occurredOn'],
            'amountCents': effect * amount,
            'note': body['note'] ?? '',
            'recorded': via != null || linkId != null,
            'action': add ? 'add' : 'settle',
          },
        ];
      }
      return _ok({'debt': row, 'transactions': [if (linked != null) linked]});
    }
    if (method == 'DELETE') {
      debts.remove(seg[1]);
      final gone = {...row, 'deletedAt': testNow.toUtc().toIso8601String()};
      _tombstones.add({...gone, 'kind': 'debtRow', 'debtKind': row['kind']});
      return _ok({'debt': gone});
    }
    return _error(404, 'not_found', '没有这个接口');
  }

  /// 股票账户的市值（照 accounts.js）：`valueCents: null` 清掉；给了就写市值、日期，valueLog 同一天覆盖、按日期排。
  void _applyValue(Map<String, dynamic> row, Map<String, dynamic> body) {
    if (!body.containsKey('valueCents')) return;
    final value = body['valueCents'];
    if (value == null) {
      row['valueCents'] = null;
      row['valueOn'] = null;
      return;
    }
    final on = body['valueOn'] as String? ?? '2026-09-23';
    row['valueCents'] = value;
    row['valueOn'] = on;
    final log = [
      for (final e in (row['valueLog'] as List? ?? const []))
        if (e['on'] != on) Map<String, dynamic>.from(e as Map),
      {'on': on, 'valueCents': value},
    ]..sort((a, b) => (a['on'] as String).compareTo(b['on'] as String));
    row['valueLog'] = log;
  }

  /// 账户：新建、改（含市值）、把持仓并进股票账户（照 server/src/modules/accounts.js）。
  http.Response _accounts(String method, List<String> seg, Map<String, dynamic> body) {
    if (method == 'POST' && seg.length == 1) {
      final id = _id('acc');
      final row = <String, dynamic>{
        'id': id,
        'kind': 'other',
        'sortOrder': accounts.length,
        'archived': false,
        'valueLog': <Object>[],
        ...body,
      }..remove('clientId')..remove('valueCents')..remove('valueOn')..remove('currentBalanceCents');
      // 新建时照实填的「现在余额」：还没有流水，就是初始余额。
      final opening = (body['currentBalanceCents'] ?? body['initialBalanceCents']) as int? ?? 0;
      row['initialBalanceCents'] = opening;
      if (row['kind'] != 'stock' && (body['valueCents'] != null || body['valueOn'] != null)) {
        return _error(400, 'invalid_valueCents', '只有股票账户记市值');
      }
      _applyValue(row, body);
      accounts.add(row);
      accountBalances[id] = opening;
      return _ok({'account': row}, 201);
    }
    final row = accounts.where((a) => a['id'] == seg[1]).firstOrNull;
    if (row == null) return _error(404, 'not_found', '账户不存在');
    if (method == 'PATCH' && seg.length == 2) {
      final kind = body['kind'] as String? ?? row['kind'];
      if (kind != 'stock' && body['valueCents'] != null) return _error(400, 'invalid_valueCents', '只有股票账户记市值');
      final oldInitial = row['initialBalanceCents'] as int? ?? 0;
      row.addAll({...body}..remove('valueCents')..remove('valueOn')..remove('currentBalanceCents'));
      if (body.containsKey('initialBalanceCents')) {
        accountBalances[row['id'] as String] =
            (accountBalances[row['id']] ?? 0) + ((body['initialBalanceCents'] as int?) ?? 0) - oldInitial;
      }
      if (kind != 'stock') {
        row['valueCents'] = null;
        row['valueOn'] = null;
      }
      _applyValue(row, body);
      return _ok({'account': row});
    }
    if (method == 'POST' && seg.length == 3 && seg[2] == 'absorb') {
      if (row['kind'] != 'stock') return _error(400, 'invalid_accountId', '只能并进股票账户');
      final id = row['id'] as String;
      final ids = (body['holdingIds'] as List).cast<String>();
      final txs = <Map<String, dynamic>>[];
      var intoInitial = 0;
      for (final hid in ids) {
        final h = holdings[hid];
        if (h == null || h['archived'] == true) return _error(400, 'invalid_holdingIds', '持仓 $hid 不能并');
        final cost = h['costCents'] as int;
        final linked = h['accountId'] as String?;
        final alive = linked != null && accounts.any((a) => a['id'] == linked);
        if (cost > 0 && alive && linked != id) {
          accountBalances[linked] = (accountBalances[linked] ?? 0) - cost;
          accountBalances[id] = (accountBalances[id] ?? 0) + cost;
          txs.add({
            'id': _id('tx'),
            'clientId': _id('c'),
            'type': 'transfer',
            'amountCents': cost,
            'currency': 'CNY',
            'occurredAt': '2026-09-23T12:00:00+08:00',
            'accountId': linked,
            'toAccountId': id,
            'merchant': '移仓 ${h['name']}',
            'source': 'manual',
            'status': 'confirmed',
          });
        } else if (cost > 0 && !alive) {
          intoInitial += cost;
        }
        h['archived'] = true;
      }
      row['initialBalanceCents'] = (row['initialBalanceCents'] as int? ?? 0) + intoInitial;
      accountBalances[id] = (accountBalances[id] ?? 0) + intoInitial;
      _applyValue(row, body);
      transactions.addAll(txs);
      return _ok({'account': row, 'holdings': [for (final hid in ids) holdings[hid]], 'transactions': txs});
    }
    return _error(404, 'not_found', '没有这个接口');
  }

  static http.Response _ok(Object body, [int status = 200]) => http.Response(
    jsonEncode(body),
    status,
    headers: {'content-type': 'application/json; charset=utf-8'},
  );

  static http.Response _error(int status, String code, String message) =>
      http.Response(
        jsonEncode({
          'error': {'code': code, 'message': message},
        }),
        status,
        headers: {'content-type': 'application/json; charset=utf-8'},
      );
}

/// 已登录的会话：[role] 是 admin 还是 member（净资产开关只有管理员能动）。
Future<SessionRepo> sessionAs(String role) async {
  final secure = MemorySecureStore();
  secure.data[SessionRepo.sessionKey] = jsonEncode({
    'baseUrl': 'https://x.dev',
    'token': 'tok',
    'deviceId': 'dev',
    'me': {'id': 'm1', 'username': 'mama', 'displayName': '妈妈', 'role': role},
  });
  final repo = SessionRepo(secure: secure);
  await repo.restore();
  return repo;
}

/// [session] 不给 = 没登录（不是管理员）。[overrides] 追加在后面（比如换掉打开链接的函数）。
ProviderContainer bootAssets(
  AssetsBackend backend, {
  LocalStore? store,
  SessionRepo? session,
  List<Override> overrides = const [],
}) => ProviderContainer(
      overrides: [
        localStoreProvider.overrideWithValue(store ?? MemoryLocalStore()),
        secureStoreProvider.overrideWithValue(MemorySecureStore()),
        sessionRepoProvider.overrideWithValue(
          session ?? SessionRepo(secure: MemorySecureStore()),
        ),
        apiProvider.overrideWithValue(
          ApiClient(baseUrl: 'https://x.dev', token: 'tok', inner: backend.client),
        ),
        assetClockProvider.overrideWithValue(() => testNow),
        ...overrides,
      ],
    );

/// 点开（收起）资产页顶上的净资产总览。
Future<void> expandWorth(WidgetTester tester) async {
  await tester.tap(find.byKey(const ValueKey('net-worth-strip')));
  await settle(tester);
}

/// 净资产点开后列的几段（窄屏），一段一项：「现金流 ¥9,800.00」。没点开就是空的。
List<String> worthFigures(WidgetTester tester) => [
  for (final key in ['cash', 'disposable', 'invest', 'debts', 'physical'])
    if (find.byKey(ValueKey('net-worth-figure-$key')).evaluate().isNotEmpty)
      () {
        // 一行里依次是：名目、口径、数（有几种币种就有几个）。
        final row = find.byKey(ValueKey('net-worth-figure-$key'));
        final texts = [
          for (final t in tester.widgetList<Text>(find.descendant(of: row, matching: find.byType(Text)))) t.data ?? '',
        ];
        return '${texts.first} ${texts.skip(2).join(' + ')}';
      }(),
];

/// 从 [location] 打开资产路由（带父页，所以表单保存后能 pop 回列表）。
Future<void> pumpAssetsAt(
  WidgetTester tester,
  ProviderContainer container,
  String location, {
  Size size = const Size(400, 1600),
}) async {
  addTearDown(container.dispose);
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  final router = GoRouter(
    initialLocation: location,
    routes: [
      // 外壳只借它右下角那颗「新建」：手机上它画在外壳里（app/shell.dart）。
      ShellRoute(
        builder: (context, state, child) => Scaffold(
          body: child,
          floatingActionButton: state.uri.path == '/assets' && !addButtonInAppBar(context)
              ? AssetsAddFab(tab: requestedAssetsTab(state.uri) ?? AssetsPage.defaultTab)
              : null,
        ),
        routes: [assetsTabRoute()],
      ),
      GoRoute(path: '/transactions', builder: (context, state) => const Scaffold(body: Text('账单页'))),
      GoRoute(
        path: '/transactions/:id',
        builder: (context, state) =>
            Scaffold(body: Text('流水 ${state.pathParameters['id']}')),
      ),
      GoRoute(
        path: '/settings/accounts',
        builder: (context, state) => const Scaffold(body: Text('账户管理页')),
      ),
      // 基金（钱袋子）的页：资产页的老地址 `?tab=funds` 转到这里。
      GoRoute(path: '/funds', builder: (context, state) => const FundsPage()),
    ],
  );
  addTearDown(router.dispose);
  await tester.pumpWidget(
    UncontrolledProviderScope(
      container: container,
      child: MaterialApp.router(
        theme: buildTheme(Brightness.light),
        routerConfig: router,
      ),
    ),
  );
  await settle(tester);
}

/// 推几帧等请求落地、弹层滑上来。骨架屏和按钮里的圈圈是永动动画，不能 pumpAndSettle。
Future<void> settle(WidgetTester tester, {int frames = 8}) async {
  for (var i = 0; i < frames; i++) {
    await tester.pump(const Duration(milliseconds: 100));
  }
}

/// 一行摘要写着什么，例如「付款账户 工行卡」。
String rowText(WidgetTester tester, String key) => [
  for (final t in tester.widgetList<Text>(
    find.descendant(of: find.byKey(ValueKey(key)), matching: find.byType(Text)),
  ))
    t.data ?? '',
].join(' ');

/// 「同时记一笔」底下那一行；[key] = account / fund / category。
String recordRow(WidgetTester tester, String key) => rowText(tester, 'record-$key');

/// 理财表单换品类：品类收着就先点开那一行；选完它自己收回去。
Future<void> pickKind(WidgetTester tester, String kind) async {
  final chip = find.byKey(ValueKey('holding-kind-$kind'));
  if (chip.evaluate().isEmpty) await tapVisible(tester, find.byKey(const ValueKey('holding-kind')));
  await tapVisible(tester, chip);
}

/// 点开「同时记一笔」的一行，再点里面的一项。
Future<void> pickRecord(WidgetTester tester, String key, String id) async {
  final chip = find.byKey(ValueKey('$key-$id'));
  if (chip.evaluate().isEmpty) await tapVisible(tester, find.byKey(ValueKey('record-$key')));
  await tapVisible(tester, chip);
}

/// 物品 tab 右上角「更多」里的「智能导入」。
Future<void> openItemsImport(WidgetTester tester) async {
  await tester.tap(find.byKey(const ValueKey('assets-menu')));
  await settle(tester);
  await tester.tap(find.byKey(const ValueKey('items-ai-import')));
  await settle(tester);
}

/// 滚到能看见再点。
Future<void> tapVisible(WidgetTester tester, Finder finder) async {
  await tester.ensureVisible(finder);
  await tester.pump();
  await tester.tap(finder);
  await settle(tester);
}
