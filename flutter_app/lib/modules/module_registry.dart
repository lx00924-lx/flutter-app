import 'package:flutter/material.dart';

import '../screens/chat_screen.dart';
import '../screens/log_console_screen.dart';
import '../screens/music_screen.dart';
import '../screens/session_management_screen.dart';
import '../screens/settings_screen.dart';
import '../screens/weather_detail_screen.dart';

/// 主界面上的一个功能模块。
///
/// ## 为什么要单独抽这一层
///
/// 用户 2026-11-29 定的架构：**每个功能是独立模块，模块之间不互相 import**。
/// 以前音乐播放器是挂在聊天页抽屉里的一个 `ListTile`，于是
/// `chat_screen.dart` 直接 `import 'music_screen.dart'` —— 两个不相干的功能被
/// 焊在一起，加第三个功能就得再往聊天页里塞一行。功能一多，聊天页就变成了
/// 所有功能的目录，而它本来只是其中一个模块。
///
/// 现在反过来：**注册表是唯一的组合根**，只有它认识所有模块；模块自己不认识别人，
/// 界面层（比如迷你播放器）想跳到某个模块也只认 id，不认类。
///
/// ⚠️ 加新功能 = 在 [appModules] 里加一条。**不要**再往聊天页抽屉里加条目。
class AppModule {
  const AppModule({
    required this.id,
    required this.title,
    required this.subtitle,
    required this.icon,
    required this.color,
    required this.builder,
    this.showInGrid = true,
  });

  /// 稳定标识。**一旦发布就不要改** —— 界面层按它跳转。
  final String id;

  final String title;

  /// 卡片上的第二行。要短，说明「进去能干什么」，不是功能清单。
  final String subtitle;

  final IconData icon;

  /// 卡片图标底色。用固定的品牌色，不跟主题走 —— 九宫格里颜色是识别标志。
  final Color color;

  final WidgetBuilder builder;

  /// 是否出现在主界面网格里。`false` 表示只能按 id 跳转（比如调试页）。
  final bool showInGrid;
}

/// 主界面模块清单。**顺序即网格顺序** —— 聊天排第一，因为它是每天用得最多的。
const List<AppModule> appModules = <AppModule>[
  AppModule(
    id: 'chat',
    title: '对话',
    subtitle: '和 AI 聊天、派任务',
    icon: Icons.forum_outlined,
    color: Color(0xFF0284C7),
    builder: _buildChat,
  ),
  AppModule(
    id: 'music',
    title: '音乐',
    subtitle: '本地与云端曲库',
    icon: Icons.library_music_outlined,
    color: Color(0xFF7C3AED),
    builder: _buildMusic,
  ),
  AppModule(
    id: 'sessions',
    title: '会话',
    subtitle: '管理与备份',
    icon: Icons.inventory_2_outlined,
    color: Color(0xFF0891B2),
    builder: _buildSessions,
  ),
  AppModule(
    id: 'settings',
    title: '设置',
    subtitle: '外观、模型、权限',
    icon: Icons.settings_outlined,
    color: Color(0xFF475569),
    builder: _buildSettings,
  ),
  AppModule(
    id: 'logs',
    title: '日志',
    subtitle: '运行记录与排错',
    icon: Icons.terminal_outlined,
    color: Color(0xFFB45309),
    builder: _buildLogs,
    showInGrid: false,
  ),
  // 天气详情只从主界面天气卡进入，不单独占网格一格（#78/#66）。
  AppModule(
    id: 'weather',
    title: '天气',
    subtitle: '定位与天气',
    icon: Icons.wb_cloudy_outlined,
    color: Color(0xFF2563EB),
    builder: _buildWeather,
    showInGrid: false,
  ),
];

// 顶层函数而不是闭包：`const` 列表里只能放 const 可求值的东西。
Widget _buildChat(BuildContext context) => const ChatScreen();
Widget _buildMusic(BuildContext context) => const MusicScreen();
Widget _buildSessions(BuildContext context) => const SessionManagementScreen();
Widget _buildSettings(BuildContext context) => const SettingsScreen();
Widget _buildLogs(BuildContext context) => const LogConsoleScreen();
Widget _buildWeather(BuildContext context) => const WeatherDetailScreen();

/// 按 id 找模块，找不到返回 null（不抛异常 —— 界面层不该因为一个 id 拼错就崩）。
AppModule? moduleById(String id) {
  for (final m in appModules) {
    if (m.id == id) return m;
  }
  return null;
}

/// 打开某个模块。**这是模块之间唯一的跳转方式** —— 谁都不用 import 具体页面。
///
/// 返回一个 `Future`，页面关掉后完成，方便调用方在返回后做收尾（比如恢复输入法焦点）。
Future<void> openModule(BuildContext context, String id) async {
  final module = moduleById(id);
  if (module == null) {
    // 静默失败会让「点一下没反应」变成查不出来的问题，所以宁可吵一声。
    debugPrint('[module_registry] 未知模块 id: $id');
    return;
  }
  await Navigator.push(
    context,
    MaterialPageRoute<void>(builder: module.builder),
  );
}
