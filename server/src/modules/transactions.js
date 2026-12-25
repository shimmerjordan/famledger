'use strict';

// 流水。这张表是整个账本，别的东西都是它的视角。这几件事在这里定死：
//
//   1. 幂等：`clientId` 是客户端生成的主键。同一个 clientId 再来一次，返回已有
//      的那条（200，不是 201），离线补传和重试都安全。
//   2. 转账的正交性：账户对（钱在哪）与基金对（钱归谁管）各自可选，至少要有一对。
//   3. 同一笔钱只算一次。怎么算同一笔只在 lib/same_money.js 里判，这里照着落库：
//      · 抓来的命中了，标成 status:'duplicate'，响应带 duplicate:true；
//      · 手记的碰上付款时抓到的、导进来的，让位的是那一条（响应带 `replaced`）；碰上登记物品、借还时顺带记过的，
//        标成重复的是手记的这条（响应带 `sameAs`）。两样都能反悔：restore 就是「两笔都留」；
//      · 两条手记的不查：「两杯一样的咖啡」是真的两杯；
//      · 别的模块「同时记一笔」走 recordOnce，先认已经在账上的那笔。
//      「确认」说的是这笔钱：点在哪条重复上，都是确认留下的那笔（paymentOf）。说了「不是重复」才是单独的一笔（writeStatus）。
//      删掉手记的、登记的，标成它的重复的那条顶上来：钱是真付过的。
//   4. 软删 + seq：删除只是墓碑，别的设备靠 GET /changes 才知道该删。
//   5. `offBalance`（列 off_balance）：账单导入进来、余额靠账户校准的那种流水，不进真账户的余额，
//      但照常进收支统计、板块余额、预算；债务内部账户那一侧照常算。口径在 lib/stats_sql.js 的 deltaMap。
//   6. 周期账单自动记的那笔是占位：真账（通知、导入、手记）来了就让位，回应里带 `replaced`。见 modules/recurring.js。
//   7. 余额校准过的账户、板块，校准以前的账都已经算在填的那个数里了：之后补记、改、删那以前的账都不动余额（holdBalance）。
//      写这张表只有两个口子，createOne 的 INSERT 和 writeCols，别的地方不要自己拼 UPDATE，不然这一条就漏了。
//
// 时间模型：`occurredAt` 原样存客户端给的「带时区偏移的本地时间」（如
// `2026-09-05T01:00:00+08:00`），服务端**不做时区换算**。所以按日期筛选比的是
// 字符串前 10 位（本地日期），排序与游标比的也是这个字符串；只有查重是按真实
// 瞬间（epoch 毫秒）判的。

const crypto = require('node:crypto');

const { HttpError, sendJson } = require('../lib/router');
const { rowToJson } = require('../lib/db');
const { logActivity } = require('../lib/activity');
const { loadMerchantMemory, MAX_ITEMS } = require('../lib/merchant_memory');
const {
  DAY_ONLY_RE, findEcho, tellsMore, findTwin, findRetold, findOtherSide, findUntold, findCaught, findNoted, findPaid, isLoose, isFlagged, isUntold,
  rootOf, asTransfer, guessedSide, onlyWallet, fixById,
} = require('../lib/same_money');
const sql = require('../lib/stats_sql');
const v = require('../lib/validate');

const TYPES = ['expense', 'income', 'transfer'];
const SOURCES = ['manual', 'notification', 'share', 'import', 'recurring'];
const STATUSES = ['confirmed', 'pending', 'duplicate', 'void'];
/** 新建时只能说「确认」或「待确认」——duplicate/void 是服务端和流转的结果。 */
const CREATE_STATUSES = ['confirmed', 'pending'];
/** 只有这两种来源会触发查重。 */
const DEDUPE_SOURCES = new Set(['notification', 'share']);
const MAX_BATCH = 200;
const MAX_BULK = 500;
/** 批量修改只开放多选后真会一起改的几项；时间、金额这类逐条不同的不在其列。 */
const BULK_FIELDS = ['categoryId', 'fundId', 'accountId', 'memberId', 'status', 'offBalance'];
const DEFAULT_LIMIT = 50;
const MAX_LIMIT = 200;
const MAX_AMOUNT = 1e14;

const txJson = (row) => rowToJson(row, { json: ['tags'], bools: ['off_balance'] });

/** 查询串里的开关：`1`/`0`/`true`/`false`。 */
function queryFlag(raw, field) {
  const s = String(raw);
  if (s === '1' || s === 'true') return 1;
  if (s === '0' || s === 'false') return 0;
  return v.bad(field, `${field} 必须是 1 或 0`);
}

const DATE_ONLY_RE = /^\d{4}-\d{2}-\d{2}$/;
/** 手机和服务器的表对不齐、短信只写到几点几分：差这么点时间的，当成同时。 */
const CLOCK_SLACK_MS = 3 * 60 * 1000;

/**
 * 服务器本地墙上时间 + 数字偏移（秒精度），如 `2026-09-13T01:00:00+08:00`。
 * `db.now()` 给的是 UTC `…Z`，拿它当 occurredAt 的默认值会让北京时间凌晨
 * 「记一笔（不填时间）」掉进前一个本地日/月，所有按前缀切分的统计都会错位。
 */
function localIso(date = new Date()) {
  const p = (n) => String(n).padStart(2, '0');
  const offsetMin = -date.getTimezoneOffset();
  const sign = offsetMin < 0 ? '-' : '+';
  const abs = Math.abs(offsetMin);
  return (
    `${date.getFullYear()}-${p(date.getMonth() + 1)}-${p(date.getDate())}` +
    `T${p(date.getHours())}:${p(date.getMinutes())}:${p(date.getSeconds())}` +
    `${sign}${p(Math.floor(abs / 60))}:${p(abs % 60)}`
  );
}

module.exports = (ctx) => {
  const { db, log } = ctx;

  const byId = (id) => db.get('SELECT * FROM transactions WHERE id = ? AND deleted_at IS NULL', id);
  const reread = (id) => db.get('SELECT * FROM transactions WHERE id = ?', id);

  function mustExist(id) {
    const row = byId(id);
    if (!row) throw new HttpError(404, 'not_found', '这笔流水不存在');
    return row;
  }

  /** 支出/收入没写基金时的落脚点：默认基金，没有默认就用第一个还在用的基金。 */
  function fallbackFundId() {
    const row =
      db.get('SELECT id FROM funds WHERE is_default = 1 AND archived = 0 AND deleted_at IS NULL LIMIT 1') ||
      db.get('SELECT id FROM funds WHERE archived = 0 AND deleted_at IS NULL ORDER BY sort_order, created_at LIMIT 1');
    return row ? row.id : null;
  }

  /**
   * 请求体 → 待写入的列。`row` 为空是新建，否则是 PATCH（没传的字段沿用旧值）。
   * 返回的对象不含 id / client_id / created_by / created_at / updated_at / seq。
   */
  function normalize(body, { row = null, member }) {
    const b = v.body(body);
    const isNew = !row;
    const given = (name) => b[name] !== undefined;
    /** 新建时永远校验（缺就报错），PATCH 只在传了的时候校验。 */
    const take = (name, validate, existing) => (given(name) || isNew ? validate(b[name]) : existing);

    const type = take('type', (x) => v.enumOf(x, 'type', TYPES), row?.type);
    const amountCents = take('amountCents', (x) => v.int(x, 'amountCents', { min: 0, max: MAX_AMOUNT }), row?.amount_cents);
    const occurredAt = given('occurredAt')
      ? v.isoInstant(b.occurredAt, 'occurredAt')
      : (row ? row.occurred_at : localIso());
    const status = given('status')
      ? v.enumOf(b.status, 'status', isNew ? CREATE_STATUSES : STATUSES)
      : (row ? row.status : 'confirmed');
    const source = given('source') ? v.enumOf(b.source, 'source', SOURCES) : (row ? row.source : 'manual');

    /**
     * 引用列。客户端这次传了才校验「指到的东西还在不在」—— 已归档可以指，
     * 已删除不行；没传就沿用旧值，免得历史流水因为基金后来被删而改不动。
     * 通知记的不在此列：手机的名单几分钟同步一次、断网时更久，家人刚删掉的它还不知道。付了的钱照收，那一项当没填，等人看一眼。
     */
    let isOutdated = false;
    const ref = (name, col, table, label) => {
      if (!given(name)) return row ? row[col] : null;
      const id = v.optStr(b[name], name, { max: 64 });
      if (!id || db.get(`SELECT 1 AS ok FROM ${table} WHERE id = ? AND deleted_at IS NULL`, id)) return id;
      if (!isNew || !DEDUPE_SOURCES.has(source)) v.bad(name, `${label}不存在`);
      isOutdated = true;
      return null;
    };
    /**
     * 支出只挂支出的类别，收入只挂收入的。挂错边的当没填、不报错：App 自动归类、批量改混着收支的一堆、只改了收支没改类别，都会碰上。
     * 这次没动收支、也没动类别的不管，免得改个备注把以前的类别改没了。
     */
    const categoryOf = () => {
      if (type === 'transfer') return null;
      const id = ref('categoryId', 'category_id', 'categories', '类别');
      if (!id || !(given('type') || given('categoryId'))) return id;
      const fits = (x) => (x && db.get('SELECT kind FROM categories WHERE id = ?', x)?.kind === type ? x : null);
      return fits(id) ?? fits(row?.category_id);
    };
    const text = (name, col, max) => (given(name) ? (v.optStr(b[name], name, { max }) ?? '') : (row ? row[col] : ''));
    // 「疑似转账，请确认类型」是 App 写的记号，不是谁的备注：新来的都等人选过再算，选过了就去掉。
    const note = text('note', 'note', 1000);
    const flagged = isFlagged({ note });

    let accountId = ref('accountId', 'account_id', 'accounts', '账户');
    let toAccountId = ref('toAccountId', 'to_account_id', 'accounts', '转入账户');
    let fundId = ref('fundId', 'fund_id', 'funds', '板块');
    let toFundId = ref('toFundId', 'to_fund_id', 'funds', '转入板块');

    if (type === 'transfer') {
      // 一对要么都有要么都没有：只填了一半，钱就会从一边消失而没有落点。
      // PATCH 也走这里，比的是「旧行 + 本次改动」合并之后的结果。
      if (!accountId !== !toAccountId) {
        throw new HttpError(400, 'invalid_transfer', '账户转账要同时填 accountId 和 toAccountId');
      }
      if (!fundId !== !toFundId) {
        throw new HttpError(400, 'invalid_transfer', '板块拨款要同时填 fundId 和 toFundId');
      }
      if (!accountId && !fundId) {
        throw new HttpError(400, 'invalid_transfer', '转账至少要填一对：账户→账户，或板块→板块');
      }
      if (accountId && accountId === toAccountId) v.bad('toAccountId', '转出和转入不能是同一个账户');
      if (fundId && fundId === toFundId) v.bad('toFundId', '转出和转入不能是同一个板块');
    } else {
      // 支出/收入只有单边；对手方留着会让余额算两遍。
      toAccountId = null;
      toFundId = null;
      if (!fundId) {
        fundId = fallbackFundId();
        if (!fundId) v.bad('fundId', '请先建一个板块，或在请求里指定 fundId');
      }
    }

    // 币种跟账户走：有账户就是账户的币种（客户端传了别的也以账户为准 —— 美元户里记的就是美元）；
    // 没账户（纯板块拨款、没挂账户的支出）用传来的，再没有就沿用旧值 / 家庭基准币。
    const base = db.meta('currency', 'CNY');
    const currencyOf = (id) => (id ? db.get('SELECT currency FROM accounts WHERE id = ?', id)?.currency || base : null);
    const currency = currencyOf(accountId)
      || (given('currency') ? v.currency(b.currency, 'currency') : (row ? row.currency : base));
    // 跨币种转账：转入账户的币种不同就必须说到账多少（按转入账户的币种）；同币种不存这两列。
    let toAmountCents = null;
    let toCurrency = null;
    const toCur = type === 'transfer' ? currencyOf(toAccountId) : null;
    if (toCur && toCur !== currency) {
      const raw = given('toAmountCents') ? b.toAmountCents : (row ? row.to_amount_cents : undefined);
      if (v.isMissing(raw)) {
        throw new HttpError(400, 'invalid_toAmountCents', `两个账户币种不同（${currency} → ${toCur}），要填到账多少`);
      }
      toAmountCents = v.int(raw, 'toAmountCents', { min: 0, max: MAX_AMOUNT });
      toCurrency = toCur;
    }

    const categoryId = categoryOf();
    const memberId = ref('memberId', 'member_id', 'members', '成员') || row?.member_id || member.id;

    return {
      type,
      amount_cents: amountCents,
      currency,
      to_amount_cents: toAmountCents,
      to_currency: toCurrency,
      occurred_at: occurredAt,
      account_id: accountId,
      to_account_id: toAccountId,
      fund_id: fundId,
      to_fund_id: toFundId,
      category_id: categoryId,
      member_id: memberId,
      merchant: text('merchant', 'merchant', 120),
      note: flagged && !isNew && status === 'confirmed' ? '' : note,
      tags: given('tags')
        ? JSON.stringify(v.list(b.tags, 'tags', { max: 32 }).map((x) => v.str(x, 'tags', { max: 32 })))
        : (row ? row.tags : '[]'),
      source,
      // 看不出是花掉还是挪地方的、没写金额的，新来的一律等人（等银行那条）说清楚。
      status: isNew && (flagged || isOutdated || isUntold({ amount_cents: amountCents, source })) ? 'pending' : status,
      // 新建缺省计入余额；PATCH 没传就沿用（转成债务往来时也不动它，见 debts.js）。
      off_balance: given('offBalance') ? (v.bool(b.offBalance, 'offBalance') ? 1 : 0) : (row ? row.off_balance : 0),
      confidence: given('confidence') ? (v.isMissing(b.confidence) ? null : v.num(b.confidence, 'confidence', { min: 0, max: 1 })) : (row ? row.confidence : null),
      raw_text: given('rawText') ? v.optStr(b.rawText, 'rawText', { max: 4000 }) : (row ? row.raw_text : null),
      source_app: given('sourceApp') ? v.optStr(b.sourceApp, 'sourceApp', { max: 120 }) : (row ? row.source_app : null),
      capture_id: given('captureId') ? v.optStr(b.captureId, 'captureId', { max: 64 }) : (row ? row.capture_id : null),
    };
  }

  /** 这次请求里有没有账户因为余额校准过、没跟着这笔动：回给 App 说一声（`balanceHeld`）。处理函数都是同步的，不会串。 */
  let held = false;
  const bodyOf = (row, extra) => ({ transaction: txJson(row), ...extra, ...(held ? { balanceHeld: true } : {}) });
  const reply = (res, status, row) => sendJson(res, status, bodyOf(row));

  /** `at` 那一刻校准余额时填的数，是不是已经把这笔算在里面了：那时它就在账上，或者钱是那以前动的。只知道哪天的按天比。 */
  function isSettled(row, at) {
    if (row.created_at <= at) return true;
    if (DAY_ONLY_RE.test(row.occurred_at)) {
      return row.occurred_at.slice(0, 10) < new Date(Date.parse(at) + 8 * 3600 * 1000).toISOString().slice(0, 10);
    }
    return Date.parse(row.occurred_at) <= Date.parse(at) - CLOCK_SLACK_MS;
  }

  /**
   * 这个账户（板块）的余额是哪一刻校准的，没校准过回空。投资、股票账户不守：那里的余额是投进去的本金，补登一笔早先买的理财，
   * 本金就该加进来（钱从哪个账户出的，那边照守）。
   */
  function calibratedAt(table, id, currency) {
    const row = db.get(`SELECT * FROM ${table} WHERE id = ?`, id);
    if (table === 'funds') return JSON.parse(row?.calibrated_at || '{}')[currency];
    return row?.kind === 'invest' || row?.kind === 'stock' ? null : row?.calibrated_at;
  }

  /**
   * 一行流水从 `before` 写成了 `after`（新记的 before 是 null）。余额校准过的，填的是那一刻的真实数，以前的账都算在里面了 ——
   * 晚到的通知、补记的旧发票、删掉一笔记重的，都不该再动它：动了多少，从期初里找回来。校准以后的账照常加减。
   * 人亲手把旧账的「不计余额」翻过来的，是要按期初 + 流水算，这个账户就不再守着。
   */
  function holdBalance(before, after) {
    const flipped = !!before && before.off_balance !== after.off_balance;
    const pots = new Map();
    for (const [row, sign] of [[before && { ...before, off_balance: after.off_balance }, -1], [after, 1]]) {
      for (const { table, id, currency, cents } of sql.effectsOf(row)) {
        const key = `${table} ${id} ${currency}`;
        if (!pots.has(key)) pots.set(key, { table, id, currency, cents: 0, all: 0, at: calibratedAt(table, id, currency) });
        const pot = pots.get(key);
        pot.all += sign * cents;
        if (pot.at && isSettled(row, pot.at)) pot.cents += sign * cents;
      }
    }
    for (const { table, id, currency, cents, all, at } of pots.values()) {
      const stamp = [db.now(), db.nextSeq(), id];
      if (flipped && table === 'accounts' && at && isSettled(after, at)) {
        db.run('UPDATE accounts SET calibrated_at = NULL, updated_at = ?, seq = ? WHERE id = ?', ...stamp);
      }
      if (cents === 0) continue;
      if (table === 'accounts') {
        db.run('UPDATE accounts SET initial_balance_cents = initial_balance_cents - ?, updated_at = ?, seq = ? WHERE id = ?', cents, ...stamp);
        held ||= cents === all;
      } else {
        const open = sql.parseOpenings(db.get('SELECT opening_balances AS o FROM funds WHERE id = ?', id).o);
        open.set(currency, (open.get(currency) || 0) - cents);
        db.run('UPDATE funds SET opening_balances = ?, updated_at = ?, seq = ? WHERE id = ?', JSON.stringify(Object.fromEntries(open)), ...stamp);
      }
    }
  }

  /** 让位：标成重复，指着它的（物品、周期账单的某一期……）都改认留下的那条。 */
  function yieldTo(row, keep) {
    writeCols(row.id, { status: 'duplicate', duplicate_of_id: keep.id }, db.now());
    ctx.recurring?.repoint(row.id, keep.id);
  }

  /** 照 lib/same_money.js 说的，把一笔的账户改准。 */
  function applyFix(id, fix, reqCtx) {
    if (!fix) return;
    updateOne(id, fix.patch, reqCtx, 'merge');
    markGuess(id, fix.guess);
  }

  /** 标成重复的 row 是哪一笔的重复。 */
  function sameAs(row) {
    const root = row.status === 'duplicate' ? rootOf(db, row) : null;
    return root && { id: root.id, name: root.merchant || root.note };
  }

  /** 人改过这笔（只点了「正确」的不算）。 */
  const isEdited = (id) => !!db.get("SELECT 1 AS ok FROM activity WHERE entity = 'transaction' AND entity_id = ? AND action = 'update'", id);

  /** 同一刻先到的那条 echo，跟着后来的这条一起并到 keep 上：它知道钱从哪张卡走的，别丢了。 */
  function fold(echo, keep, reqCtx) {
    applyFix(keep.id, fixById(db, keep.id, echo), reqCtx);
    yieldTo(echo, keep);
  }

  /** 照对上的那一条（findCaught、findPaid 给的 side / to / sure）定下账户，返回现在哪一边还是猜的。说准了没有账户的，就空着。 */
  function seat(cols, guess, { side, to, sure }) {
    if (to || sure) cols[side] = to;
    if (!sure) return side;
    return guess === side ? null : guess;
  }

  /** 记下（`side` 为空就清掉）这笔哪一边的账户是猜的，见 lib/same_money.js。 */
  function markGuess(id, side) {
    if (side) db.run('INSERT OR REPLACE INTO tx_guesses(transaction_id, side) VALUES(?, ?)', id, side);
    else db.run('DELETE FROM tx_guesses WHERE transaction_id = ?', id);
  }

  /**
   * 写一条流水。校验先做（不占写锁），幂等检查与查重在同一个事务里。
   * @param {{typed?: boolean, guessed?: 'account_id' | 'to_account_id' | null}} opts typed = 人在 App 里亲手记的（别的模块替人记的不算）；
   *   guessed = 哪一边的账户是猜的（不传就看请求体的 `accountGuessed` / `toAccountGuessed`）
   * @returns {{row: object, created: boolean, duplicate?: object|null, replaced?: object|null}} duplicate = 它是哪一笔的重复 {id, name}
   */
  function createOne(body, reqCtx, { typed = false, guessed = null } = {}) {
    const b = v.body(body);
    const clientId = v.optStr(b.clientId, 'clientId', { max: 64 });
    const existing = clientId ? db.get('SELECT * FROM transactions WHERE client_id = ?', clientId) : null;
    if (existing) return { row: existing, created: false, duplicate: sameAs(existing) };

    const cols = normalize(b, { member: reqCtx.member });
    const caught = DEDUPE_SOURCES.has(cols.source);
    const byHand = typed && cols.source === 'manual';
    let guess = guessed ?? guessedSide(b) ?? onlyWallet(db, cols);
    if (guess && !cols[guess]) guess = null;
    const apartFrom = v.list(b.apartFrom, 'apartFrom', { max: 20 }).map((x) => v.str(x, 'apartFrom', { max: 64 }));

    return db.tx(() => {
      if (clientId) {
        const again = db.get('SELECT * FROM transactions WHERE client_id = ?', clientId);
        if (again) return { row: again, created: false, duplicate: sameAs(again) };
      }
      // 先认同一刻的（不然第二条通知会去顶另一笔自动记的），再顶替自动记的那笔（不然真账会被当成它的重复），最后按日子认。
      // 同一刻的那条要是还没和别的账对上，这一条接着认：支付宝说的账户对得上，银行那条就跟着它走。
      const opts = { guessed: guess, apartFrom };
      const echo = caught ? findEcho(db, cols, opts) : null;
      const open = !echo || isLoose(db, echo.id);
      // 没写金额的，和周期账单、手记的都没法比：只看同一刻、晚到一会儿的那几条。
      const untold = isUntold(cols);
      const claimed = open && !untold ? ctx.recurring?.claim(cols, b, { ...opts, byName: !typed }) ?? null : null;
      if (claimed && claimed[guess] === cols[guess]) guess = null;
      // 自动记的那笔已经让过位了：这一期的真账，按规则找得到是哪一笔。
      const run = !claimed && open && !untold && (caught || byHand) ? ctx.recurring?.paidRun(cols, opts) : null;
      // 手记的照记，让位的是已经抓到的那条；它知道的（哪家店、哪个账户）补上来。
      const mine = byHand ? findCaught(db, cols, { guessed: guess, run }) : [];
      let twin = null;
      let retold = null;
      let along = echo; // 跟着这条一起并过去的
      if (caught && !claimed) {
        if (open && !untold) twin = findTwin(db, cols, { ...opts, run }) || ctx.recurring?.splitTwin(cols, opts);
        // 同一刻的那笔还没有数目，这条说的却对得上早几分钟的一笔：短信先到，手机断了一阵网，微信后来才到。三条是一笔。
        // 三条凑不成一笔的（早几分钟的是支付宝付的，没数目的是微信），这条归数目对得上的，没数目的留着问人。
        if (!twin && (!echo || (isUntold(echo) && !untold))) {
          twin = retold = findRetold(db, cols, { ...opts, joining: echo });
          if (!twin && echo) {
            twin = retold = findRetold(db, cols, opts);
            if (twin && twin.id !== echo.id) along = null;
          }
        }
        if (!twin && !echo && !untold) twin = findOtherSide(db, cols, opts);
        twin ||= echo;
      } else if (byHand && !claimed && mine.length === 0) {
        twin = findNoted(db, cols, opts);
      }
      if (twin) {
        let more = open && (twin === echo || twin === retold) ? tellsMore(twin, cols) : null;
        // 人改过的听人的，只补他还没填的那个数目。
        if (more && isEdited(twin.id)) more = more.amountCents ? { amountCents: more.amountCents } : null;
        if (more) updateOne(twin.id, more, reqCtx, 'merge');
        applyFix(twin.id, twin.fix, reqCtx);
        if (along && along.id !== twin.id) fold(along, twin, reqCtx);
        Object.assign(cols, { status: 'duplicate', duplicate_of_id: twin.id });
      }

      for (const m of mine) guess = seat(cols, guess, m);
      if (mine.length > 0 && cols.type !== 'transfer') {
        for (const [name, col] of [['merchant', 'merchant'], ['categoryId', 'category_id']]) {
          if (v.isMissing(b[name]) || b[name] === '') cols[col] = mine[0][col];
        }
      }
      // 晚上才想起来记中午的饭钱，时间没改、还是现在：几点付的听抓到的那条。
      if (mine.length > 0 && Math.abs(Date.parse(cols.occurred_at) - Date.now()) <= CLOCK_SLACK_MS) cols.occurred_at = mine[0].occurred_at;
      const id = crypto.randomUUID();
      const now = db.now();
      const all = {
        id,
        client_id: clientId,
        ...cols,
        created_by: reqCtx.member.id,
        created_at: now,
        updated_at: now,
        seq: db.nextSeq(),
      };
      const keys = Object.keys(all);
      db.run(
        `INSERT INTO transactions(${keys.join(', ')}) VALUES(${keys.map(() => '?').join(', ')})`,
        ...keys.map((k) => all[k]),
      );
      if (guess && cols[guess]) markGuess(id, guess);
      logActivity(db, { memberId: reqCtx.member.id, action: 'create', entity: 'transaction', entityId: id, at: now });
      const row = reread(id);
      holdBalance(null, row);
      for (const other of mine) yieldTo(other, row);
      const vague = twin || claimed ? null : findUntold(db, cols);
      if (vague) yieldTo(vague, row);
      const replaced = claimed
        ? ctx.recurring.settled(claimed, row)
        : mine.length > 0 ? { id: mine[0].id, name: mine[0].merchant || row.merchant } : null;
      if (claimed && echo) fold(echo, row, reqCtx);
      return { row: reread(id), created: true, duplicate: twin ? { id: twin.id, name: twin.merchant || twin.note } : null, replaced };
    });
  }

  /**
   * 「同时记一笔」：物品、持仓、会员、债务那边说「这笔钱动了」。付款时多半已经抓到、或者从账单里导进来过 ——
   * 认下那一笔（补上这边填的账户、板块、类别，顺带确认），不再记一遍；真没有才新建。
   * @param {{guessed?: 'account_id' | 'to_account_id' | null, days?: number}} opts guessed = 哪一边的账户是表单猜的、不是人选的；
   *   days = 日子最多差几天
   * @returns {{row: object, found: boolean}} found = 认的是已经在账上的
   */
  function recordOnce(body, reqCtx, { guessed = null, days } = {}) {
    const b = { source: 'manual', ...body };
    const cols = normalize(b, { member: reqCtx.member });
    return db.tx(() => {
      const replay = b.clientId && db.get('SELECT 1 AS ok FROM transactions WHERE client_id = ?', b.clientId);
      const seen = replay ? [] : findPaid(db, cols, { guessed, days });
      if (seen.length === 0) return { row: createOne(b, reqCtx, { guessed }).row, found: false };

      let guess = guessed;
      for (const p of seen) guess = seat(cols, guess, p);
      const [paid] = seen;
      const transfer = cols.type === 'transfer';
      // 不计余额的导入行改成转账，另一头（投资账户）也会跟着不算；照新的记一笔，那行只留个底。
      const inDebt = transfer && [cols.account_id, cols.to_account_id]
        .some((id) => db.get('SELECT kind FROM accounts WHERE id = ?', id)?.kind === 'debt');
      const convert = !transfer || inDebt || !paid.off_balance;
      const given = (name) => (v.isMissing(b[name]) || b[name] === '' ? {} : { [name]: b[name] });
      const row = !convert ? createOne({ ...b, accountId: cols.account_id, toAccountId: cols.to_account_id }, reqCtx).row : updateOne(paid.id, transfer
        ? {
            ...asTransfer(cols.account_id, cols.to_account_id), merchant: cols.merchant, status: 'confirmed',
            ...(isFlagged(paid) ? { note: cols.note } : {}),
          }
        : {
            ...given('fundId'), ...given('categoryId'), ...given('memberId'), status: 'confirmed', accountId: cols.account_id,
            merchant: paid.merchant || cols.merchant,
            note: (!isFlagged(paid) && paid.note) || cols.note || cols.merchant,
          }, reqCtx);
      markGuess(row.id, guess && row[guess] ? guess : null);
      // 转账的另一头也抓到了（或者上面没改那行）：都是这一笔，标成重复，不再算。
      for (const twin of convert ? seen.slice(1) : seen) yieldTo(twin, row);
      return { row, found: true };
    });
  }

  /** App 送来的一笔：手记的、抓到的通知（iPhone 的由 modules/inbox.js 送进来）。回响应体。 */
  function record(body, reqCtx) {
    held = false;
    const { row, created, duplicate, replaced } = createOne(body, reqCtx, { typed: true });
    if (replaced || duplicate) held = false; // 说的是「替下了」「已经记过了」那一句
    // `kept` = 留下的那笔现在的样子：手机上先弹的那条通知照它改（银行那条来了，才知道是哪家店）。
    const same = duplicate ? { duplicate: true, sameAs: duplicate, kept: txJson(reread(duplicate.id)) } : {};
    return { created, body: bodyOf(row, { ...same, ...(replaced ? { replaced } : {}) }) };
  }

  function create(req, res, reqCtx) {
    const { created, body } = record(reqCtx.body, reqCtx);
    sendJson(res, created ? 201 : 200, body);
  }

  /** 批量导入/补传：每条各自成败，HTTP 恒 200，客户端按 results 逐条处理。 */
  function batch(req, res, reqCtx) {
    const b = v.body(reqCtx.body);
    const items = v.list(b.items, 'items', { max: MAX_BATCH, required: true });
    const results = items.map((item) => {
      const clientId = v.isObject(item) && typeof item.clientId === 'string' ? item.clientId : null;
      try {
        const { row, created, duplicate, replaced } = createOne(item, reqCtx, { typed: true });
        const out = { clientId, id: row.id, status: created ? 'created' : 'exists' };
        if (duplicate) Object.assign(out, { duplicate: true, sameAs: duplicate });
        if (replaced) out.replaced = replaced;
        return out;
      } catch (e) {
        if (!(e instanceof HttpError)) log.error('transactions', `batch item failed: ${e.stack || e}`);
        return {
          clientId,
          status: 'error',
          error: e instanceof HttpError ? e.code : 'internal',
          message: e instanceof HttpError ? e.message : '服务器内部错误',
        };
      }
    });
    sendJson(res, 200, { results });
  }

  // ── 列表 ───────────────────────────────────────────────────────────────
  const encodeCursor = (row) => Buffer.from(`${row.occurred_at}|${row.id}`, 'utf8').toString('base64url');

  function decodeCursor(raw) {
    const text = Buffer.from(String(raw), 'base64url').toString('utf8');
    const at = text.indexOf('|');
    if (at <= 0 || at === text.length - 1) v.bad('cursor', '游标无效');
    return { occurredAt: text.slice(0, at), id: text.slice(at + 1) };
  }

  /**
   * 日期边界。只给日期（`2026-09-05`）时比的是 `occurred_at` 的前 10 位，也就是
   * **客户端本地的那一天** —— 北京时间凌晨 1 点的那顿夜宵算 5 号，不能因为它的
   * UTC 是 4 号就掉出去。给完整 ISO 时刻时按字符串原样比。
   * @returns {{sql: string, value: string}}
   */
  function bound(raw, field, upper) {
    const op = upper ? '<=' : '>=';
    if (DATE_ONLY_RE.test(raw)) {
      if (Number.isNaN(Date.parse(`${raw}T00:00:00Z`))) v.bad(field, `${field} 不是有效日期`);
      return { sql: `substr(occurred_at, 1, 10) ${op} ?`, value: raw };
    }
    return { sql: `occurred_at ${op} ?`, value: v.isoInstant(raw, field) };
  }

  function list(req, res, reqCtx) {
    const q = reqCtx.query;
    const where = ['deleted_at IS NULL'];
    const args = [];
    const add = (sql, ...vals) => {
      where.push(sql);
      args.push(...vals);
    };
    const has = (name) => q[name] !== undefined && q[name] !== '';

    if (has('type')) add('type = ?', v.enumOf(q.type, 'type', TYPES));
    if (has('status')) add('status = ?', v.enumOf(q.status, 'status', STATUSES));
    if (has('source')) add('source = ?', v.enumOf(q.source, 'source', SOURCES));
    // 基金/账户过滤把「转入这一侧」也算上：拨进某个基金的那笔，是这个基金的流水。
    if (has('fundId')) add('(fund_id = ? OR to_fund_id = ?)', q.fundId, q.fundId);
    if (has('accountId')) add('(account_id = ? OR to_account_id = ?)', q.accountId, q.accountId);
    if (has('categoryId')) add('category_id = ?', q.categoryId);
    if (has('memberId')) add('member_id = ?', q.memberId);
    if (has('offBalance')) add('off_balance = ?', queryFlag(q.offBalance, 'offBalance'));
    for (const [param, upper] of [['from', false], ['to', true]]) {
      if (!has(param)) continue;
      const b = bound(q[param], param, upper);
      add(b.sql, b.value);
    }
    if (has('q')) {
      const needle = `%${String(q.q).replace(/[\\%_]/g, (c) => `\\${c}`)}%`;
      add("(merchant LIKE ? ESCAPE '\\' OR note LIKE ? ESCAPE '\\')", needle, needle);
    }
    if (has('cursor')) {
      const c = decodeCursor(q.cursor);
      add('(occurred_at < ? OR (occurred_at = ? AND id < ?))', c.occurredAt, c.occurredAt, c.id);
    }
    const limit = has('limit') ? v.int(q.limit, 'limit', { min: 1, max: MAX_LIMIT }) : DEFAULT_LIMIT;

    const rows = db.all(
      `SELECT * FROM transactions WHERE ${where.join(' AND ')} ORDER BY occurred_at DESC, id DESC LIMIT ?`,
      ...args, limit + 1,
    );
    const page = rows.slice(0, limit);
    const out = { items: page.map(txJson) };
    if (rows.length > limit) out.nextCursor = encodeCursor(page[page.length - 1]);
    sendJson(res, 200, out);
  }

  /** 去过的店各自归到哪：记一笔的联想、App 识别通知都靠它。口径在 lib/merchant_memory.js。 */
  function merchants(req, res, reqCtx) {
    sendJson(res, 200, { items: loadMerchantMemory(db, { memberId: reqCtx.member.id }).items.slice(0, MAX_ITEMS) });
  }

  // ── 单条 ───────────────────────────────────────────────────────────────
  /** 这笔算在哪条周期账单上，也一并告诉详情页（`recurringId`，没有就不带）。 */
  function read(req, res, reqCtx) {
    const row = mustExist(reqCtx.params.id);
    const out = { transaction: txJson(row) };
    const rule = ctx.recurring?.ruleOf(row.id);
    if (rule) out.recurringId = rule.id;
    sendJson(res, 200, out);
  }

  function writeCols(id, cols, now = db.now()) {
    const before = reread(id);
    const keys = Object.keys(cols);
    db.run(
      `UPDATE transactions SET ${[...keys.map((k) => `${k} = ?`), 'updated_at = ?', 'seq = ?'].join(', ')} WHERE id = ?`,
      ...keys.map((k) => cols[k]), now, db.nextSeq(), id,
    );
    holdBalance(before, reread(id));
  }

  /** 这一笔算不算数。 */
  const counts = (row) => !row.deleted_at && (row.status === 'confirmed' || row.status === 'pending');

  /**
   * 人改的、删的走这里：写完再看这笔还算不算数。
   *   · 不算了（删了、作废了），标成它的重复的那条顶上：钱是真动过的，不能跟着一起没了。人手记的总要顶上；
   *     抓来的，只在这笔是手记的、导进来的时候顶上 —— 两条都是抓来的，删掉就是都不要了。
   *     顶上来的那条还指着它（duplicate_of_id），它又算数了（撤销删除、重新确认）再让回去。
   *     没写金额的排在最后，真轮到它，还得问人；
   *   · 说了「不是重复」的，从此是单独的一笔，不再指着谁。手记的那笔当初借了它的时间，也还自己的。
   */
  function writeStatus(row, cols, now) {
    if (row.status === 'duplicate' && cols.status && cols.status !== 'duplicate') {
      const typed = byId(row.duplicate_of_id);
      if (row.source !== 'manual' && typed?.source === 'manual' && typed.occurred_at === row.occurred_at) {
        writeCols(typed.id, { occurred_at: localIso(new Date(typed.created_at)) }, now);
      }
      cols = { ...cols, duplicate_of_id: null };
    }
    writeCols(row.id, cols, now);
    const on = counts(reread(row.id));
    if (on === counts(row)) return;
    const heir = on
      ? db.get("SELECT id FROM transactions WHERE duplicate_of_id = ? AND status IN ('confirmed', 'pending') AND deleted_at IS NULL", row.id)
      : db.get(
        "SELECT id, amount_cents, source FROM transactions WHERE duplicate_of_id = ? AND status = 'duplicate' AND deleted_at IS NULL AND (source = 'manual'" +
          ` OR (type = ? AND ${row.source === 'manual' || row.source === 'import'}))` +
          " ORDER BY source <> 'manual', source = 'import', amount_cents = 0, account_id IS NOT ?, occurred_at LIMIT 1",
        row.id, row.type, row.account_id,
      );
    if (heir) writeCols(heir.id, { status: on ? 'duplicate' : isUntold(heir) ? 'pending' : 'confirmed', duplicate_of_id: row.id }, now);
  }

  /** 删一笔（软删）。 */
  const erase = (row, now) => writeStatus(row, { deleted_at: now }, now);

  /**
   * 通知上的「正确」「修改」、待处理里的「确认」，说的是这笔钱，不是那一行：它后来并进了别的一笔（标成重复），就落到留下的那笔上。
   * 照着那一行改，会当成「不是重复」、又算一遍。真要说不是重复的，是 PATCH 状态、或者 restore。
   */
  const paymentOf = (row) => (row.status === 'duplicate' && rootOf(db, row)) || row;

  /**
   * 光说一句「对」「照记」不算数的，留在待确认里：
   *   · 「疑似转账」：是挪了个地方还是真花掉了，没说。当成花掉的，还信用卡就把消费又算了一遍。说了收支、挑了类别的才算选过；
   *   · 通知里没写金额的：得补上数目。
   */
  const isUndecided = (row, b = {}) => row.status !== 'confirmed'
    && ((isFlagged(row) && !b.type && !b.categoryId) || (isUntold(row) && !(b.amountCents > 0)));

  /**
   * 改一条已有的流水：PATCH 的全部校验（没传的沿用旧值、转账成对）+ 写入 + 活动日志。
   * 债务把一笔已有的支出 / 收入转成往来也走这里（`ctx.updateTransaction`），不走 HTTP。
   * @param {'update' | 'merge'} action 日志里怎么记：merge = 又来了一条说同一笔的，照它补准的，不是人改的
   * @returns {object} 改完后的行
   */
  function updateOne(id, body, reqCtx, action = 'update') {
    const row = mustExist(id);
    const cols = normalize(body, { row, member: reqCtx.member });
    return db.tx(() => {
      // 照另一条补准的，修改时间不动：商户记忆（lib/merchant_memory.js）靠它认哪些是人亲手定的。
      writeStatus(row, cols, action === 'merge' ? row.updated_at : db.now());
      if (body.accountId !== undefined || body.toAccountId !== undefined) markGuess(row.id, null);
      logActivity(db, { memberId: reqCtx.member.id, action, entity: 'transaction', entityId: row.id });
      const next = reread(row.id);
      ctx.recurring?.follow(row, next);
      return next;
    });
  }

  /**
   * 通知里没写金额的 row，人补上了数目，这才比得了：短信晚到、单独记着的，自己手记过的，周期账单到日子记的，说的都是它，别又算一遍。
   * 抓来的、自动记的让给人刚补的这条，它们知道的补上来；手记的、登记时顺带记的、人改过的，是它让给人家。
   * @param {object} said 人说过的（PATCH 的写法）：这一次的，加上早先改过的
   * @returns {{row: object, duplicate?: object, replaced?: object}} 同 createOne
   */
  function reconcile(row, said, guessed, reqCtx) {
    const cols = { ...row };
    const opts = { guessed };
    const lacks = (name) => v.isMissing(said[name]) || said[name] === '';
    const echo = findEcho(db, cols, opts);
    const open = !echo || isLoose(db, echo.id);
    const claimed = open ? ctx.recurring?.claim(cols, said, { ...opts, typed: true }) : null;
    if (claimed) {
      writeCols(row.id, Object.fromEntries(Object.entries(cols).filter(([k, x]) => x !== row[k])));
      if (guessed && claimed[guessed] === cols[guessed]) markGuess(row.id, null);
      const replaced = ctx.recurring.settled(claimed, reread(row.id));
      if (echo) fold(echo, row, reqCtx);
      return { row: reread(row.id), replaced };
    }
    const noted = open && (findTwin(db, cols, { ...opts, run: ctx.recurring?.paidRun(cols, opts) }) || ctx.recurring?.splitTwin(cols, opts));
    const twin = noted || echo || findRetold(db, cols, opts);
    if (!twin) return { row };
    if (DEDUPE_SOURCES.has(twin.source) && twin.type === row.type && !isEdited(twin.id)) {
      updateOne(row.id, {
        ...(lacks('merchant') && twin.merchant ? { merchant: twin.merchant } : {}),
        ...(lacks('categoryId') && twin.category_id ? { categoryId: twin.category_id } : {}),
        ...(twin.status === 'confirmed' && !isFlagged(row) ? { status: 'confirmed' } : {}),
      }, reqCtx, 'merge');
      fold(twin, row, reqCtx);
      return { row: reread(row.id), replaced: { id: twin.id, name: twin.merchant || row.merchant } };
    }
    applyFix(twin.id, twin.fix, reqCtx);
    if (echo && echo.id !== twin.id) fold(echo, twin, reqCtx);
    yieldTo(row, twin);
    return { row: reread(row.id), duplicate: { id: twin.id, name: twin.merchant || twin.note } };
  }

  /**
   * 人在编辑页里改的。表单每次都把账户带上来：没换就还是猜的，只改了个备注，不等于账户说准了。
   * 把抓来的一条「疑似转账」改成了转账：另一边的通知要是已经单独记着，那是同一笔，让位。
   * 给没写金额的补上了数目，要再对一遍，见 reconcile；对上了的，回法和新记一笔一样（`sameAs`、`replaced`）。
   * `followDuplicate: true` = 改的时候看到的不是「重复」（通知上回的、确认一笔待确认的），见 paymentOf。
   */
  function patch(req, res, reqCtx) {
    held = false;
    const b = v.body(reqCtx.body);
    const asked = mustExist(reqCtx.params.id);
    const before = !v.isMissing(b.followDuplicate) && v.bool(b.followDuplicate, 'followDuplicate') ? paymentOf(asked) : asked;
    // 留下的那笔已经是转账了（借还、理财）：支出的那几项不往上套，只跟着确认。
    const body = before.type === asked.type ? { ...b } : { status: b.status };
    if (body.status === 'confirmed' && isUndecided(before, body)) body.status = 'pending';
    const guess = db.get('SELECT side FROM tx_guesses WHERE transaction_id = ?', before.id)?.side;
    const said = isEdited(before.id) ? { ...txJson(before), ...body } : body;
    const { row: next, duplicate, replaced } = db.tx(() => {
      const row = updateOne(before.id, body, reqCtx);
      const guessed = guess && row[guess] && row[guess] === before[guess] ? guess : null;
      if (guessed) markGuess(row.id, guessed);
      if (DEDUPE_SOURCES.has(row.source) && before.type !== 'transfer' && row.type === 'transfer') {
        for (const other of findCaught(db, { ...row, created_at: null }, { was: before.type })) yieldTo(other, row);
      } else if (isUntold(before) && !isUntold(row) && counts(row)) return reconcile(row, said, guessed, reqCtx);
      return { row };
    });
    if (duplicate || replaced) held = false;
    sendJson(res, 200, bodyOf(next, { ...(duplicate ? { duplicate: true, sameAs: duplicate } : {}), ...(replaced ? { replaced } : {}) }));
  }

  function remove(req, res, reqCtx) {
    held = false;
    const row = mustExist(reqCtx.params.id);
    const next = db.tx(() => {
      const now = db.now();
      erase(row, now);
      logActivity(db, { memberId: reqCtx.member.id, action: 'delete', entity: 'transaction', entityId: row.id, at: now });
      return reread(row.id);
    });
    reply(res, 200, next);
  }

  /** 撤销删除，也用来撤销「替下了自动记的那笔」（两笔都要）：删了的放回来，标成重复的照记。别的原样返回。 */
  function restore(req, res, reqCtx) {
    const row = reread(reqCtx.params.id);
    if (!row) throw new HttpError(404, 'not_found', '这笔流水不存在');
    if (row.deleted_at || row.status === 'duplicate') {
      db.tx(() => {
        const now = db.now();
        writeStatus(row, row.deleted_at ? { deleted_at: null } : { status: isUndecided(row) ? 'pending' : 'confirmed' }, now);
        logActivity(db, { memberId: reqCtx.member.id, action: 'restore', entity: 'transaction', entityId: row.id, at: now });
      });
    }
    sendJson(res, 200, { transaction: txJson(reread(row.id)) });
  }

  /**
   * 多选后的改/删，一个事务里全成或全败。每行照走 PATCH 的 normalize，所以引用校验、
   * 转账成对的约束都和单条修改一模一样，不会因为批量而多出一条后门。
   */
  function bulk(req, res, reqCtx) {
    const b = v.body(reqCtx.body);
    const ids = [...new Set(
      v.list(b.ids, 'ids', { max: MAX_BULK, required: true }).map((id) => v.str(id, 'ids', { max: 64 })),
    )];
    if (ids.length === 0) v.bad('ids', 'ids 至少要有一项');
    if (b.delete !== undefined && typeof b.delete !== 'boolean') {
      throw new HttpError(400, 'invalid_bulk', 'delete 只能是 true');
    }
    const isDelete = b.delete === true;
    if (v.isMissing(b.patch) === !isDelete) throw new HttpError(400, 'invalid_bulk', 'patch 和 delete 要恰好给一个');

    let patchBody = null;
    let transferBody = null;
    if (!isDelete) {
      const keys = v.isObject(b.patch) ? Object.keys(b.patch) : [];
      if (keys.length === 0 || keys.some((k) => !BULK_FIELDS.includes(k))) {
        throw new HttpError(400, 'invalid_bulk', `patch 只能改 ${BULK_FIELDS.join('/')}，且至少一项`);
      }
      // 批量只做「确认」：待确认一键清空是真实需求，批量标成 void/duplicate 不是。
      if (b.patch.status !== undefined) v.enumOf(b.patch.status, 'status', ['confirmed']);
      patchBody = b.patch;
      // 转账没有类别，基金又是成对的：只改一边钱就凭空消失，所以这两项对转账跳过。
      transferBody = Object.fromEntries(keys.filter((k) => k !== 'categoryId' && k !== 'fundId').map((k) => [k, b.patch[k]]));
    }

    const count = db.tx(() => {
      const now = db.now();
      for (const id of ids) {
        const row = mustExist(id);
        if (isDelete) {
          erase(row, now);
          continue;
        }
        // 「确认」只管待确认的：一起选中的「疑似重复」不会变成「不是重复」，「疑似转账」得点开选。
        const { status, ...rest } = row.type === 'transfer' ? transferBody : patchBody;
        const body = row.status === 'duplicate' || isUndecided(row, rest) ? rest : { ...rest, status };
        writeStatus(row, normalize(body, { row, member: reqCtx.member }), now);
        if (patchBody.accountId !== undefined) markGuess(row.id, null);
        ctx.recurring?.follow(row, reread(row.id));
      }
      logActivity(db, {
        memberId: reqCtx.member.id, action: isDelete ? 'bulk_delete' : 'bulk_update', entity: 'transaction', at: now,
      });
      return ids.length;
    });
    sendJson(res, 200, isDelete ? { deleted: count } : { updated: count });
  }

  /** confirm / void：状态流转是单独的接口，客户端不用拼 PATCH 体。 */
  const setStatus = (status) => (req, res, reqCtx) => {
    const asked = mustExist(reqCtx.params.id);
    const row = status === 'confirmed' ? paymentOf(asked) : asked;
    if (status === 'confirmed' && isUndecided(row)) {
      if (isUntold(row)) throw new HttpError(409, 'needs_amount', '通知里没写金额，点开补上再确认');
      throw new HttpError(409, 'needs_type', `这笔像是转账，点开选一下：是转账，还是真的${row.type === 'income' ? '收到了' : '花掉了'}`);
    }
    const next = db.tx(() => {
      writeStatus(row, { status }, db.now());
      logActivity(db, { memberId: reqCtx.member.id, action: status, entity: 'transaction', entityId: row.id });
      return reread(row.id);
    });
    sendJson(res, 200, { transaction: txJson(next) });
  };

  // 资产/投资模块「同时记账」要复用同一套校验与写入；它们按字母序先加载，只能在请求时再取。
  ctx.createTransaction = createOne;
  ctx.recordTransaction = record;
  // 物品、持仓、会员、债务的「同时记一笔」：先认已经在账上的，没有才新建。
  ctx.recordOnce = recordOnce;
  // 分给几个板块的工资，来的那一整笔让位（modules/recurring.js 的 foldWhole）。
  ctx.yieldTransaction = yieldTo;
  // 撤销智能导入时，删掉随物品新记的那几笔（lib/perk_import_undo.js）。
  ctx.eraseTransaction = erase;
  // 债务「关联已有流水」把一笔支出 / 收入改成转账：同一套 PATCH 校验与写入。
  ctx.updateTransaction = updateOne;
  // 不校验、直接改几列（自动记的那笔让位）：这张表的 UPDATE 只有这一处，余额校准过的才守得住。
  ctx.writeTransaction = writeCols;
  // 周期账单的规则和流水是同一套字段，校验也用同一套。
  ctx.normalizeTransaction = normalize;
  return {
    name: 'transactions',
    routes: [
      { method: 'GET', pattern: '/transactions', handler: list, maxBody: 0 },
      { method: 'POST', pattern: '/transactions', handler: create },
      // 一批 200 条，64KB 的默认上限不够。
      { method: 'POST', pattern: '/transactions/batch', handler: batch, maxBody: 2 * 1024 * 1024 },
      // 500 个 id 约 20KB，默认上限够用。
      { method: 'POST', pattern: '/transactions/bulk', handler: bulk },
      // 路由取第一条匹配的，静态段要排在 :id 前面。
      { method: 'GET', pattern: '/transactions/merchants', handler: merchants, maxBody: 0 },
      { method: 'GET', pattern: '/transactions/:id', handler: read, maxBody: 0 },
      { method: 'PATCH', pattern: '/transactions/:id', handler: patch },
      { method: 'DELETE', pattern: '/transactions/:id', handler: remove, maxBody: 0 },
      { method: 'POST', pattern: '/transactions/:id/confirm', handler: setStatus('confirmed') },
      { method: 'POST', pattern: '/transactions/:id/void', handler: setStatus('void') },
      { method: 'POST', pattern: '/transactions/:id/restore', handler: restore },
    ],
  };
};

// 查重规则给导入/恢复这类「不走 HTTP 的写入」共用（导出函数上的属性，装载器只看
// 导出本身是不是函数，所以不影响自动装载）。
