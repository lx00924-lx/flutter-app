import 'dart:async';

import 'package:flutter/foundation.dart';

import '../models/chat_message.dart';
import '../utils/image_picker_helper.dart';
import 'image_storage_service.dart';
import 'sync_service.dart';

/// #17 跨端原图：把别的设备发来的图片原图按 mediaId 取回本机。
///
/// 触发点是「当前会话的消息列表」——拉取/切换会话后调用 [prefetchForMessages]，
/// 把带 `#mediaId=` 但本机还没有原图文件的附件逐个下载到持久 images 目录
/// （`media_<sha256>.<ext>`）。下载完 [ImagePickerHelper.extractResolvedLocalPathFromAttachment]
/// 就能解析到文件，气泡里的「原图」标记、查看器放大、保存到相册全部自动生效。
class MediaSyncService {
  MediaSyncService._();

  static final MediaSyncService instance = MediaSyncService._();

  final Set<String> _inFlight = <String>{};

  /// 扫描一批消息，后台补拉缺的原图。有任一张下载成功返回 true。
  Future<bool> prefetchForMessages(
    List<ChatMessage> messages, {
    required String userId,
    required String clientSessionId,
  }) async {
    if (userId.trim().isEmpty) return false;
    final wanted = <String>[];
    for (final m in messages) {
      final atts = m.attachments;
      if (atts == null) continue;
      for (final att in atts) {
        if (!att.startsWith('data:image/')) continue;
        final mediaId = ImagePickerHelper.extractMediaIdFromAttachment(att);
        if (mediaId == null) continue;
        if (ImageStorageService.instance.resolveMediaPathSync(mediaId) != null) continue;
        if (_inFlight.contains(mediaId) || wanted.contains(mediaId)) continue;
        wanted.add(mediaId);
      }
    }
    if (wanted.isEmpty) return false;
    var any = false;
    for (final id in wanted) {
      if (_inFlight.contains(id)) continue;
      _inFlight.add(id);
      try {
        final bytes = await SyncService.instance.fetchMediaOriginal(
          userId: userId,
          clientSessionId: clientSessionId,
          mediaId: id,
        );
        if (bytes != null && bytes.isNotEmpty) {
          final path = await ImageStorageService.instance.saveMediaBytes(id, bytes);
          if (path != null) any = true;
        }
      } catch (e) {
        debugPrint('[MediaSync] 预取原图失败: $e');
      } finally {
        _inFlight.remove(id);
      }
    }
    return any;
  }
}
