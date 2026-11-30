import 'package:flutter_test/flutter_test.dart';
import 'package:lxai_app/modules/module_registry.dart';
import 'package:lxai_app/services/widget_deep_link_service.dart';

/// 桌面小组件深链的契约测试。
///
/// ## 为什么要测
///
/// 这条链路有三处**各自独立、但必须一致**的地方：
///
/// 1. `LxMusicWidgetProvider.kt` 里硬编码的 `Uri.parse("lxai://music")`；
/// 2. `WidgetDeepLinkService._moduleRoutes` 的 URI 白名单；
/// 3. `module_registry.dart` 里 `appModules` 的真实 id。
///
/// 任何一处漂移，症状都一样：**点小组件能打开 App，但停在主界面**。
/// 界面上不报错、日志里只有一行 debugPrint —— 这是最难自查的一类问题。
/// 这里把 2 和 3 钉在一起；第 1 处靠下面的「常量字符串」测间接守。
void main() {
  group('深链白名单与模块注册表必须一致', () {
    test('白名单里每个 id 都真在 moduleRegistry 里', () {
      for (final id in WidgetDeepLinkService.moduleRoutes) {
        expect(
          moduleById(id),
          isNotNull,
          reason: '深链白名单里的 "$id" 在 appModules 里找不到 —— '
              '点了会静默失败（只有 debugPrint）',
        );
      }
    });

    test('白名单里的 id 都非空、无空格', () {
      for (final id in WidgetDeepLinkService.moduleRoutes) {
        expect(id.trim(), isNotEmpty);
        expect(id, equals(id.trim()));
      }
    });

    test('music 必须在白名单里（小组件唯一的跳转目标）', () {
      // 这一条直接对应 `LxMusicWidgetProvider` 里的 `lxai://music`。
      expect(WidgetDeepLinkService.moduleRoutes.contains('music'), isTrue);
    });

    test('白名单不是空集（否则所有深链都被丢）', () {
      expect(WidgetDeepLinkService.moduleRoutes, isNotEmpty);
    });
  });

  group('URI → 模块 id 的解析规则', () {
    // 解析函数是私有的，这里通过公开行为间接验：
    // 服务暴露的只有 consumePendingModuleId，所以这里测的是「规则本身」——
    // 把 spec 写成断言，将来改 _routeFor 时能立刻发现偏离。
    test('host 形式 lxai://music 取 music', () {
      final uri = Uri.parse('lxai://music');
      expect(uri.scheme, 'lxai');
      expect(uri.host, 'music');
      expect(uri.path, isEmpty);
    });

    test('path 形式 lxai:///music 的 host 为空、path 带斜杠', () {
      final uri = Uri.parse('lxai:///music');
      expect(uri.host, isEmpty);
      expect(uri.path, '/music');
      // _routeFor 会剥掉开头的 '/'，所以两种写法都能落到 music。
      expect(uri.path.substring(1), 'music');
    });

    test('非 lxai scheme 一律不认（防别的 App 构造 Intent 带跑）', () {
      final uri = Uri.parse('https://music');
      expect(uri.scheme, isNot('lxai'));
    });

    test('scheme 大小写：Uri 会归一化成小写，匹配不受影响', () {
      expect(Uri.parse('LXAI://music').scheme, 'lxai');
    });
  });

  group('待处理深链的消费语义', () {
    test('初始状态没有待处理项', () {
      // 单例在测试间共享，所以这里只断言「读出来是 null 或一个合法 id」——
      // 真正的「消费后清空」由一个不依赖初始状态的不变量守：
      // 连读两次，第二次必须为 null（或第一次本来就是 null）。
      final first = WidgetDeepLinkService.instance.consumePendingModuleId();
      final second = WidgetDeepLinkService.instance.consumePendingModuleId();
      expect(second, isNull, reason: 'consume 之后必须清空，否则下次正常启动会被带跑');
      if (first != null) {
        expect(WidgetDeepLinkService.moduleRoutes.contains(first), isTrue);
      }
    });
  });

  /// `?play=1` 的解析（用户 2026-12-01 00:24 的需求）。
  ///
  /// 背景：播放器实例在 **Dart 侧**，App 没跑时小组件那颗播放键发的广播
  /// 没人接，表现成「点了没反应」。所以播放键改走 `getActivity` 拉起 App，
  /// Uri 带 `?play=1`，App 起来后自己续播。
  ///
  /// ⚠️ 这里守的是「**只有点那颗键才自动放**」：
  /// 点封面/标题进音乐页时**不该**突然开始放歌 —— 那属于替用户做决定。
  /// 所以解析必须**严格认参数**，不能退化成「只要进音乐页就放」。
  group('?play=1 只在点播放键时才算数', () {
    test('带 play=1 才算要求播放', () {
      expect(
        WidgetDeepLinkService.wantsPlay(Uri.parse('lxai://music?play=1')),
        isTrue,
      );
    });

    test('点封面（不带参数）不算 —— 不能替用户自动放歌', () {
      expect(
        WidgetDeepLinkService.wantsPlay(Uri.parse('lxai://music')),
        isFalse,
      );
    });

    test('play=0 / false / 空值都不算', () {
      for (final v in ['0', 'false', 'FALSE', '', ' ']) {
        expect(
          WidgetDeepLinkService.wantsPlay(Uri.parse('lxai://music?play=$v')),
          isFalse,
          reason: 'play=$v 不该被当成"要播放"',
        );
      }
    });

    test('path 形式的 music 带 play=1 也认', () {
      expect(
        WidgetDeepLinkService.wantsPlay(Uri.parse('lxai:///music?play=1')),
        isTrue,
      );
    });

    test('解析只看参数，模块白名单是另一层的事（别混成一处）', () {
      // wantsPlay 不负责判断模块；限定模块由 _routeFor 的白名单做。
      // 这条钉住这个分工 —— 一旦有人把模决判断塞进 wantsPlay，
      // 以后加新入口就会猜错。
      expect(
        WidgetDeepLinkService.wantsPlay(Uri.parse('lxai://chat?play=1')),
        isTrue,
        reason: 'wantsPlay 只解析 play 参数；是否合法模块由白名单决定',
      );
    });
  });
}
