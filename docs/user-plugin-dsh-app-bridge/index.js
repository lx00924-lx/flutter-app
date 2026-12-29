/**
 * lxai-app-bridge —— 本地 Agent 宿主的 HTTP 接口插件（LxAI App 远程桥接专用）
 *
 * 背景：LxAI 的电脑端桥接脚本是一个「云端调度 ⇄ 本地 Agent 宿主」的反向桥接客户端，
 * 它会按顺序探测一组 REST 端点；宿主官方并没有这些端点 —— 本插件把它们补齐，
 * 且**不修改宿主的任何官方文件**（只在运行时注册路由、读取宿主对外暴露的服务）。
 *
 * 提供的接口（全部相对宿主 web 服务根地址，例如 http://127.0.0.1:3080）：
 *
 *   GET    /health                          存活 + 端点清单
 *   GET    /v1/models                       模型列表（含推理档位）
 *   GET    /v1/sessions                     会话列表（含标题、工作区、**真实模型档位与权限预设**）
 *   GET    /v1/session/state?sessionId=     单个会话真实生效的 {permission, provider, model, reasoningEffort}
 *   POST   /v1/sessions                     新建会话
 *   PATCH  /v1/sessions/:id                 重命名
 *   DELETE /v1/sessions/:id                 归档
 *   POST   /v1/sessions/:id/abort           中止当前轮次
 *   POST   /v1/sessions/:id/approve         答复挂起的审批
 *   POST   /v1/agent/prompt                 跑一轮，同步返回最终文本
 *   POST   /v1/agent/prompt/stream          跑一轮，SSE 流式返回（App 主用）
 *   POST   /v1/agent/abort                  中止（`{sessionId}`）
 *   POST   /v1/agent/approve                答复审批（`{approvalId, action}`）
 *   GET    /v1/plugins                      已装插件清单（走 profile 判定，复用「用户插件」逻辑）
 *   GET    /v1/user-questions/pending       挂起中的选择框（桥接 1s 轮询，用于转发给 App）
 *   GET    /v1/agent/approvals/pending      挂起中的审批（桥接 1s 轮询，含 reason；与选择框同机制）
 *   POST   /v1/user-questions/answer        答复选择框（`{questionId, answers}`）
 *   POST   /v1/user-questions/decline       放弃在 App 上回答（`{questionId}`）→ 交回电脑端界面
 *
 * SSE 事件名与字段按 LxAI 桥接脚本的解析实现对齐：
 *   reasoning{content} / content{content} / tool_start{id,tool,input} / tool_end{id,tool,output,status}
 *   waiting_approval{approvalId,tool} / approval_resolved{approvalId,outcome} / done{sessionId,status,title?} / error{message}
 *
 * ⚠️ 这些路由注册为 DSH WebServer 的受保护路由（auth: 'required'），由 DSH 自身的
 * 会话鉴权（签名 Cookie / API 凭据）与 Host/Origin 信任栅栏放行，并在处理器里只接受
 * owner Peer；桥接用宿主会话密钥自签 Cookie 访问。不要把宿主 web 服务绑定到 0.0.0.0
 * 或加入 --trusted-host 后暴露到局域网。
 *
 * License: Apache-2.0（见 LICENSE / NOTICE）
 * 可自由使用、修改、分发（含闭源与商业用途），需保留版权与许可声明；不授予任何商标权。
 *
 * @module lxai-app-bridge
 */

import { randomUUID } from 'node:crypto'

/** 插件名。 */
export const name = 'app-bridge'

/** 需要的服务（其余按需 ctx.get，缺失时优雅降级）。 */
export const inject = ['loader', 'webServer']

/** 模型目录缓存时长。 */
const CATALOG_TTL_MS = 30_000
/** 历史页读取条数。 */
const HISTORY_PAGE = 500
/** SSE 空闲心跳间隔。 */
const HEARTBEAT_MS = 5_000
/** 短操作默认上限（follow 订阅不套总超时；bridge 侧另有 600s 读超时）。 */
const TURN_TIMEOUT_MS = 600_000
/**
 * 「等久了」提示阈值：App 在线时，问题/审批等了这么久还没答复，就把它标成
 * `state: 'waiting'`（卡片上提示"已等待较久"）。
 *
 * ⚠️ 注意这里**不再结束本轮、也不返回空答复**。
 * 上一版在到期时返回空答复，等于告诉宿主"用户没答，你继续" —— 主模型于是接着
 * 说话（用户实测看到"超时后主聊天 API 也回复了"）。现在改为：继续挂着等，
 * 只有到 PARK_MAX_MS 才真正中止这一轮，期间模型不会说话。
 */
const WAIT_NOTICE_MS = 300_000
/** 审批同上。 */
const APPROVAL_WAIT_NOTICE_MS = 300_000
/**
 * 挂起硬上限（24 小时）：到点强制中止这一轮（**不交给模型**），并把待办转成
 * `state: 'orphaned'`——卡片继续留在 App/电脑端，用户答复时走「续跑」。
 *
 * 为什么不无限等：没人答的问题会把那个会话一直占住（宿主一轮对话一次），
 * 24 小时足够覆盖"隔天才想起来"，再久就该收场了。用户也可以随时在 App 上
 * 点「停止」立刻结束这一轮。
 */
const PARK_MAX_MS = 24 * 60 * 60 * 1000
/**
 * 延后（已中止）待答项保留时长：24 小时，人隔天回来仍能看到并答复（走续跑）。
 */
const DEFERRED_TTL_MS = 24 * 60 * 60 * 1000
/** 桥接轮询心跳窗口：这段时间内来轮询过，才认为「App 侧在线、可以接管」。 */
const QUESTION_ARM_MS = 15_000
/**
 * 审批的接管窗口（同上，但审批由桥接轮询 `/v1/agent/approvals/pending` 维持心跳）。
 *
 * 为什么要判断：审批是无条件 claim 的话，手机不在线时两边都看不到（插件挂 30 分钟
 * 才超时，电脑前的人以为死机了）。只有 App 通路真的在轮询时才接管。
 */
const APPROVAL_ARM_MS = 15_000
/** 会话读写用的共享取消信号：宿主的服务要求显式传入 signal。 */
const turnSignal = () => AbortSignal.timeout(TURN_TIMEOUT_MS)

const CORS_HEADERS = {
  'access-control-allow-origin': '*',
  'access-control-allow-methods': 'GET, POST, PATCH, DELETE, OPTIONS',
  'access-control-allow-headers': 'Content-Type, Authorization',
  'access-control-max-age': '86400',
}

//#region 小工具

/** JSON 响应。 */
function json(status, body) {
  return new Response(JSON.stringify(body), {
    status,
    headers: { 'content-type': 'application/json; charset=utf-8', 'cache-control': 'no-store', ...CORS_HEADERS },
  })
}

/** 从任意形状里取 sessionId。 */
function readSessionId(value) {
  if (typeof value !== 'string') return undefined
  const trimmed = value.trim()
  return trimmed.length === 0 ? undefined : trimmed
}

/** 终态判断：把各种成功/失败形状归一。 */
function isOk(value) {
  if (value === null || typeof value !== 'object') return false
  if (value.ok === false) return false
  return true
}
//#endregion

export function apply(ctx) {
  const webServer = ctx.webServer
  if (webServer?.register === undefined) {
    ctx.logger?.warn?.('[app-bridge] 没有 webServer，接口未挂载')
    return
  }

  // 这些服务在自己的 fiber 激活前取不到（ctx.get 只看 active 的提供方），
  // 而本插件挂载得比它们早 —— 所以每次用到时现取，不要缓存成常量。
  const sessions = () => ctx.get('sessionController')
  const workspaces = () => ctx.get('workspaceController')
  const loader = ctx.loader

  /** 模型目录缓存。 */
  let catalogCache
  /** 会话标题缓存：sessionId → 标题。 */
  const titleCache = new Map()
  /** 挂起中的审批：approvalId → {sessionId, tool, reason, settle} */
  const pendingApprovals = new Map()
  /**
   * 延后待答（阻塞窗口到期后仍想被答复的项）：id → 条目。
   *
   * 与 pending* 的区别：这里的东西**不再阻塞任何一轮对话**（本轮已经结束了），
   * 只是"还欠用户一个决定"。App / 电脑端仍会看到卡片，答复时走续跑：
   * App 侧生成一条结构化消息重新起一轮，把原来的问题/申请和用户的决定带进去。
   */
  const deferredQuestions = new Map()
  const deferredApprovals = new Map()

  /** 把到期的选择框转进延后清单（保留原问题内容，供晚点答复与续跑）。 */
  function deferQuestion(entry) {
    deferredQuestions.set(entry.questionId, {
      questionId: entry.questionId,
      sessionId: entry.sessionId,
      questions: entry.questions,
      createdAt: entry.createdAt,
      deferredAt: Date.now(),
    })
    pruneDeferred()
  }

  /** 把到期的审批转进延后清单。 */
  function deferApproval(entry) {
    deferredApprovals.set(entry.approvalId, {
      approvalId: entry.approvalId,
      sessionId: entry.sessionId,
      tool: entry.tool,
      reason: entry.reason ?? '',
      createdAt: entry.createdAt,
      deferredAt: Date.now(),
    })
    pruneDeferred()
  }

  /** 延后项超过 24 小时就丢掉（人隔天回来仍能看到，再久就不留了）。 */
  function pruneDeferred() {
    const now = Date.now()
    for (const [id, item] of deferredQuestions) {
      if (now - item.deferredAt > DEFERRED_TTL_MS) deferredQuestions.delete(id)
    }
    for (const [id, item] of deferredApprovals) {
      if (now - item.deferredAt > DEFERRED_TTL_MS) deferredApprovals.delete(id)
    }
  }
  /** 挂起中的选择框：questionId → {sessionId, questions, settle, timer, createdAt} */
  const pendingQuestions = new Map()
  /** 桥接最近一次来轮询选择框的时间戳（用于判定 App 侧是否在线）。 */
  let lastQuestionPollAt = 0
  /** 桥接最近一次来轮询审批的时间戳（同上，审批与选择框各自独立计时）。 */
  let lastApprovalPollAt = 0

  /**
   * 按 sessionId 拿到 **会话对象**（不是 API 层的 sessionId 字符串）。
   *
   * 为什么需要：切换权限预设要用 `permissionPresets.apply(session, …)`，它内部会
   * `session.append('permission/preset', …)` —— 必须是真的会话对象。API 层的
   * sessionController 只吃 sessionId，拿不到它，所以这里走内部的 sessions 服务。
   */
  async function resolveSessionObject(sessionId) {
    const service = ctx.get('sessions')
    if (service === undefined) return undefined
    for (const method of ['get', 'resolve']) {
      if (typeof service[method] !== 'function') continue
      try {
        const found = await service[method](sessionId)
        if (found?.append !== undefined || found?.id === sessionId) return found
      } catch {
        /* 换下一个方法试 */
      }
    }
    if (typeof service.list === 'function') {
      try {
        for (const session of service.list()) {
          if (session?.id === sessionId) return session
        }
      } catch {
        /* 忽略：交给调用方报"会话不在活动列表" */
      }
    }
    return undefined
  }

  /** 找出该会话当前活跃的 agent（有它才能改"正在跑的这一轮"的审批策略）。 */
  function findLiveAgentForSession(sessionId) {
    const agents = ctx.get('agents')
    if (agents === undefined) return undefined
    const pool = []
    try {
      if (typeof agents.roots === 'function') pool.push(...agents.roots())
    } catch {
      /* 忽略 */
    }
    try {
      if (typeof agents.list === 'function') pool.push(...agents.list())
    } catch {
      /* 忽略 */
    }
    for (const agent of pool) {
      if (agent?.session?.id === sessionId) return agent
    }
    return undefined
  }

  /**
   * 真正切换某个会话的权限预设（= 宿主内置 `/permission` 命令的同一条路径）。
   *
   * 为什么抽成一个函数：**两处**调用点以前都靠"排一条 `/permission <preset>` 文本"，
   * 以为宿主会把它当命令执行 —— 实际只是一条普通用户消息。表现就是：用户每次从
   * 手机发消息，会话里都会多一条 `/permission xxx` 垃圾（和正文同一秒进同一个 turn，
   * 在 GUI 队列里看着像"成对消息"），而权限预设从未真正改变。现在两处统一走这里。
   *
   * @returns `{ ok, current, live, reason }`——ok 为 false 时 reason 说明原因
   */
  async function switchSessionPermission(sessionId, preset) {
    const service = ctx.get('permissionPresets')
    if (typeof service?.apply !== 'function') {
      return { ok: false, reason: 'permissionPresets.apply 不可用：宿主版本过旧或插件未加载' }
    }
    const names = Array.isArray(service.names) ? service.names : []
    if (names.length > 0 && !names.includes(preset)) {
      return { ok: false, reason: `未知权限预设 "${preset}"（可用：${names.join(', ')}）` }
    }
    const session = await resolveSessionObject(sessionId)
    if (session === undefined) {
      return { ok: false, reason: `会话 ${sessionId} 不在活动列表里，无法即时切换` }
    }
    const agent = findLiveAgentForSession(sessionId)
    if (agent !== undefined && typeof ctx.get('approval')?.setPolicy === 'function') {
      // 会话正在跑：连"当前这轮"的审批策略一起改（内置命令用的是同一个实时写法）
      service.apply(session, preset, (policy) => ctx.get('approval').setPolicy(agent, policy))
    } else {
      // 没有活跃 agent：写持久化事实 + 会话级开关，下一轮生效
      service.set(session, preset)
    }
    const current = typeof service.current === 'function' ? service.current(session) : undefined
    return {
      ok: current === undefined ? true : current === preset,
      current,
      live: agent !== undefined,
    }
  }

  //#region 数据读取

  /**
   * 读模型目录（带短缓存）。
   *
   * 2026-12-15（DSH 0.3.0 升级后修）：0.3.0 把模型目录从
   * `sessionController.modelCatalog()` 搬到了 settings-controller 的
   * `modelController.catalog()`（Remote 命名空间 models）。旧方法在 0.3.0 里
   * 已经没有了 —— 以前这里 throw 被 catch，目录恒空 → App 模型下拉没有任何模型，
   * 切「思考深度」时 providerOf() 也解析不出 provider，宿主 selectModel 回
   * 400 "Select an available model before sending a message."。
   * 优先走 0.3.0 的 modelController，保留旧方法兜底（0.2.x 还能用）。
   */
  async function catalog() {
    const now = Date.now()
    if (catalogCache !== undefined && now - catalogCache.at < CATALOG_TTL_MS) return catalogCache.value
    try {
      const modelController = ctx.get('modelController')
      let value
      if (typeof modelController?.catalog === 'function') {
        value = await modelController.catalog()
      } else if (sessions() !== undefined && typeof sessions().modelCatalog === 'function') {
        value = await sessions().modelCatalog()
      } else {
        return { groups: [], failures: [], default: undefined }
      }
      catalogCache = { at: now, value }
      return value
    } catch (error) {
      ctx.logger?.warn?.(`[app-bridge] 模型目录读取失败: ${String(error?.message ?? error)}`)
      return { groups: [], failures: [], default: undefined }
    }
  }

  /** 找某个模型 id 属于哪个 provider。 */
  async function providerOf(modelId) {
    const value = await catalog()
    for (const group of value.groups ?? []) {
      for (const model of group.models ?? []) if (model.id === modelId) return group.id
    }
    return value.default?.provider
  }

  /**
   * 展示名归一化：宿主目录里的模型名带厂商前缀（`DeepSeek-V4-Flash`），
   * 而 App 下拉只需要「V4-Flash」这种版本标签，和中继内置的回退目录保持一致。
   *
   * 只动**展示名**：`model.id`（`deepseek-v4-flash` 之类）是调用宿主时必须原样
   * 回传的接口真值，一个字都不能改，否则 selectModel 必然失败。
   * 前缀表只收 DeepSeek：其他厂商的名字（GPT-4o / Claude-3.5）去掉前缀反而语义不明。
   */
  const VENDOR_PREFIX = /^deepseek[-_\s]+/i
  function displayModelName(model) {
    const raw = typeof model.name === 'string' && model.name.length > 0 ? model.name : model.id
    if (typeof raw !== 'string') return raw
    const stripped = raw.replace(VENDOR_PREFIX, '')
    return stripped.length > 0 ? stripped : raw
  }

  /** /v1/models 的载荷：把 provider 分组拍平成模型数组（bridge 直接透传给 App）。 */
  async function modelsPayload() {
    const value = await catalog()
    const models = []
    for (const group of value.groups ?? []) {
      for (const model of group.models ?? []) {
        models.push({
          id: model.id,
          name: displayModelName(model),
          provider: group.id,
          ...(model.description === undefined ? {} : { description: model.description }),
          ...(model.reasoning === undefined ? {} : {
            reasoningEfforts: (model.reasoning.efforts ?? []).map((effort) => effort.id),
            defaultEffort: model.reasoning.defaultEffort,
          }),
        })
      }
    }
    return {
      models,
      providers: (value.groups ?? []).map((group) => ({ id: group.id, name: group.name, count: (group.models ?? []).length })),
      failures: value.failures ?? [],
      default: value.default ?? null,
    }
  }

  /**
   * 取会话标题。宿主的标题是**投影值**（`session.list` 的
   * `projections.values.title`），所以先直接吃投影；投影缺失时才退回翻日志里的
   * `session/title` 事件或第一条用户消息。
   */
  async function titleOf(sessionId, projected) {
    if (typeof projected === 'string' && projected.length > 0) {
      titleCache.set(sessionId, projected)
      return projected
    }
    if (titleCache.has(sessionId)) return titleCache.get(sessionId)
    let title
    if (sessions() !== undefined) {
      try {
        const page = await sessions().page({ address: { kind: 'session', sessionId }, throughSeq: Number.MAX_SAFE_INTEGER, maxMessages: 60 }, turnSignal())
        for (const record of [...(page?.records ?? [])].reverse()) {
          const event = record?.event
          if (event?.type === 'session/title') {
            const candidate = event.data?.title ?? event.data?.name
            if (typeof candidate === 'string' && candidate.length > 0) { title = candidate; break }
          }
          if (event?.type === 'user/message' && title === undefined) {
            const text = firstText(event.data)
            if (text !== undefined) title = text.slice(0, 40)
          }
        }
      } catch {
        /* 读不到标题就用兜底 */
      }
    }
    if (title === undefined) title = `会话_${sessionId.slice(0, 6)}`
    titleCache.set(sessionId, title)
    return title
  }

  /** 从消息事件里抠出第一段文本。 */
  function firstText(data) {
    const blocks = data?.message?.content ?? data?.content
    if (!Array.isArray(blocks)) return undefined
    for (const block of blocks) {
      if (typeof block?.text === 'string' && block.text.trim().length > 0) return block.text.trim()
    }
    return undefined
  }

  /** 声明式工作区列表（有 workspaces() 就用它）。拿不到时返回空数组。 */
  async function declaredWorkspaces() {
    if (workspaces() !== undefined) {
      try {
        const value = await workspaces().list()
        const items = (value?.items ?? []).map((item) => ({
          id: item.workspaceId,
          name: item.title ?? item.path,
          title: item.title,
          path: item.path,
          sessions: (item.sessionIds ?? []).length,
        }))
        if (items.length > 0) return items
      } catch {
        /* 交给调用方从会话 cwd 归纳 */
      }
    }
    return []
  }

  /**
   * 工作区列表。
   *
   * 此前 workspaceController.list() 取不到时直接编一个名为 'agent-host' 的
   * 假工作区，用户会看到一个并不存在的目录名。改为：拿不到就**从会话的真实 cwd
   * 归纳**（会话列表本身是可用的），仍然拿不到才返回空数组，让 App 明确显示
   * "未取到目录"而不是展示假值。
   */
  async function workspacesPayload(sessionItems) {
    const declared = await declaredWorkspaces()
    if (declared.length > 0) return declared

    const seen = new Set()
    const derived = []
    for (const item of sessionItems ?? []) {
      const cwd = typeof item?.cwd === 'string' ? item.cwd.trim() : ''
      if (!cwd || seen.has(cwd)) continue
      seen.add(cwd)
      derived.push({ id: cwd, name: cwd, title: cwd })
    }
    return derived
  }

  /**
   * 从会话投影里读**真实生效**的模型档位与权限预设。
   *
   * 为什么需要：App 的 `agentModel / agentReasoningEffort / agentPermission` 此前
   * 只写不读 —— 首次启动时界面显示的是 App 自己存的旧值，和宿主会话里实际生效的
   * 档位对不上，而且下一条消息还会把旧值**推回** 宿主，把电脑端的设置覆盖掉。
   *
   * 这两个投影本来就随会话列表一起下发（宿主自己的 Web 端就是这么读的：
   * `modelSelection` 的视图是 `{lastUsed, next}`，`permissions` 的视图是
   * `{options, currentValue}`），直接透出去即可，不需要新接口。
   *
   * @param item - `session.list` 返回的会话摘要（含 `projections.values`）
   * @returns `{provider?, model?, reasoningEffort?, permission?}`；读不到的键直接不出现，
   *          让 App 保持原值，绝不拿空值覆盖用户设置
   */
  function sessionStateFields(item) {
    const fields = {}
    const selection = item?.projections?.values?.modelSelection
    // 视图是 {lastUsed, next}：next = 用户已选定但还没跑过的档位，也就是"下次请求会用"的档位
    const picked = selection?.next ?? selection?.lastUsed
    if (typeof picked?.provider === 'string' && picked.provider.length > 0) fields.provider = picked.provider
    if (typeof picked?.model === 'string' && picked.model.length > 0) fields.model = picked.model
    if (typeof picked?.reasoningEffort === 'string' && picked.reasoningEffort.length > 0) {
      fields.reasoningEffort = picked.reasoningEffort
    }
    const preset = item?.projections?.values?.permissions?.currentValue
    if (typeof preset === 'string' && preset.length > 0) fields.permission = preset
    return fields
  }

  /** /v1/sessions 的载荷。 */
  async function sessionsPayload() {
    const controller = sessions()
    const value = controller === undefined ? { items: [] } : await controller.list({}, turnSignal())
    const items = value?.items ?? []
    const workspaceList = await workspacesPayload(items)
    const rows = []
    for (const item of items) {
      // 会话没有 cwd 时不再编造名称，留空让 App 明确显示"未知目录"
      const workspace = typeof item.cwd === 'string' && item.cwd.length > 0
        ? item.cwd
        : (workspaceList[0]?.name ?? '')
      rows.push({
        id: item.sessionId,
        sessionId: item.sessionId,
        title: await titleOf(item.sessionId, item.projections?.values?.title),
        workspace,
        cwd: item.cwd,
        running: item.running === true,
        updatedAt: item.updatedAt ?? Date.now(),
        ...(item.parentSessionId === undefined ? {} : { parentSessionId: item.parentSessionId }),
        // 真实档位/权限（读不到就不出现这些键，App 侧保持原值）
        ...sessionStateFields(item),
      })
    }
    return { workspaces: workspaceList.map((entry) => entry.name), sessions: rows, items: rows }
  }
  //#endregion

  //#region 一轮对话

  /**
   * 从请求体里读出 App 带来的图片，转成宿主 `PromptContentPart` 的图片分支。
   *
   * 形状与 `@deepseek-ai/dsh-attachment` 的 `EncodedImageAttachment` 一致：
   * `{ mediaType, data(裸 base64), name? }` —— App 侧 `toDshImagePart()` 生成的就是它。
   *
   * ⚠️ 三条不能想当然的地方（都对着宿主的实现核过）：
   *  1. `data` 必须是**裸 base64**（不带 `data:image/png;base64,` 前缀），而且必须**规范**：
   *     宿主会解码后重新编码逐字节比对，不一致直接 `INVALID_IMAGE_BASE64`。所以这里
   *     只搬运、**绝不重新编码**（App 用 Dart 的 base64Encode，本身就是规范的）。
   *  2. `mediaType` 只能是宿主声明支持的几种（png / jpeg / webp）；不支持的条目
   *     **丢掉并记一条日志**，而不是让整轮失败 —— 一张 gif 不该把用户的文字也一起堵死。
   *  3. 空的 `data` / 缺 `mediaType` 一律跳过：那是 App 侧占位没填满的产物。
   *
   * @param {unknown} raw - `body.images`
   * @returns {Array<{type:'image', mediaType:string, data:string, name?:string}>}
   */
  function readImages(raw) {
    if (!Array.isArray(raw) || raw.length === 0) return []
    const supported = new Set(['image/png', 'image/jpeg', 'image/webp'])
    const out = []
    for (const item of raw) {
      if (item === null || typeof item !== 'object') continue
      const data = typeof item.data === 'string' ? item.data.trim() : ''
      const mediaType = typeof item.mediaType === 'string' ? item.mediaType.trim().toLowerCase() : ''
      if (data.length === 0 || mediaType.length === 0) continue
      if (!supported.has(mediaType)) {
        ctx.logger?.warn?.(`[app-bridge] 跳过不受支持的图片类型：${mediaType}`)
        continue
      }
      out.push({
        type: 'image',
        mediaType,
        data,
        ...(typeof item.name === 'string' && item.name.length > 0 ? { name: item.name } : {}),
      })
    }
    return out
  }

  /**
   * 起一轮对话：先对齐模型，再把 prompt 入队，然后开 SSE 帧流。
   * @returns {ReadableStream|null} SSE 流；入队失败时抛错。
   */
  async function startTurn(body) {
    if (sessions() === undefined) throw new Error('sessionController 服务缺失')
    const prompt = typeof body.prompt === 'string' ? body.prompt : (typeof body.text === 'string' ? body.text : '')
    // 纯图片/附件消息允许没有文字（与 DSH session/prompt 的 hasPromptContent 一致）；
    // 只有文字和图片都为空时才拒收。空 text 块也不再塞进 content。
    const initialImages = readImages(body.images)
    if (prompt.trim().length === 0 && initialImages.length === 0) throw new Error('缺少 prompt')
    const model = typeof body.model === 'string' && body.model.length > 0 ? body.model : undefined
    const effort = body.reasoningEffort ?? body.reasoning_effort
    const permission = typeof body.permission === 'string' && body.permission.length > 0 ? body.permission : undefined

    // 1) 会话：给定 id 就续聊，否则新建
    let sessionId = readSessionId(body.sessionId) ?? readSessionId(body.session_id)
    if (sessionId === undefined) {
      const cwd = await resolveCwd(body.workspace)
      const created = await sessions().create(cwd === undefined ? {} : { cwd })
      sessionId = created?.sessionId
      if (typeof sessionId !== 'string') throw new Error('新建会话失败')
    } else if ((await resolveSessionObject(sessionId)) === undefined) {
      // ⚠️ 校验传进来的会话 id 是否真的存在（复用已有的 resolveSessionObject，不另造轮子）。
      //
      // 为什么必须在这里挡：宿主每次重启都会重新生成全部会话 id，而 App 可能还绑着
      // 一个旧的。旧 id 不会被温和地当成"未知"——宿主认得这个格式，会明确拒绝
      // （session-not-found），于是这一轮从主通道一路降级到备用通道，最后抛出与真因
      // 毫不相干的 "HTTP 404"，用户只看到"消息发不出去、预设也切不了"。
      // 在这里提前校验、给出能照着做的中文提示，比让错误在四段链路上变形好得多。
      throw new Error(
        `会话已失效：${sessionId} 在电脑端不存在（宿主重启会重新生成会话 id）。` +
        `请在 App 顶部的 Agent 快捷栏把会话改为「自动（不指定）」，或重新选一个会话后再发。`,
      )
    }

    // 2) 模型 / 推理档位
    if (model !== undefined || typeof effort === 'string') {
      const provider = typeof body.provider === 'string' && body.provider.length > 0 ? body.provider : await providerOf(model ?? '')
      if (provider !== undefined) {
        try {
          await sessions().selectModel({
            sessionId,
            provider,
            model: model ?? '',
            ...(typeof effort === 'string' && effort !== 'default' ? { reasoningEffort: effort } : {}),
          })
        } catch (error) {
          ctx.logger?.warn?.(`[app-bridge] selectModel 失败(忽略): ${String(error?.message ?? error)}`)
        }
      }
    }

    // 3) 权限预设：调真接口即时切换
    //
    // ⚠️ 这里以前是 sessions().prompt({ mode:'queue', content:[{text:`/permission ${permission}`}] })，，
    // 以为宿主会把排队的文本当命令执行。实测不是：它只是一条普通用户消息，于是
    // **用户每从手机发一条消息，会话里就多一条 /permission 垃圾**（和正文同一秒进
    // 同一个 turn，在 GUI 队列里看着就是"成对消息"），而权限预设从未真正改变。
    if (typeof permission === 'string' && permission.length > 0) {
      try {
        const switched = await switchSessionPermission(sessionId, permission)
        if (!switched.ok) {
          ctx.logger?.warn?.(
            `[app-bridge] 本轮权限下发未生效：${switched.reason ?? `current=${switched.current ?? '未知'}`}`,
          )
        }
      } catch (error) {
        ctx.logger?.warn?.(`[app-bridge] 本轮权限下发异常(忽略): ${String(error?.message ?? error)}`)
      }
    }

    // 4) 记下当前日志水位，之后只推更新的帧
    let sinceSeq = 0
    try {
      const page = await sessions().page({ address: { kind: 'session', sessionId }, throughSeq: Number.MAX_SAFE_INTEGER, maxMessages: 1 }, turnSignal())
      const records = page?.records ?? []
      const last = records[records.length - 1]?.event?.seq
      if (typeof last === 'number') sinceSeq = last
    } catch {
      /* 读不到就从 0 开始 */
    }

    // 6) 构造 prompt 内容并**入队**
    //
    // ⚠️ 图片块必须是**未受理的编码形态**（`{type:'image', mediaType, data}`），
    //    由宿主自己去受理 —— **这里千万不要先调 `ctx.attachments.admitPromptContent()`**。
    //
    //    为什么（2026-10-03 实测踩出来的）：`sessions().prompt()` 内部那条 admit 路径
    //    本来就会 `await this.ctx.attachments.admitPromptContent(request.content)`
    //    （见 dsh-api-session-controller/lib/index.js 的 admit()）。如果我们在外面先受理一次，
    //    传下去的就已经是 `{type:'image', attachment:{...}}`，宿主再受理时读不到 `data`，
    //    而 `Buffer.from(undefined,'base64')` 抛的是普通 TypeError、不是 AttachmentError，
    //    于是被兜底成一句毫无信息量的 **"prompt rejected"**（错误码 session/agent-busy），
    //    排查时完全看不出跟图片有关。
    const content = [
      ...(prompt.trim().length > 0 ? [{ type: 'text', text: prompt }] : []),
      ...initialImages,
    ]

    await sessions().prompt({
      requestId: randomUUID(),
      sessionId,
      mode: 'queue',
      content,
    }, turnSignal())

    return { sessionId, sinceSeq }
  }

  /** workspace 名 → cwd（能对应上工作区就用它的 path）。 */
  async function resolveCwd(workspace) {
    if (typeof workspace !== 'string' || workspace.length === 0) return undefined
    const list = await workspacesPayload()
    const hit = list.find((entry) => entry.name === workspace || entry.title === workspace || entry.id === workspace)
    return hit?.path
  }

  /**
   * 把会话帧流翻译成 bridge 认识的 SSE。
   * @param controller - ReadableStreamDefaultController
   * @param sessionId - 会话
   * @param sinceSeq - 只推 seq 大于它的事件
   */
  async function pumpSse(controller, sessionId, sinceSeq, followSignal) {
    const encoder = new TextEncoder()
    const send = (event, data) => {
      try {
        controller.enqueue(encoder.encode(`event: ${event}\ndata: ${JSON.stringify(data)}\n\n`))
      } catch {
        /* 客户端已断开 */
      }
    }

    let emittedContent = ''
    let emittedReasoning = ''
    // callId → 工具名。`tool/result` 帧里**没有工具名**（只有 callId），名字只在
    // `tool/call` 帧上，所以要在这里记下来、收到结果时取回。以前读的是
    // `message.toolName` / `data.name`，两个字段都不存在 → 工具名恒为 "tool"，
    // 于是 App 认不出这是哪个工具的输出，只能另起一行（用户实测）。
    const toolNameByCallId = new Map()
    let currentTurn
    let finished = false

    /**
     * 按"块"推送一条 assistant 消息里的文本。
     *
     * DSH 的 `assistant/message` 帧里 `data.message.content` 是**块数组**，块类型有：
     *   · `reasoning` —— 模型的真实思考（DSH 网页端显示的那份）
     *   · `text`      —— 给用户看的正文
     *   · `tool-call` —— 走独立的 `tool/call` 帧，这里不管
     *
     * 以前这里用 `firstText(data) ?? textOfMessage(data?.message)` 抓文本，而
     * `textOfMessage` 是 `blocks.map(b => b.text).join('')` —— 于是**思考被当成正文推
     * 出去，而 `reasoning` 通道一个事件都没有**：App 那边思维链永远是空的（用户实测
     * "选择完成前是未思考"），同时宿主思考还被混进"执行结果"里交给润色模型。
     *
     * 现在按块类型分流：同一块在后续帧里变长时只推增量，新块之间补一个空行 ——
     * 消费端（桥接 → App）直接拼接就是正确分段，不需要再做启发式判断。
     */
    const emitBlock = (channel, rawText) => {
      const text = typeof rawText === 'string' ? rawText : ''
      if (text.trim().length === 0) return
      const prev = channel === 'reasoning' ? emittedReasoning : emittedContent
      let payload
      let next
      if (prev.length > 0 && text.startsWith(prev)) {
        // 同一块在后续帧里变长了：只推增量
        payload = text.slice(prev.length)
        next = text
      } else if (prev.includes(text)) {
        // 这一段已经推过（同一帧重复到达）
        return
      } else {
        payload = prev.length === 0 ? text : `\n\n${text}`
        next = prev + payload
      }
      if (payload.length === 0) return
      send(channel, { content: payload })
      if (channel === 'reasoning') emittedReasoning = next
      else emittedContent = next
    }

    const heartbeat = setInterval(() => {
      try {
        controller.enqueue(encoder.encode(': keep-alive\n\n'))
      } catch {
        /* 已断开 */
      }
    }, HEARTBEAT_MS)

    // 先告诉桥接本次订阅属于哪个会话、从哪个 seq 之后算本轮：流若真断了，
    // 桥接可以据此从 DSH 的会话事件里把本轮最终正文补回来。
    send('started', { sessionId, sinceSeq })

    try {
      // ⚠️ 2026-12-25：这里以前传 `turnSignal()`（10 分钟总超时），长任务跑到
      // 600 秒时宿主会直接 abort 订阅流 —— 即使电脑端 DSH 还在正常跑，手机也会
      // 收不到后续正文。follow 必须活到 turn 自己结束（或客户端主动断开 / 用户停止）；
      // 10 分钟只留给 selectModel/rename 这类短操作。
      const frames = sessions().follow({ address: { kind: 'session', sessionId }, maxMessages: HISTORY_PAGE },
        followSignal ?? new AbortController().signal)
      for await (const frame of frames) {
        if (frame?.type === 'snapshot') {
          if (typeof frame.cursor === 'number' && frame.cursor > sinceSeq) sinceSeq = frame.cursor
          continue
        }
        const event = frame?.event
        if (event === undefined) continue
        if (typeof event.seq === 'number' && event.seq <= sinceSeq) continue

        const data = event.data ?? {}
        switch (event.type) {
          case 'turn/start': {
            currentTurn = data.turn
            break
          }
          case 'assistant/message': {
            const blocks = data?.message?.content
            if (Array.isArray(blocks)) {
              for (const block of blocks) {
                if (block?.type === 'reasoning') emitBlock('reasoning', block.text)
                else if (block?.type === 'text') emitBlock('content', block.text)
              }
            }
            break
          }
          case 'tool/call': {
            if (typeof data.callId === 'string' && data.callId.length > 0 && typeof data.name === 'string') {
              toolNameByCallId.set(data.callId, data.name)
            }
            send('tool_start', { id: data.callId, tool: data.name, input: data.arguments })
            break
          }
          case 'tool/result': {
            // 结果帧结构（见 dsh-llm 的 ToolResultMessage / ToolResultBlock）：
            //   data.message.content = [{ type:'tool-result', toolCallId, content:[文本块], isError? }]
            //   data.message.source  = { kind:'tool', callId }
            // **工具名不在这一帧里**，按 callId 从 tool/call 的记录里取回。
            const block = Array.isArray(data.message?.content) ? data.message.content[0] : undefined
            const callId = data.message?.source?.callId ?? block?.toolCallId ?? data.callId
            const toolName =
              (typeof callId === 'string' ? toolNameByCallId.get(callId) : undefined) ?? data.name ?? 'tool'
            if (typeof callId === 'string') toolNameByCallId.delete(callId)
            const failed = block?.isError === true || data.error !== undefined
            send('tool_end', {
              id: callId,
              tool: toolName,
              // 输出上限 16000：App 要把它折进行动行的展开里（保真转发），
              // 早期 600 字会把报错与回显截掉一半
              output: shorten(block?.content ?? data.message?.content, 16000),
              status: failed ? 'error' : 'success',
            })
            break
          }
          case 'approval/asked': {
            send('waiting_approval', { approvalId: data.id, tool: data.toolName })
            break
          }
          case 'approval/decided': {
            send('approval_resolved', { approvalId: data.id, outcome: data.outcome })
            break
          }
          case 'turn/end': {
            if (currentTurn === undefined || data.turn === currentTurn) {
              finished = true
              send('done', { sessionId, status: 'completed' })
            }
            break
          }
          default:
            break
        }
        if (finished) break
      }
    } catch (error) {
      // 客户端主动断开 / 同步接口到点时是我们自己 abort 的，不必再往已关闭的流写 error。
      if (!(followSignal?.aborted === true)) {
        send('error', { message: String(error?.message ?? error) })
      }
    } finally {
      clearInterval(heartbeat)
      try {
        controller.close()
      } catch {
        /* 已关闭 */
      }
    }
  }

  /** 把工具结果裁短，避免 SSE 行过长。 */
  function shorten(content, limit = 600) {
    if (typeof content === 'string') return content.length > limit ? `${content.slice(0, limit)}…` : content
    if (Array.isArray(content)) {
      const text = content.map((block) => (typeof block?.text === 'string' ? block.text : '')).join(' ').trim()
      return text.length > limit ? `${text.slice(0, limit)}…` : text
    }
    return ''
  }

  /**
   * 已删除：`textOfMessage(message)`。
   *
   * 它是 `blocks.map(b => b.text).join('')`，会把 `reasoning`（模型思考）和 `text`
   * （正文）拼成一段一起当正文推出去 —— 既是"思维链永远是空的"的根因，也让宿主思考
   * 污染了交给润色模型的执行结果。现在改用按块类型分流的 [emitBlock]。
   */
  //#endregion

  //#region 审批桥

  /**
   * 中止某个会话正在跑的那一轮。
   *
   * 用在哪：待答/待批挂满硬上限（24h）时，必须**主动结束这一轮**而不是把空答复
   * 交回模型 —— 后者会让主模型接着替用户说话（用户实测反馈过这个问题）。
   */
  async function abortTurnForSession(sessionId) {
    if (typeof sessionId !== 'string' || sessionId.length === 0) return
    const controller = sessions()
    if (controller === undefined || typeof controller.cancel !== 'function') return
    try {
      await controller.cancel({ sessionId }, turnSignal())
      ctx.logger?.info?.(`[app-bridge] 已中止会话 ${sessionId} 的当前轮次（挂起超时）`)
    } catch (error) {
      ctx.logger?.warn?.(`[app-bridge] 中止轮次失败（忽略）: ${String(error?.message ?? error)}`)
    }
  }

  // 挂上 answerer：App 没答复就一直挂着（宿主侧等待），答复后返回结果。
  //
  // 只在桥接最近 APPROVAL_ARM_MS 内来轮询过时才接管（App 通路在线）；否则原样
  // next() 交给电脑端网页弹窗 —— 与选择框同一套"谁在线谁接手"的规矩。
  //
  // 为什么以前"文件沙箱审批到不了 App"：审批原先只走任务 SSE 流（waiting_approval），
  // 也就是只有"手机发起、且流还连着"的那一轮才可能被看到；宿主网页端自己跑的任务、
  // 或沙箱越权升级（sandbox_permissions）产生的审批，手机侧永远收不到。现在审批和
  // 选择框一样由桥接 1 秒轮询取走，跟具体哪一轮、哪个流都无关。
  ctx.on('approval/request', (request, next) => {
    const sessionId = request?.agent?.session?.id
    if (typeof sessionId !== 'string') return next()
    const armed = Date.now() - lastApprovalPollAt <= APPROVAL_ARM_MS
    if (!armed) return next()
    const approvalId = typeof request?.id === 'string' ? request.id : randomUUID()
    const tool = typeof request?.toolName === 'string' ? request.toolName : 'tool'
    const reason = typeof request?.reason === 'string' ? request.reason : ''
    return new Promise((resolve) => {
      const entry = { approvalId, sessionId, tool, reason, settle: resolve, createdAt: Date.now() }
      pendingApprovals.set(approvalId, entry)
      ctx.logger?.info?.(`[app-bridge] 审批 ${approvalId} 等待 App 决定（${tool}${reason.length > 0 ? `｜${reason}` : ''}）`)
      const timer = setTimeout(() => {
        // 「等久了」：只打标记，继续挂着等 —— 不返回任何结果，模型不会说话
        const live = pendingApprovals.get(approvalId)
        if (live === undefined) return
        live.stale = true
        ctx.logger?.warn?.(`[app-bridge] 审批 ${approvalId} 已等待 ${Math.round(APPROVAL_WAIT_NOTICE_MS / 1000)}s，继续挂起（本轮不交给模型，卡片留在 App）`)
      }, APPROVAL_WAIT_NOTICE_MS)
      // 硬上限：中止这一轮（不替用户做否定决定），待办转成"已中止"，晚点批准走续跑
      const parkTimer = setTimeout(() => {
        const live = pendingApprovals.get(approvalId)
        if (live === undefined) return
        pendingApprovals.delete(approvalId)
        deferApproval(live)
        ctx.logger?.warn?.(`[app-bridge] 审批 ${approvalId} 挂起已满 ${Math.round(PARK_MAX_MS / 3600000)}h，中止本轮并转为延后待批（批准走续跑）`)
        abortTurnForSession(sessionId)
        resolve('cancelled')
      }, PARK_MAX_MS)
      entry.timer = timer
      entry.parkTimer = parkTimer
    })
  })

  /**
   * 答复一个审批。
   *
   * @returns `{settled, delivered, deferred}`：deferred=true 表示那一轮早就结束了
   *          （超过阻塞窗口后按"撤销"收场），App 侧应当走**续跑**重试该操作。
   */
  function answerApproval(approvalId, action) {
    const entry = pendingApprovals.get(approvalId)
    if (entry === undefined) {
      if (deferredApprovals.delete(approvalId)) {
        return { settled: true, delivered: false, deferred: true }
      }
      return { settled: false, delivered: false, deferred: false }
    }
    pendingApprovals.delete(approvalId)
    clearTimeout(entry.timer)
    clearTimeout(entry.parkTimer)
    const allow = action === 'allow' || action === 'allowed-once' || action === 'approve' || action === true
    entry.settle(allow ? 'allowed-once' : 'rejected')
    return { settled: true, delivered: true, deferred: false }
  }
  //#endregion

  //#region 选择框桥（ask_user_question）

  /**
   * 把宿主的 `ask_user_question` 接到 App 上。
   *
   * 背景：`ask_user_question` 走 `ctx.userQuestions`（waterfall 事件
   * `user-questions/request`），官方只有浏览器界面会应答；而桥接脚本吃的是
   * 任务事件流，里面根本没有 question 事件 —— 所以 App 在结构上永远收不到
   * 选择框（实测：问一句"3+3=几"，手机和电脑 App 全程静默，只有网页弹窗）。
   * 这里补上那个 answerer：问题排队 → 桥接脚本轮询取走 → 经中继推给 App。
   *
   * ⚠️ 必须 prepend 到最外层：内置网页端的 answerer 是浏览器连上来时才注册的，
   * 而且它**不调用 next()** 就直接接管（用户不点弹窗就永远等着）。实测过一次：
   * 问题被网页端吞掉，App 侧 3 分钟里一次都没被通知到。prepend 之后本插件先跑，
   * 再把 next() 并行接上 —— 网页端弹窗照旧，App 侧也能同时拿到，谁先答谁生效。
   *
   * 只在桥接最近 QUESTION_ARM_MS 内来过轮询时接管（App 不在线就原样 next()，
   * 行为和装这个功能之前完全一致）。
   */
  ctx.on('user-questions/request', async (request, next) => {
    const sessionId = readQuestionSessionId(request)
    const armed = Date.now() - lastQuestionPollAt <= QUESTION_ARM_MS
    ctx.logger?.info?.(`[app-bridge] 收到选择框请求（session=${sessionId ?? '未知'}，App 通路${armed ? '在线，交给 App' : '不在线，交回网页端'}）`)
    if (!armed) return next()

    const questionId = randomUUID()
    const questions = Array.isArray(request?.questions) ? request.questions : []
    let settle
    const answered = new Promise((resolve) => { settle = resolve })
    const entry = { questionId, sessionId, questions, settle, createdAt: Date.now(), timer: undefined }
    pendingQuestions.set(questionId, entry)
    ctx.logger?.info?.(`[app-bridge] 选择框 ${questionId} 已排给 App（${questions.length} 个问题）`)
    entry.timer = setTimeout(() => {
      // 「等久了」：只打标记，**不结束本轮、不返回空答复** ——
      // 一旦返回空答复，宿主会认为"用户没答，继续"，主模型就会接着说话。
      const live = pendingQuestions.get(questionId)
      if (live === undefined) return
      live.stale = true
      ctx.logger?.warn?.(`[app-bridge] 选择框 ${questionId} 已等待 ${Math.round(WAIT_NOTICE_MS / 1000)}s，继续挂起（本轮不交给模型，卡片留在 App）`)
    }, WAIT_NOTICE_MS)

    // 硬上限：到点中止这一轮（模型不会说话），待办转为"已中止"，用户晚点答复走续跑
    entry.parkTimer = setTimeout(() => {
      const live = pendingQuestions.get(questionId)
      if (live === undefined) return
      pendingQuestions.delete(questionId)
      deferQuestion(live)
      ctx.logger?.warn?.(`[app-bridge] 选择框 ${questionId} 挂起已满 ${Math.round(PARK_MAX_MS / 3600000)}h，中止本轮并转为延后待答（答复走续跑）`)
      abortTurnForSession(sessionId)
      settle({ kind: 'deferred' })
    }, PARK_MAX_MS)

    // ⚠️ 这里**不再与网页端并发抢答**（曾经是 Promise.race）。
    //
    // 为什么改：两边同时弹框时，若 App 先答，插件这边就返回了、工具调用结束，
    // 但网页端那个 answerer 仍在等用户点 —— 它的弹窗会**一直挂在界面上**，
    // 用户以为"手机答了但宿主没反应"（截图确认过：手机已答、网页弹窗还在）。
    //
    // 现在 App 在线（桥接在轮询）时由 App 独占：问题只推给 App，网页端不弹框；
    // 只有 App 超时/主动放弃时才调用 next() 把问题交回网页端 —— 那一刻弹窗
    // 才出现，且不会再有"答完了还挂着"的脏状态。
    try {
      const outcome = await answered
      if (outcome?.kind === 'answered') return outcome.answers
      // 延后待答：本轮就此结束（返回空答复 = "用户没答"），不再 next() 去挂网页弹窗 ——
      // 那正是"人不在电脑前时整轮永久卡住"的来源。
      if (outcome?.kind === 'deferred') return { answers: [] }
      // App 主动放弃：这时才交回电脑端界面
      return await Promise.resolve().then(() => next())
    } finally {
      const live = pendingQuestions.get(questionId)
      if (live !== undefined) {
        pendingQuestions.delete(questionId)
        clearTimeout(live.timer)
        clearTimeout(live.parkTimer)
      }
    }
  }, { prepend: true })

  /** 取提问所属会话：宿主不同版本给的字段位置不完全一样，都兜一下。 */
  function readQuestionSessionId(request) {
    const candidates = [request?.agent?.session?.id, request?.agent?.sessionId, request?.sessionId]
    for (const value of candidates) {
      if (typeof value === 'string' && value.length > 0) return value
    }
    return undefined
  }

  /**
   * 答复一个选择框：answers 形如 `[{id, selected:[...], custom?}]`。
   *
   * @returns `{settled, delivered, deferred}`：deferred=true 表示这条已经不在等
   *          任何一轮对话（本轮早已结束），App 侧应当走**续跑**把答案发回同一会话。
   */
  function answerQuestion(questionId, answers) {
    const entry = pendingQuestions.get(questionId)
    if (entry === undefined) {
      // 延后待答：这里只做"用户已处理"的销账，真正的续跑由 App 发起
      if (deferredQuestions.delete(questionId)) {
        return { settled: true, delivered: false, deferred: true }
      }
      return { settled: false, delivered: false, deferred: false }
    }
    pendingQuestions.delete(questionId)
    clearTimeout(entry.timer)
    clearTimeout(entry.parkTimer)
    const clean = (Array.isArray(answers) ? answers : [])
      .map((item) => ({
        id: typeof item?.id === 'string' ? item.id : String(item?.id ?? ''),
        selected: Array.isArray(item?.selected) ? item.selected.map((value) => String(value)) : [],
        ...(typeof item?.custom === 'string' && item.custom.length > 0 ? { custom: item.custom } : {}),
      }))
      .filter((item) => item.id.length > 0)
    entry.settle({ kind: 'answered', answers: { answers: clean } })
    return { settled: true, delivered: true, deferred: false }
  }

  /** 放弃在 App 上回答 → 交回电脑端界面（延后项则只是销账）。 */
  function declineQuestion(questionId) {
    const entry = pendingQuestions.get(questionId)
    if (entry === undefined) {
      if (deferredQuestions.delete(questionId)) {
        return { settled: true, delivered: false, deferred: true }
      }
      return { settled: false, delivered: false, deferred: false }
    }
    pendingQuestions.delete(questionId)
    clearTimeout(entry.timer)
    clearTimeout(entry.parkTimer)
    entry.settle({ kind: 'handoff' })
    return { settled: true, delivered: true, deferred: false }
  }

  /** 待答清单（桥接脚本轮询用；这次轮询同时表示「App 侧在线」）。 */
  function questionsPayload() {
    pruneDeferred()
    return {
      status: 'success',
      questions: [
        ...[...pendingQuestions.values()].map((entry) => ({
          questionId: entry.questionId,
          sessionId: entry.sessionId,
          createdAt: entry.createdAt,
          questions: entry.questions,
          // pending: 刚问不久 ｜ waiting: 等超过 5 分钟但**仍在等**（本轮不会交给模型）
          // orphaned: 挂满 24h 已中止本轮，答复要走续跑
          state: entry.stale === true ? 'waiting' : 'pending',
          deferred: false,
        })),
        // 已中止的延后项：本轮结束了，但答案仍想要（App 侧答复时走续跑）
        ...[...deferredQuestions.values()].map((entry) => ({
          questionId: entry.questionId,
          sessionId: entry.sessionId,
          createdAt: entry.createdAt,
          questions: entry.questions,
          state: 'orphaned',
          deferred: true,
          deferredAt: entry.deferredAt,
        })),
      ],
    }
  }

  /**
   * 待审批清单（桥接脚本轮询用，与选择框同一套机制）。
   *
   * 带 `reason`：文件沙箱升级这类审批的理由（"写入工作区之外"等）是用户判断
   * 该不该放行的关键信息，只给工具名等于让人盲签。这次轮询同时充当
   * 「App 侧在线」的心跳（见 APPROVAL_ARM_MS）。
   */
  function approvalsPayload() {
    pruneDeferred()
    return {
      status: 'success',
      approvals: [
        ...[...pendingApprovals.entries()].map(([approvalId, entry]) => ({
          approvalId,
          sessionId: entry.sessionId,
          tool: entry.tool,
          reason: entry.reason ?? '',
          createdAt: entry.createdAt,
          state: entry.stale === true ? 'waiting' : 'pending',
          deferred: false,
        })),
        // 已中止的延后项：那一轮结束了，晚点批准会以续跑方式重试该操作
        ...[...deferredApprovals.values()].map((entry) => ({
          approvalId: entry.approvalId,
          sessionId: entry.sessionId,
          tool: entry.tool,
          reason: entry.reason ?? '',
          createdAt: entry.createdAt,
          state: 'orphaned',
          deferred: true,
          deferredAt: entry.deferredAt,
        })),
      ],
    }
  }
  //#endregion

  //#region 路由注册（node:http 原生路由 + Fetch 形态适配）

  /** 读原始 body 文本（上限 8MB）。 */
  function readRaw(req) {
    return new Promise((resolve, reject) => {
      const chunks = []
      let size = 0
      req.on('data', (chunk) => {
        size += chunk.length
        if (size > 8 * 1024 * 1024) {
          reject(new Error('请求体过大'))
          req.destroy()
          return
        }
        chunks.push(chunk)
      })
      req.on('end', () => resolve(Buffer.concat(chunks).toString('utf8')))
      req.on('error', reject)
    })
  }

  /** 把 Fetch 形态的 Response 写回 node 响应（支持流式）。 */
  async function writeResponse(res, response) {
    const headers = {}
    for (const [key, value] of response.headers) headers[key] = value
    res.writeHead(response.status, headers)
    if (response.body === null) {
      res.end()
      return
    }
    const reader = response.body.getReader()
    for (;;) {
      const { done, value } = await reader.read()
      if (done) break
      // 背压：缓冲区满了就等排空，避免长回答把内存吃光
      if (!res.write(Buffer.from(value))) await new Promise((resolve) => res.once('drain', resolve))
    }
    res.end()
  }

  /**
   * 注册一条路由。kind 为 exact（如 /health）或 prefix（如 /v1）。
   * handler 仍然收 Fetch 的 Request、返回 Fetch 的 Response —— 便于按 bridge 的契约书写。
   */
  function page(kind, path, handler) {
    ctx.effect(() => webServer.register({
      kind,
      path,
      // 明确声明走 DSH 自身的鉴权：WebServer 在进入 handler 前校验签名 Cookie/API 凭据
      // 与 Host/Origin 信任栅栏；不再维护插件自己的本地共享密钥文件。
      auth: 'required',
      handler: async (req, res, peer) => {
        try {
          if (req.method === 'OPTIONS') {
            res.writeHead(204, CORS_HEADERS)
            res.end()
            return
          }
          // DSH WebServer 已校验凭据；这里再限定只有 owner Peer 能驱动宿主。
          if (peer === undefined || peer.principal?.kind !== 'owner') {
            const text = JSON.stringify({
              status: 'error',
              error: { code: 'forbidden', message: 'owner authentication required' },
            })
            res.writeHead(403, {
              'content-type': 'application/json; charset=utf-8',
              'cache-control': 'no-store',
              ...CORS_HEADERS,
            })
            res.end(text)
            return
          }
          const raw = req.method === 'GET' || req.method === 'HEAD' ? undefined : await readRaw(req)
          const request = new Request(new URL(req.url ?? '/', `http://${req.headers.host ?? '127.0.0.1'}`), {
            method: req.method,
            headers: req.headers,
            ...(raw === undefined || raw.length === 0 ? {} : { body: raw }),
          })
          const response = await handler(request)
          await writeResponse(res, response)
        } catch (error) {
          ctx.logger?.warn?.(`[app-bridge] ${path} 处理失败: ${String(error?.message ?? error)}`)
          if (!res.headersSent) {
            const text = JSON.stringify({ status: 'error', error: { code: 'bridge-error', message: String(error?.message ?? error) } })
            res.writeHead(500, { 'content-type': 'application/json; charset=utf-8', ...CORS_HEADERS })
            res.end(text)
          } else {
            res.end()
          }
        }
      },
    }), `app-bridge: ${path}`)
  }

  /** 读 JSON body（宽容：空体当 {}）。 */
  async function body(request) {
    try {
      const text = await request.text()
      if (text.trim().length === 0) return {}
      return JSON.parse(text)
    } catch {
      return {}
    }
  }

  //#endregion

  //#region 路由

  page('exact', '/health', async () => json(200, {
    status: 'ok',
    service: 'lxai-app-bridge',
    harness: 'local-agent-host',
    version: '0.1.0',
    endpoints: [
      'GET /health',
      'GET /v1/models',
      'GET /v1/sessions',
      'POST /v1/sessions',
      'PATCH /v1/sessions/:id',
      'DELETE /v1/sessions/:id',
      'POST /v1/sessions/:id/abort',
      'POST /v1/sessions/:id/approve',
      'POST /v1/agent/prompt',
      'POST /v1/agent/prompt/stream',
      'POST /v1/agent/abort',
      'POST /v1/agent/approve',
      'GET /v1/plugins',
      'GET /v1/user-questions/pending',
      'POST /v1/user-questions/answer',
      'POST /v1/user-questions/decline',
    ],
  }))

  page('prefix', '/v1', async (request) => {
    const pathname = new URL(request.url).pathname
    const method = request.method

    if (pathname === '/v1/models' && method === 'GET') return json(200, await modelsPayload())
    if (pathname === '/v1/plugins' && method === 'GET') return pluginsPayload()
    if (pathname === '/v1/sessions' && method === 'GET') return json(200, await sessionsPayload())
    if (pathname === '/v1/sessions' && method === 'POST') return createSession(await body(request))

    if (pathname === '/v1/agent/abort' && method === 'POST') {
      const input = await body(request)
      const sessionId = readSessionId(input.sessionId)
      if (sessionId === undefined) return json(400, { status: 'error', error: { code: 'bad-id', message: '缺少 sessionId' } })
      await sessions().cancel({ sessionId }, turnSignal())
      return json(200, { status: 'success', sessionId, aborted: true })
    }

    if (pathname === '/v1/agent/approve' && method === 'POST') {
      const input = await body(request)
      const approvalId = typeof input.approvalId === 'string' ? input.approvalId : ''
      const result = answerApproval(approvalId, input.action ?? 'allow')
      return json(200, {
        status: 'success',
        approvalId,
        action: input.action ?? 'allow',
        settled: result.settled,
        // delivered=false + deferred=true：那一轮早已结束，App 应改为"续跑"重试该操作
        delivered: result.delivered,
        deferred: result.deferred,
      })
    }

    // ── 选择框（ask_user_question）→ 手机 App ────────────────────
    //
    // 桥接脚本每 1s 拉一次待答清单：既拿到新问题，也顺带告诉本插件
    // "App 侧在线，可以把问题交给它"（见上面的 answerer）。
    if (pathname === '/v1/user-questions/pending' && method === 'GET') {
      lastQuestionPollAt = Date.now()
      return json(200, questionsPayload())
    }

    // 审批待办清单：与选择框完全对称的一条链路，桥接 1s 轮询一次。
    // 有了它，审批不再依赖"手机发起的那一轮 SSE 流还连着" ——
    // 宿主网页端跑的任务、文件沙箱越权升级产生的审批都能推到 App 卡片上。
    if (pathname === '/v1/agent/approvals/pending' && method === 'GET') {
      lastApprovalPollAt = Date.now()
      return json(200, approvalsPayload())
    }

    if (pathname === '/v1/user-questions/answer' && method === 'POST') {
      const input = await body(request)
      const questionId = typeof input.questionId === 'string' && input.questionId.length > 0
        ? input.questionId
        : (typeof input.id === 'string' ? input.id : '')
      if (questionId.length === 0) {
        return json(400, { status: 'error', error: { code: 'bad-id', message: '缺少 questionId' } })
      }
      const result = answerQuestion(questionId, input.answers)
      if (!result.settled) {
        return json(404, {
          status: 'error',
          error: { code: 'not-found', message: '该选择框已不在等待中（已超时，或已在电脑端答复）' },
        })
      }
      return json(200, {
        status: 'success',
        questionId,
        answered: true,
        delivered: result.delivered,
        deferred: result.deferred,
      })
    }

    if (pathname === '/v1/user-questions/decline' && method === 'POST') {
      const input = await body(request)
      const questionId = typeof input.questionId === 'string' && input.questionId.length > 0
        ? input.questionId
        : (typeof input.id === 'string' ? input.id : '')
      if (questionId.length === 0) {
        return json(400, { status: 'error', error: { code: 'bad-id', message: '缺少 questionId' } })
      }
      const result = declineQuestion(questionId)
      return json(result.settled ? 200 : 404, result.settled
        ? { status: 'success', questionId, declined: true, delivered: result.delivered, deferred: result.deferred }
        : { status: 'error', error: { code: 'not-found', message: '该选择框已不在等待中' } })
    }

    if (pathname === '/v1/agent/prompt' && method === 'POST') return promptSync(await body(request))
    if (pathname === '/v1/agent/prompt/stream' && method === 'POST') return promptStream(await body(request))

    // ── 权限预设：列出 + 立即切换 ───────────────────────────────
    //
    // 为什么需要专门的接口：原先"切权限"只是把 /permission <值> 塞进下一轮对话，
    // 而且值一旦不是真实预设，宿主会回 unknown preset 并被静默吞掉 ——
    // App 上改了看着像生效，其实什么都没发生（旧版 App 填的 ask/auto_allow/
    // read_only 全都不是合法预设名）。这里把可用预设列出来，并在切换时**立即**
    // 下发、把失败原因如实带回 App。
    if (pathname === '/v1/permission-presets' && method === 'GET') {
      const service = ctx.get('permissionPresets')
      const names = Array.isArray(service?.names) ? service.names : []
      return json(200, {
        status: 'success',
        presets: names.map((id) => ({
          id,
          name: service?.presets?.[id]?.name ?? id,
          description: service?.presets?.[id]?.description ?? '',
          sandbox: service?.presets?.[id]?.sandbox,
          approval: service?.presets?.[id]?.approval,
        })),
      })
    }

    // 读：当前会话真正生效的权限预设（App 用它显示真值，别再靠"下发成功"猜）
    if (pathname === '/v1/session/permission' && method === 'GET') {
      const query = new URL(request.url).searchParams
      const sessionId = readSessionId(query.get('sessionId'))
      if (sessionId === undefined) return json(400, { status: 'error', error: { code: 'bad-id', message: '缺少 sessionId' } })
      const service = ctx.get('permissionPresets')
      const names = Array.isArray(service?.names) ? service.names : []
      const session = await resolveSessionObject(sessionId)
      if (session === undefined) {
        return json(404, { status: 'error', error: { code: 'session-not-found', message: `会话 ${sessionId} 不在活动列表里` } })
      }
      const current = typeof service?.current === 'function' ? service.current(session) : undefined
      return json(200, { status: 'success', sessionId, preset: current, available: names })
    }

    // 读：某个会话**真实生效**的模型档位 + 权限预设（App 切会话 / 桥接上线时精准刷一次）
    if (pathname === '/v1/session/state' && method === 'GET') {
      const query = new URL(request.url).searchParams
      const sessionId = readSessionId(query.get('sessionId'))
      if (sessionId === undefined) {
        return json(400, { status: 'error', error: { code: 'bad-id', message: '缺少 sessionId' } })
      }
      if (sessions() === undefined) {
        return json(503, { status: 'error', error: { code: 'unavailable', message: 'sessionController 服务缺失' } })
      }
      // 与 /v1/sessions 读同一份投影（同源同形），避免两处各读一套、界面互相打架
      let state = {}
      try {
        const value = await sessions().list({}, turnSignal())
        const item = (value?.items ?? []).find((entry) => entry.sessionId === sessionId)
        if (item !== undefined) state = sessionStateFields(item)
      } catch (error) {
        ctx.logger?.warn?.(`[app-bridge] session/state 读投影失败: ${String(error?.message ?? error)}`)
      }
      // 权限兜底：投影里没有时问 permissionPresets.current（与切换走的是同一条真值来源）
      if (state.permission === undefined) {
        const service = ctx.get('permissionPresets')
        const session = await resolveSessionObject(sessionId)
        if (session !== undefined && typeof service?.current === 'function') {
          try {
            const current = service.current(session)
            if (typeof current === 'string' && current.length > 0) state.permission = current
          } catch {
            /* 读不到就不给这个键：App 保持原值，不用空值覆盖 */
          }
        }
      }
      return json(200, { status: 'success', sessionId, ...state })
    }

    if (pathname === '/v1/session/permission' && method === 'POST') {
      const input = await body(request)
      const sessionId = readSessionId(input.sessionId)
      if (sessionId === undefined) return json(400, { status: 'error', error: { code: 'bad-id', message: '缺少 sessionId' } })
      const preset = typeof input.preset === 'string' ? input.preset.trim() : ''
      const service = ctx.get('permissionPresets')
      const names = Array.isArray(service?.names) ? service.names : []
      if (preset.length === 0) return json(400, { status: 'error', error: { code: 'bad-preset', message: '缺少 preset' } })
      if (names.length > 0 && !names.includes(preset)) {
        return json(400, {
          status: 'error',
          error: { code: 'unknown-preset', message: `未知权限预设 "${preset}"（可用：${names.join(', ')}）` },
        })
      }
      if (typeof service?.apply !== 'function') {
        return json(503, {
          status: 'error',
          error: { code: 'unsupported', message: 'permissionPresets.apply 不可用：宿主版本过旧或插件未加载' },
        })
      }
      // 真正的切换：与宿主内置 /permission 命令完全同一条路径（写 permission/preset
      // 会话事实 + 改沙箱模式 + 改审批策略）。具体实现见 switchSessionPermission，
      // 它与"每轮任务开头下发权限"共用同一段逻辑，避免两处再分叉。
      const switched = await switchSessionPermission(sessionId, preset)
      if (!switched.ok) {
        const notFound = (switched.reason ?? '').includes('不在活动列表')
        return json(notFound ? 404 : 400, {
          status: 'error',
          error: {
            code: notFound ? 'session-not-found' : 'apply-failed',
            message: switched.reason ?? `宿主未应用该预设（当前 ${switched.current ?? '未知'}）`,
          },
        })
      }
      return json(200, {
        status: 'success',
        sessionId,
        preset,
        current: switched.current,
        applied: true,
        live: switched.live === true,
      })
    }

    // ── 思考深度：立即切换（不必等下一轮对话才生效）─────────────
    if (pathname === '/v1/session/model' && method === 'POST') {
      const input = await body(request)
      const sessionId = readSessionId(input.sessionId)
      if (sessionId === undefined) return json(400, { status: 'error', error: { code: 'bad-id', message: '缺少 sessionId' } })
      if (sessions() === undefined) return json(503, { status: 'error', error: { code: 'unavailable', message: 'sessions() 缺失' } })
      const effort = input.reasoningEffort ?? input.reasoning_effort
      const model = typeof input.model === 'string' && input.model.length > 0 ? input.model : undefined
      // 宿主的 selectModel 必须知道具体模型：只给档位会报
      // "invalid exact model metadata for provider ... model undefined"。
      if (model === undefined) {
        return json(400, {
          status: 'error',
          error: { code: 'model-required', message: '必须同时指定 model（宿主的 selectModel 不接受只给档位）' },
        })
      }
      // 档位必须是该模型声明的档位之一，否则宿主侧会抛错并被静默忽略
      if (typeof effort === 'string' && effort.length > 0 && effort !== 'default') {
        const catalogValue = await catalog().catch(() => undefined)
        const declared = []
        for (const group of catalogValue?.groups ?? []) {
          for (const item of group.models ?? []) {
            if (item.id === model) {
              for (const e of item.reasoning?.efforts ?? []) declared.push(e.id)
            }
          }
        }
        if (declared.length > 0 && !declared.includes(effort)) {
          return json(400, {
            status: 'error',
            error: {
              code: 'unknown-effort',
              message: `模型 ${model} 不支持档位 "${effort}"（可用：${declared.join(', ')}）`,
            },
          })
        }
      }
      const provider = typeof input.provider === 'string' && input.provider.length > 0
        ? input.provider
        : await providerOf(model)
      try {
        const selected = await sessions().selectModel({
          sessionId,
          ...(provider === undefined ? {} : { provider }),
          model,
          ...(typeof effort === 'string' && effort.length > 0 && effort !== 'default' ? { reasoningEffort: effort } : {}),
        })
        return json(200, { status: 'success', sessionId, selected })
      } catch (error) {
        // 这里不再 swallow：把真实原因带回 App，用户才知道为什么没切过去
        return json(400, {
          status: 'error',
          error: { code: 'select-model-failed', message: String(error?.message ?? error) },
        })
      }
    }

    // /v1/sessions/<id>[/abort|/approve]
    if (pathname.startsWith('/v1/sessions/')) {
      const rest = pathname.slice('/v1/sessions/'.length)
      const [rawId, action] = rest.split('/')
      const sessionId = readSessionId(decodeURIComponent(rawId ?? ''))
      if (sessionId === undefined) return json(400, { status: 'error', error: { code: 'bad-id', message: '缺少会话 id' } })

      if (action === undefined && method === 'PATCH') {
        const input = await body(request)
        const title = typeof input.title === 'string' ? input.title : ''
        if (title.length === 0) return json(400, { status: 'error', error: { code: 'bad-title', message: '缺少 title' } })
        const value = await sessions().rename({ sessionId, title })
        titleCache.set(sessionId, value?.title ?? title)
        return json(200, { status: 'success', sessionId, title: value?.title ?? title })
      }

      if (action === undefined && method === 'DELETE') {
        if (workspaces() === undefined) return json(503, { status: 'error', error: { code: 'unavailable', message: 'workspaces() 缺失' } })
        await workspaces().archiveSession({ sessionId })
        return json(200, { status: 'success', sessionId, archived: true })
      }

      if (action === 'abort' && method === 'POST') {
        await sessions().cancel({ sessionId }, turnSignal())
        return json(200, { status: 'success', sessionId, aborted: true })
      }

      if (action === 'approve' && method === 'POST') {
        const input = await body(request)
        const approvalId = typeof input.approvalId === 'string' ? input.approvalId : ''
        const result = answerApproval(approvalId, input.action ?? 'allow')
        return json(200, {
          status: 'success',
          sessionId,
          approvalId,
          action: input.action ?? 'allow',
          settled: result.settled,
          delivered: result.delivered,
          deferred: result.deferred,
        })
      }
    }

    return json(404, { status: 'error', error: { code: 'not-found', message: `${method} ${pathname}` } })
  })

  /** GET /v1/plugins：已装插件清单。 */
  function pluginsPayload() {
    const rows = []
    for (const entry of loader.entries()) {
      if (entry.options?.group) continue
      rows.push({
        id: entry.id,
        name: entry.options.name,
        enabled: !entry.disabled,
        phase: entry.fiber === undefined ? null : ['pending', 'loading', 'active', 'failed', null, 'unloading'][entry.fiber.state] ?? null,
      })
    }
    return json(200, { status: 'success', count: rows.length, plugins: rows, data: rows })
  }

  /** POST /v1/sessions：新建会话（可带 workspace / title）。 */
  async function createSession(input) {
    if (sessions() === undefined) return json(503, { status: 'error', error: { code: 'unavailable', message: 'sessions() 缺失' } })
    const cwd = await resolveCwd(input.workspace)
    const created = await sessions().create(cwd === undefined ? {} : { cwd })
    const sessionId = created?.sessionId
    if (typeof sessionId !== 'string') return json(500, { status: 'error', error: { code: 'create-failed', message: '未拿到 sessionId' } })
    if (typeof input.title === 'string' && input.title.length > 0) {
      try {
        await sessions().rename({ sessionId, title: input.title })
        titleCache.set(sessionId, input.title)
      } catch {
        /* 重命名失败不影响建会话 */
      }
    }
    return json(200, { status: 'success', sessionId, id: sessionId, title: input.title ?? (await titleOf(sessionId)) })
  }

  /** POST /v1/agent/prompt：同步版，收完一轮再一次性返回。 */
  async function promptSync(input) {
    const started = await startTurn(input)
    const collected = await collectTurn(started)
    if (collected.error !== undefined) {
      return json(200, { status: 'error', error: { code: 'agent-error', message: collected.error }, choices: [] })
    }
    return json(200, {
      status: 'success',
      sessionId: started.sessionId,
      content: collected.content,
      reasoning: collected.reasoning,
      steps: collected.steps,
      choices: [{ index: 0, message: { role: 'assistant', content: collected.content }, finish_reason: 'stop' }],
    })
  }

  /** POST /v1/agent/prompt/stream：SSE 流式版（App 主用）。 */
  async function promptStream(input) {
    let started
    try {
      started = await startTurn(input)
    } catch (error) {
      return json(200, {
        status: 'error',
        error: {
          code: 'start-failed',
          message: String(error?.message ?? error),
          // 只留第一行堆栈位置，便于定位又不泄露路径细节
          where: String(error?.stack ?? '').split('\n')[1]?.trim() ?? '',
        },
        choices: [],
      })
    }
    const followAbort = new AbortController()
    const stream = new ReadableStream({
      start(controller) {
        void pumpSse(controller, started.sessionId, started.sinceSeq, followAbort.signal)
      },
      cancel() {
        // 手机/桥接断开 SSE 时停掉 DSH follow，别在后台白占着订阅。
        followAbort.abort()
      },
    })
    return new Response(stream, {
      status: 200,
      headers: {
        'content-type': 'text/event-stream; charset=utf-8',
        'cache-control': 'no-store',
        connection: 'keep-alive',
        'x-accel-buffering': 'no',
        ...CORS_HEADERS,
      },
    })
  }

  //#endregion

  /** 收完一轮（同步接口用）：复用 SSE 事件流，聚合成文本。 */
  async function collectTurn(started) {
    const result = { content: '', reasoning: '', steps: [], error: undefined }
    const followAbort = new AbortController()
    const stream = new ReadableStream({
      start(controller) {
        void pumpSse(controller, started.sessionId, started.sinceSeq, followAbort.signal)
      },
      cancel() {
        followAbort.abort()
      },
    })
    const reader = stream.getReader()
    const decoder = new TextDecoder()
    let buffer = ''
    const deadline = Date.now() + TURN_TIMEOUT_MS
    try {
      for (;;) {
        if (Date.now() > deadline) { result.error = 'timeout'; break }
        const { done, value } = await reader.read()
        if (done) break
        buffer += decoder.decode(value, { stream: true })
        let index
        while ((index = buffer.indexOf('\n\n')) >= 0) {
          const chunk = buffer.slice(0, index)
          buffer = buffer.slice(index + 2)
          let eventName = 'message'
          let dataLine = ''
          for (const line of chunk.split('\n')) {
            if (line.startsWith('event:')) eventName = line.slice(6).trim()
            else if (line.startsWith('data:')) dataLine += line.slice(5).trim()
          }
          if (dataLine.length === 0) continue
          let payload
          try { payload = JSON.parse(dataLine) } catch { continue }
          if (eventName === 'content') result.content += payload.content ?? ''
          else if (eventName === 'reasoning') result.reasoning += payload.content ?? ''
          else if (eventName === 'tool_start' || eventName === 'tool_end') result.steps.push({ event: eventName, ...payload })
          else if (eventName === 'error') result.error = payload.message
          else if (eventName === 'done') { return result }
        }
      }
    } finally {
      followAbort.abort()
      reader.releaseLock()
    }
    return result
  }

  ctx.logger?.info?.('[app-bridge] 已挂载 /v1/* 与 /health（手机 App 桥接接口）')
}
