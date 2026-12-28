import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:hive/hive.dart';

import 'e2e_crypto.dart';

/// 已配对的桥接信息（§3.2 / §5.5）。`bk` 是 b64u 的 32 字节 Ed25519 公钥。
class E2ePairedBridge {
  final String bkid;
  final String bk;
  final String pairedAt;

  const E2ePairedBridge({
    required this.bkid,
    required this.bk,
    required this.pairedAt,
  });
}

/// 本设备的 E2E 身份与指令 seq。
class E2eDeviceRecord {
  final String deviceId;
  final String deviceName;
  final Uint8List seed;
  final Uint8List publicKey;

  const E2eDeviceRecord({
    required this.deviceId,
    required this.deviceName,
    required this.seed,
    required this.publicKey,
  });

  String get publicKeyB64u => E2eCrypto.b64uEncode(publicKey);
}

/// 已见桥接结果 seq 状态（§6.3，防中继重放旧结果）。
class E2eReplayState {
  final int lastResSeq;
  final List<int> seenResSeqs;

  /// 最近窗口内每个 seq 的签名（b64u）：同一条签名消息可能经推送 + SSE 两路送达，
  /// 只有签名完全一致才按「重复送达」幂等放行，签名不同仍按重放丢弃。
  final Map<int, String> recentSigs;

  /// 可被 `pending-questions` / `pending-approvals` 反复补拉的桥接事件
  /// （waiting_question / waiting_approval / approval_requested）的签名记录：
  /// 它们可能在挂起很久后才被 App 重新取到（seq 早已滑出 256 窗口），
  /// 只对「签名完全一致、之前确实验过」的同一条消息幂等放行。
  final Map<int, String> stickySigs;

  const E2eReplayState({
    this.lastResSeq = 0,
    this.seenResSeqs = const [],
    this.recentSigs = const {},
    this.stickySigs = const {},
  });
}

/// E2E 设备端本地状态持久化。
///
/// ⚠️ **绝不能放进云端同步的 settings**（`AppSettings` / `settings_box`）：
/// 设备私钥 seed、seq、已配对桥接公钥只属于这台设备，上了云等于把私钥交给中继。
/// 这里用独立的 Hive 本地箱 `e2e_box`（**不按账号分箱**：设备密钥属于设备本身，
/// 切账号不换密钥；同一台设备各账号共用一把设备密钥，桥接按 deviceId 识别设备）。
///
/// 字段平铺存（不存嵌套 Map）：Hive 对嵌套 Map 的数值类型容易把 int 变成 double
/// （见 `StorageService.saveWeatherCache` 的注释），而 seq 必须是精确整数。
class E2eStore {
  E2eStore._({bool memory = false}) : _memoryMode = memory;

  static final E2eStore instance = E2eStore._();

  /// 单测用内存实现（不碰 Hive）。
  factory E2eStore.memory() => E2eStore._(memory: true);

  static const String boxName = 'e2e_box';

  final bool _memoryMode;
  final Map<String, dynamic> _mem = <String, dynamic>{};
  Box? _box;
  Future<Box?>? _opening;

  Future<Box?> _openBox() async {
    if (_memoryMode) return null;
    if (_box != null && _box!.isOpen) return _box;
    // 并发调用（如推送验签与指令签名同时首次触发）只打开一次箱子。
    return _opening ??= _openBoxInner();
  }

  Future<Box?> _openBoxInner() async {
    try {
      _box = Hive.isBoxOpen(boxName) ? Hive.box(boxName) : await Hive.openBox(boxName);
      return _box;
    } finally {
      _opening = null;
    }
  }

  Future<dynamic> _get(String key) async {
    final box = await _openBox();
    if (box == null) return _mem[key];
    return box.get(key);
  }

  Future<void> _put(String key, dynamic value) async {
    final box = await _openBox();
    if (box == null) {
      _mem[key] = value;
      return;
    }
    await box.put(key, value);
  }

  Future<void> _delete(String key) async {
    final box = await _openBox();
    if (box == null) {
      _mem.remove(key);
      return;
    }
    await box.delete(key);
  }

  Future<E2eDeviceRecord?> loadDevice() async {
    final id = (await _get('deviceId'))?.toString() ?? '';
    final seedText = (await _get('deviceSeed'))?.toString() ?? '';
    final pubText = (await _get('devicePubKey'))?.toString() ?? '';
    if (id.isEmpty || seedText.isEmpty || pubText.isEmpty) return null;
    final seed = E2eCrypto.tryB64uDecode(seedText);
    final pub = E2eCrypto.tryB64uDecode(pubText);
    if (seed == null || seed.length != 32 || pub == null || pub.length != 32) {
      debugPrint('[E2E] 本地设备密钥记录损坏，忽略（需重新配对）');
      return null;
    }
    final name = (await _get('deviceName'))?.toString() ?? '';
    return E2eDeviceRecord(
      deviceId: id,
      deviceName: name.isEmpty ? 'LxAI 设备' : name,
      seed: seed,
      publicKey: pub,
    );
  }

  Future<void> saveDevice(E2eDeviceRecord device, {required int seq}) async {
    await _put('deviceId', device.deviceId);
    await _put('deviceName', device.deviceName);
    await _put('deviceSeed', E2eCrypto.b64uEncode(device.seed));
    await _put('devicePubKey', device.publicKeyB64u);
    await _put('seq', seq);
  }

  Future<int> loadSeq() async {
    final raw = await _get('seq');
    if (raw is int) return raw;
    if (raw is num) return raw.toInt();
    return 0;
  }

  Future<void> saveSeq(int seq) async {
    await _put('seq', seq);
  }

  Future<E2ePairedBridge?> loadPaired() async {
    final bkid = (await _get('pairedBkid'))?.toString() ?? '';
    final bk = (await _get('pairedBk'))?.toString() ?? '';
    final pairedAt = (await _get('pairedAt'))?.toString() ?? '';
    if (bkid.isEmpty || bk.isEmpty) return null;
    return E2ePairedBridge(bkid: bkid, bk: bk, pairedAt: pairedAt);
  }

  Future<void> savePaired(E2ePairedBridge? paired) async {
    if (paired == null) {
      await _delete('pairedBkid');
      await _delete('pairedBk');
      await _delete('pairedAt');
      return;
    }
    await _put('pairedBkid', paired.bkid);
    await _put('pairedBk', paired.bk);
    await _put('pairedAt', paired.pairedAt);
  }

  Future<E2eReplayState> loadResState(String bkid) async {
    final raw = await _get('resState:$bkid');
    if (raw is String && raw.isNotEmpty) {
      try {
        final decoded = jsonDecode(raw);
        if (decoded is Map) {
          final last = decoded['lastResSeq'];
          final seenRaw = decoded['seenResSeqs'];
          final seen = <int>[];
          if (seenRaw is List) {
            for (final item in seenRaw) {
              if (item is int) seen.add(item);
            }
          }
          final recent = <int, String>{};
          final recentRaw = decoded['recentSigs'];
          if (recentRaw is Map) {
            recentRaw.forEach((k, v) {
              final seq = int.tryParse(k.toString());
              if (seq != null && v is String) recent[seq] = v;
            });
          }
          final sticky = <int, String>{};
          final stickyRaw = decoded['stickySigs'];
          if (stickyRaw is Map) {
            stickyRaw.forEach((k, v) {
              final seq = int.tryParse(k.toString());
              if (seq != null && v is String) sticky[seq] = v;
            });
          }
          return E2eReplayState(
            lastResSeq: last is int ? last : 0,
            seenResSeqs: seen,
            recentSigs: recent,
            stickySigs: sticky,
          );
        }
      } catch (_) {
        // 状态损坏：按初始状态处理（不会放行已验签消息的重复，只是防重放窗口重建）
      }
    }
    return const E2eReplayState();
  }

  Future<void> saveResState(String bkid, E2eReplayState state) async {
    await _put(
      'resState:$bkid',
      jsonEncode({
        'lastResSeq': state.lastResSeq,
        'seenResSeqs': state.seenResSeqs,
        'recentSigs': {
          for (final e in state.recentSigs.entries) e.key.toString(): e.value,
        },
        'stickySigs': {
          for (final e in state.stickySigs.entries) e.key.toString(): e.value,
        },
      }),
    );
  }

  /// 清掉某桥接的已见结果 seq 状态（重新配对/换桥接密钥时用）。
  Future<void> clearResState(String bkid) async {
    await _delete('resState:$bkid');
  }
}
