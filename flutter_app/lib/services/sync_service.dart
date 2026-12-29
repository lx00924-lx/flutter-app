import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:dio/dio.dart';
import 'package:path_provider/path_provider.dart';
import 'package:web_socket_channel/web_socket_channel.dart';
import 'package:web_socket_channel/io.dart';
import '../models/app_settings.dart';
import '../models/agent_backend.dart';
import '../config/app_config.dart';
import '../models/chat_message.dart';
import '../models/chat_session.dart';
import '../utils/http_client_helper.dart';
import '../utils/image_picker_helper.dart';
import 'e2e_service.dart';
import 'storage_service.dart';
import 'sync_debug.dart';

/// 桥接控制指令的下发结果。
///
/// [busy] 与 [failed] 必须区分开：前者是「另一台设备正在切换状态，服务端按
/// 账号级互斥拒绝了这次点击」（属于正常保护，提示"稍候"即可），后者才是真的
/// 发不出去（没网、电脑端没登录等）。
enum BridgeCommandResult { ok, busy, failed }

// 2026-12-20：设置编辑锁（`SettingsLockResult` 与 acquire/release/isLockedByOther
// 三个方法）已删除，服务端 `/api/settings-lock/*` 同步移除。
// 设置推送是字段级增量 + 本地未推送改动保护（SettingsProvider），不再需要设备互斥。

/// 账号级「桥接状态切换中」标记（服务端下发，手机与电脑共用同一份真相）。
///
/// 任一端发起启停/重置后，服务端登记一条标记并通过会话轮询下发给**所有**设备；
/// 两端据此统一置灰按钮，直到 agentOnline 达到期望终态或超时。
class BridgeTransition {
  final String command;
  final bool target;
  final String by;
  final int since;

  const BridgeTransition({
    required this.command,
    required this.target,
    required this.by,
    required this.since,
  });

  static BridgeTransition? fromJson(dynamic raw) {
    if (raw is! Map) return null;
    final command = raw['command']?.toString().trim() ?? '';
    if (command.isEmpty) return null;
    return BridgeTransition(
      command: command,
      target: raw['target'] == true,
      by: raw['by']?.toString() ?? 'unknown',
      since: int.tryParse(raw['since']?.toString() ?? '') ?? 0,
    );
  }

  /// 发起端是不是本机（'mobile' / 'desktop'）。
  bool initiatedBy(String deviceType) => by == deviceType;
}

/// 后台静默实时同步服务：实现 Flutter 客户端与服务端的自动增量同步及多端互斥下线监控
class SyncService {
  static final SyncService instance = SyncService._();

  /// 「生成中」的占位消息最多把游标挡多久。
  ///
  /// 正常情况下不该走到这个分支：任务结束后服务端会把那条占位写成最终版本
  /// （状态不再是 generating），游标立刻就能推进。只有进程崩了、任务永远没结束、
  /// 或者那条占位被彻底遗弃时，才需要靠超时把它放行 —— 否则游标会被一条
  /// 卡死的占位永久挡住，后面的消息全都拉不下来。
  ///
  /// 5 分钟的依据：服务端等待本地宿主的硬上限是 300 秒（AGENT_TASK_TIMEOUT_MS），
  /// 比它还久就说明这条占位不会再有下文了。
  static const Duration _generatingStallTimeout = Duration(minutes: 5);

  /// `/api/chat/stream` 那次 POST **根本没建立**时回给上层的错误码。
  ///
  /// 它代表"SSE 连接从未建立"，不是"流跑到一半断了" —— 这个区别是**安全线**：
  /// 中继在 `/api/chat/stream` 里是**先 `res.flushHeaders()`、再去派发任务**的，
  /// 所以连响应头都没拿到 = 请求没走完它的处理入口 = 没走到派发那一步，
  /// 这一轮可以安全重发（不会造成第二次执行）。
  /// 而流一旦建立，之后任何中断都**不能**这么判断：中继那一轮通常还在跑完并落库
  /// （见 ChatProvider 的 onError 注释），重发就是让 Agent 再执行一遍。
  ///
  /// 判据是**传输层事实**，不是错误文案 —— 上层据此给消息打 neverDispatched。
  static const String errorCodeStreamNotEstablished = 'stream_not_established';

  SyncService._() {
    HttpClientHelper.configureProxy(_dio);
  }

  final Dio _dio = Dio(
    BaseOptions(
      // 建连接的时间。10 秒太短：手机在弱网/切网时会报
      // 「无法连接到调度服务器: connection timeout … 0:00:10」，
      // 而此时服务端其实是好的（消息照样能送达）。放宽到 30 秒。
      connectTimeout: const Duration(seconds: 30),
      // 15 秒太短：Agent 任务要等本地宿主跑完（服务端上限 300 秒），
      // 请求发出后十几秒没有任何事件就会被 Dio 判成 receive timeout，
      // 手机上表现为"发消息必失败：The request took longer than 0:00:15"。
      //
      // 2026-10-23 从 2 分钟提到 5 分钟：首次**全量**拉消息实测 139 秒
      // （4MB / 208 条，走 Clash 时 Dio 在同一轮里重试了 3 次；同一份数据
      // 公网单次只要 18 秒）。2 分钟离它太近，超时一次就白拉一整轮。
      // SSE 长连接另有更长的超时（见 streamServerAgentChat），不受这里影响。
      receiveTimeout: const Duration(minutes: 5),
      // 发请求的时间。Agent 消息可能带图片（base64 后几百 KB），
      // 15 秒在慢速上行时会不够。
      //
      // ⚠️ receiveTimeout 见下方单独说明（2026-10-23 从 2 分钟提到 5 分钟）：
      // 首次全量拉 4MB 实测要 139 秒（走 Clash 时 Dio 会重试，公网单次只要 18 秒），
      // 2 分钟的接收超时离它太近，一旦超时就白拉一整轮。
      sendTimeout: const Duration(seconds: 60),
    ),
  );

  bool _isSyncing = false;
  Timer? _sessionWatcherTimer;
  void Function(String reason, bool canTakeover)? onForceLogout;
  /// 服务端换发 Agent Token 时回调（用于刷新本地设置与界面显示）
  void Function(String token)? onAgentTokenSynced;
  /// 收到手机端下发的桥接控制指令时回调（电脑端据此启停本机脚本）
  void Function(String command)? onBridgeCommand;
  /// Agent 在线状态变化回调（服务端每次轮询下发，用于自动刷新界面）
  void Function(bool online)? onAgentOnlineChanged;
  /// 账号级「桥接状态切换中」标记变化回调（null 表示已切换完成）
  void Function(BridgeTransition? transition)? onBridgeTransition;
  /// 另一端改过设置时回调（本端应重新拉一次云端设置）
  void Function()? onSettingsChanged;

  /// 已应用过的设置版本号，避免重复拉取
  int _appliedSettingsRevision = 0;

  // ==================== App 推送通道（原生 WebSocket） ====================
  //
  // 服务端一直在广播 17 种事件（设置变更、上下线、审批、任务进度、消息……），
  // 但客户端从来没有 socket.io 客户端，等于没人听：只能靠 4 秒会话轮询 + 12 秒
  // 消息拉取去"猜"。这条通道把这些事件真正送到端上，轮询降级为兜底。
  WebSocketChannel? _pushChannel;
  StreamSubscription? _pushSub;
  Timer? _pushReconnectTimer;
  Timer? _pushPingTimer;
  bool _pushConnected = false;
  int _pushRetries = 0;
  String _pushUserId = '';
  String _pushClientSessionId = '';
  String _pushDeviceType = 'mobile';
  bool _pushClosedByUs = false;
  /// 上一次**收到任何帧**的时刻（含服务端每 20 秒一次的 ping）。
  ///
  /// 用来识别"半死连接"：中继重启、隧道中断、手机切网时，客户端 socket 常常
  /// 长时间不报错（TCP 半开），`onDone` / `onError` 都不触发 —— 于是
  /// `_pushConnected` 永远是 true，看着像连着，实际一个事件都收不到。
  /// 而选择框、审批这类事件**只走推送通道**，表现就成了"手机上永远不弹框、
  /// 电脑上等一会才冒出来"（后者是别的路径兜到的）。实测 2026-10-22 凌晨。
  DateTime? _pushLastFrameAt;

  /// 推送通道是否已连通（界面与轮询频率据此自适应）
  bool get pushConnected => _pushConnected;

  /// 收到推送事件时的回调（event 名 + data），由 SettingsProvider 注册后再分发
  void Function(String event, Map<String, dynamic> data)? onPushEvent;

  /// 建立推送长连接（登录后调用；断开会自动重连）
  void startPushChannel({
    required String userId,
    required String clientSessionId,
    required String deviceType,
  }) {
    final cleanUserId = userId.trim();
    if (cleanUserId.isEmpty || cleanUserId == 'guest' || clientSessionId.trim().isEmpty) return;
    stopPushChannel();
    _pushUserId = cleanUserId;
    _pushClientSessionId = clientSessionId.trim();
    _pushDeviceType = deviceType;
    _pushClosedByUs = false;
    _pushRetries = 0;
    _connectPushChannel();
  }

  void stopPushChannel() {
    _pushClosedByUs = true;
    _pushReconnectTimer?.cancel();
    _pushPingTimer?.cancel();
    _pushSub?.cancel();
    _pushSub = null;
    _pushChannel?.sink.close();
    _pushChannel = null;
    _pushConnected = false;
  }

  Uri? _pushUri() {
    try {
      final base = Uri.parse(serverBaseUrl);
      final scheme = base.scheme == 'https' ? 'wss' : 'ws';
      return base.replace(
        scheme: scheme,
        path: '/ws/app',
        queryParameters: {
          'userId': _pushUserId,
          'clientSessionId': _pushClientSessionId,
          'deviceType': _pushDeviceType,
        },
      );
    } catch (e) {
      debugPrint('[SyncService] 构造推送地址失败: $e');
      return null;
    }
  }

  void _connectPushChannel() {
    final uri = _pushUri();
    if (uri == null) return;
    WebSocketChannel channel;
    try {
      channel = kIsWeb
          ? WebSocketChannel.connect(uri)
          : IOWebSocketChannel.connect(uri, pingInterval: const Duration(seconds: 30));
      _pushChannel = channel;
    } catch (e) {
      debugPrint('[SyncService] 推送通道连接失败: $e');
      _schedulePushReconnect();
      return;
    }

    // `ready` 必须有人接住：中继重启期间连接会失败，而这个 future 若无人 await，
    // 就会以"未处理异常"的形式糊到日志里（实测中继重启时刷
    // `Unhandled Exception: WebSocketChannelException … 502`）。真正的重连由下面
    // stream 的 onError / onDone 负责，这里只是把噪音收干净。
    unawaited(() async {
      try {
        await channel.ready;
      } catch (e) {
        debugPrint('[SyncService] 推送通道连接未建立（将按退避重连）: $e');
      }
    }());

    _pushSub = _pushChannel!.stream.listen(
      (raw) {
        _pushRetries = 0;
        // 任何一帧都算"活着"（服务端每 20 秒会发一次 ping，见下方定时器注释）
        _pushLastFrameAt = DateTime.now();
        if (!_pushConnected) {
          _pushConnected = true;
          debugPrint('[SyncService] 推送通道已连通');
          onPushEvent?.call('push_connected', const {});
        }
        try {
          final decoded = jsonDecode(raw.toString());
          if (decoded is! Map) return;
          final event = decoded['event']?.toString() ?? '';
          if (event.isEmpty) return;
          final data = decoded['data'] is Map
              ? Map<String, dynamic>.from(decoded['data'] as Map)
              : <String, dynamic>{};
          if (event == 'ping') {
            _pushChannel?.sink.add(jsonEncode({'type': 'ping'}));
            return;
          }
          if (event == 'pong' || event == 'ready') return;
          onPushEvent?.call(event, data);
        } catch (e) {
          debugPrint('[SyncService] 推送消息解析失败: $e');
        }
      },
      onError: (e) {
        debugPrint('[SyncService] 推送通道错误: $e');
        _handlePushDown();
      },
      onDone: () {
        debugPrint('[SyncService] 推送通道已关闭');
        _handlePushDown();
      },
      cancelOnError: true,
    );

    // 客户端心跳：服务端 20 秒发一次 ping，这里 25 秒回一次，双向都能发现死链
    _pushLastFrameAt = DateTime.now();
    _pushPingTimer?.cancel();
    _pushPingTimer = Timer.periodic(const Duration(seconds: 25), (_) {
      if (!_pushConnected) return;
      // 半死检测（见 _pushLastFrameAt 的注释）：服务端 20 秒必发一次 ping，
      // 75 秒一帧都没收到说明这条连接已经名存实亡 —— 主动断开重连，
      // 否则它会一直"看起来连着"，而选择框/审批永远到不了。
      final lastAt = _pushLastFrameAt;
      if (lastAt != null && DateTime.now().difference(lastAt) > const Duration(seconds: 75)) {
        debugPrint('[SyncService] 推送通道 75 秒无任何帧，判定半死，主动断开重连');
        _pushLastFrameAt = null;
        _handlePushDown();
        try {
          _pushChannel?.sink.close();
        } catch (_) {}
        _pushChannel = null;
        return;
      }
      if (_pushConnected) {
        try {
          _pushChannel?.sink.add(jsonEncode({'type': 'ping'}));
        } catch (_) {}
      }
    });
  }

  void _handlePushDown() {
    final wasConnected = _pushConnected;
    _pushConnected = false;
    _pushLastFrameAt = null;
    _pushPingTimer?.cancel();
    if (wasConnected) onPushEvent?.call('push_disconnected', const {});
    if (!_pushClosedByUs) _schedulePushReconnect();
  }

  void _schedulePushReconnect() {
    _pushReconnectTimer?.cancel();
    // 退避重连：2s → 5s → 10s → 之后固定 20s
    final delays = [2, 5, 10, 20];
    final delay = delays[_pushRetries < delays.length ? _pushRetries : delays.length - 1];
    _pushRetries++;
    _pushReconnectTimer = Timer(Duration(seconds: delay), () {
      if (_pushClosedByUs || _pushUserId.isEmpty) return;
      _connectPushChannel();
    });
  }

  String get serverBaseUrl {
    if (kIsWeb) {
      final uri = Uri.base;
      if (uri.host.isNotEmpty) {
        final portPart = uri.hasPort && uri.port != 80 && uri.port != 443 ? ':${uri.port}' : '';
        return '${uri.scheme}://${uri.host}$portPart';
      }
    }
    return AppConfig.normalizedServerBaseUrl;
  }

  /// 统一注入设备与会话识别头
  Options _createOptions({
    String? userId,
    String? clientSessionId,
    String? deviceType,
  }) {
    return Options(
      headers: {
        if (userId != null && userId.isNotEmpty) 'x-user-id': userId,
        'x-device-type': deviceType ?? AppSettings.currentDeviceType,
        if (clientSessionId != null && clientSessionId.isNotEmpty) 'x-client-session-id': clientSessionId,
      },
    );
  }

  /// E2E（§8 通用要求）：桥接要的 sessionId 是**去掉 `dsh:` / `<backend>:` 前缀**的原始 id。
  static String _e2eRawSessionId(String sessionId, String backend) {
    var raw = sessionId.trim();
    if (raw.startsWith('$backend:')) raw = raw.substring(backend.length + 1);
    if (raw.startsWith('dsh:')) raw = raw.substring(4);
    return raw;
  }

  /// E2E：把错误响应体（Map 或 JSON 字符串）翻成中文可读文案；有 `bridgeMsg` 时先验签。
  Future<String> _e2eErrorText(
    dynamic data,
    String cmdId, {
    String fallback = '请求失败',
  }) async {
    dynamic decoded = data;
    if (decoded is String && decoded.trim().isNotEmpty) {
      try {
        decoded = jsonDecode(decoded);
      } catch (_) {
        // 不是 JSON：大概率是反代/网关层直接吐的 502 页面，Express 根本没接到这次请求
      }
    }
    if (decoded is Map) {
      final topCode = (decoded['code'] ?? decoded['e2e'] ?? '').toString();
      final topError = decoded['error']?.toString();
      // 中继自身拒绝（强制升级 / 信封无效 / 旧桥接）：直接按错误码给文案，
      // 不要拿随包附带的旧桥接结果去验签（它本来就没有签名）。
      if (topCode == 'CLIENT_TOO_OLD' ||
          topCode == 'BRIDGE_TOO_OLD' ||
          topCode == 'BRIDGE_E2E_INVALID' ||
          topCode == 'E2E_INVALID') {
        return E2eService.describeE2eCode(topCode, topError);
      }
      if (decoded['bridgeMsg'] is Map) {
        final outcome = await E2eService.instance.verifyHttpBridgeResult(decoded, cmdId);
        if (outcome.verified) {
          final body = outcome.body!;
          final bCode = (body['code'] ?? '').toString();
          final bErr = (body['error'] ?? body['message'] ?? '').toString();
          if (bCode.isNotEmpty) return E2eService.describeE2eCode(bCode, bErr);
          if (bErr.isNotEmpty) return bErr;
        } else {
          return outcome.error.isNotEmpty ? outcome.error : '电脑端返回结果验签失败，已丢弃';
        }
      }
      if (topCode.isNotEmpty || (topError != null && topError.isNotEmpty)) {
        return E2eService.describeE2eCode(topCode, topError ?? fallback);
      }
    }
    return fallback;
  }

  /// E2E：从验签通过的桥接 `agent_result` 字段合成 App 的 `agentExecution` 结构。
  static Map<String, dynamic> _agentExecutionFromVerified(Map<String, dynamic> body) {
    final success = body['success'] != false;
    final steps = <String>[];
    final rawSteps = body['steps'];
    if (rawSteps is List) {
      for (final s in rawSteps) {
        steps.add(s.toString());
      }
    }
    final output = body['output']?.toString() ?? '';
    final tsRaw = body['timestamp'];
    final ts = tsRaw is int
        ? DateTime.fromMillisecondsSinceEpoch(tsRaw, isUtc: true).toIso8601String()
        : DateTime.now().toUtc().toIso8601String();
    return <String, dynamic>{
      'status': success ? 'completed' : 'failed',
      'steps': steps.isNotEmpty ? steps : <String>['本地执行完成'],
      'rawOutput': output,
      'timestamp': ts,
    };
  }

  /// 按 id 取一张设置图片（聊天背景 / 用户头像 / AI 头像）。
  ///
  /// 服务端 2026-11-18 起把三张图从设置 JSON 拆成了独立文件，设置里只留
  /// `media:v1:<hash>.<ext>` 引用。客户端拿引用来这里取一次，然后交给
  /// `SettingsMediaCache` 存本地 —— 以后离线也能显示，不用再取。
  ///
  /// 取不到（404 / 网络失败 / 没登录）一律返回 null：调用方显示默认图，
  /// **不转圈、不弹错**。头像加载失败不该打断任何操作。
  Future<Uint8List?> fetchSettingsMedia(
    String fileName, {
    required String userId,
    String? clientSessionId,
  }) async {
    try {
      final url = '$serverBaseUrl/api/settings/media/$userId/$fileName';
      final response = await _dio.get<List<int>>(
        url,
        options: _createOptions(userId: userId, clientSessionId: clientSessionId)
            .copyWith(responseType: ResponseType.bytes),
      );
      if (response.statusCode != 200) return null;
      final data = response.data;
      if (data == null || data.isEmpty) return null;
      return Uint8List.fromList(data);
    } catch (_) {
      return null;
    }
  }

  void _checkAndTriggerForceLogout(dynamic error) {
    if (error is! DioException) return;
    final status = error.response?.statusCode;
    final data = error.response?.data;

    // ① `401 + error:'FORCE_LOGOUT'` —— 顶号 / 凭证被判定失效的标准形状。
    if (status == 401) {
      if (data is Map && data['error'] == 'FORCE_LOGOUT') {
        final reason = data['reason']?.toString() ?? '您的账号已在另一台设备上登录，当前设备已被下线。';
        // canTakeover：服务端判定该设备槽位早已没人活跃（对方关掉了 / 本地与服务端
        // 的 clientSessionId 分叉），客户端可凭账号密码静默重登接管，无需弹假顶号。
        final canTakeover = data['canTakeover'] == true;
        stopSessionWatcher();
        onForceLogout?.call(reason, canTakeover);
      }
      return;
    }

    // ② `403 + code:'SESSION_ID_REQUIRED'` —— 服务端不认本机这个凭证。
    //
    // ⚠️ 2026-10-25 实测必须补这一条。背景：服务端的身份守卫一律回 403（避免把
    //    "被拦截"误报成"账号在别处登录"），而 401 只在**主动推送** force_logout 时用。
    //    于是"本机凭证已作废、但没收到推送"的设备只看到 403 —— 而这里以前只认 401，
    //    403 被当普通错误吞掉，结果是：**每 10 秒请求一次、每次 403、本地一条不写，
    //    界面却留着旧数据**，用户以为"消息不同步"（真实事故：2026-10-25 16:16，
    //    中继日志 `[安全] 已拦截…（x-client-session-id=无，code=SESSION_ID_REQUIRED）`，
    //    `messages_box.hive` 从 16:07 起再没写过）。
    //
    //    只认 `SESSION_ID_REQUIRED` 这一个码：403 也可能是越权/限流等其它守卫，
    //    那些绝不能被当成"下线"，否则会把能用的设备踢出去。
    if (status == 403) {
      final code = data is Map ? (data['code']?.toString() ?? '') : '';
      if (code == 'SESSION_ID_REQUIRED') {
        stopSessionWatcher();
        onForceLogout?.call(
          '登录已失效（本机凭证服务端不再认可），请重新登录。',
          false,
        );
      }
    }
  }

  /// 启动多端单点登录心跳监听（1手机 + 1电脑互斥）
  void startSessionWatcher({
    required String userId,
    required String clientSessionId,
    required String deviceType,
    required void Function(String reason, bool canTakeover) onKicked,
    void Function(String token)? onTokenSynced,
    void Function(String command)? onCommand,
    void Function(bool online)? onOnlineChanged,
    void Function(BridgeTransition? transition)? onTransition,
    void Function()? onSettingsUpdated,
  }) {
    stopSessionWatcher();
    final cleanUserId = userId.trim();
    if (cleanUserId.isEmpty || cleanUserId == 'guest' || cleanUserId == 'default_user') {
      return;
    }

    onForceLogout = onKicked;
    onAgentTokenSynced = onTokenSynced;
    onBridgeCommand = onCommand;
    onAgentOnlineChanged = onOnlineChanged;
    onBridgeTransition = onTransition;
    onSettingsChanged = onSettingsUpdated;
    _appliedSettingsRevision = 0;

    // 立即执行一次健康核验
    _checkSessionOnce(cleanUserId, clientSessionId, deviceType);

    // 轮询周期自适应：推送通道连通时降到 30 秒（只当兜底），断了回到 4 秒。
    // 4 秒轮询每天每台设备要发 21600 次请求，长连接顶上之后没必要这么密。
    _restartSessionTimer(cleanUserId, clientSessionId, deviceType);
  }

  void _restartSessionTimer(String userId, String clientSessionId, String deviceType) {
    _sessionWatcherTimer?.cancel();
    final seconds = _pushConnected ? 30 : 4;
    _sessionWatcherTimer = Timer.periodic(Duration(seconds: seconds), (_) {
      _checkSessionOnce(userId, clientSessionId, deviceType);
    });
    // 推送通道状态变化时，这里会由 onPushEvent('push_connected'/'push_disconnected') 重新调用
    _watcherArgs = (userId: userId, clientSessionId: clientSessionId, deviceType: deviceType);
  }

  ({String userId, String clientSessionId, String deviceType})? _watcherArgs;

  /// 推送通道上下线时调整轮询频率
  void refreshPollingInterval() {
    final args = _watcherArgs;
    if (args == null) return;
    final target = _pushConnected ? 30 : 4;
    if (_currentPollSeconds == target) return;
    _currentPollSeconds = target;
    _restartSessionTimer(args.userId, args.clientSessionId, args.deviceType);
    debugPrint('[SyncService] 会话轮询周期调整为 ${target}s（推送通道${_pushConnected ? "已连通" : "断开"}）');
  }

  int _currentPollSeconds = 4;

  /// 停止多端登录监控
  void stopSessionWatcher() {
    _sessionWatcherTimer?.cancel();
    _sessionWatcherTimer = null;
    _watcherArgs = null;
  }

  Future<void> _checkSessionOnce(String userId, String clientSessionId, String deviceType) async {
    try {
      final url = '$serverBaseUrl/api/check-session';
      final response = await _dio.get(
        url,
        queryParameters: {
          'userId': userId,
          'deviceType': deviceType,
          'clientSessionId': clientSessionId,
        },
      );

      if (response.statusCode == 200) {
        final data = response.data;
        if (data is Map && data['valid'] == false) {
          final reason = data['reason']?.toString() ?? '您的账号已在另一台设备上登录，当前设备已被下线。';
          stopSessionWatcher();
          onForceLogout?.call(reason, data['canTakeover'] == true);
        } else if (data is Map) {
          // 服务端在此接口顺带下发当前 Agent Token：换发后各端无需重登即可收敛，
          // 修复"点重置 token 后界面仍显示旧值、两端 token 不一致"的问题。
          final serverToken = data['harnessToken']?.toString().trim();
          if (serverToken != null && serverToken.isNotEmpty) {
            onAgentTokenSynced?.call(serverToken);
          }
          // 手机端下发的桥接控制指令（start / stop / restart），由电脑端在此执行
          final command = data['bridgeCommand']?.toString().trim();
          if (command != null && command.isNotEmpty) {
            onBridgeCommand?.call(command);
          }
          // Agent 在线状态：由服务端在每次轮询时下发，两端据此自动更新界面，
          // 无需用户手动点"刷新"（手机端尤其需要，它无法本地探测电脑进程）。
          if (data['agentOnline'] is bool) {
            onAgentOnlineChanged?.call(data['agentOnline'] as bool);
          }
          // 账号级「切换中」标记：任一端发起启停/重置后出现，两端据此统一置灰按钮，
          // 直到状态真的切换到位（服务端确认后不再下发该字段）。
          onBridgeTransition?.call(BridgeTransition.fromJson(data['bridgeTransition']));

          // 设置版本号：另一端改过设置（开屏启动页等）就重新拉一次。
          // 之前只在冷启动/登录时拉，App 开着的时候双端设置永远不同步。
          final rev = int.tryParse(data['settingsUpdatedAt']?.toString() ?? '');
          if (rev != null && rev > 0 && rev != _appliedSettingsRevision) {
            final bySession = data['settingsBySessionId']?.toString() ?? '';
            _appliedSettingsRevision = rev;
            // 自己写的不必再拉回来（避免无谓往返）
            if (bySession.isEmpty || bySession != clientSessionId) {
              debugPrint('[SyncService] 检测到另一端更新了设置，正在重新拉取云端配置');
              onSettingsChanged?.call();
            }
          }
        }
      }
    } catch (e) {
      _checkAndTriggerForceLogout(e);
    }
  }

  /// 客户端向服务端发起登录认证，并注册当前设备的唯一会话 ID。
  ///
  /// [baseVersion] 是**上次登录成功后服务端给的那个 version**（首次登录传 0）。
  /// 服务端拿它做 CAS（比较并交换）：只有与槽位当前版本一致才允许登录。
  ///
  /// 为什么要这个：两个实例几乎同时登录时，「发出更早、到得更晚」的那个请求
  /// 会把刚登录成功的设备顶掉 —— 赢家手里的凭证立刻无主、每个请都被 403，
  /// 而界面还显示"已登录"（2026-10-25 实测）。CAS 只判断"你看到的是不是当前状态"，
  /// **不依赖任何时间**，所以改系统时间对它没有任何影响。
  Future<Map<String, dynamic>> loginWithServer({
    required String username,
    required String password,
    required String clientSessionId,
    required String deviceType,
    int baseVersion = 0,
  }) async {
    final url = '$serverBaseUrl/api/login';

    // 最多试两次：第二次只为 CAS 冲突而发（服务端会告诉我们当前 version）。
    var attemptVersion = baseVersion;
    for (var attempt = 0; attempt < 2; attempt++) {
      try {
        final response = await _dio.post(
          url,
          data: {
            'username': username.trim(),
            'password': password,
            'deviceType': deviceType,
            'clientSessionId': clientSessionId,
            'baseVersion': attemptVersion,
          },
        );

        if (response.statusCode == 200 && response.data is Map) {
          final data = response.data as Map;
          return {
            'success': true,
            'data': data,
            'version': (data['version'] as num?)?.toInt() ?? (attemptVersion + 1),
          };
        }
        return {
          'success': false,
          'message': '登录失败，请检查网络后重试',
        };
      } catch (e) {
        if (e is DioException) {
          final status = e.response?.statusCode;
          final data = e.response?.data;
          // CAS 冲突：我们手里的 version 过期了（典型场景见方法注释）。
          // 服务端会带回当前 version，用它再试一次 —— 重试即成为"最后一个"，理应赢。
          if (status == 409 &&
              data is Map &&
              data['error'] == 'VERSION_CONFLICT') {
            final serverVersion = (data['version'] as num?)?.toInt();
            if (attempt == 0 && serverVersion != null) {
              attemptVersion = serverVersion;
              continue;
            }
            return {
              'success': false,
              'message': '登录状态刚被其他设备更新，请再试一次。',
            };
          }
          if (data is Map) {
            final err = data['error']?.toString();
            return {
              'success': false,
              'message': err ?? '账号或密码错误',
            };
          }
        }
        return {
          'success': false,
          'message': '无法连接到服务器，请检查网络连接',
        };
      }
    }
    return {
      'success': false,
      'message': '登录失败，请重试',
    };
  }

  /// 修改登录密码：走服务端 `/api/change-password`（bcrypt 校验旧密码 → 写新哈希）。
  ///
  /// ⚠️ 2026-11-13 之前 App 侧是「纯本地改字段 + 提示修改成功」，服务端密码纹丝不动 ——
  /// 属于假成功：用户以为改好了，下次登录还是旧密码。现在改为真调用，失败如实上报。
  ///
  /// 授权凭证就是旧密码本身（旧密码错了服务端回 401），不额外要求会话头。
  Future<Map<String, dynamic>> changePassword({
    required String username,
    required String oldPassword,
    required String newPassword,
  }) async {
    try {
      final response = await _dio.post(
        '$serverBaseUrl/api/change-password',
        data: {
          'username': username.trim(),
          'oldPassword': oldPassword,
          'newPassword': newPassword,
        },
      );
      if (response.statusCode == 200) return {'success': true};
      return {
        'success': false,
        'message': '修改失败（HTTP ${response.statusCode}）',
      };
    } on DioException catch (e) {
      final status = e.response?.statusCode;
      final data = e.response?.data;
      if (data is Map) {
        final err = data['error']?.toString();
        if (err != null && err.isNotEmpty) {
          return {'success': false, 'message': err};
        }
      }
      if (status != null) {
        return {'success': false, 'message': '修改失败（HTTP $status）'};
      }
      return {'success': false, 'message': '连接不到服务器，密码未修改'};
    } catch (e) {
      return {'success': false, 'message': '修改失败：$e'};
    }
  }

  /// 客户端向服务端发起注册。
  ///
  /// ⚠️ **已废弃，且调用它必定失败**（2026-10-02 起）。
  /// 服务端 `/api/register` 现在要求 `email` + `code`（邮箱验证码）两个必填字段，
  /// 还要过 Cloudflare Turnstile —— 本方法只发 `username` + `password`，
  /// 会被服务端以 400 打回。注册已统一移到**官网**（浏览器里做验证码与人机验证），
  /// App 端只保留「前往官网注册」的跳转，见 `screens/login_screen.dart`。
  /// 这里暂不删除，是为了不破坏可能存在的自建部署分支；新代码不要调用它。
  @Deprecated('注册已移到官网（需邮箱验证码 + Turnstile），App 内调用必定失败')
  Future<Map<String, dynamic>> registerWithServer({
    required String username,
    required String password,
  }) async {
    try {
      final url = '$serverBaseUrl/api/register';
      final response = await _dio.post(
        url,
        data: {
          'username': username.trim(),
          'password': password,
        },
      );

      if (response.statusCode == 200 && response.data is Map) {
        return {
          'success': true,
          'data': response.data,
        };
      }
      return {
        'success': false,
        'message': '注册失败，请稍后重试',
      };
    } catch (e) {
      if (e is DioException && e.response?.data is Map) {
        final err = e.response!.data['error']?.toString();
        return {
          'success': false,
          'message': err ?? '注册失败，该用户名可能已被占用',
        };
      }
      return {
        'success': false,
        'message': '无法连接到服务器，请检查网络连接',
      };
    }
  }

  /// 客户端主动登出通知服务端释放当前设备槽位
  Future<void> logoutServer({
    required String username,
    required String clientSessionId,
    required String deviceType,
  }) async {
    stopSessionWatcher();
    try {
      final url = '$serverBaseUrl/api/logout';
      await _dio.post(
        url,
        data: {
          'username': username.trim(),
          'clientSessionId': clientSessionId,
          'deviceType': deviceType,
        },
      );
    } catch (e) {
      debugPrint('[SyncService] Logout server error: $e');
    }
  }

  /// 后台静默从服务器拉取历史消息并合并到本地 Hive，同时基于服务器有效会话与本地 isSynced 状态进行双向权威对齐
  Future<int> pullAndMergeMessages({
    required String userId,
    String? clientSessionId,
    Function()? onNewMessagesImported,
  }) async {
    final cleanUserId = userId.trim();
    if (cleanUserId.isEmpty || _isSyncing) return 0;
    _isSyncing = true;
    int importedCount = 0;
    // 注：`updatedCount` / `sessionListChanged` 曾经用来决定"要不要通知界面"。
    // 2026-10-23 起通知改成**无条件调用**（见下方 onNewMessagesImported 处的长注释：
    // 按"这轮改没改东西"来决定，会导致数据已经是新的、界面却停在旧的），
    // 这两个计数因此没人读了，一并删掉。

    try {
      // 0. 先将离线期间积压的会话删除指令补发给云端
      await flushPendingDeletions(userId: cleanUserId, clientSessionId: clientSessionId);

      // 0b. 再把离线期间没推上去的消息补传（服务器没开时发的那些）。
      //     放在拉取之前：先把本地的补上去，紧接着拉回来的列表里就有它们了，
      //     这一轮界面就是一致的，不用等下一次同步。
      await flushPendingPushes(userId: cleanUserId, clientSessionId: clientSessionId);

      final storage = StorageService.instance;
      final pendingDeleteIds = Set<String>.from(storage.getPendingDeleteSessionIds());
      // #69：文件互传专用会话绝不能被普通会话删除流程波及（否则会连带丢弃它的消息）。
      pendingDeleteIds.remove(kFileTransferSessionId);
      // 本轮会话表对齐已经处理过的会话 id（step 2 必须跳过它们）
      final touchedThisRound = <String>{};

      // 0bb. 先消化"别的设备删掉了什么"——**必须早于会话表对账**。
      //
      // 对账里有一条"云端缺了某个会话 → 把本地那份反向补传上去"（10-22 误删
      // 事故后加的保险）。如果先对账再处理删除信号，本地还留着那些已删会话，
      // 就会被反向补传推回云端 —— 表现就是"删掉的会话过一会儿自己回来了"。
      //
      // 为什么不用 WebSocket 广播就够了：广播只在对方此刻正好连着时有效。实测
      // 手机的推送通道断过一次 44 分钟，期间删除全部丢失。这里是轮询路径上的
      // 兜底，重复拉到是幂等的。
      //
      // 返回的 id 要塞进 pendingDeleteIds：云端那几条可能还在（旧版本补传回去的），
      // 否则 _mergeRemoteSessions 第 1 步会当场把它们重建，变成每轮删了又建。
      pendingDeleteIds.addAll(
        await flushRemoteDeletions(userId: cleanUserId, clientSessionId: clientSessionId),
      );
      pendingDeleteIds.remove(kFileTransferSessionId);

      // 0c. 先对齐会话表 —— **还没发过消息的空会话只存在于这张表里**，
      //     靠下面的消息列表永远反推不出来。所以必须发生在拉消息之前。
      //
      // ⚠️ 这里曾经算过一个 `serverSessionIdsFromTable`（会话表里的 id 集合），
      // 用来"云端没有就把本地会话删掉"。那条级联在 2026-10-22 误删事故后已移除，
      // 这个变量成了死代码，2026-10-23 一并删掉。
      //
      // 顺带：它以前还是"消息列表缺失的兜底权威"。现在**增量拉取**只回新增消息，
      // 消息里涉及的 sessionId 本来就不完整 —— 那个兜底已经彻底失效了，
      // 而正确做法本来也不该是"从消息反推谁被删了"。
      final remoteSessions =
          await pullSessions(userId: cleanUserId, clientSessionId: clientSessionId);
      if (remoteSessions != null) {
        // 返回值（这一轮有没有改动会话表）不再参与"要不要通知界面"的判断 ——
        // 通知改成无条件调用了，理由见下方 onNewMessagesImported 处。
        await _mergeRemoteSessions(
          remoteSessions,
          pendingDeleteIds,
          userId: cleanUserId,
          clientSessionId: clientSessionId,
          touchedOut: touchedThisRound,
        );
      }

      // 增量拉取：带上"上次拉到第几个"的游标，只取之后新增的消息。
      //
      // 以前这里是**每轮都拉全量**（现在 223 条 / 4.1MB，图片语音都以 base64 内嵌），
      // 一轮几十秒；而整个方法外面有一把单飞锁（`_isSyncing`），期间后面每一次
      // 12 秒轮询都被直接跳过 —— 于是「12 秒一轮」从来只是纸面上的，
      // 实际间隔是「上一轮跑完 + 12 秒」。改名要等半分钟、设置要等十秒，都是这么来的。
      //
      // 游标为 0 时（首次登录 / 换机 / 清过缓存）仍走全量，这是唯一需要"拉全部"的场合。
      final lastSyncedSeq = storage.getLastSyncedSeq();
      final isIncrementalPull = lastSyncedSeq > 0;
      final url = isIncrementalPull
          ? '$serverBaseUrl/api/messages/$cleanUserId?afterSeq=$lastSyncedSeq'
          : '$serverBaseUrl/api/messages/$cleanUserId';
      SyncDebug.log('拉消息: lastSyncedSeq=$lastSyncedSeq 增量=$isIncrementalPull');
      final response = await _dio.get(
        url,
        options: _createOptions(userId: cleanUserId, clientSessionId: clientSessionId),
      );
      SyncDebug.log(
        '拉消息返回: status=${response.statusCode} '
        'dataType=${response.data.runtimeType} '
        'isList=${response.data is List} '
        'len=${response.data is List ? (response.data as List).length : -1}',
      );

      if (response.statusCode == 200 && response.data is List) {
        final list = response.data as List;

        // seq 回退保护（2026-10-23 23:5x 实测踩到）。
        //
        // 服务端的 seq 是「数组下标 + 1」，**删消息会让它回退**：用户把消息删光后
        // 数组从 210 条缩到 4 条，seq 变成 1~4；可本地游标还记着 212 ——
        // afterSeq=212 于是把所有消息都过滤掉，表现是「另一端新建会话、发了消息，
        // 这台机器只看得到空会话，消息永远不来」。
        //
        // 服务端在响应头里给了当前总条数，一旦发现它比游标小，就说明 seq 回退过：
        // 把游标清零，下一轮走全量把消息重新拉一遍（重复保存是幂等的）。
        final totalHeader = response.headers.value('x-msg-total');
        final serverTotal = int.tryParse(totalHeader ?? '');
        if (isIncrementalPull && serverTotal != null && serverTotal < lastSyncedSeq) {
          SyncDebug.log(
            '检测到 seq 回退: 云端总条数=$serverTotal < 本地游标=$lastSyncedSeq，重置游标后重新全量拉',
          );
          debugPrint(
            '[SyncService] 云端消息变少（$serverTotal < $lastSyncedSeq），游标重置，下轮全量重拉',
          );
          await storage.setLastSyncedSeq(0);
          // 这一轮先照常处理已拿到的（通常为空），下一轮全量会补齐。
        }

        // 1. （已移除）这里曾经收集"消息列表涉及的 sessionId 集合"，作为"云端还有哪些会话"
        //    的判据之一。两条路都断了：
        //      · 级联删除本身在 2026-10-22 误删事故后被移除；
        //      · 现在改成**增量拉取**，`list` 只含上次之后的新消息，这个集合天然不完整。
        //    会话的权威来源只有一个：上面 0c 拉到的会话表。

        // 2. 检查本地所有会话，执行离线新会话保护。
        //
        // "云端到底还有没有这个会话"的判据：
        //   · 会话表拉成功且非空 → **以会话表为准**（这才是真相，空会话也在里面）
        //   · 会话表为空 / 没拉到（老服务端、网络失败）→ 退回用消息反推的集合
        // 顺序不能反：只看消息会把"还没发过消息的新会话"误判成已被删除。
        // ⚠️ `authoritativeSessionIds` 曾经在这里声明（= 会话表 ?? 消息反推的集合），
        // 用来级联删除"云端已不存在"的本地会话。那条级联已在 2026-10-22 误删事故后移除，
        // 变量成了死代码，2026-10-23 一并删掉 —— 留着它只会让人误以为"云端缺席"仍是删除依据。
        // 现在的原则：**删除只由明确的删除指令驱动**，对账发现缺席什么都不做。
        final allLocalSessions = storage.getAllSessions();
        for (var localSession in allLocalSessions) {
          // 本轮会话表对齐已经处理过的（含刚被推上去的新会话），不再重复判定 ——
          // 否则刚标成 isSynced 的会话会在同一轮里被当成"云端已删除"清掉。
          if (touchedThisRound.contains(localSession.id)) continue;
          if (pendingDeleteIds.contains(localSession.id)) {
            // 处于待删除队列的本地会话必须清除
            await storage.deleteSession(localSession.id);
          } else if (!localSession.isSynced) {
            // 该会话是在离线/未开启服务器时本地新建的 -> 坚决不误删，将其本地消息反向补传至云端
            final localMsgs = storage.getMessagesForSession(localSession.id);
            if (localMsgs.isNotEmpty) {
              await pushMessages(
                userId: cleanUserId,
                messages: localMsgs,
                clientSessionId: clientSessionId,
              );
            }
            localSession.isSynced = true;
            await storage.saveSession(localSession);
          }
          // ⚠️ 以前这里还有一条分支：`isSynced && 云端集合里没有它` → 级联删除本地会话。
          // 已移除。「云端缺席」不是"已被删除"的证据 —— 云端集合可能只反映
          // **另一台设备**的会话（那台几乎没在用），于是本机的大部分会话都会被清掉：
          // 连带消息一起删，而且无法恢复（实测 2026-10-22 01:0x 手机装新包后中招）。
          // 真正的删除由 delete-session 的推送广播与本地待删队列负责；
          // 漏掉广播最多留一个空会话，代价远小于误删整段对话。
        }

        // 3. 将云端新消息与会话导入本地
        final List<ChatMessage> newMessages = [];
        final List<ChatMessage> updatedMessages = [];
        final Map<String, ChatSession> neededSessions = {};

        for (var item in list) {
          if (item is Map) {
            try {
              final rawSessionId = (item['sessionId'] ?? '').toString().trim();
              if (rawSessionId.isEmpty) {
                // 坚决忽略无关联会话 ID 的孤儿错误消息，防止生成异常新对话
                continue;
              }
              final msg = ChatMessage.fromMap(item);
              if (msg.id.isEmpty ||
                  msg.sessionId.trim().isEmpty ||
                  pendingDeleteIds.contains(msg.sessionId)) {
                continue;
              }
              // 本地已有同 id：一般不覆盖（避免把本地更全的内容冲掉），
              // 但**云端明显更有内容**时要覆盖 —— 典型场景：手机 SSE 中途断流，
              // 本地只剩半截 + 「连接中断」提示，而服务端其实已经存了完整回复。
              // 这条规则是单向的：只允许"更长覆盖更短"，绝不会用空内容清掉本地。
              if (storage.hasMessage(msg.id)) {
                final local = storage.getMessageById(msg.id);
                final remoteLen = msg.content.trim().length;
                final localLen = (local?.content ?? '').trim().length;
                // 本地是"连接中断/取回中"的占位文案时无条件接受云端版本：
                // 那是**状态**不是回答，长度比较挡不住它（占位句比短回答还长）。
                final localIsPlaceholder = ChatMessage.isRetrievalPlaceholder(local?.content);
                if (remoteLen > 0 && (remoteLen > localLen || localIsPlaceholder)) {
                  updatedMessages.add(msg);
                }
                continue;
              }
              if (true) {
                newMessages.add(msg);

                // 检查对应 session 是否存在
                if (!isFileTransferSessionId(msg.sessionId) &&
                    !storage.hasSession(msg.sessionId) &&
                    !neededSessions.containsKey(msg.sessionId)) {
                  final title = msg.content.length > 20
                      ? '${msg.content.substring(0, 20)}...'
                      : (msg.content.isNotEmpty ? msg.content : '云端同步会话');
                  neededSessions[msg.sessionId] = ChatSession(
                    id: msg.sessionId,
                    title: title,
                    createdAt: msg.createdAt,
                    updatedAt: msg.createdAt,
                    isSynced: true,
                  );
                }
              }
            } catch (_) {}
          }
        }

        // 补全缺失的会话
        for (var session in neededSessions.values) {
          session.isSynced = true;
          await storage.saveSession(session);
        }

        // 保存新消息
        for (var msg in newMessages) {
          await storage.saveMessage(msg);
          importedCount++;
        }

        // 用云端更完整的版本覆盖本地（断流后本地只剩半截 + 连接中断提示的场景）
        for (var msg in updatedMessages) {
          await storage.saveMessage(msg);
        }

        // 记录本轮拉到了哪一条 —— 下一轮就只拉它之后的新增。
        //
        // 必须放在"消息都已落盘之后"：如果先推进游标再写盘、而写盘中途失败，
        // 那批消息就永远拉不回来了（游标说"拿过了"，本地却什么都没有）。
        // 反过来（先写盘、游标推进失败）最坏只是下一轮重复拉一次，是安全的。
        //
        // ⚠️ **「生成中」的消息不能推进游标**（2026-10-24 排查出的死锁）：
        //
        //   服务端会在任务开始时就落盘一条空占位（content=''、status='generating'），
        //   跑完后**原地覆盖**成最终答案 —— 数组位置没变 → seq 也没变。
        //   如果占位的 seq 被记进游标（比如 50），那答案就永远满足不了 `seq > 50`，
        //   手机问多少次都拿不到它（表现：卡在"连接中断"、下拉刷新也救不回来）。
        //
        // 跳过它之后：占位那条每轮会被重复拉一次（几十字节），一旦服务端把它写成
        // 最终版本，它的 seq 就 > 旧游标，于是能正常拿到。
        //
        // 兜底：超过 [_generatingStallTimeout] 还停在 generating 的（进程崩了 / 任务
        // 永远没结束）就允许推进 —— 否则游标会被一条卡死的占位永远挡住。
        try {
          final now = DateTime.now();
          var maxSeq = lastSyncedSeq;
          var seqSamples = 0;
          var stalled = 0;
          for (var item in list) {
            if (item is! Map) continue;
            final s = item['seq'];
            if (s is! num) continue;
            seqSamples++;
            final seq = s.toInt();
            if (seq <= maxSeq) continue;

            final isGenerating = (item['status']?.toString() ?? '') == 'generating';
            if (!isGenerating) {
              maxSeq = seq;
              continue;
            }
            // 生成中：看它躺了多久。时间戳解析不出来也按"刚生成"处理（更保守）。
            DateTime? startedAt;
            final raw = item['timestamp'] ?? item['createdAt'];
            if (raw != null) startedAt = DateTime.tryParse(raw.toString());
            final age = startedAt == null ? Duration.zero : now.difference(startedAt);
            if (age > _generatingStallTimeout) {
              stalled++;
              maxSeq = seq;
            }
          }
          SyncDebug.log(
            '游标计算: 带seq的条目=$seqSamples/${list.length} maxSeq=$maxSeq 上次=$lastSyncedSeq'
            '${stalled > 0 ? "（跳过 $stalled 条超时占位）" : ""}'
            '（本轮跳过生成中的占位，不推进游标）',
          );
          if (maxSeq > lastSyncedSeq) {
            await storage.setLastSyncedSeq(maxSeq);
          } else {
            SyncDebug.log('游标不推进: maxSeq($maxSeq) <= lastSyncedSeq($lastSyncedSeq)');
          }
        } catch (e) {
          SyncDebug.log('更新增量游标抛异常: $e');
          debugPrint('[SyncService] 更新增量游标失败（下轮会重复拉一次，无副作用）: $e');
        }

        if (onNewMessagesImported != null) {
          // ⚠️ 无条件调用，**不要**再用"这一轮有没有改东西"来决定。
          //
          // 以前的条件是 `importedCount>0 || updatedCount>0 || sessionListChanged`，
          // 而这几个计数只在"确实新增/采用了云端版本"时才涨。一旦某一轮判定
          // 「本地更新、不该采用」，它什么都不做、回调也不调用 —— 界面就停在旧标题上，
          // 而磁盘里其实早就是新的了（重启 App 才看到）。
          //
          // 2026-10-23 实测：电脑磁盘上会话已改名为 mmmm，界面还显示旧标题，
          // 重启一次就对了。数据没错，错的是"没通知界面"。
          //
          // notifyListeners 的代价是一次重建，远小于「数据对、屏幕错」的代价。
          onNewMessagesImported();
        }
      }
    } catch (e, st) {
      _checkAndTriggerForceLogout(e);
      debugPrint('[SyncService] Pull messages silent error: $e');
      // ⚠️ 落盘，不要只 debugPrint。
      //
      // 2026-10-23 排查「增量拉取」时踩到：App 明明收到了 4.1MB 的全量消息
      // （CPU 6.3s→16.8s、内存 202→253MB 都验证过），但本地游标始终没写进去 ——
      // 说明处理途中抛了异常。而 release 版的 Windows App **没有控制台**，
      // `debugPrint` 谁看不见，于是「静默失败」在用户眼里就是「同步不动了」。
      // 这正是「坏的链路假装自己是好的」那个老毛病，只是发生在日志层。
      unawaited(_dumpSyncError(e, st));
    } finally {
      _isSyncing = false;
    }

    return importedCount;
  }

  /// 把同步异常追加写到 `Documents/LxAI_sync_error.log`。
  ///
  /// 用 `getApplicationDocumentsDirectory()`（Windows 上是%USERPROFILE%\Documents），
  /// 和 Hive 数据同处，用户找得到；文件超过 256KB 时直接截断重来，避免无限增长。
  /// 自己出错一律吞掉 —— 记录日志失败不该反过来影响同步。
  Future<void> _dumpSyncError(Object error, StackTrace st) async {
    try {
      final dir = await getApplicationDocumentsDirectory();
      final file = File('${dir.path}/LxAI_sync_error.log');
      if (await file.exists() && await file.length() > 256 * 1024) {
        // 2026-11-23 改：以前直接清空，一越线历史全没。
        // 现在保留**后半段**（最近的一半），尽量从行首起，不留半行。
        final bytes = await file.readAsBytes();
        final keepBytes = 128 * 1024;
        if (bytes.length > keepBytes) {
          var cut = bytes.length - keepBytes;
          while (cut < bytes.length && bytes[cut] != 0x0A) {
            cut++;
          }
          if (cut < bytes.length) cut++;
          await file.writeAsBytes(bytes.sublist(cut), flush: true);
        }
      }
      await file.writeAsString(
        '\n===== ${DateTime.now().toIso8601String()} =====\n'
        '$error\n$st\n',
        mode: FileMode.append,
        flush: true,
      );
    } catch (_) {
      // 记录日志都失败了，那就真没办法了；不要再往上抛
    }
  }

  /// 实时静默推送单条或多条消息至服务器。
  ///
  /// @returns 是否**真的推上去了**（服务端确认 2xx）。失败时会把这几条消息的 id
  ///   记进本地"待推队列"，等同步时由 [flushPendingPushes] 补传 —— 以前失败只打
  ///   一行日志，服务器没开时发的消息就永远上不了云。
  Future<bool> pushMessages({
    required String userId,
    required List<ChatMessage> messages,
    String? clientSessionId,
  }) async {
    final cleanUserId = userId.trim();
    if (cleanUserId.isEmpty || messages.isEmpty) return false;

    // 2026-12-23：DSH 会话（dsh: 开头）的消息不落中继 —— 它们是电脑端 DSH 对话的本地缓存，
    // 中继只存会话目录；消息由桥接实时转发 / 点开会话时按需取。这里直接跳过，不入待推队列。
    final nonDshMessages = messages
        .where((m) => !AgentBackends.isAgentSession(m.sessionId.trim()))
        .toList();
    if (nonDshMessages.isEmpty) return true;

    final validMessages = nonDshMessages
        .where((m) =>
            !m.isStreaming &&
            // 断流占位文案绝不推云端：它会把服务端其实已经跑完的完整回答覆盖掉
            // （占位句是"状态"，不是内容）。
            !ChatMessage.isRetrievalPlaceholder(m.content) &&
            (m.content.isNotEmpty || (m.attachments != null && m.attachments!.isNotEmpty)))
        .map((m) => m.toMap()
          // `neverDispatched`（"这一轮确认没派发出去，可以安全重试"）**不上云**。
          //
          // 它描述的是**本机上一次请求的遭遇**，不是消息内容：一旦同步到另一台设备，
          // 那台也会给这条消息出「重试」，两台各点一次 = Agent 执行两次 —— 正是这个
          // 功能要防的事。留在本地即可（本机重启后仍在，因为 Hive 里带着这个键）。
          ..remove('neverDispatched'))
        .toList();

    if (validMessages.isEmpty) return false;

    // 待推队列里要记的是**原始消息 id**（不是过滤后的），否则被过滤掉的那条
    // 永远出不了队，会一直卡在队列里反复重试。
    final pushIds = nonDshMessages.map((m) => m.id).where((id) => id.isNotEmpty).toList();

    try {
      final url = '$serverBaseUrl/api/sync-messages';
      final resp = await _dio.post(
        url,
        data: {
          'userId': cleanUserId,
          'messages': validMessages,
        },
        options: _createOptions(userId: cleanUserId, clientSessionId: clientSessionId),
      );
      final status = resp.statusCode ?? 0;
      if (status < 200 || status >= 300) {
        debugPrint('[SyncService] Push messages failed: HTTP $status');
        await StorageService.instance.addPendingPushMessageIds(pushIds);
        return false;
      }

      // 推成功了：把这几条从待推队列里摘掉（它们可能正是上次失败时入队的）
      await StorageService.instance.removePendingPushMessageIds(pushIds);

      // 标记所涉及的本地会话已成功同步
      final storage = StorageService.instance;
      final sessionIds = Set<String>.from(messages.map((m) => m.sessionId).where((id) => id.isNotEmpty));
      for (final sId in sessionIds) {
        final allSessions = storage.getAllSessions();
        final match = allSessions.where((s) => s.id == sId).firstOrNull;
        if (match != null && !match.isSynced) {
          match.isSynced = true;
          await storage.saveSession(match);
        }
      }
      // #17：消息先带着缩略图上云（不卡发送），原图在后台补传；传完会再推一次带 mediaId 的版本
      unawaited(_uploadPendingOriginals(messages, cleanUserId, clientSessionId));
      return true;
    } catch (e) {
      _checkAndTriggerForceLogout(e);
      debugPrint('[SyncService] Push messages failed（已入待推队列，等服务器回来补传）: $e');
      // 关键：以前这里只打一行日志，消息就永远上不了云。现在记下来，同步时补推。
      await StorageService.instance.addPendingPushMessageIds(pushIds);
      return false;
    }
  }

  // ==================== #17 跨端原图：上传 / 下载 ====================
  //
  // 消息里的图片附件串仍是「缩略图 base64#localPath=...#mediaId=<sha256>」：
  //   · 上传：pushMessages 成功后，后台把本机还存在的原图字节 POST /api/media/upload，
  //     拿到 mediaId 挂回附件串、落盘、再推一次这条消息（另一台设备就能按 id 取原图）。
  //     上传失败不阻塞消息本身，只保留缩略图，10 分钟冷却后下次推送再试。
  //   · 下载：另一台设备看到带 mediaId 但本机没有原图文件的附件时，由
  //     MediaSyncService 调到 fetchMediaOriginal → 存进持久 images 目录（media_<id>.<ext>）。
  static final RegExp _mediaIdPattern = RegExp(r'^[0-9a-f]{64}$');
  final Map<String, DateTime> _mediaUploadAttemptAt = <String, DateTime>{};

  Future<void> _uploadPendingOriginals(
    List<ChatMessage> messages,
    String userId,
    String? clientSessionId,
  ) async {
    for (final m in messages) {
      final atts = m.attachments;
      if (atts == null || atts.isEmpty) continue;
      for (var i = 0; i < atts.length; i++) {
        final att = atts[i];
        if (!att.startsWith('data:image/')) continue;
        if (ImagePickerHelper.extractMediaIdFromAttachment(att) != null) continue;
        final key = '${m.id}:$i';
        final last = _mediaUploadAttemptAt[key];
        if (last != null && DateTime.now().difference(last) < const Duration(minutes: 10)) continue;
        final path = ImagePickerHelper.extractResolvedLocalPathFromAttachment(att);
        if (path == null || path.isEmpty) continue;
        final file = File(path);
        if (!file.existsSync()) continue;
        final size = file.lengthSync();
        if (size <= 0 || size > 25 * 1024 * 1024) continue;
        _mediaUploadAttemptAt[key] = DateTime.now();
        try {
          final bytes = await file.readAsBytes();
          final resp = await _dio.post(
            '$serverBaseUrl/api/media/upload',
            queryParameters: {'userId': userId},
            data: bytes,
            options: Options(
              headers: {
                ...?_createOptions(userId: userId, clientSessionId: clientSessionId).headers,
                'content-type': 'application/octet-stream',
              },
              contentType: 'application/octet-stream',
              sendTimeout: const Duration(minutes: 2),
              receiveTimeout: const Duration(minutes: 2),
            ),
          );
          final mediaId = resp.data is Map ? resp.data['mediaId']?.toString() : null;
          if (mediaId == null || !_mediaIdPattern.hasMatch(mediaId)) continue;
          atts[i] = ImagePickerHelper.appendMediaIdToAttachment(att, mediaId);
          await StorageService.instance.saveMessage(m);
          // 再推一次：这一版附件串带着 mediaId，另一台设备才能取到原图
          await pushMessages(userId: userId, messages: [m], clientSessionId: clientSessionId);
        } catch (e) {
          debugPrint('[SyncService] 原图上传失败（保留缩略图，稍后重试）: $e');
        }
      }
    }
  }

  /// 按 mediaId 取回原图字节（#17）。失败返回 null，调用方保留缩略图显示。
  Future<Uint8List?> fetchMediaOriginal({
    required String userId,
    required String clientSessionId,
    required String mediaId,
  }) async {
    if (!_mediaIdPattern.hasMatch(mediaId)) return null;
    try {
      final resp = await _dio.get<List<int>>(
        '$serverBaseUrl/api/media/$mediaId',
        queryParameters: {'userId': userId},
        options: Options(
          responseType: ResponseType.bytes,
          headers: _createOptions(userId: userId, clientSessionId: clientSessionId).headers,
          receiveTimeout: const Duration(minutes: 2),
        ),
      );
      final data = resp.data;
      if (data == null || data.isEmpty) return null;
      return data is Uint8List ? data : Uint8List.fromList(data);
    } catch (e) {
      debugPrint('[SyncService] 取原图失败: $e');
      return null;
    }
  }

  /// 把消息登记进"待推送"队列（不立即发）。
  ///
  /// 给"发送时就连 DNS 都不通"那条早返回路径用 —— 那种情况 `sendMessage`
  /// 根本不会走到 [pushMessages]，不记一笔的话上线后也没人补传。
  Future<void> enqueuePendingPush(List<ChatMessage> messages) async {
    await StorageService.instance.addPendingPushMessageIds(
      messages.map((m) => m.id).where((id) => id.isNotEmpty),
    );
  }

  /// 拉取并执行"别的设备发来的删除信号"。
  ///
  /// 服务端删除时除了广播 `session_deleted` / `message_deleted`，还会往
  /// `deletion_signals.json` 追加一条记录。这里每轮同步拉一次，把自己也有的
  /// 东西删掉 —— 于是**推送通道断着也能收敛**。
  ///
  /// 三条安全性：
  /// 1. 只在服务端**明确记了**"这个 id 被删了"时才删本地（不是靠"云端缺席"推断，
  ///    那正是 10-22 误删事故的形状）；
  /// 2. 重复拉到同一信号是幂等的（删不存在的东西是空操作）；
  /// 3. 服务端 7 天自动清理，不会无限增长。
  ///
  /// ⚠️ 必须早于 `_mergeRemoteSessions`：那里有"云端缺了 → 反向补传本地"的保险，
  /// 先对账再删就会把已删会话又推回云端（"删掉的会话自己回来了"）。
  ///
  /// @returns 这次按信号删掉的**会话 id**。调用方必须把它们并进本轮的
  ///          `pendingDeleteIds`：云端可能还留着这些会话（旧版本补传回来的），
  ///          否则 `_mergeRemoteSessions` 第 1 步"云端有、本地没有 → 建出来"
  ///          会当场把它们又建回去，形成"每轮删 8 个、每轮又建 8 个"的死循环
  ///          （2026-10-23 23:2x 实测日志：删会话 8 / 本地本来没有 2，连续 6 轮不变）。
  Future<Set<String>> flushRemoteDeletions({
    required String userId,
    String? clientSessionId,
  }) async {
    final cleanUserId = userId.trim();
    if (cleanUserId.isEmpty) return const {};

    final deletedSessionIds = <String>{};
    final signals = await pullDeletionSignals(
      userId: cleanUserId,
      clientSessionId: clientSessionId,
    );
    if (signals.isEmpty) return const {};

    final storage = StorageService.instance;
    var sessionsRemoved = 0;
    var messagesRemoved = 0;
    var skippedMissing = 0;
    var failed = 0;
    for (final signal in signals) {
      // **逐条兜容错**：某一条删失败（key 有问题、级联删消息时抛错…）不该让
      // 后面所有信号一起作废 —— 更不能把异常抛到外层，那会让整轮同步被
      // 静默中断（外层 catch 只打日志），表现就是"信号一直在拉、却一条没删"。
      try {
        final id = (signal['id'] as String?)?.trim() ?? '';
        final kind = (signal['kind'] as String?)?.trim() ?? '';
        if (id.isEmpty) continue;
        if (kind == 'session') {
          // 2026-12-23：dsh: 会话是电脑端 DSH 的镜像，App 不提供删除、只归档；
          // 旧架构留下的 dsh: 删除信号（例如归档/清理时误产生的）一律忽略，
          // 否则每次同步都会把手机本地这份删掉，取消归档也回不来。
          // 电脑端真删了 DSH 会话时，中继目录对账会直接发 session_deleted，不走这里。
          if (AgentBackends.isAgentSession(id)) continue;
          // #69：文件互传专用会话不受普通会话删除信号影响。
          if (isFileTransferSessionId(id)) continue;
          // 无论本地有没有，都记进"本轮跳过的 id"：云端那份可能还在，
          // 不跳过就会被重建。
          deletedSessionIds.add(id);
          if (storage.hasSession(id)) {
            await storage.deleteSession(id);
            sessionsRemoved++;
          } else {
            skippedMissing++;
          }
        } else if (kind == 'message') {
          final localMsg = storage.getMessageById(id);
          // #69：文件互传消息也不被普通消息删除信号误删。
          if (localMsg != null &&
              !isFileTransferSessionId(localMsg.sessionId)) {
            await storage.deleteMessage(id);
            messagesRemoved++;
          } else {
            skippedMissing++;
          }
        }
      } catch (e) {
        failed++;
        debugPrint('[SyncService] 执行删除信号失败（已跳过这条）: $e');
      }
    }
    debugPrint(
      '[SyncService] 删除信号处理完毕：收到 ${signals.length} 条，'
      '删会话 $sessionsRemoved、删消息 $messagesRemoved、'
      '本地本来没有 $skippedMissing、失败 $failed',
    );
    return deletedSessionIds;
  }

  /// 拉"别的设备删了什么"的清单（服务端 `/api/deletion-signals`）。
  ///
  /// 失败时返回空列表 —— 删东西这件事宁可这一轮不做，也绝不能因为网络抖动误删。
  Future<List<Map<String, dynamic>>> pullDeletionSignals({
    required String userId,
    String? clientSessionId,
  }) async {
    final cleanUserId = userId.trim();
    if (cleanUserId.isEmpty) return const [];
    try {
      final resp = await _dio.get(
        '$serverBaseUrl/api/deletion-signals/$cleanUserId',
        options: _createOptions(userId: cleanUserId, clientSessionId: clientSessionId),
      );
      final data = resp.data;
      if (data is! List) return const [];
      return data
          .whereType<Map>()
          .map((e) => Map<String, dynamic>.from(e))
          .toList(growable: false);
    } catch (e) {
      debugPrint('[SyncService] 拉删除信号失败（本轮跳过，不误删）: $e');
      return const [];
    }
  }

  /// 补推离线期间没推上去的消息。
  ///
  /// 在 [pullAndMergeMessages] 开头与 `flushPendingDeletions` 并列调用：
  /// 每次同步（含每 12 秒的周期同步）都会试着补一次，服务器回来了自然就补齐了。
  ///
  /// 只处理**队列里记过的 id**，按 id 从本地取最新内容再推 —— 不是"服务端没有的
  /// 本地消息全都推一遍"，所以不会把另一台设备已删的消息推回去。
  Future<void> flushPendingPushes({
    required String userId,
    String? clientSessionId,
  }) async {
    final cleanUserId = userId.trim();
    if (cleanUserId.isEmpty) return;
    final storage = StorageService.instance;
    final pendingIds = storage.getPendingPushMessageIds();
    if (pendingIds.isEmpty) return;

    final toPush = <ChatMessage>[];
    final vanished = <String>[];
    for (final id in pendingIds) {
      final msg = storage.getMessageById(id);
      if (msg == null) {
        // 本地已经没有了（比如用户在补推前把它删了）→ 出队，别一直挂着
        vanished.add(id);
        continue;
      }
      toPush.add(msg);
    }
    if (vanished.isNotEmpty) await storage.removePendingPushMessageIds(vanished);
    if (toPush.isEmpty) return;

    final ok = await pushMessages(
      userId: cleanUserId,
      messages: toPush,
      clientSessionId: clientSessionId,
    );
    if (ok) {
      debugPrint('[SyncService] 已补推 ${toPush.length} 条离线消息');
    }
  }

  /// 实时静默推送会话元数据到服务器（用于会话新建 / 重命名 / 摘要更新时同步）。
  ///
  /// ⚠️ 端点必须是 `/api/sync-sessions`（用户身份校验），**不是** `/api/agent/sync-sessions`
  /// （那是 DSH 桥接的 Agent Token 通道）。以前打错了，服务端一校验 token 就 401，
  /// 而这里只吞成一行 debugPrint —— 于是"会话标题从来没同步成功过"这件事，
  /// 两端界面上都完全看不出来。
  /// @returns 是否真的推上去了（服务端确认 2xx）。
  Future<bool> pushSessions({
    required String userId,
    required List<ChatSession> sessions,
    String? clientSessionId,
  }) async {
    final cleanUserId = userId.trim();
    // #69：文件互传专用会话不进入普通会话表同步。
    final pushable = sessions
        .where((s) => !isFileTransferSessionId(s.id))
        .toList(growable: false);
    if (cleanUserId.isEmpty || pushable.isEmpty) return false;

    try {
      final url = '$serverBaseUrl/api/sync-sessions';
      await _dio.post(
        url,
        data: {
          'userId': cleanUserId,
          'sessions': pushable.map((s) => s.toMap()).toList(),
        },
        options: _createOptions(userId: cleanUserId, clientSessionId: clientSessionId),
      );
      return true;
    } catch (e) {
      _checkAndTriggerForceLogout(e);
      debugPrint('[SyncService] Push sessions silent error: $e');
      return false;
    }
  }

  /// 拉取云端的会话元数据表（标题 / 创建时间 / 摘要 / 未读数…）。
  ///
  /// 必须与 [pullAndMergeMessages] 分开：**还没发过消息的空会话只存在于这张表里**，
  /// 光靠消息永远反推不出来（那正是"电脑上新建的会话手机上完全看不到"的根因）。
  ///
  /// 返回 `null` 表示这次没拉成（网络 / 权限 / 服务端还是老版本）——
  /// 调用方必须**跳过**会话对齐，绝不能把 null 当成"云端一个会话都没有"去删本地。
  Future<List<ChatSession>?> pullSessions({
    required String userId,
    String? clientSessionId,
  }) async {
    final cleanUserId = userId.trim();
    if (cleanUserId.isEmpty) return null;
    try {
      final url = '$serverBaseUrl/api/sessions/$cleanUserId';
      final response = await _dio.get(
        url,
        options: _createOptions(userId: cleanUserId, clientSessionId: clientSessionId),
      );
      if (response.statusCode == 200 && response.data is List) {
        final out = <ChatSession>[];
        for (final item in response.data as List) {
          if (item is Map) {
            try {
              final s = ChatSession.fromMap(item);
              if (s.id.trim().isNotEmpty && !isFileTransferSessionId(s.id)) {
                out.add(s);
              }
            } catch (_) {}
          }
        }
        return out;
      }
      return null;
    } catch (e) {
      _checkAndTriggerForceLogout(e);
      debugPrint('[SyncService] Pull sessions silent error: $e');
      return null;
    }
  }

  /// 把云端会话表合并进本地。
  ///
  /// [touchedOut] 会收到"这一轮已经处理过"的会话 id。调用方后续的会话对齐
  /// **必须跳过这些 id** —— 否则本轮刚被标成 `isSynced` 的新会话，会被
  /// "云端表里还没有它 → 判定为已被删除"当场清掉。
  ///
  /// @returns 本地会话列表是否发生了变化（调用方据此通知 UI 重新载入）
  Future<bool> _mergeRemoteSessions(
    List<ChatSession> remote,
    Set<String> pendingDeleteIds, {
    required String userId,
    String? clientSessionId,
    Set<String>? touchedOut,
  }) async {
    final storage = StorageService.instance;
    var changed = false;
    // #69：云端会话表里可能残留旧版客户端自动建的 file_transfer 行，一律忽略。
    remote = remote
        .where((s) => !isFileTransferSessionId(s.id))
        .toList(growable: false);

    // ── 服务端会话表为空：这不是"用户把所有会话都删了"，而是这套机制刚上线 ──
    // 升级后第一次同步时服务端 `sessions_v2.json` 还是空的，而本地几十个老会话
    // 在历史数据里默认 `isSynced == true`。若按"云端没有 → 删本地"处理，
    // 会把用户所有历史会话一次性清空。这里反过来做：以本地为准反向建档。
    if (remote.isEmpty) {
      final toPush = <ChatSession>[];
      for (final s in storage.getAllSessions()) {
        if (pendingDeleteIds.contains(s.id)) continue;
        // 这一轮没有权威依据，本地会话一律不许删
        touchedOut?.add(s.id);
        if (!s.isSynced) {
          s.isSynced = true;
          await storage.saveSession(s);
        }
        toPush.add(s);
      }
      if (toPush.isNotEmpty) {
        await pushSessions(userId: userId, sessions: toPush, clientSessionId: clientSessionId);
      }
      return false;
    }

    final remoteById = <String, ChatSession>{for (final s in remote) s.id: s};
    SyncDebug.log(
      '会话合并: 云端=${remote.length} 条, 本地=${storage.getAllSessions().length} 条',
    );

    // 1) 云端有、本地没有 → 直接建出来（**空会话就是在这一步出现的**）
    for (final r in remote) {
      if (pendingDeleteIds.contains(r.id)) {
        SyncDebug.log('会话合并: 跳过「${r.title}」（在待删队列）');
        continue;
      }
      if (storage.hasSession(r.id)) continue;
      r.isSynced = true;
      await storage.saveSession(r);
      touchedOut?.add(r.id);
      changed = true;
      SyncDebug.log('会话合并: ★新建「${r.title}」id=${r.id}');
    }

    // 2) 逐条对齐本地已有会话
    for (final l in storage.getAllSessions()) {
      if (pendingDeleteIds.contains(l.id)) continue;
      final r = remoteById[l.id];
      if (r == null) {
        // 2026-12-27：DSH 镜像会话（dsh:<sid>）的目录以电脑端 DSH 为唯一真相，**不反向补传**。
        // 本地有、云端目录没有，只可能是：DSH 那边还是空白草稿（不进目录）或已被删（中继发过
        // session_deleted，本机可能没收到）；把本地这条推回云端目录只会让空草稿/已删会话复活。
        // 真正有内容的 DSH 会话在桥接目录同步里必然出现，下一轮就会走到下面的对齐分支。
        if (AgentBackends.isAgentSession(l.id)) {
          continue;
        }
        // ⚠️「云端会话表里没有」**绝不能**当作"已被删除"。
        //
        // 会话是用户资产，删错的代价远大于留一个空壳：
        //   · 真正被删的会话，由 delete-session 的推送广播 / 本地待删队列处理；
        //   · 漏掉那一次广播，最坏结果是本地多留一个空会话（点进去空的，删掉即可）；
        //   · 而误判一次，就是**整段对话连同所有消息一起消失**，且无法恢复。
        //
        // 2026-10-22 01:0x 实测踩过：桌面 App 本地只有 2 个会话（它几乎没在用），
        // 手机有 7 个以上。手机装上新包后第一次同步，就把自己那 5 个"云端没有"的
        // 会话级联删掉了。根因就是这里拿"云端缺席"去推断"已被删除"。
        //
        // 现在一律反向补传：以本地为准，把它（连同消息）推上去。
        final msgs = storage.getMessagesForSession(l.id);
        if (msgs.isNotEmpty) {
          await pushMessages(userId: userId, messages: msgs, clientSessionId: clientSessionId);
        }
        l.isSynced = true;
        await storage.saveSession(l);
        await pushSessions(userId: userId, sessions: [l], clientSessionId: clientSessionId);
        touchedOut?.add(l.id);
        continue;
      }
      if (AgentBackends.isAgentSession(l.id)) {
        // DSH 目录是 dsh: 会话的唯一真相：标题（含 DSH 自动生成的标题）、工作区、归档状态
        // 一律跟云端目录对齐，不按 updatedAt 比大小 —— 手机乐观改名/新建时本地时间可能更新，
        // 但最终仍要以电脑端 DSH 的目录为准。归档状态改了不会动会话的 updatedAt，所以也不能只按「谁更新」。
        var touched = false;
        if (l.title != r.title) {
          l.title = r.title;
          touched = true;
        }
        if ((l.workspace ?? '') != (r.workspace ?? '')) {
          l.workspace = r.workspace;
          touched = true;
        }
        if (l.archived != r.archived) {
          l.archived = r.archived;
          touched = true;
        }
        if (!l.isSynced) {
          l.isSynced = true;
          touched = true;
        }
        if (r.updatedAt.isAfter(l.updatedAt)) {
          l.updatedAt = r.updatedAt;
          touched = true;
        }
        if (touched) {
          await storage.saveSession(l);
          touchedOut?.add(l.id);
          changed = true;
        }
        continue;
      }
      // 两边都有：按 updatedAt 取新（"最后写入者赢"），
      // 否则拿着旧本地副本回推会把另一台设备刚改的标题盖回去。
      if (!l.isSynced || r.updatedAt.isAfter(l.updatedAt)) {
        l.title = r.title;
        l.updatedAt = r.updatedAt;
        l.summary = r.summary;
        l.lastSummarizedIndex = r.lastSummarizedIndex;
        if (r.model != null && r.model!.isNotEmpty) l.model = r.model;
        if (r.workspace != null && r.workspace!.isNotEmpty) l.workspace = r.workspace;
        l.archived = r.archived;
        l.isSynced = true;
        await storage.saveSession(l);
        touchedOut?.add(l.id);
        changed = true;
      }
    }

    return changed;
  }

  /// 从云端拉取用户设置配置
  Future<AppSettings?> pullSettings({
    required String userId,
    String? clientSessionId,
  }) async {
    final cleanUserId = userId.trim();
    if (cleanUserId.isEmpty || cleanUserId == 'guest' || cleanUserId == 'default_user') {
      return null;
    }
    try {
      final url = '$serverBaseUrl/api/settings/$cleanUserId';
      final response = await _dio.get(
        url,
        options: _createOptions(userId: cleanUserId, clientSessionId: clientSessionId),
      );
      if (response.statusCode == 200 && response.data is Map) {
        final data = response.data as Map;
        if (data.isNotEmpty && data['apiEndpoints'] != null) {
          return AppSettings.fromMap(data);
        }
      }
    } catch (e) {
      _checkAndTriggerForceLogout(e);
      debugPrint('[SyncService] Pull settings error: $e');
    }
    return null;
  }

  /// 推送用户设置配置至云端持久化存储
  Future<bool> pushSettings({
    required String userId,
    required AppSettings settings,
    String? clientSessionId,
    /// 只推这些字段（字段级增量）。为空时推整份。
    ///
    /// 为什么需要：设置是 55 个字段整份推的，改一个开关也会把其余 54 个旧值
    /// 一起推上去 —— 两端同时改会互相覆盖（A 刚调好字体，B 改个头像整份推上去，
    /// 字体又变回去）。改成只发变化的字段后，服务端 `{ ...old, ...new }` 合并
    /// 会自动保留没推的那些，冲突面从"整份"缩到"同一个字段"。
    ///
    /// 清空照样能传：值从有变成空，指纹变了就会把空值推上去。
    Map<String, dynamic>? deltaPayload,
  }) async {
    final cleanUserId = userId.trim();
    if (cleanUserId.isEmpty || cleanUserId == 'guest' || cleanUserId == 'default_user') {
      return false;
    }
    try {
      final url = '$serverBaseUrl/api/settings/$cleanUserId';
      final payload = deltaPayload ?? settings.toCloudMap();
      if (payload.isEmpty) {
        // 一个字段都没变：这次推送没有意义，直接算成功（不消耗一次网络往返）。
        return true;
      }
      final response = await _dio.post(
        url,
        data: payload,
        options: _createOptions(userId: cleanUserId, clientSessionId: clientSessionId),
      );
      if (response.statusCode != 200) return false;
      // 把服务端生成的版本号写回传进来的这个对象（引用传递，调用方随后 _save 即可落盘）。
      //
      // 为什么必须回写：拉取时判断「该不该用云端覆盖本地」靠的就是这个值比大小。
      // 推送完不更新它，本地版本会永远小于云端 → 每次拉取都判「云端更新」→
      // 整份覆盖一次（虽然内容一样，但会把本地正在编辑的状态冲掉）。
      final data = response.data;
      if (data is Map) {
        final payload = data['data'];
        if (payload is Map) {
          final v = payload['settingsUpdatedAt'];
          if (v is num) settings.settingsUpdatedAt = v.toInt();
        }
      }
      return true;
    } catch (e) {
      _checkAndTriggerForceLogout(e);
      debugPrint('[SyncService] Push settings error: $e');
      return false;
    }
  }

  // 2026-12-20：acquireSettingsLock / releaseSettingsLock / isSettingsLockedByOther
  // 已随设置编辑锁一起删除（原来靠服务端 90 秒 TTL 的「一台设备编辑、另一台只读」）。
  // 现在靠字段级增量推送 + 本地未推送改动不被云端覆盖来保证两端不互相盖。

  /// 请求服务器后台托管异步生成，确保 App 强杀/切后台后服务器继续完成回复落盘
  Future<void> requestServerBackgroundGeneration({
    required String userId,
    required String assistantMessageId,
    required List<ChatMessage> messages,
    required Map<String, dynamic> settings,
    String? clientSessionId,
  }) async {
    final cleanUserId = userId.trim();
    if (cleanUserId.isEmpty || assistantMessageId.isEmpty) return;

    try {
      final url = '$serverBaseUrl/api/chat/generate';
      await _dio.post(
        url,
        data: {
          'userId': cleanUserId,
          'assistantMessageId': assistantMessageId,
          'messages': messages.map((m) => m.toMap()).toList(),
          'settings': settings,
        },
        options: _createOptions(userId: cleanUserId, clientSessionId: clientSessionId),
      );
    } catch (e) {
      _checkAndTriggerForceLogout(e);
      debugPrint('[SyncService] Server background gen request: $e');
    }
  }

  /// 实时静默删除云端单条消息。
  ///
  /// @returns 是否**真的删掉了**（服务端确认 2xx）。调用方必须据此决定本地要不要删 ——
  ///   以前这里吞掉异常、调用方照样删本地，于是"服务器没开时删的那条"在下次同步
  ///   又被当成新消息拉回来（复活）。宁可当场告诉用户"删除失败"，也不要假成功。
  Future<bool> deleteMessage({
    required String userId,
    required String messageId,
    String? clientSessionId,
  }) async {
    final cleanUserId = userId.trim();
    final cleanMessageId = messageId.trim();
    if (cleanUserId.isEmpty || cleanMessageId.isEmpty) return false;
    final localMsg = StorageService.instance.getMessageById(cleanMessageId);
    if (localMsg != null && isFileTransferSessionId(localMsg.sessionId)) {
      return false;
    }

    try {
      final url = '$serverBaseUrl/api/delete-message';
      final resp = await _dio.post(
        url,
        data: {
          'userId': cleanUserId,
          'messageId': cleanMessageId,
        },
        options: _createOptions(userId: cleanUserId, clientSessionId: clientSessionId),
      );
      final ok = resp.statusCode != null && resp.statusCode! >= 200 && resp.statusCode! < 300;
      if (!ok) {
        debugPrint('[SyncService] Delete message failed: HTTP ${resp.statusCode}');
      }
      return ok;
    } catch (e) {
      _checkAndTriggerForceLogout(e);
      debugPrint('[SyncService] Delete message failed（服务器不可达，本地不删）: $e');
      return false;
    }
  }

  /// 实时静默删除云端会话。
  ///
  /// **返回是否删成功。** 调用方必须按这个结果决定本地动不动 —— 删不掉就不删。
  ///
  /// 不再"失败就排进待重发队列"：既然规则是**离线时禁止删除**，就不该存在
  /// "离线的删除"这种东西。排队的删除指令会在上线后补发，而到那时本地早已
  /// 没有这条会话、用户当时想删的东西也可能早就不是同一件事了（2026-10-22 的
  /// 误删事故就是这条链路上的推论）。
  Future<bool> deleteSession({
    required String userId,
    required String sessionId,
    String? clientSessionId,
  }) async {
    final cleanUserId = userId.trim();
    final cleanSessionId = sessionId.trim();
    if (cleanUserId.isEmpty || cleanSessionId.isEmpty) return false;
    if (isFileTransferSessionId(cleanSessionId)) return false;

    try {
      final url = '$serverBaseUrl/api/delete-session';
      final resp = await _dio.post(
        url,
        data: {
          'userId': cleanUserId,
          'sessionId': cleanSessionId,
        },
        options: _createOptions(userId: cleanUserId, clientSessionId: clientSessionId),
      );
      if (resp.statusCode == 200) {
        await StorageService.instance.removePendingDeleteSessionId(cleanSessionId);
        return true;
      }
      return false;
    } catch (e) {
      _checkAndTriggerForceLogout(e);
      debugPrint('[SyncService] 删除会话失败（本地将保持不动）: $e');
      return false;
    }
  }

  /// 补发离线期间积压的会话删除指令
  Future<void> flushPendingDeletions({
    required String userId,
    String? clientSessionId,
  }) async {
    final cleanUserId = userId.trim();
    if (cleanUserId.isEmpty) return;
    final storage = StorageService.instance;
    final pendingIds = storage.getPendingDeleteSessionIds();
    if (pendingIds.isEmpty) return;

    for (final sessionId in List<String>.from(pendingIds)) {
      if (isFileTransferSessionId(sessionId)) continue;
      try {
        final url = '$serverBaseUrl/api/delete-session';
        final resp = await _dio.post(
          url,
          data: {
            'userId': cleanUserId,
            'sessionId': sessionId,
          },
          options: _createOptions(userId: cleanUserId, clientSessionId: clientSessionId),
        );
        if (resp.statusCode == 200) {
          await storage.removePendingDeleteSessionId(sessionId);
        }
      } catch (e) {
        debugPrint('[SyncService] Retry flush pending deletion failed for $sessionId: $e');
        break; // 仍无法连接服务器时暂停后续循环
      }
    }
  }

  /// 检查特定 Token 的本地 Agent 在线状态
  ///
  /// [userId] 为当前登录账号，服务端据此校验该 Token 是否属于本账号（防越权）。
  Future<bool> checkAgentStatus(String token, {String userId = ''}) async {
    final cleanToken = token.trim();
    if (cleanToken.isEmpty) return false;
    try {
      final url = '$serverBaseUrl/api/agent/status'
          '?token=${Uri.encodeComponent(cleanToken)}'
          '&userId=${Uri.encodeComponent(userId.trim())}';
      final resp = await _dio.get(url);
      if (resp.statusCode == 200 && resp.data is Map) {
        return resp.data['online'] == true;
      }
    } catch (_) {}
    return false;
  }

  /// 下发桥接控制指令（start / stop / restart）给该账号的**电脑端** App 执行。
  ///
  /// 手机无法直接启动电脑上的脚本，因此指令先排到服务端，电脑端 App 在
  /// 会话轮询（≤4 秒）中取走并在本机执行。
  /// 服务端按账号级互斥：已有设备在切换状态时返回 409（[BridgeCommandResult.busy]）。
  Future<BridgeCommandResult> sendBridgeCommand({
    required String userId,
    required String command,
    /// ⚠️ 2026-11-18：`/api/agent/bridge-command` 要过 `verifyUserIdentity`。
    /// 这个方法原本 `_dio.post` 不传 options —— **不带身份头** → 服务端 403
    /// → 被 `catch` 兜成 `failed` → 界面显示
    /// 「指令发送失败：请确认电脑端已安装并打开 LxAI 应用，且已登录同一账号」。
    /// 那句文案把原因指错了方向，所以待办 #15 从 10-23 一直挂到现在都没查出真因。
    required String clientSessionId,
  }) async {
    final cleanUserId = userId.trim();
    if (cleanUserId.isEmpty || cleanUserId == 'guest') return BridgeCommandResult.failed;
    try {
      final resp = await _dio.post(
        '$serverBaseUrl/api/agent/bridge-command',
        data: {
          'userId': cleanUserId,
          'command': command,
          'device': AppSettings.currentDeviceType,
        },
        options: _createOptions(userId: cleanUserId, clientSessionId: clientSessionId),
      );
      final ok = resp.statusCode == 200 && (resp.data is Map) && resp.data['success'] == true;
      return ok ? BridgeCommandResult.ok : BridgeCommandResult.failed;
    } on DioException catch (e) {
      if (e.response?.statusCode == 409) {
        debugPrint('[SyncService] 桥接状态切换中，服务端拒绝了本次指令');
        return BridgeCommandResult.busy;
      }
      debugPrint('[SyncService] sendBridgeCommand error: $e');
      return BridgeCommandResult.failed;
    } catch (e) {
      debugPrint('[SyncService] sendBridgeCommand error: $e');
      return BridgeCommandResult.failed;
    }
  }

  /// 电脑端**本地**启停前登记一次「切换中」，让手机端也同步置灰按钮。
  ///
  /// 本地启停不走指令队列，若不登记，手机在状态回传前仍能下发相反指令。
  /// 账号已有切换在进行时返回 [BridgeCommandResult.busy]，调用方应放弃本次操作。
  Future<BridgeCommandResult> beginBridgeTransition({
    required String userId,
    required String command,
    /// ⚠️ 2026-11-18：服务端 `/api/agent/bridge-transition` 现在要过
    /// `verifyUserIdentity`（安全审计 #42 ⑫）。这个方法原本 `_dio.post` 没带
    /// `options`，也就是**不带身份头** —— 守卫上线后每次都 403，症状是
    /// 「桥接启动/停止按钮点了没反应、或者一直灰着」。
    required String clientSessionId,
  }) async {
    final cleanUserId = userId.trim();
    if (cleanUserId.isEmpty || cleanUserId == 'guest') return BridgeCommandResult.failed;
    try {
      final resp = await _dio.post(
        '$serverBaseUrl/api/agent/bridge-transition',
        data: {
          'userId': cleanUserId,
          'command': command,
          'device': AppSettings.currentDeviceType,
        },
        options: _createOptions(userId: cleanUserId, clientSessionId: clientSessionId),
      );
      final ok = resp.statusCode == 200 && (resp.data is Map) && resp.data['success'] == true;
      return ok ? BridgeCommandResult.ok : BridgeCommandResult.failed;
    } on DioException catch (e) {
      if (e.response?.statusCode == 409) return BridgeCommandResult.busy;
      debugPrint('[SyncService] beginBridgeTransition error: $e');
      return BridgeCommandResult.failed;
    } catch (e) {
      debugPrint('[SyncService] beginBridgeTransition error: $e');
      return BridgeCommandResult.failed;
    }
  }

  /// 撤销「状态切换中」标记（本地启停失败时用，避免两端按钮白等 20 秒兜底）。
  Future<void> cancelBridgeTransition({
    required String userId,
    /// 同 beginBridgeTransition：撤销路径也要过身份校验（⑫）。
    required String clientSessionId,
  }) async {
    final cleanUserId = userId.trim();
    if (cleanUserId.isEmpty || cleanUserId == 'guest') return;
    try {
      await _dio.post(
        '$serverBaseUrl/api/agent/bridge-transition/cancel',
        data: {'userId': cleanUserId, 'device': AppSettings.currentDeviceType},
        options: _createOptions(userId: cleanUserId, clientSessionId: clientSessionId),
      );
    } catch (e) {
      debugPrint('[SyncService] cancelBridgeTransition error: $e');
    }
  }

  /// 立即把「权限预设 / 思考深度」下发到电脑端当前会话（不必等下一轮对话）。
  ///
  /// [kind] 为 'permission' 或 'model'。返回 (是否成功, 失败原因)。
  /// 电脑端插件版本过旧、桥接离线、预设名不合法等都会以失败原因返回，
  /// 不再"看着像生效其实没变"。
  Future<({bool ok, String message})> applyAgentSessionOption({
    required String token,
    required String userId,
    required String kind,
    required String sessionId,
    String permission = '',
    String reasoningEffort = '',
    String model = '',
    String harnessUrl = '',
  }) async {
    final cleanToken = token.trim();
    if (cleanToken.isEmpty) return (ok: false, message: '缺少配对 Token');
    // E2E（§8 #12/#13）：会话选项也是一条 App→桥接 指令，必须带签名信封。
    final cmd = <String, dynamic>{
      'type': kind == 'permission' ? 'apply_session_permission' : 'apply_session_model',
      'sessionId': _e2eRawSessionId(sessionId, AgentBackends.dsh),
      if (kind == 'permission') 'permission': permission.trim(),
      if (kind == 'model') ...<String, dynamic>{
        'model': model.trim(),
        'reasoningEffort': reasoningEffort.trim(),
      },
      if (harnessUrl.trim().isNotEmpty) 'harnessUrl': harnessUrl.trim(),
    };
    E2eSignedCommand signed;
    try {
      signed = await E2eService.instance.signCommand(cmd);
    } on E2eException catch (e) {
      debugPrint('[SyncService] applyAgentSessionOption($kind) 签名失败: ${e.code} ${e.message}');
      return (ok: false, message: e.message);
    } catch (e) {
      debugPrint('[SyncService] applyAgentSessionOption($kind) 签名异常: $e');
      return (ok: false, message: '指令签名失败：$e');
    }
    try {
      final resp = await _dio.post(
        '$serverBaseUrl/api/agent/session-option',
        data: {
          'token': cleanToken,
          'userId': userId.trim(),
          'kind': kind,
          'sessionId': sessionId.trim(),
          if (permission.isNotEmpty) 'permission': permission,
          if (reasoningEffort.isNotEmpty) 'reasoningEffort': reasoningEffort,
          if (model.isNotEmpty) 'model': model,
          if (harnessUrl.isNotEmpty) 'harnessUrl': harnessUrl,
          'e2e': signed.envelope,
        },
      );
      if (resp.statusCode == 200) {
        // E2E（§10.4）：只采信验签通过的 bridgeMsg，不用顶层未签名字段。
        final outcome = await E2eService.instance.verifyHttpBridgeResult(resp.data, signed.cmdId);
        if (!outcome.verified) {
          final msg = outcome.hasBridgeMsg
              ? outcome.error
              : '电脑端响应缺少签名（bridgeMsg），已拒绝采信';
          return (ok: false, message: msg.isEmpty ? '电脑端返回结果验签失败，已拒绝采信' : msg);
        }
        final body = outcome.body!;
        final raw = body['message']?.toString() ?? '';
        if (body['success'] != true) {
          return (ok: false, message: raw.isNotEmpty ? raw : '切换失败');
        }
        // 关键：不能只看 HTTP 成功。插件历史上出现过"排了一条命令就回 applied:true"
        // 的假成功（宿主根本不把排队文本当命令），所以这里解析真实回执，
        // applied:false 一律按失败报给用户，并把"当前实际值"带出来。
        if (kind == 'permission' && raw.contains('"applied"')) {
          try {
            final decoded = jsonDecode(raw);
            if (decoded is Map && decoded['applied'] == false) {
              final current = decoded['current']?.toString() ?? '';
              return (
                ok: false,
                message: current.isEmpty
                    ? '电脑端没有应用这个权限预设（宿主回执 applied:false）'
                    : '电脑端没有应用：它当前实际是「$current」',
              );
            }
          } catch (_) {
            // 解析不了就当成功（老版本插件返回的是别的形状）
          }
        }
        return (ok: true, message: raw);
      }
      return (ok: false, message: resp.data is Map ? (resp.data['error']?.toString() ?? '切换失败') : '切换失败');
    } on DioException catch (e) {
      // 以前只在 data 已经是 Map 时才去取 error 字段，取不到就直接退回 Dio 的
      // 默认模板文案（“This exception was thrown because...”），那段话对用户
      // 毫无信息量，还会把服务器真实返回的 error 原因盖掉。
      // 这里补一步：data 若是字符串，先尝试当 JSON 解一次，解不出来才认输。
      final data = e.response?.data;
      final statusCode = e.response?.statusCode;
      final fallback = statusCode != null
          ? 'HTTP $statusCode（服务器没有返回可读的错误信息，可能是中继重启或反代网关拦截，不是本地插件的业务报错）'
          : (e.message ?? '网络异常');
      final msg = await _e2eErrorText(data, signed.cmdId, fallback: fallback);
      debugPrint('[SyncService] applyAgentSessionOption($kind) 失败: $msg (status=$statusCode, raw=$data)');
      return (ok: false, message: msg);
    } catch (e) {
      debugPrint('[SyncService] applyAgentSessionOption($kind) 异常: $e');
      return (ok: false, message: '$e');
    }
  }

  /// 获取电脑端真实可用的权限预设列表（插件提供，取不到则返回空）。
  Future<List<Map<String, dynamic>>> fetchPermissionPresets({
    required String token,
    String userId = '',
  }) async {
    final cleanToken = token.trim();
    if (cleanToken.isEmpty) return const [];
    try {
      final resp = await _dio.get(
        '$serverBaseUrl/api/agent/permission-presets'
        '?token=${Uri.encodeComponent(cleanToken)}'
        '&userId=${Uri.encodeComponent(userId.trim())}',
      );
      final presets = (resp.data is Map) ? resp.data['presets'] : null;
      if (presets is List) {
        return presets.whereType<Map>().map((e) => Map<String, dynamic>.from(e)).toList();
      }
    } catch (e) {
      debugPrint('[SyncService] fetchPermissionPresets error: $e');
    }
    return const [];
  }

  /// 回报一次本地操作的审批决定（allow / deny）。
  ///
  /// 宿主在本地执行敏感操作前会挂起等用户拍板；App 通过 SSE 收到请求，
  /// 用户点完按钮后走这里把决定送回去。
  Future<bool> approveAgentTask({
    required String token,
    required String approvalId,
    required String action,
    String taskId = '',
    String userId = '',
  }) async {
    final cleanToken = token.trim();
    if (cleanToken.isEmpty || approvalId.isEmpty) return false;
    // E2E（§8 #3）：agent_approve 是驱动 DSH 的指令，必须带签名信封。
    final cmd = <String, dynamic>{
      'type': 'agent_approve',
      'approvalId': approvalId,
      'action': action.isEmpty ? 'allow' : action,
      if (taskId.isNotEmpty) 'taskId': taskId,
    };
    E2eSignedCommand signed;
    try {
      signed = await E2eService.instance.signCommand(cmd);
    } on E2eException catch (e) {
      debugPrint('[SyncService] approveAgentTask 签名失败: ${e.code} ${e.message}');
      return false;
    } catch (e) {
      debugPrint('[SyncService] approveAgentTask 签名异常: $e');
      return false;
    }
    try {
      final resp = await _dio.post(
        '$serverBaseUrl/api/agent/approve',
        data: {
          'token': cleanToken,
          'approvalId': approvalId,
          'action': action,
          if (taskId.isNotEmpty) 'taskId': taskId,
          if (userId.isNotEmpty) 'userId': userId,
          'e2e': signed.envelope,
        },
      );
      return resp.statusCode == 200;
    } on DioException catch (e) {
      final msg = await _e2eErrorText(e.response?.data, signed.cmdId, fallback: '审批提交失败');
      debugPrint('[SyncService] approveAgentTask 被拒绝: $msg (status=${e.response?.statusCode})');
      return false;
    } catch (e) {
      debugPrint('[SyncService] approveAgentTask error: $e');
      return false;
    }
  }

  /// 补拉挂起中的选择框（宿主的 ask_user_question）。
  ///
  /// 推送通道断线期间挂起的选择框不会丢：App 启动、重连、推送通道刚连上时
  /// 都调一次，把还没答的补出来（服务端按 questionId 存了一份，10 分钟过期）。
  Future<List<Map<String, dynamic>>> fetchPendingQuestions({
    String token = '',
    String userId = '',
    String clientSessionId = '',
  }) async {
    try {
      final resp = await _dio.get(
        '$serverBaseUrl/api/agent/pending-questions',
        queryParameters: {
          if (token.trim().isNotEmpty) 'token': token.trim(),
          if (userId.trim().isNotEmpty) 'userId': userId.trim(),
        },
        // 服务端已对这两个接口加身份校验（原先"参数为空就返回所有人的待办"）。
        // userId 既是查询条件也是身份声明，二者必须一致。
        options: _createOptions(userId: userId, clientSessionId: clientSessionId),
      );
      if (resp.statusCode == 200 && resp.data is Map) {
        final list = (resp.data as Map)['questions'];
        if (list is List) {
          return list.whereType<Map>().map((e) => Map<String, dynamic>.from(e)).toList();
        }
      }
    } catch (e) {
      debugPrint('[SyncService] fetchPendingQuestions error: $e');
    }
    return const [];
  }

  /// 补拉挂起中的审批（含文件沙箱越权升级这类不依赖任务的授权请求）。
  ///
  /// 与选择框同理：审批原先只在"手机发起那一轮的 SSE 流"里出现，断线、切后台、
  /// 或审批由电脑网页端/后台触发时就永远看不到。服务端按 approvalId 存了一份，
  /// App 启动、重连、回到前台都补拉一次。
  Future<List<Map<String, dynamic>>> fetchPendingApprovals({
    String token = '',
    String userId = '',
    String clientSessionId = '',
  }) async {
    try {
      final resp = await _dio.get(
        '$serverBaseUrl/api/agent/pending-approvals',
        queryParameters: {
          if (token.trim().isNotEmpty) 'token': token.trim(),
          if (userId.trim().isNotEmpty) 'userId': userId.trim(),
        },
        // 同 fetchPendingQuestions：服务端要身份校验，别漏了这两个头。
        options: _createOptions(userId: userId, clientSessionId: clientSessionId),
      );
      if (resp.statusCode == 200 && resp.data is Map) {
        final list = (resp.data as Map)['approvals'];
        if (list is List) {
          return list.whereType<Map>().map((e) => Map<String, dynamic>.from(e)).toList();
        }
      }
    } catch (e) {
      debugPrint('[SyncService] fetchPendingApprovals error: $e');
    }
    return const [];
  }

  /// 答复一个选择框；decline=true 表示「在电脑上回答」（交回电脑端网页弹窗）。
  Future<bool> answerAgentQuestion({
    required String token,
    required String questionId,
    List<Map<String, dynamic>> answers = const [],
    bool decline = false,
    String userId = '',
  }) async {
    final cleanToken = token.trim();
    if (cleanToken.isEmpty || questionId.isEmpty) return false;
    // E2E（§8 #4）：decline=true → decline_question（answers 为空数组）。
    final cmd = <String, dynamic>{
      'type': decline ? 'decline_question' : 'answer_question',
      'questionId': questionId,
      'answers': decline ? <dynamic>[] : answers,
    };
    E2eSignedCommand signed;
    try {
      signed = await E2eService.instance.signCommand(cmd);
    } on E2eException catch (e) {
      debugPrint('[SyncService] answerAgentQuestion 签名失败: ${e.code} ${e.message}');
      return false;
    } catch (e) {
      debugPrint('[SyncService] answerAgentQuestion 签名异常: $e');
      return false;
    }
    try {
      final resp = await _dio.post(
        '$serverBaseUrl/api/agent/answer-question',
        data: {
          'token': cleanToken,
          'questionId': questionId,
          'answers': answers,
          'decline': decline,
          if (userId.isNotEmpty) 'userId': userId,
          'e2e': signed.envelope,
        },
      );
      return resp.statusCode == 200;
    } on DioException catch (e) {
      final msg = await _e2eErrorText(e.response?.data, signed.cmdId, fallback: '选择框答复提交失败');
      debugPrint('[SyncService] answerAgentQuestion 被拒绝: $msg (status=${e.response?.statusCode})');
      return false;
    } catch (e) {
      debugPrint('[SyncService] answerAgentQuestion error: $e');
      return false;
    }
  }

  /// 打断/停止服务端正在进行的这一轮生成。
  ///
  /// 插话发送与「停止生成」都调用它。以前 App 只断开自己的 SSE，服务端那一轮
  /// 照跑不误（本地宿主也继续执行），跑完的结果过一会儿又同步回来 ——
  /// 这就是"点了停止，答案还诈尸"的原因。
  /// 通知服务端中止当前这一轮生成（含电脑上正在跑的宿主任务）。
  ///
  /// ## ⚠️ 必须带身份头，否则服务端直接 403
  ///
  /// `/api/chat/cancel` 自 2026-11-17（审计 #42 ㉕）起要过 `verifyUserIdentity` ——
  /// 原因写在服务端那段注释里：原来只校验「userId 非空」，而 userId 是公开可猜的，
  /// 于是**任何知道别人账号名的人都能把对方正在生成的那一轮掐掉**，
  /// 一个零成本的 DoS，症状还是「AI 突然不回了」，完全看不出是被人打断的。
  ///
  /// 缺 `x-client-session-id` 时服务端回 **403 `SESSION_ID_REQUIRED`**，
  /// 表现就是「点停止没反应、答案还在长」。
  ///
  /// ⚠️ 服务端那处注释曾写着「App 侧走 `_dio`，**拦截器**统一带头」——
  /// **这句是错的**：`_dio` 只有 `BaseOptions`（三个超时），没有任何拦截器。
  /// 所以这里必须显式传 `_createOptions(...)`。2026-12-01 复查时发现并补上。
  Future<bool> cancelServerGeneration({
    required String userId,
    String assistantMessageId = '',
    String sessionId = '',
    String clientSessionId = '',
  }) async {
    final cleanUserId = userId.trim();
    if (cleanUserId.isEmpty || cleanUserId == 'guest') return false;
    // E2E（§8 #2）：正在跑本地 Agent 任务时 /api/chat/cancel 会向桥接下发 cancel_task。
    // 已配对就带签名信封；普通模式没有本地 Agent 任务时中继不校验 e2e，不影响取消。
    Map<String, dynamic>? e2eEnvelope;
    String e2eCmdId = '';
    try {
      await E2eService.instance.ensureLoaded();
      if (E2eService.instance.isPaired) {
        final signed = await E2eService.instance.signCommand(<String, dynamic>{
          'type': 'cancel_task',
          if (assistantMessageId.isNotEmpty) 'assistantMessageId': assistantMessageId,
        });
        e2eEnvelope = signed.envelope;
        e2eCmdId = signed.cmdId;
      }
    } catch (e) {
      debugPrint('[SyncService] cancelServerGeneration 签名失败（将不带 e2e 发送）: $e');
    }
    try {
      final resp = await _dio.post(
        '$serverBaseUrl/api/chat/cancel',
        data: {
          'userId': cleanUserId,
          if (assistantMessageId.isNotEmpty) 'assistantMessageId': assistantMessageId,
          if (sessionId.isNotEmpty) 'sessionId': sessionId,
          if (e2eEnvelope != null) 'e2e': e2eEnvelope,
        },
        options: _createOptions(userId: cleanUserId, clientSessionId: clientSessionId),
      );
      if (resp.statusCode != 200) {
        // 不静默吞掉：这条失败意味着「用户点了停止但服务端还在跑」，
        // 过一会儿答案会诈尸回来，最容易被误判成"AI 自己又说话了"。
        debugPrint('[SyncService] cancelServerGeneration 被拒绝: HTTP ${resp.statusCode} ${resp.data}');
      }
      return resp.statusCode == 200;
    } on DioException catch (e) {
      final msg = await _e2eErrorText(e.response?.data, e2eCmdId, fallback: '取消失败');
      debugPrint('[SyncService] cancelServerGeneration 被拒绝: $msg (status=${e.response?.statusCode})');
      return false;
    } catch (e) {
      debugPrint('[SyncService] cancelServerGeneration error: $e');
      return false;
    }
  }

  /// 换发 Agent 配对 Token（服务端为唯一真源）。
  ///
  /// "重新生成"必须调用它而不是本地随机：服务端会生成新 token、踢掉旧连接，
  /// 并广播给该用户所有设备，保证手机与电脑始终使用同一枚 token。
  /// 成功返回新 token，失败返回 null。
  ///
  /// ## ⚠️ 必须带身份头 —— 这是**换发凭证**，最敏感的一类操作
  ///
  /// `/api/agent/rotate-token` 自 2026-11-17（审计 #42 ②）起要过 `verifyUserIdentity`。
  /// 服务端那段注释记着原实现的问题：只校验「这个账号存在」，而账号名是公开可猜的，
  /// 于是任何人发一个 `{userId:"123"}` 就能**把别人电脑的桥接 Token 换掉、把对方踢下线**。
  ///
  /// 缺 `x-client-session-id` → **403 `SESSION_ID_REQUIRED`**，
  /// 表现是「点重新生成 Token 没反应 / 桥接再也连不上」。
  ///
  /// ⚠️ 服务端注释里「App 侧 `_dio` 有拦截器带头」是错的假设，`_dio` 没有拦截器，
  /// 必须显式 `_createOptions(...)`。2026-12-01 复查时发现并补上。
  Future<String?> rotateAgentToken({
    required String userId,
    String oldToken = '',
    String clientSessionId = '',
  }) async {
    final cleanUserId = userId.trim();
    if (cleanUserId.isEmpty || cleanUserId == 'guest') return null;
    try {
      final resp = await _dio.post(
        '$serverBaseUrl/api/agent/rotate-token',
        data: {
          'userId': cleanUserId,
          'oldToken': oldToken.trim(),
          'device': AppSettings.currentDeviceType,
        },
        options: _createOptions(userId: cleanUserId, clientSessionId: clientSessionId),
      );
      if (resp.statusCode == 200 && resp.data is Map) {
        final token = resp.data['token']?.toString().trim();
        if (token != null && token.isNotEmpty) return token;
      } else {
        // 不静默吞：失败时用户会以为"重置成功了但桥接还是连不上"，查不出方向。
        debugPrint('[SyncService] rotateAgentToken 被拒绝: HTTP ${resp.statusCode} ${resp.data}');
      }
    } catch (e) {
      debugPrint('[SyncService] rotateAgentToken error: $e');
    }
    return null;
  }

  /// 获取本地 Agent 的工作区列表及活动会话列表
  ///
  /// [userId] 为当前登录账号，服务端据此校验该 Token 是否属于本账号（防越权）。
  Future<Map<String, dynamic>> getAgentSessions(String token, {String userId = ''}) async {
    final cleanToken = token.trim();
    try {
      final url = '$serverBaseUrl/api/agent/sessions'
          '?token=${Uri.encodeComponent(cleanToken)}'
          '&userId=${Uri.encodeComponent(userId.trim())}';
      final resp = await _dio.get(url);
      if (resp.statusCode == 200 && resp.data is Map) {
        return {
          // ok=这次请求本身成功了（区别于"服务端明确说电脑端不在线"）。
          // 以前把任何异常都压成 online:false，于是一次网络抖动就会让界面
          // 显示"桥接不在线"，还弹出误导性的"请确认电脑端桥接在线"。
          'ok': true,
          'online': resp.data['online'] == true,
          'error': resp.data['error']?.toString() ?? '',
          // 不再用假值兜底：服务端返回空即代表未取到真实工作区
          'workspaces': List<String>.from(resp.data['workspaces'] ?? const []),
          'sessions': resp.data['sessions'] as List? ?? [],
          'models': resp.data['models'] as List? ?? [],
          'clientName': resp.data['clientName']?.toString() ?? 'LxAI-Bridge-Local',
        };
      }
      return {
        'ok': false,
        'online': false,
        'error': '中继返回 HTTP ${resp.statusCode}',
        'workspaces': <String>[],
        'sessions': <dynamic>[],
        'models': <dynamic>[],
        'clientName': 'LxAI-Bridge-Local',
      };
    } catch (e) {
      debugPrint('[SyncService] getAgentSessions error: $e');
    }
    return {
      'ok': false,
      'online': false,
      'error': '没连上中继（网络/服务器暂时不可达）',
      // 取不到就返回空：界面显示空白框，绝不编一个 'deepseek-agent' 出来
      'workspaces': <String>[],
      'sessions': <dynamic>[],
      'models': <dynamic>[],
      'clientName': 'LxAI-Bridge-Local',
    };
  }

  /// 请求电脑端在本地宿主中新建一个会话，成功返回新会话 id。
  ///
  /// 服务端经中继把 create_session 转发给桥接脚本，桥接再调用本地宿主创建；
  /// 失败（电脑端离线、宿主不可达）返回 null —— 调用方据此保留原选择并提示，
  /// 而不是伪造一个本地 id 发出去（那正是"发消息必然失败"的根源之一）。
  /// 2026-12-30：把真实失败原因一并返回，界面不再把所有失败都写成“桥接不在线”。
  Future<({String? sessionId, String? error})> createAgentSessionDetailed({
    required String token,
    String userId = '',
    String workspace = '',
    String title = '',
    String model = '',
  }) async {
    final cleanToken = token.trim();
    if (cleanToken.isEmpty) {
      return (sessionId: null, error: '还没有配置电脑端桥接 Token');
    }
    // E2E（§8 #14）：create_session 指令。
    E2eSignedCommand signed;
    try {
      signed = await E2eService.instance.signCommand(<String, dynamic>{
        'type': 'create_session',
        'workspace': workspace.trim(),
        'title': title.trim(),
        'model': model.trim(),
      });
    } on E2eException catch (e) {
      debugPrint('[SyncService] createAgentSession 签名失败: ${e.code} ${e.message}');
      return (sessionId: null, error: '指令签名失败：${e.message}');
    } catch (e) {
      debugPrint('[SyncService] createAgentSession 签名异常: $e');
      return (sessionId: null, error: '指令签名失败：$e');
    }
    try {
      final resp = await _dio.post(
        '$serverBaseUrl/api/agent/create-session',
        data: {
          'token': cleanToken,
          'userId': userId.trim(),
          'workspace': workspace.trim(),
          'title': title.trim(),
          if (model.trim().isNotEmpty) 'model': model.trim(),
          'e2e': signed.envelope,
        },
      );
      if (resp.statusCode == 200 && resp.data is Map) {
        // E2E（§10.4）：只采信验签通过的 bridgeMsg 里的字段。
        final outcome = await E2eService.instance.verifyHttpBridgeResult(resp.data, signed.cmdId);
        if (!outcome.verified) {
          debugPrint('[SyncService] createAgentSession 响应验签失败: ${outcome.hasBridgeMsg ? outcome.error : "缺少 bridgeMsg"}');
          return (
            sessionId: null,
            error: outcome.hasBridgeMsg ? outcome.error : '电脑端响应缺少签名，已拒绝采信',
          );
        }
        final data = outcome.body!;
        if (data['success'] == false) {
          debugPrint('[SyncService] createAgentSession 被服务端拒绝: ${data['error']}');
          final err = (data['error'] ?? '').toString().trim();
          return (sessionId: null, error: err.isNotEmpty ? err : '电脑端未能创建会话');
        }
        final sid = data['sessionId']?.toString().trim();
        if (sid != null && sid.isNotEmpty && !sid.startsWith('session_')) {
          return (sessionId: sid, error: null);
        }
        // 服务端在桥接离线时会回退造一个 session_xxx 假 id，这里拒绝它
        debugPrint('[SyncService] createAgentSession：服务端未返回真实会话 id（$sid）');
        return (sessionId: null, error: '服务端未返回真实会话 id');
      }
      return (sessionId: null, error: '新建会话失败（HTTP ${resp.statusCode}）');
    } on DioException catch (e) {
      final msg = await _e2eErrorText(e.response?.data, signed.cmdId, fallback: '新建会话失败');
      debugPrint('[SyncService] createAgentSession 被拒绝: $msg (status=${e.response?.statusCode})');
      return (sessionId: null, error: msg);
    } catch (e) {
      debugPrint('[SyncService] createAgentSession error: $e');
      return (sessionId: null, error: '新建会话失败：$e');
    }
  }

  Future<String?> createAgentSession({
    required String token,
    String userId = '',
    String workspace = '',
    String title = '',
    String model = '',
  }) async {
    final res = await createAgentSessionDetailed(
      token: token,
      userId: userId,
      workspace: workspace,
      title: title,
      model: model,
    );
    return res.sessionId;
  }

  // ==================== DSH 镜像会话：按需取历史 / 归档（2026-12-23） ====================
  //
  // 中继不存 DSH 的消息。点开某个 dsh: 会话时调 /api/agent/dsh-history，中继把请求转给
  // 电脑端桥接现取最近若干条回给 App（App 只落本地缓存）。
  Future<Map<String, dynamic>> fetchDshHistory({
    required String userId,
    required String token,
    required String sessionId,
    required String clientSessionId,
    int limit = 120,
    String backend = AgentBackends.dsh,
  }) async {
    final cleanToken = token.trim();
    if (cleanToken.isEmpty) return {'ok': false, 'messages': const [], 'error': '没有桥接 Token'};
    final rawSid = _e2eRawSessionId(sessionId, backend);
    final isDsh = backend == AgentBackends.dsh;
    // E2E（§8 #5）：dsh_fetch_history / agent_history。
    E2eSignedCommand signed;
    try {
      signed = await E2eService.instance.signCommand(<String, dynamic>{
        'type': isDsh ? 'dsh_fetch_history' : 'agent_history',
        'backend': backend,
        'sessionId': rawSid,
        'limit': limit,
      });
    } on E2eException catch (e) {
      debugPrint('[SyncService] fetchDshHistory 签名失败: ${e.code} ${e.message}');
      return {'ok': false, 'messages': const [], 'error': e.message, 'code': e.code};
    } catch (e) {
      debugPrint('[SyncService] fetchDshHistory 签名异常: $e');
      return {'ok': false, 'messages': const [], 'error': '指令签名失败：$e'};
    }
    try {
      final resp = await _dio.post(
        '$serverBaseUrl/api/agent/$backend/history',
        data: {
          'userId': userId.trim(),
          'token': cleanToken,
          'sessionId': sessionId.trim(),
          'limit': limit,
          'e2e': signed.envelope,
        },
        options: _createOptions(userId: userId.trim(), clientSessionId: clientSessionId),
      );
      if (resp.statusCode == 200 && resp.data is Map) {
        // E2E（§10.4）：只采信验签通过的 bridgeMsg（含 e2eRef.cmdId 校验）。
        final outcome = await E2eService.instance.verifyHttpBridgeResult(resp.data, signed.cmdId);
        if (!outcome.verified) {
          final err = outcome.hasBridgeMsg
              ? outcome.error
              : '电脑端响应缺少签名（bridgeMsg），已拒绝采信';
          debugPrint('[SyncService] fetchDshHistory 验签失败: $err');
          return {'ok': false, 'messages': const [], 'error': err, 'code': outcome.code};
        }
        final data = outcome.body!;
        if (data['success'] == false) {
          final err = (data['error'] ?? '读取会话历史失败').toString();
          return {'ok': false, 'messages': const [], 'error': err, 'code': (data['code'] ?? '').toString()};
        }
        final rawMessages = data['messages'];
        final appSid = '$backend:$rawSid';
        final messages = <Map<String, dynamic>>[];
        if (rawMessages is List) {
          for (final item in rawMessages) {
            if (item is! Map) continue;
            final m = Map<String, dynamic>.from(item);
            if ((m['sessionId']?.toString() ?? '').isEmpty) m['sessionId'] = appSid;
            messages.add(m);
          }
        }
        return {
          'ok': true,
          'messages': messages,
          'error': '',
        };
      }
      return {'ok': false, 'messages': const [], 'error': '中继返回 HTTP ${resp.statusCode}'};
    } on DioException catch (e) {
      _checkAndTriggerForceLogout(e);
      final msg = await _e2eErrorText(e.response?.data, signed.cmdId, fallback: '连接不到中继');
      debugPrint('[SyncService] fetchDshHistory error: $msg');
      return {'ok': false, 'messages': const [], 'error': msg};
    } catch (e) {
      _checkAndTriggerForceLogout(e);
      var msg = '连接不到中继';
      try {
        final data = (e as dynamic).response?.data;
        if (data is Map && data['error'] != null) msg = data['error'].toString();
      } catch (_) {}
      debugPrint('[SyncService] fetchDshHistory error: $e');
      return {'ok': false, 'messages': const [], 'error': msg};
    }
  }

  // ==================== DSH 镜像会话：排队 / 插话（2026-12-24） ====================
  // DSH 0.3 自己维护 inbox（next-turn=queue / next-step=steer）。中继只把 App 的
  // 请求转给电脑端桥接 → DSH Remote RPC（session/state、session/prompt、
  // session/updateQueue），不落库、不改 DSH 会话状态机。

  Future<Map<String, dynamic>> _dshErrorBody(dynamic e, String fallback, {String cmdId = ''}) async {
    var msg = fallback;
    var code = '';
    dynamic state;
    try {
      final data = (e as dynamic).response?.data;
      if (cmdId.isNotEmpty) {
        msg = await _e2eErrorText(data, cmdId, fallback: fallback);
      }
      if (data is Map) {
        if (cmdId.isEmpty && data['error'] != null) msg = data['error'].toString();
        if (data['code'] != null) code = data['code'].toString();
        if (data['state'] is Map) {
          state = Map<String, dynamic>.from(data['state'] as Map);
        }
      }
    } catch (_) {}
    return {'ok': false, 'error': msg, 'code': code, 'state': state};
  }

  Map<String, dynamic> _dshStateFromResponse(Map data) {
    final rawState = data['state'];
    return rawState is Map ? Map<String, dynamic>.from(rawState) : const {};
  }

  Future<Map<String, dynamic>> fetchDshQueueState({
    required String userId,
    required String token,
    required String sessionId,
    required String clientSessionId,
    String backend = AgentBackends.dsh,
  }) async {
    final cleanToken = token.trim();
    if (cleanToken.isEmpty) {
      return {'ok': false, 'state': const {}, 'error': '没有桥接 Token'};
    }
    final rawSid = _e2eRawSessionId(sessionId, backend);
    // E2E（§8 #6）：dsh_queue_state / agent_queue_state。
    E2eSignedCommand signed;
    try {
      signed = await E2eService.instance.signCommand(<String, dynamic>{
        'type': backend == AgentBackends.dsh ? 'dsh_queue_state' : 'agent_queue_state',
        'backend': backend,
        'sessionId': rawSid,
      });
    } on E2eException catch (e) {
      debugPrint('[SyncService] fetchDshQueueState 签名失败: ${e.code} ${e.message}');
      return {'ok': false, 'state': const {}, 'error': e.message, 'code': e.code};
    } catch (e) {
      debugPrint('[SyncService] fetchDshQueueState 签名异常: $e');
      return {'ok': false, 'state': const {}, 'error': '指令签名失败：$e'};
    }
    try {
      final resp = await _dio.post(
        '$serverBaseUrl/api/agent/$backend/queue-state',
        data: {
          'userId': userId.trim(),
          'token': cleanToken,
          'sessionId': sessionId.trim(),
          'e2e': signed.envelope,
        },
        options: _createOptions(userId: userId.trim(), clientSessionId: clientSessionId),
      );
      if (resp.statusCode == 200 && resp.data is Map) {
        final outcome = await E2eService.instance.verifyHttpBridgeResult(resp.data, signed.cmdId);
        if (!outcome.verified) {
          final err = outcome.hasBridgeMsg
              ? outcome.error
              : '电脑端响应缺少签名（bridgeMsg），已拒绝采信';
          debugPrint('[SyncService] fetchDshQueueState 验签失败: $err');
          return {'ok': false, 'state': const {}, 'error': err, 'code': outcome.code};
        }
        final data = outcome.body!;
        if (data['success'] == true) {
          return {
            'ok': true,
            'state': _dshStateFromResponse(data),
            'error': '',
          };
        }
        return {
          'ok': false,
          'state': _dshStateFromResponse(data),
          'error': (data['error'] ?? '读取 DSH 队列失败').toString(),
        };
      }
      return {'ok': false, 'state': const {}, 'error': '中继返回 HTTP ${resp.statusCode}'};
    } on DioException catch (e) {
      _checkAndTriggerForceLogout(e);
      debugPrint('[SyncService] fetchDshQueueState error: $e');
      return _dshErrorBody(e, '连接不到中继', cmdId: signed.cmdId);
    } catch (e) {
      _checkAndTriggerForceLogout(e);
      debugPrint('[SyncService] fetchDshQueueState error: $e');
      return _dshErrorBody(e, '连接不到中继', cmdId: signed.cmdId);
    }
  }

  Future<Map<String, dynamic>> sendDshPrompt({
    required String userId,
    required String token,
    required String sessionId,
    required String prompt,
    List<Map<String, dynamic>> images = const [],
    List<String>? attachments,
    String mode = 'queue',
    required String clientSessionId,
    String backend = AgentBackends.dsh,
  }) async {
    final cleanToken = token.trim();
    if (cleanToken.isEmpty) {
      return {'ok': false, 'state': const {}, 'error': '没有桥接 Token'};
    }
    final rawSid = _e2eRawSessionId(sessionId, backend);
    final attachmentsList = attachments ?? const <String>[];
    // E2E（§8 #7）：dsh_prompt / agent_prompt。
    E2eSignedCommand signed;
    try {
      signed = await E2eService.instance.signCommand(<String, dynamic>{
        'type': backend == AgentBackends.dsh ? 'dsh_prompt' : 'agent_prompt',
        'backend': backend,
        'sessionId': rawSid,
        'prompt': prompt,
        'images': images,
        'attachments': attachmentsList,
        'mode': mode,
      });
    } on E2eException catch (e) {
      debugPrint('[SyncService] sendDshPrompt 签名失败: ${e.code} ${e.message}');
      return {'ok': false, 'state': const {}, 'error': e.message, 'code': e.code};
    } catch (e) {
      debugPrint('[SyncService] sendDshPrompt 签名异常: $e');
      return {'ok': false, 'state': const {}, 'error': '指令签名失败：$e'};
    }
    try {
      final resp = await _dio.post(
        '$serverBaseUrl/api/agent/$backend/prompt',
        data: {
          'userId': userId.trim(),
          'token': cleanToken,
          'sessionId': sessionId.trim(),
          'prompt': prompt,
          'images': images,
          'attachments': attachmentsList,
          'mode': mode,
          'e2e': signed.envelope,
        },
        options: _createOptions(userId: userId.trim(), clientSessionId: clientSessionId),
      );
      if (resp.statusCode == 200 && resp.data is Map) {
        final outcome = await E2eService.instance.verifyHttpBridgeResult(resp.data, signed.cmdId);
        if (!outcome.verified) {
          final err = outcome.hasBridgeMsg
              ? outcome.error
              : '电脑端响应缺少签名（bridgeMsg），已拒绝采信';
          debugPrint('[SyncService] sendDshPrompt 验签失败: $err');
          return {'ok': false, 'state': const {}, 'error': err, 'code': outcome.code};
        }
        final data = outcome.body!;
        if (data['success'] == true) {
          return {
            'ok': true,
            'state': _dshStateFromResponse(data),
            'error': '',
          };
        }
        return {
          'ok': false,
          'state': _dshStateFromResponse(data),
          'code': (data['code'] ?? '').toString(),
          'error': (data['error'] ?? '发送失败').toString(),
        };
      }
      return {'ok': false, 'state': const {}, 'error': '中继返回 HTTP ${resp.statusCode}'};
    } on DioException catch (e) {
      _checkAndTriggerForceLogout(e);
      debugPrint('[SyncService] sendDshPrompt error: $e');
      return _dshErrorBody(e, '连接不到中继', cmdId: signed.cmdId);
    } catch (e) {
      _checkAndTriggerForceLogout(e);
      debugPrint('[SyncService] sendDshPrompt error: $e');
      return _dshErrorBody(e, '连接不到中继', cmdId: signed.cmdId);
    }
  }

  Future<Map<String, dynamic>> dshQueueAction({
    required String userId,
    required String token,
    required String sessionId,
    required String itemId,
    required Map<String, dynamic> action,
    required String clientSessionId,
    String backend = AgentBackends.dsh,
  }) async {
    final cleanToken = token.trim();
    if (cleanToken.isEmpty) {
      return {'ok': false, 'state': const {}, 'error': '没有桥接 Token'};
    }
    final rawSid = _e2eRawSessionId(sessionId, backend);
    // E2E（§8 #9）：dsh_queue_action / agent_queue_action。
    E2eSignedCommand signed;
    try {
      signed = await E2eService.instance.signCommand(<String, dynamic>{
        'type': backend == AgentBackends.dsh ? 'dsh_queue_action' : 'agent_queue_action',
        'backend': backend,
        'sessionId': rawSid,
        'itemId': itemId,
        'action': action,
      });
    } on E2eException catch (e) {
      debugPrint('[SyncService] dshQueueAction 签名失败: ${e.code} ${e.message}');
      return {'ok': false, 'state': const {}, 'error': e.message, 'code': e.code};
    } catch (e) {
      debugPrint('[SyncService] dshQueueAction 签名异常: $e');
      return {'ok': false, 'state': const {}, 'error': '指令签名失败：$e'};
    }
    try {
      final resp = await _dio.post(
        '$serverBaseUrl/api/agent/$backend/queue-action',
        data: {
          'userId': userId.trim(),
          'token': cleanToken,
          'sessionId': sessionId.trim(),
          'itemId': itemId,
          'action': action,
          'e2e': signed.envelope,
        },
        options: _createOptions(userId: userId.trim(), clientSessionId: clientSessionId),
      );
      if (resp.statusCode == 200 && resp.data is Map) {
        final outcome = await E2eService.instance.verifyHttpBridgeResult(resp.data, signed.cmdId);
        if (!outcome.verified) {
          final err = outcome.hasBridgeMsg
              ? outcome.error
              : '电脑端响应缺少签名（bridgeMsg），已拒绝采信';
          debugPrint('[SyncService] dshQueueAction 验签失败: $err');
          return {'ok': false, 'state': const {}, 'error': err, 'code': outcome.code};
        }
        final data = outcome.body!;
        if (data['success'] == true) {
          return {
            'ok': true,
            'state': _dshStateFromResponse(data),
            'error': '',
          };
        }
        return {
          'ok': false,
          'state': _dshStateFromResponse(data),
          'code': (data['code'] ?? '').toString(),
          'error': (data['error'] ?? '队列操作失败').toString(),
        };
      }
      return {'ok': false, 'state': const {}, 'error': '中继返回 HTTP ${resp.statusCode}'};
    } on DioException catch (e) {
      _checkAndTriggerForceLogout(e);
      debugPrint('[SyncService] dshQueueAction error: $e');
      return _dshErrorBody(e, '连接不到中继', cmdId: signed.cmdId);
    } catch (e) {
      _checkAndTriggerForceLogout(e);
      debugPrint('[SyncService] dshQueueAction error: $e');
      return _dshErrorBody(e, '连接不到中继', cmdId: signed.cmdId);
    }
  }

  /// 终止电脑端 DSH 当前正在跑的一轮（session/cancel，保留排队消息）。
  Future<Map<String, dynamic>> cancelDshTurn({
    required String userId,
    required String token,
    required String sessionId,
    required String clientSessionId,
    String backend = AgentBackends.dsh,
  }) async {
    final cleanToken = token.trim();
    if (cleanToken.isEmpty) {
      return {'ok': false, 'state': const {}, 'error': '没有桥接 Token'};
    }
    final rawSid = _e2eRawSessionId(sessionId, backend);
    // E2E（§8 #8）：dsh_cancel / agent_cancel。
    E2eSignedCommand signed;
    try {
      signed = await E2eService.instance.signCommand(<String, dynamic>{
        'type': backend == AgentBackends.dsh ? 'dsh_cancel' : 'agent_cancel',
        'backend': backend,
        'sessionId': rawSid,
      });
    } on E2eException catch (e) {
      debugPrint('[SyncService] cancelDshTurn 签名失败: ${e.code} ${e.message}');
      return {'ok': false, 'state': const {}, 'error': e.message, 'code': e.code};
    } catch (e) {
      debugPrint('[SyncService] cancelDshTurn 签名异常: $e');
      return {'ok': false, 'state': const {}, 'error': '指令签名失败：$e'};
    }
    try {
      final resp = await _dio.post(
        '$serverBaseUrl/api/agent/$backend/cancel',
        data: {
          'userId': userId.trim(),
          'token': cleanToken,
          'sessionId': sessionId.trim(),
          'e2e': signed.envelope,
        },
        options: _createOptions(userId: userId.trim(), clientSessionId: clientSessionId),
      );
      if (resp.statusCode == 200 && resp.data is Map) {
        final outcome = await E2eService.instance.verifyHttpBridgeResult(resp.data, signed.cmdId);
        if (!outcome.verified) {
          final err = outcome.hasBridgeMsg
              ? outcome.error
              : '电脑端响应缺少签名（bridgeMsg），已拒绝采信';
          debugPrint('[SyncService] cancelDshTurn 验签失败: $err');
          return {'ok': false, 'state': const {}, 'error': err, 'code': outcome.code};
        }
        final data = outcome.body!;
        if (data['success'] == true) {
          return {
            'ok': true,
            'state': _dshStateFromResponse(data),
            'error': '',
          };
        }
        return {
          'ok': false,
          'state': _dshStateFromResponse(data),
          'error': (data['error'] ?? '终止失败').toString(),
        };
      }
      return {'ok': false, 'state': const {}, 'error': '中继返回 HTTP ${resp.statusCode}'};
    } on DioException catch (e) {
      _checkAndTriggerForceLogout(e);
      debugPrint('[SyncService] cancelDshTurn error: $e');
      return _dshErrorBody(e, '连接不到中继', cmdId: signed.cmdId);
    } catch (e) {
      _checkAndTriggerForceLogout(e);
      debugPrint('[SyncService] cancelDshTurn error: $e');
      return _dshErrorBody(e, '连接不到中继', cmdId: signed.cmdId);
    }
  }

  /// App 上的「归档 / 取消归档」按钮：经中继转发给电脑端 DSH 执行，成功才算成功。
  Future<Map<String, dynamic>> setDshSessionArchived({
    required String userId,
    required String token,
    required String sessionId,
    required bool archived,
    required String clientSessionId,
    String backend = AgentBackends.dsh,
  }) async {
    final cleanToken = token.trim();
    if (cleanToken.isEmpty) return {'ok': false, 'error': '没有桥接 Token'};
    final rawSid = _e2eRawSessionId(sessionId, backend);
    final isDsh = backend == AgentBackends.dsh;
    // E2E（§8 #10）：归档/取消归档指令。
    E2eSignedCommand signed;
    try {
      signed = await E2eService.instance.signCommand(<String, dynamic>{
        'type': isDsh
            ? (archived ? 'dsh_archive_session' : 'dsh_unarchive_session')
            : (archived ? 'agent_archive_session' : 'agent_unarchive_session'),
        'backend': backend,
        'sessionId': rawSid,
      });
    } on E2eException catch (e) {
      debugPrint('[SyncService] setDshSessionArchived 签名失败: ${e.code} ${e.message}');
      return {'ok': false, 'error': e.message, 'code': e.code};
    } catch (e) {
      debugPrint('[SyncService] setDshSessionArchived 签名异常: $e');
      return {'ok': false, 'error': '指令签名失败：$e'};
    }
    try {
      final resp = await _dio.post(
        '$serverBaseUrl/api/agent/$backend/archive-session',
        data: {
          'userId': userId.trim(),
          'token': cleanToken,
          'sessionId': sessionId.trim(),
          'archived': archived,
          'e2e': signed.envelope,
        },
        options: _createOptions(userId: userId.trim(), clientSessionId: clientSessionId),
      );
      if (resp.statusCode == 200 && resp.data is Map) {
        final outcome = await E2eService.instance.verifyHttpBridgeResult(resp.data, signed.cmdId);
        if (!outcome.verified) {
          final err = outcome.hasBridgeMsg
              ? outcome.error
              : '电脑端响应缺少签名（bridgeMsg），已拒绝采信';
          debugPrint('[SyncService] setDshSessionArchived 验签失败: $err');
          return {'ok': false, 'error': err, 'code': outcome.code};
        }
        final data = outcome.body!;
        if (data['success'] == true) return {'ok': true, 'error': ''};
        return {'ok': false, 'error': data['error']?.toString() ?? '操作失败'};
      }
      final data = resp.data is Map ? Map<String, dynamic>.from(resp.data as Map) : null;
      return {'ok': false, 'error': data?['error']?.toString() ?? '中继返回 HTTP ${resp.statusCode}'};
    } on DioException catch (e) {
      _checkAndTriggerForceLogout(e);
      final msg = await _e2eErrorText(e.response?.data, signed.cmdId, fallback: '连接不到中继');
      debugPrint('[SyncService] setDshSessionArchived error: $msg');
      return {'ok': false, 'error': msg};
    } catch (e) {
      _checkAndTriggerForceLogout(e);
      var msg = '连接不到中继';
      try {
        final data = (e as dynamic).response?.data;
        if (data is Map && data['error'] != null) msg = data['error'].toString();
      } catch (_) {}
      debugPrint('[SyncService] setDshSessionArchived error: $e');
      return {'ok': false, 'error': msg};
    }
  }

  /// App 上重命名 DSH 会话：经中继转发给电脑端调 DSH 的 session/rename，
  /// 电脑端改成功才算成功（DSH 的标题是唯一真相，自动生成标题也由目录同步带回）。
  Future<Map<String, dynamic>> renameDshSession({
    required String userId,
    required String token,
    required String sessionId,
    required String title,
    required String clientSessionId,
    String backend = AgentBackends.dsh,
  }) async {
    final cleanToken = token.trim();
    final cleanTitle = title.trim();
    if (cleanToken.isEmpty) return {'ok': false, 'error': '没有桥接 Token'};
    if (cleanTitle.isEmpty) return {'ok': false, 'error': '标题不能为空'};
    final rawSid = _e2eRawSessionId(sessionId, backend);
    // E2E（§8 #11）：重命名指令。
    E2eSignedCommand signed;
    try {
      signed = await E2eService.instance.signCommand(<String, dynamic>{
        'type': backend == AgentBackends.dsh ? 'dsh_rename_session' : 'agent_rename_session',
        'backend': backend,
        'sessionId': rawSid,
        'title': cleanTitle,
      });
    } on E2eException catch (e) {
      debugPrint('[SyncService] renameDshSession 签名失败: ${e.code} ${e.message}');
      return {'ok': false, 'error': e.message, 'code': e.code};
    } catch (e) {
      debugPrint('[SyncService] renameDshSession 签名异常: $e');
      return {'ok': false, 'error': '指令签名失败：$e'};
    }
    try {
      final resp = await _dio.post(
        '$serverBaseUrl/api/agent/$backend/rename-session',
        data: {
          'userId': userId.trim(),
          'token': cleanToken,
          'sessionId': sessionId.trim(),
          'title': cleanTitle,
          'e2e': signed.envelope,
        },
        options: _createOptions(userId: userId.trim(), clientSessionId: clientSessionId),
      );
      if (resp.statusCode == 200 && resp.data is Map) {
        final outcome = await E2eService.instance.verifyHttpBridgeResult(resp.data, signed.cmdId);
        if (!outcome.verified) {
          final err = outcome.hasBridgeMsg
              ? outcome.error
              : '电脑端响应缺少签名（bridgeMsg），已拒绝采信';
          debugPrint('[SyncService] renameDshSession 验签失败: $err');
          return {'ok': false, 'error': err, 'code': outcome.code};
        }
        final data = outcome.body!;
        if (data['success'] == true) return {'ok': true, 'error': ''};
        return {'ok': false, 'error': data['error']?.toString() ?? '重命名失败'};
      }
      final data = resp.data is Map ? Map<String, dynamic>.from(resp.data as Map) : null;
      return {'ok': false, 'error': data?['error']?.toString() ?? '中继返回 HTTP ${resp.statusCode}'};
    } on DioException catch (e) {
      _checkAndTriggerForceLogout(e);
      final msg = await _e2eErrorText(e.response?.data, signed.cmdId, fallback: '连接不到中继');
      debugPrint('[SyncService] renameDshSession error: $msg');
      return {'ok': false, 'error': msg};
    } catch (e) {
      _checkAndTriggerForceLogout(e);
      var msg = '连接不到中继';
      try {
        final data = (e as dynamic).response?.data;
        if (data is Map && data['error'] != null) msg = data['error'].toString();
      } catch (_) {}
      debugPrint('[SyncService] renameDshSession error: $e');
      return {'ok': false, 'error': msg};
    }
  }

  /// 经由服务器中继管道直接流式监听 Agent 执行状态与最终模型回复 (SSE 管道)
  Stream<Map<String, dynamic>> streamServerAgentChat({
    required String userId,
    /// ⚠️ 2026-11-18：服务端 `/api/chat/stream` 现在要过 `verifyUserIdentity`
    /// （安全审计 #42 ⑥）。这个方法以前自己拼 `Options(...)`、**没带身份头**，
    /// 守卫一上线就变成每次都 403 —— App 显示「无法连接到调度服务器:
    /// DioException [bad response] ... status code of 403」，用户以为服务挂了。
    /// 所以必须由调用方把 clientSessionId 传进来。
    required String clientSessionId,
    required String assistantMessageId,
    required List<ChatMessage> messages,
    required Map<String, dynamic> settings,
    List<Map<String, dynamic>>? images,
    CancelToken? cancelToken,
  }) async* {
    final cleanUserId = userId.trim().isEmpty ? 'guest' : userId.trim();
    final url = '$serverBaseUrl/api/chat/stream';
    final isAgentMode = settings['agentMode'] == true;
    final requestMessages = messages.map((m) => m.toMap()).toList();

    // E2E（§8 #1 / §10.3）：只有 Agent 模式才会向桥接下 run_agent 指令，
    // 普通模式（中继直接调 LLM）不需要也不加 e2e。
    E2eSignedCommand? runSigned;
    Map<String, dynamic> requestBody = {
      'userId': cleanUserId,
      'assistantMessageId': assistantMessageId,
      'messages': requestMessages,
      'settings': settings,
      // 图片（Agent 模式附件）：中继原样下发给桥接，再由 DSH 插件的 attachments
      // 服务换成宿主的持久引用（ImageBlock）。
      // ⚠️ data 必须是**规范 base64** —— 宿主逐字节校验（重新编码不一致就报
      // INVALID_IMAGE_BASE64），所以这一路只做搬运，不许中途重新编码。
      // 只有真带了图才加这个字段：中继与桥接都按"有 images 才处理"写的。
      if (images != null && images.isNotEmpty) 'images': images,
    };
    if (isAgentMode) {
      // run_agent 的 cmd 按 §8 从现有 /api/chat/stream 请求体推导（与原中继 taskPayload 一致）。
      String prompt = '';
      if (requestMessages.isNotEmpty) {
        final lastContent = requestMessages.last['content'];
        if (lastContent is String) {
          prompt = lastContent;
        } else if (lastContent is List && lastContent.isNotEmpty) {
          final first = lastContent.first;
          if (first is Map && first['text'] != null) prompt = first['text'].toString();
        }
      }
      String settingStr(String key, [String fallback = '']) {
        final v = settings[key]?.toString() ?? '';
        return v.isEmpty ? fallback : v;
      }
      final last5 = requestMessages.length > 5
          ? requestMessages.sublist(requestMessages.length - 5)
          : requestMessages;
      final runCmd = <String, dynamic>{
        'type': 'run_agent',
        'assistantMessageId': assistantMessageId,
        'prompt': prompt,
        'messages': last5,
        'sessionId': settingStr('agentSessionId'),
        'agentWorkspace': settingStr('agentWorkspace'),
        'harnessUrl': settingStr('agentHarnessUrl', 'http://127.0.0.1:3080'),
        'model': settingStr('agentModel', 'deepseek-v4-flash'),
        'reasoningEffort': settingStr('agentReasoningEffort', 'high'),
        'permission': settingStr('agentPermission', 'workspace-write'),
        'apiEndpoint': settingStr('apiEndpoint'),
        'apiKey': settingStr('apiKey'),
        'chatModel': settingStr('modelName'),
        if (images != null && images.isNotEmpty) 'images': images,
      };
      try {
        runSigned = await E2eService.instance.signCommand(runCmd);
        requestBody = {...requestBody, 'e2e': runSigned.envelope};
      } on E2eException catch (e) {
        debugPrint('[E2E] run_agent 指令签名失败: ${e.code} ${e.message}');
        yield {
          'error': e.message,
          // 请求根本没发出 → 一定未派发，可以安全重试
          'errorCode': errorCodeStreamNotEstablished,
          'done': true,
        };
        return;
      } catch (e) {
        debugPrint('[E2E] run_agent 指令签名异常: $e');
        yield {
          'error': '指令签名失败：$e',
          'errorCode': errorCodeStreamNotEstablished,
          'done': true,
        };
        return;
      }
    }

    Response<ResponseBody> response;
    try {
      // 【图片诊断】③出网：图片跨 App→中继→桥接→插件四段，任何一段丢了都表现为
      // "模型没看到图"。这一行确认 App 确实把 images 放进了 HTTP body ——
      // 它是 0 就说明问题在 App 侧（对照 ① ② 的日志能定位到具体哪一步）。
      debugPrint('[图片诊断] ③出网：images=${images?.length ?? 0} 张，'
          'base64 总长=${images == null ? 0 : images.fold<int>(0, (sum, e) => sum + ((e['data'] as String?)?.length ?? 0))}');
      response = await _dio.post<ResponseBody>(
        url,
        data: requestBody,
        options: Options(
          responseType: ResponseType.stream,
          // SSE 是长连接：一轮 Agent 任务里，本地宿主可能要跑几分钟、中途还可能
          // 等用户拍板（审批卡片 / 选择框）；「动手前先问大脑」又会再加一次本地
          // 推理。期间只要服务端没发事件，就会被按 receiveTimeout 掐断
          // （历史上手机报过 15 秒、10 秒超时）。这里放宽到 20 分钟。
          // ⚠️ 服务端那一侧仍有 AGENT_TASK_TIMEOUT_MS（默认 30 分钟）兜底。
          receiveTimeout: const Duration(minutes: 20),
          headers: {
            'Accept': 'text/event-stream',
            // ⚠️ 身份头：服务端 /api/chat/stream 要过 verifyUserIdentity（审计 #42 ⑥）。
            // 漏了这两个头 → 403 SESSION_ID_REQUIRED → App 侧显示「无法连接到调度服务器」。
            if (cleanUserId.isNotEmpty && cleanUserId != 'guest')
              'x-user-id': cleanUserId,
            if (clientSessionId.isNotEmpty) 'x-client-session-id': clientSessionId,
          },
        ),
        cancelToken: cancelToken,
      );
    } on DioException catch (e) {
      // E2E（§10.3）：426 CLIENT_TOO_OLD / E2E_* 等错误体要翻成明确中文提示。
      dynamic data = e.response?.data;
      if (data is ResponseBody) {
        try {
          final raw = await utf8.decoder.bind(data.stream).join();
          data = jsonDecode(raw);
        } catch (_) {
          data = null;
        }
      }
      String msg = '无法连接到调度服务器: $e';
      if (data is Map) {
        final code = (data['code'] ?? data['e2e'] ?? '').toString();
        final err = (data['error'] ?? '').toString();
        if (code.isNotEmpty || err.isNotEmpty) {
          msg = E2eService.describeE2eCode(code, err);
        }
      }
      debugPrint('[SyncService] /api/chat/stream 请求失败: $msg');
      yield {
        'error': msg,
        // 见 errorCodeStreamNotEstablished 的注释：这是"连都没连上"，不是"流断了"。
        // 上层据此判定「这一轮没派发出去」，允许安全重试。
        'errorCode': errorCodeStreamNotEstablished,
        'done': true,
      };
      return;
    } catch (e) {
      yield {
        'error': '无法连接到调度服务器: $e',
        // 见 errorCodeStreamNotEstablished 的注释：这是"连都没连上"，不是"流断了"。
        // 上层据此判定「这一轮没派发出去」，允许安全重试。
        'errorCode': errorCodeStreamNotEstablished,
        'done': true,
      };
      return;
    }

    String buffer = '';

    // 必须让 Utf8Decoder 跨包累积解码，不能对每个 chunk 单独 utf8.decode：
    // SSE 是网络分包到达的，而中文一个字 3 字节 —— 包边界经常落在多字节字符中间，
    // 单独解码会抛 FormatException，异常从 await for 里冒出来直接打断整条流
    // （表现为 App 每次发消息都显示"连接中断，正在向电脑端取回结果"，然后靠兜底
    // 对账把内容补回来）。transform(utf8.decoder) 由解码器自己留住半个字符，
    // allowMalformed 再兜住真正的非法字节，两者缺一不可。
    await for (final text in response.data!.stream.cast<List<int>>().transform(const Utf8Decoder(allowMalformed: true))) {
      buffer += text;

      while (buffer.contains('\n\n')) {
        final eventEnd = buffer.indexOf('\n\n');
        final rawBlock = buffer.substring(0, eventEnd);
        buffer = buffer.substring(eventEnd + 2);

        final lines = rawBlock.split('\n');
        String eventName = 'message';
        String dataStr = '';

        for (final line in lines) {
          if (line.startsWith('event:')) {
            eventName = line.substring(6).trim();
          } else if (line.startsWith('data:')) {
            dataStr = line.substring(5).trim();
          }
        }

        if (dataStr.isNotEmpty) {
          try {
            final parsedRaw = jsonDecode(dataStr);
            if (parsedRaw is! Map) continue;
            final parsed = Map<String, dynamic>.from(parsedRaw);
            final bridgeMsg = parsed['bridgeMsg'];
            if (eventName == 'chunk') {
              if (bridgeMsg is Map) {
                // E2E（§10.4）：桥接 agent_content 的正文增量 —— 验签通过才追加。
                final verified = await E2eService.instance.verifyBridgeMessage(
                  bridgeMsg,
                  expectedCmdId: runSigned?.cmdId,
                );
                if (!verified.ok) {
                  debugPrint('[E2E] 丢弃未通过验签的 chunk: ${verified.code} ${verified.error}');
                  continue;
                }
                final body = verified.body!;
                yield {
                  'content': body['content']?.toString() ?? '',
                  'reasoning': '',
                  'fullContent': null,
                  'fullReasoning': null,
                  'answerMessageId': null,
                  'done': false,
                };
              } else {
                // 无 bridgeMsg：普通模式中继 LLM 输出，或中继自身的提示（如 Agent 离线说明），
                // 不属于桥接输出，按原有逻辑处理（§10.4）。
                yield {
                  'content': parsed['content'] ?? '',
                  'reasoning': parsed['reasoning'] ?? '',
                  'fullContent': parsed['fullContent'],
                  'fullReasoning': parsed['fullReasoning'],
                  // 润色阶段的内容属于「回答气泡」（另一个消息框），不是在写过程消息
                  'answerMessageId': parsed['answerMessageId'],
                  'done': false,
                };
              }
            } else if (eventName == 'step') {
              if (bridgeMsg is Map) {
                final verified = await E2eService.instance.verifyBridgeMessage(
                  bridgeMsg,
                  expectedCmdId: runSigned?.cmdId,
                );
                if (!verified.ok) {
                  debugPrint('[E2E] 丢弃未通过验签的 step: ${verified.code} ${verified.error}');
                  continue;
                }
                final body = verified.body!;
                yield {
                  'step': body['step'] ?? '',
                  // detail = 完整工具参数或工具输出原文（折叠展示）
                  // kind = thinking/action/result/note；tool = 工具名；
                  // status = success/error；callId = 调用与结果的精确配对
                  'detail': body['detail'] ?? '',
                  'kind': body['kind'] ?? '',
                  'tool': body['tool'] ?? '',
                  'status': body['status'] ?? '',
                  'callId': body['callId'] ?? '',
                  'done': false,
                };
              } else if (isAgentMode) {
                // Agent 模式下 step 只应来自桥接签名事件 —— 缺签名一律丢弃。
                debugPrint('[E2E] 丢弃缺少签名的 step 事件（Agent 模式只采信 bridgeMsg）');
              } else {
                yield {
                  'step': parsed['step'] ?? '',
                  'detail': parsed['detail'] ?? '',
                  'kind': parsed['kind'] ?? '',
                  'tool': parsed['tool'] ?? '',
                  'status': parsed['status'] ?? '',
                  'callId': parsed['callId'] ?? '',
                  'done': false,
                };
              }
            } else if (eventName == 'agent_started') {
              yield {
                'agent_started': true,
                'initialStep': parsed['initialStep'] ?? '',
                'done': false,
              };
            } else if (eventName == 'agent_finished') {
              if (bridgeMsg is Map) {
                final verified = await E2eService.instance.verifyBridgeMessage(
                  bridgeMsg,
                  expectedCmdId: runSigned?.cmdId,
                );
                if (!verified.ok) {
                  debugPrint('[E2E] 丢弃未通过验签的 agent_finished: ${verified.code} ${verified.error}');
                  continue;
                }
                yield {
                  'agent_finished': true,
                  'result': _agentExecutionFromVerified(verified.body!),
                  'done': false,
                };
              } else if (!isAgentMode) {
                yield {
                  'agent_finished': true,
                  'result': parsed['result'],
                  'done': false,
                };
              } else {
                // Agent 阶段失败时中继自己合成的失败说明没有桥接签名：只允许 failed 结果。
                final result = parsed['result'];
                final status = result is Map ? (result['status'] ?? '').toString() : '';
                if (status == 'failed') {
                  yield {
                    'agent_finished': true,
                    'result': result,
                    'done': false,
                  };
                } else {
                  debugPrint('[E2E] 丢弃缺少签名的 agent_finished 事件（Agent 模式只采信 bridgeMsg）');
                }
              }
            } else if (eventName == 'phase') {
              yield {
                'phase': parsed['phase'] ?? '',
                // 进入润色阶段时服务端就告诉客户端"回答气泡"的消息 id
                'answerMessageId': parsed['answerMessageId'],
                'done': false,
              };
            } else if (eventName == 'approval') {
              // 宿主在本地执行时请求用户拍板（越权操作确认）。以前这条通知只走
              // socket.io，而 App 没有 socket.io 客户端 —— 所以只有宿主自己弹窗。
              if (bridgeMsg is Map) {
                final verified = await E2eService.instance.verifyBridgeMessage(
                  bridgeMsg,
                  expectedCmdId: runSigned?.cmdId,
                );
                if (!verified.ok) {
                  debugPrint('[E2E] 丢弃未通过验签的 approval: ${verified.code} ${verified.error}');
                  continue;
                }
                final body = verified.body!;
                yield {
                  'approval': body['approval'],
                  'taskId': body['taskId'],
                  'done': false,
                };
              } else if (isAgentMode) {
                debugPrint('[E2E] 丢弃缺少签名的 approval 事件');
              } else {
                yield {
                  'approval': parsed['approval'],
                  'taskId': parsed['taskId'],
                  'done': false,
                };
              }
            } else if (eventName == 'question') {
              // 宿主的 ask_user_question 挂起了：走插件 → 桥接 → 中继这条链路推上来。
              // 和审批一样，不能只依赖推送通道（SSE 在流就顺手带一份）。
              if (bridgeMsg is Map) {
                final verified = await E2eService.instance.verifyBridgeMessage(bridgeMsg);
                if (!verified.ok) {
                  debugPrint('[E2E] 丢弃未通过验签的 question: ${verified.code} ${verified.error}');
                  continue;
                }
                final body = verified.body!;
                yield {
                  'question': body['questions'],
                  'questionId': body['questionId'],
                  'done': false,
                };
              } else if (isAgentMode) {
                debugPrint('[E2E] 丢弃缺少签名的 question 事件');
              } else {
                yield {
                  'question': parsed['questions'],
                  'questionId': parsed['questionId'],
                  'done': false,
                };
              }
            } else if (eventName == 'done') {
              if (bridgeMsg is Map) {
                final verified = await E2eService.instance.verifyBridgeMessage(
                  bridgeMsg,
                  expectedCmdId: runSigned?.cmdId,
                );
                if (!verified.ok) {
                  // 最终结果验签失败：不应用任何内容，明确报错。
                  yield {
                    'error': '电脑端最终结果验签失败：${verified.error}',
                    'done': true,
                  };
                  continue;
                }
                final body = verified.body!;
                yield {
                  'content': '',
                  'reasoning': '',
                  // Agent 模式下最终正文以验签后的 bridgeMsg.output 为准（§10.4）
                  'fullContent': body['output']?.toString() ?? '',
                  'fullReasoning': parsed['fullReasoning'],
                  'agentExecution': _agentExecutionFromVerified(body),
                  'answerMessageId': parsed['answerMessageId'],
                  'answerContent': parsed['answerContent'],
                  'interrupted': parsed['interrupted'] == true,
                  'done': true,
                };
              } else if (isAgentMode) {
                final exec = parsed['agentExecution'];
                final status = exec is Map ? (exec['status'] ?? '').toString() : '';
                if (status == 'failed') {
                  // 中继自身的失败/离线提示（例如「本地 Agent 未在线」），不是 Agent 成功结果
                  yield {
                    'content': '',
                    'reasoning': '',
                    'fullContent': parsed['fullContent'],
                    'fullReasoning': parsed['fullReasoning'],
                    'agentExecution': parsed['agentExecution'],
                    'answerMessageId': parsed['answerMessageId'],
                    'answerContent': parsed['answerContent'],
                    'interrupted': parsed['interrupted'] == true,
                    'done': true,
                  };
                } else {
                  yield {
                    'error': '电脑端结果缺少签名（bridgeMsg），已拒绝采信',
                    'done': true,
                  };
                }
              } else {
                yield {
                  'content': '',
                  'reasoning': '',
                  'fullContent': parsed['fullContent'],
                  'fullReasoning': parsed['fullReasoning'],
                  'agentExecution': parsed['agentExecution'],
                  'answerMessageId': parsed['answerMessageId'],
                  'answerContent': parsed['answerContent'],
                  'interrupted': parsed['interrupted'] == true,
                  'done': true,
                };
              }
            } else if (eventName == 'error') {
              yield {
                'error': parsed['error'] ?? '生成中断',
                'done': true,
              };
            }
          } catch (_) {}
        }
      }
    }
  }

  /// 从服务端拉取最新维护的模型上下文上限配置表
  Future<Map<String, int>> fetchModelLimits() async {
    try {
      final url = '$serverBaseUrl/api/model-limits';
      final response = await _dio.get(url);
      if (response.statusCode == 200 && response.data is Map) {
        final rawLimits = response.data['limits'];
        if (rawLimits is Map) {
          final Map<String, int> result = {};
          rawLimits.forEach((k, v) {
            if (v is num) {
              result[k.toString()] = v.toInt();
            }
          });
          return result;
        }
      }
    } catch (e) {
      debugPrint('[SyncService] fetchModelLimits failed (using offline fallback): $e');
    }
    return {};
  }
}
