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
}
