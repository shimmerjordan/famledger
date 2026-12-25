-- 余额是哪一刻校准的。校准填的是「现在实际有多少」：那一刻以前的账，钱早就动过了，都已经算在这个数里 ——
-- 之后补记旧账、晚到的通知、删掉一笔记重的，都不该再动余额（modules/transactions.js 的 holdBalance）。
-- 空着 = 没校准过，余额还是期初 + 流水，和以前一样。
ALTER TABLE accounts ADD COLUMN calibrated_at TEXT;
-- 板块按币种分开校准：{"CNY": "2026-12-24T07:00:00.000Z"}。
ALTER TABLE funds ADD COLUMN calibrated_at TEXT NOT NULL DEFAULT '{}';
