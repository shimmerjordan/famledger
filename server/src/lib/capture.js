'use strict';

// 手机上那条自动记账管线，编成 JS 在服务端跑（vendor/capture.js 是生成的，scripts/gen-capture.js）。
//
//   handleNotice(inputJson, host) → Promise<json>     要什么、给什么见 app/lib/capture/server_main.dart
//
// 放在自己的 vm 上下文里：Dart 编出来的代码会往 Function.prototype 上挂东西，别带进整个服务。

const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');

const FILE = path.join(__dirname, '..', 'vendor', 'capture.js');

const sandbox = { setTimeout, clearTimeout, setImmediate };
sandbox.self = sandbox;
new vm.Script(fs.readFileSync(FILE, 'utf8'), { filename: FILE }).runInContext(vm.createContext(sandbox));

module.exports = { FILE, handleNotice: sandbox.handleNotice };
