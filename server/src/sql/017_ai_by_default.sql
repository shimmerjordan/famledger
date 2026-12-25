-- 自动记账拿不准花在了什么上的，改由 AI 来判断（modules/ai.js 的 classifyPayment）。以前这一项默认关着，改过一次自动记账的别的设置，
-- 「关」就跟着整份存了下来 —— 多半不是谁特意选的。存着「关」的换成现在的默认：自动，说得准的直接入账。
-- 特意选过「手动」「自动」的不动。不想用的，在「自动记账 → 高级设置」里关掉。没有 AI 渠道的，和以前一样靠本机认。
UPDATE meta
   SET value = json_set(value, '$.capture.aiTrigger', 'auto', '$.capture.aiAutoConfirm', json('true'))
 WHERE key = 'settings' AND json_valid(value) AND json_extract(value, '$.capture.aiTrigger') = 'off';
