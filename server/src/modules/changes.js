'use strict';

// 同步游标。客户端拿着上次的 `next` 来问「seq 比这个大的都给我」，一次请求跨
// 所有可同步的表，按 seq 升序取一页。含软删的墓碑行（带 deletedAt），客户端据此
// 删本地行。members 永远剔掉口令散列。
//
// `limit` 是跨表总数，不是每表；`next` 是本页返回的最大 seq。由于每写一行都取
// 一个新的 seq（没有两行共用一个），按 `since = next` 接着问不会漏行。
//
// `epoch` 是这个库的编号，从备份恢复、重新建库就换一个。seq 会跟着倒回去，客户端拿着旧库的
// 进度接着问会漏掉一截，看到编号变了要自己从 0 再来。

const { sendJson } = require('../lib/router');
const { rowToJson } = require('../lib/db');
const v = require('../lib/validate');

const DEFAULT_LIMIT = 500;
const MAX_LIMIT = 2000;

/**
 * 参与同步的表，以及各自哪些列要还原成布尔/JSON。
 * 加同步表 = 在这里加一行（响应里的键名就是表名）。
 */
const SYNCED = [
  ['members', { omit: ['password_hash'], bools: ['archived'] }],
  ['accounts', { bools: ['archived'], json: ['match_hints', 'value_log'] }],
  ['funds', { bools: ['archived', 'is_default'], json: ['opening_balances', 'calibrated_at'] }],
  ['categories', { bools: ['archived'] }],
  ['transactions', { json: ['tags'], bools: ['off_balance'] }],
  ['budgets', {}],
  ['rules', { bools: ['enabled'] }],
  ['assets', { bools: ['archived'], json: ['origin'] }],
  ['holdings', { bools: ['archived'] }],
  ['platforms', { bools: ['archived'], json: ['aliases'] }],
  ['memberships', { bools: ['archived', 'is_trial'], json: ['pay_pattern', 'origin'] }],
  ['benefits', { bools: ['archived', 'remind'], json: ['quota', 'limits', 'origin'] }],
  ['benefit_events', {}],
  ['debts', { bools: ['archived', 'counted'], json: ['memo_log'] }],
  ['recurring', { bools: ['enabled', 'amount_varies', 'off_balance'] }],
];

module.exports = (ctx) => {
  const { db } = ctx;

  function changes(req, res, reqCtx) {
    const q = reqCtx.query;
    const since = q.since === undefined || q.since === '' ? 0 : v.int(q.since, 'since', { min: 0 });
    const limit = q.limit === undefined || q.limit === '' ? DEFAULT_LIMIT : v.int(q.limit, 'limit', { min: 1, max: MAX_LIMIT });

    const buckets = {};
    const pending = [];
    for (const [table, opts] of SYNCED) {
      buckets[table] = [];
      // limit + 1 per table: enough to know whether anything is left over once
      // every table's rows are merged and cut at `limit`.
      const rows = db.all(`SELECT * FROM ${table} WHERE seq > ? ORDER BY seq ASC LIMIT ?`, since, limit + 1);
      for (const row of rows) pending.push({ table, opts, row, seq: Number(row.seq) });
    }
    pending.sort((a, b) => a.seq - b.seq);

    const more = pending.length > limit;
    let next = since;
    for (const item of pending.slice(0, limit)) {
      buckets[item.table].push(rowToJson(item.row, item.opts));
      if (item.seq > next) next = item.seq;
    }

    sendJson(res, 200, { since, next, more, epoch: db.meta('epoch', ''), ...buckets });
  }

  return {
    name: 'changes',
    routes: [{ method: 'GET', pattern: '/changes', handler: changes, maxBody: 0 }],
  };
};

module.exports.SYNCED = SYNCED;
