import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// 向 Windows runner 查询系统 Known Folder 的真实路径（2026-12-16 晚）。
///
/// **不能用 `%USERPROFILE%` 拼**：用户可能在「属性 → 位置」里把「音乐」重定向到
/// 别的盘；环境变量还停在 `C:\Users\<name>`。Windows runner 用
/// `SHGetKnownFolderPath(FOLDERID_Music)` 取真实路径，跟系统设置一致。
class WindowsKnownFolderService {
  WindowsKnownFolderService._();

  static final WindowsKnownFolderService instance =
      WindowsKnownFolderService._();

  static const MethodChannel _channel =
      MethodChannel('com.lx.app/platform_paths');

  /// 系统「音乐」目录；非 Windows / 通道不可用时返回 null（调用方兜底 + 记日志）。
  Future<String?> getMusicDirectory() async {
    if (kIsWeb || !Platform.isWindows) return null;
    try {
      final path = await _channel.invokeMethod<String>('getMusicDirectory');
      if (path != null && path.trim().isNotEmpty) return path.trim();
      debugPrint('[WindowsPaths] 拿不到系统「音乐」目录，返回空');
    } catch (e) {
      // 旧 exe / 单元测试没有这个通道 —— 不抛，调用方会用回落并记日志。
      debugPrint('[WindowsPaths] 查询系统「音乐」目录失败: $e');
    }
    return null;
  }
}
