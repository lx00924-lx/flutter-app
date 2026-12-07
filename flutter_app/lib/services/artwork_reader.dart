import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';

/// 从音频文件里抠**内嵌封面**。
///
/// ## 支持哪些格式（2026-11-30 补齐）
///
/// | 容器 | 封面在哪 |
/// |---|---|
/// | MP3 | ID3v2 的 `APIC` 帧 |
/// | FLAC | metadata block type 6（`PICTURE`） |
/// | M4A / MP4 | `moov/udta/meta/ilst` 里的 `covr` atom |
/// | OGG / Opus | Vorbis comment 的 `METADATA_BLOCK_PICTURE`（Base64） |
///
/// ⚠️ **按文件头（魔数）判断格式，不看扩展名**。扩展名写错、或者
/// `.m4a` 其实是 MP4 的情况很常见；文件头不会骗人。
///
/// ## 为什么之前只认 MP3（历史）
///
/// 第一版只写了 ID3v2 APIC，理由是「FLAC/M4A 的结构更花，先不做」。
/// 用户 2026-11-30 报「有的歌读不到封面」—— 不是偶发，**是按格式整类失败**：
/// 一个 FLAC 能正常播放出声（ExoPlayer 解码没问题），但封面显示不出来。
/// 所以补齐这三种是必须的，不是优化。
///
/// ## 为什么要自己读，而不是加依赖
///
/// 能干的包不少（`audio_metadata_reader`、`flutter_media_metadata` 等），但：
/// - 他定过「引新依赖要先问」；
/// - 我们只需要**一张内嵌缩略图**，不需要完整的标签解析；
/// - 拿不到就显示默认图标，属于「有更好、没有也能用」的功能。
///
/// ## 为什么不联网去搜封面
///
/// 和「不能搜歌」是同一条：曲库是他自己放的歌，封面也该来自文件本身。
///
/// ## 性能与尺寸
///
/// [read] 只在**换歌时**调一次，且读的是文件头，可以在后台 isolate 里跑。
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
      bytes = _readCover(file);
    } catch (e) {
      // 坏文件 / 半截下载都可能抛，统一吞掉：封面缺失不是错误。
      debugPrint('[Artwork] 读取失败 $path: $e');
    }
    _cache[key] = _CacheEntry(bytes);
    // 缓存上限：几十首歌的封面加起来也就几 MB，超过就整批清掉重来。
    if (_cache.length > 60) _cache.clear();
    return bytes;
  }

  /// 读 [path] 的歌手：MP3 走 ID3v2 `TPE1`，FLAC 走 `VORBIS_COMMENT` 的 `ARTIST`。
  /// 没有 / 读失败都返回空串（**不抛**），由显示层兜底成「未知歌手」。
  ///
  /// 多位歌手：字段里自带的 `/`、`;` 原样保留；ID3v2.4 / FLAC 的多值用 `/` 拼接。
  /// 同步 IO，调用方应放在导入流程里（非 build）。
  String readArtist(String path) {
    if (path.trim().isEmpty) return '';
    final file = File(path);
    if (!file.existsSync()) return '';
    try {
      final raf = file.openSync();
      final Uint8List head;
      try {
        head = raf.readSync(4);
      } finally {
        raf.closeSync();
      }
      if (head.length < 4) return '';
      if (head[0] == 0x49 && head[1] == 0x44 && head[2] == 0x33) {
        return _readId3Artist(file);
      }
      if (head[0] == 0x66 && head[1] == 0x4C &&
          head[2] == 0x61 && head[3] == 0x43) {
        return _readFlacArtist(file);
      }
    } catch (e) {
      debugPrint('[Artwork] 读歌手失败 $path: $e');
    }
    return '';
  }

  String _readId3Artist(File file) {
    final raf = file.openSync();
    try {
      final header = raf.readSync(10);
      if (header.length < 10) return '';
      final version = header[3];
      final tagSize = ((header[6] & 0x7F) << 21) |
          ((header[7] & 0x7F) << 14) |
          ((header[8] & 0x7F) << 7) |
          (header[9] & 0x7F);
      if (tagSize <= 0 || tagSize > 20 * 1024 * 1024) return '';
      final body = raf.readSync(tagSize);
      var offset = 0;
      while (offset + 10 <= body.length) {
        final fid = String.fromCharCodes(body.sublist(offset, offset + 4));
        if (!_isFrameId(fid)) break;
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
        if (fid == 'TPE1') {
          return _decodeId3Text(Uint8List.sublistView(
              body, offset + 10, offset + 10 + frameSize));
        }
        offset += 10 + frameSize;
      }
      return '';
    } finally {
      raf.closeSync();
    }
  }

  /// ID3 文本帧：encoding(1) + 文本。0=Latin-1，1=UTF-16(BOM)，2=UTF-16BE，3=UTF-8。
  /// v2.4 多值用 `\0` 分隔，这里拼成 `/`。
  String _decodeId3Text(Uint8List p) {
    if (p.isEmpty) return '';
    final enc = p[0];
    final d = Uint8List.sublistView(p, 1);
    final String s;
    switch (enc) {
      case 0:
        s = latin1.decode(d, allowInvalid: true);
        break;
      case 1:
      case 2:
        s = _decodeUtf16(d, bigEndian: enc == 2);
        break;
      default:
        s = utf8.decode(d, allowMalformed: true);
    }
    return s
        .split('\u0000')
        .map((e) => e.trim())
        .where((e) => e.isNotEmpty)
        .join('/');
  }

  /// 遇到 BOM 就切字节序（多值时每段可能各带一个 BOM）。
  String _decodeUtf16(Uint8List d, {required bool bigEndian}) {
    var be = bigEndian;
    final units = <int>[];
    for (var i = 0; i + 1 < d.length; i += 2) {
      final a = d[i], b = d[i + 1];
      if (a == 0xFE && b == 0xFF) {
        be = true;
        continue;
      }
      if (a == 0xFF && b == 0xFE) {
        be = false;
        continue;
      }
      units.add(be ? (a << 8) | b : (b << 8) | a);
    }
    return String.fromCharCodes(units);
  }

  /// FLAC：找 type 4（`VORBIS_COMMENT`），结构见 [_parseVorbisArtist]。
  String _readFlacArtist(File file) {
    final raf = file.openSync();
    try {
      raf.setPositionSync(4);
      for (var guard = 0; guard < 64; guard++) {
        final h = raf.readSync(4);
        if (h.length < 4) return '';
        final isLast = (h[0] & 0x80) != 0;
        final type = h[0] & 0x7F;
        final size = (h[1] << 16) | (h[2] << 8) | h[3];
        if (type == 4) return _parseVorbisArtist(raf.readSync(size));
        if (isLast) return '';
        raf.setPositionSync(raf.positionSync() + size);
      }
      return '';
    } finally {
      raf.closeSync();
    }
  }

  /// Vorbis comment（**小端**）：
  /// ```
  /// vendorLen(4) vendor count(4) { len(4) "KEY=value"(UTF-8) } * count
  /// ```
  String _parseVorbisArtist(Uint8List b) {
    var o = 0;
    final vendorLen = _le32(b, o);
    if (vendorLen < 0) return '';
    o += 4 + vendorLen;
    final count = _le32(b, o);
    if (count < 0) return '';
    o += 4;
    final out = <String>[];
    for (var k = 0; k < count && k < 1024; k++) {
      final len = _le32(b, o);
      if (len < 0 || o + 4 + len > b.length) break;
      o += 4;
      final s = utf8.decode(Uint8List.sublistView(b, o, o + len),
          allowMalformed: true);
      o += len;
      final eq = s.indexOf('=');
      if (eq <= 0) continue;
      if (s.substring(0, eq).toUpperCase() == 'ARTIST') {
        final v = s.substring(eq + 1).trim();
        if (v.isNotEmpty) out.add(v);
      }
    }
    return out.join('/');
  }

  /// 小端 32 位。越界返回 -1。
  int _le32(Uint8List b, int o) {
    if (o < 0 || o + 4 > b.length) return -1;
    return b[o] | (b[o + 1] << 8) | (b[o + 2] << 16) | (b[o + 3] << 24);
  }

  /// 按**文件头魔数**分派到对应的解析器。
  ///
  /// 不看扩展名：`.m4a` 里装的可能是 MP4、`.flac` 被改成 `.mp3` 都见过。
  /// 文件头骗不了人。
  Uint8List? _readCover(File file) {
    final raf = file.openSync();
    final Uint8List head;
    try {
      head = raf.readSync(12);
    } finally {
      raf.closeSync();
    }
    if (head.length < 4) return null;

    // "ID3" —— MP3 带 ID3v2
    if (head[0] == 0x49 && head[1] == 0x44 && head[2] == 0x33) {
      return _readId3Apic(file);
    }
    // "fLaC"
    if (head[0] == 0x66 && head[1] == 0x4C &&
        head[2] == 0x61 && head[3] == 0x43) {
      return _readFlacPicture(file);
    }
    // "OggS"
    if (head[0] == 0x4F && head[1] == 0x67 &&
        head[2] == 0x67 && head[3] == 0x53) {
      return _readOggPicture(file);
    }
    // ISO-BMFF（M4A / MP4）：第 4~8 字节是 "ftyp"
    if (head.length >= 8 &&
        head[4] == 0x66 && head[5] == 0x74 &&
        head[6] == 0x79 && head[7] == 0x70) {
      return _readMp4Cover(file);
    }
    return null;
  }

  /// FLAC：遍历 metadata block，找 type 6（`PICTURE`）。
  ///
  /// 结构：
  /// ```
  /// "fLaC"
  /// block: isLast(1 bit) + type(7 bits) + size(3 bytes big-endian) + data
  /// ```
  Uint8List? _readFlacPicture(File file) {
    final raf = file.openSync();
    try {
      raf.setPositionSync(4); // 跳过 "fLaC"
      // 一块一块往下走，最多 64 块 —— 防坏文件死循环。
      for (var guard = 0; guard < 64; guard++) {
        final h = raf.readSync(4);
        if (h.length < 4) return null;
        final isLast = (h[0] & 0x80) != 0;
        final type = h[0] & 0x7F;
        final size = (h[1] << 16) | (h[2] << 8) | h[3];
        if (size < 0) return null;
        if (type == 6) {
          final block = raf.readSync(size);
          return _parseFlacPictureBlock(block);
        }
        if (isLast) return null;
        raf.setPositionSync(raf.positionSync() + size);
      }
      return null;
    } finally {
      raf.closeSync();
    }
  }

  /// FLAC 的 `PICTURE` block（OGG 的 `METADATA_BLOCK_PICTURE` 解出来后也是这个结构）。
  ///
  /// ```
  /// pictureType(4) mimeLen(4) mime descLen(4) desc
  /// width(4) height(4) depth(4) colors(4) dataLen(4) data
  /// ```
  Uint8List? _parseFlacPictureBlock(Uint8List b) {
    if (b.length < 8) return null;
    var o = 4; // 跳过 pictureType
    final mimeLen = _be32(b, o);
    if (mimeLen < 0) return null;
    o += 4 + mimeLen;
    if (o + 4 > b.length) return null;
    final descLen = _be32(b, o);
    if (descLen < 0) return null;
    o += 4 + descLen;
    o += 16; // width + height + depth + colors
    if (o + 4 > b.length) return null;
    final dataLen = _be32(b, o);
    o += 4;
    if (dataLen <= 0 || o + dataLen > b.length) return null;
    return Uint8List.sublistView(b, o, o + dataLen);
  }

  /// M4A / MP4：在 box 树里递归找 `covr`。
  ///
  /// 路径通常是 `moov > udta > meta > ilst > covr`，但不同封装器的层级
  /// 不完全一致，所以逐层递归而不是写死路径。
  Uint8List? _readMp4Cover(File file) {
    final raf = file.openSync();
    try {
      return _findMp4Cover(raf, 0, raf.lengthSync(), 0);
    } finally {
      raf.closeSync();
    }
  }

  /// 递归找 `covr`。`depth` 限深防止畸形文件把栈打爆。
  Uint8List? _findMp4Cover(
      RandomAccessFile raf, int start, int end, int depth) {
    if (depth > 6) return null;
    var pos = start;
    while (pos + 8 <= end) {
      raf.setPositionSync(pos);
      final h = raf.readSync(8);
      if (h.length < 8) return null;
      var size = _be32(h, 0);
      final type = String.fromCharCodes(h.sublist(4, 8));
      var headerSize = 8;
      if (size == 1) {
        // largesize：后面跟 8 字节的 64 位长度
        final ext = raf.readSync(8);
        if (ext.length < 8) return null;
        size = _be64(ext, 0);
        headerSize = 16;
      } else if (size == 0) {
        // 0 = 一直到文件尾
        size = end - pos;
      }
      if (size < headerSize) return null;
      final boxEnd = pos + size;
      if (boxEnd > end || boxEnd <= pos) return null;

      if (type == 'covr') {
        final r = _readMp4CovrData(raf, pos + headerSize, boxEnd);
        if (r != null) return r;
      } else if (type == 'meta') {
        // meta 是 full box：header 之后还有 version+flags(4)
        final r = _findMp4Cover(raf, pos + headerSize + 4, boxEnd, depth + 1);
        if (r != null) return r;
      } else if (type == 'moov' ||
          type == 'udta' ||
          type == 'ilst' ||
          type == 'trak' ||
          type == 'mdia' ||
          type == 'minf' ||
          type == 'stbl') {
        final r = _findMp4Cover(raf, pos + headerSize, boxEnd, depth + 1);
        if (r != null) return r;
      }
      pos = boxEnd;
    }
    return null;
  }

  /// `covr` 里面是一串 `data` atom，取第一个非空的负载。
  ///
  /// ```
  /// data: size(4) "data"(4) type(4) locale(4) payload
  /// ```
  Uint8List? _readMp4CovrData(RandomAccessFile raf, int start, int end) {
    var pos = start;
    while (pos + 8 <= end) {
      raf.setPositionSync(pos);
      final h = raf.readSync(8);
      if (h.length < 8) return null;
      final size = _be32(h, 0);
      final type = String.fromCharCodes(h.sublist(4, 8));
      if (size < 8 || pos + size > end) return null;
      if (type == 'data') {
        final payloadLen = size - 16; // 8 头 + type(4) + locale(4)
        if (payloadLen > 0) {
          raf.setPositionSync(pos + 16);
          final data = raf.readSync(payloadLen);
          if (data.isNotEmpty) return data;
        }
      }
      pos += size;
    }
    return null;
  }

  /// OGG / Opus：Vorbis comment 里的 `METADATA_BLOCK_PICTURE=`。
  ///
  /// 做法是**在文件前 256 KB 里直接搜这个 ASCII 标记**，再把后面的 Base64
  /// 解出来。不做完整的 Ogg 页解析 —— 那个要处理 lacing、分包、续页，
  /// 而封面标记本身在明文里，搜到就够了。
  ///
  /// 解出来的字节是 FLAC 的 `PICTURE` block 结构，复用
  /// [_parseFlacPictureBlock] 即可（这是 Vorbis 规范定的，不是巧合）。
  Uint8List? _readOggPicture(File file) {
    const marker = 'METADATA_BLOCK_PICTURE=';
    const scanLimit = 256 * 1024;
    final raf = file.openSync();
    try {
      final len = raf.lengthSync();
      final toRead = len < scanLimit ? len : scanLimit;
      raf.setPositionSync(0);
      final buf = raf.readSync(toRead);
      final idx = _indexOfAscii(buf, marker);
      if (idx < 0) return null;

      var i = idx + marker.length;
      final b64 = StringBuffer();
      while (i < buf.length) {
        final c = buf[i];
        final isB64 = (c >= 0x41 && c <= 0x5A) || // A-Z
            (c >= 0x61 && c <= 0x7A) || // a-z
            (c >= 0x30 && c <= 0x39) || // 0-9
            c == 0x2B || // +
            c == 0x2F || // /
            c == 0x3D; // =
        if (!isB64) break;
        b64.writeCharCode(c);
        i++;
      }
      if (b64.isEmpty) return null;
      final decoded = base64Decode(b64.toString());
      return _parseFlacPictureBlock(decoded);
    } finally {
      raf.closeSync();
    }
  }

  /// 大端 32 位。越界返回 -1（调用方一律当"读不到"处理）。
  int _be32(Uint8List b, int o) {
    if (o < 0 || o + 4 > b.length) return -1;
    return (b[o] << 24) | (b[o + 1] << 16) | (b[o + 2] << 8) | b[o + 3];
  }

  /// 大端 64 位。只用于 MP4 的 largesize，超过 int 范围就当读不到。
  int _be64(Uint8List b, int o) {
    if (o < 0 || o + 8 > b.length) return -1;
    final hi = _be32(b, o);
    final lo = _be32(b, o + 4);
    if (hi < 0 || lo < 0) return -1;
    final v = (hi << 32) | lo;
    if (v < 0) return -1; // 溢出
    return v;
  }

  /// 在字节流里找一段 ASCII 标记，返回起始下标，找不到返回 -1。
  int _indexOfAscii(Uint8List haystack, String needle) {
    final n = needle.length;
    if (n == 0 || n > haystack.length) return -1;
    final first = needle.codeUnitAt(0);
    for (var i = 0; i <= haystack.length - n; i++) {
      if (haystack[i] != first) continue;
      var ok = true;
      for (var j = 1; j < n; j++) {
        if (haystack[i + j] != needle.codeUnitAt(j)) {
          ok = false;
          break;
        }
      }
      if (ok) return i;
    }
    return -1;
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
