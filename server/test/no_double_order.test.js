'use strict';

// 同一笔钱从几条路进来，谁先谁后说不准：手机连不上家里，通知晚上才传上来；有人付完款就登记物品，有人月底才导账单。
// 这里把每种情形的先后顺序排遍，最后的账面都得一样。每种顺序用自己的账户、自己的金额，互不相干。

const test = require('node:test');
const assert = require('node:assert/strict');

const { household } = require('./fixtures');
const { permute } = require('./scenes');
const { addDays } = require('../src/lib/perks_schema');

const TODAY = new Intl.DateTimeFormat('en-CA', { timeZone: 'Asia/Shanghai', year: 'numeric', month: '2-digit', day: '2-digit' }).format(new Date());
/** 钱是昨天中午动的：不管几点跑，都已经付过了。 */
const DAY = addDays(TODAY, -1);
const at = (time) => `${DAY}T${time}+08:00`;
const MONTHS = [...new Set([DAY, TODAY].map((d) => d.slice(0, 7)))];

const ALIPAY = 'com.eg.android.AlipayGphone';
const WECHAT = 'com.tencent.mm';
const BANK = 'com.android.mms';
const BANK_APP = 'cmb.pb';

/** 这笔钱进账本的每一条路。`m` 是这一种顺序自己的那套：amount、no（序号）、bank / ali / wx / card / invest（账户 id）、post、preview。 */
const PATHS = {
  支付宝通知: (m) => m.caught({ accountId: m.ali, accountGuessed: true, merchant: '老王家电', sourceApp: ALIPAY }),
  微信通知: (m) => m.caught({ accountId: m.wx, accountGuessed: true, merchant: '老王家电', sourceApp: WECHAT }),
  银行通知: (m) => m.caught({ accountId: m.bank, merchant: '支付宝-老王家电', occurredAt: at('12:05:20'), sourceApp: BANK }),
  银行App: (m) => m.caught({ accountId: m.bank, occurredAt: at('12:05:40'), sourceApp: BANK_APP, rawText: `您账户支出${m.amount / 100}元` }),
  // 没写几点，过了十几分钟才到。
  迟到的短信: (m) => m.caught({ accountId: m.bank, occurredAt: at('12:19:10'), sourceApp: BANK, rawText: `您尾号${m.tail}的账户支出${m.amount / 100}元` }),
  微信没写金额: (m) => m.caught({ amountCents: 0, status: 'pending', accountId: m.wx, accountGuessed: true, sourceApp: WECHAT, rawText: '微信支付 微信支付凭证' }),
  转出通知: (m) => m.caught({ accountId: m.bank, note: '疑似转账，请确认类型', status: 'pending', sourceApp: BANK }),
  到账通知: (m) => m.caught({ type: 'income', accountId: m.card, occurredAt: at('12:05:40'), sourceApp: BANK }),
  卖货到账: (m) => m.caught({ type: 'income', accountId: m.bank, merchant: '闲鱼', sourceApp: BANK }),
  手记: (m) => m.post('/transactions', { type: 'expense', amountCents: m.amount, accountId: m.ali, accountGuessed: true, occurredAt: at('12:15:00'), note: '家电' }),
  手记转账: (m) => m.post('/transactions', { type: 'transfer', amountCents: m.amount, accountId: m.bank, toAccountId: m.card, occurredAt: at('12:15:00') }),
  导账单: async (m) => {
    const [row] = await m.preview(`${DAY} 12:05:03`, '老王家电有限公司', `招商银行储蓄卡(${m.tail})`);
    if (!row.duplicateOf) await m.post('/transactions/batch', { items: [{ ...row, source: 'import' }] });
  },
  登记物品: (m) => m.post('/assets', {
    name: '洗衣机', category: 'appliance', priceCents: m.amount, purchasedOn: DAY, recordTransaction: { accountId: m.ali, accountGuessed: true },
  }),
  登记会员: async (m) => m.post('/memberships', {
    platformId: (await m.post('/platforms', { name: `平台${m.no}` })).platform.id, name: '年卡', feeCents: m.amount, feePeriod: 'year',
    termStartOn: DAY, recordTransaction: { accountId: m.wx, accountGuessed: true },
  }),
  登记借出: (m) => m.post('/debts', {
    direction: 'lend', kind: 'loan', counterparty: `张三${m.no}`, amountCents: m.amount, startedOn: DAY, recordTransaction: { accountId: m.bank },
  }),
  登记随礼: (m) => m.post('/debts', {
    direction: 'lend', kind: 'favor', counterparty: `李四${m.no}`, amountCents: m.amount, startedOn: DAY, recordTransaction: { accountId: m.wx },
  }),
  登记理财: (m) => m.post('/holdings', {
    name: `定存${m.no}`, kind: 'fixed', costCents: m.amount, rateE6: 20000, openedOn: DAY, maturesOn: addDays(TODAY, 365),
    accountId: m.invest, recordTransaction: { fromAccountId: m.bank },
  }),
  卖掉旧物: (m) => m.post(`/assets/${m.old}/sell`, { saleCents: m.amount, endedOn: DAY, recordTransaction: { accountId: m.bank } }),
  周期账单: (m) => m.post('/recurring', { name: `房贷${m.no}`, type: 'expense', amountCents: m.amount, accountId: m.bank, nextOn: TODAY }),
  债务还款: (m) => m.post(`/debts/${m.loan}/settle`, { amountCents: m.amount, accountId: m.bank, occurredOn: DAY }),
};

/** [情形, 几条路, 最后该动多少（以这笔钱为 1）]：spent / earned 是收支，其余是账户余额。没写的就是 0。 */
const SCENES = [
  ['绑卡付款，登记成物品，月底又导账单', ['支付宝通知', '银行通知', '登记物品', '导账单'], { spent: 1, bank: -1 }],
  ['绑卡付款，自己又手记了一遍', ['支付宝通知', '银行通知', '手记'], { spent: 1, bank: -1 }],
  ['微信付款，银行 App 推一条，短信过一会儿才到', ['微信通知', '银行App', '迟到的短信'], { spent: 1, bank: -1 }],
  ['微信只说付了、没说多少，银行 App 说了数目', ['微信没写金额', '银行App', '迟到的短信'], { spent: 1, bank: -1 }],
  ['微信付的年卡', ['微信通知', '登记会员'], { spent: 1, wx: -1 }],
  ['随礼发的红包', ['微信通知', '登记随礼'], { spent: 1, wx: -1 }],
  ['还信用卡', ['转出通知', '到账通知', '手记转账'], { bank: -1, card: 1 }],
  ['借钱给朋友', ['转出通知', '登记借出'], { bank: -1 }],
  ['买理财', ['转出通知', '登记理财'], { bank: -1, invest: 1 }],
  ['房贷：设了周期账单，又在债务里记还款', ['周期账单', '债务还款', '银行通知'], { bank: -1 }],
  ['卖旧物', ['卖货到账', '卖掉旧物'], { earned: 1, bank: 1 }],
];

for (const [scene, paths, want] of SCENES) {
  test(`${scene}：${paths.join('、')}，谁先谁后都只算一次`, async (t) => {
    const { a, auth, tx } = await household(t);
    const ok = (r, what) => {
      assert.ok(r.status >= 200 && r.status < 300, `${what} → ${r.status} ${r.text}`);
      return r.json;
    };
    const post = async (path, body) => ok(await a.post(path, body, auth), `POST ${path}`);
    const overview = (month) => a.get(`/stats/overview?month=${month}`, auth).then((r) => ok(r, 'overview'));
    const totals = async () => {
      const all = await Promise.all(MONTHS.map(overview));
      return ['expenseCents', 'incomeCents'].map((k) => all.reduce((sum, s) => sum + s.month[k], 0));
    };

    for (const [no, order] of permute(paths).entries()) {
      const amount = Math.round(20000 * 1.2 ** no) + no; // 各差两成，周期账单的「差不多」也不会串
      const tail = String(1000 + no);
      const account = async (name, kind, extra) => (await post('/accounts', { name: `${name}${no}`, kind, ...extra })).account.id;
      const ids = {
        bank: await account('招行', 'bank', { matchHints: { cardTails: [tail] } }),
        ali: await account('支付宝', 'alipay'), wx: await account('微信', 'wechat'), card: await account('信用卡', 'credit'), invest: await account('理财', 'invest'),
      };
      const m = {
        ...ids, no, amount, tail, post,
        caught: async (body) => ok(await tx({ type: 'expense', amountCents: amount, occurredAt: at('12:05:00'), source: 'notification', ...body }), '通知'),
        preview: async (time, who, method) => (await post('/import/preview', {
          filename: 'x.csv',
          data: Buffer.from(`交易时间,交易分类,交易对方,商品说明,收/支,金额,收/付款方式,交易状态,交易订单号\n${time},其他,${who},,支出,${amount / 100},${method},交易成功,T${no}`).toString('base64'),
        })).rows,
        old: paths.includes('卖掉旧物')
          ? (await post('/assets', { name: `旧相机${no}`, category: 'digital', priceCents: amount * 3, purchasedOn: addDays(DAY, -90) })).asset.id : null,
        loan: paths.includes('债务还款')
          ? (await post('/debts', { direction: 'borrow', kind: 'credit', counterparty: `银行${no}`, amountCents: amount * 100, startedOn: addDays(DAY, -90) })).debt.id : null,
      };

      const before = await totals();
      for (const path of order) await PATHS[path](m);
      const [spent, earned] = (await totals()).map((n, i) => (n - before[i]) / amount);
      const { accounts } = await overview(MONTHS[0]);
      const got = { spent, earned, ...Object.fromEntries(Object.entries(ids).map(([k, id]) => [k, accounts.find((x) => x.accountId === id).balanceCents / amount])) };
      assert.deepEqual(got, { spent: 0, earned: 0, bank: 0, ali: 0, wx: 0, card: 0, invest: 0, ...want }, order.join(' → '));
    }
  });
}
