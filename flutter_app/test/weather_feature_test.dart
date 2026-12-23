import 'package:flutter_test/flutter_test.dart';
import 'package:lxai_app/models/weather_snapshot.dart';
import 'package:lxai_app/utils/weather_format.dart';

Map<String, dynamic> sampleSnapshot({String city = '北京市', String district = '朝阳区'}) => {
      'location': {
        'lat': 39.9219,
        'lon': 116.4435,
        'accuracy': 18.5,
        'updatedAt': 1798060139931,
      },
      'place': {
        'district': district,
        'city': city,
        'region': '北京市',
        'country': '中华人民共和国',
      },
      'weather': {
        'fetchedAt': 1798060141920,
        'timezone': 'Asia/Shanghai',
        'current': {
          'time': '2026-12-24T05:00',
          'temperature': -3.6,
          'apparent': -7.5,
          'humidity': 42,
          'weatherCode': 3,
          'isDay': false,
          'pressure': 1033.9,
          'windSpeed': 2.4,
          'windDirection': 81,
          'visibility': 18620,
        },
        'hourly': [
          {
            'time': '2026-12-24T05:00',
            'temperature': -3.6,
            'weatherCode': 3,
            'precipProb': 0,
            'isDay': false,
            'visibility': 18620,
          }
        ],
        'daily': [
          {
            'date': '2026-12-24',
            'weatherCode': 3,
            'tMax': 0.6,
            'tMin': -4.8,
            'sunrise': '2026-12-24T07:33',
            'sunset': '2026-12-24T16:53',
            'uvMax': 2.15,
            'precipProbMax': 0,
          }
        ],
      },
      'aqi': {'fetchedAt': 1798060143094, 'usAqi': 242, 'pm25': 113.4, 'pm10': 117.1},
      'serverTime': 1798060144000,
    };

void main() {
  group('时间文案', () {
    test('各时段边界', () {
      expect(timeCopyForHour(3).first, '夜深了，早点休息');
      expect(timeCopyForHour(5).first, '早上好');
      expect(timeCopyForHour(9).first, '上午好');
      expect(timeCopyForHour(12).first, '中午好');
      expect(timeCopyForHour(14).first, '下午好');
      expect(timeCopyForHour(18).first, '晚上好');
      expect(timeCopyForHour(23).first, '夜深了，早点休息');
    });
  });

  group('天气格式', () {
    test('WMO code 映射', () {
      expect(weatherText(0), '晴');
      expect(weatherText(3), '阴');
      expect(weatherText(61), '小雨');
      expect(weatherText(75), '大雪');
      expect(weatherText(95), '雷阵雨');
      expect(weatherKindOf(0), WeatherKind.clear);
      expect(weatherKindOf(48), WeatherKind.fog);
      expect(weatherKindOf(71), WeatherKind.snow);
    });

    test('更新时间', () {
      final now = DateTime(2026, 12, 24, 6);
      expect(formatUpdatedTime(now.subtract(const Duration(seconds: 20)), now: now), '刚刚更新');
      expect(formatUpdatedTime(now.subtract(const Duration(minutes: 2)), now: now), '2 分钟前更新');
      expect(formatUpdatedTime(now.subtract(const Duration(hours: 3)), now: now), '3 小时前更新');
      expect(formatUpdatedTime(null, now: now), '尚未更新');
    });

    test('风向 / 风级 / 能见度', () {
      expect(windDirectionText(0), '北风');
      expect(windDirectionText(81), '东风');
      expect(windDirectionText(315), '西北风');
      expect(windDirectionText(null), '风向未知');
      expect(beaufortFromKmh(2.4), 1);
      expect(beaufortFromKmh(0), 0);
      expect(visibilityText(18620), '19 km');
      expect(visibilityText(800), '0.8 km');
      expect(uvLevelText(2.15), '低');
      expect(uvLevelText(8.5), '很高');
    });

    test('15 分钟过期判断', () {
      final now = DateTime(2026, 12, 24, 6);
      expect(isOlderThan(now.subtract(const Duration(minutes: 14)), const Duration(minutes: 15), now: now), isFalse);
      expect(isOlderThan(now.subtract(const Duration(minutes: 15)), const Duration(minutes: 15), now: now), isTrue);
      expect(isOlderThan(null, const Duration(minutes: 15), now: now), isTrue);
    });
  });

  group('快照模型', () {
    test('解析 + 最小地名 + 地点行', () {
      final s = WeatherSnapshot.fromJson(sampleSnapshot());
      expect(s.location.lat, 39.9219);
      expect(s.smallestPlaceName, '朝阳区');
      expect(s.placeLabel, '北京市 · 朝阳区');
      expect(s.weather?.current.temperature, -3.6);
      expect(s.weather?.hourly.first.precipProb, 0);
      expect(s.aqi?.usAqi, 242);
      expect(s.smallestPlaceName, isNot(contains('北京')));
    });

    test('城市与区同名不重复 + 缓存 roundtrip', () {
      final s = WeatherSnapshot.fromJson(sampleSnapshot(city: '朝阳区', district: '朝阳区'));
      expect(s.placeLabel, '朝阳区');
      final back = WeatherSnapshot.fromJson(s.toJson());
      expect(back.smallestPlaceName, '朝阳区');
      expect(back.weather?.daily.first.tMin, -4.8);
      expect(back.aqi?.usAqi, 242);
    });

    test('缺字段容错（不抛）', () {
      final s = WeatherSnapshot.fromJson({
        'location': {'lat': 1},
        'place': null,
        'weather': null,
        'aqi': null,
      });
      expect(s.smallestPlaceName, '已定位');
      expect(s.weather, isNull);
      expect(s.aqi, isNull);
    });
  });
}
