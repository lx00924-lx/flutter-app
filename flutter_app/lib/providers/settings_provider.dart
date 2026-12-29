import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'package:hive/hive.dart';
import 'package:flutter/material.dart';
import 'package:uuid/uuid.dart';
import '../models/app_settings.dart';
import '../services/storage_service.dart';
import '../services/storage_path_service.dart';
import '../services/image_storage_service.dart';
import '../services/sync_service.dart';
import '../services/file_transfer_service.dart';
import '../services/file_transfer_chat.dart';
import '../services/settings_media_cache.dart';
import '../services/keep_alive_service.dart';
import '../services/bridge_process_manager.dart';
import '../utils/image_picker_helper.dart';
import '../main.dart' show rootNavigatorKey;
import '../screens/login_screen.dart';

class SettingsProvider extends ChangeNotifier {
  late AppSettings _settings;
  bool _isShowingKickDialog = false;
  Timer? _cloudPushDebounceTimer;

  Uint8List? _userAvatarBytes;
  Uint8List? _aiAvatarBytes;
  Uint8List? _customBackgroundBytes;
  Uint8List? _splashImageBytes;

  // 上一次解码所用的源串。_save() 会被会话轮询每 30 秒调到一次（在线状态翻转等），
  // 而 _save() 内部会调 _updateImageCache()。若每次都重新 base64Decode，产出的
  // Uint8List 就是【新实例】，Image/Image.memory 内部的 MemoryImage 按引用比较 →
  // 判定"换图了" → 重新解码位图再上屏；背景图铺满全屏又没有 gaplessPlayback，
  // 解码期间整屏露白 —— 用户看到的就是"App 时不时闪一下"。
  // 源串没变就不动实例：引用不变 → 比较结果不变 → 第二级解码根本不会被触发。
  String _decodedUserAvatarSrc = '';
  String _decodedAiAvatarSrc = '';
  String _decodedBackgroundSrc = '';
  String _decodedSplashSrc = '';

  /// 账号箱还没有设置时（新账号第一次登录）的起点：默认值 + 机器级字段 + 登录态。
  ///
  /// ⚠️ 只继承 `customDataPath` / `musicDownloadPath` / `harnessServiceUrl`（本机配置，不属于账号），
  /// 以及登录态那几个字段（丢了会掉登录）。**其余一律默认值** ——
  /// 头像、背景、启动图、API 卡片、模型列表都不该从上一个账号继承。
  static AppSettings _defaultsForCurrentAccount(AppSettings? auth) {
    final base = AppSettings();
    if (auth == null) return base;
    base
      ..customDataPath = auth.customDataPath
      ..musicDownloadPath = auth.musicDownloadPath
      ..harnessServiceUrl = auth.harnessServiceUrl
      ..isLoggedIn = auth.isLoggedIn
      ..loginAccount = auth.loginAccount
      ..clientSessionId = auth.clientSessionId
      ..sessionVersion = auth.sessionVersion;
    return base;
  }

  SettingsProvider() {
    final authBox = Hive.box('auth_box');
    final authSettings = StorageService.instance.loadSettingsFromBox(authBox);
    // 优先用「当前账号箱」里的设置。`auth_box` 里那份是上一次 `logout()` 存进去的，
    // 换账号之后没人替换它 —— 拿它兜底会把上一个账号（A）的设置带进当前账号（B）。
    // 账号箱为空（新账号第一次登录）时走 `_defaultsForCurrentAccount`：
    // 默认值 + 几个机器级字段 + 登录态，绝不复制上一个账号的账号设置。
    _settings = StorageService.instance.loadSettingsFromCurrentScope() ??
        _defaultsForCurrentAccount(authSettings);
    _updateImageCache();
    StoragePathService.instance.setCustomPath(_settings.customDataPath);
    // 文件互传：上传完成后由这里生成文件消息并走普通消息同步链路。
    FileTransferService.instance.onUploadCompleted =
        handleFileTransferUploadCompleted;
    // #70：原图从旧 cache/images 一次性搬进持久目录；没有旧文件时零开销。
    unawaited(ImageStorageService.instance.startStartupMigration());
    // 上次的缓存迁移可能没跑完（App 被强杀 / 电脑断电）→ 这里接手：
    // 能前滚就前滚（补完并把设置切到新路径），否则回滚到原目录。
    unawaited(_recoverInterruptedCacheMigration());

    // 2026-11-13 起不再保存登录密码：老版本把明文密码写在 Hive 里，用来支撑
    // 「中继不可达时离线登录」那条兜底；那条通道已删除（见 loginWithServer 的注释），
    // 这里把历史数据里残留的密码清掉。
    if (_settings.accountPassword.isNotEmpty) {
      _settings.accountPassword = '';
      _save(pushToCloud: false);
    }

    // 确保有唯一的 clientSessionId
    if (_settings.clientSessionId.isEmpty) {
      _settings.clientSessionId = const Uuid().v4();
      _save(pushToCloud: false);
    }

    // 确保有本机唯一的 Agent 配对 Token：
    // 历史版本所有设备共用同一个硬编码 Token（服务端还会回退到 default_agent_token），
    // 这构成越权通道。fromMap 已把旧值/空值替换为新的随机值，这里负责落盘与云端同步。
    if (_settings.harnessToken.isEmpty ||
        _settings.harnessToken == kLegacyDefaultAgentToken) {
      _settings.harnessToken = generateAgentPairingToken();
      _save();
      debugPrint('[Settings] 已为本机生成唯一的 Agent 配对 Token');
    }

    // 异步拉取服务端维护的模型上下文上限表
    fetchAndApplyModelLimits();

    // 历史遗留的超大图像字段（旧版本 PNG 无损编码留下的 MB 级 base64）就地压缩，
    // 免得它继续把每次设置推送顶成几 MB 的上传。后台跑，不阻塞启动。
    unawaited(_shrinkOversizedMediaIfNeeded());

    // 若已登录，立即启动多端互斥监听与云端设置静默同步
    if (_settings.isLoggedIn && _settings.loginAccount.trim().isNotEmpty) {
      _startSessionMonitoring();
      pullCloudSettings();
    }
  }

  /// 启动时收拾上次没跑完的缓存迁移（App 被强杀、电脑断电都会落进这里）。
  ///
  /// 迁移是「先搬、最后才切路径」，所以中断时设置里仍是旧路径、文件却已被搬走一部分。
  /// 服务层负责把剩下的搬完（前滚）或搬回去（回滚），这里只负责**把设置跟上**：
  /// 前滚成功必须写成新路径，否则下次冷启动又会指回旧目录。
  Future<void> _recoverInterruptedCacheMigration() async {
    try {
      final recovery = await StoragePathService.instance.recoverInterruptedMigration();
      if (!recovery.hasAnything) return;

      if (recovery.action == 'forward' && recovery.path.isNotEmpty) {
        _settings.customDataPath = recovery.path;
        _save(pushToCloud: false);
        notifyListeners();
      }
      debugPrint('[Settings] 缓存迁移恢复: ${recovery.action} → ${recovery.path}');
    } catch (e) {
      debugPrint('[Settings] 缓存迁移恢复失败: $e');
    }
  }

  Map<String, int> _serverModelLimits = {};
  Map<String, int> get serverModelLimits => _serverModelLimits;

  AppSettings get settings => _settings;
  bool get isLoggedIn => _settings.isLoggedIn;
  bool get isDarkMode => _settings.isDarkMode;
  bool get enableSplash => _settings.enableSplash;
  String get activeModelDisplayName => _settings.activeModelDisplayName;
  String get activeEndpointId => _settings.activeEndpointId;
  ApiModelEndpoint? get activeEndpoint => _settings.activeEndpoint;
  String get syncUserId => _settings.loginAccount.trim().isNotEmpty ? _settings.loginAccount.trim() : 'default_user';
  String get clientSessionId => _settings.clientSessionId;

  Uint8List? get userAvatarBytes => _userAvatarBytes;
  Uint8List? get aiAvatarBytes => _aiAvatarBytes;
  Uint8List? get customBackgroundBytes => _customBackgroundBytes;
  Uint8List? get splashImageBytes => _splashImageBytes;

  /// 重新解码各图像字段 —— **只在源串真的变了时才解**（原因见字段区注释）。
  ///
  /// ⚠️ 2026-11-18 起值有两种形态（服务端把三张图拆成了独立文件）：
  ///   · `data:image/...;base64,...` —— 刚在本地选完图 / 老数据，同步解码
  ///   · `media:v1:<hash>.<ext>`   —— 服务端存的是引用，要先找本地文件、没有再去取
  /// 所以解码可能变成异步：同步解不出来时先置空（界面显示默认图），
  /// 等 `_resolveMediaRef` 拿到字节再 notifyListeners 刷新。
  void _updateImageCache() {
    if (_settings.userAvatar != _decodedUserAvatarSrc) {
      _decodedUserAvatarSrc = _settings.userAvatar;
      _userAvatarBytes = _decodeMediaValue(_settings.userAvatar);
      if (_userAvatarBytes == null) unawaited(_resolveMediaRef('userAvatar', _settings.userAvatar));
    }
    if (_settings.aiAvatar != _decodedAiAvatarSrc) {
      _decodedAiAvatarSrc = _settings.aiAvatar;
      _aiAvatarBytes = _decodeMediaValue(_settings.aiAvatar);
      if (_aiAvatarBytes == null) unawaited(_resolveMediaRef('aiAvatar', _settings.aiAvatar));
    }
    if (_settings.customBackground != _decodedBackgroundSrc) {
      _decodedBackgroundSrc = _settings.customBackground;
      _customBackgroundBytes = _decodeMediaValue(_settings.customBackground);
      if (_customBackgroundBytes == null) unawaited(_resolveMediaRef('customBackground', _settings.customBackground));
    }
    if (_settings.splashImage != _decodedSplashSrc) {
      _decodedSplashSrc = _settings.splashImage;
      _splashImageBytes = _decodeMediaValue(_settings.splashImage);
      if (_splashImageBytes == null) unawaited(_resolveMediaRef('splashImage', _settings.splashImage));
    }
    // 顺手清孤儿（2026-11-23）：服务端是内容寻址的，换图不会覆盖旧文件，
    // 所以换几次就堆几个再没人引用的。这里按「当前四个字段还引用着哪些」做标记清除。
    // 放在最后、异步跑：清理失败不影响任何显示逻辑。
    unawaited(SettingsMediaCache.prune(_mediaKeepSet()));
  }

  /// 当前设置里四个图片字段**还引用着的本地文件名**。
  ///
  /// 只有 `media:v1:<文件名>` 形态才算引用；内嵌 base64（刚选完图还没上云）
  /// 和空串都不产生文件名 —— 前者还没落盘，后者本来就该没文件。
  Set<String> _mediaKeepSet() {
    const prefix = 'media:v1:';
    final keep = <String>{};
    for (final v in <String>[
      _settings.customBackground,
      _settings.userAvatar,
      _settings.aiAvatar,
      _settings.splashImage,
    ]) {
      if (v.startsWith(prefix)) keep.add(v.substring(prefix.length));
    }
    return keep;
  }

  /// 值 → 字节。只有内嵌 base64 能同步解；引用返回 null（交给异步那一步）。
  static Uint8List? _decodeMediaValue(String value) {
    if (value.isEmpty) return null;
    if (!value.startsWith('data:image/')) return null;
    return ImagePickerHelper.decodeBase64Image(value);
  }

  /// 引用 → 字节：**本地文件优先，没有再去服务器取一次并存下来**。
  ///
  /// 取不到就什么都不做（界面显示默认图）。这里刻意不弹错、不重试 ——
  /// 头像加载失败不该打断用户任何操作。
  Future<void> _resolveMediaRef(String field, String value) async {
    const prefix = 'media:v1:';
    if (!value.startsWith(prefix)) return;
    final fileName = value.substring(prefix.length);

    // ① 本地
    var bytes = await SettingsMediaCache.read(fileName);

    // ② 本地没有 → 按 id 取一次（换机 / 清过数据时的路径）
    if (bytes == null) {
      bytes = await SyncService.instance.fetchSettingsMedia(
        fileName,
        userId: syncUserId,
        clientSessionId: clientSessionId,
      );
      if (bytes != null) await SettingsMediaCache.write(fileName, bytes);
    }

    if (bytes == null) return;   // 取不到 → 保持默认图，下次进设置页还会再试

    // ③ 只在"这个字段的值还是我这次取的那个引用"时才写回 ——
    //    否则用户可能刚好换了新图，这里会把新值盖成旧的。
    switch (field) {
      case 'userAvatar':
        if (_decodedUserAvatarSrc != value) return;
        _userAvatarBytes = bytes;
        break;
      case 'aiAvatar':
        if (_decodedAiAvatarSrc != value) return;
        _aiAvatarBytes = bytes;
        break;
      case 'customBackground':
        if (_decodedBackgroundSrc != value) return;
        _customBackgroundBytes = bytes;
        break;
      case 'splashImage':
        if (_decodedSplashSrc != value) return;
        _splashImageBytes = bytes;
        break;
      default:
        return;
    }
    notifyListeners();
  }

  /// 各图像字段的"上云预算"（与选择图片时的参数保持一致）。
  ///
  /// ⚠️ 这四个数**受服务端 2 MB 硬上限约束**（`server.ts` 的 `settingsPayloadGuard`，
  /// 超了整次设置推送会被 413 打回，图片就再也同步不上去）：
  /// base64 长度 = 字节数 × 4/3，所以四者之和 × 4/3 + 其余字段（约 2 KB）必须 < 2 MB，
  /// 即【四者之和 ≤ 约 1.5 MB】。当前 128 + 128 + 640 + 400 = 1296 KB，
  /// 全部打满时 base64 约 1.69 MB（占上限 84%），仍有安全余量。
  /// **调整任何一项前都要重算这个总和。**
  static int _mediaBudgetBytes(String key) {
    switch (key) {
      case 'aiAvatar':
      case 'userAvatar':
        return 128 * 1024;
      case 'customBackground':
        return 640 * 1024;
      case 'splashImage':
        return 400 * 1024;
      default:
        return 512 * 1024;
    }
  }

  /// 各图像字段的目标分辨率。
  ///
  /// 定这两个数的依据是"匹配显示尺寸"，不是"越大越好"：
  /// - 背景/启动图都是**铺满窗口**，1440 铺在 1920 宽的窗口上会被放大 1.33 倍（发糊），
  ///   提到 1920 / 1440 即一比一；
  /// - 头像显示只有 36 逻辑像素 × dpr 2 = 72 px，512 已是 7 倍余量，**不需要动**。
  static int _mediaBudgetDimension(String key) {
    switch (key) {
      case 'aiAvatar':
      case 'userAvatar':
        return 512;
      case 'customBackground':
        return 1920;
      case 'splashImage':
        return 1440;
      default:
        return 1024;
    }
  }

  void _applyMediaValue(String key, String value) {
    switch (key) {
      case 'aiAvatar':
        _settings.aiAvatar = value;
        break;
      case 'userAvatar':
        _settings.userAvatar = value;
        break;
      case 'customBackground':
        _settings.customBackground = value;
        break;
      case 'splashImage':
        _settings.splashImage = value;
        break;
    }
  }

  /// 把历史遗留的**超大图像字段**就地压到预算内（启动后后台跑一次）。
  ///
  /// 为什么需要：旧版本把照片缩到 1024px 后仍用 PNG 无损编码（`quality` 参数其实
  /// 没生效），实测留下过一个 **6.14 MB 的 base64 头像**。它跟着设置上云，于是每次
  /// 改设置都要整包上传 6.6 MB —— 中继设置写锁被占死、桥接归属反查 403、App 推送
  /// 连续 2 分钟超时、SSE 被拖断。这里在本地先压小并保存，下一次推送就会用压缩版
  /// 覆盖云端那份旧的（中继按键合并，服务端只保留最新一份）。
  Future<void> _shrinkOversizedMediaIfNeeded() async {
    var changed = false;
    for (final key in AppSettings.mediaSettingKeys) {
      final value = _mediaValueOf(key);
      if (value.isEmpty || !value.startsWith('data:image/') || !value.contains(',')) continue;
      final approxBytes = (value.length * 3) ~/ 4; // base64 → 原始字节的粗略估算
      if (approxBytes <= _mediaBudgetBytes(key)) continue;
      final compressed = await ImagePickerHelper.compressImageDataUri(
        value,
        maxDimension: _mediaBudgetDimension(key),
        maxBytes: _mediaBudgetBytes(key),
      );
      if (compressed == null || compressed.length >= value.length) continue;
      _applyMediaValue(key, compressed);
      changed = true;
      debugPrint('[Settings] 超大图像字段已就地压缩: $key '
          '${(value.length / 1024 / 1024).toStringAsFixed(2)}MB → '
          '${(compressed.length / 1024).toStringAsFixed(0)}KB');
    }
    if (changed) {
      _updateImageCache();
      _save();
    }
  }

  void toggleTheme() {
    _settings.isDarkMode = !_settings.isDarkMode;
    _save();
  }

  /// 切换 AI 回复自动朗读开关
  void toggleAutoSpeakResponse() {
    _settings.autoSpeakResponse = !_settings.autoSpeakResponse;
    _save();
  }

  /// 音乐缓存上限（MB）。0 = 不限。
  ///
  /// 收到负数一律当 0（不限），不做静默夹到某个"最小值" —— 用户想要的就是
  /// 「别管它」，给他塞个 64 MB 的隐形地板会变成"明明选了不限却还在删歌"。
  void setMusicCacheCapMb(int mb) {
    final next = mb < 0 ? 0 : mb;
    if (_settings.musicCacheCapMb == next) return;
    _settings.musicCacheCapMb = next;
    _save();
  }

  /// 云曲库下载目录。空串 = 回到平台默认位置。
  ///
  /// 只改设置、**不搬文件**：搬文件要有进度和失败重试，这一版设置页只展示路径，
  /// 没有提供「改」的入口（见设置页 `_MusicStorageCard` 的注释）。
  void setMusicDownloadPath(String path) {
    final next = path.trim();
    if (_settings.musicDownloadPath == next) return;
    _settings.musicDownloadPath = next;
    _save();
  }

  /// 音乐通知是否在锁屏上显示歌名。
  void setMusicShowOnLockScreen(bool visible) {
    if (_settings.musicShowOnLockScreen == visible) return;
    _settings.musicShowOnLockScreen = visible;
    _save();
  }

  /// 通知栏正文是否显示歌词（当前句 · 下一句）。
  ///
  /// 改了立刻生效：`MusicPlayerProvider` 监听 SettingsProvider，
  /// `_applySettings()` 里会重推一次通知。
  void setMusicWidgetLyric(bool enabled) {
    if (_settings.musicWidgetLyric == enabled) return;
    _settings.musicWidgetLyric = enabled;
    _save();
  }

  /// 通知栏是否显示专辑封面。
  ///
  /// 关掉时 provider 会清掉已缓存的封面字节 —— 否则每首歌几十 KB 的图
  /// 会一直躺在内存里。
  void setMusicNotificationArtwork(bool enabled) {
    if (_settings.musicNotificationArtwork == enabled) return;
    _settings.musicNotificationArtwork = enabled;
    _save();
  }

  /// 桌面歌词总开关。
  ///
  /// ⚠️ 只改设置，**不在这里要权限** —— 悬浮窗权限必须由界面层在用户点开
  /// 关的那一下触发（`DesktopLyricsService.ensurePermission()`），否则会出现
  /// 「刚启动 App 就跳系统设置页」。
  void setDesktopLyricsEnabled(bool enabled) {
    if (_settings.desktopLyricsEnabled == enabled) return;
    _settings.desktopLyricsEnabled = enabled;
    _save();
  }

  /// 桌面歌词字号（百分比 60~200）。
  void setDesktopLyricsTextScale(int percent) {
    final next = percent.clamp(60, 200);
    if (_settings.desktopLyricsTextScale == next) return;
    _settings.desktopLyricsTextScale = next;
    _save();
  }

  /// 桌面歌词颜色（ARGB 十进制）。
  void setDesktopLyricsColor(int color) {
    if (_settings.desktopLyricsColor == color) return;
    _settings.desktopLyricsColor = color;
    _save();
  }

  /// 显式设置自动朗读状态
  void setAutoSpeakResponse(bool enabled) {
    if (_settings.autoSpeakResponse != enabled) {
      _settings.autoSpeakResponse = enabled;
      _save();
    }
  }

  /// 在主界面下拉弹窗中切换选中的 API 卡片
  void selectEndpoint(ApiModelEndpoint endpoint) {
    _settings.activeEndpointId = endpoint.id;
    _settings.activeModelDisplayName = endpoint.cardName;
    _save();
  }

  /// 添加新的 API 模型卡片
  void addApiEndpoint(ApiModelEndpoint endpoint) {
    _settings.apiEndpoints.add(endpoint);
    if (_settings.apiEndpoints.length == 1) {
      _settings.activeEndpointId = endpoint.id;
      _settings.activeModelDisplayName = endpoint.cardName;
    }
    _save();
  }

  /// 更新现有 API 模型卡片
  void updateApiEndpoint(ApiModelEndpoint endpoint) {
    final idx = _settings.apiEndpoints.indexWhere((e) => e.id == endpoint.id);
    if (idx != -1) {
      _settings.apiEndpoints[idx] = endpoint;
      if (_settings.activeEndpointId == endpoint.id) {
        _settings.activeModelDisplayName = endpoint.cardName;
      }
      _save();
    }
  }

  /// 删除 API 模型卡片
  void removeApiEndpoint(String endpointId) {
    _settings.apiEndpoints.removeWhere((e) => e.id == endpointId);
    if (_settings.activeEndpointId == endpointId && _settings.apiEndpoints.isNotEmpty) {
      _settings.activeEndpointId = _settings.apiEndpoints.first.id;
      _settings.activeModelDisplayName = _settings.apiEndpoints.first.cardName;
    }
    _save();
  }

  void updateSettings(AppSettings newSettings) {
    _settings = newSettings;
    _save();
  }

  /// 更新自定义存储与缓存路径
  void updateCustomDataPath(String newPath) {
    _settings.customDataPath = newPath;
    _save();
  }

  /// 启动多端单点互斥监听（1台手机 + 1台电脑）
  void _startSessionMonitoring() {
    SyncService.instance.startSessionWatcher(
      userId: _settings.loginAccount,
      clientSessionId: _settings.clientSessionId,
      deviceType: AppSettings.currentDeviceType,
      // ⚠️ 被顶下线**一律弹窗 + 退登录，不再静默接管**（2026-11-13 定）。
      //
      // 旧的 canTakeover 自愈逻辑：服务端判定「这个设备槽位 3 分钟没活跃」时，
      // 拿本地存的账号密码自动重登把槽位抢回来。问题是**对方网络断掉时，槽位
      // 看起来也没活跃** —— 于是两台手机互相顶，服务端 version 一路涨，
      // 被顶那台还会拿已作废的 id 去请求拿到 401（2026-11-13 15:06~15:12
      // 那一串 401 就是这么来的）。用户的原话：「对面网络坏的时候，
      // 正是不该自动接管的时候。」接管这件事交给人：弹窗 → 确认 → 自己输密码。
      onKicked: (reason, canTakeover) => handleForceLogout(reason),
      onTokenSynced: _applyServerAgentToken,
      onCommand: _handleBridgeCommand,
      onOnlineChanged: _applyAgentOnline,
      onTransition: _applyBridgeTransition,
      onSettingsUpdated: () => pullCloudSettings(),
    );

    // 让 BridgeProcessManager 在自动重启时能拿到「当前有效 Token / Harness 地址」
    BridgeProcessManager.instance.tokenProvider = () async => _settings.harnessToken;
    BridgeProcessManager.instance.harnessUrlProvider = () async => _harnessUrlForBridge();

    // 推送长连接：把服务端广播的事件（设置/上下线/审批/消息）真正送到端上，
    // 轮询退化为兜底（连通时 4 秒 → 30 秒）
    SyncService.instance.onPushEvent = _handlePushEvent;
    SyncService.instance.startPushChannel(
      userId: _settings.loginAccount,
      clientSessionId: _settings.clientSessionId,
      deviceType: AppSettings.currentDeviceType,
    );
    // 文件互传：启动/登录后拉一次列表（Windows 靠这次触发对别的设备新文件的自动接收）。
    unawaited(FileTransferService.instance.refreshList(
      userId: _settings.loginAccount.trim(),
      clientSessionId: _settings.clientSessionId,
    ));

    // 已登录：开启 Android 常驻保活前台服务，确保划掉任务栏后
    // Dart isolate 仍存活，上面的会话轮询与中继长连接得以继续运行
    KeepAliveService.enableAfterLogin();

    // 启动期对齐电脑端目录；如果本机要自动拉起桥接，则**等桥接就绪后再拉**
    //（顺序错了必然拿到空目录，见 _bootstrapAgentCatalog 的注释）
    unawaited(_bootstrapAgentCatalog());
  }

  /// 启动期：先按需拉起电脑端桥接，再对齐目录。
  ///
  /// 顺序为什么关键（实测日志 2026-09-30）：
  ///   07:09:02  目录刷新: 0 个（未取到）      ← 先拉了目录
  ///   07:09:04  [Bridge] 按设置自动启动桥接    ← 2 秒后才启动桥接
  /// 而桥接「注册成功 → 推出第一份目录」还要约 4 秒（AGENTS.md §8 实测值），
  /// 所以那次拉取注定是空的。之后唯一的自动补拉路径是 `_applyAgentOnline`，
  /// 它要求在线态**发生变化** —— 本地读到的 isHarnessOnline 已经是 true 时会直接
  /// return，于是界面就停在"未取到目录"，只能手动刷新。
  /// 这里把顺序倒过来：先起桥接、等它就绪，再拉目录。
  Future<void> _bootstrapAgentCatalog() async {
    final startedBridge = await _autoStartBridgeIfEnabled();
    if (startedBridge) {
      // 桥接注册 + 推出目录约 4 秒，留 2 秒余量
      await Future.delayed(const Duration(seconds: 6));
    }
    await refreshAgentCatalog(silent: true);
  }

  /// 按设置项「启动应用时自动启动桥接」在启动/登录后拉起电脑端桥接。
  ///
  /// 仅电脑端执行 —— 手机端没有本机 python 脚本，它的"启动桥接"是下发指令给电脑端。
  /// 桥接已在运行时直接返回（幂等），避免起出第二个进程抢同一个 Token。
  ///
  /// 返回：**本次是否真的把桥接拉起来了** —— 调用方据此决定要不要等它就绪再拉目录。
  Future<bool> _autoStartBridgeIfEnabled() async {
    final isDesktop = Platform.isWindows || Platform.isMacOS || Platform.isLinux;
    if (!isDesktop || !_settings.autoStartBridgeOnLaunch) return false;
    final manager = BridgeProcessManager.instance;
    if (manager.isRunning) {
      debugPrint('[Bridge] 自动启动：桥接已在运行，跳过');
      return false;
    }
    final token = _settings.harnessToken.trim();
    if (token.isEmpty) {
      debugPrint('[Bridge] 自动启动：还没有配对 Token，跳过（登录后可手动启动一次）');
      return false;
    }
    // 等启动期的会话轮询/云端同步先跑完，避免和它们抢网络与磁盘
    await Future.delayed(const Duration(seconds: 4));
    if (!_settings.autoStartBridgeOnLaunch || manager.isRunning) return false;
    debugPrint('[Bridge] 按设置自动启动桥接（电脑端）');
    return await manager.start(token: token, harnessUrl: _harnessUrlForBridge());
  }

  /// 供 ChatProvider 订阅的"消息 / 审批"类推送事件
  void Function(String event, Map<String, dynamic> data)? chatPushHandler;

  /// 供 MusicPlayerProvider 订阅：另一台设备改了歌单 / 推送通道重连。
  /// 与 [chatPushHandler] 分开，免得互相覆盖。
  VoidCallback? musicPlaylistsChangedHandler;

  /// 分发推送通道收到的事件：设置 / 在线状态 / 强制下线在这里处理，
  /// 消息与审批转给 ChatProvider（它管着消息列表和审批卡片）。
  void _handlePushEvent(String event, Map<String, dynamic> data) {
    switch (event) {
      case 'push_connected':
        SyncService.instance.refreshPollingInterval();
        // 顺带让 ChatProvider 补拉"断线期间挂起的选择框"
        chatPushHandler?.call(event, data);
        // 断线期间别的设备可能改过歌单（红心），重连时补拉一次
        musicPlaylistsChangedHandler?.call();
        // 断线期间可能错过 file_transfers_updated 广播，重连后按服务端列表收敛
        unawaited(FileTransferService.instance.refreshList(
          userId: _settings.loginAccount.trim(),
          clientSessionId: _settings.clientSessionId,
        ));
        return;
      case 'file_transfers_updated':
        // 文件互传记录变化（created/completed/deleted/cleared）：重新拉列表，
        // Windows 端由 refreshList 内部对「别的设备发来的 ready 文件」自动下载。
        unawaited(FileTransferService.instance.handleBroadcastEvent(
          data,
          userId: _settings.loginAccount.trim(),
          clientSessionId: _settings.clientSessionId,
        ));
        return;
      case 'music_playlists_changed':
        final from = data['from']?.toString() ?? '';
        if (from.isNotEmpty && from == _settings.clientSessionId) return;
        musicPlaylistsChangedHandler?.call();
        return;
      case 'push_disconnected':
        SyncService.instance.refreshPollingInterval();
        return;
      case 'settings_updated':
        // 另一端改过设置：立刻拉一次，不必再等 4 秒轮询发现版本号变化
        unawaited(pullCloudSettings());
        return;
      case 'agent_status_change':
        // 只认自己这枚 Token。中继历史上是 `io.emit` 全服广播（推送通道又镜像了
        // 所有 io.emit），客户端此前不校验 token —— 于是**别人电脑上的桥接上下线
        // 会把本机打成在线/离线**，进而触发一次"电脑端刚上线 → 拉一次目录"。
        // 中继侧已收窄到归属账号，这里是第二道闸（旧中继 + 归属未解析时的兜底广播）。
        final eventToken = data['token']?.toString().trim() ?? '';
        final myToken = _settings.harnessToken.trim();
        if (eventToken.isNotEmpty && myToken.isNotEmpty && eventToken != myToken) {
          return;
        }
        final online = data['online'];
        if (online is bool) _applyAgentOnline(online);
        return;
      case 'force_logout':
        final targetDevice = data['deviceType']?.toString() ?? '';
        final kickedSession = data['kickedSessionId']?.toString() ?? '';
        // kickedSessionId 缺失时只能退化成按设备类型判断（服务端早期版本就没带这个字段，
        // 那会让同类型的每个实例都把自己当成被顶的那个）。现在服务端已带上，
        // 且推送目标也按设备类型过滤，不再误伤。
        final isMine = kickedSession.isNotEmpty
            ? kickedSession == _settings.clientSessionId
            : targetDevice == AppSettings.currentDeviceType;
        if (isMine) {
          final reason = data['reason']?.toString() ?? '您的账号已在另一台设备上登录，当前设备已被下线。';
          // 同 onKicked：不接管，直接弹窗退登录。
          handleForceLogout(reason);
        }
        return;
      default:
        chatPushHandler?.call(event, data);
    }
  }

  /// 服务端在每次轮询（4 秒）下发 Agent 在线状态，据此自动更新界面。
  ///
  /// 修复：手机端点「停止」后桥接确实停了，但界面仍显示"在线/停止按钮"——
  /// 因为手机无法本地探测电脑进程，此前只能手动点刷新才会更新。
  void _applyAgentOnline(bool online) {
    if (_settings.isHarnessOnline == online) return;
    final wasOffline = !_settings.isHarnessOnline;
    _settings.isHarnessOnline = online;
    if (online) _agentOnlineSince = DateTime.now();
    _save(pushToCloud: false);
    debugPrint('[Settings] Agent 在线状态更新: $online');
    // 电脑端刚上线（典型场景：先开 App，再开宿主 / 桥接）：立刻补拉一次目录，
    // 把这期间电脑端真实生效的模型 / 思考深度 / 权限对齐过来 ——
    // 否则界面会一直停在 App 自己存的旧值，用户以为"设置没同步"。
    if (online && wasOffline && _settings.isLoggedIn) {
      // 节流：刚成功拿到过目录就别再拉一次。中继的在线状态会因桥接重连/心跳
      // 抖动而反复变成 true，每次都拉一遍的结果就是快捷栏那个刷新图标一直在转，
      // 看上去就是"App 时不时闪一下、自动刷新桥接"。
      final last = _lastCatalogSuccessAt;
      if (last != null && DateTime.now().difference(last) < const Duration(seconds: 60)) {
        debugPrint('[Settings] 刚拿到过电脑端目录，本次上线不重复拉取');
      } else {
        unawaited(refreshAgentCatalog(silent: true));
      }
    }
  }

  /// 电脑端"上线"的时刻。用于区分两种"在线但目录为空"：
  /// 刚上线（多半是目录还在路上，提示"正在同步"即可）vs 已在线很久（那才需要怀疑宿主）。
  DateTime? _agentOnlineSince;
  bool get agentRecentlyCameOnline =>
      _agentOnlineSince != null &&
      DateTime.now().difference(_agentOnlineSince!) < const Duration(seconds: 20);

  /// 服务端下发的「桥接状态切换中」标记（null = 已切换完成/无切换）。
  BridgeTransition? _bridgeTransition;
  BridgeTransition? get bridgeTransition => _bridgeTransition;

  /// 当前是否有设备正在切换桥接状态（含本机或其他端发起的）。
  ///
  /// 这是**账号级**互斥：手机点了启动、电脑还没执行完的这几秒里，
  /// 电脑端界面同样必须置灰按钮，否则又点一次就会下发相反指令。
  bool get isBridgeSwitching => _bridgeTransition != null;

  /// 本机之外的另一台设备正在切换（用于提示文案）。
  bool get isBridgeSwitchingByOtherDevice =>
      _bridgeTransition != null &&
      _bridgeTransition!.by != AppSettings.currentDeviceType;

  void _applyBridgeTransition(BridgeTransition? transition) {
    final changed = (_bridgeTransition?.command != transition?.command) ||
        (_bridgeTransition?.by != transition?.by) ||
        ((_bridgeTransition == null) != (transition == null));
    _bridgeTransition = transition;
    if (changed) {
      debugPrint(
        transition == null
            ? '[Settings] 桥接状态切换完成，按钮恢复可点'
            : '[Settings] 桥接状态切换中（${transition.command} by ${transition.by}），两端按钮置灰',
      );
      notifyListeners();
    }
  }

  /// 把设置里的 Harness 地址整理成 bridge 需要的 `host:port` 形式。
  String _harnessUrlForBridge() {
    var url = _settings.harnessServiceUrl.trim();
    if (url.startsWith('http://')) {
      url = url.substring(7);
    } else if (url.startsWith('https://')) {
      url = url.substring(8);
    }
    url = url.replaceAll(RegExp(r'/+$'), '');
    return url.isEmpty ? '127.0.0.1:19387' : url;
  }

  /// 执行手机端下发的桥接控制指令（电脑端 App 收到后在本机操作脚本）。
  ///
  /// 手机点「重置 Token」时服务端会换发新 Token 并踢掉旧连接，脚本按设计退出；
  /// 随后手机排队一条 restart 指令，电脑端这里用【刚同步到的新 Token】把它拉起来。
  ///
  /// 注意：仅电脑端执行。手机端收到同样的指令必须忽略 —— 它没有本机脚本可启停。
  Future<void> _handleBridgeCommand(String command) async {
    // 仅电脑端（Android/iOS 没有本机 python 脚本可启停）
    final isDesktop =
        Platform.isWindows || Platform.isMacOS || Platform.isLinux;
    if (!isDesktop) {
      debugPrint('[Bridge] 本端非电脑端，忽略远端指令: $command');
      return;
    }
    final manager = BridgeProcessManager.instance;
    final token = _settings.harnessToken.trim();
    final harness = _harnessUrlForBridge();
    debugPrint('[Bridge] 收到远端指令: $command');
    switch (command) {
      case 'start':
        await manager.start(token: token, harnessUrl: harness);
        break;
      case 'stop':
        await manager.stop();
        break;
      case 'restart':
        await manager.restart(token: token, harnessUrl: harness);
        break;
      default:
        debugPrint('[Bridge] 未知指令，已忽略: $command');
    }
  }

  /// 服务端下发新的 Agent Token 时同步到本地并刷新界面。
  ///
  /// 该回调由会话轮询（每 4 秒）驱动，因此任一端"重新生成"后，
  /// 另一端无需重新登录即可收敛到同一枚 token，界面显示也会同步更新。
  void _applyServerAgentToken(String token) {
    final clean = token.trim();
    if (clean.isEmpty || clean == _settings.harnessToken) return;
    _settings.harnessToken = clean;
    // 服务端已是唯一真源，无需再推回去
    _save(pushToCloud: false);
    debugPrint('[Settings] 已同步服务端下发的 Agent Token');
  }

  /// 处理顶号强制下线
  void handleForceLogout(String reason) {
    if (!_settings.isLoggedIn) return;

    // 被顶下线后不应再保留"切换中"的置灰状态，否则重新登录后按钮是灰的
    _bridgeTransition = null;
    // 同时断开推送长连接，避免被踢的设备还挂在那里收事件
    SyncService.instance.stopPushChannel();
    FileTransferService.instance.resetSession();
    _settings.isLoggedIn = false;
    _save();

    if (_isShowingKickDialog) return;
    _isShowingKickDialog = true;

    final ctx = rootNavigatorKey.currentContext;
    if (ctx != null) {
      showDialog(
        context: ctx,
        barrierDismissible: false,
        builder: (dialogCtx) => PopScope(
          canPop: false,
          child: AlertDialog(
            title: const Row(
              children: [
                Icon(Icons.warning_amber_rounded, color: Colors.orange, size: 26),
                SizedBox(width: 8),
                Text('账号已下线', style: TextStyle(fontWeight: FontWeight.bold, fontSize: 18)),
              ],
            ),
            content: Text(
              reason.isNotEmpty
                  ? reason
                  : '您的账号已在另一台${AppSettings.currentDeviceType == 'mobile' ? '手机' : '电脑'}上登录，当前设备已被下线。如非本人操作，请及时修改密码。',
              style: const TextStyle(fontSize: 14, height: 1.5),
            ),
            actions: [
              // 按钮文案只关弹窗、不做登录（登录由用户在登录页自己发起）——
              // 写成「重新登录」会让人以为点了就会自动重登（用户 2026-11-03 实测踩到）。
              FilledButton(
                onPressed: () {
                  _isShowingKickDialog = false;
                  Navigator.of(dialogCtx).pop();
                },
                child: const Text('确认'),
              ),
            ],
          ),
        ),
      ).then((_) {
        _isShowingKickDialog = false;
        // ⚠️ 弹窗关掉后**必须主动回登录页**。
        //
        // 以前不需要：main.dart 的 home 是 `isLoggedIn ? ChatScreen : LoginScreen`，
        // 这里把 `isLoggedIn` 置 false 后 MaterialApp 会重建 home、自动落回登录页。
        // 2026-11-13 修 #19（启动页开关一点就跳走）时把 home 固定成了 SplashScreen，
        // 那条隐式依赖就断了 —— 表现成「被顶下线后只弹个窗，点确认仍停在聊天页、
        // 账号没退」（用户 2026-11-13 实测）。
        final nav = rootNavigatorKey.currentState;
        if (nav != null) {
          nav.pushAndRemoveUntil(
            MaterialPageRoute(builder: (_) => const LoginScreen()),
            (route) => false,
          );
        }
      });
    } else {
      _isShowingKickDialog = false;
    }
  }

  /// 远程服务端登录（支持 1 手机 + 1 电脑互斥限制）
  Future<Map<String, dynamic>> loginWithServer(String account, String password) async {
    final cleanAccount = account.trim();
    if (cleanAccount.isEmpty || password.isEmpty) {
      return {'success': false, 'message': '请输入账号与密码'};
    }

    // 登录时生成全新唯一的 clientSessionId。
    //
    // 注意：这里只生成，**不落盘**，要等服务端真的登记成功（见下方 success 分支）才写。
    // 曾经的写法是"先生成本地 id，再发登录请求"，于是请求失败（中继重启/断网）时
    // 会走下面的"离线登录"兜底并把新 id 持久化 —— 这个 id 服务端从没见过，
    // 之后每次 check-session / 推送握手都被判成"已在另一台设备登录"，用户看到的是
    // 每次启动都弹「账号已下线」的假顶号（本地 ef7da695… vs 中继 33da7e49… 即此例）。
    final newSessionId = const Uuid().v4();

    final res = await SyncService.instance.loginWithServer(
      username: cleanAccount,
      password: password,
      clientSessionId: newSessionId,
      deviceType: AppSettings.currentDeviceType,
      // CAS：带上本地上次拿到的槽位版本；首次登录是 0。
      // 服务端只接受与槽位一致的版本，对不上就回 409 让我们用新版本重试
      // —— 这样「发出更早、到得更晚」的旧请求不会把刚登录的设备顶掉。
      baseVersion: _settings.sessionVersion,
    );

    if (res['success'] == true) {
      // 服务端已把本次会话写进 active_sessions，本地才跟着换 id，两边始终一致
      _settings.clientSessionId = newSessionId;
      // 存下这次的槽位版本，下次登录作为 baseVersion
      final v = res['version'];
      if (v is int) _settings.sessionVersion = v;
      _settings.loginAccount = cleanAccount;
      // ⚠️ 不再保存密码（2026-11-13）：密码只用这一次，不落盘、不上云。
      // 以前这里写 `_settings.accountPassword = password`，是为了「离线登录」兜底，
      // 而那条兜底已删除 —— 它同时是本地明文密码的唯一理由。
      _settings.isLoggedIn = true;
      final previousSettings = _settings;
      await StorageService.instance.openAccountScope(cleanAccount);
      final scopedSettings = StorageService.instance.loadSettingsFromBox(
        Hive.box('settings_box_${StorageService.scopeForAccount(cleanAccount)}'),
      );
      _settings = scopedSettings ?? (AppSettings()
        ..customDataPath = previousSettings.customDataPath
        ..musicDownloadPath = previousSettings.musicDownloadPath
        ..harnessServiceUrl = previousSettings.harnessServiceUrl);
      _settings
        ..loginAccount = cleanAccount
        ..clientSessionId = newSessionId
        ..isLoggedIn = true
        ..sessionVersion = res['version'] is int
            ? res['version'] as int
            : _settings.sessionVersion;
      _save(pushToCloud: false);

      // 启动心跳多端互斥监听
      _startSessionMonitoring();

      // 异步拉取云端设置；若云端已有配置则合并，否则同步推送当前配置至云端
      pullCloudSettings().then((_) {
        _debouncePushSettings();
      });

      return {'success': true};
    } else {
      // 服务端不可达 / 校验失败：如实返回失败，让用户看到"连接不到服务器"。
      //
      // ⚠️ 这里曾有一条「本地已存过同账号密码就放行」的离线登录兜底，2026-11-13 删除。
      // 它是修「每次重启 App 都弹账号已下线」时塞进去的补丁（提交 6b15e3e，2026-09-27），
      // 不是被设计的功能：中继一挂，"登录"能成功，但之后每轮同步全部失败，只能看本地旧消息
      // —— 那正是用户说的「空壳」。而且它是「本地保存明文密码」的唯一理由，删掉它，
      // 密码就真的只用一次。
      return {
        'success': false,
        'message': res['message'] ?? '连接不到服务器，请检查网络后重试',
      };
    }
  }

  // 2026-11-13 删除 `_trySilentTakeover()` 与 `_lastTakeoverAt`：
  // 被顶下线不再自动重登接管（理由见 `_startSessionMonitoring` 里 onKicked 处的注释）。
  // 现在的行为是：弹窗 → 确认 → 回登录页 → 由用户自己输密码。

  /// 远程服务端注册。
  ///
  /// ⚠️ **已废弃，且调用它必定失败**（2026-10-02 起）：服务端 `/api/register`
  /// 现在要求 `email` + `code`（邮箱验证码），并强制 Cloudflare Turnstile。
  /// 注册已统一移到**官网**，App 登录页只留「前往官网注册」的跳转。
  /// 保留仅为不破坏自建部署分支，新代码不要调用。
  @Deprecated('注册已移到官网（需邮箱验证码 + Turnstile），App 内调用必定失败')
  Future<Map<String, dynamic>> registerWithServer({
    required String account,
    required String userName,
    required String password,
  }) async {
    final cleanAccount = account.trim();
    if (cleanAccount.isEmpty || password.isEmpty) {
      return {'success': false, 'message': '账号与密码不能为空'};
    }

    final res = await SyncService.instance.registerWithServer(
      username: cleanAccount,
      password: password,
    );

    if (res['success'] == true) {
      _settings.userName = userName.trim().isNotEmpty ? userName.trim() : '用户_$cleanAccount';
      // 注册成功后自动执行登录
      return await loginWithServer(cleanAccount, password);
    } else {
      return {
        'success': false,
        'message': res['message'] ?? '注册失败，该用户名可能已被占用',
      };
    }
  }

  /// 本地兼容单机快速登录
  bool login(String account, String password) {
    if (_settings.loginAccount.isEmpty) {
      return false;
    }
    if (_settings.loginAccount == account &&
        (_settings.accountPassword.isEmpty || _settings.accountPassword == password)) {
      _settings.isLoggedIn = true;
      _save();
      _startSessionMonitoring();
      return true;
    }
    return false;
  }

  /// 用户注册 (兼容本地模式)
  void register({
    required String account,
    required String userName,
    required String password,
  }) {
    _settings.loginAccount = account.trim();
    _settings.userName = userName.trim().isNotEmpty ? userName.trim() : '用户_${account.trim()}';
    _settings.accountPassword = password;
    _settings.isLoggedIn = true;
    _save();
    _startSessionMonitoring();
  }

  /// 退出登录
  void logout() {
    SyncService.instance.logoutServer(
      username: _settings.loginAccount,
      clientSessionId: _settings.clientSessionId,
      deviceType: AppSettings.currentDeviceType,
    );
    SyncService.instance.stopSessionWatcher();
    FileTransferService.instance.resetSession();

    // 已退出登录：关闭常驻保活，避免未登录状态仍占着前台服务与常驻通知
    KeepAliveService.stop();

    _settings.isLoggedIn = false;
    StorageService.instance.saveAuthSettings(_settings);
    unawaited(StorageService.instance.closeAccountScope());
    notifyListeners();
  }

  /// 更新 Agent 执行配置
  void updateAgentExecutionOptions({
    String? reasoningEffort,
    String? permission,
    String? model,
    String? workspace,
    String? sessionId,
  }) {
    if (reasoningEffort != null) _settings.agentReasoningEffort = reasoningEffort;
    if (permission != null) _settings.agentPermission = permission;
    if (model != null) _settings.agentModel = model;
    if (workspace != null) _settings.targetWorkspace = workspace;
    if (sessionId != null) _settings.targetSessionId = sessionId;
    _save();
  }

  /// 刷新本地 Agent 连接状态
  Future<bool> refreshAgentStatus() async {
    // 服务端 /api/agent/status 会校验 token 归属（userId 必须是当前登录账号）；
    // 以前这里没传 userId，被 401 拒绝后 catch 兜成 false —— 桥接明明在线，
    // 界面却一直显示「桥接离线」。与 fetchAgentWorkspacesAndSessions 保持一致传 loginAccount。
    final isOnline = await SyncService.instance.checkAgentStatus(
      _settings.harnessToken,
      userId: _settings.loginAccount,
    );
    if (_settings.isHarnessOnline != isOnline) {
      _settings.isHarnessOnline = isOnline;
      _save();
    }
    return isOnline;
  }

  /// 获取本地 Agent 工作区与会话列表
  Future<Map<String, dynamic>> fetchAgentWorkspacesAndSessions() async {
    // 带上当前登录账号：服务端据此校验该 Token 是否属于本账号（防止越权访问他人电脑）
    final data = await SyncService.instance.getAgentSessions(
      _settings.harnessToken,
      userId: _settings.loginAccount,
    );
    final requestOk = data['ok'] == true;
    // 只有服务端**明确**说"电脑端不在线"才改本地在线标记。
    // 请求本身失败（断网/中继抖动/超时）不改 —— 否则一次抖动就把界面打成
    // "离线"，还弹"请确认电脑端桥接在线"，把用户指向错误的方向。
    if (requestOk) {
      final isOnline = data['online'] == true;
      if (_settings.isHarnessOnline != isOnline) {
        _settings.isHarnessOnline = isOnline;
        _save();
      }
    }
    _lastCatalogError = requestOk ? (data['error']?.toString() ?? '') : (data['error']?.toString() ?? '请求失败');
    _lastCatalogOnline = data['online'] == true;
    return data;
  }

  /// 最近一次目录刷新的失败原因（空 = 没失败）；供界面给出准确提示。
  String _lastCatalogError = '';
  String get lastCatalogError => _lastCatalogError;

  /// 服务端最近一次是否报告"电脑端在线"（用于区分"离线"和"在线但没取到"）。
  bool _lastCatalogOnline = false;
  bool get lastCatalogOnline => _lastCatalogOnline;

  // ==================== 电脑端工作区 / 会话目录缓存 ====================
  //
  // 放在 Provider 里而不是设置页的 State：设置页每次重建都会用假的预设值
  // （'deepseek-agent' 等）初始化，用户返回再进来就看到一堆并不存在的选项，
  // 选中后又把假目录发给 Agent，任务自然失败。目录只应由电脑端宿主提供，
  // 取不到就保持为空 —— 界面上就是个空白框，而不是编一个出来。

  List<String> _agentWorkspaces = [];
  List<Map<String, dynamic>> _agentSessions = [];
  List<Map<String, dynamic>> _agentModels = [];
  bool _agentCatalogLoaded = false;
  bool _agentCatalogLoading = false;

  /// 电脑端真实存在的工作区列表（未取到过则为空）。
  List<String> get agentWorkspaces => List.unmodifiable(_agentWorkspaces);

  /// 电脑端真实存在的会话列表（每条含 id / title / workspace）。
  List<Map<String, dynamic>> get agentSessions => List.unmodifiable(_agentSessions);

  /// 电脑端真实可用的模型（每条含 id / name / provider / reasoningEfforts）。
  List<Map<String, dynamic>> get agentModels => List.unmodifiable(_agentModels);

  /// 某个模型支持的思考档位。
  ///
  /// 三种情况必须分开，混在一起的后果是切模型必失败（2026-12-06 的 502）：
  /// - 模型在目录里、`reasoningEfforts` 非空 → 用宿主声明的档位；
  /// - 模型在目录里、字段为空或缺失 → **返回空列表**，表示"这个模型不支持调档"。
  ///   调用方据此**不发 `reasoningEffort` 字段**（不是塞四档让宿主回
  ///   `does not support reasoning effort "max"` 再被转成 502）；
  /// - 模型不在目录里（目录还没拉回来）→ 才退回宿主通用四档。
  List<String> reasoningEffortsFor(String modelId) {
    final id = modelId.trim();
    if (id.isEmpty) return const ['off', 'low', 'high', 'max'];
    for (final m in _agentModels) {
      if (m['id']?.toString() == id) {
        final efforts = m['reasoningEfforts'];
        if (efforts is List && efforts.isNotEmpty) {
          return efforts.map((e) => e.toString()).toList();
        }
        // 在目录里但没声明支持任何档位 = 不支持调档，不是"全支持"
        return const [];
      }
    }
    // 目录还没拉到：沿用宿主当前部署的通用四档（见 /v1/models）
    return const ['off', 'low', 'high', 'max'];
  }

  /// 思考档位的中文标签（一处定义，聊天输入区与智能体快捷栏共用）。
  static const Map<String, String> reasoningEffortLabels = {
    'off': '关闭思考',
    'low': '思考·低',
    'medium': '思考·中',
    'high': '思考·高',
    'max': '思考·最高',
  };

  static String reasoningEffortLabel(String effort) =>
      reasoningEffortLabels[effort] ?? effort;

  /// 模型显示名。
  static String agentModelLabel(Map<String, dynamic> model) {
    final name = model['name']?.toString().trim() ?? '';
    final id = model['id']?.toString().trim() ?? '';
    if (name.isEmpty) return id;
    return name == id ? id : '$name ($id)';
  }

  /// 是否成功取到过一次目录（用于区分"还没取"与"取到空"）。
  bool get agentCatalogLoaded => _agentCatalogLoaded;
  bool get agentCatalogLoading => _agentCatalogLoading;

  /// 会话显示名：优先标题，其次 id。
  static String agentSessionLabel(Map<String, dynamic> session) {
    final title = session['title']?.toString().trim() ?? '';
    if (title.isNotEmpty) return title;
    final id = session['id']?.toString().trim() ?? '';
    return id.isEmpty ? '未命名会话' : id;
  }

  /// 按当前工作区过滤会话（工作区为空则返回全部）。
  List<Map<String, dynamic>> sessionsForWorkspace(String workspace) {
    final ws = workspace.trim();
    if (ws.isEmpty) return agentSessions;
    return _agentSessions.where((s) {
      final sw = s['workspace']?.toString().trim() ?? '';
      return sw.isEmpty || sw == ws;
    }).toList();
  }

  /// 宿主真实存在的权限预设（由插件 `/v1/permission-presets` 确认）。
  ///
  /// 采纳会话真值时要过滤：宿主在"当前沙箱/审批策略不匹配任何预设"时会报 `custom`，
  /// 它并不是可以下发的预设名，照抄过来只会让之后每一轮下发都失败一次。
  static const Set<String> agentPermissionPresets = {
    'read-only',
    'workspace-write',
    'danger-full-access',
  };

  /// 采纳电脑端会话**真实生效**的模型 / 思考深度 / 权限预设。
  ///
  /// 为什么需要：这三项此前在 App 里**只写不读** —— 启动时界面显示的是 App 自己存的
  /// 旧值（默认 high / workspace-write / deepseek-v4-flash），与宿主会话里实际生效的
  /// 档位对不上（用户看到"深度=高"，电脑端其实是最高）；更糟的是下一条消息还会把这个
  /// 旧值**推回** 宿主，把用户在电脑端调好的设置覆盖掉。
  ///
  /// 只对**当前目标会话**采纳：消息实际发进哪个会话，就以那个会话的真值为准。
  /// 没选会话时（"新建会话"模式）App 的值就是准的——新会话本来就按 App 下发的值创建，
  /// 此时若拿别的会话去覆盖，反而会把用户刚改的档位打回去。
  ///
  /// 只读回、**不回推**：避免读→写→再读的来回覆盖。
  /// 字段缺失（老插件 / 老桥接）时保持原值，绝不拿空值覆盖用户设置。
  void _adoptAgentStateFromSession() {
    if (_agentSessions.isEmpty) return;

    // 刚保存过设置（用户在下拉里改档位、跑 /effort、云端漫游合并…）就先不采纳：
    // 那条改动可能正在下发给电脑端，此刻读到的投影还是旧值，会把界面打回去。
    if (DateTime.now().difference(_lastSettingsSaveAt) < const Duration(seconds: 8)) {
      debugPrint('[Settings] 刚保存过设置，本轮跳过电脑端状态对齐');
      return;
    }

    final target = _settings.targetSessionId.trim();
    Map<String, dynamic>? row;
    if (target.isNotEmpty) {
      for (final s in _agentSessions) {
        final id = (s['id'] ?? s['sessionId'])?.toString().trim() ?? '';
        if (id == target) {
          row = s;
          break;
        }
      }
    }

    final realModel = row?['model']?.toString().trim() ?? '';
    final realEffort = row?['reasoningEffort']?.toString().trim() ?? '';
    final realPermission = row?['permission']?.toString().trim() ?? '';

    var changed = false;

    // 1) 模型：以电脑端会话为准。另外，若 App 存的模型在电脑端目录里根本不存在
    //    （典型：宿主重启后旧模型下线，如 deepseek-v41-flash），**无论有没有选中会话**
    //    都必须换掉 —— 否则下一条消息会带着这个不存在的模型名去请求，电脑端直接 404，
    //    手机上只看到一句含糊的"本地服务连接失败"。
    final catalogIds = _agentModels
        .map((m) => m['id']?.toString().trim() ?? '')
        .where((e) => e.isNotEmpty)
        .toList();
    // 用户刚手动选过模型：保护窗口内以用户选择为准，不被会话里的旧值覆盖
    final pickedRecently = _agentModelPickedAt != null &&
        DateTime.now().difference(_agentModelPickedAt!) < const Duration(seconds: 60);
    var nextModel = (realModel.isNotEmpty && !pickedRecently) ? realModel : _settings.agentModel.trim();
    if (catalogIds.isNotEmpty && !catalogIds.contains(nextModel)) {
      debugPrint('[Settings] 当前模型 "$nextModel" 不在电脑端目录中，改用目录首个模型');
      nextModel = catalogIds.first;
    }
    if (nextModel.isNotEmpty && nextModel != _settings.agentModel) {
      _settings.agentModel = nextModel;
      changed = true;
    }

    if (row != null) {
      // 2) 思考深度：会话真值优先；缺失或该模型不支持时收敛到模型声明的档位
      final allowed = reasoningEffortsFor(_settings.agentModel);
      var nextEffort = realEffort.isNotEmpty ? realEffort : _settings.agentReasoningEffort;
      if (allowed.isNotEmpty && !allowed.contains(nextEffort)) {
        nextEffort = allowed.contains('high') ? 'high' : allowed.first;
      }
      if (nextEffort.isNotEmpty && nextEffort != _settings.agentReasoningEffort) {
        _settings.agentReasoningEffort = nextEffort;
        changed = true;
      }

      // 3) 权限预设：同样以会话真值为准，但只认真实存在的预设名（过滤 custom 这类派生值）
      if (realPermission.isNotEmpty &&
          agentPermissionPresets.contains(realPermission) &&
          realPermission != _settings.agentPermission) {
        _settings.agentPermission = realPermission;
        changed = true;
      }
    }

    if (changed) {
      debugPrint('[Settings] 已按电脑端会话对齐：模型=${_settings.agentModel} '
          '深度=${_settings.agentReasoningEffort} 权限=${_settings.agentPermission}');
      // 派生值不推云端：否则两端会为了"谁是准的"反复写一遍
      _save(pushToCloud: false);
    }
  }

  /// 正在进行的刷新（并发调用复用同一次，不要把"正在刷"当成"失败"）。
  ///
  /// 曾经的写法是开头 `if (_agentCatalogLoading) return false;`：
  /// 用户在自动刷新（尤其是带重试的那次，窗口最长约 10 秒）期间点刷新，
  /// 会立刻拿到 false，界面据此弹出"没取到目录"——纯属误报。
  Future<bool>? _agentCatalogPending;

  /// 用户最近一次手动选模型的时刻（防止目录同步把选择改回会话旧值）。
  DateTime? _agentModelPickedAt;

  /// 模型选择器在用户手动选模型时调用。
  void markAgentModelPicked() => _agentModelPickedAt = DateTime.now();

  /// 「用户主动点刷新」才为 true —— 界面**只在这个窗口转圈**。
  ///
  /// 自动刷新（电脑端刚上线、启动时对齐）以前也复用 `_agentCatalogLoading`，
  /// 于是那个刷新图标会无缘无故地转一下 —— 用户看到的就是"App 时不时闪一下"。
  /// 后台刷新本来就该是无声的。
  bool _agentCatalogUserLoading = false;

  /// 最近一次**成功**取到目录的时刻（用于给"刚上线就补拉"节流）。
  DateTime? _lastCatalogSuccessAt;

  /// 拉取一次电脑端工作区与会话，并缓存下来供设置页与聊天快捷栏共用。
  ///
  /// 两个针对"电脑端刚上线"的处理（实测：桥接从注册成功到推出第一份目录约 4 秒）：
  /// - **在线但目录为空时自动重试**，最多 2 次（等 2 秒、3 秒），用户不必手点第二次；
  /// - **取不到时保留上一次的目录**，不要把一个暂时取不到的目录清空成空白，
  ///   否则用户看到的是"目录凭空消失"，而不是"暂时没拿到"。
  Future<bool> refreshAgentCatalog({bool silent = true}) {
    if (!silent && !_agentCatalogUserLoading) {
      _agentCatalogUserLoading = true;
      notifyListeners();
    }
    final pending = _agentCatalogPending;
    if (pending != null) {
      debugPrint('[Settings] 已有一次目录刷新在进行，复用其结果');
      return silent ? pending : pending.whenComplete(_endUserCatalogLoading);
    }
    final future = _refreshAgentCatalogInner(silent: silent);
    _agentCatalogPending = future;
    final wrapped = future.whenComplete(() {
      if (identical(_agentCatalogPending, future)) _agentCatalogPending = null;
    });
    return silent ? wrapped : wrapped.whenComplete(_endUserCatalogLoading);
  }

  void _endUserCatalogLoading() {
    if (!_agentCatalogUserLoading) return;
    _agentCatalogUserLoading = false;
    notifyListeners();
  }

  /// 界面的刷新按钮据此转圈：只反映"用户点的那一次"。
  bool get agentCatalogUserLoading => _agentCatalogUserLoading;

  Future<bool> _refreshAgentCatalogInner({required bool silent}) async {
    _agentCatalogLoading = true;
    try {
      var res = await fetchAgentWorkspacesAndSessions();
      var wsList = _parseWorkspaces(res);
      var sessList = _parseSessions(res);
      var modelList = _parseModels(res);

      // 电脑端在线却什么都没拿到 → 极可能是"刚注册、首份目录还在路上"，
      // 这不是失败，等两拍再问一次。
      for (var retry = 0; retry < 2; retry++) {
        final onlineButEmpty = _lastCatalogOnline && wsList.isEmpty && sessList.isEmpty;
        if (!onlineButEmpty) break;
        await Future.delayed(Duration(seconds: retry == 0 ? 2 : 3));
        res = await fetchAgentWorkspacesAndSessions();
        wsList = _parseWorkspaces(res);
        sessList = _parseSessions(res);
        modelList = _parseModels(res);
      }

      final gotContent = wsList.isNotEmpty || sessList.isNotEmpty;
      if (gotContent) {
        _agentWorkspaces = wsList;
        _agentSessions = sessList;
        _lastCatalogSuccessAt = DateTime.now();
      } else if (!_agentCatalogLoaded) {
        // 从来没取到过：保持空白（不要给假目录），界面据此显示"未取到"
        _agentWorkspaces = const [];
        _agentSessions = const [];
      } else {
        debugPrint('[Settings] 本次没取到目录，保留上一次缓存（${_agentWorkspaces.length} 个工作区）');
      }
      if (modelList.isNotEmpty) _agentModels = modelList;
      // 取到电脑端目录后，顺手把电脑端**真实生效**的模型 / 思考深度 / 权限对齐过来
      _adoptAgentStateFromSession();
      // 只有真的取到内容才算"已加载"，避免把一次失败当成"电脑上确实没有"
      _agentCatalogLoaded = _agentCatalogLoaded || gotContent;
      debugPrint('[Settings] 目录刷新: ${wsList.length} 个工作区 / ${sessList.length} 个会话 / '
          '${modelList.length} 个模型${_agentCatalogLoaded ? "" : "（未取到，界面保持空白）"}');
      notifyListeners();
      return gotContent;
    } catch (e) {
      debugPrint('[Settings] refreshAgentCatalog 失败: $e');
      _lastCatalogError = '$e';
      if (!silent) rethrow;
      return false;
    } finally {
      _agentCatalogLoading = false;
    }
  }

  List<String> _parseWorkspaces(Map<String, dynamic> res) =>
      (res['workspaces'] as List<dynamic>?)
          ?.map((e) => e.toString().trim())
          .where((e) => e.isNotEmpty)
          .toList() ??
      <String>[];

  List<Map<String, dynamic>> _parseSessions(Map<String, dynamic> res) =>
      (res['sessions'] as List<dynamic>?)
          ?.whereType<Map>()
          .map((e) => Map<String, dynamic>.from(e))
          .toList() ??
      <Map<String, dynamic>>[];

  List<Map<String, dynamic>> _parseModels(Map<String, dynamic> res) =>
      (res['models'] as List<dynamic>?)
          ?.whereType<Map>()
          .map((e) => Map<String, dynamic>.from(e))
          .toList() ??
      <Map<String, dynamic>>[];

  /// 2026-12-30：新建会话的详细结果（成功带 sessionId，失败带真实原因）。
  Future<({String? sessionId, String? error})> createAgentSessionOnPcDetailed({
    String workspace = '',
    String title = '',
    String model = '',
    bool refreshCatalog = true,
  }) async {
    final result = await SyncService.instance.createAgentSessionDetailed(
      token: _settings.harnessToken,
      userId: _settings.loginAccount,
      workspace: workspace.trim(),
      title: title.trim(),
      model: model.trim(),
    );
    final sessionId = result.sessionId;
    if (sessionId == null || sessionId.isEmpty) {
      return (sessionId: null, error: result.error ?? '新建会话失败');
    }
    if (refreshCatalog) {
      await refreshAgentCatalog();
    } else {
      // 新建空白 DSH 草稿不需要等目录刷新（DSH 目录里 blank 会话本来就不出现），
      // 后台刷即可，避免点「＋」后卡在等待两次网络往返上。
      unawaited(refreshAgentCatalog());
    }
    return (sessionId: sessionId, error: null);
  }

  /// 在电脑端新建一个会话，成功后刷新目录并返回新会话 id（失败返回 null）。
  Future<String?> createAgentSessionOnPc({
    String workspace = '',
    String title = '',
    String model = '',
    bool refreshCatalog = true,
  }) async {
    final result = await createAgentSessionOnPcDetailed(
      workspace: workspace,
      title: title,
      model: model,
      refreshCatalog: refreshCatalog,
    );
    return result.sessionId;
  }

  /// 从云端拉取配置并合并
  ///
  /// [allowEqualVersion]（2026-12-20）：本机推送成功后主动回拉时传 true ——
  /// 服务端版本此时已等于本机写回的 settingsUpdatedAt，但云端那份可能还合进了
  /// 另一台先推的字段；只要本地没有未推改动，版本相等也采纳云端这份。
  Future<void> pullCloudSettings({bool allowEqualVersion = false}) async {
    if (!_settings.isLoggedIn || _settings.loginAccount.trim().isEmpty || _settings.loginAccount.trim() == 'guest') {
      return;
    }
    try {
      final cloud = await SyncService.instance.pullSettings(
        userId: _settings.loginAccount,
        clientSessionId: _settings.clientSessionId,
      );
      if (cloud != null) {
        cloud.isLoggedIn = true;
        cloud.loginAccount = _settings.loginAccount;
        cloud.accountPassword = _settings.accountPassword;
        cloud.clientSessionId = _settings.clientSessionId;

        // 保留本地私密 API Key 与语音 Key，避免云端脱敏空值覆盖本地凭证
        for (final cloudEp in cloud.apiEndpoints) {
          final localMatches = _settings.apiEndpoints.where(
            (e) => e.id == cloudEp.id || e.modelName == cloudEp.modelName,
          );
          if (localMatches.isNotEmpty) {
            final localEp = localMatches.first;
            if (cloudEp.apiKey.trim().isEmpty && localEp.apiKey.trim().isNotEmpty) {
              cloudEp.apiKey = localEp.apiKey;
            }
          }
        }
        if (cloud.asrApiKey.trim().isEmpty && _settings.asrApiKey.trim().isNotEmpty) {
          cloud.asrApiKey = _settings.asrApiKey;
        }

        // 配对 Token 以【服务端】为准：服务端是唯一真源，它会在首次同步时采纳
        // 客户端带来的 token、之后保持稳定。此前"以本地为准"会导致多端各持一份、
        // 永远无法收敛（桌面端点启动用桌面 token、手机用自己的 token → 互相看不到）。
        final serverToken = cloud.harnessToken.trim();
        final localToken = _settings.harnessToken.trim();
        if (serverToken.length >= 16 && serverToken != kLegacyDefaultAgentToken) {
          cloud.harnessToken = serverToken;
        } else if (localToken.length >= 16 && localToken != kLegacyDefaultAgentToken) {
          // 服务端还没有（首次同步）：保留本地值，并立即推给服务端固化为真源
          cloud.harnessToken = localToken;
          Future.microtask(() {
            SyncService.instance.pushSettings(
              userId: cloud.loginAccount,
              settings: _settings,
              clientSessionId: _settings.clientSessionId,
            );
          });
        } else {
          cloud.harnessToken = generateAgentPairingToken();
        }

        // 在线状态是本机运行时事实：云端那份是**上一次推送时的旧值**（中继启动期
        // 尤其容易是 false，实测生产库里就恒为 false）。以前这里整份覆盖，于是
        // 每次云端漫游/推送回拉都把本地"在线"打成"离线"，下一轮轮询再打回"在线" ——
        // 客户端据此判定"电脑端刚上线"，又去拉一次目录（App 时不时闪一下的根因）。
        // 注意：中继与 pushSettings 两侧也已不再上传/存储这个字段，这里是第三道闸。
        final keepHarnessOnline = _settings.isHarnessOnline;

        // 该不该用云端这一份覆盖本地？看**版本号**（服务端毫秒时间戳）。
        //
        // 2026-10-23 定的规则：设置同步的目的就是「另一台跟着变」，
        // 所以云端更新时**整份覆盖，空值也覆盖**（「我主动清空了」也是合法改动）。
        // 唯一的例外是「本地刚改完、推送还在路上」——那一瞬间云端还是旧的，
        // 无条件覆盖会把用户刚改的冲回去（表现成改完又变回来）。
        //
        // 所以判据只有一条：云端版本 > 本地版本才覆盖。
        //   · 云端从没设过（0）→ 本地新 → 不动，等本机把自己那份推上去；
        //   · 两台都改过 → 版本大的赢（服务端时钟是唯一时钟，不受设备时差影响）。
        final cloudVersion = cloud.settingsUpdatedAt;
        final localVersion = _settings.settingsUpdatedAt;
        // 本地有**还没推上去的改动**时，绝不能用云端覆盖本地 ——
        // 一是历史形状「离线改了设置、恢复后一联网就被打回原值」；
        // 二是 2026-12-20 取消设置编辑锁后新露出的窄竞态：本机刚改完还在 1.2 秒防抖里，
        // 另一台的推送广播先到，这里若整份套云端就会把本机刚改的冲掉。
        // `_pendingLocalEdits` 记本机未推改动（只在拿到过云端基线后才算数，否则
        // 新设备首拉仍以云端为准）；`pendingSettingsPush` 是旧版遗留标记，一并认。
        // 这种情况下面会走"不覆盖 + 回推本地"，让云端收敛到两边合并后的那份。
        final hasUnpushedLocalEdits = StorageService.instance.pendingSettingsPush ||
            (_pendingLocalEdits && _cloudSettingsPulledOnce);
        // 2026-12-20：`allowEqualVersion` —— 本机推送成功后主动回拉一次。此时服务端版本
        // 已经等于本机写回的 settingsUpdatedAt，但服务端那份可能还合进了另一台先推的字段；
        // 只在没有任何未推改动时才允许「版本相等也采纳」，避免冲掉刚改的东西。
        final didApplyCloud = !hasUnpushedLocalEdits &&
            (cloudVersion > localVersion ||
                (allowEqualVersion && cloudVersion > 0 && cloudVersion == localVersion));
        if (didApplyCloud) {
          _settings = cloud;
          // 本地已整份换成云端这份，没有未推改动了。
          _pendingLocalEdits = false;
        } else {
          // 不覆盖本地，但要把本机的值推上去，让云端收敛到本地这一份。
          // （否则本机永远停在"本地新、云端旧"，另一台就永远是旧的。）
          debugPrint(
            '[Settings] 跳过云端覆盖：cloud=$cloudVersion <= local=$localVersion'
            '${hasUnpushedLocalEdits ? "（本地有未推送改动）" : ""}，保留本地并等推送',
          );
          // 这里不再设 "待补推" 标记：允许离线改+暂存那条路已经废弃（改成推送失败
          // 就回滚）。旧版待补推标记已废弃。
          // 这种情况下的本地值会在随后的 _pushSettingsGated 里作为 delta 推上去。
        }
        _settings.isHarnessOnline = keepHarnessOnline;

        // 用云端**实际持有**的图像内容校准"已上云指纹"。
        //
        // _pushedMediaHashes 是实例字段，App 一重启就清空；此前冷启动后的第一次推送
        // 会把全部图像字段原样重传（实测四个字段合计 525 KB，占云端设置的 99.6%）。
        // 而这次 pull 到的 cloud 里正好带着云端持有的那些 base64 —— 按它记指纹，
        // 后续推送即可正确省略，不需要服务端配合；也不会误判：云端真被清空时
        // 这里读到空值，指纹不记录，图片照常重传。
        for (final key in AppSettings.mediaSettingKeys) {
          final value = _mediaValueOf(key);
          if (value.isNotEmpty) {
            _pushedMediaHashes[key] = _contentFingerprint(value);
          } else {
            _pushedMediaHashes.remove(key);
          }
        }

        // 字段级增量推送的指纹基线也要跟着对齐到"刚拉到的那份"。
        //
        // ⚠️ **只在真的用云端覆盖了本地时才对齐**。没覆盖时（本地更新 / 有未推改动）
        // 本地才是权威，基线必须保持"落后"状态，让下一次推送把本地这份整份发上去；
        // 若这时对齐，delta 会算成空集，用户刚改的东西永远推不出去。
        if (didApplyCloud) {
          _pushedFieldHashes
            ..clear()
            ..addAll({
              for (final entry in _settings.toCloudMap().entries)
                entry.key: _valueFingerprint(entry.value),
            });
        }

        // 走到这里说明 pull 成功了 —— 云端真值已经拿到（覆盖或不覆盖都已裁决完毕）。
        // 从这一刻起才允许推送：之前 `_pushSettingsGated` 会拒绝一切推送，
        // 防止用"新设备的默认值"把云端已有配置整份盖掉。
        _cloudSettingsPulledOnce = true;
        // 刷新回滚目标：以这次拉到的为准（此时本地要么等于云端，要么是有意保留的本地版）。
        _lastSyncedSnapshot = _snapshotOf(_settings);
        // 老版本会在推失败时落一个"待补推"标记；那条路已废弃，顺手清掉，
        // 免得它让 hasUnpushedLocalEdits 永远为真、把云端覆盖永久挡住。
        if (StorageService.instance.pendingSettingsPush) {
          await StorageService.instance.setPendingSettingsPush(false);
        }

        _save(pushToCloud: false);
      }
    } catch (e) {
      debugPrint('[SettingsProvider] pullCloudSettings error: $e');
    }
  }

  /// 防抖推送配置至云端
  void _debouncePushSettings() {
    _cloudPushDebounceTimer?.cancel();
    _cloudPushDebounceTimer = Timer(const Duration(milliseconds: 1200), () {
      unawaited(_pushSettingsGated());
    });
  }

  /// 「云端**当前持有**这份内容」的图像字段指纹（key → 内容哈希）。
  ///
  /// 图像字段（头像/背景/启动图）几十到几百 KB，而设置推送是每次改动都整包发的；
  /// 没有这层闸门时，"改一个开关"也会顺带把图片重传一遍（历史事故：一张 6.14 MB
  /// 的头像让每次推送变成 6.6 MB 上传，把中继设置写锁占死 → 桥接归属反查 403、
  /// App 推送 2 分钟超时、SSE 被拖断）。这里记住云端已有的内容，没变就省略该字段
  /// （中继按键合并，省略 = 保留服务端那份）。
  ///
  /// 两个写入点：推送成功时记下刚推上去的那份（[_pushSettingsGated]）；以及
  /// [pullCloudSettings] 时按云端返回的内容**重新校准** —— 后者让这份指纹跨
  /// App 重启依然有效，避免每次冷启动都把几百 KB 图片全量重传一遍。
  final Map<String, String> _pushedMediaHashes = <String, String>{};

  /// 每个设置字段上一次**成功推到云端**时的指纹（字段名 → 指纹）。
  ///
  /// 用途：**只推改过的字段**。设置一共 55 个字段，以前改一个开关也整份推上去，
  /// 于是"两端同时改会互相覆盖"——A 刚调好字体，B 改个头像整份推上去，字体又变回去。
  /// 有了这份指纹，payload 里只出现真正变过的字段；服务端 `{ ...old, ...new }`
  /// 合并会自动保留没推的那些，冲突面从"整份"缩到"同一个字段"。
  ///
  /// 为什么**只记成功推送的那些**：推失败时不能记账，否则下次重试会以为
  /// "这个字段已经同步过了"而跳过，那处改动就永远上不了云。
  ///
  /// 首次推送（表为空）时所有字段都算"变了"，自然是全量 —— 正是需要的。
  final Map<String, String> _pushedFieldHashes = <String, String>{};

  /// 本地有**尚未成功推到云端**的改动（2026-12-20，设置编辑锁取消后的保护）。
  ///
  /// `_save(pushToCloud: true)` 置 true 并递增 `_localEditGeneration`；推送成功且
  /// 期间没有更新的改动、或空增量、或推送失败回滚时清掉。`pullCloudSettings()`
  /// 见到它为 true 就不拿云端整份覆盖本地 —— 否则 B 刚改完还在 1.2 秒防抖里没推出去时，
  /// A 的推送广播先到，B 拉云端会把 B 刚改的冲掉。本机的 delta 随后照常推上去
  /// （服务端按键合并，两边的字段都保留）；推成功后 `_pushSettingsGated` 会再拉一次
  /// 云端（`allowEqualVersion`）把对方改的字段并回来。
  bool _pendingLocalEdits = false;

  /// 本地编辑代次：`_save(pushToCloud: true)` 每次递增。推送在途期间用户又改了设置时，
  /// 靠它判断「刚才那次推送成功后不能清 `_pendingLocalEdits`、也不能回拉覆盖」。
  int _localEditGeneration = 0;

  /// 本次进程里**是否已经成功拉到过一次云端设置**。
  ///
  /// 用途：**没拿到云端真值之前，禁止整份推送。**
  ///
  /// 为什么必须有这道闸：新设备（或清过缓存）的本地 Hive 里是一份**代码默认值**，
  /// 而不是空。如果启动时 pull 失败（服务器离线 / 网络抖动），随后用户随手改个
  /// 开关触发推送，`_pushedFieldHashes` 还是空的 → 55 个字段全被当成"变了" →
  /// 把这份默认值整份推上去，**云端另一台设备调过的配置就被盖掉了**。
  ///
  /// 刻意**不落盘**：每次启动都重新验证一次。代价是服务器离线启动时改的设置
  /// 要等恢复后才保存，但这正是要的行为 —— 宁可晚一点保存，也不能用默认值覆盖。
  bool _cloudSettingsPulledOnce = false;

  /// 设置推送失败时给界面看的一句话（null = 一切正常）。
  ///
  /// 用途：服务器离线时用户改设置，改动其实只是暂存在本地，必须明确告诉他
  /// 「没保存到云端，稍后自动重试」—— 否则他以为改成功了，换机后就发现没了。
  String? _settingsPushError;
  /// 让上面那条提示自动过期的定时器（见 `_schedulePushErrorExpiry`）。
  Timer? _pushErrorExpiryTimer;
  String? get settingsPushError => _settingsPushError;

  /// 上一次**确认同步成功**的那份设置（推送成功 / 拉到云端后存一份快照）。
  ///
  /// 用途：推送失败时**整体回滚到这个快照**。
  ///
  /// 为什么是回滚而不是"暂存待补推"（2026-10-23 定的）：
  /// 允许"离线改 + 暂存"就必然要回答"本地和云端各改了一半怎么合" ——
  /// 那需要逐字段合并 + 记录用户到底改过哪些字段，复杂且容易在某个分支上
  /// 悄悄丢掉改动。更糟的是恢复后"全量推本地"会把另一台在这期间改的东西
  /// 盖回旧值。既然会话的新建/删除早就定了"服务器不在线就不让操作"，
  /// 设置索性一致：**改不动就明说，并把界面退回改动前**，不做半吊子同步。
  AppSettings? _lastSyncedSnapshot;

  AppSettings _snapshotOf(AppSettings settings) =>
      AppSettings.fromMap(settings.toMap());

  /// 算一份"只含变化字段"的推送载荷。
  ///
  /// [full] 是整份设置（已按隐私规则脱敏、已剔除未变更的图像字段）。
  /// 返回的 map 只含指纹与上次记录不一致的字段。
  Map<String, dynamic> _buildDeltaPayload(Map<String, dynamic> full) {
    final delta = <String, dynamic>{};
    for (final entry in full.entries) {
      final fingerprint = _valueFingerprint(entry.value);
      if (_pushedFieldHashes[entry.key] != fingerprint) {
        delta[entry.key] = entry.value;
      }
    }
    return delta;
  }

  /// 把这次推成功的字段指纹记下来（只在服务端确认 2xx 后调用）。
  void _commitFieldHashes(Map<String, dynamic> pushed) {
    for (final entry in pushed.entries) {
      _pushedFieldHashes[entry.key] = _valueFingerprint(entry.value);
    }
  }

  /// 任意字段值的稳定指纹（跨进程有效，所以不能用 hashCode）。
  ///
  /// 字符串走 FNV-1a；其余类型先转成 JSON 文本再走同一套 —— 布尔/数字/
  /// 列表型字段（如 apiEndpoints）也能得到稳定指纹。
  static String _valueFingerprint(Object? value) {
    if (value == null) return 'null';
    if (value is String) return _contentFingerprint(value);
    try {
      return _contentFingerprint(jsonEncode(value));
    } catch (_) {
      return _contentFingerprint(value.toString());
    }
  }

  /// 轻量稳定哈希（FNV-1a）：只用于"内容有没有变"，不需要密码学强度，
  /// 但要跨进程稳定，所以不能用 String.hashCode。
  static String _contentFingerprint(String value) {
    var hash = 0x811c9dc5;
    for (var i = 0; i < value.length; i++) {
      hash ^= value.codeUnitAt(i);
      hash = (hash * 0x01000193) & 0xFFFFFFFF;
    }
    return '${value.length}-${hash.toRadixString(16)}';
  }

  String _mediaValueOf(String key) {
    switch (key) {
      case 'aiAvatar':
        return _settings.aiAvatar;
      case 'userAvatar':
        return _settings.userAvatar;
      case 'customBackground':
        return _settings.customBackground;
      case 'splashImage':
        return _settings.splashImage;
      default:
        return '';
    }
  }

  /// 把设置推到云端（图像字段按需省略），成功则记下这次的图片指纹。
  Future<bool> _pushSettingsGated() async {
    if (!_settings.isLoggedIn ||
        _settings.loginAccount.trim().isEmpty ||
        _settings.loginAccount.trim() == 'guest') {
      return false;
    }
    final omit = <String>{};
    for (final key in AppSettings.mediaSettingKeys) {
      final value = _mediaValueOf(key);
      if (value.isEmpty) continue;
      // 兜底：还超预算的（压缩失败/极端图）就别上云了 ——
      // 中继有 2 MB 硬上限，超了整次推送会被 413 打回，反而把设置同步弄停。
      if ((value.length * 3) ~/ 4 > _mediaBudgetBytes(key)) {
        debugPrint('[Settings] 图像字段 $key 超过预算仍未压下来，本次不上云');
        continue;
      }
      // 只省略"非空且内容没变"的：清空图片必须让服务端也知道（否则换机恢复会诈尸）
      if (_pushedMediaHashes[key] == _contentFingerprint(value)) {
        omit.add(key);
      }
    }
    _settings.omitMediaOnCloudPush
      ..clear()
      ..addAll(omit);

    // 没拿到云端真值之前，**一律不许推**。
    //
    // 新设备（或清缓存后）本地是一份代码默认值，不是空。启动时若 pull 失败，
    // 随手改个开关就会把这份默认值整份推上去 —— 云端另一台设备调过的配置
    // （提示词、头像、开关）全被盖掉。这里先补拉一次，拉到了再按增量推。
    if (!_cloudSettingsPulledOnce) {
      await pullCloudSettings();
      if (!_cloudSettingsPulledOnce) {
        _rollbackFailedPush('服务器未连接，改动未保存（已恢复原设置）');
        return false;
      }
    }

    // 只推变化的字段：图片字段上面已按需剔除，其余字段按指纹比对。
    // 首次推送时表为空 → 全部字段都算"变了" → 自动退化成全量（正是需要的）。
    final fullPayload = _settings.toCloudMap();
    final deltaPayload = _buildDeltaPayload(fullPayload);
    if (deltaPayload.isEmpty) {
      // 一个字段都没变（比如只是触发了防抖、实际值没动）：不必发请求。
      _lastSyncedSnapshot ??= _snapshotOf(_settings);
      _pendingLocalEdits = false;
      return true;
    }

    // 记下发起推送时的本地编辑代次：await 期间用户若又改了设置，代次会变，
    // 说明这次推的 delta 不含那笔新改动，不能清未推标记、也不能回拉覆盖它。
    final pushGen = _localEditGeneration;
    final ok = await SyncService.instance.pushSettings(
      userId: _settings.loginAccount,
      settings: _settings,
      clientSessionId: _settings.clientSessionId,
      deltaPayload: deltaPayload,
    );
    if (ok) {
      await StorageService.instance.setPendingSettingsPush(false);
      _commitFieldHashes(deltaPayload);
      for (final key in AppSettings.mediaSettingKeys) {
        final value = _mediaValueOf(key);
        if (value.isNotEmpty) _pushedMediaHashes[key] = _contentFingerprint(value);
      }
      // 这一份现在是"确认同步过"的，作为下次失败时的回滚目标
      _lastSyncedSnapshot = _snapshotOf(_settings);
      debugPrint('[Settings] 已推送 ${deltaPayload.length}/${fullPayload.length} 个变更字段');
      if (omit.isNotEmpty) {
        debugPrint('[Settings] 本次推送省略未变更的图像字段: ${omit.join(', ')}');
      }
      if (_settingsPushError != null) {
        _settingsPushError = null;
        notifyListeners();
      }
      // 2026-12-20：期间没有更新的本地改动才算真正「没有未推改动了」；
      // 此时再回拉一次（允许版本相等），把另一台先推、已合进云端的字段并回本地。
      if (_localEditGeneration == pushGen) {
        _pendingLocalEdits = false;
        unawaited(pullCloudSettings(allowEqualVersion: true));
      }
    } else {
      // 推不上去（服务器没开 / 断网）→ **回滚到上次同步成功的那份**，并明确提示。
      //
      // 不做"暂存待补推"：允许离线改就必须回答"本地和云端各改了一半怎么合"，
      // 那需要逐字段合并 + 记住用户改过哪些字段，复杂且容易在某个分支上悄悄
      // 丢掉改动；更糟的是恢复后"全量推本地旧值"会把另一台在这期间的改动盖回去。
      // 与"服务器不在线不允许新建/删除会话"保持一致：改不动就明说，界面退回原样。
      _rollbackFailedPush('服务器未连接，改动未保存（已恢复原设置）');
    }
    return ok;
  }

  /// 推送失败时把设置整体退回上一次同步成功的那份，并给出提示。
  ///
  /// 注意这里用的是 `_save(pushToCloud: false)` —— 回滚本身不能再触发一次推送，
  /// 否则会陷入"推失败 → 回滚 → 又推"的循环。
  void _rollbackFailedPush(String message) {
    // 2026-12-20：回滚后本地回到上次同步成功的版本，没有未推改动了。
    _pendingLocalEdits = false;
    final snapshot = _lastSyncedSnapshot;
    if (snapshot != null) {
      _settings = _snapshotOf(snapshot);
      _save(pushToCloud: false);
      debugPrint('[Settings] 推送失败，已回滚到上次同步成功的设置');
    } else {
      // 还没成功同步过任何一份（新设备 + 服务器一直连不上）—— 没有可回滚的目标。
      // 此时如实告诉用户"没保存"，不要谎称"已恢复"。
      debugPrint('[Settings] 推送失败且没有可回滚的快照，本地改动保持未保存状态');
    }
    _settingsPushError = snapshot != null ? message : '服务器未连接，设置未能保存';
    notifyListeners();
    _schedulePushErrorExpiry();
  }

  /// 让这条错误提示自己过期（2026-11-23）。
  ///
  /// 为什么需要：[_rollbackFailedPush] 只在**推送失败**那一刻置错误，
  /// 而清除它的地方只有「下一次推送成功」。如果用户失败之后就不再改设置，
  /// 就不会再有下一次推送 —— 中继早就恢复了、横幅还挂着「服务器未连接」。
  /// 用户 2026-11-21 报的就是这个：05:23 中继重启那次的 502 留下的，
  /// 之后日志一条新错都没有，横幅还在。
  ///
  /// 60 秒后清掉。期间若又失败一次，[_schedulePushErrorExpiry] 会重排，
  /// 所以连续失败时提示不会闪。
  ///
  /// ⚠️ 这里**不是**把失败说成成功：横幅消失只代表「这条过期了」，
  /// 用户下次改设置仍会实时重推、失败仍会立刻再出现。真正的静默失败是
  /// 「推失败但界面看着像存上了」，那个问题在 [_rollbackFailedPush] 里解决。
  void _schedulePushErrorExpiry() {
    _pushErrorExpiryTimer?.cancel();
    _pushErrorExpiryTimer = Timer(const Duration(seconds: 60), () {
      if (_settingsPushError == null) return;
      _settingsPushError = null;
      notifyListeners();
      debugPrint('[Settings] 推送失败提示已自动过期（60 秒）');
    });
  }

  /// 从服务端获取模型限制表并自动校验修正当前已配置的端点
  Future<void> fetchAndApplyModelLimits() async {
    try {
      final limits = await SyncService.instance.fetchModelLimits();
      if (limits.isNotEmpty) {
        _serverModelLimits = limits;
        bool changed = false;
        for (final ep in _settings.apiEndpoints) {
          final maxAllowed = findEffectiveLimit(ep.modelName);
          if (maxAllowed != null && maxAllowed > 0 && ep.contextLength > maxAllowed) {
            ep.contextLength = maxAllowed;
            changed = true;
          }
        }
        if (changed) {
          _save();
        } else {
          notifyListeners();
        }
      }
    } catch (e) {
      debugPrint('[SettingsProvider] fetchAndApplyModelLimits error: $e');
    }
  }

  /// 查找指定模型在服务端限制表中的有效上限（支持全字、小写与模糊匹配）
  int? findEffectiveLimit(String? modelName) {
    if (modelName == null || modelName.trim().isEmpty || _serverModelLimits.isEmpty) return null;
    final clean = modelName.trim().toLowerCase();

    // 1. 精确匹配
    if (_serverModelLimits.containsKey(clean)) {
      return _serverModelLimits[clean];
    }
    for (final entry in _serverModelLimits.entries) {
      if (entry.key.toLowerCase() == clean) {
        return entry.value;
      }
    }

    // 2. 模糊匹配
    for (final entry in _serverModelLimits.entries) {
      final k = entry.key.toLowerCase();
      if (clean.contains(k) || k.contains(clean)) {
        return entry.value;
      }
    }
    return null;
  }

  /// 最近一次保存设置的时间。用于让"按电脑端会话对齐"避开刚刚发生的本地修改：
  /// 用户刚把档位改成 max 并下发给电脑端，此刻投影可能还是旧值，立刻读回会把界面打回去。
  DateTime _lastSettingsSaveAt = DateTime.fromMillisecondsSinceEpoch(0);

  void _save({bool pushToCloud = true}) {
    _lastSettingsSaveAt = DateTime.now();
    _updateImageCache();
    StoragePathService.instance.setCustomPath(_settings.customDataPath);
    StorageService.instance.saveSettings(_settings);
    notifyListeners();
    if (pushToCloud) {
      // 2026-12-20：有本地改动还没推上去（防抖/在途），云端拉取不得整份覆盖本地。
      _pendingLocalEdits = true;
      _localEditGeneration++;
      _debouncePushSettings();
    }
  }

  /// provider 是否已经销毁。
  ///
  /// 这个类原来**连 `dispose()` 都没有** —— 意味着两个定时器一旦挂上就没人取消：
  ///
  /// - `_cloudPushDebounceTimer`（1.2 秒后触发）：回调会去**发一次网络推送**。
  ///   provider 已经销毁了还往外推，等于拿一份可能已经过期的设置去覆盖云端。
  /// - `_pushErrorExpiryTimer`（60 秒后触发）：回调会 `notifyListeners()`，
  ///   在已销毁的 provider 上抛「used after being disposed」。
  ///
  /// 触发场景并不罕见：热重载、换账号重建 provider、退出登录。
  bool _disposed = false;

  @override
  void notifyListeners() {
    // 与 `MusicPlayerProvider` / `ChatProvider` 同一套做法：
    // 一处挡全部异步回调，比在每个方法里各写一遍 if 可靠。
    if (_disposed) return;
    super.notifyListeners();
  }

  @override
  void dispose() {
    // ⚠️ 第一行必须是置位：下面的 cancel 会让定时器回调立刻回来，
    // 那时 [notifyListeners] 的 override 才有东西可挡。
    _disposed = true;
    _cloudPushDebounceTimer?.cancel();
    _cloudPushDebounceTimer = null;
    _pushErrorExpiryTimer?.cancel();
    _pushErrorExpiryTimer = null;
    super.dispose();
  }
}
