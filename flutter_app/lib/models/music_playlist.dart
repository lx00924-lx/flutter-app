import 'music_track.dart';

/// 一个歌单。
///
/// ## 为什么 id 列表而不是存整个 [MusicTrack]
///
/// 歌单只记「引用」，曲目本体归曲库（`MusicLibraryService`）管。
/// 存整个对象的话，用户改了歌名/换了封面，歌单里还是旧的 —— 两份真相。
///
/// 代价是**可能有死链**（歌被删了但歌单还引用着）。这个由播放侧处理：
/// `MusicPlayerProvider.stepInOrder` 会跳过曲库里不存在的 id。
class MusicPlaylist {
  const MusicPlaylist({
    required this.id,
    required this.name,
    required this.trackIds,
    this.coverTrackId = '',
    required this.createdAt,
    required this.updatedAt,
  });

  final String id;
  final String name;

  /// 歌单里的歌（**有序**，就是播放顺序）。存 `MusicTrack.id`。
  final List<String> trackIds;

  /// 用哪首歌的封面当歌单封面。空 = 用第一首能取到封面的。
  ///
  /// 用户 2026-12-01：「歌单封面名称可以自定义，没有的话就和网易云一样
  /// 选择一首歌当歌单封面」。所以这是一个**显式指定**，
  /// 没指定时自动取 [_fallbackCoverTrackId]。
  final String coverTrackId;

  final DateTime createdAt;
  final DateTime updatedAt;

  bool get isEmpty => trackIds.isEmpty;
  int get length => trackIds.length;

  /// 实际用来取封面的那首歌的 id。
  ///
  /// 优先级：用户指定的 → 歌单第一首 → 空（没有封面）。
  ///
  /// ⚠️ 用户指定的那首**可能已经被移出歌单了**（或删掉了）。
  /// 那时候要退回第一首 —— 否则会一直取不到封面，歌单显示空白，
  /// 而用户明明看到歌单里有歌。
  String get effectiveCoverTrackId {
    if (coverTrackId.isNotEmpty && trackIds.contains(coverTrackId)) {
      return coverTrackId;
    }
    return trackIds.isEmpty ? '' : trackIds.first;
  }

  MusicPlaylist copyWith({
    String? name,
    List<String>? trackIds,
    String? coverTrackId,
    DateTime? updatedAt,
  }) {
    return MusicPlaylist(
      id: id,
      name: name ?? this.name,
      trackIds: trackIds ?? this.trackIds,
      coverTrackId: coverTrackId ?? this.coverTrackId,
      createdAt: createdAt,
      updatedAt: updatedAt ?? this.updatedAt,
    );
  }

  /// 加一首歌（已在里面就原样返回，不重复）。
  MusicPlaylist withTrack(String trackId) {
    if (trackIds.contains(trackId)) return this;
    return copyWith(
      trackIds: [...trackIds, trackId],
      updatedAt: DateTime.now(),
    );
  }

  MusicPlaylist withoutTrack(String trackId) {
    if (!trackIds.contains(trackId)) return this;
    return copyWith(
      trackIds: trackIds.where((id) => id != trackId).toList(),
      // 移掉的正好是封面那首 → 清掉指定，让 [effectiveCoverTrackId] 退回第一首。
      coverTrackId: coverTrackId == trackId ? '' : coverTrackId,
      updatedAt: DateTime.now(),
    );
  }

  Map<String, dynamic> toMap() => {
        'id': id,
        'name': name,
        'trackIds': trackIds,
        'coverTrackId': coverTrackId,
        'createdAt': createdAt.toIso8601String(),
        'updatedAt': updatedAt.toIso8601String(),
      };

  static MusicPlaylist? fromMap(Map<dynamic, dynamic>? raw) {
    if (raw == null) return null;
    final id = raw['id']?.toString() ?? '';
    if (id.isEmpty) return null;
    final created = DateTime.tryParse(raw['createdAt']?.toString() ?? '') ??
        DateTime.fromMillisecondsSinceEpoch(0);
    return MusicPlaylist(
      id: id,
      name: raw['name']?.toString() ?? '未命名歌单',
      trackIds: (raw['trackIds'] as List?)
              ?.map((e) => e?.toString() ?? '')
              // ⚠️ 必须连 `'null'` 一起滤掉：`null.toString()` 得到的是字符串
              // `"null"`，只判 `isNotEmpty` 会让它溜进去，然后播放时
              // `byId['null']` 永远找不到 —— 歌单里多一首永远播不出来的幽灵。
              // （这条是单测抓出来的，见 `test/music_playlist_test.dart`）
              .where((e) => e.isNotEmpty && e != 'null')
              .toList() ??
          const [],
      coverTrackId: raw['coverTrackId']?.toString() ?? '',
      createdAt: created,
      updatedAt:
          DateTime.tryParse(raw['updatedAt']?.toString() ?? '') ?? created,
    );
  }
}
