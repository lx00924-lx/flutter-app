// #69 文件互传：分片上传 / 断点续传 / 流式下载 / Windows 自动接收。
//
// 服务端接口见 docs/file-transfer-api.md；所有请求都带身份头
// （x-user-id + x-client-session-id + x-device-type），与 MusicApiService 一致。
// 这里不碰聊天消息 / 模型：文件互传是独立收件箱，记录只存在服务器 file_transfers 表。
//
// 几个关键约束（改之前先看）：
// - 分片 PUT 的 body 必须是原始二进制（application/octet-stream），不是 JSON / base64。
// - 10GB 文件不能整份读进内存：上传按 chunkSize 流式读一片发一片；下载用流式写 `.part`。
// - 下载续传用 Range + 临时文件 `.part`，完成后改名；服务端 ETag 固定 `"ft-<id>-<size>"`。
// - 失败必须如实报失败，不要把取消 / 断网 / 校验不通过显示成成功。

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:hive/hive.dart';
import 'package:path_provider/path_provider.dart';

import '../config/app_config.dart';
import '../models/app_settings.dart';
import '../utils/http_client_helper.dart';
import 'sync_service.dart';

/// 单文件上限 10 GB（与服务端 FILE_TRANSFER_MAX_BYTES 一致；以列表接口返回为准）。
const int kFileTransferMaxBytes = 10737418240;

/// 默认分片大小 8 MiB（服务端写死；以 init / 列表接口返回的 chunkSize 为准）。
const int kFileTransferDefaultChunkSize = 8388608;

/// 分片上传并发数（需求：3 路）。
const int kFileTransferMaxConcurrentChunks = 3;

/// 下载并发数（与音乐下载一致，避免多路互相抢带宽）。
const int kFileTransferMaxConcurrentDownloads = 3;

/// 接收目录子目录名（Windows 在系统下载/文档目录下建它，Android 在公共 Download 下建它）。
const String kFileTransferReceiveSubdir = 'LxAI 文件互传';

/// 文件互传的本地设置箱（**只存本机**，不进 AppSettings / 不上云，避免被别的机器路径覆盖）。
const String kFileTransferLocalBoxName = 'file_transfer_local_box';

const String _kReceiveDirKey = 'receive_dir';
const String _kDownloadedIdsKey = 'downloaded_ids';
const String _kServerGoneIdsKey = 'expired_ids';
const int _kMaxRememberedDownloads = 1000;

// ============================================================================
// 纯函数（可单测）：分片规划 / Range 解析 / 文件名与路径安全 / 展示格式
// ============================================================================

/// 总片数：`ceil(size / chunkSize)`，序号 0 起。
int fileTransferTotalChunks(int size, int chunkSize) {
  if (size <= 0 || chunkSize <= 0) return 0;
  return (size + chunkSize - 1) ~/ chunkSize;
}

/// 第 [index] 片应有的字节数：除最后一片外都是 chunkSize，最后一片是余数。
int fileTransferChunkLength(
  int index,
  int totalChunks,
  int size,
  int chunkSize,
) {
  if (index < 0 || index >= totalChunks || totalChunks <= 0 || chunkSize <= 0) {
    return 0;
  }
  if (index < totalChunks - 1) return chunkSize;
  final last = size - (totalChunks - 1) * chunkSize;
  return last > 0 ? last : 0;
}

/// 由服务端返回的 receivedChunks 推出缺哪些片（按序号升序）。
List<int> fileTransferMissingChunks(int totalChunks, Iterable<int> received) {
  final got = received.where((i) => i >= 0 && i < totalChunks).toSet();
  return <int>[
    for (var i = 0; i < totalChunks; i++)
      if (!got.contains(i)) i,
  ];
}

/// 解析 `Content-Range: bytes start-end/total` 的 start；格式不对返回 null。
int? fileTransferContentRangeStart(String? header) {
  if (header == null) return null;
  final m = RegExp(r'bytes\s+(\d+)-\d+/(?:\d+|\*)').firstMatch(header.trim());
  return m == null ? null : int.tryParse(m.group(1)!);
}

/// 解析 `Content-Range: bytes start-end/total`（或 `bytes */total`）的 total。
int? fileTransferContentRangeTotal(String? header) {
  if (header == null) return null;
  final cr = header.trim();
  final slash = cr.lastIndexOf('/');
  if (slash < 0 || slash == cr.length - 1) return null;
  final raw = cr.substring(slash + 1).trim();
  if (raw == '*') return null;
  return int.tryParse(raw);
}

/// 服务端下载接口的 ETag（固定形状：`"ft-<id>-<size>"`）。
String fileTransferEtag(String id, int size) => '"ft-$id-$size"';

/// 本地保存文件名清洗（服务端已清洗过一次，这里按目标平台再兜一层）：
/// - 只取最后一段（`/`、`\` 都当分隔符），防路径穿越；
/// - Windows 禁用字符 `\ / : * ? " < > |` 与控制字符替换为 `_`；
/// - 去掉末尾的点与空格（Windows 会静默吃掉），保留扩展名限制长度。
String sanitizeFileTransferFileName(String raw, {int maxLength = 180}) {
  var name = raw.replaceAll('\\', '/');
  final slash = name.lastIndexOf('/');
  if (slash >= 0) name = name.substring(slash + 1);
  name = name.replaceAll(RegExp(r'[\x00-\x1f\x7f]'), '');
  name = name.replaceAll(RegExp(r'[<>:"/\\|?*]'), '_');
  name = name.trim();
  while (name.isNotEmpty && (name.endsWith('.') || name.endsWith(' '))) {
    name = name.substring(0, name.length - 1).trimRight();
  }
  if (name.isEmpty || name == '.' || name == '..') return '未命名文件';
  // Windows 保留设备名（CON / NUL / COM1…）会被系统当成设备而不是文件，前面加下划线。
  final stem = name.contains('.') ? name.substring(0, name.indexOf('.')) : name;
  if (RegExp(r'^(con|prn|aux|nul|com[1-9]|lpt[1-9])$', caseSensitive: false)
      .hasMatch(stem.trim())) {
    name = '_$name';
  }
  if (name.length > maxLength) {
    final dot = name.lastIndexOf('.');
    var ext = '';
    if (dot > 0 && name.length - dot <= 16) ext = name.substring(dot);
    var stemPart = name.substring(0, maxLength - ext.length);
    if (stemPart.isNotEmpty) {
      // 别把代理对劈成半个字符。
      final lastUnit = stemPart.codeUnitAt(stemPart.length - 1);
      if (lastUnit >= 0xD800 && lastUnit <= 0xDBFF) {
        stemPart = stemPart.substring(0, stemPart.length - 1);
      }
    }
    name = '$stemPart$ext';
    while (name.isNotEmpty && (name.endsWith('.') || name.endsWith(' '))) {
      name = name.substring(0, name.length - 1);
    }
    if (name.isEmpty) name = '未命名文件';
  }
  return name;
}

/// 同名文件不覆盖：`a.txt` → `a (2).txt` → `a (3).txt` …
String nextAvailableFilePath(String desiredPath, bool Function(String path) exists) {
  if (!exists(desiredPath)) return desiredPath;
  final sep = desiredPath.lastIndexOf(RegExp(r'[\\/]'));
  final dir = sep >= 0 ? desiredPath.substring(0, sep + 1) : '';
  final base = sep >= 0 ? desiredPath.substring(sep + 1) : desiredPath;
  final dot = base.lastIndexOf('.');
  final stem = dot > 0 ? base.substring(0, dot) : base;
  final ext = dot > 0 ? base.substring(dot) : '';
  for (var i = 2; i <= 999; i++) {
    final candidate = '$dir$stem ($i)$ext';
    if (!exists(candidate)) return candidate;
  }
  return '$dir$stem (${DateTime.now().millisecondsSinceEpoch})$ext';
}

/// 给人看的文件大小（B / KB / MB / GB）。
String formatFileTransferSize(int bytes) {
  final n = bytes < 0 ? 0 : bytes;
  if (n < 1024) return '$n B';
  final kb = n / 1024;
  if (kb < 1024) return '${kb.toStringAsFixed(kb >= 100 ? 0 : 1)} KB';
  final mb = kb / 1024;
  if (mb < 1024) return '${mb.toStringAsFixed(mb >= 100 ? 0 : 1)} MB';
  final gb = mb / 1024;
  return '${gb.toStringAsFixed(2)} GB';
}

/// 记录时间展示（本地时区 `yyyy-MM-dd HH:mm`）。
String formatFileTransferTime(int millis) {
  if (millis <= 0) return '';
  final d = DateTime.fromMillisecondsSinceEpoch(millis);
  String two(int v) => v.toString().padLeft(2, '0');
  return '${d.year}-${two(d.month)}-${two(d.day)} ${two(d.hour)}:${two(d.minute)}';
}

const Map<String, String> _kMimeByExtension = <String, String>{
  'jpg': 'image/jpeg',
  'jpeg': 'image/jpeg',
  'png': 'image/png',
  'gif': 'image/gif',
  'webp': 'image/webp',
  'bmp': 'image/bmp',
  'heic': 'image/heic',
  'svg': 'image/svg+xml',
  'mp4': 'video/mp4',
  'mkv': 'video/x-matroska',
  'mov': 'video/quicktime',
  'avi': 'video/x-msvideo',
  'webm': 'video/webm',
  'flv': 'video/x-flv',
  'wmv': 'video/x-ms-wmv',
  'mp3': 'audio/mpeg',
  'm4a': 'audio/mp4',
  'aac': 'audio/aac',
  'wav': 'audio/wav',
  'flac': 'audio/flac',
  'ogg': 'audio/ogg',
  'opus': 'audio/opus',
  'pdf': 'application/pdf',
  'txt': 'text/plain',
  'md': 'text/markdown',
  'csv': 'text/csv',
  'json': 'application/json',
  'xml': 'application/xml',
  'html': 'text/html',
  'htm': 'text/html',
  'doc': 'application/msword',
  'docx':
      'application/vnd.openxmlformats-officedocument.wordprocessingml.document',
  'xls': 'application/vnd.ms-excel',
  'xlsx':
      'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet',
  'ppt': 'application/vnd.ms-powerpoint',
  'pptx':
      'application/vnd.openxmlformats-officedocument.presentationml.presentation',
  'zip': 'application/zip',
  'rar': 'application/vnd.rar',
  '7z': 'application/x-7z-compressed',
  'tar': 'application/x-tar',
  'gz': 'application/gzip',
  'apk': 'application/vnd.android.package-archive',
  'exe': 'application/vnd.microsoft.portable-executable',
  'msi': 'application/x-msi',
  'iso': 'application/x-iso9660-image',
};

/// 按扩展名猜 MIME（服务端只用来回 Content-Type / 展示；未知回落 octet-stream）。
String guessFileTransferMime(String fileName) {
  final dot = fileName.lastIndexOf('.');
  if (dot < 0 || dot == fileName.length - 1) return 'application/octet-stream';
  final ext = fileName.substring(dot + 1).toLowerCase();
  return _kMimeByExtension[ext] ?? 'application/octet-stream';
}

/// 本机作为 `sourceDevice` 上报的设备名（≤64 字符，与 E2E 设备名同一套规则）。
String fileTransferSourceDeviceName() {
  try {
    if (Platform.isAndroid) {
      var host = '';
      try {
        host = Platform.localHostname.trim();
      } catch (_) {}
      if (host.isEmpty || host.toLowerCase() == 'localhost') return 'Android';
      if (host.length > 48) host = host.substring(0, 48);
      return 'Android-$host';
    }
    if (Platform.isIOS) return 'iOS';
    if (Platform.isWindows) {
      var host = '';
      try {
        host = Platform.localHostname.trim();
      } catch (_) {}
      if (host.length > 48) host = host.substring(0, 48);
      return host.isEmpty ? 'Windows' : 'Windows-$host';
    }
    if (Platform.isMacOS) return 'macOS';
    if (Platform.isLinux) return 'Linux';
  } catch (_) {}
  return 'LxAI 设备';
}

/// 这条记录是不是「别的设备发来的」（Windows 自动接收只看这种）。
bool isFileTransferFromOtherDevice(
  FileTransferRecord record,
  String mySourceDevice,
) {
  final src = record.sourceDevice?.trim() ?? '';
  if (src.isEmpty) return true;
  return src != mySourceDevice;
}

/// Windows 自动接收的判定（纯函数，便于单测）：
/// ready + 别的设备发的 + 没下载过 + 没有下载任务 + 本次会话没试过。
bool shouldAutoReceiveFileTransfer({
  required FileTransferRecord record,
  required String mySourceDevice,
  required bool alreadyDownloaded,
  required bool hasDownloadTask,
  required bool attemptedThisSession,
}) {
  if (!record.isReady) return false;
  if (!isFileTransferFromOtherDevice(record, mySourceDevice)) return false;
  if (alreadyDownloaded) return false;
  if (hasDownloadTask) return false;
  if (attemptedThisSession) return false;
  return true;
}

/// 探测目录可写；可写返回 null，否则返回给人看的原因。
Future<String?> probeFileTransferDirWritable(String dirPath) async {
  try {
    final dir = Directory(dirPath);
    if (!await dir.exists()) await dir.create(recursive: true);
    final probe = File(
      '$dirPath${Platform.pathSeparator}.lxai_write_probe_'
      '${DateTime.now().microsecondsSinceEpoch}.tmp',
    );
    await probe.writeAsString('ok', flush: true);
    await probe.delete();
    return null;
  } on FileSystemException catch (e) {
    final osMsg = e.osError?.message ?? '';
    final msg = e.message.isNotEmpty ? e.message : osMsg;
    return msg.isNotEmpty ? msg : e.toString();
  } catch (e) {
    return e.toString();
  }
}

/// 默认接收目录：
/// - Windows：系统「下载」目录（Known Folder，跟随系统重定向）下的 `LxAI 文件互传`；
///   取不到下载目录时退回系统「文档」目录。
/// - Android：公共 `/storage/emulated/0/Download/LxAI 文件互传`（不存在则退 App 外部目录）。
/// - 其它平台：系统下载 / 文档目录。
Future<String> resolveDefaultFileTransferReceiveDir() async {
  const sub = kFileTransferReceiveSubdir;
  if (!kIsWeb && Platform.isWindows) {
    try {
      final downloads = await getDownloadsDirectory();
      if (downloads != null && downloads.path.trim().isNotEmpty) {
        return '${downloads.path}${Platform.pathSeparator}$sub';
      }
    } catch (e) {
      debugPrint('[FileTransfer] 取系统下载目录失败，尝试文档目录: $e');
    }
    try {
      final docs = await getApplicationDocumentsDirectory();
      return '${docs.path}${Platform.pathSeparator}$sub';
    } catch (e) {
      debugPrint('[FileTransfer] 取系统文档目录失败: $e');
    }
  }
  if (!kIsWeb && Platform.isAndroid) {
    const publicDownload = '/storage/emulated/0/Download';
    try {
      if (await Directory(publicDownload).exists()) {
        return '$publicDownload/$sub';
      }
    } catch (_) {}
    try {
      final ext = await getExternalStorageDirectory();
      if (ext != null && ext.path.trim().isNotEmpty) {
        return '${ext.path}/$sub';
      }
    } catch (e) {
      debugPrint('[FileTransfer] 取 Android 外部目录失败: $e');
    }
  }
  try {
    final downloads = await getDownloadsDirectory();
    if (downloads != null && downloads.path.trim().isNotEmpty) {
      return '${downloads.path}${Platform.pathSeparator}$sub';
    }
  } catch (_) {}
  try {
    final docs = await getApplicationDocumentsDirectory();
    return '${docs.path}${Platform.pathSeparator}$sub';
  } catch (_) {}
  return sub;
}

// ============================================================================
// 数据模型
// ============================================================================

/// 服务端的一条文件互传记录（`status`: uploading | ready）。
@immutable
class FileTransferRecord {
  const FileTransferRecord({
    required this.id,
    required this.fileName,
    required this.size,
    required this.mime,
    required this.status,
    this.sha256,
    this.sourceDevice,
    required this.createdAt,
    this.uploadedAt,
    this.downloadUrl,
    this.expiresAt,
  });

  final String id;
  final String fileName;
  final int size;
  final String mime;
  final String status;
  final String? sha256;
  final String? sourceDevice;
  final int createdAt;
  final int? uploadedAt;
  final String? downloadUrl;

  /// 过期时间（毫秒时间戳）；null = 永久有效（服务端保留天数配成 0）。
  final int? expiresAt;

  bool get isReady => status == 'ready';

  factory FileTransferRecord.fromJson(Map<String, dynamic> json) {
    final src = json['sourceDevice']?.toString().trim() ?? '';
    final dl = json['downloadUrl']?.toString().trim() ?? '';
    return FileTransferRecord(
      id: json['id']?.toString() ?? '',
      fileName: json['fileName']?.toString() ?? '',
      size: (json['size'] as num?)?.toInt() ?? 0,
      mime: json['mime']?.toString() ?? 'application/octet-stream',
      status: json['status']?.toString() ?? 'uploading',
      sha256: json['sha256']?.toString(),
      sourceDevice: src.isEmpty ? null : src,
      createdAt: (json['createdAt'] as num?)?.toInt() ?? 0,
      uploadedAt: (json['uploadedAt'] as num?)?.toInt(),
      downloadUrl: dl.isEmpty ? null : dl,
      expiresAt: (json['expiresAt'] as num?)?.toInt(),
    );
  }
}

/// 列表接口的一页。
@immutable
class FileTransferListPage {
  const FileTransferListPage({
    required this.transfers,
    required this.hasMore,
    required this.nextBefore,
    required this.retentionDays,
    required this.maxFileSize,
    required this.chunkSize,
  });

  final List<FileTransferRecord> transfers;
  final bool hasMore;
  final String? nextBefore;
  final int retentionDays;
  final int maxFileSize;
  final int chunkSize;
}

/// init 接口返回。
@immutable
class FileTransferUploadInit {
  const FileTransferUploadInit({
    required this.uploadId,
    required this.transferId,
    required this.chunkSize,
    required this.totalChunks,
    required this.fileName,
    required this.size,
    required this.mime,
  });

  final String uploadId;
  final String transferId;
  final int chunkSize;
  final int totalChunks;
  final String fileName;
  final int size;
  final String mime;
}

/// 上传状态接口返回（断点续传依据）。
@immutable
class FileTransferUploadStatus {
  const FileTransferUploadStatus({
    required this.uploadId,
    required this.status,
    required this.chunkSize,
    required this.totalChunks,
    required this.size,
    required this.fileName,
    required this.receivedChunks,
    required this.missingChunks,
    required this.corruptChunks,
    required this.receivedBytes,
  });

  final String uploadId;
  final String status;
  final int chunkSize;
  final int totalChunks;
  final int size;
  final String fileName;
  final List<int> receivedChunks;
  final List<int> missingChunks;
  final List<int> corruptChunks;
  final int receivedBytes;
}

/// 上传任务状态机。
enum FileTransferUploadState { hashing, queued, uploading, completing, done, failed }

/// 上传任务快照（不可变，界面按引用比较）。
@immutable
class FileTransferUploadTask {
  const FileTransferUploadTask({
    required this.taskId,
    required this.localPath,
    required this.fileName,
    required this.size,
    required this.state,
    this.sentBytes = 0,
    this.uploadId,
    this.error,
  });

  final String taskId;
  final String localPath;
  final String fileName;
  final int size;
  final FileTransferUploadState state;
  final int sentBytes;
  final String? uploadId;
  final String? error;

  double get progress =>
      size > 0 ? (sentBytes / size).clamp(0.0, 1.0).toDouble() : 0.0;

  bool get isActive =>
      state == FileTransferUploadState.hashing ||
      state == FileTransferUploadState.queued ||
      state == FileTransferUploadState.uploading ||
      state == FileTransferUploadState.completing;

  FileTransferUploadTask copyWith({
    FileTransferUploadState? state,
    int? sentBytes,
    String? uploadId,
    bool clearUploadId = false,
    String? error,
    bool clearError = false,
  }) {
    return FileTransferUploadTask(
      taskId: taskId,
      localPath: localPath,
      fileName: fileName,
      size: size,
      state: state ?? this.state,
      sentBytes: sentBytes ?? this.sentBytes,
      uploadId: clearUploadId ? null : (uploadId ?? this.uploadId),
      error: clearError ? null : (error ?? this.error),
    );
  }
}

/// 下载任务状态机。
enum FileTransferDownloadState { queued, downloading, done, failed }

/// 下载任务快照。
@immutable
class FileTransferDownloadTask {
  const FileTransferDownloadTask({
    required this.transferId,
    required this.fileName,
    required this.total,
    required this.state,
    this.received = 0,
    this.destPath,
    this.error,
    this.auto = false,
  });

  final String transferId;
  final String fileName;
  final int total;
  final FileTransferDownloadState state;
  final int received;
  final String? destPath;
  final String? error;

  /// 是否是 Windows 自动接收触发的（仅用于展示 / 日志）。
  final bool auto;

  double get progress =>
      total > 0 ? (received / total).clamp(0.0, 1.0).toDouble() : 0.0;

  bool get isActive =>
      state == FileTransferDownloadState.queued ||
      state == FileTransferDownloadState.downloading;

  FileTransferDownloadTask copyWith({
    FileTransferDownloadState? state,
    int? received,
    int? total,
    String? destPath,
    String? error,
    bool clearError = false,
  }) {
    return FileTransferDownloadTask(
      transferId: transferId,
      fileName: fileName,
      total: total ?? this.total,
      state: state ?? this.state,
      received: received ?? this.received,
      destPath: destPath ?? this.destPath,
      error: clearError ? null : (error ?? this.error),
      auto: auto,
    );
  }
}

/// 服务端 / 网络错误（message 已经是给人看的中文）。
class FileTransferApiException implements Exception {
  FileTransferApiException(
    this.message, {
    this.code,
    this.statusCode,
    this.data,
  });

  final String message;
  final String? code;
  final int? statusCode;
  final dynamic data;

  @override
  String toString() => message;
}

// ============================================================================
// 内部任务上下文
// ============================================================================

class _UploadJob {
  _UploadJob({
    required this.taskId,
    required this.localPath,
    required this.fileName,
    required this.size,
    required this.userId,
    required this.clientSessionId,
  });

  final String taskId;
  final String localPath;
  final String fileName;
  final int size;
  final String userId;
  final String clientSessionId;

  String? uploadId;
  String? sha256;
  int chunkSize = kFileTransferDefaultChunkSize;
  int totalChunks = 0;
  final Set<int> completedChunks = <int>{};
  final Map<int, int> inflightSent = <int, int>{};

  CancelToken? runToken;
  bool cancelRequested = false;
  bool running = false;
  Completer<void>? finished;
}

class _DownloadJob {
  _DownloadJob({
    required this.record,
    required this.targetDir,
    required this.userId,
    required this.clientSessionId,
    required this.auto,
  });

  final FileTransferRecord record;
  final String targetDir;
  final String userId;
  final String clientSessionId;
  final bool auto;

  String? destPath;
  CancelToken? runToken;
  bool cancelRequested = false;
  bool running = false;
  Completer<void>? finished;
}

class _UploadCancelled implements Exception {
  const _UploadCancelled();
}

class _DownloadCancelled implements Exception {
  const _DownloadCancelled();
}

/// 让下载循环从 0 重来（.part 已清掉 / 续传位置失效）。
class _RestartDownload implements Exception {
  const _RestartDownload();
}

class _DownloadFailure implements Exception {
  _DownloadFailure(this.message, {this.retryable = false});
  final String message;
  final bool retryable;
  @override
  String toString() => message;
}

class _SingleDigestSink implements Sink<Digest> {
  Digest? value;
  @override
  void add(Digest data) {
    value = data;
  }

  @override
  void close() {}
}

// ============================================================================
// FileTransferService
// ============================================================================

/// 文件互传客户端：列表、分片上传（断点续传）、流式下载（Range 续传）、删除、Windows 自动接收。
///
/// 用法：页面用 `AnimatedBuilder(animation: FileTransferService.instance, ...)` 监听；
/// 凭据（userId / clientSessionId）由调用方传入（与 MusicApiService 一样，不在服务里读设置）。
class FileTransferService extends ChangeNotifier {
  FileTransferService({
    Dio? dio,
    String? baseUrl,
    bool? autoReceiveEnabled,
    Future<String> Function()? receiveDirResolver,
  })  : _dio = dio ?? _createDio(),
        _baseUrlOverride = baseUrl,
        _autoReceiveEnabled = autoReceiveEnabled ??
            (!kIsWeb && Platform.isWindows),
        _receiveDirResolver = receiveDirResolver;

  static final FileTransferService instance = FileTransferService();

  final Dio _dio;
  final String? _baseUrlOverride;
  final bool _autoReceiveEnabled;
  final Future<String> Function()? _receiveDirResolver;

  static Dio _createDio() {
    final dio = Dio(
      BaseOptions(
        connectTimeout: const Duration(seconds: 30),
        sendTimeout: const Duration(hours: 1),
        receiveTimeout: const Duration(minutes: 30),
      ),
    );
    HttpClientHelper.configureProxy(dio);
    return dio;
  }

  static const Duration _notifyInterval = Duration(milliseconds: 400);

  bool _disposed = false;
  DateTime _lastNotify = DateTime.fromMillisecondsSinceEpoch(0);

  // ---- 列表状态 ----
  List<FileTransferRecord> _records = <FileTransferRecord>[];
  bool _loading = false;
  bool _loadingMore = false;
  String? _listError;
  bool _hasMore = false;
  String? _nextBefore;
  int _retentionDays = 90;
  int _maxFileSize = kFileTransferMaxBytes;
  int _chunkSize = kFileTransferDefaultChunkSize;
  bool _refreshing = false;
  bool _refreshQueued = false;
  String _lastUserId = '';
  String _lastClientSessionId = '';

  // ---- 上传状态 ----
  final List<String> _uploadOrder = <String>[];
  final Map<String, FileTransferUploadTask> _uploadTasks =
      <String, FileTransferUploadTask>{};
  final Map<String, _UploadJob> _uploadJobs = <String, _UploadJob>{};
  final Map<String, int> _lastUploadPct = <String, int>{};
  int _uploadSeq = 0;

  // ---- 下载状态 ----
  final Map<String, FileTransferDownloadTask> _downloadTasks =
      <String, FileTransferDownloadTask>{};
  final Map<String, _DownloadJob> _downloadJobs = <String, _DownloadJob>{};
  final Map<String, int> _lastDownloadPct = <String, int>{};
  final List<String> _downloadQueue = <String>[];
  final Map<String, CancelToken> _runningDownloads = <String, CancelToken>{};

  // ---- 自动接收 / 本地设置 ----
  String? _autoReceiveError;
  final Set<String> _autoAttemptedIds = <String>{};
  final Set<String> _downloadedIds = <String>{};
  bool _downloadedIdsLoaded = false;
  final Set<String> _serverGoneIds = <String>{};
  bool _serverGoneIdsLoaded = false;
  Future<void>? _serverGoneIdsLoading;
  String? _customReceiveDir;
  Box? _localBox;
  bool _localBoxTried = false;

  /// 上传完成（服务端已 ready）后回调，供接入层生成文件消息并同步到聊天链路。
  ///
  /// 参数：`(record, userId, clientSessionId)`；由 SettingsProvider 在启动时挂上。
  Future<void> Function(
    FileTransferRecord record,
    String userId,
    String clientSessionId,
  )? onUploadCompleted;

  // ================================================================ 只读查询

  List<FileTransferRecord> get records =>
      List<FileTransferRecord>.unmodifiable(_records);
  bool get loading => _loading;
  bool get loadingMore => _loadingMore;
  String? get listError => _listError;
  bool get hasMore => _hasMore;
  int get retentionDays => _retentionDays;
  int get maxFileSize => _maxFileSize;
  int get chunkSize => _chunkSize;
  bool get autoReceiveSupported => _autoReceiveEnabled;

  /// Windows 自动接收失败时的明确提示（如接收目录不可写）；null = 正常。
  String? get autoReceiveError => _autoReceiveError;

  List<FileTransferUploadTask> get uploadTasks => _uploadOrder
      .map((id) => _uploadTasks[id])
      .whereType<FileTransferUploadTask>()
      .toList(growable: false);

  List<FileTransferDownloadTask> get downloadTasks =>
      List<FileTransferDownloadTask>.unmodifiable(_downloadTasks.values);

  FileTransferDownloadTask? downloadTaskOf(String transferId) =>
      _downloadTasks[transferId];

  FileTransferUploadTask? uploadTaskOf(String taskId) => _uploadTasks[taskId];

  /// 本机是否已下载过这条 transfer（下载任务 done 或已下载 ID 持久化记录里有它）。
  bool isTransferDownloaded(String transferId) {
    if (_downloadedIds.contains(transferId)) return true;
    return _downloadTasks[transferId]?.state == FileTransferDownloadState.done;
  }

  /// 服务端已明确表示这条记录/文件不存在（下载 404/410 或记录已被删）。
  bool isTransferExpiredOnServer(String transferId) =>
      _serverGoneIds.contains(transferId);

  /// 一次性加载本机持久化状态（已下载 ID + 服务端已不存在 ID）。
  Future<void> ensureLocalStateLoaded() async {
    await Future.wait<void>([
      _loadDownloadedIds(),
      _loadServerGoneIds(),
    ]);
  }

  /// 外部写入文件互传消息后通知界面刷新（消息本体在 StorageService 里）。
  void notifyLocalChanged() => _notifyNow();

  // ================================================================ 列表 / 删除

  /// 拉取列表（第一页）。失败保留旧列表并设置 [listError]；成功后触发 Windows 自动接收。
  Future<void> refreshList({
    required String userId,
    required String clientSessionId,
  }) async {
    final u = userId.trim();
    final s = clientSessionId.trim();
    if (u.isEmpty || s.isEmpty || u == 'guest') return;
    _lastUserId = u;
    _lastClientSessionId = s;
    if (_refreshing) {
      _refreshQueued = true;
      return;
    }
    _refreshing = true;
    _loading = true;
    _notifyNow();
    try {
      do {
        _refreshQueued = false;
        try {
          final page = await fetchTransfers(
            userId: u,
            clientSessionId: s,
            limit: 50,
          );
          if (_lastUserId != u || _lastClientSessionId != s) return;
          _applyFirstPage(page);
          _listError = null;
          _hasMore = page.hasMore;
          _nextBefore = page.nextBefore;
          _retentionDays = page.retentionDays > 0 ? page.retentionDays : 90;
          _maxFileSize =
              page.maxFileSize > 0 ? page.maxFileSize : kFileTransferMaxBytes;
          _chunkSize =
              page.chunkSize > 0 ? page.chunkSize : kFileTransferDefaultChunkSize;
        } catch (e) {
          _listError = _describeError(e, action: '读取文件互传列表');
        }
        _notifyNow();
        if (_listError == null && _autoReceiveEnabled) {
          await _maybeAutoReceive();
        }
      } while (_refreshQueued && !_disposed);
    } finally {
      _refreshing = false;
      _loading = false;
      _notifyNow();
    }
  }

  /// 加载下一页（`before` 游标由服务端给，不自己拼）。
  Future<void> loadMore() async {
    if (_loadingMore || !_hasMore) return;
    final before = _nextBefore;
    final u = _lastUserId;
    final s = _lastClientSessionId;
    if (before == null || before.isEmpty || u.isEmpty || s.isEmpty) return;
    _loadingMore = true;
    _notifyNow();
    try {
      final page = await fetchTransfers(
        userId: u,
        clientSessionId: s,
        limit: 50,
        before: before,
      );
      final seen = _records.map((r) => r.id).toSet();
      _records = <FileTransferRecord>[
        ..._records,
        ...page.transfers.where((r) => !seen.contains(r.id)),
      ];
      _hasMore = page.hasMore;
      _nextBefore = page.nextBefore;
      _listError = null;
    } catch (e) {
      _listError = _describeError(e, action: '加载更多');
    } finally {
      _loadingMore = false;
      _notifyNow();
    }
  }

  void _applyFirstPage(FileTransferListPage page) {
    _records = List<FileTransferRecord>.from(page.transfers);
    // 本地上传任务如果服务端已经是 ready（比如 complete 响应丢了），任务收尾、记录留在列表里。
    for (final taskId in _uploadTasks.keys.toList()) {
      final task = _uploadTasks[taskId];
      final uploadId = task?.uploadId;
      if (task == null || uploadId == null) continue;
      final job = _uploadJobs[taskId];
      if (job != null && job.running) continue;
      final idx = _records.indexWhere((r) => r.id == uploadId);
      if (idx >= 0 && _records[idx].isReady) {
        _uploadTasks.remove(taskId);
        _uploadJobs.remove(taskId);
        _uploadOrder.remove(taskId);
        _lastUploadPct.remove(taskId);
        if (job != null) {
          _fireUploadCompleted(_records[idx], job);
        }
      }
    }
  }

  /// 推送通道收到 `file_transfers_updated` 时调用：按文档重新拉列表即可。
  Future<void> handleBroadcastEvent(
    Map<String, dynamic> data, {
    required String userId,
    required String clientSessionId,
  }) async {
    debugPrint(
      '[FileTransfer] 收到广播 action=${data['action'] ?? ''} '
      'transferId=${data['transferId'] ?? ''}',
    );
    await refreshList(userId: userId, clientSessionId: clientSessionId);
  }

  /// 删除一条记录（服务端同步删物理文件）。
  Future<void> deleteRecord({
    required String userId,
    required String clientSessionId,
    required String id,
  }) async {
    try {
      await _dio.delete<Map<String, dynamic>>(
        '$_base/api/files/transfers/$id',
        options: Options(headers: _identityHeaders(userId, clientSessionId)),
      );
    } on DioException catch (e) {
      final mapped = _translateDioError(e, action: '删除');
      // 404 NOT_FOUND = 服务器上本来就没有这条。对「删除」来说目标状态已达成，算成功；
      // 但路由不存在（中继版本旧）也会 404，所以必须同时认 code == NOT_FOUND。
      if (mapped.statusCode == 404 && mapped.code == 'NOT_FOUND') {
        _markTransferServerGone(id);
        _removeRecordLocally(id);
        return;
      }
      throw mapped;
    }
    _markTransferServerGone(id);
    _removeRecordLocally(id);
  }

  void _removeRecordLocally(String id) {
    _records = _records.where((r) => r.id != id).toList(growable: false);
    final task = _downloadTasks[id];
    if (task != null && task.isActive) {
      unawaited(cancelDownload(id));
    }
    _notifyNow();
  }

  // ================================================================ 上传

  /// 把本地文件加入上传队列，返回入队条数。读不到 / 空文件 / 超 10GB 也会入列并直接标失败。
  int enqueueUploads({
    required List<String> paths,
    List<String>? fileNames,
    required String userId,
    required String clientSessionId,
  }) {
    if (_disposed) return 0;
    var n = 0;
    for (var i = 0; i < paths.length; i++) {
      final override =
          fileNames != null && i < fileNames.length ? fileNames[i].trim() : '';
      _enqueueOneUpload(
        paths[i],
        override.isEmpty ? _baseName(paths[i]) : override,
        userId.trim(),
        clientSessionId.trim(),
      );
      n++;
    }
    return n;
  }

  void _enqueueOneUpload(
    String path,
    String fileName,
    String userId,
    String clientSessionId,
  ) {
    final taskId = '${DateTime.now().microsecondsSinceEpoch}_${_uploadSeq++}';
    var size = 0;
    var exists = false;
    try {
      final f = File(path);
      exists = path.isNotEmpty && f.existsSync();
      if (exists) size = f.lengthSync();
    } catch (e) {
      debugPrint('[FileTransfer] 读文件大小失败 $path: $e');
    }
    final job = _UploadJob(
      taskId: taskId,
      localPath: path,
      fileName: fileName,
      size: size,
      userId: userId,
      clientSessionId: clientSessionId,
    );
    _uploadJobs[taskId] = job;
    _uploadOrder.add(taskId);
    if (!exists) {
      _uploadTasks[taskId] = FileTransferUploadTask(
        taskId: taskId,
        localPath: path,
        fileName: fileName,
        size: size,
        state: FileTransferUploadState.failed,
        error: '本地文件不存在或读不到',
      );
    } else if (size <= 0) {
      _uploadTasks[taskId] = FileTransferUploadTask(
        taskId: taskId,
        localPath: path,
        fileName: fileName,
        size: size,
        state: FileTransferUploadState.failed,
        error: '文件是空的（0 字节），不能发送',
      );
    } else if (size > _maxFileSize) {
      _uploadTasks[taskId] = FileTransferUploadTask(
        taskId: taskId,
        localPath: path,
        fileName: fileName,
        size: size,
        state: FileTransferUploadState.failed,
        error: '文件超过 ${formatFileTransferSize(_maxFileSize)} 上限'
            '（${formatFileTransferSize(size)}），不能发送',
      );
    } else {
      _uploadTasks[taskId] = FileTransferUploadTask(
        taskId: taskId,
        localPath: path,
        fileName: fileName,
        size: size,
        state: FileTransferUploadState.queued,
      );
      unawaited(_runUpload(job));
    }
    _notifyNow();
  }

  /// 失败的上传任务重试：沿用 uploadId，先 GET 状态拿 missingChunks 只补缺片。
  void retryUpload(String taskId) {
    final job = _uploadJobs[taskId];
    final task = _uploadTasks[taskId];
    if (job == null || task == null) return;
    if (task.state != FileTransferUploadState.failed) return;
    if (job.running) return;
    job.cancelRequested = false;
    _uploadTasks[taskId] = task.copyWith(
      state: FileTransferUploadState.queued,
      clearError: true,
    );
    _lastUploadPct.remove(taskId);
    _notifyNow();
    unawaited(_runUpload(job));
  }

  /// 取消上传：中断在途分片，并尽力删掉服务器上的临时上传记录（清掉临时分片）。
  void cancelUpload(String taskId) {
    final job = _uploadJobs.remove(taskId);
    _uploadTasks.remove(taskId);
    _uploadOrder.remove(taskId);
    _lastUploadPct.remove(taskId);
    if (job != null) {
      job.cancelRequested = true;
      job.runToken?.cancel('用户取消上传');
      unawaited(_cleanupCancelledUpload(job));
    }
    _notifyNow();
  }

  Future<void> _cleanupCancelledUpload(_UploadJob job) async {
    final finished = job.finished;
    if (finished != null) {
      try {
        await finished.future.timeout(
          const Duration(seconds: 3),
          onTimeout: () {},
        );
      } catch (_) {}
    }
    final uploadId = job.uploadId;
    if (uploadId == null || uploadId.isEmpty) return;
    try {
      await _dio.delete<Map<String, dynamic>>(
        '$_base/api/files/transfers/$uploadId',
        options: Options(
          headers: _identityHeaders(job.userId, job.clientSessionId),
        ),
      );
      _removeRecordLocally(uploadId);
    } catch (e) {
      // 清理失败不算致命（服务端 7 天后会作废未完成上传），但留日志。
      debugPrint('[FileTransfer] 取消上传后清理服务器临时记录失败: $e');
    }
  }

  /// 移除失败/已取消的上传任务（只从本机列表移除；服务器记录到列表里单独删）。
  void removeUploadTask(String taskId) {
    final job = _uploadJobs.remove(taskId);
    _uploadTasks.remove(taskId);
    _uploadOrder.remove(taskId);
    _lastUploadPct.remove(taskId);
    if (job != null && job.running) {
      job.cancelRequested = true;
      job.runToken?.cancel('移除任务');
    }
    _notifyNow();
    if (job != null && job.uploadId != null) {
      // 移除本地失败任务后，让服务器上的 uploading 记录重新回到列表（可单独删）。
      unawaited(refreshList(
        userId: job.userId,
        clientSessionId: job.clientSessionId,
      ));
    }
  }

  Future<void> _runUpload(_UploadJob job) async {
    if (_disposed) return;
    if (job.running) return;
    final taskId = job.taskId;
    final token = CancelToken();
    job.runToken = token;
    job.running = true;
    job.finished = Completer<void>();
    try {
      // 每次运行前重新核对本地文件（可能被删 / 被改大小）。
      final file = File(job.localPath);
      if (!await file.exists()) {
        throw FileTransferApiException('本地文件不存在或读不到');
      }
      final actualSize = await file.length();
      if (job.size <= 0) {
        throw FileTransferApiException('文件是空的（0 字节），不能发送');
      }
      if (job.size > _maxFileSize) {
        throw FileTransferApiException(
          '文件超过 ${formatFileTransferSize(_maxFileSize)} 上限，不能发送',
        );
      }
      if (actualSize != job.size) {
        throw FileTransferApiException(
          '本地文件大小已变化（原 ${formatFileTransferSize(job.size)} → '
          '现 ${formatFileTransferSize(actualSize)}），请重新选择文件发送',
        );
      }

      // 1) sha256（只算一次；init 时带上，complete 时服务端校验）
      if (job.sha256 == null) {
        _setUpload(
          taskId,
          (t) => t.copyWith(
            state: FileTransferUploadState.hashing,
            sentBytes: 0,
            clearError: true,
          ),
        );
        job.sha256 = await _computeSha256(job, token, (hashed) {
          _setUpload(
            taskId,
            (t) => t.copyWith(
              state: FileTransferUploadState.hashing,
              sentBytes: hashed,
            ),
            throttle: true,
          );
        });
      }
      _throwIfUploadCancelled(job, token);

      // 2) 新上传先 init 拿 uploadId / chunkSize / totalChunks
      if (job.uploadId == null) {
        _setUpload(
          taskId,
          (t) => t.copyWith(
            state: FileTransferUploadState.queued,
            clearError: true,
          ),
        );
        final init = await _apiInitUpload(job);
        job.uploadId = init.uploadId;
        job.chunkSize = init.chunkSize > 0
            ? init.chunkSize
            : kFileTransferDefaultChunkSize;
        job.totalChunks = init.totalChunks > 0
            ? init.totalChunks
            : fileTransferTotalChunks(job.size, job.chunkSize);
        _setUpload(taskId, (t) => t.copyWith(uploadId: init.uploadId));
      }
      _throwIfUploadCancelled(job, token);

      // 3) 断点续传：先 GET 状态拿 receivedChunks / missingChunks
      _setUpload(
        taskId,
        (t) => t.copyWith(
          state: FileTransferUploadState.uploading,
          clearError: true,
        ),
      );
      final status = await _apiGetUploadStatus(job);
      _throwIfUploadCancelled(job, token);
      if (status.status == 'ready') {
        _finishUploadWithoutTransfer(taskId, job);
        return;
      }
      if (status.chunkSize > 0) job.chunkSize = status.chunkSize;
      if (status.totalChunks > 0) job.totalChunks = status.totalChunks;
      if (job.totalChunks <= 0) {
        job.totalChunks = fileTransferTotalChunks(job.size, job.chunkSize);
      }
      job.completedChunks
        ..clear()
        ..addAll(status.receivedChunks.where((i) => i >= 0 && i < job.totalChunks));
      job.inflightSent.clear();
      final missing = status.missingChunks.isNotEmpty
          ? status.missingChunks
          : fileTransferMissingChunks(job.totalChunks, status.receivedChunks);
      final initialSent = _bytesOfChunks(
        job.completedChunks,
        job.totalChunks,
        job.size,
        job.chunkSize,
      );
      _setUpload(
        taskId,
        (t) => t.copyWith(
          state: FileTransferUploadState.uploading,
          sentBytes: initialSent,
        ),
      );

      // 4) 并发 3 路上传缺片（原始二进制）
      await _uploadChunkSet(job, missing, token, taskId);
      _throwIfUploadCancelled(job, token);

      // 5) complete（合并 + sha256 校验）
      final record = await _completeUploadWithRecovery(job, token, taskId);
      _finishUploadDone(taskId, job, record);
    } on _UploadCancelled {
      // cancelUpload 已把任务移除，这里静默收尾。
    } catch (e) {
      if (job.cancelRequested) return;
      final msg = _describeError(e, action: '上传');
      var clearUploadId = false;
      if (e is FileTransferApiException && e.code == 'UPLOAD_NOT_FOUND') {
        // 服务器上的上传记录没了（过期/被删）：下次重试从头 init。
        job.uploadId = null;
        job.completedChunks.clear();
        job.inflightSent.clear();
        clearUploadId = true;
      }
      _setUpload(
        taskId,
        (t) => t.copyWith(
          state: FileTransferUploadState.failed,
          error: msg,
          clearUploadId: clearUploadId,
        ),
      );
      debugPrint('[FileTransfer] 上传失败 ${job.fileName}: $msg');
    } finally {
      job.running = false;
      if (identical(job.runToken, token)) job.runToken = null;
      final f = job.finished;
      if (f != null && !f.isCompleted) f.complete();
    }
  }

  void _finishUploadWithoutTransfer(String taskId, _UploadJob job) {
    // 服务端说已经 ready（比如上次 complete 成功但响应丢了）。
    _uploadTasks.remove(taskId);
    _uploadJobs.remove(taskId);
    _uploadOrder.remove(taskId);
    _lastUploadPct.remove(taskId);
    _notifyNow();
    unawaited(_recoverReadyUpload(job));
  }

  Future<void> _recoverReadyUpload(_UploadJob job) async {
    final uploadId = job.uploadId;
    if (uploadId == null || uploadId.isEmpty) return;
    await refreshList(
      userId: job.userId,
      clientSessionId: job.clientSessionId,
    );
    FileTransferRecord? record;
    for (final r in _records) {
      if (r.id == uploadId) {
        record = r;
        break;
      }
    }
    if (record != null && record.isReady) {
      _fireUploadCompleted(record, job);
    }
  }

  void _finishUploadDone(
    String taskId,
    _UploadJob job,
    FileTransferRecord record,
  ) {
    if (_uploadTasks.containsKey(taskId)) {
      _uploadTasks.remove(taskId);
      _uploadJobs.remove(taskId);
      _uploadOrder.remove(taskId);
      _lastUploadPct.remove(taskId);
    }
    _upsertRecord(record);
    _notifyNow();
    debugPrint(
      '[FileTransfer] 上传完成 ${record.fileName}（${record.size} 字节）id=${record.id}',
    );
    _fireUploadCompleted(record, job);
  }

  void _fireUploadCompleted(FileTransferRecord record, _UploadJob job) {
    final cb = onUploadCompleted;
    if (cb == null) return;
    unawaited(Future<void>.sync(
      () => cb(record, job.userId, job.clientSessionId),
    ).catchError((Object e) {
      // 回调失败不能把已经上传成功的任务倒算成失败；消息没落下来由下次重试/刷新兜底。
      debugPrint('[FileTransfer] onUploadCompleted 回调失败: $e');
    }));
  }

  void _upsertRecord(FileTransferRecord record) {
    final idx = _records.indexWhere((r) => r.id == record.id);
    if (idx >= 0) {
      final next = List<FileTransferRecord>.from(_records);
      next[idx] = record;
      _records = next;
    } else {
      _records = <FileTransferRecord>[record, ..._records];
    }
  }

  Future<void> _uploadChunkSet(
    _UploadJob job,
    List<int> indices,
    CancelToken token,
    String taskId,
  ) async {
    if (indices.isEmpty) return;
    final queue = List<int>.from(indices);
    Object? firstError;
    var stop = false;
    Future<void> worker() async {
      while (true) {
        if (stop || job.cancelRequested || token.isCancelled) return;
        if (queue.isEmpty) return;
        final index = queue.removeAt(0);
        try {
          await _uploadSingleChunk(job, index, token, taskId);
        } catch (e) {
          if (firstError == null) firstError = e;
          stop = true;
          if (!token.isCancelled) token.cancel('upload aborted');
          return;
        }
      }
    }

    final workerCount = indices.length < kFileTransferMaxConcurrentChunks
        ? indices.length
        : kFileTransferMaxConcurrentChunks;
    final workers = <Future<void>>[];
    for (var i = 0; i < workerCount; i++) {
      workers.add(worker());
    }
    await Future.wait(workers);
    if (job.cancelRequested) throw const _UploadCancelled();
    if (firstError != null) {
      if (firstError is DioException && CancelToken.isCancel(firstError as DioException)) {
        throw const _UploadCancelled();
      }
      throw firstError!;
    }
  }

  Future<void> _uploadSingleChunk(
    _UploadJob job,
    int index,
    CancelToken token,
    String taskId,
  ) async {
    final uploadId = job.uploadId;
    if (uploadId == null) {
      throw FileTransferApiException('上传任务尚未初始化');
    }
    final length = fileTransferChunkLength(
      index,
      job.totalChunks,
      job.size,
      job.chunkSize,
    );
    if (length <= 0) {
      throw FileTransferApiException('分片序号超出范围：$index');
    }
    final bytes = await _readFileSlice(job.localPath, index * job.chunkSize, length);
    if (bytes.length != length) {
      throw FileTransferApiException('读取本地文件失败：文件可能已被修改或删除');
    }
    job.inflightSent[index] = 0;
    final headers = _identityHeaders(job.userId, job.clientSessionId);
    headers[HttpHeaders.contentTypeHeader] = 'application/octet-stream';
    try {
      final resp = await _dio.put<Map<String, dynamic>>(
        '$_base/api/files/transfers/upload/$uploadId/chunk/$index',
        data: bytes,
        options: Options(
          headers: headers,
          sendTimeout: const Duration(hours: 1),
          receiveTimeout: const Duration(minutes: 5),
        ),
        onSendProgress: (sent, total) {
          if (job.cancelRequested) return;
          job.inflightSent[index] = sent > length ? length : sent;
          _setUpload(
            taskId,
            (t) => t.copyWith(
              state: FileTransferUploadState.uploading,
              sentBytes: _aggregateSentBytes(job),
            ),
            throttle: true,
          );
        },
        cancelToken: token,
      );
      if (resp.data == null || resp.data!['ok'] != true) {
        throw FileTransferApiException('服务器没有确认分片 $index 上传成功');
      }
    } on DioException catch (e) {
      if (job.cancelRequested || CancelToken.isCancel(e)) {
        throw const _UploadCancelled();
      }
      throw _translateDioError(e, action: '上传分片');
    } finally {
      job.inflightSent.remove(index);
    }
    job.completedChunks.add(index);
    _setUpload(
      taskId,
      (t) => t.copyWith(
        state: FileTransferUploadState.uploading,
        sentBytes: _bytesOfChunks(
          job.completedChunks,
          job.totalChunks,
          job.size,
          job.chunkSize,
        ),
      ),
      throttle: true,
    );
  }

  Future<FileTransferRecord> _completeUploadWithRecovery(
    _UploadJob job,
    CancelToken token,
    String taskId,
  ) async {
    _setUpload(
      taskId,
      (t) => t.copyWith(
        state: FileTransferUploadState.completing,
        sentBytes: job.size,
      ),
    );
    var shaRetryUsed = false;
    var completeAttempt = 0;
    while (true) {
      _throwIfUploadCancelled(job, token);
      try {
        final record = await _apiCompleteUpload(job);
        if (!record.isReady) {
          throw FileTransferApiException(
            '服务器没有把文件标记为可下载（status=${record.status}）',
          );
        }
        final localSha = job.sha256?.toLowerCase();
        final serverSha = record.sha256?.toLowerCase();
        if (localSha != null &&
            localSha.isNotEmpty &&
            serverSha != null &&
            serverSha.isNotEmpty &&
            localSha != serverSha) {
          throw FileTransferApiException(
            'SHA256 校验不一致：本地 $localSha / 服务器 $serverSha',
          );
        }
        return record;
      } on FileTransferApiException catch (e) {
        if (e.code == 'INCOMPLETE_UPLOAD') {
          if (completeAttempt >= 2) rethrow;
          completeAttempt++;
          var missing = <int>[];
          final data = e.data;
          if (data is Map && data['missingChunks'] is List) {
            missing = (data['missingChunks'] as List)
                .map((x) => int.tryParse(x.toString()) ?? -1)
                .where((x) => x >= 0 && x < job.totalChunks)
                .toList();
          }
          if (missing.isEmpty) {
            missing = fileTransferMissingChunks(job.totalChunks, job.completedChunks);
          }
          _setUpload(
            taskId,
            (t) => t.copyWith(
              state: FileTransferUploadState.uploading,
              sentBytes: _bytesOfChunks(
                job.completedChunks,
                job.totalChunks,
                job.size,
                job.chunkSize,
              ),
            ),
          );
          await _uploadChunkSet(job, missing, token, taskId);
          _setUpload(
            taskId,
            (t) => t.copyWith(
              state: FileTransferUploadState.completing,
              sentBytes: job.size,
            ),
          );
          continue;
        }
        if (e.code == 'COMPLETE_IN_PROGRESS' || e.code == 'UPLOAD_IN_PROGRESS') {
          if (completeAttempt >= 5) rethrow;
          completeAttempt++;
          await Future<void>.delayed(const Duration(seconds: 2));
          continue;
        }
        if (e.code == 'SHA256_MISMATCH') {
          if (!shaRetryUsed) {
            shaRetryUsed = true;
            final status = await _apiGetUploadStatus(job);
            final redo = status.corruptChunks.isNotEmpty
                ? status.corruptChunks
                : List<int>.generate(job.totalChunks, (i) => i);
            job.completedChunks.clear();
            job.inflightSent.clear();
            _setUpload(
              taskId,
              (t) => t.copyWith(
                state: FileTransferUploadState.uploading,
                sentBytes: 0,
              ),
            );
            await _uploadChunkSet(job, redo, token, taskId);
            _setUpload(
              taskId,
              (t) => t.copyWith(
                state: FileTransferUploadState.completing,
                sentBytes: job.size,
              ),
            );
            continue;
          }
          final data = e.data;
          var expected = job.sha256 ?? '';
          var actual = '';
          if (data is Map) {
            expected = data['expectedSha256']?.toString() ?? expected;
            actual = data['actualSha256']?.toString() ?? actual;
          }
          throw FileTransferApiException(
            'SHA256 校验失败：服务器合并后的内容与本地文件不一致'
            '（期望 ${_shortHash(expected)}，实际 ${_shortHash(actual)}）。'
            '请重新选择文件发送。',
            code: e.code,
            statusCode: e.statusCode,
            data: e.data,
          );
        }
        rethrow;
      }
    }
  }

  String _shortHash(String hash) {
    final h = hash.trim();
    if (h.isEmpty) return '空';
    return h.length <= 12 ? h : '${h.substring(0, 12)}…';
  }

  Future<String> _computeSha256(
    _UploadJob job,
    CancelToken token,
    void Function(int hashed) onProgress,
  ) async {
    final sink = _SingleDigestSink();
    final input = sha256.startChunkedConversion(sink);
    var hashed = 0;
    try {
      await for (final chunk in File(job.localPath).openRead()) {
        if (job.cancelRequested || token.isCancelled) {
          throw const _UploadCancelled();
        }
        input.add(chunk);
        hashed += chunk.length;
        onProgress(hashed);
      }
      input.close();
    } on FileSystemException catch (e) {
      throw FileTransferApiException('读取本地文件失败：${e.message}');
    }
    final digest = sink.value;
    if (digest == null) {
      throw FileTransferApiException('计算文件校验值失败');
    }
    return digest.toString();
  }

  void _throwIfUploadCancelled(_UploadJob job, CancelToken token) {
    if (job.cancelRequested || token.isCancelled) {
      throw const _UploadCancelled();
    }
  }

  int _bytesOfChunks(
    Set<int> chunks,
    int totalChunks,
    int size,
    int chunkSize,
  ) {
    var total = 0;
    for (final index in chunks) {
      total += fileTransferChunkLength(index, totalChunks, size, chunkSize);
    }
    return total > size ? size : total;
  }

  int _aggregateSentBytes(_UploadJob job) {
    var sent = _bytesOfChunks(
      job.completedChunks,
      job.totalChunks,
      job.size,
      job.chunkSize,
    );
    for (final entry in job.inflightSent.entries) {
      if (job.completedChunks.contains(entry.key)) continue;
      sent += entry.value;
    }
    return sent > job.size ? job.size : sent;
  }

  // ================================================================ 下载

  /// 下载一条 ready 记录到 [targetDir]。返回是否真正入队（重复活动任务 / 已下载过返回 false）。
  Future<bool> enqueueDownload({
    required FileTransferRecord record,
    required String targetDir,
    required String userId,
    required String clientSessionId,
    bool auto = false,
  }) async {
    if (!record.isReady) return false;
    final existing = _downloadTasks[record.id];
    if (existing != null && existing.isActive) return false;
    if (existing != null && existing.state == FileTransferDownloadState.done) {
      final p = existing.destPath;
      if (p != null && await File(p).exists()) return false;
    }
    final job = _DownloadJob(
      record: record,
      targetDir: targetDir,
      userId: userId.trim(),
      clientSessionId: clientSessionId.trim(),
      auto: auto,
    );
    _downloadJobs[record.id] = job;
    _downloadTasks[record.id] = FileTransferDownloadTask(
      transferId: record.id,
      fileName: record.fileName,
      total: record.size,
      state: FileTransferDownloadState.queued,
      received: existing?.received ?? 0,
      destPath: existing?.destPath,
      auto: auto,
    );
    if (!_downloadQueue.contains(record.id)) _downloadQueue.add(record.id);
    _notifyNow();
    _pumpDownloads();
    return true;
  }

  /// 失败下载重试：保留 `.part`，按 Range 从已下载字节继续。
  void retryDownload(String transferId) {
    final job = _downloadJobs[transferId];
    final task = _downloadTasks[transferId];
    if (job == null || task == null) return;
    if (task.state != FileTransferDownloadState.failed) return;
    if (_runningDownloads.containsKey(transferId)) return;
    job.cancelRequested = false;
    _setDownload(
      transferId,
      (t) => t.copyWith(
        state: FileTransferDownloadState.queued,
        clearError: true,
      ),
    );
    if (!_downloadQueue.contains(transferId)) _downloadQueue.add(transferId);
    _notifyNow();
    _pumpDownloads();
  }

  /// 取消下载：中断请求、删除 `.part`、移除任务。
  Future<void> cancelDownload(String transferId) async {
    final job = _downloadJobs.remove(transferId);
    final token = _runningDownloads.remove(transferId);
    _downloadQueue.remove(transferId);
    _downloadTasks.remove(transferId);
    _lastDownloadPct.remove(transferId);
    if (job != null) {
      job.cancelRequested = true;
      if (token != null && !token.isCancelled) token.cancel('用户取消下载');
      final finished = job.finished;
      if (finished != null) {
        try {
          await finished.future.timeout(
            const Duration(seconds: 3),
            onTimeout: () {},
          );
        } catch (_) {}
      }
      final dest = job.destPath;
      if (dest != null) {
        await _safeDelete(File('$dest.part'));
      }
    }
    _notifyNow();
  }

  /// 清掉已完成的下载任务记录（**不动磁盘上的文件**）。
  void clearFinishedDownloads() {
    _downloadTasks.removeWhere(
      (_, t) => t.state == FileTransferDownloadState.done,
    );
    _downloadJobs.removeWhere((id, _) => !_downloadTasks.containsKey(id));
    _notifyNow();
  }

  void _pumpDownloads() {
    if (_disposed) return;
    var i = 0;
    while (_runningDownloads.length < kFileTransferMaxConcurrentDownloads &&
        i < _downloadQueue.length) {
      final id = _downloadQueue[i];
      if (_runningDownloads.containsKey(id)) {
        i++;
        continue;
      }
      _downloadQueue.removeAt(i);
      final job = _downloadJobs[id];
      if (job == null) continue;
      final token = CancelToken();
      _runningDownloads[id] = token;
      unawaited(_runDownload(id, job, token));
    }
  }

  Future<void> _runDownload(
    String id,
    _DownloadJob job,
    CancelToken token,
  ) async {
    job.runToken = token;
    job.running = true;
    job.finished = Completer<void>();
    _setDownload(
      id,
      (t) => t.copyWith(
        state: FileTransferDownloadState.downloading,
        clearError: true,
      ),
    );
    try {
      await _downloadWithRetry(id, job, token);
    } catch (e) {
      if (job.cancelRequested || e is _DownloadCancelled) {
        // 已取消：任务已移除，静默退出。
      } else {
        final msg = e is _DownloadFailure
            ? e.message
            : _describeError(e, action: '下载');
        _setDownload(
          id,
          (t) => t.copyWith(
            state: FileTransferDownloadState.failed,
            error: msg,
          ),
        );
        debugPrint('[FileTransfer] 下载失败 ${job.record.fileName}: $msg');
      }
    } finally {
      job.running = false;
      if (identical(job.runToken, token)) job.runToken = null;
      if (identical(_runningDownloads[id], token)) {
        _runningDownloads.remove(id);
      }
      final f = job.finished;
      if (f != null && !f.isCompleted) f.complete();
      _pumpDownloads();
    }
  }

  Future<void> _downloadWithRetry(
    String id,
    _DownloadJob job,
    CancelToken token,
  ) async {
    var attempt = 0;
    while (true) {
      if (job.cancelRequested || token.isCancelled) {
        throw const _DownloadCancelled();
      }
      try {
        await _downloadOnce(id, job, token);
        return;
      } on _DownloadCancelled {
        rethrow;
      } on _RestartDownload {
        if (attempt >= 1) {
          throw _DownloadFailure('续传位置多次失效，已停止（请点重试重新下载）');
        }
        attempt++;
        continue;
      } on _DownloadFailure catch (e) {
        if (!e.retryable) rethrow;
        if (attempt >= 2) {
          throw _DownloadFailure('${e.message}（已自动重试 $attempt 次）');
        }
        attempt++;
        await Future<void>.delayed(Duration(seconds: attempt));
        if (job.cancelRequested || token.isCancelled) {
          throw const _DownloadCancelled();
        }
      } catch (e) {
        if (job.cancelRequested || token.isCancelled) {
          throw const _DownloadCancelled();
        }
        if (attempt >= 2) {
          throw _DownloadFailure(_describeError(e, action: '下载'));
        }
        attempt++;
        await Future<void>.delayed(Duration(seconds: attempt));
        if (job.cancelRequested || token.isCancelled) {
          throw const _DownloadCancelled();
        }
      }
    }
  }

  Future<void> _downloadOnce(
    String id,
    _DownloadJob job,
    CancelToken token,
  ) async {
    final record = job.record;
    final total = record.size;
    final dir = Directory(job.targetDir);
    try {
      await dir.create(recursive: true);
    } on FileSystemException catch (e) {
      throw _DownloadFailure(
        '接收目录不可写：${job.targetDir}（${e.message}）',
      );
    }

    // 目标路径只解析一次（失败重试复用同一路径，才能接着写 `.part`）。
    if (job.destPath == null) {
      final safeName = sanitizeFileTransferFileName(record.fileName);
      var candidate = '${job.targetDir}${Platform.pathSeparator}$safeName';
      final existing = File(candidate);
      if (await existing.exists()) {
        final len = await existing.length();
        // 同名同大小也要对 sha256：用户目录里可能已有一个大小碰巧相同、
        // 内容不同的文件，不能直接当成"已下载完成"。
        final expectedSha = record.sha256?.trim() ?? '';
        final sameContent = expectedSha.isEmpty ||
            await _fileSha256Matches(existing, expectedSha);
        if (total > 0 && len == total && sameContent) {
          job.destPath = candidate;
          _markDownloadDone(id, job, candidate, total);
          return;
        }
        candidate = nextAvailableFilePath(candidate, (p) => File(p).existsSync());
      }
      job.destPath = candidate;
    }
    final dest = job.destPath!;
    final part = File('$dest.part');
    var received = await part.exists() ? await part.length() : 0;
    if (total > 0 && received > total) {
      await _safeDelete(part);
      received = 0;
    }
    if (total > 0 && received == total) {
      await _finalizeDownload(id, job, part, dest, total);
      return;
    }
    _setDownload(id, (t) => t.copyWith(received: received, total: total));

    final headers = _identityHeaders(job.userId, job.clientSessionId);
    if (received > 0) {
      headers[HttpHeaders.rangeHeader] = 'bytes=$received-';
      headers[HttpHeaders.ifRangeHeader] = fileTransferEtag(record.id, record.size);
    }
    final rawUrl = record.downloadUrl?.trim() ?? '';
    final url = rawUrl.isEmpty
        ? '$_base/api/files/transfers/${record.id}/download'
        : (rawUrl.startsWith('http://') || rawUrl.startsWith('https://')
            ? rawUrl
            : '$_base$rawUrl');

    Response<ResponseBody> resp;
    try {
      resp = await _dio.get<ResponseBody>(
        url,
        options: Options(
          responseType: ResponseType.stream,
          headers: headers,
          // 每个状态码都有不同处置（206/200/416/404…），不交给 Dio 抛异常。
          validateStatus: (_) => true,
          receiveTimeout: const Duration(minutes: 10),
        ),
        cancelToken: token,
      );
    } on DioException catch (e) {
      if (job.cancelRequested || CancelToken.isCancel(e)) {
        throw const _DownloadCancelled();
      }
      throw _DownloadFailure(
        _translateDioError(e, action: '下载').message,
        retryable: true,
      );
    }

    final status = resp.statusCode ?? 0;
    final h = resp.headers;

    if (status == 416) {
      final cr = h.value(HttpHeaders.contentRangeHeader);
      final serverTotal = fileTransferContentRangeTotal(cr) ?? total;
      await _drain(resp);
      if (received > 0 && serverTotal > 0 && received == serverTotal) {
        // `.part` 其实已经是完整文件，只是上次没来得及改名。
        await _finalizeDownload(id, job, part, dest, serverTotal);
        return;
      }
      // 必须删 `.part`，否则下次续传带同样的 Range 还是 416，永远下不完。
      await _safeDelete(part);
      throw const _RestartDownload();
    }
    if (status != 200 && status != 206) {
      final body = await _drain(resp);
      throw _mapDownloadHttpError(status, body, record.id);
    }

    final contentRange = h.value(HttpHeaders.contentRangeHeader);
    final isPartial = status == 206;
    if (isPartial) {
      final start = fileTransferContentRangeStart(contentRange);
      if (start != null && start != received) {
        await _drain(resp);
        await _safeDelete(part);
        throw const _RestartDownload();
      }
    }
    final etag = h.value(HttpHeaders.etagHeader)?.trim();
    final expectedEtag = fileTransferEtag(record.id, record.size);
    if (isPartial && received > 0 && etag != null && etag.isNotEmpty && etag != expectedEtag) {
      // 服务器上的文件变了：残片不能信，删掉重下。
      await _drain(resp);
      await _safeDelete(part);
      throw const _RestartDownload();
    }
    if (!isPartial && received > 0) {
      // 服务器回了整份 200（没按 Range 给）：绝不能往 `.part` 后面追加，清空重写。
      debugPrint('[FileTransfer] $id 服务器回 200（整份），清空 .part 重下');
      await _safeDelete(part);
      received = 0;
    }

    var serverTotal = isPartial
        ? (fileTransferContentRangeTotal(contentRange) ?? 0)
        : (int.tryParse(h.value(HttpHeaders.contentLengthHeader) ?? '') ?? 0);
    if (serverTotal <= 0) serverTotal = total;
    if (serverTotal > 0) {
      _setDownload(id, (t) => t.copyWith(total: serverTotal));
    }

    final bodyStream = resp.data?.stream;
    if (bodyStream == null) {
      throw _DownloadFailure('服务器没有返回文件内容', retryable: true);
    }
    final IOSink sink;
    try {
      sink = part.openWrite(
        mode: (isPartial && received > 0) ? FileMode.append : FileMode.write,
      );
    } on FileSystemException catch (e) {
      throw _DownloadFailure(
        '接收目录不可写：${job.targetDir}（${e.message}）',
      );
    }
    var written = isPartial && received > 0 ? received : 0;
    try {
      await for (final chunk in bodyStream) {
        if (job.cancelRequested || token.isCancelled) {
          throw const _DownloadCancelled();
        }
        sink.add(chunk);
        written += chunk.length;
        _setDownload(
          id,
          (t) => t.copyWith(
            received: written,
            total: serverTotal > 0 ? serverTotal : t.total,
          ),
          throttle: true,
        );
      }
      await sink.flush();
    } on FileSystemException catch (e) {
      if (_isNoSpace(e)) {
        throw _DownloadFailure(
          '存储空间不足，写入中断（已存 ${formatFileTransferSize(written)}，已保留断点）',
        );
      }
      if (_isPermissionDenied(e)) {
        throw _DownloadFailure(
          '接收目录不可写：${job.targetDir}（${e.message}）',
        );
      }
      throw _DownloadFailure(
        '写入失败：${e.message}（已保留断点，可重试）',
        retryable: true,
      );
    } catch (e) {
      if (job.cancelRequested || token.isCancelled || e is _DownloadCancelled) {
        throw const _DownloadCancelled();
      }
      if (e is DioException && CancelToken.isCancel(e)) {
        throw const _DownloadCancelled();
      }
      throw _DownloadFailure(
        '下载中断：${_describeError(e, action: '下载')}（已保留断点，可重试）',
        retryable: true,
      );
    } finally {
      await sink.close();
    }

    if (serverTotal > 0 && written != serverTotal) {
      throw _DownloadFailure(
        '下载不完整（$written / $serverTotal 字节），已保留断点，可重试',
        retryable: true,
      );
    }
    if (total > 0 && written != total) {
      throw _DownloadFailure(
        '文件大小校验失败（本地 $written / 应为 $total 字节），已保留断点，可重试',
        retryable: true,
      );
    }
    await _finalizeDownload(id, job, part, dest, total > 0 ? total : written);
  }

  Future<void> _finalizeDownload(
    String id,
    _DownloadJob job,
    File part,
    String dest,
    int total,
  ) async {
    final len = await part.exists() ? await part.length() : 0;
    if (total > 0 && len != total) {
      throw _DownloadFailure(
        '大小校验失败（本地 $len / 应为 $total 字节），已保留断点，可重试',
        retryable: true,
      );
    }
    // 完整性校验：record.sha256 非空时，落盘前对分片/临时文件重算 SHA256。
    // 不一致说明下载内容损坏（或旧 .part 是坏的），删掉临时文件并让上层重下，
    // 绝不能让坏文件改名成最终文件、显示成"下载完成"。
    final expectedSha = job.record.sha256?.trim() ?? '';
    if (expectedSha.isNotEmpty && !await _fileSha256Matches(part, expectedSha)) {
      await _safeDelete(part);
      throw _DownloadFailure(
        'SHA256 校验失败（下载内容与服务器记录不一致），已删除损坏文件',
        retryable: true,
      );
    }
    var finalPath = dest;
    final existing = File(finalPath);
    if (await existing.exists()) {
      final existingLen = await existing.length();
      final sameContent = expectedSha.isEmpty ||
          await _fileSha256Matches(existing, expectedSha);
      if (total > 0 && existingLen == total && sameContent) {
        // 目标文件已存在、大小和内容都一致：直接算完成，删掉临时文件，不覆盖。
        await _safeDelete(part);
        job.destPath = finalPath;
        _markDownloadDone(id, job, finalPath, total);
        return;
      }
      finalPath = nextAvailableFilePath(finalPath, (p) => File(p).existsSync());
    }
    try {
      await part.rename(finalPath);
    } on FileSystemException catch (e) {
      throw _DownloadFailure('保存文件失败：${e.message}（临时文件已保留，可重试）');
    }
    job.destPath = finalPath;
    _markDownloadDone(id, job, finalPath, len);
  }

  /// 流式比对本地文件 SHA256（不把整个文件读进内存；10GB 文件也适用）。
  Future<bool> _fileSha256Matches(File file, String expectedHex) async {
    final expected = expectedHex.trim().toLowerCase();
    if (expected.isEmpty) return true;
    try {
      final digest = await sha256.bind(file.openRead()).first;
      return digest.toString().toLowerCase() == expected;
    } on FileSystemException {
      return false;
    }
  }

  void _markDownloadDone(
    String id,
    _DownloadJob job,
    String path,
    int size,
  ) {
    _setDownload(
      id,
      (t) => t.copyWith(
        state: FileTransferDownloadState.done,
        received: size,
        total: size,
        destPath: path,
        clearError: true,
      ),
    );
    _rememberDownloadedId(id);
    debugPrint('[FileTransfer] 下载完成 $id → $path（$size 字节）');
  }

  _DownloadFailure _mapDownloadHttpError(
    int status,
    String body,
    String transferId,
  ) {
    String? code;
    String? msg;
    if (body.trim().isNotEmpty) {
      try {
        final decoded = jsonDecode(body);
        if (decoded is Map) {
          code = decoded['code']?.toString();
          msg = decoded['error']?.toString();
        }
      } catch (_) {}
    }
    if (status == 401 ||
        (status == 403 &&
            (code == 'SESSION_ID_REQUIRED' ||
                code == 'SESSION_INVALID' ||
                code == 'IDENTITY_MISMATCH' ||
                code == 'IDENTITY_REQUIRED'))) {
      final reason = (msg != null && msg.isNotEmpty)
          ? msg
          : '登录状态已失效，请重新登录';
      try {
        SyncService.instance.onForceLogout?.call(reason, false);
      } catch (_) {}
      return _DownloadFailure(reason);
    }
    if (status == 404) {
      // 服务端记录/文件已不存在（到期清理或已删除）：转为「已过期」状态，不再重试。
      _markTransferServerGone(transferId);
      return _DownloadFailure('已过期（服务器上已不存在该文件）');
    }
    if (status == 409) {
      return _DownloadFailure(
        msg != null && msg.isNotEmpty ? msg : '文件尚未上传完成，暂时不能下载',
      );
    }
    if (status == 410) {
      _markTransferServerGone(transferId);
      return _DownloadFailure('已过期（服务器上的文件已丢失）');
    }
    if (msg != null && msg.isNotEmpty) {
      return _DownloadFailure(msg, retryable: status >= 500);
    }
    return _DownloadFailure('下载失败（HTTP $status）', retryable: status >= 500);
  }

  bool _isNoSpace(FileSystemException e) {
    // Windows: ERROR_DISK_FULL(112) / ERROR_HANDLE_DISK_FULL(39)；POSIX/Android: ENOSPC(28)
    final code = e.osError?.errorCode;
    if (code == 112 || code == 39 || code == 28) return true;
    final msg = '${e.osError?.message ?? ''} ${e.message}'.toLowerCase();
    return msg.contains('space') || msg.contains('disk full');
  }

  bool _isPermissionDenied(FileSystemException e) {
    // Windows: ERROR_ACCESS_DENIED(5)；POSIX/Android: EPERM(1) / EACCES(13)
    final code = e.osError?.errorCode;
    if (code == 5 || code == 1 || code == 13) return true;
    final msg = '${e.osError?.message ?? ''} ${e.message}'.toLowerCase();
    return msg.contains('denied') ||
        msg.contains('permission') ||
        msg.contains('拒绝访问');
  }

  Future<String> _drain(Response<ResponseBody> resp) async {
    try {
      final bytes = <int>[];
      await for (final c in resp.data!.stream) {
        if (bytes.length < 400) bytes.addAll(c);
      }
      return utf8.decode(bytes, allowMalformed: true).trim();
    } catch (_) {
      return '';
    }
  }

  // ================================================================ 自动接收 / 本地设置

  /// 当前接收目录：自定义（仅本机 Hive）优先，否则平台默认。
  Future<String> resolveReceiveDir() async {
    final custom = await getCustomReceiveDir();
    if (custom.isNotEmpty && Directory(custom).isAbsolute) return custom;
    final resolver = _receiveDirResolver;
    if (resolver != null) return resolver();
    return resolveDefaultFileTransferReceiveDir();
  }

  Future<String> getCustomReceiveDir() async {
    if (_customReceiveDir != null) return _customReceiveDir!;
    final box = await _ensureLocalBox();
    final raw = box?.get(_kReceiveDirKey)?.toString().trim() ?? '';
    _customReceiveDir = raw;
    return raw;
  }

  /// 设置 Windows 接收目录（空串 = 恢复默认）。只写本机 Hive，不进云端设置。
  Future<void> setCustomReceiveDir(String path) async {
    final next = path.trim();
    _customReceiveDir = next;
    final box = await _ensureLocalBox();
    if (box != null) {
      try {
        if (next.isEmpty) {
          await box.delete(_kReceiveDirKey);
        } else {
          await box.put(_kReceiveDirKey, next);
        }
      } catch (e) {
        debugPrint('[FileTransfer] 保存接收目录失败: $e');
      }
    }
    _autoAttemptedIds.clear();
    _autoReceiveError = null;
    _notifyNow();
    if (_autoReceiveEnabled && _lastUserId.isNotEmpty) {
      await refreshList(
        userId: _lastUserId,
        clientSessionId: _lastClientSessionId,
      );
    }
  }

  Future<void> _maybeAutoReceive() async {
    if (!_autoReceiveEnabled) return;
    final userId = _lastUserId;
    final clientSessionId = _lastClientSessionId;
    if (userId.isEmpty || clientSessionId.isEmpty) return;
    await _loadDownloadedIds();
    final myDevice = fileTransferSourceDeviceName();
    final candidates = _records
        .where((record) => shouldAutoReceiveFileTransfer(
              record: record,
              mySourceDevice: myDevice,
              alreadyDownloaded: _downloadedIds.contains(record.id),
              hasDownloadTask: _downloadTasks.containsKey(record.id),
              attemptedThisSession: _autoAttemptedIds.contains(record.id),
            ))
        .toList(growable: false);
    if (candidates.isEmpty) {
      // 没有待接收的文件就不去碰接收目录（避免 App 一启动就在下载目录建空文件夹）。
      if (_autoReceiveError != null) {
        _autoReceiveError = null;
        _notifyNow();
      }
      return;
    }
    final dir = await resolveReceiveDir();
    final probeError = await probeFileTransferDirWritable(dir);
    if (probeError != null) {
      final msg = '文件互传接收目录不可写：$dir（$probeError）。'
          '请到「系统设置 → 数据与缓存存储路径」更改文件互传接收目录。';
      if (_autoReceiveError != msg) {
        _autoReceiveError = msg;
        _notifyNow();
      }
      return;
    }
    if (_autoReceiveError != null) {
      _autoReceiveError = null;
      _notifyNow();
    }
    for (final record in candidates) {
      final stillThere = _records.any((r) => r.id == record.id);
      if (!stillThere) continue;
      final stillWanted = shouldAutoReceiveFileTransfer(
        record: record,
        mySourceDevice: myDevice,
        alreadyDownloaded: _downloadedIds.contains(record.id),
        hasDownloadTask: _downloadTasks.containsKey(record.id),
        attemptedThisSession: _autoAttemptedIds.contains(record.id),
      );
      if (!stillWanted) continue;
      // 目录里已有同名同大小文件：视作已经下载过，不再重复下。
      final safeName = sanitizeFileTransferFileName(record.fileName);
      final candidate = File('$dir${Platform.pathSeparator}$safeName');
      try {
        if (await candidate.exists() && await candidate.length() == record.size) {
          _downloadedIds.add(record.id);
          await _persistDownloadedIds();
          continue;
        }
      } catch (_) {}
      _autoAttemptedIds.add(record.id);
      await enqueueDownload(
        record: record,
        targetDir: dir,
        userId: userId,
        clientSessionId: clientSessionId,
        auto: true,
      );
    }
  }

  Future<void>? _downloadedIdsLoading;

  Future<void> _loadDownloadedIds() {
    if (_downloadedIdsLoaded) return Future<void>.value();
    return _downloadedIdsLoading ??= _doLoadDownloadedIds();
  }

  Future<void> _doLoadDownloadedIds() async {
    final box = await _ensureLocalBox();
    final raw = box?.get(_kDownloadedIdsKey);
    if (raw is List) {
      for (final item in raw) {
        final id = item?.toString().trim() ?? '';
        if (id.isNotEmpty) _downloadedIds.add(id);
      }
    }
    _downloadedIdsLoaded = true;
  }

  Future<void> _rememberDownloadedId(String id) async {
    try {
      await _loadDownloadedIds();
      if (!_downloadedIds.add(id)) return;
      await _persistDownloadedIds();
    } catch (e) {
      // 记不住只影响「重启后不重复自动下载」，不能影响下载本身的成功状态。
      debugPrint('[FileTransfer] 记录已下载文件失败: $e');
    }
  }

  Future<void> _persistDownloadedIds() async {
    final box = await _ensureLocalBox();
    if (box == null) return;
    var ids = _downloadedIds.toList(growable: false);
    if (ids.length > _kMaxRememberedDownloads) {
      ids = ids.sublist(ids.length - _kMaxRememberedDownloads);
      _downloadedIds
        ..clear()
        ..addAll(ids);
    }
    try {
      await box.put(_kDownloadedIdsKey, ids);
    } catch (e) {
      debugPrint('[FileTransfer] 保存已下载记录失败: $e');
    }
  }

  Future<void> _loadServerGoneIds() {
    if (_serverGoneIdsLoaded) return Future<void>.value();
    return _serverGoneIdsLoading ??= _doLoadServerGoneIds();
  }

  Future<void> _doLoadServerGoneIds() async {
    try {
      final box = await _ensureLocalBox();
      final raw = box?.get(_kServerGoneIdsKey);
      if (raw is List) {
        for (final item in raw) {
          final id = item?.toString().trim() ?? '';
          if (id.isNotEmpty) _serverGoneIds.add(id);
        }
      }
    } catch (e) {
      debugPrint('[FileTransfer] 读取已过期记录失败: $e');
    }
    _serverGoneIdsLoaded = true;
  }

  void _markTransferServerGone(String id) {
    if (id.isEmpty || !_serverGoneIds.add(id)) return;
    unawaited(_persistServerGoneIds());
  }

  Future<void> _persistServerGoneIds() async {
    try {
      final box = await _ensureLocalBox();
      if (box == null) return;
      var ids = _serverGoneIds.toList(growable: false);
      if (ids.length > _kMaxRememberedDownloads) {
        ids = ids.sublist(ids.length - _kMaxRememberedDownloads);
        _serverGoneIds
          ..clear()
          ..addAll(ids);
      }
      await box.put(_kServerGoneIdsKey, ids);
    } catch (e) {
      debugPrint('[FileTransfer] 保存已过期记录失败: $e');
    }
  }

  Future<Box?> _ensureLocalBox() async {
    if (_localBox != null && _localBox!.isOpen) return _localBox;
    if (_localBoxTried) return _localBox;
    _localBoxTried = true;
    try {
      if (Hive.isBoxOpen(kFileTransferLocalBoxName)) {
        _localBox = Hive.box(kFileTransferLocalBoxName);
      } else {
        // ⚠️ Hive 未初始化（单测 / 启动初始化失败）时直接调 openBox，Hive 内部会
        // 给一个没人等待的 Completer 塞 error —— 即使这里 try/catch 了，测试区
        // 仍会把它报成未捕获异常。先用 boxExists 探一下：未初始化时它只是抛
        // HiveError（被下面接住），不会留下悬空 Future。
        await Hive.boxExists(kFileTransferLocalBoxName);
        _localBox = await Hive.openBox(kFileTransferLocalBoxName);
      }
    } catch (e) {
      // 单测 / Hive 未初始化时退回内存态（不影响功能，只是重启后不记得）。
      debugPrint('[FileTransfer] 打开本地设置箱失败（本次使用内存兜底）: $e');
      _localBox = null;
    }
    return _localBox;
  }

  // ================================================================ HTTP API

  String get _base =>
      (_baseUrlOverride == null || _baseUrlOverride!.trim().isEmpty)
          ? AppConfig.normalizedServerBaseUrl
          : _baseUrlOverride!.replaceAll(RegExp(r'/+$'), '');

  Map<String, dynamic> _identityHeaders(String userId, String clientSessionId) {
    return <String, dynamic>{
      'x-user-id': userId,
      'x-client-session-id': clientSessionId,
      'x-device-type': AppSettings.currentDeviceType,
    };
  }

  /// GET 列表（limit 1..200；before 为上一页 nextBefore）。
  Future<FileTransferListPage> fetchTransfers({
    required String userId,
    required String clientSessionId,
    int limit = 50,
    String? before,
  }) async {
    try {
      final resp = await _dio.get<Map<String, dynamic>>(
        '$_base/api/files/transfers',
        queryParameters: <String, dynamic>{
          'limit': limit,
          if (before != null && before.isNotEmpty) 'before': before,
        },
        options: Options(headers: _identityHeaders(userId, clientSessionId)),
      );
      final data = resp.data;
      if (data == null || data['ok'] != true) {
        throw FileTransferApiException('服务器没有返回文件互传列表');
      }
      final rawList = data['transfers'];
      final transfers = <FileTransferRecord>[];
      if (rawList is List) {
        for (final item in rawList) {
          if (item is Map) {
            transfers.add(
              FileTransferRecord.fromJson(Map<String, dynamic>.from(item)),
            );
          }
        }
      }
      return FileTransferListPage(
        transfers: transfers,
        hasMore: data['hasMore'] == true,
        nextBefore: data['nextBefore']?.toString(),
        retentionDays: (data['retentionDays'] as num?)?.toInt() ?? 90,
        maxFileSize:
            (data['maxFileSize'] as num?)?.toInt() ?? kFileTransferMaxBytes,
        chunkSize:
            (data['chunkSize'] as num?)?.toInt() ?? kFileTransferDefaultChunkSize,
      );
    } on DioException catch (e) {
      throw _translateDioError(e, action: '读取文件互传列表');
    }
  }

  Future<FileTransferUploadInit> _apiInitUpload(_UploadJob job) async {
    try {
      final resp = await _dio.post<Map<String, dynamic>>(
        '$_base/api/files/transfers/upload/init',
        data: <String, dynamic>{
          'fileName': job.fileName,
          'size': job.size,
          'mime': guessFileTransferMime(job.fileName),
          if (job.sha256 != null && job.sha256!.isNotEmpty) 'sha256': job.sha256,
          'sourceDevice': fileTransferSourceDeviceName(),
        },
        options: Options(
          headers: _identityHeaders(job.userId, job.clientSessionId),
          receiveTimeout: const Duration(minutes: 2),
        ),
      );
      final data = resp.data;
      final uploadId = data?['uploadId']?.toString() ?? '';
      if (data == null || data['ok'] != true || uploadId.isEmpty) {
        throw FileTransferApiException('服务器没有返回上传编号');
      }
      return FileTransferUploadInit(
        uploadId: uploadId,
        transferId: data['transferId']?.toString() ?? uploadId,
        chunkSize: (data['chunkSize'] as num?)?.toInt() ??
            kFileTransferDefaultChunkSize,
        totalChunks: (data['totalChunks'] as num?)?.toInt() ?? 0,
        fileName: data['fileName']?.toString() ?? job.fileName,
        size: (data['size'] as num?)?.toInt() ?? job.size,
        mime: data['mime']?.toString() ?? 'application/octet-stream',
      );
    } on DioException catch (e) {
      throw _translateDioError(e, action: '初始化上传');
    }
  }

  Future<FileTransferUploadStatus> _apiGetUploadStatus(_UploadJob job) async {
    final uploadId = job.uploadId;
    if (uploadId == null || uploadId.isEmpty) {
      throw FileTransferApiException('上传任务尚未初始化');
    }
    try {
      final resp = await _dio.get<Map<String, dynamic>>(
        '$_base/api/files/transfers/upload/$uploadId',
        options: Options(
          headers: _identityHeaders(job.userId, job.clientSessionId),
        ),
      );
      final data = resp.data;
      if (data == null || data['ok'] != true) {
        throw FileTransferApiException('服务器没有返回上传状态');
      }
      return FileTransferUploadStatus(
        uploadId: data['uploadId']?.toString() ?? uploadId,
        status: data['status']?.toString() ?? 'uploading',
        chunkSize: (data['chunkSize'] as num?)?.toInt() ?? job.chunkSize,
        totalChunks: (data['totalChunks'] as num?)?.toInt() ?? job.totalChunks,
        size: (data['size'] as num?)?.toInt() ?? job.size,
        fileName: data['fileName']?.toString() ?? job.fileName,
        receivedChunks: _intList(data['receivedChunks']),
        missingChunks: _intList(data['missingChunks']),
        corruptChunks: _intList(data['corruptChunks']),
        receivedBytes: (data['receivedBytes'] as num?)?.toInt() ?? 0,
      );
    } on DioException catch (e) {
      throw _translateDioError(e, action: '查询上传进度');
    }
  }

  Future<FileTransferRecord> _apiCompleteUpload(_UploadJob job) async {
    final uploadId = job.uploadId;
    if (uploadId == null || uploadId.isEmpty) {
      throw FileTransferApiException('上传任务尚未初始化');
    }
    try {
      final resp = await _dio.post<Map<String, dynamic>>(
        '$_base/api/files/transfers/upload/$uploadId/complete',
        data: const <String, dynamic>{},
        options: Options(
          headers: _identityHeaders(job.userId, job.clientSessionId),
          // 10GB 合并 + sha256 校验可能很慢，别用默认超时把它掐死。
          receiveTimeout: const Duration(hours: 1),
          sendTimeout: const Duration(minutes: 2),
        ),
      );
      final data = resp.data;
      final raw = data?['transfer'];
      if (data == null || data['ok'] != true || raw is! Map) {
        throw FileTransferApiException('服务器没有返回完成后的文件信息');
      }
      return FileTransferRecord.fromJson(Map<String, dynamic>.from(raw));
    } on DioException catch (e) {
      throw _translateDioError(e, action: '完成上传');
    }
  }

  static List<int> _intList(dynamic raw) {
    if (raw is! List) return <int>[];
    return raw
        .map((e) => e is num ? e.toInt() : int.tryParse(e.toString()))
        .whereType<int>()
        .toList(growable: false);
  }

  /// 把 DioException 翻成带中文说明的 [FileTransferApiException]。
  FileTransferApiException _translateDioError(
    DioException e, {
    required String action,
  }) {
    if (CancelToken.isCancel(e)) {
      return FileTransferApiException('已取消', code: 'CANCELLED');
    }
    final res = e.response;
    final status = res?.statusCode;
    var data = res?.data;
    String? code;
    String? serverMsg;
    if (data is String && data.trim().startsWith('{')) {
      try {
        data = jsonDecode(data);
      } catch (_) {}
    }
    if (data is Map) {
      code = data['code']?.toString();
      final rawMsg = data['error']?.toString().trim() ?? '';
      if (rawMsg.isNotEmpty) serverMsg = rawMsg;
    }
    if (status == 401 ||
        (status == 403 &&
            (code == 'SESSION_ID_REQUIRED' ||
                code == 'SESSION_INVALID' ||
                code == 'IDENTITY_MISMATCH' ||
                code == 'IDENTITY_REQUIRED'))) {
      final reason = (serverMsg != null && serverMsg.isNotEmpty)
          ? serverMsg
          : '登录状态已失效，请重新登录';
      // 按 AGENTS §12：401 FORCE_LOGOUT / 403 SESSION_ID_REQUIRED 走重登流程。
      try {
        SyncService.instance.onForceLogout?.call(reason, false);
      } catch (_) {}
      return FileTransferApiException(
        reason,
        code: code ?? 'SESSION_INVALID',
        statusCode: status,
        data: data,
      );
    }
    if (serverMsg != null && serverMsg.isNotEmpty) {
      return FileTransferApiException(
        serverMsg,
        code: code,
        statusCode: status,
        data: data,
      );
    }
    switch (e.type) {
      case DioExceptionType.connectionTimeout:
        return FileTransferApiException('连接服务器超时，请检查网络后重试',
            code: 'TIMEOUT');
      case DioExceptionType.sendTimeout:
        return FileTransferApiException('$action超时，请检查网络后重试',
            code: 'TIMEOUT');
      case DioExceptionType.receiveTimeout:
        return FileTransferApiException('服务器响应超时，请稍后重试',
            code: 'TIMEOUT');
      case DioExceptionType.connectionError:
        return FileTransferApiException('连接不到服务器，请检查网络',
            code: 'NETWORK');
      case DioExceptionType.badCertificate:
        return FileTransferApiException('服务器证书校验失败', code: 'TLS');
      case DioExceptionType.cancel:
        return FileTransferApiException('已取消', code: 'CANCELLED');
      case DioExceptionType.badResponse:
        return FileTransferApiException(
          '$action失败（HTTP ${status ?? '?'}）',
          code: code,
          statusCode: status,
          data: data,
        );
      case DioExceptionType.unknown:
        final detail = e.message ?? e.error?.toString() ?? '';
        return FileTransferApiException(
          detail.isEmpty ? '$action失败：网络错误' : '$action失败：$detail',
          code: 'NETWORK',
        );
      case DioExceptionType.transformTimeout:
        return FileTransferApiException('$action超时，请检查网络后重试',
            code: 'TIMEOUT');
    }
  }

  String _describeError(Object e, {required String action}) {
    if (e is FileTransferApiException) return e.message;
    if (e is FileSystemException) {
      final os = e.osError?.message ?? '';
      final msg = e.message.isNotEmpty ? e.message : os;
      return msg.isEmpty ? '$action失败' : '$action失败：$msg';
    }
    if (e is DioException) return _translateDioError(e, action: action).message;
    final s = e.toString();
    if (s.startsWith('Exception: ')) return s.substring('Exception: '.length);
    return '$action失败：$s';
  }

  // ================================================================ 工具

  Future<Uint8List> _readFileSlice(String path, int start, int length) async {
    final raf = await File(path).open();
    try {
      await raf.setPosition(start);
      return await raf.read(length);
    } finally {
      await raf.close();
    }
  }

  Future<void> _safeDelete(File f) async {
    try {
      if (await f.exists()) await f.delete();
    } catch (e) {
      debugPrint('[FileTransfer] 删不掉 ${f.path}：$e');
    }
  }

  static String _baseName(String path) {
    final i = path.lastIndexOf(RegExp(r'[\\/]'));
    return i >= 0 ? path.substring(i + 1) : path;
  }

  // ================================================================ 通知节流

  void _setUpload(
    String id,
    FileTransferUploadTask Function(FileTransferUploadTask) mutate, {
    bool throttle = false,
  }) {
    final cur = _uploadTasks[id];
    if (cur == null) return;
    final next = mutate(cur);
    _uploadTasks[id] = next;
    if (!throttle) {
      _notifyNow();
      return;
    }
    final pct = (next.progress * 100).floor();
    final last = _lastUploadPct[id] ?? -1;
    final byTime = DateTime.now().difference(_lastNotify) >= _notifyInterval;
    if (!byTime && pct - last < 1) return;
    _lastUploadPct[id] = pct;
    _notifyNow();
  }

  void _setDownload(
    String id,
    FileTransferDownloadTask Function(FileTransferDownloadTask) mutate, {
    bool throttle = false,
  }) {
    final cur = _downloadTasks[id];
    if (cur == null) return;
    final next = mutate(cur);
    _downloadTasks[id] = next;
    if (!throttle) {
      _notifyNow();
      return;
    }
    final pct = (next.progress * 100).floor();
    final last = _lastDownloadPct[id] ?? -1;
    final byTime = DateTime.now().difference(_lastNotify) >= _notifyInterval;
    if (!byTime && pct - last < 1) return;
    _lastDownloadPct[id] = pct;
    _notifyNow();
  }

  void _notifyNow() {
    if (_disposed) return;
    _lastNotify = DateTime.now();
    notifyListeners();
  }

  /// 退出登录 / 被顶下线时清掉内存态（保留本机接收目录与已下载记录）。
  void resetSession() {
    _lastUserId = '';
    _lastClientSessionId = '';
    for (final job in _uploadJobs.values) {
      job.cancelRequested = true;
      job.runToken?.cancel('退出登录');
    }
    for (final job in _downloadJobs.values) {
      job.cancelRequested = true;
      job.runToken?.cancel('退出登录');
    }
    for (final t in _runningDownloads.values) {
      if (!t.isCancelled) t.cancel('退出登录');
    }
    _runningDownloads.clear();
    _downloadQueue.clear();
    _downloadTasks.clear();
    _downloadJobs.clear();
    _uploadTasks.clear();
    _uploadJobs.clear();
    _uploadOrder.clear();
    _lastUploadPct.clear();
    _lastDownloadPct.clear();
    _autoAttemptedIds.clear();
    _records = <FileTransferRecord>[];
    _listError = null;
    _autoReceiveError = null;
    _hasMore = false;
    _nextBefore = null;
    _notifyNow();
  }

  @override
  void dispose() {
    _disposed = true;
    for (final job in _uploadJobs.values) {
      job.runToken?.cancel('service disposed');
    }
    for (final t in _runningDownloads.values) {
      if (!t.isCancelled) t.cancel('service disposed');
    }
    _runningDownloads.clear();
    _downloadQueue.clear();
    super.dispose();
  }
}
