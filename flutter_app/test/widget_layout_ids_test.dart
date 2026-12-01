import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// 守住「小组件布局里的 id」和「Kotlin 里 set 的 id」之间的对应关系。
///
/// ## 为什么这个测试存在（2026-12-01）
///
/// 桌面小组件现在是四种尺寸，每种一个布局 XML + 一个 Provider 子类。
/// Kotlin 那边用 `RemoteViews.setTextViewText(R.id.xxx, ...)` 这类调用绑定控件。
///
/// ⚠️ **`RemoteViews` 对不存在的 id 不会静默失败**：它把一个 Action 记进队列，
/// 等系统真正 apply 的时候抛 `ActionException: Can't find view`。
/// 而那时候：
///
/// - `flutter analyze` 查的是 Dart，看不到 Kotlin；
/// - `flutter build apk` **能编过** —— `R.id.xxx` 是编译期常量，只要资源里有
///   这个名字就编得过，但"这个布局里有没有这个控件"是运行时才查的；
/// - 单测跑的是桌面环境，根本不加载 RemoteViews。
///
/// 所以**没有任何现有检查能抓住这类错**，只能靠这个测试。
///
/// ## 最容易出的三种错
///
/// 1. 给 2×1 布局里 set 一个它没有的控件（比如 `artist`）→ 运行时崩
/// 2. Kotlin 拼错 id（`music_widget_play` 写成 `music_widget_plays`）→ 运行时崩
/// 3. 布局里留了个没人用的 id（拆功能时漏删）→ 不崩，但是死代码
///
/// 这个测试三条都管。
///
/// ## 维护方式
///
/// 下面的 [_formIds] 是**手工维护**的「每种形态允许用哪些 id」。
/// 改 Kotlin 里 `when(form)` / `if (form ...)` 的分支时，**必须同步这张表** ——
/// 否则测试会红，而它红的时候通常意味着你真的漏改了一处。
void main() {
  const layoutDir = 'android/app/src/main/res/layout';

  /// 每种形态对应的布局文件名。
  const formLayouts = <String, String>{
    'MINI': 'lx_music_widget_mini.xml',
    'SQUARE': 'lx_music_widget_square.xml',
    'STANDARD': 'lx_music_widget.xml',
    'LARGE': 'lx_music_widget_large.xml',
  };

  /// 每种形态**允许**使用的 id（和 `MusicWidgetProviderBase.bind` 的分支一一对应）。
  ///
  /// 和 Kotlin 的对应关系（`MusicWidgetProviderBase.bind`）：
  /// - 所有形态：root / art / title / play
  /// - 非 MINI：artist
  /// - SQUARE：next
  /// - STANDARD / LARGE：prev / next / repeat / shuffle / lyrics / lyric
  const formIds = <String, List<String>>{
    'MINI': [
      'music_widget_root',
      'music_widget_art',
      'music_widget_title',
      'music_widget_play',
    ],
    'SQUARE': [
      'music_widget_root',
      'music_widget_art',
      'music_widget_title',
      'music_widget_artist',
      'music_widget_play',
      'music_widget_next',
    ],
    'STANDARD': [
      'music_widget_root',
      'music_widget_art',
      'music_widget_title',
      'music_widget_artist',
      'music_widget_play',
      'music_widget_prev',
      'music_widget_next',
      'music_widget_repeat',
      'music_widget_shuffle',
      'music_widget_lyrics',
      'music_widget_lyric',
    ],
    'LARGE': [
      'music_widget_root',
      'music_widget_art',
      'music_widget_title',
      'music_widget_artist',
      'music_widget_play',
      'music_widget_prev',
      'music_widget_next',
      'music_widget_repeat',
      'music_widget_shuffle',
      'music_widget_lyrics',
      'music_widget_lyric',
    ],
  };

  /// 从布局 XML 里抽 `android:id="@+id/xxx"` 的 id 集合。
  Set<String> idsInLayout(String file) {
    final f = File('$layoutDir/$file');
    expect(f.existsSync(), isTrue, reason: '找不到布局 $layoutDir/$file');
    final matches = RegExp(r'android:id="@\+id/(\w+)"')
        .allMatches(f.readAsStringSync());
    return matches.map((m) => m.group(1)!).toSet();
  }

  group('小组件布局与 Kotlin 的 id 约定', () {
    test('每种尺寸的布局都含它该有的 id（漏了就是运行时崩溃）', () {
      for (final entry in formIds.entries) {
        final form = entry.key;
        final layout = formLayouts[form]!;
        final actual = idsInLayout(layout);
        final missing = entry.value.where((id) => !actual.contains(id)).toList();
        expect(
          missing,
          isEmpty,
          reason: '$form 用的是 $layout，但布局里没有这些 id：$missing\n'
              'Kotlin 的 bind() 会在 $form 形态下 set 它们，'
              '而 RemoteViews 对不存在的 id 会在 apply 时抛 '
              '`ActionException: Can\'t find view` —— 那是运行时崩溃，'
              'flutter analyze 和构建都抓不到。',
        );
      }
    });

    test('布局里没有多余的 id（拆功能时漏删的死控件）', () {
      for (final entry in formLayouts.entries) {
        final form = entry.key;
        final actual = idsInLayout(entry.value);
        final allowed = formIds[form]!.toSet();
        final extra = actual.where((id) => !allowed.contains(id)).toList();
        expect(
          extra,
          isEmpty,
          reason: '$form 的 ${entry.value} 里有这些 id 没被 Kotlin 用过：$extra\n'
              '要么是拆功能时漏删了控件，要么是加了控件却没在 '
              '`MusicWidgetProviderBase.bind` 里绑定它。',
        );
      }
    });

    test('Kotlin 里引用的每个小组件 id 都真实存在（防拼错）', () {
      // Kotlin 里所有 `R.id.music_widget_*` 引用，必须落在某个形态的清单里。
      // 拼错一个字母的话，这里就会红 —— 而在真机上那是 `ActionException`。
      const kt = 'android/app/src/main/kotlin/com/lx/app/LxMusicWidgetProvider.kt';
      final f = File(kt);
      expect(f.existsSync(), isTrue, reason: '找不到 $kt');

      final referenced = RegExp(r'R\.id\.(music_widget_\w+)')
          .allMatches(f.readAsStringSync())
          .map((m) => m.group(1)!)
          .toSet();

      expect(referenced, isNotEmpty,
          reason: '在 $kt 里一个 R.id.music_widget_* 都没找到 —— 正则失效了，'
              '这条测试已经失去意义');

      final known = formIds.values.expand((v) => v).toSet();
      final unknown = referenced.where((id) => !known.contains(id)).toList();
      expect(
        unknown,
        isEmpty,
        reason: 'Kotlin 引用了清单里没有的 id：$unknown\n'
            '要么是拼错了，要么是新增了控件但没登记到 formIds。\n'
            '无论哪种，真机上都可能是 `Can\'t find view` 崩溃。',
      );
    });

    test('四个 info xml 各自指向正确的布局', () {
      // 布局对了但 info xml 指错，症状是「选了 2×2 却显示 4×1 的样子」——
      // 看起来像"尺寸没生效"，很难想到是 xml 指错了。
      const expected = <String, String>{
        'lx_music_widget_info.xml': 'lx_music_widget',
        'lx_music_widget_info_mini.xml': 'lx_music_widget_mini',
        'lx_music_widget_info_square.xml': 'lx_music_widget_square',
        'lx_music_widget_info_large.xml': 'lx_music_widget_large',
      };
      for (final e in expected.entries) {
        final f = File('android/app/src/main/res/xml/${e.key}');
        expect(f.existsSync(), isTrue, reason: '找不到 ${e.key}');
        final src = f.readAsStringSync();
        expect(
          src.contains('@layout/${e.value}"'),
          isTrue,
          reason: '${e.key} 的 initialLayout/previewLayout 应指向 @layout/${e.value}',
        );
      }
    });
  });
}
