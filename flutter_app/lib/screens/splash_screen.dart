import 'dart:async';
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import '../home/home_screen.dart';
import '../modules/module_registry.dart';
import '../providers/music_player_provider.dart';
import '../providers/settings_provider.dart';
import '../services/widget_deep_link_service.dart';
import 'login_screen.dart';

class SplashScreen extends StatefulWidget {
  const SplashScreen({super.key});

  @override
  State<SplashScreen> createState() => _SplashScreenState();
}

class _SplashScreenState extends State<SplashScreen> {
  Timer? _timer;

  @override
  void initState() {
    super.initState();

    WidgetsBinding.instance.addPostFrameCallback((_) {
      final sp = context.read<SettingsProvider>();
      final s = sp.settings;
      // 登录后落到**主界面**，不是聊天页。
      //
      // 用户 2026-11-29 定的：功能多了不代表每次打开都用聊天，所以聊天降级成
      // 主界面上的一个模块入口（见 lib/modules/module_registry.dart）。
      // ⚠️ 别改回 ChatScreen —— 那正是他 20:01 点出来的「app主界面没改」。
      final targetWidget =
          sp.isLoggedIn ? const HomeScreen() : const LoginScreen();

      // 桌面小组件点进来的深链（`lxai://music`）—— 登录了就直接落到那个模块。
      //
      // ⚠️ 必须 `consume` 而不是读 `pendingModuleId`：清空之后用户下次正常启动
      // 才不会被莫名其妙地送进音乐页。
      //
      // 只在**已登录**时用：没登录时深链没有意义（进去会被登录页顶回来），
      // 而且那条待处理的值不清会更糟 —— 用户登录完第一次进 App 就突然跳音乐。
      final deepLinkModule =
          sp.isLoggedIn ? WidgetDeepLinkService.instance.consumePendingModuleId() : null;
      if (!sp.isLoggedIn) {
        WidgetDeepLinkService.instance.consumePendingModuleId();
      }

      if (!s.enableSplash) {
        // 若用户关闭了启动页，立即秒进目标页面
        Navigator.of(context).pushReplacement(
          PageRouteBuilder(
            pageBuilder: (_, __, ___) => targetWidget,
            transitionDuration: Duration.zero,
          ),
        );
        _openDeepLinkModule(deepLinkModule);
        _resumeFromWidgetIfAsked();
        return;
      }

      final duration = s.splashDurationMs.clamp(300, 10000);
      _timer = Timer(Duration(milliseconds: duration), () {
        if (mounted) {
          Navigator.of(context).pushReplacement(
            PageRouteBuilder(
              pageBuilder: (_, __, ___) => targetWidget,
              transitionsBuilder: (_, animation, __, child) {
                return FadeTransition(opacity: animation, child: child);
              },
              transitionDuration: const Duration(milliseconds: 300),
            ),
          );
          _openDeepLinkModule(deepLinkModule);
          _resumeFromWidgetIfAsked();
        }
      });
    });
  }

  /// 主界面落地之后再压一层目标模块。
  ///
  /// 为什么不直接 `pushReplacement` 到那个模块：那样**返回键会退出 App**
  /// （栈里只有音乐页）。先落主界面、再 push，用户按返回能回到主界面 ——
  /// 这正是"点小组件进音乐"该有的行为，也正是九宫格把聊天降级成入口的同一套逻辑。
  void _openDeepLinkModule(String? moduleId) {
    if (moduleId == null || !mounted) return;
    // 微延时：上一行的 pushReplacement 是同帧排队的，紧接着 push 第二层
    // 在部分 Flutter 版本上会撞上"正在导航中"。等一帧最省事。
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      // openModule 内部对未知 id 只打一行 debugPrint 不抛 —— 这里再挡一道，
      // 免得深链白名单和注册表漂移时静默变成"点了没反应"。
      if (moduleById(moduleId) == null) {
        debugPrint('[WidgetDeepLink] 模块 $moduleId 不在注册表里，忽略');
        return;
      }
      openModule(context, moduleId);
    });
  }

  /// 冷启动时点的是小组件那颗**播放键**（`lxai://music?play=1`）→ 起来后自己续播。
  ///
  /// ## 为什么这条必须单独处理
  ///
  /// 用户 2026-12-01 00:24 的原话：
  /// > 「因为放音乐需要 app 运行，没运行点小组件播放没反应，
  /// >   所以才需要点击播放能唤醒 app」
  ///
  /// 播放器实例在 Dart 侧，App 没跑就没人接那颗键的广播。所以播放键改走
  /// `PendingIntent.getActivity` 把 App 拉起来 —— 但**拉起不等于在放**。
  /// 不补这一步，用户看到的仍是「点播放 → App 打开了 → 还是没声音」，
  /// 和原来一样是「点了没反应」，只是换了个失败的样子。
  ///
  /// ⚠️ 必须等 `HomeScreen` 那一层压好之后再续播：`resumeForWidget` 内部会
  /// `init()` 读曲库、再 `_playIndex`，那里面会 `notifyListeners()`。
  /// 如果此时音乐页还没挂上，通知栏/小组件读到的仍是旧状态。
  void _resumeFromWidgetIfAsked() {
    if (!WidgetDeepLinkService.instance.consumePendingPlay()) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      unawaited(context.read<MusicPlayerProvider>().resumeForWidget());
    });
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final sp = context.watch<SettingsProvider>();
    final settings = sp.settings;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final splashImageBytes = sp.splashImageBytes;

    return Scaffold(
      backgroundColor: isDark ? const Color(0xFF0F172A) : Colors.white,
      body: Center(
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            if (splashImageBytes != null)
              Container(
                width: 90,
                height: 90,
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(22),
                  boxShadow: [
                    BoxShadow(
                      color: Colors.black.withOpacity(0.1),
                      blurRadius: 16,
                      offset: const Offset(0, 8),
                    ),
                  ],
                  image: DecorationImage(
                    image: MemoryImage(splashImageBytes),
                    fit: BoxFit.cover,
                  ),
                ),
              )
            else
              Container(
                width: 80,
                height: 80,
                decoration: BoxDecoration(
                  gradient: const LinearGradient(
                    colors: [Color(0xFF0284C7), Color(0xFF2563EB)],
                    begin: Alignment.topLeft,
                    end: Alignment.bottomRight,
                  ),
                  borderRadius: BorderRadius.circular(22),
                  boxShadow: [
                    BoxShadow(
                      color: const Color(0xFF0284C7).withOpacity(0.3),
                      blurRadius: 16,
                      offset: const Offset(0, 8),
                    ),
                  ],
                ),
                child: const Icon(
                  Icons.auto_awesome,
                  color: Colors.white,
                  size: 40,
                ),
              ),
            const SizedBox(height: 24),
            Text(
              settings.splashTitle.isNotEmpty ? settings.splashTitle : 'Aether-X',
              style: TextStyle(
                fontSize: 24,
                fontWeight: FontWeight.bold,
                letterSpacing: 0.5,
                color: isDark ? const Color(0xFFF1F5F9) : const Color(0xFF0F172A),
              ),
            ),
            const SizedBox(height: 8),
            Text(
              settings.splashSubtitle.isNotEmpty ? settings.splashSubtitle : 'Loading AI Experience',
              style: TextStyle(
                fontSize: 14,
                color: isDark ? const Color(0xFF64748B) : const Color(0xFF94A3B8),
                letterSpacing: 0.2,
              ),
            ),
            const SizedBox(height: 48),
            SizedBox(
              width: 24,
              height: 24,
              child: CircularProgressIndicator(
                strokeWidth: 2.5,
                color: const Color(0xFF0284C7).withOpacity(0.8),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
