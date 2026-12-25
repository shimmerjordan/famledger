'use strict';

// 识别规则求值（服务端版，导入账单用）。App 识别通知时跑的是 app/lib/capture/classifier.dart 里的同一套，两边必须一致：
//
//   · 停用的、关键字空着的不算；priority **大**的先，同级 id 小的先；
//   · 一条条往下找，类别 / 板块 / 账户各取第一个给了值的 —— 一条规则可以只管板块，另一条只管类别；
//   · contains 区分大小写；正则写坏了当作不中。
//
// 正则是家里人自己写的，写成 `(a+)+b` 这种，遇上长一点的文字能跑到天荒地老。App 上只卡自己，服务端只有一个线程、
// 会把全家一起卡住：所以正则放进 vm 里带超时跑（V8 的正则回溯能被 vm 的超时打断），超时的这条规则当作不中。

const vm = require('node:vm');

const REGEX_TIMEOUT_MS = 250;
/** 只看开头这么长：商户 + 备注 + 分类都在里面了，后面的多半是订单号。 */
const MAX_SUBJECT = 500;

const REGEX_SCRIPT = new vm.Script('(() => { const re = new RegExp(pattern); return subjects.map((s) => re.test(s)); })()');

function regexHits(pattern, subjects) {
  try {
    return REGEX_SCRIPT.runInContext(vm.createContext({ pattern, subjects }), { timeout: REGEX_TIMEOUT_MS });
  } catch {
    return subjects.map(() => false);
  }
}

const cmp = (a, b) => (a < b ? -1 : a > b ? 1 : 0);

/**
 * 一批文字各中哪些规则。整批一起算：每条正则只编译一次、只进一次 vm。
 * @param {object[]} rules rules 表的行（snake_case）
 * @param {{merchant?: string, text?: string, app?: string}[]} inputs
 * @returns {{ruleId: string|null, categoryId: string|null, fundId: string|null, accountId: string|null}[]} 和 inputs 一一对应
 */
function matchRules(rules, inputs) {
  const hits = inputs.map(() => ({ ruleId: null, categoryId: null, fundId: null, accountId: null }));
  const ordered = rules
    .filter((r) => r.enabled && r.pattern)
    .sort((a, b) => b.priority - a.priority || cmp(a.id, b.id));
  for (const rule of ordered) {
    const field = rule.field === 'merchant' || rule.field === 'app' ? rule.field : 'text';
    const subjects = inputs.map((x) => String(x[field] || '').slice(0, MAX_SUBJECT));
    const matched = rule.op === 'regex' ? regexHits(rule.pattern, subjects) : subjects.map((s) => s.includes(rule.pattern));
    subjects.forEach((s, i) => {
      if (!s || !matched[i]) return;
      hits[i].ruleId ??= rule.id;
      hits[i].categoryId ??= rule.category_id;
      hits[i].fundId ??= rule.fund_id;
      hits[i].accountId ??= rule.account_id;
    });
  }
  return hits;
}

module.exports = { REGEX_TIMEOUT_MS, matchRules, regexHits };
