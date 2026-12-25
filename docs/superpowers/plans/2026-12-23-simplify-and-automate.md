# 实施计划：更简约、更自动（2026-12-23）

设计见 `docs/superpowers/specs/2026-12-23-simplify-and-automate-design.md`。逐批实施，每批跑测试再进下一批；**不 commit、不 push**（用户未授权）。

状态：四批都做完了（2026-12-24）。服务端 567 条、App 1944 条测试全过，`flutter analyze` 干净，手机 / 桌面 / 深色都在隔离实例上真点过。
和设计不一样的地方记在 spec 末尾。没做的：Android 真机复验、`deploy/Dockerfile.full` 的镜像构建；「子代理审查整个 diff」改成了自己抽看高风险部分。

## 第一批（服务端）

### A1 商户记忆与规则求值
- `lib/merchant_memory.js`（纯函数 + SQL 常量）、`lib/rules_match.js`；`GET /transactions/merchants`（放在 `/transactions/:id` 前面）。
- `modules/imports.js`：规则 → 商户记忆 → 朴素贝叶斯 → 支付宝分类；行里加 `guessedBy`。
- 测试：`merchant_memory.test.js`、`rules_match.test.js`、`import.test.js` 扩展。

### A3 周期账单
- 迁移 `014_recurring.sql`；`lib/recurring_detect.js`（识别）；`modules/recurring.js`（CRUD、定时、结算、让位、跟随）。
- `modules/transactions.js`：`createOne` 里先认领再查重；`updateOne` 后跟随；回应加 `replaced`。
- `modules/imports.js`：对上已入账的自动流水标成重复；`modules/changes.js` 加一行。
- 测试：`recurring.test.js`、`recurring_detect.test.js`。

### A4 / A5 预算建议、备份默认打开
- `modules/budgets.js` 加 `GET /budgets/suggestions`；`modules/backup.js` 的 `putConfig`。

## 第二批（App：自动化）

### B1 数据层
- `MerchantMemory`（归一化移植、本机缓存）、`RecurringRepo`、预算建议、`pendingCount`、全部确认、手动改动喂模型。

### B2 记一笔 / 流水详情 / 账单
- 商户联想、摘要行、重复、单一保存；待确认一步确认；账单行去来源、待确认筛选下「全部确认」。

### B3 首页「待处理」、周期账单页

## 第三批（App：简约）

### C1 资产 / 财富 / 板块详情
### C2 分析 / 我的 / 自动记账 / 规则表单 / 预算
### C3 新建表单、导入、备份、服务器、关于、账户、错误与空态、间距、版本号

## 第四批（收尾）

- `cd server && npm test`；`cd app && flutter analyze && TZ=UTC flutter test`。
- 隔离实例上手机 / 桌面 / 深色截图对比；真点一遍记一笔、确认、改类别、导入、预算、周期账单、备份。
- 一个前台子代理审查整个 diff，确认的缺陷修掉。
- CHANGELOG、DESIGN、README（中文）。
