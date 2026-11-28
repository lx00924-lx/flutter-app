import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' show Size;

/// 只读图片文件头，拿到**原始像素宽高**（不解码像素、不占内存）。
///
/// 为什么需要它：聊天里的图片气泡原来是「一个没有尺寸的 `Image` 塞在
/// `ConstrainedBox(maxWidth: 240, maxHeight: 220)` 里」——
/// 解码是异步的，帧没到之前 `RenderImage` 量出来是 **0 高**，帧一到高度突然变成
/// 按比例算出来的值。于是：
/// 1. 往上翻历史时，每张图都会「先空一块、再弹出来」，观感像刚发出去；
/// 2. 列表的 `maxScrollExtent` 在图片陆续解码的过程中一直变，
///    首屏那套「跳到底 → 量差距 → 再跳」的校正跑完 6 次之后图片才陆续撑开，
///    于是停在离底部差一点的位置（用户反馈「对话没有正常拉到底」）。
///
/// 有了原始宽高，就能**在帧到达之前**把气泡按最终尺寸占好位，两条症状一起消失。
///
/// 只认项目实际会出现的四种格式（png / jpeg / webp / gif，见
/// `ImagePickerHelper.processRawImageBytes` 的 mime 推导）。解析不出来就返回 null，
/// 调用方退回旧行为 —— 宁可偶发一次跳动，也不要为了「一定拿到尺寸」去解码整张图。
class ImageSizeProbe {
  ImageSizeProbe._();

  /// 文件头最多读这么多。JPEG 的 SOF 段在缩略图之后，实测 64 KB 足够；
  /// 读不到就放弃（返回 null），不做无限放大。
  static const int _maxHeaderBytes = 64 * 1024;

  /// 探测成功的结果缓存。key 是「本地路径」或「附件字符串」。
  static final Map<String, Size> _sizes = {};

  /// 探测失败过的 key。失败也缓存，免得每帧都去读一次文件头。
  static final Set<String> _failed = {};

  /// 按本地原图路径探测（文件不在就返回 null）。
  static Size? fromFile(String? path) {
    if (path == null || path.isEmpty) return null;
    final cached = _sizes[path];
    if (cached != null) return cached;
    if (_failed.contains(path)) return null;

    Size? size;
    try {
      final file = File(path);
      if (!file.existsSync()) {
        _failed.add(path);
        return null;
      }
      final raf = file.openSync();
      try {
        size = readSize(raf.readSync(_maxHeaderBytes));
      } finally {
        raf.closeSync();
      }
    } catch (_) {
      size = null;
    }

    if (size == null) {
      _failed.add(path);
      return null;
    }
    _sizes[path] = size;
    return size;
  }

  /// 按内存里的图片字节探测（收到的图片只有内嵌缩略图，走这条）。
  static Size? fromBytes(String? cacheKey, Uint8List? bytes) {
    if (cacheKey == null || cacheKey.isEmpty || bytes == null || bytes.isEmpty) {
      return null;
    }
    final cached = _sizes[cacheKey];
    if (cached != null) return cached;
    if (_failed.contains(cacheKey)) return null;

    final size = readSize(bytes);
    if (size == null) {
      _failed.add(cacheKey);
      return null;
    }
    _sizes[cacheKey] = size;
    return size;
  }

  /// 纯解析：给一段字节，认出格式并取出宽高。认不出返回 null。
  static Size? readSize(Uint8List b) {
    if (b.length < 16) return null;
    try {
      if (_isPng(b)) return _pngSize(b);
      if (_isJpeg(b)) return _jpegSize(b);
      if (_isGif(b)) return _gifSize(b);
      if (_isWebp(b)) return _webpSize(b);
    } catch (_) {
      // 头被截断 / 结构异常：当作认不出，交给调用方退回旧行为
    }
    return null;
  }

  static bool _isPng(Uint8List b) =>
      b[0] == 0x89 && b[1] == 0x50 && b[2] == 0x4E && b[3] == 0x47;

  static bool _isJpeg(Uint8List b) => b[0] == 0xFF && b[1] == 0xD8;

  static bool _isGif(Uint8List b) =>
      b[0] == 0x47 && b[1] == 0x49 && b[2] == 0x46;

  static bool _isWebp(Uint8List b) =>
      b.length >= 16 &&
      b[0] == 0x52 && b[1] == 0x49 && b[2] == 0x46 && b[3] == 0x46 &&
      b[8] == 0x57 && b[9] == 0x45 && b[10] == 0x42 && b[11] == 0x50;

  /// PNG：签名 8 字节 + 长度 4 + "IHDR" 4，之后 width/height 各 4 字节大端。
  static Size? _pngSize(Uint8List b) {
    if (b.length < 24) return null;
    if (b[12] != 0x49 || b[13] != 0x48 || b[14] != 0x44 || b[15] != 0x52) {
      return null;
    }
    final w = _be32(b, 16);
    final h = _be32(b, 20);
    return _valid(w, h);
  }

  /// GIF：6 字节签名后 width/height 各 2 字节小端。
  static Size? _gifSize(Uint8List b) {
    if (b.length < 10) return null;
    final w = b[6] | (b[7] << 8);
    final h = b[8] | (b[9] << 8);
    return _valid(w, h);
  }

  /// JPEG：逐段跳，直到撞上 SOFn（0xC0–0xCF 里除了 C4/C8/CC 那几个非 SOF 的）。
  static Size? _jpegSize(Uint8List b) {
    var i = 2; // 跳过 SOI
    while (i + 9 < b.length) {
      if (b[i] != 0xFF) {
        i++;
        continue;
      }
      var marker = b[i + 1];
      // 段之间可能有一串 0xFF 填充
      while (marker == 0xFF && i + 2 < b.length) {
        i++;
        marker = b[i + 1];
      }
      i += 2;
      // 这两种标记后面没有长度字段
      if (marker == 0xD8 || marker == 0xD9) continue;
      if (marker == 0x01 || (marker >= 0xD0 && marker <= 0xD7)) continue;
      if (i + 1 >= b.length) return null;
      final len = (b[i] << 8) | b[i + 1];
      if (len < 2) return null;
      final isSof = marker >= 0xC0 &&
          marker <= 0xCF &&
          marker != 0xC4 &&
          marker != 0xC8 &&
          marker != 0xCC;
      if (isSof) {
        if (i + 6 >= b.length) return null;
        final h = (b[i + 3] << 8) | b[i + 4];
        final w = (b[i + 5] << 8) | b[i + 6];
        return _valid(w, h);
      }
      i += len;
    }
    return null;
  }

  /// WebP 三种子格式：有损 VP8、无损 VP8L、扩展 VP8X（含动图/透明图）。
  static Size? _webpSize(Uint8List b) {
    final fourcc = String.fromCharCodes(b.sublist(12, 16));
    if (fourcc == 'VP8 ') {
      if (b.length < 30) return null;
      // 帧标签 3 字节 + 起始码 9D 01 2A，之后宽高各 2 字节小端（低 14 位有效）
      if (b[23] != 0x9D || b[24] != 0x01 || b[25] != 0x2A) return null;
      final w = (b[26] | (b[27] << 8)) & 0x3FFF;
      final h = (b[28] | (b[29] << 8)) & 0x3FFF;
      return _valid(w, h);
    }
    if (fourcc == 'VP8L') {
      if (b.length < 25) return null;
      if (b[20] != 0x2F) return null;
      final bits = b[21] | (b[22] << 8) | (b[23] << 16) | (b[24] << 24);
      final w = (bits & 0x3FFF) + 1;
      final h = ((bits >> 14) & 0x3FFF) + 1;
      return _valid(w, h);
    }
    if (fourcc == 'VP8X') {
      if (b.length < 30) return null;
      final w = (b[24] | (b[25] << 8) | (b[26] << 16)) + 1;
      final h = (b[27] | (b[28] << 8) | (b[29] << 16)) + 1;
      return _valid(w, h);
    }
    return null;
  }

  static int _be32(Uint8List b, int offset) =>
      (b[offset] << 24) | (b[offset + 1] << 16) | (b[offset + 2] << 8) | b[offset + 3];

  static Size? _valid(int w, int h) {
    if (w <= 0 || h <= 0) return null;
    // 离谱尺寸当作解析错了（防止把随机字节读成天文数字，撑爆布局）
    if (w > 30000 || h > 30000) return null;
    return Size(w.toDouble(), h.toDouble());
  }
}
