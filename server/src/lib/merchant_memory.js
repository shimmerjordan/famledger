'use strict';

// 商户记忆：「这家店上次归到哪，下次就归到哪」。不另存表，每次直接从流水里算 —— 改了流水，记忆就跟着变。
//
//   merchantMemory(rows, live, {memberId}) → {items, find(type, merchant)}   纯函数
//   loadMerchantMemory(db, {memberId, today})                                 查库 + 上面那个
//
// 口径：
//   · 看最近 WINDOW_DAYS 天确认过的支出 / 收入，按「类型 + 归一化商户」分组（subscription_detect.merchantOf：去支付渠道前缀、
//     长串数字、标点空白）。商户名空着的不算 —— 拿备注顶替，「午饭」「红包」会变成一家店。只写了「支付宝」「交易提醒」的
//     也不算（shopOf）：那是渠道，不是店，记住了就会把走支付宝的每一笔都归成同一类。
//   · 类别、板块、账户**跟着最近一次亲手定的走**。亲手 = 手动记的，或者记完以后又改过、确认过的（updated_at ≠ created_at）；
//     自动记账、导入时猜的不算亲手，否则猜错一次就会拿自己的错当证据。没有亲手定过的，取最近 AUTO_RECENT 笔里最多的那个。
//   · 一家人在同一家店各花各的：板块、账户先看这个成员自己的记录，没有才看全家的；类别全家共用。
//   · stable（稳，自动入账可以直接用）= 类别、板块都稳：亲手定过的，最近 HAND_RECENT 次过半和最新一次一致；没有亲手的，
//     最近 AUTO_RECENT 笔里至少 AUTO_AGREE 笔一致（Actual Budget 自动建规则也是这条线）。
//   · 已归档 / 已删 / 收支方向不对的先滤掉再选：上次归到的板块收起来了，就看再上一次。

const { CONFIRMED } = require('./stats_sql');
const { addDays } = require('./perks_schema');
const { shopOf } = require('./subscription_detect');
const v = require('./validate');

const WINDOW_DAYS = 400;
const HAND_RECENT = 3;
const AUTO_RECENT = 5;
const AUTO_AGREE = 3;
/** 接口最多回这么多家，最近去过的在前；App 整份缓存在本机，断网也能联想。 */
const MAX_ITEMS = 500;
/** 拿记忆当类别时的把握：稳的过得了自动入账的门槛（默认 0.75），不稳的过不了、进「待确认」。App 端用同样的两个数。 */
const STABLE_CONFIDENCE = 0.9;
const UNSTABLE_CONFIDENCE = 0.6;

/**
 * 参数：occurred_at 的下界。`+type` 让这一项不参与选索引（见 subscription_detect 的 CANDIDATE_TX_SQL）；
 * 一户人家 400 天到不了 2 万笔，真到了只看最近的 2 万笔。
 */
const MEMORY_TX_SQL =
  'SELECT id, type, amount_cents, currency, occurred_at, account_id, fund_id, category_id, member_id, merchant, source, created_at, updated_at' +
  ` FROM transactions WHERE ${CONFIRMED} AND +type IN ('expense', 'income') AND merchant <> '' AND occurred_at >= ?` +
  ' ORDER BY occurred_at DESC, id DESC LIMIT 20000';

const byHand = (row) => row.source === 'manual' || row.updated_at !== row.created_at;
const cmp = (a, b) => (a < b ? -1 : a > b ? 1 : 0);

/** 出现最多的值；一样多取排在前面的（rows 从新到旧，就是最近的）。 */
function mostCommon(values) {
  const count = new Map();
  for (const x of values) count.set(x, (count.get(x) || 0) + 1);
  let best = null;
  for (const [value, n] of count) if (best === null || n > best.n) best = { value, n };
  return best;
}

/** 这一列该填什么：rows 从新到旧，usable 滤掉已经不能用的值。 */
function choose(rows, col, usable) {
  const known = rows.filter((r) => r[col] && usable(r[col]));
  // 比「什么时候定的」而不是「什么时候花的」：补记上个月的一笔、回头改掉一笔旧的，都是最新的主意。
  const hand = known.filter(byHand).sort((a, b) => cmp(b.updated_at, a.updated_at));
  if (hand.length) {
    const value = hand[0][col];
    const recent = hand.slice(0, HAND_RECENT);
    return { value, stable: recent.filter((r) => r[col] === value).length * 2 > recent.length };
  }
  const best = mostCommon(known.slice(0, AUTO_RECENT).map((r) => r[col]));
  return best ? { value: best.value, stable: best.n >= AUTO_AGREE } : { value: null, stable: false };
}

/** 近几次的金额、币种都一样才给（话费、订阅、早餐套餐）；只有一次说明不了什么。 */
function fixedAmount(rows) {
  const recent = rows.slice(0, HAND_RECENT);
  const same = recent.length >= 2 && recent.every((r) => r.amount_cents === recent[0].amount_cents && r.currency === recent[0].currency);
  return same ? recent[0].amount_cents : null;
}

/**
 * @param {object[]} rows 流水行（MEMORY_TX_SQL 的列），从新到旧
 * @param {{categories: Map<string,string>, funds: Set<string>, accounts: Set<string>}} live 还能用的类别（id → 收支）、板块、账户
 * @param {{memberId?: string|null}} [opts]
 */
function merchantMemory(rows, live, { memberId = null } = {}) {
  const groups = new Map(); // `类型|key` → {key, type, rows, labels}
  for (const row of rows) {
    const m = shopOf({ merchant: row.merchant });
    if (!m) continue;
    const id = `${row.type}|${m.key}`;
    if (!groups.has(id)) groups.set(id, { key: m.key, type: row.type, rows: [], labels: [] });
    const g = groups.get(id);
    g.rows.push(row);
    g.labels.push(m.label);
  }

  const byKey = new Map();
  for (const [id, g] of groups) {
    const own = memberId ? g.rows.filter((r) => r.member_id === memberId) : [];
    const mine = own.length ? own : g.rows;
    const category = choose(g.rows, 'category_id', (x) => live.categories.get(x) === g.type);
    const fund = choose(mine, 'fund_id', (x) => live.funds.has(x));
    const account = choose(mine, 'account_id', (x) => live.accounts.has(x));
    byKey.set(id, {
      key: g.key,
      label: mostCommon(g.labels).value,
      type: g.type,
      categoryId: category.value,
      fundId: fund.value,
      accountId: account.value,
      amountCents: fixedAmount(g.rows),
      currency: g.rows[0].currency,
      count: g.rows.length,
      stable: category.stable && fund.stable,
      lastOn: g.rows[0].occurred_at.slice(0, 10),
    });
  }

  return {
    items: [...byKey.values()].sort((a, b) => cmp(b.lastOn, a.lastOn) || b.count - a.count || cmp(a.key, b.key)),
    /** 这家店记得什么；没见过回 null。 */
    find(type, merchant) {
      const m = shopOf({ merchant });
      return (m && byKey.get(`${type}|${m.key}`)) || null;
    },
  };
}

/** 没归档、没删的类别 / 板块 / 账户；债务的内部账户不算账户。 */
function liveRefs(db) {
  const live = (table, cols, extra = '') => db.all(`SELECT ${cols} FROM ${table} WHERE archived = 0 AND deleted_at IS NULL${extra}`);
  return {
    categories: new Map(live('categories', 'id, kind').map((c) => [c.id, c.kind])),
    funds: new Set(live('funds', 'id').map((f) => f.id)),
    accounts: new Set(live('accounts', 'id', " AND kind <> 'debt'").map((a) => a.id)),
  };
}

function loadMerchantMemory(db, { memberId = null, today = v.localDay() } = {}) {
  return merchantMemory(db.all(MEMORY_TX_SQL, addDays(today, -WINDOW_DAYS)), liveRefs(db), { memberId });
}

module.exports = {
  WINDOW_DAYS, MAX_ITEMS, STABLE_CONFIDENCE, UNSTABLE_CONFIDENCE, MEMORY_TX_SQL,
  merchantMemory, loadMerchantMemory,
};
