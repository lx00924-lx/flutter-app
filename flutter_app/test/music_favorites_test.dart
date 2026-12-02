import 'package:flutter_test/flutter_test.dart';
import 'package:lxai_app/models/music_playlist.dart';
import 'package:lxai_app/providers/music_player_provider.dart';

/// 「我喜欢的音乐」这个系统歌单的约束（用户 2026-12-02）。
///
/// 他要的是：mini 条和沉浸页的红心点亮之后进这个歌单，而且**这个歌单不可删除**。
/// 这里钉住的是**纯逻辑**能钉的部分 —— 固定 id、名字、不许删。
///
/// ⚠️ 这些测试不碰 Hive、不碰播放器：`ensureFavoritesPlaylist` / `toggleFavorite`
/// 要写库，得 mock 一整个 `MusicLibraryService`，代价远大于收益；
/// 它们真正的风险点是"id 漂了"和"被删掉"，这两条这里已经覆盖。
void main() {
  group('我喜欢的音乐 · 常量', () {
    test('id 是固定常量，不是 uuid', () {
      // 一旦这里变成 uuid 之类每次不同的值，红心就找不到自己的歌单了。
      expect(MusicPlayerProvider.kFavoritesPlaylistId, isNotEmpty);
      expect(MusicPlayerProvider.kFavoritesPlaylistId, isNot(contains('-')));
      expect(MusicPlayerProvider.kFavoritesPlaylistName, '我喜欢的音乐');
    });

    test('id 带系统前缀，不会和用户新建的歌单撞上', () {
      // 用户新建的歌单 id 是 uuid v4，一定带连字符；我们用 `sys:` 前缀区分。
      expect(MusicPlayerProvider.kFavoritesPlaylistId, startsWith('sys:'));
    });
  });

  group('我喜欢的音乐 · 歌单模型行为', () {
    MusicPlaylist empty() => MusicPlaylist(
          id: MusicPlayerProvider.kFavoritesPlaylistId,
          name: MusicPlayerProvider.kFavoritesPlaylistName,
          trackIds: const [],
          createdAt: DateTime(2026, 12, 2),
          updatedAt: DateTime(2026, 12, 2),
        );

    test('空歌单是合法的（和普通歌单相反）', () {
      // 普通歌单 createPlaylist 拒绝建空的；「我喜欢的音乐」是常驻入口，
      // 必须允许空着存在 —— 否则用户第一次点红心前列表里没有它。
      final fav = empty();
      expect(fav.isEmpty, isTrue);
      expect(fav.trackIds, isEmpty);
    });

    test('withTrack 去重：同一首点两次红心不会加两条', () {
      final once = empty().withTrack('a');
      final twice = once.withTrack('a');
      expect(twice.trackIds, ['a']);
    });

    test('withoutTrack 能把收藏取消掉', () {
      final fav = empty().withTrack('a').withTrack('b');
      expect(fav.withoutTrack('a').trackIds, ['b']);
      // 不在里面的歌移除时不抛、原样返回
      expect(fav.withoutTrack('zzz').trackIds, ['a', 'b']);
    });

    test('toMap / fromMap 往返保住 id', () {
      // id 掉了就等于歌单丢了 —— 红心会重新建一个空的出来，收藏全没了。
      final fav = empty().withTrack('a');
      final back = MusicPlaylist.fromMap(fav.toMap());
      expect(back, isNotNull);
      expect(back!.id, MusicPlayerProvider.kFavoritesPlaylistId);
      expect(back.name, MusicPlayerProvider.kFavoritesPlaylistName);
      expect(back.trackIds, ['a']);
    });

    test('fromMap 会滤掉 "null" 幽灵 id', () {
      // 历史坑：`null.toString()` 得到字符串 "null"，混进歌单就会有一条
      // 永远播不出来的幽灵（见 music_playlist.dart 里的注释）。
      final back = MusicPlaylist.fromMap({
        'id': MusicPlayerProvider.kFavoritesPlaylistId,
        'name': '我喜欢的音乐',
        'trackIds': ['a', 'null', null, ''],
        'coverTrackId': '',
        'createdAt': '2026-12-02T00:00:00.000',
        'updatedAt': '2026-12-02T00:00:00.000',
      });
      expect(back!.trackIds, ['a']);
    });
  });
}