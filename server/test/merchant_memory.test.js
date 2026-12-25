'use strict';

// 商户记忆（lib/merchant_memory.js + GET /transactions/merchants）：「这家店上次归到哪，下次就归到哪」。
// 钉死：亲手定的压过机器猜的；机器猜的要够一致才算数；收起来 / 删掉的不再给；一家人各花各的板块和账户；
// 备注不冒充商户；查询走时间索引。

const test = require('node:test');
const assert = require('node:assert/strict');
const path = require('node:path');
const { DatabaseSync } = require('node:sqlite');

const { household } = require('./fixtures');
const { merchantMemory, MEMORY_TX_SQL } = require('../src/lib/merchant_memory');

const LIVE = {
  categories: new Map([['餐饮', 'expense'], ['购物', 'expense'], ['交通', 'expense'], ['工资', 'income']]),
  funds: new Set(['家用', '旅行']),
  accounts: new Set(['招行', '微信']),
};

let n = 0;
/** 一笔流水：hand = 亲手记的 / 记完改过的，默认是自动记账进来的。day 越大越新。 */
function tx(day, o = {}) {
  const { hand = false, ...rest } = o;
  const at = `2026-09-${String(day).padStart(2, '0')}`;
  return {
    id: `t${n++}`, type: 'expense', amount_cents: 1000 + n, currency: 'CNY', occurred_at: `${at}T12:00:00+08:00`,
    account_id: null, fund_id: null, category_id: null, member_id: 'm1', merchant: '美团', source: 'notification',
    created_at: `${at}T04:00:00Z`, updated_at: hand ? `${at}T05:00:00Z` : `${at}T04:00:00Z`, ...rest,
  };
}
const memory = (rows, opts) => merchantMemory([...rows].sort((a, b) => (a.occurred_at < b.occurred_at ? 1 : -1)), LIVE, opts);

test('亲手定过的压过机器猜的，跟着最新的主意走', () => {
  const rows = [
    tx(1, { category_id: '餐饮' }), tx(2, { category_id: '餐饮' }), tx(3, { category_id: '餐饮' }),
    tx(4, { category_id: '购物', hand: true }),
    tx(5, { category_id: '餐饮' }), tx(6, { category_id: '餐饮' }),
  ];
  const [m] = memory(rows).items;
  assert.deepEqual([m.categoryId, m.count, m.lastOn], ['购物', 6, '2026-09-06']);

  // 比「什么时候改的」：回头改掉一笔更早的，那才是最新的主意。
  rows.push(tx(1, { category_id: '交通', updated_at: '2026-09-20T00:00:00Z' }));
  assert.equal(memory(rows).items[0].categoryId, '交通');
});

test('稳不稳：亲手的看最近 3 次过半；没有亲手的要最近 5 笔里至少 3 笔一致', () => {
  const both = (day, c, f = '家用') => tx(day, { category_id: c, fund_id: f, hand: true });
  assert.equal(memory([both(1, '餐饮')]).items[0].stable, true, '亲手定过一次就算数');
  assert.equal(memory([both(1, '餐饮'), both(2, '购物'), both(3, '餐饮')]).items[0].stable, true);
  assert.equal(memory([both(1, '购物'), both(2, '餐饮'), both(3, '交通')]).items[0].stable, false, '三次三个样');
  assert.equal(memory([both(1, '餐饮', '家用'), both(2, '餐饮', '旅行')]).items[0].stable, false, '板块常换，也不能替人做主');

  const auto = (day, c) => tx(day, { category_id: c, fund_id: '家用' });
  assert.equal(memory([auto(1, '餐饮'), auto(2, '餐饮')]).items[0].stable, false);
  assert.equal(memory([auto(1, '餐饮'), auto(2, '餐饮'), auto(3, '餐饮')]).items[0].stable, true);
  const mixed = memory([auto(1, '餐饮'), auto(2, '购物'), auto(3, '餐饮'), auto(4, '购物'), auto(5, '餐饮')]).items[0];
  assert.deepEqual([mixed.categoryId, mixed.stable], ['餐饮', true]);
});

test('收起来的、收支方向不对的不给，往前找一个还能用的', () => {
  const [m] = memory([
    tx(1, { category_id: '餐饮', fund_id: '家用', account_id: '招行', hand: true }),
    tx(2, { category_id: '早就删了', fund_id: '归档的', account_id: '注销的', hand: true }),
    tx(3, { category_id: '工资', hand: true }),
  ]).items;
  assert.deepEqual([m.categoryId, m.fundId, m.accountId], ['餐饮', '家用', '招行']);
  const [none] = memory([tx(1, { category_id: '早就删了' })]).items;
  assert.deepEqual([none.categoryId, none.fundId, none.stable], [null, null, false], '一个能用的都没有就空着');
});

test('同一家店一家人各花各的：板块、账户先看自己的，类别全家共用', () => {
  const rows = [
    tx(1, { member_id: 'm1', category_id: '餐饮', fund_id: '旅行', account_id: '微信', hand: true }),
    tx(2, { member_id: 'm2', category_id: '购物', fund_id: '家用', account_id: '招行', hand: true }),
  ];
  const of = (memberId) => { const [m] = memory(rows, { memberId }).items; return [m.categoryId, m.fundId, m.accountId]; };
  assert.deepEqual(of('m1'), ['购物', '旅行', '微信']);
  assert.deepEqual(of('m2'), ['购物', '家用', '招行']);
  assert.deepEqual(of('m3'), ['购物', '家用', '招行'], '没来过这家店的人，用全家最近的');
});

test('归成一家：渠道前缀、门店号、全角、空白都抹平；支出和收入分开；没写商户的不算', () => {
  const m = memory([
    tx(1, { merchant: '财付通-美团', category_id: '餐饮' }),
    tx(2, { merchant: '美团 2026091511', category_id: '餐饮' }),
    tx(3, { merchant: '美　团', category_id: '餐饮' }),
    tx(4, { type: 'income', category_id: '工资' }),
    tx(5, { merchant: '', note: '午饭', category_id: '餐饮' }),
  ]);
  assert.deepEqual(m.items.map((x) => [x.type, x.key, x.count]), [['income', '美团', 1], ['expense', '美团', 3]]);
  assert.equal(m.find('expense', '微信支付-美团').count, 3);
  assert.equal(m.find('expense', '饿了么'), null);
  assert.equal(m.find('expense', ''), null);
});

test('金额：近几次一分不差才给（话费、订阅）；只有一次、对不上、币种不同都空着', () => {
  const amount = (...cents) => memory(cents.map((c, i) => tx(i + 1, { amount_cents: c }))).items[0].amountCents;
  assert.equal(amount(9900), null);
  assert.equal(amount(9900, 9900), 9900);
  assert.equal(amount(8800, 9900, 9900, 9900), 9900, '涨过价：看最近 3 次');
  assert.equal(amount(9900, 9900, 8800), null);
  assert.equal(memory([tx(1, { amount_cents: 500 }), tx(2, { amount_cents: 500, currency: 'USD' })]).items[0].amountCents, null);
});

test('GET /transactions/merchants：最近去过的在前；待确认的、转账、删掉的不算；查询走时间索引', async (t) => {
  const h = await household(t);
  const food = h.categories.find((c) => c.name === '餐饮').id;
  const at = (daysAgo) => new Date(Date.now() - daysAgo * 86400e3).toISOString();
  const spend = (merchant, daysAgo, extra = {}) =>
    h.tx({ type: 'expense', amountCents: 1200, occurredAt: at(daysAgo), merchant, categoryId: food, accountId: h.account.id, ...extra });

  await spend('巷口面馆', 9);
  await spend('巷口面馆', 3);
  await spend('楼下便利店', 1);
  await spend('还没确认的店', 1, { status: 'pending' });
  await spend('一年多以前', 500);
  const gone = (await spend('删掉的店', 1)).json.transaction;
  await h.a.del(`/transactions/${gone.id}`, h.auth);

  const r = await h.a.get('/transactions/merchants', h.auth);
  assert.equal(r.status, 200, r.text);
  assert.deepEqual(r.json.items.map((x) => x.label), ['楼下便利店', '巷口面馆']);
  const noodle = r.json.items[1];
  assert.deepEqual(
    [noodle.type, noodle.categoryId, noodle.fundId, noodle.accountId, noodle.amountCents, noodle.count, noodle.stable],
    ['expense', food, h.fund.id, h.account.id, 1200, 2, true],
  );
  assert.equal((await h.a.get('/transactions/merchants')).status, 401);

  const db = new DatabaseSync(path.join(h.srv.dataDir, 'famledger.db'), { readOnly: true });
  t.after(() => db.close());
  const plan = db.prepare(`EXPLAIN QUERY PLAN ${MEMORY_TX_SQL}`).all('2026-01-01').map((x) => x.detail).join('; ');
  assert.match(plan, /USING INDEX idx_tx_occurred/, plan);
  assert.ok(!/TEMP B-TREE/.test(plan), `不该再排一遍：${plan}`);
});
