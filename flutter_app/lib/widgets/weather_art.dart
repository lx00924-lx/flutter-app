import 'package:flutter/material.dart';

import '../utils/weather_format.dart';

/// 详情页主视觉左侧的天气插画（纯 Flutter 组件，无图片资产）。
///
/// 定稿预览只画了「晴夜」月亮；正式版按 WMO 天气大类与白天/夜晚动态切换：
/// 晴（日/月）、多云、阴、雾、毛毛雨/雨、雪、雷阵雨。光晕颜色跟明暗主题走。
class WeatherHeroArt extends StatelessWidget {
  const WeatherHeroArt({
    super.key,
    required this.weatherCode,
    required this.isDay,
    this.size = 168,
  });

  final int? weatherCode;
  final bool isDay;
  final double size;

  @override
  Widget build(BuildContext context) {
    final dark = Theme.of(context).brightness == Brightness.dark;
    final kind = weatherKindOf(weatherCode);
    final halo = dark ? const Color(0xFF5D7FC4) : const Color(0xFFB7D0F4);
    final cloudColor = dark ? const Color(0xFFC7D8FF) : const Color(0xFFF4F8FF);
    final sunColor = const Color(0xFFFFD166);
    final moonColor = const Color(0xFFFFF0B8);

    Widget glow() => Container(
          width: size * 0.92,
          height: size * 0.92,
          decoration: BoxDecoration(
            shape: BoxShape.circle,
            gradient: RadialGradient(
              colors: [
                halo.withValues(alpha: 0.72),
                halo.withValues(alpha: 0.26),
                halo.withValues(alpha: 0.0),
              ],
              stops: const [0.0, 0.56, 1.0],
            ),
          ),
        );

    Widget stars() => Stack(
          children: const [
            Positioned(left: 52, top: 56, child: _Dot(3.2)),
            Positioned(left: 116, top: 42, child: _Dot(2.6)),
            Positioned(left: 136, top: 98, child: _Dot(3.0)),
            Positioned(left: 44, top: 108, child: _Dot(2.4)),
            Positioned(left: 96, top: 32, child: _Dot(2.0)),
          ],
        );

    Widget cloudStrip() => Positioned(
          left: size * 0.14,
          right: size * 0.14,
          bottom: size * 0.06,
          child: Container(
            height: size * 0.13,
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(size),
              color: cloudColor.withValues(alpha: 0.42),
              boxShadow: [
                BoxShadow(
                  color: cloudColor.withValues(alpha: 0.35),
                  blurRadius: 14,
                ),
              ],
            ),
          ),
        );

    Widget cloud(double factor, {Color? color}) => Icon(
          Icons.cloud_rounded,
          size: size * factor,
          color: color ?? cloudColor,
        );

    Widget sun(double factor) => Icon(
          Icons.wb_sunny_rounded,
          size: size * factor,
          color: sunColor,
        );

    Widget moon(double factor) => Stack(
          alignment: Alignment.center,
          children: [
            Container(
              width: size * factor * 1.15,
              height: size * factor * 1.15,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                color: moonColor.withValues(alpha: 0.35),
                boxShadow: [
                  BoxShadow(
                    color: moonColor.withValues(alpha: 0.55),
                    blurRadius: 26,
                    spreadRadius: 4,
                  ),
                ],
              ),
            ),
            Icon(Icons.nightlight_round, size: size * factor, color: moonColor),
          ],
        );

    final children = <Widget>[glow()];
    switch (kind) {
      case WeatherKind.clear:
        if (!isDay) {
          children.add(stars());
          children.add(Center(child: moon(0.58)));
          children.add(cloudStrip());
        } else {
          children.add(Center(child: sun(0.5)));
        }
        break;
      case WeatherKind.partly:
        children.add(Positioned(
          left: size * 0.2,
          top: size * 0.16,
          child: isDay ? sun(0.32) : moon(0.34),
        ));
        children.add(Positioned(
          right: size * 0.08,
          bottom: size * 0.24,
          child: cloud(0.56),
        ));
        children.add(cloudStrip());
        break;
      case WeatherKind.cloudy:
        children.add(Positioned(
          left: size * 0.16,
          top: size * 0.22,
          child: cloud(0.44, color: cloudColor.withValues(alpha: 0.55)),
        ));
        children.add(Positioned(
          right: size * 0.12,
          bottom: size * 0.24,
          child: cloud(0.52),
        ));
        children.add(cloudStrip());
        break;
      case WeatherKind.fog:
        children.add(Center(child: cloud(0.5)));
        for (var i = 0; i < 3; i++) {
          children.add(Positioned(
            left: size * (0.22 + i * 0.02),
            right: size * (0.22 + i * 0.02),
            bottom: size * (0.28 - i * 0.07),
            child: Container(
              height: 3,
              decoration: BoxDecoration(
                color: cloudColor.withValues(alpha: 0.55),
                borderRadius: BorderRadius.circular(3),
              ),
            ),
          ));
        }
        break;
      case WeatherKind.drizzle:
      case WeatherKind.rain:
        children.add(Positioned(
          top: size * 0.2,
          child: cloud(0.5),
        ));
        final drops = kind == WeatherKind.rain ? 3 : 2;
        children.add(Positioned(
          bottom: size * 0.18,
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: List.generate(
              drops,
              (i) => Padding(
                padding: EdgeInsets.symmetric(horizontal: size * 0.035),
                child: Icon(
                  Icons.water_drop_rounded,
                  size: size * (0.13 + (i == 1 ? 0.03 : 0)),
                  color: const Color(0xFF60A5FA),
                ),
              ),
            ),
          ),
        ));
        break;
      case WeatherKind.snow:
        children.add(Positioned(top: size * 0.2, child: cloud(0.5)));
        children.add(Positioned(
          bottom: size * 0.18,
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              for (var i = 0; i < 3; i++)
                Padding(
                  padding: EdgeInsets.symmetric(horizontal: size * 0.03),
                  child: Icon(
                    Icons.ac_unit_rounded,
                    size: size * 0.15,
                    color: const Color(0xFFBFDBFE),
                  ),
                ),
            ],
          ),
        ));
        break;
      case WeatherKind.thunder:
        children.add(Positioned(top: size * 0.18, child: cloud(0.5)));
        children.add(Positioned(
          bottom: size * 0.17,
          child: Icon(
            Icons.bolt_rounded,
            size: size * 0.3,
            color: const Color(0xFFFBBF24),
          ),
        ));
        break;
    }

    return SizedBox(
      width: size,
      height: size,
      child: ClipRect(child: Stack(alignment: Alignment.center, children: children)),
    );
  }
}

class _Dot extends StatelessWidget {
  const _Dot(this.size);

  final double size;

  @override
  Widget build(BuildContext context) {
    return Container(
      width: size,
      height: size,
      decoration: const BoxDecoration(
        shape: BoxShape.circle,
        color: Colors.white,
      ),
    );
  }
}
