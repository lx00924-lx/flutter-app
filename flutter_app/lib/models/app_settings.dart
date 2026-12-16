import 'dart:io' show Platform;
import 'dart:math' show Random; // Random.secure() 用于生成不可猜测的配对 Token
import 'package:flutter/foundation.dart';
import 'package:uuid/uuid.dart';

/// 历史遗留的硬编码默认配对 Token。
///
/// 它曾作为全局默认值写死在客户端，导致**所有未自行修改的设备共用同一个 Token**；
/// 服务端又对缺失值回退到 `default_agent_token`，最终形成「任何知道该 Token 的人
/// 都能控制他人电脑」的越权通道。现在改为**每台设备本地随机生成**，此常量仅用于
/// 识别并替换旧值。
const String kLegacyDefaultAgentToken =
    'sk-agent030efheg0z78491abcdef0123456789abcdef0123456789';

/// 生成一个设备唯一的 Agent 配对 Token。
///
/// 格式：`lx-` + 43 位随机字符（URL 安全字母表，共 46 字符）。
/// 使用 [Random.secure] → 密码学安全随机，不可预测；配合服务端 `isPlausibleAgentToken`
/// 的最小长度校验（≥16）与归属校验，构成完整的配对鉴权闭环。
///
/// 前缀曾长期固定为 `sk-agent`，界面脱敏后永远显示成 `sk-agent************`，
/// 让人误以为 Token 从未更新；改成 `lx-` 后，脱敏显示里前缀后面紧跟的几位
/// 随机字符每次都不同，换没换一目了然。
String generateAgentPairingToken() {
  const charset =
      'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_';
  final rnd = Random.secure();
  final buf = StringBuffer('lx-');
  for (var i = 0; i < 43; i++) {
    buf.write(charset[rnd.nextInt(charset.length)]);
  }
  return buf.toString();
}

/// 单个 API 模型端点配置（卡片项）
class ApiModelEndpoint {
  final String id;
  String cardName; // 卡片展示名称，默认为模型名，可自定义
  String endpoint; // API 终端 URL，例如 https://api.deepseek.com
  String apiKey; // API Key
  String modelName; // 模型名称，例如 deepseek-chat 或 ep-xxx
  int contextLength; // 该 API 专属上下文长度，超出滑动截断
  double temperature;
  int maxTokens;
  bool isEnabled;

  ApiModelEndpoint({
    String? id,
    required this.cardName,
    required this.endpoint,
    required this.apiKey,
    required this.modelName,
    this.contextLength = 15000,
    this.temperature = 0.6,
    this.maxTokens = 4096,
    this.isEnabled = true,
  }) : id = id ?? const Uuid().v4();

  Map<String, dynamic> toMap() {
    return {
      'id': id,
      'cardName': cardName,
      'endpoint': endpoint,
      'apiKey': apiKey,
      'modelName': modelName,
      'contextLength': contextLength,
      'temperature': temperature,
      'maxTokens': maxTokens,
      'isEnabled': isEnabled,
    };
  }

  factory ApiModelEndpoint.fromMap(Map<dynamic, dynamic> map) {
    return ApiModelEndpoint(
      id: map['id']?.toString(),
      cardName: map['cardName']?.toString() ?? '默认模型',
      endpoint: map['endpoint']?.toString() ?? 'https://api.deepseek.com',
      apiKey: map['apiKey']?.toString() ?? '',
      modelName: map['modelName']?.toString() ?? 'deepseek-chat',
      contextLength: (map['contextLength'] as num?)?.toInt() ?? 15000,
      temperature: (map['temperature'] as num?)?.toDouble() ?? 0.6,
      maxTokens: (map['maxTokens'] as num?)?.toInt() ?? 4096,
      isEnabled: map['isEnabled'] as bool? ?? true,
    );
  }
}

/// 完整应用设置
class AppSettings {
  // --- 系统与界面基础 ---
  bool isDarkMode;
  String activeEndpointId; // 当前选中的 ApiModelEndpoint id
  String activeModelDisplayName; // 当前主界面展示的模型名称

  // --- 1. 账户设置 ---
  bool isLoggedIn;
  String loginAccount;
  String userName;
  String userAvatar; // Base64 或本地图片路径
  String aiName;
  String aiAvatar; // Base64 或本地图片路径
  String accountPassword;
  String clientSessionId;
  /// 登录槽位的 CAS 版本号（比较并交换）。
  /// 每次登录成功由服务端返回、本地存下，下次登录作为 baseVersion 带上去。
  /// 对不上就说明「你看到的是旧状态」→ 服务端拒绝、客户端用返回的新版重试。
  /// 不依赖任何时间，改系统时间对它无影响。
  int sessionVersion;

  /// 动态识别当前 Flutter 运行的设备分类：手机端 (mobile) / 电脑端 (desktop)
  static String get currentDeviceType {
    if (kIsWeb) return 'desktop';
    try {
      if (Platform.isAndroid || Platform.isIOS) {
        return 'mobile';
      }
      if (Platform.isWindows || Platform.isMacOS || Platform.isLinux) {
        return 'desktop';
      }
    } catch (_) {}
    return 'desktop';
  }

  // --- 2. 个性化设置 ---
  String customBackground; // 背景图片路径或 Base64
  int backgroundOpacity; // 0 - 100
  bool showBackgroundInDarkMode;
  int chatFontSize; // 13 (小), 15 (标准), 16 (大), 18 (特大)
  
  // 启动页设置
  bool enableSplash;
  String splashTitle;
  String splashSubtitle;
  int splashDurationMs; // 毫秒
  String splashImage;
  
  // 回复逻辑 (System Prompt)
  String systemPrompt;
  bool sendOnEnter; // 桌面端回车发送消息（默认 true: 回车发送、Shift+回车换行；false: 回车换行、Shift+回车发送）

  // --- 3. 大模型 API 卡片列表 ---
  List<ApiModelEndpoint> apiEndpoints;

  // --- 4. 语音转写 (ASR) 与 语音合成 (TTS) 设置 ---
  String asrProvider; // 'siliconflow', 'groq', 'openai', 'aliyun', 'funasr'
  String asrHttpEndpoint;
  String asrWsEndpoint;
  String asrModel;
  String asrApiKey;
  int asrContextLength;

  // TTS 语音合成
  String ttsEngine; // 'system' (手机自带) | 'cloud' (云端接口)
  String ttsHttpEndpoint; // 云端 TTS 接口
  String ttsModel; // 如 CosyVoice-300M, tts-1, speech-01
  String ttsVoice; // 音色，如 alloy, echo, zh-CN-XiaoxiaoNeural, FunAudioLLM
  String ttsApiKey;
  double ttsSpeed; // 0.5 - 2.0 (语速)
  double ttsPitch; // 0.5 - 2.0 (音调)
  bool ttsAutoPlayInCall; // 语音通话中自动朗读
  bool autoSpeakResponse; // 开启时 AI 回复自动朗读，关闭时不启用

  // --- 5. 本地 Agent 宿主 (本地电脑 Agent 桥接) ---
  bool defaultAgentMode;
  String harnessToken;
  String harnessServiceUrl; // 默认 http://127.0.0.1:19387（DSH 桌面版固定端口；dsh web / npx 为 3080）
  // 2026-10-01 删除 localBridgeWsUrl / localAgentToken 两个字段。
  // 它们服务于早期设想的「同 WiFi 直连本机 DSH web（3080）」链路，但那条链路从未接通：
  // 唯一读它的 LocalAgentService 拿 http:// 地址去开 WebSocketChannel（要 ws://），
  // 而 DSH 的 3080 也没有它假设的那套 auth 握手协议。留着只会误导用户去配一个不存在的东西。
  // 字段删除后，历史云端设置里的同名键会被 fromMap 直接忽略，无需迁移。
  String targetWorkspace;
  String targetSessionId;
  bool isHarnessOnline;
  String agentReasoningEffort; // 'high' | 'medium' | 'low'
  String agentPermission; // 'workspace-write' | 'read-only' | 'full-access'
  String agentModel; // 'deepseek-v4-flash'

  /// 是否用主模型对电脑端的执行结果做「二次润色」（默认开）。
  ///
  /// 关掉后中继直接回传电脑端的原始输出（`agentExecution.rawOutput`），不再让主模型
  /// 总结/改写一遍 —— 给"我就要 DSH 原样输出"的用户用：润色会换措辞、压缩细节，
  /// 有时还会把执行过程里的关键信息丢掉。属于用户设置，跟随云端漫游。
  bool agentPolish;

  /// 启动应用时自动拉起电脑端桥接（默认关：由用户自己决定，见设置页开关）。
  ///
  /// 为什么要有这个开关：实测桌面端 LxAI 启动后桥接**不会**自动起来，必须手动点
  /// 「启动」或由另一端点一下，用户会以为"电脑端又掉线了"。开启后 App 启动、
  /// 登录完成即自动拉起，桥接本来就在跑时是幂等操作。
  bool autoStartBridgeOnLaunch;

  // --- 打包固件常量 (随每次打包发布更新，不可被缓存篡改) ---
  static const String currentVersion = '1.0.1';
  static const int currentBuildNumber = 101;

  /// 仓库归属（用于更新检查与「关于」页展示）。
  ///
  /// ⚠️ fork / 自建部署**必须覆盖这两项**，否则 App 会去查原作者的 Releases
  /// 并提示"有新版本"，用户点下去装成的是**原作者的包**。用 `--dart-define` 覆盖即可，
  /// **不用改源码**：
  ///
  /// ```bash
  /// flutter build apk --release \
  ///   --dart-define=SERVER_BASE_URL=https://你的域名 \
  ///   --dart-define=GITHUB_OWNER=你的GitHub用户名 \
  ///   --dart-define=GITHUB_REPO=你的仓库名
  /// ```
  ///
  /// 注意：这两个值的 setter 是**故意写空的**（见下面 `githubOwner` / `githubRepo`）——
  /// 它们随包固化，不接受云端的旧缓存写入，避免"设置被同步成别人的仓库"。
  static const String officialGithubOwner =
      String.fromEnvironment('GITHUB_OWNER', defaultValue: 'lx00924-lx');
  static const String officialGithubRepo =
      String.fromEnvironment('GITHUB_REPO', defaultValue: 'flutter-app');
  static const String officialGithubUrl =
      'https://github.com/$officialGithubOwner/$officialGithubRepo';
  static const String officialGithubReleasesUrl = '$officialGithubUrl/releases';

  // --- 直接展示项 ---
  String get githubOwner => officialGithubOwner;
  String get githubRepo => officialGithubRepo;
  set githubOwner(String _) {} // 忽略旧缓存写入
  set githubRepo(String _) {} // 忽略旧缓存写入
  String customDataPath;
  bool showDebugFab;

  // --- 音乐 ---
  /// 音乐缓存上限（MB），0 = 不限。
  ///
  /// 为什么可调：缓存的是"听过的歌"，占用会一直涨；用户要能自己封顶，
  /// 上下都能改（太小听过的歌很快被挤掉、太大占空间）。
  /// 淘汰按 LRU（最近播放过的留），见 `MusicCacheService.enforceCap`。
  int musicCacheCapMb;

  /// 云曲库「真下载」的目标目录，空串 = 用平台默认位置。
  ///
  /// 默认位置由 `MusicPlayerProvider._resolveDownloadDir` 决定（Windows = 系统「音乐」目录下的 LxAI，
  /// Android = 系统 Music 目录下的 lx 子目录），这里只存用户的自定义值，不存算出来的默认值 ——
  /// 否则换平台/重装到别的盘时会一直指着一个旧路径。
  String musicDownloadPath;

  /// 音乐通知在锁屏上显不显示歌名。
  ///
  /// 默认显示（`VISIBILITY_PUBLIC`）；关掉走 `VISIBILITY_SECRET` —— 锁屏只显示
  /// "有媒体在播放"，不露出歌名歌手。这是 Android 的 setVisibility 语义，
  /// 由 `MusicPlaybackService` 直接映射到通知上。
  bool musicShowOnLockScreen;

  /// 桌面**小组件**上显示歌词（当前这一句）。
  ///
  /// ⚠️ 这是**小组件**的开关，不是通知栏的。
  ///
  /// 历史：一开始（`a59fb09`）做的是「通知栏显示歌词」，因为我把用户那句
  /// 「通知栏没有歌词开关按钮」理解成了「让通知栏显示歌词」。
  /// 用户 2026-11-30 21:05 澄清：**「不是通知栏歌词，是桌面歌词，
  /// 通知栏不显示歌词，太挤了」** —— 他要的是通知栏那颗「词」按钮去开关
  /// 桌面浮窗。所以通知栏歌词这套逻辑已全部删除，这个字段改给小组件用。
  ///
  /// 默认关：小组件本来就矮，加一行歌词会再高一点，用户点了才显示。
  bool musicWidgetLyric;

  /// 通知栏显示专辑封面。
  ///
  /// 封面来自音频文件的内嵌图（`just_audio` 的 `MediaItem.tag` 里取），
  /// 没有内嵌图时就留空 —— 不联网去搜封面，和「不能搜歌」是同一条口径。
  bool musicNotificationArtwork;

  /// 桌面歌词浮窗：总开关。
  ///
  /// 默认关。理由：它需要「显示在其他应用上层」权限，而那是个敏感权限 ——
  /// 不该在用户没主动打开的情况下就去要。由设置页那个开关触发请求。
  bool desktopLyricsEnabled;

  /// 桌面歌词字号百分比（60~200，100 = 默认 17sp）。
  int desktopLyricsTextScale;

  /// 桌面歌词文字颜色（ARGB 十进制）。默认白色，深色壁纸上看得清。
  int desktopLyricsColor;

  /// 这份设置的「第几版」——服务端在每次写入时生成的毫秒时间戳，0 = 从没同步过。
  ///
  /// 用途：**拉取时判断该不该覆盖本地**。设置是整份推送的（54 个字段一次），
  /// 如果无条件「云端覆盖本地」，那么「本地刚改完、推送还在路上」的那一瞬间
  /// 会被一份旧云端整份冲回去（用户看到的是改完又变回去）。
  /// 有了它：云端时间 > 本地 → 覆盖（含空值，因为「用户主动清空」也是合法改动）；
  /// 否则不动，等本机把自己那份推上去。
  ///
  /// 用**服务端**时间而不是本机时间：两台设备时钟可能差几分钟，用它裁决会错。
  int settingsUpdatedAt;

  /// 会随设置一起上云、但**体积可能很大**的图像字段。
  ///
  /// 这些字段在界面上只占几十到几百像素，压过之后再上云即可；本地永远有一份
  /// （就存在设置里，App 直接读本地），云端那份只是换机/重装时的恢复备份。
  static const List<String> mediaSettingKeys = <String>[
    'aiAvatar',
    'userAvatar',
    'customBackground',
    'splashImage',
  ];

  /// 本次推送可以**省略**的图像字段（内容自上次成功推送以来没变）。
  ///
  /// 不参与序列化，只决定"这一次要不要把 base64 塞进请求体"：中继对设置是
  /// 按键合并（`{...旧, ...新}`），省略即保留服务端已有的那份 —— 于是改一个
  /// 不相干的开关不会再顺带重传几百 KB 的图片。
  final Set<String> omitMediaOnCloudPush = <String>{};

  AppSettings({
    this.isDarkMode = false,
    this.activeEndpointId = '',
    this.activeModelDisplayName = '模型 V3',
    // 账户
    this.isLoggedIn = false,
    this.loginAccount = '',
    this.userName = '用户',
    this.userAvatar = '',
    this.aiName = 'Aether-X',
    this.aiAvatar = '',
    this.accountPassword = '',
    this.clientSessionId = '',
    this.sessionVersion = 0,
    // 个性化
    this.customBackground = '',
    this.backgroundOpacity = 100,
    this.showBackgroundInDarkMode = true,
    this.chatFontSize = 15,
    this.enableSplash = true,
    this.splashTitle = 'Aether-X',
    this.splashSubtitle = 'Loading AI Experience',
    this.splashDurationMs = 1000,
    this.splashImage = '',
    // 回复逻辑默认留空：用户没写就是没写，界面也显示空输入框。
    // （曾经默认填「你是一个专业、诚实、乐于助人的 AI 助手。」，已按用户要求取消 —— 2026-11-13）
    this.systemPrompt = '',
    this.sendOnEnter = true,
    // API 端点列表
    List<ApiModelEndpoint>? apiEndpoints,
    // ASR
    this.asrProvider = 'siliconflow',
    this.asrHttpEndpoint = 'https://api.siliconflow.cn/v1/audio/transcriptions',
    this.asrWsEndpoint = '',
    this.asrModel = 'FunAudioLLM/SenseVoiceSmall',
    this.asrApiKey = '',
    this.asrContextLength = 30000,
    // TTS
    this.ttsEngine = 'system',
    this.ttsHttpEndpoint = '',
    this.ttsModel = '',
    this.ttsVoice = '',
    this.ttsApiKey = '',
    this.ttsSpeed = 1.0,
    this.ttsPitch = 1.0,
    this.ttsAutoPlayInCall = true,
    this.autoSpeakResponse = false,
    // Harness（配对 Token 不再硬编码：留空后由 fromMap 自动为每台设备随机生成）
    this.defaultAgentMode = false,
    this.harnessToken = '',
    this.harnessServiceUrl = 'http://127.0.0.1:19387',
    // 不再预设 'deepseek-agent' 这类并不存在的假工作区：默认留空，
    // 由「刷新列表」从电脑端宿主取真实目录；没取到就显示空白框。
    this.targetWorkspace = '',
    this.targetSessionId = '',
    this.isHarnessOnline = false,
    this.autoStartBridgeOnLaunch = false,
    this.agentReasoningEffort = 'high',
    this.agentPermission = 'workspace-write',
    this.agentModel = 'deepseek-v4-flash',
    this.agentPolish = true,
    // 辅助
    String? githubOwner,
    String? githubRepo,
    this.customDataPath = '',
    this.showDebugFab = false,
    this.musicCacheCapMb = 512,
    this.musicDownloadPath = '',
    this.musicShowOnLockScreen = true,
    this.musicWidgetLyric = false,
    this.musicNotificationArtwork = true,
    this.desktopLyricsEnabled = false,
    this.desktopLyricsTextScale = 100,
    this.desktopLyricsColor = 0xFFFFFFFF,
    this.settingsUpdatedAt = 0,
  }) : apiEndpoints = apiEndpoints ?? [
          ApiModelEndpoint(
            id: 'default-deepseek-v3',
            cardName: '模型 V3',
            endpoint: 'https://api.deepseek.com',
            apiKey: '',
            modelName: 'deepseek-chat',
            contextLength: 15000,
          ),
          ApiModelEndpoint(
            id: 'default-deepseek-r1',
            cardName: '推理 R1',
            endpoint: 'https://api.deepseek.com',
            apiKey: '',
            modelName: 'deepseek-reasoner',
            contextLength: 15000,
          ),
        ];

  ApiModelEndpoint? get activeEndpoint {
    if (apiEndpoints.isEmpty) return null;
    final found = apiEndpoints.where((e) => e.id == activeEndpointId);
    if (found.isNotEmpty) return found.first;
    return apiEndpoints.first;
  }

  Map<String, dynamic> toMap() {
    return {
      'isDarkMode': isDarkMode,
      'activeEndpointId': activeEndpointId,
      'activeModelDisplayName': activeModelDisplayName,
      'isLoggedIn': isLoggedIn,
      'loginAccount': loginAccount,
      'userName': userName,
      'userAvatar': userAvatar,
      'aiName': aiName,
      'aiAvatar': aiAvatar,
      'accountPassword': accountPassword,
      'clientSessionId': clientSessionId,
      'sessionVersion': sessionVersion,
      'customBackground': customBackground,
      'backgroundOpacity': backgroundOpacity,
      'showBackgroundInDarkMode': showBackgroundInDarkMode,
      'chatFontSize': chatFontSize,
      'enableSplash': enableSplash,
      'splashTitle': splashTitle,
      'splashSubtitle': splashSubtitle,
      'splashDurationMs': splashDurationMs,
      'splashImage': splashImage,
      'systemPrompt': systemPrompt,
      'sendOnEnter': sendOnEnter,
      'apiEndpoints': apiEndpoints.map((e) => e.toMap()).toList(),
      'asrProvider': asrProvider,
      'asrHttpEndpoint': asrHttpEndpoint,
      'asrWsEndpoint': asrWsEndpoint,
      'asrModel': asrModel,
      'asrApiKey': asrApiKey,
      'asrContextLength': asrContextLength,
      'ttsEngine': ttsEngine,
      'ttsHttpEndpoint': ttsHttpEndpoint,
      'ttsModel': ttsModel,
      'ttsVoice': ttsVoice,
      'ttsApiKey': ttsApiKey,
      'ttsSpeed': ttsSpeed,
      'ttsPitch': ttsPitch,
      'ttsAutoPlayInCall': ttsAutoPlayInCall,
      'autoSpeakResponse': autoSpeakResponse,
      'defaultAgentMode': defaultAgentMode,
      'harnessToken': harnessToken,
      'harnessServiceUrl': harnessServiceUrl,
      'targetWorkspace': targetWorkspace,
      'targetSessionId': targetSessionId,
      'isHarnessOnline': isHarnessOnline,
      'autoStartBridgeOnLaunch': autoStartBridgeOnLaunch,
      'agentReasoningEffort': agentReasoningEffort,
      'agentPermission': agentPermission,
      'agentModel': agentModel,
      'agentPolish': agentPolish,
      'githubOwner': githubOwner,
      'githubRepo': githubRepo,
      'customDataPath': customDataPath,
      'showDebugFab': showDebugFab,
      'musicCacheCapMb': musicCacheCapMb,
      'musicDownloadPath': musicDownloadPath,
      'musicShowOnLockScreen': musicShowOnLockScreen,
      'musicWidgetLyric': musicWidgetLyric,
      'musicNotificationArtwork': musicNotificationArtwork,
      'desktopLyricsEnabled': desktopLyricsEnabled,
      'desktopLyricsTextScale': desktopLyricsTextScale,
      'desktopLyricsColor': desktopLyricsColor,
      // 这份设置的「第几版」（服务端毫秒时间戳）。0 = 从没同步过。
      // 拉取时只有当云端比它更大才整份覆盖，避免「用旧云端冲掉刚改的本地」。
      'settingsUpdatedAt': settingsUpdatedAt,
    };
  }

  /// 转换为上传至云端的 Map 数据（严格脱敏：清除所有 apiKey、asrApiKey 和密码等敏感信息）
  Map<String, dynamic> toCloudMap() {
    final map = toMap();
    map['asrApiKey'] = '';
    map['ttsApiKey'] = '';
    map['accountPassword'] = '';
    // isHarnessOnline 是本机运行时事实（这台设备此刻看不看得见电脑端桥接），
    // **不参与云端漫游**：以前它跟着设置上传，云端存着上一次推送时的旧值，
    // 各端回拉时会把本地"在线"打成"离线"，紧接着轮询又打回"在线" → 客户端
    // 判定"电脑端刚上线" → 又自动拉一次目录（用户看到的就是 App 时不时闪一下、
    // 自动刷新桥接目录）。中继侧也同步做了脱敏，这里是第二道闸。
    map.remove('isHarnessOnline');
    // 图像字段（头像/背景/启动图）本次没变就不重传：中继按键合并，省略即保留
    // 服务端已有那份。否则"改个开关"也要顺带把几百 KB 图片塞进请求体。
    for (final key in omitMediaOnCloudPush) {
      map.remove(key);
    }
    if (map['apiEndpoints'] is List) {
      map['apiEndpoints'] = (map['apiEndpoints'] as List).map((item) {
        if (item is Map) {
          final copy = Map<String, dynamic>.from(item);
          copy['apiKey'] = '';
          return copy;
        }
        return item;
      }).toList();
    }
    return map;
  }

  /// 随机生成 OpenAI 风格的高安全强度长字符密钥 (sk- + 48位随机大小写字母与数字)
  static String generateOpenAiStyleKey() {
    const chars = 'abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789';
    final rand = Random.secure();
    final randomPart = List.generate(48, (_) => chars[rand.nextInt(chars.length)]).join();
    return 'sk-$randomPart';
  }

  factory AppSettings.fromMap(Map<dynamic, dynamic> map) {
    List<ApiModelEndpoint> endpoints = [];
    if (map['apiEndpoints'] is List) {
      endpoints = (map['apiEndpoints'] as List)
          .map((item) => ApiModelEndpoint.fromMap(item as Map))
          .toList();
    }
    if (endpoints.isEmpty) {
      endpoints = [
        ApiModelEndpoint(
          id: 'default-deepseek-v3',
          cardName: '模型 V3',
          endpoint: 'https://api.deepseek.com',
          apiKey: '',
          modelName: 'deepseek-chat',
          contextLength: 15000,
        ),
        ApiModelEndpoint(
          id: 'default-deepseek-r1',
          cardName: '推理 R1',
          endpoint: 'https://api.deepseek.com',
          apiKey: '',
          modelName: 'deepseek-reasoner',
          contextLength: 15000,
        ),
      ];
    }

    final activeId = map['activeEndpointId']?.toString() ?? endpoints.first.id;
    final activeEp = endpoints.firstWhere((e) => e.id == activeId, orElse: () => endpoints.first);

    return AppSettings(
      isDarkMode: map['isDarkMode'] as bool? ?? false,
      activeEndpointId: activeId,
      // 标题里括号那一段**永远跟着"当前激活的卡片"走**，不再读存下来的旧值。
      //
      // 以前是 `map['activeModelDisplayName'] ?? activeEp.cardName`，而那个字段
      // 只在「切换接口」那一刻才更新（SettingsProvider 的 setActive 系列）。
      // 用户从没切过接口 → 字段永远停在初始值「模型 V3」，于是界面上明明选的是
      // deepseek-flash、标题却写着「hgggg (模型 V3)」（2026-10-24 实测：
      // 云端 activeModelDisplayName=模型 V3，唯一卡片 cardName=deepseek-flash）。
      // 它本来就该是派生值，不该有自己的持久状态。
      activeModelDisplayName: activeEp.cardName,
      isLoggedIn: map['isLoggedIn'] as bool? ?? false,
      loginAccount: map['loginAccount']?.toString() ?? '',
      userName: map['userName']?.toString() ?? '用户',
      userAvatar: map['userAvatar']?.toString() ?? '',
      aiName: map['aiName']?.toString() ?? 'Aether-X',
      aiAvatar: map['aiAvatar']?.toString() ?? '',
      accountPassword: map['accountPassword']?.toString() ?? '',
      clientSessionId: map['clientSessionId']?.toString() ?? '',
      sessionVersion: (map['sessionVersion'] as num?)?.toInt() ?? 0,
      customBackground: map['customBackground']?.toString() ?? '',
      backgroundOpacity: (map['backgroundOpacity'] as num?)?.toInt() ?? 100,
      showBackgroundInDarkMode: map['showBackgroundInDarkMode'] as bool? ?? true,
      chatFontSize: (map['chatFontSize'] as num?)?.toInt() ?? 15,
      enableSplash: map['enableSplash'] as bool? ?? true,
      splashTitle: map['splashTitle']?.toString() ?? 'Aether-X',
      splashSubtitle: map['splashSubtitle']?.toString() ?? 'Loading AI Experience',
      splashDurationMs: (map['splashDurationMs'] as num?)?.toInt() ?? 1000,
      splashImage: map['splashImage']?.toString() ?? '',
      // 空字符串**原样保留**，绝不回落默认值。
      //
      // 这里曾反过来：2026-10-23 把「空」当「没填过」，一律填回默认提示词，
      // 起因是「某台设备推了空串、另一台提示词被清空」那次事故。但那条兜底
      // 反着用户自己定的同步规则（云端更新时整份覆盖、**空值也覆盖**，
      // 「我主动清空了」是合法改动），副作用更明显：**用户删掉回复逻辑、
      // 强制停止重开，内容又回来了**（2026-11-13 实测报的正是这个）。
      // 现在改为：有键就照实读（空串就是空），只有键缺失才用默认值。
      systemPrompt: map['systemPrompt']?.toString() ?? '',
      sendOnEnter: map['sendOnEnter'] as bool? ?? true,
      apiEndpoints: endpoints,
      asrProvider: map['asrProvider']?.toString() ?? 'siliconflow',
      asrHttpEndpoint: map['asrHttpEndpoint']?.toString() ?? 'https://api.siliconflow.cn/v1/audio/transcriptions',
      asrWsEndpoint: map['asrWsEndpoint']?.toString() ?? '',
      asrModel: map['asrModel']?.toString() ?? 'FunAudioLLM/SenseVoiceSmall',
      asrApiKey: map['asrApiKey']?.toString() ?? '',
      asrContextLength: (map['asrContextLength'] as num?)?.toInt() ?? 30000,
      ttsEngine: map['ttsEngine']?.toString() ?? 'system',
      ttsHttpEndpoint: map['ttsHttpEndpoint']?.toString() ?? '',
      ttsModel: map['ttsModel']?.toString() ?? '',
      ttsVoice: map['ttsVoice']?.toString() ?? '',
      ttsApiKey: map['ttsApiKey']?.toString() ?? '',
      ttsSpeed: (map['ttsSpeed'] as num?)?.toDouble() ?? 1.0,
      ttsPitch: (map['ttsPitch'] as num?)?.toDouble() ?? 1.0,
      ttsAutoPlayInCall: map['ttsAutoPlayInCall'] as bool? ?? true,
      autoSpeakResponse: map['autoSpeakResponse'] as bool? ?? false,
      defaultAgentMode: map['defaultAgentMode'] as bool? ?? false,
      // 配对 Token：不再回退到全局硬编码默认值。
      // 旧数据若是历史默认值（所有设备共用）或为空，则本地重新随机生成，
      // 生成结果由 SettingsProvider 落盘并同步到云端设置。
      harnessToken: _resolveHarnessToken(map['harnessToken']?.toString()),
      harnessServiceUrl: map['harnessServiceUrl']?.toString() ?? 'http://127.0.0.1:19387',
      // 历史数据里可能残留 'deepseek-agent' 这个并不存在的预设工作区，一并清空
      targetWorkspace: (map['targetWorkspace']?.toString() ?? '') == 'deepseek-agent'
          ? ''
          : (map['targetWorkspace']?.toString() ?? ''),
      targetSessionId: map['targetSessionId']?.toString() ?? '',
      isHarnessOnline: map['isHarnessOnline'] as bool? ?? false,
      autoStartBridgeOnLaunch: map['autoStartBridgeOnLaunch'] as bool? ?? false,
      agentReasoningEffort: map['agentReasoningEffort']?.toString() ?? 'high',
      agentPermission: map['agentPermission']?.toString() ?? 'workspace-write',
      agentModel: map['agentModel']?.toString() ?? 'deepseek-v4-flash',
      agentPolish: map['agentPolish'] as bool? ?? true,
      // 仓库归属不接受云端/缓存里的值：setter 是空的，这里传什么都会被忽略，
      // 一律以随包固化的 officialGithub* 为准（防"设置被同步成别人的仓库"）。
      githubOwner: officialGithubOwner,
      githubRepo: officialGithubRepo,
      customDataPath: map['customDataPath']?.toString() ?? '',
      showDebugFab: map['showDebugFab'] as bool? ?? false,
      // 上限缺键时才用 512；0 是合法值（不限），不能用 `?? 512` 那种写法把 0 抹掉。
      musicCacheCapMb: (map['musicCacheCapMb'] as num?)?.toInt() ?? 512,
      musicDownloadPath: map['musicDownloadPath']?.toString() ?? '',
      musicShowOnLockScreen: map['musicShowOnLockScreen'] as bool? ?? true,
      musicWidgetLyric: map['musicWidgetLyric'] as bool? ?? false,
      musicNotificationArtwork:
          map['musicNotificationArtwork'] as bool? ?? true,
      desktopLyricsEnabled: map['desktopLyricsEnabled'] as bool? ?? false,
      // 字号同样不能用 `?? 100` 之外的花样：越界值由原生侧 coerce(60,200) 兜。
      desktopLyricsTextScale:
          (map['desktopLyricsTextScale'] as num?)?.toInt() ?? 100,
      desktopLyricsColor:
          (map['desktopLyricsColor'] as num?)?.toInt() ?? 0xFFFFFFFF,
      settingsUpdatedAt: (map['settingsUpdatedAt'] as num?)?.toInt() ?? 0,
    );
  }

  /// 解析 Agent 配对 Token：清洗旧值，必要时为本机生成新的随机 Token。
  ///
  /// 处理三种情况：
  /// 1. 旧版本写死的全局默认值 → 视为无效，重新随机生成；
  /// 2. 空值 / 过短（服务端要求 ≥16 位）→ 重新随机生成；
  /// 3. 已经是设备唯一 Token → 原样保留。
  static String _resolveHarnessToken(String? raw) {
    final token = (raw ?? '').trim();
    if (token.isEmpty || token == kLegacyDefaultAgentToken || token.length < 16) {
      return generateAgentPairingToken();
    }
    return token;
  }
}
