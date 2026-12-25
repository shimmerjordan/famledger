import '../../data/models/models.dart';

/// 换收支类型时账户怎么挪：支出的账户是钱出去的那头，收入的是钱进来的那头。
///
/// 换成转账，这个账户留在它那一头，另一头空着等人挑 —— 收入的账户要是当成了转出，钱就走反了；
/// 从转账换回来，留下对得上的那头。
({String? from, String? to}) accountsFor(String type, {required String was, String? from, String? to}) {
  const transfer = Transaction.typeTransfer;
  if (type == was) return (from: from, to: to);
  if (type == transfer) {
    return was == Transaction.typeIncome ? (from: null, to: from) : (from: from, to: null);
  }
  if (was != transfer) return (from: from, to: null);
  return (from: type == Transaction.typeIncome ? to ?? from : from ?? to, to: null);
}

/// 转账要成对：账户两头、板块两头，至少有一对。只填了一头的服务端整笔不收，先在本地说清楚；没问题回 null。
String? transferProblem({String? accountId, String? toAccountId, String? fundId, String? toFundId}) {
  if ((accountId == null) != (toAccountId == null)) return '账户只填了一边：两边都填，或者都留空';
  if ((fundId == null) != (toFundId == null)) return '板块只填了一边：两边都填，或者都留空';
  if (accountId == null && fundId == null) return '转账至少要填一对：账户→账户，或板块→板块';
  if (accountId != null && accountId == toAccountId) return '转出和转入不能是同一个账户';
  if (fundId != null && fundId == toFundId) return '转出和转入不能是同一个板块';
  return null;
}
