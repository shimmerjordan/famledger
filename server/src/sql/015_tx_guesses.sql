-- 账户是猜的、没人说准的那些流水：表单按上次用的先填好、人没动过；通知里没写是哪张卡，App 按习惯填的。
-- 认账时不拿它当依据，另一边说准了就跟着改（lib/same_money.js 的 settle）。
-- side 是猜的哪一边：付款、收款、转出是 account_id，转入是 to_account_id。人改过账户、或者已经对准了，这一行就删掉。
CREATE TABLE tx_guesses(
  transaction_id TEXT PRIMARY KEY,
  side TEXT NOT NULL CHECK(side IN ('account_id', 'to_account_id'))
);
