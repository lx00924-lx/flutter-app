import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart';
import 'package:hive/hive.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:uuid/uuid.dart';

import '../models/music_playlist.dart';
import '../models/music_track.dart';
import 'artwork_reader.dart';

/// 曲库：管理曲目清单与文件选择，**不参与播放**。
///
/// 用户 2026-11-29 定的口径是「一个曲库、多个来源」，所以这里同时保存两类：
/// - **本地文件**：只记路径，不复制音频（避免悄悄占一份大空间）；
/// - **服务器曲目**：只记元数据 + 票据，音频按需流式播放并缓存（见
///   [MusicCacheService]）。
///
/// 两类的本地键不同（`tracks` / `serverTracks`），这样清空服务器缓存、
/// 重新拉列表时不会动到本地文件那部分。
class MusicLibraryService {
  MusicLibraryService._();

  static final MusicLibraryService instance = MusicLibraryService._();
  static const _boxName = 'music_library_box';
  static const _tracksKey = 'tracks';
  static const _serverTracksKey = 'serverTracks';
  static const _audioExtensions = <String>{
    'mp3',
    'm4a',
    'aac',
    'wav',
    'flac',
    'ogg',
    'opus',
  };

  Box? get _box => Hive.isBoxOpen(_boxName) ? Hive.box(_boxName) : null;

  /// 当前账号（2026-12-07 账号隔离）。云端曲目 / 歌单 / dirty 按它分键，
  /// 本地文件 `tracks` 是设备级的，不分。
  String _account = '';
  String _k(String base) => '$base@$_account';
  static const _legacyMigratedKey = 'legacyAccountMigrated';

  /// 切账号。旧的无后缀数据只迁给第一个登录的账号一次；dirty 不迁 ——
  /// 否则上一个账号没推完的歌单会被推进新账号的云端。
  Future<void> setAccount(String userId) async {
    await init();
    _account = userId.trim();
    final box = _box;
    if (box == null || _account.isEmpty) return;
    if (box.get(_legacyMigratedKey) == true) return;
    for (final base in [_serverTracksKey, _playlistsKey]) {
      final old = box.get(base);
      if (old != null && box.get(_k(base)) == null) {
        await box.put(_k(base), old);
      }
      await box.delete(base);
    }
    await box.delete(_playlistDirtyKey);
    await box.put(_legacyMigratedKey, true);
  }

  Future<void> init() async {
    if (!Hive.isBoxOpen(_boxName)) {
      await Hive.openBox(_boxName);
    }
  }

  /// 本地文件曲目。
  List<MusicTrack> loadLocalTracks() {
    final value = _box?.get(_tracksKey);
    if (value is! List) return [];
    return value
        .whereType<Map>()
        .map(MusicTrack.fromMap)
        .where((track) => track.path.trim().isNotEmpty)
        .toList();
  }

  /// 服务器曲目（上一次拉到的列表）。
  ///
  /// 为什么缓存这一份：离线时要能看见曲库、要能播已缓存的那些歌。
  /// 票据会过期，播放前由 provider 负责刷新（[MusicTrack.ticketUsable]）。
  List<MusicTrack> loadServerTracks() {
    final value = _box?.get(_k(_serverTracksKey));
    if (value is! List) return [];
    return value
        .whereType<Map>()
        .map(MusicTrack.fromMap)
        .where((track) => track.serverId.isNotEmpty)
        .toList();
  }

  /// 一个曲库：本地在前（不依赖网络），服务器在后。
  List<MusicTrack> loadTracks() => [...loadLocalTracks(), ...loadServerTracks()];

  Future<void> saveLocalTracks(List<MusicTrack> tracks) async {
    await init();
    await _box?.put(
      _tracksKey,
      tracks.map((track) => track.toMap()).toList(),
    );
  }

  Future<void> saveServerTracks(List<MusicTrack> tracks) async {
    await init();
    await _box?.put(
      _k(_serverTracksKey),
      tracks.map((track) => track.toMap()).toList(),
    );
  }

  // ------------------------------------------------------ 本地曲目的歌词路径
  //
  // 「选择本地歌词文件」选完要记住：本地曲目 id → lrc 绝对路径。
  // **设备级**（不带 @账号 后缀）：本地曲目本身就是设备级的 `tracks`，
  // 路径只在这台机器上有意义，跟着账号走反而会指向不存在的文件。
  static const _lyricPathsKey = 'localLyricPaths';

  String? lyricPathFor(String trackId) {
    final m = _box?.get(_lyricPathsKey);
    if (m is! Map) return null;
    final v = m[trackId];
    return v is String && v.isNotEmpty ? v : null;
  }

  /// 2026-12-19：把整张「本地曲目 → 手动选过的歌词路径」镜像给原生。
  /// 原生没有 Hive，但强停后下一首如果是本地歌，需要这张表找用户选过的 `.lrc`。
  Map<String, String> lyricPathsSnapshot() {
    final m = _box?.get(_lyricPathsKey);
    if (m is! Map) return const <String, String>{};
    final out = <String, String>{};
    m.forEach((k, v) {
      if (v is String && v.isNotEmpty) out[k.toString()] = v;
    });
    return out;
  }

  Future<void> setLyricPath(String trackId, String path) async {
    await init();
    final raw = _box?.get(_lyricPathsKey);
    final m = raw is Map ? Map<String, dynamic>.from(raw) : <String, dynamic>{};
    m[trackId] = path;
    await _box?.put(_lyricPathsKey, m);
  }

  /// 文件已被删 / 找不到时清掉映射，下次不再白查。
  Future<void> removeLyricPath(String trackId) async {
    await init();
    final raw = _box?.get(_lyricPathsKey);
    if (raw is! Map || !raw.containsKey(trackId)) return;
    final m = Map<String, dynamic>.from(raw)..remove(trackId);
    await _box?.put(_lyricPathsKey, m);
  }

  // ---------------------------------------------------------------- 内容哈希
  //
  // 本地曲目要跨端认同一首歌，只能靠内容哈希（路径和 uuid 都是每端自己的）。
  // **只在第一次把某首歌加进歌单/红心时算**，不在导入时批量算 ——
  // 曲库几千首、一首 100MB 的 FLAC，全量算一遍要十几分钟，而绝大多数歌
  // 一辈子都不会进歌单。

  /// 算一个本地文件的 sha256（流式读，不把整个文件读进内存）。
  Future<String> fileSha256(String path) async {
    final digest = await sha256.bind(File(path).openRead()).first;
    return digest.toString();
  }

  /// 把算好的哈希写回本地曲库（下次不用再算）。
  ///
  /// 返回更新后的本地曲目列表；找不到这条就原样返回。
  Future<List<MusicTrack>> setLocalSha256(String trackId, String hash) async {
    final tracks = loadLocalTracks();
    final idx = tracks.indexWhere((t) => t.id == trackId);
    if (idx < 0) return tracks;
    tracks[idx] = tracks[idx].copyWith(sha256: hash);
    await saveLocalTracks(tracks);
    return tracks;
  }

  // ------------------------------------------------------------------ 歌单
  //
  // 用户 2026-12-01：「歌单可以选择云端或者本地歌曲到歌单…歌单封面名称可以自定义」。
  //
  // 存在同一个 box 的另一个 key 里（不新建 box）：
  // 歌单和曲库的生命周期一样长（一起清、一起备份），分开放反而容易不同步。

  static const _playlistsKey = 'playlists';

  /// 读全部歌单（按创建时间倒序 —— 新建的排最前，和网易云一致）。
  List<MusicPlaylist> loadPlaylists() {
    final value = _box?.get(_k(_playlistsKey));
    if (value is! List) return [];
    final out = <MusicPlaylist>[];
    for (final item in value) {
      if (item is Map) {
        final p = MusicPlaylist.fromMap(item);
        if (p != null) out.add(p);
      }
    }
    out.sort((a, b) => b.createdAt.compareTo(a.createdAt));
    return out;
  }

  Future<void> savePlaylists(List<MusicPlaylist> playlists) async {
    await init();
    await _box?.put(
      _k(_playlistsKey),
      playlists.map((p) => p.toMap()).toList(),
    );
  }

  static const _playlistDirtyKey = 'playlistDirty';

  /// 本地歌单有没有还没推上云的改动。
  ///
  /// 必须**落盘**：只在内存里的话，App 被杀掉再开，启动时会以为本地是干净的、
  /// 直接拿云端旧数据把刚改的歌单盖掉。
  bool get playlistDirty => (_box?.get(_k(_playlistDirtyKey)) as bool?) ?? false;

  Future<void> setPlaylistDirty(bool dirty) async {
    await init();
    await _box?.put(_k(_playlistDirtyKey), dirty);
  }

  // ------------------------------------------------------ 用户添加过的文件夹
  //
  // 给「本地已有」索引（LocalTrackIndexService）当扫描根用：只扫用户明确加过的
  // 目录 + 下载目录，不去猜整机。
  //
  // ⚠️ **设备级，不带账号后缀**（2026-12-13 修）。原先照云端曲目写成 `_k()`，
  // 但本地曲目本身就是设备级（`loadLocalTracks()` 读的是无后缀的 `_tracksKey`）——
  // 两年不同口径的后果是：切到另一个账号后 `loadFolders()` 变空、扫描根只剩下载目录，
  // 「已识别」归零，明明在的设备上那些歌一个也认不出来。本地文件属于这台机器，
  // 不属于哪个账号，跟缓存目录同一个道理。

  static const _foldersKey = 'folders';

  /// 默认文件夹（手机 Music + Music/lx、电脑系统音乐下 LxAI）只在首次升级/安装时
  /// 自动导入一次；之后用户手动删歌不会被每次启动重新塞回来。
  /// 设备级（和 `folders` / `tracks` 一样，不带账号后缀）。
  static const _defaultFoldersSeededKey = 'defaultFoldersSeeded_v1';

  bool get defaultFoldersSeeded => _box?.get(_defaultFoldersSeededKey) == true;

  Future<void> markDefaultFoldersSeeded() async {
    await init();
    await _box?.put(_defaultFoldersSeededKey, true);
  }

  List<String> loadFolders() {
    final value = _box?.get(_foldersKey);
    if (value is! List) return [];
    return value
        .map((e) => e.toString())
        .where((s) => s.trim().isNotEmpty)
        .toList();
  }

  /// 去重后落盘（按 [_normalize] 比较，`D:\歌` 与 `d:/歌` 算同一个）。
  Future<void> saveFolders(List<String> folders) async {
    await init();
    final seen = <String>{};
    final out = <String>[];
    for (final f in folders) {
      final t = f.trim();
      if (t.isEmpty) continue;
      if (seen.add(_normalize(t))) out.add(t);
    }
    await _box?.put(_foldersKey, out);
  }

  Future<void> addFolder(String path) => saveFolders([...loadFolders(), path]);

  /// ⚠️ **只从文件夹列表里移除这一项**：不删任何曲目、不删磁盘上任何文件。
  /// 已经导入曲库的歌照样在；影响的只是下次重建「本地已有」索引时不再扫这个目录。
  Future<void> removeFolder(String path) async {
    final n = _normalize(path.trim());
    await saveFolders(
        loadFolders().where((f) => _normalize(f) != n).toList());
  }

  /// 最近一次 [pickAudioFolder] 选中的目录（取消 / 没权限为 null）。
  /// provider 拿它记进文件夹列表 —— pickAudioFolder 的返回值是曲目，带不出目录。
  String? lastPickedFolder;

  Future<List<MusicTrack>> pickAudioFiles() async {
    // FilePicker 返回前后都可能触发异步回调；先确保 Hive 已打开，
    // 否则首次从聊天页导入时 loadTracks() 会读到空库。
    await init();
    final granted = await ensureAudioPermission();
    if (!granted) return const [];
    final result = await FilePicker.platform.pickFiles(
      type: FileType.custom,
      allowedExtensions: _audioExtensions.toList(),
      allowMultiple: true,
      withData: false,
    );
    if (result == null) return [];

    final existing = loadLocalTracks();
    final knownPaths = existing.map((track) => _normalize(track.path)).toSet();
    final added = <MusicTrack>[];
    for (final file in result.files) {
      final path = file.path?.trim() ?? '';
      if (path.isEmpty || !File(path).existsSync()) continue;
      if (!knownPaths.add(_normalize(path))) continue;
      final title = _titleFromPath(path);
      added.add(MusicTrack(
        id: const Uuid().v4(),
        path: path,
        title: title,
        artist: ArtworkReader.instance.readArtist(path),
        addedAt: DateTime.now(),
      ));
    }
    if (added.isNotEmpty) {
      await saveLocalTracks([...existing, ...added]);
    }
    return added;
  }

  /// 选一个**文件夹**，把它（含子目录）里所有音频一次性加进曲库。
  ///
  /// 用户 2026-11-30 报「选择本地歌曲有问题，lg 是展示文件夹」，所以除了
  /// 逐首挑（[pickAudioFiles]），还得能整目录导入 —— 他的歌是按专辑/歌手
  /// 分文件夹放的，一首首点几百次不现实。
  ///
  /// 返回**新增的**那些（已存在同路径的会跳过，不会重复入库）。
  Future<List<MusicTrack>> pickAudioFolder() async {
    // 先清掉：否则这次取消了，provider 会读到上一次的目录再记一遍。
    lastPickedFolder = null;
    await init();
    final granted = await ensureAudioPermission();
    if (!granted) return const [];
    // `getDirectoryPath` 而不是 `pickFiles(type: directory)`：后者在
    // file_picker 里只有在 `FileType.directory` 且非多选时才给路径，
    // 且部分平台会返回 null。`getDirectoryPath` 语义更直接。
    final dir = await FilePicker.platform.getDirectoryPath();
    if (dir == null || dir.trim().isEmpty) return [];
    lastPickedFolder = dir;
    return importFolder(dir);
  }

  /// 最近一次权限申请的结果，供 UI 区分「用户拒绝」和「没有文件」。
  ///
  /// `null` = 还没申请过；`true` = 已授予；`false` = 被拒绝（或永久拒绝）。
  bool? lastPermissionDenied;

  /// 确保拿到了读音频所需的运行时权限。
  ///
  /// ## 为什么必须有这一步（2026-12-01 查出的真根因）
  ///
  /// `AndroidManifest.xml` 里**一直**声明着 `READ_MEDIA_AUDIO` /
  /// `READ_EXTERNAL_STORAGE`，但代码里**从来没有申请过** —— 声明 ≠ 授予。
  /// `permission_handler` 这个依赖用户 2026-11-29 就批准了，却一直没加进
  /// `pubspec.yaml`，所以也没有任何申请入口。
  ///
  /// 后果很具体（Android 13+ / targetSdk 36）：
  /// - 「选文件夹」`getDirectoryPath` 返回的是真实路径（如
  ///   `/storage/emulated/0/Music`），没有权限时 `Directory.existsSync()`
  ///   **返回 false** → [importFolder] 第 146 行 `if (!root.existsSync()) return [];`
  ///   → 静默返回空 → 用户看到「选了文件夹但没反应」。
  /// - 「逐首挑」走 SAF 理论上能拿到可读的缓存副本，但某些来源
  ///   （云盘 / 部分文件管理器）同样读不到，被 `existsSync()` 静默跳过。
  ///
  /// 这正是他 2026-11-30 报的第 6 条「**选择本地歌曲有问题**」。
  ///
  /// ## 返回 false 时**必须让 UI 说出来**
  ///
  /// 静默返回 `[]` 会让问题看起来像"没有文件"，而真因是"没权限" ——
  /// 这正是本项目一直在防的那类静默失败。
  Future<bool> ensureAudioPermission() async {
    if (kIsWeb) return true;
    // 桌面端读本地文件不需要这套 Android 权限。
    if (!Platform.isAndroid) return true;

    // ## ⚠️ 两个权限要**各自独立**地试，不能串在一个 try 里
    //
    // `READ_MEDIA_AUDIO`（`Permission.audio`）是 **Android 13 / SDK 33** 才引入的。
    // 用户的 V60 是 **Android 12 / SDK 31**，那里这个权限**根本不存在**。
    //
    // 2026-12-01 查了 `permission_handler_android-12.1.0` 的源码，把行为钉死了
    // （别再靠猜）：
    //
    // - `PermissionUtils.java:346-351`：`PERMISSION_GROUP_AUDIO` 只在
    //   `SDK_INT >= TIRAMISU` 时才把 `READ_MEDIA_AUDIO` 加进 permissionNames；
    //   **Android 12 上加进去的是空列表**。
    // - `PermissionManager.java:368-387`：names 为空时直接
    //   `requestResults.put(permission, PERMISSION_STATUS_DENIED)` 再 `continue`
    //   —— **不弹窗、不抛异常，静默返回 denied**。
    //
    // 所以准确的说法是：`Permission.audio.request()` 在 Android 12 上
    // **静默失败**（不是抛异常）。
    //
    // 但**结论不变**：第一版写成一个 try 包住两步，而 `_tryPermission` 里的
    // catch 会把"抛异常"变成 `return false`；更糟的是即使不抛，audio 返回
    // denied 后如果逻辑写成"失败就 return"，`Permission.storage` 一样轮不到执行。
    // 所以必须**各自独立**地试，两个都跑完才算失败。
    final audioResult = await _tryPermission(() => Permission.audio);
    if (audioResult) {
      lastPermissionDenied = false;
      return true;
    }

    final storageResult = await _tryPermission(() => Permission.storage);
    if (storageResult) {
      lastPermissionDenied = false;
      return true;
    }

    lastPermissionDenied = true;
    debugPrint('[MusicLibrary] 读音频权限未获得（audio / storage 都不行）');
    return false;
  }

  /// 试一个权限：先看状态，没授予就申请。**抛异常一律当"不授予"**，不外抛。
  ///
  /// 抽出来是为了让两个权限互不影响 —— 见 [ensureAudioPermission] 里那段注释，
  /// 串在一个 try 里会让第一个的异常吞掉第二个的机会。
  Future<bool> _tryPermission(Permission Function() which) async {
    try {
      final perm = which();
      final status = await perm.status;
      if (status.isGranted) return true;
      // 永久拒绝时 request 不会再弹窗（Android 行为），直接返回当前状态。
      if (status.isPermanentlyDenied) {
        debugPrint('[MusicLibrary] $perm 已被永久拒绝，需要去系统设置里手动开');
        return false;
      }
      final after = await perm.request();
      return after.isGranted;
    } catch (e) {
      // 单测 / 桌面端会 MissingPluginException；Android 12 上请求
      // READ_MEDIA_AUDIO 也可能抛。都当"这个权限拿不到"，继续试下一个。
      debugPrint('[MusicLibrary] 申请权限 ${which()} 失败: $e');
      return false;
    }
  }

  /// 递归扫描 [dirPath] 下的音频并入库。**供 [pickAudioFolder] 与测试调用。**
  ///
  /// 扫盘策略（都是为了不把 App 卡住）：
  /// - 深度上限 [_maxScanDepth]，防止误选根目录时把整机扫一遍；
  /// - 单次**新增**上限 [_maxScanFiles]（去重之后计数），几百首以外的不再收
  ///   （用户真要更多可以分次导）；
  /// - 遍历工作量硬上限 [_maxVisitedFiles]，防止一个几万文件的目录把界面卡住。
  /// - 遇到无权限/坏链接的目录直接跳过，不中断整次导入。
  Future<List<MusicTrack>> importFolder(String dirPath) async {
    await init();
    final root = Directory(dirPath);
    if (!root.existsSync()) return [];

    final existing = loadLocalTracks();
    final knownPaths = existing.map((t) => _normalize(t.path)).toSet();
    final added = <MusicTrack>[];
    // 两个计数分开：`visited` 是遍历过的工作量（防止选到根目录把整机扫一遍），
    // `added.length` 才是「这次收了几首」。以前只有一个 `scanned`，且在去重
    // 之前就自增 —— 文件夹里已有 2000 首时，新歌永远轮不到（被旧文件先把名额吃满）。
    var visited = 0;

    Future<void> walk(Directory dir, int depth) async {
      if (depth > _maxScanDepth || visited >= _maxVisitedFiles) return;
      List<FileSystemEntity> entries;
      try {
        entries = dir.listSync(followLinks: false);
      } catch (_) {
        return; // 没权限的目录跳过，不影响其它
      }
      for (final e in entries) {
        if (visited >= _maxVisitedFiles || added.length >= _maxScanFiles) return;
        if (e is Directory) {
          // 跳过 Android 上那些明显的系统噪音目录
          final name = e.path.split(Platform.pathSeparator).last;
          if (name.startsWith('.')) continue;
          await walk(e, depth + 1);
          continue;
        }
        if (e is! File) continue;
        final ext = e.path.split('.').last.toLowerCase();
        if (!_audioExtensions.contains(ext)) continue;
        visited++;
        final path = e.path;
        // 先去重再计数：已知文件不占「新增名额」。
        if (!knownPaths.add(_normalize(path))) continue;
        added.add(MusicTrack(
          id: const Uuid().v4(),
          path: path,
          title: _titleFromPath(path),
          artist: ArtworkReader.instance.readArtist(path),
          addedAt: DateTime.now(),
        ));
      }
    }

    await walk(root, 0);
    if (added.isNotEmpty) {
      await saveLocalTracks([...existing, ...added]);
    }
    return added;
  }

  /// 递归深度上限。3 层足够覆盖「根 / 歌手 / 专辑 / 碟」这种结构。
  static const int _maxScanDepth = 3;

  /// 单次导入**新增**的曲目上限（去重之后计数，不是「扫到第几个文件」）。
  static const int _maxScanFiles = 2000;

  /// 遍历工作量硬上限：防止误选根目录时把整机扫一遍、界面卡死。
  static const int _maxVisitedFiles = 20000;

  /// 老曲库补歌手：给 `artist` 为空的本地歌补读一次标签。有改动才落盘。
  /// 返回补上的条数。读不到的保持空串，由显示层显示「未知歌手」。
  Future<int> backfillMissingArtists() async {
    await init();
    final tracks = loadLocalTracks();
    var changed = 0;
    final updated = <MusicTrack>[];
    for (final t in tracks) {
      if (t.artist.isEmpty && t.path.isNotEmpty) {
        final a = ArtworkReader.instance.readArtist(t.path);
        if (a.isNotEmpty) {
          updated.add(t.copyWith(artist: a));
          changed++;
          continue;
        }
      }
      updated.add(t);
    }
    if (changed > 0) await saveLocalTracks(updated);
    return changed;
  }

  /// 从曲库里删掉一条（只动清单，不动服务器、也不动磁盘）。
  Future<void> removeTrack(MusicTrack track) async {
    if (track.isServer) {
      await removeServerTrack(track);
    } else {
      await removeLocalTrack(track);
    }
  }

  /// 从本地列表里删掉一条（不动磁盘上的音频文件 —— 那是用户的文件）。
  Future<void> removeLocalTrack(MusicTrack track) async {
    final tracks = loadLocalTracks()..removeWhere((item) => item.id == track.id);
    await saveLocalTracks(tracks);
  }

  /// 从服务器列表里删掉一条（服务端那边由调用方先发 DELETE）。
  Future<void> removeServerTrack(MusicTrack track) async {
    // 空 serverId 必须挡住：`removeWhere(item.serverId == '')` 会把
    // **所有** serverId 为空的条目一次删光 —— 点一次「移除」清空整个服务器曲库。
    // 读的时候 `loadServerTracks` 已经过滤了空 id，写这边以前没对齐。
    if (track.serverId.isEmpty) {
      debugPrint('[Music] removeServerTrack 收到空 serverId，已忽略');
      return;
    }
    final tracks = loadServerTracks()
      ..removeWhere((item) => item.serverId == track.serverId);
    await saveServerTracks(tracks);
  }

  /// 清掉路径已经失效的本地文件。
  Future<void> clearMissingFiles() async {
    final tracks = loadLocalTracks().where((track) => track.exists).toList();
    await saveLocalTracks(tracks);
  }

  String _normalize(String path) => path.replaceAll('\\', '/').toLowerCase();

  String _titleFromPath(String path) {
    final name = path.replaceAll('\\', '/').split('/').last;
    final dot = name.lastIndexOf('.');
    final title = dot > 0 ? name.substring(0, dot) : name;
    return title.trim().isEmpty ? '未命名歌曲' : title.trim();
  }
}
