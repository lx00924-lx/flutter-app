import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// 守住「两个 Android 权限必须各自独立申请」这条约定。
///
/// ## 为什么这个测试存在（2026-12-01，我自己引入又自己踩到的 bug）
///
/// 修「选择本地歌曲有问题」时加了权限申请。第一版写成：
///
/// ```dart
/// try {
///   final status = await Permission.audio.request();   // Android 13+
///   if (status.isGranted) return true;
///   final storage = await Permission.storage.request(); // 兜底
///   ...
/// } catch (e) {
///   return false;   // ← 异常时直接返回，兜底永远轮不到执行
/// }
/// ```
///
/// 问题：`READ_MEDIA_AUDIO`（`Permission.audio`）是 **Android 13 / SDK 33**
/// 才引入的。用户的 V60 是 **Android 12 / SDK 31**，那里请求它可能抛异常 ——
/// 而异常会被最外层 catch 吃掉、直接返回 false，`Permission.storage`
/// **一次都不会被尝试**。
///
/// 表现就是：在他手机上永远拿不到权限，提示还说「没有读取音频的权限」。
/// 修法是把两个权限拆成各自独立的 `_tryPermission(...)` 调用。
///
/// ## 这个测试能做什么
///
/// 它检查**结构**：两个权限必须在两个独立的调用表达式里，不能串在同一个
/// try 块内。这样第一个失败/抛异常时，第二个仍然会被执行。
///
/// 它不能证明运行时一定拿到权限（那要真机），但能挡住"为了简洁把两步合并"
/// 这个最可能的回退。
void main() {
  String stripComments(String src) {
    final out = <String>[];
    var inBlock = false;
    for (final raw in src.split('\n')) {
      final line = raw.trim();
      if (inBlock) {
        if (line.contains('*/')) inBlock = false;
        continue;
      }
      if (line.startsWith('/*')) {
        if (!line.contains('*/')) inBlock = true;
        continue;
      }
      if (line.startsWith('//') || line.startsWith('///')) continue;
      out.add(raw);
    }
    return out.join('\n');
  }

  /// 取某个方法从签名到配对右花括号的整个方法体。
  String methodBody(String code, String signature) {
    final idx = code.indexOf(signature);
    if (idx < 0) return '';
    final open = code.indexOf('{', idx);
    if (open < 0) return '';
    var depth = 0;
    for (var i = open; i < code.length; i++) {
      if (code[i] == '{') depth++;
      if (code[i] == '}') {
        depth--;
        if (depth == 0) return code.substring(idx, i + 1);
      }
    }
    return code.substring(idx);
  }

  group('Android 读音频权限申请', () {
    late String code;
    late String body;

    setUp(() {
      const path = 'lib/services/music_library_service.dart';
      final f = File(path);
      expect(f.existsSync(), isTrue, reason: '找不到 $path');
      code = stripComments(f.readAsStringSync());
      body = methodBody(code, 'Future<bool> ensureAudioPermission');
    });

    test('两个权限各自独立申请（audio 失败后仍会试 storage）', () {
      expect(body, isNotEmpty, reason: '找不到 ensureAudioPermission 方法体');

      // 两个权限都必须出现，且都是通过 _tryPermission(...) 调用的 ——
      // 这样它们各自有独立的 try/catch，互不吞掉。
      expect(
        body.contains('_tryPermission(() => Permission.audio)'),
        isTrue,
        reason: '没有独立申请 Permission.audio。\n'
            'Android 13+ 用 READ_MEDIA_AUDIO，必须申请。',
      );
      expect(
        body.contains('_tryPermission(() => Permission.storage)'),
        isTrue,
        reason: '没有独立申请 Permission.storage。\n'
            '用户的 V60 是 Android 12（SDK 31），那里没有 READ_MEDIA_AUDIO，'
            '必须靠 READ_EXTERNAL_STORAGE 兜底。',
      );
    });

    test('两个权限不许直接裸调 .request()（那会绕过独立 try）', () {
      // 如果哪天有人写成 `Permission.audio.request()` 直接调用，
      // 就说明又回到"串在一个 try 里"的写法了 —— 那正是这次的 bug。
      final bare = RegExp(r'Permission\.(audio|storage)\.request\(\)')
          .allMatches(body);
      expect(
        bare,
        isEmpty,
        reason: 'ensureAudioPermission 里出现了裸的 `Permission.xxx.request()`。\n'
            '请改用 _tryPermission(() => Permission.xxx)：\n'
            '直接调的话，第一个权限抛异常会吞掉第二个的机会'
            '（Android 12 上请求 READ_MEDIA_AUDIO 就可能抛）。',
      );
    });

    test('_tryPermission 自己把异常吞在内部（不外抛）', () {
      final pbody = methodBody(code, 'Future<bool> _tryPermission');
      expect(pbody, isNotEmpty, reason: '找不到 _tryPermission 方法体');
      expect(pbody.contains('catch'), isTrue,
          reason: '_tryPermission 必须自己 catch 异常。\n'
              '否则一个权限抛异常会中断整个申请流程。');
      expect(pbody.contains('return false'), isTrue,
          reason: '_tryPermission 在异常分支应返回 false（"这个权限拿不到"），'
              '让调用方继续试下一个。');
    });

    test('永久拒绝要单独识别（否则会反复弹窗又被系统忽略）', () {
      final pbody = methodBody(code, 'Future<bool> _tryPermission');
      expect(
        pbody.contains('isPermanentlyDenied'),
        isTrue,
        reason: '_tryPermission 没有处理 isPermanentlyDenied。\n'
            '永久拒绝时 request() 不会再弹窗（Android 行为），'
            '不识别的话用户会以为"点了没反应"——需要在 UI 引导去系统设置。',
      );
    });

    test('注释里记录的是查证过的事实，不是猜测', () {
      // ⚠️ 这条是为「以后有人看到注释觉得啰嗦就删掉」准备的。
      //
      // 2026-12-01 查了 permission_handler_android-12.1.0 的源码：
      // - PermissionUtils.java:346-351 → PERMISSION_GROUP_AUDIO 只在
      //   SDK_INT >= TIRAMISU 时才加 READ_MEDIA_AUDIO，Android 12 上是空列表
      // - PermissionManager.java:368-387 → names 为空时直接回 DENIED
      //   （不弹窗、不抛异常）
      //
      // 这些是**确定的源码事实**。注释里留着它们，是为了让下一个人不用
      // 重新翻 Java 源码也能知道"为什么必须试两个"。
      final raw = File('lib/services/music_library_service.dart')
          .readAsStringSync();
      expect(
        raw.contains('PermissionUtils.java'),
        isTrue,
        reason: '注释里丢了 permission_handler 的源码出处（PermissionUtils.java）。\n'
            '那是"Android 12 上 Permission.audio 拿不到"这个结论的依据，'
            '删了以后就只能靠猜。',
      );
      expect(
        raw.contains('PermissionManager.java'),
        isTrue,
        reason: '注释里丢了 PermissionManager.java 的出处。\n'
            '它证明空权限列表会静默返回 denied（不抛异常）。',
      );
    });
  });
}