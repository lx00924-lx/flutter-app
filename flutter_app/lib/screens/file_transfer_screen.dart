// #69 文件互传页面（类 QQ「我的电脑」的独立收件箱）。
//
// 不经过模型、不进聊天消息列表：这里只读写 `/api/files/transfers`。
// 列表/进度状态全在 FileTransferService（ChangeNotifier 单例），本页只负责展示与触发动作。

import 'dart:async';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../providers/settings_provider.dart';
import '../services/file_transfer_service.dart';
import '../utils/app_colors.dart';
import 'storage_settings_screen.dart';

class FileTransferScreen extends StatefulWidget {
  const FileTransferScreen({super.key});

  @override
  State<FileTransferScreen> createState() => _FileTransferScreenState();
}

class _FileTransferScreenState extends State<FileTransferScreen>
    with WidgetsBindingObserver {
  final FileTransferService _service = FileTransferService.instance;
  final Set<String> _deletingIds = <String>{};
  final String _myDeviceName = fileTransferSourceDeviceName();
  bool _picking = false;
  String? _receiveDir;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      unawaited(_refreshAsync());
      unawaited(_loadReceiveDir());
    });
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed || !mounted) return;
    // 回前台刷新一次（断线期间可能错过 file_transfers_updated 广播）。
    unawaited(_refreshAsync());
    unawaited(_loadReceiveDir());
  }

  Future<void> _refreshAsync() async {
    final sp = context.read<SettingsProvider>();
    final userId = sp.settings.loginAccount.trim();
    final sessionId = sp.settings.clientSessionId.trim();
    if (userId.isEmpty) return;
    await _service.refreshList(
      userId: userId,
      clientSessionId: sessionId,
    );
  }

  Future<void> _loadReceiveDir() async {
    try {
      final dir = await _service.resolveReceiveDir();
      if (!mounted) return;
      if (_receiveDir != dir) setState(() => _receiveDir = dir);
    } catch (e) {
      debugPrint('[FileTransfer] 读取接收目录失败: $e');
    }
  }

  String _errText(Object e) {
    if (e is FileTransferApiException) return e.message;
    final s = e.toString();
    return s.startsWith('Exception: ') ? s.substring('Exception: '.length) : s;
  }

  void _snack(String message, {bool error = false}) {
    if (!mounted) return;
    final messenger = ScaffoldMessenger.of(context);
    final color = error ? Theme.of(context).colorScheme.error : null;
    messenger
      ..clearSnackBars()
      ..showSnackBar(SnackBar(
        content: Text(message),
        backgroundColor: color,
      ));
  }

  Future<void> _pickAndSend() async {
    if (_picking) return;
    final sp = context.read<SettingsProvider>();
    final userId = sp.settings.loginAccount.trim();
    final sessionId = sp.settings.clientSessionId.trim();
    if (userId.isEmpty) {
      _snack('请先登录账号', error: true);
      return;
    }
    setState(() => _picking = true);
    try {
      final result = await FilePicker.platform.pickFiles(
        allowMultiple: true,
        withData: false,
        dialogTitle: '选择要发送的文件',
      );
      if (!mounted) return;
      final files = result?.files ?? const <PlatformFile>[];
      final paths = files
          .map((f) => f.path)
          .whereType<String>()
          .where((p) => p.trim().isNotEmpty)
          .toList();
      if (paths.isEmpty) return;
      final n = _service.enqueueUploads(
        paths: paths,
        fileNames: files.map((f) => f.name).toList(),
        userId: userId,
        clientSessionId: sessionId,
      );
      _snack('已加入上传队列：$n 个文件');
    } catch (e) {
      _snack('选择文件失败：${_errText(e)}', error: true);
    } finally {
      if (mounted) setState(() => _picking = false);
    }
  }

  Future<void> _downloadRecord(FileTransferRecord record) async {
    if (!record.isReady) return;
    final sp = context.read<SettingsProvider>();
    final userId = sp.settings.loginAccount.trim();
    final sessionId = sp.settings.clientSessionId.trim();
    if (userId.isEmpty) {
      _snack('请先登录账号', error: true);
      return;
    }
    final dir = await _service.resolveReceiveDir();
    final probeError = await probeFileTransferDirWritable(dir);
    if (!mounted) return;
    if (probeError != null) {
      _snack('接收目录不可写：$dir（$probeError）', error: true);
      return;
    }
    final started = await _service.enqueueDownload(
      record: record,
      targetDir: dir,
      userId: userId,
      clientSessionId: sessionId,
    );
    if (!mounted) return;
    if (!started) {
      final task = _service.downloadTaskOf(record.id);
      if (task?.state == FileTransferDownloadState.done) {
        _snack('文件已下载：${task?.destPath ?? ''}');
      }
    }
  }

  Future<void> _deleteRecord(FileTransferRecord record) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogCtx) => AlertDialog(
        title: const Text('删除文件记录'),
        content: Text(
          '将从服务器删除《${record.fileName}》及其文件本体（临时上传分片也会一并清理），无法恢复。',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogCtx, false),
            child: const Text('取消'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(
              backgroundColor: Theme.of(dialogCtx).colorScheme.error,
            ),
            onPressed: () => Navigator.pop(dialogCtx, true),
            child: const Text('删除'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    final sp = context.read<SettingsProvider>();
    final userId = sp.settings.loginAccount.trim();
    final sessionId = sp.settings.clientSessionId.trim();
    if (userId.isEmpty) return;
    setState(() => _deletingIds.add(record.id));
    try {
      final task = _service.downloadTaskOf(record.id);
      if (task != null && task.isActive) {
        await _service.cancelDownload(record.id);
      }
      await _service.deleteRecord(
        userId: userId,
        clientSessionId: sessionId,
        id: record.id,
      );
      if (!mounted) return;
      _snack('已删除《${record.fileName}》');
    } catch (e) {
      if (!mounted) return;
      _snack('删除失败：${_errText(e)}', error: true);
    } finally {
      if (mounted) setState(() => _deletingIds.remove(record.id));
    }
  }

  Future<void> _openStorageSettings() async {
    await Navigator.push(
      context,
      MaterialPageRoute<void>(builder: (_) => const StorageSettingsScreen()),
    );
    if (!mounted) return;
    unawaited(_loadReceiveDir());
  }

  String _sourceLabel(FileTransferRecord record) {
    final src = record.sourceDevice?.trim() ?? '';
    if (src.isEmpty) return '来源未知';
    if (src == _myDeviceName) return '我发出的';
    return '来自 $src';
  }

  @override
  Widget build(BuildContext context) {
    final isWindows = !kIsWeb && Platform.isWindows;
    return Scaffold(
      appBar: AppBar(
        title: const Text('文件互传'),
        actions: [
          IconButton(
            tooltip: '刷新',
            icon: const Icon(Icons.refresh),
            onPressed: () => unawaited(_refreshAsync()),
          ),
        ],
      ),
      body: AnimatedBuilder(
        animation: _service,
        builder: (context, _) {
          final uploads = _service.uploadTasks;
          final localUploadIds = uploads
              .map((t) => t.uploadId)
              .whereType<String>()
              .toSet();
          final records = _service.records
              .where((r) => !localUploadIds.contains(r.id))
              .toList(growable: false);
          return RefreshIndicator(
            onRefresh: _refreshAsync,
            child: ListView(
              physics: const AlwaysScrollableScrollPhysics(),
              padding: const EdgeInsets.fromLTRB(12, 12, 12, 28),
              children: [
                _buildHeaderCard(context, isWindows),
                if (_service.autoReceiveError != null) ...[
                  const SizedBox(height: 10),
                  _buildWarningBanner(
                    context,
                    _service.autoReceiveError!,
                    actionLabel: isWindows ? '去设置' : null,
                    onAction: isWindows ? _openStorageSettings : null,
                  ),
                ],
                if (_service.listError != null) ...[
                  const SizedBox(height: 10),
                  _buildWarningBanner(
                    context,
                    _service.listError!,
                    actionLabel: '重试',
                    onAction: () => unawaited(_refreshAsync()),
                  ),
                ],
                if (uploads.isNotEmpty) ...[
                  const SizedBox(height: 14),
                  _sectionTitle(context, '上传任务'),
                  ...uploads.map((t) => _buildUploadCard(context, t)),
                ],
                const SizedBox(height: 14),
                _sectionTitle(context, '文件记录'),
                if (records.isEmpty)
                  _buildEmptyState(context)
                else
                  ...records.map((r) => _buildRecordCard(context, r)),
                if (_service.hasMore)
                  Padding(
                    padding: const EdgeInsets.only(top: 4),
                    child: Center(
                      child: TextButton(
                        onPressed: _service.loadingMore
                            ? null
                            : () => unawaited(_service.loadMore()),
                        child: Text(_service.loadingMore ? '加载中…' : '加载更多'),
                      ),
                    ),
                  ),
              ],
            ),
          );
        },
      ),
    );
  }

  Widget _sectionTitle(BuildContext context, String text) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(4, 0, 4, 8),
      child: Text(
        text,
        style: TextStyle(
          fontSize: 13,
          fontWeight: FontWeight.w700,
          color: AppColors.secondary(context),
        ),
      ),
    );
  }

  Widget _buildHeaderCard(BuildContext context, bool isWindows) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final boxBg = isDark ? const Color(0xFF0F172A) : const Color(0xFFF1F5F9);
    final boxBorder =
        isDark ? const Color(0xFF334155) : const Color(0xFFE2E8F0);
    return Card(
      margin: EdgeInsets.zero,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            SizedBox(
              width: double.infinity,
              child: FilledButton.icon(
                style: FilledButton.styleFrom(
                  backgroundColor: const Color(0xFF0284C7),
                  foregroundColor: Colors.white,
                  padding: const EdgeInsets.symmetric(vertical: 13),
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(10),
                  ),
                ),
                icon: _picking
                    ? const SizedBox(
                        width: 16,
                        height: 16,
                        child: CircularProgressIndicator(
                          strokeWidth: 2,
                          color: Colors.white,
                        ),
                      )
                    : const Icon(Icons.upload_file),
                label: Text(
                  _picking ? '正在选择文件…' : '选择文件发送',
                  style: const TextStyle(
                    fontSize: 15,
                    fontWeight: FontWeight.w700,
                  ),
                ),
                onPressed: _picking ? null : _pickAndSend,
              ),
            ),
            const SizedBox(height: 10),
            Text(
              '文件保存在服务器，保留 ${_service.retentionDays} 天（到期自动清理）· '
              '单文件最大 ${formatFileTransferSize(_service.maxFileSize)} · '
              '分片 ${formatFileTransferSize(_service.chunkSize)}，3 路并发、支持断点续传',
              style: TextStyle(
                fontSize: 12,
                color: AppColors.secondary(context),
                height: 1.35,
              ),
            ),
            const Divider(height: 22),
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Icon(Icons.folder_outlined,
                    size: 20, color: Color(0xFF0284C7)),
                const SizedBox(width: 8),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        isWindows ? 'Windows 接收目录' : '手机下载目录',
                        style: const TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.w700,
                          color: Color(0xFF0284C7),
                        ),
                      ),
                      const SizedBox(height: 4),
                      Container(
                        width: double.infinity,
                        padding: const EdgeInsets.all(9),
                        decoration: BoxDecoration(
                          color: boxBg,
                          borderRadius: BorderRadius.circular(8),
                          border: Border.all(color: boxBorder),
                        ),
                        child: SelectableText(
                          _receiveDir == null || _receiveDir!.isEmpty
                              ? '（正在读取目录…）'
                              : _receiveDir!,
                          style: TextStyle(
                            fontSize: 12,
                            fontFamily: 'monospace',
                            color: isDark
                                ? const Color(0xFFE2E8F0)
                                : const Color(0xFF1E293B),
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
                if (isWindows) ...[
                  const SizedBox(width: 6),
                  TextButton(
                    onPressed: () => unawaited(_openStorageSettings()),
                    child: const Text('更改'),
                  ),
                ],
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildWarningBanner(
    BuildContext context,
    String message, {
    String? actionLabel,
    VoidCallback? onAction,
  }) {
    final scheme = Theme.of(context).colorScheme;
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.fromLTRB(12, 10, 8, 10),
      decoration: BoxDecoration(
        color: scheme.errorContainer.withValues(alpha: 0.55),
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: scheme.error.withValues(alpha: 0.45)),
      ),
      child: Row(
        children: [
          Icon(Icons.warning_amber_rounded, size: 20, color: scheme.error),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              message,
              style: TextStyle(fontSize: 12.5, color: scheme.onErrorContainer),
            ),
          ),
          if (actionLabel != null && onAction != null)
            TextButton(onPressed: onAction, child: Text(actionLabel)),
        ],
      ),
    );
  }

  Widget _buildEmptyState(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 40, horizontal: 16),
      child: Column(
        children: [
          Icon(Icons.folder_shared_outlined,
              size: 44, color: AppColors.faint(context)),
          const SizedBox(height: 10),
          Text(
            _service.loading ? '正在读取文件互传记录…' : '还没有文件互传记录',
            style: TextStyle(
              fontSize: 14,
              fontWeight: FontWeight.w600,
              color: AppColors.secondary(context),
            ),
          ),
          const SizedBox(height: 6),
          Text(
            '点上方「选择文件发送」上传；另一台设备发来的文件会显示在这里。',
            textAlign: TextAlign.center,
            style: TextStyle(fontSize: 12, color: AppColors.faint(context)),
          ),
        ],
      ),
    );
  }

  Widget _progressBar(BuildContext context, double? value) {
    return ClipRRect(
      borderRadius: BorderRadius.circular(4),
      child: LinearProgressIndicator(
        value: value,
        minHeight: 5,
        backgroundColor: Theme.of(context).colorScheme.surfaceContainerHighest,
        color: const Color(0xFF0284C7),
      ),
    );
  }

  Widget _buildUploadCard(BuildContext context, FileTransferUploadTask task) {
    final scheme = Theme.of(context).colorScheme;
    final pct = (task.progress * 100).clamp(0, 100).floor();
    String status;
    double? barValue;
    var isError = false;
    switch (task.state) {
      case FileTransferUploadState.hashing:
        status = '正在校验文件（SHA256）$pct% · '
            '${formatFileTransferSize(task.sentBytes)} / ${formatFileTransferSize(task.size)}';
        barValue = task.progress;
        break;
      case FileTransferUploadState.queued:
        status = '排队中…';
        barValue = 0;
        break;
      case FileTransferUploadState.uploading:
        status = '上传中 $pct% · '
            '${formatFileTransferSize(task.sentBytes)} / ${formatFileTransferSize(task.size)}';
        barValue = task.progress;
        break;
      case FileTransferUploadState.completing:
        status = '正在合并并校验 SHA256…';
        barValue = null;
        break;
      case FileTransferUploadState.done:
        status = '已发送';
        barValue = 1;
        break;
      case FileTransferUploadState.failed:
        status = '上传失败：${task.error ?? '未知错误'}';
        barValue = task.progress > 0 ? task.progress : 0;
        isError = true;
        break;
    }
    return Card(
      margin: const EdgeInsets.only(bottom: 10),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(12, 10, 8, 10),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                const Icon(Icons.upload_file_outlined,
                    size: 22, color: Color(0xFF0284C7)),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    task.fileName,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      fontSize: 14,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
                if (task.state == FileTransferUploadState.failed) ...[
                  TextButton(
                    onPressed: () => _service.retryUpload(task.taskId),
                    child: const Text('重试'),
                  ),
                  TextButton(
                    onPressed: () => _service.removeUploadTask(task.taskId),
                    child: const Text('移除'),
                  ),
                ] else if (task.isActive)
                  TextButton(
                    onPressed: () => _service.cancelUpload(task.taskId),
                    child: const Text('取消'),
                  ),
              ],
            ),
            const SizedBox(height: 8),
            _progressBar(context, barValue),
            const SizedBox(height: 6),
            Text(
              status,
              style: TextStyle(
                fontSize: 12,
                color: isError ? scheme.error : AppColors.secondary(context),
              ),
            ),
          ],
        ),
      ),
    );
  }

  IconData _iconForRecord(FileTransferRecord record) {
    final mime = record.mime.toLowerCase();
    final name = record.fileName.toLowerCase();
    if (mime.startsWith('image/') ||
        RegExp(r'\.(jpg|jpeg|png|gif|webp|bmp|heic|svg)$').hasMatch(name)) {
      return Icons.image_outlined;
    }
    if (mime.startsWith('video/') ||
        RegExp(r'\.(mp4|mkv|mov|avi|webm|flv|wmv)$').hasMatch(name)) {
      return Icons.video_file_outlined;
    }
    if (mime.startsWith('audio/') ||
        RegExp(r'\.(mp3|m4a|aac|wav|flac|ogg|opus)$').hasMatch(name)) {
      return Icons.audio_file_outlined;
    }
    if (mime.contains('pdf') || name.endsWith('.pdf')) {
      return Icons.picture_as_pdf_outlined;
    }
    if (RegExp(r'\.(zip|rar|7z|tar|gz)$').hasMatch(name) ||
        mime.contains('zip') ||
        mime.contains('rar') ||
        mime.contains('compressed')) {
      return Icons.folder_zip_outlined;
    }
    if (name.endsWith('.apk')) return Icons.android;
    if (RegExp(r'\.(doc|docx)$').hasMatch(name)) return Icons.description_outlined;
    if (RegExp(r'\.(xls|xlsx|csv)$').hasMatch(name)) return Icons.table_chart_outlined;
    if (RegExp(r'\.(ppt|pptx)$').hasMatch(name)) return Icons.slideshow_outlined;
    return Icons.insert_drive_file_outlined;
  }

  Widget _buildRecordCard(BuildContext context, FileTransferRecord record) {
    final scheme = Theme.of(context).colorScheme;
    final task = _service.downloadTaskOf(record.id);
    final deleting = _deletingIds.contains(record.id);
    final time = formatFileTransferTime(record.uploadedAt ?? record.createdAt);
    final isReady = record.isReady;
    final downloading = task != null && task.isActive;
    final failed = task != null && task.state == FileTransferDownloadState.failed;
    final done = task != null && task.state == FileTransferDownloadState.done;

    return Card(
      margin: const EdgeInsets.only(bottom: 10),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(12, 10, 6, 10),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Container(
                  width: 40,
                  height: 40,
                  decoration: BoxDecoration(
                    color: scheme.surfaceContainerHighest,
                    borderRadius: BorderRadius.circular(10),
                  ),
                  child: Icon(
                    _iconForRecord(record),
                    size: 22,
                    color: const Color(0xFF0284C7),
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        record.fileName,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          fontSize: 14,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      const SizedBox(height: 4),
                      Wrap(
                        spacing: 8,
                        runSpacing: 2,
                        children: [
                          Text(
                            formatFileTransferSize(record.size),
                            style: TextStyle(
                              fontSize: 12,
                              color: AppColors.secondary(context),
                            ),
                          ),
                          Text(
                            _sourceLabel(record),
                            style: TextStyle(
                              fontSize: 12,
                              color: AppColors.secondary(context),
                            ),
                          ),
                          if (time.isNotEmpty)
                            Text(
                              time,
                              style: TextStyle(
                                fontSize: 12,
                                color: AppColors.faint(context),
                              ),
                            ),
                        ],
                      ),
                      const SizedBox(height: 4),
                      if (!isReady)
                        Text(
                          '上传未完成（另一台设备还在上传，或已中断）· 可删除',
                          style: TextStyle(
                            fontSize: 12,
                            color: scheme.tertiary,
                          ),
                        )
                      else if (downloading)
                        Text(
                          task.state == FileTransferDownloadState.queued
                              ? '排队等待下载…'
                              : '下载中 ${(task.progress * 100).clamp(0, 100).floor()}% · '
                                  '${formatFileTransferSize(task.received)} / ${formatFileTransferSize(task.total)}',
                          style: const TextStyle(
                            fontSize: 12,
                            color: Color(0xFF0284C7),
                          ),
                        )
                      else if (failed)
                        Text(
                          '下载失败：${task.error ?? '未知错误'}',
                          style: TextStyle(fontSize: 12, color: scheme.error),
                        )
                      else if (done)
                        Text(
                          '已下载到：${task.destPath ?? ''}',
                          style: TextStyle(
                            fontSize: 12,
                            color: scheme.primary,
                          ),
                        )
                      else
                        Text(
                          '可下载',
                          style: TextStyle(
                            fontSize: 12,
                            color: AppColors.secondary(context),
                          ),
                        ),
                    ],
                  ),
                ),
                IconButton(
                  tooltip: '删除记录（同时删除服务器文件）',
                  icon: deleting
                      ? const SizedBox(
                          width: 18,
                          height: 18,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : Icon(Icons.delete_outline, color: scheme.error),
                  onPressed: deleting ? null : () => unawaited(_deleteRecord(record)),
                ),
              ],
            ),
            if (isReady && (downloading || failed)) ...[
              const SizedBox(height: 8),
              Padding(
                padding: const EdgeInsets.only(right: 6),
                child: _progressBar(
                  context,
                  task.state == FileTransferDownloadState.queued
                      ? 0
                      : task.progress,
                ),
              ),
              const SizedBox(height: 6),
              Row(
                mainAxisAlignment: MainAxisAlignment.end,
                children: [
                  if (failed)
                    TextButton(
                      onPressed: () => _service.retryDownload(record.id),
                      child: const Text('重试'),
                    ),
                  TextButton(
                    onPressed: () => unawaited(_service.cancelDownload(record.id)),
                    child: Text(failed ? '取消并删除临时文件' : '取消下载'),
                  ),
                ],
              ),
            ] else if (isReady && !done) ...[
              const SizedBox(height: 4),
              Align(
                alignment: Alignment.centerRight,
                child: TextButton.icon(
                  onPressed: deleting ? null : () => unawaited(_downloadRecord(record)),
                  icon: const Icon(Icons.download_outlined, size: 18),
                  label: const Text('下载'),
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}
