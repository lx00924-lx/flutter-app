import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// 守住一条**只在真机上才会暴露、单测本来抓不到**的约定：
/// 调服务端那些「要过 `verifyUserIdentity`」的端点时，请求必须带身份头。
///
/// ## 为什么这个测试存在（2026-12-01 查出的真实故障）
///
/// `SyncService._dio` **没有拦截器** —— 它只有 `BaseOptions` 的三个超时，
/// 一个 header 都不配。身份头全靠调用处显式传 `_createOptions(...)`。
///
/// 而服务端从 2026-11-17（安全审计 #42）起给一批端点加了 `verifyUserIdentity`，
/// 缺 `x-client-session-id` 就回 **403 `SESSION_ID_REQUIRED`**。
///
/// 那天服务端的两段加固注释都写着同一句：
/// > 「App 侧走 `sync_service` 的 `_dio`，**拦截器统一带** `x-user-id` +
/// >   `x-client-session-id`，所以正常路径不受影响。」
///
/// **这个假设是错的。** 结果两个功能静默坏了、很久没人发现：
///
/// | 端点 | 用户看到的现象 |
/// |---|---|
/// | `/api/chat/cancel` | 点停止没反应，答案过一会儿又冒出来 |
/// | `/api/agent/rotate-token` | 点重新生成没反应，桥接再也连不上 |
///
/// 而且失败信息是「缺少登录凭证」——用户联想不到"请求缺头"。
///
/// ## 覆盖范围（2026-12-01 扩到全部三个发请求的文件）
///
/// 最初只查 `sync_service.dart`。但全 `lib/` 有 **三个**文件在发请求，
/// 各有各的头注入方式 —— 只查一个等于宣称"全查清了"，那是假的：
///
/// | 文件 | 发请求方式 | 头从哪来 |
/// |---|---|---|
/// | `services/sync_service.dart` | `_dio.*` | `_createOptions(...)` |
/// | `services/music_api_service.dart` | `_dio.*`（自己的 Dio 实例） | `_opts(...)` |
/// | `services/file_transfer_service.dart` | `_dio.*`（自己的 Dio 实例） | `_identityHeaders(...)` |
/// | `screens/scanner_screen.dart` | `package:http` 的 `http.post` | 手写 `headers: {...}` |
///
/// 另外两个文件（`api_service.dart` 打外部模型 API、`update_service.dart` 下更新包）
/// **不走我们的中继**，不需要这套头，故不纳入。
///
/// ## 这个测试能做什么、不能做什么
///
/// 它**不能**证明运行时请求真的带了头（那要抓包）。
/// 它只能钉住源码层面的约定：
/// - `_dio` 的调用语句里必须出现 `options:`
/// - `http.*` 的调用语句里必须出现 `headers:`，且含 `x-client-session-id`
///
/// 这是一个**粗筛**，会漏掉「传了 options 但传的是空 Options」这种写法 ——
/// 但那种写法在本仓从未出现过，而漏传 options 是真实发生过两次的形态。
///
/// ⚠️ 断言前必须剥注释：本文件的文档注释里就写满了 `_dio` / `options:`，
/// 不剥会全部假绿。`stripComments()` 带自测（见最后一个 test）。
void main() {
  /// 剥掉整行注释与块注释（同 `player_play_await_test.dart` 的写法）。
  ///
  /// 只处理整行，不处理行尾 `//` —— 行内字符串里出现 `//` 会误判，
  /// 那是另一个假通过来源，不值得为它引复杂度。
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

  /// 把一次调用从 `start` 处的名字切到**配对的右括号**。
  ///
  /// 为什么不固定窗口行数：调用参数长度差别很大
  /// （`getAgentSessions` 只要 3 行，`streamServerAgentChat` 有 30 多行）。
  /// 用固定窗口会在长调用上假阳性 —— 2026-12-01 第一次粗筛就是这么误报的
  /// （报告 11 处可疑，实际只有 2 处真漏）。
  ///
  /// ⚠️ `start` 指向的是**名字**（`_dio.post` / `Options _createOptions`），
  /// 名字后面可能还有泛型参数 `<T>(` 或空格，所以要先找到**第一个 `(`**
  /// 才开始数深度。直接拿 `start` 当起点数，会在参数表的第一个 `(` 处
  /// 就把 depth 数回 0 提前返回 —— 这个 off-by-one 第一版就踩了，
  /// 靠下面的自测抓出来的。
  String sliceCall(String code, int start) {
    final open = code.indexOf('(', start);
    if (open < 0) return code.substring(start);
    var depth = 0;
    for (var i = open; i < code.length; i++) {
      final ch = code[i];
      if (ch == '(') {
        depth++;
      } else if (ch == ')') {
        depth--;
        if (depth == 0) return code.substring(start, i + 1);
      }
    }
    return code.substring(start);
  }

  /// 把「剥注释后的 offset」换算回**原文件**的行号。
  ///
  /// ⚠️ 三个坑，都真踩过：
  ///
  /// ① `stripComments` 会删掉注释行，于是 `code` 里的行号和原文件**对不上**
  ///    （实测偏差十几行）。所以必须回原文件数行。
  /// ② 锚点不能只取 `_dio.post(` —— 这个模式出现十几次，`indexOf` 永远命中
  ///    第一个，报出来的行号（641）指向的是一处完全无关的代码。
  /// ③ 用端点名当锚点后仍偏 27 行 —— 因为端点名在**文档注释**里也出现
  ///    （"`/api/chat/cancel` 自 2026-11-17 起要过 verifyUserIdentity"）。
  ///    必须跳过注释行去找。
  int rawLineOf(String raw, {String? endpoint, String? callHead}) {
    if (endpoint != null && endpoint.isNotEmpty) {
      // 用**不带引号**的路径定位：源码里通常是
      // `'$serverBaseUrl/api/chat/cancel'`，带前引号的 `'/api/...'` 匹配不到。
      if (raw.contains(endpoint)) {
        final lines = raw.split('\n');
        for (var i = 0; i < lines.length; i++) {
          final t = lines[i].trim();
          if (t.startsWith('//') || t.startsWith('/*') || t.startsWith('*')) {
            continue;
          }
          if (t.contains(endpoint)) return i + 1;
        }
      }
    }
    final anchor = callHead;
    if (anchor == null || anchor.isEmpty) return -1;
    final at = raw.indexOf(anchor);
    if (at < 0) return -1;
    return '\n'.allMatches(raw.substring(0, at)).length + 1;
  }

  /// 从一次调用里认出它打的是哪个端点。
  ///
  /// ⚠️ 只往上看 800 字符，并且**只取最近的那一个** `/api/...`。
  /// 第一版用了 1600 字符的宽松窗口 + 「任一豁免路径出现在上下文里就算豁免」，
  /// 结果 `/api/chat/cancel` 因为上方 1600 字符内恰好有
  /// `/api/agent/answer-question`，被**误判成豁免** ——
  /// 反向验证时把 `options` 删掉，测试居然还是绿的。
  /// 所以这里的窗口必须窄、且必须是"最近的那个端点"。
  String? endpointOf(String code, int start, String call) {
    // ① 调用本体里就有路径（最常见）
    final inCall = RegExp(r'/api/[A-Za-z0-9_/:.-]+').allMatches(call);
    if (inCall.isNotEmpty) {
      // 取最后一个：`'$serverBaseUrl/api/xxx'` 里路径在末尾
      return inCall.last.group(0);
    }
    // ② 路径在上游变量里（`final url = '$serverBaseUrl/api/xxx'`）
    final from = (start - 800).clamp(0, code.length);
    final up = code.substring(from, start);
    final inUp = RegExp(r'/api/[A-Za-z0-9_/:.-]+').allMatches(up);
    if (inUp.isNotEmpty) return inUp.last.group(0);
    return null;
  }

  /// **已知不需要身份头的端点**。key 是端点路径，value 是理由。
  ///
  /// ⚠️ 豁免必须写理由 —— 否则这张表会变成"有报错就加一行"的垃圾桶，
  /// 那等于把这条测试废掉。加之前先确认：**该端点不用 `verifyUserIdentity`**。
  ///
  /// 三类豁免有共同点：**凭证不是用户登录态**。
  const exempt = <String, String>{
    // ① 用户账号密码本身
    '/api/check-session': '服务端从 query 读 userId+clientSessionId（不走 verifyUserIdentity）',
    '/api/login': '登录时本来就没有会话，账号密码即凭证',
    '/api/change-password': '凭证是旧密码本身（服务端注释写明不额外要求会话头）',
    '/api/register': '已 @Deprecated（注册移到官网），保留只为不破坏自建部署',
    '/api/logout': 'body 里带 clientSessionId，服务端按 body 释放槽位',
    // ② 公开配置
    '/api/model-limits': '公开配置表，不登录也该能取',
    // ③ 桥接 token 鉴权（不经过 verifyUserIdentity）
    '/api/agent/status': '靠 query 里的桥接 token 鉴权',
    '/api/agent/sessions': '靠 query 里的桥接 token 鉴权',
    '/api/agent/permission-presets': '靠 query 里的桥接 token 鉴权',
    '/api/agent/session-option': '靠 body 里的桥接 token 鉴权',
    '/api/agent/approve': '靠 body 里的桥接 token 鉴权',
    '/api/agent/answer-question': '靠 body 里的桥接 token 鉴权',
    '/api/agent/create-session': '靠 body 里的桥接 token 鉴权',
  };

  group('调服务端受保护端点时必须带身份头', () {
    test('每个 _dio 调用语句里都出现了 options（已知豁免见 exempt 表）', () {
      final missing = <String>[];

      for (final file in ['lib/services/sync_service.dart',
                          'lib/services/music_api_service.dart',
                          'lib/services/file_transfer_service.dart']) {
        final raw = File(file).readAsStringSync();
        final code = stripComments(raw);
        final re = RegExp(r'_dio\.(get|post|put|delete|patch)');

        for (final m in re.allMatches(code)) {
          final call = sliceCall(code, m.start);
          if (call.contains('options:')) continue;

          // ⚠️ 豁免判断必须只针对「这次调用自己的端点」。
          // 用宽松上下文做过一版，结果 cancel 被上方 answer-question 的路径
          // 误豁免，删掉 options 测试仍然绿 —— 假通过。见 endpointOf 的注释。
          final ep = endpointOf(code, m.start, call);
          if (ep != null && exempt.containsKey(ep)) continue;

          final lineNo = rawLineOf(
            raw,
            endpoint: ep,
            callHead: call.length > 40 ? call.substring(0, 40) : call,
          );
          final head = call.length > 80 ? '${call.substring(0, 80)}…' : call;
          missing.add('$file:$lineNo（端点 ${ep ?? "未识别"}）\n    $head');
        }
      }

      expect(
        missing,
        isEmpty,
        reason: '以下 ${missing.length} 处 `_dio` 调用没有传 options:\n'
            '${missing.join('\n')}\n\n'
            '`_dio` 没有拦截器，不传 options 就一个身份头都没有。\n'
            '服务端要 verifyUserIdentity 的端点会直接回 403 SESSION_ID_REQUIRED，\n'
            '而报错写着「缺少登录凭证」，根本联想不到是缺头。\n'
            '补上 options: _createOptions(...) 或 _opts(...)。\n\n'
            '如果这个端点确实不需要身份头，把路径加进上面的 exempt 表并写清理由。',
      );
    });

    test('http.* 调用必须带 headers 且含 x-client-session-id', () {
      // `scanner_screen` 不用 dio（那边注释写着"用的是 package:http
      // 而不是带拦截器的 dio"），所以它必须自己手写头。
      // 这个文件的扫码配对打的是 `/api/bridge/auth-confirm`，
      // 服务端缺头会回 426 CLIENT_TOO_OLD（"请更新到最新版本"）——
      // 又是那个"错误信息指向错误方向"的形状。
      const file = 'lib/screens/scanner_screen.dart';
      final raw = File(file).readAsStringSync();
      final code = stripComments(raw);
      final re = RegExp(r'http\.(get|post|put|delete|patch)');

      final missing = <String>[];
      var checked = 0;
      for (final m in re.allMatches(code)) {
        final call = sliceCall(code, m.start);
        checked++;
        final ok = call.contains('headers:') &&
            call.contains('x-client-session-id');
        if (!ok) {
          final ep = endpointOf(code, m.start, call);
          final lineNo = rawLineOf(
            raw,
            endpoint: ep,
            callHead: call.length > 40 ? call.substring(0, 40) : call,
          );
          final head = call.length > 80 ? '${call.substring(0, 80)}…' : call;
          missing.add('$file:$lineNo（端点 ${ep ?? "未识别"}）\n    $head');
        }
      }

      // 防"因为一个都没找到所以永远绿"
      expect(checked, greaterThan(0),
          reason: '在 $file 里一个 http.* 调用都没找到 —— 正则或路径失效了，'
              '这条测试已经失去意义');

      expect(missing, isEmpty,
          reason: '以下 http 调用没有带 x-client-session-id：\n'
              '${missing.join('\n')}\n\n'
              '服务端 /api/bridge/auth-confirm 缺头会回 426「请更新到最新版本」，'
              '而 App 明明是最新的。');
    });

    test('两个头注入函数都真的会塞 x-user-id / x-client-session-id', () {
      // 上一条只检查"传了 options"，如果哪天注入函数被改成不带头，
      // 上一条仍然全绿而功能全坏。所以这里单独钉住它们的内容。
      //
      // ⚠️ 头是在**函数体**（花括号）里写的，不在参数表（圆括号）里 ——
      // 所以不能复用 sliceCall（它切的是圆括号范围），直接从定义处往后
      // 取一段够长的窗口即可。这两个方法本身都很短。
      for (final probe in <(String, String)>[
        ('lib/services/sync_service.dart', 'Options _createOptions('),
        ('lib/services/music_api_service.dart', 'Options _opts('),
      ]) {
        final code = stripComments(File(probe.$1).readAsStringSync());
        final idx = code.indexOf(probe.$2);
        expect(idx, greaterThanOrEqualTo(0),
            reason: '${probe.$1} 里找不到 ${probe.$2} 定义');
        final body = code.substring(idx, (idx + 600).clamp(0, code.length));
        expect(body.contains("'x-user-id'"), isTrue,
            reason: '${probe.$1} 的 ${probe.$2} 里没有 x-user-id');
        expect(body.contains("'x-client-session-id'"), isTrue,
            reason: '${probe.$1} 的 ${probe.$2} 里没有 x-client-session-id');
      }
    });

    test('`_dio` 上不许加拦截器（加了就要删掉这条测试并重新评估全部调用点）', () {
      // 一旦有人给 _dio 加拦截器统一注入头，那"每处都传 options"这条约定
      // 就不再必要，可以放宽；但那时必须逐端点重验（38+ 处调用）。
      // 在这之前，出现拦截器却没人验过 = 危险信号，让它红。
      for (final file in ['lib/services/sync_service.dart',
                          'lib/services/music_api_service.dart']) {
        final code = stripComments(File(file).readAsStringSync());
        final hasInterceptor =
            RegExp(r'interceptors\s*\.\s*add').hasMatch(code);
        expect(
          hasInterceptor,
          isFalse,
          reason: '$file 的 `_dio` 出现了拦截器。这是好事（能根治漏带头），\n'
              '但要先逐端点验证 38+ 处调用的行为，再把上面两条测试改成不必要。\n'
              '别在没验的情况下直接放开。',
        );
      }
    });

    test('stripComments / sliceCall / rawLineOf 自测（防止断言被喂饱或误报）', () {
      // ① 剥注释要真剥掉
      const sample = '''
// _dio.get(url);   ← 注释，不算调用
/// _dio.post(url);  ← 也是注释
/* _dio.delete(url); */
final a = await _dio.get(url, options: o);
''';
      final stripped = stripComments(sample);
      expect(stripped.contains('// _dio'), isFalse, reason: '行注释没剥掉');
      expect(stripped.contains('/// _dio'), isFalse, reason: '文档注释没剥掉');
      expect(stripped.contains('/* _dio'), isFalse, reason: '块注释没剥掉');
      // 但真代码必须留下，否则测试会"因为全剥光所以永远通过"
      expect(stripped.contains('await _dio.get(url, options: o);'), isTrue,
          reason: '真代码被误剥，测试会假绿');

      // ② 切调用要切到配对的右括号，不能截断
      const multi = "_dio.post(u, data: {'a': 1}, options: _o(1), ct: x);";
      final sliced = sliceCall(multi, multi.indexOf('_dio.post'));
      expect(sliced.contains('options: _o(1)'), isTrue,
          reason: '切调用时把 options 截在外面了（会导致假红）');
      // ⚠️ sliceCall 只切到**右括号**，不含后面的分号 —— 第一版我写成
      // endsWith(');') 就红了，是我的断言错，不是函数错。
      expect(sliced.endsWith(')'), isTrue, reason: '没切到配对的右括号');
      expect(sliced.startsWith('_dio.post('), isTrue, reason: '起点没对上');

      // ③ 嵌套调用也要切满（内层括号不能让它提前收尾）
      const nested = "_dio.get(u, options: _o(f(a), b), q: 1);";
      final n2 = sliceCall(nested, nested.indexOf('_dio.get'));
      expect(n2.contains('q: 1'), isTrue, reason: '内层括号让它提前收尾了');

      // ④ 行号定位要跳过注释里的同名端点
      const withDoc = '''
/// 这里提到 /api/chat/cancel 但只是注释
void f() {
  final r = await _dio.post(
    '/api/chat/cancel',
  );
}
''';
      final line = rawLineOf(withDoc, endpoint: '/api/chat/cancel');
      expect(line, 4, reason: '行号该指向真正的调用行（第 4 行），而不是注释行');
    });
  });
}
