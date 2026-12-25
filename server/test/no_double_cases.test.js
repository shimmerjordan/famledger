'use strict';

// 同一笔钱只算一次、两笔钱一笔也不少：一行一种情形，左边依次发生了什么，右边账上最后是什么样。
// 先后顺序排遍的在 no_double_order.test.js；规则都在 src/lib/same_money.js，加规则先在这里加一行。

const { describe, test } = require('node:test');
const assert = require('node:assert/strict');

const { TODAY, DAY, TRANSFER, home, cases, eitherWay } = require('./scenes');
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
