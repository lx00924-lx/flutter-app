import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:lxai_app/services/music_notification_service.dart';

/// 通知栏命令值域的**跨语言**契约测试。
///
/// ## 为什么这条测试要去读 Kotlin 源码
///
/// 命令值存在两个地方，**中间没有任何编译期联系**：
///
/// - 原生：`MusicNotificationBridge.kt` 的 `const val CMD_* = "..."`；
/// - Dart：`music_notification_service.dart` 的 `kCmd*` 常量。
///
/// Kotlin 那边用的是 `sendCommand(MusicNotificationBridge.CMD_NEXT)`，
/// Dart 这边收到的是**裸字符串**。有人在 Kotlin 加一个 `CMD_SHUFFLE`
/// 却忘了在 Dart 的 switch 里加分支，编译两边都过、单测也全绿 ——
/// 症状是「按了没反应」，`default` 只打一行日志。
///
/// 所以这里直接**把 Kotlin 文件当文本读**，抽出 `CMD_\w+ = "值"` 两两配对，
/// 和 Dart 侧 `kMusicCommands` 逐项比。这不是"聪明的测试"，是最笨但唯一
/// 能在没有真机的情况下抓到漂移的办法。
///
/// ## 找不到 Kotlin 文件时
///
/// 跳过而不是失败：这个仓库的 `flutter_app/` 有可能被单独拷贝出去跑测试
/// （那时 `android/` 不在预期相对路径上）。跳过会打印原因，不会静默。
void main() {
  /// 从当前测试文件往上找仓库根，再定位 Kotlin 源。
  ///
  /// 用向上查找而不是写死相对层级：`flutter test` 的工作目录取决于调用方式
  /// （有时是 `flutter_app/`，有时是仓库根），写死 `../android/...` 会时好时坏。
  File? locateKotlinBridge() {
    var dir = Directory.current;
    for (var i = 0; i < 6; i++) {
      final candidate = File(
        '${dir.path}/flutter_app/android/app/src/main/kotlin/com/lx/app/'
        'MusicNotificationBridge.kt',
      );
      if (candidate.existsSync()) return candidate;
      final candidate2 = File(
        '${dir.path}/android/app/src/main/kotlin/com/lx/app/'
        'MusicNotificationBridge.kt',
      );
      if (candidate2.existsSync()) return candidate2;
      final parent = dir.parent;
      if (parent.path == dir.path) break;
      dir = parent;
    }
    return null;
  }

  group('命令值域：Dart 常量 ⇄ Kotlin CMD_*', () {
    test('两边命令集合完全一致（多一个少一个都算失败）', () {
      final kt = locateKotlinBridge();
      if (kt == null) {
        markTestSkipped('找不到 MusicNotificationBridge.kt，跳过跨语言比对');
        return;
      }
      final src = kt.readAsStringSync();
      // 匹配: const val CMD_XXX = "value"
      final re = RegExp(r'const\s+val\s+CMD_\w+\s*=\s*"([^"]+)"');
      final ktValues = re
          .allMatches(src)
          .map((m) => m.group(1)!)
          .toSet();

      expect(ktValues, isNotEmpty, reason: 'Kotlin 里一个 CMD_* 都没抽到，正则过时了？');

      final dartValues = kMusicCommands.toSet();

      final onlyKotlin = ktValues.difference(dartValues);
      final onlyDart = dartValues.difference(ktValues);

      expect(
        onlyKotlin,
        isEmpty,
        reason: '原生有、Dart 没接：$onlyKotlin —— 按了会掉进 default（只有一行日志）',
      );
      expect(
        onlyDart,
        isEmpty,
        reason: 'Dart 有、原生不会发：$onlyDart —— 多余分支，或 Kotlin 那边改名了',
      );
    });

    test('每个 Kotlin 命令都能在 kMusicCommandSet 里查到', () {
      final kt = locateKotlinBridge();
      if (kt == null) {
        markTestSkipped('找不到 Kotlin 源，跳过');
        return;
      }
      final src = kt.readAsStringSync();
      final re = RegExp(r'const\s+val\s+CMD_\w+\s*=\s*"([^"]+)"');
      for (final m in re.allMatches(src)) {
        final v = m.group(1)!;
        expect(
          kMusicCommandSet.contains(v),
          isTrue,
          reason: '命令 "$v" 不在 Dart 的 kMusicCommandSet 里',
        );
      }
    });
  });

  group('Dart 常量的自洽性', () {
    test('kMusicCommands 无重复', () {
      expect(
        kMusicCommands.length,
        kMusicCommands.toSet().length,
        reason: '有重复项',
      );
    });

    test('kMusicCommands 全是非空、无空格的小写标识符', () {
      for (final c in kMusicCommands) {
        expect(c.trim(), isNotEmpty);
        expect(c, equals(c.trim()));
        expect(
          RegExp(r'^[a-z]+$').hasMatch(c),
          isTrue,
          reason: '"$c" 不像命令值（应该全是小写字母）',
        );
      }
    });

    test('kMusicCommandSet 与 kMusicCommands 内容一致', () {
      expect(kMusicCommandSet, equals(kMusicCommands.toSet()));
    });

    test('长度是 10（7 个原有 + 今日新增的 3 个）', () {
      // 这个数字本身不是契约，是"有人偷偷加/删了一个"的提醒。
      // 真要增减命令，改这里 + Kotlin，并想清楚 Dart 侧要不要接。
      //
      // 2026-11-30 从 7 涨到 10，新增的三个都是当天用户要的：
      // - lyrics：通知栏「词」按钮，开关**桌面歌词浮窗**
      //   （⚠️ 不是「通知栏显示歌词」—— 他明确说过通知栏别放歌词，太挤）
      //   ⚠️ 原本叫 toggle_lyrics，被下面「纯小写字母」那条测试拦下了 ——
      //      命名规则既然定了就遵守，改命令名而不是放宽测试。
      // - repeat：小组件「循环」按钮，全部循环 → 单曲循环 → 不循环
      // - shuffle：小组件「随机」按钮
      expect(kMusicCommands.length, 10);
    });
  });
}
