import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:home_widget/home_widget.dart';

import '../models/weather_snapshot.dart';
import '../utils/weather_format.dart';

/// 手机桌面天气窗口小部件的数据同步层。
///
/// `home_widget` 把天气快照写成 SharedPreferences 并通知原生
/// `LxWeatherWidgetProvider` 重绘；外观在原生五种尺寸的布局里。
/// 和音乐小组件一样：这里只是旁路展示，失败不能影响天气主流程。
class WeatherWidgetService {
  WeatherWidgetService._();

  static final WeatherWidgetService instance = WeatherWidgetService._();

  /// 五种预设尺寸的 Provider 全名（和 AndroidManifest 一一对应）。
  static const _providers = <String>[
    'com.lx.app.LxWeatherWidgetMiniProvider', // 2x1 迷你
    'com.lx.app.LxWeatherWidgetProvider', // 3x1 标准
    'com.lx.app.LxWeatherWidgetMediumProvider', // 3x2 中号
    'com.lx.app.LxWeatherWidgetWideProvider', // 5x1 天气时钟
    'com.lx.app.LxWeatherWidgetForecastProvider', // 5x2 天气预报
  ];

  bool _ready = false;
  String _lastFingerprint = '';

  Future<void> init() async {
    if (_ready || kIsWeb || !Platform.isAndroid) return;
    _ready = true;
  }

  Future<void> updateAll() async {
    for (final name in _providers) {
      await HomeWidget.updateWidget(qualifiedAndroidName: name);
    }
  }

  String _iconName(WeatherKind kind, {bool isDay = true}) {
    if (kind == WeatherKind.clear && !isDay) return 'night';
    return kind.name;
  }

  String _hhmm(DateTime t) {
    final local = t.toLocal();
    return '${local.hour.toString().padLeft(2, '0')}:'
        '${local.minute.toString().padLeft(2, '0')}';
  }

  /// 同步当前快照；snapshot 为空或没有天气数据时清空小组件（显示「打开 App 获取天气」）。
  Future<void> sync(WeatherSnapshot? snapshot, {bool usingCache = false}) async {
    if (kIsWeb || !Platform.isAndroid) return;
    await init();
    final weather = snapshot?.weather;
    if (snapshot == null || weather == null) {
      await clear();
      return;
    }

    final cur = weather.current;
    final today = weather.daily.isNotEmpty ? weather.daily.first : null;
    final range = (today?.tMin != null && today?.tMax != null)
        ? '${formatTemp(today!.tMin)} ~ ${formatTemp(today.tMax)}'
        : '';
    final fields = <String, String>{
      'weather_widget_icon':
          _iconName(weatherKindOf(cur.weatherCode), isDay: cur.isDay),
      'weather_widget_temp': formatTemp(cur.temperature),
      'weather_widget_condition': weatherText(cur.weatherCode),
      'weather_widget_place': snapshot.placeLabel,
      'weather_widget_range': range,
      'weather_widget_feels':
          cur.apparent == null ? '' : '体感 ${formatTemp(cur.apparent)}',
      'weather_widget_aqi':
          snapshot.aqi == null ? '' : '空气质量 AQI ${snapshot.aqi!.usAqi}',
      'weather_widget_updated':
          '${_hhmm(snapshot.updatedAt)} 更新${usingCache ? ' · 缓存' : ''}',
    };

    final days = weather.daily.take(3).toList(growable: false);
    for (var i = 0; i < 3; i++) {
      final n = i + 1;
      if (i < days.length) {
        final d = days[i];
        final label = i == 0
            ? '今天'
            : (i == 1
                ? '明天'
                : (d.date != null ? weekdayName(d.date!.weekday) : ''));
        final dayRange = (d.tMin != null && d.tMax != null)
            ? '${formatTemp(d.tMin)}~${formatTemp(d.tMax)}'
            : '';
        fields['weather_widget_day${n}_label'] = label;
        fields['weather_widget_day${n}_icon'] =
            _iconName(weatherKindOf(d.weatherCode));
        fields['weather_widget_day${n}_range'] = dayRange;
      } else {
        fields['weather_widget_day${n}_label'] = '';
        fields['weather_widget_day${n}_icon'] = 'cloudy';
        fields['weather_widget_day${n}_range'] = '';
      }
    }

    final fp = fields.entries.map((e) => '${e.key}=${e.value}').join('|');
    if (fp == _lastFingerprint) return;
    _lastFingerprint = fp;

    try {
      await HomeWidget.saveWidgetData<bool>('weather_widget_has_data', true);
      for (final e in fields.entries) {
        await HomeWidget.saveWidgetData<String>(e.key, e.value);
      }
      await HomeWidget.saveWidgetData<int>(
          'weather_widget_updated_at', snapshot.updatedAt.millisecondsSinceEpoch);
      await updateAll();
    } catch (e) {
      debugPrint('[WeatherWidget] 同步失败: $e');
    }
  }

  Future<void> clear() async {
    if (kIsWeb || !Platform.isAndroid) return;
    await init();
    if (_lastFingerprint == '__clear__') return;
    _lastFingerprint = '__clear__';
    try {
      await HomeWidget.saveWidgetData<bool>('weather_widget_has_data', false);
      await updateAll();
    } catch (e) {
      debugPrint('[WeatherWidget] 清空失败: $e');
    }
  }
}
