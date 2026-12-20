import 'dart:async';
import 'dart:io';

import 'package:audioplayers/audioplayers.dart';
import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_tts/flutter_tts.dart';
import 'package:path_provider/path_provider.dart';
import '../models/app_settings.dart';
import '../utils/http_client_helper.dart';

/// TTS 统一语音合成服务（支持手机系统原生离线 TTS 与云端大模型拟人 TTS 双轨降级）
class TtsService {
  static final TtsService instance = TtsService._internal();
  TtsService._internal();

  FlutterTts? _flutterTts;
  AudioPlayer? _audioPlayer;
  bool _isPlaying = false;
  bool _isInitialized = false;

  /// 朗读代次：begin / stop 都会递增；异步云合成回来或旧队列回调靠它作废。
  int _generation = 0;
  AppSettings? _streamSettings;
  bool _streamActive = false;
  bool _streamHadInput = false;
  TtsStreamSentenceBuffer? _streamBuffer;
  final List<String> _queue = <String>[];
  Completer<void>? _sentenceDone;
  bool _draining = false;
  Future<void>? _pendingStop;

  /// 当前云端 TTS 写入磁盘的临时 mp3（播放需要文件存在，stop() 时清掉）
  File? _currentTtsFile;

  bool get isPlaying => _isPlaying;

  /// 当前这轮流式回复是否已经喂过文本（没喂过时由调用方回退整段朗读）。
  bool get streamHasInput => _streamHadInput;

  /// 初始化系统 TTS 引擎
  Future<void> init() async {
    if (_isInitialized) return;
    try {
      _flutterTts = FlutterTts();
      _audioPlayer = AudioPlayer();

      // 设置系统 TTS 默认语系
      await _flutterTts?.setLanguage("zh-CN");
      await _flutterTts?.setSpeechRate(0.5); // flutter_tts 0.5 为标准语速
      await _flutterTts?.setVolume(1.0);
      await _flutterTts?.setPitch(1.0);

      _flutterTts?.setStartHandler(() {
        _isPlaying = true;
      });

      _flutterTts?.setCompletionHandler(() {
        _onEngineDone();
      });

      _flutterTts?.setErrorHandler((msg) {
        debugPrint('FlutterTts error: $msg');
        _onEngineDone();
      });

      _audioPlayer?.onPlayerComplete.listen((_) {
        _onEngineDone();
      });

      _isInitialized = true;
    } catch (e) {
      debugPrint('TtsService init error: $e');
    }
  }

  /// 朗读文本（自动依据 settings 决定使用云端音色还是系统自带语音）
  Future<bool> speak(String text, AppSettings settings) async {
    final cleanText = _cleanMarkdownForSpeech(text);
    if (cleanText.isEmpty) return false;

    await init();
    await stop();
    return _speakSentence(cleanText, settings, _generation);
  }

  /// 开始一轮新的流式回复朗读：作废旧朗读/旧队列，后续用 feedResponseDelta 喂增量。
  void beginResponseStream(AppSettings settings) {
    _generation++;
    final pending = _sentenceDone;
    _sentenceDone = null;
    if (pending != null && !pending.isCompleted) pending.complete();
    _queue.clear();
    _streamSettings = settings;
    _streamActive = true;
    _streamHadInput = false;
    _streamBuffer = TtsStreamSentenceBuffer(clean: _cleanMarkdownForSpeech);
    _isPlaying = false;
    final stopFuture = _stopEnginesOnly();
    _pendingStop = stopFuture;
    unawaited(stopFuture.whenComplete(() {
      if (identical(_pendingStop, stopFuture)) _pendingStop = null;
    }));
  }

  /// 流式增量：先进切句缓冲，凑成完整句子再入队，由播放队列逐句播。
  void feedResponseDelta(String delta) {
    if (!_streamActive || delta.isEmpty) return;
    _streamHadInput = true;
    final sentences = _streamBuffer?.add(delta) ?? const <String>[];
    _enqueueSentences(sentences);
  }

  /// 流结束：把缓冲里最后半句冲出来，队列继续播完；不清队列。
  void finishResponseStream() {
    if (!_streamActive) return;
    _streamActive = false;
    final rest = _streamBuffer?.flush() ?? const <String>[];
    _enqueueSentences(rest);
  }

  void _enqueueSentences(List<String> sentences) {
    if (sentences.isEmpty) return;
    _queue.addAll(sentences);
    if (!_draining) unawaited(_drainQueue());
  }

  Future<void> _drainQueue() async {
    if (_draining) return;
    _draining = true;
    try {
      await init();
      while (_queue.isNotEmpty) {
        final gen = _generation;
        final settings = _streamSettings;
        if (settings == null) {
          _queue.clear();
          break;
        }
        final text = _queue.removeAt(0);
        if (text.trim().isEmpty) continue;
        final done = Completer<void>();
        _sentenceDone = done;
        final ok = await _speakSentence(text, settings, gen);
        if (gen != _generation) return;
        if (ok) {
          // 系统 TTS / 云端音频播完都会回调 _onEngineDone() 来放行下一句。
          await done.future.timeout(const Duration(minutes: 5), onTimeout: () {});
        }
        if (gen != _generation) return;
        if (identical(_sentenceDone, done)) _sentenceDone = null;
      }
    } finally {
      _draining = false;
      // beginResponseStream 可能在上一轮 await 完成前已换了新流；兜底拉起新队列。
      if (_queue.isNotEmpty) unawaited(_drainQueue());
    }
  }

  void _onEngineDone() {
    _isPlaying = false;
    final pending = _sentenceDone;
    if (pending != null && !pending.isCompleted) pending.complete();
  }

  Future<void> _stopEnginesOnly() async {
    try {
      await _flutterTts?.stop();
      await _audioPlayer?.stop();
    } catch (_) {}
  }

  /// 按设置选引擎读一句；云端失败自动回退系统 TTS（单句级回退）。
  Future<bool> _speakSentence(String text, AppSettings settings, int gen) async {
    if (gen != _generation) return false;
    // 新一轮 begin 会异步停旧引擎；等它停完再开口，避免旧 stop 把新句子掐掉。
    final pendingStop = _pendingStop;
    if (pendingStop != null) {
      await pendingStop;
      if (gen != _generation) return false;
      if (identical(_pendingStop, pendingStop)) _pendingStop = null;
    }
    // 1. 若配置了云端 TTS 且有有效接口 -> 尝试云端合成
    if (settings.ttsEngine == 'cloud' && settings.ttsHttpEndpoint.isNotEmpty) {
      final success = await _speakViaCloud(text, settings, gen);
      if (gen != _generation) return false;
      if (success) return true;
      debugPrint('Cloud TTS failed, falling back to System TTS...');
    }
    if (gen != _generation) return false;
    // 2. 兜底回退：使用手机系统自带语音引擎
    return _speakViaSystem(text, settings, gen);
  }

  /// 使用手机自带系统引擎朗读
  Future<bool> _speakViaSystem(String text, AppSettings settings, int gen) async {
    try {
      if (_flutterTts == null || gen != _generation) return false;

      // 语速映射：app 1.0 -> flutter_tts 0.5
      final rate = (settings.ttsSpeed * 0.5).clamp(0.1, 1.0);
      final pitch = settings.ttsPitch.clamp(0.5, 2.0);

      await _flutterTts?.setLanguage("zh-CN");
      await _flutterTts?.setSpeechRate(rate);
      await _flutterTts?.setPitch(pitch);
      await _flutterTts?.setVolume(1.0);

      if (gen != _generation) return false;
      _isPlaying = true;
      final result = await _flutterTts?.speak(text);
      if (gen != _generation) return false;
      if (result != 1) _isPlaying = false;
      return result == 1;
    } catch (e) {
      debugPrint('System TTS speak error: $e');
      _isPlaying = false;
      return false;
    }
  }

  /// 通过云端大模型接口合成并播放音频
  Future<bool> _speakViaCloud(String text, AppSettings settings, int gen) async {
    try {
      if (gen != _generation) return false;
      final endpoint = settings.ttsHttpEndpoint.trim();
      final model = settings.ttsModel.trim();
      final voice = settings.ttsVoice.trim();
      final apiKey = settings.ttsApiKey.trim();

      final dio = Dio(BaseOptions(
        connectTimeout: const Duration(seconds: 12),
        receiveTimeout: const Duration(seconds: 20),
        responseType: ResponseType.bytes,
      ));
      HttpClientHelper.configureProxy(dio);

      final headers = <String, dynamic>{
        'Content-Type': 'application/json',
      };
      if (apiKey.isNotEmpty) {
        headers['Authorization'] = 'Bearer $apiKey';
      }

      final body = {
        if (model.isNotEmpty) 'model': model,
        'input': text,
        'voice': voice.isNotEmpty ? voice : 'alloy',
        'speed': settings.ttsSpeed,
        'response_format': 'mp3',
      };

      final response = await dio.post(
        endpoint,
        data: body,
        options: Options(headers: headers),
      );

      if (response.statusCode == 200 && response.data != null) {
        if (gen != _generation) return false;
        final Uint8List audioBytes = response.data is Uint8List
            ? response.data as Uint8List
            : Uint8List.fromList(response.data as List<int>);

        if (audioBytes.isNotEmpty && _audioPlayer != null) {
          // 朗读输出固定写 App 私有临时目录，**不走 StoragePathService** ——
          // 那条路的根目录用户能改成公共目录（如 /sdcard/Music），
          // 文件就会出现在系统文件管理器/音乐库里（同待办 #23）。
          // 播放期间文件必须存在，所以这里不立即删，交给 stop()。
          final tempDir = await getTemporaryDirectory();
          final tempFilePath =
              '${tempDir.path}/tts_output_${DateTime.now().millisecondsSinceEpoch}.mp3';
          final tempFile = File(tempFilePath);
          await tempFile.writeAsBytes(audioBytes, flush: true);
          if (gen != _generation) {
            try {
              await tempFile.delete();
            } catch (_) {}
            return false;
          }
          // 流式逐句朗读：上一句的临时 mp3 现在可以清掉，别在缓存里堆积。
          if (_currentTtsFile != null && _currentTtsFile!.path != tempFilePath) {
            try {
              await _currentTtsFile!.delete();
            } catch (_) {}
          }
          _currentTtsFile = tempFile;

          _isPlaying = true;
          await _audioPlayer?.play(DeviceFileSource(tempFile.path));
          if (gen != _generation) return false;
          return true;
        }
      }
    } catch (e) {
      debugPrint('Cloud TTS request failed: $e');
    }
    return false;
  }

  /// 停止当前正在播放的朗读
  Future<void> stop() async {
    _generation++;
    _streamActive = false;
    _streamHadInput = false;
    _streamSettings = null;
    _queue.clear();
    _streamBuffer = null;
    final pending = _sentenceDone;
    _sentenceDone = null;
    if (pending != null && !pending.isCompleted) pending.complete();
    _isPlaying = false;
    final oldStop = _pendingStop;
    if (oldStop != null) {
      try {
        await oldStop;
      } catch (_) {}
      if (identical(_pendingStop, oldStop)) _pendingStop = null;
    }
    await _stopEnginesOnly();
    // 停了才删：云端 TTS 的 mp3 只是播放中转，留着会在缓存目录里堆垃圾。
    try {
      await _currentTtsFile?.delete();
    } catch (_) {}
    _currentTtsFile = null;
  }

  /// 过滤 Markdown 标记与代码块，生成自然口语朗读文本
  String _cleanMarkdownForSpeech(String text) {
    /**
     * ⚠️ 2026-11-18：整体兜底 try/catch。
     *
     * 教训：上一版在这里用了 `(?m)` 内联标志写正则，而 **Dart 的 RegExp 不支持它**
     * （只认 `multiLine: true` 命名参数）—— 于是每次朗读都抛
     * `FormatException: Invalid group`。这个异常从 `speak()` 一路冒到调用方，
     * 把 `await` 打断，UI 永久停在「正在播报试听」，两端都表现为「没声音、
     * 也不报错」，查了很久才落到这里。
     *
     * 清理失败本身不该让整条朗读失败 —— 原文直接拿去念，最坏是念出几个符号，
     * 也比彻底没声、界面卡死强。
     */
    try {
      return _doCleanMarkdownForSpeech(text);
    } catch (e) {
      debugPrint('[Tts] 清理 Markdown 失败，退回原文: $e');
      return text.trim();
    }
  }

  String _doCleanMarkdownForSpeech(String text) {
    String t = text;
    // 去除代码块 ```...```
    t = t.replaceAll(RegExp(r'```[\s\S]*?```'), ' [代码块省略] ');
    // 去除行内代码 `...`
    t = t.replaceAllMapped(RegExp(r'`([^`]+)`'), (m) => m[1] ?? '');
    // 去除 Markdown 标题 #, ##, ###
    t = t.replaceAll(RegExp(r'#+\s*'), '');
    // 去除加粗/斜体 **text** or *text*
    t = t.replaceAllMapped(RegExp(r'\*\*([^*]+)\*\*'), (m) => m[1] ?? '');
    t = t.replaceAllMapped(RegExp(r'\*([^*]+)\*'), (m) => m[1] ?? '');
    // 去除链接 [text](url) -> text
    t = t.replaceAllMapped(RegExp(r'\[([^\]]+)\]\([^)]+\)'), (m) => m[1] ?? '');
    // 列表符号 / 引用符 / 分隔线 / 表格竖线 —— 这些也会被逐字朗读出来
    t = t.replaceAll(RegExp(r'^[ \t]{0,3}[-*+][ \t]+', multiLine: true), '');
    t = t.replaceAll(RegExp(r'^[ \t]{0,3}>[ \t]?', multiLine: true), '');
    // ⚠️ 2026-11-18：分隔线清理踩了两个坑，都记在这儿别再犯：
    //
    // ① 最初写成 `^\s*([-*_])\s*\1\s*\1[\s\-*_]*$` —— 三个 `\s*` 叠加，
    //    回溯爆炸。
    // ② 改成 `^\s*(?:-{3,}|...)\s*$` 之后仍然慢（3000 个连续空行耗时 **1085 ms**）。
    //    真凶是 **`\s` 匹配换行符** —— `^\s*` 会把后续所有空行一起吃掉、
    //    然后失败回溯，每个行首重试一遍，复杂度 O(n²)。
    //
    // 现在一律用 `[ \t]`（**不含换行**），只在本行内匹配。
    t = t.replaceAll(RegExp(r'^[ \t]*(?:-{3,}|\*{3,}|_{3,})[ \t]*$', multiLine: true), '');
    t = t.replaceAll('|', '，');
    // 去除多余空行
    t = t.replaceAll(RegExp(r'\n+'), '，');
    return t.trim();
  }
}

/// 流式朗读的切句缓冲。
///
/// 输入是模型吐出的不完整增量，输出是已经满足句末标点（。！？；!?;.\n 等）的完整句子；
/// 半句留在缓冲里等下一次增量，结束时 [flush] 把尾巴也吐出来。
/// 围栏代码块（```...```）整段丢弃，未闭合的围栏留在缓冲里等后续 chunk，避免把代码念出来。
/// 每句都会过 [clean]（通常是 `_cleanMarkdownForSpeech`），过滤后为空的句子不返回。
class TtsStreamSentenceBuffer {
  TtsStreamSentenceBuffer({String Function(String)? clean})
      : _clean = clean ?? ((s) => s);

  final String Function(String) _clean;
  String _pending = '';

  List<String> add(String delta) {
    if (delta.isNotEmpty) _pending += delta;
    return _drain(finalFlush: false);
  }

  List<String> flush() {
    final out = _drain(finalFlush: true);
    _pending = '';
    return out;
  }

  List<String> _drain({required bool finalFlush}) {
    var work = _pending;
    if (work.isEmpty) return const <String>[];

    // 完整围栏代码块直接去掉；未闭合的围栏留到下一批增量（不吐出半段代码）。
    work = work.replaceAll(RegExp(r'```[\s\S]*?```'), '\n');
    final openFence = work.indexOf('```');
    var hold = '';
    if (openFence >= 0) {
      hold = work.substring(openFence);
      work = work.substring(0, openFence);
    }

    final out = <String>[];
    var start = 0;
    for (var i = 0; i < work.length; i++) {
      final ch = work[i];
      if (ch == '\n' || ch == '\r') {
        if (i > start) _emit(out, work.substring(start, i));
        start = i + 1;
        continue;
      }
      var boundary = '。！？；!?;'.contains(ch);
      if (ch == '.') {
        final next = i + 1 < work.length ? work[i + 1] : '';
        final prev = i > 0 ? work[i - 1] : '';
        final nextIsSpace = next.isNotEmpty && RegExp(r'\s').hasMatch(next);
        final prevIsDigit = prev.isNotEmpty && RegExp(r'\d').hasMatch(prev);
        if (finalFlush && next.isEmpty) boundary = true;
        if (nextIsSpace && !prevIsDigit) boundary = true;
      }
      if (!boundary) continue;
      var end = i + 1;
      while (end < work.length && '。！？；!?;.…'.contains(work[end])) {
        end++;
      }
      _emit(out, work.substring(start, end));
      start = end;
      i = end - 1;
    }

    final tail = work.substring(start);
    if (finalFlush) {
      if (tail.trim().isNotEmpty) _emit(out, tail);
      _pending = ''; // 未闭合代码围栏在结束时丢弃
    } else {
      _pending = tail + hold;
    }
    return out;
  }

  void _emit(List<String> out, String raw) {
    if (raw.trim().isEmpty) return;
    try {
      final cleaned = _clean(raw).trim();
      if (cleaned.isNotEmpty) out.add(cleaned);
    } catch (_) {
      out.add(raw.trim());
    }
  }
}
