'use strict';

// Regenerate `test/fixtures/merchant_golden.json`:
//
//   node scripts/gen-merchant-golden.js
//
// The fixture keeps `merchantOf` (`src/lib/subscription_detect.js`) and `merchantNameOf`
// (`app/lib/capture/merchant_memory.dart`) in step: the server builds the merchant memory under
// these keys, and the app looks a payee up by the key it computes itself. If the two drift apart
// nothing crashes — the memory just silently stops matching — so both sides replay this file.
// `shop` is whether it names a shop at all (`shopOf` / `isNoticeLabel`).
//
// Zero dependencies, deterministic: same inputs → byte-identical output.

const fs = require('node:fs');
const path = require('node:path');

const { merchantOf, shopOf } = require('../src/lib/subscription_detect');

const OUT = path.join(__dirname, '..', 'test', 'fixtures', 'merchant_golden.json');

const RAW = [
  // ── payment channel prefixes ──────────────────────────────────────────
  '财付通-中国移动通信集团上海有限公司',
  '支付宝 - 淘宝',
  '微信支付（爱奇艺）',
  '美团支付:支付宝-肯德基', // two layers
  '云闪付·全家便利店',
  '微信读书', // starts with 微信 but is not a prefix
  // ── a payment channel or a kind of notice, not a shop ─────────────────
  '支付宝',
  '支付宝(中国)网络技术有限公司',
  '财付通支付科技有限公司',
  '快捷支付',
  '微信转账',
  '交易提醒',
  '微信支付凭证',
  '账户变动通知',
  '收款助手',
  // ── … and shops that only look like one ───────────────────────────────
  '京东',
  '美团',
  '抖音生活服务',
  '中国移动服务中心',
  '微信读书会员',
  // ── card tails, order numbers ─────────────────────────────────────────
  '招商银行 房贷 20261205',
  '爱奇艺 202609051234567',
  '7-Eleven 便利店', // short digits stay
  // ── width, case, punctuation ──────────────────────────────────────────
  'ＡＰＰＬＥ．ＣＯＭ／ＢＩＬＬ',
  "McDonald's",
  '腾讯视频）',
  '「（爱奇艺）」',
  '  盒马鲜生　　(浦东店)  ',
  'Costco开市客（闵行）',
  // ── nothing left ──────────────────────────────────────────────────────
  '',
  '   ',
  '。。。',
  '12345678',
  // ── over the 40-char cap ──────────────────────────────────────────────
  '上海市浦东新区世纪大道一百号环球金融中心地下二层美食广场某某餐饮管理有限公司第三分店外卖窗口甲',
];

const cases = RAW.map((raw) => {
  const m = merchantOf({ merchant: raw });
  return { raw, key: m ? m.key : null, label: m ? m.label : null, shop: !!shopOf({ merchant: raw }) };
});

fs.writeFileSync(OUT, `${JSON.stringify({ cases }, null, 2)}\n`);
console.log(`wrote ${cases.length} cases → ${path.relative(process.cwd(), OUT)}`);
