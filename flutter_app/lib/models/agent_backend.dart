/// 通用 Agent 后端注册表（DSH 目前是第一个后端）。
///
/// 会话 id 约定：`<backend>:<rawSessionId>`（DSH 沿用历史前缀 `dsh:`），
/// 消息 id 同样以 `<backend>:` 开头。App 只通过这里判断会话属于哪个后端，
/// 新增框架时在 registry 里加一项即可；各后端的具体协议留在桥接适配器里。
class AgentBackendCapabilities {
  final bool steer;
  final bool queue;
  final bool cancel;
  final bool history;
  final bool rename;
  final bool archive;
  final bool images;
  final bool attachments;

  const AgentBackendCapabilities({
    this.steer = false,
    this.queue = false,
    this.cancel = false,
    this.history = false,
    this.rename = false,
    this.archive = false,
    this.images = false,
    this.attachments = false,
  });
}

class AgentBackends {
  static const String dsh = 'dsh';

  static const Map<String, AgentBackendCapabilities> registry = {
    dsh: AgentBackendCapabilities(
      steer: true,
      queue: true,
      cancel: true,
      history: true,
      rename: true,
      archive: true,
      images: true,
      attachments: true,
    ),
  };

  /// 从会话 id 或消息 id 里取后端名；不是已知 Agent 会话返回 null。
  static String? backendOf(String? sessionOrMessageId) {
    final id = sessionOrMessageId?.trim() ?? '';
    final i = id.indexOf(':');
    if (i <= 0) return null;
    final backend = id.substring(0, i);
    return registry.containsKey(backend) ? backend : null;
  }

  static bool isAgentSession(String? id) => backendOf(id) != null;

  /// 去掉 `<backend>:` 前缀，拿到给后端/桥接用的原始 sessionId。
  static String rawSessionId(String id) {
    final i = id.indexOf(':');
    return i < 0 ? id : id.substring(i + 1);
  }

  static String sessionIdFor(String backend, String rawSessionId) =>
      '$backend:$rawSessionId';

  static AgentBackendCapabilities capabilitiesOf(String? id) =>
      registry[backendOf(id)] ?? const AgentBackendCapabilities();

  /// 按能力位判断某个会话是否支持某项 UI 功能。
  /// 普通会话不归 AgentBackends 管，沿用原有行为（返回 true）。
  static bool supports(
    String? id,
    bool Function(AgentBackendCapabilities caps) pick,
  ) {
    final caps = registry[backendOf(id)];
    if (caps == null) return true;
    return pick(caps);
  }
}
