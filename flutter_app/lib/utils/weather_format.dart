import 'package:flutter/material.dart';

/// 天气现象大类（WMO code 归并），用于图标 / 插画 / 文案。
enum WeatherKind { clear, partly, cloudy, fog, drizzle, rain, snow, thunder }

WeatherKind weatherKindOf(int? code) {
  if (code == null) return WeatherKind.cloudy;
  if (code == 0) return WeatherKind.clear;
  if (code == 1 || code == 2) return WeatherKind.partly;
  if (code == 3) return WeatherKind.cloudy;
  if (code == 45 || code == 48) return WeatherKind.fog;
  if (code >= 51 && code <= 57) return WeatherKind.drizzle;
  if ((code >= 61 && code <= 67) || (code >= 80 && code <= 82)) {
    return WeatherKind.rain;
  }
  if ((code >= 71 && code <= 77) || (code >= 85 && code <= 86)) {
    return WeatherKind.snow;
  }
  if (code >= 95) return WeatherKind.thunder;
  return WeatherKind.cloudy;
}

String weatherText(int? code) {
  switch (code) {
    case 0:
      return '晴';
    case 1:
    case 2:
      return '多云';
    case 3:
      return '阴';
    case 45:
    case 48:
      return '雾';
    case 51:
      return '小毛毛雨';
    case 53:
    case 55:
      return '毛毛雨';
    case 56:
    case 57:
      return '冻毛毛雨';
    case 61:
      return '小雨';
    case 63:
      return '中雨';
    case 65:
      return '大雨';
    case 66:
    case 67:
      return '冻雨';
    case 71:
      return '小雪';
    case 73:
      return '中雪';
    case 75:
      return '大雪';
    case 77:
      return '米雪';
    case 80:
      return '阵雨';
    case 81:
      return '强阵雨';
    case 82:
      return '暴雨';
    case 85:
    case 86:
      return '阵雪';
    case 95:
      return '雷阵雨';
    case 96:
    case 99:
      return '雷阵雨伴冰雹';
    default:
      return '未知';
  }
}

IconData weatherIcon(int? code, {bool isDay = true}) {
  final kind = weatherKindOf(code);
  switch (kind) {
    case WeatherKind.clear:
      return isDay ? Icons.wb_sunny_outlined : Icons.dark_mode_outlined;
    case WeatherKind.partly:
      return isDay ? Icons.wb_cloudy_outlined : Icons.nights_stay_outlined;
    case WeatherKind.cloudy:
      return Icons.cloud_outlined;
    case WeatherKind.fog:
      return Icons.blur_on;
    case WeatherKind.drizzle:
      return Icons.grain;
    case WeatherKind.rain:
      return Icons.water_drop_outlined;
    case WeatherKind.snow:
      return Icons.ac_unit;
    case WeatherKind.thunder:
      return Icons.flash_on_outlined;
  }
}

/// 图标在浅色 / 深色卡片上的配色（列表里的天气小图标用）。
Color weatherIconColor(int? code, {required bool isDay, required bool dark}) {
  final kind = weatherKindOf(code);
  switch (kind) {
    case WeatherKind.clear:
      if (!isDay) return dark ? const Color(0xFF93C5FD) : const Color(0xFF60A5FA);
      return dark ? const Color(0xFFFCD34D) : const Color(0xFFF59E0B);
    case WeatherKind.partly:
      return isDay
          ? (dark ? const Color(0xFFFCD34D) : const Color(0xFFF59E0B))
          : (dark ? const Color(0xFF7DD3FC) : const Color(0xFF60A5FA));
    case WeatherKind.cloudy:
    case WeatherKind.fog:
      return dark ? const Color(0xFFBFDBFE) : const Color(0xFF64748B);
    case WeatherKind.drizzle:
    case WeatherKind.rain:
      return dark ? const Color(0xFF93C5FD) : const Color(0xFF3B82F6);
    case WeatherKind.snow:
      return dark ? const Color(0xFFBFDBFE) : const Color(0xFF7DD3FC);
    case WeatherKind.thunder:
      return const Color(0xFFFBBF24);
  }
}

/// 主界面 / 详情页左上角的随钟点变化文案（与预览稿 `timeCopy()` 一致）。
List<String> timeCopyForHour(int hour) {
  if (hour < 5) return const ['夜深了，早点休息', '愿你安然入眠'];
  if (hour < 9) return const ['早上好', '新的一天，慢慢来'];
  if (hour < 12) return const ['上午好', '记得喝口水'];
  if (hour < 14) return const ['中午好', '记得好好吃饭'];
  if (hour < 18) return const ['下午好', '歇一会儿吧'];
  if (hour < 23) return const ['晚上好', '今天辛苦了'];
  return const ['夜深了，早点休息', '愿你安然入眠'];
}

/// 主界面问候语前半段（头部显示 `夜深了 · 用户名`）。
String greetingForHour(int hour) {
  if (hour < 5) return '夜深了';
  if (hour < 11) return '早上好';
  if (hour < 14) return '中午好';
  if (hour < 18) return '下午好';
  return '晚上好';
}

String weekdayName(int weekday) {
  const names = ['周一', '周二', '周三', '周四', '周五', '周六', '周日'];
  if (weekday < 1 || weekday > 7) return '';
  return names[weekday - 1];
}

String formatUpdatedTime(DateTime? time, {DateTime? now}) {
  if (time == null || time.millisecondsSinceEpoch <= 0) return '尚未更新';
  final cur = now ?? DateTime.now();
  var diff = cur.difference(time);
  if (diff.isNegative) diff = Duration.zero;
  if (diff.inMinutes < 1) return '刚刚更新';
  if (diff.inMinutes < 60) return '${diff.inMinutes} 分钟前更新';
  if (diff.inHours < 24) return '${diff.inHours} 小时前更新';
  return '${diff.inDays} 天前更新';
}

String formatTemp(double? t) => t == null ? '--' : '${t.round()}°';

String formatPercent(double? v) => v == null ? '--' : '${v.round()}%';

/// 风向（度）→ 八方位中文风名。
String windDirectionText(double? deg) {
  if (deg == null) return '风向未知';
  const dirs = ['北风', '东北风', '东风', '东南风', '南风', '西南风', '西风', '西北风'];
  final normalized = ((deg % 360) + 360) % 360;
  final idx = ((normalized + 22.5) ~/ 45) % 8;
  return dirs[idx];
}

/// 蒲福风级（km/h → 0~12 级）。
int beaufortFromKmh(double? kmh) {
  if (kmh == null || kmh < 1) return 0;
  const upper = [1, 6, 12, 20, 29, 39, 50, 62, 75, 89, 103, 118];
  for (var i = 0; i < upper.length; i++) {
    if (kmh < upper[i]) return i;
  }
  return 12;
}

String uvLevelText(double? uv) {
  if (uv == null) return '--';
  if (uv < 3) return '低';
  if (uv < 6) return '中等';
  if (uv < 8) return '高';
  if (uv < 11) return '很高';
  return '极高';
}

String visibilityText(double? meters) {
  if (meters == null) return '--';
  final km = meters / 1000.0;
  if (km >= 10) return '${km.round()} km';
  return '${km.toStringAsFixed(1)} km';
}

/// 日出 / 日落 `HH:mm`。
String formatClock(DateTime? t) {
  if (t == null) return '--:--';
  final hh = t.hour.toString().padLeft(2, '0');
  final mm = t.minute.toString().padLeft(2, '0');
  return '$hh:$mm';
}

String formatHourLabel(DateTime? t, {bool isNow = false}) {
  if (isNow) return '现在';
  if (t == null) return '--';
  return '${t.hour.toString().padLeft(2, '0')}时';
}

/// 两个时刻之间是否差超过 [duration]（用于「回来时过期即刷」和 15 分钟周期）。
bool isOlderThan(DateTime? at, Duration duration, {DateTime? now}) {
  if (at == null || at.millisecondsSinceEpoch <= 0) return true;
  final cur = now ?? DateTime.now();
  return cur.difference(at) >= duration;
}
