'use strict';

// 同一笔钱只算一次。
// 一笔钱会从好几条路进来：手记、抓通知、导账单、周期账单、板块的每月固定进账、物品 / 持仓的「同时记一笔」。
// 这里不看各模块自己的细节，只看账：两条路撞上时，账户余额和本月收支只动一次；真是两笔的，一笔也不能少。

const test = require('node:test');
const assert = require('node:assert/strict');

const { household } = require('./fixtures');
const { addDays } = require('../src/lib/perks_schema');

function ok(r, what) {
  assert.ok(r.status >= 200 && r.status < 300, `${what} → ${r.status} ${r.text}`);
  return r.json;
}

const TODAY = new Intl.DateTimeFormat('en-CA', { timeZone: 'Asia/Shanghai', year: 'numeric', month: '2-digit', day: '2-digit' }).format(new Date());
const MONTH = TODAY.slice(0, 7);
/** 每月固定进账只收 1–28 号；29 号以后跑测试就按 28 号，照样在今天的前后几天里。 */
const PAYDAY = Math.min(28, Number(TODAY.slice(8)));
const PAID_ON = `${MONTH}-${String(PAYDAY).padStart(2, '0')}`;
const at = (d, time = '10:12:00') => `${d}T${time}+08:00`;

async function home(t) {
  const h = await household(t);
  const { a, auth } = h;
  const account = async (name, extra = {}) => ok(await a.post('/accounts', { name, kind: 'bank', ...extra }, auth), name).account;
  const bank = await account('招行');
  return {
    ...h,
    account,
    bank,
    cat: (name) => h.categories.find((c) => c.name === name).id,
    /** 记一笔，返回整个回应体。 */
    record: async (body) => ok(await h.tx({ type: 'expense', amountCents: 520000, occurredAt: at(TODAY), accountId: bank.id, ...body }), 'POST /transactions'),
    /** 每月固定进账的板块。 */
    salary: async (cents, name = '工资', extra = {}) => ok(await a.post('/funds', {
      name, monthlyIncomeCents: cents, incomeAccountId: bank.id, incomeDay: PAYDAY, ...extra,
    }, auth), name).fund,
    /** 账户余额、本月收入、本月支出。 */
    books: async (id = bank.id) => {
      const s = ok(await a.get(`/stats/overview?month=${MONTH}`, auth), 'overview');
      return {
        balance: s.accounts.find((x) => x.accountId === id).balanceCents,
        income: s.month.incomeCents,
        expense: s.month.expenseCents,
      };
    },
    /** 导一份支付宝账单（只看预览）：每行 [时间, 收/支, 金额, 交易对方]。 */
    preview: async (rows) => ok(await a.post('/import/preview', {
      filename: 'x.csv',
      data: Buffer.from([
        '交易时间,交易分类,交易对方,商品说明,收/支,金额,收/付款方式,交易状态,交易订单号',
        ...rows.map(([time, dir, amount, who], i) => `${time},其他,${who},,${dir},${amount},招商银行,交易成功,T${i}`),
      ].join('\n')).toString('base64'),
    }, auth), 'preview').rows,
  };
}

test('工资：板块已经自动进账，银行通知又来一条 → 只加一次', async (t) => {
  const h = await home(t);
  await h.salary(1500000);
  assert.equal((await h.books()).balance, 1500000, '到账日自动记了一笔');
  await h.record({ type: 'income', amountCents: 1500000, occurredAt: at(PAID_ON), source: 'notification', merchant: '某某科技有限公司' });
  const b = await h.books();
  assert.deepEqual([b.balance, b.income], [1500000, 1500000]);
});

test('工资：真到账的数差一点（15000 / 15230.55）→ 以真账为准，还是一次', async (t) => {
  const h = await home(t);
  await h.salary(1500000);
  await h.record({ type: 'income', amountCents: 1523055, occurredAt: at(PAID_ON), source: 'notification' });
  assert.equal((await h.books()).balance, 1523055);
});

test('工资：真账先记了，板块再开每月进账 → 这个月不再加', async (t) => {
  const h = await home(t);
  await h.record({ type: 'income', amountCents: 1500000, occurredAt: at(PAID_ON), categoryId: h.cat('工资'), merchant: '某某科技有限公司' });
  await h.salary(1500000);
  assert.equal((await h.books()).balance, 1500000);
});

test('工资：板块进账和周期账单各设了一份 → 每个月还是一次', async (t) => {
  const h = await home(t);
  await h.salary(1500000);
  ok(await h.a.post('/recurring', {
    name: '工资', type: 'income', amountCents: 1500000, accountId: h.bank.id, categoryId: h.cat('工资'), nextOn: TODAY,
  }, h.auth), 'recurring');
  assert.equal((await h.books()).balance, 1500000);
});

test('工资分给两个板块（8000 + 2000），通知来的是一整笔 10000 → 不再加', async (t) => {
  const h = await home(t);
  await h.salary(800000, '家用');
  await h.salary(200000, '教育');
  await h.record({ type: 'income', amountCents: 1000000, occurredAt: at(PAID_ON), source: 'notification' });
  assert.equal((await h.books()).balance, 1000000);
});

test('两个板块同额进账（各 5000）是两笔 → 都算', async (t) => {
  const h = await home(t);
  await h.salary(500000, '家用');
  await h.salary(500000, '教育');
  assert.equal((await h.books()).balance, 1000000);
});

test('别的收入不会被当成工资：另一个账户的、差很多的、写明是转账的', async (t) => {
  const h = await home(t);
  const other = await h.account('建行');
  await h.salary(1500000);
  await h.record({ type: 'income', amountCents: 1500000, occurredAt: at(PAID_ON), source: 'notification', accountId: other.id });
  await h.record({ type: 'income', amountCents: 300000, occurredAt: at(PAID_ON), source: 'notification' });
  await h.record({ type: 'income', amountCents: 1450000, occurredAt: at(PAID_ON), categoryId: h.cat('转账收入') });
  assert.deepEqual([(await h.books()).balance, (await h.books(other.id)).balance], [1500000 + 300000 + 1450000, 1500000]);
});

test('导账单：工资已经自动进账的那一行标成重复', async (t) => {
  const h = await home(t);
  await h.salary(1500000);
  const [row] = await h.preview([[`${PAID_ON} 10:12:00`, '收入', '15000', '某某科技有限公司']]);
  assert.ok(row.duplicateOf);
});

test('导账单：抓过通知的那笔，账单里商户名写法不同也认得出', async (t) => {
  const h = await home(t);
  const { transaction } = await h.record({ amountCents: 3200, occurredAt: at(TODAY, '12:31:05'), source: 'notification', merchant: '瑞幸咖啡' });
  const [row] = await h.preview([[`${TODAY} 12:31:02`, '支出', '32', '北京瑞吉咖啡管理有限公司']]);
  assert.equal(row.duplicateOf, transaction.id);
});

test('导账单：同一天同一家同样的钱真有两笔 → 库里有一笔就只标一行', async (t) => {
  const h = await home(t);
  await h.record({ amountCents: 400, occurredAt: at(TODAY, '08:10:00'), source: 'notification', merchant: '地铁' });
  const rows = await h.preview([[`${TODAY} 08:10:02`, '支出', '4', '地铁'], [`${TODAY} 18:40:11`, '支出', '4', '地铁']]);
  assert.deepEqual(rows.map((r) => !!r.duplicateOf), [true, false]);
});

test('还信用卡设成周期转账，银行通知来的「支出 5000」「还款入账 5000」都是它 → 两边各只动一次', async (t) => {
  const h = await home(t);
  const card = await h.account('信用卡', { kind: 'credit' });
  ok(await h.a.post('/recurring', {
    name: '还信用卡', type: 'transfer', amountCents: 500000, accountId: h.bank.id, toAccountId: card.id, nextOn: TODAY,
  }, h.auth), 'recurring');
  await h.record({ amountCents: 500000, source: 'notification', merchant: '信用卡还款' });
  await h.record({ type: 'income', amountCents: 500000, source: 'notification', accountId: card.id, occurredAt: at(TODAY, '10:15:30') });
  const b = await h.books();
  assert.deepEqual([b.balance, (await h.books(card.id)).balance, b.expense, b.income], [-500000, 500000, 0, 0]);
});

test('买东西：付款时已经抓到了，再登记物品 → 关联那笔，不再扣一次', async (t) => {
  const h = await home(t);
  const { transaction } = await h.record({ amountCents: 599900, source: 'notification', merchant: '京东', occurredAt: at(TODAY, '09:00:00') });
  const { asset } = ok(await h.a.post('/assets', {
    name: '手机', category: 'digital', priceCents: 599900, purchasedOn: TODAY, recordTransaction: { accountId: h.bank.id },
  }, h.auth), 'POST /assets');
  assert.equal(asset.transactionId, transaction.id);
  assert.equal((await h.books()).expense, 599900);
});

// 第二组：头一份 9500 和整笔差得不多，当月就算整笔是它的；下个月两份一起到日子，再按分好的记。
for (const [a, b, inFunds] of [[800000, 200000, [800000, 200000]], [950000, 50000, [1000000, 0]]]) {
  test(`工资整笔 10000 先到，再分给两个板块（${a / 100} + ${b / 100}）→ 还是 10000`, async (t) => {
    const h = await home(t);
    await h.record({ type: 'income', amountCents: 1000000, occurredAt: at(PAID_ON), source: 'notification', categoryId: h.cat('工资') });
    const funds = [];
    for (const [cents, name] of [[a, '家用'], [b, '教育']]) {
      funds.push(await h.salary(null, name));
      ok(await h.a.patch(`/funds/${funds.at(-1).id}`, { monthlyIncomeCents: cents, incomeAccountId: h.bank.id, incomeDay: PAYDAY }, h.auth), 'PATCH fund');
    }
    assert.equal((await h.books()).balance, 1000000);
    const s = ok(await h.a.get(`/stats/overview?month=${MONTH}`, h.auth), 'overview');
    assert.deepEqual(funds.map((f) => s.funds.find((x) => x.fundId === f.id).balanceCents), inFunds);
  });
}

test('手工建的「房贷」，银行推来的是「招商银行」：同账户、一分不差 → 认得出，下个月按新名字认', async (t) => {
  const h = await home(t);
  const { recurring } = ok(await h.a.post('/recurring', {
    name: '房贷', type: 'expense', amountCents: 520000, accountId: h.bank.id, categoryId: h.cat('居家'), nextOn: TODAY,
  }, h.auth), 'recurring');
  const out = await h.record({ source: 'notification', merchant: '招商银行' });
  assert.equal(out.replaced.recurringId, recurring.id);
  assert.equal(out.transaction.merchant, '房贷');
  assert.equal((await h.books()).balance, -520000);
  // 名字记住了：以后金额差一点也认得，同价的别家不再乱认。
  assert.equal(ok(await h.a.get('/recurring', h.auth), 'GET').items[0].matchKey, '招商银行');
});

test('只凭金额认支出很克制：小钱不认、别的账户不认、两条规则都像不认', async (t) => {
  const h = await home(t);
  const rule = async (name, cents) => ok(await h.a.post('/recurring', {
    name, type: 'expense', amountCents: cents, accountId: h.bank.id, categoryId: h.cat('居家'), nextOn: TODAY,
  }, h.auth), name);
  await rule('视频会员', 1500);
  assert.equal((await h.record({ amountCents: 1500, source: 'notification', merchant: '瑞幸咖啡' })).replaced, undefined);
  await rule('钢琴课', 80000);
  assert.equal((await h.record({ amountCents: 80000, source: 'notification', merchant: '某某中心', accountId: (await h.account('建行')).id })).replaced, undefined);
  await rule('画画课', 80000);
  assert.equal((await h.record({ amountCents: 80000, source: 'notification', merchant: '某某中心' })).replaced, undefined);
});

test('登记物品：账户对不上、日子差得远、那笔已经是别的物品的 → 真是另一笔，照记', async (t) => {
  const h = await home(t);
  const other = await h.account('建行');
  const buy = async (name, accountId, on = TODAY) => ok(await h.a.post('/assets', {
    name, category: 'digital', priceCents: 599900, purchasedOn: on, recordTransaction: { accountId },
  }, h.auth), name);
  await h.record({ amountCents: 599900, source: 'notification', merchant: '京东' });
  assert.equal((await buy('平板', other.id)).alreadyRecorded, undefined);
  assert.equal((await buy('旧手机', h.bank.id, addDays(TODAY, -3))).alreadyRecorded, undefined);
  assert.equal((await buy('手机', h.bank.id)).alreadyRecorded, true);
  assert.equal((await buy('第二台', h.bank.id)).alreadyRecorded, undefined);
  assert.deepEqual([(await h.books()).balance, (await h.books(other.id)).balance], [-599900 * 3, -599900]);
});

test('登记物品：认下的那笔留着付款时的商户，补上类别和备注；待确认的顺带确认', async (t) => {
  const h = await home(t);
  const { transaction } = await h.record({ amountCents: 599900, source: 'notification', status: 'pending', merchant: '京东' });
  assert.equal((await h.books()).expense, 0, '待确认的还不算');
  ok(await h.a.post('/assets', {
    name: '手机', category: 'digital', priceCents: 599900, purchasedOn: TODAY, recordTransaction: { accountId: h.bank.id, categoryId: h.cat('购物') },
  }, h.auth), 'POST /assets');
  const tx = ok(await h.a.get(`/transactions/${transaction.id}`, h.auth), 'GET').transaction;
  assert.deepEqual([tx.merchant, tx.note, tx.categoryId, tx.status], ['京东', '手机', h.cat('购物'), 'confirmed']);
  assert.equal((await h.books()).expense, 599900);
});

test('卖东西：钱到账已经抓到了 → 收入只算一次', async (t) => {
  const h = await home(t);
  const { asset } = ok(await h.a.post('/assets', { name: '旧相机', category: 'digital', priceCents: 300000, purchasedOn: addDays(TODAY, -90) }, h.auth), 'asset');
  await h.record({ type: 'income', amountCents: 120000, source: 'notification', merchant: '闲鱼' });
  const sold = ok(await h.a.post(`/assets/${asset.id}/sell`, { saleCents: 120000, endedOn: TODAY, recordTransaction: { accountId: h.bank.id } }, h.auth), 'sell');
  assert.equal(sold.alreadyRecorded, true);
  assert.deepEqual([(await h.books()).balance, (await h.books()).income], [120000, 120000]);
});

test('买理财：银行推了一条「支出 10000」，再登记持仓 → 那条变成转账，不是又花又转', async (t) => {
  const h = await home(t);
  const invest = await h.account('投资账户', { kind: 'invest' });
  await h.record({ amountCents: 1000000, source: 'notification', merchant: '某某基金' });
  const { holding, alreadyRecorded } = ok(await h.a.post('/holdings', {
    kind: 'fund', market: 'fund', symbol: '110020', name: '沪深300', quantityE4: 100000000, costCents: 1000000, openedOn: TODAY,
    accountId: invest.id, recordTransaction: { fromAccountId: h.bank.id },
  }, h.auth), 'POST /holdings');
  assert.ok(holding.id && alreadyRecorded);
  const b = await h.books();
  assert.deepEqual([b.balance, (await h.books(invest.id)).balance, b.expense], [-1000000, 1000000, 0]);
});

test('两个账户互转，两边各推一条，再记这笔转账给持仓 → 两边各只动一次', async (t) => {
  const h = await home(t);
  const invest = await h.account('证券户', { kind: 'invest' });
  await h.record({ amountCents: 1000000, source: 'notification' });
  await h.record({ type: 'income', amountCents: 1000000, source: 'notification', accountId: invest.id });
  ok(await h.a.post('/holdings', {
    kind: 'stock', market: 'sh', symbol: '600519', name: '茅台', quantityE4: 1000000, costCents: 1000000, openedOn: TODAY,
    accountId: invest.id, recordTransaction: { fromAccountId: h.bank.id },
  }, h.auth), 'POST /holdings');
  const b = await h.books();
  assert.deepEqual([b.balance, (await h.books(invest.id)).balance, b.expense, b.income], [-1000000, 1000000, 0, 0]);
});

test('借钱给人：转账通知已经记成支出，再记这笔债务 → 账户只扣一次，也不算花销', async (t) => {
  const h = await home(t);
  await h.record({ amountCents: 500000, source: 'notification', merchant: '张三' });
  const { debt } = ok(await h.a.post('/debts', {
    direction: 'lend', kind: 'loan', counterparty: '张三', amountCents: 500000, startedOn: TODAY, recordTransaction: { accountId: h.bank.id },
  }, h.auth), 'POST /debts');
  const b = await h.books();
  assert.deepEqual([b.balance, b.expense, (await h.books(debt.accountId)).balance], [-500000, 0, 500000]);
});

test('随礼：红包已经抓到了，再记人情 → 支出一次；撤掉别的物品也抢不走它', async (t) => {
  const h = await home(t);
  await h.record({ amountCents: 80000, source: 'notification', merchant: '李四' });
  ok(await h.a.post('/debts', {
    direction: 'lend', kind: 'favor', counterparty: '李四', amountCents: 80000, startedOn: TODAY, recordTransaction: { accountId: h.bank.id },
  }, h.auth), 'POST /debts');
  assert.deepEqual([(await h.books()).balance, (await h.books()).expense], [-80000, 80000]);
  const { alreadyRecorded } = ok(await h.a.post('/assets', {
    name: '耳机', category: 'digital', priceCents: 80000, purchasedOn: TODAY, recordTransaction: { accountId: h.bank.id },
  }, h.auth), 'asset');
  assert.equal(alreadyRecorded, undefined, '那笔是随礼的，耳机是另一笔');
});

test('续会员：扣费已经抓到了 → 不再记一笔支出', async (t) => {
  const h = await home(t);
  await h.record({ amountCents: 14800, source: 'notification', merchant: '腾讯视频' });
  ok(await h.a.post('/memberships', {
    platformId: ok(await h.a.post('/platforms', { name: '腾讯' }, h.auth), 'platform').platform.id, name: '视频会员', feeCents: 14800, feePeriod: 'year', termStartOn: TODAY, recordTransaction: { accountId: h.bank.id },
  }, h.auth), 'POST /memberships');
  assert.equal((await h.books()).expense, 14800);
});

test('先登记物品、月底再导账单：那一行标成重复（名字一边是物品、一边是商家）', async (t) => {
  const h = await home(t);
  ok(await h.a.post('/assets', {
    name: '手机', category: 'digital', priceCents: 599900, purchasedOn: TODAY, recordTransaction: {},
  }, h.auth), 'asset');
  const rows = await h.preview([[`${TODAY} 15:20:00`, '支出', '5999', '京东商城'], [`${TODAY} 16:20:00`, '支出', '5998', '京东商城']]);
  assert.deepEqual(rows.map((r) => !!r.duplicateOf), [true, false]);
});

test('导账单：手记写了别的名字的同额支出是另一笔，不标重复；早晚各一趟，认的是时间对得上的那趟', async (t) => {
  const h = await home(t);
  await h.record({ amountCents: 20000, merchant: '给爸妈', occurredAt: at(TODAY, '09:00:00') });
  const morning = (await h.record({ amountCents: 400, merchant: '地铁', source: 'notification', occurredAt: at(TODAY, '08:10:00') })).transaction.id;
  const rows = await h.preview([
    [`${TODAY} 18:40:11`, '支出', '4', '地铁'], [`${TODAY} 08:10:02`, '支出', '4', '地铁'], [`${TODAY} 12:00:00`, '支出', '200', '美团'],
  ]);
  assert.deepEqual(rows.map((r) => r.duplicateOf), [null, morning, null]);
});

test('同一份账单再导一遍：以前导过的认自己，不会顺手把新的一行带成重复', async (t) => {
  const h = await home(t);
  const morning = [`${TODAY} 08:10:02`, '支出', '4', '地铁'];
  const [row] = await h.preview([morning]);
  await h.record({ clientId: row.clientId, amountCents: 400, merchant: '地铁', source: 'import', occurredAt: row.occurredAt });
  const again = await h.preview([morning, [`${TODAY} 18:40:11`, '支出', '4', '地铁']]);
  assert.deepEqual(again.map((r) => [r.exists, r.duplicateOf]), [[true, null], [false, null]]);
});
