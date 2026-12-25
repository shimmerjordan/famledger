'use strict';

// 周期账单：房贷、话费、工资、每月转存，到日子自动记一笔**真流水**（source = 'recurring'），不另设「计划 / 实际」两套数。
//
//   · 什么时候跑：服务启动时、每小时、以及规则保存后。服务停过几天，起来就补齐（一条最多补 24 期）。
//   · 建规则不往回补：从今天往后的第一期开始。改「下一次」、换周期、停用再启用，也都从今天往后重新起算。
//   · 金额不固定的（电费）到期先按上次的金额记成「待确认」。
//   · 真账先到（通知、导入、手记）：这一期就算有了，不再记。真账后到：自动记的那笔让位（软删），在它上面定好的类别、
//     板块、备注带给真的那笔。导入账单只替换还待确认的；已经确认的，在导入预览里标成重复、默认不勾。
//   · 一期只付一次：对上过真账了，又来一条说法不同的（银行只写「支付宝」、自己又手记一遍），也是这一期。
//   · 一样的规则只留一条：两个人各建一条房贷，后建的先拦下问一声（409 recurring_exists）。债务里记了还款，就是房贷这一期。
//   · 跟着最近一期走：改了最近一期的金额、账户、类别……以后就按新的记；真账带来的新金额也算。改更早的不影响规则。
//   · 每一期只记一次（recurring_runs 的主键 = 规则 + 日子）：用户删掉某一期，不会被补回来。
//   · 删规则 = 以后不记，已记下的流水不动；这一笔也不再出现在「发现」里。
//
// 「是不是同一笔」「每月固定的有哪些」在 lib/recurring_detect.js。板块的「每月固定进账」是另一套（fund_income.js）。

const { HttpError, sendJson } = require('../lib/router');
const { makeCrud } = require('../lib/crud');
const { rowToJson } = require('../lib/db');
const { addDays } = require('../lib/perks_schema');
const { merchantOf } = require('../lib/subscription_detect');
const {
  PERIODS, WINDOW_DAYS, MAX_WINDOW, DETECT_DAYS, RECURRING_TX_SQL,
  daysBetween, firstOnOrAfter, nextAfter, near, related, shopOf, sameBill, sameMoney, denies, keysOfRule, detectRecurring,
} = require('../lib/recurring_detect');
const { rootOf, isFree, repays } = require('../lib/same_money');
const v = require('../lib/validate');

const DEFAULT_TICK_MS = 60 * 60 * 1000;
const MAX_CATCH_UP = 24;
const MAX_NAME = 60;
const BOOLS = ['enabled', 'amount_varies', 'off_balance'];
/** 和流水同名的请求字段：校验全部交给 transactions.js 的 normalize，两边永远一个口径。 */
const TX_FIELDS = [
  'type', 'amountCents', 'currency', 'accountId', 'toAccountId', 'fundId', 'toFundId', 'categoryId', 'memberId', 'note', 'offBalance',
];
/** 规则和流水同名、同义的列。 */
const SHARED = [
  'type', 'amount_cents', 'currency', 'account_id', 'to_account_id', 'fund_id', 'to_fund_id', 'category_id', 'member_id', 'off_balance',
];

/** 别处指着流水的列：物品的买入 / 卖出、会员最近一次扣费、标成它的重复的那几条。它让位以后，这些要改指留下的那笔。 */
const TX_REFS = [
  ['assets', 'transaction_id'], ['assets', 'sale_transaction_id'], ['memberships', 'last_charge_tx_id'], ['transactions', 'duplicate_of_id'],
];

const LIVE = ['confirmed', 'pending'];
const LIVE_SQL = "('confirmed', 'pending')";
/**
 * 自动记的、还没有真账顶上的那些流水，连同它是谁的哪一期：周期账单记的，和板块「每月固定进账」记的（fund_income.js，
 * 带 income_fund_id）—— 两边是同一件事，真账来了都要让位。规则已经删了的也算：流水还在，照样要让。
 * 一行既是流水又带着 name / match_key / amount_varies / account_kind，可以直接当 sameBill 的 rule 用（金额比的是流水上现在的数）。
 * 人把它改成了别的类型（房贷在债务里记成了还款），就是对上了，不再等。fresh = 这条规则还没和真账对上过。
 */
const runsSql = (matched) => `SELECT *, (SELECT kind FROM accounts a WHERE a.id = account_id) AS account_kind FROM (
  SELECT t.*, r.recurring_id, r.due_on, q.name, q.match_key, q.period, q.amount_varies, NULL AS income_fund_id,
         NOT EXISTS(SELECT 1 FROM recurring_runs m WHERE m.recurring_id = r.recurring_id AND m.matched = 1) AS fresh
    FROM recurring_runs r JOIN recurring q ON q.id = r.recurring_id JOIN transactions t ON t.id = r.transaction_id AND t.type = q.type
   WHERE r.matched = ${matched}
  UNION ALL
  SELECT t.*, NULL, substr(t.occurred_at, 1, 10), f.name, '', 'month', 0, r.fund_id, 0
    FROM fund_income_runs r JOIN funds f ON f.id = r.fund_id JOIN transactions t ON t.id = r.transaction_id
) WHERE deleted_at IS NULL AND source ${matched ? '<>' : '='} 'recurring' AND status IN ${LIVE_SQL}`;
const AUTO_SQL = runsSql(0);
/** 已经是真账的那几期，列同上。 */
const PAID_SQL = runsSql(1);

const dayOf = (tx) => tx.occurred_at.slice(0, 10);
const pick = (row, cols) => Object.fromEntries(cols.map((c) => [c, row[c]]));

/** 最像的那一笔：一分不差的在前，再比差几天，最后比差多少钱。 */
function closest(rows, day, cents) {
  const score = (row) => {
    const diff = Math.abs(row.amount_cents - cents);
    return [diff === 0 ? 0 : 1, Math.abs(daysBetween(row.due_on || dayOf(row), day)), diff];
  };
  let best = null;
  for (const row of rows) {
    const at = score(row);
    const lead = best && at.map((x, i) => x - best.at[i]).find((x) => x !== 0);
    if (best === null || lead < 0) best = { row, at };
  }
  return best && best.row;
}

/**
 * 这笔真账顶的是哪一笔自动记的；没有就回 null。先按日子粗筛一遍：导入预览要拿几千行来比。
 * @param {boolean} byName 只按名字认：卖旧物、收回借款这种自己有来路的，数目碰巧和工资差不多也不是工资
 */
function matchAuto(autos, tx, byName = false) {
  const day = dayOf(tx);
  const [from, to] = [addDays(day, -MAX_WINDOW), addDays(day, MAX_WINDOW)];
  const around = autos.filter((a) => a.due_on >= from && a.due_on <= to && Math.abs(daysBetween(a.due_on, day)) <= WINDOW_DAYS[a.period]);
  const named = closest(around.filter((a) => !a.income_fund_id && sameBill(a, tx)), day, tx.amount_cents);
  if (named || byName) return named;
  const fits = around.filter((a) => sameMoney(a, tx));
  // 只凭金额认支出时，两条规则都像就是认不出，别顶错了。
  return tx.type === 'expense' && fits.length > 1 ? null : closest(fits, day, tx.amount_cents);
}

/** 一份工资分给几个板块、各自动记了一笔，真账来的是一整笔：加起来对得上的那几笔；不是这回事回 null。 */
function splitOf(autos, tx) {
  if (tx.type !== 'income') return null;
  const day = dayOf(tx);
  const parts = autos.filter((a) => a.income_fund_id && Math.abs(daysBetween(a.due_on, day)) <= WINDOW_DAYS.month
    && sameMoney({ ...a, amount_cents: tx.amount_cents }, tx));
  return parts.length > 1 && near(parts.reduce((sum, a) => sum + a.amount_cents, 0), tx.amount_cents) ? parts : null;
}

module.exports = (ctx) => {
  const { db, log } = ctx;
  let timer = null;

  const alive = (table, id) => !!(id && db.get(`SELECT 1 AS ok FROM ${table} WHERE id = ? AND deleted_at IS NULL`, id));
  const accountOf = (id) => (id ? db.get('SELECT * FROM accounts WHERE id = ? AND deleted_at IS NULL', id) : null);
  const nameOf = (table, id) => (id ? db.get(`SELECT name FROM ${table} WHERE id = ?`, id)?.name || '' : '');
  const transferName = (tx) => `转到${nameOf('accounts', tx.to_account_id) || nameOf('funds', tx.to_fund_id)}`;
  /** 这笔流水算在哪条（还在的）规则上。 */
  const ruleOf = (txId) => db.get(
    'SELECT q.*, r.due_on FROM recurring_runs r JOIN recurring q ON q.id = r.recurring_id AND q.deleted_at IS NULL WHERE r.transaction_id = ?',
    txId,
  );

  function addRun(ruleId, dueOn, txId, matched) {
    db.run(
      'INSERT INTO recurring_runs(recurring_id, due_on, transaction_id, matched, created_at) VALUES(?, ?, ?, ?, ?)',
      ruleId, dueOn, txId, matched ? 1 : 0, db.now(),
    );
  }

  function updateRule(id, cols) {
    const keys = Object.keys(cols);
    if (keys.length === 0) return;
    db.run(
      `UPDATE recurring SET ${[...keys.map((k) => `${k} = ?`), 'updated_at = ?', 'seq = ?'].join(', ')} WHERE id = ?`,
      ...keys.map((k) => cols[k]), db.now(), db.nextSeq(), id,
    );
  }

  // ── 建和改 ─────────────────────────────────────────────────────────────

  /** 「设为周期账单」指着的那笔流水；指着一条重复的，说的就是留下的那笔。 */
  function sourceTx(id) {
    const asked = db.get('SELECT * FROM transactions WHERE id = ? AND deleted_at IS NULL', id);
    const tx = asked?.status === 'duplicate' ? rootOf(db, asked) : asked;
    if (!tx) throw new HttpError(404, 'not_found', '这笔流水不存在');
    if (!LIVE.includes(tx.status)) v.bad('transactionId', '作废的流水不能设成周期账单');
    if (ruleOf(tx.id) || db.get('SELECT 1 AS ok FROM fund_income_runs WHERE transaction_id = ?', tx.id)) {
      throw new HttpError(409, 'already_recurring', '这笔已经是周期账单了');
    }
    return tx;
  }

  /**
   * 已经有一条一样的规则了：两个人各建了一条房贷，到日子就记两遍。同样的收支、账户、金额、周期，名字对得上，也在同一天前后。
   * 真有两笔的（两个孩子各一份学费），带上 `allowSame: true` 再来一次。
   */
  function sameRule(out) {
    const key = (name) => merchantOf({ merchant: name })?.key || '';
    const pair = out.type === 'transfer' && !out.account_id ? ['fund_id', 'to_fund_id'] : ['account_id', 'to_account_id'];
    const slack = WINDOW_DAYS[out.period];
    const onSameDay = (q) => daysBetween(out.next_on, firstOnOrAfter(q.anchor_on, q.period, addDays(out.next_on, -slack))) <= slack;
    return db.all(
      'SELECT * FROM recurring WHERE deleted_at IS NULL AND enabled = 1 AND type = ? AND period = ? AND currency = ?',
      out.type, out.period, out.currency,
    ).find((q) => pair.every((c) => q[c] === out[c] || !q[c] || !out[c])
      && near(q.amount_cents, out.amount_cents) && related(key(q.name), key(out.name)) && onSameDay(q));
  }

  /** 规则名：请求里给的 > 旧的 > 从那笔流水认：商户、备注、类别、「转到某账户」。 */
  function nameFrom(body, row, tx) {
    if (!v.isMissing(body.name)) return v.str(body.name, 'name', { max: MAX_NAME });
    if (row) return row.name;
    const name = tx && (tx.merchant || tx.note || (tx.type === 'transfer' ? transferName(tx) : nameOf('categories', tx.category_id)));
    if (!name) v.bad('name', '给这笔周期账单起个名字');
    return name.slice(0, MAX_NAME);
  }

  function fromBody(body, isPatch, row, reqCtx) {
    const given = (k) => !v.isMissing(body[k]);
    const from = !isPatch && given('transactionId') ? sourceTx(v.str(body.transactionId, 'transactionId', { max: 64 })) : null;

    // 流水那一套字段：转账成对、引用还在、币种跟账户。toAmountCents 只为让跨币种转账走到下面自己的提示。
    const picked = Object.fromEntries(TX_FIELDS.filter((k) => body[k] !== undefined).map((k) => [k, body[k]]));
    const tx = ctx.normalizeTransaction({ ...picked, toAmountCents: 1 }, { row: row || from, member: reqCtx.member });
    if (tx.to_currency) throw new HttpError(400, 'currency_mismatch', '两个账户币种不同，每次到账的数不一样，没法自动记');
    if ([tx.account_id, tx.to_account_id].some((id) => accountOf(id)?.kind === 'debt')) v.bad('accountId', '借还款在「债务」里记');
    const varies = given('amountVaries') ? v.bool(body.amountVaries, 'amountVaries') : !!row?.amount_varies;
    if (!varies && tx.amount_cents === 0) v.bad('amountCents', '金额要大于 0');

    const name = nameFrom(body, row, from);
    // 「9 月房贷」这种备注不能每个月都带着。
    const stale = from && !given('note') && (/[\d月]/.test(tx.note) || tx.note === name);
    const out = { ...pick(tx, SHARED), name, note: stale ? '' : tx.note };
    if (!row) out.match_key = (shopOf({ merchant: from?.merchant }) ?? merchantOf({ merchant: name }))?.key || '';

    const period = given('period') ? v.enumOf(body.period, 'period', PERIODS) : row?.period || 'month';
    out.period = period;
    const nextOn = given('nextOn') ? v.day(body.nextOn, 'nextOn', { future: true }) : null;
    const resumed = !!row && !row.enabled && given('enabled') && v.bool(body.enabled, 'enabled');
    const restarts = !row || period !== row.period || resumed || (nextOn !== null && nextOn !== row.next_on);
    if (restarts) {
      const anchor = nextOn ?? (row ? (period !== row.period ? row.next_on : row.anchor_on) : from && dayOf(from));
      if (!anchor) v.bad('nextOn', '下一次是哪天');
      const today = v.localDay();
      const after = from ? addDays(dayOf(from), 1) : today;
      out.anchor_on = anchor;
      out.next_on = firstOnOrAfter(anchor, period, after > today ? after : today);
    }
    if (body.endOn !== undefined) out.end_on = v.optDay(body.endOn, 'endOn', { future: true });
    const endOn = out.end_on !== undefined ? out.end_on : row?.end_on;
    if (endOn && (restarts || body.endOn !== undefined) && endOn < (out.next_on ?? row.next_on)) {
      v.bad('endOn', '结束日期要在下一次之后');
    }
    const twin = row || (given('allowSame') && v.bool(body.allowSame, 'allowSame')) ? null : sameRule(out);
    if (twin) throw new HttpError(409, 'recurring_exists', `已经有一条「${twin.name}」了：账户、日子一样，金额也差不多，再加一条会记两遍`);
    return out;
  }

  // ── 到期 ───────────────────────────────────────────────────────────────

  /**
   * 规则指着的账户、板块、类别里还能用的那些（请求体的键名）。没了的就当没填；转账缺了一头、或者两头已经不是同一种币，
   * 就没法记了，回 null。
   */
  function refsOf(rule) {
    if (rule.type !== 'transfer') {
      const keep = (table, id) => (alive(table, id) ? id : null);
      return {
        accountId: keep('accounts', rule.account_id),
        fundId: keep('funds', rule.fund_id),
        categoryId: keep('categories', rule.category_id),
      };
    }
    const out = {};
    const [a, b] = [accountOf(rule.account_id), accountOf(rule.to_account_id)];
    if (rule.account_id) {
      if (!a || !b || a.currency !== b.currency) return null;
      Object.assign(out, { accountId: a.id, toAccountId: b.id });
    }
    if (alive('funds', rule.fund_id) && alive('funds', rule.to_fund_id)) {
      Object.assign(out, { fundId: rule.fund_id, toFundId: rule.to_fund_id });
    }
    return out.accountId || out.fundId ? out : null;
  }

  /** 记在谁名下：规则里的那个人；他不在了就记给最早的管理员。 */
  function memberFor(rule) {
    if (alive('members', rule.member_id)) return rule.member_id;
    return db.get("SELECT id FROM members WHERE role = 'admin' AND deleted_at IS NULL ORDER BY created_at LIMIT 1")?.id ?? null;
  }

  /**
   * 到期日前后几天的流水（没删、没作废）。标成重复的也看 —— 支付宝、银行各推一条，哪条认得出都行 —— 认下的是正主（id 就是它的，
   * 整行在 root）。账户是猜的当没写。`income` = 它是某个板块自动记的每月进账；`owned` = 是卖旧物、收回借款这种已经有主的，
   * 数目碰巧差不多也不算。
   */
  const around = (type, day, w) => db.all(
    'SELECT t.*, (SELECT g.side FROM tx_guesses g WHERE g.transaction_id = t.id) AS guess FROM transactions t' +
      " WHERE t.deleted_at IS NULL AND t.status <> 'void' AND +t.type = ? AND t.occurred_at >= ? AND t.occurred_at < ?",
    type, addDays(day, -w), addDays(day, w + 1),
  ).map((t) => ({ ...t, root: rootOf(db, t) })).filter((t) => t.root?.type === type).map((t) => ({
    ...unsure(t, t.guess), id: t.root.id, owned: !isFree(db, t.root.id),
    income: t.root.source === 'recurring' && isIncome(t.root.id),
  }));
  /** 两套自动进账设成了同一笔：都是机器记的，只认一分不差、同一个账户的。 */
  const bothAuto = (a, tx) => a.type === 'income' && tx.amount_cents === a.amount_cents && tx.account_id === a.account_id;
  const hasRun = (txId) => !!db.get('SELECT 1 AS ok FROM recurring_runs WHERE transaction_id = ?', txId);
  const isIncome = (txId) => !!db.get('SELECT 1 AS ok FROM fund_income_runs WHERE transaction_id = ?', txId);

  /** 认下的真账没写账户、或者写的是猜的：按规则里定的（refs，见 refsOf）补上，返回要改的那几项。微信推的，不会改成支付宝。 */
  const accountFix = (real, refs) => ({
    ...(refs.accountId && (!real.root.account_id || real.root.guess === 'account_id') && !denies(accountOf(refs.accountId)?.kind, real.root)
      ? { accountId: refs.accountId } : {}),
    ...(refs.toAccountId && real.root.guess === 'to_account_id' ? { toAccountId: refs.toAccountId } : {}),
  });

  /** 这一期家里是不是已经记过：到期日前后几天内、还没算作别的一期的真账里，最像的那笔。板块已经自动进账的也算。 */
  function findReal(rule, day) {
    const rows = around(rule.type, day, WINDOW_DAYS[rule.period])
      .filter((tx) => (tx.income || tx.source !== 'recurring') && !hasRun(tx.id));
    const fresh = !db.get('SELECT 1 AS ok FROM recurring_runs WHERE recurring_id = ? AND matched = 1 LIMIT 1', rule.id);
    const bill = { ...rule, fresh, account_kind: accountOf(rule.account_id)?.kind };
    return closest(rows.filter((tx) => !tx.income && sameBill(bill, tx)), day, rule.amount_cents)
      || closest(rows.filter((tx) => (tx.income ? bothAuto(rule, tx) : !tx.owned && sameMoney(bill, tx))), day, rule.amount_cents);
  }

  /** 房贷在债务里已经记过还款了：钱是从这个账户转去还的，就是这一期。 */
  const findRepaid = (rule, day) => closest(
    around('transfer', day, WINDOW_DAYS[rule.period]).filter((tx) => repays(db, tx, rule) && !hasRun(tx.id)), day, rule.amount_cents,
  );

  /**
   * 板块这个月的固定进账是不是已经有了（fund_income.js 记之前来问）：真账先到的，或者周期账单里也设了同一笔。
   * 一份工资分给几个板块的，来的那整笔更像总数，不算哪一份的 —— 几份照记，记齐了由 foldWhole 收掉整笔。
   */
  function findIncome(fund, categoryId, day) {
    const account = accountOf(fund.income_account_id);
    const want = {
      type: 'income', amount_cents: Number(fund.monthly_income_cents), currency: account.currency, account_id: account.id,
      category_id: categoryId, income_fund_id: fund.id,
    };
    const total = Number(db.get(
      'SELECT SUM(monthly_income_cents) AS n FROM funds WHERE deleted_at IS NULL AND archived = 0 AND income_account_id = ?', account.id,
    ).n);
    const rows = around('income', day, WINDOW_DAYS.month).filter((tx) => !tx.income && !tx.owned);
    const like = (tx) => Math.abs(tx.amount_cents - want.amount_cents) <= Math.abs(tx.amount_cents - total);
    const own = closest(
      rows.filter((tx) => !isIncome(tx.id) && like(tx) && (tx.source === 'recurring' ? bothAuto(want, tx) : sameMoney(want, tx))),
      day, want.amount_cents,
    );
    // 刚开始分的那个月，头一份和整笔差不多、已经把它认走了：剩下的几份都在那整笔里。
    return own || closest(
      rows.filter((tx) => tx.source !== 'recurring' && isIncome(tx.id) && !like(tx) && sameMoney({ ...want, amount_cents: total }, tx)),
      day, total,
    );
  }

  /** 自动记的、还在等真账来认的（AUTO_SQL 后面接条件）。一份工资分几个板块记、那一整笔已经来过的，不等了：再来一笔同样的是奖金。 */
  function waiting(where, ...args) {
    let autos = db.all(`${AUTO_SQL}${where}`, ...args);
    for (const a of autos.filter((x) => x.income_fund_id)) {
      const whole = db.get(
        "SELECT * FROM transactions WHERE type = 'income' AND status = 'duplicate' AND duplicate_of_id = ? AND deleted_at IS NULL", a.id,
      );
      const parts = whole && splitOf(autos, whole);
      if (parts) autos = autos.filter((x) => !parts.includes(x));
    }
    return autos;
  }

  /** 分给几个板块的工资，整笔先到、各份后记：几份记齐了，那整笔标成重复，留着分好的。 */
  function foldWhole(fund, day) {
    const autos = waiting(
      ' AND account_id = ? AND due_on >= ? AND due_on <= ?',
      fund.income_account_id, addDays(day, -WINDOW_DAYS.month), addDays(day, WINDOW_DAYS.month),
    );
    const total = autos.reduce((sum, a) => sum + (a.income_fund_id ? a.amount_cents : 0), 0);
    const whole = closest(
      around('income', day, WINDOW_DAYS.month)
        .filter((tx) => tx.source !== 'recurring' && !tx.owned && !isIncome(tx.id) && splitOf(autos, tx)), day, total,
    );
    if (whole) ctx.yieldTransaction(whole, splitOf(autos, whole)[0]);
  }

  /** 规则第一次和真账对上：记住人家在通知、账单里叫什么，以后只看名字就认得出。 */
  function learnName(ruleId, key) {
    if (key) updateRule(ruleId, { match_key: key });
  }
  const nameToLearn = (fresh, tx) => (fresh && tx.source !== 'manual' && tx.source !== 'recurring' ? shopOf(tx)?.key : null);

  /** 把一条规则到今天为止该有的几期都补上，返回新记了几笔。一个事务：先记流水再登记这一期，出错整批回滚，下次再来。 */
  function runRule(id, today = v.localDay()) {
    const rule = db.get('SELECT * FROM recurring WHERE id = ? AND deleted_at IS NULL AND enabled = 1', id);
    if (!rule) return 0;
    const until = rule.end_on && rule.end_on < today ? rule.end_on : today;
    const due = [];
    for (let day = rule.next_on; day <= until; day = nextAfter(rule, day)) due.push(day);
    if (due.length === 0) return 0;

    return db.tx(() => {
      const refs = refsOf(rule);
      const memberId = memberFor(rule);
      if (!refs || !memberId) {
        log.warn('recurring', `周期账单「${rule.name}」用的账户或板块已经不在了，先停用`);
        updateRule(id, { enabled: 0 });
        return 0;
      }
      const by = { member: { id: memberId }, query: {} };
      let amount = rule.amount_cents;
      let made = 0;
      for (const day of due.slice(-MAX_CATCH_UP)) {
        if (db.get('SELECT 1 AS ok FROM recurring_runs WHERE recurring_id = ? AND due_on = ?', id, day)) continue;
        const real = findReal({ ...rule, amount_cents: amount }, day);
        if (real) {
          learnName(id, nameToLearn(!db.get('SELECT 1 AS ok FROM recurring_runs WHERE recurring_id = ? AND matched = 1 LIMIT 1', id), real));
          const fix = accountFix(real, refs);
          if (Object.keys(fix).length > 0) ctx.updateTransaction(real.id, fix, by);
          addRun(id, day, real.id, true);
          amount = real.amount_cents;
          continue;
        }
        const repaid = findRepaid(rule, day);
        if (repaid) {
          addRun(id, day, repaid.id, false); // 不算和真账对上过：银行那边叫什么，还不知道
          continue;
        }
        // 自己转的那种，付款时推来的多半是一条支出：认下它、改成转账，和借还、理财的「同时记一笔」一个办法。金额没定的不敢认。
        const body = {
          clientId: `recurring:${id}:${day}`,
          type: rule.type,
          amountCents: amount,
          currency: rule.currency,
          occurredAt: `${day}T09:00:00+08:00`,
          source: 'recurring',
          status: rule.amount_varies ? 'pending' : 'confirmed',
          merchant: rule.name,
          note: rule.note,
          offBalance: !!rule.off_balance,
          memberId,
          ...refs,
        };
        const { row, found } = rule.type === 'transfer' && !rule.amount_varies
          ? ctx.recordOnce(body, by, { days: WINDOW_DAYS[rule.period] })
          : { row: ctx.createTransaction(body, by).row, found: false };
        addRun(id, day, row.id, found);
        if (!found) made++;
      }
      updateRule(id, { next_on: nextAfter(rule, due[due.length - 1]), amount_cents: amount });
      return made;
    });
  }

  /** 到期的规则各跑一遍；一条出错只记日志，不挡别的。 */
  function runAll(today = v.localDay()) {
    let made = 0;
    const due = db.all(
      'SELECT id, name FROM recurring WHERE deleted_at IS NULL AND enabled = 1 AND next_on <= ? AND (end_on IS NULL OR next_on <= end_on)',
      today,
    );
    for (const rule of due) {
      try {
        made += runRule(rule.id, today);
      } catch (e) {
        log.error('recurring', `周期账单「${rule.name}」没记上：${e.stack || e}`);
      }
    }
    if (made > 0) log.info('recurring', `自动记了 ${made} 笔周期账单`);
    return made;
  }

  // ── 真账来了、流水改了（transactions.js 在它自己的事务里调）────────────────

  /**
   * 正要新建的这笔（cols：校验过的列，就地改）是不是自动记过的某一期：是就把自动那笔软删，在它上面定好的东西带过来，
   * 返回那一行；不是回 null。
   *   · 通知 / 分享抓来的：名字、类别、板块、成员都是猜的，自动那笔有的就按它的来，直接算确认；
   *   · 手记、导入的，还有通知里没写金额、人补上了的（`typed`）：请求里写了的不动，没写的才补（看请求体，不看 cols ——
   *     默认板块、当前成员已经被填进 cols 了）。
   * 一份工资分给几个板块的，留着分好的那几笔，来的这整笔由 splitTwin 标成重复。
   * @param {{guessed?: string | null, byName?: boolean}} opts guessed = cols 哪一边的账户是猜的：当没写，用自动那笔的；byName 见 matchAuto
   */
  function claim(cols, body, { guessed: vague = null, byName = false, typed = false } = {}) {
    if (cols.source === 'recurring') return null;
    const day = dayOf(cols);
    const autos = waiting(
      ` AND due_on >= ? AND due_on <= ?${cols.source === 'import' ? " AND status = 'pending'" : ''}`,
      addDays(day, -MAX_WINDOW), addDays(day, MAX_WINDOW),
    );
    const tx = unsure(cols, vague);
    const auto = splitOf(autos, tx) ? null : matchAuto(autos, tx, byName);
    if (!auto) return null;
    auto.learned = nameToLearn(auto.fresh, cols);

    const guessed = !typed && (cols.source === 'notification' || cols.source === 'share');
    const keep = (name, col, sure = !guessed) => {
      if (v.isMissing(body[name]) || body[name] === '' || (!sure && auto[col])) cols[col] = auto[col];
    };
    // 板块名不是商户名，真账写了是哪家公司就留着。
    keep('merchant', 'merchant', !guessed || !!auto.income_fund_id);
    keep('categoryId', 'category_id');
    keep('fundId', 'fund_id');
    keep('toFundId', 'to_fund_id');
    keep('memberId', 'member_id');
    // 钱实际从哪个账户走的，真账说了算；它也说不准的，按自动那笔的 —— 这个月改用微信付了，就不是规则里的支付宝。
    if (!denies(auto.account_kind, cols)) keep('accountId', 'account_id', vague !== 'account_id');
    keep('toAccountId', 'to_account_id', vague !== 'to_account_id');
    keep('note', 'note', true);
    keep('tags', 'tags', true);
    keep('offBalance', 'off_balance', true);
    if (guessed) cols.status = 'confirmed';

    ctx.writeTransaction(auto.id, { deleted_at: db.now() });
    return auto;
  }

  /** 一笔让位给另一笔：指着它的都改指留下的那笔 —— 周期账单和板块进账的那一期，物品，会员，还有标成它的重复的那几条。 */
  function repoint(oldId, newId) {
    db.run('UPDATE recurring_runs SET transaction_id = ?, matched = 1 WHERE transaction_id = ?', newId, oldId);
    db.run('UPDATE fund_income_runs SET transaction_id = ? WHERE transaction_id = ?', newId, oldId);
    for (const [table, col] of TX_REFS) {
      for (const { id } of db.all(`SELECT id FROM ${table} WHERE ${col} = ?`, oldId)) {
        db.run(`UPDATE ${table} SET ${col} = ?, updated_at = ?, seq = ? WHERE id = ?`, newId, db.now(), db.nextSeq(), id);
      }
    }
  }

  /** claim 之后真的那笔落了库：该改指的改指，金额跟着它走。返回给客户端看的「替下了哪一笔」。 */
  function settled(auto, row) {
    repoint(auto.id, row.id);
    if (auto.recurring_id) {
      learnName(auto.recurring_id, auto.learned);
      followRule(auto.recurring_id, auto.due_on, { amount_cents: row.amount_cents });
    }
    return { id: auto.id, recurringId: auto.recurring_id, name: auto.name };
  }

  /** 这是不是规则最近的一期；是就把变了的列写回规则。 */
  function followRule(ruleId, dueOn, cols) {
    const rule = db.get('SELECT * FROM recurring WHERE id = ? AND deleted_at IS NULL', ruleId);
    if (!rule || db.get('SELECT MAX(due_on) AS d FROM recurring_runs WHERE recurring_id = ?', ruleId).d !== dueOn) return;
    updateRule(ruleId, Object.fromEntries(Object.entries(cols).filter(([k, x]) => x !== rule[k])));
  }

  /** 流水改过了：它要是最近的一期，规则跟着改。只带这次真改了的列；改成债务往来、换成跨币种转账的不跟。 */
  function follow(before, after) {
    const rule = ruleOf(after.id);
    if (!rule || after.type !== rule.type || after.to_currency || !LIVE.includes(after.status)) return;
    if ([after.account_id, after.to_account_id].some((id) => accountOf(id)?.kind === 'debt')) return;
    const cols = pick(after, SHARED.filter((c) => after[c] !== before[c]));
    // 自动记的那笔，商户名就是规则的名字。
    if (after.source === 'recurring' && after.merchant && after.merchant !== before.merchant) cols.name = after.merchant.slice(0, MAX_NAME);
    followRule(rule.id, rule.due_on, cols);
  }

  /** 哪一边的账户是猜的，比的时候当没写；猜的是哪个放在 `hunch`。 */
  const unsure = (cols, guessed) => (guessed ? { ...cols, [guessed]: null, hunch: cols[guessed] } : cols);

  /** 抓来的这一整笔工资，是不是已经由几个板块分着记过了：是就回其中一笔，按重复记。 */
  function splitTwin(cols, { guessed = null } = {}) {
    const day = dayOf(cols);
    const autos = waiting(' AND due_on >= ? AND due_on <= ?', addDays(day, -MAX_WINDOW), addDays(day, MAX_WINDOW));
    return splitOf(autos, unsure(cols, guessed))?.[0] ?? null;
  }

  /**
   * 这一期已经有真账了，又来一条，说的还是这一期：抓来的，那期是自己手记的；手记的，那期是抓来的、导进来的。一期只付一次，
   * 日子差几天也是它，要一分不差。这里只按规则认出是哪一笔，账户对不对得上、是不是已经认过一条了，lib/same_money.js 再看。
   * @returns {string | null} 那笔流水的 id
   */
  function paidRun(cols, { guessed = null } = {}) {
    const day = dayOf(cols);
    const rows = db.all(
      `${PAID_SQL} AND due_on >= ? AND due_on <= ? AND amount_cents = ? AND source ${cols.source === 'manual' ? '<>' : '='} 'manual'`,
      addDays(day, -MAX_WINDOW), addDays(day, MAX_WINDOW), cols.amount_cents,
    );
    return matchAuto(rows, unsure(cols, guessed))?.id ?? null;
  }

  /**
   * 导入预览用：这一行是不是已经自动记过（已确认的才算；待确认的会被导入替换掉），或者那一期自己手记过了。一笔只配一行。
   * `guessed` 同 claim；taken = 别的行已经认走的那几笔。
   */
  function matcher(taken) {
    const autos = [
      ...waiting(" AND status = 'confirmed'"),
      ...db.all(`${PAID_SQL} AND source = 'manual'`).filter((t) => !taken.has(t.id)),
    ];
    return (cols, guessed) => {
      const tx = unsure(cols, guessed);
      const rows = autos.filter((a) => a.source === 'recurring' || a.amount_cents === tx.amount_cents);
      const hits = splitOf(rows, tx) || [matchAuto(rows, tx)].filter(Boolean);
      for (const hit of hits) autos.splice(autos.indexOf(hit), 1);
      return hits[0]?.id ?? null;
    };
  }

  ctx.recurring = { claim, settled, repoint, splitTwin, paidRun, follow, matcher, ruleOf, findIncome, foldWhole, accountFix };

  // ── 发现 ───────────────────────────────────────────────────────────────

  function suggestions(req, res) {
    const today = v.localDay();
    const ids = (sql) => new Set(db.all(sql).map((r) => r.id));
    const items = detectRecurring(db.all(RECURRING_TX_SQL, addDays(today, -DETECT_DAYS)), {
      today,
      rules: db.all('SELECT * FROM recurring WHERE deleted_at IS NULL'),
      taken: ids('SELECT transaction_id AS id FROM recurring_runs WHERE transaction_id IS NOT NULL'),
      ignored: ids('SELECT key AS id FROM recurring_ignored'),
      debtAccounts: ids("SELECT id FROM accounts WHERE kind = 'debt'"),
      incomes: db.all(
        'SELECT income_account_id, monthly_income_cents FROM funds WHERE deleted_at IS NULL AND archived = 0 AND monthly_income_cents > 0',
      ).map((f) => ({ accountId: f.income_account_id, amountCents: f.monthly_income_cents })),
      transferName,
    });
    sendJson(res, 200, { items });
  }

  function setIgnored(key, ignored) {
    if (ignored) db.run('INSERT OR IGNORE INTO recurring_ignored(key, created_at) VALUES(?, ?)', key, db.now());
    else db.run('DELETE FROM recurring_ignored WHERE key = ?', key);
  }

  /** 忽略一条建议；`ignored: false` 是撤销。 */
  function ignore(req, res, reqCtx) {
    const b = v.body(reqCtx.body);
    const key = v.str(b.key, 'key', { max: 300 });
    const ignored = v.isMissing(b.ignored) ? true : v.bool(b.ignored, 'ignored');
    setIgnored(key, ignored);
    sendJson(res, 200, { key, ignored });
  }

  const crud = makeCrud({
    db,
    table: 'recurring',
    resource: 'recurring',
    singular: 'recurring',
    label: '周期账单',
    archived: false,
    sortColumn: null,
    listOrder: 'enabled DESC, next_on ASC, created_at ASC',
    idempotency: 'recurring.create',
    toJson: (row) => rowToJson(row, { bools: BOOLS }),
    fields: {
      amountVaries: { type: 'bool', default: false },
      enabled: { type: 'bool', default: true },
    },
    fromBody,
    onWrite(row, { isPatch, body }) {
      if (!isPatch && body.transactionId) {
        const tx = sourceTx(body.transactionId.trim());
        addRun(row.id, dayOf(tx), tx.id, true);
      }
      runRule(row.id);
    },
    onDelete(row) {
      for (const key of keysOfRule(row)) setIgnored(key, true);
    },
  });

  return {
    name: 'recurring',
    routes: [
      { method: 'GET', pattern: '/recurring/suggestions', handler: suggestions, maxBody: 0 },
      { method: 'POST', pattern: '/recurring/ignore', handler: ignore },
      ...crud.routes,
    ],
    start() {
      const ms = Number(process.env.RECURRING_TICK_MS) > 0 ? Number(process.env.RECURRING_TICK_MS) : DEFAULT_TICK_MS;
      timer = setInterval(() => runAll(), ms);
      timer.unref();
      setTimeout(() => runAll(), 0).unref();
    },
    stop() {
      if (timer) clearInterval(timer);
      timer = null;
    },
  };
};
