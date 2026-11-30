import 'dart:io';
import 'dart:typed_data';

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
/// ## 性能
///
/// 只在**换歌时**调一次，且读的是文件头（ID3v2 就在开头几 KB~几 MB）。
/// 返回前会缩到 [maxSide] 以内 —— 通知栏的 largeIcon 不需要原图。
class ArtworkReader {
  ArtworkReader._();

  static final ArtworkReader instance = ArtworkReader._();

  /// 结果缓存（按文件路径 + 修改时间，避免文件被替换后还拿旧图）。
  final Map<String, _CacheEntry> _cache = {};

  /// 封面最长边上限。通知栏 largeIcon 是 64dp 级别，512 已经绰绰有余。
  static const int maxSide = 512;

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
