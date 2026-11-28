import 'dart:io';

/// 本地音乐曲目。
///
/// 第一版只保存用户选中的本地路径，不复制音频文件，避免悄悄占用一份大空间。
/// 后续接系统媒体库或网络音乐时，可以在这里扩展 sourceType，而不改播放器 UI。
class MusicTrack {
  final String id;
  final String path;
  final String title;
  final String artist;
  final DateTime addedAt;

  const MusicTrack({
    required this.id,
    required this.path,
    required this.title,
    this.artist = '',
    required this.addedAt,
  });

  bool get exists => File(path).existsSync();

  String get fileName {
    final normalized = path.replaceAll('\\', '/');
    return normalized.split('/').last;
  }

  MusicTrack copyWith({
    String? title,
    String? artist,
  }) {
    return MusicTrack(
      id: id,
      path: path,
      title: title ?? this.title,
      artist: artist ?? this.artist,
      addedAt: addedAt,
    );
  }

  Map<String, dynamic> toMap() => {
        'id': id,
        'path': path,
        'title': title,
        'artist': artist,
        'addedAt': addedAt.toIso8601String(),
      };

  factory MusicTrack.fromMap(Map<dynamic, dynamic> map) {
    final rawDate = map['addedAt']?.toString() ?? '';
    return MusicTrack(
      id: map['id']?.toString() ?? '',
      path: map['path']?.toString() ?? '',
      title: map['title']?.toString() ?? '未命名歌曲',
      artist: map['artist']?.toString() ?? '',
      addedAt: DateTime.tryParse(rawDate) ?? DateTime.now(),
    );
  }
}
