import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:provider/provider.dart';
import 'package:hive_flutter/hive_flutter.dart';
import 'dart:async';
import 'dart:io' show Platform;
import 'providers/chat_provider.dart';
import 'providers/settings_provider.dart';
import 'providers/music_player_provider.dart';
import 'providers/weather_provider.dart';
import 'screens/log_console_screen.dart';
import 'screens/splash_screen.dart';
import 'services/notification_service.dart';
import 'services/image_storage_service.dart';
import 'services/storage_service.dart';
import 'services/tray_service.dart';
import 'services/widget_deep_link_service.dart';
import 'widgets/image_migration_overlay.dart';

/// 全局导航 Key，供服务层在收到顶号通知时安全弹窗与跳转
final GlobalKey<NavigatorState> rootNavigatorKey = GlobalKey<NavigatorState>();

void main() async {
  WidgetsFlutterBinding.ensureInitialized();

  // 把全局 debugPrint 同时接进 AppLogger。
  //
  // 为什么需要这一步：App 里所有诊断输出用的都是 debugPrint —— 它只写 stdout，
  // 而双击启动的桌面应用没有控制台，输出直接丢掉；设置页那个「调试日志」界面
  // 读的却是 AppLogger，两者此前**互不相通**，于是日志页几乎是空的（全项目只有
  // 日志页自己在写它）。结果是用户遇到"桥接不在线"这类问题时，一点现场都抓不到。
  //
  // 这里做一次桥接：原输出照旧（用重定向方式启动时仍能落盘），同时也进日志页。
  // AppLogger 有 500 条上限，不会涨爆内存。
  final originalDebugPrint = debugPrint;
  debugPrint = (String? message, {int? wrapWidth}) {
    originalDebugPrint(message, wrapWidth: wrapWidth);
    if (message != null && message.trim().isNotEmpty) {
      AppLogger.instance.log('DEBUG', 'App', message);
    }
  };

  // 初始化本地持久化 Hive 数据库 (并发异步打开，大幅提升启动速度；增加异常自动恢复机制)
  try {
    await Hive.initFlutter();
    await Future.wait([
      Hive.openBox('auth_box'),
    ]);
  } catch (e, stack) {
    debugPrint('Hive init warning: $e\n$stack');
    try {
      await Future.wait([
        Hive.openBox('auth_box'),
      ]);
    } catch (fallbackError) {
      debugPrint('Hive fallback failed: $fallbackError');
    }
  }

  if (Hive.isBoxOpen('auth_box')) {
    final storedSettings = Hive.box('auth_box').get('app_settings');
    if (storedSettings is Map && storedSettings['isLoggedIn'] == true) {
      final loginAccount =
          storedSettings['loginAccount']?.toString().trim() ?? '';
      if (loginAccount.isNotEmpty) {
        await StorageService.instance.openAccountScope(loginAccount);
      }
    }
  }

  // 配置沉浸式透明状态栏
  SystemChrome.setSystemUIOverlayStyle(
    const SystemUiOverlayStyle(
      statusBarColor: Colors.transparent,
      statusBarIconBrightness: Brightness.dark,
    ),
  );

  // 初始化本地通知：电脑端请求授权时要能在后台提醒到人
  // （初始化本身很轻，权限在真正要用时再申请，避免冷启动打断用户）
  unawaited(NotificationService.instance.init());

  // Windows：托盘常驻（关闭窗口 = 收进托盘；托盘图标体现 Agent 状态）
  // 失败不影响启动 —— 托盘只是锦上添花，不能因为一个原生插件挂掉就打不开 App
  if (!kIsWeb && Platform.isWindows) {
    try {
      await TrayService.instance.init();
    } catch (e) {
      debugPrint('Tray init failed: $e');
    }
  }

  // 桌面小组件点击进来的深链（`lxai://music` 这些）要在 runApp **之前**收。
  //
  // ⚠️ **必须 await**，不能 unawaited。这里有个真实的竞态：
  // SplashScreen 在 `addPostFrameCallback` 里读 `pendingModuleId` 决定落到哪页，
  // 而那一帧只比 `runApp` 晚几毫秒 —— 不 await 的话它大概率先跑，
  // 读到 null 就跳主界面，紧跟着深链才到位，于是"点了小组件却停在主界面"。
  //
  // 代价只是一个 IPC 往返（冷启动多几毫秒），换掉一个必现的竞态，值得。
  // 桌面端 / 单测里这条会抛 MissingPluginException，服务内部已吞掉。
  await WidgetDeepLinkService.instance.init();

  // #70：先把原图持久目录解析好（不阻塞在这里搬文件），这样启动早期渲染
  // 历史消息时同步路径解析就能把旧 cache/images 路径映射到新目录。
  try {
    await ImageStorageService.instance.ensureInitialized();
  } catch (e) {
    debugPrint('原图目录初始化失败: $e');
  }

  runApp(
    MultiProvider(
      providers: [
        ChangeNotifierProvider(create: (_) => SettingsProvider()),
        // 音乐播放器要读设置（缓存上限、锁屏可见性、账号身份），所以是 ProxyProvider：
        // 它监听 SettingsProvider 的变化，但不重建自己（`update` 里 `previous ?? ...`
        // 那行的意思就是"只创建一次，之后只靠监听"）—— 重建播放器会把正在放的歌停掉。
        ChangeNotifierProxyProvider<SettingsProvider, MusicPlayerProvider>(
          create: (ctx) =>
              MusicPlayerProvider(settings: ctx.read<SettingsProvider>())..init(),
          update: (ctx, settings, previous) =>
              previous ?? (MusicPlayerProvider(settings: settings)..init()),
        ),
        ChangeNotifierProxyProvider<SettingsProvider, ChatProvider>(
          create: (ctx) => ChatProvider(ctx.read<SettingsProvider>()),
          update: (ctx, settings, previous) =>
              previous ?? ChatProvider(settings),
        ),
        // 天气与定位（#78/#66）：状态机监听 SettingsProvider（账号切换 / 重登刷新登录槽位）。
        // 只创建一次：它自己通过 addListener 跟踪设置，重建会把正在进行的定位丢掉。
        ChangeNotifierProxyProvider<SettingsProvider, WeatherProvider>(
          create: (ctx) => WeatherProvider(settings: ctx.read<SettingsProvider>()),
          update: (ctx, settings, previous) =>
              previous ?? WeatherProvider(settings: settings),
        ),
      ],
      child: const TrayStatusBinder(
        child: LxaiApp(),
      ),
    ),
  );
}

/// 把「Agent 在线 / 等待用户处理 / 有未读回复」这三点变化喂给托盘图标。
///
/// 单独做成一个组件：托盘状态是**跨页面**的（用户可能停在设置页或已经收进托盘），
/// 挂在 Provider 树最外层才能一直跟着状态走。
class TrayStatusBinder extends StatefulWidget {
  const TrayStatusBinder({super.key, required this.child});

  final Widget child;

  @override
  State<TrayStatusBinder> createState() => _TrayStatusBinderState();
}

class _TrayStatusBinderState extends State<TrayStatusBinder>
    with WidgetsBindingObserver {
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  /// 窗口回到前台：未读清掉，托盘图标跟着回到「空闲」；同时补拉一次挂起状态。
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed || !mounted) return;
    final chat = context.read<ChatProvider>();
    chat.clearAgentUnread();
    // 后台期间系统会冻结 Dart 定时器、长连接也可能已被回收，回到前台立刻自检：
    // 补拉挂起的选择框（以及审批），并重新确认 Agent 在线状态 ——
    // 否则用户看到的是"回来还是断线样"，要等下一轮 4 秒轮询才恢复。
    unawaited(chat.refreshPendingQuestions());
    unawaited(chat.refreshPendingApprovals());
    unawaited(context.read<SettingsProvider>().refreshAgentStatus());
  }

  @override
  Widget build(BuildContext context) {
    final sp = context.watch<SettingsProvider>();
    final chat = context.watch<ChatProvider>();
    final waitingForUser =
        chat.pendingQuestion != null || chat.pendingApproval != null;
    final agentOnline = sp.settings.isHarnessOnline == true;
    final unread = chat.hasUnreadAgent;

    // build 期间不能直接做异步副作用，挪到帧后执行
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      unawaited(TrayService.instance.sync(
        agentOnline: agentOnline,
        waitingForUser: waitingForUser,
        unreadMessage: unread,
      ));
    });

    return widget.child;
  }
}

class LxaiApp extends StatelessWidget {
  const LxaiApp({super.key});

  @override
  Widget build(BuildContext context) {
    final settings = context.watch<SettingsProvider>();

    return MaterialApp(
      navigatorKey: rootNavigatorKey,
      title: 'LxAI · 本地 Agent',
      debugShowCheckedModeBanner: false,
      locale: const Locale('zh', 'CN'),
      supportedLocales: const [
        Locale('zh', 'CN'),
        Locale('en', 'US'),
      ],
      localizationsDelegates: const [
        GlobalMaterialLocalizations.delegate,
        GlobalWidgetsLocalizations.delegate,
        GlobalCupertinoLocalizations.delegate,
      ],
      themeMode: settings.isDarkMode ? ThemeMode.dark : ThemeMode.light,
      theme: ThemeData(
        useMaterial3: true,
        brightness: Brightness.light,
        colorSchemeSeed: const Color(0xFF0284C7), // 现代化科技蓝
        scaffoldBackgroundColor: const Color(0xFFF8FAFC),
        cardTheme: const CardThemeData(
          color: Colors.white,
          elevation: 0,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.all(Radius.circular(16)),
            side: BorderSide(color: Color(0xFFE2E8F0), width: 1),
          ),
        ),
        appBarTheme: const AppBarTheme(
          backgroundColor: Colors.white,
          elevation: 0,
          scrolledUnderElevation: 1,
          surfaceTintColor: Colors.transparent,
          titleTextStyle: TextStyle(
            color: Color(0xFF0F172A),
            fontSize: 18,
            fontWeight: FontWeight.w600,
          ),
        ),
      ),
      darkTheme: ThemeData(
        useMaterial3: true,
        brightness: Brightness.dark,
        colorSchemeSeed: const Color(0xFF38BDF8),
        scaffoldBackgroundColor: const Color(0xFF0F172A),
        cardTheme: const CardThemeData(
          color: Color(0xFF1E293B),
          elevation: 0,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.all(Radius.circular(16)),
            side: BorderSide(color: Color(0xFF334155), width: 1),
          ),
        ),
        appBarTheme: const AppBarTheme(
          backgroundColor: Color(0xFF0F172A),
          elevation: 0,
          scrolledUnderElevation: 1,
          surfaceTintColor: Colors.transparent,
          titleTextStyle: TextStyle(
            color: Color(0xFFF8FAFC),
            fontSize: 18,
            fontWeight: FontWeight.w600,
          ),
        ),
      ),
      // ⚠️ home 不能跟着设置走。`enableSplash` 是可变设置，一改就会重建 MaterialApp
      //    的 home，把当前导航栈（正是那个设置页）顶掉 —— 用户看到的是「勾一下开关
      //    就跳回聊天界面」（待办 #19）。统一先挂 SplashScreen：它在 initState 里
      //    自己判断开关和登录态，关了才零延迟跳到 Chat/Login。
      home: const SplashScreen(),
      builder: (context, child) => ImageMigrationOverlay(
        child: child ?? const SizedBox.shrink(),
      ),
    );
  }
}
