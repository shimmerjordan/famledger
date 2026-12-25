'use strict';

// 填过「现在的余额」以后：填的是那一刻的真实数，以前的账都已经算在里面了。晚到的通知、补记的旧发票、改掉删掉的旧账，都不该再动它；
// 那以后的账照常加减。守护写在 src/modules/transactions.js 的 holdBalance。

const { test } = require('node:test');
const assert = require('node:assert/strict');

const { TODAY, cases, home } = require('./scenes');
const { addDays } = require('../src/lib/perks_schema');

const OLD = { on: addDays(TODAY, -3) };
/** 填完以后才付的（五分钟后）。 */
const later = () => ({ occurredAt: `${new Date(Date.now() + 5 * 60000 + 8 * 3600000).toISOString().slice(0, 19)}+08:00` });
const calibrate = async (h, name = '招行', yuan = 10000) => {
  const r = await h.a.patch(`/accounts/${h.acc[name]}`, { currentBalanceCents: yuan * 100 }, h.auth);
  assert.equal(r.status, 200, r.text);
};
/** 依次改一笔，每一步看招行的余额，和有没有说一声「余额没动」。 */
const steps = async (h, list) => {
  for (const [what, act, balance, held] of list) {
    const r = await act();
    const { accounts } = await h.get(`/stats/overview?month=${TODAY.slice(0, 7)}`);
    assert.deepEqual([accounts.find((x) => x.accountId === h.acc.招行).balanceCents / 100, r.balanceHeld], [balance, held], what);
  }
};

cases('填过现在的余额以后', [
  ['补记几天前的发票，不动；五分钟后付的，照扣', async (h) => { await calibrate(h); await h.手记(200, '', OLD); await h.手记(35, '', later()); }, '花 235，招行 9965'],
  ['通知昨天就推了，今天手机连上家里才传上来', async (h) => { await calibrate(h); await h.短信(200, '面馆'); }, '花 200，招行 10000'],
  ['昨天抓到的在等确认，填完余额才点「正确」', async (h) => {
    const caught = await h.短信(200, '面馆', { status: 'pending' });
    await calibrate(h);
    await h.点正确(caught);
  }, '花 200，招行 10000'],
  ['旧账换到没填过余额的账户：原来那个不动，新的那个照扣', async (h) => {
    const old = await h.手记(200, '', OLD);
    await calibrate(h);
    await h.改(old, { accountId: h.acc.现金 });
  }, '花 200，招行 10000，现金 -200'],
  ['补记一笔以前的转账：填过余额的那头不动，另一头照加', async (h) => {
    await calibrate(h);
    await h.手记(3000, '', { ...OLD, type: 'transfer', toAccountId: h.acc.建行 });
  }, '招行 10000，建行 3000'],
  ['房租已经自动扣了，填完余额，银行那条才传上来顶替它', async (h) => {
    await h.周期('房租', 3000);
    await calibrate(h);
    await h.短信(3000, '王先生');
  }, '花 3000，招行 10000'],
  ['手记替下昨天抓到的那笔、又点了「两笔都留」：都是昨天付的，都不动', async (h) => {
    await h.短信(35, '面馆');
    await calibrate(h);
    const mine = await h.手记(35, '面馆');
    assert.equal(await h.看账(), '花 35，招行 10000');
    await h.都留着(mine.replaced);
  }, '花 70，招行 10000'],
  ['直接改初始余额：按期初加流水算，不再守着', async (h) => {
    await calibrate(h);
    await h.a.patch(`/accounts/${h.acc.招行}`, { initialBalanceCents: 500000 }, h.auth);
    await h.手记(200, '', OLD);
  }, '花 200，招行 4800'],
  ['新建账户填的就是现在的余额', async (h) => { await h.open('工资卡', 'bank', { currentBalanceCents: 1000000 }); await h.手记(200, '', { ...OLD, account: '工资卡' }); }, '花 200，工资卡 10000'],
  ['新建账户填的是期初：以前的账照扣', async (h) => { await h.open('工资卡', 'bank', { initialBalanceCents: 1000000 }); await h.手记(200, '', { ...OLD, account: '工资卡' }); }, '花 200，工资卡 9800'],
  ['补登早先买的理财：钱从招行出的早算过了，投进去的本金要加上', async (h) => {
    await h.open('理财户', 'invest', { currentBalanceCents: 0 });
    await calibrate(h);
    await h.post('/holdings', {
      name: '定存', kind: 'fixed', costCents: 500000, rateE6: 0, openedOn: addDays(TODAY, -40), maturesOn: addDays(TODAY, 300),
      accountId: h.acc.理财户, recordTransaction: { fromAccountId: h.acc.招行 },
    });
  }, '招行 10000，理财户 5000'],
]);

test('补记、改、删旧账都说一声「余额没动」；改到填完以后，就照扣', async (t) => {
  const h = await home(t);
  await calibrate(h);
  let old = await h.手记(200, '', OLD);
  await steps(h, [
    ['改旧账的金额', () => h.改(old, { amountCents: 30000 }), 10000, true],
    ['只改备注，没有什么要说的', () => h.改(old, { note: '发票' }), 10000, undefined],
    ['改成填完以后付的', () => h.改(old, later()), 9700, undefined],
    ['删掉它', () => h.删(old), 10000, undefined],
    ['再补记一笔旧的', async () => { old = await h.手记(5, '', OLD); return old; }, 10000, true],
    ['删掉旧的', () => h.删(old), 10000, true],
  ]);
});

test('亲手翻「计入账户余额」：照着动，翻回来还是原来的数；翻成计入的，从此按期初加流水算', async (t) => {
  const h = await home(t);
  const old = await h.手记(200, '', OLD);
  await calibrate(h);
  await steps(h, [
    ['旧账不计余额了', () => h.改(old, { offBalance: true }), 10200, undefined],
    ['翻回来', () => h.改(old, { offBalance: false }), 10000, undefined],
    ['再补记旧账', () => h.手记(35, '', OLD), 9965, undefined],
  ]);
});

test('板块按币种各守各的：人民币填过，美元没填过', async (t) => {
  const h = await home(t);
  await h.open('美元户', 'bank', { currency: 'USD' });
  const { fund } = await h.post('/funds', { name: '旅行' });
  assert.equal((await h.a.patch(`/funds/${fund.id}`, { currentBalances: { CNY: 100000 } }, h.auth)).status, 200);
  await h.手记(200, '', { ...OLD, fundId: fund.id });
  await h.手记(30, '', { ...OLD, account: '美元户', currency: 'USD', fundId: fund.id });
  const { funds } = await h.get(`/stats/overview?month=${TODAY.slice(0, 7)}`);
  assert.deepEqual(funds.find((f) => f.fundId === fund.id).balances, { CNY: 100000, USD: -3000 });
});
