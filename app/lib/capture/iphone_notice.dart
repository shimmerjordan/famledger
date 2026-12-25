import 'merchant_memory.dart' show isNoticeLabel;
import 'parser.dart';
import 'source_profiles.dart';

const String _wechat = 'com.tencent.mm';
const String _alipay = 'com.eg.android.AlipayGphone';
const String _unionpay = 'com.unionpay';
const String _sms = 'com.android.mms';

/// iPhone 收到付款通知，快捷指令把它送到服务端（server/src/modules/inbox.js）：几段文字在这里变回一条通知，后面和安卓走同一条管线。
///
/// 快捷指令给得出应用的名字、标题、正文，可不是每个系统版本都读得全，有时只有正文。来源先看名字，没有就看话是怎么说的：
/// 「已支付¥16.00」是微信，「你有一笔 12.50 元的支出」是支付宝，带着「【招商银行】」落款的是短信。存的还是安卓那边的包名：
/// 账户、规则、「几家说的是不是同一笔」都按它认，两种手机记出来的账才一个样。
RawNotification iphoneNotice({
  required String id,
  required DateTime at,
  String app = '',
  String title = '',
  String body = '',
}) {
  // 三样拼成一段送来的：头一行是应用名、第二行是标题的，拆开。别的不拆，短信换个行，头一行就是正文。
  final lines = [for (final line in body.split('\n')) if (line.trim().isNotEmpty) line.trim()];
  if (app.isEmpty && lines.length > 1 && _packageOf(lines.first) != null) app = lines.removeAt(0);
  if (title.isEmpty && lines.length > 1 && isNoticeLabel(lines.first)) title = lines.removeAt(0);
  final text = lines.join('\n');

  final source = _packageOf(app) ?? (app.trim().isEmpty ? _guess(title, text) : app.trim());
  return RawNotification(
    packageName: source,
    // 微信的聊天也走通知，靠「微信支付」认哪条是付款。标题没读到，正文就是付款那句原话的，替它补上。
    title: source == _wechat && title.isEmpty && _wechatPaid.hasMatch(text) ? '微信支付' : title,
    text: text,
    postedAt: at,
    // 送来一次就是弹了一次，没有「刷新」这回事：同一句话隔了一会儿又来，是又付了一次。
    key: id,
    isFresh: true,
  );
}

/// 应用名 → 包名；名单外的银行就用名字。不认得、压根不是个名字的（一句话里提到了银行）回 null。
String? _packageOf(String app) {
  final name = app.trim();
  final exact = _apps[name.toLowerCase()];
  if (exact != null) return exact;
  if (!_bankName.hasMatch(name)) return null;
  for (final MapEntry(key: package, value: label) in kKnownAppLabels.entries) {
    if (label.contains('银行') && name.contains(label)) return package;
  }
  return name;
}

final RegExp _bankName = RegExp(r'^[\u4e00-\u9fa5]{2,6}银行(?:信用卡|手机银行)?$');

const Map<String, String> _apps = {
  '微信': _wechat, 'wechat': _wechat, 'weixin': _wechat, //
  '支付宝': _alipay, 'alipay': _alipay, //
  '云闪付': _unionpay, 'unionpay': _unionpay, //
  '信息': _sms, '短信': _sms, 'messages': _sms, //
  '平安银行': 'com.pingan.paces.ccms', '浦发手机银行': 'cn.com.spdb.mobilebank.per', //
  // 信用卡另有一个应用的
  '掌上生活': 'cmb.pb', '买单吧': 'com.bankcomm.Bankcomm', '浦大喜奔': 'cn.com.spdb.mobilebank.per', //
  '缤纷生活': 'com.chinamworld.bocmbci', '全民生活': 'com.chinamworld.bocmbci.cmbc', //
  '动卡空间': '中信银行', '发现精彩': '广发银行', '阳光惠生活': '光大银行', //
};

final RegExp _wechatPaid = RegExp(r'^(?:\[\d+条\])?\s*已支付\s*[¥￥]');
final RegExp _signed = RegExp(r'^\s*【[^】]+】|【[^】]+】\s*$');

/// 正文里提到的银行不算：「向工商银行尾号1234转账」是钱包说的。
String _guess(String title, String text) {
  if (_signed.hasMatch(text)) return _sms;
  if ('$title $text'.contains('微信支付') || _wechatPaid.hasMatch(text)) return _wechat;
  if (title.contains('支付宝') || title.trim() == '交易提醒' || text.contains('你有一笔')) return _alipay;
  if ('$title $text'.contains('云闪付')) return _unionpay;
  return _packageOf(title) ?? kIphoneSource;
}
