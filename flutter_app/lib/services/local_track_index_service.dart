import 'dart:io';

import 'package:flutter/foundation.dart';

/// 「本地已有」索引：文件字节数 → 文件路径。
///
/// ## 为什么只看 size（所有者 2026-12-13 拍板）
///
/// 云端曲目带服务端记录的 `size`，与本地文件字节数**完全相等**即视为同一首。
/// 不看文件名（用户可能改过名）、不看时长（读时长要开解码器，几千首太慢）。
/// 不算 sha256：那需要 `crypto` 读全文件，且所有者未批准为此读内容。
///
/// ## ⚠️ 必须排除缓存目录
///
/// `MusicCacheService` 的缓存文件是「播过一次」的副本，size 与云端记录完全相同。
/// 不排除的话每首听过的歌都会被认成「已下载」，而那份会被 LRU 淘汰 —— 假成功。
///
/// 只读 `File.length()`，**从不读文件内容**。
class LocalTrackIndexService extends ChangeNotifier {
  LocalTrackIndexService._();

  static final LocalTrackIndexService instance = LocalTrackIndexService._();

  /// 与曲库导入认的扩展名一致；`.part` 等半成品自然被排除。
  static const Set<String> _audioExts = {
    '.mp3', '.flac', '.m4a', '.aac', '.ogg', '.opus', '.wav',
  };

  /// 递归深度上限：防止用户把 `/storage/emulated/0` 当文件夹加进来时把整机扫一遍。
  static const int maxDepth = 6;

  /// 单次扫描最多看多少个音频文件，超了就截断（保留已扫到的部分）。
  static const int maxFiles = 20000;

  Map<int, String> _index = {};
  DateTime? _scannedAt;

  /// 同一时间只跑一次重建：重建由多个时机触发（启动 / 导入 / 刷新曲库 / 下载完成），
  /// 叠着跑既浪费 IO，后完成的旧结果还可能盖掉新结果。
  bool _running = false;

  /// size → 文件路径。没有返回 null。
  String? pathOf(int size) => size > 0 ? _index[size] : null;

  bool has(int size) => pathOf(size) != null;

  int get count => _index.length;

  DateTime? get scannedAt => _scannedAt;

  /// 去掉一条（播放前发现文件已经不在了时用），不必等下一次整次重建。
  void forget(int size) {
    if (_index.remove(size) != null) notifyListeners();
  }

  Future<void> clear() async {
    _index = {};
    _scannedAt = null;
    notifyListeners();
  }

  /// 重建索引。拿不到目录 / 没权限时**不抛**，只记日志并保留旧索引。
  ///
  /// 调用方不 await 也安全；正在跑时再调直接返回。
  Future<void> rebuild({
    required List<String> folders,
    required String downloadDir,
    required String excludeDir,
  }) async {
    if (_running) return;
    _running = true;
    try {
      final exclude = _norm(excludeDir);
      bool isExcluded(String p) {
        if (exclude.isEmpty) return false;
        final n = _norm(p);
        return n == exclude || n.startsWith('$exclude/');
      }

      final next = <int, String>{};
      var visited = 0;
      var truncated = false;
      // 2026-12-17：Android 把整个 Music 加进 folders、downloadDir 是它下面的
      // Music/lx —— 从 Music 递归时会把 Music/lx 再走一遍（同 path 不会改结果，
      // 但白读一遍目录）。记住已走过的目录，重复的直接跳过。
      final walkedDirs = <String>{};

      Future<void> walk(Directory dir, int depth) async {
        if (truncated || depth > maxDepth) return;
        // 缓存目录及其所有子目录整棵跳过（见类注释）。
        if (isExcluded(dir.path)) return;
        if (!walkedDirs.add(_norm(dir.path))) return;
        List<FileSystemEntity> entries;
        try {
          entries = await dir.list(followLinks: false).toList();
        } catch (e) {
          // 没权限 / 坏链接：跳过这一个目录，不中断整次扫描。
          debugPrint('[LocalIndex] 读目录失败，跳过 ${dir.path}: $e');
          return;
        }
        for (final e in entries) {
          if (visited >= maxFiles) {
            truncated = true;
            return;
          }
          final name = e.path.replaceAll('\\', '/').split('/').last;
          if (e is Directory) {
            // 隐藏目录（.thumbnails / .trash 之类）是系统噪音。
            if (name.startsWith('.')) continue;
            await walk(e, depth + 1);
            if (truncated) return;
            continue;
          }
          if (e is! File) continue;
          final dot = name.lastIndexOf('.');
          if (dot < 0) continue;
          if (!_audioExts.contains(name.substring(dot).toLowerCase())) continue;
          if (isExcluded(e.path)) continue;
          visited++;
          int len;
          try {
            len = await e.length();
          } catch (_) {
            // 单个文件读长度失败（扫描途中被删 / 无权限）：跳过，不中断整次扫描。
            continue;
          }
          if (len <= 0) continue;
          final prev = next[len];
          if (prev == null) {
            next[len] = e.path;
          } else if (_norm(prev) != _norm(e.path)) {
            // size 冲突保留**第一个**：遍历顺序固定时结果稳定，
            // 覆盖成最后一个会让每次重建认到的文件不一样。
            debugPrint('[LocalIndex] size 冲突 $len：保留 $prev，忽略 ${e.path}');
          }
        }
      }

      // 下载目录排第一：size 冲突时优先认自己下的那份。
      final seenRoots = <String>{};
      for (final raw in [downloadDir, ...folders]) {
        final root = raw.trim();
        if (root.isEmpty || !seenRoots.add(_norm(root))) continue;
        if (isExcluded(root)) continue;
        final dir = Directory(root);
        try {
          if (!await dir.exists()) continue;
        } catch (_) {
          continue;
        }
        await walk(dir, 0);
        if (truncated) break;
      }
      if (truncated) {
        debugPrint('[LocalIndex] 已达 $maxFiles 个文件上限，扫描截断（已扫到的仍生效）');
      }

      _index = next;
      _scannedAt = DateTime.now();
      debugPrint('[LocalIndex] 重建完成：${_index.length} 个');
      notifyListeners();
    } catch (e) {
      // 兜底：任何意外都保留旧索引，不外抛（调用方多半没 await）。
      debugPrint('[LocalIndex] 重建失败，保留旧索引: $e');
    } finally {
      _running = false;
    }
  }

  /// 统一分隔符、去末尾斜杠、转小写，只用于比较（Windows 路径大小写不敏感）。
  static String _norm(String p) {
    var s = p.trim().replaceAll('\\', '/').toLowerCase();
    while (s.length > 1 && s.endsWith('/')) {
      s = s.substring(0, s.length - 1);
    }
    return s;
  }
}
