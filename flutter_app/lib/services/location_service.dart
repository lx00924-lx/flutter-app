import 'dart:async';
import 'dart:io' show Platform;

import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/services.dart' show MethodChannel;
import 'package:geolocator/geolocator.dart';

/// 定位权限状态（把 geolocator 的一堆枚举收敛成界面关心的三档）。
enum LocationAccess { granted, denied, deniedForever }

class LocationUnavailableException implements Exception {
  /// `service_disabled` = 系统定位服务没开；`gps_only` = 定位模式是「仅设备」，
  /// 网络定位被系统屏蔽；`failed` = 超时 / 拿不到位置。
  final String reason;

  const LocationUnavailableException(this.reason);

  @override
  String toString() => 'LocationUnavailableException($reason)';
}

/// 前台单次定位封装（#78）。
///
/// 只在前台取一次位置，不做后台常驻定位；Windows 端不取位置（读手机上传的同一份快照）。
class LocationService {
  static const MethodChannel _androidChannel =
      MethodChannel('com.lx.app/app_launcher');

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

  /// 系统定位给回来的位置最多允许多旧。Fused 在没有新定位时会立刻回吐
  /// 几天前的缓存位置（getCurrentPosition 收到第一条就返回），不筛掉就会
  /// 把旧坐标当成刚定位到的地方上报。
  static const Duration _maxFixAge = Duration(minutes: 2);

  bool _isFresh(Position p) {
    final age = DateTime.now().difference(p.timestamp);
    // 时钟比服务器快时 age 为负，仍算新鲜。
    return age <= _maxFixAge;
  }

  /// Android 原生多 provider 取一次新鲜定位（2026-12-25 加）。
  ///
  /// geolocator 在 Android 11 没有 GMS 时走 LocationManagerClient，且只选
  /// GPS_PROVIDER（室内永远等不到）；V30 这类移植 ROM 上微信能定位靠的是网络定位。
  /// 原生侧同时向 gps / network / fused 要位置，谁先给新鲜的就用谁。
  Future<Position?> _tryAndroidFreshPosition() async {
    if (!Platform.isAndroid) return null;
    try {
      final map = await _androidChannel.invokeMethod<Map<Object?, Object?>>(
        'getFreshLocation',
        {'timeoutMs': 12000},
      );
      if (map == null) return null;
      final lat = (map['latitude'] as num?)?.toDouble();
      final lon = (map['longitude'] as num?)?.toDouble();
      final time = (map['time'] as num?)?.toInt();
      final acc = (map['accuracy'] as num?)?.toDouble() ?? 0;
      if (lat == null || lon == null || time == null) return null;
      final pos = Position(
        latitude: lat,
        longitude: lon,
        timestamp: DateTime.fromMillisecondsSinceEpoch(time, isUtc: true),
        accuracy: acc,
        altitude: 0,
        altitudeAccuracy: 0,
        heading: 0,
        headingAccuracy: 0,
        speed: 0,
        speedAccuracy: 0,
      );
      return _isFresh(pos) ? pos : null;
    } catch (_) {
      return null;
    }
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
  /// 最终失败时把原因细分出来（service_disabled / gps_only / failed），界面按原因出文案。
  Future<Position> getCurrentPosition() async {
    if (!await isServiceEnabled()) {
      throw const LocationUnavailableException('service_disabled');
    }
    // 先走 Android 原生多 provider（网络定位兜底）；拿不到再走原来的 geolocator 流程。
    final native = await _tryAndroidFreshPosition();
    if (native != null) return native;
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
    throw LocationUnavailableException(await _diagnoseFailure());
  }

  /// 定位确实失败后再取失败原因：Android 定位模式为「仅设备」（1）时，
  /// 系统会屏蔽 network / fused 定位，室内 GPS 等不到卫星——和普通超时分开，
  /// 界面才能提示用户去把定位模式改成「高精度」。
  Future<String> _diagnoseFailure() async {
    if (!Platform.isAndroid) return 'failed';
    try {
      final mode = await _androidChannel.invokeMethod<int>('getLocationMode');
      if (mode == 1) return 'gps_only';
    } catch (_) {
      // 读不到就按普通超时处理
    }
    return 'failed';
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
