import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as crypto;
import 'package:cryptography/cryptography.dart';

/// App ↔ 桥接 端到端签名（E2E v1）的密码学原语。
///
/// 协议唯一契约见 `docs/security-e2e.md`：
/// - §2.2 base64url（无 padding、严格解码）
/// - §2.3 规范化 JSON（CJSON：键按码点升序、无空白、只允许整数、不转义非 ASCII）
/// - §2.4 bkid = hex_lower(SHA-256(pubRaw))[0:16]
/// - §2.5 域分离：签名输入 = domain + "\n" + CJSON(...)
///
/// 桥接端是纯 Python 实现（`lxai_bridge.py`），中继/测试用 Node `node:crypto`；
/// 这里必须与它们逐字节一致，任何细节（`/` 不转义、`\u00xx` 小写、拒绝浮点与孤立代理项）
/// 都以文档为准，不要用 `jsonEncode` 代替。
class E2eCrypto {
  E2eCrypto._();

  static const String cmdDomain = 'lxai-e2e/cmd/v1';
  static const String resDomain = 'lxai-e2e/res/v1';

  /// 整数允许范围 ±(2^53 - 1)（与 JS Number.isSafeInteger 对齐）。
  static const int maxSafeInteger = 9007199254740991;

  static final RegExp _b64uPattern = RegExp(r'^[A-Za-z0-9_-]*$');
  static final Ed25519 _ed25519 = Ed25519();

  // ---------------------------------------------------------------------------
  // 规范化 JSON（CJSON，§2.3）
  // ---------------------------------------------------------------------------

  /// 把对象编码为规范化 JSON 字符串。
  ///
  /// 非法输入（浮点、超范围整数、非字符串键、孤立代理项、不支持的类型）一律抛
  /// [FormatException] —— 调用方按「不可签名/验签失败」处理（fail closed）。
  static String cjson(Object? value) {
    final out = StringBuffer();
    _writeCjson(value, out);
    return out.toString();
  }

  static void _writeCjson(Object? value, StringBuffer out) {
    if (value == null) {
      out.write('null');
      return;
    }
    if (value is bool) {
      out.write(value ? 'true' : 'false');
      return;
    }
    if (value is int) {
      if (value < -maxSafeInteger || value > maxSafeInteger) {
        throw const FormatException('CJSON 整数超出 ±(2^53-1) 范围');
      }
      out.write(value.toString());
      return;
    }
    if (value is double) {
      // 1.0 / NaN / Infinity 全部拒绝：协议只允许整数。
      throw const FormatException('CJSON 不允许浮点数');
    }
    if (value is String) {
      _writeString(value, out);
      return;
    }
    if (value is List) {
      out.write('[');
      for (var i = 0; i < value.length; i++) {
        if (i > 0) out.write(',');
        _writeCjson(value[i], out);
      }
      out.write(']');
      return;
    }
    if (value is Map) {
      final keys = <String>[];
      for (final key in value.keys) {
        if (key is! String) {
          throw const FormatException('CJSON 对象键必须是字符串');
        }
        keys.add(key);
      }
      keys.sort(_compareCodePoints);
      out.write('{');
      for (var i = 0; i < keys.length; i++) {
        if (i > 0) out.write(',');
        _writeString(keys[i], out);
        out.write(':');
        _writeCjson(value[keys[i]], out);
      }
      out.write('}');
      return;
    }
    throw FormatException('CJSON 不支持的类型: ${value.runtimeType}');
  }

  /// 按 Unicode 码点升序比较（与 Python `sort_keys=True` 一致）。
  static int _compareCodePoints(String a, String b) {
    // 快路径：协议里的键都是 ASCII。
    var ascii = true;
    for (var i = 0; i < a.length; i++) {
      if (a.codeUnitAt(i) >= 0x80) {
        ascii = false;
        break;
      }
    }
    if (ascii) {
      for (var i = 0; i < b.length; i++) {
        if (b.codeUnitAt(i) >= 0x80) {
          ascii = false;
          break;
        }
      }
    }
    if (ascii) return a.compareTo(b);
    final ra = a.runes.toList(growable: false);
    final rb = b.runes.toList(growable: false);
    final n = ra.length < rb.length ? ra.length : rb.length;
    for (var i = 0; i < n; i++) {
      if (ra[i] != rb[i]) return ra[i] < rb[i] ? -1 : 1;
    }
    return ra.length.compareTo(rb.length);
  }

  static void _writeString(String s, StringBuffer out) {
    out.write('"');
    final units = s.codeUnits;
    for (var i = 0; i < units.length; i++) {
      final c = units[i];
      if (c >= 0xD800 && c <= 0xDBFF) {
        // 高代理项必须紧跟低代理项；否则是孤立代理项（非法 UTF-8 源）。
        if (i + 1 >= units.length || units[i + 1] < 0xDC00 || units[i + 1] > 0xDFFF) {
          throw const FormatException('CJSON 字符串包含孤立代理项');
        }
        out.writeCharCode(c);
        out.writeCharCode(units[i + 1]);
        i++;
        continue;
      }
      if (c >= 0xDC00 && c <= 0xDFFF) {
        throw const FormatException('CJSON 字符串包含孤立代理项');
      }
      switch (c) {
        case 0x22:
          out.write(r'\"');
          break;
        case 0x5C:
          out.write(r'\\');
          break;
        case 0x08:
          out.write(r'\b');
          break;
        case 0x0C:
          out.write(r'\f');
          break;
        case 0x0A:
          out.write(r'\n');
          break;
        case 0x0D:
          out.write(r'\r');
          break;
        case 0x09:
          out.write(r'\t');
          break;
        default:
          if (c < 0x20) {
            out.write('\\u00${c.toRadixString(16).padLeft(2, '0')}');
          } else {
            // 不转义 `/`、非 ASCII、DEL(0x7f)。
            out.writeCharCode(c);
          }
      }
    }
    out.write('"');
  }

  // ---------------------------------------------------------------------------
  // base64url（§2.2）
  // ---------------------------------------------------------------------------

  static String b64uEncode(List<int> bytes) {
    return base64Url.encode(bytes).replaceAll('=', '');
  }

  /// 严格解码：拒绝非法字符、拒绝 `=`、拒绝非规范尾比特（重编码必须等于原串）。
  static Uint8List b64uDecode(String text) {
    if (text.contains('=')) {
      throw const FormatException('b64url 不允许 padding（=）');
    }
    if (!_b64uPattern.hasMatch(text)) {
      throw const FormatException('b64url 含非法字符');
    }
    if (text.length % 4 == 1) {
      throw const FormatException('b64url 长度非法');
    }
    final normalized = text.replaceAll('-', '+').replaceAll('_', '/');
    final pad = (4 - normalized.length % 4) % 4;
    final bytes = base64.decode(normalized + ('=' * pad));
    if (b64uEncode(bytes) != text) {
      throw const FormatException('b64url 非规范编码（尾比特不为 0）');
    }
    return Uint8List.fromList(bytes);
  }

  /// 尝试严格解码；失败返回 null（供验签路径 fail closed）。
  static Uint8List? tryB64uDecode(String? text) {
    if (text == null) return null;
    try {
      return b64uDecode(text);
    } catch (_) {
      return null;
    }
  }

  // ---------------------------------------------------------------------------
  // bkid / HMAC proof（§2.4、§5.2）
  // ---------------------------------------------------------------------------

  /// `bkid = hex_lower(SHA-256(pubRaw))[0:16]`（16 个十六进制字符）。
  static String bkidOf(List<int> pubRaw) {
    final digest = crypto.sha256.convert(pubRaw).bytes;
    final buf = StringBuffer();
    for (var i = 0; i < 8; i++) {
      buf.write(digest[i].toRadixString(16).padLeft(2, '0'));
    }
    return buf.toString();
  }

  /// 配对 proof：`b64u(HMAC-SHA256(key=ps, msg=UTF8(bkid|deviceId|devicePubKey)))`。
  static String pairProof({
    required List<int> pairSecret,
    required String bkid,
    required String deviceId,
    required String devicePubKeyB64u,
  }) {
    final mac = crypto.Hmac(crypto.sha256, pairSecret)
        .convert(utf8.encode('$bkid|$deviceId|$devicePubKeyB64u'));
    return b64uEncode(mac.bytes);
  }

  // ---------------------------------------------------------------------------
  // Ed25519（§2.1，cryptography 包）
  // ---------------------------------------------------------------------------

  /// 由 32 字节 seed 派生 32 字节原始公钥。
  static Future<Uint8List> publicKeyFromSeed(List<int> seed) async {
    if (seed.length != 32) {
      throw ArgumentError('Ed25519 seed 必须是 32 字节');
    }
    final keyPair = await _ed25519.newKeyPairFromSeed(seed);
    final pub = await keyPair.extractPublicKey();
    return Uint8List.fromList(pub.bytes);
  }

  /// 生成新设备密钥对（seed 32B + pub 32B）。
  static Future<({Uint8List seed, Uint8List publicKey})> generateKeyPair() async {
    final keyPair = await _ed25519.newKeyPair();
    final seed = await keyPair.extractPrivateKeyBytes();
    final pub = await keyPair.extractPublicKey();
    return (
      seed: Uint8List.fromList(seed),
      publicKey: Uint8List.fromList(pub.bytes),
    );
  }

  static Future<Uint8List> signRaw(List<int> seed, List<int> message) async {
    final keyPair = await _ed25519.newKeyPairFromSeed(seed);
    final sig = await _ed25519.sign(message, keyPair: keyPair);
    return Uint8List.fromList(sig.bytes);
  }

  static Future<bool> verifyRaw(List<int> pubRaw, List<int> message, List<int> sig) async {
    if (pubRaw.length != 32 || sig.length != 64) return false;
    try {
      return await _ed25519.verify(
        message,
        signature: Signature(
          sig,
          publicKey: SimplePublicKey(pubRaw, type: KeyPairType.ed25519),
        ),
      );
    } catch (_) {
      return false;
    }
  }

  // ---------------------------------------------------------------------------
  // 域分离的签名/验签（§2.5、§4.1、§4.2）
  // ---------------------------------------------------------------------------

  /// App → 桥接 指令签名：返回 b64u 的 64 字节签名。
  ///
  /// `header = {v:1, bkid, deviceId, seq, ts}`；`cmd` 必须含 `type` 与 `cmdId`。
  static Future<String> signCommand({
    required List<int> seed,
    required Map<String, dynamic> header,
    required Map<String, dynamic> cmd,
  }) async {
    final canonical = cjson({'h': header, 'm': cmd});
    final input = utf8.encode('$cmdDomain\n$canonical');
    final sig = await signRaw(seed, input);
    return b64uEncode(sig);
  }

  /// 桥接 → App 结果/事件验签（只做密码学验签，不含 bkid 匹配 / 防重放 / e2eRef）。
  static Future<bool> verifyResult({
    required List<int> pubRaw,
    required Map<String, dynamic> msg,
  }) async {
    final e2e = msg['e2e'];
    if (e2e is! Map) return false;
    if (e2e['v'] != 1) return false;
    final bkid = e2e['bkid'];
    final seq = e2e['seq'];
    final ts = e2e['ts'];
    final sigText = e2e['sig'];
    if (bkid is! String || seq is! int || ts is! int || sigText is! String) return false;
    final sig = tryB64uDecode(sigText);
    if (sig == null || sig.length != 64) return false;
    final body = Map<String, dynamic>.from(msg)..remove('e2e');
    final header = <String, dynamic>{'v': 1, 'bkid': bkid, 'seq': seq, 'ts': ts};
    try {
      final canonical = cjson({'h': header, 'm': body});
      final input = utf8.encode('$resDomain\n$canonical');
      return await verifyRaw(pubRaw, input, sig);
    } catch (_) {
      return false;
    }
  }
}
