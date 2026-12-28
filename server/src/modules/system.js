'use strict';

// 版本与更新提示。服务端得先知道自己跑的是哪一版，才能说「有没有新版」：
//
//   - 镜像里：构建时 --build-arg FAMLEDGER_VERSION 传进来（CI 用 scripts/version.sh 的结果）；
//   - 本机开发 / 没传参的镜像：退回读仓库根的 CHANGELOG.md（版本号唯一来源，口径同 version.sh）。
//     镜像里 COPY 了一份 CHANGELOG.md 到 /app，所以两条路都通；都读不到就当不知道，不查也不报。
//
// 查新版：定期问 GitHub 的 /releases 列表（api.github.com），和 car-megaphone / 手机 App 用的是
// 同一个口径——Release 的 tag 就是版本。不用 /releases/latest：它不含预发布，rc.1 → rc.2
// 就看不见了。rc 只推给跑着 rc 的容器，正式版容器不打扰。默认 6 小时一次，启动 3 秒后先查
// 一次；UPDATE_CHECK=off 关掉。查不到（断网、被限流）只记在快照的 error 里，不打扰任何人：
// 这功能只是提示，不是心跳。
//
//   GET /system/update → { version, latest: {version, at} | null, hasUpdate, error? }   （member）
//
// 升级动作本身不在这里做：容器自己动不了自己，界面上把 `docker compose pull && docker compose up -d`
// 说给管理员；想全自动的挂 deploy/docker-compose.watchtower.yml（README 里有说明）。

const fs = require('node:fs');
const path = require('node:path');

const { sendJson } = require('../lib/router');

const REPO = 'shimmerjordan/famledger';
const API_URL = `https://api.github.com/repos/${REPO}/releases?per_page=15`;
const TICK_MS = 6 * 60 * 60 * 1000; // 6h：和汇率刷新一个节奏
const FIRST_CHECK_MS = 3000; // 启动 3 秒后再查，别和首启建库迁移抢
const FETCH_TIMEOUT_MS = 15000;

/**
 * a 比 b 新。数字段一段一段比，1.10.0 比 1.9.9 新；版本号相同时正式版比 rc 新
 * （2.1.0 > 2.1.0-rc.2），rc 之间再逐段比（rc.2 > rc.1）。口径同 App 的
 * data/update/app_update.dart 与 car-megaphone 的 Update.newer。
 */
function newer(a, b) {
  const sa = splitPre(String(a));
  const sb = splitPre(String(b));
  const x = sa.base.split('.');
  const y = sb.base.split('.');
  for (let i = 0; i < Math.max(x.length, y.length); i++) {
    const m = part(x[i]);
    const n = part(y[i]);
    if (m !== n) return m > n;
  }
  if (!sa.pre && !sb.pre) return false;
  if (!sa.pre) return true;
  if (!sb.pre) return false;
  const p = sa.pre.split('.');
  const q = sb.pre.split('.');
  for (let i = 0; i < Math.max(p.length, q.length); i++) {
    if (i >= p.length) return false; // 段少的老：rc.1 < rc.1.1
    if (i >= q.length) return true;
    const m = /^\d+$/.test(p[i]) ? Number(p[i]) : null;
    const n = /^\d+$/.test(q[i]) ? Number(q[i]) : null;
    if (m !== null && n !== null) {
      if (m !== n) return m > n;
      continue;
    }
    if (m !== null) return false; // 纯数字段比带字母的老（semver 规矩）
    if (n !== null) return true;
    if (p[i] !== q[i]) return p[i] > q[i];
  }
  return false;
}

/** `2.1.0-rc.1` → { base: '2.1.0', pre: 'rc.1' }。 */
function splitPre(v) {
  const i = v.indexOf('-');
  return i < 0 ? { base: v, pre: '' } : { base: v.slice(0, i), pre: v.slice(i + 1) };
}

function part(s) {
  const n = parseInt(String(s ?? '').replace(/\D.*$/, ''), 10);
  return Number.isFinite(n) ? n : 0;
}

/**
 * 从 /releases 的回答（数组；也认单条对象，测试的假源方便）里挑该推的那一版：
 * 跳过草稿；自己跑着 rc（版本号带 -）才看预发布，否则只挑正式版；取最新的一个。
 * 挑不出就是 null。
 */
function pickLatest(body, current) {
  const releases = Array.isArray(body) ? body : [body];
  const wantPre = String(current || '').includes('-');
  let best = '';
  for (const r of releases) {
    if (!r || r.draft === true) continue;
    const tag = String(r.tag_name || '').replace(/^v/, '');
    if (!/^\d+\.\d+\.\d+/.test(tag)) continue;
    if ((r.prerelease === true || tag.includes('-')) && !wantPre) continue;
    if (!best || newer(tag, best)) best = tag;
  }
  return best || null;
}

/** CHANGELOG.md 里最大的语义化版本号（同 scripts/version.sh 的口径）；读不到就是 null。 */
function versionFromChangelog() {
  try {
    // __dirname = <root>/server/src/modules
    const md = fs.readFileSync(path.join(__dirname, '..', '..', '..', 'CHANGELOG.md'), 'utf8');
    const found = [...md.matchAll(/^## .*?(\d+\.\d+\.\d+(?:-[0-9A-Za-z.]+)?)/gm)].map((m) => m[1]);
    if (!found.length) return null;
    found.sort((a, b) => (newer(a, b) ? 1 : newer(b, a) ? -1 : 0));
    return found[found.length - 1];
  } catch {
    return null;
  }
}

/** 自己这一版：env 优先（镜像构建时传入），退回 CHANGELOG；都没有就是 null。 */
function resolveVersion() {
  const env = process.env.FAMLEDGER_VERSION || '';
  if (/^\d+\.\d+\.\d+/.test(env)) return env;
  return versionFromChangelog();
}

module.exports = (ctx) => {
  const { log } = ctx;
  const version = resolveVersion();
  const state = { latest: null, at: 0, error: '' };
  let timer = null;

  /** 问一次 GitHub。url 可以换（测试里指向假源）。失败只记 error，不抛。 */
  async function check(url) {
    const target = url || process.env.UPDATE_CHECK_URL || API_URL;
    try {
      const res = await fetch(target, {
        headers: { 'user-agent': 'famledger-server', accept: 'application/vnd.github+json' },
        signal: AbortSignal.timeout(FETCH_TIMEOUT_MS),
      });
      if (!res.ok) throw new Error(`GitHub 回了 ${res.status}`);
      const body = await res.json();
      const tag = pickLatest(body, version);
      if (!tag) throw new Error('GitHub 的回答里没有版本号');
      state.latest = tag;
      state.at = Date.now();
      state.error = '';
      if (newer(tag, version || '')) log.info('system', `GitHub 上有新版 ${tag}（本机 ${version}）`);
    } catch (e) {
      state.error = String(e?.message || e);
      log.warn('system', `查新版没成：${state.error}`);
    }
  }

  function snapshot() {
    return {
      version,
      latest: state.latest ? { version: state.latest, at: state.at } : null,
      hasUpdate: Boolean(version && state.latest && newer(state.latest, version)),
      ...(state.error ? { error: state.error } : {}),
    };
  }

  return {
    name: 'system',
    routes: [
      {
        method: 'GET',
        pattern: '/system/update',
        handler: (req, res) => sendJson(res, 200, snapshot()),
        maxBody: 0,
      },
    ],
    start() {
      if (process.env.UPDATE_CHECK === 'off') return;
      if (!version) return; // 不知道自己哪一版，比不了，也不该半夜去敲 GitHub
      const ms = Number(process.env.UPDATE_CHECK_MS) > 0 ? Number(process.env.UPDATE_CHECK_MS) : TICK_MS;
      timer = setInterval(check, ms);
      timer.unref();
      setTimeout(check, FIRST_CHECK_MS).unref();
    },
    stop() {
      if (timer) clearInterval(timer);
      timer = null;
    },
    // 供测试直接调用。
    check,
    snapshot,
    version,
  };
};

module.exports.newer = newer;
module.exports.pickLatest = pickLatest;
module.exports.resolveVersion = resolveVersion;
