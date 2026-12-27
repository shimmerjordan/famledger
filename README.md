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
- **自动记账**：支付宝、微信、银行的付款通知一到就记下来，拿不准的进「待确认」。Android 装 App；iPhone 用系统的「快捷指令」（iOS 27 起），不用装 App。
- **同一笔钱只算一次**：微信、银行 App、短信各推一条，通知抓到了又手记，月底再导账单，登记物品时又「同时记一笔」，都认得出是同一笔；真的又付了一次的，照样记两笔。认错了当场点「两笔都留」。
- **自己归类**：归的是花在了什么上（餐饮、交通、宠物…），不是从哪付的。手写的规则优先，其次是这家店以前怎么记，再拿不准就问 AI；改过一次，以后跟着新的走。
- **周期账单**：房租、话费、会员、工资从流水里认出来，点「自动记」以后到日子自己入账；真的那笔后来又被抓到或导入时，不会记两遍。
- **导入账单**：支付宝、微信发到邮箱的账单压缩包直接选，填一次密码就行；也收解压出来的 CSV、XLSX 和通用模板，付款短信、通知的文字能直接粘贴。导入前能逐行改类别，重复的自动跳过。导入的账单可以「不计入账户余额」（只进收支统计），余额在账户里直接校准，不用一条条对。
- **资产**：底部「资产」一个 tab 分理财、债务、物品、会员权益四段，顶上是净资产。物品按「(买价 − 卖价) ÷ 用了几天」算日均成本，也按类别折旧估出现在值多少（能套预设、能手动估）；基金持仓自动拉行情，取不到就手填价格；股票按「股票账户」汇总记——转进转出记成转账，照券商 App 填一个总市值就行，不用一只一只记。持仓市值、股票账户市值和实物估值（默认按类别）计入净资产。借出、借入的钱已经在流水里时，建债务直接选那笔，不会扣两次。
- **会员权益**：平台 → 会员/卡 → 权益三层，记清每项权益去哪领、每月几次、什么时候到期；一键打卡、看回本进度，续费和到期有提醒（Android 每天一条通知），流水里看到扣费能一点续上。
- **AI 智能导入**：粘贴、截图、网址、从流水四种方式把会员权益和买的东西导进来，先逐条核对再落库，7 天内能整批撤销。从流水识别订阅不用 AI 也能用。
- **网页版**：宽屏账单表格，支持多选批量改类别、板块，批量删除；快捷键 `N` 记一笔、`/` 搜索、`Delete` 删除。导入和资产管理在网页上也能做。
- **AI**：自动记账时认花在了什么上，另有月报、问答。能接 cc-trans、硅基流动、DeepSeek、Ollama 等。
- **备份**：填好 WebDAV（坚果云等）就自动开始定时加密备份，没成功会在首页说；可以一键恢复。

<p align="center">
  <img src="docs/screenshots/web-home.jpg" width="49%" alt="网页版首页">
  <img src="docs/screenshots/web-assets.jpg" width="49%" alt="网页版会员权益">
</p>

## 部署

```bash
docker compose -f deploy/docker-compose.yml up -d
```

打开 `http://<NAS 内网 IP>:48090/`，填四项建好家庭和管理员（网页会自动连上自己所在的服务器）。升级：`pull` 之后再 `up -d`；服务端自己会定期查有没有新版，有就在「我的 › 服务器与账号」提示管理员。想全自动升级，把可选的 `deploy/docker-compose.watchtower.yml` 叠上去用（里面写了怎么叠）。手机 App（安卓）开屏也会自己查新版并提示下载安装。

- 数据在容器的 `/data` 里，有两个文件：`famledger.db` 和 `secret.key`。**`secret.key` 要和数据库一起备份**，丢了它全家要重新登录，库里加密存的密钥也解不开了。
- 数据想放到自己的目录，用 `FL_DATA_PATH=<目录>` 启动就行。目录不用先建也不用 chown，容器会自动把属主改成 1000。
- 换服务器：旧服务器上「我的 → 备份与恢复 → 导出全部数据」，新服务器第一次打开时点「从旧服务器搬过来」选这个文件。账号密码、iPhone 快捷指令的收件地址、存着的 AI 密钥照旧，地址不变的话手机也不用重新登录。文件里有服务器密钥，搬完删掉，旧服务器停掉。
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

## 自动记账

### Android

1. 装 [Release](https://github.com/shimmerjordan/famledger/releases/latest) 里的 APK，服务器地址填 `http://<内网 IP>:48090`（Tailscale 地址也行）。以后的新版直接盖着装；从 1.3.1 或更早的版本升上来，要先卸载一次：卸之前联网打开「我的 → 服务器与账号」，「待上传」写着「都同步完了」再卸，没写就先点「立即上传」，不然断网时记的那几笔会丢。
2. 到「我的 → 自动记账」点「去开启」，打开「通知使用权」。安卓 13 起，不是从应用商店装的应用可能被拦住：到应用信息右上角 ⋮ 里点「允许受限制的设置」（小米在应用信息最下面的「高级设置」里），再回来开。
3. 小米还要在应用信息里打开「自启动」。不开的话，划掉后台、更新家账、重启手机以后，自动记账和会员提醒都会停，直到再打开一次家账；没开时页面上会说。

记好以后会弹一条通知，点「正确 / 修改… / 撤销」就行。「修改…」里可以直接打字，按空格分段：`宠物 35 给猫买粮` 表示板块改成宠物、金额改成 35、备注写「给猫买粮」。

- 通知里没写金额的（微信关了「通知显示消息详情」就是这样）先进「待确认」，银行那条来了会自己补上；没有别的通知就点开填一下。
- 系统把监听断开了，家账会自己接回去，中间漏掉的补上。接不回去的，首页会说。
- 装了短信转发器、MacroDroid 之类的通知转发 App，它们可能把结果通知收走，不过流水照样会记上。把 `com.famledger.app` 加进它们的排除名单就好。
- 小米会把记账结果和会员提醒折进「不重要通知」。到系统的「设置 → 通知管理 → 家账 → 通知过滤规则」选「全部设为重要」，就能直接看到。

### iPhone

iOS 27 起，系统的「快捷指令」能在收到通知时跑起来。用外网网址打开家账，到「我的 → 自动记账」复制自己的收件地址，照页面上的五步设一次；细一些的说明、收不到怎么办，见 [`docs/ios.md`](docs/ios.md)。原生 App 另有分享、剪贴板的入口，要自己用 Xcode 构建。

### 两边都一样

- 给银行卡、信用卡填上「卡尾号」（「我的 → 账户」），银行短信和绑卡付的就算在那张卡上。没登记过的卡只记收支，不会拿支付宝、微信的余额顶。
- 配了 AI 渠道的，付款通知里拿不准花在了什么上的会发给它，手机号、卡号、余额先打码。不想发就在「自动记账 → 高级 → AI 归类」里关掉。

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
cd server && node scripts/gen-capture.js       # 改了 app/lib/capture 之后：重新生成服务端用的那份（要有 dart）
./scripts/signing.sh                           # 安卓安装包的固定签名：第一次生成密钥，以后只是接回来
```

认通知的代码只有一份（`app/lib/capture`）：安卓在手机上跑，iPhone 送来的由服务端跑它编成的 JS（`server/src/vendor/capture.js`）。忘了重新生成，服务端的测试会说。

- **CI**：push 自动跑 `test.yml`。发布用 `build.yml`，要在 Actions 里手动触发：推 GHCR 镜像、打 APK、建 Release。版本号取自 [`CHANGELOG.md`](CHANGELOG.md)，发布前先把它改成新号。默认勾着 `latest`：全部成功后，镜像的 `:latest` 和 Release 的 Latest 都指到这次；发 rc 时取消它。
- **安卓签名**：安卓升级只认签名，所以每次发布都用同一把密钥。第一次发布前跑 `./scripts/signing.sh`，把它生成的那一行粘进仓库的 Secret `ANDROID_SIGNING`；没放或者放错了，发布会在头几秒停下。密钥在本机的 `~/.config/famledger-signing`，**要另外备份**：丢了就只能换一把，装过的手机全都要卸载重装。
- **已知限制**：iOS 原生代码没编译验证过；APK 没上应用商店，只能自己下载安装；一次部署只服务一个家庭。

产品定位与视觉规则见 [`PRODUCT.md`](PRODUCT.md)、[`DESIGN.md`](DESIGN.md)。
