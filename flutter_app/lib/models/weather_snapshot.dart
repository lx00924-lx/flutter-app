/// 天气 / 定位的数据模型（#78/#66）。
///
/// 与中继 `publicWeatherSnapshot()` 返回的 JSON 对应：
/// `{ location, place, weather, aqi, serverTime }`。数值全部可空 + 容错解析，
/// 缺字段时界面显示 `--`，不让整页崩。
class WeatherSnapshot {
  final WeatherLocation location;
  final WeatherPlace? place;
  final WeatherNow? weather;
  final WeatherAqi? aqi;
  final DateTime? serverTime;

  const WeatherSnapshot({
    required this.location,
    required this.place,
    required this.weather,
    required this.aqi,
    required this.serverTime,
  });

  factory WeatherSnapshot.fromJson(Map<String, dynamic> json) {
    final loc = json['location'];
    return WeatherSnapshot(
      location: WeatherLocation.fromJson(
          loc is Map ? Map<String, dynamic>.from(loc) : const {}),
      place: json['place'] is Map
          ? WeatherPlace.fromJson(Map<String, dynamic>.from(json['place'] as Map))
          : null,
      weather: json['weather'] is Map
          ? WeatherNow.fromJson(Map<String, dynamic>.from(json['weather'] as Map))
          : null,
      aqi: json['aqi'] is Map
          ? WeatherAqi.fromJson(Map<String, dynamic>.from(json['aqi'] as Map))
          : null,
      serverTime: asDate(json['serverTime']),
    );
  }

  Map<String, dynamic> toJson() => {
        'location': location.toJson(),
        'place': place?.toJson(),
        'weather': weather?.toJson(),
        'aqi': aqi?.toJson(),
        'serverTime': serverTime?.millisecondsSinceEpoch,
      };

  /// 天气数据最后成功拉取的时间；用于「N 分钟前更新」与 15 分钟过期判断。
  DateTime? get weatherFetchedAt => weather?.fetchedAt;

  /// 对外展示的更新时间：优先天气拉取时间，没有天气时退回位置上报时间。
  DateTime get updatedAt => weather?.fetchedAt ?? location.updatedAt;

  /// 最小一级地名（详情页右上角胶囊只用它）：区 / 县；没有就退到城市。
  String get smallestPlaceName {
    final d = place?.district.trim() ?? '';
    if (d.isNotEmpty) return d;
    final c = place?.city.trim() ?? '';
    if (c.isNotEmpty) return c;
    final r = place?.region.trim() ?? '';
    if (r.isNotEmpty) return r;
    return '已定位';
  }

  /// 主界面卡片里的地点行：`北京市 · 朝阳区`。城市与区同名时只显示一次。
  String get placeLabel {
    final c = place?.city.trim() ?? '';
    final d = place?.district.trim() ?? '';
    if (c.isNotEmpty && d.isNotEmpty && c != d) return '$c · $d';
    if (d.isNotEmpty) return d;
    if (c.isNotEmpty) return c;
    final r = place?.region.trim() ?? '';
    return r.isNotEmpty ? r : '已定位';
  }
}

class WeatherLocation {
  final double lat;
  final double lon;
  final double? accuracy;
  final DateTime updatedAt;

  const WeatherLocation({
    required this.lat,
    required this.lon,
    required this.accuracy,
    required this.updatedAt,
  });

  factory WeatherLocation.fromJson(Map<String, dynamic> json) => WeatherLocation(
        lat: asDouble(json['lat']) ?? 0,
        lon: asDouble(json['lon']) ?? 0,
        accuracy: asDouble(json['accuracy']),
        updatedAt: asDate(json['updatedAt']) ??
            DateTime.fromMillisecondsSinceEpoch(0),
      );

  Map<String, dynamic> toJson() => {
        'lat': lat,
        'lon': lon,
        'accuracy': accuracy,
        'updatedAt': updatedAt.millisecondsSinceEpoch,
      };
}

class WeatherPlace {
  final String district;
  final String city;
  final String region;
  final String country;

  const WeatherPlace({
    required this.district,
    required this.city,
    required this.region,
    required this.country,
  });

  factory WeatherPlace.fromJson(Map<String, dynamic> json) => WeatherPlace(
        district: (json['district'] ?? '').toString(),
        city: (json['city'] ?? '').toString(),
        region: (json['region'] ?? '').toString(),
        country: (json['country'] ?? '').toString(),
      );

  Map<String, dynamic> toJson() => {
        'district': district,
        'city': city,
        'region': region,
        'country': country,
      };
}

class WeatherNow {
  final DateTime fetchedAt;
  final String timezone;
  final WeatherCurrent current;
  final List<WeatherHourly> hourly;
  final List<WeatherDaily> daily;

  const WeatherNow({
    required this.fetchedAt,
    required this.timezone,
    required this.current,
    required this.hourly,
    required this.daily,
  });

  factory WeatherNow.fromJson(Map<String, dynamic> json) {
    return WeatherNow(
      fetchedAt: asDate(json['fetchedAt']) ?? DateTime.fromMillisecondsSinceEpoch(0),
      timezone: (json['timezone'] ?? '').toString(),
      current: json['current'] is Map
          ? WeatherCurrent.fromJson(Map<String, dynamic>.from(json['current'] as Map))
          : const WeatherCurrent(),
      hourly: asList(json['hourly'])
          .map((e) => WeatherHourly.fromJson(Map<String, dynamic>.from(e as Map)))
          .toList(growable: false),
      daily: asList(json['daily'])
          .map((e) => WeatherDaily.fromJson(Map<String, dynamic>.from(e as Map)))
          .toList(growable: false),
    );
  }

  Map<String, dynamic> toJson() => {
        'fetchedAt': fetchedAt.millisecondsSinceEpoch,
        'timezone': timezone,
        'current': current.toJson(),
        'hourly': hourly.map((e) => e.toJson()).toList(),
        'daily': daily.map((e) => e.toJson()).toList(),
      };
}

class WeatherCurrent {
  final DateTime? time;
  final double? temperature;
  final double? apparent;
  final double? humidity;
  final int? weatherCode;
  final bool isDay;
  final double? precipitation;
  final double? pressure;
  final double? windSpeed;
  final double? windDirection;
  final double? visibility;

  const WeatherCurrent({
    this.time,
    this.temperature,
    this.apparent,
    this.humidity,
    this.weatherCode,
    this.isDay = true,
    this.precipitation,
    this.pressure,
    this.windSpeed,
    this.windDirection,
    this.visibility,
  });

  factory WeatherCurrent.fromJson(Map<String, dynamic> json) => WeatherCurrent(
        time: asDate(json['time']),
        temperature: asDouble(json['temperature']),
        apparent: asDouble(json['apparent']),
        humidity: asDouble(json['humidity']),
        weatherCode: asInt(json['weatherCode']),
        isDay: json['isDay'] != false,
        precipitation: asDouble(json['precipitation']),
        pressure: asDouble(json['pressure']),
        windSpeed: asDouble(json['windSpeed']),
        windDirection: asDouble(json['windDirection']),
        visibility: asDouble(json['visibility']),
      );

  Map<String, dynamic> toJson() => {
        'time': time?.toIso8601String(),
        'temperature': temperature,
        'apparent': apparent,
        'humidity': humidity,
        'weatherCode': weatherCode,
        'isDay': isDay,
        'precipitation': precipitation,
        'pressure': pressure,
        'windSpeed': windSpeed,
        'windDirection': windDirection,
        'visibility': visibility,
      };
}

class WeatherHourly {
  final DateTime? time;
  final double? temperature;
  final int? weatherCode;
  final double? precipProb;
  final bool isDay;
  final double? visibility;

  const WeatherHourly({
    this.time,
    this.temperature,
    this.weatherCode,
    this.precipProb,
    this.isDay = true,
    this.visibility,
  });

  factory WeatherHourly.fromJson(Map<String, dynamic> json) => WeatherHourly(
        time: asDate(json['time']),
        temperature: asDouble(json['temperature']),
        weatherCode: asInt(json['weatherCode']),
        precipProb: asDouble(json['precipProb']),
        isDay: json['isDay'] != false,
        visibility: asDouble(json['visibility']),
      );

  Map<String, dynamic> toJson() => {
        'time': time?.toIso8601String(),
        'temperature': temperature,
        'weatherCode': weatherCode,
        'precipProb': precipProb,
        'isDay': isDay,
        'visibility': visibility,
      };
}

class WeatherDaily {
  final DateTime? date;
  final int? weatherCode;
  final double? tMax;
  final double? tMin;
  final DateTime? sunrise;
  final DateTime? sunset;
  final double? uvMax;
  final double? precipProbMax;

  const WeatherDaily({
    this.date,
    this.weatherCode,
    this.tMax,
    this.tMin,
    this.sunrise,
    this.sunset,
    this.uvMax,
    this.precipProbMax,
  });

  factory WeatherDaily.fromJson(Map<String, dynamic> json) => WeatherDaily(
        date: asDate(json['date']),
        weatherCode: asInt(json['weatherCode']),
        tMax: asDouble(json['tMax']),
        tMin: asDouble(json['tMin']),
        sunrise: asDate(json['sunrise']),
        sunset: asDate(json['sunset']),
        uvMax: asDouble(json['uvMax']),
        precipProbMax: asDouble(json['precipProbMax']),
      );

  Map<String, dynamic> toJson() => {
        'date': date?.toIso8601String(),
        'weatherCode': weatherCode,
        'tMax': tMax,
        'tMin': tMin,
        'sunrise': sunrise?.toIso8601String(),
        'sunset': sunset?.toIso8601String(),
        'uvMax': uvMax,
        'precipProbMax': precipProbMax,
      };
}

class WeatherAqi {
  final DateTime fetchedAt;
  final int usAqi;
  final double? pm25;
  final double? pm10;

  const WeatherAqi({
    required this.fetchedAt,
    required this.usAqi,
    required this.pm25,
    required this.pm10,
  });

  factory WeatherAqi.fromJson(Map<String, dynamic> json) => WeatherAqi(
        fetchedAt: asDate(json['fetchedAt']) ?? DateTime.fromMillisecondsSinceEpoch(0),
        usAqi: asInt(json['usAqi']) ?? 0,
        pm25: asDouble(json['pm25']),
        pm10: asDouble(json['pm10']),
      );

  Map<String, dynamic> toJson() => {
        'fetchedAt': fetchedAt.millisecondsSinceEpoch,
        'usAqi': usAqi,
        'pm25': pm25,
        'pm10': pm10,
      };
}

// ---- 容错解析 ----

double? asDouble(dynamic v) {
  if (v == null) return null;
  if (v is num) return v.toDouble();
  return double.tryParse(v.toString());
}

int? asInt(dynamic v) {
  if (v == null) return null;
  if (v is int) return v;
  if (v is num) return v.round();
  return int.tryParse(v.toString());
}

DateTime? asDate(dynamic v) {
  if (v == null) return null;
  if (v is DateTime) return v;
  if (v is num) return DateTime.fromMillisecondsSinceEpoch(v.toInt());
  final s = v.toString().trim();
  if (s.isEmpty) return null;
  final asNumber = int.tryParse(s);
  if (asNumber != null) return DateTime.fromMillisecondsSinceEpoch(asNumber);
  return DateTime.tryParse(s);
}

List<dynamic> asList(dynamic v) => v is List ? v : const [];
