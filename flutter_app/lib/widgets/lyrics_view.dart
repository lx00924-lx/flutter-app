import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';

import '../services/lyrics_service.dart';
import '../utils/app_colors.dart';

/// App 内的滚动歌词。
///
/// ## 时钟只认播放器
///
/// 这里**不自己走定时器**推进「当前唱到哪」—— 位置一律由外部传进来的
/// [position] 决定（`MusicPlayerProvider.position`，从 `positionStream` 来）。
/// 自己再算一遍的话，暂停时歌词还在爬、拖动进度条时对不上，看起来就像
/// 「歌词和声音不同步」，而那是两个时钟打架，不是歌词本身错。
///
/// ## 高亮怎么算
///
/// - 行级：找 `start <= position` 里最后一行；
/// - 字级：只有增强型 LRC（行内有 `<mm:ss.xx>`）才有 [LyricLine.hasWords]，
///   这时再在该行里找当前词块，把它之前的字染实、之后的字留淡。
///
/// 两级共用同一个 [position]，所以行和字永远对得上。
class LyricsView extends StatefulWidget {
  const LyricsView({
    super.key,
    required this.lyrics,
    required this.position,
    this.activeIndexOverride,
    this.onSeek,
    this.emptyPlaceholder,
    this.textAlign = TextAlign.center,
    this.compact = false,
  });

  final Lyrics lyrics;

  /// 当前播放位置。**必须来自真实播放器**，不要自己造。
  final Duration position;

  /// 2026-12-19：native 模式下由原生服务算出的当前行下标；null 才用 [position] 自己算。
  final int? activeIndexOverride;

  /// 「从这一句开始播放」：传给右侧播放按钮的回调（2026-12-16 晚新交互）。
  ///
  /// ⚠️ **不再是「点歌词行就跳过去」** —— 单击歌词行原样冒泡给外层
  /// （`_LyricsScreen` 的 GestureDetector 会返回沉浸页）。只有用户手动把歌词
  /// 滚到某处（浏览模式）后，那一行右侧出现播放按钮，点按钮才以该行
  /// [LyricLine.start] 调这里。传 null 表示只读，不显示该按钮。
  final ValueChanged<Duration>? onSeek;

  final String? emptyPlaceholder;

  final TextAlign textAlign;

  /// 紧凑模式：桌面歌词 / 小窗用，行距和字号都收一档。
  final bool compact;

  @override
  State<LyricsView> createState() => _LyricsViewState();
}

class _LyricsViewState extends State<LyricsView> {
  final ScrollController _controller = ScrollController();

  /// 上一次滚到的行索引。只有**换行**才滚 —— 按 position 每帧滚会把用户
  /// 正在手动翻的页面拽回去（列表页那条「别抢用户正在翻历史」同一个道理）。
  int _lastScrolledIndex = -1;

  /// 用户手动翻歌词后进入浏览模式：不自动跟随当前播放行（2026-12-16 晚）。
  ///
  /// 浏览模式期间，播放行变化也不会把用户拽回去；右侧出现「从这句播放」按钮。
  /// **3 秒无操作**自动回到当前播放行并恢复跟随（所有者 2026-12-16 晚更正为 3s）。
  bool _browsing = false;
  int _browseIndex = -1;
  Timer? _browseTimer;
  static const Duration _browseResumeAfter = Duration(seconds: 3);

  /// 一行大概多高（含 padding）。自动滚动按它估位置 ——
  /// 用 `RenderBox` 精确测每行代价太大，而歌词行高是均匀的。
  static const double _lineExtent = 44;
  static const double _compactLineExtent = 30;

  double get _extent => widget.compact ? _compactLineExtent : _lineExtent;

  @override
  void initState() {
    super.initState();
    // 首帧就得定位到「正在唱的那一句」。
    //
    // ⚠️ 这是个真 bug 的修法（2026-11-30 复查时发现）：之前只有
    // `didUpdateWidget` 里会滚，而**打开面板那一刻 position 并没有变化**，
    // 所以第一次打开歌词面板永远停在第一句 —— 唱到副歌时点开歌词，
    // 看到的是「第一句」，得像翻页一样自己往下滑。而播放到下一句之后
    // 才突然跳过去，看起来像「歌词延迟了一句」。
    //
    // 用 postFrameCallback 是因为 initState 里 `_controller.hasClients`
    // 还是 false（ListView 还没布局），那时滚是空操作。
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _jumpToActive(animate: false);
    });
  }

  @override
  void didUpdateWidget(covariant LyricsView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.lyrics != widget.lyrics) {
      _lastScrolledIndex = -1;
      _browseTimer?.cancel();
      _browseTimer = null;
      _browsing = false;
      _browseIndex = -1;
      // 换了歌词（切歌）也要立刻定位，理由同上。
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        _jumpToActive(animate: false);
      });
      return;
    }
    _followIfNeeded();
  }

  /// 立刻跳到当前行（不带动画）。首帧/切歌用 —— 那时候动画反而像卡了一下。
  void _jumpToActive({required bool animate}) {
    final idx = _activeIndex;
    if (idx < 0 || !_controller.hasClients) return;
    _lastScrolledIndex = idx;
    final viewport = _controller.position.viewportDimension;
    // ⚠️ 必须加上 ListView 顶部的 padding（= _extent * 3，见 build 里的
    // `padding: EdgeInsets.symmetric(vertical: _extent * 3)`）。
    //
    // 漏掉它的话，滚动目标会**整体偏低三行的位置**：唱到第 N 句时，屏幕中线
    // 落在第 N+3 句上 —— 看起来像「歌词比声音慢三句」，而实际上时钟是对的，
    // 是滚动的基准点错了。这个偏差在列表前部还因为 `clamp(0)` 被藏住，
    // 越往后越明显（2026-11-30 复查发现的）。
    final target = _extent * 3 + idx * _extent - viewport / 2 + _extent / 2;
    final max = _controller.position.maxScrollExtent;
    final clamped = target.clamp(0.0, max <= 0 ? 0.0 : max);
    if (animate) {
      _controller.animateTo(clamped,
          duration: const Duration(milliseconds: 320),
          curve: Curves.easeOutCubic);
    } else {
      _controller.jumpTo(clamped);
    }
  }

  /// 当前唱到第几行。**算法在 `activeLyricIndex` 里，只有那一份** ——
  /// 桌面歌词浮窗用的是同一条。这里只负责把位置传进去。
  int get _activeIndex {
    final override = widget.activeIndexOverride;
    if (override != null) {
      // 原生刚换歌时可能短暂还是上一首的行号；夹到当前歌词列表范围内，绝不 RangeError。
      return override.clamp(-1, widget.lyrics.lines.length - 1).toInt();
    }
    return activeLyricIndex(widget.lyrics, widget.position);
  }

  void _followIfNeeded() {
    // 用户正在翻的地方，播放进度每换一句都不许把视图拽回去。
    if (_browsing) return;
    final idx = _activeIndex;
    if (idx < 0 || idx == _lastScrolledIndex) return;
    _lastScrolledIndex = idx;
    if (!_controller.hasClients) return;
    // 把当前行滚到视口中线附近，而不是顶端 —— 唱着的那句在中间，
    // 上下都有照应，比贴顶好看，也不用每行都跳一屏。
    _jumpToActive(animate: true);
  }

  /// 用户手动翻歌词（触摸拖动 / 鼠标滚轮）→ 进入浏览模式并重新计时。
  ///
  /// 计时器是单独的：不能只在「播放行变了」才检查 —— 用户停在两句之间不动、
  /// 或者歌暂停时播放行根本不变，旧逻辑就永远不会恢复跟随。
  void _markUserBrowsing() {
    if (!mounted) return;
    _browseTimer?.cancel();
    _browseTimer = Timer(_browseResumeAfter, _resumeFollowing);
    if (!_browsing) setState(() => _browsing = true);
    _syncBrowseIndex();
  }

  /// 浏览模式下，视口中线对着哪一句。列表行高固定（[_extent]），
  /// 顶部还有 `_extent * 3` 的留白 —— 算索引时都要扣掉。
  void _syncBrowseIndex() {
    if (!_controller.hasClients) return;
    final lines = widget.lyrics.lines;
    if (lines.isEmpty) return;
    final pos = _controller.position;
    final raw = (pos.pixels +
            pos.viewportDimension / 2 -
            _extent * 3 -
            _extent / 2) /
        _extent;
    final idx = raw.round().clamp(0, lines.length - 1).toInt();
    if (idx != _browseIndex) setState(() => _browseIndex = idx);
  }

  /// 回到当前播放行并恢复自动跟随：3 秒无操作自动调，点右侧播放按钮也调。
  void _resumeFollowing() {
    _browseTimer?.cancel();
    _browseTimer = null;
    if (!mounted) return;
    if (_browsing || _browseIndex != -1) {
      setState(() {
        _browsing = false;
        _browseIndex = -1;
      });
    }
    _jumpToActive(animate: true);
  }

  /// 右侧播放按钮：从视口中线那句开始播放；之后恢复跟随。
  void _playFromBrowseLine() {
    final lines = widget.lyrics.lines;
    if (_browseIndex < 0 || _browseIndex >= lines.length) return;
    widget.onSeek?.call(lines[_browseIndex].start);
    _resumeFollowing();
  }

  @override
  void dispose() {
    _browseTimer?.cancel();
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final lines = widget.lyrics.lines;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final accent = isDark ? const Color(0xFF7DD3FC) : const Color(0xFF0284C7);

    if (lines.isEmpty) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 32),
          child: Text(
            widget.emptyPlaceholder ?? '暂无歌词',
            textAlign: TextAlign.center,
            style: TextStyle(
              fontSize: widget.compact ? 12 : 14,
              color: AppColors.faint(context),
            ),
          ),
        ),
      );
    }

    final active = _activeIndex;
    final baseSize = widget.compact ? 14.0 : 17.0;
    final browseLine = (_browsing &&
            widget.onSeek != null &&
            _browseIndex >= 0 &&
            _browseIndex < lines.length)
        ? lines[_browseIndex]
        : null;

    return LayoutBuilder(
      builder: (context, constraints) => Stack(
        children: [
          Positioned.fill(
            child: Listener(
              // 鼠标滚轮不产生 dragDetails，单独从 pointer signal 认。
              onPointerSignal: (event) {
                if (event is PointerScrollEvent) _markUserBrowsing();
              },
              child: NotificationListener<ScrollNotification>(
                onNotification: (n) {
                  // 只认「用户拖出来的」通知。程序自己 animateTo 也会发 ScrollUpdate，
                  // 不筛的话自动跟随会被自己误判成用户操作，然后就不跟了。
                  if ((n is ScrollStartNotification &&
                          n.dragDetails != null) ||
                      (n is ScrollUpdateNotification &&
                          n.dragDetails != null)) {
                    _markUserBrowsing();
                  } else if (n is ScrollUpdateNotification && _browsing) {
                    // 鼠标滚轮 / 惯性滑行的帧没有 dragDetails，仍要更新
                    // 视口中线对着哪一句（右侧播放按钮跟着它走）。
                    _syncBrowseIndex();
                  }
                  return false;
                },
                child: ListView.builder(
                  controller: _controller,
                  // 上下留白：让第一行和最后一行也能滚到中间来。
                  padding: EdgeInsets.symmetric(vertical: _extent * 3),
                  itemExtent: _extent,
                  itemCount: lines.length,
                  itemBuilder: (context, i) {
                    final line = lines[i];
                    final isActive = i == active;
                    final isBrowse = _browsing && i == _browseIndex;
                    final distance =
                        (i - (active < 0 ? 0 : active)).abs().toDouble();

                    // 离当前行越远越淡 —— 不做渐变到 0，否则远处歌词看不见会像空的。
                    final opacity = isActive
                        ? 1.0
                        : math.max(0.28, 0.72 - distance * 0.10).toDouble();

                    // ⚠️ 这里**不放 GestureDetector**（2026-12-16 晚）：
                    // 单击歌词行要冒泡到外层歌词页的 GestureDetector → 返回沉浸页。
                    // 从某句播放只走右侧那个按钮（browse 模式才出现）。
                    return Center(
                      child: Padding(
                        padding: EdgeInsets.symmetric(
                            horizontal: widget.compact ? 8 : 20),
                        child: isActive && line.hasWords
                            ? _WordHighlightLine(
                                line: line,
                                position: widget.position,
                                fontSize: baseSize,
                                accent: accent,
                                textAlign: widget.textAlign,
                              )
                            : Text(
                                line.text.isEmpty ? '· · ·' : line.text,
                                textAlign: widget.textAlign,
                                maxLines: 2,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontSize: baseSize,
                                  height: 1.3,
                                  fontWeight: isActive || isBrowse
                                      ? FontWeight.w700
                                      : FontWeight.w400,
                                  color: isActive
                                      ? accent
                                      : (isBrowse
                                          ? Theme.of(context)
                                              .colorScheme
                                              .onSurface
                                          : AppColors.secondary(context)
                                              .withValues(alpha: opacity)),
                                ),
                              ),
                      ),
                    );
                  },
                ),
              ),
            ),
          ),
          if (browseLine != null) ...[
            // 右边播放按钮：从视口中线这句开始播（2026-12-16 晚，类网易云）。
            // 位置固定在视口纵向中线；对应的行就是 _browseIndex（同一个中线）。
            Positioned(
              right: 4,
              top: math.max(0.0, constraints.maxHeight / 2 - 22),
              child: _BrowsePlayButton(
                time: browseLine.start,
                accent: accent,
                onPressed: _playFromBrowseLine,
              ),
            ),
            Positioned(
              left: 0,
              right: 0,
              bottom: 8,
              child: IgnorePointer(
                child: Center(
                  child: Text(
                    '3 秒无操作自动回到当前播放',
                    style: TextStyle(fontSize: 11, color: AppColors.faint(context)),
                  ),
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }
}

/// 浏览歌词时右侧那颗「从此句播放」按钮。带时间 tooltip 方便确认是哪一句。
class _BrowsePlayButton extends StatelessWidget {
  const _BrowsePlayButton({
    required this.time,
    required this.accent,
    required this.onPressed,
  });

  final Duration time;
  final Color accent;
  final VoidCallback onPressed;

  String _fmt(Duration d) {
    final m = d.inMinutes.remainder(100).toString().padLeft(2, '0');
    final s = d.inSeconds.remainder(60).toString().padLeft(2, '0');
    return '$m:$s';
  }

  @override
  Widget build(BuildContext context) {
    return Material(
      color: accent.withValues(alpha: 0.14),
      shape: const CircleBorder(),
      child: IconButton(
        tooltip: '从 ${_fmt(time)} 播放',
        icon: Icon(Icons.play_arrow_rounded, color: accent),
        onPressed: onPressed,
      ),
    );
  }
}

/// 增强型 LRC 的逐字高亮：已唱的字实色，未唱的字淡色。
///
/// 用 [TextSpan] 拼一次整行而不是逐字 Widget —— 逐字 Widget 会让每帧
/// 重建 N 个 RenderObject，长句子里会掉帧（2026-10-18 进度条那次就是
/// 每帧重算布局掉帧，同一个坑）。
class _WordHighlightLine extends StatelessWidget {
  const _WordHighlightLine({
    required this.line,
    required this.position,
    required this.fontSize,
    required this.accent,
    required this.textAlign,
  });

  final LyricLine line;
  final Duration position;
  final double fontSize;
  final Color accent;
  final TextAlign textAlign;

  @override
  Widget build(BuildContext context) {
    final dim = AppColors.secondary(context).withValues(alpha: 0.42);
    final ms = position.inMilliseconds;

    final spans = <TextSpan>[];
    for (final word in line.words) {
      final sung = word.start.inMilliseconds <= ms;
      spans.add(TextSpan(
        text: word.text,
        style: TextStyle(color: sung ? accent : dim),
      ));
    }

    return RichText(
      textAlign: textAlign,
      maxLines: 2,
      overflow: TextOverflow.ellipsis,
      text: TextSpan(
        style: TextStyle(
          fontSize: fontSize,
          height: 1.3,
          fontWeight: FontWeight.w700,
        ),
        children: spans,
      ),
    );
  }
}
