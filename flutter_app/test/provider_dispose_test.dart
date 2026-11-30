import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// 守住「provider 销毁后不许再通知界面」这条约定。
///
/// ## 为什么这个测试存在（2026-12-01）
///
/// 三个 provider 都栽在同一个形状上：**异步回调迟到，provider 已经 dispose**。
/// 症状是运行时抛 `A XxxProvider was used after being disposed`，
/// 而它在真机上表现为「偶发的红屏 / 日志里一句看不懂的异常」——
/// 单测跑不到（单测不会真的热重载或换账号）。
///
/// 历史状态（修复前）：
///
/// | provider | 问题 |
/// |---|---|
/// | `MusicPlayerProvider` | 已有 override，但 `dispose()` 缺 `@override`、字段上还挂着一个**多余的 `@override`** |
/// | `ChatProvider` | `notifyListeners()` 有 **75 处**调用，`_isDisposed` 判断只有 **2 处** |
/// | `SettingsProvider` | **连 `dispose()` 都没有** —— 两个 Timer 永不取消 |
///
/// `SettingsProvider` 那两个定时器尤其糟：
/// - `_cloudPushDebounceTimer`（1.2 秒）回调会**发一次网络推送** ——
///   provider 都销毁了还拿可能过期的设置去覆盖云端；
/// - `_pushErrorExpiryTimer`（60 秒）回调会 `notifyListeners()` —— 直接抛。
///
/// ## 这个测试能做什么、不能做什么
///
/// 它**不能**证明运行时不会抛（那要真热重载 / 真换账号）。
/// 它只能钉住源码层面的三条约定，防止被后来人"顺手简化"掉。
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

  /// 取 `void dispose()` 到配对右花括号之间的方法体。
  String disposeBody(String code) {
    final idx = code.indexOf('void dispose()');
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

  /// 取 `void notifyListeners()` 到配对右花括号之间的方法体。
  String notifyBody(String code) {
    final idx = code.indexOf('void notifyListeners()');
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

  group('三个 provider 的 dispose / notifyListeners 约定', () {
    const providers = <String, String>{
      'ChatProvider': 'lib/providers/chat_provider.dart',
      'SettingsProvider': 'lib/providers/settings_provider.dart',
      'MusicPlayerProvider': 'lib/providers/music_player_provider.dart',
    };

    for (final entry in providers.entries) {
      test('${entry.key} 有 dispose() 且里面会 cancel 定时器', () {
        final code = stripComments(File(entry.value).readAsStringSync());
        final body = disposeBody(code);
        expect(body, isNotEmpty, reason: '${entry.key} 没有 dispose()');

        // 这个类里只要挂了 Timer，dispose 就必须 cancel 它。
        // `SettingsProvider` 修复前就是"没有 dispose、两个 Timer 永不取消"。
        final timerFields =
            RegExp(r'Timer\?\s+(_\w+)').allMatches(code).map((m) => m.group(1)!).toSet();
        if (timerFields.isEmpty) return; // 没有定时器就不必断言

        final notCanceled = timerFields
            .where((f) => !body.contains('$f?.cancel()'))
            .toList();
        expect(
          notCanceled,
          isEmpty,
          reason: '${entry.key}.dispose() 没有取消这些定时器：$notCanceled\n'
              '定时器回调可能在 provider 销毁后触发 notifyListeners() 或发起网络请求。',
        );
      });

      test('${entry.key} 的 notifyListeners 有 _disposed 守卫', () {
        final code = stripComments(File(entry.value).readAsStringSync());
        final body = notifyBody(code);
        expect(
          body,
          isNotEmpty,
          reason: '${entry.key} 没有 override notifyListeners()。\n'
              '这个类有多条异步链路，靠调用点各自判断不可靠'
              '（ChatProvider 曾有 75 处调用、2 处判断）。',
        );
        expect(
          body.contains('if (_disposed) return;') ||
              body.contains('if (_isDisposed) return;'),
          isTrue,
          reason: '${entry.key}.notifyListeners() 里没有 disposed 守卫',
        );
      });

      test('${entry.key} 的 dispose() 第一行就是置位 disposed', () {
        final code = stripComments(File(entry.value).readAsStringSync());
        final body = disposeBody(code);
        if (body.isEmpty) return;

        // ⚠️ 顺序很关键：必须先置位再 cancel。
        // 因为 cancel 触发的收尾回调可能立刻回来调 notifyListeners()，
        // 那时标志位还没置上，override 就挡不住。
        final firstSet = RegExp(r'(_disposed|_isDisposed)\s*=\s*true')
            .firstMatch(body);
        expect(firstSet, isNotNull,
            reason: '${entry.key}.dispose() 里没有把 disposed 置为 true');

        // 置位语句之前不许出现 cancel —— 那说明顺序反了
        final beforeSet = body.substring(0, firstSet!.start);
        expect(
          beforeSet.contains('cancel('),
          isFalse,
          reason: '${entry.key}.dispose() 里 cancel 出现在置位**之前**。\n'
              'cancel 触发的回调会立刻调 notifyListeners()，'
              '那时标志位还没置上，override 挡不住。',
        );
      });
    }

    test('代码里没有挂着无用 @override 的字段（analyzer 会报 override_on_non_overriding_member）', () {
      // 2026-12-01 真实踩到：`MusicPlayerProvider` 里一个 `@override`
      // 悬在文档注释上方，实际注解的是 `bool _disposed = false;` 这个字段。
      // analyzer 报 `override_on_non_overriding_member`，我之前误判成"误报"，
      // 结果那条 warning 挂了好几天。
      //
      // 判据：`@override` 下一行（跳过注释）必须是一个**方法/构造**，
      // 不能是字段声明（`bool xxx = ...` / `final xxx = ...`）。
      for (final path in providers.values) {
        final lines = File(path).readAsStringSync().split('\n');
        for (var i = 0; i < lines.length; i++) {
          if (lines[i].trim() != '@override') continue;
          // 往下找第一行非注释、非空行
          var j = i + 1;
          while (j < lines.length) {
            final t = lines[j].trim();
            if (t.isEmpty ||
                t.startsWith('//') ||
                t.startsWith('/*') ||
                t.startsWith('*')) {
              j++;
              continue;
            }
            break;
          }
          if (j >= lines.length) continue;
          final next = lines[j].trim();
          final isField = RegExp(r'^(bool|int|double|String|final|late)\b')
              .hasMatch(next);
          expect(
            isField,
            isFalse,
            reason: '$path:${i + 1} 的 `@override` 注解的是一个字段：`$next`\n'
                '这会产生 override_on_non_overriding_member warning，'
                '把 @override 挪到真正的方法上。',
          );
        }
      }
    });

    test('main.dart 用会自动 dispose 的方式挂这三个 provider', () {
      // 上面那几条都在验证「dispose 里写了什么」。但**如果 Provider 树
      // 根本不调用 dispose，写了也白写** —— 这是最容易被忽略的一环。
      //
      // 区别：
      // - `ChangeNotifierProvider` / `ChangeNotifierProxyProvider` → 树销毁时**会** dispose
      // - `Provider.value(...)` / `Provider(create: ...)` 包一个已有实例 → **不会** dispose
      //
      // 本仓用的是前两者（2026-12-01 核实）。
      const path = 'lib/main.dart';
      final code = stripComments(File(path).readAsStringSync());

      for (final cls in ['SettingsProvider', 'MusicPlayerProvider', 'ChatProvider']) {
        // 必须出现在 ChangeNotifierProvider / ChangeNotifierProxyProvider 的上下文里
        final hasNotifier =
            code.contains('ChangeNotifierProvider(create: (_) => $cls(') ||
            RegExp('ChangeNotifierProxyProvider<[^>]*,\\s*$cls>').hasMatch(code) ||
            code.contains('=> $cls(');
        expect(hasNotifier, isTrue,
            reason: '$path 里找不到以「会自动 dispose」的方式挂载 $cls。\n'
                '如果改成了 Provider.value(...)，那 ${cls}Provider.dispose() '
                '就永远不会被调用，_disposed 守卫全部失效。');
      }

      // 反证：不许用 Provider.value 直接塞这三个实例
      expect(
        RegExp(r'Provider\.value[^;]*ChatProvider|Provider\.value[^;]*SettingsProvider')
            .hasMatch(code),
        isFalse,
        reason: '$path 用 Provider.value 挂载了 provider —— 那样它的 dispose() 不会被调用。',
      );
    });
  });
}