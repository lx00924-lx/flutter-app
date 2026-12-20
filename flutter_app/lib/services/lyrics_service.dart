import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';

import '../models/music_track.dart';
import 'music_cache_service.dart';
import 'text_encoding_service.dart';

/// 歌词里的一段「词块」。只有增强型 LRC（A2）才有逐字时间。
class LyricWord {
  const LyricWord({required this.start, required this.text});

  final Duration start;
  final String text;
}

/// 一行歌词。
class LyricLine {
  const LyricLine({
    required this.start,
    required this.text,
    this.words = const <LyricWord>[],
  });

  /// 这一行开始唱的时刻。
  final Duration start;

  /// 整行文本（已去掉所有时间标签）。
  final String text;

  /// 增强型 LRC 的逐字时间；空表示只有行级时间。
  final List<LyricWord> words;

  bool get hasWords => words.length > 1;
}

/// 一份歌词。
class Lyrics {
  const Lyrics({
    required this.lines,
    this.title,
    this.artist,
    this.offset = Duration.zero,
    this.sourcePath,
    this.error,
  });

  static const Lyrics empty = Lyrics(lines: <LyricLine>[]);

  /// 读取失败的明确原因（如「不是 UTF-8 编码」）。null 表示没出错 ——
  /// 「本来就没有歌词」也是 null，那是正常状态，不算失败。
  final String? error;

  /// 按时间升序。
  final List<LyricLine> lines;

  final String? title;
  final String? artist;

  /// LRC 的 `[offset:...]`。正数表示歌词**提前**显示，已按此修正各行的 start。
  final Duration offset;

  /// 从哪个文件读来的（本地文件 / 缓存目录）；手动导入时也记着。
  final String? sourcePath;

  bool get isEmpty => lines.isEmpty;

  int get length => lines.length;
}

/// 歌词的读取、解析与导入。
///
/// ## 歌词从哪来
///
/// 现在是**伴生文件**，不做在线搜索（用户 2026-11-29 明确「歌全靠他手动添加，
/// 不能搜歌」，歌词同属这一类，不引第三方歌词源）：
///
/// - 本地曲目：音频旁边的同名 `.lrc`（`song.mp3` → `song.lrc`）
/// - 服务器曲目（2026-12-13 起）：歌词存在服务端 `music_tracks` 同一行，
///   查找链 = 本地缓存（`lyrics_<serverId>.lrc`）→ 列表说 hasLyrics 才 GET → 落盘。
///   旧版按 `sha256` 命名的本地缓存（`<sha256>.lrc`）仍会被读到，不丢历史导入。
/// - 本地曲目：同名 `.lrc` 之外，还会读用户在 App 里手动选过并记住的路径。
///
/// 读不到就返回 [Lyrics.empty]，界面显示「暂无歌词」—— 不猜、不编。
class LyricsService {
  LyricsService._();

  static final LyricsService instance = LyricsService._();

  /// 以「轨道 id + 文件修改时间」为键的缓存。
  ///
  /// 只用 id 不够：用户可能刚把 `.lrc` 换掉，同一个 id 内容变了。
  /// 用 id 会把旧歌词一直端出来，看着像「导入没生效」。
  final Map<String, _CacheEntry> _cache = <String, _CacheEntry>{};

  /// 读某个曲目的歌词。读不到返回 [Lyrics.empty]；读坏了返回带 [Lyrics.error] 的空歌词。
  ///
  /// - [serverHasLyrics]：云端曲目在服务器上有没有歌词（随列表回来）。false 时
  ///   **不发请求**，直接判无歌词。
  /// - [fetchServer]：拉服务器歌词正文（provider 带着账号传进来）。
  /// - [pickedLocalPath]：本地曲目被用户手动选过的 `.lrc` 路径。
  /// - [onPickedPathMissing]：上面那个路径的文件没了 → 让调用方清掉映射。
  Future<Lyrics> loadFor(
    MusicTrack track, {
    bool serverHasLyrics = false,
    Future<String?> Function()? fetchServer,
    String? pickedLocalPath,
    void Function()? onPickedPathMissing,
  }) async {
    if (kIsWeb) return Lyrics.empty;

    String? path;
    if (track.isServer) {
      // ① 本地缓存（新命名优先，再看旧版 sha256 命名）
      final cachePath = await _sidecarPathFor(track);
      final legacy = await _legacyServerCachePath(track);
      if (cachePath != null && await File(cachePath).exists()) {
        path = cachePath;
      } else if (legacy != null && await File(legacy).exists()) {
        path = legacy;
      } else if (serverHasLyrics && fetchServer != null && cachePath != null) {
        // ② 服务器说有 → GET → 落盘缓存。网络错误交给外层 catch，不伪装成无歌词。
        try {
          final lrc = await fetchServer();
          if (lrc != null) {
            await File(cachePath).writeAsString(lrc, encoding: utf8);
            path = cachePath;
          }
        } catch (e) {
          debugPrint('[lyrics] 拉服务器歌词失败 ${track.serverId}: $e');
          return const Lyrics(lines: <LyricLine>[], error: '歌词下载失败，请检查网络后重试');
        }
      }
      // ③ hasLyrics == false：什么都不做，下面按无歌词返回。
    } else {
      // ① 同目录同名 .lrc
      final sidecar = await _sidecarPathFor(track);
      if (sidecar != null && await File(sidecar).exists()) {
        path = sidecar;
      } else if (pickedLocalPath != null && pickedLocalPath.isNotEmpty) {
        // ② 用户选过的路径；文件没了就安静回退并清映射。
        if (await File(pickedLocalPath).exists()) {
          path = pickedLocalPath;
        } else {
          onPickedPathMissing?.call();
        }
      }
    }

    if (path == null) {
      _cache.remove(track.id);
      return Lyrics.empty;
    }

    File file = File(path);
    if (!await file.exists()) {
      _cache.remove(track.id);
      return Lyrics.empty;
    }

    final stamp = (await file.stat()).modified.millisecondsSinceEpoch;
    final hit = _cache[track.id];
    if (hit != null && hit.stamp == stamp) return hit.lyrics;

    try {
      final bytes = await file.readAsBytes();
      final text = await _decodeBytes(bytes);
      final lyrics = parse(text, sourcePath: path);
      _cache[track.id] = _CacheEntry(stamp: stamp, lyrics: lyrics);
      return lyrics;
    } on LyricsEncodingException catch (e) {
      // 编码不对要明确告诉用户，不能吞成「暂无歌词」或一屏乱码。
      _cache.remove(track.id);
      return Lyrics(lines: const <LyricLine>[], sourcePath: path, error: e.message);
    } catch (e) {
      // 读坏了不该让播放页崩：返回空歌词，只在调试日志里留一句。
      debugPrint('[lyrics] 读取失败 $path: $e');
      _cache.remove(track.id);
      return Lyrics.empty;
    }
  }

  /// 伴生 `.lrc` 应该放哪 —— 导入时用这个路径写。
  Future<String?> sidecarPathFor(MusicTrack track) => _sidecarPathFor(track);

  /// 手动导入：让用户挑一个 `.lrc`，拷到伴生位置，然后清缓存重新读。
  ///
  /// 返回导入后的歌词；用户取消或失败返回 null。
  Future<Lyrics?> importFor(MusicTrack track, String sourceLrcPath) async {
    final target = await _sidecarPathFor(track);
    if (target == null) return null;
    try {
      await File(sourceLrcPath).copy(target);
      _cache.remove(track.id);
    } catch (e) {
      debugPrint('[lyrics] 导入失败 $sourceLrcPath -> $target: $e');
      return null;
    }
    // 读放在 try 外面：loadFor 自己已经吞掉读失败并返回 empty，
    // 再包一层 try 会让「拷成功但读失败」被误报成「导入失败」。
    return loadFor(track);
  }

  /// 清掉某首歌的歌词（「删除歌词」按钮用）。
  ///
  /// 云端曲目有两份本地缓存：新的 `lyrics_<serverId>.lrc` 和旧版按 sha256 命名的
  /// `<key>.lrc`，而 [loadFor] 在找不到新命名那份时会**回退读旧版**。
  /// 只删新命名那份，删完再读歌词又冒出来 —— 和「只删本地不删服务器」是同一种假成功
  /// （2026-12-15 一起修）。
  Future<bool> removeFor(MusicTrack track) async {
    final path = await _sidecarPathFor(track);
    if (path == null) return false;
    final targets = <String>[path];
    final legacy = await _legacyServerCachePath(track);
    if (legacy != null && legacy != path) targets.add(legacy);
    var ok = true;
    for (final p in targets) {
      try {
        final f = File(p);
        if (await f.exists()) await f.delete();
      } catch (e) {
        debugPrint('[lyrics] 删除失败 $p: $e');
        ok = false;
      }
    }
    // 缓存条目无论文件删没删干净都要丢：留着它，界面就会继续显示已删掉的歌词。
    _cache.remove(track.id);
    return ok;
  }

  /// 把一段 `.lrc` 字节解成文本（上传前的编码检查也走这里）。
  /// UTF-8 优先，失败后由平台解 GB18030；两者都失败抛 [LyricsEncodingException]。
  Future<String> decodeLrcBytes(Uint8List bytes) => _decodeBytes(bytes);

  /// 直接把文本写进云端曲目的本地缓存（上传成功 / 「只在本设备使用」时用）。
  Future<bool> writeServerCache(MusicTrack track, String lrc) async {
    final target = await _sidecarPathFor(track);
    if (target == null || !track.isServer) return false;
    try {
      await File(target).writeAsString(lrc, encoding: utf8);
      _cache.remove(track.id);
      return true;
    } catch (e) {
      debugPrint('[lyrics] 写缓存失败 $target: $e');
      return false;
    }
  }

  Future<String?> _legacyServerCachePath(MusicTrack track) async {
    if (!track.isServer) return null;
    final dir = await MusicCacheService.instance.directory();
    final key = MusicCacheService.instance.keyOf(track);
    return '${dir.path}${Platform.pathSeparator}$key.lrc';
  }

  Future<String?> _sidecarPathFor(MusicTrack track) async {
    if (track.isServer) {
      // 缓存目录是 Android/Windows 都有的（Windows 上只是不拿它做播放缓存）。
      // 2026-12-13 起按 serverId 命名：歌词的权威键就是服务端曲目 id。
      final dir = await MusicCacheService.instance.directory();
      if (track.serverId.isEmpty) return null;
      return '${dir.path}${Platform.pathSeparator}lyrics_${track.serverId}.lrc';
    }
    final audio = track.path;
    if (audio.isEmpty) return null;
    final sep = audio.lastIndexOf(Platform.pathSeparator);
    final dot = audio.lastIndexOf('.');
    final stem = dot > sep ? audio.substring(0, dot) : audio;
    return '$stem.lrc';
  }

  /// 把 LRC 字节解成文本。
  ///
  /// 先去掉 UTF-8 BOM（Windows 记事本存出来的都有，留着会让第一个 `[ti:]`
  /// 标签解析不出来），再按**严格** UTF-8 解；失败后按 GB18030 兜底（#75，
  /// 2026-12-20：Dart 没码表，走平台自带编码库，不引第三方包）；两者都解不动
  /// 才抛 [LyricsEncodingException]，由 [loadFor] 接住转成带 error 的空歌词
  /// （不会把播放页带崩，也不会用 `allowMalformed` 吐一屏 `�`）。
  Future<String> _decodeBytes(Uint8List bytes) async {
    var data = bytes;
    if (data.length >= 3 &&
        data[0] == 0xEF &&
        data[1] == 0xBB &&
        data[2] == 0xBF) {
      data = data.sublist(3);
    }
    try {
      return utf8.decode(data);
    } on FormatException {
      final gbk = await TextEncodingService.decodeGbkBytes(data);
      if (gbk != null && gbk.isNotEmpty) {
        debugPrint('[lyrics] 不是 UTF-8，已按 GBK/GB18030 解码');
        return gbk;
      }
      debugPrint('[lyrics] 既不是合法 UTF-8 也不是 GBK，明确拒绝');
      throw const LyricsEncodingException(
          '这个歌词文件不是 UTF-8 或 GBK 编码，暂时无法显示');
    }
  }
}

/// `.lrc` 不是 UTF-8。单独一个类型，好让调用方把它和「文件读不了」区分开。
class LyricsEncodingException implements Exception {
  const LyricsEncodingException(this.message);
  final String message;
  @override
  String toString() => message;
}

class _CacheEntry {
  const _CacheEntry({required this.stamp, required this.lyrics});
  final int stamp;
  final Lyrics lyrics;
}

/// 时间标签：`[mm:ss]`、`[mm:ss.xx]`、`[mm:ss.xxx]`、`[mm:ss:xx]`。
final RegExp _lineTimeRe = RegExp(r'\[(\d{1,3}):(\d{1,2})(?:[.:](\d{1,3}))?\]');

/// 元信息标签：`[ti:...]`、`[offset:+200]` 这类（键必须是字母）。
final RegExp _tagRe = RegExp(r'^\[([a-zA-Z]+):(.*)\]$');

/// 增强型 LRC 的逐字标签：`<mm:ss.xx>`。
final RegExp _wordTimeRe = RegExp(r'<(\d{1,3}):(\d{1,2})(?:[.:](\d{1,3}))?>');

/// 把 LRC 文本解析成 [Lyrics]。
///
/// 兼容三种常见写法：
/// 1. 普通 LRC —— 一行一个时间标签；
/// 2. 一行挂多个时间标签（副歌复用同一句）；
/// 3. 增强型 LRC（A2）—— 行内还有 `<mm:ss.xx>` 逐字时间。
///
/// 解析是纯函数，不碰文件系统 —— 方便单测，也方便以后从服务端拿文本进来。
Lyrics parse(String raw, {String? sourcePath}) {
  String? title;
  String? artist;
  var offset = Duration.zero;
  final collected = <_RawLine>[];

  for (final line in const LineSplitter().convert(raw)) {
    final trimmed = line.trim();
    if (trimmed.isEmpty) continue;

    // 纯元信息行（整行只有一个 [key:value]）
    final tag = _tagRe.firstMatch(trimmed);
    if (tag != null) {
      final key = tag.group(1)!.toLowerCase();
      final value = tag.group(2)!.trim();
      switch (key) {
        case 'ti':
          title = value.isEmpty ? null : value;
        case 'ar':
          artist = value.isEmpty ? null : value;
        case 'offset':
          final ms = int.tryParse(value.replaceAll('+', ''));
          if (ms != null) offset = Duration(milliseconds: ms);
      }
      continue;
    }

    final matches = _lineTimeRe.allMatches(trimmed).toList();
    if (matches.isEmpty) continue;

    // 行文本 = 把行首连续的时间标签全部切掉之后剩下的部分。
    // 不能直接用 lastIndex 之后的子串：标签可能夹在中间（写错的文件也有），
    // 所以按「所有标签都删掉」处理更稳。
    final text = trimmed.replaceAll(_lineTimeRe, '').trim();
    final words = _parseWords(text);

    for (final m in matches) {
      final start = _durationFromMatch(m);
      if (start == null) continue;
      collected.add(_RawLine(
        start: start,
        text: _stripWordTags(text),
        words: words,
      ));
    }
  }

  if (collected.isEmpty) {
    return Lyrics(lines: const <LyricLine>[], sourcePath: sourcePath, title: title, artist: artist);
  }

  // offset 是「正数让歌词提前」（LRC 规范/主流实现；#88 2026-12-20 复核不是 bug），
  // 所以要从每行时间上减掉。
  final shift = offset;
  final lines = collected
      .map((r) => LyricLine(
            start: r.start - shift,
            text: r.text,
            words: r.words.isEmpty
                ? const <LyricWord>[]
                : r.words
                    .map((w) => LyricWord(
                          start: w.start - shift,
                          text: w.text,
                        ))
                    .toList(growable: false),
          ))
      .toList();

  // 同一个时间点被重复写了（多标签行 + 同内容）就去重，避免界面上同一句闪两下。
  lines.sort((a, b) => a.start.compareTo(b.start));
  final deduped = <LyricLine>[];
  for (final line in lines) {
    if (deduped.isNotEmpty &&
        deduped.last.start == line.start &&
        deduped.last.text == line.text) {
      continue;
    }
    deduped.add(line);
  }

  // start 可能被 offset 推到负数（offset 很大时），钳到 0，否则界面算 index 会出错。
  final normalized = deduped
      .map((l) => l.start.isNegative
          ? LyricLine(
              start: Duration.zero,
              text: l.text,
              words: l.words
                  .map((w) => LyricWord(
                      start: w.start.isNegative ? Duration.zero : w.start,
                      text: w.text))
                  .toList(growable: false))
          : l)
      .toList(growable: false);

  return Lyrics(
    lines: normalized,
    title: title,
    artist: artist,
    offset: offset,
    sourcePath: sourcePath,
  );
}

/// 解析行内的 `<mm:ss.xx>` 逐字时间，并切出每个词块。
///
/// 返回的是**相对行首的绝对时间**（已带行内标签里的分钟秒）。
List<LyricWord> _parseWords(String textWithTags) {
  final matches = _wordTimeRe.allMatches(textWithTags).toList();
  if (matches.length < 2) return const <LyricWord>[];

  final words = <LyricWord>[];
  for (var i = 0; i < matches.length; i++) {
    final m = matches[i];
    final start = _durationFromMatch(m);
    if (start == null) continue;
    final from = m.end;
    final to = i + 1 < matches.length ? matches[i + 1].start : textWithTags.length;
    final chunk = textWithTags.substring(from, to);
    if (chunk.isEmpty) continue;
    words.add(LyricWord(start: start, text: chunk));
  }
  return words;
}

/// 把 `<mm:ss.xx>` 标签从文本里去掉，只留词。
String _stripWordTags(String text) => text.replaceAll(_wordTimeRe, '').trim();

Duration? _durationFromMatch(RegExpMatch m) {
  final minutes = int.tryParse(m.group(1) ?? '');
  final seconds = int.tryParse(m.group(2) ?? '');
  if (minutes == null || seconds == null) return null;
  final fracRaw = m.group(3);
  var millis = 0;
  if (fracRaw != null && fracRaw.isNotEmpty) {
    // 小数部分按「位数」换算成毫秒，不能一律乘 10 ——
    // `.5` 是一位（0.5 秒 = 500ms），`.50` 是两位（百分秒 = 500ms），
    // `.500` 是三位（毫秒 = 500ms）。之前只分了「>=3 位」和「其他」两支，
    // 于是 `.5` 被算成 50ms，整首歌的歌词会**偏前半秒**，
    // 而且这种错很难看出来（人耳对半秒的错位只感觉「有点不对」）。
    // 单元测试抓到了这一条（2026-11-30）。
    final value = int.tryParse(fracRaw) ?? 0;
    millis = switch (fracRaw.length) {
      1 => value * 100,
      2 => value * 10,
      _ => value,
    };
  }
  return Duration(minutes: minutes, seconds: seconds, milliseconds: millis);
}

class _RawLine {
  const _RawLine({required this.start, required this.text, required this.words});
  final Duration start;
  final String text;
  final List<LyricWord> words;
}

/// 给定播放位置，算出「现在唱到第几行」。
///
/// ## 为什么必须只有一份
///
/// 这段逻辑原本在三处各写了一遍：`LyricsView._activeIndex`（App 内歌词的高亮）、
/// `DesktopLyricsService.sync`（浮窗显示哪两行）、`currentLyricLine`（给调用方的
/// 便捷入口）。三份拷贝长得一模一样，但**改一处不会带动另两处** ——
/// 那正是「App 里唱到第三句、桌面上是第二句」这类问题的来源：两边都没错，
/// 只是算法漂了。
///
/// ## 边界规则的约定（别改，改了三个调用方一起变）
///
/// - 返回 `-1` 表示「还没唱到第一句」（位置早于所有行的时间）；
/// - 否则返回**最后一个** `start <= position` 的行下标；
/// - 空歌词返回 `-1`。
///
/// 调用方想「还没开始时显示第一句」就自己把 `-1` 折叠成 `0` —— 这个折叠
/// 是**展示决定**，不是查找结果，不该塞进这里（浮窗要预览、高亮不要）。
int activeLyricIndex(Lyrics lyrics, Duration position) {
  final lines = lyrics.lines;
  if (lines.isEmpty) return -1;
  final ms = position.inMilliseconds;
  // 线性扫到头。歌词最多几百行，每帧 O(n) 比维护二分状态安全得多。
  var idx = -1;
  for (var i = 0; i < lines.length; i++) {
    if (lines[i].start.inMilliseconds <= ms) {
      idx = i;
    } else {
      break;
    }
  }
  return idx;
}
