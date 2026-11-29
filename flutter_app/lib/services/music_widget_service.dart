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

    // ⚠️ 指纹里**不能带秒级 position**（2026-11-30 复查时改的）。
    //
    // 原来把 `position.inMilliseconds ~/ 1000` 塞进了指纹，结果是**每秒都变**：
    // 一秒钟要写 5 次 SharedPreferences（6 个 key）+ 调 1 次 updateWidget
    // 让系统重画 RemoteViews。而小组件上**根本没有进度条**（`lx_music_widget.xml`
    // 只有图标 + 歌名 + 歌手 + 一个播放态图标），position 写进去没有任何人读。
    //
    // 代价不是"性能优化"级别的：SharedPreferences 是 apply() 异步落盘但会持锁，
    // updateWidget 是跨进程调 AppWidgetManager、要 IPC 到 launcher。每秒各几次，
    // 在 V60 上会看出主线程掉帧，而且徒增功耗 —— 为了一个没人显示的字段。
    //
    // 现在指纹只含"变了才需要重画"的东西：哪首歌、什么标题歌手、放没放。
    // position / duration 仍然写进去（以后加进度条时不用改这里），但**只在
    // 上面那些东西变化时才顺手写一次**。
    final fingerprint =
        '${track?.id}|${track?.title}|${track?.artist}|$isPlaying';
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
