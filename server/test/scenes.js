'use strict';

// 「依次发生了什么 → 账上最后是什么样」这种测试的底子：一家子的账户、几种进账本的路、一句话说完的账面。
// 每种情形自己起一个服务端，互不相干。用它的：no_double_cases.test.js、calibrated.test.js。

const { describe, test } = require('node:test');
const assert = require('node:assert/strict');
const path = require('node:path');
const { DatabaseSync } = require('node:sqlite');

const { household } = require('./fixtures');
const { addDays } = require('../src/lib/perks_schema');

const TODAY = new Intl.DateTimeFormat('en-CA', { timeZone: 'Asia/Shanghai', year: 'numeric', month: '2-digit', day: '2-digit' }).format(new Date());
/** 钱都是昨天动的：不管几点跑，都已经付过了。 */
const DAY = addDays(TODAY, -1);
const at = (time, day = DAY) => `${day}T${time.length === 5 ? `${time}:00` : time}+08:00`;

const APPS = { 支付宝: 'com.eg.android.AlipayGphone', 微信: 'com.tencent.mm', 短信: 'com.android.mms', 招行: 'cmb.pb' };
const TRANSFER = '疑似转账，请确认类型';
const KINDS = { 招行: 'bank', 建行: 'bank', 支付宝: 'alipay', 微信: 'wechat', 现金: 'cash', 信用卡: 'credit' };

async function home(t) {
  const h = await household(t);
  const { a, auth } = h;
  const ok = (r, what) => {
    assert.ok(r.status >= 200 && r.status < 300, `${what} → ${r.status} ${r.text}`);
    return r.json;
  };
  const post = async (p, body, who = auth) => ok(await a.post(p, body, who), `POST ${p}`);
  const get = async (p) => ok(await a.get(p, auth), `GET ${p}`);

  await post('/members', { displayName: '妈妈', username: 'mama', password: 'demo1234', role: 'member' });
  const mom = { token: (await post('/auth/login', { username: 'mama', password: 'demo1234' })).token };
  const acc = {};
  const open = async (name, kind, extra) => { acc[name] = (await post('/accounts', { name, kind, ...extra })).account.id; };
  for (const [name, kind] of Object.entries(KINDS)) await open(name, kind, name === '招行' ? { matchHints: { cardTails: ['1234'] } } : {});
  const cat = (name) => h.categories.find((c) => c.name === name).id;

  const record = async ({ who, on, time = '12:05', yuan, shop = '', account = null, ...rest }) => (await post('/transactions', {
    type: 'expense', amountCents: Math.round(yuan * 100), merchant: shop, accountId: account && acc[account], occurredAt: at(time, on), ...rest,
  }, who === '妈妈' ? mom : auth));
  /** 通知。钱包推的账户是猜的（服务端自己认得），银行推的写着卡，是准的。 */
  const push = (app, account) => (yuan, shop, extra) => record({ source: 'notification', sourceApp: APPS[app], yuan, shop, account, ...extra });

  return {
    ...h, acc, cat, open, post, get, mom,
    支付宝: push('支付宝', '支付宝'), 微信: push('微信', '微信'), 短信: push('短信', '招行'), 招行: push('招行', '招行'),
    手记: (yuan, shop, extra) => record({ yuan, shop, account: '招行', time: '12:15', ...extra }),
    登记: (name, yuan, extra) => post('/assets', {
      name, category: 'digital', priceCents: yuan * 100, purchasedOn: DAY, recordTransaction: { accountId: acc.招行 }, ...extra,
    }),
    周期: async (name, yuan, extra) => (await post('/recurring', { name, type: 'expense', amountCents: yuan * 100, accountId: acc.招行, nextOn: TODAY, ...extra })).recurring,
    /** 导一份支付宝账单：没标重复的都导进来，早就记过的照账单补准账户。每行 [时间, 收/支, 金额, 对方, 付款方式]。返回预览里标了重复的有几行。 */
    账单: async (...rows) => {
      const seen = (await post('/import/preview', {
        filename: 'x.csv',
        data: Buffer.from(['交易时间,交易分类,交易对方,商品说明,收/支,金额,收/付款方式,交易状态,交易订单号',
          ...rows.map(([time, dir, yuan, who, how = ''], i) => `${time},其他,${who},,${dir},${yuan},${how},交易成功,T${i}`)].join('\n')).toString('base64'),
      })).rows;
      const fresh = seen.filter((r) => !r.duplicateOf && !r.exists);
      if (fresh.length > 0) await post('/transactions/batch', { items: fresh.map((r) => ({ ...r, source: 'import' })) });
      for (const r of seen.filter((x) => x.fixAccountId)) await post('/transactions/bulk', { ids: [r.duplicateOf], patch: { accountId: r.fixAccountId } });
      return seen.length - fresh.length;
    },
    改: async (r, body) => ok(await a.patch(`/transactions/${r.transaction.id}`, body, auth), 'PATCH'),
    删: async (r) => ok(await a.del(`/transactions/${r.transaction.id}`, auth), 'DELETE'),
    作废: (r) => post(`/transactions/${r.transaction.id}/void`, {}),
    点正确: (r) => post(`/transactions/${r.transaction.id}/confirm`, {}),
    都留着: (r) => post(`/transactions/${r.transaction?.id ?? r.id}/restore`),
    /** 直接改库：把规则的日子拨回上个月。 */
    sql: (text, ...args) => {
      const db = new DatabaseSync(path.join(h.srv.dataDir, 'famledger.db'));
      db.exec('PRAGMA busy_timeout = 3000');
      db.prepare(text).run(...args);
      db.close();
    },
    /** 账上现在的样子：花了多少、收了多少、几笔等人确认、哪些账户动了。 */
    看账: async () => {
      const months = [...new Set([addDays(DAY, -10), DAY, TODAY].map((d) => d.slice(0, 7)))];
      const all = await Promise.all(months.map((m) => get(`/stats/overview?month=${m}`)));
      const sum = (k) => all.reduce((n, s) => n + s.month[k], 0) / 100;
      const pending = (await get('/transactions?status=pending&limit=50')).items.length;
      const parts = [['花', sum('expenseCents')], ['收', sum('incomeCents')], ['待确认', pending],
        ...Object.entries(acc).map(([name, id]) => [name, all.at(-1).accounts.find((x) => x.accountId === id).balanceCents / 100])];
      return parts.filter(([, n]) => n !== 0).map(([name, n]) => `${name} ${n}`).join('，');
    },
  };
}

/** 一组情形：[说的是什么, 依次做什么, 账上最后是什么样]。 */
function cases(title, rows) {
  describe(title, { concurrency: 6 }, () => {
    for (const [name, steps, want] of rows) {
      test(name, async (t) => {
        const h = await home(t);
        await steps(h);
        assert.equal(await h.看账(), want);
      });
    }
  });
}

/** 两件事，谁先谁后都一样：两种顺序各写成一种情形。 */
const eitherWay = (name, one, two, want) => [
  [name, async (h) => { await one(h); await two(h); }, want],
  [`${name}（倒过来）`, async (h) => { await two(h); await one(h); }, want],
];

const permute = (xs) => (xs.length < 2 ? [xs] : xs.flatMap((x, i) => permute(xs.toSpliced(i, 1)).map((rest) => [x, ...rest])));
/** 好几件事，怎么排都一样：每种先后各是一种情形。steps = {名字: 做什么}。 */
const anyOrder = (name, steps, want) => permute(Object.keys(steps))
  .map((order) => [`${name}（${order.join(' → ')}）`, async (h) => { for (const k of order) await steps[k](h); }, want]);

module.exports = { TODAY, DAY, TRANSFER, at, home, cases, eitherWay, anyOrder, permute };
