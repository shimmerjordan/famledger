'use strict';

// 周期账单（modules/recurring.js）：到日子自动记一笔真流水。
// 钉死：不往回补、停过几天能补齐、每一期只记一次（删掉也不补）；真账先到就不另记、后到就让位，类别板块带过去，物品和会员
// 的关联跟着换；金额不固定的先记成待确认；改最近一期就是改规则；账户没了不会记出半截账。
// 日期推进、是不是同一笔、怎么发现，在 recurring_detect.test.js。

const test = require('node:test');
const assert = require('node:assert/strict');
const path = require('node:path');
const { DatabaseSync } = require('node:sqlite');

const { household } = require('./fixtures');
const { startServer, api } = require('./helpers');
const { addDays, addPeriod } = require('../src/lib/perks_schema');
const { RECURRING_TX_SQL } = require('../src/lib/recurring_detect');

function ok(r, what) {
  assert.ok(r.status >= 200 && r.status < 300, `${what} → ${r.status} ${r.text}`);
  return r.json;
}

function fail(r, status, code, what) {
  assert.equal(r.status, status, `${what} → ${r.status} ${r.text}`);
  assert.equal(r.json.error.code, code, `${what} 的错误码`);
}

const TODAY = new Intl.DateTimeFormat('en-CA', { timeZone: 'Asia/Shanghai', year: 'numeric', month: '2-digit', day: '2-digit' }).format(new Date());
/** 离今天几天。 */
const day = (n) => addDays(TODAY, n);
const at = (d, time = '20:30:00') => `${d}T${time}+08:00`;
/** 以前的这一天，按月往后数会落在今天：3 月 31 日减一个月是 2 月 28 日，再加回来到不了 31 号，得从 1 月 31 日数起。 */
const BEFORE = [1, 2].map((n) => addPeriod(TODAY, 'month', -n)).find((d) => d.slice(8) === TODAY.slice(8));

/** 一户人家：招行、信用卡、美元户，加上几个顺手的写法。 */
async function home(t, env) {
  const h = await household(t, env);
  const { a, auth } = h;
  const account = async (name, extra = {}) => ok(await a.post('/accounts', { name, kind: 'bank', ...extra }, auth), name).account;
  const cat = (name) => h.categories.find((c) => c.name === name).id;
  return {
    ...h,
    account,
    cat,
    bank: await account('招行'),
    travel: ok(await a.post('/funds', { name: '旅行基金' }, auth), '旅行基金').fund,
    rule: async (body) => ok(await a.post('/recurring', { type: 'expense', amountCents: 520000, name: '房贷', ...body }, auth), 'POST /recurring').recurring,
    rules: async () => ok(await a.get('/recurring', auth), 'GET /recurring').items,
    patch: (id, body) => a.patch(`/recurring/${id}`, body, auth),
    /** 自动记的那些，从旧到新。 */
    auto: async () => ok(await a.get('/transactions?source=recurring&limit=200', auth), 'GET 自动记的').items.reverse(),
    /** 手工 / 通知记一笔，返回整个回应体。 */
    record: async (body) => ok(await h.tx({ type: 'expense', amountCents: 520000, occurredAt: at(TODAY), ...body }), 'POST /transactions'),
    get: async (id) => (await a.get(`/transactions/${id}`, auth)).json,
    /** 直接改库：把「下一次」拨回过去，模拟服务停了几天。 */
    sql: (text, ...args) => {
      const db = new DatabaseSync(path.join(h.srv.dataDir, 'famledger.db'));
      db.exec('PRAGMA busy_timeout = 3000');
      db.prepare(text).run(...args);
      db.close();
    },
    rewind(id, on) {
      this.sql('UPDATE recurring SET anchor_on = ?, next_on = ? WHERE id = ?', on, on, id);
    },
  };
}

const days = (txs) => txs.map((x) => x.occurredAt.slice(0, 10));

test('建规则：不往回补；今天到期的立刻记一笔真流水；再存一遍不重记', async (t) => {
  const h = await home(t);
  const late = await h.rule({ name: '物业', nextOn: day(-3) });
  assert.equal(late.nextOn, addPeriod(day(-3), 'month', 1), '过去的日子只当锚点');
  assert.deepEqual(await h.auto(), []);

  const body = { clientId: 'r-1', accountId: h.bank.id, categoryId: h.cat('居家'), note: '第 3 套', nextOn: TODAY };
  const rule = await h.rule(body);
  assert.deepEqual([rule.period, rule.enabled, rule.amountVaries, rule.nextOn], ['month', true, false, addPeriod(TODAY, 'month', 1)]);
  const [x, ...more] = await h.auto();
  assert.deepEqual(more, []);
  assert.deepEqual(
    [x.type, x.amountCents, x.status, x.merchant, x.note, x.accountId, x.categoryId, x.fundId, x.memberId, x.occurredAt],
    ['expense', 520000, 'confirmed', '房贷', '第 3 套', h.bank.id, h.cat('居家'), h.fund.id, h.member.id, at(TODAY, '09:00:00')],
  );
  const o = ok(await h.a.get('/stats/overview', h.auth), 'GET /stats/overview');
  assert.equal(o.accounts.find((c) => c.accountId === h.bank.id).balanceCents, -520000, '账户真的少了这笔钱');

  const again = await h.a.post('/recurring', { type: 'expense', amountCents: 520000, name: '房贷', ...body }, h.auth);
  assert.deepEqual([again.status, again.json.replayed, again.json.recurring.id], [200, true, rule.id]);
  ok(await h.patch(rule.id, { note: '' }), 'PATCH 备注');
  assert.equal((await h.auto()).length, 1);
  assert.deepEqual((await h.rules()).map((r) => r.name), ['物业', '房贷']);
});

test('服务停了几天：起来补齐；定时也会记；用户删掉的某一期不补回来', async (t) => {
  const h = await home(t);
  const rule = await h.rule({ name: '钢琴课', amountCents: 20000, period: 'week', nextOn: day(5) });
  h.rewind(rule.id, day(-14));
  await h.srv.stop();

  const srv = await startServer({ DATA_DIR: h.srv.dataDir, RECURRING_TICK_MS: '60' });
  t.after(() => srv.stop());
  const a = api(srv.base);
  const until = async (count) => {
    for (let i = 0; i < 100; i++) {
      const items = ok(await a.get('/transactions?source=recurring', h.auth), 'GET').items;
      if (items.length >= count) return items;
      await new Promise((r) => setTimeout(r, 30));
    }
    throw new Error(`没等到 ${count} 笔`);
  };
  const caught = await until(3);
  assert.deepEqual(days(caught), [TODAY, day(-7), day(-14)]);

  ok(await a.del(`/transactions/${caught[1].id}`, h.auth), '删掉中间那期');
  const weekly = ok(await a.post('/recurring', { type: 'expense', amountCents: 100, name: '报纸', period: 'week', nextOn: day(3) }, h.auth), 'POST').recurring;
  h.rewind(weekly.id, day(-1));
  const now = await until(3);
  assert.deepEqual(now.map((x) => x.merchant).sort(), ['报纸', '钢琴课', '钢琴课'], '定时器自己记上的；删掉的没有回来');
});

test('停得再久，一条最多补 24 期；过了结束日期就不再记', async (t) => {
  const h = await home(t);
  const rule = await h.rule({ name: '保洁', amountCents: 10000, period: 'week', nextOn: day(1) });
  h.rewind(rule.id, day(-7 * 40));
  ok(await h.patch(rule.id, { note: '' }), 'PATCH');
  const made = days(await h.auto());
  assert.deepEqual([made.length, made[0], made[23]], [24, day(-7 * 23), TODAY], '补最近的');

  const course = await h.rule({ name: '绘画课', amountCents: 30000, period: 'week', nextOn: day(2), endOn: day(30) });
  h.sql('UPDATE recurring SET anchor_on = ?1, next_on = ?1, end_on = ?2 WHERE id = ?3', day(-21), day(-7), course.id);
  ok(await h.patch(course.id, { note: '' }), 'PATCH');
  assert.deepEqual(days((await h.auto()).filter((x) => x.merchant === '绘画课')), [day(-21), day(-14), day(-7)]);
});

test('从一笔流水建：这笔就是第一期，字段照抄，同一笔不能设两次；详情里带着规则的 id', async (t) => {
  const h = await home(t);
  const { transaction: first } = await h.record({
    merchant: '招商银行', occurredAt: at(day(-10)), accountId: h.bank.id, categoryId: h.cat('居家'), fundId: h.travel.id, note: '9 月房贷', offBalance: true,
  });
  const rule = ok(await h.a.post('/recurring', { transactionId: first.id }, h.auth), 'POST').recurring;
  assert.deepEqual(
    [rule.name, rule.amountCents, rule.accountId, rule.categoryId, rule.fundId, rule.offBalance, rule.nextOn, rule.note],
    ['招商银行', 520000, h.bank.id, h.cat('居家'), h.travel.id, true, addPeriod(day(-10), 'month', 1), ''],
    '「9 月房贷」这种备注不能每个月都带着',
  );
  assert.equal((await h.get(first.id)).recurringId, rule.id);
  assert.deepEqual(await h.auto(), []);
  fail(await h.a.post('/recurring', { transactionId: first.id }, h.auth), 409, 'already_recurring', '再设一次');
  fail(await h.a.post('/recurring', { transactionId: 'nope' }, h.auth), 404, 'not_found', '没有这笔');

  // 很久以前的一笔：从今天往后，不补中间那些。
  const { transaction: old } = await h.record({ merchant: '物业', occurredAt: at(day(-100)) });
  const wy = ok(await h.a.post('/recurring', { transactionId: old.id, name: '物业费' }, h.auth), 'POST').recurring;
  assert.ok(wy.nextOn >= TODAY, wy.nextOn);
  assert.equal(wy.name, '物业费');
});

test('真账先到：通知、手记已经有了，这一期就不再记；金额跟着真的走', async (t) => {
  const h = await home(t);
  const { transaction: real } = await h.record({ merchant: '招商银行-房贷', amountCents: 521300, occurredAt: at(day(-2)) });
  const rule = await h.rule({ name: '房贷', nextOn: TODAY });
  assert.deepEqual(await h.auto(), []);
  assert.deepEqual([rule.nextOn, rule.amountCents], [addPeriod(TODAY, 'month', 1), 521300]);
  assert.equal((await h.get(real.id)).recurringId, rule.id);
  // 两个人各建了一条一样的：先拦下。真是两笔的，说一声就能建，同一笔真账也不会顶两条规则。
  const again = { name: '招行房贷', type: 'expense', amountCents: 521300, accountId: h.bank.id, nextOn: day(1) };
  fail(await h.a.post('/recurring', again, h.auth), 409, 'recurring_exists', '一样的规则');
  assert.equal((await h.rules()).length, 1);
  await h.rule({ ...again, nextOn: TODAY, allowSame: true });
  assert.equal((await h.auto()).length, 1);
});

test('真账后到：自动记的让位，在它上面定好的名字、类别、板块带给真的；还能要回来', async (t) => {
  const h = await home(t);
  const { transaction: last } = await h.record({
    merchant: '招商银行', occurredAt: at(BEFORE), accountId: h.bank.id, categoryId: h.cat('居家'), fundId: h.travel.id,
  });
  const rule = ok(await h.a.post('/recurring', { transactionId: last.id, name: '房贷' }, h.auth), 'POST').recurring;
  const [auto] = await h.auto();
  assert.equal(auto.occurredAt.slice(0, 10), TODAY);

  // 通知抓来的：类别、板块是猜的，还待确认。
  const said = await h.record({
    source: 'notification', status: 'pending', merchant: '招商银行', amountCents: 520800, accountId: h.bank.id,
    categoryId: h.cat('餐饮'), fundId: h.fund.id, occurredAt: at(day(1), '08:00:00'),
  });
  assert.deepEqual(said.replaced, { id: auto.id, recurringId: rule.id, name: '房贷' });
  const x = said.transaction;
  assert.deepEqual(
    [x.status, x.merchant, x.categoryId, x.fundId, x.amountCents, x.occurredAt],
    ['confirmed', '房贷', h.cat('居家'), h.travel.id, 520800, at(day(1), '08:00:00')],
    '归到哪听自动那笔的，多少钱、什么时候听真的',
  );
  assert.deepEqual(await h.auto(), []);
  assert.equal((await h.get(x.id)).recurringId, rule.id);
  assert.equal((await h.rules())[0].amountCents, 520800);

  // 其实是两笔：把自动那笔要回来，它不再被顶替，也不算在规则上。
  const back = ok(await h.a.post(`/transactions/${auto.id}/restore`, {}, h.auth), 'restore').transaction;
  assert.deepEqual([back.id, back.deletedAt], [auto.id, null]);
  assert.equal((await h.get(auto.id)).recurringId, undefined);
  const third = await h.record({ merchant: '房贷', occurredAt: at(day(1), '12:00:00') });
  assert.equal(third.replaced, undefined);
  fail(await h.a.post('/transactions/nope/restore', {}, h.auth), 404, 'not_found', '没有的恢复不了');
});

test('手记、批量补传也会顶替；写明了的不动，没写的才补；同价的另一家不受影响', async (t) => {
  const h = await home(t);
  const rule = await h.rule({ name: '中国移动', amountCents: 9900, categoryId: h.cat('居家'), fundId: h.travel.id, note: '家里宽带', nextOn: TODAY });
  const other = await h.record({ merchant: '中国联通', amountCents: 9900 });
  assert.equal(other.replaced, undefined);

  const mine = await h.record({ merchant: '中国移动', amountCents: 9900, categoryId: h.cat('餐饮') });
  assert.equal(mine.replaced.recurringId, rule.id);
  assert.deepEqual(
    [mine.transaction.categoryId, mine.transaction.fundId, mine.transaction.note],
    [h.cat('餐饮'), h.travel.id, '家里宽带'],
  );

  await h.rule({ name: '腾讯视频', amountCents: 2500, nextOn: TODAY });
  const { results } = ok(await h.a.post('/transactions/batch', {
    items: [{ clientId: 'b1', type: 'expense', amountCents: 2500, occurredAt: at(TODAY), merchant: '财付通-腾讯视频', source: 'notification' }],
  }, h.auth), 'batch');
  assert.equal(results[0].replaced.name, '腾讯视频');
  assert.deepEqual(await h.auto(), []);
});

test('自动那笔没定类别：通知猜的就留着；物品、会员原来指着自动那笔的，改指真的', async (t) => {
  const h = await home(t);
  await h.rule({ name: '腾讯视频', amountCents: 2500, nextOn: TODAY });
  const [auto] = await h.auto();
  const platform = ok(await h.a.post('/platforms', { name: '腾讯' }, h.auth), '平台').platform;
  const card = ok(await h.a.post('/memberships', {
    platformId: platform.id, name: '腾讯视频', feeCents: 2500, feePeriod: 'month', expiresOn: day(3),
  }, h.auth), '会员').membership;
  ok(await h.a.post(`/memberships/${card.id}/renew`, { chargeTransactionId: auto.id }, h.auth), '续费关联自动那笔');

  const { transaction: real, replaced } = await h.record({
    source: 'notification', merchant: '腾讯视频', amountCents: 2500, categoryId: h.cat('居家'),
  });
  assert.equal(replaced.id, auto.id);
  assert.equal(real.categoryId, h.cat('居家'));
  const cards = ok(await h.a.get('/memberships', h.auth), 'GET /memberships').items;
  assert.equal(cards[0].lastChargeTxId, real.id);
});

test('金额不固定的：先记成待确认；确认时改的金额就是下次的金额', async (t) => {
  const h = await home(t);
  fail(await h.a.post('/recurring', { type: 'expense', amountCents: 0, name: '电费', nextOn: TODAY }, h.auth), 400, 'invalid_amountCents', '固定金额不能是 0');
  const rule = await h.rule({ name: '电费', amountCents: 14800, amountVaries: true, nextOn: TODAY });
  const [x] = await h.auto();
  assert.deepEqual([x.status, x.amountCents], ['pending', 14800]);
  ok(await h.a.patch(`/transactions/${x.id}`, { amountCents: 26100, status: 'confirmed' }, h.auth), '确认');
  assert.equal((await h.rules()).find((r) => r.id === rule.id).amountCents, 26100);
});

test('改最近一期就是改规则，改更早的不算；批量改的也跟', async (t) => {
  const h = await home(t);
  const rule = await h.rule({ name: '房租', amountCents: 400000, period: 'week', categoryId: h.cat('居家'), nextOn: day(6) });
  h.rewind(rule.id, day(-7));
  ok(await h.patch(rule.id, { note: '' }), 'PATCH');
  const [older, latest] = await h.auto();
  const now = async () => (await h.rules())[0];

  ok(await h.a.patch(`/transactions/${older.id}`, { amountCents: 380000 }, h.auth), '改旧的');
  assert.equal((await now()).amountCents, 400000);

  ok(await h.a.patch(`/transactions/${latest.id}`, { amountCents: 420000, accountId: h.bank.id, merchant: '房东老王' }, h.auth), '改最近的');
  let r = await now();
  assert.deepEqual([r.amountCents, r.accountId, r.name, r.categoryId], [420000, h.bank.id, '房东老王', h.cat('居家')]);
  assert.equal(r.nextOn, day(7), '不影响下一次是哪天');

  ok(await h.a.post('/transactions/bulk', { ids: [older.id, latest.id], patch: { fundId: h.travel.id } }, h.auth), '批量');
  r = await now();
  assert.equal(r.fundId, h.travel.id);

  // 类型都变了，就不是同一笔账了。
  ok(await h.a.patch(`/transactions/${latest.id}`, { type: 'income' }, h.auth), '改成收入');
  assert.equal((await now()).type, 'expense');
});

test('改规则：原样带回的下一次不挪锚点；换日子、换周期、停用再启用都从今天往后算', async (t) => {
  const h = await home(t);
  const rule = await h.rule({ nextOn: day(9) });
  const now = async () => (await h.rules())[0];
  h.sql("UPDATE recurring SET anchor_on = '2090-01-31', next_on = '2090-02-28' WHERE id = ?", rule.id);
  ok(await h.patch(rule.id, { name: '房贷 2', nextOn: '2090-02-28' }), 'PATCH 名字');
  assert.deepEqual([(await now()).anchorOn, (await now()).nextOn], ['2090-01-31', '2090-02-28'], '不然 31 号的账会变成 28 号');
  ok(await h.patch(rule.id, { nextOn: '2090-03-05' }), 'PATCH 日子');
  assert.deepEqual([(await now()).anchorOn, (await now()).nextOn], ['2090-03-05', '2090-03-05']);

  ok(await h.patch(rule.id, { enabled: false }), '停用');
  h.rewind(rule.id, day(-10));
  ok(await h.patch(rule.id, { note: '停着的时候改备注' }), 'PATCH');
  assert.deepEqual(await h.auto(), [], '停用时不记');
  ok(await h.patch(rule.id, { enabled: true }), '启用');
  assert.deepEqual([(await now()).nextOn, await h.auto()], [addPeriod(day(-10), 'month', 1), []], '停用期间的不补');
  ok(await h.patch(rule.id, { period: 'week' }), '换周期');
  assert.equal((await now()).nextOn, addPeriod(day(-10), 'month', 1), '还是从原来的下一次起');
});

test('账户没了：支出照记、账户空着；转账缺了一头就停用，不记半截', async (t) => {
  const h = await home(t);
  const cc = await h.account('信用卡', { kind: 'credit' });
  const spend = await h.rule({ name: '会费', amountCents: 9000, accountId: h.bank.id, nextOn: day(4) });
  const pay = await h.rule({ type: 'transfer', name: '还信用卡', amountCents: 9000, accountId: h.bank.id, toAccountId: cc.id, nextOn: day(4) });
  const save = await h.rule({ type: 'transfer', name: '存旅行', amountCents: 9000, fundId: h.fund.id, toFundId: h.travel.id, nextOn: day(4) });
  ok(await h.a.del(`/accounts/${h.bank.id}`, h.auth), '删账户');
  for (const r of [spend, pay, save]) {
    h.rewind(r.id, TODAY);
    ok(await h.patch(r.id, { note: '' }), `PATCH ${r.name}`);
  }
  const made = await h.auto();
  assert.deepEqual(made.map((x) => [x.merchant, x.accountId]).sort(), [['会费', null], ['存旅行', null]]);
  assert.deepEqual((await h.rules()).filter((r) => !r.enabled).map((r) => r.name), ['还信用卡']);
});

test('校验：跨币种、债务账户、半对转账、没日子没名字、结束早于下一次', async (t) => {
  const h = await home(t);
  const usd = await h.account('美元户', { currency: 'USD' });
  const debt = ok(await h.a.post('/debts', { direction: 'borrow', counterparty: '老王', amountCents: 100000 }, h.auth), '债务').debt;
  const base = { type: 'expense', amountCents: 100, name: '测试', nextOn: TODAY };
  const bad = async (body, code) => fail(await h.a.post('/recurring', { ...base, ...body }, h.auth), 400, code, JSON.stringify(body));
  const move = { type: 'transfer', accountId: h.bank.id };
  await bad({ ...move, toAccountId: usd.id }, 'currency_mismatch');
  await bad({ ...move, toAccountId: debt.accountId }, 'invalid_accountId');
  await bad(move, 'invalid_transfer');
  await bad({ accountId: 'nope' }, 'invalid_accountId');
  await bad({ nextOn: undefined }, 'invalid_nextOn');
  await bad({ name: '' }, 'invalid_name');
  await bad({ name: undefined }, 'invalid_name');
  await bad({ period: 'day' }, 'invalid_period');
  await bad({ nextOn: day(5), endOn: day(4) }, 'invalid_endOn');
  assert.deepEqual([await h.rules(), await h.auto()], [[], []]);

  // 美元账户记的就是美元。
  assert.equal((await h.rule({ name: 'iCloud', amountCents: 299, accountId: usd.id, nextOn: TODAY })).currency, 'USD');
  assert.equal((await h.auto())[0].currency, 'USD');
});

test('发现：照着建议建规则；忽略、撤销忽略；删了规则不再提；查询走时间索引；同步带着规则', async (t) => {
  const h = await home(t);
  const items = async () => ok(await h.a.get('/recurring/suggestions', h.auth), 'GET 建议').items;
  // 都在上个月以前，这样「下一次」一定在后面。
  for (const m of [3, 2, 1]) {
    const on = addPeriod(day(-1), 'month', -m);
    await h.record({ merchant: '翠湖物业', amountCents: 32000, occurredAt: at(on), categoryId: h.cat('居家') });
    await h.record({ merchant: '楼下超市', amountCents: 5000 + m * 900, occurredAt: at(on) });
    await h.record({ merchant: '楼下超市', amountCents: 3000 + m * 900, occurredAt: at(addDays(on, 9)) });
  }
  const [s, ...more] = await items();
  assert.deepEqual(more, []);
  assert.deepEqual([s.name, s.count, s.amountCents, s.period], ['翠湖物业', 3, 32000, 'month']);

  ok(await h.a.post('/recurring/ignore', { key: s.key }, h.auth), '忽略');
  assert.deepEqual(await items(), []);
  ok(await h.a.post('/recurring/ignore', { key: s.key, ignored: false }, h.auth), '撤销忽略');
  assert.equal((await items()).length, 1);

  const rule = ok(await h.a.post('/recurring', {
    transactionId: s.transactionId, period: s.period, amountVaries: s.amountVaries, nextOn: s.nextOn,
  }, h.auth), '照着建').recurring;
  assert.equal(rule.nextOn, s.nextOn);
  assert.deepEqual(await items(), []);

  const changes = ok(await h.a.get('/changes?since=0', h.auth), 'GET /changes').recurring;
  assert.deepEqual([changes.length, changes[0].enabled, changes[0].amountVaries, changes[0].deletedAt], [1, true, false, null]);
  ok(await h.a.del(`/recurring/${rule.id}`, h.auth), '删规则');
  assert.deepEqual([await h.rules(), await items()], [[], []], '删了就是不想记，别又冒出来');
  assert.equal((await h.get(s.transactionId)).recurringId, undefined);
  assert.equal((await h.a.get('/recurring/suggestions')).status, 401);

  const db = new DatabaseSync(path.join(h.srv.dataDir, 'famledger.db'), { readOnly: true });
  t.after(() => db.close());
  const plan = db.prepare(`EXPLAIN QUERY PLAN ${RECURRING_TX_SQL}`).all('2026-01-01').map((x) => x.detail).join('; ');
  assert.match(plan, /USING INDEX idx_tx_occurred/, plan);
  assert.ok(!/TEMP B-TREE/.test(plan), `不该再排一遍：${plan}`);
});

test('导入账单：已经自动记过的标成重复；还待确认的，导入进来就换成真的', async (t) => {
  const h = await home(t);
  await h.rule({ name: '翠湖物业', amountCents: 32000, nextOn: TODAY });
  await h.rule({ name: '国家电网', amountCents: 14800, amountVaries: true, nextOn: TODAY });
  const autos = Object.fromEntries((await h.auto()).map((x) => [x.merchant, x]));
  // 都是昨天的：自动记的在今天，光看「同一天同金额」查不出来。
  const line = ([merchant, yuan], i) => `${day(-1)} 18:0${i}:00,生活服务,${merchant},/,账单,支出,${yuan},余额,交易成功,A${i},,`;
  const csv = [
    '交易时间,交易分类,交易对方,对方账号,商品说明,收/支,金额,收/付款方式,交易状态,交易订单号,商家订单号,备注',
    ...[['翠湖物业', '320.00'], ['翠湖物业', '320.00'], ['国家电网', '261.00']].map(line),
  ].join('\n');
  const p = ok(await h.a.post('/import/preview', { filename: 'a.csv', data: Buffer.from(csv).toString('base64') }, h.auth), '预览');
  assert.deepEqual(p.rows.map((r) => [r.merchant, r.duplicateOf ?? null]), [
    ['翠湖物业', autos['翠湖物业'].id],
    ['翠湖物业', null],
    ['国家电网', null],
  ], '一笔自动的只配一行；待确认的那笔等着被换掉');

  const power = p.rows[2];
  const { transaction, replaced } = await h.record({
    clientId: power.clientId, source: 'import', merchant: power.merchant, amountCents: power.amountCents, occurredAt: power.occurredAt,
  });
  assert.equal(replaced.id, autos['国家电网'].id);
  assert.equal(transaction.status, 'confirmed');
  const kept = await h.record({ source: 'import', merchant: '翠湖物业', amountCents: 32000, occurredAt: at(TODAY, '18:00:00') });
  assert.equal(kept.replaced, undefined, '预览里没去掉勾，就是真要两笔');
});
