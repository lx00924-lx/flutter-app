import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart';

/// Windows 上「本地文件」的播放旁路：由我们自己读文件，用回环 HTTP 端给播放器。
///
/// ## 为什么需要它
///
/// `just_audio_windows` 的 `player.hpp` 建源只有一条路：
///
/// ```cpp
/// if (type == "progressive" || "dash" || "hls")
///     return MediaSource::CreateFromUri(Uri(...));
/// else throw "Source is unsupported or can not be nested";
/// ```
///
/// 也就是说它**没有「打开文件」这个入口**，本地文件也被当成一个网络地址递进去。
/// Dart 那侧 `Uri.file()` 会把路径写成百分号编码（一个中文字变 9 个字符、
/// 一个日文假名变 9~12 个），Windows 再还原成路径；名字里有非 ASCII 字符时
/// 还原对不上，媒体栈既不报错也不给时长，一直空等 —— 表现为我们的 12 秒超时。
///
/// 实测（2026-12-07，Windows）：
/// - `a.mp3`（纯 ASCII 名）→ 正常播
/// - `中文名测试.mp3` → 12 秒超时
/// - `サヨナラの意味（Cover 乃木坂46）.mp3` → 超时 / MissingPluginException
///
/// 所以这里改成「文件由我们自己打开，字节从本机端口吐出去」，播放器拿到的是
/// `http://127.0.0.1:<port>/t/<token>` —— 和云端歌**完全同一条**加载路径
/// （那条路已经验证过能播、能拖进度条）。地址里没有磁盘路径，名字里是中文、
/// 日文还是 emoji 都无所谓。
///
/// ## 边界
///
/// - 只在 Windows 用。Android 的 `file://` 是正常的，别套这一层。
/// - 只绑 `127.0.0.1`，外部连不进来；路径不来自请求，只认内存里登记过的 token。
/// - token 带进程级随机前缀，不可枚举。
class LocalAudioServer {
  LocalAudioServer._();

  static final LocalAudioServer instance = LocalAudioServer._();

  HttpServer? _server;
  int _port = 0;
  int _seq = 0;

  /// 进程级随机前缀：没有它 token 就是 1、2、3，同机的其他程序能挨个试。
  final String _salt = _randomHex(6);

  final Map<String, String> _tokenByPath = {};
  final Map<String, String> _pathByToken = {};

  bool get isRunning => _server != null;

  static String _randomHex(int bytes) {
    final random = Random.secure();
    final buffer = StringBuffer();
    for (var i = 0; i < bytes; i++) {
      buffer.write(random.nextInt(256).toRadixString(16).padLeft(2, '0'));
    }
    return buffer.toString();
  }

  /// 起服务（幂等），返回端口。
  Future<int> ensureStarted() async {
    if (_server != null) return _port;
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    // 音频是已经压过的数据，再压一遍纯属浪费 CPU。
    server.autoCompress = false;
    server.listen(
      _handle,
      onError: (Object e) => debugPrint('[LocalAudio] server error: $e'),
    );
    _server = server;
    _port = server.port;
    return _port;
  }

  /// 把一个本地文件登记成可播放的 URL（同一路径重复调用复用同一个 token）。
  Future<String> urlFor(String path) async {
    final port = await ensureStarted();
    var token = _tokenByPath[path];
    if (token == null) {
      token = '$_salt-${++_seq}';
      _tokenByPath[path] = token;
      _pathByToken[token] = path;
    }
    return 'http://127.0.0.1:$port/t/$token';
  }

  /// 取消登记（删歌、清空曲库时调，避免两张表只涨不落）。
  void forget(String path) {
    final token = _tokenByPath.remove(path);
    if (token != null) _pathByToken.remove(token);
  }

  Future<void> close() async {
    final server = _server;
    _server = null;
    _port = 0;
    _tokenByPath.clear();
    _pathByToken.clear();
    if (server == null) return;
    try {
      await server.close(force: true);
    } catch (e) {
      debugPrint('[LocalAudio] close failed: $e');
    }
  }

  Future<void> _handle(HttpRequest request) async {
    final response = request.response;
    try {
      final segments = request.uri.pathSegments;
      final path = (segments.length == 2 && segments.first == 't')
          ? _pathByToken[segments[1]]
          : null;
      if (path == null) {
        response.statusCode = HttpStatus.notFound;
        await response.close();
        return;
      }

      final file = File(path);
      final FileStat stat;
      try {
        stat = await file.stat();
      } catch (e) {
        debugPrint('[LocalAudio] stat failed: $path ($e)');
        response.statusCode = HttpStatus.notFound;
        await response.close();
        return;
      }
      if (stat.type != FileSystemEntityType.file) {
        response.statusCode = HttpStatus.notFound;
        await response.close();
        return;
      }

      final total = stat.size;
      response.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
      response.headers.set(HttpHeaders.contentTypeHeader, _contentTypeFor(path));
      response.headers.set(HttpHeaders.cacheControlHeader, 'no-store');

      // 媒体栈会先发 HEAD 问大小。不回的话它可能一直等。
      if (request.method == 'HEAD') {
        response.contentLength = total;
        response.statusCode = HttpStatus.ok;
        await response.close();
        return;
      }

      // ⚠️ 拖进度条靠的就是这个：不带 Range 支持的话，每次 seek 都变成
      // 「从头再来一遍」，听感上是「拖不动 / 拖完跳回开头」。
      final range = _parseRange(request.headers.value(HttpHeaders.rangeHeader), total);
      if (range == null) {
        response.statusCode = HttpStatus.ok;
        response.contentLength = total;
        await response.addStream(file.openRead());
      } else {
        final start = range.$1;
        final end = range.$2;
        response.statusCode = HttpStatus.partialContent;
        response.headers.set(
          HttpHeaders.contentRangeHeader,
          'bytes $start-$end/$total',
        );
        response.contentLength = end - start + 1;
        await response.addStream(file.openRead(start, end + 1));
      }
      await response.close();
    } catch (e) {
      // 切歌 / 关窗时客户端先断，是常态，不用报；别的错才值得看。
      if (e is! SocketException && e is! HttpException) {
        debugPrint('[LocalAudio] handle failed: $e');
      }
      try {
        await response.close();
      } catch (_) {
        // 已经断了，关不掉也无所谓。
      }
    }
  }

  /// 解析 `Range: bytes=...`。认不出就返回 null（整个文件送出去）。
  (int, int)? _parseRange(String? header, int total) {
    if (header == null || total <= 0) return null;
    if (!header.toLowerCase().startsWith('bytes=')) return null;
    // 多段 Range（`bytes=0-99,200-299`）不支持，只取第一段。
    final spec = header.substring(6).split(',').first.trim();
    final dash = spec.indexOf('-');
    if (dash < 0) return null;
    final rawStart = spec.substring(0, dash).trim();
    final rawEnd = spec.substring(dash + 1).trim();

    int start;
    int end;
    if (rawStart.isEmpty) {
      // `bytes=-500`：最后 500 字节。
      final suffix = int.tryParse(rawEnd);
      if (suffix == null || suffix <= 0) return null;
      start = (total - suffix).clamp(0, total - 1);
      end = total - 1;
    } else {
      final parsed = int.tryParse(rawStart);
      if (parsed == null) return null;
      start = parsed.clamp(0, total - 1);
      final parsedEnd = rawEnd.isEmpty ? total - 1 : int.tryParse(rawEnd);
      end = (parsedEnd ?? total - 1).clamp(start, total - 1);
    }
    return (start, end);
  }
}

/// 按扩展名给 Content-Type。媒体栈其实主要靠嗅探，但给对了更稳。
String _contentTypeFor(String path) {
  final dot = path.lastIndexOf('.');
  final ext = dot < 0 ? '' : path.substring(dot + 1).toLowerCase();
  switch (ext) {
    case 'mp3':
      return 'audio/mpeg';
    case 'flac':
      return 'audio/flac';
    case 'm4a':
    case 'aac':
    case 'mp4':
      return 'audio/mp4';
    case 'wav':
      return 'audio/wav';
    case 'ogg':
    case 'oga':
      return 'audio/ogg';
    case 'opus':
      return 'audio/opus';
    case 'wma':
      return 'audio/x-ms-wma';
    case 'ape':
      return 'audio/x-ape';
    case 'aiff':
    case 'aif':
      return 'audio/aiff';
    default:
      return 'application/octet-stream';
  }
}
