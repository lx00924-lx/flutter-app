import 'package:hive/hive.dart';
import 'dart:convert';
import 'sync_debug.dart';
import '../models/chat_message.dart';
import '../models/chat_session.dart';
import '../models/app_settings.dart';

class StorageService {
  static final StorageService instance = StorageService._();
  StorageService._();

  String? _scope;
  String get _scopeSuffix => _scope == null ? '' : '_$_scope';
  String get _sessionsBoxName => 'sessions_box$_scopeSuffix';
  String get _messagesBoxName => 'messages_box$_scopeSuffix';
  String get _settingsBoxName => 'settings_box$_scopeSuffix';
  String get _weatherBoxName => 'weather_box$_scopeSuffix';

  /// 最近读过的会话消息解析结果（LRU，最多缓存 [_messageCacheLimit] 个会话）。
  ///
  /// 为什么：`getMessagesForSession` 每次都要遍历整个 messages_box 并逐个
  /// `ChatMessage.fromMap`（DSH 过程消息的 timeline 很大）。切会话、新建会话、
  /// 定时同步会连续读同一个会话好几次，在 UI isolate 上重复解析就是用户看到的卡顿。
  /// 写入 / 删除路径同步维护缓存，保证读到的与落盘一致。
  // 2026-12-30：4 个名额太少，来回切几个会话就会退化成全表解析；扩到 24 个。
  static const int _messageCacheLimit = 24;
  final Map<String, List<ChatMessage>> _messageCache = <String, List<ChatMessage>>{};

  void _cacheSessionMessages(String sessionId, List<ChatMessage> messages) {
    _messageCache.remove(sessionId);
    _messageCache[sessionId] = messages;
    while (_messageCache.length > _messageCacheLimit) {
      // 文件互传会话每次开抽屉都会被读一次，不能让它把正常聊天会话的缓存挤掉。
      final evictKey = _messageCache.keys.firstWhere(
        (id) => id != kFileTransferSessionId,
        orElse: () => _messageCache.keys.first,
      );
      _messageCache.remove(evictKey);
    }
  }

  Box? get _sessionsBox => Hive.isBoxOpen(_sessionsBoxName) ? Hive.box(_sessionsBoxName) : null;
  Box? get _messagesBox => Hive.isBoxOpen(_messagesBoxName) ? Hive.box(_messagesBoxName) : null;
  Box? get _settingsBox => Hive.isBoxOpen(_settingsBoxName) ? Hive.box(_settingsBoxName) : null;
  Box? get _weatherBox => Hive.isBoxOpen(_weatherBoxName) ? Hive.box(_weatherBoxName) : null;

  static String scopeForAccount(String account) {
    // Account names are normalized to lowercase for case-insensitive login identity.
    // UTF-8 hex is reversible and Hive-name safe; distinct normalized accounts cannot collide.
    final bytes = utf8.encode(account.trim().toLowerCase());
    return bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
  }

  Future<void> openAccountScope(String account) async {
    final nextScope = scopeForAccount(account);
    if (nextScope.isEmpty || nextScope == _scope) return;
    await closeAccountScope();
    _messageCache.clear();

    final oldNames = ['sessions_box', 'messages_box', 'settings_box'];
    final newNames = [
      'sessions_box_$nextScope',
      'messages_box_$nextScope',
      'settings_box_$nextScope',
      // 天气快照按账号隔离存放（离线时显示上次缓存）；没有旧版无后缀箱子，不参与下面的迁移复制。
      'weather_box_$nextScope',
    ];
    await Future.wait([
      for (final name in newNames)
        if (!Hive.isBoxOpen(name)) Hive.openBox(name),
    ]);

    // The pre-scope boxes belong to the sole historical user of this installation.
    // Persist each copied key in the destination box before marking it migrated. If
    // interrupted, the next run idempotently repeats puts by key, never duplicates data.
    const migrationMarker = 'box_scope_migrated_v1';
    final authBox = Hive.isBoxOpen('auth_box') ? Hive.box('auth_box') : null;
    final migrationAlreadyDone = authBox?.get(migrationMarker) == true;
    var legacyKeyCount = 0;
    var copiedKeyCount = 0;
    if (!migrationAlreadyDone) {
      for (var i = 0; i < oldNames.length; i++) {
        final oldName = oldNames[i];
        if (!await Hive.boxExists(oldName)) continue;
        final source = Hive.isBoxOpen(oldName) ? Hive.box(oldName) : await Hive.openBox(oldName);
        final destination = Hive.box(newNames[i]);
        final keys = source.keys.toList();
        legacyKeyCount += keys.length;
        for (final key in keys) {
          if (!destination.containsKey(key)) {
            await destination.put(key, source.get(key));
            copiedKeyCount++;
          }
        }
      }
      await authBox?.put(migrationMarker, true);
    }
    _scope = nextScope;
    final migrationStatus = migrationAlreadyDone ? 'already-done' : 'completed';
    SyncDebug.log(
      'openAccountScope: scope=$nextScope, migration=$migrationStatus, '
      'legacyKeys=$legacyKeyCount, copiedKeys=$copiedKeyCount',
    );
  }

  Future<void> closeAccountScope() async {
    final names = [_sessionsBoxName, _messagesBoxName, _settingsBoxName, _weatherBoxName];
    for (final name in names) {
      if (Hive.isBoxOpen(name)) await Hive.box(name).close();
    }
    _messageCache.clear();
    _scope = null;
  }

  // --- 天气快照缓存（#78/#66）---
  //
  // 只存最近一次服务器返回的完整快照（含位置、天气、AQI），用于断网 / 冷启动时先显示上次结果。
  // 用 JSON 字符串存：Hive 对嵌套 Map 的类型转换容易把 int 变 double，解码后统一由模型归一。
  Future<void> saveWeatherCache(Map<String, dynamic> snapshot) async {
    final box = _weatherBox;
    if (box == null) return;
    await box.put('snapshot', jsonEncode(snapshot));
  }

  Map<String, dynamic>? readWeatherCache() {
    final box = _weatherBox;
    if (box == null) return null;
    final raw = box.get('snapshot');
    if (raw is! String || raw.isEmpty) return null;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is Map) return Map<String, dynamic>.from(decoded);
    } catch (_) {
      // 缓存坏了就当没有，等下一次刷新覆盖
    }
    return null;
  }

  Future<void> clearWeatherCache() async {
    final box = _weatherBox;
    if (box == null) return;
    await box.delete('snapshot');
  }

  // --- 会话相关 ---
  List<ChatSession> getAllSessions() {
    final box = _sessionsBox;
    if (box == null) return [];
    final List<ChatSession> list = [];
    for (var key in box.keys) {
      final keyStr = key?.toString().trim() ?? '';
      if (keyStr.isEmpty) continue; // 坚决跳过空 session 键
      final val = box.get(key);
      if (val != null) {
        try {
          ChatSession? s;
          if (val is Map) {
            s = ChatSession.fromMap(val);
          } else if (val is String) {
            s = ChatSession.fromJson(val);
          }
          if (s != null &&
              s.id.trim().isNotEmpty &&
              !isFileTransferSessionId(s.id)) {
            list.add(s);
          }
        } catch (_) {}
      }
    }
    list.sort((a, b) => b.updatedAt.compareTo(a.updatedAt));
    return list;
  }

  /// 清除本地所有无关联 session 或 sessionId 为空的孤儿残留数据
  Future<void> cleanOrphanData() async {
    final sBox = _sessionsBox;
    if (sBox != null) {
      final invalidKeys = sBox.keys.where((k) => k == null || k.toString().trim().isEmpty).toList();
      for (var k in invalidKeys) {
        await sBox.delete(k);
      }
    }
    final mBox = _messagesBox;
    if (mBox != null) {
      final orphanKeys = <dynamic>[];
      for (var key in mBox.keys) {
        final val = mBox.get(key);
        if (val == null) {
          orphanKeys.add(key);
        } else if (val is Map) {
          final sId = (val['sessionId'] ?? '').toString().trim();
          if (sId.isEmpty) {
            orphanKeys.add(key);
          }
        }
      }
      if (orphanKeys.isNotEmpty) {
        await mBox.deleteAll(orphanKeys);
      }
    }
    _messageCache.clear();
  }

  Future<void> saveSession(ChatSession session) async {
    final box = _sessionsBox;
    if (box != null) {
      await box.put(session.id, session.toMap());
    }
  }

  Future<void> deleteSession(String sessionId) async {
    // #69：文件互传专用会话不属于普通会话，任何普通会话清理都不许碰它（连同它的消息）。
    if (isFileTransferSessionId(sessionId)) return;
    _messageCache.remove(sessionId);
    final sBox = _sessionsBox;
    if (sBox != null) {
      await sBox.delete(sessionId);
    }
    // 级联删除该会话的所有消息
    final mBox = _messagesBox;
    if (mBox != null) {
      final keysToDelete = <dynamic>[];
      for (var key in mBox.keys) {
        final msg = mBox.get(key);
        if (msg != null && msg['sessionId'] == sessionId) {
          keysToDelete.add(key);
        }
      }
      await mBox.deleteAll(keysToDelete);
    }
  }

  bool hasSession(String sessionId) {
    if (isFileTransferSessionId(sessionId)) return false;
    final box = _sessionsBox;
    return box != null && box.containsKey(sessionId);
  }

  // --- 消息相关 ---
  List<ChatMessage> getMessagesForSession(String sessionId) {
    final cached = _messageCache.remove(sessionId);
    if (cached != null) {
      // LRU 置新：刚读过的会话下次切换回来直接命中
      _messageCache[sessionId] = cached;
      // 返回列表副本：调用方会 removeWhere / sort，不能动到缓存本身；
      // 里面的 ChatMessage 对象与缓存共享，写入路径会按 id 同步替换。
      return List<ChatMessage>.of(cached);
    }
    final box = _messagesBox;
    if (box == null) return [];
    final List<ChatMessage> list = [];
    for (var key in box.keys) {
      final val = box.get(key);
      if (val is Map && val['sessionId'] == sessionId) {
        try {
          list.add(ChatMessage.fromMap(val));
        } catch (_) {}
      }
    }
    list.sort((a, b) => a.createdAt.compareTo(b.createdAt));
    _cacheSessionMessages(sessionId, list);
    return List<ChatMessage>.of(list);
  }

  Future<void> saveMessage(ChatMessage message) async {
    final box = _messagesBox;
    if (box == null) return;
    final map = message.toMap();
    // Hive 的 put 会先改内存里的箱再等落盘；缓存也必须在 await 之前更新，
    // 否则同一帧里紧接着的 getMessagesForSession 会命中旧缓存（比读箱还旧）。
    _applyMessageToCache(message);
    try {
      await box.put(message.id, map);
    } catch (_) {
      // 写盘失败：缓存里先反映出来的“成功”状态不能留着，清掉让下次读取回源
      _messageCache.clear();
      rethrow;
    }
  }

  /// 批量保存消息：一次 Hive putAll + 逐个维护内存缓存，失败同样清缓存回源。
  Future<void> saveMessagesBatch(List<ChatMessage> messages) async {
    if (messages.isEmpty) return;
    final box = _messagesBox;
    if (box == null) return;
    final batch = <String, dynamic>{};
    for (final message in messages) {
      batch[message.id] = message.toMap();
      _applyMessageToCache(message);
    }
    try {
      await box.putAll(batch);
    } catch (_) {
      _messageCache.clear();
      rethrow;
    }
  }

  void _applyMessageToCache(ChatMessage message) {
    final cached = _messageCache[message.sessionId];
    if (cached == null) return;
    final idx = cached.indexWhere((m) => m.id == message.id);
    if (idx >= 0) {
      final orderChanged = cached[idx].createdAt != message.createdAt;
      cached[idx] = message;
      if (orderChanged) {
        cached.sort((a, b) => a.createdAt.compareTo(b.createdAt));
      }
    } else {
      // 按 createdAt 插入，避免同步一次导入多条时每条都整表排序
      var insertAt = cached.length;
      while (insertAt > 0 && cached[insertAt - 1].createdAt.isAfter(message.createdAt)) {
        insertAt--;
      }
      cached.insert(insertAt, message);
    }
  }

  /// 消息库里出现过的所有 sessionId（含**没有任何会话指向**的那些）。
  ///
  /// 用途：把"孤儿的消息"重新接回会话。会话被误删时，聊天记录有可能还躺在
  /// messages_box 里 —— 没有会话指向它，界面上就一条都看不见，用户以为数据没了。
  /// 这个方法是那条找回路径的起点（见 ChatProvider._rebuildOrphanSessions）。
  Set<String> getAllSessionIdsFromMessages() {
    final box = _messagesBox;
    final ids = <String>{};
    if (box == null) return ids;
    for (var key in box.keys) {
      final val = box.get(key);
      if (val is Map) {
        final sid = (val['sessionId'] ?? '').toString().trim();
        if (sid.isNotEmpty) ids.add(sid);
      }
    }
    return ids;
  }

  bool hasMessage(String messageId) {
    final box = _messagesBox;
    return box != null && box.containsKey(messageId);
  }

  /// 按 id 取本地消息（取不到返回 null）。漫游对账要用它比较"哪边的版本更有内容"。
  ChatMessage? getMessageById(String messageId) {
    final box = _messagesBox;
    if (box == null) return null;
    final val = box.get(messageId);
    if (val is Map) {
      try {
        return ChatMessage.fromMap(val);
      } catch (_) {
        return null;
      }
    }
    return null;
  }

  Future<void> deleteMessage(String messageId) async {
    final box = _messagesBox;
    if (box != null) {
      final raw = box.get(messageId);
      if (raw is Map && isFileTransferSessionId(raw['sessionId']?.toString())) {
        return;
      }
    }
    for (final list in _messageCache.values) {
      list.removeWhere((m) => m.id == messageId);
    }
    if (box != null) {
      try {
        await box.delete(messageId);
      } catch (_) {
        // 删除落盘失败：同样不能留下“已删掉”的缓存，清掉回源
        _messageCache.clear();
        rethrow;
      }
    }
  }

  /// 所有普通聊天消息。默认排除 #69 文件互传专用会话的消息（它有自己的聊天页）。
  List<ChatMessage> getAllMessages({bool includeFileTransfer = false}) {
    final box = _messagesBox;
    if (box == null) return [];
    final List<ChatMessage> list = [];
    for (var key in box.keys) {
      final val = box.get(key);
      if (val != null) {
        try {
          if (val is Map &&
              (includeFileTransfer ||
                  !isFileTransferSessionId(val['sessionId']?.toString()))) {
            list.add(ChatMessage.fromMap(val));
          }
        } catch (_) {}
      }
    }
    list.sort((a, b) => b.createdAt.compareTo(a.createdAt));
    return list;
  }

  int getMessageCountForSession(String sessionId) {
    final cached = _messageCache[sessionId];
    if (cached != null) return cached.length;
    final box = _messagesBox;
    if (box == null) return 0;
    int count = 0;
    for (var key in box.keys) {
      final val = box.get(key);
      if (val is Map && val['sessionId'] == sessionId) {
        count++;
      }
    }
    return count;
  }

  /// 导出指定会话列表的数据（选中的会话 + 对应消息）
  Map<String, dynamic> exportSelectedSessions(List<String> sessionIds) {
    final allSessions = getAllSessions().where((s) => sessionIds.contains(s.id)).toList();
    final allMessages = getAllMessages().where((m) => sessionIds.contains(m.sessionId)).toList();
    return {
      'version': '1.0.0',
      'exportTime': DateTime.now().toIso8601String(),
      'sessions': allSessions.map((s) => s.toMap()).toList(),
      'messages': allMessages.map((m) => m.toMap()).toList(),
    };
  }

  /// 导出全部对话数据（会话 + 消息）
  Map<String, dynamic> exportAllData() {
    final sessions = getAllSessions();
    final allMessages = getAllMessages();
    return {
      'version': '1.0.0',
      'exportTime': DateTime.now().toIso8601String(),
      'sessions': sessions.map((s) => s.toMap()).toList(),
      'messages': allMessages.map((m) => m.toMap()).toList(),
    };
  }

  /// 导入并合并备份数据
  Future<int> importData(Map<String, dynamic> data) async {
    int importedCount = 0;
    final sessionsData = data['sessions'] as List?;
    final messagesData = data['messages'] as List?;
    if (sessionsData != null) {
      for (var s in sessionsData) {
        if (s is Map) {
          final session = ChatSession.fromMap(s);
          await saveSession(session);
        }
      }
    }
    if (messagesData != null) {
      for (var m in messagesData) {
        if (m is Map) {
          final message = ChatMessage.fromMap(m);
          await saveMessage(message);
          importedCount++;
        }
      }
    }
    return importedCount;
  }

  Future<void> clearAllData() async {
    // #69：清空普通聊天数据时保留文件互传专用会话的消息。
    final keep = <String, dynamic>{};
    final mBox = _messagesBox;
    if (mBox != null) {
      for (final key in mBox.keys) {
        final val = mBox.get(key);
        if (val is Map && isFileTransferSessionId(val['sessionId']?.toString())) {
          keep[key.toString()] = val;
        }
      }
    }
    _messageCache.clear();
    final sBox = _sessionsBox;
    if (sBox != null) await sBox.clear();
    if (mBox != null) {
      await mBox.clear();
      if (keep.isNotEmpty) {
        await mBox.putAll(keep);
      }
    }
  }

  // --- 离线待删除会话队列 (Pending Deletions Queue) ---
  /// 上次从云端拉消息拉到了第几个（服务端的 seq，1 开始，0 = 还没拉过）。
  ///
  /// 用途：只在**增量拉取**时作为游标传给 `/api/messages/:userId?afterSeq=N`，
  /// 这样每轮只传"上次之后新增的那几条"，而不是把整张消息表（现在 4.1MB）重传一遍。
  ///
  /// ⚠️ 它**只**用来回答"还有哪些没拿过"，**绝不用来判断谁被删了** ——
  /// 删除必须由明确的删除指令驱动（2026-10-22 误删事故的教训）。
  /// 所以这个值算错最多导致"多拉一次"，不会导致数据丢失。
  int getLastSyncedSeq() {
    final box = _settingsBox;
    if (box == null) {
      SyncDebug.log('getLastSyncedSeq: settings_box 为 null（box 没打开？）');
      return 0;
    }
    try {
      final v = box.get('last_synced_seq');
      if (v is int) return v;
      if (v is num) return v.toInt();
      if (v is String) return int.tryParse(v) ?? 0;
    } catch (_) {}
    return 0;
  }

  Future<void> setLastSyncedSeq(int seq) async {
    final box = _settingsBox;
    if (box == null) {
      SyncDebug.log('setLastSyncedSeq($seq): settings_box 为 null，写不进去');
      return;
    }
    if (seq < 0) return;
    try {
      final current = getLastSyncedSeq();
      SyncDebug.log('setLastSyncedSeq($seq): current=$current');
      // 只增不减 —— 但**允许重置为 0**。
      //
      // 0 是"重新全量拉"的显式信号：服务端的 seq 是数组下标+1，删消息会让它回退
      // （用户删光后 210 条变 4 条），这时旧游标 212 会把所有消息永久过滤掉。
      // 调用方发现回退后置 0，下一轮走全量重拉一遍（重复保存是幂等的）。
      // 注意要把 0 真正写进 box：直接 return 的话旧值还在，等于没重置。
      if (seq > current) {
        await box.put('last_synced_seq', seq);
        SyncDebug.log('setLastSyncedSeq($seq): 已写入，回读=${getLastSyncedSeq()}');
      } else if (seq == 0 && current > 0) {
        await box.put('last_synced_seq', 0);
        SyncDebug.log('setLastSyncedSeq(0): 强制重置（seq 回退保护），回读=${getLastSyncedSeq()}');
      }
    } catch (e) {
      SyncDebug.log('setLastSyncedSeq($seq) 抛异常: $e');
    }
  }

  List<String> getPendingDeleteSessionIds() {
    final box = _settingsBox;
    if (box == null) return [];
    try {
      final list = box.get('pending_delete_session_ids');
      if (list is List) {
        return list.map((e) => e.toString()).toList();
      }
    } catch (_) {}
    return [];
  }

  Future<void> addPendingDeleteSessionId(String sessionId) async {
    final box = _settingsBox;
    if (box == null || sessionId.trim().isEmpty) return;
    try {
      final current = getPendingDeleteSessionIds();
      if (!current.contains(sessionId)) {
        current.add(sessionId);
        await box.put('pending_delete_session_ids', current);
      }
    } catch (_) {}
  }

  Future<void> removePendingDeleteSessionId(String sessionId) async {
    final box = _settingsBox;
    if (box == null) return;
    try {
      final current = getPendingDeleteSessionIds();
      if (current.remove(sessionId)) {
        await box.put('pending_delete_session_ids', current);
      }
    } catch (_) {}
  }

  // --- 离线待推送消息队列 (Pending Push Queue) ---
  //
  // 为什么需要它：推送失败以前**只打一行 debugPrint**（`pushMessages` 的 catch），
  // 于是"服务器没开时发的消息"就永远上不了云 —— 本地看得见、另一端永远看不到。
  // 这里记下"推失败的 message id"，等同步时按 id 从本地重新取出来补推。
  //
  // 刻意**只记本机自己推失败的 id**，而不是"服务端没有的本地消息全都补推"：
  // 后者会把另一台设备上已经删掉的消息又推回去（复活）。只补自己推失败的，
  // 语义上一定是"这条从没上过云"，不可能与删除冲突。
  List<String> getPendingPushMessageIds() {
    final box = _settingsBox;
    if (box == null) return [];
    try {
      final list = box.get('pending_push_message_ids');
      if (list is List) {
        return list.map((e) => e.toString()).toList();
      }
    } catch (_) {}
    return [];
  }

  Future<void> addPendingPushMessageIds(Iterable<String> messageIds) async {
    final box = _settingsBox;
    if (box == null) return;
    final add = messageIds.map((e) => e.trim()).where((e) => e.isNotEmpty).toList();
    if (add.isEmpty) return;
    try {
      final current = getPendingPushMessageIds();
      var changed = false;
      for (final id in add) {
        if (!current.contains(id)) {
          current.add(id);
          changed = true;
        }
      }
      if (changed) await box.put('pending_push_message_ids', current);
    } catch (_) {}
  }

  Future<void> removePendingPushMessageIds(Iterable<String> messageIds) async {
    final box = _settingsBox;
    if (box == null) return;
    try {
      final current = getPendingPushMessageIds();
      var changed = false;
      for (final id in messageIds) {
        if (current.remove(id)) changed = true;
      }
      if (changed) await box.put('pending_push_message_ids', current);
    } catch (_) {}
  }

  // --- 设置补推标记 ---
  //
  // `pushSettings` 失败以前同样没人管（`_pushSettingsGated` 只返回 false），
  // 服务器没开时改的设置就一直躺在本地。用一个持久标记记着"还没推上去"，
  // 等同步时补推一次。设置是"最新状态覆盖"语义，所以只需要一个布尔量。
  bool get pendingSettingsPush {
    final box = _settingsBox;
    if (box == null) return false;
    try {
      return box.get('pending_settings_push') == true;
    } catch (_) {
      return false;
    }
  }

  Future<void> setPendingSettingsPush(bool pending) async {
    final box = _settingsBox;
    if (box == null) return;
    try {
      await box.put('pending_settings_push', pending);
    } catch (_) {}
  }

  // --- 设置持久化 ---
  AppSettings loadSettings() {
    try {
      final box = _settingsBox;
      if (box != null) {
        final val = box.get('app_settings');
        if (val != null && val is Map) {
          return AppSettings.fromMap(val);
        }
      }
    } catch (_) {}
    return AppSettings();
  }

  AppSettings? loadSettingsFromBox(Box box) {
    try {
      final val = box.get('app_settings');
      if (val is Map) return AppSettings.fromMap(val);
    } catch (_) {}
    return null;
  }

  /// 读**当前已打开 scope** 的账号设置；没开 scope、或那个箱里还没有设置时返回 null。
  ///
  /// 为什么不能用 `auth_box` 顶替：`auth_box` 存的是「最后一次登录时的整份设置」，
  /// 换账号之后那份还是**上一个账号**的。启动流程里 `openAccountScope()` 只负责
  /// 打开箱，不会替换 `SettingsProvider._settings` —— 所以启动时必须优先读这里。
  AppSettings? loadSettingsFromCurrentScope() {
    final box = _settingsBox;
    if (box == null) return null;
    return loadSettingsFromBox(box);
  }

  /// 往 `auth_box` 里存一份「机器级字段 + 登录态」。
  ///
  /// ⚠️ 2026-11-23 改：以前这里存的是**整份设置**（`settings.toMap()`），
  /// 连四个图片字段的 base64 一起写进去，手机端那一箱能到 9.8 MB。
  /// 而它唯一的用途是启动时给 [_defaultsForCurrentAccount] 当输入 ——
  /// 那边只读 customDataPath / harnessServiceUrl / isLoggedIn /
  /// loginAccount / clientSessionId / sessionVersion 六个字段。
  /// 所以现在**保留完整 map 结构**（免得别的路径读缺字段），只把四个图片字段清空。
  ///
  /// 为什么不清成「只留六个键」：`AppSettings.fromMap` 对每个字段都有默认值，
  /// 理论上缺了也不会崩；但 `toMap()` 里若有任意一个键被别处直接读取，
  /// 少键就会走到默认分支，产生「看起来正常、其实悄悄变了」的行为 —— 不值这个险。
  Future<void> saveAuthSettings(AppSettings settings) async {
    try {
      if (Hive.isBoxOpen('auth_box')) {
        final map = settings.toMap();
        // 图片 base64 是这一箱体积的全部来源；auth_box 永远不需要它们。
        map['customBackground'] = '';
        map['userAvatar'] = '';
        map['aiAvatar'] = '';
        map['splashImage'] = '';
        await Hive.box('auth_box').put('app_settings', map);
      }
    } catch (_) {}
  }

  Future<void> saveSettings(AppSettings settings) async {
    try {
      final box = _settingsBox;
      if (box != null) {
        await box.put('app_settings', settings.toMap());
      }
      await saveAuthSettings(settings);
    } catch (_) {}
  }
}
