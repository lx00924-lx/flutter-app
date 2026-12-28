// #69 文件互传页面（聊天式会话，专用会话 id: `file_transfer`）。
//
// 用户 05:20 拍板：不再是独立文件列表，而是像会话一样点进去聊天：
// - 文本 / 图片消息直接复用普通 ChatMessage + 消息同步链路（两端登录同账号即可互见）；
// - 文件消息：上传完成后由 FileTransferService 回调生成带 fileTransfer 元数据的 ChatMessage；
//   卡片按本机显示「已下载 / 已过期 / 未下载 · n天后过期」+ 下载按钮 / 进度 / 重试；
// - 不经过 ChatProvider.sendMessage / 不触发 AI / 不进普通会话列表。
//
// 本页只负责展示与触发动作：上传/下载状态在 FileTransferService（ChangeNotifier 单例），
// 消息本体在 StorageService 的 messages_box（`file_transfer` 会话）。

import 'dart:async';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../models/chat_message.dart';
import '../providers/chat_provider.dart';
import '../providers/settings_provider.dart';
import '../services/file_transfer_chat.dart';
import '../services/file_transfer_service.dart';
import '../services/storage_service.dart';
import '../services/sync_service.dart';
import '../utils/app_colors.dart';
import '../utils/image_picker_helper.dart';
import '../widgets/image_viewer_dialog.dart';
import 'storage_settings_screen.dart';

class FileTransferScreen extends StatefulWidget {
  const FileTransferScreen({super.key});

  @override
  State<FileTransferScreen> createState() => _FileTransferScreenState();
}

class _FileTransferScreenState extends State<FileTransferScreen>
    with WidgetsBindingObserver {
  final FileTransferService _service = FileTransferService.instance;
  final TextEditingController _textCtrl = TextEditingController();
  final ScrollController _scrollCtrl = ScrollController();
  final FocusNode _inputFocus = FocusNode();
  final String _myDeviceName = fileTransferSourceDeviceName();
  final Map<String, ImageProvider> _imageProviderCache = {};

  List<ChatMessage> _messages = const <ChatMessage>[];
  Timer? _pollTimer;
  Timer? _clockTimer;
  ChatProvider? _chat;
  SettingsProvider? _settings;
  String? _receiveDir;
  bool _sendingText = false;
  bool _pickingFiles = false;
  bool _pickingImages = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _service.addListener(_onServiceChanged);
    // 先从本地消息箱读一次（同步），避免进入页面时闪一下空白。
    _messages = StorageService.instance.getMessagesForSession(
      kFileTransferSessionId,
    );
    _pollTimer = Timer.periodic(const Duration(seconds: 2), (_) {
      _reloadMessages();
    });
    _clockTimer = Timer.periodic(const Duration(seconds: 30), (_) {
      if (mounted) setState(() {});
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _bindProviders();
      unawaited(_initialLoad());
    });
  }

  void _bindProviders() {
    _chat = context.read<ChatProvider>()..addListener(_onExternalChanged);
    _settings = context.read<SettingsProvider>()
      ..addListener(_onExternalChanged);
  }

  @override
  void dispose() {
    _pollTimer?.cancel();
    _clockTimer?.cancel();
    _service.removeListener(_onServiceChanged);
    _chat?.removeListener(_onExternalChanged);
    _settings?.removeListener(_onExternalChanged);
    _textCtrl.dispose();
    _scrollCtrl.dispose();
    _inputFocus.dispose();
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed || !mounted) return;
    _reloadMessages();
    unawaited(_loadReceiveDir());
    unawaited(_refreshAsync());
  }

  // ------------------------------------------------------------------ 数据刷新

  Future<void> _initialLoad() async {
    try {
      await _service.ensureLocalStateLoaded();
    } catch (e) {
      debugPrint('[FileTransfer] 加载本机下载状态失败: $e');
    }
    if (!mounted) return;
    _reloadMessages(force: true);
    setState(() {});
    unawaited(_loadReceiveDir());
    unawaited(_refreshAsync());
  }

  Future<void> _refreshAsync() async {
    final sp = _settings ?? context.read<SettingsProvider>();
    final userId = sp.settings.loginAccount.trim();
    final sessionId = sp.settings.clientSessionId.trim();
    if (userId.isEmpty) return;
    await _service.refreshList(
      userId: userId,
      clientSessionId: sessionId,
    );
    _reloadMessages();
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

  void _onServiceChanged() {
    if (!mounted) return;
    _reloadMessages();
    // 进度 / 下载任务状态 / 自动接收错误都在 service 里，统一触发重建。
    setState(() {});
  }

  void _onExternalChanged() {
    _reloadMessages();
  }

  bool _sameStringList(List<String>? a, List<String>? b) {
    final x = a ?? const <String>[];
    final y = b ?? const <String>[];
    if (x.length != y.length) return false;
    for (var i = 0; i < x.length; i++) {
      if (x[i] != y[i]) return false;
    }
    return true;
  }

  bool _sameMeta(Map<String, dynamic>? a, Map<String, dynamic>? b) {
    if (a == null || b == null) return a == null && b == null;
    if (a.length != b.length) return false;
    for (final entry in a.entries) {
      if (!b.containsKey(entry.key)) return false;
      if (b[entry.key]?.toString() != entry.value?.toString()) return false;
    }
    return true;
  }

  bool _sameMessageList(List<ChatMessage> a, List<ChatMessage> b) {
    if (identical(a, b)) return true;
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      final x = a[i];
      final y = b[i];
      if (x.id != y.id ||
          x.content != y.content ||
          x.status != y.status ||
          x.role != y.role) {
        return false;
      }
      if (!_sameStringList(x.attachments, y.attachments)) return false;
      if (!_sameMeta(x.fileTransfer, y.fileTransfer)) return false;
    }
    return true;
  }

  void _reloadMessages({bool force = false}) {
    if (!mounted) return;
    final next = StorageService.instance.getMessagesForSession(
      kFileTransferSessionId,
    );
    if (!force && _sameMessageList(_messages, next)) return;
    final grew = next.length > _messages.length;
    final firstFill = _messages.isEmpty && next.isNotEmpty;
    setState(() => _messages = next);
    if (grew) _scrollToBottomSoon(force: firstFill);
  }

  void _scrollToBottomSoon({bool force = false}) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_scrollCtrl.hasClients) return;
      final pos = _scrollCtrl.position;
      final nearBottom = pos.maxScrollExtent - pos.pixels < 120;
      if (!force && !nearBottom) return;
      _scrollCtrl.animateTo(
        pos.maxScrollExtent,
        duration: const Duration(milliseconds: 180),
        curve: Curves.easeOut,
      );
    });
  }

  // ------------------------------------------------------------------ 发送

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

  Future<void> _persistAndPush(
    ChatMessage message,
    String userId,
    String clientSessionId,
  ) async {
    await StorageService.instance.saveMessage(message);
    _reloadMessages(force: true);
    final ok = await SyncService.instance.pushMessages(
      userId: userId,
      messages: [message],
      clientSessionId: clientSessionId,
    );
    if (!ok && mounted) {
      _snack('消息已保存在本机，但还没同步到服务器（稍后会自动补传）');
    }
  }

  Future<void> _sendText() async {
    final text = _textCtrl.text.trim();
    if (text.isEmpty || _sendingText) return;
    final sp = _settings ?? context.read<SettingsProvider>();
    final userId = sp.settings.loginAccount.trim();
    final sessionId = sp.settings.clientSessionId.trim();
    if (userId.isEmpty) {
      _snack('请先登录账号', error: true);
      return;
    }
    setState(() => _sendingText = true);
    try {
      final msg = buildFileTransferTextMessage(text);
      _textCtrl.clear();
      await _persistAndPush(msg, userId, sessionId);
      _scrollToBottomSoon(force: true);
    } catch (e) {
      // 保存失败时把文字还给输入框，别让用户白打一遍。
      if (_textCtrl.text.isEmpty) _textCtrl.text = text;
      if (mounted) _snack('发送失败：${_errText(e)}', error: true);
    } finally {
      if (mounted) setState(() => _sendingText = false);
    }
  }

  Future<void> _pickImagesAndSend() async {
    if (_pickingImages) return;
    final sp = _settings ?? context.read<SettingsProvider>();
    final userId = sp.settings.loginAccount.trim();
    final sessionId = sp.settings.clientSessionId.trim();
    if (userId.isEmpty) {
      _snack('请先登录账号', error: true);
      return;
    }
    setState(() => _pickingImages = true);
    try {
      final results = await ImagePickerHelper.pickImagesFromGallery();
      if (!mounted) return;
      if (results.isEmpty) return;
      final atts = results
          .map((r) => r.toAttachmentString())
          .where((s) => s.trim().isNotEmpty)
          .toList();
      if (atts.isEmpty) return;
      final msg = buildFileTransferImageMessage(atts);
      await _persistAndPush(msg, userId, sessionId);
      _scrollToBottomSoon(force: true);
    } catch (e) {
      if (mounted) _snack('选择图片失败：${_errText(e)}', error: true);
    } finally {
      if (mounted) setState(() => _pickingImages = false);
    }
  }

  Future<void> _pickFilesAndSend() async {
    if (_pickingFiles) return;
    final sp = _settings ?? context.read<SettingsProvider>();
    final userId = sp.settings.loginAccount.trim();
    final sessionId = sp.settings.clientSessionId.trim();
    if (userId.isEmpty) {
      _snack('请先登录账号', error: true);
      return;
    }
    setState(() => _pickingFiles = true);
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
      if (paths.isEmpty) {
        if (files.isNotEmpty) {
          _snack('所选文件没有可读取的本地路径', error: true);
        }
        return;
      }
      final n = _service.enqueueUploads(
        paths: paths,
        fileNames: files.map((f) => f.name).toList(),
        userId: userId,
        clientSessionId: sessionId,
      );
      _snack('已加入上传队列：$n 个文件');
      _scrollToBottomSoon(force: true);
    } catch (e) {
      if (mounted) _snack('选择文件失败：${_errText(e)}', error: true);
    } finally {
      if (mounted) setState(() => _pickingFiles = false);
    }
  }

  // ------------------------------------------------------------------ 下载

  Future<void> _downloadFromMessage(
    ChatMessage message,
    FileTransferMessageMeta meta,
  ) async {
    final sp = _settings ?? context.read<SettingsProvider>();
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
    final ts = message.createdAt.millisecondsSinceEpoch;
    final record = fileTransferRecordFromMeta(
      meta,
      createdAt: ts,
      uploadedAt: ts,
    );
    final started = await _service.enqueueDownload(
      record: record,
      targetDir: dir,
      userId: userId,
      clientSessionId: sessionId,
    );
    if (!mounted) return;
    if (!started) {
      final task = _service.downloadTaskOf(meta.transferId);
      if (task?.state == FileTransferDownloadState.done) {
        _snack('文件已下载：${task?.destPath ?? ''}');
      }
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

  // ------------------------------------------------------------------ 构建

  @override
  Widget build(BuildContext context) {
    final isWindows = !kIsWeb && Platform.isWindows;
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    final uploads = _service.uploadTasks;
    final autoError = _service.autoReceiveError;
    return Scaffold(
      appBar: AppBar(
        title: const Text('文件互传'),
        actions: [
          IconButton(
            tooltip: '刷新',
            icon: const Icon(Icons.refresh),
            onPressed: () {
              unawaited(_refreshAsync());
              _reloadMessages(force: true);
            },
          ),
        ],
      ),
      body: Column(
        children: [
          _buildReceiveDirBar(context, isWindows),
          if (autoError != null) _buildWarningBanner(context, autoError),
          Expanded(
            child: GestureDetector(
              behavior: HitTestBehavior.translucent,
              onTap: () => FocusScope.of(context).unfocus(),
              child: _buildMessageArea(context, nowMs, uploads),
            ),
          ),
          _buildInputBar(context),
        ],
      ),
    );
  }

  Widget _buildReceiveDirBar(BuildContext context, bool isWindows) {
    final scheme = Theme.of(context).colorScheme;
    final dir = _receiveDir;
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.fromLTRB(12, 6, 4, 6),
      decoration: BoxDecoration(
        color: scheme.surfaceContainerHighest.withValues(alpha: 0.55),
        border: Border(bottom: BorderSide(color: AppColors.divider(context))),
      ),
      child: Row(
        children: [
          const Icon(Icons.folder_outlined, size: 18, color: Color(0xFF0284C7)),
          const SizedBox(width: 6),
          Expanded(
            child: Text(
              '${isWindows ? '接收目录' : '下载目录'}：'
              '${dir == null || dir.isEmpty ? '读取中…' : dir}',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(fontSize: 12, color: AppColors.secondary(context)),
            ),
          ),
          TextButton(
            style: TextButton.styleFrom(
              visualDensity: VisualDensity.compact,
              padding: const EdgeInsets.symmetric(horizontal: 8),
              minimumSize: const Size(0, 30),
            ),
            onPressed: () => unawaited(_openStorageSettings()),
            child: const Text('更改', style: TextStyle(fontSize: 12)),
          ),
        ],
      ),
    );
  }

  Widget _buildWarningBanner(BuildContext context, String message) {
    final scheme = Theme.of(context).colorScheme;
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.fromLTRB(12, 8, 6, 8),
      decoration: BoxDecoration(
        color: scheme.errorContainer.withValues(alpha: 0.55),
        border: Border(bottom: BorderSide(color: scheme.error.withValues(alpha: 0.35))),
      ),
      child: Row(
        children: [
          Icon(Icons.warning_amber_rounded, size: 18, color: scheme.error),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              message,
              style: TextStyle(fontSize: 12, color: scheme.onErrorContainer),
            ),
          ),
          TextButton(
            style: TextButton.styleFrom(
              visualDensity: VisualDensity.compact,
              minimumSize: const Size(0, 30),
            ),
            onPressed: () => unawaited(_openStorageSettings()),
            child: const Text('去设置'),
          ),
        ],
      ),
    );
  }

  Widget _buildMessageArea(
    BuildContext context,
    int nowMs,
    List<FileTransferUploadTask> uploads,
  ) {
    final total = _messages.length + uploads.length;
    if (total == 0) return _buildEmptyState(context);
    return ListView.builder(
      controller: _scrollCtrl,
      padding: const EdgeInsets.fromLTRB(12, 12, 12, 12),
      itemCount: total,
      itemBuilder: (context, index) {
        if (index < _messages.length) {
          return _buildMessageItem(context, _messages[index], nowMs);
        }
        return _buildUploadCard(context, uploads[index - _messages.length]);
      },
    );
  }

  Widget _buildEmptyState(BuildContext context) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 28),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.forum_outlined, size: 46, color: AppColors.faint(context)),
            const SizedBox(height: 10),
            Text(
              '还没有消息',
              style: TextStyle(
                fontSize: 15,
                fontWeight: FontWeight.w600,
                color: AppColors.secondary(context),
              ),
            ),
            const SizedBox(height: 6),
            Text(
              '发句话、发图片或选文件发送；两台设备登录同一账号即可同步看到。',
              textAlign: TextAlign.center,
              style: TextStyle(fontSize: 12, color: AppColors.faint(context)),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildMessageItem(
    BuildContext context,
    ChatMessage message,
    int nowMs,
  ) {
    final meta = parseFileTransferMeta(message);
    if (meta != null) {
      return _buildFileCard(context, message, meta, nowMs);
    }
    final atts = (message.attachments ?? const <String>[])
        .where((a) => a.trim().isNotEmpty)
        .toList(growable: false);
    final imageAtts = atts
        .where((a) =>
            !a.startsWith('data:audio/') &&
            !a.startsWith('data:application/octet-stream'))
        .toList(growable: false);
    final isMe = message.role == MessageRole.user;
    final time = formatFileTransferTime(message.createdAt.millisecondsSinceEpoch);
    return Padding(
      padding: const EdgeInsets.only(bottom: 10),
      child: Column(
        crossAxisAlignment:
            isMe ? CrossAxisAlignment.end : CrossAxisAlignment.start,
        children: [
          if (imageAtts.isNotEmpty) _buildImageBubble(context, imageAtts),
          if (message.content.trim().isNotEmpty)
            _buildTextBubble(context, message.content),
          Padding(
            padding: const EdgeInsets.only(top: 2, left: 4, right: 4),
            child: Text(
              time,
              style: TextStyle(fontSize: 10, color: AppColors.faint(context)),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildTextBubble(BuildContext context, String text) {
    final scheme = Theme.of(context).colorScheme;
    return Container(
      constraints: BoxConstraints(
        maxWidth: MediaQuery.of(context).size.width * 0.78,
      ),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
      decoration: BoxDecoration(
        color: scheme.primary,
        borderRadius: const BorderRadius.only(
          topLeft: Radius.circular(14),
          topRight: Radius.circular(14),
          bottomLeft: Radius.circular(14),
          bottomRight: Radius.circular(4),
        ),
      ),
      child: Text(
        text,
        style: TextStyle(
          fontSize: 15,
          height: 1.35,
          color: scheme.onPrimary,
        ),
      ),
    );
  }

  ImageProvider? _imageProviderFor(String attachment) {
    final cached = _imageProviderCache[attachment];
    if (cached != null) return cached;
    final localPath =
        ImagePickerHelper.extractResolvedLocalPathFromAttachment(attachment);
    if (localPath != null &&
        localPath.isNotEmpty &&
        File(localPath).existsSync()) {
      final provider = FileImage(File(localPath));
      _imageProviderCache[attachment] = provider;
      return provider;
    }
    final bytes = ImagePickerHelper.decodeBase64Image(attachment);
    if (bytes != null) {
      final provider = MemoryImage(bytes);
      _imageProviderCache[attachment] = provider;
      return provider;
    }
    return null;
  }

  Widget _buildImageBubble(BuildContext context, List<String> attachments) {
    return Wrap(
      alignment: WrapAlignment.end,
      spacing: 4,
      runSpacing: 4,
      children: [
        for (var i = 0; i < attachments.length; i++)
          _buildImageThumb(context, attachments, i),
      ],
    );
  }

  Widget _buildImageThumb(
    BuildContext context,
    List<String> attachments,
    int index,
  ) {
    final provider = _imageProviderFor(attachments[index]);
    return GestureDetector(
      onTap: () => _openImageViewer(context, attachments, index),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(12),
        child: Container(
          width: 124,
          height: 124,
          color: Theme.of(context).colorScheme.surfaceContainerHighest,
          child: provider == null
              ? Icon(Icons.broken_image_outlined,
                  color: AppColors.faint(context))
              : Image(
                  image: provider,
                  fit: BoxFit.cover,
                  gaplessPlayback: true,
                ),
        ),
      ),
    );
  }

  void _openImageViewer(
    BuildContext context,
    List<String> attachments,
    int index,
  ) {
    final providers = <ImageProvider>[];
    final flags = <bool>[];
    var initialIndex = 0;
    for (var i = 0; i < attachments.length; i++) {
      final provider = _imageProviderFor(attachments[i]);
      if (provider == null) continue;
      if (i == index) initialIndex = providers.length;
      providers.add(provider);
      flags.add(provider is FileImage);
    }
    if (providers.isEmpty) return;
    unawaited(ImageViewerDialog.show(
      context,
      imageProviders: providers,
      initialIndex: initialIndex,
      isLocalOriginalByPage: flags,
    ));
  }

  IconData _iconForFile(String fileName, String mime) {
    final name = fileName.toLowerCase();
    final m = mime.toLowerCase();
    if (m.startsWith('image/') ||
        RegExp(r'\.(jpg|jpeg|png|gif|webp|bmp|heic|svg)$').hasMatch(name)) {
      return Icons.image_outlined;
    }
    if (m.startsWith('video/') ||
        RegExp(r'\.(mp4|mkv|mov|avi|webm|flv|wmv)$').hasMatch(name)) {
      return Icons.video_file_outlined;
    }
    if (m.startsWith('audio/') ||
        RegExp(r'\.(mp3|m4a|aac|wav|flac|ogg|opus)$').hasMatch(name)) {
      return Icons.audio_file_outlined;
    }
    if (m.contains('pdf') || name.endsWith('.pdf')) {
      return Icons.picture_as_pdf_outlined;
    }
    if (RegExp(r'\.(zip|rar|7z|tar|gz)$').hasMatch(name) ||
        m.contains('zip') ||
        m.contains('rar') ||
        m.contains('compressed')) {
      return Icons.folder_zip_outlined;
    }
    if (name.endsWith('.apk')) return Icons.android;
    if (RegExp(r'\.(doc|docx)$').hasMatch(name)) {
      return Icons.description_outlined;
    }
    if (RegExp(r'\.(xls|xlsx|csv)$').hasMatch(name)) {
      return Icons.table_chart_outlined;
    }
    if (RegExp(r'\.(ppt|pptx)$').hasMatch(name)) {
      return Icons.slideshow_outlined;
    }
    return Icons.insert_drive_file_outlined;
  }

  String _sourceLabel(FileTransferMessageMeta meta) {
    final src = meta.sourceDevice?.trim() ?? '';
    if (src.isEmpty) return '来源未知';
    if (src == _myDeviceName) return '我发出的';
    return '来自 $src';
  }

  Widget _buildFileCard(
    BuildContext context,
    ChatMessage message,
    FileTransferMessageMeta meta,
    int nowMs,
  ) {
    final scheme = Theme.of(context).colorScheme;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final transferId = meta.transferId;
    final downloaded = _service.isTransferDownloaded(transferId);
    final serverGone = _service.isTransferExpiredOnServer(transferId);
    final cardState = resolveFileTransferCardState(
      expiresAt: meta.expiresAt,
      nowMs: nowMs,
      downloaded: downloaded,
      serverGone: serverGone,
    );
    final task = _service.downloadTaskOf(transferId);
    final time = formatFileTransferTime(message.createdAt.millisecondsSinceEpoch);

    Widget statusArea;
    if (cardState == FileTransferCardState.downloaded) {
      final path = task?.destPath;
      statusArea = Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Row(
            children: [
              Icon(Icons.check_circle, size: 16, color: Colors.green),
              SizedBox(width: 4),
              Text(
                '已下载',
                style: TextStyle(
                  fontSize: 12.5,
                  fontWeight: FontWeight.w600,
                  color: Colors.green,
                ),
              ),
            ],
          ),
          if (path != null && path.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(top: 3),
              child: Text(
                path,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 10.5,
                  color: AppColors.faint(context),
                ),
              ),
            ),
        ],
      );
    } else if (cardState == FileTransferCardState.expired) {
      statusArea = Row(
        children: [
          Icon(Icons.event_busy_outlined, size: 16, color: scheme.error),
          const SizedBox(width: 4),
          Text(
            '已过期',
            style: TextStyle(
              fontSize: 12.5,
              fontWeight: FontWeight.w600,
              color: scheme.error,
            ),
          ),
        ],
      );
    } else if (task != null && task.isActive) {
      final pct = (task.progress * 100).clamp(0, 100).floor();
      statusArea = Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          ClipRRect(
            borderRadius: BorderRadius.circular(4),
            child: LinearProgressIndicator(
              value: task.state == FileTransferDownloadState.queued
                  ? 0
                  : task.progress,
              minHeight: 5,
              backgroundColor: scheme.surfaceContainerHighest,
              color: const Color(0xFF0284C7),
            ),
          ),
          const SizedBox(height: 4),
          Row(
            children: [
              Expanded(
                child: Text(
                  task.state == FileTransferDownloadState.queued
                      ? '排队等待下载…'
                      : '下载中 $pct% · '
                          '${formatFileTransferSize(task.received)} / ${formatFileTransferSize(task.total)}',
                  style: const TextStyle(
                    fontSize: 12,
                    color: Color(0xFF0284C7),
                  ),
                ),
              ),
              TextButton(
                style: TextButton.styleFrom(
                  visualDensity: VisualDensity.compact,
                  minimumSize: const Size(0, 30),
                ),
                onPressed: () => unawaited(_service.cancelDownload(transferId)),
                child: const Text('取消', style: TextStyle(fontSize: 12)),
              ),
            ],
          ),
        ],
      );
    } else if (task != null &&
        task.state == FileTransferDownloadState.failed) {
      statusArea = Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            '下载失败：${task.error ?? '未知错误'}',
            style: TextStyle(fontSize: 12, color: scheme.error),
          ),
          Row(
            mainAxisAlignment: MainAxisAlignment.end,
            children: [
              TextButton(
                style: TextButton.styleFrom(
                  visualDensity: VisualDensity.compact,
                  minimumSize: const Size(0, 30),
                ),
                onPressed: () => _service.retryDownload(transferId),
                child: const Text('重试', style: TextStyle(fontSize: 12)),
              ),
              TextButton(
                style: TextButton.styleFrom(
                  visualDensity: VisualDensity.compact,
                  minimumSize: const Size(0, 30),
                ),
                onPressed: () => unawaited(_service.cancelDownload(transferId)),
                child: const Text('移除', style: TextStyle(fontSize: 12)),
              ),
            ],
          ),
        ],
      );
    } else {
      final expiry = formatFileTransferExpiryLabel(meta.expiresAt, nowMs);
      statusArea = Row(
        children: [
          Expanded(
            child: Text(
              '未下载 · $expiry',
              style: TextStyle(
                fontSize: 12,
                color: AppColors.secondary(context),
              ),
            ),
          ),
          FilledButton.icon(
            style: FilledButton.styleFrom(
              backgroundColor: const Color(0xFF0284C7),
              foregroundColor: Colors.white,
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
              minimumSize: const Size(0, 32),
              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(8),
              ),
            ),
            icon: const Icon(Icons.download_outlined, size: 16),
            label: const Text(
              '下载',
              style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600),
            ),
            onPressed: () => unawaited(_downloadFromMessage(message, meta)),
          ),
        ],
      );
    }

    return Padding(
      padding: const EdgeInsets.only(bottom: 10),
      child: Align(
        alignment: Alignment.centerRight,
        child: ConstrainedBox(
          constraints: BoxConstraints(
            maxWidth: MediaQuery.of(context).size.width * 0.88,
          ),
          child: Card(
            margin: EdgeInsets.zero,
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(14),
              side: BorderSide(
                color: isDark
                    ? const Color(0xFF334155)
                    : const Color(0xFFE2E8F0),
              ),
            ),
            child: Padding(
              padding: const EdgeInsets.all(12),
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
                          _iconForFile(meta.fileName, meta.mime),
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
                              meta.fileName,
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
                                  formatFileTransferSize(meta.size),
                                  style: TextStyle(
                                    fontSize: 12,
                                    color: AppColors.secondary(context),
                                  ),
                                ),
                                Text(
                                  _sourceLabel(meta),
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
                          ],
                        ),
                      ),
                    ],
                  ),
                  const Divider(height: 18),
                  statusArea,
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildUploadCard(
    BuildContext context,
    FileTransferUploadTask task,
  ) {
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
        status = '排队上传中…';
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
    return Padding(
      padding: const EdgeInsets.only(bottom: 10),
      child: Align(
        alignment: Alignment.centerRight,
        child: ConstrainedBox(
          constraints: BoxConstraints(
            maxWidth: MediaQuery.of(context).size.width * 0.88,
          ),
          child: Card(
            margin: EdgeInsets.zero,
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(12),
            ),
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
                          style: TextButton.styleFrom(
                            visualDensity: VisualDensity.compact,
                            minimumSize: const Size(0, 30),
                          ),
                          onPressed: () => _service.retryUpload(task.taskId),
                          child: const Text('重试', style: TextStyle(fontSize: 12)),
                        ),
                        TextButton(
                          style: TextButton.styleFrom(
                            visualDensity: VisualDensity.compact,
                            minimumSize: const Size(0, 30),
                          ),
                          onPressed: () =>
                              _service.removeUploadTask(task.taskId),
                          child: const Text('移除', style: TextStyle(fontSize: 12)),
                        ),
                      ] else if (task.isActive)
                        TextButton(
                          style: TextButton.styleFrom(
                            visualDensity: VisualDensity.compact,
                            minimumSize: const Size(0, 30),
                          ),
                          onPressed: () => _service.cancelUpload(task.taskId),
                          child: const Text('取消', style: TextStyle(fontSize: 12)),
                        ),
                    ],
                  ),
                  const SizedBox(height: 8),
                  ClipRRect(
                    borderRadius: BorderRadius.circular(4),
                    child: LinearProgressIndicator(
                      value: barValue,
                      minHeight: 5,
                      backgroundColor: scheme.surfaceContainerHighest,
                      color: const Color(0xFF0284C7),
                    ),
                  ),
                  const SizedBox(height: 6),
                  Text(
                    status,
                    style: TextStyle(
                      fontSize: 12,
                      color:
                          isError ? scheme.error : AppColors.secondary(context),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildInputBar(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return SafeArea(
      top: false,
      child: Container(
        padding: const EdgeInsets.fromLTRB(6, 6, 6, 8),
        decoration: BoxDecoration(
          color: scheme.surface,
          border: Border(top: BorderSide(color: AppColors.divider(context))),
        ),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.end,
          children: [
            IconButton(
              tooltip: '发送图片',
              icon: _pickingImages
                  ? const SizedBox(
                      width: 18,
                      height: 18,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : const Icon(Icons.image_outlined),
              onPressed:
                  _pickingImages ? null : () => unawaited(_pickImagesAndSend()),
            ),
            IconButton(
              tooltip: '发送文件',
              icon: _pickingFiles
                  ? const SizedBox(
                      width: 18,
                      height: 18,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : const Icon(Icons.attach_file),
              onPressed:
                  _pickingFiles ? null : () => unawaited(_pickFilesAndSend()),
            ),
            Expanded(
              child: TextField(
                controller: _textCtrl,
                focusNode: _inputFocus,
                minLines: 1,
                maxLines: 4,
                textInputAction: TextInputAction.newline,
                decoration: InputDecoration(
                  hintText: '输入消息…',
                  isDense: true,
                  filled: true,
                  fillColor: scheme.surfaceContainerHighest,
                  contentPadding: const EdgeInsets.symmetric(
                    horizontal: 12,
                    vertical: 10,
                  ),
                  border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(20),
                    borderSide: BorderSide.none,
                  ),
                ),
              ),
            ),
            const SizedBox(width: 4),
            ValueListenableBuilder<TextEditingValue>(
              valueListenable: _textCtrl,
              builder: (context, value, _) {
                final canSend = value.text.trim().isNotEmpty && !_sendingText;
                return IconButton(
                  tooltip: '发送',
                  icon: const Icon(Icons.send_rounded),
                  color: const Color(0xFF0284C7),
                  onPressed: canSend ? () => unawaited(_sendText()) : null,
                );
              },
            ),
          ],
        ),
      ),
    );
  }
}
