import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import '../screens/conversation_image_grid_screen.dart';
import '../utils/gallery_saver.dart';

/// 聊天图片全屏查看器（#58：双指缩放 + 放大后拖动平移 + 双击带动画缩放）。
///
/// 只负责「拿到 [ImageProvider] 之后怎么显示」这一层；取图逻辑仍在调用方
/// （`MessageBubble._getImageProvider`：本地超清原图优先、没有则用内嵌缩略图
/// base64）。本组件不接触任何服务器 / mediaId 链路。
///
/// ## 手势隔离（翻页与缩放的边界）
/// 1. [show] 把查看器挂到独立模态路由，底下的聊天列表不会参与手势竞争。
/// 2. 当前页放大时禁用 [PageView] 翻页，让拖动只用于图片平移；回到原比例后
///    恢复横向翻页。缩放到原比例时关闭平移识别，避免它截走翻页手势。
/// 3. 每页使用独立 [InteractiveViewer] 和变换控制器，翻页不会沿用其他图片的矩阵。
class ImageViewerDialog extends StatefulWidget {
  const ImageViewerDialog({
    super.key,
    required this.imageProviders,
    required this.initialIndex,
    required this.isLocalOriginalByPage,
  });

  /// 已经决定好的图片源（本地原图或缩略图），渲染时不会再换来源。
  final List<ImageProvider> imageProviders;

  /// 打开查看器时应显示的图片位置。
  final int initialIndex;

  /// 每页的来源标记，避免翻页后仍显示上一张的原图状态。
  final List<bool> isLocalOriginalByPage;

  /// 最大放大倍数（需求：1.0 ~ 5.0）。
  static const double maxScale = 5.0;

  /// 双击放大到的倍数。
  static const double doubleTapScale = 2.5;

  /// 打开全屏查看器。
  ///
  /// 关闭方式与原来的 Dialog 保持一致：右上角 X、系统返回键，
  /// 以及未放大时点一下画面（放大后单击不关闭，避免查看细节时误触）。
  static Future<void> show(
    BuildContext context, {
    required List<ImageProvider> imageProviders,
    required int initialIndex,
    bool isLocalOriginal = false,
    List<bool>? isLocalOriginalByPage,
  }) {
    final providers = List<ImageProvider>.unmodifiable(imageProviders);
    if (providers.isEmpty) return Future<void>.value();

    final safeInitialIndex = initialIndex < 0
        ? 0
        : initialIndex >= providers.length
            ? providers.length - 1
            : initialIndex;
    final localOriginalFlags = List<bool>.generate(
      providers.length,
      (index) => isLocalOriginalByPage != null &&
              index < isLocalOriginalByPage.length
          ? isLocalOriginalByPage[index]
          : isLocalOriginal,
      growable: false,
    );

    return showDialog<void>(
      context: context,
      // 黑色遮罩 + 全屏黑色内容，观感与原来的图片弹窗一致（只是铺满屏幕）。
      barrierColor: Colors.black,
      barrierDismissible: true,
      useSafeArea: false,
      builder: (_) => ImageViewerDialog(
        imageProviders: providers,
        initialIndex: safeInitialIndex,
        isLocalOriginalByPage: localOriginalFlags,
      ),
    );
  }

  @override
  State<ImageViewerDialog> createState() => _ImageViewerDialogState();
}

class _ImageViewerDialogState extends State<ImageViewerDialog> {
  late final PageController _pageController =
      PageController(initialPage: widget.initialIndex);
  late final ValueNotifier<double> _currentScale = ValueNotifier<double>(1.0);
  late int _currentIndex;
  bool _isCurrentPageZoomed = false;

  @override
  void initState() {
    super.initState();
    _currentIndex = widget.initialIndex;
    // 沉浸模式扩大看图区域；弹窗销毁时恢复系统栏，避免状态留给聊天页面。
    if (defaultTargetPlatform == TargetPlatform.android) {
      // ⚠️ 用 manual + 空 overlays，**不要用 immersiveSticky**（2026-11-27 修，
      // 用户实测「第一次返回只弹出状态栏，第二次才真返回」）：沉浸模式会让
      // Android 把第一次返回当成"退出沉浸"，那一下被系统吃掉，页面还在。
      SystemChrome.setEnabledSystemUIMode(
        SystemUiMode.manual,
        overlays: const <SystemUiOverlay>[],
      );
    }
  }

  @override
  void dispose() {
    if (defaultTargetPlatform == TargetPlatform.android) {
      SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
    }
    _currentScale.dispose();
    _pageController.dispose();
    super.dispose();
  }

  void _handlePageChanged(int index) {
    setState(() {
      _currentIndex = index;
      _isCurrentPageZoomed = false;
    });
    _currentScale.value = 1.0;
  }

  void _handlePageZoomChanged(int pageIndex, bool isZoomed) {
    if (pageIndex != _currentIndex) return;
    if (_isCurrentPageZoomed == isZoomed) return;
    setState(() => _isCurrentPageZoomed = isZoomed);
  }

  void _handlePageScaleChanged(int pageIndex, double scale) {
    if (pageIndex != _currentIndex) return;
    _currentScale.value = scale;
  }

  bool _isLocalOriginalAt(int index) =>
      index < widget.isLocalOriginalByPage.length &&
      widget.isLocalOriginalByPage[index];

  /// 一次返回就关：**先恢复系统栏、再 pop**。
  ///
  /// 反着来会把"恢复系统栏"变成一次独立的返回动作 —— 用户实测就是第一次只弹出
  /// 状态栏、第二次才关。这里用 pop() 而不是 maybePop()，免得再走一遍 PopScope
  /// 的回调造成递归。
  void _closeNow() {
    if (defaultTargetPlatform == TargetPlatform.android) {
      SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
    }
    Navigator.of(context).pop();
  }

  @override
  Widget build(BuildContext context) {
    return PopScope(
      // 返回键自己处理，换一次按键就关掉（见 _closeNow）。
      canPop: false,
      onPopInvokedWithResult: (bool didPop, Object? result) {
        if (didPop) return;
        _closeNow();
      },
      child: Dialog.fullscreen(
        backgroundColor: Colors.black,
        child: Stack(
        fit: StackFit.expand,
        children: [
          // 每页各自持有变换控制器，切图时缩放和平移状态不会串到下一张。
          Positioned.fill(
            child: PageView.builder(
              controller: _pageController,
              physics: _isCurrentPageZoomed
                  ? const NeverScrollableScrollPhysics()
                  : const PageScrollPhysics(),
              itemCount: widget.imageProviders.length,
              onPageChanged: _handlePageChanged,
              itemBuilder: (context, index) => _ImageViewerPage(
                key: ValueKey<int>(index),
                imageProvider: widget.imageProviders[index],
                // 长按保存当前这一张（2026-11-27）：保存动作挂在页面自己身上，
                // 手势归属清楚，不会和单击关闭 / 双击缩放打架。
                onLongPress: () => GallerySaver.saveAndReport(
                  context,
                  GallerySaveSource.fromProvider(widget.imageProviders[index]),
                ),
                onZoomChanged: (isZoomed) =>
                    _handlePageZoomChanged(index, isZoomed),
                onScaleChanged: (scale) =>
                    _handlePageScaleChanged(index, scale),
              ),
            ),
          ),
          // 控制层：只有按钮区域参与命中测试，空白处事件继续落到图片层。
          Positioned.fill(
            child: SafeArea(
              minimum: const EdgeInsets.all(8),
              child: Stack(
                children: [
                  Positioned(
                    top: 0,
                    left: 0,
                    child: IgnorePointer(child: _buildStatusBadges()),
                  ),
                  Positioned(top: 0, right: 0, child: _buildCloseButton()),
                  Positioned(
                    left: 0,
                    right: 0,
                    bottom: 0,
                    child: Center(child: _buildConversationImagesButton()),
                  ),
                ],
              ),
            ),
          ),
        ],
        ),
      ),
    );
  }

  /// 状态与页码并排，翻页时来源标签也会跟着对应的图片更新。
  Widget _buildStatusBadges() {
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        ValueListenableBuilder<double>(
          valueListenable: _currentScale,
          builder: (context, scale, _) => _buildStatusBadge(
            isLocalOriginal: _isLocalOriginalAt(_currentIndex),
            scale: scale,
          ),
        ),
        if (widget.imageProviders.length > 1) ...[
          const SizedBox(width: 6),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
            decoration: BoxDecoration(
              color: Colors.black.withValues(alpha: 0.65),
              borderRadius: BorderRadius.circular(20),
            ),
            child: Text(
              '${_currentIndex + 1}/${widget.imageProviders.length}',
              style: const TextStyle(color: Colors.white, fontSize: 12),
            ),
          ),
        ],
      ],
    );
  }

  /// 沿用原查看器的角标语义：本地超清原图 / 缩略图（原图已清理）。
  /// 放大时顺带显示当前倍数，省得用户猜。
  Widget _buildStatusBadge({required bool isLocalOriginal, required double scale}) {
    final String label = isLocalOriginal ? '本地超清原图' : '缩略图 (原图已清理)';
    final String zoomSuffix = scale > 1.01 ? ' · ${scale.toStringAsFixed(1)}x' : '';

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
      decoration: BoxDecoration(
        color: Colors.black.withValues(alpha: 0.65),
        borderRadius: BorderRadius.circular(20),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(
            isLocalOriginal ? Icons.hd_outlined : Icons.photo_outlined,
            color: Colors.white,
            size: 14,
          ),
          const SizedBox(width: 4),
          Text(
            '$label$zoomSuffix',
            style: const TextStyle(color: Colors.white, fontSize: 12),
          ),
        ],
      ),
    );
  }

  Widget _buildCloseButton() {
    return IconButton(
      tooltip: '关闭',
      onPressed: () => Navigator.of(context).maybePop(),
      style: IconButton.styleFrom(
        backgroundColor: Colors.black.withValues(alpha: 0.45),
      ),
      icon: const Icon(Icons.close, color: Colors.white, size: 26),
    );
  }

  Widget _buildConversationImagesButton() {
    return TextButton.icon(
      onPressed: () {
        // ⚠️ 用 pushReplacement，不是 push（用户 2026-11-27 定的）。
        // 原来是「聊天 → 查看器 → 网格」，从网格返回只会退回查看器，要再按一次
        // 才回聊天。替换掉查看器这一层后栈里只剩「聊天 → 网格」，返回直接回聊天。
        Navigator.of(context).pushReplacement(
          MaterialPageRoute<void>(
            fullscreenDialog: true,
            builder: (_) => const ConversationImageGridScreen(),
          ),
        );
      },
      style: TextButton.styleFrom(
        foregroundColor: Colors.white,
        backgroundColor: Colors.black.withValues(alpha: 0.62),
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(24)),
      ),
      icon: const Icon(Icons.grid_view_rounded, size: 18),
      label: const Text('本对话图片'),
    );
  }
}

/// 每一页独立保存缩放状态，避免 PageView 复用时把变换矩阵带到别的图片。
class _ImageViewerPage extends StatefulWidget {
  const _ImageViewerPage({
    super.key,
    required this.imageProvider,
    required this.onLongPress,
    required this.onZoomChanged,
    required this.onScaleChanged,
  });

  final ImageProvider imageProvider;
  final VoidCallback onLongPress;
  final ValueChanged<bool> onZoomChanged;
  final ValueChanged<double> onScaleChanged;

  @override
  State<_ImageViewerPage> createState() => _ImageViewerPageState();
}

class _ImageViewerPageState extends State<_ImageViewerPage>
    with SingleTickerProviderStateMixin, AutomaticKeepAliveClientMixin<_ImageViewerPage> {
  final TransformationController _transformationController =
      TransformationController();

  /// 双击缩放动画写在页面状态里，确保动画与变换控制器属于同一张图片。
  late final AnimationController _zoomAnimation = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 200),
  );
  Animation<Matrix4>? _zoomTween;
  Offset? _doubleTapPosition;
  bool _isZoomed = false;

  /// 视口尺寸，由 build 里的 LayoutBuilder 写入。
  /// 用来算"放大后最多能平移多远" —— 松手弹回要靠它。
  Size _viewport = Size.zero;

  /// 拖到合法边界外还能再拖多远（把背景露出来），松手弹回。
  /// 数值越大越"软"，80 大约是半个手指宽。
  static const double _overscrollMargin = 80.0;

  double get _currentScale =>
      _transformationController.value.getMaxScaleOnAxis();

  @override
  bool get wantKeepAlive => true;

  @override
  void initState() {
    super.initState();
    _transformationController.addListener(_handleTransformChanged);
    _zoomAnimation.addListener(_applyZoomTween);
  }

  void _applyZoomTween() {
    final Animation<Matrix4>? tween = _zoomTween;
    if (tween == null) return;
    _transformationController.value = tween.value;
  }

  @override
  void dispose() {
    _zoomAnimation.dispose();
    _transformationController.removeListener(_handleTransformChanged);
    _transformationController.dispose();
    super.dispose();
  }

  /// 缩放状态决定父级是否能翻页，倍数则只刷新角标，不重建整页。
  void _handleTransformChanged() {
    final scale = _currentScale;
    widget.onScaleChanged(scale);
    final zoomed = scale > 1.01;
    if (zoomed == _isZoomed) return;
    setState(() => _isZoomed = zoomed);
    widget.onZoomChanged(zoomed);
  }

  void _handleDoubleTapDown(TapDownDetails details) {
    _doubleTapPosition = details.localPosition;
  }

  void _handleDoubleTap() {
    if (_isZoomed) {
      _animateTo(Matrix4.identity());
      return;
    }

    final Offset? focal = _doubleTapPosition;
    if (focal == null) return;

    const double scale = ImageViewerDialog.doubleTapScale;
    _animateTo(
      Matrix4.identity()
        ..setEntry(0, 0, scale)
        ..setEntry(1, 1, scale)
        ..setEntry(0, 3, -focal.dx * (scale - 1))
        ..setEntry(1, 3, -focal.dy * (scale - 1)),
    );
  }

  /// 从当前矩阵插值，快速连续双击时不会先跳回原位。
  void _animateTo(Matrix4 target) {
    _zoomTween = Matrix4Tween(
      begin: _transformationController.value.clone(),
      end: target,
    ).animate(
      CurvedAnimation(parent: _zoomAnimation, curve: Curves.easeOutCubic),
    );
    _zoomAnimation.forward(from: 0);
  }

  /// 手动缩放 / 平移一上手就停止动画，避免两者同时写入矩阵。
  void _stopZoomAnimation() {
    if (_zoomAnimation.isAnimating) _zoomAnimation.stop();
  }

  /// 松手时若被拖出了合法边界，动画弹回去（微信那种「露背景 → 弹回」）。
  ///
  /// 合法边界怎么来的：`InteractiveViewer` 默认 `constrained: true`，
  /// 所以 child 的尺寸恒等于视口；放大 scale 倍后 child 变成 视口×scale，
  /// 居中摆放时上下左右各多出 视口×(scale-1)/2，这就是能平移的极限。
  void _springBack() {
    final Matrix4 m = _transformationController.value;
    final double scale = m.getMaxScaleOnAxis();
    final t = m.getTranslation();

    if (scale <= 1.0 + 0.001) {
      if (t.x.abs() > 0.5 || t.y.abs() > 0.5) {
        _animateTo(Matrix4.identity());
      }
      return;
    }

    // ⚠️ 平移量的中心点是 **-W(s-1)/2，不是 0**（2026-11-27 修，用户实测
    // 「拖出黑边松手不回弹」）。InteractiveViewer 缩 s 倍后 child 宽变成 W*s，
    // 不露背景要求 t.x ∈ [-W(s-1), 0]，居中恰好落在区间中点 -W(s-1)/2。
    // 之前按 [-half, +half] 夹，整个区间偏了半个行程 —— 往右拖出的黑边正好
    // 落进「代码以为合法」的那段，于是松手什么都不做，黑边留着。
    final double halfW = _viewport.width * (scale - 1) / 2;
    final double halfH = _viewport.height * (scale - 1) / 2;
    final double centerX = -halfW;
    final double centerY = -halfH;
    final double clampedX =
        ((t.x - centerX).clamp(-halfW, halfW) as num).toDouble() + centerX;
    final double clampedY =
        ((t.y - centerY).clamp(-halfH, halfH) as num).toDouble() + centerY;

    // 已经在合法范围内，不动（避免每次松手都触发一次动画）
    if ((clampedX - t.x).abs() < 0.5 && (clampedY - t.y).abs() < 0.5) return;

    final Matrix4 target = m.clone();
    target.setTranslationRaw(clampedX, clampedY, 0);
    _animateTo(target);
  }

  void _handleTap() {
    if (_isZoomed) return;
    Navigator.of(context).maybePop();
  }

  @override
  Widget build(BuildContext context) {
    super.build(context);
    return LayoutBuilder(
      builder: (BuildContext context, BoxConstraints constraints) {
        // 记下视口尺寸，_springBack 要用它算合法平移范围。
        _viewport = constraints.biggest;
        return GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: _handleTap,
          // 长按存图。它和 onTap / onDoubleTap 是不同手势，长按不会先触发一次
          // "点一下关闭" —— GestureDetector 的点击识别要等手指抬起才成立。
          onLongPress: widget.onLongPress,
          onDoubleTapDown: _handleDoubleTapDown,
          onDoubleTap: _handleDoubleTap,
          child: InteractiveViewer(
            transformationController: _transformationController,
            minScale: 1.0,
            maxScale: ImageViewerDialog.maxScale,
            scaleEnabled: true,
            // 缩放到 1.0 时把单指横向手势留给 PageView；放大后才启用图片平移。
            panEnabled: _isZoomed,
            // 允许越过边界再拖一小段，把背景露出来；松手由 _springBack 弹回。
            boundaryMargin: const EdgeInsets.all(_overscrollMargin),
            clipBehavior: Clip.hardEdge,
            onInteractionStart: (_) => _stopZoomAnimation(),
            onInteractionEnd: (_) => _springBack(),
            child: Image(
              image: widget.imageProvider,
              fit: BoxFit.contain,
              gaplessPlayback: true,
              filterQuality: FilterQuality.medium,
              errorBuilder: (context, error, stackTrace) => const Center(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(
                      Icons.broken_image_outlined,
                      color: Colors.white54,
                      size: 48,
                    ),
                    SizedBox(height: 8),
                    Text(
                      '图片加载失败',
                      style: TextStyle(color: Colors.white54, fontSize: 13),
                    ),
                  ],
                ),
              ),
            ),
          ),
        );
      },
    );
  }
}
