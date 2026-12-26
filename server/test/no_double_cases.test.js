'use strict';

// 同一笔钱只算一次、两笔钱一笔也不少：一行一种情形，左边依次发生了什么，右边账上最后是什么样。
// 先后顺序排遍的在 no_double_order.test.js；规则都在 src/lib/same_money.js，加规则先在这里加一行。

const { describe, test } = require('node:test');
const assert = require('node:assert/strict');

const { TODAY, DAY, TRANSFER, home, cases, eitherWay, anyOrder } = require('./scenes');
const { addDays, addPeriod } = require('../src/lib/perks_schema');

cases('一次付款，几家各说一遍：算一笔', [
  ...eitherWay('绑卡付款，支付宝和银行各推一条：钱从卡里走', (h) => h.支付宝(35, '面馆'), (h) => h.短信(35, '支付宝-面馆', { time: '12:05:20' }), '花 35，招行 -35'),
  ['银行自己又是短信又是 App', async (h) => {
    await h.支付宝(35, '面馆');
    await h.短信(35, '支付宝', { time: '12:05:20' });
    await h.招行(35, '', { time: '12:05:30' });
  }, '花 35，招行 -35'],
  ...eitherWay('妈妈的支付宝绑着我的卡，两个人的手机都响', (h) => h.支付宝(35, '面馆', { who: '妈妈' }), (h) => h.短信(35, '支付宝-面馆', { time: '12:05:20' }), '花 35，招行 -35'),
  ...eitherWay('亲情卡：妈妈付，我也收到一条', (h) => h.支付宝(35, '面馆', { who: '妈妈' }), (h) => h.支付宝(35, '亲情卡-面馆', { time: '12:05:20' }), '花 35，支付宝 -35'),
  ...eitherWay('银行短信只写了日子，第二天手机开了才收到', (h) => h.支付宝(35, '面馆', { time: '08:01:12' }), (h) => h.短信(35, '', { time: '12:00' }), '花 35，招行 -35'),
  ...eitherWay('零点前几秒付的款，微信过了零点才到，银行只写了前一天', (h) => h.微信(35, '面馆', { time: '00:00:03' }), (h) => h.短信(35, '财付通-面馆', { on: addDays(DAY, -1), time: '12:00' }), '花 35，招行 -35'),
  ...eitherWay('零点前几秒付的款，手机慢了几秒，银行只写了第二天', (h) => h.微信(35, '面馆', { on: addDays(DAY, -1), time: '23:59:55' }), (h) => h.短信(35, '财付通-面馆', { time: '12:00' }), '花 35，招行 -35'),
  ...anyOrder('零点前几秒付的款，微信、银行 App（只写前一天）、短信三家各说一遍', {
    微信: (h) => h.微信(35, '', { time: '00:00:03' }),
    银行App: (h) => h.招行(35, '财付通-面馆', { on: addDays(DAY, -1), time: '12:00' }),
    短信: (h) => h.短信(35, '', { time: '00:00:10', rawText: '您尾号1234的账户支出35.00元' }),
  }, '花 35，招行 -35'),
  ['零点后收到微信，前一天和当天各有只写日子的银行短信：先对当天的', async (h) => {
    const prev = await h.短信(35, '', { on: addDays(DAY, -1), time: '12:00' });
    const curr = await h.短信(35, '', { time: '12:00' });
    const wx = await h.微信(35, '', { time: '00:00:03' });
    assert.equal(wx.sameAs.id, curr.transaction.id);
    assert.notEqual(wx.sameAs.id, prev.transaction.id);
    await h.微信(35, '', { on: addDays(DAY, -1), time: '18:00' });
  }, '花 70，招行 -70'],
]);

/** 银行说的原话。`left` = 余额。没写几点的，存的是到手机的那一刻。 */
const spent = (yuan, { left, clock, via = '' } = {}) => ({
  rawText: `您尾号1234的账户${clock ? `${clock}` : ''}${via}支出${yuan}.00元${left ? `，余额${left}.00元` : ''}`,
});

cases('微信、银行 App、短信各说一遍，有快有慢：算一笔', [
  ...anyOrder('三条前后脚', {
    微信: (h) => h.微信(35, '面馆'), 银行App: (h) => h.招行(35, '财付通-面馆', { time: '12:05:20' }), 短信: (h) => h.短信(35, '', { time: '12:05:40', ...spent(35) }),
  }, '花 35，招行 -35'),
  ...anyOrder('短信过了七分钟才到，又没写几点', {
    微信: (h) => h.微信(35, ''), 银行App: (h) => h.招行(35, '', { time: '12:05:20', ...spent(35) }), 短信: (h) => h.短信(35, '', { time: '12:12', ...spent(35) }),
  }, '花 35，招行 -35'),
  ...eitherWay('过了二十分钟，银行写着走的是财付通', (h) => h.微信(35, '面馆'), (h) => h.短信(35, '', { time: '12:25', ...spent(35, { via: '财付通' }) }), '花 35，招行 -35'),
  ...eitherWay('过了二十分钟，数目不小', (h) => h.微信(350, '面馆'), (h) => h.短信(350, '', { time: '12:25', ...spent(350) }), '花 350，招行 -350'),
  ...eitherWay('银行写着几点付的，钱包那条手机联网了才到', (h) => h.短信(35, '', spent(35, { clock: '12:05' })), (h) => h.微信(35, '面馆', { time: '12:13' }), '花 35，招行 -35'),
]);

cases('隔了一会儿又付了一次，碰巧一样：算两笔', [
  ...anyOrder('同一家店买了两次，前后两分钟：银行两条的余额不一样', {
    微信一: (h) => h.微信(35, '面馆'), 短信一: (h) => h.短信(35, '', { time: '12:05:10', ...spent(35, { left: 965 }) }),
    微信二: (h) => h.微信(35, '面馆', { time: '12:07' }), 短信二: (h) => h.短信(35, '', { time: '12:07:10', ...spent(35, { left: 930 }) }),
  }, '花 70，招行 -70'),
  ['十分钟里买了两次，短信都晚到、都没写几点：各归各的', async (h) => {
    await h.微信(35, '面馆');
    await h.微信(35, '面馆', { time: '12:10' });
    await h.短信(35, '', { time: '12:12', ...spent(35) });
    await h.短信(35, '', { time: '12:14', ...spent(35) });
  }, '花 70，招行 -70'],
  ...eitherWay('两家店各付了一次，短信晚到了几分钟：照店名对，不照谁近', async (h) => {
    await h.微信(35, '面馆');
    await h.微信(35, '便利店', { time: '12:07' });
  }, async (h) => {
    await h.短信(35, '财付通-面馆', { time: '12:09', ...spent(35) });
    await h.短信(35, '财付通-便利店', { time: '12:09:30', ...spent(35) });
  }, '花 70，招行 -70'),
  ['银行写着 12:12 付的，微信 12:05 就到了：不会是它', async (h) => {
    await h.微信(35, '面馆');
    await h.短信(35, '', { time: '12:12', ...spent(35, { clock: '12:12' }) });
  }, '花 70，招行 -35，微信 -35'],
  ['晚到的那条写着另一家店', async (h) => { await h.微信(35, '面馆'); await h.短信(35, '财付通-便利店', { time: '12:12' }); }, '花 70，招行 -35，微信 -35'],
  ['早上微信坐地铁，二十分钟后刷卡买早饭', async (h) => {
    await h.微信(4, '', { time: '08:01' });
    await h.短信(4, '', { time: '08:21', ...spent(4) });
  }, '花 8，招行 -4，微信 -4'],
  ['支付宝坐地铁，八分钟后云闪付又坐一次：两个钱包', async (h) => {
    await h.支付宝(4, '', { time: '08:01' });
    await h.招行(4, '', { time: '08:09', sourceApp: 'com.unionpay' });
  }, '花 8，招行 -4，支付宝 -4'],
  ...eitherWay('零点过后十几分钟的付款，不会合到前一天只写日子的短信', (h) => h.微信(35, '面馆', { time: '00:15:00' }), (h) => h.短信(35, '财付通-面馆', { on: addDays(DAY, -1), time: '12:00' }), '花 70，招行 -35，微信 -35'),
  ...eitherWay('零点后原文写明了 00:08 付的款，不会合到前一天只写日子的短信', (h) => h.招行(35, '面馆', { time: '00:08:00', ...spent(35, { clock: '00:08' }) }), (h) => h.短信(35, '面馆', { on: addDays(DAY, -1), time: '12:00' }), '花 70，招行 -70'),
]);

/** 手机认得两条是不同的通知：同一个应用又弹了一条，不是前面那条。 */
const mine = (id, extra = {}) => ({ clientId: id, ...extra });
cases('同一台手机上，同一个应用弹了两条不同的通知：两次付款', [
  ['三分钟里连付三次，短信隔了几分钟才陆续到、什么都没写：先到的归最早那笔，一条也不剩', async (h) => {
    const ids = [];
    const say = async (who, time, extra) => {
      const others = ids.filter((id) => id.startsWith(who));
      ids.push(`${who}${ids.length}`);
      await h[who](15, '', mine(ids.at(-1), { time, apartFrom: others, ...extra }));
    };
    for (const time of ['12:05', '12:07:10', '12:07:40']) await say('微信', time);
    for (const time of ['12:11', '12:14:40', '12:15:30']) await say('短信', time, spent(15));
  }, '花 45，招行 -45'],
  ['给两个人买票，两分钟里各付 2 块', async (h) => {
    await h.微信(2, '地铁', mine('a1'));
    await h.微信(2, '地铁', mine('a2', { time: '12:06', apartFrom: ['a1'] }));
  }, '花 4，微信 -4'],
  ...anyOrder('银行也各推了一条', {
    微信一: (h) => h.微信(2, '地铁', mine('a1')), 微信二: (h) => h.微信(2, '地铁', mine('a2', { time: '12:06', apartFrom: ['a1'] })),
    短信一: (h) => h.短信(2, '', mine('b1', { time: '12:05:10' })), 短信二: (h) => h.短信(2, '', mine('b2', { time: '12:06:10', apartFrom: ['b1'] })),
  }, '花 4，招行 -4').filter(([name]) => name.indexOf('微信一') < name.indexOf('微信二') && name.indexOf('短信一') < name.indexOf('短信二')),
  ['没这么说的，照旧当成一笔：两台手机登着同一个微信', async (h) => {
    await h.微信(2, '地铁', mine('a1'));
    await h.微信(2, '地铁', mine('z1', { time: '12:05:03' }));
  }, '花 2，微信 -2'],
]);

/** 微信只说付了、没说多少。 */
const untold = (extra) => (h) => h.微信(0, '', { rawText: '微信支付 微信支付凭证', ...extra });
cases('通知里没写金额：先记下，等银行那条说、等人补，补上才算数', [
  ...anyOrder('银行 App、短信都说了数目', {
    微信: untold(), 银行App: (h) => h.招行(35, '财付通-面馆', { time: '12:05:20' }), 短信: (h) => h.短信(35, '', { time: '12:05:40', ...spent(35) }),
  }, '花 35，招行 -35'),
  ...eitherWay('银行晚到，写着走的是财付通', untold(), (h) => h.短信(35, '', { time: '12:12', ...spent(35, { via: '财付通' }) }), '花 35，招行 -35'),
  ...eitherWay('同一刻，银行说的是支付宝那笔：不是它', untold(), (h) => h.短信(35, '支付宝-面馆', { time: '12:05:20' }), '花 35，待确认 1，招行 -35'),
  ...eitherWay('晚到的那条没说走哪个钱包：说不准，留着问', untold(), (h) => h.短信(35, '', { time: '12:12', ...spent(35) }), '花 35，待确认 1，招行 -35'),
  ['微信折叠的那条和单独的那条，都没写', async (h) => { await untold()(h); await untold({ time: '12:05:05', rawText: '微信 [2条]微信支付: 微信支付凭证' })(h); }, '待确认 1'],
  ['微信自己随后又推了一条写了数目的', async (h) => { await untold()(h); await h.微信(35, '面馆', { time: '12:05:05' }); }, '花 35，微信 -35'],
  ...eitherWay('三分钟里付了两次，微信都没写数目，银行都说了', async (h) => {
    await untold()(h);
    await h.短信(16, '', { time: '12:05:10', ...spent(16) });
  }, async (h) => {
    await untold({ time: '12:07' })(h);
    await h.短信(25, '', { time: '12:07:10', ...spent(25) });
  }, '花 41，招行 -41'),
  ['微信把两次付款都折叠了：单独的那条没写，折叠的那条写了', async (h) => {
    await untold(mine('a1'))(h);
    await h.微信(16, '', mine('s1', { time: '12:05:01' }));
    await untold(mine('a2', { time: '12:06', rawText: '微信 [2条]微信支付: 微信支付凭证', apartFrom: ['a1'] }))(h);
    await h.微信(25, '', mine('s2', { time: '12:06:01' }));
  }, '花 41，微信 -41'],
  ['…… 折叠的那条先到', async (h) => {
    await h.微信(16, '', mine('s1'));
    await untold(mine('a1', { time: '12:05:01' }))(h);
    await h.微信(25, '', mine('s2', { time: '12:06' }));
    await untold(mine('a2', { time: '12:06:01', rawText: '微信 [2条]微信支付: 微信支付凭证', apartFrom: ['a1'] }))(h);
  }, '花 41，微信 -41'],
  ['没补金额就点「正确」、点 ✓：不收', async (h) => {
    const { transaction } = await untold()(h);
    const r = await h.a.post(`/transactions/${transaction.id}/confirm`, {}, h.auth);
    assert.equal(r.status, 409);
    assert.equal(r.json.error.code, 'needs_amount');
    assert.match(r.json.error.message, /没写金额/);
  }, '待确认 1'],
  ['手机上当成已入账发过来的，也得等人补', untold({ status: 'confirmed' }), '待确认 1'],
  ['和别的一起「全部确认」：它留着', async (h) => {
    const ids = [await untold()(h), await h.支付宝(35, '面馆', { time: '13:00', status: 'pending' })].map((r) => r.transaction.id);
    await h.post('/transactions/bulk', { ids, patch: { status: 'confirmed' } });
  }, '花 35，待确认 1，支付宝 -35'],
  ['只挑了类别：类别记下，还是等金额', async (h) => { await h.改(await untold()(h), { categoryId: h.cat('餐饮'), status: 'confirmed' }); }, '待确认 1'],
  ['在通知上回了个数', async (h) => { await h.改(await untold()(h), { amountCents: 3500, status: 'confirmed' }); }, '花 35，微信 -35'],
  ['人补了，银行晚上才传上来', async (h) => {
    await h.改(await untold()(h), { amountCents: 3500, status: 'confirmed' });
    await h.短信(35, '财付通-面馆', { time: '12:05:20' });
  }, '花 35，招行 -35'],
  ['月底导微信账单，数目从账单上来', async (h) => {
    await untold()(h);
    await h.post('/transactions/batch', { items: [{
      type: 'expense', amountCents: 3500, merchant: '面馆', accountId: h.acc.招行, occurredAt: `${DAY}T12:05:03+08:00`, source: 'import', sourceApp: '微信', clientId: 'imp-1',
    }] });
  }, '花 35，招行 -35'],
]);

/** 银行短信写着一张账本里没有的卡。 */
const unlistedCard = (yuan) => ({ accountId: null, rawText: `您尾号5678的储蓄卡支出${yuan}.00元` });
/** 没写金额的那条，人补上了 35 块。 */
const fill = (h, r, extra) => h.改(r, { amountCents: 3500, status: 'confirmed', ...extra });
cases('没写金额的，人补上了数目：早就在账上的是同一笔，别又算一遍', [
  ['短信晚到、没说走哪个钱包，单独记着了', async (h) => {
    const r = await untold()(h);
    await h.短信(35, '', { time: '12:12:10', ...spent(35, { left: 900 }) });
    await fill(h, r);
  }, '花 35，招行 -35'],
  ['…… 短信那条还等人确认：补的时候说准了，一起算数', async (h) => {
    const r = await untold()(h);
    await h.短信(35, '', { time: '12:12:10', status: 'pending', ...spent(35) });
    await fill(h, r);
  }, '花 35，招行 -35'],
  ['…… 补的时候没顺手确认：短信那条本来算数，不能补没了', async (h) => {
    const r = await untold()(h);
    await h.短信(35, '', { time: '12:12:10', ...spent(35) });
    await h.改(r, { amountCents: 3500 });
  }, '花 35，招行 -35'],
  ['…… 短信那条人早就归好类了：留着人改过的那条', async (h) => {
    const r = await untold()(h);
    const bank = await h.短信(35, '', { time: '12:12:10', ...spent(35) });
    await h.改(bank, { categoryId: h.cat('餐饮') });
    await fill(h, r, { categoryId: h.cat('购物') });
    const live = (await h.get('/transactions?status=confirmed')).items;
    assert.deepEqual(live.map((x) => [x.id, x.categoryId]), [[bank.transaction.id, h.cat('餐饮')]]);
  }, '花 35，招行 -35'],
  ['…… 店名、类别从短信那条补上来，人这次挑的听人的', async (h) => {
    const [one, two] = [await untold()(h), await untold({ time: '18:00' })(h)];
    await h.短信(35, '老王面馆', { time: '12:12:10', categoryId: h.cat('餐饮'), ...spent(35) });
    await h.短信(35, '老王面馆', { time: '18:07:10', categoryId: h.cat('餐饮'), ...spent(35) });
    await fill(h, one);
    await fill(h, two, { categoryId: h.cat('购物') });
    const live = (await h.get('/transactions?status=confirmed')).items;
    assert.deepEqual(live.map((x) => [x.id, x.merchant, x.categoryId]),
      [[two.transaction.id, '老王面馆', h.cat('购物')], [one.transaction.id, '老王面馆', h.cat('餐饮')]]);
  }, '花 70，招行 -70'],
  ...eitherWay('自己手记过一笔', untold(), (h) => h.手记(35, '面馆', { account: '微信' }), '花 35，微信 -35')
    .map(([name, steps, want]) => [name, async (h) => { await steps(h); await fill(h, { transaction: (await h.get('/transactions?status=pending')).items[0] }); }, want]),
  ['周期账单到日子已经记了：类别照它的，这一期还是它的', async (h) => {
    const { id } = await h.周期('话费', 199, { categoryId: h.cat('通讯') });
    const r = await untold()(h);
    await fill(h, r, { amountCents: 19900 });
    const { transaction, recurringId } = await h.get(`/transactions/${r.transaction.id}`);
    assert.deepEqual([transaction.categoryId, transaction.merchant, recurringId], [h.cat('通讯'), '话费', id]);
  }, '花 199，招行 -199'],
  ['…… 备注、类别人先写好了：听人的', async (h) => {
    await h.周期('话费', 199, { categoryId: h.cat('通讯'), note: '套餐' });
    const r = await untold()(h);
    await h.改(r, { note: '给妈妈充的', categoryId: h.cat('购物') });
    await fill(h, r, { amountCents: 19900 });
    const { transaction } = await h.get(`/transactions/${r.transaction.id}`);
    assert.deepEqual([transaction.categoryId, transaction.note], [h.cat('购物'), '给妈妈充的']);
  }, '花 199，招行 -199'],
  ['登记物品的时候顺带记了', async (h) => { const r = await untold()(h); await h.登记('耳机', 35); await fill(h, r); }, '花 35，招行 -35'],
  ['微信账单先导进来了，通知后来才传上来', async (h) => {
    await h.手记(35, '面馆', { source: 'import', sourceApp: '微信', time: '12:05:03' });
    await fill(h, await untold()(h));
  }, '花 35，招行 -35'],
  ['数目不一样的：各是各的', async (h) => {
    const r = await untold()(h);
    await h.短信(36, '', { time: '12:12:10', ...spent(36) });
    await h.手记(34, '面馆', { account: '微信' });
    await fill(h, r);
  }, '花 105，招行 -36，微信 -69'],
  ['合错了：点「都留着」分得开', async (h) => {
    const r = await untold()(h);
    const bank = await h.短信(35, '', { time: '12:12:10', ...spent(35) });
    const done = await fill(h, r);
    assert.equal(done.replaced.id, bank.transaction.id);
    await h.都留着(bank);
  }, '花 70，招行 -70'],
  ['合到手记的那笔上了：也说一声，也分得开', async (h) => {
    const r = await untold()(h);
    const typed = await h.手记(35, '面馆', { account: '微信' });
    const done = await fill(h, r);
    assert.deepEqual([done.duplicate, done.sameAs.id], [true, typed.transaction.id]);
    await h.都留着(r);
  }, '花 70，微信 -70'],
  ['补过数目以后再改别的：不再对第二遍', async (h) => {
    const r = await untold()(h);
    const bank = await h.短信(35, '', { time: '12:12:10', ...spent(35) });
    await fill(h, r);
    await h.都留着(bank);
    await h.改(r, { note: '面' });
  }, '花 70，招行 -70'],
]);

cases('前后脚付了两次，有一次没写金额：各归各的', [
  ['写了数目的那次银行也说了：归数目对得上的，没写的留着问', async (h) => {
    await untold(mine('a1'))(h);
    await h.微信(25, '', mine('a2', { time: '12:06:03', apartFrom: ['a1'] }));
    await h.短信(25, '', { time: '12:06:08', ...spent(25, { via: '财付通' }) });
  }, '花 25，待确认 1，招行 -25'],
  ['写了数目的那次是支付宝付的：微信那条不能跟着没了', async (h) => {
    await untold()(h);
    await h.支付宝(25, '', { time: '12:06:03' });
    await h.短信(25, '', { time: '12:06:08', ...spent(25, { left: 960 }) });
  }, '花 25，待确认 1，招行 -25'],
  ['支付宝付的那次早几分钟，短信晚到', async (h) => {
    await h.支付宝(25, '', { time: '12:01' });
    await untold()(h);
    await h.短信(25, '', { time: '12:06:30', ...spent(25) });
  }, '花 25，待确认 1，招行 -25'],
  ['人先归了类，银行才说多少：数目补上，类别听人的', async (h) => {
    const r = await untold()(h);
    await h.改(r, { categoryId: h.cat('餐饮') });
    await h.短信(35, '财付通-便利店', { time: '12:05:20', categoryId: h.cat('购物'), ...spent(35, { via: '财付通' }) });
    const { transaction } = await h.get(`/transactions/${r.transaction.id}`);
    assert.deepEqual([transaction.amountCents, transaction.categoryId, transaction.status], [3500, h.cat('餐饮'), 'pending']);
    await h.点正确(r);
  }, '花 35，招行 -35'],
]);

cases('留着的那笔删了：顶上来的要是没写金额，还得问', [
  ['账单里那行删了', async (h) => {
    await untold()(h);
    await h.删(await h.手记(35, '面馆', { source: 'import', sourceApp: '微信', time: '12:05:03' }));
  }, '待确认 1'],
  ['…… 又放回来：还是一笔', async (h) => {
    await untold()(h);
    const bill = await h.手记(35, '面馆', { source: 'import', sourceApp: '微信', time: '12:05:03' });
    await h.删(bill);
    await h.都留着(bill);
  }, '花 35，招行 -35'],
  ['手记的删了：银行说了数目的那条顶上，不是没写的那条', async (h) => {
    await h.短信(35, '', unlistedCard(35));
    await untold({ time: '12:05:10' })(h);
    await h.删(await h.手记(35, '面馆', { account: '微信' }));
  }, '花 35'],
]);

cases('银行 App 和短信都写着余额：付过钱余额一定变，写得一样的就是同一笔', [
  ['隔五分钟又付了一样的钱，短信都晚了几分钟才到：照余额对，不照谁近', async (h) => {
    await h.支付宝(36, '');
    await h.招行(36, '', { time: '12:06', ...spent(36, { left: 964 }) });
    await h.支付宝(36, '', { time: '12:10' });
    await h.招行(36, '', { time: '12:10:20', ...spent(36, { left: 928 }) });
    await h.短信(36, '', { time: '12:11:40', ...spent(36, { left: 964 }) });
    await h.短信(36, '', { time: '12:17:45', ...spent(36, { left: 928 }) });
  }, '花 72，招行 -72'],
  ...eitherWay('手机断了二十分钟网，银行 App 后来才推', (h) => h.短信(35, '', spent(35, { left: 965 })), (h) => h.招行(35, '', { time: '12:25', ...spent(35, { left: 965 }) }), '花 35，招行 -35'),
  ...eitherWay('有的银行把余额写成「结余」，一样认', ...['短信', '招行'].map((from, i) => (h) => h[from](35, '', {
    time: i ? '12:25' : '12:05', rawText: '您尾号1234的账户支出35.00元，结余965.00元',
  })), '花 35，招行 -35'),
  ...eitherWay('余额都是 0：钱放在理财里、用多少转多少的卡，付几次都是 0，说不准', (h) => h.短信(35, '', spent(35, { left: '0' })), (h) => h.招行(35, '', { time: '12:25', ...spent(35, { left: '0' }) }), '花 70，招行 -70'),
  ['买了、退了、又买了，余额又回到那个数：是两笔', async (h) => {
    await h.招行(35, '', spent(35, { left: 965 }));
    await h.短信(35, '', { time: '12:05:10', ...spent(35, { left: 965 }) });
    await h.招行(35, '', { time: '12:12', type: 'income', rawText: '您尾号1234的账户收到退款35.00元，余额1000.00元' });
    await h.招行(35, '', { time: '12:20', ...spent(35, { left: 965 }) });
    await h.短信(35, '', { time: '12:20:10', ...spent(35, { left: 965 }) });
  }, '花 70，收 35，招行 -35'],
]);

cases('手机断了几分钟网：短信先到，微信（单独的没写数目、折叠的写了）后来才一起到', [
  ...['', '财付通'].flatMap((via) => anyOrder(`付了一次，短信${via ? '写着走的是财付通' : '没说走哪个钱包'}`, {
    单独的: untold({ time: '12:10' }), 折叠的: (h) => h.微信(35, '', { time: '12:10:02' }), 银行App: (h) => h.招行(35, '', { time: '12:10:01', ...spent(35) }),
  }, '花 35，招行 -35').map(([name, steps, want]) => [name, async (h) => { await h.短信(35, '', spent(35, { via })); await steps(h); }, want])),
  ...['', '财付通'].flatMap((via) => anyOrder(`付了两次，短信${via ? '写着走的是财付通' : '没说走哪个钱包'}`, {
    单独一: untold(mine('a1', { time: '12:10' })), 折叠一: (h) => h.微信(35, '', mine('s1', { time: '12:10:02' })),
    单独二: untold(mine('a2', { time: '12:10:01', rawText: '微信 [2条]微信支付: 微信支付凭证', apartFrom: ['a1'] })), 折叠二: (h) => h.微信(35, '', mine('s2', { time: '12:10:03', apartFrom: ['s1'] })),
  }, '花 70，招行 -70').filter(([name]) => name.indexOf('单独一') < name.indexOf('单独二') && name.indexOf('折叠一') < name.indexOf('折叠二'))
    .map(([name, steps, want]) => [name, async (h) => {
      await h.短信(35, '', { time: '12:03', ...spent(35, { via, left: 965 }) });
      await h.短信(35, '', { time: '12:06', ...spent(35, { via, left: 930 }) });
      await steps(h);
    }, want])),
]);

cases('两次付款，碰巧一样：算两笔', [
  ['一起坐地铁，两个人各付 4 块', async (h) => { await h.支付宝(4, '地铁'); await h.支付宝(4, '地铁', { who: '妈妈', time: '12:05:20' }); }, '花 8，支付宝 -8'],
  ['两分钟里进了两家店，一样的价', async (h) => { await h.支付宝(35, '星巴克'); await h.支付宝(35, '麦当劳', { time: '12:07' }); }, '花 70，支付宝 -70'],
  ['一条是支付宝付的、一条是微信付的', async (h) => { await h.短信(35, '支付宝-面馆'); await h.短信(35, '财付通-便利店', { time: '12:06' }); }, '花 70，招行 -70'],
  ['一天坐两趟地铁，银行短信都只写了日子', async (h) => {
    await h.支付宝(4, '地铁', { time: '08:01:12' });
    await h.支付宝(4, '地铁', { time: '18:40:09' });
    await h.短信(4, '', { time: '12:00' });
    await h.短信(4, '', { time: '12:00' });
  }, '花 8，招行 -8'],
  ['优惠了 5 块的那单，和一分钟后真花的 5 块', async (h) => {
    await h.支付宝(35, '面馆', { rawText: '付款成功 35.00元，已优惠5.00元' });
    await h.支付宝(5, '便利店', { time: '12:06' });
  }, '花 40，支付宝 -40'],
]);

/** App 看出是「转账」「还款」的，都先等人确认。 */
const moving = (rawText, extra) => ({ status: 'pending', note: TRANSFER, rawText, ...extra });
cases('同一刻的两条，各知道一点：不看谁先到', [
  ...eitherWay('还花呗：支付宝说是还款，银行只说扣了款', (h) => h.短信(500, '支付宝', { rawText: '支出500.00元（支付宝）' }),
    (h) => h.支付宝(500, '', moving('花呗还款成功500.00元')), '待确认 1'),
  ...eitherWay('银行只写了「转账支出」，微信说得清是付款', (h) => h.短信(35, '', moving('转账支出35.00元')),
    (h) => h.微信(35, '面馆', { time: '12:05:20', rawText: '微信支付 付款成功35.00元' }), '花 35，招行 -35'),
  ['先到的没写哪家店、等人确认；后到的认出来了，就不用再问', async (h) => {
    await h.支付宝(183, '', { status: 'pending' });
    await h.短信(183, '海底捞', { time: '12:05:20', categoryId: h.cat('餐饮') });
    const [row] = (await h.get('/transactions?status=confirmed')).items;
    assert.deepEqual([row.merchant, row.categoryId], ['海底捞', h.cat('餐饮')]);
  }, '花 183，招行 -183'],
  ['点过「正确」只是说数目对：还花呗还是要问一声', async (h) => { await h.点正确(await h.短信(500, '支付宝')); await h.支付宝(500, '', moving('花呗还款成功500.00元')); }, '待确认 1'],
  ['人改过的听人的：归了类，就是花掉的', async (h) => {
    await h.改(await h.短信(500, '支付宝'), { categoryId: h.cat('餐饮') });
    await h.支付宝(500, '', moving('花呗还款成功500.00元'));
  }, '花 500，招行 -500'],
]);

const refund = (on, extra) => ({ type: 'income', on, rawText: '退款35.00元', ...extra });
cases('退款：钱包当场说，银行过几天才入账', [
  ...eitherWay('算一次，钱在卡上', (h) => h.支付宝(35, '', refund(addDays(DAY, -3))), (h) => h.短信(35, '', refund(DAY)), '收 35，招行 35'),
  ['同一个应用又说了一次，是另一笔', async (h) => { await h.支付宝(35, '', refund(addDays(DAY, -3))); await h.支付宝(35, '', refund(DAY)); }, '收 70，支付宝 70'],
  ['一笔退在支付宝，一笔退在微信', async (h) => { await h.支付宝(35, '', refund(addDays(DAY, -1))); await h.微信(35, '', refund(DAY)); }, '收 70，支付宝 35，微信 35'],
  ['进账没写是退款的，不是它', async (h) => { await h.支付宝(35, '', refund(addDays(DAY, -1))); await h.短信(35, '', { type: 'income' }); }, '收 70，招行 35，支付宝 35'],
]);

cases('自己的钱挪了个地方：不算花、不算收', [
  ...eitherWay('微信提现，第二天才到卡上', (h) => h.微信(1000, '', moving('零钱提现1000.00元', { on: addDays(DAY, -1), account: '微信' })),
    (h) => h.短信(1000, '', moving('财付通提现到账1000.00元', { type: 'income' })), '招行 1000，微信 -1000'),
  ['还信用卡，隔了一天才入账', async (h) => {
    await h.短信(5000, '', moving('信用卡还款支出5000.00元', { on: addDays(DAY, -1) }));
    await h.短信(5000, '', moving('信用卡还款入账5000.00元', { type: 'income', account: '信用卡' }));
  }, '招行 -5000，信用卡 5000'],
  ['碰巧一样的一笔还款、一笔提现，不能拼成一笔', async (h) => {
    await h.短信(1000, '', moving('信用卡还款支出1000.00元', { on: addDays(DAY, -1) }));
    await h.短信(1000, '', moving('提现到账1000.00元', { type: 'income', account: '建行' }));
  }, '待确认 2'],
]);

const owed = (h) => h.短信(5000, '', moving('信用卡还款支出5000.00元'));
/** 说完以后，那条系统写的「疑似转账」也该没了。 */
const settled = async (h, r, body) => {
  const { transaction } = await h.改(r, { ...body, status: 'confirmed' });
  assert.equal(transaction.note, '', '「疑似转账，请确认类型」不该还挂在已经确认的账上');
};
cases('「疑似转账」光说一句「对」不算数：当成花掉的，还信用卡就把消费又算了一遍', [
  ['点「正确」、点 ✓：不收，请人点开选', async (h) => {
    const { transaction } = await owed(h);
    const r = await h.a.post(`/transactions/${transaction.id}/confirm`, {}, h.auth);
    assert.equal(r.status, 409);
    assert.equal(r.json.error.code, 'needs_type');
    assert.match(r.json.error.message, /像是转账.*花掉了/);
  }, '待确认 1'],
  ['手机上入账门槛拉到最低，直接当支出记过来：还是等人选', async (h) => { await h.短信(5000, '', moving('信用卡还款支出5000.00元', { status: 'confirmed' })); }, '待确认 1'],
  ['和别的一起「全部确认」：别的确认，它留着', async (h) => {
    const ids = [await owed(h), await h.支付宝(35, '面馆', { status: 'pending' })].map((r) => r.transaction.id);
    await h.post('/transactions/bulk', { ids, patch: { status: 'confirmed' } });
  }, '花 35，待确认 1，支付宝 -35'],
  ['在通知上只回了一句备注：备注记下，还是要选', async (h) => { await h.改(await owed(h), { note: '这个月的', status: 'confirmed' }); }, '待确认 1'],
  ['说是花掉了', async (h) => settled(h, await owed(h), { type: 'expense' }), '花 5000，招行 -5000'],
  ['挑了个类别，也就是花掉了', async (h) => settled(h, await owed(h), { categoryId: h.cat('餐饮') }), '花 5000，招行 -5000'],
  ['选了转到信用卡', async (h) => settled(h, await owed(h), {
    type: 'transfer', accountId: h.acc.招行, toAccountId: h.acc.信用卡, fundId: null, toFundId: null,
  }), '招行 -5000，信用卡 5000'],
  ['提现到账选了从微信来：钱是进来的', async (h) => settled(h, await h.短信(1000, '', moving('财付通提现到账1000.00元', { type: 'income' })), {
    type: 'transfer', accountId: h.acc.微信, toAccountId: h.acc.招行, fundId: null, toFundId: null,
  }), '招行 1000，微信 -1000'],
  ['自己手记过还信用卡了，又点了「两笔都留」：通知那条回到待确认，不是又花了一笔', async (h) => {
    const caught = await owed(h);
    await h.手记(5000, '', { type: 'transfer', toAccountId: h.acc.信用卡, time: '12:06' });
    await h.都留着(caught);
  }, '待确认 1，招行 -5000，信用卡 5000'],
  ['银行说「转账支出」，其实是买了手机：登记物品就是选过了', async (h) => {
    const { transaction } = await h.短信(5999, '', moving('转账支出5999.00元'));
    await h.登记('手机', 5999);
    assert.equal((await h.get(`/transactions/${transaction.id}`)).transaction.note, '手机');
  }, '花 5999，招行 -5999'],
]);

cases('抓到以后，人把数目改了（AA 只算自己那份）', [
  ['月底导账单，原来那个数认得出', async (h) => {
    await h.改(await h.支付宝(70, '火锅店', { rawText: '付款成功 ¥70.00 火锅店' }), { amountCents: 3500 });
    assert.equal(await h.账单([`${DAY} 12:05:03`, '支出', 70, '火锅店', '招商银行储蓄卡(1234)']), 1);
  }, '花 35，招行 -35'],
  ['银行的短信晚上才传上来', async (h) => {
    await h.改(await h.支付宝(70, '火锅店', { rawText: '付款成功 ¥70.00 火锅店' }), { amountCents: 3500 });
    await h.短信(70, '支付宝', { time: '12:05:20' });
  }, '花 35，招行 -35'],
]);

/** 每月固定进账只收 1–28 号，到账日也不能比今天晚。 */
const PAYDAY = Math.min(28, Number(TODAY.slice(8)));
const PAID_ON = `${TODAY.slice(0, 7)}-${String(PAYDAY).padStart(2, '0')}`;
const paidMonthly = (h, name, yuan) => h.post('/funds', { name, monthlyIncomeCents: yuan * 100, incomeAccountId: h.acc.招行, incomeDay: PAYDAY });

cases('付完款自己又手记了一遍', [
  ['刚付完就记：名字怎么写都算', async (h) => { await h.短信(35, '某某餐饮管理有限公司'); await h.手记(35, '老王面馆'); }, '花 35，招行 -35'],
  ['手记在先，通知晚上才传上来', async (h) => { await h.手记(35, '老王面馆'); await h.支付宝(35, '某某餐饮管理有限公司'); }, '花 35，招行 -35'],
  ['晚上才想起来记中午那顿，归在同一类', async (h) => {
    await h.支付宝(35, '老王面馆', { categoryId: h.cat('餐饮') });
    await h.手记(35, '', { time: '20:30', categoryId: h.cat('餐饮') });
  }, '花 35，招行 -35'],
  ['妈妈晚上记的 35 块，是妈妈自己那顿', async (h) => {
    await h.支付宝(35, '老王面馆', { categoryId: h.cat('餐饮') });
    await h.手记(35, '', { who: '妈妈', time: '20:30', categoryId: h.cat('餐饮') });
  }, '花 70，招行 -35，支付宝 -35'],
  ['写的是招牌，通知里是公司全名，数目带零头', async (h) => { await h.短信(358.5, '某某餐饮管理有限公司'); await h.手记(358.5, '海底捞', { time: '20:30' }); }, '花 358.5，招行 -358.5'],
  ['名字不一样，数目又整，还隔了半天：两笔', async (h) => { await h.短信(200, '中石化'); await h.手记(200, '理发店', { time: '20:30' }); }, '花 400，招行 -400'],
  ['亲手选了现金：不是支付宝那笔', async (h) => { await h.支付宝(35, '面馆'); await h.手记(35, '', { account: '现金' }); }, '花 70，支付宝 -35，现金 -35'],
  ['亲手选了微信：不是支付宝那笔', async (h) => { await h.支付宝(35, '面馆'); await h.手记(35, '', { account: '微信' }); }, '花 70，支付宝 -35，微信 -35'],
  ['自己的两张卡互转，两边都推了，又手记一遍', async (h) => {
    await h.短信(3000, '', moving('转账支出3000.00元'));
    await h.短信(3000, '', { type: 'income', account: '建行', time: '12:05:30' });
    await h.手记(3000, '', { type: 'transfer', toAccountId: h.acc.建行 });
  }, '招行 -3000，建行 3000'],
]);

/** 抓到一笔，再手记一遍把它替下。回 [抓到的, 手记的]。 */
const typedOver = async (h) => [await h.支付宝(35, '面馆'), await h.手记(35, '午饭')];
cases('合成一笔以后，再点来点去', [
  ['点旧通知上的「正确」：说的是这笔钱，不会又扣一遍', async (h) => { const [caught] = await typedOver(h); await h.点正确(caught); }, '花 35，招行 -35'],
  ['点旧通知上的「修改」换了个类别', async (h) => {
    const [caught] = await typedOver(h);
    await h.改(caught, { categoryId: h.cat('餐饮'), status: 'confirmed', followDuplicate: true });
    assert.equal((await h.get('/transactions?status=confirmed')).items[0].categoryId, h.cat('餐饮'));
  }, '花 35，招行 -35'],
  ['一起选中「确认」：重复的还是重复', async (h) => {
    const [caught, mine] = await typedOver(h);
    await h.post('/transactions/bulk', { ids: [caught, mine].map((r) => r.transaction.id), patch: { status: 'confirmed' } });
  }, '花 35，招行 -35'],
  ['删掉手记的：钱是真付过的，抓到的那条回来', async (h) => { const [, mine] = await typedOver(h); await h.删(mine); }, '花 35，支付宝 -35'],
  ['手记的作废了，也一样', async (h) => { const [, mine] = await typedOver(h); await h.作废(mine); }, '花 35，支付宝 -35'],
  ['删了又撤销：还是一笔', async (h) => { const [, mine] = await typedOver(h); await h.删(mine); await h.都留着(mine); }, '花 35，招行 -35'],
  ['点「两笔都留」', async (h) => { const [, mine] = await typedOver(h); await h.都留着(mine.replaced); }, '花 70，招行 -35，支付宝 -35'],
  ['说了「不是重复」，就是单独的一笔：删掉另一笔、又撤销', async (h) => {
    const one = await h.招行(35, '面馆');
    const two = await h.支付宝(35, '面馆', { time: '12:05:40' });
    await h.改(two, { status: 'confirmed' });
    assert.equal(await h.看账(), '花 70，招行 -35，支付宝 -35');
    await h.删(one);
    assert.equal(await h.看账(), '花 35，支付宝 -35');
    await h.都留着(one);
  }, '花 70，招行 -35，支付宝 -35'],
  ['只改了个备注，猜的账户还是猜的：再登记物品认得出', async (h) => {
    await h.改(await h.微信(5200, '京东'), { note: '新手机', accountId: h.acc.微信 });
    await h.登记('手机', 5200);
  }, '花 5200，招行 -5200'],
]);

/** 登记物品顺带记了一笔，自己又手记一遍。 */
const typedAgain = async (h) => {
  const asset = await h.登记('洗衣机', 3999);
  const mine = await h.手记(3999, '京东');
  assert.deepEqual([mine.duplicate, mine.sameAs.name], [true, '洗衣机']);
  return { asset: { transaction: { id: asset.asset.transactionId } }, mine };
};
cases('登记物品、卖旧物的时候顺带记过了', [
  ['又手记一遍：不再记，说一声是哪笔', typedAgain, '花 3999，招行 -3999'],
  ['又手记一遍，还选了「每月重复」：照留下的那笔建', async (h) => {
    const { asset, mine } = await typedAgain(h);
    const { recurring } = await h.post('/recurring', { transactionId: mine.transaction.id });
    assert.equal(recurring.nextOn, addPeriod(DAY, 'month', 1));
    assert.equal((await h.get(`/transactions/${asset.transaction.id}`)).recurringId, recurring.id);
  }, '花 3999，招行 -3999'],
  ['点「两笔都留」', async (h) => { await h.都留着((await typedAgain(h)).mine); }, '花 7998，招行 -7998'],
  ['把登记时记的那笔删了：手记的顶上', async (h) => { await h.删((await typedAgain(h)).asset); }, '花 3999，招行 -3999'],
  ['再手记第二遍：真是另一笔', async (h) => { await typedAgain(h); await h.手记(3999, '京东', { time: '19:00' }); }, '花 7998，招行 -7998'],
  ['付款在支付宝抓到了，登记时选的是招行', async (h) => { await h.支付宝(5200, '京东'); await h.登记('手机', 5200); }, '花 5200，招行 -5200'],
  ['登记填的是后天，通知是当天的', async (h) => { await h.支付宝(5200, '京东', { on: addDays(DAY, -2) }); await h.登记('手机', 5200); }, '花 5200，招行 -5200'],
  ['卖旧物的钱和工资一样多：不会顶掉工资', async (h) => {
    await paidMonthly(h, '工资', 5000);
    const { asset } = await h.登记('旧相机', 0, { recordTransaction: undefined, purchasedOn: addDays(DAY, -90) });
    await h.post(`/assets/${asset.id}/sell`, { saleCents: 500000, endedOn: PAID_ON, recordTransaction: { accountId: h.acc.招行 } });
  }, '收 10000，招行 10000'],
]);

cases('工资、房租、还卡：到日子自动记过了', [
  ['工资：自己手记顶了自动那笔，通知又来', async (h) => {
    await paidMonthly(h, '工资', 15000);
    await h.手记(15000, '工资', { type: 'income', on: PAID_ON, time: '09:30' });
    await h.短信(15000, '某某公司', { type: 'income', on: PAID_ON, time: '09:20' });
  }, '收 15000，招行 15000'],
  ['工资分两份进板块，通知是一整笔；删掉一份再撤销', async (h) => {
    await paidMonthly(h, '家用', 8000);
    await paidMonthly(h, '教育', 2000);
    await h.短信(10000, '某某公司', { type: 'income', on: PAID_ON, time: '10:00' });
    const part = (await h.get('/transactions?type=income&status=confirmed')).items.find((x) => x.amountCents === 800000);
    await h.删({ transaction: part });
    assert.equal(await h.看账(), '收 2000，招行 2000');
    await h.都留着({ transaction: part });
  }, '收 10000，招行 10000'],
  ['房租：一期只付一次，手记顶过了，通知又来', async (h) => { await h.周期('房租', 3000); await h.手记(3000, '房租'); await h.短信(3000, '王先生'); }, '花 3000，招行 -3000'],
  ['房租：规则写的是支付宝，这个月用微信付的', async (h) => { await h.周期('房租', 3000, { accountId: h.acc.支付宝 }); await h.微信(3000, '房租'); }, '花 3000，微信 -3000'],
  ['房租从支付宝扣了，微信又转给别人一样多：两笔', async (h) => { await h.周期('房租', 3000, { accountId: h.acc.支付宝 }); await h.微信(3000, '老王'); }, '花 6000，支付宝 -3000，微信 -3000'],
  ['会员费：规则写的是招行，支付宝推了一条', async (h) => { await h.周期('网易云音乐', 15); await h.支付宝(15, '网易云音乐'); }, '花 15，招行 -15'],
  ['同一条规则不小心建两遍：拦下', async (h) => {
    await h.周期('房租', 3000);
    const again = { name: '房租', type: 'expense', amountCents: 300000, accountId: h.acc.招行, nextOn: TODAY };
    const r = await h.a.post('/recurring', again, h.mom);
    assert.deepEqual([r.status, r.json.error.code], [409, 'recurring_exists']);
  }, '花 3000，招行 -3000'],
  ['每月转存，不会吞掉手记的房租', async (h) => {
    await h.周期('每月转存', 3000, { type: 'transfer', toAccountId: h.acc.建行 });
    await h.手记(3000, '房租');
  }, '花 3000，招行 -6000，建行 3000'],
  ['还信用卡：两边都推了，下午又真花了一样多', async (h) => {
    await h.周期('还信用卡', 5000, { type: 'transfer', toAccountId: h.acc.信用卡 });
    await h.短信(5000, '信用卡还款');
    await h.支付宝(5000, '信用卡还款', { time: '12:05:06' });
    await h.短信(5000, '苹果专卖店', { time: '16:40' });
  }, '花 5000，招行 -10000，信用卡 5000'],
  ...eitherWay('房贷：设了周期账单，又在债务里记了还款', (h) => h.周期('房贷', 3000), async (h) => {
    const { debt } = await h.post('/debts', { direction: 'borrow', kind: 'credit', counterparty: '招商银行', amountCents: 100000000, startedOn: '2024-01-01' });
    await h.post(`/debts/${debt.id}/settle`, { amountCents: 300000, accountId: h.acc.招行, occurredOn: DAY });
  }, '招行 -3000'),
]);

const billRow = (yuan, who, how) => [`${DAY} 12:05:03`, '支出', yuan, who, how];
const CMB = '招商银行储蓄卡(1234)';
/** 银行短信写着一张账本里没有的卡，App 传来的账户就空着。 */
const unlisted = (rawText, extra) => ({ accountId: null, rawText, ...extra });
cases('没登记过的卡：收支照记，不拿支付宝、微信的余额顶', [
  ...eitherWay('支付宝推了一条，那张卡的短信也来了', (h) => h.支付宝(35, '面馆'), (h) => h.短信(35, '支付宝-面馆', unlisted('您尾号5678的储蓄卡支出35.00元')), '花 35'),
  ...eitherWay('支付宝说退了，过几天退到那张卡上', (h) => h.支付宝(35, '', refund(addDays(DAY, -3))),
    (h) => h.短信(35, '', refund(DAY, unlisted('您尾号5678的储蓄卡收到退款35.00元'))), '收 35'),
  ...eitherWay('自己手记的时候选了支付宝：听人的', (h) => h.手记(35, '面馆', { account: '支付宝' }),
    (h) => h.短信(35, '支付宝-面馆', unlisted('您尾号5678的储蓄卡支出35.00元')), '花 35，支付宝 -35'),
  ...eitherWay('手记的时候没动过账户，表单填的是支付宝', (h) => h.手记(35, '面馆', { account: '支付宝', accountGuessed: true }),
    (h) => h.短信(35, '支付宝-面馆', unlisted('您尾号5678的储蓄卡支出35.00元')), '花 35'),
  ['手记、短信都有了，支付宝那条才传上来', async (h) => {
    await h.手记(35, '面馆', { account: '支付宝', accountGuessed: true });
    await h.短信(35, '支付宝-面馆', unlisted('您尾号5678的储蓄卡支出35.00元'));
    await h.支付宝(35, '面馆');
  }, '花 35'],
  ['支付宝、短信都有了，才手记', async (h) => {
    await h.支付宝(35, '面馆');
    await h.短信(35, '支付宝-面馆', unlisted('您尾号5678的储蓄卡支出35.00元'));
    await h.手记(35, '面馆', { account: '支付宝', accountGuessed: true });
  }, '花 35'],
  ['登记物品，表单填的是支付宝', async (h) => {
    await h.短信(3999, '京东', unlisted('您尾号5678的储蓄卡支出3999.00元'));
    await h.登记('手机', 3999, { recordTransaction: { accountId: h.acc.支付宝, accountGuessed: true } });
  }, '花 3999'],
  ['借给朋友：转账两头都得有账户，猜的留着', async (h) => {
    await h.短信(3999, '', unlisted('您尾号5678的储蓄卡支出3999.00元'));
    await h.post('/debts', { direction: 'lend', kind: 'loan', counterparty: '老王', amountCents: 399900, startedOn: DAY, recordTransaction: { accountId: h.acc.支付宝, accountGuessed: true } });
  }, '支付宝 -3999'],
  ['账单里写着那张卡', async (h) => { await h.账单(billRow(35, '面馆', '中国建设银行储蓄卡(5678)')); }, '花 35'],
  ['后来登记了那张卡，再导一遍账单：补准', async (h) => {
    await h.支付宝(35, '面馆');
    await h.短信(35, '支付宝-面馆', unlisted('您尾号5678的储蓄卡支出35.00元'));
    await h.open('工资卡', 'bank', { matchHints: { cardTails: ['5678'] } });
    await h.账单(billRow(35, '面馆', '中国建设银行储蓄卡(5678)'));
  }, '花 35，工资卡 -35'],
]);
cases('导账单', [
  ['早就抓到了、账户是猜的：不再导，照账单补准卡', async (h) => { await h.支付宝(35, '面馆'); assert.equal(await h.账单(billRow(35, '老王面馆', CMB)), 1); }, '花 35，招行 -35'],
  ['先导的账单，后来又手记', async (h) => { await h.账单(billRow(358.5, '某某餐饮管理有限公司', CMB)); await h.手记(358.5, '海底捞', { time: '20:30' }); }, '花 358.5，招行 -358.5'],
  ['先导的账单，通知后来才传上来', async (h) => { await h.账单(billRow(35, '老王面馆', CMB)); await h.支付宝(35, '面馆'); }, '花 35，招行 -35'],
  ['先导的账单只写了日子，通知后来才传上来', async (h) => {
    await h.手记(35, '老王面馆', { source: 'import', time: '12:00' });
    await h.支付宝(35, '面馆', { time: '08:01:12' });
  }, '花 35，招行 -35'],
  ['先导的账单只写了前一天，通知过了零点才到', async (h) => {
    await h.手记(35, '老王面馆', { source: 'import', on: addDays(DAY, -1), time: '12:00' });
    await h.微信(35, '面馆', { time: '00:00:03' });
  }, '花 35，招行 -35'],
  ['银行只写了前一天，账单记在零点后几秒：还是同一笔', async (h) => {
    await h.短信(35, '财付通-面馆', { on: addDays(DAY, -1), time: '12:00' });
    assert.equal(await h.账单([`${DAY} 00:00:03`, '支出', 35, '老王面馆', CMB]), 1);
  }, '花 35，招行 -35'],
]);

/** 上个月那期已经和「王先生」对上过了，这个月又来一条：说法各种各样，都是这一期。 */
const secondMonth = (first, ruleOn, push) => async (h) => {
  const rule = await h.周期('房租', 3000, { accountId: h.acc[ruleOn], nextOn: addDays(TODAY, 3) });
  const last = addPeriod(DAY, 'month', -1);
  const tick = () => h.a.patch(`/recurring/${rule.id}`, { note: `${Math.random()}` }, h.auth);
  h.sql('UPDATE recurring SET anchor_on = ?, next_on = ?, end_on = ? WHERE id = ?', last, last, last, rule.id);
  await tick();
  await h.支付宝(3000, '王先生', { on: last, account: ruleOn });
  h.sql('UPDATE recurring SET end_on = NULL WHERE id = ?', rule.id);
  const steps = [() => push(h), tick];
  for (const step of first === '真账先到' ? steps : steps.reverse()) await step();
  // 31 号的前一期可能是 30 号，这一期就落在 30 号：前后几天一起看。
  const rows = (await h.get('/transactions?limit=50')).items
    .filter((x) => x.occurredAt >= addDays(DAY, -5) && ['confirmed', 'pending'].includes(x.status));
  assert.equal(rows.length, 1, rows.map((x) => `${x.source} ${x.merchant}`).join(' + '));
};
const PUSHES = {
  '支付宝推的，写着房东': ['支付宝', (h) => h.支付宝(3000, '王先生')],
  '支付宝推的，没写给谁': ['支付宝', (h) => h.支付宝(3000)],
  '没写给谁，也不知道哪个账户': ['支付宝', (h) => h.支付宝(3000, '', { account: null })],
  '规则在招行、支付宝推的，没写给谁': ['招行', (h) => h.支付宝(3000)],
  '规则在招行、支付宝推的，写着房东': ['招行', (h) => h.支付宝(3000, '王先生')],
  '规则在支付宝、银行推的，写着支付宝': ['支付宝', (h) => h.招行(3000, '支付宝')],
  '自己手记的，账户是默认的': ['招行', (h) => h.手记(3000, '', { accountGuessed: true })],
  '自己手记的，账户没改、其实不对': ['招行', (h) => h.手记(3000, '', { account: '微信', accountGuessed: true })],
};
describe('周期账单第二个月：还是只有一笔', { concurrency: 6 }, () => {
  for (const first of ['真账先到', '自动先记']) {
    for (const [name, [ruleOn, push]] of Object.entries(PUSHES)) {
      test(`${first}：${name}`, async (t) => secondMonth(first, ruleOn, push)(await home(t)));
    }
  }
});
