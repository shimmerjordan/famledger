'use strict';

// 「这笔钱是不是已经在账上了」只在这里判。一笔钱会从好几条路进来 —— 手记、抓通知、导账单、物品和持仓的「同时记一笔」——
// 各处各判各的就会有漏网的：多扣一次、多加一次。
//
//   findEcho(db, cols, opts)     刚抓来的这条，同一刻是不是已经有一条了：支付宝和银行各推一条
//   tellsMore(root, cols)        …… 后到的这条是不是知道得更多：哪家店、其实是还花呗
//   findTwin(db, cols, opts)     …… 是不是早就记着了：转账的一边、登记物品时顺带记的、付完款自己手记的
//   findRetold(db, cols, opts)   …… 是不是别的应用不在同一刻说过了：短信晚几分钟才到、第二天才收到，退款过几天才入账
//   findOtherSide(db, cols)      …… 是不是自己的钱换了个账户：一边推了支出，一边推了收入
//   findUntold(db, cols)         账单里的这一行，是不是微信只说付了、没说多少的那条
//   findCaught(db, cols, opts)   反过来，手记的这笔是不是已经抓到过、导进来过了
//   findNoted(db, cols, opts)    …… 是不是登记物品、借还的时候已经顺带记过了
//   findPaid(db, cols, opts)     「同时记一笔」要记的这笔，是不是已经在账上了
//   matchBill(db, rows, taken)   账单里的每一行，各对应库里哪一笔
//
// 一笔钱 = 一个正主 + 标成「重复」的几条（同一次付款，几家各说一遍）。比的时候每一条都算数，认下的都是正主。
// 抓来的有准确时间，同一刻的就是同一笔。手记的、到日子自动记的、登记时顺带记的没有，只能按日子认，所以只认一次：
// 认过了再来一条，就真是另一笔。谁先到谁后到，结果一样。
//
// 微信有时只说付了、没说多少（isUntold，存成 0 元）：等别的渠道、等人把数目说了才算数。它和谁都不比数目，所以只认同一刻的。
//
// 账户对不上就不是同一笔。对不对得上、钱最后算在哪个账户，都看 settle：钱包推来的、表单替人填的账户只是猜的，听说得准的；
// 人亲手选了现金、选了另一个钱包的，就是另一笔。明摆着各付各的也不合（apart）：同一个应用报了两家店，两条都只写了日子。
// opts.guessed 是 cols 里哪一边的账户是猜的（列名）；库里的看 tx_guesses 表，查出来在 `guess` 上。
//
// 分不清的时候偏向合成一笔：合错了看得见（标着「疑似重复」、当场能点「两笔都留」），记了两遍没人会告诉你。
//
// 和自动记的那些（周期账单、板块每月进账）是不是同一笔，要看规则和日子，在 lib/recurring_detect.js。
// 加规则先在 test/no_double_cases.test.js 里加一行。

const { addDays } = require('./perks_schema');
const { NOT_SMALL, LOAN, REFUND, BANK_CARD, related, shopOf, walletOf, paidByCard, denies, viaWallet } = require('./recurring_detect');
const v = require('./validate');

/** 同一刻：通知、账单各说各的，前后差不了 3 分钟。 */
const MOMENT_MS = 180 * 1000;
/** 付完款半小时内手记的，小钱也算同一笔；隔得更久的，得是同一家店、或者同一个类别。银行的短信最晚也就晚这么久。 */
const SOON_MS = 30 * 60 * 1000;
/** 晚这么一会儿的短信，不用别的凭据也认；再晚的，见 isLate。 */
const LATE_MS = 10 * 60 * 1000;
/** 微信一次付款弹两条（单独的、折叠的），隔不了这么久；没写数目的，隔得更久又说一遍，就是又付了一次。 */
const AGAIN_MS = 15 * 1000;
// occurred_at 存的是带偏移的本地时间，字符串粗筛时它可能比同一瞬间的 UTC 串前后
// 差一整个时区（-12:00 ~ +14:00）。粗筛放宽 26 小时，精确判定仍在 JS 里按毫秒做。
const OFFSET_SLACK_MS = 26 * 3600 * 1000;
const DAY_MS = 86400000;
/** 自动记的转账和通知差几天还算同一笔（周期账单按月的那档）。 */
const AUTO_DAYS = 5;
/** 登记时填的日子和真正付款那天差几天还算同一笔；提现、还信用卡，另一头入账也可能晚这么几天。 */
const NOTED_DAYS = 2;
/** 商家退了款，几天内到银行卡。 */
const REFUND_DAYS = 7;
/** 只写了日子、没写几点的：账单、登记的、补收到的银行短信存成中午 12 点，自动记的存成早上 9 点。 */
const DAY_ONLY_RE = /T(?:09|12):00:00\+08:00$/;
const isCaught = (row) => row.source === 'notification' || row.source === 'share';
const isDayOnly = (row) => DAY_ONLY_RE.test(row.occurred_at) && !(isCaught(row) && row.occurred_at.includes('T09'));

/** App 从通知里看出「转账」「还款」时写的备注（app/lib/capture/pipeline.dart 的 kTransferNote），等人选转到哪。 */
const TRANSFER_NOTE = '疑似转账，请确认类型';
const isFlagged = (row) => row.note === TRANSFER_NOTE;
/** 通知说付了、没说多少（「微信支付凭证」）：App 按 0 元发过来（app/lib/capture/parser.dart 的 needsAmount），补上数目才算数。 */
const isUntold = (row) => row.amount_cents === 0 && isCaught(row);
/** 原文说的是哪一种挪法：还款、充值提现、买卖理财，钱都还是自己的。只写了「转账」的，说不准是不是给了别人。 */
const MOVES = [/还款|花呗|借呗|白条|微粒贷|月付/, /提现|取款|充值/, /理财|基金|赎回|余额宝|余利宝|零钱通/];
const movesOf = (row) => MOVES.filter((re) => re.test(row.raw_text || ''));
/** 一个人付、两个人的手机都响的那几种卡。 */
const SHARED_CARD = /亲情|亲属|亲密付|附属卡|代付/;

const ROW = 'SELECT t.*, (SELECT g.side FROM tx_guesses g WHERE g.transaction_id = t.id) AS guess';
const LIVE = "t.deleted_at IS NULL AND t.status IN ('confirmed', 'pending')";
/** 没删、没作废的，标成重复的也算。 */
const SAID = "t.deleted_at IS NULL AND t.status <> 'void'";
const CAUGHT = "t.source IN ('notification', 'share')";
/** 借还、理财那边的账户。 */
const BOOKED = "EXISTS(SELECT 1 FROM accounts x WHERE x.id IN (t.account_id, t.to_account_id) AND x.kind IN ('debt', 'invest', 'stock'))";
const isBooked = (db, row) => !!db.get(
  "SELECT 1 AS ok FROM accounts WHERE id IN (?, ?) AND kind IN ('debt', 'invest', 'stock')", row.account_id, row.to_account_id,
);
/** 已经有主了：物品的买入卖出、会员的扣费、人情往来、理财的买卖（流水上写的是「买入 沪深300」）。 */
const OWNED = '(EXISTS(SELECT 1 FROM assets a WHERE a.deleted_at IS NULL AND (a.transaction_id = t.id OR a.sale_transaction_id = t.id))'
  + ' OR EXISTS(SELECT 1 FROM memberships m WHERE m.deleted_at IS NULL AND m.last_charge_tx_id = t.id)'
  + ` OR EXISTS(SELECT 1 FROM debts d WHERE d.deleted_at IS NULL AND instr(d.memo_log, '"transactionId":"' || t.id || '"') > 0)`
  + " OR EXISTS(SELECT 1 FROM holdings h WHERE h.deleted_at IS NULL AND instr(t.merchant, ' ') > 0"
  + "    AND substr(t.merchant, instr(t.merchant, ' ') + 1) = COALESCE(NULLIF(h.name, ''), h.code)))";
/** 已经算作周期账单、板块进账的某一期。 */
const IN_RUN = '(EXISTS(SELECT 1 FROM recurring_runs r WHERE r.transaction_id = t.id)'
  + ' OR EXISTS(SELECT 1 FROM fund_income_runs r WHERE r.transaction_id = t.id))';

const dayOf = (iso) => iso.slice(0, 10);
const gapDays = (a, b) => Math.abs(Date.parse(`${dayOf(a)}T00:00:00Z`) - Date.parse(`${dayOf(b)}T00:00:00Z`)) / DAY_MS;
const gapMs = (a, b) => Math.abs(Date.parse(a) - Date.parse(b));

/** 收支只看得见转账的一边：支出看转出的账户，收入看转入的账户。 */
const SIDE = { expense: 'account_id', income: 'to_account_id' };
const OTHER = { account_id: 'to_account_id', to_account_id: 'account_id' };
const sideAmount = (type) => (type === 'expense' ? 't.amount_cents' : 'COALESCE(t.to_amount_cents, t.amount_cents)');
/** 两边写的商户：true 是同一家，false 是两家，有一边没写（或者只写了「支付宝」）就是 null。 */
function sameShop(a, b) {
  const [x, y] = [shopOf({ merchant: a }), shopOf({ merchant: b })];
  return x && y ? related(x.key, y.key) : null;
}
/** 手记的写着 `typed`，登记顺带记的写着 `noted`（「借给 老王」「买入 沪深300」，说的是后面那个；物品就是它的名字）：说的是同一样。 */
const sameName = (typed, noted) => [noted, noted.replace(/^\p{Script=Han}{1,4} /u, '')].some((x) => sameShop(typed, x) === true);
/** 算作某条周期账单的那几笔，名字多半是规则的（「房租」），不是商户名，不拿来比。 */
const shopIn = (row) => (row.in_run ? '' : row.merchant);
/** 两边都写了名字，说的不是一回事（「房贷」和「贷款扣款」是一回事）。 */
const clash = (a, b) => sameShop(a, b) === false && !(LOAN.test(a) && LOAN.test(b));

const kindOf = (db, accountId) => db.get('SELECT kind FROM accounts WHERE id = ?', accountId)?.kind;

/**
 * 抓来的这条说的是一张卡上的钱，账户却空着：账本里没登记过这张卡（App 认账户的 _ruledOut，app/lib/capture/classifier.dart）。
 * 正主自己没说、标成它的重复的那条说了的，也算（`unlisted`）。
 */
const isUnlisted = (row) => !row.account_id && (!!row.unlisted || (isCaught(row) && BANK_CARD.test(row.raw_text || '')));
/** 账户只是猜了钱包余额、现金。转账两头都得有账户（`needed`），猜的也只能留着。 */
const isPocketGuess = (db, row) => !!row.guess && !row.needed && ['alipay', 'wechat', 'cash'].includes(kindOf(db, row.account_id));

/**
 * 抓来的 paid（导进来的也算）和账上写的那个账户 noted 对不对得上：对不上回 undefined，对得上回 `{ to, sure }` ——
 * 这笔钱该算在哪个账户，这个账户有没有人说准。
 *   · 有一边没写、或者是猜的，听另一边的；两边都是猜的听抓来的，它至少知道是哪个应用推的，等说得准的那条来了再改；
 *   · 没写的那条说了是张没登记过的卡，猜的钱包余额就不是它：`to` 是空的，哪个余额都不动；
 *   · 都说准了又不一样：银行说钱付给了「支付宝」「财付通」、支付宝的账单上写着哪张卡，那是绑卡付的，钱从卡里走，算在卡上；
 *   · 人亲手选了现金、选了另一个钱包的，这条不管猜的是哪个，都不会是它（denies）。
 */
function settle(db, paid, noted) {
  const sure = [paid, noted].some((x) => x.account_id && !x.guess);
  const kind = kindOf(db, noted.account_id);
  if (kind && !noted.guess && paid.account_id !== noted.account_id && denies(kind, paid)) return undefined;
  if ([[paid, noted], [noted, paid]].some(([card, other]) => isUnlisted(card) && isPocketGuess(db, other))) return { to: null, sure: true };
  if (!paid.account_id || !noted.account_id || paid.account_id === noted.account_id) {
    return { to: noted.account_id || paid.account_id || null, sure };
  }
  if (noted.guess) return { to: paid.account_id, sure };
  if (paid.guess) return { to: noted.account_id, sure };
  return paidByCard(kind, paid) ? { to: paid.account_id, sure } : undefined;
}

/**
 * 账上那笔 row 的 `col` 这一边，要照 settle 说的（seat）改成什么；不用改回 null。
 * @returns {{patch: object, guess: string | null} | null} patch 是 PATCH 的写法，guess = 改完以后哪一边还是猜的
 */
function fixOf(row, col, seat) {
  if (!seat || (!seat.to && !seat.sure) || (seat.to === row[col] && seat.sure === (row.guess !== col))) return null;
  return {
    patch: { [col === 'to_account_id' ? 'toAccountId' : 'accountId']: seat.to },
    guess: seat.sure ? (row.guess === col ? null : row.guess) : col,
  };
}

/** 分最小的那一行；一样就取前面的。 */
function best(rows, score) {
  let hit = null;
  let low = Infinity;
  for (const row of rows) {
    const s = score(row);
    if (s < low) [hit, low] = [row, s];
  }
  return hit;
}

/**
 * 数目够特别，碰巧一样的可能很小：上千的不是整百，上百的带零头。名字对不上时靠它 ——
 * 过年给两家各包 1000 是两笔，358.5 的饭钱写成「海底捞」还是「某某餐饮公司」都是一笔。
 */
const isTelling = (cents) => (cents >= 10 * NOT_SMALL ? cents % NOT_SMALL !== 0 : cents >= NOT_SMALL && cents % 100 !== 0);

/** 标成重复的，顺着找到正主。正主删了、作废了，就是顶上来的那条（transactions.js 的 writeStatus，它还指着原来的正主）；也没有就回 null。 */
function rootOf(db, row) {
  let at = row;
  for (let hops = 0; at?.status === 'duplicate' && hops < 5; hops++) {
    const id = at.duplicate_of_id;
    at = db.get(`${ROW} FROM transactions t WHERE t.id = ? AND ${SAID}`, id)
      || db.get(`${ROW} FROM transactions t WHERE t.duplicate_of_id = ? AND ${LIVE}`, id);
  }
  return at && at.status !== 'duplicate' && at.status !== 'void' ? at : null;
}

/** 标成 root 的重复的那几条（root 是顶上来的，就是和它一起指着原来那笔的）；root 是转账的，只要 `col` 那一边的。 */
const echoesOf = (db, root, col = 'account_id') => db.all(
  `${ROW} FROM transactions t WHERE t.duplicate_of_id IN (?, ?) AND t.status = 'duplicate' AND t.deleted_at IS NULL`,
  root.id, root.duplicate_of_id ?? root.id,
).filter((t) => root.type === t.type || SIDE[t.type] === col);

/**
 * 账上的一笔 root（转账看 `col` 那一边）和 noted 说的账户对不对得上，回法同 settle。都说准了又不一样的，再问问标成它的重复的那几条：
 * 支付宝那条留着、招行那条标了重复，登记时选的是招行，也是这一笔；钱算在招行、手记选了支付宝，有一条是支付宝推的，就是绑卡付的。
 */
function settleAny(db, root, noted, echoes = echoesOf(db, root), col = 'account_id') {
  const main = { ...root, account_id: root[col], guess: root.guess === col, unlisted: echoes.some(isUnlisted) };
  const seat = settle(db, main, noted);
  if (seat) return seat;
  for (const row of echoes) {
    const known = !!row.account_id && !row.guess;
    const hit = known ? settle(db, row, noted) : paidByCard(kindOf(db, noted.account_id), row) && { to: main.account_id, sure: true };
    if (hit) return hit;
  }
  return undefined;
}

/** 账上的一条 t，连同它的正主，和这笔钱该算在哪个账户。 */
function said(db, t, noted) {
  const root = rootOf(db, t);
  return { t, root, seat: root ? settleAny(db, root, noted) : undefined };
}

const holds = (db, id, where) => !!db.get(`SELECT 1 AS ok FROM transactions t WHERE t.id = ? AND ${LIVE} AND ${where}`, id);
/** 还没被物品、会员、债务、持仓认走。 */
const isFree = (db, id) => holds(db, id, `NOT ${OWNED}`);
/** 抓来的这一笔还没和别的账对上过：没有主，不是周期账单的某一期，也没改成转账。同一刻再来一条时，还可以帮它认。 */
const isLoose = (db, id) => holds(db, id, `${CAUGHT} AND t.type <> 'transfer' AND NOT ${OWNED} AND NOT ${IN_RUN}`);

/** 只写了日子的一笔（物品、会员）和真正付款的那笔：同一天，或者差几天、但不是小钱或者是同一家。 */
const nearDay = (noted, paid, limit = NOTED_DAYS) => {
  const days = gapDays(noted.occurred_at, paid.occurred_at);
  return days === 0 || (days <= limit && (paid.amount_cents >= NOT_SMALL || sameShop(noted.merchant, paid.merchant) === true));
};

/**
 * 付完款自己又手记了一遍（账户已经比过了）：同一天、付款在前手记在后。
 *   · 自己半小时内记的就是它，名字怎么写都算：人写的是招牌「瑞幸」，通知、账单里是公司全名；
 *   · 隔得更久、名字又对不上的，数目够特别才算（isTelling）；
 *   · 其余的不是小钱就算。小钱还得是同一个人的，写了同一家、或者归在同一类 —— 中午的 35 块饭钱晚上才想起来记是同一笔，
 *     另一个人的 35 块不是。
 * 账单里只写了日子的那几行，几点付的不知道，不比先后和隔了多久。
 * @param {object} typed 手记的；还没落库的没有 created_at，就是现在
 */
const typedAfter = (typed, paid) => {
  if (dayOf(typed.occurred_at) !== dayOf(paid.occurred_at)) return false;
  const timed = !isDayOnly(paid);
  if (timed && Date.parse(paid.occurred_at) > (typed.created_at ? Date.parse(typed.created_at) : Date.now()) + MOMENT_MS) return false;
  const [a, b] = [shopIn(typed), shopIn(paid)];
  const mine = typed.member_id === paid.member_id;
  if (timed && mine && gapMs(typed.occurred_at, paid.occurred_at) <= SOON_MS) return true;
  if (clash(a, b)) return isTelling(paid.amount_cents);
  return paid.amount_cents >= NOT_SMALL
    || (mine && (sameShop(a, b) === true || (!!paid.category_id && paid.category_id === typed.category_id)));
};

/** 原文里写着几点几分、付完还剩多少。 */
const CLOCK = /(?<!\d)([01]?\d|2[0-3])[:时点](\d{1,2})/;
const LEFT = /(?:余额|额度|结余|结存)\D{0,8}(\d[\d,.]*)/;
const writes = (row, re) => (row.raw_text || '').match(re)?.slice(1).map((n) => Number(n.replaceAll(',', ''))).join(':');
/** 两条都写了，写得不一样。 */
const differs = (a, b, re) => { const [x, y] = [writes(a, re), writes(b, re)]; return !!x && !!y && x !== y; };
/** 本地墙上时间距离当天零点过了多少毫秒。 */
const intoDayMs = (iso) => Date.parse(iso.replace(/(?:Z|[+-]\d{2}:\d{2})$/, 'Z')) - Date.parse(`${dayOf(iso)}T00:00:00Z`);
/**
 * 两条说的是不是同一天（至少有一条只写了日子，没写几点）。
 * 零点前几秒付款，钱包通知过了零点才到、银行那条只写了前一天（或者表差一两分钟，银行记了第二天），也算同一天。
 */
function sameCalendarDay(a, b, onlyA = isDayOnly(a), onlyB = isDayOnly(b)) {
  const [da, db] = [dayOf(a.occurred_at), dayOf(b.occurred_at)];
  if (da === db) return true;
  if (onlyA === onlyB) return false;
  const [dated, timed] = onlyA ? [da, b] : [db, a];
  const timedDay = dayOf(timed.occurred_at);
  if (timedDay === addDays(dated, 1)) {
    return intoDayMs(timed.occurred_at) <= (timed.source === 'import' || writes(timed, CLOCK) ? MOMENT_MS : LATE_MS);
  }
  if (timedDay === addDays(dated, -1)) return DAY_MS - intoDayMs(timed.occurred_at) <= MOMENT_MS;
  return false;
}

/**
 * 同一刻、同样的钱，却明摆着是两次付款：
 *   · 一次付款只走一个钱包：一条走支付宝、一条走微信（钱包自己推的，或者银行短信里写着的）；
 *   · 同一个应用报了两家店；写着的时刻、余额不一样（银行一笔只说一次）；或者两条都只写了日子，其实不知道是不是同一刻；
 *     有一条没写数目、又隔了一会儿的（AGAIN_MS）：没有数目可比，只能看它是不是接着说的；
 *   · 两个人的手机，各自的钱包各推各的：一起坐地铁、AA 吃饭。一个人付、两个人都收到的，是亲情卡这种，或者绑的是对方的银行卡 ——
 *     银行那条会写着支付宝、财付通，或者两边说的是同一张卡。都没写的，小钱算两笔；大钱碰巧同时同额的少见，还算一笔。
 */
function apart(a, b) {
  const [x, y] = [walletOf(a), walletOf(b)];
  if (x && y && x !== y) return true;
  if ([a, b].some((row) => SHARED_CARD.test(`${row.merchant} ${row.raw_text}`))) return false;
  if (a.source_app && a.source_app === b.source_app && (sameShop(a.merchant, b.merchant) === false
    || differs(a, b, CLOCK) || differs(a, b, LEFT) || (isDayOnly(a) && isDayOnly(b))
    || ((isUntold(a) || isUntold(b)) && gapMs(a.occurred_at, b.occurred_at) > AGAIN_MS))) return true;
  // 账单是谁导的，不说明是谁付的。
  if (a.member_id === b.member_id || a.source === 'import' || b.source === 'import') return false;
  if (walletOf(a, true) && walletOf(b, true)) return true;
  const oneCard = !!a.account_id && a.account_id === b.account_id && !a.guess && !b.guess;
  return a.amount_cents < NOT_SMALL && !oneCard && !(x && y);
}

/** 通知原文里写着这个数（余额不算）。 */
const saysAmount = (row, cents) => ((row.raw_text || '').replace(/(?:余额|额度|结余|结存)\D{0,8}[\d,.]+/g, ' ').match(/\d+(?:,\d{3})*(?:\.\d{1,2})?/g) || [])
  .some((n) => Math.round(Number(n.replaceAll(',', '')) * 100) === cents);
/** 抓到的时候是这个数，后来人改了：AA 只算自己那份、拆成了两笔。原文里只剩这个数，没有现在这个。 */
const wasAmount = (row, cents) => saysAmount(row, cents) && !saysAmount(row, row.amount_cents);

/** 微信付一次弹的两条，单独的那条没写数目，折叠的那条写了。 */
const isPair = (a, b) => a.source_app === b.source_app && a.member_id === b.member_id && isUntold(a) !== isUntold(b)
  && gapMs(a.occurred_at, b.occurred_at) <= AGAIN_MS;

/** 银行 App、短信写的余额一样：付过钱余额一定变，隔了二十分钟才到也是同一笔。是 0 的不算：用多少转多少的卡，付几次都是 0。 */
const sameLeft = (a, b) => a.source_app !== b.source_app && a.amount_cents === b.amount_cents && Number(writes(a, LEFT)) > 0
  && writes(a, LEFT) === writes(b, LEFT) && gapMs(a.occurred_at, b.occurred_at) <= SOON_MS;

/** 没写数目的 t 已经算在 root 那笔 16 块上了，不能再替 25 块的 cols 牵线。 */
const isTaken = (t, root, cols) => isUntold(t) && !isUntold(cols) && !isUntold(root) && root.amount_cents !== cols.amount_cents;

/** 同向（或者转账的这一边）、同额，时间在前后 3 分钟里的候选。字符串粗筛走 idx_tx_dedupe，真正的判定在 JS 里按毫秒做。 */
function aroundMoment(db, cols, where) {
  const at = Date.parse(cols.occurred_at);
  if (Number.isNaN(at)) return [];
  return db.all(
    `${ROW} FROM transactions t WHERE ${where} AND t.occurred_at >= ? AND t.occurred_at <= ?`,
    cols.amount_cents,
    new Date(at - MOMENT_MS - OFFSET_SLACK_MS).toISOString(), new Date(at + MOMENT_MS + OFFSET_SLACK_MS).toISOString(),
  );
}

/**
 * 抓来的这一条（cols：校验过的列），同向、同额、前后 3 分钟里已经有一条了，又不是各付各的（apart）：回那一笔的正主。
 * 已经合成一笔的只和一条比时间：抓来的正主就是它自己，正主没有准确时间的看最早抓到的那条 —— 不然隔两分钟一条接一条，会越认越远。
 * 有两样比时间更准，先认它们：微信的一对（isPair）—— 短信先到，手机断了几分钟网，它俩后来才到，一条认了五分钟前的短信，
 * 另一条也跟着；银行 App 和短信写的余额一样（sameLeft）。
 * 有好几笔都像的：先给还没听这个应用说过的，再给数目对得上的（没写数目的往后排：给错了，那笔就再没人问了），再给同一个人的，再给最早的。
 * 抓来的收支后来改成了转账、改了数目的（AA），时间还是准的，照样算。没写数目的（isUntold），和谁同一刻就是谁。
 * 登记的、导进来的只写了日子，没有「同一刻」，归 findTwin。
 * 只和手记的那条同一刻的，账户也得对得上：前后脚用两张卡各付了一半。
 * @param {{guessed?: string | null, apartFrom?: string[]}} opts apartFrom = 手机说「这是另一条通知」的那几条（clientId）：
 *   同一台手机上，同一个应用一笔钱只弹一次，又弹一条就是又付了一次 —— 给两个人买票，两分钟里各付 2 块
 * @returns {object | null} `fix` 见 fixOf
 */
function findEcho(db, cols, { guessed = null, apartFrom = [] } = {}) {
  if (!SIDE[cols.type]) return null;
  // 自动记的不看：它写的是早上 9 点，不是真的那一刻，由 recurring.js 让位。
  const known = `${SAID} AND t.source <> 'recurring'`;
  const rows = [
    ...aroundMoment(db, cols, `${known} AND t.type = '${cols.type}' AND t.amount_cents = ?`),
    ...aroundMoment(db, cols, `${known} AND t.source <> 'manual' AND t.type = 'transfer' AND ${sideAmount(cols.type)} = ?`),
    ...aroundMoment(db, cols, `${known} AND ${CAUGHT} AND t.type = '${cols.type}' AND t.amount_cents <> ?`)
      .filter((t) => isUntold(t) || isUntold(cols) || wasAmount(t, cols.amount_cents)),
  ].filter((t) => isCaught(t) || !isDayOnly(t));
  const rank = (row) => (row.source === 'manual' ? 2 : row.status === 'duplicate' ? 1 : 0);
  const payments = new Map();
  for (const row of rows.sort((a, b) => rank(a) - rank(b) || Date.parse(a.occurred_at) - Date.parse(b.occurred_at))) {
    const root = rootOf(db, row);
    if (!root || root.id === cols.id || isTaken(row, root, cols)) continue; // 自己不算：补上了数目的那条，会拿自己再来对一遍
    if (!payments.has(root.id)) payments.set(root.id, { root, at: row.occurred_at, said: [] });
    payments.get(root.id).said.push(row);
  }
  const me = { ...cols, guess: guessed };
  const mine = (row) => row.member_id === cols.member_id;
  const heard = (p) => !!cols.source_app && p.said.some((row) => row.source_app === cols.source_app && mine(row));
  const sure = (p) => p.said.some((row) => isPair(row, cols) || (sameLeft(row, cols) && !heard(p)));
  const same = [...payments.values()].filter((p) => (sure(p) || gapMs(p.at, cols.occurred_at) <= MOMENT_MS)
    && !p.said.some((row) => apart(row, me) || apartFrom.includes(row.client_id))
    && p.said.some((row) => row.source !== 'manual' || settle(db, me, row)));
  const vague = (p) => isUntold(p.root) && !isUntold(cols);
  const later = (p) => (heard(p) ? 4 : 0) + (vague(p) ? 2 : 0) + (p.said.some(mine) ? 0 : 1);
  const root = best(same, (p) => (sure(p) ? 0 : Date.parse(p.at) + later(p) * DAY_MS))?.root;
  if (!root) return null;
  // 时间近的这笔是另一家店，早几分钟的那笔才是同一家：连着在两家店付了一样的钱，短信都晚到了。归 findRetold。
  if (clash(root.merchant, cols.merchant) && sameShop(findRetold(db, cols, { guessed })?.merchant, cols.merchant) === true) return null;
  return { ...root, fix: fixBy(db, root, me) };
}

/** 抓到的 row 并到 root 那笔上，root 的账户要怎么改，回法同 fixOf。两条都是抓来的、又都是猜的，先到的那条不动。 */
function fixBy(db, root, row) {
  if (root.type !== row.type || root.off_balance || root.currency !== row.currency) return null;
  if (row.guess && root.guess && root.source !== 'manual') return null;
  return fixOf(root, 'account_id', settle(db, row, { ...root, guess: root.guess || onlyWallet(db, root), unlisted: echoesOf(db, root).some(isUnlisted) }));
}
/** 上面这一条的另一种问法：root 只有 id，row 是 findEcho 给的那条。 */
const fixById = (db, id, row) => fixBy(db, db.get(`${ROW} FROM transactions t WHERE t.id = ?`, id), row);

/**
 * 同一刻抓来的两条，先到的 root、后到的 cols 各知道一点，不能谁先到就听谁的。回 root 该跟着改的几项（PATCH 的写法），不用改回 null。
 * 人改过的听人的，由调用方先问（点「正确」不算：那只是说数目对）：
 *   · 一条说是自己的钱挪地方（「花呗还款」「零钱充值」）、或者钱包说是转账，另一条只说扣了款：是挪地方，等人确认，不能当成又花了一笔；
 *   · 银行只写了「转账支出」，钱包说得清是付款：是付款；
 *   · 先到的没认出是哪家店，后到的认出来了：照后到的。它有把握的，就不用人再确认一次；
 *   · 先到的没说多少，后到的说了：数目照后到的。
 */
function tellsMore(root, cols) {
  if (!isCaught(root) || root.type !== cols.type) return null;
  const amount = isUntold(root) && !isUntold(cols) ? { amountCents: cols.amount_cents } : null;
  const moved = (row) => isFlagged(row) && (movesOf(row).length > 0 || !!walletOf(row, true));
  if (!isFlagged(root) && moved(cols)) return { ...amount, status: 'pending', note: TRANSFER_NOTE, categoryId: null };
  if (isFlagged(cols) || moved(root)) return amount;
  const knows = shopOf({ merchant: cols.merchant }) && !shopOf({ merchant: root.merchant });
  const surer = root.status === 'pending' && cols.status === 'confirmed';
  if (!isFlagged(root) && !surer) {
    const shop = knows ? { merchant: cols.merchant, ...(root.status === 'pending' ? { categoryId: cols.category_id } : {}) } : null;
    return amount || shop ? { ...amount, ...shop } : null;
  }
  return {
    ...amount, status: cols.status, note: isFlagged(root) ? '' : root.note, merchant: knows ? cols.merchant : root.merchant,
    categoryId: cols.category_id, fundId: cols.fund_id,
  };
}

/**
 * 抓来的这一条（cols：校验过的列）早就记着了没有。除了同一刻的转账，都是只认一次的：
 *   · 转账的一边：周期账单自动记的前后 5 天，借还、理财那边顺带记的前后 2 天，自己手记的当天。
 *     扣款当场就推，入账可能晚一两天：等入账的，都放宽到 2 天，把通知改成转账的那种也等；
 *   · 登记物品、会员、人情时顺带记的：前后 2 天；
 *   · 付完款自己手记的：手机连不上家里，通知晚上才传上来；
 *   · 账单先导进来了，又只写了日子没写几点：当天，是同一家、有一边没写、或者数目够特别；
 *   · `run`：手记的那笔顶着某条周期账单的这一期，这条说的也是这一期（modules/recurring.js 认的），日子差几天也行。
 * @returns {object | null} `fix` 见 fixOf
 */
function findTwin(db, cols, { guessed = null, run = null } = {}) {
  const side = SIDE[cols.type];
  if (!side || Number.isNaN(Date.parse(cols.occurred_at))) return null;
  const paid = { ...cols, guess: guessed };
  const day = dayOf(cols.occurred_at);
  const rows = db.all(
    `${ROW}, ${OWNED} AS owned, ${IN_RUN} AS in_run, ${BOOKED} AS booked,`
      + " EXISTS(SELECT 1 FROM transactions d WHERE d.type = ? AND d.amount_cents = ? AND d.duplicate_of_id IN (t.id, t.duplicate_of_id) AND d.status = 'duplicate'"
      + "   AND d.source IN ('notification', 'share') AND d.deleted_at IS NULL) AS heard"
      + ` FROM transactions t WHERE ${LIVE} AND t.occurred_at >= ? AND t.occurred_at < ? AND ((t.type = ? AND t.amount_cents = ? AND t.currency = ?)`
      + ` OR (t.type = 'transfer' AND ${sideAmount(cols.type)} = ? AND ${side === 'account_id' ? 't.currency' : 'COALESCE(t.to_currency, t.currency)'} = ?))`,
    cols.type, cols.amount_cents, addDays(day, -AUTO_DAYS), addDays(day, AUTO_DAYS + 1),
    cols.type, cols.amount_cents, cols.currency, cols.amount_cents, cols.currency,
  ).map((t) => {
    const col = t.type === 'transfer' ? side : 'account_id';
    const seat = settle(db, paid, { account_id: t[col], guess: t.guess === col });
    return { t, col, seat, same: !!cols.account_id && t[col] === cols.account_id };
  });
  const fits = ({ t, col, seat, same }) => {
    if (t.type !== 'transfer') {
      const undated = t.source === 'import' && isDayOnly(t);
      if (t.heard || !seat || (t.source !== 'manual' && !undated)) return false;
      if (t.id === run) return true;
      if (t.owned) return nearDay(t, cols);
      return undated
        ? sameCalendarDay(t, cols) && (sameShop(t.merchant, cols.merchant) !== false || isTelling(t.amount_cents))
        : typedAfter(t, cols);
    }
    if (same && gapMs(t.occurred_at, cols.occurred_at) <= MOMENT_MS) return true;
    if (t.heard || !cols.account_id) return false;
    if (t.source === 'recurring') return same;
    const credit = cols.type === 'income';
    const here = t.source === 'manual' ? !!seat && seat.to !== t[OTHER[col]] : same && credit;
    return here && nearDay(t, cols, t.booked || credit ? NOTED_DAYS : 0);
  };
  const hit = best(rows.filter(fits), ({ t, same }) => gapMs(t.occurred_at, cols.occurred_at) + (same ? 0 : AUTO_DAYS * DAY_MS));
  return hit && { ...hit.t, fix: fixOf(hit.t, hit.col, hit.seat) };
}

/** 钱包应用自己推的。一次付款只会有一个钱包说。 */
const BY_WALLET = /AlipayGphone|tencent\.mm|unionpay|支付宝|微信|云闪付/i;
/**
 * 付完款，有一家说得慢：微信当场就推，银行的短信过几分钟才到。a、b 是不是这样的两条（数目一样，各是各的应用，不是 apart）。
 * 后到的那条得没写几点 —— 没写的存的是到手机的那一刻，只会比付款晚；写着 12:12 的，就不会是 12:05 已经推过的那笔。
 * 十分钟以内就认。再晚的（半小时以内），得有个凭据：同一家店、银行写着走的就是这个钱包、或者不是小钱。
 * 有一条没写数目的，对不上数，也得写着是这个钱包。
 */
function isLate(a, b) {
  const gap = gapMs(a.occurred_at, b.occurred_at);
  const last = Date.parse(a.occurred_at) > Date.parse(b.occurred_at) ? a : b;
  if (gap > SOON_MS || isDayOnly(last) || writes(last, CLOCK) || [a, b].every((row) => BY_WALLET.test(row.source_app || ''))) return false;
  const oneWallet = !!walletOf(a) && walletOf(a) === walletOf(b);
  if (isUntold(a) || isUntold(b)) return gap <= LATE_MS && oneWallet;
  const shop = sameShop(a.merchant, b.merchant);
  if (shop === false) return isTelling(a.amount_cents);
  return gap <= LATE_MS || shop || oneWallet || a.amount_cents >= NOT_SMALL;
}

/**
 * 同一笔钱，几个应用不在同一刻说。数目一样、每个应用各说一次、又不是各付各的（apart），就是一笔，钱算在银行说的那张卡上：
 *   · 银行的短信、App 过了几分钟才推（isLate）；
 *   · 退款：钱包当场说退了，过几天到了银行卡，银行又说一遍；
 *   · 银行短信只写了日子，第二天才收到；付款当天（或者刚过零点几分钟），钱包早就推过了。名字对不上的，数目够特别才算。
 * 同一个应用再说一遍的，是另一笔。
 * 几笔都像的：先给写了数目的，再给同一家店的，再给十分钟以内的，只写日子的先给同一天的，再给最早的 —— 短信是按先后来的，给了最近的，最早那笔就等不到它那条了。
 * @param {{guessed?: string | null, joining?: object | null}} opts joining = 同一刻的那一笔还没有数目，要跟着一起并过去：它那个应用也不能说过，
 *   和它也不能是各付各的
 * @returns {object | null} `fix` 见 fixOf
 */
function findRetold(db, cols, { guessed = null, joining = null } = {}) {
  if (!SIDE[cols.type] || !cols.source_app) return null;
  const me = { ...cols, guess: guessed };
  const day = dayOf(cols.occurred_at);
  const isRefund = (row) => row.type === 'income' && REFUND.test(row.raw_text || '');
  const sameDay = (row) => (isDayOnly(row) || isDayOnly(cols)) && sameCalendarDay(row, cols)
    && (sameShop(row.merchant, cols.merchant) !== false || isTelling(cols.amount_cents));
  const told = (row) => !isUntold(row) && !isUntold(cols) && row.amount_cents === cols.amount_cents;
  const rank = (row) => (isUntold(row) && !isUntold(cols) ? 8 : 0) + (sameShop(row.merchant, cols.merchant) === true ? 0 : 4)
    + (gapMs(row.occurred_at, cols.occurred_at) <= LATE_MS ? 0 : 2)
    + ((isDayOnly(row) || isDayOnly(cols)) && dayOf(row.occurred_at) !== day ? 1 : 0);
  const hit = best(
    db.all(
      `${ROW} FROM transactions t WHERE ${SAID} AND ${CAUGHT} AND t.type = ? AND (t.amount_cents IN (?, 0) OR ? = 0) AND t.currency = ? AND t.occurred_at >= ? AND t.occurred_at < ?`,
      cols.type, cols.amount_cents, cols.amount_cents, cols.currency, addDays(day, -REFUND_DAYS), addDays(day, REFUND_DAYS + 1),
    ).filter((t) => (told(t) && ((isRefund(t) && isRefund(cols)) || sameDay(t))) || isLate(t, cols)).map((t) => {
      const root = rootOf(db, t);
      if (!root || root.id === cols.id || isTaken(t, root, cols)) return { t };
      const col = root.type === 'transfer' ? SIDE[cols.type] : 'account_id';
      const echoes = echoesOf(db, root, col);
      const heard = root.type === 'transfer' ? echoes : [root, ...echoes];
      const isNew = (row) => row.source_app !== cols.source_app && !apart(row, me)
        && (!joining || (row.source_app !== joining.source_app && !apart(row, joining)));
      return { t, root, fits: heard.every(isNew) && !!settleAny(db, root, me, echoes, col) };
    }).filter(({ fits }) => fits),
    ({ t }) => rank(t) * 3 * REFUND_DAYS * DAY_MS + Date.parse(t.occurred_at),
  );
  return hit && { ...hit.root, fix: fixBy(db, hit.root, me) };
}

/** 导进来的这一行（cols），就是微信当时只说付了、没说多少的那条：同一个钱包、同一刻。账单说得最全，让位的是那一条。 */
const findUntold = (db, cols) => (cols.source !== 'import' || isDayOnly(cols) ? null : best(
  aroundMoment(db, cols, `${LIVE} AND ${CAUGHT} AND t.type = '${cols.type}' AND t.amount_cents = 0 AND t.amount_cents <> ?`)
    .filter((t) => gapMs(t.occurred_at, cols.occurred_at) <= MOMENT_MS && walletOf(t, true) === walletOf(cols, true)),
  (t) => gapMs(t.occurred_at, cols.occurred_at),
));

/**
 * 自己的钱从一个账户到了另一个账户，两边各推一条：同样的钱，一条支出、一条收入，同一刻、有一条说了是转账；
 * 提现、还信用卡，另一头入账要等几个小时、一两天的，得两条都这么说、说的是同一种，走的又不是两个钱包。
 * @returns {object | null} 先来的那条，`fix` 把它改成转账
 */
function findOtherSide(db, cols, { guessed = null } = {}) {
  if (!SIDE[cols.type] || !cols.account_id) return null;
  const type = cols.type === 'expense' ? 'income' : 'expense';
  const day = dayOf(cols.occurred_at);
  const late = (t) => isFlagged(t) && isFlagged(cols) && movesOf(t).some((re) => movesOf(cols).includes(re))
    && gapDays(t.occurred_at, cols.occurred_at) <= NOTED_DAYS && !(walletOf(t) && walletOf(cols) && walletOf(t) !== walletOf(cols));
  const other = best(
    db.all(
      `${ROW} FROM transactions t WHERE ${LIVE} AND ${CAUGHT} AND t.type = ? AND t.amount_cents = ? AND t.currency = ? AND t.occurred_at >= ? AND t.occurred_at < ?`,
      type, cols.amount_cents, cols.currency, addDays(day, -NOTED_DAYS), addDays(day, NOTED_DAYS + 1),
    ).filter((t) => t.account_id && t.account_id !== cols.account_id && isLoose(db, t.id)
      && (((isFlagged(t) || isFlagged(cols)) && gapMs(t.occurred_at, cols.occurred_at) <= MOMENT_MS) || late(t))),
    (t) => gapMs(t.occurred_at, cols.occurred_at),
  );
  if (!other) return null;
  const [from, to] = type === 'expense' ? [other.account_id, cols.account_id] : [cols.account_id, other.account_id];
  return {
    ...other,
    fix: {
      patch: { ...asTransfer(from, to), status: 'confirmed' },
      guess: other.guess ? SIDE[type] : guessed && SIDE[cols.type],
    },
  };
}

/** 账上已经有的一笔转账 row，两边的账户和要记的这笔都对得上；哪一边是猜的，就不拿来比。 */
const samePair = (row, cols, guessed) => ['account_id', 'to_account_id']
  .every((side) => row[side] && (row[side] === cols[side] || side === guessed || side === row.guess));
/** 认下现成的一笔转账：猜的那一边听它的。 */
const wholeSeat = (row, guessed) => ({ ...row, side: guessed, to: row[guessed], sure: row.guess !== guessed });

/** 把一笔收支改成账户之间的转账要改的几项（PATCH 的写法）：不算花钱也不算进账，类别、板块就没有了。 */
const asTransfer = (accountId, toAccountId) => ({
  type: 'transfer', accountId, toAccountId, categoryId: null, fundId: null, toFundId: null,
});

/**
 * 手记的这一笔（cols）付款时已经抓到过、或者账单里导进来过：回那几条，由调用方让它们让位。转账是已经对成一笔的那条，
 * 或者两边各一条；其余最多一条。已经算在物品、会员头上的不动。
 * @param {{guessed?: string | null, was?: 'expense' | 'income' | null, run?: string | null}} opts
 *   was = 这笔转账是拿抓来的一条支出（收入）改的，那一边就是它自己，只找另一边；run = 同一期周期账单的那笔，见 findTwin
 * @returns {object[]} `side` / `to` / `sure` = 手记的这笔，哪一边的账户该是哪个、说准了没有
 */
function findCaught(db, cols, { guessed = null, was = null, run = null } = {}) {
  const day = dayOf(cols.occurred_at);
  const find = (type, side, amount) => {
    const noted = { account_id: cols[side], guess: guessed === side };
    const hit = best(
      db.all(
        `${ROW}, ${IN_RUN} AS in_run FROM transactions t WHERE ${SAID} AND t.source IN ('notification', 'share', 'import') AND t.type = ? AND t.amount_cents = ?`
          + ' AND t.currency = ? AND (t.occurred_at >= ? AND t.occurred_at < ? OR t.id = ?)',
        type, amount, side === 'to_account_id' && cols.to_currency ? cols.to_currency : cols.currency, day, addDays(day, 1), run,
      ).map((t) => said(db, t, noted))
        .filter(({ t, root, seat }) => seat && (cols.type !== 'transfer' || (t.account_id && seat.to !== cols[OTHER[side]]))
          && (t.id === run || typedAfter(cols, t)) && root?.type === type && root.source !== 'manual' && root.source !== 'recurring' && isFree(db, root.id)),
      ({ t }) => gapMs(t.occurred_at, cols.occurred_at) + (t.account_id === cols[side] ? 0 : DAY_MS),
    );
    return hit && { ...hit.root, side, ...hit.seat };
  };
  if (cols.type !== 'transfer') return [find(cols.type, 'account_id', cols.amount_cents)].filter(Boolean);
  if (!cols.account_id) return [];
  const whole = !was && best(
    db.all(
      `${ROW} FROM transactions t WHERE ${LIVE} AND t.source IN ('notification', 'share', 'import') AND t.type = 'transfer'`
        + ' AND t.amount_cents = ? AND t.currency = ? AND t.occurred_at >= ? AND t.occurred_at < ?',
      cols.amount_cents, cols.currency, day, addDays(day, 1),
    ).filter((t) => samePair(t, cols, guessed) && typedAfter(cols, t) && isFree(db, t.id)),
    (t) => gapMs(t.occurred_at, cols.occurred_at),
  );
  if (whole) return [wholeSeat(whole, guessed)];
  return [
    was !== 'expense' && find('expense', 'account_id', cols.amount_cents),
    was !== 'income' && find('income', 'to_account_id', cols.to_amount_cents ?? cols.amount_cents),
  ].filter(Boolean);
}

/**
 * 手记的 typed，和登记时顺带记的、自动转的 noted，是不是同一笔（金额、账户比过了）。哪边先来，都是这几条：
 *   · 名字对得上，或者说的都是还贷：前后 `days` 天；
 *   · 对不上的：登记写的是东西、是人，和手记的本来就比不出。当天的，不是小钱就算；差一两天的，得手记的什么都没写、
 *     或者数目够特别。小钱要当天、同一个人记的、归在同一类；
 *   · 账户之间自动转的，背后没有登记过什么：当天，数目够特别。
 */
function sameNoted(db, typed, noted, days) {
  const gap = gapDays(typed.occurred_at, noted.occurred_at);
  const name = typed.merchant || typed.note;
  if (gap > days) return false;
  if (sameName(name, noted.merchant) || (LOAN.test(name) && LOAN.test(noted.merchant))) return true;
  if (repays(db, noted, { ...typed, account_id: noted.account_id })) return true;
  if (gap > NOTED_DAYS) return false;
  const telling = isTelling(typed.amount_cents);
  if (noted.type === 'transfer' && !isBooked(db, noted)) return gap === 0 && telling;
  if (typed.amount_cents >= NOT_SMALL) return gap === 0 || telling || !shopOf(typed);
  return gap === 0 && typed.member_id === noted.member_id && !!typed.category_id && typed.category_id === noted.category_id;
}

/**
 * 手记的这一笔（cols）别处已经记过了：登记物品、会员、人情时「同时记一笔」的；借还、理财、自动转的，记的是转账，人又手记成了收支。
 * 那几笔后面都跟着东西，让不了位，所以反过来，手记的这条标成重复。只认一次，再记一条就真是另一笔。
 * @returns {object | null} `fix` 见 fixOf
 */
function findNoted(db, cols, { guessed = null } = {}) {
  const day = dayOf(cols.occurred_at);
  const side = SIDE[cols.type];
  const rows = db.all(
    `${ROW} FROM transactions t WHERE ${LIVE} AND t.occurred_at >= ? AND t.occurred_at < ?`
      + ' AND t.amount_cents = ? AND t.currency = ? AND t.to_currency IS NULL'
      + ` AND (${side ? `(t.type = '${cols.type}' AND ${OWNED}) OR (t.type = 'transfer' AND (t.source <> 'manual' OR ${BOOKED}))` : `t.type = 'transfer' AND ${BOOKED}`})`
      + " AND NOT EXISTS(SELECT 1 FROM transactions d WHERE d.duplicate_of_id IN (t.id, t.duplicate_of_id) AND d.id <> t.id AND d.source = 'manual' AND d.deleted_at IS NULL)",
    addDays(day, -AUTO_DAYS), addDays(day, AUTO_DAYS + 1), cols.amount_cents, cols.currency,
  );
  if (!side) {
    const hit = rows.find((t) => dayOf(t.occurred_at) === day && samePair(t, cols, guessed));
    return hit ? { ...hit, fix: hit.guess && hit.guess !== guessed ? fixOf(hit, hit.guess, { to: cols[hit.guess], sure: true }) : null } : null;
  }
  const noted = { account_id: cols.account_id, guess: guessed === 'account_id' };
  const hit = best(
    rows.map((t) => {
      const col = t.type === 'transfer' ? side : 'account_id';
      const echoes = echoesOf(db, t, col);
      return { t, col, echoes, seat: settleAny(db, t, noted, echoes, col) };
    }).filter(({ t, echoes, seat }) => {
      if (!seat) return false;
      // 付款时抓到过的（后来挂在了物品上，或者并进了登记的那笔），有准确时间，按那个认。
      const paid = (row) => row.type === cols.type && row.source !== 'manual' && row.source !== 'recurring';
      return [t, ...echoes].some((row) => paid(row) && typedAfter(cols, row))
        || (!paid(t) && sameNoted(db, cols, t, t.source === 'recurring' ? AUTO_DAYS : NOTED_DAYS));
    }),
    ({ t }) => gapDays(t.occurred_at, cols.occurred_at) * 2 + (t.type === cols.type ? 0 : 1),
  );
  return hit && { ...hit.t, fix: fixOf(hit.t, hit.col, hit.seat) };
}

/**
 * 这笔转账（move）还的就是周期账单自动扣的那一期（bill：那笔支出，或者规则本身）：还给借钱给我的人，同一个账户、一分不差，
 * 而且名字看得出是还贷的，或者写着同一个人。房租碰巧和还朋友的钱一样多，不算。
 */
const repays = (db, move, bill) =>
  move.type === 'transfer' && bill.type === 'expense' && !!bill.account_id && move.account_id === bill.account_id
  && move.amount_cents === bill.amount_cents && move.currency === bill.currency
  && (LOAN.test(`${bill.name ?? bill.merchant} ${bill.note}`) || sameShop(bill.name ?? bill.merchant, move.merchant) === true)
  && !!db.get("SELECT 1 AS ok FROM debts WHERE account_id = ? AND direction = 'borrow' AND deleted_at IS NULL", move.to_account_id);

/**
 * 「同时记一笔」要记的这笔（cols：校验过的列）是不是已经在账上了，而且还没被别的物品、会员、债务、持仓认走：
 *   · 抓来的、导进来的：差不过两天（见 nearDay）；自己手记的：见 sameNoted；
 *   · 转账先找现成的那笔转账（自己记过了，或者把「疑似转账」改过了），再找两边各自的通知：转出那边的支出、转入那边的收入。
 *     借还的内部账户上只有债务自己记的转账：同样的钱借两回就是两回；
 *   · 还贷的，最后看周期账单是不是已经按支出自动扣过了（repays）。
 * @param {{guessed?: string | null, days?: number}} opts days = 日子最多差几天
 * @returns {object[]} 认下的在前，一笔都没有就是空数组。`side` / `to` / `sure` = 要记的这笔，哪一边的账户该是哪个、说准了没有
 */
function findPaid(db, cols, { guessed = null, days = NOTED_DAYS } = {}) {
  if (!(cols.amount_cents > 0) || cols.to_currency) return [];
  const day = dayOf(cols.occurred_at);
  const inRange = "t.amount_cents = ? AND t.currency = ? AND t.source <> 'recurring' AND t.occurred_at >= ? AND t.occurred_at < ?";
  const range = [cols.amount_cents, cols.currency, addDays(day, -days), addDays(day, days + 1)];
  /** 几笔都像：先挑日子近的，再挑同一家的、同一个人的、同一个账户的。 */
  const score = (row, here) => gapDays(row.occurred_at, cols.occurred_at) * 8
    + (sameShop(row.merchant, cols.merchant) === true ? 0 : 4) + (row.member_id === cols.member_id ? 0 : 2) + (here ? 0 : 1);

  const find = (type, side) => {
    const noted = { account_id: cols[side], guess: guessed === side, needed: cols.type === 'transfer' };
    const near = (row) => (row.source === 'manual' ? sameNoted(db, row, cols, days) : nearDay(cols, row, days));
    // 认的是这条的正主：支付宝那条留着、招行那条标了重复，登记时选的是招行，也是那一笔。
    const hit = best(
      db.all(`${ROW} FROM transactions t WHERE ${SAID} AND t.type = ? AND ${inRange}`, type, ...range)
        .map((t) => said(db, t, noted))
        .filter(({ t, root, seat }) => seat && (cols.type !== 'transfer' || seat.to !== cols[OTHER[side]])
          && near(t) && root?.type === type && isFree(db, root.id)),
      ({ t }) => score(t, t.account_id === cols[side]),
    );
    return hit && { ...hit.root, side, ...hit.seat };
  };

  if (cols.type !== 'transfer') return [find(cols.type, 'account_id')].filter(Boolean);
  if (!cols.account_id) return [];
  const whole = best(
    db.all(
      `${ROW} FROM transactions t WHERE ${LIVE} AND t.type = 'transfer' AND ${inRange} AND NOT ${OWNED}`
        + " AND NOT EXISTS(SELECT 1 FROM accounts x WHERE x.kind = 'debt' AND x.id IN (t.account_id, t.to_account_id))",
      ...range,
    ).filter((row) => samePair(row, cols, guessed)),
    (row) => score(row, row.account_id === cols.account_id && row.to_account_id === cols.to_account_id),
  );
  if (whole) return [wholeSeat(whole, guessed)];
  const seen = [find('expense', 'account_id'), find('income', 'to_account_id')].filter(Boolean);
  if (seen.length > 0) return seen;
  const auto = best(
    db.all(
      `${ROW} FROM transactions t WHERE ${LIVE} AND t.type = 'expense' AND t.source = 'recurring' AND t.amount_cents = ?`
        + ' AND t.occurred_at >= ? AND t.occurred_at < ?',
      cols.amount_cents, addDays(day, -AUTO_DAYS), addDays(day, AUTO_DAYS + 1),
    ).filter((row) => repays(db, guessed === 'account_id' ? { ...cols, account_id: row.account_id } : cols, row)),
    (row) => score(row, true),
  );
  return auto ? [{ ...auto, side: 'account_id', to: auto.account_id, sure: true }] : [];
}

/** 账单的一行，写成 settle 要的样子。 */
const onBill = (row) => ({
  source: 'import', account_id: row.accountId, guess: row.accountGuessed, merchant: row.merchant, source_app: row.sourceApp,
});

/**
 * 账单里的每一行对应库里已经有的哪一笔。一笔只配一行：同一天同一家真有两笔同样的钱，库里有一笔就只算掉一行。
 * 从最像的开始认，认完一档再认下一档（账单多半新的在前，不这样早上那笔会被晚上那行抢走）。手记的，账户都得对得上：
 *   1. 前后 3 分钟：说的是同一刻，商户名写法不同也是它；
 *   2. 同一天，是同一家，或者有一边没写；
 *   3. 手记的，写的是招牌、账单里是公司全名：和通知一个规矩（typedAfter）；
 *   4. 同一天，库里那笔的名字不是商户名：登记物品、会员时顺带记的（写的是「新手机」），或者是这个账户上的一笔转账；
 *   5. 前后 3 分钟抓到的，后来人把数目改了（AA 只算自己那份），原文里写的还是账单上这个数。
 * @param {{type, amountCents, occurredAt, timed, clientId, merchant, accountId, accountGuessed, sourceApp}[]} rows
 * @param {Iterable<string>} taken 已经有主的流水（这份账单以前导过的那几行）
 * @returns {Map<object, string>} 行 → 流水 id（正主的）
 */
function matchBill(db, rows, taken = []) {
  const byId = (id) => db.get('SELECT * FROM transactions WHERE id = ? AND deleted_at IS NULL', id);
  const used = new Set([...taken].map((id) => rootOf(db, byId(id))?.id ?? id));
  const out = new Map();
  const candidates = new Map(rows.map((row) => {
    const day = dayOf(row.occurredAt);
    return [row, db.all(
      `${ROW}, ${OWNED} AS attached FROM transactions t WHERE t.deleted_at IS NULL AND t.type IN (?, 'transfer') AND t.amount_cents = ?`
        + ' AND t.occurred_at >= ? AND t.occurred_at < ? AND (t.client_id IS NULL OR t.client_id <> ?)'
        // 周期账单记的待确认只是占位，导进来正好顶掉它（modules/recurring.js），不算重复。
        + " AND NOT (t.source = 'recurring' AND t.status = 'pending') ORDER BY t.occurred_at, t.id",
      row.type, row.amountCents, addDays(day, -1), addDays(day, 2), row.clientId,
    ).map((tx) => ({ ...tx, root: rootOf(db, tx)?.id })).filter((tx) => tx.root)];
  }));

  const sameDay = (row, tx) => sameCalendarDay({ occurred_at: row.occurredAt, source: 'import' }, tx, !row.timed, isDayOnly(tx));
  const here = (row, tx, col) => !!settle(db, onBill(row), { account_id: tx[col], guess: tx.guess === col });
  const alike = (row, tx) => tx.type === row.type && (tx.source !== 'manual' || here(row, tx, 'account_id'));
  const tiers = [
    (row, tx) => alike(row, tx) && row.timed && gapMs(tx.occurred_at, row.occurredAt) <= MOMENT_MS,
    (row, tx) => alike(row, tx) && sameDay(row, tx) && sameShop(row.merchant, tx.merchant) !== false,
    (row, tx) => alike(row, tx) && tx.source === 'manual' && !tx.attached && typedAfter(tx, {
      occurred_at: row.occurredAt, amount_cents: row.amountCents, merchant: row.merchant, category_id: row.categoryId, member_id: tx.member_id,
    }),
    (row, tx) => sameDay(row, tx) && (tx.type === row.type
      ? !!tx.attached && here(row, tx, 'account_id')
      : !!row.accountId && here(row, tx, SIDE[row.type])),
  ];
  const assign = (row, found) => {
    const hit = best(found.filter((tx) => !used.has(tx.root)), (tx) => gapMs(tx.occurred_at, row.occurredAt));
    if (!hit) return;
    used.add(hit.root);
    out.set(row, hit.root);
  };
  for (const fits of tiers) {
    for (const row of rows) if (!out.has(row)) assign(row, candidates.get(row).filter((tx) => fits(row, tx)));
  }
  for (const row of rows) {
    if (out.has(row) || !row.timed) continue;
    const cols = { occurred_at: row.occurredAt, amount_cents: row.amountCents };
    assign(row, aroundMoment(db, cols, `t.deleted_at IS NULL AND ${CAUGHT} AND t.type = '${row.type}' AND t.amount_cents <> ?`)
      .filter((tx) => gapMs(tx.occurred_at, row.occurredAt) <= MOMENT_MS && wasAmount(tx, row.amountCents))
      .map((tx) => ({ ...tx, root: rootOf(db, tx)?.id })).filter((tx) => tx.root));
  }
  return out;
}

/**
 * 账单的这一行（row，写法同 matchBill）库里已经有了、不再导，但它写着钱是从哪张卡走的：那笔的账户没写、是猜的、或者写的是绑卡的钱包，
 * 就该改成账单上的这个。@returns {string | null} 该改成哪个账户，不用改回 null
 */
function accountByBill(db, row, id) {
  const tx = db.get(`${ROW} FROM transactions t WHERE t.id = ?`, id);
  if (!row.accountId || row.accountGuessed || tx?.type !== row.type) return null;
  const seat = settle(db, onBill(row), tx);
  return seat && fixOf(tx, 'account_id', seat) ? seat.to : null;
}

/** 抓来的这一笔（cols）只说得准走的是哪个钱包（viaWallet）：回列名，不是回 null。 */
const onlyWallet = (db, cols) => (viaWallet(kindOf(db, cols.account_id), cols) ? 'account_id' : null);

/** 请求里说了账户是猜的（`accountGuessed: true`，在流水上就是 `side` 那一边；转入那边单说 `toAccountGuessed`）：回列名，没说回 null。 */
function guessedSide(raw, side = 'account_id') {
  const said = (name) => !v.isMissing(raw?.[name]) && v.bool(raw[name], name);
  if (said('accountGuessed')) return side;
  return said('toAccountGuessed') ? 'to_account_id' : null;
}

module.exports = {
  DAY_ONLY_RE, findEcho, tellsMore, findTwin, findRetold, findOtherSide, findUntold, findCaught, findNoted, findPaid, matchBill, accountByBill, repays,
  isFree, isLoose, isFlagged, isUntold, rootOf, asTransfer, guessedSide, onlyWallet, fixById,
};
