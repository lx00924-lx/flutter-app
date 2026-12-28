import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// 源码层面的契约测试（与 `sync_identity_header_test.dart` 同一思路）：
/// 钉住 `docs/security-e2e.md` §8 表里**每一条** App→桥接 指令接口在
/// `SyncService` 里都带上了 `'e2e'` 签名信封 —— 漏一条就是一条能被中继伪造的指令。
///
/// 不能证明运行时一定带了签名（那要抓包），但能挡住「新增/改动接口时漏加 e2e」。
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
      if (line.startsWith('//')) continue;
      out.add(raw);
    }
    return out.join('\n');
  }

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

  test('§8 表里所有 App→桥接 指令接口的请求体都带 e2e', () {
    final raw = File('lib/services/sync_service.dart').readAsStringSync();
    final code = stripComments(raw);
    const endpoints = <String>[
      '/api/agent/session-option', // #12 #13
      '/api/agent/approve', // #3
      '/api/agent/answer-question', // #4
      r'/api/agent/$backend/history', // #5
      r'/api/agent/$backend/queue-state', // #6
      r'/api/agent/$backend/prompt', // #7
      r'/api/agent/$backend/cancel', // #8
      r'/api/agent/$backend/queue-action', // #9
      r'/api/agent/$backend/archive-session', // #10
      r'/api/agent/$backend/rename-session', // #11
      '/api/agent/create-session', // #14
      '/api/chat/cancel', // #2
    ];
    final missing = <String>[];
    for (final ep in endpoints) {
      final at = code.indexOf(ep);
      if (at < 0) {
        missing.add('$ep（源码里找不到该端点）');
        continue;
      }
      // 端点字符串就在 _dio.post 的参数里；往前找最近的 _dio. 调用起点。
      final headWindow = code.substring(at > 400 ? at - 400 : 0, at);
      final callIdx = headWindow.lastIndexOf('_dio.');
      if (callIdx < 0) {
        missing.add('$ep（找不到 _dio 调用）');
        continue;
      }
      final absStart = (at > 400 ? at - 400 : 0) + callIdx;
      final call = sliceCall(code, absStart);
      if (!call.contains("'e2e':")) {
        missing.add('$ep（请求体里没有 e2e）');
      }
    }
    expect(missing, isEmpty, reason: '以下指令接口没有带 e2e 签名信封：\n${missing.join('\n')}');
  });

  test('#1 /api/chat/stream 只在 agentMode 时签名并带 e2e（普通模式不加）', () {
    final code = stripComments(File('lib/services/sync_service.dart').readAsStringSync());
    final fnAt = code.indexOf('streamServerAgentChat(');
    expect(fnAt, greaterThanOrEqualTo(0));
    // 取函数体（从函数签名到文件里下一个顶层方法/类结束之前足够大的一段）
    final body = code.substring(fnAt, (fnAt + 9000).clamp(0, code.length));
    expect(body.contains("settings['agentMode'] == true"), isTrue,
        reason: '没有按 agentMode 区分普通模式（普通模式不该加 e2e）');
    expect(body.contains("'type': 'run_agent'"), isTrue);
    expect(body.contains("'e2e': runSigned.envelope"), isTrue,
        reason: 'run_agent 签名信封没有放进 /api/chat/stream 请求体');
    expect(body.contains('verifyBridgeMessage'), isTrue,
        reason: 'SSE 事件（step/chunk/approval/question/agent_finished/done）没有验签');
  });

  test('推送通道与补拉条目都走了 verifyBridgeMessage', () {
    final code = stripComments(File('lib/providers/chat_provider.dart').readAsStringSync());
    final handlerAt = code.indexOf('_handleBridgePushEvent(');
    expect(handlerAt, greaterThanOrEqualTo(0), reason: '找不到桥接推送事件处理函数');
    final handler = code.substring(handlerAt);
    for (final event in <String>[
      'dsh_messages',
      'dsh_stream',
      'agent_question',
      'agent_waiting_approval',
      'agent_approval_resolved',
    ]) {
      final at = handler.indexOf("case '$event':");
      expect(at, greaterThanOrEqualTo(0), reason: '缺少推送事件处理: $event');
      final nextCase = handler.indexOf("case '", at + 10);
      final block = handler.substring(at, nextCase < 0 ? at + 1200 : nextCase);
      expect(block.contains('verifyBridgeMessage'), isTrue,
          reason: '$event 没有先验签 bridgeMsg 就消费');
    }
    // 补拉选择框 / 审批的条目也要验签
    expect(code.contains('verifyBridgeMessage('), isTrue);
    expect(code.contains('allowStickyDuplicate: true'), isTrue);
  });

  test('配对扫码页：auth-confirm / e2e-pair 都带 e2ePair，并等 approved 才完成', () {
    final code = stripComments(File('lib/screens/scanner_screen.dart').readAsStringSync());
    expect(code.contains("'e2ePair': e2ePair"), isTrue);
    expect(code.contains('pollPairStatus'), isTrue);
    expect(code.contains('parsePairQr'), isTrue);
  });
}
