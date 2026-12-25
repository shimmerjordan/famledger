'use strict';

// 识别规则的服务端求值（lib/rules_match.js，导入账单用）。和 App 的 capture/classifier.dart 同一套语义：
// 优先级大的先、逐字段取第一个给了值的、contains 区分大小写、写坏的正则当不中。另外钉死正则不能卡住整个进程。

const test = require('node:test');
const assert = require('node:assert/strict');

const { matchRules, REGEX_TIMEOUT_MS } = require('../src/lib/rules_match');

const rule = (o) => ({
  id: 'r', priority: 100, field: 'merchant', op: 'contains', pattern: '', enabled: 1, category_id: null, fund_id: null, account_id: null, ...o,
});
const one = (rules, input) => matchRules(rules, [input])[0];

test('优先级大的先，同级 id 小的先；类别、板块、账户各取第一个给了值的', () => {
  const rules = [
    rule({ id: 'b', pattern: '美团', category_id: '餐饮', fund_id: '家用' }),
    rule({ id: 'a', pattern: '美团', category_id: '外卖' }),
    rule({ id: 'z', priority: 500, pattern: '美团', account_id: '招行' }),
  ];
  assert.deepEqual(one(rules, { merchant: '美团外卖' }), { ruleId: 'z', categoryId: '外卖', fundId: '家用', accountId: '招行' });
  assert.deepEqual(one(rules, { merchant: '饿了么' }), { ruleId: null, categoryId: null, fundId: null, accountId: null });
});

test('看哪一段：merchant / text / app；停用、关键字空着、那一段没文字的都不中；contains 区分大小写', () => {
  const input = { merchant: 'Apple', text: 'Apple 扣款 68 元', app: 'com.tencent.mm' };
  const hit = (o) => one([rule({ category_id: 'c', ...o })], input).categoryId;
  assert.equal(hit({ pattern: '扣款' }), null, '商户里没有');
  assert.equal(hit({ field: 'text', pattern: '扣款' }), 'c');
  assert.equal(hit({ field: 'app', pattern: 'tencent' }), 'c');
  assert.equal(hit({ pattern: 'apple' }), null);
  assert.equal(hit({ pattern: 'Apple', enabled: 0 }), null);
  assert.equal(hit({ pattern: '' }), null);
  assert.equal(one([rule({ op: 'regex', pattern: '.*', category_id: 'c' })], { merchant: '' }).categoryId, null, '空商户连 .* 也不算中');
});

test('正则：写坏了当不中；灾难性回溯到点就停，不拖住别的规则', () => {
  const inputs = [{ merchant: '滴滴出行' }, { merchant: 'a'.repeat(40) }];
  assert.deepEqual(
    matchRules([rule({ op: 'regex', pattern: '^滴滴(出行)?$', category_id: '交通' })], inputs).map((x) => x.categoryId),
    ['交通', null],
  );
  assert.equal(one([rule({ op: 'regex', pattern: '(', category_id: 'c' })], inputs[0]).categoryId, null);

  const t0 = Date.now();
  const hits = matchRules([
    rule({ id: 'bomb', priority: 900, op: 'regex', pattern: '(a+)+b', category_id: 'x' }),
    rule({ id: 'ok', pattern: '滴滴', category_id: '交通' }),
  ], inputs);
  assert.ok(Date.now() - t0 < REGEX_TIMEOUT_MS * 8, `用了 ${Date.now() - t0}ms`);
  assert.deepEqual(hits.map((x) => x.categoryId), ['交通', null], '超时的那条整条不算');
});
