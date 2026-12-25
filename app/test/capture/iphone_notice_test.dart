import 'package:famledger/capture/iphone_notice.dart';
import 'package:famledger/capture/parser.dart';
import 'package:famledger/capture/source_profiles.dart';
import 'package:flutter_test/flutter_test.dart';

RawNotification _notice({String app = '', String title = '', String body = ''}) =>
    iphoneNotice(id: 'n', at: DateTime(2026, 12, 25, 12, 30), app: app, title: title, body: body);

void main() {
  test('应用名认成安卓那边的包名；名单外的银行就用名字，不认得的照原样', () {
    const cases = {
      '微信': 'com.tencent.mm',
      ' WeChat ': 'com.tencent.mm',
      '支付宝': 'com.eg.android.AlipayGphone',
      '云闪付': 'com.unionpay',
      '信息': 'com.android.mms',
      'Messages': 'com.android.mms',
      '招商银行': 'cmb.pb',
      '掌上生活': 'cmb.pb',
      '中国工商银行': 'com.icbc',
      '中国农业银行': 'com.android.bankabc',
      '平安口袋银行': 'com.pingan.paces.ccms',
      '平安银行': 'com.pingan.paces.ccms',
      '光大银行': '光大银行',
      '动卡空间': '中信银行',
      '美团': '美团',
    };
    cases.forEach((app, want) => expect(_notice(app: app, body: '支出5元').packageName, want, reason: app));
  });

  test('读不到应用名，看话是怎么说的', () {
    const cases = [
      ('', '已支付¥16.00', 'com.tencent.mm'),
      ('', '[2条]已支付¥16.00', 'com.tencent.mm'),
      ('微信支付', '收款到账 5 元', 'com.tencent.mm'),
      ('交易提醒', '你有一笔12.50元的支出', 'com.eg.android.AlipayGphone'),
      ('', '你有一笔12.50元的支出，点击查看', 'com.eg.android.AlipayGphone'),
      ('95555', '【招商银行】您尾号8888的卡支付35.00元，商户：财付通-微信支付', 'com.android.mms'),
      ('', '您尾号1234卡支出20元，余额5元。【工商银行】', 'com.android.mms'),
      ('招商银行', '您账户8888支出35.00元', 'cmb.pb'),
      ('', '您在光大银行的账户支出35.00元', kIphoneSource),
      ('', '你支付了 5 元', kIphoneSource),
    ];
    for (final (title, body, want) in cases) {
      expect(_notice(title: title, body: body).packageName, want, reason: '$title|$body');
    }
  });

  test('三样拼成一段送来的，拆得开；短信换了行，头一行还是正文', () {
    final wechat = _notice(body: '微信\n微信支付\n已支付¥16.00');
    expect([wechat.packageName, wechat.title, wechat.text], ['com.tencent.mm', '微信支付', '已支付¥16.00']);
    final alipay = _notice(body: '支付宝\n\n交易提醒\n你有一笔12.50元的支出\n点击查看');
    expect([alipay.packageName, alipay.title, alipay.text], ['com.eg.android.AlipayGphone', '交易提醒', '你有一笔12.50元的支出\n点击查看']);
    final sms = _notice(app: '信息', body: '【招商银行】您尾号8888的卡\n支付35.00元');
    expect([sms.title, sms.text], ['', '【招商银行】您尾号8888的卡\n支付35.00元']);
    final bank = _notice(body: '您尾号8888的工商银行卡支出35.00元\n余额 100 元');
    expect(bank.text, startsWith('您尾号8888的工商银行卡支出35.00元'), reason: '头一行提到了银行，可不是应用名');
  });

  test('微信没读到标题：正文是付款那句原话的才补，聊天不补', () {
    expect(_notice(app: '微信', body: '已支付¥16.00').title, '微信支付');
    expect(_notice(app: '微信', body: '已支付定金，尾款 200 元下周给').title, '');
    expect(_notice(app: '微信', title: '张三', body: '已支付¥16.00').title, '张三');
  });

  test('来源的名字：是哪家银行就说哪家；存的就是名字的照原样', () {
    const cases = {
      'cmb.pb': '招商银行',
      '光大银行': '光大银行',
      'com.tencent.mm': '微信',
      'com.android.mms': '银行短信',
      'com.example.unknown': '通知',
      '': '通知',
    };
    cases.forEach((source, want) => expect(SourceProfile.displayNameOfSource(source), want, reason: source));
    expect(SourceProfile.forPackage('光大银行').channel, 'bank_app');
  });
}
