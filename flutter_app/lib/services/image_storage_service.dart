import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';

import 'storage_path_service.dart';

/// 原图迁移的进度与结果。
///
/// [completed] 只有在旧目录里已经没有任何待搬文件时才为 true。
/// 单张失败不算完成：标记会保留，下次启动 / 手动重试继续搬。
class ImageMigrationResult {
  const ImageMigrationResult({
    required this.completed,
    required this.movedCount,
    required this.totalCount,
    required this.failedCount,
    this.errors = const <String>[],
  });

  final bool completed;
  final int movedCount;
  final int totalCount;
  final int failedCount;
  final List<String> errors;
}

/// 原图迁移的纯文件系统实现（不依赖 path_provider，方便单元测试）。
///
/// 设计约束（#70）：
/// - 移动不是复制：单卷先 rename；跨卷才 copy → 校验 → 原子改名 → 再删源；
/// - 任何时刻源文件或目标文件至少有一份完整副本，不能留下半张图；
/// - 标记必须在动手搬之前落盘（flush:true），中途被杀下次能继续；
/// - 单张失败只记录不抛，源文件原样保留，标记不清，下次重试；
/// - 第一遍搬完后再扫一遍源目录，捞走迁移期间新落下的文件。
class LegacyImageMigrator {
  static const String markerFileName = '.images_migration_v1.json';
  static const String partSuffix = '.lximgpart';

  /// 把 [sourceDirs] 下的文件迁进 [targetDir]。
  ///
  /// [markerFile] 记录上次未完成的源目录；存在时会把里面的源目录一并纳入，
  /// 即使这次设置里的缓存路径已经变了也能继续搬旧位置。
  static Future<ImageMigrationResult> migrate({
    required Directory targetDir,
    required List<Directory> sourceDirs,
    required File markerFile,
    void Function(int moved, int total)? onProgress,
  }) async {
    final targetAbs = Directory(targetDir.absolute.path);
    await targetAbs.create(recursive: true);

    final hadMarker = await markerFile.exists();
    final savedSources = await _readMarkerSources(markerFile);
    final roots = <Directory>[];
    final seenRoots = <String>{};
    for (final dir in <Directory>[
      ...sourceDirs,
      ...savedSources.map(Directory.new)
    ]) {
      final abs = Directory(dir.absolute.path);
      final key = _pathKey(abs.path);
      if (key == _pathKey(targetAbs.path)) continue;
      if (seenRoots.add(key)) roots.add(abs);
    }

    var pending = await _collectPending(roots);
    if (pending.isEmpty) {
      if (hadMarker) {
        try {
          await markerFile.delete();
        } catch (_) {}
      }
      onProgress?.call(0, 0);
      return const ImageMigrationResult(
        completed: true,
        movedCount: 0,
        totalCount: 0,
        failedCount: 0,
      );
    }

    // 标记先于任何移动落盘。写不了标记就不搬 —— 否则中途被杀会变成
    // 「旧目录少一半、新目录多一半、下次却不知道发生过什么」。
    if (!await markerFile.parent.exists()) {
      await markerFile.parent.create(recursive: true);
    }
    await markerFile.writeAsString(
      jsonEncode({
        'version': 1,
        'target': targetAbs.path,
        'sources': roots.map((d) => d.path).toList(),
        'startedAt': DateTime.now().millisecondsSinceEpoch,
      }),
      flush: true,
    );

    var total = pending.length;
    var moved = 0;
    onProgress?.call(moved, total);
    var errors = <String>[];
    errors = await _runPass(
      pending: pending,
      targetDir: targetAbs,
      onSuccess: () {
        moved++;
        onProgress?.call(moved, total);
      },
    );

    // 第二遍兜底：迁移期间后台新落下的、或第一遍因短暂占用没搬走的。
    var remaining = await _collectPending(roots);
    if (remaining.isNotEmpty) {
      final extra = remaining.length;
      total += extra;
      onProgress?.call(moved, total);
      errors = await _runPass(
        pending: remaining,
        targetDir: targetAbs,
        onSuccess: () {
          moved++;
          onProgress?.call(moved, total);
        },
      );
      remaining = await _collectPending(roots);
    }

    if (remaining.isNotEmpty) {
      final detail = errors.isEmpty
          ? '还有 ${remaining.length} 个原图文件没有迁完'
          : errors.take(3).join('；');
      return ImageMigrationResult(
        completed: false,
        movedCount: moved,
        totalCount: total,
        failedCount: remaining.length,
        errors: <String>[...errors, if (errors.isEmpty) detail],
      );
    }

    try {
      await markerFile.delete();
    } catch (_) {}
    return ImageMigrationResult(
      completed: true,
      movedCount: moved,
      totalCount: total,
      failedCount: 0,
    );
  }

  static Future<List<String>> _runPass({
    required List<_PendingImageFile> pending,
    required Directory targetDir,
    required void Function() onSuccess,
  }) async {
    final errors = <String>[];
    for (final item in pending) {
      final err = await _moveOne(item, targetDir);
      if (err == null) {
        onSuccess();
      } else {
        errors.add(err);
        debugPrint('[Images] 原图迁移单张失败（保留源文件，稍后重试）: $err');
      }
    }
    return errors;
  }

  /// 返回 null 表示成功（目标已完整落地且源文件已清理），否则返回失败原因。
  static Future<String?> _moveOne(
      _PendingImageFile item, Directory targetDir) async {
    final source = item.file;
    final relative = item.relativePath;
    final sep = Platform.pathSeparator;
    final destPath = '${targetDir.path}$sep${relative.replaceAll('/', sep)}';
    final dest = File(destPath);
    final tmp = File('$destPath$partSuffix');
    try {
      if (await dest.exists()) {
        if (await _sameContent(source, dest)) {
          // 上次可能已经拷到目标、还没来得及删源：确认内容一致后才删源。
          await source.delete();
          return null;
        }
        return '$relative：目标已有同名但内容不同的文件，保留两份未覆盖';
      }

      await dest.parent.create(recursive: true);

      // 上次跨卷复制可能已经留下完整临时文件：内容一致就直接原子改名、删源；
      // 内容不一致的半成品先清掉，绝不让它挡住后面的正常迁移。
      if (await tmp.exists()) {
        if (await _sameContent(source, tmp)) {
          await tmp.rename(destPath);
          await source.delete();
          return null;
        }
        try {
          await tmp.delete();
        } catch (_) {}
      }

      // 同卷：一次原子 rename，既搬走又删除，不存在半份状态。
      try {
        await source.rename(destPath);
        return null;
      } on FileSystemException {
        // 跨卷或无 rename 权限：走「复制到临时文件 → 校验 → 原子改名 → 删源」。
      }

      await source.copy(tmp.path);
      if (!await _sameContent(source, tmp)) {
        try {
          await tmp.delete();
        } catch (_) {}
        return '$relative：复制后的目标文件校验不一致，源文件未删';
      }
      // 先让完整副本出现在最终路径，再删源；中途断电最坏是源和目标各一份。
      await tmp.rename(destPath);
      await source.delete();
      return null;
    } catch (e) {
      // 清理本次可能留下的半成品临时文件；源文件始终不动。
      try {
        if (await tmp.exists()) await tmp.delete();
      } catch (_) {}
      return '$relative：$e';
    }
  }

  static Future<bool> _sameContent(File a, File b) async {
    try {
      if (!await a.exists() || !await b.exists()) return false;
      if (await a.length() != await b.length()) return false;
      final ab = await a.readAsBytes();
      final bb = await b.readAsBytes();
      if (ab.length != bb.length) return false;
      for (var i = 0; i < ab.length; i++) {
        if (ab[i] != bb[i]) return false;
      }
      return true;
    } catch (_) {
      return false;
    }
  }

  /// 收集源目录下所有普通文件（递归，不跟随链接）。已经搬空的目录返回空。
  static Future<List<_PendingImageFile>> _collectPending(
      List<Directory> roots) async {
    final out = <_PendingImageFile>[];
    for (final root in roots) {
      try {
        if (!await root.exists()) continue;
        final rootPath = root.path;
        await for (final entity
            in root.list(recursive: true, followLinks: false)) {
          if (entity is! File) continue;
          var rel =
              entity.path.substring(rootPath.length).replaceAll('\\', '/');
          while (rel.startsWith('/')) {
            rel = rel.substring(1);
          }
          if (rel.isEmpty) continue;
          if (rel.endsWith(partSuffix)) continue;
          // 非法相对路径不搬（避免 ../ 之类越界覆盖）。
          if (rel
              .split('/')
              .any((seg) => seg == '..' || seg == '.' || seg.isEmpty)) {
            continue;
          }
          out.add(_PendingImageFile(file: entity, relativePath: rel));
        }
      } catch (e) {
        // 不能吞掉：源目录存在却读不了时若当成「没有待搬文件」，会误清标记、
        // 假装迁移完成。抛给上层保留标记并显示失败，等下次重试。
        throw FileSystemException('扫描旧原图目录失败：${root.path}（$e）', root.path);
      }
    }
    return out;
  }

  static Future<List<String>> _readMarkerSources(File markerFile) async {
    try {
      if (!await markerFile.exists()) return const <String>[];
      final decoded = jsonDecode(await markerFile.readAsString());
      if (decoded is! Map) return const <String>[];
      final list = decoded['sources'];
      if (list is! List) return const <String>[];
      return list
          .map((e) => e.toString())
          .where((e) => e.trim().isNotEmpty)
          .toList(growable: false);
    } catch (_) {
      return const <String>[];
    }
  }

  static String _pathKey(String path) {
    var s = path.replaceAll('\\', '/');
    while (s.length > 1 && s.endsWith('/')) {
      s = s.substring(0, s.length - 1);
    }
    return Platform.isWindows ? s.toLowerCase() : s;
  }
}

class _PendingImageFile {
  const _PendingImageFile({required this.file, required this.relativePath});

  final File file;
  final String relativePath;
}

/// 旧消息里的 `#localPath=` 可能仍指向旧缓存目录；原图迁走后按文件名到
/// 新持久目录找。纯函数版本给单元测试直接调用。
String resolveLegacyImagePathSync({
  required String rawPath,
  required String imagesDirPath,
  required bool Function(String path) exists,
}) {
  final raw = rawPath.trim();
  if (raw.isEmpty) return rawPath;
  try {
    if (exists(raw)) return raw;
  } catch (_) {}

  // 只映射旧图片目录里的路径（`.../images/文件名`），不随便拿任意绝对路径
  // 的尾名去碰运气 —— 那样可能把用户手工选的别处文件误认成原图。
  final normalized = raw.replaceAll('\\', '/');
  if (!normalized.contains('/images/')) return rawPath;
  final name = normalized.split('/').last;
  if (name.isEmpty ||
      name == '.' ||
      name == '..' ||
      name.endsWith(LegacyImageMigrator.partSuffix)) {
    return rawPath;
  }
  final sep = Platform.pathSeparator;
  final candidate = '$imagesDirPath$sep$name';
  try {
    if (exists(candidate)) return candidate;
  } catch (_) {}
  return rawPath;
}

enum ImageMigrationPhase { idle, running, failed }

@immutable
class ImageMigrationStatus {
  const ImageMigrationStatus({
    this.phase = ImageMigrationPhase.idle,
    this.moved = 0,
    this.total = 0,
    this.error = '',
  });

  final ImageMigrationPhase phase;
  final int moved;
  final int total;
  final String error;
}

/// App 级原图存储与启动迁移控制器。
///
/// 新原图统一写 `${getApplicationSupportDirectory()}/images`：Android 上实际是
/// `/data/user/0/com.lx.app/files/images`（不是 `files/files/images`），Windows 上
/// 是 `%APPDATA%\LxAI Team\LxAI\images`。它不在 cache 下，清缓存 / 改缓存路径都不碰。
class ImageStorageService extends ChangeNotifier {
  ImageStorageService._();

  static final ImageStorageService instance = ImageStorageService._();

  Directory? _imagesDir;
  ImageMigrationStatus _status = const ImageMigrationStatus();
  Future<void>? _inFlight;

  // ── #17 跨端原图缓存：按 mediaId 命名（media_<sha256>.<ext>）──
  //
  // 存在同一份持久目录里（不是缓存目录，清缓存不会丢），文件名带 media_ 前缀，
  // 和本机自己选图落盘的 raw_/gallery_ 文件互不冲突。
  final Map<String, String> _mediaPathIndex = <String, String>{};
  bool _mediaIndexLoaded = false;
  static final RegExp _mediaIdPattern = RegExp(r'^[0-9a-f]{64}$');

  ImageMigrationStatus get status => _status;
  bool get isInitialized => _imagesDir != null;

  Future<void> ensureInitialized() async {
    if (_imagesDir != null) return;
    final dir = await StoragePathService.instance.getImagesDirectory();
    _imagesDir = dir;
  }

  void _ensureMediaIndex() {
    if (_mediaIndexLoaded) return;
    final dir = _imagesDir;
    if (dir == null) return;
    _mediaIndexLoaded = true;
    try {
      for (final entity in dir.listSync()) {
        if (entity is! File) continue;
        final name = entity.path.split(Platform.pathSeparator).last;
        if (!name.startsWith('media_')) continue;
        final rest = name.substring(6);
        final dot = rest.indexOf('.');
        final id = dot < 0 ? rest : rest.substring(0, dot);
        if (_mediaIdPattern.hasMatch(id)) _mediaPathIndex[id] = entity.path;
      }
    } catch (_) {}
  }

  /// 本地是否已经有这张跨端原图；有就返回路径（同步，UI 构建时可用）。
  String? resolveMediaPathSync(String mediaId) {
    _ensureMediaIndex();
    final path = _mediaPathIndex[mediaId];
    if (path == null) return null;
    if (File(path).existsSync()) return path;
    _mediaPathIndex.remove(mediaId);
    return null;
  }

  /// 保存下载回来的原图，按字节头选扩展名。
  Future<String?> saveMediaBytes(String mediaId, Uint8List bytes) async {
    await ensureInitialized();
    final dir = _imagesDir;
    if (dir == null) return null;
    _ensureMediaIndex();
    final path = '${dir.path}${Platform.pathSeparator}media_$mediaId${_imageExtFromMagic(bytes)}';
    await File(path).writeAsBytes(bytes, flush: true);
    _mediaPathIndex[mediaId] = path;
    return path;
  }

  static String _imageExtFromMagic(Uint8List b) {
    if (b.length >= 3 && b[0] == 0xff && b[1] == 0xd8 && b[2] == 0xff) return '.jpg';
    if (b.length >= 8 && b[0] == 0x89 && b[1] == 0x50 && b[2] == 0x4e && b[3] == 0x47) return '.png';
    if (b.length >= 12 &&
        b[0] == 0x52 && b[1] == 0x49 && b[2] == 0x46 && b[3] == 0x46 &&
        b[8] == 0x57 && b[9] == 0x45 && b[10] == 0x42 && b[11] == 0x50) {
      return '.webp';
    }
    if (b.length >= 6 && b[0] == 0x47 && b[1] == 0x49 && b[2] == 0x46 && b[3] == 0x38) return '.gif';
    return '.img';
  }

  /// 当前生效的原图目录（只应在 ensureInitialized 之后调用）。
  Directory? get imagesDirOrNull => _imagesDir;

  /// 把旧消息里的路径解析成当前确实存在的文件；原路径在就优先用原路径。
  String? resolveExistingPath(String? rawPath) {
    if (rawPath == null || rawPath.isEmpty) return rawPath;
    final dir = _imagesDir;
    if (dir == null) return rawPath;
    return resolveLegacyImagePathSync(
      rawPath: rawPath,
      imagesDirPath: dir.path,
      exists: (p) => File(p).existsSync(),
    );
  }

  /// 启动时调用：把旧 `cache/images`（含自定义缓存路径和默认缓存路径）搬进
  /// 持久目录。没有旧文件时零开销直接返回；上次失败过的会在这里继续重试。
  Future<void> startStartupMigration() {
    final running = _inFlight;
    if (running != null) return running;
    final future = _runStartupMigration().whenComplete(() => _inFlight = null);
    _inFlight = future;
    return future;
  }

  Future<void> _runStartupMigration() async {
    try {
      await ensureInitialized();
      final targetDir = await StoragePathService.instance.getImagesDirectory();
      _imagesDir = targetDir;
      final support = await getApplicationSupportDirectory();
      final marker = File(
        '${support.path}${Platform.pathSeparator}${LegacyImageMigrator.markerFileName}',
      );
      final legacyDirs =
          await StoragePathService.instance.getLegacyImageDirectories();

      _setStatus(
          const ImageMigrationStatus(phase: ImageMigrationPhase.running));
      final result = await LegacyImageMigrator.migrate(
        targetDir: targetDir,
        sourceDirs: legacyDirs,
        markerFile: marker,
        onProgress: (moved, total) {
          if (total > 0 || _status.total > 0) {
            _setStatus(ImageMigrationStatus(
              phase: ImageMigrationPhase.running,
              moved: moved,
              total: total,
            ));
          }
        },
      );
      if (result.completed) {
        if (result.movedCount > 0) {
          debugPrint(
              '[Images] 原图迁移完成：已迁移 ${result.movedCount} 个文件 → ${targetDir.path}');
        }
        _setStatus(ImageMigrationStatus(
          moved: result.movedCount,
          total: result.totalCount,
        ));
      } else {
        final msg = result.errors.isEmpty ? '未知错误' : result.errors.join('；');
        debugPrint('[Images] 原图迁移未完成：$msg');
        _setStatus(ImageMigrationStatus(
          phase: ImageMigrationPhase.failed,
          moved: result.movedCount,
          total: result.totalCount,
          error: msg,
        ));
      }
    } catch (e) {
      debugPrint('[Images] 原图迁移异常: $e');
      _setStatus(ImageMigrationStatus(
        phase: ImageMigrationPhase.failed,
        moved: _status.moved,
        total: _status.total,
        error: e.toString(),
      ));
    }
  }

  /// 用户点了失败卡片上的「稍后」：先不挡界面；标记会留在磁盘，下次启动再试。
  void dismissFailure() {
    if (_status.phase != ImageMigrationPhase.failed) return;
    _setStatus(
        ImageMigrationStatus(moved: _status.moved, total: _status.total));
  }

  void _setStatus(ImageMigrationStatus next) {
    _status = next;
    notifyListeners();
  }
}
