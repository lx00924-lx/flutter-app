import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:home_widget/home_widget.dart';

/// 桌面小组件点击后要跳到哪个模块 —— 这条链路的**唯一接收处**。
///
/// ## 为什么必须有这个类
///
/// 小组件的 `PendingIntent` 是 `HomeWidgetLaunchIntent.getActivity(ctx, MainActivity,
/// Uri.parse("lxai://music"))`。那个 Uri 只是**被塞进 Intent 的 data**，
/// `home_widget` 不会替我们解析它 —— 它只提供两个入口让 App 自己取：
///
/// - [HomeWidget.initiallyLaunchedFromHomeWidget]：冷启动时（App 没在跑）取一次；
/// - [HomeWidget.widgetClicked]：App 已在前台/后台时，再点小组件走的流。
///
/// ⚠️ 这两个都**必须显式调用**。不调的话症状是：点小组件能打开 App，
/// 但停在**主界面**，不会进音乐 —— 看起来像"点击没生效"，而其实 Intent
/// 早就送到了，只是没人读。
///
/// ## 为什么不在 MainActivity 里解析
///
/// 在 Kotlin 侧 `intent.data` 也能读，但那样要**两条独立的路**（冷启动 + onNewIntent），
/// 而且跨语言传模块名还得再定义一套约定。这里统一收成一个 URI 字符串，
/// 谁想加新入口（比如 `lxai://sessions`）只改 [_routeFor] 一处。
class WidgetDeepLinkService {
  WidgetDeepLinkService._();

  static final WidgetDeepLinkService instance = WidgetDeepLinkService._();

  /// 冷启动时拿到、还没被消费的模块 id。null = 没有待处理的深链。
  String? _pendingModuleId;

  /// 冷启动时拿到、还没被消费的「要开始播放」标志。
  ///
  /// ## 为什么需要它（用户 2026-12-01 00:24 的原话）
  ///
  /// > 「因为放音乐需要 app 运行，没运行点小组件播放没反应，
  /// >   所以才需要点击播放能唤醒 app」
  ///
  /// 播放器实例活在 **Dart 侧**，App 进程被杀就没有活的播放器 ——
  /// 小组件那颗播放键发的广播没人接，看起来就是「点了没反应」。
  ///
  /// 所以播放键的意图是「拉起 App 并续播」，Uri 带 `?play=1`。
  /// App 起来后读这个标志，自己把歌续上。
  /// 光把 App 拉到前台是不够的 —— 那只是「打开了音乐页」，还是没在放。
  ///
  /// ## 2026-12-01 补：**只在 App 没跑时**才拉起
  ///
  /// 用户反馈：「小组件点击播放暂停会进 app，通知栏的没事」——
  /// 上一版把播放键的 PendingIntent 直接做成了 `getActivity`，于是
  /// **App 明明在跑、点一下也被切到前台了**。
  ///
  /// 现在那颗键发广播（`CMD_TOGGLE`），由 `MusicControlReceiver` 判断：
  /// App 在跑就只控制播放；没跑才 `startActivity` 带 `?play=1`。
  /// 所以这条深链**只会在冷启动/后台拉起时**出现，正常情况下不会被触发。
  bool _pendingPlay = false;

  bool _inited = false;

  /// 当前待处理的模块 id（供启动页读取后决定落到哪一页）。
  String? get pendingModuleId => _pendingModuleId;

  /// 消费掉待处理的深链 —— **读一次就该清空**，否则用户下次正常打开 App
  /// 还会被莫名其妙地送进音乐页。
  String? consumePendingModuleId() {
    final id = _pendingModuleId;
    _pendingModuleId = null;
    return id;
  }

  /// 消费掉待处理的「要开始播放」标志。同样读一次就清空。
  bool consumePendingPlay() {
    final p = _pendingPlay;
    _pendingPlay = false;
    return p;
  }

  /// 在 `runApp` 之后尽早调用一次（见 `main.dart`）。
  Future<void> init() async {
    if (_inited) return;
    _inited = true;
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.android) return;

    // ① 冷启动路径：小组件把 App 从"没在跑"拉起来。
    try {
      final uri = await HomeWidget.initiallyLaunchedFromHomeWidget();
      _absorb(uri);
    } catch (e) {
      // 桌面端 / 单测里没有这个通道，静默降级即可。
      debugPrint('[WidgetDeepLink] 冷启动深链读取失败: $e');
    }

    // ② 热路径：App 已经在跑时再点小组件。
    //
    // widgetClicked 是 `Stream<Uri?>`，只在真的被点击时吐值（不是反复吐 null），
    // 所以不需要额外去重。
    try {
      HomeWidget.widgetClicked.listen(_absorb);
    } catch (e) {
      debugPrint('[WidgetDeepLink] 点击流订阅失败: $e');
    }
  }

  /// App 已经在跑时，点小组件要走的处理 —— 由 `HomeScreen`/`main` 挂进来。
  ///
  /// ## 为什么必须有这个回调（用户 2026-11-30 报的「页面叠加」）
  ///
  /// `MainActivity` 是 `singleTop`：App 已经在后台时点小组件，系统只是把
  /// **已有的那个 Activity 拉回前台**，`main()` 不会重跑、`SplashScreen` 也不会重建。
  /// 于是「[pendingModuleId] 存了值」这件事**没有任何人去读** ——
  /// 用户看到的就是：停在音乐页 → 点小组件 → 回到主界面 → 再按返回又是一层音乐。
  ///
  /// 这里存一个「怎么导航」的闭包，App 在前台/后台时由它直接压栈。
  void Function(String moduleId)? onHotDeepLink;

  void _absorb(Uri? uri) {
    if (uri == null) return;
    final id = _routeFor(uri);
    if (id == null) return;

    // `?play=1` = 用户点的是小组件那颗**播放键**，不是封面/标题。
    // 只有点那颗键才该顺手开播；点封面进音乐页不该替人自动放歌。
    final wantsPlay = _wantsPlay(uri);
    debugPrint('[WidgetDeepLink] 收到深链 $uri → 模块 $id'
        '${wantsPlay ? '（要求开始播放）' : ''}');

    // 热路径：App 已经在跑。直接交给 UI 层去导航，**不写 _pendingModuleId**
    // —— 那只给冷启动用，写进去反而会让下次正常启动突然跳音乐。
    final hot = onHotDeepLink;
    if (hot != null) {
      // ⚠️ `play` 标志必须在**调用 hot 之前**放进队列：热路径没有
      // `_pendingModuleId` 那一层缓冲，UI 层收到导航请求后会立刻去问
      // 「要不要放」，晚一步写就永远读不到了。
      if (wantsPlay) _pendingPlay = true;
      hot(id);
      return;
    }

    // 冷启动路径：还没挂回调，先存着等启动页来取。
    _pendingModuleId = id;
    if (wantsPlay) _pendingPlay = true;
  }

  /// Uri 里有没有 `play=1`（或任意非空/非 0 值）。
  bool _wantsPlay(Uri uri) {
    final v = uri.queryParameters['play'];
    if (v == null) return false;
    final t = v.trim().toLowerCase();
    return t.isNotEmpty && t != '0' && t != 'false';
  }

  /// URI → 模块 id。**只认 [_moduleRoutes] 里登记过的**，其余一律返回 null。
  ///
  /// 白名单而不是"取 host 当 id"：后者会让任何能发 Intent 的东西
  /// （比如别的 App 构造一个 `lxai://settings`）把我们带到任意页面。
  String? _routeFor(Uri uri) {
    if (uri.scheme != 'lxai') return null;
    // 注意 host 与 path 的差别：`lxai://music` 的 host 是 music、path 为空；
    // `lxai://music/x` 的 path 才是 `/x`。两者都接受，取第一个非空段。
    final key = uri.host.isNotEmpty
        ? uri.host
        : (uri.path.startsWith('/') ? uri.path.substring(1) : uri.path);
    if (key.isEmpty) return null;
    return _moduleRoutes.contains(key) ? key : null;
  }

  /// 小组件能跳的模块白名单。
  ///
  /// ⚠️ 这些 id 必须和 `module_registry.dart` 里 `appModules` 的 id 一致 ——
  /// 不一致的话 [openModule] 找不到就静默返回，症状同样是"点了没反应"。
  /// `test/widget_deep_link_test.dart` 里有一条测试把两边钉在一起。
  static const Set<String> _moduleRoutes = {
    'music',
    'weather',
    'chat',
    'sessions',
    'settings',
  };

  /// 给测试用的白名单只读副本。
  @visibleForTesting
  static Set<String> get moduleRoutes => Set.unmodifiable(_moduleRoutes);

  /// 给测试用：某个 Uri 算不算「要求开始播放」。
  ///
  /// 抽成静态入口而不是让测试去想办法调私有方法 —— 后者要么改可见性、
  /// 要么用反射，两种都会让测试和实现耦合得更紧。
  @visibleForTesting
  static bool wantsPlay(Uri uri) => instance._wantsPlay(uri);
}
