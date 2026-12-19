import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import '../models/app_settings.dart';
import 'lyrics_service.dart';

/// 桌面歌词（悬浮在其他 App 上面的那行字）。
///
/// ## 分工
///
/// - **原生**（`DesktopLyrics.kt`）只负责画两行字、跟手拖动、贴边；
/// - **这里**负责决定「现在该显示哪一行」，并且**只在换行时**才推 update。
///
/// ⚠️ 2026-12-19：Android `engine_mode=native` 时「算当前句 / 推浮窗」已经搬进原生
/// （`NativeLyricsController`），Dart 的 `sync` **只在 Dart 回退时用**；native 下本服务只镜像
/// 设置 / 路径并通知原生重读。两条路径不要同时推，否则同一句会被两边抢着写。
///
/// 逐帧推进位置的活儿交给播放器与原生显示，不走通道 —— 一秒几十次跨
/// MethodChannel 会掉帧，也和通知栏那边「指纹不含 positionMs」同一个原则。
///
/// ## 为什么默认关
///
/// 它要「显示在其他应用上层」权限（`SYSTEM_ALERT_WINDOW`），那是个敏感权限，
/// 系统不会弹请求框、只能跳设置页让用户自己开。所以默认关，由设置页那个
/// 开关触发 [ensurePermission]。
class DesktopLyricsService {
  DesktopLyricsService._();

  static final DesktopLyricsService instance = DesktopLyricsService._();

  static const MethodChannel _channel =
      MethodChannel('com.lx.app/desktop_lyrics');

  bool _available = false;
  bool _inited = false;

  /// 上一次推过去的行文本。**判重用**，同一行不重复过通道。
  String _lastText = '';
  String _lastNext = '';

  bool get isAvailable => _available;

  Future<void> init() async {
    if (_inited) return;
    _inited = true;
    if (!Platform.isAndroid) return;
    try {
      _available = await _channel.invokeMethod<bool>('isSupported') ?? false;
    } catch (e) {
      debugPrint('[DesktopLyrics] isSupported 失败: $e');
      _available = false;
    }
  }

  /// 有没有悬浮窗权限；没有就跳系统设置页让用户开。
  ///
  /// 返回**跳转后立刻的状态**（通常是 false —— 用户还没点）。真正的判定
  /// 要等他回来再 [init] 一次，或者直接调 [isSupported]。
  Future<bool> ensurePermission() async {
    if (!Platform.isAndroid) return false;
    try {
      final ok = await _channel.invokeMethod<bool>('isSupported') ?? false;
      _available = ok;
      if (ok) return true;
      await _channel.invokeMethod<void>('requestPermission');
      return false;
    } catch (e) {
      debugPrint('[DesktopLyrics] 请求权限失败: $e');
      return false;
    }
  }

  /// 重新问一次原生「现在有没有权限」。
  Future<bool> refreshAvailability() async {
    if (!Platform.isAndroid) return false;
    try {
      _available = await _channel.invokeMethod<bool>('isSupported') ?? false;
      return _available;
    } catch (e) {
      debugPrint('[DesktopLyrics] refresh 失败: $e');
      return false;
    }
  }

  /// 按当前播放位置算出该显示哪一行，然后推给原生。
  ///
  /// [position] 必须是**真实播放位置**（provider 的 position）。传 null 或
  /// 歌词为空时只把浮窗清成透明，不销毁 —— 销毁再建会闪、还会重置用户
  /// 拖好的位置。
  Future<void> sync({
    required Lyrics lyrics,
    required Duration position,
    required AppSettings settings,
  }) async {
    if (!Platform.isAndroid) return;
    if (!settings.desktopLyricsEnabled) {
      if (_lastText.isNotEmpty) {
        await _safe('hide');
        _lastText = '';
        _lastNext = '';
      }
      return;
    }

    final lines = lyrics.lines;
    final String text;
    final String next;
    if (lines.isEmpty) {
      // 用户 2026-11-30：「没有歌词的曲开桌面歌词就显示展示没有歌词」。
      //
      // ⚠️ 这里**不能留空串**。原来 `text = ''` 会撞上下面的判重
      // （`_lastText` 初始也是空串 → 直接 return），结果是：
      // - 第一次开开关、这首歌没词 → 浮窗**根本不出现**，用户以为开关坏了；
      // - 上一首有词、切到没词的歌 → 浮窗**留着上一首最后一句**，显示的是错的词。
      //
      // 显示一句明确的话，比空着或者串词都强。
      text = '没有歌词';
      next = '';
    } else {
      // 用唯一的 `activeLyricIndex`，不要在这里再写一遍扫描 ——
      // 这份和 `LyricsView` 里那份漂开之后，就会出现「App 里第三句、
      // 桌面上第二句」，而两边单看都没错。
      final found = activeLyricIndex(lyrics, position);
      // 还没唱到第一句时显示第一句（预览），不是空 —— 空着用户会以为没生效。
      final cur = found < 0 ? 0 : found;
      text = lines[cur].text;
      next = cur + 1 < lines.length ? lines[cur + 1].text : '';
    }

    // 判重：同一行同一句不重复过通道。
    if (text == _lastText && next == _lastNext) return;
    final isFirstPush = _lastText.isEmpty && text.isNotEmpty;
    _lastText = text;
    _lastNext = next;

    if (isFirstPush) {
      // ⚠️ 顺序**必须是 show → 再 setTextScale / setColor**（2026-11-30 复查改的）。
      //
      // 原来是反的：先 setTextScale/setColor，再 show。而原生那边这两个方法
      // 改的是 `currentLine` / `nextLine` 两个 TextView —— 它们**在 createView
      // 之前是 null**（createView 由 show 触发）。所以第一次显示时那两次调用
      // 全是空操作，视图建出来用的是 `createView` 里写死的默认值（17sp / 白色）。
      //
      // 后果很具体：设置里选了 150% 和淡黄，关掉 App 再开、打开桌面歌词，
      // 浮窗还是默认的白字 17sp —— 只有去设置页**重新选一次**（那里选完会调
      // applyStyle）才生效。而 `_applySettings()` 在 init 时也调 applyStyle，
      // 但那一刻视图同样还没建，一样是空操作。
      //
      // 现在先 show（内部 `createView` + `update`），再设字号颜色；两条都走
      // mainHandler，同一 Looper 上 FIFO，所以后发的必然在 createView 之后执行。
      await _safe('show', {'text': text, 'next': next});
      await _safe('setTextScale', {'percent': settings.desktopLyricsTextScale});
      await _safe('setColor', {'color': settings.desktopLyricsColor});
    } else {
      await _safe('update', {'text': text, 'next': next});
    }
  }

  /// 设置改了字号/颜色时立刻应用（不等下一句）。
  Future<void> applyStyle(AppSettings settings) async {
    if (!Platform.isAndroid) return;
    if (!settings.desktopLyricsEnabled) return;
    await _safe('setTextScale', {'percent': settings.desktopLyricsTextScale});
    await _safe('setColor', {'color': settings.desktopLyricsColor});
  }

  /// 2026-12-19：把歌词显示设置镜像给原生歌词控制器。
  ///
  /// native 模式下歌词由服务自己按播放位置算，不再需要 Dart 的 `sync`；强停后服务
  /// 从这份镜像读开关 / 字号 / 颜色（Dart 的 AppSettings 存在 Hive，原生读不到）。
  Future<void> syncNativeSettings(AppSettings settings) async {
    if (!Platform.isAndroid) return;
    await _safe('syncNativeSettings', {
      'widgetLyricEnabled': settings.musicWidgetLyric,
      'desktopLyricsEnabled': settings.desktopLyricsEnabled,
      'textScale': settings.desktopLyricsTextScale,
      // 0xFFFFFFFF 这类 ARGB 值超出 Kotlin Int；按有符号 32 位传，避免 Number 类型错。
      'color': settings.desktopLyricsColor.toSigned(32),
    });
  }

  /// 手动选过的本地歌词路径映射（Hive 在 Dart 这边，原生没有）。
  Future<void> syncNativeLyricPaths(Map<String, String> paths) async {
    if (!Platform.isAndroid) return;
    await _safe('setLocalLyricPaths', {'paths': paths});
  }

  /// 歌词导入 / 删除 / 重新读取后，让原生重读当前曲目。
  Future<void> reloadNativeLyrics() async {
    if (!Platform.isAndroid) return;
    await _safe('reloadLyrics');
  }

  Future<void> hide() async {
    if (!Platform.isAndroid) return;
    _lastText = '';
    _lastNext = '';
    await _safe('hide');
  }

  /// 通道调用包一层，**不让悬浮窗的异常冒到播放流程里**。
  ///
  /// 歌词浮窗挂了不该让音乐停 —— 那正是用户最讨厌的「一个次要功能拖垮主功能」。
  Future<void> _safe(String method, [Map<String, dynamic>? args]) async {
    try {
      await _channel.invokeMethod<void>(method, args);
    } catch (e) {
      debugPrint('[DesktopLyrics] $method 失败: $e');
    }
  }
}

/// 给调用方用的便捷入口：给定曲目 + 播放位置，算好该显示的歌词。
///
/// 内部用 `activeLyricIndex`（唯一那份「找当前行」的实现），语义是
/// **还没唱到第一句时预览第一句** —— 浮窗空着用户会以为没生效。
LyricsLineView? currentLyricLine(Lyrics lyrics, Duration position) {
  final lines = lyrics.lines;
  if (lines.isEmpty) return null;
  final found = activeLyricIndex(lyrics, position);
  // 这里是**展示决定**（预览第一句），不是查找语义，所以折叠放在这一层。
  final cur = found < 0 ? 0 : found;
  return LyricsLineView(
    index: cur,
    text: lines[cur].text,
    next: cur + 1 < lines.length ? lines[cur + 1].text : '',
  );
}

/// 某一刻「该显示什么」的结果。
class LyricsLineView {
  const LyricsLineView({
    required this.index,
    required this.text,
    required this.next,
  });

  final int index;
  final String text;
  final String next;
}
