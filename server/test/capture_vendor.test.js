'use strict';

// src/vendor/capture.js 是从 app/lib/capture 编出来的（scripts/gen-capture.js）。那边改了、这边忘了重新生成，
// iPhone 和安卓认出来的就不一样了：照文件开头记的 sha256 比一遍。镜像里没有 app/，跳过。

const test = require('node:test');
const assert = require('node:assert/strict');
const crypto = require('node:crypto');
const fs = require('node:fs');
const path = require('node:path');

const { FILE } = require('../src/lib/capture');

const ROOT = path.join(__dirname, '..', '..');

test('vendor/capture.js 是照现在的 app/lib/capture 生成的', { skip: !fs.existsSync(path.join(ROOT, 'app', 'lib')) }, () => {
  const recorded = [...fs.readFileSync(FILE, 'utf8').matchAll(/^\/\/ ([0-9a-f]{64}) (\S+)$/gm)];
  assert.ok(recorded.length > 10, '开头没有源文件清单');
  const stale = recorded
    .filter(([, hash, file]) => {
      const now = path.join(ROOT, file);
      return !fs.existsSync(now) || crypto.createHash('sha256').update(fs.readFileSync(now)).digest('hex') !== hash;
    })
    .map(([, , file]) => file);
  assert.deepEqual(stale, [], '这些改过了，跑一遍 node scripts/gen-capture.js');
});

test('跑管线的代码关在自己的上下文里，不往全局上挂东西', () => {
  assert.equal(Function.prototype.$1, undefined);
  assert.equal(globalThis.handleNotice, undefined);
});
