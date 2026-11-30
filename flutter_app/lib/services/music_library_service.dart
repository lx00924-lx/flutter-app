import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:hive/hive.dart';
import 'package:uuid/uuid.dart';

import '../models/music_track.dart';

/// 曲库：管理曲目清单与文件选择，**不参与播放**。
///
/// 用户 2026-11-29 定的口径是「一个曲库、多个来源」，所以这里同时保存两类：
/// - **本地文件**：只记路径，不复制音频（避免悄悄占一份大空间）；
/// - **服务器曲目**：只记元数据 + 票据，音频按需流式播放并缓存（见
///   [MusicCacheService]）。
///
/// 两类的本地键不同（`tracks` / `serverTracks`），这样清空服务器缓存、
/// 重新拉列表时不会动到本地文件那部分。
class MusicLibraryService {
  MusicLibraryService._();

  static final MusicLibraryService instance = MusicLibraryService._();
  static const _boxName = 'music_library_box';
  static const _tracksKey = 'tracks';
  static const _serverTracksKey = 'serverTracks';
  static const _audioExtensions = <String>{
    'mp3',
    'm4a',
    'aac',
    'wav',
    'flac',
    'ogg',
    'opus',
  };

  Box? get _box => Hive.isBoxOpen(_boxName) ? Hive.box(_boxName) : null;

  Future<void> init() async {
    if (!Hive.isBoxOpen(_boxName)) {
      await Hive.openBox(_boxName);
    }
  }

  /// 本地文件曲目。
  List<MusicTrack> loadLocalTracks() {
    final value = _box?.get(_tracksKey);
    if (value is! List) return [];
    return value
        .whereType<Map>()
        .map(MusicTrack.fromMap)
        .where((track) => track.path.trim().isNotEmpty)
        .toList();
  }

  /// 服务器曲目（上一次拉到的列表）。
  ///
  /// 为什么缓存这一份：离线时要能看见曲库、要能播已缓存的那些歌。
  /// 票据会过期，播放前由 provider 负责刷新（[MusicTrack.ticketUsable]）。
  List<MusicTrack> loadServerTracks() {
    final value = _box?.get(_serverTracksKey);
    if (value is! List) return [];
    return value
        .whereType<Map>()
        .map(MusicTrack.fromMap)
        .where((track) => track.serverId.isNotEmpty)
        .toList();
  }

  /// 一个曲库：本地在前（不依赖网络），服务器在后。
  List<MusicTrack> loadTracks() => [...loadLocalTracks(), ...loadServerTracks()];

  Future<void> saveLocalTracks(List<MusicTrack> tracks) async {
    await init();
    await _box?.put(
      _tracksKey,
      tracks.map((track) => track.toMap()).toList(),
    );
  }

  Future<void> saveServerTracks(List<MusicTrack> tracks) async {
    await init();
    await _box?.put(
      _serverTracksKey,
      tracks.map((track) => track.toMap()).toList(),
    );
  }

  Future<List<MusicTrack>> pickAudioFiles() async {
    // FilePicker 返回前后都可能触发异步回调；先确保 Hive 已打开，
    // 否则首次从聊天页导入时 loadTracks() 会读到空库。
    await init();
    final result = await FilePicker.platform.pickFiles(
      type: FileType.custom,
      allowedExtensions: _audioExtensions.toList(),
      allowMultiple: true,
      withData: false,
    );
    if (result == null) return [];

    final existing = loadLocalTracks();
    final knownPaths = existing.map((track) => _normalize(track.path)).toSet();
    final added = <MusicTrack>[];
    for (final file in result.files) {
      final path = file.path?.trim() ?? '';
      if (path.isEmpty || !File(path).existsSync()) continue;
      if (!knownPaths.add(_normalize(path))) continue;
      final title = _titleFromPath(path);
      added.add(MusicTrack(
        id: const Uuid().v4(),
        path: path,
        title: title,
        addedAt: DateTime.now(),
      ));
    }
    if (added.isNotEmpty) {
      await saveLocalTracks([...existing, ...added]);
    }
    return added;
  }

  /// 选一个**文件夹**，把它（含子目录）里所有音频一次性加进曲库。
  ///
  /// 用户 2026-11-30 报「选择本地歌曲有问题，lg 是展示文件夹」，所以除了
  /// 逐首挑（[pickAudioFiles]），还得能整目录导入 —— 他的歌是按专辑/歌手
  /// 分文件夹放的，一首首点几百次不现实。
  ///
  /// 返回**新增的**那些（已存在同路径的会跳过，不会重复入库）。
  Future<List<MusicTrack>> pickAudioFolder() async {
    await init();
    // `getDirectoryPath` 而不是 `pickFiles(type: directory)`：后者在
    // file_picker 里只有在 `FileType.directory` 且非多选时才给路径，
    // 且部分平台会返回 null。`getDirectoryPath` 语义更直接。
    final dir = await FilePicker.platform.getDirectoryPath();
    if (dir == null || dir.trim().isEmpty) return [];
    return importFolder(dir);
  }

  /// 递归扫描 [dirPath] 下的音频并入库。**供 [pickAudioFolder] 与测试调用。**
  ///
  /// 扫盘策略（都是为了不把 App 卡住）：
  /// - 深度上限 [_maxScanDepth]，防止误选根目录时把整机扫一遍；
  /// - 单次上限 [_maxScanFiles]，几百首以外的不再收（用户真要更多可以分次导）；
  /// - 遇到无权限/坏链接的目录直接跳过，不中断整次导入。
  Future<List<MusicTrack>> importFolder(String dirPath) async {
    await init();
    final root = Directory(dirPath);
    if (!root.existsSync()) return [];

    final existing = loadLocalTracks();
    final knownPaths = existing.map((t) => _normalize(t.path)).toSet();
    final added = <MusicTrack>[];
    var scanned = 0;

    Future<void> walk(Directory dir, int depth) async {
      if (depth > _maxScanDepth || scanned >= _maxScanFiles) return;
      List<FileSystemEntity> entries;
      try {
        entries = dir.listSync(followLinks: false);
      } catch (_) {
        return; // 没权限的目录跳过，不影响其它
      }
      for (final e in entries) {
        if (scanned >= _maxScanFiles) return;
        if (e is Directory) {
          // 跳过 Android 上那些明显的系统噪音目录
          final name = e.path.split(Platform.pathSeparator).last;
          if (name.startsWith('.')) continue;
          await walk(e, depth + 1);
          continue;
        }
        if (e is! File) continue;
        final ext = e.path.split('.').last.toLowerCase();
        if (!_audioExtensions.contains(ext)) continue;
        scanned++;
        final path = e.path;
        if (!knownPaths.add(_normalize(path))) continue;
        added.add(MusicTrack(
          id: const Uuid().v4(),
          path: path,
          title: _titleFromPath(path),
          addedAt: DateTime.now(),
        ));
      }
    }

    await walk(root, 0);
    if (added.isNotEmpty) {
      await saveLocalTracks([...existing, ...added]);
    }
    return added;
  }

  /// 递归深度上限。3 层足够覆盖「根 / 歌手 / 专辑 / 碟」这种结构。
  static const int _maxScanDepth = 3;

  /// 单次导入的文件数上限。
  static const int _maxScanFiles = 2000;

  /// 从曲库里删掉一条（只动清单，不动服务器、也不动磁盘）。
  Future<void> removeTrack(MusicTrack track) async {
    if (track.isServer) {
      await removeServerTrack(track);
    } else {
      await removeLocalTrack(track);
    }
  }

  /// 从本地列表里删掉一条（不动磁盘上的音频文件 —— 那是用户的文件）。
  Future<void> removeLocalTrack(MusicTrack track) async {
    final tracks = loadLocalTracks()..removeWhere((item) => item.id == track.id);
    await saveLocalTracks(tracks);
  }

  /// 从服务器列表里删掉一条（服务端那边由调用方先发 DELETE）。
  Future<void> removeServerTrack(MusicTrack track) async {
    final tracks = loadServerTracks()
      ..removeWhere((item) => item.serverId == track.serverId);
    await saveServerTracks(tracks);
  }

  /// 清掉路径已经失效的本地文件。
  Future<void> clearMissingFiles() async {
    final tracks = loadLocalTracks().where((track) => track.exists).toList();
    await saveLocalTracks(tracks);
  }

  String _normalize(String path) => path.replaceAll('\\', '/').toLowerCase();

  String _titleFromPath(String path) {
    final name = path.replaceAll('\\', '/').split('/').last;
    final dot = name.lastIndexOf('.');
    final title = dot > 0 ? name.substring(0, dot) : name;
    return title.trim().isEmpty ? '未命名歌曲' : title.trim();
  }
}
