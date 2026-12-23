import 'dart:async';
import 'dart:io' show Platform;

import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:geolocator/geolocator.dart';

/// 定位权限状态（把 geolocator 的一堆枚举收敛成界面关心的三档）。
enum LocationAccess { granted, denied, deniedForever }

class LocationUnavailableException implements Exception {
  /// `service_disabled` = 系统定位服务没开；`failed` = 超时 / 拿不到位置。
  final String reason;

  const LocationUnavailableException(this.reason);

  @override
  String toString() => 'LocationUnavailableException($reason)';
}

/// 前台单次定位封装（#78）。
///
/// 只在前台取一次位置，不做后台常驻定位；Windows 端不取位置（读手机上传的同一份快照）。
class LocationService {
  bool get platformSupportsForegroundLocation {
    if (kIsWeb) return false;
    return Platform.isAndroid || Platform.isIOS;
  }

  LocationAccess _map(LocationPermission p) {
    if (p == LocationPermission.always || p == LocationPermission.whileInUse) {
      return LocationAccess.granted;
    }
    if (p == LocationPermission.deniedForever) {
      return LocationAccess.deniedForever;
    }
    return LocationAccess.denied;
  }

  Future<LocationAccess> checkPermission() async {
    try {
      return _map(await Geolocator.checkPermission());
    } catch (_) {
      return LocationAccess.denied;
    }
  }

  /// 弹系统权限框。Android 上拒绝两次 / 选「不再询问」后系统自己不再弹，返回 deniedForever。
  Future<LocationAccess> requestPermission() async {
    try {
      return _map(await Geolocator.requestPermission());
    } catch (_) {
      return LocationAccess.denied;
    }
  }

  Future<bool> isServiceEnabled() async {
    try {
      return await Geolocator.isLocationServiceEnabled();
    } catch (_) {
      return true; // 查不了服务状态时不要把它当关闭，让后面的定位尝试自己报错
    }
  }

  /// 取一次当前位置：先高精度（10s），超时/失败再退到中等精度（8s）。
  /// 两者都失败且最近 5 分钟有系统缓存位置时，才用缓存位置兜底。
  Future<Position> getCurrentPosition() async {
    if (!await isServiceEnabled()) {
      throw const LocationUnavailableException('service_disabled');
    }
    Future<Position> attempt(LocationAccuracy acc, Duration limit) {
      return Geolocator.getCurrentPosition(
        locationSettings: LocationSettings(accuracy: acc, timeLimit: limit),
      );
    }

    try {
      return await attempt(LocationAccuracy.high, const Duration(seconds: 10));
    } catch (_) {
      // 继续试中等精度
    }
    try {
      return await attempt(LocationAccuracy.medium, const Duration(seconds: 8));
    } catch (_) {
      // 继续试缓存
    }
    try {
      final last = await Geolocator.getLastKnownPosition();
      if (last != null &&
          DateTime.now().difference(last.timestamp) <= const Duration(minutes: 5)) {
        return last;
      }
    } catch (_) {
      // ignore
    }
    throw const LocationUnavailableException('failed');
  }

  Future<bool> openAppSettings() async {
    try {
      return await Geolocator.openAppSettings();
    } catch (_) {
      return false;
    }
  }

  Future<bool> openLocationSettings() async {
    try {
      return await Geolocator.openLocationSettings();
    } catch (_) {
      return false;
    }
  }
}
