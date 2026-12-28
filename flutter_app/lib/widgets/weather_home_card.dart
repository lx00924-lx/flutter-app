import 'dart:async';

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../models/weather_snapshot.dart';
import '../modules/module_registry.dart';
import '../providers/weather_provider.dart';
import '../utils/weather_format.dart';

/// 主界面顶部的天气 / 时间卡片（#78/#66）。
///
/// 外观按定稿预览：原来的蓝色渐变卡保留。卡片本身就是入口——
/// ready 时点进详情；未授权 / 失败时点它执行授权或重试（不另加刷新按钮）。
class WeatherHomeCard extends StatefulWidget {
  const WeatherHomeCard({super.key});

  @override
  State<WeatherHomeCard> createState() => _WeatherHomeCardState();
}

class _WeatherHomeCardState extends State<WeatherHomeCard> {
  Timer? _clock;
  DateTime _now = DateTime.now();

  @override
  void initState() {
    super.initState();
    // 只让时钟 / 日期保持在当前分钟；天气状态变化由 WeatherProvider 通知重建。
    _clock = Timer.periodic(const Duration(seconds: 20), (_) {
      if (!mounted) return;
      final cur = DateTime.now();
      if (cur.minute != _now.minute || cur.hour != _now.hour) {
        setState(() => _now = cur);
      }
    });
  }

  @override
  void dispose() {
    _clock?.cancel();
    super.dispose();
  }

  static const _gradient = LinearGradient(
    begin: Alignment.topLeft,
    end: Alignment.bottomRight,
    stops: [0.0, 0.48, 1.0],
    colors: [Color(0xFF4EA8F7), Color(0xFF2E6FE0), Color(0xFF2447C0)],
  );

  Future<void> _onTap() async {
    final wp = context.read<WeatherProvider>();
    final openDetail = await wp.handleCardTap();
    if (!mounted || !openDetail) return;
    await openModule(context, 'weather');
  }

  String get _clockText {
    final hh = _now.hour.toString().padLeft(2, '0');
    final mm = _now.minute.toString().padLeft(2, '0');
    return '$hh:$mm';
  }

  String get _dateText =>
      '${_now.month}月${_now.day}日 ${weekdayName(_now.weekday)}';

  @override
  Widget build(BuildContext context) {
    final wp = context.watch<WeatherProvider>();
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 0, 16, 10),
      child: Material(
        color: Colors.transparent,
        child: Ink(
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(30),
            gradient: _gradient,
            boxShadow: [
              BoxShadow(
                color: const Color(0xFF2563EB).withValues(alpha: 0.32),
                blurRadius: 34,
                offset: const Offset(0, 16),
              ),
            ],
          ),
          child: InkWell(
            borderRadius: BorderRadius.circular(30),
            onTap: _onTap,
            child: ClipRRect(
              borderRadius: BorderRadius.circular(30),
              child: Stack(
                children: [
                  Positioned(
                    right: -46,
                    top: -60,
                    child: Container(
                      width: 200,
                      height: 200,
                      decoration: BoxDecoration(
                        shape: BoxShape.circle,
                        color: Colors.white.withValues(alpha: 0.10),
                      ),
                    ),
                  ),
                  Positioned(
                    right: 64,
                    bottom: -70,
                    child: Container(
                      width: 130,
                      height: 130,
                      decoration: BoxDecoration(
                        shape: BoxShape.circle,
                        color: Colors.white.withValues(alpha: 0.06),
                      ),
                    ),
                  ),
                  Padding(
                    padding: const EdgeInsets.fromLTRB(22, 20, 22, 16),
                    child: _buildContent(wp),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildContent(WeatherProvider wp) {
    final status = wp.status;
    final snap = wp.snapshot;
    if (status == WeatherUiStatus.ready &&
        snap != null &&
        snap.weather != null) {
      return _buildWeatherContent(snap, wp.usingCache);
    }
    if (status == WeatherUiStatus.loading || status == WeatherUiStatus.idle) {
      return _buildState(
        icon: Icons.my_location_outlined,
        title: '正在获取位置…',
        subtitle: '首次定位可能要几秒\n拿到位置后自动刷新天气',
        loading: true,
      );
    }
    if (status == WeatherUiStatus.deniedForever) {
      return _buildState(
        icon: Icons.location_off_outlined,
        title: '定位权限已被拒绝',
        subtitle: '请到系统设置里开启定位权限',
        hint: '点这里去系统设置',
      );
    }
    if (status == WeatherUiStatus.denied) {
      return _buildState(
        icon: Icons.location_off_outlined,
        title: '还没开启定位权限',
        subtitle: '授权后自动显示你这里的实时天气',
        hint: '点这里授权',
      );
    }
    if (status == WeatherUiStatus.locateFailed) {
      if (wp.locateFailReason == 'service_disabled') {
        return _buildState(
          icon: Icons.location_off_outlined,
          title: '系统定位服务已关闭',
          subtitle: '点这里去系统设置打开「位置信息」',
          hint: '点这里去开启',
        );
      }
      if (wp.locateFailReason == 'gps_only') {
        return _buildState(
          icon: Icons.location_off_outlined,
          title: '定位模式是「仅设备」',
          subtitle: '改成「高精度」后回来会自动刷新',
          hint: '点这里去系统设置',
        );
      }
      return _buildState(
        icon: Icons.location_off_outlined,
        title: '暂时定不到你的位置',
        subtitle: '请确认手机的定位服务（GPS）已打开',
        hint: '点这里自动重试',
      );
    }
    if (status == WeatherUiStatus.networkFailed) {
      return _buildState(
        icon: Icons.cloud_off_outlined,
        title: '暂时取不到天气',
        subtitle: '网络不佳或服务暂不可用，稍后会自动重试',
        hint: '点这里重试',
      );
    }
    if (status == WeatherUiStatus.noLocation) {
      return _buildState(
        icon: Icons.location_on_outlined,
        title: '还没有位置',
        subtitle: '在手机 App 打开一次天气后\n这里会自动同步显示',
      );
    }
    return _buildState(
      icon: Icons.cloud_outlined,
      title: '正在准备天气…',
      subtitle: '稍后会自动刷新',
    );
  }

  Widget _buildState({
    required IconData icon,
    required String title,
    required String subtitle,
    String? hint,
    bool loading = false,
  }) {
    final subtle = Colors.white.withValues(alpha: 0.82);
    return Row(
      children: [
        Container(
          width: 62,
          height: 62,
          decoration: BoxDecoration(
            color: Colors.white.withValues(alpha: 0.14),
            borderRadius: BorderRadius.circular(20),
          ),
          alignment: Alignment.center,
          child: loading
              ? const SizedBox(
                  width: 26,
                  height: 26,
                  child: CircularProgressIndicator(
                    strokeWidth: 3,
                    color: Colors.white,
                    backgroundColor: Colors.white24,
                  ),
                )
              : Icon(icon, size: 30, color: Colors.white),
        ),
        const SizedBox(width: 14),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                title,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(
                  color: Colors.white,
                  fontSize: 18,
                  fontWeight: FontWeight.w700,
                ),
              ),
              const SizedBox(height: 6),
              Text(
                subtitle,
                style: TextStyle(color: subtle, fontSize: 12.5, height: 1.55),
              ),
              if (hint != null) ...[
                const SizedBox(height: 8),
                Row(
                  children: [
                    Text(
                      hint,
                      style: TextStyle(
                        color: Colors.white.withValues(alpha: 0.94),
                        fontSize: 12,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    const SizedBox(width: 2),
                    Icon(
                      Icons.chevron_right,
                      size: 14,
                      color: Colors.white.withValues(alpha: 0.94),
                    ),
                  ],
                ),
              ],
            ],
          ),
        ),
      ],
    );
  }

  Widget _buildWeatherContent(WeatherSnapshot snap, bool usingCache) {
    final w = snap.weather!;
    final cur = w.current;
    final day0 = w.daily.isNotEmpty ? w.daily.first : null;
    final iconData = weatherIcon(cur.weatherCode, isDay: cur.isDay);
    final hiLo = day0 == null
        ? ''
        : ' · ${formatTemp(day0.tMin)}~${formatTemp(day0.tMax)}';
    final meta =
        '${weatherText(cur.weatherCode)} · 体感 ${formatTemp(cur.apparent)}$hiLo';
    final footStyle = TextStyle(
      color: Colors.white.withValues(alpha: 0.78),
      fontSize: 11,
    );
    final footer = Row(
      children: [
        if (usingCache) ...[
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 3),
            decoration: BoxDecoration(
              color: Colors.black.withValues(alpha: 0.26),
              borderRadius: BorderRadius.circular(20),
            ),
            child: const Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(Icons.wifi_off_rounded, size: 12, color: Colors.white),
                SizedBox(width: 4),
                Text(
                  '网络不佳 · 显示缓存',
                  style: TextStyle(
                    color: Colors.white,
                    fontSize: 11,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ],
            ),
          ),
          const Spacer(),
          Text('点按重试', style: footStyle),
        ] else ...[
          Text(formatUpdatedTime(w.fetchedAt), style: footStyle),
          const Spacer(),
          Text('查看详情', style: footStyle),
        ],
        const SizedBox(width: 2),
        Icon(
          Icons.chevron_right,
          size: 12,
          color: Colors.white.withValues(alpha: 0.78),
        ),
      ],
    );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  FittedBox(
                    fit: BoxFit.scaleDown,
                    alignment: Alignment.centerLeft,
                    child: Text(
                      _clockText,
                      maxLines: 1,
                      softWrap: false,
                      style: const TextStyle(
                        color: Colors.white,
                        fontSize: 58,
                        height: 1.0,
                        fontWeight: FontWeight.w700,
                        letterSpacing: -1,
                      ),
                    ),
                  ),
                  const SizedBox(height: 8),
                  Text(
                    _dateText,
                    style: TextStyle(
                      color: Colors.white.withValues(alpha: 0.82),
                      fontSize: 13,
                      letterSpacing: 0.3,
                    ),
                  ),
                ],
              ),
            ),
            Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(
                  iconData,
                  size: 56,
                  color: Colors.white.withValues(alpha: 0.95),
                ),
                const SizedBox(width: 4),
                Text(
                  formatTemp(cur.temperature),
                  style: const TextStyle(
                    color: Colors.white,
                    fontSize: 46,
                    fontWeight: FontWeight.w600,
                    letterSpacing: -1,
                  ),
                ),
              ],
            ),
          ],
        ),
        const SizedBox(height: 16),
        Row(
          children: [
            const Icon(
              Icons.location_on_outlined,
              size: 14,
              color: Colors.white,
            ),
            const SizedBox(width: 4),
            Flexible(
              child: Text(
                snap.placeLabel,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(
                  color: Colors.white,
                  fontSize: 13,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                meta,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                textAlign: TextAlign.right,
                style: TextStyle(
                  color: Colors.white.withValues(alpha: 0.9),
                  fontSize: 12.5,
                ),
              ),
            ),
          ],
        ),
        const SizedBox(height: 12),
        Container(height: 1, color: Colors.white.withValues(alpha: 0.18)),
        const SizedBox(height: 10),
        footer,
      ],
    );
  }
}
