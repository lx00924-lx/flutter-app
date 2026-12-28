import "dotenv/config";
import express from "express";
import bcrypt from "bcryptjs";
import nodemailer, { type Transporter } from "nodemailer";
import { randomBytes, randomUUID, randomInt, createCipheriv, createDecipheriv, createHash, createHmac, timingSafeEqual } from "crypto";
import FormData from "form-data";
import { createServer, request as httpRequest } from "http";
import { request as httpsRequest } from "https";
import dns from "dns";
import { Server } from "socket.io";
import { WebSocketServer, WebSocket as WSWebSocket } from "ws";
import { EventEmitter } from "events";
import path from "path";
import fs from "fs/promises";
import fsSync from "node:fs";
import multer from "multer";
import { createServer as createViteServer } from "vite";
import cors from "cors";
// 内置 SQLite（Node 22.5+ 起可用，0 依赖）。`node:` 前缀是内置模块，
// `npm run build` 走 `--packages=external` 时 esbuild 会原样保留引用。
import { DatabaseSync } from "node:sqlite";

// ==================== 控制台日志时间戳 ====================
// 需求：排查「手机点了重置 Token 之后到底发生了什么」这类顺序问题时，
// 日志必须能看出先后（谁先踢谁、指令何时排队、电脑端何时取走）。
//
// 做法：入口处把 console 的四个输出方法包一层，统一加本地时间前缀。
// 相比逐个改写 90 多处调用点：不会漏、不会改错参数、以后新增日志自动生效。
// 多行内容（如异常堆栈）后续行按同样宽度缩进对齐，避免"第二行没有时间戳"。
const LOG_TZ_OFFSET_MIN = -new Date().getTimezoneOffset();
const LOG_TZ_LABEL = (() => {
  const sign = LOG_TZ_OFFSET_MIN >= 0 ? "+" : "-";
  const abs = Math.abs(LOG_TZ_OFFSET_MIN);
  const pad = (n: number) => String(n).padStart(2, "0");
  return `UTC${sign}${pad(Math.floor(abs / 60))}:${pad(abs % 60)}`;
})();

/**
 * 把文本行尾统一成 CRLF。
 *
 * 为什么必须做：Windows 的 cmd.exe 解析 .bat 时按 CRLF 定位行边界，LF-only 的文件
 * 会被逐字符误吃掉（`echo` 变 `cho`、`title` 变 `t`），脚本一开头就报
 * "xxx 不是内部或外部命令" 而彻底跑不起来。Node 的模板字符串里换行天生是 LF，
 * 所以凡是把脚本内容直接发给用户下载的路由，都必须过一遍这个函数。
 */
function toCrlf(text: string): string {
  return text.replace(/\r?\n/g, "\r\n");
}

/**
 * 单点互斥的"槽位是否已经没人用"判据。
 *
 * 背景：1 手机 + 1 电脑互斥是按 clientSessionId **严格相等**比对的。一旦本机 id 与
 * 服务端 active_sessions 里那份分叉（最典型的来源：服务器不可达时 App 走了
 * "离线登录"兜底，本地换了一个服务端从没见过的新 id），这台设备每次连上来都会被
 * 判成"已在另一台设备上登录"，用户看到的是**假顶号**，而且点重新登录也可能再分叉。
 *
 * 判据取该槽位的最后活跃时间：真在用的设备每 4~30 秒会刷一次（check-session 里
 * 命中就更新 lastActive），超过 SLOT_STALE_MS 没人刷，才允许持有账号密码的客户端
 * 静默重登接管。真在用的另一台设备槽位始终是"新鲜"的，所以不会出现两台机器互抢。
 */
const SLOT_STALE_MS = 3 * 60 * 1000;

function isSlotStale(active?: { lastActive?: number; loginTime?: number } | null): boolean {
  if (!active) return true;
  const last = Number(active.lastActive || active.loginTime || 0);
  if (!last) return true;
  return Date.now() - last > SLOT_STALE_MS;
}

/** 生成本地时间前缀，形如 `2026-02-14 18:27:03.123 +08:00`。 */
function logTimestamp(date: Date = new Date()): string {
  const pad = (n: number, width = 2) => String(n).padStart(width, "0");
  return (
    `${date.getFullYear()}-${pad(date.getMonth() + 1)}-${pad(date.getDate())} ` +
    `${pad(date.getHours())}:${pad(date.getMinutes())}:${pad(date.getSeconds())}.` +
    `${pad(date.getMilliseconds(), 3)} ${LOG_TZ_LABEL}`
  );
}

(() => {
  const prefix = () => `[${logTimestamp()}]`;
  const wrap =
    (write: (...args: any[]) => void) =>
    (...args: any[]) => {
      const head = prefix();
      const indent = " ".repeat(head.length + 1);
      const formatted = args.map((arg) =>
        typeof arg === "string" && arg.includes("\n")
          ? arg
              .split("\n")
              .map((line, i) => (i === 0 ? line : indent + line))
              .join("\n")
          : arg,
      );
      write(head, ...formatted);
    };
  console.log = wrap(console.log.bind(console));
  console.info = wrap(console.info.bind(console));
  console.warn = wrap(console.warn.bind(console));
  console.error = wrap(console.error.bind(console));
})();

const generationEvents = new EventEmitter();
generationEvents.setMaxListeners(500);

// 监听端口：默认 3000，可用环境变量 PORT 覆盖（便于本地起隔离实例做安全回归测试）
const PORT = Number(process.env.PORT) || 3000;
/**
 * Agent 任务「无进展」空闲超时（默认 **30 分钟**，可用环境变量 `AGENT_TASK_TIMEOUT_MS` 覆盖）。
 * 不是整轮总时限：桥接每 15 秒发 agent_heartbeat，步骤/正文事件也会重置计时，
 * 所以 DSH 的长任务可以持续数小时不被打断。
 *
 * 为什么从 5 分钟提上来：真实的长任务（跑构建、装包、多轮工具调用、等用户拍板）动辄
 * 十几分钟。实测一次 5 分钟就判死 → 中继回一条"本地 Agent 执行超时 (300秒)"的失败提示，
 * 而 **DSH 那边其实还在继续跑**（用户截图里过程卡还在长），两端认知完全对不上。
 * 客户端的 SSE 每 10 秒有心跳，长任务不会因此被掐断，所以这里的上限可以放得很宽。
 */
const AGENT_TASK_TIMEOUT_MS = Number(process.env.AGENT_TASK_TIMEOUT_MS) > 0
  ? Number(process.env.AGENT_TASK_TIMEOUT_MS)
  : 30 * 60 * 1000;
/**
 * 若该用户此刻有挂起的选择框/审批（= Agent 正在等用户拍板），超时不是"失败"而是
 * "在等人"，顺延到这段时间再判死（= 再给一个完整窗口）。顺延期间**不会**拿主模型
 * 替用户作答。
 */
const AGENT_TASK_PENDING_GRACE_MS = AGENT_TASK_TIMEOUT_MS;
/**
 * 本次中继进程的启动标识。
 *
 * 为什么需要：桥接脚本从中继掉线时会退到 HTTP 长轮询，而**旧实现再也不切回**
 * WebSocket —— 中继重启后桥接就一直挂在轮询模式（会话列表不再同步、能力降级）。
 * 桥接把这里下发的 bootId 记下来，一旦发现变了（= 中继重启过）就主动切回 WS。
 */
const SERVER_BOOT_ID = `${Date.now().toString(36)}-${Math.random().toString(36).slice(2, 8)}`;
const DATA_DIR = path.join(process.cwd(), "messages_data");
const MESSAGES_FILE = path.join(DATA_DIR, "messages_v2.json"); // Use v2 to avoid conflicts
/**
 * 会话**元数据**表（标题 / 创建时间 / 摘要 …）。
 *
 * 以前服务端只存消息（`messages_v2.json`，每条挂一个 sessionId），会话本身没有落点。
 * 后果是客户端只能"从消息反推会话"：
 *   · 新建但还没发消息的会话，另一台设备完全看不到；
 *   · 会话标题取的是"消息前 20 字"，用户改的名字同步不过去。
 * 这里补上真正的会话表，形状与 messages 一致：`{ userId: [ session, ... ] }`。
 */
const SESSIONS_FILE = path.join(DATA_DIR, "sessions_v2.json");
const USERS_FILE = path.join(DATA_DIR, "users.json");
const SETTINGS_FILE = path.join(DATA_DIR, "settings.json");
/**
 * 主数据库文件（2026-11-18 起，设置从 JSON 迁到这里）。
 *
 * 为什么先只迁设置：`settings.json` 现在 478 KB，其中图片占 99.5%，而
 * `GET /api/check-session` 这类高频接口为了读一个 token 字段就要全量读盘 + 解 4 个密钥。
 * 迁到 SQLite 后同样的读取变成一条主键查询。
 *
 * ⚠️ **迁移期间 JSON 仍然保留**：它是迁移源，也是回滚依据，不要删。
 */
const DB_FILE = path.join(DATA_DIR, "lxai.db");

// 轮询类诊断日志的节流（2026-11-18）
//
// MSG-PULL / SESS-PULL / DEL-SIG 三条是 App 每 12 秒各一次轮询打出来的，
// 实测占日志 86%（5635 + 5637 + 5550 ≈ 16800 行 / 19471 行，1.5 MB）。
//
// 这三行在排查「App 到底有没有在发请求」时很有用（2026-10-23 就是靠 MSG-PULL
// 先确认了「App 启动 6 分钟一次请求都没发」），所以**不能删** ——
// 改成**同一来源每分钟最多一条**：仍然看得出它在拉，但不再刷屏。
const pollLogAt = new Map<string, number>();
const POLL_LOG_INTERVAL_MS = 60_000;
const logPoll = (key: string, line: string): void => {
  const now = Date.now();
  const last = pollLogAt.get(key) ?? 0;
  if (now - last < POLL_LOG_INTERVAL_MS) return;
  pollLogAt.set(key, now);
  console.log(line);
};
const ACTIVE_SESSIONS_FILE = path.join(DATA_DIR, "active_sessions.json");
const MODEL_LIMITS_FILE = path.join(DATA_DIR, "model_limits.json");
const MODEL_LIMITS_EXAMPLE = path.join(process.cwd(), "model_limits.example.json");
const UPLOADS_DIR = path.join(process.cwd(), "messages_media");
/**
 * 音乐曲库目录（2026-11-29）。
 *
 * 与 `messages_media/` **刻意分开**，不是图省事：
 *   ① `messages_media/` 有 90 天保留期清理，而**用户明确要求音乐永久保存**；
 *      混在一起就得在清理逻辑里加例外，例外迟早会被后人删掉。
 *   ② `messages_media/` 的文件名是随机串、不含用户信息，所以注销时**不删**
 *      （见 AGENTS.md §3，宁可少删也不误删别人）。音乐反过来 —— 下面按
 *      `music/<userId>/` 建子目录，归属是确定的，注销时能干净删掉。
 *
 * 目录结构：`messages_data/music/<userId>/<trackId>.<ext>`
 *   · `<userId>` 直接用账号名（与库里其它表一致）；
 *   · `<trackId>` 是随机 hex，**不用原名** —— 原始文件名只存进库里当标题，
 *     避免中文名、空格、超长名在 Windows/Android 之间来回折腾。
 */
const MUSIC_DIR = path.join(DATA_DIR, "music");

/** 允许上传的音频扩展名 → MIME。白名单，不认的一律拒收。 */
const MUSIC_EXT_MIME: Record<string, string> = {
  ".mp3": "audio/mpeg",
  ".m4a": "audio/mp4",
  ".aac": "audio/aac",
  ".wav": "audio/wav",
  ".flac": "audio/flac",
  ".ogg": "audio/ogg",
  ".opus": "audio/opus",
};

/**
 * 流式播放用的签名票据（HMAC-SHA256，无状态）。
 *
 * 为什么需要它：`/api/music/stream/:id` 是给播放器（Android MediaPlayer / Windows
 * MediaPlayer）直接拉的 URL，**这两处都没法带自定义头**（`x-client-session-id`）。
 * 若把 `clientSessionId` 塞进查询串，它会出现在播放器日志、代理日志、崩溃报告里 ——
 * 那是一个能读改全部数据的登录凭证，不能进 URL。
 *
 * 所以：列表接口下发一条**短期、只能读这一首歌**的票据，签名密钥用主密钥
 * （`master.key`，与设置加密同一把）。票据内容 = `id|userId|过期时间`，
 * 服务端验签 + 验过期 + 验 id 对得上，三者都对才发文件。
 *
 * 过期时间给 6 小时：足够一整晚连续播放（播放器会在列表刷新时拿到新票据），
 * 又不会长到"票据泄露了还能一直用"。
 */
const MUSIC_TICKET_TTL_MS = 6 * 60 * 60 * 1000;

function musicTicketKey(): Buffer {
  // 复用主密钥；拿不到主密钥时退化成一个固定串 —— 这会**降低**票据的保密性，
  // 但不会让功能不可用。主密钥缺失本身就是部署问题，日志里另有告警。
  const master = loadMasterKey();
  if (master) return master;
  return createHash("sha256").update("lxai-music-ticket-fallback").digest();
}

function signMusicTicket(trackId: string, userId: string, expiresAt: number): string {
  const payload = `${trackId}|${userId}|${expiresAt}`;
  const sig = createHmac("sha256", musicTicketKey()).update(payload).digest("base64url");
  return `${Buffer.from(payload, "utf-8").toString("base64url")}.${sig}`;
}

/**
 * 验票据。返回 `{ trackId, userId }` 或 null。
 *
 * ⚠️ 用户的 id 从**票据里**取，不从 URL 里取：`/api/music/stream/:id` 只有一个 id，
 * 若再信查询串里的 userId，等于让任何拿到自己票据的人改一个字就能读别人的歌。
 */
function verifyMusicTicket(ticket: string): { trackId: string; userId: string } | null {
  const raw = String(ticket || "").trim();
  const dot = raw.lastIndexOf(".");
  if (dot <= 0) return null;
  const bodyPart = raw.slice(0, dot);
  const sigPart = raw.slice(dot + 1);
  let payload = "";
  try {
    payload = Buffer.from(bodyPart, "base64url").toString("utf-8");
  } catch {
    return null;
  }
  const parts = payload.split("|");
  if (parts.length !== 3) return null;
  const [trackId, userId, expRaw] = parts;
  const expiresAt = Number(expRaw);
  if (!trackId || !userId || !Number.isFinite(expiresAt)) return null;
  const expect = createHmac("sha256", musicTicketKey())
    .update(`${trackId}|${userId}|${expiresAt}`)
    .digest("base64url");
  // 长度不等时 timingSafeEqual 会抛异常，必须先挡一下
  if (sigPart.length !== expect.length) return null;
  if (!timingSafeEqual(Buffer.from(sigPart), Buffer.from(expect))) return null;
  if (Date.now() > expiresAt) return null;
  return { trackId, userId };
}

/** 该用户的曲库目录（顺带建好）。`userId` 已由身份校验确认过，这里只做文件名级别的兜底。 */
function musicUserDir(userId: string): string {
  const safe = userId.replace(/[^A-Za-z0-9._-]/g, "_");
  const dir = path.join(MUSIC_DIR, safe);
  fsSync.mkdirSync(dir, { recursive: true });
  return dir;
}

/**
 * 还原上传时的原始文件名。
 *
 * ⚠️ multer（底层 busboy）把 multipart 头里的文件名按 **latin1** 解出来，
 * 中文名直接拿会变成 `æµè¯é³` 这种乱码（实测）。浏览器/客户端发的其实是
 * UTF-8 字节，所以按 latin1 取回字节、再按 UTF-8 解一遍就对了。
 * 纯 ASCII 名字走这条路不变形（latin1 与 UTF-8 在 0-127 完全一致）。
 */
function decodeUploadName(raw: string): string {
  const s = String(raw || "");
  if (!s) return "";
  try {
    const utf8 = Buffer.from(s, "latin1").toString("utf-8");
    // 如果按 UTF-8 解出来含替换字符，说明原本就不是「被 latin1 曲解的 UTF-8」，
    // 那就保留原值，别把本来正常的名字弄坏。
    return utf8.includes("\uFFFD") ? s : utf8;
  } catch {
    return s;
  }
}

// ==================== 密钥加密（settings.json 里的敏感字段） ====================
//
// 背景：settings.json 里存着用户填写的模型 API Key、ASR Key、Agent 配对 Token，
// 以前是**明文落盘**。谁拷走这个文件（备份、误发、被拖库）谁就拿到全部密钥，
// 而"重大过失"在中国法下是不受免责条款保护的 —— 所以这一层是必要的。
//
// 设计要点：
//   1) AES-256-GCM，随机 IV，存成 `enc:v1:<iv>:<tag>:<ct>`；读取时若无该前缀则
//      按历史明文处理，保证平滑迁移；
//   2) 主密钥**故意放在 messages_data 之外**（`<cwd>/.secrets/master.key`，也可用
//      环境变量 SETTINGS_ENC_KEY 覆盖）：这样"只拷走数据目录/备份"拿不到明文；
//   3) 主密钥丢失 = 已加密的密钥无法恢复（App 重新填写即可），不会导致服务不可用；
//   4) STORE_API_KEYS=0 时**根本不落盘**（换机需重新填 Key，安全性最高）。
const SECRETS_DIR = path.join(process.cwd(), ".secrets");
const MASTER_KEY_FILE = path.join(SECRETS_DIR, "master.key");
const SECRET_PREFIX = "enc:v1:";
const STORE_API_KEYS = (process.env.STORE_API_KEYS ?? "1").trim() !== "0";
/** 设置里需要加密的顶层字段。 */
// 2026-11-13 补上 `ttsApiKey`：之前它在名单外，App 虽然会在推设置前清空它，
// 但服务端没有兜底 —— 一旦哪天客户端没清（改代码漏了、或以后决定让 TTS key 也同步），
// 它就会明文落盘。`asrApiKey`（语音转写）本来就在名单里，这次补的是语音合成那个。
const SECRET_FIELDS = ["apiKey", "asrApiKey", "ttsApiKey", "harnessToken"] as const;

let cachedMasterKey: Buffer | null = null;

const loadMasterKey = (): Buffer | null => {
  if (cachedMasterKey !== null) return cachedMasterKey;
  const fromEnv = (process.env.SETTINGS_ENC_KEY || "").trim();
  if (fromEnv) {
    try {
      const buf = Buffer.from(fromEnv, "base64");
      if (buf.length === 32) {
        cachedMasterKey = buf;
        return buf;
      }
      console.warn("[Secrets] SETTINGS_ENC_KEY 必须是 base64 编码的 32 字节，已忽略该变量");
    } catch {
      console.warn("[Secrets] SETTINGS_ENC_KEY 解析失败，已忽略");
    }
  }
  try {
    if (fsSync.existsSync(MASTER_KEY_FILE)) {
      const buf = Buffer.from(fsSync.readFileSync(MASTER_KEY_FILE, "utf-8").trim(), "base64");
      if (buf.length === 32) {
        cachedMasterKey = buf;
        return buf;
      }
      console.error("[Secrets] master.key 内容非法（需 base64 的 32 字节），密钥字段将不会加密");
      return null;
    }
    fsSync.mkdirSync(SECRETS_DIR, { recursive: true });
    const buf = randomBytes(32);
    fsSync.writeFileSync(MASTER_KEY_FILE, buf.toString("base64"), { encoding: "utf-8", mode: 0o600 });
    console.log(`[Secrets] 已生成主密钥：${MASTER_KEY_FILE}（请备份它；丢失后已加密的密钥只能重新填写）`);
    cachedMasterKey = buf;
    return buf;
  } catch (err: any) {
    console.error("[Secrets] 主密钥准备失败:", err?.message ?? err);
    return null;
  }
};

const isEncryptedSecret = (value: unknown): boolean =>
  typeof value === "string" && value.startsWith(SECRET_PREFIX);

const encryptSecret = (plain: string): string => {
  if (!plain || isEncryptedSecret(plain)) return plain;
  const key = loadMasterKey();
  if (key === null) return plain; // 拿不到主密钥就保持原样，绝不因此让服务不可用
  try {
    const iv = randomBytes(12);
    const cipher = createCipheriv("aes-256-gcm", key, iv);
    const ct = Buffer.concat([cipher.update(plain, "utf-8"), cipher.final()]);
    const tag = cipher.getAuthTag();
    return SECRET_PREFIX + [iv.toString("base64"), tag.toString("base64"), ct.toString("base64")].join(":");
  } catch (err: any) {
    console.error("[Secrets] 加密失败（保持明文）:", err?.message ?? err);
    return plain;
  }
};

const decryptSecret = (value: unknown): string => {
  if (typeof value !== "string" || value.length === 0) return "";
  if (!isEncryptedSecret(value)) return value; // 历史明文：直接返回
  const key = loadMasterKey();
  if (key === null) return "";
  try {
    const parts = value.slice(SECRET_PREFIX.length).split(":");
    if (parts.length !== 3) return "";
    const decipher = createDecipheriv("aes-256-gcm", key, Buffer.from(parts[0], "base64"));
    decipher.setAuthTag(Buffer.from(parts[1], "base64"));
    return Buffer.concat([decipher.update(Buffer.from(parts[2], "base64")), decipher.final()]).toString("utf-8");
  } catch {
    console.error("[Secrets] 解密失败（主密钥是否更换过？）—— 该字段按空处理");
    return "";
  }
};

/** 就地处理一条设置记录里的密钥字段（"enc" 写入前 / "dec" 读出后）。 */
const mapSettingsSecrets = (record: any, mode: "enc" | "dec"): any => {
  if (record === null || typeof record !== "object") return record;
  const out: any = { ...record };
  for (const field of SECRET_FIELDS) {
    const current = out[field];
    if (typeof current !== "string" || current.length === 0) continue;
    out[field] = mode === "enc"
      ? (STORE_API_KEYS ? encryptSecret(current) : "")
      : decryptSecret(current);
  }
  if (Array.isArray(out.apiEndpoints)) {
    out.apiEndpoints = out.apiEndpoints.map((ep: any) => {
      if (ep === null || typeof ep !== "object") return ep;
      const current = ep.apiKey;
      if (typeof current !== "string" || current.length === 0) return ep;
      return {
        ...ep,
        apiKey: mode === "enc"
          ? (STORE_API_KEYS ? encryptSecret(current) : "")
          : decryptSecret(current),
      };
    });
  }
  return out;
};

// ==================== 设置存储：SQLite（2026-11-18 起） ====================
//
// 背景与取舍见 `docs/数据库迁移-2026-11-18复核.md` 第一期。要点：
//   · 只把「设置」这一张表迁进来，图片字段照样存在 data 这个 JSON 列里（先不拆）
//   · 密钥保持 `enc:v1:` 密文原样进出（加密逻辑一行没动，仍走 mapSettingsSecrets）
//   · JSON 原文件保留不删 —— 它是迁移源，也是回滚依据
//
// ⚠️ 函数名保持 `loadSettingsFile` / `saveSettingsFile` 不变：全仓 18 个调用点
// 一行都不用改，出问题时也更容易一眼看出改的是哪一层。
let settingsDb: DatabaseSync | null = null;

/** 打开（并初始化）主库。首次调用建目录建表，之后复用同一个连接。 */
const getDb = (): DatabaseSync => {
  if (settingsDb) return settingsDb;
  try {
    fsSync.mkdirSync(DATA_DIR, { recursive: true });
  } catch { /* 已存在 */ }
  const db = new DatabaseSync(DB_FILE);
  // WAL：读写不互相阻塞，进程被杀也能从日志恢复
  try { db.exec("PRAGMA journal_mode = WAL"); } catch { /* 某些文件系统不支持 */ }
  try { db.exec("PRAGMA synchronous = NORMAL"); } catch { /* 同上 */ }
  db.exec(`
    CREATE TABLE IF NOT EXISTS settings (
      user_id    TEXT PRIMARY KEY,
      data       TEXT NOT NULL,
      updated_at INTEGER NOT NULL
    );

    CREATE TABLE IF NOT EXISTS sessions (
      id                    TEXT PRIMARY KEY,
      user_id               TEXT NOT NULL,
      title                 TEXT,
      created_at            TEXT,
      updated_at            TEXT,
      model                 TEXT,
      workspace             TEXT,
      summary               TEXT,
      last_summarized_index INTEGER,
      is_synced             INTEGER,
      -- 归档状态（2026-12-23）：DSH 会话由电脑端 DSH 的归档集合决定，中继只存这个布尔；
      -- 普通对话永远是 0。只用于侧边栏 / 会话管理的筛选，不代表删除。
      archived              INTEGER NOT NULL DEFAULT 0
    );
    CREATE INDEX IF NOT EXISTS idx_sessions_user ON sessions(user_id, updated_at);

    CREATE TABLE IF NOT EXISTS messages (
      id                TEXT PRIMARY KEY,
      session_id        TEXT NOT NULL,
      user_id           TEXT NOT NULL,
      seq               INTEGER NOT NULL,
      role              TEXT,
      sender            TEXT,
      content           TEXT,
      text              TEXT,
      reasoning_content TEXT,
      thought           TEXT,
      created_at        TEXT,
      timestamp         TEXT,
      elapsed_seconds   REAL,
      attachments       TEXT,
      status            TEXT,
      is_agent_mode     INTEGER,
      agent_execution   TEXT,
      file_transfer     TEXT
    );
    CREATE INDEX IF NOT EXISTS idx_messages_user_session ON messages(user_id, session_id, seq);
    CREATE INDEX IF NOT EXISTS idx_messages_session_created ON messages(session_id, created_at);

    -- 第三期：剩下 6 个「整份读写」的小文件。
    -- 不拆字段、整份 JSON 存一格 —— 它们本来就是「读全量 → 改 → 写全量」，
    -- 拆成列只会把语义改掉，而收益是 0（这些文件最大的才 1.5 KB）。
    CREATE TABLE IF NOT EXISTS kv (
      key        TEXT PRIMARY KEY,
      data       TEXT NOT NULL,
      updated_at INTEGER NOT NULL
    );

    -- 音乐曲库（2026-11-29）。
    --
    -- 只存**元数据**，音频本体在 messages_data/music/<user_id>/<id>.<ext>。
    -- 为什么不把路径存进来：路径可以由 (user_id, id, ext) 三个字段完全推出来，
    -- 多存一份就等于多一个会漂移的真相（改名、换盘、迁移都要同步改它）。
    --
    -- sha256 用来去重：同一首歌重复上传只占一份磁盘，客户端缓存也按它做键
    -- （换设备、重装 App 都能命中同一份缓存）。
    CREATE TABLE IF NOT EXISTS music_tracks (
      id          TEXT PRIMARY KEY,
      user_id     TEXT NOT NULL,
      title       TEXT,
      artist      TEXT,
      album       TEXT,
      duration_ms INTEGER,
      size        INTEGER NOT NULL,
      mime        TEXT,
      ext         TEXT NOT NULL,
      sha256      TEXT NOT NULL,
      created_at  INTEGER NOT NULL,
      -- 歌词（2026-12-13）：跟曲目同一行，删歌时歌词一起没，不会出现孤儿歌词，
      -- 也不需要另造键。NULL = 没有歌词。已有库由下方 PRAGMA 守卫补列。
      lyrics      TEXT
    );
    CREATE INDEX IF NOT EXISTS idx_music_user ON music_tracks(user_id, created_at);
    CREATE UNIQUE INDEX IF NOT EXISTS idx_music_user_sha ON music_tracks(user_id, sha256);

    -- 歌单/红心的跨端权威数据（2026-12-16 起改为服务器管理操作）。
    --
    -- data 仍是整份歌单 JSON（一份就是全部歌单），但**只能由服务端在事务里
    -- 按 op 读-改-写**，不再接受客户端整份覆盖（旧的 PUT 返回 410）。
    -- rev 每次落库 +1；updated_at 用服务端接收时间（不信客户端时钟）。
    CREATE TABLE IF NOT EXISTS music_playlists (
      user_id    TEXT PRIMARY KEY,
      data       TEXT NOT NULL,
      updated_at INTEGER NOT NULL,
      rev        INTEGER NOT NULL DEFAULT 0
    );
    -- 已应用的操作 id（幂等）：同一条操作因响应丢失被重发时不再执行第二遍，
    -- 否则「先重新点赞、再被另一台取消」这类顺序会被迟到的重试打乱。
    CREATE TABLE IF NOT EXISTS music_playlist_ops (
      user_id    TEXT NOT NULL,
      op_id      TEXT NOT NULL,
      rev        INTEGER NOT NULL,
      created_at INTEGER NOT NULL,
      PRIMARY KEY (user_id, op_id)
    );

    -- 位置与天气（2026-12-24，#78/#66）
    -- 每个账号只保留**最新一条**位置 + 当前天气/AQI 快照，不存历史轨迹。
    -- weather_refresher 按最新位置刷新；坐标属于隐私数据，由注销流程一并删除。
    CREATE TABLE IF NOT EXISTS weather_state (
      user_id    TEXT PRIMARY KEY,
      data       TEXT NOT NULL,
      updated_at INTEGER NOT NULL
    );

    -- 文件互传（#69，2026-12-29）
    -- 独立于聊天消息的收件箱：文件本体在 messages_data/file_transfers/<user>/<stored_name>，
    -- 原始文件名只做展示/下载头（file_name），存储名一律服务端随机 hex（stored_name）。
    -- status：uploading（分片在 .tmp/<id>/ 里，不可下载）→ ready（合并完成，可下载）。
    -- 保留期 90 天与聊天媒体共用清理；删记录时先删物理文件再删行，不留孤儿。
    CREATE TABLE IF NOT EXISTS file_transfers (
      id            TEXT PRIMARY KEY,
      user_id       TEXT NOT NULL,
      file_name     TEXT NOT NULL,
      size          INTEGER NOT NULL,
      mime          TEXT NOT NULL DEFAULT 'application/octet-stream',
      sha256        TEXT,
      stored_name   TEXT NOT NULL,
      status        TEXT NOT NULL DEFAULT 'uploading',
      created_at    INTEGER NOT NULL,
      uploaded_at   INTEGER,
      source_device TEXT
    );
    CREATE INDEX IF NOT EXISTS idx_file_transfers_user ON file_transfers(user_id, created_at DESC, id DESC);
  `);
  // 老库补 rev 列（2026-12-16）。守卫理由同下面的 lyrics / cover_state：
  // SQLite 没有 ADD COLUMN IF NOT EXISTS，已有的老库不能重复 ALTER。
  const playlistCols = db.prepare("PRAGMA table_info(music_playlists)").all() as Array<{ name: string }>;
  if (!playlistCols.some((c) => c.name === "rev")) {
    db.exec("ALTER TABLE music_playlists ADD COLUMN rev INTEGER NOT NULL DEFAULT 0");
    console.log("[Music] music_playlists 已补 rev 列");
  }
  // 老库补 lyrics 列。⚠️ SQLite 没有 `ADD COLUMN IF NOT EXISTS`，无条件 ALTER 会在
  // 第二次启动时报 duplicate column name —— 这里在启动路径上，报错 = 中继起不来。
  // 所以必须先查 PRAGMA，确认没有这一列才加。老数据保持 NULL（= 无歌词），不回填。
  const musicCols = db.prepare("PRAGMA table_info(music_tracks)").all() as Array<{ name: string }>;
  if (!musicCols.some((c) => c.name === "lyrics")) {
    db.exec("ALTER TABLE music_tracks ADD COLUMN lyrics TEXT");
    console.log("[Music] music_tracks 已补 lyrics 列");
  }
  // 老库补 cover_state 列（2026-12-14）。守卫理由同上。
  // NULL = 还没尝试抠封面（历史曲目都是这个状态，首次请求封面时按需补）；
  // 'ok' = 已抠出并落成 <id>.cover；'none' = 音频里确实没有内嵌图。
  if (!musicCols.some((c) => c.name === "cover_state")) {
    db.exec("ALTER TABLE music_tracks ADD COLUMN cover_state TEXT");
    console.log("[Music] music_tracks 已补 cover_state 列");
  }
  // 老库补 archived 列（2026-12-23，DSH 会话归档筛选）。守卫理由同上：已有老库不能重复 ALTER。
  const sessCols = db.prepare("PRAGMA table_info(sessions)").all() as Array<{ name: string }>;
  if (!sessCols.some((c) => c.name === "archived")) {
    db.exec("ALTER TABLE sessions ADD COLUMN archived INTEGER NOT NULL DEFAULT 0");
    console.log("[Sessions] sessions 已补 archived 列");
  }
  // 老库补 file_transfer 列（2026-12-29，文件互传会话的文件卡片元数据）。
  // 守卫理由同上；NULL = 普通消息（不是文件卡片）。
  const msgCols = db.prepare("PRAGMA table_info(messages)").all() as Array<{ name: string }>;
  if (!msgCols.some((c) => c.name === "file_transfer")) {
    db.exec("ALTER TABLE messages ADD COLUMN file_transfer TEXT");
    console.log("[Messages] messages 已补 file_transfer 列");
  }
  // 2026-12-23 起中继不再保存 DSH 会话的消息（只存会话目录，消息由桥接实时转发 / 按需取）。
  // 老库里以前由 import-dsh 写进来的 dsh: 消息按新口径清掉，避免服务器继续留一份。
  const purgedDshMsgs = db.prepare("DELETE FROM messages WHERE session_id LIKE 'dsh:%'").run() as any;
  if (purgedDshMsgs && purgedDshMsgs.changes) {
    console.log(`[DSH] 已清理中继遗留的 ${purgedDshMsgs.changes} 条 DSH 消息（新策略：只存目录不存消息）`);
  }
  settingsDb = db;
  return db;
};

/**
 * 一次性迁移：settings.json → settings 表。
 *
 * 只在表为空时执行，所以重启多少次也只迁一次。**JSON 原文件保留不动**。
 * 返回迁移的账号数，供启动日志显示；失败抛错，由调用方决定是否阻断启动。
 */
const migrateSettingsJsonToDb = async (): Promise<number> => {
  const db = getDb();
  const row = db.prepare("SELECT COUNT(*) AS n FROM settings").get() as { n: number } | undefined;
  if ((row?.n ?? 0) > 0) return 0;                       // 库里已有数据，不重复迁
  const raw = await safeReadJSON<Record<string, any>>(SETTINGS_FILE, {});
  const uids = Object.keys(raw || {});
  if (uids.length === 0) return 0;                        // 源文件没有，没什么可迁
  const stmt = db.prepare("INSERT OR REPLACE INTO settings (user_id, data, updated_at) VALUES (?, ?, ?)");
  const now = Date.now();
  db.exec("BEGIN");
  try {
    for (const uid of uids) stmt.run(uid, JSON.stringify(raw[uid] ?? {}), now);
    db.exec("COMMIT");
  } catch (err) {
    try { db.exec("ROLLBACK"); } catch { /* 已经回滚了 */ }
    throw err;
  }
  return uids.length;
};

/**
 * 一次性迁移：`messages_v2.json` + `sessions_v2.json` → `messages` / `sessions` 表。
 *
 * **两张必须一起迁** —— 消息靠 `sessionId` 关联会话，分开迁会出现「有消息没会话」。
 * 只在目标表为空时执行；**JSON 原文件保留不动**（回滚依据）。
 *
 * `seq` 按数组顺序编号（从 1 开始），与现有「seq = 下标 + 1」的语义一致。
 * 「占位 → 最终版本要换新 seq」靠把消息挪到数组末尾的做法，**这里原样保留** ——
 * 真正的自增 seq 是另一件事（要改 12 处调用点）。
 */
const migrateMessagesJsonToDb = async (): Promise<{ sessions: number; messages: number }> => {
  const db = getDb();
  const sessCount = (db.prepare("SELECT COUNT(*) AS n FROM sessions").get() as { n: number } | undefined)?.n ?? 0;
  const msgCount = (db.prepare("SELECT COUNT(*) AS n FROM messages").get() as { n: number } | undefined)?.n ?? 0;
  if (sessCount > 0 || msgCount > 0) return { sessions: 0, messages: 0 };   // 已有数据，不重复迁

  const sessionsJson = await safeReadJSON<Record<string, any[]>>(SESSIONS_FILE, {});
  const messagesJson = await safeReadJSON<Record<string, any[]>>(MESSAGES_FILE, {});

  const insSess = db.prepare(`INSERT OR REPLACE INTO sessions
    (id, user_id, title, created_at, updated_at, model, workspace, summary, last_summarized_index, is_synced)
    VALUES (?,?,?,?,?,?,?,?,?,?)`);
  const insMsg = db.prepare(`INSERT OR REPLACE INTO messages
    (id, session_id, user_id, seq, role, sender, content, text, reasoning_content, thought,
     created_at, timestamp, elapsed_seconds, attachments, status, is_agent_mode, agent_execution, file_transfer)
    VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)`);

  let nSess = 0;
  let nMsg = 0;
  db.exec("BEGIN");
  try {
    for (const [uid, arr] of Object.entries(sessionsJson)) {
      if (!Array.isArray(arr)) continue;
      for (const s of arr) {
        if (!s || !s.id) continue;
        insSess.run(
          String(s.id), uid, s.title ?? null, s.createdAt ?? null, s.updatedAt ?? null,
          s.model ?? null,
          s.workspace == null ? null : JSON.stringify(s.workspace),
          s.summary ?? null,
          typeof s.lastSummarizedIndex === "number" ? s.lastSummarizedIndex : null,
          s.isSynced ? 1 : 0,
        );
        nSess++;
      }
    }
    for (const [uid, arr] of Object.entries(messagesJson)) {
      if (!Array.isArray(arr)) continue;
      arr.forEach((m: any, i: number) => {
        if (!m || !m.id) return;
        insMsg.run(
          String(m.id), String(m.sessionId ?? ""), uid, i + 1,
          m.role ?? null, m.sender ?? null, m.content ?? null, m.text ?? null,
          m.reasoningContent ?? null, m.thought ?? null,
          m.createdAt ?? null, m.timestamp ?? null,
          typeof m.elapsedSeconds === "number" ? m.elapsedSeconds : null,
          m.attachments == null ? null : JSON.stringify(m.attachments),
          m.status ?? null, m.isAgentMode ? 1 : 0,
          m.agentExecution == null ? null : JSON.stringify(m.agentExecution),
          m.fileTransfer == null ? null : JSON.stringify(m.fileTransfer),
        );
        nMsg++;
      });
    }
    db.exec("COMMIT");
  } catch (err) {
    try { db.exec("ROLLBACK"); } catch { /* 已经回滚了 */ }
    throw err;
  }
  return { sessions: nSess, messages: nMsg };
};

/** 读全量设置（自动解密密钥字段）。所有读设置的地方都应走这里。 */
const loadSettingsFile = async (): Promise<Record<string, any>> => {
  const db = getDb();
  const rows = db.prepare("SELECT user_id, data FROM settings").all() as Array<{ user_id: string; data: string }>;
  const out: Record<string, any> = {};
  for (const r of rows) {
    try {
      out[r.user_id] = mapSettingsSecrets(JSON.parse(r.data || "{}"), "dec");
    } catch (err: any) {
      // 单条坏数据不该让所有人读不到设置
      console.error(`[DB] 账号 ${r.user_id} 的设置解不开（已跳过）:`, err?.message ?? err);
    }
  }
  return out;
};

/** 写全量设置（自动加密密钥字段）。所有写设置的地方都应走这里。 */
const saveSettingsFile = async (allSettings: Record<string, any>): Promise<void> => {
  const db = getDb();
  const entries = Object.entries(allSettings || {});
  const stmt = db.prepare("INSERT OR REPLACE INTO settings (user_id, data, updated_at) VALUES (?, ?, ?)");
  const now = Date.now();
  db.exec("BEGIN");
  try {
    for (const [uid, record] of entries) {
      stmt.run(uid, JSON.stringify(mapSettingsSecrets(splitSettingsMedia(record), "enc")), now);
    }
    // 保持原 JSON 版的"整份覆盖"语义：不在本次写入里的账号要删掉，
    // 否则注销账号后它的设置会永远留在库里。
    if (entries.length === 0) {
      db.exec("DELETE FROM settings");
    } else {
      const keep = entries.map(([uid]) => uid);
      const placeholders = keep.map(() => "?").join(",");
      db.prepare(`DELETE FROM settings WHERE user_id NOT IN (${placeholders})`).run(...keep as any);
    }
    db.exec("COMMIT");
  } catch (err) {
    try { db.exec("ROLLBACK"); } catch { /* 已经回滚了 */ }
    throw err;
  }
};

// ==================== 设置里的三张图拆成静态文件（第三期 11.1 第一步） ====================
//
// 为什么拆：customBackground(416 KB) + userAvatar(47 KB) + aiAvatar(25 KB)，
// 三个 base64 字段占整份设置的 99.6%（实测 487749 / 489548 字符）。
//
// 这一步**只做服务端**：落盘成文件、库里存 `media:v1:<hash>.<ext>`，
// 读设置时再拼回 `data:image/...;base64,...` —— **对 App 完全透明，一个字不用改**。
//
// ⚠️ 性能收益这一步拿不到（读设置仍要读那 487 KB 文件），但**结构问题解决了**；
// 真正的收益要等 App 改成"按 id 取图"（下一步，要打包）。
//
// ⚠️ 内容寻址：文件名 = sha256 前 16 位 + 扩展名，同一张图只存一份。
// 现在不做清理 —— 宁可多留文件，也不误删用户自己设的背景和头像。
const SETTINGS_MEDIA_DIR = path.join(DATA_DIR, "settings_media");
const MEDIA_REF_PREFIX = "media:v1:";
const MEDIA_FIELDS = ["customBackground", "userAvatar", "aiAvatar", "splashImage"] as const;
/** 刚写入的设置图片留出缓冲时间，避免上传与设置保存之间的短暂间隙造成误删。 */
const SETTINGS_MEDIA_ORPHAN_GRACE_MS = 24 * 60 * 60 * 1000;

/** `data:image/jpeg;base64,...` → 扩展名。认不出就 bin。 */
const mediaExtOf = (dataUri: string): string => {
  const m = /^data:image\/([a-z0-9.+-]+);base64,/i.exec(dataUri);
  if (!m) return "bin";
  const t = m[1].toLowerCase();
  if (t === "jpeg") return "jpg";
  if (t === "svg+xml") return "svg";
  return t.replace(/[^a-z0-9]/g, "") || "bin";
};

/** 扩展名 → 回填 data URI 时用的 MIME 子类型。 */
const mediaMimeOf = (ext: string): string => (ext === "jpg" ? "jpeg" : ext);

/** 把一张 `data:image/...;base64,...` 落盘，返回引用。失败返回 null（调用方保留原值）。 */
const persistMediaField = (dataUri: string): string | null => {
  try {
    const commaAt = dataUri.indexOf(",");
    if (commaAt < 0) return null;
    const buf = Buffer.from(dataUri.slice(commaAt + 1), "base64");
    if (buf.length === 0) return null;
    const hash = createHash("sha256").update(buf).digest("hex").slice(0, 16);
    const fileName = `${hash}.${mediaExtOf(dataUri)}`;
    fsSync.mkdirSync(SETTINGS_MEDIA_DIR, { recursive: true });
    const full = path.join(SETTINGS_MEDIA_DIR, fileName);
    if (!fsSync.existsSync(full)) {
      // 先写临时文件再改名：中途断电不会留下半张图
      const tmp = `${full}.tmp.${Math.random().toString(36).slice(2, 8)}`;
      fsSync.writeFileSync(tmp, buf);
      fsSync.renameSync(tmp, full);
    }
    return `${MEDIA_REF_PREFIX}${fileName}`;
  } catch (err: any) {
    console.error("[Settings] 图片落盘失败（保留 base64 原值）:", err?.message ?? err);
    return null;
  }
};

/** 把引用还原成 `data:image/...;base64,...`。文件缺失返回 null（保留引用，等文件回来）。 */
const resolveMediaField = (ref: string): string | null => {
  try {
    const fileName = ref.slice(MEDIA_REF_PREFIX.length);
    // 防路径穿越：只认 <hex>.<ext>
    if (!/^[a-f0-9]+\.[a-z0-9]+$/i.test(fileName)) return null;
    const full = path.join(SETTINGS_MEDIA_DIR, fileName);
    if (!fsSync.existsSync(full)) return null;
    const buf = fsSync.readFileSync(full);
    const ext = fileName.split(".").pop() ?? "bin";
    return `data:image/${mediaMimeOf(ext)};base64,${buf.toString("base64")}`;
  } catch (err: any) {
    console.error("[Settings] 图片还原失败:", err?.message ?? err);
    return null;
  }
};

/** 写设置前：三张图从 base64 换成引用（返回新对象，不动调用方的）。 */
const splitSettingsMedia = (record: any): any => {
  if (record === null || typeof record !== "object") return record;
  const copy: any = { ...record };
  for (const field of MEDIA_FIELDS) {
    const v = copy[field];
    if (typeof v !== "string" || v.length === 0) continue;
    if (v.startsWith(MEDIA_REF_PREFIX)) continue;   // 已经是引用
    if (!v.startsWith("data:image/")) continue;      // 不是内嵌图（可能是本地路径）
    const ref = persistMediaField(v);
    if (ref) copy[field] = ref;
  }
  return copy;
};

/** 读设置后：引用还原成 base64（App 读到的和以前一模一样）。 */
const joinSettingsMedia = (record: any): any => {
  if (record === null || typeof record !== "object") return record;
  const copy: any = { ...record };
  for (const field of MEDIA_FIELDS) {
    const v = copy[field];
    if (typeof v !== "string" || !v.startsWith(MEDIA_REF_PREFIX)) continue;
    const dataUri = resolveMediaField(v);
    if (dataUri) copy[field] = dataUri;
  }
  return copy;
};

/**
 * 清理 settings_media 中已无任何设置引用的孤儿文件。
 * 默认 dry-run；只有显式传入 { dryRun: false } 才会删除文件。
 */
const cleanupOrphanSettingsMedia = async (
  options: { dryRun?: boolean } = {},
): Promise<{ dryRun: boolean; referenced: number; candidates: string[]; deleted: string[]; skippedRecent: number }> => {
  const dryRun = options.dryRun !== false;
  const allSettings = await loadSettingsFile();
  const referenced = new Set<string>();
  for (const record of Object.values(allSettings)) {
    if (!record || typeof record !== "object") continue;
    for (const field of MEDIA_FIELDS) {
      const value = (record as any)[field];
      if (typeof value !== "string" || !value.startsWith(MEDIA_REF_PREFIX)) continue;
      const fileName = value.slice(MEDIA_REF_PREFIX.length);
      if (/^[a-f0-9]+\.[a-z0-9]+$/i.test(fileName)) referenced.add(fileName);
    }
  }

  const candidates: string[] = [];
  const deleted: string[] = [];
  let skippedRecent = 0;
  const entries = await fs.readdir(SETTINGS_MEDIA_DIR).catch((err: NodeJS.ErrnoException) => {
    if (err.code === "ENOENT") return [];
    throw err;
  });
  const cutoff = Date.now() - SETTINGS_MEDIA_ORPHAN_GRACE_MS;
  for (const fileName of entries) {
    if (!/^[a-f0-9]+\.[a-z0-9]+$/i.test(fileName) || referenced.has(fileName)) continue;
    const fullPath = path.join(SETTINGS_MEDIA_DIR, fileName);
    let stat;
    try { stat = await fs.lstat(fullPath); } catch { continue; }
    if (!stat.isFile()) continue;
    if (stat.mtimeMs > cutoff) { skippedRecent++; continue; }
    candidates.push(fileName);
    if (!dryRun) {
      try {
        await fs.unlink(fullPath);
        deleted.push(fileName);
      } catch (err: any) {
        if (err?.code !== "ENOENT") throw err;
      }
    }
  }
  return { dryRun, referenced: referenced.size, candidates, deleted, skippedRecent };
};

/** 可调用的清理入口；调用方需显式选择是否实际删除。 */
const runSettingsMediaCleanup = async (dryRun = true): Promise<void> => {
  try {
    const result = await cleanupOrphanSettingsMedia({ dryRun });
    console.log(`[SettingsMedia] ${result.dryRun ? "dry-run" : "删除完成"}: 引用 ${result.referenced} 个，候选 ${result.candidates.length} 个，跳过最近新增 ${result.skippedRecent} 个`);
    if (result.candidates.length > 0) console.log(`[SettingsMedia] 孤儿文件: ${result.candidates.join(", ")}`);
  } catch (err: any) {
    console.error("[SettingsMedia] 孤儿文件清理失败:", err?.message ?? err);
  }
};

/**
 * 一次性迁移：把库里已经存在的三张 base64 图拆成文件。
 *
 * 已经是引用就跳过 → 可以反复调用。**不删任何原有文件**（JSON 备份里那份 base64 还在）。
 */
const migrateSettingsMediaToFiles = async (): Promise<number> => {
  const db = getDb();
  const rows = db.prepare("SELECT user_id, data FROM settings").all() as Array<{ user_id: string; data: string }>;
  const stmt = db.prepare("INSERT OR REPLACE INTO settings (user_id, data, updated_at) VALUES (?, ?, ?)");
  let moved = 0;
  for (const r of rows) {
    let record: any;
    try { record = JSON.parse(r.data || "{}"); } catch { continue; }
    const next = splitSettingsMedia(record);
    if (JSON.stringify(next) === JSON.stringify(record)) continue;   // 没变
    stmt.run(r.user_id, JSON.stringify(next), Date.now());
    moved++;
  }
  return moved;
};

// ==================== 消息 / 会话的统一读写入口（第二期） ====================
//
// 第一阶段先把 15 个各自摸文件的地方收成这 4 个函数（内部还是 JSON），
// 第二阶段（2026-11-18 起）内部换成 SQLite，**调用点一行没动**。
//
// 语义保持与 JSON 版一致：
//   · 读 = 整份取出，按 user 分组、组内按 seq 升序（等价于原来的"数组顺序"）
//   · 写 = 整份覆盖（先清空再插入）—— 原 JSON 版也是整份写回，行为等价
//   · `seq` 仍按数组顺序编号，「占位→最终版本靠挪到末尾换 seq」的逻辑原样保留
//
// ⚠️ 「整份覆盖」在消息涨到几千条时会慢。这是**已知的、有意为之**的取舍：
// 第一阶段的目标是"换存储不换行为"，等真到那个量级再改成增量写。

/**
 * 行 → 消息对象。
 *
 * ⚠️ 这里**不能**写 `r.xxx ?? undefined`：SQL 的 NULL 对应 JS 的 `null`，
 * 而 `??` 会把 null 也转成 undefined，导致「字段从 null 变成不存在」——
 * 发回客户端的 JSON 会少键（2026-11-18 实测踩到，逐字段比对时 15 条全差）。
 * 直接取列值即可：数据库的 NULL 就是 JSON 里的 null。
 */
const rowToMessage = (r: any): any => ({
  id: r.id,
  sessionId: r.session_id,
  role: r.role,
  sender: r.sender,
  content: r.content,
  text: r.text,
  reasoningContent: r.reasoning_content,
  thought: r.thought,
  createdAt: r.created_at,
  timestamp: r.timestamp,
  elapsedSeconds: r.elapsed_seconds,
  attachments: r.attachments == null ? null : JSON.parse(r.attachments),
  status: r.status,
  isAgentMode: !!r.is_agent_mode,
  agentExecution: r.agent_execution == null ? null : JSON.parse(r.agent_execution),
  ...(r.file_transfer == null ? {} : { fileTransfer: JSON.parse(r.file_transfer) }),
});

/** 行 → 会话对象。同上，不要用 `?? undefined`。 */
const rowToSession = (r: any): any => ({
  id: r.id,
  title: r.title,
  createdAt: r.created_at,
  updatedAt: r.updated_at,
  model: r.model,
  workspace: r.workspace == null ? null : JSON.parse(r.workspace),
  summary: r.summary,
  lastSummarizedIndex: r.last_summarized_index,
  isSynced: !!r.is_synced,
  archived: !!r.archived,
});

const loadMessages = async (): Promise<Record<string, any[]>> => {
  const db = getDb();
  const rows = db.prepare("SELECT * FROM messages ORDER BY user_id, seq").all() as any[];
  const out: Record<string, any[]> = {};
  for (const r of rows) {
    if (!out[r.user_id]) out[r.user_id] = [];
    out[r.user_id].push(rowToMessage(r));
  }
  return out;
};

const saveMessages = async (all: Record<string, any[]>): Promise<void> => {
  const db = getDb();
  const stmt = db.prepare(`INSERT OR REPLACE INTO messages
    (id, session_id, user_id, seq, role, sender, content, text, reasoning_content, thought,
     created_at, timestamp, elapsed_seconds, attachments, status, is_agent_mode, agent_execution, file_transfer)
    VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)`);
  db.exec("BEGIN");
  try {
    db.exec("DELETE FROM messages");            // 整份覆盖，与原 JSON 版等价
    for (const [uid, arr] of Object.entries(all || {})) {
      if (!Array.isArray(arr)) continue;
      arr.forEach((m: any, i: number) => {
        if (!m || !m.id) return;
        // 2026-12-23：DSH 会话的消息一律不落中继（只存会话目录）。别的路径误传进来也挡在这里。
        if (String(m.sessionId ?? "").startsWith("dsh:")) return;
        stmt.run(
          String(m.id), String(m.sessionId ?? ""), uid, i + 1,
          m.role ?? null, m.sender ?? null, m.content ?? null, m.text ?? null,
          m.reasoningContent ?? null, m.thought ?? null,
          m.createdAt ?? null, m.timestamp ?? null,
          typeof m.elapsedSeconds === "number" ? m.elapsedSeconds : null,
          m.attachments == null ? null : JSON.stringify(m.attachments),
          m.status ?? null, m.isAgentMode ? 1 : 0,
          m.agentExecution == null ? null : JSON.stringify(m.agentExecution),
          m.fileTransfer == null ? null : JSON.stringify(m.fileTransfer),
        );
      });
    }
    db.exec("COMMIT");
  } catch (err) {
    try { db.exec("ROLLBACK"); } catch { /* 已经回滚了 */ }
    throw err;
  }
};

const loadSessions = async (): Promise<Record<string, any[]>> => {
  const db = getDb();
  const rows = db.prepare("SELECT * FROM sessions ORDER BY user_id, updated_at").all() as any[];
  const out: Record<string, any[]> = {};
  for (const r of rows) {
    if (!out[r.user_id]) out[r.user_id] = [];
    out[r.user_id].push(rowToSession(r));
  }
  return out;
};

const saveSessions = async (all: Record<string, any[]>): Promise<void> => {
  const db = getDb();
  const stmt = db.prepare(`INSERT OR REPLACE INTO sessions
    (id, user_id, title, created_at, updated_at, model, workspace, summary, last_summarized_index, is_synced, archived)
    VALUES (?,?,?,?,?,?,?,?,?,?,?)`);
  db.exec("BEGIN");
  try {
    db.exec("DELETE FROM sessions");
    for (const [uid, arr] of Object.entries(all || {})) {
      if (!Array.isArray(arr)) continue;
      for (const s of arr) {
        if (!s || !s.id) continue;
        stmt.run(
          String(s.id), uid, s.title ?? null, s.createdAt ?? null, s.updatedAt ?? null,
          s.model ?? null,
          s.workspace == null ? null : JSON.stringify(s.workspace),
          s.summary ?? null,
          typeof s.lastSummarizedIndex === "number" ? s.lastSummarizedIndex : null,
          s.isSynced ? 1 : 0,
          s.archived ? 1 : 0,
        );
      }
    }
    db.exec("COMMIT");
  } catch (err) {
    try { db.exec("ROLLBACK"); } catch { /* 已经回滚了 */ }
    throw err;
  }
};

// ==================== 剩下 6 个「整份读写」小文件的统一入口（第三期） ====================
//
// 这批文件有几个共同点，决定了迁法：
//   · 全都是「读全量 → 改 → 写全量」，没有任何按字段查询的需求
//   · 最大的 model_limits.json 才 1.5 KB
//   · 其中 login_attempts / pending-decisions 用的是**同步** fs API
//
// 所以不拆表、整份 JSON 存进 kv 表的一格：语义完全不变，
// 而 node:sqlite 本身是同步 API，那两处同步调用也能无缝换过来。
//
// ⚠️ 用**文件名**而不是常量做键：这些常量分散在文件各处（其中两个定义在 1400 行之后），
// 用常量会碰到"还没初始化就被引用"（TDZ）。
const KV_FILE_NAMES: Record<string, string> = {
  "users.json": "users",
  "active_sessions.json": "active_sessions",
  "deletion_signals.json": "deletion_signals",
  "model_limits.json": "model_limits",
  "pending-decisions.json": "pending_decisions",
  "login_attempts.json": "login_attempts",
};

/** 这个文件走数据库吗？走就返回 kv 表的键，否则 null。 */
const kvKeyFor = (filePath: string): string | null =>
  KV_FILE_NAMES[path.basename(filePath)] ?? null;

/**
 * 同步读一份「整份」存储。
 *
 * 没迁的文件仍然读文件、迁了的读 kv 表 —— 调用方不需要知道有没有迁。
 */
const readStoreSync = (filePath: string, fallback: any): any => {
  const key = kvKeyFor(filePath);
  if (key === null) {
    try { return JSON.parse(fsSync.readFileSync(filePath, "utf-8")); } catch { return fallback; }
  }
  try {
    const db = getDb();
    const row = db.prepare("SELECT data FROM kv WHERE key = ?").get(key) as { data: string } | undefined;
    if (!row) return fallback;
    return JSON.parse(row.data);
  } catch (err: any) {
    console.error(`[DB] 读 kv(${key}) 失败，退回默认值:`, err?.message ?? err);
    return fallback;
  }
};

/** 同步写一份「整份」存储。 */
const writeStoreSync = (filePath: string, value: any): void => {
  const key = kvKeyFor(filePath);
  if (key === null) {
    fsSync.writeFileSync(filePath, JSON.stringify(value, null, 2), "utf-8");
    return;
  }
  const db = getDb();
  db.prepare("INSERT OR REPLACE INTO kv (key, data, updated_at) VALUES (?, ?, ?)")
    .run(key, JSON.stringify(value), Date.now());
};

/** 异步包装：给原本用 `await safeReadJSON(...)` 的地方用，调用点一个字不用改。 */
const readStore = async <T>(filePath: string, fallback: T): Promise<T> =>
  readStoreSync(filePath, fallback) as T;

const writeStore = async (filePath: string, value: any): Promise<void> => {
  writeStoreSync(filePath, value);
};

/**
 * 一次性迁移：6 个 JSON 小文件 → kv 表。
 *
 * 逐个判断，某个键已经有了就跳过（所以可以反复调用、也可以分批）。
 * **JSON 原文件保留不动**（回滚依据）。
 */
const migrateSmallFilesToDb = async (): Promise<string[]> => {
  const db = getDb();
  const migrated: string[] = [];
  for (const [fileName, key] of Object.entries(KV_FILE_NAMES)) {
    const exists = db.prepare("SELECT 1 AS x FROM kv WHERE key = ?").get(key);
    if (exists) continue;                              // 已迁过
    const filePath = path.join(DATA_DIR, fileName);
    let raw: any;
    try {
      raw = JSON.parse(fsSync.readFileSync(filePath, "utf-8"));
    } catch {
      continue;                                       // 文件不存在或内容坏了，跳过
    }
    db.prepare("INSERT OR REPLACE INTO kv (key, data, updated_at) VALUES (?, ?, ?)")
      .run(key, JSON.stringify(raw), Date.now());
    migrated.push(fileName);
  }
  return migrated;
};

/**
 * 检查一条**未解密**的原始设置记录里，是否还有明文密钥字段。
 *
 * ⚠️ 必须拿原始密文比，不能拿"加密后的结果"比 —— AES-GCM 每次加密都用随机 IV，
 * 同一明文加密两次永远不相等，那样判断会让本函数每次启动都误报"有明文"、
 * 把整份设置重写一遍（2026-11-18 实测踩到：重启后 updated_at 每次都变）。
 */
const hasPlaintextSecret = (record: any): boolean => {
  if (record === null || typeof record !== "object") return false;
  for (const field of SECRET_FIELDS) {
    const v = record[field];
    if (typeof v === "string" && v.length > 0 && !v.startsWith(SECRET_PREFIX)) return true;
  }
  if (Array.isArray(record.apiEndpoints)) {
    for (const ep of record.apiEndpoints) {
      if (ep === null || typeof ep !== "object") continue;
      const v = ep.apiKey;
      if (typeof v === "string" && v.length > 0 && !v.startsWith(SECRET_PREFIX)) return true;
    }
  }
  return false;
};

/**
 * 一次性迁移：把历史遗留的明文密钥原地加密。
 * 返回加密了几条，供启动日志显示；失败不影响启动。
 *
 * ⚠️ 2026-11-18：设置已迁进 SQLite，这里改成直接读库里的**原始 data**（不解密），
 * 靠 `hasPlaintextSecret()` 判断有没有明文。逻辑幂等：全是 `enc:v1:` 时一次写都不会发生。
 */
const migratePlaintextSecrets = async (): Promise<number> => {
  if (!STORE_API_KEYS) return 0;
  try {
    const db = getDb();
    const rows = db.prepare("SELECT user_id, data FROM settings").all() as Array<{ user_id: string; data: string }>;
    let plaintextUsers = 0;
    const all: Record<string, any> = {};
    for (const r of rows) {
      let rec: any;
      try {
        rec = JSON.parse(r.data || "{}");
      } catch {
        continue;                                  // 坏数据留给 loadSettingsFile 报
      }
      all[r.user_id] = rec;
      if (hasPlaintextSecret(rec)) plaintextUsers++;
    }
    if (plaintextUsers > 0) {
      // 走 saveSettingsFile：它会 mapSettingsSecrets("enc") 加密后写回
      await saveSettingsFile(all);
      console.log(`[Secrets] 已把 ${plaintextUsers} 个账号的明文密钥迁移为密文（AES-256-GCM）`);
    }
    return plaintextUsers;
  } catch (err: any) {
    console.error("[Secrets] 明文密钥迁移失败:", err?.message ?? err);
    return 0;
  }
};

// ==================== 数据保留期（自动清理） ====================
//
// 为什么要有：中国《个人信息保护法》第 19 条要求"保存期限应当为实现处理目的所
// 必要的最短时间"；永久保存是最容易被质疑的一档，而且泄露时"能翻出三年前的聊天
// 记录"和"只有最近半年"完全不是一个量级（关系到"重大过失"的认定，而重大过失
// 不受免责条款保护）。默认值可用环境变量调整，设 0 = 永久保存、不做清理。
const MESSAGE_RETENTION_DAYS = Number((process.env.MESSAGE_RETENTION_DAYS ?? "180").trim());
const MEDIA_RETENTION_DAYS = Number((process.env.MEDIA_RETENTION_DAYS ?? "90").trim());
/** 清理巡检间隔（6 小时）；首次在启动 60 秒后跑，避免和启动流程抢 IO。 */
const RETENTION_SWEEP_MS = 6 * 60 * 60 * 1000;
/**
 * 首次巡检延迟（默认 60 秒）。可用环境变量 `RETENTION_SWEEP_INITIAL_DELAY_MS` 覆盖 ——
 * 只给隔离冒烟测试用（临时 cwd + 临时端口，不想真等 60 秒）；生产别改，保持默认。
 */
const RETENTION_SWEEP_INITIAL_DELAY_MS = Number(process.env.RETENTION_SWEEP_INITIAL_DELAY_MS) > 0
  ? Number(process.env.RETENTION_SWEEP_INITIAL_DELAY_MS)
  : 60_000;

// ==================== #17 跨端原图（内容寻址） ====================
//
// 口径（2026-10-23 定、2026-12-22 实现）：
//   · 聊天图片的**原图**存在服务器，按 mediaId = 原图字节的 sha256（hex）内容寻址；
//     消息里的 attachments 仍是原来的字符串（缩略图 base64 + #localPath=...），
//     只在末尾多挂一个 `#mediaId=<sha256>`。另一台设备靠它按需取回原图。
//   · 文字 / 语音引用仍是完整快照（不动）；只有图片走 id。
//   · 清理走**标记清除**：扫所有存活消息的 attachments 收集 mediaId，目录里没人引用
//     且超过宽限期的文件才删。删消息 / 删会话 / 消息保留期清理之后各跑一次；
//     宽限期（24h）是防"刚传完原图、消息还没写进库"的窗口期误删。
//   · 原图放在 messages_media/originals/ 子目录：既有的 90 天媒体清理只扫
//     UPLOADS_DIR 顶层的普通文件（stat.isFile 为 false 的目录会跳过），不会误删原图；
//     原图什么时候删只由引用关系决定 —— 消息满 180 天被清掉后，没人引用的原图
//     会在下一次清理时跟着消失，不会永久保存。
const MEDIA_ORIGINALS_DIR = path.join(UPLOADS_DIR, "originals");
const MEDIA_ID_PATTERN = /^[0-9a-f]{64}$/;
const MEDIA_MAX_BYTES = 30 * 1024 * 1024;
const MEDIA_UNREFERENCED_GRACE_MS = 24 * 60 * 60 * 1000;
const MEDIA_ID_IN_ATTACHMENT = /mediaId=([0-9a-f]{64})/g;

/** 按文件头认图片类型 —— 不信任客户端报的 Content-Type。
 *  名字带 Media 前缀：startServer 里已有一个同名的封面嗅探函数（返回 string|null），
 *  同名会被它的函数声明遮蔽（踩过：垃圾字节被当合法图片存了下来）。 */
const sniffMediaMime = (buf: Buffer): string => {
  if (buf.length >= 3 && buf[0] === 0xff && buf[1] === 0xd8 && buf[2] === 0xff) return "image/jpeg";
  if (buf.length >= 8 && buf[0] === 0x89 && buf[1] === 0x50 && buf[2] === 0x4e && buf[3] === 0x47) return "image/png";
  if (
    buf.length >= 12 &&
    buf.subarray(0, 4).toString("ascii") === "RIFF" &&
    buf.subarray(8, 12).toString("ascii") === "WEBP"
  ) {
    return "image/webp";
  }
  if (buf.length >= 6 && buf.subarray(0, 4).toString("ascii") === "GIF8") return "image/gif";
  return "application/octet-stream";
};

/** 扫所有用户的存活消息，收集被引用的 mediaId。 */
const collectReferencedMediaIds = (all: Record<string, any[]>): Set<string> => {
  const ids = new Set<string>();
  for (const list of Object.values(all || {})) {
    if (!Array.isArray(list)) continue;
    for (const m of list) {
      const atts = m?.attachments;
      if (!Array.isArray(atts)) continue;
      for (const a of atts) {
        if (typeof a !== "string") continue;
        MEDIA_ID_IN_ATTACHMENT.lastIndex = 0;
        let hit: RegExpExecArray | null;
        while ((hit = MEDIA_ID_IN_ATTACHMENT.exec(a))) ids.add(hit[1]);
      }
    }
  }
  return ids;
};

/** 标记清除：删掉没有任何消息引用、且超过宽限期的原图文件。 */
const sweepUnreferencedOriginals = async (opts?: { graceMs?: number }): Promise<number> => {
  const graceMs = opts?.graceMs ?? MEDIA_UNREFERENCED_GRACE_MS;
  let removed = 0;
  try {
    const referenced = collectReferencedMediaIds(await loadMessages());
    const entries = await fs.readdir(MEDIA_ORIGINALS_DIR).catch(() => [] as string[]);
    const now = Date.now();
    for (const name of entries) {
      if (!MEDIA_ID_PATTERN.test(name)) continue;
      if (referenced.has(name)) continue;
      const full = path.join(MEDIA_ORIGINALS_DIR, name);
      try {
        const stat = await fs.stat(full);
        if (!stat.isFile()) continue;
        if (now - stat.mtimeMs < graceMs) continue;
        await fs.unlink(full);
        removed++;
      } catch {
        /* 单个文件失败不影响整体 */
      }
    }
    if (removed > 0) console.log(`[Media] 已清理 ${removed} 个无引用的原图`);
  } catch (err: any) {
    console.error("[Media] 原图清理失败:", err?.message ?? err);
  }
  return removed;
};

/**
 * 【安全】归属校验：这个 mediaId 是否被**该用户自己的**存活消息引用。
 *
 * 原图文件按 sha256 平铺在 originals/ 下（多用户同图会落在同一个文件），
 * 光凭 verifyUserIdentity 只能证明"你是某个登录用户"，证明不了"这张图是发给你的"。
 * 拿到合法 id 的其他账号不该能直取 —— 所以下载前按当前用户的 messages.attachments
 * 精确匹配 mediaId=…，没有引用就当不存在（404，不确认 id 是否存在）。
 * 只看当前用户：同内容被别人也发过时，对方消息里同样带着这个 id，他能取的是自己那份。
 * 只查库不读盘：messages.attachments 就是权威来源（标记清除用的也是它）。
 */
const userReferencesMediaId = (userId: string, mediaId: string): boolean => {
  if (!userId || !MEDIA_ID_PATTERN.test(mediaId)) return false;
  try {
    const db = getDb();
    const rows = db
      .prepare("SELECT attachments FROM messages WHERE user_id = ? AND attachments IS NOT NULL")
      .all(userId) as any[];
    for (const r of rows) {
      const raw = typeof r?.attachments === "string" ? r.attachments : "";
      if (!raw) continue;
      MEDIA_ID_IN_ATTACHMENT.lastIndex = 0;
      let hit: RegExpExecArray | null;
      while ((hit = MEDIA_ID_IN_ATTACHMENT.exec(raw))) {
        if (hit[1] === mediaId) return true;
      }
    }
  } catch (err: any) {
    // fail closed：查不了就当没有引用（宁可 404，也不把别人的图放出去）
    console.error("[Media] 归属校验失败:", err?.message ?? err);
  }
  return false;
};

// ==================== #69 文件互传（2026-12-29） ====================
//
// 设计口径（用户 2026-12-29 拍板，改之前先读这里）：
//   · 独立功能（类 QQ「我的电脑」）：文件存服务器，**不经过模型、不进聊天消息列表、
//     不发给 agent**；记录只存在 file_transfers 表里，App 端单独展示。
//   · 单文件上限 10 GB；分片流式上传（PUT 原始二进制，每片固定 8 MiB，支持断点续传 /
//     幂等重传），下载流式 + HTTP Range。旧的 100 MB multer/base64 上传接口保留不动。
//   · 目录：正式文件 `messages_data/file_transfers/<safeUserId>/<storedName>`；
//     临时分片 `messages_data/file_transfers/.tmp/<uploadId>/<index>.part`。
//     存储名一律用服务端随机 hex，**绝不用客户端文件名/路径拼路径**；原始文件名只进库，
//     用于展示和下载响应头（RFC 5987 编码）。uploadId 与 transferId 是同一个 32 位 hex。
//   · 保留期与聊天媒体共用 90 天口径：优先 FILE_TRANSFER_RETENTION_DAYS，未设置则跟
//     MEDIA_RETENTION_DAYS（默认 90；0 = 永久）。到期清理与用户删除都是「先删物理文件、
//     再删库行」；启动后首次巡检另做一次孤儿扫描（只认本功能自己的随机 hex 文件名）。
//   · 所有接口都走 verifyUserIdentity + SQL 带 user_id 过滤，跨账号一律 404。
const FILE_TRANSFERS_DIR = path.join(DATA_DIR, "file_transfers");
const FILE_TRANSFERS_TMP_DIR = path.join(FILE_TRANSFERS_DIR, ".tmp");
const FILE_TRANSFER_MAX_BYTES = 10 * 1024 * 1024 * 1024; // 10 GB（10737418240）
const FILE_TRANSFER_CHUNK_SIZE = 8 * 1024 * 1024; // 8 MiB（固定；init 返回给客户端，文档写死）
const FILE_TRANSFER_UPLOAD_TTL_MS = 7 * 24 * 60 * 60 * 1000; // 7 天仍未完成的上传作废
const FILE_TRANSFER_ORPHAN_GRACE_MS = 60 * 60 * 1000; // 孤儿文件宽限 1 小时（防误删正在合并的新文件）
const FILE_TRANSFER_ID_RE = /^[0-9a-f]{32}$/;
const FILE_TRANSFER_SHA256_RE = /^[0-9a-f]{64}$/i;
const FILE_TRANSFER_MIME_RE = /^[A-Za-z0-9!#$&^_.+-]+\/[A-Za-z0-9!#$&^_.+-]+$/;
/** 文件互传保留期：优先 FILE_TRANSFER_RETENTION_DAYS，否则沿用媒体保留期（默认 90 天）。 */
const FILE_TRANSFER_RETENTION_DAYS = (() => {
  const raw = (process.env.FILE_TRANSFER_RETENTION_DAYS ?? "").trim();
  if (raw !== "") return Number(raw);
  return Number.isFinite(MEDIA_RETENTION_DAYS) ? MEDIA_RETENTION_DAYS : 90;
})();
/** 正在合并的 uploadId（同一 uploadId 不允许并发 complete）。 */
const fileTransferCompleting = new Set<string>();
/** 每个 uploadId 当前正在写入的分片请求数（合并前必须等它们结束）。 */
const fileTransferActiveChunks = new Map<string, number>();

/** 账号目录名：只保留 [A-Za-z0-9_-]（去掉点号，`..` 变 `__`，不可能穿越）。 */
function fileTransferUserKey(userId: string): string {
  const safe = String(userId || "").replace(/[^A-Za-z0-9_-]/g, "_");
  return safe || "_";
}

/** 该账号的正式文件目录（默认按需创建；解析后必须仍在 FILE_TRANSFERS_DIR 内）。 */
function fileTransferUserDir(userId: string, create = true): string {
  const dir = path.join(FILE_TRANSFERS_DIR, fileTransferUserKey(userId));
  const root = path.resolve(FILE_TRANSFERS_DIR) + path.sep;
  if (!path.resolve(dir).startsWith(root)) throw new Error("invalid file transfer dir");
  if (create) fsSync.mkdirSync(dir, { recursive: true });
  return dir;
}

/** 某个上传任务的临时分片目录（uploadId 必须先过 hex 校验，防路径穿越）。 */
function fileTransferTmpDir(uploadId: string): string {
  if (!FILE_TRANSFER_ID_RE.test(String(uploadId || ""))) throw new Error("invalid uploadId");
  return path.join(FILE_TRANSFERS_TMP_DIR, uploadId);
}

function fileTransferChunkPath(uploadId: string, index: number): string {
  if (!Number.isSafeInteger(index) || index < 0) throw new Error("invalid chunk index");
  return path.join(fileTransferTmpDir(uploadId), `${index}.part`);
}

/** 正式文件的绝对路径（stored_name 必须是 32 位 hex，且解析后仍在账号目录内）。 */
function fileTransferStoredPath(userId: string, storedName: string, createDir = true): string {
  if (!FILE_TRANSFER_ID_RE.test(String(storedName || ""))) throw new Error("invalid storedName");
  const dir = fileTransferUserDir(userId, createDir);
  const full = path.join(dir, storedName);
  const root = path.resolve(dir) + path.sep;
  if (!path.resolve(full).startsWith(root)) throw new Error("invalid stored path");
  return full;
}

function fileTransferChunkCount(size: number): number {
  return Math.max(1, Math.ceil(size / FILE_TRANSFER_CHUNK_SIZE));
}

/** 第 index 片应有的字节数：除最后一片外都是 chunkSize，最后一片是余数。 */
function fileTransferExpectedChunkBytes(size: number, index: number): number {
  const total = fileTransferChunkCount(size);
  if (index < total - 1) return FILE_TRANSFER_CHUNK_SIZE;
  return size - (total - 1) * FILE_TRANSFER_CHUNK_SIZE;
}

/**
 * 清洗客户端传来的文件名：只取最后一段（同时认 / 和 \）、去控制字符、限长。
 * 结果只用于展示与下载头，**绝不参与存储路径**；清洗后为空/./.. 返回空串（调用方回 400）。
 */
function sanitizeTransferFileName(raw: any): string {
  let name = String(raw ?? "");
  const parts = name.split(/[\\/]/);
  name = parts[parts.length - 1] ?? "";
  name = name.replace(/[\u0000-\u001f\u007f]/g, "").trim();
  if (!name || name === "." || name === "..") return "";
  const chars = Array.from(name);
  if (chars.length > 200) name = chars.slice(0, 200).join("");
  return name;
}

/** MIME 只认 `type/subtype`（去掉 `; charset=...` 参数），非法一律回落 octet-stream（防响应头注入）。 */
function sanitizeTransferMime(raw: any): string {
  const s = String(raw ?? "").split(";")[0].trim().toLowerCase();
  if (s && s.length <= 127 && FILE_TRANSFER_MIME_RE.test(s)) return s;
  return "application/octet-stream";
}

/** RFC 5987 编码（filename*=UTF-8''...）。 */
function encodeRfc5987(value: string): string {
  return encodeURIComponent(value).replace(/['()*]/g, (c) => "%" + c.charCodeAt(0).toString(16).toUpperCase());
}

/** Content-Disposition：ASCII 兜底 filename + RFC 5987 filename*（中文/引号/换行都安全）。 */
function contentDispositionFor(fileName: string): string {
  const raw = String(fileName || "download");
  let encoded = "";
  try {
    encoded = encodeRfc5987(raw);
  } catch {
    encoded = encodeRfc5987(raw.replace(/[\uD800-\uDFFF]/g, "_"));
  }
  const ascii = raw.replace(/[^\x20-\x7e]/g, "_").replace(/["\\]/g, "_").slice(0, 150) || "download";
  return `attachment; filename="${ascii}"; filename*=UTF-8''${encoded}`;
}

/** 磁盘剩余空间粗检：拿不到容量（平台/文件系统不支持 statfs）时放行，不误伤上传。 */
async function fileTransferHasDiskSpace(dir: string, neededBytes: number): Promise<boolean> {
  try {
    const st: any = await (fs as any).statfs(dir);
    const free = Number(st?.bavail ?? st?.bfree ?? 0) * Number(st?.bsize ?? 0);
    if (!Number.isFinite(free) || free <= 0) return true;
    return free >= neededBytes;
  } catch {
    return true;
  }
}

function fileTransferRowForUser(id: string, userId: string): any | null {
  if (!FILE_TRANSFER_ID_RE.test(String(id || "")) || !userId) return null;
  try {
    const row = getDb()
      .prepare("SELECT * FROM file_transfers WHERE id = ? AND user_id = ?")
      .get(id, userId) as any;
    return row ?? null;
  } catch {
    return null;
  }
}

/** 库行 → 给客户端的形状（不含 stored_name 等服务器内部字段）。 */
function publicFileTransfer(row: any): any {
  const ready = row?.status === "ready";
  const uploadedAt = row.uploaded_at == null ? null : Number(row.uploaded_at);
  // 过期时间：保留期 >0 时按 uploadedAt + 保留天数计算（0 = 永久，返回 null）。
  // 文件互传聊天卡片用它显示「未下载 · n天后过期 / 已过期」。
  const retentionDays = Number.isFinite(FILE_TRANSFER_RETENTION_DAYS) ? FILE_TRANSFER_RETENTION_DAYS : 0;
  const expiresAt = uploadedAt != null && retentionDays > 0
    ? uploadedAt + retentionDays * 24 * 60 * 60 * 1000
    : null;
  return {
    id: row.id,
    fileName: row.file_name,
    size: Number(row.size),
    mime: row.mime || "application/octet-stream",
    status: row.status,
    sha256: row.sha256 || null,
    sourceDevice: row.source_device || null,
    createdAt: Number(row.created_at),
    uploadedAt,
    expiresAt,
    downloadUrl: ready ? `/api/files/transfers/${row.id}/download` : null,
  };
}

/** 扫临时分片目录：哪些序号已收且大小正好符合预期、哪些缺失/损坏。 */
async function fileTransferReceivedChunks(row: any): Promise<{
  received: number[];
  missing: number[];
  corrupt: number[];
  receivedBytes: number;
}> {
  const size = Number(row.size);
  const total = fileTransferChunkCount(size);
  const dir = fileTransferTmpDir(row.id);
  const entries = await fs.readdir(dir).catch(() => [] as string[]);
  const sizes = new Map<number, number>();
  for (const name of entries) {
    const m = /^(\d+)\.part$/.exec(name);
    if (!m) continue;
    const idx = Number(m[1]);
    if (!Number.isSafeInteger(idx) || idx < 0 || idx >= total) continue;
    try {
      const st = await fs.stat(path.join(dir, name));
      if (st.isFile()) sizes.set(idx, st.size);
    } catch {
      /* 单个分片读不到就当没收到 */
    }
  }
  const received: number[] = [];
  const missing: number[] = [];
  const corrupt: number[] = [];
  let receivedBytes = 0;
  for (let i = 0; i < total; i++) {
    const expected = fileTransferExpectedChunkBytes(size, i);
    if (sizes.get(i) === expected) {
      received.push(i);
      receivedBytes += expected;
    } else {
      if (sizes.has(i)) corrupt.push(i);
      missing.push(i);
    }
  }
  return { received, missing, corrupt, receivedBytes };
}

/**
 * 删除一条记录对应的物理文件（临时分片目录 + 正式文件 + 合并残片）。
 * 先物理后库行：任何一步抛错都保留库行，下次重试仍能定位到文件，不留孤儿。
 */
async function removeFileTransferData(row: any): Promise<void> {
  if (FILE_TRANSFER_ID_RE.test(String(row?.id || ""))) {
    await fs.rm(fileTransferTmpDir(row.id), { recursive: true, force: true });
  }
  const storedName = String(row?.stored_name || "");
  if (!FILE_TRANSFER_ID_RE.test(storedName)) return; // 记录异常：没有可安全删除的正式文件
  const full = fileTransferStoredPath(row.user_id, storedName, false);
  try {
    await fs.unlink(full);
  } catch (err: any) {
    if (err?.code !== "ENOENT") throw err;
  }
  await fs.unlink(`${full}.assembling`).catch(() => {});
}

/**
 * 把分片顺序流式合并到 assemblingPath（不整份读进内存），边写边算 sha256。
 * 成功时返回 {sha256, size} 并**保留** assemblingPath（由调用方校验 hash 后再 rename 到正式名）；
 * 失败时自己删掉 assemblingPath，分片保持原样（客户端可重传坏片后再次 complete）。
 */
async function assembleFileTransfer(row: any, assemblingPath: string): Promise<{ sha256: string; size: number }> {
  const size = Number(row.size);
  const total = fileTransferChunkCount(size);
  const hash = createHash("sha256");
  let written = 0;
  let outErr: any = null;
  const out = fsSync.createWriteStream(assemblingPath, { flags: "w" });
  out.on("error", (e) => { outErr = e; });
  const waitDrain = () =>
    new Promise<void>((resolve, reject) => {
      const onDrain = () => { cleanup(); resolve(); };
      const onErr = (e: any) => { cleanup(); reject(e); };
      const cleanup = () => { out.off("drain", onDrain); out.off("error", onErr); };
      out.once("drain", onDrain);
      out.once("error", onErr);
    });
  try {
    for (let i = 0; i < total; i++) {
      const rs = fsSync.createReadStream(fileTransferChunkPath(row.id, i));
      for await (const chunk of rs) {
        const buf = Buffer.isBuffer(chunk) ? chunk : Buffer.from(chunk as any);
        written += buf.length;
        if (written > size) throw Object.assign(new Error("合并后大小超过记录值"), { code: "SIZE_MISMATCH" });
        if (outErr) throw outErr;
        hash.update(buf);
        if (!out.write(buf)) await waitDrain();
      }
    }
    if (outErr) throw outErr;
    if (written !== size) throw Object.assign(new Error("合并后大小与记录不一致"), { code: "SIZE_MISMATCH" });
    await new Promise<void>((resolve, reject) => {
      out.once("error", reject);
      out.end(() => resolve());
    });
    return { sha256: hash.digest("hex"), size: written };
  } catch (err) {
    try { out.destroy(); } catch { /* ignore */ }
    await fs.unlink(assemblingPath).catch(() => {});
    throw err;
  }
}

/**
 * 文件互传巡检（由 retentionSweep 调用：启动后首次 + 每 6 小时）：
 *   1) 超过保留期的 ready 记录：先删文件再删库行（失败留到下次重试）；
 *   2) 超过 7 天未完成的 uploading 记录：删临时分片 + 记录；
 *   3) 孤儿扫描：.tmp 下没有 uploading 记录的目录、账号目录里没有库行引用的
 *      hex 文件 / .assembling 残片（超过 1 小时宽限才删）。只认 32 位 hex 文件名，
 *      **不碰别的功能目录**，也不碰账号目录里非 hex 命名的文件。
 */
const sweepFileTransfers = async (): Promise<void> => {
  const dayMs = 24 * 60 * 60 * 1000;
  const now = Date.now();
  let db: DatabaseSync;
  try {
    db = getDb();
  } catch (err: any) {
    console.error("[FileTransfer] 打开数据库失败:", err?.message ?? err);
    return;
  }

  // 1) 保留期到期：记录 + 物理文件一起清
  if (Number.isFinite(FILE_TRANSFER_RETENTION_DAYS) && FILE_TRANSFER_RETENTION_DAYS > 0) {
    const cutoff = now - FILE_TRANSFER_RETENTION_DAYS * dayMs;
    try {
      const expired = db
        .prepare("SELECT * FROM file_transfers WHERE status = 'ready' AND COALESCE(uploaded_at, created_at) < ?")
        .all(cutoff) as any[];
      let removed = 0;
      for (const row of expired) {
        try {
          await removeFileTransferData(row);
          db.prepare("DELETE FROM file_transfers WHERE id = ?").run(row.id);
          removed++;
        } catch (err: any) {
          console.warn(`[FileTransfer] 过期记录 ${row.id} 清理失败（下次巡检重试）:`, err?.message ?? err);
        }
      }
      if (removed > 0) {
        console.log(`[Retention] 已清理 ${removed} 条超过 ${FILE_TRANSFER_RETENTION_DAYS} 天的文件互传（记录+文件）`);
      }
    } catch (err: any) {
      console.error("[Retention] 文件互传清理失败:", err?.message ?? err);
    }
  }

  // 2) 超时未完成的上传：临时分片 + 记录一起清
  try {
    const staleUploads = db
      .prepare("SELECT * FROM file_transfers WHERE status = 'uploading' AND created_at < ?")
      .all(now - FILE_TRANSFER_UPLOAD_TTL_MS) as any[];
    let removedStale = 0;
    for (const row of staleUploads) {
      try {
        if (FILE_TRANSFER_ID_RE.test(String(row.id || ""))) {
          await fs.rm(fileTransferTmpDir(row.id), { recursive: true, force: true });
        }
        db.prepare("DELETE FROM file_transfers WHERE id = ?").run(row.id);
        removedStale++;
      } catch (err: any) {
        console.warn(`[FileTransfer] 超时上传 ${row.id} 清理失败:`, err?.message ?? err);
      }
    }
    if (removedStale > 0) {
      console.log(`[FileTransfer] 已清理 ${removedStale} 个超时未完成的上传（临时分片+记录）`);
    }
  } catch (err: any) {
    console.error("[FileTransfer] 超时上传清理失败:", err?.message ?? err);
  }

  // 3) 孤儿扫描：磁盘上有、库里没有的正式文件/临时目录
  try {
    const uploadingIds = new Set(
      (db.prepare("SELECT id FROM file_transfers WHERE status = 'uploading'").all() as any[]).map((r) => String(r.id)),
    );
    const referencedNames = new Set(
      (db.prepare("SELECT stored_name FROM file_transfers").all() as any[]).map((r) => String(r.stored_name)),
    );
    let orphansRemoved = 0;

    // 3a) .tmp 下没有 uploading 记录的目录
    const tmpEntries = await fs.readdir(FILE_TRANSFERS_TMP_DIR, { withFileTypes: true }).catch(() => [] as any[]);
    for (const ent of tmpEntries) {
      if (!ent.isDirectory()) continue;
      const name = String(ent.name || "");
      if (!FILE_TRANSFER_ID_RE.test(name)) continue;
      if (uploadingIds.has(name)) continue;
      try {
        const full = path.join(FILE_TRANSFERS_TMP_DIR, name);
        const stat = await fs.stat(full);
        if (now - stat.mtimeMs < FILE_TRANSFER_ORPHAN_GRACE_MS) continue;
        await fs.rm(full, { recursive: true, force: true });
        orphansRemoved++;
      } catch {
        /* 单个目录失败不影响整体 */
      }
    }

    // 3b) 账号目录里没有库行引用的正式文件 / .assembling 残片
    const userDirs = await fs.readdir(FILE_TRANSFERS_DIR, { withFileTypes: true }).catch(() => [] as any[]);
    for (const ent of userDirs) {
      if (!ent.isDirectory() || ent.name === ".tmp") continue;
      const dirPath = path.join(FILE_TRANSFERS_DIR, ent.name);
      const files = await fs.readdir(dirPath).catch(() => [] as string[]);
      for (const fname of files) {
        const isAssembling = fname.endsWith(".assembling");
        const base = isAssembling ? fname.slice(0, -".assembling".length) : fname;
        if (!FILE_TRANSFER_ID_RE.test(base)) continue; // 只认自己的随机 hex 文件，别的文件一律不碰
        if (!isAssembling && referencedNames.has(base)) continue;
        try {
          const full = path.join(dirPath, fname);
          const stat = await fs.stat(full);
          if (!stat.isFile()) continue;
          if (now - stat.mtimeMs < FILE_TRANSFER_ORPHAN_GRACE_MS) continue;
          await fs.unlink(full);
          orphansRemoved++;
        } catch {
          /* 单个文件失败不影响整体 */
        }
      }
    }
    if (orphansRemoved > 0) {
      console.log(`[FileTransfer] 已清理 ${orphansRemoved} 个孤儿文件/临时目录`);
    }
  } catch (err: any) {
    console.error("[FileTransfer] 孤儿扫描失败:", err?.message ?? err);
  }
};

const retentionSweep = async (): Promise<void> => {
  const dayMs = 24 * 60 * 60 * 1000;

  // 1) 聊天消息：按每条消息自带的时间戳过滤（解析不出来的保留，宁可不删）
  if (Number.isFinite(MESSAGE_RETENTION_DAYS) && MESSAGE_RETENTION_DAYS > 0) {
    const cutoff = Date.now() - MESSAGE_RETENTION_DAYS * dayMs;
    let removed = 0;
    try {
      await withFileLock(MESSAGES_FILE, async () => {
        const all = await loadMessages();
        for (const uid of Object.keys(all)) {
          const list = Array.isArray(all[uid]) ? all[uid] : [];
          const kept = list.filter((msg) => {
            const raw = String(msg?.timestamp ?? msg?.createdAt ?? "");
            const t = Date.parse(raw);
            return !Number.isFinite(t) || t >= cutoff;
          });
          removed += list.length - kept.length;
          all[uid] = kept;
        }
        await saveMessages(all);
      });
      if (removed > 0) {
        console.log(`[Retention] 已清理 ${removed} 条超过 ${MESSAGE_RETENTION_DAYS} 天的消息`);
      }
    } catch (err: any) {
      console.error("[Retention] 消息清理失败:", err?.message ?? err);
    }
  }

  // 1b) 消息清理后，按引用关系清掉没人要的原图（#17 标记清除）
  await sweepUnreferencedOriginals();

  // 2) 媒体文件：按文件修改时间清理（图片 / 文件 / 语音）
  if (Number.isFinite(MEDIA_RETENTION_DAYS) && MEDIA_RETENTION_DAYS > 0) {
    const cutoff = Date.now() - MEDIA_RETENTION_DAYS * dayMs;
    let removedFiles = 0;
    try {
      const entries = await fs.readdir(UPLOADS_DIR).catch(() => [] as string[]);
      for (const name of entries) {
        const full = path.join(UPLOADS_DIR, name);
        try {
          const stat = await fs.stat(full);
          if (!stat.isFile()) continue;
          if (stat.mtimeMs < cutoff) {
            await fs.unlink(full);
            removedFiles++;
          }
        } catch {
          /* 单个文件失败不影响整体 */
        }
      }
      if (removedFiles > 0) {
        console.log(`[Retention] 已清理 ${removedFiles} 个超过 ${MEDIA_RETENTION_DAYS} 天的媒体文件`);
      }
    } catch (err: any) {
      console.error("[Retention] 媒体清理失败:", err?.message ?? err);
    }
  }

  // 3) 文件互传（#69）：保留期到期清记录+物理文件、超时未完成的临时分片、孤儿文件扫描
  await sweepFileTransfers();
};

/** 启动保留期巡检：60 秒后跑一次，之后每 6 小时一次。 */
const startRetentionSweeper = (): void => {
  const msgDays = Number.isFinite(MESSAGE_RETENTION_DAYS) ? MESSAGE_RETENTION_DAYS : 180;
  const mediaDays = Number.isFinite(MEDIA_RETENTION_DAYS) ? MEDIA_RETENTION_DAYS : 90;
  const ftDays = Number.isFinite(FILE_TRANSFER_RETENTION_DAYS) ? FILE_TRANSFER_RETENTION_DAYS : 90;
  console.log(
    `[Retention] 数据保留期：消息 ${msgDays > 0 ? `${msgDays} 天` : "永久"} / ` +
      `媒体 ${mediaDays > 0 ? `${mediaDays} 天` : "永久"} / ` +
      `文件互传 ${ftDays > 0 ? `${ftDays} 天` : "永久"}` +
      `（可用 MESSAGE_RETENTION_DAYS / MEDIA_RETENTION_DAYS / FILE_TRANSFER_RETENTION_DAYS 调整，0 = 永久）`,
  );
  setTimeout(() => {
    // 2026-11-23：dry-run 验过了（引用 3 个 / 候选 4 个孤儿 / 跳过最近新增 0 个，
    // 数字自洽：目录里 7 个 = 在用的 3 个 + 没人引用的 4 个），用户拍板改成实删。
    // 判据：只在启动 60 秒后跑一次，不会周期性删；`skippedRecent` 仍会放过刚上传的，
    // 防止「用户刚换完图、设置还没推上来」这个窗口期内把新图删掉。
    void runSettingsMediaCleanup(false);
  }, RETENTION_SWEEP_INITIAL_DELAY_MS);
  setTimeout(() => {
    void retentionSweep();
  }, RETENTION_SWEEP_INITIAL_DELAY_MS);
  setInterval(() => {
    void retentionSweep();
  }, RETENTION_SWEEP_MS);
};

// 中继服务器对外地址（用于生成 Bridge 启动命令 / 一键 bat 脚本）。
// 自建部署无需改代码：设置环境变量 SERVER_BASE_URL，或写入 .env 文件。
const SERVER_BASE_URL =
  (process.env.SERVER_BASE_URL || "").trim().replace(/\/+$/, "") || "https://www.lx00924ai.top";

/**
 * 校验「要写进 .bat / 脚本里的地址」。
 *
 * 为什么需要：这类地址会被**原样插进批处理的内容**，例如
 * `python -c "urllib.request.urlretrieve('<地址>/api/…')"` 与
 * `python lxai_bridge.py --server "<地址>"`。只要地址里能塞进一个引号，
 * 就能把命令行闭合出去执行任意命令 —— 这是一条**命令注入**路径
 * （2026-10-06 渗透测试发现：`run_bridge.bat` 的地址取自 `x-forwarded-host` 请求头，
 * 攻击者可完全控制）。
 *
 * 规则：必须是 http/https 的合法 URL，且**只允许** URL 里本来就合法的字符，
 * 绝不允许引号、反斜杠、空白、换行等能破坏命令行结构的字符。
 *
 * @returns 合法则返回归一化后的地址（去掉末尾斜杠）；不合法返回 null。
 */
const safeScriptUrl = (raw: unknown): string | null => {
  const s = String(raw ?? "").trim();
  if (!s) return null;
  if (/["'`\\\s]/.test(s)) return null; // 引号/反斜杠/空白/换行 —— 直接毙掉
  let u: URL;
  try {
    u = new URL(s);
  } catch {
    return null;
  }
  if (u.protocol !== "http:" && u.protocol !== "https:") return null;
  if (!u.hostname) return null;
  return `${u.protocol}//${u.host}`.replace(/\/+$/, "");
};

// ==================== 注册与邮箱验证码（官网注册专用） ====================
// 为什么这一块要单独做：注册是全站**唯一允许陌生人写数据**的入口，防线必须在服务端，
// 不能指望前端。四层限制缺一不可：
//   1) Turnstile 人机验证 —— 挡脚本；
//   2) 同邮箱 60 秒冷却 + 次数上限 —— 挡连点与轰炸（就是常见软件的"60s 后再发"）；
//   3) 同 IP 小时/日配额 + 同 IP 日注册上限 —— 挡批量；
//   4) 验证码最多试 5 次 —— 挡 6 位数字暴力枚举（这条最容易被漏掉）。
//
// ⚠️ 密钥一律走环境变量：.env 已被 .gitignore 忽略，绝不硬编码进仓库。
// ⚠️ 本站走 Cloudflare，取真实 IP 必须用 CF-Connecting-IP，详见 clientIpOf()。

const SMTP_HOST = (process.env.SMTP_HOST || "").trim();
const SMTP_PORT = Number((process.env.SMTP_PORT || "465").trim()) || 465;
const SMTP_SECURE = !/^(0|false|no|off)$/i.test((process.env.SMTP_SECURE ?? "1").trim()); // 465 端口 true；587 端口设 0/false
const SMTP_USER = (process.env.SMTP_USER || "").trim();
const SMTP_PASS = (process.env.SMTP_PASS || "").trim();
const SMTP_FROM_NAME = (process.env.SMTP_FROM_NAME || "LxAI").trim();
const SMTP_FROM = (process.env.SMTP_FROM || SMTP_USER).trim();

const TURNSTILE_SECRET = (process.env.TURNSTILE_SECRET || "").trim();

/** SMTP 是否配置齐全。没配时注册接口明确报错，而不是静默失败让人以为"注册了"。 */
const MAIL_READY = !!(SMTP_HOST && SMTP_USER && SMTP_PASS);

// 验证码策略（要调松紧只改这里，代码里别再散落魔数）
const CODE_TTL_MS = 10 * 60 * 1000;          // 有效期 10 分钟
const CODE_RESEND_COOLDOWN_MS = 60 * 1000;   // 同邮箱 60 秒冷却
const CODE_MAX_ATTEMPTS = 5;                 // 同一个码最多试 5 次
const CODE_PER_EMAIL_10MIN = 3;              // 同邮箱 10 分钟最多发 3 条
const CODE_PER_IP_HOUR = 5;                  // 同 IP 1 小时最多发 5 条
const CODE_PER_IP_DAY = 20;                  // 同 IP 24 小时最多发 20 条
// 同 IP 24 小时最多**成功注册**多少个。
// ⚠️ 是"成功注册"而不是"尝试注册" —— 见 rateLimitPeek/rateLimitHit 的分工：
//    检查用 peek（不记账），只有真正写进 users.json 了才 hit 记账。
//    早期版本用 hit 直接做检查，导致"用户名已被占用"这种失败尝试也扣掉当天名额，
//    用户第一次撞名字冲突、第二次就被告知"今日已上限"（实测报上来的 bug）。
const REGISTER_PER_IP_DAY = 3;

/**
 * 取真实客户端 IP。
 *
 * ⚠️ 本站走 Cloudflare，`req.ip` 拿到的是 CF 边缘节点地址（所有用户都是同一个），
 * 拿它做限流会变成"一个人触发、全站被封"。CF 会注入 CF-Connecting-IP，
 * 而本机源站只有 cloudflared 一条入口、没有公网端口，所以这个头**伪造不了**。
 */
function clientIpOf(req: express.Request): string {
  const cf = req.headers["cf-connecting-ip"];
  if (typeof cf === "string" && cf.trim()) return cf.trim();
  const xff = req.headers["x-forwarded-for"];
  if (typeof xff === "string" && xff.trim()) return xff.split(",")[0].trim();
  return req.socket.remoteAddress || "unknown";
}

/** 极简滑动窗口限流（单进程内存就够：本站只有一个 node 进程） */
const rateBuckets = new Map<string, number[]>();
function rateLimitHit(
  key: string,
  windowMs: number,
  max: number,
): { ok: boolean; retryAfterSec: number } {
  const now = Date.now();
  const arr = (rateBuckets.get(key) || []).filter((t) => now - t < windowMs);
  if (arr.length >= max) {
    rateBuckets.set(key, arr);
    const oldest = arr[0];
    return {
      ok: false,
      retryAfterSec: Math.max(1, Math.ceil((windowMs - (now - oldest)) / 1000)),
    };
  }
  arr.push(now);
  rateBuckets.set(key, arr);
  // 桶数量异常说明有人在刷：顺手清一遍过期条目，避免内存无限增长
  if (rateBuckets.size > 5000) {
    for (const [k, v] of rateBuckets) {
      const kept = v.filter((t) => now - t < 24 * 60 * 60 * 1000);
      if (kept.length === 0) rateBuckets.delete(k);
      else rateBuckets.set(k, kept);
    }
  }
  return { ok: true, retryAfterSec: 0 };
}

/**
 * 只查不记账：看这个配额还有没有余量。
 *
 * 为什么要和 `rateLimitHit` 分开：配额的语义基本都是"**成功的次数**"
 * （成功注册几个号、成功发出几条验证码），而不是"尝试的次数"。
 * 如果检查时就记账，一次失败的重试也会把名额吃掉 —— 实测到的 bug 就是这样：
 * 用户第一次注册撞上"用户名已被占用"（请求走到了配额检查那行），
 * 名额被扣掉，第二次换个名字就被告知"今日已上限，明日再试"。
 *
 * 正确姿势：**先用 peek 检查，等真的做成了再 hit 记账**。
 */
function rateLimitPeek(
  key: string,
  windowMs: number,
  max: number,
): { ok: boolean; used: number; retryAfterSec: number } {
  const now = Date.now();
  const arr = (rateBuckets.get(key) || []).filter((t) => now - t < windowMs);
  if (arr.length >= max) {
    return {
      ok: false,
      used: arr.length,
      retryAfterSec: Math.max(1, Math.ceil((windowMs - (now - arr[0])) / 1000)),
    };
  }
  return { ok: true, used: arr.length, retryAfterSec: 0 };
}

/**
 * 邮箱规范化：去空白 + 转小写。
 * "一邮一号"必须建立在这上面 —— 否则 A@QQ.com 与 a@qq.com 会被当成两个账号。
 */
function normalizeEmail(raw: unknown): string {
  return String(raw ?? "").trim().toLowerCase();
}

function isValidEmail(email: string): boolean {
  return email.length <= 254 && /^[^\s@]+@[^\s@]+\.[^\s@]{2,}$/.test(email);
}

/** 验证码暂存（放内存即可：重启后让用户重新发一次，比落盘更不容易留脏数据） */
type EmailCodeEntry = { code: string; expiresAt: number; attempts: number; sentAt: number };
const emailCodes = new Map<string, EmailCodeEntry>();

/** 惰性创建 SMTP 传输器（没配 SMTP 时返回 null） */
let mailTransport: Transporter | null = null;
function getMailTransport(): Transporter | null {
  if (!MAIL_READY) return null;
  if (!mailTransport) {
    mailTransport = nodemailer.createTransport({
      host: SMTP_HOST,
      port: SMTP_PORT,
      secure: SMTP_SECURE,
      auth: { user: SMTP_USER, pass: SMTP_PASS },
    });
  }
  return mailTransport;
}

/**
 * Turnstile 校验。
 * 没配 TURNSTILE_SECRET 时：生产环境**拒绝注册**（安全优先），
 * 开发环境放行并打警告（方便本地调试）。
 */
async function verifyTurnstile(
  token: string,
  ip: string,
): Promise<{ ok: boolean; reason?: string }> {
  if (!TURNSTILE_SECRET) {
    if (process.env.NODE_ENV === "production") {
      return { ok: false, reason: "服务端未配置人机验证密钥（TURNSTILE_SECRET）" };
    }
    console.warn("[Register] 未配置 TURNSTILE_SECRET，开发环境跳过人机验证");
    return { ok: true };
  }
  if (!token) return { ok: false, reason: "缺少人机验证凭据" };
  try {
    const body = new URLSearchParams({ secret: TURNSTILE_SECRET, response: token });
    if (ip && ip !== "unknown") body.set("remoteip", ip);
    const r = await fetch("https://challenges.cloudflare.com/turnstile/v0/siteverify", {
      method: "POST",
      body,
    });
    const data: any = await r.json();
    if (data?.success) return { ok: true };
    const codes = Array.isArray(data?.["error-codes"]) ? data["error-codes"].join(",") : "unknown";
    return { ok: false, reason: `人机验证未通过（${codes}）` };
  } catch (e: any) {
    return { ok: false, reason: "人机验证服务不可达，请稍后重试" };
  }
}

/** 邮件场景：注册验证码 / 注销验证码 / 注销完成通知 */
type MailScene = "register" | "delete" | "deleted";

/**
 * 邮箱脱敏：`lx00924@gmail.com` → `l******@gmail.com`。
 * 注销流程里要把"验证码发到哪了"回显给用户，又不能把完整地址暴露在响应里
 *（响应可能被日志、代理、浏览器插件看到）。
 */
function maskEmail(email: string): string {
  const at = email.indexOf("@");
  if (at <= 0) return "***";
  const name = email.slice(0, at);
  const domain = email.slice(at);
  return name.slice(0, 1) + "*".repeat(Math.max(3, name.length - 1)) + domain;
}

/** 发送邮件（验证码 / 注销通知），按场景换文案 */
async function sendVerificationMail(
  to: string,
  code: string,
  scene: MailScene = "register",
): Promise<void> {
  const transport = getMailTransport();
  if (!transport) throw new Error("SMTP 未配置");
  const minutes = Math.round(CODE_TTL_MS / 60000);

  const title =
    scene === "register" ? "注册验证码" : scene === "delete" ? "注销账号验证码" : "账号已注销";
  const lead =
    scene === "register"
      ? `你的 ${SMTP_FROM_NAME} 注册验证码是：`
      : scene === "delete"
        ? `你正在注销 ${SMTP_FROM_NAME} 账号，验证码是：`
        : `你的 ${SMTP_FROM_NAME} 账号已注销。`;
  const tail =
    scene === "deleted"
      ? `与该账号相关的聊天记录、设置与会话数据均已删除，且不可恢复。<br>` +
        `如果这不是你本人的操作，请立即重新注册并修改你的邮箱密码。`
      : `有效期 ${minutes} 分钟，请勿转发给他人。<br>` +
        `如果这不是你本人的操作，忽略本邮件即可，你的账号不会有任何变化。`;

  await transport.sendMail({
    from: `"${SMTP_FROM_NAME}" <${SMTP_FROM}>`,
    to,
    subject: scene === "deleted" ? `【${SMTP_FROM_NAME}】${title}` : `【${SMTP_FROM_NAME}】${title}：${code}`,
    text:
      `${lead}${scene === "deleted" ? "" : code}\n` +
      (scene === "deleted"
        ? `与该账号相关的聊天记录、设置与会话数据均已删除，且不可恢复。\n` +
          `如果这不是你本人的操作，请立即重新注册并修改你的邮箱密码。`
        : `有效期 ${minutes} 分钟，请勿转发给他人。\n\n` +
          `如果这不是你本人的操作，忽略本邮件即可，你的账号不会有任何变化。`),
    html:
      `<div style="font-family:-apple-system,'Segoe UI',sans-serif;max-width:480px">` +
      `<p style="color:#334155">${lead}</p>` +
      (scene === "deleted"
        ? ""
        : `<p style="font-size:30px;font-weight:700;letter-spacing:6px;color:#0284C7;margin:14px 0">${code}</p>`) +
      `<p style="color:#64748B;font-size:13px">${tail}</p></div>`,
  });
}


// ==================== Agent Token 工具（顶层，供生成流程与路由共用） ====================
// 历史问题：客户端设置的字段名是 harnessToken，服务端曾误读 agentToken，
// 导致永远读不到 token、全部落进 default_agent_token（公共秘密＝无鉴权）。
// 参考：https://github.com/lx00924-lx/flutter-app 多租户安全整改

// ==================== 密码哈希（bcrypt） ====================
// 历史问题：用户密码以明文落盘于 messages_data/users.json，比对也是明文相等判断。
// 一旦服务器文件被读取，所有账号口令直接泄露（且用户往往复用口令）。
// 现改为 bcrypt 哈希存储；存量明文账号在下次登录成功时自动升级为哈希。

/** bcrypt 计算强度（12 ≈ 250ms/次，兼顾安全与登录体验） */
const BCRYPT_ROUNDS = 12;
/** bcrypt 只取前 72 字节，超长口令需显式截断，避免"不同长口令被判相同" */
const MAX_PASSWORD_BYTES = 72;
const isBcryptHash = (value: string): boolean =>
  /^\$2[aby]?\$\d{2}\$/.test((value || "").trim());

/** 生成密码哈希（超长部分按 72 字节截断，与 bcrypt 内部行为保持一致） */
const hashPassword = async (plain: string): Promise<string> =>
  bcrypt.hash((plain || "").slice(0, MAX_PASSWORD_BYTES), BCRYPT_ROUNDS);

/**
 * 校验密码。
 * - 已哈希（$2a$/$2b$/$2y$ 开头）→ bcrypt 比对
 * - 尚未升级的明文（含历史数据里以 "hash:" 前缀标记的情况）→ 明文比对
 * @returns matched 是否正确；needsRehash 表示这次应当把明文升级为哈希
 */
const verifyPassword = async (
  plain: string,
  stored: string
): Promise<{ matched: boolean; needsRehash: boolean }> => {
  const record = (stored || "").trim();
  const candidate = (plain || "").slice(0, MAX_PASSWORD_BYTES);
  if (!record) return { matched: false, needsRehash: false };
  if (isBcryptHash(record)) {
    return { matched: await bcrypt.compare(candidate, record), needsRehash: false };
  }
  return { matched: record === candidate, needsRehash: true };
};

/** 明显非法的 token（空值、历史默认值、占位符）一律不接受。 */
/**
 * 日志脱敏：只留「前 7 位 + 后 4 位」，中间打码。
 *
 * ⚠️ 2026-11-17 安全加固（审计 #42 ⑭）
 *
 * 原来有 6 处 `console.log` 直接把**完整的 Agent Token** 打进 `server-run.log`：
 *   `[Agent Hub] Local Agent connected with token [lx-4LCaXU8qQk-...]`
 * 这个日志就躺在 `F:\ai\flutter-app\` 下，谁读得到那个目录谁就拿得到 token；
 * 它还不自动清理、会一直累积。分享日志排查问题时等于把 token 一起送出去。
 *
 * 为什么留前 7 + 后 4：足够在日志里认出「是哪一枚 token」（排查要靠这个），
 * 但拼不回原文。**不要改成只留前几位** —— 那样两个 token 在前缀相同的情况下
 * （`lx-` 开头是固定前缀）就分不出来了。
 */
const maskToken = (raw: string): string => {
  const s = (raw || "").trim();
  if (!s) return "(空)";
  if (s.length <= 12) return `${s.slice(0, 3)}…`;
  return `${s.slice(0, 7)}…${s.slice(-4)}`;
};

const isPlausibleAgentToken = (token: string): boolean => {
  const t = (token || "").trim();
  if (!t) return false;
  const lower = t.toLowerCase();
  if (lower === "default_agent_token") return false;
  if (lower === "agent_default") return false;
  if (lower.includes("your_token") || lower.includes("你的token")) return false;

  /**
   * ⚠️ 2026-11-17 安全加固（审计 #42 ⑨）── .bat 生成接口的命令注入
   *
   * 原来这里**只校验 `length >= 16`**。而 token 会被原样插进两处 `.bat` 的
   * 命令行里（`--token "${token}"`），于是：
   *   `token=xxxxxxxxxxxxxxxx" & calc & "`（16 位以上）
   * 就能在那个 bat 被双击时**执行任意命令** —— 一个下载来的启动脚本
   * 变成了一条远程命令执行通道。
   *
   * 合法 token 只会是 `generateServerAgentToken()` 产出的
   * `lx-` + `[A-Za-z0-9_-]`（43 位随机字符）+ 历史 `sk-agent-` 前缀，
   * **一个特殊字符都不需要**。所以这里直接上字符白名单：
   * 只允许字母/数字/下划线/连字符，长度 16~128。
   *
   * 放在这里而不是只在 bat 生成处校验，是因为这个函数有 20+ 个调用点
   * （Agent 注册、轮询、心跳、WS 握手……），一次性收口比逐个补漏更可靠。
   * 守卫方向必须是「拒绝」：宁可让格式奇怪的旧 token 重新配对，
   * 也不能让一个能做命令注入的字符串继续在系统里流通。
   */
  return /^[A-Za-z0-9_-]{16,128}$/.test(t);
};

/**
 * 从用户设置里读取 Agent Token。
 * 兼容两种字段：App 端为 harnessToken，早期服务端字段为 agentToken。
 */
const readUserAgentToken = (record: any): string => {
  if (!record || typeof record !== "object") return "";
  const raw = record.harnessToken ?? record.agentToken ?? "";
  // ⚠️ **必须先解密**：`harnessToken` 在 settings 里是加密存储的（`enc:v1:<iv>:<tag>:<ct>`，
  // 见 `decryptSecret` / `SECRET_FIELDS`）。
  //
  // 不解密会怎样（2026-10-24 实测踩到）：`isPlausibleAgentToken` 只校验"长度 ≥ 16"，
  // 加密串（113 字符）**能通过**，于是它被当成明文 token 去 `connectedAgents.get(...)`
  // 里查 —— 而这个 Map 的 key 是桥接注册时的**明文** token，永远查不到。
  // 结果：桥接明明连着（日志有 `Local Agent connected`），服务端却判定"未连接"，
  // 用户点新建会话收到「请确认电脑 LxAI 正在运行」，切思考深度也偶发"桥接不在线"。
  //
  // `decryptSecret` 对历史明文是幂等的（`isEncryptedSecret` 判断在前），所以这里加它
  // 对老数据同样安全。
  const candidate = decryptSecret(raw);
  return isPlausibleAgentToken(String(candidate)) ? String(candidate).trim() : "";
};

interface DeviceSession {
  clientSessionId: string;
  deviceType: 'mobile' | 'desktop';
  loginTime: number;
  lastActive: number;
  /**
   * 登录槽位的 CAS 版本号（比较并交换，见 `/api/login` 的注释）。
   *
   * 每次**通过校验**的登录把它 +1；客户端存下自己拿到的那一个，
   * 下次登录作为 `baseVersion` 带上来。对不上就说明"你看到的是旧状态"，拒绝重试。
   *
   * 为什么不用时间戳：时间由客户端提供，改系统时间（例如改到 2099 年）就能让
   * 某台设备永久压制其他设备；加偏差检查也治不了根（仍需可信参照）。
   * version 完全不参与时间判定，改时间毫无用处。
   *
   * 老槽位没有这个字段 → 按 0 处理（等价于"还没人用过新逻辑"）。
   */
  version?: number;
}

/**
 * 【安全】身份校验守卫 —— 认「登录凭证」，不认「请求里报出来的名字」。
 *
 * 背景（2026-10-06 实测确认）：`/api/messages/:userId`、`/api/sync-messages`、
 * `delete-message`、`delete-session`、`settings/:userId`、`agent/bridge-command`
 * 这几个接口此前**只把 URL/body 里的 userId 当作身份**，而 userId 是公开的
 * （顺序数字 / 手机号，扫一遍就能猜到）。后果实测如下（隔离沙箱，非推断）：
 *   · 无任何凭据即可读取该用户全部聊天记录（含用户随手粘贴的密码等）；
 *   · 可**往聊天记录里注入伪造消息**、删消息、一次请求删掉整个会话；
 *   · 可改写该用户的云端设置；可远程把该用户的桥接停掉（日志里发起方
 *     自称 "attacker" 也照样执行）。
 *   · 响应头带 `Access-Control-Allow-Origin: *`，浏览器端也能直接读走。
 *
 * 凭证从哪来：客户端本来就一直在发 `x-client-session-id`
 * （`SyncService._createOptions()` 注入，登录时由服务端签发、存进
 * active_sessions.json 的槽位里）。所以这里**不需要发明新机制**，只是把
 * "这个 id 是否属于该用户"这一条校验补上 —— 与 `/api/check-session`、
 * `/ws/app` 握手用的是同一份数据、同一套语义。
 *
 * 为什么每次请求都读盘：`active_sessions.json` 只有几百字节，相对聊天记录
 * （MB 级）可以忽略；而且**不能让被顶下线的旧 id 继续通行**，内存缓存会带来
 * 失效窗口，所以宁可每次都读。
 *
 * @returns true = 校验通过，路由继续；false = 已回 403，路由必须立即 return。
 */
async function verifyUserIdentity(
  req: any,
  res: any,
  claimedUserId: string,
  action: string,
): Promise<boolean> {
  const userId = (claimedUserId || "").toString().trim();
  const headerUserId = ((req.headers["x-user-id"] as string) || "").toString().trim();
  const clientSessionId = ((req.headers["x-client-session-id"] as string) || "").toString().trim();
  const rawDevice = ((req.headers["x-device-type"] as string) || "").toString().trim().toLowerCase();
  const deviceType: 'mobile' | 'desktop' | '' =
    rawDevice === 'mobile' || rawDevice === 'phone' || rawDevice === 'android' || rawDevice === 'ios'
      ? 'mobile'
      : rawDevice === 'desktop' || rawDevice === 'windows' || rawDevice === 'pc' || rawDevice === 'macos'
        ? 'desktop'
        : '';

  const deny = (
    error: string,
    code: string,
    opts?: { status?: number; forceLogout?: boolean; canTakeover?: boolean },
  ) => {
    console.warn(
      `[安全] 已拦截未通过身份校验的请求：${action}（目标用户 ${userId || "?"}，` +
        `来源 x-user-id=${headerUserId || "无"}，` +
        `x-client-session-id=${clientSessionId ? clientSessionId.slice(0, 8) + "…" : "无"}，` +
        `设备=${deviceType || "未知"}，code=${code}）`,
    );
    const status = opts?.status ?? 403;
    // 「凭证本身已失效」必须走 401 + FORCE_LOGOUT，其余拦截仍用 403。
    //
    // 为什么这条区分是硬要求（2026-10-21 实测又踩了一次）：App 侧
    // `_checkAndTriggerForceLogout` **只认** `401 + error:'FORCE_LOGOUT'`。
    // 所以只要这里回 403，客户端就完全不知道自己已经废了 —— 它会带着这个
    // 早已作废的 id 继续轮询，每个请求都被拦，界面既不报错、也不提示重登，
    // 只表现为「一直显示离线 / 发出去的消息没有回应」。当时的现象就是：
    // `active_sessions.json` 里这个用户的 `desktop` 槽位不见了，电脑端一片死寂，
    // 手机端（槽位还在）完全正常，而两端日志都看不出"哪一端被拒了"。
    // 用 401+FORCE_LOGOUT 的话，客户端会当场发现并走「重新登录」流程，自己恢复。
    if (opts?.forceLogout) {
      res.status(401).json({
        error: "FORCE_LOGOUT",
        code,
        // 形状与顶号一致（客户端两者走同一条恢复路径）
        kickedSessionId: clientSessionId,
        // canTakeover=true 时客户端会**静默**用账号密码重登接管，不弹"你被顶下线"。
        // 服务端压根没记录过这台设备（槽位缺失）属于"分叉"而非"被别人顶掉"，
        // 弹顶号提示是假的 —— 让人白紧张一次还解决不了问题。
        canTakeover: opts.canTakeover === true,
        reason: error,
      });
      return;
    }
    res.status(status).json({ error, code });
  };

  if (!userId || userId === 'guest' || userId === 'default_user') {
    deny('缺少有效的用户标识', 'IDENTITY_REQUIRED');
    return false;
  }
  // 请求里自报的名字必须与它要访问的资源一致 —— 否则拿自己的合法凭证就能读别人。
  if (headerUserId && headerUserId !== userId) {
    deny('请求身份与目标账号不一致', 'IDENTITY_MISMATCH');
    return false;
  }
  if (!clientSessionId) {
    deny('缺少登录凭证，请重新登录后重试', 'SESSION_ID_REQUIRED');
    return false;
  }

  try {
    const sessions = await readStore(ACTIVE_SESSIONS_FILE, {});
    const slots = sessions[userId];
    // 设备类型识别不出来时，退化为「该用户的任一槽位匹配即可」：
    // 仍挡得住"光知道用户名"的陌生人，又不会因为头不规范而误伤正常用户。
    const candidates = deviceType ? [deviceType] : (['mobile', 'desktop'] as const);
    const matched = candidates.some((slot) => slots?.[slot]?.clientSessionId === clientSessionId);
    if (matched) return true;
    // 槽位**根本不存在** == 服务端从没记录过这台设备（中继那边槽位丢了 / 从没写成），
    // 属于"本地与服务端分叉"，不是"被另一台设备顶掉"。这种时候弹一句
    // "你的账号已在另一台设备上登录"是假的，而且用户手动重登前一直用不了。
    // 直接给 canTakeover=true，客户端会静默用账号密码重登、把槽位补回去。
    const slotMissing = deviceType
      ? !slots?.[deviceType]
      : !slots?.['mobile'] && !slots?.['desktop'];
    deny('登录凭证已失效', 'SESSION_INVALID', {
      // 这一条是「凭证本身作废」，不是「请求写错了」—— 必须让客户端知道并重登
      forceLogout: true,
      canTakeover: slotMissing,
    });
  } catch (e) {
    console.error('[安全] 身份校验读取会话槽位失败：', e);
    res.status(500).json({ error: '身份校验失败，请稍后重试', code: 'IDENTITY_CHECK_ERROR' });
  }
  return false;
}

/**
 * 待下发的「桥接控制指令」队列：userId -> { command, createdAt }。
 *
 * 用途：手机端点「启动 / 停止 / 重启」时无法直接操作电脑上的脚本，
 * 因此把指令排队，由该用户的电脑端 App 在每 4 秒一次的会话轮询中取走并本地执行。
 * 复用既有轮询通道，无需新建长连接。
 *
 * 【只发给电脑端】手机与电脑轮询的是同一个 userId，若手机自己的轮询也去取这条
 * 队列，它会抢在电脑前面把指令取走并删除 —— 电脑端永远收不到，表现就是
 * "手机点重置 Token 后，还得在电脑上手动停止-重置-启动才恢复"。因此取件方
 * 必须是 deviceType === "desktop"，且取到才删。
 *
 * 【超时丢弃】电脑端可能压根没开（指令无人执行）。指令保留 2 分钟，
 * 过期即作废，避免用户几天后打开电脑 App 时被一条陈旧指令意外启停桥接。
 */
const BRIDGE_COMMAND_TTL_MS = 2 * 60 * 1000;
const pendingBridgeCommands = new Map<string, { command: string; createdAt: number }>();

/**
 * 账号级「桥接状态切换中」标记：userId -> 切换信息。
 *
 * 为什么必须放在服务端：手机点「启动」只是把指令排队，电脑端 App 要等下一次
 * 轮询（≤4 秒）才真正执行，这段时间电脑界面还显示"未运行"，用户很可能在电脑上
 * 又点一次「启动/停止」，两条相反指令打架，桥接被反复启停。
 * 服务端是两端唯一共同的真相，因此：
 *   · 任一端发起 启停 / 重置，都在这里登记一条切换标记；
 *   · 每次会话轮询把标记下发给**所有**设备，两端据此统一置灰按钮；
 *   · 观察到 agentOnline 达到期望终态（且中途确实偏离过）才清除；
 *   · 超时兜底清除，避免按钮永久卡住。
 */
interface BridgeTransition {
  command: string;
  target: boolean;
  by: string;
  startedAt: number;
}
const bridgeTransitions = new Map<string, BridgeTransition>();
/** 兜底时限：超过就作废，防止异常情况下两端按钮永久置灰。 */
const BRIDGE_TRANSITION_TTL_MS = 20 * 1000;

const armBridgeTransition = (userId: string, command: string, target: boolean, by: string): void => {
  bridgeTransitions.set(userId, {
    command,
    target,
    by: by || "unknown",
    startedAt: Date.now(),
  });
};

const describeBridgeTransition = (t: BridgeTransition) => ({
  command: t.command,
  target: t.target,
  by: t.by,
  since: t.startedAt,
});

/** 仍在切换中的标记（未超时）。 */
const activeBridgeTransition = (userId: string): BridgeTransition | null => {
  const t = bridgeTransitions.get(userId);
  if (!t) return null;
  if (Date.now() - t.startedAt > BRIDGE_TRANSITION_TTL_MS) {
    bridgeTransitions.delete(userId);
    return null;
  }
  return t;
};

/**
 * 结算切换标记：agentOnline 达到期望终态（或超时）就清除，
 * 返回仍需下发给设备的标记；null 表示切换已完成/无切换。
 *
 * 判据刻意只认「在线状态是否等于期望终态」，不依赖"有没有观察到中途偏离"：
 * 后者要靠轮询采样，桥接上线很快时可能一次都没采到，标记就会一直挂到超时，
 * 表现为按钮白灰 20 秒。
 */
const resolveBridgeTransition = (userId: string, agentOnline: boolean) => {
  const t = activeBridgeTransition(userId);
  if (!t) return null;
  if (agentOnline === t.target) {
    bridgeTransitions.delete(userId);
    return null;
  }
  return describeBridgeTransition(t);
};

/** 某个 Agent Token 当前是否在线（WS 活着，或轮询模式心跳未超时）。 */
const isAgentOnlineByToken = (token: string): boolean => {
  if (!token) return false;
  const agent = connectedAgents.get(token);
  if (!agent) return false;
  return (
    (agent.ws && agent.ws.readyState === WSWebSocket.OPEN) ||
    Date.now() - agent.lastPing < 45000
  );
};

/**
 * 用户设置的最后写入时间与来源设备：userId -> { at, bySessionId }。
 *
 * 场景：手机改了「开屏启动页」等个性化设置，电脑上**已经打开**的 App 完全不知道 ——
 * 客户端既没有 socket.io 连接，`pullCloudSettings()` 又只在冷启动/登录时调用一次，
 * 所以设置变更实际上只在"重启 App"时才同步。服务端广播的 settings_updated
 * 没有任何客户端在听。
 *
 * 现在把版本号挂在 4 秒一次的会话轮询里下发：客户端发现版本变了、且不是自己写的，
 * 就主动拉一次云端设置。放在内存里即可 —— 服务重启后客户端最多多拉一次。
 */
const settingsRevision = new Map<string, { at: number; bySessionId: string }>();

const bumpSettingsRevision = (userId: string, bySessionId: string): void => {
  if (!userId || userId === "guest") return;
  settingsRevision.set(userId, { at: Date.now(), bySessionId: bySessionId || "" });
};

// File lock mechanism to prevent race conditions during concurrent JSON writes
const fileLocks: Map<string, Promise<any>> = new Map();

async function withFileLock<T>(filePath: string, fn: () => Promise<T>): Promise<T> {
  const currentLock = fileLocks.get(filePath) || Promise.resolve();
  let release: () => void = () => {};
  const nextLock = new Promise<void>((resolve) => { release = resolve; });
  fileLocks.set(filePath, currentLock.then(() => nextLock));

  try {
    await currentLock;
    return await fn();
  } finally {
    release();
  }
}

// Atomic file write using a temporary file and rename
async function safeWriteJSON(filePath: string, data: any): Promise<void> {
  const dir = path.dirname(filePath);
  await fs.mkdir(dir, { recursive: true }).catch(() => {});
  const tempPath = `${filePath}.tmp.${Math.random().toString(36).substring(2, 9)}`;
  const content = JSON.stringify(data, null, 2);
  await fs.writeFile(tempPath, content, "utf-8");

  // rename 覆盖目标文件在 **Windows** 上是"有机会失败"的：只要那一刻有别的
  // 句柄打开着目标文件（读了一半的 safeReadJSON、杀毒软件扫描、索引服务），
  // MoveFileEx 就会抛 EPERM/EBUSY。实测生产库里发生过：
  //   Delete session error: EPERM: rename 'messages_v2.json.tmp.eh2scj6'
  //   -> 'messages_v2.json'
  // 而"删除会话"恰好是先删消息再存 messages_v2.json —— 于是用户的删除
  // 在界面上看着是成功的（请求 500 但客户端未必提示），云端其实一条没少。
  //
  // 这里做有限次重试（总共约 0.7 秒）。仍然失败就把临时文件收拾掉再抛出，
  // 让调用方看到真实错误，而不是留下满地 .tmp 残骸。
  let lastErr: any = null;
  for (let attempt = 0; attempt < 5; attempt++) {
    try {
      await fs.rename(tempPath, filePath);
      return;
    } catch (err: any) {
      lastErr = err;
      const code = err?.code ?? "";
      if (code !== "EPERM" && code !== "EBUSY" && code !== "EACCES") break;
      // 20 / 40 / 80 / 160 / 320 ms
      await new Promise((r) => setTimeout(r, 20 * Math.pow(2, attempt)));
    }
  }
  await fs.unlink(tempPath).catch(() => {});
  throw lastErr ?? new Error(`safeWriteJSON: rename failed for ${filePath}`);
}

/**
 * 删除信号清单：`{ <userId>: [ { id, kind, deletedAt }, ... ] }`
 *
 * 为什么单独一张表、而不是在会话表里打墓碑标记：
 * 会话表参与"对账合并"，往里塞墓碑会让「云端缺了某个会话」重新变成可推断的
 * 删除依据 —— 那正是 10-22 误删整段对话的根源。这里是一份**独立的事件清单**，
 * 只由客户端主动读取，不参与任何合并判定。
 */
const DELETION_SIGNALS_FILE = path.join(DATA_DIR, "deletion_signals.json");

/** 信号保留 7 天：足够覆盖"对方好几天没开 App"的情况，又不会无限增长。 */
const DELETION_SIGNAL_TTL_MS = 7 * 24 * 60 * 60 * 1000;

/** 记一条删除信号（会话或消息），并顺手清理过期的。 */
async function appendDeletionSignal(
  userId: string,
  id: string,
  kind: "session" | "message",
): Promise<void> {
  const cleanUserId = (userId || "").trim();
  const cleanId = (id || "").trim();
  if (!cleanUserId || !cleanId) return;
  try {
    await withFileLock(DELETION_SIGNALS_FILE, async () => {
      const all = await readStore(DELETION_SIGNALS_FILE, {});
      const now = Date.now();
      const list = (all[cleanUserId] || []).filter(
        (s: any) => s && typeof s.deletedAt === "number" && now - s.deletedAt < DELETION_SIGNAL_TTL_MS,
      );
      // 同一个 id 只留一条（重复删同一会话时不该堆积）
      const already = list.some((s: any) => s.id === cleanId && s.kind === kind);
      if (!already) list.push({ id: cleanId, kind, deletedAt: now });
      all[cleanUserId] = list;
      await writeStore(DELETION_SIGNALS_FILE, all);
    });
  } catch (err) {
    // 信号写失败不能影响删除本身（删除已经生效了，只是这次传播可能丢）
    console.error("appendDeletionSignal error:", err);
  }
}

/** 清掉历史遗留的 `*.tmp.*` 残骸（进程启动时跑一次）。 */
async function sweepStaleTempFiles(): Promise<void> {
  for (const dir of [DATA_DIR, UPLOADS_DIR]) {
    try {
      const entries = await fs.readdir(dir);
      let removed = 0;
      for (const name of entries) {
        if (!name.includes(".tmp.")) continue;
        await fs.unlink(path.join(dir, name)).catch(() => {});
        removed++;
      }
      if (removed > 0) console.log(`[维护] 清理了 ${removed} 个残留临时文件（${dir}）`);
    } catch {
      /* 目录不存在就算了 */
    }
  }
}

// Robust JSON reader with auto-recovery for corrupted JSON files
async function safeReadJSON<T>(filePath: string, fallback: T): Promise<T> {
  try {
    const raw = await fs.readFile(filePath, "utf-8");
    const trimmed = raw.trim();
    if (!trimmed) return fallback;
    return JSON.parse(trimmed) as T;
  } catch (error: any) {
    // If the file simply doesn't exist yet (ENOENT), return fallback gracefully without spamming error logs
    if (error && (error.code === 'ENOENT' || error.errno === -4058 || error.errno === -2)) {
      return fallback;
    }

    console.error(`[JSON Read Error] Failed to parse ${filePath}:`, error);
    try {
      const raw = await fs.readFile(filePath, "utf-8");
      const firstBrace = raw.indexOf('{');
      const lastBrace = raw.lastIndexOf('}');
      const firstBracket = raw.indexOf('[');
      const lastBracket = raw.lastIndexOf(']');

      let candidate = '';
      if (firstBracket !== -1 && lastBracket > firstBracket) {
        candidate = raw.substring(firstBracket, lastBracket + 1);
      } else if (firstBrace !== -1 && lastBrace > firstBrace) {
        candidate = raw.substring(firstBrace, lastBrace + 1);
      }

      if (candidate) {
        const parsed = JSON.parse(candidate);
        console.log(`[JSON Recovery] Recovered clean JSON for ${filePath}`);
        await safeWriteJSON(filePath, parsed);
        return parsed as T;
      }
    } catch (recoveryErr) {
      console.error(`[JSON Recovery Failed] Backing up corrupted file ${filePath}`);
      try {
        await fs.writeFile(`${filePath}.corrupted.${Date.now()}`, await fs.readFile(filePath));
        await safeWriteJSON(filePath, fallback);
      } catch (e) {
        console.error("Failed to write fallback file:", e);
      }
    }
    return fallback;
  }
}

// Helper to normalize and sanitize custom OpenAI-compatible API endpoints
function normalizeApiBaseUrl(rawEndpoint: string): string {
  if (!rawEndpoint) return '';
  let endpoint = rawEndpoint.trim();
  
  if (!endpoint.startsWith('http://') && !endpoint.startsWith('https://')) {
    if (
      endpoint.startsWith('localhost') || 
      endpoint.startsWith('127.0.0.1') || 
      endpoint.startsWith('192.168.') || 
      endpoint.startsWith('10.')
    ) {
      endpoint = `http://${endpoint}`;
    } else {
      endpoint = `https://${endpoint}`;
    }
  }

  endpoint = endpoint.replace(/\/+$/, '');

  endpoint = endpoint
    .replace(/\/chat\/completions\/?$/i, '')
    .replace(/\/completions\/?$/i, '')
    .replace(/\/models\/?$/i, '')
    .replace(/\/responses\/?$/i, '')
    .replace(/\/embeddings\/?$/i, '')
    .replace(/\/+$/, '');

  if (endpoint.includes('dashscope.aliyuncs.com')) {
    if (!endpoint.includes('/compatible-mode/v1')) {
      endpoint = endpoint.replace(/\/+$/, '');
      if (endpoint.endsWith('/v1')) {
        endpoint = endpoint.replace(/\/v1$/, '/compatible-mode/v1');
      } else {
        endpoint = `${endpoint}/compatible-mode/v1`;
      }
    }
    return endpoint;
  }

  if (endpoint.includes('generativelanguage.googleapis.com')) {
    if (endpoint.endsWith('/openai')) {
      return endpoint;
    } else if (endpoint.endsWith('/v1beta')) {
      return `${endpoint}/openai`;
    } else if (!endpoint.includes('/v1beta/openai')) {
      return `${endpoint}/v1beta/openai`;
    }
    return endpoint;
  }

  if (endpoint.includes('open.bigmodel.cn')) {
    if (!endpoint.includes('/api/paas/v4')) {
      endpoint = endpoint.replace(/\/+$/, '');
      if (endpoint.endsWith('/v1') || endpoint.endsWith('/v4')) {
        endpoint = endpoint.replace(/\/(v1|v4)$/, '/api/paas/v4');
      } else {
        endpoint = `${endpoint}/api/paas/v4`;
      }
    }
    return endpoint;
  }

  if (endpoint.includes('volces.com') || endpoint.includes('volcengine.com')) {
    if (!endpoint.includes('/api/v3') && !endpoint.includes('/api/')) {
      endpoint = `${endpoint}/api/v3`;
    }
    return endpoint;
  }

  if (endpoint.includes('qianfan.baidubce.com')) {
    if (!endpoint.includes('/v2') && !endpoint.includes('/v1')) {
      endpoint = `${endpoint}/v2`;
    }
    return endpoint;
  }

  const hasVersionPath = /\/(v\d+|api\/v\d+|compatible-mode\/v\d+|api\/paas\/v\d+)$/i.test(endpoint) || /\/v\d+\//i.test(endpoint) || /\/api\//i.test(endpoint);
  if (!hasVersionPath) {
    endpoint = `${endpoint}/v1`;
  }

  return endpoint;
}

function getChatCompletionsUrl(endpoint: string): string {
  const base = normalizeApiBaseUrl(endpoint);
  return `${base}/chat/completions`;
}

// Ensure model_limits is initialized in kv (initialized from template if absent, NEVER overwriting existing local edits)
async function ensureModelLimitsInitialized(): Promise<void> {
  try {
    // 现在数据在 kv 表（键 model_limits）；原来用 fs.stat 看 messages_data/model_limits.json 只是迁移期的做法。
    // 旧 JSON 清理后如果还看文件，每次启动 / GET /api/model-limits 都会把模板写回 kv，盖掉改过的上限。
    const limitsKvKey = kvKeyFor(MODEL_LIMITS_FILE);
    const exists = limitsKvKey
      ? !!getDb().prepare("SELECT 1 AS x FROM kv WHERE key = ?").get(limitsKvKey)
      : await fs.stat(MODEL_LIMITS_FILE).then(() => true).catch(() => false);
    if (!exists) {
      let initialData: Record<string, number> = {};
      try {
        const exampleContent = await fs.readFile(MODEL_LIMITS_EXAMPLE, "utf-8");
        initialData = JSON.parse(exampleContent);
      } catch {
        initialData = {
          "deepseek-chat": 64000,
          "deepseek-reasoner": 64000,
          "gpt-4o": 128000,
          "gpt-4o-mini": 128000,
          "claude-3-7-sonnet": 200000,
          "gemini-2.0-flash": 1000000,
          "qwen-max": 128000
        };
      }
      await writeStore(MODEL_LIMITS_FILE, initialData);
      console.log(`[Model Limits] Initialized ${MODEL_LIMITS_FILE} from template.`);
    }
  } catch (err) {
    console.error("[Model Limits] Failed to initialize model limits file:", err);
  }
}

// Get maximum allowed context length for a given model from local server table (supports exact & fuzzy wildcard matches)
async function getEffectiveModelContextLimit(modelName?: string): Promise<number | null> {
  if (!modelName || !modelName.trim()) return null;
  const rawModel = modelName.trim().toLowerCase();
  try {
    const limits = await readStore(MODEL_LIMITS_FILE, {});
    // 1. Exact match
    if (typeof limits[rawModel] === 'number') {
      return limits[rawModel];
    }
    // 2. Exact match on raw lowercase keys
    for (const [pattern, limit] of Object.entries(limits)) {
      if (typeof limit === 'number' && pattern.toLowerCase() === rawModel) {
        return limit;
      }
    }
    // 3. Substring / Prefix fuzzy match (e.g., "deepseek" matches "deepseek-chat" or vice versa)
    for (const [pattern, limit] of Object.entries(limits)) {
      if (typeof limit === 'number') {
        const p = pattern.toLowerCase();
        if (rawModel.includes(p) || p.includes(rawModel)) {
          return limit;
        }
      }
    }
  } catch (e) {
    console.error("[Model Limits] Error reading limits:", e);
  }
  return null;
}

interface ActiveGeneration {
  userId: string;
  assistantMessageId: string;
  /** 这一轮属于哪个会话：插话/排队要按会话定位当前在跑的轮次 */
  sessionId?: string;
  content: string;
  status: 'generating' | 'completed' | 'error' | 'cancelled';
  error?: string;
  startedAt: number;
  abortController: AbortController;
  /** 用户主动插话/停止：收尾时保留已生成的部分并标记"已打断"，不当成错误 */
  cancelledByUser?: boolean;
  /** 当前处于哪个阶段：宿主执行中 / 思考 API 润色中 */
  phase?: 'executing' | 'polishing';
}

const activeGenerations = new Map<string, ActiveGeneration>();

// 只在当前中继进程内记住 Agent 消息是否已经进入派发点。
// 必须在真正发送给桥接前写入：发送本身失败时宁可保守地不给重试，不能让客户端误判后双跑。
const dispatchedAgentMessages = new Map<string, number>();

/**
 * 挂起中的「选择框」（宿主的 ask_user_question）。
 *
 * 为什么中继也要存一份：选择框是**没有任务归属**的 —— 宿主侧插件排队等答复，
 * 桥接脚本轮询取走再推上来，此刻可能压根没有正在跑的任务（比如用户在电脑网页
 * 里发起的一轮）。App 断线重连后也要能补拉，所以按 questionId 落在这里。
 */
const pendingQuestions = new Map<string, {
  questionId: string;
  sessionId?: string;
  questions: any[];
  token?: string;
  userId?: string;
  at: number;
  /**
   * `pending` 刚问不久 ｜ `waiting` 等超过 5 分钟但**仍在等**（宿主那一轮没有交给
   * 模型，所以不会出现"AI 自己把问题答了"）｜ `orphaned` 挂满 24h 已中止本轮，
   * 用户答复时 App 走「续跑」。
   */
  state?: 'pending' | 'waiting' | 'orphaned';
  /** true = state 为 orphaned（兼容旧字段）。 */
  deferred?: boolean;
}>();

/**
 * 待办保留时长：24 小时。
 *
 * 为什么从 10 分钟提到 24 小时（用户场景：发完指令人就走了，隔天才回来）：
 * 宿主的提问自己没有任何超时，人不在时那一轮会一直挂着（插件到 24h 才中止本轮）；
 * 卡片必须还在，否则用户回来什么都没有，只能重新发一遍指令。
 */
const QUESTION_TTL_MS = 24 * 60 * 60 * 1000;
const prunePendingQuestions = () => {
  const now = Date.now();
  for (const [id, item] of pendingQuestions) {
    if (now - item.at > QUESTION_TTL_MS) pendingQuestions.delete(id);
  }
};

/**
 * 该用户此刻是否正卡在"等用户答复"的选择框上。
 *
 * 用途：Agent 任务超时判定要区分"它挂了"和"它在等人" —— 正在等答复的那一轮
 * 绝不能判失败并转去让主模型回答（用户实测抱怨的"超时后主聊天模型还是回答了"
 * 就是这么来的：Agent Execution Failed (300s) → Server Background Gen）。
 */
const pendingQuestionCountForUser = (userId: string): number => {
  const now = Date.now();
  let count = 0;
  for (const item of pendingQuestions.values()) {
    if (item.userId && userId && item.userId !== userId) continue;
    if (now - item.at > QUESTION_TTL_MS) continue;
    count++;
  }
  return count;
};

/** 按「用户+会话」找到当前在跑的那一轮（插话时需要）。 */
const findActiveGenerationBySession = (userId: string, sessionId: string): ActiveGeneration | undefined => {
  if (!userId || !sessionId) return undefined;
  let latest: ActiveGeneration | undefined;
  for (const gen of activeGenerations.values()) {
    if (gen.userId !== userId || gen.sessionId !== sessionId) continue;
    if (gen.status !== 'generating') continue;
    if (!latest || gen.startedAt > latest.startedAt) latest = gen;
  }
  return latest;
};

interface DshSessionInfo {
  id: string;
  sessionId?: string;
  title: string;
  workspace?: string;
  updatedAt?: string | number;
  model?: string;
}

// Agent Hub state for reverse WebSocket and HTTP Long-Polling connections
interface ConnectedAgent {
  ws?: WSWebSocket;
  token: string;
  /** 该 Agent 归属的用户 ID（用于 App 侧越权校验；未认领时为 undefined） */
  ownerUserId?: string;
  clientName: string;
  connectedAt: number;
  lastPing: number;
  mode: 'ws' | 'polling';
  pendingPollResolvers?: Array<(taskMsg: any) => void>;
  queuedTasks?: any[];
  workspaces?: string[];
  sessions?: DshSessionInfo[];
  models?: any[];
  activeUserSessions?: Map<string, string>;
}

const connectedAgents = new Map<string, ConnectedAgent>();
const pendingAgentTasks = new Map<string, {
  resolve: (value: { success: boolean; output: string; steps: string[]; bridgeMsg?: any }) => void;
  reject: (reason: any) => void;
  timeoutId: NodeJS.Timeout;
  /** 收到任务进展/心跳时重置“无进展”计时（长任务不应按总耗时判死）。 */
  resetTimeout: () => void;
  token: string;
  userId: string;
  assistantMessageId: string;
}>();

function touchPendingAgentTask(taskId: string) {
  const pending = pendingAgentTasks.get(taskId);
  if (!pending) return;
  try {
    pending.resetTimeout();
  } catch {}
}

async function upsertMessage(userId: string, message: any) {
  if (!userId || userId === 'guest') return;
  // 2026-12-23：DSH 会话（dsh: 前缀）的消息只走桥接实时转发 / 按需取，中继不存。
  if (String(message?.sessionId ?? "").startsWith("dsh:")) return;
  await withFileLock(MESSAGES_FILE, async () => {
    const allMessages = await loadMessages();
    if (!allMessages[userId]) allMessages[userId] = [];
    const list = allMessages[userId];
    const idx = list.findIndex((m: any) => m.id === message.id);
    if (idx === -1) {
      list.push(message);
      allMessages[userId] = list;
      await saveMessages(allMessages);
      return;
    }

    const prev = list[idx];
    const wasGenerating = (prev?.status ?? '').toString() === 'generating';
    const nowGenerating = (message?.status ?? '').toString() === 'generating';

    // ⚠️ 「占位 → 最终版本」必须**换一个新的 seq**，不能原地覆盖。
    //
    // 本文件的 seq 是「数组下标 + 1」（见 /api/messages 的实现），所以原地覆盖
    // 不会改变它的 seq。而客户端靠 `afterSeq = 上次拉到的 seq` 做增量：
    // 任务开始时那条空占位（status=generating）被客户端拉到、游标推进到它，
    // 等它被原地写成最终答案时 seq 没变 —— 客户端问「50 之后的」永远拿不到它，
    // 回复就此永久丢失（2026-10-24 Gemini 审核指出 + 我核对代码确认）。
    //
    // 客户端那侧已经加了「生成中的占位不推进游标」作为第一道防线；这里把完成的
    // 那条**挪到数组末尾**，让它拿到一个必然大于任何旧游标的 seq，作为第二道。
    // 只有当「旧的是 generating、新来的不是」时才移动 —— 否则每次内容更新都会
    // 改变位置，把时间顺序搅乱。
    if (wasGenerating && !nowGenerating) {
      const merged = { ...prev, ...message };
      list.splice(idx, 1);
      list.push(merged);
      allMessages[userId] = list;
      await saveMessages(allMessages);
      return;
    }

    list[idx] = { ...prev, ...message };
    allMessages[userId] = list;
    await saveMessages(allMessages);
  });
}

/**
 * 把盘上残留的 `status=generating` 占位收尾成「已中断」。
 *
 * 为什么必须有这一步：生成任务的收尾写在 `runServerSideGeneration` 的 try/catch 里，
 * **中继重启或进程被杀时它根本不会执行**，可空占位已经落盘了。而客户端不允许跳过
 * `generating` 推进增量游标（见 /api/messages 的 afterSeq 逻辑），所以只要盘上卡着
 * 一条，那台设备每轮增量都会重新拿到它 —— 表现为永久挂着的**空白气泡**。
 *
 * 启动时调用最安全（那时内存里没有任何活跃生成，凡是 generating 都是僵尸）；
 * 运行期调用也安全，会跳过 activeGenerations 里还活着的那几轮。
 */
async function sweepStaleGeneratingPlaceholders() {
  try {
    const all = await loadMessages();
    let fixed = 0;
    const fixedIds: string[] = [];
    for (const [userId, list] of Object.entries(all)) {
      if (!Array.isArray(list)) continue;
      for (const msg of list) {
        if (!msg || String(msg.status ?? "") !== "generating") continue;
        // 还活着的这一轮不要动
        if (activeGenerations.has(`${userId}_${msg.id}`)) continue;
        const keep = String(msg.content ?? "");
        msg.content = keep || "（这条回复在生成过程中被中断了）";
        msg.status = "cancelled";
        msg.timestamp = new Date().toISOString();
        fixed++;
        if (fixedIds.length < 5) fixedIds.push(String(msg.id ?? "?"));
      }
    }
    if (fixed > 0) {
      await saveMessages(all);
      console.log(`[Startup] 收尾 ${fixed} 条卡在 generating 的残留占位（例：${fixedIds.join(", ")}）`);
    }
  } catch (err: any) {
    console.warn(`[Startup] 清理残留占位失败: ${err?.message || err}`);
  }
}

/** 按消息 id 读取云端已存的那条（用于"不要用更短的内容覆盖更长内容"）。 */
async function findMessageById(userId: string, messageId: string): Promise<any | undefined> {
  if (!userId || userId === 'guest' || !messageId) return undefined;
  try {
    const allMessages = await loadMessages();
    return (allMessages[userId] || []).find((m: any) => m?.id === messageId);
  } catch {
    return undefined;
  }
}

async function runServerSideGeneration({
  userId,
  assistantMessageId,
  messages,
  settings,
  images,
  io,
  e2e
}: {
  userId: string;
  assistantMessageId: string;
  messages: any[];
  settings: any;
  /** App 附件图片（{data, mediaType, name?}）。原样下发给桥接，由插件换成宿主的持久引用。 */
  images?: any[];
  io: Server;
  /** App 的 E2E 命令信封（agentMode=true 时必填；中继原样转发给桥接验签） */
  e2e?: any;
}) {
  const genKey = `${userId}_${assistantMessageId}`;
  if (activeGenerations.has(genKey)) {
    return;
  }

  // Safely extract and resolve target sessionId
  const resolvedSessionId = (
    settings?.sessionId ||
    (messages && messages.length > 0 ? (messages[messages.length - 1]?.sessionId || messages[0]?.sessionId) : "") ||
    ""
  ).toString().trim();

  const abortController = new AbortController();
  const genState: ActiveGeneration = {
    userId,
    assistantMessageId,
    sessionId: resolvedSessionId,
    content: "",
    status: 'generating',
    startedAt: Date.now(),
    abortController,
    phase: settings?.agentMode === true ? 'executing' : 'polishing',
  };
  activeGenerations.set(genKey, genState);

  // Initial placeholder save in DB
  const initialAssistantMessage = {
    id: assistantMessageId,
    sessionId: resolvedSessionId,
    role: 'assistant',
    content: '',
    timestamp: new Date().toISOString(),
    type: 'text',
    status: 'generating',
  };
  // 不要用这个空占位覆盖云端已有的同 id 消息：那条可能已经有内容
  // （例如客户端在插话前已经把半句推上来过），覆盖掉就会出现"这端有、那端空"。
  const existingBeforeStart = await findMessageById(userId, assistantMessageId);
  // ⚠️ 这里原本写的是 `.trim().isEmpty` —— 那是 Dart 的写法，JS 里 `String.isEmpty`
  // 恒为 undefined（假值），整条判断等于只剩「消息不存在才写占位」，
  // 「云端已有内容就不要用空占位覆盖」这半句从来没生效过。改成 `.length === 0`。
  if (!existingBeforeStart || (existingBeforeStart.content ?? '').toString().trim().length === 0) {
    await upsertMessage(userId, initialAssistantMessage);
  }

  // 这三个变量提到 try 外面：catch 里的"被用户打断"分支也要用它们
  // （保留已生成的内容与执行结果），放在 try 内会取不到作用域。
  const isAgentMode = settings?.agentMode === true;
  let agentExecutionResult: { status: 'completed' | 'failed'; steps: string[]; rawOutput?: string; timestamp?: string } | null = null;
  // 桥接签名的 agent_result 原始消息（App 验签用；随 SSE / 推送事件原样透传）
  let agentResultMsg: any = null;
  /** Agent 阶段是否失败：失败时不再继续生成（绝不能拿主模型替 Agent 作答）。 */
  let agentStageFailed = false;
  let accumulatedContent = "";
  let accumulatedReasoning = "";

  try {
    // 修复：客户端字段是 harnessToken，此前误读 agentToken 导致永远取空 → 全落默认 token
    const agentToken = readUserAgentToken(settings);

    const onChunk = (chunk: string, reasoningChunk?: string) => {
      if (chunk) accumulatedContent += chunk;
      if (reasoningChunk) accumulatedReasoning += reasoningChunk;
      genState.content = accumulatedContent;
      const chunkPayload = {
        messageId: assistantMessageId,
        chunk,
        reasoningChunk: reasoningChunk || "",
        fullContent: accumulatedContent,
        fullReasoning: accumulatedReasoning,
      };
      io.to(`user_${userId}`).emit("chat_chunk", chunkPayload);
      generationEvents.emit(`chunk_${assistantMessageId}`, chunkPayload);
    };

    let workingMessages = [...messages];
    const lastUserMsg = workingMessages[workingMessages.length - 1] || { role: 'user', content: ' ' };
    const rawUserPrompt = typeof lastUserMsg.content === 'string' ? lastUserMsg.content : (lastUserMsg.content?.[0]?.text || '');

    if (isAgentMode) {
      const agent = connectedAgents.get(agentToken);
      const isAgentOnline = agent && (
        (agent.ws && agent.ws.readyState === WSWebSocket.OPEN) ||
        (Date.now() - agent.lastPing < 45000)
      );

      if (!isAgentOnline) {
        // Agent is offline
        const offlineNotice = `> ⚠️ **【本地 Agent 模式提示】**\n> 检测到您已开启 **Agent 模式**，但未检测到本地 Agent 桥接连接。\n>\n> **快速解决**：\n> 1. 打开应用右上角 **设置 ➔ 🤖 本地 Agent**；\n> 2. 复制启动命令并在本地终端运行：\`python lxai_bridge.py --token "${agentToken}" --server "${SERVER_BASE_URL}" --harness-url "http://127.0.0.1:3080"\`；\n> 3. 或在聊天输入框左侧一键切换回 **「💬 普通模式」**。`;
        
        onChunk(offlineNotice);
        genState.status = 'completed';
        genState.content = offlineNotice;
        const offlineMsg = {
          id: assistantMessageId,
          sessionId: resolvedSessionId,
          role: 'assistant',
          content: offlineNotice,
          timestamp: new Date().toISOString(),
          type: 'text',
          status: 'completed',
          isAgentMode: true,
          agentExecution: {
            status: 'failed',
            steps: ['尝试连接本地 Agent: 失败 (本地未启动桥接程序或离线)'],
            rawOutput: 'Agent Offline',
            timestamp: new Date().toISOString(),
          }
        };
        await upsertMessage(userId, offlineMsg);
        io.to(`user_${userId}`).emit("chat_completed", {
          messageId: assistantMessageId,
          content: offlineNotice,
          isAgentMode: true,
          agentExecution: offlineMsg.agentExecution
        });
        // SSE 侧必须补一个终止事件：这条分支以前只发 socket.io 的 chat_completed
        // 就直接 return，于是那条 SSE 连接既没有 done、也没有 res.end() —— 手机端
        // 只能干等（客户端 receiveTimeout 是 10 分钟）。期间界面一直停在"生成中"，
        // 而"生成中"会把所有定时对账跳过（见 chat_provider 的 if (!_isGenerating)），
        // 也就是一旦命中就再也恢复不了。补上 completed_<id> 让 SSE 正常收尾。
        generationEvents.emit(`completed_${assistantMessageId}`, {
          messageId: assistantMessageId,
          content: offlineNotice,
          isAgentMode: true,
          agentExecution: offlineMsg.agentExecution
        });
        return;
      }

      // Agent is online -> dispatch task
      const taskId = `task_${Date.now()}_${Math.random().toString(36).substring(2, 7)}`;
      console.log(`[Agent Hub] Dispatching task ${taskId} to agent for token [${maskToken(agentToken)}] (mode: ${agent.mode || 'ws'})`);

      io.to(`user_${userId}`).emit("agent_task_started", {
        messageId: assistantMessageId,
        taskId,
        initialStep: "已将需求派发至本地 Agent..."
      });
      generationEvents.emit(`task_started_${assistantMessageId}`, {
        messageId: assistantMessageId,
        taskId,
        initialStep: "已将需求派发至本地 Agent..."
      });

      try {
        const taskPromise = new Promise<{ success: boolean; output: string; steps: string[]; bridgeMsg?: any }>((resolve, reject) => {
          /**
           * 任务超时：**正在等用户确认时不算超时**。
           *
           * 为什么必须这样：Agent 那一轮可能正卡在 `ask_user_question`（或审批）上等用户
           * 答复，这是"正常在工作"，不是"死了"。旧逻辑 300 秒一到就判失败，接着进入润色
           * 阶段拿**主模型**把这轮"回答"了 —— 用户实测看到的就是
           * 「超时后主聊天模型还是回答了」（中继日志：Agent Execution Failed (300s) →
           * Server Background Gen Calling ... completions）。
           */
          // ⚠️ 2026-12-25：这里是「多久没有进展」的空闲超时，不是整轮任务的总时限。
          // 每来一条 agent_step / agent_content / agent_heartbeat 都会重置（见
          // touchPendingAgentTask）。DSH 长任务可能跑几小时，只在桥接长时间完全没动静时
          // 才判死；等用户答选择框/审批期间仍按原逻辑顺延。
          let timeoutId: NodeJS.Timeout;
          const armTimeout = (graceForPendingDecision: boolean) => {
            timeoutId = setTimeout(() => {
              const waiting = pendingQuestionCountForUser(userId);
              if (!graceForPendingDecision && waiting > 0) {
                console.log(
                  `[Agent Hub] 任务 ${taskId} 仍在等待用户处理（${waiting} 条待答），超时顺延 ${Math.round(AGENT_TASK_PENDING_GRACE_MS / 60000)} 分钟`,
                );
                armTimeout(true);
                return;
              }
              pendingAgentTasks.delete(taskId);
              reject(new Error(
                `本地 Agent 长时间没有新进展（已等待 ${Math.round(
                  (graceForPendingDecision ? AGENT_TASK_PENDING_GRACE_MS : AGENT_TASK_TIMEOUT_MS) / 60000,
                )} 分钟无进展）`,
              ));
            }, graceForPendingDecision ? AGENT_TASK_PENDING_GRACE_MS : AGENT_TASK_TIMEOUT_MS);
          };
          armTimeout(false);

          pendingAgentTasks.set(taskId, {
            resolve,
            reject,
            get timeoutId() { return timeoutId; },
            resetTimeout: () => {
              clearTimeout(timeoutId);
              armTimeout(false);
            },
            token: agentToken,
            userId,
            assistantMessageId,
          } as any);
        });

        const selectedSessionId = (settings?.agentSessionId || "").trim();
        // 不再回退到 'deepseek-agent'：本地没有这个工作区，回退过去只会让
        // 本地 Agent 宿主找不到目录、任务卡住直到超时。留空 = 用电脑端默认工作区。
        const selectedWorkspace = (settings?.agentWorkspace || "").trim();
        
        // 自动绑定对话会话：若设置未指定特定会话，按用户维度维持一个稳定的活跃会话标识
        let sessionId = selectedSessionId;
        if (!sessionId) {
          if (!agent.activeUserSessions) agent.activeUserSessions = new Map<string, string>();
          let userAssignedSid = agent.activeUserSessions.get(userId);
          if (!userAssignedSid) {
            userAssignedSid = `session_${Date.now()}_${Math.random().toString(36).substring(2, 7)}`;
            agent.activeUserSessions.set(userId, userAssignedSid);
          }
          sessionId = userAssignedSid;
        }

        const taskPayload = e2eAttachCommand({
          type: "run_agent",
          taskId,
          sessionId,
          agentSessionId: sessionId,
          agentWorkspace: selectedWorkspace,
          prompt: rawUserPrompt,
          messages: workingMessages.slice(-5),
          // 图片（App 附件）：原样下发，由插件调宿主的 attachments 服务换成持久引用。
          // 只有真带了图才加这个字段 —— 桥接与插件都按"有 images 才处理"写的，
          // 空数组会让两边多做一次无意义的判断。
          ...(Array.isArray(images) && images.length > 0 ? { images } : {}),
          harnessUrl: settings?.agentHarnessUrl || "http://127.0.0.1:3080",
          model: settings?.agentModel || "deepseek-v4-flash",
          reasoningEffort: settings?.agentReasoningEffort || "high",
          reasoning_effort: settings?.agentReasoningEffort || "high",
          permission: settings?.agentPermission || "workspace-write",
          apiEndpoint: settings?.apiEndpoint || "",
          apiKey: settings?.apiKey || "",
          chatModel: settings?.modelName || ""
        }, e2e);

        // 在派发动作之前登记消息 id。即使紧接着 send / resolver / queue 失败也保留记录，
        // 让客户端按“可能已经送达”处理，避免因回程错误而把有副作用的任务跑第二遍。
        dispatchedAgentMessages.set(assistantMessageId, Date.now());

        // Dispatch via WS if available, otherwise deliver to pending long-polling or task queue
        if (agent.ws && agent.ws.readyState === WSWebSocket.OPEN) {
          agent.ws.send(JSON.stringify(taskPayload));
        } else if (agent.pendingPollResolvers && agent.pendingPollResolvers.length > 0) {
          const resolver = agent.pendingPollResolvers.shift();
          if (resolver) resolver(taskPayload);
        } else {
          if (!agent.queuedTasks) agent.queuedTasks = [];
          agent.queuedTasks.push(taskPayload);
        }

        const taskResult = await taskPromise;
        agentResultMsg = taskResult.bridgeMsg || null;
        agentExecutionResult = {
          status: taskResult.success ? 'completed' : 'failed',
          steps: taskResult.steps && taskResult.steps.length > 0 ? taskResult.steps : ['本地执行完成'],
          rawOutput: taskResult.output,
          timestamp: new Date().toISOString()
        };

        io.to(`user_${userId}`).emit("agent_task_finished", {
          messageId: assistantMessageId,
          taskId,
          result: agentExecutionResult,
          bridgeMsg: agentResultMsg,
        });
        generationEvents.emit(`task_finished_${assistantMessageId}`, {
          messageId: assistantMessageId,
          taskId,
          result: agentExecutionResult,
          bridgeMsg: agentResultMsg,
        });

        // Construct Stage 2 augmented prompt for the App's target model
        const augmentedPrompt = `用户提出的需求：\n${rawUserPrompt}\n\n====================\n【本地 Agent 执行产出的真实数据与环境结果】：\n${taskResult.output}\n====================\n\n【任务要求】：\n本地智能体已在用户本地环境执行完毕并返回了上述数据。请你结合用户的原始问题与上述本地执行结果，进行条理清晰、严谨专业的总结与深度回答。`;
        
        workingMessages = [
          ...workingMessages.slice(0, -1),
          { ...lastUserMsg, content: augmentedPrompt }
        ];

      } catch (agentErr: any) {
        console.error("[Agent Execution Failed]:", agentErr);
        agentStageFailed = true;
        agentExecutionResult = {
          status: 'failed',
          steps: [`执行出错: ${agentErr.message || '本地响应超时'}`],
          rawOutput: String(agentErr),
          timestamp: new Date().toISOString()
        };
        io.to(`user_${userId}`).emit("agent_task_finished", {
          messageId: assistantMessageId,
          taskId,
          result: agentExecutionResult
        });
      }
    }

    // Agent 阶段失败时**不进入润色阶段**（也就是不拿主模型来"回答"）。
    //
    // 为什么：润色阶段的意义是"把本地执行结果总结给用户"。执行都失败了，再调主模型
    // 只会让它凭空编一段回答 —— 用户实测看到的现象就是「超时后主聊天模型还是回答了」
    // （中继日志：Agent Execution Failed (300s) → Server Background Gen Calling completions）。
    // 这里改为写一条如实的失败说明，用户答复/重试后那一轮会继续。
    if (isAgentMode && agentStageFailed) {
      const waiting = pendingQuestionCountForUser(userId);
      const notice = waiting > 0
        ? '本地 Agent 正在等你确认（选择框 / 授权卡片），这一轮会一直等你的答复，不会自己继续。'
        : `本地 Agent 这一轮没有拿到结果（${agentExecutionResult?.steps?.[0] ?? '执行失败'}）。如果你那边还有等待确认的卡片，它就是在等你答复；否则可以重发一次。`;
      const failedMessage = {
        id: assistantMessageId,
        sessionId: resolvedSessionId,
        role: 'assistant',
        content: notice,
        timestamp: new Date().toISOString(),
        type: 'text',
        status: 'completed',
        isAgentMode: true,
        agentExecution: agentExecutionResult,
      };
      await upsertMessage(userId, failedMessage);
      io.to(`user_${userId}`).emit("chat_completed", {
        messageId: assistantMessageId,
        content: notice,
        isAgentMode: true,
        agentExecution: agentExecutionResult,
      });
      generationEvents.emit(`completed_${assistantMessageId}`, {
        messageId: assistantMessageId,
        content: notice,
        isAgentMode: true,
        agentExecution: agentExecutionResult,
        bridgeMsg: agentResultMsg,
      });
      genState.status = 'completed';
      genState.content = notice;
      return;
    }

    // 二次润色已移除：Agent 执行完毕直接使用宿主原始输出，不再调用主模型总结/改写，
    // 也不再拆出第二条「回答气泡」。

    const apiEndpoint = settings?.apiEndpoint?.trim();
    /**
     * ⚠️ 2026-11-17（审计 #42 ⑥）：**不再回退到服务端的 GEMINI_API_KEY**。
     *
     * 原写法 `settings?.apiKey || process.env.GEMINI_API_KEY || ""` 意味着：
     * 只要请求方不传 key，服务端就用自己的 key 替他生成 —— 谁都能白嫖。
     * 现在没有配置这个环境变量（生产 .env 里没有），所以影响为零；
     * 但**一旦哪天为了别的功能配上它**，这条回退会立刻变成一个白嫖入口。
     * 直接用空串：客户端不传 key 就走"未配置主模型 Key"的既有降级路径。
     */
    const apiKey = settings?.apiKey || "";
    const modelName = settings?.modelName;
    const systemInstruction = settings?.systemInstruction;
    let contextLength = settings?.contextLength || 30000;
    const sessionSummary = settings?.sessionSummary;

    if (isAgentMode) {
      const raw = (agentExecutionResult?.rawOutput ?? '').toString().trim();
      const notice = raw.length > 0
        ? raw
        : '本地 Agent 已完成本轮执行（这一轮没有文本输出）。';
      const doneMessage = {
        id: assistantMessageId,
        sessionId: resolvedSessionId,
        role: 'assistant',
        content: notice,
        timestamp: new Date().toISOString(),
        type: 'text',
        status: 'completed',
        isAgentMode: true,
        ...(agentExecutionResult ? { agentExecution: agentExecutionResult } : {}),
      };
      await upsertMessage(userId, doneMessage);
      io.to(`user_${userId}`).emit("chat_completed", {
        messageId: assistantMessageId,
        content: notice,
        isAgentMode: true,
        agentExecution: agentExecutionResult,
      });
      generationEvents.emit(`completed_${assistantMessageId}`, {
        messageId: assistantMessageId,
        content: notice,
        isAgentMode: true,
        agentExecution: agentExecutionResult,
        bridgeMsg: agentResultMsg,
      });
      genState.status = 'completed';
      genState.content = notice;
      console.log('[Server Background Gen] Agent 模式直接返回宿主原始输出（二次润色已移除）');
      return;
    }

    // 自动结合服务端维护的 model_limits.json 校验与修正上限，若用户填写的数值超过限制则自动更正
    const serverModelLimit = await getEffectiveModelContextLimit(modelName);
    if (serverModelLimit && serverModelLimit > 0 && contextLength > serverModelLimit) {
      console.log(`[Server Context Safe Guard] Context length ${contextLength} exceeds model limit ${serverModelLimit} for ${modelName}. Auto-corrected to ${serverModelLimit}.`);
      contextLength = serverModelLimit;
    }

    if (apiEndpoint) {
      // OpenAI compatible flow
      const url = getChatCompletionsUrl(apiEndpoint);
      console.log(`[Server Background Gen] Calling OpenAI compatible API: ${url} (model: ${modelName || 'default'})`);
      
      const systemMessage: any[] = [];
      if (systemInstruction) {
        systemMessage.push({ role: 'system', content: systemInstruction });
      }
      if (sessionSummary && typeof sessionSummary === 'string' && sessionSummary.trim()) {
        systemMessage.push({ role: 'system', content: `【📜 前文对话核心背景摘要】:\n${sessionSummary.trim()}` });
      }

      const mapMessageToContent = (msg: any) => {
        let text = msg.content || '';
        // 自动清洗历史消息中的错误提示占位符，避免污染大模型上下文
        text = text.replace(/\n*\*\s*\(请求异常[^\)]*\)\s*\*/g, '').trim();
        if (!text) {
          const hasAudio = (Array.isArray(msg.attachments) && msg.attachments.some((a: any) => typeof a === 'string' && a.startsWith('data:audio/'))) || msg.type === 'voice';
          if (hasAudio) {
            text = '[用户发送了一条语音消息。提示：当前客户端未配置 ASR 语音识别转写服务，大模型接收到的是音频条。请直接回复已收到语音消息，并提醒用户在 App「设置 ➔ 语音识别与合成」中配置 ASR 识别服务即可直接与 AI 进行语音文本交互。]';
          } else if (msg.type === 'image' || (Array.isArray(msg.attachments) && msg.attachments.some((a: any) => typeof a === 'string' && a.startsWith('data:image/')))) {
            text = '[图片]';
          } else {
            text = ' ';
          }
        }
        if (msg.quote) {
          text = `引用消息: "${msg.quote.content}"\n\n回复上面的消息: ${text}`;
        }
        if (msg.type === 'image' && msg.mediaUrl) {
          return [
            { type: 'text', text: text || ' ' },
            { type: 'image_url', image_url: { url: msg.mediaUrl } }
          ];
        }
        return text || ' ';
      };

      let currentTokens = 0;
      const recentHistory: any[] = [];
      const historyMessages = workingMessages.slice(0, -1).reverse();
      for (const msg of historyMessages) {
        const msgTokens = Math.ceil((msg.content || "").length * 1.5);
        if (currentTokens + msgTokens > contextLength) break;
        currentTokens += msgTokens;
        recentHistory.unshift(msg);
      }

      const formattedHistory = recentHistory.map((m: any) => ({
        role: m.role === 'assistant' ? 'assistant' : 'user',
        content: mapMessageToContent(m),
      }));

      const finalLastMsg = workingMessages[workingMessages.length - 1] || { role: 'user', content: ' ' };
      const formattedLast = {
        role: 'user',
        content: mapMessageToContent(finalLastMsg),
      };

      const requestBody = {
        model: modelName || "local-model",
        messages: [
          ...systemMessage,
          ...formattedHistory,
          formattedLast,
        ],
        stream: true,
      };

      console.log(`[Server Background Gen] Request Body:`, JSON.stringify(requestBody).substring(0, 200));

      const resp = await fetch(url, {
        method: "POST",
        headers: {
          "Content-Type": "application/json",
          "Accept": "application/json, text/event-stream",
          "User-Agent": "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AetherX/1.0",
          "Authorization": `Bearer ${apiKey || "lm-studio"}`,
        },
        body: JSON.stringify(requestBody),
        signal: abortController.signal,
      });

      if (!resp.ok) {
        const errBody = await resp.text().catch(() => "");
        throw new Error(`API 返回错误 ${resp.status}: ${errBody.substring(0, 300)}`);
      }

      if (resp.body) {
        const reader = resp.body.getReader();
        const decoder = new TextDecoder();
        let buffer = "";

        while (true) {
          const { done, value } = await reader.read();
          if (done) break;
          buffer += decoder.decode(value, { stream: true });
          const lines = buffer.split("\n");
          buffer = lines.pop() || "";

          for (const line of lines) {
            const trimmed = line.trim();
            if (!trimmed || !trimmed.startsWith("data:")) continue;
            const dataStr = trimmed.slice(5).trim();
            if (dataStr === "[DONE]") continue;
            try {
              const json = JSON.parse(dataStr);
              const deltaContent = json.choices?.[0]?.delta?.content || json.choices?.[0]?.text || "";
              const deltaReasoning = json.choices?.[0]?.delta?.reasoning_content || json.choices?.[0]?.delta?.reasoning || "";
              if (deltaContent || deltaReasoning) {
                onChunk(deltaContent, deltaReasoning);
              }
            } catch (_) {}
          }
        }
      } else {
        const json: any = await resp.json();
        const full = json.choices?.[0]?.message?.content || "";
        if (full) onChunk(full);
      }

    } else {
      // Google Gemini SDK flow
      const { GoogleGenAI } = await import("@google/genai");
      const ai = new GoogleGenAI({ apiKey: apiKey || process.env.GEMINI_API_KEY || "" });
      const targetModel = modelName || "gemini-2.5-flash";

      const mapToGeminiParts = (msg: any) => {
        let text = msg.content;
        if (!text) {
          if (msg.type === 'image') text = '[图片]';
          else if (msg.type === 'voice') text = '[语音]';
          else text = ' ';
        }
        if (msg.quote) {
          text = `引用消息: "${msg.quote.content}"\n\n回复上面的消息: ${text}`;
        }
        const parts: any[] = [{ text: text || ' ' }];
        if ((msg.type === 'image' || msg.type === 'voice') && msg.mediaUrl) {
          try {
            const commaIndex = msg.mediaUrl.indexOf(',');
            if (commaIndex !== -1) {
              const base64Data = msg.mediaUrl.substring(commaIndex + 1);
              const metaPart = msg.mediaUrl.substring(0, commaIndex);
              const mimeMatch = metaPart.match(/data:([a-zA-Z0-9-]+\/[a-zA-Z0-9-.+]+)/);
              const mimeType = mimeMatch ? mimeMatch[1] : (msg.type === 'voice' ? 'audio/wav' : 'image/jpeg');
              parts.push({
                inlineData: {
                  data: base64Data,
                  mimeType,
                }
              });
            }
          } catch (e) {
            console.error("Error parsing media URL in server gen:", e);
          }
        }
        return parts;
      };

      let currentTokens = 0;
      const recentHistory: any[] = [];
      const historyMessages = workingMessages.slice(0, -1).reverse();
      for (const msg of historyMessages) {
        const msgTokens = Math.ceil((msg.content || "").length * 1.5);
        if (currentTokens + msgTokens > contextLength) break;
        currentTokens += msgTokens;
        recentHistory.unshift(msg);
      }

      const formattedHistory = recentHistory.map((m: any) => ({
        role: m.role === 'assistant' ? 'model' : 'user',
        parts: mapToGeminiParts(m),
      }));

      const finalLastMsg = workingMessages[workingMessages.length - 1] || { role: 'user', content: ' ' };
      const lastParts = mapToGeminiParts(finalLastMsg);

      const responseStream = await ai.models.generateContentStream({
        model: targetModel,
        contents: [
          ...formattedHistory,
          { role: 'user', parts: lastParts },
        ],
        config: {
          ...(systemInstruction ? { systemInstruction } : {}),
          tools: [{ googleSearch: {} }] as any,
        }
      });

      for await (const chunk of responseStream) {
        if (chunk.text) {
          onChunk(chunk.text);
        }
      }
    }

    genState.status = 'completed';
    genState.content = accumulatedContent;

    // 过程消息（A）的正文 = 宿主自己说的话（原始输出）；二次润色已移除，
    // 不再生成额外的回答消息（B）。
    const rawAgentOutput = (agentExecutionResult?.rawOutput ?? '').toString().trim();
    const processContent = isAgentMode ? rawAgentOutput : accumulatedContent;
    const processReasoning = isAgentMode ? '' : accumulatedReasoning;

    const finalAssistantMessage = {
      id: assistantMessageId,
      sessionId: resolvedSessionId,
      role: 'assistant',
      content: processContent,
      reasoningContent: processReasoning,
      thought: processReasoning,
      timestamp: new Date().toISOString(),
      type: 'text',
      status: 'completed',
      isAgentMode: isAgentMode || false,
      ...(agentExecutionResult ? { agentExecution: agentExecutionResult } : {})
    };
    await upsertMessage(userId, finalAssistantMessage);

    const completedPayload = {
      messageId: assistantMessageId,
      content: processContent,
      reasoningContent: processReasoning,
      isAgentMode: isAgentMode || false,
      agentExecution: agentExecutionResult,
      ...(agentResultMsg ? { bridgeMsg: agentResultMsg } : {}),
    };
    io.to(`user_${userId}`).emit("chat_completed", completedPayload);
    generationEvents.emit(`completed_${assistantMessageId}`, completedPayload);
    console.log(`[Server Background Gen] Completed for msg ${assistantMessageId} (${accumulatedContent.length} chars)`);

  } catch (err: any) {
    // 用户主动插话/停止：保留已经生成的部分，标成"已打断"，不当成错误
    if (genState.cancelledByUser) {
      genState.status = 'cancelled';
      const partial = (genState.content || '').trim();
      // 关键：不要用服务端这份（可能更短的）内容覆盖客户端已经推到云端的版本。
      // 插话时手机本地气泡里往往已经有半句，而服务端这一轮可能一个字都没攒下，
      // 直接 upsert 会把对方的半句清空 —— 表现为"手机有内容、电脑是空气泡"。
      const existing = await findMessageById(userId, assistantMessageId);
      const existingContent = (existing?.content ?? '').toString();
      const keepContent = existingContent.length > partial.length ? existingContent : partial;
      const interruptedMessage = {
        id: assistantMessageId,
        sessionId: resolvedSessionId,
        role: 'assistant',
        content: keepContent,
        reasoningContent: accumulatedReasoning || (existing?.reasoningContent ?? ''),
        timestamp: new Date().toISOString(),
        type: 'text',
        status: 'cancelled',
        isAgentMode: isAgentMode || false,
        ...(agentExecutionResult ? { agentExecution: agentExecutionResult } : {})
      };
      await upsertMessage(userId, interruptedMessage);
      io.to(`user_${userId}`).emit("chat_completed", {
        messageId: assistantMessageId,
        content: keepContent,
        reasoningContent: interruptedMessage.reasoningContent,
        interrupted: true,
        isAgentMode: isAgentMode || false,
        agentExecution: agentExecutionResult
      });
      generationEvents.emit(`completed_${assistantMessageId}`, {
        messageId: assistantMessageId,
        content: keepContent,
        reasoningContent: interruptedMessage.reasoningContent,
        interrupted: true,
        isAgentMode: isAgentMode || false,
        agentExecution: agentExecutionResult,
        ...(agentResultMsg ? { bridgeMsg: agentResultMsg } : {}),
      });
      console.log(`[Server Background Gen] 已被用户打断，保留内容 ${keepContent.length} 字 (${assistantMessageId})`);
      return;
    }
    console.error(`[Server Background Gen] Error for msg ${assistantMessageId}:`, err);
    genState.status = 'error';
    genState.error = err.message || "生成失败";

    const errorAssistantMessage = {
      id: assistantMessageId,
      sessionId: resolvedSessionId,
      role: 'assistant',
      content: genState.content || `[生成失败: ${err.message || '网络中断'}]`,
      timestamp: new Date().toISOString(),
      type: 'text',
      status: 'error',
    };
    await upsertMessage(userId, errorAssistantMessage);

    io.to(`user_${userId}`).emit("chat_error", {
      messageId: assistantMessageId,
      error: err.message || "生成失败",
    });
    generationEvents.emit(`error_${assistantMessageId}`, {
      messageId: assistantMessageId,
      error: err.message || "生成失败",
    });
  } finally {
    setTimeout(() => {
      activeGenerations.delete(genKey);
    }, 10 * 60 * 1000);
  }
}

// Ensure directories and files exist & sanitize orphan messages
async function ensureDirs() {
  try {
    await fs.mkdir(path.dirname(MESSAGES_FILE), { recursive: true });
    await fs.mkdir(UPLOADS_DIR, { recursive: true });
    // 曲库根目录（各用户子目录在首次上传/列流时按需建）
    await fs.mkdir(MUSIC_DIR, { recursive: true });
    // #69 文件互传根目录与临时分片目录（正式文件按账号建子目录，首次上传时按需建）
    await fs.mkdir(FILE_TRANSFERS_DIR, { recursive: true });
    await fs.mkdir(FILE_TRANSFERS_TMP_DIR, { recursive: true });
    // 清掉上次异常退出留下的半截上传（.tmp 里的 *.part 没有对应库行，纯垃圾）
    try {
      const tmpDir = path.join(MUSIC_DIR, ".tmp");
      const leftovers = await fs.readdir(tmpDir).catch(() => [] as string[]);
      for (const name of leftovers) {
        if (!name.endsWith(".part")) continue;
        await fs.unlink(path.join(tmpDir, name)).catch(() => {});
      }
    } catch { /* 目录都不存在就没什么可清 */ }
    
    const checkFile = async (filePath: string, defaultContent: any) => {
      await safeReadJSON(filePath, defaultContent);
    };

    await checkFile(MESSAGES_FILE, {}); // Map of userId -> messages[]
    await checkFile(USERS_FILE, []); // Simple user list
    await checkFile(SETTINGS_FILE, {}); // Map of userId -> settings

    // 2026-11-18：设置从 JSON 迁进 SQLite。
    // 只在表为空时执行一次；settings.json 原文件**保留不删**（回滚依据）。
    try {
      const migratedSettings = await migrateSettingsJsonToDb();
      if (migratedSettings > 0) {
        console.log(`[DB] 已把 ${migratedSettings} 个账号的设置从 settings.json 迁入 lxai.db`);
      }
      const migratedMsgs = await migrateMessagesJsonToDb();
      if (migratedMsgs.sessions > 0 || migratedMsgs.messages > 0) {
        console.log(`[DB] 已把 ${migratedMsgs.sessions} 个会话 / ${migratedMsgs.messages} 条消息从 JSON 迁入 lxai.db`);
      }
      // 第三期：剩下 6 个「整份读写」的小文件（users / active_sessions /
      // deletion_signals / model_limits / pending-decisions / login_attempts）。
      const migratedSmall = await migrateSmallFilesToDb();
      if (migratedSmall.length > 0) {
        console.log(`[DB] 已把 ${migratedSmall.length} 个小文件迁入 kv 表：${migratedSmall.join(", ")}`);
      }
      // 第三期 11.1 第一步：把设置里的三张 base64 图拆成独立文件（读时再拼回，App 无感）
      const movedMedia = await migrateSettingsMediaToFiles();
      if (movedMedia > 0) {
        console.log(`[DB] 已把 ${movedMedia} 个账号的设置图片拆成独立文件（settings_media/）`);
      }
    } catch (err: any) {
      // ⚠️ 迁移失败不能静默吞掉：此时库里可能还是空的，用户会看到"设置全没了"。
      // 让它显式报出来，人一眼就能判断该回滚还是重试。
      console.error("[DB] 设置迁移失败（本次按空库继续，设置会读不到）:", err?.message ?? err);
    }

    // 启动时把历史遗留的明文密钥迁移为密文（AES-256-GCM），并启动保留期巡检
    await migratePlaintextSecrets();
    startRetentionSweeper();

    // Clean any orphan messages (messages with empty or missing sessionId)
    await withFileLock(MESSAGES_FILE, async () => {
      const allMessages = await loadMessages();
      let changed = false;
      for (const uid of Object.keys(allMessages)) {
        const msgs = allMessages[uid];
        if (Array.isArray(msgs)) {
          const cleaned = msgs.filter((m: any) => m && m.id && m.sessionId && m.sessionId.toString().trim() !== '');
          if (cleaned.length !== msgs.length) {
            allMessages[uid] = cleaned;
            changed = true;
          }
        }
      }
      if (changed) {
        await saveMessages(allMessages);
        console.log(`[Data Sanitizer] Purged orphan messages without valid sessionId from server storage.`);
      }
    });
  } catch (error) {
    console.error("Error creating directories:", error);
  }
}

const storage = multer.diskStorage({
  destination: (req, file, cb) => {
    cb(null, UPLOADS_DIR);
  },
  filename: (req, file, cb) => {
    const uniqueSuffix = Date.now() + "-" + Math.round(Math.random() * 1e9);
    cb(null, uniqueSuffix + path.extname(file.originalname));
  },
});

const upload = multer({ 
  storage,
  limits: { fileSize: 100 * 1024 * 1024 } // 100MB limit for ultra-high-res photos (up to 9248x6930)
});

// ==================== 天气 / 定位（2026-12-24，#78/#66） ====================
//
// 数据流（用户 2026-12-24 定稿）：
//   手机 App（geolocator 前台定位）→ POST /api/weather/location → 中继只存最新一条位置
//   → 中继自己调 Open-Meteo 拉天气 / AQI、调 BigDataCloud 反查区县名 → 存 weather_state.data
//   → 手机 / 电脑 App 读 GET /api/weather/:userId；DSH 插件读 GET /api/weather/dsh/latest。
// 不存历史轨迹；注销账号时删 weather_state 行。
//
// ⚠️ 天气 / AQI 的刷新都在中继做（后台每 2 分钟查一次谁的快照过期，外加按需单飞刷新），
//    不依赖 App 是否打开。Open-Meteo 免费接口没有 key；失败时保留旧快照并冷却 60 秒，
//    不要把「取不到」伪造成新天气。
const WEATHER_TTL_MS = 15 * 60 * 1000;
const WEATHER_AQI_TTL_MS = 30 * 60 * 1000;
const WEATHER_PLACE_TTL_MS = 24 * 60 * 60 * 1000;
const WEATHER_FETCH_TIMEOUT_MS = 9000;
const WEATHER_FORECAST_URL = "https://api.open-meteo.com/v1/forecast";
const WEATHER_AIR_URL = "https://air-quality-api.open-meteo.com/v1/air-quality";
const WEATHER_GEO_URL = "https://api.bigdatacloud.net/data/reverse-geocode-client";
const weatherRefreshInFlight = new Map<string, Promise<void>>();
const weatherFailUntil = new Map<string, number>();
const weatherAqiFailUntil = new Map<string, number>();

type WeatherState = {
  location: { lat: number; lon: number; accuracy: number | null; updatedAt: number } | null;
  place: { district: string; city: string; region: string; country: string; lat: number; lon: number; fetchedAt: number } | null;
  weather: any | null;
  aqi: any | null;
};

function weatherNum(v: any): number | null {
  const n = Number(v);
  return Number.isFinite(n) ? n : null;
}

function weatherCoord(v: any, min: number, max: number): number | null {
  const n = Number(v);
  if (!Number.isFinite(n) || n < min || n > max) return null;
  return n;
}

function readWeatherState(userId: string): WeatherState | null {
  try {
    const row = getDb().prepare("SELECT data FROM weather_state WHERE user_id = ?").get(userId) as { data: string } | undefined;
    if (!row) return null;
    const parsed = JSON.parse(row.data);
    if (!parsed || typeof parsed !== "object") return null;
    return {
      location: parsed.location ?? null,
      place: parsed.place ?? null,
      weather: parsed.weather ?? null,
      aqi: parsed.aqi ?? null,
    };
  } catch (e: any) {
    console.warn(`[Weather] 读取快照失败 user=${userId}: ${e?.message ?? e}`);
    return null;
  }
}

function writeWeatherState(userId: string, state: WeatherState): void {
  getDb().prepare("INSERT OR REPLACE INTO weather_state (user_id, data, updated_at) VALUES (?, ?, ?)")
    .run(userId, JSON.stringify(state), Date.now());
}

async function weatherFetchJson(url: string, timeoutMs = WEATHER_FETCH_TIMEOUT_MS): Promise<any> {
  const ctl = new AbortController();
  const timer = setTimeout(() => ctl.abort(), timeoutMs);
  try {
    const resp = await fetch(url, {
      signal: ctl.signal,
      headers: { accept: "application/json", "user-agent": "LxAI-Weather/1.0" },
    });
    if (!resp.ok) throw new Error(`HTTP ${resp.status}`);
    return await resp.json();
  } finally {
    clearTimeout(timer);
  }
}

async function fetchWeatherFromOpenMeteo(lat: number, lon: number): Promise<any> {
  const q = new URLSearchParams({
    latitude: String(lat),
    longitude: String(lon),
    current: "temperature_2m,relative_humidity_2m,apparent_temperature,is_day,precipitation,weather_code,cloud_cover,pressure_msl,surface_pressure,wind_speed_10m,wind_direction_10m",
    hourly: "temperature_2m,weather_code,precipitation_probability,is_day,visibility",
    daily: "weather_code,temperature_2m_max,temperature_2m_min,sunrise,sunset,uv_index_max,precipitation_probability_max",
    timezone: "auto",
    forecast_days: "7",
  });
  const j = await weatherFetchJson(`${WEATHER_FORECAST_URL}?${q.toString()}`);
  const c = j?.current ?? {};
  const h = j?.hourly ?? {};
  const d = j?.daily ?? {};
  const hTimes: string[] = Array.isArray(h.time) ? h.time : [];
  const cTime = String(c.time ?? "");
  const cHour = cTime.slice(0, 13);
  let hStart = hTimes.findIndex((t) => String(t).slice(0, 13) === cHour);
  if (hStart < 0) hStart = 0;
  const hourly = hTimes.slice(hStart, hStart + 24).map((time, i) => ({
    time: String(time),
    temperature: weatherNum(h.temperature_2m?.[hStart + i]),
    weatherCode: weatherNum(h.weather_code?.[hStart + i]),
    precipProb: weatherNum(h.precipitation_probability?.[hStart + i]),
    isDay: weatherNum(h.is_day?.[hStart + i]) === 1,
    visibility: weatherNum(h.visibility?.[hStart + i]),
  }));
  const dTimes: string[] = Array.isArray(d.time) ? d.time : [];
  const daily = dTimes.slice(0, 7).map((date, i) => ({
    date: String(date),
    weatherCode: weatherNum(d.weather_code?.[i]),
    tMax: weatherNum(d.temperature_2m_max?.[i]),
    tMin: weatherNum(d.temperature_2m_min?.[i]),
    sunrise: String(d.sunrise?.[i] ?? ""),
    sunset: String(d.sunset?.[i] ?? ""),
    uvMax: weatherNum(d.uv_index_max?.[i]),
    precipProbMax: weatherNum(d.precipitation_probability_max?.[i]),
  }));
  return {
    fetchedAt: Date.now(),
    timezone: String(j?.timezone ?? ""),
    utcOffsetSeconds: weatherNum(j?.utc_offset_seconds) ?? 0,
    current: {
      time: cTime,
      temperature: weatherNum(c.temperature_2m),
      apparent: weatherNum(c.apparent_temperature),
      humidity: weatherNum(c.relative_humidity_2m),
      weatherCode: weatherNum(c.weather_code),
      isDay: weatherNum(c.is_day) === 1,
      precipitation: weatherNum(c.precipitation),
      cloudCover: weatherNum(c.cloud_cover),
      pressure: weatherNum(c.pressure_msl),
      windSpeed: weatherNum(c.wind_speed_10m),
      windDirection: weatherNum(c.wind_direction_10m),
      // 实况里没有 visibility，取当前小时的逐小时能见度（米）。
      visibility: hourly[0]?.visibility ?? null,
    },
    hourly,
    daily,
  };
}

async function fetchWeatherAqi(lat: number, lon: number): Promise<any> {
  const q = new URLSearchParams({
    latitude: String(lat),
    longitude: String(lon),
    current: "us_aqi,pm2_5,pm10",
    timezone: "auto",
  });
  const j = await weatherFetchJson(`${WEATHER_AIR_URL}?${q.toString()}`);
  const c = j?.current ?? {};
  const usAqi = weatherNum(c.us_aqi);
  if (usAqi === null) throw new Error("响应里没有 us_aqi");
  return {
    fetchedAt: Date.now(),
    usAqi,
    pm25: weatherNum(c.pm2_5),
    pm10: weatherNum(c.pm10),
  };
}

/**
 * 反查最小一级地名（区 / 县）。
 * BigDataCloud 对北京朝阳的 adminLevel=6 条目是「朝阳区」；zh-Hans 才是简体
 * （zh / zh-CN 会返回「朝陽區」）。取不到区县就退到 locality / city。
 */
async function fetchWeatherPlace(lat: number, lon: number): Promise<WeatherState["place"] & {}> {
  const q = new URLSearchParams({
    latitude: String(lat),
    longitude: String(lon),
    localityLanguage: "zh-Hans",
  });
  const j = await weatherFetchJson(`${WEATHER_GEO_URL}?${q.toString()}`);
  const adm: any[] = Array.isArray(j?.localityInfo?.administrative) ? j.localityInfo.administrative : [];
  const districtEntry = [...adm].reverse().find(
    (a) => Number(a?.adminLevel) === 6 && String(a?.name ?? "").trim() !== "",
  );
  const clean = (v: any) => String(v ?? "").trim();
  return {
    district: clean(districtEntry?.name) || clean(j?.locality) || clean(j?.city),
    city: clean(j?.city),
    region: clean(j?.principalSubdivision),
    country: clean(j?.countryName),
    lat,
    lon,
    fetchedAt: Date.now(),
  };
}

function isWeatherFresh(weather: any): boolean {
  return !!weather && Number.isFinite(Number(weather.fetchedAt)) && Date.now() - Number(weather.fetchedAt) <= WEATHER_TTL_MS;
}

function weatherStateNeedsRefresh(st: WeatherState | null): boolean {
  if (!st?.location) return false;
  if (!isWeatherFresh(st.weather)) return true;
  if (!st.place) return true;
  if (!st.aqi || Date.now() - Number(st.aqi.fetchedAt || 0) > WEATHER_AQI_TTL_MS) return true;
  if (!st.place || Date.now() - Number(st.place.fetchedAt || 0) > WEATHER_PLACE_TTL_MS) return true;
  return false;
}

/**
 * 按该用户的最新位置刷新地名 / 天气 / AQI。同一用户同一时刻只有一个刷新在跑（单飞）。
 * 失败只记 warn + 冷却，旧快照保持原样（由上层按 fetchedAt 标过期），不编造新值。
 */
async function refreshWeatherState(userId: string, opts?: { forceWeather?: boolean }): Promise<void> {
  const running = weatherRefreshInFlight.get(userId);
  if (running) return running;
  const job = (async () => {
    const st = readWeatherState(userId);
    if (!st?.location) return;
    const { lat, lon } = st.location;
    const now = Date.now();
    let changed = false;
    const place = st.place;
    const placeMoved = !place || !Number.isFinite(Number(place.lat)) || !Number.isFinite(Number(place.lon)) ||
      Math.abs(Number(place.lat) - lat) > 0.01 || Math.abs(Number(place.lon) - lon) > 0.01;
    if (placeMoved || now - Number(place?.fetchedAt || 0) > WEATHER_PLACE_TTL_MS) {
      try {
        st.place = await fetchWeatherPlace(lat, lon);
        changed = true;
      } catch (e: any) {
        console.warn(`[Weather] 逆地理失败 user=${userId}: ${e?.message ?? e}`);
      }
    }
    const weatherCooldown = (weatherFailUntil.get(userId) || 0) > now;
    if (opts?.forceWeather || (!isWeatherFresh(st.weather) && !weatherCooldown)) {
      try {
        st.weather = await fetchWeatherFromOpenMeteo(lat, lon);
        weatherFailUntil.delete(userId);
        changed = true;
      } catch (e: any) {
        weatherFailUntil.set(userId, Date.now() + 60 * 1000);
        console.warn(`[Weather] Open-Meteo 天气失败 user=${userId}: ${e?.message ?? e}`);
      }
    }
    const aqiCooldown = (weatherAqiFailUntil.get(userId) || 0) > now;
    if ((!st.aqi || now - Number(st.aqi.fetchedAt || 0) > WEATHER_AQI_TTL_MS) && !aqiCooldown) {
      try {
        st.aqi = await fetchWeatherAqi(lat, lon);
        weatherAqiFailUntil.delete(userId);
        changed = true;
      } catch (e: any) {
        weatherAqiFailUntil.set(userId, Date.now() + 5 * 60 * 1000);
        console.warn(`[Weather] Open-Meteo 空气质量失败 user=${userId}: ${e?.message ?? e}`);
      }
    }
    if (changed) {
      // 并发保护：刷新期间用户可能又上报了新位置（POST 会先写 location 再等刷新）。
      // 不能把开始时读到的旧位置整份写回去，否则新位置会被这次刷新覆盖。
      const latest = readWeatherState(userId);
      if (!latest?.location) return;
      const moved =
        Math.abs(latest.location.lat - lat) > 0.01 ||
        Math.abs(latest.location.lon - lon) > 0.01;
      if (moved) return; // 旧坐标的结果直接丢弃；POST 路由会按新位置再强制刷新一次
      if (st.place && (!latest.place || Number(st.place.fetchedAt) > Number(latest.place.fetchedAt || 0))) {
        latest.place = st.place;
      }
      if (st.weather && (!latest.weather || Number(st.weather.fetchedAt) > Number(latest.weather.fetchedAt || 0))) {
        latest.weather = st.weather;
      }
      if (st.aqi && (!latest.aqi || Number(st.aqi.fetchedAt) > Number(latest.aqi.fetchedAt || 0))) {
        latest.aqi = st.aqi;
      }
      writeWeatherState(userId, latest);
    }
  })();
  weatherRefreshInFlight.set(userId, job);
  try {
    await job;
  } finally {
    weatherRefreshInFlight.delete(userId);
  }
}

/** 给 App / 插件看的那一份：不含内部字段，没有位置时返回 null（「还没有位置」）。 */
function publicWeatherSnapshot(st: WeatherState | null): any | null {
  if (!st?.location) return null;
  return {
    location: st.location,
    place: st.place
      ? { district: st.place.district, city: st.place.city, region: st.place.region, country: st.place.country }
      : null,
    weather: st.weather || null,
    aqi: st.aqi
      ? { fetchedAt: st.aqi.fetchedAt, usAqi: st.aqi.usAqi, pm25: st.aqi.pm25, pm10: st.aqi.pm10 }
      : null,
    serverTime: Date.now(),
  };
}

async function refreshAllWeatherSnapshots(): Promise<void> {
  try {
    const rows = getDb().prepare("SELECT user_id FROM weather_state").all() as Array<{ user_id: string }>;
    for (const row of rows) {
      const st = readWeatherState(row.user_id);
      if (st?.location && weatherStateNeedsRefresh(st)) {
        await refreshWeatherState(row.user_id);
      }
    }
  } catch (e: any) {
    console.warn("[Weather] 后台刷新失败:", e?.message ?? e);
  }
}

/**
 * DSH 插件的只读凭证。
 * 为什么不复用 x-client-session-id：它登录一次换一次，插件存不住；
 * 单独一把 WEATHER_DSH_TOKEN 只授予「读位置天气」，配合 WEATHER_DSH_USER_ID 绑定到单账号。
 */
function verifyWeatherPluginToken(req: any, res: any): boolean {
  const configured = String(process.env.WEATHER_DSH_TOKEN || "").trim();
  if (!configured || configured.length < 16) {
    res.status(503).json({ error: "天气插件读取凭证未配置（WEATHER_DSH_TOKEN）", code: "WEATHER_TOKEN_UNCONFIGURED" });
    return false;
  }
  const got = String(req.headers["x-lxai-weather-token"] || "").trim();
  const a = Buffer.from(configured);
  const b = Buffer.from(got);
  if (a.length !== b.length || !timingSafeEqual(a, b)) {
    res.status(403).json({ error: "无权限读取位置天气", code: "WEATHER_TOKEN_INVALID" });
    return false;
  }
  return true;
}

function registerWeatherRoutes(app: any): void {
  // 手机 App 上报最新位置（前台定位一次，只存这一条；不存历史）
  app.post("/api/weather/location", async (req: any, res: any) => {
    const userId = String(req.body?.userId || req.headers["x-user-id"] || "").trim();
    if (!(await verifyUserIdentity(req, res, userId, "上报位置"))) return;
    const lat = weatherCoord(req.body?.lat, -90, 90);
    const lon = weatherCoord(req.body?.lon, -180, 180);
    if (lat === null || lon === null) {
      return res.status(400).json({ error: "经纬度无效", code: "INVALID_COORD" });
    }
    const rawAccuracy = Number(req.body?.accuracy);
    const accuracy = Number.isFinite(rawAccuracy) && rawAccuracy >= 0 && rawAccuracy <= 1000000 ? rawAccuracy : null;
    try {
      const prev = readWeatherState(userId);
      const movedFar = !!prev?.location &&
        (Math.abs(prev.location.lat - lat) > 0.01 || Math.abs(prev.location.lon - lon) > 0.01);
      const st: WeatherState = prev || { location: null, place: null, weather: null, aqi: null };
      st.location = { lat, lon, accuracy, updatedAt: Date.now() };
      if (movedFar) {
        // 位置跨了足够远的距离：强制重拉天气 / AQI（TTL 未到也不能拿旧城市的天）。
        weatherFailUntil.delete(userId);
        weatherAqiFailUntil.delete(userId);
      }
      writeWeatherState(userId, st);
      await refreshWeatherState(userId, { forceWeather: movedFar });
      // 若上一次刷新正好在跑（读到的是旧位置并被并发保护丢弃），等它结束后再按新位置补一次。
      const after = readWeatherState(userId);
      const needsNewAreaWeather = movedFar && !!after?.location && (
        !after.weather || Number(after.weather.fetchedAt || 0) < Number(after.location.updatedAt || 0) - 1000
      );
      if (after?.location && (needsNewAreaWeather || !isWeatherFresh(after.weather))) {
        await refreshWeatherState(userId, { forceWeather: true });
      }
      return res.json({ ok: true, snapshot: publicWeatherSnapshot(readWeatherState(userId)) });
    } catch (e: any) {
      console.error("[Weather] 上报位置失败:", e?.message ?? e);
      return res.status(500).json({ error: "保存位置失败", code: "WEATHER_SAVE_FAILED" });
    }
  });

  // DSH 插件只读接口（固定 token，不走登录槽位）
  app.get("/api/weather/dsh/latest", async (req: any, res: any) => {
    if (!verifyWeatherPluginToken(req, res)) return;
    const envUser = String(process.env.WEATHER_DSH_USER_ID || "").trim();
    const userId = envUser || String(req.query?.userId || "").trim();
    if (!userId) return res.status(400).json({ error: "缺少 userId", code: "USER_REQUIRED" });
    try {
      const st = readWeatherState(userId);
      // 立即返回现存快照；过期时顺手在后台触发一次单飞刷新（不卡插件这一轮）。
      if (st?.location && weatherStateNeedsRefresh(st)) {
        void refreshWeatherState(userId).catch(() => {});
      }
      return res.json({ ok: true, snapshot: publicWeatherSnapshot(st), serverTime: Date.now() });
    } catch (e: any) {
      console.error("[Weather] DSH 读取天气失败:", e?.message ?? e);
      return res.status(500).json({ error: "读取位置天气失败", code: "WEATHER_READ_FAILED" });
    }
  });

  // 手机 / 电脑 App 读取同一份最新位置 + 天气快照
  app.get("/api/weather/:userId", async (req: any, res: any) => {
    const userId = String(req.params.userId || "").trim();
    if (!(await verifyUserIdentity(req, res, userId, "读取天气"))) return;
    try {
      const before = readWeatherState(userId);
      if (before?.location && weatherStateNeedsRefresh(before)) {
        await refreshWeatherState(userId);
      }
      return res.json({ ok: true, snapshot: publicWeatherSnapshot(readWeatherState(userId)), serverTime: Date.now() });
    } catch (e: any) {
      console.error("[Weather] 读取天气失败:", e?.message ?? e);
      return res.status(500).json({ error: "读取位置天气失败", code: "WEATHER_READ_FAILED" });
    }
  });
}

function startWeatherBackgroundRefresh(): void {
  const timer = setInterval(() => {
    void refreshAllWeatherSnapshots();
  }, 2 * 60 * 1000);
  // 不要因为这个定时器把测试 / 短命进程挂住
  try { timer.unref?.(); } catch { /* ignore */ }
}

/**
 * #69 文件互传路由（2026-12-29）。
 *
 * 全部接口都走 verifyUserIdentity：userId 只是「声明身份」，真正凭证是
 * x-client-session-id（必须与该账号槽位严格匹配）；SQL 一律带 user_id 过滤，
 * 跨账号拿 id 来查/删/下都只会得到 404。
 *
 * 接口清单（详见 docs/file-transfer-api.md）：
 *   POST   /api/files/transfers/upload/init              初始化上传
 *   PUT    /api/files/transfers/upload/:uploadId/chunk/:index  上传一片（原始二进制流）
 *   GET    /api/files/transfers/upload/:uploadId         查询已收/缺失分片（断点续传）
 *   POST   /api/files/transfers/upload/:uploadId/complete 校验并合并为正式文件
 *   GET    /api/files/transfers                          列表（limit / before 分页）
 *   GET    /api/files/transfers/:id/download             流式下载（Range / 206）
 *   DELETE /api/files/transfers/:id                      删记录 + 物理文件
 *   DELETE /api/files/transfers                          清空本人全部记录 + 物理文件
 *
 * 变更广播：`io.to(user_<id>).emit("file_transfers_updated", { action, transferId?, status?, at })`
 * 会被 startServer 里的包装层镜像到 /ws/app（该账号所有在线设备）；事件不带文件内容/路径。
 */
function registerFileTransferRoutes(app: any, io: any): void {
  const claimedUserIdOf = (req: any): string =>
    String(req.headers["x-user-id"] || req.query?.userId || req.body?.userId || "").trim();

  const notifyTransfersUpdated = (userId: string, payload: any) => {
    try {
      io.to(`user_${userId}`).emit("file_transfers_updated", { ...payload, at: Date.now() });
    } catch (err: any) {
      console.warn("[FileTransfer] 广播失败:", err?.message ?? err);
    }
  };

  // ── 初始化上传 ──────────────────────────────────────────────
  app.post("/api/files/transfers/upload/init", async (req: any, res: any) => {
    const userId = claimedUserIdOf(req);
    if (!(await verifyUserIdentity(req, res, userId, "初始化文件互传上传"))) return;
    const body = req.body || {};
    const fileName = sanitizeTransferFileName(body.fileName);
    if (!fileName) {
      return res.status(400).json({ error: "缺少有效的文件名", code: "INVALID_FILE_NAME" });
    }
    const size = typeof body.size === "number" ? body.size : Number(body.size);
    if (!Number.isSafeInteger(size) || size < 1) {
      return res.status(400).json({ error: "文件大小无效（需为 1 字节以上的整数）", code: "INVALID_SIZE" });
    }
    if (size > FILE_TRANSFER_MAX_BYTES) {
      return res.status(413).json({
        error: `单文件最大 ${FILE_TRANSFER_MAX_BYTES / (1024 * 1024 * 1024)} GB`,
        code: "FILE_TOO_LARGE",
        maxBytes: FILE_TRANSFER_MAX_BYTES,
      });
    }
    let sha256: string | null = null;
    if (body.sha256 != null && String(body.sha256).trim() !== "") {
      const s = String(body.sha256).trim().toLowerCase();
      if (!FILE_TRANSFER_SHA256_RE.test(s)) {
        return res.status(400).json({ error: "sha256 格式不对（应为 64 位 hex）", code: "INVALID_SHA256" });
      }
      sha256 = s;
    }
    const mime = sanitizeTransferMime(body.mime);
    const sourceDevice =
      String(body.sourceDevice ?? "").replace(/[\u0000-\u001f\u007f]/g, "").trim().slice(0, 64) || null;
    try {
      const userDir = fileTransferUserDir(userId, true);
      await fs.mkdir(FILE_TRANSFERS_TMP_DIR, { recursive: true });
      // 磁盘空间粗检：剩余空间连这个文件都放不下就直接拒绝（拿不到容量时放行）
      if (!(await fileTransferHasDiskSpace(userDir, size))) {
        return res.status(507).json({ error: "服务器磁盘空间不足", code: "INSUFFICIENT_STORAGE" });
      }
      // uploadId 与 transferId 用同一个 32 位随机 hex；stored_name 也是随机 hex，
      // 与客户端文件名完全无关（路径穿越在结构上就不可能）。
      const id = randomBytes(16).toString("hex");
      const storedName = randomBytes(16).toString("hex");
      const now = Date.now();
      getDb()
        .prepare(
          `INSERT INTO file_transfers
            (id, user_id, file_name, size, mime, sha256, stored_name, status, created_at, uploaded_at, source_device)
           VALUES (?,?,?,?,?,?,?,?,?,?,?)`,
        )
        .run(id, userId, fileName, size, mime, sha256, storedName, "uploading", now, null, sourceDevice);
      await fs.mkdir(fileTransferTmpDir(id), { recursive: true });
      const totalChunks = fileTransferChunkCount(size);
      console.log(`[FileTransfer] ${userId} 发起上传 ${id} 《${fileName}》 ${size} B（${totalChunks} 片）`);
      notifyTransfersUpdated(userId, { action: "created", transferId: id, status: "uploading" });
      return res.json({
        ok: true,
        uploadId: id,
        transferId: id,
        chunkSize: FILE_TRANSFER_CHUNK_SIZE,
        totalChunks,
        fileName,
        size,
        mime,
        sha256,
        status: "uploading",
        createdAt: now,
      });
    } catch (err: any) {
      console.error("[FileTransfer] 初始化上传失败:", err?.message ?? err);
      return res.status(500).json({ error: "初始化上传失败", code: "INIT_FAILED" });
    }
  });

  // ── 上传分片（PUT 原始二进制流：不经过 express.json、不 base64、不落 multer）──
  app.put("/api/files/transfers/upload/:uploadId/chunk/:index", async (req: any, res: any) => {
    const drainReject = (status: number, payload: any) => {
      try { req.resume(); } catch { /* ignore */ }
      return res.status(status).json(payload);
    };
    const userId = claimedUserIdOf(req);
    if (!(await verifyUserIdentity(req, res, userId, "上传文件互传分片"))) {
      try { req.resume(); } catch { /* ignore */ }
      return;
    }
    const uploadId = String(req.params.uploadId || "").trim();
    const indexRaw = String(req.params.index || "").trim();
    if (!FILE_TRANSFER_ID_RE.test(uploadId) || !/^\d{1,9}$/.test(indexRaw)) {
      return drainReject(400, { error: "上传编号或分片序号无效", code: "BAD_CHUNK_REQUEST" });
    }
    const index = Number(indexRaw);
    const row = fileTransferRowForUser(uploadId, userId);
    if (!row) return drainReject(404, { error: "上传任务不存在", code: "UPLOAD_NOT_FOUND" });
    if (row.status !== "uploading") {
      return drainReject(409, { error: "该上传已完成，不能再传分片", code: "UPLOAD_NOT_ACTIVE" });
    }
    const size = Number(row.size);
    const totalChunks = fileTransferChunkCount(size);
    if (!Number.isSafeInteger(index) || index < 0 || index >= totalChunks) {
      return drainReject(400, {
        error: `分片序号超出范围（0..${totalChunks - 1}）`,
        code: "CHUNK_INDEX_OUT_OF_RANGE",
        totalChunks,
      });
    }
    if (fileTransferCompleting.has(uploadId)) {
      return drainReject(409, { error: "文件正在合并，请稍候", code: "COMPLETE_IN_PROGRESS" });
    }
    const ctype = String(req.headers["content-type"] || "").toLowerCase();
    if (!ctype.startsWith("application/octet-stream")) {
      return drainReject(415, {
        error: "分片请求必须使用 application/octet-stream 原始二进制流",
        code: "BAD_CONTENT_TYPE",
      });
    }
    const expected = fileTransferExpectedChunkBytes(size, index);
    // 单请求上限保护：Content-Length 必须正好等于该片预期大小（最后一片是余数）。
    const clRaw = req.headers["content-length"];
    if (clRaw != null && String(clRaw).trim() !== "") {
      const cl = Number(clRaw);
      if (!Number.isSafeInteger(cl) || cl < 0) {
        return drainReject(400, { error: "Content-Length 无效", code: "BAD_CONTENT_LENGTH" });
      }
      if (cl > expected) {
        return drainReject(413, {
          error: `分片过大：期望 ${expected} 字节`,
          code: "CHUNK_TOO_LARGE",
          expectedBytes: expected,
        });
      }
      if (cl !== expected) {
        return drainReject(400, {
          error: `分片大小不符：期望 ${expected} 字节，收到 Content-Length=${cl}`,
          code: "CHUNK_SIZE_MISMATCH",
          expectedBytes: expected,
        });
      }
    }

    const tmpDir = fileTransferTmpDir(uploadId);
    const partPath = path.join(tmpDir, `${index}.part`);
    // 先写随机临时名、校验字节数后再 rename 覆盖 <index>.part：幂等重传同 index 覆盖，
    // 写一半断掉也不会留下"看起来已收到"的坏分片。
    const writingPath = path.join(tmpDir, `${index}.part.${randomBytes(6).toString("hex")}.tmp`);
    fileTransferActiveChunks.set(uploadId, (fileTransferActiveChunks.get(uploadId) || 0) + 1);
    let ws: any = null;
    try {
      await fs.mkdir(tmpDir, { recursive: true });
      ws = fsSync.createWriteStream(writingPath, { flags: "w" });
      let wsErr: any = null;
      ws.on("error", (e: any) => { wsErr = e; });
      let received = 0;
      let oversize = false;
      // destroyOnReturn:false —— 超长时 break 不炸掉请求流，后面还能把 413 响应发回去
      const iter: any = typeof req.iterator === "function" ? req.iterator({ destroyOnReturn: false }) : req;
      for await (const chunk of iter) {
        const buf = Buffer.isBuffer(chunk) ? chunk : Buffer.from(chunk as any);
        received += buf.length;
        if (received > expected) {
          oversize = true;
          break;
        }
        if (wsErr) throw wsErr;
        if (!ws.write(buf)) {
          await new Promise<void>((resolve, reject) => {
            const onDrain = () => { cleanup(); resolve(); };
            const onErr = (e: any) => { cleanup(); reject(e); };
            const cleanup = () => { ws.off("drain", onDrain); ws.off("error", onErr); };
            ws.once("drain", onDrain);
            ws.once("error", onErr);
          });
        }
      }
      if (oversize) {
        try { ws.destroy(); } catch { /* ignore */ }
        ws = null;
        await fs.unlink(writingPath).catch(() => {});
        try { req.resume(); } catch { /* ignore */ }
        return res.status(413).json({
          error: `分片超过预期大小 ${expected} 字节`,
          code: "CHUNK_TOO_LARGE",
          expectedBytes: expected,
        });
      }
      if (wsErr) throw wsErr;
      if (received !== expected) {
        try { ws.destroy(); } catch { /* ignore */ }
        ws = null;
        await fs.unlink(writingPath).catch(() => {});
        return res.status(400).json({
          error: `分片大小不符：期望 ${expected} 字节，实际收到 ${received} 字节`,
          code: "CHUNK_SIZE_MISMATCH",
          expectedBytes: expected,
          receivedBytes: received,
        });
      }
      await new Promise<void>((resolve, reject) => {
        ws.once("error", reject);
        ws.end(() => resolve());
      });
      ws = null;
      await fs.rename(writingPath, partPath);
      let receivedCount = 0;
      const names = await fs.readdir(tmpDir).catch(() => [] as string[]);
      for (const n of names) if (/^\d+\.part$/.test(n)) receivedCount++;
      return res.json({
        ok: true,
        uploadId,
        index,
        bytesReceived: expected,
        receivedChunks: receivedCount,
        totalChunks,
        complete: receivedCount === totalChunks,
      });
    } catch (err: any) {
      try { if (ws) ws.destroy(); } catch { /* ignore */ }
      await fs.unlink(writingPath).catch(() => {});
      if (req.aborted || req.destroyed) return; // 客户端中途断开：不发响应，重传幂等
      console.error("[FileTransfer] 分片写入失败:", err?.message ?? err);
      if (!res.headersSent) {
        try { req.resume(); } catch { /* ignore */ }
        return res.status(500).json({ error: "分片写入失败", code: "CHUNK_WRITE_FAILED" });
      }
      return;
    } finally {
      const left = (fileTransferActiveChunks.get(uploadId) || 1) - 1;
      if (left <= 0) fileTransferActiveChunks.delete(uploadId);
      else fileTransferActiveChunks.set(uploadId, left);
    }
  });

  // ── 查询上传状态（断点续传：已收分片列表 / 缺失分片列表）──
  app.get("/api/files/transfers/upload/:uploadId", async (req: any, res: any) => {
    const userId = claimedUserIdOf(req);
    if (!(await verifyUserIdentity(req, res, userId, "查询文件互传上传进度"))) return;
    const uploadId = String(req.params.uploadId || "").trim();
    if (!FILE_TRANSFER_ID_RE.test(uploadId)) {
      return res.status(404).json({ error: "上传任务不存在", code: "UPLOAD_NOT_FOUND" });
    }
    const row = fileTransferRowForUser(uploadId, userId);
    if (!row) return res.status(404).json({ error: "上传任务不存在", code: "UPLOAD_NOT_FOUND" });
    try {
      const size = Number(row.size);
      const totalChunks = fileTransferChunkCount(size);
      const base = {
        ok: true,
        uploadId,
        transferId: row.id,
        fileName: row.file_name,
        size,
        mime: row.mime,
        sha256: row.sha256 || null,
        status: row.status,
        chunkSize: FILE_TRANSFER_CHUNK_SIZE,
        totalChunks,
        createdAt: Number(row.created_at),
        uploadedAt: row.uploaded_at == null ? null : Number(row.uploaded_at),
      };
      if (row.status !== "uploading") {
        return res.json({ ...base, receivedChunks: [], missingChunks: [], corruptChunks: [], receivedBytes: size });
      }
      const st = await fileTransferReceivedChunks(row);
      return res.json({
        ...base,
        receivedChunks: st.received,
        missingChunks: st.missing,
        corruptChunks: st.corrupt,
        receivedBytes: st.receivedBytes,
      });
    } catch (err: any) {
      console.error("[FileTransfer] 查询上传进度失败:", err?.message ?? err);
      return res.status(500).json({ error: "查询上传进度失败", code: "STATUS_FAILED" });
    }
  });

  // ── 完成上传：校验分片齐全 → 流式合并 → 校验大小/sha256 → 原子 rename → ready ──
  app.post("/api/files/transfers/upload/:uploadId/complete", async (req: any, res: any) => {
    const userId = claimedUserIdOf(req);
    if (!(await verifyUserIdentity(req, res, userId, "完成文件互传上传"))) return;
    const uploadId = String(req.params.uploadId || "").trim();
    if (!FILE_TRANSFER_ID_RE.test(uploadId)) {
      return res.status(404).json({ error: "上传任务不存在", code: "UPLOAD_NOT_FOUND" });
    }
    const row = fileTransferRowForUser(uploadId, userId);
    if (!row) return res.status(404).json({ error: "上传任务不存在", code: "UPLOAD_NOT_FOUND" });
    const size = Number(row.size);
    const storedName = String(row.stored_name || "");
    if (!FILE_TRANSFER_ID_RE.test(storedName)) {
      return res.status(500).json({ error: "记录异常", code: "BAD_RECORD" });
    }
    let finalPath: string;
    try {
      finalPath = fileTransferStoredPath(userId, storedName, true);
    } catch {
      return res.status(500).json({ error: "记录异常", code: "BAD_RECORD" });
    }
    if (row.status === "ready") {
      // 幂等：响应丢了客户端重发 complete 时直接回当前状态（文件真在才算成功）
      try {
        const st = await fs.stat(finalPath);
        if (st.isFile() && st.size === size) {
          return res.json({ ok: true, alreadyReady: true, transfer: publicFileTransfer(row) });
        }
      } catch { /* 文件不在了，走下面 410 */ }
      return res.status(410).json({ error: "文件已不存在", code: "FILE_GONE" });
    }
    if (fileTransferCompleting.has(uploadId)) {
      return res.status(409).json({ error: "文件正在合并，请稍候", code: "COMPLETE_IN_PROGRESS" });
    }
    if ((fileTransferActiveChunks.get(uploadId) || 0) > 0) {
      return res.status(409).json({ error: "还有分片正在上传，请稍候再完成", code: "UPLOAD_IN_PROGRESS" });
    }
    fileTransferCompleting.add(uploadId);
    try {
      const st = await fileTransferReceivedChunks(row);
      if (st.missing.length > 0) {
        return res.status(409).json({
          error: `分片不完整，还缺 ${st.missing.length} 片`,
          code: "INCOMPLETE_UPLOAD",
          missingChunks: st.missing,
          corruptChunks: st.corrupt,
          totalChunks: fileTransferChunkCount(size),
        });
      }
      // 合并需要额外一份与文件等大的临时空间（分片本身还占着）
      if (!(await fileTransferHasDiskSpace(fileTransferUserDir(userId, true), size + 64 * 1024 * 1024))) {
        return res.status(507).json({ error: "服务器磁盘空间不足", code: "INSUFFICIENT_STORAGE" });
      }
      const assembling = `${finalPath}.assembling`;
      try {
        const merged = await assembleFileTransfer(row, assembling);
        const expectedSha = row.sha256 ? String(row.sha256).toLowerCase() : null;
        if (expectedSha && merged.sha256 !== expectedSha) {
          // 合并产物删掉；分片保留，客户端重传损坏分片后可再次 complete
          await fs.unlink(assembling).catch(() => {});
          return res.status(422).json({
            error: "sha256 校验失败，文件内容不一致",
            code: "SHA256_MISMATCH",
            expectedSha256: expectedSha,
            actualSha256: merged.sha256,
          });
        }
        await fs.rename(assembling, finalPath);
        const uploadedAt = Date.now();
        getDb()
          .prepare(
            "UPDATE file_transfers SET status = 'ready', uploaded_at = ?, sha256 = ? WHERE id = ? AND user_id = ? AND status = 'uploading'",
          )
          .run(uploadedAt, merged.sha256, uploadId, userId);
        // 临时分片目录清掉（失败不影响结果，孤儿扫描会兜底）
        await fs.rm(fileTransferTmpDir(uploadId), { recursive: true, force: true }).catch(() => {});
        const updated = fileTransferRowForUser(uploadId, userId);
        console.log(
          `[FileTransfer] ${userId} 完成上传 ${uploadId} 《${row.file_name}》 ${size} B sha256=${merged.sha256.slice(0, 12)}…`,
        );
        notifyTransfersUpdated(userId, { action: "completed", transferId: uploadId, status: "ready" });
        return res.json({
          ok: true,
          transfer: publicFileTransfer(
            updated || { ...row, status: "ready", uploaded_at: uploadedAt, sha256: merged.sha256 },
          ),
        });
      } catch (err: any) {
        await fs.unlink(assembling).catch(() => {});
        if (err?.code === "SIZE_MISMATCH") {
          return res.status(400).json({ error: "合并后总大小与记录不一致", code: "SIZE_MISMATCH" });
        }
        throw err;
      }
    } catch (err: any) {
      console.error("[FileTransfer] 完成上传失败:", err?.message ?? err);
      return res.status(500).json({ error: "完成上传失败", code: "COMPLETE_FAILED" });
    } finally {
      fileTransferCompleting.delete(uploadId);
    }
  });

  // ── 列表（按 created_at DESC, id DESC；limit 默认 50 最大 200；before 传上一页 nextBefore）──
  app.get("/api/files/transfers", async (req: any, res: any) => {
    const userId = claimedUserIdOf(req);
    if (!(await verifyUserIdentity(req, res, userId, "读取文件互传列表"))) return;
    const limitRaw = Number(req.query?.limit);
    const limit = Number.isFinite(limitRaw) ? Math.min(Math.max(Math.trunc(limitRaw), 1), 200) : 50;
    const beforeRaw = String(req.query?.before ?? "").trim();
    let beforeCreated: number | null = null;
    let beforeId: string | null = null;
    if (beforeRaw) {
      const m = /^(\d{1,16})_([0-9a-f]{32})$/.exec(beforeRaw);
      if (!m) return res.status(400).json({ error: "before 游标格式无效", code: "BAD_CURSOR" });
      beforeCreated = Number(m[1]);
      beforeId = m[2];
    }
    try {
      const db = getDb();
      const rows = beforeRaw
        ? (db
            .prepare(
              `SELECT * FROM file_transfers
               WHERE user_id = ? AND (created_at < ? OR (created_at = ? AND id < ?))
               ORDER BY created_at DESC, id DESC LIMIT ?`,
            )
            .all(userId, beforeCreated, beforeCreated, beforeId, limit + 1) as any[])
        : (db
            .prepare(
              `SELECT * FROM file_transfers WHERE user_id = ?
               ORDER BY created_at DESC, id DESC LIMIT ?`,
            )
            .all(userId, limit + 1) as any[]);
      const hasMore = rows.length > limit;
      const page = rows.slice(0, limit);
      const last = page[page.length - 1];
      return res.json({
        ok: true,
        transfers: page.map(publicFileTransfer),
        hasMore,
        nextBefore: hasMore && last ? `${Number(last.created_at)}_${last.id}` : null,
        retentionDays: Number.isFinite(FILE_TRANSFER_RETENTION_DAYS) ? FILE_TRANSFER_RETENTION_DAYS : 90,
        maxFileSize: FILE_TRANSFER_MAX_BYTES,
        chunkSize: FILE_TRANSFER_CHUNK_SIZE,
      });
    } catch (err: any) {
      console.error("[FileTransfer] 列表读取失败:", err?.message ?? err);
      return res.status(500).json({ error: "读取文件互传列表失败", code: "LIST_FAILED" });
    }
  });

  // ── 流式下载（Range 断点续传；上传中的记录不能下载）──
  app.get("/api/files/transfers/:id/download", async (req: any, res: any) => {
    const userId = claimedUserIdOf(req);
    if (!(await verifyUserIdentity(req, res, userId, "下载文件互传文件"))) return;
    const id = String(req.params.id || "").trim();
    const row = fileTransferRowForUser(id, userId);
    if (!row) return res.status(404).json({ error: "文件不存在", code: "NOT_FOUND" });
    if (row.status !== "ready") {
      return res.status(409).json({ error: "文件尚未上传完成", code: "NOT_READY" });
    }
    let full: string;
    try {
      full = fileTransferStoredPath(userId, String(row.stored_name || ""), false);
    } catch {
      return res.status(500).json({ error: "文件记录异常", code: "BAD_RECORD" });
    }
    let stat: any;
    try {
      stat = await fs.stat(full);
    } catch {
      return res.status(410).json({ error: "文件已不存在", code: "FILE_GONE" });
    }
    if (!stat.isFile()) return res.status(410).json({ error: "文件已不存在", code: "FILE_GONE" });

    const total = Number(stat.size);
    const etag = `"ft-${row.id}-${total}"`;
    res.setHeader("Content-Type", row.mime || "application/octet-stream");
    res.setHeader("Accept-Ranges", "bytes");
    res.setHeader("ETag", etag);
    res.setHeader("Cache-Control", "private, no-store");
    res.setHeader("Content-Disposition", contentDispositionFor(String(row.file_name || "download")));
    const inm = String(req.headers["if-none-match"] || "");
    if (inm && inm === etag) return res.status(304).end();

    const range = String(req.headers.range || "");
    if (!range) {
      res.setHeader("Content-Length", String(total));
      if (req.method === "HEAD") return res.status(200).end();
      const stream = fsSync.createReadStream(full);
      stream.on("error", () => { try { res.destroy(); } catch { /* ignore */ } });
      return stream.pipe(res);
    }

    // `bytes=start-end` / `bytes=start-` / `bytes=-suffix`（单段 Range；多段不支持 → 416）
    const m = /^bytes=(\d*)-(\d*)$/.exec(range.trim());
    if (!m || (m[1] === "" && m[2] === "")) {
      res.setHeader("Content-Range", `bytes */${total}`);
      return res.status(416).end();
    }
    let start: number;
    let end: number;
    if (m[1] === "") {
      const suffix = Number(m[2]);
      if (!Number.isFinite(suffix) || suffix <= 0) {
        res.setHeader("Content-Range", `bytes */${total}`);
        return res.status(416).end();
      }
      start = Math.max(0, total - suffix);
      end = total - 1;
    } else {
      start = Number(m[1]);
      end = m[2] === "" ? total - 1 : Math.min(Number(m[2]), total - 1);
    }
    if (!Number.isFinite(start) || !Number.isFinite(end) || start > end || start >= total) {
      res.setHeader("Content-Range", `bytes */${total}`);
      return res.status(416).end();
    }
    res.status(206);
    res.setHeader("Content-Range", `bytes ${start}-${end}/${total}`);
    res.setHeader("Content-Length", String(end - start + 1));
    if (req.method === "HEAD") return res.end();
    const stream = fsSync.createReadStream(full, { start, end });
    stream.on("error", () => { try { res.destroy(); } catch { /* ignore */ } });
    return stream.pipe(res);
  });

  // ── 清空本人全部记录（先删物理文件、再删库行；单条失败保留该行并如实报错）──
  app.delete("/api/files/transfers", async (req: any, res: any) => {
    const userId = claimedUserIdOf(req);
    if (!(await verifyUserIdentity(req, res, userId, "清空文件互传"))) return;
    try {
      const db = getDb();
      const rows = db.prepare("SELECT * FROM file_transfers WHERE user_id = ?").all(userId) as any[];
      let deleted = 0;
      let failed = 0;
      for (const row of rows) {
        try {
          await removeFileTransferData(row);
          db.prepare("DELETE FROM file_transfers WHERE id = ? AND user_id = ?").run(row.id, userId);
          deleted++;
        } catch (err: any) {
          failed++;
          console.warn(`[FileTransfer] 清空时删除 ${row.id} 失败（保留记录待重试）:`, err?.message ?? err);
        }
      }
      if (deleted > 0) notifyTransfersUpdated(userId, { action: "cleared", deleted });
      if (failed > 0) {
        return res.status(500).json({
          error: "部分记录删除失败，请稍后重试",
          code: "PARTIAL_DELETE",
          deleted,
          failed,
        });
      }
      return res.json({ ok: true, deleted });
    } catch (err: any) {
      console.error("[FileTransfer] 清空失败:", err?.message ?? err);
      return res.status(500).json({ error: "清空文件互传失败", code: "CLEAR_FAILED" });
    }
  });

  // ── 删除单条记录（先删物理文件/临时分片，再删库行；不存在或不属于本人 404）──
  app.delete("/api/files/transfers/:id", async (req: any, res: any) => {
    const userId = claimedUserIdOf(req);
    if (!(await verifyUserIdentity(req, res, userId, "删除文件互传记录"))) return;
    const id = String(req.params.id || "").trim();
    const row = fileTransferRowForUser(id, userId);
    if (!row) return res.status(404).json({ error: "文件不存在", code: "NOT_FOUND" });
    try {
      await removeFileTransferData(row);
      getDb().prepare("DELETE FROM file_transfers WHERE id = ? AND user_id = ?").run(id, userId);
      notifyTransfersUpdated(userId, { action: "deleted", transferId: id });
      return res.json({ ok: true, deleted: id });
    } catch (err: any) {
      console.error("[FileTransfer] 删除失败:", err?.message ?? err);
      return res.status(500).json({ error: "删除失败，请稍后重试", code: "DELETE_FAILED" });
    }
  });
}

// ============================================================================
// E2E 端到端签名（App ↔ 桥接）—— 中继只做转发/排队，不持有任何签名私钥。
// 完整协议见 docs/security-e2e.md。中继的职责：
//   1) 结构校验 App 的 e2e 信封（缺失 → 426 CLIENT_TOO_OLD 强制升级；验签在桥接端）。
//   2) 把 App 的 e2e 信封原样挂到发往桥接的命令上（不改信封内容）。
//   3) 把桥接签名的结果/事件原样带给 App（bridgeMsg / e2e 字段），供 App 用桥接公钥验签。
//   4) 拒绝没有签名信封的旧版桥接消息（426 BRIDGE_TOO_OLD）。
// ============================================================================
const E2E_PROTO_VERSION = 1;
const E2E_BKID_RE = /^[0-9a-f]{16}$/;
const E2E_DEVICE_ID_RE = /^[A-Za-z0-9_.:-]{8,64}$/;
const E2E_B64URL_RE = /^[A-Za-z0-9_-]+$/;

function e2eB64UrlHasByteLen(value: any, bytes: number): boolean {
  if (typeof value !== "string" || !E2E_B64URL_RE.test(value)) return false;
  return value.length === Math.ceil((bytes * 4) / 3);
}

/** App→桥接 指令信封结构校验（不验签；验签由桥接用设备公钥完成）。返回错误码或 null。 */
function e2eValidateCommandEnvelope(env: any): string | null {
  if (!env || typeof env !== "object" || Array.isArray(env)) return "E2E_REQUIRED";
  if (env.v !== E2E_PROTO_VERSION) return "E2E_VERSION";
  if (!E2E_BKID_RE.test(String(env.bkid || ""))) return "E2E_BAD_BKID";
  if (!E2E_DEVICE_ID_RE.test(String(env.deviceId || ""))) return "E2E_BAD_DEVICE";
  if (!Number.isSafeInteger(env.seq) || env.seq < 1) return "E2E_BAD_SEQ";
  if (!Number.isSafeInteger(env.ts) || env.ts <= 0) return "E2E_BAD_TS";
  const cmd = env.cmd;
  if (!cmd || typeof cmd !== "object" || Array.isArray(cmd)) return "E2E_BAD_CMD";
  if (typeof cmd.type !== "string" || !cmd.type) return "E2E_BAD_CMD";
  if (typeof cmd.cmdId !== "string" || cmd.cmdId.length < 8 || cmd.cmdId.length > 64) return "E2E_BAD_CMD_ID";
  if (!e2eB64UrlHasByteLen(env.sig, 64)) return "E2E_BAD_SIG";
  return null;
}

/** 桥接→App 结果/事件信封结构校验（不验签；验签由 App 用桥接公钥完成）。返回错误码或 null。 */
function e2eValidateResultEnvelope(env: any): string | null {
  if (!env || typeof env !== "object" || Array.isArray(env)) return "E2E_REQUIRED";
  if (env.v !== E2E_PROTO_VERSION) return "E2E_VERSION";
  if (!E2E_BKID_RE.test(String(env.bkid || ""))) return "E2E_BAD_BKID";
  if (!Number.isSafeInteger(env.seq) || env.seq < 1) return "E2E_BAD_SEQ";
  if (!Number.isSafeInteger(env.ts) || env.ts <= 0) return "E2E_BAD_TS";
  if (!e2eB64UrlHasByteLen(env.sig, 64)) return "E2E_BAD_SIG";
  return null;
}

/** 配对注册对象结构校验（proof 由桥接用本地 pairSecret 验，中继看不到 pairSecret）。 */
function e2eValidatePairInfo(pair: any): string | null {
  if (!pair || typeof pair !== "object" || Array.isArray(pair)) return "E2E_PAIR_REQUIRED";
  if (pair.v !== E2E_PROTO_VERSION) return "E2E_PAIR_VERSION";
  if (!E2E_BKID_RE.test(String(pair.bkid || ""))) return "E2E_PAIR_BAD_BKID";
  if (typeof pair.pairId !== "string" || !/^[A-Za-z0-9_-]{8,64}$/.test(pair.pairId)) return "E2E_PAIR_BAD_ID";
  if (!E2E_DEVICE_ID_RE.test(String(pair.deviceId || ""))) return "E2E_PAIR_BAD_DEVICE";
  if (typeof pair.deviceName !== "string" || !pair.deviceName.trim() || pair.deviceName.length > 64) return "E2E_PAIR_BAD_NAME";
  if (!e2eB64UrlHasByteLen(pair.devicePubKey, 32)) return "E2E_PAIR_BAD_PUBKEY";
  if (!e2eB64UrlHasByteLen(pair.proof, 32)) return "E2E_PAIR_BAD_PROOF";
  return null;
}

/** 只保留配对对象里协议规定的字段（中继不解析 proof，也永远收不到 pairSecret）。 */
function e2eSanitizePairInfo(pair: any): any {
  return {
    v: pair.v,
    pairId: String(pair.pairId),
    bkid: String(pair.bkid),
    deviceId: String(pair.deviceId),
    deviceName: String(pair.deviceName).trim().slice(0, 64),
    devicePubKey: String(pair.devicePubKey),
    proof: String(pair.proof),
    ...(typeof pair.ts === "number" && Number.isFinite(pair.ts) ? { ts: pair.ts } : {}),
  };
}

/** 把 App 的命令信封原样挂到发往桥接的命令载荷上（中继只转发，不修改信封）。 */
function e2eAttachCommand(payload: any, env: any): any {
  if (env && typeof env === "object") payload.e2e = env;
  return payload;
}

/** 桥接结果是否带合法结构的签名信封；旧桥接返回 BRIDGE_TOO_OLD。 */
function e2eBridgeError(result: any): string | null {
  // 中继自己合成的超时占位（没有 type）不算桥接消息，由调用方按普通失败处理
  if (!result || typeof result !== "object" || typeof result.type !== "string" || !result.type) return null;
  const err = e2eValidateResultEnvelope(result?.e2e);
  if (!err) return null;
  return err === "E2E_REQUIRED" ? "BRIDGE_TOO_OLD" : "BRIDGE_E2E_INVALID";
}

/** 从桥接 HTTP 事件 body 里重建「逻辑消息」：去掉 token，保留 type + 业务字段 + e2e。 */
function e2eBridgeEventOf(body: any, typeFallback?: string): any {
  const msg: any = {};
  if (body && typeof body === "object") {
    for (const k of Object.keys(body)) {
      if (k === "token" || k === "e2e") continue;
      msg[k] = body[k];
    }
  }
  if (!msg.type && typeFallback) msg.type = typeFallback;
  msg.e2e = body?.e2e;
  return msg;
}

async function startServer() {
  await ensureDirs();
  // 清掉历史上 rename 失败留下的 .tmp 残骸（不影响数据，只是脏文件）
  await sweepStaleTempFiles();

  const app = express();
  /**
   * ── CORS 收紧 + 安全响应头（2026-10-06 渗透测试 P3/P4）──────────────
   *
   * 原先是一句 `app.use(cors())`：**允许任意来源**，而且 `Allow-Headers` 是
   * **动态反射**的 —— 预检时你请求什么头它就回显什么（实测
   * `x-client-session-id`、`x-user-id`、`authorization` 都能过）。
   *
   * 为什么仍然要改（当前它**不能**被直接利用）：`credentials` 没开、身份靠自定义头
   * 而不是 cookie，所以恶意网站拿不到凭证值。但这是个**放大器** —— 一旦凭证经任何
   * 途径泄漏，"任意网站可读走全部数据"就成立了。
   *
   * 白名单怎么定的：
   *   · **同源放行**：官网前端与中继本来就是同一个服务
   *     （`src/config.ts` 的 `getApiBaseUrl()` 优先取 `window.location.origin`，
   *     而中继自己下发 `dist/`），所以这条覆盖了绝大多数真实流量；
   *   · **`SERVER_BASE_URL` 的主机**放行：官网静态产物单独部署时走这条；
   *   · **localhost / 127.0.0.1 放行**：本机 `npm run dev`（Vite 5173 调中继 3000）
   *     要用；不这么做开发环境会直接白屏，而"为了安全把开发打死"最后一定会被回滚；
   *   · **额外域名**用环境变量 `ALLOWED_ORIGINS`（逗号分隔）加，不用改代码。
   *
   * 无 Origin 头的请求（原生 App、桥接脚本、curl、服务端之间）一律放行 ——
   * CORS 是**浏览器**的约束，这些调用方根本不受它管，拦它们只会自伤。
   *
   * `credentials` 保持关闭：我们的身份凭证走自定义头，不需要 cookie 跨域，
   * 开着反而会把"浏览器自动附带 cookie"这条风险引进来。
   */
  const corsAllowedExtra = (process.env.ALLOWED_ORIGINS || "")
    .split(",")
    .map((s) => s.trim())
    .filter(Boolean);
  let serverBaseOrigin = "";
  try {
    serverBaseOrigin = new URL(SERVER_BASE_URL).origin;
  } catch {
    /* SERVER_BASE_URL 配错了就不参与白名单 */
  }
  const isCorsOriginAllowed = (origin: string): boolean => {
    if (!origin) return true;
    let host = "";
    try {
      host = new URL(origin).hostname.replace(/^\[|\]$/g, "").toLowerCase();
    } catch {
      return false;
    }
    // 同源（官网就是本服务下发的）
    if (serverBaseOrigin && origin === serverBaseOrigin) return true;
    // 本机开发
    if (host === "localhost" || host === "127.0.0.1" || host === "::1") return true;
    // 配置的对外主机（含其子域，例如 www.）
    if (serverBaseOrigin) {
      try {
        // 归一到裸域再比较：SERVER_BASE_URL 通常写成 `https://www.example.com`，
        // 若不剥掉 `www.` 就只放行 `*.www.example.com`，**裸域反而被拦** ——
        // 用户从 `https://example.com` 打开官网时接口全部失败（实测踩过）。
        const baseHost = new URL(serverBaseOrigin).hostname.toLowerCase().replace(/^www\./, "");
        if (host === baseHost || host.endsWith(`.${baseHost}`)) return true;
      } catch {
        /* ignore */
      }
    }
    return corsAllowedExtra.includes(origin);
  };

  app.use(
    cors({
      origin: (origin: any, cb: any) => cb(null, isCorsOriginAllowed(String(origin || ""))),
      // 显式列出允许的头，不再反射请求方的任意头
      allowedHeaders: [
        "Content-Type",
        "Authorization",
        "x-user-id",
        "x-device-type",
        "x-client-session-id",
      ],
      methods: ["GET", "POST", "PUT", "PATCH", "DELETE", "OPTIONS"],
      // 允许浏览器端读取的**响应**头。
      //
      // X-Msg-Total 是 `/api/messages` 下发的"当前总条数"，客户端靠它发现
      // "seq 回退过"（删消息会让 seq = 下标+1 缩短）并重置游标。
      // Flutter 原生客户端拿响应头不受 CORS 约束，但 Web 端读不到 —— 不声明的话
      // 这段逻辑在浏览器里就是静默失效（值恒为 null，看起来像"没回退"）。
      exposedHeaders: ["X-Msg-Total"],
      credentials: false,
      maxAge: 600,
    }) as any,
  );

  // 零成本的两个安全头（HSTS 交给 Cloudflare —— 中继本身跑 HTTP，由 CF 终止 TLS）
  app.use((_req: any, res: any, next: any) => {
    res.setHeader("X-Content-Type-Options", "nosniff");
    res.setHeader("X-Frame-Options", "DENY");
    next();
  });
  const httpServer = createServer(app);
  const io = new Server(httpServer, {
    // 与上面的 HTTP CORS 用**同一个白名单**：socket.io 原先也是 `origin: "*"`，
    // 等于任意网站都能对推送通道发起跨域连接（虽然没凭证连上也会被踢，
    // 但没必要把连接机会也给出去）。
    cors: { origin: (origin: any, cb: any) => cb(null, isCorsOriginAllowed(String(origin || ""))) } as any,
    maxHttpBufferSize: 1e8,
  });

  app.use(express.json({ limit: "100mb" }));
  app.use(express.urlencoded({ limit: "100mb", extended: true }));
  app.use("/uploads", express.static(UPLOADS_DIR));

  // User Auth API
  /**
   * 发送邮箱验证码（官网注册第一步）。
   *
   * 顺序很重要：**先人机验证 → 再查邮箱是否已注册 → 最后才受配额限制**。
   * 反过来的话，攻击者可以用"发码接口返回什么"来批量探测哪些邮箱已注册。
   */
  app.post("/api/register/send-code", async (req, res) => {
    const ip = clientIpOf(req);
    const email = normalizeEmail(req.body?.email);
    const turnstileToken = String(req.body?.turnstileToken ?? "");

    if (!isValidEmail(email)) {
      return res.status(400).json({ error: "邮箱格式不正确" });
    }
    if (!MAIL_READY) {
      console.error("[Register] 未配置 SMTP（SMTP_HOST/SMTP_USER/SMTP_PASS），无法发送验证码");
      return res.status(503).json({ error: "服务端尚未配置邮件发送，暂时无法注册" });
    }

    // 1) 人机验证（挡脚本）
    const ts = await verifyTurnstile(turnstileToken, ip);
    if (!ts.ok) {
      return res.status(403).json({ error: ts.reason || "人机验证未通过" });
    }

    // 2) 一邮一号
    const users = await readStore(USERS_FILE, []);
    if (users.some((u: any) => normalizeEmail(u.email) === email)) {
      return res.status(409).json({ error: "该邮箱已注册，请直接登录" });
    }

    // 3) 60 秒冷却（用户要的那个"发送后倒计时"）
    const prev = emailCodes.get(email);
    if (prev && Date.now() - prev.sentAt < CODE_RESEND_COOLDOWN_MS) {
      const wait = Math.ceil((CODE_RESEND_COOLDOWN_MS - (Date.now() - prev.sentAt)) / 1000);
      return res.status(429).json({ error: `请等待 ${wait} 秒后再试`, retryAfterSec: wait });
    }

    // 4) 配额：同邮箱 / 同 IP 小时 / 同 IP 日
    //    用 peek **只查不记账** —— 记账要等邮件真的发出去了才算（见 rateLimitPeek 的说明）
    const emailQuota = rateLimitPeek(`code:email:${email}`, 10 * 60 * 1000, CODE_PER_EMAIL_10MIN);
    if (!emailQuota.ok) {
      return res.status(429).json({ error: "该邮箱发送过于频繁，请稍后再试", retryAfterSec: emailQuota.retryAfterSec });
    }
    const ipHour = rateLimitPeek(`code:ip:h:${ip}`, 60 * 60 * 1000, CODE_PER_IP_HOUR);
    if (!ipHour.ok) {
      return res.status(429).json({ error: "发送过于频繁，请稍后再试", retryAfterSec: ipHour.retryAfterSec });
    }
    const ipDay = rateLimitPeek(`code:ip:d:${ip}`, 24 * 60 * 60 * 1000, CODE_PER_IP_DAY);
    if (!ipDay.ok) {
      return res.status(429).json({ error: "今日发送次数已达上限", retryAfterSec: ipDay.retryAfterSec });
    }

    // 5) 生成并发送（用 crypto.randomInt，不用 Math.random —— 后者可预测）
    const code = String(randomInt(100000, 1000000));
    emailCodes.set(email, {
      code,
      expiresAt: Date.now() + CODE_TTL_MS,
      attempts: 0,
      sentAt: Date.now(),
    });
    try {
      await sendVerificationMail(email, code);
    } catch (e: any) {
      emailCodes.delete(email); // 发失败就作废，否则用户要白等 60 秒
      console.error("[Register] 验证码邮件发送失败:", e?.message || e);
      return res.status(500).json({ error: "验证码邮件发送失败，请稍后重试" });
    }

    // 邮件确实发出去了，这时才把三个配额记上账
    rateLimitHit(`code:email:${email}`, 10 * 60 * 1000, CODE_PER_EMAIL_10MIN);
    rateLimitHit(`code:ip:h:${ip}`, 60 * 60 * 1000, CODE_PER_IP_HOUR);
    rateLimitHit(`code:ip:d:${ip}`, 24 * 60 * 60 * 1000, CODE_PER_IP_DAY);

    console.log(`[Register] 已向 ${email} 发送验证码（ip=${ip}）`);
    res.json({
      ok: true,
      expiresInSec: Math.round(CODE_TTL_MS / 1000),
      cooldownSec: Math.round(CODE_RESEND_COOLDOWN_MS / 1000),
    });
  });

  /**
   * 注册（官网注册第二步）。
   *
   * 与旧版的区别：必须带 `email` + `code`，服务端强校验验证码与"一邮一号"。
   * 旧的 `{username, password}` 调用（App 内注册）会在这里被拒 —— 这是**有意为之**：
   * 注册统一收敛到官网，App 侧改为引导用户跳转。
   */
  app.post("/api/register", async (req, res) => {
    const ip = clientIpOf(req);
    const username = String(req.body?.username ?? "").trim();
    const password = String(req.body?.password ?? "");
    const email = normalizeEmail(req.body?.email);
    const code = String(req.body?.code ?? "").trim();

    console.log(`[Register] 注册请求: username=${username} email=${email} ip=${ip}`);

    // ── 入参校验 ──────────────────────────────────────────────
    if (!username || !password) {
      return res.status(400).json({ error: "缺少账号或密码" });
    }
    if (username.length < 3 || username.length > 32) {
      return res.status(400).json({ error: "账号长度需在 3~32 个字符之间" });
    }
    if (!/^[A-Za-z0-9_.@\u4e00-\u9fa5-]+$/.test(username)) {
      return res.status(400).json({ error: "账号只能包含中英文、数字、下划线、点、@ 与短横线" });
    }
    if (password.length < 8 || password.length > 72) {
      // 72 是 bcrypt 的输入上限（MAX_PASSWORD_BYTES），超出部分会被静默截断
      return res.status(400).json({ error: "密码长度需在 8~72 位之间" });
    }
    if (!isValidEmail(email)) {
      return res.status(400).json({ error: "邮箱格式不正确" });
    }

    // ── 验证码校验（含尝试次数上限：6 位数字不限次数是能暴破的）──
    const entry = emailCodes.get(email);
    if (!entry) {
      return res.status(400).json({ error: "请先获取邮箱验证码" });
    }
    if (Date.now() > entry.expiresAt) {
      emailCodes.delete(email);
      return res.status(400).json({ error: "验证码已过期，请重新获取" });
    }
    if (entry.attempts >= CODE_MAX_ATTEMPTS) {
      emailCodes.delete(email);
      return res.status(429).json({ error: "验证码错误次数过多，请重新获取" });
    }
    if (entry.code !== code) {
      entry.attempts += 1;
      const left = CODE_MAX_ATTEMPTS - entry.attempts;
      console.warn(`[Register] 验证码不匹配 email=${email} 已错 ${entry.attempts} 次`);
      return res.status(400).json({
        error: left > 0 ? `验证码不正确，还可尝试 ${left} 次` : "验证码错误次数过多，请重新获取",
      });
    }

    // ── 同 IP 日注册配额（挡"一个 IP 批量开号"）──────────────
    // ⚠️ 这里只**查**，真正的记账在下面「写进 users.json 成功之后」。
    //    早期版本直接用 rateLimitHit 做检查，导致"用户名已被占用"这种**失败**尝试
    //    也扣掉当天名额 —— 用户第一次撞名字冲突、第二次就被告知今日已上限（实测 bug）。
    const regQuota = rateLimitPeek(`reg:ip:${ip}`, 24 * 60 * 60 * 1000, REGISTER_PER_IP_DAY);
    if (!regQuota.ok) {
      console.warn(`[Register] 该 IP 今日注册额度已用尽（${regQuota.used}/${REGISTER_PER_IP_DAY}），ip=${ip}`);
      return res.status(429).json({
        error: `今日注册次数已达上限（${REGISTER_PER_IP_DAY} 个），请明天再试`,
        retryAfterSec: regQuota.retryAfterSec,
      });
    }

    try {
      let registeredUser: any = null;
      let errorMsg = "";

      // 先把口令哈希算好再进锁，避免在文件锁内做 250ms 的 CPU 计算（沿用原有设计）
      const passwordHash = await hashPassword(password);

      await withFileLock(USERS_FILE, async () => {
        const users = await readStore(USERS_FILE, []);
        if (users.find((u: any) => u.username === username)) {
          errorMsg = "该账号名已被占用";
          return;
        }
        // 一邮一号：在锁内再查一次，避免并发注册绕过（发码时的检查只是"早失败"）
        if (users.find((u: any) => normalizeEmail(u.email) === email)) {
          errorMsg = "该邮箱已注册，请直接登录";
          return;
        }
        // 只存哈希，不存明文
        const newUser = {
          id: Date.now().toString(),
          username,
          email,
          passwordHash,
          createdAt: new Date().toISOString(),
        };
        users.push(newUser);
        await writeStore(USERS_FILE, users);
        registeredUser = newUser;
      });

      if (errorMsg) {
        console.log(`[Register] 注册被拒: ${errorMsg} (${username})`);
        return res.status(409).json({ error: errorMsg });
      }

      emailCodes.delete(email); // 用完即焚，防止同一个码重复使用
      // 到这里才是"真的建号成功"—— 这时才扣当天的注册名额
      rateLimitHit(`reg:ip:${ip}`, 24 * 60 * 60 * 1000, REGISTER_PER_IP_DAY);
      console.log(`[Register] 注册成功: ${username} <${email}> (ip=${ip})`);
      res.json({
        user: { id: registeredUser.id, username: registeredUser.username, email: registeredUser.email },
      });
    } catch (e) {
      console.error(`Registration error for ${username}:`, e);
      res.status(500).json({ error: "注册失败，请稍后重试" });
    }
  });

  /**
   * 注销账号 · 第一步：把验证码发到**账号绑定的邮箱**。
   *
   * ⚠️ 这里最关键的一点：验证码发给**服务端从 users.json 里查出来的邮箱**，
   *    而不是用户在表单里当场填的邮箱。否则任何人只要知道别人的账号名，
   *    就能把验证码发到自己邮箱、进而把别人的账号注销掉。
   *
   * 这也是"注销放在官网"的技术原因：官网没有登录态（我们刻意没做，避免牵动
   * 「1 手机 + 1 电脑」的槽位互斥），所以证明身份只能靠邮箱验证码 —— 正好与需求吻合。
   */
  app.post("/api/account/delete-code", async (req, res) => {
    const ip = clientIpOf(req);
    const username = String(req.body?.username ?? "").trim();
    const turnstileToken = String(req.body?.turnstileToken ?? "");

    if (!username) {
      return res.status(400).json({ error: "请填写要注销的账号名" });
    }
    if (!MAIL_READY) {
      return res.status(503).json({ error: "服务端尚未配置邮件发送，暂时无法自助注销" });
    }

    // 防账号存在性探测：这个接口每次请求都计数（包括猜账号名的）
    const probe = rateLimitHit(`acct:ip:h:${ip}`, 60 * 60 * 1000, 30);
    if (!probe.ok) {
      return res.status(429).json({ error: "操作过于频繁，请稍后再试", retryAfterSec: probe.retryAfterSec });
    }

    const ts = await verifyTurnstile(turnstileToken, ip);
    if (!ts.ok) {
      return res.status(403).json({ error: ts.reason || "人机验证未通过" });
    }

    const users = await readStore(USERS_FILE, []);
    const user = users.find((u: any) => u.username === username);
    if (!user) {
      return res.status(404).json({ error: "账号不存在" });
    }
    const email = normalizeEmail(user.email);
    if (!email) {
      return res.status(409).json({
        error: "该账号未绑定邮箱（注册功能上线前创建的），无法通过邮箱验证自助注销",
      });
    }

    // 独立 key 空间：注销码和注册码互不干扰
    const codeKey = `delete:${email}`;
    const prev = emailCodes.get(codeKey);
    if (prev && Date.now() - prev.sentAt < CODE_RESEND_COOLDOWN_MS) {
      const wait = Math.ceil((CODE_RESEND_COOLDOWN_MS - (Date.now() - prev.sentAt)) / 1000);
      return res.status(429).json({ error: `请等待 ${wait} 秒后再试`, retryAfterSec: wait });
    }

    const qEmail = rateLimitPeek(`del:email:${email}`, 10 * 60 * 1000, CODE_PER_EMAIL_10MIN);
    if (!qEmail.ok) {
      return res.status(429).json({ error: "该邮箱发送过于频繁，请稍后再试", retryAfterSec: qEmail.retryAfterSec });
    }
    const qIp = rateLimitPeek(`del:ip:d:${ip}`, 24 * 60 * 60 * 1000, CODE_PER_IP_DAY);
    if (!qIp.ok) {
      return res.status(429).json({ error: "今日发送次数已达上限", retryAfterSec: qIp.retryAfterSec });
    }

    const code = String(randomInt(100000, 1000000));
    emailCodes.set(codeKey, {
      code,
      expiresAt: Date.now() + CODE_TTL_MS,
      attempts: 0,
      sentAt: Date.now(),
    });
    try {
      await sendVerificationMail(email, code, "delete");
    } catch (e: any) {
      emailCodes.delete(codeKey);
      console.error("[DeleteAccount] 注销验证码发送失败:", e?.message || e);
      return res.status(500).json({ error: "验证码邮件发送失败，请稍后重试" });
    }
    rateLimitHit(`del:email:${email}`, 10 * 60 * 1000, CODE_PER_EMAIL_10MIN);
    rateLimitHit(`del:ip:d:${ip}`, 24 * 60 * 60 * 1000, CODE_PER_IP_DAY);

    console.log(`[DeleteAccount] 已向 ${maskEmail(email)} 发送注销验证码（user=${username} ip=${ip}）`);
    res.json({
      ok: true,
      maskedEmail: maskEmail(email), // 脱敏回显：让用户知道发哪了，又不暴露完整地址
      expiresInSec: Math.round(CODE_TTL_MS / 1000),
      cooldownSec: Math.round(CODE_RESEND_COOLDOWN_MS / 1000),
    });
  });

  /**
   * 注销账号 · 第二步：验证通过后删除账号与全部关联数据。
   *
   * 删除范围（都是 `{ [username]: ... }` 结构，按账号名整键移除）：
   *   users.json / messages_v2.json / sessions_v2.json / settings.json / active_sessions.json
   *
   * ⚠️ **不删媒体文件**：`messages_media/` 里的文件名是 multer 随机生成的，
   *    不含用户信息，无法可靠判定归属 —— 宁可少删，也不能误删别人的文件。
   *    要支持的话，得先把上传改成"按 userId 建子目录"。
   * ⚠️ 内存里的 Agent 任务、WebSocket 连接不在删除范围内，它们会随任务超时/断连自然失效。
   */
  app.post("/api/account/delete", async (req, res) => {
    const ip = clientIpOf(req);
    const username = String(req.body?.username ?? "").trim();
    const code = String(req.body?.code ?? "").trim();

    if (!username || !code) {
      return res.status(400).json({ error: "缺少账号名或验证码" });
    }

    const probe = rateLimitHit(`acct:ip:h:${ip}`, 60 * 60 * 1000, 30);
    if (!probe.ok) {
      return res.status(429).json({ error: "操作过于频繁，请稍后再试", retryAfterSec: probe.retryAfterSec });
    }

    const users = await readStore(USERS_FILE, []);
    const user = users.find((u: any) => u.username === username);
    if (!user) {
      return res.status(404).json({ error: "账号不存在" });
    }
    const email = normalizeEmail(user.email);
    if (!email) {
      return res.status(409).json({ error: "该账号未绑定邮箱，无法自助注销" });
    }

    // ── 验证码校验（与注册同一套规则：有效期 + 最多 5 次尝试）──
    const codeKey = `delete:${email}`;
    const entry = emailCodes.get(codeKey);
    if (!entry) {
      return res.status(400).json({ error: "请先获取注销验证码" });
    }
    if (Date.now() > entry.expiresAt) {
      emailCodes.delete(codeKey);
      return res.status(400).json({ error: "验证码已过期，请重新获取" });
    }
    if (entry.attempts >= CODE_MAX_ATTEMPTS) {
      emailCodes.delete(codeKey);
      return res.status(429).json({ error: "验证码错误次数过多，请重新获取" });
    }
    if (entry.code !== code) {
      entry.attempts += 1;
      const left = CODE_MAX_ATTEMPTS - entry.attempts;
      console.warn(`[DeleteAccount] 注销验证码不匹配 user=${username} 已错 ${entry.attempts} 次`);
      return res.status(400).json({
        error: left > 0 ? `验证码不正确，还可尝试 ${left} 次` : "验证码错误次数过多，请重新获取",
      });
    }

    // ── 执行删除 ──────────────────────────────────────────────
    const removed: Record<string, number> = {};
    try {
      // 1) 账号本体
      await withFileLock(USERS_FILE, async () => {
        const all = await readStore(USERS_FILE, []);
        const kept = all.filter((u: any) => u.username !== username);
        removed.users = all.length - kept.length;
        await writeStore(USERS_FILE, kept);
      });

      // 2) 以账号名为顶层键的数据
      //
      // ⚠️ 2026-11-18 修（真实 bug）：这一段原本是 `safeReadJSON` + `safeWriteJSON` ——
      // **直接读写 JSON 文件**。但同一天存储已迁进 SQLite（settings / sessions /
      // messages / kv 四张表），那些 JSON 原文件只作为迁移源保留、**不再被任何
      // 读取路径使用**。后果是：注销改的是没人读的副本，**库里那几行一行没删** ——
      // 账号提示"注销成功"，聊天记录、会话、设置却全都还在库里。
      //
      // 改法：三个独立表各走各自的专用入口。**不能一把梭用 `readStore`** ——
      // messages.json / sessions.json / settings.json 不在 `KV_FILE_NAMES` 里，
      // `readStore` 对它们仍然会去读文件（只有 active_sessions 在 kv 表里）。
      //
      // 顺序有讲究：**先从设置里抓下这个账号的图片引用，再删设置** ——
      // 三张图已拆成 settings_media/ 下的独立文件，删完设置就再也查不到引用了。
      const accountMediaRefs = new Set<string>();
      try {
        const before = (await loadSettingsFile())[username];
        if (before && typeof before === "object") {
          for (const field of MEDIA_FIELDS) {
            const v = (before as any)[field];
            if (typeof v === "string" && v.startsWith(MEDIA_REF_PREFIX)) {
              accountMediaRefs.add(v.slice(MEDIA_REF_PREFIX.length));
            }
          }
        }
      } catch (err: any) {
        console.warn("[DeleteAccount] 读取设置图片引用失败（图片文件可能残留）:", err?.message ?? err);
      }

      // 2a) 消息
      await withFileLock(MESSAGES_FILE, async () => {
        const all = await loadMessages();
        if (Object.prototype.hasOwnProperty.call(all, username)) {
          delete all[username];
          removed.messages = 1;
          await saveMessages(all);
        }
      });

      // 2b) 会话表
      await withFileLock(SESSIONS_FILE, async () => {
        const all = await loadSessions();
        if (Object.prototype.hasOwnProperty.call(all, username)) {
          delete all[username];
          removed.chatSessions = 1;
          await saveSessions(all);
        }
      });

      // 2c) 设置（图片引用已在上面的 accountMediaRefs 里留了一份）
      await withFileLock(SETTINGS_FILE, async () => {
        const all = await loadSettingsFile();
        if (Object.prototype.hasOwnProperty.call(all, username)) {
          delete all[username];
          removed.settings = 1;
          await saveSettingsFile(all);
        }
      });

      // 2d) 登录槽位（这份在 kv 表里，readStore / writeStore 会自动路由到库）
      await withFileLock(ACTIVE_SESSIONS_FILE, async () => {
        const all = await readStore<Record<string, any>>(ACTIVE_SESSIONS_FILE, {});
        if (all && Object.prototype.hasOwnProperty.call(all, username)) {
          delete all[username];
          removed.sessions = 1;
          await writeStore(ACTIVE_SESSIONS_FILE, all);
        }
      });

      // 2e) 清掉这个账号设置里的图片文件
      //
      // 文件名是**内容哈希**（不含用户信息），所以不能扫到就删 ——
      // 得先确认没有别的账号还在引用它。2c 已把这个账号的设置删掉，
      // 因此现在读到的剩余设置就是"还有谁在用"。
      if (accountMediaRefs.size > 0) {
        try {
          const rest = await loadSettingsFile();
          const stillUsed = new Set<string>();
          for (const rec of Object.values(rest)) {
            if (!rec || typeof rec !== "object") continue;
            for (const field of MEDIA_FIELDS) {
              const v = (rec as any)[field];
              if (typeof v === "string" && v.startsWith(MEDIA_REF_PREFIX)) {
                stillUsed.add(v.slice(MEDIA_REF_PREFIX.length));
              }
            }
          }
          let deletedFiles = 0;
          for (const fileName of accountMediaRefs) {
            if (stillUsed.has(fileName)) continue;
            // 防路径穿越：只认 <hex>.<ext>
            if (!/^[a-f0-9]+\.[a-z0-9]+$/i.test(fileName)) continue;
            try {
              fsSync.unlinkSync(path.join(SETTINGS_MEDIA_DIR, fileName));
              deletedFiles++;
            } catch { /* 文件本来就不在，跳过 */ }
          }
          if (deletedFiles > 0) removed.settingsMedia = deletedFiles;
        } catch (err: any) {
          console.warn("[DeleteAccount] 清理设置图片失败:", err?.message ?? err);
        }
      }

      /**
       * 2f) 音乐曲库（2026-11-29）
       *
       * 与 `messages_media/` 的处理**正好相反**：那边的文件名不含用户信息、
       * 无法可靠判归属，所以刻意不删；这里的归属是确定的
       * （库里有 `user_id`、目录就叫 `music/<userId>/`），注销时必须一起清掉，
       * 否则"注销了但上传过的歌还躺在服务器上"就是明确的隐私问题。
       *
       * 顺序：先删库行，再删目录 —— 万一目录删到一半失败，剩下的文件属于
       * 一个已经没有行的账号，下次启动的孤儿清理也认得出来（反过来会留一堆
       * 指向空文件的库行，界面上就是一堆"点了播不了"的歌）。
       */
      try {
        const db = getDb();
        const n = db.prepare("SELECT COUNT(*) AS n FROM music_tracks WHERE user_id = ?").get(username) as { n: number } | undefined;
        const musicCount = n?.n ?? 0;
        if (musicCount > 0) {
          db.prepare("DELETE FROM music_tracks WHERE user_id = ?").run(username);
          removed.musicTracks = musicCount;
        }
        const userMusicDir = path.join(MUSIC_DIR, username.replace(/[^A-Za-z0-9._-]/g, "_"));
        if (fsSync.existsSync(userMusicDir)) {
          fsSync.rmSync(userMusicDir, { recursive: true, force: true });
          removed.musicFiles = musicCount > 0 ? musicCount : 1;
        }
      } catch (err: any) {
        // 不阻断注销主流程：账号本体已删，音乐清理失败要说出来，但不能让整个注销失败
        console.warn("[DeleteAccount] 清理音乐曲库失败（可能有残留）:", err?.message ?? err);
      }

      // 2g) 最新位置与天气快照（#78/#66，2026-12-24）。只存最新一条，注销时直接删行。
      try {
        const delWeather = getDb().prepare("DELETE FROM weather_state WHERE user_id = ?").run(username) as any;
        if (delWeather && delWeather.changes) removed.weather = Number(delWeather.changes);
      } catch (err: any) {
        console.warn("[DeleteAccount] 清理位置天气快照失败（可能有残留）:", err?.message ?? err);
      }

      /**
       * 2h) 文件互传（#69，2026-12-29）
       *
       * 与音乐曲库同理：目录按账号分（file_transfers/<userId>/），归属确定，注销必须一起清。
       * 顺序：逐条先删物理文件/临时分片、再删库行；任何一条失败就保留该行且不整目录 rm，
       * 留给孤儿扫描与保留期清理兜底（不阻断注销主流程，也不制造"行在文件没了"）。
       */
      try {
        const db = getDb();
        const ftRows = db.prepare("SELECT * FROM file_transfers WHERE user_id = ?").all(username) as any[];
        let ftFailed = 0;
        for (const row of ftRows) {
          try {
            await removeFileTransferData(row);
            db.prepare("DELETE FROM file_transfers WHERE id = ? AND user_id = ?").run(row.id, username);
          } catch (err: any) {
            ftFailed++;
            console.warn(`[DeleteAccount] 清理文件互传 ${row.id} 失败（后续巡检兜底）:`, err?.message ?? err);
          }
        }
        if (ftRows.length > 0) removed.fileTransfers = ftRows.length - ftFailed;
        if (ftFailed === 0) {
          const userFtDir = path.join(FILE_TRANSFERS_DIR, fileTransferUserKey(username));
          if (fsSync.existsSync(userFtDir)) {
            fsSync.rmSync(userFtDir, { recursive: true, force: true });
            removed.fileTransferFiles = ftRows.length > 0 ? ftRows.length : 1;
          }
        }
      } catch (err: any) {
        console.warn("[DeleteAccount] 清理文件互传失败（可能有残留）:", err?.message ?? err);
      }

      /**
       * 2.5) ⚠️ 2026-11-17 安全加固（审计 #42 ⑰）── 清掉设备凭证
       *
       * 上面那份 `targets` 清了 messages / chatSessions / settings / sessions，
       * **但漏了 `device_tokens.json`**。
       *
       * 后果（凭证复活）：那个文件存的是 `deviceToken → { userId, agentToken }`，
       * 而 `/api/agent/device-token`（该接口拿 deviceToken 换新 agentToken）**只看
       * `record.userId` 是否存在**、不验证账号还在不在。于是：
       *   ① 账号注销 → users.json 里没了；
       *   ② 但设备凭证还留着，`userId` 指向一个已经不存在的账号；
       *   ③ 拿那个 deviceToken 去换 → 服务端**给它签一个新的 Agent Token**
       *      （`resolveOrCreateUserAgentToken` 会现建一份 settings 记录）。
       * 等于「注销之后，旧设备还能把自己加回来」，注销没有真正生效。
       *
       * 用 `path.join(DATA_DIR, ...)` 而不是 `DEVICE_TOKENS_FILE` 常量：
       * 那个 const 声明在本函数更靠后的位置，这里直接用会踩 TDZ。
       */
      await withFileLock(path.join(DATA_DIR, "device_tokens.json"), async () => {
        const dtFile = path.join(DATA_DIR, "device_tokens.json");
        const store = await safeReadJSON<Record<string, any>>(dtFile, {});
        let n = 0;
        // userId 可能是用户名（resolveTokenOwnerUserId 返回的就是它），
        // 也兼容数字 id —— 两个都比一遍，宁可多删也不留活口。
        for (const [dt, rec] of Object.entries(store)) {
          if (rec && (rec.userId === username || String(rec.userId) === String(user.id))) {
            delete store[dt];
            n++;
          }
        }
        if (n > 0) {
          removed.deviceTokens = n;
          await safeWriteJSON(dtFile, store);
        }
      });

      // 3) 内存里的注销验证码
      emailCodes.delete(codeKey);

      console.log(
        `[DeleteAccount] 账号已注销: ${username} <${maskEmail(email)}> (ip=${ip}) 删除: ${JSON.stringify(removed)}`,
      );
    } catch (e: any) {
      console.error("[DeleteAccount] 删除失败:", e?.message || e);
      return res.status(500).json({ error: "注销过程中出错，请稍后重试或联系管理员" });
    }

    // ── 注销成功通知（不给"被莫名注销"留说不清的余地）──
    try {
      await sendVerificationMail(email, "", "deleted");
    } catch (e: any) {
      console.warn("[DeleteAccount] 注销通知邮件发送失败（不影响注销结果）:", e?.message || e);
    }

    res.json({ ok: true, removed });
  });

  /**
   * ── 登录失败限流 ────────────────────────────────────────────────
   *
   * 背景（2026-10-06 渗透测试实测）：这个接口原先**没有任何失败限流** ——
   * 连打 8 次错误密码全是 401，没有退避、没有锁定、没有验证码。而本项目的
   * 用户名是手机号 / 顺序数字，等于"知道用户名就能无限试密码"。
   * bcrypt 只让单次校验变慢，不阻止在线爆破（攻击者可以并发）。
   *
   * 设计取舍：
   *   · **按用户名与来源 IP 各记一份**，两个维度都限 —— 只限账号会被"打一枪换一个
   *     账号"绕过，只限 IP 会被"一个 IP 试很多账号"绕过；
   *   · 前 `threshold` 次失败不锁（正常用户手滑几次很常见），之后按失败次数
   *     **指数退避**，最长 `maxLock`。退避而不是永久锁定：本服务没有"解锁"入口，
   *     永久锁会把用户彻底挡在门外；
   *   · 失败窗口 `window` 内没有新失败就自动恢复；成功登录立刻清零；
   *   · 响应里给 `retryAfterSeconds`，客户端能显示"请 N 秒后再试"；
   *   · 落盘（60 秒节流）—— 否则攻击者只要让中继重启一次就能把计数清零。
   */
  const LOGIN_FAIL_WINDOW_MS = 15 * 60 * 1000;
  const LOGIN_FAIL_THRESHOLD = 5;
  const LOGIN_LOCK_STEPS_MS = [60_000, 5 * 60_000, 15 * 60_000];
  const LOGIN_ATTEMPTS_FILE = path.join(DATA_DIR, "login_attempts.json");
  const loginFailures = new Map<string, number[]>();
  let loginFailuresDirty = false;

  const readClientIp = (req: any): string => {
    // 生产走 Cloudflare Tunnel：真实客户端 IP 在 cf-connecting-ip 里，
    // req.socket.remoteAddress 永远是对端的 127.0.0.1，按它限流等于全局限流。
    const raw = String(
      req.headers["cf-connecting-ip"] ||
        (req.headers["x-forwarded-for"] || "").toString().split(",")[0] ||
        req.socket?.remoteAddress ||
        "unknown",
    ).trim();
    // 只留 IPv4/IPv6 字符，避免把畸形头写进日志与状态文件
    return /^[0-9a-fA-F:.]{3,45}$/.test(raw) ? raw : "unknown";
  };

  const pruneLoginFailures = () => {
    const now = Date.now();
    for (const [key, times] of loginFailures) {
      const alive = times.filter((t) => now - t < LOGIN_FAIL_WINDOW_MS);
      if (alive.length) loginFailures.set(key, alive);
      else loginFailures.delete(key);
    }
  };

  const loadLoginFailures = () => {
    try {
      const raw = readStoreSync(LOGIN_ATTEMPTS_FILE, null);
      if (!raw) return;
      for (const [key, times] of Object.entries(raw?.failures ?? {})) {
        if (Array.isArray(times)) loginFailures.set(key, times.map(Number).filter((n) => Number.isFinite(n)));
      }
      pruneLoginFailures();
      if (loginFailures.size) console.log(`[Security] 已恢复登录失败计数：${loginFailures.size} 个来源`);
    } catch (err: any) {
      console.error("[Security] 读取登录失败计数失败:", err?.message ?? err);
    }
  };

  const persistLoginFailures = (immediate = false) => {
    loginFailuresDirty = true;
    if (!immediate) return; // 由下面的定时器节流写盘
    loginFailuresDirty = false;
    try {
      const failures: Record<string, number[]> = {};
      for (const [k, v] of loginFailures) failures[k] = v;
      writeStoreSync(LOGIN_ATTEMPTS_FILE, { version: 1, savedAt: Date.now(), failures });
    } catch (err: any) {
      console.error("[Security] 登录失败计数落盘失败:", err?.message ?? err);
    }
  };

  /** 返回还需等待的毫秒数（0 = 未锁定）。 */
  const loginLockRemainingMs = (username: string, ip: string): number => {
    pruneLoginFailures();
    const now = Date.now();
    let wait = 0;
    for (const key of [`u:${(username || "").trim()}`, `ip:${ip}`]) {
      const times = loginFailures.get(key) ?? [];
      if (times.length < LOGIN_FAIL_THRESHOLD) continue;
      const step = Math.min(times.length - LOGIN_FAIL_THRESHOLD, LOGIN_LOCK_STEPS_MS.length - 1);
      const lockUntil = times[times.length - 1] + LOGIN_LOCK_STEPS_MS[step];
      if (lockUntil > now) wait = Math.max(wait, lockUntil - now);
    }
    return wait;
  };

  const recordLoginFailure = (username: string, ip: string) => {
    const now = Date.now();
    let isFirst = false;
    for (const key of [`u:${(username || "").trim()}`, `ip:${ip}`]) {
      if (key === "u:" || key === "ip:") continue; // 空用户名 / 未知 IP 不单独计数
      const times = (loginFailures.get(key) ?? []).filter((t) => now - t < LOGIN_FAIL_WINDOW_MS);
      times.push(now);
      if (times.length === 1) isFirst = true;
      loginFailures.set(key, times);
    }
    // **首次失败立即落盘**：否则攻击者只要在每次尝试后重启中继，计数就永远归零，
    // 限流形同虚设。后续失败走 60 秒节流即可。
    persistLoginFailures(isFirst);
  };

  const clearLoginFailures = (username: string, ip: string) => {
    for (const key of [`u:${(username || "").trim()}`, `ip:${ip}`]) {
      if (key !== "u:" && key !== "ip:") loginFailures.delete(key);
    }
    persistLoginFailures(true);
  };

  loadLoginFailures();
  setInterval(() => {
    pruneLoginFailures();
    if (loginFailuresDirty) persistLoginFailures(true);
  }, 60_000).unref?.();

  /**
   * 登录尝试日志 —— **刻意不打印 clientSessionId**。
   *
   * 它不只是"会话标识"，而是登录成功后客户端用来证明身份、守卫据此放行的**凭证**
   * （见 AGENTS.md §12.2）。原实现把它整串写进 server-run.log，等于把凭证复制到
   * 磁盘上的另一个文件里 —— 谁能读日志谁就能冒充该设备。这里只留长度与设备类型，
   * 排查"客户端没传 id"够用了。
   */
  const logLoginAttempt = (username: unknown, deviceType: unknown, clientSessionId: unknown) => {
    const sidLen = String(clientSessionId ?? "").trim().length;
    console.log(
      `Login attempt for username: ${username ?? ""}, deviceType: ${deviceType ?? ""}, clientSessionId: ${sidLen ? `已提供(${sidLen} 字符)` : "未提供"}`,
    );
  };

  app.post("/api/login", async (req, res) => {
    if (!req.body || typeof req.body !== 'object') {
      return res.status(400).json({ error: "Invalid request body" });
    }
    const { username, password, deviceType, clientSessionId } = req.body;
    logLoginAttempt(username, deviceType, clientSessionId);

    // 限流判定要在读 users.json / 跑 bcrypt **之前**：被锁时不该还替攻击者做一次
    // bcrypt 计算（那正是拖垮服务的办法）。锁定窗口内不区分密码对错，一律 429。
    const clientIp = readClientIp(req);
    const lockedMs = loginLockRemainingMs(username, clientIp);
    if (lockedMs > 0) {
      const retryAfter = Math.ceil(lockedMs / 1000);
      console.warn(`[Security] 登录被限流：user=${username} ip=${clientIp}，还需等待 ${retryAfter}s`);
      res.set("Retry-After", String(retryAfter));
      return res.status(429).json({
        error: `尝试过于频繁，请 ${retryAfter} 秒后再试`,
        code: "LOGIN_RATE_LIMITED",
        retryAfterSeconds: retryAfter,
      });
    }

    try {
      const users = await readStore(USERS_FILE, []);
      const user = users.find((u: any) => u.username === username);
      
      if (!user) {
        console.log(`Login failed for username: ${username}. User not found.`);
        recordLoginFailure(username, clientIp);
        return res.status(401).json({ error: "账号不存在" });
      }
      
      // 兼容存量：老数据是明文 password 字段，新数据是 passwordHash
      const storedSecret = (user.passwordHash ?? user.password ?? "").toString();
      const { matched, needsRehash } = await verifyPassword(password || "", storedSecret);
      if (!matched) {
        console.log(`Login failed for username: ${username}. Incorrect password.`);
        recordLoginFailure(username, clientIp);
        return res.status(401).json({ error: "密码错误" });
      }

      // 成功即清零：正常用户不该因为之前手滑过几次而被继续惩罚
      clearLoginFailures(username, clientIp);

      // 存量明文账号：登录成功即升级为 bcrypt 哈希，并清除明文
      if (needsRehash) {
        try {
          const upgradedHash = await hashPassword(password || "");
          await withFileLock(USERS_FILE, async () => {
            const all = await readStore(USERS_FILE, []);
            const idx = all.findIndex((u: any) => u.username === username);
            if (idx !== -1) {
              all[idx].passwordHash = upgradedHash;
              delete all[idx].password;
              await writeStore(USERS_FILE, all);
            }
          });
          console.log(`[Security] 已将账号 ${username} 的明文口令升级为 bcrypt 哈希`);
        } catch (upgradeError) {
          // 升级失败不应影响本次登录，下次登录会重试
          console.error(`[Security] 口令哈希升级失败 (${username}):`, upgradeError);
        }
      }

      const cleanDeviceType: 'mobile' | 'desktop' = (deviceType === 'mobile') ? 'mobile' : 'desktop';
      const sessionId = (clientSessionId || `sess_${Date.now()}_${Math.random().toString(36).substring(2, 8)}`).toString();

      // ── CAS（比较并交换）登录时序 ─────────────────────────────────────
      //
      // 要解决的问题（2026-10-25 用户实测）：两个实例几乎同时登录时，
      // 「发出更早、到得更晚」的那个请求会把刚登录成功的设备顶掉，
      // 于是赢家手里的凭证立刻无主、每个请求都被 403，而界面上还显示"已登录"。
      //
      // 为什么不用时间戳：时间由客户端提供 → 用户改系统时间（比如改到 2099 年）
      // 就能让某台设备**永久压制**其他设备。加偏差检查也治不了根（还得有可信参照）。
      //
      // CAS 的思路：不判断"谁更晚"，只判断"你看到的是不是当前状态"。
      //   客户端带上「它上次登录成功后拿到的 version」，服务端只接受与槽位一致的。
      //   迟到者的 baseVersion 是它出发时读到的旧值 → 必然对不上 → 被拒。
      //   时间完全不参与判定，改时间毫无用处。
      //
      // 兼容：老客户端不传 baseVersion → 按 0 处理。槽位 version 也是 0 时直接通过；
      //       槽位已有 version（说明是新版客户端写的）→ 冲突，客户端重试即可。
      const rawBaseVersion = Number((req.body?.baseVersion ?? 0));
      const baseVersion = Number.isFinite(rawBaseVersion) && rawBaseVersion >= 0
        ? Math.floor(rawBaseVersion)
        : 0;

      // 冲突时不写盘，等锁释放后回 409 并带出当前 version
      let versionConflict = false;
      let currentVersion = 0;

      await withFileLock(ACTIVE_SESSIONS_FILE, async () => {
        const sessions = await readStore(ACTIVE_SESSIONS_FILE, {});
        if (!sessions[username]) sessions[username] = {};

        const existingSession = sessions[username][cleanDeviceType];
        const slotVersion = Number(existingSession?.version ?? 0);

        // ⚠️ 先比 version，再决定要不要顶号。顺序不能颠倒：
        //    一旦直接顶号，迟到者就已经把别人踢掉了，再拒绝也没意义。
        if (existingSession && baseVersion !== slotVersion) {
          versionConflict = true;
          currentVersion = slotVersion;
          return;
        }

        if (existingSession && existingSession.clientSessionId && existingSession.clientSessionId !== sessionId) {
          const reason = `您的账号已在另一台${cleanDeviceType === 'mobile' ? '手机' : '电脑'}上登录，当前设备已被下线。`;
          console.log(`[Kick] User ${username} logged in on new ${cleanDeviceType}, kicking previous session ${existingSession.clientSessionId}`);
          
          io.to(`session_${existingSession.clientSessionId}`).emit("force_logout", {
            reason,
            deviceType: cleanDeviceType,
            kickedSessionId: existingSession.clientSessionId,
          });
          io.to(`user_${username}_${cleanDeviceType}`).emit("force_logout", {
            reason,
            deviceType: cleanDeviceType,
            kickedSessionId: existingSession.clientSessionId,
          });
          // 刻意不再广播到 `user_${username}`（该用户全部设备）：
          // 电脑端登录会把手机端也通知成"你被顶下线了"（实测手机确实收到过）。
          // 互斥本来就是按设备类型分槽的（1 手机 + 1 电脑可并存），
          // 顶号通知只能发给被顶的那一类设备。
        }

        sessions[username][cleanDeviceType] = {
          clientSessionId: sessionId,
          deviceType: cleanDeviceType,
          loginTime: Date.now(),
          lastActive: Date.now(),
          // 每次通过的登录都把版本 +1；客户端拿它当下一轮的 baseVersion
          version: slotVersion + 1,
        };
        await writeStore(ACTIVE_SESSIONS_FILE, sessions);
      });

      // ⚠️ CAS 冲突：客户端看到的 version 已经不是槽位里那个了。
      //    典型成因是「两个实例几乎同时登录，后到的是更早发出的那个」——
      //    它拿着出发时的旧 version，不能让它把别人顶下去。
      //    客户端收到后应该**用返回的 version 立刻重试一次**（重试即成为最后一个，理应赢）。
      if (versionConflict) {
        console.log(
          `[Login] CAS 冲突 username=${username} device=${cleanDeviceType} ` +
            `base=${baseVersion} != slot=${currentVersion}`,
        );
        return res.status(409).json({
          error: "VERSION_CONFLICT",
          version: currentVersion,
          message: "登录状态已被更新，请用最新版本重试。",
        });
      }

      console.log(`Login successful for username: ${username} on ${cleanDeviceType} v${baseVersion + 1}`);
      res.json({
        user: { id: user.id, username: user.username },
        deviceType: cleanDeviceType,
        clientSessionId: sessionId,
        // 客户端必须存下这个值，下次登录作为 baseVersion 带上来
        version: baseVersion + 1,
      });
    } catch (e) {
      console.error(`Login error for ${username}:`, e);
      res.status(500).json({ error: "Login failed" });
    }
  });

  /**
   * ── 请求体错误：统一回干净的 JSON，不再吐堆栈 ──────────────────────
   *
   * 背景（2026-10-06 渗透测试实测）：往 `/api/register` 发一段非法 JSON
   * （`{bad json`），得到的是 Express 默认的 **HTML 错误页**，正文里带着
   * `F:\ai\flutter-app\node_modules\body-parser\lib\types\json.js:92:19`
   * 与完整调用栈 —— 一次请求就白送出部署绝对路径、依赖版本、框架结构。
   *
   * 注意：**错误信息不能原样回显**。body-parser 的 SyntaxError 消息里会带
   * 请求体片段（`... in JSON at position 1`），原样返回等于把我方解析细节
   * 连同用户数据一起回显。所以这里按错误类型给固定文案。
   *
   * 位置说明：Express 的错误中间件对"它注册之前就已匹配过的路由"同样生效，
   * 放在这里能覆盖上面全部 /api 路由；放在文件最末尾则只能覆盖它之后注册的
   * SPA 兜底路由，等于没修。
   */
  app.use("/api", (err: any, _req: any, res: any, next: any) => {
    if (!err) return next();
    if (err.type === "entity.too.large") {
      return res.status(413).json({ error: "请求体过大，已拒绝", code: "PAYLOAD_TOO_LARGE" });
    }
    const isJsonParseError =
      err.type === "entity.parse.failed" || err instanceof SyntaxError || err.status === 400;
    if (isJsonParseError && !res.headersSent) {
      console.warn(`[Security] 请求体不是合法 JSON：${err.type || err.name || "SyntaxError"}`);
      return res.status(400).json({ error: "请求体不是合法的 JSON", code: "INVALID_JSON_BODY" });
    }
    return next(err);
  });

  app.get("/api/health", (req, res) => {
    res.json({ status: "ok", service: "aether-x-relay", timestamp: Date.now() });
  });

  app.get("/api/check-session", async (req, res) => {
    const userId = (req.query.userId || req.query.username || "").toString().trim();
    const deviceType: 'mobile' | 'desktop' = (req.query.deviceType || "").toString() === "mobile" ? "mobile" : "desktop";
    const clientSessionId = (req.query.clientSessionId || "").toString().trim();

    if (!userId || !clientSessionId || userId === 'guest' || userId === 'default_user') {
      return res.json({ valid: true });
    }

    // 顺带下发当前有效的 Agent Token：这个接口每 4 秒被轮询一次，
    // 是最合适的"token 变更通知"通道（服务端换发后各端无需重登即可收敛）。
    const currentAgentToken = await (async () => {
      try {
        const allSettings = await loadSettingsFile();
        return readUserAgentToken(allSettings[userId]);
      } catch {
        return "";
      }
    })();

    // 顺带下发 Agent 在线状态：手机上点击启动/停止后，界面需要自动反映真实状态，
    // 而手机端无法本地探测电脑进程。挂在这次轮询里，两端都能在 ≤4 秒内自动更新，
    // 不必再手动点"刷新"。
    const agentOnline = isAgentOnlineByToken(currentAgentToken);

    // 「桥接状态切换中」标记：任一端发起启停/重置后登记，两端据此统一置灰按钮，
    // 直到状态真的切换到位才解除。这里是结算点（能拿到最新 agentOnline）。
    const bridgeTransition = resolveBridgeTransition(userId, agentOnline);

    // 设置版本号：任一端写过设置后这里会变，客户端据此决定要不要重新拉云端设置。
    // bySessionId 用于让写入方自己跳过（避免自己拉自己刚推的内容）。
    const revision = settingsRevision.get(userId);

    // 下发并消费"桥接控制指令"：手机点启停/重置时排队，电脑端 App 在下一次轮询
    // （≤4 秒）取到并本地执行 —— 复用已有的会话轮询通道，无需新建长连接。
    //
    // 关键：只有电脑端才允许取件。手机端与电脑端轮询的是同一个 userId，
    // 早先的实现两端都取，手机常常抢先把指令取走删掉，导致电脑端收不到指令、
    // 用户只能跑到电脑前手动"停止-重置-启动"。指令必须先到电脑端手里。
    let pendingCommand: string | undefined;
    if (deviceType === "desktop") {
      const queued = pendingBridgeCommands.get(userId);
      if (queued) {
        if (Date.now() - queued.createdAt > BRIDGE_COMMAND_TTL_MS) {
          pendingBridgeCommands.delete(userId);
          console.log(`[Bridge Cmd] 指令 ${queued.command} 已过期作废（电脑端未在 2 分钟内取走）`);
        } else {
          /**
           * ⚠️ 2026-11-17 安全加固（审计 #42 ⑩）── 消费点后移
           *
           * 原实现在这里就 `pendingBridgeCommands.delete(userId)` 了 ——
           * 也就是**在校验会话槽位之前**就把指令消费掉了。
           * 后果：任何能带对 userId 的请求（凭证可以是作废的）都能把
           * 「启动/停止桥接」这条指令抢走删掉，电脑端下一次轮询永远取不到，
           * 用户只能跑到电脑前手动操作。**这是一个零成本的 DoS**。
           *
           * 现在只读取、不删除；真正的消费放到「校验通过之后的成功分支」，
           * 那里才 `delete`（见下方 res.json 之前）。
           */
          pendingCommand = queued.command;
        }
      }
    }

    try {
      const sessions = await readStore(ACTIVE_SESSIONS_FILE, {});
      const active = sessions[userId]?.[deviceType];

      if (active && active.clientSessionId && active.clientSessionId !== clientSessionId) {
        // canTakeover：该槽位早已没人刷活跃（对方设备关掉/本地与服务端 id 分叉）时置位。
        // 客户端凭这个标记做一次"带账号密码的静默重登"来自愈，而不是弹假顶号弹窗；
        // 真在用的设备槽位是新鲜的，拿不到这个标记，所以不会两台机器互抢。
        const canTakeover = isSlotStale(active);
        if (canTakeover) {
          console.log(
            `[Session] ${deviceType} 槽位已过期（${Math.round((Date.now() - Number(active.lastActive || active.loginTime || 0)) / 1000)}s 无活跃），允许客户端静默重登接管`
          );
        }
        return res.status(401).json({
          valid: false,
          error: "FORCE_LOGOUT",
          reason: `您的账号已在另一台${deviceType === 'mobile' ? '手机' : '电脑'}上登录，当前设备已被下线。`,
          kickedSessionId: clientSessionId,
          canTakeover,
        });
      }

      // 【关键】槽位完全不存在 = 服务端**从来不认识**这个凭证（被清空 / 数据回滚 /
      // 换了服务器）。必须在这里判掉，否则会一路落到下面 `valid: true` 的兜底，
      // 客户端据此认为"我还能用"—— 实测（2026-10-06 清空 active_sessions.json 后）：
      // App 界面一切正常、每 10 秒照常发请求，但**所有读写都被身份守卫 403 拦下**，
      // 云端同步静默失效，两端都不报错，用户完全看不出来。
      // 早期这里直接落到 valid:true，是当时"查不到就放行"的宽松兜底；
      // 那样语义上等于"服务端从未见过这个凭证也算有效"，与新增的身份校验自相矛盾。
      //
      // ⚠️ error 用 `FORCE_LOGOUT` 而不是新造一个码：**旧版 App 的轮询只认这一种**
      // （`_checkAndTriggerForceLogout` 里判 `401 && error=='FORCE_LOGOUT'`），
      // 用别的码老客户端会整条忽略、继续带着废弃凭证轮询（实测踩过）。
      // 载荷形状保持与顶号完全一致，老客户端因此能原样走"提示 + 回登录页"的既有路径。
      // `canTakeover:false` 是关键：老客户端在 canTakeover=true 时会先尝试**静默重登**，
      // 那会立刻把槽位重新写回来、把"清空凭证"这件事抹掉。
      if (!active || !active.clientSessionId) {
        console.log(`[Session] ${deviceType} 槽位不存在，客户端持有的凭证服务端无记录，要求重新登录（user=${userId}）`);
        return res.status(401).json({
          valid: false,
          error: "FORCE_LOGOUT",
          reason: "登录状态已失效，请重新登录。",
          deviceType,
          kickedSessionId: clientSessionId,
          canTakeover: false,
        });
      }

      if (active && active.clientSessionId === clientSessionId) {
        // 命中即刷新活跃时间，并且**必须落盘**：早先这里只改了内存副本就返回，
        // lastActive 永远停在登录时间，于是"槽位是否已过期"（canTakeover 的判据）
        // 会把正在使用的设备也判成过期 —— 真被顶的那台就会静默重登，两台机器互相抢号。
        //
        // 落盘节流：本接口每 4~30 秒被轮询一次，没必要每次写文件；但节流上限（60 秒）
        // 远小于判定过期用的 3 分钟，所以活跃设备在任何时刻看都是"新鲜"的。
        const now = Date.now();
        const last = Number(active.lastActive || active.loginTime || 0);
        if (now - last > 60_000) {
          try {
            await withFileLock(ACTIVE_SESSIONS_FILE, async () => {
              const fresh = await readStore(ACTIVE_SESSIONS_FILE, {});
              const slot = fresh[userId]?.[deviceType];
              // 锁内重新读一次再写：期间可能刚发生过登录换号，不能拿旧副本覆盖
              if (slot && slot.clientSessionId === clientSessionId) {
                slot.lastActive = now;
                await writeStore(ACTIVE_SESSIONS_FILE, fresh);
              }
            });
          } catch (writeErr) {
            console.error("[Session] lastActive 落盘失败:", writeErr);
          }
        }
      }
      // ⚠️ 消费点（审计 #42 ⑩）：到这里会话校验已经**全部通过**
      // （顶号 401 / 槽位不存在 401 都已经 return 走了），
      // 现在才真正把指令从队列里删掉。伪造请求走到这之前就被 401 拦住，
      // 消费不到它。
      if (pendingCommand) {
        pendingBridgeCommands.delete(userId);
        console.log(`[Bridge Cmd] 指令 ${pendingCommand} 已下发给电脑端 App 执行`);
      }

      res.json({
        valid: true,
        agentOnline,
        ...(currentAgentToken ? { harnessToken: currentAgentToken } : {}),
        ...(pendingCommand ? { bridgeCommand: pendingCommand } : {}),
        ...(bridgeTransition ? { bridgeTransition } : {}),
        ...(revision
          ? { settingsUpdatedAt: revision.at, settingsBySessionId: revision.bySessionId }
          : {}),
      });
    } catch (e) {
      /**
       * ⚠️ 2026-11-17 安全加固（审计 #42 ⑩）── 这里原先是 fail-open
       *
       * 原实现把**成功分支的响应原样复制了一份**：`valid: true` +
       * 带上 `harnessToken`。于是「读 active_sessions.json 失败」
       * （磁盘满 / JSON 被写坏 / 权限问题 / 锁超时）会变成：
       *   ① 客户端以为**凭证有效** → 继续用可能已被顶掉的凭证
       *   ② **把 Agent Token 吐给调用方** —— 而这份 token 本该是
       *      「通过了身份校验才拿得到」的东西，异常路径反而漏了
       *
       * 这和本项目那条「坏的链路假装自己是好的比崩溃更糟」是同一个形状：
       * 异常时最该收敛，原来却在异常时给出最敏感的东西。
       *
       * 现在改成 fail-closed：
       *   - **500** + `valid: false` + 明确 code，**绝不回 harnessToken / pendingCommand**
       *   - 保留 `agentOnline` 这类**非敏感**状态，避免界面全挂
       *   - **不用 401**：客户端只在 `401 + FORCE_LOGOUT` 时才走登出流程，
       *     用 401 会让「磁盘临时抽风」被误判成「账号被顶」→ 误踢用户。
       *     500 只是这一轮没拿到状态，客户端下一轮（4 秒后）自动重试。
       */
      console.error("[Session] check-session 读盘失败，本轮按不可用返回:", e);
      return res.status(500).json({
        valid: false,
        error: "SESSION_CHECK_UNAVAILABLE",
        retry: true,
        reason: "服务端暂时无法校验登录状态，请稍后自动重试。",
        agentOnline,
      });
    }
  });

  /**
   * 手机端下发桥接控制指令。
   * 电脑端 App 在会话轮询中取走并本地执行（启动/停止/重启本机的 bridge 脚本）。
   */
  app.post("/api/agent/bridge-command", async (req, res) => {
    try {
      const userId = ((req.body?.userId as string) || "").trim();
      const command = ((req.body?.command as string) || "").trim().toLowerCase();
      const allowed = ["start", "stop", "restart"];
      if (!userId || userId === "guest") {
        return res.status(401).json({ error: "缺少 userId，无法下发指令" });
      }
      if (!(await verifyUserIdentity(req, res, userId, "下发桥接指令"))) return;
      if (!allowed.includes(command)) {
        return res.status(400).json({ error: `不支持的指令：${command}，可选 ${allowed.join(" / ")}` });
      }

      // 账号级互斥：任一端正在切换状态时，另一端（含发起端自己连点）一律拒绝，
      // 否则 start/stop 会互相打架，桥接被反复启停。
      const occupied = activeBridgeTransition(userId);
      if (occupied) {
        return res.status(409).json({
          error: "桥接状态正在切换中，请等这次切换完成后再操作",
          code: "BRIDGE_BUSY",
          bridgeTransition: describeBridgeTransition(occupied),
        });
      }

      const device = ((req.body?.device as string) || "unknown").trim();
      pendingBridgeCommands.set(userId, { command, createdAt: Date.now() });
      armBridgeTransition(userId, command, command === "stop" ? false : true, device);
      console.log(
        `[Bridge Cmd] 已为用户 ${userId} 排队指令: ${command}（发起端 ${device}，等待电脑端 App 轮询取走）` +
          `；账号已锁定，切换到位前两端按钮都会置灰`,
      );
      res.json({ success: true, command, note: "电脑端将在数秒内执行" });
    } catch (err: any) {
      res.status(500).json({ error: err.message || "Failed to queue bridge command" });
    }
  });

  /**
   * 电脑端**本地**启停前先来登记一次「状态切换中」。
   *
   * 电脑端在自己机器上直接启停不经过指令队列，若不登记，手机端在状态回传前
   * 仍可点击并下发相反指令。登记后两端都会在轮询里拿到标记并置灰按钮。
   */
  app.post("/api/agent/bridge-transition", async (req, res) => {
    try {
      const userId = ((req.body?.userId as string) || "").trim();
      const command = ((req.body?.command as string) || "").trim().toLowerCase();
      const device = ((req.body?.device as string) || "unknown").trim();
      const allowed = ["start", "stop", "restart"];
      if (!userId || userId === "guest") {
        return res.status(401).json({ error: "缺少 userId，无法登记状态切换" });
      }
      /**
       * ⚠️ 2026-11-17 安全加固（审计 #42 ⑫）── 无身份校验的低代价 DoS
       *
       * 这个端点原来只校验「userId 非空、不是 guest」，**不验证请求方是否
       * 真的登录着这个账号**。而它做的事是给该 userId 挂一个 20 秒的
       * `bridgeTransitions` 标记，效果是**两端 App 的启停按钮全部置灰**，
       * 并且 `bridge-command` 那边会因为 `activeBridgeTransition` 非空而
       * 回 409「正在切换中」。
       *
       * 也就是说：知道别人的 userId（数字 id / 用户名都公开可猜）就能让
       * 对方 20 秒内按不动桥接，还可以反复打、一直挂着。成本为零
       * （一个 POST），症状是「按钮莫名其妙灰着、点不了」—— 用户根本想不到
       * 是有人在远程挂着。
       *
       * 加统一身份校验。App 侧这个请求走 `sync_service` 的 `_dio`，
       * 拦截器统一带 `x-user-id` + `x-client-session-id`，正常路径不受影响。
       */
      if (!(await verifyUserIdentity(req, res, userId, "登记桥接状态切换"))) return;
      if (!allowed.includes(command)) {
        return res.status(400).json({ error: `不支持的指令：${command}，可选 ${allowed.join(" / ")}` });
      }
      const occupied = activeBridgeTransition(userId);
      if (occupied) {
        return res.status(409).json({
          error: "另一台设备正在切换桥接状态，请稍候",
          code: "BRIDGE_BUSY",
          bridgeTransition: describeBridgeTransition(occupied),
        });
      }
      const target = command === "stop" ? false : true;
      armBridgeTransition(userId, command, target, device);
      console.log(`[Bridge Cmd] ${device} 端在本地发起 ${command}，已锁定账号切换状态`);
      res.json({ success: true, command, target, note: "已登记，两端界面将在数秒内同步为切换中" });
    } catch (err: any) {
      res.status(500).json({ error: err.message || "Failed to register bridge transition" });
    }
  });

  /**
   * 撤销「状态切换中」标记。
   *
   * 电脑端本地启停失败（例如没装 Python）时用得上：登记已经发生，但状态永远
   * 不会变成期望值，若不撤销，两端按钮要白等 20 秒兜底才恢复。
   */
  app.post("/api/agent/bridge-transition/cancel", async (req, res) => {
    try {
      const userId = ((req.body?.userId as string) || "").trim();
      if (!userId || userId === "guest") {
        return res.status(401).json({ error: "缺少 userId" });
      }
      const existed = bridgeTransitions.delete(userId);
      if (existed) {
        console.log(`[Bridge Cmd] 用户 ${userId} 的切换标记已撤销，两端按钮立即恢复`);
      }
      res.json({ success: true, cancelled: existed });
    } catch (err: any) {
      res.status(500).json({ error: err.message || "Failed to cancel bridge transition" });
    }
  });

  app.post("/api/logout", async (req, res) => {
    const { username, userId, deviceType, clientSessionId } = req.body || {};
    const targetUser = (username || userId || "").toString().trim();
    const cleanDeviceType = deviceType === "mobile" ? "mobile" : "desktop";

    if (targetUser) {
      try {
        await withFileLock(ACTIVE_SESSIONS_FILE, async () => {
          const sessions = await readStore(ACTIVE_SESSIONS_FILE, {});
          if (sessions[targetUser]?.[cleanDeviceType]?.clientSessionId === clientSessionId) {
            delete sessions[targetUser][cleanDeviceType];
            await writeStore(ACTIVE_SESSIONS_FILE, sessions);
          }
        });
      } catch (e) {
        console.error("Logout error:", e);
      }
    }
    res.json({ success: true });
  });

  // REST API for messages (Per user)
  //
  // `?afterSeq=N` = **增量拉取**；不带就是全量（首次登录 / 换机恢复用）。
  //
  // 为什么需要它：消息表只会越来越长（现在 223 条 / 4.1MB，大头是 base64 的图片和语音）。
  // 客户端以前每 12 秒拉一次**全量**，一轮几十秒，期间它的单飞锁把后面每一轮都跳过 ——
  // 「12 秒一轮」从来没真跑成过，表现成「改个名字要等半分钟」「设置要等十秒」。
  //
  // seq = 数组下标 + 1，**不落盘**：
  //   · 新消息只会 append 到末尾 → seq 单调递增，客户端记住「我拿到第几个」即可；
  //   · 删除不会让客户端错乱 —— 删除是**用户主动行为**，由 `session_deleted` 广播负责，
  //     绝不靠增量同步去「发现」缺席（那正是 10-22 误删事故的根源）。
  // 所以 seq 只回答一个问题：**上次之后又多了哪些？**
  app.get("/api/messages/:userId", async (req, res) => {
    if (!(await verifyUserIdentity(req, res, req.params.userId, "读取聊天记录"))) return;
    // 拉取类型诊断：`(full)` = 全量（首次登录 / 换机），数字 = 增量游标。
    //
    // 为什么值得留这一行：增量拉取到底有没有生效，**从服务端只能看这个参数**。
    // 2026-10-23 排查时正是靠它先确认了「App 启动 6 分钟一次请求都没发」，
    // 否则只能对着客户端代码猜。
    //
    // ⚠️ 2026-11-18：改成 `logPoll` 节流。它和 SESS-PULL / DEL-SIG 一样是
    // App 每 12 秒轮询一次打出来的，三条合计占日志 86%（1.5 MB / 19471 行）。
    // 信息一点没少，只是同一来源每分钟最多一条 —— 排查时依然看得出「它在不在拉」。
    logPoll(
      `msg-pull:${req.params.userId}`,
      `[MSG-PULL] user=${req.params.userId} afterSeq=${String((req.query.afterSeq as string | undefined) ?? "(full)")}`,
    );
    try {
      const allMessages = await loadMessages();
      const userMsgs = (allMessages[req.params.userId] || []).filter(
        (m: any) => m && m.id && m.sessionId && m.sessionId.toString().trim() !== ''
      );
      const rawAfter = String((req.query.afterSeq as string | undefined) ?? "").trim();
      // 当前总条数：全量与增量都下发。
      //
      // 客户端用它判断「seq 是不是回退过」（删消息会让 seq = 下标+1 缩短）：
      // total < 本地游标 就说明游标跑到前面去了，需要重置成全量重拉。
      // 以前只加在增量分支里：全量时拿不到这个头不影响功能，但将来谁想在全量
      // 路径上也做一次校验就会踩空 —— 干脆两条路都给。
      res.setHeader("X-Msg-Total", String(userMsgs.length));
      if (rawAfter === "") {
        // 全量：每条带上 seq，客户端据此记住「我拿到第几个」
        res.json(userMsgs.map((m: any, i: number) => ({ ...m, seq: i + 1 })));
        return;
      }
      const afterSeq = Number(rawAfter);
      // 非数字 / 负数一律拒绝：静默当成 0 会让客户端误以为"全都拿过了"
      if (!Number.isFinite(afterSeq) || afterSeq < 0) {
        res.status(400).json({ error: "Invalid afterSeq" });
        return;
      }
      // ⚠️ seq 是「数组下标 + 1」，所以**删消息会让它回退**。
      //
      // 而客户端游标只增不减：用户删光消息后数组从 210 条缩到 4 条，seq 变成
      // 1~4，可客户端还记着 212 —— 于是 afterSeq=212 永远过滤掉所有消息，
      // 表现就是「另一端新建会话、发了消息，这台机器只看得到空会话，消息永远不来」
      // （2026-10-23 23:5x 实测：手机 lastSyncedSeq=212，云端只有 4 条）。
      //
      // 这里把「当前总条数」额外下发（响应头，不破坏数组返回体），客户端发现
      // total < 自己的游标就知道 seq 回退过，把游标重置成 0 重新全量拉一次。
      // （响应头已在函数上方统一设过，这里不再重复。）
      res.json(
        userMsgs
          .map((m: any, i: number) => ({ ...m, seq: i + 1 }))
          .filter((m: any) => m.seq > afterSeq),
      );
    } catch (error) {
      res.status(500).json({ error: "Failed to load messages" });
    }
  });

  // 查询一条归属当前账号的消息是否进入过 Agent 派发点。
  // 凭证只由 verifyUserIdentity() 从 x-client-session-id 校验；路径 userId 仅用于定位资源。
  app.get("/api/agent/dispatch-status/:userId/:messageId", async (req, res) => {
    const userId = String(req.params.userId || "").trim();
    const messageId = String(req.params.messageId || "").trim();
    if (!(await verifyUserIdentity(req, res, userId, "查询 Agent 派发状态"))) return;

    try {
      const allMessages = await loadMessages();
      const ownsMessage = (allMessages[userId] || []).some(
        (message: any) => message && String(message.id ?? "") === messageId,
      );
      const generationKey = `${userId}_${messageId}`;
      const ownsActiveGeneration = activeGenerations.has(generationKey);

      // 查别人的 id 或不存在的消息都按 false 返回，绝不从全局消息表推断归属。
      if (!ownsMessage && !ownsActiveGeneration) {
        return res.json({ dispatched: false });
      }

      // 失败的 POST 可能在服务端已接收、但尚未走到派发点时触发查询。
      // 等当前生成收尾或进入派发点；仍未结算就回 503，让客户端 fail closed。
      //
      // ⚠️ 这个等待必须明显小于客户端的 receiveTimeout（12 秒），否则超时永远发生在
      // 客户端、请求根本收不到响应。生产链路是 手机 → frp（美国）→ 本机，
      // 实测单程约 2 秒，按原来的 10 秒必然超时（2026-11-26 22:52 真机踩到）。
      // 3 秒足够覆盖「刚接收、还没走到派发点」这个窗口；缩短的代价只是更容易回
      // 503 → 客户端 fail closed，方向是安全的（宁可少给重试，不能误给）。
      const deadline = Date.now() + 3_000;
      while (
        !dispatchedAgentMessages.has(messageId) &&
        activeGenerations.has(generationKey) &&
        Date.now() < deadline
      ) {
        await new Promise((resolve) => setTimeout(resolve, 25));
      }
      if (
        !dispatchedAgentMessages.has(messageId) &&
        activeGenerations.has(generationKey)
      ) {
        return res.status(503).json({ error: "Agent dispatch status is still pending" });
      }

      return res.json({ dispatched: dispatchedAgentMessages.has(messageId) });
    } catch (error) {
      console.error("Agent dispatch status lookup error:", error);
      return res.status(500).json({ error: "Failed to load Agent dispatch status" });
    }
  });

  app.post("/api/sync-messages", async (req, res) => {
    const { userId, messages } = req.body;
    if (!(await verifyUserIdentity(req, res, userId, "写入消息"))) return;
    try {
      await withFileLock(MESSAGES_FILE, async () => {
        const allMessages = await loadMessages();
        if (!allMessages[userId]) allMessages[userId] = [];
        // Only accept messages with a valid sessionId
        const validIncoming = (messages || []).filter(
          (m: any) => m && m.id && m.sessionId && m.sessionId.toString().trim() !== ''
            // 2026-12-23：DSH 会话消息不存中继（只同步目录，消息由桥接实时转发 / 按需取）。
            && !m.sessionId.toString().trim().startsWith('dsh:')
        );
        const newMessages = [...allMessages[userId], ...validIncoming];
        const uniqueMessages = Array.from(new Map(newMessages.map(m => [m.id, m])).values())
          .filter((m: any) => m && m.id && m.sessionId && m.sessionId.toString().trim() !== '');
        allMessages[userId] = uniqueMessages;
        await saveMessages(allMessages);
      });
      res.json({ success: true });
    } catch (error) {
      console.error("Sync messages error:", error);
      res.status(500).json({ error: "Failed to sync messages" });
    }
  });

  // ==================== 会话元数据（标题 / 创建时间 / 摘要） ====================
  // 与消息分开存：消息是"说了什么"，会话是"这条对话叫什么、什么时候建的"。
  // 客户端必须先拉会话表再拉消息 —— 空会话（还没发过消息）只有会话表里才有。

  app.get("/api/sessions/:userId", async (req, res) => {
    if (!(await verifyUserIdentity(req, res, req.params.userId, "读取会话列表"))) return;
    // 会话表拉取诊断：和 [MSG-PULL] 配对看，才能分清"另一端没拉"还是"拉了但没采用"。
    logPoll(`sess-pull:${req.params.userId}`, `[SESS-PULL] user=${req.params.userId}`);
    try {
      const allSessions = await loadSessions();
      const list = (allSessions[req.params.userId] || []).filter(
        (s: any) => s && typeof s.id === "string" && s.id.trim() !== ""
      );
      res.json(list);
    } catch (error) {
      res.status(500).json({ error: "Failed to load sessions" });
    }
  });

  app.post("/api/sync-sessions", async (req, res) => {
    const { userId, sessions } = req.body;
    if (!(await verifyUserIdentity(req, res, userId, "写入会话列表"))) return;
    try {
      await withFileLock(SESSIONS_FILE, async () => {
        const allSessions = await loadSessions();
        if (!allSessions[userId]) allSessions[userId] = [];
        const incoming = (sessions || []).filter(
          (s: any) => s && typeof s.id === "string" && s.id.trim() !== ""
        );
        // 同 id 按 updatedAt 取新（"最后写入者赢"）。
        // 必须做这个比较：否则一台设备拿着旧的本地副本回推，就会把另一台设备
        // 刚改好的标题盖回去 —— 表现成"改名会自己弹回旧名字"。
        const byId = new Map<string, any>();
        for (const s of allSessions[userId]) {
          if (s && typeof s.id === "string" && s.id.trim() !== "") byId.set(s.id, s);
        }
        for (const s of incoming) {
          const prev = byId.get(s.id);
          if (!prev) {
            byId.set(s.id, s);
            continue;
          }
          const prevAt = Date.parse(prev.updatedAt || "") || 0;
          const nextAt = Date.parse(s.updatedAt || "") || 0;
          if (nextAt >= prevAt) {
            const merged = { ...prev, ...s };
            // 旧客户端推上来的会话不带 archived：保留中继里已有的归档状态（归档以电脑端 DSH 为准）。
            if (s.archived === undefined) merged.archived = prev.archived === true;
            byId.set(s.id, merged);
          }
        }
        allSessions[userId] = Array.from(byId.values());
        await saveSessions(allSessions);
      });
      // 通知这个账号的其它设备："会话表变了，来对一次账"。
      //
      // 不加这一句时，另一台只能靠 12 秒一次的轮询发现新建/改名 —— 用户看到的是
      // "我在这边建了会话，那边要过一会儿才出现"，而期间任何一次对账失败都会让它
      // 更晚。这里只发一个**信号**（不带数据）：真正的合并逻辑仍然只在客户端，
      // 避免两端各写一套"谁覆盖谁"的规则。
      //
      // `io.to(user_<id>)` 会被推送通道的包装层镜像到 /ws/app，所以手机/电脑都能收到。
      // 发起方自己也会收到，但它收到后只是再对一次账，不会产生新的写入 → 不会自激。
      io.to(`user_${userId}`).emit("sessions_updated", { userId });
      res.json({ success: true });
    } catch (error) {
      console.error("Sync sessions error:", error);
      res.status(500).json({ error: "Failed to sync sessions" });
    }
  });

  app.post("/api/delete-message", async (req, res) => {
    const { userId, messageId } = req.body;
    if (!userId || !messageId) {
      return res.status(400).json({ error: "Missing userId or messageId" });
    }
    if (!(await verifyUserIdentity(req, res, userId, "删除消息"))) return;
    try {
      await withFileLock(MESSAGES_FILE, async () => {
        const allMessages = await loadMessages();
        if (allMessages[userId]) {
          allMessages[userId] = allMessages[userId].filter((m: any) => m.id !== messageId);
          await saveMessages(allMessages);
        }
      });
      io.to(`user_${userId}`).emit("message_deleted", messageId);
      // 与删会话同理：广播之外再落一条信号，让"当时不在线"的另一端也能收敛。
      await appendDeletionSignal(userId, String(messageId).trim(), "message");
      // #17：消息删了以后，没被任何存活消息引用的原图交给标记清除（有 24h 宽限）
      void sweepUnreferencedOriginals();
      res.json({ success: true });
    } catch (error) {
      console.error("Delete message error:", error);
      res.status(500).json({ error: "Failed to delete message" });
    }
  });

  app.post("/api/delete-session", async (req, res) => {
    const { userId, sessionId } = req.body;
    const cleanSessionId = (sessionId || "").toString().trim();
    if (!userId || !cleanSessionId) {
      return res.status(400).json({ error: "Missing userId or sessionId" });
    }
    if (!(await verifyUserIdentity(req, res, userId, "删除会话"))) return;
    try {
      await withFileLock(MESSAGES_FILE, async () => {
        const allMessages = await loadMessages();
        if (allMessages[userId]) {
          allMessages[userId] = allMessages[userId].filter(
            (m: any) => m && m.sessionId && m.sessionId.toString().trim() !== cleanSessionId
          );
          await saveMessages(allMessages);
        }
      });
      // 会话元数据必须一起删：只删消息的话，另一台设备下次拉会话表还能看到它，
      // 于是"删掉的会话过一会儿又冒回来了"，且是个点进去空空如也的空壳。
      await withFileLock(SESSIONS_FILE, async () => {
        const allSessions = await loadSessions();
        if (allSessions[userId]) {
          allSessions[userId] = allSessions[userId].filter(
            (s: any) => !(s && s.id && s.id.toString().trim() === cleanSessionId)
          );
          await saveSessions(allSessions);
        }
      });
      // Broadcast session deletion to all connected devices of this user
      io.to(`user_${userId}`).emit("session_deleted", { sessionId: cleanSessionId });
      io.emit("session_deleted", { userId, sessionId: cleanSessionId });
      // **删除信号**（不依赖 WebSocket 的那条路）
      //
      // 广播只在对方"此刻正好连着"时才有效 —— 实测手机的推送通道可能连续几十分钟
      // 连不上（22:07 断开后 44 分钟没重连），于是删除永远传不过去；而另一端对账时
      // 又因为"云端缺席 ≠ 被删了"这条保险而不敢删，最后变成"删了又自己补回来"。
      //
      // 所以除广播外再落一条信号：另一端每轮同步多拉一次这个清单（几十字节），
      // 看到自己有的 id 就删本地。重复拉到是幂等的，信号 7 天后清理，
      // 不需要 ACK 也不需要墓碑参与会话表合并。
      await appendDeletionSignal(userId, cleanSessionId, "session");
      // #17：会话连带的消息删完后，回收没人引用的原图
      void sweepUnreferencedOriginals();
      res.json({ success: true });
    } catch (error) {
      console.error("Delete session error:", error);
      res.status(500).json({ error: "Failed to delete session" });
    }
  });

  /**
   * 拉删除信号清单。
   *
   * 客户端每轮同步（12 秒一次）多拉这个，看到自己有的 id 就删本地 —— 这样
   * 即使推送通道一直断着，删除也会在下一轮轮询里收敛。返回体很小（通常几条）。
   *
   * `since` 可选：只返回该时间戳之后的信号，客户端可以记住上次拉到的位置。
   * 不传就全给（7 天内的），重复处理是幂等的。
   */
  app.get("/api/deletion-signals/:userId", async (req, res) => {
    const userId = (req.params.userId || "").trim();
    if (!(await verifyUserIdentity(req, res, userId, "读取删除信号"))) return;
    try {
      const all = await readStore(DELETION_SIGNALS_FILE, {});
      const now = Date.now();
      const sinceRaw = parseInt(String(req.query.since ?? ""), 10);
      const since = Number.isFinite(sinceRaw) ? sinceRaw : 0;
      const list = (all[userId] || []).filter(
        (s: any) =>
          s &&
          typeof s.deletedAt === "number" &&
          now - s.deletedAt < DELETION_SIGNAL_TTL_MS &&
          s.deletedAt > since &&
          // 2026-12-23：旧架构给 dsh: 会话留下的删除信号不再下发 —— DSH 镜像会话只归档不删除，
          // 电脑端删掉的 DSH 会话由目录对账发 session_deleted；留着旧信号会让手机永远把该会话当待删。
          !(s.kind === "session" && typeof s.id === "string" && s.id.startsWith("dsh:")),
      );
      res.json(list);
      logPoll(`del-sig:${userId}`, `[DEL-SIG] user=${userId} 下发 ${list.length} 条删除信号（since=${since}）`);
    } catch (error) {
      console.error("Load deletion signals error:", error);
      res.status(500).json({ error: "Failed to load deletion signals" });
    }
  });

  // REST API for active session IDs of a user
  app.get("/api/active-sessions/:userId", async (req, res) => {    if (!(await verifyUserIdentity(req, res, req.params.userId, "读取会话编号"))) return;
    try {
      const allMessages = await loadMessages();
      const userMessages = allMessages[req.params.userId] || [];
      const sessionIds = Array.from(new Set(userMessages.map((m: any) => m.sessionId).filter(Boolean)));
      res.json({ sessionIds });
    } catch (error) {
      res.status(500).json({ error: "Failed to load active sessions" });
    }
  });

  // Server-side Background Chat Generation (Persists even if client is closed/killed)
  app.post("/api/chat/generate", async (req, res) => {
    const { userId, assistantMessageId, messages, settings, images } = req.body;
    if (!assistantMessageId || !Array.isArray(messages)) {
      return res.status(400).json({ error: "Invalid parameters" });
    }
    /**
     * ⚠️ 2026-11-17 安全加固（审计 #42 ⑥）── 无鉴权 + SSRF
     *
     * 原来这里**不做任何身份校验**：`userId` 直接取自请求体、取不到就当 `guest`。
     * 两个后果：
     *   ① 未登录的任意人能让服务端起一轮"服务端生成"（白嫖算力与出口带宽）；
     *   ② `settings.apiEndpoint` **完全由请求方指定**，服务端会照着它去
     *      `fetch(<endpoint>/chat/completions)` —— 这是标准 SSRF，
     *      可以打内网、打云元数据（`169.254.169.254`）。
     *
     * 这里做两层：身份必须真实（拒绝方向），地址必须过 `ssrfViolation`
     * （与 ASR 代理同一套判据：只放行 http/https、内网/回环/链路本地一律拒、
     * 私有地址只能用 `ASR_ALLOWED_HOSTS` 显式声明）。
     */
    const claimedUserId = String(userId || "").trim();
    if (!claimedUserId || claimedUserId === "guest") {
      return res.status(401).json({ error: "缺少 userId" });
    }
    if (!(await verifyUserIdentity(req, res, claimedUserId, "服务端生成"))) return;
    // E2E：agentMode 会向桥接下 run_agent 指令，必须带 App 的签名信封（旧版 App → 426 CLIENT_TOO_OLD）
    let e2e: any = null;
    if (settings?.agentMode === true) {
      e2e = requireCommandE2e(req, res);
      if (!e2e) return;
    }
    const endpointToCheck = String(settings?.apiEndpoint || "").trim();
    if (endpointToCheck) {
      const ssrfReason = await ssrfViolation(endpointToCheck);
      if (ssrfReason) {
        console.warn(`\x1b[31m[Security] chat/generate 的 apiEndpoint 被 SSRF 规则拒绝: ${ssrfReason}（user=${claimedUserId}）\x1b[0m`);
        return res.status(400).json({ error: `API 地址不被允许：${ssrfReason}`, code: "INVALID_API_ENDPOINT" });
      }
    }
    
    // Start asynchronous generation in the background
    runServerSideGeneration({
      userId: userId || "guest",
      assistantMessageId,
      messages,
      settings: settings || {},
      images,
      io,
      e2e,
    }).catch(err => {
      console.error("[Background Gen Worker] Uncaught error:", err);
    });

    res.json({ success: true, messageId: assistantMessageId, status: "generating" });
  });

  /**
   * 打断 / 停止当前这一轮生成。
   *
   * 插话发送与"停止生成"都走这里。要点：
   * · 掐断思考 API 的流（abortController）；
   * · 若这一轮还在等本地 Agent 执行，同时把 Agent 宿主那一轮也中止 ——
   *   此前 App 的"停止"只断开了自己的 SSE，电脑上的宿主还在继续跑，
   *   跑完的结果过一会儿又同步回来（"诈尸"）；
   * · 标记 cancelledByUser，让收尾逻辑保留已生成的部分并标成"已打断"。
   */
  app.post("/api/chat/cancel", async (req, res) => {
    try {
      const userId = ((req.body?.userId as string) || "").trim();
      const assistantMessageId = ((req.body?.assistantMessageId as string) || "").trim();
      const sessionId = ((req.body?.sessionId as string) || "").trim();
      if (!userId || userId === "guest") {
        return res.status(401).json({ success: false, error: "缺少 userId" });
      }
      /**
       * ⚠️ 2026-11-17 安全加固（审计 #42 ㉕）── 越权打断
       *
       * 原来只校验「userId 非空、不是 guest」，**没有验证请求方是否真的登录着
       * 这个账号**。于是知道别人的 userId（数字 id / 用户名都是公开可猜的）
       * 就能把对方正在生成的那一轮掐掉 —— 一个零成本的 DoS，症状还是
       * 「AI 突然不回了」，完全看不出是被人打断的。
       *
       * 加统一身份校验。App 侧这个请求走 ``sync_service`` 的 ``_dio``，
       * 拦截器统一带 ``x-user-id`` + ``x-client-session-id``，所以正常路径不受影响。
       */
      if (!(await verifyUserIdentity(req, res, userId, "终止生成"))) return;

      let gen: ActiveGeneration | undefined;
      if (assistantMessageId) gen = activeGenerations.get(`${userId}_${assistantMessageId}`);
      if (!gen && sessionId) gen = findActiveGenerationBySession(userId, sessionId);
      if (!gen) {
        // ⚠️ 内存里没有这一轮（中继重启过 / 任务已自行结束），但云端可能还留着一条
        // status=generating 的空占位。用户点「终止」时如果什么都不做，那条占位就永远
        // 卡在「生成中」：客户端不允许跳过 generating 推进游标，于是每次增量拉取都会
        // 重新拿到它 —— 另一端（以及重开 App）会一直挂着一个**空白气泡**。
        // 所以这里兜底：按 assistantMessageId 把云端残留收尾成「已中断」。
        if (assistantMessageId) {
          const stale = await findMessageById(userId, assistantMessageId);
          if (stale && String(stale.status ?? "") === "generating") {
            const keep = String(stale.content ?? "");
            const settled = {
              ...stale,
              content: keep || "（这条回复已中断）",
              status: "cancelled",
              timestamp: new Date().toISOString(),
            };
            await upsertMessage(userId, settled);
            io.to(`user_${userId}`).emit("chat_completed", {
              messageId: assistantMessageId,
              content: settled.content,
              interrupted: true,
              isAgentMode: settled.isAgentMode === true,
              ...(settled.agentExecution ? { agentExecution: settled.agentExecution } : {}),
            });
            console.log(`[Chat] 收尾残留占位 ${assistantMessageId}（内存里已无这一轮）`);
            return res.json({ success: true, cancelled: true, note: "已收尾残留的生成占位" });
          }
        }
        return res.json({ success: true, cancelled: false, note: "当前没有进行中的生成" });
      }

      gen.cancelledByUser = true;
      gen.status = 'cancelled';
      try {
        gen.abortController.abort();
      } catch {}

      // 同时中止本地 Agent 那一轮（如果还在执行阶段）
      let agentCancelled = false;
      const cancelE2e = req.body?.e2e;
      const cancelE2eErr = e2eValidateCommandEnvelope(cancelE2e);
      for (const [taskId, pending] of pendingAgentTasks.entries()) {
        if (pending.assistantMessageId !== gen.assistantMessageId) continue;
        const targetToken = pending.token;
        const agent = targetToken ? connectedAgents.get(targetToken) : undefined;
        if (agent?.ws && agent.ws.readyState === 1) {
          // E2E：打断本地 Agent 也是一条指令，必须带 App 的签名信封（旧版 App 强制升级）
          if (cancelE2eErr) {
            return res.status(426).json({
              success: false,
              code: cancelE2eErr === "E2E_REQUIRED" ? "CLIENT_TOO_OLD" : "E2E_INVALID",
              e2e: cancelE2eErr,
              error: cancelE2eErr === "E2E_REQUIRED"
                ? "当前 App 版本过旧：已启用端到端签名校验，请升级 App 后重试"
                : `指令签名信封无效（${cancelE2eErr}），请重新配对或升级 App`,
            });
          }
          try {
            agent.ws.send(JSON.stringify(e2eAttachCommand({ type: "cancel_task", taskId }, cancelE2e)));
            agentCancelled = true;
          } catch {}
        }
        clearTimeout(pending.timeoutId);
        pendingAgentTasks.delete(taskId);
        pending.resolve({ success: false, output: "任务已被用户打断。", steps: ["⏹ 已打断本地执行"] });
      }

      console.log(
        `[Chat] 用户打断生成 ${gen.assistantMessageId}（阶段 ${gen.phase ?? "unknown"}）` +
          (agentCancelled ? "，并已通知本地 Agent 宿主中止执行" : ""),
      );
      io.to(`user_${userId}`).emit("chat_cancelled", { messageId: gen.assistantMessageId });
      res.json({ success: true, cancelled: true, agentCancelled, phase: gen.phase ?? null });
    } catch (err: any) {
      res.status(500).json({ success: false, error: err?.message || "打断失败" });
    }
  });

  // Server-side SSE Chat Stream (Streams Agent Execution & Final LLM Tokens in Realtime)
  app.post("/api/chat/stream", async (req, res) => {
    const { userId = "guest", assistantMessageId, messages, settings, images } = req.body;
    if (!assistantMessageId || !Array.isArray(messages)) {
      return res.status(400).json({ error: "Invalid parameters" });
    }
    // 同 ⑥：身份 + 目标地址两道（见 chat/generate 处的长注释）
    const claimedStreamUser = String(userId || "").trim();
    if (!claimedStreamUser || claimedStreamUser === "guest") {
      return res.status(401).json({ error: "缺少 userId" });
    }
    if (!(await verifyUserIdentity(req, res, claimedStreamUser, "流式生成"))) return;
    // E2E：agentMode 会向桥接下 run_agent 指令，必须带 App 的签名信封（旧版 App → 426 CLIENT_TOO_OLD）
    let e2e: any = null;
    if (settings?.agentMode === true) {
      e2e = requireCommandE2e(req, res);
      if (!e2e) return;
    }
    const streamEndpoint = String(settings?.apiEndpoint || "").trim();
    if (streamEndpoint) {
      const ssrfReason = await ssrfViolation(streamEndpoint);
      if (ssrfReason) {
        console.warn(`\x1b[31m[Security] chat/stream 的 apiEndpoint 被 SSRF 规则拒绝: ${ssrfReason}（user=${claimedStreamUser}）\x1b[0m`);
        return res.status(400).json({ error: `API 地址不被允许：${ssrfReason}`, code: "INVALID_API_ENDPOINT" });
      }
    }

    res.setHeader("Content-Type", "text/event-stream; charset=utf-8");
    res.setHeader("Cache-Control", "no-cache, no-transform");
    res.setHeader("Connection", "keep-alive");
    res.setHeader("X-Accel-Buffering", "no");
    res.flushHeaders?.();

    let isClosed = false;
    const sendEvent = (event: string, data: any) => {
      if (isClosed) return;
      try {
        res.write(`event: ${event}\ndata: ${JSON.stringify(data)}\n\n`);
        (res as any).flush?.();
      } catch {}
    };

    // SSE 心跳：Agent 任务在电脑上可能要跑几十秒到几分钟，期间可能长时间没有
    // 任何事件。客户端 Dio 的 receiveTimeout、以及中间的 Nginx/Cloudflare 都会
    // 把"静默"的连接掐断 —— 手机上报的「The request took longer than 0:00:15
    // to receive data」正是这么来的。每 10 秒发一个 SSE 注释行保活。
    const heartbeat = setInterval(() => {
      if (isClosed) return;
      try {
        res.write(`: ping ${Date.now()}\n\n`);
        (res as any).flush?.();
      } catch {}
    }, 10000);

    const chunkHandler = (data: any) => {
      if (data.messageId === assistantMessageId) {
        sendEvent("chunk", {
          content: data.chunk,
          reasoning: data.reasoningChunk,
          fullContent: data.fullContent,
          fullReasoning: data.fullReasoning,
        });
      }
    };

    const stepHandler = (data: any) => {
      // detail = 完整工具参数（摘要之外的原文）；kind = thinking/action/result/note；
      // tool = 工具名；status = success/error；callId = 调用与结果精确配对用
      sendEvent("step", {
        step: data.step,
        taskId: data.taskId,
        detail: data.detail,
        kind: data.kind,
        tool: data.tool,
        status: data.status,
        callId: data.callId,
        // E2E：桥接签名过的 agent_step 原始消息（App 验签用；中继只透传）
        ...(data.bridgeMsg ? { bridgeMsg: data.bridgeMsg } : {}),
      });
    };

    /**
     * 宿主这一轮正在产出的**正文**（assistant 的 text 块），实时透给 App。
     *
     * 以前正文只在整轮结束时才回传（`agent_result.output` → 润色 → done），于是
     * 「宿主在等用户拍板」的这段时间里，App 上只有思考与工具步骤、看不到 Agent
     * 说的任何一句话（用户实测反馈："没有展示你给我发的内容"）。桥接现在把
     * harness 的 content 增量单独上报，这里按 chunk 发给客户端 —— 客户端本来就会
     * 把 content 追加到气泡上，最终 done 仍会用完整版本覆盖。
     */
    const contentHandler = (data: any) => {
      if (data.messageId === assistantMessageId && data.content) {
        sendEvent("chunk", {
          content: String(data.content),
          ...(data.bridgeMsg ? { bridgeMsg: data.bridgeMsg } : {}),
        });
      }
    };

    const taskStartedHandler = (data: any) => {
      if (data.messageId === assistantMessageId) {
        sendEvent("agent_started", { initialStep: data.initialStep, taskId: data.taskId });
      }
    };

    const phaseHandler = (data: any) => {
      sendEvent("phase", { phase: data.phase });
    };

    // 宿主在本地执行时可能要用户拍板（越权操作确认等）。服务端把它通过 SSE
    // 送到 App，用户在 App 上点了之后走 /api/agent/approve 回传 —— 之前这条
    // 通知只走 socket.io，而 App 没有 socket.io 客户端，所以只有宿主自己弹窗。
    const approvalHandler = (data: any) => {
      sendEvent("approval", {
        taskId: data.taskId,
        approval: data.approval,
        ...(data.bridgeMsg ? { bridgeMsg: data.bridgeMsg } : {}),
      });
    };

    // 选择框（ask_user_question）：同样走 SSE 送一份，App 在流式接收时能立刻弹卡片
    const questionHandler = (data: any) => {
      sendEvent("question", {
        questionId: data.questionId,
        questions: data.questions,
        ...(data.bridgeMsg ? { bridgeMsg: data.bridgeMsg } : {}),
      });
    };

    const taskFinishedHandler = (data: any) => {
      if (data.messageId === assistantMessageId) {
        sendEvent("agent_finished", {
          result: data.result,
          taskId: data.taskId,
          ...(data.bridgeMsg ? { bridgeMsg: data.bridgeMsg } : {}),
        });
      }
    };

    const completedHandler = (data: any) => {
      if (data.messageId === assistantMessageId) {
        sendEvent("done", {
          fullContent: data.content,
          fullReasoning: data.reasoningContent,
          agentExecution: data.agentExecution,
          // 润色后的回答是另一条消息（另一个消息框）：交给客户端新建/收尾
          answerMessageId: data.answerMessageId,
          answerContent: data.answerContent,
          // 被用户插话/停止打断时告知客户端：保留已生成的部分，不要当成失败
          interrupted: data.interrupted === true,
          // E2E：桥接签名的 agent_result 原始消息（App 验签后采信 agentExecution / 正文）
          ...(data.bridgeMsg ? { bridgeMsg: data.bridgeMsg } : {}),
        });
        cleanup();
        if (!isClosed) {
          isClosed = true;
          res.end();
        }
      }
    };

    const errorHandler = (data: any) => {
      if (data.messageId === assistantMessageId) {
        sendEvent("error", { error: data.error });
        cleanup();
        if (!isClosed) {
          isClosed = true;
          res.end();
        }
      }
    };

    const cleanup = () => {
      clearInterval(heartbeat);
      generationEvents.off(`chunk_${assistantMessageId}`, chunkHandler);
      generationEvents.off(`step_${assistantMessageId}`, stepHandler);
      generationEvents.off(`content_${assistantMessageId}`, contentHandler);
      generationEvents.off(`task_started_${assistantMessageId}`, taskStartedHandler);
      generationEvents.off(`task_finished_${assistantMessageId}`, taskFinishedHandler);
      generationEvents.off(`phase_${assistantMessageId}`, phaseHandler);
      generationEvents.off(`approval_${assistantMessageId}`, approvalHandler);
      generationEvents.off(`question_${assistantMessageId}`, questionHandler);
      generationEvents.off(`completed_${assistantMessageId}`, completedHandler);
      generationEvents.off(`error_${assistantMessageId}`, errorHandler);
    };

    // 客户端断开要监听 **res** 而不是 req：
    // Node 14+ 的流在 'end' 之后会自动销毁并触发 'close'，而请求体被 body-parser
    // 读完就会 'end'。也就是说 req.on('close') 在这次请求刚开始就会被触发，
    // isClosed 立刻变 true，之后所有 sendEvent/心跳全部被静默丢弃 ——
    // 表现就是"SSE 一个字节都收不到"，手机端一直等到 Dio 的 receive timeout。
    res.on("close", () => {
      isClosed = true;
      cleanup();
    });

    generationEvents.on(`chunk_${assistantMessageId}`, chunkHandler);
    generationEvents.on(`step_${assistantMessageId}`, stepHandler);
    generationEvents.on(`content_${assistantMessageId}`, contentHandler);
    generationEvents.on(`task_started_${assistantMessageId}`, taskStartedHandler);
    generationEvents.on(`task_finished_${assistantMessageId}`, taskFinishedHandler);
    generationEvents.on(`phase_${assistantMessageId}`, phaseHandler);
    generationEvents.on(`approval_${assistantMessageId}`, approvalHandler);
    generationEvents.on(`question_${assistantMessageId}`, questionHandler);
    generationEvents.on(`completed_${assistantMessageId}`, completedHandler);
    generationEvents.on(`error_${assistantMessageId}`, errorHandler);

    // Trigger or connect to background generation
    runServerSideGeneration({
      userId,
      assistantMessageId,
      messages,
      settings: settings || {},
      images,
      io,
      e2e,
    }).catch((err) => {
      sendEvent("error", { error: err.message });
      cleanup();
      if (!isClosed) {
        isClosed = true;
        res.end();
      }
    });
  });

  // Settings API
  // ==================== Agent Token 归属校验（多租户安全） ====================
  // 历史问题：agent 接口只按 token 查表、且多处回退到 "default_agent_token"，
  // 导致「知道任意 token 即可控制他人电脑」。以下工具用于堵死该通道：
  // 1) 客户端字段名是 harnessToken，服务端曾误读 agentToken → 永远读空 → 全落默认 token；
  // 2) token 必须能归属到某个真实用户，否则拒绝；
  // 3) 所有带 token 的 App 侧请求都必须自报 userId 并通过归属校验。

  /**
   * 反查 token 归属者：优先取注册时记录的 owner，
   * 否则回落到用户设置反查并回填（兼容升级前已配对的存量用户）。
   */
  const resolveTokenOwnerUserId = async (token: string): Promise<string | undefined> => {
    const clean = (token || "").trim();
    if (!isPlausibleAgentToken(clean)) return undefined;

    const existing = connectedAgents.get(clean);
    if (existing?.ownerUserId) return existing.ownerUserId;

    try {
      const allSettings = await loadSettingsFile();
      for (const [userId, record] of Object.entries(allSettings || {})) {
        if (readUserAgentToken(record) === clean) {
          const agent = connectedAgents.get(clean);
          if (agent && !agent.ownerUserId) {
            agent.ownerUserId = userId;
            console.log(`\x1b[36m[Agent Hub] 已回填 token 归属: user=${userId}\x1b[0m`);
          }
          return userId;
        }
      }
    } catch (e) {
      console.error("[Agent Hub] 反查 token 归属失败:", e);
    }
    return undefined;
  };

  /**
   * App（人）侧接口的归属校验：必须自报 userId，且该 token 确实属于他。
   * 返回 undefined 表示通过；否则为应回给客户端的错误。
   */
  const verifyAgentOwnership = async (
    token: string,
    claimedUserId: string
  ): Promise<{ status: number; error: string } | undefined> => {
    const clean = (token || "").trim();
    const claimed = (claimedUserId || "").trim();

    if (!isPlausibleAgentToken(clean)) {
      return { status: 401, error: "无效的 Agent Token（不得为空或使用默认值）" };
    }
    if (!claimed) {
      return { status: 401, error: "缺少 userId，无法校验 Agent 归属" };
    }

    const owner = await resolveTokenOwnerUserId(clean);
    if (owner && owner !== claimed) {
      console.warn(`\x1b[31m[Security] 越权访问被拒绝: user=${claimed} 试图访问 owner=${owner} 的 Agent\x1b[0m`);
      return { status: 403, error: "该 Agent 不属于当前账号" };
    }
    if (!owner) {
      // 严格模式：token 必须能归属到某个真实用户。
      // 此前这里直接放行，导致任意"格式合法"的字符串都能注册成 Agent，
      // 而 App 拿着本账号真正的 token 永远查不到它（表现为"桥接已连接但手机显示离线"）。
      return { status: 403, error: "该 Agent Token 未绑定任何账号，请在 App 中重新配对" };
    }
    return undefined;
  };

  const sanitizeSettings = (settings: any) => {
    if (!settings || typeof settings !== "object") return settings;
    const sanitized = { ...settings };
    if ("apiKey" in sanitized) sanitized.apiKey = "";
    if ("asrApiKey" in sanitized) sanitized.asrApiKey = "";
    // ⚠️ 2026-11-17（审计 #42 ㉓）：ttsApiKey 漏了。
    // 同一族的三兄弟（apiKey / asrApiKey / accountPassword）都在清，唯独 TTS 这条
    // 会随 GET /api/settings 原样回给调用方。虽然 SECRET_FIELDS 会加密落盘，
    // 但「加密存储」和「不该下发」是两件事 —— 这个接口的语义就是给客户端一份脱敏视图。
    if ("ttsApiKey" in sanitized) sanitized.ttsApiKey = "";
    if ("accountPassword" in sanitized) sanitized.accountPassword = "";
    if ("password" in sanitized) sanitized.password = "";
    // isHarnessOnline 是**本机运行时事实**（这台设备此刻看不看得见桥接），不是用户设置。
    // 以前它跟着设置一起漫游：云端存着上一次推送时的旧值（实测生产库里恒为 false），
    // 各端回拉时会把本地"在线"打成"离线"，紧接着轮询又打回"在线" → 客户端判定
    // "电脑端刚上线" → 又自动拉一次电脑端目录。表现就是"App 时不时闪一下、
    // 自动刷新桥接目录"。这里直接不落云端，从源头断掉。
    if ("isHarnessOnline" in sanitized) delete sanitized.isHarnessOnline;
    if (Array.isArray(sanitized.apiEndpoints)) {
      sanitized.apiEndpoints = sanitized.apiEndpoints.map((ep: any) => {
        if (ep && typeof ep === "object") {
          return { ...ep, apiKey: "" };
        }
        return ep;
      });
    }
    return sanitized;
  };

  app.get("/api/settings/:userId", async (req, res) => {
    if (!(await verifyUserIdentity(req, res, req.params.userId, "读取设置"))) return;
    try {
      const allSettings = await loadSettingsFile();
      const payload = sanitizeSettings(allSettings[req.params.userId] || {});
      // clientSessionId 是单台设备本次登录的凭证，绝不能从云端回写：旧设备推上去的旧值
      // 会让刚登录的新设备下一次拉设置后拿旧 sid 发请求 → 401 FORCE_LOGOUT 自踢下线。
      // 读设置时一律返回「调用方这次校验通过的 sid」，不返回云端旧值。
      payload.clientSessionId = String(req.headers["x-client-session-id"] || "").trim();
      res.json(payload);
    } catch (error) {
      res.status(500).json({ error: "Failed to load settings" });
    }
  });

  /**
   * 取一张设置里的图片（聊天背景 / 用户头像 / AI 头像）。
   *
   * 2026-11-18 起设置里存的是引用 `media:v1:<hash>.<ext>` 而不是 base64，
   * 客户端拿到引用后**先查本地文件**，没有再走这个接口。
   *
   * ⚠️ 为什么按 userId 鉴权：文件名虽是内容哈希（猜不到），但「这个人的背景和头像
   * 长什么样」本身就是隐私 —— 不能因为名字猜不到就默认公开。
   *
   * ⚠️ 内容寻址所以可以强缓存：同一个文件名内容永远不变，客户端存一年都行。
   */
  app.get("/api/settings/media/:userId/:fileName", async (req, res) => {
    if (!(await verifyUserIdentity(req, res, req.params.userId, "读取设置图片"))) return;
    const fileName = String(req.params.fileName || "").trim();
    // 防路径穿越：只认 <hex>.<ext>
    if (!/^[a-f0-9]+\.[a-z0-9]+$/i.test(fileName)) {
      return res.status(400).json({ error: "invalid file name" });
    }
    const full = path.join(SETTINGS_MEDIA_DIR, fileName);
    if (!fsSync.existsSync(full)) {
      return res.status(404).json({ error: "not found" });
    }
    const ext = fileName.split(".").pop() ?? "bin";
    res.set("Content-Type", `image/${mediaMimeOf(ext)}`);
    res.set("Cache-Control", "private, max-age=31536000, immutable");
    res.sendFile(full);
  });

  // 2026-12-20：设置编辑锁（/api/settings-lock/acquire|release|:userId 与内存 Map）已删除。
  // 原先它防的是「整份 54 字段一起推、两端同时改互相覆盖」；现在客户端只推改过的字段
  // （字段级增量，服务端 POST /api/settings/:userId 按键合并），并加了「本地有未推送改动
  // 时不被云端拉取覆盖」的保护，不再需要设备互斥。旧版 App 进入设置页仍会请求这三个路径，
  // 所以要先让两端都装上删掉锁的新包，再部署这份删接口的中继。

  /**
   * 设置负载体积护栏（返回 true 表示已拒绝，调用方直接 return）。
   *
   * 图像字段是历史事故点：一张 6.14 MB 的 base64 头像让每次设置推送变成 6.6 MB
   * 上传，中继的设置写锁被长时间占住 —— 桥接注册的归属反查（要读 6.9 MB 设置文件）
   * 12 次重试全落空报 403、App 推送连续 2 分钟超时、SSE 被拖断（用户看到"连接中断"）。
   * App 侧已把图片压进预算（头像 128 KB / 背景 480 KB），这里再硬挡一道：
   * 超限明确报 413，而不是默默写进文件继续拖垮所有人。
   */
  const settingsPayloadGuard = (payload: any, userId: string, res: any): boolean => {
    let size = 0;
    try {
      size = Buffer.byteLength(JSON.stringify(payload ?? {}), "utf8");
    } catch {
      return false;
    }
    const limit = 2 * 1024 * 1024;
    if (size <= limit) return false;
    const mb = (size / 1024 / 1024).toFixed(2);
    console.warn(`[Settings] 拒绝过大的设置负载: user=${userId} size=${mb}MB`);
    res.status(413).json({
      error: `设置体积过大（${mb} MB，上限 2 MB）：请检查头像 / 聊天背景图片是否过大`,
      code: "SETTINGS_TOO_LARGE",
    });
    return true;
  };

  app.post("/api/settings/:userId", async (req, res) => {
    const userId = (req.params.userId || "").trim();
    if (!userId || userId === 'guest') {
      return res.json({ success: true, message: "Guest settings ignored" });
    }
    if (!(await verifyUserIdentity(req, res, userId, "写入设置"))) return;
    if (settingsPayloadGuard(req.body, userId, res)) return;
    const newSettings = sanitizeSettings(req.body || {});
    // 同上：clientSessionId 只属于本机，不写入云端。
    delete (newSettings as any).clientSessionId;
    // 服务端时间戳 = 这份设置的「第几版」。用**服务端**时间而不是客户端传来的：
    // 两台设备时钟可能差几分钟，用它裁决"谁新"会错；服务端只有一个时钟。
    // 客户端把返回的值记下来，下次拉取时比自己这份新才覆盖。
    newSettings.settingsUpdatedAt = Date.now();
    try {
      await withFileLock(SETTINGS_FILE, async () => {
        const allSettings = await loadSettingsFile();
        allSettings[userId] = { ...(allSettings[userId] || {}), ...newSettings };
        // 老数据里可能残留过这个字段（它是运行时状态，不该上云），保存时顺手清掉：
        // 只靠 sanitizeSettings 的话，合并语义会让历史值一直留在文件里。
        if (allSettings[userId]) {
          delete allSettings[userId].isHarnessOnline;
          delete allSettings[userId].clientSessionId;
        }
        await saveSettingsFile(allSettings);
      });
      io.to(`user_${userId}`).emit("settings_updated", newSettings);
      // 记下版本：其他设备的会话轮询拿到后会主动拉一次，实现运行中的双端同步
      bumpSettingsRevision(userId, (req.headers["x-client-session-id"] as string) || "");
      res.json({ success: true, data: { ...newSettings, clientSessionId: String(req.headers["x-client-session-id"] || "").trim() } });
    } catch (error) {
      console.error("Failed to save user settings:", error);
      res.status(500).json({ error: "Failed to save settings" });
    }
  });

  app.post("/api/sync-settings", async (req, res) => {
    const { userId, settings } = req.body || {};
    const cleanUserId = (userId || "").trim();
    if (!cleanUserId || cleanUserId === 'guest') {
      return res.json({ success: true, message: "Guest settings ignored" });
    }
    if (!(await verifyUserIdentity(req, res, cleanUserId, "同步设置"))) return;
    if (settingsPayloadGuard(settings, cleanUserId, res)) return;
    const cleanSettings = sanitizeSettings(settings || {});
    // clientSessionId 是单设备登录凭证，绝不入云（同 /api/settings）。
    delete (cleanSettings as any).clientSessionId;
    try {
      await withFileLock(SETTINGS_FILE, async () => {
        const allSettings = await loadSettingsFile();
        allSettings[cleanUserId] = { ...(allSettings[cleanUserId] || {}), ...cleanSettings };
        if (allSettings[cleanUserId]) {
          delete allSettings[cleanUserId].isHarnessOnline;
          delete allSettings[cleanUserId].clientSessionId;
        }
        await saveSettingsFile(allSettings);
      });

      // 确保该用户有一条服务端签发的 Agent Token（token 唯一真源）。
      // 兼容顺序：设置里已有 → 复用；本次同步带来了 → 采纳；都没有 → 生成。
      const issuedToken = await resolveOrCreateUserAgentToken(
        cleanUserId,
        readUserAgentToken(cleanSettings)
      );

      io.to(`user_${cleanUserId}`).emit("settings_updated", cleanSettings);
      bumpSettingsRevision(cleanUserId, (req.headers["x-client-session-id"] as string) || "");
      res.json({ success: true, ...(issuedToken ? { harnessToken: issuedToken } : {}) });
    } catch (error) {
      console.error("Failed to sync settings:", error);
      res.status(500).json({ error: "Failed to sync settings" });
    }
  });

  // 获取服务端维护的全部模型上下文上限列表
  app.get("/api/model-limits", async (req, res) => {
    try {
      await ensureModelLimitsInitialized();
      const limits = await readStore(MODEL_LIMITS_FILE, {});
      res.json({ success: true, limits });
    } catch (error) {
      console.error("Failed to read model limits:", error);
      res.status(500).json({ error: "Failed to read model limits", limits: {} });
    }
  });

  // 更新/维护服务端模型上下文上限列表 (支持在线直接修改或后台写入)
  app.post("/api/model-limits", async (req, res) => {
    try {
      /**
       * ⚠️ 2026-11-17 安全加固（审计 #42 ⑮）── 无鉴权可覆盖全局配置
       *
       * 原实现**没有任何校验**：任何人在公网 POST 一个 `{limits:{...}}`
       * 就能把整张模型上下文上限表覆盖掉 —— 下一次请求所有用户的
       * 上下文预算都按攻击者的值算（填 1 会让所有人的会话被疯狂压缩，
       * 填 99999999 会让人一直撞 CONTEXT_WINDOW_EXCEEDED）。
       *
       * 已核实 **App 只调 GET**（`sync_service.fetchModelLimits`），
       * 从不调 POST —— 这是个纯运维接口。
       *
       * 所以改成「运维密钥」：请求头 `x-admin-secret` 必须等于
       * 环境变量 `ADMIN_SECRET`。**没配 ADMIN_SECRET 时一律 403** ——
       * 安全默认是拒绝，不是放行。本机运维时临时 `set ADMIN_SECRET=...`
       * 再重启中继即可（或者用修改文件的方式，不走这个接口）。
       */
      const configured = (process.env.ADMIN_SECRET || "").trim();
      if (!configured) {
        console.warn("[Security] /api/model-limits POST 被拒：未配置 ADMIN_SECRET");
        return res.status(403).json({
          error: "该接口需要管理员密钥，服务端未配置 ADMIN_SECRET",
          code: "ADMIN_SECRET_NOT_CONFIGURED",
        });
      }
      const provided = String(req.headers["x-admin-secret"] || "").trim();
      // 定长比较，避免时序侧信道
      const a = Buffer.from(provided);
      const b = Buffer.from(configured);
      const same = a.length === b.length && require("crypto").timingSafeEqual(a, b);
      if (!same) {
        console.warn("[Security] /api/model-limits POST 被拒：密钥不匹配");
        return res.status(403).json({ error: "管理员密钥不正确" });
      }

      const { limits } = req.body || {};
      if (limits && typeof limits === 'object' && !Array.isArray(limits)) {
        await withFileLock(MODEL_LIMITS_FILE, async () => {
          await writeStore(MODEL_LIMITS_FILE, limits);
        });
        return res.json({ success: true, message: "Model limits updated successfully" });
      }
      res.status(400).json({ error: "Invalid limits object" });
    } catch (error) {
      console.error("Failed to write model limits:", error);
      res.status(500).json({ error: "Failed to write model limits" });
    }
  });

  app.post("/api/change-password", async (req, res) => {
    // 用户定位两种写法都收：
    // - `userId`：数字 id（早期设计）
    // - `username`：账号名（App 侧手里只有用户名，没有数字 id —— 2026-11-13 首次接上这个接口时补的）
    // 授权凭证就是"知道旧密码"：旧密码错了下面会 401，不需要额外的会话头。
    const { userId, username, oldPassword, newPassword } = req.body;
    const matchUser = (u: any): boolean =>
      (userId !== undefined && userId !== null && userId !== "" && u.id === userId) ||
      (typeof username === "string" && username.trim() !== "" && u.username === username.trim());
    /**
     * ⚠️ 2026-11-17 安全加固（审计 #42 ⑯）── 新密码强度对齐注册
     *
     * 原来只要 6 位，而注册那边（L2602）要 8~72 位。**改密码可以绕过注册的强度要求**
     * 把一个本来合规的账号降级成 6 位弱密码 —— 这是「宽进」的典型缺口。
     *
     * 现在与注册完全一致：8~72 位。上限 72 是 bcrypt 的输入截断长度，
     * 超过会被静默截断，所以必须在入口就拒绝。
     */
    const newPwdStr = String(newPassword ?? "");
    if (newPwdStr.length < 8 || newPwdStr.length > 72) {
      return res.status(400).json({ error: "新密码长度需为 8~72 位" });
    }
    try {
      // bcrypt 比对是异步的，不能放进同步的文件锁回调里，
      // 因此先读取校验，再在锁内落盘（并在锁内复查用户仍存在）。
      const snapshot = await readStore(USERS_FILE, []);
      const snapshotUser = snapshot.find(matchUser);
      if (!snapshotUser) {
        return res.status(401).json({ error: "原密码错误" });
      }
      const storedSecret = (snapshotUser.passwordHash ?? snapshotUser.password ?? "").toString();
      const { matched } = await verifyPassword(oldPassword || "", storedSecret);
      if (!matched) {
        return res.status(401).json({ error: "原密码错误" });
      }

      const newHash = await hashPassword(newPassword || "");
      let success = false;
      await withFileLock(USERS_FILE, async () => {
        const users = await readStore(USERS_FILE, []);
        const userIndex = users.findIndex(matchUser);
        if (userIndex === -1) {
          return;
        }
        users[userIndex].passwordHash = newHash;
        delete users[userIndex].password; // 清除可能残留的明文字段
        await writeStore(USERS_FILE, users);
        success = true;
      });

      if (!success) {
        return res.status(401).json({ error: "用户不存在" });
      }

      // 改完密码 → 把这个用户的所有设备槽位整个删掉。
      //
      // 为什么：改密码的动机通常就是"把别人踢出去"。只换密码哈希的话，
      // 另一台设备手里那条旧 clientSessionId 还能继续用（守卫只比对槽位里的 sid），
      // 直到它自己撞上别的 401 —— 等于密码改了但那个人的会话没断。
      // 删掉槽位之后，任何一台的下一次请求都会被 verifyUserIdentity 判成无槽位，
      // 回 `401 + FORCE_LOGOUT`，走既有的顶号流程（见 AGENTS.md §12.2：必须是 401，不能用 403）。
      //
      // ⚠️ 槽位是按 **username** 索引的（`sessions[username][deviceType]`），不是 userId。
      try {
        const uname = String(snapshotUser.username ?? "").trim();
        if (uname) {
          await withFileLock(ACTIVE_SESSIONS_FILE, async () => {
            const sessions = await readStore(ACTIVE_SESSIONS_FILE, {});
            if (sessions && typeof sessions === "object" && sessions[uname]) {
              delete sessions[uname];
              await writeStore(ACTIVE_SESSIONS_FILE, sessions);
            }
          });
        }
      } catch (e) {
        // 清槽位失败不该让"密码已改成功"变成失败（密码确实已经换掉了），
        // 但必须留下痕迹 —— 否则用户会以为旧设备被踢了、其实没有。
        console.error("[change-password] 清空设备槽位失败（密码已改，旧凭证可能仍有效）:", e);
      }

      res.json({ success: true });
    } catch (e) {
      res.status(500).json({ error: "服务器错误" });
    }
  });

  app.post("/api/upload-chunk", upload.single("chunk"), async (req, res) => {
    try {
      /**
       * ⚠️ 2026-11-17 安全加固（审计 #42 ①）── 路径穿越
       *
       * 原实现直接 `path.join(UPLOADS_DIR, filename)`，而 `filename` 来自请求体、
       * **一个字都没校验**。一次 `POST /api/upload-chunk` 带
       * `filename=../../dist/server.cjs` 就能把中继自己的入口文件覆盖掉 ——
       * 等于未认证接管服务端（这条是整份审计里最要命的一条）。
       *
       * `chunkIndex` 同样没校验，`path.join(chunkDir, chunkIndex)` 也能穿出去。
       *
       * 现在四道闸：
       * ① 身份：必须带 `x-user-id` + `x-client-session-id`（走统一校验，失败 403）
       * ② 文件名白名单：只允许 `[A-Za-z0-9._-]`，禁 `..`、禁以 `.` 开头
       * ③ 分片序号：必须是非负整数
       * ④ 落地路径 `path.resolve` 后必须仍在 `UPLOADS_DIR` 内（这一条是兜底，
       *    就算将来 ② 的正则被改松了，这里也拦得住）
       */
      const uploadUserId =
        ((req.body?.userId as string) || (req.headers["x-user-id"] as string) || "").toString().trim();
      if (!(await verifyUserIdentity(req, res, uploadUserId, "分片上传"))) return;

      const { filename, chunkIndex, totalChunks } = req.body;

      const safeName = String(filename ?? "");
      if (
        !/^[A-Za-z0-9][A-Za-z0-9._-]{0,199}$/.test(safeName) ||
        safeName.includes("..") ||
        safeName.includes("/") ||
        safeName.includes("\\")
      ) {
        console.warn(`[安全] 分片上传：文件名不合法，已拒绝（${safeName.slice(0, 80)}）`);
        return res.status(400).json({ error: "文件名不合法" });
      }

      const idx = Number.parseInt(String(chunkIndex ?? ""), 10);
      if (!Number.isInteger(idx) || idx < 0 || idx > 100000) {
        return res.status(400).json({ error: "分片序号不合法" });
      }
      const total = Number.parseInt(String(totalChunks ?? ""), 10);

      const chunkDir = path.join(UPLOADS_DIR, `temp_${safeName}`);
      const finalPath = path.resolve(UPLOADS_DIR, safeName);
      const uploadsRoot = path.resolve(UPLOADS_DIR) + path.sep;
      if (!finalPath.startsWith(uploadsRoot)) {
        console.warn(`[安全] 分片上传：路径越界，已拒绝（${finalPath}）`);
        return res.status(400).json({ error: "路径不合法" });
      }

      await fs.mkdir(chunkDir, { recursive: true });
      await fs.rename(req.file!.path, path.join(chunkDir, idx.toString()));

      const files = await fs.readdir(chunkDir);
      if (files.length === total) {
        // Assemble
        const writeStream = require('fs').createWriteStream(finalPath);
        for (let i = 0; i < files.length; i++) {
          const chunkPath = path.join(chunkDir, i.toString());
          const chunkData = await fs.readFile(chunkPath);
          writeStream.write(chunkData);
          await fs.unlink(chunkPath);
        }
        writeStream.end();
        await fs.rmdir(chunkDir);
        res.json({ url: `/uploads/${safeName}`, completed: true });
      } else {
        res.json({ completed: false });
      }
    } catch (e) {
      console.error(e);
      res.status(500).json({ error: "Chunk upload failed" });
    }
  });
  
  /**
   * ⚠️ 2026-11-17 安全加固（审计 #42 ㉒）── 无鉴权 + 扩展名不限
   *
   * 原实现只有两行：收文件、回 URL。于是：
   *   ① **任何人**（含未登录）都能往 `uploads/` 写文件，单个上限 100 MB，
   *      不需要任何凭据就能把磁盘塞满；
   *   ② **扩展名完全不限**，而 `/uploads` 是 `express.static` 托管的 ——
   *      传一个 `x.html` 上去，访问 `/uploads/x.html` 就是**同源 HTML**。
   *      这不是"能跑 JS"这么简单：它和官网共用一个 origin，等于给了攻击者
   *      一个在中继域名下发任意页面的位置（钓登录、伪造下载页）。
   *
   * 现在：必须带 `x-user-id` 且通过统一身份校验；multer 的 `fileFilter`
   * 只放行图片扩展名；落盘文件名仍由 multer 随机生成（不信任 originalname）。
   *
   * ⚠️ 已核实 **App 端已无调用方**（`flutter_app/lib` 里搜不到 `/api/upload`），
   * 收紧不会打断现有功能；保留端点只为兼容旧客户端。
   */
  const IMAGE_EXT_ALLOW = new Set([".png", ".jpg", ".jpeg", ".webp", ".gif", ".bmp", ".heic"]);
  const imageOnlyUpload = multer({
    storage,
    limits: { fileSize: 100 * 1024 * 1024 },
    fileFilter: (_req, file, cb) => {
      const ext = path.extname(String(file.originalname || "")).toLowerCase();
      // ⚠️ 这里刻意 **不** 用 `cb(new Error(...))`：multer 的错误会绕过本路由的
      // try/catch、落到 express 的默认错误处理器上，客户端拿到的是 500 + 一页 HTML。
      // 用 `cb(null, false)` 表示"这个文件我不收"，让请求继续走到 handler，
      // 由下面统一返回 400 + JSON —— 客户端能读懂，日志也不会被 500 污染。
      // 安全效果完全一样：文件根本不会落盘。
      if (!IMAGE_EXT_ALLOW.has(ext)) return cb(null, false);
      return cb(null, true);
    },
  });

  app.post("/api/upload", imageOnlyUpload.single("image"), async (req, res) => {
    try {
      const claimed = String(req.headers["x-user-id"] || req.body?.userId || "").trim();
      if (!claimed) {
        return res.status(401).json({ error: "缺少 x-user-id" });
      }
      if (!(await verifyUserIdentity(req, res, claimed, "上传文件"))) return;
      if (!req.file) {
        return res.status(400).json({
          error: "未收到文件，或文件类型不在允许范围内（只收图片：png/jpg/jpeg/webp/gif/bmp/heic）",
          code: "NO_VALID_FILE",
        });
      }
      res.json({ url: `/uploads/${req.file.filename}` });
    } catch (err: any) {
      if (err?.code === "UNSUPPORTED_FILE_TYPE" || err?.code === "LIMIT_FILE_SIZE") {
        return res.status(400).json({ error: err.message || "文件不被允许" });
      }
      console.error("[upload] 失败:", err?.message ?? err);
      res.status(500).json({ error: "上传失败" });
    }
  });

  // ── #17 跨端原图：上传 / 下载（内容寻址，见文件上方 MEDIA_ORIGINALS_DIR 注释）──
  //
  // 上传：App 发**原始字节**（Content-Type: application/octet-stream），userId 走 query。
  //       服务端算 sha256 当 mediaId；同内容重复上传是幂等的（已有就不再写盘）。
  // 下载：GET /api/media/:mediaId?userId=...  —— 同样必须过 verifyUserIdentity。
  app.post(
    "/api/media/upload",
    express.raw({ type: () => true, limit: MEDIA_MAX_BYTES }),
    async (req: any, res: any) => {
      try {
        const claimed = String(req.query?.userId || req.headers["x-user-id"] || "").trim();
        if (!(await verifyUserIdentity(req, res, claimed, "上传原图"))) return;
        const buf: Buffer = Buffer.isBuffer(req.body) ? req.body : Buffer.alloc(0);
        if (!buf.length) return res.status(400).json({ error: "EMPTY_MEDIA" });
        if (buf.length > MEDIA_MAX_BYTES) return res.status(413).json({ error: "MEDIA_TOO_LARGE" });
        const mime = sniffMediaMime(buf);
        if (mime === "application/octet-stream") {
          return res.status(415).json({ error: "UNSUPPORTED_MEDIA_TYPE" });
        }
        const mediaId = createHash("sha256").update(buf).digest("hex");
        await fs.mkdir(MEDIA_ORIGINALS_DIR, { recursive: true });
        const target = path.join(MEDIA_ORIGINALS_DIR, mediaId);
        try {
          const st = await fs.stat(target).catch(() => null);
          if (st && st.isFile() && st.size === buf.length) {
            // 已有同内容：刷新 mtime，别让"重新上传"的图被宽限期清理当成陈旧文件
            await fs.utimes(target, new Date(), new Date()).catch(() => {});
          } else {
            // 先写临时文件再 rename：避免半截文件被下载请求读到
            const tmp = `${target}.${process.pid}.${Date.now()}.tmp`;
            await fs.writeFile(tmp, buf);
            await fs.rename(tmp, target);
          }
        } catch (e: any) {
          console.error("[Media] 原图写入失败:", e?.message ?? e);
          return res.status(500).json({ error: "MEDIA_STORE_FAILED" });
        }
        res.json({ success: true, mediaId, size: buf.length, mime });
      } catch (err: any) {
        console.error("[Media] 上传异常:", err?.message ?? err);
        res.status(500).json({ error: "MEDIA_UPLOAD_FAILED" });
      }
    },
  );

  app.get("/api/media/:mediaId", async (req: any, res: any) => {
    try {
      const claimed = String(req.query?.userId || req.headers["x-user-id"] || "").trim();
      if (!(await verifyUserIdentity(req, res, claimed, "读取原图"))) return;
      const mediaId = String(req.params.mediaId || "").toLowerCase();
      if (!MEDIA_ID_PATTERN.test(mediaId)) return res.status(400).json({ error: "INVALID_MEDIA_ID" });
      // 【安全】只给"自己消息里引用过这个 id"的用户；没引用和文件不存在回同一个 404
      if (!userReferencesMediaId(claimed, mediaId)) {
        return res.status(404).json({ error: "MEDIA_NOT_FOUND" });
      }
      const full = path.join(MEDIA_ORIGINALS_DIR, mediaId);
      try {
        const buf = await fs.readFile(full);
        res.setHeader("Content-Type", sniffMediaMime(buf));
        res.setHeader("Cache-Control", "private, max-age=86400");
        res.send(buf);
      } catch {
        res.status(404).json({ error: "MEDIA_NOT_FOUND" });
      }
    } catch (err: any) {
      console.error("[Media] 下载异常:", err?.message ?? err);
      res.status(500).json({ error: "MEDIA_DOWNLOAD_FAILED" });
    }
  });

  /**
   * ── 音乐曲库（2026-11-29）─────────────────────────────────────────
   *
   * 设计口径（用户 2026-11-29 拍板，改之前先读这里）：
   *   · **一个曲库、多个来源**：歌可以存在服务器上，App 和 Windows 端也可以播本地文件。
   *     服务端这份是"我自己传上去的"，不是公开曲库、不提供搜索。
   *   · **不加配额、不做保留期**：用户明确说「不加配额，不做90天保留期限，长久保存就好」。
   *     所以这里**没有**单文件大小上限、没有单用户总量上限、也没有清理任务。
   *     （`messages_media/` 的 90 天清理扫不到这里 —— 两者是不同目录，见 MUSIC_DIR 注释。）
   *   · **单用户私有**：每条 SQL 都带 `user_id = ?`，票据里也带 userId，
   *     跨用户拿到 id 也读不到（下面第 5 条会再验一次）。
   *
   * 四个端点：
   *   POST   /api/music/upload        上传一首（multipart，字段名 file）
   *   GET    /api/music/list          列表（只回元数据 + 票据）
   *   GET    /api/music/stream/:id    播放（HTTP Range + ETag，靠票据鉴权）
   *   DELETE /api/music/:id           删除（删行 + 删文件）
   */
  const musicUpload = multer({
    storage: multer.diskStorage({
      // 先落到临时目录，算完 sha256 再挪进正式位置 —— 否则"半截文件"会被列表接口看见。
      destination: (_req, _file, cb) => {
        try {
          const tmp = path.join(MUSIC_DIR, ".tmp");
          fsSync.mkdirSync(tmp, { recursive: true });
          cb(null, tmp);
        } catch (err: any) {
          cb(err, "");
        }
      },
      filename: (_req, _file, cb) => cb(null, `${randomUUID()}.part`),
    }),
    // 刻意不给 fileSize：用户明确要求不做大小限制。若要防空转，
    // 将来只该加"总时长/总量"这类业务约束，而不是偷偷塞一个 100 MB。
    fileFilter: (_req, file, cb) => {
      const ext = path.extname(String(file.originalname || "")).toLowerCase();
      // 与 imageOnlyUpload 同样的理由：`cb(null,false)` 让请求继续走到 handler，
      // 由 handler 统一回 400+JSON，而不是 500+一页 HTML。
      if (!MUSIC_EXT_MIME[ext]) return cb(null, false);
      return cb(null, true);
    },
  });

  app.post("/api/music/upload", musicUpload.single("file"), async (req: any, res: any) => {
    const tmpPath: string | null = req.file?.path ?? null;
    const cleanupTmp = () => {
      if (!tmpPath) return;
      try { fsSync.unlinkSync(tmpPath); } catch { /* 已经不在了 */ }
    };
    try {
      const claimed = String(req.headers["x-user-id"] || req.body?.userId || "").trim();
      if (!claimed) {
        cleanupTmp();
        return res.status(401).json({ error: "缺少 x-user-id" });
      }
      if (!(await verifyUserIdentity(req, res, claimed, "上传音乐"))) {
        cleanupTmp();
        return;
      }
      if (!req.file) {
        return res.status(400).json({
          error: "未收到文件，或格式不在允许范围内（mp3/m4a/aac/wav/flac/ogg/opus）",
          code: "NO_VALID_FILE",
        });
      }

      const ext = path.extname(String(req.file.originalname || "")).toLowerCase();
      const mime = MUSIC_EXT_MIME[ext];
      if (!mime) {
        cleanupTmp();
        return res.status(400).json({ error: "不支持的音频格式", code: "BAD_EXT" });
      }

      const buf = await fs.readFile(tmpPath!);
      if (buf.length === 0) {
        cleanupTmp();
        return res.status(400).json({ error: "文件是空的", code: "EMPTY_FILE" });
      }
      const sha256 = createHash("sha256").update(buf).digest("hex");

      const db = getDb();
      // 同一账号重复上传同一首歌 → 直接复用已有那一行（去重，不占第二份磁盘）
      const dup = db
        .prepare("SELECT id, title, artist, album, duration_ms, size, mime, ext, sha256, created_at, lyrics FROM music_tracks WHERE user_id = ? AND sha256 = ?")
        .get(claimed, sha256) as any;
      if (dup) {
        // 顺带修一种可能：行在、文件不在（手工清理过目录）。重建文件。
        const dupFile = path.join(musicUserDir(claimed), `${dup.id}.${dup.ext}`);
        if (!fsSync.existsSync(dupFile)) {
          fsSync.renameSync(tmpPath!, dupFile);
        } else {
          cleanupTmp();
        }
        return res.json({ ok: true, deduped: true, track: publicTrack(claimed, dup) });
      }

      const id = randomUUID().replace(/-/g, "");
      const dir = musicUserDir(claimed);
      const finalPath = path.join(dir, `${id}.${ext.slice(1)}`);
      fsSync.renameSync(tmpPath!, finalPath);

      // 标题默认取原始文件名（去扩展名）。前端可以再改。
      const rawName = path.basename(decodeUploadName(String(req.file.originalname || "")) || "未命名");
      const title = (req.body?.title ? String(req.body.title) : rawName.replace(/\.[^.]+$/, "")).trim() || "未命名";
      const artist = req.body?.artist ? String(req.body.artist).trim() : "";
      const album = req.body?.album ? String(req.body.album).trim() : "";
      const durationRaw = Number(req.body?.durationMs);
      const durationMs = Number.isFinite(durationRaw) && durationRaw > 0 ? Math.round(durationRaw) : null;
      const createdAt = Date.now();

      db.prepare(
        `INSERT INTO music_tracks (id, user_id, title, artist, album, duration_ms, size, mime, ext, sha256, created_at)
         VALUES (?,?,?,?,?,?,?,?,?,?,?)`,
      ).run(id, claimed, title, artist, album, durationMs, buf.length, mime, ext.slice(1), sha256, createdAt);

      console.log(`[Music] ${claimed} 上传《${title}》 ${(buf.length / 1048576).toFixed(2)} MB (${ext})`);
      // 上传完顺手抠封面（异步，不拖慢上传响应；失败只影响封面，不影响上传结果）。
      setImmediate(() => {
        ensureMusicCover(claimed, id, ext.slice(1)).catch((e: any) =>
          console.warn("[Music] 上传后抠封面失败:", e?.message ?? e),
        );
      });
      return res.json({
        ok: true,
        track: publicTrack(claimed, {
          id, title, artist, album, duration_ms: durationMs, size: buf.length, mime, ext: ext.slice(1), sha256, created_at: createdAt,
        }),
      });
    } catch (err: any) {
      cleanupTmp();
      console.error("[Music] 上传失败:", err?.message ?? err);
      res.status(500).json({ error: "上传失败" });
    }
  });

  // ---------------------------------------------------------------- 封面（2026-12-14）
  //
  // 为什么在服务端抠而不是让客户端上传：已有 110 首历史曲目上传时没带封面，
  // 而原文件不一定还在任何一台设备上 —— 只有服务器手里一定有音频本体。
  // 新旧曲目走同一个提取器，一份逻辑。
  //
  // 只扫文件头 16 MB：内嵌图都在 ID3v2 / FLAC 元数据块里，在音频帧之前，
  // 不需要把 100 MB 的 FLAC 整份读进内存。
  const MUSIC_COVER_SCAN_BYTES = 16 * 1024 * 1024;

  /** 按魔数认图片格式。不信 APIC/PICTURE 里自报的 mime（常见写成 "image/jpg" 或干脆是空）。 */
  function sniffImageMime(b: Buffer): string | null {
    if (b.length >= 3 && b[0] === 0xff && b[1] === 0xd8 && b[2] === 0xff) return "image/jpeg";
    if (b.length >= 8 && b.readUInt32BE(0) === 0x89504e47) return "image/png";
    if (b.length >= 12 && b.toString("latin1", 0, 4) === "RIFF" && b.toString("latin1", 8, 12) === "WEBP") return "image/webp";
    if (b.length >= 6 && b.toString("latin1", 0, 3) === "GIF") return "image/gif";
    return null;
  }

  function syncsafe32(b: Buffer, at: number): number {
    return ((b[at] & 0x7f) << 21) | ((b[at + 1] & 0x7f) << 14) | ((b[at + 2] & 0x7f) << 7) | (b[at + 3] & 0x7f);
  }

  /**
   * 从音频文件头里抠内嵌封面。支持 ID3v2.3/2.4 的 APIC 与 FLAC 的 PICTURE 块
   * （云端曲库事实上只有 mp3 / flac）。抠不到返回 null，**不抛**。
   * 所有偏移都做越界检查：坏文件宁可当「没封面」，也不能让中继崩。
   */
  function extractEmbeddedCover(buf: Buffer): Buffer | null {
    try {
      let flacStart = 0;
      if (buf.length > 10 && buf.toString("latin1", 0, 3) === "ID3") {
        const ver = buf[3];
        const flags = buf[5];
        const tagSize = syncsafe32(buf, 6);
        const end = Math.min(buf.length, 10 + tagSize);
        flacStart = 10 + tagSize + (flags & 0x10 ? 10 : 0);
        let pos = 10;
        if (flags & 0x40 && pos + 4 <= end) {
          // 扩展头：v2.4 的 size 含自身（syncsafe），v2.3 不含自身（普通 32 位）
          pos += ver >= 4 ? syncsafe32(buf, pos) : buf.readUInt32BE(pos) + 4;
        }
        while (ver >= 3 && pos + 10 <= end) {
          const id = buf.toString("latin1", pos, pos + 4);
          if (!/^[A-Z0-9]{4}$/.test(id)) break; // 进入 padding
          const fsize = ver >= 4 ? syncsafe32(buf, pos + 4) : buf.readUInt32BE(pos + 4);
          const body = pos + 10;
          const bend = body + fsize;
          if (fsize <= 0 || bend > end) break;
          if (id === "APIC") {
            const enc = buf[body];
            let p = body + 1;
            const mimeEnd = buf.indexOf(0, p);
            if (mimeEnd < 0 || mimeEnd >= bend) break;
            p = mimeEnd + 1 + 1; // 跳过 mime 结尾的 0 和 picture type
            if (enc === 1 || enc === 2) {
              while (p + 1 < bend && !(buf[p] === 0 && buf[p + 1] === 0)) p += 2;
              p += 2;
            } else {
              while (p < bend && buf[p] !== 0) p++;
              p += 1;
            }
            if (p < bend) {
              const img = buf.subarray(p, bend);
              if (sniffImageMime(img)) return Buffer.from(img);
            }
          }
          pos = bend;
        }
      }
      // FLAC（含「前面套了 ID3」的少数文件）
      if (flacStart + 4 <= buf.length && buf.toString("latin1", flacStart, flacStart + 4) === "fLaC") {
        let pos = flacStart + 4;
        while (pos + 4 <= buf.length) {
          const hdr = buf[pos];
          const type = hdr & 0x7f;
          const len = buf.readUIntBE(pos + 1, 3);
          const body = pos + 4;
          if (body + len > buf.length) break;
          if (type === 6 && len >= 32) {
            let p = body + 4; // picture type
            const mimeLen = buf.readUInt32BE(p); p += 4 + mimeLen;
            if (p + 4 > body + len) break;
            const descLen = buf.readUInt32BE(p); p += 4 + descLen;
            p += 16; // width/height/depth/colors
            if (p + 4 > body + len) break;
            const dataLen = buf.readUInt32BE(p); p += 4;
            if (p + dataLen <= body + len && dataLen > 0) {
              const img = buf.subarray(p, p + dataLen);
              if (sniffImageMime(img)) return Buffer.from(img);
            }
          }
          if (hdr & 0x80) break; // 最后一个元数据块
          pos = body + len;
        }
      }
    } catch {
      // 坏文件：当没封面
    }
    return null;
  }

  /**
   * 确保这首歌的封面已经抠出来落盘，返回 `<id>.cover` 的路径；没有封面返回 null。
   *
   * 历史曲目（cover_state 为 NULL）就靠这里**按需补**：客户端第一次请求封面时抠一次、
   * 记下结果，之后直接读文件。所以 110 首老歌不需要单独跑迁移，
   * 想一次补齐也可以调 `POST /api/music/covers/backfill`。
   * ⚠️ 音频文件读不到时**不改状态**：文件补回来后还能再试，别把它永久判成「没封面」。
   */
  async function ensureMusicCover(userId: string, trackId: string, ext: string): Promise<string | null> {
    const db = getDb();
    const row = db
      .prepare("SELECT cover_state FROM music_tracks WHERE id = ? AND user_id = ?")
      .get(trackId, userId) as any;
    if (!row) return null;
    const coverPath = path.join(musicUserDir(userId), `${trackId}.cover`);
    if (row.cover_state === "ok" && fsSync.existsSync(coverPath)) return coverPath;
    if (row.cover_state === "none") return null;
    if (!/^[a-z0-9]+$/i.test(ext)) return null;
    const audioPath = path.join(musicUserDir(userId), `${trackId}.${ext}`);
    let head: Buffer;
    try {
      const fh = await fs.open(audioPath, "r");
      try {
        const st = await fh.stat();
        const n = Math.min(st.size, MUSIC_COVER_SCAN_BYTES);
        head = Buffer.alloc(n);
        await fh.read(head, 0, n, 0);
      } finally {
        await fh.close();
      }
    } catch {
      return null;
    }
    const cover = extractEmbeddedCover(head);
    if (!cover) {
      db.prepare("UPDATE music_tracks SET cover_state = 'none' WHERE id = ? AND user_id = ?").run(trackId, userId);
      return null;
    }
    // 先写临时名再改名：并发的两次请求不会让对方读到半截图片。
    const tmp = `${coverPath}.${randomUUID()}.tmp`;
    await fs.writeFile(tmp, cover);
    await fs.rename(tmp, coverPath);
    db.prepare("UPDATE music_tracks SET cover_state = 'ok' WHERE id = ? AND user_id = ?").run(trackId, userId);
    return coverPath;
  }

  /**
   * 取封面。鉴权与歌词接口一致（x-user-id + x-client-session-id），
   * 不走播放票据：封面由 App 自己的 Dio 拉，能带头。
   * 404 + `{error:"这首歌没有封面"}` 是「确实没有」，客户端据此记负缓存；
   * 其它 404（路由不存在等）客户端不当成「没封面」。
   */
  app.get("/api/music/:id/cover", async (req: any, res: any) => {
    const userId = String(req.query?.userId ?? req.headers["x-user-id"] ?? "").trim();
    if (!userId) return res.status(401).json({ error: "缺少 userId" });
    if (!(await verifyUserIdentity(req, res, userId, "读取封面"))) return;
    const trackId = String(req.params.id || "").trim();
    try {
      const row = getDb()
        .prepare("SELECT id, ext FROM music_tracks WHERE id = ? AND user_id = ?")
        .get(trackId, userId) as any;
      if (!row) return res.status(404).json({ error: "曲目不存在" });
      const p = await ensureMusicCover(userId, row.id, String(row.ext || ""));
      if (!p) return res.status(404).json({ error: "这首歌没有封面" });
      const data = await fs.readFile(p);
      const etag = `"cover-${row.id}-${data.length}"`;
      res.setHeader("ETag", etag);
      res.setHeader("Cache-Control", "private, max-age=86400");
      if (String(req.headers["if-none-match"] || "") === etag) return res.status(304).end();
      res.setHeader("Content-Type", sniffImageMime(data) || "application/octet-stream");
      return res.send(data);
    } catch (err: any) {
      console.error("[Music] 读取封面失败:", err?.message ?? err);
      return res.status(500).json({ error: "读取封面失败" });
    }
  });

  /**
   * 一次性把本账号所有「还没尝试过」的曲目封面补齐（cover_state 为 NULL 的）。
   * 不调也行 —— GET 封面时会按需补；这个接口给想立刻全量补完的人用。
   * 顺序执行、不并发：110 首 × 16 MB 头部读取，并发只会把中继的磁盘打满。
   */
  app.post("/api/music/covers/backfill", async (req: any, res: any) => {
    const userId = String(req.body?.userId ?? req.headers["x-user-id"] ?? "").trim();
    if (!userId) return res.status(401).json({ error: "缺少 userId" });
    if (!(await verifyUserIdentity(req, res, userId, "补齐封面"))) return;
    try {
      const rows = getDb()
        .prepare("SELECT id, ext FROM music_tracks WHERE user_id = ? AND cover_state IS NULL")
        .all(userId) as any[];
      let ok = 0;
      let none = 0;
      let failed = 0;
      for (const r of rows) {
        try {
          const p = await ensureMusicCover(userId, r.id, String(r.ext || ""));
          if (p) ok++; else none++;
        } catch {
          failed++;
        }
      }
      console.log(`[Music] ${userId} 补封面：${rows.length} 首，有图 ${ok}、无图 ${none}、失败 ${failed}`);
      return res.json({ ok: true, scanned: rows.length, withCover: ok, withoutCover: none, failed });
    } catch (err: any) {
      console.error("[Music] 补封面失败:", err?.message ?? err);
      return res.status(500).json({ error: "补封面失败" });
    }
  });

  /** 把库里的行变成给客户端看的形状（补上播放 URL 的票据）。 */
  function publicTrack(userId: string, row: any) {
    const expiresAt = Date.now() + MUSIC_TICKET_TTL_MS;
    const ticket = signMusicTicket(row.id, userId, expiresAt);
    return {
      id: row.id,
      title: row.title ?? "",
      artist: row.artist ?? "",
      album: row.album ?? "",
      durationMs: row.duration_ms ?? null,
      size: row.size ?? 0,
      mime: row.mime ?? "",
      sha256: row.sha256 ?? "",
      createdAt: row.created_at ?? 0,
      ext: row.ext ?? "",
      streamUrl: `/api/music/stream/${row.id}?t=${encodeURIComponent(ticket)}`,
      ticketExpiresAt: expiresAt,
      // 只回布尔、不回正文：列表每次刷新都拉，几百首带正文会变几 MB。
      // 客户端靠它决定要不要去 GET 歌词（false 就不发请求）。
      hasLyrics: !!(row.lyrics && row.lyrics.length > 0),
      // 2026-12-14 新增：只有明确判过「没封面」才是 false；NULL（历史曲目还没抠）
      // 也给 true，让客户端去请求一次 —— 历史曲目正是靠这一下按需补上封面。
      hasCover: row.cover_state !== "none",
    };
  }

  app.get("/api/music/list", async (req: any, res: any) => {
    const userId = String(req.query?.userId ?? req.headers["x-user-id"] ?? "").trim();
    if (!userId) return res.status(401).json({ error: "缺少 userId" });
    if (!(await verifyUserIdentity(req, res, userId, "读取音乐列表"))) return;
    try {
      const rows = getDb()
        .prepare(
          `SELECT id, title, artist, album, duration_ms, size, mime, ext, sha256, created_at, lyrics, cover_state
           FROM music_tracks WHERE user_id = ? ORDER BY created_at DESC`,
        )
        .all(userId) as any[];
      res.json({ ok: true, tracks: rows.map((r) => publicTrack(userId, r)) });
    } catch (err: any) {
      console.error("[Music] 列表读取失败:", err?.message ?? err);
      res.status(500).json({ error: "读取曲库失败" });
    }
  });

  /**
   * 歌单/红心：服务器是唯一权威（2026-12-16 所有者拍板）。
   *
   * 客户端不再把本地整份歌单 PUT 上来（旧 PUT 从这里起返回 410），只能发
   * 「一次操作」：新建 / 改名 / 换封面 / 加歌 / 移歌 / 删歌单 / 红心 liked=true|false /
   * 首次 bootstrap。服务端在 SQLite 事务里对权威 JSON 做读-改-写，成功后 rev+1，
   * 并给同账号其它设备发 `music_playlists_changed`。
   *
   * 为什么这样：旧的「整份覆盖 + 客户端 dirty bool」在两端都改过时必然丢一边；
   * 操作由服务器串行应用后，不同歌的改动互不覆盖；同一首被两端同时改，
   * 以**服务器收到操作的先后**为准（不依赖客户端时钟 —— 这台机器上出现过差 8 小时）。
   * 每条操作带 opId 并记日志：响应丢了重发同一条不会再执行第二遍。
   * 新客户端**不允许离线改歌单 / 点红心**：请求失败就提示并保持原样。
   */
  class MusicPlaylistOpError extends Error {
    status: number;
    constructor(status: number, message: string) {
      super(message);
      this.status = status;
    }
  }

  const MUSIC_FAV_PLAYLIST_ID = "sys:favorites";
  const MUSIC_FAV_PLAYLIST_NAME = "我喜欢的音乐";

  /** 从歌单里去掉 dead 里的 key（trackIds / trackTitles / coverTrackId 三处一起）。返回是否有改动。 */
  function removeKeysFromPlaylist(p: any, dead: Set<string>): boolean {
    let hit = false;
    if (Array.isArray(p.trackIds)) {
      const kept = p.trackIds.filter((k: any) => !(typeof k === "string" && dead.has(k)));
      if (kept.length !== p.trackIds.length) {
        p.trackIds = kept;
        hit = true;
      }
    }
    if (p.trackTitles && typeof p.trackTitles === "object" && !Array.isArray(p.trackTitles)) {
      for (const k of Object.keys(p.trackTitles)) {
        if (dead.has(k)) {
          delete p.trackTitles[k];
          hit = true;
        }
      }
    }
    if (typeof p.coverTrackId === "string" && dead.has(p.coverTrackId)) {
      p.coverTrackId = "";
      hit = true;
    }
    return hit;
  }

  /**
   * 应用一条歌单操作。**必须在 BEGIN IMMEDIATE 事务内调用**；抛错时由调用方 ROLLBACK。
   * 返回 {rev, updatedAt, data, changed, duplicate}；data 是操作后的权威 JSON 串。
   */
  function applyMusicPlaylistOp(
    db: any,
    userId: string,
    opId: string,
    body: any,
  ): { rev: number; updatedAt: number; data: string; changed: boolean; duplicate: boolean } {
    const row = db
      .prepare("SELECT data, updated_at, rev FROM music_playlists WHERE user_id = ?")
      .get(userId) as any;
    // 幂等：同一条 op 已经落过库 → 直接回当前权威状态，不再执行。
    const seen = db
      .prepare("SELECT rev FROM music_playlist_ops WHERE user_id = ? AND op_id = ?")
      .get(userId, opId) as any;
    if (seen) {
      return {
        rev: Number(row?.rev ?? 0),
        updatedAt: Number(row?.updated_at ?? 0),
        data: row ? String(row.data) : "[]",
        changed: false,
        duplicate: true,
      };
    }
    let playlists: any[] = [];
    if (row) {
      let parsed: any;
      try {
        parsed = JSON.parse(String(row.data ?? ""));
      } catch {
        parsed = null;
      }
      if (!Array.isArray(parsed)) throw new MusicPlaylistOpError(500, "歌单数据损坏，暂时无法修改");
      playlists = parsed;
    }
    const now = Date.now();
    const nowIso = new Date(now).toISOString();
    const clean = (v: any, max: number): string =>
      typeof v === "string" ? v.trim().slice(0, max) : "";
    const find = (id: string): any => playlists.find((p: any) => p && typeof p === "object" && p.id === id);
    let changed = false;
    const ensureFavorites = (): any => {
      let f = find(MUSIC_FAV_PLAYLIST_ID);
      if (!f) {
        f = {
          id: MUSIC_FAV_PLAYLIST_ID,
          name: MUSIC_FAV_PLAYLIST_NAME,
          trackIds: [],
          trackTitles: {},
          coverTrackId: "",
          createdAt: nowIso,
          updatedAt: nowIso,
        };
        playlists.push(f);
        changed = true;
      }
      if (!Array.isArray(f.trackIds)) f.trackIds = [];
      if (!f.trackTitles || typeof f.trackTitles !== "object" || Array.isArray(f.trackTitles)) f.trackTitles = {};
      if (typeof f.coverTrackId !== "string") f.coverTrackId = "";
      return f;
    };
    const type = clean(body?.type, 40);

    if (type === "bootstrap") {
      // 只在服务器还没有这个账号的歌单行时，用发起端缓存初始化一次（新部署/新账号）。
      // 已有行一律以服务器为准，后来者拿到的是权威状态。
      if (row) {
        return {
          rev: Number(row.rev ?? 0),
          updatedAt: Number(row.updated_at ?? 0),
          data: String(row.data),
          changed: false,
          duplicate: true,
        };
      }
      let incoming: any;
      try {
        incoming = JSON.parse(typeof body?.data === "string" ? body.data : "");
      } catch {
        throw new MusicPlaylistOpError(400, "初始歌单数据格式不对");
      }
      if (!Array.isArray(incoming)) throw new MusicPlaylistOpError(400, "初始歌单数据格式不对");
      if (incoming.length > 200) throw new MusicPlaylistOpError(400, "歌单数量过多");
      const seenIds = new Set<string>();
      for (const raw of incoming) {
        if (!raw || typeof raw !== "object") continue;
        const id = clean(raw.id, 120);
        if (!id || seenIds.has(id)) continue;
        seenIds.add(id);
        const name = clean(raw.name, 60) || "未命名歌单";
        const ids: string[] = [];
        if (Array.isArray(raw.trackIds)) {
          for (const k of raw.trackIds) {
            if (ids.length >= 5000) break;
            const key = clean(k, 320);
            if (key && key !== "null" && !ids.includes(key)) ids.push(key);
          }
        }
        const titles: Record<string, string> = {};
        if (raw.trackTitles && typeof raw.trackTitles === "object" && !Array.isArray(raw.trackTitles)) {
          for (const k of ids) {
            const t = clean(raw.trackTitles[k], 300);
            if (t) titles[k] = t;
          }
        }
        const cover = clean(raw.coverTrackId, 320);
        playlists.push({
          id,
          name,
          trackIds: ids,
          trackTitles: titles,
          coverTrackId: ids.includes(cover) ? cover : "",
          createdAt: clean(raw.createdAt, 64) || nowIso,
          updatedAt: clean(raw.updatedAt, 64) || nowIso,
        });
      }
      changed = true;
    } else if (type === "favorite") {
      const liked = body?.liked === true;
      const primary = clean(body?.key, 320);
      const keys = Array.isArray(body?.keys)
        ? body.keys.map((k: any) => clean(k, 320)).filter((k: string) => k.length > 0)
        : [];
      if (liked) {
        if (!primary) throw new MusicPlaylistOpError(400, "缺少歌曲 key");
        const f = ensureFavorites();
        let favChanged = false;
        if (!f.trackIds.includes(primary)) {
          f.trackIds.push(primary);
          favChanged = true;
        }
        const title = clean(body?.title, 300);
        if (title && f.trackTitles[primary] !== title) {
          f.trackTitles[primary] = title;
          favChanged = true;
        }
        if (favChanged) {
          f.updatedAt = nowIso;
          changed = true;
        }
      } else {
        const f = find(MUSIC_FAV_PLAYLIST_ID);
        const dead = new Set<string>(keys.length > 0 ? keys : primary ? [primary] : []);
        if (f && dead.size > 0 && removeKeysFromPlaylist(f, dead)) {
          f.updatedAt = nowIso;
          changed = true;
        }
      }
    } else if (type === "playlist_create") {
      const id = clean(body?.id, 120);
      if (!id) throw new MusicPlaylistOpError(400, "缺少歌单 id");
      if (id === MUSIC_FAV_PLAYLIST_ID) throw new MusicPlaylistOpError(400, "这个歌单 id 是保留的");
      if (find(id)) throw new MusicPlaylistOpError(409, "歌单已存在，请刷新后重试");
      const name = clean(body?.name, 60);
      if (!name) throw new MusicPlaylistOpError(400, "歌单名称不能为空");
      // 2026-12-16 晚：新建歌单不再挑歌（先建空歌单，再在歌单详情里「选择音乐」添加）。
      // 所以这里允许 trackIds 为空 / 不传；原先「空歌单 400」的守卫随之删除。
      const rawTrackIds = Array.isArray(body?.trackIds) ? body.trackIds : [];
      const ids: string[] = [];
      for (const k of rawTrackIds) {
        if (ids.length >= 5000) throw new MusicPlaylistOpError(400, "歌单曲目过多");
        const key = clean(k, 320);
        if (key && key !== "null" && !ids.includes(key)) ids.push(key);
      }
      const titles: Record<string, string> = {};
      if (body?.trackTitles && typeof body.trackTitles === "object" && !Array.isArray(body.trackTitles)) {
        for (const k of ids) {
          const t = clean(body.trackTitles[k], 300);
          if (t) titles[k] = t;
        }
      }
      const cover = clean(body?.coverTrackId, 320);
      playlists.unshift({
        id,
        name,
        trackIds: ids,
        trackTitles: titles,
        coverTrackId: ids.includes(cover) ? cover : "",
        createdAt: nowIso,
        updatedAt: nowIso,
      });
      changed = true;
    } else if (type === "playlist_rename") {
      const id = clean(body?.id, 120);
      const name = clean(body?.name, 60);
      if (!name) throw new MusicPlaylistOpError(400, "歌单名称不能为空");
      const p = id === MUSIC_FAV_PLAYLIST_ID ? ensureFavorites() : find(id);
      if (!p) throw new MusicPlaylistOpError(404, "歌单不存在，请刷新后重试");
      if (p.name !== name) {
        p.name = name;
        p.updatedAt = nowIso;
        changed = true;
      }
    } else if (type === "playlist_cover") {
      const id = clean(body?.id, 120);
      const p = id === MUSIC_FAV_PLAYLIST_ID ? ensureFavorites() : find(id);
      if (!p) throw new MusicPlaylistOpError(404, "歌单不存在，请刷新后重试");
      const cover = clean(body?.coverTrackId, 320);
      if (cover && !p.trackIds.includes(cover)) throw new MusicPlaylistOpError(400, "封面歌曲不在这个歌单里");
      if (p.coverTrackId !== cover) {
        p.coverTrackId = cover;
        p.updatedAt = nowIso;
        changed = true;
      }
    } else if (type === "playlist_add_track") {
      const id = clean(body?.playlistId, 120);
      const key = clean(body?.key, 320);
      if (!key) throw new MusicPlaylistOpError(400, "缺少歌曲 key");
      const p = id === MUSIC_FAV_PLAYLIST_ID ? ensureFavorites() : find(id);
      if (!p) throw new MusicPlaylistOpError(404, "歌单不存在，请刷新后重试");
      if (!p.trackIds.includes(key)) {
        if (p.trackIds.length >= 5000) throw new MusicPlaylistOpError(400, "歌单曲目过多");
        p.trackIds.push(key);
        const title = clean(body?.title, 300);
        if (title) p.trackTitles[key] = title;
        p.updatedAt = nowIso;
        changed = true;
      }
    } else if (type === "playlist_remove_track") {
      const id = clean(body?.playlistId, 120);
      const p = find(id);
      if (!p) throw new MusicPlaylistOpError(404, "歌单不存在，请刷新后重试");
      const dead = new Set<string>(
        Array.isArray(body?.keys)
          ? body.keys.map((k: any) => clean(k, 320)).filter((k: string) => k.length > 0)
          : [clean(body?.key, 320)].filter((k: string) => k.length > 0),
      );
      if (dead.size === 0) throw new MusicPlaylistOpError(400, "缺少要移除的歌曲 key");
      if (removeKeysFromPlaylist(p, dead)) {
        p.updatedAt = nowIso;
        changed = true;
      }
    } else if (type === "playlist_delete") {
      const id = clean(body?.id, 120);
      if (id === MUSIC_FAV_PLAYLIST_ID) throw new MusicPlaylistOpError(403, "「我喜欢的音乐」不能删除");
      const before = playlists.length;
      playlists = playlists.filter((p: any) => !(p && typeof p === "object" && p.id === id));
      if (playlists.length !== before) changed = true;
    } else if (type === "purge_track") {
      // 删本地曲目后：服务端没有对应的 DELETE /api/music/:id，这里把它的本机 key 从所有歌单清掉。
      const dead = new Set<string>(
        Array.isArray(body?.keys)
          ? body.keys.map((k: any) => clean(k, 320)).filter((k: string) => k.length > 0)
          : [],
      );
      if (dead.size === 0) throw new MusicPlaylistOpError(400, "缺少要清理的歌曲 key");
      for (const p of playlists) {
        if (p && typeof p === "object" && removeKeysFromPlaylist(p, dead)) {
          p.updatedAt = nowIso;
          changed = true;
        }
      }
    } else {
      throw new MusicPlaylistOpError(400, "未知的歌单操作");
    }

    if (!changed) {
      return {
        rev: Number(row?.rev ?? 0),
        updatedAt: Number(row?.updated_at ?? 0),
        data: row ? String(row.data) : JSON.stringify(playlists),
        changed: false,
        duplicate: false,
      };
    }
    const nextRev = Number(row?.rev ?? 0) + 1;
    const nextData = JSON.stringify(playlists);
    db.prepare(
      `INSERT INTO music_playlists (user_id, data, updated_at, rev) VALUES (?, ?, ?, ?)
       ON CONFLICT(user_id) DO UPDATE SET data = excluded.data, updated_at = excluded.updated_at, rev = excluded.rev`,
    ).run(userId, nextData, now, nextRev);
    db.prepare(
      "INSERT OR REPLACE INTO music_playlist_ops (user_id, op_id, rev, created_at) VALUES (?, ?, ?, ?)",
    ).run(userId, opId, nextRev, now);
    // op 日志只用于重试去重，留 30 天足够（超过之后重发同一条早已是陈旧请求）。
    db.prepare("DELETE FROM music_playlist_ops WHERE user_id = ? AND created_at < ?").run(
      userId,
      now - 30 * 24 * 60 * 60 * 1000,
    );
    return { rev: nextRev, updatedAt: now, data: nextData, changed: true, duplicate: false };
  }

  app.get("/api/music/playlists", async (req: any, res: any) => {
    const userId = String(req.query?.userId ?? req.headers["x-user-id"] ?? "").trim();
    if (!userId) return res.status(401).json({ error: "缺少 userId" });
    if (!(await verifyUserIdentity(req, res, userId, "读取歌单"))) return;
    try {
      const row = getDb()
        .prepare("SELECT data, updated_at, rev FROM music_playlists WHERE user_id = ?")
        .get(userId) as any;
      if (!row) return res.json({ ok: true, data: null, updatedAt: 0, rev: 0 });
      res.json({ ok: true, data: row.data, updatedAt: row.updated_at, rev: Number(row.rev ?? 0) });
    } catch (err: any) {
      console.error("[Music] 歌单读取失败:", err?.message ?? err);
      res.status(500).json({ error: "读取歌单失败" });
    }
  });

  // 旧的整份覆盖入口：服务器管理后必须关掉，否则旧包一推就把服务器权威结果盖回去。
  app.put("/api/music/playlists", async (_req: any, res: any) => {
    res.status(410).json({
      error: "歌单同步已改为服务器管理，请更新 LxAI 后再改歌单或红心",
      code: "PLAYLIST_OPS_REQUIRED",
    });
  });

  app.post("/api/music/playlists/op", async (req: any, res: any) => {
    const userId = String(req.body?.userId ?? req.headers["x-user-id"] ?? "").trim();
    if (!userId) return res.status(401).json({ error: "缺少 userId" });
    if (!(await verifyUserIdentity(req, res, userId, "修改歌单"))) return;
    const opId = String(req.body?.opId ?? "").trim();
    if (!opId || opId.length > 96) return res.status(400).json({ error: "缺少操作编号 opId" });
    const clientSid = String(req.headers["x-client-session-id"] ?? "").trim();
    try {
      const db = getDb();
      let out: ReturnType<typeof applyMusicPlaylistOp>;
      db.exec("BEGIN IMMEDIATE");
      try {
        out = applyMusicPlaylistOp(db, userId, opId, req.body ?? {});
        db.exec("COMMIT");
      } catch (txErr) {
        try { db.exec("ROLLBACK"); } catch { /* 事务已结束 */ }
        throw txErr;
      }
      if (out.changed) {
        try {
          pushToUser(userId, "music_playlists_changed", {
            updatedAt: out.updatedAt,
            rev: out.rev,
            from: clientSid,
          });
        } catch (pushErr: any) {
          console.warn("[Music] 歌单变更推送失败:", pushErr?.message ?? pushErr);
        }
      }
      res.json({
        ok: true,
        rev: out.rev,
        updatedAt: out.updatedAt,
        data: out.data,
        duplicate: out.duplicate,
      });
    } catch (err: any) {
      if (err instanceof MusicPlaylistOpError) {
        return res.status(err.status).json({ error: err.message });
      }
      console.error("[Music] 歌单操作失败:", err?.message ?? err);
      res.status(500).json({ error: "保存歌单失败" });
    }
  });

  /**
   * 播放。⚠️ 这个端点**只认票据**，不认 `x-client-session-id` ——
   * 播放器（Android MediaPlayer / Windows MediaPlayer）不会带自定义头。
   * 票据里带 userId，所以下面那句 `row.user_id !== owner` 是「票据与行归属」的
   * 二次核对：万一有人拿 A 的票据猜 B 的 id，这里会拦下。
   *
   * Range 必须支持：否则播放器无法拖动进度条（Android 会直接拒绝播放 mp3）。
   */
  app.get("/api/music/stream/:id", async (req: any, res: any) => {
    const trackId = String(req.params.id || "").trim();
    const ticket = String(req.query?.t || "").trim();
    if (!trackId || !ticket) return res.status(403).json({ error: "缺少播放票据" });
    const claim = verifyMusicTicket(ticket);
    if (!claim || claim.trackId !== trackId) {
      return res.status(403).json({ error: "播放票据无效或已过期，请刷新曲库", code: "BAD_TICKET" });
    }
    let row: any;
    try {
      row = getDb()
        .prepare("SELECT id, user_id, ext, mime, size FROM music_tracks WHERE id = ?")
        .get(trackId) as any;
    } catch (err: any) {
      console.error("[Music] 读取曲目失败:", err?.message ?? err);
      return res.status(500).json({ error: "读取曲目失败" });
    }
    if (!row) return res.status(404).json({ error: "曲目不存在" });
    if (row.user_id !== claim.userId) {
      // 票据是真的，但那张票不是这个账号的 —— 明确拒绝，别假装 404 糊弄
      console.warn(`[Music] 拒绝跨账号取流：票据属于 ${claim.userId}，曲目属于 ${row.user_id}`);
      return res.status(403).json({ error: "无权访问该曲目", code: "CROSS_USER" });
    }

    const ext = String(row.ext || "");
    if (!/^[a-z0-9]+$/i.test(ext)) return res.status(500).json({ error: "曲目记录异常" });
    const full = path.join(musicUserDir(row.user_id), `${row.id}.${ext}`);
    let stat: ReturnType<typeof fsSync.statSync>;
    try {
      stat = fsSync.statSync(full);
    } catch {
      // 行在、文件没了 —— 说清楚，别让播放器只看到一句 "source error"
      return res.status(410).json({ error: "音频文件已不存在，请重新上传", code: "FILE_GONE" });
    }

    const total = stat.size;
    const etag = `"${row.id}-${total}"`;
    res.setHeader("Content-Type", row.mime || MUSIC_EXT_MIME[`.${ext}`] || "application/octet-stream");
    res.setHeader("Accept-Ranges", "bytes");
    res.setHeader("ETag", etag);
    // private：票据是短期的，不该被任何中间缓存长期留存
    res.setHeader("Cache-Control", "private, max-age=3600");
    // 逐字节比对用 head；命中就让播放器用本地缓存
    const inm = String(req.headers["if-none-match"] || "");
    if (inm && inm === etag) return res.status(304).end();

    const range = String(req.headers.range || "");
    if (!range) {
      res.setHeader("Content-Length", String(total));
      if (req.method === "HEAD") return res.status(200).end();
      return fsSync.createReadStream(full).pipe(res);
    }

    // `bytes=start-end` / `bytes=start-`
    const m = /^bytes=(\d*)-(\d*)$/.exec(range.trim());
    if (!m) {
      res.setHeader("Content-Range", `bytes */${total}`);
      return res.status(416).end();
    }
    let start: number;
    let end: number;
    if (m[1] === "" && m[2] === "") {
      res.setHeader("Content-Range", `bytes */${total}`);
      return res.status(416).end();
    } else if (m[1] === "") {
      // 尾部 N 字节（Windows MediaPlayer 有时会这么探）
      const suffix = Number(m[2]);
      if (!Number.isFinite(suffix) || suffix <= 0) {
        res.setHeader("Content-Range", `bytes */${total}`);
        return res.status(416).end();
      }
      start = Math.max(0, total - suffix);
      end = total - 1;
    } else {
      start = Number(m[1]);
      end = m[2] === "" ? total - 1 : Math.min(Number(m[2]), total - 1);
    }
    if (!Number.isFinite(start) || !Number.isFinite(end) || start > end || start >= total) {
      res.setHeader("Content-Range", `bytes */${total}`);
      return res.status(416).end();
    }
    res.status(206);
    res.setHeader("Content-Range", `bytes ${start}-${end}/${total}`);
    res.setHeader("Content-Length", String(end - start + 1));
    if (req.method === "HEAD") return res.end();
    fsSync.createReadStream(full, { start, end }).pipe(res);
  });

  /**
   * 歌词（2026-12-13）。存在 music_tracks 同一行，键就是曲目 id。
   *
   * 三个路由都走 verifyUserIdentity，且 SQL 一律带 `user_id = ?`：
   * 拿别人的 id 来读/写只会得到「不存在」，碰不到别人的歌词。
   */
  const MUSIC_LYRICS_MAX_BYTES = 256 * 1024;

  app.get("/api/music/:id/lyrics", async (req: any, res: any) => {
    const trackId = String(req.params.id || "").trim();
    const userId = String(req.query?.userId ?? req.headers["x-user-id"] ?? "").trim();
    if (!userId) return res.status(401).json({ error: "缺少 userId" });
    if (!(await verifyUserIdentity(req, res, userId, "读取歌词"))) return;
    try {
      const row = getDb()
        .prepare("SELECT lyrics FROM music_tracks WHERE id = ? AND user_id = ?")
        .get(trackId, userId) as any;
      if (!row || !row.lyrics) return res.status(404).json({ error: "这首歌没有歌词" });
      res.json({ ok: true, lrc: row.lyrics });
    } catch (err: any) {
      console.error("[Music] 歌词读取失败:", err?.message ?? err);
      res.status(500).json({ error: "读取歌词失败" });
    }
  });

  app.put("/api/music/:id/lyrics", async (req: any, res: any) => {
    const trackId = String(req.params.id || "").trim();
    const userId = String(req.body?.userId ?? req.headers["x-user-id"] ?? "").trim();
    if (!userId) return res.status(401).json({ error: "缺少 userId" });
    if (!(await verifyUserIdentity(req, res, userId, "上传歌词"))) return;
    const lrc = typeof req.body?.lrc === "string" ? req.body.lrc : "";
    if (!lrc) return res.status(400).json({ error: "缺少歌词内容" });
    // 256 KB：歌词通常 2–10 KB，这个上限防的是误选了大文本/音视频文件。
    if (Buffer.byteLength(lrc, "utf8") > MUSIC_LYRICS_MAX_BYTES) {
      return res.status(413).json({ error: "歌词文件过大" });
    }
    try {
      const db = getDb();
      // 服务器先核对一遍：没有这首歌（或不是这个账号的）就拒绝，不静默 200。
      const row = db
        .prepare("SELECT id FROM music_tracks WHERE id = ? AND user_id = ?")
        .get(trackId, userId) as any;
      if (!row) return res.status(404).json({ error: "服务器上没有这首歌，无法上传歌词" });
      db.prepare("UPDATE music_tracks SET lyrics = ? WHERE id = ? AND user_id = ?").run(lrc, trackId, userId);
      console.log(`[Music] ${userId} 上传歌词 ${trackId} (${Buffer.byteLength(lrc, "utf8")} B)`);
      res.json({ ok: true });
    } catch (err: any) {
      console.error("[Music] 歌词保存失败:", err?.message ?? err);
      res.status(500).json({ error: "保存歌词失败" });
    }
  });

  app.delete("/api/music/:id/lyrics", async (req: any, res: any) => {
    const trackId = String(req.params.id || "").trim();
    const userId = String(req.query?.userId ?? req.headers["x-user-id"] ?? "").trim();
    if (!userId) return res.status(401).json({ error: "缺少 userId" });
    if (!(await verifyUserIdentity(req, res, userId, "删除歌词"))) return;
    try {
      // 带 user_id：别人的 id 只会更新 0 行，不会清掉别人的歌词。
      getDb()
        .prepare("UPDATE music_tracks SET lyrics = NULL WHERE id = ? AND user_id = ?")
        .run(trackId, userId);
      res.json({ ok: true });
    } catch (err: any) {
      console.error("[Music] 歌词删除失败:", err?.message ?? err);
      res.status(500).json({ error: "删除歌词失败" });
    }
  });

  /**
   * 从一份歌单 JSON 里去掉满足 drop 的 key 的所有痕迹：trackIds / trackTitles / coverTrackId（2026-12-14）。
   * 返回新串；没有任何改动、或数据不是预期形状时返回 null（调用方原样保留，不冒险重写）。
   * 只动这三个字段，其它字段（name / createdAt / 未来新增的）原样保留。
   */
  function prunePlaylistData(raw: string, drop: (key: string) => boolean): string | null {
    let list: any;
    try {
      list = JSON.parse(raw);
    } catch {
      return null;
    }
    if (!Array.isArray(list)) return null;
    let changed = false;
    for (const p of list) {
      if (!p || typeof p !== "object") continue;
      if (Array.isArray(p.trackIds)) {
        const kept = p.trackIds.filter((k: any) => !(typeof k === "string" && drop(k)));
        if (kept.length !== p.trackIds.length) {
          p.trackIds = kept;
          changed = true;
        }
      }
      if (p.trackTitles && typeof p.trackTitles === "object" && !Array.isArray(p.trackTitles)) {
        for (const k of Object.keys(p.trackTitles)) {
          if (drop(k)) {
            delete p.trackTitles[k];
            changed = true;
          }
        }
      }
      if (typeof p.coverTrackId === "string" && p.coverTrackId && drop(p.coverTrackId)) {
        p.coverTrackId = "";
        changed = true;
      }
    }
    return changed ? JSON.stringify(list) : null;
  }

  app.delete("/api/music/:id", async (req: any, res: any) => {
    const trackId = String(req.params.id || "").trim();
    const userId = String(req.query?.userId ?? req.headers["x-user-id"] ?? "").trim();
    if (!userId) return res.status(401).json({ error: "缺少 userId" });
    if (!(await verifyUserIdentity(req, res, userId, "删除音乐"))) return;
    try {
      const db = getDb();
      // 带 user_id 条件：拿别人的 id 来删只会得到"不存在"，不会删掉别人的歌
      const row = db
        .prepare("SELECT id, user_id, ext, title FROM music_tracks WHERE id = ? AND user_id = ?")
        .get(trackId, userId) as any;
      if (!row) return res.status(404).json({ error: "曲目不存在" });
      // 2026-12-14：删行与「清歌单里指向它的 s:<id>」放进同一个事务。
      // node:sqlite 是同步 API，BEGIN IMMEDIATE…COMMIT 之间没有 await，
      // 不会和同账号并发的 PUT /api/music/playlists 交错（PUT 也在事务里读写）。
      // ⚠️ 只清 `s:<id>`、不清 `h:<sha256>`：h: 是内容身份，别的设备可能还有那份本地文件。
      let playlistsPruned = false;
      let prunedRev = 0;
      const prunedAt = Date.now();
      db.exec("BEGIN IMMEDIATE");
      try {
        db.prepare("DELETE FROM music_tracks WHERE id = ? AND user_id = ?").run(trackId, userId);
        const pl = db.prepare("SELECT data, rev FROM music_playlists WHERE user_id = ?").get(userId) as any;
        if (pl && typeof pl.data === "string") {
          const deadKey = `s:${row.id}`;
          const next = prunePlaylistData(pl.data, (k) => k === deadKey);
          if (next !== null) {
            prunedRev = Number(pl.rev ?? 0) + 1;
            db.prepare("UPDATE music_playlists SET data = ?, updated_at = ?, rev = ? WHERE user_id = ?").run(
              next,
              prunedAt,
              prunedRev,
              userId,
            );
            playlistsPruned = true;
          }
        }
        db.exec("COMMIT");
      } catch (txErr) {
        try { db.exec("ROLLBACK"); } catch { /* 事务已结束 */ }
        throw txErr;
      }
      if (playlistsPruned) {
        // 让同账号其它设备重新拉歌单；from 为空 = 所有设备都拉（发起删除的那台也要对齐）。
        try {
          pushToUser(userId, "music_playlists_changed", { updatedAt: prunedAt, rev: prunedRev, from: "" });
        } catch (pushErr: any) {
          console.warn("[Music] 歌单变更推送失败:", pushErr?.message ?? pushErr);
        }
      }
      try {
        const ext = String(row.ext || "");
        if (/^[a-z0-9]+$/i.test(ext)) {
          fsSync.unlinkSync(path.join(musicUserDir(userId), `${row.id}.${ext}`));
        }
      } catch { /* 文件本来就不在 */ }
      // 封面是**独立文件**（`<id>.cover`，见 ensureMusicCover），不是音频的一部分。
      // 删歌不删它就会永久留成孤儿图（库里已无对应行，也没有任何清理入口）。
      // ⚠️ 单独一层 try：封面本来就没抠出来时，不能因此让删除看起来失败。
      try {
        fsSync.unlinkSync(path.join(musicUserDir(userId), `${row.id}.cover`));
      } catch { /* 没有封面文件 */ }
      console.log(`[Music] ${userId} 删除《${row.title ?? row.id}》`);
      res.json({ ok: true });
    } catch (err: any) {
      console.error("[Music] 删除失败:", err?.message ?? err);
      res.status(500).json({ error: "删除失败" });
    }
  });

  /**
   * ── SSRF 防护（2026-10-06 实测发现并修复）──────────────────────────
   *
   * `/api/funasr-transcribe`、`/api/asr/transcribe`、`/api/asr/speech-to-text`
   * 是**代理**端点：客户端把 endpoint/target 传上来，中继照着去请求（这样 App 不必
   * 把 ASR 密钥交给第三方 CORS）。问题在于那个地址**完全由请求方指定**，而原实现
   * 只做"补前缀、补路径"，**没有任何地址校验**。
   *
   * 实测（本机起诱饵服务，让中继去请求它）：中继**确实发出**了请求，而且把上传的
   * 文件一起转发了 —— 这就是标准的 SSRF。可被用来打内网（`http://192.168.x.x`）、
   * 云元数据（`http://169.254.169.254/…`：这台机器成了"跳板"）、本机其它服务。
   *
   * 防护策略（按顺序）：
   *   1. 只允许 http/https，禁掉 file:/gopher:/dict: 这类协议；
   *   2. 显式白名单（`ASR_ALLOWED_HOSTS` 环境变量）直接放行 —— 本机 ASR 这类
   *      私有地址必须由部署者自己显式声明，**不预设任何内网例外**；
   *   3. 字面 IP 是内网/回环/链路本地/唯一本地（含 IPv6 的 `::1`、`fc00::/7`、
   *      `fe80::/10`，以及 `::ffff:` 映射形式）→ 拒绝；
   *   4. 域名先解析一遍，解析结果命中上面任何一类 → 拒绝（挡 `localhost`、
   *      `*.internal`，以及"域名指向内网"）；
   *   5. 请求**不跟随重定向** —— 否则公网地址可以 302 到内网绕过以上全部检查。
   *
   * ⚠️ 别把"字符串黑名单"当成防护（原代码的思路）：大小写、进制、IPv6 映射写法
   * 都能绕过去，必须解析成真实 IP 再判。
   */
  const ASR_ALLOWED_HOSTS = new Set(
    (process.env.ASR_ALLOWED_HOSTS || "")
      .split(",")
      .map((s) => s.trim().toLowerCase())
      .filter(Boolean),
  );

  const isBlockedIp = (rawIp: string): boolean => {
    // 注意剥掉方括号：Node 的 `new URL(...).hostname` 对 IPv6 是**带方括号**的
    // （实测 `new URL('http://[::ffff:127.0.0.1]:1/').hostname === '[::ffff:7f00:1]'`）。
    const v = rawIp.trim().toLowerCase().replace(/^\[|\]$/g, "");
    if (v === "::1" || v === "::") return true;
    const v4 = v.startsWith("::ffff:") ? v.slice(7) : v;

    // IPv4 点分十进制
    const m = v4.match(/^(\d{1,3})\.(\d{1,3})\.(\d{1,3})\.(\d{1,3})$/);
    if (m) {
      const [a, b] = [Number(m[1]), Number(m[2])];
      if (a === 0 || a === 10) return true; // 0.0.0.0/8、10/8
      if (a === 127) return true; // 回环
      if (a === 169 && b === 254) return true; // 链路本地（含云元数据 169.254.169.254）
      if (a === 172 && b >= 16 && b <= 31) return true; // 172.16/12
      if (a === 192 && b === 168) return true; // 192.168/16
      if (a === 100 && b >= 64 && b <= 127) return true; // CGNAT
      if (a >= 224) return true; // 组播/保留
      return false;
    }

    // ⚠️ IPv4-mapped IPv6 的**十六进制**写法：Node 把 `::ffff:127.0.0.1` 规范化为
    // `::ffff:7f00:1`，`::ffff:10.0.0.7` 变成 `::ffff:a00:7` —— 只按前缀
    // （fc/fd/fe8x）判断**认不出来**，等于给内网留了一条绕过路径（实测发现）。
    // 这里把后两段十六进制还原成 IPv4 再判。
    const mapped = v.match(/^::ffff:([0-9a-f]{1,4}):([0-9a-f]{1,4})$/);
    if (mapped) {
      const hi = parseInt(mapped[1], 16);
      const lo = parseInt(mapped[2], 16);
      const ip4 = `${(hi >> 8) & 0xff}.${hi & 0xff}.${(lo >> 8) & 0xff}.${lo & 0xff}`;
      if (isBlockedIp(ip4)) return true;
    }

    // IPv6 唯一本地 fc00::/7、链路本地 fe80::/10
    if (/^f[cd]/.test(v) || /^fe[89ab]/.test(v)) return true;
    return false;
  };

  const ssrfViolation = async (target: string): Promise<string> => {
    const t = (target || "").trim();
    if (!t) return "empty";
    if (ASR_ALLOWED_HOSTS.size > 0) {
      try {
        if (ASR_ALLOWED_HOSTS.has(new URL(t).hostname.toLowerCase())) return "";
      } catch {
        /* 解析失败走下面统一判定 */
      }
    }
    let u: URL;
    try {
      u = new URL(t);
    } catch {
      return "URL 解析失败";
    }
    if (u.protocol !== "http:" && u.protocol !== "https:") {
      return `协议 ${u.protocol} 不允许（只放行 http/https）`;
    }
    // 带用户名/密码的 URL：既没必要，又会把凭证原样转给第三方（`user:pass@host`）。
    // 现在是被 fetch 抛 500 挡住的，这里提前拦住并给出可读原因。
    if (u.username || u.password) {
      return "URL 不允许携带用户名/密码";
    }
    const host = u.hostname.replace(/^\[|\]$/g, "").toLowerCase();
    if (!host) return "缺少主机名";
    // 字面 IP：直接判
    if (/^[0-9a-f:.]+$/.test(host) && isBlockedIp(host)) return `目标地址属于内网/回环（${host}）`;
    // 域名：解析后判（挡 localhost / *.internal / 域名指向内网）
    if (!/^[0-9a-f:.]+$/.test(host)) {
      if (host === "localhost" || host.endsWith(".localhost") || host.endsWith(".internal") || host.endsWith(".local")) {
        return `本地主机名不允许（${host}）`;
      }
      try {
        const addrs = await dns.promises.lookup(host, { all: true });
        for (const a of addrs) {
          if (isBlockedIp(a.address)) return `域名 ${host} 解析到内网地址（${a.address}）`;
        }
      } catch {
        return `域名 ${host} 无法解析`;
      }
    }
    return "";
  };

  /**
   * ── ASR 代理专用请求：把「校验过的地址」和「实际连的地址」绑成同一个 ──────
   *
   * 为什么不能再直接用 `fetch`：`ssrfViolation()` 先解析一次域名、`fetch` 连接时
   * **会再解析一次** —— 中间这段窗口里攻击者可以让 DNS 改指向内网（DNS 重绑定 /
   * TOCTOU），预检就白做了。
   *
   * `http(s).request` 的 `lookup` 选项正好解决这个：**解析结果直接交给连接使用**，
   * 没有第二次解析。我们在这里对解析出的每个地址再判一次内网，命中就报错并把
   * 连接掐掉 —— 于是"解析 → 校验 → 连接"变成一次原子操作。
   *
   * 顺带把重定向语义也定死：**不跟随**（3xx 原样返回给调用方），
   * 与之前 `fetch(..., { redirect:'manual' })` 的行为保持一致。
   */
  /**
   * requestAsrPinned 的返回形状 —— 只保留调用方真正用到的四个成员
   * （`ok` / `status` / `statusText` / `text()`）。不要求完整实现 `Response`，
   * 否则为了类型对齐得凭空造出 clone/body/arrayBuffer 等一堆用不到的东西。
   */
  type AsrProxyResponse = {
    ok: boolean;
    status: number;
    statusText: string;
    headers: { get(n: string): string | null };
    text(): Promise<string>;
  };

  const requestAsrPinned = (
    target: string,
    headers: Record<string, string>,
    body: Buffer,
  ): Promise<AsrProxyResponse> => {
    return new Promise((resolve, reject) => {
      let u: URL;
      try {
        u = new URL(target);
      } catch (e: any) {
        return reject(new Error(`URL 解析失败：${e?.message ?? e}`));
      }
      const isHttps = u.protocol === "https:";
      /**
       * 连接阶段的 DNS 校验（防 DNS 重绑定）。
       *
       * ⚠️ 关键细节：Node 调用这个钩子时，`options` 里可能带 **`all: true`**
       * （实测它传的是 `{hints:0, all:true}`）—— 那种情况下**回调必须给数组**
       * `cb(null, [{address, family}])`，给单个地址会让 net 层直接抛
       * `ERR_INVALID_IP_ADDRESS: Invalid IP address: undefined`（排查了好一会儿）。
       * 所以这里按 `all` 标志分两种回法。
       */
      const lookup: any = (
        hostname: string,
        options: any,
        cb: (err: Error | null, address?: any, family?: number) => void,
      ) => {
        const wantAll = !!(options && options.all);
        const family = typeof options === "number" ? options : options?.family || 0;
        dns.lookup(hostname, { all: true }, (err, addresses) => {
          if (err) return cb(err);
          const list = (Array.isArray(addresses) ? addresses : []).map((a: any) => ({
            address: String(a.address),
            family: Number(a.family) === 6 ? 6 : 4,
          }));
          if (!list.length) return cb(new Error(`域名 ${hostname} 无法解析`));
          for (const a of list) {
            if (isBlockedIp(a.address)) {
              console.warn(
                `[Security] 连接阶段拦下内网地址（疑似 DNS 重绑定）：${hostname} → ${a.address}`,
              );
              return cb(new Error(`解析到内网地址 ${a.address}，已拒绝连接`));
            }
          }
          if (wantAll) return cb(null, list);
          cb(null, list[0].address, list[0].family);
        });
      };

      const reqFn = u.protocol === "https:" ? httpsRequest : httpRequest;
      const req = reqFn(
        {
          protocol: u.protocol,
          hostname: u.hostname,
          port: u.port || (isHttps ? 443 : 80),
          path: `${u.pathname}${u.search}`,
          method: "POST",
          headers: { ...headers, "Content-Length": String(body.length) },
          lookup,
          timeout: 120_000,
        },
        (res) => {
          const chunks: Buffer[] = [];
          res.on("data", (c) => chunks.push(c as Buffer));
          res.on("end", () => {
            const buf = Buffer.concat(chunks);
            resolve({
              ok: (res.statusCode ?? 0) >= 200 && (res.statusCode ?? 0) < 300,
              status: res.statusCode ?? 0,
              statusText: res.statusMessage ?? "",
              headers: { get: (n: string) => (res.headers as any)[n.toLowerCase()] ?? null },
              text: async () => buf.toString("utf8"),
            });
          });
        },
      );
      req.on("error", reject);
      req.on("timeout", () => req.destroy(new Error("转写服务响应超时")));
      req.end(body);
    });
  };

  // Universal Proxy route for Voice Transcription (FunASR, SenseVoice & OpenAI/Whisper compatible APIs)
  app.post(["/api/funasr-transcribe", "/api/asr/transcribe", "/api/asr/speech-to-text"], upload.any(), async (req, res) => {
    let file: any = null;
    try {
      file = (req.files as any)?.[0] || req.file;
      const rawEndpoint = (req.query.endpoint as string) || (req.query.target as string) || (req.body?.endpoint as string) || (req.body?.target as string) || "";

      // 【安全】身份校验：这个端点是**开放的出站代理**，不加校验的话任何人都能拿
      // 它当免费代理去请求公网（消耗本机带宽/被当中转跳板）。校验要在读完文件之后
      // 做，这样被拒时能顺手把临时文件删掉（multer 已经落盘了）。
      if (!(await verifyUserIdentity(req, res, (req.query.userId as string) || "", "语音转写代理"))) {
        if (file?.path) {
          try {
            await fs.unlink(file.path);
          } catch {
            /* 清理失败不影响拒绝 */
          }
        }
        return;
      }
      if (!rawEndpoint) {
        return res.status(400).json({ error: "Missing endpoint/target parameter" });
      }
      if (!file) {
        return res.status(400).json({ error: "No file uploaded" });
      }

      const apiKey = (req.headers["x-asr-api-key"] as string) || 
                     (req.headers["x-api-key"] as string) || 
                     (req.headers["authorization"]?.replace(/^Bearer\s+/i, "")) || 
                     (req.query.apiKey as string) || 
                     (req.body?.apiKey as string) || "";

      let model = (req.query.model as string) || (req.headers["x-asr-model"] as string) || (req.body?.model as string) || "";

      let sanitized = rawEndpoint.trim();
      if (sanitized.startsWith('ws://')) {
        sanitized = sanitized.replace('ws://', 'http://');
      } else if (sanitized.startsWith('wss://')) {
        sanitized = sanitized.replace('wss://', 'https://');
      } else if (!sanitized.startsWith('http://') && !sanitized.startsWith('https://')) {
        if (
          sanitized.startsWith('localhost') || 
          sanitized.startsWith('127.0.0.1') || 
          sanitized.startsWith('192.168.') || 
          sanitized.startsWith('10.') || 
          sanitized.startsWith('172.') ||
          /^(\d{1,3}\.){3}\d{1,3}/.test(sanitized)
        ) {
          sanitized = `http://${sanitized}`;
        } else {
          sanitized = `https://${sanitized}`;
        }
      }

      // SSRF 校验：地址完全由请求方指定，必须先确认它**不是内网/本机**才发请求。
      // 放在这里（而不是更早）是因为此时 sanitized 已经补齐了协议与路径。
      const ssrfReason = await ssrfViolation(sanitized);
      if (ssrfReason) {
        console.warn(`[Security] 拒绝 ASR 代理请求（SSRF 防护）：${ssrfReason}；目标 = ${sanitized.slice(0, 120)}`);
        if (file?.path) {
          try {
            await fs.unlink(file.path);
          } catch {
            /* 清理失败不影响拒绝 */
          }
        }
        return res.status(403).json({
          error: `该转写地址不被允许：${ssrfReason}`,
          code: "SSRF_BLOCKED",
        });
      }

      // Check if this is an OpenAI/Whisper compatible endpoint
      const isOpenAiCompatible = 
        sanitized.includes('/audio/transcriptions') ||
        sanitized.includes('openai.com') ||
        sanitized.includes('groq.com') ||
        sanitized.includes('siliconflow.cn') ||
        sanitized.includes('dashscope.aliyuncs.com') ||
        sanitized.endsWith('/v1') ||
        sanitized.endsWith('/v1/') ||
        !!model;

      // Auto-append /audio/transcriptions if user provided a base URL for an OpenAI compatible provider, 
      // but only if it's not already there.
      const alreadyHasPath = sanitized.includes('/audio/transcriptions');
      if (isOpenAiCompatible && !alreadyHasPath) {
        sanitized = sanitized.replace(/\/+$/, '');
        if (sanitized.includes('dashscope.aliyuncs.com')) {
          if (!sanitized.includes('/compatible-mode/v1')) {
            sanitized = `${sanitized}/compatible-mode/v1/audio/transcriptions`;
          } else {
            sanitized = `${sanitized}/audio/transcriptions`;
          }
        } else if (sanitized.includes('groq.com')) {
          if (!sanitized.includes('/openai/v1') && !sanitized.includes('/v1')) {
            sanitized = `${sanitized}/openai/v1/audio/transcriptions`;
          } else {
            sanitized = `${sanitized}/audio/transcriptions`;
          }
        } else if (sanitized.endsWith('/v1')) {
          sanitized = `${sanitized}/audio/transcriptions`;
        } else if (!sanitized.includes('/v1/')) {
          sanitized = `${sanitized}/v1/audio/transcriptions`;
        } else {
          sanitized = `${sanitized}/audio/transcriptions`;
        }
      }

      const fileBuffer = await fs.readFile(file.path);
      const fileName = file.originalname || "audio.wav";
      const mimeType = file.mimetype || "audio/wav";

      const headers: Record<string, string> = {};
      if (apiKey) {
        headers["Authorization"] = `Bearer ${apiKey}`;
      }
      
      var response: AsrProxyResponse;

      if (isOpenAiCompatible) {
        if (!model) {
          if (sanitized.includes('siliconflow')) {
            model = 'FunAudioLLM/SenseVoiceSmall';
          } else if (sanitized.includes('groq')) {
            model = 'whisper-large-v3';
          } else if (sanitized.includes('dashscope')) {
            model = 'sensevoice-v1';
          } else {
            model = 'whisper-1';
          }
        }

        const form = new FormData();
        form.append('model', model);
        form.append('file', fileBuffer, {
          filename: fileName,
          contentType: mimeType,
          knownLength: fileBuffer.length
        });

        const formHeaders = form.getHeaders();
        const formBuffer = form.getBuffer();

        response = await requestAsrPinned(
          sanitized,
          { ...headers, ...formHeaders },
          formBuffer,
        );
      } else {
        // Fallback for non-OpenAI compatible endpoints (FunASR C++ / Python server)
        const form = new FormData();
        form.append("audio_in", fileBuffer, { filename: fileName, contentType: mimeType });
        form.append("file", fileBuffer, { filename: fileName, contentType: mimeType });
        form.append("wav_name", fileName);
        form.append("wav_format", "wav");
        form.append("is_itn", "1");
        
        const formHeaders = form.getHeaders();
        const formBuffer = form.getBuffer();

        response = await requestAsrPinned(
          sanitized,
          { ...headers, ...formHeaders },
          formBuffer,
        );
      }

      // Clean up local temp file
      try {
        if (file && file.path) {
          await fs.unlink(file.path);
        }
      } catch (err) {
        console.error("Failed to delete temp proxy file:", err);
      }

      if (!response.ok) {
        const errorText = await response.text();
        console.error(`[ASR Proxy] Error from target server: ${response.status} - ${errorText}`);
        return res.status(response.status).json({ 
          error: `转写服务返回状态码 ${response.status}: ${errorText.substring(0, 300)}` 
        });
      }

      const responseText = await response.text();
      try {
        const data = JSON.parse(responseText);
        res.json(data);
      } catch {
        res.json({ text: responseText });
      }
    } catch (error: any) {
      console.error("[ASR Proxy] Exception:", error);
      if (file && file.path) {
        try {
          await fs.unlink(file.path);
        } catch (_) {}
      }
      res.status(500).json({ error: error.message || "Failed to proxy ASR request" });
    }
  });

  // Agent Status & Bridge APIs (Dual-Channel: HTTP Long-Polling + WebSocket)
  app.post("/api/agent/register", async (req, res) => {
    try {
      if (!requireBridgeEventE2e(req, res)) return;
      if (req.body?.clientInfo?.e2e !== true) {
        return res.status(426).json({
          success: false,
          code: "BRIDGE_TOO_OLD",
          error: "电脑端桥接版本过旧：已启用端到端签名（E2E），请更新电脑端 App / 桥接脚本后重试",
        });
      }
      const token = ((req.body?.token as string) || "").trim();
      // 不再回退到 default_agent_token：默认值 = 公共秘密，等于没有鉴权
      if (!isPlausibleAgentToken(token)) {
        console.warn("[Security] 拒绝注册：非法或默认 Agent Token");
        return res.status(401).json({ error: "无效的 Agent Token，请在 App 中生成配对口令后重试" });
      }
      const clientInfo = req.body?.clientInfo || {};
      const clientName = clientInfo.name || "LxAI-Bridge-Local";

      // 绑定归属；未能归属任何账号的 token 一律拒绝注册，
      // 避免"孤儿 bridge 显示已连接、但手机端永远查不到"的假在线。
      //
      // ⚠️ 2026-11-17 修（#42 ⑪ 收尾时发现的两个副作用）：
      //
      // ① **原来的 `console.log("Agent registered via HTTP")` 打在校验之前** ——
      //    假 token 也会打这一行，日志看起来像"注册成功了"，排查时会严重误导。
      //    移到真正登记成功之后再打。
      //
      // ② **原来无条件重试 12 次（每次 sleep 1 秒）** —— 那是为了熬过
      //    「中继刚启动、settings.json（6.6MB）还没加载完」这个窗口期。
      //    但它对**每一个查不到归属的 token** 都生效，于是未认证请求能让服务端
      //    白挂 12 秒；并发几十个就能把中继拖住（实测：我自己用假 token 打这个
      //    端点，10 秒超时了还没返回）。改成**先看设置加载好了没**：
      //      · 没加载好（启动期）→ 才重试，最多 12 秒；
      //      · 已加载好 → 立即 403，一秒都不等。
      //    这样真桥接在启动期的体验不变，假 token 立刻被打回。
      let ownerUserId = await resolveTokenOwnerUserId(token);
      if (!ownerUserId) {
        let settingsReady = false;
        try {
          const allSettings = await loadSettingsFile();
          settingsReady = !!allSettings && Object.keys(allSettings).length > 0;
        } catch {
          settingsReady = false;
        }
        if (!settingsReady) {
          // 启动期：给 settings 加载留时间（桥接这次注册的 HTTP 超时是 15 秒，留 3 秒余量）
          for (let attempt = 0; !ownerUserId && attempt < 12; attempt++) {
            await new Promise((resolve) => setTimeout(resolve, 1000));
            ownerUserId = await resolveTokenOwnerUserId(token);
          }
        }
        if (!ownerUserId) {
          if (!settingsReady) {
            console.warn("[Security] 注册暂缓：设置尚未加载完成（中继启动中），返回 503 让桥接稍后重试");
            return res.status(503).json({
              error: "中继正在启动中，账号归属尚未加载完成，请稍后重试",
              transient: true,
              retryAfterMs: 3000,
            });
          }
          console.warn(`\x1b[33m[Security] 拒绝注册：该 Token 未绑定任何账号（${maskToken(token)}）\x1b[0m`);
          return res.status(403).json({
            error: "该 Agent Token 未绑定任何账号，请在 App 中重新扫码配对或使用 App 显示的 Token",
          });
        }
      }

      // ⚠️ 日志移到归属确认之后：到这里说明这枚 token 是真的属于某个账号
      console.log(`\x1b[32m[Agent Hub] Agent registered via HTTP [${maskToken(token)}] (${clientName}, mode: ${clientInfo.mode || 'polling'})\x1b[0m`);
      let agent = connectedAgents.get(token);
      if (!agent) {
        agent = {
          token,
          ownerUserId,
          clientName,
          connectedAt: Date.now(),
          lastPing: Date.now(),
          mode: clientInfo.mode || 'polling',
          pendingPollResolvers: [],
          queuedTasks: []
        };
        connectedAgents.set(token, agent);
      } else {
        agent.clientName = clientName;
        agent.lastPing = Date.now();
        agent.mode = clientInfo.mode || agent.mode || 'polling';
      }

      emitAgentStatusChange(token, true, ownerUserId, clientName);
      res.json({ success: true, token, registeredAt: agent.connectedAt });
    } catch (err: any) {
      res.status(500).json({ error: err.message || "Failed to register agent" });
    }
  });

  // Long-polling endpoint for local Python bridge agent
  app.get("/api/agent/poll", async (req, res) => {
    try {
      const token = ((req.query.token as string) || "").trim() || "";
      if (!isPlausibleAgentToken(token)) {
        return res.status(401).json({ error: "无效或缺失的 Agent Token" });
      }
      const timeoutSec = Math.min(60, Math.max(5, parseInt((req.query.timeout as string) || "25", 10)));

      let agent = connectedAgents.get(token);
      if (!agent) {
        /**
         * ⚠️ 2026-11-17 安全加固（审计 #42 ⑪）── 假 Agent 注册
         *
         * 原实现**只校验 token 格式**（长度 ≥16 + 字符白名单），然后就把它登记进
         * `connectedAgents` 并广播上线。于是任何人拿一个随机字符串
         * （`zzzzzzzzzzzzzzzz` 即可）调一次 poll，就能在服务端登记一个"在线 Agent"，
         * 让所有人看到假的桥接在线状态；更糟的是它会占据 `connectedAgents` 里
         * 对应 token 的位置 —— 一旦与真 token 撞上，任务会被投递给假 Agent。
         *
         * 现在：**首次登记必须能归属到真实账号**（`resolveTokenOwnerUserId`）。
         * 已登记的走内存里的 `ownerUserId`，不再读盘，所以正常桥接每 20~30 秒
         * 一次轮询不会有额外开销。
         */
        const ownerUserId = await resolveTokenOwnerUserId(token);
        if (!ownerUserId) {
          console.warn(`\x1b[33m[Security] 拒绝登记未知归属的 Agent Token（poll）: ${maskToken(token)}\x1b[0m`);
          return res.status(403).json({ error: "该 Agent Token 未绑定任何账号，请先在 App 中重新配对" });
        }
        agent = {
          token,
          ownerUserId,
          clientName: "LxAI-Bridge-Local",
          connectedAt: Date.now(),
          lastPing: Date.now(),
          mode: 'polling',
          pendingPollResolvers: [],
          queuedTasks: []
        } as any;
        connectedAgents.set(token, agent as any);
        emitAgentStatusChange(token, true, ownerUserId, agent.clientName);
      } else {
        agent.lastPing = Date.now();
      }

      // Check if there is already a task waiting in queue
      if (agent.queuedTasks && agent.queuedTasks.length > 0) {
        const task = agent.queuedTasks.shift();
        return res.json(task);
      }

      // Otherwise, hold connection open for long-polling
      let isResolved = false;
      const pollTimer = setTimeout(() => {
        if (!isResolved) {
          isResolved = true;
          if (agent?.pendingPollResolvers) {
            const idx = agent.pendingPollResolvers.indexOf(deliverTask);
            if (idx !== -1) agent.pendingPollResolvers.splice(idx, 1);
          }
          res.json({ type: "noop", timestamp: Date.now(), bootId: SERVER_BOOT_ID });
        }
      }, timeoutSec * 1000);

      const deliverTask = (taskPayload: any) => {
        if (!isResolved) {
          isResolved = true;
          clearTimeout(pollTimer);
          res.json(taskPayload);
        }
      };

      if (!agent.pendingPollResolvers) agent.pendingPollResolvers = [];
      agent.pendingPollResolvers.push(deliverTask);

      req.on("close", () => {
        if (!isResolved) {
          isResolved = true;
          clearTimeout(pollTimer);
          if (agent?.pendingPollResolvers) {
            const idx = agent.pendingPollResolvers.indexOf(deliverTask);
            if (idx !== -1) agent.pendingPollResolvers.splice(idx, 1);
          }
        }
      });
    } catch (err: any) {
      res.status(500).json({ error: err.message || "Failed to poll agent tasks" });
    }
  });

  // Agent task step update
  app.post("/api/agent/step", (req, res) => {
    try {
      if (!requireBridgeEventE2e(req, res)) return;
      const { taskId, step, token, kind, tool, detail, status, callId } = req.body;
      const bridgeMsg = e2eBridgeEventOf(req.body, "agent_step");
      if (token && connectedAgents.has(token)) {
        connectedAgents.get(token)!.lastPing = Date.now();
      }
      if (taskId && step) {
        io.emit("agent_task_step", { taskId, step, kind, tool, bridgeMsg });
        // 轮询模式也要把步骤喂给 SSE：以前只有 WS 模式的 agent_step 会发
        // generationEvents，桥接退到长轮询时 App 就完全看不到过程了。
        const pendingStep = pendingAgentTasks.get(taskId);
        if (pendingStep) {
          touchPendingAgentTask(taskId);
          generationEvents.emit(`step_${pendingStep.assistantMessageId}`, {
            taskId,
            step,
            detail,
            kind,
            tool,
            status,
            callId,
            bridgeMsg,
          });
        }
      }
      res.json({ success: true });
    } catch (err: any) {
      res.status(500).json({ error: err.message });
    }
  });

  // Agent task result report
  app.post("/api/agent/result", (req, res) => {
    try {
      if (!requireBridgeEventE2e(req, res)) return;
      const { taskId, success, steps, output, token } = req.body;
      const bridgeMsg = e2eBridgeEventOf(req.body, "agent_result");
      if (token && connectedAgents.has(token)) {
        connectedAgents.get(token)!.lastPing = Date.now();
      }
      const pending = pendingAgentTasks.get(taskId);
      if (pending) {
        clearTimeout(pending.timeoutId);
        pendingAgentTasks.delete(taskId);
        pending.resolve({
          success: success !== false,
          output: output || "",
          steps: steps || [],
          bridgeMsg,
        });
      }
      res.json({ success: true });
    } catch (err: any) {
      res.status(500).json({ error: err.message });
    }
  });

  // Agent heartbeat ping
  app.post("/api/agent/heartbeat", async (req, res) => {
    if (!requireBridgeEventE2e(req, res)) return;
    const token = ((req.body?.token as string) || "").trim() || "";
    if (!isPlausibleAgentToken(token)) {
      return res.status(401).json({ error: "无效或缺失的 Agent Token" });
    }
    let agent = connectedAgents.get(token);
    if (agent) {
      agent.lastPing = Date.now();
    } else {
      // 同 ⑪（见 poll 处的长注释）：首次登记必须能归属到真实账号
      const ownerUserId = await resolveTokenOwnerUserId(token);
      if (!ownerUserId) {
        console.warn(`\x1b[33m[Security] 拒绝登记未知归属的 Agent Token（heartbeat）: ${maskToken(token)}\x1b[0m`);
        return res.status(403).json({ error: "该 Agent Token 未绑定任何账号，请先在 App 中重新配对" });
      }
      agent = {
        token,
        ownerUserId,
        clientName: "LxAI-Bridge-Local",
        connectedAt: Date.now(),
        lastPing: Date.now(),
        mode: 'polling',
        pendingPollResolvers: [],
        queuedTasks: []
      } as any;
      connectedAgents.set(token, agent as any);
      emitAgentStatusChange(token, true, ownerUserId, agent.clientName);
    }
    res.json({ success: true, timestamp: Date.now(), bootId: SERVER_BOOT_ID });
  });

  // 桥接脚本下载。
  //
  // 2026-10-01 起只保留新路径。脚本早期叫 deepseek_bridge.py（文件名里带第三方商标字样），
  // 改名成 lxai_bridge.py 后曾同时挂三个旧别名做兼容；现已确认旧版 App 与历史教程都不再
  // 请求旧地址，那三个别名（/deepseek_bridge.py、/api/download/deepseek_bridge.py、
  // /api/download/bridge.py）随之下线 —— 免得继续对外分发带他人商标的文件名。
  app.get(["/lxai_bridge.py", "/api/download/lxai_bridge.py"], async (req, res) => {
    try {
      const scriptPath = path.resolve(process.cwd(), "lxai_bridge.py");
      const content = await fs.readFile(scriptPath, "utf-8");
      res.setHeader("Content-Type", "application/octet-stream");
      res.setHeader("Content-Disposition", 'attachment; filename="lxai_bridge.py"');
      res.setHeader("Cache-Control", "no-cache, no-store, must-revalidate");
      res.send(content);
    } catch (err: any) {
      res.status(404).send("File not found");
    }
  });

  // Dedicated API download route for Windows 1-Click .bat package
  app.get(["/api/download/run_bridge.bat", "/api/download/start.bat"], (req, res) => {
    const token = ((req.query.token as string) || "").trim();
    if (!isPlausibleAgentToken(token)) {
      return res.status(401).json({ error: "无效或缺失的 Agent Token" });
    }
    const harnessUrlRaw = ((req.query.harnessUrl as string) || "").trim();
    /**
     * ⚠️ 2026-11-17 安全加固（审计 #42 ⑨）
     *
     * 原来这里是 `((req.query.harnessUrl) || "http://127.0.0.1:3080").trim()` ——
     * **完全没校验就直接用**，而它会被原样插进 bat 的两处：
     *   `echo    本地 Harness: ${harnessUrl}`
     *   `python lxai_bridge.py … --harness-url "${harnessUrl}"`
     * 于是 `harnessUrl=http://x" & calc & "` 就能执行任意命令。
     *
     * 旁边 serverUrl 那条早就过了 safeScriptUrl、还写了注释说明威胁模型，
     * **却漏了同一行代码里的 harnessUrl** —— 典型的「修了一半」。
     *
     * 现在：显式传了就必须是合法 http/https 地址（禁引号/反斜杠/空白），
     * 不合法直接 400 拒绝，不静默回退到默认值（回退会让攻击者以为没生效）。
     */
    let harnessUrl: string;
    if (harnessUrlRaw) {
      const safe = safeScriptUrl(harnessUrlRaw);
      if (!safe) {
        return res.status(400).json({
          error: "harnessUrl 参数不是合法的 http/https 地址",
          code: "INVALID_HARNESS_URL",
        });
      }
      harnessUrl = safe;
    } else {
      harnessUrl = "http://127.0.0.1:3080";
    }
    
    // 【安全】这里原先用 `x-forwarded-proto` / `x-forwarded-host` 拼服务器地址 ——
    // 而这两个头**完全由请求方控制**，地址又会被原样插进 bat 的
    // `urlretrieve('<地址>/…')` 与 `--server "<地址>"` 里，等于给了一条命令注入路径
    // （2026-10-06 渗透测试发现）。改用服务端配置的 SERVER_BASE_URL：
    // 生成脚本本来就该指向本服务的对外地址，不需要听客户端的。
    const serverUrl = safeScriptUrl(SERVER_BASE_URL) || SERVER_BASE_URL.split("?")[0];

    const batContent = `@echo off
chcp 65001 >nul
title LxAI 本地 Agent 桥接服务
echo ======================================================================
echo    LxAI 本地 Agent 桥接一键启动脚本 (会话自动管理增强版)
echo    服务器地址: ${serverUrl}
echo    本地 Harness: ${harnessUrl}
echo ======================================================================
echo.

where python >nul 2>nul
if %errorlevel% neq 0 (
    echo [错误] 未检测到 Python 环境，请先安装 Python 3.8+ 并勾选 Add to PATH！
    pause
    exit /b 1
)

echo [1/3] 正在检查依赖库 (websockets, aiohttp, urllib3)...
python -m pip install websockets aiohttp urllib3 -q --disable-pip-version-check 2>nul

echo [2/3] 正在同步下载最新的 lxai_bridge.py 桥接程序...
python -c "import urllib.request; urllib.request.urlretrieve('${serverUrl}/api/download/lxai_bridge.py', 'lxai_bridge.py')" 2>nul

if not exist "lxai_bridge.py" (
    echo [警告] 自动下载失败，将尝试使用本地已有的 lxai_bridge.py...
)

echo [3/3] 正在启动桥接服务并连接调度中心...
echo.
python lxai_bridge.py --server "${serverUrl}" --token "${token}" --harness-url "${harnessUrl}"
if %errorlevel% neq 0 (
    echo.
    echo 桥接服务异常退出，请检查上方日志。
    pause
)
`;
    res.setHeader("Content-Type", "application/octet-stream");
    res.setHeader("Content-Disposition", 'attachment; filename="run_bridge.bat"');
    res.setHeader("Cache-Control", "no-cache, no-store, must-revalidate");
    res.send(toCrlf(batContent));
  });

  app.get("/api/agent/status", async (req, res) => {
    const token = ((req.query.token as string) || "").trim() || "";
    if (!isPlausibleAgentToken(token)) {
      return res.status(401).json({ error: "无效或缺失的 Agent Token" });
    }
    // 越权校验：App 需自报 userId，token 不属于该用户时一律拒绝
    const ownershipError = await verifyAgentOwnership(token, (req.query.userId as string) || "");
    if (ownershipError) {
      return res.status(ownershipError.status).json({ error: ownershipError.error, online: false });
    }

    const agent = connectedAgents.get(token);
    const isOnline = agent && (
      (agent.ws && agent.ws.readyState === WSWebSocket.OPEN) ||
      (Date.now() - agent.lastPing < 45000)
    );

    if (isOnline) {
      res.json({
        online: true,
        clientName: agent.clientName,
        connectedAt: agent.connectedAt,
        mode: agent.mode,
        // 不再用假值兜底：取不到真实工作区就返回空数组，交由客户端提示“未取到”
        workspaces: agent.workspaces ?? [],
        sessions: agent.sessions ?? []
      });
    } else {
      res.json({ online: false, workspaces: [], sessions: [] });
    }
  });

  // Get agent workspaces and active session list
  app.get("/api/agent/sessions", async (req, res) => {
    try {
      const token = ((req.query.token as string) || "").trim() || "";
      if (!isPlausibleAgentToken(token)) {
        return res.status(401).json({ error: "无效或缺失的 Agent Token" });
      }
      // 越权校验：token 必须属于自报的 userId
      const ownershipError = await verifyAgentOwnership(token, (req.query.userId as string) || "");
      if (ownershipError) {
        return res.status(ownershipError.status).json({ error: ownershipError.error, online: false, workspaces: [], sessions: [] });
      }
      const agent = connectedAgents.get(token);
      const isOnline = agent && (
        (agent.ws && agent.ws.readyState === WSWebSocket.OPEN) ||
        (Date.now() - agent.lastPing < 60000)
      );

      if (agent && agent.ws && agent.ws.readyState === WSWebSocket.OPEN) {
        try {
          const reqId = `sess_req_${Date.now()}`;
          const p = new Promise<any>((resolve) => {
            const timer = setTimeout(() => resolve(null), 2500);
            const l = (raw: any) => {
              try {
                const msg = JSON.parse(raw.toString());
                if (msg.type === "sessions_result") {
                  clearTimeout(timer);
                  agent.ws?.off("message", l);
                  resolve(msg);
                }
              } catch {}
            };
            agent.ws?.on("message", l);
          });
          agent.ws.send(JSON.stringify({ type: "get_sessions", reqId }));
          const result = await p;
          if (result) {
            if (result.workspaces && Array.isArray(result.workspaces)) agent.workspaces = result.workspaces;
            if (result.sessions && Array.isArray(result.sessions)) agent.sessions = result.sessions;
          }
        } catch {}
      }

      res.json({
        online: !!isOnline,
        workspaces: agent?.workspaces || [],
        sessions: agent?.sessions || [],
        // 模型也一并下发：App 的「智能体调度模型」下拉此前列的是 deepseek-chat /
        // deepseek-reasoner 这类本地 Agent 宿主根本不存在的模型，选中后 selectModel
        // 必然失败。以电脑端目录为准，App 才有真选项可选。
        models: agent?.models || [],
        clientName: agent?.clientName || "LxAI-Bridge-Local"
      });
    } catch (err: any) {
      res.json({
        online: false,
        // 取不到就返回空数组：客户端据此显示空白框，而不是显示一个假的工作区
        workspaces: [],
        sessions: [],
        models: [],
        clientName: "LxAI-Bridge-Local",
        error: err.message
      });
    }
  });

  // Reset user active session
  app.post("/api/agent/reset-session", (req, res) => {
    const { userId, token } = req.body || {};
    const targetToken = (token || "").trim() || "";
    if (!isPlausibleAgentToken(targetToken)) {
      return res.status(401).json({ error: "无效或缺失的 Agent Token" });
    }
    const agent = connectedAgents.get(targetToken);
    if (agent && agent.activeUserSessions && userId) {
      agent.activeUserSessions.delete(userId);
    }
    res.json({ success: true });
  });

  /**
   * 通过中继把「立即切换权限预设 / 思考深度」转发给本地桥接，并把结果原样带回。
   *
   * 为什么要单独做：以前这两项只在"下一轮对话开始时"由桥接顺手带给宿主，
   * 而且失败会被静默吞掉 —— App 上点了看着像生效，实际没变。现在按需即时下发，
   * 成功/失败都能回到界面。
   */
  app.post("/api/agent/session-option", async (req, res) => {
    try {
      const { token, userId, kind, sessionId, permission, reasoningEffort, model } = req.body || {};
      const targetToken = (token || "").trim();
      if (!isPlausibleAgentToken(targetToken)) {
        return res.status(401).json({ error: "无效或缺失的 Agent Token" });
      }
      const ownerId = await resolveTokenOwnerUserId(targetToken);
      if (!ownerId || (userId && String(userId).trim() && String(userId).trim() !== ownerId)) {
        return res.status(403).json({ error: "该 Token 不属于当前账号" });
      }
      const e2e = requireCommandE2e(req, res);
      if (!e2e) return;
      const agent = connectedAgents.get(targetToken);
      if (!agent || !agent.ws || agent.ws.readyState !== WSWebSocket.OPEN) {
        return res.status(503).json({ success: false, error: "电脑端桥接未在线，无法即时切换" });
      }
      const sid = (sessionId || "").toString().trim();
      if (!sid) {
        return res.status(400).json({ success: false, error: "缺少 sessionId：请先选择或新建会话" });
      }

      let wantType: string;
      let payload: Record<string, any>;
      let wantResult: string;
      if (kind === "permission") {
        wantType = "apply_session_permission";
        wantResult = "apply_session_permission_result";
        payload = { permission: (permission || "").toString().trim() };
      } else if (kind === "model") {
        wantType = "apply_session_model";
        wantResult = "apply_session_model_result";
        payload = {
          model: (model || "").toString().trim(),
          reasoningEffort: (reasoningEffort || "").toString().trim(),
        };
      } else {
        return res.status(400).json({ success: false, error: `不支持的 kind：${kind}（可选 permission / model）` });
      }

      const taskId = `apply_${kind}_${Date.now()}_${Math.random().toString(36).substring(2, 6)}`;
      const resultPromise = new Promise<any>((resolve) => {
        const timeout = setTimeout(() => {
          agent.ws?.off("message", listener);
          resolve({ success: false, message: "电脑端响应超时" });
        }, 8000);
        const listener = (raw: any) => {
          try {
            const msg = JSON.parse(raw.toString());
            if (msg.type === wantResult && (msg.taskId === taskId || !msg.taskId)) {
              clearTimeout(timeout);
              agent.ws?.off("message", listener);
              resolve(msg);
            }
          } catch {}
        };
        agent.ws?.on("message", listener);
      });

      agent.ws.send(JSON.stringify(e2eAttachCommand({
        type: wantType,
        taskId,
        sessionId: sid,
        harnessUrl: (req.body?.harnessUrl || "http://127.0.0.1:3080").toString(),
        ...payload,
      }, e2e)));

      const result = await resultPromise;
      if (rejectOldBridgeResult(res, result)) return;
      console.log(
        `[Agent Hub] 即时切换 ${kind}（会话 ${sid}）→ ${result.success ? "成功" : "失败"}：${result.message ?? ""}`,
      );
      if (!result.success) {
        // 用 200 + success:false 而不是 502：生产走 Cloudflare 隧道，5xx 会被它
        // 换成自己的错误页，App 只能看到 `error code: 502`，宿主给的中文原因
        // （例如 provider 不支持某个 reasoning effort）全丢。200 的正文不会被替换。
        // App 侧 SyncService.applyAgentSessionOption 本来就先判 success，
        // 所以 200 + false 仍按失败处理，并把 error 文案原样显示给用户。
        return res.json({ success: false, error: result.message || "本地 Agent 宿主未接受该设置", bridgeMsg: result });
      }
      return res.json({ success: true, kind, sessionId: sid, message: result.message ?? "", bridgeMsg: result });
    } catch (err: any) {
      res.status(500).json({ success: false, error: err?.message || "切换失败" });
    }
  });

  /**
   * 读取电脑端真实可用的权限预设列表（由本地 Agent 宿主的 permissionPresets 提供）。
   * App 据此显示真实可选项，避免再出现"填了一个宿主不认识的值"。
   */
  app.get("/api/agent/permission-presets", async (req, res) => {
    try {
      const targetToken = ((req.query.token || "") as string).trim();
      const userId = ((req.query.userId || "") as string).trim();
      if (!isPlausibleAgentToken(targetToken)) {
        return res.status(401).json({ error: "无效或缺失的 Agent Token" });
      }
      const ownerId = await resolveTokenOwnerUserId(targetToken);
      if (!ownerId || (userId && userId !== ownerId)) {
        return res.status(403).json({ error: "该 Token 不属于当前账号" });
      }
      const agent = connectedAgents.get(targetToken);
      if (!agent || !agent.ws || agent.ws.readyState !== WSWebSocket.OPEN) {
        return res.json({ success: false, online: false, presets: [] });
      }
      const taskId = `presets_${Date.now()}`;
      const resultPromise = new Promise<any>((resolve) => {
        const timeout = setTimeout(() => {
          agent.ws?.off("message", listener);
          resolve({ success: false, presets: [] });
        }, 6000);
        const listener = (raw: any) => {
          try {
            const msg = JSON.parse(raw.toString());
            if (msg.type === "permission_presets_result" && (msg.taskId === taskId || !msg.taskId)) {
              clearTimeout(timeout);
              agent.ws?.off("message", listener);
              resolve(msg);
            }
          } catch {}
        };
        agent.ws?.on("message", listener);
      });
      agent.ws.send(JSON.stringify({
        type: "get_permission_presets",
        taskId,
        harnessUrl: "http://127.0.0.1:3080",
      }));
      const result = await resultPromise;
      res.json({
        success: result.success === true,
        online: true,
        presets: Array.isArray(result.presets) ? result.presets : [],
        ...(result?.e2e ? { bridgeMsg: result } : {}),
      });
    } catch (err: any) {
      res.status(500).json({ error: err?.message || "读取权限预设失败" });
    }
  });

  // Create new session in the local agent host via bridge
  app.post("/api/agent/create-session", async (req, res) => {
    try {
      const { token, workspace, title, model } = req.body || {};
      const targetToken = (token || "").trim() || "";
      if (!isPlausibleAgentToken(targetToken)) {
        return res.status(401).json({ error: "无效或缺失的 Agent Token" });
      }
      const e2e = requireCommandE2e(req, res);
      if (!e2e) return;
      const agent = connectedAgents.get(targetToken);
      // 不再回退到 'deepseek-agent' 这个并不存在的预设工作区：
      // 传空表示"用电脑端宿主的默认工作区"，由桥接决定。
      const targetWs = (workspace || "").trim();
      const sessionTitle = (title || "").trim() || `新对话 ${new Date().toLocaleTimeString('zh-CN', { hour: '2-digit', minute: '2-digit' })}`;

      if (!agent) {
        // 桥接不在线时不伪造会话 id：伪造出来的 id 后面发消息必然失败，
        // 而且用户根本看不出问题出在哪。
        return res.status(503).json({
          success: false,
          online: false,
          error: "电脑端桥接未在线，无法新建会话"
        });
      }

      if (agent.ws && agent.ws.readyState === WSWebSocket.OPEN) {
        const createTaskId = `create_session_${Date.now()}_${Math.random().toString(36).substring(2, 6)}`;

        const createPromise = new Promise<any>((resolve) => {
          // 超时不再伪造会话 id：假 id 拿回去发消息必然失败，
          // 不如如实告诉用户"创建没成功，请稍后再试"。
          const timeout = setTimeout(() => {
            agent.ws?.off("message", listener);
            resolve({ type: "create_session_result", success: false, error: "电脑端创建会话超时（8 秒）" });
          }, 8000);

          const listener = (raw: any) => {
            try {
              const msg = JSON.parse(raw.toString());
              if ((msg.type === "create_session_result" || msg.type === "create_session_ack") && (msg.taskId === createTaskId || !msg.taskId)) {
                clearTimeout(timeout);
                agent.ws?.off("message", listener);
                resolve(msg);
              }
            } catch {}
          };
          agent.ws?.on("message", listener);
        });

        agent.ws.send(JSON.stringify(e2eAttachCommand({
          type: "create_session",
          taskId: createTaskId,
          workspace: targetWs,
          title: sessionTitle,
          model: model || "deepseek-chat"
        }, e2e)));

        const result = await createPromise;
        if (rejectOldBridgeResult(res, result)) return;
        const createdId = result?.sessionId || result?.session?.id || result?.session?.sessionId;
        if (result?.success === false || !createdId) {
          console.warn(
            `[Agent Hub] 新建会话失败: ${result?.error || "桥接未返回会话 id"}`,
          );
          return res.status(502).json({
            success: false,
            error: result?.error || "电脑端未能创建会话，请确认本地 Agent 宿主正常",
            bridgeMsg: result,
          });
        }
        if (result.workspaces && Array.isArray(result.workspaces)) agent.workspaces = result.workspaces;
        if (result.sessions && Array.isArray(result.sessions)) {
          agent.sessions = result.sessions;
        } else if (result.session) {
          const sid = result.sessionId || result.session.id;
          agent.sessions = [result.session, ...(agent.sessions || []).filter(s => (s.sessionId || s.id) !== sid)];
        }

        // ⚠️ 2026-11-17 安全加固（审计 #42 ④）── token 不再全局广播
        //
        // 原来这里是 `io.emit(...)`：`io.emit` 会被下面的包装镜像进 App 推送通道
        // 的 `pushToAll`，而 `pushToAll` **不按 userId 过滤** —— 于是每一个连着
        // /ws/app 的连接（包括别人手机上的 App）都会收到这条带**明文 token** 的
        // `agent_sessions_updated`。拿到 token 就能调 /api/agent/* 控制他人电脑。
        //
        // 改成按 token 归属发 `user_<ownerId>` room（包装层会走 pushToUser 过滤）。
        // 归属查不到时**宁可不推**：这条消息的价值是"刷新列表"，而泄漏 token
        // 的代价是"别人的电脑被控制"，两者完全不对称。
        const owner5526 = await resolveTokenOwnerUserId(targetToken);
        if (owner5526) {
          io.to(`user_${owner5526}`).emit("agent_sessions_updated", {
            token: targetToken,
            workspaces: agent.workspaces || [],
            sessions: agent.sessions || []
          });
        } else {
          console.warn(`[Security] agent_sessions_updated 归属未知，已跳过广播（token=${targetToken.slice(0, 7)}…）`);
        }

        console.log(`[Agent Hub] 已为工作区 ${targetWs || "(默认)"} 新建会话 ${createdId}`);
        return res.json({
          success: true,
          online: true,
          sessionId: createdId,
          session: result.session,
          sessions: agent.sessions,
          workspaces: agent.workspaces,
          bridgeMsg: result,
        });
      }

      // 长轮询模式：桥接不在 WS 上时无法即时创建，如实返回失败
      return res.status(503).json({
        success: false,
        online: false,
        error: "电脑端桥接当前不在实时通道上，无法新建会话"
      });
    } catch (err: any) {
      console.error("[Create Session API Error]", err);
      // 异常时同样不伪造会话 id 与假工作区
      res.status(500).json({
        success: false,
        error: err?.message || "新建会话失败",
      });
    }
  });

  // Sync sessions report from agent
  // ⚠️ 2026-11-17：handler 加了 `async` —— 下面要 await 查 token 归属（见 #42 ④）
  app.post("/api/agent/sync-sessions", async (req, res) => {
    try {
      if (!requireBridgeEventE2e(req, res)) return;
      const { token, workspaces, sessions, models } = req.body;
      const bridgeMsg = e2eBridgeEventOf(req.body, "sync_sessions");
      const targetToken = (token || "").trim() || "";
      if (!isPlausibleAgentToken(targetToken)) {
        return res.status(401).json({ error: "无效或缺失的 Agent Token" });
      }
      const agent = connectedAgents.get(targetToken);
      if (agent) {
        if (workspaces) agent.workspaces = workspaces;
        if (sessions) agent.sessions = sessions;
        if (models) agent.models = models;
        agent.lastPing = Date.now();
        // 同 #42 ④：按 token 归属发，不再 io.emit 全局广播（见上一处的长注释）
        const owner5573 = await resolveTokenOwnerUserId(targetToken);
        if (owner5573) {
          io.to(`user_${owner5573}`).emit("agent_sessions_updated", {
            token: targetToken,
            workspaces: agent.workspaces || [],
            sessions: agent.sessions || [],
            models: agent.models || [],
            bridgeMsg,
          });
        } else {
          console.warn(`[Security] agent_sessions_updated 归属未知，已跳过广播（token=${targetToken.slice(0, 7)}…）`);
        }
      }
      res.json({ success: true });
    } catch (err: any) {
      res.status(500).json({ error: err.message });
    }
  });

  // ==================== #7 电脑端 DSH 会话同步到 App（2026-12-23 改版） ====================
  //
  // 口径（用户 2026-12-23 拍板）：
  //   · 中继只存 DSH 的「会话目录」：id=`dsh:<dshSessionId>`、标题、工作区(cwd)、更新时间、归档状态。
  //   · DSH 的消息不落中继的库：桥接实时拿到的新消息走 /api/agent/dsh-live 只转发给在线设备；
  //     点开某个会话时 App 走 /api/agent/dsh-history 经中继向电脑端按需取，中继只转发不存。
  //   · 归档状态以电脑端 DSH 的归档集合为准；App 的归档 / 取消归档按钮经中继转发给桥接执行。
  // 鉴权用桥接 token 反查归属用户（与 /api/agent/sync-sessions 同一套）。
  app.post("/api/agent/import-dsh", async (req, res) => {
    try {
      if (!requireBridgeEventE2e(req, res)) return;
      const cleanToken = (req.body?.token || "").toString().trim();
      if (!isPlausibleAgentToken(cleanToken)) {
        return res.status(401).json({ error: "无效或缺失的 Agent Token" });
      }
      const ownerUserId = await resolveTokenOwnerUserId(cleanToken);
      if (!ownerUserId) {
        return res.status(403).json({ error: "Token 未绑定任何账号" });
      }
      const incomingSessions: any[] = Array.isArray(req.body?.sessions) ? req.body.sessions : [];
      // full=true：桥接发来的是电脑端此刻完整的 DSH 会话目录，中继里缺席的 dsh: 会话要一起清掉
      // （电脑端删掉的会话在 App 里也跟着消失）。目录之外的普通对话一条都不动。
      const full = req.body?.full === true;
      const DSH_SESSION_PREFIX = "dsh:";
      const toIso = (v: any, fallbackMs: number): string => {
        if (typeof v === "number" && Number.isFinite(v)) return new Date(v).toISOString();
        const t = Date.parse(String(v ?? ""));
        if (Number.isFinite(t)) return new Date(t).toISOString();
        return new Date(fallbackMs).toISOString();
      };

      let addedSessions = 0;
      let updatedSessions = 0;
      const removedIds: string[] = [];

      await withFileLock(SESSIONS_FILE, async () => {
        const allSessions = await loadSessions();
        if (!allSessions[ownerUserId]) allSessions[ownerUserId] = [];
        const before: any[] = allSessions[ownerUserId];
        const incomingById = new Map<string, any>();
        for (const s of incomingSessions) {
          const dshId = String(s?.id || s?.sessionId || "").trim();
          if (!dshId || dshId.length > 200) continue;
          const rawUpdated = typeof s.updatedAt === "number" ? s.updatedAt : Date.parse(String(s.updatedAt ?? ""));
          const nowMs = Number.isFinite(rawUpdated) ? rawUpdated : Date.now();
          incomingById.set(`${DSH_SESSION_PREFIX}${dshId}`, {
            appId: `${DSH_SESSION_PREFIX}${dshId}`,
            nowMs,
            title: String(s.title || "电脑端会话").slice(0, 200),
            workspace: s.cwd ? String(s.cwd) : null,
            archived: s.archived === true,
          });
        }
        const next: any[] = [];
        for (const prev of before) {
          const prevId = String(prev?.id || "");
          if (!prevId.startsWith(DSH_SESSION_PREFIX)) {
            next.push(prev);
            continue;
          }
          const inc = incomingById.get(prevId);
          if (!inc) {
            if (full) {
              // 刚由 App「在工作区新建会话」推进来的空会话可能赶在桥接下一轮目录之前到达：
              // 15 秒内的新行先不按「电脑端已删」清掉，给目录同步追上它的时间。
              const prevMs = Date.parse(String(prev.updatedAt || "")) || 0;
              if (Date.now() - prevMs < 15000) {
                next.push(prev);
                continue;
              }
              removedIds.push(prevId);
              continue;
            }
            next.push(prev);
            continue;
          }
          incomingById.delete(prevId);
          const prevMs = Date.parse(String(prev.updatedAt || "")) || 0;
          const row: any = { ...prev };
          // 2026-12-23：DSH 目录是 dsh: 会话的唯一真相 —— 标题（含 DSH 自动生成的标题）、
          // 工作区、归档状态都以电脑端目录为准，不再按 updatedAt 让 App 的乐观改名盖住 DSH。
          // updatedAt 只用于排序，取两者较新，避免刚在手机上改完名后时间往回跳。
          row.title = inc.title;
          row.updatedAt = new Date(Math.max(prevMs, inc.nowMs)).toISOString();
          row.workspace = inc.workspace;
          row.archived = inc.archived;
          if (
            row.title !== prev.title ||
            row.updatedAt !== prev.updatedAt ||
            (row.workspace ?? null) !== (prev.workspace ?? null) ||
            (prev.archived === true) !== (row.archived === true)
          ) {
            updatedSessions++;
          }
          next.push(row);
        }
        for (const inc of incomingById.values()) {
          next.push({
            id: inc.appId,
            title: inc.title,
            createdAt: toIso(inc.nowMs, Date.now()),
            updatedAt: toIso(inc.nowMs, Date.now()),
            model: "",
            workspace: inc.workspace,
            summary: null,
            lastSummarizedIndex: 0,
            isSynced: true,
            archived: inc.archived,
          });
          addedSessions++;
        }
        allSessions[ownerUserId] = next;
        if (addedSessions || updatedSessions || removedIds.length) {
          await saveSessions(allSessions);
        }
      });

      if (addedSessions || updatedSessions) {
        io.to(`user_${ownerUserId}`).emit("sessions_updated", { userId: ownerUserId });
      }
      // 电脑端删掉的 DSH 会话：对每一条发明确的删除指令（App 收到后只删本地缓存的那份）。
      for (const removedId of removedIds) {
        io.to(`user_${ownerUserId}`).emit("session_deleted", { userId: ownerUserId, sessionId: removedId });
      }
      res.json({ success: true, addedSessions, updatedSessions, removedSessions: removedIds.length });
    } catch (err: any) {
      console.error("[DSH Import] 失败:", err?.message ?? err);
      res.status(500).json({ error: "Failed to import DSH conversation directory" });
    }
  });

  // App 点开某个 DSH 会话时按需取消息：中继把请求转给电脑端桥接，拿到结果原样回给 App，自己不存。
  // 返回的消息 id 仍是 `dsh:<dshSessionId>:<seq>`，App 按 id + 内容去重后只落本地缓存。
  app.post(["/api/agent/dsh-live", "/api/agent/:backend/live"], async (req: any, res) => {
    try {
      if (!requireBridgeEventE2e(req, res)) return;
      const backend = String(req.params?.backend || req.body?.backend || "dsh").trim().toLowerCase();
      if (!/^[a-z0-9_-]{1,24}$/.test(backend)) return res.status(400).json({ error: "无效的 Agent 后端" });
      const cleanToken = (req.body?.token || "").toString().trim();
      if (!isPlausibleAgentToken(cleanToken)) {
        return res.status(401).json({ error: "无效或缺失的 Agent Token" });
      }
      const owner = await resolveTokenOwnerUserId(cleanToken);
      if (!owner) return res.status(403).json({ error: "Token 未绑定任何账号" });
      let rawSid = String(req.body?.sessionId || "").trim();
      if (rawSid.startsWith(`${backend}:`)) rawSid = rawSid.slice(backend.length + 1);
      if (rawSid.startsWith("dsh:")) rawSid = rawSid.slice(4);
      if (!rawSid) return res.status(400).json({ error: "缺少 sessionId" });
      const rawMsgs = Array.isArray(req.body?.messages) ? req.body.messages : [];
      const appSessionId = `${backend}:${rawSid}`;
      const messages = rawMsgs
        .filter((m: any) =>
          m && m.id && m.role &&
          (
            (typeof m.content === "string" && m.content.trim() !== "") ||
            (m.agentExecution && typeof m.agentExecution === "object") ||
            (typeof m.reasoningContent === "string" && m.reasoningContent.trim() !== "")
          ))
        .map((m: any) => {
          const out: any = {
            id: String(m.id),
            sessionId: appSessionId,
            role: m.role === "assistant" ? "assistant" : "user",
            content: typeof m.content === "string" ? String(m.content) : "",
            createdAt: m.createdAt || new Date().toISOString(),
          };
          // 镜像会话的助手过程消息：带思考/行动时间线一起转发，App 才能渲染
          // 与 App 发起任务同款的「深度思考 / 执行步骤 / 正文」气泡。
          if (typeof m.reasoningContent === "string" && m.reasoningContent) out.reasoningContent = m.reasoningContent;
          if (m.isAgentMode === true) out.isAgentMode = true;
          if (typeof m.status === "string") out.status = m.status;
          if (m.agentExecution && typeof m.agentExecution === "object") out.agentExecution = m.agentExecution;
          if (Array.isArray(m.dshEventSeqs)) out.dshEventSeqs = m.dshEventSeqs;
          return out;
        });
      // 只做实时转发，不写任何表。App 不在线/断网时这条广播会丢，下次点开会话时按需补拉。
      if (messages.length > 0) {
        // E2E：把桥接签名过的 dsh_messages 逻辑消息（type/sessionId/messages/e2e）原样带给 App 验签
        io.to(`user_${owner}`).emit("dsh_messages", {
          type: "dsh_messages",
          userId: owner,
          sessionId: appSessionId,
          messages,
          e2e: req.body?.e2e,
          // 桥接签名的原始逻辑消息（sessionId 为 DSH 原始 id，不带 dsh: 前缀）——App 验签后用 bridgeMsg.messages
          bridgeMsg: e2eBridgeEventOf(req.body, "dsh_messages"),
        });
      }
      res.json({ success: true, forwarded: messages.length });
    } catch (err: any) {
      console.error("[DSH Live] 失败:", err?.message ?? err);
      res.status(500).json({ error: "Failed to forward DSH messages" });
    }
  });

  // DSH 镜像会话实时过程帧：电脑端 DSH 自己发起的轮次（以及被 DSH 接管的排队/
  // 插话轮次）由桥接的 session/follow 旁观流转发到这里，只广播给在线设备、不落库。
  app.post(["/api/agent/dsh-stream", "/api/agent/:backend/stream"], async (req: any, res) => {
    try {
      if (!requireBridgeEventE2e(req, res)) return;
      const backend = String(req.params?.backend || req.body?.backend || "dsh").trim().toLowerCase();
      if (!/^[a-z0-9_-]{1,24}$/.test(backend)) return res.status(400).json({ error: "无效的 Agent 后端" });
      const cleanToken = (req.body?.token || "").toString().trim();
      if (!isPlausibleAgentToken(cleanToken)) {
        return res.status(401).json({ error: "无效或缺失的 Agent Token" });
      }
      const owner = await resolveTokenOwnerUserId(cleanToken);
      if (!owner) return res.status(403).json({ error: "Token 未绑定任何账号" });
      let rawSid = String(req.body?.sessionId || "").trim();
      if (rawSid.startsWith(`${backend}:`)) rawSid = rawSid.slice(backend.length + 1);
      if (rawSid.startsWith("dsh:")) rawSid = rawSid.slice(4);
      const events = Array.isArray(req.body?.events) ? req.body.events.slice(0, 160) : [];
      if (!rawSid || events.length === 0) {
        return res.status(400).json({ error: "缺少 sessionId 或 events" });
      }
      const appSessionId = `${backend}:${rawSid}`;
      io.to(`user_${owner}`).emit("dsh_stream", {
        type: "dsh_stream",
        userId: owner,
        sessionId: appSessionId,
        events,
        e2e: req.body?.e2e,
        // 桥接签名的原始逻辑消息（sessionId 为 DSH 原始 id，不带 dsh: 前缀）——App 验签后用 bridgeMsg.events
        bridgeMsg: e2eBridgeEventOf(req.body, "dsh_stream"),
      });
      res.json({ success: true, forwarded: events.length });
    } catch (err: any) {
      console.error("[DSH Stream] 失败:", err?.message ?? err);
      res.status(500).json({ error: "Failed to forward DSH stream events" });
    }
  });

  app.post(["/api/agent/dsh-history", "/api/agent/:backend/history"], async (req: any, res) => {
    try {
      const backend = String(req.params?.backend || req.body?.backend || "dsh").trim().toLowerCase();
      if (!/^[a-z0-9_-]{1,24}$/.test(backend)) return res.status(400).json({ error: "无效的 Agent 后端" });
      const userId = String(req.body?.userId || "").trim();
      const token = String(req.body?.token || "").trim();
      let rawSid = String(req.body?.sessionId || "").trim();
      if (rawSid.startsWith(`${backend}:`)) rawSid = rawSid.slice(backend.length + 1);
      if (rawSid.startsWith("dsh:")) rawSid = rawSid.slice(4);
      const limit = Math.max(1, Math.min(200, Number(req.body?.limit) || 60));
      if (!userId || !rawSid) return res.status(400).json({ error: "缺少 userId 或 sessionId" });
      if (!(await verifyUserIdentity(req, res, userId, "读取 DSH 会话消息"))) return;
      const e2e = requireCommandE2e(req, res);
      if (!e2e) return;
      if (!isPlausibleAgentToken(token)) return res.status(401).json({ error: "无效或缺失的 Agent Token" });
      const owner = await resolveTokenOwnerUserId(token);
      if (owner !== userId) return res.status(403).json({ error: "该桥接不属于当前账号" });
      const agent = connectedAgents.get(token);
      const ws = agent?.ws;
      if (!agent || !ws || ws.readyState !== WSWebSocket.OPEN) {
        return res.status(503).json({ error: "电脑端桥接未在线，暂时取不到这条 DSH 会话的消息" });
      }
      const isDsh = backend === "dsh";
      const msgType = isDsh ? "dsh_fetch_history" : "agent_history";
      const resultType = isDsh ? "dsh_history_result" : "agent_history_result";
      const taskId = `${backend}_history_${Date.now()}_${Math.random().toString(36).slice(2, 6)}`;
      ws.send(JSON.stringify(e2eAttachCommand({ type: msgType, taskId, backend, sessionId: rawSid, limit }, e2e)));
      console.log(`[DSH History] 已下发按需取历史 user=${userId} sid=${rawSid.slice(0, 20)}… task=${taskId}`);
      const result = await new Promise<any>((resolve) => {
        const timer = setTimeout(() => {
          ws.off("message", listener);
          resolve({ success: false, error: "电脑端读取会话超时" });
        }, 15000);
        const listener = (raw: any) => {
          try {
            const msg = JSON.parse(raw.toString());
            if ((msg.type === resultType || msg.type === "dsh_history_result" || msg.type === "agent_history_result") && msg.taskId === taskId) {
              clearTimeout(timer);
              ws.off("message", listener);
              resolve(msg);
            }
          } catch {}
        };
        ws.on("message", listener);
      });
      if (rejectOldBridgeResult(res, result)) return;
      if (result?.success === false || !Array.isArray(result?.messages)) {
        console.warn(`[DSH History] 桥接未返回有效结果 task=${taskId}: ${String(JSON.stringify(result)).slice(0, 160)}`);
        return res.status(502).json({ error: result?.error || "电脑端未能读取这条会话", bridgeMsg: result });
      }
      const appSessionId = `${backend}:${rawSid}`;
      const messages = result.messages
        .filter((m: any) => m && m.id && m.role && typeof m.content === "string" && m.content.trim() !== "")
        .map((m: any) => ({
          id: String(m.id),
          sessionId: appSessionId,
          role: m.role === "assistant" ? "assistant" : "user",
          content: String(m.content),
          createdAt: m.createdAt || new Date().toISOString(),
        }));
      res.json({ success: true, messages, bridgeMsg: result });
    } catch (err: any) {
      console.error("[DSH History] 失败:", err?.message ?? err);
      res.status(500).json({ error: "Failed to read DSH history" });
    }
  });

  // DSH 镜像会话的实时 Inbox（排队 / 插话）状态：直接问电脑端 DSH 的 session/state。
  // 中继只转发，不落库；App 用来显示和 DSH 网页一致的「排队消息」列表。
  app.post(["/api/agent/dsh-queue-state", "/api/agent/:backend/queue-state"], async (req: any, res) => {
    try {
      const backend = String(req.params?.backend || req.body?.backend || "dsh").trim().toLowerCase();
      if (!/^[a-z0-9_-]{1,24}$/.test(backend)) return res.status(400).json({ error: "无效的 Agent 后端" });
      const userId = String(req.body?.userId || "").trim();
      const token = String(req.body?.token || "").trim();
      let rawSid = String(req.body?.sessionId || "").trim();
      if (rawSid.startsWith(`${backend}:`)) rawSid = rawSid.slice(backend.length + 1);
      if (rawSid.startsWith("dsh:")) rawSid = rawSid.slice(4);
      if (!userId || !rawSid) return res.status(400).json({ error: "缺少 userId 或 sessionId" });
      if (!(await verifyUserIdentity(req, res, userId, "读取 DSH 队列状态"))) return;
      const e2e = requireCommandE2e(req, res);
      if (!e2e) return;
      if (!isPlausibleAgentToken(token)) return res.status(401).json({ error: "无效或缺失的 Agent Token" });
      const owner = await resolveTokenOwnerUserId(token);
      if (owner !== userId) return res.status(403).json({ error: "该桥接不属于当前账号" });
      const agent = connectedAgents.get(token);
      const ws = agent?.ws;
      if (!agent || !ws || ws.readyState !== WSWebSocket.OPEN) {
        return res.status(503).json({ error: "电脑端桥接未在线，暂时读不到 DSH 队列" });
      }
      const isDsh = backend === "dsh";
      const msgType = isDsh ? "dsh_queue_state" : "agent_queue_state";
      const resultType = isDsh ? "dsh_queue_state_result" : "agent_queue_state_result";
      const taskId = `${backend}_queue_state_${Date.now()}_${Math.random().toString(36).slice(2, 6)}`;
      ws.send(JSON.stringify(e2eAttachCommand({ type: msgType, taskId, backend, sessionId: rawSid }, e2e)));
      const result = await new Promise<any>((resolve) => {
        const timer = setTimeout(() => {
          ws.off("message", listener);
          resolve({ success: false, error: "电脑端读取队列超时" });
        }, 10000);
        const listener = (raw: any) => {
          try {
            const msg = JSON.parse(raw.toString());
            if ((msg.type === resultType || msg.type === "dsh_queue_state_result" || msg.type === "agent_queue_state_result") && msg.taskId === taskId) {
              clearTimeout(timer);
              ws.off("message", listener);
              resolve(msg);
            }
          } catch {}
        };
        ws.on("message", listener);
      });
      if (rejectOldBridgeResult(res, result)) return;
      if (result?.success !== true || !result?.state) {
        return res.status(502).json({ error: result?.error || "电脑端未能读取 DSH 队列状态", bridgeMsg: result });
      }
      return res.json({ success: true, state: result.state, bridgeMsg: result });
    } catch (err: any) {
      console.error("[DSH Queue State] 失败:", err?.message ?? err);
      return res.status(500).json({ error: "Failed to read DSH queue state" });
    }
  });

  // DSH 镜像会话发消息：直接调电脑端 DSH 的 session/prompt（mode=queue|steer）。
  // 不经过 App 本地 Agent 流式任务，这样 DSH 自己的排队/插话/原助手消息继续都由
  // DSH 会话状态机负责，电脑网页和 App 看到的是同一份队列。
  app.post(["/api/agent/dsh-prompt", "/api/agent/:backend/prompt"], async (req: any, res) => {
    try {
      const backend = String(req.params?.backend || req.body?.backend || "dsh").trim().toLowerCase();
      if (!/^[a-z0-9_-]{1,24}$/.test(backend)) return res.status(400).json({ error: "无效的 Agent 后端" });
      const userId = String(req.body?.userId || "").trim();
      const token = String(req.body?.token || "").trim();
      let rawSid = String(req.body?.sessionId || "").trim();
      if (rawSid.startsWith(`${backend}:`)) rawSid = rawSid.slice(backend.length + 1);
      if (rawSid.startsWith("dsh:")) rawSid = rawSid.slice(4);
      const prompt = String(req.body?.prompt || "");
      const images = Array.isArray(req.body?.images) ? req.body.images : [];
      const attachments = Array.isArray(req.body?.attachments) ? req.body.attachments : [];
      const mode = String(req.body?.mode || "queue").trim().toLowerCase() === "steer" ? "steer" : "queue";
      if (!userId || !rawSid) return res.status(400).json({ error: "缺少 userId 或 sessionId" });
      if (prompt.trim().length === 0 && images.length === 0 && attachments.length === 0) {
        return res.status(400).json({ error: "消息不能为空（需要文字、图片或附件）" });
      }
      if (!(await verifyUserIdentity(req, res, userId, "向 DSH 会话发送消息"))) return;
      const e2e = requireCommandE2e(req, res);
      if (!e2e) return;
      if (!isPlausibleAgentToken(token)) return res.status(401).json({ error: "无效或缺失的 Agent Token" });
      const owner = await resolveTokenOwnerUserId(token);
      if (owner !== userId) return res.status(403).json({ error: "该桥接不属于当前账号" });
      const agent = connectedAgents.get(token);
      const ws = agent?.ws;
      if (!agent || !ws || ws.readyState !== WSWebSocket.OPEN) {
        return res.status(503).json({ error: "电脑端桥接未在线，暂时不能发送" });
      }
      const isDsh = backend === "dsh";
      const msgType = isDsh ? "dsh_prompt" : "agent_prompt";
      const resultType = isDsh ? "dsh_prompt_result" : "agent_prompt_result";
      const taskId = `${backend}_prompt_${Date.now()}_${Math.random().toString(36).slice(2, 6)}`;
      ws.send(JSON.stringify(e2eAttachCommand({
        type: msgType,
        taskId,
        backend,
        sessionId: rawSid,
        prompt,
        images: images.slice(0, 12),
        attachments: attachments.slice(0, 12),
        mode,
      }, e2e)));
      const result = await new Promise<any>((resolve) => {
        const timer = setTimeout(() => {
          ws.off("message", listener);
          resolve({ success: false, error: "电脑端处理消息超时" });
        }, 20000);
        const listener = (raw: any) => {
          try {
            const msg = JSON.parse(raw.toString());
            if ((msg.type === resultType || msg.type === "dsh_prompt_result" || msg.type === "agent_prompt_result") && msg.taskId === taskId) {
              clearTimeout(timer);
              ws.off("message", listener);
              resolve(msg);
            }
          } catch {}
        };
        ws.on("message", listener);
      });
      if (rejectOldBridgeResult(res, result)) return;
      if (result?.success !== true) {
        return res.status(200).json({
          success: false,
          error: result?.error || "电脑端未能接收这条消息",
          code: result?.code || "",
          state: result?.state || null,
          bridgeMsg: result,
        });
      }
      return res.json({ success: true, mode, state: result?.state || null, bridgeMsg: result });
    } catch (err: any) {
      console.error("[DSH Prompt] 失败:", err?.message ?? err);
      return res.status(500).json({ error: "Failed to send DSH prompt" });
    }
  });

  // DSH 当前轮终止：走 session/cancel（只终止这一轮，保留 Inbox 里待处理消息）。
  app.post(["/api/agent/dsh-cancel", "/api/agent/:backend/cancel"], async (req: any, res) => {
    try {
      const backend = String(req.params?.backend || req.body?.backend || "dsh").trim().toLowerCase();
      if (!/^[a-z0-9_-]{1,24}$/.test(backend)) return res.status(400).json({ error: "无效的 Agent 后端" });
      const userId = String(req.body?.userId || "").trim();
      const token = String(req.body?.token || "").trim();
      let rawSid = String(req.body?.sessionId || "").trim();
      if (rawSid.startsWith(`${backend}:`)) rawSid = rawSid.slice(backend.length + 1);
      if (rawSid.startsWith("dsh:")) rawSid = rawSid.slice(4);
      if (!userId || !rawSid) return res.status(400).json({ error: "缺少 userId 或 sessionId" });
      if (!(await verifyUserIdentity(req, res, userId, "终止 DSH 当前轮次"))) return;
      const e2e = requireCommandE2e(req, res);
      if (!e2e) return;
      if (!isPlausibleAgentToken(token)) return res.status(401).json({ error: "无效或缺失的 Agent Token" });
      const owner = await resolveTokenOwnerUserId(token);
      if (owner !== userId) return res.status(403).json({ error: "该桥接不属于当前账号" });
      const agent = connectedAgents.get(token);
      const ws = agent?.ws;
      if (!agent || !ws || ws.readyState !== WSWebSocket.OPEN) {
        return res.status(503).json({ error: "电脑端桥接未在线，暂时不能终止" });
      }
      const isDsh = backend === "dsh";
      const msgType = isDsh ? "dsh_cancel" : "agent_cancel";
      const resultType = isDsh ? "dsh_cancel_result" : "agent_cancel_result";
      const taskId = `${backend}_cancel_${Date.now()}_${Math.random().toString(36).slice(2, 6)}`;
      ws.send(JSON.stringify(e2eAttachCommand({
        type: msgType,
        taskId,
        backend,
        sessionId: rawSid,
      }, e2e)));
      const result = await new Promise<any>((resolve) => {
        const timer = setTimeout(() => {
          ws.off("message", listener);
          resolve({ success: false, error: "电脑端终止操作超时" });
        }, 15000);
        const listener = (raw: any) => {
          try {
            const msg = JSON.parse(raw.toString());
            if ((msg.type === resultType || msg.type === "dsh_cancel_result" || msg.type === "agent_cancel_result") && msg.taskId === taskId) {
              clearTimeout(timer);
              ws.off("message", listener);
              resolve(msg);
            }
          } catch {}
        };
        ws.on("message", listener);
      });
      if (rejectOldBridgeResult(res, result)) return;
      if (result?.success !== true) {
        return res.status(200).json({
          success: false,
          error: result?.error || "电脑端未能终止当前轮次",
          state: result?.state || null,
          bridgeMsg: result,
        });
      }
      return res.json({ success: true, state: result?.state || null, bridgeMsg: result });
    } catch (err: any) {
      console.error("[DSH Cancel] 失败:", err?.message ?? err);
      return res.status(500).json({ error: "Failed to cancel DSH turn" });
    }
  });

  // DSH 排队消息操作：steer（插话发送）/ remove / edit，走 session/updateQueue。
  app.post(["/api/agent/dsh-queue-action", "/api/agent/:backend/queue-action"], async (req: any, res) => {
    try {
      const backend = String(req.params?.backend || req.body?.backend || "dsh").trim().toLowerCase();
      if (!/^[a-z0-9_-]{1,24}$/.test(backend)) return res.status(400).json({ error: "无效的 Agent 后端" });
      const userId = String(req.body?.userId || "").trim();
      const token = String(req.body?.token || "").trim();
      let rawSid = String(req.body?.sessionId || "").trim();
      if (rawSid.startsWith(`${backend}:`)) rawSid = rawSid.slice(backend.length + 1);
      if (rawSid.startsWith("dsh:")) rawSid = rawSid.slice(4);
      const itemId = String(req.body?.itemId || "").trim();
      const rawAction = req.body?.action;
      const kind = String(rawAction?.kind || "");
      if (!userId || !rawSid || !itemId) return res.status(400).json({ error: "缺少 userId、sessionId 或 itemId" });
      if (!["steer", "remove", "edit"].includes(kind)) return res.status(400).json({ error: "不支持的队列操作" });
      let action: any = { kind };
      if (kind === "edit") {
        const blocks = Array.isArray(rawAction?.content)
          ? rawAction.content
              .filter((b: any) => b && b.type === "text" && typeof b.text === "string")
              .map((b: any) => ({ type: "text", text: b.text }))
          : [];
        if (blocks.length === 0 || blocks.map((b: any) => b.text).join("").trim().length === 0) {
          return res.status(400).json({ error: "编辑内容不能为空" });
        }
        action = { kind, content: blocks };
      }
      if (!(await verifyUserIdentity(req, res, userId, "修改 DSH 排队消息"))) return;
      const e2e = requireCommandE2e(req, res);
      if (!e2e) return;
      if (!isPlausibleAgentToken(token)) return res.status(401).json({ error: "无效或缺失的 Agent Token" });
      const owner = await resolveTokenOwnerUserId(token);
      if (owner !== userId) return res.status(403).json({ error: "该桥接不属于当前账号" });
      const agent = connectedAgents.get(token);
      const ws = agent?.ws;
      if (!agent || !ws || ws.readyState !== WSWebSocket.OPEN) {
        return res.status(503).json({ error: "电脑端桥接未在线，暂时不能操作排队消息" });
      }
      const isDsh = backend === "dsh";
      const msgType = isDsh ? "dsh_queue_action" : "agent_queue_action";
      const resultType = isDsh ? "dsh_queue_action_result" : "agent_queue_action_result";
      const taskId = `${backend}_queue_action_${Date.now()}_${Math.random().toString(36).slice(2, 6)}`;
      ws.send(JSON.stringify(e2eAttachCommand({
        type: msgType,
        taskId,
        backend,
        sessionId: rawSid,
        itemId,
        action,
      }, e2e)));
      const result = await new Promise<any>((resolve) => {
        const timer = setTimeout(() => {
          ws.off("message", listener);
          resolve({ success: false, error: "电脑端处理队列操作超时" });
        }, 15000);
        const listener = (raw: any) => {
          try {
            const msg = JSON.parse(raw.toString());
            if ((msg.type === resultType || msg.type === "dsh_queue_action_result" || msg.type === "agent_queue_action_result") && msg.taskId === taskId) {
              clearTimeout(timer);
              ws.off("message", listener);
              resolve(msg);
            }
          } catch {}
        };
        ws.on("message", listener);
      });
      if (rejectOldBridgeResult(res, result)) return;
      if (result?.success !== true) {
        return res.status(200).json({
          success: false,
          error: result?.error || "电脑端未能完成队列操作",
          code: result?.code || "",
          state: result?.state || null,
          bridgeMsg: result,
        });
      }
      return res.json({ success: true, state: result?.state || null, bridgeMsg: result });
    } catch (err: any) {
      console.error("[DSH Queue Action] 失败:", err?.message ?? err);
      return res.status(500).json({ error: "Failed to update DSH queue item" });
    }
  });

  // App 上点「归档 / 取消归档」：转发给电脑端 DSH 执行（workspace/archiveSession / unarchiveSession），
  // 成功后同步更新中继里该会话目录行的 archived，再通知各设备对账。
  app.post(["/api/agent/dsh-archive-session", "/api/agent/:backend/archive-session"], async (req: any, res) => {
    try {
      const backend = String(req.params?.backend || req.body?.backend || "dsh").trim().toLowerCase();
      if (!/^[a-z0-9_-]{1,24}$/.test(backend)) return res.status(400).json({ error: "无效的 Agent 后端" });
      const userId = String(req.body?.userId || "").trim();
      const token = String(req.body?.token || "").trim();
      let rawSid = String(req.body?.sessionId || "").trim();
      if (rawSid.startsWith(`${backend}:`)) rawSid = rawSid.slice(backend.length + 1);
      if (rawSid.startsWith("dsh:")) rawSid = rawSid.slice(4);
      const archived = req.body?.archived === true;
      if (!userId || !rawSid) return res.status(400).json({ error: "缺少 userId 或 sessionId" });
      if (!(await verifyUserIdentity(req, res, userId, "归档 DSH 会话"))) return;
      const e2e = requireCommandE2e(req, res);
      if (!e2e) return;
      if (!isPlausibleAgentToken(token)) return res.status(401).json({ error: "无效或缺失的 Agent Token" });
      const owner = await resolveTokenOwnerUserId(token);
      if (owner !== userId) return res.status(403).json({ error: "该桥接不属于当前账号" });
      const agent = connectedAgents.get(token);
      const ws = agent?.ws;
      if (!agent || !ws || ws.readyState !== WSWebSocket.OPEN) {
        return res.status(503).json({ error: "电脑端桥接未在线，暂时不能归档 / 取消归档" });
      }
      const isDsh = backend === "dsh";
      const taskId = `${backend}_archive_${Date.now()}_${Math.random().toString(36).slice(2, 6)}`;
      const resultType = isDsh
        ? (archived ? "dsh_archive_session_result" : "dsh_unarchive_session_result")
        : (archived ? "agent_archive_session_result" : "agent_unarchive_session_result");
      const commandType = isDsh
        ? (archived ? "dsh_archive_session" : "dsh_unarchive_session")
        : (archived ? "agent_archive_session" : "agent_unarchive_session");
      ws.send(JSON.stringify(e2eAttachCommand({ type: commandType, taskId, backend, sessionId: rawSid }, e2e)));
      const result = await new Promise<any>((resolve) => {
        const timer = setTimeout(() => {
          ws.off("message", listener);
          resolve({ success: false, error: "电脑端处理超时" });
        }, 15000);
        const listener = (raw: any) => {
          try {
            const msg = JSON.parse(raw.toString());
            if ((msg.type === resultType || msg.type === "dsh_archive_session_result" || msg.type === "dsh_unarchive_session_result" || msg.type === "agent_archive_session_result" || msg.type === "agent_unarchive_session_result") && msg.taskId === taskId) {
              clearTimeout(timer);
              ws.off("message", listener);
              resolve(msg);
            }
          } catch {}
        };
        ws.on("message", listener);
      });
      if (rejectOldBridgeResult(res, result)) return;
      if (result?.success !== true) {
        return res.status(502).json({ error: result?.error || (archived ? "电脑端归档失败" : "电脑端取消归档失败"), bridgeMsg: result });
      }
      const appId = `${backend}:${rawSid}`;
      await withFileLock(SESSIONS_FILE, async () => {
        const allSessions = await loadSessions();
        const list = allSessions[userId] || [];
        const row = list.find((s: any) => s && s.id === appId);
        if (row) {
          row.archived = archived;
          allSessions[userId] = list;
          await saveSessions(allSessions);
        }
      });
      io.to(`user_${userId}`).emit("sessions_updated", { userId });
      res.json({ success: true, archived, bridgeMsg: result });
    } catch (err: any) {
      console.error("[DSH Archive] 失败:", err?.message ?? err);
      res.status(500).json({ error: "Failed to archive DSH session" });
    }
  });

  // 手机改 DSH 会话标题：转发给电脑端桥接调 DSH 0.3 的 session/rename，成功后再改中继目录。
  // DSH 自动生成的标题则走反方向 —— 桥接每轮把目录（含标题）全量同步上来。
  app.post(["/api/agent/dsh-rename-session", "/api/agent/:backend/rename-session"], async (req: any, res) => {
    try {
      const backend = String(req.params?.backend || req.body?.backend || "dsh").trim().toLowerCase();
      if (!/^[a-z0-9_-]{1,24}$/.test(backend)) return res.status(400).json({ error: "无效的 Agent 后端" });
      const userId = String(req.body?.userId || "").trim();
      const token = String(req.body?.token || "").trim();
      let rawSid = String(req.body?.sessionId || "").trim();
      if (rawSid.startsWith(`${backend}:`)) rawSid = rawSid.slice(backend.length + 1);
      if (rawSid.startsWith("dsh:")) rawSid = rawSid.slice(4);
      const title = String(req.body?.title || "").trim().slice(0, 200);
      if (!userId || !rawSid || !title) return res.status(400).json({ error: "缺少 userId、sessionId 或标题" });
      if (!(await verifyUserIdentity(req, res, userId, "重命名 DSH 会话"))) return;
      const e2e = requireCommandE2e(req, res);
      if (!e2e) return;
      if (!isPlausibleAgentToken(token)) return res.status(401).json({ error: "无效或缺失的 Agent Token" });
      const owner = await resolveTokenOwnerUserId(token);
      if (owner !== userId) return res.status(403).json({ error: "该桥接不属于当前账号" });
      const agent = connectedAgents.get(token);
      const ws = agent?.ws;
      if (!agent || !ws || ws.readyState !== WSWebSocket.OPEN) {
        return res.status(503).json({ error: "电脑端桥接未在线，暂时不能重命名" });
      }
      const isDsh = backend === "dsh";
      const msgType = isDsh ? "dsh_rename_session" : "agent_rename_session";
      const resultType = isDsh ? "dsh_rename_session_result" : "agent_rename_session_result";
      const taskId = `${backend}_rename_${Date.now()}_${Math.random().toString(36).slice(2, 6)}`;
      ws.send(JSON.stringify(e2eAttachCommand({ type: msgType, taskId, backend, sessionId: rawSid, title }, e2e)));
      const result = await new Promise<any>((resolve) => {
        const timer = setTimeout(() => {
          ws.off("message", listener);
          resolve({ success: false, error: "电脑端处理超时" });
        }, 15000);
        const listener = (raw: any) => {
          try {
            const msg = JSON.parse(raw.toString());
            if ((msg.type === resultType || msg.type === "dsh_rename_session_result" || msg.type === "agent_rename_session_result") && msg.taskId === taskId) {
              clearTimeout(timer);
              ws.off("message", listener);
              resolve(msg);
            }
          } catch {}
        };
        ws.on("message", listener);
      });
      if (rejectOldBridgeResult(res, result)) return;
      if (result?.success !== true) {
        return res.status(502).json({ error: result?.error || "电脑端重命名失败", bridgeMsg: result });
      }
      const appId = `${backend}:${rawSid}`;
      let updated = false;
      await withFileLock(SESSIONS_FILE, async () => {
        const allSessions = await loadSessions();
        const list = allSessions[userId] || [];
        const row = list.find((s: any) => s && s.id === appId);
        if (row) {
          row.title = title;
          // 排序时间只前进不后退；DSH 目录同步随后带回的标题才是最终权威。
          const prevMs = Date.parse(String(row.updatedAt || "")) || 0;
          row.updatedAt = new Date(Math.max(prevMs, Date.now())).toISOString();
          allSessions[userId] = list;
          await saveSessions(allSessions);
          updated = true;
        }
      });
      if (updated) io.to(`user_${userId}`).emit("sessions_updated", { userId });
      res.json({ success: true, title, bridgeMsg: result });
    } catch (err: any) {
      console.error("[DSH Rename] 失败:", err?.message ?? err);
      res.status(500).json({ error: "Failed to rename DSH session" });
    }
  });

  // Get agent models and reasoning levels
  app.get("/api/agent/models", (req, res) => {
    try {
      const token = (req.query.token as string || "").trim() || "";
      if (!isPlausibleAgentToken(token)) {
        return res.status(401).json({ error: "无效或缺失的 Agent Token" });
      }
      const agent = connectedAgents.get(token);
      if (agent && agent.models && agent.models.length > 0) {
        return res.json({ models: agent.models });
      }
      // Return fallback models if not populated yet
      res.json({
        models: [
          { id: "deepseek-v4-flash", name: "V4-Flash", reasoningEfforts: ["off", "low", "high", "max"], defaultEffort: "high" },
          { id: "deepseek-v4-pro", name: "V4-Pro", reasoningEfforts: ["off", "low", "high", "max"], defaultEffort: "high" },
          { id: "deepseek-v4-flash-vision-exp", name: "视觉实验版 (Flash Vision)", reasoningEfforts: ["off", "low", "high", "max"], defaultEffort: "high" },
          { id: "ep-20260824185630-nkdc7", name: "Doubao (豆包)", reasoningEfforts: [] }
        ]
      });
    } catch (err: any) {
      res.status(500).json({ error: err.message });
    }
  });

  // Agent waiting approval notification from polling bridge
  app.post("/api/agent/waiting-approval", (req, res) => {
    try {
      if (!requireBridgeEventE2e(req, res)) return;
      const { taskId, token, approval } = req.body;
      const bridgeMsg = e2eBridgeEventOf(req.body, "waiting_approval");
      const pending = pendingAgentTasks.get(taskId);
      if (pending) {
        touchPendingAgentTask(taskId);
        io.to(`user_${pending.userId}`).emit("agent_waiting_approval", {
          taskId,
          messageId: pending.assistantMessageId,
          approval,
          bridgeMsg,
        });
      } else {
        io.emit("agent_waiting_approval", { taskId, approval, bridgeMsg });
      }
      res.json({ success: true });
    } catch (err: any) {
      res.status(500).json({ error: err.message });
    }
  });

  // ── 选择框（宿主的 ask_user_question）→ App ─────────────────────
  //
  // 背景：ask_user_question 走的是宿主的「客户端 UI」能力（ctx.userQuestions），
  // 只有连到宿主的界面能应答；桥接脚本吃的是任务事件流，里面没有 question 事件，
  // 所以 App 在结构上永远收不到选择框。现在由宿主侧插件排队 + 桥接轮询转发，
  // 中继这里负责转投给 App 并把答复送回去。

  /**
   * 把一个挂起的选择框投递给该用户的所有在线端（手机/电脑 App）。
   *
   * 走 `io.to(user_x).emit` —— 推送通道的包装层会把它同时复制到 /ws/app，
   * 所以新事件不用再手写一份推送逻辑；同时按 questionId 存一份，供 App 重连补拉。
   */
  const deliverQuestionToUser = async (qToken: string, question: {
    questionId: string;
    sessionId?: string;
    questions: any[];
    state?: 'pending' | 'waiting' | 'orphaned';
    deferred?: boolean;
    /** 桥接签名过的原始消息（App 验签用；中继只透传） */
    bridgeMsg?: any;
  }) => {
    prunePendingQuestions();
    const agent = connectedAgents.get(qToken);
    let userId = "";
    if (agent?.activeUserSessions && agent.activeUserSessions.size > 0) {
      userId = Array.from(agent.activeUserSessions.keys())[0] || "";
    }
    if (!userId) {
      try {
        userId = (await resolveTokenOwnerUserId(qToken)) || "";
      } catch {
        userId = "";
      }
    }
    const payload = {
      questionId: question.questionId,
      sessionId: question.sessionId || "",
      questions: question.questions || [],
      state: question.state ?? (question.deferred === true ? 'orphaned' : 'pending'),
      deferred: (question.state ?? (question.deferred === true ? 'orphaned' : 'pending')) === 'orphaned',
      at: Date.now(),
      ...(question.bridgeMsg ? { bridgeMsg: question.bridgeMsg } : {}),
    };
    pendingQuestions.set(question.questionId, { ...payload, token: qToken, userId: userId || undefined });
    savePendingDecisions();
    // 诊断：选择框到底推给了谁。
    // 症状是"手机发起的提问，框只出在电脑上"—— 这种情况光看代码分不清是
    // （a）推送没发出去、（b）发给了错的 userId、（c）手机端压根没连推送通道。
    // 三者在现场唯一的区别就是下面这行里列出的连接。
    const qTargets = [...appSockets.values()].filter((c) => c.userId === userId);
    console.log(
      `[选择框] 推送 userId=${userId || "(空)"} question=${question.questionId} ｜ 推送通道连接：` +
        (qTargets.length
          ? qTargets
              .map((c) => `${c.deviceType}${c.ws.readyState === WSWebSocket.OPEN ? "(open)" : "(closed)"}`)
              .join(", ")
          : "无"),
    );
    if (userId) io.to(`user_${userId}`).emit("agent_question", payload);
    else io.emit("agent_question", payload);
    // 正在流式接收的那一轮也顺手带一份（推送通道没连上时 SSE 是唯一活路）
    for (const gen of activeGenerations.values()) {
      if (userId && gen.userId !== userId) continue;
      generationEvents.emit(`question_${gen.assistantMessageId}`, payload);
    }
  };

  app.post("/api/agent/waiting-question", (req, res) => {
    try {
      if (!requireBridgeEventE2e(req, res)) return;
      const { token, questionId, sessionId, questions, deferred, state } = req.body || {};
      const qid = (questionId || "").toString().trim();
      if (!qid) return res.status(400).json({ error: "缺少 questionId" });
      const qToken = (token || "").toString().trim();
      void deliverQuestionToUser(qToken, {
        questionId: qid,
        sessionId,
        questions: Array.isArray(questions) ? questions : [],
        state,
        deferred: deferred === true,
        bridgeMsg: e2eBridgeEventOf(req.body, "waiting_question"),
      });
      res.json({ success: true });
    } catch (err: any) {
      res.status(500).json({ error: err.message });
    }
  });

  // App 启动/重连时补拉：推送通道断线期间挂起的选择框不会丢
  app.get("/api/agent/pending-questions", async (req, res) => {
    try {
      prunePendingQuestions();
      const userId = ((req.query.userId as string) || "").trim();
      const token = ((req.query.token as string) || "").trim();

      // 【安全】认证 + 必须指明"要谁的"。
      // 原实现的过滤器是"参数为空就不过滤"：token / userId 都不传 → 返回**所有人**的
      // 待办。2026-10-06 沙箱实测：不登录就能拿到别人的 questionId / sessionId /
      // **Agent Token** / 问题原文（"真的要删除生产数据库备份吗？"这种）。
      // 现在：先过身份守卫（顺序/空值都对不上的直接 403），再强制按 userId 过滤。
      if (!(await verifyUserIdentity(req, res, userId, "读取待回答"))) return;
      const questions = [...pendingQuestions.values()].filter((item) => {
        if (item.userId !== userId) return false;
        // token 是账号级凭证，只用来做二次收窄（传了就得更精确地匹配）
        if (token && item.token && item.token !== token) return false;
        return true;
      });
      res.json({ success: true, questions });
    } catch (err: any) {
      res.status(500).json({ error: err.message });
    }
  });

  // App 上的答复 / 「在电脑上回答」→ 送回桥接 → 本地 Agent 宿主插件
  app.post("/api/agent/answer-question", (req, res) => {
    try {
      const { token, questionId, answers, decline } = req.body || {};
      const qid = (questionId || "").toString().trim();
      if (!qid) return res.status(400).json({ error: "缺少 questionId" });
      const pending = pendingQuestions.get(qid);
      // ⚠️ 2026-11-17（审计 #42 ⑧）：原写法是 `token || pending?.token` ——
      // **body 的 token 优先**，于是攻击者拿自己的 token + 别人的 questionId 就能
      // 替别人作答。改成 pending 优先，且 body 若也传了就必须一致。
      const pendingToken = ((pending?.token || "") as string).trim();
      const bodyToken = ((token || "") as string).trim();
      const targetToken = pendingToken || bodyToken;
      if (pendingToken && bodyToken && pendingToken !== bodyToken) {
        console.warn(`\x1b[31m[Security] answer-question 越权被拒绝: body token ≠ pending token（qid=${qid}）\x1b[0m`);
        return res.status(403).json({ error: "该问题不属于这个 Agent" });
      }
      if (!isPlausibleAgentToken(targetToken)) {
        return res.status(401).json({ error: "无效或缺失的 Agent Token" });
      }
      const agent = connectedAgents.get(targetToken);
      if (!agent) {
        return res.status(404).json({ error: "Agent not connected or offline" });
      }

      const e2e = requireCommandE2e(req, res);
      if (!e2e) return;
      const isDecline = decline === true;
      const payload = {
        type: isDecline ? "decline_question" : "answer_question",
        questionId: qid,
        answers: Array.isArray(answers) ? answers : [],
      };
      e2eAttachCommand(payload, e2e);

      if (agent.ws && agent.ws.readyState === WSWebSocket.OPEN) {
        agent.ws.send(JSON.stringify(payload));
      } else if (agent.pendingPollResolvers && agent.pendingPollResolvers.length > 0) {
        const resolver = agent.pendingPollResolvers.shift();
        if (resolver) resolver(payload);
      } else {
        if (!agent.queuedTasks) agent.queuedTasks = [];
        agent.queuedTasks.push(payload);
      }

      pendingQuestions.delete(qid);
      savePendingDecisions();
      io.emit("agent_question_resolved", {
        questionId: qid,
        reason: isDecline ? "declined" : "answered",
      });
      res.json({ success: true });
    } catch (err: any) {
      res.status(500).json({ error: err.message });
    }
  });

  // ── 审批（含文件沙箱升级）→ App ────────────────────────────────
  //
  // 与选择框完全对称的一条链路：宿主插件排队 → 桥接 1s 轮询 → 中继转投 App。
  //
  // 为什么必须补这条：审批原先只出现在"手机发起那一轮的 SSE 流"里，于是
  // 宿主网页端自己跑的任务、以及文件沙箱越权升级（sandbox_permissions）产生的
  // 审批，手机侧永远收不到 —— 而插件侧会一直挂着等，电脑前的人只看到卡死。

  /** 挂起中的审批：approvalId → 载荷（重连补拉用，带 TTL 清理）。 */
  const pendingApprovals = new Map<string, {
    approvalId: string;
    sessionId?: string;
    tool: string;
    reason?: string;
    at: number;
    token?: string;
    userId?: string;
    /** 与选择框同一套状态机（pending / waiting / orphaned）。 */
    state?: 'pending' | 'waiting' | 'orphaned';
    /** true = state 为 orphaned（兼容旧字段）。 */
    deferred?: boolean;
  }>();
  /** 审批缓存有效期：与选择框一致 24 小时（人隔天回来还能看到并批准）。 */
  const PENDING_APPROVAL_TTL_MS = 24 * 60 * 60 * 1000;

  const prunePendingApprovals = () => {
    const now = Date.now();
    for (const [id, item] of pendingApprovals) {
      if (now - item.at > PENDING_APPROVAL_TTL_MS) pendingApprovals.delete(id);
    }
  };

  // ── 待办落盘 ─────────────────────────────────────────────────
  //
  // 为什么必须落盘：中继每次部署/重启都会清空内存里的待办，而这些东西代表
  // "电脑端还在等人拍板"。用户隔天回来时若什么都没了，只能重新发一遍指令。
  // 文件：messages_data/pending-decisions.json（与其它持久化数据同目录）。
  const PENDING_STORE_FILE = path.join(DATA_DIR, "pending-decisions.json");
  let pendingStoreTimer: NodeJS.Timeout | null = null;

  const writePendingDecisions = () => {
    try {
      fsSync.mkdirSync(DATA_DIR, { recursive: true });
      /**
       * ⚠️ 2026-11-17 安全加固（审计 #42 ⑬）── 落盘前剔除明文 token
       *
       * 原来是把内存里的对象**直接序列化**：
       *   `questions: [...pendingQuestions.values()]`
       * 而 `pendingQuestions` 的条目是 `{ ...payload, token: qToken, userId }` ——
       * 于是每一轮「弹选择框 / 待审批」都会把 **Agent Token 明文**写进
       * `messages_data/pending-decisions.json`，跟 `server-run.log` 一样是
       * 「躺在数据目录里的第二份 token」。
       *
       * 现在落盘前把 `token` 摘掉，`userId` 保留（恢复后仍需按用户归属投递）。
       *
       * **恢复后这些待办还能用吗**：能。`answer-question` / `approve` 的取
       * token 逻辑是 `pendingToken || bodyToken` —— 落盘文件里没有 token，
       * `pendingToken` 就为空，App 请求里带的 token 顶上（见 #42 ⑧ 那段改动）。
       * 而桥接重连后 token 不变，所以恢复的待办照样能被回应。
       * 退一步说，就算某个待办因此回不了应，它的代价是「一个选择框需要重新弹」，
       * 而泄漏 token 的代价是「别人的电脑被控制」—— 两者不对称。
       */
      const stripToken = (item: any) => {
        if (!item || typeof item !== "object") return item;
        const { token: _dropped, ...rest } = item as any;
        return rest;
      };
      writeStoreSync(PENDING_STORE_FILE, {
        version: 1,
        savedAt: Date.now(),
        questions: [...pendingQuestions.values()].map(stripToken),
        approvals: [...pendingApprovals.values()].map(stripToken),
      });
    } catch (err: any) {
      console.error("[Pending] 待办落盘失败:", err?.message ?? err);
    }
  };

  /** 落盘（默认 500ms 防抖；immediate=true 立刻写）。 */
  const savePendingDecisions = (immediate = false) => {
    if (immediate) {
      if (pendingStoreTimer) { clearTimeout(pendingStoreTimer); pendingStoreTimer = null; }
      writePendingDecisions();
      return;
    }
    if (pendingStoreTimer) return;
    pendingStoreTimer = setTimeout(() => { pendingStoreTimer = null; writePendingDecisions(); }, 500);
  };

  /** 启动时恢复上次没处理完的待办。 */
  const loadPendingDecisions = () => {
    try {
      const raw = readStoreSync(PENDING_STORE_FILE, null);
      if (!raw) return;
      for (const item of raw?.questions ?? []) {
        if (item?.questionId) pendingQuestions.set(item.questionId, item);
      }
      for (const item of raw?.approvals ?? []) {
        if (item?.approvalId) pendingApprovals.set(item.approvalId, item);
      }
      prunePendingQuestions();
      prunePendingApprovals();
      if (pendingQuestions.size > 0 || pendingApprovals.size > 0) {
        console.log(`[Pending] 已恢复待办：选择框 ${pendingQuestions.size} 个 / 审批 ${pendingApprovals.size} 个`);
      }
    } catch (err: any) {
      console.error("[Pending] 读取待办落盘文件失败:", err?.message ?? err);
    }
  };

  loadPendingDecisions();

  /** 把一个挂起的审批投递给该用户的所有在线端，并缓存供补拉。 */
  const deliverApprovalToUser = async (aToken: string, approval: {
    approvalId: string;
    sessionId?: string;
    tool?: string;
    reason?: string;
    state?: 'pending' | 'waiting' | 'orphaned';
    deferred?: boolean;
    /** 桥接签名过的原始消息（App 验签用；中继只透传） */
    bridgeMsg?: any;
  }) => {
    prunePendingApprovals();
    const agent = connectedAgents.get(aToken);
    let userId = "";
    if (agent?.activeUserSessions && agent.activeUserSessions.size > 0) {
      userId = Array.from(agent.activeUserSessions.keys())[0] || "";
    }
    if (!userId) {
      try {
        userId = (await resolveTokenOwnerUserId(aToken)) || "";
      } catch {
        userId = "";
      }
    }
    const payload = {
      approvalId: approval.approvalId,
      sessionId: approval.sessionId || "",
      tool: approval.tool || "tool",
      reason: approval.reason || "",
      state: approval.state ?? (approval.deferred === true ? 'orphaned' : 'pending'),
      deferred: (approval.state ?? (approval.deferred === true ? 'orphaned' : 'pending')) === 'orphaned',
      at: Date.now(),
      ...(approval.bridgeMsg ? { bridgeMsg: approval.bridgeMsg } : {}),
    };
    pendingApprovals.set(approval.approvalId, { ...payload, token: aToken, userId: userId || undefined });
    savePendingDecisions();
    // App 的 ChatProvider 已经在处理 agent_waiting_approval（原先走 socket.io，
    // 推送通道的包装层会把它同时复制到 /ws/app），这里直接复用同一个事件名。
    if (userId) io.to(`user_${userId}`).emit("agent_waiting_approval", { approval: payload });
    else io.emit("agent_waiting_approval", { approval: payload });
    for (const gen of activeGenerations.values()) {
      if (userId && gen.userId !== userId) continue;
      generationEvents.emit(`approval_${gen.assistantMessageId}`, { approval: payload });
    }
  };

  // 桥接轮询通道的审批事件入口（WS 通道见 agent hub 的 approval_requested 分支）
  app.post("/api/agent/approval-event", (req, res) => {
    try {
      if (!requireBridgeEventE2e(req, res)) return;
      const { token, type, approvalId, sessionId, tool, reason, deferred, state } = req.body || {};
      const aid = (approvalId || "").toString().trim();
      if (!aid) return res.status(400).json({ error: "缺少 approvalId" });
      const aToken = (token || "").toString().trim();
      const bridgeMsg = e2eBridgeEventOf(req.body, type === "approval_closed" ? "approval_closed" : "approval_requested");
      if (type === "approval_closed") {
        pendingApprovals.delete(aid);
        savePendingDecisions();
        io.emit("agent_approval_resolved", { approvalId: aid, outcome: "resolved", bridgeMsg });
        return res.json({ success: true });
      }
      void deliverApprovalToUser(aToken, { approvalId: aid, sessionId, tool, reason, state, deferred: deferred === true, bridgeMsg });
      res.json({ success: true });
    } catch (err: any) {
      res.status(500).json({ error: err.message });
    }
  });

  // App 启动/重连时补拉：断线期间挂起的审批不会丢
  app.get("/api/agent/pending-approvals", async (req, res) => {
    try {
      prunePendingApprovals();
      const userId = ((req.query.userId as string) || "").trim();
      const token = ((req.query.token as string) || "").trim();

      // 【安全】同 pending-questions：原实现"参数为空就不过滤"，等于把**所有人**的
      // 待审批（含 reason 里的命令原文、sessionId、**Agent Token**）挂在公网上。
      // 实测：陌生人以及任意其他登录用户都能读到，进而可读对方的 Agent 会话目录。
      if (!(await verifyUserIdentity(req, res, userId, "读取待审批"))) return;
      const approvals = [...pendingApprovals.values()].filter((item) => {
        if (item.userId !== userId) return false;
        if (token && item.token && item.token !== token) return false;
        return true;
      });
      res.json({ success: true, approvals });
    } catch (err: any) {
      res.status(500).json({ error: err.message });
    }
  });

  // User decision for approval (allow / deny)
  app.post("/api/agent/approve", (req, res) => {
    try {
      const { taskId, approvalId, action, token } = req.body;
      const pending = pendingAgentTasks.get(taskId);
      // 同 #42 ⑧：pending 的 token 优先，body 若也传了就必须一致（原写法是 body 优先，可越权审批）
      const pendingToken = ((pending?.token || "") as string).trim();
      const bodyToken = ((token || "") as string).trim();
      const targetToken = pendingToken || bodyToken;
      if (pendingToken && bodyToken && pendingToken !== bodyToken) {
        console.warn(`\x1b[31m[Security] approve 越权被拒绝: body token ≠ pending token（taskId=${taskId}）\x1b[0m`);
        return res.status(403).json({ error: "该任务不属于这个 Agent" });
      }
      if (!isPlausibleAgentToken(targetToken)) {
        return res.status(401).json({ error: "无效或缺失的 Agent Token" });
      }
      const agent = connectedAgents.get(targetToken);
      if (!agent) {
        return res.status(404).json({ error: "Agent not connected or offline" });
      }

      const e2e = requireCommandE2e(req, res);
      if (!e2e) return;
      const approvePayload = {
        type: "agent_approve",
        taskId,
        approvalId,
        action: action || "allow"
      };
      e2eAttachCommand(approvePayload, e2e);

      if (agent.ws && agent.ws.readyState === WSWebSocket.OPEN) {
        agent.ws.send(JSON.stringify(approvePayload));
      } else if (agent.pendingPollResolvers && agent.pendingPollResolvers.length > 0) {
        const resolver = agent.pendingPollResolvers.shift();
        if (resolver) resolver(approvePayload);
      } else {
        if (!agent.queuedTasks) agent.queuedTasks = [];
        agent.queuedTasks.push(approvePayload);
      }

      // 已裁决：从补拉缓存里去掉，并广播给各端收起卡片
      // （桥接侧随后也会报 approval_closed，这里先一步，避免另一端还挂着旧卡片）
      if (approvalId) {
        pendingApprovals.delete(approvalId.toString());
        savePendingDecisions();
        io.emit("agent_approval_resolved", {
          approvalId: approvalId.toString(),
          outcome: (action || "allow") === "allow" ? "allowed-once" : "rejected",
        });
      }

      res.json({ success: true });
    } catch (err: any) {
      res.status(500).json({ error: err.message });
    }
  });

  // Session rename
  app.patch("/api/agent/rename-session", (req, res) => {
    try {
      const { sessionId, title, token } = req.body;
      const targetToken = (token || "").trim() || "";
      if (!isPlausibleAgentToken(targetToken)) {
        return res.status(401).json({ error: "无效或缺失的 Agent Token" });
      }
      const e2e = requireCommandE2e(req, res);
      if (!e2e) return;
      const agent = connectedAgents.get(targetToken);
      if (agent) {
        const renamePayload = e2eAttachCommand({ type: "rename_session", sessionId, title }, e2e);
        if (agent.ws && agent.ws.readyState === WSWebSocket.OPEN) {
          agent.ws.send(JSON.stringify(renamePayload));
        } else if (agent.pendingPollResolvers && agent.pendingPollResolvers.length > 0) {
          const resolver = agent.pendingPollResolvers.shift();
          if (resolver) resolver(renamePayload);
        } else {
          if (!agent.queuedTasks) agent.queuedTasks = [];
          agent.queuedTasks.push(renamePayload);
        }
      }
      res.json({ success: true });
    } catch (err: any) {
      res.status(500).json({ error: err.message });
    }
  });

  // Session archive
  app.delete("/api/agent/archive-session", (req, res) => {
    try {
      const { sessionId, token } = req.body;
      const targetToken = (token || "").trim() || "";
      if (!isPlausibleAgentToken(targetToken)) {
        return res.status(401).json({ error: "无效或缺失的 Agent Token" });
      }
      const e2e = requireCommandE2e(req, res);
      if (!e2e) return;
      const agent = connectedAgents.get(targetToken);
      if (agent) {
        const archPayload = e2eAttachCommand({ type: "archive_session", sessionId }, e2e);
        if (agent.ws && agent.ws.readyState === WSWebSocket.OPEN) {
          agent.ws.send(JSON.stringify(archPayload));
        } else if (agent.pendingPollResolvers && agent.pendingPollResolvers.length > 0) {
          const resolver = agent.pendingPollResolvers.shift();
          if (resolver) resolver(archPayload);
        } else {
          if (!agent.queuedTasks) agent.queuedTasks = [];
          agent.queuedTasks.push(archPayload);
        }
      }
      res.json({ success: true });
    } catch (err: any) {
      res.status(500).json({ error: err.message });
    }
  });

  app.post("/api/agent/cancel-task", (req, res) => {
    try {
      const { taskId, token } = req.body;
      if (!taskId) {
        return res.status(400).json({ error: "Missing taskId" });
      }
      
      const pending = pendingAgentTasks.get(taskId);
      if (pending) {
        clearTimeout(pending.timeoutId);
        pendingAgentTasks.delete(taskId);

        // Notify local bridge to cancel execution
        // 同 #42 ⑧：pending.token 优先；body 若也传了必须一致（原写法 body 优先，可越权打断）
        const pendingToken = ((pending as any)?.token || "").toString().trim();
        const bodyToken = ((token || "") as string).toString().trim();
        if (pendingToken && bodyToken && pendingToken !== bodyToken) {
          console.warn(`\x1b[31m[Security] cancel-task 越权被拒绝: body token ≠ pending token（taskId=${taskId}）\x1b[0m`);
          return res.status(403).json({ error: "该任务不属于这个 Agent" });
        }
        const targetToken = pendingToken || bodyToken;
        if (!isPlausibleAgentToken(targetToken)) {
          return res.status(401).json({ error: "无效或缺失的 Agent Token" });
        }
        const e2e = requireCommandE2e(req, res);
        if (!e2e) return;
        const agent = connectedAgents.get(targetToken);
        if (agent && agent.ws && agent.ws.readyState === 1) {
          try {
            agent.ws.send(JSON.stringify(e2eAttachCommand({ type: "cancel_task", taskId }, e2e)));
          } catch {}
        }

        pending.resolve({
          success: false,
          output: "任务已由用户手动中止。",
          steps: ["⏹ 任务已被用户手动中止"]
        });

        io.to(`user_${pending.userId}`).emit("agent_task_finished", {
          messageId: pending.assistantMessageId,
          taskId,
          result: {
            status: "cancelled",
            steps: ["⏹ 任务已被用户手动中止"],
            rawOutput: "任务已由用户手动中止",
            timestamp: new Date().toISOString()
          }
        });
      }

      res.json({ success: true, message: "Task cancelled successfully" });
    } catch (err: any) {
      res.status(500).json({ error: err.message || "Failed to cancel task" });
    }
  });

  app.post("/api/agent/revoke-token", async (req, res) => {
    try {
      const { oldToken, userId } = req.body || {};
      /**
       * ⚠️ 2026-11-17 安全加固（审计 #42 ⑧ 里的 revoke-token）
       *
       * 原实现**没有任何身份校验**：只传一个 oldToken 就能把别人的桥接踢下线
       * （connectedAgents.delete + 向那台电脑发 token_revoked 并 close）。
       * 知道 token 就能 DoS 别人 —— 而 token 正是 #42 ④ 曾经全局广播的那个东西。
       *
       * 现在要求：① 带 x-client-session-id 通过统一身份校验；
       * ② 该 token 的归属必须等于自称的 userId。
       *
       * ⚠️ 已核实没有任何调用方（App / 官网 / 桥接都不调此端点，
       * 桥接只是「接收」token_revoked 事件）。所以收紧不会打断现有功能。
       */
      const claimedUserId = (userId || "").toString().trim();
      if (!claimedUserId) {
        return res.status(401).json({ error: "缺少 userId，无法校验归属" });
      }
      if (!(await verifyUserIdentity(req, res, claimedUserId, "吊销桥接凭证"))) return;

      if (oldToken && connectedAgents.has(oldToken)) {
        const agent = connectedAgents.get(oldToken);
        if (agent) {
          const owner = agent.ownerUserId || (await resolveTokenOwnerUserId(oldToken));
          if (owner && owner !== claimedUserId) {
            console.warn(`\x1b[31m[Security] 越权吊销被拒绝: user=${claimedUserId} 试图吊销 owner=${owner} 的 Agent\x1b[0m`);
            return res.status(403).json({ error: "该 Agent 不属于当前账号" });
          }
          try {
            if (agent.ws && agent.ws.readyState === 1) {
              agent.ws.send(JSON.stringify({ type: "token_revoked", reason: "Token revoked by user in App settings" }));
              agent.ws.close(1000, "Token Revoked");
            }
          } catch {}
          const revokedOwner = agent.ownerUserId;
          connectedAgents.delete(oldToken);
          emitAgentStatusChange(oldToken, false, revokedOwner);
        }
      }
      res.json({ success: true, message: "Old token revoked successfully" });
    } catch (err: any) {
      res.status(500).json({ error: err.message || "Failed to revoke token" });
    }
  });

  /**
   * 换发该用户的 Agent 配对 Token。
   *
   * token 的真源在服务端，因此"重新生成"必须走这里，而不是客户端本地随机一个：
   * 1) 生成新 token 并写入该用户设置
   * 2) 踢掉旧 token 上的 Agent 连接，避免旧凭证继续可用
   * 3) 广播 settings_updated，使该用户所有在线设备（手机/电脑）立即拿到同一枚新 token
   */
  app.post("/api/agent/rotate-token", async (req, res) => {
    try {
      const userId = ((req.body?.userId as string) || "").trim();
      const oldToken = ((req.body?.oldToken as string) || "").trim();
      if (!userId || userId === "guest") {
        return res.status(401).json({ error: "缺少 userId，无法换发配对凭证" });
      }

      /**
       * ⚠️ 2026-11-17 安全加固（审计 #42 ②）── 无身份校验
       *
       * 原实现只校验「这个账号在 users.json 里存在」，然后就给请求方换发一枚新 Token。
       * 但「账号存在」是公开信息（用户名/数字 id 都可猜），于是任何人带上
       * `{userId:"123"}` 就能把别人的桥接 Token 换掉、把对方桥接踢下线。
       *
       * 现在必须带 `x-client-session-id` 通过统一身份校验 —— 换发凭证属于
       * 只有登录态才配做的动作。
       */
      if (!(await verifyUserIdentity(req, res, userId, "换发桥接凭证"))) return;

      // 校验账号真实存在，避免为任意字符串凭空造 token
      const allUsers = await readStore(USERS_FILE, []);
      const user = allUsers.find((u: any) => u.username === userId || u.id === userId);
      if (!user) {
        return res.status(401).json({ error: "账号无效，请重新登录" });
      }
      const ownerUserId = (user.username || user.id).toString();

      // 账号级互斥：切换中不允许再重置，避免两端连点把 Token 连换几次、
      // 桥接被反复踢下线又拉起。
      const occupied = activeBridgeTransition(ownerUserId);
      if (occupied) {
        return res.status(409).json({
          error: "桥接状态正在切换中，请等这次切换完成后再重置 Token",
          code: "BRIDGE_BUSY",
          bridgeTransition: describeBridgeTransition(occupied),
        });
      }

      const device = ((req.body?.device as string) || "unknown").trim();

      // 重置前先看桥接是否在线：在线的话换发后必然要被踢掉再拉回来，
      // 期间两端都该置灰；本来就不在线则无需锁定。
      const settingsBefore = await loadSettingsFile();
      const wasOnline = isAgentOnlineByToken(readUserAgentToken(settingsBefore[ownerUserId]));

      // 先断开旧 token 上的 Agent 连接
      let kickedAgent = false;
      if (oldToken && connectedAgents.has(oldToken)) {
        const agent = connectedAgents.get(oldToken);
        try {
          if (agent?.ws && agent.ws.readyState === 1) {
            agent.ws.send(JSON.stringify({ type: "token_revoked", reason: "Token rotated by user" }));
            agent.ws.close(1000, "Token Rotated");
            kickedAgent = true;
          }
        } catch {}
        const rotatedOwner = agent?.ownerUserId || ownerUserId;
        connectedAgents.delete(oldToken);
        emitAgentStatusChange(oldToken, false, rotatedOwner);
      }

      const newToken = generateServerAgentToken();
      await withFileLock(SETTINGS_FILE, async () => {
        const current = await loadSettingsFile();
        current[ownerUserId] = { ...(current[ownerUserId] || {}), harnessToken: newToken };
        await saveSettingsFile(current);
      });

      // 广播给该用户所有设备，使手机与电脑立刻收敛到同一枚 token
      io.to(`user_${ownerUserId}`).emit("settings_updated", { harnessToken: newToken });

      // 换发后桥接要带着新 Token 重新上线：登记切换标记，两端按钮置灰，
      // 直到 agentOnline 回到 true（或超时兜底）才解除。
      if (wasOnline) {
        armBridgeTransition(ownerUserId, "restart", true, device);
      }

      console.log(
        `[Agent Hub] 用户 ${ownerUserId} 重置了配对 Token（发起端 ${device}）` +
          (kickedAgent
            ? "：已向旧 Token 上的电脑端桥接下发 token_revoked 并断开（脚本会自行退出，等待电脑端 App 用新 Token 拉起）"
            : "：旧 Token 上没有在线桥接连接，无需踢线") +
          (wasOnline ? "；已锁定账号，切换到位前两端按钮置灰" : "；桥接本来不在线，无需锁定"),
      );

      res.json({ success: true, token: newToken });
    } catch (err: any) {
      console.error("rotate-token failed:", err);
      res.status(500).json({ error: err.message || "Failed to rotate token" });
    }
  });

  // ==================== 设备凭证（bridge 自愈取回 token） ====================
  // 场景：服务端换发 token 后，正在运行的 bridge 仍持有旧 token，会被拒绝注册，
  // 表现为"手机端显示桥接离线"，而用户必须手动重新扫码。
  // 方案：bridge 首次配对后领取一枚长期【设备凭证】，之后启动时用它向服务端
  // 换取当前有效的 Agent Token，从而在 token 换发后自动跟上。

  const DEVICE_TOKENS_FILE = path.join(DATA_DIR, "device_tokens.json");

  const generateDeviceToken = (): string => {
    const charset = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_";
    const bytes = randomBytes(32);
    let out = "dev_";
    for (let i = 0; i < 32; i++) out += charset[bytes[i] % charset.length];
    return out;
  };

  /** 校验 Agent Token 并换取该用户的设备凭证（同一 token 重复调用返回同一枚）。 */
  app.post("/api/bridge/bootstrap-device", async (req, res) => {
    try {
      const agentToken = ((req.body?.token as string) || "").trim();
      if (!isPlausibleAgentToken(agentToken)) {
        return res.status(401).json({ error: "无效或缺失的 Agent Token" });
      }
      const ownerUserId = await resolveTokenOwnerUserId(agentToken);
      if (!ownerUserId) {
        return res.status(403).json({ error: "该 Agent Token 未绑定任何账号，请先在 App 中完成配对" });
      }

      let deviceToken: string | undefined;
      await withFileLock(DEVICE_TOKENS_FILE, async () => {
        const store = await safeReadJSON<Record<string, any>>(DEVICE_TOKENS_FILE, {});
        for (const [dt, rec] of Object.entries(store)) {
          if (rec?.userId === ownerUserId && rec?.agentToken === agentToken) {
            deviceToken = dt;
            return;
          }
        }
        deviceToken = generateDeviceToken();
        store[deviceToken] = {
          userId: ownerUserId,
          agentToken,
          createdAt: Date.now(),
          lastSeenAt: Date.now(),
        };
        await safeWriteJSON(DEVICE_TOKENS_FILE, store);
      });

      console.log(`[Device] 已为用户 ${ownerUserId} 签发设备凭证`);
      res.json({ success: true, deviceToken, userId: ownerUserId });
    } catch (err: any) {
      console.error("bootstrap-device failed:", err);
      res.status(500).json({ error: err.message || "Failed to bootstrap device" });
    }
  });

  /** 用设备凭证换取该用户当前有效的 Agent Token（token 换发后 bridge 靠它自愈）。 */
  app.post("/api/bridge/current-token", async (req, res) => {
    try {
      const deviceToken = ((req.body?.deviceToken as string) || "").trim();
      if (!deviceToken) {
        return res.status(401).json({ error: "缺少设备凭证" });
      }
      const store = await safeReadJSON<Record<string, any>>(DEVICE_TOKENS_FILE, {});
      const record = store[deviceToken];
      if (!record?.userId) {
        return res.status(401).json({ error: "设备凭证无效或已被撤销" });
      }

      /**
       * ⚠️ 2026-11-17 安全加固（审计 #42 ⑰）── 纵深防御：账号必须还存在
       *
       * 上面那道「注销时清 device_tokens」是主修法，但这里必须再挡一道：
       * 只要有一份僵尸凭证漏网（手工写、旧版本残留、清理时刚好并发），
       * 下面 `resolveOrCreateUserAgentToken(record.userId)` 就会**给一个不存在的
       * 账号现建一份 settings 并签发新 Agent Token** —— 注销等于白做。
       *
       * 所以换发之前先确认 `users.json` 里还有这个人；没有就当场把这份凭证也删掉
       * （自愈，不留垃圾），并明确回 401。
       */
      const allUsersForCheck = await readStore(USERS_FILE, []);
      const accountStillExists = allUsersForCheck.some(
        (u: any) => u?.username === record.userId || String(u?.id) === String(record.userId),
      );
      if (!accountStillExists) {
        console.warn(`\x1b[33m[Security] 设备凭证指向已不存在的账号 ${record.userId}，拒绝换发并清理该凭证\x1b[0m`);
        await withFileLock(DEVICE_TOKENS_FILE, async () => {
          const latest = await safeReadJSON<Record<string, any>>(DEVICE_TOKENS_FILE, {});
          if (latest[deviceToken]) {
            delete latest[deviceToken];
            await safeWriteJSON(DEVICE_TOKENS_FILE, latest);
          }
        });
        return res.status(401).json({ error: "账号已注销，设备凭证已失效" });
      }

      const allSettings = await loadSettingsFile();
      let currentToken = readUserAgentToken(allSettings[record.userId]);
      if (!currentToken) {
        currentToken = await resolveOrCreateUserAgentToken(record.userId);
      }
      if (!currentToken) {
        return res.status(500).json({ error: "服务端未能提供有效 Token" });
      }

      // 凭证所记录的 token 已过期时同步刷新，便于后续按 token 反查
      await withFileLock(DEVICE_TOKENS_FILE, async () => {
        const latest = await safeReadJSON<Record<string, any>>(DEVICE_TOKENS_FILE, {});
        if (latest[deviceToken]) {
          latest[deviceToken].agentToken = currentToken;
          latest[deviceToken].lastSeenAt = Date.now();
          await safeWriteJSON(DEVICE_TOKENS_FILE, latest);
        }
      });

      res.json({ success: true, token: currentToken, userId: record.userId });
    } catch (err: any) {
      console.error("current-token failed:", err);
      res.status(500).json({ error: err.message || "Failed to resolve current token" });
    }
  });

  app.get("/api/agent/download-bat", (req, res) => {
    try {
      const token = (req.query.token as string)?.trim() || "";
      if (!isPlausibleAgentToken(token)) {
        return res.status(401).json({ error: "无效或缺失的 Agent Token" });
      }
      // 【安全】这两个地址会被插进 bat 的命令行里（`urlretrieve('<地址>/…')`、
      // `--server "<地址>"`），所以**只允许合法 http/https URL**，把引号/反斜杠/
      // 空白这类能破坏命令行结构的字符全部挡掉（2026-10-06 渗透测试加固）。
      const serverUrlRaw = (req.query.server as string)?.trim();
      const harnessUrlRaw = (req.query.harness as string)?.trim();
      const serverUrl = serverUrlRaw ? safeScriptUrl(serverUrlRaw) : safeScriptUrl(SERVER_BASE_URL);
      if (!serverUrl) {
        return res.status(400).json({
          error: "server 参数不是合法的 http/https 地址",
          code: "INVALID_SERVER_URL",
        });
      }
      const harnessUrl = harnessUrlRaw
        ? safeScriptUrl(harnessUrlRaw)
        : "http://127.0.0.1:3080";
      if (!harnessUrl) {
        return res.status(400).json({
          error: "harness 参数不是合法的 http/https 地址",
          code: "INVALID_HARNESS_URL",
        });
      }
      const batContent = `@echo off
chcp 65001 >nul
set PYTHONIOENCODING=utf-8
title LxAI 本地 Agent 安全桥接 (v3.5 高可用版)
echo ========================================================
echo   LxAI 本地 Agent 安全反向桥接启动器 (v3.5)
echo ========================================================
echo.
echo [1/3] 正在探测 Python 执行环境...

set PYTHON_CMD=
py -3 --version >nul 2>&1 && set PYTHON_CMD=py -3
if not defined PYTHON_CMD (
    python --version >nul 2>&1 && set PYTHON_CMD=python
)
if not defined PYTHON_CMD (
    python3 --version >nul 2>&1 && set PYTHON_CMD=python3
)

if not defined PYTHON_CMD (
    echo.
    echo ❌ [错误] 未在系统 PATH 中找到 Python！
    echo 💡 解决方式:
    echo    1. 请前往 https://www.python.org 下载安装 Python 3.8+;
    echo    2. 安装时请务必勾选 "Add Python to PATH" (添加至环境变量).
    echo.
    pause
    exit /b 1
)

echo [✓] 找到可用 Python: %PYTHON_CMD%
echo.
echo [2/3] 正在检查并自动安装依赖库 (requests)...
%PYTHON_CMD% -m pip install --quiet --upgrade requests

echo.
echo [3/3] 启动安全长连接调度...
echo • 配对 Token   : ${token}
echo • 服务器地址   : ${serverUrl}
echo • 本地 Harness : ${harnessUrl}/v1
echo.
%PYTHON_CMD% lxai_bridge.py --token "${token}" --server "${serverUrl}" --harness-url "${harnessUrl}"

if %errorlevel% neq 0 (
    echo.
    echo ⚠️ [提示] 桥接程序退出或发生异常。
    pause
)
`;
      res.setHeader("Content-Type", "application/x-bat; charset=utf-8");
      res.setHeader("Content-Disposition", 'attachment; filename="start_bridge.bat"');
      res.send(toCrlf(batContent));
    } catch (err: any) {
      res.status(500).json({ error: "Failed to generate bat script" });
    }
  });

  // =========================================================================
  // Bridge 扫码动态授权握手核心接口 (OAuth 2.0 Device Flow 扫码模型)
  // =========================================================================
  /**
   * E2E 守卫（App→桥接 指令）：取请求体里的命令信封；缺失/结构非法直接回 426。
   * 旧版 App 不带 e2e → code=CLIENT_TOO_OLD（强制升级）。验签由桥接端用设备公钥完成。
   */
  function requireCommandE2e(req: any, res: any): any | null {
    const env = req?.body?.e2e;
    const err = e2eValidateCommandEnvelope(env);
    if (err) {
      res.status(426).json({
        success: false,
        code: err === "E2E_REQUIRED" ? "CLIENT_TOO_OLD" : "E2E_INVALID",
        e2e: err,
        error: err === "E2E_REQUIRED"
          ? "当前 App 版本过旧：已启用端到端签名校验，请升级 App 后重试"
          : `指令签名信封无效（${err}），请重新配对或升级 App`,
      });
      return null;
    }
    return env;
  }

  /** 桥接结果必须带签名信封；旧桥接回 426 + BRIDGE_TOO_OLD（提示升级电脑端）。 */
  function rejectOldBridgeResult(res: any, result: any, status = 426): boolean {
    const code = e2eBridgeError(result);
    if (!code) return false;
    res.status(status).json({
      success: false,
      code,
      error: code === "BRIDGE_TOO_OLD"
        ? "电脑端桥接版本过旧：已启用端到端签名校验，请更新电脑端 App / 桥接脚本后重试"
        : "电脑端桥接返回的签名信封无效，请重启电脑端 App / 桥接",
      bridgeMsg: result ?? null,
    });
    return true;
  }

  /** 桥接→中继 的 HTTP 事件必须带签名信封（旧桥接一律 426 BRIDGE_TOO_OLD）。 */
  function requireBridgeEventE2e(req: any, res: any): boolean {
    const err = e2eValidateResultEnvelope(req?.body?.e2e);
    if (!err) return true;
    res.status(426).json({
      success: false,
      code: err === "E2E_REQUIRED" ? "BRIDGE_TOO_OLD" : "BRIDGE_E2E_INVALID",
      error: err === "E2E_REQUIRED"
        ? "电脑端桥接版本过旧：已启用端到端签名校验，请更新电脑端 App / 桥接脚本后重试"
        : "电脑端桥接消息的签名信封无效",
    });
    return false;
  }

  interface BridgeAuthSession {
    sessionCode: string;
    createdAt: number;
    expiresAt: number;
    status: "pending" | "confirmed" | "expired";
    authorizedToken?: string;
    authorizedAccount?: string;
    /** 发起配对的用户 ID（扫码者身份校验通过后写入） */
    authorizedUserId?: string;
    /** E2E 设备配对注册（App 扫码时随 auth-confirm 提交；中继只转发，不含 pairSecret） */
    e2ePair?: any;
    /** E2E 配对请求 id（App 生成；用于 /api/bridge/e2e-pair 轮询校验结果） */
    pairId?: string;
  }
  const bridgeAuthSessions = new Map<string, BridgeAuthSession>();
  /**
   * E2E 配对请求/结果（内存，2 分钟过期）：
   *   · --token 托管模式：App POST /api/bridge/e2e-pair 写入 pending → 桥接
   *     POST /api/bridge/e2e-pair-poll 取走 → 验 proof 后回传 results → App GET /api/bridge/e2e-pair 取结果。
   *   · 扫码模式：auth-confirm 时也在这里登记一条（viaAuthPoll=true，不由 e2e-pair-poll 下发），
   *     桥接验完 proof 后走同一个 e2e-pair-poll 回传结果。
   * 中继永远看不到 pairSecret；proof 是否有效只有桥接能判断。
   */
  interface E2EPairRequest {
    pairId: string;
    token: string;
    ownerUserId: string;
    e2ePair: any;
    status: "pending" | "approved" | "rejected" | "expired";
    createdAt: number;
    expiresAt: number;
    deliveredAt?: number;
    viaAuthPoll?: boolean;
    code?: string;
    message?: string;
    deviceName?: string;
    addedAt?: string;
    resolvedAt?: number;
  }
  const e2ePairRequests = new Map<string, E2EPairRequest>();
  const E2E_PAIR_TTL_MS = 120 * 1000;

  /**
   * 取（必要时创建）某用户的 Agent 配对 Token，并落盘。
   *
   * 这是 token 的**唯一真源**：服务端生成、服务端存储，各端只读取。
   * 兼容策略（顺序很重要，避免升级时把用户正在用的 token 换掉导致 bridge 断连）：
   *   1) 用户设置里已有合法 token  → 直接复用
   *   2) 设置里没有但请求方带来了合法 token（首次同步）→ **采纳并落盘**
   *   3) 都没有 → 生成一个新的
   */
  const resolveOrCreateUserAgentToken = async (
    userId: string,
    adoptToken?: string
  ): Promise<string | undefined> => {
    const cleanUserId = (userId || "").trim();
    if (!cleanUserId || cleanUserId === "guest") return undefined;

    const allSettings = await loadSettingsFile();
    const record = allSettings[cleanUserId] || {};
    const existing = readUserAgentToken(record);
    if (existing) return existing;

    const adopted = (adoptToken || "").trim();
    const token = isPlausibleAgentToken(adopted) ? adopted : generateServerAgentToken();

    await withFileLock(SETTINGS_FILE, async () => {
      const current = await loadSettingsFile();
      const currentRecord = current[cleanUserId] || {};
      // 双检：避免并发下覆盖别人刚写入的值
      if (!readUserAgentToken(currentRecord)) {
        current[cleanUserId] = { ...currentRecord, harnessToken: token };
        await saveSettingsFile(current);
      }
    });

    // 让该用户的所有在线设备立即拿到新 token
    io.to(`user_${cleanUserId}`).emit("settings_updated", { harnessToken: token });
    return token;
  };

  /**
   * 生成服务端 Agent Token（格式：`lx-` + 43 位随机字符，共 46 字符）。
   *
   * 前缀从 `sk-agent` 改为 `lx-`：旧前缀恒定不变，界面脱敏后永远显示成
   * `sk-agent************`，用户根本看不出 Token 到底换没换（错觉的来源）。
   * 随机部分仍是 43 位密码学安全随机字符，强度不变。
   * 老 Token（`sk-agent…`）继续有效 —— 校验只看长度与占位符，不看前缀。
   */
  const generateServerAgentToken = (): string => {
    const charset = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_";
    const bytes = randomBytes(43);
    let out = "lx-";
    for (let i = 0; i < 43; i++) {
      out += charset[bytes[i] % charset.length];
    }
    return out;
  };

  // 定期清理过期扫码授权会话 (超过 3 分钟自动销毁)
  setInterval(() => {
    const now = Date.now();
    for (const [code, sess] of bridgeAuthSessions.entries()) {
      if (now > sess.expiresAt + 60000) {
        bridgeAuthSessions.delete(code);
      }
    }
    for (const [pid, rec] of e2ePairRequests.entries()) {
      if (now > rec.expiresAt + 600000) {
        e2ePairRequests.delete(pid);
      }
    }
  }, 30000);

  // 1. 电脑端申请一次性扫码临时配对码
  app.post("/api/bridge/auth-session", (req, res) => {
    try {
      /**
       * ⚠️ 2026-11-17 安全加固（审计 #42 ⑳）── 配对码用密码学安全随机
       *
       * 原来写的是 `Math.floor(Math.random() * chars.length)`。`Math.random()`
       * 是 **V8 的 xorshift128+，不是 CSPRNG**：观察若干个输出就能推内部状态、
       * 预测后续值。而这个码是「把别人的桥接绑到你账号上」的凭据 ——
       * 6 位 × 32 字符表约 30 bit 空间，再叠上可预测性，等于没有随机性。
       *
       * 现在：`randomBytes(6)` + **拒绝采样**（`b >= 224` 时重取，因为
       * 224 = 32 × 7 是 256 以下最大的 32 的倍数；直接 `b % 32` 会让前 8 个
       * 字符出现概率比后 24 个高 1/7，属于可测的偏差）。
       *
       * 码长保持 6 位不变 —— 它是 2 分钟有效、用一次就销毁的临时码，
       * 且 auth-poll 还有一次性 deviceSecret 兜底（见该端点）。
       */
      const chars = "ABCDEFGHJKLMNPQRSTUVWXYZ23456789"; // 32 个字符
      let code = "AUTH_";
      for (let i = 0; i < 6; i++) {
        // 拒绝采样：只接受 < 224 的字节，保证 32 个字符等概率
        let b: number;
        do {
          b = randomBytes(1)[0];
        } while (b >= 224);
        code += chars.charAt(b % 32);
      }
      const now = Date.now();
      const expiresAt = now + 120 * 1000; // 有效期 2 分钟

      bridgeAuthSessions.set(code, {
        sessionCode: code,
        createdAt: now,
        expiresAt,
        status: "pending",
      });

      res.json({
        success: true,
        sessionCode: code,
        expiresIn: 120,
        expiresAt,
      });
    } catch (err: any) {
      res.status(500).json({ success: false, error: err.message });
    }
  });

  // 2. 手机端 App 扫码成功后，确认授权并将当前用户的 agentToken 与该临时码绑定
  app.post("/api/bridge/auth-confirm", async (req, res) => {
    try {
      // 兼容两种字段名：新客户端用 sessionCode，旧客户端曾用 authCode
      const body = req.body || {};
      const rawCode = body.sessionCode ?? body.authCode ?? body.code ?? "";
      const cleanCode = rawCode.toString().trim().toUpperCase();
      // 扫码者身份：必须自报已登录账号（服务端据此校验并绑定 token 归属）
      const scannerUserId = (body.userId ?? body.account ?? "").toString().trim();
      const legacyToken = (body.token || "").toString().trim();

      if (!cleanCode) {
        return res.status(400).json({ success: false, error: "缺少配对码" });
      }
      if (!scannerUserId) {
        return res.status(401).json({ success: false, error: "请先登录后再扫码配对" });
      }
      /**
       * ⚠️ 2026-11-17 安全加固（审计 #42 ③）── 只查"账号存在"不查"登录态"
       *
       * 原来这里只确认 `scannerUserId` 在 users.json 里存在，**不验证请求方
       * 是否真的登录着这个账号**。而 users.json 的用户名是公开可猜的
       * （项目里就是顺序数字 / 手机号）。于是知道配对码的人可以：
       *   1. 伪造 `userId` 为受害者的账号名；
       *   2. 调 auth-confirm 把**那台电脑的 token 绑到受害者账号上**；
       * 效果是受害者的账号"莫名其妙多了一台自己没配对的电脑"，
       * 而攻击者拿到的是绑定关系的错位（后续能借这个错配做定位混淆）。
       *
       * 现在加统一身份校验。**兼容性说明**：旧版 App 的扫码请求只带
       * `Content-Type`（`scanner_screen.dart` 里用的是 `package:http` 而不是
       * 带拦截器的 dio），不带这两个头。所以这里**不能静默放行**，而是回一个
       * 明确的「请更新 App」——让用户知道该升级，而不是把漏洞留着。
       */
      const hasIdentityHeaders = !!(req.headers["x-client-session-id"] || req.headers["x-user-id"]);
      if (!hasIdentityHeaders) {
        return res.status(426).json({
          success: false,
          error: "当前 App 版本过旧，扫码配对需要身份校验，请更新到最新版本后重试",
          code: "CLIENT_TOO_OLD",
        });
      }
      if (!(await verifyUserIdentity(req, res, scannerUserId, "扫码配对"))) return;

      // 校验账号真实存在，防止伪造 userId 把二维码绑到他人账号
      const allUsers = await readStore(USERS_FILE, []);
      const scanner = allUsers.find((u: any) => u.username === scannerUserId || u.id === scannerUserId);
      if (!scanner) {
        return res.status(401).json({ success: false, error: "扫码账号无效，请重新登录" });
      }
      const ownerUserId = (scanner.username || scanner.id).toString();

      const sess = bridgeAuthSessions.get(cleanCode);
      if (!sess) {
        return res.status(404).json({ success: false, error: "配对码不存在或已失效，请重新生成" });
      }
      if (Date.now() > sess.expiresAt) {
        sess.status = "expired";
        return res.status(410).json({ success: false, error: "配对码已过期，请在电脑端重新生成二维码" });
      }

      // E2E 设备配对（强制）：旧版 App 的扫码请求没有 e2ePair → 426 强制升级。
      // e2ePair 只含公开信息 + HMAC proof（用二维码里的 pairSecret 算），中继看不到 pairSecret。
      const pairInfo = (req.body || {}).e2ePair;
      if (!pairInfo) {
        return res.status(426).json({
          success: false,
          code: "CLIENT_TOO_OLD",
          error: "当前 App 版本过旧：扫码配对已启用端到端签名（E2E），请升级 App 后重试",
        });
      }
      const pairErr = e2eValidatePairInfo(pairInfo);
      if (pairErr) {
        return res.status(400).json({
          success: false,
          code: pairErr,
          error: `配对信息无效（${pairErr}），请升级 App 后重新扫码`,
        });
      }

      // token 由服务端产生并存储（唯一真源）；兼容旧客户端带来的 token 时予以采纳
      const issuedToken = await resolveOrCreateUserAgentToken(ownerUserId, legacyToken);
      if (!issuedToken) {
        return res.status(500).json({ success: false, error: "服务端未能签发配对凭证" });
      }

      // 授权成功：绑定归属，供 auth-poll 下发给电脑端
      sess.status = "confirmed";
      sess.authorizedToken = issuedToken;
      sess.authorizedAccount = ownerUserId;
      sess.authorizedUserId = ownerUserId;
      const safePair = e2eSanitizePairInfo(pairInfo);
      sess.e2ePair = safePair;
      sess.pairId = safePair.pairId;
      // 登记一条配对记录：桥接验完 proof 后经 /api/bridge/e2e-pair-poll 回传结果，
      // App 轮询 GET /api/bridge/e2e-pair?pairId=... 取结果（viaAuthPoll=true：不由 poll 下发）
      e2ePairRequests.set(safePair.pairId, {
        pairId: safePair.pairId,
        token: issuedToken,
        ownerUserId,
        e2ePair: safePair,
        status: "pending",
        createdAt: Date.now(),
        expiresAt: Date.now() + E2E_PAIR_TTL_MS,
        deliveredAt: Date.now(),
        viaAuthPoll: true,
      });

      console.log(`[Bridge Auth] 配对码 ${cleanCode} 已由用户 ${ownerUserId} 确认授权`);

      // 注意：不把 token 回给手机端——手机端本就持有同一枚 token（服务端真源），
      // 而电脑端会通过 auth-poll 领取，避免 token 在更多位置留存。
      res.json({
        success: true,
        message: "授权成功！电脑端正在自动完成握手并上线...",
        pairId: safePair.pairId,
      });
    } catch (err: any) {
      res.status(500).json({ success: false, error: err.message });
    }
  });

  // 3. 电脑端 Python 脚本轮询探测扫码状态
  app.get("/api/bridge/auth-poll", (req, res) => {
    try {
      const cleanCode = ((req.query.sessionCode as string) || "").trim().toUpperCase();
      if (!cleanCode) {
        return res.status(400).json({ success: false, error: "缺少 sessionCode 参数" });
      }

      const sess = bridgeAuthSessions.get(cleanCode);
      if (!sess) {
        return res.json({ status: "expired", message: "配对码不存在或已销毁" });
      }

      if (Date.now() > sess.expiresAt) {
        sess.status = "expired";
        return res.json({ status: "expired", message: "配对码已过期" });
      }

      if (sess.status === "confirmed" && sess.authorizedToken) {
        const token = sess.authorizedToken;
        if (!isPlausibleAgentToken(token)) {
          return res.status(401).json({ error: "无效或缺失的 Agent Token" });
        }
        const account = sess.authorizedAccount;
        // 安全考虑：获取一次后立即标记销毁，防止重放盗用
        bridgeAuthSessions.delete(cleanCode);

        return res.json({
          status: "confirmed",
          token,
          account,
          message: "授权成功！已下发凭证。",
          ...(sess.e2ePair ? { e2ePair: sess.e2ePair, pairId: sess.pairId } : {}),
        });
      }

      // 仍在等待扫码
      res.json({
        status: "pending",
        remainingSeconds: Math.max(0, Math.floor((sess.expiresAt - Date.now()) / 1000)),
      });
    } catch (err: any) {
      res.status(500).json({ success: false, error: err.message });
    }
  });

  // 4. E2E 设备配对（--token 托管模式：桥接启动时打印带 bkid/bk/ps 的二维码）
  //    App 扫码后用 ps 算 HMAC proof，经本接口把注册信息交给中继排队；中继只转发，
  //    看不到 pairSecret，也无法伪造/替换设备公钥（proof 只有桥接能验）。
  app.post("/api/bridge/e2e-pair", async (req, res) => {
    try {
      const body = req.body || {};
      const userId = String(body.userId || "").trim();
      const token = String(body.token || "").trim();
      const pairInfo = body.e2ePair;
      if (!userId) return res.status(400).json({ success: false, error: "缺少 userId" });
      if (!(await verifyUserIdentity(req, res, userId, "端到端设备配对"))) return;
      if (!isPlausibleAgentToken(token)) {
        return res.status(401).json({ success: false, error: "无效或缺失的 Agent Token" });
      }
      const owner = await resolveTokenOwnerUserId(token);
      if (!owner || owner !== userId) {
        return res.status(403).json({ success: false, error: "该桥接 Token 不属于当前账号" });
      }
      if (!pairInfo) {
        return res.status(426).json({
          success: false,
          code: "CLIENT_TOO_OLD",
          error: "当前 App 版本过旧：设备配对需要端到端签名（E2E），请升级 App 后重试",
        });
      }
      const pairErr = e2eValidatePairInfo(pairInfo);
      if (pairErr) {
        return res.status(400).json({ success: false, code: pairErr, error: `配对信息无效（${pairErr}）` });
      }
      const safePair = e2eSanitizePairInfo(pairInfo);
      const now = Date.now();
      const existing = e2ePairRequests.get(safePair.pairId);
      if (existing && existing.token !== token) {
        return res.status(403).json({ success: false, error: "配对请求与桥接不匹配" });
      }
      const keepStatus = existing && existing.status !== "expired" ? existing.status : "pending";
      e2ePairRequests.set(safePair.pairId, {
        pairId: safePair.pairId,
        token,
        ownerUserId: userId,
        e2ePair: safePair,
        status: keepStatus as E2EPairRequest["status"],
        createdAt: existing?.createdAt || now,
        expiresAt: existing && existing.status !== "expired" ? existing.expiresAt : now + E2E_PAIR_TTL_MS,
        deliveredAt: existing?.deliveredAt,
        viaAuthPoll: false,
        ...(keepStatus === "approved" || keepStatus === "rejected" ? {
          code: existing?.code,
          message: existing?.message,
          deviceName: existing?.deviceName,
          addedAt: existing?.addedAt,
          resolvedAt: existing?.resolvedAt,
        } : {}),
      });
      const rec = e2ePairRequests.get(safePair.pairId)!;
      return res.json({
        success: true,
        pairId: rec.pairId,
        status: rec.status,
        expiresIn: Math.max(0, Math.floor((rec.expiresAt - now) / 1000)),
      });
    } catch (err: any) {
      res.status(500).json({ success: false, error: err.message });
    }
  });

  // App 轮询配对结果（必须带登录身份 + 只能是自己的请求）
  app.get("/api/bridge/e2e-pair", async (req, res) => {
    try {
      const userId = String(req.query.userId || "").trim();
      const pairId = String(req.query.pairId || "").trim();
      if (!userId || !pairId) return res.status(400).json({ success: false, error: "缺少 userId 或 pairId" });
      if (!(await verifyUserIdentity(req, res, userId, "查询端到端配对结果"))) return;
      const rec = e2ePairRequests.get(pairId);
      if (!rec) {
        return res.json({ success: true, status: "pending", pairId, message: "等待电脑端校验" });
      }
      if (rec.ownerUserId !== userId) {
        return res.status(403).json({ success: false, error: "无权查看该配对请求" });
      }
      const now = Date.now();
      if (rec.status === "pending" && now > rec.expiresAt) {
        rec.status = "expired";
      }
      return res.json({
        success: true,
        status: rec.status,
        pairId,
        code: rec.code || "",
        message: rec.message || "",
        deviceId: rec.e2ePair?.deviceId || "",
        deviceName: rec.deviceName || rec.e2ePair?.deviceName || "",
        bkid: rec.e2ePair?.bkid || "",
        ...(rec.addedAt ? { addedAt: rec.addedAt } : {}),
      });
    } catch (err: any) {
      res.status(500).json({ success: false, error: err.message });
    }
  });

  // 桥接轮询：回传上一批配对校验结果 + 取走待校验的配对请求（用桥接 token 鉴权）
  app.post("/api/bridge/e2e-pair-poll", async (req, res) => {
    try {
      const body = req.body || {};
      const token = String(body.token || "").trim();
      if (!isPlausibleAgentToken(token)) {
        return res.status(401).json({ success: false, error: "无效或缺失的 Agent Token" });
      }
      const owner = await resolveTokenOwnerUserId(token);
      if (!owner) return res.status(403).json({ success: false, error: "Token 未绑定任何账号" });
      const now = Date.now();
      // 1) 回传结果（桥接用本地 pairSecret 验完 proof 的结论）
      const results = Array.isArray(body.results) ? body.results.slice(0, 32) : [];
      for (const r of results) {
        if (!r || typeof r !== "object") continue;
        const pid = String(r.pairId || "").trim();
        if (!pid) continue;
        let rec = e2ePairRequests.get(pid);
        if (rec && rec.token !== token) continue; // 不能改别的桥接的配对结果
        if (!rec) {
          rec = {
            pairId: pid,
            token,
            ownerUserId: owner,
            e2ePair: null,
            status: "pending",
            createdAt: now,
            expiresAt: now + E2E_PAIR_TTL_MS,
            viaAuthPoll: true,
          };
          e2ePairRequests.set(pid, rec);
        }
        rec.status = r.ok === true ? "approved" : "rejected";
        rec.code = String(r.code || (r.ok === true ? "OK" : "E2E_PAIR_REJECTED")).slice(0, 64);
        rec.message = String(r.message || "").slice(0, 200);
        if (r.ok === true) {
          if (typeof r.deviceName === "string") rec.deviceName = r.deviceName.slice(0, 64);
          if (typeof r.addedAt === "string") rec.addedAt = r.addedAt.slice(0, 40);
        }
        rec.resolvedAt = now;
        console.log(`[E2E Pair] ${pid} → ${rec.status} (${rec.code}) owner=${owner}`);
      }
      // 2) 取走待校验请求（只下发本 token 的；已下发过的隔 5 秒重发一次防丢）
      const requests: any[] = [];
      for (const rec of e2ePairRequests.values()) {
        if (rec.token !== token || rec.status !== "pending" || rec.viaAuthPoll) continue;
        if (now > rec.expiresAt) { rec.status = "expired"; continue; }
        if (rec.deliveredAt && now - rec.deliveredAt < 5000) continue;
        rec.deliveredAt = now;
        requests.push({ pairId: rec.pairId, e2ePair: rec.e2ePair });
        if (requests.length >= 8) break;
      }
      return res.json({ success: true, requests });
    } catch (err: any) {
      res.status(500).json({ success: false, error: err.message });
    }
  });

  // WebSocket Proxy for Real-time Streaming FunASR
  const wss = new WebSocketServer({ noServer: true });
  // WebSocket Server for the Local Agent Hub
  const agentWss = new WebSocketServer({ noServer: true });
  // App 端推送通道（手机/电脑客户端）：把服务端已经在广播的事件真正送到端上，
  // 而不是让客户端靠 4 秒 / 12 秒轮询去"猜"有没有变化。
  const appWss = new WebSocketServer({ noServer: true });

  httpServer.on("upgrade", (request, socket, head) => {
    try {
      const requestUrl = new URL(request.url || "", `http://${request.headers.host || "localhost"}`);
      if (requestUrl.pathname === "/api/funasr-ws") {
        wss.handleUpgrade(request, socket, head, (ws) => {
          wss.emit("connection", ws, request);
        });
      } else if (requestUrl.pathname === "/ws/agent") {
        agentWss.handleUpgrade(request, socket, head, (ws) => {
          agentWss.emit("connection", ws, request);
        });
      } else if (requestUrl.pathname === "/ws/app") {
        appWss.handleUpgrade(request, socket, head, (ws) => {
          appWss.emit("connection", ws, request);
        });
      }
    } catch (err) {
      console.error("[WS Upgrade Error]", err);
    }
  });

  /**
   * App 端推送通道：把服务端原本只走 socket.io 的事件，真正推给手机/电脑客户端。
   *
   * 背景：服务端一直在广播 17 种事件（设置变更、上下线、审批、任务进度、消息等），
   * 但 Flutter 端从来没有 socket.io 客户端 —— 没人听。于是只能靠：
   *   · 4 秒一次的会话轮询（在线状态/令牌/桥接指令/切换锁/设置版本号）
   *   · 12 秒一次的消息漫游拉取
   * 这些轮询每天每台设备要发近 3 万次请求，而且审批这类"只在某一轮次里才有通道"
   * 的事件一旦错过就彻底收不到。这里补一条双向通道，轮询降级为兜底。
   */
  interface AppSocket {
    ws: WSWebSocket;
    userId: string;
    clientSessionId: string;
    deviceType: string;
    lastPing: number;
  }
  const appSockets = new Map<string, AppSocket>();

  /**
   * 只推给某一个会话（对应 socket.io 的 `session_<clientSessionId>` 房间）。
   *
   * 为什么必须有：顶号通知同时发往 `session_<被顶的旧id>` 与
   * `user_<用户名>_<设备类型>`。镜像层如果只认 `user_*` 前缀，`session_*`
   * 就会落进 pushToAll（推给**所有**在线连接）—— 实测手机端因此收到了
   * 电脑端的顶号通知。appSockets 的 key 正好就是 clientSessionId，直接查表即可。
   */
  const pushToSession = (clientSessionId: string, event: string, payload: any) => {
    if (!clientSessionId) return;
    const conn = appSockets.get(clientSessionId);
    if (!conn || conn.ws.readyState !== WSWebSocket.OPEN) return;
    try {
      conn.ws.send(JSON.stringify({ event, data: payload ?? null, at: Date.now() }));
    } catch {}
  };

  const pushToUser = (userId: string, event: string, payload: any, deviceType?: string) => {
    if (!userId) return;
    for (const conn of appSockets.values()) {
      if (conn.userId !== userId) continue;
      // 指定设备类型时只推该类型：socket.io 房间名区分 user_<id> 与
      // user_<id>_<device>，而 App 推送通道此前只按 userId 过滤，
      // 于是"发给电脑端"的事件（如顶号通知）也会落到手机上。
      if (deviceType && conn.deviceType !== deviceType) continue;
      if (conn.ws.readyState !== WSWebSocket.OPEN) continue;
      try {
        conn.ws.send(JSON.stringify({ event, data: payload ?? null, at: Date.now() }));
      } catch {}
    }
  };

  const pushToAll = (event: string, payload: any) => {
    for (const conn of appSockets.values()) {
      if (conn.ws.readyState !== WSWebSocket.OPEN) continue;
      try {
        conn.ws.send(JSON.stringify({ event, data: payload ?? null, at: Date.now() }));
      } catch {}
    }
  };

  // 把既有的 socket.io 广播"顺带"复制一份到 App 推送通道：
  // 全项目 17 处 io.emit / io.to(room).emit 不用逐个改写，新加的事件也自动覆盖。
  const originalIoEmit = io.emit.bind(io);
  (io as any).emit = (event: string, ...args: any[]) => {
    try {
      pushToAll(event, args[0]);
    } catch {}
    return (originalIoEmit as any)(event, ...args);
  };
  const originalIoTo = io.to.bind(io);
  (io as any).to = (room: string) => {
    const target: any = (originalIoTo as any)(room);
    const originalTargetEmit = target.emit.bind(target);
    target.emit = (event: string, ...args: any[]) => {
      try {
        if (typeof room === "string" && room.startsWith("session_")) {
          // session_<clientSessionId>：只推给那一个会话的连接，绝不能全推
          pushToSession(room.slice("session_".length), event, args[0]);
        } else {
          // room 形如 user_<userId> 或 user_<userId>_<deviceType>：
          // 前者推给该用户全部设备，后者只推给对应设备类型。
          const m = /^user_(.+?)(?:_(mobile|desktop))?$/.exec(room);
          if (m && m[1]) pushToUser(m[1], event, args[0], m[2]);
          else pushToAll(event, args[0]);
        }
      } catch {}
      return originalTargetEmit(event, ...args);
    };
    return target;
  };

  /**
   * 桥接上/下线只通知「拥有这枚 Token 的账号」。
   *
   * 以前这里是 `io.emit`（全服广播），而所有 io.emit 都会被镜像到 App 推送通道
   * （见上面 io.emit 的包装），客户端拿到 agent_status_change 又不校验 token ——
   * 于是**别人电脑上的桥接上下线会把你的手机打成在线/离线**，进而触发一次
   * "电脑端刚上线 → 拉一次目录"。实测桌面端日志里 `Agent 在线状态更新: true`
   * 连着出现 5 次、中间没有任何一次 false，就是这条链路。
   *
   * 归属未知时（启动早期/老数据）仍退回广播：客户端已按 token 自行过滤。
   */
  const emitAgentStatusChange = (
    token: string,
    online: boolean,
    ownerUserId?: string,
    clientName?: string,
  ) => {
    const payload: any = { token, online };
    if (clientName) payload.clientName = clientName;
    const owner = (ownerUserId || connectedAgents.get(token)?.ownerUserId || "").trim();
    if (owner) {
      io.to(`user_${owner}`).emit("agent_status_change", payload);
      return;
    }
    io.emit("agent_status_change", payload);
  };

  appWss.on("connection", async (clientWs, request) => {
    let conn: AppSocket | null = null;
    try {
      const requestUrl = new URL(request.url || "", `http://${request.headers.host || "localhost"}`);
      const userId = (requestUrl.searchParams.get("userId") || "").trim();
      const clientSessionId = (requestUrl.searchParams.get("clientSessionId") || "").trim();
      const deviceType = (requestUrl.searchParams.get("deviceType") || "mobile").trim();

      if (!userId || userId === "guest" || !clientSessionId) {
        clientWs.send(JSON.stringify({ event: "auth_error", data: { message: "缺少 userId 或 clientSessionId" } }));
        clientWs.close(4001, "bad params");
        return;
      }

      // 与 check-session 同一套单点互斥校验：被顶下线的设备不允许再挂长连接
      const sessions = await readStore(ACTIVE_SESSIONS_FILE, {});
      const active = sessions[userId]?.[deviceType === "mobile" ? "mobile" : "desktop"];

      // 【关键】槽位完全不存在 = 服务端从来不认识这个凭证（被清空 / 数据回滚 / 换了服务器）。
      // 早先这里只判"槽位冲突"，槽位不存在时**直接放行** —— 与 check-session 的
      // `{valid:true}` 兜底是同一个毛病的两个出口。
      // 实测（2026-10-06 清空 active_sessions.json 后）：App 拿着废弃凭证照样挂上推送通道、
      // 界面一切正常，而所有 API 都被身份守卫 403 拦下，云端同步静默失效、两端都不报错。
      // 这条路径必须用 force_logout（而不是 auth_error）：客户端对它已有完整处理
      // （停轮询 → 弹"账号已下线" → 回登录页），**老版本 App 同样认这个事件**。
      if (!active || !active.clientSessionId) {
        console.log(`[App WS] ${deviceType} 端槽位不存在，拒绝挂长连接并要求重新登录（user=${userId}）`);
        clientWs.send(JSON.stringify({
          event: "force_logout",
          data: {
            reason: "登录状态已失效，请重新登录。",
            deviceType: deviceType === "mobile" ? "mobile" : "desktop",
            kickedSessionId: clientSessionId,
            canTakeover: false,
          },
        }));
        clientWs.close(4002, "session-unknown");
        return;
      }

      if (active && active.clientSessionId && active.clientSessionId !== clientSessionId) {
        // 载荷里必须带上 kickedSessionId：少了它，客户端只能退化成"按设备类型判断"，
        // 于是同类型的每个实例（包括刚启动的这个）都会把自己当成被顶下线的那一个，
        // 表现就是"每次重启 App 都弹一次账号已下线"。
        const canTakeover = isSlotStale(active);
        clientWs.send(JSON.stringify({
          event: "force_logout",
          data: {
            reason: `您的账号已在另一台${deviceType === "mobile" ? "手机" : "电脑"}上登录，当前设备已被下线。`,
            deviceType: deviceType === "mobile" ? "mobile" : "desktop",
            kickedSessionId: active.clientSessionId,
            canTakeover,
          },
        }));
        clientWs.close(4002, "kicked");
        return;
      }

      conn = { ws: clientWs, userId, clientSessionId, deviceType, lastPing: Date.now() };
      appSockets.set(clientSessionId, conn);
      console.log(`[App WS] ${deviceType} 端已连接推送通道（user=${userId}）`);

      clientWs.send(JSON.stringify({ event: "ready", data: { userId, deviceType, at: Date.now() } }));

      clientWs.on("message", (raw) => {
        try {
          const msg = JSON.parse(raw.toString());
          if (!conn) return;
          conn.lastPing = Date.now();
          if (msg.type === "ping") {
            clientWs.send(JSON.stringify({ event: "pong", data: { at: Date.now() } }));
          }
        } catch {}
      });

      clientWs.on("close", () => {
        if (conn && appSockets.get(conn.clientSessionId)?.ws === clientWs) {
          appSockets.delete(conn.clientSessionId);
        }
        console.log(`[App WS] ${deviceType} 端推送通道已断开（user=${userId}）`);
      });

      const pingTimer = setInterval(() => {
        if (clientWs.readyState !== WSWebSocket.OPEN) {
          clearInterval(pingTimer);
          return;
        }
        // 空闲判定：180 秒没收到任何消息（含协议层 pong）才认为这条连接已死。
        //
        // 为什么从 45 秒放宽到 180 秒：手机切后台后，系统会把 Dart 定时器冻结
        // （Doze / 应用待机），几十秒内一条消息都发不出来 —— 服务端却据此判死并
        // close(4003)，用户回到 App 就看到"连接中断"。而 TCP 连接本身往往还活着，
        // 真正的死连接由下面的 pong 超时兜底。
        if (conn && Date.now() - conn.lastPing > 180000) {
          try { clientWs.close(4003, "idle timeout"); } catch {}
          clearInterval(pingTimer);
          return;
        }
        try {
          clientWs.send(JSON.stringify({ event: "ping", data: { at: Date.now() } }));
        } catch {}
      }, 20000);
      clientWs.on("close", () => clearInterval(pingTimer));
      // 协议层 pong 同样算"活着"：dart:io 的 WebSocket 会自动回 pong，
      // 即使 Dart 侧定时器被系统冻结也能证明链路仍然可用。
      clientWs.on("pong", () => {
        if (conn) conn.lastPing = Date.now();
      });
    } catch (err) {
      console.error("[App WS] 连接处理异常:", err);
      try { clientWs.close(1011, "server error"); } catch {}
    }
  });

  // Handle Local Agent WebSocket Connections
  agentWss.on("connection", async (clientWs, request) => {    try {
      const requestUrl = new URL(request.url || "", `http://${request.headers.host || "localhost"}`);
      let token = requestUrl.searchParams.get("token")?.trim() || "";
      let clientName = requestUrl.searchParams.get("clientName")?.trim() || "LxAI-Bridge-Local";

      if (!token || token === "YOUR_AGENT_TOKEN_HERE" || token === "<YOUR_AGENT_TOKEN>") {
        console.warn(`[Agent Hub] Rejected agent connection: missing or placeholder token`);
        clientWs.send(JSON.stringify({
          type: "auth_error",
          message: "未配置有效的 App 配对密钥 (Token)，请在 App 设置中查看专属配对 Token 并携带 --token 重新运行"
        }));
        setTimeout(() => clientWs.close(4001, "Token required"), 500);
        return;
      }

      /**
       * ⚠️ 2026-11-17 安全加固（审计 #42 ⑪）── 第四条路：WebSocket 握手
       *
       * register / poll / heartbeat 三条都已经要求「token 必须能归属到真实账号」，
       * 但 **WS 握手这条漏了**：原来只判「非空、不是占位符」，然后就
       * `connectedAgents.set(token, agentInfo)` 并打一行 `Local Agent connected`。
       * 于是任意 16 字符以上的随机串拿 `?token=zzzz…` 连上来，就能：
       *   · 在服务端登记一个"在线 Agent"（所有人看到假桥接上线）；
       *   · 用假 token 占位 `connectedAgents`，与真 token 撞上时抢走任务投递；
       *   · 把日志刷满 `Local Agent connected`，掩盖真实的上下线。
       *
       * 现在：**归属必须能查到**（优先继承 register 阶段已认定的 owner，避免重复读盘）。
       * 查不到就按已有的 `auth_error` 协议回一条并断开 —— 桥接那边能看到原因，
       * 而不是莫名其妙被踢。
       */
      const inheritedOwner = connectedAgents.get(token)?.ownerUserId;
      const wsOwnerUserId = inheritedOwner || (await resolveTokenOwnerUserId(token));
      if (!wsOwnerUserId) {
        console.warn(`\x1b[33m[Security] 拒绝未知归属的 Agent WebSocket 握手: ${maskToken(token)}\x1b[0m`);
        clientWs.send(JSON.stringify({
          type: "auth_error",
          message: "该 Token 未绑定任何账号，请在 App 中重新扫码配对"
        }));
        setTimeout(() => clientWs.close(4003, "Unknown token owner"), 500);
        return;
      }

      console.log(`\x1b[32m[Agent Hub] Local Agent connected with token [${maskToken(token)}] (${clientName})\x1b[0m`);
      const agentInfo: ConnectedAgent = {
        ws: clientWs,
        token,
        // 归属：优先继承注册接口（/api/agent/register）认下来的值，
        // 没有就用上面刚查到的 wsOwnerUserId —— 保证这里绝不会是 undefined
        // （否则后续上下线通知只能退回全服广播，就是 #42 ④ 那个问题）。
        ownerUserId: inheritedOwner || wsOwnerUserId,
        clientName,
        connectedAt: Date.now(),
        lastPing: Date.now(),
        mode: 'ws',
        pendingPollResolvers: [],
        queuedTasks: [],
      };
      connectedAgents.set(token, agentInfo);

      // 只通知拥有这枚 Token 的账号，不再全服广播
      emitAgentStatusChange(token, true, agentInfo.ownerUserId, clientName);

      // ⚠️ 2026-11-17：回调加了 `async` —— 下面要 await 查 token 归属（见 #42 ④）。
      // 整个回调原本零 await，且外层有 try/catch，加 async 不会改变任何时序。
      clientWs.on("message", async (raw) => {
        try {
          const msg = JSON.parse(raw.toString());
          // ── E2E：旧版桥接（无签名信封）一律拒绝 ──────────────────────────────
          // 桥接所有 WS 消息都带 e2e 信封（桥接私钥签名；中继只做结构校验，验签在 App 端）。
          if (msg.type === "register") {
            const envErr = e2eValidateResultEnvelope(msg.e2e);
            if (envErr || msg.clientInfo?.e2e !== true) {
              console.warn(`[Agent Hub] 拒绝旧版/无签名桥接注册（${envErr || "E2E_MISSING_FLAG"}），要求更新桥接脚本`);
              try {
                clientWs.send(JSON.stringify({
                  type: "bridge_too_old",
                  code: "BRIDGE_TOO_OLD",
                  message: "电脑端桥接版本过旧：已启用端到端签名（E2E），请更新电脑端 App / 桥接脚本后重试",
                }));
              } catch {}
              setTimeout(() => { try { clientWs.close(4004, "bridge too old"); } catch {} }, 300);
              return;
            }
          } else if (msg.type !== "pong" && msg.type !== "app_pong") {
            const envErr = e2eValidateResultEnvelope(msg.e2e);
            if (envErr) {
              console.warn(`[Agent Hub] 丢弃无签名/信封非法的桥接消息 type=${msg.type} (${envErr})`);
              return;
            }
          }
          if (msg.type === "register") {
            const updatedToken = (msg.token || token).trim();
            agentInfo.token = updatedToken;
            if (msg.clientInfo?.name) agentInfo.clientName = msg.clientInfo.name;
            connectedAgents.set(updatedToken, agentInfo);
            console.log(`[Agent Hub] Agent registered with token [${maskToken(updatedToken)}]`);
            emitAgentStatusChange(updatedToken, true, agentInfo.ownerUserId, agentInfo.clientName);
          } else if (msg.type === "agent_step") {
            console.log(`[Agent Hub] Agent step for task ${msg.taskId}: ${msg.step}`);
            touchPendingAgentTask(msg.taskId);
            io.emit("agent_task_step", {
              taskId: msg.taskId,
              step: msg.step,
              bridgeMsg: msg,
            });
            const pending = pendingAgentTasks.get(msg.taskId);
            if (pending) {
              generationEvents.emit(`step_${pending.assistantMessageId}`, {
                taskId: msg.taskId,
                step: msg.step,
                detail: msg.detail,
                kind: msg.kind,
                tool: msg.tool,
                status: msg.status,
                callId: msg.callId,
                bridgeMsg: msg,
              });
            }
          } else if (msg.type === "agent_content") {
            // 宿主正在产出的正文：实时转给 App（不落库、不改 genState，
            // 最终内容仍以 agent_result / done 的完整版本为准）
            const pending = pendingAgentTasks.get(msg.taskId);
            if (pending && msg.content) {
              touchPendingAgentTask(msg.taskId);
              generationEvents.emit(`content_${pending.assistantMessageId}`, {
                messageId: pending.assistantMessageId,
                content: String(msg.content),
                bridgeMsg: msg,
              });
            }
          } else if (msg.type === "agent_heartbeat") {
            // 桥接定时发来的任务存活心跳：只用于重置“无进展”计时，不产生界面事件。
            touchPendingAgentTask(msg.taskId);
          } else if (msg.type === "agent_result") {
            console.log(`[Agent Hub] Agent task completed: ${msg.taskId} (success: ${msg.success})`);
            const pending = pendingAgentTasks.get(msg.taskId);
            if (pending) {
              clearTimeout(pending.timeoutId);
              pendingAgentTasks.delete(msg.taskId);
              pending.resolve({
                success: msg.success !== false,
                output: msg.output || "",
                steps: msg.steps || [],
                bridgeMsg: msg,
              });
            }
          } else if (msg.type === "waiting_approval") {
            console.log(`[Agent Hub] Agent waiting approval for task ${msg.taskId}`);
            const pending = pendingAgentTasks.get(msg.taskId);
            if (pending) {
              touchPendingAgentTask(msg.taskId);
              io.to(`user_${pending.userId}`).emit("agent_waiting_approval", {
                taskId: msg.taskId,
                messageId: pending.assistantMessageId,
                approval: msg.approval,
                bridgeMsg: msg,
              });
              // App 没有 socket.io 客户端，只有 SSE 通道 —— 必须在这里也推一份，
              // 否则"宿主弹选项等用户点"这件事 App 永远看不到。
              generationEvents.emit(`approval_${pending.assistantMessageId}`, {
                messageId: pending.assistantMessageId,
                taskId: msg.taskId,
                approval: msg.approval,
                bridgeMsg: msg,
              });
            } else {
              io.emit("agent_waiting_approval", {
                taskId: msg.taskId,
                approval: msg.approval,
                bridgeMsg: msg,
              });
            }
          } else if (msg.type === "approval_resolved") {
            // 宿主侧已给出结论（用户点了/超时），同步给所有在等的界面
            const resolved = msg.approvalId ? { approvalId: msg.approvalId, outcome: msg.outcome } : msg;
            io.emit("agent_approval_resolved", { ...resolved, bridgeMsg: msg });
            generationEvents.emit('approval_resolved_broadcast', { ...resolved, bridgeMsg: msg });
          } else if (msg.type === "waiting_question") {
            // 宿主的 ask_user_question 挂起了：桥接轮询到就推上来，转给 App 弹卡片。
            // 注意这里**不依赖 taskId**：用户在电脑网页里发起的一轮同样可能有提问。
            // deferred=true 表示那一轮已结束（超过阻塞窗口），答复要走续跑。
            const qToken = (msg.token || token || "").trim();
            console.log(`[Agent Hub] Agent waiting user question ${msg.questionId} (session ${msg.sessionId || '-'}, state=${msg.state || (msg.deferred === true ? 'orphaned' : 'pending')})`);
            void deliverQuestionToUser(qToken, {
              questionId: String(msg.questionId || ""),
              sessionId: msg.sessionId,
              questions: Array.isArray(msg.questions) ? msg.questions : [],
              state: msg.state,
              deferred: msg.deferred === true,
              bridgeMsg: msg,
            });
          } else if (msg.type === "question_resolved") {
            // 问题已经被答复（在 App 上或在电脑端网页上）→ 让各端把卡片收起来
            const qid = String(msg.questionId || "");
            if (qid) pendingQuestions.delete(qid);
            savePendingDecisions();
            io.emit("agent_question_resolved", { questionId: qid, reason: msg.reason || "closed", bridgeMsg: msg });
          } else if (msg.type === "approval_requested") {
            // 宿主挂起了授权请求（工具审批 / 文件沙箱越权升级）→ 转给 App 卡片。
            // 同样**不依赖 taskId**：网页端发起的一轮、或后台升级产生的审批都会走到这里。
            const aToken = (msg.token || token || "").trim();
            console.log(`[Agent Hub] Agent waiting approval ${msg.approvalId} (tool ${msg.tool || '-'}, state=${msg.state || (msg.deferred === true ? 'orphaned' : 'pending')})`);
            void deliverApprovalToUser(aToken, {
              approvalId: String(msg.approvalId || ""),
              sessionId: msg.sessionId,
              tool: msg.tool,
              reason: msg.reason,
              state: msg.state,
              deferred: msg.deferred === true,
              bridgeMsg: msg,
            });
          } else if (msg.type === "approval_closed") {
            // 审批已被裁决（App 上、或电脑端网页上）→ 各端收起卡片
            const aid = String(msg.approvalId || "");
            if (aid) pendingApprovals.delete(aid);
            savePendingDecisions();
            io.emit("agent_approval_resolved", { approvalId: aid, outcome: "resolved", bridgeMsg: msg });
          } else if (msg.type === "sync_sessions" || msg.type === "sessions_result") {
            agentInfo.workspaces = msg.workspaces || [];
            agentInfo.sessions = msg.sessions || [];
            if (msg.models) agentInfo.models = msg.models;
            console.log(`[Agent Hub] Synced ${agentInfo.sessions.length} sessions and ${agentInfo.models?.length || 0} models for agent [${maskToken(token)}]`);
            // 同 #42 ④：按 token 归属发，不再 io.emit 全局广播（见 L5526 那处的长注释）
            const ownerSync = await resolveTokenOwnerUserId(token);
            if (ownerSync) {
              io.to(`user_${ownerSync}`).emit("agent_sessions_updated", {
                token,
                workspaces: agentInfo.workspaces,
                sessions: agentInfo.sessions,
                models: agentInfo.models || [],
                bridgeMsg: msg,
              });
            } else {
              console.warn(`[Security] agent_sessions_updated 归属未知，已跳过广播（token=${String(token).slice(0, 7)}…）`);
            }
          } else if (msg.type === "pong" || msg.type === "app_pong") {
            agentInfo.lastPing = Date.now();
          }
        } catch (err) {
          console.error("[Agent Hub] Error parsing agent message:", err);
        }
      });

      clientWs.on("close", () => {
        console.log(`\x1b[33m[Agent Hub] Local Agent disconnected for token [${maskToken(token)}]\x1b[0m`);
        if (connectedAgents.get(token)?.ws === clientWs) {
          connectedAgents.delete(token);
          emitAgentStatusChange(token, false, agentInfo.ownerUserId);
        }

        // Fail-fast any pending tasks that were waiting for this disconnected agent
        for (const [taskId, taskInfo] of pendingAgentTasks.entries()) {
          if (taskInfo.token === token) {
            clearTimeout(taskInfo.timeoutId);
            pendingAgentTasks.delete(taskId);
            taskInfo.reject(new Error("本地 Agent 桥接连接已中断，任务已中止。"));
            io.to(`user_${taskInfo.userId}`).emit("agent_task_finished", {
              messageId: taskInfo.assistantMessageId,
              taskId,
              result: {
                status: "failed",
                steps: ["⚠️ 本地 Agent 桥接已断开连接"],
                rawOutput: "Agent Disconnected",
                timestamp: new Date().toISOString()
              }
            });
          }
        }
      });

      clientWs.on("error", (err) => {
        console.error("[Agent Hub] Agent WS error:", err);
      });
    } catch (err) {
      console.error("[Agent Hub] Setup error:", err);
    }
  });

  wss.on("connection", async (clientWs, request) => {
    try {
      const requestUrl = new URL(request.url || "", `http://${request.headers.host || "localhost"}`);
      let targetEndpoint = requestUrl.searchParams.get("endpoint");

      if (!targetEndpoint) {
        console.error("[FunASR WS Proxy] Missing target endpoint");
        clientWs.close(1008, "Missing endpoint parameter");
        return;
      }

      targetEndpoint = targetEndpoint.trim();
      if (targetEndpoint.startsWith("http://")) {
        targetEndpoint = targetEndpoint.replace("http://", "ws://");
      } else if (targetEndpoint.startsWith("https://")) {
        targetEndpoint = targetEndpoint.replace("https://", "wss://");
      } else if (!targetEndpoint.startsWith("ws://") && !targetEndpoint.startsWith("wss://")) {
        if (targetEndpoint.includes('.') && !targetEndpoint.startsWith('127.') && !targetEndpoint.startsWith('192.168.') && !targetEndpoint.startsWith('10.') && !targetEndpoint.startsWith('localhost')) {
          targetEndpoint = `wss://${targetEndpoint}`;
        } else {
          targetEndpoint = `ws://${targetEndpoint}`;
        }
      }

      /**
       * ⚠️ 2026-11-17 安全加固（审计 #42 ⑦）── SSRF
       *
       * 上面那段「协议补全」里夹着一个**假白名单**：它只判断 url 字符串前缀
       * （`!startsWith('127.')` 之类），而且**只在"没写协议"那个分支里生效** ——
       * 显式写 `ws://169.254.169.254/…` 就直接跳过全部检查。
       * 即使生效也拦不住：`http://2130706433`（十进制 IP）、`http://0x7f000001`
       * （十六进制）、`http://[::1]`（IPv6 回环）、`http://169.254.169.254`
       * （云元数据）、以及任何域名解析到内网的情况。
       *
       * 这里有现成的 `ssrfViolation()` —— 它做的是「字面 IP 直接判 + 域名先
       * resolve 再逐个判内网」的完整版本，ASR 的 HTTP 代理端点一直在用它。
       * 这个 WS 端点**漏掉了**，现在补上。
       *
       * 注意：`ssrfViolation` 只认 http/https 协议，所以先把 ws/wss 换成
       * http/https 去校验（主机名部分完全一致），通过后仍用 ws/wss 连接。
       *
       * ⚠️ 本地 ASR（如 `ws://127.0.0.1:10096`）会被这条规则拒绝 —— 这是**故意的**：
       * 服务端不该替任意调用方去连内网。需要连本机的部署，在 `.env` 里配
       * `ASR_ALLOWED_HOSTS=127.0.0.1` 显式声明（`ssrfViolation` 里第一段就是它）。
       */
      const probeUrl = targetEndpoint.replace(/^wss:\/\//, "https://").replace(/^ws:\/\//, "http://");
      const ssrfReason = await ssrfViolation(probeUrl);
      if (ssrfReason) {
        console.error(`\x1b[31m[Security] FunASR WS 目标被 SSRF 规则拒绝: ${ssrfReason}（target=${targetEndpoint}）\x1b[0m`);
        clientWs.close(1008, "Target endpoint not allowed");
        return;
      }

      console.log(`[FunASR WS Proxy] Proxying WebSocket connection to target: ${targetEndpoint}`);

      const rawSubprotocol = request.headers['sec-websocket-protocol'];
      let protocols: string[] = ['binary'];
      if (rawSubprotocol) {
        const parsed = rawSubprotocol.split(',').map((s) => s.trim()).filter(Boolean);
        if (parsed.length > 0) {
          protocols = parsed;
        }
      }

      console.log(`[FunASR WS Proxy] Connecting to target WS: ${targetEndpoint} with protocols:`, protocols);
      
      /**
       * ⚠️ 2026-11-17 安全加固（审计 #42 ⑦）── TLS 证书校验
       *
       * 原来硬编码 `rejectUnauthorized: false`：**连上游 ASR 时完全不验证证书**。
       * 而这条链路会带上语音内容（可能还有上游 key），等于在内网出口上开了一扇
       * 「任何中间人都能冒充 ASR 服务端」的门 —— 尤其在公共 WiFi / 被劫持的路由器下。
       *
       * 现在默认 `true`。只有显式设置 `ASR_INSECURE_TLS=1` 时才放开（并打警告）——
       * 与桥接脚本的 `--insecure` 是同一个模式：**要放开必须是显式、可见的动作**，
       * 不能是代码里的默认值。
       *
       * 正常上游（siliconflow / groq / 自建带正式证书的）都不需要这个开关。
       */
      const insecureTls = process.env.ASR_INSECURE_TLS === "1";
      if (insecureTls) {
        console.warn(`\x1b[33m[Security] FunASR WS 正在跳过上游 TLS 证书校验（ASR_INSECURE_TLS=1）：${targetEndpoint}\x1b[0m`);
      }
      const wsOptions: WSWebSocket.ClientOptions = {
        rejectUnauthorized: !insecureTls,
        headers: {
          'User-Agent': (request.headers['user-agent'] as string) || 'Mozilla/5.0',
        },
      };

      const targetWs = new WSWebSocket(targetEndpoint, protocols, wsOptions);
      const pendingBuffer: any[] = [];

      targetWs.on("open", () => {
        console.log(`[FunASR WS Proxy] Connected to target FunASR WS: ${targetEndpoint}`);
        while (pendingBuffer.length > 0 && targetWs.readyState === WSWebSocket.OPEN) {
          const msg = pendingBuffer.shift();
          if (msg !== undefined) targetWs.send(msg);
        }
      });

      targetWs.on("message", (data, isBinary) => {
        if (clientWs.readyState === WSWebSocket.OPEN) {
          clientWs.send(data, { binary: isBinary });
        }
      });

      targetWs.on("error", (err) => {
        console.error("[FunASR WS Proxy] Target WS error:", err.message);
        if (clientWs.readyState === WSWebSocket.OPEN) {
          clientWs.close(1011, `Target error: ${err.message}`);
        }
      });

      // 每 45 秒发送 ping 帧，防止 Cloudflare / 代理层超时断开
      const heartbeatInterval = setInterval(() => {
        if (clientWs.readyState === WSWebSocket.OPEN) {
          try {
            clientWs.ping();
          } catch (pingErr) {
            console.error("[FunASR WS Proxy] Client ping error:", pingErr);
          }
        }
        if (targetWs.readyState === WSWebSocket.OPEN) {
          try {
            targetWs.ping();
          } catch (pingErr) {
            console.error("[FunASR WS Proxy] Target ping error:", pingErr);
          }
        }
      }, 45000);

      const cleanupProxy = () => {
        clearInterval(heartbeatInterval);
      };

      targetWs.on("close", (code, reason) => {
        console.log(`[FunASR WS Proxy] Target WS closed: ${code}`);
        cleanupProxy();
        if (clientWs.readyState === WSWebSocket.OPEN) {
          clientWs.close(code, reason);
        }
      });

      clientWs.on("message", (data, isBinary) => {
        if (targetWs.readyState === WSWebSocket.OPEN) {
          targetWs.send(data, { binary: isBinary });
        } else if (targetWs.readyState === WSWebSocket.CONNECTING) {
          pendingBuffer.push(data);
        }
      });

      clientWs.on("error", (err) => {
        console.error("[FunASR WS Proxy] Client WS error:", err.message);
        cleanupProxy();
        if (targetWs.readyState === WSWebSocket.OPEN || targetWs.readyState === WSWebSocket.CONNECTING) {
          targetWs.close();
        }
      });

      clientWs.on("close", () => {
        console.log("[FunASR WS Proxy] Client WS connection closed");
        cleanupProxy();
        if (targetWs.readyState === WSWebSocket.OPEN || targetWs.readyState === WSWebSocket.CONNECTING) {
          targetWs.close();
        }
      });
    } catch (err: any) {
      console.error("[FunASR WS Proxy] Setup exception:", err);
      clientWs.close(1011, err?.message || "Proxy setup failed");
    }
  });

  // Socket.io for Real-time Sync
  /**
   * ⚠️ 2026-11-17 安全加固（审计 #42 ⑤）── socket.io 整段无鉴权，**已停用**
   *
   * 下面那个 `io.on("connection")` 挂着 8 个处理器，**一个都不校验身份**：
   *   `join_user_room` / `send_message` / `start_generation` /
   *   `delete_message` / `delete_messages_range` / `update_settings` /
   *   `check_agent_status` / `disconnect`
   *
   * 它们的 `userId` 全部取自 **payload 里自报的值**。也就是说：任何人用
   * 一个 socket.io 客户端连上来，报上别人的 userId，就能
   * **往对方会话里写消息、删对方的消息、改对方的设置、替对方起一轮生成**。
   * 这不是"某个 handler 漏了校验"，是整条通道没有任何身份概念。
   *
   * 为什么可以直接停用：**Flutter App 从来没有 socket.io 客户端**
   * （`flutter_app/lib` 里搜不到 `socket_io`；它用的是 `/ws/app` 那条自建通道）。
   * 服务端这一堆 `io.emit(...)`（53 处）**镜像层早就改成走 pushToAll/pushToUser 了**
   * （见 `io.emit` 的 monkey-patch），所以真正的推送不依赖 socket.io 连接。
   *
   * 做法：**用 `io.use()` 中间件把所有连接挡在握手阶段**。
   * 不删那 8 个 handler，是为了让 53 处 `io.emit` 继续有个对象可调
   * （没有连接时它们是空操作）；但**任何连接都进不来**，
   * 于是那 8 个没有鉴权的处理器全部变成不可达的死代码。
   *
   * 彻底删掉整块（含 `new Server(...)`）要同时改 53 处调用点，收益不抵风险，
   * 留到以后真需要清理 socket.io 时再做。
   */
  io.use((_socket, next) => {
    next(new Error("socket.io 通道已停用，请使用 /ws/app"));
  });

  io.on("connection", (socket) => {
    // 理论上到不了这里（io.use 已经拒绝）；留着当第二道保险。
    console.warn(`\x1b[33m[Security] 竟然有 socket.io 连接通过了中间件: ${socket.id}\x1b[0m`);
    try { socket.disconnect(true); } catch {}
    return;

    console.log("Client connected:", socket.id);

    // Join a room based on userId to keep data separate
    socket.on("join_user_room", (payload) => {
      let userId = "";
      let deviceType: 'mobile' | 'desktop' = "desktop";
      let clientSessionId = "";

      if (typeof payload === "object" && payload !== null) {
        userId = payload.userId || "";
        deviceType = payload.deviceType === "mobile" ? "mobile" : "desktop";
        clientSessionId = payload.clientSessionId || "";
      } else {
        userId = String(payload || "");
      }

      socket.join(`user_${userId}`);
      socket.join(`user_${userId}_${deviceType}`);
      if (clientSessionId) {
        socket.join(`session_${clientSessionId}`);
      }
      console.log(`Socket ${socket.id} joined user_${userId}, user_${userId}_${deviceType}${clientSessionId ? ', session_' + clientSessionId : ''}`);
    });

    socket.on("send_message", async ({ userId, message }) => {
      try {
        if (userId !== "guest") { // Only store for non-guests
          await withFileLock(MESSAGES_FILE, async () => {
            const allMessages = await loadMessages();
            if (!allMessages[userId]) allMessages[userId] = [];
            allMessages[userId].push(message);
            await saveMessages(allMessages);
          });
        }
        
        // Still broadcast for real-time
        io.to(`user_${userId}`).emit("receive_message", message);
      } catch (error) {
        console.error("Socket error saving message:", error);
      }
    });

    socket.on("start_generation", async ({ userId, assistantMessageId, messages, settings, images }) => {
      console.log(`[Socket] Received start_generation for user ${userId}, messageId ${assistantMessageId}`);
      try {
        console.log(`[Socket] Starting server-side generation for ${assistantMessageId}`);
        runServerSideGeneration({
          userId: userId || "guest",
          assistantMessageId,
          messages,
          settings: settings || {},
          images,
          io
        }).catch(err => {
          console.error("[Socket Background Gen Worker] Error:", err);
        });
      } catch (error) {
        console.error("Socket error initiating generation:", error);
      }
    });

    socket.on("delete_message", async ({ userId, messageId }) => {
      try {
        await withFileLock(MESSAGES_FILE, async () => {
          const allMessages = await loadMessages();
          if (allMessages[userId]) {
            allMessages[userId] = allMessages[userId].filter((m: any) => m.id !== messageId);
            await saveMessages(allMessages);
          }
        });
        io.to(`user_${userId}`).emit("message_deleted", messageId);
        void sweepUnreferencedOriginals();
      } catch (error) {
        console.error("Socket error deleting message:", error);
      }
    });

    socket.on("delete_messages_range", async ({ userId, range }) => {
      console.log(`[Socket] Received delete_messages_range for userId: ${userId}, range: ${range}`);
      try {
        let updatedUserMessages: any[] = [];
        await withFileLock(MESSAGES_FILE, async () => {
          const allMessages = await loadMessages();
          if (!allMessages[userId]) {
            console.log(`[Socket] No messages found for user: ${userId}`);
            return;
          }

          // Logic for filtering
          let messages = allMessages[userId];
          const firstMessage = messages[0];
          
          if (range === 'all') {
            console.log(`[Socket] Deleting all messages for user: ${userId}`);
            allMessages[userId] = firstMessage?.role === 'assistant' ? [firstMessage] : [];
          } else {
            const days = range as number;
            console.log(`[Socket] Deleting messages older than ${days} days for user: ${userId}`);
            const cutoff = new Date();
            cutoff.setDate(cutoff.getDate() - days);
            cutoff.setHours(0, 0, 0, 0);
            
            allMessages[userId] = messages.filter((m: any, index: number) => {
              if (index === 0 && m.role === 'assistant') return true;
              return new Date(m.timestamp) >= cutoff; // Keeps messages within the range
            });
          }
          
          await saveMessages(allMessages);
          updatedUserMessages = allMessages[userId];
        });

        console.log(`[Socket] Messages updated for user: ${userId}`);
        io.to(`user_${userId}`).emit("messages_updated", updatedUserMessages);
        void sweepUnreferencedOriginals();
      } catch (error) {
        console.error("Socket error deleting messages range:", error);
      }
    });

    socket.on("update_settings", async ({ userId, settings }) => {
      try {
        await withFileLock(SETTINGS_FILE, async () => {
          const allSettings = await loadSettingsFile();
          allSettings[userId] = settings;
          await saveSettingsFile(allSettings);
        });
        io.to(`user_${userId}`).emit("settings_updated", settings);
      } catch (error) {
        console.error("Socket error saving settings:", error);
      }
    });

    socket.on("check_agent_status", ({ token }) => {
      const cleanToken = (token || "").trim() || "";
      // Socket 上下文没有 res，改用事件回错
      if (!isPlausibleAgentToken(cleanToken)) {
        socket.emit("agent_status_response", {
          token: cleanToken,
          online: false,
          error: "invalid_token",
        });
        return;
      }
      const agent = connectedAgents.get(cleanToken);
      const isOnline = !!(agent && agent.ws.readyState === WSWebSocket.OPEN);
      socket.emit("agent_status_response", {
        token: cleanToken,
        online: isOnline,
        clientName: agent?.clientName,
        connectedAt: agent?.connectedAt,
      });
    });

    socket.on("disconnect", () => {
      console.log("Client disconnected:", socket.id);
    });
  });

  // ==========================================================================
  // 运维面板（/admin）
  //
  // 为什么要有它（2026-11-17 用户提的需求）：
  //   「给我看，运维和管理账号，算是主流那种部署无 ui 的 lumx 服务的服务器运维」
  //   —— 他要的是 Proxmox / 1Panel 那种东西：给一个没有界面的后台服务配一个能
  //   登进去看状态、看日志、做操作的面板。此前每次排查（桥接在不在线、隧道通不通、
  //   有没有报错）都只能靠本机读日志文件 + 打 JSON 端点，在外面完全做不了。
  //
  // 设计取舍：
  //   ① **不并入官网 Vite 构建** —— 单页 HTML 由中继直接返回，`npm run build`
  //      产物里不新增任何东西，也不影响官网。代价是样式手写，没有组件库。
  //   ② **必须挂在 `app.get("*")` 之前** —— 那个兜底会返回官网 index.html，
  //      挂在后面的话 /admin 永远打不开（且不报错，只是显示官网首页）。
  //   ③ **口令走环境变量 ADMIN_PASSWORD**，不落库、不进 git。没配就明确提示，
  //      不静默降级成"谁都能进"。
  //   ④ 只读优先：先能看（状态 / 日志），操作类接口等看过之后再单独加，
  //      避免一上来就有一堆能点坏东西的按钮。
  // ==========================================================================
  const ADMIN_COOKIE = "lxai_admin";
  // 2026-12-09 由 12 小时缩为 30 分钟（无操作即失效，requireAdmin 每次有效访问会顺延）：
  // 面板是运维用的不需要长驻，且该会话等于「口令 + TOTP 都验过」的凭证，活得越久越危险。
  // cookie 本身也不再带 Max-Age（session cookie，关浏览器即失效），见登录路由。
  const ADMIN_SESSION_TTL_MS = 30 * 60 * 1000; // 30 分钟（滑动过期）
  const adminSessions = new Map<string, { expiresAt: number }>();
  const adminLoginFails = new Map<string, { count: number; lockedUntil: number }>();

  /** 从 Cookie 头里取某个键（不引 cookie-parser，只要一行正则）。 */
  const readCookie = (req: any, key: string): string => {
    const raw = String(req.headers?.cookie || "");
    const m = raw.match(new RegExp(`(?:^|;\\s*)${key}=([^;]*)`));
    return m ? decodeURIComponent(m[1]) : "";
  };

  /**
   * 取真实客户端 IP：生产经 Cloudflare，`socket.remoteAddress` 恒为 127.0.0.1。
   *
   * 2026-12-09 一期访问门修正：原来依次信 `cf-connecting-ip` → `x-forwarded-for`，
   * 这两个头都能被直连者伪造，每次换一个值就能绕过「5 次锁 15 分钟」。现在：
   *   · `ADMIN_TRUST_PROXY=cf`（默认）：只信 `cf-connecting-ip`，**不再信 x-forwarded-for**；
   *   · `ADMIN_TRUST_PROXY=none`：完全忽略代理头，只用 remoteAddress。
   * ⚠️ 光靠这一条仍挡不住「伪造 cf-connecting-ip 轮换」，真正兜底的是下面的
   * **全局失败计数**（adminGlobalFails）—— 不管 IP 怎么换，总次数到顶就整体锁。
   */
  const ADMIN_TRUST_PROXY = String(process.env.ADMIN_TRUST_PROXY || "cf").trim().toLowerCase();
  const adminClientIp = (req: any): string => {
    if (ADMIN_TRUST_PROXY === "cf") {
      const cf = String(req.headers?.["cf-connecting-ip"] || "").trim();
      if (cf) return cf.slice(0, 64); // 截断：防止超长伪造值撑大 Map 键
    }
    return String(req.socket?.remoteAddress || "unknown");
  };

  /**
   * 访问门：本机 / 远程判定（设计文档 §3.2）。
   *
   * ⚠️ 不能用 remoteAddress 判本机 —— 经 cloudflared 隧道时它恒为 127.0.0.1，
   * 那样所有公网请求都会被当成本机。规则是：**带任何代理头就算远程**，
   * 不带代理头且 remoteAddress 是回环，才算本机。宁可误拒，不可误放。
   */
  const ADMIN_PROXY_HEADERS = ["cf-connecting-ip", "cf-ray", "cf-ipcountry", "cdn-loop", "x-forwarded-for", "x-forwarded-host", "x-real-ip", "forwarded"];
  const adminIsLocal = (req: any): boolean => {
    if (ADMIN_PROXY_HEADERS.some((h) => req.headers?.[h] !== undefined)) return false;
    const a = String(req.socket?.remoteAddress || "");
    return a === "127.0.0.1" || a === "::1" || a === "::ffff:127.0.0.1";
  };
  // ADMIN_REMOTE=1 才允许远程；且远程必须同时配 ADMIN_TOTP_SECRET，否则一律 503（不静默放行）
  const ADMIN_REMOTE = String(process.env.ADMIN_REMOTE || "0").trim() === "1";

  /**
   * 全局失败计数：所有来源合计，15 分钟窗口内失败 20 次 → 整体锁 15 分钟。
   * 这是堵「伪造 IP 头轮换绕过单 IP 锁」的那一刀。代价是被爆破时管理员自己也要等，
   * 但本机 SSH 转发这条路仍可用（本机请求不计入、也不受全局锁，见登录路由）。
   */
  const ADMIN_GLOBAL_FAIL_LIMIT = 20;
  const ADMIN_FAIL_WINDOW_MS = 15 * 60 * 1000;
  const adminGlobalFails = { count: 0, windowStart: 0, lockedUntil: 0 };
  const ADMIN_FAIL_MAP_MAX = 10000; // adminLoginFails 上限，防伪造 IP 把内存撑大

  // 定时清理：过期会话 + 过期失败记录（原来只在被访问时才删，只增不减）
  setInterval(() => {
    const now = Date.now();
    for (const [k, v] of adminSessions) if (v.expiresAt < now) adminSessions.delete(k);
    for (const [k, v] of adminLoginFails) if (v.lockedUntil < now && v.count < 5) adminLoginFails.delete(k);
    for (const [k, v] of adminLoginFails) if (v.lockedUntil && v.lockedUntil < now) adminLoginFails.delete(k);
  }, 10 * 60 * 1000).unref();

  /**
   * TOTP（RFC 6238，SHA1 / 30 秒 / 6 位）手写实现，零新依赖。
   * 自检用 RFC 6238 附录 B 的测试向量（见 verifyAdminTotpSelfTest）。
   */
  const base32Decode = (s: string): Buffer => {
    const alphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZ234567";
    const clean = s.toUpperCase().replace(/[\s=-]/g, "");
    let bits = 0, value = 0;
    const out: number[] = [];
    for (const ch of clean) {
      const idx = alphabet.indexOf(ch);
      if (idx < 0) throw new Error("ADMIN_TOTP_SECRET 不是合法 base32");
      value = (value << 5) | idx;
      bits += 5;
      if (bits >= 8) { out.push((value >>> (bits - 8)) & 0xff); bits -= 8; }
    }
    return Buffer.from(out);
  };
  const hotp = (key: Buffer, counter: number, digits = 6): string => {
    const buf = Buffer.alloc(8);
    buf.writeBigUInt64BE(BigInt(counter));
    const h = createHmac("sha1", key).update(buf).digest();
    const off = h[h.length - 1] & 0x0f;
    const code = ((h[off] & 0x7f) << 24) | (h[off + 1] << 16) | (h[off + 2] << 8) | h[off + 3];
    return String(code % 10 ** digits).padStart(digits, "0");
  };
  let adminTotpKey: Buffer | null = null;
  try {
    const raw = String(process.env.ADMIN_TOTP_SECRET || "").trim();
    if (raw) adminTotpKey = base32Decode(raw);
    if (adminTotpKey && adminTotpKey.length < 10) {
      console.warn("\x1b[33m[Admin] ADMIN_TOTP_SECRET 太短（<80 bit），已视为未配置\x1b[0m");
      adminTotpKey = null;
    }
  } catch (e: any) {
    console.warn(`\x1b[33m[Admin] ${e?.message ?? e}，已视为未配置\x1b[0m`);
    adminTotpKey = null;
  }
  if (ADMIN_REMOTE && !adminTotpKey) {
    console.warn("\x1b[33m[Admin] ADMIN_REMOTE=1 但没有可用的 ADMIN_TOTP_SECRET：远程访问一律 503\x1b[0m");
  }
  // 防重放：同一个时间步只认一次（验证码被截获后 30~90 秒内不能再用）
  let adminTotpLastStep = -1;
  const verifyAdminTotp = (code: string): boolean => {
    if (!adminTotpKey || !/^\d{6}$/.test(code)) return false;
    const step = Math.floor(Date.now() / 1000 / 30);
    for (const d of [-1, 0, 1]) {
      const s = step + d;
      if (s <= adminTotpLastStep) continue;
      if (timingSafeEqual(Buffer.from(hotp(adminTotpKey, s)), Buffer.from(code))) {
        adminTotpLastStep = s;
        return true;
      }
    }
    return false;
  };

  /** 口令比较：定长 + 常量时间，避免长度差异和逐字节比较泄露信息。 */
  const safeEqual = (a: string, b: string): boolean => {
    const ba = Buffer.from(a);
    const bb = Buffer.from(b);
    if (ba.length !== bb.length) {
      // 长度不同也走一次等长比较，避免用耗时差异判断长度
      timingSafeEqual(ba, ba);
      return false;
    }
    return timingSafeEqual(ba, bb);
  };

  /** 鉴权：有效会话返回 true；否则直接写响应并返回 false。 */
  const requireAdmin = (req: any, res: any): boolean => {
    const configured = (process.env.ADMIN_PASSWORD || "").trim();
    if (!configured) {
      res.status(503).json({
        error: "服务端未配置 ADMIN_PASSWORD，运维面板不可用",
        code: "ADMIN_PASSWORD_NOT_CONFIGURED",
      });
      return false;
    }
    const token = readCookie(req, ADMIN_COOKIE);
    if (!token) {
      res.status(401).json({ error: "未登录" });
      return false;
    }
    const sess = adminSessions.get(token);
    if (!sess || sess.expiresAt < Date.now()) {
      if (sess) adminSessions.delete(token);
      res.status(401).json({ error: "登录已过期，请重新登录" });
      return false;
    }
    // 滑动过期：有效访问就顺延 TTL，「30 分钟」指的是无操作时长而不是登录后的绝对时长
    sess.expiresAt = Date.now() + ADMIN_SESSION_TTL_MS;
    return true;
  };

  // --------------------------------------------------------------------------
  // 二期 ①：运维审计（2026-12-09）
  //
  // 硬前提：**没有审计就不开放任何写操作**。规则：
  //   · 追加写 JSONL（一行一条），绝不覆盖；
  //   · 单文件超 1 MB 轮转为 .1/.2/.3，最多保留 3 份旧文件（总量约 4 MB 封顶）；
  //   · 所有写入串成一条 Promise 链，避免并发 append 交错、轮转时撞写；
  //   · 写失败**向调用方抛错**（不吞）—— 危险操作据此 fail-closed：
  //     「准备执行」那条审计写不进去，就不执行。
  // 刻意不进 lxai.db：审计要能在库坏掉时照样留痕，也不想给 kv 表加一行无限增长的整份 JSON。
  // ⚠️ detail 里只放脱敏后的值（token 走 maskToken），不要塞原始凭证。
  // --------------------------------------------------------------------------
  const ADMIN_AUDIT_FILE = path.join(DATA_DIR, "admin_audit.jsonl");
  const ADMIN_AUDIT_MAX_BYTES = 1024 * 1024;
  const ADMIN_AUDIT_KEEP = 3;
  let adminAuditChain: Promise<void> = Promise.resolve();
  const adminAudit = (
    req: any,
    action: string,
    target: string,
    result: "attempt" | "ok" | "fail" | "denied",
    detail?: any,
  ): Promise<void> => {
    const entry: any = {
      at: new Date().toISOString(),
      actor: adminIsLocal(req) ? "local" : "remote+totp",
      ip: adminClientIp(req),
      action,
      target,
      result,
    };
    if (detail !== undefined) entry.detail = detail;
    const line = JSON.stringify(entry) + "\n";
    const p = adminAuditChain.then(async () => {
      await fs.mkdir(DATA_DIR, { recursive: true }).catch(() => {});
      let size = 0;
      try { size = (await fs.stat(ADMIN_AUDIT_FILE)).size; } catch { size = 0; }
      if (size > 0 && size + Buffer.byteLength(line) > ADMIN_AUDIT_MAX_BYTES) {
        // 从最旧往新挪：.2→.3、.1→.2，再把当前文件改名为 .1（Windows 上 rename 会覆盖目标）
        for (let i = ADMIN_AUDIT_KEEP - 1; i >= 1; i--) {
          await fs.rename(`${ADMIN_AUDIT_FILE}.${i}`, `${ADMIN_AUDIT_FILE}.${i + 1}`).catch(() => {});
        }
        await fs.rename(ADMIN_AUDIT_FILE, `${ADMIN_AUDIT_FILE}.1`);
      }
      await fs.appendFile(ADMIN_AUDIT_FILE, line, "utf-8");
    });
    // 链本身吞掉错误继续往下走（一次失败不能卡死后续审计），但返回给调用方的 p 保留错误
    adminAuditChain = p.catch((err) => {
      console.error("[Admin Audit] 写入失败:", err?.message ?? err);
    });
    return p;
  };

  /** 读最近 N 条审计（只读当前文件；1 MB 上限，整读可接受）。 */
  const readAdminAudit = async (limit: number): Promise<any[]> => {
    let raw = "";
    try { raw = await fs.readFile(ADMIN_AUDIT_FILE, "utf-8"); } catch { return []; }
    const out: any[] = [];
    const lines = raw.split(/\r?\n/).filter(Boolean);
    for (let i = lines.length - 1; i >= 0 && out.length < limit; i--) {
      try { out.push(JSON.parse(lines[i])); } catch { /* 半行/坏行跳过 */ }
    }
    return out; // 新的在前
  };

  // 版本标记（2026-12-09 界面重做时加）：用户靠面板左下角这串判断「我看到的是不是新版」。
  // 优先用环境变量里的 git 短哈希（GIT_SHA / SOURCE_VERSION），再拼上入口文件（生产即 dist/server.cjs）
  // 的修改时间（≈ 构建时间，UTC）；都拿不到才回落到 SERVER_BOOT_ID。只保留安全字符，直接拼进 HTML。
  const ADMIN_BUILD_TAG = (() => {
    const sha = String(process.env.GIT_SHA || process.env.SOURCE_VERSION || "").trim().slice(0, 7);
    let built = "";
    try {
      built = fsSync.statSync(process.argv[1] || "").mtime.toISOString().slice(0, 16).replace("T", " ") + "Z";
    } catch { built = ""; }
    const tag = [sha, built].filter(Boolean).join(" · ") || SERVER_BOOT_ID;
    return tag.replace(/[^\w .:·-]/g, "");
  })();

  /** 面板单页。纯静态 + 前端 fetch，样式手写（不依赖 Tailwind 构建产物）。 */
  const ADMIN_PANEL_HTML = [
    "<!doctype html><html lang=\"zh-CN\"><head>",
    "<meta charset=\"utf-8\"><meta name=\"viewport\" content=\"width=device-width,initial-scale=1\">",
    "<title>LxAI 运维面板</title>",
    "<meta name='color-scheme' content='light dark'>",
    // 双主题：在 <style> 之前同步定好 data-theme，避免首屏先按默认色闪一下再切。
    // 优先 localStorage 里用户手动选过的值；没选过就跟随系统 prefers-color-scheme。只存本地，不加服务端字段。
    "<script>(function(){var t=null;try{t=localStorage.getItem('lxai_admin_theme')}catch(e){}if(t!=='light'&&t!=='dark'){try{t=matchMedia('(prefers-color-scheme: light)').matches?'light':'dark'}catch(e){t='dark'}}document.documentElement.setAttribute('data-theme',t)})()</script>",
    "<style>",
    // 2026-12-09 界面重做：双主题（白天 / 黑夜），挂在 <html data-theme>。两套是分别调的配色，不是反色。
    // 新增颜色一律走变量，别在下面写死色值（写死的颜色到另一套主题里会很刺眼）。
    ":root,[data-theme=dark]{--bg:#070b16;--bg2:#0f1730;--card:rgba(20,29,52,.72);--line:rgba(140,170,240,.14);--fg:#e8eefc;--dim:#8e9dc0;",
    "--field:#0b1224;--pre:#060a14;--ok:#3ddc97;--warn:#f2c14e;--err:#ff6b7a;--accent:#7c9cff;--accent2:#b47cff;",
    "--glow1:rgba(124,156,255,.28);--glow2:rgba(180,124,255,.18);--shadow:0 12px 32px rgba(0,0,0,.38);--chip:rgba(124,156,255,.12);color-scheme:dark}",
    "[data-theme=light]{--bg:#f5f7fc;--bg2:#e6ecf9;--card:rgba(255,255,255,.86);--line:rgba(30,50,110,.11);--fg:#18203a;--dim:#5c6987;",
    "--field:#f8faff;--pre:#f1f4fb;--ok:#0e9a61;--warn:#b26b00;--err:#d6334a;--accent:#4c66e8;--accent2:#8a55f0;",
    "--glow1:rgba(76,102,232,.16);--glow2:rgba(138,85,240,.12);--shadow:0 8px 24px rgba(30,50,110,.10);--chip:rgba(76,102,232,.08);color-scheme:light}",
    "*{box-sizing:border-box}html{min-height:100%}",
    "body{margin:0;min-height:100vh;color:var(--fg);background:radial-gradient(900px 520px at 0% -10%,var(--glow1),transparent 60%),",
    "radial-gradient(800px 480px at 100% 0%,var(--glow2),transparent 60%),linear-gradient(180deg,var(--bg),var(--bg2));background-attachment:fixed;",
    "font:15px/1.6 -apple-system,BlinkMacSystemFont,'Segoe UI','PingFang SC','Microsoft YaHei',sans-serif;-webkit-font-smoothing:antialiased;-webkit-tap-highlight-color:transparent}",
    // 主题切换过渡：只过渡颜色类属性、0.25 秒，够柔和又不拖慢操作
    "body,.card,input,button,pre,table,th,td,.tag,.theme-btn{transition:background-color .25s ease,color .25s ease,border-color .25s ease,box-shadow .25s ease,transform .15s ease}",
    ".wrap{max-width:1100px;margin:0 auto;padding:20px 16px 72px}",
    "h1{font-size:20px;margin:0;font-weight:700;letter-spacing:.01em}",
    ".sub{color:var(--dim);font-size:12px;margin:6px 0 18px}",
    // padding-right 给右上角固定的主题按钮让位，避免盖住「退出登录」
    ".top{display:flex;align-items:center;gap:10px;padding-right:52px;min-height:44px}.brand{display:flex;align-items:center;gap:10px;flex:1;min-width:0}",
    ".logo{width:56px;height:56px;border-radius:18px;margin:0 auto 14px;display:grid;place-items:center;font-weight:800;font-size:20px;color:#fff;",
    "background:linear-gradient(135deg,var(--accent),var(--accent2));box-shadow:0 8px 24px var(--glow1);animation:float 6s ease-in-out infinite}",
    ".logo.sm{width:34px;height:34px;border-radius:11px;font-size:13px;margin:0;animation:none}",
    ".grid{display:grid;grid-template-columns:repeat(auto-fit,minmax(240px,1fr));gap:12px}",
    ".card{background:var(--card);border:1px solid var(--line);border-radius:16px;padding:14px 16px;box-shadow:var(--shadow);",
    "-webkit-backdrop-filter:blur(14px);backdrop-filter:blur(14px);animation:rise .45s ease both}",
    ".grid .card:nth-child(2){animation-delay:.05s}.grid .card:nth-child(3){animation-delay:.1s}.grid .card:nth-child(4){animation-delay:.15s}.grid .card:nth-child(5){animation-delay:.2s}",
    ".card h2{font-size:11px;color:var(--dim);margin:0 0 10px;font-weight:600;text-transform:uppercase;letter-spacing:.08em}",
    ".row{display:flex;justify-content:space-between;gap:12px;padding:4px 0;font-size:13px;border-top:1px dashed var(--line)}.card h2+.row{border-top:0}",
    ".row span:first-child{color:var(--dim)}.row span:last-child{text-align:right;word-break:break-all;font-variant-numeric:tabular-nums}",
    ".ok{color:var(--ok)}.warn{color:var(--warn)}.err{color:var(--err)}",
    ".dot{display:inline-block;width:8px;height:8px;border-radius:50%;margin-right:6px;box-shadow:0 0 0 3px var(--chip);animation:pulse 2s ease-in-out infinite}",
    "pre{background:var(--pre);border:1px solid var(--line);border-radius:14px;padding:12px;",
    "overflow:auto;max-height:420px;font:12px/1.55 ui-monospace,SFMono-Regular,Menlo,Consolas,monospace;margin:0;white-space:pre-wrap;word-break:break-all}",
    "button{font:inherit;font-size:14px;font-weight:600;border:0;border-radius:12px;padding:10px 16px;cursor:pointer;color:var(--fg);background:var(--chip)}",
    "button:active{transform:scale(.97)}button:disabled{opacity:.55;cursor:default}",
    ".primary{color:#fff;background:linear-gradient(135deg,var(--accent),var(--accent2));box-shadow:0 6px 18px var(--glow1)}",
    ".primary:hover{box-shadow:0 8px 24px var(--glow1);transform:translateY(-1px)}.block{width:100%;padding:13px 16px;font-size:15px}",
    ".ghost{background:transparent;border:1px solid var(--line);color:var(--dim)}.ghost:hover{color:var(--fg);border-color:var(--accent)}",
    ".sm{padding:6px 12px;font-size:12px;border-radius:10px}",
    "label{display:block;font-size:12px;color:var(--dim);margin:0 0 6px 2px}",
    // 16px：低于 16px 时 iOS Safari 聚焦输入框会自动放大页面
    "input{background:var(--field);border:1px solid var(--line);border-radius:12px;color:var(--fg);padding:12px 14px;font-size:16px;width:100%;outline:none}",
    "input:focus{border-color:var(--accent);box-shadow:0 0 0 4px var(--chip)}input::placeholder{color:var(--dim);opacity:.7}",
    // 口令框伪装成圆点（见下方 #pwd 的说明）：不是 type=password，系统就不会把它当密码字段套浮层
    ".secret{-webkit-text-security:disc}",
    // 2026-12-09 移动端修正：Android Chrome 对 autocomplete=current-password 的框套 :-webkit-autofill
    // 浅色背景，普通 background 盖不住，只能用 inset box-shadow 铺满；文字色也得用
    // -webkit-text-fill-color 覆盖，否则填入的字是黑的。不用 autocomplete=off（现代 Chrome 会忽略）。
    // 桌面端未触发 autofill 时这些规则不生效，表现不变。
    // 2026-12-09 界面重做时修正：实测这条盖不住手机上的白框 —— 那是系统级 Autofill 浮层，不归页面 CSS 管；
    // 口令框已改为 type=text 绕开（见 #pwd）。这条规则保留，兜底浏览器自身的 autofill 底色，色值改走 var(--field) 以适配双主题。
    "input:-webkit-autofill,input:-webkit-autofill:hover,input:-webkit-autofill:focus{",
    "-webkit-box-shadow:0 0 0 1000px var(--field) inset;box-shadow:0 0 0 1000px var(--field) inset;",
    "-webkit-text-fill-color:var(--fg);caret-color:var(--fg);transition:background-color 9999s ease-out 0s}",
    ".login{min-height:100vh;display:flex;align-items:center;justify-content:center;padding:24px 18px}",
    ".login-card{width:100%;max-width:380px;padding:28px 22px 22px;border-radius:22px}",
    ".login h1{text-align:center}.login .sub{text-align:center;margin-bottom:22px}",
    ".field{margin-bottom:14px}.err-msg{color:var(--err);font-size:13px;min-height:20px;margin-top:12px;text-align:center}",
    ".hidden{display:none!important}.bar{display:flex;gap:10px;align-items:center;margin:24px 0 10px}",
    ".bar h2{font-size:14px;margin:0;font-weight:650;flex:1}",
    ".tag{background:var(--chip);border:1px solid var(--line);border-radius:999px;padding:2px 10px;font-size:11px;color:var(--dim)}",
    // 二期：用户 / 槽位 / 桥接表格与危险按钮
    // （重做时补：表格外包一层横向滚动，手机上列多时左右滑，不把整页撑宽）
    ".tbl-wrap{overflow-x:auto;-webkit-overflow-scrolling:touch;border-radius:14px}",
    "table{width:100%;min-width:560px;border-collapse:separate;border-spacing:0;font-size:12px;background:var(--card);border:1px solid var(--line);border-radius:14px;overflow:hidden}",
    "th,td{border-bottom:1px solid var(--line);padding:8px 10px;text-align:left;white-space:nowrap}th{color:var(--dim);font-weight:600;background:var(--chip)}tr:last-child td{border-bottom:0}",
    ".danger{background:var(--err);color:#fff;padding:5px 11px;font-size:12px;border-radius:9px}",
    ".theme-btn{position:fixed;top:12px;right:12px;z-index:20;width:42px;height:42px;padding:0;border-radius:50%;font-size:18px;line-height:42px;",
    "background:var(--card);border:1px solid var(--line);box-shadow:var(--shadow);-webkit-backdrop-filter:blur(12px);backdrop-filter:blur(12px)}",
    ".theme-btn:hover{transform:rotate(-15deg)}",
    // 版本标记：极小、半透明、不可点，只给人核对「看到的是不是新版」
    ".ver{position:fixed;left:10px;bottom:6px;font:10px/1 ui-monospace,Menlo,Consolas,monospace;color:var(--dim);opacity:.5;pointer-events:none;z-index:5}",
    "@keyframes rise{from{opacity:0;transform:translateY(10px)}to{opacity:1;transform:none}}",
    "@keyframes float{0%,100%{transform:translateY(0)}50%{transform:translateY(-4px)}}",
    "@keyframes pulse{0%,100%{opacity:1}50%{opacity:.45}}",
    "@media (max-width:600px){.wrap{padding:14px 12px 64px}.grid{grid-template-columns:1fr}h1{font-size:18px}}",
    "@media (prefers-reduced-motion:reduce){*{animation:none!important;transition:none!important}}",
    "</style></head><body>",
    "<button id='themeBtn' class='theme-btn' type='button' aria-label='切换主题'></button>",
    "<div id='login' class='login'><div class='card login-card'>",
    "<div class='logo'>Lx</div>",
    "<h1>LxAI 运维面板</h1><div class='sub'>输入管理口令进入</div>",
    // 2026-12-09 白框修正：手机上口令框被浅色矩形 + 橙色手柄填满，是 Android 系统级 Autofill（密码管理器）
    // 对「密码字段」画的浮层，页面 CSS 管不到（动态码框不是密码字段所以没事）。不和系统 UI 硬碰：
    // 改成 type=text + -webkit-text-security:disc 显示圆点，name 不含 password、autocomplete=off，
    // 再加几个主流密码管理器的忽略标记。⚠️ 别改回 type=password，白框会回来。
    "<div class='field'><label for='pwd'>管理口令</label><input id='pwd' class='secret' type='text' name='lxai-admin-key' placeholder='••••••••' autocomplete='off' autocapitalize='off' autocorrect='off' spellcheck='false' data-lpignore='true' data-1p-ignore='true' data-form-type='other'></div>",
    // 远程访问时必填；本机访问服务端不校验，留空即可
    "<div class='field'><label for='totp'>动态验证码</label><input id='totp' inputmode='numeric' maxlength='6' placeholder='远程访问必填' autocomplete='one-time-code'></div>",
    "<button id='loginBtn' class='primary block'>进入</button>",
    "<div id='loginErr' class='err-msg'></div></div></div>",
    "<div id='panel' class='wrap hidden'>",
    // 2026-12-09：「退出登录」挪到右上角（原来藏在日志栏「刷新」旁边，不显眼）
    "<header class='top'><div class='brand'><span class='logo sm'>Lx</span><h1>LxAI 运维面板</h1></div>",
    "<button id='logout' class='ghost sm'>退出登录</button></header>",
    "<div class='sub' id='meta'>加载中…</div>",
    "<div class='grid' id='cards'></div>",
    "<div class='bar'><h2>最近日志</h2><span class='tag' id='logTag'></span>",
    "<button id='refresh' class='primary sm'>刷新</button></div>",
    "<pre id='logs'>加载中…</pre>",
    // 二期：用户、槽位、桥接、审计
    "<div class='bar'><h2>用户</h2></div><div id='users' class='tbl-wrap'>加载中…</div>",
    "<div class='bar'><h2>登录槽位</h2></div><div id='slots' class='tbl-wrap'>加载中…</div>",
    "<div class='bar'><h2>桥接连接</h2></div><div id='bridges' class='tbl-wrap'>加载中…</div>",
    "<div class='bar'><h2>运维审计（最近 50 条）</h2></div><pre id='audit'>加载中…</pre></div>",
    "<div class='ver'>build " + ADMIN_BUILD_TAG + "</div>",
    "<script>",
    "var $=function(id){return document.getElementById(id)};",
    // 主题按钮：手动切换后写 localStorage 记住；没手动选过时继续跟随系统变化
    "(function(){var b=$('themeBtn'),r=document.documentElement;",
    "function sync(){var d=r.getAttribute('data-theme')==='dark';b.textContent=d?'☀':'☾';b.title=d?'切换到白天':'切换到黑夜'}",
    "b.onclick=function(){var n=r.getAttribute('data-theme')==='dark'?'light':'dark';r.setAttribute('data-theme',n);try{localStorage.setItem('lxai_admin_theme',n)}catch(e){}sync()};",
    "try{matchMedia('(prefers-color-scheme: light)').addEventListener('change',function(e){var s=null;try{s=localStorage.getItem('lxai_admin_theme')}catch(x){}if(s)return;r.setAttribute('data-theme',e.matches?'light':'dark');sync()})}catch(e){}",
    "sync()})();",
    "function fmtDur(s){var d=Math.floor(s/86400),h=Math.floor(s%86400/3600),m=Math.floor(s%3600/60);",
    "return (d?d+' 天 ':'')+(h?h+' 小时 ':'')+m+' 分'}",
    "function row(k,v,cls){return '<div class=\"row\"><span>'+k+'</span><span class=\"'+(cls||'')+'\">'+v+'</span></div>'}",
    "function card(title,body){return '<div class=\"card\"><h2>'+title+'</h2>'+body+'</div>'}",
    "function show(id){$(id).classList.remove('hidden')}function hide(id){$(id).classList.add('hidden')}",
    "function render(st){",
    "  $('meta').textContent='版本 '+st.relay.bootId+' · 已运行 '+fmtDur(st.relay.uptimeSec)+' · 访问 '+st.relay.access+' ('+st.relay.clientIp+') · 生成于 '+new Date(st.now).toLocaleString();",
    "  var h='';",
    "  h+=card('中继',row('状态',(st.relay.alive?'<span class=\"dot\" style=\"background:var(--ok)\"></span>在线':'<span class=\"dot\" style=\"background:var(--err)\"></span>异常'))",
    "    +row('监听',st.relay.listen)+row('Node',st.relay.node)+row('内存',st.relay.rssMb+' MB')+row('PID',st.relay.pid));",
    "  var b=st.bridge;",
    "  h+=card('桥接',b.online.length",
    "    ? b.online.map(function(x){return row((x.clientName?x.clientName+' ':'')+x.token,x.sessions+' 会话 / '+x.models+' 模型'+(x.connectedAt?' · 已连 '+fmtDur(Math.floor((Date.now()-x.connectedAt)/1000)):''),'ok')}).join('')",
    "    : row('状态','<span class=\"warn\">没有桥接在线</span>'));",
    "  h+=card('推送通道',row('连接总数',st.push.total)+row('手机端',st.push.mobile)+row('电脑端',st.push.desktop)+row('个体会话',st.push.sessions));",
    "  h+=card('账号与槽位',row('注册用户',st.account.users)+row('同步过设置',st.account.settingsUsers)+row('在线槽位',st.account.slots)+row('今日消息',st.account.messagesToday));",
    "  h+=card('数据',row('消息总数',st.data.messages)+row('会话数',st.data.sessions)+row('磁盘占用',st.data.dirSizeMb+' MB'));",
    "  $('cards').innerHTML=h;",
    "}",
    "function loadStatus(){",
    "  fetch('/api/admin/status',{credentials:'same-origin'}).then(function(r){",
    "    if(r.status===401){hide('panel');show('login');throw new Error('unauth')}",
    "    if(!r.ok)throw new Error('HTTP '+r.status);",
    "    return r.json()",
    "  }).then(render).catch(function(e){if(e.message!=='unauth')$('meta').textContent='状态获取失败：'+e.message})",
    "}",
    "function loadLogs(){",
    "  fetch('/api/admin/logs?lines=120',{credentials:'same-origin'}).then(function(r){",
    "    if(!r.ok)throw new Error('HTTP '+r.status);return r.json()",
    "  }).then(function(d){$('logs').textContent=d.text||'(空)';$('logTag').textContent=d.returned+' 行 / 文件 '+d.fileSizeMb+' MB'",
    "  }).catch(function(e){$('logs').textContent='日志读取失败：'+e.message})",
    "}",
    // 二期：所有插入 innerHTML 的值都过 esc，用户名等来自库里的字符串不可信
    "function esc(s){return String(s==null?'':s).replace(/[&<>\"']/g,function(c){return '&#'+c.charCodeAt(0)+';'})}",
    "function ft(t){return t?new Date(t).toLocaleString():'-'}",
    "function tbl(head,rows){return rows.length?'<table><tr>'+head.map(function(x){return '<th>'+x+'</th>'}).join('')+'</tr>'+rows.join('')+'</table>':'<div class=\"sub\">（无）</div>'}",
    "function renderUsers(d){",
    "  $('users').innerHTML=tbl(['账号','注册时间','消息','会话','最后活跃'],d.users.map(function(u){return '<tr><td>'+esc(u.username)+(u.inUsersTable?'':' <span class=\"warn\">(账号表无此人)</span>')+'</td><td>'+esc(ft(u.createdAt))+'</td><td>'+u.messages+'</td><td>'+u.sessions+'</td><td>'+esc(ft(u.lastActiveAt))+'</td></tr>'}));",
    "  $('slots').innerHTML=tbl(['账号','设备','会话','登录于','最后活跃','状态',''],d.slots.map(function(s){return '<tr><td>'+esc(s.username)+'</td><td>'+(s.deviceType==='mobile'?'手机':'电脑')+'</td><td>'+esc(s.session)+'</td><td>'+esc(ft(s.loginTime))+'</td><td>'+esc(ft(s.lastActive))+'</td><td>'+(s.stale?'<span class=\"warn\">过期</span>':'<span class=\"ok\">活跃</span>')+(s.pushConnected?' · 推送在线':'')+'</td><td><button class=\"danger\" data-act=\"slot\" data-u=\"'+esc(s.username)+'\" data-d=\"'+s.deviceType+'\" data-v=\"'+s.version+'\">踢下线</button></td></tr>'}));",
    "  $('bridges').innerHTML=tbl(['Token','归属','模式','客户端','连接于','最后心跳',''],d.bridges.map(function(b){return '<tr><td>'+esc(b.token)+'</td><td>'+esc(b.owner||'-')+'</td><td>'+esc(b.mode)+'</td><td>'+esc(b.clientName)+'</td><td>'+esc(ft(b.connectedAt))+'</td><td>'+esc(ft(b.lastPing))+'</td><td>'+(b.canDisconnect?'<button class=\"danger\" data-act=\"bridge\" data-t=\"'+esc(b.token)+'\" data-c=\"'+b.connectedAt+'\">断开</button>':'<span class=\"sub\">不可断</span>')+'</td></tr>'}));",
    "}",
    "function loadUsers(){fetch('/api/admin/users',{credentials:'same-origin'}).then(function(r){if(!r.ok)throw new Error('HTTP '+r.status);return r.json()}).then(renderUsers).catch(function(e){$('users').textContent='读取失败：'+e.message})}",
    "function loadAudit(){fetch('/api/admin/audit?limit=50',{credentials:'same-origin'}).then(function(r){if(!r.ok)throw new Error('HTTP '+r.status);return r.json()}).then(function(d){$('audit').textContent=d.entries.length?d.entries.map(function(x){return x.at+'  '+x.actor+'@'+x.ip+'  '+x.action+'  '+x.target+'  '+x.result+(x.detail?'  '+JSON.stringify(x.detail):'')}).join('\\n'):'(暂无)'}).catch(function(e){$('audit').textContent='读取失败：'+e.message})}",
    "function post(u,b){fetch(u,{method:'POST',credentials:'same-origin',headers:{'Content-Type':'application/json'},body:JSON.stringify(b)}).then(function(r){return r.json()}).then(function(j){alert(j.message||j.error||'完成');loadUsers();loadAudit()}).catch(function(e){alert('网络错误：'+e.message)})}",
    // 前端 prompt 只是 UX；真正的二次确认在服务端比对 confirm（见 /api/admin/slots/release）
    "function act(e){var b=e.target.closest('button[data-act]');if(!b)return;var t,c;",
    "  if(b.dataset.act==='slot'){t=b.dataset.u+'/'+b.dataset.d;c=prompt('将释放登录槽位 '+t+'，该设备会被强制下线。\\n请输入 '+t+' 确认：');if(c===null)return;post('/api/admin/slots/release',{username:b.dataset.u,deviceType:b.dataset.d,version:Number(b.dataset.v),confirm:c})}",
    "  else if(b.dataset.act==='bridge'){t=b.dataset.t;c=prompt('将断开桥接 '+t+'（进行中的任务会失败，桥接可能自动重连）。\\n请输入 '+t+' 确认：');if(c===null)return;post('/api/admin/bridges/disconnect',{token:t,connectedAt:Number(b.dataset.c),confirm:c})}}",
    "$('slots').onclick=act;$('bridges').onclick=act;",
    // 二期：进入面板时一并加载用户 / 审计（原来只加载状态与日志）
    "function enter(){hide('login');show('panel');loadStatus();loadLogs();loadUsers();loadAudit()}",
    "$('loginBtn').onclick=function(){",
    "  var p=$('pwd').value;if(!p){$('loginErr').textContent='请输入口令';return}",
    "  $('loginBtn').disabled=true;$('loginErr').textContent='';",
    "  fetch('/api/admin/login',{method:'POST',credentials:'same-origin',",
    "    headers:{'Content-Type':'application/json'},body:JSON.stringify({password:p,totp:$('totp').value})})",
    "  .then(function(r){return r.json().then(function(j){return {s:r.status,j:j}})})",
    "  .then(function(x){$('loginBtn').disabled=false;",
    "    if(x.s===200){$('pwd').value='';enter()}",
    "    else $('loginErr').textContent=x.j.error||'登录失败'})",
    "  .catch(function(e){$('loginBtn').disabled=false;$('loginErr').textContent='网络错误：'+e.message})",
    "};",
    "$('pwd').onkeydown=function(e){if(e.key==='Enter')$('loginBtn').click()};",
    "$('totp').onkeydown=function(e){if(e.key==='Enter')$('loginBtn').click()};",
    "$('refresh').onclick=function(){loadStatus();loadLogs();loadUsers();loadAudit()};",
    "$('logout').onclick=function(){",
    // 失败也回登录页并清空输入框：服务端会话照样会在 30 分钟后自然过期
    "  var back=function(){$('pwd').value='';$('totp').value='';hide('panel');show('login')};",
    "  fetch('/api/admin/logout',{method:'POST',credentials:'same-origin'}).then(back,back)",
    "};",
    // 2026-12-09 去掉了「页面加载时探测 /api/admin/status，有 cookie 就静默进面板」的自动登录：
    // 用户要求不保存登录态，每次打开都先显示登录表单，提交口令（+TOTP）后才进。
    // 别再加回来。",
    "</script></body></html>",
  ].join("\n");

  /**
   * 访问门中间件（设计文档 §3.2，一期）：统一挂在 /admin 与 /api/admin/* 上，先于会话校验。
   *   · 本机（无代理头 + 回环）→ 放行到口令登录；
   *   · 远程 + ADMIN_REMOTE!=1 → 404（不暴露面板存在）；
   *   · 远程 + ADMIN_REMOTE=1 但没有可用 TOTP → 503（不静默放行）。
   * ⚠️ 必须挂在路由之前、且仍在 `app.get("*")` 兜底之前（见本段顶部取舍 ②）。
   */
  const adminGate = (req: any, res: any, next: any) => {
    if (adminIsLocal(req)) return next();
    if (!ADMIN_REMOTE) return res.status(404).type("text").send("Not Found");
    if (!adminTotpKey) {
      return res.status(503).json({
        error: "已开启远程访问（ADMIN_REMOTE=1），但未配置可用的 ADMIN_TOTP_SECRET，远程访问已拒绝",
        code: "ADMIN_TOTP_NOT_CONFIGURED",
      });
    }
    return next();
  };
  // 2026-12-09：/admin 与 /api/admin/* 一律 no-store —— 面板 HTML 和接口数据都不许被浏览器 / Cloudflare 缓存，
  // 否则改完界面用户看到的还是旧版（面板左下角的版本标记就是拿来核对这一点的）。
  // 挂在访问门之前，所以 404 / 503 也带这个头。
  app.use(["/admin", "/api/admin"], (_req: any, res: any, next: any) => {
    res.setHeader("Cache-Control", "no-store");
    next();
  });
  app.use(["/admin", "/api/admin"], adminGate);

  app.get("/admin", (_req, res) => {
    res.type("html").send(ADMIN_PANEL_HTML);
  });

  app.post("/api/admin/login", (req, res) => {
    const configured = (process.env.ADMIN_PASSWORD || "").trim();
    if (!configured) {
      return res.status(503).json({
        error: "服务端未配置 ADMIN_PASSWORD（在 .env 里加一行 ADMIN_PASSWORD=你的口令，然后重启中继）",
        code: "ADMIN_PASSWORD_NOT_CONFIGURED",
      });
    }
    const local = adminIsLocal(req);
    // 同源校验（设计 §2.2 第 4 条）：SameSite=Strict 已挡大部分 CSRF，这里补一行。
    // 没带 Origin 的（curl 等）放行，带了就必须与 Host 同源。
    const origin = String(req.headers?.origin || "");
    if (origin) {
      let ok = false;
      try { ok = new URL(origin).host === String(req.headers?.host || ""); } catch { ok = false; }
      if (!ok) return res.status(403).json({ error: "来源不允许" });
    }
    const ip = adminClientIp(req);
    const now = Date.now();
    // 全局锁只作用于远程请求：本机 SSH 转发这条路永远可用，不会被爆破者连带锁死
    if (!local && adminGlobalFails.lockedUntil > now) {
      const mins = Math.ceil((adminGlobalFails.lockedUntil - now) / 60000);
      return res.status(429).json({ error: `远程登录失败次数过多，已整体锁定，请 ${mins} 分钟后重试` });
    }
    const rec = adminLoginFails.get(ip);
    if (rec && rec.lockedUntil > now) {
      const mins = Math.ceil((rec.lockedUntil - now) / 60000);
      return res.status(429).json({ error: `密码错误次数过多，请 ${mins} 分钟后重试` });
    }
    const given = String(req.body?.password ?? "");
    // 远程必须口令 + TOTP 同时正确；两者都算完再判，避免用响应差异区分哪个错
    const pwdOk = safeEqual(given, configured);
    const totpOk = local ? true : verifyAdminTotp(String(req.body?.totp ?? "").trim());
    if (!pwdOk || !totpOk) {
      const cur = adminLoginFails.get(ip) || { count: 0, lockedUntil: 0 };
      cur.count += 1;
      // 5 次失败锁 15 分钟。按 IP 计数落内存即可：重启中继清零的代价远小于
      // 把"管理口令被暴力尝试"无限放行的代价。
      if (cur.count >= 5) cur.lockedUntil = now + 15 * 60 * 1000;
      if (adminLoginFails.has(ip) || adminLoginFails.size < ADMIN_FAIL_MAP_MAX) adminLoginFails.set(ip, cur);
      if (!local) {
        if (now - adminGlobalFails.windowStart > ADMIN_FAIL_WINDOW_MS) {
          adminGlobalFails.windowStart = now;
          adminGlobalFails.count = 0;
        }
        adminGlobalFails.count += 1;
        if (adminGlobalFails.count >= ADMIN_GLOBAL_FAIL_LIMIT) {
          adminGlobalFails.lockedUntil = now + ADMIN_FAIL_WINDOW_MS;
          console.warn(`\x1b[31m[Security] 运维面板远程登录全局锁定 15 分钟（窗口内失败 ${adminGlobalFails.count} 次）\x1b[0m`);
        }
      }
      console.warn(`\x1b[33m[Admin] 登录失败 ip=${ip} local=${local}（累计 ${cur.count} 次）\x1b[0m`);
      return res.status(401).json({ error: local ? "口令不正确" : "口令或动态验证码不正确" });
    }
    adminLoginFails.delete(ip);
    const token = randomBytes(32).toString("hex");
    adminSessions.set(token, { expiresAt: Date.now() + ADMIN_SESSION_TTL_MS });
    // Secure：生产走 https（Cloudflare）；开发是 http，带 Secure 浏览器会直接丢弃 cookie。
    const secure = process.env.NODE_ENV === "production" ? "; Secure" : "";
    // 2026-12-09：刻意不写 Max-Age / Expires → session cookie，关浏览器即失效（不保存登录态）。
    // 服务端过期仍由 adminSessions 的 expiresAt 控制。
    res.setHeader(
      "Set-Cookie",
      `${ADMIN_COOKIE}=${token}; HttpOnly; Path=/; SameSite=Strict${secure}`
    );
    console.log(`\x1b[32m[Admin] 运维面板登录成功 ip=${ip}\x1b[0m`);
    res.json({ success: true });
  });

  app.post("/api/admin/logout", (req, res) => {
    const token = readCookie(req, ADMIN_COOKIE);
    if (token) adminSessions.delete(token);
    res.setHeader("Set-Cookie", `${ADMIN_COOKIE}=; HttpOnly; Path=/; SameSite=Strict; Max-Age=0`);
    res.json({ success: true });
  });

  /**
   * 数据目录大小：递归（原来只算顶层文件，漏了 messages_media/ 等最占盘的子目录），
   * 异步 readdir 不阻塞事件循环，60 秒缓存。不跟随符号链接（Dirent.isDirectory 对链接为 false）。
   */
  let adminDirSizeCache = { at: 0, mb: 0 };
  const adminDirSizeMb = async (dir: string): Promise<number> => {
    if (Date.now() - adminDirSizeCache.at < 60_000) return adminDirSizeCache.mb;
    let total = 0;
    const walk = async (d: string): Promise<void> => {
      let ents: fsSync.Dirent[] = [];
      try { ents = await fs.readdir(d, { withFileTypes: true }); } catch { return; }
      for (const e of ents) {
        const p = path.join(d, e.name);
        if (e.isDirectory()) await walk(p);
        else if (e.isFile()) { try { total += (await fs.stat(p)).size; } catch {} }
      }
    };
    await walk(dir);
    adminDirSizeCache = { at: Date.now(), mb: Math.round((total / 1024 / 1024) * 10) / 10 };
    return adminDirSizeCache.mb;
  };

  app.get("/api/admin/status", async (req, res) => {
    if (!requireAdmin(req, res)) return;
    try {
      const settingsAll = await loadSettingsFile().catch(() => ({}) as any);
      const sessionsRaw = await readStore(ACTIVE_SESSIONS_FILE, {}).catch(() => ({}) as any);
      const msgs = await loadMessages().catch(() => ({}) as any);


      // 桥接：只报**脱敏后**的 token（与 ⑭ 的 maskToken 同一规矩）
      const bridgeOnline: any[] = [];
      for (const [tk, ag] of connectedAgents.entries()) {
        bridgeOnline.push({
          token: maskToken(tk),
          sessions: Array.isArray((ag as any).sessions) ? (ag as any).sessions.length : 0,
          models: Array.isArray((ag as any).models) ? (ag as any).models.length : 0,
          clientName: (ag as any).clientName || "",
          connectedAt: (ag as any).connectedAt || 0,
        });
      }

      // 推送通道：按设备类型统计
      let mobile = 0, desktop = 0;
      for (const c of appSockets.values()) {
        if (c.deviceType === "mobile") mobile += 1; else desktop += 1;
      }

      const slots = Object.keys(sessionsRaw || {}).length;
      // 2026-12-09 一期修正：loadMessages() 返回的是 {userId: Message[]}（lxai.db，按 userId 分组的对象），
      // 原来按「可能是数组」分支，结果 msgCount / sessCount 都等于「有消息的用户数」
      // （生产只读实测：显示 1，messages 表实际 352 条）。这里展平后再数。
      const allMsgs: any[] = Array.isArray(msgs)
        ? msgs
        : Object.values(msgs || {}).flatMap((arr: any) => (Array.isArray(arr) ? arr : []));
      const msgCount = allMsgs.length;
      // 会话数：lxai.db 的 sessions 表（loadSessions，按 userId 分组的对象）里的会话条数。
      // 不依赖任何索引文件（原来想读 MESSAGES_INDEX_FILE，那份文件根本不存在，编译直接报错）。
      // 原来在 messages_v2.json 里按 sessionId 去重；现在以会话表为准，消息里出现过的 sessionId 去重数一并返回备查。
      const sessAll = await loadSessions().catch(() => ({}) as Record<string, any[]>);
      const sessCount = Object.values(sessAll || {}).reduce((n, arr) => n + (Array.isArray(arr) ? arr.length : 0), 0);
      const sessInMessages = new Set(allMsgs.map((m: any) => m?.sessionId).filter(Boolean)).size;
      const dataDirSize = await adminDirSizeMb(DATA_DIR);

      // 今日消息：createdAt 存的是 UTC ISO（以 Z 结尾）。原来按 UTC 日期切"今天"，
      // 在东八区 0~8 点会把前一天算进来；现在按**服务器本地日期**判定。
      const todayLocal = new Date().toDateString();
      let messagesToday = 0;
      for (const m of allMsgs) {
        const t = Date.parse(String(m?.createdAt || m?.timestamp || ""));
        if (Number.isFinite(t) && new Date(t).toDateString() === todayLocal) messagesToday += 1;
      }
      // 注册用户：以账号表 users（kv 表，数组）为准。原来数的是 settings 的键 = 「同步过设置的人」。
      const usersArr = await readStore(USERS_FILE, [] as any[]).catch(() => [] as any[]);
      const userCount = Array.isArray(usersArr) ? usersArr.length : Object.keys(usersArr || {}).length;
      const settingsUsers = Object.keys(settingsAll || {}).length;
      // 个体会话：按 clientSessionId 去重（原来 UI 读 push.sessions，接口没返回 → 显示 undefined）
      const pushSessions = new Set(Array.from(appSockets.values()).map((c) => c.clientSessionId).filter(Boolean)).size;
      // 真实监听地址（原来写死 `${PORT} (127.0.0.1)`）
      const addr: any = httpServer.address();
      const listenStr = addr && typeof addr === "object" ? `${addr.address}:${addr.port}` : String(addr || PORT);

      res.json({
        now: Date.now(),
        relay: {
          alive: true,
          bootId: SERVER_BOOT_ID,
          uptimeSec: Math.floor(process.uptime()),
          node: process.version,
          pid: process.pid,
          rssMb: Math.round(process.memoryUsage().rss / 1024 / 1024),
          listen: listenStr,
          access: adminIsLocal(req) ? "本机" : "远程 + TOTP",
          clientIp: adminClientIp(req),
        },
        bridge: { online: bridgeOnline, count: bridgeOnline.length },
        push: { total: appSockets.size, mobile, desktop, sessions: pushSessions },
        account: { users: userCount, settingsUsers, slots, messagesToday },
        data: { messages: msgCount, sessions: sessCount, sessionsInMessages: sessInMessages, dirSizeMb: dataDirSize },
      });
    } catch (err: any) {
      console.error("[Admin] 状态读取失败:", err?.message ?? err);
      res.status(500).json({ error: "状态读取失败：" + String(err?.message ?? err) });
    }
  });

  app.get("/api/admin/logs", async (req, res) => {
    if (!requireAdmin(req, res)) return;
    try {
      const want = Math.min(Math.max(Number(req.query.lines) || 120, 10), 2000);
      const logPath = path.join(process.cwd(), "server-run.log");
      if (!fsSync.existsSync(logPath)) {
        return res.json({ text: "(日志文件还不存在)", returned: 0, fileLines: 0 });
      }
      // 2026-12-09 一期：改为从文件尾部按块倒读（原来 readFileSync 整读，大日志会阻塞事件循环）。
      // 读到 want+1 个换行或读满 8 MB 上限即停；因此不再统计全文件行数，改报文件大小。
      const fh = await fs.open(logPath, "r");
      let fileSize = 0;
      let tail: string[] = [];
      try {
        fileSize = (await fh.stat()).size;
        const CHUNK = 64 * 1024, MAX_BYTES = 8 * 1024 * 1024;
        const chunks: Buffer[] = [];
        let pos = fileSize, readBytes = 0, newlines = 0;
        while (pos > 0 && newlines <= want && readBytes < MAX_BYTES) {
          const len = Math.min(CHUNK, pos);
          pos -= len;
          const buf = Buffer.alloc(len);
          await fh.read(buf, 0, len, pos);
          chunks.unshift(buf);
          readBytes += len;
          for (let i = 0; i < len; i++) if (buf[i] === 0x0a) newlines++;
        }
        // 按字节拼好再整体解码，避免多字节 UTF-8 字符被块边界切开
        let lines = Buffer.concat(chunks).toString("utf-8").split(/\r?\n/);
        if (pos > 0) lines = lines.slice(1); // 首行可能是半行，丢掉
        if (lines.length && lines[lines.length - 1] === "") lines.pop();
        tail = lines.slice(Math.max(0, lines.length - want));
      } finally {
        await fh.close();
      }
      // 再脱一次敏：日志里理论上已经没有完整 token（见 #42 ⑭），
      // 但归档/轮转文件是历史遗留，这里作为最后一道保险。
      const text = tail.join("\n").replace(/lx-[A-Za-z0-9_-]{35,}/g, (s) => `${s.slice(0, 7)}…${s.slice(-4)}`);
      res.json({ text, returned: tail.length, fileSizeMb: Math.round((fileSize / 1024 / 1024) * 10) / 10 });
    } catch (err: any) {
      res.status(500).json({ error: "日志读取失败：" + String(err?.message ?? err) });
    }
  });

  // --------------------------------------------------------------------------
  // 二期 ②：只读查询（用户 / 槽位 / 桥接 / 审计）
  //
  // 全部只读 kv 表与内存 Map，不写任何东西。
  // ⚠️ clientSessionId 本身就是登录凭证（verifyUserIdentity 只比它），所以面板上只给脱敏值；
  //    危险操作用槽位的 version 做 CAS，而不是让前端回传完整 id。
  // --------------------------------------------------------------------------
  app.get("/api/admin/users", async (req, res) => {
    if (!requireAdmin(req, res)) return;
    try {
      const usersArr = await readStore<any[]>(USERS_FILE, []).catch(() => [] as any[]);
      const slotsAll = await readStore<Record<string, any>>(ACTIVE_SESSIONS_FILE, {}).catch(() => ({}) as Record<string, any>);
      const msgs: any = await loadMessages().catch(() => ({}) as any);
      const sessAll: any = await loadSessions().catch(() => ({}) as any);

      const names: string[] = [];
      const seen = new Set<string>();
      const inUsers = new Set<string>();
      for (const u of Array.isArray(usersArr) ? usersArr : []) {
        const n = String(u?.username || "");
        if (n && !seen.has(n)) { seen.add(n); names.push(n); inUsers.add(n); }
      }
      // 槽位里有、账号表里没有的（脏数据 / 注销残留）也列出来，标红，方便排查
      for (const n of Object.keys(slotsAll || {})) if (!seen.has(n)) { seen.add(n); names.push(n); }

      const users = names.map((name) => {
        const u = (usersArr || []).find((x: any) => x?.username === name) || {};
        const list: any[] = Array.isArray(msgs?.[name]) ? msgs[name] : [];
        let lastMsgAt = 0;
        for (const m of list) {
          const t = Date.parse(String(m?.createdAt || m?.timestamp || ""));
          if (Number.isFinite(t) && t > lastMsgAt) lastMsgAt = t;
        }
        const slots = slotsAll?.[name] || {};
        let lastSlotAt = 0;
        for (const d of ["mobile", "desktop"]) {
          const t = Number(slots?.[d]?.lastActive || slots?.[d]?.loginTime || 0);
          if (t > lastSlotAt) lastSlotAt = t;
        }
        return {
          username: name,
          inUsersTable: inUsers.has(name),
          createdAt: u.createdAt || (u.id && /^\d{13}$/.test(String(u.id)) ? new Date(Number(u.id)).toISOString() : null),
          messages: list.length,
          sessions: Array.isArray(sessAll?.[name]) ? sessAll[name].length : 0,
          lastMessageAt: lastMsgAt || null,
          // 最后活跃 = 最后一条消息 与 槽位 lastActive 取较新者
          lastActiveAt: Math.max(lastMsgAt, lastSlotAt) || null,
        };
      });

      const slots: any[] = [];
      for (const [name, s] of Object.entries(slotsAll || {})) {
        for (const d of ["mobile", "desktop"] as const) {
          const slot = (s as any)?.[d];
          if (!slot) continue;
          const sid = String(slot.clientSessionId || "");
          slots.push({
            username: name,
            deviceType: d,
            session: maskToken(sid),
            loginTime: Number(slot.loginTime || 0) || null,
            lastActive: Number(slot.lastActive || 0) || null,
            version: Number(slot.version ?? 0),
            stale: isSlotStale(slot),
            pushConnected: !!(sid && appSockets.get(sid)?.ws.readyState === WSWebSocket.OPEN),
          });
        }
      }

      const bridges: any[] = [];
      for (const [tk, ag] of connectedAgents.entries()) {
        bridges.push({
          token: maskToken(tk),
          owner: ag.ownerUserId || "",
          mode: ag.mode,
          clientName: ag.clientName || "",
          connectedAt: ag.connectedAt || 0,
          lastPing: ag.lastPing || 0,
          // 只有 ws 模式服务端才真正持有连接、能断；长轮询没有可断的东西
          canDisconnect: ag.mode === "ws" && !!ag.ws,
        });
      }

      res.json({ now: Date.now(), users, slots, bridges });
    } catch (err: any) {
      console.error("[Admin] 用户读取失败:", err?.message ?? err);
      res.status(500).json({ error: "用户读取失败：" + String(err?.message ?? err) });
    }
  });

  app.get("/api/admin/audit", async (req, res) => {
    if (!requireAdmin(req, res)) return;
    const limit = Math.min(Math.max(Number(req.query.limit) || 50, 1), 500);
    res.json({ entries: await readAdminAudit(limit) });
  });

  // --------------------------------------------------------------------------
  // 二期 ③：危险操作（只有两个：释放槽位、断开桥接）
  //
  // 共同规矩：
  //   · 走 requireAdmin（会话来自一期登录，远程登录已强制 TOTP）+ 同源校验；
  //   · **二次确认在服务端校验**：body.confirm 必须逐字等于目标标识，前端弹窗只是 UX；
  //   · 先写「attempt」审计，写不进去就 503 不执行（fail-closed），执行后再写 ok/fail；
  //   · 用 CAS（槽位 version / 桥接 connectedAt）防「看到的是旧状态却踢了新设备」。
  // ⚠️ 明确不做：删用户（走 /api/account/delete）、改密码/邮箱/资料。
  // --------------------------------------------------------------------------
  const adminSameOrigin = (req: any): boolean => {
    const origin = String(req.headers?.origin || "");
    if (!origin) return true; // 与登录接口同口径：curl 等不带 Origin 的放行（仍需会话 cookie）
    try { return new URL(origin).host === String(req.headers?.host || ""); } catch { return false; }
  };

  app.post("/api/admin/slots/release", async (req, res) => {
    if (!requireAdmin(req, res)) return;
    if (!adminSameOrigin(req)) return res.status(403).json({ error: "来源不允许" });
    const username = String(req.body?.username || "").trim();
    const dt = String(req.body?.deviceType || "");
    const deviceType = dt === "mobile" || dt === "desktop" ? dt : "";
    const version = Number(req.body?.version);
    const confirm = String(req.body?.confirm ?? "");
    const target = `${username}/${deviceType}`;
    if (!username || !deviceType || !Number.isFinite(version)) {
      await adminAudit(req, "slot.release", target, "denied", { reason: "参数不完整" }).catch(() => {});
      return res.status(400).json({ error: "参数不完整：需要 username / deviceType / version" });
    }
    if (confirm !== target) {
      await adminAudit(req, "slot.release", target, "denied", { reason: "二次确认不匹配" }).catch(() => {});
      return res.status(400).json({ error: `二次确认不匹配：请输入 ${target}`, code: "CONFIRM_MISMATCH" });
    }
    try {
      await adminAudit(req, "slot.release", target, "attempt", { version });
    } catch {
      return res.status(503).json({ error: "审计记录写入失败，操作未执行", code: "AUDIT_UNAVAILABLE" });
    }

    let outcome: { ok: boolean; reason?: string; current?: number } = { ok: false, reason: "未执行" };
    let kickedId = "";
    try {
      // 与注销流程 2d 同一把锁、同一种写法；锁内重读，避免覆盖期间发生的登录
      await withFileLock(ACTIVE_SESSIONS_FILE, async () => {
        const all = await readStore<Record<string, any>>(ACTIVE_SESSIONS_FILE, {});
        const slot = all?.[username]?.[deviceType];
        if (!slot) { outcome = { ok: false, reason: "槽位不存在（可能已下线）" }; return; }
        const cur = Number(slot.version ?? 0);
        if (cur !== version) { outcome = { ok: false, reason: "槽位已变化（期间有新登录），请刷新后重试", current: cur }; return; }
        kickedId = String(slot.clientSessionId || "");
        delete all[username][deviceType];
        if (Object.keys(all[username]).length === 0) delete all[username];
        await writeStore(ACTIVE_SESSIONS_FILE, all);
        outcome = { ok: true };
      });
    } catch (err: any) {
      outcome = { ok: false, reason: "写槽位失败：" + String(err?.message ?? err) };
    }

    if (outcome.ok && kickedId) {
      // 通知被释放的那一台：载荷形状与顶号一致，canTakeover:false → 客户端走「回登录页」，
      // 不会静默重登把槽位写回来。只发给 session_<id>，不广播到该用户其他设备。
      try {
        io.to(`session_${kickedId}`).emit("force_logout", {
          reason: "该设备已被管理员下线，请重新登录。",
          deviceType,
          kickedSessionId: kickedId,
          canTakeover: false,
        });
      } catch {}
      const c = appSockets.get(kickedId);
      if (c) { try { c.ws.close(4002, "admin-release"); } catch {} }
    }
    await adminAudit(req, "slot.release", target, outcome.ok ? "ok" : "fail", {
      session: kickedId ? maskToken(kickedId) : undefined,
      reason: outcome.reason,
    }).catch(() => {});
    if (!outcome.ok) return res.status(409).json({ error: outcome.reason, current: outcome.current });
    console.log(`\x1b[33m[Admin] 已释放登录槽位 ${target}（session=${maskToken(kickedId)}）\x1b[0m`);
    res.json({ success: true, message: `已释放 ${target}` });
  });

  app.post("/api/admin/bridges/disconnect", async (req, res) => {
    if (!requireAdmin(req, res)) return;
    if (!adminSameOrigin(req)) return res.status(403).json({ error: "来源不允许" });
    const tokenMasked = String(req.body?.token || "").trim();
    const connectedAt = Number(req.body?.connectedAt);
    const confirm = String(req.body?.confirm ?? "");
    if (!tokenMasked || !Number.isFinite(connectedAt)) {
      await adminAudit(req, "bridge.disconnect", tokenMasked, "denied", { reason: "参数不完整" }).catch(() => {});
      return res.status(400).json({ error: "参数不完整：需要 token / connectedAt" });
    }
    if (confirm !== tokenMasked) {
      await adminAudit(req, "bridge.disconnect", tokenMasked, "denied", { reason: "二次确认不匹配" }).catch(() => {});
      return res.status(400).json({ error: `二次确认不匹配：请输入 ${tokenMasked}`, code: "CONFIRM_MISMATCH" });
    }
    // 按「脱敏值 + connectedAt」定位：前端拿不到完整 token；connectedAt 兼当 CAS（重连过就对不上）
    const hits = Array.from(connectedAgents.entries()).filter(
      ([tk, ag]) => maskToken(tk) === tokenMasked && Number(ag.connectedAt || 0) === connectedAt,
    );
    if (hits.length !== 1) {
      await adminAudit(req, "bridge.disconnect", tokenMasked, "fail", { reason: hits.length ? "匹配到多条" : "连接已不存在或已重连" }).catch(() => {});
      return res.status(409).json({ error: hits.length ? "匹配到多条连接，拒绝执行" : "连接已不存在或已重连，请刷新后重试" });
    }
    const [, agent] = hits[0];
    if (agent.mode !== "ws" || !agent.ws) {
      await adminAudit(req, "bridge.disconnect", tokenMasked, "fail", { reason: "长轮询模式，服务端不持有连接" }).catch(() => {});
      return res.status(409).json({ error: "该桥接是长轮询模式，服务端不持有可断开的连接" });
    }
    try {
      await adminAudit(req, "bridge.disconnect", tokenMasked, "attempt", { owner: agent.ownerUserId || "", connectedAt });
    } catch {
      return res.status(503).json({ error: "审计记录写入失败，操作未执行", code: "AUDIT_UNAVAILABLE" });
    }
    // 只 close，清理交给 agentWss 现有的 close 回调（删 connectedAgents、广播下线、让挂起任务 fail-fast），
    // 不在这里重复一套，避免和核心逻辑分叉。
    // ⚠️ 不发 token_revoked：那会让桥接脚本退出；这里只是断一次，桥接会按自身逻辑重连。
    try {
      agent.ws.close(4010, "admin-disconnect");
    } catch (err: any) {
      await adminAudit(req, "bridge.disconnect", tokenMasked, "fail", { reason: String(err?.message ?? err) }).catch(() => {});
      return res.status(500).json({ error: "断开失败：" + String(err?.message ?? err) });
    }
    await adminAudit(req, "bridge.disconnect", tokenMasked, "ok", { owner: agent.ownerUserId || "" }).catch(() => {});
    console.log(`\x1b[33m[Admin] 已断开桥接 ${tokenMasked}\x1b[0m`);
    res.json({ success: true, message: `已断开 ${tokenMasked}（桥接可能会自动重连）` });
  });

  // 天气 / 定位（#78/#66）：接口挂载在 Vite 之前，并启动后台天气刷新定时器。
  registerWeatherRoutes(app);
  startWeatherBackgroundRefresh();

  // 文件互传（#69）：接口挂载在 Vite 之前；广播走 io.to(user_<id>)，由上面的包装层镜像到 /ws/app。
  registerFileTransferRoutes(app, io);

  // Vite integration
  if (process.env.NODE_ENV !== "production") {
    const vite = await createViteServer({
      server: { middlewareMode: true },
      appType: "spa",
    });
    app.use(vite.middlewares);
  } else {
    const distPath = path.join(process.cwd(), "dist");
    app.use(express.static(distPath));
    app.get("*", (req, res) => {
      res.sendFile(path.join(distPath, "index.html"));
    });
  }

  // Ensure essential directories exist on startup
  await fs.mkdir(DATA_DIR, { recursive: true }).catch(() => {});
  await fs.mkdir(UPLOADS_DIR, { recursive: true }).catch(() => {});

  // Initialize model limits file on startup
  await ensureModelLimitsInitialized();

  // 收尾上一轮进程留下的僵尸占位（否则客户端游标会永远卡在它前面 → 永久空白气泡）
  await sweepStaleGeneratingPlaceholders();

  /**
   * ⚠️ 2026-11-17 安全加固（审计 #42 ⑱）── 只监听回环，不再对外网卡开放
   *
   * 原来 `listen(PORT, "0.0.0.0")`：**同一 WiFi 下任何设备都能直连 3000**，
   * 完全绕过 Cloudflare。这带来两个后果：
   *   ① 中继的全部接口在局域网里是裸奔的（包括所有需要鉴权的也起码能被探测）
   *   ② `cf-connecting-ip` / `x-forwarded-for` 这类头**只有经真 Cloudflare 才可信**，
   *      而直连的设备可以随便伪造 —— 按它做限流/审计的判据就失效了
   *
   * 依据（2026-11-18 用户提供的 Cloudflare 路由截图）：四个域名
   * www / lm / ha / ws 全部指向 `localhost:<port>`，即 **cloudflared 与本服务同机**。
   * 所以监听回环完全够用，公网流量照常经隧道进来。
   *
   * ⚠️ 风险与回滚：本机 `localhost` 同时解析到 `::1` 与 `127.0.0.1`（IPv6 优先）。
   * 这里只听 IPv4 回环；若 cloudflared 不做 IPv4 回退，公网会立刻不可用。
   * **判据**：改完 10 秒内 `https://www.lx00924ai.top/api/health` 必须仍返回 ok，
   * 否则把这一行改回 `"0.0.0.0"` 重新构建重启即可（一行回滚）。
   */
  httpServer.listen(PORT, "127.0.0.1", () => {
    console.log(`Server running at http://0.0.0.0:${PORT}`);
  });
}

startServer();
