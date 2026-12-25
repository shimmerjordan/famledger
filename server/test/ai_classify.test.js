'use strict';

// 自动记账的归类（POST /ai/classify）：AI 判断的是「这笔钱花在了什么上」，不是「用什么付的」。钉死：
//
//   · 问的时候把店名、原文、几点、多少钱、这家人以前怎么归的都给它；手机号、卡号、余额不给；
//   · 它说的把握不照单全收：凭的那几个字得真写在店名或原文里，又不能只是「支付宝」「快捷支付」这种渠道名；
//   · 通知里没写店名的，只凭几点、多少钱猜，留给人确认 —— 除非这家人这个钟点、这个价位几乎总是花在这上面。

const test = require('node:test');
const assert = require('node:assert/strict');

const fs = require('node:fs');
const path = require('node:path');

const { household } = require('./fixtures');
const { startFakeOpenai } = require('./fake_upstream');
const { tmpDir } = require('./helpers');
const { openDb } = require('../src/lib/db');
const { currentSettings } = require('../src/modules/settings');

const KEY = 'sk-classify-secret-1';
const AT = '2026-12-25T12:08:00+08:00';

/** 一户人家 + 一个假的 AI。`ask` 问一次，`says` 定它怎么答，`asked()` 是发给它的那段话。 */
async function home(t) {
  const up = await startFakeOpenai({ key: KEY });
  t.after(() => up.stop());
  const h = await household(t);
  const p = await h.a.post('/ai/providers', {
    name: '测试', kind: 'openai', baseUrl: `${up.base}/v1`, apiKey: KEY, model: 'm', isDefault: true,
  }, h.auth);
  assert.equal(p.status, 201, p.text);
  const cat = (name, kind = 'expense') => h.categories.find((c) => c.name === name && c.kind === kind).id;
  const candidates = {
    categories: ['餐饮', '交通', '购物', '医疗'].map((name) => ({ id: cat(name), name })),
    funds: h.funds.map((f) => ({ id: f.id, name: f.name })),
  };
  return {
    ...h, up, cat, candidates,
    says: (o) => { up.state.completion = JSON.stringify({ categoryId: cat('餐饮'), fundId: h.fund.id, confidence: 0.95, reason: '吃饭', ...o }); },
    ask: async (body) => {
      const r = await h.a.post('/ai/classify', { type: 'expense', amountCents: 3500, occurredAt: AT, candidates, ...body }, h.auth);
      assert.equal(r.status, 200, r.text);
      return r.json;
    },
    asked: () => up.lastBody().messages.map((m) => m.content).join('\n'),
    /** 记一笔以前的：默认中午、人手记的。 */
    past: async (day, o = {}) => {
      const r = await h.tx({
        type: 'expense', amountCents: 3000, occurredAt: `2026-12-${String(day).padStart(2, '0')}T12:20:00+08:00`,
        fundId: h.fund.id, categoryId: cat('餐饮'), ...o,
      });
      assert.equal(r.status, 201, r.text);
      return r.json.transaction;
    },
  };
}

test('问的是花在了什么上：渠道不算依据，店名、几点、多少钱、以前怎么归的都给它', async (t) => {
  const h = await home(t);
  await h.past(20, { merchant: '老王面馆' });
  await h.past(21, { merchant: '老王面馆' });
  await h.past(22, { merchant: '地铁', categoryId: h.cat('交通'), amountCents: 400 });
  h.says({ evidence: '面馆' });
  const out = await h.ask({ text: '支付宝 交易提醒 你有一笔35.00元的支出，老王面馆(望京店)', merchant: '老王面馆(望京店)' });
  assert.deepEqual([out.categoryId, out.fundId, out.confidence, out.reason], [h.cat('餐饮'), h.fund.id, 0.95, '吃饭']);

  const asked = h.asked();
  assert.match(asked, /不是怎么付的/);
  assert.match(asked, /支付宝、微信支付、财付通/);
  assert.match(asked, /支出 ¥35\.00/);
  assert.match(asked, /2026-12-25 周五 12:08/);
  assert.match(asked, /店名：老王面馆\(望京店\)/);
  assert.match(asked, /老王面馆：餐饮 2 笔/, '名字相近的店以前归在哪');
  assert.match(asked, /12:08 前后[^\n]*餐饮 2 笔/, '这个钟点、差不多价位的');
  assert.doesNotMatch(asked, /地铁/, '4 块的地铁和 35 块的饭不是一个价位，名字也不沾边');
  const fund = h.funds.find((f) => f.isDefault) || h.fund;
  assert.ok(asked.includes(`${fund.id}\t${fund.name}（默认）`), '看不出走哪个板块，就选默认的');
});

test('手机号、卡号、余额不发出去', async (t) => {
  const h = await home(t);
  for (const left of ['余额 81,234.56', '可用余额：人民币81,234.56元', '结余81,234.56元', '剩余可用81,234.56元']) {
    h.says({ evidence: '药房' });
    await h.ask({
      text: `【招商银行】您账户6222021234567890于12:08在同仁堂药房支出35.00元，${left}，客服13812345678`,
      merchant: '同仁堂药房',
    });
    const asked = h.asked();
    assert.doesNotMatch(asked, /6222021234567890|13812345678|81,234|\.56/, left);
    assert.match(asked, /同仁堂药房支出35\.00元/, '归类要用的还在');
  }
});

test('凭的那几个字得真写着，又不能只是渠道名', async (t) => {
  const h = await home(t);
  const text = '微信支付 财付通-快捷支付 你有一笔35.00元的支出 购买：牛肉面套餐';
  const cases = [
    ['照抄了原文里买的东西', '牛肉面', '', 0.95],
    ['只说得出用什么付的', '快捷支付', '', 0.6],
    ['只说得出用什么付的', '财付通', '', 0.6],
    ['原文里没有的字，是它编的', '火锅店', '', 0.6],
    ['说不出凭什么', '', '', 0.6],
    ['凭店名', '老王', '老王烧烤', 0.95],
    ['没说凭什么，但写着是哪家店', undefined, '老王烧烤', 0.95],
    ['没说凭什么，店名又只是个渠道', undefined, '财付通', 0.6],
  ];
  for (const [why, evidence, merchant, want] of cases) {
    h.says({ evidence });
    assert.equal((await h.ask({ text, merchant })).confidence, want, `${why}：${evidence}`);
  }
  h.says({ evidence: '', confidence: 0.3 });
  assert.equal((await h.ask({ text })).confidence, 0.3, '本来就没把握的，照它说的');
});

test('没写店名：这个钟点、这个价位几乎总是花在这上面，才信得过', async (t) => {
  const h = await home(t);
  const bare = { text: '支付宝 交易提醒 你有一笔35.00元的支出' };
  h.says({ evidence: '', confidence: 0.9 });
  for (let day = 1; day <= 7; day++) await h.past(day);
  assert.equal((await h.ask(bare)).confidence, 0.6, '才 7 次，说明不了什么');
  await h.past(8);
  assert.equal((await h.ask(bare)).confidence, 0.8);
  assert.match(h.asked(), /店名：没写/);
  assert.match(h.asked(), /餐饮 8 笔/);

  h.says({ categoryId: h.cat('购物'), evidence: '', confidence: 0.9 });
  assert.equal((await h.ask(bare)).confidence, 0.6, '习惯说的是餐饮，不是购物');
  h.says({ evidence: '', confidence: 0.9 });
  assert.equal((await h.ask({ ...bare, occurredAt: '2026-12-25T21:30:00+08:00' })).confidence, 0.6, '晚上九点半没有这个习惯');
  assert.equal((await h.ask({ ...bare, amountCents: 30000 })).confidence, 0.6, '300 块不是这个价位');

  // 有吃有买，说不准。
  for (let day = 9; day <= 11; day++) await h.past(day, { categoryId: h.cat('购物') });
  assert.equal((await h.ask(bare)).confidence, 0.6);
});

test('自动记账自己猜的、又没有店名撑着，不拿来当习惯', async (t) => {
  const h = await home(t);
  for (let day = 1; day <= 9; day++) {
    await h.past(day, { source: 'notification', clientId: `cap-${day}`, sourceApp: 'com.eg.android.AlipayGphone', rawText: '你有一笔30.00元的支出' });
  }
  h.says({ evidence: '', confidence: 0.9 });
  const bare = { text: '支付宝 交易提醒 你有一笔35.00元的支出' };
  assert.equal((await h.ask(bare)).confidence, 0.6, '猜错一次，不能拿自己的错当证据');
  assert.doesNotMatch(h.asked(), /12:08 前后/);
});

test('老版本 App 不带收支和时间，照样归得了；收支、时间写错了说清楚', async (t) => {
  const h = await home(t);
  h.says({ evidence: '面馆' });
  assert.equal((await h.ask({ type: undefined, occurredAt: undefined, text: '付款 35 元', merchant: '老王面馆' })).confidence, 0.95);
  for (const [body, code] of [[{ type: 'transfer' }, 'invalid_type'], [{ occurredAt: '昨天中午' }, 'invalid_occurredAt']]) {
    const r = await h.a.post('/ai/classify', { text: '付款 35 元', candidates: h.candidates, ...body }, h.auth);
    assert.deepEqual([r.status, r.json.error.code], [400, code]);
  }
});

test('升级：以前顺带存下来的「关」换成现在的默认；特意选过的不动', () => {
  const src = path.join(__dirname, '..', 'src', 'sql');
  const old = tmpDir('sql-016');
  for (const f of fs.readdirSync(src)) if (Number(f.slice(0, 3)) < 17) fs.copyFileSync(path.join(src, f), path.join(old, f));
  const upgrade = (settings) => {
    const dir = tmpDir('ai-default');
    const before = openDb(dir, { sqlDir: old });
    if (settings !== undefined) before.setMeta('settings', settings);
    before.close();
    const db = openDb(dir);
    const { aiTrigger, aiAutoConfirm, autoConfirmThreshold } = currentSettings(db).capture;
    db.close();
    return [aiTrigger, aiAutoConfirm, autoConfirmThreshold];
  };
  const saved = (capture) => JSON.stringify({ capture, ui: { firstDayOfMonth: 5 } });
  assert.deepEqual(upgrade(undefined), ['auto', true, 0.75], '从没改过设置的');
  assert.deepEqual(upgrade(saved({ autoConfirmThreshold: 0.9, aiTrigger: 'off', aiAutoConfirm: false })), ['auto', true, 0.9]);
  assert.deepEqual(upgrade(saved({ autoConfirmThreshold: 0.75, aiTrigger: 'manual', aiAutoConfirm: false })), ['manual', false, 0.75]);
  assert.deepEqual(upgrade(saved({ autoConfirmThreshold: 0.75, aiTrigger: 'auto', aiAutoConfirm: false })), ['auto', false, 0.75]);
  assert.deepEqual(upgrade('不是 JSON'), ['auto', true, 0.75], '坏掉的设置不挡升级');
});
