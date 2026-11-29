import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:home_widget/home_widget.dart';

import '../models/music_track.dart';

/// 手机桌面音乐窗口小部件的数据同步层。
///
/// `home_widget` 只负责把数据写进 SharedPreferences 并要求 AppWidgetProvider
/// 重绘；外观和 RemoteViews 在原生 `LxMusicWidgetProvider` 里。这里不直接
/// import Android 类，也不让小组件持有播放器真相。
class MusicWidgetService {
  MusicWidgetService._();

  static final MusicWidgetService instance = MusicWidgetService._();

  bool _ready = false;
  String _lastFingerprint = '';

  Future<void> init() async {
    if (_ready || kIsWeb || !Platform.isAndroid) return;
    _ready = true;
  }

  Future<void> sync({
    required MusicTrack? track,
    required bool isPlaying,
    required Duration position,
    required Duration duration,
  }) async {
    if (kIsWeb || !Platform.isAndroid) return;
    await init();

    final fingerprint = '${track?.id}|${track?.title}|${track?.artist}|'
        '$isPlaying|${position.inMilliseconds ~/ 1000}|${duration.inMilliseconds}';
    // 小组件允许系统自己刷新，但没有必要每一帧写；秒级足够显示进度，且不烧
    // MethodChannel / SharedPreferences。
    if (fingerprint == _lastFingerprint) return;
    _lastFingerprint = fingerprint;

    try {
      await HomeWidget.saveWidgetData<bool>('music_has_track', track != null);
      await HomeWidget.saveWidgetData<String>('music_title', track?.title ?? '');
      await HomeWidget.saveWidgetData<String>('music_artist', track?.artist ?? '');
      await HomeWidget.saveWidgetData<bool>('music_is_playing', isPlaying);
      await HomeWidget.saveWidgetData<int>(
          'music_duration_ms', duration.inMilliseconds);
      await HomeWidget.saveWidgetData<int>(
          'music_position_ms', position.inMilliseconds);
      await HomeWidget.updateWidget(
        qualifiedAndroidName: 'com.lx.app.LxMusicWidgetProvider',
      );
    } catch (e) {
      // 小组件是旁路展示，失败不能影响播放。
      debugPrint('[MusicWidget] 同步失败: $e');
    }
  }

  Future<void> clear() async {
    if (kIsWeb || !Platform.isAndroid) return;
    _lastFingerprint = '';
    try {
      await HomeWidget.saveWidgetData<bool>('music_has_track', false);
      await HomeWidget.saveWidgetData<String>('music_title', '');
      await HomeWidget.saveWidgetData<String>('music_artist', '');
      await HomeWidget.saveWidgetData<bool>('music_is_playing', false);
      await HomeWidget.updateWidget(
        qualifiedAndroidName: 'com.lx.app.LxMusicWidgetProvider',
      );
    } catch (e) {
      debugPrint('[MusicWidget] 清空失败: $e');
    }
  }
}
