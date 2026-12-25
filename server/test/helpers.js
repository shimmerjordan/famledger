'use strict';

// Test helpers: spawn `src/server.js` as a real child process on a port the OS
// hands it, with a throw-away DATA_DIR and WEB_ROOT, and talk to it over real HTTP.
// Nothing is stubbed — every test exercises the same binary the deploy runs.

const { spawn } = require('node:child_process');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');

const SERVER = path.join(__dirname, '..', 'src', 'server.js');
const REPORT_PORT = path.join(__dirname, 'report_port.js');

// 找到了一个真实 bug：只钉死下面 startServer() 生成的子进程的 TZ 是不够的——
// 这个测试文件自己（node --test 的外层进程）也会调 `new Date().getHours()`
// 去配置「这个点」跑一次定时备份（见 backup.test.js 的调度用例），如果外层
// 进程和被钉死 Asia/Shanghai 的子进程站在两个不同时区，两边对「现在几点」
// 各说各话，调度器永远对不上「到点了」，定时备份一次都不会触发。
// 本地开发机通常本来就是 Asia/Shanghai（外层/子进程天然一致，测试怎么跑都是
// 绿的），但 GitHub Actions 的 ubuntu-latest 默认是 UTC——外层还是 UTC、子
// 进程被钉成 +8，两边正好差 8 小时，这两条调度测试在 CI 上必然失败（已用
// `TZ=UTC node --test test/backup.test.js` 在本地实锤复现，报错与 CI 日志
// 逐字一致）。在这里把外层进程自己也钉成 Asia/Shanghai，之前对子进程的钉法
// 才真正生效、两边才会一致——顺序很重要：必须在任何测试文件调用
// `new Date()` 之前执行，所以放在 helpers.js 最顶上，且每个测试文件都会
// require 这个模块。
process.env.TZ = 'Asia/Shanghai';

// 这个测试文件建过的临时目录，退出时一起删：跑一遍全量要起几百个服务，每个一份库，不删的话 /tmp 很快就是几十 GB。
const made = [];
process.on('exit', () => {
  for (const dir of made) {
    try {
      fs.rmSync(dir, { recursive: true, force: true });
    } catch {
      /* 删不掉就留着，不算测试没过 */
    }
  }
});

function tmpDir(tag) {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), `famledger-${tag}-`));
  made.push(dir);
  return dir;
}

/**
 * Start a server. `env` overrides any environment variable; DATA_DIR and
 * WEB_ROOT default to fresh temp directories.
 * @returns {Promise<{base:string, port:number, dataDir:string, webRoot:string, stderr:()=>string, stdout:()=>string, stop:()=>Promise<void>}>}
 */
async function startServer(env = {}) {
  const dataDir = env.DATA_DIR || tmpDir('data');
  const webRoot = env.WEB_ROOT || tmpDir('web');
  // PORT=0：端口由系统在子进程 listen 的那一刻分给它，再由 report_port.js 报回来。
  const child = spawn(process.execPath, ['-r', REPORT_PORT, SERVER], {
    env: {
      ...process.env,
      PORT: '0',
      HOST: '127.0.0.1',
      DATA_DIR: dataDir,
      WEB_ROOT: webRoot,
      LOG_LEVEL: 'error',
      // 部署镜像永远是 Asia/Shanghai（见 deploy/Dockerfile），本地开发机通常也是；
      // CI 的 ubuntu-latest 默认是 UTC。不钉死这个，任何按「本地日期/月份」判断
      // 的用例就会在本地和 CI 之间跑出不同结果——钉在这里而不是逐个测试里设，
      // 是因为所有测试都经这一个函数起服务端，钉一处即可，且仍可被 `env` 覆盖。
      TZ: 'Asia/Shanghai',
      // 汇率在服务启动时就会去抓：测试默认指到一个没人监听的本地端口，跑测试不出网
      // （要测汇率的用例自己传 FX_BASE 指到假上游 fx_upstream.js）。
      FX_BASE: 'http://127.0.0.1:9',
      ...env,
    },
    stdio: ['ignore', 'pipe', 'pipe', 'ipc'],
  });
  // 'exit' 可能比 stderr 的最后一段先到；判断起没起来之前等管道关掉，报错信息才是全的。
  const closed = new Promise((resolve) => child.once('close', resolve));
  const exited = new Promise((resolve) => child.once('exit', () => resolve()));
  let err = '';
  child.stderr.on('data', (d) => {
    err += d.toString();
  });
  // info/debug 走 stdout（lib/log.js）；默认 LOG_LEVEL=error 时这里几乎是空的，
  // 只有传了 LOG_LEVEL 的用例（比如检查日志里不漏口令）才会攒下内容。
  let out = '';
  child.stdout.on('data', (d) => {
    out += d.toString();
  });

  const port = await Promise.race([
    new Promise((resolve) => child.once('message', (m) => resolve(m.port))),
    closed.then(() => null),
  ]);
  if (!port) throw new Error(`server did not start\n--- stderr ---\n${err}`);

  return {
    base: `http://127.0.0.1:${port}`,
    port,
    dataDir,
    webRoot,
    stderr: () => err,
    stdout: () => out,
    // 停几次都行：用例自己停过一次、收尾又停一次时，等的是同一个「退出」。
    stop: () => {
      child.kill('SIGTERM');
      setTimeout(() => child.kill('SIGKILL'), 3000).unref();
      return exited;
    },
  };
}

/**
 * HTTP client. `call`/`get`/`post`/… take a path relative to `/api/v1`;
 * `raw` takes an absolute path (for /healthz and static assets).
 */
function api(base) {
  async function raw(method, p, { token, body, headers, setupToken } = {}) {
    const h = { ...headers };
    if (token) h.authorization = `Bearer ${token}`;
    if (setupToken) h['x-setup-token'] = setupToken;
    let payload;
    if (body !== undefined) {
      h['content-type'] = 'application/json';
      payload = typeof body === 'string' ? body : JSON.stringify(body);
    }
    const r = await fetch(base + p, { method, headers: h, body: payload });
    const text = await r.text();
    let json = null;
    try {
      json = text ? JSON.parse(text) : null;
    } catch {
      /* not JSON — callers use .text */
    }
    return { status: r.status, json, text, headers: r.headers };
  }
  const call = (method, p, opts) => raw(method, `/api/v1${p}`, opts);
  return {
    raw,
    call,
    get: (p, opts) => call('GET', p, opts),
    post: (p, body, opts) => call('POST', p, { ...opts, body }),
    patch: (p, body, opts) => call('PATCH', p, { ...opts, body }),
    put: (p, body, opts) => call('PUT', p, { ...opts, body }),
    del: (p, opts) => call('DELETE', p, opts),
  };
}

module.exports = { startServer, api, tmpDir };
