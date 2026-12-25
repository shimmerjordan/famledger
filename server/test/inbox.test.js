'use strict';

// iPhone 自动记账（modules/inbox.js）：快捷指令把付款通知送来，服务端用手机上那条管线认、照同一套规则落库。钉死：
//
//   · 微信、银行 App、短信各送一条，账上只有一笔；同一条送了两遍也是；真的又付了一次是两笔；
//   · 类别是花在了什么上，拿不准的问 AI；规则、以前怎么记的照样管用；
//   · 快捷指令怎么拼都收：JSON、表单、纯文本，字段名是人填的，有的系统版本只读得出正文；
//   · 地址只能往里投：换了就作废，停用的人的也作废；不是付款的不留原文。

const test = require('node:test');
const assert = require('node:assert/strict');

const { household } = require('./fixtures');
const { startFakeOpenai } = require('./fake_upstream');
const { api, startServer, tmpDir } = require('./helpers');
const { openDb } = require('../src/lib/db');

const WECHAT = { app: '微信', title: '微信支付', body: '已支付¥35.00' };
const BANK = {
  app: '招商银行',
  title: '招商银行',
  // 得是今天：写死哪一天，过了那天就成了「以前付的」，和刚到的微信不是同一笔。
  get body() {
    const now = new Date();
    return `您账户8888于${now.getMonth() + 1}月${now.getDate()}日在【财付通-老王面馆】发生快捷支付扣款，人民币35.00`;
  },
};
const SMS = { app: '信息', title: '95555', body: '【招商银行】您尾号8888的储蓄卡快捷支付35.00元，商户：财付通-老王面馆，余额1000.00元' };

/** 一户人家，和「我」的收件地址。`send` 照快捷指令的样子送一条，回它看到的那句话。 */
async function home(t, env) {
  const h = await household(t, env);
  const mine = async (auth = h.auth) => {
    const r = await h.a.get('/inbox', auth);
    assert.equal(r.status, 200, r.text);
    return r.json;
  };
  const { token } = await mine();
  const post = async (body, { headers = { 'content-type': 'application/json' }, to = token, query = '' } = {}) => {
    const r = await fetch(`${h.srv.base}/api/v1/inbox/${to}${query}`, { method: 'POST', headers, body });
    return { status: r.status, text: await r.text() };
  };
  const cat = (name, kind = 'expense') => h.categories.find((c) => c.name === name && c.kind === kind).id;
  return {
    ...h, mine, token, post, cat,
    send: async (notice) => {
      const r = await post(JSON.stringify(notice));
      assert.equal(r.status, 200, r.text);
      return r.text;
    },
    txs: async (query = '') => (await h.a.get(`/transactions?limit=200${query}`, h.auth)).json.items,
    counted: async () => (await h.a.get('/transactions?limit=200', h.auth)).json.items
      .filter((x) => x.status === 'confirmed' || x.status === 'pending'),
    /** 直接动库：把已经记下的往前挪，好像是几分钟以前的事。 */
    ago: (minutes) => {
      const db = openDb(h.srv.dataDir);
      const ms = minutes * 60000;
      const seen = JSON.parse(db.get('SELECT seen FROM inboxes').seen).map((s) => ({ ...s, at: s.at - ms }));
      db.run('UPDATE inboxes SET seen = ?', JSON.stringify(seen));
      for (const x of db.all('SELECT id, occurred_at FROM transactions')) {
        const at = new Date(Date.parse(x.occurred_at) - ms + 8 * 3600000).toISOString().slice(0, 19);
        db.run('UPDATE transactions SET occurred_at = ? WHERE id = ?', `${at}+08:00`, x.id);
      }
      db.close();
    },
  };
}

async function withAi(t, h, answer) {
  const up = await startFakeOpenai({ key: 'k' });
  t.after(() => up.stop());
  const p = await h.a.post('/ai/providers', { name: '测试', kind: 'openai', baseUrl: `${up.base}/v1`, apiKey: 'k', model: 'm', isDefault: true }, h.auth);
  assert.equal(p.status, 201, p.text);
  up.state.completion = JSON.stringify({ fundId: h.fund.id, confidence: 0.95, reason: '吃饭', ...answer });
  return up;
}

test('微信、银行 App、短信各送一条：账上只有一笔，知道的合到一起', async (t) => {
  const h = await home(t);
  assert.match(await h.send(WECHAT), /^待确认：微信 −¥35\.00/);
  assert.match(await h.send(BANK), /同一笔/);
  assert.match(await h.send(SMS), /同一笔/);

  const [only, ...rest] = await h.counted();
  assert.deepEqual(rest, []);
  assert.equal(only.amountCents, 3500);
  assert.equal(only.merchant, '财付通-老王面馆');
  assert.equal(only.source, 'notification');
  assert.equal(only.memberId, h.member.id);

  const { items } = await h.mine();
  assert.equal(items[2].title, `微信 −¥35.00 · 未分类 → ${h.fund.name}`);
  assert.deepEqual(items.map((x) => [x.app, x.decision, x.transactionId]), [
    ['com.android.mms', 'duplicate', only.id], ['cmb.pb', 'duplicate', only.id], ['com.tencent.mm', 'pending', only.id],
  ]);
});

test('同一条送了两遍是一笔；隔了两分钟又来同样的一句，是又付了一次', async (t) => {
  const h = await home(t);
  const both = await Promise.all([h.send(WECHAT), h.send(WECHAT)]);
  assert.equal(both.filter((x) => /重复通知/.test(x)).length, 1, both.join('\n'));
  assert.equal((await h.counted()).length, 1);
  h.ago(2);
  assert.match(await h.send(WECHAT), /^待确认/);
  assert.equal((await h.counted()).length, 2);
});

test('写着几点几分的短信，另一台设备过了半小时才送来：还是那一笔', async (t) => {
  const h = await home(t);
  const now = new Date();
  const clock = `${now.getMonth() + 1}月${now.getDate()}日${String(now.getHours()).padStart(2, '0')}:${String(now.getMinutes()).padStart(2, '0')}`;
  const sms = { app: '信息', title: '95588', body: `【工商银行】您尾号1234卡${clock}支出(消费支付宝-超市)52元，余额800元` };
  await h.send(sms);
  h.ago(30);
  assert.match(await h.send(sms), /重复通知/);
  assert.equal((await h.counted()).length, 1);
});

test('花在了什么上听 AI 的，说得准就直接记；问的时候不带手机号、卡号', async (t) => {
  const h = await home(t);
  const up = await withAi(t, h, { categoryId: h.cat('餐饮'), evidence: '面馆' });
  const secrets = ['6225888812348888', '13800001234', '7654.32'];
  const long = `${BANK.body}，卡号${secrets[0]}，预留手机${secrets[1]}，余额${secrets[2]}元`;
  assert.equal(await h.send({ ...BANK, body: long }), `已记：招商银行 −¥35.00 · 餐饮 → ${h.fund.name} · 老王面馆`);
  const [tx] = await h.counted();
  assert.deepEqual([tx.status, tx.categoryId], ['confirmed', h.cat('餐饮')]);
  const asked = up.lastBody().messages.map((m) => m.content).join('\n');
  assert.match(asked, /老王面馆/);
  for (const secret of secrets) assert.ok(!asked.includes(secret), secret);

  // 这家店记过了，下次不用再问。
  await h.a.patch(`/transactions/${tx.id}`, { categoryId: h.cat('购物') }, h.auth);
  const before = up.requests.length;
  h.ago(60);
  assert.match(await h.send({ ...BANK, body: BANK.body.replace('35.00', '41.00') }), /^已记：.*购物/);
  assert.equal(up.requests.length, before);
});

test('微信只说付了 35，银行那条才知道是面馆：类别跟着补上，还是一笔', async (t) => {
  const h = await home(t);
  const up = await withAi(t, h, { categoryId: null, confidence: 0.2 });
  assert.match(await h.send(WECHAT), /^待确认：.*未分类/);
  up.state.completion = JSON.stringify({ categoryId: h.cat('餐饮'), fundId: h.fund.id, confidence: 0.95, reason: '面馆', evidence: '面馆' });
  assert.match(await h.send(BANK), /同一笔/);
  const [tx, ...rest] = await h.counted();
  assert.deepEqual([rest.length, tx.categoryId, tx.merchant, tx.amountCents], [0, h.cat('餐饮'), '财付通-老王面馆', 3500]);
});

test('AI 没答上来：照本地认的记，等人确认，不丢', async (t) => {
  const h = await home(t);
  const up = await withAi(t, h, {});
  up.state.status = 500;
  assert.match(await h.send(WECHAT), /^待确认/);
  assert.equal((await h.counted()).length, 1);
});

test('自己写的规则照样管用；写坏了的正则卡不住全家', async (t) => {
  const h = await home(t);
  for (const rule of [
    { priority: 200, field: 'text', op: 'regex', pattern: '^(.+)+【不会有】$' },
    { priority: 100, field: 'merchant', op: 'regex', pattern: '面馆$', categoryId: h.cat('宠物') },
  ]) assert.equal((await h.a.post('/rules', rule, h.auth)).status, 201);
  const began = Date.now();
  assert.match(await h.send(BANK), /宠物/);
  assert.ok(Date.now() - began < 5000);
});

test('快捷指令怎么拼都收：JSON、表单、纯文本，字段名随便起，只有正文也行', async (t) => {
  const h = await home(t);
  const form = new FormData();
  form.set('应用名称', '支付宝');
  form.set('标题', '交易提醒');
  form.set('正文', '你有一笔3.00元的支出');
  const cases = [
    [JSON.stringify({ 'App 名称': '微信', 标题: '微信支付', 正文: '已支付¥1.00' }), {}, '微信 −¥1.00'],
    [JSON.stringify('微信\n微信支付\n已支付¥2.00'), {}, '微信 −¥2.00'],
    [form, { headers: {} }, '支付宝 −¥3.00'],
    [new URLSearchParams({ title: '交易提醒', text: '你有一笔4.00元的支出' }), { headers: {} }, '支付宝 −¥4.00'],
    ['已支付¥5.00', { headers: { 'content-type': 'text/plain' } }, '微信 −¥5.00'],
    [JSON.stringify({ body: '你有一笔6.00元的支出' }), {}, '支付宝 −¥6.00'],
    ['您的账户消费人民币7.00元', { headers: {}, query: `?app=${encodeURIComponent('光大银行')}` }, '光大银行 −¥7.00'],
    [JSON.stringify({ app: '美团', title: '美团支付', body: '支付成功，¥8.00' }), {}, '美团 −¥8.00'],
  ];
  for (const [body, opts, want] of cases) {
    const r = await h.post(body, opts);
    assert.equal(r.status, 200, r.text);
    assert.ok(r.text.startsWith(`待确认：${want}`), `${want} ← ${r.text}`);
  }
  assert.equal((await h.counted()).length, cases.length);
});

test('正文里写着几点付的，按那个时候记，带着时区', async (t) => {
  const h = await home(t);
  const day = new Date(Date.now() - 86400000);
  await h.send({ app: '信息', body: `【招商银行】您尾号8888的卡${day.getMonth() + 1}月${day.getDate()}日10:01消费9.90元` });
  const [tx] = await h.counted();
  assert.match(tx.occurredAt, new RegExp(`-${String(day.getDate()).padStart(2, '0')}T10:01:00\\+08:00$`));
});

test('空着送来的是在试连接；没改成 POST 的说一声；两样都不记账', async (t) => {
  const h = await home(t);
  assert.equal((await h.mine()).usedAt, null);
  assert.match(await h.send({ app: '', title: '', body: '' }), /^连上了/);
  assert.match(await (await fetch(`${h.srv.base}/api/v1/inbox/${h.token}`)).text(), /POST/);
  const box = await h.mine();
  assert.ok(box.usedAt);
  assert.deepEqual(box.items, []);
  assert.deepEqual(await h.txs(), []);
});

test('不是付款的不记，也不留原文；记成了账的，原文在流水上', async (t) => {
  const h = await home(t);
  assert.equal(await h.send({ app: '信息', title: '10690', body: '【某某】验证码 483920，打死也不要告诉别人' }), '不是付款通知，没有记');
  assert.equal(await h.send({ app: '微信', title: '张三', body: '晚上吃饭 35 元一位' }), '不是付款通知，没有记');
  await h.send(WECHAT);
  const db = openDb(h.srv.dataDir);
  t.after(() => db.close());
  const rows = db.all('SELECT * FROM inbox_items ORDER BY received_at');
  assert.deepEqual(rows.map((x) => [x.decision, x.raw]), [['ignored', null], ['ignored', null], ['pending', null]]);
  assert.ok(!JSON.stringify([rows, db.all('SELECT * FROM inboxes')]).includes('483920'));
  assert.equal((await h.counted())[0].rawText, '微信支付 已支付¥35.00');
});

test('最近收到的只留几十条；聊天再多，也不会把记了账的挤没', async (t) => {
  const h = await home(t);
  await h.send(WECHAT);
  for (let i = 0; i < 12; i++) await h.send({ app: '微信', title: '张三', body: `在吗 ${i}` });
  for (let i = 1; i <= 33; i++) await h.send({ ...WECHAT, body: `已支付¥${i}.50` });
  const { items } = await h.mine();
  const kinds = items.map((x) => x.decision);
  assert.deepEqual([kinds.filter((x) => x === 'ignored').length, kinds.filter((x) => x === 'pending').length], [5, 30]);
  assert.match(items[0].title, /33\.50/);
});

test('记不上的说为什么', async (t) => {
  const h = await home(t);
  for (const f of h.funds) await h.a.patch(`/funds/${f.id}`, { archived: true }, h.auth);
  assert.match(await h.send(WECHAT), /^没记上：.*板块/);
  assert.equal((await h.mine()).items[0].decision, 'error');
  assert.deepEqual(await h.txs(), []);
});

test('一人一个地址，记在各自名下；换了、停用了，旧的就不认', async (t) => {
  const h = await home(t);
  const made = await h.a.post('/members', { username: 'wife', password: 'hunter22', displayName: '小红', role: 'member' }, h.auth);
  assert.equal(made.status, 201, made.text);
  const login = await h.a.post('/auth/login', { username: 'wife', password: 'hunter22' });
  const hers = await h.mine({ token: login.json.token });
  assert.notEqual(hers.token, h.token);
  await h.post(JSON.stringify(WECHAT), { to: hers.token });
  const [tx] = await h.counted();
  assert.equal(tx.memberId, made.json.member.id);
  assert.deepEqual((await h.mine()).items, []);
  assert.equal((await h.a.get('/inbox')).status, 401);

  const next = await h.a.post('/inbox/rotate', null, h.auth);
  assert.equal(next.status, 200, next.text);
  assert.notEqual(next.json.token, h.token);
  assert.equal((await h.post(JSON.stringify(WECHAT))).status, 404);
  assert.equal((await h.post('{}', { to: next.json.token })).status, 200);
  assert.equal((await h.post('{}', { to: 'x'.repeat(32) })).status, 404);

  assert.equal((await h.a.patch(`/members/${made.json.member.id}`, { archived: true }, h.auth)).status, 200);
  assert.equal((await h.post('{}', { to: hers.token })).status, 404);
  assert.equal((await h.counted()).length, 1);
});

test('处理到一半服务重启了：起来接着做，做过的不再记一笔', async (t) => {
  const dataDir = tmpDir('inbox');
  const h = await home(t, { DATA_DIR: dataDir });
  await h.send(WECHAT);
  await h.srv.stop();

  const db = openDb(dataDir);
  const [done] = db.all('SELECT * FROM inbox_items');
  const at = new Date().toISOString();
  const redo = (id, body) => db.run(
    'INSERT OR REPLACE INTO inbox_items(id, member_id, received_at, app, raw) VALUES(?, ?, ?, ?, ?)',
    id, h.member.id, id === done.id ? done.received_at : at, '微信', JSON.stringify({ app: '微信', title: '微信支付', body }),
  );
  redo(done.id, WECHAT.body); // 账记下了，还没来得及标成处理完
  redo('left-over', '已支付¥12.00');
  // 停在问 AI 的那几秒：看过了，还没记
  const [first] = JSON.parse(db.get('SELECT seen FROM inboxes').seen);
  db.run('UPDATE inboxes SET seen = ?', JSON.stringify([first, { ...first, id: 'left-over', key: 'left-over', at: Date.parse(at), cents: 1200 }]));
  db.close();

  const again = await startServer({ DATA_DIR: dataDir });
  t.after(() => again.stop());
  const a = api(again.base);
  let items = [];
  for (let i = 0; i < 50 && items.length < 2; i++) {
    await new Promise((r) => setTimeout(r, 50));
    items = (await a.get('/inbox', h.auth)).json.items;
  }
  assert.equal(items.length, 2);
  const rows = (await a.get('/transactions', h.auth)).json.items;
  assert.deepEqual(rows.map((x) => x.amountCents).sort((x, y) => x - y), [1200, 3500]);
});

test('送得太快的挡一下', async (t) => {
  const h = await home(t);
  const codes = [];
  for (let i = 0; i < 64; i++) codes.push((await h.post('{}')).status);
  assert.equal(codes[0], 200);
  assert.equal(codes.at(-1), 429);
});
