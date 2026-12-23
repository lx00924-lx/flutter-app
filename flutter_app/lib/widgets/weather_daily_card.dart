import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../models/weather_snapshot.dart';
import '../utils/weather_format.dart';

/// 详情页「7 天预报」卡片：日期名、天气图标、降水概率、最低/最高温与温度区间条。
class WeatherDailyCard extends StatelessWidget {
  const WeatherDailyCard({super.key, required this.weather});

  final WeatherNow weather;

  @override
  Widget build(BuildContext context) {
    final days = weather.daily;
    if (days.isEmpty) return const SizedBox.shrink();
    final scheme = Theme.of(context).colorScheme;
    final dark = Theme.of(context).brightness == Brightness.dark;
    final muted = scheme.onSurface.withValues(alpha: 0.56);
    final onSurface = scheme.onSurface;
    final lows = days.map((d) => d.tMin).whereType<double>();
    final highs = days.map((d) => d.tMax).whereType<double>();
    final minAll = lows.isEmpty ? 0.0 : lows.reduce(math.min);
    final maxAll = highs.isEmpty ? 1.0 : highs.reduce(math.max);
    final span = math.max(1.0, maxAll - minAll);

    return Container(
      padding: const EdgeInsets.fromLTRB(16, 12, 12, 8),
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
              Icon(Icons.wb_sunny_outlined, size: 13, color: muted),
              const SizedBox(width: 5),
              Text(
                '7 天预报',
                style: TextStyle(
                  fontSize: 12.5,
                  fontWeight: FontWeight.w600,
                  color: muted,
                ),
              ),
            ],
          ),
          const SizedBox(height: 4),
          for (var i = 0; i < days.length; i++) ...[
            if (i > 0)
              Divider(
                height: 1,
                color: scheme.outlineVariant.withValues(alpha: 0.28),
              ),
            _DailyRow(
              day: days[i],
              index: i,
              minAll: minAll,
              span: span,
              muted: muted,
              onSurface: onSurface,
              dark: dark,
            ),
          ],
        ],
      ),
    );
  }
}

class _DailyRow extends StatelessWidget {
  const _DailyRow({
    required this.day,
    required this.index,
    required this.minAll,
    required this.span,
    required this.muted,
    required this.onSurface,
    required this.dark,
  });

  final WeatherDaily day;
  final int index;
  final double minAll;
  final double span;
  final Color muted;
  final Color onSurface;
  final bool dark;

  @override
  Widget build(BuildContext context) {
    final tMin = day.tMin ?? 0.0;
    final tMax = day.tMax ?? 0.0;
    final low = ((tMin - minAll) / span).clamp(0.0, 1.0).toDouble();
    final frac = ((tMax - tMin) / span).clamp(0.06, 1.0).toDouble();
    final label = index == 0
        ? '今天'
        : index == 1
            ? '明天'
            : weekdayName(day.date?.weekday ?? 1);
    final prob = day.precipProbMax ?? 0;
    final iconColor =
        weatherIconColor(day.weatherCode, isDay: true, dark: dark);
    final soft = muted;

    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 9),
      child: Row(
        children: [
          SizedBox(
            width: 38,
            child: Text(
              label,
              maxLines: 1,
              style: TextStyle(
                fontSize: 13,
                fontWeight: index < 2 ? FontWeight.w700 : FontWeight.w500,
                color: onSurface,
              ),
            ),
          ),
          Icon(weatherIcon(day.weatherCode, isDay: true), size: 20, color: iconColor),
          const SizedBox(width: 4),
          SizedBox(
            width: 34,
            child: Text(
              prob > 0 ? '${prob.round()}%' : '',
              style: const TextStyle(
                fontSize: 10.5,
                fontWeight: FontWeight.w600,
                color: Color(0xFF60A5FA),
              ),
            ),
          ),
          SizedBox(
            width: 32,
            child: FittedBox(
              fit: BoxFit.scaleDown,
              alignment: Alignment.centerRight,
              child: Text(
                formatTemp(tMin),
                style: TextStyle(fontSize: 12.5, color: soft),
              ),
            ),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: SizedBox(
              height: 14,
              child: LayoutBuilder(
                builder: (context, constraints) {
                  final track = constraints.maxWidth;
                  final barWidth = math.max(8.0, frac * track);
                  final maxLeft = math.max(0.0, track - barWidth);
                  final left = math.min(maxLeft, low * track);
                  return Stack(
                    alignment: Alignment.centerLeft,
                    children: [
                      Container(
                        height: 5,
                        decoration: BoxDecoration(
                          color: onSurface.withValues(alpha: 0.08),
                          borderRadius: BorderRadius.circular(5),
                        ),
                      ),
                      Positioned(
                        left: left,
                        width: barWidth,
                        child: Container(
                          height: 5,
                          decoration: BoxDecoration(
                            borderRadius: BorderRadius.circular(5),
                            gradient: const LinearGradient(
                              colors: [Color(0xFF60A5FA), Color(0xFFFBBF24)],
                            ),
                          ),
                        ),
                      ),
                    ],
                  );
                },
              ),
            ),
          ),
          const SizedBox(width: 8),
          SizedBox(
            width: 32,
            child: FittedBox(
              fit: BoxFit.scaleDown,
              alignment: Alignment.centerRight,
              child: Text(
                formatTemp(tMax),
                style: TextStyle(
                  fontSize: 12.5,
                  fontWeight: FontWeight.w600,
                  color: onSurface,
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}
