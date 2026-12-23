import 'package:flutter/material.dart';

import '../models/weather_snapshot.dart';
import '../utils/weather_format.dart';
import 'weather_art.dart';

/// 详情页主视觉卡（对齐豆包参考图，2026-12-24 定稿）。
///
/// 淡蓝磨砂玻璃底 + 左侧动态天气插画 + 右侧大号细字重温度 / 天气状况 +
/// 底部半透明三联胶囊（体感 / 最高 / 最低）。字体用主界面字体，不用衬线体。
class WeatherDetailHero extends StatelessWidget {
  const WeatherDetailHero({super.key, required this.snapshot});

  final WeatherSnapshot snapshot;

  @override
  Widget build(BuildContext context) {
    final dark = Theme.of(context).brightness == Brightness.dark;
    final weather = snapshot.weather;
    if (weather == null) return const SizedBox.shrink();
    final cur = weather.current;
    final day0 = weather.daily.isNotEmpty ? weather.daily.first : null;
    final scheme = Theme.of(context).colorScheme;
    final textColor = scheme.onSurface;

    final bg = dark
        ? const [
            Color(0xEB283E73),
            Color(0xEB1B2A52),
            Color(0xEB121D3B),
          ]
        : const [
            Color(0xFFEFF6FF),
            Color(0xFFDEEBFD),
            Color(0xFFD2E2FA),
          ];
    final pillBg = dark
        ? const Color(0x5C0A1226)
        : Colors.white.withValues(alpha: 0.62);
    final pillBorder = dark
        ? Colors.white.withValues(alpha: 0.10)
        : Colors.white.withValues(alpha: 0.92);
    final iconBg = dark
        ? const Color(0x2996E5FA)
        : const Color(0xFFE1EDFC);
    final iconFg = dark ? const Color(0xFF93C5FD) : const Color(0xFF2E74D6);
    final condColor = dark ? const Color(0xFFE2E8F0) : const Color(0xFF1F3A5F);
    final divider = dark
        ? Colors.white.withValues(alpha: 0.12)
        : const Color(0xFF0F172A).withValues(alpha: 0.08);

    Widget pill(IconData icon, String label, String value) {
      return Expanded(
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 2),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Container(
                width: 26,
                height: 26,
                decoration: BoxDecoration(color: iconBg, shape: BoxShape.circle),
                alignment: Alignment.center,
                child: Icon(icon, size: 14, color: iconFg),
              ),
              const SizedBox(width: 4),
              Flexible(
                child: Text(
                  label,
                  maxLines: 1,
                  overflow: TextOverflow.clip,
                  softWrap: false,
                  style: TextStyle(fontSize: 11, color: scheme.outline),
                ),
              ),
              const SizedBox(width: 4),
              Flexible(
                child: FittedBox(
                  fit: BoxFit.scaleDown,
                  child: Text(
                    value,
                    style: TextStyle(
                      fontSize: 16,
                      fontWeight: FontWeight.w600,
                      color: textColor,
                      fontFeatures: const [FontFeature.tabularFigures()],
                    ),
                  ),
                ),
              ),
            ],
          ),
        ),
      );
    }

    return Container(
      padding: const EdgeInsets.fromLTRB(12, 8, 14, 14),
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(34),
        gradient: LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          stops: const [0.0, 0.5, 1.0],
          colors: bg,
        ),
        border: Border.all(
          color: dark
              ? Colors.white.withValues(alpha: 0.08)
              : Colors.white.withValues(alpha: 0.85),
        ),
        boxShadow: [
          BoxShadow(
            color: dark
                ? Colors.black.withValues(alpha: 0.35)
                : const Color(0xFF6482BE).withValues(alpha: 0.16),
            blurRadius: 34,
            offset: const Offset(0, 16),
          ),
        ],
      ),
      child: Column(
        children: [
          Row(
            children: [
              WeatherHeroArt(
                weatherCode: cur.weatherCode,
                isDay: cur.isDay,
              ),
              Expanded(
                child: Column(
                  children: [
                    FittedBox(
                      fit: BoxFit.scaleDown,
                      child: Text(
                        formatTemp(cur.temperature),
                        style: TextStyle(
                          fontSize: 92,
                          height: 0.9,
                          fontWeight: FontWeight.w300,
                          letterSpacing: -3,
                          color: textColor,
                          fontFeatures: const [FontFeature.tabularFigures()],
                        ),
                      ),
                    ),
                    const SizedBox(height: 10),
                    Text(
                      weatherText(cur.weatherCode),
                      style: TextStyle(
                        fontSize: 22,
                        fontWeight: FontWeight.w600,
                        letterSpacing: 2,
                        color: condColor,
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
          const SizedBox(height: 4),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 8),
            decoration: BoxDecoration(
              color: pillBg,
              borderRadius: BorderRadius.circular(22),
              border: Border.all(color: pillBorder, width: 1),
            ),
            child: Row(
              children: [
                pill(Icons.thermostat, '体感', formatTemp(cur.apparent)),
                Container(width: 1, height: 26, color: divider),
                pill(Icons.arrow_upward, '最高', formatTemp(day0?.tMax)),
                Container(width: 1, height: 26, color: divider),
                pill(Icons.arrow_downward, '最低', formatTemp(day0?.tMin)),
              ],
            ),
          ),
        ],
      ),
    );
  }
}
