// #69 文件互传 · 隔离冒烟测试（临时 cwd + 临时端口，不碰生产 messages_data / 3000 端口）
//
// 运行：node scripts/test_file_transfer.mjs
//
// 做法：用 tsx loader 在临时目录里起真实的 server.ts（cwd=临时目录，所以
// messages_data / messages_media / .secrets 全落在临时目录里），通过 HTTP + WebSocket
// 走真实路由；鉴权槽位直接写临时库的 kv(active_sessions)。
import assert from 'node:assert/strict';
import crypto from 'node:crypto';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import net from 'node:net';
import { spawn } from 'node:child_process';
import { fileURLToPath, pathToFileURL } from 'node:url';
import { DatabaseSync } from 'node:sqlite';
import WebSocket from 'ws';

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const REPO = path.resolve(__dirname, '..');
const SERVER_TS = path.join(REPO, 'server.ts');
const TSX_LOADER = pathToFileURL(path.join(REPO, 'node_modules', 'tsx', 'dist', 'loader.mjs')).href;

const CHUNK = 8 * 1024 * 1024;
const MAX_BYTES = 10 * 1024 * 1024 * 1024;

let pass = 0;
let fail = 0;
function check(name, cond, detail = '') {
  if (cond) {
    pass++;
    console.log(`PASS ${name}`);
  } else {
    fail++;
    console.error(`FAIL ${name} ${detail}`);
  }
}

function getFreePort() {
  return new Promise((resolve, reject) => {
    const s = net.createServer();
    s.on('error', reject);
    s.listen(0, '127.0.0.1', () => {
      const port = s.address().port;
      s.close(() => resolve(port));
    });
  });
}

async function startServer(cwd, port, extraEnv = {}) {
  const child = spawn(process.execPath, ['--import', TSX_LOADER, SERVER_TS], {
    cwd,
    env: {
      ...process.env,
      PORT: String(port),
      NODE_ENV: 'production',
      // 隔离测试：不加载仓库 .env（cwd 是临时目录，dotenv 读不到），也清掉可能继承的保留期变量
      MESSAGE_RETENTION_DAYS: '180',
      MEDIA_RETENTION_DAYS: '90',
      ...extraEnv,
    },
    stdio: ['ignore', 'pipe', 'pipe'],
    windowsHide: true,
  });
  let logs = '';
  child.stdout.on('data', (d) => { logs += d.toString(); });
  child.stderr.on('data', (d) => { logs += d.toString(); });
  const base = `http://127.0.0.1:${port}`;
  const deadline = Date.now() + 90_000;
  let up = false;
  while (Date.now() < deadline) {
    if (child.exitCode != null) throw new Error(`server exited early (${child.exitCode}):\n${logs}`);
    try {
      const r = await fetch(`${base}/api/health`);
      if (r.ok) { up = true; break; }
    } catch { /* not ready yet */ }
    await new Promise((r) => setTimeout(r, 250));
  }
  if (!up) {
    try { child.kill(); } catch { /* ignore */ }
    throw new Error(`server did not start in time:\n${logs}`);
  }
  return {
    child,
    base,
    port,
    logs: () => logs,
    async stop() {
      if (child.exitCode != null) return;
      child.kill();
      const end = Date.now() + 5000;
      while (child.exitCode == null && Date.now() < end) await new Promise((r) => setTimeout(r, 100));
      if (child.exitCode == null) { try { child.kill('SIGKILL'); } catch { /* ignore */ } }
      await new Promise((r) => setTimeout(r, 200));
    },
  };
}

const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

async function main() {
  const tmpRoot = fs.mkdtempSync(path.join(os.tmpdir(), 'lxai-ft-test-'));
  const aliceDir = path.join(tmpRoot, 'messages_data', 'file_transfers', 'alice');
  const tmpPartsDir = path.join(tmpRoot, 'messages_data', 'file_transfers', '.tmp');
  const dbFile = path.join(tmpRoot, 'messages_data', 'lxai.db');
  let srv = null;
  let srv2 = null;
  let ws = null;

  try {
    const port1 = await getFreePort();
    srv = await startServer(tmpRoot, port1, { RETENTION_SWEEP_INITIAL_DELAY_MS: '1500' });
    const base = srv.base;

    // 等启动日志里的保留期口径
    check('startup log mentions file transfer retention 90 days', /文件互传 90 天/.test(srv.logs()), srv.logs().slice(0, 800));
    check('file_transfers dir + .tmp created on startup',
      fs.existsSync(aliceDir.replace(/alice$/, '')) && fs.existsSync(tmpPartsDir));

    // ── 种子：active_sessions 槽位（直接写临时库 kv 表）──
    const ALICE_MOBILE = '11111111-1111-4111-8111-111111111111';
    const ALICE_DESKTOP = '22222222-2222-4222-8222-222222222222';
    const BOB_MOBILE = '33333333-3333-4333-8333-333333333333';
    const now0 = Date.now();
    const seed = new DatabaseSync(dbFile);
    seed.exec('PRAGMA busy_timeout = 5000');
    seed.prepare('INSERT OR REPLACE INTO kv (key, data, updated_at) VALUES (?, ?, ?)').run(
      'active_sessions',
      JSON.stringify({
        alice: {
          mobile: { clientSessionId: ALICE_MOBILE, lastActive: now0, loginTime: now0 },
          desktop: { clientSessionId: ALICE_DESKTOP, lastActive: now0, loginTime: now0 },
        },
        bob: { mobile: { clientSessionId: BOB_MOBILE, lastActive: now0, loginTime: now0 } },
      }),
      now0,
    );
    seed.close(); // Windows 上不关连接会占住 lxai.db，测试结束删临时目录会失败
    const dbQuery = (sql, ...args) => {
      const d = new DatabaseSync(dbFile);
      d.exec('PRAGMA busy_timeout = 5000');
      try { return d.prepare(sql).all(...args); } finally { d.close(); }
    };
    const dbRun = (sql, ...args) => {
      const d = new DatabaseSync(dbFile);
      d.exec('PRAGMA busy_timeout = 5000');
      try { return d.prepare(sql).run(...args); } finally { d.close(); }
    };

    const aliceHeaders = (extra = {}) => ({
      'x-user-id': 'alice',
      'x-client-session-id': ALICE_MOBILE,
      'x-device-type': 'mobile',
      ...extra,
    });
    const bobHeaders = (extra = {}) => ({
      'x-user-id': 'bob',
      'x-client-session-id': BOB_MOBILE,
      'x-device-type': 'mobile',
      ...extra,
    });
    const reqJson = async (method, urlPath, { headers = {}, body } = {}) => {
      const r = await fetch(base + urlPath, {
        method,
        headers: { ...(body !== undefined ? { 'Content-Type': 'application/json' } : {}), ...headers },
        body: body !== undefined ? JSON.stringify(body) : undefined,
      });
      let json = null;
      try { json = await r.json(); } catch { /* no body */ }
      return { status: r.status, json, headers: r.headers };
    };
    const initTransfer = (headers, body) => reqJson('POST', '/api/files/transfers/upload/init', { headers, body });
    const putChunk = async (headers, uploadId, index, buf) => {
      const r = await fetch(`${base}/api/files/transfers/upload/${uploadId}/chunk/${index}`, {
        method: 'PUT',
        headers: { ...headers, 'Content-Type': 'application/octet-stream' },
        body: buf,
      });
      let json = null;
      try { json = await r.json(); } catch { /* ignore */ }
      return { status: r.status, json };
    };
    const getUpload = (headers, uploadId) => reqJson('GET', `/api/files/transfers/upload/${uploadId}`, { headers });
    const completeUpload = (headers, uploadId) =>
      reqJson('POST', `/api/files/transfers/upload/${uploadId}/complete`, { headers, body: {} });
    const listTransfers = (headers, query = '') => reqJson('GET', `/api/files/transfers${query}`, { headers });

    // ============================================================ 1. 鉴权失败
    {
      const r1 = await listTransfers({});
      check('no credentials -> 403 IDENTITY_REQUIRED', r1.status === 403 && r1.json?.code === 'IDENTITY_REQUIRED', JSON.stringify(r1));
      const r2 = await listTransfers({ 'x-user-id': 'alice' });
      check('missing session id -> 403 SESSION_ID_REQUIRED', r2.status === 403 && r2.json?.code === 'SESSION_ID_REQUIRED', JSON.stringify(r2));
      const r3 = await listTransfers({ 'x-user-id': 'alice', 'x-client-session-id': '00000000-0000-4000-8000-000000000000', 'x-device-type': 'mobile' });
      check('bogus session id -> 401 FORCE_LOGOUT SESSION_INVALID', r3.status === 401 && r3.json?.error === 'FORCE_LOGOUT' && r3.json?.code === 'SESSION_INVALID', JSON.stringify(r3));
      const r4 = await listTransfers({ 'x-user-id': 'alice', 'x-client-session-id': BOB_MOBILE, 'x-device-type': 'mobile' });
      check('bob session claiming alice -> 401 FORCE_LOGOUT', r4.status === 401 && r4.json?.error === 'FORCE_LOGOUT', JSON.stringify(r4));
      const r5 = await initTransfer({}, { fileName: 'a.txt', size: 1 });
      check('init without auth -> 403', r5.status === 403, JSON.stringify(r5));
      const r6 = await putChunk({}, 'a'.repeat(32), 0, Buffer.from('x'));
      check('chunk without auth -> 403', r6.status === 403, JSON.stringify(r6));
      const r7 = await reqJson('GET', `/api/files/transfers/${'a'.repeat(32)}/download`, {});
      check('download without auth -> 403', r7.status === 403, JSON.stringify(r7));
    }

    // ============================================================ 2. init 校验
    {
      const big = await initTransfer(aliceHeaders(), { fileName: 'huge.bin', size: MAX_BYTES + 1 });
      check('>10GB rejected 413 FILE_TOO_LARGE', big.status === 413 && big.json?.code === 'FILE_TOO_LARGE', JSON.stringify(big));
      const zero = await initTransfer(aliceHeaders(), { fileName: 'z.bin', size: 0 });
      check('size 0 rejected 400 INVALID_SIZE', zero.status === 400 && zero.json?.code === 'INVALID_SIZE', JSON.stringify(zero));
      const flt = await initTransfer(aliceHeaders(), { fileName: 'f.bin', size: 1.5 });
      check('non-integer size rejected 400 INVALID_SIZE', flt.status === 400 && flt.json?.code === 'INVALID_SIZE', JSON.stringify(flt));
      const dotdot = await initTransfer(aliceHeaders(), { fileName: '..', size: 5 });
      check('fileName ".." rejected 400 INVALID_FILE_NAME', dotdot.status === 400 && dotdot.json?.code === 'INVALID_FILE_NAME', JSON.stringify(dotdot));
      const badSha = await initTransfer(aliceHeaders(), { fileName: 'a.bin', size: 5, sha256: 'not-a-sha' });
      check('bad sha256 rejected 400 INVALID_SHA256', badSha.status === 400 && badSha.json?.code === 'INVALID_SHA256', JSON.stringify(badSha));

      // 边界：正好 10GB 可以 init（只建记录+空临时目录，不真的传 10GB）
      const exact = await initTransfer(aliceHeaders(), { fileName: 'exact10g.bin', size: MAX_BYTES });
      check('exactly 10GB init accepted', exact.status === 200 && exact.json?.totalChunks === MAX_BYTES / CHUNK, JSON.stringify(exact));
      if (exact.status === 200) {
        const del = await reqJson('DELETE', `/api/files/transfers/${exact.json.transferId}`, { headers: aliceHeaders() });
        check('delete uploading transfer removes temp dir', del.status === 200 && !fs.existsSync(path.join(tmpPartsDir, exact.json.uploadId)));
      }
    }

    // ============================================================ 3. 分片上传全流程
    const data = crypto.randomBytes(2 * CHUNK + 12345);
    const sha = crypto.createHash('sha256').update(data).digest('hex');
    const c0 = data.subarray(0, CHUNK);
    const c1 = data.subarray(CHUNK, 2 * CHUNK);
    const c2 = data.subarray(2 * CHUNK);
    const rawName = '../../测试 文件 "quoted".txt';
    const cleanName = '测试 文件 "quoted".txt';
    let mainId = '';
    let mainStored = '';
    {
      const init = await initTransfer(aliceHeaders(), {
        fileName: rawName,
        size: data.length,
        mime: 'application/x-test; charset=utf-8',
        sha256: sha.toUpperCase(),
        sourceDevice: 'phone',
      });
      const j = init.json;
      mainId = j?.transferId || '';
      check('init 200 with uploadId === transferId (32 hex)', init.status === 200 && /^[0-9a-f]{32}$/.test(j.uploadId) && j.uploadId === j.transferId, JSON.stringify(init));
      check('init returns chunkSize 8MiB + totalChunks 3', j.chunkSize === CHUNK && j.totalChunks === 3, JSON.stringify(j));
      check('path-traversal fileName sanitized to basename', j.fileName === cleanName && !j.fileName.includes('..') && !j.fileName.includes('/') && !j.fileName.includes('\\'), JSON.stringify(j));
      check('mime sanitized (params stripped) + sha256 lowercased', j.mime === 'application/x-test' && j.sha256 === sha, JSON.stringify(j));
      const rows = dbQuery('SELECT * FROM file_transfers WHERE id = ?', mainId);
      mainStored = rows[0]?.stored_name || '';
      check('stored_name is random 32 hex, unrelated to original name', /^[0-9a-f]{32}$/.test(mainStored) && mainStored !== mainId, mainStored);
      check('no final file written before complete', fs.existsSync(aliceDir) && fs.readdirSync(aliceDir).length === 0, JSON.stringify(fs.readdirSync(aliceDir)));
      check('temp chunk dir created', fs.existsSync(path.join(tmpPartsDir, mainId)));

      const dlNotReady = await reqJson('GET', `/api/files/transfers/${mainId}/download`, { headers: aliceHeaders() });
      check('downloading uploading record -> 409 NOT_READY', dlNotReady.status === 409 && dlNotReady.json?.code === 'NOT_READY', JSON.stringify(dlNotReady));

      const badCt = await fetch(`${base}/api/files/transfers/upload/${mainId}/chunk/0`, {
        method: 'PUT',
        headers: { ...aliceHeaders(), 'Content-Type': 'application/json' },
        body: JSON.stringify({ chunk: 'AAAA' }),
      });
      const badCtJson = await badCt.json().catch(() => null);
      check('chunk with JSON content-type -> 415 BAD_CONTENT_TYPE', badCt.status === 415 && badCtJson?.code === 'BAD_CONTENT_TYPE', `${badCt.status} ${JSON.stringify(badCtJson)}`);

      const badIdx = await putChunk(aliceHeaders(), mainId, 3, Buffer.alloc(10));
      check('chunk index out of range -> 400 CHUNK_INDEX_OUT_OF_RANGE', badIdx.status === 400 && badIdx.json?.code === 'CHUNK_INDEX_OUT_OF_RANGE', JSON.stringify(badIdx));

      const trav = await fetch(`${base}/api/files/transfers/upload/${encodeURIComponent('../../x')}/chunk/0`, {
        method: 'PUT',
        headers: { ...aliceHeaders(), 'Content-Type': 'application/octet-stream' },
        body: Buffer.from('x'),
      });
      check('uploadId path traversal rejected 400', trav.status === 400, `status=${trav.status}`);

      const small = await putChunk(aliceHeaders(), mainId, 0, Buffer.alloc(100));
      check('short chunk -> 400 CHUNK_SIZE_MISMATCH', small.status === 400 && small.json?.code === 'CHUNK_SIZE_MISMATCH', JSON.stringify(small));
      const tooBig = await putChunk(aliceHeaders(), mainId, 0, Buffer.alloc(CHUNK + 10));
      check('oversized chunk -> 413 CHUNK_TOO_LARGE', tooBig.status === 413 && tooBig.json?.code === 'CHUNK_TOO_LARGE', JSON.stringify(tooBig));

      const up0 = await putChunk(aliceHeaders(), mainId, 0, c0);
      check('chunk 0 accepted', up0.status === 200 && up0.json?.receivedChunks === 1 && up0.json?.complete === false, JSON.stringify(up0));
      const up2 = await putChunk(aliceHeaders(), mainId, 2, c2);
      check('chunk 2 (last, short) accepted', up2.status === 200 && up2.json?.receivedChunks === 2 && up2.json?.bytesReceived === c2.length, JSON.stringify(up2));

      const st = await getUpload(aliceHeaders(), mainId);
      check('upload status lists received [0,2] / missing [1]',
        st.status === 200 && JSON.stringify(st.json.receivedChunks) === '[0,2]' && JSON.stringify(st.json.missingChunks) === '[1]' && st.json.corruptChunks.length === 0,
        JSON.stringify(st));
      check('upload status receivedBytes matches', st.json.receivedBytes === c0.length + c2.length, JSON.stringify(st.json));

      // 幂等重传同 index
      const up0again = await putChunk(aliceHeaders(), mainId, 0, c0);
      const st2 = await getUpload(aliceHeaders(), mainId);
      check('idempotent re-upload of chunk 0 keeps [0,2]', up0again.status === 200 && JSON.stringify(st2.json.receivedChunks) === '[0,2]' && JSON.stringify(st2.json.missingChunks) === '[1]', JSON.stringify(st2));

      // 重传同 index 覆盖成坏数据 → complete 必须 422 SHA256_MISMATCH，且不留正式文件/合并残片
      const corrupted = Buffer.from(c0);
      corrupted[123] ^= 0xff;
      const upBad = await putChunk(aliceHeaders(), mainId, 0, corrupted);
      check('overwrite chunk 0 with corrupted bytes accepted (overwrite semantics)', upBad.status === 200, JSON.stringify(upBad));
      const inc = await completeUpload(aliceHeaders(), mainId);
      check('complete with missing chunk 1 -> 409 INCOMPLETE_UPLOAD missing [1]', inc.status === 409 && inc.json?.code === 'INCOMPLETE_UPLOAD' && JSON.stringify(inc.json?.missingChunks) === '[1]', JSON.stringify(inc));
      const up1 = await putChunk(aliceHeaders(), mainId, 1, c1);
      check('chunk 1 accepted (complete=true)', up1.status === 200 && up1.json?.complete === true, JSON.stringify(up1));
      const badComplete = await completeUpload(aliceHeaders(), mainId);
      check('sha256 mismatch -> 422 SHA256_MISMATCH', badComplete.status === 422 && badComplete.json?.code === 'SHA256_MISMATCH' && badComplete.json?.expectedSha256 === sha && badComplete.json?.actualSha256 !== sha, JSON.stringify(badComplete));
      const afterBad = await getUpload(aliceHeaders(), mainId);
      check('after sha mismatch: still uploading, parts retained, no final/.assembling file',
        afterBad.json?.status === 'uploading' && afterBad.json?.missingChunks?.length === 0 && fs.readdirSync(aliceDir).length === 0 && fs.existsSync(path.join(tmpPartsDir, mainId, '0.part')),
        JSON.stringify(afterBad.json) + ' dir=' + JSON.stringify(fs.readdirSync(aliceDir)));

      // 修回正确分片 0 → complete 成功
      const upFix = await putChunk(aliceHeaders(), mainId, 0, c0);
      check('re-upload correct chunk 0', upFix.status === 200, JSON.stringify(upFix));
      const done = await completeUpload(aliceHeaders(), mainId);
      check('complete 200 -> ready with sha256 + downloadUrl',
        done.status === 200 && done.json?.transfer?.status === 'ready' && done.json?.transfer?.sha256 === sha &&
        typeof done.json?.transfer?.uploadedAt === 'number' && done.json?.transfer?.downloadUrl === `/api/files/transfers/${mainId}/download`,
        JSON.stringify(done));
      check('complete keeps display fileName', done.json?.transfer?.fileName === cleanName, JSON.stringify(done.json?.transfer));
      const finalPath = path.join(aliceDir, mainStored);
      const finalStat = fs.existsSync(finalPath) ? fs.statSync(finalPath) : null;
      const finalHash = finalStat ? crypto.createHash('sha256').update(fs.readFileSync(finalPath)).digest('hex') : '';
      check('merged final file exists at random stored_name with exact bytes', !!finalStat && finalStat.size === data.length && finalHash === sha, `size=${finalStat?.size}`);
      check('no file named after original fileName in storage dir', fs.readdirSync(aliceDir).length === 1 && fs.readdirSync(aliceDir)[0] === mainStored, JSON.stringify(fs.readdirSync(aliceDir)));
      check('temp chunk dir removed after complete', !fs.existsSync(path.join(tmpPartsDir, mainId)));
      const doneAgain = await completeUpload(aliceHeaders(), mainId);
      check('complete is idempotent (alreadyReady)', doneAgain.status === 200 && doneAgain.json?.alreadyReady === true, JSON.stringify(doneAgain));
    }

    // ============================================================ 4. 列表 / 分页 / 第二份文件
    let secondId = '';
    {
      const smallData = Buffer.from('hello'); // 5 bytes, 单分片，不传 sha256
      const init = await initTransfer(aliceHeaders(), { fileName: 'second.txt', size: smallData.length, mime: 'text/plain' });
      secondId = init.json?.transferId;
      check('second init without sha256 ok', init.status === 200 && init.json?.totalChunks === 1, JSON.stringify(init));
      await sleep(15); // 让 created_at 严格大于上一份（排序稳定）
      const up = await putChunk(aliceHeaders(), secondId, 0, smallData);
      check('single-chunk upload ok', up.status === 200 && up.json?.complete === true, JSON.stringify(up));
      const done = await completeUpload(aliceHeaders(), secondId);
      const expectSha = crypto.createHash('sha256').update(smallData).digest('hex');
      check('complete without provided sha256 still computes and stores sha256', done.status === 200 && done.json?.transfer?.sha256 === expectSha, JSON.stringify(done));

      const list = await listTransfers(aliceHeaders());
      check('list returns both transfers newest first with meta',
        list.status === 200 && list.json?.transfers?.length === 2 && list.json.transfers[0].id === secondId && list.json.transfers[1].id === mainId &&
        list.json.retentionDays === 90 && list.json.maxFileSize === MAX_BYTES && list.json.chunkSize === CHUNK && list.json.hasMore === false,
        JSON.stringify(list.json));
      const item = list.json.transfers[1];
      check('list item shape (no stored_name/user_id leaked)',
        item.fileName === cleanName && item.size === data.length && item.mime === 'application/x-test' && item.status === 'ready' &&
        !('stored_name' in item) && !('user_id' in item), JSON.stringify(item));

      const bobList = await listTransfers(bobHeaders());
      check('bob list is empty (account isolation)', bobList.status === 200 && bobList.json?.transfers?.length === 0, JSON.stringify(bobList));

      const page1 = await listTransfers(aliceHeaders(), '?limit=1');
      check('pagination page1: limit 1, hasMore true, nextBefore set',
        page1.status === 200 && page1.json.transfers.length === 1 && page1.json.transfers[0].id === secondId && page1.json.hasMore === true && /^\d+_[0-9a-f]{32}$/.test(page1.json.nextBefore || ''),
        JSON.stringify(page1.json));
      const page2 = await listTransfers(aliceHeaders(), `?limit=1&before=${encodeURIComponent(page1.json.nextBefore)}`);
      check('pagination page2: next item, no overlap, hasMore false',
        page2.status === 200 && page2.json.transfers.length === 1 && page2.json.transfers[0].id === mainId && page2.json.hasMore === false && page2.json.nextBefore === null,
        JSON.stringify(page2.json));
      const badCursor = await listTransfers(aliceHeaders(), '?before=nonsense');
      check('bad before cursor -> 400 BAD_CURSOR', badCursor.status === 400 && badCursor.json?.code === 'BAD_CURSOR', JSON.stringify(badCursor));
    }

    // ============================================================ 5. 下载 + Range + 跨账号
    {
      const full = await fetch(`${base}/api/files/transfers/${mainId}/download`, { headers: aliceHeaders() });
      const fullBuf = Buffer.from(await full.arrayBuffer());
      const cd = full.headers.get('content-disposition') || '';
      check('full download 200 with exact bytes + sha', full.status === 200 && fullBuf.length === data.length && crypto.createHash('sha256').update(fullBuf).digest('hex') === sha, `status=${full.status} len=${fullBuf.length}`);
      check('download headers: Content-Type / Accept-Ranges / Content-Length',
        full.headers.get('content-type') === 'application/x-test' && full.headers.get('accept-ranges') === 'bytes' && full.headers.get('content-length') === String(data.length),
        JSON.stringify([...full.headers.entries()]));
      const rfc = "filename*=UTF-8''" + encodeURIComponent(cleanName).replace(/['()*]/g, (c) => '%' + c.charCodeAt(0).toString(16).toUpperCase());
      check('Content-Disposition has RFC 5987 filename* + ASCII fallback',
        cd.includes(rfc) && /filename="[\x20-\x7e]+"/.test(cd) && !/[\r\n]/.test(cd), cd);

      const head = await fetch(`${base}/api/files/transfers/${mainId}/download`, { method: 'HEAD', headers: aliceHeaders() });
      check('HEAD download 200 with Content-Length', head.status === 200 && head.headers.get('content-length') === String(data.length), `status=${head.status}`);

      const r1 = await fetch(`${base}/api/files/transfers/${mainId}/download`, { headers: { ...aliceHeaders(), Range: 'bytes=0-99' } });
      const b1 = Buffer.from(await r1.arrayBuffer());
      check('Range bytes=0-99 -> 206 + Content-Range + exact 100 bytes',
        r1.status === 206 && r1.headers.get('content-range') === `bytes 0-99/${data.length}` && r1.headers.get('content-length') === '100' && b1.equals(data.subarray(0, 100)),
        `status=${r1.status} cr=${r1.headers.get('content-range')}`);

      const tailStart = data.length - 50;
      const r2 = await fetch(`${base}/api/files/transfers/${mainId}/download`, { headers: { ...aliceHeaders(), Range: `bytes=${tailStart}-` } });
      const b2 = Buffer.from(await r2.arrayBuffer());
      check('Range bytes=start- (tail) -> 206 + exact bytes',
        r2.status === 206 && r2.headers.get('content-range') === `bytes ${tailStart}-${data.length - 1}/${data.length}` && b2.equals(data.subarray(tailStart)),
        `status=${r2.status} cr=${r2.headers.get('content-range')}`);

      const r3 = await fetch(`${base}/api/files/transfers/${mainId}/download`, { headers: { ...aliceHeaders(), Range: 'bytes=-16' } });
      const b3 = Buffer.from(await r3.arrayBuffer());
      check('Range suffix bytes=-16 -> 206 + last 16 bytes',
        r3.status === 206 && b3.equals(data.subarray(data.length - 16)) && r3.headers.get('content-range') === `bytes ${data.length - 16}-${data.length - 1}/${data.length}`,
        `status=${r3.status} cr=${r3.headers.get('content-range')}`);

      const r4 = await fetch(`${base}/api/files/transfers/${mainId}/download`, { headers: { ...aliceHeaders(), Range: 'bytes=999999999-' } });
      check('unsatisfiable Range -> 416 with bytes */total', r4.status === 416 && r4.headers.get('content-range') === `bytes */${data.length}`, `status=${r4.status} cr=${r4.headers.get('content-range')}`);

      const bobDl = await reqJson('GET', `/api/files/transfers/${mainId}/download`, { headers: bobHeaders() });
      check('bob downloading alice file -> 404', bobDl.status === 404 && bobDl.json?.code === 'NOT_FOUND', JSON.stringify(bobDl));
      const bobDel = await reqJson('DELETE', `/api/files/transfers/${mainId}`, { headers: bobHeaders() });
      check('bob deleting alice file -> 404 and file untouched', bobDel.status === 404 && fs.existsSync(path.join(aliceDir, mainStored)), JSON.stringify(bobDel));
      const bobStatus = await getUpload(bobHeaders(), mainId);
      check('bob querying alice upload status -> 404', bobStatus.status === 404, JSON.stringify(bobStatus));

      // bob 自己传一份，验证账号目录隔离
      const bobInit = await initTransfer(bobHeaders(), { fileName: 'bob.txt', size: 3 });
      await putChunk(bobHeaders(), bobInit.json.transferId, 0, Buffer.from('bob'));
      await completeUpload(bobHeaders(), bobInit.json.transferId);
      const bobDir = path.join(tmpRoot, 'messages_data', 'file_transfers', 'bob');
      check('bob files stored under bob dir only (alice dir untouched)',
        fs.existsSync(bobDir) && fs.readdirSync(bobDir).length === 1 && fs.readdirSync(bobDir).every((n) => /^[0-9a-f]{32}$/.test(n)) && fs.readdirSync(aliceDir).length === 2,
        `bob=${JSON.stringify(fs.readdirSync(bobDir))} alice=${JSON.stringify(fs.readdirSync(aliceDir))}`);
      const bobList2 = await listTransfers(bobHeaders());
      check('bob list shows only his own transfer', bobList2.json?.transfers?.length === 1 && bobList2.json.transfers[0].fileName === 'bob.txt', JSON.stringify(bobList2.json));
    }

    // ============================================================ 6. /ws/app 广播
    {
      const events = [];
      await new Promise((resolve, reject) => {
        ws = new WebSocket(`ws://127.0.0.1:${port1}/ws/app?userId=alice&clientSessionId=${ALICE_DESKTOP}&deviceType=desktop`);
        const t = setTimeout(() => reject(new Error('ws ready timeout')), 8000);
        ws.on('message', (raw) => {
          let msg = null;
          try { msg = JSON.parse(raw.toString()); } catch { return; }
          if (msg.event === 'ready') { clearTimeout(t); resolve(); }
          if (msg.event === 'file_transfers_updated') events.push(msg);
        });
        ws.on('error', (e) => { clearTimeout(t); reject(e); });
      });
      const bInit = await initTransfer(aliceHeaders(), { fileName: 'ws.txt', size: 4 });
      await putChunk(aliceHeaders(), bInit.json.transferId, 0, Buffer.from('wxyz'));
      await completeUpload(aliceHeaders(), bInit.json.transferId);
      await reqJson('DELETE', `/api/files/transfers/${bInit.json.transferId}`, { headers: aliceHeaders() });
      await sleep(300);
      const actions = events.map((e) => e.data?.action);
      check('ws /ws/app receives file_transfers_updated created/completed/deleted',
        actions.includes('created') && actions.includes('completed') && actions.includes('deleted') &&
        events.every((e) => e.data?.transferId === bInit.json.transferId && JSON.stringify(e.data).length < 300),
        JSON.stringify(events));
      ws.close();
      ws = null;
    }

    // ============================================================ 7. 删除记录同时删文件 + 路径穿越文件名
    {
      const secondStored = dbQuery('SELECT stored_name FROM file_transfers WHERE id = ?', secondId)[0]?.stored_name;
      const secondPath = path.join(aliceDir, secondStored || 'x');
      check('second file exists before DELETE', !!secondStored && fs.existsSync(secondPath));
      const before = fs.readdirSync(aliceDir).length;
      const del = await reqJson('DELETE', `/api/files/transfers/${secondId}`, { headers: aliceHeaders() });
      const row = dbQuery('SELECT * FROM file_transfers WHERE id = ?', secondId);
      check('DELETE removes record + physical file',
        del.status === 200 && row.length === 0 && fs.readdirSync(aliceDir).length === before - 1 && !fs.existsSync(secondPath),
        JSON.stringify(del));
      const del2 = await reqJson('DELETE', `/api/files/transfers/${secondId}`, { headers: aliceHeaders() });
      check('DELETE again -> 404', del2.status === 404, JSON.stringify(del2));

      // 路径穿越文件名：..\..\windows\system32\evil.bin 只留 basename，存储仍是随机 hex
      const evilInit = await initTransfer(aliceHeaders(), { fileName: '..\\..\\windows\\system32\\evil.bin', size: 4 });
      check('windows-style traversal fileName sanitized to basename', evilInit.status === 200 && evilInit.json?.fileName === 'evil.bin', JSON.stringify(evilInit));
      await putChunk(aliceHeaders(), evilInit.json.transferId, 0, Buffer.from('evil'));
      await completeUpload(aliceHeaders(), evilInit.json.transferId);
      const evilRow = dbQuery('SELECT * FROM file_transfers WHERE id = ?', evilInit.json.transferId)[0];
      const filesInAlice = fs.readdirSync(aliceDir);
      check('no traversal file written outside / no evil.bin on disk',
        !fs.existsSync(path.join(tmpRoot, 'evil.bin')) && !fs.existsSync(path.join(aliceDir, 'evil.bin')) &&
        filesInAlice.every((n) => /^[0-9a-f]{32}$/.test(n)) && evilRow?.stored_name !== 'evil.bin',
        JSON.stringify(filesInAlice));
      // 清空接口
      const clear = await reqJson('DELETE', '/api/files/transfers', { headers: aliceHeaders() });
      const left = dbQuery('SELECT COUNT(*) AS n FROM file_transfers WHERE user_id = ?', 'alice')[0].n;
      check('DELETE /api/files/transfers clears all alice records + files', clear.status === 200 && left === 0 && fs.readdirSync(aliceDir).length === 0, JSON.stringify(clear));
    }

    // ============================================================ 8. 保留期 + 超时上传 + 孤儿扫描
    {
      // 造三份记录：old（已过期）、fresh（未过期）、staleUpload（8 天未完成）
      const mkReady = async (name, buf) => {
        const init = await initTransfer(aliceHeaders(), { fileName: name, size: buf.length });
        const id = init.json.transferId;
        await putChunk(aliceHeaders(), id, 0, buf);
        const done = await completeUpload(aliceHeaders(), id);
        assert.equal(done.status, 200, `mkReady ${name}: ${JSON.stringify(done)}`);
        return { id, stored: dbQuery('SELECT stored_name FROM file_transfers WHERE id = ?', id)[0].stored_name };
      };
      const oldT = await mkReady('old.txt', Buffer.from('old-data'));
      await sleep(5);
      const freshT = await mkReady('fresh.txt', Buffer.from('fresh-data'));
      const staleInit = await initTransfer(aliceHeaders(), { fileName: 'stale.bin', size: 16 });
      const staleId = staleInit.json.transferId;
      await putChunk(aliceHeaders(), staleId, 0, Buffer.alloc(16, 1));

      // 把 old 的 uploaded_at 改到 91 天前；stale 的 created_at 改到 8 天前
      dbRun('UPDATE file_transfers SET uploaded_at = ? WHERE id = ?', Date.now() - 91 * 24 * 60 * 60 * 1000, oldT.id);
      dbRun('UPDATE file_transfers SET created_at = ? WHERE id = ?', Date.now() - 8 * 24 * 60 * 60 * 1000, staleId);

      // 孤儿：alice 目录里一个无引用的 hex 文件（旧 mtime）、一个非 hex 文件（不许动）、
      // 一个已引用文件的旧 .assembling 残片；.tmp 下一个无记录的旧目录、一个刚建的目录
      const orphanFile = path.join(aliceDir, 'a'.repeat(32));
      fs.writeFileSync(orphanFile, 'orphan');
      const oldTime = new Date(Date.now() - 2 * 60 * 60 * 1000);
      fs.utimesSync(orphanFile, oldTime, oldTime);
      const keepTxt = path.join(aliceDir, 'notes.txt');
      fs.writeFileSync(keepTxt, 'keep me');
      fs.utimesSync(keepTxt, oldTime, oldTime);
      const staleAssembling = path.join(aliceDir, `${freshT.stored}.assembling`);
      fs.writeFileSync(staleAssembling, 'partial-merge');
      fs.utimesSync(staleAssembling, oldTime, oldTime);
      const orphanTmp = path.join(tmpPartsDir, 'b'.repeat(32));
      fs.mkdirSync(orphanTmp, { recursive: true });
      fs.writeFileSync(path.join(orphanTmp, '0.part'), 'x');
      fs.utimesSync(orphanTmp, oldTime, oldTime);
      const freshTmp = path.join(tmpPartsDir, 'c'.repeat(32));
      fs.mkdirSync(freshTmp, { recursive: true });
      fs.writeFileSync(path.join(freshTmp, '0.part'), 'x');
      const keepMedia = path.join(tmpRoot, 'messages_media', 'keep.txt');
      fs.writeFileSync(keepMedia, 'not file-transfer data');

      // 重启（同临时 cwd）触发首次巡检
      await srv.stop();
      srv = null;
      const port2 = await getFreePort();
      srv2 = await startServer(tmpRoot, port2, { RETENTION_SWEEP_INITIAL_DELAY_MS: '800' });

      const deadline = Date.now() + 20000;
      let cleaned = false;
      while (Date.now() < deadline) {
        const gone = !fs.existsSync(path.join(aliceDir, oldT.stored));
        const staleGone = dbQuery('SELECT 1 AS x FROM file_transfers WHERE id = ?', staleId).length === 0;
        if (gone && staleGone) { cleaned = true; break; }
        await sleep(250);
      }
      check('retention sweep runs after restart and removes expired record + file', cleaned, srv2.logs().slice(-2000));
      const oldRow = dbQuery('SELECT 1 AS x FROM file_transfers WHERE id = ?', oldT.id);
      check('expired row deleted from DB', oldRow.length === 0);
      check('fresh record + file untouched', dbQuery('SELECT 1 AS x FROM file_transfers WHERE id = ?', freshT.id).length === 1 && fs.existsSync(path.join(aliceDir, freshT.stored)));
      check('stale uploading record + temp dir removed', dbQuery('SELECT 1 AS x FROM file_transfers WHERE id = ?', staleId).length === 0 && !fs.existsSync(path.join(tmpPartsDir, staleId)));
      check('orphan hex file removed, .assembling removed, non-hex file kept',
        !fs.existsSync(orphanFile) && !fs.existsSync(staleAssembling) && fs.existsSync(keepTxt), JSON.stringify(fs.readdirSync(aliceDir)));
      check('orphan .tmp dir (old) removed, fresh .tmp dir (within grace) kept, unrelated dir untouched',
        !fs.existsSync(orphanTmp) && fs.existsSync(freshTmp) && fs.existsSync(keepMedia));
      const logs2 = srv2.logs();
      check('sweep logs mention retention/upload/orphan cleanup',
        logs2.includes('文件互传 90 天') && logs2.includes('文件互传（记录+文件）') && logs2.includes('超时未完成的上传') && logs2.includes('孤儿文件/临时目录'),
        logs2.slice(-2500));
    }

    console.log(`\n${pass} passed, ${fail} failed`);
    if (fail > 0) process.exitCode = 1;
  } finally {
    try { if (ws) ws.close(); } catch { /* ignore */ }
    try { if (srv) await srv.stop(); } catch { /* ignore */ }
    try { if (srv2) await srv2.stop(); } catch { /* ignore */ }
    // Windows 上刚被 kill 的进程可能还短暂占着 lxai.db，重试几次再放弃（别在 %TEMP% 留垃圾）
    for (let attempt = 0; attempt < 8; attempt++) {
      try {
        fs.rmSync(tmpRoot, { recursive: true, force: true });
        break;
      } catch {
        await sleep(300);
      }
    }
  }
}

main().catch((err) => {
  console.error('TEST CRASHED:', err);
  process.exitCode = 1;
});
