'use strict';

// 给 AI 归类时的参考：这家人以前这样的钱都花在了什么上。不存表、不花 token，问的时候现查。
//
//   spendHabits(db, {type, merchant, amountCents, occurredAt, memberId}) → {shops, moment}
//     shops   名字相近的店归在哪：[{label, categoryId, count}]，同一家排在前面（口径见 lib/merchant_memory.js）
//     moment  近 90 天，差不多这个钟点、这个价位的，各归在哪：[{categoryId, count}]，多的在前
//   leansOn(moment, categoryId) → 这个钟点、这个价位，几乎总是这一类
//
// 通知里常常不写是哪家店（支付宝的「你有一笔 12.50 元的支出」），能看的只剩几点、多少钱。自动记账自己猜的、又没有店名撑着的
// 不算数：不然猜错一次，就会拿自己的错当证据。

const { loadMerchantMemory } = require('./merchant_memory');
const { related } = require('./recurring_detect');
const { shopOf } = require('./subscription_detect');
const { addDays } = require('./perks_schema');
const { CONFIRMED } = require('./stats_sql');

const WINDOW_DAYS = 90;
/** 前后一个半小时算同一个钟点；六折到一六折算同一个价位。 */
const AROUND_MIN = 90;
const CHEAPER = 0.6;
const DEARER = 1.6;
const MAX_SHOPS = 5;
/** 「几乎总是」：见过这么多次，八成以上都是它。 */
const ENOUGH = 8;
const MOSTLY = 0.8;

// 只写了日子的（存成 9 点、12 点整）、到日子自动记的，几点是假的，不看。`+type`：不参与选索引，见 subscription_detect.js。
const MOMENT_SQL = `SELECT category_id AS categoryId, COUNT(*) AS count FROM (
  SELECT category_id, ABS(substr(occurred_at, 12, 2) * 60 + substr(occurred_at, 15, 2) - ?) AS gap FROM transactions
  WHERE ${CONFIRMED} AND +type = ? AND category_id IS NOT NULL AND occurred_at >= ? AND amount_cents BETWEEN ? AND ?
    AND source <> 'recurring' AND substr(occurred_at, 12, 8) NOT IN ('09:00:00', '12:00:00')
    AND (merchant <> '' OR source = 'manual' OR updated_at <> created_at)
) WHERE MIN(gap, 1440 - gap) <= ${AROUND_MIN} GROUP BY category_id ORDER BY count DESC, category_id`;

function similarShops(db, { type, merchant, occurredAt, memberId }) {
  const me = shopOf({ merchant });
  if (!me) return [];
  return loadMerchantMemory(db, { memberId, today: occurredAt?.slice(0, 10) }).items
    .filter((x) => x.type === type && x.categoryId && related(x.key, me.key))
    .sort((a, b) => (b.key === me.key) - (a.key === me.key) || b.count - a.count)
    .slice(0, MAX_SHOPS)
    .map(({ label, categoryId, count }) => ({ label, categoryId, count }));
}

function sameMoment(db, { type, amountCents, occurredAt }) {
  if (!occurredAt || !amountCents) return [];
  const minute = Number(occurredAt.slice(11, 13)) * 60 + Number(occurredAt.slice(14, 16));
  return db.all(
    MOMENT_SQL,
    minute, type, addDays(occurredAt.slice(0, 10), -WINDOW_DAYS), Math.round(amountCents * CHEAPER), Math.round(amountCents * DEARER),
  );
}

const spendHabits = (db, payment) => ({ shops: similarShops(db, payment), moment: sameMoment(db, payment) });

function leansOn(moment, categoryId) {
  const total = moment.reduce((n, x) => n + x.count, 0);
  const mine = moment.find((x) => x.categoryId === categoryId)?.count ?? 0;
  return total >= ENOUGH && mine / total >= MOSTLY;
}

module.exports = { spendHabits, leansOn };
