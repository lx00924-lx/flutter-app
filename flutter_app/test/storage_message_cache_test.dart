import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:hive/hive.dart';
import 'package:lxai_app/models/chat_message.dart';
import 'package:lxai_app/services/storage_service.dart';

void main() {
  late Directory tmp;
  final storage = StorageService.instance;

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('lxai_storage_cache_test');
    Hive.init(tmp.path);
    await storage.openAccountScope('cache_test');
  });

  tearDown(() async {
    await storage.closeAccountScope();
    await Hive.close();
    if (tmp.existsSync()) tmp.deleteSync(recursive: true);
  });

  test('getMessagesForSession 命中缓存且写入/删除同步维护', () async {
    final base = DateTime(2026, 12, 28, 10);
    final a = ChatMessage(id: 'a', sessionId: 's1', role: MessageRole.user, content: 'a', createdAt: base);
    final b = ChatMessage(
      id: 'b',
      sessionId: 's1',
      role: MessageRole.assistant,
      content: 'b',
      createdAt: base.add(const Duration(seconds: 1)),
    );
    final other = ChatMessage(id: 'c', sessionId: 's2', role: MessageRole.user, content: 'c', createdAt: base);
    await storage.saveMessage(a);
    await storage.saveMessage(b);
    await storage.saveMessage(other);

    final first = storage.getMessagesForSession('s1');
    expect(first.map((m) => m.id), ['a', 'b']);

    // 返回的是列表副本：调用方改动列表结构不影响缓存
    first.removeLast();
    expect(storage.getMessagesForSession('s1').map((m) => m.id), ['a', 'b']);

    // 更新已缓存消息：读到的必须是新内容
    final bUpdated = ChatMessage(
      id: 'b',
      sessionId: 's1',
      role: MessageRole.assistant,
      content: 'b2',
      createdAt: base.add(const Duration(seconds: 1)),
    );
    await storage.saveMessage(bUpdated);
    expect(storage.getMessagesForSession('s1').last.content, 'b2');

    // 新增更早的消息：缓存按时间排序
    final older = ChatMessage(
      id: 'old',
      sessionId: 's1',
      role: MessageRole.user,
      content: 'old',
      createdAt: base.subtract(const Duration(seconds: 5)),
    );
    await storage.saveMessage(older);
    expect(storage.getMessagesForSession('s1').map((m) => m.id), ['old', 'a', 'b']);

    // 删除消息同步移出缓存
    await storage.deleteMessage('a');
    expect(storage.getMessagesForSession('s1').map((m) => m.id), ['old', 'b']);
    expect(storage.getMessageCountForSession('s1'), 2);

    // 删除会话清掉缓存
    await storage.deleteSession('s1');
    expect(storage.getMessagesForSession('s1'), isEmpty);
    expect(storage.getMessagesForSession('s2').map((m) => m.id), ['c']);
  });

  test('LRU 淘汰：超过 24 个会话后最久未读的重新从磁盘解析', () async {
    final base = DateTime(2026, 12, 28, 11);
    final ids = List<String>.generate(25, (i) => 's$i');
    for (final sid in ids) {
      await storage.saveMessage(ChatMessage(
        id: 'm_$sid',
        sessionId: sid,
        role: MessageRole.user,
        content: sid,
        createdAt: base,
      ));
    }

    final aFirst = storage.getMessagesForSession(ids.first).single;
    for (final sid in ids.skip(1)) {
      storage.getMessagesForSession(sid);
    }
    // s0 是最久未读，读最后一个会话时已被淘汰：再读必须重新 fromMap（新对象）
    final aSecond = storage.getMessagesForSession(ids.first).single;
    expect(identical(aFirst, aSecond), isFalse);
    // 刚读过的 s0 在缓存里：再读命中同一对象
    final aThird = storage.getMessagesForSession(ids.first).single;
    expect(identical(aSecond, aThird), isTrue);

    // 计数优先走缓存
    expect(storage.getMessageCountForSession(ids.first), 1);
  });
}
