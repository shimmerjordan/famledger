import 'package:famledger/data/models/models.dart';
import 'package:famledger/ui/transactions/tx_learning.dart';
import 'package:flutter_test/flutter_test.dart';

Transaction _tx({String type = Transaction.typeExpense, String? merchant, String? note, String? memberId}) => Transaction(
  id: 't1',
  clientId: 'c-1',
  type: type,
  amountCents: 3550,
  occurredAt: DateTime(2026, 9, 12, 12, 30),
  merchant: merchant,
  note: note,
  memberId: memberId,
);

void main() {
  test('只带改过的那一项；特征和自动记账喂给模型的同口径', () {
    final samples = learnSamplesOf([_tx(merchant: '巷口面馆', note: '和同事', memberId: 'm1')], categoryId: 'c2');
    expect(samples, hasLength(1));
    final sample = samples.single;
    expect(sample['text'], '巷口面馆', reason: '有商户只用商户，备注是给人看的');
    expect(sample['merchant'], '巷口面馆');
    expect(sample['direction'], 'expense');
    expect(sample['amountCents'], 3550);
    expect(sample['hour'], 12);
    expect(sample['weekday'], DateTime(2026, 9, 12).weekday);
    expect(sample['memberId'], 'm1');
    expect(sample['categoryId'], 'c2');
    expect(sample.containsKey('fundId'), isFalse);
  });

  test('没有商户就用备注；两样都没有的、转账的学不到东西，跳过', () {
    final samples = learnSamplesOf([
      _tx(note: '  停车费 '),
      _tx(),
      _tx(merchant: '  ', note: ''),
      _tx(type: Transaction.typeTransfer, merchant: '自己转自己'),
    ], fundId: 'f1');
    expect(samples.map((s) => s['text']), ['停车费']);
    expect(samples.single['fundId'], 'f1');
  });

  test('类别和板块都没改：什么都不教', () {
    expect(learnSamplesOf([_tx(merchant: '巷口面馆')]), isEmpty);
  });

  test('商户名太长：截到服务端收得下的长度，不会整批被退回', () {
    final sample = learnSamplesOf([_tx(merchant: '店' * 180)], categoryId: 'c1').single;
    expect((sample['merchant'] as String).length, 100);
  });
}
