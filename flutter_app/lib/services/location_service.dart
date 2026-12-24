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
      final started = DateTime.now();
      final access = _map(await Geolocator.requestPermission());
      final elapsed = DateTime.now().difference(started);
      // 部分 ROM（实测 V30 MIUI）在勾选「拒绝且不再询问」后，geolocator 仍报 denied；
      // 但系统已不再弹框，请求会立刻返回（正常弹框等用户点至少要几百毫秒）。
      // 这种情况按永久拒绝处理，否则点卡片只会无限空转、进不了应用设置。
      if (access == LocationAccess.denied &&
          elapsed < const Duration(milliseconds: 500)) {
        return LocationAccess.deniedForever;
      }
      return access;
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

  /// 系统定位给回来的位置最多允许多旧。Fused 在没有新定位时会立刻回吐
  /// 几天前的缓存位置（getCurrentPosition 收到第一条就返回），不筛掉就会
  /// 把旧坐标当成刚定位到的地方上报。
  static const Duration _maxFixAge = Duration(minutes: 2);

  bool _isFresh(Position p) {
    final age = DateTime.now().difference(p.timestamp);
    // 时钟比服务器快时 age 为负，仍算新鲜。
    return age <= _maxFixAge;
  }

  /// 等第一条**新鲜**的位置。只监听位置流、不直接拿缓存：
  /// 缓存位置会先被过滤掉，一直等到真正的新定位或超时。
  Future<Position> _waitFreshPosition(LocationAccuracy accuracy, Duration limit) async {
    final completer = Completer<Position>();
    StreamSubscription<Position>? sub;
    final timer = Timer(limit, () {
      if (!completer.isCompleted) {
        completer.completeError(const LocationUnavailableException('failed'));
      }
    });
    try {
      sub = Geolocator.getPositionStream(
        locationSettings: LocationSettings(accuracy: accuracy, timeLimit: limit),
      ).listen(
        (p) {
          if (_isFresh(p) && !completer.isCompleted) {
            completer.complete(p);
          }
        },
        onError: (Object e, StackTrace st) {
          if (!completer.isCompleted) completer.completeError(e, st);
        },
      );
      return await completer.future;
    } finally {
      timer.cancel();
      try {
        await sub?.cancel();
      } catch (_) {
        // ignore
      }
    }
  }

  /// 取一次当前位置：先高精度等 20 秒，再退到中等精度等 15 秒；
  /// 每次只接受 2 分钟内的新定位，系统缓存的旧位置不算数。
  /// 两者都失败且最近 2 分钟有系统缓存位置时，才用缓存位置兜底。
  Future<Position> getCurrentPosition() async {
    if (!await isServiceEnabled()) {
      throw const LocationUnavailableException('service_disabled');
    }
    try {
      return await _waitFreshPosition(
          LocationAccuracy.high, const Duration(seconds: 20));
    } catch (_) {
      // 继续试中等精度
    }
    try {
      return await _waitFreshPosition(
          LocationAccuracy.medium, const Duration(seconds: 15));
    } catch (_) {
      // 继续试最近缓存（只接受新鲜的）
    }
    try {
      final last = await Geolocator.getLastKnownPosition();
      if (last != null && _isFresh(last)) {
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
