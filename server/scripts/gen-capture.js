'use strict';

// 把手机上那条自动记账管线（app/lib/capture，Dart）编成服务端用的 JS：
//
//   node scripts/gen-capture.js          要有 dart（Flutter 自带），先在 app/ 里跑过 flutter pub get；不在 PATH 里就用 DART=…/bin/dart
//
// 写到 src/vendor/capture.js。iPhone 送来的付款通知用它认（modules/inbox.js），和安卓手机上是同一份逻辑。
// 开头记着每个源文件的 sha256：改了 app/lib/capture 忘了重新生成，test/capture_vendor.test.js 会说。

const { execFileSync } = require('node:child_process');
const crypto = require('node:crypto');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');

const ROOT = path.join(__dirname, '..', '..');
const ENTRY = path.join(ROOT, 'app', 'lib', 'capture', 'server_main.dart');
const OUT = path.join(__dirname, '..', 'src', 'vendor', 'capture.js');

const sha256 = (file) => crypto.createHash('sha256').update(fs.readFileSync(file)).digest('hex');

const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'famledger-capture-'));
try {
  const js = path.join(dir, 'capture.js');
  execFileSync(process.env.DART || 'dart', [
    'compile', 'js', '-O2', '--no-source-maps',
    `--packages=${path.join(ROOT, 'app', '.dart_tool', 'package_config.json')}`,
    '-o', js, ENTRY,
  ], { stdio: 'inherit' });
  const sources = fs.readFileSync(`${js}.deps`, 'utf8').split('\n')
    .map((line) => path.relative(ROOT, decodeURIComponent(line.replace(/^file:\/\//, ''))))
    .filter((file) => file.startsWith(path.join('app', 'lib')))
    .sort();
  fs.mkdirSync(path.dirname(OUT), { recursive: true });
  fs.writeFileSync(OUT, [
    '// 生成的，别手改：node scripts/gen-capture.js',
    '// 里面带着 Dart 的运行时：Copyright 2012, the Dart project authors，BSD-3-Clause。',
    ...sources.map((file) => `// ${sha256(path.join(ROOT, file))} ${file.split(path.sep).join('/')}`),
    fs.readFileSync(js, 'utf8'),
  ].join('\n'));
  console.log(`${path.relative(process.cwd(), OUT)}：${sources.length} 个源文件，${(fs.statSync(OUT).size / 1024).toFixed(0)} KB`);
} finally {
  fs.rmSync(dir, { recursive: true, force: true });
}
