import 'package:famledger/data/models/models.dart';
import 'package:famledger/ui/add_tx/transfer_sides.dart';
import 'package:flutter_test/flutter_test.dart';

const String expense = Transaction.typeExpense;
const String income = Transaction.typeIncome;
const String transfer = Transaction.typeTransfer;

void main() {
  test('换收支类型，账户跟着钱的方向挪', () {
    expect(accountsFor(transfer, was: expense, from: 'a'), (from: 'a', to: null), reason: '花出去的那个账户，是转出的那头');
    expect(accountsFor(transfer, was: income, from: 'a'), (from: null, to: 'a'), reason: '收到钱的那个账户，是转入的那头');
    expect(accountsFor(expense, was: transfer, from: 'a', to: 'b'), (from: 'a', to: null));
    expect(accountsFor(income, was: transfer, from: 'a', to: 'b'), (from: 'b', to: null));
    expect(accountsFor(income, was: transfer, from: 'a'), (from: 'a', to: null), reason: '只有一头的就留着那头');
    expect(accountsFor(income, was: expense, from: 'a'), (from: 'a', to: null), reason: '收支之间换，账户不动');
    expect(accountsFor(transfer, was: transfer, from: 'a', to: 'b'), (from: 'a', to: 'b'));
  });

  test('转账要成对', () {
    expect(transferProblem(accountId: 'a', toAccountId: 'b'), isNull);
    expect(transferProblem(fundId: 'f', toFundId: 'g'), isNull);
    expect(transferProblem(accountId: 'a', toAccountId: 'b', fundId: 'f', toFundId: 'g'), isNull);
    expect(transferProblem(), contains('至少要填一对'));
    expect(transferProblem(accountId: 'a'), startsWith('账户只填了一边'));
    expect(transferProblem(toAccountId: 'a', fundId: 'f', toFundId: 'g'), startsWith('账户只填了一边'));
    expect(transferProblem(accountId: 'a', toAccountId: 'b', fundId: 'f'), startsWith('板块只填了一边'));
    expect(transferProblem(accountId: 'a', toAccountId: 'a'), '转出和转入不能是同一个账户');
    expect(transferProblem(fundId: 'f', toFundId: 'f'), '转出和转入不能是同一个板块');
  });
}
