import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:lxai_app/models/chat_message.dart';
import 'package:lxai_app/services/file_transfer_chat.dart';
import 'package:lxai_app/services/file_transfer_service.dart';

/// #69 文件互传聊天式改造的纯函数测试：
/// - ChatMessage.fileTransfer roundtrip（含旧数据兼容 / 永久有效 null）
/// - 过期判定、剩余天数文案、卡片状态优先级
/// - 文件消息元数据解析 / 下载用 FileTransferRecord 构造
void main() {
  group('ChatMessage.fileTransfer roundtrip', () {
    test('文件消息 toMap/fromMap 保留 fileTransfer 全部字段', () {
      final record = FileTransferRecord(
        id: 'a' * 32,
        fileName: '照片 2026.jpg',
        size: 123456,
        mime: 'image/jpeg',
        status: 'ready',
        sha256: 'f' * 64,
        sourceDevice: 'V60',
        createdAt: 1000,
        uploadedAt: 2000,
        expiresAt: 3000,
      );
      final msg = buildFileTransferMessage(
        record: record,
        createdAt: DateTime.fromMillisecondsSinceEpoch(5000),
      );
      expect(msg.id, 'ft_${record.id}');
      expect(msg.sessionId, kFileTransferSessionId);
      expect(msg.sessionId, 'file_transfer');
      expect(msg.role, MessageRole.user);
      expect(msg.content, '照片 2026.jpg');
      expect(msg.status, 'completed');
      expect(msg.isAgentMode, isFalse);

      final map = msg.toMap();
      expect(map['fileTransfer'], isA<Map>());
      final restored = ChatMessage.fromMap(
        Map<String, dynamic>.from(jsonDecode(jsonEncode(map)) as Map),
      );
      expect(restored.sessionId, 'file_transfer');
      expect(restored.content, '照片 2026.jpg');
      expect(restored.fileTransfer, isNotNull);
      expect(restored.fileTransfer!['transferId'], record.id);
      expect(restored.fileTransfer!['fileName'], '照片 2026.jpg');
      expect(restored.fileTransfer!['size'], 123456);
      expect(restored.fileTransfer!['mime'], 'image/jpeg');
      expect(restored.fileTransfer!['sha256'], 'f' * 64);
      expect(restored.fileTransfer!['expiresAt'], 3000);
      expect(restored.fileTransfer!['sourceDevice'], 'V60');
    });

    test('普通消息不写 fileTransfer 键，fromMap 兼容旧数据', () {
      final m = ChatMessage(
        id: 'm1',
        sessionId: 's1',
        role: MessageRole.user,
        content: 'hi',
      );
      expect(m.fileTransfer, isNull);
      expect(m.toMap().containsKey('fileTransfer'), isFalse);
      final restored = ChatMessage.fromMap({
        'id': 'm1',
        'sessionId': 's1',
        'role': 'user',
        'content': 'hi',
      });
      expect(restored.fileTransfer, isNull);
    });

    test('expiresAt / sha256 / sourceDevice 为空（永久有效）也能 roundtrip', () {
      final record = FileTransferRecord(
        id: 'b' * 32,
        fileName: 'x.bin',
        size: 1,
        mime: 'application/octet-stream',
        status: 'ready',
        createdAt: 1,
      );
      final msg = buildFileTransferMessage(record: record);
      final restored = ChatMessage.fromMap(
        Map<String, dynamic>.from(
          jsonDecode(jsonEncode(msg.toMap())) as Map,
        ),
      );
      expect(restored.fileTransfer!['expiresAt'], isNull);
      expect(restored.fileTransfer!['sha256'], isNull);
      expect(restored.fileTransfer!['sourceDevice'], isNull);
    });
  });

  group('过期判定与剩余天数', () {
    const day = kFileTransferDayMs;
    const now = 1000000000000;

    test('永久有效 expiresAt=null', () {
      expect(isFileTransferExpired(null, now), isFalse);
      expect(fileTransferDaysLeft(null, now), isNull);
      expect(formatFileTransferExpiryLabel(null, now), '永久有效');
    });

    test('已过期（now >= expiresAt）', () {
      expect(isFileTransferExpired(now, now), isTrue);
      expect(isFileTransferExpired(now - 1, now), isTrue);
      expect(isFileTransferExpired(now + 1, now), isFalse);
      expect(fileTransferDaysLeft(now, now), 0);
      expect(fileTransferDaysLeft(now - 1000, now), 0);
      expect(formatFileTransferExpiryLabel(now - 1000, now), '已过期');
    });

    test('剩余天数向上取整 / 今天到期 / n天后过期', () {
      expect(fileTransferDaysLeft(now + 1, now), 1);
      expect(fileTransferDaysLeft(now + day - 1, now), 1);
      expect(fileTransferDaysLeft(now + day, now), 1);
      expect(fileTransferDaysLeft(now + day + 1, now), 2);
      expect(fileTransferDaysLeft(now + 90 * day, now), 90);

      expect(formatFileTransferExpiryLabel(now + day ~/ 2, now), '今天到期');
      expect(formatFileTransferExpiryLabel(now + day, now), '1天后过期');
      expect(formatFileTransferExpiryLabel(now + day + 1, now), '2天后过期');
      expect(formatFileTransferExpiryLabel(now + 90 * day, now), '90天后过期');
    });

    test('卡片状态优先级：已下载 > 已过期 > 未下载', () {
      expect(
        resolveFileTransferCardState(
          expiresAt: now - 1,
          nowMs: now,
          downloaded: true,
          serverGone: true,
        ),
        FileTransferCardState.downloaded,
      );
      expect(
        resolveFileTransferCardState(
          expiresAt: now - 1,
          nowMs: now,
          downloaded: false,
          serverGone: false,
        ),
        FileTransferCardState.expired,
      );
      expect(
        resolveFileTransferCardState(
          expiresAt: null,
          nowMs: now,
          downloaded: false,
          serverGone: true,
        ),
        FileTransferCardState.expired,
      );
      expect(
        resolveFileTransferCardState(
          expiresAt: null,
          nowMs: now,
          downloaded: false,
          serverGone: false,
        ),
        FileTransferCardState.available,
      );
      expect(
        resolveFileTransferCardState(
          expiresAt: now + day,
          nowMs: now,
          downloaded: false,
          serverGone: false,
        ),
        FileTransferCardState.available,
      );
    });
  });

  group('元数据解析与下载记录构造', () {
    test('parseFileTransferMeta / fileTransferRecordFromMeta', () {
      final msg = ChatMessage(
        id: 'ft_x',
        sessionId: kFileTransferSessionId,
        role: MessageRole.user,
        content: 'fallback.bin',
        fileTransfer: {
          'transferId': 'c' * 32,
          'fileName': 'a b.txt',
          'size': 42,
          'mime': 'text/plain',
          'sha256': 'aa',
          'expiresAt': 123,
          'sourceDevice': 'Android-x',
        },
      );
      final meta = parseFileTransferMeta(msg)!;
      expect(meta.transferId, 'c' * 32);
      expect(meta.fileName, 'a b.txt');
      expect(meta.size, 42);
      expect(meta.mime, 'text/plain');
      expect(meta.sha256, 'aa');
      expect(meta.expiresAt, 123);
      expect(meta.sourceDevice, 'Android-x');

      final rec = fileTransferRecordFromMeta(meta, createdAt: 1, uploadedAt: 2);
      expect(rec.id, 'c' * 32);
      expect(rec.fileName, 'a b.txt');
      expect(rec.size, 42);
      expect(rec.mime, 'text/plain');
      expect(rec.status, 'ready');
      expect(rec.downloadUrl, isNull);
      expect(rec.expiresAt, 123);
      expect(rec.sha256, 'aa');
      expect(rec.sourceDevice, 'Android-x');
    });

    test('非文件消息 / 缺 transferId 返回 null；空 fileName 回落 content', () {
      final plain = ChatMessage(
        id: 'm',
        sessionId: 's',
        role: MessageRole.user,
        content: 'hi',
      );
      expect(parseFileTransferMeta(plain), isNull);

      final bad = ChatMessage(
        id: 'm',
        sessionId: kFileTransferSessionId,
        role: MessageRole.user,
        content: 'x',
        fileTransfer: {'fileName': 'x'},
      );
      expect(parseFileTransferMeta(bad), isNull);

      final fallback = ChatMessage(
        id: 'm',
        sessionId: kFileTransferSessionId,
        role: MessageRole.user,
        content: 'from-content.txt',
        fileTransfer: {'transferId': 'd' * 32},
      );
      final meta = parseFileTransferMeta(fallback)!;
      expect(meta.fileName, 'from-content.txt');
      expect(meta.mime, 'text/plain');
      expect(meta.sha256, isNull);
      expect(meta.expiresAt, isNull);
      expect(meta.sourceDevice, isNull);
    });

    test('FileTransferRecord.fromJson 解析 expiresAt（数字 / 缺省 null）', () {
      final withExp = FileTransferRecord.fromJson({
        'id': 'a' * 32,
        'fileName': 'a',
        'size': 1,
        'mime': 'x/y',
        'status': 'ready',
        'createdAt': 1,
        'uploadedAt': 2,
        'expiresAt': 999,
      });
      expect(withExp.expiresAt, 999);
      final without = FileTransferRecord.fromJson({
        'id': 'a' * 32,
        'fileName': 'a',
        'size': 1,
        'mime': 'x/y',
        'status': 'ready',
        'createdAt': 1,
      });
      expect(without.expiresAt, isNull);
    });
  });

  test('文本 / 图片消息构建走 file_transfer 会话', () {
    final t = buildFileTransferTextMessage(
      '你好',
      messageId: 'm1',
      createdAt: DateTime.fromMillisecondsSinceEpoch(10),
    );
    expect(t.sessionId, 'file_transfer');
    expect(t.content, '你好');
    expect(t.attachments, isNull);
    expect(t.fileTransfer, isNull);
    expect(t.status, 'completed');
    expect(t.isAgentMode, isFalse);

    final img = buildFileTransferImageMessage(
      ['data:image/png;base64,AAA'],
      messageId: 'm2',
    );
    expect(img.sessionId, 'file_transfer');
    expect(img.content, '');
    expect(img.attachments, ['data:image/png;base64,AAA']);
    expect(img.fileTransfer, isNull);

    expect(isFileTransferSessionId('file_transfer'), isTrue);
    expect(isFileTransferSessionId('file_transfer '), isTrue);
    expect(isFileTransferSessionId('file_transfer2'), isFalse);
    expect(isFileTransferSessionId(null), isFalse);
  });

  test('文本 / 图片消息带发送设备来源，且不被误判为文件卡片', () {
    final t = buildFileTransferTextMessage(
      '来自电脑',
      messageId: 'src-text',
      sourceDevice: 'Windows-ASUS',
    );
    expect(t.fileTransfer, {'sourceDevice': 'Windows-ASUS'});
    expect(parseFileTransferMeta(t), isNull);
    expect(fileTransferMessageSourceDevice(t), 'Windows-ASUS');

    final img = buildFileTransferImageMessage(
      ['data:image/png;base64,AAA'],
      messageId: 'src-img',
      sourceDevice: 'Android-V60',
    );
    expect(img.fileTransfer, {'sourceDevice': 'Android-V60'});
    expect(parseFileTransferMeta(img), isNull);
    expect(fileTransferMessageSourceDevice(img), 'Android-V60');

    expect(isFileTransferComputerSource('Windows-ASUS'), isTrue);
    expect(isFileTransferComputerSource('macOS'), isTrue);
    expect(isFileTransferComputerSource('Linux'), isTrue);
    expect(isFileTransferComputerSource('Android-V60'), isFalse);
    expect(isFileTransferComputerSource('iOS'), isFalse);
    // 来源未知的旧消息默认按手机侧（右）显示。
    expect(isFileTransferComputerSource(null), isFalse);
  });

  group('file_transfer 会话保护（源码约定）', () {
    test('普通会话列表 / 清理入口过滤或保护 file_transfer', () {
      final storage = File('lib/services/storage_service.dart').readAsStringSync();
      expect(storage.contains('!isFileTransferSessionId(s.id)'), isTrue,
          reason: 'getAllSessions 必须过滤 file_transfer');
      expect(storage.contains('if (isFileTransferSessionId(sessionId)) return;'), isTrue,
          reason: 'deleteSession 必须保护 file_transfer（连同消息）');
      expect(storage.contains('getAllMessages({bool includeFileTransfer = false})'), isTrue,
          reason: 'getAllMessages 默认排除 file_transfer 消息');
      expect(storage.contains('isFileTransferSessionId(val[\'sessionId\']?.toString())'), isTrue,
          reason: 'clearAllData / deleteMessage 必须保护 file_transfer 消息');

      final sync = File('lib/services/sync_service.dart').readAsStringSync();
      expect(sync.contains('pendingDeleteIds.remove(kFileTransferSessionId)'), isTrue,
          reason: '会话删除信号不能波及 file_transfer');
      expect(sync.contains('!isFileTransferSessionId(msg.sessionId) &&'), isTrue,
          reason: 'pullAndMergeMessages 不能为 file_transfer 自动建 ChatSession');
      expect(sync.contains('.where((s) => !isFileTransferSessionId(s.id))'), isTrue,
          reason: 'pushSessions / pullSessions / _mergeRemoteSessions 过滤 file_transfer');
      expect(sync.contains('if (isFileTransferSessionId(cleanSessionId)) return false;'), isTrue,
          reason: 'SyncService.deleteSession 不得删除 file_transfer');
      expect(sync.contains('if (isFileTransferSessionId(id)) continue;'), isTrue,
          reason: 'flushRemoteDeletions 跳过 file_transfer 会话删除信号');

      final chat = File('lib/providers/chat_provider.dart').readAsStringSync();
      expect(chat.contains('!isFileTransferSessionId(id) && !known.contains(id)'), isTrue,
          reason: '_rebuildOrphanSessions 不得把 file_transfer 重建成普通会话');
      expect(chat.contains('if (isFileTransferSessionId(sessionId)) return false;'), isTrue,
          reason: 'ChatProvider.deleteSession 保护 file_transfer');
      expect(chat.contains('!_isDshMirrorSession(id) && !isFileTransferSessionId(id)'), isTrue,
          reason: '批量删除过滤 file_transfer');
    });
  });
}
