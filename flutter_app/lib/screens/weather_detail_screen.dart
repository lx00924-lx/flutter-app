import 'dart:async';

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../models/weather_snapshot.dart';
import '../providers/weather_provider.dart';
import '../utils/weather_format.dart';
import '../widgets/weather_daily_card.dart';
import '../widgets/weather_detail_hero.dart';
import '../widgets/weather_hourly_card.dart';
import '../widgets/weather_metrics.dart';

/// 天气详情页（#78/#66，按 2026-12-24 预览定稿）。
///
/// 顶部返回 + 标题 → 左上随钟点文案 / 右上只显示最小一级地名的小胶囊 →
/// 动态天气主视觉 → 更新时间 + 空气质量 → 逐小时 / 7 天 / 指标。
/// 无刷新按钮：点右上角定位胶囊刷新（图标转圈表示正在更新）；未授权、定位失败、无位置、断网各有对应文案与点按动作。
class WeatherDetailScreen extends StatelessWidget {
  const WeatherDetailScreen({super.key});

  @override
  Widget build(BuildContext context) {
    final wp = context.watch<WeatherProvider>();
    final snap = wp.snapshot;

    return Scaffold(
      body: SafeArea(
        bottom: false,
        child: Column(
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 4),
              child: Row(
                children: [
                  _BackButton(),
                  const SizedBox(width: 10),
                  const Text(
                    '天气',
                    style: TextStyle(fontSize: 16, fontWeight: FontWeight.w700),
                  ),
                ],
              ),
            ),
            Expanded(
              child: (wp.status == WeatherUiStatus.ready &&
                      snap != null &&
                      snap.weather != null)
                  ? _ReadyBody(
                      snapshot: snap,
                      usingCache: wp.usingCache,
                      isRefreshing: wp.isRefreshing,
                    )
                  : _StateBody(
                      status: wp.status,
                      isMobile: wp.supportsForegroundLocation,
                      locateFailReason: wp.locateFailReason,
                    ),
            ),
          ],
        ),
      ),
    );
  }
}

class _BackButton extends StatelessWidget {
  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Material(
      color: scheme.surface,
      shape: const CircleBorder(),
      child: InkWell(
        customBorder: const CircleBorder(),
        onTap: () => Navigator.of(context).maybePop(),
        child: SizedBox(
          width: 38,
          height: 38,
          child: Icon(
            Icons.chevron_left_rounded,
            size: 28,
            color: scheme.onSurface,
          ),
        ),
      ),
    );
  }
}

class _ReadyBody extends StatelessWidget {
  const _ReadyBody({
    required this.snapshot,
    required this.usingCache,
    required this.isRefreshing,
  });

  final WeatherSnapshot snapshot;
  final bool usingCache;
  final bool isRefreshing;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final muted = scheme.onSurface.withValues(alpha: 0.56);
    final weather = snapshot.weather!;
    final aqi = snapshot.aqi?.usAqi;
    final updated = formatUpdatedTime(snapshot.updatedAt);
    return ListView(
      padding: const EdgeInsets.fromLTRB(16, 4, 16, 28),
      children: [
        if (usingCache) ...[
          Align(
            alignment: Alignment.centerLeft,
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
              decoration: BoxDecoration(
                color: scheme.surface,
                borderRadius: BorderRadius.circular(20),
                border: Border.all(
                  color: scheme.outlineVariant.withValues(alpha: 0.35),
                ),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(Icons.wifi_off_rounded, size: 14, color: muted),
                  const SizedBox(width: 6),
                  Text(
                    '断网 · 显示$updated的缓存',
                    style: TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w600,
                      color: muted,
                    ),
                  ),
                ],
              ),
            ),
          ),
          const SizedBox(height: 10),
        ],
        Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Expanded(child: _TimeCopyBlock()),
            const SizedBox(width: 10),
            _LocationPill(
              label: snapshot.smallestPlaceName,
              isRefreshing: isRefreshing,
              onTap: () => context.read<WeatherProvider>().refresh(),
            ),
          ],
        ),
        const SizedBox(height: 12),
        WeatherDetailHero(snapshot: snapshot),
        const SizedBox(height: 10),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 4),
          child: Row(
            children: [
              Text(updated, style: TextStyle(fontSize: 12.5, color: muted)),
              const Spacer(),
              Text('空气质量', style: TextStyle(fontSize: 12.5, color: muted)),
              const SizedBox(width: 6),
              Text(
                aqi == null ? 'AQI --' : 'AQI $aqi',
                style: TextStyle(
                  fontSize: 13,
                  fontWeight: FontWeight.w700,
                  color: scheme.onSurface,
                ),
              ),
            ],
          ),
        ),
        const SizedBox(height: 10),
        WeatherHourlyCard(weather: weather),
        const SizedBox(height: 12),
        WeatherDailyCard(weather: weather),
        const SizedBox(height: 12),
        WeatherMetrics(weather: weather),
      ],
    );
  }
}

/// 左上角随钟点变化的文案。独立计时器：即使天气没刷新，到点也会换问候语。
class _TimeCopyBlock extends StatefulWidget {
  const _TimeCopyBlock();

  @override
  State<_TimeCopyBlock> createState() => _TimeCopyBlockState();
}

class _TimeCopyBlockState extends State<_TimeCopyBlock> {
  Timer? _clock;
  int _hour = DateTime.now().hour;

  @override
  void initState() {
    super.initState();
    _clock = Timer.periodic(const Duration(seconds: 20), (_) {
      final h = DateTime.now().hour;
      if (h != _hour && mounted) setState(() => _hour = h);
    });
  }

  @override
  void dispose() {
    _clock?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final copy = timeCopyForHour(_hour);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          copy[0],
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(
            fontSize: 20,
            fontWeight: FontWeight.w700,
            letterSpacing: 0.2,
            color: scheme.onSurface,
          ),
        ),
        const SizedBox(height: 4),
        Text(
          copy[1],
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(
            fontSize: 12,
            color: scheme.onSurface.withValues(alpha: 0.56),
          ),
        ),
      ],
    );
  }
}

/// 右上角小胶囊：只显示最小一级地名（如「朝阳区」），不做手动选城市。
/// 点一下刷新天气/位置；刷新期间定位图标变成转圈，表示正在更新。
class _LocationPill extends StatelessWidget {
  const _LocationPill({
    required this.label,
    required this.isRefreshing,
    required this.onTap,
  });

  final String label;
  final bool isRefreshing;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final dark = Theme.of(context).brightness == Brightness.dark;
    final iconColor = scheme.onSurface.withValues(alpha: 0.56);
    return Semantics(
      button: true,
      label: isRefreshing ? '正在更新天气' : '刷新天气，当前位置 $label',
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: onTap,
        child: Container(
          height: 32,
          padding: const EdgeInsets.symmetric(horizontal: 11),
          decoration: BoxDecoration(
            color: scheme.surface,
            borderRadius: BorderRadius.circular(20),
            border: Border.all(
              color: scheme.outlineVariant.withValues(alpha: 0.35),
            ),
            boxShadow: [
              BoxShadow(
                color: (dark ? Colors.black : const Color(0xFF64748B))
                    .withValues(alpha: dark ? 0.22 : 0.08),
                blurRadius: 12,
                offset: const Offset(0, 3),
              ),
            ],
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              SizedBox(
                width: 12,
                height: 12,
                child: isRefreshing
                    ? CircularProgressIndicator(
                        strokeWidth: 1.6,
                        color: iconColor,
                      )
                    : Icon(
                        Icons.location_on_outlined,
                        size: 12,
                        color: iconColor,
                      ),
              ),
              const SizedBox(width: 4),
              ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 110),
                child: Text(
                  label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 12.5,
                    fontWeight: FontWeight.w600,
                    color: scheme.onSurface,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _StateBody extends StatelessWidget {
  const _StateBody({
    required this.status,
    required this.isMobile,
    this.locateFailReason,
  });

  final WeatherUiStatus status;
  final bool isMobile;
  final String? locateFailReason;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final muted = scheme.onSurface.withValues(alpha: 0.58);
    final dark = Theme.of(context).brightness == Brightness.dark;

    var icon = Icons.cloud_outlined;
    var title = '正在准备天气…';
    var subtitle = '拿到位置后会自动刷新天气。';
    String? action;
    String? note;
    var loading = false;

    switch (status) {
      case WeatherUiStatus.idle:
      case WeatherUiStatus.loading:
        loading = true;
        icon = Icons.my_location_outlined;
        title = '正在获取位置…';
        subtitle = '拿到位置后会自动刷新天气。';
        break;
      case WeatherUiStatus.denied:
        icon = Icons.location_off_outlined;
        title = '还没有开启定位权限';
        subtitle = '开启定位后，这里会显示你所在地的实时天气。';
        action = '点这里重新授权';
        break;
      case WeatherUiStatus.deniedForever:
        icon = Icons.location_off_outlined;
        title = '定位权限已被拒绝';
        subtitle = '系统不会再弹授权框，需要到应用设置里打开定位权限。\n授权后回到 App 会自动刷新。';
        action = '去系统设置开启';
        if (isMobile) note = '也可以到 系统设置 › 应用 › LxAI › 权限 里打开';
        break;
      case WeatherUiStatus.locateFailed:
        icon = Icons.location_off_outlined;
        if (locateFailReason == 'service_disabled') {
          title = '系统定位服务已关闭';
          subtitle = '请到系统设置打开「位置信息」，回来后会自动刷新。';
          action = '去系统设置开启';
        } else if (locateFailReason == 'gps_only') {
          title = '定位模式是「仅设备」';
          subtitle = '系统目前只允许 GPS 定位，室内可能收不到卫星。\n把定位模式改成「高精度」后回来会自动刷新。';
          action = '去系统设置修改';
        } else {
          title = '暂时定不到你的位置';
          subtitle = '已尝试几秒仍未拿到位置。\n请确认系统定位服务（GPS）已开启，或到开阔一点的地方再试。';
          action = '点这里重试';
        }
        break;
      case WeatherUiStatus.networkFailed:
        icon = Icons.cloud_off_outlined;
        title = '暂时取不到天气';
        subtitle = '网络不佳或服务暂不可用，稍后会自动重试。';
        action = '点这里重试';
        break;
      case WeatherUiStatus.noLocation:
        icon = Icons.location_on_outlined;
        title = '还没有位置';
        subtitle = '在手机 App 打开一次天气后，这里会自动同步显示。';
        break;
      case WeatherUiStatus.ready:
        break;
    }

    final circleBg = dark ? const Color(0xFF1E293B) : const Color(0xFFEDF3FF);
    final iconColor = dark ? const Color(0xFF93C5FD) : const Color(0xFF3B82F6);

    return LayoutBuilder(
      builder: (context, constraints) {
        return SingleChildScrollView(
          child: ConstrainedBox(
            constraints: BoxConstraints(minHeight: constraints.maxHeight),
            child: Center(
              child: Padding(
                padding: const EdgeInsets.fromLTRB(32, 12, 32, 48),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Container(
                      width: 108,
                      height: 108,
                      decoration: BoxDecoration(
                        shape: BoxShape.circle,
                        color: circleBg,
                      ),
                      alignment: Alignment.center,
                      child: loading
                          ? SizedBox(
                              width: 34,
                              height: 34,
                              child: CircularProgressIndicator(
                                strokeWidth: 3,
                                color: scheme.primary,
                              ),
                            )
                          : Icon(icon, size: 46, color: iconColor),
                    ),
                    const SizedBox(height: 24),
                    Text(
                      title,
                      textAlign: TextAlign.center,
                      style: const TextStyle(
                        fontSize: 21,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                    const SizedBox(height: 10),
                    Text(
                      subtitle,
                      textAlign: TextAlign.center,
                      style: TextStyle(
                        fontSize: 13.5,
                        height: 1.7,
                        color: muted,
                      ),
                    ),
                    if (action != null) ...[
                      const SizedBox(height: 18),
                      Material(
                        color: Colors.transparent,
                        child: InkWell(
                          borderRadius: BorderRadius.circular(18),
                          onTap: () =>
                              context.read<WeatherProvider>().onDetailAction(),
                          child: Padding(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 12,
                              vertical: 9,
                            ),
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Text(
                                  action,
                                  style: TextStyle(
                                    fontSize: 14,
                                    fontWeight: FontWeight.w600,
                                    color: scheme.primary,
                                  ),
                                ),
                                const SizedBox(width: 2),
                                Icon(
                                  Icons.chevron_right,
                                  size: 16,
                                  color: scheme.primary,
                                ),
                              ],
                            ),
                          ),
                        ),
                      ),
                    ],
                    if (note != null) ...[
                      const SizedBox(height: 12),
                      Text(
                        note,
                        textAlign: TextAlign.center,
                        style: TextStyle(
                          fontSize: 11.5,
                          height: 1.6,
                          color: muted.withValues(alpha: 0.85),
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            ),
          ),
        );
      },
    );
  }
}
