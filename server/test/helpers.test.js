'use strict';

// 测试脚手架自己的行为：startServer 起服务端子进程这一步不能偶发失败，更不能连到别人起的服务上去。

const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');

const { SETUP } = require('./fixtures');
const { startServer, api, tmpDir } = require('./helpers');

test('startServer：端口由子进程自己拿，同时起几个，连上的都是自己那一个', async (t) => {
  const all = await Promise.all(Array.from({ length: 6 }, () => startServer()));
  t.after(() => Promise.all(all.map((srv) => srv.stop())));
  assert.equal(new Set(all.map((srv) => srv.port)).size, all.length);
  for (const srv of all) {
    const r = await api(srv.base).post('/setup', SETUP);
    assert.equal(r.status, 200, `每个都是没初始化过的新家庭：${r.text}`);
  }
});

test('startServer：起不来就报错，带上子进程说的原因', async () => {
  const file = path.join(tmpDir('blocked'), 'not-a-dir');
  fs.writeFileSync(file, '');
  await assert.rejects(startServer({ DATA_DIR: file }), /server did not start[\s\S]*not-a-dir/);
});
