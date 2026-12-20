import 'dart:io';
import 'package:dio/dio.dart';
import 'package:dio/io.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// 全局网络客户端助手：标准直连客户端与 SSL 容错
class HttpClientHelper {
  /// 平台通道：Android 走 MainActivity 的 `app_launcher`，Windows 走 runner 的
  /// `platform_paths`。两边都只新增一个只读方法 `getSystemHttpProxy`。
  static const MethodChannel _androidPlatformChannel =
      MethodChannel('com.lx.app/app_launcher');
  static const MethodChannel _windowsPlatformChannel =
      MethodChannel('com.lx.app/platform_paths');

  /// 更新检查 / 下载专用的系统 HTTP 代理地址（`host:port`）；null = 直连。
  ///
  /// 为什么只给更新用（2026-12-20，选项 A）：更新包来自 GitHub，国内直连很慢；
  /// 而业务请求（中继 `104.168.30.71:16000`、本机 `127.0.0.1`、模型 API）必须
  /// 保持原来的 `DIRECT`，不能被系统代理带着绕路。再次强调 Dart 的 `HttpClient`
  /// 不会自己读 Android 的 Wi-Fi 代理，所以由原生读出后放进这个缓存。
  static String? _updateProxy;

  /// 当前缓存的更新代理；测试/检查用。
  static String? get updateProxy => _updateProxy;
  static bool get hasUpdateProxy => _updateProxy != null;

  /// 读取当前系统 HTTP 代理并缓存，供下一次检查更新/下载使用。
  ///
  /// 每次检查更新、每次下载前都重新读一次：代理开了/关了/换端口不用重启 App。
  /// 读取失败一律按直连（null）处理 —— 读不到代理不该让更新整条失败。
  static Future<void> refreshUpdateProxy() async {
    if (kIsWeb) {
      _updateProxy = null;
      return;
    }
    String? raw;
    try {
      if (Platform.isAndroid) {
        raw = await _androidPlatformChannel.invokeMethod<String>('getSystemHttpProxy');
      } else if (Platform.isWindows) {
        raw = await _windowsPlatformChannel.invokeMethod<String>('getSystemHttpProxy');
      }
    } catch (e) {
      debugPrint('[UpdateProxy] 读取系统代理失败，本次按直连处理: $e');
      raw = null;
    }
    _updateProxy = normalizeProxyAddress(raw);
    if (_updateProxy != null) {
      debugPrint('[UpdateProxy] GitHub 更新将走系统代理 $_updateProxy');
    }
  }

  /// 代理请求失败后清掉缓存，后续请求（以及立即的重试）回到直连。
  static void clearUpdateProxy() {
    _updateProxy = null;
  }

  /// 给 UpdateService 专用的 Dio 适配器：只有 GitHub 更新域名才读 [_updateProxy]。
  ///
  /// 其余域名继续 `DIRECT`。这里不改 [configureProxy]，所有业务 Dio 的行为不变。
  static void configureUpdateProxy(Dio dio) {
    if (kIsWeb) return;
    if (dio.httpClientAdapter is IOHttpClientAdapter) {
      (dio.httpClientAdapter as IOHttpClientAdapter).createHttpClient = () {
        final client = HttpClient();
        client.findProxy = (uri) => findProxyForUpdate(uri);
        client.badCertificateCallback = (X509Certificate cert, String host, int port) => true;
        return client;
      };
    }
  }

  /// UpdateService 的 `findProxy` 回调：GitHub 更新域名走代理，其他一律直连。
  static String findProxyForUpdate(Uri uri) {
    return proxyDirectiveFor(uri, _updateProxy);
  }

  /// 纯函数版，方便单测。
  static String proxyDirectiveFor(Uri uri, String? proxy) {
    if (proxy == null || proxy.isEmpty) return 'DIRECT';
    if (!isGitHubUpdateHost(uri.host)) return 'DIRECT';
    return 'PROXY $proxy';
  }

  /// 允许走代理的主机：检查更新（api.github.com）、发布页跳转（github.com）以及
  /// GitHub 下载 CDN（objects.githubusercontent.com / release-assets.githubusercontent.com 等）。
  static bool isGitHubUpdateHost(String host) {
    final h = host.toLowerCase();
    return h == 'github.com' ||
        h == 'api.github.com' ||
        h == 'codeload.github.com' ||
        h == 'githubusercontent.com' ||
        h.endsWith('.githubusercontent.com');
  }

  /// 把原生读到的各种形态（`host:port` / `http://host:port` / `null`）规整成
  /// Dart `findProxy` 要的 `host:port`；不像代理的返回 null（直连）。
  static String? normalizeProxyAddress(String? raw) {
    var value = raw?.trim() ?? '';
    if (value.isEmpty) return null;
    final lower = value.toLowerCase();
    if (lower == 'null' || lower == 'direct' || lower == 'default' || lower == ':0') {
      return null;
    }
    if (lower.startsWith('http://')) {
      value = value.substring(7);
    } else if (lower.startsWith('https://')) {
      value = value.substring(8);
    }
    final slash = value.indexOf('/');
    if (slash >= 0) value = value.substring(0, slash);
    value = value.trim();
    final sep = value.lastIndexOf(':');
    if (sep <= 0 || sep == value.length - 1) return null;
    final host = value.substring(0, sep).trim();
    final port = int.tryParse(value.substring(sep + 1));
    if (host.isEmpty || host.contains(RegExp(r'\s')) || port == null || port < 1 || port > 65535) {
      return null;
    }
    return '$host:$port';
  }

  /// 为 Dio 实例配置标准直连适配器与通用容错
  static void configureProxy(Dio dio) {
    if (kIsWeb) return;

    if (dio.httpClientAdapter is IOHttpClientAdapter) {
      (dio.httpClientAdapter as IOHttpClientAdapter).createHttpClient = () {
        final client = HttpClient();
        client.findProxy = (uri) => 'DIRECT';
        client.badCertificateCallback = (X509Certificate cert, String host, int port) => true;
        return client;
      };
    }
  }

  /// 创建标准直连的原生 HttpClient
  static HttpClient createHttpClient() {
    final client = HttpClient();
    if (!kIsWeb) {
      client.findProxy = (uri) => 'DIRECT';
      client.badCertificateCallback = (X509Certificate cert, String host, int port) => true;
    }
    return client;
  }
}
