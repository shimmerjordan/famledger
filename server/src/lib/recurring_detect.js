'use strict';

// 周期账单里不碰库的那部分：日期怎么往前推、两笔是不是同一笔账、从流水里认出每月固定的收支。
//
//   firstOnOrAfter(anchor, period, day)   从锚点起，不早于 day 的第一期
//   nextAfter(rule, day)                  day 之后的下一期
//   sameBill(rule, tx)                    这笔流水是不是这条周期账单的一期（日子由调用方按 WINDOW_DAYS 先筛）
//   sameMoney(auto, tx)                   名字对不上时的第二道：工资，和还没对上过真账的手建规则
//   detectRecurring(txs, opts)            → 建议列表（只找按月的）
//   RECURRING_TX_SQL                      候选流水（参数：occurred_at 的下界）
//
// 「同一笔账」（记重了比不记更糟，所以宁可认不出）：
//   · 类型、币种相同；转账还要同一对账户（或同一对板块），金额差 7.5% 以内，金额不固定的不看金额；
//   · 支出 / 收入先看名字：商户（没写就拿备注）对得上，金额差 7.5% 以内；金额不固定的放宽到 5 倍，但账户不能冲突；
//   · 写了商户却对不上，就不是同一笔 —— 两门 800 元的课不会互相顶掉。例外在 sameMoney：工资，和第一次对账的手建规则；
//   · 没写商户、备注也看不出来：金额要一分不差、账户不冲突，并且类别相同；通知抓来的类别是猜的，账户相同（猜的也算）也行。
//     手记的连类别都没写、通知说不准是哪个账户，不是小钱就行：微信付款的通知从来不写商户。
//
// 「发现」的口径（Sure 的周期识别也是 ≥3 次、7.5%、45 天、日号浮动 5 天）：
//   · 同一商户（转账按账户对）出现 ≥3 个不同的日子，间隔 25–35 天的占 75% 以上，日号离常见的那天 5 天以内的占 75% 以上，
//     最近 45 天内还出现过；
//   · 整个商户看不出规律的，再按金额分档看（一家人的两份工资都叫「工资」）；成立的各档合起来要占这个商户的 75% 以上，
//     不然常去的店里恰好有三笔同价也会冒出来；
//   · 跳过：系统自动记的、债务往来、跨币种转账、已经有规则的、忽略过的、和板块「每月固定进账」是同一笔的。

const { CONFIRMED } = require('./stats_sql');
const { addDays, addPeriod } = require('./perks_schema');
const { merchantOf } = require('./subscription_detect');

const PERIODS = ['week', 'month', 'quarter', 'year'];
/** 真账和到期日允许差几天。 */
const WINDOW_DAYS = { week: 2, month: 5, quarter: 10, year: 15 };
const MAX_WINDOW = Math.max(...Object.values(WINDOW_DAYS));
/** 一个周期最长多少天：用来估从第几期开始找，估少不估多。 */
const LONGEST = { week: 7, month: 31, quarter: 92, year: 366 };
const TOLERANCE = 0.075;
/** 金额不固定的最多差这么多倍：99 的话费不会认成在营业厅买的 2000 块手机。 */
const SPREAD = 5;

const DETECT_DAYS = 400;
const MIN_TIMES = 3;
const REGULAR = 0.75;
const GAP = { min: 25, max: 35 };
const DAY_SLACK = 5;
const RECENT_DAYS = 45;
const MAX_SUGGESTIONS = 12;
/** 不看名字、只凭金额认支出时，至少要这么多（分）：15 块的会员和 15 块的咖啡太容易撞上。 */
const NOT_SMALL = 10000;

/** 同 CANDIDATE_TX_SQL：按 occurred_at 走 idx_tx_occurred；真到了 2 万笔，只看最近的 2 万笔。 */
const RECURRING_TX_SQL =
  'SELECT id, type, amount_cents, currency, to_currency, occurred_at, account_id, to_account_id, fund_id, to_fund_id,' +
  ` category_id, member_id, merchant, note, source FROM transactions WHERE ${CONFIRMED} AND source <> 'recurring' AND occurred_at >= ?` +
  ' ORDER BY occurred_at DESC, id DESC LIMIT 20000';

const cmp = (a, b) => (a < b ? -1 : a > b ? 1 : 0);
const dayOf = (tx) => String(tx.occurred_at).slice(0, 10);
const daysBetween = (a, b) => Math.round((Date.parse(`${b}T00:00:00Z`) - Date.parse(`${a}T00:00:00Z`)) / 86400000);
const near = (a, b) => Math.abs(a - b) <= Math.max(a, b) * TOLERANCE;
const within = (a, b, times) => Math.min(a, b) === 0 || Math.max(a, b) <= Math.min(a, b) * times;

// ── 日期 ───────────────────────────────────────────────────────────────

/** 第 k 期。每次都从锚点重新算：1/31 的下一期是 2/28，再下一期还是 3/31。 */
const occurrence = (anchor, period, k) => (period === 'week' ? addDays(anchor, 7 * k) : addPeriod(anchor, period, k));

function firstOnOrAfter(anchor, period, day) {
  let k = Math.max(0, Math.floor(daysBetween(anchor, day) / LONGEST[period]));
  while (occurrence(anchor, period, k) < day) k++;
  return occurrence(anchor, period, k);
}

const nextAfter = (rule, day) => firstOnOrAfter(rule.anchor_on, rule.period, addDays(day, 1));

// ── 是不是同一笔 ───────────────────────────────────────────────────────

/**
 * 银行说钱付给了「支付宝」「财付通」：只说明是绑卡付的，没说是哪家店。CHANNEL 按账户类型认，看的是商户名、通知原文、
 * 哪个应用（哪份账单）说的；CHANNEL_NAME 是商户名里除了渠道什么都没有。
 */
const CHANNEL = { alipay: /支付宝|alipay/i, wechat: /财付通|微信|tencent\.mm/i };
/** 写明了用的是钱包里自己的钱。 */
const OWN_MONEY = /零钱|余额/;
/** 写着一张卡：「您尾号5678的」「建设银行(5678)」。 */
const BANK_CARD = /尾号|卡号|[(（]\d{4}[)）]|银行|信用卡|储蓄卡/;
const CHANNEL_NAME = /^(?:支付宝|财付通|微信|京东支付|云闪付|银联|美团支付|抖音支付|快捷支付|网上支付|alipay)(?:支付|付款|扣款|消费|转账|中国|网络技术|科技|有限公司)*$/;

/** 这笔是不是用 `kind` 这种账户绑的卡付的：账上写的是支付宝、微信，银行（或者支付宝的账单）说钱是从卡里走的。 */
const paidByCard = (kind, tx) => !!CHANNEL[kind]?.test(`${tx.merchant || ''} ${tx.raw_text || ''} ${tx.source_app || ''}`);
/** 钱走的哪个钱包：'alipay' / 'wechat'，看不出来回 undefined。`own` = 只认钱包自己推的（或者它的账单里的），银行说的不算。 */
const walletOf = (tx, own = false) => Object.keys(CHANNEL).find((kind) => (own ? CHANNEL[kind].test(tx.source_app || '') : paidByCard(kind, tx)));

/** 通知、分享抓来的，账单导进来的。 */
const MACHINE = new Set(['notification', 'share', 'import']);
/**
 * 抓来的（账单里的）tx 不会出自 `kind` 这种账户：现金付的没有通知、也进不了账单；一个钱包说的，不会是从另一个钱包走的。
 * 银行卡、信用卡有可能，钱包绑着它。
 */
function denies(kind, tx) {
  if (!MACHINE.has(tx.source)) return false;
  const wallet = walletOf(tx, true) ?? walletOf(tx);
  return kind === 'cash' || (!!CHANNEL[kind] && !!wallet && wallet !== kind);
}
/** 通知原文说的是钱退回来了（和 app/lib/capture/parser.dart 的 _refundRe 是一回事）。 */
const REFUND = /退款|退回|退还|退货|退票|返还|撤销|冲正/;
/** 钱包自己推的一笔支出（退款），账户写着它，又没写明用的是零钱、余额：只说明走了它，钱也可能出自（退回）绑的卡，账户算猜的。 */
const viaWallet = (kind, tx) => (tx.type === 'expense' || REFUND.test(tx.raw_text || '')) && tx.source !== 'import' && MACHINE.has(tx.source)
  && !!CHANNEL[kind] && walletOf(tx, true) === kind && !OWN_MONEY.test(tx.raw_text || '');

/** 名字看得出是在还贷的。 */
const LOAN = /贷|月供|按揭|分期|还款|信用卡|花呗|借呗|白条/;

/** 写的是哪家店（merchantOf 的结果）；没写、或者只写了付款渠道，就是 null。 */
function shopOf(tx) {
  const who = merchantOf(tx);
  return who && !CHANNEL_NAME.test(who.key) ? who : null;
}

/** 「国家电网」和「国家电网上海市电力公司」是同一家；一个字的不算，太容易撞上。 */
const related = (a, b) => a === b || (Math.min(a.length, b.length) >= 2 && (a.includes(b) || b.includes(a)));

/**
 * @param {object} rule recurring 行（snake_case）；`account_kind` = 它的账户是哪种，绑卡付的靠它认
 * @param {object} tx   流水行，或者还没落库的那几列；哪一边的账户是猜的，就当没写（给 null），猜的是哪个放在 `hunch`
 */
function sameBill(rule, tx) {
  if (tx.type !== rule.type || tx.currency !== rule.currency) return false;
  const close = near(rule.amount_cents, tx.amount_cents);
  if (rule.type === 'transfer') {
    if (!rule.account_id) return !tx.account_id && tx.fund_id === rule.fund_id && tx.to_fund_id === rule.to_fund_id && (close || !!rule.amount_varies);
    const sides = ['account_id', 'to_account_id'].filter((k) => tx[k]);
    if (sides.length === 0 || sides.some((k) => tx[k] !== rule[k])) return false;
    return sides.length === 2 ? close || !!rule.amount_varies : tx.amount_cents === rule.amount_cents; // 有一边是猜的，就得一分不差
  }
  const byCard = paidByCard(rule.account_kind, tx);
  const clash = tx.account_id ? !!rule.account_id && rule.account_id !== tx.account_id && !byCard : denies(rule.account_kind, tx);
  const who = shopOf(tx);
  const names = [rule.match_key, merchantOf({ merchant: rule.name })?.key].filter(Boolean);
  if (who && names.some((k) => related(k, who.key))) {
    return close || (!!rule.amount_varies && !clash && within(rule.amount_cents, tx.amount_cents, SPREAD));
  }
  if (who && !who.fromNote) return false;
  // 只写了「支付宝」的，小钱不认：15 块的会员和 15 块的咖啡，银行那边看着一样。
  if (!who && merchantOf({ merchant: tx.merchant }) && tx.amount_cents < NOT_SMALL) return false;
  if (clash || tx.amount_cents !== rule.amount_cents) return false;
  if (tx.category_id && tx.category_id === rule.category_id) return true;
  const large = tx.amount_cents >= NOT_SMALL;
  if (tx.source === 'manual') return !tx.category_id && large;
  const from = tx.account_id || tx.hunch;
  return (!!from && (from === rule.account_id || byCard)) || (!tx.account_id && large);
}

/**
 * 名字对不上时的第二道。自己起的名字（「房贷」「工资」、板块名）和通知、账单里的公司名本来就对不上，只看名字会记两遍。
 *   · 收入：同一个账户、数目差不多就是它 —— 工资每月到手的数本来就会差一点。没写账户的，类别也得一样，或者一分不差。
 *     手记的写明了是别的收入（奖金、转账）就不是；周期账单里另有名字的，手记的还是只看名字。
 *   · 支出：机器记的、账户对得上、一分不差、不是小钱，而且这条规则还没和真账对上过（fresh）。
 *     对上一次就记住了人家叫什么（match_key），以后只看名字。
 * @param {object} auto 自动记的那笔（或者规则）：type / amount_cents / currency / account_id / category_id，外加 fresh、income_fund_id
 */
function sameMoney(auto, tx) {
  if (tx.type !== auto.type || tx.currency !== auto.currency || tx.type === 'transfer') return false;
  const manual = tx.source === 'manual';
  const exact = tx.amount_cents === auto.amount_cents;
  const here = !!tx.account_id && tx.account_id === auto.account_id;
  const vague = !tx.account_id && !denies(auto.account_kind, tx);
  if (tx.type === 'expense') {
    return !!auto.fresh && !manual && exact && tx.amount_cents >= NOT_SMALL && (here || vague || paidByCard(auto.account_kind, tx));
  }
  if (!(here || vague || (tx.account_id && !auto.account_id)) || !near(tx.amount_cents, auto.amount_cents)) return false;
  const kind = !!tx.category_id && tx.category_id === auto.category_id;
  if (!manual) return here || kind || exact;
  return (kind || !tx.category_id) && (!!auto.income_fund_id || !merchantOf(tx));
}

// ── 发现 ───────────────────────────────────────────────────────────────

/** 这笔算哪一组；不参与识别的回 null。 */
function groupOf(tx, debtAccounts) {
  if (tx.type !== 'transfer') {
    const m = merchantOf(tx);
    return m ? { key: `${tx.type}|${tx.currency}|${m.key}`, label: m.label } : null;
  }
  if (tx.to_currency || debtAccounts.has(tx.account_id) || debtAccounts.has(tx.to_account_id)) return null;
  const pair = tx.account_id ? `a:${tx.account_id}>${tx.to_account_id}` : `f:${tx.fund_id}>${tx.to_fund_id}`;
  return { key: `transfer|${tx.currency}|${pair}`, label: merchantOf(tx)?.label || '' };
}

const dayNo = (day) => Number(day.slice(8, 10));
/** 两个日号隔几天：31 号和 1 号只差一天。 */
function daysApart(a, b) {
  const d = Math.abs(a - b);
  return Math.min(d, 31 - d);
}

/** 这几次通常是几号：离其它各次最近的那个日号，一样近取最近的一次。 */
function usualDay(days) {
  let best = null;
  for (const day of [...days].reverse()) {
    const n = dayNo(day);
    const sum = days.reduce((s, x) => s + daysApart(n, dayNo(x)), 0);
    if (best === null || sum < best.sum) best = { n, sum };
  }
  return best.n;
}

/** 这一组是不是每月一次；是就回「通常几号」，不是回 null。items 从旧到新。 */
function monthlyDay(items, today) {
  const days = [...new Set(items.map((it) => it.day))];
  // 同一天常有两笔（两个孩子各交一份学费）：照着其中一笔建规则会漏掉另一笔，不如不建议。
  if (days.length < MIN_TIMES || items.length > days.length / REGULAR) return null;
  if (daysBetween(days[days.length - 1], today) > RECENT_DAYS) return null;
  const share = (list, ok) => list.filter(ok).length / list.length;
  const gaps = days.slice(1).map((d, i) => daysBetween(days[i], d));
  if (share(gaps, (g) => g >= GAP.min && g <= GAP.max) < REGULAR) return null;
  const n = usualDay(days);
  if (share(days, (d) => daysApart(dayNo(d), n) <= DAY_SLACK) < REGULAR) return null;
  const amounts = items.slice(-6).map((it) => it.tx.amount_cents);
  return within(Math.min(...amounts), Math.max(...amounts), SPREAD) ? n : null;
}

/** 按金额分档：从小到大，和这一档最低的差 7.5% 以内算同一档；每档里再排回时间顺序。 */
function bandsOf(items) {
  const bands = [];
  for (const it of [...items].sort((a, b) => a.tx.amount_cents - b.tx.amount_cents)) {
    const band = bands[bands.length - 1];
    if (band && near(band[0].tx.amount_cents, it.tx.amount_cents)) band.push(it);
    else bands.push([it]);
  }
  return bands.map((band) => band.sort(oldestFirst));
}

const oldestFirst = (a, b) => cmp(a.tx.occurred_at, b.tx.occurred_at) || cmp(a.tx.id, b.tx.id);

/** 最常见的写法，一样多取最近的；全空着回空串。 */
function labelOf(items) {
  const count = new Map();
  for (const { label } of items) if (label) count.set(label, (count.get(label) || 0) + 1);
  let best = '';
  for (const { label } of [...items].reverse()) if (label && (!best || count.get(label) > count.get(best))) best = label;
  return best;
}

/** 忽略过没有。按金额分档的那种，金额差不多就算同一个（涨了两块钱不该又冒出来）。 */
function isIgnored(ignored, groupKey, amountCents) {
  if (amountCents === null) return ignored.has(groupKey);
  for (const key of ignored) {
    if (key.startsWith(`${groupKey}|`) && near(Number(key.slice(groupKey.length + 1)), amountCents)) return true;
  }
  return false;
}

/** 一条规则对应的建议键（整个商户的、按金额分档的两种写法），删规则时一起记进忽略。 */
function keysOfRule(rule) {
  const who = rule.type === 'transfer'
    ? (rule.account_id ? `a:${rule.account_id}>${rule.to_account_id}` : `f:${rule.fund_id}>${rule.to_fund_id}`)
    : rule.match_key;
  const key = `${rule.type}|${rule.currency}|${who}`;
  return [key, `${key}|${rule.amount_cents}`];
}

/**
 * @param {object[]} txs RECURRING_TX_SQL 的行
 * @param {object} opts
 * @param {string} opts.today
 * @param {object[]} [opts.rules]           还在的周期账单（停用的也算：停了就是不想记）
 * @param {Set<string>} [opts.taken]        已经算作某一期的流水 id
 * @param {Set<string>} [opts.ignored]      忽略过的键
 * @param {Set<string>} [opts.debtAccounts] 债务的内部账户
 * @param {object[]} [opts.incomes]         板块的每月固定进账 {accountId, amountCents}
 * @param {(tx: object) => string} [opts.transferName] 转账没写名目时叫什么
 */
function detectRecurring(txs, {
  today, rules = [], taken = new Set(), ignored = new Set(), debtAccounts = new Set(), incomes = [], transferName = () => '转账',
}) {
  const groups = new Map();
  for (const tx of txs) {
    const day = dayOf(tx);
    const group = day <= today ? groupOf(tx, debtAccounts) : null;
    if (!group) continue;
    if (!groups.has(group.key)) groups.set(group.key, []);
    groups.get(group.key).push({ tx, day, label: group.label });
  }

  const out = [];
  const suggest = (groupKey, items, day, banded) => {
    const last = items[items.length - 1].tx;
    const amountVaries = items.slice(-3).some((it) => !near(it.tx.amount_cents, last.amount_cents));
    if (items.some((it) => taken.has(it.tx.id))) return;
    if (isIgnored(ignored, groupKey, banded ? last.amount_cents : null)) return;
    if (rules.some((r) => sameBill({ ...r, amount_varies: r.amount_varies || amountVaries }, last))) return;
    if (last.type === 'income' && incomes.some((x) => x.accountId === last.account_id && near(x.amountCents, last.amount_cents))) return;
    const lastOn = dayOf(last);
    const after = addDays(lastOn, 15); // 早到了几天的下一期别又落在这个月
    out.push({
      key: banded ? `${groupKey}|${last.amount_cents}` : groupKey,
      type: last.type,
      name: labelOf(items) || (last.type === 'transfer' ? transferName(last) : ''),
      amountCents: last.amount_cents,
      amountVaries,
      currency: last.currency,
      accountId: last.account_id,
      toAccountId: last.to_account_id,
      fundId: last.fund_id,
      toFundId: last.to_fund_id,
      categoryId: last.category_id,
      memberId: last.member_id,
      period: 'month',
      day,
      count: items.length,
      lastOn,
      nextOn: firstOnOrAfter(`${lastOn.slice(0, 4)}-01-${String(day).padStart(2, '0')}`, 'month', after > today ? after : today),
      transactionId: last.id,
    });
  };

  for (const [key, list] of groups) {
    const items = list.sort(oldestFirst);
    const day = monthlyDay(items, today);
    if (day !== null) {
      suggest(key, items, day, false);
      continue;
    }
    const steady = bandsOf(items).map((band) => ({ band, day: monthlyDay(band, today) })).filter((x) => x.day !== null);
    if (steady.reduce((n, x) => n + x.band.length, 0) / items.length < REGULAR) continue;
    for (const x of steady) suggest(key, x.band, x.day, true);
  }
  return out.sort((a, b) => b.amountCents - a.amountCents || cmp(a.key, b.key)).slice(0, MAX_SUGGESTIONS);
}

module.exports = {
  PERIODS, WINDOW_DAYS, MAX_WINDOW, DETECT_DAYS, RECURRING_TX_SQL,
  NOT_SMALL, LOAN, daysBetween, firstOnOrAfter, nextAfter, near, related, shopOf, walletOf, paidByCard, denies, viaWallet, REFUND, OWN_MONEY, BANK_CARD, sameBill, sameMoney, keysOfRule, detectRecurring,
};
