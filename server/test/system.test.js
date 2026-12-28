'use strict';

// 版本与更新提示（modules/system.js）。四件事：
//   1. newer() 的比法（1.10.0 > 1.9.9，位数不齐补 0；正式版 > 同号 rc，rc 之间逐段比）；
//   2. pickLatest() 从 /releases 列表里挑该推的那版（rc 只推给跑 rc 的，跳过草稿）；
//   3. check() 对着假的 GitHub 源能读出 tag、坏回答只记 error 不炸；
//   4. GET /system/update 的快照形状：hasUpdate 只在「知道自己版本且 GitHub 上有更新的」时为 true。
// 定时器（start/stop）不测：和 fx/backup 一样是 setInterval().unref() 的既有模式。

const test = require('node:test');
const assert = require('node:assert/strict');
const http = require('node:http');

const systemFactory = require('../src/modules/system');
const { newer, pickLatest, resolveVersion } = systemFactory;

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

test('newer：rc 的比法——正式版比同号 rc 新，rc 之间逐段比', () => {
  assert.equal(newer('2.1.0', '2.1.0-rc.2'), true);
  assert.equal(newer('2.1.0-rc.1', '2.1.0'), false);
  assert.equal(newer('2.1.0-rc.2', '2.1.0-rc.1'), true);
  assert.equal(newer('2.1.0-rc.1', '2.1.0-rc.1'), false);
  assert.equal(newer('2.1.0-rc.1', '2.0.0'), true);
  assert.equal(newer('2.0.0', '2.1.0-rc.1'), false);
  assert.equal(newer('2.1.0-rc.10', '2.1.0-rc.9'), true);
});

test('pickLatest：正式版容器只看正式版；rc 容器能看到 rc；草稿跳过', () => {
  const releases = [
    { tag_name: 'v2.2.0', draft: true },
    { tag_name: 'v2.1.0-rc.2', prerelease: true },
    { tag_name: 'v2.1.0-rc.1', prerelease: true },
    { tag_name: 'v2.0.0' },
    { tag_name: 'v1.4.0' },
  ];
  assert.equal(pickLatest(releases, '2.0.0'), '2.0.0'); // rc 不给正式版容器看
  assert.equal(pickLatest(releases, '1.4.0'), '2.0.0');
  assert.equal(pickLatest(releases, '2.1.0-rc.1'), '2.1.0-rc.2'); // pre 号升了也要通知
  assert.equal(pickLatest(releases, '2.1.0-rc.2'), '2.1.0-rc.2');
  // 挑的是「最新该看的」，新不新由 hasUpdate 那步的 newer() 说：
  assert.equal(pickLatest(releases, '2.1.0-rc.9'), '2.1.0-rc.2');
  assert.equal(pickLatest({ tag_name: 'v3.0.0' }, '2.0.0'), '3.0.0'); // 单条对象也认（旧假源）
  assert.equal(pickLatest([{ name: '没有 tag' }], '2.0.0'), null);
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

test('system：跑 rc 的容器，pre 号升了（rc.1 → rc.2）也要通知', async (t) => {
  process.env.FAMLEDGER_VERSION = '2.1.0-rc.1';
  t.after(() => delete process.env.FAMLEDGER_VERSION);
  const fake = await startFake(200, [
    { tag_name: 'v2.1.0-rc.2', prerelease: true },
    { tag_name: 'v2.0.0' },
  ]);
  t.after(fake.stop);

  const mod = systemFactory(fakeCtx());
  assert.equal(mod.version, '2.1.0-rc.1');
  await mod.check(fake.url);
  const snap = mod.snapshot();
  assert.equal(snap.hasUpdate, true);
  assert.equal(snap.latest.version, '2.1.0-rc.2');
});

test('system：跑正式版的容器不打扰——列表里只有 rc 时不提', async (t) => {
  process.env.FAMLEDGER_VERSION = '2.0.0';
  t.after(() => delete process.env.FAMLEDGER_VERSION);
  const fake = await startFake(200, [
    { tag_name: 'v2.1.0-rc.1', prerelease: true },
    { tag_name: 'v2.0.0' },
  ]);
  t.after(fake.stop);

  const mod = systemFactory(fakeCtx());
  await mod.check(fake.url);
  const snap = mod.snapshot();
  assert.equal(snap.hasUpdate, false);
  assert.equal(snap.latest.version, '2.0.0');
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
