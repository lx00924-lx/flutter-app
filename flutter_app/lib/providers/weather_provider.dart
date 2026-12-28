import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:geolocator/geolocator.dart' show Position;

import '../models/weather_snapshot.dart';
import '../services/location_service.dart';
import '../services/storage_service.dart';
import '../services/weather_api_service.dart';
import '../services/weather_widget_service.dart';
import '../utils/weather_format.dart';
import 'settings_provider.dart';

/// 主页天气卡 / 详情页的界面状态。
enum WeatherUiStatus {
  idle,
  loading,
  ready,
  denied,
  deniedForever,
  locateFailed,
  networkFailed,
  noLocation,
}

/// 天气与定位状态机（#78/#66）。
///
/// 规则（用户 2026-12<｜place▁holder▁no▁297｜>-24 定稿）：
/// - 手机端前台用 geolocator 取一次位置 → 上报中继；Windows 端不定位，只读中继同一份快照。
/// - 首次进 App 申请权限；拒绝后再点天气卡还会请求；永久拒绝只能去系统设置，回来 onResume 自动重查。
/// - 没有刷新按钮：前台每 30 秒检查一次，天气超过 15 分钟 / 回前台过期 / 失败退避（30s→60s→120s）自动刷；
///   详情页定位胶囊点按刷新和点失败卡片走 refresh()。
/// - 每次刷新成功都把快照写进账号隔离的 Hive 缓存；断网时显示上次结果并标「缓存」。
class WeatherProvider extends ChangeNotifier with WidgetsBindingObserver {
  WeatherProvider({
    required SettingsProvider settings,
    WeatherApiService? api,
    LocationService? location,
  })  : _settings = settings,
        _api = api ?? WeatherApiService(),
        _location = location ?? LocationService() {
    WidgetsBinding.instance.addObserver(this);
    _account = _settings.settings.loginAccount.trim();
    _clientSessionId = _settings.clientSessionId;
    if (_settings.isLoggedIn && _account.isNotEmpty) {
      _restoreCacheForCurrentAccount();
    }
    _settings.addListener(_onSettingsChanged);
  }

  final SettingsProvider _settings;
  final WeatherApiService _api;
  final LocationService _location;

  WeatherUiStatus _status = WeatherUiStatus.idle;
  /// `locateFailed` 的细分原因（LocationUnavailableException.reason）：
  /// `service_disabled` 总开关关、`gps_only` 定位模式仅设备、`failed` 普通超时。
  String? _locateFailReason;
  WeatherSnapshot? _snapshot;
  bool _usingCache = false;
  bool _refreshing = false;
  bool _homeVisible = false;
  bool _started = false;
  bool _disposed = false;
  bool _foreground = true;

  String _account = '';
  String _clientSessionId = '';
  int _generation = 0;
  Timer? _ticker;
  int _retryStep = 0;
  DateTime? _nextRetryAt;

  static const Duration _weatherTtl = Duration(minutes: 15);

  WeatherUiStatus get status => _status;
  String? get locateFailReason => _locateFailReason;
  WeatherSnapshot? get snapshot => _snapshot;
  bool get usingCache => _usingCache;
  bool get isRefreshing => _refreshing;
  bool get supportsForegroundLocation =>
      _location.platformSupportsForegroundLocation;

  bool get _canUse {
    final acct = _settings.settings.loginAccount.trim();
    return _settings.isLoggedIn && _account.isNotEmpty && acct == _account;
  }

  void _restoreCacheForCurrentAccount() {
    final cached = _readCachedSnapshot();
    _snapshot = cached;
    if (cached != null && cached.weather != null) {
      _status = WeatherUiStatus.ready;
      _usingCache = true;
      unawaited(WeatherWidgetService.instance.sync(cached, usingCache: true));
    } else {
      unawaited(WeatherWidgetService.instance.clear());
    }
  }

  WeatherSnapshot? _readCachedSnapshot() {
    try {
      final raw = StorageService.instance.readWeatherCache();
      if (raw != null) return WeatherSnapshot.fromJson(raw);
    } catch (e) {
      debugPrint('[Weather] 读取本地缓存失败: $e');
    }
    return null;
  }

  Future<void> _saveCache(WeatherSnapshot sheet, int generation) async {
    if (generation != _generation) return;
    try {
      await StorageService.instance.saveWeatherCache(sheet.toJson());
    } catch (e) {
      debugPrint('[Weather] 写本地缓存失败: $e');
    }
  }

  void _syncAccountFromSettings() {
    final acct = _settings.settings.loginAccount.trim();
    final sid = _settings.clientSessionId;
    if (!_settings.isLoggedIn || acct.isEmpty) {
      if (_account.isNotEmpty) {
        _resetForAccount();
        _account = '';
      }
      _clientSessionId = sid;
      return;
    }
    if (acct != _account) {
      _resetForAccount();
      _account = acct;
      _clientSessionId = sid;
      _restoreCacheForCurrentAccount();
    } else {
      _clientSessionId = sid;
    }
  }

  void _resetForAccount() {
    _generation++;
    _ticker?.cancel();
    _ticker = null;
    _started = false;
    _refreshing = false;
    _retryStep = 0;
    _nextRetryAt = null;
    _snapshot = null;
    _status = WeatherUiStatus.idle;
    _locateFailReason = null;
    _usingCache = false;
    unawaited(WeatherWidgetService.instance.clear());
  }

  void _onSettingsChanged() {
    if (_disposed) return;
    final prev = _account;
    _syncAccountFromSettings();
    if (_homeVisible && _canUse) {
      _ensureTicker();
      if (prev != _account || !_started) {
        unawaited(_ensureStarted());
      }
    }
  }

  /// 由 HomeScreen 首帧调用：标记主界面已出现，并启动首次定位 / 授权流程。
  Future<void> onHomeShown() async {
    if (_disposed) return;
    _homeVisible = true;
    _syncAccountFromSettings();
    if (!_canUse) return;
    _ensureTicker();
    await _ensureStarted();
  }

  Future<void> _ensureStarted() async {
    if (_disposed || !_canUse) return;
    _ensureTicker();
    if (_started) return;
    _started = true;
    await _performRefresh(requestPermission: true, userInitiated: true);
  }

  void _ensureTicker() {
    if (_ticker != null || _disposed) return;
    _ticker = Timer.periodic(
      const Duration(seconds: 30),
      (_) => _onTick(),
    );
  }

  void _safeNotify() {
    if (!_disposed) notifyListeners();
  }

  void _scheduleTransientRetry() {
    if (_disposed) return;
    _retryStep = _retryStep >= 3 ? 3 : _retryStep + 1;
    final seconds = _retryStep <= 1 ? 30 : (_retryStep == 2 ? 60 : 120);
    _nextRetryAt = DateTime.now().add(Duration(seconds: seconds));
  }

  void _scheduleNoLocationPoll() {
    _nextRetryAt = DateTime.now().add(const Duration(seconds: 60));
  }

  void _onTick() {
    if (_disposed || !_foreground || !_canUse || _refreshing) return;
    final now = DateTime.now();
    if (_status == WeatherUiStatus.ready) {
      final stale = isOlderThan(
          _snapshot?.weather?.fetchedAt, _weatherTtl, now: now);
      final cacheRetryDue = _usingCache &&
          (_nextRetryAt == null || !now.isBefore(_nextRetryAt!));
      if (cacheRetryDue || stale) {
        unawaited(_performRefresh(requestPermission: false));
      }
      return;
    }
    if (_status == WeatherUiStatus.locateFailed ||
        _status == WeatherUiStatus.networkFailed ||
        _status == WeatherUiStatus.noLocation) {
      final due = _nextRetryAt == null || !now.isBefore(_nextRetryAt!);
      if (due) unawaited(_performRefresh(requestPermission: false));
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (_disposed) return;
    if (state == AppLifecycleState.resumed) {
      _foreground = true;
      unawaited(_onResumed());
    } else if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.hidden ||
        state == AppLifecycleState.detached) {
      _foreground = false;
    }
  }

  Future<void> _onResumed() async {
    if (_disposed) return;
    _syncAccountFromSettings();
    if (!_canUse) return;
    if (!_started) {
      if (_homeVisible) await _ensureStarted();
      return;
    }
    if (_status == WeatherUiStatus.denied ||
        _status == WeatherUiStatus.deniedForever) {
      // 用户可能刚从系统设置授权回来：只检查、不自动再弹；授权了就立刻定位刷新。
      // 权限弹框关闭时也会触发一次 resumed；此时请求还在进行中，交给请求流程处理，
      // 否则这里的检查会把刚得到的 deniedForever 又冲回 denied。
      if (_refreshing) return;
      final previous = _status;
      final access = await _location.checkPermission();
      if (_disposed) return;
      if (access == LocationAccess.granted) {
        await _performRefresh(
            requestPermission: false, userInitiated: true, force: true);
      } else {
        // checkPermission 在 Android 上只会返回 granted/denied，不能拿它把
        // 已确认的 deniedForever 降级成 denied。
        _status = previous == WeatherUiStatus.deniedForever ||
                access == LocationAccess.deniedForever
            ? WeatherUiStatus.deniedForever
            : WeatherUiStatus.denied;
        _safeNotify();
      }
      return;
    }
    if (_status == WeatherUiStatus.ready) {
      final stale = isOlderThan(_snapshot?.weather?.fetchedAt, _weatherTtl);
      if (stale || _usingCache) {
        await _performRefresh(requestPermission: false);
      }
      return;
    }
    if (_status == WeatherUiStatus.locateFailed ||
        _status == WeatherUiStatus.networkFailed ||
        _status == WeatherUiStatus.noLocation) {
      await _performRefresh(requestPermission: false, userInitiated: true);
    }
  }

  /// 主页天气卡点击：ready 返回 true（调用方进详情）；其余状态在这里处理授权/重试。
  Future<bool> handleCardTap() async {
    if (_disposed) return false;
    _syncAccountFromSettings();
    if (!_canUse) return false;
    if (_status == WeatherUiStatus.ready) return true;
    if (_status == WeatherUiStatus.loading || _status == WeatherUiStatus.idle) {
      if (!_started) unawaited(_ensureStarted());
      return false;
    }
    await _onDetailActionInternal();
    return _status == WeatherUiStatus.ready;
  }

  /// 详情页错误态里的「点这里授权 / 重试」。
  Future<void> onDetailAction() async {
    if (_disposed) return;
    _syncAccountFromSettings();
    if (!_canUse) return;
    await _onDetailActionInternal();
  }

  Future<void> _onDetailActionInternal() async {
    if (_status == WeatherUiStatus.denied) {
      await _performRefresh(
          requestPermission: true, userInitiated: true, force: true);
      // 已经拒绝过一次、再点又重新请求后仍是 denied：Android 上这就是第二次拒绝
      // （永久拒绝）；有些 ROM 的 geolocator 不报 deniedForever，这里兜底升级。
      if (!_disposed && _status == WeatherUiStatus.denied) {
        _status = WeatherUiStatus.deniedForever;
        _safeNotify();
      }
      return;
    }
    if (_status == WeatherUiStatus.deniedForever) {
      // Android 永久拒绝后系统不会再弹窗，只能把用户送到本应用的系统设置页。
      await _location.openAppSettings();
      return;
    }
    if (_status == WeatherUiStatus.locateFailed &&
        (_locateFailReason == 'service_disabled' ||
            _locateFailReason == 'gps_only')) {
      // 开关没开 / 定位模式是仅设备：原地重试没有意义，直接带用户去系统位置设置；
      // 从设置回来 onResume 会自动重新定位。
      final opened = await _location.openLocationSettings();
      if (opened) return;
    }
    await _performRefresh(
      requestPermission: _status == WeatherUiStatus.locateFailed,
      userInitiated: true,
      force: true,
    );
  }

  /// 下拉刷新 / 外部主动刷新。
  Future<void> refresh() async {
    if (_disposed) return;
    _syncAccountFromSettings();
    if (!_canUse) return;
    if (_status == WeatherUiStatus.deniedForever) {
      await _location.openAppSettings();
      return;
    }
    await _performRefresh(
      requestPermission: _status == WeatherUiStatus.denied ||
          _status == WeatherUiStatus.locateFailed,
      userInitiated: true,
      force: true,
    );
  }

  bool _isNearCached(Position? pos) {
    final s = _snapshot;
    if (s == null || pos == null) return false;
    return (s.location.lat - pos.latitude).abs() <= 0.05 &&
        (s.location.lon - pos.longitude).abs() <= 0.05;
  }

  Future<void> _performRefresh({
    required bool requestPermission,
    bool userInitiated = false,
    bool force = false,
  }) async {
    if (_disposed || _refreshing) return;
    _syncAccountFromSettings();
    if (!_canUse) return;

    _refreshing = true;
    _locateFailReason = null;
    final generation = _generation;
    final acct = _account;
    final sid = _clientSessionId;
    final hadWeather = _snapshot?.weather != null;
    if (!hadWeather) {
      _status = WeatherUiStatus.loading;
    }
    _safeNotify();
    try {
      if (!_location.platformSupportsForegroundLocation) {
        await _refreshDesktop(acct, sid, generation);
        return;
      }
      await _refreshMobile(acct, sid, generation,
          requestPermission: requestPermission);
    } finally {
      if (generation == _generation) {
        _refreshing = false;
        _safeNotify();
        final widgetSnapshot =
            _status == WeatherUiStatus.ready && _snapshot?.weather != null
                ? _snapshot
                : null;
        unawaited(WeatherWidgetService.instance
            .sync(widgetSnapshot, usingCache: _usingCache));
      }
    }
  }

  Future<void> _refreshDesktop(
      String acct, String sid, int generation) async {
    try {
      final snap = await _api.fetchLatest(userId: acct, clientSessionId: sid);
      if (_disposed || generation != _generation) return;
      if (snap == null) {
        _snapshot = null;
        _usingCache = false;
        _status = WeatherUiStatus.noLocation;
        _scheduleNoLocationPoll();
        return;
      }
      _snapshot = snap;
      await _saveCache(snap, generation);
      if (snap.weather == null) {
        _usingCache = false;
        _status = WeatherUiStatus.networkFailed;
        _scheduleTransientRetry();
        return;
      }
      _usingCache = false;
      _status = WeatherUiStatus.ready;
      _retryStep = 0;
      _nextRetryAt = null;
    } catch (e) {
      if (_disposed || generation != _generation) return;
      debugPrint('[Weather] 桌面读取天气失败: $e');
      if (_snapshot?.weather != null) {
        _usingCache = true;
        _status = WeatherUiStatus.ready;
      } else {
        _usingCache = false;
        _status = WeatherUiStatus.networkFailed;
      }
      _scheduleTransientRetry();
    }
  }

  Future<void> _refreshMobile(
    String acct,
    String sid,
    int generation, {
    required bool requestPermission,
  }) async {
    var access = await _location.checkPermission();
    if (_disposed || generation != _generation) return;
    if (access != LocationAccess.granted) {
      if (access == LocationAccess.denied && requestPermission) {
        access = await _location.requestPermission();
        if (_disposed || generation != _generation) return;
      }
      if (access != LocationAccess.granted) {
        _usingCache = false;
        _status = access == LocationAccess.deniedForever
            ? WeatherUiStatus.deniedForever
            : WeatherUiStatus.denied;
        _nextRetryAt = null;
        return;
      }
    }

    Position? pos;
    try {
      pos = await _location.getCurrentPosition();
    } on LocationUnavailableException catch (e) {
      if (_disposed || generation != _generation) return;
      debugPrint('[Weather] 定位失败: ${e.reason}');
      _usingCache = false;
      _locateFailReason = e.reason;
      _status = WeatherUiStatus.locateFailed;
      _scheduleTransientRetry();
      return;
    } catch (e) {
      if (_disposed || generation != _generation) return;
      debugPrint('[Weather] 定位异常: $e');
      _usingCache = false;
      _locateFailReason = 'failed';
      _status = WeatherUiStatus.locateFailed;
      _scheduleTransientRetry();
      return;
    }

    try {
      final snap = await _api.reportLocation(
        userId: acct,
        clientSessionId: sid,
        lat: pos.latitude,
        lon: pos.longitude,
        accuracy: pos.accuracy,
      );
      if (_disposed || generation != _generation) return;
      if (snap == null || snap.weather == null) {
        if (snap != null) {
          _snapshot = snap;
          await _saveCache(snap, generation);
        }
        _usingCache = false;
        _status = WeatherUiStatus.networkFailed;
        _scheduleTransientRetry();
        return;
      }
      _snapshot = snap;
      await _saveCache(snap, generation);
      _usingCache = false;
      _status = WeatherUiStatus.ready;
      _retryStep = 0;
      _nextRetryAt = null;
    } catch (e) {
      if (_disposed || generation != _generation) return;
      debugPrint('[Weather] 上报位置/获取天气失败: $e');
      // 定位成功但中继不可达：只有缓存位置还在同一片区域时才显示旧缓存，不冒充当地天气。
      if (_snapshot?.weather != null && _isNearCached(pos)) {
        _usingCache = true;
        _status = WeatherUiStatus.ready;
      } else {
        _usingCache = false;
        _status = WeatherUiStatus.networkFailed;
      }
      _scheduleTransientRetry();
    }
  }

  @override
  void dispose() {
    _disposed = true;
    _generation++;
    WidgetsBinding.instance.removeObserver(this);
    _ticker?.cancel();
    _settings.removeListener(_onSettingsChanged);
    super.dispose();
  }
}
