import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';

/// 从音频文件里抠**内嵌封面**（ID3 APIC 帧 / FLAC PICTURE 块）。
///
/// ## 为什么要自己读，而不是加依赖
///
/// 用户 2026-11-30 要「通知栏要专辑背景图」。能干的包不少
/// （`audio_metadata_reader`、`flutter_media_metadata` 等），但：
/// - 他定过「引新依赖要先问」；
/// - 我们只需要**一张内嵌缩略图**，不需要完整的标签解析；
/// - 拿不到就显示默认图标，属于「有更好、没有也能用」的功能。
///
/// 所以这里手写最小解析：**只认 MP3 的 ID3v2 APIC 帧**。FLAC/M4A 的封面
/// 结构更花（多个 metadata block / ilst atom），先不做 —— 拿不到就是没有，
/// 不假装有。
///
/// ## 为什么不联网去搜封面
///
/// 和「不能搜歌」是同一条：曲库是他自己放的歌，封面也该来自文件本身。
///
/// ## 性能与尺寸
///
/// [read] 只在**换歌时**调一次，且读的是文件头（ID3v2 就在开头几 KB~几 MB），
/// 可以在后台 isolate 里跑。
///
/// ⚠️ [read] **只负责抠字节，不做缩放**。要用在 RemoteViews / 通知栏上之前
/// 必须先过 [scaleToPng] —— 原因写在那个方法的注释里（Binder 1 MB 上限）。
/// 这一条曾经只写在注释里、代码没做，等于空头承诺。
class ArtworkReader {
  ArtworkReader._();

  static final ArtworkReader instance = ArtworkReader._();

  /// 结果缓存（按文件路径 + 修改时间，避免文件被替换后还拿旧图）。
  final Map<String, _CacheEntry> _cache = {};

  /// 封面最长边上限。通知栏 largeIcon 是 64dp 级别，512 已经绰绰有余。
  static const int maxSide = 512;

  /// 把 [read] 抠出来的原始字节**缩放并重新编码**成 PNG。
  ///
  /// ⚠️ 这一步不是可选的装饰。两个硬约束：
  ///
  /// 1. **RemoteViews 传 Bitmap 有 Binder 事务上限（约 1 MB）** ——
  ///    一张 1000×1000 的 JPEG 内嵌图可能 300~600 KB，Base64 后 ×1.33，
  ///    再塞进 SharedPreferences 再传给小组件，很容易超。超了
  ///    `updateAppWidget` 直接抛，表现是「小组件不更新」。
  /// 2. 通知栏的 `setLargeIcon` 只需要几十 dp 的图，原图纯属浪费内存。
  ///
  /// ⚠️ **必须在主 isolate 调用**（`ui.instantiateImageCodec` 依赖引擎的
  /// 图片解码器，`compute` 起的后台 isolate 里用不了）。所以 [read] 在后台
  /// 只负责抠字节，缩放放回主线程做。
  ///
  /// 解码失败返回 null 而不是原图 —— 宁可没有封面，也不要塞一张
  /// 可能撑爆 Binder 的原始字节进去。
  static Future<Uint8List?> scaleToPng(Uint8List raw) async {
    try {
      // 先解一次只为拿到原始尺寸 —— 不知道尺寸就定不了 targetWidth/Height。
      final probe = await ui.instantiateImageCodec(raw);
      final probeFrame = await probe.getNextFrame();
      final w = probeFrame.image.width;
      final h = probeFrame.image.height;
      if (w <= 0 || h <= 0) {
        probeFrame.image.dispose();
        return null;
      }

      // ⚠️ 小图时直接用**已经在手上**的这一帧编码，**不能**再把同一个 Codec
      // 拿去 `getNextFrame()` 第二次 —— 单帧图片的 Codec 只给一帧，
      // 第二次调用会抛 "Invalid image data"。
      // （第一版就是这么写的，测试报的错看起来像"PNG 字节坏了"，
      //   害我去重算了 PNG，实际是 Codec 复用错了。）
      final ui.Image image;
      if (w <= maxSide && h <= maxSide) {
        image = probeFrame.image;
      } else {
        // 按最长边缩到 maxSide，等比。
        final scale = maxSide / (w > h ? w : h);
        final targetW = (w * scale).round().clamp(1, maxSide);
        final targetH = (h * scale).round().clamp(1, maxSide);
        probeFrame.image.dispose();
        // 用 targetWidth/Height 让引擎**在解码时就缩** ——
        // 比「解全图再 resize」省内存（原图可能是 2000×2000）。
        final codec = await ui.instantiateImageCodec(
          raw,
          targetWidth: targetW,
          targetHeight: targetH,
        );
        final frame = await codec.getNextFrame();
        image = frame.image;
      }

      final data = await image.toByteData(format: ui.ImageByteFormat.png);
      image.dispose();
      return data?.buffer.asUint8List();
    } catch (e) {
      debugPrint('[Artwork] 缩放失败: $e');
      return null;
    }
  }

  /// 读 [path] 的内嵌封面。没有 / 读失败都返回 null（**不抛**）。
  ///
  /// 同步调用会阻塞 UI，所以调用方应当在 isolate 或 `compute` 里跑；
  /// 这里保留同步语义是为了让上层自己决定放哪执行。
  Uint8List? read(String path) {
    if (path.trim().isEmpty) return null;
    final file = File(path);
    if (!file.existsSync()) return null;

    final mtime = file.lastModifiedSync().millisecondsSinceEpoch;
    final key = '$path|$mtime';
    final hit = _cache[key];
    if (hit != null) return hit.bytes;

    Uint8List? bytes;
    try {
      bytes = _readId3Apic(file);
    } catch (e) {
      // 坏文件 / 半截下载都可能抛，统一吞掉：封面缺失不是错误。
      debugPrint('[Artwork] 读取失败 $path: $e');
    }
    _cache[key] = _CacheEntry(bytes);
    // 缓存上限：几十首歌的封面加起来也就几 MB，超过就整批清掉重来。
    if (_cache.length > 60) _cache.clear();
    return bytes;
  }

  /// 最小 ID3v2 APIC 解析。
  ///
  /// 结构（ID3v2.3/2.4 通用）：
  /// ```
  /// "ID3" ver(2) flags(1) size(4, syncsafe)
  /// 帧: id(4) size(4) flags(2) payload...
  /// APIC 帧 payload: encoding(1) mime\0 picType(1) description\0 data
  /// ```
  Uint8List? _readId3Apic(File file) {
    final raf = file.openSync();
    try {
      final header = raf.readSync(10);
      if (header.length < 10) return null;
      if (header[0] != 0x49 || header[1] != 0x44 || header[2] != 0x33) {
        return null; // 不是 ID3v2（可能是 ID3v1 或无标签）
      }
      final version = header[3];
      // 同步安全整数：每字节只用低 7 位。
      final tagSize = ((header[6] & 0x7F) << 21) |
          ((header[7] & 0x7F) << 14) |
          ((header[8] & 0x7F) << 7) |
          (header[9] & 0x7F);
      if (tagSize <= 0 || tagSize > 20 * 1024 * 1024) return null;

      final body = raf.readSync(tagSize);
      var offset = 0;
      while (offset + 10 <= body.length) {
        final fid = String.fromCharCodes(body.sublist(offset, offset + 4));
        if (!_isFrameId(fid)) break; // 到填充区 / 损坏，停
        final frameSize = version >= 4
            ? ((body[offset + 4] & 0x7F) << 21) |
                ((body[offset + 5] & 0x7F) << 14) |
                ((body[offset + 6] & 0x7F) << 7) |
                (body[offset + 7] & 0x7F)
            : (body[offset + 4] << 24) |
                (body[offset + 5] << 16) |
                (body[offset + 6] << 8) |
                body[offset + 7];
        if (frameSize <= 0 || offset + 10 + frameSize > body.length) break;

        if (fid == 'APIC') {
          final payload = body.sublist(offset + 10, offset + 10 + frameSize);
          final image = _parseApicPayload(payload);
          if (image != null && image.isNotEmpty) return image;
        }
        offset += 10 + frameSize;
      }
      return null;
    } finally {
      raf.closeSync();
    }
  }

  /// 跳过 mime / 描述串，返回图片字节。
  Uint8List? _parseApicPayload(Uint8List p) {
    if (p.length < 4) return null;
    var i = 1; // 跳过 encoding
    // mime 以 0 结尾
    while (i < p.length && p[i] != 0) {
      i++;
    }
    i++; // 跳过结尾的 0
    if (i >= p.length) return null;
    i++; // 跳过 picture type
    // description 以 0（单字节编码）或 0x00 0x00（UTF-16）结尾，
    // 简化处理：找到第一个 0 就当结束。封面图是二进制，
    // 正文描述为空串的情况占绝大多数，够用。
    while (i < p.length && p[i] != 0) {
      i++;
    }
    // 跳过连续的 0（UTF-16 描述会有两个）
    while (i < p.length && p[i] == 0) {
      i++;
    }
    if (i >= p.length) return null;
    return Uint8List.sublistView(p, i);
  }

  bool _isFrameId(String s) {
    if (s.length != 4) return false;
    for (final c in s.codeUnits) {
      final ok = (c >= 0x41 && c <= 0x5A) || (c >= 0x30 && c <= 0x39);
      if (!ok) return false;
    }
    return true;
  }
}

class _CacheEntry {
  _CacheEntry(this.bytes);
  final Uint8List? bytes;
}
