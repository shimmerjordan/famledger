import 'package:famledger/capture/sightings.dart';
import 'package:flutter_test/flutter_test.dart';

/// 依次来几条，每条记成第几笔（从 1 数）。
class _Phone {
  final List<Sighting> seen = [];
  final List<List<String>> apart = [];
  bool isQuiet = false;
  int _payments = 0;

  int hear(
    String said, {
    int sec = 0,
    String key = 'k1',
    int? cents = 1600,
    bool summary = false,
    bool fresh = false,
    bool ownTime = false,
    String app = 'com.tencent.mm',
  }) {
    final r = recognize(
      Sighting.of(
        captureId: '${_payments + 1}',
        app: app,
        at: DateTime(2026, 9, 12, 12, 30).add(Duration(seconds: sec)),
        said: said,
        key: key,
        amountCents: cents,
        isSummary: summary,
        isFresh: fresh,
        isOwnTime: ownTime,
      ),
      seen,
    );
    apart.add(r.apartFrom);
    isQuiet = r.isQuiet;
    if (r.same != null) return int.parse(r.same!.captureId);
    return ++_payments;
  }
}

void main() {
  const paid = '微信 微信支付: 已支付¥16.00';
  const again = '微信 [2条]微信支付: 已支付¥16.00';

  test('系统把还挂着的同一条又给了一遍：隔多久都不再记，提都不用提', () {
    final p = _Phone();
    expect(p.hear(paid), 1);
    p.hear('别的一条', key: 'k9', sec: 5, cents: 100);
    final r = recognize(
      Sighting.of(captureId: 'x', app: 'com.tencent.mm', at: DateTime(2026, 9, 12, 12, 30), said: paid, key: 'k1', amountCents: 1600),
      p.seen,
    );
    expect((r.same?.captureId, r.isQuiet), ('1', true));
  });

  test('没读的短信换了个编号又弹出来，前面的「[3条]」也没了：短信自己的时间没变，还是那一条', () {
    const sms = '95588 【工商银行】您尾号6666的储蓄卡支出35.00元，商户：老王面馆';
    final p = _Phone();
    expect(p.hear(sms.replaceFirst('【', '[3条]【'), app: 'com.android.mms', cents: 3500), 1);
    expect(p.hear(sms, app: 'com.android.mms', key: 'k2', cents: 3500, fresh: true), 1);
    expect(p.isQuiet, isTrue);
  });

  test('短信写着自己的时间，刷新了也不变：时间变了，一字不差也是又来了一条', () {
    const sms = '95588 【工商银行】您尾号6666的储蓄卡支出2.00元';
    final p = _Phone();
    int hear(int sec) => p.hear(sms, app: 'com.android.mms', sec: sec, cents: 200, ownTime: true);
    expect([hear(0), hear(0), hear(120), hear(120)], [1, 1, 2, 2]);
    expect(p.apart[2], ['1']);
  });

  test('余额也一样的，是同一次付款说了两遍：付过钱，余额一定变。余额是 0 的说不准，钱放在别处、用多少转多少', () {
    int count(String left, {String word = '余额'}) {
      final p = _Phone();
      final said = '95588 【工商银行】您尾号6666的储蓄卡支出2.00元，$word$left元';
      p.hear(said, app: 'com.android.mms', cents: 200, ownTime: true);
      return p.hear(said, app: 'com.android.mms', key: 'k2', sec: 300, cents: 200, ownTime: true, fresh: true);
    }

    expect([count('984.00'), count('0.50'), count('0.00')], [1, 1, 2]);
    expect(count('984.00', word: '结余'), 1, reason: '有的银行这么写');
  });

  test('应用自己刷新了一下：没收走、同一句话，还是那一条；收走以后又弹的，是又付了一次', () {
    final p = _Phone();
    expect([p.hear(paid), p.hear(paid, sec: 240), p.hear(paid, sec: 480)], [1, 1, 1], reason: '一直挂着，刷新了两回');
    expect(p.isQuiet, isTrue);
    expect(p.hear(paid, sec: 540, fresh: true), 2);
    expect(p.apart.last, ['1']);
  });

  test('没看的叠成「[2条]」：又付了一次，告诉服务端别并成一笔', () {
    final p = _Phone();
    expect([p.hear(paid), p.hear(again, sec: 40)], [1, 2]);
    expect(p.apart, [<String>[], ['1']]);
    expect(apartFrom('1', p.seen), ['2'], reason: '先付的那条要是后送到，也得说');
  });

  test('支付宝每条各有各的编号：两分钟里各付一次，是两次；前后脚弹两条一样的，是一次', () {
    final p = _Phone();
    const said = '交易提醒 你有一笔2.00元的支出';
    int alipay(String key, int sec) => p.hear(said, key: key, sec: sec, cents: 200, app: 'com.eg.android.AlipayGphone');
    expect([alipay('a', 0), alipay('b', 4)], [1, 1]);
    expect(p.isQuiet, isFalse, reason: '是另弹的一条，「最近捕获」里留个底');
    expect(alipay('c', 100), 2);
    expect(p.apart.last, ['1']);
  });

  test('写着几点付的，隔了半天又来一遍：还是那一次；十分钟以内的说不准，同一分钟里可以付两次', () {
    int sms(_Phone p, String key, int sec, [String at = '12月25日10:01']) =>
        p.hear('【工商银行】您尾号1234卡$at支出2元', key: key, sec: sec, cents: 200, app: 'com.android.mms');
    for (final at in ['12月25日10:01', '2026-12-25 10:01:05', '12月25日10时1分']) {
      final p = _Phone();
      expect([sms(p, 'a', 0, at), sms(p, 'b', 1800, at), sms(p, 'c', 90000, at)], [1, 1, 1], reason: at);
    }
    final p = _Phone();
    expect([sms(p, 'a', 0), sms(p, 'b', 60)], [1, 2]);
    expect(p.apart.last, ['1']);
    // 只写了日子、只写了几点的，下一回可以一字不差。
    for (final at in ['12月25日', '10:01']) {
      final p = _Phone();
      expect([sms(p, 'a', 0, at), sms(p, 'b', 1800, at)], [1, 2], reason: at);
    }
  });

  group('微信单独弹一条、折叠的那条里又写一遍', () {
    test('算一次，不管谁先到', () {
      for (final first in [true, false]) {
        final p = _Phone();
        expect([p.hear(paid, summary: first, key: first ? 's' : 'k1'), p.hear(paid, sec: 30, summary: !first, key: first ? 'k1' : 's')], [1, 1]);
      }
    });

    test('付了两次：折叠的那条跟着写了两遍，各配各的', () {
      final p = _Phone();
      final got = [
        p.hear(paid), p.hear(paid, summary: true, key: 's', sec: 1),
        p.hear(again, sec: 40), p.hear(again, summary: true, key: 's', sec: 41), //
      ];
      expect(got, [1, 1, 2, 2]);
    });

    test('谁先到、两条是不是写着同一刻，都各配各的', () {
      for (final (first, second, gap) in [
        for (final a in [true, false])
          for (final b in [true, false])
            for (final gap in [0, 1]) (a, b, gap),
      ]) {
        final p = _Phone();
        int hear(String said, int sec, bool summary) => p.hear(said, sec: sec, summary: summary, key: summary ? 's' : 'k1');
        final got = [hear(paid, 0, first), hear(paid, gap, !first), hear(again, 40, second), hear(again, 40 + gap, !second)];
        expect(got, [1, 1, 2, 2], reason: '头一笔折叠的先到=$first，第二笔=$second，隔 $gap 秒');
      }
    });

    test('数目不一样的，不是一对', () {
      final p = _Phone();
      expect([p.hear(paid), p.hear('微信 微信支付: 已支付¥25.00', summary: true, key: 's', sec: 5, cents: 2500)], [1, 2]);
    });

    test('配过对的那条折叠通知，重新接上时又给了一遍：认得', () {
      final p = _Phone();
      p.hear(paid);
      p.hear(paid, summary: true, key: 's', sec: 1);
      expect(p.hear(paid, summary: true, key: 's', sec: 1), 1);
    });
  });

  test('粘贴、分享进来的没有编号：十分钟内同一段算同一条，过了就是新的，也不说「别并成一笔」', () {
    final p = _Phone();
    int paste(int sec) => p.hear(paid, key: '', sec: sec, app: 'ios.clipboard');
    expect([paste(0), paste(180), paste(180 + 660)], [1, 1, 2]);
    expect(p.apart.last, isEmpty);
  });

  test('撤销以后：同一段再贴一次可以重记；通知再弹还是那一条，不重记', () {
    for (final (key, want) in [('', 2), ('k1', 1)]) {
      final p = _Phone();
      p.hear(paid, key: key);
      for (var i = 0; i < p.seen.length; i++) {
        p.seen[i] = p.seen[i].copyWith(isUndone: true);
      }
      expect(p.hear(paid, key: key, sec: 60), want, reason: key);
    }
  });

  test('过了两天的丢掉，最多留 400 条；手机时钟往后跳过一下，也不会从此谁都不认得', () {
    final p = _Phone();
    p.hear('时钟乱跳时来的', key: 'x', sec: 400 * 86400);
    p.hear(paid);
    expect(p.seen, hasLength(1));
    expect(p.hear(paid), 2, reason: '还是第二条那笔');
    for (var i = 0; i < 500; i++) {
      p.hear('第 $i 条', key: 'n$i', sec: i);
    }
    expect(p.seen, hasLength(kMaxSightings));
    p.hear('三天后', key: 'y', sec: 3 * 86400);
    expect(p.seen, hasLength(1));
  });

  test('哈希稳定、分得清应用和文字，网页里算出来也一样', () {
    // 两个取值由独立的 FNV-1a 32 实现算出。变了，手机上存着的就全认不出来；
    // 中间值超过 2^53 的写法，dart2js 编出来会和这里不同。
    expect(captureHash('', ''), 'f90c4a3b05f3b432');
    expect(captureHash('com.a', '文本'), 'de0320085f7b7b5f');
    expect({for (var i = 0; i < 500; i++) captureHash('pkg', '文本 $i')}, hasLength(500));
  });

  test('存盘再读回来一样；坏的跳过', () {
    final s = Sighting.of(
      captureId: 'c', app: 'a', at: DateTime(2026, 9, 12), said: paid, key: 'k', type: 'income', amountCents: 5, isSummary: true,
    ).copyWith(isPaired: true, isUndone: true);
    expect(Sighting.fromJson(s.toJson())!.toJson(), s.toJson());
    expect([Sighting.fromJson('x'), Sighting.fromJson({'at': 1})], [null, null]);
  });
}
