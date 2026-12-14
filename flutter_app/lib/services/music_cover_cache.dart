// 云端曲目的封面缓存（2026-12-14 新增）。
//
// ## 为什么要有这个文件
// 云端曲目在本机没有音频文件，`ArtworkReader.read(path)` 无从读起，
// 所以列表 / 播放器 / 通知栏 / 小组件一律是占位图。封面现在由中继从音频里抠出来
// （`GET /api/music/:id/cover`），这里负责「取一次、存下来、之后离线也能用」。
//
// ## 三条边界（别顺手改）
// 1. **键是 serverId**：服务端曲目 id 全局唯一、音频内容不可变（按 sha256 去重），
//    所以同一个键永远对应同一张图 —— 不会串图。别改成按标题 / 列表下标做键。
// 2. **落盘到 App 支持目录**（不是可清缓存目录）：断网时已经显示过的封面要还在。
// 3. **只有服务器明确说「没封面」才记负缓存**；断网、超时、5xx 一律不记，
//    否则恢复网络后这首歌永远是占位图。

import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';

import '../models/music_track.dart';
import 'artwork_reader.dart';
import 'music_api_service.dart';

class MusicCoverCache {
  MusicCoverCache._();

  static final MusicCoverCache instance = MusicCoverCache._();

  /// 当前登录身份。由 `MusicPlayerProvider` 注入（本文件拿不到设置），
  /// 返回 null = 还没登录，此时不发请求、也不记负缓存。
  ///
  /// 2026-12-15：改成 setter —— 注入时顺带 bump [credentialsRevision]。
  /// 冷启动时列表行比 provider.init() 注入凭据更早建好，第一次 [get] 拿到 null
  /// 且不记缓存（对的），但之前没人再触发重取 —— 列表封面要等点播一首才出来。
  ({String userId, String clientSessionId})? Function()? _credentials;
  ({String userId, String clientSessionId})? Function()? get credentials =>
      _credentials;
  set credentials(({String userId, String clientSessionId})? Function()? v) {
    _credentials = v;
    notifyCredentialsChanged();
  }

  /// 身份可能变了（注入 / 登录 / 换账号）时 +1。还没拿到图的界面监听它重取一次；
  /// 已缓存的走内存/磁盘，不重复联网。
  final ValueNotifier<int> credentialsRevision = ValueNotifier<int>(0);

  void notifyCredentialsChanged() => credentialsRevision.value++;

  /// 内存 LRU。value 为 null = 已确认没封面。
  final Map<String, Uint8List?> _mem = <String, Uint8List?>{};
  static const int _memMax = 120;

  /// 同一首同时被多处请求（列表行 + 播放器 + 通知栏）时只发一次。
  final Map<String, Future<Uint8List?>> _inflight = <String, Future<Uint8List?>>{};

  Directory? _dir;

  /// 同步窥一眼内存里有没有（给 build 首帧用，避免先闪一下占位图）。
  Uint8List? peek(String serverId) => _mem[serverId];

  /// 取封面（已缩放成 ≤512 的 PNG，可直接给通知栏 / 小组件）。没有返回 null。
  Future<Uint8List?> get(MusicTrack track) {
    final id = track.serverId;
    if (!track.isServer || id.isEmpty) return Future<Uint8List?>.value(null);
    if (_mem.containsKey(id)) {
      final v = _mem.remove(id);
      _mem[id] = v; // 挪到队尾 = 最近使用
      return Future<Uint8List?>.value(v);
    }
    final running = _inflight[id];
    if (running != null) return running;
    final f = _load(track).whenComplete(() => _inflight.remove(id));
    _inflight[id] = f;
    return f;
  }

  void _put(String id, Uint8List? bytes) {
    _mem.remove(id);
    _mem[id] = bytes;
    while (_mem.length > _memMax) {
      _mem.remove(_mem.keys.first);
    }
  }

  Future<Directory> _coverDir() async {
    final cached = _dir;
    if (cached != null) return cached;
    final base = await getApplicationSupportDirectory();
    final d = Directory('${base.path}${Platform.pathSeparator}music_covers');
    await d.create(recursive: true);
    _dir = d;
    return d;
  }

  Future<Uint8List?> _load(MusicTrack track) async {
    final id = track.serverId;
    // serverId 只含十六进制字符（服务端 randomUUID 去横线），防御性过滤一次再拼文件名。
    final safe = id.replaceAll(RegExp(r'[^A-Za-z0-9_-]'), '_');
    File? img;
    File? none;
    try {
      final dir = await _coverDir();
      img = File('${dir.path}${Platform.pathSeparator}$safe.png');
      none = File('${dir.path}${Platform.pathSeparator}$safe.none');
      if (await img.exists()) {
        final bytes = await img.readAsBytes();
        if (bytes.isNotEmpty) {
          _put(id, bytes);
          return bytes;
        }
      }
      if (await none.exists()) {
        _put(id, null);
        return null;
      }
    } catch (e) {
      debugPrint('[MusicCover] 读本地缓存失败 $id: $e');
    }

    if (!track.hasCover) {
      _put(id, null);
      return null;
    }

    final cred = credentials?.call();
    if (cred == null || cred.userId.isEmpty) return null;

    final Uint8List? raw;
    try {
      raw = await MusicApiService.instance.fetchCover(
        userId: cred.userId,
        clientSessionId: cred.clientSessionId,
        serverId: id,
      );
    } catch (e) {
      // 断网 / 超时 / 5xx：不记负缓存，下次再试。
      debugPrint('[MusicCover] 拉封面失败 $id: $e');
      return null;
    }

    if (raw == null) {
      _put(id, null);
      try {
        await none?.writeAsString('', flush: true);
      } catch (_) {}
      return null;
    }

    // 和本地歌同一条处理：缩到 ≤512 的 PNG（通知栏 / 小组件有 Binder 1 MB 上限，
    // 原因见 ArtworkReader.scaleToPng）。解不开就当这次没拿到，不写负缓存。
    final scaled = await ArtworkReader.scaleToPng(raw);
    if (scaled == null || scaled.isEmpty) return null;
    _put(id, scaled);
    try {
      if (img != null) {
        final tmp = File('${img.path}.tmp');
        await tmp.writeAsBytes(scaled, flush: true);
        await tmp.rename(img.path);
      }
    } catch (e) {
      debugPrint('[MusicCover] 封面落盘失败 $id: $e');
    }
    return scaled;
  }
}
