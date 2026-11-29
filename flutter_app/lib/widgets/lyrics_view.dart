import 'dart:math' as math;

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
    this.onSeek,
    this.emptyPlaceholder,
    this.textAlign = TextAlign.center,
    this.compact = false,
  });

  final Lyrics lyrics;

  /// 当前播放位置。**必须来自真实播放器**，不要自己造。
  final Duration position;

  /// 点某一行跳过去。传 null 表示只读（桌面歌词那种场景就不给点）。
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

  /// 用户手动滚动后，暂时不自动跟随。
  ///
  /// 不加这个的话：手指往上翻两句看看后面唱什么，下一帧就被拽回当前行，
  /// 根本翻不动。三秒没有手动操作就恢复跟随。
  bool _userScrolling = false;
  DateTime _lastUserScrollAt = DateTime.fromMillisecondsSinceEpoch(0);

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
      _userScrolling = false;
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

  int get _activeIndex {
    final lines = widget.lyrics.lines;
    if (lines.isEmpty) return -1;
    final ms = widget.position.inMilliseconds;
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

  void _followIfNeeded() {
    final idx = _activeIndex;
    if (idx < 0 || idx == _lastScrolledIndex) return;
    _lastScrolledIndex = idx;

    if (_userScrolling &&
        DateTime.now().difference(_lastUserScrollAt) <
            const Duration(seconds: 3)) {
      return;
    }
    _userScrolling = false;

    if (!_controller.hasClients) return;
    // 把当前行滚到视口中线附近，而不是顶端 —— 唱着的那句在中间，
    // 上下都有照应，比贴顶好看，也不用每行都跳一屏。
    _jumpToActive(animate: true);
  }

  @override
  void dispose() {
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

    return NotificationListener<ScrollNotification>(
      onNotification: (n) {
        // 只认「用户拖出来的」通知。程序自己 animateTo 也会发 ScrollUpdate，
        // 不筛的话自动跟随会被自己误判成用户操作，然后就不跟了。
        if (n is ScrollStartNotification && n.dragDetails != null) {
          _userScrolling = true;
          _lastUserScrollAt = DateTime.now();
        } else if (n is ScrollUpdateNotification && n.dragDetails != null) {
          _lastUserScrollAt = DateTime.now();
        } else if (n is ScrollEndNotification && _userScrolling) {
          _lastUserScrollAt = DateTime.now();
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
          final distance = (i - (active < 0 ? 0 : active)).abs().toDouble();

          // 离当前行越远越淡 —— 不做渐变到 0，否则远处歌词看不见会像空的。
          final opacity = isActive
              ? 1.0
              : math.max(0.28, 0.72 - distance * 0.10).toDouble();

          return GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: widget.onSeek == null
                ? null
                : () => widget.onSeek!(line.start),
            child: Center(
              child: Padding(
                padding: EdgeInsets.symmetric(horizontal: widget.compact ? 8 : 20),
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
                          fontWeight:
                              isActive ? FontWeight.w700 : FontWeight.w400,
                          color: isActive
                              ? accent
                              : AppColors.secondary(context)
                                  .withValues(alpha: opacity),
                        ),
                      ),
              ),
            ),
          );
        },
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