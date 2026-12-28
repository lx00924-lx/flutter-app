import 'dart:async';
import 'dart:convert';
import 'dart:io' show Platform;
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:uuid/uuid.dart';

import 'e2e_crypto.dart';
import 'e2e_store.dart';

/// E2E 协议错误（带协议错误码与中文可读说明）。
class E2eException implements Exception {
  final String code;
  final String message;

  const E2eException(this.code, this.message);

  @override
  String toString() => message;
}

/// 已签名的 App → 桥接 指令信封。
class E2eSignedCommand {
  /// 放进 HTTP JSON body 的 `e2e` 字段。
  final Map<String, dynamic> envelope;

  /// 本次指令的 `cmdId`（校验 `e2eRef.cmdId` 用）。
  final String cmdId;

  /// `cmd.type`。
  final String type;

  const E2eSignedCommand({
    required this.envelope,
    required this.cmdId,
    required this.type,
  });
}

/// 验签结果（§4.3 / §9）。
class E2eVerifyResult {
  final bool ok;

  /// 验签通过后的桥接消息（去掉 `e2e` 字段），后续**只应使用这里的字段**。
  final Map<String, dynamic>? body;
  final String code;
  final String error;

  const E2eVerifyResult._({
    required this.ok,
    this.body,
    this.code = '',
    this.error = '',
  });

  factory E2eVerifyResult.success(Map<String, dynamic> body) =>
      E2eVerifyResult._(ok: true, body: body);

  factory E2eVerifyResult.fail(String code, String error) =>
      E2eVerifyResult._(ok: false, code: code, error: error);
}

/// HTTP 响应里的 `bridgeMsg` 验证结果。
class E2eHttpOutcome {
  final bool verified;
  final Map<String, dynamic>? body;
  final bool hasBridgeMsg;
  final String code;
  final String error;

  const E2eHttpOutcome({
    required this.verified,
    required this.body,
    required this.hasBridgeMsg,
    required this.code,
    required this.error,
  });
}

/// 扫码解析出来的新格式配对二维码（§5.1）。
class E2ePairQr {
  final String serverBase;
  final String bkid;
  final String bk;
  final String ps;
  final String authSession;
  final String agentToken;

  const E2ePairQr({
    required this.serverBase,
    required this.bkid,
    required this.bk,
    required this.ps,
    required this.authSession,
    required this.agentToken,
  });

  bool get isAuthSessionMode => authSession.isNotEmpty;
  bool get isTokenMode => agentToken.isNotEmpty;
}

/// `GET /api/bridge/e2e-pair` 的轮询结果。
class E2ePairPollResult {
  final String status; // approved / rejected / expired / timeout
  final String code;
  final String message;
  final String deviceId;
  final String deviceName;
  final String bkid;
  final String addedAt;

  const E2ePairPollResult({
    required this.status,
    this.code = '',
    this.message = '',
    this.deviceId = '',
    this.deviceName = '',
    this.bkid = '',
    this.addedAt = '',
  });

  bool get approved => status == 'approved';
}

class _PendingPairing {
  final E2ePairQr qr;
  final String pairId;
  final E2eDeviceRecord candidate;
  final bool reuseExistingDevice;

  const _PendingPairing({
    required this.qr,
    required this.pairId,
    required this.candidate,
    required this.reuseExistingDevice,
  });
}

/// 简单异步互斥：只把临界区串起来，临界区之外（HTTP、签名）并发进行。
class _AsyncMutex {
  Future<void> _tail = Future<void>.value();

  Future<T> run<T>(Future<T> Function() action) {
    final completer = Completer<T>();
    _tail = _tail.then((_) async {
      try {
        completer.complete(await action());
      } catch (e, st) {
        completer.completeError(e, st);
      }
    });
    return completer.future;
  }
}

/// App 端 E2E 服务（docs/security-e2e.md §10）：
/// - `signCommand`：串行区里 `seq++` 并**先落盘**，再组头签名，返回 `e2e` 信封；
/// - `verifyBridgeMessage`：验签 + 结果 seq 窗口防重放 + `e2eRef.cmdId` 校验；
/// - 配对：`parsePairQr` / `buildE2ePair` / `pollPairStatus`。
class E2eService {
  E2eService._();

  static final E2eService instance = E2eService._();

  static const int protoVersion = 1;
  static const int resSeqWindow = 256;

  static final RegExp _bkidPattern = RegExp(r'^[0-9a-f]{16}$');
  static final RegExp _deviceIdPattern = RegExp(r'^[A-Za-z0-9_.:-]{8,64}$');

  E2eStore _store = E2eStore.instance;

  /// 单测注入内存 store（重置所有内存缓存，下次调用重新加载）。
  @visibleForTesting
  set store(E2eStore value) {
    _store = value;
    _loaded = false;
    _loadFuture = null;
    _device = null;
    _paired = null;
    _bridgePubRaw = null;
    _seq = 0;
    _resStates.clear();
    _pendingPairing = null;
    _seqMutex = _AsyncMutex();
    _replayMutex = _AsyncMutex();
  }

  @visibleForTesting
  E2eStore get store => _store;

  bool _loaded = false;
  Future<void>? _loadFuture;
  E2eDeviceRecord? _device;
  E2ePairedBridge? _paired;
  Uint8List? _bridgePubRaw;
  int _seq = 0;
  final Map<String, E2eReplayState> _resStates = <String, E2eReplayState>{};
  _PendingPairing? _pendingPairing;
  _AsyncMutex _seqMutex = _AsyncMutex();
  _AsyncMutex _replayMutex = _AsyncMutex();

  Future<void> ensureLoaded() {
    if (_loaded) return Future<void>.value();
    return _loadFuture ??= _doLoad();
  }

  Future<void> _doLoad() async {
    try {
      _device = await _store.loadDevice();
      _paired = await _store.loadPaired();
      _seq = await _store.loadSeq();
      _bridgePubRaw = null;
      final paired = _paired;
      if (paired != null) {
        final raw = E2eCrypto.tryB64uDecode(paired.bk);
        if (raw != null && raw.length == 32 && _bkidPattern.hasMatch(paired.bkid)) {
          _bridgePubRaw = raw;
        } else {
          debugPrint('[E2E] 已配对桥接公钥记录损坏，需要重新扫码配对');
        }
      }
      _loaded = true;
    } finally {
      _loadFuture = null;
    }
  }

  /// 是否已配对（有设备密钥 + 可信桥接公钥）。
  bool get isPaired =>
      _paired != null && _device != null && _bridgePubRaw != null;

  E2ePairedBridge? get pairedBridge => _paired;

  E2eDeviceRecord? get device => _device;

  int get currentSeq => _seq;

  // ---------------------------------------------------------------------------
  // 指令签名（§4.1、§6.2、§10.1）
  // ---------------------------------------------------------------------------

  /// 给一条 App → 桥接 指令签名。
  ///
  /// - `cmd` 里没有 `cmdId` 时自动补 UUID v4；
  /// - `seq` 在互斥锁里自增并**先写盘**（每条指令不论成败都占一个唯一 seq）；
  /// - 互斥锁只包住「seq 分配 + 落盘」，不等待任何 HTTP —— 并发请求不互相阻塞。
  Future<E2eSignedCommand> signCommand(Map<String, dynamic> cmd) async {
    await ensureLoaded();
    final paired = _paired;
    final device = _device;
    if (paired == null || device == null || _bridgePubRaw == null) {
      throw const E2eException(
        'E2E_DEVICE_NOT_PAIRED',
        '尚未配对电脑端桥接：请先扫描电脑端桥接生成的新版二维码完成配对',
      );
    }
    final type = cmd['type']?.toString() ?? '';
    if (type.isEmpty) {
      throw const E2eException('E2E_BAD_CMD', '指令缺少 type，无法签名');
    }
    final existingId = cmd['cmdId']?.toString() ?? '';
    final cmdId = existingId.isNotEmpty ? existingId : const Uuid().v4();
    final fullCmd = <String, dynamic>{...cmd, 'cmdId': cmdId};

    final seq = await _seqMutex.run<int>(() async {
      final next = _seq + 1;
      // 先落盘再使用：进程崩溃后从下一个值继续，绝不复用。
      await _store.saveSeq(next);
      _seq = next;
      return next;
    });

    final ts = DateTime.now().millisecondsSinceEpoch;
    final header = <String, dynamic>{
      'v': protoVersion,
      'bkid': paired.bkid,
      'deviceId': device.deviceId,
      'seq': seq,
      'ts': ts,
    };
    String sig;
    try {
      sig = await E2eCrypto.signCommand(
        seed: device.seed,
        header: header,
        cmd: fullCmd,
      );
    } on FormatException catch (e) {
      throw E2eException('E2E_BAD_CMD', '指令内容无法签名（${e.message}）');
    } catch (e) {
      throw E2eException('E2E_BAD_SIG', '指令签名失败：$e');
    }
    return E2eSignedCommand(
      envelope: <String, dynamic>{
        'v': protoVersion,
        'bkid': paired.bkid,
        'deviceId': device.deviceId,
        'seq': seq,
        'ts': ts,
        'cmd': fullCmd,
        'sig': sig,
      },
      cmdId: cmdId,
      type: type,
    );
  }

  // ---------------------------------------------------------------------------
  // 桥接结果/事件验签（§4.2、§4.3、§6.3、§9）
  // ---------------------------------------------------------------------------

  /// 验证一条桥接消息（`bridgeMsg` / WS 推送里的 `data.bridgeMsg` / 轮询条目里的 `bridgeMsg`）。
  ///
  /// 顺序：结构 → bkid 匹配 → Ed25519 验签 → 结果 seq 防重放 → e2eRef 校验。
  /// **验签失败的指令/消息绝不推进防重放状态**；验签通过的消息才推进。
  Future<E2eVerifyResult> verifyBridgeMessage(
    dynamic rawMsg, {
    String? expectedCmdId,
    bool requireCmdRef = false,
    bool allowExactDuplicate = true,
    bool allowStickyDuplicate = false,
  }) async {
    await ensureLoaded();
    if (rawMsg is! Map) {
      return E2eVerifyResult.fail('E2E_BAD_MSG', '电脑端消息格式非法，已丢弃');
    }
    final msg = Map<String, dynamic>.from(rawMsg);
    final e2eRaw = msg['e2e'];
    if (e2eRaw is! Map) {
      return E2eVerifyResult.fail(
        'E2E_REQUIRED',
        '电脑端消息缺少签名（e2e），已丢弃（可能电脑端桥接版本过旧）',
      );
    }
    final e2e = Map<String, dynamic>.from(e2eRaw);
    if (e2e['v'] != protoVersion) {
      return E2eVerifyResult.fail('E2E_VERSION', '电脑端签名协议版本不匹配，请升级 App / 桥接');
    }
    final bkid = e2e['bkid'];
    final seq = e2e['seq'];
    final ts = e2e['ts'];
    final sigText = e2e['sig'];
    if (bkid is! String || !_bkidPattern.hasMatch(bkid)) {
      return E2eVerifyResult.fail('E2E_BAD_BKID', '电脑端消息的 bkid 非法，已丢弃');
    }
    final paired = _paired;
    final pubRaw = _bridgePubRaw;
    if (paired == null || pubRaw == null) {
      return const E2eVerifyResult._(
        ok: false,
        code: 'E2E_DEVICE_NOT_PAIRED',
        error: '尚未配对电脑端桥接，无法验证电脑端消息：请先扫码配对',
      );
    }
    if (bkid != paired.bkid) {
      return E2eVerifyResult.fail(
        'E2E_UNKNOWN_BRIDGE_KEY',
        '电脑端消息来自未知的桥接密钥（可能桥接已更换密钥），请重新扫码配对',
      );
    }
    if (seq is! int || seq < 1) {
      return E2eVerifyResult.fail('E2E_BAD_SEQ', '电脑端消息的 seq 非法，已丢弃');
    }
    if (ts is! int || ts <= 0) {
      return E2eVerifyResult.fail('E2E_BAD_TS', '电脑端消息的 ts 非法，已丢弃');
    }
    if (sigText is! String) {
      return E2eVerifyResult.fail('E2E_BAD_SIG', '电脑端消息缺少签名，已丢弃');
    }
    final sig = E2eCrypto.tryB64uDecode(sigText);
    if (sig == null || sig.length != 64) {
      return E2eVerifyResult.fail('E2E_BAD_SIG', '电脑端消息签名格式非法，已丢弃');
    }

    final body = Map<String, dynamic>.from(msg)..remove('e2e');
    final header = <String, dynamic>{
      'v': protoVersion,
      'bkid': bkid,
      'seq': seq,
      'ts': ts,
    };
    bool sigOk;
    try {
      final canonical = E2eCrypto.cjson({'h': header, 'm': body});
      final input = utf8.encode('${E2eCrypto.resDomain}\n$canonical');
      sigOk = await E2eCrypto.verifyRaw(pubRaw, input, sig);
    } on FormatException catch (e) {
      return E2eVerifyResult.fail('E2E_BAD_MSG', '电脑端消息无法规范化（${e.message}），已丢弃');
    } catch (_) {
      return E2eVerifyResult.fail('E2E_BAD_SIG', '电脑端消息签名校验异常，已丢弃');
    }
    if (!sigOk) {
      return E2eVerifyResult.fail(
        'E2E_BAD_SIG',
        '电脑端消息签名校验失败（可能被篡改），已丢弃该消息',
      );
    }

    // 验签通过后才检查/推进防重放状态（与桥接端对称，窗口 256）。
    final replay = await _replayMutex.run<E2eVerifyResult?>(() async {
      E2eReplayState st;
      try {
        st = _resStates[bkid] ?? await _store.loadResState(bkid);
      } catch (e) {
        debugPrint('[E2E] 读取结果 seq 状态失败（按内存状态处理）: $e');
        st = _resStates[bkid] ?? const E2eReplayState();
      }
      var last = st.lastResSeq;
      final seen = <int>[...st.seenResSeqs];
      final recent = <int, String>{...st.recentSigs};
      final sticky = <int, String>{...st.stickySigs};
      final msgType = body['type']?.toString() ?? '';
      // 可被 pending-questions / pending-approvals 反复补拉的事件类型：
      // 挂起很久后重新取到时 seq 可能早已滑出 256 窗口，记一份签名供补拉路径幂等放行。
      const stickyTypes = <String>{'waiting_question', 'waiting_approval', 'approval_requested'};
      var duplicateDelivery = false;
      var stateChanged = false;
      if (seq > last) {
        if (last >= 1) seen.add(last);
        last = seq;
        final pruned = seen.where((x) => x > last - resSeqWindow).toSet().toList();
        seen
          ..clear()
          ..addAll(pruned);
        recent.removeWhere((k, _) => k <= last - resSeqWindow);
        recent[seq] = sigText;
        stateChanged = true;
      } else if (seq == last || seen.contains(seq) || seq <= last - resSeqWindow) {
        // 同一条签名消息可能经两条通道重复送达（例如 agent_result 同时出现在
        // agent_finished 与 done、选择框同时走 /ws/app 与 SSE）。只有**签名完全
        // 一致**才按幂等重复放行（不推进状态）；签名不同/窗口外一律按重放丢弃。
        if (allowExactDuplicate && recent[seq] == sigText) {
          duplicateDelivery = true;
        } else if (allowStickyDuplicate && sticky[seq] == sigText) {
          duplicateDelivery = true;
        } else {
          return E2eVerifyResult.fail(
            'E2E_REPLAY',
            '电脑端消息重复或过旧（防重放已丢弃，seq=$seq）',
          );
        }
      } else {
        seen.add(seq);
        recent[seq] = sigText;
        stateChanged = true;
      }
      if (stickyTypes.contains(msgType) && !duplicateDelivery) {
        sticky[seq] = sigText;
        while (sticky.length > 64) {
          sticky.remove(sticky.keys.first);
        }
        stateChanged = true;
      }
      if (stateChanged) {
        final nextState = E2eReplayState(
          lastResSeq: last,
          seenResSeqs: seen.toSet().toList(),
          recentSigs: recent,
          stickySigs: sticky,
        );
        _resStates[bkid] = nextState;
        try {
          await _store.saveResState(bkid, nextState);
        } catch (e) {
          debugPrint('[E2E] 保存结果 seq 状态失败（防重放仅内存生效）: $e');
        }
      }
      return null;
    });
    if (replay != null) return replay;

    // e2eRef（可选；存在时必须指向本设备 + 本次指令）。
    final ref = body['e2eRef'];
    if (ref is Map) {
      final refDevice = ref['deviceId']?.toString() ?? '';
      if (refDevice.isNotEmpty && _device != null && refDevice != _device!.deviceId) {
        return E2eVerifyResult.fail(
          'E2E_REF_MISMATCH',
          '电脑端结果指向了其他设备（e2eRef.deviceId 不一致），已丢弃',
        );
      }
      if (expectedCmdId != null && expectedCmdId.isNotEmpty) {
        final refCmd = ref['cmdId']?.toString() ?? '';
        if (refCmd != expectedCmdId) {
          return E2eVerifyResult.fail(
            'E2E_REF_MISMATCH',
            '电脑端结果与发出的指令不匹配（e2eRef.cmdId 不一致），已丢弃',
          );
        }
      }
    } else if (requireCmdRef) {
      return E2eVerifyResult.fail(
        'E2E_REF_MISSING',
        '电脑端结果缺少 e2eRef，无法确认对应指令，已丢弃',
      );
    }
    return E2eVerifyResult.success(body);
  }

  /// 验证 HTTP 指令响应里的 `bridgeMsg`（§10.4）。
  ///
  /// 返回的 [E2eHttpOutcome.verified] 为 true 时，调用方**只能**使用
  /// [E2eHttpOutcome.body]（验签后的桥接消息），不要用响应顶层的未签名字段。
  Future<E2eHttpOutcome> verifyHttpBridgeResult(dynamic data, String cmdId) async {
    if (data is Map && data['bridgeMsg'] is Map) {
      final bm = Map<String, dynamic>.from(data['bridgeMsg'] as Map);
      // 中继自己合成的超时占位没有 type / 签名（不是桥接消息，见中继 e2eBridgeError）：
      // 按失败提示原文处理，不要报成「签名校验失败」误导方向。
      if ((bm['type']?.toString() ?? '').isEmpty) {
        final msg = (bm['message'] ?? bm['error'] ?? data['error'] ?? '').toString();
        return E2eHttpOutcome(
          verified: false,
          body: null,
          hasBridgeMsg: false,
          code: 'RELAY_TIMEOUT',
          error: msg.isNotEmpty ? msg : '电脑端响应超时',
        );
      }
      final r = await verifyBridgeMessage(
        bm,
        expectedCmdId: cmdId,
        requireCmdRef: true,
      );
      if (r.ok) {
        return E2eHttpOutcome(
          verified: true,
          body: r.body,
          hasBridgeMsg: true,
          code: '',
          error: '',
        );
      }
      debugPrint('[E2E] bridgeMsg 验签失败: ${r.code} ${r.error}');
      return E2eHttpOutcome(
        verified: false,
        body: null,
        hasBridgeMsg: true,
        code: r.code,
        error: r.error,
      );
    }
    final code = data is Map ? (data['code']?.toString() ?? '') : '';
    final err = data is Map ? (data['error']?.toString() ?? '') : '';
    return E2eHttpOutcome(
      verified: false,
      body: null,
      hasBridgeMsg: false,
      code: code,
      error: describeE2eCode(code, err),
    );
  }

  /// 把协议错误码映射成用户能看懂的中文提示（§7.1、§10.3、§12）。
  static String describeE2eCode(String code, [String? serverError]) {
    final detail = (serverError ?? '').trim();
    String withDetail(String guidance) => detail.isEmpty ? guidance : '$guidance（$detail）';
    switch (code) {
      case 'CLIENT_TOO_OLD':
        return '当前 App 版本过旧：已启用端到端签名校验，请升级 App 后重试';
      case 'BRIDGE_TOO_OLD':
        return '电脑端 App / 桥接版本过旧：请更新电脑端 App / 桥接脚本后重试';
      case 'BRIDGE_E2E_INVALID':
        return withDetail('电脑端桥接返回的签名信封无效，请重启电脑端 App / 桥接');
      case 'E2E_INVALID':
        return withDetail('指令签名信封无效，请重新配对或升级 App');
      case 'E2E_DEVICE_NOT_PAIRED':
        return withDetail('设备尚未与电脑端桥接配对，请重新扫码配对');
      case 'E2E_DEVICE_REVOKED':
        return withDetail('本设备已被电脑端撤销：请在电脑端重新生成二维码后重新扫码配对');
      case 'E2E_UNKNOWN_BRIDGE_KEY':
        return withDetail('电脑端桥接密钥不匹配（可能已更换），请重新扫码配对');
      case 'E2E_REPLAY':
      case 'E2E_SEQ_AHEAD':
        return withDetail('指令序号异常，请重试');
      case 'E2E_TS_FUTURE':
      case 'E2E_TS_STALE':
        return withDetail('本机时间与电脑端偏差过大，请校准系统时间后重试');
      case 'E2E_BAD_SIG':
        return withDetail('指令签名被电脑端拒绝，请重新扫码配对');
      case 'E2E_BAD_DEVICE':
      case 'E2E_BAD_SEQ':
      case 'E2E_BAD_TS':
      case 'E2E_BAD_CMD':
      case 'E2E_UNSUPPORTED_CMD':
      case 'E2E_BAD_CMD_ID':
        return withDetail('指令签名内容非法（$code）');
      default:
        if (code.startsWith('E2E_')) {
          return withDetail('端到端签名校验失败（$code）');
        }
        return detail.isNotEmpty ? detail : '请求失败';
    }
  }

  /// 配对被拒/过期时的中文说明（§5.5、§5.6）。
  static String describePairFailure(String code, [String? serverMessage]) {
    final detail = (serverMessage ?? '').trim();
    String withDetail(String guidance) => detail.isEmpty ? guidance : '$guidance（$detail）';
    switch (code) {
      case 'E2E_PAIR_BAD_PROOF':
        return withDetail('配对校验失败：二维码可能已过期或不是这台电脑的二维码，请在电脑端重新生成二维码后重试');
      case 'E2E_DEVICE_REVOKED':
        return withDetail('本设备已被电脑端撤销：请在电脑端重启桥接、重新生成二维码后再扫码');
      case 'E2E_UNKNOWN_BRIDGE_KEY':
        return withDetail('二维码与当前电脑端桥接不匹配（桥接密钥已更换），请重新生成二维码');
      case 'E2E_PAIR_CLOSED':
        return withDetail('电脑端配对窗口已关闭，请在电脑端重新生成二维码');
      case 'E2E_TOO_MANY_DEVICES':
        return withDetail('电脑端可信设备已达上限（32 台），请先在电脑端撤销不用的设备');
      case 'E2E_PAIR_VERSION':
      case 'E2E_PAIR_BAD_ID':
      case 'E2E_PAIR_BAD_BKID':
      case 'E2E_PAIR_BAD_DEVICE':
      case 'E2E_PAIR_BAD_NAME':
      case 'E2E_PAIR_BAD_PUBKEY':
        return withDetail('配对信息无效（$code），请升级 App 后重新扫码');
      case 'CLIENT_TOO_OLD':
        return '当前 App 版本过旧：扫码配对已启用端到端签名（E2E），请升级 App 后重试';
      default:
        if (detail.isNotEmpty) return detail;
        return code.isEmpty ? '配对失败' : '配对失败（$code）';
    }
  }

  // ---------------------------------------------------------------------------
  // 配对（§5、§10.2）
  // ---------------------------------------------------------------------------

  /// 解析并校验新版二维码：`{server_base}?e2e=1&bkid=&bk=&ps=[&authSession=|&agentToken=]`。
  ///
  /// 旧格式（没有 `e2e=1`）抛 [E2eException]，文案明确要求更新电脑端桥接后重新生成。
  E2ePairQr parsePairQr(String raw) {
    final text = raw.trim();
    if (text.isEmpty) {
      throw const E2eException('E2E_PAIR_BAD_QR', '二维码内容为空');
    }
    Uri? uri;
    try {
      uri = Uri.parse(text);
    } catch (_) {
      uri = null;
    }
    if (uri == null || !uri.hasScheme || uri.host.isEmpty) {
      throw const E2eException(
        'QR_TOO_OLD',
        '二维码过旧：请更新电脑端桥接后重新生成二维码（新版配对需要扫描包含端到端公钥的完整二维码）',
      );
    }
    final q = uri.queryParameters;
    if (q['e2e'] != '1') {
      throw const E2eException(
        'QR_TOO_OLD',
        '二维码过旧：请更新电脑端桥接后重新生成二维码（新版配对已启用端到端签名 E2E）',
      );
    }
    final scheme = uri.scheme.toLowerCase();
    if (scheme != 'http' && scheme != 'https') {
      throw const E2eException('E2E_PAIR_BAD_QR', '二维码中的服务器地址无效');
    }
    final serverBase =
        '$scheme://${uri.host}${uri.hasPort ? ':${uri.port}' : ''}'.replaceAll(RegExp(r'/+$'), '');
    final bkid = (q['bkid'] ?? '').trim();
    final bk = (q['bk'] ?? '').trim();
    final ps = (q['ps'] ?? '').trim();
    if (bkid.isEmpty || bk.isEmpty || ps.isEmpty) {
      throw const E2eException(
        'E2E_PAIR_BAD_QR',
        '二维码缺少端到端配对参数（bkid/bk/ps），请更新电脑端桥接后重新生成二维码',
      );
    }
    if (!_bkidPattern.hasMatch(bkid)) {
      throw const E2eException('E2E_PAIR_BAD_QR', '二维码无效（bkid 格式错误）');
    }
    final bkRaw = E2eCrypto.tryB64uDecode(bk);
    if (bkRaw == null || bkRaw.length != 32) {
      throw const E2eException('E2E_PAIR_BAD_QR', '二维码无效（桥接公钥格式错误）');
    }
    if (E2eCrypto.bkidOf(bkRaw) != bkid) {
      throw const E2eException(
        'E2E_PAIR_BAD_QR',
        '二维码无效/被篡改：bkid 与桥接公钥不匹配，请让电脑端重新生成二维码',
      );
    }
    final psRaw = E2eCrypto.tryB64uDecode(ps);
    if (psRaw == null || psRaw.length != 32) {
      throw const E2eException('E2E_PAIR_BAD_QR', '二维码无效（一次性配对码格式错误）');
    }
    final authSession = (q['authSession'] ?? '').trim();
    final agentToken = (q['agentToken'] ?? '').trim();
    if (authSession.isEmpty && agentToken.isEmpty) {
      throw const E2eException(
        'E2E_PAIR_BAD_QR',
        '二维码缺少配对方式（authSession 或 agentToken），请让电脑端重新生成二维码',
      );
    }
    return E2ePairQr(
      serverBase: serverBase,
      bkid: bkid,
      bk: bk,
      ps: ps,
      authSession: authSession,
      agentToken: agentToken,
    );
  }

  /// 构造提交给中继的 `e2ePair`（§5.2）。
  ///
  /// 密钥策略（§5.5、§14.7）：
  /// - 之前已配对的**同一把桥接密钥**（同 bkid）：继续用现有设备密钥与本地 seq
  ///   （桥接按同公钥保留 `lastSeq`，把 seq 重置成 1 会被防重放拒绝）；
  /// - 首次配对 / 换到别的桥接密钥：生成新的设备密钥对并重置 seq（approved 后才落盘，
  ///   配对失败不会破坏原有配对；桥接按「同 deviceId 换公钥」把 `lastSeq` 重置为 0）。
  Future<Map<String, dynamic>> buildE2ePair(E2ePairQr qr) async {
    await ensureLoaded();
    final existingDevice = _device;
    final paired = _paired;
    final reuseExisting = existingDevice != null &&
        paired != null &&
        paired.bkid == qr.bkid &&
        _bridgePubRaw != null;

    E2eDeviceRecord candidate;
    if (reuseExisting) {
      candidate = existingDevice;
    } else {
      final keyPair = await E2eCrypto.generateKeyPair();
      final deviceId = existingDevice?.deviceId ?? _generateDeviceId();
      final deviceName = existingDevice?.deviceName ?? detectDeviceName();
      candidate = E2eDeviceRecord(
        deviceId: deviceId,
        deviceName: deviceName,
        seed: keyPair.seed,
        publicKey: keyPair.publicKey,
      );
    }

    final psRaw = E2eCrypto.b64uDecode(qr.ps);
    final pairId = const Uuid().v4();
    final pubB64u = candidate.publicKeyB64u;
    final proof = E2eCrypto.pairProof(
      pairSecret: psRaw,
      bkid: qr.bkid,
      deviceId: candidate.deviceId,
      devicePubKeyB64u: pubB64u,
    );
    _pendingPairing = _PendingPairing(
      qr: qr,
      pairId: pairId,
      candidate: candidate,
      reuseExistingDevice: reuseExisting,
    );
    return <String, dynamic>{
      'v': protoVersion,
      'pairId': pairId,
      'bkid': qr.bkid,
      'deviceId': candidate.deviceId,
      'deviceName': candidate.deviceName,
      'devicePubKey': pubB64u,
      'proof': proof,
      'ts': DateTime.now().millisecondsSinceEpoch,
    };
  }

  /// 配对 approved 后才写入可信桥接公钥（§5.5）。
  Future<void> _completePairing(String pairId) async {
    final pending = _pendingPairing;
    if (pending == null || pending.pairId != pairId) {
      throw const E2eException(
        'E2E_PAIR_STATE_LOST',
        '配对已通过，但本地配对会话已丢失，请重新扫码配对',
      );
    }
    final qr = pending.qr;
    final bkRaw = E2eCrypto.b64uDecode(qr.bk);
    if (!pending.reuseExistingDevice) {
      // 新设备密钥：seq 归零（从 1 开始）；先落盘设备再写配对。
      await _store.saveDevice(pending.candidate, seq: 0);
      _device = pending.candidate;
      _seq = 0;
    }
    final paired = E2ePairedBridge(
      bkid: qr.bkid,
      bk: qr.bk,
      pairedAt: DateTime.now().toUtc().toIso8601String(),
    );
    await _store.savePaired(paired);
    _paired = paired;
    _bridgePubRaw = bkRaw;
    _pendingPairing = null;
    _loaded = true;
  }

  /// 轮询 `GET /api/bridge/e2e-pair`（带身份头）直到 approved / rejected / expired 或超时。
  ///
  /// approved 时在这里把 `{bkid, bk, pairedAt}` 写成唯一可信桥接公钥。
  Future<E2ePairPollResult> pollPairStatus({
    required String serverBaseUrl,
    required String userId,
    required String clientSessionId,
    required String pairId,
    Duration timeout = const Duration(seconds: 120),
    Duration interval = const Duration(milliseconds: 1500),
  }) async {
    final base = serverBaseUrl.replaceAll(RegExp(r'/+$'), '');
    final deadline = DateTime.now().add(timeout);
    final uri = Uri.parse('$base/api/bridge/e2e-pair').replace(queryParameters: {
      'pairId': pairId,
      'userId': userId,
    });
    final headers = <String, String>{
      'x-user-id': userId,
      'x-client-session-id': clientSessionId,
    };
    String lastError = '';
    while (DateTime.now().isBefore(deadline)) {
      try {
        final res = await http.get(uri, headers: headers).timeout(const Duration(seconds: 15));
        if (res.statusCode == 200) {
          final decoded = jsonDecode(res.body);
          if (decoded is Map) {
            final data = Map<String, dynamic>.from(decoded);
            final status = (data['status'] ?? 'pending').toString();
            if (status == 'approved') {
              await _completePairing(pairId);
              return E2ePairPollResult(
                status: 'approved',
                code: (data['code'] ?? '').toString(),
                message: (data['message'] ?? '').toString(),
                deviceId: (data['deviceId'] ?? '').toString(),
                deviceName: (data['deviceName'] ?? '').toString(),
                bkid: (data['bkid'] ?? '').toString(),
                addedAt: (data['addedAt'] ?? '').toString(),
              );
            }
            if (status == 'rejected' || status == 'expired') {
              final code = (data['code'] ?? '').toString();
              final msg = (data['message'] ?? '').toString();
              return E2ePairPollResult(
                status: status,
                code: code,
                message: describePairFailure(code, msg),
                deviceId: (data['deviceId'] ?? '').toString(),
                deviceName: (data['deviceName'] ?? '').toString(),
                bkid: (data['bkid'] ?? '').toString(),
              );
            }
          }
        } else if (res.statusCode == 426) {
          throw const E2eException(
            'CLIENT_TOO_OLD',
            '当前 App 版本过旧：扫码配对已启用端到端签名（E2E），请升级 App 后重试',
          );
        } else if (res.statusCode == 403) {
          throw const E2eException('FORBIDDEN', '无权查看该配对请求（请确认登录账号与扫码时一致）');
        } else {
          lastError = 'HTTP ${res.statusCode}';
        }
      } on E2eException {
        rethrow;
      } catch (e) {
        lastError = '$e';
        debugPrint('[E2E] 轮询配对状态暂时失败（将重试）: $e');
      }
      await Future<void>.delayed(interval);
    }
    return E2ePairPollResult(
      status: 'timeout',
      code: 'TIMEOUT',
      message: lastError.isEmpty
          ? '等待电脑端确认超时（120 秒）：请确认电脑端桥接已启动并已扫描到最新二维码'
          : '等待电脑端确认超时（120 秒）：$lastError',
    );
  }

  static String _generateDeviceId() {
    final rng = Random.secure();
    final buf = StringBuffer('dev_');
    for (var i = 0; i < 8; i++) {
      buf.write(rng.nextInt(256).toRadixString(16).padLeft(2, '0'));
    }
    return buf.toString();
  }

  /// 设备显示名（1–64 字符）：手机用平台名，Windows 带主机名方便在桥接设备表里辨认。
  static String detectDeviceName() {
    try {
      if (Platform.isAndroid) {
        var host = '';
        try {
          host = Platform.localHostname.trim();
        } catch (_) {}
        if (host.isEmpty || host.toLowerCase() == 'localhost') return 'Android';
        if (host.length > 48) host = host.substring(0, 48);
        return 'Android-$host';
      }
      if (Platform.isIOS) return 'iOS';
      if (Platform.isWindows) {
        var host = Platform.localHostname.trim();
        if (host.length > 48) host = host.substring(0, 48);
        return host.isEmpty ? 'Windows' : 'Windows-$host';
      }
      if (Platform.isMacOS) return 'macOS';
      if (Platform.isLinux) return 'Linux';
    } catch (_) {}
    return 'LxAI 设备';
  }

  /// 校验 deviceId 是否符合协议（测试/调试用）。
  static bool isValidDeviceId(String id) => _deviceIdPattern.hasMatch(id);
}
