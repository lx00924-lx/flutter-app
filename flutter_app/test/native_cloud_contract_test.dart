import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:lxai_app/services/music_notification_service.dart';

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
      expect(dart, contains('void Function(String message, String trackId)? onEngineError'));
    });

    test('provider 把 onEngineError 接到 _error', () {
      final provider = read('lib/providers/music_player_provider.dart');
      if (provider.isEmpty) return;
      expect(
        provider,
        contains('MusicNotificationService.instance.onEngineError = _onNativeEngineError;'),
      );
      expect(provider, contains('void _onNativeEngineError(String message, String trackId)'));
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
      expect(lx, contains('fun retryCurrentCloudTicket('));
      expect(lx, contains('expectedTrackId: String = ""'));
      expect(lx, contains('expectedServerId: String = ""'));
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
      expect(lx, contains('private val onPlaybackError: (String, String) -> Unit = { _, _ -> }'));
      expect(lx, contains('else onPlaybackError(playbackErrorMessage(error), errorTrackId)'));
      expect(lx, contains('网络连接失败，请检查网络后重试'));
      expect(service, contains('onPlaybackError = { message, trackId -> onNativePlaybackError(message, trackId) }'));
      expect(service, contains('private fun onNativePlaybackError(message: String, trackId: String)'));
      expect(service, contains('cloudFromDart = fromDart'));
    });
  });

  group('2026-12-19 豆包审阅修复（P0/P1）', () {
    test('「已缓存」标签 native 下不再扫旧 Dart 缓存', () {
      final provider = read('lib/providers/music_player_provider.dart');
      if (provider.isEmpty) return;
      expect(provider, contains('final useNative = !kIsWeb && Platform.isAndroid && _isNativeEngine;'));
      expect(provider, contains('if (!useNative) {'));
      expect(provider, contains('if (useNative) {'));
    });

    test('异步换票 / 错误回调带曲目与代次守卫，失败收尾改名 failNativePlayback', () {
      final service = read(
        'android/app/src/main/kotlin/com/lx/app/MusicPlaybackService.kt',
      );
      final lx = read(
        'android/app/src/main/kotlin/com/lx/app/LxNativePlayer.kt',
      );
      final bridge = read(
        'android/app/src/main/kotlin/com/lx/app/MusicNotificationBridge.kt',
      );
      final dart = read('lib/services/music_notification_service.dart');
      final provider = read('lib/providers/music_player_provider.dart');
      if (service.isEmpty || lx.isEmpty || bridge.isEmpty || dart.isEmpty || provider.isEmpty) {
        return;
      }
      expect(service, contains('private fun failNativePlayback(message: String, trackId: String, fromDart: Boolean)'));
      expect(service, isNot(contains('failCloudPlayback(')));
      expect(service, contains('onTrackChanged = { cloudRequestSeq++ }'));
      expect(service, contains('private fun onCloudTicketExpired(errorTrackId: String)'));
      expect(service, contains('if (seq != cloudRequestSeq) return@post'));
      expect(lx, contains('private val onTrackChanged: () -> Unit = {}'));
      expect(lx, contains('onTrackChanged()'));
      expect(lx, contains('val autoplay = player.playWhenReady'));
      expect(bridge, contains('fun sendEngineError(message: String, trackId: String = "")'));
      expect(dart, contains("raw['trackId']"));
      expect(provider, contains('if (trackId.isNotEmpty && trackId != curId)'));
    });

    test('原生歌词：加载失败不伪装成没有歌词，样式只在首次 / 变更时设置', () {
      final lyrics = read('android/app/src/main/kotlin/com/lx/app/NativeLyrics.kt');
      if (lyrics.isEmpty) return;
      expect(lyrics, contains('loadFailed -> "歌词加载失败"'));
      expect(lyrics, contains('if (!wasShowing || scale != appliedTextScale)'));
      expect(lyrics, contains('if (!wasShowing || color != appliedColor)'));
      expect(lyrics, contains('if (err == "这首歌没有歌词") return null'));
    });
  });

  group('2026-12-19 歌词归原生（第 9 块剩余项）', () {
    test('原生歌词控制器：同源缓存 + 原生取歌词 + 同口径解析', () {
      final lyrics = read('android/app/src/main/kotlin/com/lx/app/NativeLyrics.kt');
      if (lyrics.isEmpty) return;
      expect(lyrics, contains('object NativeLyricsParser'));
      expect(lyrics, contains('fun parse(raw: String): NativeLyrics'));
      expect(lyrics, contains('fun activeIndex(positionMs: Long): Int'));
      expect(lyrics, contains(r'"lyrics_$serverId.lrc"'));
      expect(lyrics, contains('/api/music/'));
      expect(lyrics, contains('/lyrics?userId='));
      expect(lyrics, contains('object NativeLyricsSettings'));
      expect(lyrics, contains('class NativeLyricsController'));
      expect(lyrics, contains('fun onPositionChanged(posMs: Long)'));
      expect(lyrics, contains('MusicNotificationBridge.lyricIndex = if (hasLines) found else -1'));
    });

    test('native 模式 Dart 不再推歌词，原生服务驱动浮窗/小组件/快照', () {
      final provider = read('lib/providers/music_player_provider.dart');
      final widget = read('android/app/src/main/kotlin/com/lx/app/LxMusicWidgetProvider.kt');
      final service = read('android/app/src/main/kotlin/com/lx/app/MusicPlaybackService.kt');
      final player = read('android/app/src/main/kotlin/com/lx/app/LxNativePlayer.kt');
      final main = read('android/app/src/main/kotlin/com/lx/app/MainActivity.kt');
      if (provider.isEmpty || widget.isEmpty || service.isEmpty || player.isEmpty || main.isEmpty) {
        return;
      }
      expect(provider, contains('await DesktopLyricsService.instance.syncNativeSettings'));
      expect(provider, contains('await _pushNativeLyricPaths()'));
      expect(provider, contains('reloadNativeLyrics()'));
      expect(provider, isNot(contains('MusicWidgetService.instance.syncLyricOnly(')));
      expect(widget, contains('fun pushLyricsFromNative('));
      expect(service, contains('NativeLyricsController(this)'));
      expect(service, contains('onSnapshot = { pos -> nativeLyrics?.onPositionChanged(pos) }'));
      expect(service, contains('lyricsOn = NativeLyricsSettings.desktopLyricsEnabled(ctx)'));
      expect(service, contains('nativeLyrics?.release()'));
      expect(player, contains('private val onSnapshot: (Long) -> Unit = {}'));
      expect(player, contains('onSnapshot(pos)'));
      expect(player, contains('"lyricIndex" to MusicNotificationBridge.lyricIndex'));
      expect(main, contains('"syncNativeSettings"'));
      expect(main, contains('"setLocalLyricPaths"'));
      expect(main, contains('"reloadLyrics"'));
    });

    test('快照里的原生歌词字段可解析，旧快照缺字段仍兼容', () {
      final raw = <String, Object?>{
        'owner': 'NATIVE',
        'index': 1,
        'isPlaying': true,
        'positionMs': 12000,
        'durationMs': 240000,
        'trackKey': 'server:abc',
        'shuffle': false,
        'repeatMode': 'all',
        'queueVersion': 3,
      };
      final old = MusicEngineSnapshot.tryParse(raw);
      expect(old, isNotNull);
      expect(old!.lyricLine, '');
      expect(old.lyricNext, '');
      expect(old.lyricIndex, -1);

      final parsed = MusicEngineSnapshot.tryParse({
        ...raw,
        'lyricLine': '第一句',
        'lyricNext': '第二句',
        'lyricIndex': 2,
      });
      expect(parsed, isNotNull);
      expect(parsed!.lyricLine, '第一句');
      expect(parsed.lyricNext, '第二句');
      expect(parsed.lyricIndex, 2);
    });

    test('App 内歌词高亮在 native 下优先用原生下标，越界有保护', () {
      final view = read('lib/widgets/lyrics_view.dart');
      final screen = read('lib/screens/music_screen.dart');
      if (view.isEmpty || screen.isEmpty) return;
      expect(view, contains('this.activeIndexOverride'));
      expect(view, contains('override.clamp(-1, widget.lyrics.lines.length - 1)'));
      expect(screen, contains('activeIndexOverride: player.nativeLyricIndex'));
    });
  });
}
