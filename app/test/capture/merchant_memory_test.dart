import 'dart:convert';
import 'dart:io';

import 'package:famledger/capture/merchant_memory.dart';
import 'package:flutter_test/flutter_test.dart';

/// 商户记忆：键怎么算（和服务端的黄金样本逐条一致）、怎么查、怎么联想、「常记」给谁。
const String _goldenPath = '../server/test/fixtures/merchant_golden.json';

MerchantHabit habit(
  String label, {
  String type = 'expense',
  String? categoryId = 'c1',
  String? fundId,
  String? accountId,
  int count = 3,
  bool stable = true,
}) => MerchantHabit(
  key: merchantKeyOf(label),
  label: label,
  type: type,
  categoryId: categoryId,
  fundId: fundId,
  accountId: accountId,
  count: count,
  stable: stable,
);

List<String> labels(List<MerchantHabit> items) => [for (final h in items) h.label];

void main() {
  test('商户名归一化和服务端的黄金样本逐条一致', () {
    final golden = jsonDecode(File(_goldenPath).readAsStringSync()) as Map<String, dynamic>;
    final cases = (golden['cases'] as List).cast<Map<String, dynamic>>();
    expect(cases.length, greaterThanOrEqualTo(20));
    for (final c in cases) {
      final name = merchantNameOf(c['raw'] as String);
      expect(
        (key: name?.key, label: name?.label, shop: !isNoticeLabel(c['raw'] as String)),
        (key: c['key'] as String?, label: c['label'] as String?, shop: c['shop'] as bool),
        reason: jsonEncode(c['raw']),
      );
    }
    expect(merchantNameOf(null), isNull);
  });

  test('店名给人看时不带支付渠道的前缀；公司全名、单号这些原样', () {
    for (final (raw, shown) in [
      ('财付通-巷口面馆', '巷口面馆'),
      ('支付宝-淘宝', '淘宝'),
      ('财付通-微信支付-滴滴出行', '滴滴出行'),
      ('支付宝 · 12306', '12306'),
      ('支付宝（中国）网络技术有限公司', '支付宝（中国）网络技术有限公司'),
      ('财付通', '财付通'),
      ('财付通-', '财付通-'),
      ('7-11 便利店', '7-11 便利店'),
      (' 美团 ', '美团'),
      (null, ''),
    ]) {
      expect(shopLabel(raw), shown, reason: '$raw');
    }
  });

  group('find', () {
    final memory = MerchantMemory([
      habit('全家便利店', categoryId: 'food'),
      habit('全家便利店', type: 'income', categoryId: 'refund'),
    ]);

    test('带着支付渠道前缀、括号和单号的也认得出是同一家', () {
      expect(memory.find('expense', '财付通-全家便利店')?.categoryId, 'food');
      expect(memory.find('expense', '微信支付（全家便利店）')?.categoryId, 'food');
      expect(memory.find('expense', '全家便利店 202612051234')?.categoryId, 'food');
    });

    test('收和支各记各的；没记过的、空的都查不到', () {
      expect(memory.find('income', '全家便利店')?.categoryId, 'refund');
      expect(memory.find('expense', '罗森'), isNull);
      expect(memory.find('expense', ''), isNull);
      expect(memory.find('expense', null), isNull);
      expect(MerchantMemory.empty.find('expense', '全家便利店'), isNull);
    });
  });

  group('suggest', () {
    final memory = MerchantMemory([
      habit('北京烤鸭店'),
      habit('京东'),
      habit('京东到家'),
      habit('东京拉面', type: 'income'),
      habit("McDonald's"),
    ]);

    test('开头对得上的在前，中间含着的在后；只给同一个方向的', () {
      expect(labels(memory.suggest('expense', '京')), ['京东', '京东到家', '北京烤鸭店']);
      expect(labels(memory.suggest('income', '京')), ['东京拉面']);
    });

    test('已经敲全的那家不再给；大小写、标点、全角不影响', () {
      expect(labels(memory.suggest('expense', '京东')), ['京东到家']);
      expect(labels(memory.suggest('expense', 'ＭＣＤ')), ["McDonald's"]);
      expect(labels(memory.suggest('expense', "mcdonald'")), ["McDonald's"]);
    });

    test('没敲字、只敲了标点就不给；数量封顶', () {
      expect(memory.suggest('expense', ''), isEmpty);
      expect(memory.suggest('expense', ' 。'), isEmpty);
      expect(memory.suggest('expense', '京', limit: 1), hasLength(1));
    });
  });

  group('frequent', () {
    test('次数多的在前，次数一样按最近用过；只记过一次的不算常记', () {
      final memory = MerchantMemory([
        habit('星巴克', count: 3),
        habit('全家', count: 9),
        habit('瑞幸', count: 3),
        habit('只去过一次', count: 1),
        habit('工资', type: 'income', count: 12),
      ]);
      expect(labels(memory.frequent('expense')), ['全家', '星巴克', '瑞幸']);
      expect(labels(memory.frequent('income')), ['工资']);
      expect(memory.frequent('expense', limit: 1), hasLength(1));
    });
  });

  test('指纹：去处变了就变，内容一样就一样，空的是空串', () {
    MerchantMemory of(String? category) => MerchantMemory([habit('全家', categoryId: category)]);
    expect(of('a').fingerprint, of('a').fingerprint);
    expect(of('a').fingerprint, isNot(of('b').fingerprint));
    expect(MerchantMemory.empty.fingerprint, '');
  });

  test('fromJson：缺字段有兜底，形状不对的当没有', () {
    final memory = MerchantMemory.fromJson({
      'items': [
        {
          'key': '全家', 'label': '全家', 'type': 'expense', 'categoryId': 'c1', 'fundId': null,
          'accountId': 'a1', 'amountCents': 1200, 'currency': 'CNY', 'count': 4, 'stable': true, 'lastOn': '2026-12-01',
        },
        {'key': '罗森', 'label': '罗森'},
        'garbage',
      ],
    });
    expect(memory.items, hasLength(2));
    expect(memory.items.first.amountCents, 1200);
    expect(memory.items.first.lastOn, '2026-12-01');
    expect(memory.items.last.stable, isFalse);
    expect(memory.items.last.amountCents, isNull);
    expect(MerchantMemory.fromJson(const {}).isEmpty, isTrue);
    expect(MerchantMemory.fromJson(const {'items': 'x'}).isEmpty, isTrue);
  });
}
