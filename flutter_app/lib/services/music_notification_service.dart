import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';

/// 各命令的具名常量。**改这里就不用改 switch**（switch 直接引用这些名字）。
///
/// 名字和 Kotlin 侧的 `CMD_*` 一一对应，`test/music_command_test.dart`
/// 会去读 Kotlin 源码交叉核对 —— 少一个、多一个都会失败。
const String kCmdToggle = 'toggle';
const String kCmdPlay = 'play';
const String kCmdPause = 'pause';
const String kCmdNext = 'next';
const String kCmdPrevious = 'previous';
const String kCmdStop = 'stop';
const String kCmdSeek = 'seek';

/// 通知栏回传的命令字面量 —— **Dart 侧的唯一来源**。
///
/// ## 为什么要把它们从散落的字符串收成常量
///
/// 这些值原本只以字面量出现两处：Kotlin 的 `MusicNotificationBridge.CMD_*`，
/// 和 `MusicPlayerProvider._handleNotificationCommand` 里的一串 `case '...'`。
/// 两边**没有任何东西把它们绑在一起** —— 以后有人在 Kotlin 加一个
/// `CMD_SHUFFLE = "shuffle"`、忘了在 Dart 加分支，症状是「按了没反应」，
/// 而 `default` 只打一行 debugPrint，几乎查不出来。
///
/// ## 为什么是 `const` 列表 + 集合，而不是 enum
///
/// 跨 MethodChannel 传过来的是**字符串**，enum 要先 `.name` 再转回来，
/// 多一层转换就多一个可能漂移的地方。直接拿 String 更贴近真相。
const List<String> kMusicCommands = <String>[
  kCmdToggle,
  kCmdPlay,
  kCmdPause,
  kCmdNext,
  kCmdPrevious,
  kCmdStop,
  kCmdSeek,
];

/// 上面那组的查表版（判断"这个命令认不认识"用）。
final Set<String> kMusicCommandSet = Set<String>.unmodifiable(kMusicCommands);

/// 通知栏音乐控件（Android）。
///
/// 分工很明确：
/// - **原生**只画通知、只把按钮事件送回来（见 `MusicPlaybackService.kt`）；
/// - **这里**把 Dart 侧的播放状态推过去，并把回来的命令转成回调；
/// - **播放状态只有一个真相源**：`MusicPlayerProvider`。
///
/// 为什么不做成前台服务：用户要求这个通知**能划掉**，而 Android 13 以前不允许
/// 滑动前台服务通知（他是 Android 12）。详见原生那边的类注释。
///
/// Windows 上这一整套是空实现 —— 那边的媒体控制走托盘菜单与 SMTC，
/// 是另一条完全不同的链路（`just_audio_windows` 刻意关掉了 SMTC）。
class MusicNotificationService {
  MusicNotificationService._();

  static final MusicNotificationService instance = MusicNotificationService._();

  static const MethodChannel _channel =
      MethodChannel('com.lx.app/music_notification');

  /// 通知栏/线控/锁屏按钮回来的命令。
  ///
  /// 值域见原生 `MusicNotificationBridge` 的 `CMD_*`，即下面 [kMusicCommands]。
  void Function(String command, Object? arg)? onCommand;

  bool _wired = false;
  bool _available = false;
  bool _notificationPermissionAsked = false;

  /// 上一次推给原生的状态指纹 —— 只在真的变化时才跨平台调用。
  ///
  /// 为什么需要这个：播放位置每秒都在变，如果照推不误，就是每秒一次
  /// MethodChannel 往返 + 每秒重建一次通知（安卓会明显卡顿、耗电）。
  /// 位置由原生按播放速率自己推算（PlaybackStateCompat 的 1.0f），我们只在
  /// 换歌 / 暂停 / 拖动进度时同步一次。
  String _lastFingerprint = '';

  /// 原生那边是否可用（非 Android 恒为 false）。
  bool get available => _available;

  /// 绑定通道。只调用一次；重复调用安全。
  ///
  /// ⚠️ Windows 上这个服务整条是空转（那边走托盘 + SMTC，是另一条链路），
  /// 但 `setMethodCallHandler` 这一句**仍然会执行** —— 它本身不会抛（通道
  /// 没注册只是永远收不到消息），所以没有平台守卫的必要。真正的门是
  /// [_available]：`isSupported` 在非 Android 上会抛 `MissingPluginException`，
  /// 于是 `_available` 保持 false，后面每个方法都第一行就 return。
  ///
  /// 换句话说：**别在这里加 `if (!Platform.isAndroid) return;`** —— 那会让
  /// Windows 上 `_wired` 提前置 true 却没绑 handler，将来某天 Windows 真要接
  /// 媒体键时会出现「服务说初始化了、其实没绑上」的静默失败。
  Future<void> init() async {
    if (_wired) return;
    _wired = true;
    _channel.setMethodCallHandler(_handleNativeCall);
    try {
      _available = await _channel.invokeMethod<bool>('isSupported') ?? false;
    } catch (e) {
      // 通道没注册（Windows / 单元测试）—— 静默降级，不影响播放
      _available = false;
      debugPrint('[MusicNotification] 原生通道不可用: $e');
    }
  }

  Future<Object?> _handleNativeCall(MethodCall call) async {
    if (call.method != 'onMusicCommand') return null;
    final raw = call.arguments;
    String command = '';
    Object? arg;
    if (raw is String) {
      command = raw;
    } else if (raw is Map) {
      command = raw['command']?.toString() ?? '';
      arg = raw['arg'];
    }
    if (command.isEmpty) return null;
    onCommand?.call(command, arg);
    return null;
  }

  /// 把当前播放状态推给原生。
  ///
  /// [positionMs] 不进指纹 —— 那是每秒都变的东西。只有换歌、播放/暂停、
  /// 进度被拖动（[forceSync] 为 true）时才真的发一次。
  ///
  /// [artwork] / [lyricLine] / [lyricNext] 是用户 2026-11-30 要的
  /// 「通知栏要专辑封面 + 歌词开关」。三条都**不进指纹**：
  /// - artwork 换歌才变，而换歌已经由 title 体现在指纹里，
  ///   算进指纹会让每次 title 变化都重传几十 KB；
  /// - 歌词每句都在变，进指纹等于每秒一次跨平台调用（正是那个老坑）。
  Future<void> sync({
    required bool hasTrack,
    required String title,
    required String artist,
    required bool isPlaying,
    required int durationMs,
    required int positionMs,
    Uint8List? artwork,
    String lyricLine = '',
    String lyricNext = '',
    bool forceSync = false,
  }) async {
    if (!_available) return;
    final fingerprint = '$hasTrack|$title|$artist|$isPlaying|$durationMs';
    if (!forceSync && fingerprint == _lastFingerprint) return;
    _lastFingerprint = fingerprint;

    // 通知权限：Android 13+ 没授权的话，通知会被系统直接丢掉，
    // 播放照常但"通知栏没东西"。所以第一次真要显示时才申请（不在冷启动时打扰用户）。
    if (hasTrack && !_notificationPermissionAsked) {
      _notificationPermissionAsked = true;
      await _ensurePermission();
    }

    try {
      await _channel.invokeMethod('updateState', <String, Object?>{
        'hasTrack': hasTrack,
        'title': title,
        'artist': artist,
        'isPlaying': isPlaying,
        'durationMs': durationMs,
        'positionMs': positionMs,
        // 只有真带图时才放进 map —— 省一次序列化。
        if (artwork != null && artwork.isNotEmpty) 'artwork': artwork,
        'lyricLine': lyricLine,
        'lyricNext': lyricNext,
      });
    } catch (e) {
      debugPrint('[MusicNotification] 同步状态失败: $e');
    }
  }

  String _lastLyricLine = '';
  String _lastLyricNext = '';

  /// 单独推一次歌词。
  ///
  /// 为什么不能复用 [sync]：`sync` 的指纹挡住了「同一首歌里的下一句」——
  /// 唱到下一句时 title / isPlaying 都没变，指纹相同直接 return，
  /// 歌词就永远停在第一句。所以歌词必须有自己的一路。
  Future<void> syncLyric({required String line, required String next}) async {
    if (!_available) return;
    if (line == _lastLyricLine && next == _lastLyricNext) return;
    _lastLyricLine = line;
    _lastLyricNext = next;
    try {
      await _channel.invokeMethod('updateLyric', <String, Object?>{
        'line': line,
        'next': next,
      });
    } catch (e) {
      debugPrint('[MusicNotification] 同步歌词失败: $e');
    }
  }

  /// 用户划掉通知 / 曲库清空时收起通知。
  Future<void> dismiss() async {
    if (!_available) return;
    _lastFingerprint = '';
    try {
      await _channel.invokeMethod('dismiss');
    } catch (e) {
      debugPrint('[MusicNotification] 收起通知失败: $e');
    }
  }

  /// 锁屏上显示到什么程度。
  ///
  /// [showOnLockScreen] 为 false 时锁屏上只有一条"音乐播放中"的占位（或干脆没有），
  /// 不暴露歌名。这是当初选方案 B 而不是 audio_service 的**直接原因**：
  /// 后者把这个值写死在源码里，App 里改不了。
  Future<void> setLockScreenVisible(bool showOnLockScreen) async {
    if (!_available) return;
    try {
      await _channel.invokeMethod('setLockScreenVisible', <String, Object?>{
        'visible': showOnLockScreen,
      });
    } catch (e) {
      debugPrint('[MusicNotification] 设置锁屏可见性失败: $e');
    }
  }

  Future<void> _ensurePermission() async {
    try {
      final plugin = FlutterLocalNotificationsPlugin();
      final android = plugin.resolvePlatformSpecificImplementation<
          AndroidFlutterLocalNotificationsPlugin>();
      if (android == null) return;
      final granted = await android.areNotificationsEnabled() ?? false;
      if (!granted) {
        await android.requestNotificationsPermission();
      }
    } catch (e) {
      // 拿不到权限也不阻断播放 —— 通知不显示而已
      debugPrint('[MusicNotification] 申请通知权限失败: $e');
    }
  }
}