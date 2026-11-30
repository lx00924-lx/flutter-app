import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// 「小组件按钮真的能控制播放」这条链路的**跨文件契约**测试。
///
/// ## 为什么需要这个
///
/// 用户 2026-11-30 报的原话：**「桌面小组件没有控件播放，点击只能进app，
/// 播放暂停是假的，没有上一首下一首」**。
///
/// 根因是三颗按钮的 PendingIntent 全指向「打开 App」—— 点了只是拉起界面，
/// 看起来像在控制。修好之后，这条链路跨了**四个地方**：
///
/// ```
/// lx_music_widget.xml        按钮 id
///   → LxMusicWidgetProvider.kt  setOnClickPendingIntent(广播)
///   → AndroidManifest.xml       receiver 注册（缺了就是静默无反应！）
///   → MusicPlaybackService.kt   常量 + receiver 分支
///   → MusicNotificationBridge   sendCommand → Dart
/// ```
///
/// **任何一处断了，症状都是「点了没反应」**，而 `flutter analyze` 一个字都不会说
/// （它不读 XML、不读 manifest）。Kotlin 编译也只查类名和常量，**不查 manifest 注册**。
///
/// 所以这里把这几条契约钉死。测试在纯文件层面读源码 —— 不需要真机。
void main() {
  /// 从测试目录往上找仓库根。找不到就跳过（仓库可能被单独拷出去跑测试）。
  Directory? locateRepoRoot() {
    var dir = Directory.current;
    for (var i = 0; i < 6; i++) {
      final manifest = File(
        '${dir.path}/android/app/src/main/AndroidManifest.xml',
      );
      final layout = File(
        '${dir.path}/android/app/src/main/res/layout/lx_music_widget.xml',
      );
      if (manifest.existsSync() && layout.existsSync()) return dir;
      final parent = dir.parent;
      if (parent.path == dir.path) break;
      dir = parent;
    }
    return null;
  }

  final root = locateRepoRoot();
  if (root == null) {
    test('找不到 android 目录，跳过契约测试', () {
      markTestSkipped('未能在当前目录树上定位 AndroidManifest.xml，'
          '可能是在仓库外单独跑测试。');
    });
    return;
  }

  String read(String relative) {
    final f = File('${root.path}/$relative');
    expect(f.existsSync(), isTrue, reason: '缺少文件：$relative');
    return f.readAsStringSync();
  }

  /// 剥掉注释行（Kotlin/Dart 都是 `//`、`*`、`/*` 开头）。
  ///
  /// ⚠️ **必须剥**：反向验证时我把 `cmd.hashCode(),` 改成了 `0,`，
  /// 但测试**照样通过** —— 因为注释里写着「用 `cmd.hashCode()` 区分」，
  /// 正则匹配到了那行注释。这类假通过比没有测试更危险：
  /// 它会在真正坏掉时给出"绿"的信号。
  String stripComments(String src) => src
      .split('\n')
      .where((line) {
        final t = line.trimLeft();
        return !(t.startsWith('//') ||
            t.startsWith('*') ||
            t.startsWith('/*') ||
            t.startsWith('///'));
      })
      .join('\n');

  group('小组件按钮 → 广播 receiver 的链路', () {
    /// 精确匹配 `android:name=".MusicControlReceiver"`。
    ///
    /// ⚠️ 这里**不能**用 `contains('MusicControlReceiver')` —— 我第一版就是那么写的，
    /// 反向验证时把类名改成 `MusicControlReceiverTYPO`，测试**照样通过**
    /// （子串匹配），等于没测。判据必须锚定到完整属性值的边界。
    bool hasReceiverDeclaration(String manifest) => RegExp(
          r'android:name="\.?MusicControlReceiver"',
        ).hasMatch(manifest);

    test('MusicControlReceiver 在 manifest 里注册了', () {
      // ⚠️ 这条最要命：没注册的话 PendingIntent 照样能创建、照样「发出」，
      // 但没人接收 —— 症状就是「点了没反应」，且任何静态检查都不报。
      final manifest = read('android/app/src/main/AndroidManifest.xml');
      expect(
        hasReceiverDeclaration(manifest),
        isTrue,
        reason: 'MusicControlReceiver 没在 manifest 正确注册，小组件按钮会静默失效',
      );
    });

    test('receiver 是 exported="false"', () {
      // PendingIntent 以创建者身份发广播，所以 exported=false 收得到。
      // 若是 true，任何第三方 App 都能发这个广播控制播放。
      final manifest = read('android/app/src/main/AndroidManifest.xml');
      final match =
          RegExp(r'android:name="\.?MusicControlReceiver"').firstMatch(manifest);
      expect(match, isNotNull, reason: '先得找到 receiver 声明');
      final snippet = manifest.substring(
        match!.start,
        (match.end + 400).clamp(0, manifest.length),
      );
      expect(
        snippet.contains('android:exported="false"'),
        isTrue,
        reason: 'receiver 不该对第三方 App 开放（会被任意广播控制播放）',
      );
    });

    test('receiver 的 intent-filter 声明了 CONTROL 动作', () {
      final manifest = read('android/app/src/main/AndroidManifest.xml');
      final match =
          RegExp(r'android:name="\.?MusicControlReceiver"').firstMatch(manifest);
      expect(match, isNotNull);
      final snippet = manifest.substring(
        match!.start,
        (match.end + 400).clamp(0, manifest.length),
      );
      expect(
        snippet.contains('com.lx.app.music.CONTROL'),
        isTrue,
        reason: '缺少 CONTROL action，广播匹配不上',
      );
    });
  });

  group('小组件里三颗按钮的接线', () {
    late String widgetProvider;
    late String layout;

    setUp(() {
      // 用剥过注释的版本：注释里写着 `cmd.hashCode()` 之类的说明，
      // 不剥的话断言会被注释喂饱，永远为真。
      widgetProvider = stripComments(
        read('android/app/src/main/kotlin/com/lx/app/LxMusicWidgetProvider.kt'),
      );
      layout = read('android/app/src/main/res/layout/lx_music_widget.xml');
    });

    test('布局里三颗控制按钮的 id 都存在', () {
      for (final id in [
        'music_widget_prev',
        'music_widget_play',
        'music_widget_next',
      ]) {
        expect(
          layout.contains('@+id/$id'),
          isTrue,
          reason: '布局缺少 $id —— Provider 里 setOnClickPendingIntent 会找不到',
        );
      }
    });

    test('Provider 给三颗按钮都设了点击事件', () {
      for (final id in [
        'R.id.music_widget_prev',
        'R.id.music_widget_play',
        'R.id.music_widget_next',
      ]) {
        expect(
          widgetProvider.contains(id),
          isTrue,
          reason: 'Provider 没给 $id 设点击，那颗按钮是死的',
        );
      }
    });

    test('requestCode 按命令区分（不是同一个常量）', () {
      // ⚠️ 这是 FLAG_UPDATE_CURRENT 的语义坑：全用同一个 requestCode 时，
      // 后设置的 PendingIntent 会覆盖先前的 —— 三颗按钮全执行同一个动作，
      // 而且**看起来完全正常**（图标是对的，就是行为重复）。
      //
      // 锚定 `cmd.hashCode()` 而不是单独一个 `hashCode()` —— 后者只要文件里
      // 任何地方出现 hashCode 就过，等于没测。
      expect(
        RegExp(r'\bcmd\.hashCode\(\)').hasMatch(widgetProvider),
        isTrue,
        reason: 'controlIntent 的 requestCode 必须按命令区分，否则按钮互相覆盖',
      );
    });

    test('三颗按钮确实调的是 controlIntent（不是指向打开 App）', () {
      // 这条钉住「修好的那个 bug 不再回来」：曾经三颗按钮全指向
      // HomeWidgetLaunchIntent（打开 App），点了像在控制其实什么都没做。
      final controlCount = RegExp(r'controlIntent\(')
          .allMatches(widgetProvider)
          .length;
      // 定义 1 次 + 调用 3 次
      expect(
        controlCount,
        greaterThanOrEqualTo(4),
        reason: 'controlIntent 的调用次数太少，可能有按钮还指向「打开 App」',
      );
    });
  });

  group('Kotlin 侧的常量与分支', () {
    test('ACTION_CONTROL / EXTRA_COMMAND 都有定义', () {
      final service =
          read('android/app/src/main/kotlin/com/lx/app/MusicPlaybackService.kt');
      // 锚定 `const val` 定义，不是随便出现一次名字就过。
      expect(
        RegExp(r'const val ACTION_CONTROL\s*=\s*"com\.lx\.app\.music\.CONTROL"')
            .hasMatch(service),
        isTrue,
        reason: 'ACTION_CONTROL 的定义不对，广播 action 会跟 manifest 对不上',
      );
      expect(
        RegExp(r'const val EXTRA_COMMAND\s*=').hasMatch(service),
        isTrue,
      );
    });

    test('receiver 里有 ACTION_CONTROL 的处理分支', () {
      final service =
          read('android/app/src/main/kotlin/com/lx/app/MusicPlaybackService.kt');
      // 有分支但没 sendCommand = 广播收到后什么都不做（同样是「假的」）
      expect(
        service.contains('MusicNotificationBridge.sendCommand'),
        isTrue,
        reason: '收到广播后没往 Dart 转发，按钮仍然控制不了播放',
      );
    });
  });
}
