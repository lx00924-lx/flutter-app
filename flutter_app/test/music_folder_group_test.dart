import 'package:flutter_test/flutter_test.dart';
import 'package:lxai_app/models/music_track.dart';
import 'package:lxai_app/providers/music_player_provider.dart';

/// 守住「曲库按文件夹分组」的规则。
///
/// ## 为什么这个测试存在（2026-12-01）
///
/// 音乐页 2026-12-01 改成了 LG 那种两级页面：首页只有文件夹列表，
/// 点进去才看那个文件夹的歌。所以**分组错了用户一眼就能看见** ——
/// 症状是「歌跑到别的文件夹里了」或者「两个文件夹合并成一个」。
///
/// 原来的分组逻辑内联在 `tracksByFolder` getter 里，只能靠"跑起来看看"，
/// 没法验证边界。这轮抽成 `groupTracksByFolder` 纯函数，把规则钉住。
void main() {
  MusicTrack local(String path, {String title = '歌', String id = ''}) {
    return MusicTrack(
      id: id.isEmpty ? path : id,
      path: path,
      title: title,
      addedAt: DateTime(2026, 12, 1),
    );
  }

  MusicTrack server(String serverId) {
    return MusicTrack(
      id: serverId,
      source: MusicSource.server,
      path: '',
      title: '云端歌',
      serverId: serverId,
      addedAt: DateTime(2026, 12, 1),
    );
  }

  group('曲库按文件夹分组', () {
    test('同一目录的歌归到一组', () {
      final g = MusicPlayerProvider.groupTracksByFolder([
        local('/music/周杰伦/稻香.mp3'),
        local('/music/周杰伦/晴天.mp3'),
        local('/music/陈奕迅/十年.mp3'),
      ]);
      expect(g.keys.toList(), ['周杰伦', '陈奕迅']);
      expect(g['周杰伦']!.length, 2);
      expect(g['陈奕迅']!.length, 1);
    });

    test('根目录下的歌归到「其他」', () {
      // `/music/散装歌.mp3` 只有两段，倒数第二段是 `music` ——
      // 等等，这种情况 folderName 会返回 'music'，不是空。
      // 真正返回空的是**只有一段**的路径（没有目录）。
      final g = MusicPlayerProvider.groupTracksByFolder([
        local('散装歌.mp3'),
        local('/music/周杰伦/稻香.mp3'),
      ]);
      expect(g.containsKey('其他'), isTrue, reason: '只有文件名的路径该归「其他」');
      expect(g['其他']!.length, 1);
      expect(g['周杰伦']!.length, 1);
    });

    test('服务器曲目归到「服务器曲库」', () {
      final g = MusicPlayerProvider.groupTracksByFolder([
        server('s1'),
        server('s2'),
        local('/music/A/a.mp3'),
      ]);
      expect(g.containsKey(MusicTrack.serverFolderLabel), isTrue,
          reason: '服务器曲目需要单独一组，不能和本地混在一起');
      expect(g[MusicTrack.serverFolderLabel]!.length, 2);
    });

    test('⚠️ 不同父目录的同名文件夹会合并 —— 这是已知取舍，不是 bug', () {
      // `MusicTrack.folderName` 只取最后一级目录名（完整路径又长又含用户名，
      // 显示在列表里没意义）。所以这两首会合并成一组「周杰伦」。
      //
      // 要区分得改成「相对路径分组」，但列表标题会变成
      // `周杰伦 (music)` 这种 —— 比偶尔合并更难看。
      //
      // **这条测试的作用是"把这个行为写成契约"**：以后有人报
      // 「两个同名文件夹混在一起了」，先看这里 —— 那是已知取舍。
      final g = MusicPlayerProvider.groupTracksByFolder([
        local('/music/周杰伦/a.mp3'),
        local('/backup/周杰伦/b.mp3'),
      ]);
      expect(g.keys.toList(), ['周杰伦'], reason: '同名文件夹应该合并成一组');
      expect(g['周杰伦']!.length, 2);
    });

    test('保持插入序（文件夹不会在重建时跳来跳去）', () {
      final g = MusicPlayerProvider.groupTracksByFolder([
        local('/m/C/1.mp3'),
        local('/m/A/2.mp3'),
        local('/m/B/3.mp3'),
        local('/m/A/4.mp3'),
      ]);
      expect(g.keys.toList(), ['C', 'A', 'B'],
          reason: '顺序必须按曲库里第一次出现的先后，不能按字母表排');
    });

    test('空曲库返回空 map（不是崩溃）', () {
      final g = MusicPlayerProvider.groupTracksByFolder([]);
      expect(g, isEmpty);
    });

    test('othersLabel 可覆盖（避免和真实存在的「其他」文件夹撞名）', () {
      // 默认用的「其他」如果恰好和用户某个真文件夹同名，两组会混。
      // 这不是现在的 bug（极少见），但留了这个参数就能在不改逻辑的前提下换掉。
      final g = MusicPlayerProvider.groupTracksByFolder(
        [local('散装歌.mp3')],
        othersLabel: '（未分类）',
      );
      expect(g.containsKey('（未分类）'), isTrue);
      expect(g.containsKey('其他'), isFalse);
    });
  });
}
