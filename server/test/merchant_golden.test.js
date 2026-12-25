'use strict';

// 跨语言回归锁：商户名怎么归一化，服务端（lib/subscription_detect.js 的 merchantOf）和客户端
// （app/lib/capture/merchant_memory.dart）必须一模一样 —— 商户记忆由服务端按这个键攒，客户端自己算键去查，
// 两边一旦走样不会报错，只会悄悄对不上。`test/fixtures/merchant_golden.json` 由 `scripts/gen-merchant-golden.js`
// 生成；只有口径真的要改、而且 Dart 那边一起改时才重新生成。

const test = require('node:test');
const assert = require('node:assert/strict');

const { merchantOf, shopOf } = require('../src/lib/subscription_detect');
const golden = require('./fixtures/merchant_golden.json');

test('商户名归一化和黄金样本逐条一致', () => {
  assert.ok(golden.cases.length >= 20, `至少 20 条，实得 ${golden.cases.length}`);
  for (const { raw, key, label, shop } of golden.cases) {
    const m = merchantOf({ merchant: raw });
    assert.deepEqual({ key: m?.key ?? null, label: m?.label ?? null, shop: !!shopOf({ merchant: raw }) }, { key, label, shop }, JSON.stringify(raw));
  }
});

test('末尾的括号：里面有另一半的留着，落单的去掉', () => {
  assert.equal(merchantOf({ merchant: '盒马鲜生（浦东店）' }).label, '盒马鲜生(浦东店)');
  assert.equal(merchantOf({ merchant: '腾讯视频）' }).label, '腾讯视频');
  assert.equal(merchantOf({ merchant: '盒马鲜生（浦东店）' }).key, merchantOf({ merchant: '盒马鲜生 浦东店' }).key);
});
