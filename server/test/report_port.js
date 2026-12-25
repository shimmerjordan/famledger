'use strict';

// 预加载进服务端子进程（`node -r`，见 helpers.js 的 launch）：服务真的 listen 上了，才把系统分给它的端口报给测试进程。
// 端口由子进程自己拿，不存在「先问到一个空端口、等它去占」的空档，也就不会问到别的测试文件起的服务上去。

const http = require('node:http');

const { listen } = http.Server.prototype;
http.Server.prototype.listen = function report(...args) {
  this.once('listening', () => {
    process.send({ port: this.address().port });
    process.disconnect();
  });
  return listen.apply(this, args);
};
