# App ↔ 桥接 端到端签名协议（E2E v1）

> 状态：2026-12-29 已实现（桥接 `lxai_bridge.py` / 中继 `server.ts` / 单测 `scripts/test_e2e_bridge.py`、`scripts/test_e2e_relay.mjs`）。
> 本文是 **App 端实现的唯一契约**。桥接与中继按本文实现，App 端子代理照此实现即可互通。
> 实现文件：`lxai_bridge.py`（E2E 段）、`server.ts`（`E2E_PROTO_VERSION` 起的辅助函数 + 相关路由）、`docs/security-e2e.md`（本文）。

---

## 1. 目标、威胁模型与范围

### 1.1 目标

中继（云端服务器）被攻破后，攻击者**不能**：

1. 伪造或篡改 **App → 桥接** 的指令（驱动/修改 DSH、执行任务、审批、答复选择框、改权限/模型、改名、归档等）；
2. 伪造或篡改 **桥接 → App** 的结果/事件（任务输出、步骤、正文增量、选择框、审批、DSH 历史/队列状态/实况流、DSH 新消息推送等）；
3. 在配对时替换桥接公钥或伪造设备（pairSecret 只在本机二维码里，不经过中继）。

### 1.2 明确不做

- **不做端到端内容加密**：中继仍能看到并存储同步数据（聊天记录、设置、DSH 会话目录等），这些属于中继侧数据，不在本协议签名范围内。
- **中继自己生成的内容不签名**：普通对话（非 Agent 模式）由中继调 LLM 生成；`/api/chat/stream` 里 `chunk`/`phase`/`agent_started`/`error` 等中继派生事件没有 `bridgeMsg`。它们不属于桥接输出。
- **中继落库的数据不逐条验签**：`/api/agent/import-dsh` 同步的 DSH 会话目录（标题/工作区/归档状态）、消息表等仍由中继存储，中继被攻破仍可改这些数据。
- **桥接本地 `/v1/*`**：走 DSH 自身的 WebServer 鉴权（路由 `auth: 'required'`，校验签名 Cookie/API 凭据与 Host/Origin 信任栅栏，并在处理器内限定 owner Peer）；桥接对本地 DSH 的请求会自动附带自签的宿主会话 Cookie。与 E2E 无关。
- **本地管理**：撤销设备可用本机 CLI（`--list-e2e-devices` / `--revoke-e2e-device <id>`），不依赖中继。

### 1.3 信任边界

| 角色 | 持有 | 中继能否伪造其消息 |
| --- | --- | --- |
| App 设备（V60 / V30 / Windows 各自独立） | 设备 Ed25519 私钥、桥接公钥 `bk`、`seq` 计数 | 否（桥接用设备公钥验签） |
| 桥接 | 桥接 Ed25519 私钥、可信设备公钥表、当前 `pairSecret` | 否（App 用桥接公钥验签） |
| 中继 | 只看得到公开信息（`bkid`/`bk` 不出现在中继；设备公钥与 proof 经中继转发但中继无法伪造 proof） | — |

> 注：中继不接触 `pairSecret`；`bk`（桥接公钥）也只在二维码里，中继从来看不到。设备公钥 `devicePubKey` 是公开信息，经中继转发；它被 `proof`（HMAC pairSecret）绑定，中继无法替换成自己的公钥。

---

## 2. 密码学原语

### 2.1 Ed25519（RFC 8032）

- 私钥：32 字节种子；公钥：32 字节原始点编码；签名：64 字节 `R || S`。
- 桥接端为纯 Python 标准库实现（`ed25519_public_key` / `ed25519_sign` / `ed25519_verify`）。
- App 端使用 `cryptography` 包（`Ed25519PrivateKey` / `Ed25519PublicKey`，已由 lead 确定并处理许可）。
- Node 侧可用 `node:crypto` 验签：SPKI DER 前缀 `302a300506032b6570032100` + 32 字节公钥，`crypto.verify(null, msg, key, sig)`。

### 2.2 base64url（无 padding）

- 字母表 `A-Za-z0-9-_`，**不带 `=`**。
- 严格解码：拒绝非法字符、拒绝 `=`、拒绝非规范尾比特（解码后重新编码必须等于原串）。
- 文中记作 `b64u(x)`。

### 2.3 规范化 JSON（CJSON）

签名输入**不是**任意 JSON 文本，而是对象经 CJSON 后的 UTF-8 字节。规则：

1. 对象键按 **Unicode 码点升序**排序（`sort_keys`）；键必须是 ASCII 标识符（协议里所有键都是 ASCII，所以 JS `Array.prototype.sort` 默认的 UTF-16 顺序与码点顺序一致）。
2. 无任何空白：分隔符 `,` 与 `:`。
3. 字符串：UTF-8 原文；只转义 `"` → `\"`、`\` → `\\`、`\b` `\f` `\n` `\r` `\t` 用短转义；其余 `< 0x20` 的控制字符写成 `\u00xx`（小写十六进制）；**不转义** `/`、非 ASCII、DEL；禁止孤立代理项（lone surrogate）。
4. 数字：**只允许整数**，范围 `±(2^53-1)`；出现浮点（含 `1.0`、`NaN`、`Infinity`）直接判为非法签名对象。
5. 布尔/空：`true` / `false` / `null`。
6. 数组：保持原顺序。

与语言实现对照：

- Python：`json.dumps(obj, sort_keys=True, separators=(",", ":"), ensure_ascii=False)`（并拒绝 float）——桥接实现为 `e2e_canonical_json()`，逐字节与下述规则一致。
- Dart 需自己写递归编码器（见 §10 伪代码），不要依赖 `jsonEncode` 的键顺序。

示例：

```
输入  {"b":1,"a":[true,null,"x\n\"y\\","中文/",{"z":-3,"A":2}]}
CJSON {"a":[true,null,"x\n\"y\\","中文/",{"A":2,"z":-3}],"b":1}
```

### 2.4 密钥 id（bkid）

```
bkid = hex_lower( SHA-256( 公钥原始 32 字节 ) )[0:16]      // 16 个十六进制字符
```

App 扫到二维码后**必须**校验 `bkid == 16hex(sha256(b64u_decode(bk))[0:16])`，不匹配直接拒绝。

### 2.5 域分离（domain separation）

每次签名的输入 = `domain + "\n" + CJSON(signed_object)` 的 UTF-8 字节：

| 用途 | domain |
| --- | --- |
| App → 桥接 指令 | `lxai-e2e/cmd/v1` |
| 桥接 → App 结果/事件 | `lxai-e2e/res/v1` |
| 配对 proof（HMAC，不是 Ed25519） | 见 §5.2（不加 domain 前缀） |

---

## 3. 密钥、存储与状态

### 3.1 桥接本机（`~/.lxai_bridge/`，可用环境变量 `LXAI_BRIDGE_HOME` 覆盖）

**`bridge_key.json`**（首次运行生成，chmod 600，绝不发给中继）：

```json
{
  "v": 1,
  "alg": "ed25519",
  "bkid": "56475aa75463474c",
  "publicKey": "<b64u 32B>",
  "privateKey": "<b64u 32B seed>",
  "createdAt": "2026-12-29T01:00:00Z",
  "resSeqHigh": 1000000
}
```

- `resSeqHigh`：结果 `seq` 的高水位（每次启动预留 `+1,000,000` 的块并立刻落盘；运行中每 256 条刷新一次），保证跨重启结果 `seq` **严格递增**。
- 桥接密钥跨重启持久，已配对设备无需重新配对（除非撤销/换密钥/删除 `bridge_key.json`）。

**`devices.json`**（可信设备表 + 撤销墓碑）：

```json
{
  "v": 1,
  "bkid": "56475aa75463474c",
  "devices": [
    {
      "deviceId": "dev_testdevice0001",
      "deviceName": "V60",
      "publicKey": "<b64u 32B Ed25519 公钥>",
      "addedAt": "2026-12-29T01:05:00Z",
      "lastSeq": 42,
      "seenSeqs": [40, 41],
      "lastSeenAt": "2026-12-29T01:10:00Z"
    }
  ],
  "revoked": {
    "dev_olddevice0002": { "revokedAt": "2026-12-29T01:20:00Z", "pairGen": "a1b2c3d4e5f60718" }
  }
}
```

- 最多 32 台设备（`E2E_MAX_DEVICES`）。
- 同一 `deviceId` 重新配对且公钥变化：以新扫码为准，替换公钥并重置 `lastSeq=0`。
- 撤销：设备从 `devices` 移除并写入 `revoked` 墓碑（记当前 `pairGen`）。同一 `pairGen` 内拒绝该 `deviceId` 重配（`E2E_DEVICE_REVOKED`）；桥接重启/重新生成 `pairSecret`（新 `pairGen`）后可用新二维码重新配对。
- 本机管理命令：
  - `python lxai_bridge.py --list-e2e-devices`：打印 `bkid`、`bk` 与设备表；
  - `python lxai_bridge.py --revoke-e2e-device <deviceId>`：撤销单台设备（持久化）。

### 3.2 App 设备端（每台设备独立，App 自己持久化）

- `deviceId`：随机生成、持久化，格式 `^[A-Za-z0-9_.:-]{8,64}$`（推荐 `dev_` + 16 位十六进制）。
- `deviceName`：1–64 字符显示名（如 `V60` / `V30` / `Windows`）。
- 设备 Ed25519 密钥对（seed 32B + pub 32B）；**私钥只在本机**。
- 已配对桥接信息：`{ bkid, bk, pairedAt }`（配对 approved 后才写入可信）。
- `seq`：每设备持久化、单调递增的指令序号（**持久化**；建议每个发送动作前先递增并落盘，进程崩溃后从下一个值继续；不要复用）。
- 已见桥接结果 seq 状态：`lastResSeq` + 最近窗口集合（见 §6.3，防中继重放旧结果）。

---

## 4. 消息信封

### 4.1 App → 桥接 指令信封

App 在**原本的 HTTP JSON body** 里增加一个字段 `e2e`（其余字段保持原样，中继/桥接不依赖它们做安全判断）：

```json
{
  "...原 HTTP 字段不变...": "",
  "e2e": {
    "v": 1,
    "bkid": "56475aa75463474c",
    "deviceId": "dev_testdevice0001",
    "seq": 7,
    "ts": 1800000000000,
    "cmd": { "type": "dsh_prompt", "cmdId": "cmd_test_vector_0001", "backend": "dsh", "sessionId": "sess-1", "prompt": "你好 E2E", "images": [], "attachments": [], "mode": "queue" },
    "sig": "<b64u 64B>"
  }
}
```

- `ts`：Unix 毫秒（必须是整数）。
- `cmd`：要执行的指令对象（见 §8 命令表），必须含 `type` 与 `cmdId`（8–64 字符，推荐 UUID v4，每条指令唯一）。
- 签名：

```
sig = Ed25519_sign(device_priv, UTF8("lxai-e2e/cmd/v1\n" + CJSON({
  "h": {"v":1, "bkid":bkid, "deviceId":deviceId, "seq":seq, "ts":ts},
  "m": cmd
})))
```

- **中继只做结构校验并原样转发** `e2e`（挂在发往桥接的 WS 命令上，或在轮询队列里）。桥接验签通过后**只执行签名里的 `cmd`**；外层 WS 消息除 `taskId`（中继的传输关联 ID，不在签名内）外一律不信。

### 4.2 桥接 → App 结果/事件信封

桥接发出的每条 WS 消息（以及关键 HTTP 事件的逻辑消息）都带：

```json
{
  "type": "dsh_prompt_result",
  "taskId": "dsh_prompt_...",
  "success": true,
  "state": { "...": "" },
  "e2eRef": { "deviceId": "dev_testdevice0001", "seq": 7, "cmdId": "cmd_test_vector_0001" },
  "e2e": { "v": 1, "bkid": "56475aa75463474c", "seq": 1, "ts": 1800000000500, "sig": "<b64u 64B>" }
}
```

- `e2e.seq`：桥接结果序号，每个桥接密钥严格递增（跨重启也不回退；可能有巨大间隔，因为每次启动预留 1,000,000）。
- 签名：

```
body = 消息对象去掉 e2e 字段后的其余全部字段（含 e2eRef）
sig  = Ed25519_sign(bridge_priv, UTF8("lxai-e2e/res/v1\n" + CJSON({
  "h": {"v":1, "bkid":bkid, "seq":e2e.seq, "ts":e2e.ts},
  "m": body
})))
```

- `e2eRef`（可选但**命令响应必有**）：`{deviceId, seq, cmdId}` 指回触发它的 App 指令。App 必须校验 `e2eRef.cmdId` 与自己发出的指令一致（防中继把指令 A 的合法结果掉包成指令 B 的答案）。非命令响应的广播事件（如 `waiting_question`、`dsh_stream`）没有 `e2eRef`。
- 桥接**不**在 `e2e` 里放 `deviceId`（桥接身份由 `bkid` 表示）。

### 4.3 验证步骤（桥接验指令 / App 验结果共用同一套路）

**桥接端（`E2EManager.verify_command`）**：

1. 无 `e2e` → `E2E_REQUIRED`；`v != 1` → `E2E_VERSION`；`bkid` 非 16hex → `E2E_BAD_BKID`；`deviceId` 不合法 → `E2E_BAD_DEVICE`。
2. 查 `devices.json`：不存在 → `E2E_DEVICE_NOT_PAIRED`（在 `revoked` 里 → `E2E_DEVICE_REVOKED`）。
3. `seq` 必须是正整数 → `E2E_BAD_SEQ`；`ts` 必须是正毫秒整数 → `E2E_BAD_TS`。
4. 时间窗（`E2E_TS_WINDOW_MS = 300000`）：`ts > now + 300s` → `E2E_TS_FUTURE`；`ts < now - 300s` → `E2E_TS_STALE`。
5. `cmd` 必须是对象且 `cmd.type ∈ E2E_SIGNED_COMMANDS`（否则 `E2E_BAD_CMD` / `E2E_UNSUPPORTED_CMD`）；`cmdId` 8–64 字符 → `E2E_BAD_CMD_ID`。
6. `sig` 必须 b64u 解码为 64 字节 → `E2E_BAD_SIG`；用设备公钥验签（域 `lxai-e2e/cmd/v1`）→ 失败 `E2E_BAD_SIG`。
7. **验签通过后**才检查/推进防重放（见 §6）：重复/过旧 → `E2E_REPLAY`；前跳过大 → `E2E_SEQ_AHEAD`。
8. 接受：把 `lastSeq/seenSeqs/lastSeenAt` 原子落盘（`devices.json`）**再**执行 `cmd`。返回 `ref = {deviceId, seq, cmdId}`。

> 验签失败的指令不会推进 `lastSeq`（攻击者伪造签名不能把合法设备的 seq 推高）。

**App 端（验桥接结果/事件）**：

1. 取到带 `e2e` 的消息对象 `msg`（WS 推送的 `bridgeMsg`、HTTP 响应的 `bridgeMsg`、或内联 `e2e` 字段的推送事件）。
2. `e2e.v == 1`、`e2e.bkid == 已配对 bk 的 bkid`（否则提示重新配对 / 忽略）。
3. 用 `bk` 按 §4.2 重算签名并验签；失败 → 丢弃并报错（不要采信该消息任何字段）。
4. `e2e.seq` 防重放（§6.3）：重复/过旧 → 丢弃。
5. 若有 `e2eRef`：校验 `e2eRef.cmdId` 等于本机发出的对应指令 `cmdId`（且 `deviceId` 是自己）。
6. 通过后**使用 `msg` 里的字段**（不是中继额外给的未签名镜像字段，如 SSE 的 `step`/`content` 或推送事件顶层的 `messages`）。中继的同名字段只为兼容旧代码保留。

---

## 5. 配对

### 5.1 二维码格式（两种模式统一）

```
{server_base}?e2e=1&bkid={bkid}&bk={bk}&ps={ps}[&authSession={sessionCode}][&agentToken={token}]
```

- `server_base`：中继地址（无末尾 `/`，如 `http://104.168.30.71:16000` 或 `http://127.0.0.1:3000`）。
- `e2e=1`：新协议标记；`bkid`：16hex；`bk`：b64u(32B 桥接公钥)；`ps`：b64u(32B 一次性 pairSecret)。
- **扫码模式**（桥接无 `--token` 启动）：带 `authSession=<sessionCode>`（原有字段，仍向 `/api/bridge/auth-session` 申请，120 秒有效）。
- **`--token` 托管模式**（App 拉起桥接）：带 `agentToken=<token>`（与原二维码一致；桥接启动时打印一次，配对窗口在桥接进程存活期间保持开启）。
- `ps` **只出现在本机终端 / 本机桥接日志的二维码里**，绝不发给中继（HTTP body 里没有它）。

App 扫码后：
1. 解析 query；`e2e == "1"`，`bkid`/`bk`/`ps` 齐全；
2. 解码 `bk`（32B），校验 `bkid == hex(sha256(bk))[0:16]`，不匹配 → 报「二维码无效/被篡改」；
3. `ps` 解码为 32 字节，仅用于算 proof；不要上传/记录到云端。

### 5.2 proof 与 `e2ePair` 对象

```
proof = b64u( HMAC-SHA256( key = b64u_decode(ps), message = UTF8( bkid + "|" + deviceId + "|" + devicePubKey ) ) )
```

其中 `devicePubKey = b64u(设备 Ed25519 公钥 32 字节)`（与 proof 里用的是同一个字符串）。

App 提交给中继的配对注册对象：

```json
{
  "v": 1,
  "pairId": "<8..64 字符，推荐 UUID v4>",
  "bkid": "56475aa75463474c",
  "deviceId": "dev_testdevice0001",
  "deviceName": "V60",
  "devicePubKey": "<b64u 32B>",
  "proof": "<b64u 32B>",
  "ts": 1800000000000
}
```

- 字段约束：`pairId` 匹配 `^[A-Za-z0-9_-]{8,64}$`；`deviceId` 匹配 `^[A-Za-z0-9_.:-]{8,64}$`；`deviceName` 非空 ≤64 字符；`devicePubKey` 43 字符 b64u；`proof` 43 字符 b64u；`ts` 可选。
- 中继只做结构校验并原样转发（去掉协议外字段）；**proof 只有桥接能用本地 `pairSecret` 验证**。

### 5.3 流程 A：扫码模式（桥接无 `--token`）

```
桥接                                          中继                                        App
 |-- POST /api/bridge/auth-session ----------->|                                          |
 |<-- {sessionCode, expiresIn:120} ------------|                                          |
 |  生成新 pairSecret（pairGen 轮换）                                                      |
 |  打印二维码：server_base?e2e=1&bkid&bk&ps&authSession=CODE                              |
 |                                             |<-- POST /api/bridge/auth-confirm --------|  (扫到二维码；生成/加载设备密钥；算 proof)
 |                                             |    {sessionCode, userId, device?, e2ePair}
 |                                             |    headers: x-user-id, x-client-session-id
 |                                             |--- 校验身份/账号/会话/结构 ----------------->|
 |                                             |    登记 e2ePairRequests(pairId, pending)    |
 |                                             |-- {success:true, pairId, message} -------->|
 |-- GET /api/bridge/auth-poll?sessionCode --->|                                          |
 |<-- {status:"confirmed", token, account,     |                                          |
 |     e2ePair, pairId} -----------------------|                                          |
 |  用本地 pairSecret 验 proof → 写 devices.json（成功/失败）                               |
 |-- POST /api/bridge/e2e-pair-poll ---------->|                                          |
 |    {token, results:[{pairId, ok, code, message, deviceId, deviceName?, addedAt?}]}      |
 |                                             |  更新配对记录为 approved / rejected        |
 |                                             |<-- GET /api/bridge/e2e-pair?pairId&userId -| (轮询，约每 1–2 秒，直到 approved/rejected/expired)
 |                                             |    headers: x-user-id, x-client-session-id  |
 |                                             |-- {status, code, message, deviceId, ...} ->|
 |  配对窗口关闭（close_pairing），之后旧 proof 重放会 E2E_PAIR_CLOSED                       |
```

- `POST /api/bridge/auth-confirm` 在**原有字段**（`sessionCode`, `userId`, `device`）上增加 `e2ePair`。
  - 旧版 App 不带 `e2ePair` → HTTP **426** `{success:false, code:"CLIENT_TOO_OLD", error:"当前 App 版本过旧：扫码配对已启用端到端签名（E2E），请升级 App 后重试"}`。
  - `e2ePair` 结构非法 → 400 `{success:false, code:"E2E_PAIR_*", error}`。
  - 成功响应新增 `pairId`。
- `GET /api/bridge/auth-poll` 的 `confirmed` 响应新增 `e2ePair` 与 `pairId`（桥接读）。
- 桥接验完 proof 后用桥接 token 调 `POST /api/bridge/e2e-pair-poll` 回报结果；App 轮询 `GET /api/bridge/e2e-pair` 拿结果。

### 5.4 流程 B：`--token` 托管模式（App 拉起桥接）

```
桥接                                          中继                                        App
 |  启动（已有 token）：生成 pairSecret，打印二维码（含 agentToken&e2e=1&bkid&bk&ps）        |
 |  启动后台 e2e_pair_loop（每 2 秒）：                                                     |
 |                                             |<-- POST /api/bridge/e2e-pair -------------|  {userId, token, e2ePair}
 |                                             |    headers: 身份头；verifyUserIdentity + 校验 token 归属
 |                                             |-- {success:true, pairId, status:"pending", expiresIn:120} ->
 |                                             |<-- GET /api/bridge/e2e-pair?pairId&userId |  (轮询结果)
 |-- POST /api/bridge/e2e-pair-poll ---------->|   {token, results?:[...]}                 |
 |    （回传上一批结果；取走本 token 的待校验请求）                                          |
 |<-- {success:true, requests:[{pairId, e2ePair}]} --------------------------------------- |
 |  验 proof → 写 devices.json → 下一轮把 result 回传                                       |
 |                                             |-- GET status -> approved/rejected --------|
```

- `POST /api/bridge/e2e-pair`：需 `verifyUserIdentity`（身份头）+ `token` 必须属于该 `userId`（否则 403）。缺 `e2ePair` → 426 `CLIENT_TOO_OLD`。
- `POST /api/bridge/e2e-pair-poll`：用桥接 `token` 鉴权（`resolveTokenOwnerUserId` 必须能归属）；只返回本 token 的待校验请求（已下发过的每 5 秒重发一次防丢）；`results` 只能更新本 token 的配对记录。
- `GET /api/bridge/e2e-pair`：需 `verifyUserIdentity`，且记录 `ownerUserId === userId` 才可看（否则 403）；`pairId` 不存在时返回 `{success:true, status:"pending"}`（扫码模式在桥接回传前也是 pending）。
- 状态值：`pending` / `approved` / `rejected` / `expired`（创建后 120 秒过期；中继内存记录保留 10 分钟）。
- 配对结果字段：`{success:true, status, pairId, code, message, deviceId, deviceName, bkid, addedAt?}`。

### 5.5 App 配对成功后的本地状态

- 收到 `status == "approved"` 后：保存 `{bkid, bk, pairedAt}` 为**唯一可信桥接公钥**；若之前配过别的 `bk`（桥接换密钥/重装），旧 `bk` 立即作废，提示重新配对。
- 设备密钥/`deviceId` 生成后持久化；`seq` 从 1 开始（若同一设备同一密钥已配对过、桥接未重置，则继续使用本地已持久化的 `seq`，不要重置为 1——否则会被防重放拒绝）。
- 若 `status == "rejected"`：按 `code` 提示（`E2E_PAIR_BAD_PROOF` 多半是扫了过期/别的电脑的二维码；`E2E_DEVICE_REVOKED` 需在电脑端重启桥接重新生成二维码；`E2E_UNKNOWN_BRIDGE_KEY` 是二维码与当前桥接不匹配）。

### 5.6 配对错误码

| code | 含义 |
| --- | --- |
| `E2E_PAIR_REQUIRED` | 缺少 `e2ePair`（中继 auth-confirm/e2e-pair 直接回 426 `CLIENT_TOO_OLD`） |
| `E2E_PAIR_VERSION` | `v != 1` |
| `E2E_PAIR_BAD_ID` | `pairId` 非法 |
| `E2E_PAIR_BAD_BKID` / `E2E_PAIR_BAD_DEVICE` / `E2E_PAIR_BAD_NAME` / `E2E_PAIR_BAD_PUBKEY` / `E2E_PAIR_BAD_PROOF` | 字段格式非法 |
| `E2E_UNKNOWN_BRIDGE_KEY` | `bkid` 不是当前桥接密钥（二维码过期/非本机） |
| `E2E_PAIR_CLOSED` | 配对窗口已关闭（扫码模式授权完成后/桥接已关闭配对） |
| `E2E_DEVICE_REVOKED` | 设备在本次 `pairGen` 内被撤销，需重启桥接生成新二维码 |
| `E2E_TOO_MANY_DEVICES` | 可信设备已达 32 台上限 |
| `E2E_PAIR_BAD_PROOF` | HMAC proof 不匹配 |

---

## 6. 防重放与时间窗

### 6.1 常量

| 常量 | 值 | 说明 |
| --- | --- | --- |
| `E2E_TS_WINDOW_MS` | `300000`（±5 分钟） | 指令 `ts` 与桥接当前时间的允许偏差 |
| `E2E_SEQ_WINDOW` | `64` | App→桥接：允许并发 HTTP 请求乱序到达的窗口 |
| `E2E_SEQ_MAX_AHEAD` | `1000` | 新 `seq` 相对 `lastSeq` 最大前跳 |
| `E2E_MAX_DEVICES` | `32` | 单桥接可信设备上限 |
| 结果 seq 预留块 | `1,000,000` | 桥接每次启动的结果 seq 起点增量 |

### 6.2 App → 桥接（每设备 `seq`）

App 端规则：
- `seq` 是正整数，**每设备单调递增、持久化**。每条要发往桥接的指令（不论成功与否）在发送前分配一个唯一的 `seq`（在同一个串行区里自增并写盘，避免并发请求拿到相同/乱序的值）。
- 由于 App 可能并发发多条 HTTP 请求（如 `/api/chat/stream` 的 SSE 长连接不会立即返回），**桥接允许窗口内乱序到达**：
  - 记录每设备 `lastSeq`（已见最大）与 `seenSeqs`（窗口内已接受但小于 `lastSeq` 的 seq 集合）。
  - 收到 `seq > lastSeq`：若 `seq - lastSeq > 1000` → `E2E_SEQ_AHEAD`；否则接受，`lastSeq = seq`，把旧 `lastSeq` 放入 `seenSeqs`，清理 `seenSeqs` 中 `≤ lastSeq - 64` 的项。
  - 收到 `seq == lastSeq`、`seq ∈ seenSeqs`、或 `seq ≤ lastSeq - 64` → `E2E_REPLAY`。
  - 其余（`lastSeq - 64 < seq < lastSeq` 且不在 `seenSeqs`）→ 接受，加入 `seenSeqs`。
- 接受后**先**把 `lastSeq/seenSeqs` 落盘再执行指令（崩溃后重放仍会被拒）。
- `ts` 用设备当前时间（毫秒）；App 应使用已校准的时间（与服务器时间对齐），偏差超过 ±5 分钟会被 `E2E_TS_FUTURE` / `E2E_TS_STALE` 拒绝。App 收到 `E2E_TS_*` 时提示校准时间并重试（新 `seq`）。

### 6.3 桥接 → App（结果 `seq`）

- 桥接 `e2e.seq` 全局递增（所有结果/事件共用一个计数器）；`SignedWS.send` 在 asyncio 锁内「分配 seq + 签名 + 发送」，保证**同一 WS 连接上的 seq 顺序与发送顺序一致**。HTTP 事件（`dsh_stream`/`dsh_messages` 等）经中继推送，可能与其他消息乱序到达，App 需容忍窗口内乱序。
- App 端建议实现（与桥接对称）：保存每 `bkid` 的 `lastResSeq` 与 `seenResSeqs`，窗口取 `256`：
  - `seq > lastResSeq`：接受并推进（`seq - lastResSeq` 无上限限制，因为桥接重启会跳 1,000,000）；
  - `seq == lastResSeq` 或 `seq ∈ seenResSeqs` 或 `seq ≤ lastResSeq - 256` → 判为重放，丢弃；
  - 窗口内未见过的小于 `lastResSeq` 的 seq → 接受并加入 `seenResSeqs`。
- 同一 `(bkid, seq)` 的内容若验签失败或重复，一律丢弃。

---

## 7. 中继接口（新增/改动）

### 7.1 强制升级（426）

中继对**缺少或结构非法**的 `e2e` 直接拒绝，不转发：

| 场景 | HTTP | body |
| --- | --- | --- |
| App 调需要签名的指令接口但没带 `e2e` | 426 | `{"success":false,"code":"CLIENT_TOO_OLD","e2e":"E2E_REQUIRED","error":"当前 App 版本过旧：已启用端到端签名校验，请升级 App 后重试"}` |
| App 的 `e2e` 结构非法 | 426 | `{"success":false,"code":"E2E_INVALID","e2e":"<具体错误>","error":"指令签名信封无效（...）..."}` |
| 旧桥接的结果（带 `type` 但无 `e2e`） | 426 | `{"success":false,"code":"BRIDGE_TOO_OLD","error":"电脑端桥接版本过旧：...请更新电脑端 App / 桥接脚本后重试","bridgeMsg":<旧结果>}` |
| 桥接 HTTP 事件/注册无 `e2e` | 426 | `{"success":false,"code":"BRIDGE_TOO_OLD","error":"电脑端桥接版本过旧：..."}` |
| 旧桥接 WS `register`（无 `e2e` 或 `clientInfo.e2e !== true`） | WS 消息 | 中继发 `{"type":"bridge_too_old","code":"BRIDGE_TOO_OLD","message":"..."}` 并 300ms 后以 4004 关闭 |
| 旧 App 扫码 `auth-confirm` 无 `e2ePair` | 426 | `{"success":false,"code":"CLIENT_TOO_OLD","error":"...扫码配对已启用端到端签名（E2E）..."}` |
| 旧 App 调 `/api/bridge/e2e-pair` 无 `e2ePair` | 426 | 同上 |

> App 收到 `CLIENT_TOO_OLD` 或任何 `E2E_*` 错误时应给出明确升级/重新配对提示；收到 `BRIDGE_TOO_OLD` 时提示「电脑端 App/桥接版本过旧，请更新电脑端」。

### 7.2 新增配对接口

| 方法/路径 | 鉴权 | 请求 | 响应 |
| --- | --- | --- | --- |
| `POST /api/bridge/e2e-pair` | `verifyUserIdentity`（`x-user-id` + `x-client-session-id`）+ `token` 归属校验 | `{userId, token, e2ePair}` | `{success:true, pairId, status, expiresIn}`；缺 `e2ePair`→426，结构错→400 `{code:"E2E_PAIR_*"}`，token 不属于该用户→403 |
| `GET /api/bridge/e2e-pair?pairId=&userId=` | `verifyUserIdentity` | — | `{success:true, status:"pending"|"approved"|"rejected"|"expired", pairId, code, message, deviceId, deviceName, bkid, addedAt?}`；非本人记录→403 |
| `POST /api/bridge/e2e-pair-poll` | 桥接 `token`（`resolveTokenOwnerUserId`） | `{token, results?:[{pairId, ok, code, message, deviceId, deviceName?, addedAt?}]}` | `{success:true, requests:[{pairId, e2ePair}]}` |

### 7.3 已有接口的扩展

- `POST /api/bridge/auth-confirm`：新增必填 `e2ePair`；成功响应新增 `pairId`。
- `GET /api/bridge/auth-poll`：`confirmed` 响应新增 `e2ePair`、`pairId`。
- 所有需要 App 签名的指令接口（§8）：缺/非法 `e2e` → 426；成功/失败响应新增 `bridgeMsg`（桥接签名过的完整结果消息，含 `e2e`）。响应顶层仍保留原有字段（兼容），但 **App 应只采信 `bridgeMsg` 内验签通过的字段**。
- 桥接 HTTP 事件接口（`/api/agent/step`、`/result`、`/heartbeat`、`/waiting-approval`、`/waiting-question`、`/approval-event`、`/register`、`/sync-sessions`、`/import-dsh`、`/dsh-live`、`/dsh-stream`）要求带 `e2e`（旧桥接 426）；转发给 App 时带上 `bridgeMsg` 或内联 `e2e`。
- 中继 WS `/ws/agent`：桥接所有 WS 消息必须带 `e2e`（`register` 还要求 `clientInfo.e2e === true`）；`pong`/`app_pong` 例外。无 `e2e` 的桥接消息被丢弃。

### 7.4 中继如何把桥接签名带到 App

| App 收到的东西 | 带签名的字段 | 验签对象 `m` | 说明 |
| --- | --- | --- | --- |
| 指令接口 HTTP 响应（§8 表） | `bridgeMsg` | `bridgeMsg` 去掉 `e2e` | `bridgeMsg.type` 为 `*_result`；含 `e2eRef` |
| SSE `/api/chat/stream` 事件 `step` | `bridgeMsg` | 同上 | 桥接 `agent_step` 原消息（含 `e2eRef`） |
| SSE 事件 `chunk`（仅桥接正文增量那条） | `bridgeMsg` | 同上 | 桥接 `agent_content` 原消息；中继生成的 `chunk` 没有 `bridgeMsg` |
| SSE 事件 `approval` / `question` / `agent_finished` | `bridgeMsg` | 同上 | 分别对应 `waiting_approval` / `waiting_question` / `agent_result` |
| SSE 事件 `done` | `bridgeMsg` | 同上 | 仅 Agent 模式有：桥接 `agent_result` 原消息；`done.fullContent` 应等于验签后的 `bridgeMsg.output`（以 `bridgeMsg` 为准） |
| `/ws/app` 推送 `dsh_stream` | `data.bridgeMsg`（另有内联 `data.e2e`） | `bridgeMsg` 去掉 `e2e` | 桥接逻辑消息 `{type:"dsh_stream", sessionId:<DSH 原始 id>, events}`；顶层 `data.sessionId` 是中继加了 `dsh:` 前缀的 App 会话 id，**不要**拿顶层字段去验签 |
| `/ws/app` 推送 `dsh_messages` | `data.bridgeMsg`（另有内联 `data.e2e`） | 同上 | 逻辑消息 `{type:"dsh_messages", sessionId:<DSH 原始 id>, messages}`；用 `bridgeMsg.messages` |
| `/ws/app` 推送 `agent_question` | `data.bridgeMsg` | 同上 | 桥接 `waiting_question` 原消息；`/api/agent/pending-questions` 返回的条目也带 `bridgeMsg` |
| `/ws/app` 推送 `agent_waiting_approval` / `agent_approval_resolved` | `data.bridgeMsg` 或 `data.approval.bridgeMsg` | 同上 | 桥接 `waiting_approval`/`approval_requested`/`approval_closed` 原消息；`/api/agent/pending-approvals` 条目也带 `bridgeMsg` |
| `/ws/app` 推送 `agent_sessions_updated` | `data.bridgeMsg` | 同上 | 桥接 `sync_sessions` 原消息（目录数据属中继存储范围，验签可选） |
| `/ws/app` 推送 `agent_task_step` | `data.bridgeMsg` | 同上 | 桥接 `agent_step`（轮询模式下由 `/api/agent/step` 转发） |

> 中继推送事件最外层是 `{event, data, at}`（`/ws/app` 协议原有形状）；`data` 里才是上表的字段。

### 7.5 不需要签名（中继控制消息 / 非桥接数据）

- 桥接收到的免签消息：`ping`、`app_ping`、`auth_error`、`token_revoked`、`bridge_too_old`、`noop`（轮询超时占位）、`get_sessions`、`get_models`、`get_permission_presets`（只读刷新，不驱动/修改 DSH）。
- App 调用的非指令接口不需要 `e2e`：登录/注册/设置/消息同步/音乐/天气/文件、普通模式 `/api/chat/stream`（`agentMode !== true`）、`/api/agent/sessions`、`/api/agent/permission-presets`、`/api/agent/status`、`/api/bridge/auth-session`、`/api/bridge/auth-poll`、`/api/bridge/e2e-pair*` 等。
- 中继自己生成的内容（普通对话 chunk、`phase`、`agent_started`、`error`、`done` 的 `fullContent` 仅作为参考）不在签名范围。

---

## 8. 命令表（App → 桥接）

通用要求：
- `cmd.type` 必须是下表之一（也是桥接 `E2E_SIGNED_COMMANDS` 白名单）；`cmd.cmdId` 每条唯一（8–64 字符）。
- 中继在 WS 外层加的 `taskId` **不在签名内**，桥接会把它合并回执行上下文用于结果关联；`cmd` 里**不要**放 `taskId`（`cancel_task` 可带 `taskId`，见下）。
- `sessionId` 传**去掉 `dsh:`/`<backend>:` 前缀**后的原始 id（与中继原本发给桥接的值一致）。`backend` 对 DSH 固定 `"dsh"`。
- `harnessUrl` 可选，不传时桥接用启动参数 `--harness-url`。

| # | App 调用的中继接口 | `cmd.type` | `cmd` 字段（除 `type`/`cmdId`） | 期望结果 `bridgeMsg.type` |
| --- | --- | --- | --- | --- |
| 1 | `POST /api/chat/stream`（`settings.agentMode === true`） | `run_agent` | `assistantMessageId`, `prompt`, `messages`（最近 ≤5 条）, `sessionId`, `agentWorkspace`, `harnessUrl`, `model`, `reasoningEffort`, `permission`, `apiEndpoint`, `apiKey`, `chatModel`, `images?`（非空才带） | SSE 流（`step`/`chunk`/`approval`/`question`/`agent_finished`/`done` 的 `bridgeMsg`，最终 `agent_result`） |
| 2 | `POST /api/chat/cancel`（仅当正在跑本地 Agent 任务时需要） | `cancel_task` | `assistantMessageId`（桥接靠它找回任务；也可带 `taskId`） | 无直接 HTTP 结果（桥接发 `cancel_task_result` 事件，可忽略） |
| 3 | `POST /api/agent/approve` | `agent_approve` | `approvalId`, `action`（`allow`/`deny` 等，默认 `allow`）, `taskId?` | 无直接结果（审批结果走事件流） |
| 4 | `POST /api/agent/answer-question` | `decline === true ? "decline_question" : "answer_question"` | `questionId`, `answers`（decline 时为 `[]`） | 无直接结果 |
| 5 | `POST /api/agent/:backend/history` | `dsh_fetch_history`（backend=dsh）/ `agent_history` | `backend`, `sessionId`, `limit` | `dsh_history_result` / `agent_history_result`（用 `bridgeMsg.messages`） |
| 6 | `POST /api/agent/:backend/queue-state` | `dsh_queue_state` / `agent_queue_state` | `backend`, `sessionId` | `dsh_queue_state_result` / `agent_queue_state_result`（`bridgeMsg.state`） |
| 7 | `POST /api/agent/:backend/prompt` | `dsh_prompt` / `agent_prompt` | `backend`, `sessionId`, `prompt`, `images`, `attachments`, `mode`（`queue`/`steer`） | `dsh_prompt_result` / `agent_prompt_result` |
| 8 | `POST /api/agent/:backend/cancel` | `dsh_cancel` / `agent_cancel` | `backend`, `sessionId` | `dsh_cancel_result` / `agent_cancel_result` |
| 9 | `POST /api/agent/:backend/queue-action` | `dsh_queue_action` / `agent_queue_action` | `backend`, `sessionId`, `itemId`, `action`（`{kind:"steer"|"remove"|"edit", content?}`） | `dsh_queue_action_result` / `agent_queue_action_result` |
| 10 | `POST /api/agent/:backend/archive-session` | `archived ? (dsh? "dsh_archive_session":"agent_archive_session") : (dsh? "dsh_unarchive_session":"agent_unarchive_session")` | `backend`, `sessionId` | `*_archive_session_result` / `*_unarchive_session_result` |
| 11 | `POST /api/agent/:backend/rename-session` | `dsh_rename_session` / `agent_rename_session` | `backend`, `sessionId`, `title` | `dsh_rename_session_result` / `agent_rename_session_result` |
| 12 | `POST /api/agent/session-option`（`kind:"permission"`） | `apply_session_permission` | `sessionId`, `permission`, `harnessUrl?` | `apply_session_permission_result` |
| 13 | `POST /api/agent/session-option`（`kind:"model"`） | `apply_session_model` | `sessionId`, `model`, `reasoningEffort`, `harnessUrl?` | `apply_session_model_result` |
| 14 | `POST /api/agent/create-session` | `create_session` | `workspace`, `title`, `model` | `create_session_result` |
| 15 | `PATCH /api/agent/rename-session` | `rename_session` | `sessionId`, `title` | `rename_session_result`（桥接异步回，中继不等） |
| 16 | `DELETE /api/agent/archive-session` | `archive_session` | `sessionId` | `archive_session_result`（异步） |
| 17 | `POST /api/agent/cancel-task` | `cancel_task` | `taskId?`, `assistantMessageId?`（二者至少给一个；桥接按 taskId 或 assistantMessageId 找任务） | 无直接结果 |

**`run_agent` 的 `cmd` 构造（App 照此从现有 `/api/chat/stream` 请求体推导，保持与原中继 taskPayload 一致）**：

```
prompt        = 最后一条 message 的 content（字符串；或 content 数组里第一段 text）
messages      = 请求 messages 的最后 5 条（原样，顺序不变）
sessionId     = settings.agentSessionId ?? ""            // 为空时桥接回退用中继外层生成的 sessionId
agentWorkspace= settings.agentWorkspace ?? ""
harnessUrl    = settings.agentHarnessUrl || "http://127.0.0.1:3080"
model         = settings.agentModel || "deepseek-v4-flash"
reasoningEffort = settings.agentReasoningEffort || "high"
permission    = settings.agentPermission || "workspace-write"
apiEndpoint   = settings.apiEndpoint || ""
apiKey        = settings.apiKey || ""
chatModel     = settings.modelName || ""
images        = 请求里的 images（仅非空时包含）
```

**`dsh_prompt` 的 `images`/`attachments` 规范**：与 App 现有请求一致（中继会截断到 12 个；签名里的值以 App 构造为准，桥接只执行签名里的 `cmd`）。`images` 元素 `{data, mediaType, name?}`，`attachments` 为字符串数组。

**`dsh_queue_action` 的 `action`**：`{kind:"steer"}` / `{kind:"remove"}` / `{kind:"edit", content:[{type:"text", text:"..."}]}`（与 App 现有发送一致）。

---

## 9. 桥接 → App 结果/事件

桥接通过 `SignedWS` 自动给**所有** WS 消息签名；HTTP 事件（`dsh_stream`/`dsh_messages`/轮询模式的 `agent_step`/`agent_result` 等）也按同一格式（`{h,m}` + `e2e`）签名。常见消息类型：

| `type` | 签名 | 备注 |
| --- | --- | --- |
| `*_result`（`dsh_prompt_result`、`dsh_history_result`、`create_session_result`、`apply_session_permission_result`、`apply_session_model_result`、`dsh_rename_session_result`、`dsh_archive_session_result`、`dsh_queue_state_result`、`dsh_queue_action_result`、`dsh_cancel_result`、`e2e_list_devices_result`、`e2e_revoke_device_result` …） | 有 `e2e` + `e2eRef` | 直接对应一条 App 指令；`e2eRef.cmdId` 必须匹配 |
| `agent_step` / `agent_content` / `agent_heartbeat` / `waiting_approval` / `agent_result` | 有 `e2e` + `e2eRef` | `run_agent` 任务的流式事件与最终结果 |
| `waiting_question` / `question_resolved` / `approval_requested` / `approval_closed` | 有 `e2e`，无 `e2eRef` | 宿主事件（与具体指令无关）；经 `/ws/app` 或 SSE 以 `bridgeMsg` 带给 App |
| `sync_sessions` / `sessions_result` / `models_result` | 有 `e2e`，无 `e2eRef` | 目录/模型同步 |
| `dsh_stream` / `dsh_messages` | 有 `e2e`，无 `e2eRef` | 桥接 HTTP 事件；`sessionId` 为 DSH 原始 id |
| `app_pong` / `register` 等 | 有 `e2e` | 连接层消息，App 不需要处理 |

App 端验证一个 `bridgeMsg` 的参考伪代码（Dart）：

```dart
bool verifyBridgeMsg(Map<String, dynamic> msg, Uint8List bridgePubRaw) {
  final e2e = msg['e2e'];
  if (e2e is! Map) return false;
  if (e2e['v'] != 1) return false;
  final sig = b64uDecode(e2e['sig'] as String);          // 64 bytes, strict b64url
  final body = Map<String, dynamic>.from(msg)..remove('e2e');
  final h = {'v': 1, 'bkid': e2e['bkid'], 'seq': e2e['seq'], 'ts': e2e['ts']};
  final input = utf8.encode('lxai-e2e/res/v1\n' + cjson({'h': h, 'm': body}));
  return ed25519Verify(bridgePubRaw, input, sig);          // cryptography: Ed25519PublicKey.verify(sig, input)
}

bool verifyCommandResult(Map<String, dynamic> msg, Uint8List bridgePubRaw, String myCmdId) {
  if (!verifyBridgeMsg(msg, bridgePubRaw)) return false;
  final ref = msg['e2eRef'];
  return ref is Map && ref['cmdId'] == myCmdId;
}
```

> 注意：`msg` 必须保留原样字段（包括 `e2eRef`、`taskId`、`timestamp` 等），不要先删字段或转成强类型再重编码；验签是对「收到的 JSON 对象去掉 `e2e` 后的 CJSON」做的。

---

## 10. App 端实现契约（给 App 端子代理）

### 10.1 依赖与模块

- `pubspec.yaml` 增加 `cryptography`（Ed25519；已由 lead 确定许可与 NOTICE）。**不要**加 `cryptography_flutter`。
- 新增 `lib/services/e2e_crypto.dart`（或等价文件）：
  - `cjson(Object? value) -> String`：严格按 §2.3（排序键、无空白、整数、UTF-8 原文、控制字符转义、拒绝 float/孤立代理项）。
  - `b64uEncode/b64uDecode`（无 padding、严格）。
  - `bkidOf(Uint8List pubRaw)`。
  - `signCommand(seed, header, cmd) -> b64u sig`；`verifyResult(pubRaw, msg) -> bool`。
  - Ed25519 用 `cryptography` 的 `Ed25519PrivateKey.fromSeed(seed)` / `Ed25519PublicKey(pub)`（`newKeyPair()` 生成新设备密钥；持久化 32 字节 seed）。
- 新增 `lib/services/e2e_store.dart`（或并入现有 Hive/安全存储）：持久化
  `deviceSeed`、`deviceId`、`deviceName`、`seq`、`pairedBridge {bkid, bk, pairedAt}`、`lastResSeq`、`seenResSeqs`。
- 新增 `lib/services/e2e_service.dart`：
  - `Future<E2eEnvelope> signCommand(Map<String, dynamic> cmd)`：在串行区里 `seq++`（先落盘）→ 组 `h` → 签名 → 返回 `e2e` 对象；`cmd` 里自动补 `cmdId`（UUID v4）并记录 `cmdId` 以便校验 `e2eRef`。
  - `Future<bool> verifyBridgeMessage(Map msg)`：§4.3/§9 流程（验签 + `seq` 窗口 + `e2eRef` 可选校验）。
  - 配对方法：`parsePairQr(String raw)`（校验 `e2e=1`、`bkid == bkidOf(bk)`）、`buildE2ePair(...)`、`pollPairStatus(pairId)`。

### 10.2 扫码页（`scanner_screen.dart`）改动

1. 解析二维码 URI 的 query：`e2e`、`bkid`、`bk`、`ps`、`authSession`、`agentToken`。若 `e2e != "1"` → 提示「二维码过旧，请更新电脑端桥接后重新生成」。
2. 校验 `bk`/`bkid`（§5.1）；不通过直接报错。
3. 若无设备密钥则生成并持久化（`deviceId` 随机，`deviceName` 用机型/平台名）；算 `e2ePair`（`pairId` = UUID v4，`proof` 按 §5.2）。
4. 扫码模式（有 `authSession`）：`POST /api/bridge/auth-confirm`，body 在原字段上加 `e2ePair`；成功后拿到 `pairId`，轮询 `GET /api/bridge/e2e-pair?pairId=...&userId=...`（带身份头，1–2 秒一次，≤120 秒）直到 `approved`（保存 `bk/bkid`，提示配对成功）或 `rejected/expired`（按 `code` 提示）。
5. `--token` 托管模式（有 `agentToken`）：`POST /api/bridge/e2e-pair`（`{userId, token, e2ePair}` + 身份头）→ 同样轮询 `GET /api/bridge/e2e-pair`。`token` 用二维码里的 `agentToken`（或本机已保存的 harnessToken，需与桥接一致）。
6. 处理 426 `CLIENT_TOO_OLD` / `E2E_PAIR_*` / 403 等错误并给出明确文案；不要静默失败。

> 托管模式下二维码在电脑端桥接启动日志/终端里打印；App 端如何呈现（让用户扫电脑屏幕/读取桥接日志/展示二维码）由 App 子代理按现有「电脑端桥接」界面决定，协议上只需要把二维码字符串交给 §10.2 的解析函数。

### 10.3 指令接口改动（所有 §8 表中调用）

- 在发起请求前构造 `cmd`（按 §8 表）→ `e2e = await e2eService.signCommand(cmd)` → 在 HTTP JSON body 里加 `'e2e': e2e`。
- **所有** §8 表中的调用都要加，包括 `GET` 之外的所有 POST/PATCH/DELETE；`/api/chat/stream` 仅在 `settings.agentMode == true` 时要求（普通模式不加）。
- 错误处理：HTTP 426 `CLIENT_TOO_OLD` → 弹「请升级 App」；`E2E_DEVICE_NOT_PAIRED` / `E2E_DEVICE_REVOKED` / `E2E_UNKNOWN_BRIDGE_KEY` → 引导重新扫码配对；`E2E_REPLAY` / `E2E_SEQ_AHEAD` → 提示重试（新 `seq`）；`E2E_TS_*` → 提示校准时间；`BRIDGE_TOO_OLD` → 提示更新电脑端。
- **并发发送**：`seq` 在互斥锁里分配并持久化；不要等待上一条 HTTP 返回才发下一条（SSE 长连接会阻塞）。桥接的乱序窗口 64 足够覆盖正常并发。

### 10.4 响应/事件验签

- 指令接口响应：若存在 `bridgeMsg`，先 `verifyBridgeMsg(bridgeMsg)` 并校验 `e2eRef.cmdId`；通过后用 `bridgeMsg` 的字段（`success`、`state`、`messages`、`error`、`code` 等），不要用顶层未签名字段；验签失败或缺少 `bridgeMsg`（且响应不是 426/503 等中继自身错误）→ 视为不可信，提示错误。
- SSE `/api/chat/stream`：`step`/`chunk`（带 `bridgeMsg` 的）/`approval`/`question`/`agent_finished`/`done`：对 `bridgeMsg` 验签；Agent 模式下最终正文以验签后的 `bridgeMsg.output` 为准（`done.fullContent` 仅作参考）。没有 `bridgeMsg` 的 `chunk` 只可能是普通模式的中继 LLM 输出或 `phase/agent_started/error`，按原有逻辑处理。
- `/ws/app` 推送：`dsh_stream`、`dsh_messages`、`agent_question`、`agent_waiting_approval`、`agent_approval_resolved`、`agent_task_step`、`agent_sessions_updated`：对 `data.bridgeMsg`（或 `data.approval.bridgeMsg`）验签后再消费；`dsh_stream`/`dsh_messages` 用 `bridgeMsg` 里的 `sessionId`（原始 DSH id，自行拼 `dsh:` 前缀）与 `events`/`messages`。
- 轮询补拉：`/api/agent/pending-questions`、`/api/agent/pending-approvals` 返回的条目内 `bridgeMsg` 同样要验签后再展示/响应。
- 防重放：按 §6.3 维护 `lastResSeq`/`seenResSeqs`。

### 10.5 不需要改的地方

- 普通模式聊天、设置/同步/音乐/天气/文件互传等接口不加 `e2e`。
- 本地 DSH 的 `/v1/*` 由 DSH 自身鉴权保护（桥接持宿主会话 Cookie 访问），App 不直接访问。
- 现有 `/api/bridge/auth-session`、`/api/bridge/auth-poll` 调用方式不变（auth-poll 由桥接调用）。

---

## 11. 测试向量

### 11.1 Ed25519 RFC 8032 向量（桥接单测已覆盖）

| # | seed (hex) | public (hex) | message (hex) | signature (hex) |
| --- | --- | --- | --- | --- |
| 1 | `9d61b19deffd5a60ba844af492ec2cc44449c5697b326919703bac031cae7f60` | `d75a980182b10ab7d54bfed3c964073a0ee172f3daa62325af021a68f707511a` | `` (空) | `e5564300c360ac729086e2cc806e828a84877f1eb8e5d974d873e065224901555fb8821590a33bacc61e39701cf9b46bd25bf5f0595bbe24655141438e7a100b` |
| 2 | `4ccd089b28ff96da9db6c346ec114e0f5b8a319f35aba624da8cf6ed4fb8a6fb` | `3d4017c3e843895a92b70aa74d1b7ebc9c982ccf2ec4968cc0cd55f12af4660c` | `72` | `92a009a9f0d4cab8720e820b5f642540a2b27b5416503f8fb3762223ebdb69da085ac1e43e15996e458f3613d0f11d8c387b2eaeb4302aeeb00d291612bb0c00` |
| 3 | `c5aa8df43f9f837bedb7442f31dcb7b166d38535076f094b85ce3a2e0b4458f7` | `fc51cd8e6218a1a38da47ed00230f0580816ed13ba3303ac5deb911548908025` | `af82` | `6291d657deec24024827e69c3abe01a30ce548a284743a445e3680d7db5ac3ac18ff9b538d16f290ae67f760984dc6594a7c15e9716ed28dc027beceea1ec40a` |

另含 SHA-512("abc") 向量（seed `833fe624...ca3d42` → pub `ec172b93...e2bf`，见 `scripts/test_e2e_bridge.py`）。

### 11.2 规范化 JSON 向量

```
{"b":1,"a":[true,null,"x\n\"y\\","中文/",{"z":-3,"A":2}]}
→ {"a":[true,null,"x\n\"y\\","中文/",{"A":2,"z":-3}],"b":1}
```

### 11.3 App→桥接 指令签名向量（Python 生成，Node `node:crypto` 已验签通过）

- 设备 seed（hex）：`000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f`
- 公钥 `bk`：`A6EHv_POEL4dcN0Y50vAmWfk1jCbpQ1fHdyGZBJVMbg`
- `bkid`：`56475aa75463474c`
- `deviceId`：`dev_testdevice0001`，`seq`：7，`ts`：1800000000000
- `cmd`：

```json
{"type":"dsh_prompt","cmdId":"cmd_test_vector_0001","backend":"dsh","sessionId":"sess-1","prompt":"你好 E2E","images":[],"attachments":[],"mode":"queue"}
```

- 待签名 CJSON（`h` + `m`）：

```
{"h":{"bkid":"56475aa75463474c","deviceId":"dev_testdevice0001","seq":7,"ts":1800000000000,"v":1},"m":{"attachments":[],"backend":"dsh","cmdId":"cmd_test_vector_0001","images":[],"mode":"queue","prompt":"你好 E2E","sessionId":"sess-1","type":"dsh_prompt"}}
```

- 签名输入：`lxai-e2e/cmd/v1\n` + 上面这行（UTF-8）
- `sig`（b64u）：`9Atpp7RSh3x2JDK-qJz2ZM_zX0e86U6T0jGQTsJBcxCzksjEQndtsqfoTtet62XtnoH3b6r77Lmuyz9Pq2d9BQ`

### 11.4 桥接→App 结果签名向量

- 桥接 seed（hex）：`202122232425262728292a2b2c2d2e2f303132333435363738393a3b3c3d3e3f`
- 公钥 `bk`：`Kay64UG8yvCyLhqU000LxzYeUm0L_hLIl5S8kyKWbdc`
- `bkid`：`24f6ed6acbfe1009`，结果 `seq`：1，`ts`：1800000000500
- 消息体（去掉 `e2e` 后的 `m`）：

```json
{"type":"agent_result","taskId":"task_1","success":true,"steps":["完成"],"output":"你好","timestamp":1800000000000,"e2eRef":{"deviceId":"dev_testdevice0001","seq":7,"cmdId":"cmd_test_vector_0001"}}
```

- 待签名 CJSON（`h` + `m`）：

```
{"h":{"bkid":"24f6ed6acbfe1009","seq":1,"ts":1800000000500,"v":1},"m":{"e2eRef":{"cmdId":"cmd_test_vector_0001","deviceId":"dev_testdevice0001","seq":7},"output":"你好","steps":["完成"],"success":true,"taskId":"task_1","timestamp":1800000000000,"type":"agent_result"}}
```

- 签名输入：`lxai-e2e/res/v1\n` + 上面这行
- `sig`（b64u）：`rbCSgcoFj_BmPPfOxKul2SgDlvhX4f2-08_5Ygx0nCfla_qUPKdEOtssbfi5A4q2Dg7yzQv4k8X92XWpzitoAQ`

---

## 12. 错误码总表

**桥接拒绝指令（`send_e2e_reject`，随结果消息 `code` 字段返回，App 验签 `bridgeMsg` 后读取）**

`E2E_REQUIRED`、`E2E_VERSION`、`E2E_UNKNOWN_BRIDGE_KEY`、`E2E_BAD_DEVICE`、`E2E_DEVICE_NOT_PAIRED`、`E2E_DEVICE_REVOKED`、`E2E_BAD_SEQ`、`E2E_BAD_TS`、`E2E_TS_FUTURE`、`E2E_TS_STALE`、`E2E_BAD_CMD`、`E2E_UNSUPPORTED_CMD`、`E2E_BAD_CMD_ID`、`E2E_BAD_SIG`、`E2E_SEQ_AHEAD`、`E2E_REPLAY`。

**中继拒绝（HTTP 426/400/403）**：`CLIENT_TOO_OLD`（缺 `e2e` / 缺 `e2ePair`）、`E2E_INVALID`（信封结构错，`e2e` 字段给细码）、`BRIDGE_TOO_OLD`、`BRIDGE_E2E_INVALID`、`E2E_PAIR_*`（见 §5.6）。

**旧版提示文案**：中继与桥接均返回中文可读 `error`；App 直接展示或映射为本地提示。

---

## 13. 测试与自检命令

```powershell
# 桥接（Python 标准库 Ed25519 / 规范化 JSON / 配对 / 防重放 / SignedWS）：
python scripts/test_e2e_bridge.py          # 95 passed
python -m py_compile lxai_bridge.py

# 中继（纯函数 + 跨语言向量 + 路由接线检查，不启动真实服务）：
node scripts/test_e2e_relay.mjs            # 76 passed
npx tsc --noEmit                           # 0 errors

# 插件（本地 /v1 共享密钥）语法：
node --check "C:\Users\lx\.dsh\user-plugins-group\plugins\dsh-app-bridge\lib\index.js"
```

桥接脚本两份必须同步：`lxai_bridge.py` ↔ `flutter_app/assets/scripts/lxai_bridge.py`（内容一致）。

---

## 14. 已知边界 / 未覆盖项（如实记录）

1. **中继存储数据不在 E2E 范围**：消息表、设置、DSH 会话目录、音乐/文件等仍由中继明文持有；中继失陷可篡改这些数据。本协议只保证「中继不能伪造/篡改 App↔桥接 的指令、结果与实时事件」。
2. **普通模式对话**（非 Agent 模式）由中继调用 LLM 生成，不属于桥接输出，不签名。
3. **轮询（polling）通道**：桥接的 HTTP 长轮询兜底也走同一套验签/签名；但中继 `/api/agent/poll` 返回的排队指令依赖 App 的 `e2e` 已在队列里（中继 attach 后入队）。轮询模式下 `waiting_question`/`approval_requested` 经 `/api/agent/waiting-question`、`/api/agent/approval-event` 转发，已签名。
4. **`e2e_list_devices` / `e2e_revoke_device` 签名指令**：桥接已支持（WS 命令），但中继暂无对应 HTTP 转发路由；当前设备管理用本机 CLI（`--list-e2e-devices` / `--revoke-e2e-device`）。如需 App 内管理，可后续加一个通用的 `/api/agent/e2e-command` 转发（验身份 + token 归属 + 透传 e2e）。
5. **`--token` 模式二维码含 `agentToken`**：沿用原有行为（只在本机终端/日志展示）；若认为不必要，可在后续改为不带 `agentToken`（App 用已保存的 harnessToken 调 `/api/bridge/e2e-pair`）。
6. **时间依赖**：`ts` 窗口 ±5 分钟，App 需使用校准后的时间（已有服务器时间校准能力）；设备时钟严重偏差会被 `E2E_TS_*` 拒绝。
7. **设备 `seq` 状态丢失**（如清除 App 数据/换机）：旧 `deviceId` 不再可用；重新配对会生成/复用设备密钥（若同 deviceId 同公钥，桥接保留 `lastSeq`，App 需重新从桥接不知道的旧值继续 → 实际做法：清除 App 数据时也换新 `deviceId` 或重新配对时换新密钥，桥接会重置该设备 `lastSeq=0`）。文档约定：**App 重新配对且无法保证 `seq` 大于桥接记录的 `lastSeq` 时，必须生成新的设备密钥（或新 `deviceId`）**，桥接会按「同 deviceId 换公钥」重置 `lastSeq`。
8. **桥接 `devices.json` / `bridge_key.json` 未加密**：依赖本机用户目录权限（与 DSH 宿主凭据同一安全假设）；不随中继/仓库分发。
