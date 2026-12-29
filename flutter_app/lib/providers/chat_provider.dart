import 'dart:async';
import 'dart:io' show InternetAddress, SocketException;
import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/material.dart';
import 'package:dio/dio.dart';
import 'package:uuid/uuid.dart';
import '../config/app_config.dart';
import '../models/agent_backend.dart';
import '../models/chat_message.dart';
import '../models/chat_session.dart';
import '../services/api_service.dart';
import '../services/asr_service.dart';
import '../services/e2e_service.dart';
import '../services/media_sync_service.dart';
import '../services/notification_service.dart';
import '../services/storage_service.dart';
import '../services/sync_service.dart';
import '../services/tts_service.dart';
import '../main.dart' show rootNavigatorKey;
import 'settings_provider.dart';

/// 一轮对话当前处在哪个阶段。
///
/// Agent 模式下这一轮分两段：先在电脑上执行（宿主），再把结果交给思考 API 润色。
/// 两段的"插话代价"完全不同 —— 执行阶段插话会丢掉正在跑的任务，润色阶段插话
/// 只是掐断一段便宜的文本生成，所以界面要按阶段决定"插话"能不能点。
enum TurnPhase { idle, executing, polishing }

/// 排队待发的消息。
class QueuedMessage {
  final String id;
  final String text;
  final List<String> attachments;
  /// 排队时一并带上的 Agent 图片（`{data, mediaType, name}`，data 为规范 base64）。
  /// 与 attachments 同理分工：那份随消息落库上云，这份只在真正发出时交给宿主。
  final List<Map<String, dynamic>> dshImages;
  final DateTime createdAt;
  /// 是否来自 DSH 会话自己的 Inbox（排队消息由 DSH 管理，可点击发送=插话）。
  final bool isDshQueue;
  /// DSH inbox 位置：queued（排队）/ steering（已插话、待下一步注入）。
  final String placement;

  const QueuedMessage({
    required this.id,
    required this.text,
    this.attachments = const [],
    this.dshImages = const [],
    required this.createdAt,
    this.isDshQueue = false,
    this.placement = '',
  });
}

/// DSH 镜像会话 live 旁观流的单个步骤缓冲（思考 / 正文 / 工具行动）。
class _DshLiveStepBuf {
  final int turn;
  final int step;
  String reasoning = '';
  String text = '';
  bool committed = false;

  _DshLiveStepBuf(this.turn, this.step);
}

/// 一条 DSH 助手「过程 + 正文」气泡的实时构建状态（与 DSH 网页同步）：
/// 按用户消息切段；插话消息到来时旧气泡封存保留、在用户消息下面开新气泡。
class _DshLiveSegment {
  final String sessionId;
  final String id;
  final int turn;
  DateTime startedAt;
  final ChatMessage message;
  final List<int> stepOrder = [];
  final Map<int, _DshLiveStepBuf> steps = {};
  final List<Map<String, dynamic>> timeline = [];
  final Map<String, int> actionIndex = {};
  final List<int> eventSeqs;
  /// 插话前无正文段并入时带来的思考文本（timeline 里已有其 thinking 条目）。
  String preReasoning = '';
  bool ended = false;
  /// 历史重载后恢复实时气泡时使用的列表位置提示；失效后按时间顺序插回。
  int restoreIndex = -1;
  /// 第一条 durable `assistant_message` 已固定本段气泡的创建时间；后续步骤不再漂移。
  bool assistantMessageTimeFixed = false;

  _DshLiveSegment({
    required this.sessionId,
    required this.id,
    required this.turn,
    required this.startedAt,
    required this.message,
    required this.eventSeqs,
  });
}

/// 插话前只有过程、没有正文的助手段：先暂存，等同一 turn 下一段助手出现时
/// 把它并入新气泡顶部（不单独留一个空气泡）。
class _DshLivePrefix {
  final String sessionId;
  final int turn;
  final String oldSegmentId;
  final List<Map<String, dynamic>> timeline;
  final List<int> eventSeqs;
  final String reasoning;
  final DateTime startedAt;
  final int steps;

  const _DshLivePrefix({
    required this.sessionId,
    required this.turn,
    required this.oldSegmentId,
    required this.timeline,
    required this.eventSeqs,
    required this.reasoning,
    required this.startedAt,
    required this.steps,
  });
}

class ChatProvider extends ChangeNotifier with WidgetsBindingObserver {
  final SettingsProvider settingsProvider;
  final ApiService _apiService = ApiService();
  final Dio _dispatchStatusDio = Dio(
    BaseOptions(
      connectTimeout: const Duration(seconds: 8),
      receiveTimeout: const Duration(seconds: 12),
    ),
  );
  final StorageService _storage = StorageService.instance;
  String _loadedAccountScope = '';
  // 本地失败证据只触发中继核对；它本身不等于 neverDispatched 的最终结论。
  final Set<String> _dispatchStatusEvidence = <String>{};
  final Set<String> _dispatchStatusChecksStarted = <String>{};
  final Set<String> _dispatchStatusChecksCompleted = <String>{};
  bool _isDisposed = false;

  /// 统一挡住「provider 已销毁之后还来通知界面」。
  ///
  /// ## 为什么改成在这里挡（2026-12-01）
  ///
  /// 这个类里有**好几条异步链路**：流式增量（`_notifyThrottled` 的 50ms 定时器）、
  /// 12 秒一次的后台同步、派发状态查询、SSE 订阅回调……它们都会 `await` 才回来。
  /// 用户在等待期间退出 App / 热重载 / 换账号时，provider 已被 dispose，
  /// 回调里的 `notifyListeners()` 会抛
  /// **「A ChatProvider was used after being disposed」**。
  ///
  /// 原来的做法是**在调用点各自判断** `_isDisposed` —— 但全类
  /// `notifyListeners()` 有 **75 处**调用，而判断只有 **2 处**（现在这两处仍保留，
  /// 因为它们在判断之后还有别的逻辑，不只是"要不要通知"）。
  /// 靠逐处补 if 是不可能补全的，漏一处就是一条运行时异常。
  ///
  /// `MusicPlayerProvider` 早就用同一招解决过同一个问题，那里注释写得很准：
  /// 「一处挡全部异步回调，比在 10 个方法里各写一遍 if 可靠」。
  ///
  /// ⚠️ 安全性：`ChatProvider` 的 `notifyListeners` 没有被外部直接调用
  /// （全仓搜过，唯一一处 `super.notifyListeners()` 是 `MusicPlayerProvider` 自己的），
  /// 所以这个 override 只影响类内部，不会改变任何外部行为。
  @override
  void notifyListeners() {
    if (_isDisposed) return;
    super.notifyListeners();
  }

  List<ChatSession> _sessions = [];
  ChatSession? _currentSession;
  List<ChatMessage> _messages = [];
  ChatMessage? _quotedMessage;
  bool _generating = false;
  /// 生成状态。
  ///
  /// 刻意用 setter 包一层：全文件有二十多处 `_isGenerating = false;`（各种
  /// 成功/失败/取消分支），每一处都手动重置阶段并推进排队队列太容易漏。
  /// 收口到这里，任何一条结束路径都会自动「阶段归 idle + 发下一条排队消息」。
  bool get _isGenerating => _generating;
  set _isGenerating(bool value) {
    final was = _generating;
    _generating = value;
    if (was && !value) {
      _turnPhase = TurnPhase.idle;
      // 一轮结束 = Agent 回话了：托盘图标该提示"有新的 Agent 回复"
      _markAgentUnread();
      _generatingMessageId = null;
      // 轮次结束才清归属：中途切会话不清，否则切回来会把这轮误当成"别人的"。
      _activeTurnSessionId = null;
      scheduleMicrotask(_dispatchNextQueued);
    } else if (!was && value) {
      _turnPhase = TurnPhase.polishing;
      _generatingMessageId = _lastStreamingAssistantId();
      // 开轮时记下归属会话（此刻 `_currentSession` 就是发起这一轮的那个）。
      _activeTurnSessionId = _currentSession?.id;
    }
  }

  /// 这一轮正在生成的那条 assistant 消息 id。
  ///
  /// 开轮时由 [_isGenerating] 的 setter 自动记下（三处开轮的形状都是
  /// 「先 `_messages.add(assistantMsg)` 再 `_isGenerating = true`，此刻列表末尾就是它），
  /// 一轮结束时清空。
  ///
  /// 用途只有一个：App 回到前台时拿它去云端核对「这一轮到底跑完没有」。
  ///
  /// ⚠️ 为什么不能用计时判断：用户 2026-11-18 明确说过有计划任务会跑**几小时**，
  /// 客户端计时定短了会把好任务判死。判据必须是服务端说了什么 —— 服务端开轮时
  /// 就落盘一条 `status='generating'` 的空占位，跑完**原地覆盖**成最终答案
  /// （见 `sync_service.dart` L941-952 的注释），所以「那条占位还是不是 generating」
  /// 就是最准的答案。
  String? _generatingMessageId;

  /// 取"这一轮正在生成的那条 assistant 消息 id"（列表末尾往回找第一条流式中的）。
  String? _lastStreamingAssistantId() {
    for (var i = _messages.length - 1; i >= 0; i--) {
      final m = _messages[i];
      if (m.role == MessageRole.assistant && m.isStreaming) return m.id;
    }
    return null;
  }
  StreamSubscription? _streamSub;
  CancelToken? _cancelToken;

  /// 当前轮次所处阶段（用于插话判定与界面提示）
  TurnPhase _turnPhase = TurnPhase.idle;

  /// 轮次编号：每开一轮 +1；SSE 事件按编号认领，过期事件一律丢弃
  int _turnSeq = 0;

  /// 正在跑的那一轮属于哪个会话。
  ///
  /// 切会话时**不取消流**：取消了这一轮就永远收不到 `done`，消息会永远停在
  /// streaming、`_isGenerating` 可能卡死（`#92` 的两难）。现在的策略是
  /// 「让它跑完，只是不刷当前界面」—— 靠这个 id 判断此刻该不该把过程、
  /// 生成状态、引用显示出来。
  String? _activeTurnSessionId;

  /// 现在看到的会话，是不是正在跑那一轮的会话。
  ///
  /// 没有活跃轮次时恒为 true（空闲状态不存在串台）。
  bool get isViewingActiveTurn =>
      _activeTurnSessionId == null || _activeTurnSessionId == _currentSession?.id;

  /// 宿主（电脑端 DSH）这一轮的**真实思考**文本，与 [ChatMessage.reasoningContent] 对应。
  ///
  /// 桥接把宿主的 `reasoning` 事件逐个 delta 包成 `💭 …` 的 step 事件发上来
  /// （见 lxai_bridge.py 的 on_step_callback），中继原样当 step 转发。以前 App 把它
  /// 和 `🔧/✓` 这类执行步骤一起塞进同一个字符串、还统一加了 `>` 引用前缀，于是
  /// "思维链"看起来是一串工具调用 —— 用户明确要求：思维链要显示 DSH 里那份思考。
  /// 现在按前缀分流：💭 进思考、其余进执行步骤，两个缓冲互不污染。
  final StringBuffer _harnessThinking = StringBuffer();

  /// 宿主这一轮的执行步骤（派发 / 工具调用 / 完成），单独展示，不混进思考。
  final List<String> _stepLog = <String>[];

  /// 与 [_stepLog] 一一对应的完整工具参数（没有详情的位置是空串）。
  /// 界面只显示一行摘要，点开才看完整内容；落库时按条截断，避免消息体积失控。
  final List<String> _stepDetails = <String>[];

  /// 本轮的**有序**过程时间线：思考 / 行动 / 提示 / 宿主原话，按发生顺序排列。
  ///
  /// 用户要求照 DSH 网页端的样子展示：思考一行、行动一行交错往下排，行动行可展开。
  /// 以前思考拼成一大段、步骤另列一块，顺序信息是丢的。
  final List<Map<String, dynamic>> _timeline = <Map<String, dynamic>>[];

  /// 落库时每条详情的长度上限（完整参数与工具输出可能很长，但也不能无限进云端）。
  static const int _stepDetailMaxChars = 16000;

  /// 润色阶段（服务端拿主模型总结执行结果）的思考，**不展示**。
  ///
  /// 它不是宿主那份思考（server.ts 的 reasoning 来自润色的那个模型），混进思维链
  /// 会让人以为"电脑端就是这么想的"。只有在完全没拿到宿主思考时才拿它兜底。
  final StringBuffer _polishThinking = StringBuffer();

  /// 每开一轮清空一次，避免上一轮的内容串到这一轮。
  void _resetTurnTrace() {
    _harnessThinking.clear();
    _stepLog.clear();
    _stepDetails.clear();
    _timeline.clear();
    _polishThinking.clear();
  }

  /// 宿主思考在 step 通道里的前缀（桥接侧 `f"💭 {txt}"`）。
  static const String _thinkingPrefix = '💭';

  /// 把宿主的一条 step 分流进时间线：`thinking` 是模型思考、`action` 是工具调用、
  /// `note` 是进度提示（🚀 派发 / ✓ 完成 / ❌ 报错）。
  ///
  /// [kind] 由桥接显式给出；老版本桥接没有这个字段时，退回按 `💭` 前缀判断。
  /// [detail] 是同一条步骤的完整参数（例如工具调用的原始 JSON），只做折叠展示用。
  void _absorbStep(String raw,
      {String detail = '', String kind = '', String tool = '', String status = '', String callId = ''}) {
    var text = raw;
    var resolvedKind = kind.trim();
    if (resolvedKind.isEmpty) {
      if (text.startsWith('$_thinkingPrefix ')) {
        resolvedKind = 'thinking';
        text = text.substring(_thinkingPrefix.length + 1);
      } else if (text.startsWith(_thinkingPrefix)) {
        resolvedKind = 'thinking';
        text = text.substring(_thinkingPrefix.length);
      } else {
        resolvedKind = 'note';
      }
    }
    text = text.trim();
    if (text.isEmpty) return;

    if (resolvedKind == 'thinking') {
      // 桥接一个 reasoning 事件 = 一段完整思考，段间补空行还原原文分段
      if (_harnessThinking.isNotEmpty) _harnessThinking.write('\n\n');
      _harnessThinking.write(text);
      if (_timeline.isNotEmpty && _timeline.last['kind'] == 'thinking') {
        _timeline.last['text'] = '${_timeline.last['text']}\n\n$text';
      } else {
        _timeline.add({'kind': 'thinking', 'text': text, 'tool': '', 'detail': ''});
      }
      return;
    }

    final trimmedDetail = detail.trim();
    final storedDetail = trimmedDetail.isEmpty
        ? ''
        : (trimmedDetail.length > _stepDetailMaxChars
            ? '${trimmedDetail.substring(0, _stepDetailMaxChars)}…（已截断）'
            : trimmedDetail);

    // 工具输出：折进**对应的行动行**（DSH 里工具输入与输出是同一行的展开内容），
    // 不新增一行，否则一个工具会占两行、看着比 DSH 还乱。
    //
    // 三级配对（越靠前越可靠）：
    //   1. callId —— DSH 的 `tool/result` 帧里**没有工具名**，只有 callId 能精确对上；
    //   2. 同名工具里最近一条还没有输出的；
    //   3. 最近一条还没有输出的行动行（结果在顺序上紧跟着它的调用）。
    // 第 3 级是兜底：插件在修好字段映射之前，结果帧带回来的工具名是 "tool"。
    if (resolvedKind == 'result') {
      var idx = callId.isNotEmpty
          ? _timeline.lastIndexWhere((e) =>
              e['kind'] == 'action' &&
              (e['callId'] ?? '').toString() == callId &&
              (e['result'] ?? '').toString().isEmpty)
          : -1;
      if (idx < 0 && tool.isNotEmpty && tool != 'tool') {
        idx = _timeline.lastIndexWhere((e) =>
            e['kind'] == 'action' &&
            e['tool']?.toString() == tool &&
            (e['result'] ?? '').toString().isEmpty);
      }
      if (idx < 0) {
        idx = _timeline.lastIndexWhere(
            (e) => e['kind'] == 'action' && (e['result'] ?? '').toString().isEmpty);
      }
      if (idx >= 0) {
        _timeline[idx]['result'] = storedDetail;
        if (status.isNotEmpty) _timeline[idx]['status'] = status;
        return;
      }
      // 实在找不到对应行动行（例如工具调用发生在旧版本桥接上）：退化成一条提示行
      _timeline.add({'kind': 'note', 'text': text, 'tool': '', 'detail': ''});
      return;
    }

    _stepLog.add(text);
    _stepDetails.add(storedDetail);
    _timeline.add({
      'kind': resolvedKind, // action / note
      'text': text,
      'tool': tool.trim(),
      'detail': storedDetail,
      if (callId.isNotEmpty) 'callId': callId,
    });
  }

  /// 宿主正在产出的**正文**（它对我们说的话）：目前只写进过程气泡的正文，
  /// 不重复塞进时间线 —— 用户给的结构图里它显示在思维链容器**下方**。
  /// 保留这个方法以便将来需要在时间线内联展示时复用。
  // ignore: unused_element
  void _absorbAgentText(String delta) {
    if (delta.isEmpty) return;
    if (_timeline.isNotEmpty && _timeline.last['kind'] == 'text') {
      _timeline.last['text'] = '${_timeline.last['text']}$delta';
    } else {
      _timeline.add({'kind': 'text', 'text': delta, 'tool': '', 'detail': ''});
    }
  }

  /// 流式期间**不要每来一个 chunk 就重建界面**。
  ///
  /// ⚠️ 这是"一卡一卡蹦字"的主因，跟缺渐显动画无关：后端吐多快就刷多快，
  /// 每刷一次都要整条消息列表 rebuild、气泡重新 layout、正文整段重新解析。
  /// 在这台机器上（2 核 4 线程）肉眼就是一顿一顿的。
  ///
  /// 攒 50ms 刷一次：肉眼看着是**平滑涌现**，而重建次数降一个量级。
  /// 50ms 是平衡点 —— 再短省不下多少，再长（>80ms）能看出"分批跳"。
  ///
  /// ⚠️ 收尾必须走 [_flushUiNow]：`done` / 出错 / 落库那一刻不能等定时器，
  ///    否则最后一段字会"卡在缓冲区里"，要等下一次任何通知才冒出来。
  Timer? _uiFlushTimer;
  bool _uiDirty = false;

  /// 流式增量用这个：合并成 50ms 一批再通知界面。
  void _notifyThrottled() {
    _uiDirty = true;
    _uiFlushTimer ??= Timer(const Duration(milliseconds: 50), () {
      _uiFlushTimer = null;
      if (!_uiDirty) return;
      _uiDirty = false;
      notifyListeners();
    });
  }

  /// 收尾时强制刷一次（取消待执行的定时器，别再多刷一次）。
  void _flushUiNow() {
    _uiFlushTimer?.cancel();
    _uiFlushTimer = null;
    if (!_uiDirty) return;
    _uiDirty = false;
    notifyListeners();
  }

  /// 把润色阶段的内容写进**回答气泡**（与过程消息分开的第二条消息，独立 id）。
  ///
  /// 为什么分开：用户要求"DSH 的过程"和"主聊天模型润色后的回答"是两个消息框 ——
  /// 以前润色结果直接覆盖过程消息的正文，答案会把过程顶掉，也看不到宿主原话。
  void _absorbAnswerDelta(String answerId, String contentDelta, String reasoningDelta) {
    if (answerId.isEmpty || (contentDelta.isEmpty && reasoningDelta.isEmpty)) return;
    ChatMessage? answer;
    for (final m in _messages) {
      if (m.id == answerId) {
        answer = m;
        break;
      }
    }
    if (answer == null) {
      answer = ChatMessage(
        id: answerId,
        sessionId: _currentSession?.id ?? '',
        role: MessageRole.assistant,
        content: '',
        isStreaming: true,
        // 回答气泡不是"过程"：不挂思考/执行步骤卡片
        isAgentMode: false,
      );
      _messages.add(answer);
      // 过程气泡到这里就写完了：让它的流式光标停下
      for (final m in _messages) {
        if (m.isStreaming && m.id != answerId) m.isStreaming = false;
      }
    }
    if (contentDelta.isNotEmpty) answer.content += contentDelta;
    if (contentDelta.isNotEmpty &&
        settingsProvider.settings.autoSpeakResponse) {
      TtsService.instance.feedResponseDelta(contentDelta);
    }
    if (reasoningDelta.isNotEmpty) {
      answer.reasoningContent = (answer.reasoningContent ?? '') + reasoningDelta;
    }
    // 内容立刻写进模型（字符串拼接本身不贵），**只是不立刻通知界面** ——
    // 贵的是 rebuild + 重新 layout + 重解析正文那一整套。
    _notifyThrottled();
  }

  /// 回答气泡收尾：内容以服务端给的最终版本为准，落库并推云端。
  void _finalizeAnswerMessage({
    required String answerId,
    required String answerContent,
    required String sessionId,
    int? elapsedSeconds,
    DateTime? startTime,
  }) {
    if (answerId.isEmpty) return;
    ChatMessage? answer;
    for (final m in _messages) {
      if (m.id == answerId) {
        answer = m;
        break;
      }
    }
    answer ??= ChatMessage(
      id: answerId,
      sessionId: sessionId,
      role: MessageRole.assistant,
      content: '',
      isAgentMode: false,
    );
    if (answerContent.trim().isNotEmpty) answer.content = answerContent;
    answer.isStreaming = false;
    answer.elapsedSeconds ??=
        (startTime != null ? DateTime.now().difference(startTime).inSeconds : null);
    if (!_messages.any((m) => m.id == answerId)) _messages.add(answer);
    _storage.saveMessage(answer);
    SyncService.instance.pushMessages(
      userId: settingsProvider.syncUserId,
      messages: [answer],
      clientSessionId: settingsProvider.clientSessionId,
    );
  }

  /// 组装一条执行记录：步骤优先用宿主回传的那份，详情用本地实时收集的那份
  /// （只有条数对得上才敢对齐，否则宁可不给详情，也不要把详情错配到别的步骤上）。
  AgentExecutionRecord _composeExecution({
    required String status,
    List<String>? relaySteps,
    String? rawOutput,
    String? timestamp,
  }) {
    final steps = (relaySteps != null && relaySteps.isNotEmpty)
        ? relaySteps
        : List<String>.from(_stepLog);
    final details = steps.length == _stepDetails.length
        ? List<String>.from(_stepDetails)
        : const <String>[];
    return AgentExecutionRecord(
      status: status,
      steps: steps,
      stepDetails: details,
      // 时间线只可能是本地实时收集的（服务端没有这份顺序信息）
      timeline: _timeline.map((e) => Map<String, dynamic>.from(e)).toList(),
      rawOutput: rawOutput,
      timestamp: timestamp,
    );
  }

  /// 本轮实时收集到的执行步骤（执行中给界面用；结束后以 message.agentExecution 为准）。
  ///
  /// 两个条件缺一不可：必须**正在生成**（结束后读消息里的 `agentExecution`，
  /// 不能读这份临时缓冲），而且**看的还是这一轮的会话**（`#92`：`_stepLog`
  /// 是全局单份，不挡就会「A 的思考跑进 B 的过程卡片」）。
  List<String> get liveSteps =>
      (_generating && isViewingActiveTurn) ? List<String>.unmodifiable(_stepLog) : const [];

  /// 与 [liveSteps] 一一对应的完整参数（折叠展示用）。
  List<String> get liveStepDetails => (_generating && isViewingActiveTurn)
      ? List<String>.unmodifiable(_stepDetails)
      : const [];

  /// 本轮实时收集的过程时间线（思考/行动/提示/宿主原话，按顺序）。
  List<Map<String, dynamic>> get liveTimeline => (_generating && isViewingActiveTurn)
      ? _timeline.map((e) => Map<String, dynamic>.from(e)).toList()
      : const [];

  /// 把当前会话视图按本地库重建（对账导入新版本后调用）。
  ///
  /// **生成中一律不动**：正在流式输出的那条消息还没落库，用库里的列表覆盖
  /// `_messages` 会让气泡当场消失（表现为"聊天气泡闪一下不见了"）。
  bool _sameMessages(List<ChatMessage> a, List<ChatMessage> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      final left = a[i];
      final right = b[i];
      if (left.id != right.id ||
          left.status != right.status ||
          left.content != right.content ||
          left.reasoningContent != right.reasoningContent ||
          left.isStreaming != right.isStreaming) {
        return false;
      }
    }
    return true;
  }

  bool _sameSessions(List<ChatSession> a, List<ChatSession> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      final left = a[i];
      final right = b[i];
      if (left.id != right.id ||
          left.title != right.title ||
          left.updatedAt != right.updatedAt ||
          left.summary != right.summary ||
          left.isSynced != right.isSynced ||
          left.archived != right.archived ||
          left.workspace != right.workspace) {
        return false;
      }
    }
    return true;
  }

  void _reloadCurrentSession() {
    if (_isGenerating) return;
    final oldSessions = _sessions;
    final oldMessages = _messages;
    final oldCurrentId = _currentSession?.id;
    final currentId = _currentSession?.id;
    _sessions = _storage.getAllSessions();
    if (currentId != null && _sessions.any((s) => s.id == currentId) && _storage.hasSession(currentId)) {
      _currentSession = _sessions.firstWhere((s) => s.id == currentId);
      _messages = _storage.getMessagesForSession(currentId);
    } else if (_sessions.isNotEmpty) {
      _currentSession = _sessions.first;
      _messages = _storage.getMessagesForSession(_sessions.first.id);
    }
    if (oldCurrentId != _currentSession?.id ||
        !_sameSessions(oldSessions, _sessions) ||
        !_sameMessages(oldMessages, _messages)) {
      notifyListeners();
    }
    _prefetchMediaForCurrentSession();
  }

  /// 断流后向电脑端"取回结果"：**分多次**，而不是打一枪就走。
  ///
  /// 为什么必须重试：SSE 断掉时电脑端那一轮常常还在跑（实测 DSH 还在思考时，
  /// 这一次对账必然落空）；而对账本身还可能被并发的同步挡掉
  /// （`pullAndMergeMessages` 里有 `_isSyncing` 闸门，直接 return 0、连回调都不进）。
  /// 中继会把这一轮跑完并按**同一个 messageId** 落库（server.ts 的 upsertMessage），
  /// 所以只要坚持重试就一定补得回来；超时才留一句如实的说明。
  Future<void> _retrieveInterruptedResult(String messageId) async {
    // 退避表：前 6 次 2 秒（电脑端通常几秒内出结果），随后 4 秒 ×10、8 秒 ×20、
    // 15 秒 ×14，合计约 6 分钟。为什么拉这么长：实测"宿主在等用户拍板"的那一轮
    // 可能要好几分钟才结束，而服务器跑完就会按同一个 messageId 落库 —— 窗口太短
    // 就会出现"答案 05:24:15 落库、客户端 05:24:0x 刚放弃"的错位（真实事故）。
    const delays = <int>[
      2, 2, 2, 2, 2, 2,
      4, 4, 4, 4, 4, 4, 4, 4, 4, 4,
      8, 8, 8, 8, 8, 8, 8, 8, 8, 8, 8, 8, 8, 8, 8, 8, 8, 8, 8, 8,
      15, 15, 15, 15, 15, 15, 15, 15, 15, 15, 15, 15, 15, 15,
    ];
    for (var attempt = 0; attempt < delays.length; attempt++) {
      await Future.delayed(Duration(seconds: delays[attempt]));
      final local = _storage.getMessageById(messageId);
      if (local == null) return; // 消息已被删除
      if (!ChatMessage.isRetrievalPlaceholder(local.content)) return; // 已经补上了
      if (_isDshMirrorSession(local.sessionId)) {
        // DSH 镜像会话的消息不落中继，取回只能重新拉 DSH 历史，由历史合并
        // 把 dsh:<sid>:seg:tN 认领到本地占位气泡上。
        if (_currentSession?.id == local.sessionId) {
          await refreshCurrentDshMirrorHistory(force: true);
        }
      } else {
        await SyncService.instance.pullAndMergeMessages(
          userId: settingsProvider.syncUserId,
          clientSessionId: settingsProvider.clientSessionId,
          onNewMessagesImported: _reloadCurrentSession,
        );
      }
      final after = _storage.getMessageById(messageId);
      if (after == null) return;
      if (!ChatMessage.isRetrievalPlaceholder(after.content)) {
        _reloadCurrentSession();
        return;
      }
    }
    final local = _storage.getMessageById(messageId);
    if (local != null && ChatMessage.isRetrievalPlaceholder(local.content)) {
      // Agent 模式下**不给**「重新生成」（那一轮可能已经在电脑上跑过了），所以那句
      // "也可以长按选重新生成"不能照抄 —— 否则用户按提示去长按，菜单里根本没有这一项。
      local.content = local.isAgentMode
          ? ChatMessage.interruptedTimeoutNoteAgent
          : ChatMessage.interruptedTimeoutNote;
      _storage.saveMessage(local);
      _reloadCurrentSession();
    }
  }

  /// 有「Agent 刚回了话但用户还没看」的未读（Windows 托盘图标用它变绿）
  ///
  /// 只在窗口不在前台时才真的显示（判定在 TrayService 里）；
  /// 回到前台由 main.dart 的 TrayStatusBinder 清掉。
  bool _hasUnreadAgent = false;
  bool get hasUnreadAgent => _hasUnreadAgent;

  /// 标记有新的 Agent 回复（本轮结束 / 收到另一端同步过来的消息时调用）
  void _markAgentUnread() {
    // 通知放在"已未读就提前返回"**之前**：`_hasUnreadAgent` 是给托盘小圆点用的
    // 幂等标记，而系统通知是"又发生了一件事"。若跟着那个标记一起被挡掉，
    // 用户把通知划掉之后，后续每一条回复都会静默无提醒 —— 那正是这条通知要解决的场景。
    _notifyNewReplyIfInBackground();
    if (_hasUnreadAgent) return;
    _hasUnreadAgent = true;
    notifyListeners();
  }

  /// 手机端在后台时补一条系统通知。
  ///
  /// ⚠️ **只在不看前台时发**：人就在盯着屏幕，再弹一条通知纯属打扰。
  /// 判据与 Windows 托盘的规则一致（`TrayService.sync` 里的
  /// `effectiveUnread = unreadMessage && !窗口在前台`）—— 只是那边看的是窗口焦点，
  /// 这边看的是 App 生命周期。
  ///
  /// 桌面端不受影响：`showNewReply` 内部只对 Android 生效。
  void _notifyNewReplyIfInBackground() {
    final state = WidgetsBinding.instance.lifecycleState;
    // resumed = 前台可见；null（还没跑起来）也当作没在看，避免漏通知
    if (state == AppLifecycleState.resumed) return;

    final session = _currentSession;
    final title = (session?.title ?? '').trim();
    // 取最后一条**有内容**的回复做摘要：正在流式的那条还没写完，摘要会是空的
    String snippet = '';
    for (final m in _messages.reversed) {
      if (m.role != MessageRole.assistant) continue;
      final text = m.content.trim();
      if (text.isEmpty || m.isStreaming) continue;
      snippet = text.replaceAll('\n', ' ');
      if (snippet.length > 120) snippet = '${snippet.substring(0, 120)}…';
      break;
    }

    unawaited(NotificationService.instance.showNewReply(
      sessionId: session?.id ?? '',
      title: title.isEmpty ? 'LxAI · Agent 回复好了' : title,
      body: snippet,
    ));
  }

  /// 清掉未读（窗口回到前台时调用；手机端同时撤掉那条新回复通知）
  void clearAgentUnread() {
    if (!_hasUnreadAgent) return;
    _hasUnreadAgent = false;
    // 已经回到 App 了，通知栏里那条"回复好了"就没必要再挂着
    unawaited(NotificationService.instance.cancelNewReply());
    notifyListeners();
  }

  /// 正在等待用户拍板的审批请求（宿主执行敏感操作前）
  Map<String, dynamic>? _pendingApproval;
  Map<String, dynamic>? get pendingApproval => _pendingApproval;

  /// 应用内授权弹窗是否已经打开（避免重复堆叠）
  bool _approvalDialogOpen = false;

  /// 记录一条待处理的授权：更新状态 + 弹窗 + 系统通知
  void _setPendingApproval(Map<String, dynamic> approval) {
    // 后台那一轮（属于别的会话）的授权弹窗不要弹到当前界面上：
    // 用户在 B 聊天，突然跳出 A 的「是否允许执行 xxx」是纯惊吓。
    // 切回原会话时 refreshPendingQuestions() 会重新从服务端拉到它。
    if (!isViewingActiveTurn) return;
    final sameId = _pendingApproval?['approvalId']?.toString() == approval['approvalId']?.toString();
    _pendingApproval = approval;
    notifyListeners();
    if (sameId) return;

    final approvalId = approval['approvalId']?.toString() ?? '';
    final tool = approval['tool']?.toString() ?? '敏感操作';

    // 系统通知：App 不在前台时这是唯一能提醒到的渠道
    NotificationService.instance.showApprovalRequest(approvalId: approvalId, tool: tool);
    // 应用内弹窗：无论在哪个页面都能跳出来
    _presentApprovalDialog(tool, approval['reason']?.toString().trim() ?? '');
  }

  /// 用根导航器弹授权对话框（与"被顶下线"弹窗同一套机制，跨页面可见）
  void _presentApprovalDialog(String tool, [String reason = '']) {
    if (_approvalDialogOpen) return;
    final ctx = rootNavigatorKey.currentContext;
    if (ctx == null) {
      debugPrint('[ChatProvider] 暂无可用的根上下文，授权改为内联卡片展示');
      return;
    }
    _approvalDialogOpen = true;
    showDialog<void>(
      context: ctx,
      barrierDismissible: false,
      builder: (dialogCtx) => AlertDialog(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
        title: const Row(
          children: [
            Icon(Icons.gpp_maybe_outlined, color: Color(0xFFF59E0B), size: 24),
            SizedBox(width: 8),
            Text('电脑端等待授权', style: TextStyle(fontSize: 17, fontWeight: FontWeight.bold)),
          ],
        ),
        content: Text(
          '本地 Agent 想执行：$tool\n'
          '${reason.isEmpty ? '' : '原因：$reason\n'}\n'
          '允许只对**这一次**操作生效，不会改变你选择的权限预设。',
          style: const TextStyle(fontSize: 13),
        ),
        actions: [
          TextButton(
            onPressed: () async {
              Navigator.of(dialogCtx).pop();
              await resolveApproval('deny');
            },
            child: const Text('拒绝'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: const Color(0xFFF59E0B)),
            onPressed: () async {
              Navigator.of(dialogCtx).pop();
              await resolveApproval('allow');
            },
            child: const Text('允许本次'),
          ),
        ],
      ),
    ).whenComplete(() => _approvalDialogOpen = false);
  }

  /// 排队中等待自动发送的消息
  final List<QueuedMessage> _queue = [];

  /// DSH 镜像会话的 Inbox（由电脑端 DSH session/state 返回）：
  /// next-turn=queued、next-step=steering。只有当前打开的是 DSH 镜像会话且
  /// App 本地没有在生成时才展示这一份；普通会话仍用上面的本地 _queue。
  List<QueuedMessage> _dshQueueMessages = [];
  bool _dshMirrorRunning = false;
  bool _dshQueueFetching = false;
  Timer? _dshQueueTimer;
  /// 当前正在显示的 DSH 镜像会话实时过程气泡（电脑发起的轮次 / 被 DSH
  /// 接管的排队与插话轮次）。只有当前打开的镜像会话会消费 dsh_stream。
  String? _dshLiveSessionId;
  _DshLiveSegment? _dshLiveSeg;
  _DshLivePrefix? _dshLivePrefix;
  _DshLiveSegment? _dshLivePendingPrefixSegment;

  Timer? _periodicSyncTimer;

  ChatProvider(this.settingsProvider) {
    _storage.cleanOrphanData().then((_) => loadSessions());
    _startPeriodicSync();
    _startDshQueuePolling();
    // 前台/后台切换要监听：Android 在 App 切到后台时会**冻结 Flutter 的 Timer**，
    // 那段时间一轮同步都不会跑。等用户切回来，计时器才恢复，而且还要再等一个
    // 周期 —— 表现就是「改完名放下手机，要等下次打开 App 才看到新名字」。
    // 所以切回前台立刻补跑一轮，等价于「服务器推了一个我在线的信号」。
    WidgetsBinding.instance.addObserver(this);
    // 启动时也立刻跑一轮，不等第一个 12 秒（否则刚打开 App 的头 12 秒什么都不同步）。
    unawaited(refreshPendingQuestions());
    unawaited(refreshPendingApprovals());
    _silentSyncFromServer();
    // 消息/审批类事件走推送通道：审批不再依赖"正好有 SSE 在流"，
    // 另一端的新消息也能立刻拉取，而不是等下一轮 12 秒轮询。
    settingsProvider.chatPushHandler = _handlePushEvent;
  }

  /// App 回到前台 → 立刻同步一轮。
  ///
  /// 为什么不是"只靠 12 秒轮询"：Android 会把后台 App 的 Timer 冻住，
  /// 后台期间离线攒下的会话/消息/删除动作都得等切回来才补。这里让"切回来"
  /// 本身成为一个触发点，用户感知就是「一打开就是最新的」。
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      if (_isGenerating) {
        // 还停在「生成中」：先去云端核对这一轮到底跑完没有。
        //
        // 卡死的形状（用户 2026-10-24、2026-11-18 两次实测）：流断了
        // （顶号 / 切后台被杀 / 网络断）但 `done` 没到 → 标志位永远是 true →
        // 这里原本的 `if (!_isGenerating)` 过不去 → 界面永久停在
        // 「正在深度思考中」，只有杀进程能救。
        unawaited(_reconcileGeneratingTurn());
      } else {
        _silentSyncFromServer();
      }
      unawaited(refreshDshMirrorQueueState());
      // 回到前台也补一次 DSH 镜像按需历史：后台期间电脑端跑完的轮次（含
      // 思考/工具过程）及时升级成富过程气泡；不是镜像会话时函数自己会 return。
      unawaited(refreshCurrentDshMirrorHistory(force: true));
    }
  }

  /// 「生成中」回到前台时，核对这一轮是否已经在服务端跑完了。
  ///
  /// 判据完全来自服务端，**不是计时**：拉一轮之后，本地那条同 id 的占位会被
  /// 「云端更长就覆盖」这条规则更新（`sync_service.dart` L890），于是
  /// `status` 和 `content` 都会反映服务端的真实进度。
  ///
  /// · 还是 `generating` / 内容还是空 → **保持生成中**（几小时的长任务照等，不误杀）
  /// · 已 `completed` 且有正文 → **收口**：清标志（setter 会顺带归阶段、推进排队队列），
  ///   再用落盘后的消息刷一次列表
  Future<void> _reconcileGeneratingTurn() async {
    final targetId = _generatingMessageId;
    if (targetId == null || targetId.isEmpty) {
      // 拿不到 id（理论上不该发生）→ 退回普通同步，至少把界面推起来
      _silentSyncFromServer();
      return;
    }
    try {
      await SyncService.instance.pullAndMergeMessages(
        userId: settingsProvider.syncUserId,
        clientSessionId: settingsProvider.clientSessionId,
      );
    } catch (_) {
      return; // 拉不到就维持现状，下次回前台再试
    }
    final sid = _currentSession?.id;
    if (sid == null) return;
    // 直接读落盘结果：回调里的 `if (_isGenerating) return` 只挡界面刷新，不挡写盘
    final matched = _storage
        .getMessagesForSession(sid)
        .where((m) => m.id == targetId)
        .toList();
    if (matched.isEmpty) return;
    final m = matched.first;
    final finished = m.status != 'generating' && m.content.trim().isNotEmpty;
    if (!finished) return; // 服务端还在跑 → 什么都不动

    _generatingMessageId = null;
    _isGenerating = false; // setter 收口：阶段归 idle、标未读、推进排队队列
    _messages = _storage.getMessagesForSession(sid);
    notifyListeners();
  }

  /// 来自推送长连接的事件（消息 / 审批）
  void _handlePushEvent(String event, Map<String, dynamic> data) {
    switch (event) {
      case 'chat_completed':
      case 'messages_updated':
      case 'receive_message':
      case 'agent_task_finished':
        // 有变化就立刻对一次账（拉取本身是幂等的"只导入本地没有的"）；
        // 这几类都意味着"另一端有新的 Agent 内容进来了" → 托盘标未读
        if (!_isGenerating) {
          _markAgentUnread();
          _silentSyncFromServer();
        }
        return;
      case 'message_deleted':
        // 删除是用户主动行为，不该点亮"有新回复"
        if (!_isGenerating) _silentSyncFromServer();
        return;
      case 'session_deleted':
        // 另一台设备删了会话 → 服务端广播（带明确的 sessionId）→ 本机跟着删。
        //
        // 这跟「对账时发现云端没有它」是两回事：那个是推测、会误删（2026-10-22
        // 删掉整段对话的就是它）；这个是**明确的指令**，带 id，有才删、没有就不动。
        // 发起删除的那台自己也会收到（推送通道发全部设备），此时它已经删过了，
        // 下面那句 `_sessions.any(...)` 会返回 false，自然就跳过了 —— 幂等。
        final deletedSid = data['sessionId']?.toString() ?? '';
        if (deletedSid.isNotEmpty && _sessions.any((s) => s.id == deletedSid)) {
          unawaited(_applyRemoteSessionDeleted(deletedSid));
        } else if (!_isGenerating) {
          _silentSyncFromServer();
        }
        return;
      case 'sessions_updated':
        // 另一台设备新建/改名了会话（服务端在 /api/sync-sessions 里发的信号）。
        // 收到就立刻对一次账，不用等 12 秒一次的轮询 —— 那正是"新建了要过一会儿
        // 才在另一台出现"的来源。
        if (!_isGenerating) _silentSyncFromServer();
        return;
      case 'dsh_messages':
      case 'dsh_stream':
      case 'agent_waiting_approval':
      case 'agent_approval_resolved':
      case 'agent_question':
      case 'agent_question_resolved':
        // E2E（§10.4）：桥接推送的事件必须先验签 `data.bridgeMsg`（或
        // `data.approval.bridgeMsg`）再消费；dsh_stream / dsh_messages 用
        // bridgeMsg 里的原始 sessionId（自行拼 dsh: 前缀）与 events / messages。
        // 验签是异步的：串行进队列，保证 dsh_stream 帧按到达顺序应用。
        _enqueueBridgePush(() => _handleBridgePushEvent(event, data));
        return;
      case 'push_connected':
        // 推送通道刚连上（含断线重连）：断线期间挂起的选择框/审批要补出来
        unawaited(refreshPendingQuestions());
        unawaited(refreshPendingApprovals());
        return;
      default:
    }
  }

  /// 桥接推送事件的串行队列：验签是异步的，串行执行保证 dsh_stream 等帧按到达顺序应用。
  Future<void> _bridgePushChain = Future<void>.value();

  void _enqueueBridgePush(Future<void> Function() task) {
    _bridgePushChain = _bridgePushChain.then((_) => task()).catchError((Object e) {
      debugPrint('[ChatProvider] 桥接推送事件处理异常: $e');
    });
  }

  /// 取推送事件里的桥接签名消息：`data.bridgeMsg` 或 `data.approval.bridgeMsg`（§7.4）。
  dynamic _extractBridgeMsg(Map<String, dynamic> data) {
    final top = data['bridgeMsg'];
    if (top is Map) return top;
    final approval = data['approval'];
    if (approval is Map && approval['bridgeMsg'] is Map) return approval['bridgeMsg'];
    return null;
  }

  /// 把验签通过的审批消息（waiting_approval 或 approval_requested）规整成卡片数据。
  Map<String, dynamic>? _approvalFromVerified(Map<String, dynamic> body) {
    final approval = body['approval'];
    if (approval is Map) {
      final m = Map<String, dynamic>.from(approval);
      if (body['taskId'] != null) m['taskId'] = body['taskId'];
      return m;
    }
    if (body['approvalId'] != null) {
      return <String, dynamic>{
        'approvalId': body['approvalId'],
        'sessionId': body['sessionId'],
        'tool': body['tool'],
        'reason': body['reason'],
        'state': body['state'] ?? (body['deferred'] == true ? 'orphaned' : 'pending'),
        'deferred': body['deferred'] == true,
        if (body['taskId'] != null) 'taskId': body['taskId'],
      };
    }
    return null;
  }

  /// 处理需要验签的桥接推送事件（§10.4）：验签失败/缺签名一律丢弃并打日志，不应用数据。
  Future<void> _handleBridgePushEvent(String event, Map<String, dynamic> data) async {
    switch (event) {
      case 'dsh_messages':
        // 2026-12-23：电脑端 DSH 的新消息由中继实时转发过来（中继不存，直接带消息体）。
        // 目录变化走 sessions_updated；这个事件专带消息，收到就落本地缓存。
        // E2E：只采信 bridgeMsg 里的 sessionId（DSH 原始 id）与 messages。
        final verified = await E2eService.instance.verifyBridgeMessage(
          _extractBridgeMsg(data),
          allowExactDuplicate: false,
        );
        if (!verified.ok) {
          debugPrint('[E2E] 丢弃未通过验签的 dsh_messages: ${verified.code} ${verified.error}');
          return;
        }
        final body = verified.body!;
        var rawSid = body['sessionId']?.toString() ?? '';
        if (rawSid.startsWith('dsh:')) rawSid = rawSid.substring(4);
        final sid = 'dsh:$rawSid';
        final rawList = body['messages'];
        if (rawSid.isNotEmpty && rawList is List) {
          final incoming = <ChatMessage>[];
          for (final item in rawList) {
            if (item is Map) {
              try {
                final m = ChatMessage.fromMap(Map<String, dynamic>.from(item));
                if (m.id.isNotEmpty &&
                    (m.content.trim().isNotEmpty ||
                        m.agentExecution != null ||
                        (m.reasoningContent?.trim().isNotEmpty ?? false))) {
                  incoming.add(m);
                }
              } catch (_) {}
            }
          }
          if (incoming.isNotEmpty) await _applyLiveDshMessages(sid, incoming);
        }
        return;
      case 'dsh_stream':
        // 2026-12-25：电脑端 DSH 自己发起的轮次（以及 App 发进队列后被 DSH
        // 接管的轮次）的实时过程帧：占位 / 思考 / 工具步骤 / 正文增量。
        // E2E：只采信 bridgeMsg 里的 sessionId（DSH 原始 id）与 events。
        final verified = await E2eService.instance.verifyBridgeMessage(
          _extractBridgeMsg(data),
          allowExactDuplicate: false,
        );
        if (!verified.ok) {
          debugPrint('[E2E] 丢弃未通过验签的 dsh_stream: ${verified.code} ${verified.error}');
          return;
        }
        final body = verified.body!;
        var rawSid = body['sessionId']?.toString() ?? '';
        if (rawSid.startsWith('dsh:')) rawSid = rawSid.substring(4);
        final sid = 'dsh:$rawSid';
        final rawEvents = body['events'];
        if (rawSid.isNotEmpty && rawEvents is List) {
          final events = <Map<String, dynamic>>[];
          for (final e in rawEvents) {
            if (e is Map) events.add(Map<String, dynamic>.from(e));
          }
          if (events.isNotEmpty) {
            await _applyDshLiveEvents(sid, events);
          }
        }
        return;
      case 'agent_question':
        final verified = await E2eService.instance.verifyBridgeMessage(_extractBridgeMsg(data));
        if (!verified.ok) {
          debugPrint('[E2E] 丢弃未通过验签的 agent_question: ${verified.code} ${verified.error}');
          return;
        }
        final body = verified.body!;
        final rawQuestions = body['questions'];
        final questionId = body['questionId']?.toString() ?? '';
        if (questionId.isNotEmpty && rawQuestions is List) {
          _setPendingQuestion({
            'questionId': questionId,
            'sessionId': body['sessionId'],
            'questions': rawQuestions,
            // pending / waiting（仍在等，本轮不会交给模型）/ orphaned（本轮已中止 → 续跑）
            'state': body['state']?.toString() ?? (body['deferred'] == true ? 'orphaned' : 'pending'),
            'deferred': body['deferred'] == true,
          });
        }
        return;
      case 'agent_waiting_approval':
        final verified = await E2eService.instance.verifyBridgeMessage(_extractBridgeMsg(data));
        if (!verified.ok) {
          debugPrint('[E2E] 丢弃未通过验签的 agent_waiting_approval: ${verified.code} ${verified.error}');
          return;
        }
        final normalized = _approvalFromVerified(verified.body!);
        if (normalized == null) return;
        _setPendingApproval({
          ...normalized,
          if (data['messageId'] != null) 'messageId': data['messageId'],
        });
        return;
      case 'agent_approval_resolved':
        final msg = _extractBridgeMsg(data);
        if (msg is! Map) {
          // resolved 事件同样必须由桥接签名（中继本地裁决产生的未签名广播会被
          // 桥接随后补发的签名 approval_closed/question_resolved 取代）。
          // 缺签名直接丢弃，否则中继可伪造一条关闭事件把本地审批卡片消掉。
          debugPrint('[E2E] 丢弃缺少 bridgeMsg 的 agent_approval_resolved');
          return;
        }
        final verified = await E2eService.instance.verifyBridgeMessage(msg);
        if (!verified.ok) {
          debugPrint('[E2E] 丢弃未通过验签的 agent_approval_resolved: ${verified.code} ${verified.error}');
          return;
        }
        dismissApproval();
        return;
      case 'agent_question_resolved':
        final msg = _extractBridgeMsg(data);
        if (msg is! Map) {
          debugPrint('[E2E] 丢弃缺少 bridgeMsg 的 agent_question_resolved');
          return;
        }
        final verified = await E2eService.instance.verifyBridgeMessage(msg);
        if (!verified.ok) {
          debugPrint('[E2E] 丢弃未通过验签的 agent_question_resolved: ${verified.code} ${verified.error}');
          return;
        }
        dismissQuestion();
        return;
      default:
    }
  }

  void _startPeriodicSync() {
    _periodicSyncTimer?.cancel();
    _periodicSyncTicks = 0;
    _periodicSyncTimer = Timer.periodic(const Duration(seconds: 12), (_) {
      _periodicSyncTicks++;
      // 每 10 分钟重发一次待办通知（同一个通知 id，只是刷新时间）：
      // 用户可能把通知清过、或手机重启过，而电脑端还在等 —— 这类"卡住"的状态
      // 必须持续可见（用户明确要求：别因为划掉通知就消失）。
      if (_periodicSyncTicks % 50 == 0) _refreshPendingNotifications();
      // 每 12 秒对一次"挂起的选项框 / 审批"：推送通道半死时这是唯一的活路。
      //
      // 以前只在 App 启动和收到 `push_connected` 时各拉一次。可是推送通道一旦
      // 半死（TCP 半开，`onDone` 不触发，`_pushConnected` 永远是 true），
      // 这两个时机都不会再出现 —— 选择框就永远到不了。实测症状（2026-10-22 凌晨）：
      // 手机上发起、框只出在电脑上，手机等到过期都没见过它。
      // 两个调用内部都有幂等短路（已有挂起项时直接 return，不发请求），所以
      // 每 12 秒问一次的开销可以忽略。
      unawaited(refreshPendingQuestions());
      unawaited(refreshPendingApprovals());
      // 推送通道只负责"推"，它丢了的那些还得靠这里的对账补 —— 所以**不再因为
      // 推送已连上就把轮询降到 60 秒**。以前那行是
      // `if (pushConnected && _periodicSyncTicks % 5 != 0) return;`，
      // 于是"另一端改了名，这一端最多要等一分钟才看见"，而推送一断（手机端一直连不上）
      // 就彻底靠这一分钟一次的轮询兜着。
      if (!_isGenerating) _silentSyncFromServer();
    });
  }

  /// DSH 镜像会话轮询自己的 Inbox 状态（排队消息 / running）。
  /// 只查当前打开的镜像会话，2 秒一次；切到普通会话时回调里直接返回，不发请求。
  void _startDshQueuePolling() {
    _dshQueueTimer?.cancel();
    _dshQueueTimer = Timer.periodic(const Duration(seconds: 2), (_) {
      if (WidgetsBinding.instance.lifecycleState == AppLifecycleState.paused) return;
      if (!_currentIsDshMirror) return;
      unawaited(refreshDshMirrorQueueState());
    });
  }

  /// 重新弹出挂起中的选择框 / 审批通知（幂等：同一个 id 只是刷新）。
  void _refreshPendingNotifications() {
    final question = _pendingQuestion;
    if (question != null) {
      final items = _pendingQuestionItems;
      final head = items.isEmpty
          ? '电脑端 Agent 提了一个问题'
          : (items.first['header'] ?? items.first['question'] ?? '电脑端 Agent 提了一个问题').toString();
      NotificationService.instance.showQuestionRequest(
        questionId: question['questionId']?.toString() ?? '',
        title: '电脑端 Agent 在等你选择',
        body: head.length > 90 ? '${head.substring(0, 90)}…' : head,
      );
    }
    final approval = _pendingApproval;
    if (approval != null) {
      NotificationService.instance.showApprovalRequest(
        approvalId: approval['approvalId']?.toString() ?? '',
        tool: approval['tool']?.toString() ?? '敏感操作',
      );
    }
  }

  int _periodicSyncTicks = 0;

  @override
  void dispose() {
    // ⚠️ `_isDisposed = true` 必须是**第一行**：下面几行都会触发取消动作，
    // 而它们的回调可能立刻就回来调 `notifyListeners()`。
    // 先置位，[notifyListeners] 的 override 就会把这些迟到通知挡掉。
    _isDisposed = true;
    _periodicSyncTimer?.cancel();
    _periodicSyncTimer = null;
    _dshQueueTimer?.cancel();
    _dshQueueTimer = null;
    // 2026-12-01 补：原来只取消了 `_periodicSyncTimer`，另外两个资源漏了 ——
    // ① `_uiFlushTimer`：流式增量的 50ms 合并定时器，它的回调会
    //    `notifyListeners()`（见 `_notifyThrottled`）。不取消的话，
    //    dispose 后最多再跑一次，抛出「used after being disposed」。
    // ② `_streamSub`：SSE 订阅。不取消的话流还开着，服务端继续推、
    //    我们继续处理一个已经没人看的会话 —— 白耗流量，且回调会踩空状态。
    _uiFlushTimer?.cancel();
    _uiFlushTimer = null;
    _uiDirty = false;
    _streamSub?.cancel();
    _streamSub = null;
    _cancelToken?.cancel('provider disposed');
    _cancelToken = null;
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  Future<bool> isNetworkOnline() async {
    if (kIsWeb) return true;
    try {
      final ep = settingsProvider.activeEndpoint?.endpoint;
      if (ep != null && ep.isNotEmpty) {
        final uri = Uri.tryParse(ep);
        if (uri != null && uri.host.isNotEmpty) {
          if (uri.host == 'localhost' || uri.host == '127.0.0.1') return true;
          try {
            final res = await InternetAddress.lookup(uri.host).timeout(const Duration(milliseconds: 1200));
            if (res.isNotEmpty) return true;
          } catch (_) {}
        }
      }
      final res = await InternetAddress.lookup('dns.alidns.com').timeout(const Duration(milliseconds: 1200));
      return res.isNotEmpty;
    } catch (_) {
      try {
        final res2 = await InternetAddress.lookup('223.5.5.5').timeout(const Duration(milliseconds: 1000));
        return res2.isNotEmpty;
      } catch (_) {
        return false;
      }
    }
  }

  List<ChatSession> get sessions => _sessions;
  ChatSession? get currentSession => _currentSession;
  List<ChatMessage> get messages => _messages;
  ChatMessage? get quotedMessage => _quotedMessage;

  /// 给界面看的「当前会话是否在生成」。
  ///
  /// 用 [isViewingActiveTurn] 收窄：原会话那一轮在后台继续跑时，切到别的会话后
  /// 输入框不该一直显示「生成中」（那会让用户以为 B 也在跑）。内部逻辑仍然用
  /// 私有的 `_isGenerating`（全局），排队/收尾不受影响。
  bool get isGenerating => _isGenerating && isViewingActiveTurn;

  /// 当前轮次阶段
  TurnPhase get turnPhase => _turnPhase;

  /// 是否正在电脑上执行（宿主）。此时插话会打断正在跑的本地任务。
  bool get isAgentExecuting => _turnPhase == TurnPhase.executing;

  /// 现在插话是否安全：非执行阶段都可以（纯 API 对话、或已经在润色）。
  bool get canInterject => !_isGenerating || _turnPhase != TurnPhase.executing;

  bool get _currentIsDshMirror => _isDshMirrorSession(_currentSession?.id);

  /// 当前打开的会话是不是 DSH 镜像会话（给输入栏决定是否跳过本地插话弹窗用）。
  bool get isCurrentSessionDshMirror => _currentIsDshMirror;

  /// 通用 Agent 会话标识（DSH 是当前唯一后端；以后其他后端也走这里）。
  bool get isCurrentSessionAgent => _currentIsDshMirror;

  /// 电脑端 DSH 当前会话是否正在跑一轮（App 本地没在等 SSE 时也能知道）。
  bool get isAgentRunning =>
      _currentIsDshMirror &&
      _dshMirrorRunning &&
      AgentBackends.supports(_currentSession?.id, (c) => c.cancel);
  bool get isDshMirrorRunning => isAgentRunning;

  /// 当前展示的排队列表是不是 DSH 自己的 Inbox（而不是 App 本地队列）。
  bool get queuedIsAgent =>
      _currentIsDshMirror &&
      !_isGenerating &&
      AgentBackends.supports(_currentSession?.id, (c) => c.queue);
  bool get queuedIsDsh => queuedIsAgent;

  bool get currentSupportsSteer =>
      AgentBackends.supports(_currentSession?.id, (c) => c.steer);
  bool get currentSupportsImages =>
      AgentBackends.supports(_currentSession?.id, (c) => c.images);
  bool get currentSupportsAttachments =>
      AgentBackends.supports(_currentSession?.id, (c) => c.attachments);

  /// 排队中的消息：DSH 镜像会话直接显示 DSH Inbox，其它情况用本地队列。
  List<QueuedMessage> get queuedMessages =>
      queuedIsDsh ? List.unmodifiable(_dshQueueMessages) : List.unmodifiable(_queue);
  int get queuedCount => queuedMessages.length;

  /// 加入排队：当前这轮结束后自动发出
  void enqueueMessage(
    String text, {
    List<String>? attachments,
    List<Map<String, dynamic>>? dshImages,
  }) {
    final t = text.trim();
    final atts = attachments ?? const <String>[];
    final imgs = dshImages ?? const <Map<String, dynamic>>[];
    if (t.isEmpty && atts.isEmpty && imgs.isEmpty) return;
    if (_currentIsDshMirror && !_isGenerating) {
      // DSH 镜像会话的排队走 DSH 自己的 Inbox（mode=queue），不再留在本地队列。
      final sid = AgentBackends.rawSessionId(_currentSession!.id);
      unawaited(_enqueueDshMirrorMessage(
        sessionId: sid,
        prompt: t,
        dshImages: imgs,
        backend: AgentBackends.backendOf(_currentSession!.id) ?? AgentBackends.dsh,
      ).catchError((e) => debugPrint('[ChatProvider] DSH 排队失败: $e')));
      return;
    }
    _queue.add(QueuedMessage(
      id: const Uuid().v4(),
      text: t,
      attachments: atts,
      dshImages: imgs,
      createdAt: DateTime.now(),
    ));
    notifyListeners();
  }

  /// 撤回一条排队消息
  void withdrawQueued(String id) {
    if (queuedIsDsh && _dshQueueMessages.any((q) => q.id == id)) {
      unawaited(_removeDshQueueItem(id));
      return;
    }
    _queue.removeWhere((q) => q.id == id);
    notifyListeners();
  }

  /// 清空排队
  void clearQueue() {
    if (queuedIsDsh) {
      unawaited(_clearDshQueue());
      return;
    }
    _queue.clear();
    notifyListeners();
  }

  /// 点 DSH 排队消息的「发送」= 插话发送（session/updateQueue action=steer）。
  /// 返回 false 表示这一轮刚好已经结束 / 消息已被认领，队列状态已刷新。
  Future<bool> steerQueued(String id) async {
    final curId = _currentSession?.id;
    if (!_isDshMirrorSession(curId)) return false;
    if (!AgentBackends.supports(curId, (c) => c.steer)) return false;
    final token = settingsProvider.settings.harnessToken.trim();
    if (token.isEmpty) return false;
    final res = await SyncService.instance.dshQueueAction(
      userId: settingsProvider.syncUserId,
      token: token,
      sessionId: AgentBackends.rawSessionId(curId!),
      itemId: id,
      action: {'kind': 'steer'},
      clientSessionId: settingsProvider.clientSessionId,
      backend: AgentBackends.backendOf(curId) ?? AgentBackends.dsh,
    );
    if (res['state'] is Map && (res['state'] as Map).isNotEmpty) {
      _applyDshQueueState(Map<String, dynamic>.from(res['state'] as Map));
    } else {
      await refreshDshMirrorQueueState();
    }
    if (res['ok'] != true) {
      debugPrint('[ChatProvider] DSH 插话失败: ${res['error']} (${res['code']})');
      return false;
    }
    return true;
  }

  Future<void> _removeDshQueueItem(String id) async {
    final curId = _currentSession?.id;
    if (!_isDshMirrorSession(curId)) return;
    final token = settingsProvider.settings.harnessToken.trim();
    if (token.isEmpty) return;
    final res = await SyncService.instance.dshQueueAction(
      userId: settingsProvider.syncUserId,
      token: token,
      sessionId: AgentBackends.rawSessionId(curId!),
      itemId: id,
      action: {'kind': 'remove'},
      clientSessionId: settingsProvider.clientSessionId,
      backend: AgentBackends.backendOf(curId) ?? AgentBackends.dsh,
    );
    if (res['state'] is Map && (res['state'] as Map).isNotEmpty) {
      _applyDshQueueState(Map<String, dynamic>.from(res['state'] as Map));
    } else {
      await refreshDshMirrorQueueState();
    }
  }

  Future<void> _clearDshQueue() async {
    final ids = _dshQueueMessages.map((q) => q.id).toList(growable: false);
    for (final id in ids) {
      await _removeDshQueueItem(id);
    }
  }

  void _applyDshQueueState(Map<String, dynamic> state) {
    final curId = _currentSession?.id;
    if (!_isDshMirrorSession(curId)) return;
    final stateSid = (state['sessionId'] ?? '').toString();
    if (stateSid.isNotEmpty && stateSid != AgentBackends.rawSessionId(curId!)) return;
    final rawQueue = state['queue'];
    final next = <QueuedMessage>[];
    if (rawQueue is List) {
      for (final raw in rawQueue) {
        if (raw is! Map) continue;
        final placement = (raw['placement'] ?? '').toString();
        if (placement == 'context') continue;
        final id = (raw['id'] ?? '').toString();
        if (id.isEmpty) continue;
        final buf = StringBuffer();
        var hasMedia = false;
        final content = raw['content'];
        if (content is String) {
          buf.write(content);
        } else if (content is List) {
          for (final block in content) {
            if (block is Map) {
              if (block['type'] == 'text' && block['text'] != null) {
                if (buf.isNotEmpty) buf.write('\n');
                buf.write(block['text'].toString());
              } else {
                hasMedia = true;
              }
            }
          }
        }
        var text = buf.toString().trim();
        if (text.isEmpty && hasMedia) text = '（图片）';
        next.add(QueuedMessage(
          id: id,
          text: text,
          createdAt: DateTime.now(),
          isDshQueue: true,
          placement: placement,
        ));
      }
    }
    final wasRunning = _dshMirrorRunning;
    _dshMirrorRunning = state['running'] == true;
    final oldSig = _dshQueueMessages
        .map((q) => '${q.id}:${q.placement}:${q.text}')
        .join('|');
    final newSig = next.map((q) => '${q.id}:${q.placement}:${q.text}').join('|');
    final changed = oldSig != newSig || wasRunning != _dshMirrorRunning;
    _dshQueueMessages = next;
    if (changed && !_isDisposed) notifyListeners();
    if (wasRunning && !_dshMirrorRunning && _isDshMirrorSession(curId)) {
      // 旁观流若漏了 turn/end（例如桥接重连），轮询到 running=false 时兜底封存
      // 当前过程气泡；已执行的思考/步骤/正文都保留在气泡里。
      _dshLivePrefix = null;
      _finalizeDshLiveSegment('completed');
      unawaited(refreshCurrentDshMirrorHistory(force: true));
    }
  }

  Future<void> refreshDshMirrorQueueState() async {
    final curId = _currentSession?.id;
    if (!_isDshMirrorSession(curId)) {
      if (_dshMirrorRunning || _dshQueueMessages.isNotEmpty) {
        _dshMirrorRunning = false;
        _dshQueueMessages = [];
        if (!_isDisposed) notifyListeners();
      }
      return;
    }
    final token = settingsProvider.settings.harnessToken.trim();
    if (token.isEmpty || _dshQueueFetching) return;
    _dshQueueFetching = true;
    try {
      final res = await SyncService.instance.fetchDshQueueState(
        userId: settingsProvider.syncUserId,
        token: token,
        sessionId: AgentBackends.rawSessionId(curId!),
        clientSessionId: settingsProvider.clientSessionId,
        backend: AgentBackends.backendOf(curId) ?? AgentBackends.dsh,
      );
      if (_isDisposed || _currentSession?.id != curId) return;
      if (res['ok'] == true &&
          res['state'] is Map &&
          (res['state'] as Map).isNotEmpty) {
        _applyDshQueueState(Map<String, dynamic>.from(res['state'] as Map));
      } else {
        debugPrint('[ChatProvider] 读取 DSH 队列失败: ${res['error']}');
      }
    } catch (e) {
      debugPrint('[ChatProvider] 读取 DSH 队列异常: $e');
    } finally {
      _dshQueueFetching = false;
    }
  }

  Future<void> _enqueueDshMirrorMessage({
    required String sessionId,
    required String prompt,
    List<Map<String, dynamic>> dshImages = const [],
    List<String>? attachments,
    String mode = 'queue',
    String backend = AgentBackends.dsh,
  }) async {
    final token = settingsProvider.settings.harnessToken.trim();
    if (token.isEmpty) {
      throw StateError('还没有配对电脑端桥接，暂时不能发送');
    }
    final res = await SyncService.instance.sendDshPrompt(
      userId: settingsProvider.syncUserId,
      token: token,
      sessionId: sessionId,
      prompt: prompt,
      images: dshImages,
      attachments: attachments,
      mode: mode,
      clientSessionId: settingsProvider.clientSessionId,
      backend: backend,
    );
    if (res['state'] is Map && (res['state'] as Map).isNotEmpty) {
      _applyDshQueueState(Map<String, dynamic>.from(res['state'] as Map));
    } else if (res['ok'] == true) {
      await refreshDshMirrorQueueState();
    }
    if (res['ok'] != true) {
      throw StateError((res['error'] ?? '发送失败').toString());
    }
  }

  /// 一轮结束后自动发出下一条排队消息
  void _dispatchNextQueued() {
    if (_queue.isEmpty || _isGenerating) return;
    final next = _queue.removeAt(0);
    notifyListeners();
    // 稍等一下，让上一轮的气泡状态先落定，避免两条消息挤在一起
    Future.delayed(const Duration(milliseconds: 400), () {
      if (_isGenerating) {
        // 期间又开始了新一轮：放回队首，等下次
        _queue.insert(0, next);
        notifyListeners();
        return;
      }
      sendMessage(
        next.text,
        attachments: next.attachments.isEmpty ? null : next.attachments,
        dshImages: next.dshImages.isEmpty ? null : next.dshImages,
      );
    });
  }

  /// 插话发送：打断当前轮次并立刻把这条发出去。
  ///
  /// DSH 镜像会话必须先拿到 `session/cancel` 的成功结果，才能把旧气泡标成打断；
  /// 取消失败时保持流式并把错误抛给输入栏展示。新消息走 DSH 自己的提示通道，
  /// 不再落到普通本地发送队列。
  Future<void> interjectMessage(
    String text, {
    List<String>? attachments,
    List<Map<String, dynamic>>? dshImages,
  }) async {
    final cleanText = text.trim();
    if (cleanText.isEmpty && (attachments == null || attachments.isEmpty)) return;

    if (!_isGenerating) {
      await sendMessage(text, attachments: attachments, dshImages: dshImages);
      return;
    }

    ChatMessage? streaming;
    for (final m in _messages.reversed) {
      if (m.isStreaming) {
        streaming = m;
        break;
      }
    }

    final mirrorSession = _currentSession;
    if (_currentIsDshMirror && mirrorSession != null) {
      final cancelError = await _cancelDshMirrorTurn();
      if (cancelError != null) {
        notifyListeners();
        throw StateError('DSH 当前轮次取消失败：$cancelError，插话消息没有发送');
      }

      _cancelLocalGenerationRuntime();

      final interrupted = streaming;
      if (interrupted != null) {
        final interruptedId = interrupted.id;
        final hasContent = interrupted.content.trim().isNotEmpty ||
            (interrupted.reasoningContent?.trim().isNotEmpty ?? false);
        if (!hasContent) {
          _messages.removeWhere((m) => m.id == interruptedId);
          await _storage.deleteMessage(interruptedId);
        } else {
          interrupted.isStreaming = false;
          interrupted.content = '${interrupted.content.trimRight()}\n\n*（已被新消息打断）*';
          await _storage.saveMessage(interrupted);
        }
      }
      notifyListeners();

      await _enqueueDshMirrorMessage(
        sessionId: AgentBackends.rawSessionId(mirrorSession.id),
        prompt: cleanText,
        dshImages: dshImages ?? const [],
        attachments: attachments,
        backend: AgentBackends.backendOf(mirrorSession.id) ?? AgentBackends.dsh,
      );

      if (attachments != null && attachments.isNotEmpty) {
        final mediaMsg = ChatMessage(
          id: const Uuid().v4(),
          sessionId: mirrorSession.id,
          role: MessageRole.user,
          content: '',
          attachments: List<String>.from(attachments),
          status: 'completed',
        );
        _insertMessageByDshOrder(mediaMsg);
        await _storage.saveMessage(mediaMsg);
      }
      notifyListeners();
      return;
    }

    try {
      // 1) 通知服务端真正中止（含本地宿主任务）
      await SyncService.instance.cancelServerGeneration(
        userId: settingsProvider.syncUserId,
        assistantMessageId: streaming?.id ?? '',
        sessionId: _currentSession?.id ?? '',
        // ⚠️ 必须传：服务端 /api/chat/cancel 要过 verifyUserIdentity（审计 #42 ㉕），
        // 缺 session id 会回 403，表现为「点了停止、答案还在长」。
        clientSessionId: settingsProvider.clientSessionId,
      );
    } catch (e) {
      debugPrint('[ChatProvider] 插话时取消上一轮失败（继续发送）: $e');
    }

    // 2) 本地收尾：保留已生成的部分、就地标注被打断；不推云端
    _streamSub?.cancel();
    _streamSub = null;
    _cancelToken?.cancel('interrupted by user');
    _cancelToken = null;
    _isGenerating = false;
    // 插话会开新一轮：旧朗读立即停，队列清空（新轮若开自动朗读会重新 begin）。
    unawaited(TtsService.instance.stop());

    final interrupted = streaming;
    if (interrupted != null) {
      final interruptedId = interrupted.id;
      final hasContent = interrupted.content.trim().isNotEmpty ||
          (interrupted.reasoningContent?.trim().isNotEmpty ?? false);
      if (!hasContent) {
        _messages.removeWhere((m) => m.id == interruptedId);
        await _storage.deleteMessage(interruptedId);
      } else {
        interrupted.isStreaming = false;
        interrupted.content = '${interrupted.content.trimRight()}\n\n*（已被新消息打断）*';
        await _storage.saveMessage(interrupted);
        // 刻意不 pushMessages：半截内容同步到另一端只会造成状态打架
      }
    }
    notifyListeners();

    // 3) 立刻开新一轮（新气泡）
    await sendMessage(text, attachments: attachments);
  }

  /// 回报一次本地操作的审批决定（allow / deny）。
  Future<bool> resolveApproval(String action) async {
    final pending = _pendingApproval;
    if (pending == null) return false;
    // 延后项（本轮已中止）：投回去没人接收 —— 走续跑（发一条消息让 Agent 重试/换方案）
    if (pending['state']?.toString() == 'orphaned' || pending['deferred'] == true) {
      return _resumeDeferredApproval(pending, action);
    }
    final approvalId = pending['approvalId']?.toString() ?? '';
    if (approvalId.isEmpty) {
      _pendingApproval = null;
      NotificationService.instance.cancelApprovalRequest();
      notifyListeners();
      return false;
    }
    final ok = await SyncService.instance.approveAgentTask(
      token: settingsProvider.settings.harnessToken,
      approvalId: approvalId,
      action: action,
      taskId: pending['taskId']?.toString() ?? '',
      userId: settingsProvider.syncUserId,
    );
    if (ok) {
      _pendingApproval = null;
      NotificationService.instance.cancelApprovalRequest();
      notifyListeners();
    }
    return ok;
  }

  /// 本地直接清掉审批卡片（例如任务已结束）
  void dismissApproval() {
    if (_pendingApproval == null) return;
    _pendingApproval = null;
    NotificationService.instance.cancelApprovalRequest();
    notifyListeners();
  }

  //#region 选择框（宿主的 ask_user_question）

  /// 正在等待用户选择的「选择框」（宿主里 Agent 提问后卡住等答案）
  Map<String, dynamic>? _pendingQuestion;
  Map<String, dynamic>? get pendingQuestion => _pendingQuestion;

  /// 当前挂起的选择框状态：`pending`（刚问不久）/ `waiting`（等超过 5 分钟但
  /// **仍在等** —— 宿主那一轮没有被交给模型，所以不会出现"AI 自己答了"）/
  /// `orphaned`（挂满 24h 已中止本轮，答复必须走续跑）。
  String get pendingQuestionState => _pendingQuestion?['state']?.toString() ?? 'pending';

  /// 当前挂起的审批状态（同上）。
  String get pendingApprovalState => _pendingApproval?['state']?.toString() ?? 'pending';

  /// 本轮已经中止：答复不能再投回原轮次，只能走**续跑**。
  bool get pendingQuestionOrphaned => pendingQuestionState == 'orphaned';

  /// 同上（审批）。
  bool get pendingApprovalOrphaned => pendingApprovalState == 'orphaned';

  /// 兼容旧字段名（deferred == orphaned）。
  bool get pendingQuestionDeferred => pendingQuestionOrphaned;

  /// 兼容旧字段名。
  bool get pendingApprovalDeferred => pendingApprovalOrphaned;

  /// 延后项的答复：先服务端销账，再发一条**续跑**消息回同一会话。
  ///
  /// 为什么不能直接投答案：宿主的提问/审批只在某一轮对话里有效，人走开超过阻塞窗口
  /// 后那一轮就结束了 —— 把答案投回去是投给空气（会话那边没有任何人在等）。
  /// 改成发一条结构化消息，把原始问题/申请和用户的决定一起带进去，Agent 接着做；
  /// 消息对用户可见，不是偷偷代替用户说话。
  Future<bool> _resumeDeferredQuestion(
    Map<String, dynamic> pending,
    List<Map<String, dynamic>> answers,
  ) async {
    final rawItems = pending['questions'];
    final lines = <String>[];
    if (rawItems is List) {
      for (final q in rawItems.whereType<Map>()) {
        final text = (q['question'] ?? q['header'] ?? '').toString().trim();
        final id = q['id']?.toString() ?? '';
        final picked = answers.firstWhere(
          (a) => a['id']?.toString() == id,
          orElse: () => const <String, dynamic>{},
        );
        final selected = (picked['selected'] as List?)?.map((e) => e.toString()).join('、') ?? '';
        final custom = picked['custom']?.toString().trim() ?? '';
        final answerText = custom.isNotEmpty ? custom : (selected.isEmpty ? '（未作答）' : selected);
        lines.add('- 问题：${text.isEmpty ? id : text}\n  我的答复：$answerText');
      }
    }
    final body = lines.isEmpty ? '（原问题内容已不可用）' : lines.join('\n');

    // 服务端销账：这条待办从"等待中"变成"用户已处理"，否则卡片会反复出现
    final questionId = pending['questionId']?.toString() ?? '';
    if (questionId.isNotEmpty) {
      await SyncService.instance.answerAgentQuestion(
        token: settingsProvider.settings.harnessToken,
        questionId: questionId,
        answers: answers,
        userId: settingsProvider.syncUserId,
      );
    }
    _pendingQuestion = null;
    NotificationService.instance.cancelQuestionRequest();
    notifyListeners();

    await sendMessage(
      '[继续] 之前你问了我这些问题（当时那一轮已经结束，现在补答）：\n$body\n\n请据此继续完成原来的任务。',
    );
    return true;
  }

  /// 延后审批的裁决：批准/拒绝 + 续跑一条消息，让 Agent 重试或换方案。
  Future<bool> _resumeDeferredApproval(Map<String, dynamic> pending, String action) async {
    final tool = pending['tool']?.toString() ?? '敏感操作';
    final reason = pending['reason']?.toString().trim() ?? '';
    final approvalId = pending['approvalId']?.toString() ?? '';
    if (approvalId.isNotEmpty) {
      await SyncService.instance.approveAgentTask(
        token: settingsProvider.settings.harnessToken,
        approvalId: approvalId,
        action: action,
        taskId: pending['taskId']?.toString() ?? '',
        userId: settingsProvider.syncUserId,
      );
    }
    _pendingApproval = null;
    NotificationService.instance.cancelApprovalRequest();
    notifyListeners();

    final allow = action == 'allow';
    await sendMessage(
      allow
          ? '[继续] 之前你申请执行「$tool」${reason.isEmpty ? '' : '（原因：$reason）'}，我已批准（仅这一次）。请继续完成原来的任务。'
          : '[继续] 之前你申请执行「$tool」，我拒绝了这次操作。请换一种方式继续，或说明为什么必须用它。',
    );
    return true;
  }

  /// 每个问题已勾选的选项：问题自身 id → 选中的 label（多选/需要提交时用）
  final Map<String, Set<String>> _questionPicks = {};

  /// 每个问题的自定义输入（也可以直接打字回答）
  final Map<String, TextEditingController> _questionCustoms = {};

  /// 当前挂起的问题列表（服务端原样透传宿主的 questions 数组）
  List<Map<String, dynamic>> get _pendingQuestionItems {
    final raw = _pendingQuestion?['questions'];
    if (raw is List) {
      return raw.whereType<Map>().map((e) => Map<String, dynamic>.from(e)).toList();
    }
    return const [];
  }

  /// 供内联卡片渲染：当前挂起的问题（只读副本）
  List<Map<String, dynamic>> get pendingQuestionItems => _pendingQuestionItems;

  /// 供内联卡片渲染：某个问题已勾选的选项
  Set<String> questionPicksFor(String questionItemId) =>
      Set.unmodifiable(_questionPicks[questionItemId] ?? <String>{});

  /// 该问题是否「点一下就能作答」——单选、有选项，**且本次只问了这一道题**。
  ///
  /// 只有这种情况才允许"点选项即提交"；多选、没有选项（纯自由回答）都要走
  /// 卡片底部的输入框 + 提交按钮，否则用户没机会补第二个选择。
  ///
  /// 为什么必须限制"只有一道题"：宿主的 user-questions 一次可以问多件事
  /// （例如同时问「重启桌面端吗」和「现在打包吗」）。这个判断是**按单个问题**
  /// 算的，若第一题点一下就整包提交，后面几题等于被跳过 —— 用户根本没机会选，
  /// 卡片却已经收起（实测踩到过）。
  bool isInstantAnswerQuestion(Map<String, dynamic> item) {
    if (_pendingQuestionItems.length != 1) return false;
    final multi = item['multi_select'] == true || item['multiSelect'] == true;
    final raw = item['options'];
    final options = raw is List ? raw.whereType<Map>() : const <Map>[];
    return !multi && options.isNotEmpty;
  }

  /// 是否需要"提交"按钮：只要有一个问题不是点一下就能答的，就得让用户显式提交
  bool get pendingQuestionNeedsSubmit =>
      _pendingQuestionItems.any((item) => !isInstantAnswerQuestion(item));

  /// 卡片里勾选/取消一个选项（多选可多勾，单选互斥）。
  ///
  /// 单选时**再点一次同一项就是取消勾选**：用户点了错的选项需要能撤回，
  /// 旧实现里单选只能改选、无法回到"没选"，被用户点名过。
  void toggleQuestionPick(String questionItemId, String label, {required bool multiSelect}) {
    if (questionItemId.isEmpty || label.isEmpty) return;
    final picks = _questionPicks.putIfAbsent(questionItemId, () => <String>{});
    if (multiSelect) {
      if (!picks.remove(label)) picks.add(label);
    } else {
      if (picks.contains(label)) {
        picks.clear();
      } else {
        picks
          ..clear()
          ..add(label);
      }
    }
    notifyListeners();
  }

  /// 卡片里的自定义回答输入
  void setQuestionCustom(String questionItemId, String text) {
    if (questionItemId.isEmpty) return;
    _questionCustoms.putIfAbsent(questionItemId, () => TextEditingController()).text = text;
  }

  /// 供卡片渲染：某个问题当前的自定义输入
  String questionCustomFor(String questionItemId) =>
      _questionCustoms[questionItemId]?.text.trim() ?? '';

  /// 记录一个待答选择框：更新状态 + 系统通知。
  ///
  /// **刻意不弹模态对话框**（用户要求）：弹窗会盖住整个界面、还得先关掉才能看聊天，
  /// 而选择框本来就是个"附在输入框上方"的东西。现在只在输入框上方出内联卡片；
  /// App 不在前台时靠系统通知提醒；别的设备/网页端先答了 → 收到
  /// `agent_question_resolved` 广播，卡片自动收起（不需要"在电脑上回答"按钮）。
  void _setPendingQuestion(Map<String, dynamic> question) {
    final questionId = question['questionId']?.toString() ?? '';
    if (questionId.isEmpty) return;
    // 后台那一轮（属于别的会话）的卡片不要弹到当前界面：
    // 切回原会话时 refreshPendingQuestions() 会重新从服务端拉到它。
    if (!isViewingActiveTurn) return;
    final sameId = _pendingQuestion?['questionId']?.toString() == questionId;
    _pendingQuestion = question;
    notifyListeners();
    if (sameId) return;

    _questionPicks.clear();
    _questionCustoms.clear();

    final items = _pendingQuestionItems;
    final head = items.isEmpty
        ? '电脑端 Agent 提了一个问题'
        : (items.first['header'] ?? items.first['question'] ?? '电脑端 Agent 提了一个问题').toString();

    // 系统通知：App 不在前台时这是唯一能提醒到的渠道
    NotificationService.instance.showQuestionRequest(
      questionId: questionId,
      title: '电脑端 Agent 在等你选择',
      body: head.length > 90 ? '${head.substring(0, 90)}…' : head,
    );
  }


  /// 把当前选择收成宿主要的答案格式：`[{id, selected:[...], custom?}]`
  List<Map<String, dynamic>> _collectQuestionAnswers() {
    final result = <Map<String, dynamic>>[];
    for (final item in _pendingQuestionItems) {
      final id = item['id']?.toString() ?? '';
      if (id.isEmpty) continue;
      final picked = _questionPicks[id] ?? <String>{};
      final custom = _questionCustoms[id]?.text.trim() ?? '';
      result.add({
        'id': id,
        'selected': picked.toList(),
        if (custom.isNotEmpty) 'custom': custom,
      });
    }
    return result;
  }

  /// 卡片底部「提交」：把勾选的选项 + 自定义输入一起交上去。
  ///
  /// 只在需要显式提交的场景用（多选、或纯自由回答）；单选有选项时点一下即作答，
  /// 走 [answerQuestion] 的单题快捷路径。
  Future<bool> submitPendingQuestion() => answerQuestion(_collectQuestionAnswers());

  /// 提交答案（App 上选的）
  Future<bool> answerQuestion(List<Map<String, dynamic>> answers) async {
    final pending = _pendingQuestion;
    if (pending == null) return false;
    // 延后项（本轮已中止）：投答案没人接收 —— 走续跑（把问题与答复作为一条新消息发回去）
    if (pending['state']?.toString() == 'orphaned' || pending['deferred'] == true) {
      return _resumeDeferredQuestion(pending, answers);
    }
    final questionId = pending['questionId']?.toString() ?? '';
    if (questionId.isEmpty) {
      dismissQuestion();
      return false;
    }
    final ok = await SyncService.instance.answerAgentQuestion(
      token: settingsProvider.settings.harnessToken,
      questionId: questionId,
      answers: answers,
      userId: settingsProvider.syncUserId,
    );
    if (ok) dismissQuestion();
    return ok;
  }

  /// 放弃在 App 上回答：交回电脑端网页弹窗（宿主侧行为与装这个功能前一致）
  Future<bool> declineQuestion() async {
    final pending = _pendingQuestion;
    if (pending == null) return false;
    final questionId = pending['questionId']?.toString() ?? '';
    if (questionId.isEmpty) {
      dismissQuestion();
      return false;
    }
    final ok = await SyncService.instance.answerAgentQuestion(
      token: settingsProvider.settings.harnessToken,
      questionId: questionId,
      decline: true,
      userId: settingsProvider.syncUserId,
    );
    if (ok) dismissQuestion();
    return ok;
  }

  /// 本地清掉选择框（已被答复 / 超时交回电脑端）
  void dismissQuestion() {
    if (_pendingQuestion == null) return;
    _pendingQuestion = null;
    _questionPicks.clear();
    _questionCustoms.clear();
    NotificationService.instance.cancelQuestionRequest();
    notifyListeners();
  }

  /// 补拉服务端挂起的审批：与选择框同一套对账逻辑。
  ///
  /// 审批以前只靠"手机发起那一轮的 SSE 流"推送，宿主网页端跑的任务、文件沙箱
  /// 越权升级产生的审批在 App 上永远看不到。现在服务端存了一份，App 启动、
  /// 重连、回到前台都补拉一次。
  Future<void> refreshPendingApprovals() async {
    if (_pendingApproval != null) return;
    try {
      final rawItems = await SyncService.instance.fetchPendingApprovals(
        token: settingsProvider.settings.harnessToken,
        userId: settingsProvider.syncUserId,
        clientSessionId: settingsProvider.clientSessionId,
      );
      // E2E（§10.4）：补拉条目里的 bridgeMsg 同样要验签后再展示；缺签名/验签失败一律丢弃。
      final items = <Map<String, dynamic>>[];
      for (final item in rawItems) {
        final bridgeMsg = item['bridgeMsg'];
        if (bridgeMsg is! Map) {
          debugPrint('[E2E] 丢弃缺少签名（bridgeMsg）的待审批条目: ${item['approvalId']}');
          continue;
        }
        final verified = await E2eService.instance.verifyBridgeMessage(
          bridgeMsg,
          allowStickyDuplicate: true,
        );
        if (!verified.ok) {
          debugPrint('[E2E] 丢弃未通过验签的待审批条目: ${verified.code} ${verified.error}');
          continue;
        }
        final normalized = _approvalFromVerified(verified.body!);
        if (normalized != null) items.add(normalized);
      }
      if (items.isEmpty || _pendingApproval != null) return;
      final first = items.first;
      _setPendingApproval({
        'approvalId': first['approvalId']?.toString() ?? '',
        'sessionId': first['sessionId']?.toString() ?? '',
        'tool': first['tool']?.toString() ?? '敏感操作',
        'reason': first['reason']?.toString() ?? '',
        'state': first['state']?.toString() ?? (first['deferred'] == true ? 'orphaned' : 'pending'),
        'deferred': first['deferred'] == true,
      });
    } catch (e) {
      debugPrint('[ChatProvider] 补拉审批失败: $e');
    }
  }

  /// 补拉服务端挂起的选择框：App 启动、重连、推送通道刚连上时都要对一次账，
  /// 否则断线期间挂起的问题在端上永远看不到（服务端 10 分钟后才过期）。
  Future<void> refreshPendingQuestions() async {
    try {
      final rawItems = await SyncService.instance.fetchPendingQuestions(
        token: settingsProvider.settings.harnessToken,
        userId: settingsProvider.syncUserId,
        clientSessionId: settingsProvider.clientSessionId,
      );
      // E2E（§10.4）：补拉条目里的 bridgeMsg 同样要验签后再展示；缺签名/验签失败一律丢弃。
      final items = <Map<String, dynamic>>[];
      for (final item in rawItems) {
        final bridgeMsg = item['bridgeMsg'];
        if (bridgeMsg is! Map) {
          debugPrint('[E2E] 丢弃缺少签名（bridgeMsg）的待答选择框: ${item['questionId']}');
          continue;
        }
        final verified = await E2eService.instance.verifyBridgeMessage(
          bridgeMsg,
          allowStickyDuplicate: true,
        );
        if (!verified.ok) {
          debugPrint('[E2E] 丢弃未通过验签的待答选择框: ${verified.code} ${verified.error}');
          continue;
        }
        items.add({...item, ...verified.body!});
      }

      if (items.isEmpty) {
        // 服务端已经没有待答的问题了 —— 说明它被**另一台设备**答掉、或者宿主那边
        // 已经作废。本地必须跟着收掉，否则这个弹窗会一直挂着等一个永远不会来的答案。
        //
        // ⚠️ 这里原来写的是 `if (_pendingQuestion != null) return;`（一律不动本地那份），
        // 于是出现「手机上答完了，电脑上的弹窗不消失」（2026-10-24 实测用户报的）。
        // 界面右侧那句「另一台设备回答后会自动收起」原本靠推送通道的
        // `question_answered` 事件实现；但推送通道在穿透路径上会断（见 SyncService
        // 的推送通道注释），断了就只剩这条轮询兜底 —— 所以这里**必须**能自愈。
        //
        // `orphaned`（宿主已不在）是给用户看的提示，不是"等待回答"，
        // 不自动收，留给用户自己点。
        final local = _pendingQuestion;
        if (local != null && (local['state']?.toString() ?? 'pending') != 'orphaned') {
          debugPrint('[ChatProvider] 选择框已被别处处理，本地收回: ${local['questionId']}');
          dismissQuestion();
        }
        return;
      }

      if (_pendingQuestion != null) return;
      final first = items.first;
      final rawQuestions = first['questions'];
      _setPendingQuestion({
        'questionId': first['questionId']?.toString() ?? '',
        'sessionId': first['sessionId'],
        'questions': rawQuestions is List ? rawQuestions : const [],
        'state': first['state']?.toString() ?? (first['deferred'] == true ? 'orphaned' : 'pending'),
        'deferred': first['deferred'] == true,
      });
    } catch (e) {
      debugPrint('[ChatProvider] 补拉选择框失败: $e');
    }
  }
  //#endregion

  // 说明：一轮结束时「阶段归 idle + 推进排队队列」统一收口在 _isGenerating 的
  // setter 里（见上方），全文件二十多处结束分支都不用各自处理。

  void setQuotedMessage(ChatMessage? msg) {
    _quotedMessage = msg;
    notifyListeners();
  }

  void clearQuotedMessage() {
    _quotedMessage = null;
    notifyListeners();
  }

  /// 删除一条消息。
  ///
  /// ⚠️ **删除是需要服务器的操作**：只有服务端确认删掉了，本地才跟着删。
  /// 以前是"本地先删、推送失败只打日志"，结果是服务器没开时删的那条，
  /// 下次同步又被当成新消息拉回来（复活）—— 用户看到的就是"删了又回来"。
  /// 现在反过来：删不掉就**什么都不做**并如实告诉用户，绝不做假成功。
  ///
  /// @returns 是否删除成功（失败时界面应给出提示）。
  Future<bool> deleteMessage(String messageId) async {
    final localMsg = _storage.getMessageById(messageId);
    if (localMsg != null && isFileTransferSessionId(localMsg.sessionId)) {
      return false;
    }
    // 没登录云端账号时，消息本来就没上过云，也就不存在"另一端还留着/下次同步又拉回来"
    // 的问题 —— 直接本地删即可，不必因为服务器不可达而拒绝用户。
    final cloudBound = settingsProvider.settings.isLoggedIn &&
        settingsProvider.settings.loginAccount.trim().isNotEmpty &&
        settingsProvider.settings.loginAccount.trim() != 'guest';

    if (cloudBound) {
      final ok = await SyncService.instance.deleteMessage(
        userId: settingsProvider.syncUserId,
        messageId: messageId,
        clientSessionId: settingsProvider.clientSessionId,
      );
      if (!ok) return false;
    }

    _storage.deleteMessage(messageId);
    _messages.removeWhere((m) => m.id == messageId);
    if (_quotedMessage?.id == messageId) {
      _quotedMessage = null;
    }
    notifyListeners();
    return true;
  }

  /// 收到另一台设备的删除广播后，把这台也删掉。
  ///
  /// 与 [deleteSession] 的区别：那个要等服务端确认（因为它是**发起方**），
  /// 这个是在**服务端已经删完之后**才收到的，不需要再问一遍，直接跟。
  Future<void> _applyRemoteSessionDeleted(String sessionId) async {
    if (isFileTransferSessionId(sessionId)) return;
    _clearDshHistoryState(sessionId);
    await _storage.deleteSession(sessionId);
    _sessions.removeWhere((s) => s.id == sessionId);
    if (_currentSession?.id == sessionId) {
      if (_sessions.isNotEmpty) {
        selectSession(_sessions.first);
      } else {
        createNewSession();
      }
    } else {
      notifyListeners();
    }
    debugPrint('[ChatProvider] 另一台设备删除了会话 $sessionId，本地已跟进');
    if (!_isGenerating) _silentSyncFromServer();
  }

  void reloadFromStorage() {
    loadSessions();
  }

  void loadSessions() {
    final scope = settingsProvider.settings.isLoggedIn
        ? StorageService.scopeForAccount(settingsProvider.settings.loginAccount)
        : '';
    if (scope != _loadedAccountScope) {
      _loadedAccountScope = scope;
      _currentSession = null;
      _messages = [];
      _sessions = [];
      _dshHistoryLoading.clear();
      _dshHistoryLoaded.clear();
      _dshHistoryFetchedAt.clear();
      _dshHistoryErrors.clear();
    }
    _sessions = _storage.getAllSessions();
    // 会话被误删之后，聊天记录有可能还躺在本地 messages box 里。
    // 没有会话指向它，界面上就一条都看不见 —— 用户看到的就是"数据全没了"。
    // 这里先把孤儿消息接回会话，再走下面的"当前会话是否有效"判断：
    // 顺序反了的话，"一个会话都没有"会直接新建一个空对话把真相盖掉。
    _rebuildOrphanSessions();
    // 启动或从存储重新载入时：检查当前选中会话是否依然有效且存在于列表中
    final currentId = _currentSession?.id;
    final current = _currentSession;
    if (currentId != null && _sessions.any((s) => s.id == currentId)) {
      // 仍然存在，更新引用并拉取最新消息
      _currentSession = _sessions.firstWhere((s) => s.id == currentId);
      _messages = _storage.getMessagesForSession(currentId);
      notifyListeners();
    } else if (current != null && !current.isSynced) {
      // 本地新建、尚未上云的会话可能还没落盘（saveSession 是异步的），必须保住它，
      // 否则会被下面的"自动选中第一个"顶掉 —— 用户看到的就是"刚建的会话又变回旧会话"。
      if (currentId == null || !_sessions.any((s) => s.id == currentId)) {
        _sessions.insert(0, current);
      }
      _currentSession = current;
      _messages = _storage.getMessagesForSession(current.id);
      notifyListeners();
    } else if (_sessions.isNotEmpty) {
      // 当前选中的会话已不在列表中或尚未初始化，自动选中第一个有效会话
      selectSession(_sessions.first);
    } else {
      // 列表为空，自动创建全新干净会话
      createNewSession();
    }
    // 启动时若恢复到了 DSH 镜像会话，主动拉一次按需历史：把升级前缓存的
    // 纯文本消息升级成带思考/工具过程的富气泡，并清掉旧的分步副本。
    if (!_isDisposed) {
      unawaited(refreshCurrentDshMirrorHistory(force: true));
    }
  }

  /// 把"有消息、但没有会话指向"的那些会话重新建出来。
  ///
  /// 场景（2026-10-22 凌晨实测）：会话同步逻辑曾经把「云端会话表里没有」当成
  /// 「已被删除」，在另一台设备只有 2 个会话时，把本机其余的会话级联删掉了。
  /// 那种情况下消息有时仍在本地，只是失去了会话这条索引 —— 界面上完全看不到。
  /// 这里以消息为准把会话补回来，标题沿用"前面 20 个字"的规则（原名字回不来了）。
  void _rebuildOrphanSessions() {
    final known = _sessions.map((s) => s.id).toSet();
    final orphans = _storage
        .getAllSessionIdsFromMessages()
        .where((id) => !isFileTransferSessionId(id) && !known.contains(id))
        .toList();
    if (orphans.isEmpty) return;
    var rebuilt = 0;
    for (final sid in orphans) {
      final msgs = _storage.getMessagesForSession(sid);
      if (msgs.isEmpty) continue;
      final raw = msgs.first.content.trim();
      final title = raw.isEmpty
          ? '恢复的对话'
          : (raw.length > 20 ? '${raw.substring(0, 20)}…' : raw);
      final s = ChatSession(
        id: sid,
        title: title,
        createdAt: msgs.first.createdAt,
        updatedAt: msgs.last.createdAt,
        // 消息是本地实证存在的，按"已同步"处理：下一轮会把它推回云端会话表
        isSynced: true,
      );
      _sessions.add(s);
      // 落盘的 Future 必须留着：它还没完成时，任何从磁盘读会话的同步逻辑
      // 都看不到这些刚恢复的会话（下面 _pushRebuiltSessions 要等它们）。
      _rebuiltSessionWrites.add(_storage.saveSession(s));
      _rebuiltSessionIds.add(sid);
      rebuilt++;
    }
    if (rebuilt == 0) return;
    _sessions.sort((a, b) => b.updatedAt.compareTo(a.updatedAt));
    debugPrint('[ChatProvider] 已从本地消息恢复 $rebuilt 个会话（会话列表曾经丢失）');
    // 恢复完立刻把它们推回云端，不等下一轮同步。
    //
    // 为什么不能等：`_silentSyncFromServer()` 里那条链是从**磁盘**读会话的，
    // 而 saveSession 是异步的 —— 同步跑得比落盘快，就会只读到落盘前的那一份。
    // 实测（2026-10-22 21:0x）：本地恢复了 10 个会话，云端只收到 1 个，
    // 消息一条都没上去。这里显式 await 落盘再推，才是确定的。
    unawaited(_pushRebuiltSessions());
  }

  /// 上面那些"从本地消息恢复出来的会话"的落盘 Future（等它们完成才能推）。
  final List<Future<void>> _rebuiltSessionWrites = [];
  final List<String> _rebuiltSessionIds = [];

  /// 把刚恢复的会话（连同消息）立刻推回云端。
  ///
  /// 与 `_mergeRemoteSessions` 里的反向补传是同一件事，区别只在于**时机**：
  /// 那里等的是下一轮同步，而恢复会话恰恰发生在那轮同步之前，所以必须自己推一次。
  Future<void> _pushRebuiltSessions({int attempt = 0}) async {
    final writes = List<Future<void>>.from(_rebuiltSessionWrites);
    final ids = List<String>.from(_rebuiltSessionIds);
    if (ids.isEmpty) return;
    try {
      if (writes.isNotEmpty) await Future.wait(writes);
      final userId = settingsProvider.syncUserId;
      // 冷启动时 syncUserId 可能还没从本地设置里读出来，这时推等于白发。
      // 等 3 秒再试一次；两次都不行就交给下一轮同步（它走的是另一条路径）。
      if (userId.isEmpty) {
        if (attempt < 2) {
          await Future<void>.delayed(const Duration(seconds: 3));
          return await _pushRebuiltSessions(attempt: attempt + 1);
        }
        debugPrint('[ChatProvider] 恢复会话未能推送：userId 还没就绪');
        return;
      }
      _rebuiltSessionWrites.clear();
      _rebuiltSessionIds.clear();
      final sessions =
          _sessions.where((s) => ids.contains(s.id)).toList();
      if (sessions.isEmpty) return;
      await SyncService.instance.pushSessions(
        userId: userId,
        sessions: sessions,
        clientSessionId: settingsProvider.clientSessionId,
      );
      var pushed = 0;
      for (final s in sessions) {
        final msgs = _storage.getMessagesForSession(s.id);
        if (msgs.isEmpty) continue;
        final ok = await SyncService.instance.pushMessages(
          userId: userId,
          messages: msgs,
          clientSessionId: settingsProvider.clientSessionId,
        );
        if (ok) pushed += msgs.length;
      }
      debugPrint('[ChatProvider] 已把 ${sessions.length} 个恢复会话、$pushed 条消息推回云端');
    } catch (e) {
      debugPrint('[ChatProvider] 推回恢复会话失败: $e');
    }
  }

  void _silentSyncFromServer() {
    SyncService.instance.pullAndMergeMessages(
      userId: settingsProvider.syncUserId,
      clientSessionId: settingsProvider.clientSessionId,
      onNewMessagesImported: () {
        // 生成中不动列表：回调会把 _messages 从磁盘重读一遍，而正在流式输出的
        // 那条消息此刻可能还没落盘，重读会把它覆盖成"上一版"。生成结束后
        // 下一轮同步自然会刷。
        if (_isGenerating) return;
        // ⚠️ 必须按「回调执行这一刻」的当前会话恢复，**绝不能**用发起同步时捕获的会话 id。
        // 历史 bug（用户实测）：点历史面板的「+」新建会话时，若上一次同步还在飞，
        // 它的回调会抱着**旧会话 id** 回来把 _currentSession 顶回旧会话 —— 表现为
        // "刚新建的会话里输入的内容跑进了旧会话"；而新建时那次同步又被 _isSyncing 挡掉，
        // 没有后续同步来纠正，界面就永久停在旧会话上。
        final oldSessions = _sessions;
        final oldMessages = _messages;
        final oldCurrentId = _currentSession?.id;
        final keep = _currentSession;
        _sessions = _storage.getAllSessions();
        final keptInList = keep != null && _sessions.any((s) => s.id == keep.id);
        // 本地新建、尚未上云的会话必须保住：saveSession 是异步的，这一刻它可能还没落盘。
        final keepUnsynced = keep != null && !keep.isSynced;
        if (keep != null && (keptInList || keepUnsynced)) {
          if (!keptInList) _sessions.insert(0, keep);
          _currentSession = keep;
          _messages = _storage.getMessagesForSession(keep.id);
        } else if (_sessions.isNotEmpty && keep == null) {
          _currentSession = _sessions.first;
          _messages = _storage.getMessagesForSession(_sessions.first.id);
        } else if (_sessions.isNotEmpty && keep != null && !keptInList && !keepUnsynced) {
          _currentSession = _sessions.first;
          _messages = _storage.getMessagesForSession(_sessions.first.id);
        } else {
          // 列表真的空了（用户把会话全删了）→ **保持空**，不再自动新建。
          //
          // 以前这里会立刻建一个「新对话 HH:mm」，于是用户删完 1 秒后列表里又冒出
          // 一个空会话（2026-10-24 实测：删完发消息，界面自己多出一个新对话）。
          // 空列表是合法状态：界面显示空态，用户点「+」或直接发消息时才创建 ——
          // `sendMessage` 开头已有 `if (_currentSession == null) createNewSession();` 兜底。
          _currentSession = null;
          _messages = [];
        }
        if (oldCurrentId != _currentSession?.id ||
            !_sameSessions(oldSessions, _sessions) ||
            !_sameMessages(oldMessages, _messages)) {
          notifyListeners();
        }
        // #17：另一端发来的图片可能只带着 mediaId（本机还没原图），后台取回来
        _prefetchMediaForCurrentSession();
      },
    );
    // 2026-12-23：DSH 会话的消息不存中继，靠「点开 / 回到前台 / 定时对账时向电脑端按需取」补齐。
    // 这里只是搭车触发（带 5 秒节流与单飞，生成中不拉），失败不影响普通同步。
    unawaited(refreshCurrentDshMirrorHistory());
  }

  /// #17 跨端原图：当前会话里带 mediaId 但本机还没原图文件的图片，后台取回；
  /// 取到后刷新一次界面（气泡里的「原图」标记与查看器会自动用上本地文件）。
  void _prefetchMediaForCurrentSession() {
    final snapshot = List<ChatMessage>.from(_messages);
    if (snapshot.isEmpty) return;
    unawaited(MediaSyncService.instance
        .prefetchForMessages(
          snapshot,
          userId: settingsProvider.syncUserId,
          clientSessionId: settingsProvider.clientSessionId,
        )
        .then((changed) {
      if (changed && !_isDisposed) notifyListeners();
    }));
  }

  /// 通用 Agent 会话（DSH 目前是 `dsh:<sid>`；其他后端按 `AgentBackends.registry`）。
  bool _isDshMirrorSession(String? sessionId) =>
      sessionId != null &&
      AgentBackends.isAgentSession(sessionId) &&
      sessionId.length > 4;

  /// 刚从 App「新建会话」出来、还没发过任何消息的 DSH 镜像会话（2026-12-27）。
  ///
  /// DSH 自己把没发过消息的空会话当草稿（blank）：侧边栏不显示、发第一条消息才算会话。
  /// App 这边点「新建会话」后本地先插一条草稿让用户能立刻输入（不落盘、不推云端目录）；
  /// 用户什么都没发就切走时，[selectSession] 把这条草稿直接丢掉 —— 空会话就消失了。
  /// 一旦发出第一条消息就从集合里移除（之后它由 DSH 目录同步接管）。
  final Set<String> _freshBlankDshIds = <String>{};

  // ==================== DSH 镜像会话：按需历史 / 归档（2026-12-23） ====================
  // 中继只存 DSH 的会话目录（标题/工作区/更新时间/归档），不存消息。
  // · 打开 / 回到前台 / 定时对账时 → refreshCurrentDshMirrorHistory() 向电脑端要最近若干条，合并进本地缓存；
  // · 电脑端有新消息 → 推送事件 dsh_messages 直接带消息体过来，落本地缓存；
  // · 两边重复的同一条：dsh id 相同直接跳过；本机发出去还没带回 dsh id 的那条按「角色 + 时间就近」认领。
  // 2026-12-30：按会话记录拉取状态与时间，避免全局单飞/全局节流在快速切会话时
  // 把新会话的请求吞掉，也避免每次切回刚拉过的会话都重复打一次电脑端。
  final Set<String> _dshHistoryLoading = <String>{};
  final Set<String> _dshHistoryLoaded = <String>{};
  final Map<String, DateTime> _dshHistoryFetchedAt = <String, DateTime>{};
  final Map<String, String> _dshHistoryErrors = <String, String>{};

  bool isDshHistoryLoading(String? sessionId) =>
      sessionId != null && _dshHistoryLoading.contains(sessionId);

  bool isDshHistoryLoaded(String? sessionId) =>
      sessionId != null && _dshHistoryLoaded.contains(sessionId);

  String? dshHistoryErrorFor(String? sessionId) =>
      sessionId == null ? null : _dshHistoryErrors[sessionId];

  /// 会话被删除 / 空草稿丢弃 / 切账号时清掉按会话记录的拉取状态，
  /// 避免旧 sessionId 的加载态或错误提示残留（极端情况下 sessionId 复用会串状态）。
  void _clearDshHistoryState(String sessionId) {
    _dshHistoryLoading.remove(sessionId);
    _dshHistoryLoaded.remove(sessionId);
    _dshHistoryFetchedAt.remove(sessionId);
    _dshHistoryErrors.remove(sessionId);
  }

  /// 失败后由界面「重试」按钮调用：清掉该会话的节流/错误再立刻拉一次。
  Future<void> retryCurrentDshMirrorHistory() async {
    final sid = _currentSession?.id;
    if (!_isDshMirrorSession(sid)) return;
    _dshHistoryFetchedAt.remove(sid);
    _dshHistoryErrors.remove(sid);
    await refreshCurrentDshMirrorHistory(force: true);
  }

  /// 向电脑端按需取当前 DSH 镜像会话的最近消息并合并进本地缓存。
  Future<void> refreshCurrentDshMirrorHistory({bool force = false}) async {
    final curId = _currentSession?.id;
    if (!_isDshMirrorSession(curId)) return;
    if (!AgentBackends.supports(curId, (c) => c.history)) return;
    if (_isGenerating || _dshHistoryLoading.contains(curId)) return;
    final now = DateTime.now();
    final lastAttempt = _dshHistoryFetchedAt[curId];
    final hasLocal = _storage.getMessageCountForSession(curId!) > 0;
    // 普通刷新（切会话 / 定时对账）走节流：有本地缓存时隔 15 秒，本地为空时隔 5 秒。
    // force=true 表示「刚跑完 / 断流取回 / 回前台 / 手动重试」这类必须立刻取回的时机，真正跳过节流。
    final minGapSeconds = hasLocal ? 15 : 5;
    if (!force &&
        lastAttempt != null &&
        now.difference(lastAttempt).inSeconds < minGapSeconds) {
      return;
    }
    final token = settingsProvider.settings.harnessToken.trim();
    // 本地已有缓存消息时，加载/失败状态不改变界面展示，不必每次拉取都触发整页重建。
    final showLoadingState = !hasLocal;
    if (token.isEmpty) {
      _dshHistoryErrors[curId] = '还没有配置电脑端桥接 Token';
      if (showLoadingState && !_isDisposed) notifyListeners();
      return;
    }
    _dshHistoryLoading.add(curId);
    _dshHistoryErrors.remove(curId);
    _dshHistoryFetchedAt[curId] = now;
    if (showLoadingState && !_isDisposed) notifyListeners();
    try {
      final res = await SyncService.instance.fetchDshHistory(
        userId: settingsProvider.syncUserId,
        token: token,
        sessionId: curId,
        clientSessionId: settingsProvider.clientSessionId,
        backend: AgentBackends.backendOf(curId) ?? AgentBackends.dsh,
      );
      if (res['ok'] != true) {
        final err = (res['error'] ?? '读取会话历史失败').toString();
        _dshHistoryErrors[curId] = err;
        debugPrint('[ChatProvider] 按需取 DSH 历史未成功: $err');
        return;
      }
      final incoming = <ChatMessage>[];
      for (final item in (res['messages'] as List? ?? const [])) {
        if (item is Map) {
          try {
            final msg = ChatMessage.fromMap(Map<String, dynamic>.from(item));
            if (msg.id.isNotEmpty &&
                (msg.content.trim().isNotEmpty ||
                    msg.agentExecution != null ||
                    (msg.reasoningContent?.trim().isNotEmpty ?? false))) {
              incoming.add(msg);
            }
          } catch (_) {}
        }
      }
      _dshHistoryLoaded.add(curId);
      _dshHistoryErrors.remove(curId);
      if (incoming.isNotEmpty) {
        await _mergeDshHistoryMessages(curId, incoming);
      }
    } catch (e) {
      _dshHistoryErrors[curId] = '读取会话历史失败：$e';
      debugPrint('[ChatProvider] 按需取 DSH 历史异常: $e');
    } finally {
      _dshHistoryLoading.remove(curId);
      if (showLoadingState && !_isDisposed) notifyListeners();
    }
    if (!_isDisposed && _currentSession?.id == curId) {
      unawaited(refreshDshMirrorQueueState());
    }
  }

  static final RegExp _interruptedMarkerPattern =
      RegExp(r'\n\n\*（已被新消息打断）\*');

  int _dshStatusPriority(String status) {
    switch (status) {
      case 'completed':
        return 3;
      case 'error':
        return 2;
      case 'cancelled':
      case 'canceled':
        return 1;
      default:
        return 0;
    }
  }

  /// 把取回来 / 推送来的 DSH 消息合并进本地缓存（只存本机，不上云）。
  /// @returns 本地气泡是否被实际更新。
  bool _mergeDshAssistantMessage(ChatMessage local, ChatMessage incoming) {
    var changed = false;
    final wasPlaceholder = ChatMessage.isRetrievalPlaceholder(local.content);
    final localContent = wasPlaceholder
        ? ''
        : local.content.replaceAll(_interruptedMarkerPattern, '').trim();
    final incomingContent = incoming.content.trim();
    if (incomingContent.isNotEmpty &&
        (localContent.isEmpty || incomingContent.length >= localContent.length)) {
      local.content = incoming.content;
      changed = true;
    }
    // 断线取回占位（「连接中断，正在向电脑端取回结果…」/超时说明）不是正文：
    // DSH 历史答案回来时直接替换掉，不能因为占位文案比短回答长而拒收。
    if (wasPlaceholder &&
        (incomingContent.isNotEmpty || incoming.status == 'completed')) {
      if (incomingContent.isEmpty) local.content = '';
      changed = true;
    }

    final incomingReasoning = incoming.reasoningContent?.trim() ?? '';
    final localReasoning = local.reasoningContent?.trim() ?? '';
    if (incomingReasoning.isNotEmpty &&
        (localReasoning.isEmpty || incomingReasoning.length > localReasoning.length)) {
      local.reasoningContent = incoming.reasoningContent;
      changed = true;
    }

    final incomingTimeline = incoming.agentExecution?.timeline ?? const <Map<String, dynamic>>[];
    final existingTimeline = local.agentExecution?.timeline ?? const <Map<String, dynamic>>[];
    if (incomingTimeline.length > existingTimeline.length) {
      local.agentExecution = incoming.agentExecution;
      changed = true;
    }

    if (_dshStatusPriority(incoming.status) > _dshStatusPriority(local.status)) {
      local.status = incoming.status;
      changed = true;
    }
    final terminalStatus = _dshStatusPriority(incoming.status) > 0;
    if (changed || terminalStatus) {
      local.isStreaming = false;
    }

    if (incoming.status == 'completed' &&
        local.content.contains('已被新消息打断')) {
      local.content = local.content
          .replaceAll(_interruptedMarkerPattern, '')
          .trim();
      changed = true;
    }

    final createdAtDiff =
        local.createdAt.difference(incoming.createdAt).inMilliseconds.abs();
    if (createdAtDiff < 5000 && local.createdAt != incoming.createdAt) {
      local.createdAt = incoming.createdAt;
      changed = true;
    }

    if (changed) {
      final liveIdx = _messages.indexWhere((m) => m.id == local.id);
      if (liveIdx >= 0) {
        final live = _messages[liveIdx];
        live.content = local.content;
        live.reasoningContent = local.reasoningContent;
        live.agentExecution = local.agentExecution;
        live.status = local.status;
        live.isStreaming = false;
        live.createdAt = local.createdAt;
      }
    }
    return changed;
  }

  Future<bool> _mergeDshHistoryMessages(String sessionId, List<ChatMessage> incoming) async {
    if (incoming.isEmpty) return false;
    if (!_sessions.any((s) => s.id == sessionId)) return false; // 本地没有这条目录行：等目录同步回来再取
    final coveredSeqs = <int>{};
    for (final m in incoming) {
      coveredSeqs.addAll(m.dshEventSeqs);
    }
    if (coveredSeqs.isNotEmpty) {
      await _purgeLegacyDshMessageSeqs(sessionId, coveredSeqs);
    }
    // 历史里插话前无正文的段已被并入下一段；本地之前按旧逻辑落盘的空正文
    // 过程气泡（不在 incoming 里）要清掉，避免旧空气泡一直留在列表里。
    final incomingIds = incoming.map((m) => m.id).toSet();
    final storedBefore = _storage.getMessagesForSession(sessionId);
    for (final l in storedBefore) {
      if (l.role != MessageRole.assistant || !l.isAgentMode) continue;
      if (!l.id.startsWith('$sessionId:') || !l.id.contains(':seg:')) continue;
      if (incomingIds.contains(l.id)) continue;
      if (_dshLiveSeg?.id == l.id) continue;
      if (l.content.trim().isEmpty) {
        await _storage.deleteMessage(l.id);
        if (!_isDisposed) _messages.removeWhere((m) => m.id == l.id);
      }
    }
    await _dedupeDshMirrorMessages(sessionId);
    final local = _storage.getMessagesForSession(sessionId);
    final localById = {for (final m in local) m.id: m};
    final claimed = <String>{};
    final toSave = <ChatMessage>[];
    var changed = false;
    for (final m in incoming) {
      if (_dshLiveSeg?.id == m.id) {
        // 当前正在流式的气泡由实时通道维护，历史快照不要覆盖/落盘半成品。
        continue;
      }
      final existing = localById[m.id];
      if (existing != null) {
        if (m.role == MessageRole.assistant && m.isAgentMode) {
          final merged = _mergeDshAssistantMessage(existing, m);
          if (merged) {
            await _storage.saveMessage(existing);
            localById[m.id] = existing;
            changed = true;
          }
        }
        continue;
      }
      ChatMessage? hit;
      var bestDiffSec = 1 << 60;
      for (final l in local) {
        if (claimed.contains(l.id)) continue;
        if (AgentBackends.isAgentSession(l.id)) continue; // 带后端 id 的旧缓存靠 id 对齐，不参与认领
        if (l.role != m.role) continue;
        final diffSec = l.createdAt.difference(m.createdAt).inSeconds.abs();
        if (m.role == MessageRole.user) {
          // ⚠️ 用户在上一轮还在生成时发消息，App 本地会先记下临时 UUID 消息，
          // 而 DSH 要到上一轮结束才收到它，两边时间差可能超过 10 分钟
          // （V60 实测差了 12 分钟）。以前 600 秒窗口认领失败，手机就多出一条
          // 同内容气泡。改成 6 小时内按同内容 + 时间最近优先认领。
          if (diffSec > 6 * 3600 || l.content.trim() != m.content.trim()) continue;
        } else if (diffSec > 1800) {
          continue;
        }
        if (diffSec < bestDiffSec) {
          bestDiffSec = diffSec;
          hit = l;
        }
      }
      if (hit != null) {
        claimed.add(hit.id);
        if (m.role == MessageRole.user) {
          // 本地乐观气泡的时间是手机时钟；DSH 回显后对齐到 DSH 事件时间，
          // 避免两台设备时钟差把助手气泡排到用户消息前面。
          if (hit.createdAt != m.createdAt) {
            hit.createdAt = m.createdAt;
            await _storage.saveMessage(hit);
            changed = true;
          }
        } else if (m.role == MessageRole.assistant && m.isAgentMode) {
          final merged = _mergeDshAssistantMessage(hit, m);
          if (merged) {
            await _storage.saveMessage(hit);
            changed = true;
          }
        }
        continue;
      }
      toSave.add(m);
    }
    if (toSave.isEmpty && !changed) return false;
    // 2026-12-30：一次历史拉取可能带回上百条消息；逐条 await Hive put 会卡主线程，
    // 改成一次 putAll 批量落盘，缓存同步维护后再统一通知一次。
    await _storage.saveMessagesBatch(toSave);
    if (_isDisposed) return false;
    if (_currentSession?.id == sessionId && !_isGenerating) {
      _messages = _storage.getMessagesForSession(sessionId);
      _restoreDshLiveMessageIntoList();
      _restoreDshPendingPrefixMessageIntoList();
      notifyListeners();
    } else {
      notifyListeners();
    }
    return true;
  }

  /// 清掉 DSH 镜像会话里「本机临时 UUID 用户消息」和后来 DSH 同步回来的
  /// `dsh:<sid>:<seq>` 用户消息同时存在的重复气泡。
  ///
  /// 只处理 user 角色、同会话、正文完全相同的一对一配对（时间最近优先）。
  /// 保留本机那条（时间/状态/附件最完整），删掉 DSH 副本；从电脑端发的消息
  /// 没有本机 UUID 对应，不会被删。合法重复发送的多条同内容消息会成对处理：
  /// N 条本机 + N 条 DSH → 删掉 N 条 DSH，仍保留 N 条。
  Future<void> _dedupeDshMirrorMessages(String sessionId) async {
    if (!_isDshMirrorSession(sessionId)) return;
    final local = _storage.getMessagesForSession(sessionId);
    if (local.length < 2) return;
    final localUsers = local
        .where((m) =>
            m.role == MessageRole.user && !AgentBackends.isAgentSession(m.id))
        .toList();
    final dshUsers = local
        .where((m) => m.role == MessageRole.user && AgentBackends.isAgentSession(m.id))
        .toList();
    if (localUsers.isEmpty || dshUsers.isEmpty) return;
    final usedLocal = <String>{};
    final toDelete = <String>{};
    for (final d in dshUsers) {
      ChatMessage? best;
      var bestDiffSec = 1 << 60;
      for (final l in localUsers) {
        if (usedLocal.contains(l.id)) continue;
        if (l.content.trim() != d.content.trim()) continue;
        final diffSec = l.createdAt.difference(d.createdAt).inSeconds.abs();
        if (diffSec > 6 * 3600) continue;
        if (diffSec < bestDiffSec) {
          bestDiffSec = diffSec;
          best = l;
        }
      }
      if (best != null) {
        usedLocal.add(best.id);
        toDelete.add(d.id);
      }
    }
    if (toDelete.isEmpty) return;
    for (final id in toDelete) {
      await _storage.deleteMessage(id);
    }
    debugPrint('[ChatProvider] 清理 DSH 镜像重复用户消息 ${toDelete.length} 条 ($sessionId)');
    if (_isDisposed) return;
    if (_currentSession?.id == sessionId && !_isGenerating) {
      _messages = _storage.getMessagesForSession(sessionId);
      _restoreDshLiveMessageIntoList();
      _restoreDshPendingPrefixMessageIntoList();
      notifyListeners();
    }
  }

  /// 推送事件 dsh_messages（电脑端新消息实时转发，中继不存）：直接落本地缓存。
  Future<void> _applyLiveDshMessages(String sessionId, List<ChatMessage> incoming) async {
    final exists = _sessions.any((s) => s.id == sessionId);
    if (!exists) {
      // 目录还没同步到本机：先触发一轮对账把目录拉下来，消息等点开会话时按需补取。
      if (!_isGenerating) _silentSyncFromServer();
      return;
    }
    final added = await _mergeDshHistoryMessages(sessionId, incoming);
    if (added) _markAgentUnread();
    if (_currentSession?.id == sessionId) {
      unawaited(refreshDshMirrorQueueState());
    }
  }

  DateTime _parseDshTime(dynamic raw) {
    final parsed = DateTime.tryParse(raw?.toString() ?? '');
    if (parsed == null) return DateTime.now();
    return parsed.isUtc ? parsed.toLocal() : parsed;
  }

  /// 升级前按单个 assistant/message 落下的旧文本气泡（id = dsh:<sid>:<seq>）：
  /// 新的过程消息带 dshEventSeqs，合并时把同一批事件的旧气泡清掉，避免重复。
  Future<void> _purgeLegacyDshMessageSeqs(String sessionId, Iterable<int> seqs) async {
    final targets = seqs.map((s) => '$sessionId:$s').toSet();
    if (targets.isEmpty) return;
    final local = _storage.getMessagesForSession(sessionId);
    final toDelete = local
        .where((m) => targets.contains(m.id))
        .map((m) => m.id)
        .toList(growable: false);
    if (toDelete.isEmpty) return;
    for (final id in toDelete) {
      await _storage.deleteMessage(id);
    }
    if (!_isDisposed) {
      _messages.removeWhere((m) => targets.contains(m.id));
    }
  }

  _DshLiveStepBuf _dshLiveStep(_DshLiveSegment seg, int turn, int step) {
    final existing = seg.steps[step];
    if (existing != null) return existing;
    final buf = _DshLiveStepBuf(turn, step);
    seg.steps[step] = buf;
    seg.stepOrder.add(step);
    return buf;
  }

  void _dshLiveSetThinking(_DshLiveSegment seg, int step, String text, {bool replace = false}) {
    final idx = seg.timeline.lastIndexWhere(
      (e) => e['kind'] == 'thinking' && e['_step'] == step,
    );
    if (text.trim().isEmpty) {
      if (idx >= 0) seg.timeline.removeAt(idx);
      return;
    }
    if (idx >= 0) {
      seg.timeline[idx]['text'] = replace
          ? text
          : '${seg.timeline[idx]['text'] ?? ''}$text';
    } else {
      seg.timeline.add({
        'kind': 'thinking',
        'text': text,
        'tool': '',
        'detail': '',
        'step': step,
        '_step': step,
      });
    }
  }

  void _rebuildDshLiveMessage(_DshLiveSegment seg, {bool ended = false, String status = 'running'}) {
    final timelineOut = seg.timeline.map((e) {
      final copy = Map<String, dynamic>.from(e);
      copy.remove('_step');
      return copy;
    }).toList(growable: false);
    final texts = <String>[];
    final reasonings = <String>[];
    if (seg.preReasoning.trim().isNotEmpty) reasonings.add(seg.preReasoning.trim());
    for (final step in seg.stepOrder) {
      final buf = seg.steps[step];
      if (buf == null) continue;
      if (buf.text.trim().isNotEmpty) texts.add(buf.text.trim());
      if (buf.reasoning.trim().isNotEmpty) reasonings.add(buf.reasoning.trim());
    }
    seg.message.content = texts.join('\n\n');
    seg.message.reasoningContent = reasonings.join('\n\n');
    final stepTexts = timelineOut
        .map((e) => e['text']?.toString() ?? '')
        .where((s) => s.isNotEmpty)
        .toList(growable: false);
    final stepDetails = timelineOut
        .map((e) => e['detail']?.toString() ?? '')
        .toList(growable: false);
    seg.message.agentExecution = AgentExecutionRecord(
      status: status,
      steps: stepTexts,
      stepDetails: stepDetails,
      timeline: timelineOut,
      rawOutput: seg.message.content,
      timestamp: DateTime.now().toUtc().toIso8601String(),
    );
    seg.message.isStreaming = !ended;
    if (ended) {
      final elapsed = DateTime.now().difference(seg.startedAt).inSeconds;
      seg.message.elapsedSeconds = elapsed > 0 ? elapsed : 1;
    }
  }

  bool _dshLiveHasProcess(_DshLiveSegment seg) {
    return seg.timeline.isNotEmpty ||
        (seg.message.reasoningContent?.trim().isNotEmpty ?? false);
  }

  int _dshTimelineStepCount(List<Map<String, dynamic>> timeline) {
    final steps = <String>{};
    for (final e in timeline) {
      if (e['kind'] == 'divider') continue;
      final raw = e['step'] ?? e['_step'];
      if (raw != null && raw.toString().isNotEmpty) steps.add(raw.toString());
    }
    if (steps.isNotEmpty) return steps.length;
    return timeline.where((e) => e['kind'] == 'action').length;
  }

  /// 插话前只有过程、没有正文：不保留独立气泡，暂存时间线等下一段助手气泡
  /// 出现时并到它顶部（用户插话气泡仍留在中间，顺序不变）。
  void _stashDshLiveSegmentAsPrefix(_DshLiveSegment seg, {bool retainMessage = false}) {
    final timeline = seg.timeline.map((e) {
      final copy = Map<String, dynamic>.from(e);
      copy.remove('_step');
      return copy;
    }).toList(growable: false);
    _dshLivePrefix = _DshLivePrefix(
      sessionId: seg.sessionId,
      turn: seg.turn,
      oldSegmentId: seg.id,
      timeline: timeline,
      eventSeqs: List<int>.from(seg.eventSeqs),
      reasoning: seg.message.reasoningContent ?? '',
      startedAt: seg.startedAt,
      steps: _dshTimelineStepCount(timeline),
    );
    seg.ended = true;
    _dshLivePendingPrefixSegment = retainMessage ? seg : null;
    if (!retainMessage && !_isDisposed) {
      _messages.removeWhere((m) => m.id == seg.id);
      unawaited(_storage.deleteMessage(seg.id));
    }
    _dshLiveSeg = null;
    _dshLiveSessionId = null;
  }

  void _attachPendingPrefixToSegment(_DshLiveSegment seg) {
    final old = _dshLivePendingPrefixSegment;
    _dshLivePendingPrefixSegment = null;
    if (old == null) return;
    _applyDshLivePrefix(seg);
    if (!_isDisposed) {
      _messages.removeWhere((m) => m.id == old.id);
    }
  }

  void _discardPendingPrefixMessage() {
    final old = _dshLivePendingPrefixSegment;
    _dshLivePendingPrefixSegment = null;
    if (old == null) return;
    _dshLivePrefix = null;
    if (!_isDisposed) {
      _messages.removeWhere((m) => m.id == old.id);
    }
    unawaited(_storage.deleteMessage(old.id));
  }

  void _applyDshLivePrefix(_DshLiveSegment seg) {
    final prefix = _dshLivePrefix;
    if (prefix == null) return;
    _dshLivePrefix = null;
    if (prefix.sessionId != seg.sessionId || prefix.turn != seg.turn) return;
    seg.timeline.add({
      'kind': 'divider',
      'text': '插话前 · 已执行 ${prefix.steps} 步',
      'tool': '',
      'detail': '',
    });
    for (final e in prefix.timeline) {
      seg.timeline.add(Map<String, dynamic>.from(e));
    }
    seg.timeline.add({
      'kind': 'divider',
      'text': '插话后',
      'tool': '',
      'detail': '',
    });
    seg.preReasoning = prefix.reasoning;
    for (final seq in prefix.eventSeqs) {
      if (!seg.eventSeqs.contains(seq)) seg.eventSeqs.add(seq);
    }
    seg.startedAt = prefix.startedAt;
    if (!_isDisposed) _messages.removeWhere((m) => m.id == prefix.oldSegmentId);
    unawaited(_storage.deleteMessage(prefix.oldSegmentId));
    _rebuildDshLiveMessage(seg);
  }

  void _insertMessageByDshOrder(ChatMessage msg) {
    final existingIdx = _messages.indexWhere((m) => m.id == msg.id);
    if (existingIdx >= 0) {
      _messages.removeAt(existingIdx);
    }
    var insertAt = _messages.indexWhere((m) => m.createdAt.isAfter(msg.createdAt));
    if (insertAt < 0) insertAt = _messages.length;
    while (insertAt > 0 &&
        _messages[insertAt - 1].createdAt.isAfter(msg.createdAt)) {
      insertAt--;
    }
    _messages.insert(insertAt, msg);
  }

  void _restoreDshPendingPrefixMessageIntoList() {
    final old = _dshLivePendingPrefixSegment;
    if (old == null) return;
    if (_currentSession?.id != old.sessionId) return;
    _insertMessageByDshOrder(old.message);
  }

  /// 按需取历史 / 去重会从本地缓存整份重载 `_messages`；当前正在流式的
  /// DSH 旁观气泡还没落盘，重载后必须把它放回列表，否则接下来增量还会
  /// 更新那个对象、但界面已经看不到它了。
  void _restoreDshLiveMessageIntoList() {
    final seg = _dshLiveSeg;
    if (seg == null || seg.ended) return;
    if (_currentSession?.id != seg.sessionId) return;
    final id = seg.message.id;
    final existingIdx = _messages.indexWhere((m) => m.id == id);
    if (existingIdx >= 0) {
      _messages[existingIdx] = seg.message;
      seg.restoreIndex = existingIdx;
      return;
    }

    _insertMessageByDshOrder(seg.message);
    seg.restoreIndex = _messages.indexWhere((m) => m.id == seg.message.id);
  }

  void _finalizeDshLiveSegment(String status) {
    _discardPendingPrefixMessage();
    final seg = _dshLiveSeg;
    if (seg == null || seg.ended) {
      _dshLiveSeg = null;
      _dshLiveSessionId = null;
      return;
    }
    seg.ended = true;
    _rebuildDshLiveMessage(seg, ended: true, status: status);
    _dshLiveSeg = null;
    _dshLiveSessionId = null;
    final msg = seg.message;
    // 没有正文的过程气泡（被停止 / 空段）不再作为独立空气泡留在列表里；
    // 插话场景下前一段已在 user 事件里暂存并会并入下一段，这里只处理无下文的情况。
    if (msg.content.trim().isEmpty) {
      if (!_isDisposed) _messages.removeWhere((m) => m.id == msg.id);
      unawaited(_storage.deleteMessage(msg.id));
      return;
    }
    if (!_isDisposed && _currentSession?.id == seg.sessionId) {
      _insertMessageByDshOrder(msg);
    }
    unawaited(_saveFinalizedDshSegment(seg));
  }

  Future<void> _saveFinalizedDshSegment(_DshLiveSegment seg) async {
    await _purgeLegacyDshMessageSeqs(seg.sessionId, seg.eventSeqs);
    await _storage.saveMessage(seg.message);
  }

  _DshLiveSegment? _ensureDshLiveSegment(String sessionId, Map<String, dynamic> ev) {
    if (_isDisposed || _currentSession?.id != sessionId) return null;
    final segId = ev['segmentId']?.toString() ?? '';
    if (segId.isEmpty) return null;
    final turn = int.tryParse(ev['turn']?.toString() ?? '') ?? 0;
    final cur = _dshLiveSeg;
    if (cur != null && _dshLiveSessionId == sessionId && cur.id == segId) {
      if (!_isDisposed && !_messages.any((m) => m.id == cur.message.id)) {
        _insertMessageByDshOrder(cur.message);
      }
      return cur;
    }
    if (cur != null && _dshLiveSessionId == sessionId) {
      if (cur.turn == turn &&
          cur.message.content.trim().isEmpty &&
          _dshLiveHasProcess(cur)) {
        // 同一 turn 的新段：旧段没有正文，暂存并入新气泡顶部；新段对象落地前
        // 先保留旧行，避免历史重载或段切换瞬间整行消失。
        _stashDshLiveSegmentAsPrefix(cur, retainMessage: true);
      } else {
        // 有正文的旧段封存保留（执行过的东西不删除）；无正文的旧段丢弃。
        _finalizeDshLiveSegment('completed');
      }
    }
    _messages.removeWhere((m) => m.id == segId);
    final createdAt = _parseDshTime(ev['createdAt']);
    final seqs = <int>[];
    final msg = ChatMessage(
      id: segId,
      sessionId: sessionId,
      role: MessageRole.assistant,
      content: '',
      reasoningContent: '',
      isStreaming: true,
      isAgentMode: true,
      createdAt: createdAt,
      agentExecution: AgentExecutionRecord(status: 'running', steps: const [], stepDetails: const [], timeline: const []),
      dshEventSeqs: seqs,
    );
    final seg = _DshLiveSegment(
      sessionId: sessionId,
      id: segId,
      turn: turn,
      startedAt: DateTime.now(),
      message: msg,
      eventSeqs: seqs,
    );
    _insertMessageByDshOrder(msg);
    _dshLiveSessionId = sessionId;
    _dshLiveSeg = seg;
    _applyDshLivePrefix(seg);
    _attachPendingPrefixToSegment(seg);
    _notifyThrottled();
    return seg;
  }

  Future<void> _applyDshLiveEvents(String sessionId, List<Map<String, dynamic>> events) async {
    if (_isDisposed || _currentSession?.id != sessionId) return;
    if (!_sessions.any((s) => s.id == sessionId)) {
      if (!_isGenerating) _silentSyncFromServer();
      return;
    }
    var changed = false;
    var runningChanged = false;
    for (final ev in events) {
      final kind = ev['kind']?.toString() ?? '';
      // 电脑端 DSH 发起的轮次也把 running 状态同步到输入栏（立即切终止按钮，
      // 不等 2 秒一次的队列轮询）。
      if (kind != 'turn_end' && !_dshMirrorRunning) {
        _dshMirrorRunning = true;
        runningChanged = true;
      }
      if (kind == 'user') {
        // 插话/排队用户消息到达：
        // · 旧段有正文 → 封存保留在用户消息上方；
        // · 旧段只有过程、没有正文 → 取消旧空气泡，时间线暂存，等同一 turn
        //   下一段助手气泡出现时并到新气泡顶部（标「插话前」）。
        final cur = _dshLiveSeg;
        if (cur != null && _dshLiveSessionId == sessionId) {
          final evTurn = int.tryParse(ev['turn']?.toString() ?? '');
          final sameTurn = evTurn == null || evTurn == cur.turn;
          if (sameTurn &&
              cur.message.content.trim().isEmpty &&
              _dshLiveHasProcess(cur)) {
            _stashDshLiveSegmentAsPrefix(cur, retainMessage: true);
          } else {
            _finalizeDshLiveSegment('completed');
          }
        }
        final seq = int.tryParse(ev['seq']?.toString() ?? '');
        final id = ev['id']?.toString() ??
            (seq != null ? '$sessionId:$seq' : '');
        final content = ev['content']?.toString() ?? '';
        if (id.isNotEmpty && content.trim().isNotEmpty) {
          final userMsg = ChatMessage(
            id: id,
            sessionId: sessionId,
            role: MessageRole.user,
            content: content,
            createdAt: _parseDshTime(ev['createdAt']),
          );
          await _mergeDshHistoryMessages(sessionId, [userMsg]);
          changed = true;
        }
        unawaited(refreshDshMirrorQueueState());
        continue;
      }
      if (kind == 'turn_end') {
        final rawStatus = ev['status']?.toString() ?? 'completed';
        final status = rawStatus == 'error'
            ? 'error'
            : (rawStatus == 'cancelled' ? 'cancelled' : 'completed');
        // 没有下一段助手可并入的暂存空段直接丢弃；当前段无正文也不留空气泡。
        _dshLivePrefix = null;
        _finalizeDshLiveSegment(status);
        if (_dshMirrorRunning) {
          _dshMirrorRunning = false;
          runningChanged = true;
        }
        changed = true;
        unawaited(refreshDshMirrorQueueState());
        continue;
      }
      final seg = _ensureDshLiveSegment(sessionId, ev);
      if (seg == null) continue;
      final turn = int.tryParse(ev['turn']?.toString() ?? '') ?? seg.turn;
      final step = int.tryParse(ev['step']?.toString() ?? '') ?? 0;
      if (kind == 'step_start') {
        _dshLiveStep(seg, turn, step);
        _rebuildDshLiveMessage(seg);
        changed = true;
      } else if (kind == 'delta') {
        final buf = _dshLiveStep(seg, turn, step);
        final channel = ev['channel']?.toString() ?? '';
        final text = ev['text']?.toString() ?? '';
        if (text.isEmpty) continue;
        if (channel == 'reasoning') {
          buf.reasoning += text;
          _dshLiveSetThinking(seg, step, text);
        } else if (channel == 'text') {
          buf.text += text;
        }
        _rebuildDshLiveMessage(seg);
        changed = true;
      } else if (kind == 'assistant_message') {
        var reorderSegment = false;
        final rawCreatedAt = ev['createdAt'];
        if (!seg.assistantMessageTimeFixed &&
            rawCreatedAt != null &&
            rawCreatedAt.toString().isNotEmpty) {
          seg.message.createdAt = _parseDshTime(rawCreatedAt);
          seg.assistantMessageTimeFixed = true;
          reorderSegment = true;
        }
        final buf = _dshLiveStep(seg, turn, step);
        final reasoning = ev['reasoning']?.toString() ?? '';
        final text = ev['text']?.toString() ?? '';
        buf.reasoning = reasoning;
        buf.text = text;
        buf.committed = true;
        _dshLiveSetThinking(seg, step, reasoning, replace: true);
        final seq = int.tryParse(ev['seq']?.toString() ?? '');
        if (seq != null && !seg.eventSeqs.contains(seq)) seg.eventSeqs.add(seq);
        _rebuildDshLiveMessage(seg);
        if (reorderSegment) _insertMessageByDshOrder(seg.message);
        changed = true;
      } else if (kind == 'tool_call') {
        _dshLiveStep(seg, turn, step);
        final callId = ev['callId']?.toString() ?? '';
        final entry = <String, dynamic>{
          'kind': 'action',
          'text': ev['stepText']?.toString() ?? '',
          'tool': ev['tool']?.toString() ?? '',
          'detail': ev['detail']?.toString() ?? '',
          'callId': callId,
          'result': '',
          'status': '',
          'step': step,
          '_step': step,
        };
        seg.timeline.add(entry);
        final seq = int.tryParse(ev['seq']?.toString() ?? '');
        if (seq != null && !seg.eventSeqs.contains(seq)) seg.eventSeqs.add(seq);
        _rebuildDshLiveMessage(seg);
        changed = true;
      } else if (kind == 'tool_result') {
        _dshLiveStep(seg, turn, step);
        final callId = ev['callId']?.toString() ?? '';
        var idx = callId.isEmpty
            ? -1
            : seg.timeline.lastIndexWhere(
                (e) => e['kind'] == 'action' && e['callId'] == callId,
              );
        if (idx < 0) {
          idx = seg.timeline.lastIndexWhere(
            (e) => e['kind'] == 'action' && (e['result']?.toString() ?? '').isEmpty,
          );
        }
        final output = ev['detail']?.toString() ?? '';
        final status = ev['status']?.toString() ?? 'success';
        if (idx >= 0) {
          seg.timeline[idx]['result'] = output;
          seg.timeline[idx]['status'] = status;
        } else {
          seg.timeline.add({
            'kind': 'note',
            'text': ev['stepText']?.toString() ?? '✓ [工具完成]',
            'tool': ev['tool']?.toString() ?? '',
            'detail': output,
            'callId': callId,
            'status': status,
            'step': step,
            '_step': step,
          });
        }
        final seq = int.tryParse(ev['seq']?.toString() ?? '');
        if (seq != null && !seg.eventSeqs.contains(seq)) seg.eventSeqs.add(seq);
        _rebuildDshLiveMessage(seg);
        changed = true;
      }
    }
    if ((changed || runningChanged) && !_isDisposed) _notifyThrottled();
  }

  /// #7：在镜像会话里发消息时，agentSessionId 用镜像的真实 DSH 会话 id（续写它），
  /// 其它会话仍用设置里选的目标会话。
  String _effectiveAgentSessionId() {
    final cur = _currentSession?.id ?? '';
    if (_isDshMirrorSession(cur)) return AgentBackends.rawSessionId(cur);
    return settingsProvider.settings.targetSessionId;
  }

  /// #7：镜像会话带着电脑端会话的工作目录；没有就用设置里选的工作区。
  String _effectiveAgentWorkspace() {
    final cur = _currentSession;
    if (_isDshMirrorSession(cur?.id)) {
      final ws = (cur?.workspace ?? '').trim();
      if (ws.isNotEmpty) return ws;
    }
    return settingsProvider.settings.targetWorkspace;
  }

  /// 2026-12-23：在电脑端的某个 DSH 工作区下新建一条 DSH 会话（侧边栏工作区行的「＋」）。
  ///
  /// 走现成的 createAgentSessionOnPc（中继 → 桥接先 workspace/create 解析 workspaceId，
  /// 再用 workspaceId 调 DSH session/create，这样才会挂进该工作区而不是掉进「未分组」）。
  /// 成功后立刻在本地插一条 `dsh:<新id>` 的镜像会话并选中 —— DSH 把刚建的空会话标成 blank，
  /// 目录同步不会带它，不手动插的话要等发了第一条消息才会冒出来。
  Future<({ChatSession? session, String? error})> createDshSessionInWorkspace(String workspace) async {
    final ws = workspace.trim();
    // 不在新建时给 DSH 写显式标题：显式 rename 会把标题钉死，DSH 之后就不会按首条消息
    // 自动生成标题了。本地先用 DSH 给空白会话显示的「新会话」，之后以目录同步来的标题为准。
    final title = '新会话';
    final created = await settingsProvider.createAgentSessionOnPcDetailed(
      workspace: ws,
      title: title,
      refreshCatalog: false,
    );
    final rawSid = created.sessionId;
    if (rawSid == null || rawSid.isEmpty) {
      return (session: null, error: created.error ?? '新建会话失败');
    }
    final appId = AgentBackends.sessionIdFor(AgentBackends.dsh, rawSid);
    final existing = _sessions.where((s) => s.id == appId).firstOrNull;
    if (existing != null) {
      selectSession(existing);
      return (session: existing, error: null);
    }
    final session = ChatSession(
      id: appId,
      title: title,
      model: settingsProvider.activeModelDisplayName,
      workspace: ws,
      isSynced: false,
    );
    // 2026-12-27：空会话只是本地草稿 —— 不落盘、不推云端目录（也不让桥接把 blank 会话
    // 放进目录同步）。DSH 在发第一条消息后把它变成正式会话，目录同步会把那一行带回来；
    // 没发消息就切走的话 [selectSession] 直接丢掉草稿，空会话自然消失。
    _freshBlankDshIds.add(session.id);
    _sessions.insert(0, session);
    selectSession(session);
    return (session: session, error: null);
  }

  /// 2026-12-23：App 上点「归档 / 取消归档」—— 经中继转发给电脑端 DSH 执行，成功才改本地。
  /// @returns 出错原因；null = 成功。
  Future<String?> setDshSessionArchived(String sessionId, bool archived) async {
    final idx = _sessions.indexWhere((s) => s.id == sessionId);
    if (idx == -1) return '会话不存在';
    if (!AgentBackends.supports(sessionId, (c) => c.archive)) {
      return '当前后端不支持归档';
    }
    final token = settingsProvider.settings.harnessToken.trim();
    if (token.isEmpty) return '还没有配置电脑端桥接 Token';
    final res = await SyncService.instance.setDshSessionArchived(
      userId: settingsProvider.syncUserId,
      token: token,
      sessionId: sessionId,
      archived: archived,
      clientSessionId: settingsProvider.clientSessionId,
      backend: AgentBackends.backendOf(sessionId) ?? AgentBackends.dsh,
    );
    if (res['ok'] != true) {
      return (res['error']?.toString().isNotEmpty ?? false) ? res['error'].toString() : '操作失败';
    }
    _sessions[idx].archived = archived;
    await _storage.saveSession(_sessions[idx]);
    if (_currentSession?.id == sessionId) _currentSession!.archived = archived;
    notifyListeners();
    return null;
  }

  void createNewSession({String? title}) {
    final newSession = ChatSession(
      id: const Uuid().v4(),
      title: title ?? '新对话 ${DateTime.now().hour}:${DateTime.now().minute.toString().padLeft(2, '0')}',
      model: settingsProvider.activeModelDisplayName,
    );
    _storage.saveSession(newSession);
    _sessions.insert(0, newSession);
    _currentSession = newSession;
    _messages = [];
    notifyListeners();
    // 新会话**立刻**推给云端：另一台设备要等它发出第一条消息才能看见它
    // （会话列表只能从消息反推，空会话一条消息都没有，就永远不出现）。
    unawaited(_pushNewSession(newSession));
    _silentSyncFromServer();
  }

  /// 把刚建的会话推到云端，成功后才标记为已同步。
  ///
  /// 失败时**必须保持 `isSynced == false`**：下一轮 `_mergeRemoteSessions` 见到
  /// "本地未同步"会把它反向补传；若提前标成已同步，下一轮就会因"云端没有它"
  /// 把它当成已被删除而清掉 —— 表现是"新建的会话过几分钟自己没了"。
  Future<void> _pushNewSession(ChatSession session) async {
    final ok = await SyncService.instance.pushSessions(
      userId: settingsProvider.syncUserId,
      sessions: [session],
      clientSessionId: settingsProvider.clientSessionId,
    );
    if (!ok) return;
    final idx = _sessions.indexWhere((s) => s.id == session.id);
    if (idx == -1) return;
    _sessions[idx].isSynced = true;
    if (_currentSession?.id == session.id) _currentSession!.isSynced = true;
    await _storage.saveSession(_sessions[idx]);
  }

  void selectSession(ChatSession session) {
    if (isFileTransferSessionId(session.id)) return;
    final leaving = _currentSession;
    final switchingAway = leaving != null && leaving.id != session.id;
    if (switchingAway) {
      // 切会话时丢掉上一条会话未消费的插话前暂存段，避免串到别的会话。
      _dshLivePrefix = null;
      _dshLivePendingPrefixSegment = null;
    }
    // 旧会话还有一轮在跑：**不取消流**（取消了这一轮永远收不到 done，消息会一直
    // 停在 streaming），但当前界面不能继续显示它的过程、引用和拍板卡片。
    // 那一轮仍在后台跑完并写回它自己的会话，切回去能看到结果。
    if (switchingAway &&
        _activeTurnSessionId != null &&
        _activeTurnSessionId != session.id) {
      _resetTurnTrace();
      _quotedMessage = null;
      _pendingQuestion = null;
    }
    // 切走时顺手清掉**空壳会话**：一条消息都没有的会话留着只会让列表越来越脏
    // （2026-10-24 用户报：新建会话后不发消息返回其他会话，空会话仍然存在）。
    //
    // 只清「正要离开的那个」而不是扫全表：扫全表会在同步还没把消息拉回来时
    // 误删刚收到消息的会话。删的是**同一台设备的本地+云端**（走 deleteSession），
    // 所以另一端也会跟着清掉 —— 它本来就是空的，删了不损失任何内容。
    if (leaving != null &&
        leaving.id != session.id &&
        // DSH 镜像会话的消息不存中继、靠点开时按需取：刚打开时本地为空是正常的，不能当空壳删掉。
        !_isDshMirrorSession(leaving.id) &&
        _storage.getMessageCountForSession(leaving.id) == 0) {
      unawaited(_discardEmptySession(leaving.id));
    }
    // 2026-12-27：DSH 的空白草稿（刚点「新建会话」、一条消息都没发）切走就丢掉 ——
    // 它本来就没落盘、没上云（见 createDshSessionInWorkspace），从内存列表移除即可，
    // 不会像以前那样一直挂在侧边栏里（用户报「什么都不做返回其他会话，空会话还留着」）。
    if (leaving != null &&
        leaving.id != session.id &&
        _freshBlankDshIds.remove(leaving.id) &&
        _storage.getMessageCountForSession(leaving.id) == 0) {
      _sessions.removeWhere((s) => s.id == leaving.id);
      _clearDshHistoryState(leaving.id);
      unawaited(_storage.deleteSession(leaving.id));
    }
    _currentSession = session;
    // 2026-12-30：侧边栏选中的 DSH 会话才是当前操作对象。快捷栏已去掉「选择会话」，
    // 模型 / 思考深度 / 权限下发必须指向当前 DSH 会话，否则会落空或错改到旧会话。
    if (_isDshMirrorSession(session.id)) {
      final rawSid = AgentBackends.rawSessionId(session.id);
      if (settingsProvider.settings.targetSessionId.trim() != rawSid) {
        settingsProvider.updateAgentExecutionOptions(sessionId: rawSid);
      }
    }
    _messages = _storage.getMessagesForSession(session.id);
    _restoreDshLiveMessageIntoList();
    notifyListeners();
    _prefetchMediaForCurrentSession();
    unawaited(refreshDshMirrorQueueState());
    // 切会话走普通节流：刚拉过的会话 15 秒内切回不重复打电脑端；真正跑完/断流补拉仍用 force:true。
    unawaited(refreshCurrentDshMirrorHistory());
    _silentSyncFromServer();
    // 切回一个还有轮次在跑的会话时，把服务端挂着的选择框/授权重新拉回来
    // （切走时本地清过，不主动拉它不会自己回来，任务会一直卡着等回答）。
    if (_activeTurnSessionId == session.id) {
      unawaited(refreshPendingQuestions());
    }
  }

  /// 丢掉一个空壳会话（本地立刻消失，服务端在后台删）。
  ///
  /// 用 `deleteSession` 而不是只删本地：只删本地的话下一轮对账会从云端把它拉回来，
  /// 白删一遍。
  Future<void> _discardEmptySession(String sessionId) async {
    _sessions.removeWhere((s) => s.id == sessionId);
    _clearDshHistoryState(sessionId);
    notifyListeners();
    await deleteSession(sessionId);
  }

  /// 重命名会话。普通对话只改本地并照旧推云端；dsh: 镜像会话必须改到电脑端 DSH
  /// （session/rename），电脑端成功才算成功，失败回滚本地乐观标题。
  /// @returns 出错原因；null = 成功（普通对话立即返回，不等云端推送）。
  Future<String?> renameSession(String sessionId, String newTitle) async {
    final cleanTitle = newTitle.trim();
    if (cleanTitle.isEmpty) return '标题不能为空';

    final idx = _sessions.indexWhere((s) => s.id == sessionId);
    if (idx == -1) return '会话不存在';
    if (!AgentBackends.supports(sessionId, (c) => c.rename)) {
      return '当前后端不支持重命名';
    }
    if (_isDshMirrorSession(sessionId)) {
      final token = settingsProvider.settings.harnessToken.trim();
      if (token.isEmpty) return '还没有配置电脑端桥接 Token';
      final oldTitle = _sessions[idx].title;
      final oldUpdatedAt = _sessions[idx].updatedAt;
      // 乐观显示新标题，失败回滚；最终以 DSH 目录同步回来的标题为准。
      _sessions[idx].title = cleanTitle;
      _sessions[idx].updatedAt = DateTime.now();
      await _storage.saveSession(_sessions[idx]);
      if (_currentSession?.id == sessionId) {
        _currentSession!.title = cleanTitle;
        _currentSession!.updatedAt = _sessions[idx].updatedAt;
      }
      notifyListeners();
      final res = await SyncService.instance.renameDshSession(
        userId: settingsProvider.syncUserId,
        token: token,
        sessionId: sessionId,
        title: cleanTitle,
        clientSessionId: settingsProvider.clientSessionId,
        backend: AgentBackends.backendOf(sessionId) ?? AgentBackends.dsh,
      );
      if (res['ok'] != true) {
        final rollbackIdx = _sessions.indexWhere((s) => s.id == sessionId);
        if (rollbackIdx != -1) {
          _sessions[rollbackIdx].title = oldTitle;
          _sessions[rollbackIdx].updatedAt = oldUpdatedAt;
          await _storage.saveSession(_sessions[rollbackIdx]);
          if (_currentSession?.id == sessionId) {
            _currentSession!.title = oldTitle;
            _currentSession!.updatedAt = oldUpdatedAt;
          }
          if (!_isDisposed) notifyListeners();
        }
        return (res['error']?.toString().isNotEmpty ?? false) ? res['error'].toString() : '重命名失败';
      }
      return null;
    }
    _sessions[idx].title = cleanTitle;
    _sessions[idx].updatedAt = DateTime.now();
    _storage.saveSession(_sessions[idx]);
    if (_currentSession?.id == sessionId) {
      _currentSession!.title = cleanTitle;
      _currentSession!.updatedAt = _sessions[idx].updatedAt;
    }
    notifyListeners();
    unawaited(SyncService.instance.pushSessions(
      userId: settingsProvider.syncUserId,
      sessions: [_sessions[idx]],
      clientSessionId: settingsProvider.clientSessionId,
    ));
    return null;
  }

  /// 删除一个会话。
  ///
  /// **曾经同步过的会话，必须服务端确认删掉了才删本地。** 服务端不可达时返回
  /// false、本地**一个字节都不动**，由界面提示「离线，暂时不能删除」。
  ///
  /// 为什么不能"先删本地、删除指令排队等上线再补发"：补发发生在几分钟甚至几小时
  /// 之后，那时本地已经没有这条会话，用户当时想删的东西也可能早就变了 —— 而补发
  /// 出去的动作是确定的。**慢一拍的删除比删不掉更危险。**
  Future<bool> deleteSession(String sessionId) async {
    // 2026-12-23：DSH 镜像会话在 App 里不提供删除，只提供归档（按钮经中继传给电脑端 DSH）。
    if (_isDshMirrorSession(sessionId)) return false;
    if (isFileTransferSessionId(sessionId)) return false;
    final target = _sessions.where((s) => s.id == sessionId).firstOrNull;
    final wasSynced = target?.isSynced ?? true;
    final cloudBound = settingsProvider.settings.isLoggedIn &&
        settingsProvider.settings.loginAccount.trim().isNotEmpty &&
        settingsProvider.settings.loginAccount.trim() != 'guest';

    // 从没上过云的会话，云端本来就没有它，本地删掉不需要问任何人
    if (wasSynced && cloudBound) {
      final ok = await SyncService.instance.deleteSession(
        userId: settingsProvider.syncUserId,
        sessionId: sessionId,
        clientSessionId: settingsProvider.clientSessionId,
      );
      if (!ok) return false;
    }

    _storage.deleteSession(sessionId);
    _clearDshHistoryState(sessionId);
    _sessions.removeWhere((s) => s.id == sessionId);
    if (_currentSession?.id == sessionId) {
      if (_sessions.isNotEmpty) {
        selectSession(_sessions.first);
      } else {
        createNewSession();
      }
    } else {
      notifyListeners();
    }
    return true;
  }

  /// 批量删除会话。规则同 [deleteSession]：**服务端确认删掉才动本地。**
  ///
  /// 中途失败时服务端可能已经删掉了一部分，本地则一个都没动 —— 表面上不一致，
  /// 但服务端每删一条都会广播 `session_deleted`，本机收到广播后会把那些补齐，
  /// 所以最终仍然一致，而且永远不会出现"本地删了、云端还在"。
  Future<bool> deleteSessions(List<String> sessionIds) async {
    if (sessionIds.isEmpty) return true;
    // DSH 镜像会话不走删除（见 deleteSession）；这里把它们滤掉，只处理普通对话。
    sessionIds = sessionIds
        .where((id) => !_isDshMirrorSession(id) && !isFileTransferSessionId(id))
        .toList();
    if (sessionIds.isEmpty) return true;
    final cloudBound = settingsProvider.settings.isLoggedIn &&
        settingsProvider.settings.loginAccount.trim().isNotEmpty &&
        settingsProvider.settings.loginAccount.trim() != 'guest';

    if (cloudBound) {
      for (final id in sessionIds) {
        final target = _sessions.where((s) => s.id == id).firstOrNull;
        // 从没上过云的会话，云端没有它，跳过
        if (!(target?.isSynced ?? true)) continue;
        final ok = await SyncService.instance.deleteSession(
          userId: settingsProvider.syncUserId,
          sessionId: id,
          clientSessionId: settingsProvider.clientSessionId,
        );
        if (!ok) return false;
      }
    }

    for (final id in sessionIds) {
      _storage.deleteSession(id);
      _clearDshHistoryState(id);
    }
    _sessions.removeWhere((s) => sessionIds.contains(s.id));
    if (_currentSession != null && sessionIds.contains(_currentSession!.id)) {
      if (_sessions.isNotEmpty) {
        selectSession(_sessions.first);
      } else {
        createNewSession();
      }
    } else {
      notifyListeners();
    }
    return true;
  }

  int getMessageCount(String sessionId) {
    return _storage.getMessageCountForSession(sessionId);
  }

  Future<void> sendMessage(
    String text, {
    List<String>? attachments,
    /// Agent 模式要发给宿主的图片（结构 `{data, mediaType, name}`，data 为规范 base64）。
    ///
    /// 刻意与 `attachments` 分开走：那份是 <400px 缩略图 + 本地路径，要随消息落库并同步到
    /// 云端，塞进高清原图会把云端消息撑爆；而发给宿主必须用高清，否则模型看的是糊图。
    /// 所以"存"与"发"两条路，这里只管发（发完即弃，不进消息体）。
    List<Map<String, dynamic>>? dshImages,
  }) async {
    final cleanText = text.trim();
    if (cleanText.isEmpty && (attachments == null || attachments.isEmpty)) return;
    if (_currentSession == null) createNewSession();

    // 如果大模型正在思考/回复，立即取消上一轮未完成的生成
    if (_isGenerating) {
      stopGeneration();
    }

    final online = await isNetworkOnline();

    // 语音消息智能识别：若无文字输入且包含语音条附件，静默调用 ASR 服务转写为文字喂给大模型。
    //
    // ⚠️ 转写失败必须**在这里中止**，不能像以前那样让空文本继续往下走：
    //    那条路会让空 prompt 一路打到宿主，插件 `startTurn` 用 "缺少 prompt" 拒收，
    //    用户看到的是「[1/3] 已接收任务…用时 17 秒…宿主拒绝了本轮任务」——
    //    看起来像 AI 炸了，实际只是"没配转写 Key"。2026-11-17 实测踩到。
    //    与其让它跑一趟再报个看不懂的错，不如当场告诉用户缺什么。
    String resolvedText = cleanText;
    final audioAtt = attachments?.firstWhere(
      (att) => att.startsWith('data:audio/'),
      orElse: () => '',
    );
    if (resolvedText.isEmpty && audioAtt != null && audioAtt.isNotEmpty) {
      String? asrError;
      try {
        final transcribed = await AsrService.instance.transcribeAudio(
          base64AudioData: audioAtt,
          settings: settingsProvider.settings,
        );
        if (transcribed != null && transcribed.trim().isNotEmpty) {
          resolvedText = transcribed.trim();
        } else {
          asrError = '这条语音没转成文字，所以没发出去。\n'
              '先在「设置 → 语音识别」里填好转写 Key（或端点），再发一次。';
        }
      } catch (e) {
        debugPrint('ASR 自动转写异常: $e');
        asrError = '语音转写失败：$e\n'
            '检查「设置 → 语音识别」里的端点和 Key。';
      }
      if (asrError != null) throw StateError(asrError);
    }

    // DSH 镜像会话：App 发消息始终走桥接 → DSH `session/prompt`（mode=queue）。
    // DSH 空闲时由它自己开新 turn，正在跑时进 DSH 自己的 Inbox 等当前轮结束；
    // 不再落回 App 本地 Agent 派发，避免出现「本地 UUID 助手气泡 vs DSH 历史
    // seg:tN」两套消息、断线后还要去中继消息表取回。实时过程/结果统一来自
    // DSH 的 `dsh_stream` 与 `dsh-history`。
    final mirrorSessionId = _currentSession?.id;
    if (_isDshMirrorSession(mirrorSessionId)) {
      if (!online) {
        throw StateError('DSH 会话需要电脑端桥接在线才能发送');
      }
      final caps = AgentBackends.capabilitiesOf(mirrorSessionId);
      final imgs = dshImages ?? const <Map<String, dynamic>>[];
      final hasAtts = attachments != null && attachments.isNotEmpty;
      if (imgs.isNotEmpty && !caps.images) {
        throw StateError('当前后端不支持发送图片');
      }
      if (hasAtts && !caps.attachments) {
        throw StateError('当前后端不支持发送文件附件');
      }
      if (_isGenerating) {
        // 兼容升级前残留的本地派发状态：先把本地流停掉，后续统一交给 DSH。
        _cancelLocalGenerationRuntime();
      }
      await refreshDshMirrorQueueState();
      final running = _dshMirrorRunning;
      if (running && !caps.queue) {
        throw StateError('当前后端正在运行且不支持排队发送');
      }
      // 本地乐观气泡：
      // · 附件/图片缩略图不会随 DSH 的 user/message 文本事件回来，始终先落一条；
      // · DSH 空闲时文字消息也先落一条（DSH 回显 dsh:<sid>:<seq> 时按内容认领，
      //   保留这条本地气泡）；DSH 正在跑时文字进 Inbox，等 DSH 真正接收时再出现。
      final optimistic = <ChatMessage>[];
      if (hasAtts) {
        optimistic.add(ChatMessage(
          id: const Uuid().v4(),
          sessionId: mirrorSessionId!,
          role: MessageRole.user,
          content: '',
          attachments: List<String>.from(attachments),
          status: 'completed',
        ));
      }
      if (!running && resolvedText.isNotEmpty) {
        optimistic.add(ChatMessage(
          id: const Uuid().v4(),
          sessionId: mirrorSessionId!,
          role: MessageRole.user,
          content: resolvedText,
          status: 'completed',
        ));
      }
      for (final m in optimistic) {
        _insertMessageByDshOrder(m);
        await _storage.saveMessage(m);
      }
      if (optimistic.isNotEmpty) notifyListeners();
      try {
        await _enqueueDshMirrorMessage(
          sessionId: AgentBackends.rawSessionId(mirrorSessionId!),
          prompt: resolvedText,
          dshImages: imgs,
          attachments: attachments,
          backend: AgentBackends.backendOf(mirrorSessionId) ?? AgentBackends.dsh,
        );
        // 2026-12-27：发出第一条消息后这条就不再是空草稿 —— 交给 DSH 目录同步接管。
        _freshBlankDshIds.remove(mirrorSessionId);
        // 2026-12-27（审阅意见 #1）：会话行也得立刻落盘 —— 否则在 DSH 目录同步把这一行
        // 带回来之前 App 被杀 / 重启，本地只剩乐观消息，要靠孤儿消息恢复逻辑拼回会话
        // （标题会先变成消息开头，还会被当普通会话反向补传一次）。isSynced 仍留 false，
        // 等目录同步把远端那一行对齐时再置 true。
        final sessionRow = _sessions
                .where((s) => s.id == mirrorSessionId)
                .firstOrNull ??
            (_currentSession?.id == mirrorSessionId ? _currentSession : null);
        if (sessionRow != null && !_storage.hasSession(sessionRow.id)) {
          await _storage.saveSession(sessionRow);
        }
      } catch (_) {
        // 发送失败：把乐观气泡撤掉，输入框由 chat_input_bar 恢复。
        for (final m in optimistic) {
          if (!_isDisposed) _messages.removeWhere((x) => x.id == m.id);
          await _storage.deleteMessage(m.id);
        }
        if (!_isDisposed) notifyListeners();
        rethrow;
      }
      return;
    }

    // 分离图片附件与其他类型，支持图片+文字消息分两个消息框发送（先发图片，再发文字）
    final hasAttachments = attachments != null && attachments.isNotEmpty;
    final hasText = resolvedText.isNotEmpty;
    final List<ChatMessage> userMsgsToSend = [];

    if (hasAttachments && hasText && !attachments.any((att) => att.startsWith('data:audio/'))) {
      // 纯图片/通用文件拆分：第1个气泡发送附件，第2个气泡发送纯文字
      final mediaMsg = ChatMessage(
        id: const Uuid().v4(),
        sessionId: _currentSession!.id,
        role: MessageRole.user,
        content: '',
        attachments: List<String>.from(attachments),
        status: online ? 'completed' : 'error',
      );
      final textMsg = ChatMessage(
        id: const Uuid().v4(),
        sessionId: _currentSession!.id,
        role: MessageRole.user,
        content: resolvedText,
        attachments: null,
        status: online ? 'completed' : 'error',
      );
      userMsgsToSend.add(mediaMsg);
      userMsgsToSend.add(textMsg);
    } else {
      // 语音消息（保留语音气泡条并挂载识别文本供大模型理解）或单条纯文本消息
      final userMsg = ChatMessage(
        id: const Uuid().v4(),
        sessionId: _currentSession!.id,
        role: MessageRole.user,
        content: resolvedText,
        attachments: attachments,
        status: online ? 'completed' : 'error',
      );
      userMsgsToSend.add(userMsg);
    }

    if (!online) {
      // 无网络：将消息标记为 error 状态，落盘并上屏，不推送到后端，不触发大模型请求
      for (final msg in userMsgsToSend) {
        _messages.add(msg);
        await _storage.saveMessage(msg);
      }
      // 但必须**记进待推队列**：不然服务器回来时没人知道这几条还没上云，
      // 它们就永远只留在这台设备上（另一端看不到）。见 SyncService.flushPendingPushes。
      await SyncService.instance.enqueuePendingPush(userMsgsToSend);

      if (_messages.isNotEmpty && _currentSession!.title == '新对话') {
        final titleText = cleanText.isNotEmpty
            ? cleanText
            : (resolvedText.isNotEmpty ? resolvedText : ((audioAtt != null && audioAtt.isNotEmpty) ? '语音消息' : '图片/文件消息'));
        _currentSession!.title = titleText.length > 20 ? '${titleText.substring(0, 20)}...' : titleText;
        await _storage.saveSession(_currentSession!);
      }
      notifyListeners();
      return;
    }

    for (final msg in userMsgsToSend) {
      _messages.add(msg);
      await _storage.saveMessage(msg);
    }

    // 静默实时推送到服务器
    SyncService.instance.pushMessages(
      userId: settingsProvider.syncUserId,
      messages: userMsgsToSend,
      clientSessionId: settingsProvider.clientSessionId,
    );

    // 自动更新会话标题（若为第一轮消息）
    if (_currentSession!.title == '新对话') {
      final titleText = cleanText.isNotEmpty
          ? cleanText
          : (resolvedText.isNotEmpty ? resolvedText : ((audioAtt != null && audioAtt.isNotEmpty) ? '语音消息' : '图片/文件消息'));
      _currentSession!.title = titleText.length > 20 ? '${titleText.substring(0, 20)}...' : titleText;
      await _storage.saveSession(_currentSession!);
    }

    // `dsh:` 镜像会话已在上面提前返回；走到这里的普通会话固定直连模型，
    // 不再读取已移除的「默认 Agent 模式」开关。
    const isAgentMode = false;
    // 开新一轮：清空上一轮的思考/步骤缓冲（也含被插话打断的半截）
    _resetTurnTrace();
    final assistantMsg = ChatMessage(
      id: const Uuid().v4(),
      sessionId: _currentSession!.id,
      role: MessageRole.assistant,
      content: '',
      // Agent 模式下这里**不再预填** "🤖 正在连接本地 Agent 调度管道..."：那是
      // 执行步骤、不是思考，预填会让人以为模型已经开始想了。宿主的真实思考到了
      // 才显示（💭 流），等待期间正文区照旧显示"正在思考中…"。
      reasoningContent: '',
      isStreaming: true,
      isAgentMode: isAgentMode,
    );

    _messages.add(assistantMsg);
    _isGenerating = true;
    // Agent 模式先跑本地执行阶段；普通模式直接就是生成/润色阶段
    _turnPhase = isAgentMode ? TurnPhase.executing : TurnPhase.polishing;
    notifyListeners();

    final activeEp = settingsProvider.activeEndpoint;
    final agentSettings = {
      'apiEndpoint': activeEp?.endpoint ?? '',
      'apiKey': activeEp?.apiKey ?? '',
      'modelName': activeEp?.modelName ?? '',
      'systemInstruction': settingsProvider.settings.systemPrompt,
      'contextLength': activeEp?.contextLength ?? 30000,
      'agentMode': isAgentMode,
      'agentToken': settingsProvider.settings.harnessToken,
      'agentHarnessUrl': settingsProvider.settings.harnessServiceUrl,
      'agentWorkspace': _effectiveAgentWorkspace(),
      'agentSessionId': _effectiveAgentSessionId(),
      'agentReasoningEffort': settingsProvider.settings.agentReasoningEffort,
      'agentPermission': settingsProvider.settings.agentPermission,
      'agentModel': settingsProvider.settings.agentModel,
      // 二次润色已移除：Agent 由后端直接输出最终结果。
      'sessionSummary': _currentSession?.summary,
    };

    // 无论用户在生成过程中是否强杀 App，服务器均已收到托管生成任务，持续生成并落盘，下次启动自动同步
    if (!isAgentMode) {
      SyncService.instance.requestServerBackgroundGeneration(
        userId: settingsProvider.syncUserId,
        assistantMessageId: assistantMsg.id,
        messages: _messages.where((m) => !m.isStreaming).toList(),
        clientSessionId: settingsProvider.clientSessionId,
        settings: agentSettings,
      );
    }

    final startTime = DateTime.now();
    final cancelToken = CancelToken();
    _cancelToken = cancelToken;
    // 本轮编号：插话会立刻开新一轮，而旧一轮的 SSE 事件可能姗姗来迟
    // （done/error/chunk 都可能），必须让它们认领自己那一轮，否则会把新一轮的
    // 生成状态、气泡内容改坏 —— 表现为"插话后没有新消息、按钮卡在停止态"。
    final myTurn = ++_turnSeq;

    try {
      // 【图片诊断】②.5 分流：确认图片是否走到了 Agent 分支。
      // 非 Agent 模式是直连模型 API 的 —— 那条路不经过桥接、DSH 也看不到，
      // 图片自然到不了（这是"图发了但模型没看到"的一种可能）。
      debugPrint('[图片诊断] ②.5 ChatProvider：dshImages=${dshImages?.length ?? 0} 张，isAgentMode=$isAgentMode');
      if (isAgentMode) {
        // --- 走服务端中继调度 Agent 管道，确保本地 Harness 执行结果无缝回传并与 LLM 整合 ---
        final stream = SyncService.instance.streamServerAgentChat(
          userId: settingsProvider.syncUserId,
          clientSessionId: settingsProvider.clientSessionId,
          assistantMessageId: assistantMsg.id,
          messages: _messages.where((m) => !m.isStreaming).toList(),
          settings: agentSettings,
          images: dshImages,
          cancelToken: cancelToken,
        );

        if (settingsProvider.settings.autoSpeakResponse) {
          TtsService.instance.beginResponseStream(settingsProvider.settings);
        }
        _streamSub = stream.listen(
          (chunk) {
            // 过期轮次的事件直接丢弃（插话后旧流可能还会吐 done/error）
            if (myTurn != _turnSeq) return;
            if (chunk['error'] != null) {
              _flushUiNow();   // 收尾：把缓冲区里最后一段刷出来
              assistantMsg.isStreaming = false;
              // 「连都没连上中继」和「跑起来之后出错」必须分开（判据见
              // SyncService.errorCodeStreamNotEstablished）：前者任务压根没派发出去，
              // 可以安全重试；后者可能已经在电脑上跑过了，**绝不能**重发。
              final neverSent =
                  chunk['errorCode'] == SyncService.errorCodeStreamNotEstablished;
              assistantMsg.content += '\n\n*(智能体执行异常: ${chunk['error']})*';
              if (neverSent) {
                _dispatchStatusEvidence.add(_dispatchStatusCheckKey(
                  settingsProvider.syncUserId.trim(),
                  assistantMsg.id,
                ));
                assistantMsg.content +=
                    '\n\n*（只有中继确认未派发时才会提供重试；状态未知或已派发时不会重试。）*';
              }
              _storage.saveMessage(assistantMsg);
              _isGenerating = false;
              _cancelToken = null;
              notifyListeners();
              return;
            }

            // 宿主请求用户拍板：输入框上方出卡片，同时弹窗 + 发系统通知
            // （App 不在前台时只能靠通知提醒）
            if (chunk['approval'] is Map) {
              _setPendingApproval({
                ...Map<String, dynamic>.from(chunk['approval'] as Map),
                if (chunk['taskId'] != null) 'taskId': chunk['taskId'],
                'messageId': assistantMsg.id,
              });
              return;
            }

            if (chunk['agent_started'] == true) {
              final step = chunk['initialStep']?.toString() ?? '任务已派发至本地 Harness';
              _stepLog.add(step);
              _turnPhase = TurnPhase.executing;
              notifyListeners();
              return;
            }

            if (chunk['step'] != null) {
              _absorbStep(
                chunk['step'].toString(),
                detail: chunk['detail']?.toString() ?? '',
                kind: chunk['kind']?.toString() ?? '',
                tool: chunk['tool']?.toString() ?? '',
                status: chunk['status']?.toString() ?? '',
                callId: chunk['callId']?.toString() ?? '',
              );
              // 思维链只显示宿主真实的思考（💭 流）；派发/工具/完成这些执行步骤
              // 走 agentExecution，不再混进同一个字符串冒充"思考过程"。
              if (_harnessThinking.isNotEmpty) {
                assistantMsg.reasoningContent = _harnessThinking.toString();
              }
              if (_turnPhase != TurnPhase.executing) _turnPhase = TurnPhase.executing;
              notifyListeners();
              return;
            }

            // 服务端在本地执行结束、转入思考 API 润色时下发；此后插话只是掐断一段
            // 便宜的文本生成，不会丢本地已经跑完的活
            if (chunk['phase'] != null) {
              _turnPhase = chunk['phase'].toString() == 'polishing'
                  ? TurnPhase.polishing
                  : TurnPhase.executing;
              notifyListeners();
              return;
            }

            if (chunk['agent_finished'] == true) {
              // 执行阶段结束：把这一轮的步骤固化下来（宿主回传的优先，缺失时用本地
              // 实时收集的那份）。以前这里往思维链里追一句 "✅ 执行完毕"，现在
              // 步骤有了自己的位置，不再污染思考文本。
              final result = chunk['result'];
              if (result is Map) {
                final rec = AgentExecutionRecord.fromMap(result);
                assistantMsg.agentExecution = _composeExecution(
                  status: rec.status,
                  relaySteps: rec.steps,
                  rawOutput: rec.rawOutput,
                  timestamp: rec.timestamp,
                );
              } else if (_stepLog.isNotEmpty) {
                assistantMsg.agentExecution = _composeExecution(status: 'completed');
              }
              _turnPhase = TurnPhase.polishing;
              notifyListeners();
              return;
            }

            if (chunk['done'] == true) {
              _flushUiNow();   // 收尾：把缓冲区里最后一段刷出来
              assistantMsg.isStreaming = false;
              assistantMsg.elapsedSeconds = DateTime.now().difference(startTime).inSeconds;
              if (chunk['fullContent'] != null && chunk['fullContent'].toString().isNotEmpty) {
                assistantMsg.content = chunk['fullContent'].toString();
              }
              // 过程气泡的思考只用**宿主那份真实思考**。润色模型的思考属于回答气泡
              // （服务端现在把润色内容放在另一条消息上，见 answerMessageId）——
              // 以前无条件用 fullReasoning 覆盖，卡片会在收尾瞬间整段换内容。
              final doneAnswerId = chunk['answerMessageId']?.toString() ?? '';
              if (_harnessThinking.isNotEmpty) {
                assistantMsg.reasoningContent = _harnessThinking.toString();
              } else if (doneAnswerId.isEmpty) {
                // 老版本中继（没有回答气泡）才回退用润色模型的思考
                final fallbackReasoning = (chunk['fullReasoning']?.toString() ?? '').trim();
                if (fallbackReasoning.isNotEmpty) {
                  assistantMsg.reasoningContent = fallbackReasoning;
              } else if (_polishThinking.isNotEmpty) {
              // ⚠️ 有的模型/接口把**正文**放在 `reasoning` 字段里，`content` 一直是空。
              //    判据：正文为空 + 这里攒了内容 → 那其实是正文，不能当思考藏进卡片。
              //    （实测：「点击重新生成正文跑思维链里了」——正文区一直显示
              //      「正在思考中...」，而「已深度思考」卡片展开后里面是正文。）
              if (assistantMsg.content.trim().isEmpty) {
                assistantMsg.content = _polishThinking.toString();
                assistantMsg.reasoningContent = '';
              } else {
                assistantMsg.reasoningContent = _polishThinking.toString();
              }
                }
              }
              if (chunk['agentExecution'] is Map) {
                final rec = AgentExecutionRecord.fromMap(chunk['agentExecution'] as Map<dynamic, dynamic>);
                assistantMsg.agentExecution = _composeExecution(
                  status: rec.status,
                  relaySteps: rec.steps,
                  rawOutput: rec.rawOutput,
                  timestamp: rec.timestamp,
                );
              } else if (_stepLog.isNotEmpty) {
                assistantMsg.agentExecution = _composeExecution(status: 'completed');
              }
              // 中继明确回报「本地桥接不在线」：它在派发任务**之前**就 return 了
              // （server.ts 的 !isAgentOnline 分支），所以这一轮绝对没有执行过 ——
              // Agent Offline 是启动派发状态查询的正向证据；最终仍要等中继确认未派发。

              // 回答气泡收尾：即使整轮一个 chunk 都没收到（断线/切换设备），
              // 服务端给的 answerContent 也能把内容补齐
              if (doneAnswerId.isNotEmpty) {
                _finalizeAnswerMessage(
                  answerId: doneAnswerId,
                  answerContent: chunk['answerContent']?.toString() ?? '',
                  sessionId: assistantMsg.sessionId,
                  elapsedSeconds: assistantMsg.elapsedSeconds,
                  startTime: startTime,
                );
              }
              _storage.saveMessage(assistantMsg);
              SyncService.instance.pushMessages(
                userId: settingsProvider.syncUserId,
                messages: [assistantMsg],
                clientSessionId: settingsProvider.clientSessionId,
              );
              _isGenerating = false;
              _cancelToken = null;
              notifyListeners();

              // 自动朗读：有回答气泡时读**回答**（润色后的版本），没有才读过程正文
              final spokenText = doneAnswerId.isNotEmpty
                  ? (chunk['answerContent']?.toString() ?? '').trim()
                  : assistantMsg.content.trim();
              if (settingsProvider.settings.autoSpeakResponse) {
                final hasStream = TtsService.instance.streamHasInput;
                if (doneAnswerId.isNotEmpty && hasStream) {
                  // 回答气泡的增量已经边到边读；这里只把最后半句冲出来，不重读整段。
                  TtsService.instance.finishResponseStream();
                } else if (spokenText.isNotEmpty) {
                  // 没走增量（如润色关闭、只有过程正文、或服务端只在 done 补全文）→ 回退整段读。
                  TtsService.instance.speak(spokenText, settingsProvider.settings);
                } else {
                  TtsService.instance.stop();
                }
              }
              return;
            }

            final contentDelta = chunk['content'] as String? ?? '';
            final reasoningDelta = chunk['reasoning'] as String? ?? '';
            final answerId = chunk['answerMessageId']?.toString() ?? '';

            if (answerId.isNotEmpty) {
              // 润色阶段：这段内容属于**回答气泡**（第二条消息），不写进过程气泡
              _absorbAnswerDelta(answerId, contentDelta, reasoningDelta);
              return;
            }
            if (contentDelta.isNotEmpty) {
              // 宿主自己说的话 → 过程气泡的**正文**（按用户给的结构图，它显示在
              // 思维链容器下方；不再同时塞进时间线，否则同一段话会出现两次）
              assistantMsg.content += contentDelta;
            }
            if (reasoningDelta.isNotEmpty) {
              // 兜底（老版本中继）：没有 answerMessageId 的 reasoning 只可能是润色模型
              // 的思考，先暂存不显示，避免混进宿主的思维链
              _polishThinking.write(reasoningDelta);
            }
            // 节流：过程气泡的正文也是每 chunk 都在长，同一个道理
            _notifyThrottled();
          },
          onError: (err) {
            if (err is DioException && CancelToken.isCancel(err)) {
              return;
            }
            assistantMsg.isStreaming = false;
            // 流断了 ≠ 没答案：服务端那一轮通常还在跑完、并把完整结果落库。
            // 这里只留一句轻提示（不再吓唬用户"桥接离线"），然后**反复**对账 ——
            // 以前只拉一次：电脑端那一轮往往还在跑（实测 DSH 还在思考时必然落空），
            // 而对账本身还可能被并发的同步挡掉（pullAndMergeMessages 的 _isSyncing
            // 闸门会直接 return 0），于是占位文案就永久挂在那儿、再也取不回来。
            if (assistantMsg.content.trim().isEmpty) {
              assistantMsg.content = ChatMessage.interruptedPlaceholder;
            }
            _storage.saveMessage(assistantMsg);
            _isGenerating = false;
            _cancelToken = null;
            notifyListeners();
            unawaited(_retrieveInterruptedResult(assistantMsg.id));
          },
          onDone: () {
            if (assistantMsg.isStreaming) {
              assistantMsg.isStreaming = false;
              assistantMsg.elapsedSeconds = DateTime.now().difference(startTime).inSeconds;
              _storage.saveMessage(assistantMsg);
              _isGenerating = false;
              _cancelToken = null;
              notifyListeners();
            }
          },
        );
      } else {
        // --- 非 Agent 模式：直连模型接口流式输出（结合固定前缀与历史增量摘要） ---
        final stream = _apiService.streamChatCompletion(
          history: _messages.where((m) => !m.isStreaming).toList(),
          settings: settingsProvider.settings,
          sessionSummary: _currentSession?.summary,
          cancelToken: cancelToken,
        );

        if (settingsProvider.settings.autoSpeakResponse) {
          TtsService.instance.beginResponseStream(settingsProvider.settings);
        }
        _streamSub = stream.listen(
          (chunk) {
            if (chunk['done'] == true) {
              _flushUiNow();   // 收尾：把缓冲区里最后一段刷出来
              assistantMsg.isStreaming = false;
              assistantMsg.elapsedSeconds = DateTime.now().difference(startTime).inSeconds;
              _storage.saveMessage(assistantMsg);
              SyncService.instance.pushMessages(
                userId: settingsProvider.syncUserId,
                messages: [assistantMsg],
                clientSessionId: settingsProvider.clientSessionId,
              );
              _isGenerating = false;
              _cancelToken = null;
              notifyListeners();

              // 若开启了自动朗读：流式时已逐句读的就收尾；没喂到内容则回退整段读。
              if (settingsProvider.settings.autoSpeakResponse) {
                if (TtsService.instance.streamHasInput) {
                  TtsService.instance.finishResponseStream();
                } else if (assistantMsg.content.trim().isNotEmpty) {
                  TtsService.instance.speak(
                    assistantMsg.content.trim(),
                    settingsProvider.settings,
                  );
                } else {
                  TtsService.instance.stop();
                }
              }

              // 异步后台检测是否触发上下文滑动截断与自动摘要生成
              _checkAndTriggerBackgroundSummary();
              return;
            }

            final contentDelta = chunk['content'] as String? ?? '';
            final reasoningDelta = chunk['reasoning'] as String? ?? '';

            if (reasoningDelta.isNotEmpty) {
              assistantMsg.reasoningContent = (assistantMsg.reasoningContent ?? '') + reasoningDelta;
            }
            if (contentDelta.isNotEmpty) {
              assistantMsg.content += contentDelta;
              if (settingsProvider.settings.autoSpeakResponse) {
                TtsService.instance.feedResponseDelta(contentDelta);
              }
            }
            notifyListeners();
          },
          onError: (err) {
            if (err is DioException && CancelToken.isCancel(err)) {
              return;
            }
            final isConnErr = err is SocketException ||
                (err is DioException && (err.type == DioExceptionType.connectionError || err.type == DioExceptionType.connectionTimeout));
            if (isConnErr && assistantMsg.content.isEmpty && (assistantMsg.reasoningContent?.isEmpty ?? true)) {
              final lastUserMsg = userMsgsToSend.isNotEmpty ? userMsgsToSend.last : null;
              if (lastUserMsg != null) {
                lastUserMsg.status = 'error';
                _storage.saveMessage(lastUserMsg);
              }
              _messages.remove(assistantMsg);
              _storage.deleteMessage(assistantMsg.id);
              _isGenerating = false;
              _cancelToken = null;
              notifyListeners();
              return;
            }
            assistantMsg.isStreaming = false;
            assistantMsg.content += '\n\n*(请求异常，请检查 API Key 或网络设置)*';
            _storage.saveMessage(assistantMsg);
            _isGenerating = false;
            _cancelToken = null;
            notifyListeners();
          },
          onDone: () {
            if (assistantMsg.isStreaming) {
              assistantMsg.isStreaming = false;
              assistantMsg.elapsedSeconds = DateTime.now().difference(startTime).inSeconds;
              _storage.saveMessage(assistantMsg);
              SyncService.instance.pushMessages(
                userId: settingsProvider.syncUserId,
                messages: [assistantMsg],
                clientSessionId: settingsProvider.clientSessionId,
              );
            }
            _isGenerating = false;
            _cancelToken = null;
            notifyListeners();
          },
        );
      }
    } catch (e) {
      if (e is DioException && CancelToken.isCancel(e)) {
        return;
      }
      final lastUserMsg = userMsgsToSend.isNotEmpty ? userMsgsToSend.last : null;
      if (lastUserMsg != null) {
        lastUserMsg.status = 'error';
        await _storage.saveMessage(lastUserMsg);
      }
      _messages.remove(assistantMsg);
      await _storage.deleteMessage(assistantMsg.id);
      _isGenerating = false;
      _cancelToken = null;
      notifyListeners();
    }
  }

  Future<bool> resendMessage(String messageId) async {
    final idx = _messages.indexWhere((m) => m.id == messageId);
    if (idx == -1) return false;
    final userMsg = _messages[idx];
    if (userMsg.role != MessageRole.user) return false;
    // 会话可能为空（用户把会话全删了，列表现在是合法空态）—— 那时没有会话可重发。
    // 下面几处 `_currentSession!` 依赖这里挡住。
    if (_currentSession == null) return false;

    final online = await isNetworkOnline();
    if (!online) {
      // 依然无网络，保持 error 状态
      return false;
    }

    if (_isGenerating) {
      stopGeneration();
    }

    // 网络已连通，更新状态并重新推送给后端
    userMsg.status = 'completed';
    await _storage.saveMessage(userMsg);

    // 1. 推送到后端
    SyncService.instance.pushMessages(
      userId: settingsProvider.syncUserId,
      messages: [userMsg],
      clientSessionId: settingsProvider.clientSessionId,
    );

    // 2. 创建助理消息
    final assistantMsg = ChatMessage(
      id: const Uuid().v4(),
      sessionId: _currentSession!.id,
      role: MessageRole.assistant,
      content: '',
      reasoningContent: '',
      isStreaming: true,
    );
    _messages.add(assistantMsg);
    _isGenerating = true;
    notifyListeners();

    final activeEp = settingsProvider.activeEndpoint;
    SyncService.instance.requestServerBackgroundGeneration(
      userId: settingsProvider.syncUserId,
      assistantMessageId: assistantMsg.id,
      messages: _messages.where((m) => !m.isStreaming).toList(),
      clientSessionId: settingsProvider.clientSessionId,
      settings: {
        'apiEndpoint': activeEp?.endpoint ?? '',
        'apiKey': activeEp?.apiKey ?? '',
        'modelName': activeEp?.modelName ?? '',
        'systemInstruction': settingsProvider.settings.systemPrompt,
        'contextLength': activeEp?.contextLength ?? 30000,
        'agentMode': false,
        'agentToken': settingsProvider.settings.harnessToken,
        'agentHarnessUrl': settingsProvider.settings.harnessServiceUrl,
        'agentWorkspace': _effectiveAgentWorkspace(),
        'agentSessionId': _effectiveAgentSessionId(),
      },
    );

    final startTime = DateTime.now();
    final cancelToken = CancelToken();
    _cancelToken = cancelToken;
    // 本轮编号：插话会立刻开新一轮，而旧一轮的 SSE 事件可能姗姗来迟
    // （done/error/chunk 都可能），必须让它们认领自己那一轮，否则会把新一轮的
    // 生成状态、气泡内容改坏 —— 表现为"插话后没有新消息、按钮卡在停止态"。
    final myTurn = ++_turnSeq;

    try {
      final stream = _apiService.streamChatCompletion(
        history: _messages.where((m) => !m.isStreaming).toList(),
        settings: settingsProvider.settings,
        cancelToken: cancelToken,
      );

      _streamSub = stream.listen(
        (chunk) {
          // 过期轮次的事件直接丢弃（插话后旧流可能还会吐 done/error）
          if (myTurn != _turnSeq) return;
          if (chunk['done'] == true) {
            _flushUiNow();   // 收尾：把缓冲区里最后一段刷出来
            assistantMsg.isStreaming = false;
            assistantMsg.elapsedSeconds = DateTime.now().difference(startTime).inSeconds;
            _storage.saveMessage(assistantMsg);
            SyncService.instance.pushMessages(
              userId: settingsProvider.syncUserId,
              messages: [assistantMsg],
              clientSessionId: settingsProvider.clientSessionId,
            );
            _isGenerating = false;
            _cancelToken = null;
            notifyListeners();
            return;
          }

          final contentDelta = chunk['content'] as String? ?? '';
          final reasoningDelta = chunk['reasoning'] as String? ?? '';

          if (reasoningDelta.isNotEmpty) {
            assistantMsg.reasoningContent = (assistantMsg.reasoningContent ?? '') + reasoningDelta;
          }
          if (contentDelta.isNotEmpty) {
            assistantMsg.content += contentDelta;
          }
          notifyListeners();
        },
        onError: (err) {
          if (err is DioException && CancelToken.isCancel(err)) {
            return;
          }
          final isConnErr = err is SocketException ||
              (err is DioException && (err.type == DioExceptionType.connectionError || err.type == DioExceptionType.connectionTimeout));
          if (isConnErr && assistantMsg.content.isEmpty && (assistantMsg.reasoningContent?.isEmpty ?? true)) {
            userMsg.status = 'error';
            _storage.saveMessage(userMsg);
            _messages.remove(assistantMsg);
            _storage.deleteMessage(assistantMsg.id);
            _isGenerating = false;
            _cancelToken = null;
            notifyListeners();
            return;
          }
          assistantMsg.isStreaming = false;
          assistantMsg.content += '\n\n*(请求异常，请检查 API Key 或网络设置)*';
          _storage.saveMessage(assistantMsg);
          _isGenerating = false;
          _cancelToken = null;
          notifyListeners();
        },
        onDone: () {
          if (assistantMsg.isStreaming) {
            assistantMsg.isStreaming = false;
            assistantMsg.elapsedSeconds = DateTime.now().difference(startTime).inSeconds;
            _storage.saveMessage(assistantMsg);
            SyncService.instance.pushMessages(
              userId: settingsProvider.syncUserId,
              messages: [assistantMsg],
              clientSessionId: settingsProvider.clientSessionId,
            );
          }
          _isGenerating = false;
          _cancelToken = null;
          notifyListeners();
        },
      );
    } catch (e) {
      if (e is DioException && CancelToken.isCancel(e)) {
        return false;
      }
      userMsg.status = 'error';
      await _storage.saveMessage(userMsg);
      _messages.remove(assistantMsg);
      await _storage.deleteMessage(assistantMsg.id);
      _isGenerating = false;
      _cancelToken = null;
      notifyListeners();
      return false;
    }
    return true;
  }

  /// 中继是否明确回报「本地桥接不在线」—— 也就是任务在派发前就被挡下了。
  ///
  /// 为什么只认这个字段：`server.ts` 的 `!isAgentOnline` 分支在**下发任务之前**就
  /// return，并把 `rawOutput: 'Agent Offline'` 写进 agentExecution —— 这是"确定没
  /// 执行过"的正向证据。反过来，执行超时 / 工具报错 / 流中断 的 agentExecution 也是
  /// `status: 'failed'`，但那些任务**真在电脑上跑过**，绝不能因为"也是 failed"就放行。
  static bool _isAgentOfflineResult(AgentExecutionRecord? rec) =>
      rec != null && rec.status == 'failed' && rec.rawOutput == 'Agent Offline';

  /// 下标 [idx] 这条 assistant 消息，是不是 Agent 轮次里的「润色回答」气泡。
  ///
  /// 回答气泡的 `isAgentMode` 是 **false**（它不挂过程卡片，见 _absorbAnswerDelta），
  /// 但紧挨在它前面的 assistant 就是那一轮的过程消息。这个区别很关键：对回答气泡
  /// 点「重新生成」，等于把整轮 Agent 任务再跑一遍 —— 正是要防的重复执行。
  bool _isAgentPolishAnswer(int idx) {
    for (var i = idx - 1; i >= 0; i--) {
      final m = _messages[i];
      if (m.role != MessageRole.assistant) continue;
      return m.isAgentMode;
    }
    return false;
  }

  /// 下标 [idx] 之前最近的那条用户消息（重试"没派发出去"的一轮时要用它的原文和图片）。
  ChatMessage? _userMessageBefore(int idx) {
    for (var i = idx - 1; i >= 0; i--) {
      final m = _messages[i];
      if (m.role == MessageRole.user) return m;
    }
    return null;
  }

  String _dispatchStatusCheckKey(String userId, String messageId) =>
      '$userId::$messageId';

  /// 仅对已经有「未建立 SSE」或「Agent Offline」正向证据的失败消息查中继。
  ///
  /// 请求在渲染时启动，完成前 `canRegenerateMessage` 一律返回 false；查询失败也会
  /// 清掉本地候选标记，按 fail closed 处理，避免用户点了重试后才发现没有权限。
  void _startAgentDispatchStatusCheck(ChatMessage message, String userId) {
    final key = _dispatchStatusCheckKey(userId, message.id);
    if (!_dispatchStatusChecksStarted.add(key)) return;
    unawaited(_confirmAgentDispatchStatus(
      key: key,
      userId: userId,
      messageId: message.id,
      clientSessionId: settingsProvider.clientSessionId.trim(),
    ));
  }

  Future<void> _confirmAgentDispatchStatus({
    required String key,
    required String userId,
    required String messageId,
    required String clientSessionId,
  }) async {
    bool? dispatched;
    final url = '${AppConfig.normalizedServerBaseUrl}'
        '/api/agent/dispatch-status/${Uri.encodeComponent(userId)}'
        '/${Uri.encodeComponent(messageId)}';
    debugPrint(
      '[Dispatch] 查询开始 messageId=$messageId URL=$url '
      'userIdEmpty=${userId.isEmpty} clientSessionIdEmpty=${clientSessionId.isEmpty}',
    );
    try {
      if (userId.isEmpty || clientSessionId.isEmpty) {
        throw StateError('缺少中继查询所需的登录身份');
      }
      final response = await _dispatchStatusDio.get<dynamic>(
        url,
        options: Options(
          headers: {'x-client-session-id': clientSessionId},
        ),
      );
      final payload = response.data;
      debugPrint(
        '[Dispatch] 查询返回 messageId=$messageId HTTP=${response.statusCode} body=$payload',
      );
      if (payload is! Map || payload['dispatched'] is! bool) {
        throw const FormatException('中继派发状态响应格式无效');
      }
      dispatched = payload['dispatched'] as bool;
      debugPrint('[Dispatch] 解析完成 messageId=$messageId dispatched=$dispatched');
    } catch (error) {
      // 不把网络 / 5xx / 格式错误折算成「未派发」；结果保持 null，下面按不许重试处理。
      final failedResponse = error is DioException ? error.response : null;
      final errorMessage = error is DioException ? error.message : error.toString();
      debugPrint(
        '[Dispatch] 查询异常 messageId=$messageId type=${error.runtimeType} '
        'message=$errorMessage HTTP=${failedResponse?.statusCode} '
        'body=${failedResponse?.data}',
      );
    }

    if (_isDisposed) return;
    if (settingsProvider.syncUserId.trim() != userId ||
        settingsProvider.clientSessionId.trim() != clientSessionId) {
      // 查询期间账号或登录槽位切换了：丢弃旧响应，账号切回来时允许用新凭证再查。
      _dispatchStatusChecksStarted.remove(key);
      return;
    }

    // 查询本身失败（超时 / 5xx / 格式错）时 dispatched 保持 null，结果**未知**。
    //
    // ⚠️ 绝不能把「未知」当成「没派发过」写进数据库 —— 否则一次网络抖动就把这条
    // 消息永久钉成「不许重试」，用户等多久、重进多少次都不会出现按钮
    // （2026-11-26 22:52 真机实测踩到：12 秒超时 → 落库 false → 按钮永不出现）。
    // 正确做法是保持未知、清掉「已开始」标记，下次长按菜单时重新查一次。
    if (dispatched == null) {
      _dispatchStatusChecksStarted.remove(key);
      debugPrint(
        '[Dispatch] 结果未定 messageId=$messageId 保持未知，不落库，下次再查',
      );
      return;
    }

    final currentIndex = _messages.indexWhere((candidate) => candidate.id == messageId);
    debugPrint(
      '[Dispatch] 落库定位 messageId=$messageId currentIndex=$currentIndex '
      'hit=${currentIndex >= 0}',
    );
    if (currentIndex >= 0) {
      final currentMessage = _messages[currentIndex];
      // 只有中继明确回答 false 才保留安全重试资格；true、异常和解析失败一律关闭。
      currentMessage.neverDispatched = dispatched == false;
      debugPrint(
        '[Dispatch] 落库赋值 messageId=$messageId currentIndex=$currentIndex '
        'neverDispatched=${currentMessage.neverDispatched}',
      );
      try {
        await _storage.saveMessage(currentMessage);
      } catch (error) {
        debugPrint(
          '[Dispatch] 落库异常 messageId=$messageId type=${error.runtimeType} '
          'message=$error',
        );
      }
    }
    _dispatchStatusChecksCompleted.add(key);
    if (!_isDisposed) notifyListeners();
  }

  /// 长按菜单用：这条消息能不能「重新生成 / 重试」。
  ///
  /// 规则和 [regenerateLatestAssistantMessage] 的守卫**必须完全一致** —— 菜单里
  /// 看得见的，点下去一定执行；看不见的，就算绕过界面调用也进不去。
  ///
  /// 为什么不再看新消息默认设置：默认 Agent 模式开关已移除，而且它跟一条历史
  /// 消息属于哪种模式毫无关系。以前带着它，只要默认模式设成 agent，连普通对话的回答
  /// 都长按不出「重新生成」。
  bool canRegenerateMessage(ChatMessage msg) {
    if (msg.role != MessageRole.assistant) return false;
    final lastIdx = _messages.lastIndexWhere((m) => m.role == MessageRole.assistant);
    if (lastIdx < 0 || _messages[lastIdx].id != msg.id) return false; // 只对最后一轮

    if (msg.isAgentMode) {
      final userId = settingsProvider.syncUserId.trim();
      final key = _dispatchStatusCheckKey(userId, msg.id);
      // 本地标记（SSE 未建立）与 Agent Offline 结构化结果都只是启动查询的正向证据，
      // 最终能否重试仍以中继对这条消息的派发记录为准。
      final hasDispatchStatusEvidence = _dispatchStatusEvidence.contains(key);
      final hasPositiveEvidence =
          msg.neverDispatched ||
          _dispatchStatusEvidence.contains(key) ||
          _isAgentOfflineResult(msg.agentExecution);
      debugPrint(
        '[Dispatch] canRegenerate messageId=${msg.id} '
        'agentExecutionNull=${msg.agentExecution == null} '
        'status=${msg.agentExecution?.status} rawOutput=${msg.agentExecution?.rawOutput} '
        'neverDispatched=${msg.neverDispatched} '
        'dispatchStatusEvidence=$hasDispatchStatusEvidence '
        'hasPositiveEvidence=$hasPositiveEvidence',
      );
      if (!hasPositiveEvidence) return false;

      if (!_dispatchStatusChecksStarted.contains(key)) {
        _startAgentDispatchStatusCheck(msg, userId);
        return false;
      }
      if (!_dispatchStatusChecksCompleted.contains(key)) return false;
      if (!msg.neverDispatched) return false;

      // 纯图片消息没有可重发的 prompt，空 prompt 会被插件拒收。
      final userMsg = _userMessageBefore(lastIdx);
      return userMsg != null && userMsg.content.trim().isNotEmpty;
    }

    if (msg.neverDispatched) {
      // 确认没派发出去 → 普通 / Agent 都安全。但得有一条能重发的用户消息：纯图片
      // 消息的正文是空的（图在附件里、不会跟着重试请求重发），空 prompt 会被插件
      // 以"缺少 prompt"拒收，所以干脆不给这个入口。
      final userMsg = _userMessageBefore(lastIdx);
      return userMsg != null && userMsg.content.trim().isNotEmpty;
    }
    if (msg.isAgentMode) return false;               // Agent 真跑过 → 不许（防重复执行）
    if (_isAgentPolishAnswer(lastIdx)) return false; // Agent 轮次的润色回答 → 同样不许
    return true;                                     // 普通模式的回答：跟以前一样
  }

  /// 把某条用户消息上的图片重新拼成 DSH 要的 `{data, mediaType}`。
  ///
  /// 为什么重试要自己拼：`sendMessage` 里的 `dshImages` 是"发完即弃"（刻意不落库，
  /// 否则云端消息会被高清原图撑爆），所以重试时手上没有那份。这里复用普通模式发图的
  /// 同一条取值路径（[ChatMessage.toAiPayloadMap]：本地有原图读原图、没有就退缩略图），
  /// 再把 data URI 拆成宿主认的裸 base64 —— **只切分、不重新编码**（宿主会逐字节校验）。
  static List<Map<String, dynamic>>? _dshImagesForRetry(ChatMessage userMsg) {
    if (userMsg.attachments == null || userMsg.attachments!.isEmpty) return null;
    final out = <Map<String, dynamic>>[];
    final parts = (userMsg.toAiPayloadMap()['attachments'] as List?) ?? const [];
    for (final raw in parts) {
      final s = raw?.toString() ?? '';
      if (!s.startsWith('data:image/')) continue;
      final comma = s.indexOf(',');
      if (comma < 0) continue;
      final mime = s.substring(5, comma).split(';').first.trim().toLowerCase();
      if (mime != 'image/png' && mime != 'image/jpeg' && mime != 'image/webp') continue;
      final data = s.substring(comma + 1);
      if (data.isEmpty) continue;
      out.add({'data': data, 'mediaType': mime});
    }
    return out.isEmpty ? null : out;
  }

  /// 重新生成指定的最新助理回复消息
  Future<bool> regenerateLatestAssistantMessage(String assistantMsgId) async {
    if (_isGenerating) {
      stopGeneration();
    }

    final idx = _messages.indexWhere((m) => m.id == assistantMsgId);
    if (idx == -1) return false;
    final targetMsg = _messages[idx];
    if (targetMsg.role != MessageRole.assistant) return false;
    // 同 resendMessage：空列表是合法状态，没有会话就没有"重新生成"。
    if (_currentSession == null) return false;

    // 🛡️ Agent 模式必须通过与长按菜单相同的裁决：只有渲染时已经向中继核对完成、
    // 并确认没有派发，才允许进入重试。直接调用也不能绕过 pending / 查询失败状态。
    if (targetMsg.isAgentMode && !canRegenerateMessage(targetMsg)) return false;
    // ⚠️ 不看新消息默认设置：默认 Agent 模式开关已移除，跟历史消息的模式无关。
    // Agent 轮次的「润色回答」气泡 isAgentMode=false，但重发会把整轮任务再跑一遍。
    if (!targetMsg.isAgentMode && _isAgentPolishAnswer(idx)) return false;

    // 重试「没派发出去」的 Agent 任务时要把上一轮的图重新带上 —— 必须在下面把这条
    // 失败消息从 _messages 里摘掉**之前**取（摘掉之后下标就变了）。
    List<Map<String, dynamic>>? retryImages;
    if (targetMsg.isAgentMode && targetMsg.neverDispatched) {
      final prevUser = _userMessageBefore(idx);
      if (prevUser != null) retryImages = _dshImagesForRetry(prevUser);
    }

    // 1. 清除该条 AI 消息。
    //
    // ⚠️ 顺序很重要（用户实测反馈：「新消息气泡出来一会了旧气泡才消失」）：
    //    `deleteMessage()` 内部要先 `await` 一次云端删除，再动 `_messages` + notify。
    //    如果直接调它、不等结果，新气泡已经冒出来了，旧气泡却还挂在列表里，
    //    要等云端往返回来才被摘掉。
    //    所以：**先同步从列表里摘掉并通知**（UI 立刻一致），云端/存储那部分丢到后台。
    _messages.removeWhere((m) => m.id == assistantMsgId);
    notifyListeners();
    unawaited(deleteMessage(assistantMsgId));

    if (_messages.isEmpty || _currentSession == null) return false;

    // 2. 检查网络
    final online = await isNetworkOnline();
    if (!online) {
      return false;
    }

    // 3. 构建新的流式助理消息
    //
    // 模式跟着**这条消息自己**走，不跟当前默认设置：重试一条普通模式的回答时，
    // 默认模式就算已经切成 agent，也不能突然把任务送去本地执行（那是新的副作用）；
    // 反过来重试一条没派发出去的 Agent 任务，也必须还是走 Agent。
    final isAgentMode = targetMsg.isAgentMode;
    // 开新一轮：清空上一轮的思考/步骤缓冲（也含被插话打断的半截）
    _resetTurnTrace();
    final assistantMsg = ChatMessage(
      id: const Uuid().v4(),
      sessionId: _currentSession!.id,
      role: MessageRole.assistant,
      content: '',
      // Agent 模式下这里**不再预填** "🤖 正在连接本地 Agent 调度管道..."：那是
      // 执行步骤、不是思考，预填会让人以为模型已经开始想了。宿主的真实思考到了
      // 才显示（💭 流），等待期间正文区照旧显示"正在思考中…"。
      reasoningContent: '',
      isStreaming: true,
      isAgentMode: isAgentMode,
    );

    _messages.add(assistantMsg);
    _isGenerating = true;
    // Agent 模式先跑本地执行阶段；普通模式直接就是生成/润色阶段
    _turnPhase = isAgentMode ? TurnPhase.executing : TurnPhase.polishing;
    notifyListeners();

    final activeEp = settingsProvider.activeEndpoint;
    final agentSettings = {
      'apiEndpoint': activeEp?.endpoint ?? '',
      'apiKey': activeEp?.apiKey ?? '',
      'modelName': activeEp?.modelName ?? '',
      'systemInstruction': settingsProvider.settings.systemPrompt,
      'contextLength': activeEp?.contextLength ?? 30000,
      'agentMode': isAgentMode,
      'agentToken': settingsProvider.settings.harnessToken,
      'agentHarnessUrl': settingsProvider.settings.harnessServiceUrl,
      'agentWorkspace': _effectiveAgentWorkspace(),
      'agentSessionId': _effectiveAgentSessionId(),
      'agentReasoningEffort': settingsProvider.settings.agentReasoningEffort,
      'agentPermission': settingsProvider.settings.agentPermission,
      'agentModel': settingsProvider.settings.agentModel,
      // 中继据此决定是否用主模型"二次润色"：关掉就直接回传电脑端的原始输出
      // 二次润色已移除：Agent 由后端直接输出最终结果。
      'sessionSummary': _currentSession?.summary,
    };

    if (!isAgentMode) {
      SyncService.instance.requestServerBackgroundGeneration(
        userId: settingsProvider.syncUserId,
        assistantMessageId: assistantMsg.id,
        messages: _messages.where((m) => !m.isStreaming).toList(),
        clientSessionId: settingsProvider.clientSessionId,
        settings: agentSettings,
      );
    }

    final startTime = DateTime.now();
    final cancelToken = CancelToken();
    _cancelToken = cancelToken;
    // 本轮编号：插话会立刻开新一轮，而旧一轮的 SSE 事件可能姗姗来迟
    // （done/error/chunk 都可能），必须让它们认领自己那一轮，否则会把新一轮的
    // 生成状态、气泡内容改坏 —— 表现为"插话后没有新消息、按钮卡在停止态"。
    final myTurn = ++_turnSeq;

    try {
      if (isAgentMode) {
        final stream = SyncService.instance.streamServerAgentChat(
          userId: settingsProvider.syncUserId,
          clientSessionId: settingsProvider.clientSessionId,
          assistantMessageId: assistantMsg.id,
          messages: _messages.where((m) => !m.isStreaming).toList(),
          settings: agentSettings,
          // 重试"没派发出去"的那一轮：把用户原来带的图重新送过去（见 retryImages 注释）
          images: retryImages,
          cancelToken: cancelToken,
        );

        if (settingsProvider.settings.autoSpeakResponse) {
          TtsService.instance.beginResponseStream(settingsProvider.settings);
        }
        _streamSub = stream.listen(
          (chunk) {
            // 过期轮次的事件直接丢弃（插话后旧流可能还会吐 done/error）
            if (myTurn != _turnSeq) return;
            if (chunk['error'] != null) {
              _flushUiNow();   // 收尾：把缓冲区里最后一段刷出来
              assistantMsg.isStreaming = false;
              // 「连都没连上中继」和「跑起来之后出错」必须分开（判据见
              // SyncService.errorCodeStreamNotEstablished）：前者任务压根没派发出去，
              // 可以安全重试；后者可能已经在电脑上跑过了，**绝不能**重发。
              final neverSent =
                  chunk['errorCode'] == SyncService.errorCodeStreamNotEstablished;
              assistantMsg.content += '\n\n*(智能体执行异常: ${chunk['error']})*';
              if (neverSent) {
                _dispatchStatusEvidence.add(_dispatchStatusCheckKey(
                  settingsProvider.syncUserId.trim(),
                  assistantMsg.id,
                ));
                assistantMsg.content +=
                    '\n\n*（只有中继确认未派发时才会提供重试；状态未知或已派发时不会重试。）*';
              }
              _storage.saveMessage(assistantMsg);
              _isGenerating = false;
              _cancelToken = null;
              notifyListeners();
              return;
            }

            // 宿主请求用户拍板：输入框上方出卡片，同时弹窗 + 发系统通知
            // （App 不在前台时只能靠通知提醒）
            if (chunk['approval'] is Map) {
              _setPendingApproval({
                ...Map<String, dynamic>.from(chunk['approval'] as Map),
                if (chunk['taskId'] != null) 'taskId': chunk['taskId'],
                'messageId': assistantMsg.id,
              });
              return;
            }

            if (chunk['agent_started'] == true) {
              final step = chunk['initialStep']?.toString() ?? '任务已派发至本地 Harness';
              _stepLog.add(step);
              _turnPhase = TurnPhase.executing;
              notifyListeners();
              return;
            }

            if (chunk['step'] != null) {
              _absorbStep(
                chunk['step'].toString(),
                detail: chunk['detail']?.toString() ?? '',
                kind: chunk['kind']?.toString() ?? '',
                tool: chunk['tool']?.toString() ?? '',
                status: chunk['status']?.toString() ?? '',
                callId: chunk['callId']?.toString() ?? '',
              );
              // 思维链只显示宿主真实的思考（💭 流）；派发/工具/完成这些执行步骤
              // 走 agentExecution，不再混进同一个字符串冒充"思考过程"。
              if (_harnessThinking.isNotEmpty) {
                assistantMsg.reasoningContent = _harnessThinking.toString();
              }
              if (_turnPhase != TurnPhase.executing) _turnPhase = TurnPhase.executing;
              notifyListeners();
              return;
            }

            // 服务端在本地执行结束、转入思考 API 润色时下发；此后插话只是掐断一段
            // 便宜的文本生成，不会丢本地已经跑完的活
            if (chunk['phase'] != null) {
              _turnPhase = chunk['phase'].toString() == 'polishing'
                  ? TurnPhase.polishing
                  : TurnPhase.executing;
              notifyListeners();
              return;
            }

            if (chunk['agent_finished'] == true) {
              // 执行阶段结束：把这一轮的步骤固化下来（宿主回传的优先，缺失时用本地
              // 实时收集的那份）。以前这里往思维链里追一句 "✅ 执行完毕"，现在
              // 步骤有了自己的位置，不再污染思考文本。
              final result = chunk['result'];
              if (result is Map) {
                final rec = AgentExecutionRecord.fromMap(result);
                assistantMsg.agentExecution = _composeExecution(
                  status: rec.status,
                  relaySteps: rec.steps,
                  rawOutput: rec.rawOutput,
                  timestamp: rec.timestamp,
                );
              } else if (_stepLog.isNotEmpty) {
                assistantMsg.agentExecution = _composeExecution(status: 'completed');
              }
              _turnPhase = TurnPhase.polishing;
              notifyListeners();
              return;
            }

            if (chunk['done'] == true) {
              _flushUiNow();   // 收尾：把缓冲区里最后一段刷出来
              assistantMsg.isStreaming = false;
              assistantMsg.elapsedSeconds = DateTime.now().difference(startTime).inSeconds;
              if (chunk['fullContent'] != null && chunk['fullContent'].toString().isNotEmpty) {
                assistantMsg.content = chunk['fullContent'].toString();
              }
              // 过程气泡的思考只用**宿主那份真实思考**。润色模型的思考属于回答气泡
              // （服务端现在把润色内容放在另一条消息上，见 answerMessageId）——
              // 以前无条件用 fullReasoning 覆盖，卡片会在收尾瞬间整段换内容。
              final doneAnswerId = chunk['answerMessageId']?.toString() ?? '';
              if (_harnessThinking.isNotEmpty) {
                assistantMsg.reasoningContent = _harnessThinking.toString();
              } else if (doneAnswerId.isEmpty) {
                // 老版本中继（没有回答气泡）才回退用润色模型的思考
                final fallbackReasoning = (chunk['fullReasoning']?.toString() ?? '').trim();
                if (fallbackReasoning.isNotEmpty) {
                  assistantMsg.reasoningContent = fallbackReasoning;
              } else if (_polishThinking.isNotEmpty) {
              // ⚠️ 有的模型/接口把**正文**放在 `reasoning` 字段里，`content` 一直是空。
              //    判据：正文为空 + 这里攒了内容 → 那其实是正文，不能当思考藏进卡片。
              //    （实测：「点击重新生成正文跑思维链里了」——正文区一直显示
              //      「正在思考中...」，而「已深度思考」卡片展开后里面是正文。）
              if (assistantMsg.content.trim().isEmpty) {
                assistantMsg.content = _polishThinking.toString();
                assistantMsg.reasoningContent = '';
              } else {
                assistantMsg.reasoningContent = _polishThinking.toString();
              }
                }
              }
              if (chunk['agentExecution'] is Map) {
                final rec = AgentExecutionRecord.fromMap(chunk['agentExecution'] as Map<dynamic, dynamic>);
                assistantMsg.agentExecution = _composeExecution(
                  status: rec.status,
                  relaySteps: rec.steps,
                  rawOutput: rec.rawOutput,
                  timestamp: rec.timestamp,
                );
              } else if (_stepLog.isNotEmpty) {
                assistantMsg.agentExecution = _composeExecution(status: 'completed');
              }
              // 中继明确回报「本地桥接不在线」：它在派发任务**之前**就 return 了
              // （server.ts 的 !isAgentOnline 分支），所以这一轮绝对没有执行过 ——
              // Agent Offline 是启动派发状态查询的正向证据；最终仍要等中继确认未派发。

              // 回答气泡收尾：即使整轮一个 chunk 都没收到（断线/切换设备），
              // 服务端给的 answerContent 也能把内容补齐
              if (doneAnswerId.isNotEmpty) {
                _finalizeAnswerMessage(
                  answerId: doneAnswerId,
                  answerContent: chunk['answerContent']?.toString() ?? '',
                  sessionId: assistantMsg.sessionId,
                  elapsedSeconds: assistantMsg.elapsedSeconds,
                  startTime: startTime,
                );
              }
              _storage.saveMessage(assistantMsg);
              SyncService.instance.pushMessages(
                userId: settingsProvider.syncUserId,
                messages: [assistantMsg],
                clientSessionId: settingsProvider.clientSessionId,
              );
              _isGenerating = false;
              _cancelToken = null;
              notifyListeners();

              final spokenText = doneAnswerId.isNotEmpty
                  ? (chunk['answerContent']?.toString() ?? '').trim()
                  : assistantMsg.content.trim();
              if (settingsProvider.settings.autoSpeakResponse) {
                if (doneAnswerId.isNotEmpty &&
                    TtsService.instance.streamHasInput) {
                  // 回答气泡的增量已边到边读；这里只冲最后半句。
                  TtsService.instance.finishResponseStream();
                } else if (spokenText.isNotEmpty) {
                  TtsService.instance.speak(
                    spokenText,
                    settingsProvider.settings,
                  );
                } else {
                  TtsService.instance.stop();
                }
              }
              return;
            }

            final contentDelta = chunk['content'] as String? ?? '';
            final reasoningDelta = chunk['reasoning'] as String? ?? '';
            final answerId = chunk['answerMessageId']?.toString() ?? '';

            if (answerId.isNotEmpty) {
              // 润色阶段：这段内容属于**回答气泡**（第二条消息），不写进过程气泡
              _absorbAnswerDelta(answerId, contentDelta, reasoningDelta);
              return;
            }
            if (contentDelta.isNotEmpty) {
              // 宿主自己说的话 → 过程气泡的**正文**（按用户给的结构图，它显示在
              // 思维链容器下方；不再同时塞进时间线，否则同一段话会出现两次）
              assistantMsg.content += contentDelta;
            }
            if (reasoningDelta.isNotEmpty) {
              // 兜底（老版本中继）：没有 answerMessageId 的 reasoning 只可能是润色模型
              // 的思考，先暂存不显示，避免混进宿主的思维链
              _polishThinking.write(reasoningDelta);
            }
            notifyListeners();
          },
          onError: (err) {
            if (err is DioException && CancelToken.isCancel(err)) {
              return;
            }
            assistantMsg.isStreaming = false;
            // 流断了 ≠ 没答案：服务端那一轮通常还在跑完、并把完整结果落库。
            // 这里只留一句轻提示（不再吓唬用户"桥接离线"），然后**反复**对账 ——
            // 以前只拉一次：电脑端那一轮往往还在跑（实测 DSH 还在思考时必然落空），
            // 而对账本身还可能被并发的同步挡掉（pullAndMergeMessages 的 _isSyncing
            // 闸门会直接 return 0），于是占位文案就永久挂在那儿、再也取不回来。
            if (assistantMsg.content.trim().isEmpty) {
              assistantMsg.content = ChatMessage.interruptedPlaceholder;
            }
            _storage.saveMessage(assistantMsg);
            _isGenerating = false;
            _cancelToken = null;
            notifyListeners();
            unawaited(_retrieveInterruptedResult(assistantMsg.id));
          },
          onDone: () {
            if (assistantMsg.isStreaming) {
              assistantMsg.isStreaming = false;
              assistantMsg.elapsedSeconds = DateTime.now().difference(startTime).inSeconds;
              _storage.saveMessage(assistantMsg);
              _isGenerating = false;
              _cancelToken = null;
              notifyListeners();
            }
          },
        );
      } else {
        final stream = _apiService.streamChatCompletion(
          history: _messages.where((m) => !m.isStreaming).toList(),
          settings: settingsProvider.settings,
          sessionSummary: _currentSession?.summary,
          cancelToken: cancelToken,
        );

        if (settingsProvider.settings.autoSpeakResponse) {
          TtsService.instance.beginResponseStream(settingsProvider.settings);
        }
        _streamSub = stream.listen(
          (chunk) {
            if (chunk['done'] == true) {
              _flushUiNow();   // 收尾：把缓冲区里最后一段刷出来
              assistantMsg.isStreaming = false;
              assistantMsg.elapsedSeconds = DateTime.now().difference(startTime).inSeconds;
              _storage.saveMessage(assistantMsg);
              SyncService.instance.pushMessages(
                userId: settingsProvider.syncUserId,
                messages: [assistantMsg],
                clientSessionId: settingsProvider.clientSessionId,
              );
              _isGenerating = false;
              _cancelToken = null;
              notifyListeners();

              if (settingsProvider.settings.autoSpeakResponse) {
                if (TtsService.instance.streamHasInput) {
                  TtsService.instance.finishResponseStream();
                } else if (assistantMsg.content.trim().isNotEmpty) {
                  TtsService.instance.speak(
                    assistantMsg.content.trim(),
                    settingsProvider.settings,
                  );
                } else {
                  TtsService.instance.stop();
                }
              }

              _checkAndTriggerBackgroundSummary();
              return;
            }

            final contentDelta = chunk['content'] as String? ?? '';
            final reasoningDelta = chunk['reasoning'] as String? ?? '';

            if (reasoningDelta.isNotEmpty) {
              assistantMsg.reasoningContent = (assistantMsg.reasoningContent ?? '') + reasoningDelta;
            }
            if (contentDelta.isNotEmpty) {
              assistantMsg.content += contentDelta;
              if (settingsProvider.settings.autoSpeakResponse) {
                TtsService.instance.feedResponseDelta(contentDelta);
              }
            }
            notifyListeners();
          },
          onError: (err) {
            if (err is DioException && CancelToken.isCancel(err)) {
              return;
            }
            assistantMsg.isStreaming = false;
            assistantMsg.content += '\n\n*(请求异常，请检查 API Key 或网络设置)*';
            _storage.saveMessage(assistantMsg);
            _isGenerating = false;
            _cancelToken = null;
            notifyListeners();
          },
          onDone: () {
            if (assistantMsg.isStreaming) {
              assistantMsg.isStreaming = false;
              assistantMsg.elapsedSeconds = DateTime.now().difference(startTime).inSeconds;
              _storage.saveMessage(assistantMsg);
              SyncService.instance.pushMessages(
                userId: settingsProvider.syncUserId,
                messages: [assistantMsg],
                clientSessionId: settingsProvider.clientSessionId,
              );
            }
            _isGenerating = false;
            _cancelToken = null;
            notifyListeners();
          },
        );
      }
    } catch (e) {
      if (e is DioException && CancelToken.isCancel(e)) {
        return false;
      }
      assistantMsg.isStreaming = false;
      assistantMsg.content += '\n\n*(重新生成异常: $e)*';
      await _storage.saveMessage(assistantMsg);
      _isGenerating = false;
      _cancelToken = null;
      notifyListeners();
      return false;
    }
    return true;
  }

  /// 异步后台检测是否触发上下文滑动截断与自动摘要生成（稳固 KV 缓存前缀）
  Future<void> _checkAndTriggerBackgroundSummary() async {
    final session = _currentSession;
    if (session == null || _messages.isEmpty) return;

    final activeEp = settingsProvider.activeEndpoint;
    final maxContext = activeEp?.contextLength ?? 30000;

    // 计算当前所有消息的大致字符长度
    int totalLen = settingsProvider.settings.systemPrompt.length;
    for (final m in _messages) {
      totalLen += m.content.length + 10;
    }

    // 当会话历史总长度超过上下文容量的 80% 或已产生滑动溢出时，触发增量摘要
    if (totalLen > (maxContext * 0.8) && _messages.length > 8) {
      // 提取前半部分消息进行增量浓缩（保留最近 6 条完整上下文）
      final cutoffIndex = _messages.length - 6;
      if (cutoffIndex > session.lastSummarizedIndex) {
        final messagesToSummarize = _messages.sublist(session.lastSummarizedIndex, cutoffIndex);
        if (messagesToSummarize.isNotEmpty) {
          final newSummary = await _apiService.generateConversationSummary(
            oldMessages: messagesToSummarize,
            settings: settingsProvider.settings,
            previousSummary: session.summary,
          );

          if (newSummary != null && newSummary.isNotEmpty) {
            session.summary = newSummary;
            session.lastSummarizedIndex = cutoffIndex;
            session.updatedAt = DateTime.now();
            await _storage.saveSession(session);
            unawaited(SyncService.instance.pushSessions(
              userId: settingsProvider.syncUserId,
              sessions: [session],
              clientSessionId: settingsProvider.clientSessionId,
            ));
          }
        }
      }
    }
  }

  Future<String?> _cancelDshMirrorTurn() async {
    final curId = _currentSession?.id;
    if (!_isDshMirrorSession(curId)) return '当前会话不是 DSH 镜像会话';
    if (!AgentBackends.supports(curId, (c) => c.cancel)) {
      return '当前后端不支持终止当前轮次';
    }
    final token = settingsProvider.settings.harnessToken.trim();
    if (token.isEmpty) return '还没有配置电脑端桥接 Token';
    final res = await SyncService.instance.cancelDshTurn(
      userId: settingsProvider.syncUserId,
      token: token,
      sessionId: AgentBackends.rawSessionId(curId!),
      clientSessionId: settingsProvider.clientSessionId,
      backend: AgentBackends.backendOf(curId) ?? AgentBackends.dsh,
    );
    if (res['state'] is Map && (res['state'] as Map).isNotEmpty) {
      _applyDshQueueState(Map<String, dynamic>.from(res['state'] as Map));
    }
    if (res['ok'] != true) {
      final err = (res['error'] ?? '终止失败').toString();
      debugPrint('[ChatProvider] DSH 终止失败: $err');
      return err;
    }
    unawaited(refreshDshMirrorQueueState());
    return null;
  }

  /// 只清理本地流式运行状态：取消订阅、停止朗读、复位生成标记。
  /// DSH 镜像会话不能复用 `stopGeneration()`，因为它会再打旧的 `/api/chat/cancel`。
  void _cancelLocalGenerationRuntime() {
    _cancelToken?.cancel('Generation stopped by user');
    _cancelToken = null;
    _streamSub?.cancel();
    _streamSub = null;
    _isGenerating = false;
    unawaited(TtsService.instance.stop());
  }

  /// 终止电脑端 DSH 当前轮次（App 没有本地 SSE，不能走 stopGeneration）。
  /// 返回错误文案；null 表示已成功发出 session/cancel。
  Future<String?> stopCurrentTurn() async {
    if (_isDshMirrorSession(_currentSession?.id)) {
      final wasGenerating = _isGenerating;
      // 先清本地流式状态，避免 DSH cancel 等待或超时时界面一直停在生成中。
      if (wasGenerating) _cancelLocalGenerationRuntime();
      final cancelError = await _cancelDshMirrorTurn();
      if (wasGenerating) {
        final streaming = _messages.where((m) => m.isStreaming).toList();
        for (final message in streaming) {
          message.isStreaming = false;
          if (message.agentExecution == null && _stepLog.isNotEmpty) {
            message.agentExecution = _composeExecution(status: 'cancelled');
          }
          await _storage.saveMessage(message);
        }
        notifyListeners();
      }
      return cancelError;
    }
    stopGeneration();
    return null;
  }

  void stopGeneration() {
    // 通知服务端真正中止这一轮（含正在电脑上跑的宿主任务）。
    // 以前只断开本地 SSE：服务端那次生成照跑，本地宿主也继续执行，
    // 结果过一会儿又同步回来 —— 表现为"点了停止，答案还诈尸"。
    final streamingId = (_messages.isNotEmpty && _messages.last.isStreaming) ? _messages.last.id : '';
    if (streamingId.isNotEmpty || (_currentSession?.id.isNotEmpty ?? false)) {
      unawaited(SyncService.instance.cancelServerGeneration(
        userId: settingsProvider.syncUserId,
        assistantMessageId: streamingId,
        sessionId: _currentSession?.id ?? '',
        // ⚠️ 同上：缺 session id 会被服务端 403，停止不生效。
        clientSessionId: settingsProvider.clientSessionId,
      ));
    }
    _cancelToken?.cancel('Generation stopped by user');
    _cancelToken = null;
    _streamSub?.cancel();
    _streamSub = null;
    _isGenerating = false;
    // 停止生成时连同朗读队列一起停掉；否则点停止后还会把残留句子念完。
    unawaited(TtsService.instance.stop());
    if (_messages.isNotEmpty && _messages.last.isStreaming) {
      _messages.last.isStreaming = false;
      // 手动停止也要把这一轮已经跑过的执行步骤固化下来：否则卡片里只剩思考、
      // 看不到"到底做到哪一步了"（实时步骤只在 isStreaming 时展示）。
      if (_messages.last.agentExecution == null && _stepLog.isNotEmpty) {
        _messages.last.agentExecution = _composeExecution(status: 'cancelled');
      }
      // 若刚生成气泡尚未吐出任何字且无推理内容，清理空占位
      if (_messages.last.content.isEmpty && (_messages.last.reasoningContent?.isEmpty ?? true)) {
        final emptyId = _messages.last.id;
        _messages.removeLast();
        _storage.deleteMessage(emptyId);
      } else {
        _storage.saveMessage(_messages.last);
        SyncService.instance.pushMessages(
          userId: settingsProvider.syncUserId,
          messages: [_messages.last],
          // 服务端已对写入类接口做身份校验（认 clientSessionId，不认请求里报的
          // userId），这里漏传会被 403 拦下、这轮消息就上不了云。
          clientSessionId: settingsProvider.clientSessionId,
        );
      }
    }
    notifyListeners();
  }
}
