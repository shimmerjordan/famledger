'use strict';

// iPhone 自动记账。系统不让 App 读别的应用的通知，iOS 27 的快捷指令却能在「收到通知时」跑起来：让它把那几段文字送到这里。
//
//   POST /inbox/<令牌>    快捷指令送来的一条。不用登录，认地址里的令牌；回一句话（纯文本），快捷指令想弹出来就弹
//   GET  /inbox          我的令牌、最近收到了什么
//   POST /inbox/rotate   换一个令牌，旧的当场作废
//
// · 是不是付款、多少钱、哪家店、花在了什么上（要不要问 AI），和安卓手机上是同一份代码（lib/capture.js）；
//   落库也是同一个口子：微信、银行、短信各送一条，照样只算一笔。
// · 令牌 = HMAC(服务器密钥, 成员 + nonce)：库里只有 nonce，备份泄露了也拼不出来；随时能再看一遍，不用抄下来。
//   它只能往里投，读不到账，也改不了、删不掉。
// · 原文处理完就清掉。记成了账的，流水上有；聊天、验证码这些不是付款的，只留下几点、哪个应用。
// · 先存下来再处理：问 AI 要几秒，这当口重启了，起来接着做。流水的 clientId 就是这一条的 id，做两遍也只有一笔。

const crypto = require('node:crypto');

const { HttpError, sendJson, readBody } = require('../lib/router');
const { rowToJson } = require('../lib/db');
const { memberJson } = require('../lib/auth');
const { handleNotice } = require('../lib/capture');
const { loadMerchantMemory, MAX_ITEMS } = require('../lib/merchant_memory');
const { RateLimiter } = require('../lib/ratelimit');
const { regexHits } = require('../lib/rules_match');
const { currentSettings } = require('./settings');

const MAX_BODY = 64 * 1024;
const MAX_CHARS = { app: 60, title: 200, body: 2000 };
/** 每人留最近这么多条；不是付款的另算，聊天多的人不至于把记了账的挤没了。 */
const KEEP = 30;
const KEEP_IGNORED = 5;
const PER_MIN = 60;
const BROKEN = '家账出错了';

/** 快捷指令里的字段名是人填的：说的是应用、标题的归位，剩下的（正文、副标题、随手写的）都当正文。 */
const SLOTS = [['app', /^(?:app|应用|来源)/i], ['title', /^(?:title|标题)/i]];

function say(res, status, text) {
  const body = Buffer.from(text, 'utf8');
  res.writeHead(status, { 'content-type': 'text/plain; charset=utf-8', 'content-length': body.length });
  res.end(body);
}

/** 请求体里的每一段文字，带着它的字段名。JSON、表单、纯文本都收。 */
async function partsOf(req) {
  const raw = await readBody(req, MAX_BODY);
  const type = String(req.headers['content-type'] || '');
  if (/form/i.test(type)) {
    try {
      const form = await new Response(raw, { headers: { 'content-type': type } }).formData();
      return await Promise.all([...form].map(async ([key, x]) => [key, typeof x === 'string' ? x : await x.text()]));
    } catch {
      // 不是正经的表单，当纯文本看
    }
  }
  const text = raw.toString('utf8');
  let json;
  try {
    json = JSON.parse(text);
  } catch {
    return [['', text]];
  }
  const walk = (x, key) => (x !== null && typeof x === 'object'
    ? Object.entries(x).flatMap(([k, y]) => walk(y, Array.isArray(x) ? key : k))
    : [[key, String(x ?? '')]]);
  return walk(json, '');
}

async function noticeOf(req, query) {
  const notice = { app: '', title: '', body: '' };
  for (const [key, value] of [['app', query.app ?? ''], ...await partsOf(req)]) {
    const text = value.trim();
    const slot = SLOTS.find(([, re]) => re.test(key.trim()))?.[0] ?? 'body';
    if (slot === 'body') notice.body = [notice.body, text].filter(Boolean).join('\n');
    else notice[slot] ||= text;
  }
  for (const [slot, max] of Object.entries(MAX_CHARS)) notice[slot] = notice[slot].slice(0, max);
  return notice;
}

module.exports = (ctx) => {
  const { db, secret, log } = ctx;
  const limiter = new RateLimiter(PER_MIN);

  const tokenOf = (memberId, nonce) => crypto.createHmac('sha256', secret)
    .update(`famledger/inbox/v1|${memberId}|${nonce}`).digest('base64url').slice(0, 32);

  const memberOf = (id) => {
    const row = db.get('SELECT * FROM members WHERE id = ? AND archived = 0 AND deleted_at IS NULL', id);
    return row && memberJson(row);
  };

  function ownerOf(token) {
    const given = Buffer.from(token);
    const box = db.all('SELECT member_id, nonce FROM inboxes').find((b) => {
      const mine = Buffer.from(tokenOf(b.member_id, b.nonce));
      return mine.length === given.length && crypto.timingSafeEqual(mine, given);
    });
    return box ? memberOf(box.member_id) : null;
  }

  /** 管线要的主数据：和手机同步下来的那份一样，归档的不给。 */
  function ledgerFor(member) {
    const live = (table, cols, extra = '') => db
      .all(`SELECT ${cols} FROM ${table} WHERE archived = 0 AND deleted_at IS NULL${extra} ORDER BY sort_order, created_at`)
      .map((row) => rowToJson(row, { json: ['match_hints'], bools: ['is_default'] }));
    const { capture } = currentSettings(db);
    const funds = live('funds', 'id, name, is_default');
    const accounts = live('accounts', 'id, name, kind, match_hints', " AND kind <> 'debt'");
    const using = (rows, id) => rows.find((r) => r.id === id)?.id;
    return {
      settings: {
        ...capture,
        defaultFundId: using(funds, capture.defaultFundId) ?? funds.find((f) => f.isDefault)?.id ?? funds[0]?.id ?? null,
        defaultAccountId: using(accounts, capture.defaultAccountId) ?? null,
      },
      categories: live('categories', 'id, name, kind'),
      funds,
      accounts,
      rules: db.all('SELECT * FROM rules WHERE enabled = 1 AND deleted_at IS NULL').map((r) => rowToJson(r, { bools: ['enabled'] })),
      memory: loadMerchantMemory(db, { memberId: member.id }).items.slice(0, MAX_ITEMS),
      models: ctx.ensureModel(),
    };
  }

  const seenBy = (memberId) => db.get('SELECT seen FROM inboxes WHERE member_id = ?', memberId)?.seen ?? '[]';
  const saveSeen = (memberId, json) => void db.run('UPDATE inboxes SET seen = ? WHERE member_id = ?', json, memberId);

  /** 认一条、记一条，回给快捷指令的那句话。 */
  async function take(item, member) {
    const reqCtx = { member, query: {} };
    let saved = null;
    let refused = null;
    let out = null;
    try {
      const input = { ...ledgerFor(member), memberId: member.id, notice: { ...JSON.parse(item.raw), id: item.id, at: Date.parse(item.received_at) } };
      out = JSON.parse(await handleNotice(JSON.stringify(input), {
        seen: () => seenBy(member.id),
        saveSeen: (json) => saveSeen(member.id, json),
        matches: (pattern, text) => regexHits(pattern, [text])[0],
        create(json) {
          try {
            saved = ctx.recordTransaction(JSON.parse(json), reqCtx).body;
            return JSON.stringify(saved);
          } catch (e) {
            const known = e instanceof HttpError;
            if (!known) log.error('inbox', `记账出错：${e.stack || e}`);
            refused = known ? e.message : BROKEN;
            return JSON.stringify({ error: { status: known ? e.status : 500, code: known ? e.code : 'internal', message: refused } });
          }
        },
        async classify(json) {
          const { categories, funds, ...payment } = JSON.parse(json);
          try {
            ctx.ai.takeToken(reqCtx);
            return JSON.stringify(await ctx.ai.classifyPayment(
              payment, { categories, funds }, { memberId: member.id, providerId: input.settings.aiProviderId },
            ));
          } catch {
            return ''; // 没有渠道、没答上来：照本地认的记
          }
        },
      }));
    } catch (e) {
      log.error('inbox', `处理通知出错：${e.stack || e}`);
      refused = BROKEN;
    }
    const { decision, title, reply } = verdict(out, refused);
    db.tx(() => {
      db.run(
        'UPDATE inbox_items SET raw = NULL, app = ?, decision = ?, title = ?, transaction_id = ? WHERE id = ?',
        out?.app ?? item.app, decision, title, (saved?.kept ?? saved?.transaction)?.id ?? null, item.id,
      );
      for (const [op, keep] of [['=', KEEP_IGNORED], ['<>', KEEP]]) {
        db.run(
          `DELETE FROM inbox_items WHERE id IN (SELECT id FROM inbox_items WHERE member_id = ? AND decision ${op} 'ignored'`
            + ' ORDER BY received_at DESC, rowid DESC LIMIT -1 OFFSET ?)',
          member.id, keep,
        );
      }
    });
    return reply;
  }

  /** 记成了什么：列表里写 title，快捷指令听到的是 reply。 */
  function verdict(out, refused) {
    if (refused) return { decision: 'error', title: refused, reply: `没记上：${refused}` };
    const { decision, body } = out;
    if (decision === 'ignored') return { decision, title: '不是付款通知', reply: '不是付款通知，没有记' };
    if (decision === 'duplicate') return { decision, title: out.title, reply: `${out.title}。${body}` };
    const title = [out.title, out.shop].filter(Boolean).join(' · ');
    return { decision, title, reply: `${decision === 'recorded' ? '已记' : '待确认'}：${title}` };
  }

  async function receive(req, res, reqCtx) {
    const member = ownerOf(reqCtx.params.token);
    if (!member) return say(res, 404, '这个地址不对，或者已经换掉了。到家账的「自动记账」里重新复制一个');
    if (!limiter.allow(member.id)) return say(res, 429, '一下子送来太多，这条没记');
    const notice = await noticeOf(req, reqCtx.query);
    const now = db.now();
    db.run('UPDATE inboxes SET used_at = ? WHERE member_id = ?', now, member.id);
    if (!notice.title && !notice.body) return say(res, 200, '连上了。等真的收到付款通知，就会自己记到家账里');
    const item = { id: crypto.randomUUID(), received_at: now, app: notice.app, raw: JSON.stringify(notice) };
    db.run('INSERT INTO inbox_items(id, member_id, received_at, app, raw) VALUES(?, ?, ?, ?, ?)', item.id, member.id, now, item.app, item.raw);
    say(res, 200, await take(item, member));
  }

  /** 「获取 URL 内容」默认是 GET，常有人忘了改。 */
  function hint(req, res, reqCtx) {
    if (!ownerOf(reqCtx.params.token)) return say(res, 404, '这个地址不对，或者已经换掉了');
    say(res, 200, '地址没问题。在快捷指令的「获取 URL 内容」里把方法改成 POST，再把通知的内容放进去');
  }

  /** 头一回看就给开一个。 */
  function mine(req, res, { member }) {
    db.run('INSERT OR IGNORE INTO inboxes(member_id, nonce) VALUES(?, ?)', member.id, crypto.randomUUID());
    const box = db.get('SELECT nonce, used_at FROM inboxes WHERE member_id = ?', member.id);
    const items = db.all(
      'SELECT id, received_at, app, decision, title, transaction_id FROM inbox_items'
        + ' WHERE member_id = ? AND decision IS NOT NULL ORDER BY received_at DESC, rowid DESC',
      member.id,
    );
    sendJson(res, 200, { token: tokenOf(member.id, box.nonce), usedAt: box.used_at, items: items.map((row) => rowToJson(row)) });
  }

  function rotate(req, res, reqCtx) {
    db.run('UPDATE inboxes SET nonce = ?, used_at = NULL WHERE member_id = ?', crypto.randomUUID(), reqCtx.member.id);
    mine(req, res, reqCtx);
  }

  /** 上次没处理完就停了的，接着做。 */
  async function resume() {
    for (const item of db.all('SELECT * FROM inbox_items WHERE decision IS NULL ORDER BY received_at')) {
      const member = memberOf(item.member_id);
      if (!member) {
        db.run('DELETE FROM inbox_items WHERE id = ?', item.id); // 人停用了，不留他的原文
        continue;
      }
      // 上次看到它就记进「看过的」了：先拿掉，不然会当成又送来一遍，不记。
      saveSeen(member.id, JSON.stringify(JSON.parse(seenBy(member.id)).filter((s) => s.id !== item.id)));
      await take(item, member);
    }
  }

  return {
    name: 'inbox',
    start: () => void resume(),
    routes: [
      { method: 'GET', pattern: '/inbox', handler: mine, maxBody: 0 },
      { method: 'POST', pattern: '/inbox/rotate', handler: rotate, maxBody: 0 },
      { method: 'POST', pattern: '/inbox/:token', handler: receive, auth: 'none', maxBody: 0 },
      { method: 'GET', pattern: '/inbox/:token', handler: hint, auth: 'none', maxBody: 0 },
    ],
  };
};
