import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// 非 UTF-8 歌词（GBK / GB18030）的兜底解码。
///
/// 为什么走平台通道：Dart 的 `dart:convert` 没有 GBK 码表，解 GBK 要引第三方
/// 码表包，而用户定过「引新依赖要先问」。Android 和 Windows 自带编码库：
/// Android Kotlin `Charset.forName("GB18030")`，Windows `MultiByteToWideChar(936)`。
/// 只在严格 UTF-8 解不动时才调用；两边都失败返回 null（由调用方明确报错）。
///
/// 平台通道：Android 复用 `app_launcher`，Windows 复用 `platform_paths`，
/// 都只新增一个只读 `decodeGbkBytes` 方法。
class TextEncodingService {
  TextEncodingService._();

  static const MethodChannel _androidChannel =
      MethodChannel('com.lx.app/app_launcher');
  static const MethodChannel _windowsChannel =
      MethodChannel('com.lx.app/platform_paths');

  static Future<String?> decodeGbkBytes(Uint8List bytes) async {
    if (kIsWeb || bytes.isEmpty) return null;
    try {
      if (Platform.isAndroid) {
        return await _androidChannel.invokeMethod<String>(
          'decodeGbkBytes',
          {'bytes': bytes},
        );
      }
      if (Platform.isWindows) {
        return await _windowsChannel.invokeMethod<String>(
          'decodeGbkBytes',
          {'bytes': bytes},
        );
      }
    } catch (e) {
      debugPrint('[Encoding] GBK 解码调用失败: $e');
    }
    return null;
  }
}
