# famledger（家账）

[![测试](https://github.com/shimmerjordan/famledger/actions/workflows/test.yml/badge.svg)](https://github.com/shimmerjordan/famledger/actions/workflows/test.yml)
[![最新发布](https://img.shields.io/github/v/release/shimmerjordan/famledger?sort=semver&label=%E6%9C%80%E6%96%B0%E5%8F%91%E5%B8%83)](https://github.com/shimmerjordan/famledger/releases/latest)
[![许可](https://img.shields.io/github/license/shimmerjordan/famledger)](LICENSE)

自托管的家庭账本。一个容器、一个端口（48090）、一个 SQLite 文件；Android、iOS、网页共用一份 Flutter 代码。

<p align="center">
  <img src="docs/screenshots/phone-home.jpg" width="24%" alt="首页">
  <img src="docs/screenshots/phone-assets.jpg" width="24%" alt="物品估值与净资产">
  <img src="docs/screenshots/phone-perks.jpg" width="24%" alt="会员权益">
  <img src="docs/screenshots/phone-import.jpg" width="24%" alt="导入预览">
</p>

![网页版账单表格](docs/screenshots/web-transactions.jpg)

## 功能

- **账户 × 板块**：账户记钱在哪（银行卡、支付宝…），板块记钱归谁用（育儿、宠物、旅行…），在「我的 › 财富」里管，首页按板块显示余额。板块间拨款不动账户余额；板块能设「每月固定进账」（比如工资），到日子自动记一笔收入。
- **多币种**：账户、理财、物品、债务各有币种，跨币种转账填到账金额；合计按币种分开显示（人民币、美元常驻，其他收起），一键按今日汇率换算成一个币种。汇率从腾讯外汇行情自动抓。
- **自动记账**（Android）：读支付宝、微信、银行的支付通知直接入账，在通知栏点「正确 / 修改… / 撤销」。iOS 只能走分享、快捷指令或剪贴板。
- **同一笔钱只算一次**：支付宝和银行各推一条、通知抓到了又手记、月底再导账单、登记物品时又「同时记一笔」，都认得出是同一笔。认错了当场点「两笔都留」。
- **自己归类**：记过的商户再出现，直接带出上次的类别、板块和账户，改过一次就跟着新的走；手写的规则优先。
- **周期账单**：房租、话费、会员、工资从流水里认出来，点「自动记」以后到日子自己入账；真的那笔后来又被抓到或导入时，不会记两遍。
- **导入账单**：支付宝、微信发到邮箱的账单压缩包直接选，填一次密码就行；也收解压出来的 CSV、XLSX 和通用模板，付款短信、通知的文字能直接粘贴。导入前能逐行改类别，重复的自动跳过。导入的账单可以「不计入账户余额」（只进收支统计），余额在账户里直接校准，不用一条条对。
- **资产**：底部「资产」一个 tab 分理财、债务、物品、会员权益四段，顶上是净资产。物品按「(买价 − 卖价) ÷ 用了几天」算日均成本，也按类别折旧估出现在值多少（能套预设、能手动估）；基金持仓自动拉行情，取不到就手填价格；股票按「股票账户」汇总记——转进转出记成转账，照券商 App 填一个总市值就行，不用一只一只记。持仓市值、股票账户市值和实物估值（默认按类别）计入净资产。借出、借入的钱已经在流水里时，建债务直接选那笔，不会扣两次。
- **会员权益**：平台 → 会员/卡 → 权益三层，记清每项权益去哪领、每月几次、什么时候到期；一键打卡、看回本进度，续费和到期有提醒（Android 每天一条通知），流水里看到扣费能一点续上。
- **AI 智能导入**：粘贴、截图、网址、从流水四种方式把会员权益和买的东西导进来，先逐条核对再落库，7 天内能整批撤销。从流水识别订阅不用 AI 也能用。
- **网页版**：宽屏账单表格，支持多选批量改类别、板块，批量删除；快捷键 `N` 记一笔、`/` 搜索、`Delete` 删除。导入和资产管理在网页上也能做。
- **AI**：月报、问答。能接 cc-trans、硅基流动、DeepSeek、Ollama 等；自动记账识别不准时，可以交给本地或远程模型兜底。
- **备份**：填好 WebDAV（坚果云等）就自动开始定时加密备份，没成功会在首页说；可以一键恢复。

<p align="center">
  <img src="docs/screenshots/web-home.jpg" width="49%" alt="网页版首页">
  <img src="docs/screenshots/web-assets.jpg" width="49%" alt="网页版会员权益">
</p>

## 部署

```bash
docker compose -f deploy/docker-compose.yml up -d
```

打开 `http://<NAS 内网 IP>:48090/`，填四项建好家庭和管理员（网页会自动连上自己所在的服务器）。升级：`pull` 之后再 `up -d`。

- 数据在容器的 `/data` 里，有两个文件：`famledger.db` 和 `secret.key`。**`secret.key` 要和数据库一起备份**，丢了它全家要重新登录，库里加密存的密钥也解不开了。
- 数据想放到自己的目录，用 `FL_DATA_PATH=<目录>` 启动就行。目录不用先建也不用 chown，容器会自动把属主改成 1000。
- **只能用本地磁盘**，不要挂 NFS/SMB，SQLite 在网络盘上可能坏库。
- 公网访问用 Cloudflare Tunnel，配置示例见 [`deploy/cloudflared-ingress.example.yml`](deploy/cloudflared-ingress.example.yml)。
- 要是先暴露到公网再初始化，务必设置 `SETUP_TOKEN`，否则谁先打开谁就是管理员。
- 改了代码想自己构建：`./scripts/build-web.sh && docker compose -f deploy/docker-compose.build.yml up -d --build`。机器上没装 Flutter 的话，改用 `deploy/Dockerfile.full`。

| 变量 | 默认 | 说明 |
|---|---|---|
| `TZ` | `Asia/Shanghai` | 统计按自然月切，时区必须对 |
| `TRUST_PROXY` | `1` | 在隧道或反代后面保持 1；局域网直连、前面没有反代时**改成 0**，否则限流能被伪造的请求头绕过 |
| `SETUP_TOKEN` | 空 | 首次初始化的口令 |
| `FL_PORT` / `FL_DATA_PATH` | `48090` / 命名卷 | compose 用：宿主机端口、数据目录 |
| `PUID` / `PGID` | `1000` | 服务以哪个用户运行，数据目录的属主也会改成它 |
| `LOGIN_PER_MIN` / `AI_PER_MIN` / `AI_MAX_STREAMS` | `10` / `30` / `4` | 登录、AI 限流 |
| `AI_IMPORT_PER_HOUR` / `URL_FETCH_PER_MIN` | `20` / `10` | AI 导入每人每小时次数、网址导入每人每分钟抓取次数 |
| `URL_FETCH_ALLOW_FAKEIP` | 空 | 服务端的网络走 Clash 这类 fake-ip 代理（域名都解析成 198.18.x.x）时设成 `1`，网址导入才抓得到。代价：开了之后服务端没法核实真实目标地址，只在信得过全家成员时打开，且只有管理员能用网址导入。改了要重启服务（`docker compose up -d`） |
| `CORS_ORIGINS` | 空 | 只有网页版部署在另一个域名时才需要 |
| `LOG_LEVEL` | `info` | 设成 `debug` 会打请求日志 |

## 手机 App

- **Android**：装 [Release](https://github.com/shimmerjordan/famledger/releases/latest) 里的 APK，服务器地址填 `http://<内网 IP>:48090`（Tailscale 地址也行）。然后到「我的 → 自动记账」开通知使用权；MIUI 还要打开自启动，省电策略设成「无限制」，否则手机重启后自动记账和会员提醒都会停，直到打开一次家账。MIUI 可能把会员提醒折进「不重要通知」，在通知设置里把家账设成重要即可。
- 通知栏里点「修改…」可以直接打字，按空格分段：`宠物 35 给猫买粮` 表示板块改成宠物、金额改成 35、备注写「给猫买粮」。
- 给银行卡、信用卡填上「卡尾号」（「我的 → 账户」），银行短信和绑卡付的就算在那张卡上。没登记过的卡只记收支，不会拿支付宝、微信的余额顶。
- 装了短信转发器、MacroDroid 之类的通知转发 App，它们可能把结果通知吞掉，不过流水照样会记上。把 `com.famledger.app` 加进它们的排除名单就好。
- **iOS**：系统不让读别的 App 的通知。首次构建的 Xcode 步骤见 [`docs/ios.md`](docs/ios.md)（iOS 原生代码还没编译验证过）。

## 导入账单

入口在账单页右上角的「导入」，网页版和手机都有。

| 来源 | 做法 |
|---|---|
| 支付宝 | 账单 → 右上角「…」→ 开具交易流水证明 → 用于个人对账，邮件附件里的 zip 直接选（解压出来的 CSV 也行） |
| 微信 | 我 → 服务 → 钱包 → 账单 → 常见问题 → 下载账单 → 用于个人对账，下载到的 zip 直接选（解压出来的 XLSX 也行） |
| 其他 | 在导入页下载通用模板，按格式填好再选文件 |
| 短信、通知 | 点「粘贴文字」，把文字粘进来，空行隔开，一段算一笔 |

带密码的压缩包会问一次密码（支付宝、微信发账单时一起告诉你的那个），只在这次导入里用，不保存。预览时会自动猜类别，记过的商户直接归到上次那一类。已经记过的流水会标成重复，默认跳过；那笔的账户当时没写准的，照账单上的卡补上。底栏的「计入账户余额」开关决定这批流水动不动账户余额：支付宝、微信账单默认不计入（只进收支统计，余额靠账户里的「现在余额」校准），通用模板默认计入；每笔流水的详情页里也能单独改。

<p align="center"><img src="docs/screenshots/web-import.jpg" width="80%" alt="网页版导入预览"></p>

## 开发

```bash
cd server && npm test                          # 零依赖，Node ≥ 22.13
cd app && flutter analyze && flutter test && flutter build web --release
./scripts/dev.sh                               # 本机起服务端，数据在 server/data/
./scripts/e2e-android.sh                       # Android 真机端到端测试
```

- **CI**：push 自动跑 `test.yml`。发布用 `build.yml`，要在 Actions 里手动触发：推 GHCR 镜像、打 APK、建 Release。版本号取自 [`CHANGELOG.md`](CHANGELOG.md)，发布前先把它改成新号。默认勾着 `latest`：全部成功后，镜像的 `:latest` 和 Release 的 Latest 都指到这次；发 rc 时取消它。
- **已知限制**：iOS 原生代码没编译验证过；APK 用 debug 密钥签名，只能侧载；一次部署只服务一个家庭。

产品定位与视觉规则见 [`PRODUCT.md`](PRODUCT.md)、[`DESIGN.md`](DESIGN.md)。
