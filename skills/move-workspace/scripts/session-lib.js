// 会话日志公共 Node 逻辑：inspect.ps1 / rebuild-header.ps1 / patch-workspace.ps1 共用。
// 由 scripts/common.ps1 的 Invoke-MwkNode 通过环境变量 MWK_LIB 指向本文件。
'use strict';

const fs = require('node:fs');
const path = require('node:path');
const zlib = require('node:zlib');
const crypto = require('node:crypto');

const ZSTD_MAGIC = 0xFD2FB528;
const CHECKSUM_OPTS = { params: { [zlib.constants.ZSTD_c_checksumFlag]: 1 } };

// 扫描拼接的 zstd 帧边界（不解压）。
// 与 DSH 的 scanZstdFrames 对齐：文件末尾被截断的最后一帧不算错误，返回它的起点 tornStart。
function scanFrames(buf) {
  const frames = [];
  let off = 0;
  while (off < buf.length) {
    const start = off;
    if (buf.length - off < 4) return { frames, tornStart: start };
    if (buf.readUInt32LE(off) !== ZSTD_MAGIC) throw new Error('帧魔数错误@' + off);
    off += 4;
    if (off === buf.length) return { frames, tornStart: start };
    const d = buf.readUInt8(off); off++;
    if ((d & 0x18) !== 0) throw new Error('保留位被占用');
    const csf = d >>> 6, ss = (d & 0x20) !== 0, ck = (d & 0x04) !== 0, df = d & 0x03;
    const db = df === 3 ? 4 : df;
    const csb = csf === 0 ? (ss ? 1 : 0) : 1 << csf;
    const rem = (ss ? 0 : 1) + db + csb;
    if (buf.length - off < rem) return { frames, tornStart: start };
    off += rem;
    for (;;) {
      if (buf.length - off < 3) return { frames, tornStart: start };
      const bh = buf.readUIntLE(off, 3); off += 3;
      const last = (bh & 1) !== 0, bt = (bh >>> 1) & 0x03, bs = bh >>> 3;
      if (bt === 3) throw new Error('保留块类型');
      const pb = bt === 1 ? 1 : bs;
      if (buf.length - off < pb) return { frames, tornStart: start };
      off += pb;
      if (last) break;
    }
    if (ck) { if (buf.length - off < 4) return { frames, tornStart: start }; off += 4; }
    frames.push({ start, end: off });
  }
  return { frames };
}

// 取数值最大的 generation 日志（DSH 语义）。
// 返回 null=没有日志；uncompressed:true=只有未压缩 jsonl（调用方决定怎么处理）。
function pickLog(sdir) {
  const files = fs.readdirSync(sdir);
  const zs = [];
  for (const f of files) {
    const m = /^session(?:\.v(\d+))?\.jsonl\.zstd$/.exec(f);
    if (m) zs.push({ file: f, version: m[1] === undefined ? 0 : Number(m[1]) });
  }
  if (zs.length === 0) {
    const plain = files.find(f => /^session(?:\.v\d+)?\.jsonl$/.test(f));
    if (plain) return { file: plain, version: null, uncompressed: true };
    return null;
  }
  zs.sort((a, b) => b.version - a.version);
  return { file: zs[0].file, version: zs[0].version, others: zs.slice(1).map(x => x.file) };
}

// cwd → 分桶目录名。规则见 references/format.md。
function projectKey(cwd) {
  let readable = '', sepRun = false;
  for (let i = 0; i < cwd.length; i++) {
    const ch = cwd[i], code = cwd.charCodeAt(i);
    if (ch === '/' || ch === '\\' || ch === ':') { if (!sepRun) readable += '-'; sepRun = true; }
    else if (ch !== '~' && /^[A-Za-z0-9._-]$/.test(ch)) { readable += ch; sepRun = false; }
    else { readable += '~' + code.toString(16).toUpperCase().padStart(4, '0'); sepRun = false; }
  }
  const slug = readable.replace(/^-+/, '') || 'root';
  return '--' + slug.slice(0, 251) + '--';
}

function sha(buf) {
  return crypto.createHash('sha256').update(buf).digest('hex');
}

// 目录 fsync（rename 之后尽量落盘）。
// Windows 不允许对目录 fsync（实测 EPERM），返回 false，不抛错。
function fsyncDirBestEffort(dirName) {
  if (process.platform === 'win32') return false;
  try {
    const fh = fs.openSync(dirName, 'r');
    try { fs.fsyncSync(fh); } finally { fs.closeSync(fh); }
    return true;
  } catch (e) { return false; }
}

// 原子写：写临时文件 → fsync → 长度校验 → rename → 尽力 fsync 目录。
// data 可以是 Buffer 或字符串（字符串按 UTF-8 写）。
function writeAtomic(target, data) {
  const buf = Buffer.isBuffer(data) ? data : Buffer.from(String(data), 'utf8');
  const tmp = target + '.tmp-' + crypto.randomBytes(6).toString('hex');
  try {
    const fh = fs.openSync(tmp, 'w');
    try { fs.writeSync(fh, buf); fs.fsyncSync(fh); } finally { fs.closeSync(fh); }
    const chk = fs.readFileSync(tmp);
    if (chk.length !== buf.length) throw new Error('临时文件长度异常');
    fs.renameSync(tmp, target);
    fsyncDirBestEffort(path.dirname(target));
  } catch (err) { try { fs.unlinkSync(tmp); } catch {} throw err; }
}

module.exports = { ZSTD_MAGIC, CHECKSUM_OPTS, scanFrames, pickLog, projectKey, sha, fsyncDirBestEffort, writeAtomic };
