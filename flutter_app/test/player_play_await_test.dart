import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// 守住一个**真机上才暴露、单测抓不到**的坑：
/// `await _player.play()` 会把整个加载流程挂住。
///
/// ## 为什么这个测试存在
///
/// 2026-11-30 用户报：「初次启动点播放正常出声，然后切歌全没反应，
/// 点一下暂停就好了」。抓 logcat 看到连刷 18 条
/// `[Music][WARN] 上一次加载还没结束（_busy=true）`，持续 10 秒，
/// 而 30 秒的加载超时**一次都没触发**。
///
/// 根因：just_audio 0.10.6 的 `play()` 文档（`just_audio.dart` 1068 行）写着
/// "The Future returned by this method completes when the playback
///  **completes or is paused or stopped**" —— 它要等歌播完才返回。
/// 于是 `finally { _busy = false; }` 永远等不到，`_busy` 恒为 true，
/// 之后每次切歌都被 `if (_busy) return` 静默吞掉。
///
/// ## 这个测试能做什么、不能做什么
///
/// 它**不能**证明运行时不会卡（那需要真机 + 真播放）。
/// 它只能钉住「源码里不许再写 `await _player.play()`」这一条 ——
/// 因为这是**唯一**的写法约定，而它极易被后来人"顺手加个 await"改回去
/// （看起来完全正常：await 一个 Future 是标准做法）。
///
/// ⚠️ 断言必须**排除注释行**。这里踩过两次假通过：先是用子串匹配，
/// 注释里的字被当成代码；后来加 `^` 锚定但仍然会命中
/// `// 也就是说 \`await _player.play()\` 要等...` 这种注释。
/// 所以下面先剥掉注释再匹配。**修改这个测试前请先读 `stripComments()`。**
void main() {
  /// 剥掉 Dart 的整行注释（`//` 开头）与块注释边界。
  ///
  /// 只做整行处理，不做行尾 `//` 处理 —— 我们断言的 `await _player.play()`
  /// 是独立语句，不会出现在行尾；而做行尾处理需要解析字符串里的 `//`，
  /// 那是另一个假通过的来源，不值得。
  String stripComments(String src) {
    final out = <String>[];
    var inBlock = false;
    for (final raw in src.split('\n')) {
      final line = raw.trim();
      if (inBlock) {
        if (line.contains('*/')) inBlock = false;
        continue;
      }
      if (line.startsWith('/*')) {
        if (!line.contains('*/')) inBlock = true;
        continue;
      }
      if (line.startsWith('//') || line.startsWith('///')) continue;
      out.add(raw);
    }
    return out.join('\n');
  }

  group('just_audio 的 play() 不许 await', () {
    late String code;

    setUp(() {
      final f = File('lib/providers/music_player_provider.dart');
      expect(f.existsSync(), isTrue, reason: '找不到 music_player_provider.dart');
      code = stripComments(f.readAsStringSync());
    });

    test('源码里没有 `await _player.play()`', () {
      // 只匹配真正会执行的语句：行首（去掉缩进）就是 await。
      final bad = RegExp(r'^\s*await\s+_player\.play\(\)', multiLine: true)
          .allMatches(code)
          .toList();
      expect(
        bad,
        isEmpty,
        reason: '发现 ${bad.length} 处 `await _player.play()`。\n'
            '它的 Future 要等歌播完/暂停/停止才完成（just_audio 文档），\n'
            'await 它会让 _busy 永远不复位 —— 表现成「切歌没反应，点暂停才好」。\n'
            '改成 unawaited(_player.play().catchError(...))。',
      );
    });

    test('play() 的三处调用点都用了 unawaited（反向确认改动还在）', () {
      // 这条是正向断言：保证修复没有被整个删掉/注释掉。
      // 三处：public play() / _playIndex / _onCompleted 的单曲循环分支。
      final ok = RegExp(r'unawaited\(_player\.play\(\)')
          .allMatches(code)
          .length;
      expect(
        ok,
        greaterThanOrEqualTo(3),
        reason: 'unawaited(_player.play() 只剩 $ok 处，'
            '预期至少 3 处（play() / _playIndex / 单曲循环）',
      );
    });

    test('stripComments 确实能剥掉注释（自测，防止断言被喂饱）', () {
      // ⚠️ 这条是给 stripComments 自己用的。今天已经两次栽在
      // 「测试匹配到了注释里的文字」上，所以工具本身也要有断言。
      const sample = '''
// await _player.play();   ← 这是注释，不算
/// await _player.play();  ← 也是注释
/* await _player.play(); */
void f() {
  await _player.play();  // 这一行是代码，但带行尾注释
}
''';
      final stripped = stripComments(sample);
      expect(stripped.contains('// await'), isFalse, reason: '行注释没剥掉');
      expect(stripped.contains('/// await'), isFalse, reason: '文档注释没剥掉');
      // 块注释里的内容也要消失
      expect(stripped.contains('/* await'), isFalse, reason: '块注释没剥掉');
      // 但真正的代码行必须留下 —— 否则这个测试就成了「因为全剥光所以永远通过」
      expect(stripped.contains('await _player.play();'), isTrue,
          reason: '真代码被误剥了，这个测试会变成假绿');
    });
  });
}
