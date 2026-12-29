// #69 文件互传 · 聊天式会话的数据辅助：消息构建、过期判定、上传完成落消息并同步。
//
// 文件互传复用普通消息同步链路（专用会话 id `file_transfer`），但不经过模型 / ChatProvider：
// - 文本 / 图片消息：直接构建 ChatMessage → StorageService.saveMessage → SyncService.pushMessages；
// - 文件消息：上传完成后由 FileTransferService.onUploadCompleted 回调到这里生成；
// - 下载仍走 FileTransferService.enqueueDownload（Range / 断点续传 / SHA256 校验）。

import 'package:flutter/foundation.dart';
import 'package:uuid/uuid.dart';

import '../models/chat_message.dart';
import 'file_transfer_service.dart';
import 'storage_service.dart';
import 'sync_service.dart';

/// 文件消息的确定性 id：同一条 transfer 只会生成一条消息（重复回调覆盖同一行）。
String fileTransferMessageId(String transferId) => 'ft_$transferId';

/// 由服务端记录构造文件消息（`content` 为文件名，兜底展示/预览用）。
ChatMessage buildFileTransferMessage({
  required FileTransferRecord record,
  String? messageId,
  DateTime? createdAt,
}) {
  return ChatMessage(
    id: messageId ?? fileTransferMessageId(record.id),
    sessionId: kFileTransferSessionId,
    role: MessageRole.user,
    content: record.fileName,
    createdAt: createdAt,
    status: 'completed',
    isAgentMode: false,
    fileTransfer: <String, dynamic>{
      'transferId': record.id,
      'fileName': record.fileName,
      'size': record.size,
      'mime': record.mime,
      'sha256': record.sha256,
      'expiresAt': record.expiresAt,
      'sourceDevice': record.sourceDevice,
    },
  );
}

/// 文本消息（普通 content）。
ChatMessage buildFileTransferTextMessage(
  String text, {
  String? messageId,
  DateTime? createdAt,
  String? sourceDevice,
}) {
  return ChatMessage(
    id: messageId ?? const Uuid().v4(),
    sessionId: kFileTransferSessionId,
    role: MessageRole.user,
    content: text,
    createdAt: createdAt,
    status: 'completed',
    isAgentMode: false,
    // 2026-12-30：文本/图片消息也记录发送设备，文件互传页按来源分左右气泡
    // （电脑在左、手机在右）。不带 transferId，parseFileTransferMeta 仍按普通消息处理。
    fileTransfer: (sourceDevice ?? '').trim().isNotEmpty
        ? <String, dynamic>{'sourceDevice': sourceDevice!.trim()}
        : null,
  );
}

/// 图片消息（attachments 沿用普通聊天附件串格式：`data:image/...#localPath=...`）。
ChatMessage buildFileTransferImageMessage(
  List<String> attachments, {
  String? messageId,
  DateTime? createdAt,
  String? sourceDevice,
}) {
  return ChatMessage(
    id: messageId ?? const Uuid().v4(),
    sessionId: kFileTransferSessionId,
    role: MessageRole.user,
    content: '',
    attachments: List<String>.from(attachments),
    createdAt: createdAt,
    status: 'completed',
    isAgentMode: false,
    fileTransfer: (sourceDevice ?? '').trim().isNotEmpty
        ? <String, dynamic>{'sourceDevice': sourceDevice!.trim()}
        : null,
  );
}

/// 从消息里取发送设备名（文件消息在 `fileTransfer.sourceDevice`，文本/图片消息
/// 2026-12-30 起也写在同一字段；老消息没有该字段时返回 null）。
String? fileTransferMessageSourceDevice(ChatMessage message) {
  final raw = message.fileTransfer;
  if (raw == null) return null;
  final src = raw['sourceDevice']?.toString().trim() ?? '';
  return src.isEmpty ? null : src;
}

/// 发送来源是不是电脑端。用于文件互传页的两人对话布局：
/// 电脑在左、手机在右；来源未知的旧文本/图片消息默认按手机侧（右）显示。
bool isFileTransferComputerSource(String? sourceDevice) {
  final s = (sourceDevice ?? '').trim().toLowerCase();
  if (s.isEmpty) return false;
  return s.startsWith('windows') || s.startsWith('macos') || s.startsWith('linux');
}

/// 解析后的文件消息元数据。
@immutable
class FileTransferMessageMeta {
  const FileTransferMessageMeta({
    required this.transferId,
    required this.fileName,
    required this.size,
    required this.mime,
    this.sha256,
    this.expiresAt,
    this.sourceDevice,
  });

  final String transferId;
  final String fileName;
  final int size;
  final String mime;
  final String? sha256;
  final int? expiresAt;
  final String? sourceDevice;
}

/// 从消息的 `fileTransfer` 字段解析元数据；不是文件消息 / 字段缺失返回 null。
FileTransferMessageMeta? parseFileTransferMeta(ChatMessage message) {
  final raw = message.fileTransfer;
  if (raw == null) return null;
  final transferId = raw['transferId']?.toString().trim() ?? '';
  if (transferId.isEmpty) return null;
  final fileNameRaw = raw['fileName']?.toString().trim() ?? '';
  final fileName = fileNameRaw.isNotEmpty ? fileNameRaw : message.content;
  final size = (raw['size'] as num?)?.toInt() ?? 0;
  final mimeRaw = raw['mime']?.toString().trim() ?? '';
  final shaRaw = raw['sha256']?.toString().trim() ?? '';
  final sourceRaw = raw['sourceDevice']?.toString().trim() ?? '';
  int? expiresAt;
  final expiresRaw = raw['expiresAt'];
  if (expiresRaw is num) {
    expiresAt = expiresRaw.toInt();
  } else if (expiresRaw is String) {
    expiresAt = int.tryParse(expiresRaw.trim());
  }
  return FileTransferMessageMeta(
    transferId: transferId,
    fileName: fileName,
    size: size,
    mime: mimeRaw.isNotEmpty ? mimeRaw : guessFileTransferMime(fileName),
    sha256: shaRaw.isNotEmpty ? shaRaw : null,
    expiresAt: expiresAt,
    sourceDevice: sourceRaw.isNotEmpty ? sourceRaw : null,
  );
}

/// 由消息元数据构造下载用的 [FileTransferRecord]（`downloadUrl` 留空，服务会拼
/// `/api/files/transfers/<id>/download`；`status` 固定 `ready`）。
FileTransferRecord fileTransferRecordFromMeta(
  FileTransferMessageMeta meta, {
  int createdAt = 0,
  int? uploadedAt,
}) {
  return FileTransferRecord(
    id: meta.transferId,
    fileName: meta.fileName,
    size: meta.size,
    mime: meta.mime,
    status: 'ready',
    sha256: meta.sha256,
    sourceDevice: meta.sourceDevice,
    createdAt: createdAt,
    uploadedAt: uploadedAt,
    expiresAt: meta.expiresAt,
  );
}

/// 一天毫秒数。
const int kFileTransferDayMs = 24 * 60 * 60 * 1000;

/// 是否已过期：`expiresAt == null` 表示永久有效；`nowMs >= expiresAt` 视为过期。
bool isFileTransferExpired(int? expiresAt, int nowMs) {
  if (expiresAt == null) return false;
  return nowMs >= expiresAt;
}

/// 剩余天数（向上取整）：永久有效返回 null；已过期返回 0。
int? fileTransferDaysLeft(int? expiresAt, int nowMs) {
  if (expiresAt == null) return null;
  final diff = expiresAt - nowMs;
  if (diff <= 0) return 0;
  return (diff / kFileTransferDayMs).ceil();
}

/// 卡片上的过期文案：
/// - 永久有效 → `永久有效`
/// - 已过期 → `已过期`
/// - 不足 1 天 → `今天到期`
/// - 否则 → `n天后过期`（n = ceil(剩余毫秒 / 1 天)）
String formatFileTransferExpiryLabel(int? expiresAt, int nowMs) {
  if (expiresAt == null) return '永久有效';
  final diff = expiresAt - nowMs;
  if (diff <= 0) return '已过期';
  if (diff < kFileTransferDayMs) return '今天到期';
  final days = (diff / kFileTransferDayMs).ceil();
  return '$days天后过期';
}

/// 文件卡片最终展示状态（按本机）。
enum FileTransferCardState { downloaded, expired, available }

/// 状态优先级：本地已下载 > 已过期（按时间或服务端已不存在）> 未下载可用。
FileTransferCardState resolveFileTransferCardState({
  required int? expiresAt,
  required int nowMs,
  required bool downloaded,
  required bool serverGone,
}) {
  if (downloaded) return FileTransferCardState.downloaded;
  if (serverGone || isFileTransferExpired(expiresAt, nowMs)) {
    return FileTransferCardState.expired;
  }
  return FileTransferCardState.available;
}

/// 上传完成回调（由 SettingsProvider 挂到 `FileTransferService.onUploadCompleted`）：
/// 用服务端返回的 transfer 信息生成文件消息 → 落本地 → 推云端。
Future<void> handleFileTransferUploadCompleted(
  FileTransferRecord record,
  String userId,
  String clientSessionId,
) async {
  final message = buildFileTransferMessage(record: record);
  await StorageService.instance.saveMessage(message);
  // 消息已落本地：立刻让文件互传页面刷新出卡片，不等网络推送完成。
  FileTransferService.instance.notifyLocalChanged();
  final ok = await SyncService.instance.pushMessages(
    userId: userId,
    messages: [message],
    clientSessionId: clientSessionId,
  );
  if (!ok) {
    debugPrint(
      '[FileTransfer] 文件消息已落本地但暂未同步到云端（已入待推队列）id=${message.id}',
    );
  }
}
