import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// Windows 全局多媒体快捷键 → 音乐播放命令（2026-12-16 晚新增）。
///
/// 原生 `windows/runner/flutter_window.cpp` 用 `RegisterHotKey` 注册四个标准媒体键
/// （对应华硕这代「Fn + 方向键」的多媒体组合）：
///   VK_MEDIA_PLAY_PAUSE / NEXT_TRACK / PREV_TRACK / STOP
/// 同时处理前台窗口的 `WM_APPCOMMAND`。收到后通过本通道发
/// `onMusicCommand`，值域沿用 Android 通知栏那套 `kCmd*`（toggle / next / previous / stop）。
///
/// 通道未注册（单元测试 / 旧 exe）时静默降级，不影响播放。
class WindowsMusicHotkeyService {
  WindowsMusicHotkeyService._();

  static final WindowsMusicHotkeyService instance =
      WindowsMusicHotkeyService._();

  static const MethodChannel _channel =
      MethodChannel('com.lx.app/music_hotkeys');

  /// 原生发来的音乐命令。接到 provider 的 [_handleNotificationCommand]。
  void Function(String command, Object? arg)? onCommand;

  bool _wired = false;

  Future<void> init() async {
    if (_wired) return;
    _wired = true;
    if (kIsWeb || !Platform.isWindows) return;
    _channel.setMethodCallHandler((call) async {
      if (call.method != 'onMusicCommand') return null;
      final raw = call.arguments;
      final command = raw is String ? raw : '';
      if (command.isNotEmpty) onCommand?.call(command, null);
      return null;
    });
    try {
      final status = await _channel.invokeMethod<Object?>('getStatus');
      debugPrint('[MusicHotkeys] Windows 全局媒体键注册状态: $status');
    } catch (e) {
      // 旧 exe / 测试环境没有这个通道 —— 记日志，不抛（不能影响音乐播放）。
      debugPrint('[MusicHotkeys] 原生通道不可用: $e');
    }
  }
}
