import 'holding.dart';

/// 从代码认市场：600036 就是沪市，省得再挑一次。没打完、认不出给 null。
///
/// 基金场内、场外共用号段，只认几乎只在场内买卖的那几段；519、16 开头两边都能买的按场外算。
String? guessMarket(String kind, String code) {
  final c = code.trim().toUpperCase();
  if (kind == Holding.kindFund) {
    if (_fundSh.hasMatch(c)) return 'sh';
    if (_fundSz.hasMatch(c)) return 'sz';
    return _sixDigits.hasMatch(c) ? 'fund' : null;
  }
  if (kind != Holding.kindStock) return null;
  if (_stockBj.hasMatch(c)) return 'bj';
  if (_stockSh.hasMatch(c)) return 'sh';
  if (_stockSz.hasMatch(c)) return 'sz';
  // 港股 5 位数字、美股带字母：没有行情源。
  return _foreign.hasMatch(c) ? 'other' : null;
}

final RegExp _sixDigits = RegExp(r'^\d{6}$');

// 560001–560006 是益民的场外基金，580/582/583/585 是东吴的，不算场内。
final RegExp _fundSh = RegExp(r'^(51[0-8]\d{3}|508\d{3}|56[1-3]\d{3}|560(?!00)\d{3}|58[89]\d{3})$');
final RegExp _fundSz = RegExp(r'^159\d{3}$');
final RegExp _stockBj = RegExp(r'^([48]\d{5}|92\d{4})$');

// 股票里也记场内 ETF（5 开头）和可转债（11 沪、12 深）。
final RegExp _stockSh = RegExp(r'^(60|68|90|5\d|11)\d{4}$');
final RegExp _stockSz = RegExp(r'^(00|20|30|1[02-9])\d{4}$');
final RegExp _foreign = RegExp(r'^0\d{4}$|[A-Z]');
