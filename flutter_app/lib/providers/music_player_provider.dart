import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:audio_session/audio_session.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:just_audio/just_audio.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:uuid/uuid.dart';

import '../models/music_playlist.dart';
import '../models/music_track.dart';
import '../models/app_settings.dart';
import '../config/app_config.dart';
import '../services/artwork_reader.dart';
import '../services/music_cover_cache.dart';
import '../services/desktop_lyrics_service.dart';
import '../services/local_audio_server.dart';
import '../services/local_track_index_service.dart';
import '../services/lyrics_service.dart';
import '../services/music_api_service.dart';
import '../services/music_cache_service.dart';
import '../services/music_download_service.dart';
import '../services/music_library_service.dart';
import '../services/music_notification_service.dart';
import '../services/music_upload_service.dart';
import '../services/music_widget_service.dart';
import '../services/windows_known_folder_service.dart';
import '../services/windows_music_hotkey_service.dart';
import 'settings_provider.dart';

enum MusicRepeatMode { all, one, off }

/// 音乐模块的唯一状态源（界面读它；Android 出声方见下）。
///
/// Android 默认走原生 ExoPlayer 服务（`engine_mode=native`）：队列 / 播放 / 缓存 / 换票 /
/// 通知 / 小组件 / 桌面歌词 / 歌词行都归原生，本类从服务快照抄状态、把用户操作转过去。
/// **Dart 的 `just_audio` 旧路径仍保留**（2026-12-19 22:55 用户确认暂不删）：在 Android 上
/// 它是手动切回 `engine_mode=dart` 时的应急回退 / 对照实现，在 Windows 上则一直是唯一播放路径。
/// `just_audio` 在 Android 底层同样是 ExoPlayer，留它不是多一个解码引擎，而是留逃生舱；
/// 删除 Android 旧路前要先提醒用户，且不要动 Windows 的 Dart 播放与语音消息 / TTS 的 AudioPlayer。
///
/// 为什么从 `audioplayers` 换到 `just_audio`：需要 **边播边缓存** 这件事。
/// `just_audio` 的 LockCachingAudioSource 能在播放的同时把整首下到本地文件，
/// 而且第二次进来直接读缓存文件（`request()` 里 `cacheFile.existsSync()` 那条分支），
/// 零网络。`audioplayers` 没有等价能力，自己实现等于重写一个 HTTP 代理。
/// `audioplayers` 仍留给语音消息和 TTS —— 那两处不需要缓存，别动它们。
class MusicPlayerProvider extends ChangeNotifier {
  /// Android 系统公共「音乐」目录（旧版下载在它根目录；新版下载进它下面的 lx）。
  ///
  /// 「本地已有」扫描（[_rebuildLocalIndex]）和设置页「已下载音乐」统计都按整个
  /// Music 认（2026-12-17）；默认下载目录的 lx 子目录也由它拼出，别再各写一份。
  static const String androidMusicRoot = '/storage/emulated/0/Music';

  MusicPlayerProvider({required SettingsProvider settings})
      : _settings = settings {
    _settings.addListener(_onSettingsChanged);
    _settings.musicPlaylistsChangedHandler = _onRemotePlaylistsChanged;
    _player.playerStateStream.listen(_onPlayerState);
    _player.positionStream.listen(_onPosition);
    _player.durationStream.listen(_onDuration);
    // 下载进度由下载服务通知；在这里转发一次，界面就不用自己管监听的生命周期。
    MusicDownloadService.instance.addListener(_onDownloadChanged);
    // 本地索引重建完成要重绘「已下载」标签：之前只有设置页在听它，
    // 列表不知道索引什么时候扫完（2026-12-16 #93）。
    LocalTrackIndexService.instance.addListener(_onLocalIndexChanged);
    // 上传队列同理：在这里转发，界面只 watch 这个 provider。
    MusicUploadService.instance.addListener(_onUploadChanged);
    MusicUploadService.instance.onUploaded = _onTrackUploaded;
  }

  final SettingsProvider _settings;
  final MusicLibraryService _library = MusicLibraryService.instance;
  final MusicCacheService _cache = MusicCacheService.instance;
  /// Dart 播放器：Windows 的唯一播放器；Android 仅 `engine=dart` 回退时启用，native 下闲置。
  /// 保留它是有意的（见类注释），别顺手删或改成只在 Windows 才创建 —— 手动切回 Dart 要靠它。
  final AudioPlayer _player = AudioPlayer();

  /// 「音频输出断开」事件的订阅（耳机拔了 / 蓝牙断了）。
  ///
  /// 必须存下来在 [dispose] 里 cancel —— 不 cancel 的话订阅会活过 provider，
  /// 热重载后会叠出第二条，一次断连触发两次 pause（虽然 pause 幂等，
  /// 但订阅泄漏本身是隐患）。
  StreamSubscription<void>? _noisySub;

  /// 「音频输出设备变了」的订阅。
  ///
  /// 用户 2026-12-04 报：**手动关蓝牙会自动暂停，蓝牙没电不会**。
  /// 两者的差别不在我们代码里，在系统：`ACTION_AUDIO_BECOMING_NOISY`
  /// 是「音频路由即将切回外放」才发的；而没电的设备是猝死，
  /// 手机要等蓝牙链路超时才知道它没了。这条订阅是第二道判据。
  StreamSubscription<AudioDevicesChangedEvent>? _devicesSub;

  /// 两条判据在同一次断开里会前后脚到达，1 秒内只处理一次 ——
  /// 否则日志会打两遍「自动暂停」，排查时看着像发生了两次断开。
  DateTime? _lastOutputLostAt;

  List<MusicTrack> _tracks = [];
  int _currentIndex = -1;
  bool _playing = false;
  ProcessingState _processing = ProcessingState.idle;
  Duration _position = Duration.zero;
  Duration _duration = Duration.zero;
  double _volume = 1.0;
  MusicRepeatMode _repeatMode = MusicRepeatMode.all;
  bool _shuffle = false;

  /// 播放引擎的内存缓存（`'dart'` | `'native'`，2026-12-08）。**真相在原生 SP**，
  /// 这里只负责显示和同步判断，不走 channel 往返。init 时读一次；写入口在 ② UI 那一笔。
  /// 2026-12-19 用户拍板默认 native；这里放和原生 ENGINE_DEFAULT 一致的占位，
  /// initialize 读到原生 SP 后仍以它为准（用户手动切过 Dart 的保持 dart）。
  String _engineMode = 'native';
  /// true = Android 原生服务持有播放；false = Dart `just_audio` 回退（设置里可手动切回）。
  /// 两条路径**只允许一条写通知 / 小组件 / 歌词**，判断全看这里（Windows 恒为 false）。
  bool get _isNativeEngine => _engineMode == 'native';

  /// [_engineMode] 是否已从原生 SP 读出（2026-12-11，小组件「没有正在播放」）。
  /// 构造函数里同步订阅的 playerStateStream 会在 initialize() 读出引擎模式之前吐一帧 idle，
  /// 那时若按占位值走 [_syncWidget] 的全量分支，会把 has_track=false 写进小组件，
  /// 而 native 分支之后整个 return、Dart 再也不会写回（歌词也已归原生）。读出之前 [_syncWidget] 一律不写。
  bool _engineModeLoaded = false;

  /// engine=native 时把界面按钮转给原生。状态不在这里改，等快照回来再抄。
  Future<void> _forwardToEngine(String command, [Object? arg]) =>
      MusicNotificationService.instance.engineCommand(command, arg: arg);

  /// 正在切引擎（② UI，2026-12-08）。为 true 时设置页开关变灰，防连点。
  /// ⚠️ 快照里的 owner=NONE 只在它为 true（且是 dart → native 那一路）时才算「启动失败」——
  /// 用户主动停止推的 NONE 不许误判。
  bool _engineSwitching = false;

  /// 回滚进行中（停原生 → 切回 dart → 接着播）。单独一个标志：回滚一开始就把
  /// [_engineSwitching] 放掉（保证幂等、也让回滚途中的 NATIVE 帧不被当成「成功」），
  /// 但开关在回滚结束前仍要保持变灰。
  bool _engineRollingBack = false;

  /// dart → native 时记下的「从哪来」：成功判据要比 trackId，失败回滚要从 position 接着播。
  ({String trackId, Duration position, bool wasPlaying})? _engineSwitchFrom;

  /// dart → native 的 3 秒超时。
  Timer? _engineSwitchTimer;

  /// 切换结果：null = 成功；非 null = 要提示用户的话。设置页 await 它弹提示。
  Completer<String?>? _engineSwitchDone;

  /// 当前引擎（设置页显示用）。
  String get engineMode => _engineMode;

  /// 正在切引擎或回滚中（设置页据此把开关设为不可点）。
  bool get isEngineSwitching => _engineSwitching || _engineRollingBack;
  bool _initialized = false;
  bool _busy = false;
  bool _bulkDownloadBusy = false;

  /// 加载中用户又点了别的歌：先记下来，等当前这次结束自动切过去。
  int? _pendingIndex;

  /// 2026-12-15：切歌代号。每次 `_playIndex` 真正开始加载就 +1；
  /// 旧调用的 await 回来发现代号变了，就什么都不做（不 stop、不报错、不改 _busy）——
  /// 否则上一首超时/失败回来会把刚切过去的歌停掉或盖回去。
  int _loadGen = 0;

  /// `_busy` 是不是「正在加载曲目」占着的（区别于曲库导入/刷新等占用）。
  /// 只有加载曲目时允许新点击直接接管；其他占用仍走 `_pendingIndex` 排队。
  bool _loadingTrack = false;

  /// 原生交棒回来时 Dart 正在加载（冷启动的典型情况）：先记下，等这次加载结束再 seek + play。
  /// 直接调 `_playIndex` 会被当成 `_pendingIndex` 排队，从 0 重新加载一遍。
  ({int index, Duration position, bool autoplay})? _pendingHandoff;

  /// 下一次原生交棒回来时要不要**自动接着播**。
  ///
  /// ⚠️ 2026-12-26：用户报「本来是暂停，拨开关切到 Dart 后自己又播起来了」。
  /// 原因是切换流程只会「按原位置重新加载」，而 `_playIndex` / `_applyHandoffIndex`
  /// 结尾无条件 `play()` —— 暂停的意图在交接时丢了。
  /// null = 没有待定的切换意图，按默认 true（冷启动续播等老行为不变）。
  bool? _handoffAutoplay;
  /// 切回 Dart 时云端曲目由 Dart 自己按索引重载，这段时间里把原生交棒整个挡掉。
  ///
  /// ⚠️ 2026-12-27：用户报「暂停着把原生引擎开关拨到关闭，还是会自动播放」。
  /// 原因是 `switchEngine('dart')` 里 `_syncNotification(force: true)` 是异步的，
  /// 交棒回调（`onNativeHandoff`）要等 updateState 的响应回来才触发；而云歌分支
  /// 在调用后立刻把 `_handoffAutoplay` 置回 null，回调到达时读到 null → 按默认 true
  /// 把「暂停意图」丢了；且交棒带回的是本地文件路径，会认到下载目录导入的那条本地副本上，
  /// 于是 Dart 自己重载完之后又被交棒拉去自动播了一遍。云歌分支自己会重载，
  /// 这一次交棒直接忽略；3 秒兜底定时器里复位（防交棒没来时一直挡着）。
  bool _suppressNativeHandoff = false;
  bool _refreshingLibrary = false;
  bool _handlingCompletion = false;
  String? _error;

  /// 中性提示（一次性，「本地已有这首歌」这类）。**不要塞进 [_error]**：
  /// 那个字段在音乐页会渲染成红底错误条（`_ErrorBanner`），而这不是错误 ——
  /// 「已经达成目标却报成错」和「坏了却假装好的」是同一种失真，只是方向相反。
  String? _notice;

  /// 歌单 / 红心操作没做成时给用户的一句话（一次性，不混进 [_notice]）。
  /// 2026-12-16 起歌单与红心由服务器管理：**不允许离线改**，被拦住时必须
  /// 明确说「连不上服务器 / 需要联网」，不能像旧版那样先改本地再静默补推。
  String? _playlistNotice;

  /// 当前曲目的歌词。**按曲目 id 缓存**，切歌时才重读文件 —— 播放页每帧
  /// 都 `watch` 这个 provider，每帧读盘会把 UI 卡死。
  Lyrics _lyrics = Lyrics.empty;
  String? _lyricsTrackId;
  /// 2026-12-18（B 缓存合并）：原生引擎下换到新曲目时触发一次已缓存标签重扫（每首一次）。
  String? _cacheFlagsTrackId;
  bool _lyricsLoading = false;
  /// 2026-12-19：原生歌词控制器随快照给的当前行下标（-1 = 没词/未到首句）。
  int _nativeLyricIndex = -1;

  List<MusicTrack> get tracks => List.unmodifiable(_tracks);

  /// 本地曲目（不含服务器曲库的）。
  ///
  /// 音乐页 2026-12-01 改成「文件夹 / 云端」两个 Tab 后需要分开取：
  /// 「文件夹」Tab 只该显示本地歌（它们才有目录），「云端」Tab 平铺服务器曲目。
  List<MusicTrack> get localTracks => _tracks.where((t) => !t.isServer).toList();

  /// 服务器曲库的曲目。
  List<MusicTrack> get serverTracks => _tracks.where((t) => t.isServer).toList();

  /// 本地曲目按文件夹分组（「文件夹」Tab 用）。
  ///
  /// 不复用 [tracksByFolder]：那个会把服务器曲目归成一组「服务器曲库」，
  /// 而新 Tab 下服务器曲目归「云端」Tab 管，不该在文件夹列表里再出现一次。
  Map<String, List<MusicTrack>> get localTracksByFolder =>
      groupTracksByFolder(localTracks);

  int get currentIndex => _currentIndex;
  MusicTrack? get currentTrack =>
      _currentIndex >= 0 && _currentIndex < _tracks.length
          ? _tracks[_currentIndex]
          : null;
  bool get isPlaying => _playing;
  bool get isPaused => !_playing && _processing == ProcessingState.ready;
  bool get isBuffering => _processing == ProcessingState.buffering ||
      _processing == ProcessingState.loading;
  bool get isBusy => _busy;
  bool get isBulkDownloadBusy => _bulkDownloadBusy;
  bool get isRefreshingLibrary => _refreshingLibrary;
  Duration get position => _position;
  Duration get duration => _duration;
  double get volume => _volume;
  MusicRepeatMode get repeatMode => _repeatMode;
  bool get shuffle => _shuffle;
  String? get error => _error;

  /// 取走一次性中性提示（取完就清空，避免下次进页面又弹一遍）。
  String? takeNotice() {
    final n = _notice;
    _notice = null;
    return n;
  }

  /// 取走「上次歌单操作失败」的提示；没有失败过了就返回 null。
  String? takePlaylistNotice() {
    final n = _playlistNotice;
    _playlistNotice = null;
    return n;
  }

  /// 当前曲目的歌词（读不到就是 [Lyrics.empty]）。
  Lyrics get lyrics => _lyrics;

  /// 正在读歌词文件。
  bool get lyricsLoading => _lyricsLoading;

  /// native 模式下歌词高亮以原生服务算出的下标为准；Dart 回退返回 null，沿用本地算法。
  int? get nativeLyricIndex => _isNativeEngine ? _nativeLyricIndex : null;

  /// 当前账号能不能用服务器曲库（没登录 / 没会话 id 就只能播本地文件）。
  bool get hasServerAccess =>
      _settings.settings.loginAccount.trim().isNotEmpty &&
      _settings.settings.clientSessionId.trim().isNotEmpty;

  /// 「上次播到哪首」的持久化键。存 **track.id** 而不是下标 ——
  /// 下标会随「删掉一首歌 / 导入新文件夹」整体错位，那会让点播放键
  /// 放出一首完全不相干的歌。
  static const String _kLastTrackIdBase = 'music_last_track_id';

  /// 当前账号（2026-12-07）。续播 / 队列的键都带 `@账号` 后缀。
  String _account = '';
  int _accountGen = 0;
  String get _kLastTrackId => '$_kLastTrackIdBase@$_account';
  String get _kLastPositionMs => '$_kLastPositionMsBase@$_account';
  String get _kLastWasPlaying => '$_kLastWasPlayingBase@$_account';
  String get _kQueueIds => 'music_queue_ids@$_account';
  String get _kQueueLabel => 'music_queue_label@$_account';

  /// 旧的无后缀续播键迁给第一个登录的账号一次。
  Future<void> _migrateResumeKeys() async {
    if (_account.isEmpty) return;
    try {
      final sp = await SharedPreferences.getInstance();
      if (sp.containsKey(_kLastTrackIdBase) &&
          !sp.containsKey(_kLastTrackId)) {
        final id = sp.getString(_kLastTrackIdBase);
        if (id != null) await sp.setString(_kLastTrackId, id);
        final ms = sp.getInt(_kLastPositionMsBase);
        if (ms != null) await sp.setInt(_kLastPositionMs, ms);
        final wp = sp.getBool(_kLastWasPlayingBase);
        if (wp != null) await sp.setBool(_kLastWasPlaying, wp);
      }
      await sp.remove(_kLastTrackIdBase);
      await sp.remove(_kLastPositionMsBase);
      await sp.remove(_kLastWasPlayingBase);
    } catch (e) {
      debugPrint('[Music] 迁移续播键失败: $e');
    }
  }

  /// 上次播到第几秒（毫秒）。独立成键而不是塞进曲目本身 ——
  /// 曲目是「这首歌是什么」，进度是「这次听到哪」，两者生命周期不同。
  static const String _kLastPositionMsBase = 'music_last_position_ms';

  /// 上次是不是正在播。
  ///
  /// ⚠️ 用户 2026-12-02 的明确要求：「冷启动恢复上次曲目时**不能**有网络动作，
  /// 也不能把『从没播过』演成『上次放到第 1 首』」。所以这里只恢复**显示**，
  /// 恢复之后一律是停着的 —— 这一个键目前不参与"自动开播"的判断，
  /// 留着是为了以后想让「滑掉通知栏 = 停播」时不恢复声音时有依据。
  static const String _kLastWasPlayingBase = 'music_last_was_playing';

  /// 位置落盘的节流：position 每秒回一次，不能每次都写盘。
  ///
  /// 4 秒的理由：滑掉通知栏 / 被系统杀进程都是**随时**发生的，
  /// 间隔太长会丢最后一段；太短又会在蓝牙耳机的 position 高频回调下反复写文件。
  /// 4 秒是「最多丢 4 秒进度」和「写盘次数可接受」的折中。
  static const Duration _kPositionSaveEvery = Duration(seconds: 4);
  DateTime _lastPosSavedAt = DateTime.fromMillisecondsSinceEpoch(0);

  /// 记住当前曲目 + 进度，供「App 被系统杀掉 / 通知栏被滑掉」后恢复。
  ///
  /// 用户 2026-12-01 00:24 解释得很清楚：
  /// > 「因为放音乐需要 app 运行，没运行点小组件播放没反应，
  /// >   所以才需要点击播放能唤醒 app」
  ///
  /// 光把 App 拉起来不够 —— 起来之后得知道**放哪首、放到哪**。所以换歌时落一次盘。
  Future<void> _rememberTrack(MusicTrack? t) async {
    try {
      final sp = await SharedPreferences.getInstance();
      if (t == null) {
        await sp.remove(_kLastTrackId);
        await sp.remove(_kLastPositionMs);
        await sp.remove(_kLastWasPlaying);
        await sp.remove(_kQueueIds);
        await sp.remove(_kQueueLabel);
        return;
      }
      final changed = sp.getString(_kLastTrackId) != t.id;
      // ⚠️ 换歌时**必须**把进度一起清掉。不清的话新歌会从上一首的秒数开始，
      // 表现是「切歌后进度条莫名跑到中间」。
      if (changed) await sp.setInt(_kLastPositionMs, 0);
      if (changed) await sp.setString(_kLastTrackId, t.id);
    } catch (e) {
      // 落盘失败不该影响播放本身 —— 大不了下次从第一首开始。
      debugPrint('[Music] 记住上次曲目失败: $e');
    }
  }

  /// 记下「现在播到哪、在不在播」。由 [onPosition] 按 [_kPositionSaveEvery] 节流调用。
  ///
  /// 播放中才写时间戳，暂停瞬间要立刻写一次 —— 否则「暂停后滑掉通知栏」
  /// 会退回到 4 秒前的位置。
  Future<void> _saveProgress(Duration pos, {bool force = false}) async {
    if (_currentIndex < 0) return;
    final now = DateTime.now();
    if (!force && now.difference(_lastPosSavedAt) < _kPositionSaveEvery) return;
    _lastPosSavedAt = now;
    try {
      final sp = await SharedPreferences.getInstance();
      await sp.setInt(_kLastPositionMs, pos.inMilliseconds);
      await sp.setBool(_kLastWasPlaying, _playing);
    } catch (e) {
      debugPrint('[Music] 记录播放进度失败: $e');
    }
  }
  /// 冷启动时"想起来上次那首是哪个"，但**不播**。
  ///
  /// 只设 `_currentIndex` 和封面/歌词这些**本地就有**的东西，
  /// 碰网络的一律不碰（见 [init] 里那段注释）。
  Future<void> _restoreLastTrack() async {
    if (_tracks.isEmpty) return;
    String? lastId;
    int lastPosMs = 0;
    try {
      final sp = await SharedPreferences.getInstance();
      lastId = sp.getString(_kLastTrackId);
      lastPosMs = sp.getInt(_kLastPositionMs) ?? 0;
    } catch (e) {
      debugPrint('[Music] 读取上次曲目失败: $e');
      return;
    }
    // 没有记录就直接返回，**不要**退回第 0 首。
    if (lastId == null || lastId.isEmpty) return;

    final idx = _tracks.indexWhere((t) => t.id == lastId);
    // 上次那首歌已经从曲库里没了（删了文件夹/换了目录）：保持"暂无播放"，
    // 而不是随便指一首 —— 那会显示成一首他根本没在听的歌。
    if (idx < 0) return;

    _currentIndex = idx;
    await _restoreQueue(_tracks[idx]);
    // 时长用曲目自带的（本地导入时读过的），这样进度条能显示总长。
    // ⚠️ 2026-12-02：上一版把进度写死成 0，用户报「滑掉通知栏 / 停止后
    // 没有进度保存，上次只把时长修出来了」—— 所以现在把上次的秒数也恢复。
    _duration = _tracks[idx].duration ?? Duration.zero;
    _position = _clampResumePosition(lastPosMs, _duration);
    _lastPosSavedAt = DateTime.fromMillisecondsSinceEpoch(0);
    // 封面走磁盘/内嵌元数据，不涉及网络。
    unawaited(_loadArtwork(_tracks[idx]));
    // 歌词同理（本地 .lrc 已经读过了）。
    _lyricsTrackId = _tracks[idx].id;
    unawaited(_loadLyrics(_tracks[idx]));
    notifyListeners();
  }

  /// 把「要显示的位置」夹进界面能画的范围 —— **纯函数，好测**。
  ///
  /// ⚠️ 2026-12-04：这个 bug 我改错过两轮，所以把判据抽出来钉住。
  ///
  /// 用户先报「进度条往前闪（回到开头）」，改完报「变成往后闪」——
  /// 两次是同一个根因的两面：**位置是对的，但时长空着**。
  /// 界面那行原本写 `pos.clamp(0, dur > 0 ? dur : 1)`，`dur == 0` 时
  /// 上限变成 **1 毫秒**，位置被压到最左端；等真时长报回来，位置一下
  /// 窜回中间 —— 看起来就是「往后闪」。
  ///
  /// 规则：
  /// - 时长已知（> 0）→ 正常夹到 `[0, duration]`（拖过尾巴要贴住末尾）；
  /// - 时长未知 → **原样返回**，绝不夹成 0，也不夹成 1 毫秒。
  ///   后者会把「还没读到时长」演成「这首歌就 1 毫秒」。
  static Duration displayPosition(Duration position, Duration duration) {
    if (duration <= Duration.zero) return position;
    if (position < Duration.zero) return Duration.zero;
    if (position > duration) return duration;
    return position;
  }

  /// 把「上次存下的毫秒」夹进合理区间 —— **纯函数，好测**。
  ///
  /// 三个边界都是真会撞上的：
  /// - 存的时候还没读到时长（`duration == 0`）→ 位置只能给 0，
  ///   否则进度条会画到一个不存在的范围外；
  /// - 存的比当前曲目的时长还大（换过文件 / 文件被裁过）→ 夹到末尾；
  /// - 只剩最后 2 秒（上次是听完被杀）→ 回到 0，否则一按播放就"播完了"。
  @visibleForTesting
  static Duration clampResumePosition(int savedMs, Duration duration) =>
      _clampResumePosition(savedMs, duration);

  static Duration _clampResumePosition(int savedMs, Duration duration) {
    if (savedMs <= 0) return Duration.zero;
    if (duration <= Duration.zero) return Duration.zero;
    final ms = savedMs.clamp(0, duration.inMilliseconds);
    // 距结尾不到 2 秒就从头来。
    if (duration.inMilliseconds - ms < 2000) return Duration.zero;
    return Duration(milliseconds: ms);
  }

  /// 小组件播放键把 App 拉起来之后调用：接着上次那首放。
  ///
  /// 取歌顺序：**上次播的那首 → 曲库第一首 → 什么都不做**。
  /// 一条都没有时必须有声音以外的反馈，否则又会变成「点了没反应」——
  /// 这里设 [_error] 让界面能显示出来。
  Future<void> resumeForWidget() async {
    await init();
    if (_tracks.isEmpty) {
      _error = '曲库是空的，先导入歌曲再点播放';
      notifyListeners();
      debugPrint('[Music] 小组件要求播放，但曲库为空');
      return;
    }

    String? lastId;
    try {
      final sp = await SharedPreferences.getInstance();
      lastId = sp.getString(_kLastTrackId);
    } catch (_) {
      // 读不到就当没有
    }

    final index = pickResumeIndex(_tracks, lastId);

    // 已经在放同一首就别重头再来 —— 否则「点一下小组件播放键」
    // 会把人正在听的那首从 3:20 打回 0:00，这是最容易被忽略的手感问题。
    if (_currentIndex == index && _playing) return;

    debugPrint('[Music] 小组件续播：index=$index (lastId=${lastId ?? "无"})');
    await _playIndex(index);
  }

  /// 从曲库里挑「该接着放哪一首」——**纯函数，不碰播放器也不碰磁盘**。
  ///
  /// ## 为什么单独抽出来
  ///
  /// 这段规则本身有真实的分支，而它原来埋在 [resumeForWidget] 里，
  /// 和 `init()` / SharedPreferences / `_playIndex` 缠在一起 ——
  /// 想测「上次那首被删了会怎样」就得 mock 一整个 provider，代价大到没人会写。
  /// 抽成纯函数之后，`test/music_resume_index_test.dart` 能直接把每条分支钉住。
  ///
  /// ## 规则
  ///
  /// | 情况 | 选谁 | 为什么 |
  /// |---|---|---|
  /// | 上次那首还在 | 它 | 用户预期「接着上次听」 |
  /// | 上次那首**已被删**（id 找不到） | 第 0 首 | ⚠️ 这是最容易写错的一格：<br>不能因为找不到就播最后一首或原地不动 |
  /// | 从没记过（`lastId` 为 null / 空） | 第 0 首 | 首次使用 |
  /// | 曲库为空 | -1 | 调用方必须先判空，返回值不给下标 |
  ///
  /// ⚠️ **按 id 匹配而不是按下标**：曲库会变（导入文件夹、删歌），
  /// 下标会整体错位 —— 用下标会「接着上次」放出一首完全不相干的歌。
  @visibleForTesting
  static int pickResumeIndex(List<MusicTrack> tracks, String? lastId) {
    if (tracks.isEmpty) return -1;
    if (lastId == null || lastId.isEmpty) return 0;
    final found = tracks.indexWhere((t) => t.id == lastId);
    return found >= 0 ? found : 0;
  }

  Future<void> init() async {
    if (_initialized) return;
    _initialized = true;
    try {
      await _library.init();
      // 先定账号再读：云端曲目 / 歌单 / 续播都按账号分键。
      _account = _settings.settings.loginAccount.trim();
      await _library.setAccount(_account);
      await _migrateResumeKeys();
      await _restoreModes();
      _tracks = _library.loadTracks();
      await _library.clearMissingFiles();
      _tracks = _library.loadTracks();
      // 歌单和曲库在同一个 Hive box 里，一起读。
      // ⚠️ 漏了这句的话歌单区永远是空的 —— 而「没报错」会让人以为是没有歌单。
      _playlists = _library.loadPlaylists();
      // 旧歌单存的是每端随机的 uuid，迁移成跨端 key（见 [MusicTrack.stableKey]）。
      // 幂等：已经是 `s:` / `h:` / `l:` 前缀的条目原样保留。
      await _migratePlaylistKeys();
      // 「我喜欢的音乐」是常驻入口（2026-12-02），启动时补齐。
      // 放 try 里面：建它要写 Hive，写失败就和曲库读取失败一起报出来，
      // 不要让它变成一个吞掉异常的旁支。
      await ensureFavoritesPlaylist();
    } catch (e) {
      _error = '音乐库读取失败：$e';
      debugPrint('[Music] init failed: $e');
    }

    // 歌单跨端对齐：放到启动流程里但**不阻塞**（网络慢时界面先进）。
    unawaited(_syncPlaylistsFromServer());

    // 老曲库补歌手（2026-12-07）：以前导入时没读标签，artist 全空。
    // 每首只补一次（补上后不再为空）；读不到的保持空串，显示层兜底「未知歌手」。
    unawaited(() async {
      try {
        final n = await _library.backfillMissingArtists();
        if (n > 0) {
          _tracks = _library.loadTracks();
          notifyListeners();
        }
      } catch (e) {
        debugPrint('[Music] 补歌手失败: $e');
      }
    }());

    // 音频焦点：不加这一步，来电/别的 App 响的时候我们不会让路，
    // 表现成"打电话时音乐还在放、挂断后两边都哑"。
    try {
      final session = await AudioSession.instance;
      await session.configure(const AudioSessionConfiguration.music());

      // 耳机/蓝牙断开就暂停 —— 用户 2026-11-30 报「蓝牙断开不会自动暂停」。
      //
      // ⚠️ 只 `configure()` **不够**。configure 只是声明"这个会话是放音乐的"，
      // 系统不会因此替我们暂停。Android 发的是 `ACTION_AUDIO_BECOMING_NOISY`
      // 广播（拔耳机、蓝牙断连、切到外放都算），必须**自己订阅**
      // `becomingNoisyEventStream` 并主动 pause。
      //
      // 不加的后果很具体：蓝牙耳机一断开，声音立刻从手机外放喷出来 ——
      // 在办公室/地铁上这是很难堪的事，而且用户以为"断了就会停"。
      _noisySub = session.becomingNoisyEventStream.listen(
        (_) => _onAudioOutputLost('系统广播 becomingNoisy'),
        onError: (Object e) => debugPrint('[Music] becomingNoisy 订阅出错: $e'),
      );

      // 第二道判据：**蓝牙没电 / 走出范围**这类断开。
      //
      // 为什么 becomingNoisy 盖不住它：那条广播的语义是「声音要喷到外放了」，
      // 由路由切换触发。而没电的设备是**猝死** —— 手机这端还认为 A2DP 挂着，
      // 音频继续往一个已经没人收的链路送（所以手机自己不出一声），要等蓝牙
      // 链路超时（实测十几秒到几十秒，看耳机型号）才判定断开。
      // 用户看到的就是「进度还在走，但没有自动暂停」。
      //
      // `devicesChangedEventStream` 下面走的是 Android 的
      // `AudioManager.registerAudioDeviceCallback`（见 audio_session 的
      // AndroidAudioManager.kt），系统一旦把设备从列表里摘掉就回调，
      // 拔耳机 / 蓝牙断电 / USB 拔出全覆盖 —— 比 becomingNoisy 更接近
      // 「你现在没得听了」这个事实本身。
      //
      // ⚠️ 延迟消不掉：设备没电不会发任何信号，任何软件都得等同一个超时。
      // 这条只能保证「一旦系统认了，我们一定停」，不能保证「立刻停」。
      _devicesSub = session.devicesChangedEventStream.listen(
        (event) {
          // 只看输出设备。「移除」这一侧非空就说明真掉了东西 ——
          // 内置扬声器/听筒永远不会被移除，所以不必再判断类型。
          final removedOutput =
              event.devicesRemoved.where((d) => d.isOutput).toList();
          if (removedOutput.isEmpty) return;
          // 换到另一个外部输出（蓝牙 → 有线、拔耳机 → 插 USB）不算「没得听」：
          // 声音照样有人接，这时候暂停反而是打断。
          if (event.devicesAdded.any(_isExternalOutput)) return;
          _onAudioOutputLost(
            '设备移除 ${removedOutput.map((d) => '${d.name}/${d.type.name}').join(', ')}',
          );
        },
        onError: (Object e) => debugPrint('[Music] 设备变化订阅出错: $e'),
      );
    } catch (e) {
      debugPrint('[Music] 音频会话配置失败: $e');
    }

    await MusicNotificationService.instance.init();
    // 引擎模式只在这里读一次进缓存（2026-12-08）。
    _engineMode = await MusicNotificationService.instance.getEngineMode();
    // 读到了才放行 _syncWidget（见 [_engineModeLoaded]）；本函数末尾那次 _syncWidget() 依赖这里已置位。
    _engineModeLoaded = true;
    MusicNotificationService.instance.onCommand = _handleNotificationCommand;
    // Windows：全局媒体键（笔记本 Fn 默认的多媒体组合键）复用同一套命令处理；
    // 通道只在 Windows 原生 runner 注册（旧 exe / 测试环境会静默降级）。
    if (!kIsWeb && Platform.isWindows) {
      WindowsMusicHotkeyService.instance.onCommand = _handleNotificationCommand;
      unawaited(WindowsMusicHotkeyService.instance.init());
    }
    // 原生交棒回 Dart（C1 阶段 1）：从原生停下的那一秒接着放。
    MusicNotificationService.instance.onNativeHandoff =
        (path, pos) => unawaited(handleNativeHandoff(path, pos));
    // ① 反向通道（2026-12-08）：抄值只在 [_onEngineSnapshot] 的三条件下做，绝不回写原生。
    // （2026-12-08 修正：原先这一笔「只打日志」。现在有了引擎模式缓存，可以判断该不该抄。）
    // 强停后打开 App 的那一两帧正是 owner=NATIVE，交棒前还会推最后一帧 owner=NATIVE + isPlaying=false ——
    // engine=dart 时抄了就和 just_audio 打架，所以第一条件就是 engine=native。
    MusicNotificationService.instance.onStateSnapshot = _onEngineSnapshot;
    // 2026-12-18（B 切片）：原生云歌换票失败等明确错误 → 直接显示在界面上。
    MusicNotificationService.instance.onEngineError = _onNativeEngineError;
    await MusicWidgetService.instance.init();
    await DesktopLyricsService.instance.init();
    // 下载票据过期（TTL 6 小时）时的刷票回调：只在这里设一次，不在每次下载时重设。
    MusicDownloadService.instance.onRefreshTicket = _refreshDownloadTicket;
    // 云端封面缓存要带身份头取图（2026-12-14）。用闭包每次现读：切账号后自动换身份，
    // 不在这里抄一份快照（抄了就会拿旧账号去请求，404/403 还会被误当成「没封面」）。
    MusicCoverCache.instance.credentials = () {
      final u = _settings.settings.loginAccount.trim();
      final s = _settings.settings.clientSessionId.trim();
      if (u.isEmpty || s.isEmpty) return null;
      return (userId: u, clientSessionId: s);
    };
    // 把上次没下完的（.part.json）以「已暂停」列出来，不自动续下（所有者定的）。
    // 不阻塞启动：扫目录在慢盘上可能要一会儿。
    unawaited(() async {
      try {
        final scanDirs = await resolvePartialScanDirs();
        debugPrint('[Music] 未完成下载扫描目录: $scanDirs');
        await MusicDownloadService.instance
            .scanExistingDirs(scanDirs);
      } catch (e) {
        debugPrint('[Music] 扫描未完成下载失败: $e');
      }
    }());
    // 「本地已有」索引：不阻塞启动（扫盘在慢盘上可能要几秒）。
    unawaited(_rebuildLocalIndex());
    // 2026-12-20：手机默认添加 Music 与 Music/lx 两个文件夹、电脑默认添加系统
    // 「音乐」下的 LxAI（只做一次，不阻塞启动）。
    unawaited(_ensureDefaultFolders());
    // 恢复「上次在放的那首」，但**不自动播** —— 冷启动后应该是
    // 「停在它上面、按播放键才出声」，而不是清空成「暂无正在播放的音乐」。
    //
    // ## 用户 2026-12-02 澄清的
    //
    // 他原话：「强制停止再启动是要做成会保留上一首状态，现在 app 是会清空，
    // 显示当前暂时无播放歌曲」—— 我之前把这句当成 bug 在查根因，其实**没做**。
    //
    // ## 刻意不碰的三件事
    //
    // 1. **不 setAudioSource**：一调就要连服务器/读盘，弱网下还会踩
    //    `_busy` 那条死锁（见 `_playIndex` 里那段警告）。冷启动不该有网络动作。
    // 2. **不 `_rememberTrack`**：这里只是"想起来"，不是"换歌"，别改写落盘值。
    // 3. **不退回第一首**：从没播过就保持「暂无播放」——
    //    `pickResumeIndex` 在 lastId 空时返回 0 是给小组件续播用的兜底，
    //    用在这里会把"一次都没放过"误演成"上次放到第 1 首"。
    await _restoreLastTrack();
    await _applySettings();
    await _enforceCacheCap();
    await refreshCacheFlags();

    notifyListeners();
    _syncNotification(force: true);
    // ⚠️ 2026-12-04：**必须补这一句**。上面 `_restoreLastTrack()` 只是把
    // 「上次那首」摆回内存，而小组件早在 `AudioPlayer` 吐出 idle 状态那一刻
    // 就被 `_onPlayerState` 写成「没有正在播放」了（那时 currentTrack 还是
    // null）。不在这里补，用户看到的就是：
    //   强制停止 → 点小组件播放键 → App 起来（进音乐页）→ 回桌面 →
    //   小组件显示「没有正在播放」。
    // 通知栏没这个症状，是因为上面那句 `_syncNotification` 一直兜着。
    _syncWidget();
  }

  // ---------------------------------------------------------------- 曲库操作

  /// 从设备上选文件加入曲库（只记路径，不复制音频）。
  /// 逐首挑选本地音乐。
  ///
  /// 2026-12-01：加了「先申请读音频权限」这一步。没权限时 [importFiles] 会
  /// 立刻返回空，而 UI 需要知道那是**权限问题**而不是"没有文件"——
  /// 所以这里把 `lastPermissionDenied` 透出去（见 [permissionDenied]）。
  Future<void> importFiles() async {
    if (_busy) return;
    _clearError();
    _busy = true;
    _permissionDenied = false;
    notifyListeners();
    try {
      final added = await _library.pickAudioFiles();
      if (added.isNotEmpty) {
        _tracks = _library.loadTracks();
      }
      // 2026-12-01 补：原来这里**不记数量**，而 `importFolder` 记了。
      // 于是逐首导入结束时界面拿不到"加进来几首"，也就没法告诉用户结果 ——
      // 用户点完菜单里的「导入本地音乐」如果一首都没进来（格式不支持 / 选的是
      // 云盘里读不到的文件 / 全是已导入过的），屏幕上**什么都不会发生**。
      // 这正是他 2026-11-30 报「选择本地歌曲有问题」时那种"点了没反应"的观感。
      _lastImportCount = added.length;
      _permissionDenied = _library.lastPermissionDenied == true;
    } catch (e) {
      _error = '选择音乐失败：$e';
      debugPrint('[Music] import failed: $e');
      _lastImportCount = 0;
    } finally {
      _busy = false;
      notifyListeners();
    }
  }

  /// 选一个文件夹整目录导入（用户 2026-11-30 要的「像 LG 那样按文件夹」）。
  Future<void> importFolder() async {
    if (_busy) return;
    _clearError();
    _busy = true;
    _permissionDenied = false;
    notifyListeners();
    try {
      final added = await _library.pickAudioFolder();
      // 记下这个目录（去重在 saveFolders 里），并重建「本地已有」索引。
      // 不看 added 是否为空：全是已导入的歌时，目录本身仍值得记。
      final picked = _library.lastPickedFolder;
      if (picked != null) {
        await _library.addFolder(picked);
        unawaited(_rebuildLocalIndex());
      }
      if (added.isNotEmpty) {
        _tracks = _library.loadTracks();
        _lastImportCount = added.length;
      } else {
        _lastImportCount = 0;
      }
      _permissionDenied = _library.lastPermissionDenied == true;
    } catch (e) {
      _error = '导入文件夹失败：$e';
      debugPrint('[Music] importFolder failed: $e');
    } finally {
      _busy = false;
      notifyListeners();
    }
  }

  /// 上一次整目录导入实际新增了几首（0 = 没有新歌 / 全是重复）。
  ///
  /// 单独暴露而不是靠 toast：用户点了「导入文件夹」之后如果一首都没加，
  /// 界面必须说清楚是「没找到音频」还是「都已经在库里了」，
  /// 否则他会以为功能坏了。
  int get lastImportCount => _lastImportCount;
  int _lastImportCount = 0;

  /// 上一次导入是不是**因为没权限**而失败。
  ///
  /// UI 必须把「没权限」和「没有文件」分开说 —— 两者都表现为"一首都没进来"，
  /// 但一个是去设置里开权限、一个是换文件夹，处置完全不同。
  /// 这也是本项目反复强调的：不要让不同原因共用同一句含糊提示。
  bool get permissionDenied => _permissionDenied;
  bool _permissionDenied = false;

  /// 把本地文件传到服务器曲库。
  /// 传上去之后那首歌就从"本地文件"变成"服务器曲目"（另一条记录），
  /// 本地那条**不删** —— 用户可能就想两台设备各留一份。
  ///
  /// 2026-12-13 起改成「入队」：选完文件立刻返回，各首由 [MusicUploadService]
  /// 并发上传、各自报进度。**不再占 `_busy`** —— 原来 `_busy` 把整个音乐页锁死，
  /// 用户既看不到进度也没法切歌；现在只把「上传音乐」入口置灰（见 [isUploading]）。
  Future<void> uploadToServer() async {
    if (_uploadPicking) return;
    final userId = _settings.settings.loginAccount.trim();
    final sid = _settings.settings.clientSessionId.trim();
    if (userId.isEmpty || sid.isEmpty) {
      _error = '需要先登录才能上传到服务器曲库';
      notifyListeners();
      return;
    }
    _clearError();
    _lastActionMessage = null;
    _lastUploadEnqueued = 0;
    _uploadPicking = true;
    notifyListeners();
    try {
      final files = await MusicApiService.instance.pickAudioFiles();
      if (files.isEmpty) return;
      final svc = MusicUploadService.instance;
      // 上一批已经全部结束才清：让顶部那行总进度 / 汇总只算这一批。
      if (svc.activeCount == 0) svc.clearFinished();
      // path 为空时退回文件名：那条会在队列里直接标「读不到」，而不是被静默丢掉。
      final paths = files.map((f) => f.path ?? f.name).toList();
      _lastUploadEnqueued = svc.enqueue(
        paths,
        userId: userId,
        clientSessionId: sid,
      );
    } catch (e) {
      _error = '选择上传文件失败：$e';
      debugPrint('[Music] upload pick failed: $e');
    } finally {
      _uploadPicking = false;
      notifyListeners();
    }
  }

  /// 正在弹文件选择框（防重复点）。
  bool _uploadPicking = false;

  /// 上一次 [uploadToServer] 入队了几首（0 = 取消 / 没选）。
  int get lastUploadEnqueued => _lastUploadEnqueued;
  int _lastUploadEnqueued = 0;

  /// 上传任务列表（云端 Tab 渲染「上传中」的条目用）。
  List<UploadTask> get uploadTasks => MusicUploadService.instance.tasks;

  /// 按字节算的总进度（0~1）。
  double get uploadTotalProgress => MusicUploadService.instance.totalProgress;

  /// 队列里还有没结束的。
  bool get isUploadQueueActive => MusicUploadService.instance.activeCount > 0;

  /// 「上传音乐」入口是否该置灰：选文件中 或 队列没跑完。
  bool get isUploading => _uploadPicking || isUploadQueueActive;

  void retryUpload(String id) => MusicUploadService.instance.retry(id);
  void cancelUpload(String id) => MusicUploadService.instance.cancel(id);

  /// 云端 Tab 顶部那一行。没有任务时为 null。
  /// 进行中：`上传中 3/110 · 12%`（百分比按字节）；结束后：`已上传 110 首（含 110 份歌词）`
  /// 或 `已上传 108 首，2 首失败`。
  String? get uploadHeadline {
    final tasks = uploadTasks;
    if (tasks.isEmpty) return null;
    final done = tasks.where((t) => t.state == UploadState.done).length;
    final failed = tasks.where((t) => t.state == UploadState.failed).length;
    if (isUploadQueueActive) {
      final pct = (uploadTotalProgress * 100).floor();
      return '上传中 $done/${tasks.length} · $pct%';
    }
    if (failed > 0) return '已上传 $done 首，$failed 首失败';
    final lyrics = tasks.where((t) => t.lyricsUploaded).length;
    return lyrics > 0 ? '已上传 $done 首（含 $lyrics 份歌词）' : '已上传 $done 首';
  }

  bool _uploadWasActive = false;
  Timer? _uploadRefreshTimer;

  void _onUploadChanged() {
    final active = isUploadQueueActive;
    if (_uploadWasActive && !active) {
      _reportUploadFinished();
      // 收尾再刷一次，把最后几首的真实曲目拿回来。
      _scheduleServerRefresh(immediate: true);
    }
    _uploadWasActive = active;
    notifyListeners();
  }

  /// 单首传成功：不立刻逐首刷列表（110 首会打 110 次 list），而是最多 2 秒刷一次。
  /// 刷新回来之前那一条仍以「已上传」显示，列表里出现真实曲目后才藏 ——
  /// 所以不会「闪一下消失又出现」。
  void _onTrackUploaded(MusicTrack track) => _scheduleServerRefresh();

  void _scheduleServerRefresh({bool immediate = false}) {
    if (!immediate && _uploadRefreshTimer?.isActive == true) return;
    _uploadRefreshTimer?.cancel();
    _uploadRefreshTimer = Timer(
      immediate ? Duration.zero : const Duration(seconds: 2),
      () {
        if (_refreshingLibrary) {
          // 正在刷就晚一点再来，免得这次被跳过、最后几首一直停在「已上传」。
          _scheduleServerRefresh(immediate: false);
          return;
        }
        unawaited(refreshServerLibrary(silent: true));
      },
    );
  }

  /// 队列整体跑完时汇总一次（文案口径沿用上一批）。
  void _reportUploadFinished() {
    final tasks = uploadTasks;
    final doneTasks = tasks.where((t) => t.state == UploadState.done).toList();
    final failedTasks =
        tasks.where((t) => t.state == UploadState.failed).toList();
    final lyricsUploaded = doneTasks.where((t) => t.lyricsUploaded).length;
    final lyricsFailed = doneTasks
        .where((t) => t.lyricsError != null)
        .map((t) => '${t.fileName}：${t.lyricsError}')
        .toList();
    // 汇总提示：「歌词没传」必须明说，不能只报「上传完成」—— 否则用户以为
    // 歌词跟着上去了。没有同名 .lrc 的不在 lyricsFailed 里，不会被算进 K。
    final parts = <String>[];
    final n = doneTasks.length;
    if (n > 0) {
      if (lyricsFailed.isEmpty) {
        parts.add(lyricsUploaded > 0
            ? '已上传 $n 首（含 $lyricsUploaded 份歌词）'
            : '已上传 $n 首');
      } else {
        parts.add('已上传 $n 首，其中 ${lyricsFailed.length} 首的歌词没传：'
            '${_summarizeReasons(lyricsFailed)}');
      }
    }
    if (failedTasks.isNotEmpty) {
      parts.add('${failedTasks.length} 个文件上传失败：'
          '${failedTasks.map((t) => t.fileName).join('、')}');
    }
    final msg = parts.join('；');
    // 只有「音频真的没传上去」（result.failed 非空）才走 _error，让错误横幅也挂着，不是一闪而过的提示。
    // 只有歌词没传（failed 为空、lyricsFailed 非空）走下面的 _lastActionMessage：歌词没传不影响听歌，
    // 且用户可以用「批量导入歌词」补上，所以它是部分完成而不是失败。msg 里已写明「其中 K 首的歌词没传：原因」，
    // 信息不丢；把正常的部分状态渲染成红色错误横幅，和把坏了报成好的是同一类失真。
    // （2026-12-13 任务化后 result.failed 对应 failedTasks，口径不变。）
    if (failedTasks.isNotEmpty) {
      _error = msg;
    } else if (msg.isNotEmpty) {
      _lastActionMessage = msg;
    }
  }

  /// 上一次上传 / 批量导入歌词**完成**时的汇总文案（如「已上传 3 首（含 3 份歌词）」）。
  /// 正常完成和「部分完成」（音频全部传上去、只有部分歌词没传）都放这里，
  /// 因为音频已经落地，不该按失败报给用户。
  /// 只有音频真的有文件没传上去时文案才放 [error]（[error] 非空），此时这里为 null。
  /// 用户取消也为 null。
  String? get lastActionMessage => _lastActionMessage;
  String? _lastActionMessage;

  /// 原因清单太长时只列前 3 条，其余报总数 —— 110 首全失败时一条提示塞不下。
  static String _summarizeReasons(List<String> reasons) {
    if (reasons.length <= 3) return reasons.join('；');
    return '${reasons.take(3).join('；')} 等共 ${reasons.length} 条';
  }

  /// 选一个目录，扫里面所有 .lrc，按「同文件名 stem」匹配服务器曲目，逐首 PUT。
  /// 返回 (matched, uploaded, failed, skippedNoTrack)。
  ///
  /// 匹配**只做精确相等**（stem == 服务器曲目 title）：title 就是上传时的原文件名，
  /// 同名配对时正好相等。匹配不到计入 skippedNoTrack，不模糊猜 —— 猜错会把
  /// 别的歌的词挂上去，比没有歌词更糟，而且用户很难发现。
  Future<({int matched, int uploaded, int failed, int skippedNoTrack})>
      importLyricsFromFolder() async {
    var matched = 0;
    var uploaded = 0;
    var failed = 0;
    var skipped = 0;
    result() => (
          matched: matched,
          uploaded: uploaded,
          failed: failed,
          skippedNoTrack: skipped,
        );
    if (_busy) return result();
    final userId = _settings.settings.loginAccount.trim();
    final sid = _settings.settings.clientSessionId.trim();
    if (userId.isEmpty || sid.isEmpty) {
      _error = '需要先登录才能导入歌词到服务器';
      notifyListeners();
      return result();
    }
    _clearError();
    _lastActionMessage = null;
    _busy = true;
    notifyListeners();
    try {
      final dir = await MusicApiService.instance.pickLyricsFolder();
      if (dir == null) return result();
      final lrcFiles =
          await MusicApiService.instance.listLrcFilesRecursive(dir);
      if (lrcFiles.isEmpty) {
        _error = '这个目录里没有找到 .lrc 歌词文件';
        return result();
      }
      // 现拉一次列表而不是用本地存的曲库：别的设备刚传的歌也要能匹配上。
      // 拉失败直接落进 catch 报错，不拿旧列表凑合 —— 否则能匹配的会被错算成「没找到曲目」。
      final remote = await MusicApiService.instance.list(
        userId: userId,
        clientSessionId: sid,
      );
      final byTitle = <String, List<MusicTrack>>{};
      for (final t in remote) {
        byTitle.putIfAbsent(t.title, () => <MusicTrack>[]).add(t);
      }
      final reasons = <String>[];
      final seenStems = <String>{};
      var sentAny = false;
      for (final lrc in lrcFiles) {
        final stem = MusicApiService.fileStem(lrc);
        final hits = byTitle[stem];
        if (hits == null || hits.isEmpty) {
          skipped++;
          continue;
        }
        matched++;
        // 递归扫描时子目录里可能有同名 .lrc：后一个会覆盖前一个，宁可明确报出来。
        if (!seenStems.add(stem)) {
          failed++;
          reasons.add('$stem：目录里有多个同名 .lrc，只用了第一个');
          continue;
        }
        // 服务器上同名曲目不止一首（同名不同文件）：不替用户挑，明确报失败。
        if (hits.length > 1) {
          failed++;
          reasons.add('$stem：服务器上有 ${hits.length} 首同名曲目，无法确定挂哪首');
          continue;
        }
        // 串行 + 两次请求间隔约 100ms：110 首一起并发会把中继打满。
        if (sentAny) {
          await Future<void>.delayed(const Duration(milliseconds: 100));
        }
        sentAny = true;
        final reason = await MusicApiService.instance.uploadLyricsFile(
          userId: userId,
          clientSessionId: sid,
          track: hits.first,
          lrcPath: lrc,
        );
        if (reason == null) {
          uploaded++;
        } else {
          failed++;
          reasons.add('$stem：$reason');
        }
      }
      // 刷新列表让 hasLyrics 跟上，否则刚导入的歌播放时仍按「无歌词」不去拉。
      if (uploaded > 0) await refreshServerLibrary(silent: true);
      final summary = '匹配到 $matched 首，成功 $uploaded 首，失败 $failed 首，'
          '另有 $skipped 个歌词没找到对应曲目';
      if (failed > 0) {
        _error = '$summary。失败原因：${_summarizeReasons(reasons)}';
      } else {
        _lastActionMessage = summary;
      }
    } catch (e) {
      _error = '批量导入歌词失败：$e';
      debugPrint('[Music] importLyricsFromFolder failed: $e');
    } finally {
      _busy = false;
      notifyListeners();
    }
    return result();
  }

  /// 从服务器拉曲库列表（同时把新票据带回来）。
  ///
  /// 每次拉列表服务端都会重新签播放票据，所以"票据快过期"的解法就是调这里，
  /// 而不是自己造一个刷新票据的接口 —— 少一条链路就少一处能不一致的地方。
  Future<bool> refreshServerLibrary({bool silent = false}) async {
    final userId = _settings.settings.loginAccount.trim();
    final sid = _settings.settings.clientSessionId.trim();
    if (userId.isEmpty || sid.isEmpty) return false;
    if (_refreshingLibrary) return false;
    _refreshingLibrary = true;
    if (!silent) notifyListeners();
    try {
      final remote = await MusicApiService.instance.list(
        userId: userId,
        clientSessionId: sid,
      );
      final currentServerId = currentTrack?.serverId ?? '';
      await _library.saveServerTracks(remote);
      _tracks = _library.loadTracks();
      // 曲库刷新成功后重建索引（正在跑时服务内部直接返回）。
      unawaited(_rebuildLocalIndex());
      if (currentServerId.isNotEmpty) {
        final idx = _tracks.indexWhere((t) => t.serverId == currentServerId);
        // 当前这首在服务器上没了（别的设备删掉了）：保留索引指向新列表的同名位置
        // 会让"正在播的歌"错位，所以直接退回未选中。
        _currentIndex = idx >= 0 ? idx : -1;
      }
      return true;
    } catch (e) {
      if (!silent) _error = '拉取服务器曲库失败：$e';
      debugPrint('[Music] refreshServerLibrary failed: $e');
      return false;
    } finally {
      _refreshingLibrary = false;
      unawaited(refreshCacheFlags());
      notifyListeners();
    }
  }

  /// 清掉路径已经失效的本地文件（不动磁盘上的音频，那是用户自己的文件）。
  Future<void> clearMissingFiles() async {
    _clearError();
    try {
      final currentId = currentTrack?.id;
      await _library.clearMissingFiles();
      _tracks = _library.loadTracks();
      final newIndex = currentId == null
          ? -1
          : _tracks.indexWhere((track) => track.id == currentId);
      if (newIndex < 0) {
        await _stopInternal();
        _currentIndex = -1;
      } else {
        _currentIndex = newIndex;
      }
      notifyListeners();
    } catch (e) {
      _error = '清理音乐文件失败：$e';
      debugPrint('[Music] cleanup failed: $e');
      notifyListeners();
    }
  }

  /// 从曲库里移除一条。
  ///
  /// 服务器曲目会**同时删掉服务器上的文件**（这是用户点"移除"的预期：
  /// 只想从这台设备的列表里拿掉时，不该顺手删服务器上那份 —— 但目前没有
  /// "只从本机移除"这个操作，先按"移除 = 删掉"实现，要分再做）。
  Future<void> removeTrack(MusicTrack track) async {
    final removedIndex = _tracks.indexWhere((item) => item.id == track.id);
    if (removedIndex < 0) return;
    if (track.id == currentTrack?.id) {
      await _stopInternal();
      _currentIndex = -1;
    } else if (_currentIndex > removedIndex) {
      _currentIndex--;
    }

    if (track.isServer) {
      final userId = _settings.settings.loginAccount.trim();
      final sid = _settings.settings.clientSessionId.trim();
      if (userId.isNotEmpty && sid.isNotEmpty && track.serverId.isNotEmpty) {
        final ok = await MusicApiService.instance.delete(
          userId: userId,
          clientSessionId: sid,
          serverId: track.serverId,
        );
        if (!ok) {
          _error = '删除服务器曲目失败：${track.title}';
        }
      }
    }
    await _library.removeTrack(track);
    _tracks = _library.loadTracks();
    // 2026-12-14：删歌不清歌单引用 = 死链（现象 C / A 的来源）。服务端 DELETE 也会清一遍，
    // 这里本机也清：否则本机带 dirty 标记时会把死链原样推回去。
    await _purgeTrackFromPlaylists(track);
    notifyListeners();
    _syncNotification();
  }

  // ---------------------------------------------------------------- 播放控制

  /// 显式播放队列 —— **决定 `next` / `previous` 按什么顺序走**。
  ///
  /// ## 为什么要有这个东西（2026-12-01）
  ///
  /// 原来 `next()` 恒按**整个曲库** `_tracks` 的顺序走。于是：
  /// - 在「周杰伦」文件夹里点第 3 首，下一首会跳到整个曲库的下一首（可能是
  ///   陈奕迅的）—— 用户要的是「这个文件夹里的下一首」；
  /// - 用户新提的「点歌单就播歌单」「左右滑动切歌」也都需要"当前播放序列"。
  ///
  /// ## 空 = 没队列 = 旧行为（这点很重要）
  ///
  /// `_queue` 为空时 [_effectiveOrder] 就是 `_tracks`，`next()` 算出来的下标
  /// 和改造前**逐个相等**。所以：
  /// - 没显式设队列的调用方，行为一个字节都没变；
  /// - 切歌 bug 刚修完还没捂热，这个改造不会碰它。
  List<MusicTrack> _queue = const [];

  /// 队列来自哪（「文件夹：周杰伦」/「歌单：喜欢」）。只用于 UI 显示和排查。
  String _queueLabel = '';

  /// 当前播放队列（空列表 = 按整个曲库走）。
  List<MusicTrack> get playQueue => _queue;

  /// 队列来源描述，空串表示没有显式队列。
  String get queueLabel => _queueLabel;

  /// 当前**实际生效**的播放顺序。
  List<MusicTrack> get _effectiveOrder => _queue.isEmpty ? _tracks : _queue;

  /// 上一次发给原生的整份队列（按顺序的 track.id）；null = 本进程还没发过。
  ///
  /// ⚠️ 2026-12-27：用户报「点『我喜欢的音乐』歌单播着播着跳去别的播放队列了」。
  /// 原生引擎下「下一首 / 播完自动切 / 上一首」走的是**原生持有的队列**，而
  /// [_nativeQueueTracks] 之前一直按整个 `_tracks` 曲库生成，完全没看当前播放顺序
  /// （点歌单、点云端列表、点本地文件夹设的 `_queue`）。于是原生在曲库顺序里一路播下去，
  /// Dart 这边的 `_queue` 只是摆设。现在队列按 [_effectiveOrder] 生成；
  /// 这份记录同时用来判断原生手里的队列是否还等于当前顺序 —— 不一致（换了队列）
  /// 就不能走 engineSkipTo（那会在旧队列里接着播），必须整份重发。
  List<String>? _nativeQueueIds;

  /// 当前播放顺序的**公开**版本（沉浸页的 PageView 要用它建页）。
  ///
  /// 和 [playQueue] 的区别：`playQueue` 是"用户显式设过的队列"，
  /// 空就真的是空；这个是**兜底后的**顺序（空队列时等于整个曲库），
  /// 正是 `next`/`previous` 实际走的那一条。沉浸页左右滑就该按这条排。
  List<MusicTrack> get currentOrder => List.unmodifiable(_effectiveOrder);

  /// 当前歌在 [currentOrder] 里的下标（找不到返回 -1）。
  int get currentOrderIndex {
    final id = currentTrack?.id;
    if (id == null) return -1;
    return _effectiveOrder.indexWhere((t) => t.id == id);
  }

  /// 设一条显式播放顺序。
  ///
  /// 调用点：点文件夹里的歌 / 点云端列表 / 点歌单 / 沉浸页滑动切歌的前置。
  void setQueue(List<MusicTrack> queue, {String label = ''}) {
    _queue = List<MusicTrack>.unmodifiable(queue);
    _queueLabel = label;
    unawaited(_persistQueue());
    notifyListeners();
  }

  /// 清掉显式队列，回到「按整个曲库」。
  void clearQueue() {
    if (_queue.isEmpty) return;
    _queue = const [];
    _queueLabel = '';
    unawaited(_persistQueue());
    notifyListeners();
  }

  /// 队列落盘（2026-12-07）：以前只在内存里，强杀后 `_queue` 为空，
  /// 下一首会退回「本地 + 云端」整个曲库 —— 这就是串队列的来源。
  Future<void> _persistQueue() async {
    try {
      final sp = await SharedPreferences.getInstance();
      if (_queue.isEmpty) {
        await sp.remove(_kQueueIds);
        await sp.remove(_kQueueLabel);
        return;
      }
      await sp.setString(
          _kQueueIds, jsonEncode(_queue.map((t) => t.id).toList()));
      await sp.setString(_kQueueLabel, _queueLabel);
    } catch (e) {
      debugPrint('[Music] 记住队列失败: $e');
    }
  }

  /// 冷启动恢复队列。存的队列里没有当前这首（老版本没存过 / 歌全删了）时，
  /// 按当前歌所在范围兜底：云端歌 → 云端列表；本地歌 → 它所在的文件夹。
  Future<void> _restoreQueue(MusicTrack current) async {
    var q = <MusicTrack>[];
    var label = '';
    try {
      final sp = await SharedPreferences.getInstance();
      final raw = sp.getString(_kQueueIds);
      label = sp.getString(_kQueueLabel) ?? '';
      if (raw != null && raw.isNotEmpty) {
        final decoded = jsonDecode(raw);
        if (decoded is List) {
          final byId = {for (final t in _tracks) t.id: t};
          for (final id in decoded) {
            final t = byId[id.toString()];
            if (t != null) q.add(t);
          }
        }
      }
    } catch (e) {
      debugPrint('[Music] 读取队列失败: $e');
    }
    // 存过队列就原样恢复（用户 2026-12-07：要保留队列，而不是按文件位置重排）。
    // 只有从没存过 / 存的歌全被删了，才按当前歌所在范围兜底。
    if (q.isEmpty) {
      if (current.isServer) {
        q = serverTracks;
        label = '云端';
      } else {
        q = localTracks;
        label = '';
        for (final e in localTracksByFolder.entries) {
          if (e.value.any((t) => t.id == current.id)) {
            q = e.value;
            label = '文件夹：${e.key}';
            break;
          }
        }
      }
    }
    _queue = List<MusicTrack>.unmodifiable(q);
    _queueLabel = label;
  }

  /// 在 [order] 里从 [fromPos] 往前走 [step] 步，找**在 [live] 里真实存在**的那首。
  ///
  /// ⚠️ 必须跳过不存在的：歌单/文件夹里引用的歌可能已经被删了。
  /// 直接取 `order[pos]` 会拿到死链，然后 `_tracks.indexWhere` 返回 -1，
  /// 表现成「点了下一首没反应」。
  ///
  /// 抽成静态是为了能直接测（`_stepInOrder` 只是它拿当前曲库当 [live] 的壳）——
  /// 这段逻辑全是边界情况（回绕、负数取模、死链、空列表），不测很容易写错。
  @visibleForTesting
  static MusicTrack? stepInOrder(
    List<MusicTrack> order,
    int fromPos,
    int step,
    List<MusicTrack> live,
  ) {
    final n = order.length;
    if (n == 0) return null;
    for (var i = 1; i <= n; i++) {
      // 负数取模在 Dart 里是负数，先加 n 再取模。
      final pos = ((fromPos + step * i) % n + n) % n;
      final cand = order[pos];
      if (live.any((t) => t.id == cand.id)) return cand;
    }
    return null;
  }

  MusicTrack? _stepInOrder(List<MusicTrack> order, int fromPos, int step) =>
      stepInOrder(order, fromPos, step, _tracks);

  /// 从这里点一首歌开始播，同时（可选）设一条播放顺序。
  ///
  /// [queue] 传了就先设队列 —— 「点了这个文件夹的歌，下一首接这个文件夹的」。
  Future<void> playTrack(MusicTrack track,
      {List<MusicTrack>? queue, String label = ''}) async {
    if (queue != null) setQueue(queue, label: label);
    final index = _tracks.indexWhere((item) => item.id == track.id);
    if (index < 0) {
      // 队列里有、曲库里没有（歌被删了）—— 别静默。
      debugPrint('[Music] playTrack: 这首不在曲库里了 id=${track.id}');
      return;
    }
    await _playIndex(index);
  }

  Future<void> togglePlayPause() async {
    // 没有当前歌（首次使用 / 刚切账号）：保持空状态，不再随手播曲库第一首。
    if (currentTrack == null) return;
    // engine=native：直接转 CMD_TOGGLE，由 ExoPlayer 自己判断在不在播（含播完从头），
    // 不依赖 Dart 的 _playing —— 刚切到 native、快照还没回来时 _playing 是旧值，会调反。
    if (_isNativeEngine) {
      unawaited(_forwardToEngine(kCmdToggle));
      return;
    }
    if (_playing) {
      await pause();
    } else if (_processing == ProcessingState.completed) {
      // 播完之后再按播放：从头放，而不是"停在结尾不动"。
      await seek(Duration.zero);
      await play();
    } else {
      await play();
    }
  }

  Future<void> play() async {
    _clearError();
    if (_isNativeEngine) {
      unawaited(_forwardToEngine(kCmdPlay));
      return;
    }
    // ⚠️ 2026-12-02：`stop()` 之后 `player.audioSource` 是被清掉的，
    // 这时直接 `play()` 什么都不会发生（也不报错）—— 正是「停止后无法播放」
    // 的另一半原因。所以这里先判断「有没有音源」，没有就按当前曲目重新加载。
    if (_player.audioSource == null) {
      if (_currentIndex < 0 || _currentIndex >= _tracks.length) {
        if (_tracks.isEmpty) {
          _error = '曲库是空的，先导入歌曲再点播放';
          notifyListeners();
          return;
        }
        await _playIndex(0);
        return;
      }
      // 记住"接着哪一秒放"，重新加载完成后跳回去。
      // ⚠️ 传进 `_playIndex` 而不是在外面补一次 `seek` —— 否则界面会先把
      // 进度条画到 0（_position 被归零的那一刻），再跳回上次的位置，
      // 用户看到的就是「进度条闪回开头一下」。
      final resumeAt = _position;
      await _playIndex(_currentIndex, resumeAt: resumeAt);
      // 流里报上来的位置可能还是 0（解码器刚起），而我们要的是"接上"。
      // 所以这里再补一次 seek 兜底：resumeAt 有效就确保回到那一秒。
      if (resumeAt > Duration.zero) await seek(resumeAt);
      return;
    }
    // ⚠️ **不能 await `_player.play()`** —— 它的 Future 要等播放结束/暂停/停止
    // 才完成（just_audio 0.10.6 文档）。await 它等于把调用方也一起挂住。
    // 详细的踩坑经过写在 `_playIndex` 里那句同样的注释上。
    unawaited(_player.play().catchError((Object e) {
      _setPlaybackError(e);
    }));
  }

  /// 音频输出没了 → 暂停。
  ///
  /// 两个触发源（系统 becomingNoisy 广播 / 设备列表变化）共用一个入口，
  /// 才有地方做防抖和统一日志。
  void _onAudioOutputLost(String source) {
    final now = DateTime.now();
    final last = _lastOutputLostAt;
    if (last != null && now.difference(last) < const Duration(seconds: 1)) {
      return;
    }
    _lastOutputLostAt = now;
    debugPrint('[Music] 音频输出断开（$source），自动暂停');
    if (_playing) unawaited(pause());
  }

  /// 是不是「外接」输出。内置扬声器 / 听筒不算，其余（有线、蓝牙、USB、HDMI）都算。
  ///
  /// `AudioDeviceType` 在 audio_session 里标着 `@experimental`（映射可能给
  /// `unknown`，也会让 analyzer 报 `experimental_member_use`）。这里刻意用它，
  /// 并在行尾 ignore：`unknown` 当外接 —— 宁可多认一个，也别把认不出的蓝牙
  /// 当成内置，那样「蓝牙换成 USB」会被误判成「没得听了」而暂停。
  static bool _isExternalOutput(AudioDevice d) {
    if (!d.isOutput) return false;
    return d.type != AudioDeviceType.builtInSpeaker && // ignore: experimental_member_use
        d.type != AudioDeviceType.builtInEarpiece && // ignore: experimental_member_use
        d.type != AudioDeviceType.telephony; // ignore: experimental_member_use
  }

  Future<void> pause() async {
    // native：拔耳机时 ExoPlayer 自己会暂停，_onAudioOutputLost 又会走到这里再转一次 ——
    // 日志里两条暂停是正常的，不是异常。
    if (_isNativeEngine) {
      unawaited(_forwardToEngine(kCmdPause));
      return;
    }
    try {
      await _player.pause();
      // 暂停那一刻立刻把进度写盘（不走 4 秒节流）——
      // 否则「暂停后滑掉通知栏」会退回到最多 4 秒前的位置。
      unawaited(_saveProgress(_position, force: true));
    } catch (e) {
      _setPlaybackError(e);
    }
  }

  Future<void> next() async {
    // native：转给服务。⚠️ ③ 之前服务没有队列，原生 next 会停播并进 App —— 所以开关先藏着。
    if (_isNativeEngine) {
      unawaited(_forwardToEngine(kCmdNext));
      return;
    }
    if (_tracks.isEmpty) return;
    // 随机模式仍按原来的「曲库里随机挑一首」—— 队列是"顺序"概念，
    // 和随机本来就互斥。别在这里混进来，否则随机播放在文件夹里会跳出去。
    if (_shuffle) {
      await _playIndex(_nextShuffleIndex());
      return;
    }
    final order = _effectiveOrder;
    final pos = order.indexWhere((t) => t.id == currentTrack?.id);
    // 找不到当前位置（刚开始播、或队列里没有当前歌）→ 从队列第一首起。
    final target = pos < 0
        ? _stepInOrder(order, -1, 1)
        : _stepInOrder(order, pos, 1);
    if (target == null) return;
    final index = _tracks.indexWhere((t) => t.id == target.id);
    if (index < 0) return;
    await _playIndex(index);
  }

  Future<void> previous() async {
    // native：转给服务（「超过 3 秒先归零」改由原生决定）。⚠️ ③ 之前原生 prev 会停播并进 App。
    if (_isNativeEngine) {
      unawaited(_forwardToEngine(kCmdPrevious));
      return;
    }
    if (_tracks.isEmpty) return;
    // 播超过 3 秒时"上一首"先归零 —— 和主流播放器一致，避免误触跳歌。
    if (_position.inSeconds > 3) {
      await seek(Duration.zero);
      return;
    }
    // ⚠️ `previous` 以前**不看 `_shuffle`**（只有 `next` 看）。保持原样 ——
    // 随机模式下"上一首"回到顺序上的前一首，是主流播放器的做法。
    final order = _effectiveOrder;
    final pos = order.indexWhere((t) => t.id == currentTrack?.id);
    final target = pos < 0
        ? _stepInOrder(order, 0, -1)
        : _stepInOrder(order, pos, -1);
    if (target == null) return;
    final index = _tracks.indexWhere((t) => t.id == target.id);
    if (index < 0) return;
    await _playIndex(index);
  }

  Future<void> seek(Duration position) async {
    // native：转给服务后直接 return，下面的 _syncNotification 也就不会被调到（源头停调）。
    if (_isNativeEngine) {
      unawaited(_forwardToEngine(kCmdSeek, position.inMilliseconds));
      return;
    }
    try {
      await _player.seek(position);
      // ⚠️ 2026-12-04：这里原先直接 `_position = position`。用户拖进度条时
      // 位置只会在 `_duration` 之内，看起来没事。但**程序自己在切换/恢复时
      // 调 seek(resumeAt)**，而那一刻 `_duration` 可能还是 0（新歌没报时长），
      // 界面 `pos.clamp(0, dur>0?dur:1)` 就把它压成 1ms，于是出现
      // 「往后闪」。
      // 这里只做**上限**夹取（不夹下限、也不套 `_clampResumePosition` 那条
      // 「距结尾 2 秒退回 0」的恢复语义 —— 那条会让用户把进度拖到最后两秒时
      // 被弹回开头）。时长未知就原样保留，绝不能夹成 0。
      _position = _duration > Duration.zero && position > _duration
          ? _duration
          : position;
      notifyListeners();
      // 拖进度是"用户在动"，指纹会变，顺手同步一次通知上的进度条。
      _syncNotification(force: true);
    } catch (e) {
      _setPlaybackError(e);
    }
  }

  Future<void> setVolume(double value) async {
    _volume = value.clamp(0.0, 1.0).toDouble();
    notifyListeners();
    try {
      await _player.setVolume(_volume);
    } catch (e) {
      _setPlaybackError(e);
    }
  }

  void cycleRepeatMode() {
    _repeatMode = switch (_repeatMode) {
      MusicRepeatMode.all => MusicRepeatMode.one,
      MusicRepeatMode.one => MusicRepeatMode.off,
      MusicRepeatMode.off => MusicRepeatMode.all,
    };
    // native（2026-12-10）：以前只改 Dart 本地值，原生 ExoPlayer 根本不知道 —— 「循环按钮无效」。
    // 带显式模式名转过去，原生不自己轮换，两边不会差一档。
    if (_isNativeEngine) {
      unawaited(_forwardToEngine(kCmdRepeat, _repeatMode.name));
    }
    unawaited(_persistModes());
    notifyListeners();
    _syncWidget();
  }

  void toggleShuffle() {
    _shuffle = !_shuffle;
    // native（2026-12-10）：同 cycleRepeatMode，带显式开/关转给原生。
    if (_isNativeEngine) {
      unawaited(_forwardToEngine(kCmdShuffle, _shuffle));
    }
    unawaited(_persistModes());
    notifyListeners();
    _syncWidget();
  }

  /// 随机 / 循环落盘（2026-12-07：强杀后丢失）。设备级偏好，不分账号。
  static const String _kShuffle = 'music_shuffle';
  static const String _kRepeatMode = 'music_repeat_mode';

  Future<void> _persistModes() async {
    try {
      final sp = await SharedPreferences.getInstance();
      await sp.setBool(_kShuffle, _shuffle);
      await sp.setString(_kRepeatMode, _repeatMode.name);
    } catch (e) {
      debugPrint('[Music] 记住随机/循环失败: $e');
    }
  }

  Future<void> _restoreModes() async {
    try {
      final sp = await SharedPreferences.getInstance();
      _shuffle = sp.getBool(_kShuffle) ?? _shuffle;
      final name = sp.getString(_kRepeatMode);
      for (final m in MusicRepeatMode.values) {
        if (m.name == name) _repeatMode = m;
      }
    } catch (e) {
      debugPrint('[Music] 读取随机/循环失败: $e');
    }
  }

  /// 停止播放并收起通知（通知被划掉时走这里）。
  ///
  /// ## 2026-12-02 修：划掉通知不该等于「把这首去掉」
  ///
  /// 用户报：「滑掉通知栏也会清空播放，变为没有正在播放的歌曲，和上个问题一样。
  /// 停止后无法播放，无进度保存，上次只把歌曲时长修复出来了。」
  ///
  /// 原来的实现把 `_currentIndex = -1`、位置和时长清零 —— 于是：
  /// 1. 界面上变成「当前暂时无播放歌曲」，等于**把这一首从播放器里踢掉**了；
  /// 2. `togglePlayPause` 看到 `currentTrack == null` 只会去放第 0 首，
  ///    用户听着 A 却被切到列表第一首 —— 「停止后无法播放」的实感就是这个；
  /// 3. 进度一起没了，接着播也无从谈起。
  ///
  /// 现在**保留曲目和进度，只停声音**：划掉通知 = 停止这一次播放，
  /// 歌曲、位置、封面、歌词原样留着，按播放就接着那一秒放。
  /// 真正要从播放器里移除一首，走 [removeTrack]（那里的 `_currentIndex = -1` 是对的）。
  Future<void> stopPlayback() async {
    // native（2026-12-08）：只跳过「停引擎」那段（_saveProgress / _stopInternal / dismiss），
    // 停止与撤通知交给原生 CMD_STOP → stopNativeService，一条路径；_playing 等快照回来再抄。
    // 「收尾」照跑 —— 理由见下面「这三样必须一起收」那段注释。
    if (_isNativeEngine) {
      unawaited(_forwardToEngine(kCmdStop));
      // 2026-12-19：浮窗改由 NativeLyricsController 在 releaseNative 里收，
      // 不在这里和服务的停止帧抢着 hide（否则会闪一下又显示）。
      // 2026-12-17 用户实测：点通知栏 × 后小组件不该变成「没有正在播放」。
      // 原生 stop 那一帧已推 isPlaying=false，曲目和进度保留；不 clear 小组件。
      return;
    }
    // 停之前先把进度写盘（不走节流）—— 之后哪怕进程被杀也能恢复到这一刻。
    await _saveProgress(_position, force: true);
    await _stopInternal();
    _position = _clampResumePosition(_position.inMilliseconds, _duration);
    _playing = false;
    notifyListeners();
    await MusicNotificationService.instance.dismiss();
    // 桌面歌词浮窗要收：声音停了，浮窗还停在最后一句就是「假装在放」。
    // ⚠️ 但小组件**不能 clear**（2026-12-17 用户实测：点通知栏 × 后小组件变
    // 「没有正在播放」的空状态）。stopPlayback 保留曲目和进度，小组件也应继续
    // 显示这一首的暂停态；用 `_syncWidget()` 重画，别写 `music_has_track=false`。
    // （2026-11-30 曾把小组件也 clear，怕它看起来像还在放；现在按 12-17 的实测
    // 改成暂停态 —— 曲目本来就没被清掉，空小组件反而和播放器状态对不上。）
    //
    // `_lyrics` 本身**不清**：曲目还在，歌词就该还在（重新打开音乐页要能立刻
    // 看到这首歌的词，而不是先空一帧再去读文件）。
    await DesktopLyricsService.instance.hide();
    _syncWidget();
  }

  // ---------------------------------------------------------------- 缓存 / 下载

  /// 已经缓存到本地的服务器曲目（`sha256` 集合）。
  ///
  /// 界面要同步判断"这首歌有没有缓存"，不能每条都去 async 问一次磁盘 ——
  /// 一个几百首的列表会变成几百次 `exists()`。所以在换歌、播放完、拉列表、
  /// 下载完之后重扫一次，界面上直接查这个集合。
  Set<String> get cachedKeys => Set.unmodifiable(_cachedKeys);
  Set<String> _cachedKeys = <String>{};

  bool isCached(MusicTrack track) =>
      track.isServer && _cachedKeys.contains(_cache.keyOf(track));

  /// 云端曲目是否已在本地有一份完整文件（「已下载」标签，2026-12-16 #93）。
  ///
  /// 两个来源任一成立：
  ///  1. [LocalTrackIndexService] 里存在同字节数的文件 —— 用户自己放的、以前下过的、
  ///     下完改过名的都算（索引只认字节数，不认文件名）；缓存目录已排除，不会把
  ///     「听过一次留下的流缓存」误报成已下载；
  ///  2. 本次会话刚下完的任务（`done`）—— 索引重建有节流和扫盘延迟，不能等它
  ///     才让标签出现。重启后任务表是空的，两种口径自然合回索引这一份真相。
  ///
  /// 本地曲目本身就在磁盘上，不打这个标签（它和「已缓存」都只属于云端行）。
  bool isDownloaded(MusicTrack track) {
    if (!track.isServer || track.sizeBytes <= 0) return false;
    // 2026-12-27：索引 / 本次会话的 done 任务都可能比磁盘旧（用户在文件管理器里删了歌）——
    // 命中时都再确认文件真的还在，否则「已下载」标签会一直挂在已删掉的文件上。
    if (_aliveLocalPath(track.sizeBytes) != null) return true;
    final task = MusicDownloadService.instance.taskOf(_downloadIdOf(track));
    return task != null &&
        task.state == DownloadState.done &&
        MusicDownloadService.instance.doneFileExists(_downloadIdOf(track));
  }

  /// 本地索引里同字节数的文件路径，并确认文件还在。
  ///
  /// 文件在 App 外被删了（索引比磁盘旧）：延后到微任务里把这条从索引清掉
  /// （`forget` 会 notifyListeners，不能在这里直接调 —— 这个方法会在 build 里被调用），
  /// 索引通知回来时「已下载」标签自然消失；顺手重建一次索引，把其他同类过期条目一起清掉
  /// （2026-12-27 审阅意见 #3：只 forget 这一条的话，其余过期条目要等下次整库扫描才清）。
  String? _aliveLocalPath(int sizeBytes) {
    if (sizeBytes <= 0) return null;
    final index = LocalTrackIndexService.instance;
    final localPath = index.pathOf(sizeBytes);
    if (localPath == null) return null;
    if (File(localPath).existsSync()) return localPath;
    scheduleMicrotask(() {
      index.forget(sizeBytes);
      unawaited(_rebuildLocalIndex());
    });
    return null;
  }

  /// 重扫缓存目录，更新 [cachedKeys]。Windows 上恒为空（那边不缓存）。
  Future<void> refreshCacheFlags() async {
    if (!kIsWeb && Platform.isWindows) return;
    final next = <String>{};
    // 2026-12-19：默认 native 后「已缓存」只看当前引擎那一套（原生 SimpleCache）。
    // 旧 Dart music_cache 先保留不删，但不再冒充 native 的已缓存。
    // ⚠️ 2026-12-19 23:5x 修：之前无论哪个引擎都先无条件扫旧目录再叠原生快照，标签实际仍把两套
    // 合并 —— 只在旧 Dart 缓存里的云歌在 native 下照样亮「已缓存」，清完原生缓存标签又回来。
    // 现在 native 下根本不扫旧目录，Dart 回退才扫。
    final useNative = !kIsWeb && Platform.isAndroid && _isNativeEngine;
    if (!useNative) {
      try {
        final folder = await _cache.directory();
        if (await folder.exists()) {
          await for (final entity in folder.list(followLinks: false)) {
            if (entity is! File) continue;
            final name = entity.path.split(Platform.pathSeparator).last;
            // `.part` 是 LockCachingAudioSource 正在下的半成品，不算已缓存；
            // `.mime` 是它顺手写下的内容类型旁注，也不算。
            if (name.endsWith('.part') || name.endsWith('.mime')) continue;
            final dot = name.lastIndexOf('.');
            if (dot > 0) next.add(name.substring(0, dot));
          }
        }
      } catch (e) {
        debugPrint('[Music] 扫描缓存失败: $e');
      }
    }
    // 只有字节数 ≥ sizeBytes 才算整首；半首/中断留下的部分 span 不标已缓存。
    if (useNative) {
      try {
        final native = await MusicNotificationService.instance.getNativeMusicCacheSnapshot();
        for (final t in _tracks) {
          if (!t.isServer || t.sizeBytes <= 0) continue;
          final got = native['music:${_cache.keyOf(t)}'];
          if (got != null && got >= t.sizeBytes) next.add(_cache.keyOf(t));
        }
      } catch (e) {
        debugPrint('[Music] 读原生缓存快照失败: $e');
      }
    }
    if (next.length != _cachedKeys.length || !next.containsAll(_cachedKeys)) {
      _cachedKeys = next;
      notifyListeners();
    }
  }

  /// 当前播放引擎的音乐缓存占用。
  ///
  /// 2026-12-19：默认 native 后只算原生 SimpleCache；旧 Dart music_cache 仍保留在磁盘上
  /// （等用户以后决定删），但不再计入设置页的「音乐缓存」/ 128MB 上限。
  Future<int> totalMusicCacheBytes() async {
    if (!kIsWeb && Platform.isAndroid && _isNativeEngine) {
      try {
        final native = await MusicNotificationService.instance.getNativeMusicCacheSnapshot();
        return native.values.fold<int>(0, (a, b) => a + b);
      } catch (e) {
        debugPrint('[Music] 统计原生缓存失败: $e');
        return 0;
      }
    }
    var total = 0;
    try {
      total += await _cache.totalBytes();
    } catch (e) {
      debugPrint('[Music] 统计旧缓存失败: $e');
    }
    return total;
  }

  /// 「下载」：把这首歌的缓存拷一份到系统音乐目录（永久保存，不受上限约束）。
  Future<String?> downloadToMusicFolder(MusicTrack track) async {
    final result = await _cache.exportToMusicFolder(track);
    if (result.error != null) {
      _error = result.error;
      notifyListeners();
      return null;
    }
    return result.path;
  }

  // ---------------------------------------------------------------- 真下载（2026-12-13）
  //
  // 与上面的「拷缓存」不同：直接 HTTP 拉到下载目录，带进度、断点续传，
  // **不需要先播放一遍**。下载本体在 MusicDownloadService，这里只负责接线。

  /// 下载服务每次进度变化都会通知；在这里顺带安排一次索引重建，**节流 30 秒**。
  ///
  /// 用「30 秒后跑一次、期间不再排」的尾随定时器，而不是「距上次 ≥30 秒才跑」：
  /// 后者在最后一次通知（下完那一刻）恰好落在 30 秒窗口内时会漏掉，
  /// 刚下完的歌就认不出来。代价是下载进行中每 30 秒也会扫一次，扫盘只读 length，可接受。
  ///
  /// 2026-12-16（#93）：**刚下完**那一笔不能再等 30 秒，否则「已下载」标签迟到半分钟，
  /// 用户会以为没生效。看到新的 `done` 任务就改排 150ms 后重建；进行中的进度仍按 30 秒。
  void _onDownloadChanged() {
    notifyListeners();
    final doneIds = MusicDownloadService.instance.tasks
        .where((t) => t.state == DownloadState.done)
        .map((t) => t.serverId)
        .toSet();
    _indexDoneSeen.removeWhere((id) => !doneIds.contains(id));
    final freshDone = doneIds.difference(_indexDoneSeen);
    if (freshDone.isNotEmpty) {
      _indexDoneSeen.addAll(freshDone);
      // 可能已经排着一个 30 秒的尾随定时器（下载中设的）—— 换成马上跑。
      _indexRebuildTimer?.cancel();
      _indexRebuildTimer = Timer(const Duration(milliseconds: 150), () {
        _indexRebuildTimer = null;
        if (!_disposed) {
          unawaited(_rebuildLocalIndex());
          // 刚下完的文件也在默认文件夹里 → 同步进本地曲库的文件夹分组。
          unawaited(_importDownloadedFolder());
        }
      });
      return;
    }
    _indexRebuildTimer ??= Timer(const Duration(seconds: 30), () {
      _indexRebuildTimer = null;
      if (!_disposed) unawaited(_rebuildLocalIndex());
    });
  }

  Timer? _indexRebuildTimer;

  /// 2026-12-20：首次启动把平台默认文件夹加入本地曲库。
  ///
  /// - Android：`Music`（旧下载/手动放入）与 `Music/lx`（新默认下载目录）
  /// - Windows：系统「音乐」目录下的 `LxAI`（Known Folder，见 [_resolveDownloadDir]）
  ///
  /// 只执行一次（`defaultFoldersSeeded_v1`）：之后用户删掉的歌不会被重启重新
  /// 导入。两个目录都记进 `folders`（本地已有索引也扫），存在的目录按
  /// `importFolder` 递归导入（同文件按路径去重，不会重复）。
  Future<void> _ensureDefaultFolders() async {
    try {
      if (kIsWeb) return;
      if (!Platform.isAndroid && !Platform.isWindows) return;
      if (_library.defaultFoldersSeeded) return;

      final roots = <String>[];
      if (Platform.isAndroid) {
        roots.add(androidMusicRoot);
        roots.add('$androidMusicRoot/lx');
      } else {
        roots.add(await _resolveDownloadDir());
      }

      var addedTotal = 0;
      for (final root in roots) {
        await _library.addFolder(root);
        if (!Directory(root).existsSync()) continue;
        final added = await _library.importFolder(root);
        addedTotal += added.length;
      }
      await _library.markDefaultFoldersSeeded();
      if (addedTotal > 0 && !_disposed) {
        _tracks = _library.loadTracks();
        notifyListeners();
      }
      if (!_disposed) unawaited(_rebuildLocalIndex());
      debugPrint('[Music] 默认文件夹已加入：$roots（新增 $addedTotal 首）');
    } catch (e) {
      debugPrint('[Music] 默认文件夹加入失败: $e');
    }
  }

  /// 下载完成后把下载目录里的新文件补进本地曲库（文件夹 Tab 能直接看到）。
  Future<void> _importDownloadedFolder() async {
    try {
      final dir = await _resolveDownloadDir();
      if (!Directory(dir).existsSync()) return;
      final added = await _library.importFolder(dir);
      if (added.isNotEmpty && !_disposed) {
        _tracks = _library.loadTracks();
        notifyListeners();
      }
    } catch (e) {
      debugPrint('[Music] 下载目录导入本地曲库失败: $e');
    }
  }

  /// 已经为哪些下载任务安排过「下完立刻重建索引」，避免同一条反复触发。
  final Set<String> _indexDoneSeen = <String>{};

  /// 「本地已有」索引重建完成 → 重绘列表，让「已下载」标签跟着出现 / 消失。
  void _onLocalIndexChanged() {
    notifyListeners();
  }

  /// 这首歌当前的下载任务（没有任务 / 本地曲目返回 null）。
  DownloadTask? downloadTaskOf(MusicTrack track) {
    if (!track.isServer) return null;
    return MusicDownloadService.instance.taskOf(_downloadIdOf(track));
  }

  /// 和下载服务里 `enqueue` 取任务键的写法必须一致，否则界面查不到自己的任务。
  String _downloadIdOf(MusicTrack track) =>
      track.serverId.isNotEmpty ? track.serverId : track.id;

  /// 给设置页显示「下载目录」用；算法只有 [_resolveDownloadDir] 一份。
  Future<String> resolveDownloadDir() => _resolveDownloadDir();

  /// 设置页「已下载音乐」统计要合计的根目录（与「已下载」标签的识别范围对齐）。
  ///
  /// - Android：整个系统 Music（递归）—— 旧下载留在 Music 根、新下载进 Music/lx，
  ///   「已下载」标签又是按整个 Music 认的，所以统计也按整个 Music 算；用户把
  ///   `musicDownloadPath` 自定义到 Music 之外时再并上那个目录。
  /// - 其它平台：只统计下载目录（Windows 的下载目录是 `FOLDERID_Music\LxAI`）。
  ///
  /// 用户手动「导入文件夹」加过的外部目录不算：那不是下载，别并进来。
  Future<List<String>> resolveDownloadStatRoots() async {
    final dir = await _resolveDownloadDir();
    if (kIsWeb || !Platform.isAndroid) return <String>[dir];
    String norm(String p) => p
        .trim()
        .replaceAll('\\', '/')
        .toLowerCase()
        .replaceAll(RegExp(r'/+$'), '');
    final root = norm(androidMusicRoot);
    final custom = norm(dir);
    final insideMusic = custom == root || custom.startsWith('$root/');
    return insideMusic
        ? <String>[androidMusicRoot]
        : <String>[androidMusicRoot, dir];
  }

  /// 启动时扫描未完成下载（`.part.json`）要看的目录：当前下载目录 + 旧默认目录。
  ///
  /// 2026-12-18 修「下载到一半更新包后没扫到旧 .part，点下载从 0 开始」：
  /// 旧版 Android 默认下载在 `Music` 根，新版在 `Music/lx`；旧版 Windows 默认
  /// 在安装目录下 `music`，新版在 `音乐\LxAI`。只扫当前目录会把升级前的
  /// 半成品漏掉。这里按“新目录在前、旧目录在后”给全，去重后交给
  /// [MusicDownloadService.scanExistingDirs]；每份残片仍用自己所在目录续传。
  /// 旧目录不存在时扫描自动跳过，不会报错。
  Future<List<String>> resolvePartialScanDirs() async {
    final current = await _resolveDownloadDir();
    final candidates = <String>[current];
    if (!kIsWeb && Platform.isAndroid) {
      candidates.add(androidMusicRoot);
    } else if (!kIsWeb && Platform.isWindows) {
      // 旧版默认目录（Known Folder 方案之前）；安装目录被覆盖后通常已不存在，
      // 但只要还在就还能找回半成品。
      final exeDir = File(Platform.resolvedExecutable).parent.path;
      candidates.add('$exeDir${Platform.pathSeparator}music');
    }
    final seen = <String>{};
    final out = <String>[];
    for (final p in candidates) {
      final key = p
          .trim()
          .replaceAll('\\', '/')
          .toLowerCase()
          .replaceAll(RegExp(r'/+$'), '');
      if (key.isNotEmpty && seen.add(key)) out.add(p);
    }
    return out;
  }

  /// 重建「本地已有」索引：扫 {下载目录} ∪ {用户添加过的文件夹}，排除缓存目录。
  ///
  /// 不外抛：几个调用点都是 unawaited，异常只记日志。
  Future<void> _rebuildLocalIndex() async {
    try {
      final cacheDir = (await _cache.directory()).path;
      final folders = List<String>.from(_library.loadFolders());
      // Android：整个系统「音乐」目录都算本地已有（用户手动拷进去的也认），
      // 下载子目录 `Music/lx` 在它里面（2026-12-16 晚）。Windows 只扫下载目录
      // 和用户添加的文件夹 —— 系统「音乐」目录是用户的私人曲库，不该整棵认领。
      if (!kIsWeb && Platform.isAndroid) {
        const musicRoot = androidMusicRoot;
        final hasRoot = folders.any((f) =>
            f.trim().replaceAll('\\', '/').toLowerCase().replaceAll(
                RegExp(r'/+$'), '') ==
            musicRoot.toLowerCase());
        if (!hasRoot) folders.insert(0, musicRoot);
      }
      await LocalTrackIndexService.instance.rebuild(
        folders: folders,
        downloadDir: await _resolveDownloadDir(),
        excludeDir: cacheDir,
      );
    } catch (e) {
      debugPrint('[Music] 重建本地索引失败: $e');
    }
  }

  /// 下载目标目录：设置里的自定义值优先，否则用平台默认。
  ///
  /// - Windows：系统「音乐」目录下的 `LxAI`（`FOLDERID_Music\LxAI`，2026-12-16 晚
  ///   所有者拍板）。**不能**用 `%USERPROFILE%\Music` 拼 —— 用户可能在「属性 →
  ///   位置」里把音乐目录重定向到别的盘；这里经 [WindowsKnownFolderService] 向
  ///   runner 要 `SHGetKnownFolderPath(FOLDERID_Music)` 的真实路径。取不到（旧
  ///   exe / 通道缺失）才回落到安装目录下的 `music`，并记日志。
  ///   卸载器默认保留这个目录；只有用户勾选「同时删除下载的音乐」才会删。
  /// - Android：系统公共 Music 目录下的 `lx` 子目录（和 Windows 的 `LxAI` 对齐）。
  ///   扫描「本地已有」时另外扫**整个** Music 目录（见 [_rebuildLocalIndex]），
  ///   所以以前下在 Music 根目录的歌照样认。
  ///   写入**没有**单独做权限判断，依赖 App 已有的 MANAGE_EXTERNAL_STORAGE；
  ///   没权限时由下载服务报「写入失败」。
  ///
  /// 自定义值会跟着设置上云（照 customDataPath 的做法），所以**必须**判断它是不是
  /// 本平台的绝对路径：电脑上设的 `D:\\歌` 同步到手机上，不能拿去当目录用。
  Future<String> _resolveDownloadDir() async {
    final custom = _settings.settings.musicDownloadPath.trim();
    if (custom.isNotEmpty && Directory(custom).isAbsolute) return custom;
    if (!kIsWeb && Platform.isAndroid) return '$androidMusicRoot/lx';
    if (!kIsWeb && Platform.isWindows) {
      final music = await WindowsKnownFolderService.instance.getMusicDirectory();
      if (music != null && music.isNotEmpty) {
        // Known Folder 一般不带末尾分隔符，保险起见先去一下再加。
        final base = music.replaceAll(RegExp(r'[\\/]+$'), '');
        return '$base${Platform.pathSeparator}LxAI';
      }
      debugPrint('[Music] 拿不到系统「音乐」目录，回落到安装目录下的 music');
    }
    final exeDir = File(Platform.resolvedExecutable).parent.path;
    return '$exeDir${Platform.pathSeparator}music';
  }

  /// 下载一首云端歌。本地曲目本来就在磁盘上，直接忽略。
  Future<void> downloadTrack(MusicTrack track, {bool bulk = false}) async {
    final result = await _prepareServerDownload(track, bulk: bulk);
    final prepared = result.prepared;
    if (prepared == null) {
      if (!bulk && result.reason == _PrepareSkipReason.refreshFailed) {
        _error = '刷新曲库失败，暂时无法下载，请检查网络后重试';
        notifyListeners();
      }
      return;
    }
    await _enqueuePreparedDownload(prepared);
  }

  Future<bool> _enqueuePreparedDownload(
    _PreparedServerDownload prepared, {
    String? targetDir,
    bool notify = true,
  }) async {
    final dir = targetDir ?? await _resolveDownloadDir();
    return MusicDownloadService.instance.enqueue(
      track: prepared.track,
      url: prepared.url,
      targetDir: dir,
      notify: notify,
    );
  }

  MusicTrack? _trackForServerId(String serverId) {
    final idx = _tracks.indexWhere((t) => t.serverId == serverId);
    return idx >= 0 ? _tracks[idx] : null;
  }

  Future<_PrepareResult> _prepareServerDownload(
    MusicTrack track, {
    required bool bulk,
    bool allowTicketRefresh = true,
  }) async {
    _PrepareResult skip(_PrepareSkipReason reason) => (
          prepared: null,
          reason: reason,
          terminal: reason != _PrepareSkipReason.refreshFailed,
        );

    if (!track.isServer) return skip(_PrepareSkipReason.missingRemote);
    // 本地已有同 size 的文件（用户自己放的 / 以前下过、可能改了名）→ 不再下第二份。
    // ⚠️ 不入队、也不标成 done：列表上没有任务才是对的。
    // 2026-12-27：不能只看索引在不在 —— 文件被删掉后索引还停在旧结果上，
    // 点下载会误报「本地已有」。走 _downloadedLocalPathOf 会顺带校验文件还在，
    // 不在了就清掉索引并重建，这次正常入队重新下载。
    if (track.sizeBytes > 0 && _downloadedLocalPathOf(track) != null) {
      if (!bulk) {
        // 中性提示，不是错误：目标状态（本地有这份文件）已经达成，只是没发生下载。
        // UI 在下载动作结束后取一次（[takeNotice]）用 SnackBar 显示。
        _notice = '本地已有这首歌，没有重复下载';
        notifyListeners();
      }
      return skip(_PrepareSkipReason.localExists);
    }
    var usable = track;
    // 和 _buildSource 同一个道理：拿快过期的票据去下，只会换来一个 401 再刷一次。
    if (!usable.ticketUsable) {
      if (!allowTicketRefresh) return skip(_PrepareSkipReason.refreshFailed);
      final refreshed = await refreshServerLibrary(silent: true);
      if (!refreshed) return skip(_PrepareSkipReason.refreshFailed);
      final idx = _tracks.indexWhere((t) => t.serverId == track.serverId);
      if (idx < 0) {
        if (!bulk) {
          _error = '服务器曲库里已经没有这首歌了';
          notifyListeners();
        }
        return skip(_PrepareSkipReason.missingRemote);
      }
      usable = _tracks[idx];
    }
    final url = MusicApiService.instance.absoluteStreamUrl(usable);
    if (url.isEmpty) {
      if (!bulk) {
        _error = '这首歌没有下载地址';
        notifyListeners();
      }
      return skip(_PrepareSkipReason.noUrl);
    }
    return (
      prepared: _PreparedServerDownload(track: usable, url: url),
      reason: null,
      terminal: true,
    );
  }

  /// 是否存在排队中或下载中的任务，给「暂停全部」按钮判断启用态。
  bool get hasActiveDownloads => MusicDownloadService.instance.tasks
      .any((task) => task.isActive);

  /// 是否存在已暂停或失败的任务，给「继续全部」按钮判断启用态。
  bool get hasResumableDownloads => MusicDownloadService.instance.tasks
      .any((task) =>
          task.state == DownloadState.paused ||
          task.state == DownloadState.failed);

  /// 云端列表里是否还有可以新入队的曲目；已有任务的曲目交给对应任务流程。
  bool get hasDownloadableServerTracks =>
      serverTracks.any(_canStartNewDownload);

  bool _canStartNewDownload(MusicTrack track) =>
      downloadTaskOf(track) == null && !isDownloaded(track);

  /// 把云端列表里还没下载、也没有现存任务的歌曲一次性加入队列。
  ///
  /// 并发上限仍由下载服务的 `_pump` 控制；这里只负责入队，不直接发起多路下载。
  Future<void> downloadAllServerTracks() async {
    if (_bulkDownloadBusy) return;
    final tracks = serverTracks;
    if (tracks.isEmpty) {
      _notice = '云端还没有歌曲';
      notifyListeners();
      return;
    }

    _bulkDownloadBusy = true;
    notifyListeners();
    try {
      final needsRefresh = tracks.any((track) => !track.ticketUsable);
      final refreshOk = !needsRefresh || await refreshServerLibrary(silent: true);

      var enqueued = 0;
      var unavailable = 0;
      final dir = await _resolveDownloadDir();
      for (final oldTrack in tracks) {
        final track = _trackForServerId(oldTrack.serverId);
        if (track == null) {
          unavailable++;
          continue;
        }
        if (!_canStartNewDownload(track)) continue;

        final result = await _prepareServerDownload(
          track,
          bulk: true,
          allowTicketRefresh: refreshOk,
        );
        final prepared = result.prepared;
        if (prepared == null) {
          unavailable++;
          continue;
        }

        final started = await _enqueuePreparedDownload(
          prepared,
          targetDir: dir,
          notify: false,
        );
        if (started) {
          enqueued++;
        } else {
          unavailable++;
        }
      }
      if (enqueued > 0) MusicDownloadService.instance.flushBulkQueue();

      if (enqueued > 0 && unavailable > 0) {
        _notice = '已把 $enqueued 首加入下载队列，$unavailable 首暂时无法下载';
      } else if (enqueued > 0) {
        _notice = '已把 $enqueued 首加入下载队列';
      } else if (unavailable > 0) {
        _notice = '$unavailable 首暂时无法下载，未加入队列';
      } else {
        _notice = '没有需要新下载的云端歌曲';
      }
    } finally {
      _bulkDownloadBusy = false;
      notifyListeners();
    }
  }

  /// 暂停所有排队中和下载中的任务；已完成任务不受影响。
  void pauseAllDownloads() {
    if (_bulkDownloadBusy) return;
    final active = MusicDownloadService.instance.tasks
        .where((task) => task.isActive)
        .toList();
    for (final task in active) {
      pauseDownload(task.serverId);
    }
    if (active.isNotEmpty) {
      _notice = '已暂停 ${active.length} 首下载';
      notifyListeners();
    }
  }

  /// 继续所有已暂停或失败的任务。
  ///
  /// 必须走 [resumeDownload]：启动扫描恢复出来的旧任务可能没有 URL，
  /// 曲库里还存在时要重新取新鲜票据再入队，不能直接恢复旧 job 的空地址。
  Future<void> resumeAllDownloads() async {
    if (_bulkDownloadBusy) return;
    final resumable = MusicDownloadService.instance.tasks
        .where((task) =>
            task.state == DownloadState.paused ||
            task.state == DownloadState.failed)
        .toList();
    if (resumable.isEmpty) {
      _notice = '没有可继续的下载任务';
      notifyListeners();
      return;
    }

    _bulkDownloadBusy = true;
    notifyListeners();
    try {
      final hasExpiredTrack = resumable.any((task) {
        final track = _trackForServerId(task.serverId);
        return track != null && !track.ticketUsable;
      });
      final refreshOk = !hasExpiredTrack || await refreshServerLibrary(silent: true);

      var resumed = 0;
      var skipped = 0;
      var transient = 0;
      final dir = await _resolveDownloadDir();
      for (final task in resumable) {
        final track = _trackForServerId(task.serverId);
        if (track == null) {
          await MusicDownloadService.instance.resume(task.serverId);
          resumed++;
          continue;
        }

        final result = await _prepareServerDownload(
          track,
          bulk: true,
          allowTicketRefresh: refreshOk,
        );
        final prepared = result.prepared;
        if (prepared == null) {
          if (result.terminal) {
            skipped++;
            // 本地已有完整文件、曲目下架或无地址属于终态：连 `.part` 残片一起清掉，
            // 避免下次启动扫描又把旧任务复活；磁盘完整音频不受影响。
            await MusicDownloadService.instance.cancel(
              task.serverId,
              deletePartial: true,
            );
          } else {
            // 刷票失败是临时网络问题：保留 paused/failed 状态和残片，本轮不继续。
            transient++;
          }
          continue;
        }
        final started = await _enqueuePreparedDownload(
          prepared,
          targetDir: dir,
          notify: false,
        );
        if (started) {
          resumed++;
        } else {
          skipped++;
        }
      }
      if (resumed > 0) MusicDownloadService.instance.flushBulkQueue();

      final summary = <String>[
        if (resumed > 0) '已继续 $resumed 首下载',
        if (skipped > 0) '$skipped 首本地已存在或不可下载',
        if (transient > 0) '$transient 首网络暂不可用，任务已保留',
      ];
      _notice = summary.isEmpty ? '没有可继续的下载任务' : summary.join('，');
    } finally {
      _bulkDownloadBusy = false;
      notifyListeners();
    }
  }

  void pauseDownload(String serverId) =>
      unawaited(MusicDownloadService.instance.pause(serverId));

  /// 继续 / 重试。
  ///
  /// ⚠️ 曲库里还有这首时走 [downloadTrack] 重新入队，而不是直接 `resume`：
  /// 启动时 `scanExisting` 恢复出来的任务 URL 是空串，直接 resume 会拿空 URL
  /// 去请求、按普通网络错误退避重试 5 次后才失败，根本走不到刷票那条分支。
  /// 重新入队用的是同一个文件名，`.part` 和 ETag 都还在，照样从断点接着下。
  Future<void> resumeDownload(String serverId) async {
    final track = _trackForServerId(serverId);
    if (track != null) {
      await downloadTrack(track);
      return;
    }
    await MusicDownloadService.instance.resume(serverId);
  }

  Future<void> cancelDownload(String serverId) =>
      MusicDownloadService.instance.cancel(serverId);

  /// 云端曲目若已下载到本地，返回可直接播放的本地路径；否则 null。
  ///
  /// 原生队列里云端条目默认走 stream URL（SimpleCache），但「已下载」的永久文件
  /// 不在原生 SimpleCache 里；不先取本地路径的话，原生会重新走网络起播。
  String? _downloadedLocalPathOf(MusicTrack track) =>
      _resolveDownloadedPath(track).path;

  /// 同 [_downloadedLocalPathOf]，另外告诉调用方「索引里本来有、但文件已经不在了」。
  ///
  /// 2026-12-27：`stale = true` 表示刚发现本地文件丢失（索引已清掉）。
  /// 这时原生**旧队列**里这首很可能还挂着本地 file URI，走 engineSkipTo 会再报一次
  /// 「文件不存在」；调用方要跳过队内切歌，直接整份重发队列（这首会变成网络 URL）。
  ({String? path, bool stale}) _resolveDownloadedPath(MusicTrack track) {
    if (!track.isServer || track.sizeBytes <= 0) {
      return (path: null, stale: false);
    }
    final index = LocalTrackIndexService.instance;
    final localPath = index.pathOf(track.sizeBytes);
    if (localPath == null) return (path: null, stale: false);
    if (File(localPath).existsSync()) return (path: localPath, stale: false);
    index.forget(track.sizeBytes);
    unawaited(_rebuildLocalIndex());
    return (path: null, stale: true);
  }

  /// 刷票：重新拉一次曲库列表，从新列表里取这首的新地址；取不到返回 null。
  ///
  /// 刷新票据的唯一途径就是重新拉 list（服务端每次都会重签），这里只读结果，
  /// **不**写回曲库 —— 后台下载不该悄悄改动正在显示的列表和当前索引。
  Future<String?> _refreshDownloadTicket(String serverId) async {
    final userId = _settings.settings.loginAccount.trim();
    final sid = _settings.settings.clientSessionId.trim();
    if (userId.isEmpty || sid.isEmpty) return null;
    try {
      final remote = await MusicApiService.instance.list(
        userId: userId,
        clientSessionId: sid,
      );
      for (final t in remote) {
        if (t.serverId == serverId) {
          final url = MusicApiService.instance.absoluteStreamUrl(t);
          return url.isEmpty ? null : url;
        }
      }
    } catch (e) {
      debugPrint('[Music] 下载刷票失败: $e');
    }
    return null;
  }

  // ---------------------------------------------------------------- 内部实现

  /// 按来源分派音频源。
  ///
  /// - 本地文件：直接给路径，零网络；
  /// - 服务器曲目：[LockCachingAudioSource] —— 边播边把整首写进缓存文件，
  ///   第二次进来 `request()` 读到缓存文件就直接本地读，不发网络请求。
  ///
  /// 票据快过期时**先刷新列表再取新地址**：拿过期票据去播，播放器只会说
  /// "source error"，看不出是 403。
  /// [gen]（2026-12-15）：调用方的切歌代号；刷票后只有仍是最新一轮才改 `_currentIndex`。
  Future<AudioSource> _buildSource(MusicTrack track, {int? gen}) async {
    // 云端曲目，但本地索引里有同 size 的文件 → 直接播本地，不走 LockCachingAudioSource。
    // 效果：不产生缓存副本、不联网。
    if (track.isServer && track.sizeBytes > 0) {
      final index = LocalTrackIndexService.instance;
      final localPath = index.pathOf(track.sizeBytes);
      if (localPath != null) {
        // 索引可能是几分钟前的：文件被删 / 移走了就去掉这条，回退到下面的原逻辑。
        if (File(localPath).existsSync()) {
          debugPrint('[Music] 用本地文件播：$localPath');
          // Windows 照本地曲目那条走回环 http（原因见下方本地分支的注释）。
          if (!kIsWeb && Platform.isWindows) {
            final url = await LocalAudioServer.instance.urlFor(localPath);
            return AudioSource.uri(Uri.parse(url), tag: track);
          }
          return AudioSource.file(localPath, tag: track);
        }
        debugPrint('[Music] 索引命中但文件已不在，回退流式：$localPath');
        index.forget(track.sizeBytes);
        unawaited(_rebuildLocalIndex());
      }
    }
    if (!track.isServer) {
      if (!track.exists) {
        throw StateError('文件不存在：${track.path}');
      }
      // ⚠️ Windows 上**不能**把本地路径直接交给插件。
      //
      // `just_audio_windows` 的 `player.hpp` 没有「打开文件」这个入口，它把路径
      // 写成 `file:///...` 递给 WinRT 的 `MediaSource::CreateFromUri`；名字里有
      // 非 ASCII 字符时 Windows 还原路径失败，媒体栈既不报错也不给时长，空等到
      // 我们的超时。实测 2026-12-07：`a.mp3` 能播，`中文名测试.mp3` 与
      // `サヨナラの意味（Cover 乃木坂46）.mp3` 一律失败。
      //
      // 所以 Windows 上改由我们自己读文件、用回环 http 端出去 —— 播放器拿到的
      // 地址和云端歌一模一样（那条路已经验证过能播、能拖进度条）。
      if (!kIsWeb && Platform.isWindows) {
        final url = await LocalAudioServer.instance.urlFor(track.path);
        return AudioSource.uri(Uri.parse(url), tag: track);
      }
      return AudioSource.file(track.path, tag: track);
    }

    var usable = track;
    if (!usable.ticketUsable) {
      await refreshServerLibrary(silent: true);
      final idx = _tracks.indexWhere((t) => t.serverId == track.serverId);
      if (idx < 0) throw StateError('服务器曲库里已经没有这首歌了');
      usable = _tracks[idx];
      // 2026-12-15：刷票期间用户已切走就别改 _currentIndex，否则把当前曲目拽回这首。
      if (gen == null || gen == _loadGen) _currentIndex = idx;
    }
    final url = MusicApiService.instance.absoluteStreamUrl(usable);
    if (url.isEmpty) throw StateError('这首歌没有播放地址');

    // ⚠️ Windows 上**不能**用 LockCachingAudioSource：just_audio_windows 的
    // `player.hpp` 建源时只认 progressive/dash/hls 这几种，StreamAudioSource
    // 系（LockCachingAudioSource 就是）会直接抛
    // `Source is unsupported or can not be nested`。那边就直连 URL，不做缓存 ——
    // 电脑上本来也不缺这点流量和盘位。
    if (!kIsWeb && Platform.isWindows) {
      return AudioSource.uri(Uri.parse(url), tag: usable);
    }

    final cacheFile = await _cache.cacheFileFor(usable);
    return LockCachingAudioSource(
      Uri.parse(url),
      cacheFile: cacheFile,
      tag: usable,
    );
  }

  /// 加载一首歌的超时。
  ///
  /// ⚠️ 这个超时是**防死锁**的，不是"优化"。
  ///
  /// 用户 2026-11-30 报了两个症状，其实是同一个根因：
  /// - 「上一首下一首无法切歌」
  /// - 「app 音乐无法点击播放……强制停止应用后再打开就可以了」
  ///
  /// 根因：`_playIndex` 开头的 `if (_busy) return` + 下面几个 `await`。
  /// 其中 `setAudioSource` 对 `LockCachingAudioSource` 要等网络下载，
  /// **网络差时可能很久不返回**；一旦永不返回，`finally` 不会执行，
  /// `_busy` 就永远是 `true` —— 之后每一次切歌/播放都被那句 `return` 静默吞掉。
  /// 「强制停止再打开」能好，正是因为重启把 `_busy` 重置成 false。
  ///
  /// 所以关键 await 必须有上限：超时就抛 → `finally` 执行 → `_busy` 复位 →
  /// 用户看到明确错误、并且可以立刻重试，而不是整个播放器假死。
  static const Duration _loadTimeout = Duration(seconds: 30);

  /// [resumeAt] 只给「恢复播放」用（停止后再按播放）。
  ///
  /// ⚠️ 2026-12-03：为什么要有这个参数 —— 用户报「点播放会接着上次那一秒，
  /// 但进度条先闪回开头一下」。根因是这里无条件 `_position = Duration.zero`
  /// 并立刻 `notifyListeners()`，界面先把进度条画到 0，等 `setAudioSource`
  /// 完成后才 seek 回去 —— **声音是对的，画面先错了一下**。
  /// 传了 resumeAt 就直接把位置设成它，少这一跳。
  Future<void> _playIndex(int index,
      {Duration? resumeAt, bool autoplay = true}) async {
    if (index < 0 || index >= _tracks.length) return;
    // engine=native（2026-12-10）：切歌必须交给原生，Dart 绝不自己 setAudioSource。
    // 以前这里没分流：滑动 / 列表点歌让 just_audio 放 X、ExoPlayer 还停在 Y，
    // 之后 Y 的快照把界面拽回去 —— 就是「点进度条切回上一首但音乐没变、点播放又切歌且是旧进度」。
    if (_isNativeEngine) {
      await _playIndexOnEngine(index, autoplay: autoplay);
      return;
    }
    // 2026-12-15：`_busy` 若是「上一首还在加载」占着的，不再排队等它超时 ——
    // 用户报「网络问题歌曲没加载出来的时候切不了歌」。直接接管：新的 setAudioSource
    // 会打断 just_audio 里上一次加载，旧调用回来时靠 [_loadGen] 丢弃。
    // 下面这段排队逻辑现在只对曲库导入/刷新等非切歌占用生效。
    if (_busy && !_loadingTrack) {
      // 不再静默丢弃，也不只是打日志：**记下来等这次结束再切**。
      //
      // 2026-12-06 用户反馈：本地文件加载失败时，30 秒超时期间点哪首都
      // 「没反应」，体验很差。记成 pending 后，当前这次一结束（成功/失败/超时）
      // 就自动切过去，不用再点一次。
      _pendingIndex = index;
      debugPrint('[Music][WARN] 上一次加载还没结束（_busy=true），把这次切歌记成待处理：$index');
      return;
    }
    final gen = ++_loadGen;
    _loadingTrack = true;
    _busy = true;
    _clearError();
    _currentIndex = index;
    _position = resumeAt ?? Duration.zero;
    // ⚠️ **不要无条件归零。** 2026-12-04 用户报「进度条改成往后闪了」——
    // 上一版把位置提前设对（`_position = resumeAt`）修掉了往前闪，
    // 但这一行仍然把 `_duration` 清成 0，界面那边是
    // `pos.clamp(0, dur > 0 ? dur : 1)`：dur=0 时上限变成 **1 毫秒**，
    // 位置被压到最左端；等 `_onDuration` 报回真时长，位置又从 1ms 弹回
    // 原来那一秒 —— 视觉上就是「先跳到开头，再一下窜回中间」。
    // 往前闪和往后闪是同一个根因的两种表现：**位置对，但时长空着**。
    //
    // 有新歌的已知时长就用它；没有（本地曲导入时没解析）就保留原值不清零，
    // 让界面上那根条的 max 至少不是 1。
    _duration = _tracks[index].duration ?? _duration;
    notifyListeners();
    // 记下落盘的「上次曲目」，供小组件播放键把 App 拉起来后续播。
    unawaited(_rememberTrack(_tracks[index]));
    // 失败时告诉用户「卡在哪一步」。不加这个的话，Windows 上各种失败都只显示
    // 一句「播放失败」，2026-12-07 就遇到过一次只报 `MissingPluginException(method
    // pause)`、完全看不出是谁在调 pause。
    var step = '解析音源';
    try {
      final track = _tracks[index];
      // 网络源要等首包和索引，给 30 秒；本地文件是本地 IO，12 秒还没打开
      // 就是真出问题了 —— 统一 30 秒会让本地失败时白等半分钟
      // （用户 2026-12-06 反馈：这段时间点哪首歌都不动，体验很差）。
      final loadTimeout = track.isServer
          ? _loadTimeout
          : const Duration(seconds: 12);
      // 切歌先把上一首的歌词清掉：不清的话在新歌词读完之前，界面上会挂着
      // 上一首的词，看起来像「歌词串了」。
      if (_lyricsTrackId != track.id) {
        _lyricsTrackId = track.id;
        _lyrics = Lyrics.empty;
        notifyListeners();
        unawaited(_loadLyrics(track));
      }
      final source = await _buildSource(track, gen: gen).timeout(
        loadTimeout,
        onTimeout: () => throw TimeoutException('解析音源超时（${loadTimeout.inSeconds} 秒）'),
      );
      // 2026-12-15：等待期间用户已切到别的歌 —— 这一轮作废，别拿旧音源去 setAudioSource。
      if (gen != _loadGen) return;
      // `useLazyPreparation: false` 不设 —— 默认行为就是"设源即开始缓冲"，
      // 我们要的就是立刻能听到，而不是等下一帧。
      //
      // ⚠️ 这个 await 是死锁的主要来源：`LockCachingAudioSource` 要等网络，
      // 服务器曲目在弱网下可能长时间不返回。必须设上限。
      step = '加载音源';
      await _player.setAudioSource(source).timeout(
        loadTimeout,
        onTimeout: () => throw TimeoutException(
            '加载音频超时（${loadTimeout.inSeconds} 秒），可能是网络问题或文件读不到'),
      );
      if (gen != _loadGen) return;
      step = '设置音量';
      await _player.setVolume(_volume);
      // ⚠️ 2026-12-03：**必须在 play() 之前 seek**，否则会先从头出声再跳，
      // 用户听到的是一瞬间的开头。先跳到位再播，第一声就是对的。
      if (resumeAt != null && resumeAt > Duration.zero) {
        step = '恢复播放位置';
        try {
          await _player.seek(resumeAt);
          _position = resumeAt;
        } catch (e) {
          // seek 失败不该让整首歌放不出来 —— 从头发也算有个结果。
          debugPrint('[Music] 恢复位置 seek 失败，从开头播: $e');
        }
      }
      // ⚠️⚠️ **绝对不能 await 这一句。** 这是 2026-11-30 真机抓日志挖出来的根因：
      //
      // just_audio 的 `play()` 文档原话（0.10.6，`just_audio.dart` 1068 行）：
      //   "The Future returned by this method completes when the playback
      //    **completes or is paused or stopped**."
      //
      // 也就是说 `await _player.play()` 要等**歌播完 / 暂停 / 停止**才返回。
      // 它下面的 `finally { _busy = false; }` 因此永远等不到 —— `_busy` 一直
      // 是 true，之后每一次切歌都被开头那句 `if (_busy) return` **静默吞掉**。
      //
      // 症状用户描述得很准：「初次启动点播放正常出声，然后切歌没反应，
      // 点一下暂停就好了」—— 暂停让这个 Future 完成，finally 才跑起来。
      //
      // 实测日志（2026-11-30 23:37）连刷 18 条
      // `[Music][WARN] 上一次加载还没结束（_busy=true）`，持续 10 秒，
      // 而 30 秒的 `_loadTimeout` **一次都没触发** —— 因为卡住的不是加载，
      // 是这一行。上一轮给 `setAudioSource` 加超时没修到根上。
      // 2026-12-15：设音量/seek 期间被接管也一样作废，别替新歌按 play。
      if (gen != _loadGen) return;
      step = '开始播放';
      // autoplay=false：只把音源和位置准备好、停在暂停态（切换引擎时原来就是暂停）。
      // 不 play 就不会自作主张出声，用户按播放时才继续。
      if (autoplay) {
        unawaited(_player.play().catchError((Object e) {
          _setPlaybackError(e, step: step);
        }));
      }

      // 封面：换歌后异步抠内嵌图，抠好了再刷一次通知。
      //
      // 为什么异步：读 ID3 要打开文件读几 KB~几 MB，同步会卡住起播。
      // 所以先进播放，图随后补 —— 用户感知是「先出声，封面稍后出现」，
      // 比「等封面读完了才有声音」好得多。
      unawaited(_loadArtwork(track));
      if (track.isServer) {
        // 播放一开始就 touch：LRU 按这个时间判断"最久没听"，不是下载时间。
        unawaited(_cache.touch(track));
        unawaited(_enforceCacheCap());
        // 整首下完才该打"已缓存"，所以延迟一段时间再扫一次 ——
        // LockCachingAudioSource 在后台悄悄下载，下完没有回调可挂。
        unawaited(_refreshCacheFlagsLater());
      }
    } catch (e) {
      // 2026-12-15：被新一次切歌接管的旧调用（含 just_audio 的「Loading interrupted」
      // 和迟到的 30 秒超时）—— 绝不能 stop / 报错，否则会把刚切过去的歌停掉。
      if (gen != _loadGen) {
        debugPrint('[Music] 旧的加载已被新切歌接管，丢弃：$e');
        return;
      }
      // 切歌失败：界面已经把新歌画出来了（`_currentIndex` 在上面就改了），
      // 播放器里却可能还挂着上一首的音源。只报错不收尾的话，按播放键放出来
      // 的是**旧歌** —— 「界面是新歌、响的是旧歌」，正是最难查的那种错误。
      //
      // 这里清掉音源：`stop()` 之后 `_player.audioSource` 会变 null，下次按播放
      // 走 `play()` 里「没有音源 → 重新加载当前曲目」那条分支，和界面对得上。
      await _stopInternal();
      _setPlaybackError(e, step: step);
    } finally {
      // 2026-12-15：只有最新一轮收尾；被接管的旧调用不碰 _busy / pending ——
      // 那些状态已经归新一轮所有，旧的复位会让新一轮加载中途被当成「空闲」。
      if (gen == _loadGen) {
        _loadingTrack = false;
        _busy = false;
        final pending = _pendingIndex;
        _pendingIndex = null;
        final handoff = _pendingHandoff;
        _pendingHandoff = null;
        notifyListeners();
        _syncNotification(force: true);
        // 等待期间用户点过别的歌：这一轮已经结束（成功/失败/超时），切过去。
        // 用户的点击优先于交棒 —— 人已经明确选了别的歌，不该被拉回原生那首。
        if (pending != null) {
          unawaited(_playIndex(pending));
        } else if (handoff != null) {
          unawaited(_applyHandoffIndex(handoff.index, handoff.position,
              autoplay: handoff.autoplay));
        }
      }
    }
  }

  /// engine=native 时切到第 [index] 首（2026-12-10）：先 engineSkipTo 按 trackId 在原生已持有的队列里
  /// seek（不重发队列）；没命中（播放器不在 / 不在队列里）才回退原路径 —— 重发整份队列 + 目标曲目，
  /// 复用 engineStart，原生侧 setQueue 会从这首的 0 秒起播。回退队列内容与 [switchEngine] 里那份同规则（全曲库本地曲目）。
  /// （2026-12-10 修正：原注释写「重发整份队列」是每次都走的路径，现在只是回退路径。）
  ///
  /// 先把 `_currentIndex` 设过去再等快照：否则沉浸页翻页提交后 build 看到「歌没变」，
  /// 会把 PageView 拽回原页，等快照到了又翻过去 —— 来回闪一下。快照到达后以快照为准。
  ///
  /// 2026-12-18（B 队列）：云歌也走同一条 `engineStart` + 整份队列；不再用 engineStartCloud 单曲入口。
  List<Map<String, Object?>> _nativeQueueTracks() {
    final out = <Map<String, Object?>>[];
    // 2026-12-27：按当前播放顺序（歌单 / 云端列表 / 本地文件夹；没设队列时才是整个曲库），
    // 不再固定用 _tracks —— 否则原生队列永远是「本地 + 云端」整库，歌单播到一半就跳走。
    for (final x in _effectiveOrder) {
      if (x.isServer) {
        // 已下载的云端曲目优先给本地 path：原生对 http 条目才走 SimpleCache，
        // 本地路径直接由 ExoPlayer 读盘，才不会「已下载却还在缓冲」。
        final localPath = _downloadedLocalPathOf(x);
        if (localPath != null) {
          out.add(<String, Object?>{
            'id': x.id,
            'path': localPath,
            // 保留云端身份：原生歌词 / 封面仍按 serverId 取，不因改走本地文件而丢。
            'serverId': x.serverId,
            'sha256': x.sha256,
            'title': x.title,
            'artist': x.artist,
          });
          continue;
        }
        if (x.serverId.isEmpty) continue;
        final url = MusicApiService.instance.absoluteStreamUrl(x);
        if (url.isEmpty) continue;
        out.add(<String, Object?>{
          'id': x.id,
          'serverId': x.serverId,
          'sha256': x.sha256,
          'url': url,
          'title': x.title,
          'artist': x.artist,
        });
      } else if (x.exists) {
        out.add(<String, Object?>{
          'id': x.id,
          'path': x.path,
          'title': x.title,
          'artist': x.artist,
        });
      }
    }
    return out;
  }

  /// [autoplay]（2026-12-26）：切引擎时原状态可能本来就是暂停，
  /// false = 只把音源准备好、停在暂停态，不要自己出声。
  Future<void> _playIndexOnEngine(int index, {bool autoplay = true}) async {
    final t = _tracks[index];
    if (!t.isServer && !t.exists) {
      // 别静默：点了没反应是最难查的形状。
      _error = '文件不存在：${t.path}';
      notifyListeners();
      return;
    }
    final dl = _resolveDownloadedPath(t);
    final localDownloadPath = dl.path;
    if (t.isServer &&
        localDownloadPath == null &&
        MusicApiService.instance.absoluteStreamUrl(t).isEmpty) {
      _error = '这首歌没有可播放的云端地址';
      notifyListeners();
      return;
    }
    _clearError();
    _currentIndex = index;
    _position = Duration.zero;
    _duration = t.duration ?? _duration;
    // 切到云歌即离开旧歌的播放态；成功等原生快照再置 true，失败（onEngineError）就停在 false。
    if (t.isServer) _playing = false;
    notifyListeners();
    unawaited(_rememberTrack(t));
    // 命中原生队列就只 seek，不重发；成败仍以快照为准（_onEngineSnapshot 按 trackKey 抄）。
    // 但已下载的云端曲目强制重发队列：旧队列里它可能还是云端 URL，必须重建成本地 path。
    // autoplay=false（切引擎时原来是暂停）：队内切歌会无条件 play()，不能用；必须整份重发。
    // 2026-12-27：`dl.stale`（本地文件刚发现丢失）时也不能走 engineSkipTo ——
    // 原生旧队列里这首还是本地 file URI，切过去只会再报一次「文件不存在」；
    // 直接整份重发队列，让这首按网络 URL 起播（第一次点击就自动回退网络）。
    // 2026-12-27：原生手里的队列必须和当前播放顺序（_effectiveOrder）一致才允许队内切歌。
    // 换了来源（云端列表 → 歌单、歌单 → 本地文件夹）时旧队列是另一条顺序，
    // 点同一首若走 engineSkipTo 会继续在旧队列里播，队列没换过来。
    final queue = _nativeQueueTracks();
    final queueIds = [for (final e in queue) e['id'] as String];
    final queueMatches =
        _nativeQueueIds != null && listEquals(_nativeQueueIds, queueIds);
    if (autoplay &&
        localDownloadPath == null &&
        !dl.stale &&
        queueMatches &&
        await MusicNotificationService.instance.engineSkipTo(t.id)) {
      return;
    }
    final ok = await MusicNotificationService.instance.engineStart(
      trackId: t.id,
      path: localDownloadPath ?? t.path,
      title: t.title,
      artist: t.artist,
      positionMs: 0,
      autoplay: autoplay,
      tracks: queue,
    );
    if (ok) _nativeQueueIds = queueIds;
    if (!ok) {
      _error = '切歌失败：原生播放引擎没有响应';
      notifyListeners();
    }
  }

  /// 服务推来的快照。三条件全满足才抄：engine=native、owner=NATIVE、trackKey 在曲库里。
  /// 只抄 index / 播放中 / 位置 / 时长 + notifyListeners，**绝不回写原生**。
  /// shuffle / repeatMode（2026-12-10 修正：原注释「只解析不应用（③ 再接）」已不成立）：
  /// 现在也抄 —— 小组件 / 通知栏改了原生的模式，App 界面要跟上；
  /// 唯独切引擎成功那一帧不抄，而是把 Dart 的模式推给原生（新建的 ExoPlayer 是默认值）。
  void _onEngineSnapshot(MusicEngineSnapshot s) {
    var justSwitched = false;
    debugPrint('[Music] 快照 owner=${s.owner} trackKey=${s.trackKey} '
        'isPlaying=${s.isPlaying} positionMs=${s.positionMs}');
    // ② 切引擎（2026-12-08）：dart → native 等待中才看这两条判据。
    // 成功只看 owner + trackKey，**不看 isPlaying**（暂停状态切引擎时它就是 false，加了永远等不到）。
    if (_engineSwitching && _engineSwitchFrom != null) {
      if (s.owner == 'NONE') {
        unawaited(_rollbackEngine('原生推了 owner=NONE'));
        return;
      }
      if (s.owner == 'NATIVE' && s.trackKey == _engineSwitchFrom!.trackId) {
        _finishEngineSwitch(null);
        // 用户的循环 / 随机以 Dart 为准推给原生，这一帧的默认值不抄（见方法注释）。
        justSwitched = true;
        unawaited(_forwardToEngine(kCmdRepeat, _repeatMode.name));
        unawaited(_forwardToEngine(kCmdShuffle, _shuffle));
      }
    }
    if (!_isNativeEngine || s.owner != 'NATIVE') return;
    // index 只当提示（③ 前恒为 -1），按 trackKey 反查。
    final idx = _tracks.indexWhere((t) => t.id == s.trackKey);
    if (idx < 0) {
      debugPrint('[Music][WARN] 快照的 trackKey 不在曲库里，不抄: ${s.trackKey}');
      return;
    }
    _currentIndex = idx;
    _playing = s.isPlaying;
    _position = Duration(milliseconds: s.positionMs);
    _nativeLyricIndex = s.lyricIndex;
    if (s.durationMs > 0) _duration = Duration(milliseconds: s.durationMs);
    if (!justSwitched) {
      _shuffle = s.shuffle;
      for (final m in MusicRepeatMode.values) {
        if (m.name == s.repeatMode) _repeatMode = m;
      }
    }
    notifyListeners();
    // 2026-12-11（收尾①）：native 模式下原先从不调 _loadArtwork，mini 条读的 _artworkBytes 一直是空的。
    // Dart 自己读文件（复用 ArtworkReader + compute），不让原生经 channel 回传字节：快照每次状态变化都推，
    // 带图会让每帧 Binder 负载变大。_loadArtwork 结尾只调 notifyListeners / _syncNotification（native 下直接 return），
    // 不写小组件，所以不会盖掉原生 pushArtFromNative 写好的封面。
    // _artworkLoadingFor 防止读图期间连续快照重复排队。
    final t = _tracks[idx];
    if (_artworkFor != t.id && _artworkLoadingFor != t.id) {
      _artworkLoadingFor = t.id;
      unawaited(() async {
        try {
          await _loadArtwork(t);
        } catch (e) {
          debugPrint('[Music] native 模式读封面失败: $e');
        } finally {
          if (_artworkLoadingFor == t.id) _artworkLoadingFor = null;
        }
      }());
    }
    // 2026-12-11（收尾②补齐）：native 下切歌走 _playIndexOnEngine，不经 _playIndex ——
    // 而 _loadLyrics 只有两个调用点（_restoreQueue 的冷启动恢复、_playIndex 的 Dart 切歌），
    // 两条都不经过。结果 _lyrics 一直是空、_currentLyricLine 也空，上面 syncLyricOnly
    // 写出去的就是空字符串 —— 歌词行永远不动。这里和 _loadArtwork 并列补一次。
    if (_lyricsTrackId != t.id) {
      _lyricsTrackId = t.id;
      _lyrics = Lyrics.empty;
      notifyListeners();
      unawaited(_loadLyrics(t));
    }
    if (_cacheFlagsTrackId != t.id) {
      _cacheFlagsTrackId = t.id;
      unawaited(_refreshCacheFlagsLater());
    }
    // 2026-12-11（收尾②）：native 下 just_audio 闲置，_onPosition 不会触发，歌词行 / 「词」按钮只能靠快照驱动。
    _syncWidget();
  }

  /// 原生交棒回 Dart（C1 阶段 1）：从原生停下的那一秒接着放。
  ///
  /// 按 [path] 认曲目；找不到就不放，只记日志 —— 宁可不响，也不能响错歌。
  /// ⚠️ 冷启动时 `resumeForWidget` 会先从 0 放出一瞬再跳到 [position]，
  /// 阶段 1 接受；彻底消掉要在开放前先问原生要位置（留到阶段 3）。
  Future<void> handleNativeHandoff(String path, Duration position) async {
    // engine=native 时原生才是出声的那一方，Dart 不该接着放（会两路声音）。只记 WARN（2026-12-08）。
    if (_isNativeEngine) {
      debugPrint('[Music][WARN] engine=native 时收到交棒，不接着放：$path');
      return;
    }
    // 2026-12-27：切回 Dart 的云端曲目由 Dart 自己重载（见 [_suppressNativeHandoff]）。
    // 这次交棒是异步迟到的，带着的又是本地文件路径，照它走会认到本地副本并自动播。
    if (_suppressNativeHandoff) {
      _suppressNativeHandoff = false;
      debugPrint('[Music] 切回 Dart 时云歌由 Dart 自己重载，忽略这次原生交棒：$path');
      return;
    }
    final idx = _tracks.indexWhere((t) => t.path == path);
    if (idx < 0) {
      debugPrint('[Music][WARN] 交棒的曲目在曲库里找不到，不接着放：$path');
      return;
    }
    debugPrint('[Music] 原生交棒：index=$idx pos=${position.inMilliseconds}ms busy=$_busy');
    final autoplay = _handoffAutoplay ?? true;
    _handoffAutoplay = null;
    if (_busy) {
      _pendingHandoff = (index: idx, position: position, autoplay: autoplay);
      return;
    }
    await _applyHandoffIndex(idx, position, autoplay: autoplay);
  }

  Future<void> _applyHandoffIndex(int idx, Duration position,
      {bool autoplay = true}) async {
    if (idx < 0 || idx >= _tracks.length) return;
    if (_currentIndex == idx && _player.audioSource != null) {
      await seek(position);
      // 暂停状态切回来就别自己出声（2026-12-26）。
      if (autoplay) await play();
    } else {
      await _playIndex(idx, resumeAt: position, autoplay: autoplay);
    }
  }

  /// 切播放引擎（② UI，2026-12-08）。返回 null = 成功或没动；非 null = 要提示用户的话。
  ///
  /// - dart → native：Dart 只 `_player.pause()`（**不 `_stopInternal`**：它会清 audioSource，
  ///   回滚切回来就得重载）→ 写模式 + 更新缓存 → engineStart，然后等快照
  ///   `owner == NATIVE && trackKey == 当前 id`；`owner == NONE` 或 3 秒超时判失败并回滚。
  /// - native → dart：写模式 + 更新缓存 → `_syncNotification(force: true)`，
  ///   原生在 updateState 里走现有 handoffToDart 交棒，不另加交接。
  Future<String?> switchEngine(String mode) async {
    if (isEngineSwitching || mode == _engineMode) return null;
    // 2026-12-27（审阅意见 #4）：上一次云歌切回留下的抑制标记可能还没被交棒回调消费
    // （stream 云歌 lastPath 为空时 onNativeHandoff 根本不会来，要等 3 秒兜底才清）。
    // 新一次切引擎前先复位，免得把这一次合法的本地曲目交棒误挡。
    _suppressNativeHandoff = false;
    final svc = MusicNotificationService.instance;
    if (mode == 'native') {
      final t = currentTrack;
      if (t == null) {
        return '当前没有可播放的歌曲';
      }
      if (!t.isServer && !t.exists) {
        return '当前歌曲的本地文件不存在，无法切到原生引擎';
      }
      final localDownloadPath = _downloadedLocalPathOf(t);
      if (t.isServer &&
          localDownloadPath == null &&
          MusicApiService.instance.absoluteStreamUrl(t).isEmpty) {
        return '这首歌没有可播放的云端地址';
      }
      final from = (trackId: t.id, position: _position, wasPlaying: _playing);
      final done = Completer<String?>();
      _engineSwitching = true;
      _engineSwitchFrom = from;
      _engineSwitchDone = done;
      notifyListeners();
      try {
        await _player.pause();
      } catch (e) {
        debugPrint('[Music] 切引擎前暂停失败: $e');
      }
      await svc.setEngineMode('native');
      _engineMode = 'native';
      // 2026-12-19：native 服务一接手就要用歌词设置 / 本地歌词路径；先把镜像写进去。
      await DesktopLyricsService.instance.syncNativeSettings(_settings.settings);
      await _pushNativeLyricPaths();
      // native 下 _updatePositionSaveTimer 只 cancel、不重启（源头停调）。
      _updatePositionSaveTimer();
      _engineSwitchTimer = Timer(const Duration(seconds: 3),
          () => unawaited(_rollbackEngine('3 秒内没等到 owner=NATIVE')));
      // ③-B：队列 = 当前播放顺序（`_effectiveOrder`：点歌单就是歌单、点云端列表就是云端、
      // 点本地文件夹就是那个文件夹；没设过队列才回落到整个曲库），与 Dart「下一首」语义一致。
      // 2026-12-18（B 队列）：云端歌也进队列（带 serverId/sha256/url）；本地文件已不在的仍跳过。
      // 2026-12-27：原先是「整个曲库（_tracks 全局顺序）」，歌单播到一半会自动跳到曲库下一首
      // （用户报「点我喜欢的歌单播着播着跳其他队列」）；改成按 _effectiveOrder 后不再跳。
      final queue = _nativeQueueTracks();
      final queueIds = [for (final e in queue) e['id'] as String];
      final ok = await svc.engineStart(
        trackId: t.id,
        path: localDownloadPath ?? t.path,
        title: t.title,
        artist: t.artist,
        positionMs: from.position.inMilliseconds,
        autoplay: from.wasPlaying,
        tracks: queue,
      );
      if (ok) _nativeQueueIds = queueIds;
      if (!ok) unawaited(_rollbackEngine('engineStart 调用失败'));
      return done.future;
    }
    final beforeTrack = currentTrack;
    final beforeIndex = _currentIndex;
    final beforePos = _position;
    // 切引擎前是不是在播 —— 决定切回 Dart 后要不要接着出声（2026-12-26）。
    final beforePlaying = _playing;
    // 云端曲目由下面 Dart 自己按索引重载，这一次的原生交棒要整个挡掉（2026-12-27，见 [_suppressNativeHandoff]）。
    final reloadCloudByDart = beforeTrack?.isServer == true && beforeIndex >= 0;
    _engineSwitching = true;
    notifyListeners();
    await svc.setEngineMode('dart');
    _engineMode = 'dart';
    // 原生交棒回来时按这个意图走：暂停就停在暂停，不要自己播。
    _handoffAutoplay = beforePlaying;
    if (reloadCloudByDart) {
      // ⚠️ 2026-12-27：原先在下面云歌分支里把 `_handoffAutoplay` 立刻置 null，但
      // `_syncNotification(force: true)` 的响应（交棒回调）是异步回来的 —— 回调到达时
      // 读到 null 就按默认 true 自动播了（用户报「暂停着拨开关切回 Dart 又自己出声」）。
      // 云歌由 Dart 自己重载，这段窗口里的交棒直接忽略。
      _suppressNativeHandoff = true;
      _handoffAutoplay = null;
    }
    // 这一次 updateState 在原生侧走 handoffToDart（owner=NATIVE → 停原生、回位置），
    // 交棒结果经 onNativeHandoff 回到 handleNativeHandoff。
    _syncNotification(force: true);
    // 兜底：交棒帧没来（例如原生原本就不是 owner=NATIVE）时别把这个意图留到下一次不相干的交棒上。
    Timer(const Duration(seconds: 3), () {
      if (!_disposed && !_engineSwitching) {
        _handoffAutoplay = null;
        _suppressNativeHandoff = false;
      }
    });
    _engineSwitching = false;
    notifyListeners();
    if (reloadCloudByDart) {
      // 2026-12-18（B 切片）：云歌没有本地 path，原生交棒带回来的 handoffPath 是空串，
      // handleNativeHandoff 按路径找不到它。这里改由 Dart 自己从记录的位置重新加载这首
      // （Dart 引擎走它原来的云端缓存源），否则切回 Dart 后歌就停了。
      // 2026-12-26：这条分支自己加载完就直接播，同样要遵守「原来是不是在放」。
      await _playIndex(beforeIndex, resumeAt: beforePos, autoplay: beforePlaying);
    }
    return null;
  }

  /// dart → native 成功（或回滚完）时收尾。
  void _finishEngineSwitch(String? message) {
    _engineSwitchTimer?.cancel();
    _engineSwitchTimer = null;
    _engineSwitching = false;
    _engineSwitchFrom = null;
    final done = _engineSwitchDone;
    _engineSwitchDone = null;
    if (done != null && !done.isCompleted) done.complete(message);
    notifyListeners();
  }

  /// 原生引擎启动失败 → 切回 dart，从记下的位置接着播。
  ///
  /// **幂等**：第一行的守卫 + 一进来就清掉 [_engineSwitching]，超时和 NONE 前后脚到也只跑一次。
  /// 先给原生发一次停止：万一它其实已经起来了，不能留两路声音（播放器不在时这条是安全的空操作）。
  Future<void> _rollbackEngine(String reason) async {
    if (!_engineSwitching || _engineSwitchFrom == null || _disposed) return;
    final from = _engineSwitchFrom!;
    final done = _engineSwitchDone;
    _engineSwitchTimer?.cancel();
    _engineSwitchTimer = null;
    _engineSwitching = false;
    _engineSwitchFrom = null;
    _engineSwitchDone = null;
    _engineRollingBack = true;
    notifyListeners();
    debugPrint('[Music][WARN] 原生引擎启动失败（$reason），切回 Dart');
    try {
      final svc = MusicNotificationService.instance;
      await svc.engineCommand(kCmdStop);
      await svc.setEngineMode('dart');
      _engineMode = 'dart';
      _syncNotification(force: true);
      final idx = _tracks.indexWhere((t) => t.id == from.trackId);
      if (idx >= 0) {
        if (from.wasPlaying) {
          await _applyHandoffIndex(idx, from.position);
        } else if (_player.audioSource != null) {
          await seek(from.position);
        }
      }
    } finally {
      _engineRollingBack = false;
      notifyListeners();
      if (done != null && !done.isCompleted) {
        done.complete('原生引擎启动失败，已切回 Dart');
      }
    }
  }

  Future<void> _stopInternal() async {
    try {
      await _player.stop();
    } catch (e) {
      debugPrint('[Music] stop failed: $e');
    }
  }

  // ------------------------------------------------------------------ 歌词

  /// 读当前曲目的歌词。**只在切歌 / 手动导入 / 手动删除时调**。
  Future<void> _loadLyrics(MusicTrack track) async {
    _lyricsLoading = true;
    notifyListeners();
    try {
      final userId = _settings.settings.loginAccount.trim();
      final sid = _settings.settings.clientSessionId.trim();
      final loaded = await LyricsService.instance.loadFor(
        track,
        // hasLyrics 随列表回来；false 时 LyricsService 不会发请求。
        serverHasLyrics: track.isServer &&
            MusicApiService.instance.serverHasLyrics(track.serverId),
        fetchServer: (!track.isServer || userId.isEmpty || sid.isEmpty)
            ? null
            : () => MusicApiService.instance.getLyrics(
                  userId: userId,
                  clientSessionId: sid,
                  serverId: track.serverId,
                ),
        pickedLocalPath: track.isServer
            ? null
            : MusicLibraryService.instance.lyricPathFor(track.id),
        onPickedPathMissing: () {
          unawaited(MusicLibraryService.instance.removeLyricPath(track.id).then((_) {
            return _pushNativeLyricPaths();
          }));
        },
      );
      // 读的过程中用户可能又切歌了 —— 过期结果不能盖掉新的。
      if (_lyricsTrackId != track.id) return;
      _lyrics = loaded;
    } catch (e) {
      debugPrint('[Music] 歌词读取失败: $e');
      if (_lyricsTrackId == track.id) _lyrics = Lyrics.empty;
    } finally {
      if (_lyricsTrackId == track.id) {
        _lyricsLoading = false;
        notifyListeners();
        // 2026-12-19：native 模式下歌词显示由服务算；Dart 刚拉到 / 更新完同一份歌词后，
        // 让服务重读一次缓存（上传 / 删除 / 手动导入都经这条链）。
        if (_isNativeEngine) {
          unawaited(DesktopLyricsService.instance.reloadNativeLyrics());
        }
      }
    }
  }

  /// 重新读一遍当前曲目的歌词（手动放好 `.lrc` 之后用）。
  Future<void> reloadLyrics() async {
    final track = currentTrack;
    if (track == null) return;
    await _loadLyrics(track);
  }

  /// 立刻按当前播放位置把桌面歌词推一次。
  ///
  /// 用在「用户刚从系统设置页开完悬浮窗权限、切回 App」那一刻：那时 position
  /// 没变，`_onPosition` 不会被触发，浮窗就一直不出现。服务内部有判重，
  /// 同一句重复调是安全的。
  Future<void> pushDesktopLyricsNow() async {
    if (_isNativeEngine) {
      // 2026-12-19：native 模式下浮窗由服务画；重新同步设置并让服务按当前位置刷新。
      await DesktopLyricsService.instance.syncNativeSettings(_settings.settings);
      await DesktopLyricsService.instance.reloadNativeLyrics();
      return;
    }
    await DesktopLyricsService.instance.sync(
      lyrics: _lyrics,
      position: _position,
      settings: _settings.settings,
    );
  }

  /// 让用户挑一个 `.lrc` 并导入给当前曲目。
  ///
  /// 返回导入后的行数；用户取消返回 null，导入失败返回 -1。
  Future<int?> importLyrics() async {
    final track = currentTrack;
    if (track == null) return null;
    final picked = await MusicApiService.instance.pickLyricFiles();
    if (picked.isEmpty) return null;
    final lyrics =
        await LyricsService.instance.importFor(track, picked.first.path!);
    if (lyrics == null) {
      _setPlaybackError('歌词导入失败（文件可能不可读）');
      return -1;
    }
    if (_lyricsTrackId == track.id) {
      _lyrics = lyrics;
      notifyListeners();
    }
    if (_isNativeEngine) {
      unawaited(DesktopLyricsService.instance.reloadNativeLyrics());
    }
    return lyrics.length;
  }

  /// 挑一个 `.lrc` 并做严格 UTF-8 检查。返回 (路径, 文本, 提示)：
  /// 用户取消三者全 null；读坏了只有提示。
  Future<({String? path, String? lrc, String? message})> _pickLrc() async {
    final picked = await MusicApiService.instance.pickLyricFiles();
    if (picked.isEmpty) return (path: null, lrc: null, message: null);
    final path = picked.first.path;
    if (path == null || path.isEmpty) {
      return (path: null, lrc: null, message: '读不到所选文件的路径');
    }
    try {
      final bytes = await File(path).readAsBytes();
      if (bytes.length > 256 * 1024) {
        // 和服务端 256 KB 上限一致；本地也拦，防误选大文件。
        return (path: null, lrc: null, message: '歌词文件过大（超过 256 KB）');
      }
      final lrc = await LyricsService.instance.decodeLrcBytes(bytes);
      return (path: path, lrc: lrc, message: null);
    } on LyricsEncodingException catch (e) {
      return (path: null, lrc: null, message: e.message);
    } catch (e) {
      return (path: null, lrc: null, message: '读取歌词文件失败：$e');
    }
  }

  /// 「上传歌词文件」：**存服务器**（跟曲目同一行，换设备还在）。
  ///
  /// 返回给界面显示的提示；用户取消返回 null。
  /// 本地曲目直接返回「不适用」提示、不发请求 —— 那不是失败，是本来就不可能
  /// （服务端同样会 404，防有人绕过客户端直接调接口）。
  Future<String?> uploadLyricsFor(MusicTrack track) async {
    if (!track.isServer) return '这首歌不在服务器上，无法上传歌词';
    final userId = _settings.settings.loginAccount.trim();
    final sid = _settings.settings.clientSessionId.trim();
    if (userId.isEmpty || sid.isEmpty) return '需要先登录才能上传歌词';
    final picked = await _pickLrc();
    if (picked.lrc == null) return picked.message;
    try {
      await MusicApiService.instance.putLyrics(
        userId: userId,
        clientSessionId: sid,
        serverId: track.serverId,
        lrc: picked.lrc!,
      );
    } catch (e) {
      return '上传歌词失败：${e.toString().replaceFirst('Exception: ', '')}';
    }
    await LyricsService.instance.writeServerCache(track, picked.lrc!);
    if (_lyricsTrackId == track.id) await _loadLyrics(track);
    return '已上传到服务器（换设备也能看到）';
  }

  /// 「选择本地歌词文件」：**只在这台设备生效，不上传**。
  ///
  /// 云端曲目：写进本地缓存；本地曲目：记住路径（设备级），下次直接读。
  Future<String?> useLocalLyricsFor(MusicTrack track) async {
    final picked = await _pickLrc();
    if (picked.lrc == null) return picked.message;
    if (track.isServer) {
      final ok =
          await LyricsService.instance.writeServerCache(track, picked.lrc!);
      if (!ok) return '写入本地歌词缓存失败';
    } else {
      await MusicLibraryService.instance.setLyricPath(track.id, picked.path!);
      await _pushNativeLyricPaths();
    }
    if (_lyricsTrackId == track.id) await _loadLyrics(track);
    return '已在这个设备上使用（未上传到服务器）';
  }

  /// 删掉当前曲目的歌词。
  ///
  /// 云端曲目要连**服务器那一份**一起删（2026-12-15 修 #90 遗留㈡）：只删本地缓存的话，
  /// 下一次拉列表 `hasLyrics` 仍是 true，一刷新 / 换设备歌词就又被拉回来 ——
  /// 用户以为删了，其实只删掉了这台机器上的一份。
  ///
  /// 服务器删失败就整件事算失败（本地也不动），不制造「本地没了、云端还在」的半截状态：
  /// 那种状态下次刷新会自动「恢复」歌词，比直接报错更难理解。
  Future<bool> removeLyrics() async {
    final track = currentTrack;
    if (track == null) return false;
    if (track.isServer && track.serverId.isNotEmpty) {
      final userId = _settings.settings.loginAccount.trim();
      final sid = _settings.settings.clientSessionId.trim();
      if (userId.isEmpty || sid.isEmpty) {
        _error = '还没登录，删不掉服务器上的歌词';
        notifyListeners();
        return false;
      }
      try {
        await MusicApiService.instance.deleteLyrics(
          userId: userId,
          clientSessionId: sid,
          serverId: track.serverId,
        );
      } catch (e) {
        _error = '删除服务器上的歌词失败：${e.toString().replaceFirst('Exception: ', '')}';
        debugPrint('[Music] deleteLyrics 失败 ${track.serverId}: $e');
        notifyListeners();
        return false;
      }
    }
    // 服务端那份已经删掉（或无云端责任）才动本地：这里的 _error 清空是给界面提示用的，
    // 免得删本地失败时把上一次无关的报错当成原因念出来。
    _error = null;
    final ok = await LyricsService.instance.removeFor(track);
    if (ok && _lyricsTrackId == track.id) {
      _lyrics = Lyrics.empty;
      notifyListeners();
      if (_isNativeEngine) {
        unawaited(DesktopLyricsService.instance.reloadNativeLyrics());
      }
    }
    return ok;
  }

  /// 隔一会儿扫一次缓存目录。
  ///
  /// `LockCachingAudioSource` 下完一整首**不会通知任何人**（`downloadProgressStream`
  /// 只在边下边播时有事件），所以"已缓存"这个标记只能靠事后扫盘。
  /// 延迟取 5 秒：一首普通码率的歌几秒内下完，扫太早会看到 `.part`。
  Future<void> _refreshCacheFlagsLater() async {
    await Future<void>.delayed(const Duration(seconds: 5));
    await refreshCacheFlags();
  }

  /// 把当前状态推给桌面小组件。
  ///
  /// ⚠️ 2026-12-04：抽出来是因为**漏过一处**。冷启动时 `AudioPlayer` 一建好
  /// 就吐 idle 状态，`_onPlayerState` 里会 sync 一次 —— 而那一刻
  /// `_restoreLastTrack()` 还没跑，`currentTrack` 是 null，于是
  /// `music_has_track=false` 被写进小组件。等曲目恢复之后只调了
  /// `notifyListeners()` / `_syncNotification()`，**小组件没人再管** →
  /// 用户看到的正是「强制停止再打开，返回桌面小组件变成没有正在播放」。
  /// （通知栏没事，因为它有 `_syncNotification` 兜着。）
  ///
  /// 所有需要让小组件跟上的时机都该走这里，别再各写一份参数列表。
  void _syncWidget() {
    // 2026-12-11：引擎模式还没读出来时不许按默认 'dart' 写小组件（冷启动第一帧 idle 走的是同步路径）。
    if (!_engineModeLoaded) return;
    // 2026-12-11（现象 B / C）：engine=native 时小组件归原生写（LxNativePlayer.publish /
    // loadArtwork）。Dart 这时的 _playing 来自闲置的 just_audio、封面缓存也是空的，
    // 照写会把原生刚写好的「在播 / 循环 / 随机 / 封面」盖回旧值 —— 冷启动那句 _syncWidget() 就是这么盖掉的。
    // 2026-12-19：native 模式下小组件的歌词行和「词」按钮也已归原生
    // NativeLyricsController 写（见 pushLyricsFromNative）。Dart 再写会抢同一个键，
    // 所以这里整个 return —— 原来那两键靠 Dart syncLyricOnly 的时代结束了。
    if (_isNativeEngine) return;
    unawaited(MusicWidgetService.instance.sync(
      track: currentTrack,
      isPlaying: _playing,
      position: _position,
      duration: _duration,
      artwork: _artworkBytes,
      lyric: _settings.settings.musicWidgetLyric ? _currentLyricLine : '',
      shuffle: _shuffle,
      repeatMode: _repeatMode.name,
      lyricsOn: _settings.settings.desktopLyricsEnabled,
    ));
  }

  void _onPlayerState(PlayerState state) {
    final wasPlaying = _playing;
    _playing = state.playing;
    _processing = state.processingState;
    // 播放中 → 暂停（含"播完了"、"被系统抢焦点"）时，把进度和状态立刻落一次盘。
    //
    // 用户 2026-12-02：「滑掉通知栏也会清空播放，变为没有正在播放的歌曲，
    // 和上个问题一样。停止后无法播放，无进度保存」——
    // 这里就是给「状态一变就没了」兜底：只要从"在播"变成"不播"，
    // 磁盘上就有一份「哪首、第几秒」，冷启动能原样摆回来。
    if (wasPlaying && !state.playing) {
      unawaited(_saveProgress(_position, force: true));
      _reportPositionToNative();
    }
    // 曲目变了也要重建：换音源时 `playing` 可能一直是 true，只看播放状态会漏掉切歌。
    final trackId = currentTrack?.id;
    if (wasPlaying != state.playing || trackId != _positionSaveTrackId) {
      _positionSaveTrackId = trackId;
      _updatePositionSaveTimer();
    }
    notifyListeners();
    _syncNotification();
    // 统一走 `_syncWidget`。这里原来内联了一份参数列表 —— 和 `_onPosition`
    // 那份是两处拷贝，改一处忘一处就是「小组件不动」的来源。
    _syncWidget();
    if (state.processingState == ProcessingState.completed) {
      unawaited(_onCompleted());
    }
    if (state.processingState == ProcessingState.ready && !state.playing) {
      // 进入 ready 但没在播：可能是加载完就停（下面 _playIndex 里已 play，一般不会）
      // 也可能是被系统抢了焦点。不需要额外动作，只是让通知同步一次状态。
    }
  }

  void _onPosition(Duration value) {
    _position = value;
    notifyListeners();
    // 进度落盘（节流 4 秒）。滑掉通知栏 / 被系统杀进程都能恢复到这里。
    unawaited(_saveProgress(value));
    // 桌面歌词只在「换行」时才真的过通道（服务内部判重），所以这里每帧调
    // 是安全的、也是必要的 —— 不能靠定时器猜，那样暂停时它还在跳。
    unawaited(DesktopLyricsService.instance.sync(
      lyrics: _lyrics,
      position: value,
      settings: _settings.settings,
    ));
    // 小组件只写入秒级位置，不每帧写 SharedPreferences。
    //
    // 小组件上的歌词是**另一回事**：它由用户 2026-11-30 要的「桌面小组件加
    // 显示歌词按钮」控制，跟通知栏无关（通知栏不放歌词，太挤）。
    _syncWidget();
  }

  void _onDuration(Duration? value) {
    if (value == null) return;
    _duration = value;
    notifyListeners();
    _syncNotification(force: true);
    // 顺手把「真实时长」记回曲库。
    //
    // 为什么需要：导入本地文件时没去解析时长（那要给每个文件开一次解码器，
    // 几百首会很慢），所以落盘的是 `durationMs: 0`，读回来 `duration == null`。
    // 于是 2026-12-02 那个「冷启动恢复上次曲目后显示 00:00 / 00:00」——
    // 不是恢复逻辑没跑，是**曲库里根本没有时长可读**。
    //
    // 这里等播放器真的报出时长（那时已经解码过了），补写一次；
    // 之后冷启动就能直接读到，不用再等一次播放。
    unawaited(_persistDuration(_currentIndex, value));
  }

  /// 把 [duration] 补写到第 [index] 首的曲库记录里（只写本地曲，服务器曲由列表带）。
  ///
  /// 静默失败是安全的：写不进去只是下次还得等播放才知道时长，不影响播放本身。
  Future<void> _persistDuration(int index, Duration duration) async {
    if (index < 0 || index >= _tracks.length) return;
    if (duration <= Duration.zero) return;
    final track = _tracks[index];
    if (track.duration == duration) return; // 没变就别写盘
    if (track.serverId.isNotEmpty) return;  // 服务器曲目时长由服务端列表负责
    try {
      final updated = track.copyWith(duration: duration);
      final locals = _tracks.where((t) => t.serverId.isEmpty).toList();
      final pos = locals.indexWhere((t) => t.id == track.id);
      if (pos < 0) return;
      locals[pos] = updated;
      await _library.saveLocalTracks(locals);
      // 内存里的那份也换掉，否则本次会话里再切回来还是旧的。
      _tracks[index] = updated;
    } catch (e) {
      debugPrint('[Music] 补写时长失败: $e');
    }
  }

  Future<void> _onCompleted() async {
    if (_handlingCompletion) return;
    _handlingCompletion = true;
    try {
      switch (_repeatMode) {
        case MusicRepeatMode.one:
          await _player.seek(Duration.zero);
          // ⚠️ 同样不能 await。这里卡住的话 `_handlingCompletion` 会一直是
          // true（它在 finally 里复位），单曲循环从此彻底失效 ——
          // 而且症状会是「播完一遍就再也不循环」，很容易被当成 repeat 模式没实现。
          unawaited(_player.play().catchError((Object e) {
            _setPlaybackError(e);
          }));
        case MusicRepeatMode.off:
          // ⚠️ 判据必须是「在**当前播放顺序**里是不是最后一个」，不能再用
          // `_currentIndex >= _tracks.length - 1` —— 有队列时那等于拿
          // "整个曲库的最后一首"来判断"这个文件夹的最后一首"，
          // 表现成：在文件夹里播到最后一首，还会跳到别的文件夹去。
          final order = _effectiveOrder;
          final pos = order.indexWhere((t) => t.id == currentTrack?.id);
          final isLast =
              pos < 0 ? order.length <= 1 : pos >= order.length - 1;
          if (isLast) {
            _position = _duration;
            notifyListeners();
            _syncNotification();
            return;
          }
          await next();
        case MusicRepeatMode.all:
          await next();
      }
    } catch (e) {
      debugPrint('[Music] 播完切下一首失败: $e');
    } finally {
      // 留一小段间隔：否则 completed 事件和紧接着的 ready 会在同一毫秒内
      // 把 _handlingCompletion 重置成 false，循环播放就变成连跳两首。
      await Future<void>.delayed(const Duration(milliseconds: 300));
      _handlingCompletion = false;
    }
  }

  int _nextShuffleIndex() {
    if (_tracks.length < 2) return _currentIndex;
    var next = _currentIndex;
    final random = Random();
    while (next == _currentIndex) {
      next = random.nextInt(_tracks.length);
    }
    return next;
  }

  // --------------------------------------------------------- 通知栏 / 设置

  void _handleNotificationCommand(String command, Object? arg) {
    // 值域见 `music_notification_service.dart` 的 [kMusicCommands]。
    // 用常量而不是字面量：两边漂了会被 `test/music_command_test.dart` 抓到。
    switch (command) {
      case kCmdToggle:
        unawaited(togglePlayPause());
      case kCmdPlay:
        unawaited(play());
      case kCmdPause:
        unawaited(pause());
      case kCmdNext:
        unawaited(next());
      case kCmdPrevious:
        unawaited(previous());
      case kCmdStop:
        unawaited(stopPlayback());
      case kCmdToggleDesktopLyrics:
        // 通知栏那颗「词」按钮：开关**桌面歌词浮窗**。
        //
        // ⚠️ 不是「通知栏显示歌词」—— 用户 2026-11-30 明确说通知栏别放歌词（太挤），
        // 「词」是控制桌面上那个浮窗的。
        unawaited(toggleDesktopLyrics());
      case kCmdRepeat:
        // 桌面小组件的「循环」按钮：全部循环 → 单曲循环 → 不循环。
        cycleRepeatMode();
      case kCmdShuffle:
        // 桌面小组件的「随机」按钮。
        toggleShuffle();
      case kCmdSeek:
        if (arg is num) {
          unawaited(seek(Duration(milliseconds: arg.toInt())));
        }
      default:
        // ⚠️ 这里原本只是一行 debugPrint。真出现「按了没反应」时，
        // 一行 debugPrint 淹没在日志里基本等于没有 —— 加个显眼前缀，
        // 而且 `main()` 已把 debugPrint 桥接进 AppLogger，所以日志页里也看得到。
        //
        // （不 import AppLogger：它定义在 log_console_screen.dart 里，
        //   让 provider 反向依赖一个 screen 会造成语义倒挂。桥接已经在 main 做了。）
        debugPrint('[Music][WARN] 未知的通知命令 "$command"'
            '（原生加了命令但 Dart 没接？请看 kMusicCommands）');
    }
  }

  /// 切换桌面歌词浮窗（通知栏那颗「词」按钮、以及小组件的「词」按钮都走这里）。
  ///
  /// ## 没有悬浮窗权限时怎么办
  ///
  /// 通知栏/小组件按钮触发时**没有 Activity context**，弹不出系统授权页。
  /// 所以这里不尝试申请，而是：
  /// - 仍然把开关打开（用户明确点了，意图清楚）
  /// - 但浮窗显示不出来时给一条**明确错误**，告诉他去设置里给权限
  ///
  /// 不给错误的话就是「点了没反应」，正是最难查的形状。
  Future<void> toggleDesktopLyrics() async {
    final next = !_settings.settings.desktopLyricsEnabled;
    _settings.setDesktopLyricsEnabled(next);
    if (!next) {
      if (_isNativeEngine) {
        await DesktopLyricsService.instance.syncNativeSettings(_settings.settings);
      } else {
        await DesktopLyricsService.instance.hide();
      }
      _syncNotification(force: true);
      return;
    }
    // 要打开：先确认权限在不在。
    //
    // 用 `refreshAvailability()` 而不是 `ensurePermission()` —— 后者会**跳系统设置页**，
    // 那需要 Activity context，而且用户只是点了通知栏一颗按钮，
    // 突然被弹去系统设置会很突兀。这里只查，不申请。
    final ok = await DesktopLyricsService.instance.refreshAvailability();
    if (!ok) {
      _error = '桌面歌词需要「显示在其他应用上层」权限，请到 设置 → 音乐 里打开';
      notifyListeners();
      return;
    }
    if (_isNativeEngine) {
      await DesktopLyricsService.instance.syncNativeSettings(_settings.settings);
      await DesktopLyricsService.instance.reloadNativeLyrics();
    } else {
      await DesktopLyricsService.instance.applyStyle(_settings.settings);
      await DesktopLyricsService.instance.sync(
        lyrics: _lyrics,
        position: _position,
        settings: _settings.settings,
      );
    }
    _syncNotification(force: true);
  }

  /// 把当前状态推给通知栏。
  ///
  /// 位置**不进指纹**（`MusicNotificationService.sync` 里做的），所以这里
  /// 在每次状态变化/换歌/拖进度时调用是安全的 —— 不会变成每秒一次跨平台调用。
  void _syncNotification({bool force = false}) {
    if (!MusicNotificationService.instance.available) return;
    // 源头停调（2026-12-08）：engine=native 时通知归原生服务，原生本来就拒收 updateState；
    // 在这里 return，省掉每次一趟白跑的 channel 往返和那条「拒绝写显示字段」日志。
    if (_isNativeEngine) return;
    final track = currentTrack;
    final s = _settings.settings;
    // 只给原生传 Android 本地曲目的真实路径；云端曲目 / 其它平台一律 null。
    final nativePath = (Platform.isAndroid &&
            track != null &&
            !track.isServer &&
            track.path.trim().isNotEmpty)
        ? track.path
        : null;
    unawaited(MusicNotificationService.instance.sync(
      hasTrack: track != null,
      title: track?.title ?? '',
      artist: track?.artist ?? '',
      isPlaying: _playing,
      durationMs: _duration.inMilliseconds,
      positionMs: _position.inMilliseconds,
      // 封面只在**开了开关且真拿到图**时才传。传空会让 kotlin 侧白解码一次。
      artwork: s.musicNotificationArtwork ? _artworkBytes : null,
      path: nativePath,
      // 与 path 同规则：只有 Android 本地曲目才带，原生快照的 trackKey 就是它。
      trackId: nativePath != null ? track?.id : null,
      forceSync: force,
    ));
    // 「词」按钮的开关状态 —— 只影响那颗按钮的图标，不影响正文。
    unawaited(MusicNotificationService.instance
        .setDesktopLyricsOn(s.desktopLyricsEnabled));
  }

  /// 当前这一句歌词（小组件用）。歌词没加载时是空串。
  String get _currentLyricLine {
    if (_lyrics.isEmpty) return '';
    final idx = activeLyricIndex(_lyrics, _position);
    if (idx < 0) return '';
    return _lyrics.lines[idx].text;
  }

  /// 当前曲目的专辑封面字节（缩略图级）。null = 没有封面。
  ///
  /// ⚠️ 只在换歌时重算一次并缓存 —— 从音频文件里抠内嵌图要读整个文件，
  /// 每帧算一次会让主线程直接卡死。`_artworkFor` 记的是这条缓存属于哪首歌。
  Uint8List? get _artworkBytes {
    final track = currentTrack;
    if (track == null) return null;
    if (_artworkFor == track.id) return _artworkCache;
    return null; // 还没提取好，先不传
  }

  /// 给界面用的封面（公开版）。
  ///
  /// 和 [_artworkBytes] 是同一份数据，但**不受 `musicNotificationArtwork`
  /// 开关影响** —— 那个开关管的是「通知栏要不要显示封面」，
  /// 而 App 内的播放器界面本来就该显示封面。
  ///
  /// 2026-12-14：云端曲目在 provider 还没取到时，退回 [MusicCoverCache] 的内存缓存
  /// （键是 serverId，同一首永远同一张，不会串图）。这样沉浸页取到图后，
  /// 迷你条 / 飞行封面在下一帧就能拿到同一张。
  Uint8List? get artwork {
    final own = _artworkBytes;
    if (own != null) return own;
    final t = currentTrack;
    if (t == null || !t.isServer || t.serverId.isEmpty) return null;
    return MusicCoverCache.instance.peek(t.serverId);
  }

  /// 曲目按文件夹分组。key = 文件夹名，value = 那个文件夹里的曲目。
  ///
  /// 用户 2026-11-30：「lg 是展示文件夹，交互也不错，所以我才想借鉴一下」。
  ///
  /// 用 `LinkedHashMap` 的插入序（Dart 的 Map 字面量天然保序）——
  /// 按曲库里的先后分组，不会每次重建都跳来跳去。
  Map<String, List<MusicTrack>> get tracksByFolder =>
      groupTracksByFolder(_tracks);

  /// 分组逻辑的纯函数版（可测）。
  ///
  /// 抽出来是为了能直接测分组规则 —— 这些规则用户一眼就能看出对不对
  /// （文件夹列表错乱是最显眼的那类问题），但原来的实现内联在 getter 里，
  /// 只能靠"跑起来看看"。
  ///
  /// ## 三条规则（都有测试）
  ///
  /// 1. `folderName` 为空的（歌直接放在根目录）归到 [othersLabel]。
  /// 2. 服务器曲目归到 `MusicTrack.serverFolderLabel`（「服务器曲库」）。
  ///    —— 这条由 `MusicTrack.folderName` 自己保证，这里只透传。
  /// 3. **不同父目录下的同名文件夹会合并成一个条目。**
  ///
  /// ⚠️ 第 3 条是**已知取舍，不是 bug**：`MusicTrack.folderName` 只取最后一级
  /// 目录名（完整路径又长又含用户名，显示在列表里没意义）。所以
  /// `/music/周杰伦/a.mp3` 和 `/backup/周杰伦/b.mp3` 会合并成一组「周杰伦」。
  ///
  /// 要区分得改成「相对路径分组」，但那会让列表标题变成
  /// `周杰伦 (music)` 这种 —— 比偶尔合并更难看。等真有人报"两个同名文件夹
  /// 混在一起"再说。
  @visibleForTesting
  static Map<String, List<MusicTrack>> groupTracksByFolder(
    List<MusicTrack> tracks, {
    String othersLabel = '其他',
  }) {
    final grouped = <String, List<MusicTrack>>{};
    for (final t in tracks) {
      final key = t.folderName.isEmpty ? othersLabel : t.folderName;
      (grouped[key] ??= <MusicTrack>[]).add(t);
    }
    return grouped;
  }

  Uint8List? _artworkCache;
  String? _artworkFor;
  // 2026-12-11：native 模式下正在读哪首的封面（见 _onEngineSnapshot），防重复排队。
  String? _artworkLoadingFor;

  /// 抠当前曲目的内嵌封面。抠到就刷新一次通知。
  ///
  /// ⚠️ 会判「抠完时还是不是这首歌」—— 抠图期间用户可能已经切歌了，
  /// 那时把旧封面推到通知栏就是错的（通知显示 A 的封面、实际在放 B）。
  Future<void> _loadArtwork(MusicTrack track) async {
    if (track.isServer) {
      // 2026-12-14：云端曲目的封面改从 MusicCoverCache 取（中继抠图 + 本机落盘）。
      // 切歌判断与本地分支一致：取图期间切走了就丢弃，否则会出现「封面是 A、在放 B」。
      final bytes = await MusicCoverCache.instance.get(track);
      if (currentTrack?.id != track.id) return;
      // 2026-12-14：拿到 null 时**不记 _artworkFor**。null 可能只是「还没登录 / 断网」，
      // 记了之后快照路径看到 _artworkFor == id 就永远不再取 —— 迷你条和飞行封面
      // 一直空白就是这么来的。真没封面的歌在 MusicCoverCache 内存里有负缓存，重取不发网络。
      if (bytes == null) {
        notifyListeners();
        return;
      }
      _artworkCache = bytes;
      _artworkFor = track.id;
      notifyListeners();
      _syncNotification(force: true);
      return;
    }
    if (track.path.trim().isEmpty) {
      // 本地曲目路径为空（异常数据）没有文件可读内嵌图，直接清掉旧封面。
      // （原注释写的是「服务器曲目没有本地文件…」—— 服务器曲目已改走上面的分支，就地修正。）
      _artworkCache = null;
      _artworkFor = track.id;
      notifyListeners();
      return;
    }
    // ① 后台 isolate 只抠字节（读文件，慢，不能占主线程）。
    final raw = await compute(_readArtworkIsolate, track.path);
    if (currentTrack?.id != track.id) return; // 已经切走了，丢弃
    if (raw == null || raw.isEmpty) {
      _artworkCache = null;
      _artworkFor = track.id;
      notifyListeners();
      _syncNotification(force: true);
      return;
    }

    // ② 回主 isolate 缩放 + 重编码成 PNG。
    //
    // ⚠️ 这一步**必须有**，不是装饰：RemoteViews 传 Bitmap 受 Binder
    // 约 1 MB 的事务上限约束，原始内嵌封面（几百 KB）Base64 再塞进
    // SharedPreferences，很容易超 —— 超了 `updateAppWidget` 直接抛，
    // 表现是「小组件不更新」，而报错淹在系统日志里根本看不到。
    //
    // 必须在主 isolate：`ui.instantiateImageCodec` 依赖引擎的图片解码器，
    // compute 起的后台 isolate 里用不了。
    final scaled = await ArtworkReader.scaleToPng(raw);
    if (currentTrack?.id != track.id) return;
    _artworkCache = scaled;
    _artworkFor = track.id;
    // 界面（播放器区的大封面）也要跟着刷新，不只是通知栏。
    notifyListeners();
    _syncNotification(force: true);
  }

  /// 顶层函数 —— `compute` 要求入口是非闭包的可发送函数。
  static Uint8List? _readArtworkIsolate(String path) =>
      ArtworkReader.instance.read(path);

  void _onSettingsChanged() {
    unawaited(_applySettings());
  }

  Future<void> _applySettings() async {
    final acc = _settings.settings.loginAccount.trim();
    if (_initialized && acc != _account) await _switchAccount(acc);
    // 2026-12-18（B 切片）：登录态 / 服务器地址 / 缓存上限变了都同步给原生。
    // 原生换票只认这份（clientSessionId + 用户名），不存密码。
    await _pushNativeAuth();
    // 2026-12-19：歌词显示设置和手动选的本地歌词路径也镜像给原生（Hive 原生读不到）。
    await DesktopLyricsService.instance.syncNativeSettings(_settings.settings);
    await _pushNativeLyricPaths();
    await MusicNotificationService.instance
        .setLockScreenVisible(_settings.settings.musicShowOnLockScreen);
    await _enforceCacheCap();
    // 封面开关同理：关掉要让它立刻消失，而不是留到下一首歌。
    // 这里顺带把「词」按钮的开关状态也推一次（桌面歌词开关变了要反映到那颗按钮上）。
    _syncNotification(force: true);
    // 2026-12-19：native 模式下歌词显示（小组件行 / 桌面浮窗）归服务，Dart 不再推。
    if (_isNativeEngine) return;
    // 桌面歌词：开关关了要立刻收起来，字号/颜色改了要立刻应用。
    if (_settings.settings.desktopLyricsEnabled) {
      await DesktopLyricsService.instance.applyStyle(_settings.settings);
      unawaited(DesktopLyricsService.instance.sync(
        lyrics: _lyrics,
        position: _position,
        settings: _settings.settings,
      ));
    } else {
      await DesktopLyricsService.instance.hide();
    }
  }

  Future<void> _pushNativeLyricPaths() async {
    if (!Platform.isAndroid) return;
    await DesktopLyricsService.instance.syncNativeLyricPaths(
      MusicLibraryService.instance.lyricPathsSnapshot(),
    );
  }

  /// 2026-12-18（B 切片）：把 Dart 的登录态 / 地址 / 缓存上限同步给原生。
  ///
  /// 空值也照样发（退出登录 → 原生把旧凭证清空）。不传密码。
  Future<void> _pushNativeAuth() async {
    final s = _settings.settings;
    await MusicNotificationService.instance.setNativeAuth(
      userId: s.loginAccount.trim(),
      clientSessionId: s.clientSessionId.trim(),
      baseUrl: AppConfig.normalizedServerBaseUrl,
      deviceType: AppSettings.currentDeviceType,
      cacheCapMb: s.musicCacheCapMb,
    );
  }

  /// 原生引擎的明确错误（2026-12-18，B 切片）：显示出来，不静默。
  ///
  /// 2026-12-19：原生回调带上了报错时那一首的 trackId —— 异步换票失败可能晚到，
  /// 用户已经切到别的歌时不能再把错误横幅挂到新歌上（对不上当前曲目就丢弃）。
  void _onNativeEngineError(String message, String trackId) {
    final curId = currentTrack?.id ?? '';
    if (trackId.isNotEmpty && trackId != curId) {
      debugPrint('[Music] 忽略过期原生引擎错误（$trackId ≠ $curId）：$message');
      return;
    }
    debugPrint('[Music][WARN] 原生引擎错误: $message');
    _error = message;
    notifyListeners();
  }

  /// 换账号（含退出登录 = 空账号）。
  ///
  /// ⚠️ 先把 `_currentIndex` 清成 -1 再停播、最后才改 `_account`：
  /// 停播会回调 `_saveProgress`，顺序反了就会把旧账号的进度写进新账号的键。
  Future<void> _switchAccount(String acc) async {
    final gen = ++_accountGen;
    _playlistRev = 0;
    _playlistNotice = null;
    _currentIndex = -1;
    try {
      await _player.stop();
    } catch (_) {}
    _account = acc;
    // 2026-12-15：身份变了，让还没拿到封面的列表行重取一次（凭据闭包每次现读设置）。
    MusicCoverCache.instance.notifyCredentialsChanged();
    _queue = const [];
    _queueLabel = '';
    _position = Duration.zero;
    _duration = Duration.zero;
    _lyrics = Lyrics.empty;
    _lyricsTrackId = null;
    _artworkCache = null;
    _artworkFor = null;
    _artworkLoadingFor = null;
    try {
      await _library.setAccount(acc);
      await _migrateResumeKeys();
      if (gen != _accountGen) return; // 切换途中又换了账号，以最后一次为准
      _tracks = _library.loadTracks();
      _playlists = _library.loadPlaylists();
      await ensureFavoritesPlaylist();
      await _restoreLastTrack();
    } catch (e) {
      debugPrint('[Music] 切换账号失败: $e');
    }
    if (gen != _accountGen) return;
    notifyListeners();
    _syncNotification(force: true);
    _syncWidget();
    debugPrint('[Music] 已切换到账号 ${acc.isEmpty ? "(未登录)" : acc}');
    if (acc.isNotEmpty) {
      // 先刷新这个账号的云端曲目，再对齐歌单（歌单里的云端歌要能解析到曲目）。
      unawaited(() async {
        await refreshServerLibrary(silent: true);
        if (gen != _accountGen) return;
        await _syncPlaylistsFromServer();
      }());
    }
  }

  Future<void> _enforceCacheCap() async {
    // 引擎模式还没从原生 SP 读出来时，不能按占位值决定压哪一套缓存。
    // initialize() 读出后自己会调本函数，不依赖设置变更那一路补。
    if (!_engineModeLoaded) return;
    final capMb = _settings.settings.musicCacheCapMb;
    // 0 = 用户选择不限，直接跳过（enforceCap 内部也会挡，这里少一次目录扫描）。
    if (capMb <= 0) return;
    // 2026-12-19 用户拍板「目前先按原生」：128MB 是当前引擎的预算，不再两边各套一遍。
    // native 默认下只压原生 SimpleCache，旧 Dart music_cache 保留不动（以后删时先提醒用户）。
    // 只有用户手动切回 Dart 时，才按同一个数字压旧缓存。
    if (!kIsWeb && Platform.isAndroid && _isNativeEngine) {
      final cur = currentTrack;
      final keepKey = (cur != null && cur.isServer) ? 'music:${_cache.keyOf(cur)}' : null;
      try {
        await MusicNotificationService.instance
            .enforceNativeMusicCacheCap(capMb: capMb, keepKey: keepKey);
      } catch (e) {
        debugPrint('[Music] 原生缓存压上限失败: $e');
      }
      return;
    }
    try {
      await _cache.enforceCap(capMb * 1024 * 1024);
    } catch (e) {
      debugPrint('[Music] 清理缓存失败: $e');
    }
  }

  void _clearError() {
    if (_error != null) {
      _error = null;
      notifyListeners();
    }
  }

  void _setPlaybackError(Object error, {String? step}) {
    // 只写「播放失败：歌名」的话，用户和排查的人都拿不到原因 —— Windows 上
    // just_audio_windows 的报错尤其含糊（MissingPlugin / sourceNotSupported 都长一样）。
    // 把真实原因带出来，截断到一行放得下的长度；完整堆栈仍进 AppLogger。
    //
    // `step` 是「失败卡在哪一步」（解析音源 / 加载音源 / 设音量 / 恢复位置 /
    // 开始播放）。2026-12-07 遇到过一次只报 `MissingPluginException(method pause)`、
    // 完全看不出是谁在调 pause —— 有了这一步就知道是哪一段抛的。
    final title = currentTrack?.title ?? '音乐';
    final raw = error.toString();
    final brief = raw.length > 120 ? '${raw.substring(0, 120)}…' : raw;
    final where = (step == null || step.isEmpty) ? '' : '[$step] ';
    _error = '播放失败：$title（$where$brief）';
    debugPrint('[Music] playback failed${step == null ? '' : ' @$step'}: $error');
    notifyListeners();
  }

  /// provider 是否已经销毁。
  ///
  /// 这个类里有**好几条异步链路**（读封面、刷缓存标记、延迟同步小组件），
  /// 它们都要 `await` 才回来。如果用户在等待期间退出 App / 热重载 / 换账号，
  /// provider 已经被 dispose，回调里的 `notifyListeners()` 就会抛
  /// **「A MusicPlayerProvider was used after being disposed」**。
  ///
  /// 症状不难查（日志里一句话），但要靠人工在每条异步链路后面各补一个 if，
  /// 迟早漏一条 —— 所以改成在 [notifyListeners] 里统一挡。
  bool _disposed = false;

  @override
  void notifyListeners() {
    // 一处挡全部异步回调，比在 10 个方法里各写一遍 if 可靠。
    if (_disposed) return;
    super.notifyListeners();
  }

  @override
  void dispose() {
    // ⚠️ 必须是**第一行**：下面几行都会触发异步收尾（hide / cancel / dispose），
    // 而它们的回调可能立刻就回到 notifyListeners。
    _disposed = true;
    _indexRebuildTimer?.cancel();
    _positionSaveTimer?.cancel();
    _positionSaveTimer = null;
    _positionSaveTrackId = null;
    // 切引擎的 3 秒超时：销毁后不许再回滚（_rollbackEngine 里也有 _disposed 守卫）。
    _engineSwitchTimer?.cancel();
    _engineSwitchTimer = null;
    _lifecycle?.dispose();
    _lifecycle = null;
    _settings.removeListener(_onSettingsChanged);
    if (_settings.musicPlaylistsChangedHandler == _onRemotePlaylistsChanged) {
      _settings.musicPlaylistsChangedHandler = null;
    }
    MusicNotificationService.instance.onCommand = null;
    if (!kIsWeb && Platform.isWindows) {
      WindowsMusicHotkeyService.instance.onCommand = null;
    }
    MusicNotificationService.instance.onNativeHandoff = null;
    MusicNotificationService.instance.onStateSnapshot = null;
    MusicNotificationService.instance.onEngineError = null;
    // 浮窗是原生 View，**不属于这个 widget 树**，provider 销毁不会连带收掉它。
    // 不收的话：热重载 / 退出登录换账号之后，桌面上会永久挂着一行停住不动的歌词，
    // 而且新 provider 的 `_lastText` 是空串，得等下一句歌词才会重新接管它。
    unawaited(DesktopLyricsService.instance.hide());
    unawaited(_noisySub?.cancel());
    _noisySub = null;
    unawaited(_devicesSub?.cancel());
    _devicesSub = null;
    // 下载服务是单例、活得比 provider 久：不摘监听的话旧 provider 会被它一直引用着。
    MusicDownloadService.instance.removeListener(_onDownloadChanged);
    LocalTrackIndexService.instance.removeListener(_onLocalIndexChanged);
    MusicUploadService.instance.removeListener(_onUploadChanged);
    MusicUploadService.instance.onUploaded = null;
    _uploadRefreshTimer?.cancel();
    if (MusicDownloadService.instance.onRefreshTicket == _refreshDownloadTicket) {
      MusicDownloadService.instance.onRefreshTicket = null;
    }
    unawaited(_player.dispose());
    // 本地文件的回环服务跟着 provider 一起关。不关的话这条回环监听会一直挂着，
    // 而且下次进来还要重新建一遍 catalog。
    unawaited(LocalAudioServer.instance.close());
    super.dispose();
  }

  // ---------------------------------------------------------------- 歌单
  //
  // 用户 2026-12-01 的需求：
  // > 「歌单可以选择云端或者本地歌曲到歌单，播放列表点击歌单就播放歌单，
  // >   点击云端的歌就放云端的，点击本地的就选择本地那个文件夹的，
  // >   歌单封面名称可以自定义，没有的话就和网易云一样选择一首歌当歌单封面。
  // >   新建歌单不加占位符，没有内容不允许点击确认」
  // 2026-12-16 晚所有者改口：新建歌单**不再挑歌**（只填名字，可先建空歌单），
  // 之后在歌单详情里「选择音乐」往已有歌单添加；上面「没有内容不允许确认」那句作废。

  List<MusicPlaylist> _playlists = [];

  // 强停后小组件续播：播放中每秒把位置报给原生存储；退到后台再补一次。
  // 强停不走任何回调，原生只能用最后一次写入的值。
  Timer? _positionSaveTimer;
  // 定时器上次是按哪首歌更新的。换音源时 just_audio 的 `playing` 不变，
  // 只看播放状态的话，从云端歌切到本地歌，定时器不会启动。
  String? _positionSaveTrackId;
  AppLifecycleListener? _lifecycle;

  /// 只有 Android 本地曲目原生才能续播，其它情况不报。
  bool get _canNativeResume {
    final t = currentTrack;
    return Platform.isAndroid && t != null && !t.isServer && t.path.trim().isNotEmpty;
  }

  void _reportPositionToNative() {
    if (_disposed || !_canNativeResume) return;
    // 源头停调（2026-12-08）：engine=native 时位置以原生真实位置为准，Dart 不报。
    if (_isNativeEngine) return;
    unawaited(MusicNotificationService.instance
        .savePosition(_position.inMilliseconds));
  }

  void _updatePositionSaveTimer() {
    _positionSaveTimer?.cancel();
    _positionSaveTimer = null;
    // 源头停调（2026-12-08）：engine=native 下不启动；切过去时调一次这里，正好把旧定时器 cancel 掉。
    if (_isNativeEngine) return;
    if (!_playing || !_canNativeResume) return;
    _lifecycle ??= AppLifecycleListener(
      onPause: _reportPositionToNative,
      onHide: _reportPositionToNative,
    );
    _positionSaveTimer = Timer.periodic(
        const Duration(seconds: 1), (_) => _reportPositionToNative());
  }

  /// 全部歌单（按创建时间倒序）。
  List<MusicPlaylist> get playlists => _playlists;

  /// 从存储里重读歌单。曲库初始化后调一次，之后每次改动就地更新。
  void reloadPlaylists() {
    _playlists = _library.loadPlaylists();
    notifyListeners();
  }

  /// 只把当前歌单写进本机缓存（离线查看用）。**不发服务器**：
  /// 2026-12-16 起所有歌单/红心改动都要先经服务器操作成功（见 [_sendPlaylistOp]）。
  /// 别再往这里加 dirty / 定时推送 —— 旧的「本地先改、以后补推」就是离线操作。
  Future<void> _persistPlaylists() async {
    await _library.savePlaylists(_playlists);
    notifyListeners();
  }

  /// 最近一次采纳的服务器歌单版本号；比它旧（或相等覆盖）的响应都不采纳。
  int _playlistRev = 0;

  /// 采纳服务器返回的权威歌单 JSON。`rev` 比当前小的一律丢弃 ——
  /// 拉取 / 操作响应 / 推送后重拉可能并发，旧响应不能把新状态盖回去。
  Future<void> _adoptPlaylists(String raw, int rev) async {
    if (rev < _playlistRev) return;
    final decoded = jsonDecode(raw);
    if (decoded is! List) return;
    final parsed = <MusicPlaylist>[];
    for (final item in decoded) {
      if (item is Map) {
        final p = MusicPlaylist.fromMap(item);
        if (p != null) parsed.add(p);
      }
    }
    _playlistRev = rev;
    _playlists = parsed;
    // 「我喜欢的音乐」是常驻入口：服务器清单里还没有它时，本机补一个空占位
    // **只写本机缓存**（不是服务器改动）。第一次点红心 / 改名时，服务器操作
    // 会顺手把它建出来。别在这里发操作 —— 会出现启动就写服务器的循环。
    await ensureFavoritesPlaylist();
    await _library.savePlaylists(_playlists);
    notifyListeners();
  }

  /// 发一条歌单操作并采纳服务器返回的权威结果。
  ///
  /// 成功 → true；失败 → [_playlistNotice] 写明原因，返回 false，**本地一个字节都不改**。
  /// 不允许离线改歌单 / 红心（所有者 2026-12-16 拍板）：所以这里没有本地兜底、
  /// 没有「稍后重推」。网络不通时旧状态保留，由 UI 把提示给用户。
  Future<bool> _sendPlaylistOp(
    String type,
    Map<String, dynamic> fields, {
    required String action,
  }) async {
    final s = _settings.settings;
    final userId = s.loginAccount.trim();
    final sid = s.clientSessionId.trim();
    _playlistNotice = null;
    if (userId.isEmpty || sid.isEmpty) {
      _playlistNotice = '请先登录，再$action';
      notifyListeners();
      return false;
    }
    final gen = _accountGen;
    try {
      final res = await MusicApiService.instance.applyPlaylistOp(
        userId: userId,
        clientSessionId: sid,
        opId: const Uuid().v4(),
        op: {'type': type, ...fields},
      );
      if (gen != _accountGen) return false;
      final raw = res.data;
      if (raw == null) {
        _playlistNotice = '${action}失败：服务器没有返回歌单数据';
        notifyListeners();
        return false;
      }
      await _adoptPlaylists(raw, res.rev);
      debugPrint('[Music] 歌单操作已生效：$type rev=${res.rev} duplicate=${res.duplicate}');
      return true;
    } catch (e) {
      if (gen != _accountGen) return false;
      _playlistNotice = describeMusicPlaylistFailure(e, action: action);
      debugPrint('[Music] 歌单操作失败（$type）：$e');
      notifyListeners();
      return false;
    }
  }

  /// 另一台设备改了歌单（推送）或推送通道重连 → 重新拉服务器权威版本。
  void _onRemotePlaylistsChanged() {
    if (!_initialized) return;
    unawaited(_syncPlaylistsFromServer());
  }

  bool _syncingPlaylists = false;
  bool _playlistsSyncAgain = false;

  /// 拉服务器权威歌单。拉不到（离线）时**保留本机缓存只供查看**；
  /// 任何修改入口都会重新请求服务器，连不上就提示并保持原样。
  Future<void> _syncPlaylistsFromServer() async {
    // 防重入：同步中又来推送，记一笔，结束后补跑一次。
    if (_syncingPlaylists) {
      _playlistsSyncAgain = true;
      return;
    }
    final s = _settings.settings;
    final userId = s.loginAccount.trim();
    final sid = s.clientSessionId.trim();
    if (userId.isEmpty || sid.isEmpty) return;
    final gen = _accountGen;
    _syncingPlaylists = true;
    try {
      final remote = await MusicApiService.instance.loadPlaylists(
        userId: userId,
        clientSessionId: sid,
      );
      if (gen != _accountGen) return;
      final raw = remote.data;
      if (raw == null) {
        // 服务器上还没有这个账号的歌单行（新部署 / 新账号）：用本机缓存初始化一次。
        // bootstrap 只认第一个到达的；已有行时服务端原样返回权威状态，不会覆盖。
        final seeded = await MusicApiService.instance.applyPlaylistOp(
          userId: userId,
          clientSessionId: sid,
          opId: const Uuid().v4(),
          op: {
            'type': 'bootstrap',
            'data': jsonEncode(_playlists.map((p) => p.toMap()).toList()),
          },
        );
        if (gen != _accountGen) return;
        if (seeded.data != null) await _adoptPlaylists(seeded.data!, seeded.rev);
      } else {
        await _adoptPlaylists(raw, remote.rev);
      }
      debugPrint('[Music] 歌单已从服务器对齐（${_playlists.length} 个，rev=$_playlistRev）');
    } catch (e) {
      debugPrint('[Music] 歌单拉取失败（保留本机缓存）：$e');
    } finally {
      _syncingPlaylists = false;
      if (_playlistsSyncAgain) {
        _playlistsSyncAgain = false;
        unawaited(_syncPlaylistsFromServer());
      }
    }
  }

  /// 把旧歌单里的 `MusicTrack.id` 迁成 [MusicTrack.stableKey]。
  ///
  /// 幂等：带 `s:` / `h:` / `l:` 前缀的条目原样保留；曲库里找不到的原样保留
  /// （死链由播放侧跳过，不在这里删 —— 删了就没法再从另一端捞回来）。
  Future<void> _migratePlaylistKeys() async {
    final byId = <String, MusicTrack>{};
    for (final t in _tracks) {
      byId[t.id] = t;
    }
    var anyChanged = false;
    final next = <MusicPlaylist>[];
    for (final p in _playlists) {
      var changed = false;
      final keys = <String>[];
      final titles = Map<String, String>.from(p.trackTitles);
      for (final k in p.trackIds) {
        final isKey =
            k.startsWith('s:') || k.startsWith('h:') || k.startsWith('l:');
        final t = byId[k];
        if (!isKey && t != null && t.stableKey != k) {
          keys.add(t.stableKey);
          titles[t.stableKey] = t.title;
          titles.remove(k);
          changed = true;
        } else {
          keys.add(k);
        }
      }
      next.add(changed ? p.copyWith(trackIds: keys, trackTitles: titles) : p);
      anyChanged = anyChanged || changed;
    }
    if (!anyChanged) return;
    _playlists = next;
    await _persistPlaylists();
    debugPrint('[Music] 歌单 key 迁移完成（${_playlists.length} 个）');
  }

  MusicPlaylist? playlistById(String id) {
    for (final p in _playlists) {
      if (p.id == id) return p;
    }
    return null;
  }

  MusicTrack? _trackById(String id) {
    for (final t in _tracks) {
      if (t.id == id) return t;
    }
    return null;
  }

  /// 歌单里**还活着**的歌（按歌单顺序，跳过已删除的）。
  ///
  /// ⚠️ 必须过滤：歌单存的是跨端 key（见 [MusicTrack.stableKey]），
  /// 歌可能已经从曲库删了、也可能是**另一台设备上才有**的文件。
  /// 不过滤的话「点歌单播放」会拿到死链，第一条就播不出来。
  ///
  /// 同时索引 `id`：2026-12-06 之前的旧歌单存的是本地 uuid，读的时候要能对上。
  ///
  /// 2026-12-14：同一首歌在一个歌单里可能同时以 `h:` 和 `s:` 两种 key 出现
  /// （A 本地红心一次、B 云端红心一次），这里按曲目去重 —— 否则一首歌显示两行、计数也多算。
  List<MusicTrack> playlistTracks(MusicPlaylist playlist) {
    final byKey = _playlistKeyIndex();
    final seen = <String>{};
    final out = <MusicTrack>[];
    for (final k in playlist.trackIds) {
      final t = byKey[k];
      if (t == null || !seen.add(t.id)) continue;
      out.add(t);
    }
    return out;
  }

  /// 歌单卡片 / 删除确认里显示的「N 首」（2026-12-14）。
  ///
  /// ⚠️ 必须等于详情页**实际渲染的行数** = 能播的 [playlistTracks] + 灰行 [missingPlaylistTracks]。
  /// （此前口径是「只数能播的」，2026-12-14 补充说明改为「数字 = 眼睛看到的行数」，就地修正。）
  /// 别改回 `playlist.length`（= `trackIds.length`）：重复 key（同一首以 h:/s: 各记一次）
  /// 会让卡片数字比行数多 —— 这正是 2026-12-14 真机现象 A 的那类口径打架。
  int playableCount(MusicPlaylist playlist) =>
      playlistTracks(playlist).length + missingPlaylistTracks(playlist).length;

  /// 歌单 key → 本机能播的曲目（2026-12-14）。
  ///
  /// 除了 stableKey / id，还把**带 sha256 的曲目**（含云端曲目）挂到 `h:<sha256>` 上：
  /// A 本地导入的歌在歌单里存的是 `h:`，B 上只有它的云端副本（stableKey 是 `s:`），
  /// 不这样映射就会显示成灰条 —— 这是现象 B 的根因。所有者口径：云端有就直接放云端。
  ///
  /// 先填 stableKey 再 `putIfAbsent` 填 `h:`：本机有同一份本地文件时，`h:` 归本地那首
  /// （本地曲目的 stableKey 本来就是 `h:`），云端副本只在本机没有时兜底。
  Map<String, MusicTrack> _playlistKeyIndex() {
    final byKey = <String, MusicTrack>{};
    for (final t in _tracks) {
      byKey[t.stableKey] = t;
      byKey[t.id] = t;
    }
    for (final t in _tracks) {
      if (t.sha256.isNotEmpty) byKey.putIfAbsent('h:${t.sha256}', () => t);
    }
    return byKey;
  }

  /// 一首歌在歌单里可能被记成的所有 key（2026-12-14）。
  /// 判红心、移出歌单都要看全，否则「通过 h: 匹配上的云端曲目」点红心取消会静默无效。
  Set<String> _keysOf(MusicTrack t) => {
        t.stableKey,
        t.id,
        if (t.sha256.isNotEmpty) 'h:${t.sha256}',
        if (t.serverId.isNotEmpty) 's:${t.serverId}',
      };

  /// 删歌后把指向它的引用从所有歌单里清掉（条目 + 标题快照 + 封面指向）。
  ///
  /// 只清「指向这一份」的 key：云端曲目清 `s:<serverId>`，本地曲目清 `l:<id>`，
  /// 以及本机 id。**刻意不清 `h:<sha256>`**：那是「内容」的身份，别的设备上可能还有
  /// 这份本地文件，清了会把另一台设备的红心一起抹掉。本机若因此没有任何来源，
  /// 它就是真灰条（符合「灰 = 真的没有来源」口径）。
  Future<void> _purgeTrackFromPlaylists(MusicTrack track) async {
    final dead = <String>{
      track.id,
      if (track.isServer && track.serverId.isNotEmpty) 's:${track.serverId}',
      if (!track.isServer) 'l:${track.id}',
    };
    if (track.isServer) {
      // 云端曲目：DELETE /api/music/:id 已在同一事务里由服务器清掉 s:<id> 并 rev+1，
      // 这里只是把本机缓存对齐（即使是另一台设备删的，推送后重拉也会得到同样结果）。
      var changed = false;
      final next = <MusicPlaylist>[];
      for (final p in _playlists) {
        final q = p.withoutKeys(dead);
        if (!identical(q, p)) changed = true;
        next.add(q);
      }
      if (!changed) return;
      _playlists = next;
      await _persistPlaylists();
      return;
    }
    // 本地曲目：没有服务器 DELETE 可依赖，清理歌单引用要走歌单操作、在线才生效。
    // 离线时**不改本地**（歌单缓存保持与服务器一致；本机删歌后它自然显示为灰行），
    // 不能先删缓存假装成功。后台发、不阻塞本地删歌；结果由 _sendPlaylistOp 采纳。
    final referenced = _playlists.any((p) =>
        p.trackIds.any(dead.contains) ||
        p.trackTitles.keys.any(dead.contains) ||
        dead.contains(p.coverTrackId));
    if (!referenced) return;
    unawaited(_sendPlaylistOp(
      'purge_track',
      {'keys': dead.toList()},
      action: '清理歌单里的本地曲目',
    ));
  }

  /// 歌单里**本机没有**的条目（另一台设备上的本地文件）。
  ///
  /// 返回 `(key, 标题快照)` 列表 —— 歌单详情页用它们画灰条，
  /// 让「这份歌单在别的设备上还有几首」看得见，而不是悄悄少几条。
  List<({String key, String title})> missingPlaylistTracks(
      MusicPlaylist playlist) {
    final byKey = <String, MusicTrack>{};
    for (final t in _tracks) {
      byKey[t.stableKey] = t;
      byKey[t.id] = t;
    }
    // 2026-12-14：与 playlistTracks 共用同一张索引（含 h: → 云端副本），
    // 两边口径不一致就会出现「既显示灰条、又能在列表里播」的情况。
    byKey.addAll(_playlistKeyIndex());
    final out = <({String key, String title})>[];
    for (final k in playlist.trackIds) {
      if (byKey.containsKey(k)) continue;
      final title = playlist.trackTitles[k] ?? '';
      // 2026-12-14：没有快照时用中性文案 —— 「本地和云端都没有」不一定是在另一台设备上。
      out.add((key: k, title: title.isEmpty ? '未知歌曲' : title));
    }
    return out;
  }

  /// 把 `MusicTrack.id` 换成歌单里该存的跨端 key。
  ///
  /// 本地曲目第一次进歌单时会**顺手算 sha256**（几百毫秒，一首 100MB 的 FLAC
  /// 也就一两秒）；算过一次就落盘，之后不再算。算失败就退回 `l:<uuid>`，
  /// 至少本机能用，另一端显示占位而不是崩掉。
  Future<String> stableKeyOf(String trackId) async {
    MusicTrack? found;
    for (final t in _tracks) {
      if (t.id == trackId) {
        found = t;
        break;
      }
    }
    if (found == null) return trackId;
    final t = found;
    if (t.serverId.isNotEmpty || t.sha256.isNotEmpty) return t.stableKey;
    try {
      final hash = await _library.fileSha256(t.path);
      final updated = await _library.setLocalSha256(t.id, hash);
      _tracks = [...updated, ..._library.loadServerTracks()];
      for (final x in _tracks) {
        if (x.id == t.id) return x.stableKey;
      }
      return 'l:${t.id}';
    } catch (e) {
      debugPrint('[Music] 计算 sha256 失败 ${t.path}: $e');
      return 'l:${t.id}';
    }
  }

  /// 新建歌单。
  ///
  /// 2026-12-16 晚所有者改规矩：**新建歌单不再选歌**，先给名字建一个空歌单，
  /// 用 `trackIds` 为空是正常路径；之后在歌单详情里「选择音乐」再往里加。
  /// （原先「没有内容不允许确认 / 空歌单直接 null」的守卫按新要求撤掉。）
  ///
  /// 2026-12-16 起服务器管理：先把 key / 标题算好，发 `playlist_create`，
  /// 服务器成功落库后采纳它返回的权威歌单。失败返回 null，原因在
  /// [takePlaylistNotice]（UI 必须把「连不上服务器」和「名字没填」分开说）。
  Future<MusicPlaylist?> createPlaylist({
    required String name,
    required List<String> trackIds,
    String coverTrackId = '',
  }) async {
    final cleanName = name.trim();
    final ids = <String>[];
    final titles = <String, String>{};
    for (final id in trackIds) {
      if (id.trim().isEmpty) continue;
      final key = await stableKeyOf(id);
      if (ids.contains(key)) continue;
      ids.add(key);
      final t = _trackById(id);
      if (t != null) titles[key] = t.title;
    }
    if (cleanName.isEmpty) return null;
    final coverKey =
        coverTrackId.isEmpty ? '' : await stableKeyOf(coverTrackId);
    final id = const Uuid().v4();
    final ok = await _sendPlaylistOp(
      'playlist_create',
      {
        'id': id,
        'name': cleanName,
        'trackIds': ids,
        'trackTitles': titles,
        'coverTrackId': coverKey,
      },
      action: '新建歌单',
    );
    return ok ? playlistById(id) : null;
  }

  Future<bool> renamePlaylist(String id, String name) async {
    final clean = name.trim();
    if (clean.isEmpty) return false;
    final idx = _playlists.indexWhere((p) => p.id == id);
    if (idx < 0) return false;
    return _sendPlaylistOp('playlist_rename', {'id': id, 'name': clean}, action: '修改歌单名称');
  }

  /// 指定用哪首歌的封面（传空串 = 回到「自动取第一首」）。
  ///
  /// 2026-12-16：入参是曲目本机 id；存进歌单的必须是跨端 `stableKey`
  /// （以前直接存本机随机 id，`effectiveCoverTrackId` 用 trackIds.contains 判永远不中）。
  Future<bool> setPlaylistCover(String id, String trackId) async {
    final idx = _playlists.indexWhere((p) => p.id == id);
    if (idx < 0) return false;
    final key = trackId.trim().isEmpty ? '' : await stableKeyOf(trackId);
    return _sendPlaylistOp(
      'playlist_cover',
      {'id': id, 'coverTrackId': key},
      action: '修改歌单封面',
    );
  }

  Future<bool> addTrackToPlaylist(String playlistId, String trackId) async {
    final idx = _playlists.indexWhere((p) => p.id == playlistId);
    if (idx < 0) return false;
    final key = await stableKeyOf(trackId);
    final title = _trackById(trackId)?.title ?? '';
    return _sendPlaylistOp(
      'playlist_add_track',
      {'playlistId': playlistId, 'key': key, 'title': title},
      action: '加入歌单',
    );
  }

  Future<bool> removeTrackFromPlaylist(
      String playlistId, String trackId) async {
    final idx = _playlists.indexWhere((p) => p.id == playlistId);
    if (idx < 0) return false;
    final t = _trackById(trackId);
    // 新歌单存的是跨端 key，旧歌单存的是 uuid —— 两个都要试，
    // 否则「移除」在旧歌单上会静默无效（点了没反应）。条目也可能是以
    // `h:<sha256>` 匹配上的云端副本（stableKey 是 `s:`）—— 把这首歌所有可能的
    // key 一起交给服务器清（2026-12-14）；2026-12-16 起由服务器执行。
    final keys = <String>{trackId, if (t != null) ..._keysOf(t)};
    return _sendPlaylistOp(
      'playlist_remove_track',
      {'playlistId': playlistId, 'keys': keys.toList()},
      action: '从歌单移除歌曲',
    );
  }

  Future<bool> deletePlaylist(String id) async {
    // ⚠️ 2026-12-02：「我喜欢的音乐」**不允许删除**（用户明确要求）。
    // 它不是普通歌单 —— 红心按钮直接往里写，删掉了红心就没地方落了。
    if (id == kFavoritesPlaylistId) return false;
    return _sendPlaylistOp('playlist_delete', {'id': id}, action: '删除歌单');
  }

  // ------------------------------------------------------- 我喜欢的音乐

  /// 「我喜欢的音乐」这个默认歌单的固定 id。
  ///
  /// ## 为什么是写死的常量，不是 uuid
  ///
  /// 1. **必须唯一**：全库只该有一个「我喜欢的音乐」。uuid 靠"建之前先查名字"
  ///    来保证唯一，但名字可以被改、也可能历史上有两个同名的 —— 固定 id 才是硬保证。
  /// 2. **红心按钮要能跨重启找到它**：mini 条和沉浸页点红心时只知道自己
  ///    在听哪首，不关心歌单 id；固定 id 让它不必先查一遍。
  /// 3. 用户改了这个歌单的名字（允许），id 也不变 —— 收藏关系还在。
  static const String kFavoritesPlaylistId = 'sys:favorites';

  /// 这个歌单显示的名字（建的时候用；之后允许改名）。
  static const String kFavoritesPlaylistName = '我喜欢的音乐';

  /// 「我喜欢的音乐」这个歌单；还没有就返回 null。
  MusicPlaylist? get favoritesPlaylist => playlistById(kFavoritesPlaylistId);

  /// 当前这首是不是已经红心过。
  bool get isCurrentFavorite {
    final t = currentTrack;
    if (t == null) return false;
    return isFavorite(t);
  }

  bool isFavorite(MusicTrack track) {
    final fav = favoritesPlaylist;
    if (fav == null) return false;
    // 旧歌单存的是 uuid，新歌单存的是 stableKey —— 两个都认。
    // 2026-12-14：再加上 h:/s: 两种跨端 key（见 [_keysOf]），否则 B 上通过 h: 播放的云端副本红心不亮。
    final keys = _keysOf(track);
    return fav.trackIds.any(keys.contains);
  }

  /// 某首歌是否已经在这个歌单里（给「添加到歌单」标注/去重用，2026-12-16 晚）。
  ///
  /// 和 [isFavorite] 用同一套候选 key：旧数据本机 id、`s:`、`h:` 都算。
  bool isTrackInPlaylist(MusicPlaylist playlist, MusicTrack track) {
    final keys = _keysOf(track);
    return playlist.trackIds.any(keys.contains);
  }

  /// **保证「我喜欢的音乐」存在**，返回它。
  ///
  /// ⚠️ 它**可以在还没歌的时候存在**：2026-12-16 晚起普通歌单也能先建空的，
  /// 但「我喜欢的音乐」是**常驻入口** —— 不能等用户第一次点红心才建，
  /// 否则歌单列表里会先没有它，看起来像"红心点了个寂寞"。
  /// 所以曲库初始化后就建好，列表里一直是它（且不能删）。
  Future<MusicPlaylist> ensureFavoritesPlaylist() async {
    final existing = favoritesPlaylist;
    if (existing != null) return existing;

    final now = DateTime.now();
    // ⚠️ 放在**列表末尾**而不是开头：`_playlists` 的约定是"按创建时间倒序、
    // 新建的在前"，但这一条是系统歌单、位置固定更好找 —— 用户没规定位置，
    // 我选末尾，免得它每次都被人新建的歌单挤下去、看上去像"不见了"。
    final created = MusicPlaylist(
      id: kFavoritesPlaylistId,
      name: kFavoritesPlaylistName,
      trackIds: const [],
      createdAt: now,
      updatedAt: now,
    );
    _playlists = [..._playlists, created];
    await _persistPlaylists();
    return created;
  }

  /// 红心开关：没收藏就加、收藏了就移除。返回**操作后**是不是收藏状态。
  ///
  /// ⚠️ 不移除也不报错的那种"静默假成功"这里刻意避免：
  /// 拿不到当前曲目时直接返回 false（没收藏），UI 上红心也就不会亮。
  ///
  /// 2026-12-16：红心归服务器管理，**先发喜欢的明确目标态再采纳结果**；
  /// 失败（离线等）本地不变，返回原状态，并写 [takePlaylistNotice]。
  /// 发的是 liked=true/false，不是「反转」—— 网络重试同一条不会点反。
  Future<bool> toggleFavorite([MusicTrack? track]) async {
    final t = track ?? currentTrack;
    if (t == null) return false;
    final wasFav = isFavorite(t);
    // 本地曲目若还没算过 sha256，这一步会顺手算并更新 _tracks（只读本地文件）。
    final primary = await stableKeyOf(t.id);
    final cur = _trackById(t.id) ?? t;
    final keys = _keysOf(cur).toList();
    final ok = await _sendPlaylistOp(
      'favorite',
      {
        'liked': !wasFav,
        'key': primary,
        'keys': keys,
        'title': cur.title,
      },
      action: wasFav ? '取消红心' : '点红心',
    );
    if (!ok) return wasFav;
    return isFavorite(_trackById(t.id) ?? t);
  }

  /// 点歌单播放：**设队列 → 从第一首开始**。
  ///
  /// 用户要的「点歌单就播放歌单」= 队列就是整个歌单，
  /// 之后的下一首/随机/沉浸页滑动都在这条队列里走。
  Future<void> playPlaylist(MusicPlaylist playlist) async {
    final items = playlistTracks(playlist);
    if (items.isEmpty) {
      _error = '这个歌单里的歌都不在了';
      notifyListeners();
      return;
    }
    setQueue(items, label: '歌单：${playlist.name}');
    await playTrack(items.first);
  }
}

class _PreparedServerDownload {
  const _PreparedServerDownload({
    required this.track,
    required this.url,
  });

  final MusicTrack track;
  final String url;
}

enum _PrepareSkipReason { localExists, missingRemote, noUrl, refreshFailed }

typedef _PrepareResult = ({
  _PreparedServerDownload? prepared,
  _PrepareSkipReason? reason,
  bool terminal,
});
