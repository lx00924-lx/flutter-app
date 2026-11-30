import 'package:flutter_test/flutter_test.dart';
import 'package:lxai_app/models/app_settings.dart';

/// `AppSettings` 的 **toMap ↔ fromMap 往返一致性**测试。
///
/// ## 为什么值得单独测
///
/// 这个类有 69 个键。加一个新字段要动**三处**：字段声明、`toMap` 写、
/// `fromMap` 读。**漏掉第三处的症状极隐蔽**：
/// - 编译照过（`fromMap` 用 `map['x'] as bool? ?? 默认`，缺键只是走默认）
/// - 运行不报错
/// - 用户看到的是「设置改了，重开 App 又变回去」
///
/// 2026-11-30 这轮加了两个字段（`musicNotificationLyric` /
/// `musicNotificationArtwork`），正好把这条守起来。
///
/// ⚠️ 这里**故意不做「用反射遍历所有字段」**：Dart 没反射，
/// 而用文本正则去数键又会引入「注释喂饱断言」那一类假通过
/// （2026-11-30 踩过，见 `widget_control_contract_test.dart`）。
/// 所以宁可显式列出要守的字段 —— 加字段时手动加一行，比假绿强。
void main() {
  group('往返一致性', () {
    test('默认值往返后完全不变', () {
      final original = AppSettings();
      final round = AppSettings.fromMap(original.toMap());

      // 这次新增的两个字段
      expect(
        round.musicNotificationLyric,
        original.musicNotificationLyric,
        reason: 'musicNotificationLyric 往返丢失 —— 多半是 fromMap 少读了一行',
      );
      expect(
        round.musicNotificationArtwork,
        original.musicNotificationArtwork,
        reason: 'musicNotificationArtwork 往返丢失 —— 多半是 fromMap 少读了一行',
      );

      // 音乐模块其他关键字段（同一个模块，一起守）
      expect(round.musicShowOnLockScreen, original.musicShowOnLockScreen);
      expect(round.musicCacheCapMb, original.musicCacheCapMb);
      expect(round.desktopLyricsEnabled, original.desktopLyricsEnabled);
      expect(round.desktopLyricsTextScale, original.desktopLyricsTextScale);
      expect(round.desktopLyricsColor, original.desktopLyricsColor);
    });

    test('改成非默认值也能往返（证明不是「两边都恰好是默认值」）', () {
      // ⚠️ 这条是关键。只测默认值的话，如果 toMap 写错键名、
      // fromMap 也读错同一个键名，两边一起错仍然相等 —— 测不出来。
      // 必须改成与默认相反的值，才能证明这条线路真的在传。
      final original = AppSettings(
        musicNotificationLyric: true, // 默认 false
        musicNotificationArtwork: false, // 默认 true
        musicShowOnLockScreen: false, // 默认 true
        desktopLyricsEnabled: true, // 默认 false
        musicCacheCapMb: 2048, // 默认 512
      );
      final round = AppSettings.fromMap(original.toMap());

      expect(round.musicNotificationLyric, isTrue);
      expect(round.musicNotificationArtwork, isFalse);
      expect(round.musicShowOnLockScreen, isFalse);
      expect(round.desktopLyricsEnabled, isTrue);
      expect(round.musicCacheCapMb, 2048);
    });

    test('toMap 里确实写了这两个新键', () {
      final map = AppSettings().toMap();
      expect(
        map.containsKey('musicNotificationLyric'),
        isTrue,
        reason: 'toMap 漏写 musicNotificationLyric，值永远不会落盘',
      );
      expect(
        map.containsKey('musicNotificationArtwork'),
        isTrue,
        reason: 'toMap 漏写 musicNotificationArtwork，值永远不会落盘',
      );
    });

    test('缺键时走默认值，不崩', () {
      // 老版本 App 存的 map 里没有这两个键 —— 升级后第一次启动会读它。
      final round = AppSettings.fromMap(<dynamic, dynamic>{});
      expect(round.musicNotificationLyric, isFalse);
      expect(round.musicNotificationArtwork, isTrue);
    });
  });
}
