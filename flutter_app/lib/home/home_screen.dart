import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../main.dart' show rootNavigatorKey;
import '../modules/module_registry.dart';
import '../providers/music_player_provider.dart';
import '../providers/settings_provider.dart';
import '../services/widget_deep_link_service.dart';
import '../utils/app_colors.dart';
import '../widgets/app_avatar.dart';
import '../widgets/music_mini_player.dart';

/// App 的启动落地页。
///
/// ## 为什么要有这一页
///
/// 用户 2026-11-29 定的：**登录后先到主界面，聊天降级成主界面上的一个入口**，
/// 不再默认打开就是聊天。理由是他的原话——功能多了不代表每次打开都用聊天。
///
/// 之前 `splash_screen.dart` 直接 `sp.isLoggedIn ? ChatScreen() : LoginScreen()`，
/// 于是「打开 App」和「进聊天」是同一件事，音乐、会话管理、设置全挤在聊天页的
/// 抽屉里。加一个功能就得往那个抽屉里再塞一行。
///
/// ## 这一页不管业务
///
/// 它只做三件事：读设置显示问候、按 [appModules] 画网格、点开就 push。
/// **不 import 任何具体页面**（那会重新把模块焊死在一起），跳转一律走
/// [openModule]。加功能 = 改 `module_registry.dart`，这个文件不用动。
class HomeScreen extends StatefulWidget {
  const HomeScreen({super.key});

  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends State<HomeScreen> {
  @override
  void initState() {
    super.initState();
    // App 已经在跑时点桌面小组件 → 走这里。
    //
    // 用 `rootNavigatorKey` 而不是 `context`：小组件点击可能在 App 处于后台时
    // 到达，那一刻本 State 的 context 未必可用；全局 key 指向 MaterialApp 的
    // 根 Navigator，一直在。
    //
    // ⚠️ 必须先把栈**弹回主界面**再压目标模块 —— 否则会出现用户报的那个
    // 「像浏览器叠加页面一样」：停在音乐页 → 点小组件 → 又压一层音乐 →
    // 返回一次回到主界面、再返回又是一层音乐。
    WidgetDeepLinkService.instance.onHotDeepLink = _openFromWidget;
  }

  @override
  void dispose() {
    // 和 initState 成对：不摘的话 HomeScreen 被销毁后这个闭包还会被调用，
    // 而那时它捕获的对象已经不在了。
    if (WidgetDeepLinkService.instance.onHotDeepLink == _openFromWidget) {
      WidgetDeepLinkService.instance.onHotDeepLink = null;
    }
    super.dispose();
  }

  /// 小组件热深链：先把导航栈清到最底（主界面），再压目标模块。
  void _openFromWidget(String moduleId) {
    final nav = rootNavigatorKey.currentState;
    if (nav == null) return;
    if (moduleById(moduleId) == null) {
      debugPrint('[HomeScreen] 深链模块 $moduleId 不在注册表里，忽略');
      return;
    }
    // 弹到最底 —— 保证栈里只有主界面这一层，然后再压一个模块。
    // 这样「返回」永远是回主界面，不会一层层退回旧的音乐页。
    nav.popUntil((route) => route.isFirst);
    nav.push(MaterialPageRoute<void>(builder: moduleById(moduleId)!.builder));

    // 点的是小组件那颗**播放键**（Uri 带 ?play=1）→ 顺手把歌续上。
    //
    // 用户 2026-12-01 00:24：「因为放音乐需要 app 运行，没运行点小组件播放
    // 没反应，所以才需要点击播放能唤醒 app」。热路径下 App 是在跑的，
    // 但**不一定在放**（可能刚切走、可能播完了），所以这里也要续。
    if (WidgetDeepLinkService.instance.consumePendingPlay()) {
      unawaited(context.read<MusicPlayerProvider>().resumeForWidget());
    }
  }

  @override
  Widget build(BuildContext context) {
    final sp = context.watch<SettingsProvider>();
    final settings = sp.settings;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final modules =
        appModules.where((m) => m.showInGrid).toList(growable: false);

    return Scaffold(
      body: SafeArea(
        bottom: false,
        child: Column(
          children: [
            _HomeHeader(
              isDark: isDark,
              greeting: _greeting(settings.activeModelDisplayName),
              account: settings.loginAccount,
              aiAvatar: sp.aiAvatarBytes,
              userAvatar: sp.userAvatarBytes,
            ),
            Expanded(
              child: GridView.builder(
                padding: const EdgeInsets.fromLTRB(16, 4, 16, 16),
                gridDelegate: const SliverGridDelegateWithMaxCrossAxisExtent(
                  // 手机上一行两个，平板上按宽度自动加列。写死 2 列在平板上会变成
                  // 两张巨卡，九宫格的意义就没了。
                  maxCrossAxisExtent: 220,
                  mainAxisSpacing: 12,
                  crossAxisSpacing: 12,
                  childAspectRatio: 1.45,
                ),
                itemCount: modules.length,
                itemBuilder: (context, i) => _ModuleCard(
                  module: modules[i],
                  isDark: isDark,
                ),
              ),
            ),
            // 迷你播放条：只在真有歌在放/暂停时占位，否则 SizedBox.shrink。
            // 放主界面而不是只放聊天页 —— 他现在可以在音乐模块里起播再退回主界面。
            //
            // ⚠️ 单独包一层 `SafeArea(top: false)`（2026-11-30 复查时发现的）：
            // 外层 SafeArea 是 `bottom: false`（让网格能滚到底），但那也意味着
            // 这块播放条会压在**底部手势条 / 导航栏**下面 —— 它的上一首/播放/
            // 下一首三个按钮正好在条子最右边，被手势条盖住一半时点不到。
            // 播放条是「要点的东西」，必须避开系统手势区；网格是「滚动的东西」，
            // 让它滚到屏幕真正底边才自然。两者取不同的边距是对的。
            const SafeArea(top: false, child: MusicMiniPlayer()),
          ],
        ),
      ),
    );
  }

  /// 按钟点给一句问候。**不写「晚上好」以外的时间词** —— 这台机器以前出现过
  /// 系统时钟慢 8 小时（2026-11-13），凌晨显示「下午好」会让人以为又坏了。
  String _greeting(String modelName) {
    final h = DateTime.now().hour;
    final String part;
    if (h < 5) {
      part = '夜深了';
    } else if (h < 11) {
      part = '早上好';
    } else if (h < 14) {
      part = '中午好';
    } else if (h < 18) {
      part = '下午好';
    } else {
      part = '晚上好';
    }
    return modelName.isEmpty ? part : '$part · $modelName';
  }
}

class _HomeHeader extends StatelessWidget {
  const _HomeHeader({
    required this.isDark,
    required this.greeting,
    required this.account,
    required this.aiAvatar,
    required this.userAvatar,
  });

  final bool isDark;
  final String greeting;
  final String account;

  /// 头像用 `Uint8List?` 而不是 `dynamic`：AppAvatar 的入参类型就是这个，
  /// 写成 dynamic 会把隐式转换留到运行期（analyze 也不报，静默错）。
  final Uint8List? aiAvatar;
  final Uint8List? userAvatar;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(20, 16, 20, 12),
      child: Row(
        children: [
          AppAvatar(
            imageBytes: aiAvatar,
            radius: 22,
            fallbackIcon: Icons.auto_awesome,
            semanticLabel: 'AI 头像',
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  greeting,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    fontSize: 18,
                    fontWeight: FontWeight.w700,
                    letterSpacing: 0.2,
                  ),
                ),
                if (account.isNotEmpty) ...[
                  const SizedBox(height: 2),
                  Text(
                    account,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 12,
                      color: AppColors.faint(context),
                    ),
                  ),
                ],
              ],
            ),
          ),
          AppAvatar(
            imageBytes: userAvatar,
            radius: 20,
            fallbackIcon: Icons.person_outline,
            semanticLabel: '用户头像',
          ),
        ],
      ),
    );
  }
}

class _ModuleCard extends StatelessWidget {
  const _ModuleCard({required this.module, required this.isDark});

  final AppModule module;
  final bool isDark;

  @override
  Widget build(BuildContext context) {
    // 深色下把品牌色压暗当底、亮一档当图标色；浅色反过来。直接拿纯品牌色铺满
    // 卡片在深色主题里会刺眼（2026-11-03 那条蓝边就是这么发现的）。
    final tint = isDark
        ? Color.alphaBlend(module.color.withOpacity(0.22),
            Theme.of(context).colorScheme.surface)
        : Color.alphaBlend(module.color.withOpacity(0.10), Colors.white);
    final iconColor = isDark
        ? Color.lerp(module.color, Colors.white, 0.45)!
        : module.color;

    return Material(
      color: tint,
      borderRadius: BorderRadius.circular(18),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: () => openModule(context, module.id),
        child: Padding(
          padding: const EdgeInsets.all(14),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Container(
                width: 38,
                height: 38,
                decoration: BoxDecoration(
                  color: isDark
                      ? Colors.white.withOpacity(0.10)
                      : Colors.white.withOpacity(0.85),
                  borderRadius: BorderRadius.circular(12),
                ),
                child: Icon(module.icon, size: 20, color: iconColor),
              ),
              Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    module.title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      fontSize: 15,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    module.subtitle,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 11,
                      color: AppColors.faint(context),
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}
