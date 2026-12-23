import 'package:dio/dio.dart';

import '../config/app_config.dart';
import '../models/app_settings.dart';
import '../models/weather_snapshot.dart';

/// 天气接口调用失败时抛出。`statusCode` 为空 = 网络层错误（超时 / 断网）。
class WeatherApiException implements Exception {
  final int? statusCode;
  final String message;

  const WeatherApiException(this.message, {this.statusCode});

  @override
  String toString() => 'WeatherApiException($statusCode): $message';
}

/// 中继的天气接口（#78/#66）。
///
/// 身份头与 SyncService 相同：`x-user-id` + `x-client-session-id` + `x-device-type`。
/// 手机只负责“上报位置”，天气由中继刷新；Windows 端只读同一份快照。
class WeatherApiService {
  WeatherApiService({Dio? dio})
      : _dio = dio ??
            Dio(BaseOptions(
              baseUrl: AppConfig.normalizedServerBaseUrl,
              connectTimeout: const Duration(seconds: 20),
              // 首次上报时中继可能要等 Open-Meteo（天气 + AQI + 逆地理）几秒
              receiveTimeout: const Duration(seconds: 40),
              sendTimeout: const Duration(seconds: 15),
            ));

  final Dio _dio;

  Options _options({required String userId, required String clientSessionId}) {
    return Options(headers: {
      'x-user-id': userId,
      'x-client-session-id': clientSessionId,
      'x-device-type': AppSettings.currentDeviceType,
    });
  }

  WeatherSnapshot? _parseSnapshot(dynamic body) {
    if (body is! Map) return null;
    final raw = body['snapshot'];
    if (raw is! Map) return null;
    return WeatherSnapshot.fromJson(Map<String, dynamic>.from(raw));
  }

  /// 读取该账号最新位置 + 天气快照；从没上报过位置时返回 null（「还没有位置」）。
  Future<WeatherSnapshot?> fetchLatest({
    required String userId,
    required String clientSessionId,
  }) async {
    try {
      final resp = await _dio.get(
        '/api/weather/${Uri.encodeComponent(userId)}',
        options: _options(userId: userId, clientSessionId: clientSessionId),
      );
      return _parseSnapshot(resp.data);
    } on DioException catch (e) {
      throw WeatherApiException(e.message ?? '网络错误',
          statusCode: e.response?.statusCode);
    }
  }

  /// 手机前台定位成功后上报最新位置；中继保存并刷新天气后返回新快照。
  Future<WeatherSnapshot?> reportLocation({
    required String userId,
    required String clientSessionId,
    required double lat,
    required double lon,
    double? accuracy,
  }) async {
    try {
      final resp = await _dio.post(
        '/api/weather/location',
        data: {
          'userId': userId,
          'lat': lat,
          'lon': lon,
          'accuracy': accuracy,
        },
        options: _options(userId: userId, clientSessionId: clientSessionId),
      );
      return _parseSnapshot(resp.data);
    } on DioException catch (e) {
      throw WeatherApiException(e.message ?? '网络错误',
          statusCode: e.response?.statusCode);
    }
  }
}
