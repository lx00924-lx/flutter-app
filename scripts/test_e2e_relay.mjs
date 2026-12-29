// E2E 中继侧单测：不启动真实服务，直接从 server.ts 抽出纯函数 + 源码接线检查。
// 运行：node scripts/test_e2e_relay.mjs
import assert from 'node:assert/strict';
import crypto from 'node:crypto';
import fs from 'node:fs';
import ts from 'typescript';

const source = fs.readFileSync(new URL('../server.ts', import.meta.url), 'utf8');

function loadFunction(name) {
  const start = source.indexOf(`function ${name}(`);
  assert.notEqual(start, -1, `Could not find function ${name} in server.ts`);
  const rest = source.slice(start);
  const m = /\r?\n\}\r?\n/.exec(rest);
  assert.ok(m, `Could not find end of function ${name} in server.ts`);
  const declaration = rest.slice(0, m.index + m[0].length);
  const js = ts.transpile(declaration, { target: ts.ScriptTarget.ES2022 });
  // 常量与正则从 server.ts 原样带出（E2E_PROTO_VERSION / E2E_BKID_RE / E2E_DEVICE_ID_RE / E2E_B64URL_RE）
  const cStart = source.indexOf('const E2E_PROTO_VERSION = 1;');
  const cEnd = source.indexOf('function e2eB64UrlHasByteLen(');
  assert.ok(cStart !== -1 && cEnd > cStart, 'Could not find E2E constants in server.ts');
  const constants = ts.transpile(source.slice(cStart, cEnd), { target: ts.ScriptTarget.ES2022 });
  const helperRest = source.slice(cEnd);
  const hm = /\r?\n\}\r?\n/.exec(helperRest);
  assert.ok(hm, 'Could not find end of e2eB64UrlHasByteLen');
  const helper = ts.transpile(helperRest.slice(0, hm.index + hm[0].length), { target: ts.ScriptTarget.ES2022 });
  return new Function(`${constants}\n${helper}\n${js}; return ${name};`)();
}

// 整段 E2E 辅助函数一起求值（它们互相调用），返回同名函数对象
const e2eBlock = (() => {
  const start = source.indexOf('const E2E_PROTO_VERSION = 1;');
  const end = source.indexOf('async function startServer()');
  assert.ok(start !== -1 && end > start, 'Could not find E2E helper block in server.ts');
  const js = ts.transpile(source.slice(start, end), { target: ts.ScriptTarget.ES2022 });
  return new Function(`${js}; return {
    e2eValidateCommandEnvelope, e2eValidateResultEnvelope, e2eValidatePairInfo,
    e2eSanitizePairInfo, e2eAttachCommand, e2eBridgeError, e2eBridgeEventOf, e2eB64UrlHasByteLen,
  };`)();
})();
const {
  e2eValidateCommandEnvelope, e2eValidateResultEnvelope, e2eValidatePairInfo,
  e2eSanitizePairInfo, e2eAttachCommand, e2eBridgeError, e2eBridgeEventOf, e2eB64UrlHasByteLen,
} = e2eBlock;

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

// ---------------------------------------------------------------- 跨语言测试向量
// 由 lxai_bridge.py 的纯 Python Ed25519 生成（seed=00..1f）；Node 的 node:crypto 必须能验签。
const VECTOR = {
  pubB64: 'A6EHv_POEL4dcN0Y50vAmWfk1jCbpQ1fHdyGZBJVMbg',
  bkid: '56475aa75463474c',
  deviceId: 'dev_testdevice0001',
  seq: 7,
  ts: 1800000000000,
  cmd: {
    type: 'dsh_prompt', cmdId: 'cmd_test_vector_0001', backend: 'dsh', sessionId: 'sess-1',
    prompt: '你好 E2E', images: [], attachments: [], mode: 'queue',
  },
  canonical: '{"h":{"bkid":"56475aa75463474c","deviceId":"dev_testdevice0001","seq":7,"ts":1800000000000,"v":1},"m":{"attachments":[],"backend":"dsh","cmdId":"cmd_test_vector_0001","images":[],"mode":"queue","prompt":"你好 E2E","sessionId":"sess-1","type":"dsh_prompt"}}',
  sigB64: '9Atpp7RSh3x2JDK-qJz2ZM_zX0e86U6T0jGQTsJBcxCzksjEQndtsqfoTtet62XtnoH3b6r77Lmuyz9Pq2d9BQ',
};

// JS 侧规范化 JSON（与协议文档一致）：键按码点升序、无空白、UTF-8 原文
function canonicalJson(value) {
  if (value === null) return 'null';
  if (value === true) return 'true';
  if (value === false) return 'false';
  if (typeof value === 'number') {
    if (!Number.isSafeInteger(value)) throw new Error('floats not allowed');
    return String(value);
  }
  if (typeof value === 'string') {
    let out = '"';
    for (const ch of value) {
      const cp = ch.codePointAt(0);
      if (ch === '"') out += '\\"';
      else if (ch === '\\') out += '\\\\';
      else if (ch === '\b') out += '\\b';
      else if (ch === '\f') out += '\\f';
      else if (ch === '\n') out += '\\n';
      else if (ch === '\r') out += '\\r';
      else if (ch === '\t') out += '\\t';
      else if (cp < 0x20) out += '\\u' + cp.toString(16).padStart(4, '0');
      else out += ch;
    }
    return out + '"';
  }
  if (Array.isArray(value)) return '[' + value.map(canonicalJson).join(',') + ']';
  const keys = Object.keys(value).sort((a, b) => {
    const aa = Array.from(a); const bb = Array.from(b);
    for (let i = 0; i < Math.min(aa.length, bb.length); i++) {
      const d = aa[i].codePointAt(0) - bb[i].codePointAt(0);
      if (d) return d;
    }
    return aa.length - bb.length;
  });
  return '{' + keys.map((k) => canonicalJson(k) + ':' + canonicalJson(value[k])).join(',') + '}';
}

function verifyEd25519(pubB64, message, sigB64) {
  const pub = Buffer.from(pubB64, 'base64url');
  const sig = Buffer.from(sigB64, 'base64url');
  const spki = Buffer.concat([Buffer.from('302a300506032b6570032100', 'hex'), pub]);
  const key = crypto.createPublicKey({ key: spki, format: 'der', type: 'spki' });
  return crypto.verify(null, Buffer.from(message, 'utf8'), key, sig);
}

const vectorHeader = { v: 1, bkid: VECTOR.bkid, deviceId: VECTOR.deviceId, seq: VECTOR.seq, ts: VECTOR.ts };
const jsCanonical = canonicalJson({ h: vectorHeader, m: VECTOR.cmd });
check('JS canonical JSON matches Python byte-for-byte', jsCanonical === VECTOR.canonical, jsCanonical);
check('bkid = sha256(pub)[:16]', crypto.createHash('sha256').update(Buffer.from(VECTOR.pubB64, 'base64url')).digest('hex').slice(0, 16) === VECTOR.bkid);
check('node:crypto verifies Python Ed25519 signature', verifyEd25519(VECTOR.pubB64, 'lxai-e2e/cmd/v1\n' + VECTOR.canonical, VECTOR.sigB64));
check('node:crypto rejects tampered vector', !verifyEd25519(VECTOR.pubB64, 'lxai-e2e/cmd/v1\n' + VECTOR.canonical.replace('你好 E2E', '你好 EVIL'), VECTOR.sigB64));

const vectorEnv = { ...vectorHeader, cmd: VECTOR.cmd, sig: VECTOR.sigB64 };

// ---------------------------------------------------------------- 信封结构校验
check('command envelope valid', e2eValidateCommandEnvelope(vectorEnv) === null);
check('command envelope missing -> E2E_REQUIRED', e2eValidateCommandEnvelope(undefined) === 'E2E_REQUIRED');
check('command envelope wrong version', e2eValidateCommandEnvelope({ ...vectorEnv, v: 2 }) === 'E2E_VERSION');
check('command envelope bad bkid', e2eValidateCommandEnvelope({ ...vectorEnv, bkid: 'XYZ' }) === 'E2E_BAD_BKID');
check('command envelope bad deviceId', e2eValidateCommandEnvelope({ ...vectorEnv, deviceId: 'x' }) === 'E2E_BAD_DEVICE');
check('command envelope seq 0', e2eValidateCommandEnvelope({ ...vectorEnv, seq: 0 }) === 'E2E_BAD_SEQ');
check('command envelope float seq', e2eValidateCommandEnvelope({ ...vectorEnv, seq: 1.5 }) === 'E2E_BAD_SEQ');
check('command envelope float ts', e2eValidateCommandEnvelope({ ...vectorEnv, ts: 1.5 }) === 'E2E_BAD_TS');
check('command envelope missing cmdId', e2eValidateCommandEnvelope({ ...vectorEnv, cmd: { type: 'dsh_prompt' } }) === 'E2E_BAD_CMD_ID');
check('command envelope short sig', e2eValidateCommandEnvelope({ ...vectorEnv, sig: 'AAAA' }) === 'E2E_BAD_SIG');
check('command envelope sig with padding rejected', e2eValidateCommandEnvelope({ ...vectorEnv, sig: VECTOR.sigB64 + '=' }) === 'E2E_BAD_SIG');

check('result envelope valid', e2eValidateResultEnvelope({ v: 1, bkid: VECTOR.bkid, seq: 1, ts: 1, sig: VECTOR.sigB64 }) === null);
check('result envelope missing -> E2E_REQUIRED', e2eValidateResultEnvelope(undefined) === 'E2E_REQUIRED');
check('result envelope bad sig', e2eValidateResultEnvelope({ v: 1, bkid: VECTOR.bkid, seq: 1, ts: 1, sig: 'bad' }) === 'E2E_BAD_SIG');
check('b64url byte length helper', e2eB64UrlHasByteLen(VECTOR.pubB64, 32) && !e2eB64UrlHasByteLen(VECTOR.pubB64, 64));

// ---------------------------------------------------------------- 配对对象
const pair = {
  v: 1, pairId: 'pair_test_0001', bkid: VECTOR.bkid, deviceId: 'dev_testdevice0001',
  deviceName: 'V60', devicePubKey: VECTOR.pubB64, proof: Buffer.alloc(32, 7).toString('base64url'), ts: 1800000000000,
  pairSecret: 'MUST_NOT_FORWARD', extra: 1,
};
check('pair info valid', e2eValidatePairInfo(pair) === null);
check('pair info missing -> E2E_PAIR_REQUIRED', e2eValidatePairInfo(null) === 'E2E_PAIR_REQUIRED');
check('pair info bad proof', e2eValidatePairInfo({ ...pair, proof: 'AAAA' }) === 'E2E_PAIR_BAD_PROOF');
check('pair info bad pubkey', e2eValidatePairInfo({ ...pair, devicePubKey: 'AAAA' }) === 'E2E_PAIR_BAD_PUBKEY');
const safePair = e2eSanitizePairInfo(pair);
check('sanitize pair drops pairSecret/unknown fields', !('pairSecret' in safePair) && !('extra' in safePair));
check('sanitize pair keeps protocol fields', safePair.pairId === pair.pairId && safePair.devicePubKey === pair.devicePubKey && safePair.proof === pair.proof);

// ---------------------------------------------------------------- 转发辅助
const cmdPayload = { type: 'dsh_prompt', taskId: 't1', sessionId: 's', prompt: 'p' };
const attached = e2eAttachCommand(cmdPayload, vectorEnv);
check('attach keeps payload fields', attached.type === 'dsh_prompt' && attached.prompt === 'p' && attached.taskId === 't1');
check('attach puts e2e verbatim', attached.e2e === vectorEnv && attached.e2e.sig === VECTOR.sigB64);
const noEnv = e2eAttachCommand({ type: 'x' }, null);
check('attach without env leaves payload untouched', !('e2e' in noEnv));

const signedResult = { type: 'dsh_prompt_result', taskId: 't1', success: true, state: { a: 1 }, e2e: { v: 1, bkid: VECTOR.bkid, seq: 9, ts: 1800000000000, sig: VECTOR.sigB64 } };
check('bridge result signed -> no error', e2eBridgeError(signedResult) === null);
check('old bridge result (type, no e2e) -> BRIDGE_TOO_OLD', e2eBridgeError({ type: 'dsh_prompt_result', success: true }) === 'BRIDGE_TOO_OLD');
check('timeout placeholder (no type) -> not old bridge', e2eBridgeError({ success: false, error: '电脑端处理超时' }) === null);
check('malformed e2e -> BRIDGE_E2E_INVALID', e2eBridgeError({ type: 'dsh_prompt_result', e2e: { v: 1 } }) === 'BRIDGE_E2E_INVALID');

const streamBody = { token: 'lx-secret', type: 'dsh_stream', sessionId: 'dsh:s1', events: [{ k: 1 }], e2e: signedResult.e2e };
const evMsg = e2eBridgeEventOf(streamBody);
check('bridge event strips token', !('token' in evMsg));
check('bridge event keeps type/sessionId/events/e2e', evMsg.type === 'dsh_stream' && evMsg.sessionId === 'dsh:s1' && evMsg.events.length === 1 && evMsg.e2e === streamBody.e2e);
check('bridge event fallback type', e2eBridgeEventOf({ token: 'x', step: 's' }, 'agent_step').type === 'agent_step');

// ---------------------------------------------------------------- 源码接线检查（防止某条路由漏接）
function handlerSlice(anchor, length = 4000) {
  const i = source.indexOf(anchor);
  assert.notEqual(i, -1, `anchor not found: ${anchor}`);
  return source.slice(i, i + length);
}
const commandAnchors = [
  'app.post(["/api/agent/dsh-history", "/api/agent/:backend/history"',
  'app.post(["/api/agent/dsh-queue-state", "/api/agent/:backend/queue-state"',
  'app.post(["/api/agent/dsh-prompt", "/api/agent/:backend/prompt"',
  'app.post(["/api/agent/dsh-cancel", "/api/agent/:backend/cancel"',
  'app.post(["/api/agent/dsh-queue-action", "/api/agent/:backend/queue-action"',
  'app.post(["/api/agent/dsh-archive-session", "/api/agent/:backend/archive-session"',
  'app.post(["/api/agent/dsh-rename-session", "/api/agent/:backend/rename-session"',
  'app.post("/api/agent/session-option"',
  'app.post("/api/agent/create-session"',
  'app.post("/api/agent/answer-question"',
  'app.post("/api/agent/approve"',
  'app.patch("/api/agent/rename-session"',
  'app.delete("/api/agent/archive-session"',
  'app.post("/api/agent/cancel-task"',
];
for (const anchor of commandAnchors) {
  const sl = handlerSlice(anchor, 9000);
  check(`route requires+attaches e2e: ${anchor.slice(0, 52)}`, sl.includes('requireCommandE2e') && sl.includes('e2eAttachCommand'));
}
const chatStreamSlice = handlerSlice('app.post("/api/chat/stream"', 1800);
check('chat/stream requires e2e in agentMode', chatStreamSlice.includes('requireCommandE2e') && chatStreamSlice.includes('settings?.agentMode === true'));
const genSlice = handlerSlice('async function runServerSideGeneration(', 30000);
check('run_agent taskPayload attaches e2e', genSlice.includes('e2eAttachCommand({') && genSlice.includes('type: "run_agent"'));
const cancelSlice = handlerSlice('app.post("/api/chat/cancel"', 9000);
check('chat/cancel requires+attaches e2e', cancelSlice.includes('e2eValidateCommandEnvelope') && cancelSlice.includes('e2eAttachCommand({ type: "cancel_task"'));

const bridgeEventAnchors = [
  'app.post("/api/agent/step"',
  'app.post("/api/agent/result"',
  'app.post("/api/agent/heartbeat"',
  'app.post("/api/agent/waiting-approval"',
  'app.post("/api/agent/waiting-question"',
  'app.post("/api/agent/approval-event"',
  'app.post("/api/agent/register"',
  'app.post("/api/agent/sync-sessions"',
  'app.post("/api/agent/import-dsh"',
  'app.post(["/api/agent/dsh-live", "/api/agent/:backend/live"',
  'app.post(["/api/agent/dsh-stream", "/api/agent/:backend/stream"',
];
for (const anchor of bridgeEventAnchors) {
  const sl = handlerSlice(anchor, 1200);
  check(`bridge event requires e2e: ${anchor.slice(0, 52)}`, sl.includes('requireBridgeEventE2e'));
}

check('auth-confirm validates e2ePair + 426 old app', handlerSlice('app.post("/api/bridge/auth-confirm"', 4200).includes('e2eValidatePairInfo') && source.includes('扫码配对已启用端到端签名'));
check('auth-poll returns e2ePair', handlerSlice('app.get("/api/bridge/auth-poll"', 1800).includes('e2ePair: sess.e2ePair'));
check('new POST /api/bridge/e2e-pair exists', source.includes('app.post("/api/bridge/e2e-pair"') && source.includes('verifyUserIdentity(req, res, userId, "端到端设备配对")'));
check('new GET /api/bridge/e2e-pair exists', source.includes('app.get("/api/bridge/e2e-pair"') && source.includes('verifyUserIdentity(req, res, userId, "查询端到端配对结果")'));
check('new POST /api/bridge/e2e-pair-poll exists', source.includes('app.post("/api/bridge/e2e-pair-poll"') && source.includes('resolveTokenOwnerUserId(token)'));
check('agent WS rejects old bridge (bridge_too_old)', source.includes('type: "bridge_too_old"') && source.includes('clientInfo?.e2e !== true'));
check('agent WS drops unsigned messages', source.includes('丢弃无签名/信封非法的桥接消息'));
check('SSE events carry bridgeMsg', source.includes('...(data.bridgeMsg ? { bridgeMsg: data.bridgeMsg } : {})'));
check('dsh_stream push carries type+e2e', source.includes('type: "dsh_stream"') && source.includes('e2e: req.body?.e2e'));
check('dsh_messages push carries type+e2e', source.includes('type: "dsh_messages"') && source.includes('e2e: req.body?.e2e'));
check('bridge result responses carry bridgeMsg', (source.match(/bridgeMsg: result/g) || []).length >= 10, String((source.match(/bridgeMsg: result/g) || []).length));
check('relay helpers defined at module scope', source.includes('function e2eValidateCommandEnvelope(env: any)') && source.includes('function e2eAttachCommand(payload: any, env: any)'));

// ---------------------------------------------------------------- 插件运行目录（/v1 走 DSH 自身鉴权）保持完好
const pluginPath = 'C:/Users/lx/.dsh/user-plugins-group/plugins/dsh-app-bridge/lib/index.js';
if (fs.existsSync(pluginPath)) {
  const plugin = fs.readFileSync(pluginPath, 'utf8');
  check('plugin /v1 routes use DSH auth (required + owner Peer)',
    plugin.includes("auth: 'required'") && plugin.includes("peer.principal?.kind !== 'owner'") &&
    !plugin.includes('x-lxai-local-key') && !plugin.includes('local_api_key'));
} else {
  console.log('SKIP plugin file not found (non-Windows / other machine)');
}

console.log(`\nResult: ${pass} passed, ${fail} failed`);
if (fail) process.exitCode = 1;
