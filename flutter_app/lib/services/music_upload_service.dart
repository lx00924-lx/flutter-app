// 云曲库的「上传任务队列」：选完文件立刻入队，并发 3 路，每首独立进度 / 失败 / 重试。
//
// 为什么要单独成一个服务（2026-12-13）：原来 `uploadToServer()` 一口气 for 循环传完
// 所有文件、全程不接 onProgress，还用 `_busy` 把整个音乐页锁死 —— 110 首传几十分钟，
// 屏幕一动不动，一首超时还看不出是哪首。形状照 `music_download_service.dart`，
// 两边的节流规则（400ms / 1%）保持一致，别另立标准。

import 'dart:async';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';

import '../models/music_track.dart';
import 'music_api_service.dart';

enum UploadState { queued, uploading, done, failed }

/// 一首歌的上传任务。不可变，改动一律走 [copyWith] —— 界面按引用比较，
/// 原地改字段会让「进度变了但界面没刷」这种问题极难查。
@immutable
class UploadTask {
  const UploadTask({
    required this.id,
    required this.localPath,
    required this.fileName,
    this.totalBytes = 0,
    this.sentBytes = 0,
    this.state = UploadState.queued,
    this.error,
    this.serverId,
    this.lyricsUploaded = false,
    this.lyricsError,
  });

  /// 本地唯一 id（时间戳 + 序号）。**不是**服务器曲目 id —— 传完之前服务器上还没有它。
  final String id;
  final String localPath;
  final String fileName;
  final int totalBytes;
  final int sentBytes;
  final UploadState state;

  /// 失败原因（给人看的中文）。
  final String? error;

  /// 成功后服务器返回的曲目 id。界面靠它判断「列表里已经有真实曲目了，这条可以藏起来」。
  final String? serverId;

  /// 同名 .lrc 是否也传上去了。没有 .lrc 时为 false 且 [lyricsError] 为 null（不算失败）。
  final bool lyricsUploaded;

  /// 有同名 .lrc 但没传上去的原因（如「不是 UTF-8」）。音频本身仍算成功。
  final String? lyricsError;

  double get progress =>
      totalBytes > 0 ? (sentBytes / totalBytes).clamp(0.0, 1.0).toDouble() : 0;

  UploadTask copyWith({
    int? totalBytes,
    int? sentBytes,
    UploadState? state,
    String? error,
    bool clearError = false,
    String? serverId,
    bool? lyricsUploaded,
    String? lyricsError,
  }) {
    return UploadTask(
      id: id,
      localPath: localPath,
      fileName: fileName,
      totalBytes: totalBytes ?? this.totalBytes,
      sentBytes: sentBytes ?? this.sentBytes,
      state: state ?? this.state,
      error: clearError ? null : (error ?? this.error),
      serverId: serverId ?? this.serverId,
      lyricsUploaded: lyricsUploaded ?? this.lyricsUploaded,
      lyricsError: lyricsError ?? this.lyricsError,
    );
  }
}

/// 入队时记下的身份。重试要用同一份，不能在重试那一刻再去读设置 ——
/// 那时用户可能已经切了账号，文件会传进别人的曲库。
class _UploadJob {
  _UploadJob({required this.userId, required this.clientSessionId});
  final String userId;
  final String clientSessionId;
}

class MusicUploadService extends ChangeNotifier {
  MusicUploadService._();

  static final MusicUploadService instance = MusicUploadService._();

  /// 并发 3 路：本机直连时单路已经 40+ MB/s，再多只会抢磁盘；
  /// 走公网时多路能把慢上行吃满一点。跟下载那边一致。
  static const int maxConcurrent = 3;

  /// 节流：距上次 notify ≥ 400ms 或某首进度跨过 1% 才通知（与下载服务同一套规则）。
  /// 不节流的话 dio 每 KB 回调一次，110 首会把 UI 刷爆。
  static const Duration _notifyInterval = Duration(milliseconds: 400);

  /// 单首传成功后回调（provider 拿去刷新云端列表）。回调里抛错不影响队列。
  void Function(MusicTrack track)? onUploaded;

  final List<String> _order = [];
  final Map<String, UploadTask> _tasks = {};
  final Map<String, _UploadJob> _jobs = {};
  final List<String> _queue = [];
  final Map<String, CancelToken> _running = {};
  final Map<String, int> _lastPct = {};
  DateTime _lastNotify = DateTime.fromMillisecondsSinceEpoch(0);
  int _seq = 0;
  bool _disposed = false;

  /// 按入队顺序排好的任务快照。
  List<UploadTask> get tasks => _order
      .map((id) => _tasks[id])
      .whereType<UploadTask>()
      .toList(growable: false);

  /// 还没结束的（排队 + 正在传）。
  int get activeCount => _tasks.values
      .where((t) =>
          t.state == UploadState.queued || t.state == UploadState.uploading)
      .length;

  /// 总进度，**按字节累加**：sum(sentBytes) / sum(totalBytes)。
  ///
  /// 不能用「第 N/共 M 首」算：这批里有一首 105 MB、其余三四十 MB，按文件数算
  /// 会在大文件那段长时间卡住、又在小文件那段猛跳。失败的条目不计入分子分母 ——
  /// 否则一首失败总进度就永远到不了 100%。
  double get totalProgress {
    var sent = 0;
    var total = 0;
    for (final t in _tasks.values) {
      if (t.state == UploadState.failed) continue;
      sent += t.state == UploadState.done ? t.totalBytes : t.sentBytes;
      total += t.totalBytes;
    }
    if (total <= 0) return 0;
    return (sent / total).clamp(0.0, 1.0).toDouble();
  }

  /// 入队一批本地文件，返回入队条数。读不到的文件也会入列表，但直接标失败 ——
  /// 静默跳过就又回到「点了没反应 / 少了几首不知道为什么」。
  int enqueue(
    List<String> paths, {
    required String userId,
    required String clientSessionId,
  }) {
    if (_disposed) return 0;
    var n = 0;
    for (final p in paths) {
      final id = '${DateTime.now().microsecondsSinceEpoch}_${_seq++}';
      final name = _baseName(p);
      var size = 0;
      var exists = false;
      try {
        final f = File(p);
        exists = p.isNotEmpty && f.existsSync();
        if (exists) size = f.lengthSync();
      } catch (e) {
        debugPrint('[MusicUpload] 读文件大小失败 $p: $e');
      }
      _order.add(id);
      _jobs[id] =
          _UploadJob(userId: userId, clientSessionId: clientSessionId);
      if (exists) {
        _tasks[id] = UploadTask(
          id: id,
          localPath: p,
          fileName: name,
          totalBytes: size,
        );
        _queue.add(id);
      } else {
        _tasks[id] = UploadTask(
          id: id,
          localPath: p,
          fileName: name,
          state: UploadState.failed,
          error: '本地文件不存在或读不到',
        );
      }
      n++;
    }
    _notifyNow();
    _pump();
    return n;
  }

  /// 单条重试：失败的那一首重新入队，已发送字节归 0（服务端不支持断点续传上传）。
  void retry(String id) {
    final t = _tasks[id];
    if (t == null || t.state != UploadState.failed) return;
    if (_jobs[id] == null) return;
    _tasks[id] = t.copyWith(
      state: UploadState.queued,
      sentBytes: 0,
      clearError: true,
    );
    _lastPct.remove(id);
    _queue.add(id);
    _notifyNow();
    _pump();
  }

  /// 取消一条：还在排队的直接从列表移除；正在传的中断，标成「已取消」失败（可重试）。
  void cancel(String id) {
    final token = _running[id];
    if (token != null) {
      if (!token.isCancelled) token.cancel('user cancelled');
      return;
    }
    if (_queue.remove(id)) {
      _removeTask(id);
      _notifyNow();
    }
  }

  /// 清空所有未开始的，正在传的尝试中断。
  void cancelAll() {
    for (final id in List<String>.from(_queue)) {
      _removeTask(id);
    }
    _queue.clear();
    for (final t in _running.values) {
      if (!t.isCancelled) t.cancel('user cancelled all');
    }
    _notifyNow();
  }

  /// 移除已结束（成功 / 失败）的条目。正在传的不动。
  void clearFinished() {
    final ids = _tasks.entries
        .where((e) =>
            (e.value.state == UploadState.done ||
                e.value.state == UploadState.failed) &&
            !_running.containsKey(e.key))
        .map((e) => e.key)
        .toList();
    for (final id in ids) {
      _removeTask(id);
    }
    if (ids.isNotEmpty) _notifyNow();
  }

  void _removeTask(String id) {
    _tasks.remove(id);
    _jobs.remove(id);
    _lastPct.remove(id);
    _order.remove(id);
  }

  // ------------------------------------------------------------------ 调度

  /// FIFO，一首结束立刻补位。
  void _pump() {
    if (_disposed) return;
    while (_running.length < maxConcurrent && _queue.isNotEmpty) {
      final id = _queue.removeAt(0);
      final job = _jobs[id];
      if (job == null || _tasks[id] == null) continue;
      final token = CancelToken();
      _running[id] = token;
      unawaited(_runOne(id, job, token));
    }
  }

  Future<void> _runOne(String id, _UploadJob job, CancelToken token) async {
    _set(
      id,
      (t) => t.copyWith(
        state: UploadState.uploading,
        sentBytes: 0,
        clearError: true,
      ),
    );
    final task = _tasks[id];
    try {
      if (task == null) return;
      final r = await MusicApiService.instance.uploadOne(
        userId: job.userId,
        clientSessionId: job.clientSessionId,
        path: task.localPath,
        fileName: task.fileName,
        cancelToken: token,
        onProgress: (sent, total) {
          _set(
            id,
            // multipart 的 total 比文件本身略大（含表单边界），用它保证能走到 100%。
            (t) => t.copyWith(
              sentBytes: sent,
              totalBytes: total > 0 ? total : t.totalBytes,
            ),
            throttle: true,
          );
        },
      );
      _set(
        id,
        (t) => t.copyWith(
          state: UploadState.done,
          sentBytes: t.totalBytes,
          serverId: r.track.serverId,
          lyricsUploaded: r.lyricsUploaded,
          lyricsError: r.lyricsError,
        ),
      );
      try {
        onUploaded?.call(r.track);
      } catch (e) {
        // 刷新列表失败不能把这首已经传上去的歌倒算成失败。
        debugPrint('[MusicUpload] onUploaded 回调出错：$e');
      }
    } catch (e) {
      // 单首失败只标这一首，不抛出去 —— 队列里其余的照走。
      final String msg;
      if (e is DioException && CancelToken.isCancel(e)) {
        msg = '已取消';
      } else {
        msg = e.toString().replaceFirst('Exception: ', '');
      }
      debugPrint('[MusicUpload] ${task?.fileName ?? id} 失败：$msg');
      _set(id, (t) => t.copyWith(state: UploadState.failed, error: msg));
    } finally {
      _running.remove(id);
      _pump();
      _notifyNow();
    }
  }

  // ------------------------------------------------------------------ 通知节流

  /// [throttle] = true 时按 400ms / 1% 节流；状态变化用 false 立即通知
  /// （否则「失败」要等 400ms 才变红，「重试」点了像没反应）。
  void _set(
    String id,
    UploadTask Function(UploadTask) mutate, {
    bool throttle = false,
  }) {
    final cur = _tasks[id];
    if (cur == null) return;
    final next = mutate(cur);
    _tasks[id] = next;
    if (!throttle) {
      _notifyNow();
      return;
    }
    final pct = (next.progress * 100).floor();
    final last = _lastPct[id] ?? -1;
    final byTime = DateTime.now().difference(_lastNotify) >= _notifyInterval;
    if (!byTime && pct - last < 1) return;
    _lastPct[id] = pct;
    _notifyNow();
  }

  void _notifyNow() {
    if (_disposed) return;
    _lastNotify = DateTime.now();
    notifyListeners();
  }

  static String _baseName(String path) {
    final i = path.lastIndexOf(RegExp(r'[\\/]'));
    return i >= 0 ? path.substring(i + 1) : path;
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
