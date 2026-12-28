# #69 文件互传 · 中继接口文档（App 端对接用）

> 服务端实现：`server.ts`（`file_transfers` 表 + `registerFileTransferRoutes`）。  
> 定位：独立功能（类 QQ「我的电脑」）——**不经过模型、不进聊天消息列表、不发给 agent**；文件本体存服务器，记录与文件同生共死（删记录同步删文件）。

## 1. 基础约定

| 项 | 值 |
| --- | --- |
| 路径前缀 | `/api/files/transfers` |
| 身份头 | `x-user-id: <账号名>`、`x-client-session-id: <登录时服务端签发的槽位 UUID>`、`x-device-type: mobile \| desktop` |
| 鉴权 | 全部接口走 `verifyUserIdentity`（与聊天/音乐同一套）。**userId 只是声明身份，真正凭证是 `x-client-session-id`**；body/query 里的 `userId` 仅在没带头时作声明用，永远必须与槽位匹配 |
| 鉴权失败 | 缺身份/缺凭证 → `403 {error, code}`；凭证失效/槽位不匹配 → `401 {error:"FORCE_LOGOUT", code:"SESSION_INVALID", kickedSessionId, canTakeover}`（按 AGENTS §12，App 走重登流程） |
| 跨账号访问 | 一律 `404`（不确认资源是否存在） |
| 错误响应 | `{ "error": "中文说明", "code": "MACHINE_CODE", ... }` |
| 常量 | 单文件上限 `10 GB = 10737418240` 字节；分片大小 `chunkSize = 8 MiB = 8388608` 字节（服务端写死，以 init 返回为准） |
| 记录 ID | `transferId === uploadId`，32 位小写 hex（随机） |
| 状态 | `uploading`（上传中，**不能下载**）→ `ready`（合并完成，可下载） |
| 保留期 | 90 天（与聊天媒体共用口径：`FILE_TRANSFER_RETENTION_DAYS` → 未设置跟 `MEDIA_RETENTION_DAYS` → 默认 90；`0` = 永久）。到期清理**同时删记录+物理文件** |
| 未完成上传 | 7 天未完成自动作废（删临时分片 + 记录）；想续传请在此前完成 |
| 服务端存储（仅供参考） | 正式文件 `messages_data/file_transfers/<userId>/<storedName>`（随机 hex，与原始文件名无关）；临时分片 `messages_data/file_transfers/.tmp/<uploadId>/<index>.part` |

分片规则（**必须严格**）：

- 总片数 `totalChunks = ceil(size / chunkSize)`，序号从 `0` 开始。
- 第 `i` 片（`i < totalChunks - 1`）必须正好 `chunkSize` 字节；最后一片必须正好 `size - (totalChunks - 1) * chunkSize` 字节（`1..chunkSize`）。
- 分片请求 `Content-Type: application/octet-stream`，请求体是**原始二进制**（不是 JSON/base64/multipart）。`Content-Length` 必须等于该片预期字节数（不传则按流式实际字节数校验，同样必须正好相等）。
- 重传同一 `index` 幂等覆盖（先写临时名再 rename）；写坏/超长不会污染已收分片。
- 建议客户端**并发上传分片**（例如 2~3 并发），全部成功后调 `complete`。App 端读文件请流式分片（不要整份读进内存；10GB 文件整份读会 OOM）。

## 2. 接口

### 2.1 初始化上传 `POST /api/files/transfers/upload/init`

请求 JSON：

```json
{
  "fileName": "照片 2026-12-29.jpg",
  "size": 123456789,
  "mime": "image/jpeg",
  "sha256": "可选，64 位 hex（大小写不敏感，服务端存小写）",
  "sourceDevice": "可选，如 V60 / Windows，≤64 字符"
}
```

- `fileName` 只用于展示与下载头：服务端只取最后一段（`/` 与 `\` 都当分隔符）、去控制字符、限 200 字符；清洗后为空/`..` 返回 400。**永远不会用文件名拼存储路径**。
- `mime` 只认 `type/subtype`（参数会剥掉），非法回落 `application/octet-stream`。
- `size` 必须是 `1 .. 10737418240` 的整数。

响应 `200`：

```json
{
  "ok": true,
  "uploadId": "32位hex",
  "transferId": "32位hex（与 uploadId 相同）",
  "chunkSize": 8388608,
  "totalChunks": 15,
  "fileName": "照片 2026-12-29.jpg",
  "size": 123456789,
  "mime": "image/jpeg",
  "sha256": null,
  "status": "uploading",
  "createdAt": 1798400000000
}
```

错误：`400 INVALID_FILE_NAME / INVALID_SIZE / INVALID_SHA256`；`413 FILE_TOO_LARGE`（>10GB，带 `maxBytes`）；`507 INSUFFICIENT_STORAGE`（磁盘剩余不够）。

### 2.2 上传分片 `PUT /api/files/transfers/upload/:uploadId/chunk/:index`

- 请求头：身份头 + `Content-Type: application/octet-stream`（`Content-Length` 建议显式给）。
- 请求体：该片原始字节。
- 响应 `200`：

```json
{
  "ok": true,
  "uploadId": "…",
  "index": 0,
  "bytesReceived": 8388608,
  "receivedChunks": 3,
  "totalChunks": 15,
  "complete": false
}
```

- 幂等：同一 `index` 重传直接覆盖（返回 200）。
- 错误：`400 BAD_CHUNK_REQUEST / CHUNK_INDEX_OUT_OF_RANGE / CHUNK_SIZE_MISMATCH / BAD_CONTENT_LENGTH`；`404 UPLOAD_NOT_FOUND`（不存在或不属于本人）；`409 UPLOAD_NOT_ACTIVE`（已 ready）；`409 COMPLETE_IN_PROGRESS`（正在合并）；`413 CHUNK_TOO_LARGE`（Content-Length 或实际流超过该片预期字节）；`415 BAD_CONTENT_TYPE`；`500 CHUNK_WRITE_FAILED`。
- 客户端中途断线：服务端丢弃半截临时文件，**已成功返回 200 的分片不受影响**；重连后从 `GET upload/:uploadId` 拿缺失列表继续。

### 2.3 查询上传状态（断点续传）`GET /api/files/transfers/upload/:uploadId`

响应 `200`（`status = uploading`）：

```json
{
  "ok": true,
  "uploadId": "…",
  "transferId": "…",
  "fileName": "…",
  "size": 123456789,
  "mime": "image/jpeg",
  "sha256": null,
  "status": "uploading",
  "chunkSize": 8388608,
  "totalChunks": 15,
  "createdAt": 1798400000000,
  "uploadedAt": null,
  "receivedChunks": [0, 1, 2],
  "missingChunks": [3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14],
  "corruptChunks": [],
  "receivedBytes": 25165824
}
```

- `receivedChunks`：已在服务端、且字节数正好符合预期的分片；`missingChunks`：还没收/损坏需要重传的分片（`corruptChunks` 是其中大小不符的，重传即覆盖）。
- `status = ready` 时：`receivedChunks: []`、`missingChunks: []`、`receivedBytes: size`（临时分片已清）。
- 错误：`404 UPLOAD_NOT_FOUND`（不存在/不属于本人）。

### 2.4 完成上传 `POST /api/files/transfers/upload/:uploadId/complete`

请求体可空 `{}`（需带身份头）。

服务端流程：校验分片齐全 → 流式顺序合并（不整份读内存，边写边算 sha256）→ 校验总大小与 `sha256`（若 init 提供）→ 原子 rename 到正式文件 → 记录置 `ready` → 清临时分片 → 广播 `completed`。

响应 `200`：

```json
{
  "ok": true,
  "transfer": {
    "id": "…",
    "fileName": "照片 2026-12-29.jpg",
    "size": 123456789,
    "mime": "image/jpeg",
    "status": "ready",
    "sha256": "64位hex（未在 init 提供时也会由服务端计算并落库）",
    "sourceDevice": "V60",
    "createdAt": 1798400000000,
    "uploadedAt": 1798400005000,
    "downloadUrl": "/api/files/transfers/<id>/download"
  }
}
```

- 幂等：已 `ready` 且文件在 → `200 { ok:true, alreadyReady:true, transfer }`。
- 错误：
  - `409 INCOMPLETE_UPLOAD`（带 `missingChunks` / `corruptChunks` / `totalChunks`）；
  - `409 COMPLETE_IN_PROGRESS` / `409 UPLOAD_IN_PROGRESS`（有分片还在写，稍后重试）；
  - `422 SHA256_MISMATCH`（带 `expectedSha256` / `actualSha256`；**分片保留、记录仍 uploading**，重传损坏分片后可再次 `complete`）；
  - `400 SIZE_MISMATCH`；`507 INSUFFICIENT_STORAGE`；`410 FILE_GONE`（记录已 ready 但文件丢失）；`404 UPLOAD_NOT_FOUND`；`500 COMPLETE_FAILED`。

### 2.5 列表 `GET /api/files/transfers?limit=50&before=<nextBefore>`

- 按 `created_at DESC, id DESC` 排序；包含 `uploading` 与 `ready` 两种记录（上传中的可据此恢复进度）。
- `limit` 默认 50，范围 1..200。`before` 传上一页返回的 `nextBefore`（不透明字符串 `<createdAt>_<id>`，不要自己拼）。

响应 `200`：

```json
{
  "ok": true,
  "transfers": [
    {
      "id": "…",
      "fileName": "…",
      "size": 123456789,
      "mime": "image/jpeg",
      "status": "ready",
      "sha256": "…",
      "sourceDevice": "V60",
      "createdAt": 1798400000000,
      "uploadedAt": 1798400005000,
      "downloadUrl": "/api/files/transfers/<id>/download"
    }
  ],
  "hasMore": false,
  "nextBefore": null,
  "retentionDays": 90,
  "maxFileSize": 10737418240,
  "chunkSize": 8388608
}
```

- `downloadUrl` 仅在 `status === "ready"` 时非空（相对路径，App 拼服务器地址并带身份头请求）。
- `400 BAD_CURSOR`（`before` 格式不对）。

### 2.6 流式下载 `GET /api/files/transfers/:id/download`

- 必须带身份头（`x-user-id` + `x-client-session-id`，与其它接口相同；不支持把凭证放 URL）。
- 成功：`200`，响应头：
  - `Content-Type: <mime>`
  - `Content-Length: <size>`
  - `Accept-Ranges: bytes`
  - `ETag: "ft-<id>-<size>"`
  - `Content-Disposition: attachment; filename="<ASCII 兜底>"; filename*=UTF-8''<RFC 5987 编码的原始名>`
  - `Cache-Control: private, no-store`
- 断点续传：支持单段 `Range`：
  - `Range: bytes=start-end` / `bytes=start-` / `bytes=-suffix` → `206` + `Content-Range: bytes start-end/total` + `Content-Length`；
  - 不可满足 → `416` + `Content-Range: bytes */total`；
  - 多段 Range 不支持 → `416`。
  - 支持 `HEAD`（只回头部）。
- 错误：`404 NOT_FOUND`（不存在/不属于本人）；`409 NOT_READY`（还在上传中）；`410 FILE_GONE`（记录在、物理文件没了）。

### 2.7 删除单条 `DELETE /api/files/transfers/:id`

- 先删物理文件（ready 的正式文件，或 uploading 的临时分片目录），再删库行；文件删失败会保留记录并回 `500 DELETE_FAILED`，可重试。
- 响应 `200 { "ok": true, "deleted": "<id>" }`；不存在/不属于本人 → `404 NOT_FOUND`。
- 广播 `deleted`。

### 2.8 清空本人全部 `DELETE /api/files/transfers`

- 逐条先删物理文件再删记录；有失败 → `500 PARTIAL_DELETE`（带 `deleted` / `failed`，失败的记录保留可重试）；全部成功 → `200 { "ok": true, "deleted": N }`。
- 有删除时广播 `cleared`。

## 3. 广播事件（`/ws/app`）

记录变化时服务端通过 `io.to("user_<userId>")` 发出事件，经既有包装层镜像到 App 的 `/ws/app` 推送通道（该账号所有在线设备）：

```json
{
  "event": "file_transfers_updated",
  "data": {
    "action": "created | completed | deleted | cleared",
    "transferId": "（created/completed/deleted 时带）",
    "status": "uploading | ready（created/completed 时带）",
    "deleted": 3,
    "at": 1798400005000
  },
  "at": 1798400005000
}
```

- **事件里不带文件内容/路径**，App 收到后重新 `GET /api/files/transfers` 刷新列表即可（上传进度仍走 `GET upload/:uploadId`）。
- 断线期间收不到广播也没关系：App 回前台/重连后拉一次列表即可收敛（无删除墓碑，列表以服务端为准）。

## 4. 示例流程（App 上传 → 下载）

```text
1) POST /api/files/transfers/upload/init
   { fileName, size, mime, sha256?, sourceDevice? }
   → { uploadId, transferId, chunkSize=8388608, totalChunks }

2) 循环 i = 0..totalChunks-1（可并发 2~3 个）：
   PUT /api/files/transfers/upload/{uploadId}/chunk/{i}
   Content-Type: application/octet-stream
   Body: 文件的第 i 段字节（长度必须 = 预期值）
   → 200 { receivedChunks, complete }
   失败/断网 → 稍后 GET /api/files/transfers/upload/{uploadId}
              拿 missingChunks 只补缺的（已收的不要重传）

3) POST /api/files/transfers/upload/{uploadId}/complete  {}
   → 200 { transfer: { status:"ready", sha256, uploadedAt, downloadUrl } }
   若 422 SHA256_MISMATCH：按 missing/corrupt 重传坏片后重试 complete

4) 另一台设备：GET /api/files/transfers → 看到记录 → 下载：
   GET /api/files/transfers/{id}/download      （带身份头；可带 Range: bytes=已下载字节-）
   → 200/206 流式写本地文件；断网后带 Range 续传

5) 删除：DELETE /api/files/transfers/{id}     （服务端同时删记录+物理文件）
```

## 5. 错误码速查

| HTTP | code | 含义 |
| --- | --- | --- |
| 400 | `INVALID_FILE_NAME` / `INVALID_SIZE` / `INVALID_SHA256` | init 参数不合法 |
| 400 | `BAD_CHUNK_REQUEST` / `CHUNK_INDEX_OUT_OF_RANGE` / `CHUNK_SIZE_MISMATCH` / `BAD_CONTENT_LENGTH` | 分片请求不合法 |
| 400 | `BAD_CURSOR` / `SIZE_MISMATCH` | 列表游标错 / 合并大小不一致 |
| 401 | `FORCE_LOGOUT` + `SESSION_INVALID` | 登录凭证失效，走重登流程 |
| 403 | `IDENTITY_REQUIRED` / `SESSION_ID_REQUIRED` / `IDENTITY_MISMATCH` | 缺身份/缺凭证/身份不一致 |
| 404 | `UPLOAD_NOT_FOUND` / `NOT_FOUND` | 不存在或不属于本人 |
| 409 | `UPLOAD_NOT_ACTIVE` / `COMPLETE_IN_PROGRESS` / `UPLOAD_IN_PROGRESS` / `INCOMPLETE_UPLOAD` / `NOT_READY` | 状态冲突（按 code 提示重试/补片） |
| 410 | `FILE_GONE` | 记录在但物理文件没了（清理/磁盘事故） |
| 413 | `FILE_TOO_LARGE` / `CHUNK_TOO_LARGE` | 超 10GB / 单片超预期 |
| 415 | `BAD_CONTENT_TYPE` | 分片必须 `application/octet-stream` |
| 422 | `SHA256_MISMATCH` | 合并后 sha256 与 init 提供的不一致 |
| 507 | `INSUFFICIENT_STORAGE` | 服务器磁盘不足 |
| 500 | `INIT_FAILED` / `CHUNK_WRITE_FAILED` / `STATUS_FAILED` / `COMPLETE_FAILED` / `DELETE_FAILED` / `CLEAR_FAILED` / `PARTIAL_DELETE` / `LIST_FAILED` | 服务端错误，可重试 |

## 6. App 端实现注意

- **下载/上传都不要整份读进内存**（10GB 文件）：上传按 `chunkSize` 从文件流读一片发一片；下载用流式写文件并支持 `Range` 续传（记录已写字节数，重试时带 `Range: bytes=<已写>-`）。
- 下载、上传分片、列表等所有请求都要带 `x-user-id` + `x-client-session-id`（+ `x-device-type`）；不要用 URL 里塞 userId 当身份。
- 文件名只做展示：保存到本地前请按目标平台（Windows 禁用 `\ / : * ? " < > |` 等）自行清洗；服务端下发的是清洗后的原始名（已去路径与控制字符）。
- 上传中的记录在列表里 `status: "uploading"`、`downloadUrl: null`；App 可用 `id` 作为 `uploadId` 调 `GET /api/files/transfers/upload/:uploadId` 续传，或 `DELETE /api/files/transfers/:id` 放弃。
- 保留期到期由服务端巡检自动删（记录+文件）；App 列表每 90 天口径展示即可，`retentionDays` 由列表接口下发。
- 账号注销时服务端会清理该账号的 `file_transfers` 记录与整个账号目录（先删文件再删记录）。
