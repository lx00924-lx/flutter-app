// 云曲库的「真下载」：直接 HTTP 拉取到目标目录，带进度、断点续传、暂停/继续。
//
// ## 为什么要有这个文件（2026-12-13）
// 在这之前，「下载」其实是**拷缓存**：靠 `just_audio` 的 `LockCachingAudioSource`
// 边播边在后台缓存，播过一遍才允许把缓存文件拷到音乐目录。三个后果：
//   ① 没有进度（那段后台下载没有任何回调可挂）；
//   ② 断了只能从头（缓存层没有 Range 续传）；
//   ③ 必须先播一遍才能下（未缓存的歌「下载」菜单是灰的）。
// 所以这里另起一条**与播放/缓存完全解耦**的下载通道，用 `dio` + HTTP Range 自己做。
//
// ## 与服务端的分工（契约，别改）
// `GET /api/music/stream/:id?t=<ticket>`（server.ts）：
//   · `Accept-Ranges: bytes`、`ETag: "<id>-<total>"`；
//   · Range 命中 → 206 + `Content-Range: bytes <start>-<end>/<total>`；
//   · Range 非法 → 416 + `Content-Range: bytes */<total>`；
//   · 票据是 HMAC、**TTL 6 小时**、userId 从票据里解出，过期 → 401/403。
// 刷新票据的唯一途径是重新拉 `GET /api/music/list`（拿到新的 `streamUrl`），
// 所以这里**不接受**自己去拼 URL：URL 与刷票回调都由调用方注入。
//
// ## 与 MusicCacheService 的关系
// **互不依赖**。缓存是「播过的歌留一份，按 LRU 淘汰、受上限约束」；
// 下载是「用户明确要的歌，永久留在下载目录，不受缓存上限约束」。
// 唯一的相关点是下载完成后可以顺手清掉同曲的缓存副本省空间 —— 但那属于调用方的
// 决策，本文件不管，也不应该管（缓存行为本身这次一行没动）。

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';

import '../models/music_track.dart';
import '../utils/http_client_helper.dart';

/// 单首下载的状态机。只有 [queued] → [downloading] → （done / failed / paused）
/// 这几种走法，没有别的非法态。
enum DownloadState { queued, downloading, paused, done, failed }

/// 下载任务的**不可变**快照。UI 拿到的永远是快照，不持有可变对象 ——
/// 否则一个 `received++` 就能在没有 `notifyListeners` 的情况下悄悄改掉界面数据。
@immutable
class DownloadTask {
  const DownloadTask({
    required this.serverId,
    required this.title,
    required this.state,
    this.received = 0,
    this.total = 0,
    this.error,
    this.attempt = 0,
  });

  final String serverId;
  final String title;
  final DownloadState state;

  /// 已落盘字节数。
  final int received;

  /// 总字节数。**0 = 还不知道**（服务端没给 Content-Length、ETag 也解析不出）。
  final int total;

  /// 失败原因（只有 [DownloadState.failed] 时有值）。要写到人话级别：
  /// 「存储空间不足（需要 120 MB，可用 30 MB）」比「写入失败」有用得多。
  final String? error;

  /// 第几次重试（0 = 没重试过）。
  final int attempt;

  /// 进度 0..1。总长未知时返回 0 —— **不要**编一个假的百分比。
  double get progress => total > 0 ? (received / total).clamp(0.0, 1.0) : 0.0;

  bool get isActive =>
      state == DownloadState.downloading || state == DownloadState.queued;

  DownloadTask copyWith({
    DownloadState? state,
    int? received,
    int? total,
    String? error,
    bool clearError = false,
    int? attempt,
  }) {
    return DownloadTask(
      serverId: serverId,
      title: title,
      state: state ?? this.state,
      received: received ?? this.received,
      total: total ?? this.total,
      error: clearError ? null : (error ?? this.error),
      attempt: attempt ?? this.attempt,
    );
  }
}

/// 一次下载的落盘上下文（重试/续传时要复用，不能每次重新算文件名）。
class _Job {
  _Job({
    required this.track,
    required this.url,
    required this.targetDir,
  });

  MusicTrack track;
  String url;
  final String targetDir;
  String? destPath;
}

/// `scanExistingDirs` 扫到的一份 `.part.json` 候选。
///
/// 同一首可能在多个目录各有一份残片（升级前在旧默认目录、升级后又在当前目录
/// 下过一次）：保留进度最大的那份交给任务列表，别的残片不在这里删。
class _ScannedPartial {
  const _ScannedPartial({
    required this.id,
    required this.targetDir,
    required this.destPath,
    required this.title,
    required this.received,
    required this.total,
  });

  final String id;
  final String targetDir;
  final String destPath;
  final String title;
  final int received;
  final int total;
}

/// 云曲目下载服务。
///
/// 用法（调用方要做的事见文件末尾注释）：`MusicDownloadService.instance`，
/// 先 `enqueue(...)`，之后靠 [ChangeNotifier] 监听 [tasks] 刷 UI。
class MusicDownloadService extends ChangeNotifier {
  MusicDownloadService._();

  static final MusicDownloadService instance = MusicDownloadService._();

  /// 并发上限。**不要调高**：手机上行下行都不是独占的，同时开三路以上只会
  /// 让每一路都变慢，进度条全成龟速，用户观感更差（2026-12-13 所有者定 3）。
  static const int maxConcurrent = 3;

  /// 重试的退避间隔（秒）。5xx / 断网 / 超时走这个。
  static const List<int> _backoffSeconds = [2, 4, 8, 16, 32];

  /// 通知节流：要么过了这么久，要么进度跨了 1%，才 notify 一次。
  /// 200MB 的歌按块回调可能有上千次，每次都 notify 会把 UI 拖死。
  static const Duration _notifyInterval = Duration(milliseconds: 400);

  final Dio _dio = Dio();

  final Map<String, DownloadTask> _tasks = <String, DownloadTask>{};
  final Map<String, _Job> _jobs = <String, _Job>{};
  final List<String> _queue = <String>[];
  final Map<String, CancelToken> _running = <String, CancelToken>{};
  final Map<String, bool> _pauseRequested = <String, bool>{};

  DateTime _lastNotify = DateTime.fromMillisecondsSinceEpoch(0);
  bool _disposed = false;
  bool _dioConfigured = false;

  /// 票据刷新回调：拿到新 URL 返回它，拿不到返回 null。
  ///
  /// 为什么用回调而不是让本服务去调 `/api/music/list`：`MusicApiService` 的
  /// `_base` 与 `_opts`（含 `x-device-type` 等头）都是私有的，本文件去拼请求
  /// 一定会拼错；而**由调用方注入**就没有这个问题，也方便测试。
  Future<String?> Function(String serverId)? onRefreshTicket;

  // ------------------------------------------------------------------ 对外查询

  List<DownloadTask> get tasks => List<DownloadTask>.unmodifiable(_tasks.values);

  DownloadTask? taskOf(String serverId) => _tasks[serverId];

  /// 已完成的下载任务，文件是否还在磁盘上（2026-12-27）。
  ///
  /// `done` 只是本次会话内存里的任务状态：用户之后在文件管理器里删了歌，
  /// 任务还是 done。调用方（「已下载」标签 / 下载去重）拿它再确认一次，
  /// 不能拿一个已经不存在的文件继续报「本地已有」。
  bool doneFileExists(String serverId) {
    final p = _jobs[serverId]?.destPath;
    return p != null && File(p).existsSync();
  }

  int get activeCount =>
      _tasks.values.where((t) => t.state == DownloadState.downloading).length;

  // ------------------------------------------------------------------ 入队

  /// 把一首歌排进下载队列。
  ///
  /// [url] 必须是**带票据的完整 URL**（调用方用 `MusicApiService.absoluteStreamUrl`
  /// 拼）。[targetDir] 由调用方决定 —— 平台差异（Android 系统音乐目录 / Windows
  /// 安装目录）和用户自定义路径都在外面，本服务不猜。
  /// 返回本次是否真正入队；重复活动任务、已完成任务不会重复计数。
  Future<bool> enqueue({
    required MusicTrack track,
    required String url,
    required String targetDir,
    bool notify = true,
  }) async {
    final id = track.serverId.isNotEmpty ? track.serverId : track.id;

    // 2026-12-15：入队开头先清掉「上次请求过暂停」的标记。
    // 不清的话它会被**新一路**的 catch 读到（_runOne 里 `_pauseRequested.remove(id)`）：
    // 暂停 → 继续 → 新一路自己失败（断网 / 写盘满），界面上却报「已暂停」，
    // 真实原因被吞掉（#92 的第二个坑）。
    final pausedBefore = _pauseRequested.remove(id) == true;

    // 已经在跑或排队了：不重复入队（连点两下不该开两路）。
    final existing = _tasks[id];
    if (existing != null && existing.isActive) {
      // 暂停后立刻点「继续」：旧那一路还没退（要等它的 finally 才让出 `_running`），
      // 这时直接 return 会把这次「继续」整个吞掉 —— 界面点了没反应、得再点一次（#92）。
      // 已请求过暂停的就地改回 queued、留在队列里，由 _pump 里那段
      // `_running.containsKey(id) → 先跳过` 等旧那一路退出后接手。
      if (pausedBefore) {
        // 用这次调用带来的新票据：暂停可能停了几分钟，旧 url 上的票也许已经过期。
        final job = _jobs[id];
        if (job != null) job.url = url;
        _setTask(
          id,
          (t) => t.copyWith(state: DownloadState.queued, clearError: true),
        );
        if (!_queue.contains(id)) _queue.add(id);
        if (notify) _notifyNow();
        _pump();
        return true;
      }
      return false;
    }
    // 已下载完成且文件还在：直接返回，别覆盖用户已有的文件。
    if (existing != null && existing.state == DownloadState.done) {
      final job = _jobs[id];
      final p = job?.destPath;
      if (p != null && await File(p).exists()) return false;
    }

    // 2026-12-18：升级前下到一半的残片可能位于旧默认目录。scanExistingDirs
    // 已经把它的 targetDir / destPath 记在那个 paused 的 _Job 里；用户点
    // 「下载 / 继续」会走到这里并传入**当前**下载目录。必须沿用旧 job 的
    // destPath，否则会按新目录新建 _Job、把旧 .part 丢掉从 0 重下。
    // 只在这份旧残片还在时沿用；用户 cancel 后再下、或残片已没了，就按
    // 这次传入的 targetDir 重新开始。
    final oldJob = _jobs[id];
    var reuseOldJob = false;
    if (existing != null &&
        existing.state != DownloadState.done &&
        oldJob != null &&
        oldJob.destPath != null) {
      final oldDest = oldJob.destPath!;
      reuseOldJob = await File('$oldDest.part').exists() ||
          await File('$oldDest.part.json').exists();
    }
    final _Job job;
    if (reuseOldJob) {
      job = oldJob!
        ..track = track
        ..url = url;
    } else {
      job = _Job(track: track, url: url, targetDir: targetDir);
    }
    _jobs[id] = job;
    // 2026-12-14：「继续」也走这里重新入队（见 provider 的 resumeDownload）。
    // 原来这里新建任务不带 received → 界面立刻掉回 0%，要等第一块数据到了才爬回来
    // （网慢时停几十秒）。暂停/失败过的任务沿用旧的 received/total 只是**显示**用，
    // 真正的断点仍以 _downloadOnce 里读到的 `.part` 长度为准（那里会再校正一次）。
    final carry = (existing != null && existing.state != DownloadState.done)
        ? existing
        : null;
    _tasks[id] = DownloadTask(
      serverId: id,
      title: track.title.isEmpty ? track.id : track.title,
      state: DownloadState.queued,
      received: carry?.received ?? 0,
      total: track.sizeBytes > 0
          ? track.sizeBytes
          : (carry != null && carry.total > 0 ? carry.total : 0),
    );
    if (!_queue.contains(id)) _queue.add(id);
    if (notify) _notifyNow();
    _pump();
    return true;
  }

  /// 批量入队结束后统一启动队列并通知一次，避免逐首歌触发整表重建。
  void flushBulkQueue() {
    _pump();
    _notifyNow();
  }

  // ------------------------------------------------------------------ 暂停 / 继续 / 取消

  /// 暂停。保留 `.part`，下次 [resume] 接着下。
  Future<void> pause(String serverId) async {
    final task = _tasks[serverId];
    if (task == null || !task.isActive) return;
    _pauseRequested[serverId] = true;
    _queue.remove(serverId);
    final token = _running[serverId];
    if (token != null && !token.isCancelled) {
      token.cancel('paused by user');
    }
    // 正在跑的那一路会在 catch 里看到 `_pauseRequested` 自行退出；
    // 还没开跑的（排队中）直接置 paused。
    if (!_running.containsKey(serverId)) {
      _setTask(serverId, (t) => t.copyWith(state: DownloadState.paused));
    }
  }

  /// 继续：重新排队，按续传规则接着下。
  Future<void> resume(String serverId) async {
    final task = _tasks[serverId];
    final job = _jobs[serverId];
    if (task == null || job == null) return;
    if (task.state == DownloadState.done) return;
    _pauseRequested.remove(serverId);
    _setTask(
      serverId,
      (t) => t.copyWith(state: DownloadState.queued, clearError: true),
    );
    if (!_queue.contains(serverId)) _queue.add(serverId);
    _pump();
  }

  /// 取消：从列表里移除。默认连 `.part` 一起删掉，避免下次「同名文件残留」
  /// 让人以为下过。
  Future<void> cancel(String serverId, {bool deletePartial = true}) async {
    _pauseRequested.remove(serverId);
    _queue.remove(serverId);
    final token = _running.remove(serverId);
    if (token != null && !token.isCancelled) token.cancel('cancelled by user');

    if (deletePartial) {
      final job = _jobs[serverId];
      final dest = job?.destPath;
      if (dest != null) {
        await _safeDelete(File('$dest.part'));
        await _safeDelete(File('$dest.part.json'));
      }
    }
    _jobs.remove(serverId);
    _tasks.remove(serverId);
    _notifyNow();
  }

  /// 清掉已完成/已失败的任务记录（**不动磁盘上的文件**）。
  Future<void> clearFinished() async {
    _tasks.removeWhere(
      (_, t) =>
          t.state == DownloadState.done || t.state == DownloadState.failed,
    );
    _jobs.removeWhere((id, _) => !_tasks.containsKey(id));
    _notifyNow();
  }

  /// 扫一个目录里的 `.part.json`，把未完成任务以 **paused** 放进来。
  /// 多个目录（例如升级前的旧默认目录）用 [scanExistingDirs]。
  ///
  /// 「重启后自动接着下」这批**不做**（所有者定的）：启动时机、网络条件、
  /// 用户是否还想下都太不确定，自动跑起来反而像在偷偷传文件。
  /// 这里只做到「列表里看得见、用户自己点继续」。
  Future<void> scanExisting(String targetDir) async {
    await scanExistingDirs(<String>[targetDir]);
  }

  /// 扫多个目录里的 `.part.json`，把未完成任务以 **paused** 放进来。
  ///
  /// 2026-12-18：升级会换默认下载目录（Android 从 `Music` 根换到 `Music/lx`，
  /// Windows 从安装目录下 `music` 换到 `音乐\\LxAI`）。只扫当前目录时，升级前
  /// 下到一半的 `.part.json` 扫不到，用户再点下载会按当前目录从 0 开始。
  /// 所以调用方把当前目录 + 旧默认目录都传进来；每份残片按它**自己所在的目录**
  /// 建任务（targetDir / destPath 都用扫描到的那一份），续传仍写回原文件。
  ///
  /// 同一 serverId 出现在多个目录时取进度较大的一份；进度以磁盘上 `.part` 的
  /// 实际长度为准（`.part.json` 里的 `received` 可能落后一点）。两份都在时
  /// 本次扫描不删另一份，避免误删另一个账号/另一次下载的数据。
  Future<void> scanExistingDirs(Iterable<String> targetDirs) async {
    final found = <String, _ScannedPartial>{};
    final seenDirs = <String>{};
    for (final targetDir in targetDirs) {
      final dir = Directory(targetDir);
      if (!await dir.exists()) continue;
      // 两个候选目录可能是同一个（自定义回落到默认等）——不要扫两遍。
      final key = targetDir
          .trim()
          .replaceAll('\\', '/')
          .toLowerCase()
          .replaceAll(RegExp(r'/+$'), '');
      if (key.isEmpty || !seenDirs.add(key)) continue;
      await for (final entity in dir.list(followLinks: false)) {
        if (entity is! File) continue;
        if (!entity.path.endsWith('.part.json')) continue;
        try {
          final raw = jsonDecode(await entity.readAsString());
          if (raw is! Map) continue;
          final id = (raw['serverId'] ?? '').toString();
          if (id.isEmpty) continue;
          // ⚠️ 去掉整个 `.part.json`（10 个字符），不是只去掉 `.json`：
          // _downloadOnce 用的是 `$dest.part` / `$dest.part.json`，若 dest 末尾
          // 还带 `.part`，续传会去找 `xxx.part.part`，等于从 0 重下。
          final dest = entity.path.substring(
            0,
            entity.path.length - '.part.json'.length,
          );
          final part = File('$dest.part');
          // 2026-12-18：文件实际长度才是真实断点；metadata 的 received 只做参考
          // （但 .part 不存在时按 0 算，不能凭空显示一个不存在的进度）。
          final received =
              await part.exists() ? await part.length() : 0;
          final total = (raw['total'] as num?)?.toInt() ?? 0;
          final candidate = _ScannedPartial(
            id: id,
            targetDir: targetDir,
            destPath: dest,
            title: (raw['title'] ?? '').toString(),
            received: received,
            total: total,
          );
          final old = found[id];
          if (old == null || candidate.received > old.received) {
            found[id] = candidate;
          }
        } catch (e) {
          // 单个 .part.json 坏了不该拖垮整次扫描。
          debugPrint('[MusicDownload] 跳过坏的 .part.json ${entity.path}: $e');
        }
      }
    }
    for (final c in found.values) {
      // 已有任务（本次扫描前已恢复 / 正在跑）优先，别覆盖它的状态。
      if (_tasks.containsKey(c.id) || _jobs.containsKey(c.id)) continue;
      _jobs[c.id] = _Job(
        track: MusicTrack(
          id: c.id,
          source: MusicSource.server,
          path: '',
          title: c.title,
          addedAt: DateTime.now(),
          serverId: c.id,
          sizeBytes: c.total,
        ),
        url: '',
        targetDir: c.targetDir,
      )..destPath = c.destPath;
      _tasks[c.id] = DownloadTask(
        serverId: c.id,
        title: c.title,
        state: DownloadState.paused,
        received: c.received,
        total: c.total,
      );
    }
    _notifyNow();
  }

  // ------------------------------------------------------------------ 调度

  void _pump() {
    if (_disposed) return;
    var i = 0;
    while (_running.length < maxConcurrent && i < _queue.length) {
      final id = _queue[i];
      // 2026-12-14：同一首的上一路（刚被暂停）还没退出 —— 它的 sink 还没 close，
      // `.part` 长度不可信。此时开新一路会读到偏小的长度、甚至 FileMode.write 清零，
      // 两路同写还会拼坏文件（「暂停→立刻继续回到 0%」的根因）。
      // 先留在队列里，等旧那一路的 finally 里再 _pump 一次。别删这段。
      if (_running.containsKey(id)) {
        i++;
        continue;
      }
      _queue.removeAt(i);
      final job = _jobs[id];
      if (job == null) continue;
      final token = CancelToken();
      _running[id] = token;
      unawaited(_runOne(id, job, token));
    }
  }

  Future<void> _runOne(String id, _Job job, CancelToken token) async {
    _setTask(
      id,
      (t) => t.copyWith(state: DownloadState.downloading, clearError: true),
    );
    try {
      await _downloadWithRetry(id, job, token);
    } catch (e) {
      if (_pauseRequested.remove(id) == true) {
        _setTask(id, (t) => t.copyWith(state: DownloadState.paused));
      } else if (e is _PausedSignal) {
        // 暂停后已被 resume 重新排队：别把新一路的 queued 盖回 paused（2026-12-14）。
        if (!_queue.contains(id)) {
          _setTask(id, (t) => t.copyWith(state: DownloadState.paused));
        }
      } else if (e is _AlreadyComplete) {
        // 磁盘上已经有一份同名的完整文件（上次下过、任务记录丢了）。
        // 这不是失败 —— 目标状态已经达成，标成 done 就好，别让用户看到红字。
        _setTask(
          id,
          (t) => t.copyWith(
            state: DownloadState.done,
            received: e.size,
            total: e.size,
          ),
        );
      } else {
        final msg = e is _DownloadFail ? e.message : '$e';
        _setTask(id, (t) => t.copyWith(state: DownloadState.failed, error: msg));
      }
    } finally {
      // 只移除自己这一路的 token：同一首可能已被 resume 排了新一路（2026-12-14）。
      if (identical(_running[id], token)) _running.remove(id);
      // 暂停时正在跑的那一路腾出来后，队列里还有别的活就继续推。
      _pump();
    }
  }

  // ------------------------------------------------------------------ 下载主流程

  Future<void> _downloadWithRetry(String id, _Job job, CancelToken token) async {
    var attempt = 0;
    // 刷票只给一次机会：票据失效通常意味着客户端时钟/账号状态有问题，
    // 连刷两次没意义，反而会把 401 变成「一直重试」。
    var ticketRefreshed = false;

    while (true) {
      if (token.isCancelled) throw _PausedSignal();
      try {
        await _downloadOnce(id, job, token);
        return;
      } catch (e) {
        if (e is _PausedSignal) rethrow;
        if (e is _TicketExpired) {
          if (!ticketRefreshed) {
            ticketRefreshed = true;
            final fresh = await onRefreshTicket?.call(id);
            if (fresh != null && fresh.isNotEmpty) {
              job.url = fresh;
              // 票据换了，URL 变了，但 `.part` 和 ETag 还是同一份文件 ——
              // 所以**不删**临时文件，直接接着下（这正是续传的价值）。
              continue;
            }
          }
          throw _DownloadFail('登录票据已失效，刷新后仍失败（401/403）');
        }
        if (e is _DownloadFail && !e.retryable) rethrow;
        if (attempt >= _backoffSeconds.length) {
          throw _DownloadFail(
            e is _DownloadFail ? '${e.message}（已重试 $attempt 次）' : '重试 $attempt 次仍失败：$e',
          );
        }
        final wait = _backoffSeconds[attempt];
        attempt++;
        _setTask(id, (t) => t.copyWith(attempt: attempt));
        debugPrint('[MusicDownload] $id 第 $attempt 次重试，${wait}s 后继续');
        await Future<void>.delayed(Duration(seconds: wait));
        if (token.isCancelled) throw _PausedSignal();
      }
    }
  }

  Future<void> _downloadOnce(String id, _Job job, CancelToken token) async {
    final dest = job.destPath ?? await _resolveDest(job);
    job.destPath = dest;

    final part = File('$dest.part');
    final meta = File('$dest.part.json');

    // ── 没有 URL ─────────────────────────────────────────────────
    // scanExisting 恢复出来的任务是空 URL（重启后列在「已暂停」里）。
    // 必须先刷一次票再下 —— 否则会拿空串去请求，被当成普通网络错误退避 5 次
    // 才失败，根本走不到 _TicketExpired 那条分支（2026-12-13 审核发现）。
    if (job.url.trim().isEmpty) {
      final fresh = await onRefreshTicket?.call(id);
      if (fresh == null || fresh.trim().isEmpty) {
        throw _DownloadFail('没有下载地址（票据失效且刷新失败），请先刷新曲库');
      }
      job.url = fresh;
    }

    // ── 磁盘上已经有完整的一份 ────────────────────────────────────
    // .part 在 = 下了一半，不能当完成；没有 .part 且大小与曲目记录一致
    // = 上次已经下好、只是任务记录没了。这不是失败，目标状态已达成 → 标 done。
    if (!await part.exists() && job.track.sizeBytes > 0) {
      final existing = File(dest);
      if (await existing.exists() &&
          await existing.length() == job.track.sizeBytes) {
        throw _AlreadyComplete(dest, job.track.sizeBytes);
      }
    }

    // ── 读续传状态 ───────────────────────────────────────────────
    var received = await part.exists() ? await part.length() : 0;
    String? etag;
    int knownTotal = 0;
    if (await meta.exists()) {
      try {
        final raw = jsonDecode(await meta.readAsString());
        if (raw is Map) {
          etag = (raw['etag'] as String?)?.trim();
          if (etag != null && etag.isEmpty) etag = null;
          knownTotal = (raw['total'] as num?)?.toInt() ?? 0;
        }
      } catch (_) {
        // 元数据坏了就当成没有：宁可重下，不可拼错。
        etag = null;
        knownTotal = 0;
      }
    }
    // 有 .part 但没有 ETag：无法确认这份残片是不是同一首歌 → **重下**。
    // 拼错文件的代价（听得见的爆音、时长错乱）比多下一遍大得多。
    if (received > 0 && etag == null) {
      await _safeDelete(part);
      await _safeDelete(meta);
      received = 0;
      knownTotal = 0;
    }

    // 2026-12-14：拿磁盘上的真实断点立刻校正一次界面进度，不等第一块数据。
    // 网慢时第一块可能几十秒才到，这期间界面要显示的是「从哪接着下」，而不是 0%。
    // 残片被判废（上面 / 下面 200、416 等分支）时 received 会是 0，也如实显示。
    _setTask(id, (t) => t.copyWith(received: received));

    final total = knownTotal > 0
        ? knownTotal
        : (job.track.sizeBytes > 0 ? job.track.sizeBytes : 0);

    // ── 磁盘空间预检（只在从头下时做）──────────────────────────────
    // 为什么必须提前：一首 100MB 的 FLAC 下到 99% 才报「空间不足」是最糟的形状
    // —— 用户等了十分钟换来一句失败，还留一堆垃圾。
    if (received == 0 && total > 0) {
      final free = await _freeSpaceBytes(job.targetDir);
      final need = (total * 1.2).round();
      if (free != null && free < need) {
        throw _DownloadFail(
          '存储空间不足（需要 ${_mb(need)}，可用 ${_mb(free)}）',
        );
      }
    }

    await Directory(job.targetDir).create(recursive: true);

    // ── 发请求 ───────────────────────────────────────────────────
    final headers = <String, dynamic>{};
    if (received > 0 && etag != null) {
      headers[HttpHeaders.rangeHeader] = 'bytes=$received-';
      // If-Range：服务器据此判断「你手上那份还是不是同一个文件」。
      // 不一致会回 200 全量，而不是 206 —— 详见下面的分支。
      headers[HttpHeaders.ifRangeHeader] = etag;
    }

    _ensureDio();
    Response<ResponseBody> resp;
    try {
      resp = await _dio.get<ResponseBody>(
        job.url,
        options: Options(
          responseType: ResponseType.stream,
          headers: headers,
          // 4xx/5xx 不抛异常，全部自己判 —— 这里每个状态码都有不同处置，
          // 交给 Dio 的异常包装反而丢掉 body。
          validateStatus: (_) => true,
        ),
        cancelToken: token,
      );
    } on DioException catch (e) {
      if (CancelToken.isCancel(e)) throw _PausedSignal();
      throw _DownloadFail('网络中断：${e.message}', retryable: true);
    }

    final status = resp.statusCode ?? 0;
    final h = resp.headers;

    // ── 状态码分流 ───────────────────────────────────────────────
    if (status == 401 || status == 403) {
      await _drain(resp);
      throw _TicketExpired();
    }
    if (status == 404) {
      await _drain(resp);
      // 服务器上连文件都没了。重试没有意义，重试 5 次也不会长出来。
      throw _DownloadFail('服务器上已没有这首歌（404），可能已被删除');
    }
    if (status == 416) {
      await _drain(resp);
      final cr = h.value(HttpHeaders.contentRangeHeader);
      final serverTotal = _totalFromContentRange(cr) ?? total;
      if (serverTotal > 0 && received == serverTotal) {
        // .part 其实已经是完整文件，只是上次没来得及改名。
        await _finalize(job, part, meta, dest, serverTotal);
        return;
      }
      // ⚠️ 关键：**必须删 .part**。否则下次续传还是带着同样的 Range 头、
      // 还是 416，形成「永远下不完」的死循环（这是最容易埋的坑）。
      await _safeDelete(part);
      await _safeDelete(meta);
      throw _DownloadFail('续传位置失效，已清空重试', retryable: true);
    }
    if (status != 200 && status != 206) {
      final body = await _drain(resp);
      // 5xx 是服务端临时问题，可重试；其它 4xx 多为客户端/配置问题，不重试。
      throw _DownloadFail(
        'HTTP $status${body.isEmpty ? '' : '：$body'}',
        retryable: status >= 500,
      );
    }

    // ── 200 / 206 的分水岭 ────────────────────────────────────────
    // 206：服务器接受了 Range，从 received 之后接着给。
    // 200：服务器给了**整份**文件（If-Range 不匹配 / 不支持 Range）。
    //      这时候**绝不能**往 .part 后面追加 —— 会拼出一个前面是旧数据、
    //      后面是完整文件的坏文件，大小还刚好对得上。必须清空重写。
    final contentRange = h.value(HttpHeaders.contentRangeHeader);
    final isPartial = status == 206;

    if (isPartial) {
      final start = _startFromContentRange(contentRange);
      if (start != null && start != received) {
        // 服务器给的起点和本地记录对不上：这份残片不能信了。
        await _drain(resp);
        await _safeDelete(part);
        await _safeDelete(meta);
        throw _DownloadFail('续传起点不一致（服务器 $start / 本地 $received），已清空重试',
            retryable: true);
      }
    } else if (received > 0) {
      debugPrint('[MusicDownload] $id 服务器回了 200（整份），清空 .part 重下');
      await _safeDelete(part);
      received = 0;
    }

    // ── 总长与 ETag ──────────────────────────────────────────────
    final newEtag = h.value(HttpHeaders.etagHeader);
    var serverTotal = isPartial
        ? (_totalFromContentRange(contentRange) ?? 0)
        : (int.tryParse(h.value(HttpHeaders.contentLengthHeader) ?? '') ?? 0);
    if (serverTotal <= 0) serverTotal = _totalFromEtag(newEtag) ?? total;
    if (serverTotal > 0) {
      _setTask(id, (t) => t.copyWith(total: serverTotal));
    }

    // ── 续传防拼错的两道闸（2026-12-14）──────────────────────────────────
    // ① 206 回来的 ETag 必须和本地记录的一致。If-Range 本来就该保证这点，
    //    但中间有反代/CDN 时不能只信服务器 —— 宁可重下，不可拼错。
    // ② `.part` 比服务器总长还大：残片肯定不属于这份文件。
    // 别顺手删掉：这两条是「不允许为了续传拼出坏文件」那条硬要求的落点。
    if (isPartial && received > 0) {
      final remoteTag = newEtag?.trim();
      final etagMismatch = remoteTag != null && remoteTag.isNotEmpty && remoteTag != etag;
      final oversize = serverTotal > 0 && received > serverTotal;
      if (etagMismatch || oversize) {
        await _drain(resp);
        await _safeDelete(part);
        await _safeDelete(meta);
        throw _DownloadFail(
          etagMismatch ? '服务端文件已变化（ETag 不一致），已清空重下' : '本地残片超出文件大小，已清空重下',
          retryable: true,
        );
      }
    }

    // ── 开写之前先落元数据（2026-12-14 修「暂停→继续从 0% 重来」）────────
    // 根因：原来 `.part.json` 只在写盘循环**正常读完之后**才写（下面那次 _writeMeta）。
    // 暂停 / 断网 / 切后台被杀都会在循环里中途抛出，走不到那一行 →
    // 磁盘上只有 `.part` 没有 `.part.json` → 下次进来 etag == null →
    // 「有 .part 但没有 ETag」那条规则把残片删掉从头下。
    // 现在在拿到响应头（ETag/总长已知）后立刻落一次，中途怎么断都有 ETag 可对。
    // ⚠️ 别挪到循环后面去：挪回去就是原来那个 bug。
    await _writeMeta(meta, id, job, newEtag, serverTotal, received);

    // ── 写盘 ─────────────────────────────────────────────────────
    final sink = part.openWrite(
      mode: (isPartial && received > 0) ? FileMode.append : FileMode.write,
    );
    var written = isPartial && received > 0 ? received : 0;
    try {
      await for (final chunk in resp.data!.stream) {
        if (token.isCancelled) throw _PausedSignal();
        sink.add(chunk);
        written += chunk.length;
        _setTask(
          id,
          (t) => t.copyWith(received: written, total: serverTotal > 0 ? serverTotal : t.total),
          throttle: true,
        );
      }
      await sink.flush();
    } on FileSystemException catch (e) {
      // 磁盘满（ENOSPC / Windows 112）要报成人话，不能只说「写入失败」。
      if (_isNoSpace(e)) {
        throw _DownloadFail(
          '存储空间不足，写入中断（已存 ${_mb(written)}）',
        );
      }
      throw _DownloadFail('写入失败：${e.message}（已保留断点，可重试）',
          retryable: true);
    } on DioException catch (e) {
      if (CancelToken.isCancel(e)) throw _PausedSignal();
      throw _DownloadFail('下载中断：${e.message}（已保留断点，可重试）',
          retryable: true);
    } finally {
      await sink.close();
    }

    // ── 落元数据（供下次续传 / 重启后 scanExisting 用）──────────────
    await _writeMeta(meta, id, job, newEtag, serverTotal, written);

    if (serverTotal > 0 && written != serverTotal) {
      throw _DownloadFail('数据不完整（$written / $serverTotal），已保留断点可重试',
          retryable: true);
    }

    await _finalize(job, part, meta, dest, serverTotal > 0 ? serverTotal : written);
  }

  // ------------------------------------------------------------------ 收尾

  Future<void> _finalize(
    _Job job,
    File part,
    File meta,
    String dest,
    int total,
  ) async {
    final len = await part.length();
    // 「大小对了」是唯一能在没有哈希的前提下验证完整性的判据，必须判。
    // （项目不许加依赖，所以没有 sha256；服务端的 ETag 是 `<id>-<total>`，
    //   只覆盖大小，不覆盖内容 —— 这一点要写进交付说明，别假装验过内容。）
    if (total > 0 && len != total) {
      throw _DownloadFail('大小校验失败（磁盘 $len / 应为 $total），已保留断点可重试',
          retryable: true);
    }
    final out = File(dest);
    if (await out.exists()) {
      // 走到这里说明同名文件不是本次的产物（本次产物会走 enqueue 的短路）。
      // **不覆盖**，换个名字，宁可多一个文件也不能悄悄盖掉用户的歌。
      final alt = await _uniquePath(dest);
      await part.rename(alt.path);
      debugPrint('[MusicDownload] ${job.track.serverId} 同名已存在，改存 ${alt.path}');
    } else {
      await part.rename(dest);
    }
    await _safeDelete(meta);
    final id = job.track.serverId.isNotEmpty ? job.track.serverId : job.track.id;
    _setTask(
      id,
      (t) => t.copyWith(state: DownloadState.done, received: len, total: len),
    );
    debugPrint('[MusicDownload] $id 完成 → $dest（$len 字节）');
  }

  // ------------------------------------------------------------------ 文件名

  /// 目标路径：`<targetDir>/<artist> - <title>.<ext>`。
  ///
  /// 为什么这里要自己算而不是把文件名交给调用方：同名冲突、非法字符、
  /// 超长路径三件事都跟平台强相关，散在 UI 层迟早各写一套。
  Future<String> _resolveDest(_Job job) async {
    final name = _safeFileName(job.track);
    final dir = Directory(job.targetDir);
    await dir.create(recursive: true);
    final p = '${job.targetDir}${Platform.pathSeparator}$name';
    // 同名已存在：**不覆盖**。
    // 「是不是同一首已经下好的」不在这里判 —— 判据放在调用方拿到 destPath 之后。
    // 2026-12-13 审核发现：原来在这里 throw，而 job.destPath 还没赋值，
    // 于是 enqueue 里「已完成就短路」那段永远看不到 destPath（顺序错，不是功能错）。
    final f = File(p);
    if (await f.exists()) {
      final size = await f.length();
      if (job.track.sizeBytes > 0 && size == job.track.sizeBytes) return p;
      return (await _uniquePath(p)).path;
    }
    return p;
  }

  String _safeFileName(MusicTrack t) {
    final artist = t.artist.trim();
    final title = t.title.trim().isEmpty ? t.id : t.title.trim();
    var base = artist.isEmpty ? title : '$artist - $title';
    // Windows 非法字符 + 控制字符；末尾的点和空格在 Windows 上会被静默吃掉。
    base = base
        .replaceAll(RegExp(r'[\\/:*?"<>|\x00-\x1f]'), '_')
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim();
    while (base.endsWith('.') || base.endsWith(' ')) {
      base = base.substring(0, base.length - 1);
    }
    if (base.length > 100) base = base.substring(0, 100).trim();
    if (base.isEmpty) base = 'track_${t.id}';
    return '$base.${_extOf(t)}';
  }

  String _extOf(MusicTrack t) {
    final mime = t.mime.toLowerCase();
    const byMime = {
      'audio/flac': 'flac',
      'audio/x-flac': 'flac',
      'audio/mpeg': 'mp3',
      'audio/mp4': 'm4a',
      'audio/x-m4a': 'm4a',
      'audio/aac': 'aac',
      'audio/ogg': 'ogg',
      'audio/wav': 'wav',
      'audio/x-wav': 'wav',
    };
    if (byMime.containsKey(mime)) return byMime[mime]!;
    // 从 streamPath 的扩展名兜底（`/api/music/stream/xx?t=...` 没有扩展名，
    // 所以这里通常落到 flac —— 云端曲库事实上只有 flac / mp3）。
    final path = t.streamPath.split('?').first;
    final dot = path.lastIndexOf('.');
    if (dot >= 0 && dot < path.length - 1) {
      final ext = path.substring(dot + 1).toLowerCase();
      if (RegExp(r'^[a-z0-9]{2,5}$').hasMatch(ext)) return ext;
    }
    return 'flac';
  }

  Future<File> _uniquePath(String path) async {
    final dot = path.lastIndexOf('.');
    final stem = dot > 0 ? path.substring(0, dot) : path;
    final ext = dot > 0 ? path.substring(dot) : '';
    for (var i = 2; i <= 99; i++) {
      final candidate = File('$stem ($i)$ext');
      if (!await candidate.exists()) return candidate;
    }
    return File('$stem (${DateTime.now().millisecondsSinceEpoch})$ext');
  }

  // ------------------------------------------------------------------ 通知节流

  /// [throttle] = true 时按 400ms / 1% 节流；状态变化用 false 立即通知
  /// （否则「暂停」要等 400ms 才变灰，用户会以为没点上）。
  void _setTask(
    String id,
    DownloadTask Function(DownloadTask) mutate, {
    bool throttle = false,
  }) {
    final cur = _tasks[id];
    if (cur == null) return;
    final next = mutate(cur);
    if (identical(next, cur)) return;
    _tasks[id] = next;
    if (throttle) {
      _notifyThrottled(next);
    } else {
      _notifyNow();
    }
  }

  void _notifyThrottled(DownloadTask t) {
    final now = DateTime.now();
    final byTime = now.difference(_lastNotify) >= _notifyInterval;
    // 进度跨 1% 也放行一次，避免「小数量的歌」从头到尾只跳两下。
    final beforePct = (t.total > 0)
        ? ((t.received - 1) * 100 / t.total).floor()
        : 0;
    final nowPct = t.total > 0 ? (t.received * 100 / t.total).floor() : 0;
    if (!byTime && nowPct <= beforePct) return;
    _notifyNow();
  }

  void _notifyNow() {
    if (_disposed) return;
    _lastNotify = DateTime.now();
    notifyListeners();
  }

  // ------------------------------------------------------------------ 工具

  void _ensureDio() {
    if (_dioConfigured) return;
    _dioConfigured = true;
    // 跟 MusicApiService 一样要过代理配置，否则在挂梯子的机器上直接连不上。
    HttpClientHelper.configureProxy(_dio);
  }

  Future<void> _writeMeta(
    File meta,
    String id,
    _Job job,
    String? etag,
    int total,
    int received,
  ) async {
    try {
      final payload = jsonEncode({
        'serverId': id,
        'title': job.track.title,
        'etag': etag ?? '',
        'total': total,
        'received': received,
      });
      // 元数据写失败的后果是「下次不能续传」，不是数据损坏 —— 所以不抛。
      await meta.writeAsString(payload, flush: true);
    } catch (e) {
      debugPrint('[MusicDownload] 写 .part.json 失败（下次将从头下）：$e');
    }
  }

  /// 返回目录所在卷的可用字节；拿不到返回 null（**不报错**，让下载继续，
  /// 真正的失败由写盘的 ENOSPC 兜底）。
  ///
  /// 为什么要分平台：Flutter / dart:io 没有「剩余空间」的跨平台 API，
  /// 而项目规定不许加依赖（`disk_space` 这类包）。
  /// Windows 用 `fsutil` 读一次（几十毫秒，只在每次从头下载时调用）；
  /// Android 拿不到（要 StatFs，得动 Kotlin），返回 null 走写盘兜底。
  Future<int?> _freeSpaceBytes(String dir) async {
    if (!Platform.isWindows) return null;
    try {
      final drive = dir.substring(0, 2); // 形如 `C:`
      final r = await Process.run(
        'fsutil',
        ['volume', 'diskfree', drive],
        stdoutEncoding: systemEncoding,
      );
      if (r.exitCode != 0) return null;
      final m = RegExp(r'可用字节\s*:\s*(\d+)|Available Bytes\s*:\s*(\d+)',
              multiLine: true)
          .firstMatch('${r.stdout}');
      final v = m?.group(1) ?? m?.group(2);
      if (v == null) return null;
      return int.tryParse(v);
    } catch (e) {
      debugPrint('[MusicDownload] 读剩余空间失败（跳过预检）：$e');
      return null;
    }
  }

  bool _isNoSpace(FileSystemException e) {
    // Windows: ERROR_DISK_FULL(112) / ERROR_HANDLE_DISK_FULL(39)
    // POSIX/Android: ENOSPC(28)
    final code = e.osError?.errorCode;
    if (code == 112 || code == 39 || code == 28) return true;
    final msg = '${e.osError?.message ?? ''} ${e.message}'.toLowerCase();
    return msg.contains('space') || msg.contains('disk full');
  }

  Future<String> _drain(Response<ResponseBody> resp) async {
    try {
      final bytes = <int>[];
      await for (final c in resp.data!.stream) {
        // 只取一小段当错误正文用，避免把整份文件读进内存。
        if (bytes.length < 400) bytes.addAll(c);
      }
      return utf8.decode(bytes, allowMalformed: true).trim();
    } catch (_) {
      return '';
    }
  }

  Future<void> _safeDelete(File f) async {
    try {
      if (await f.exists()) await f.delete();
    } catch (e) {
      debugPrint('[MusicDownload] 删不掉 ${f.path}：$e');
    }
  }

  String _mb(int bytes) => '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';

  static int? _totalFromContentRange(String? cr) {
    if (cr == null) return null;
    final i = cr.lastIndexOf('/');
    if (i < 0 || i == cr.length - 1) return null;
    final s = cr.substring(i + 1).trim();
    if (s == '*') return null;
    return int.tryParse(s);
  }

  static int? _startFromContentRange(String? cr) {
    if (cr == null) return null;
    final m = RegExp(r'bytes\s+(\d+)-').firstMatch(cr);
    return m == null ? null : int.tryParse(m.group(1)!);
  }

  /// ETag 形如 `"<id>-<total>"`，取最后一段数字当总长。
  static int? _totalFromEtag(String? etag) {
    if (etag == null) return null;
    var e = etag.trim();
    if (e.startsWith('W/')) e = e.substring(2);
    if (e.length >= 2 && e.startsWith('"') && e.endsWith('"')) {
      e = e.substring(1, e.length - 1);
    }
    final dash = e.lastIndexOf('-');
    if (dash < 0 || dash == e.length - 1) return null;
    return int.tryParse(e.substring(dash + 1));
  }

  @override
  void dispose() {
    _disposed = true;
    for (final t in _running.values) {
      if (!t.isCancelled) t.cancel('service disposed');
    }
    _running.clear();
    _queue.clear();
    super.dispose();
  }
}

/// 暂停信号：走到这里要**保留** `.part`，状态置 paused，不算失败。
class _PausedSignal implements Exception {}

/// 票据过期（401/403）。
class _TicketExpired implements Exception {}

/// 已下载过（同名文件大小与曲目记录一致）。enqueue 侧会短路成 done。
class _AlreadyComplete implements Exception {
  _AlreadyComplete(this.path, this.size);
  final String path;
  final int size;
}

/// 一次失败。[retryable] 决定它走退避重试还是直接判死。
class _DownloadFail implements Exception {
  _DownloadFail(this.message, {this.retryable = false});
  final String message;
  final bool retryable;
  @override
  String toString() => message;
}

// ---------------------------------------------------------------------------
// 接入清单（调用方需要做的三件事，本文件不负责）：
//
// 1. **谁提供 URL**：`MusicApiService.instance.absoluteStreamUrl(track)`（带票据）。
//    并把 `onRefreshTicket` 指向「重新拉 list、从新列表里找这条、返回新 URL」。
// 2. **谁决定 targetDir**：设置里的 `musicDownloadPath`（空则用默认：
//    Windows = 系统「音乐」目录/LxAI（Known Folder，2026-12-16 晚改），
//    Android = 系统 Music 目录/lx）。
// 3. **谁建监听**：`MusicPlayerProvider` 里 `addListener` 转发一次即可，
//    或 UI 直接用 `AnimatedBuilder(animation: MusicDownloadService.instance)`。
// ---------------------------------------------------------------------------
