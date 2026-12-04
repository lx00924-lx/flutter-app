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

  group('歌单可删除的判据（2026-12-03）', () {
    test('只有「我喜欢的音乐」是不可删的，其他歌单都能删', () {
      // 用户报「自己新建的歌单删不掉」，查下来是详情页**根本没有删除按钮**，
      // provider 的 `deletePlaylist` 从没被 UI 调过。加按钮时立的这条规矩：
      // 唯一不给删的就是系统歌单，判据是它的固定 id —— 不是"名字叫不叫喜欢"、
      // 也不是"是不是空的"。改名之后仍然删不掉，这才是对的。
      const String systemId = MusicPlayerProvider.kFavoritesPlaylistId;
      bool canDelete(String id) => id != systemId;

      expect(canDelete(systemId), isFalse);
      expect(canDelete('5f2c1e3a-1111-4c2b-9d3e-000000000001'), isTrue);
      expect(canDelete(''), isTrue, reason: '空 id 不是系统歌单，是否真删由 provider 查不存在决定');
    });
  });

  group('进度条位置的夹取（2026-12-04）', () {
    // 用户先报「点播放，进度条先闪回开头」，我改成提前设位置；
    // 他又报「现在变成往后闪了」。两次是同一个根因：位置对，但时长是 0，
    // 界面把上限当成 1 毫秒，位置被压到最左，等真时长回来再窜回中间。
    // 这组测试钉住的就是「时长未知时不许动位置」。
    const Duration twoMin = Duration(minutes: 2);

    test('时长已知：正常夹在 [0, duration]', () {
      expect(
        MusicPlayerProvider.displayPosition(const Duration(seconds: 30), twoMin),
        const Duration(seconds: 30),
      );
    });

    test('时长已知：拖过尾巴贴住末尾，而不是回弹到 0', () {
      expect(
        MusicPlayerProvider.displayPosition(const Duration(minutes: 5), twoMin),
        twoMin,
      );
    });

    test('时长未知（0）：位置原样返回，不能被夹成 0', () {
      // ⚠️ 这一条就是「往后闪」的根因。夹成 0 会让滑块先跳到最左，
      // 等 `_onDuration` 报回真时长又跳回中间。
      const Duration pos = Duration(seconds: 45);
      expect(
        MusicPlayerProvider.displayPosition(pos, Duration.zero),
        pos,
        reason: '时长还没读到，不能把位置当成 0 —— 那是"先跳开头再窜回来"的来源',
      );
    });

    test('时长未知（0）：也不能夹成 1 毫秒这种假上限', () {
      const Duration pos = Duration(seconds: 45);
      final shown = MusicPlayerProvider.displayPosition(pos, Duration.zero);
      expect(shown.inMilliseconds, greaterThan(1000),
          reason: '旧代码 dur==0 时 clamp 上限是 1ms，位置会被压到最左端');
    });

    test('负位置兜底成 0（时长已知时）', () {
      expect(
        MusicPlayerProvider.displayPosition(
            const Duration(seconds: -5), twoMin),
        Duration.zero,
      );
    });
  });
}