import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:hive/hive.dart';
import 'package:uuid/uuid.dart';

import '../models/music_track.dart';

/// 本地音乐库：只管理曲目清单和文件选择，不参与播放。
class MusicLibraryService {
  MusicLibraryService._();

  static final MusicLibraryService instance = MusicLibraryService._();
  static const _boxName = 'music_library_box';
  static const _tracksKey = 'tracks';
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

  List<MusicTrack> loadTracks() {
    final value = _box?.get(_tracksKey);
    if (value is! List) return [];
    return value
        .whereType<Map>()
        .map(MusicTrack.fromMap)
        .where((track) => track.path.trim().isNotEmpty)
        .toList();
  }

  Future<void> saveTracks(List<MusicTrack> tracks) async {
    await init();
    await _box?.put(_tracksKey, tracks.map((track) => track.toMap()).toList());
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

    final existing = loadTracks();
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
      await saveTracks([...existing, ...added]);
    }
    return added;
  }

  Future<void> removeTrack(MusicTrack track) async {
    final tracks = loadTracks()..removeWhere((item) => item.id == track.id);
    await saveTracks(tracks);
  }

  Future<void> clearMissingFiles() async {
    final tracks = loadTracks().where((track) => track.exists).toList();
    await saveTracks(tracks);
  }

  String _normalize(String path) => path.replaceAll('\\', '/').toLowerCase();

  String _titleFromPath(String path) {
    final name = path.replaceAll('\\', '/').split('/').last;
    final dot = name.lastIndexOf('.');
    final title = dot > 0 ? name.substring(0, dot) : name;
    return title.trim().isEmpty ? '未命名歌曲' : title.trim();
  }
}
