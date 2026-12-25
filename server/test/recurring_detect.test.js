'use strict';

// 周期账单里不碰库的那部分（lib/recurring_detect.js）：日期往前推、两笔是不是同一笔账、从流水里认出每月固定的收支。
// 钉死：1/31 的账 2 月落在 28 日、3 月还是 31 日；写了商户却对不上就不是同一笔；常去的店里碰巧同价的不算固定；
// 已经有规则的、忽略过的、债务往来、板块每月进账，都不再建议。

const test = require('node:test');
const assert = require('node:assert/strict');

const { firstOnOrAfter, nextAfter, sameBill, keysOfRule, detectRecurring } = require('../src/lib/recurring_detect');

const TODAY = '2026-12-23';

let n = 0;
function tx(day, amount, o = {}) {
  return {
    id: `t${n++}`, type: 'expense', amount_cents: amount, currency: 'CNY', to_currency: null, occurred_at: `${day}T10:00:00+08:00`,
    account_id: '招行', to_account_id: null, fund_id: '家用', to_fund_id: null, category_id: null, member_id: 'm1',
    merchant: '', note: '', source: 'manual', ...o,
  };
}
/** 每个日子一笔；金额给一个数就都一样，给数组就逐笔对上。 */
const bills = (merchant, days, amount, o = {}) =>
  days.map((d, i) => tx(d, Array.isArray(amount) ? amount[i] : amount, { merchant, ...o }));
/** 每月 day 号，从 9 月到 12 月（默认）。 */
const monthly = (day, months = ['09', '10', '11', '12']) => months.map((m) => `2026-${m}-${String(day).padStart(2, '0')}`);
const detect = (txs, opts = {}) => detectRecurring(txs, { today: TODAY, ...opts });
const names = (txs, opts) => detect(txs, opts).map((x) => x.name);

test('日期：每次从锚点重新算，月末不漂；闰年、按周按季、锚点在将来都对', () => {
  const next = (anchor, period, day) => nextAfter({ anchor_on: anchor, period }, day);
  assert.equal(next('2026-01-31', 'month', '2026-01-31'), '2026-02-28');
  assert.equal(next('2026-01-31', 'month', '2026-02-28'), '2026-03-31', '不会从 28 号接着往下推');
  assert.equal(next('2023-12-31', 'month', '2024-01-31'), '2024-02-29');
  assert.equal(next('2026-11-30', 'quarter', '2026-11-30'), '2027-02-28');
  assert.equal(next('2024-02-29', 'year', '2024-02-29'), '2025-02-28');
  assert.equal(next('2024-02-29', 'year', '2027-02-28'), '2028-02-29');
  assert.equal(next('2026-12-23', 'week', '2026-12-23'), '2026-12-30');
  assert.equal(firstOnOrAfter('2019-01-15', 'month', '2026-12-15'), '2026-12-15', '当天就算');
  assert.equal(firstOnOrAfter('2027-03-01', 'month', '2026-12-15'), '2027-03-01');
});

test('是不是同一笔：名字对得上才放宽金额；写了商户却对不上，就不是', () => {
  const rule = {
    type: 'expense', currency: 'CNY', amount_cents: 9900, amount_varies: 0, name: '话费', match_key: '中国移动',
    account_id: '招行', category_id: '通讯',
  };
  const same = (o, r = {}) => sameBill({ ...rule, ...r }, tx('2026-12-10', 9900, { merchant: '中国移动', ...o }));

  assert.ok(same({}), '改过名字的规则，还认得原来的商户');
  assert.ok(same({ merchant: '话费' }), '按规则的名字手记的');
  assert.ok(same({ merchant: '微信支付-中国移动通信集团' }), '渠道前缀、全称');
  assert.ok(same({ amount_cents: 10400 }), '涨了几块钱');
  assert.ok(same({ account_id: '支付宝' }), '换了张卡付');
  assert.ok(!same({ amount_cents: 12000 }), '金额差太多');
  assert.ok(!same({ merchant: '中国联通' }), '同价的另一家');
  assert.ok(!same({ type: 'income' }));
  assert.ok(!same({ currency: 'USD' }));

  // 金额不固定的（电费）：放宽到 5 倍，但账户不能冲突。
  const varies = { amount_varies: 1 };
  assert.ok(same({ amount_cents: 26000 }, varies));
  assert.ok(!same({ amount_cents: 200000 }, varies), '在营业厅买的手机');
  assert.ok(!same({ amount_cents: 26000, account_id: '支付宝' }, varies));
  assert.ok(same({ amount_cents: 26000, account_id: null }, varies));

  // 没写商户：金额一分不差，再加类别相同，或者是通知抓来的而账户相同。
  const bare = { merchant: '', category_id: '通讯' };
  assert.ok(same(bare));
  assert.ok(!same({ ...bare, amount_cents: 9901 }));
  assert.ok(!same({ ...bare, account_id: '支付宝' }));
  assert.ok(!same({ ...bare, category_id: '餐饮' }), '手记的，类别是亲手选的');
  assert.ok(same({ ...bare, category_id: '餐饮', source: 'notification' }), '通知抓来的，类别是猜的');
  assert.ok(!same({ ...bare, category_id: null, account_id: null, source: 'notification' }), '什么都对不上');
});

test('是不是同一笔：转账认的是同一对账户，或同一对板块', () => {
  const pay = { type: 'transfer', currency: 'CNY', amount_cents: 450000, amount_varies: 0, name: '还信用卡', match_key: '还信用卡', account_id: '招行', to_account_id: '信用卡' };
  const move = (o) => tx('2026-12-25', 450000, { type: 'transfer', fund_id: null, to_account_id: '信用卡', ...o });
  assert.ok(sameBill(pay, move({})));
  assert.ok(!sameBill(pay, move({ to_account_id: '支付宝' })));
  assert.ok(!sameBill(pay, move({ amount_cents: 320000 })));
  assert.ok(sameBill({ ...pay, amount_varies: 1 }, move({ amount_cents: 320000 })), '每月账单不一样多');

  const save = { ...pay, name: '存旅行', account_id: null, to_account_id: null, fund_id: '家用', to_fund_id: '旅行' };
  const put = (o) => move({ account_id: null, to_account_id: null, fund_id: '家用', to_fund_id: '旅行', ...o });
  assert.ok(sameBill(save, put({})));
  assert.ok(!sameBill(save, put({ to_fund_id: '育儿' })));
  assert.ok(!sameBill(save, put({ account_id: '招行', to_account_id: '支付宝' })), '真动了账户的不是板块之间挪');
});

test('发现：每月一次的认得出来，早几天晚几天也行；建议里带着建规则要用的一切', () => {
  const list = bills('招商银行', ['2026-09-05', '2026-10-07', '2026-11-05', '2026-12-04'], 520000, { category_id: '住房' });
  const [x, ...rest] = detect(list);
  assert.deepEqual(rest, []);
  assert.deepEqual(x, {
    key: 'expense|CNY|招商银行', type: 'expense', name: '招商银行', amountCents: 520000, amountVaries: false, currency: 'CNY',
    accountId: '招行', toAccountId: null, fundId: '家用', toFundId: null, categoryId: '住房', memberId: 'm1',
    period: 'month', day: 5, count: 4, lastOn: '2026-12-04', nextOn: '2027-01-05', transactionId: list[3].id,
  });
  // 这个月的还没出：下一次就在这个月。
  assert.equal(detect(bills('物业', monthly(28, ['09', '10', '11']), 32000))[0].nextOn, '2026-12-28');
  // 月末的账：31 号、30 号、30 号，算同一天。
  assert.equal(detect(bills('房租', ['2026-08-31', '2026-09-30', '2026-10-31', '2026-11-30'], 400000)).length, 1);
});

test('发现：金额浮动的标出来；同名的两份工资各是各的', () => {
  const [power] = detect(bills('国家电网', monthly(18), [14800, 26000, 19000, 21000]));
  assert.deepEqual([power.amountCents, power.amountVaries, power.day], [21000, true, 18]);

  const wages = [
    ...bills('工资', monthly(10), 1860000, { type: 'income', member_id: 'm1' }),
    ...bills('工资', monthly(15), 1280000, { type: 'income', member_id: 'm2' }),
  ];
  assert.deepEqual(
    detect(wages).map((x) => [x.key, x.day, x.memberId]),
    [['income|CNY|工资|1860000', 10, 'm1'], ['income|CNY|工资|1280000', 15, 'm2']],
    '大的在前',
  );
});

test('发现：不规律的一律不提', () => {
  const none = (list, why) => assert.deepEqual(names(list), [], why);
  none(bills('中国移动', monthly(10, ['11', '12']), 9900), '只有两次');
  none(bills('中国移动', monthly(10, ['06', '07', '08', '09', '10']), 9900), '两个多月没出现了');
  none(bills('楼下超市', ['2026-12-01', '2026-12-08', '2026-12-15', '2026-12-22'], 10000), '每周去一次');
  none(bills('加油站', ['2026-08-02', '2026-09-14', '2026-10-05', '2026-11-22', '2026-12-20'], 30000), '日子没个准');
  none(bills('钢琴课', [...monthly(15), ...monthly(15)], 80000), '一天两笔：照着建会漏一笔');
  // 常去的店里碰巧有四笔同价，占不到大头。
  none([
    ...bills('便利店', monthly(6), 1500),
    ...bills('便利店', ['2026-10-01', '2026-10-11', '2026-10-19', '2026-11-02', '2026-11-14', '2026-11-27', '2026-12-13'], [800, 2300, 3100, 4400, 6200, 990, 7700]),
  ]);
  none(monthly(8).map((d) => tx(d, 5000)), '没写商户也没写备注，不知道是什么');
});

test('发现：转账按账户对、板块对认；没写名目就叫「转到…」；债务往来、跨币种不提', () => {
  const pay = monthly(20).map((d, i) => tx(d, 450000 + i * 60000, { type: 'transfer', to_account_id: '信用卡', fund_id: null }));
  const [card] = detect(pay, { transferName: (x) => `转到${x.to_account_id}` });
  assert.deepEqual([card.name, card.toAccountId, card.amountVaries], ['转到信用卡', '信用卡', true]);

  const save = monthly(12).map((d) => tx(d, 200000, { type: 'transfer', note: '每月存旅行', account_id: null, to_fund_id: '旅行' }));
  assert.deepEqual(names(save), ['每月存旅行']);

  assert.deepEqual(names(pay, { debtAccounts: new Set(['信用卡']) }), []);
  assert.deepEqual(names(pay.map((x) => ({ ...x, to_currency: 'USD' }))), []);
});

test('已经有着落的不再提：有规则（停用的也算）、算过某一期、忽略过、是板块的每月进账', () => {
  const rent = bills('房东', monthly(1), 400000);
  const rule = { type: 'expense', currency: 'CNY', amount_cents: 400000, amount_varies: 0, name: '房租', match_key: '房东', account_id: '招行', enabled: 0 };
  assert.deepEqual(names(rent), ['房东']);
  assert.deepEqual(names(rent, { rules: [rule] }), []);
  assert.deepEqual(names(rent, { taken: new Set([rent[0].id]) }), []);
  assert.deepEqual(names(rent, { ignored: new Set(['expense|CNY|房东']) }), []);
  assert.ok(keysOfRule(rule).includes('expense|CNY|房东'), '删规则记下的，就是建议用的那个键');

  // 金额浮动的，规则建的时候没勾「金额不固定」也认得。
  const power = bills('国家电网', monthly(18), [14800, 26000, 19000, 21000]);
  assert.deepEqual(names(power, { rules: [{ ...rule, name: '电费', match_key: '国家电网', amount_cents: 14800 }] }), []);

  const wages = [
    ...bills('工资', monthly(10), 1860000, { type: 'income' }),
    ...bills('工资', monthly(15), 1280000, { type: 'income' }),
  ];
  const amounts = (opts) => detect(wages, opts).map((x) => x.amountCents);
  assert.deepEqual(amounts({ ignored: new Set(['income|CNY|工资|1850000']) }), [1280000], '涨了一点也还是忽略过的那份');
  assert.deepEqual(amounts({ incomes: [{ accountId: '招行', amountCents: 1280000 }] }), [1860000]);
  assert.deepEqual(amounts({ incomes: [{ accountId: '别的卡', amountCents: 1280000 }] }), [1860000, 1280000]);
});

test('太多时只留最大的 12 条；将来的日子不算', () => {
  const many = Array.from({ length: 20 }, (_, i) => bills(`店${String.fromCharCode(0x4e00 + i)}`, monthly(3), 1000 * (i + 1))).flat();
  const out = detect(many);
  assert.equal(out.length, 12);
  assert.deepEqual([out[0].amountCents, out[11].amountCents], [20000, 9000]);
  assert.deepEqual(names(bills('预记的', ['2026-11-28', '2026-12-28', '2027-01-28'], 9900)), []);
});
