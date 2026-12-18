import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// 2026-12-18（B 方案纵向切片）的**跨语言契约**测试。
///
/// 没有真机时，至少保证 Dart 与 Kotlin 的新方法名、端点、头部、缓存键没有
/// 一边改名另一边忘改 —— 与 `music_command_test.dart` 同一个思路：把源码
/// 当文本读，不假装测到了运行时行为。
void main() {
  File? locate(String relative) {
    var dir = Directory.current;
    for (var i = 0; i < 6; i++) {
      for (final prefix in ['', 'flutter_app/']) {
        final f = File('${dir.path}/$prefix$relative');
        if (f.existsSync()) return f;
      }
      final parent = dir.parent;
      if (parent.path == dir.path) break;
      dir = parent;
    }
    return null;
  }

  String read(String relative) {
    final f = locate(relative);
    if (f == null) {
      markTestSkipped('找不到 $relative，跳过跨语言契约');
      return '';
    }
    return f.readAsStringSync();
  }

  group('B 切片：新通道方法名 Dart ⇄ Kotlin', () {
    test('onEngineError 常量与 Dart 分支存在', () {
      final bridge = read(
        'android/app/src/main/kotlin/com/lx/app/MusicNotificationBridge.kt',
      );
      final dart = read('lib/services/music_notification_service.dart');
      if (bridge.isEmpty || dart.isEmpty) return;
      expect(bridge, contains('const val METHOD_ENGINE_ERROR = "onEngineError"'));
      expect(dart, contains("call.method == 'onEngineError'"));
    });

    test('engineStartCloud / setNativeAuth 在 MainActivity 有处理分支', () {
      final main = read('android/app/src/main/kotlin/com/lx/app/MainActivity.kt');
      if (main.isEmpty) return;
      expect(main, contains('"engineStartCloud" ->'));
      expect(main, contains('"setNativeAuth" ->'));
      expect(main, contains('MusicPlaybackService.engineStartCloud('));
      expect(main, contains('NativePlaybackStore.setNativeAuth('));
    });

    test('MusicPlaybackService 有 engineStartCloud 函数', () {
      final svc = read(
        'android/app/src/main/kotlin/com/lx/app/MusicPlaybackService.kt',
      );
      if (svc.isEmpty) return;
      expect(svc, contains('fun engineStartCloud('));
      expect(svc, contains('startCloudPlayback('));
      expect(svc, contains('onCloudTicketExpired('));
    });

    test('Dart 侧有对应 invokeMethod', () {
      final dart = read('lib/services/music_notification_service.dart');
      if (dart.isEmpty) return;
      expect(dart, contains("invokeMethod<bool>('engineStartCloud'"));
      expect(dart, contains("invokeMethod<Object?>('setNativeAuth'"));
      expect(dart, contains('void Function(String message)? onEngineError'));
    });

    test('provider 把 onEngineError 接到 _error', () {
      final provider = read('lib/providers/music_player_provider.dart');
      if (provider.isEmpty) return;
      expect(
        provider,
        contains('MusicNotificationService.instance.onEngineError = _onNativeEngineError;'),
      );
      expect(provider, contains('void _onNativeEngineError(String message)'));
    });
  });

  group('B 切片：换票 / 缓存约定', () {
    test('换票仍走 list，并带三个身份头', () {
      final cloud = read('android/app/src/main/kotlin/com/lx/app/NativeCloud.kt');
      if (cloud.isEmpty) return;
      expect(cloud, contains('/api/music/list?userId='));
      expect(cloud, contains('"x-user-id"'));
      expect(cloud, contains('"x-client-session-id"'));
      expect(cloud, contains('"x-device-type"'));
      expect(cloud, contains('fun fetch(ctx: Context, serverId: String): Ticket'));
    });

    test('缓存键是 sha/serverId，不是会变的票 URL', () {
      final cloud = read('android/app/src/main/kotlin/com/lx/app/NativeCloud.kt');
      final lx = read('android/app/src/main/kotlin/com/lx/app/LxNativePlayer.kt');
      if (cloud.isEmpty || lx.isEmpty) return;
      expect(cloud, contains('fun keyFor(serverId: String, sha256: String)'));
      expect(cloud, contains('"music:"'));
      expect(lx, contains('setCustomCacheKey(NativeMusicCache.keyFor(serverId, sha256))'));
      expect(lx, contains('CacheDataSource.Factory()'));
      expect(lx, contains('SimpleCache'));
    });

    test('云歌队列条目带 serverId/sha256/url，换票只替换当前条', () {
      final lx = read('android/app/src/main/kotlin/com/lx/app/LxNativePlayer.kt');
      final provider = read('lib/providers/music_player_provider.dart');
      if (lx.isEmpty || provider.isEmpty) return;
      expect(lx, contains('val serverId = o.optString("serverId")'));
      expect(lx, contains('fun buildCloudItem('));
      expect(lx, contains('o.put("serverId", serverId)'));
      expect(lx, contains('.put("url", uri.toString())'));
      expect(lx, contains('fun retryCurrentCloudTicket(url: String, sha256: String): Boolean'));
      expect(provider, contains('List<Map<String, Object?>> _nativeQueueTracks()'));
      expect(provider, contains("'serverId': x.serverId"));
      expect(provider, contains("'url': url"));
    });
  });

  group('B 缓存合并：原生 SimpleCache 管理通道', () {
    test('快照 / 清理 / 压上限 三个方法两端都有', () {
      final main = read('android/app/src/main/kotlin/com/lx/app/MainActivity.kt');
      final cloud = read('android/app/src/main/kotlin/com/lx/app/NativeCloud.kt');
      final service = read('lib/services/music_notification_service.dart');
      if (main.isEmpty || cloud.isEmpty || service.isEmpty) return;
      expect(main, contains('"getNativeMusicCacheSnapshot"'));
      expect(main, contains('"clearNativeMusicCache"'));
      expect(main, contains('"enforceNativeMusicCacheCap"'));
      expect(cloud, contains('fun snapshot(ctx: Context): Map<String, Long>'));
      expect(cloud, contains('fun clearAll(ctx: Context, keepKey: String?): Int'));
      expect(cloud, contains('fun enforceCap(ctx: Context, capBytes: Long, keepKey: String?): Long'));
      expect(service, contains("invokeMethod<Object?>('getNativeMusicCacheSnapshot')"));
      expect(service, contains("invokeMethod<int>('clearNativeMusicCache'"));
      expect(service, contains("invokeMethod<int>('enforceNativeMusicCacheCap'"));
    });
  });

  group('B 云歌封面：原生走服务端 / 共享 music_covers', () {
    test('NativeCloudCover 有 cover 端点与身份头，换歌回调 loadCloudArtwork', () {
      final cloud = read('android/app/src/main/kotlin/com/lx/app/NativeCloud.kt');
      final lx = read('android/app/src/main/kotlin/com/lx/app/LxNativePlayer.kt');
      if (cloud.isEmpty || lx.isEmpty) return;
      expect(cloud, contains('object NativeCloudCover'));
      expect(cloud, contains('/api/music/\$serverId/cover?userId='));
      expect(cloud, contains('"x-client-session-id"'));
      expect(cloud, contains('"music_covers"'));
      expect(cloud, contains('".none"'));
      expect(lx, contains('loadCloudArtwork(cloudServerId, mediaItem.mediaId)'));
      expect(lx, contains('player.currentMediaItem?.mediaId != mediaId'));
    });
  });

  group('2026-12-18 真机回归', () {
    test('engineStart 放行 path 为空但有 tracksJson 云歌队列的请求', () {
      final main = read('android/app/src/main/kotlin/com/lx/app/MainActivity.kt');
      if (main.isEmpty) return;
      expect(main, contains('val tracksJson = call.argument<String>("tracksJson")'));
      expect(main, contains('if (path.isBlank() && tracksJson.isNullOrBlank())'));
      expect(main, contains('tracksJson = tracksJson,'));
    });

    test('setOwner(NATIVE) 后立刻补推快照（云歌缓冲超过 3 秒也不会被误判超时）', () {
      final svc = read('android/app/src/main/kotlin/com/lx/app/MusicPlaybackService.kt');
      final player = read('android/app/src/main/kotlin/com/lx/app/LxNativePlayer.kt');
      if (svc.isEmpty || player.isEmpty) return;
      expect(player, contains('fun announceOwnerNow()'));
      expect(svc, contains('player?.announceOwnerNow()'));
      expect(svc, contains('p.announceOwnerNow()'));
    });

    test('登录成功后回 HomeScreen（返回键不再直接退出）', () {
      final login = read('lib/screens/login_screen.dart');
      if (login.isEmpty) return;
      expect(login, contains("import '../home/home_screen.dart';"));
      expect(login, contains('MaterialPageRoute(builder: (_) => const HomeScreen()),'));
      expect(login, isNot(contains('const ChatScreen()')));
    });
  });

  group('2026-12-19 默认播放引擎切 native', () {
    test('原生默认值改为 native，Dart 回退常量仍在', () {
      final lx = read(
        'android/app/src/main/kotlin/com/lx/app/LxNativePlayer.kt',
      );
      final provider = read('lib/providers/music_player_provider.dart');
      if (lx.isEmpty || provider.isEmpty) return;
      expect(lx, contains('private const val ENGINE_DEFAULT = ENGINE_NATIVE'));
      expect(lx, contains('const val ENGINE_DART = "dart"'));
      expect(provider, contains("String _engineMode = 'native';"));
    });

    test('缓存上限 / 统计 / 清理 / 标签按当前引擎一套走', () {
      final provider = read('lib/providers/music_player_provider.dart');
      final settings = read('lib/screens/settings_screen.dart');
      if (provider.isEmpty || settings.isEmpty) return;
      expect(provider, contains('128MB 是当前引擎的预算'));
      expect(provider, contains('if (!kIsWeb && Platform.isAndroid && _isNativeEngine)'));
      expect(provider, contains('if (!_engineModeLoaded) return;'));
      expect(provider, contains('默认 native 后只算原生 SimpleCache'));
      expect(provider, contains('默认 native 后「已缓存」只看当前引擎那一套'));
      expect(settings, contains("Platform.isAndroid && player.engineMode == 'native'"));
    });
  });

  group('2026-12-19 原生播放错误要看得见', () {
    test('非 401/403 的播放错误经 onPlaybackError 交给服务报错', () {
      final lx = read(
        'android/app/src/main/kotlin/com/lx/app/LxNativePlayer.kt',
      );
      final service = read(
        'android/app/src/main/kotlin/com/lx/app/MusicPlaybackService.kt',
      );
      if (lx.isEmpty || service.isEmpty) return;
      expect(lx, contains('private val onPlaybackError: (String) -> Unit = {}'));
      expect(lx, contains('else onPlaybackError(playbackErrorMessage(error))'));
      expect(lx, contains('网络连接失败，请检查网络后重试'));
      expect(service, contains('onPlaybackError = { message -> onNativePlaybackError(message) }'));
      expect(service, contains('private fun onNativePlaybackError(message: String)'));
      expect(service, contains('cloudFromDart = fromDart'));
    });
  });
}
