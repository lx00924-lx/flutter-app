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
