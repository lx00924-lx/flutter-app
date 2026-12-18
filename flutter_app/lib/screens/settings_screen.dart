import 'dart:async';
import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';
import '../models/app_settings.dart';
import '../providers/settings_provider.dart';
import '../providers/music_player_provider.dart';
import '../services/sync_service.dart';
import '../services/desktop_lyrics_service.dart';
import '../services/music_cache_service.dart';
import '../services/music_notification_service.dart';
import '../services/local_track_index_service.dart';
import '../services/update_service.dart';
import '../services/keep_alive_service.dart';
import '../services/notification_service.dart';
import '../utils/app_colors.dart';
import '../utils/startup_helper.dart';
import '../utils/url_launcher_helper.dart';
import '../widgets/legal_documents.dart';
import 'account_settings_screen.dart';
import 'personalization_settings_screen.dart';
import 'api_settings_screen.dart';
import 'asr_settings_screen.dart';
import 'harness_settings_screen.dart';
import 'storage_settings_screen.dart';
import 'log_console_screen.dart';

/// 「原生播放引擎」开关显不显示（② UI，2026-12-08）。
/// ⚠️ 是常量，不是 debug 包判断。③-B（2026-12-08）起正式打开：队列已接上，用户可自行切到 native。
/// （原说法「测完改回 false，true 不许进提交」只适用于 ③ 队列接上之前。）
/// 2026-12-19 用户拍板：默认引擎改为 native（`NativePlaybackStore.ENGINE_DEFAULT`），Dart 回退保留。
const bool kShowEngineSwitch = true;

enum _SettingsLockUiState { acquiring, acquired, lockedByOther, unreachable }

/// 音乐缓存大小 / 已下载大小 / 清理缓存 / 下载目录（2026-12-13）。
///
/// 「下载目录」这一版**只显示、不提供修改**：改目录必须把已下载的歌**移动**过去，
/// 还要有进度、中断可重试（照 customDataPath 那套迁移），那需要一个移动服务，
/// 不在这次允许改动的文件范围里。宁可先不给入口，也不给一个只改设置、
/// 不搬文件的假开关（那样旧目录里的歌会从「已下载」里凭空消失）。
class _MusicStorageCard extends StatefulWidget {
  const _MusicStorageCard();

  @override
  State<_MusicStorageCard> createState() => _MusicStorageCardState();
}

class _MusicStorageCardState extends State<_MusicStorageCard> {
  int? _cacheBytes;
  int? _downloadedBytes;
  String _downloadDir = '';
  bool _clearing = false;

  /// 算「已下载」时认的扩展名。`.part` 是没下完的，不算。
  static const Set<String> _audioExts = {
    '.mp3', '.flac', '.m4a', '.aac', '.ogg', '.opus', '.wav',
  };

  @override
  void initState() {
    super.initState();
    unawaited(_refresh());
  }

  Future<void> _refresh() async {
    final player = context.read<MusicPlayerProvider>();
    final dir = await player.resolveDownloadDir();
    final statRoots = await player.resolveDownloadStatRoots();
    var cache = 0;
    try {
      // 2026-12-18（B 缓存合并）：旧 Dart 缓存 + Android 原生 SimpleCache。
      cache = await player.totalMusicCacheBytes();
    } catch (e) {
      debugPrint('[Settings] 统计音乐缓存失败: $e');
    }
    final downloaded = await _sumAudioBytes(statRoots);
    if (!mounted) return;
    setState(() {
      _downloadDir = dir;
      _cacheBytes = cache;
      _downloadedBytes = downloaded;
    });
  }

  /// 按 [MusicPlayerProvider.resolveDownloadStatRoots] 给的范围合计音频大小
  /// （递归子目录），**不用**下载任务记录 —— 以前下的歌不在任务列表里。
  ///
  /// 2026-12-17：Android 的根是整个 Music（旧下载在 Music 根、新下载在 Music/lx），
  /// 所以这里必须递归，否则只算根目录会漏掉 lx 里的新下载；Windows 的根仍是
  /// `FOLDERID_Music\LxAI`（本身没有子目录约定，递归无副作用）。
  Future<int> _sumAudioBytes(List<String> roots) async {
    var total = 0;
    final seenFiles = <String>{};
    for (final raw in roots) {
      final path = raw.trim();
      if (path.isEmpty) continue;
      try {
        final dir = Directory(path);
        if (!await dir.exists()) continue;
        await for (final e in dir.list(recursive: true, followLinks: false)) {
          if (e is! File) continue;
          // 同一文件可能被多个根覆盖（例如自定义目录落在 Music 里）：只算一次。
          final normalized = e.path.replaceAll('\\', '/').toLowerCase();
          if (!seenFiles.add(normalized)) continue;
          final p = e.path.toLowerCase();
          final dot = p.lastIndexOf('.');
          if (dot < 0 || !_audioExts.contains(p.substring(dot))) continue;
          try {
            total += await e.length();
          } catch (_) {
            // 统计途中文件被删：跳过，别让整次统计失败。
          }
        }
      } catch (e) {
        debugPrint('[Settings] 统计已下载音乐失败: $e');
      }
    }
    return total;
  }

  String _mb(int? bytes) => bytes == null
      ? '计算中…'
      : '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';

  /// 清理音乐缓存。
  ///
  /// 没用 `MusicCacheService.clearAll()`：它会把**正在播放那首**的缓存一起删掉，
  /// 而 LockCachingAudioSource 正在往那个文件里写。这里在同一个缓存目录上
  /// 逐个删，跳过当前曲目的缓存文件及其 `.part` / `.mime` 附带文件。
  /// 下载目录完全不碰（它不在缓存目录里）。
  Future<void> _clearCache() async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('清理音乐缓存'),
        content: Text('会清掉当前播放引擎的音乐缓存（约 ${_mb(_cacheBytes)}），'
            '下次播放要重新从服务器拉。\n\n不会删已下载的歌，也不会动正在播放的那首。'),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('取消')),
          TextButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('清理')),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    final player = context.read<MusicPlayerProvider>();
    final current = player.currentTrack;
    setState(() => _clearing = true);
    var deleted = 0;
    var failed = 0;
    // 2026-12-19：默认 native 后只清当前引擎的缓存；旧 Dart music_cache 保留不删。
    final activeNative = Platform.isAndroid && player.engineMode == 'native';
    if (!activeNative) {
      try {
        final cache = MusicCacheService.instance;
        final keep = (current != null && current.isServer)
            ? (await cache.cacheFileFor(current)).path
            : null;
        final dir = await cache.directory();
        if (await dir.exists()) {
          await for (final e in dir.list(followLinks: false)) {
            if (e is! File) continue;
            if (keep != null && e.path.startsWith(keep)) continue;
            try {
              await e.delete();
              deleted++;
            } catch (err) {
              // 不吞：删不掉要计数，否则提示「已清理」是假的。
              failed++;
              debugPrint('[Settings] 删除音乐缓存失败 ${e.path}: $err');
            }
          }
        }
      } catch (e) {
        failed++;
        debugPrint('[Settings] 清理音乐缓存失败: $e');
      }
    }
    // 2026-12-18（B 缓存合并）：Android 原生 SimpleCache（保留正在播放那首）。
    if (activeNative) {
      try {
        final keepKey = (current != null && current.isServer)
            ? 'music:${MusicCacheService.instance.keyOf(current)}'
            : null;
        deleted += await MusicNotificationService.instance
            .clearNativeMusicCache(keepKey: keepKey);
      } catch (e) {
        failed++;
        debugPrint('[Settings] 清理原生音乐缓存失败: $e');
      }
    }
    // 列表上的「已缓存」标记要跟着变，否则清完了还挂着。
    await player.refreshCacheFlags();
    await _refresh();
    if (!mounted) return;
    setState(() => _clearing = false);
    ScaffoldMessenger.of(context)
      ..clearSnackBars()
      ..showSnackBar(SnackBar(
        content: Text(failed == 0
            ? '已清理 $deleted 个缓存文件'
            : '已清理 $deleted 个，$failed 个删不掉（可能正被占用）'),
      ));
  }

  @override
  Widget build(BuildContext context) {
    final custom =
        context.watch<SettingsProvider>().settings.musicDownloadPath.trim();
    return Card(
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
      child: Column(
        children: [
          ListTile(
            leading: const Icon(Icons.cached, color: Color(0xFF0284C7)),
            title: const Text('音乐缓存'),
            subtitle: Text(_mb(_cacheBytes)),
            trailing: TextButton(
              onPressed: _clearing ? null : _clearCache,
              child: Text(_clearing ? '清理中…' : '清理缓存'),
            ),
          ),
          const Divider(height: 1),
          ListTile(
            leading: const Icon(Icons.download_done_outlined,
                color: Color(0xFF0284C7)),
            title: const Text('已下载音乐'),
            subtitle: Text(_mb(_downloadedBytes)),
          ),
          const Divider(height: 1),
          // 「已识别的本地文件」单独一行：导入文件夹认领来的外部文件不算
          // 「已下载」，所以上面那行不并用户导入的文件夹。但 Android 的
          // 「已下载」标签本身按整个 Music 认（2026-12-17），统计也跟着算整个
          // Music；Windows 仍只算下载目录 `FOLDERID_Music\LxAI`。
          AnimatedBuilder(
            animation: LocalTrackIndexService.instance,
            builder: (context, _) => ListTile(
              leading: const Icon(Icons.library_music_outlined,
                  color: Color(0xFF0284C7)),
              title: const Text('已识别的本地文件'),
              subtitle:
                  Text('${LocalTrackIndexService.instance.count} 首'),
            ),
          ),
          const Divider(height: 1),
          ListTile(
            leading: const Icon(Icons.folder_outlined,
                color: Color(0xFF0284C7)),
            title: Text(custom.isNotEmpty ? '下载目录（自定义）' : '下载目录（默认）'),
            subtitle: SelectableText(
                _downloadDir.isEmpty ? '计算中…' : _downloadDir),
          ),
        ],
      ),
    );
  }
}

class SettingsScreen extends StatefulWidget {
  const SettingsScreen({super.key});

  @override
  State<SettingsScreen> createState() => _SettingsScreenState();
}

class _SettingsScreenState extends State<SettingsScreen>
    with WidgetsBindingObserver {
  /// 获取设置编辑锁的状态，区分其他设备占用与服务器不可达。
  ///
  /// 为什么要有这块：设置是整份推送的（54 个字段一次），两端同时改会互相覆盖 ——
  /// 在 A 上刚调好字体，B 改个头像整份推上去，字体又变回去。时间戳只能裁决
  /// 「先后」，裁决不了「同时」，所以进这一页先抢一把锁（服务端 90 秒过期）。
  ///
  /// 被其他设备占用时仍可查看当前值；服务器不可达时单独提示原因。
  _SettingsLockUiState _lockUiState = _SettingsLockUiState.acquiring;

  /// 只读时盯着锁的定时器。
  ///
  /// 没有它的话，A 改完退出、B 还得自己点「重试」才能编辑 —— 而用户的正常
  /// 操作顺序就是"这边改完那边接着改"，多一步手点很怪。
  /// 3 秒一次只读轮询，响应只有几十字节，且只在「两端同时开着设置」这种少数
  /// 情况下才会跑，正常人完全碰不到。
  Timer? _lockWatchTimer;

  /// ⚠️ 必须在这里抓住 provider：`_releaseSettingsLock()` 是在 `dispose()` 里调的，
  ///    那时 `context` 已失效，现场 `context.read` 必然抛异常 → 锁永远交不回去 →
  ///    另一台设备要傻等 90 秒 TTL 过期。和 `asr_settings_screen.dart` 是同一个形状的坑。
  late final SettingsProvider _settingsProv;

  @override
  void initState() {
    super.initState();
    _settingsProv = context.read<SettingsProvider>();
    // 桌面歌词的悬浮窗权限要跳系统页去开，回来时 App 会走一次 resume。
    // 不加这一行的话，用户开完权限切回来，开关是开着的、但浮窗**不出现** ——
    // 他只能再去点一次别的设置或切一次歌才生效，看起来就是「权限开了没用」。
    WidgetsBinding.instance.addObserver(this);
    _acquireSettingsLock();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    super.didChangeAppLifecycleState(state);
    if (state != AppLifecycleState.resumed) return;
    // 从系统设置页回来：重新问一次有没有权限，有就立刻把歌词浮窗推上去。
    unawaited(_resumeDesktopLyricsIfGranted());
  }

  /// 用户可能刚在系统页给了悬浮窗权限 —— 补一次显示。
  ///
  /// 三条前提缺一不可：开关是开的、现在有权限、当前有歌且有歌词。
  /// 任何一条不满足就什么都不做（不要弹提示，用户没问）。
  Future<void> _resumeDesktopLyricsIfGranted() async {
    final s = _settingsProv.settings;
    if (!s.desktopLyricsEnabled) return;
    final granted = await DesktopLyricsService.instance.refreshAvailability();
    if (!granted || !mounted) return;
    // 让 provider 按当前播放位置重推一次（它会自己判重，同句不会重复发）。
    unawaited(context.read<MusicPlayerProvider>().pushDesktopLyricsNow());
  }

  @override
  void dispose() {
    _lockWatchTimer?.cancel();
    // 和 initState 里的 addObserver 成对；漏了会在这个页面销毁后
    // 继续收到生命周期回调，而那时 context 已失效。
    WidgetsBinding.instance.removeObserver(this);
    // 离开设置页就放锁。注意 push 进子页面（API/语音/个性化…）时本页不会
    // dispose，锁会一直握着 —— 这是想要的：那些子页面也在改同一份设置。
    _releaseSettingsLock();
    super.dispose();
  }

  Future<void> _acquireSettingsLock() async {
    _lockWatchTimer?.cancel();
    _lockWatchTimer = null;
    if (mounted) {
      setState(() => _lockUiState = _SettingsLockUiState.acquiring);
    }
    final result = await SyncService.instance.acquireSettingsLock(
      userId: _settingsProv.syncUserId,
      clientSessionId: _settingsProv.clientSessionId,
    );
    if (!mounted) return;
    setState(() => _lockUiState = _toLockUiState(result));
    if (result == SettingsLockResult.lockedByOther) {
      _startLockWatch();
    }
  }

  _SettingsLockUiState _toLockUiState(SettingsLockResult result) {
    switch (result) {
      case SettingsLockResult.acquired:
        return _SettingsLockUiState.acquired;
      case SettingsLockResult.lockedByOther:
        return _SettingsLockUiState.lockedByOther;
      case SettingsLockResult.unreachable:
        return _SettingsLockUiState.unreachable;
    }
  }

  /// 只读时每 3 秒问一次"那把锁还在别人手里吗"，释放了自动恢复编辑。
  void _startLockWatch() {
    _lockWatchTimer?.cancel();
    _lockWatchTimer = Timer.periodic(const Duration(seconds: 3), (timer) async {
      final sp = _settingsProv;
      final stillLocked = await SyncService.instance.isSettingsLockedByOther(
        userId: sp.syncUserId,
        clientSessionId: sp.clientSessionId,
      );
      if (!mounted) {
        timer.cancel();
        return;
      }
      if (stillLocked) return;
      // 查询显示锁已释放：重新获取，确认成功前仍保持交互禁用。
      timer.cancel();
      _lockWatchTimer = null;
      await _acquireSettingsLock();
    });
  }

  void _releaseSettingsLock() {
    // 不碰 context：本方法唯一调用点是 dispose()，见字段注释。
    final sp = _settingsProv;
    unawaited(SyncService.instance.releaseSettingsLock(
      userId: sp.syncUserId,
      clientSessionId: sp.clientSessionId,
    ));
  }

  @override
  Widget build(BuildContext context) {
    final settingsProvider = context.watch<SettingsProvider>();
    final s = settingsProvider.settings;
    // 只 select 引擎这两个字段：watch 整个 MusicPlayerProvider 会让设置页跟着播放进度每帧重建。
    final (engineMode, engineSwitching) =
        context.select<MusicPlayerProvider, (String, bool)>(
            (m) => (m.engineMode, m.isEngineSwitching));
    final isDark = Theme.of(context).brightness == Brightness.dark;

    return Scaffold(
      appBar: AppBar(
        title: const Text('系统设置'),
      ),
      body: Column(
        children: [
          // 只有服务端明确报告另一台设备占用时，才显示「被占用」。
          //
          // 常驻而不是"弹一下"：弹窗会被划掉，划掉之后用户就会去点、
          // 改、然后被覆盖，接着开始怀疑"设置存不住"。
          if (_lockUiState == _SettingsLockUiState.acquiring)
            Container(
              width: double.infinity,
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
              child: const Row(
                children: [
                  SizedBox(
                    width: 16,
                    height: 16,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  ),
                  SizedBox(width: 8),
                  Text('正在连接服务器确认设置编辑状态…'),
                ],
              ),
            ),
          if (_lockUiState == _SettingsLockUiState.lockedByOther)
            Container(
              width: double.infinity,
              color: isDark ? const Color(0xFF3A2A12) : const Color(0xFFFFF4E5),
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
              child: Row(
                children: [
                  const Icon(Icons.lock_outline, size: 18, color: Color(0xFFD97706)),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      '另一台设备正在修改设置，这里暂时只能查看',
                      style: TextStyle(
                        fontSize: 13,
                        color: isDark ? const Color(0xFFFCD34D) : const Color(0xFF92400E),
                      ),
                    ),
                  ),
                  TextButton(
                    onPressed: _acquireSettingsLock,
                    child: const Text('重试', style: TextStyle(fontSize: 12)),
                  ),
                ],
              ),
            ),
          if (_lockUiState == _SettingsLockUiState.unreachable)
            Container(
              width: double.infinity,
              color: isDark ? const Color(0xFF1E293B) : const Color(0xFFEFF6FF),
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
              child: Row(
                children: [
                  const Icon(Icons.cloud_off_outlined, size: 18, color: Color(0xFF3B82F6)),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      '无法连接服务器，暂时不能修改设置',
                      style: TextStyle(
                        fontSize: 13,
                        color: isDark ? const Color(0xFFBFDBFE) : const Color(0xFF1E40AF),
                      ),
                    ),
                  ),
                  TextButton(
                    onPressed: _acquireSettingsLock,
                    child: const Text('重试', style: TextStyle(fontSize: 12)),
                  ),
                ],
              ),
            ),
          // 设置没推上云（服务器离线）→ 明确告诉用户"已暂存，会补"。
          //
          // 不说的话用户以为改成功了，换台设备/重装后就发现配置没了，
          // 而且完全不知道该怪谁。
          if (settingsProvider.settingsPushError != null)
            Container(
              width: double.infinity,
              color: isDark ? const Color(0xFF2A3441) : const Color(0xFFEFF6FF),
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
              child: Row(
                children: [
                  const Icon(Icons.cloud_off_outlined, size: 18, color: Color(0xFF3B82F6)),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      settingsProvider.settingsPushError!,
                      style: TextStyle(
                        fontSize: 13,
                        color: isDark ? const Color(0xFFBFDBFE) : const Color(0xFF1E40AF),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          Expanded(
            // 未确认拿到锁时禁用设置项；「被占用」和「服务器不可达」分别显示原因。
            child: AbsorbPointer(
              absorbing: _lockUiState != _SettingsLockUiState.acquired,
              child: ListView(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
        children: [
          // 头部版本与状态
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 8),
            child: Row(
              children: [
                const Text(
                  '应用配置中心',
                  style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold),
                ),
                const Spacer(),
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                  decoration: BoxDecoration(
                    color: isDark ? const Color(0xFF1E293B) : const Color(0xFFE2E8F0),
                    borderRadius: BorderRadius.circular(12),
                  ),
                  child: const Text('v1.0.1', style: TextStyle(fontSize: 12)),
                ),
              ],
            ),
          ),
          const SizedBox(height: 8),

          // --- 五大分类设置入口 ---
          _buildCategoryCard(
            context,
            icon: Icons.manage_accounts_outlined,
            iconColor: const Color(0xFF0284C7),
            title: '账户设置',
            subtitle: '账号、用户名、用户头像、AI名称、AI头像、修改密码',
            onTap: () => Navigator.push(
              context,
              MaterialPageRoute(builder: (_) => const AccountSettingsScreen()),
            ),
          ),
          _buildCategoryCard(
            context,
            icon: Icons.palette_outlined,
            iconColor: Colors.deepPurple,
            title: '个性化设置',
            subtitle: '自定义背景、字体大小(13-18px)、透明度、启动页设置、回复逻辑',
            onTap: () => Navigator.push(
              context,
              MaterialPageRoute(builder: (_) => const PersonalizationSettingsScreen()),
            ),
          ),
          _buildCategoryCard(
            context,
            icon: Icons.hub_outlined,
            iconColor: Colors.teal,
            title: '大模型 API 设置',
            subtitle: '点击「+」添加 API 地址、Key、模型名、专属上下文滑动截断、卡片管理',
            trailingBadge: '${s.apiEndpoints.length} 个端点',
            onTap: () => Navigator.push(
              context,
              MaterialPageRoute(builder: (_) => const ApiSettingsScreen()),
            ),
          ),
          _buildCategoryCard(
            context,
            icon: Icons.record_voice_over_outlined,
            iconColor: Colors.amber.shade800,
            title: '语音转写与合成设置 (ASR/TTS)',
            subtitle: '语音识别(SenseVoice/Groq)与语音朗读(手机自带/CosyVoice/OpenAI/微软)',
            onTap: () => Navigator.push(
              context,
              MaterialPageRoute(builder: (_) => const AsrSettingsScreen()),
            ),
          ),
          _buildCategoryCard(
            context,
            icon: Icons.terminal_outlined,
            iconColor: Colors.indigo,
            title: '本地 Agent 设置',
            subtitle: '电脑本地 Agent 桥接、免公网 IP 反向长连接、工作区会话刷新',
            trailingBadge: s.isHarnessOnline ? '在线' : '离线',
            badgeColor: s.isHarnessOnline ? Colors.green : Colors.grey,
            onTap: () => Navigator.push(
              context,
              MaterialPageRoute(builder: (_) => const HarnessSettingsScreen()),
            ),
          ),
          _buildCategoryCard(
            context,
            icon: Icons.folder_open_outlined,
            iconColor: const Color(0xFF0284C7),
            title: '数据与缓存存储路径',
            subtitle: s.customDataPath.isNotEmpty ? s.customDataPath : '打开系统资源管理器选择本地录音与临时缓存目录',
            trailingBadge: s.customDataPath.isNotEmpty ? '自定义' : '默认沙盒',
            badgeColor: s.customDataPath.isNotEmpty ? Colors.blue : Colors.grey,
            onTap: () => Navigator.push(
              context,
              MaterialPageRoute(builder: (_) => const StorageSettingsScreen()),
            ),
          ),
          // 音乐的缓存与下载占用：和上面那张卡同属「存储」，所以紧跟着放。
          const _MusicStorageCard(),
          const SizedBox(height: 16),

          // --- 音乐 ---
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 8),
            child: Text(
              '音乐',
              style: TextStyle(
                fontSize: 15,
                fontWeight: FontWeight.bold,
                color: AppColors.secondary(context),
              ),
            ),
          ),
          Card(
            shape:
                RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
            child: Column(
              children: [
                ListTile(
                  leading: const Icon(Icons.sd_storage_outlined,
                      color: Color(0xFF0284C7)),
                  title: const Text('音乐缓存上限'),
                  subtitle: Text(
                    s.musicCacheCapMb <= 0
                        ? '不限（听过的歌一直留着）'
                        : '${s.musicCacheCapMb} MB，超了按最久没听的删',
                  ),
                  trailing: const Icon(Icons.arrow_forward_ios, size: 14),
                  onTap: () => _pickMusicCacheCap(settingsProvider),
                ),
                const Divider(height: 1),
                SwitchListTile(
                  secondary: const Icon(Icons.lock_outline,
                      color: Color(0xFF0284C7)),
                  title: const Text('锁屏显示歌名'),
                  subtitle: const Text('关掉后锁屏只显示"有媒体在播放"，不露歌名'),
                  value: s.musicShowOnLockScreen,
                  onChanged: settingsProvider.setMusicShowOnLockScreen,
                ),
                // ⚠️ 这里原本有个「通知栏显示歌词」开关，已删除。
                //
                // 用户 2026-11-30 21:05 澄清：「不是通知栏歌词，是桌面歌词，
                // 通知栏不显示歌词，太挤了」。他当初说的「歌词开关按钮」指的是
                // **通知栏上那颗「词」按钮**（控制桌面浮窗），不是设置项。
                // 所以通知栏正文现在只显示歌手，歌词只归桌面浮窗。
                const Divider(height: 1),
                SwitchListTile(
                  secondary: const Icon(Icons.album_outlined,
                      color: Color(0xFF0284C7)),
                  title: const Text('通知栏显示专辑封面'),
                  subtitle: const Text('读取音频文件里内嵌的封面图；没有就不显示'),
                  value: s.musicNotificationArtwork,
                  onChanged: settingsProvider.setMusicNotificationArtwork,
                ),
                const Divider(height: 1),
                SwitchListTile(
                  secondary: const Icon(Icons.widgets_outlined,
                      color: Color(0xFF0284C7)),
                  title: const Text('小组件显示歌词'),
                  subtitle: const Text('桌面上那个音乐小组件多显示一行当前歌词'),
                  value: s.musicWidgetLyric,
                  onChanged: settingsProvider.setMusicWidgetLyric,
                ),
                // 桌面歌词只在手机端有意义：电脑端没有「悬浮在其他窗口上层」
                // 这件事（要做也是 Win32 置顶窗口，属于另一批）。
                if (Platform.isAndroid) ...[
                  // 播放引擎开关（② UI，2026-12-08）：被 kShowEngineSwitch 藏着，见文件顶部。
                  // 切换中 onChanged 设 null（变灰），防连点。
                  if (kShowEngineSwitch) ...[
                    const Divider(height: 1),
                    SwitchListTile(
                      secondary: const Icon(Icons.memory_outlined,
                          color: Color(0xFF0284C7)),
                      title: const Text('原生播放引擎'),
                      subtitle: Text(
                        engineMode == 'native'
                            ? '强停后小组件可直接出声'
                            : '切到 Dart 后，强停 App 时点小组件需要重新打开 App 才能播放',
                      ),
                      value: engineMode == 'native',
                      onChanged: engineSwitching ? null : _toggleEngine,
                    ),
                  ],
                  const Divider(height: 1),
                  SwitchListTile(
                    secondary: const Icon(Icons.subtitles_outlined,
                        color: Color(0xFF0284C7)),
                    title: const Text('桌面歌词'),
                    subtitle: Text(
                      s.desktopLyricsEnabled
                          ? '浮在别的 App 上面，可拖动、松手贴边'
                          : '需要「显示在其他应用上层」权限，打开时会跳系统设置',
                    ),
                    value: s.desktopLyricsEnabled,
                    onChanged: (v) => _toggleDesktopLyrics(settingsProvider, v),
                  ),
                  if (s.desktopLyricsEnabled) ...[
                    ListTile(
                      leading: const Icon(Icons.format_size,
                          color: Color(0xFF0284C7)),
                      title: const Text('歌词字号'),
                      subtitle: Text(
                          '${s.desktopLyricsTextScale}%（默认 100%）'),
                      trailing: const Icon(Icons.arrow_forward_ios, size: 14),
                      onTap: () => _pickLyricsScale(settingsProvider),
                    ),
                    ListTile(
                      leading: const Icon(Icons.palette_outlined,
                          color: Color(0xFF0284C7)),
                      title: const Text('歌词颜色'),
                      subtitle: const Text('深色壁纸建议白色，浅色壁纸换深色'),
                      trailing: const Icon(Icons.arrow_forward_ios, size: 14),
                      onTap: () => _pickLyricsColor(settingsProvider),
                    ),
                  ],
                ],
              ],
            ),
          ),
          const SizedBox(height: 16),

          // --- 后台运行与通知（手机端专属：电脑端不需要这些系统授权）---
          const _BackgroundPermissionCard(),
          const SizedBox(height: 16),

          // --- 剩余直接展示的系统功能 ---
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 8),
            child: Text(
              '系统与常规维护',
              style: TextStyle(
                fontSize: 15,
                fontWeight: FontWeight.bold,
                // 语义色，别写 Colors.grey：那是照浅色背景调的，深色模式下既偏暗
                // 又和 Material 3 自己算出来的次级文字色不一致。
                color: AppColors.secondary(context),
              ),
            ),
          ),

          // 1. 日夜模式
          Card(
            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
            child: SwitchListTile(
              secondary: Icon(
                settingsProvider.isDarkMode ? Icons.dark_mode : Icons.light_mode,
                color: const Color(0xFF0284C7),
              ),
              title: const Text('深色模式 (Dark Theme)'),
              subtitle: const Text('切换日间明亮与纯黑科技暗调'),
              value: settingsProvider.isDarkMode,
              onChanged: (val) => settingsProvider.toggleTheme(),
            ),
          ),
          const SizedBox(height: 10),

          // 2. 开机自动启动（仅 Windows）。
          //
          // 从「本地 Agent 设置」挪过来的：它管的是"开机会不会自动把 App 拉起来"，
          // 属于**这台机器**的系统行为，跟"桥接怎么连"没关系。放在 Agent 那一页里，
          // 用户根本想不到去那儿找。
          if (Platform.isWindows) ...[
            const _LaunchAtStartupCard(),
            const SizedBox(height: 10),
          ],

          // 2. GitHub 官方更新源 (支持 Android / Windows 自动平台固件匹配与检测)
          const _GithubReleaseCard(),
          const SizedBox(height: 10),

          // 4. APP 检修与调试设置
          Card(
            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Row(
                    children: [
                      Icon(Icons.build_circle_outlined, color: Color(0xFF0284C7)),
                      SizedBox(width: 8),
                      Text('APP 检修与调试日志', style: TextStyle(fontWeight: FontWeight.bold, fontSize: 15)),
                    ],
                  ),
                  SwitchListTile(
                    contentPadding: EdgeInsets.zero,
                    title: const Text('显示悬浮调试球', style: TextStyle(fontSize: 14)),
                    subtitle: const Text('在右下角提供轻量 🪲 调试按钮，方便随时排查', style: TextStyle(fontSize: 12)),
                    value: s.showDebugFab,
                    onChanged: (val) {
                      s.showDebugFab = val;
                      settingsProvider.updateSettings(s);
                    },
                  ),
                  const SizedBox(height: 6),
                  Row(
                    children: [
                      Expanded(
                        child: OutlinedButton.icon(
                          icon: const Icon(Icons.bug_report_outlined, size: 16),
                          label: const Text('打开控制台'),
                          onPressed: () {
                            Navigator.push(
                              context,
                              MaterialPageRoute(builder: (_) => const LogConsoleScreen()),
                            );
                          },
                        ),
                      ),
                      const SizedBox(width: 12),
                      Expanded(
                        child: OutlinedButton.icon(
                          icon: const Icon(Icons.copy, size: 16),
                          label: const Text('复制日志'),
                          onPressed: () {
                            Clipboard.setData(ClipboardData(
                              text: AppLogger.instance.exportAsString(),
                            ));
                            ScaffoldMessenger.of(context)..clearSnackBars()..showSnackBar(
                              const SnackBar(content: Text('运行日志已复制到剪贴板')),
                            );
                          },
                        ),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ),
          const SizedBox(height: 24),
        ],
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildCategoryCard(
    BuildContext context, {
    required IconData icon,
    required Color iconColor,
    required String title,
    required String subtitle,
    required VoidCallback onTap,
    String? trailingBadge,
    Color? badgeColor,
  }) {
    return Card(
      margin: const EdgeInsets.only(bottom: 12),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
      child: ListTile(
        contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
        leading: Container(
          padding: const EdgeInsets.all(8),
          decoration: BoxDecoration(
            color: iconColor.withOpacity(0.12),
            borderRadius: BorderRadius.circular(8),
          ),
          child: Icon(icon, color: iconColor, size: 24),
        ),
        title: Text(
          title,
          style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 15),
        ),
        subtitle: Padding(
          padding: const EdgeInsets.only(top: 3),
          child: Text(
            subtitle,
            style: TextStyle(fontSize: 12, color: AppColors.secondary(context)),
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
          ),
        ),
        trailing: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (trailingBadge != null) ...[
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                decoration: BoxDecoration(
                  color: (badgeColor ?? const Color(0xFF0284C7)).withOpacity(0.15),
                  borderRadius: BorderRadius.circular(6),
                ),
                child: Text(
                  trailingBadge,
                  style: TextStyle(
                    fontSize: 11,
                    color: badgeColor ?? const Color(0xFF0284C7),
                    fontWeight: FontWeight.bold,
                  ),
                ),
              ),
              const SizedBox(width: 4),
            ],
            Icon(Icons.arrow_forward_ios, size: 14, color: AppColors.faint(context)),
          ],
        ),
        onTap: onTap,
      ),
    );
  }

  /// 让用户挑音乐缓存上限。
  ///
  /// 给的是「档位」而不是输入框：绝大多数人只会想"别占太多"，手输数字还得
  /// 先琢磨 1 GB 是多少 MB。档位不够用时再说，别一开始就做成滑块。
  Future<void> _pickMusicCacheCap(SettingsProvider sp) async {
    // 单位 MB。0 放最前面（最省心），其余按容量递增。
    const options = <int>[0, 128, 256, 512, 1024, 2048, 4096];
    final current = sp.settings.musicCacheCapMb;
    final picked = await showModalBottomSheet<int>(
      context: context,
      builder: (ctx) => SafeArea(
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Padding(
                padding: EdgeInsets.fromLTRB(20, 16, 20, 8),
                child: Align(
                  alignment: Alignment.centerLeft,
                  child: Text('音乐缓存上限',
                      style: TextStyle(
                          fontSize: 16, fontWeight: FontWeight.w700)),
                ),
              ),
              for (final mb in options)
                ListTile(
                  title: Text(mb == 0 ? '不限' : '$mb MB'),
                  subtitle: mb == 0
                      ? const Text('听过的歌一直留着，不会被自动清掉')
                      : (mb == 512
                          ? const Text('默认值，约一百多首歌')
                          : null),
                  trailing: mb == current
                      ? const Icon(Icons.check, color: Color(0xFF0284C7))
                      : null,
                  onTap: () => Navigator.pop(ctx, mb),
                ),
            ],
          ),
        ),
      ),
    );
    if (picked != null) sp.setMusicCacheCapMb(picked);
  }

  /// 切播放引擎。结果（含 3 秒回滚）由 provider 给出，这里只负责把要说的话弹出来。
  Future<void> _toggleEngine(bool native) async {
    final msg = await context
        .read<MusicPlayerProvider>()
        .switchEngine(native ? 'native' : 'dart');
    if (!mounted || msg == null) return;
    ScaffoldMessenger.of(context)
      ..clearSnackBars()
      ..showSnackBar(SnackBar(
        content: Text(msg),
        duration: const Duration(seconds: 5),
      ));
  }

  /// 打开 / 关闭桌面歌词。
  ///
  /// 打开时**必须**先确认悬浮窗权限：`SYSTEM_ALERT_WINDOW` 不在运行时权限
  /// 模型里，`requestPermissions()` 那套对它无效，只能跳系统设置页让用户手开。
  /// 所以这里会把开关**先留着开**（用户回来时它会生效），同时提示去开权限 ——
  /// 反过来「点了开着但没反应」才是最糟的形状。
  Future<void> _toggleDesktopLyrics(SettingsProvider sp, bool enabled) async {
    if (!enabled) {
      sp.setDesktopLyricsEnabled(false);
      await DesktopLyricsService.instance.hide();
      return;
    }
    sp.setDesktopLyricsEnabled(true);
    final ok = await DesktopLyricsService.instance.ensurePermission();
    if (!mounted) return;
    if (!ok) {
      ScaffoldMessenger.of(context)
        ..clearSnackBars()
        ..showSnackBar(const SnackBar(
          content: Text('请在系统页面里允许「显示在其他应用上层」，回来后即可生效'),
          duration: Duration(seconds: 5),
        ));
    }
  }

  /// 挑桌面歌词字号。
  Future<void> _pickLyricsScale(SettingsProvider sp) async {
    const options = <int>[75, 90, 100, 115, 130, 150];
    final current = sp.settings.desktopLyricsTextScale;
    final picked = await showModalBottomSheet<int>(
      context: context,
      builder: (ctx) => SafeArea(
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Padding(
                padding: EdgeInsets.fromLTRB(20, 16, 20, 8),
                child: Align(
                  alignment: Alignment.centerLeft,
                  child: Text('歌词字号',
                      style: TextStyle(
                          fontSize: 16, fontWeight: FontWeight.w700)),
                ),
              ),
              for (final p in options)
                ListTile(
                  title: Text('$p%'),
                  subtitle: p == 100 ? const Text('默认') : null,
                  trailing: p == current
                      ? const Icon(Icons.check, color: Color(0xFF0284C7))
                      : null,
                  onTap: () => Navigator.pop(ctx, p),
                ),
            ],
          ),
        ),
      ),
    );
    if (picked != null) {
      sp.setDesktopLyricsTextScale(picked);
      await DesktopLyricsService.instance.applyStyle(sp.settings);
    }
  }

  /// 挑桌面歌词颜色。给几档常用色，不做取色器 —— 那是几十行代码换一点自由度。
  Future<void> _pickLyricsColor(SettingsProvider sp) async {
    // ARGB：白 / 淡黄 / 天蓝 / 粉 / 绿 / 黑（浅色壁纸用）
    const options = <int>[
      0xFFFFFFFF,
      0xFFFFF3B0,
      0xFF7DD3FC,
      0xFFFDA4AF,
      0xFF86EFAC,
      0xFF111827,
    ];
    const names = <String>['白色', '淡黄', '天蓝', '粉红', '浅绿', '深灰'];
    final current = sp.settings.desktopLyricsColor;
    final picked = await showModalBottomSheet<int>(
      context: context,
      builder: (ctx) => SafeArea(
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Padding(
                padding: EdgeInsets.fromLTRB(20, 16, 20, 8),
                child: Align(
                  alignment: Alignment.centerLeft,
                  child: Text('歌词颜色',
                      style: TextStyle(
                          fontSize: 16, fontWeight: FontWeight.w700)),
                ),
              ),
              for (var i = 0; i < options.length; i++)
                ListTile(
                  leading: Container(
                    width: 24,
                    height: 24,
                    decoration: BoxDecoration(
                      color: Color(options[i]),
                      borderRadius: BorderRadius.circular(6),
                      border: Border.all(
                          color: AppColors.divider(context), width: 1),
                    ),
                  ),
                  title: Text(names[i]),
                  trailing: options[i] == current
                      ? const Icon(Icons.check, color: Color(0xFF0284C7))
                      : null,
                  onTap: () => Navigator.pop(ctx, options[i]),
                ),
            ],
          ),
        ),
      ),
    );
    if (picked != null) {
      sp.setDesktopLyricsColor(picked);
      await DesktopLyricsService.instance.applyStyle(sp.settings);
    }
  }
}

/// 后台运行与通知权限卡片（仅 Android 有意义）。
///
/// 这三项决定了"手机能不能在后台持续收消息 / 收到授权提醒"：
/// · 通知权限：Android 13+ 必须授权，否则收不到授权提醒（保活通知也不可见）；
/// · 电池优化白名单：不加白名单，系统随时可能把后台进程回收；
/// · 后台数据：部分机型默认限制后台流量，需要在系统设置里手动放开
///   （没有公开 API，只能把用户送到应用详情页）。
class _BackgroundPermissionCard extends StatefulWidget {
  const _BackgroundPermissionCard();

  @override
  State<_BackgroundPermissionCard> createState() => _BackgroundPermissionCardState();
}

class _BackgroundPermissionCardState extends State<_BackgroundPermissionCard>
    with WidgetsBindingObserver {
  bool _loading = true;
  bool _notifyGranted = false;
  bool _ignoringBattery = false;

  bool get _isAndroid => !kIsWeb && Platform.isAndroid;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _refresh();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // 用户从系统设置页回来时刷新状态
    if (state == AppLifecycleState.resumed) _refresh();
  }

  Future<void> _refresh() async {
    if (!_isAndroid) {
      if (mounted) setState(() => _loading = false);
      return;
    }
    final notify = await NotificationService.instance.hasPermission();
    final battery = await KeepAliveService.isIgnoringBatteryOptimizations();
    if (!mounted) return;
    setState(() {
      _notifyGranted = notify;
      _ignoringBattery = battery;
      _loading = false;
    });
  }

  Widget _row({
    required IconData icon,
    required String title,
    required String subtitle,
    required bool granted,
    required VoidCallback onTap,
    required String actionLabel,
  }) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 6),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(icon, size: 18, color: granted ? Colors.green : Colors.orange),
          const SizedBox(width: 8),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(title, style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600)),
                const SizedBox(height: 2),
                Text(subtitle, style: TextStyle(fontSize: 11, color: AppColors.secondary(context))),
              ],
            ),
          ),
          const SizedBox(width: 8),
          granted
              ? const Padding(
                  padding: EdgeInsets.only(top: 4),
                  child: Text('已允许', style: TextStyle(fontSize: 12, color: Colors.green)),
                )
              : OutlinedButton(
                  style: OutlinedButton.styleFrom(
                    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                    minimumSize: const Size(0, 30),
                  ),
                  onPressed: onTap,
                  child: Text(actionLabel, style: const TextStyle(fontSize: 12)),
                ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    if (!_isAndroid) return const SizedBox.shrink();

    return Card(
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Row(
              children: [
                Icon(Icons.cloud_sync_outlined, size: 20, color: Color(0xFF0284C7)),
                SizedBox(width: 8),
                Text('后台运行与通知', style: TextStyle(fontSize: 15, fontWeight: FontWeight.bold)),
              ],
            ),
            const SizedBox(height: 4),
            Text(
              '这几项决定手机在后台还能不能持续收消息、以及电脑端请求授权时能不能提醒到你。',
              style: TextStyle(fontSize: 11, color: AppColors.secondary(context)),
            ),
            const SizedBox(height: 10),
            if (_loading)
              const Padding(
                padding: EdgeInsets.symmetric(vertical: 12),
                child: Center(child: SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2))),
              )
            else ...[
              _row(
                icon: _notifyGranted ? Icons.notifications_active : Icons.notifications_off_outlined,
                title: '通知权限',
                subtitle: _notifyGranted
                    ? '已允许：电脑端请求授权时会弹通知提醒'
                    : '未允许：App 在后台时收不到授权提醒',
                granted: _notifyGranted,
                actionLabel: '去授权',
                onTap: () async {
                  await NotificationService.instance.ensurePermission();
                  await _refresh();
                },
              ),
              const Divider(height: 1),
              _row(
                icon: _ignoringBattery ? Icons.battery_charging_full : Icons.battery_alert_outlined,
                title: '电池优化白名单',
                subtitle: _ignoringBattery
                    ? '已加入：系统不会随意回收后台进程'
                    : '未加入：系统可能随时冻结后台，导致掉线',
                granted: _ignoringBattery,
                actionLabel: '去设置',
                onTap: () async {
                  await KeepAliveService.requestIgnoreBatteryOptimizations();
                  await Future.delayed(const Duration(seconds: 2));
                  await _refresh();
                },
              ),
              const Divider(height: 1),
              _row(
                icon: Icons.signal_cellular_alt,
                title: '后台数据',
                subtitle: '部分机型默认限制后台流量；此开关没有公开接口，需在系统设置里手动放开',
                granted: false,
                actionLabel: '打开设置',
                onTap: () => KeepAliveService.openAppSettings(),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

class _GithubReleaseCard extends StatefulWidget {
  const _GithubReleaseCard();

  @override
  State<_GithubReleaseCard> createState() => _GithubReleaseCardState();
}

class _GithubReleaseCardState extends State<_GithubReleaseCard> {
  bool _isChecking = false;

  Future<void> _handleCheckUpdate() async {
    if (_isChecking) return;
    setState(() => _isChecking = true);

    try {
      final result = await UpdateService.checkUpdate();
      if (!mounted) return;

      if (!result.isSuccess) {
        ScaffoldMessenger.of(context)..clearSnackBars()..showSnackBar(
          SnackBar(
            content: Text(result.errorMessage ?? '检查更新失败，请稍后重试'),
            backgroundColor: Colors.redAccent,
          ),
        );
        return;
      }

      if (result.hasUpdate) {
        // 先检查本地是否已有下载好的安装包
        final cachedFile = await UpdateService.checkCachedPackage(
          result.latestVersion,
          result.matchedAssetFileName,
          result.fileSize,
        );

        if (!mounted) return;

        // 如果已经下载了安装包，直接呼出系统安装界面
        if (cachedFile != null && !kIsWeb && Platform.isAndroid) {
          ScaffoldMessenger.of(context)..clearSnackBars()..showSnackBar(
            SnackBar(
              content: Text('已在本地检测到 v${result.latestVersion} 完整安装包，正在弹出系统安装...'),
              backgroundColor: const Color(0xFF10B981),
              duration: const Duration(seconds: 3),
            ),
          );
          await UpdateService.installCachedPackage(cachedFile.path);
        }

        _showUpdateDialog(result, cachedFile);
      } else {
        ScaffoldMessenger.of(context)..clearSnackBars()..showSnackBar(
          SnackBar(
            content: Text('🎉 当前已是最新版本 (v${result.currentVersion}) · [${result.platformName}]'),
            backgroundColor: const Color(0xFF10B981),
            duration: const Duration(seconds: 3),
          ),
        );
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context)..clearSnackBars()..showSnackBar(
          SnackBar(
            content: Text('检测发生异常: $e'),
            backgroundColor: Colors.redAccent,
          ),
        );
      }
    } finally {
      if (mounted) {
        setState(() => _isChecking = false);
      }
    }
  }

  void _showUpdateDialog(UpdateCheckResult result, File? cachedFile) {
    showDialog(
      context: context,
      barrierDismissible: true,
      builder: (ctx) => _UpdateDownloadDialog(result: result, initialCachedFile: cachedFile),
    );
  }

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;

    return Card(
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                const Icon(Icons.cloud_sync_outlined, color: Color(0xFF0284C7)),
                const SizedBox(width: 8),
                const Text('GitHub 官方发布源', style: TextStyle(fontWeight: FontWeight.bold, fontSize: 15)),
                const Spacer(),
                ElevatedButton(
                  style: ElevatedButton.styleFrom(
                    backgroundColor: const Color(0xFF0284C7),
                    foregroundColor: Colors.white,
                    padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                  ),
                  onPressed: _isChecking ? null : _handleCheckUpdate,
                  child: _isChecking
                      ? const SizedBox(
                          width: 14,
                          height: 14,
                          child: CircularProgressIndicator(
                            strokeWidth: 2,
                            valueColor: AlwaysStoppedAnimation<Color>(Colors.white),
                          ),
                        )
                      : const Text('检测新版本', style: TextStyle(fontSize: 12)),
                ),
              ],
            ),
            const SizedBox(height: 12),
            Row(
              children: [
                Expanded(
                  child: Text(
                    '官方仓库：${AppSettings.officialGithubOwner} / ${AppSettings.officialGithubRepo}',
                    style: TextStyle(
                      fontSize: 13,
                      fontWeight: FontWeight.w600,
                      color: isDark ? const Color(0xFFE2E8F0) : const Color(0xFF1E293B),
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 6),
            Wrap(
              spacing: 4,
              children: [
                TextButton.icon(
                  onPressed: () => _showOpenSourceLicenses(context),
                  icon: const Icon(Icons.gavel_outlined, size: 16),
                  label: const Text('开源许可与署名', style: TextStyle(fontSize: 12.5)),
                  style: TextButton.styleFrom(padding: const EdgeInsets.symmetric(horizontal: 6)),
                ),
                TextButton.icon(
                  onPressed: () => showLegalDocument(context, LegalDocument.terms),
                  icon: const Icon(Icons.description_outlined, size: 16),
                  label: const Text('用户协议', style: TextStyle(fontSize: 12.5)),
                  style: TextButton.styleFrom(padding: const EdgeInsets.symmetric(horizontal: 6)),
                ),
                TextButton.icon(
                  onPressed: () => showLegalDocument(context, LegalDocument.privacy),
                  icon: const Icon(Icons.privacy_tip_outlined, size: 16),
                  label: const Text('隐私政策', style: TextStyle(fontSize: 12.5)),
                  style: TextButton.styleFrom(padding: const EdgeInsets.symmetric(horizontal: 6)),
                ),
                TextButton.icon(
                  onPressed: () => showLegalDocument(context, LegalDocument.license),
                  icon: const Icon(Icons.article_outlined, size: 16),
                  label: const Text('许可全文', style: TextStyle(fontSize: 12.5)),
                  style: TextButton.styleFrom(padding: const EdgeInsets.symmetric(horizontal: 6)),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  /// 开源许可与署名页。
  ///
  /// 两件事一起满足：
  /// 1) 展示本项目自己的许可（Apache-2.0：可闭源商用，只需保留版权与许可声明）
  ///    以及免责声明（按现状提供、不担保、自担风险）；
  /// 2) Flutter 的 LicenseRegistry 会把**全部第三方依赖**的许可证自动汇总进来
  ///    （pub 包 / 插件），合规又省事。
  void _showOpenSourceLicenses(BuildContext context) {
    showLicensePage(
      context: context,
      applicationName: 'LxAI',
      applicationVersion: 'v${AppSettings.currentVersion}',
      applicationLegalese: 'Copyright (C) 2026 lx00924-lx\n'
          '本项目以 Apache License 2.0 发布（含中继服务端、Bridge 与 App）：\n'
          'https://github.com/${AppSettings.officialGithubOwner}/${AppSettings.officialGithubRepo}\n'
          '可自由使用、修改、分发（含闭源与商业用途），需保留版权与许可声明；\n'
          '许可不授予任何商标权。\n\n'
          '本软件按“现状”提供，不附带任何明示或默示担保；作者不对使用后果承担赔偿责任。\n'
          '请只对你自己拥有所有权、或已获明确授权的设备使用远程控制能力。\n'
          '完整条款见仓库 TERMS.md（用户协议）与 PRIVACY.md（隐私政策）。\n\n'
          '第三方独立项目，与任何被兼容或被提及的产品、服务提供方无隶属、合作或背书关系；\n'
          '相关名称与标识归其各自权利人所有，仅在说明兼容性时提及。',
    );
  }
}

class _UpdateDownloadDialog extends StatefulWidget {
  final UpdateCheckResult result;
  final File? initialCachedFile;

  const _UpdateDownloadDialog({
    required this.result,
    this.initialCachedFile,
  });

  @override
  State<_UpdateDownloadDialog> createState() => _UpdateDownloadDialogState();
}

class _UpdateDownloadDialogState extends State<_UpdateDownloadDialog> {
  File? _cachedFile;
  bool _isDownloading = false;

  @override
  void initState() {
    super.initState();
    _cachedFile = widget.initialCachedFile;
    _isDownloading = UpdateService.isDownloading &&
        UpdateService.activeDownloadingVersion == widget.result.latestVersion;
  }

  void _triggerInstall() {
    if (_cachedFile != null) {
      UpdateService.installCachedPackage(_cachedFile!.path);
      Navigator.of(context).pop();
      ScaffoldMessenger.of(context)..clearSnackBars()..showSnackBar(
        SnackBar(
          content: Text(Platform.isAndroid ? '正在调起系统安装界面...' : '正在启动安装程序并退出旧版...'),
          backgroundColor: const Color(0xFF10B981),
        ),
      );
    }
  }

  void _startDownload() {
    setState(() {
      _isDownloading = true;
    });

    UpdateService.startInAppDownload(
      result: widget.result,
      onComplete: () async {
        if (!mounted) return;
        final file = await UpdateService.checkCachedPackage(
          widget.result.latestVersion,
          widget.result.matchedAssetFileName,
          widget.result.fileSize,
        );
        setState(() {
          _isDownloading = false;
          _cachedFile = file;
        });
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final res = widget.result;

    return AlertDialog(
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
      title: Row(
        children: [
          Container(
            padding: const EdgeInsets.all(8),
            decoration: BoxDecoration(
              color: const Color(0xFF0284C7).withOpacity(0.15),
              shape: BoxShape.circle,
            ),
            child: const Icon(Icons.system_update_alt, color: Color(0xFF0284C7), size: 24),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  '发现新版本 v${res.latestVersion}',
                  style: const TextStyle(fontSize: 16, fontWeight: FontWeight.bold),
                ),
                Text(
                  '当前版本: v${res.currentVersion}',
                  style: TextStyle(fontSize: 12, color: AppColors.secondary(context)),
                ),
              ],
            ),
          ),
        ],
      ),
      content: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 400, maxHeight: 420),
        child: SingleChildScrollView(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              // 平台与下载就绪标识
              Container(
                width: double.infinity,
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(
                  color: isDark ? const Color(0xFF1E293B) : const Color(0xFFF1F5F9),
                  borderRadius: BorderRadius.circular(10),
                  border: Border.all(
                    color: isDark ? const Color(0xFF334155) : const Color(0xFFE2E8F0),
                  ),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        const Icon(Icons.devices, size: 16, color: Color(0xFF0284C7)),
                        const SizedBox(width: 6),
                        Text(
                          '当前设备: ${res.platformName}',
                          style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 13),
                        ),
                      ],
                    ),
                    if (res.matchedAssetFileName != null) ...[
                      const SizedBox(height: 6),
                      Row(
                        children: [
                          Icon(
                            _cachedFile != null ? Icons.check_circle : Icons.file_download_done,
                            size: 16,
                            color: const Color(0xFF10B981),
                          ),
                          const SizedBox(width: 6),
                          Expanded(
                            child: Text(
                              _cachedFile != null
                                  ? '安装包已在本地就绪 (${res.formattedFileSize})'
                                  : '匹配固件: ${res.matchedAssetFileName} (${res.formattedFileSize})',
                              style: const TextStyle(fontSize: 12, color: Color(0xFF10B981), fontWeight: FontWeight.w500),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                        ],
                      ),
                    ],
                  ],
                ),
              ),

              // 正在下载时展示实时真实进度条
              if (_isDownloading || UpdateService.isDownloading) ...[
                const SizedBox(height: 16),
                Container(
                  padding: const EdgeInsets.all(12),
                  decoration: BoxDecoration(
                    color: const Color(0xFF0284C7).withOpacity(0.08),
                    borderRadius: BorderRadius.circular(10),
                    border: Border.all(color: const Color(0xFF0284C7).withOpacity(0.25)),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          const SizedBox(
                            width: 14,
                            height: 14,
                            child: CircularProgressIndicator(strokeWidth: 2, color: Color(0xFF0284C7)),
                          ),
                          const SizedBox(width: 8),
                          const Text(
                            '正在应用内下载，通知栏同步显示...',
                            style: TextStyle(fontSize: 12, fontWeight: FontWeight.bold, color: Color(0xFF0284C7)),
                          ),
                        ],
                      ),
                      const SizedBox(height: 10),
                      ValueListenableBuilder<double>(
                        valueListenable: UpdateService.downloadProgressNotifier,
                        builder: (context, progress, _) {
                          return ClipRRect(
                            borderRadius: BorderRadius.circular(4),
                            child: LinearProgressIndicator(
                              value: progress > 0 ? progress : null,
                              backgroundColor: Colors.grey.withOpacity(0.2),
                              valueColor: const AlwaysStoppedAnimation<Color>(Color(0xFF0284C7)),
                              minHeight: 8,
                            ),
                          );
                        },
                      ),
                      const SizedBox(height: 8),
                      ValueListenableBuilder<String>(
                        valueListenable: UpdateService.downloadStatusNotifier,
                        builder: (context, status, _) {
                          return Text(
                            status.isNotEmpty ? status : '准备中...',
                            style: TextStyle(fontSize: 11, color: AppColors.secondary(context)),
                          );
                        },
                      ),
                    ],
                  ),
                ),
              ],

              const SizedBox(height: 12),
              const Text('更新日志：', style: TextStyle(fontWeight: FontWeight.bold, fontSize: 13)),
              const SizedBox(height: 6),
              Container(
                width: double.infinity,
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(
                  color: isDark ? const Color(0xFF0F172A) : const Color(0xFFF8FAFC),
                  borderRadius: BorderRadius.circular(8),
                  border: Border.all(
                    color: isDark ? const Color(0xFF1E293B) : const Color(0xFFE2E8F0),
                  ),
                ),
                child: SelectableText(
                  res.releaseNotes,
                  style: TextStyle(
                    fontSize: 12,
                    height: 1.4,
                    color: isDark ? const Color(0xFFCBD5E1) : const Color(0xFF475569),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: Text(_isDownloading ? '后台下载' : '稍后再说'),
        ),
        if (_cachedFile != null) ...[
          ElevatedButton.icon(
            icon: const Icon(Icons.install_mobile, size: 16),
            label: const Text('立即安装'),
            style: ElevatedButton.styleFrom(
              backgroundColor: const Color(0xFF10B981),
              foregroundColor: Colors.white,
              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
            ),
            onPressed: _triggerInstall,
          ),
        ] else if (_isDownloading) ...[
          ElevatedButton.icon(
            icon: const Icon(Icons.close, size: 16),
            label: const Text('取消下载'),
            style: ElevatedButton.styleFrom(
              backgroundColor: Colors.redAccent,
              foregroundColor: Colors.white,
              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
            ),
            onPressed: () {
              UpdateService.cancelDownload();
              setState(() => _isDownloading = false);
            },
          ),
        ] else ...[
          ElevatedButton.icon(
            icon: const Icon(Icons.download, size: 16),
            label: const Text('立即下载更新'),
            style: ElevatedButton.styleFrom(
              backgroundColor: const Color(0xFF0284C7),
              foregroundColor: Colors.white,
              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
            ),
            onPressed: () {
              if (res.matchedAssetFileName != null && res.downloadUrl != null) {
                _startDownload();
              } else {
                UrlLauncherHelper.openUrl(res.downloadUrl ?? res.releaseUrl);
                Navigator.of(context).pop();
              }
            },
          ),
        ],
      ],
    );
  }
}

/// 「开机自动启动」卡片（仅 Windows）。
///
/// 从 `harness_settings_screen.dart` 挪过来的：它管的是"开机会不会自动把 App 拉起来"，
/// 属于**这台机器**的系统行为，跟"桥接怎么连"没有关系。放在「本地 Agent 设置」里，
/// 用户根本想不到去那儿找它。
///
/// ⚠️ 真相只有一个：注册表 `HKCU\...\Run` 里那一项在不在（见 `StartupHelper`）。
/// 所以这里**不做乐观更新就完事** —— 写完必须回读注册表校准，被安全软件拦下时
/// 界面不能骗用户说"已开启"。
class _LaunchAtStartupCard extends StatefulWidget {
  const _LaunchAtStartupCard();

  @override
  State<_LaunchAtStartupCard> createState() => _LaunchAtStartupCardState();
}

class _LaunchAtStartupCardState extends State<_LaunchAtStartupCard> {
  bool _enabled = false;
  bool _loaded = false;
  String _command = '';

  @override
  void initState() {
    super.initState();
    _refresh();
  }

  Future<void> _refresh() async {
    final on = await StartupHelper.isEnabled();
    final cmd = on ? await StartupHelper.currentCommand() : '';
    if (!mounted) return;
    setState(() {
      _enabled = on;
      _command = cmd;
      _loaded = true;
    });
  }

  @override
  Widget build(BuildContext context) {
    return Card(
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
      child: SwitchListTile(
        secondary: Icon(
          _enabled ? Icons.power_settings_new : Icons.power_off_outlined,
          color: const Color(0xFF0284C7),
        ),
        title: const Text('开机自动启动'),
        subtitle: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              !_loaded
                  ? '正在读取注册表…'
                  : (_enabled
                      ? '已开启：登录 Windows 后自动启动 LxAI'
                      : '已关闭：需要手动打开 LxAI'),
              style: const TextStyle(fontSize: 12),
            ),
            // 指向哪个 exe —— 覆盖安装换过目录、或者绿色版挪过位置时，
            // 这一行能立刻看出自启项是不是还指着老地方。
            if (_loaded && _enabled && _command.isNotEmpty)
              Padding(
                padding: const EdgeInsets.only(top: 2),
                child: Text(
                  _command,
                  style: TextStyle(fontSize: 10.5, color: AppColors.faint(context)),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
          ],
        ),
        value: _enabled,
        onChanged: (val) async {
          // 先乐观更新让开关跟手，写完再回读校准
          setState(() => _enabled = val);
          await StartupHelper.setEnabled(val);
          final actual = await StartupHelper.isEnabled();
          final cmd = actual ? await StartupHelper.currentCommand() : '';
          if (!mounted) return;
          setState(() {
            _enabled = actual;
            _command = cmd;
            _loaded = true;
          });
          if (!context.mounted) return;
          ScaffoldMessenger.of(context)..clearSnackBars()..showSnackBar(
            SnackBar(
              content: Text(
                actual == val
                    ? (val ? '已开启开机自动启动' : '已关闭开机自动启动')
                    : '设置没生效（可能被安全软件拦截），当前状态：${actual ? "已开启" : "已关闭"}',
              ),
              duration: const Duration(seconds: 2),
            ),
          );
        },
      ),
    );
  }
}
