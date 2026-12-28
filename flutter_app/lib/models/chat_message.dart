import 'dart:convert';
import 'dart:io';
import 'package:flutter/foundation.dart';
import '../utils/image_picker_helper.dart';

/// #69 文件互传专用会话 id。
///
/// 消息复用普通消息同步链路（`/api/sync-messages` ↔ `/api/messages`），但这条会话
/// **不是普通会话**：不进聊天消息列表、不发给 agent、不经过模型；侧边栏 / 会话管理 /
/// 会话同步 / 清空消息等入口都必须过滤或保护它。
const String kFileTransferSessionId = 'file_transfer';

bool isFileTransferSessionId(String? id) =>
    (id ?? '').trim() == kFileTransferSessionId;

enum MessageRole { user, assistant, system }

class AgentExecutionRecord {
  final String status;
  final List<String> steps;

  /// 与 [steps] 一一对应的**完整工具参数**（没有详情的位置是空串）。
  ///
  /// 界面上「执行步骤」只显示一行摘要（例如
  /// `🔧 [执行工具] ask_user_question · 2 个问题：选择题 / 二选一`），点一下才展开
  /// 这里的完整内容 —— 以前是把参数 JSON 截断后直接糊在步骤列表里，一个
  /// ask_user_question 就能刷好几行 JSON（用户实测反馈要求精简）。
  final List<String> stepDetails;

  final String? rawOutput;
  final String? timestamp;

  /// **有序**的过程时间线：思考 / 行动 / 提示 / 宿主原话，按发生顺序排列。
  ///
  /// 每一项形如：
  /// `{'kind': 'thinking'|'action'|'note'|'text', 'text': 展示文本, 'tool': 工具名, 'detail': 完整参数}`
  ///
  /// 为什么要有它：DSH 网页端是"思考一行 / 行动一行"交错着往下排，而 App 以前是把
  /// 思考拼成一大段、步骤另列一块，顺序信息丢了。用户要求照 DSH 的样子展示。
  /// 旧消息没有这个字段时，[steps] 仍能兜底渲染。
  final List<Map<String, dynamic>> timeline;

  AgentExecutionRecord({
    required this.status,
    required this.steps,
    this.stepDetails = const [],
    this.timeline = const [],
    this.rawOutput,
    this.timestamp,
  });

  Map<String, dynamic> toMap() => {
    'status': status,
    'steps': steps,
    'stepDetails': stepDetails,
    'timeline': timeline,
    'rawOutput': rawOutput,
    'timestamp': timestamp,
  };

  factory AgentExecutionRecord.fromMap(Map<dynamic, dynamic> map) {
    return AgentExecutionRecord(
      status: map['status']?.toString() ?? 'completed',
      steps: (map['steps'] as List<dynamic>?)?.map((e) => e.toString()).toList() ?? [],
      stepDetails: (map['stepDetails'] as List<dynamic>?)?.map((e) => e.toString()).toList() ?? const [],
      timeline: (map['timeline'] as List<dynamic>?)
              ?.whereType<Map>()
              .map((e) => Map<String, dynamic>.from(e))
              .toList() ??
          const [],
      rawOutput: map['rawOutput']?.toString(),
      timestamp: map['timestamp']?.toString(),
    );
  }
}

class ChatMessage {
  final String id;
  final String sessionId;
  final MessageRole role;
  String content;

  /// 断流后的占位文案。
  ///
  /// 这两句是**状态**不是**内容**：既不能当成回答推给云端（会把服务端其实
  /// 已经跑完的完整回答覆盖成这一句），也不能挡住云端更完整版本的回填。
  /// 所以落库与合并两侧都要能认出它（见 StorageService/SyncService 的调用点）。
  static const String interruptedPlaceholder = '（连接中断，正在向电脑端取回结果…）';

  /// 取回超时后的如实说明（不再无限期挂着"正在取回…"）。
  static const String interruptedTimeoutNote =
      '（连接中断：电脑端那一轮可能还在跑，结果到了会自动补上；也可以长按这条消息选「重新生成」）';

  /// Agent 模式专用的超时说明。
  ///
  /// 为什么不能照抄上面那句：Agent 模式**刻意不给「重新生成」**（任务真执行过了，
  /// 重发会造成第二次执行）。原来那句话让用户按提示去长按，而菜单里根本没有这一项 ——
  /// 等于告诉用户去做一件做不到的事。这里如实说明"不会自动重发"。
  static const String interruptedTimeoutNoteAgent =
      '（连接中断：电脑端那一轮可能还在跑，结果到了会自动补上。这一轮不会自动重发 —— 重复发送可能让 Agent 再执行一次。）';

  static bool isRetrievalPlaceholder(String? text) {
    final t = text?.trim() ?? '';
    return t == interruptedPlaceholder ||
        t == interruptedTimeoutNote ||
        t == interruptedTimeoutNoteAgent;
  }
  String? reasoningContent; // 思考链过程
  DateTime createdAt;
  bool isStreaming;
  int? elapsedSeconds;
  List<String>? attachments;
  String status; // 'completed' | 'error' | 'sending'
  bool isAgentMode;

  /// #69 文件互传的文件消息元数据（普通消息为 null）。
  ///
  /// 形状：`{transferId, fileName, size, mime, sha256, expiresAt, sourceDevice}`；
  /// 原样随消息落库并同步到另一端（`/api/sync-messages` 原样保存任意字段）。
  Map<String, dynamic>? fileTransfer;

  /// 中继已核对并确认这条消息没有派发到 Agent 时为 true。
  ///
  /// 本地的「SSE 未建立」或「Agent Offline」只用于触发中继查询，不能单独开放重试；
  /// 渲染失败消息时查询 `/api/agent/dispatch-status/...`，只有成功返回
  /// `{dispatched: false}` 才保留 true。查询失败、已派发或响应无法解析都必须是 false。
  ///
  /// `SyncService.pushMessages` 会移除此字段，不上传云端：否则两台设备都可能显示重试，
  /// 各点一次就会让有副作用的 Agent 任务执行两遍。
  bool neverDispatched;

  AgentExecutionRecord? agentExecution;

  /// DSH 镜像会话的助手过程消息覆盖的事件序号：历史/实时合并时用它清掉
  /// 升级前按单个 assistant/message 落下的旧文本气泡（`dsh:<sid>:<seq>`），
  /// 避免同一步既留在旧气泡里、又出现在新的过程气泡里。
  final List<int> dshEventSeqs;

  ChatMessage({
    required this.id,
    required this.sessionId,
    required this.role,
    required this.content,
    this.reasoningContent,
    DateTime? createdAt,
    this.isStreaming = false,
    this.elapsedSeconds,
    this.attachments,
    this.status = 'completed',
    this.isAgentMode = false,
    this.fileTransfer,
    this.neverDispatched = false,
    this.agentExecution,
    this.dshEventSeqs = const [],
  }) : createdAt = createdAt ?? DateTime.now();

  /// 本地持久化与云端极速同步数据结构（图片仅同步轻量缩略图与元数据，极速不占云端存储）
  Map<String, dynamic> toMap() {
    return {
      'id': id,
      'sessionId': sessionId,
      'role': role.name,
      'sender': role == MessageRole.user ? 'user' : 'ai',
      'content': content,
      'text': content,
      'reasoningContent': reasoningContent,
      'thought': reasoningContent,
      // 一律序列化成**带 Z 的 UTC**。
      //
      // 本地 DateTime 的 toIso8601String() 产出 `2026-10-25T15:30:46.097809` —— 没有
      // 时区标记，等于把时区信息丢掉了。它在生成它的那台设备上解读正确，换到另一台
      // 时区不同的设备（或用户改了系统时区）就会被当成本地时间，直接差几小时。
      // 内存里仍保留本地时间（显示直接用它），只在存盘 / 上云这一刻转 UTC。
      'createdAt': createdAt.toUtc().toIso8601String(),
      'timestamp': createdAt.toUtc().toIso8601String(),
      'elapsedSeconds': elapsedSeconds,
      'attachments': attachments,
      'status': status,
      'isAgentMode': isAgentMode,
      if (fileTransfer != null) 'fileTransfer': fileTransfer,
      // 只在 true 时本地落库；SyncService.pushMessages 会移除此键，不上传云端。
      if (neverDispatched) 'neverDispatched': true,
      'agentExecution': agentExecution?.toMap(),
      if (dshEventSeqs.isNotEmpty) 'dshEventSeqs': dshEventSeqs,
    };
  }

  /// 转换给大模型 API 视觉推理使用的 Payload：
  /// 若附件中带有本地原图路径且文件存在，自动读取本地最高 8K 超清原图传给大模型；
  /// 若本地文件不存在，则自动降级使用缩略图 Base64 传给大模型。
  Map<String, dynamic> toAiPayloadMap() {
    List<String>? aiAttachments;
    if (attachments != null && attachments!.isNotEmpty) {
      aiAttachments = attachments!.map((att) {
        if (att.startsWith('data:audio/') || att.startsWith('data:application/octet-stream')) {
          return att;
        }
        final localPath = ImagePickerHelper.extractResolvedLocalPathFromAttachment(att);
        if (localPath != null && localPath.isNotEmpty && !kIsWeb) {
          try {
            final f = File(localPath);
            if (f.existsSync()) {
              final bytes = f.readAsBytesSync();
              final ext = localPath.split('.').last.toLowerCase();
              final mime = (ext == 'jpg' || ext == 'jpeg') ? 'image/jpeg' : 'image/png';
              return 'data:$mime;base64,${base64Encode(bytes)}';
            }
          } catch (e) {
            debugPrint('读取超清原图传给大模型异常: $e');
          }
        }
        // 降级使用缩略图
        if (att.contains('#localPath=')) {
          return att.split('#localPath=').first;
        }
        return att;
      }).toList();
    }

    String payloadContent = content;
    if (payloadContent.trim().isEmpty && (attachments != null && attachments!.any((att) => att.startsWith('data:audio/')))) {
      final audio = attachments!.firstWhere((att) => att.startsWith('data:audio/'));
      final durationMatch = RegExp(r'duration=(\d+)').firstMatch(audio);
      final durationSec = durationMatch?.group(1);
      final durText = durationSec != null ? '（时长约 $durationSec 秒）' : '';
      payloadContent = '[用户发送了一条语音消息$durText。提示：当前客户端未配置 ASR 语音识别转写服务，大模型接收到的是音频条。请直接回复已收到用户的语音消息，并提醒用户在 App「设置 ➔ 语音识别与合成」中配置 ASR 识别服务即可直接与 AI 进行语音文本交互。]';
    }

    return {
      'id': id,
      'sessionId': sessionId,
      'role': role.name,
      'sender': role == MessageRole.user ? 'user' : 'ai',
      'content': payloadContent,
      'text': payloadContent,
      'reasoningContent': reasoningContent,
      'thought': reasoningContent,
      // 一律序列化成**带 Z 的 UTC**。
      //
      // 本地 DateTime 的 toIso8601String() 产出 `2026-10-25T15:30:46.097809` —— 没有
      // 时区标记，等于把时区信息丢掉了。它在生成它的那台设备上解读正确，换到另一台
      // 时区不同的设备（或用户改了系统时区）就会被当成本地时间，直接差几小时。
      // 内存里仍保留本地时间（显示直接用它），只在存盘 / 上云这一刻转 UTC。
      'createdAt': createdAt.toUtc().toIso8601String(),
      'timestamp': createdAt.toUtc().toIso8601String(),
      'elapsedSeconds': elapsedSeconds,
      'attachments': aiAttachments,
      'status': status,
      'isAgentMode': isAgentMode,
      'agentExecution': agentExecution?.toMap(),
      if (dshEventSeqs.isNotEmpty) 'dshEventSeqs': dshEventSeqs,
    };
  }

  factory ChatMessage.fromMap(Map<dynamic, dynamic> map) {
    String roleStr = (map['role'] ?? map['sender'] ?? 'user').toString().toLowerCase();
    if (roleStr == 'ai') roleStr = 'assistant';
    MessageRole role = MessageRole.user;
    for (var r in MessageRole.values) {
      if (r.name == roleStr) {
        role = r;
        break;
      }
    }
    final content = (map['content'] ?? map['text'] ?? '').toString();
    final reasoning = (map['reasoningContent'] ?? map['thought'])?.toString();
    final timeStr = (map['createdAt'] ?? map['timestamp'])?.toString();
    DateTime createdAt = DateTime.now();
    if (timeStr != null) {
      final parsed = DateTime.tryParse(timeStr);
      // 时间基准必须统一：**服务端**写 assistant 消息用的是 UTC（`...Z`，见 server.ts
      // 的 new Date().toISOString()），而 App 本地写的用户消息是本地时间（无时区）。
      // 直接 tryParse 会把 UTC 串当成"本地墙上时间"用，于是凌晨 3 点的 Agent 回复
      // 显示成"昨天 19:00"（差 8 小时还跨天，用户实测抓到过）。这里统一转本地。
      createdAt = parsed == null ? DateTime.now() : (parsed.isUtc ? parsed.toLocal() : parsed);
    }
    final sessId = (map['sessionId'] ?? 'default_session').toString();
    final rawFileTransfer = map['fileTransfer'];
    final Map<String, dynamic>? fileTransfer = rawFileTransfer is Map
        ? Map<String, dynamic>.from(rawFileTransfer)
        : null;

    AgentExecutionRecord? agentExec;
    if (map['agentExecution'] is Map) {
      agentExec = AgentExecutionRecord.fromMap(map['agentExecution'] as Map<dynamic, dynamic>);
    }

    return ChatMessage(
      id: map['id']?.toString() ?? '',
      sessionId: sessId,
      role: role,
      content: content,
      reasoningContent: reasoning,
      createdAt: createdAt,
      elapsedSeconds: map['elapsedSeconds'] as int?,
      attachments: (map['attachments'] as List<dynamic>?)?.map((e) => e.toString()).toList(),
      status: map['status']?.toString() ?? 'completed',
      isAgentMode: map['isAgentMode'] == true,
      fileTransfer: fileTransfer,
      neverDispatched: map['neverDispatched'] == true,
      agentExecution: agentExec,
      dshEventSeqs: (map['dshEventSeqs'] as List<dynamic>?)
              ?.whereType<num>()
              .map((e) => e.toInt())
              .toList() ??
          const [],
    );
  }

  String toJson() => json.encode(toMap());
  factory ChatMessage.fromJson(String source) => ChatMessage.fromMap(json.decode(source));
}
