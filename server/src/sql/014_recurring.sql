-- 周期账单：房贷、话费、工资、每月转存这类到日子就有的账，到期自动记一笔**真流水**（source = 'recurring'），
-- 不另设「计划 / 实际」两套数。口径见 modules/recurring.js。
--
-- recurring：anchor_on 是锚点，第 k 期 = 锚点往后 k 个周期，每次都从锚点重新算（1 月 31 日的账 2 月落在 28 日，3 月还是 31 日）；
-- next_on 是下一次到期日，end_on 之后不再记。amount_varies = 1 的到期记成待确认，金额先按上次的。match_key 是建规则时那笔
-- 流水的归一化商户名：以后把「招商银行」改名「房贷」，银行通知来了照样认得。
--
-- recurring_runs：哪一期已经有着落。matched = 1 是对上了家里已有的真流水（没有另记），0 是自动记的那笔。主键是规则 + 日子，
-- 所以用户删掉某一期也不会补回来。
--
-- recurring_ignored：「发现周期账单」里点过忽略的。key 和建议里的 key 是同一个写法（lib/recurring_detect.js）。

CREATE TABLE recurring(
  id TEXT PRIMARY KEY,
  name TEXT NOT NULL,
  match_key TEXT NOT NULL DEFAULT '',
  type TEXT NOT NULL CHECK(type IN ('expense', 'income', 'transfer')),
  amount_cents INTEGER NOT NULL,
  amount_varies INTEGER NOT NULL DEFAULT 0,
  currency TEXT NOT NULL DEFAULT 'CNY',
  account_id TEXT,
  to_account_id TEXT,
  fund_id TEXT,
  to_fund_id TEXT,
  category_id TEXT,
  member_id TEXT NOT NULL,
  note TEXT NOT NULL DEFAULT '',
  off_balance INTEGER NOT NULL DEFAULT 0,
  period TEXT NOT NULL CHECK(period IN ('week', 'month', 'quarter', 'year')),
  anchor_on TEXT NOT NULL,
  next_on TEXT NOT NULL,
  end_on TEXT,
  enabled INTEGER NOT NULL DEFAULT 1,
  created_at TEXT NOT NULL,
  updated_at TEXT NOT NULL,
  deleted_at TEXT,
  seq INTEGER NOT NULL
);
CREATE INDEX idx_recurring_seq ON recurring(seq);

CREATE TABLE recurring_runs(
  recurring_id TEXT NOT NULL,
  due_on TEXT NOT NULL,
  transaction_id TEXT,
  matched INTEGER NOT NULL DEFAULT 0,
  created_at TEXT NOT NULL,
  PRIMARY KEY(recurring_id, due_on)
);
CREATE INDEX idx_recurring_runs_tx ON recurring_runs(transaction_id);

CREATE TABLE recurring_ignored(
  key TEXT PRIMARY KEY,
  created_at TEXT NOT NULL
);
