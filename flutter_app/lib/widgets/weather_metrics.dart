import 'package:flutter/material.dart';

import '../models/weather_snapshot.dart';
import '../utils/weather_format.dart';

/// 详情页底部：当前天气指标（湿度/风/降水/紫外线/气压/能见度）+ 日出日落卡。
class WeatherMetrics extends StatelessWidget {
  const WeatherMetrics({super.key, required this.weather});

  final WeatherNow weather;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final muted = scheme.onSurface.withValues(alpha: 0.56);
    final cur = weather.current;
    final day0 = weather.daily.isNotEmpty ? weather.daily.first : null;
    final uv = day0?.uvMax;
    final uvText = uv == null ? '--' : '${uv.round()} · ${uvLevelText(uv)}';
    final tiles = [
      _MetricData(Icons.water_drop_outlined, '湿度', formatPercent(cur.humidity), '相对湿度'),
      _MetricData(
        Icons.air,
        '风',
        cur.windSpeed == null ? '--' : '${cur.windSpeed!.round()} km/h',
        '${windDirectionText(cur.windDirection)} · ${beaufortFromKmh(cur.windSpeed)} 级',
      ),
      _MetricData(Icons.grain, '降水概率', formatPercent(day0?.precipProbMax), '今日最高概率'),
      _MetricData(Icons.wb_sunny_outlined, '紫外线', uvText, '今日紫外线强度'),
      _MetricData(
        Icons.speed,
        '气压',
        cur.pressure == null ? '--' : '${cur.pressure!.round()} hPa',
        '海平面气压',
      ),
      _MetricData(Icons.visibility_outlined, '能见度', visibilityText(cur.visibility), '当前能见度'),
    ];
    return Column(
      children: [
        LayoutBuilder(
          builder: (context, constraints) {
            final tileWidth = (constraints.maxWidth - 10) / 2;
            return Wrap(
              spacing: 10,
              runSpacing: 10,
              children: [
                for (final data in tiles)
                  SizedBox(
                    width: tileWidth,
                    child: _MetricTile(data: data, muted: muted),
                  ),
              ],
            );
          },
        ),
        const SizedBox(height: 10),
        WeatherSunCard(day: day0),
      ],
    );
  }
}

class _MetricData {
  const _MetricData(this.icon, this.label, this.value, this.sub);

  final IconData icon;
  final String label;
  final String value;
  final String sub;
}

class _MetricTile extends StatelessWidget {
  const _MetricTile({required this.data, required this.muted});

  final _MetricData data;
  final Color muted;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Container(
      padding: const EdgeInsets.fromLTRB(13, 11, 13, 11),
      decoration: BoxDecoration(
        color: scheme.surface,
        borderRadius: BorderRadius.circular(20),
        border: Border.all(
          color: scheme.outlineVariant.withValues(alpha: 0.35),
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(data.icon, size: 13, color: muted),
              const SizedBox(width: 5),
              Text(
                data.label,
                style: TextStyle(
                  fontSize: 11.5,
                  fontWeight: FontWeight.w600,
                  color: muted,
                ),
              ),
            ],
          ),
          const SizedBox(height: 7),
          Text(
            data.value,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontSize: 19,
              fontWeight: FontWeight.w700,
              color: scheme.onSurface,
            ),
          ),
          const SizedBox(height: 3),
          Text(
            data.sub,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontSize: 11.5,
              color: muted,
            ),
          ),
        ],
      ),
    );
  }
}

/// 日出 / 日落 / 昼长。
class WeatherSunCard extends StatelessWidget {
  const WeatherSunCard({super.key, required this.day});

  final WeatherDaily? day;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final muted = scheme.onSurface.withValues(alpha: 0.56);
    var dayLength = '--';
    final rise = day?.sunrise;
    final set = day?.sunset;
    if (rise != null && set != null) {
      final diff = set.difference(rise);
      if (!diff.isNegative) {
        dayLength = '${diff.inHours} 小时 ${diff.inMinutes % 60} 分';
      }
    }
    Widget entry(IconData icon, String label, String value) {
      return Expanded(
        child: Column(
          children: [
            Icon(icon, size: 19, color: muted),
            const SizedBox(height: 6),
            Text(
              label,
              style: TextStyle(fontSize: 11.5, color: muted),
            ),
            const SizedBox(height: 2),
            Text(
              value,
              style: TextStyle(
                fontSize: 14.5,
                fontWeight: FontWeight.w700,
                color: scheme.onSurface,
              ),
            ),
          ],
        ),
      );
    }

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 13),
      decoration: BoxDecoration(
        color: scheme.surface,
        borderRadius: BorderRadius.circular(22),
        border: Border.all(
          color: scheme.outlineVariant.withValues(alpha: 0.35),
        ),
      ),
      child: Row(
        children: [
          entry(Icons.wb_sunny_outlined, '日出', formatClock(rise)),
          entry(Icons.nights_stay_outlined, '日落', formatClock(set)),
          entry(Icons.timelapse_outlined, '昼长', dayLength),
        ],
      ),
    );
  }
}
