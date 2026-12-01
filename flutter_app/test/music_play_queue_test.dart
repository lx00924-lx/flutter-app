import 'package:flutter_test/flutter_test.dart';
import 'package:lxai_app/models/music_track.dart';
import 'package:lxai_app/providers/music_player_provider.dart';

/// 守住「播放队列」的取下一首规则。
///
/// ## 为什么这个测试存在（2026-12-01）
///
/// 用户新提的需求里有两件都依赖「当前播放序列」：
/// - 「沉浸式页面左右滑动切歌」
/// - 「点歌单就播歌单」「点云端的歌就放云端的，点本地的就选那个文件夹的」
///
/// 而 `next()` 原来恒按**整个曲库** `_tracks` 走 —— 在「周杰伦」文件夹里
/// 点第 3 首，下一首会跳到整个曲库的下一首（可能是陈奕迅的）。
///
/// ## 这次改造的红线：**没队列时行为必须和改造前逐个相等**
///
/// 切歌 bug 2026-12-01 凌晨刚修完、用户刚验过，这段代码不能有回归。
/// 所以 [_queue] 为空时 `_effectiveOrder` 就是 `_tracks`，
/// 算出来的下标和原来的 `(_currentIndex + 1) % _tracks.length` 一致。
///
/// ⚠️ 下面测的是 `stepInOrder`（抽出来的纯函数），不是真的放歌 ——
/// 播放要真机/真音频，单测碰不到。
void main() {
  MusicTrack t(String id, {String folder = 'A'}) => MusicTrack(
        id: id,
        path: '/music/$folder/$id.mp3',
        title: id,
        addedAt: DateTime(2026, 12, 1),
      );

  group('播放队列取下一首', () {
    test('顺序前进', () {
      final order = [t('a'), t('b'), t('c')];
      expect(MusicPlayerProvider.stepInOrder(order, 0, 1, order)?.id, 'b');
      expect(MusicPlayerProvider.stepInOrder(order, 1, 1, order)?.id, 'c');
    });

    test('到结尾回绕到第一首（和原逻辑的 % 取模一致）', () {
      final order = [t('a'), t('b'), t('c')];
      expect(MusicPlayerProvider.stepInOrder(order, 2, 1, order)?.id, 'a');
    });

    test('往回退，第一首退到最后一首（和原逻辑的循环一致）', () {
      final order = [t('a'), t('b'), t('c')];
      expect(MusicPlayerProvider.stepInOrder(order, 0, -1, order)?.id, 'c');
      expect(MusicPlayerProvider.stepInOrder(order, 2, -1, order)?.id, 'b');
    });

    test('当前位置传 -1（还没播过）时，前进取第一首', () {
      final order = [t('a'), t('b')];
      // (-1 + 1) % 2 = 0 → 'a'
      expect(MusicPlayerProvider.stepInOrder(order, -1, 1, order)?.id, 'a');
    });

    test('⚠️ 队列里有已被删除的歌 → 跳过它，不能停下来', () {
      // 曲库里只有 a 和 c，但队列里还有 b（用户从歌单里删了 b 这首歌）。
      // 不跳过的话 `_tracks.indexWhere` 返回 -1，表现成「点下一首没反应」。
      final live = [t('a'), t('c')];
      final order = [t('a'), t('b'), t('c')];
      expect(MusicPlayerProvider.stepInOrder(order, 0, 1, live)?.id, 'c',
          reason: 'b 已经不在曲库里，应该跳到 c');
    });

    test('队列里全是死链时绕回自己（不卡死、不返回 null 崩掉调用方）', () {
      final live = [t('a')];
      final order = [t('a'), t('x'), t('y')];
      // 从 'a'(pos 0) 往前一步：x、y 都不在 live 里，绕一圈回到 a 自己。
      // 返回自己而不是 null —— 这样 next() 会重播当前这首，
      // 比"什么都不做"更能让用户意识到"这几首都没了"。
      expect(MusicPlayerProvider.stepInOrder(order, 0, 1, live)?.id, 'a',
          reason: '绕一圈没有别的歌时，回到自己也是合理结果');
    });

    test('队列全是死链且当前歌也不在曲库里 → 返回 null', () {
      // 这种情况 `next()` 会直接 return，不做任何事。
      // 比硬播一首不存在的歌好 —— 后者会抛 PLATFORM_ERROR。
      final live = [t('other')];
      final order = [t('x'), t('y')];
      expect(MusicPlayerProvider.stepInOrder(order, 0, 1, live), isNull);
    });

    test('空队列返回 null', () {
      expect(MusicPlayerProvider.stepInOrder([], 0, 1, []), isNull);
    });

    test('单首歌：进和退都回到自己', () {
      final order = [t('only')];
      expect(MusicPlayerProvider.stepInOrder(order, 0, 1, order)?.id, 'only');
      expect(MusicPlayerProvider.stepInOrder(order, 0, -1, order)?.id, 'only');
    });
  });
}
