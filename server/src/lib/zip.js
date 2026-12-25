'use strict';

// 只读的 ZIP，零依赖：xlsx 就是 ZIP 包着几份 XML；支付宝、微信发到邮箱的账单也是 ZIP，还带密码。
// 输入是用户上传的任意字节：畸形一律 400，解压有总额度，挡住 zip 炸弹。
//
//   const zip = openZip(buf, { password })
//   zip.names                      → 里面的文件（不含目录）
//   zip.has(name) / zip.read(name) → Buffer
//
// 加密认两种：传统的 ZipCrypto（微信账单包）和 WinZip AES。没给密码 → 400 zip_password_required，
// 不对 → 400 zip_password_wrong。密码只在这次请求里用，不落库、不进日志。

const crypto = require('node:crypto');
const zlib = require('node:zlib');

const { HttpError } = require('./router');

const MAX_UNZIPPED = 50 * 1024 * 1024;
const MAX_ENTRIES = 10000;
const METHOD_AES = 99;
const EXTRA_AES = 0x9901;

const unsupported = (message) => new HttpError(400, 'unsupported_file', message);
const broken = () => unsupported('文件不完整或已损坏');
const tooLarge = () => unsupported('文件解压后超过 50MB');
const wrongPassword = () => new HttpError(400, 'zip_password_wrong', '密码不对，再核对一下');

const isZip = (buf) => buf.length >= 4 && buf.readUInt32LE(0) === 0x04034b50;

function readDirectory(buf) {
  const min = Math.max(0, buf.length - 22 - 65535);
  let eocd = -1;
  for (let p = buf.length - 22; p >= min; p--) {
    if (buf.readUInt32LE(p) === 0x06054b50) {
      eocd = p;
      break;
    }
  }
  if (eocd < 0) throw broken();
  const count = buf.readUInt16LE(eocd + 10);
  const cdSize = buf.readUInt32LE(eocd + 12);
  const cdOffset = buf.readUInt32LE(eocd + 16);
  if (count === 0xffff || cdOffset === 0xffffffff) throw unsupported('不支持 ZIP64 格式的文件');
  if (cdOffset + cdSize > buf.length || count > MAX_ENTRIES) throw broken();

  const entries = [];
  let p = cdOffset;
  for (let i = 0; i < count; i++) {
    if (p + 46 > cdOffset + cdSize || buf.readUInt32LE(p) !== 0x02014b50) throw broken();
    const nameEnd = p + 46 + buf.readUInt16LE(p + 28);
    const extraEnd = nameEnd + buf.readUInt16LE(p + 30);
    if (extraEnd > buf.length) throw broken();
    entries.push({
      name: buf.toString('utf8', p + 46, nameEnd),
      flags: buf.readUInt16LE(p + 8),
      method: buf.readUInt16LE(p + 10),
      time: buf.readUInt16LE(p + 12),
      crc: buf.readUInt32LE(p + 16),
      compSize: buf.readUInt32LE(p + 20),
      offset: buf.readUInt32LE(p + 42),
      extra: buf.subarray(nameEnd, extraEnd),
    });
    p = extraEnd + buf.readUInt16LE(p + 32);
  }
  return entries;
}

/** 压缩过的那一段原始字节：本地头里的名字和扩展字段可以和中央目录不一样长，要按本地头的来跳。 */
function rawBytes(buf, entry) {
  const off = entry.offset;
  if (off + 30 > buf.length || buf.readUInt32LE(off) !== 0x04034b50) throw broken();
  const start = off + 30 + buf.readUInt16LE(off + 26) + buf.readUInt16LE(off + 28);
  const end = start + entry.compSize;
  if (end > buf.length) throw broken();
  return buf.subarray(start, end);
}

/**
 * `budget.left` 是整包剩余的解压额度：中央目录里声明的大小可以撒谎，额度不会。
 * `corrupt`：解压不动时抛什么 —— 用密码解出来的，多半是密码不对。
 */
function inflate(data, method, budget, corrupt = broken) {
  if (budget.left <= 0) throw tooLarge();
  let out;
  if (method === 0) {
    out = data;
  } else if (method === 8) {
    try {
      out = zlib.inflateRawSync(data, { maxOutputLength: budget.left });
    } catch (e) {
      throw e?.code === 'ERR_BUFFER_TOO_LARGE' ? tooLarge() : corrupt();
    }
  } else {
    throw unsupported('文件用了不支持的压缩方式');
  }
  if (out.length > budget.left) throw tooLarge();
  budget.left -= out.length;
  return out;
}

// ── 解密 ─────────────────────────────────────────────────────────────────

let crcTable = null;

function crcBytes() {
  crcTable ??= Int32Array.from({ length: 256 }, (_, n) => {
    let c = n;
    for (let k = 0; k < 8; k++) c = c & 1 ? (c >>> 1) ^ 0xedb88320 : c >>> 1;
    return c;
  });
  return crcTable;
}

/**
 * 传统 ZipCrypto。前 12 字节是加密头，解出来的最后一个字节要对上 `check`；
 * 这一关有 1/256 的错密码能混过去，所以调用方解压完还要核对 CRC。
 */
function zipCrypto(data, password, check) {
  if (data.length < 12) throw broken();
  const table = crcBytes();
  let k0 = 0x12345678;
  let k1 = 0x23456789;
  let k2 = 0x34567890;
  const update = (b) => {
    k0 = table[(k0 ^ b) & 0xff] ^ (k0 >>> 8);
    k1 = (Math.imul(k1 + (k0 & 0xff), 134775813) + 1) | 0;
    k2 = table[(k2 ^ (k1 >>> 24)) & 0xff] ^ (k2 >>> 8);
  };
  for (const b of Buffer.from(password, 'utf8')) update(b);
  const out = Buffer.allocUnsafe(data.length);
  for (let i = 0; i < data.length; i++) {
    const t = (k2 | 2) & 0xffff;
    const plain = data[i] ^ ((Math.imul(t, t ^ 1) >>> 8) & 0xff);
    out[i] = plain;
    update(plain);
    if (i === 11 && plain !== check) throw wrongPassword();
  }
  return out.subarray(12);
}

/** 扩展字段是一串「id u16、长度 u16、内容」。 */
function extraField(extra, id) {
  for (let p = 0; p + 4 <= extra.length; ) {
    const end = p + 4 + extra.readUInt16LE(p + 2);
    if (extra.readUInt16LE(p) === id) return extra.subarray(p + 4, end);
    p = end;
  }
  return null;
}

/** WinZip AES：盐 + 2 字节密码校验 + 密文 + 10 字节 HMAC。扩展字段里记着密钥长度和真正的压缩方式。 */
function winzipAes(data, password, strength) {
  const keyLen = [0, 16, 24, 32][strength];
  if (!keyLen) throw broken();
  const saltLen = keyLen / 2;
  if (data.length < saltLen + 12) throw broken();
  const derived = crypto.pbkdf2Sync(password, data.subarray(0, saltLen), 1000, keyLen * 2 + 2, 'sha1');
  if (!derived.subarray(keyLen * 2).equals(data.subarray(saltLen, saltLen + 2))) throw wrongPassword();

  const body = data.subarray(saltLen + 2, data.length - 10);
  const mac = crypto.createHmac('sha1', derived.subarray(keyLen, keyLen * 2)).update(body).digest();
  if (!mac.subarray(0, 10).equals(data.subarray(data.length - 10))) throw broken();

  // 计数块是小端、从 1 起，Node 的 aes-ctr 只会大端：拿 ECB 加密计数块，自己异或。
  const counters = Buffer.alloc(Math.ceil(body.length / 16) * 16);
  for (let i = 0; i < counters.length; i += 16) counters.writeUInt32LE(i / 16 + 1, i);
  const cipher = crypto.createCipheriv(`aes-${keyLen * 8}-ecb`, derived.subarray(0, keyLen), null);
  cipher.setAutoPadding(false);
  const stream = cipher.update(counters);
  const out = Buffer.allocUnsafe(body.length);
  for (let i = 0; i < body.length; i++) out[i] = body[i] ^ stream[i];
  return out;
}

function readEncrypted(data, entry, password, budget) {
  // 0x40 是 PKWARE 的「强加密」，几乎没人用。
  if (entry.flags & 0x40) throw unsupported('认不出这种加密方式：先解压，再导入里面的表格');
  if (!password) throw new HttpError(400, 'zip_password_required', '这个压缩包有密码');

  if (entry.method === METHOD_AES) {
    const aes = extraField(entry.extra, EXTRA_AES);
    if (!aes || aes.length < 7) throw broken();
    return inflate(winzipAes(data, password, aes[4]), aes.readUInt16LE(5), budget);
  }

  // 边写边压的包（flags 第 3 位）写加密头时还不知道 CRC，拿修改时间当校验。
  const plain = zipCrypto(data, password, entry.flags & 8 ? entry.time >>> 8 : entry.crc >>> 24);
  const out = inflate(plain, entry.method, budget, wrongPassword);
  if (zlib.crc32(out) !== entry.crc) throw wrongPassword();
  return out;
}

/**
 * @param {Buffer} buf
 * @param {{password?: string|null, budget?: {left: number}}} [opts] budget：压缩包里还有 xlsx 时，两层共用一份解压额度
 */
function openZip(buf, { password = null, budget = { left: MAX_UNZIPPED } } = {}) {
  const entries = readDirectory(buf).filter((e) => !e.name.endsWith('/'));
  const byName = new Map(entries.map((e) => [e.name, e]));
  return {
    budget,
    names: entries.map((e) => e.name),
    has: (name) => byName.has(name),
    read(name) {
      const entry = byName.get(name);
      const data = rawBytes(buf, entry);
      return entry.flags & 1 ? readEncrypted(data, entry, password, budget) : inflate(data, entry.method, budget);
    },
  };
}

module.exports = { isZip, openZip };
