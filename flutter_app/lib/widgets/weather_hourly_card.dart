import 'package:flutter/material.dart';

import '../models/weather_snapshot.dart';
import '../utils/weather_format.dart';

/// 详情页「逐小时预报」卡片：横向滚动的 24 小时，第一个是高亮「现在」。
class WeatherHourlyCard extends StatelessWidget {
  const WeatherHourlyCard({super.key, required this.weather});

  final WeatherNow weather;

  @override
  Widget build(BuildContext context) {
    final hours = weather.hourly;
    if (hours.isEmpty) return const SizedBox.shrink();
    final scheme = Theme.of(context).colorScheme;
    final dark = Theme.of(context).brightness == Brightness.dark;
    final nowBg = dark ? const Color(0xFF1E3A5F) : const Color(0xFFEAF2FF);
    final nowFg = dark ? const Color(0xFF93C5FD) : const Color(0xFF2563EB);
    final muted = scheme.onSurface.withValues(alpha: 0.56);
    final onSurface = scheme.onSurface;

    return Container(
      padding: const EdgeInsets.fromLTRB(14, 12, 14, 10),
      decoration: BoxDecoration(
        color: scheme.surface,
        borderRadius: BorderRadius.circular(24),
        border: Border.all(
          color: scheme.outlineVariant.withValues(alpha: 0.35),
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(Icons.schedule, size: 13, color: muted),
              const SizedBox(width: 5),
              Text(
                '逐小时预报',
                style: TextStyle(
                  fontSize: 12.5,
                  fontWeight: FontWeight.w600,
                  color: muted,
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),
          SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            physics: const BouncingScrollPhysics(),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                for (var i = 0; i < hours.length; i++)
                  _HourCell(
                    hour: hours[i],
                    isNow: i == 0,
                    nowBg: nowBg,
                    nowFg: nowFg,
                    muted: muted,
                    onSurface: onSurface,
                    dark: dark,
                  ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _HourCell extends StatelessWidget {
  const _HourCell({
    required this.hour,
    required this.isNow,
    required this.nowBg,
    required this.nowFg,
    required this.muted,
    required this.onSurface,
    required this.dark,
  });

  final WeatherHourly hour;
  final bool isNow;
  final Color nowBg;
  final Color nowFg;
  final Color muted;
  final Color onSurface;
  final bool dark;

  @override
  Widget build(BuildContext context) {
    final precip = hour.precipProb ?? 0;
    return Container(
      width: 54,
      margin: const EdgeInsets.only(right: 5),
      padding: const EdgeInsets.symmetric(vertical: 8),
      decoration: isNow
          ? BoxDecoration(color: nowBg, borderRadius: BorderRadius.circular(16))
          : null,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            formatHourLabel(hour.time, isNow: isNow),
            style: TextStyle(
              fontSize: 11.5,
              fontWeight: isNow ? FontWeight.w700 : FontWeight.w500,
              color: isNow ? nowFg : muted,
            ),
          ),
          const SizedBox(height: 8),
          Icon(
            weatherIcon(hour.weatherCode, isDay: hour.isDay),
            size: 22,
            color: weatherIconColor(hour.weatherCode,
                isDay: hour.isDay, dark: dark),
          ),
          const SizedBox(height: 8),
          Text(
            formatTemp(hour.temperature),
            style: TextStyle(
              fontSize: 14.5,
              fontWeight: FontWeight.w600,
              color: onSurface,
            ),
          ),
          const SizedBox(height: 4),
          Text(
            precip > 0 ? '${precip.round()}%' : '',
            style: TextStyle(
              fontSize: 10.5,
              fontWeight: FontWeight.w600,
              color: const Color(0xFF60A5FA),
            ),
          ),
        ],
      ),
    );
  }
}
