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
    this.trackTitles = const {},
    this.coverTrackId = '',
    required this.createdAt,
    required this.updatedAt,
  });

  final String id;
  final String name;

  /// 歌单里的歌（**有序**，就是播放顺序）。存 [MusicTrack.stableKey]。
  ///
  /// ⚠️ 2026-12-06 之前存的是 `MusicTrack.id`（每端随机 uuid），
  /// 跨端对不上。旧数据由 `MusicPlayerProvider._migratePlaylistKeys` 读时迁移，
  /// 这里不再区分，统一当 key 用。
  final List<String> trackIds;

  /// key → 标题快照。
  ///
  /// 只为了**本机没有这首歌时还能显示歌名**（另一台设备上的本地文件）。
  /// 不存快照的话占位只能显示「另一台设备上的文件」，用户根本不知道是哪首。
  final Map<String, String> trackTitles;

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
    Map<String, String>? trackTitles,
    String? coverTrackId,
    DateTime? updatedAt,
  }) {
    return MusicPlaylist(
      id: id,
      name: name ?? this.name,
      trackIds: trackIds ?? this.trackIds,
      trackTitles: trackTitles ?? this.trackTitles,
      coverTrackId: coverTrackId ?? this.coverTrackId,
      createdAt: createdAt,
      updatedAt: updatedAt ?? this.updatedAt,
    );
  }

  /// 加一首歌（已在里面就原样返回，不重复）。
  ///
  /// [title] 只用来给「本机没有这首歌」的那一端显示占位，空就没记。
  MusicPlaylist withTrack(String trackId, {String title = ''}) {
    if (trackIds.contains(trackId)) return this;
    return copyWith(
      trackIds: [...trackIds, trackId],
      trackTitles: title.isEmpty
          ? trackTitles
          : {...trackTitles, trackId: title},
      updatedAt: DateTime.now(),
    );
  }

  MusicPlaylist withoutTrack(String trackId) {
    if (!trackIds.contains(trackId)) return this;
    final titles = Map<String, String>.from(trackTitles)..remove(trackId);
    return copyWith(
      trackIds: trackIds.where((id) => id != trackId).toList(),
      trackTitles: titles,
      // 移掉的正好是封面那首 → 清掉指定，让 [effectiveCoverTrackId] 退回第一首。
      coverTrackId: coverTrackId == trackId ? '' : coverTrackId,
      updatedAt: DateTime.now(),
    );
  }

  /// 一次性去掉一组 key 的**所有痕迹**：条目、标题快照、封面指向（2026-12-14）。
  ///
  /// 为什么不复用 [withoutTrack]：它在 key 不在 [trackIds] 里时原样返回，
  /// 于是「条目早没了、但 trackTitles / coverTrackId 还留着」的残渣永远清不掉。
  /// 删歌要的是「不留残渣」，所以三处都查。什么都没命中时原样返回（不改 updatedAt，
  /// 免得白白触发一次推送）。
  MusicPlaylist withoutKeys(Set<String> keys) {
    if (keys.isEmpty) return this;
    final hitIds = trackIds.any(keys.contains);
    final hitTitles = trackTitles.keys.any(keys.contains);
    final hitCover = coverTrackId.isNotEmpty && keys.contains(coverTrackId);
    if (!hitIds && !hitTitles && !hitCover) return this;
    return copyWith(
      trackIds: trackIds.where((k) => !keys.contains(k)).toList(),
      trackTitles: Map<String, String>.fromEntries(
          trackTitles.entries.where((e) => !keys.contains(e.key))),
      coverTrackId: hitCover ? '' : coverTrackId,
      updatedAt: DateTime.now(),
    );
  }

  Map<String, dynamic> toMap() => {
        'id': id,
        'name': name,
        'trackIds': trackIds,
        'trackTitles': trackTitles,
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
      trackTitles: _parseTitles(raw['trackTitles']),
      coverTrackId: raw['coverTrackId']?.toString() ?? '',
      createdAt: created,
      updatedAt:
          DateTime.tryParse(raw['updatedAt']?.toString() ?? '') ?? created,
    );
  }

  /// 标题快照的解析。Hive 里可能存成 `Map<dynamic, dynamic>`，键值也要过滤空串。
  static Map<String, String> _parseTitles(Object? raw) {
    if (raw is! Map) return const {};
    final out = <String, String>{};
    raw.forEach((k, v) {
      final key = k?.toString() ?? '';
      final value = v?.toString() ?? '';
      if (key.isNotEmpty && value.isNotEmpty && value != 'null') {
        out[key] = value;
      }
    });
    return out;
  }
}
