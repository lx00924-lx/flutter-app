import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';

import '../models/music_track.dart';

/// 服务器曲目的本地缓存。
///
/// 用户 2026-11-29 定的三条：
/// 1. **首次播放就缓存**（不管当时是 WiFi 还是流量）；
/// 2. 缓存上限**可调**，超了就按最久没听过的删；
/// 3. 「下载」= 把缓存**提升**成一份永久文件，放进系统的音乐目录 ——
///    这一步之后它就不再受缓存上限约束了。
///
/// 缓存键用 `sha256`（服务端算好的内容哈希），不是曲目 id。这样同一首歌在
/// 两台设备、甚至删了重传之后，仍然命中同一份缓存；而用 id 的话重传一次就白下。
///
/// ⚠️ 2026-12-19：Android 默认 `engine_mode=native` 后，云歌播放缓存已换成原生
/// `native_music_cache`（SimpleCache）；这里的 `music_cache` **只服务于 Dart 回退和 Windows**。
/// 旧文件保留在盘上但**不参与当前原生配额、不自动淘汰/清理，也不算进设置页「音乐缓存」**。
/// 用户 22:55 决定 Dart 回退先保留；以后要删这份旧缓存或这段 Dart 缓存逻辑时先提醒用户。
///
/// ⚠️ 放 `getApplicationSupportDirectory()` 而不是 `getTemporaryDirectory()`：
/// 后者在 Windows 上是全用户共享的 `%TEMP%`（见 storage_path_service 的注释），
/// 在 Android 上也会被系统"存储空间不足"时优先清掉 —— 缓存被清是小事，
/// 但用户会看到"明明听过却要重新下"。
class MusicCacheService {
  MusicCacheService._();

  static final MusicCacheService instance = MusicCacheService._();

  /// 默认上限 512 MB。够放一百多首正常码率的歌，又不至于把小存储手机塞满。
  static const int defaultCapBytes = 512 * 1024 * 1024;

  Directory? _dir;

  Future<Directory> _cacheDir() async {
    if (_dir != null) return _dir!;
    final base = await getApplicationSupportDirectory();
    final dir = Directory('${base.path}/music_cache');
    if (!await dir.exists()) {
      await dir.create(recursive: true);
    }
    _dir = dir;
    return dir;
  }

  /// 一首服务器曲目的缓存文件。
  ///
  /// 缓存键的取法有讲究：优先 `sha256`，没有就退回 `serverId` —— 后者只在
  /// 服务端还没算哈希的老数据上出现，属于兜底而不是常态。
  Future<File> cacheFileFor(MusicTrack track) async {
    final dir = await _cacheDir();
    final ext = _extensionFor(track);
    return File('${dir.path}/${keyOf(track)}$ext');
  }

  String _extensionFor(MusicTrack track) {
    if (track.mime.contains('mpeg')) return '.mp3';
    if (track.mime.contains('mp4')) return '.m4a';
    if (track.mime.contains('flac')) return '.flac';
    if (track.mime.contains('ogg')) return '.ogg';
    if (track.mime.contains('opus')) return '.opus';
    if (track.mime.contains('wav')) return '.wav';
    if (track.mime.contains('aac')) return '.aac';
    return '.mp3';
  }

  /// 已经缓存好了吗（用于界面上那个"已缓存"标记，以及决定要不要走网络）。
  Future<bool> isCached(MusicTrack track) async {
    if (!track.isServer) return false;
    final file = await cacheFileFor(track);
    return file.exists();
  }

  /// 缓存总占用（字节）。
  Future<int> totalBytes() async {
    final dir = await _cacheDir();
    if (!await dir.exists()) return 0;
    var total = 0;
    await for (final entity in dir.list(followLinks: false)) {
      if (entity is File) {
        try {
          total += await entity.length();
        } catch (_) {
          // 文件刚好被删掉：跳过，别让统计失败
        }
      }
    }
    return total;
  }

  /// 按上限清理，保留最久没听的那一头。
  ///
  /// "最久没听"用 `lastModified` 判断 —— 每次播放前会 [touch]，所以它是"最后
  /// 一次播放时间"而不是"下载时间"。不用 `lastAccess`：Android 上很多分区
  /// 挂载时就关了 atime，读出来永远是同一个值，清理就会变成随机删。
  ///
  /// 返回删掉的字节数（0 表示没超、没删）。
  Future<int> enforceCap(int capBytes) async {
    if (capBytes <= 0) return 0; // 0 = 不限制（用户可以选择关掉上限）
    final dir = await _cacheDir();
    if (!await dir.exists()) return 0;

    final files = <File>[];
    await for (final entity in dir.list(followLinks: false)) {
      if (entity is File) files.add(entity);
    }
    var total = 0;
    for (final f in files) {
      try {
        total += await f.length();
      } catch (_) {}
    }
    if (total <= capBytes) return 0;

    // 按"最久没听"排。这里**不能抛**：调用方是 `unawaited(_enforceCacheCap())`，
    // 异常会被直接吞掉 —— 表现为「缓存早超上限了，但一个文件都没清掉，界面也不知道」。
    // 排序那一刻文件被删（系统清理 / 用户删歌）就拿不到 mtime，当成最老优先删。
    DateTime mtimeOf(File f) {
      try {
        return f.statSync().modified;
      } catch (_) {
        return DateTime.fromMillisecondsSinceEpoch(0);
      }
    }

    files.sort((a, b) {
      return mtimeOf(a).compareTo(mtimeOf(b)); // 最老的在前
    });

    var freed = 0;
    for (final f in files) {
      if (total - freed <= capBytes) break;
      try {
        final size = await f.length();
        await f.delete();
        freed += size;
      } catch (e) {
        debugPrint('[MusicCache] 删除失败 ${f.path}: $e');
      }
    }
    return freed;
  }

  /// 播放前打个"最后使用时间"标记，给上面的 LRU 用。
  Future<void> touch(MusicTrack track) async {
    if (!track.isServer) return;
    try {
      final file = await cacheFileFor(track);
      if (await file.exists()) {
        await file.setLastModified(DateTime.now());
      }
    } catch (e) {
      debugPrint('[MusicCache] 更新访问时间失败: $e');
    }
  }

  /// 清空全部音乐缓存，**返回实际删掉的文件数**。
  ///
  /// ⚠️ **当前没有任何 UI 入口**（2026-11-30 查证）。设置页那个「清空缓存」
  /// 按钮走的是 `StoragePathService.clearCache()`，清的是**整个 App 缓存目录**，
  /// 不是只清音乐。
  ///
  /// 保留它是因为「只清音乐缓存」是个合理需求（用户能把上限调小、也可能想
  /// 手动清干净），但要不要在设置页加一个单独按钮是**产品决策**，等用户定。
  /// 在那之前它在这里等着，不假装已经被使用。
  ///
  /// ## 为什么返回 int 而不是 void
  ///
  /// 原来是 `Future<void>` + `catch (_) {}` —— 删失败**什么都不说**。
  /// 用户点完看到缓存标记清了、以为干净了，磁盘上文件其实还在。
  /// 那正是「坏的链路假装自己是好的」。
  ///
  /// 现在：成功计数 + 失败单独打日志。调用方拿到 0 就该怀疑有问题。
  Future<int> clearAll() async {
    final dir = await _cacheDir();
    if (!await dir.exists()) return 0;
    var deleted = 0;
    var failed = 0;
    await for (final entity in dir.list(followLinks: false)) {
      if (entity is File) {
        try {
          await entity.delete();
          deleted++;
        } catch (e) {
          // 不吞：删不掉要留痕，否则「清空了」是假的。
          failed++;
          debugPrint('[MusicCache] 删除失败 ${entity.path}: $e');
        }
      }
    }
    if (failed > 0) {
      debugPrint('[MusicCache] 清空完成但有 $failed 个删不掉（成功 $deleted 个）');
    }
    return deleted;
  }

  /// 缓存目录本身。给"已缓存"标记的批量扫描用 —— 逐个文件问 `exists()` 的话，
  /// 几百首的列表就是几百次磁盘调用。
  Future<Directory> directory() => _cacheDir();

  /// 缓存键的取法（和 [cacheFileFor] 里那一行必须一致）。
  String keyOf(MusicTrack track) =>
      track.sha256.isNotEmpty ? track.sha256 : 'id_${track.serverId}';

  /// 缓存文件路径（给"下载到音乐目录"用）。没缓存时返回 null。
  Future<String?> cachedPathOf(MusicTrack track) async {
    if (!track.isServer) return null;
    final file = await cacheFileFor(track);
    return await file.exists() ? file.path : null;
  }

  /// 「下载」= 把缓存**拷**一份到系统音乐目录，之后不再受缓存上限约束。
  ///
  /// 为什么是拷而不是移：移走的话缓存就空了，下次播放又得重新下 —— 但用户
  /// 点「下载」想要的是"这首歌现在归我了"，不是"把缓存腾出来"。
  /// 多占一份是明码标价的代价，界面上也写清楚了。
  ///
  /// 返回落地文件的绝对路径；没缓存 / 写不进去时返回 null 并说明原因。
  /// ⚠️ 不自己造目录树，也不用 MediaStore —— 那需要额外的权限与 API 分支；
  ///    `/storage/emulated/0/Music/lx` 在给了 MANAGE_EXTERNAL_STORAGE 的机器上
  ///    直接可写（App 里已经有这个权限，见 bridge_script_helper 的同款做法）。
  ///    （2026-12-16 晚：和 `MusicPlayerProvider._resolveDownloadDir` 的默认
  ///    下载目录对齐，从 Music 根目录挪进 `lx` 子目录。）
  Future<({String? path, String? error})> exportToMusicFolder(
      MusicTrack track) async {
    // 这个路径是 Android 的公共音乐目录。Windows 上没这条路径，而且那边本来
    // 就不做缓存（见 MusicPlayerProvider._buildSource），走不到这里。
    if (kIsWeb || !Platform.isAndroid) {
      return (path: null, error: '当前平台不支持下载到音乐目录');
    }
    final source = await cachedPathOf(track);
    if (source == null) {
      return (path: null, error: '这首歌还没缓存过，先播一遍再下载');
    }
    try {
      final dir = Directory(_publicMusicDir);
      if (!await dir.exists()) {
        await dir.create(recursive: true);
      }
      final name = _safeFileName(track);
      var target = File('${dir.path}/$name');
      // 同名但内容不同（比如同名不同版本）时加序号，绝不静默覆盖用户已有的歌。
      if (await target.exists()) {
        final suffix = _extensionFor(track);
        final base = name.substring(0, name.length - suffix.length);
        var i = 2;
        while (await target.exists()) {
          target = File('${dir.path}/$base ($i)$suffix');
          i++;
        }
      }
      await File(source).copy(target.path);
      return (path: target.path, error: null);
    } catch (e) {
      debugPrint('[MusicCache] 导出到音乐目录失败: $e');
      return (path: null, error: '写入音乐目录失败：$e');
    }
  }

  static const String _publicMusicDir = '/storage/emulated/0/Music/lx';

  /// 给文件起个能看懂的名字：`歌手 - 歌名.mp3`，没有歌手就只用歌名。
  ///
  /// 必须过滤路径分隔符和 Windows 那批非法字符 —— 歌名是从服务器来的，
  /// 里面有 `/` 或 `:` 会把 copy 写到别处，或者直接抛异常。
  String _safeFileName(MusicTrack track) {
    String clean(String s) => s
        .replaceAll(RegExp(r'[\\/:*?"<>|\x00-\x1F]'), '_')
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim();
    final title = clean(track.title).isEmpty ? '未命名' : clean(track.title);
    final artist = clean(track.artist);
    final base = artist.isEmpty ? title : '$artist - $title';
    return '$base${_extensionFor(track)}';
  }
}
