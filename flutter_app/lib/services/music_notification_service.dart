import 'dart:async';
import 'dart:convert';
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

/// 切换**桌面歌词**浮窗（通知栏那颗「词」按钮）。
///
/// ⚠️ 注意它**不是**「让通知栏显示歌词」。用户 2026-11-30 明确说过：
/// 「不是通知栏歌词，是桌面歌词，通知栏不显示歌词，太挤了」。
/// 所以这颗按钮的作用是开关桌面上那个浮窗，通知栏正文只显示歌手。
const String kCmdToggleDesktopLyrics = 'lyrics';

/// 桌面小组件的「循环」按钮：全部循环 → 单曲循环 → 不循环，循环轮换。
const String kCmdRepeat = 'repeat';

/// 桌面小组件的「随机」按钮：开关随机播放。
const String kCmdShuffle = 'shuffle';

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
  kCmdToggleDesktopLyrics,
  kCmdRepeat,
  kCmdShuffle,
];

/// 上面那组的查表版（判断"这个命令认不认识"用）。
final Set<String> kMusicCommandSet = Set<String>.unmodifiable(kMusicCommands);

/// 原生播放服务推来的状态快照（① 反向通道，2026-12-08）。不可变。
///
/// ⚠️ [index] = -1、[queueVersion] = 0 是「③ 队列未实现」的占位，**不是无效包**，别丢。
class MusicEngineSnapshot {
  const MusicEngineSnapshot({
    required this.owner,
    required this.index,
    required this.isPlaying,
    required this.positionMs,
    required this.durationMs,
    required this.trackKey,
    required this.shuffle,
    required this.repeatMode,
    required this.queueVersion,
    this.lyricLine = '',
    this.lyricNext = '',
    this.lyricIndex = -1,
  });

  /// `NONE` / `DART` / `NATIVE`（Kotlin `PlaybackOwner.name`）。
  final String owner;
  final int index;
  final bool isPlaying;
  final int positionMs;
  final int durationMs;

  /// Dart 侧的 `track.id`（不是路径）。
  final String trackKey;
  final bool shuffle;

  /// `all` / `one` / `off`，与 `MusicRepeatMode.name` 一致。
  final String repeatMode;
  final int queueVersion;

  /// 2026-12-19：原生歌词控制器算出的当前句 / 下一句 / 行下标（-1 = 没词或未到首句）。
  /// 只读状态；App 内歌词列表仍由 Dart 自己加载，这三项是当前行的权威来源。
  final String lyricLine;
  final String lyricNext;
  final int lyricIndex;

  /// 字段缺失或类型不对返回 null（调用方只记 WARN，不往下传）。
  static MusicEngineSnapshot? tryParse(Object? raw) {
    if (raw is! Map) return null;
    final owner = raw['owner'];
    final index = raw['index'];
    final isPlaying = raw['isPlaying'];
    final positionMs = raw['positionMs'];
    final durationMs = raw['durationMs'];
    final trackKey = raw['trackKey'];
    final shuffle = raw['shuffle'];
    final repeatMode = raw['repeatMode'];
    final queueVersion = raw['queueVersion'];
    final lyricLine = raw['lyricLine'];
    final lyricNext = raw['lyricNext'];
    final lyricIndex = raw['lyricIndex'];
    if (owner is! String ||
        index is! num ||
        isPlaying is! bool ||
        positionMs is! num ||
        durationMs is! num ||
        trackKey is! String ||
        shuffle is! bool ||
        repeatMode is! String ||
        queueVersion is! num) {
      return null;
    }
    return MusicEngineSnapshot(
      owner: owner,
      index: index.toInt(),
      isPlaying: isPlaying,
      positionMs: positionMs.toInt(),
      durationMs: durationMs.toInt(),
      trackKey: trackKey,
      shuffle: shuffle,
      repeatMode: repeatMode,
      queueVersion: queueVersion.toInt(),
      lyricLine: lyricLine is String ? lyricLine : '',
      lyricNext: lyricNext is String ? lyricNext : '',
      lyricIndex: lyricIndex is num ? lyricIndex.toInt() : -1,
    );
  }
}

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
    // ⚠️ 用 if / else if，别改 switch —— switch 漏 case 会静默吞掉（2026-12-08）。
    if (call.method == 'onStateSnapshot') {
      final snap = MusicEngineSnapshot.tryParse(call.arguments);
      if (snap == null) {
        debugPrint('[MusicNotification][WARN] 快照字段缺失或类型不对，丢弃: ${call.arguments}');
      } else {
        onStateSnapshot?.call(snap);
      }
      return null;
    } else if (call.method == 'onEngineError') {
      // 2026-12-18（B 切片）：原生云歌换票失败等明确错误，必须让界面看得见。
      // 2026-12-19：原生改传 {message, trackId}（带曲目守卫）；纯字符串老格式仍兼容。
      final raw = call.arguments;
      var message = '原生播放引擎出错';
      var trackId = '';
      if (raw is Map) {
        message = raw['message']?.toString() ?? message;
        trackId = raw['trackId']?.toString() ?? '';
      } else if (raw != null) {
        message = raw.toString();
      }
      onEngineError?.call(message, trackId);
      return null;
    } else if (call.method != 'onMusicCommand') {
      return null;
    }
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

  /// 只把播放位置写进原生存储（强停后小组件续播用）。不刷新通知、不触发交棒。
  /// 失败就算了：下一秒还会再写。
  Future<void> savePosition(int positionMs) async {
    if (!_available) return;
    try {
      await _channel.invokeMethod<Object?>(
          'savePosition', <String, Object?>{'positionMs': positionMs});
    } catch (_) {}
  }

  /// 把用户选的播放引擎（`'dart'` | `'native'`）写进原生自己的存储（2026-12-08）。
  ///
  /// 原生只读不写；强停后服务据此决定自己出声还是进 App。
  /// ⚠️ 这一笔只是通道，UI 开关与切换交接流程在 ② 的下一笔。
  Future<void> setEngineMode(String mode) async {
    if (!_available) return;
    try {
      await _channel
          .invokeMethod<Object?>('setEngineMode', <String, Object?>{'mode': mode});
    } catch (e) {
      debugPrint('[MusicNotification][WARN] 设置播放引擎失败: $e');
    }
  }

  /// 读原生存的播放引擎（只在 provider init 时调一次，结果进内存缓存）。读不到按 `'dart'`。
  Future<String> getEngineMode() async {
    if (!_available) return 'dart';
    try {
      final v = await _channel.invokeMethod<String>('getEngineMode');
      return v == 'native' ? 'native' : 'dart';
    } catch (e) {
      debugPrint('[MusicNotification][WARN] 读取播放引擎失败，按 dart 处理: $e');
      return 'dart';
    }
  }

  /// engine=native 时把 App 界面的按钮转给原生服务（遥控器）。命令值用 `kCmd*`。
  Future<void> engineCommand(String command, {Object? arg}) async {
    if (!_available) return;
    try {
      await _channel.invokeMethod<Object?>('engineCommand',
          <String, Object?>{'command': command, if (arg != null) 'arg': arg});
    } catch (e) {
      debugPrint('[MusicNotification][WARN] 转发命令 $command 失败: $e');
    }
  }

  /// engine=native 时在原生**已持有**的队列里按 [trackId] 切歌（2026-12-10，队列归原生第一步）。
  ///
  /// 只传 id 不传下标：Dart 的 `_tracks` 与原生队列的下标可能因本地文件缺失而不同
  /// （2026-12-18 起原生队列也含云端歌）。
  /// 返回 false = 通道不通 / 播放器不在 / 这首不在原生队列里 —— 调用方回退 [engineStart]。
  Future<bool> engineSkipTo(String trackId) async {
    if (!_available) return false;
    try {
      final ok = await _channel.invokeMethod<bool>(
          'engineSkipTo', <String, Object?>{'trackId': trackId});
      return ok ?? false;
    } catch (e) {
      debugPrint('[MusicNotification][WARN] engineSkipTo 失败，回退 engineStart: $e');
      return false;
    }
  }

  /// 切引擎 dart → native 时让原生从 [positionMs] 接手这一首（② UI，2026-12-08）。
  ///
  /// 6 个参数分开传，**不走 [engineCommand] 的 `arg` 塞 Map**（Any 参数类型易错）。
  /// 返回 false = 通道没调通 / 原生拒收（provider 立刻回滚）；true 只代表「已发出」，
  /// 真成功要等快照 owner=NATIVE。
  ///
  /// [tracks]（③-B，2026-12-08）：服务持有的队列，非空时序列化成 `tracksJson` 一起传。
  /// 格式与 Kotlin `LxNativePlayer.parseQueue` 对齐：`[{"id","path","title","artist"}]`。
  /// 为空 / null 时不传，原生退回单曲路径（队列长度 1）。
  Future<bool> engineStart({
    required String trackId,
    required String path,
    required String title,
    required String artist,
    required int positionMs,
    required bool autoplay,
    List<Map<String, Object?>>? tracks,
  }) async {
    if (!_available) return false;
    try {
      final ok = await _channel.invokeMethod<bool>('engineStart', <String, Object?>{
        'trackId': trackId,
        'path': path,
        'title': title,
        'artist': artist,
        'positionMs': positionMs,
        'autoplay': autoplay,
        if (tracks != null && tracks.isNotEmpty) 'tracksJson': jsonEncode(tracks),
      });
      return ok ?? false;
    } catch (e) {
      debugPrint('[MusicNotification][WARN] engineStart 失败: $e');
      return false;
    }
  }

  /// 2026-12-18（B 方案纵向切片）：native 引擎下播一首**云端**曲目。
  ///
  /// 原生自己用 [setNativeAuth] 同步过去的登录态去 `/api/music/list` 换票，
  /// 再用 Media3 SimpleCache 播放；Dart 只给曲目元数据。返回 true 只代表已发出。
  Future<bool> engineStartCloud({
    required String trackId,
    required String serverId,
    required String sha256,
    required String title,
    required String artist,
    required int positionMs,
    required bool autoplay,
  }) async {
    if (!_available) return false;
    try {
      final ok = await _channel.invokeMethod<bool>('engineStartCloud', <String, Object?>{
        'trackId': trackId,
        'serverId': serverId,
        'sha256': sha256,
        'title': title,
        'artist': artist,
        'positionMs': positionMs,
        'autoplay': autoplay,
      });
      return ok ?? false;
    } catch (e) {
      debugPrint('[MusicNotification][WARN] engineStartCloud 失败: $e');
      return false;
    }
  }

  /// 把 App 的登录态同步给原生（只给换票需要的两项 + 地址/设备类型，**不传密码**）。
  ///
  /// 2026-12-18（B 切片）：原生在 Dart 不在时也要能自己向中继换票。
  /// 退出登录 / 换账号时 Dart 会再调一次（空值即清空）。
  Future<void> setNativeAuth({
    required String userId,
    required String clientSessionId,
    required String baseUrl,
    required String deviceType,
    required int cacheCapMb,
  }) async {
    if (!_available) return;
    try {
      await _channel.invokeMethod<Object?>('setNativeAuth', <String, Object?>{
        'userId': userId,
        'clientSessionId': clientSessionId,
        'baseUrl': baseUrl,
        'deviceType': deviceType,
        'cacheCapMb': cacheCapMb,
      });
    } catch (e) {
      debugPrint('[MusicNotification][WARN] 同步原生登录态失败: $e');
    }
  }

  /// 2026-12-18（B 缓存合并）：原生 SimpleCache 的「key → 已缓存字节数」快照。
  ///
  /// key 是带 `music:` 前缀的完整 cache key；是否算「已缓存」由调用方拿曲目
  /// sizeBytes 比较，部分缓存不能算。失败/不可用时返回空（不静默改状态）。
  Future<Map<String, int>> getNativeMusicCacheSnapshot() async {
    if (!_available) return const <String, int>{};
    try {
      final raw = await _channel.invokeMethod<Object?>('getNativeMusicCacheSnapshot');
      if (raw is Map) {
        return <String, int>{
          for (final e in raw.entries)
            if (e.value is num) e.key.toString(): (e.value as num).toInt(),
        };
      }
    } catch (e) {
      debugPrint('[MusicNotification][WARN] 读原生缓存快照失败: $e');
    }
    return const <String, int>{};
  }

  /// 2026-12-18（B 缓存合并）：清原生 SimpleCache；[keepKey] 是正在播放那首的完整 cache key。
  /// 返回 removeResource 的 key 数（不是字节数）。
  Future<int> clearNativeMusicCache({String? keepKey}) async {
    if (!_available) return 0;
    try {
      final n = await _channel.invokeMethod<int>('clearNativeMusicCache', <String, Object?>{
        if (keepKey != null && keepKey.isNotEmpty) 'keepKey': keepKey,
      });
      return n ?? 0;
    } catch (e) {
      debugPrint('[MusicNotification][WARN] 清原生缓存失败: $e');
      return 0;
    }
  }

  /// 2026-12-18（B 缓存合并）：把原生缓存按 LRU 压到 [capMb] 以下（0=不限）。
  /// 返回释放的字节数。
  Future<int> enforceNativeMusicCacheCap({required int capMb, String? keepKey}) async {
    if (!_available) return 0;
    try {
      final n = await _channel.invokeMethod<int>('enforceNativeMusicCacheCap', <String, Object?>{
        'capMb': capMb,
        if (keepKey != null && keepKey.isNotEmpty) 'keepKey': keepKey,
      });
      return n ?? 0;
    } catch (e) {
      debugPrint('[MusicNotification][WARN] 原生缓存压上限失败: $e');
      return 0;
    }
  }

  /// 把当前播放状态推给原生。
  ///
  /// [positionMs] 不进指纹 —— 那是每秒都变的东西。只有换歌、播放/暂停、
  /// 进度被拖动（[forceSync] 为 true）时才真的发一次。
  ///
  /// [artwork] 不进指纹：换歌才变，而换歌已经由 title 体现在指纹里，
  /// 算进去会让每次 title 变化都重传几十 KB。
  ///
  /// ⚠️ **没有歌词参数了**。用户 2026-11-30 明确说：
  /// 「不是通知栏歌词，是桌面歌词，通知栏不显示歌词，太挤了」。
  /// 通知栏正文只显示歌手。歌词归桌面浮窗，由「词」按钮控制。
  Future<void> sync({
    required bool hasTrack,
    required String title,
    required String artist,
    required bool isPlaying,
    required int durationMs,
    required int positionMs,
    Uint8List? artwork,
    String? path,
    String? trackId,
    bool forceSync = false,
  }) async {
    if (!_available) return;
    final fingerprint =
        '$hasTrack|$title|$artist|$isPlaying|$durationMs|${path ?? ''}';
    if (!forceSync && fingerprint == _lastFingerprint) return;
    _lastFingerprint = fingerprint;

    // 通知权限：Android 13+ 没授权的话，通知会被系统直接丢掉，
    // 播放照常但"通知栏没东西"。所以第一次真要显示时才申请（不在冷启动时打扰用户）。
    if (hasTrack && !_notificationPermissionAsked) {
      _notificationPermissionAsked = true;
      await _ensurePermission();
    }

    try {
      final res = await _channel.invokeMethod<Object?>('updateState', <String, Object?>{
        'hasTrack': hasTrack,
        'title': title,
        'artist': artist,
        'isPlaying': isPlaying,
        'durationMs': durationMs,
        'positionMs': positionMs,
        // 只有真带图时才放进 map —— 省一次序列化。
        if (artwork != null && artwork.isNotEmpty) 'artwork': artwork,
        // 只有 Android 本地曲目才带真实磁盘路径：原生据此在强停后续播（saveTrack）。
        if (path != null && path.isNotEmpty) 'path': path,
        // 与 path 同规则：只有本地曲目才带。原生存为 lastTrackId，快照 trackKey 取它。
        if (path != null && path.isNotEmpty && trackId != null && trackId.isNotEmpty)
          'trackId': trackId,
      });
      // 交棒（C1 阶段 1）：原生刚把播放让回来，带回了停下的位置和曲目路径。
      if (res is Map) {
        final pos = res['handoffPositionMs'];
        final path = res['handoffPath'];
        if (pos is num && path is String && path.isNotEmpty) {
          onNativeHandoff?.call(path, Duration(milliseconds: pos.toInt()));
        } else {
          debugPrint('[MusicNotification][WARN] 交棒返回值不完整，忽略: $res');
        }
      }
    } catch (e) {
      debugPrint('[MusicNotification] 同步状态失败: $e');
    }
  }

  /// 原生交棒回 Dart 时调用（由 provider 挂上）。参数：曲目路径、原生停下的位置。
  void Function(String path, Duration position)? onNativeHandoff;

  /// ① 反向通道：服务推来的状态快照（2026-12-08）。订阅方**只读**，绝不回写原生。
  void Function(MusicEngineSnapshot snapshot)? onStateSnapshot;

  /// 2026-12-18（B 切片）：原生引擎的明确错误（云歌换票失败等）。
  ///
  /// 2026-12-19：第二个参数是报错时那一首的 `track.id`（空串 = 老格式没带）——
  /// 调用方据此忽略晚到的旧曲目错误，别把它显示到刚切过去的新歌上。
  void Function(String message, String trackId)? onEngineError;

  /// 把**桌面歌词开关的当前状态**推给原生，让「词」按钮显示成开/关。
  ///
  /// 只影响那颗按钮的图标，不影响正文（正文永远是歌手）。
  Future<void> setDesktopLyricsOn(bool on) async {
    if (!_available) return;
    if (on == _lastLyricsOn) return;
    try {
      await _channel.invokeMethod('setLyricsOn', <String, Object?>{'on': on});
      // 成功后才记缓存：失败时保留旧值，下次同步还会重试，
      // 否则缓存会短路掉重试，按钮图标就一直和实际开关对不上。
      _lastLyricsOn = on;
    } catch (e) {
      debugPrint('[MusicNotification] 同步「词」按钮状态失败: $e');
    }
  }

  bool _lastLyricsOn = false;

  /// 用户划掉通知 / 曲库清空时收起通知。
  Future<void> dismiss() async {
    if (!_available) return;
    _lastFingerprint = '';
    // 原生 clear() 会把 lyricsOn 复位成 false；这里同步复位缓存，
    // 否则再播放时 setDesktopLyricsOn(true) 被缓存短路，「词」按钮显示成关。
    _lastLyricsOn = false;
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
