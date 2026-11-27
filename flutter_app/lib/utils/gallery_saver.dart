import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

/// 一张图「能存成什么」的原料（2026-11-27 用户要的：气泡、网格、查看器三处都能长按保存）。
///
/// 两个字段对应两种画质，**优先 [localPath]**：
/// - [localPath]：本机原图（`cache/images/...`）—— 有就用它，画质无损；
/// - [bytes]：没有原图时 App 手里那份缩略图字节。
///
/// ⚠️ 原图可能已经没了（系统清理工具会清 App 缓存）。这时存下去的是缩略图，
/// 调用方必须把这件事如实告诉用户 —— 不能让"保存成功"掩盖画质降级。
class GallerySaveSource {
  const GallerySaveSource({this.localPath, this.bytes});

  final String? localPath;
  final Uint8List? bytes;

  bool get hasLocalPath => localPath != null && localPath!.isNotEmpty;

  bool get isUsable => hasLocalPath || (bytes != null && bytes!.isNotEmpty);

  /// 从渲染用的 [ImageProvider] 反推原料 —— 查看器只拿到 provider，
  /// 这样它不用改调用约定也能保存。
  static GallerySaveSource? fromProvider(ImageProvider? provider) {
    if (provider is FileImage) {
      return GallerySaveSource(localPath: provider.file.path);
    }
    if (provider is MemoryImage) {
      return GallerySaveSource(bytes: provider.bytes);
    }
    return null;
  }
}

class GallerySaveResult {
  const GallerySaveResult({
    required this.ok,
    required this.fromOriginal,
    this.fileName,
    this.message,
  });

  /// 是否真的写进了相册。
  final bool ok;

  /// true = 存的是本机原图；false = 存的是缩略图（原图不在本机）。
  final bool fromOriginal;

  /// 相册里显示的文件名，失败时为 null。
  final String? fileName;

  /// 失败原因（给人看的一句话），成功时为 null。
  final String? message;

  static const GallerySaveResult unsupported = GallerySaveResult(
    ok: false,
    fromOriginal: false,
    message: '这个平台不支持保存到相册',
  );
}

class GallerySaver {
  static const MethodChannel _channel = MethodChannel('com.lx.app/app_launcher');

  /// 存图。`Platform` 判断放在最前面：桌面端 / Web 直接返回不支持，
  /// 不去碰一个只有 Android 实现了的通道。
  static Future<GallerySaveResult> save(GallerySaveSource source) async {
    if (kIsWeb || !Platform.isAndroid) {
      return GallerySaveResult.unsupported;
    }
    if (!source.isUsable) {
      return const GallerySaveResult(
        ok: false,
        fromOriginal: false,
        message: '这张图既没有原图文件、也没有可用的缩略图数据',
      );
    }

    // 只在文件真的还在时才把路径传过去，免得原生侧读到一半抛异常。
    final bool pathUsable =
        source.hasLocalPath && File(source.localPath!).existsSync();

    try {
      final savedName = await _channel.invokeMethod<String>('saveImageToGallery', {
        'path': pathUsable ? source.localPath : null,
        'bytes': pathUsable ? null : source.bytes,
      });
      if (savedName == null || savedName.isEmpty) {
        return const GallerySaveResult(
          ok: false,
          fromOriginal: false,
          message: '系统没有返回保存结果',
        );
      }
      return GallerySaveResult(
        ok: true,
        fromOriginal: pathUsable,
        fileName: savedName,
      );
    } on PlatformException catch (e) {
      return GallerySaveResult(
        ok: false,
        fromOriginal: false,
        message: e.message ?? '保存失败',
      );
    } catch (e) {
      debugPrint('保存图片到相册失败: $e');
      return const GallerySaveResult(
        ok: false,
        fromOriginal: false,
        message: '保存失败，请重试',
      );
    }
  }

  /// 存图 + 就地给一句反馈。三处入口（气泡 / 网格 / 查看器）共用，
  /// 免得同一个动作在三处说出三种不同的话。
  static Future<void> saveAndReport(
    BuildContext context,
    GallerySaveSource? source,
  ) async {
    final messenger = ScaffoldMessenger.maybeOf(context);
    if (source == null) {
      messenger?.showSnackBar(
        const SnackBar(content: Text('这张图没有可保存的数据'), duration: Duration(seconds: 2)),
      );
      return;
    }

    final result = await save(source);
    if (!context.mounted && messenger == null) return;

    final String text;
    if (!result.ok) {
      text = '保存失败：${result.message ?? '未知原因'}';
    } else if (result.fromOriginal) {
      text = '已保存到相册（原图）';
    } else {
      // 关键的一句：不能只说"已保存"。用户以为存了高清图，其实存的是缩略图，
      // 以后要用的时候才发现糊 —— 这种沉默比失败更糟。
      text = '已保存到相册，但本机原图已被清理，存的是缩略图';
    }

    messenger?.showSnackBar(
      SnackBar(content: Text(text), duration: const Duration(seconds: 3)),
    );
  }
}
