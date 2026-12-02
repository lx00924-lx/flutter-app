import 'package:flutter_test/flutter_test.dart';
import 'package:lxai_app/models/music_track.dart';
import 'package:lxai_app/providers/music_player_provider.dart';

/// 「小组件播放键该接着放哪一首」的规则测试。
///
/// ## 为什么单独测这个纯函数
///
/// 用户 2026-12-01 00:24 要的是「App 没运行时点小组件播放键能唤醒并继续放」。
/// 拉起 App 只是第一步，**选错歌**就等于这个功能白做 —— 用户点"播放"
/// 结果出来一首完全没听过的，那比没反应更糟。
///
/// 这段规则原来埋在 `resumeForWidget()` 里，和 `init()` / SharedPreferences /
/// `_playIndex` 缠在一起，想测「上次那首被删了会怎样」得 mock 一整个 provider。
/// 抽成 `pickResumeIndex` 之后这些分支可以直接钉住。
///
/// ⚠️ 这些测试**不碰播放器、不碰磁盘** —— 它们是纯函数测试，
/// 所以能跑在 CI 里，也能在没插手机的机器上跑。
void main() {
  MusicTrack track(String id, {String? title}) => MusicTrack(
        id: id,
        path: '/music/$id.mp3',
        title: title ?? id,
        addedAt: DateTime(2026, 12, 1),
      );

  group('pickResumeIndex', () {
    test('上次那首还在 → 选它（用户预期「接着上次听」）', () {
      final tracks = [track('a'), track('b'), track('c')];
      expect(MusicPlayerProvider.pickResumeIndex(tracks, 'b'), 1);
      expect(MusicPlayerProvider.pickResumeIndex(tracks, 'c'), 2);
      expect(MusicPlayerProvider.pickResumeIndex(tracks, 'a'), 0);
    });

    test('上次那首已被删 → 回到第一首（不能播错的歌）', () {
      // ⚠️ 这是最容易写错的一格。三种错法都很自然：
      //   ① 返回 -1（调用方直接崩 / 越界）
      //   ② 返回 last（"找不到就用最后一个" —— 毫无道理但有人会这么写）
      //   ③ 返回 tracks.length（越界）
      final tracks = [track('a'), track('b')];
      expect(MusicPlayerProvider.pickResumeIndex(tracks, 'deleted-id'), 0);
    });

    test('从没记过（null / 空串）→ 第一首', () {
      final tracks = [track('a'), track('b')];
      expect(MusicPlayerProvider.pickResumeIndex(tracks, null), 0);
      expect(MusicPlayerProvider.pickResumeIndex(tracks, ''), 0);
    });

    test('曲库为空 → -1（调用方必须先判空）', () {
      // 返回 -1 而不是 0：0 在空列表上是个越界下标，
      // 让调用方拿到 0 会以为「可以播第 0 首」，实际一取就崩。
      expect(MusicPlayerProvider.pickResumeIndex([], 'anything'), -1);
      expect(MusicPlayerProvider.pickResumeIndex([], null), -1);
    });

    test('单曲曲库：记的是它就用它，记的是别的也用它', () {
      final tracks = [track('only')];
      expect(MusicPlayerProvider.pickResumeIndex(tracks, 'only'), 0);
      expect(MusicPlayerProvider.pickResumeIndex(tracks, 'gone'), 0);
    });

    test('id 有重复时取第一个匹配（不抛、不跳）', () {
      // 理论上 id 该唯一，但"重复了会怎样"必须有确定答案，
      // 否则哪天导入了两份同名文件，行为就变成看运气。
      final tracks = [track('dup'), track('dup'), track('x')];
      expect(MusicPlayerProvider.pickResumeIndex(tracks, 'dup'), 0);
    });

    test('返回值永远落在合法区间内（除空曲库）', () {
      // 不变量测试：随便给什么 id，只要曲库非空，
      // 返回的下标就必须能安全取到元素。这比逐条列举更能挡住
      // 以后有人加分支时漏掉某一格。
      final tracks = [track('a'), track('b'), track('c')];
      for (final id in <String?>[null, '', 'a', 'b', 'c', 'zzz', '0', ' ']) {
        final i = MusicPlayerProvider.pickResumeIndex(tracks, id);
        expect(i, greaterThanOrEqualTo(0), reason: 'lastId=$id 返回了负数');
        expect(i, lessThan(tracks.length), reason: 'lastId=$id 越界了');
      }
    });
  });

  /// 冷启动恢复「上次播到第几秒」（用户 2026-12-02）。
  ///
  /// 上一版恢复逻辑把位置写死成 0，所以他看到的是：滑掉通知栏 / 停止之后
  /// 歌曲回来了，**但进度没了**。这段夹取规则是恢复进度唯一的风险点
  /// （时长没读到、文件换过、刚播完），所以单独钉住。
  group('clampResumePosition', () {
    test('正常情况：原样返回那几秒', () {
      expect(
        MusicPlayerProvider.clampResumePosition(
            42500, const Duration(minutes: 3)),
        const Duration(milliseconds: 42500),
      );
    });

    test('没存过（0 或负数）→ 从 0 开始', () {
      expect(MusicPlayerProvider.clampResumePosition(0, const Duration(minutes: 3)),
          Duration.zero);
      expect(MusicPlayerProvider.clampResumePosition(-1, const Duration(minutes: 3)),
          Duration.zero);
    });

    test('时长还没读到（0）→ 位置只能给 0，不能画到范围外', () {
      expect(MusicPlayerProvider.clampResumePosition(30000, Duration.zero),
          Duration.zero);
    });

    test('存的比当前时长还大（换过文件）→ 夹到末尾但不越界', () {
      final r = MusicPlayerProvider.clampResumePosition(
          999999, const Duration(seconds: 200));
      expect(r, lessThanOrEqualTo(const Duration(seconds: 200)));
    });

    test('只剩最后 2 秒（上次听完被杀）→ 从头来，否则一按就"播完"', () {
      expect(
        MusicPlayerProvider.clampResumePosition(
            119000, const Duration(seconds: 120)),
        Duration.zero,
      );
      // 距末尾正好 2 秒以上则保留
      expect(
        MusicPlayerProvider.clampResumePosition(
            117000, const Duration(seconds: 120)),
        const Duration(seconds: 117),
      );
    });
  });
}
