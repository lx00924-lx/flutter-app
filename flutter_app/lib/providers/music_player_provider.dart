import 'dart:async';
import 'dart:math';

import 'package:audioplayers/audioplayers.dart';
import 'package:flutter/foundation.dart';

import '../models/music_track.dart';
import '../services/music_library_service.dart';

enum MusicRepeatMode { all, one, off }

/// 音乐模块的唯一状态源。
///
/// UI、通知栏、桌面歌词和悬浮窗以后都从这里读状态，互相不直接操作 AudioPlayer。
class MusicPlayerProvider extends ChangeNotifier {
  MusicPlayerProvider({MusicLibraryService? library})
      : _library = library ?? MusicLibraryService.instance {
    _player.onPlayerStateChanged.listen((state) {
      _playerState = state;
      notifyListeners();
    });
    _player.onDurationChanged.listen((value) {
      _duration = value;
      notifyListeners();
    });
    _player.onPositionChanged.listen((value) {
      _position = value;
      notifyListeners();
    });
    _player.onPlayerComplete.listen((_) {
      unawaited(_advanceAfterCompletion());
    });
  }

  final MusicLibraryService _library;
  final AudioPlayer _player = AudioPlayer();

  List<MusicTrack> _tracks = [];
  int _currentIndex = -1;
  PlayerState _playerState = PlayerState.stopped;
  Duration _position = Duration.zero;
  Duration _duration = Duration.zero;
  double _volume = 1.0;
  MusicRepeatMode _repeatMode = MusicRepeatMode.all;
  bool _shuffle = false;
  bool _initialized = false;
  bool _busy = false;
  String? _error;

  List<MusicTrack> get tracks => List.unmodifiable(_tracks);
  int get currentIndex => _currentIndex;
  MusicTrack? get currentTrack =>
      _currentIndex >= 0 && _currentIndex < _tracks.length
          ? _tracks[_currentIndex]
          : null;
  PlayerState get playerState => _playerState;
  bool get isPlaying => _playerState == PlayerState.playing;
  bool get isPaused => _playerState == PlayerState.paused;
  bool get isBusy => _busy;
  Duration get position => _position;
  Duration get duration => _duration;
  double get volume => _volume;
  MusicRepeatMode get repeatMode => _repeatMode;
  bool get shuffle => _shuffle;
  String? get error => _error;

  Future<void> init() async {
    if (_initialized) return;
    _initialized = true;
    try {
      await _library.init();
      _tracks = _library.loadTracks();
      await _library.clearMissingFiles();
      _tracks = _library.loadTracks();
    } catch (e) {
      _error = '音乐库读取失败：$e';
      debugPrint('[Music] init failed: $e');
    }
    notifyListeners();
  }

  Future<void> importFiles() async {
    _clearError();
    try {
      final added = await _library.pickAudioFiles();
      if (added.isNotEmpty) {
        _tracks = _library.loadTracks();
        notifyListeners();
      }
    } catch (e) {
      _error = '选择音乐失败：$e';
      debugPrint('[Music] import failed: $e');
      notifyListeners();
    }
  }

  Future<void> playTrack(MusicTrack track) async {
    final index = _tracks.indexWhere((item) => item.id == track.id);
    if (index < 0) return;
    await _playIndex(index);
  }

  Future<void> togglePlayPause() async {
    final track = currentTrack;
    if (track == null) {
      if (_tracks.isNotEmpty) await _playIndex(0);
      return;
    }
    _clearError();
    try {
      if (isPlaying) {
        await _player.pause();
      } else if (isPaused) {
        await _player.resume();
      } else {
        await _playIndex(_currentIndex);
      }
    } catch (e) {
      _setPlaybackError(e);
    }
  }

  Future<void> next() async {
    if (_tracks.isEmpty) return;
    final nextIndex =
        _shuffle ? _nextShuffleIndex() : (_currentIndex + 1) % _tracks.length;
    await _playIndex(nextIndex);
  }

  Future<void> previous() async {
    if (_tracks.isEmpty) return;
    if (_position.inSeconds > 3) {
      await seek(Duration.zero);
      return;
    }
    final previousIndex =
        _currentIndex <= 0 ? _tracks.length - 1 : _currentIndex - 1;
    await _playIndex(previousIndex);
  }

  Future<void> seek(Duration position) async {
    try {
      await _player.seek(position);
    } catch (e) {
      _setPlaybackError(e);
    }
  }

  Future<void> setVolume(double value) async {
    _volume = value.clamp(0.0, 1.0).toDouble();
    notifyListeners();
    try {
      await _player.setVolume(_volume);
    } catch (e) {
      _setPlaybackError(e);
    }
  }

  void cycleRepeatMode() {
    _repeatMode = switch (_repeatMode) {
      MusicRepeatMode.all => MusicRepeatMode.one,
      MusicRepeatMode.one => MusicRepeatMode.off,
      MusicRepeatMode.off => MusicRepeatMode.all,
    };
    notifyListeners();
  }

  void toggleShuffle() {
    _shuffle = !_shuffle;
    notifyListeners();
  }

  Future<void> clearMissingFiles() async {
    _clearError();
    try {
      final currentId = currentTrack?.id;
      await _library.clearMissingFiles();
      _tracks = _library.loadTracks();
      final newIndex = currentId == null
          ? -1
          : _tracks.indexWhere((track) => track.id == currentId);
      if (newIndex < 0) {
        await _player.stop();
        _currentIndex = -1;
        _position = Duration.zero;
        _duration = Duration.zero;
      } else {
        _currentIndex = newIndex;
      }
      notifyListeners();
    } catch (e) {
      _error = '清理音乐文件失败：$e';
      debugPrint('[Music] cleanup failed: $e');
      notifyListeners();
    }
  }

  Future<void> removeTrack(MusicTrack track) async {
    final removedIndex = _tracks.indexWhere((item) => item.id == track.id);
    if (removedIndex < 0) return;
    if (track.id == currentTrack?.id) {
      await _player.stop();
      _currentIndex = -1;
      _position = Duration.zero;
      _duration = Duration.zero;
    } else if (_currentIndex > removedIndex) {
      _currentIndex--;
    }
    await _library.removeTrack(track);
    _tracks = _library.loadTracks();
    notifyListeners();
  }

  Future<void> _playIndex(int index) async {
    if (index < 0 || index >= _tracks.length || _busy) return;
    _busy = true;
    _clearError();
    _currentIndex = index;
    _position = Duration.zero;
    _duration = Duration.zero;
    notifyListeners();
    try {
      await _player.setReleaseMode(ReleaseMode.stop);
      await _player.setVolume(_volume);
      await _player.play(DeviceFileSource(_tracks[index].path));
    } catch (e) {
      _setPlaybackError(e);
    } finally {
      _busy = false;
      notifyListeners();
    }
  }

  Future<void> _advanceAfterCompletion() async {
    if (_tracks.isEmpty) return;
    if (_repeatMode == MusicRepeatMode.one) {
      await _playIndex(_currentIndex);
      return;
    }
    if (_repeatMode == MusicRepeatMode.off &&
        _currentIndex >= _tracks.length - 1) {
      _position = _duration;
      _playerState = PlayerState.completed;
      notifyListeners();
      return;
    }
    await next();
  }

  int _nextShuffleIndex() {
    if (_tracks.length < 2) return _currentIndex;
    var next = _currentIndex;
    final random = Random();
    while (next == _currentIndex) {
      next = random.nextInt(_tracks.length);
    }
    return next;
  }

  void _clearError() {
    if (_error != null) {
      _error = null;
      notifyListeners();
    }
  }

  void _setPlaybackError(Object error) {
    _error = '播放失败：${currentTrack?.title ?? '音乐'}';
    debugPrint('[Music] playback failed: $error');
    notifyListeners();
  }

  @override
  void dispose() {
    unawaited(_player.dispose());
    super.dispose();
  }
}
