import 'package:flutter_test/flutter_test.dart';
import 'package:lxai_app/models/music_playlist.dart';

/// 守住歌单模型的三条规则（都是用户 2026-12-01 明确要的）。
///
/// - 「歌单封面名称可以自定义，**没有的话就和网易云一样选择一首歌当歌单封面**」
/// - 「没有内容**不允许点击确认**」（UI 挡 + 数据层挡）
/// - 歌单里存的是**引用**（id），曲目本体归曲库 —— 所以会有死链和"封面那首被移走"
void main() {
  MusicPlaylist make({
    String id = 'p1',
    String name = '喜欢',
    List<String> ids = const ['a', 'b', 'c'],
    String cover = '',
  }) {
    final t = DateTime(2026, 12, 1);
    return MusicPlaylist(
      id: id,
      name: name,
      trackIds: ids,
      coverTrackId: cover,
      createdAt: t,
      updatedAt: t,
    );
  }

  group('歌单封面', () {
    test('没指定封面时用第一首（网易云那种）', () {
      expect(make().effectiveCoverTrackId, 'a');
    });

    test('指定了就用指定的', () {
      expect(make(cover: 'c').effectiveCoverTrackId, 'c');
    });

    test('⚠️ 指定的那首已被移出歌单 → 退回第一首，不能一直空着', () {
      // 用户选 c 当封面，后来又因为删歌把 c 移出了。
      // 不退的话歌单会一直显示空白封面，而里面明明有歌。
      final p = make(cover: 'c').withoutTrack('c');
      expect(p.coverTrackId, '', reason: '移掉封面那首时应该顺手清掉指定');
      expect(p.effectiveCoverTrackId, 'a');
    });

    test('空歌单没有封面', () {
      expect(make(ids: const []).effectiveCoverTrackId, '');
    });
  });

  group('加歌 / 删歌', () {
    test('加歌加在末尾，且不重复', () {
      final p = make(ids: const ['a']).withTrack('b').withTrack('b');
      expect(p.trackIds, ['a', 'b']);
    });

    test('删歌不影响别人', () {
      expect(make().withoutTrack('b').trackIds, ['a', 'c']);
    });

    test('删不存在的歌是空操作（不报错、不改顺序）', () {
      final before = make();
      final after = before.withoutTrack('zzz');
      expect(after.trackIds, before.trackIds);
    });

    test('isEmpty / length 跟着变', () {
      expect(make(ids: const []).isEmpty, isTrue);
      expect(make().length, 3);
    });
  });

  group('序列化往返', () {
    test('toMap → fromMap 保真', () {
      final p = make(cover: 'b');
      final back = MusicPlaylist.fromMap(p.toMap());
      expect(back, isNotNull);
      expect(back!.id, p.id);
      expect(back.name, p.name);
      expect(back.trackIds, p.trackIds);
      expect(back.coverTrackId, 'b');
      expect(back.createdAt, p.createdAt);
    });

    test('没有 id 的脏数据返回 null（而不是造一个空歌单）', () {
      expect(MusicPlaylist.fromMap({'name': '没 id'}), isNull);
      expect(MusicPlaylist.fromMap(null), isNull);
    });

    test('缺字段用默认值兜住，不崩', () {
      final p = MusicPlaylist.fromMap({'id': 'x'});
      expect(p, isNotNull);
      expect(p!.trackIds, isEmpty);
      expect(p.name, isNotEmpty, reason: '名字缺了要给个占位，不能是空串');
    });

    test('trackIds 里的脏值被过滤', () {
      final p = MusicPlaylist.fromMap({
        'id': 'x',
        'trackIds': ['a', '', null, 'b'],
      });
      expect(p!.trackIds, ['a', 'b']);
    });
  });
}
