-- iPhone 上的付款通知，由快捷指令送到 POST /inbox/<令牌>（modules/inbox.js）。
-- 令牌 = HMAC(服务器密钥, 成员 + nonce)，库里拼不出来；换地址就是换 nonce。
-- seen = 这两天看过的付款通知，认「同一条又来了一遍」用（app/lib/capture/sightings.dart），原文只存哈希。
CREATE TABLE inboxes(
  member_id TEXT PRIMARY KEY REFERENCES members(id),
  nonce TEXT NOT NULL,
  seen TEXT NOT NULL DEFAULT '[]',
  used_at TEXT
);
-- 每人留最近几十条，给人看收没收到、记没记。id 也是流水的 client_id。
-- raw 是原文，处理完就清掉；decision 空着 = 还没处理完，服务重启了接着做。
CREATE TABLE inbox_items(
  id TEXT PRIMARY KEY,
  member_id TEXT NOT NULL REFERENCES members(id),
  received_at TEXT NOT NULL,
  app TEXT NOT NULL DEFAULT '',
  raw TEXT,
  decision TEXT,
  title TEXT NOT NULL DEFAULT '',
  transaction_id TEXT
);
CREATE INDEX idx_inbox_items ON inbox_items(member_id, received_at);
