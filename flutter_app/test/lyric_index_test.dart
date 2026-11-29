import 'package:flutter_test/flutter_test.dart';
import 'package:lxai_app/services/desktop_lyrics_service.dart';
import 'package:lxai_app/services/lyrics_service.dart';

/// 「现在唱到第几行」这条逻辑的契约测试。
///
/// ## 为什么专门测它
///
/// `activeLyricIndex` 原本在两处各有一份拷贝（App 内滚动歌词的高亮、桌面歌词
/// 浮窗显示哪两行），第三处 `currentLyricLine` 又抄了一遍。三份长得一样，
/// 但**改一处不会带动另两处** —— 那正是「App 里唱到第三句、桌面上还是第二句」
/// 这类问题的来源：两边单看都没错，只是算法漂了。
///
/// 现在收敛成一个纯函数，这里把它和两个调用方的**边界语义**一起钉住。
void main() {
  // 三行歌词：0s / 10s / 20s
  final lyrics = parse('''
[00:00.00]第一句
[00:10.00]第二句
[00:20.00]第三句
''');

  group('activeLyricIndex 的边界', () {
    test('空歌词返回 -1', () {
      expect(activeLyricIndex(Lyrics.empty, Duration.zero), -1);
    });

    test('位置早于第一行 → -1（"还没唱到"，不是第 0 行）', () {
      // 这个区分很重要：高亮要"没有一行亮"，浮窗才折叠成预览第一句。
      final l = parse('[00:05.00]开唱');
      expect(activeLyricIndex(l, Duration.zero), -1);
      expect(activeLyricIndex(l, const Duration(seconds: 4)), -1);
    });

    test('正好等于某行开始时刻 → 那一行（用 <= 不是 <）', () {
      expect(activeLyricIndex(lyrics, Duration.zero), 0);
      expect(activeLyricIndex(lyrics, const Duration(seconds: 10)), 1);
      expect(activeLyricIndex(lyrics, const Duration(seconds: 20)), 2);
    });

    test('行中间 → 仍然是那一行', () {
      expect(activeLyricIndex(lyrics, const Duration(seconds: 5)), 0);
      expect(activeLyricIndex(lyrics, const Duration(seconds: 19, milliseconds: 999)), 1);
    });

    test('越过后最后一行 → 停在最后一行（不越界）', () {
      expect(activeLyricIndex(lyrics, const Duration(minutes: 10)), 2);
    });

    test('负位置（不该发生但防御一下）→ -1', () {
      expect(activeLyricIndex(lyrics, const Duration(seconds: -1)), -1);
    });
  });

  group('currentLyricLine（浮窗用）', () {
    test('空歌词返回 null', () {
      expect(currentLyricLine(Lyrics.empty, Duration.zero), isNull);
    });

    test('还没开唱时**预览第一句**（不是空 —— 空着会以为没生效）', () {
      final l = parse('[00:05.00]第一句\n[00:10.00]第二句');
      final v = currentLyricLine(l, Duration.zero);
      expect(v, isNotNull);
      expect(v!.text, '第一句');
      expect(v.index, 0);
      expect(v.next, '第二句');
    });

    test('唱到第二句时给第二句 + 下一句', () {
      final v = currentLyricLine(lyrics, const Duration(seconds: 12));
      expect(v!.text, '第二句');
      expect(v.next, '第三句');
      // index 是"折叠之后"的展示下标，和 activeLyricIndex 的返回值一致（这里不为负）。
      expect(v.index, 1);
    });

    test('唱到最后一句时 next 是空串（不是把第一句接上来）', () {
      final v = currentLyricLine(lyrics, const Duration(seconds: 25));
      expect(v!.text, '第三句');
      expect(v.next, '', reason: '循环播放的"下一句"不该由这里造');
    });

    test('只有一行歌词时 next 也是空串', () {
      final l = parse('[00:00.00]唯一一句');
      final v = currentLyricLine(l, Duration.zero);
      expect(v!.text, '唯一一句');
      expect(v.next, '');
    });
  });

  group('两个调用方看到的是同一行（防漂移）', () {
    test('一串位置上，activeLyricIndex 与 currentLyricLine 折叠后一致', () {
      // 这是这套收敛的核心承诺：App 内高亮和桌面浮窗永远指向同一行。
      for (final sec in [0, 1, 9, 10, 11, 19, 20, 21, 60]) {
        final pos = Duration(seconds: sec);
        final idx = activeLyricIndex(lyrics, pos);
        final view = currentLyricLine(lyrics, pos);
        final expected = idx < 0 ? 0 : idx;
        expect(view!.index, expected, reason: '位置 ${sec}s 时两边指向不同行');
      }
    });

    test('逐字高亮用的也是同一个位置（增强型 LRC）', () {
      final l = parse('[00:00.00]<00:00.00>甲<00:01.00>乙\n[00:05.00]下一句');
      // 1.5 秒时：行还是第 0 行，但"甲"该已唱、"乙"该已唱
      expect(activeLyricIndex(l, const Duration(milliseconds: 1500)), 0);
      final words = l.lines[0].words;
      final ms = 1500;
      expect(words[0].start.inMilliseconds <= ms, isTrue);
      expect(words[1].start.inMilliseconds <= ms, isTrue);
    });
  });
}