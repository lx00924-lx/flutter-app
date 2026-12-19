import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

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

  /// 四种预设尺寸的 Provider 全名。
  ///
  /// ⚠️ **每次都必须全部刷新**（[updateAll]）：用户可能同时放了 2×1 和 4×2
  /// 两个，只更新原来那一个的话，另一个就一直是旧数据 ——
  /// 症状是"有个小组件不动了"，而且看不出为什么。
  static const _providers = <String>[
    'com.lx.app.LxMusicWidgetProvider', // 4x1 标准
    'com.lx.app.LxMusicWidgetMiniProvider', // 2x1 迷你
    'com.lx.app.LxMusicWidgetSquareProvider', // 2x2 方形
    'com.lx.app.LxMusicWidgetLargeProvider', // 4x2 大号
  ];

  /// 让四个尺寸都重绘一遍。
  Future<void> updateAll() async {
    for (final name in _providers) {
      await HomeWidget.updateWidget(qualifiedAndroidName: name);
    }
  }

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
    Uint8List? artwork,
    String lyric = '',
    bool shuffle = false,
    String repeatMode = 'all',
    bool lyricsOn = false,
  }) async {
    if (kIsWeb || !Platform.isAndroid) return;
    await init();

    // ⚠️ 指纹里**不能带秒级 position**（2026-11-30 复查时改的）。
    //
    // 原来把 `position.inMilliseconds ~/ 1000` 塞进了指纹，结果是**每秒都变**：
    // 一秒钟要写 5 次 SharedPreferences + 调 1 次 updateWidget 让系统重画
    // RemoteViews。代价不是"性能优化"级别的：SharedPreferences 会持锁，
    // updateWidget 是跨进程调 AppWidgetManager、要 IPC 到 launcher。
    //
    // 现在指纹只含"变了才需要重画"的东西：哪首歌、什么标题歌手、放没放、
    // 有没有封面、歌词第几句。position / duration 仍写进去（以后加进度条时
    // 不用改这里），但只在上面那些变化时才顺手写一次。
    //
    // ⚠️ 歌词用**内容**进指纹（不是"有没有"）：换句必须重画，
    // 否则小组件上的歌词会一直停在第一句。
    final fingerprint = '${track?.id}|${track?.title}|${track?.artist}|'
        '$isPlaying|${artwork?.length ?? 0}|$lyric|$shuffle|$repeatMode|$lyricsOn';
    if (fingerprint == _lastFingerprint) return;
    _lastFingerprint = fingerprint;
    // 全量写会覆盖歌词两键，让 syncLyricOnly 的指纹失效（2026-12-11）。
    _lastLyricFingerprint = '';

    try {
      await HomeWidget.saveWidgetData<bool>('music_has_track', track != null);
      await HomeWidget.saveWidgetData<String>('music_title', track?.title ?? '');
      await HomeWidget.saveWidgetData<String>('music_artist', track?.artist ?? '');
      await HomeWidget.saveWidgetData<bool>('music_is_playing', isPlaying);
      await HomeWidget.saveWidgetData<int>(
          'music_duration_ms', duration.inMilliseconds);
      await HomeWidget.saveWidgetData<int>(
          'music_position_ms', position.inMilliseconds);
      await HomeWidget.saveWidgetData<String>('music_lyric', lyric);
      // 三颗新按钮的状态（用户 2026-11-30 晚要的）。
      await HomeWidget.saveWidgetData<bool>('music_shuffle', shuffle);
      await HomeWidget.saveWidgetData<String>('music_repeat', repeatMode);
      await HomeWidget.saveWidgetData<bool>('music_lyrics_on', lyricsOn);

      // 封面存 Base64 而不是 Uint8List：SharedPreferences 只吃基础类型，
      // 直接存字节数组读出来会变成 List<int>，Kotlin 那边还得再转一次。
      if (artwork != null && artwork.isNotEmpty) {
        await HomeWidget.saveWidgetData<String>(
            'music_art_png', base64Encode(artwork));
      } else {
        await HomeWidget.saveWidgetData<String>('music_art_png', '');
      }

      await updateAll();
    } catch (e) {
      // 小组件是旁路展示，失败不能影响播放。
      debugPrint('[MusicWidget] 同步失败: $e');
    }
  }

  String _lastLyricFingerprint = '';

  /// 旧版在 engine=native 下用来只写歌词行和「词」按钮这两个键（2026-12-11）。
  ///
  /// ⚠️ 2026-12-19 起 **native 下已不再调用它**：歌词行 / 「词」键也归原生
  /// （`LxMusicWidgetProvider.pushLyricsFromNative`），所以 `MusicPlayerProvider._syncWidget`
  /// 在 native 下直接 return，避免和原生抢同一个键。保留此方法供 Dart 回退 / 排查用，
  /// 别在 native 模式重新启用；Dart 回退走全量 [sync]，播放态 / 封面等这才是唯一写入方。
  Future<void> syncLyricOnly({
    required String lyric,
    required bool lyricsOn,
  }) async {
    if (kIsWeb || !Platform.isAndroid) return;
    await init();
    final fp = '$lyric|$lyricsOn';
    if (fp == _lastLyricFingerprint) return;
    _lastLyricFingerprint = fp;
    // native 期间原生改过其余键，切回 Dart 时全量 sync 不能因为指纹和切换前一样就跳过。
    _lastFingerprint = '';
    try {
      await HomeWidget.saveWidgetData<String>('music_lyric', lyric);
      await HomeWidget.saveWidgetData<bool>('music_lyrics_on', lyricsOn);
      await updateAll();
    } catch (e) {
      // 同 sync：旁路展示，失败不影响播放。
      debugPrint('[MusicWidget] 歌词同步失败: $e');
    }
  }

  Future<void> clear() async {
    if (kIsWeb || !Platform.isAndroid) return;
    _lastFingerprint = '';
    _lastLyricFingerprint = '';
    try {
      await HomeWidget.saveWidgetData<bool>('music_has_track', false);
      await HomeWidget.saveWidgetData<String>('music_title', '');
      await HomeWidget.saveWidgetData<String>('music_artist', '');
      await HomeWidget.saveWidgetData<bool>('music_is_playing', false);
      await HomeWidget.saveWidgetData<int>('music_duration_ms', 0);
      await HomeWidget.saveWidgetData<int>('music_position_ms', 0);
      await HomeWidget.saveWidgetData<bool>('music_shuffle', false);
      await HomeWidget.saveWidgetData<String>('music_repeat', 'all');
      await HomeWidget.saveWidgetData<bool>('music_lyrics_on', false);
      // 歌词和封面也要清 —— 不清的话「停止播放」后小组件上还挂着上一首的
      // 歌词行和封面图，看起来像还在放。
      await HomeWidget.saveWidgetData<String>('music_lyric', '');
      await HomeWidget.saveWidgetData<String>('music_art_png', '');
      await updateAll();
    } catch (e) {
      debugPrint('[MusicWidget] 清空失败: $e');
    }
  }
}
