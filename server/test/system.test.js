'use strict';

// 版本与更新提示（modules/system.js）。三件事：
//   1. newer() 的比法（1.10.0 > 1.9.9，位数不齐补 0）；
//   2. check() 对着假的 GitHub 源能读出 tag、坏回答只记 error 不炸；
//   3. GET /system/update 的快照形状：hasUpdate 只在「知道自己版本且 GitHub 上有更新的」时为 true。
// 定时器（start/stop）不测：和 fx/backup 一样是 setInterval().unref() 的既有模式。

const test = require('node:test');
const assert = require('node:assert/strict');
const http = require('node:http');

const systemFactory = require('../src/modules/system');
const { newer, resolveVersion } = systemFactory;

/** 收下 sendJson 输出的假 res。 */
function fakeRes() {
  return {
    statusCode: 0,
    body: '',
    writeHead(code) {
      this.statusCode = code;
      return this;
    },
    setHeader() {},
    end(chunk) {
      this.body = chunk == null ? '' : String(chunk);
    },
  };
}

function fakeCtx() {
  return { log: { info() {}, warn() {}, error() {} }, cfg: {}, db: null };
}

/** 假 GitHub：一律回 body（对象）或 status。 */
function startFake(status, body) {
  return new Promise((resolve) => {
    const srv = http.createServer((req, res) => {
      res.writeHead(status, { 'content-type': 'application/json' });
      res.end(JSON.stringify(body));
    });
    srv.listen(0, '127.0.0.1', () => resolve({
      url: `http://127.0.0.1:${srv.address().port}/releases/latest`,
      stop: () => srv.close(),
    }));
  });
}

test('newer：逐段按数字比，位数不齐补 0，相等不算新', () => {
  assert.equal(newer('1.10.0', '1.9.9'), true);
  assert.equal(newer('2.0.0', '10.1.0'), false);
  assert.equal(newer('1.4.1', '1.4'), true);
  assert.equal(newer('1.4', '1.4.0'), false);
  assert.equal(newer('1.4.0', '1.4.0'), false);
  assert.equal(newer('v2.0.0'.replace(/^v/, ''), '1.99.99'), true);
});

test('resolveVersion：仓库里能从 CHANGELOG 读出版本（本机开发这条路）', () => {
  const v = resolveVersion();
  assert.match(String(v), /^\d+\.\d+\.\d+$/);
});

test('system：env 指定版本时以 env 为准；GitHub 有新版 → hasUpdate', async (t) => {
  process.env.FAMLEDGER_VERSION = '1.2.3';
  t.after(() => delete process.env.FAMLEDGER_VERSION);
  const fake = await startFake(200, { tag_name: 'v1.3.0' });
  t.after(fake.stop);

  const mod = systemFactory(fakeCtx());
  assert.equal(mod.version, '1.2.3');
  await mod.check(fake.url);
  const snap = mod.snapshot();
  assert.equal(snap.hasUpdate, true);
  assert.equal(snap.latest.version, '1.3.0');
  assert.ok(snap.latest.at > 0);
  assert.equal(snap.error, undefined);
});

test('system：GitHub 上没有更新的 → hasUpdate 为 false', async (t) => {
  process.env.FAMLEDGER_VERSION = '2.0.0';
  t.after(() => delete process.env.FAMLEDGER_VERSION);
  const fake = await startFake(200, { tag_name: 'v2.0.0' });
  t.after(fake.stop);

  const mod = systemFactory(fakeCtx());
  await mod.check(fake.url);
  assert.equal(mod.snapshot().hasUpdate, false);
});

test('system：坏回答（非 200 / 没有 tag）只记 error，不抛', async (t) => {
  process.env.FAMLEDGER_VERSION = '1.0.0';
  t.after(() => delete process.env.FAMLEDGER_VERSION);
  const bad = await startFake(403, { message: 'rate limited' });
  t.after(bad.stop);
  const noTag = await startFake(200, { name: '没有 tag' });
  t.after(noTag.stop);

  const mod = systemFactory(fakeCtx());
  await mod.check(bad.url);
  assert.match(mod.snapshot().error, /403/);
  await mod.check(noTag.url);
  assert.match(mod.snapshot().error, /版本号/);
  assert.equal(mod.snapshot().latest, null);
});

test('system：GET /system/update 走 route handler 回快照 JSON', async () => {
  const mod = systemFactory(fakeCtx());
  const route = mod.routes.find((r) => r.pattern === '/system/update');
  assert.ok(route, '路由在');
  const res = fakeRes();
  route.handler({}, res);
  assert.equal(res.statusCode, 200);
  const body = JSON.parse(res.body);
  assert.ok('version' in body && 'latest' in body && 'hasUpdate' in body);
});
