import 'package:famledger/data/models/market_guess.dart';
import 'package:famledger/data/models/models.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  void check(String kind, Map<String, String?> cases) {
    cases.forEach((code, market) {
      expect(guessMarket(kind, code), market, reason: '$kind「$code」');
    });
  }

  test('股票：按代码开头认沪、深、北，港股美股没有行情源', () {
    check(Holding.kindStock, {
      '600036': 'sh',
      '688981': 'sh',
      '900901': 'sh',
      '510300': 'sh', // 场内 ETF 也有人记成股票
      '113050': 'sh', // 沪市可转债
      '000001': 'sz',
      '002594': 'sz',
      '300750': 'sz',
      '159915': 'sz',
      '123107': 'sz', // 深市可转债
      '430047': 'bj',
      '835185': 'bj',
      '920002': 'bj',
      '00700': 'other',
      'AAPL': 'other',
      'brk.b': 'other',
      ' 600036 ': 'sh',
    });
  });

  test('基金：只有几乎全在场内买卖的号段算场内，其余六位数按场外', () {
    check(Holding.kindFund, {
      '005827': 'fund',
      '110022': 'fund',
      '161725': 'fund', // LOF，场内场外都能买
      '519674': 'fund', // 银河创新成长，场外买得多
      '560001': 'fund', // 益民的场外基金
      '582003': 'fund', // 东吴的场外基金
      '510300': 'sh',
      '588000': 'sh',
      '560050': 'sh',
      '562500': 'sh',
      '508056': 'sh', // 公募 REITs
      '159915': 'sz',
    });
  });

  test('没打完、认不出：给 null，由界面决定先不下结论', () {
    check(Holding.kindFund, {'': null, '0058': null, '51030': null, '5103001': null});
    check(Holding.kindStock, {'': null, '6000': null, '6000361': null, '700000': null});
  });

  test('没有代码的品类：不认', () {
    check(Holding.kindFixed, {'600036': null});
    check(Holding.kindGold, {'600036': null});
  });
}
