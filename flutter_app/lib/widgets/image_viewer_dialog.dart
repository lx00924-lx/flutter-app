import 'package:flutter/material.dart';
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
    // ⚠️ **故意不改系统 UI 模式**（2026-11-28 用户第三次报「查看器还要按两次返回」）。
    //
    // 前两版都在这里做 `SystemChrome.setEnabledSystemUIMode`（先 immersiveSticky、
    // 后改成 manual + 空 overlays）想多腾出一点看图区域。但那正是两次返回的根源：
    // 一旦状态栏被藏起来，Android 会把**第一次返回手势**吞掉用来把系统栏放回来，
    // App 连返回事件都收不到 —— 所以不管 `_closeNow()` 里怎么写，第一次都关不掉。
    //
    // 现在干脆不藏系统栏：查看器本来就是一个全屏黑色 `Dialog.fullscreen`，
    // 顶部那一条状态栏是透明的，观感几乎没差别，换来的是一次返回就关。
    // 沉浸式那点收益不值得让"返回要按两下"。
  }

  @override
  void dispose() {
    // 不碰系统 UI 模式（见 initState 的说明）：我们没改过它，这里也就不需要"恢复"。
    // 以前这里有一句 setEnabledSystemUIMode(edgeToEdge)，而它在 pop 之后紧跟的那一帧
    // 又会触发一次系统栏布局变化 —— 正是「返回要按两下」的另一半。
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

  /// 关闭查看器：直接 pop。
  ///
  /// 系统栏恢复交给 `dispose()`（pop 之后立刻就会跑），这里**不做任何平台调用**。
  void _closeNow() {
    final navigator = Navigator.of(context);
    if (navigator.canPop()) navigator.pop();
  }

  @override
  Widget build(BuildContext context) {
    // ⚠️ **不要套 PopScope(canPop:false)**（2026-11-28 用户第三次报两次返回）。
    //
    // 上一版套了 PopScope 拦返回、在回调里再 pop()。看起来只是"自己处理返回"，
    // 实际等于**先吃掉一次返回事件、再手动发起一次 pop** —— 在 Android 上这两步
    // 不一定算同一次导航，观感就是"第一次按只动一下、第二次才真关"。
    // 现在什么都不拦：这个查看器是独立的全屏 route，系统返回直接 pop 它，一次就关。
    return Dialog.fullscreen(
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
                // 长按弹出图片操作菜单（2026-11-28 用户改的：不再直接存相册）。
                // 保存动作挂在页面自己身上，手势归属清楚，不会和单击关闭 / 双击缩放打架。
                onLongPress: () => GallerySaver.showActions(
                  context,
                  GallerySaveSource.fromProvider(widget.imageProviders[index]),
                ),
                onZoomChanged: (isZoomed) =>
                    _handlePageZoomChanged(index, isZoomed),
                onScaleChanged: (scale) =>
                    _handlePageScaleChanged(index, scale),
                onTapClose: _closeNow,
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
                  // 右上角：关闭下面挂一个下载按钮（2026-11-28 用户要的）。
                  // 竖排是为了不挤占顶部的来源角标。
                  Positioned(
                    top: 56,
                    right: 0,
                    child: _buildSaveButton(),
                  ),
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
      // ⚠️ 走 _closeNow，不要直接 maybePop：那样会绕过系统栏恢复（dispose 里虽然
      //    也恢复一次，但 pop 与 dispose 之间那一帧会露出状态栏，观感像闪一下）。
      onPressed: _closeNow,
      style: IconButton.styleFrom(
        backgroundColor: Colors.black.withValues(alpha: 0.45),
      ),
      icon: const Icon(Icons.close, color: Colors.white, size: 26),
    );
  }

  /// 下载样子的按钮：把当前这一张存进相册（2026-11-28 用户要的）。
  ///
  /// 和长按菜单是**同一个落盘动作**，只是少一次点击。画质提示由 SnackBar 负责
  /// （见 `GallerySaver.saveAndReport`），这里不重复。
  Widget _buildSaveButton() {
    return IconButton(
      tooltip: '保存到相册',
      onPressed: () => GallerySaver.saveAndReport(
        context,
        GallerySaveSource.fromProvider(
          _currentIndex < widget.imageProviders.length
              ? widget.imageProviders[_currentIndex]
              : null,
        ),
      ),
      style: IconButton.styleFrom(
        backgroundColor: Colors.black.withValues(alpha: 0.45),
      ),
      icon: const Icon(Icons.download_rounded, color: Colors.white, size: 24),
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
    required this.onTapClose,
  });

  final ImageProvider imageProvider;
  final VoidCallback onLongPress;
  final ValueChanged<bool> onZoomChanged;
  final ValueChanged<double> onScaleChanged;

  /// 单击画面关闭（未放大时）。交给父级统一走 `_closeNow`。
  final VoidCallback onTapClose;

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
  /// 只留一小段回弹空间，避免黑边被拖得过大。
  static const double _overscrollMargin = 24.0;

  int _interactionGeneration = 0;
  bool _interactionActive = false;
  Offset _lastInteractionTranslation = Offset.zero;

  /// 这次拖动过程中**是否真的顶到过合法边界外**。
  ///
  /// 为什么不能只看松手那一刻的位置：`InteractiveViewer` 松手会跑自己的
  /// 回边动画，等我们下一帧去看时它可能已经把位置夹回合法范围了 ——
  /// 于是 `_springBack` 判定「已合法」直接返回，表现为「慢拖不回弹」。
  /// 记一个"过程中越界过"的标记，松手时据此决定要不要接管。
  bool _draggedOutOfBounds = false;

  /// 松手后由我们接管回弹期间置 false，让 `panEnabled` 变 false 打断
  /// `InteractiveViewer` 自己的惯性/回边动画（它和我们的动画写同一个
  /// controller，谁后写谁赢 —— 这就是「先回弹再闪回锁边」的根因）。
  bool _springingBack = false;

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

  void _handleInteractionStart() {
    _interactionGeneration++;
    _interactionActive = true;
    _draggedOutOfBounds = false;
    _springingBack = false;
    final t = _transformationController.value.getTranslation();
    _lastInteractionTranslation = Offset(t.x, t.y);
    _stopZoomAnimation();
  }

  void _handleInteractionUpdate(ScaleUpdateDetails _) {
    _interactionActive = true;
    final t = _transformationController.value.getTranslation();
    final scale = _currentScale;
    final limitX = _viewport.width * (scale - 1);
    final limitY = _viewport.height * (scale - 1);
    // 过程中越界过一次就记住。松手时 `InteractiveViewer` 可能已经把位置
    // 夹回合法范围，只看那一刻会漏判（见 `_draggedOutOfBounds` 的注释）。
    if (scale > 1.0 + 0.001 &&
        (t.x < -limitX - 0.5 || t.x > 0.5 ||
            t.y < -limitY - 0.5 || t.y > 0.5)) {
      _draggedOutOfBounds = true;
    }
    final hitLeft = t.x <= -limitX + 0.5 && _lastInteractionTranslation.dx <= t.x;
    final hitRight = t.x >= -0.5 && _lastInteractionTranslation.dx >= t.x;
    final hitTop = t.y <= -limitY + 0.5 && _lastInteractionTranslation.dy <= t.y;
    final hitBottom = t.y >= -0.5 && _lastInteractionTranslation.dy >= t.y;
    var nextX = t.x;
    var nextY = t.y;
    if (hitLeft || hitRight) nextY = _lastInteractionTranslation.dy;
    if (hitTop || hitBottom) nextX = _lastInteractionTranslation.dx;
    if (nextX != t.x || nextY != t.y) {
      final next = _transformationController.value.clone()
        ..setTranslationRaw(nextX, nextY, 0.0);
      _transformationController.value = next;
    }
    _lastInteractionTranslation = Offset(nextX, nextY);
  }

  void _handleInteractionEnd() {
    _interactionActive = false;
    final generation = ++_interactionGeneration;
    // ⚠️ 2026-12-04：**必须在同一帧里就动手**，不能再等 postFrameCallback。
    //
    // 用户报「快划先回弹、然后闪回到带黑边的锁边」。原因是两套动画抢同一个
    // `TransformationController`：`InteractiveViewer` 松手会立刻启动它自己的
    // 回边/惯性动画；我们晚一帧才 `_animateTo`，于是先看到它弹回（或者它
    // 覆盖我们的结果），中途又被它拽回 `-limit-24` 那种锁边位置。
    //
    // 现在的做法：**当场把 `panEnabled` 置 false**（build 里读
    // `_springingBack`），Flutter 会因此停掉 InteractiveViewer 内部的手势
    // 动画；再由我们独占 controller 跑回弹；动画结束后恢复。
    final Matrix4 m = _transformationController.value;
    final double scale = m.getMaxScaleOnAxis();
    final t = m.getTranslation();
    final double limitX = _viewport.width * (scale - 1);
    final double limitY = _viewport.height * (scale - 1);
    final bool outOfBounds = scale > 1.0 + 0.001 &&
        (t.x < -limitX - 0.5 || t.x > 0.5 ||
            t.y < -limitY - 0.5 || t.y > 0.5);
    // 松手位置已经合法，但过程中越界过（被它自己夹回来的）—— 也要接管，
    // 否则就是用户说的「慢拖不回弹」。这种情况下位置已经在合法范围，
    // `_springBack` 会算出一个几乎相邻的落点，动画很短，观感是"贴边吸附"。
    if (outOfBounds || _draggedOutOfBounds) {
      _springingBack = true;
      if (mounted) setState(() {});
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || _interactionActive || generation != _interactionGeneration) {
        if (_springingBack) {
          _springingBack = false;
          if (mounted) setState(() {});
        }
        return;
      }
      _springBack(fromInteraction: true);
    });
  }

  /// 松手时若被拖出了合法边界，动画弹回去（微信那种「露背景 → 弹回」）。
  ///
  /// 合法边界怎么来的：`InteractiveViewer` 默认 `constrained: true`,
  /// 所以 child 的尺寸恒等于视口；放大 scale 倍后 child 变成 视口×scale，
  /// 居中摆放时上下左右各多出 视口×(scale-1)/2，这就是能平移的极限。
  ///
  /// ⚠️ 2026-11-28 重写（用户实测「拖得少会自己弹、拖得多不弹；弹回去还带黑边，
  /// 没对齐边缘」）。上一版有两个独立缺陷：
  ///
  /// **① 边界算错，所以「拖得少能弹、拖得多不弹」。**
  ///    上一版把合法区间写成 `[-half, +half]`（中心 0），而正确区间是
  ///    `[-2*half, 0]`（中心 `-half`）。它用 `clamp` 夹完再判断「差 < 0.5 就不动」——
  ///    拖得多时超出 clamp 上限，夹出来的值和当前值差得远，本该弹；但因为它把
  ///    **`centerX` 又加了回去**，最终算出的目标点和实际位置几乎重合，于是判定
  ///    「已经在合法范围内」，什么都不做。拖得少时落在区间内偏一点，反而会弹。
  ///
  /// **② `setTranslationRaw` 只改平移、没管缩放矩阵里的其它项**，配合
  ///    `Matrix4Tween` 插值会走一条弯的路径，落点不是精确的边界值 ——
  ///    这就是「回弹不到位、边上留一条黑边」。
  ///
  /// 现在改成：**按当前 scale 重建一个干净的矩阵**（只有缩放 + 平移），
  /// 平移量直接夹到 `[-W(s-1), 0]`，这样落点必然贴边、不会留黑边。
  void _springBack({bool fromInteraction = false}) {
    final Matrix4 m = _transformationController.value;
    final double scale = m.getMaxScaleOnAxis();
    final t = m.getTranslation();

    // 回到原比例：位置必须是正中心（identity 的平移就是 0）。
    if (scale <= 1.0 + 0.001) {
      if (t.x.abs() > 0.5 || t.y.abs() > 0.5) {
        _animateTo(Matrix4.identity());
      }
      if (fromInteraction) _releaseSpringLock();
      return;
    }

    // 不露背景要求 t.x ∈ [-W(s-1), 0]，t.y ∈ [-H(s-1), 0]。
    // （child 放大后是 W*s，居中时左边界在 -(W*s-W)/2 = -W(s-1)/2，右边界在 +W(s-1)/2；
    //   视图原点相对 child 左上角的偏移范围即 [-W(s-1), 0]。）
    final double limitX = _viewport.width * (scale - 1);
    final double limitY = _viewport.height * (scale - 1);
    if (limitX <= 0 && limitY <= 0) {
      if (fromInteraction) _releaseSpringLock();
      return;
    }

    // ⚠️ 2026-12-03：`InteractiveViewer` 自己会把平移夹在
    // 「合法范围 ± boundaryMargin」里。所以慢速拖到露出黑边后松手，
    // 位置正好停在 `-limit - 24`（或 `0 + 24`）这种**差一点点**的地方，
    // 下面那个「差 < 0.5 就不动」的判断会认为"已经合法"，于是不回弹 ——
    // 这就是用户说的「慢速拖到露黑边不回弹、只快速拖才回弹」。
    // 只要有任何一个方向越出了**合法边界**（不是 overscroll 边界），就该弹。
    const double eps = 0.5;
    final bool outX = t.x < -limitX - eps || t.x > eps;
    final bool outY = t.y < -limitY - eps || t.y > eps;
    if (!outX && !outY) {
      // 位置已经合法：可能是 InteractiveViewer 自己弹回去了。
      // 这种情况下我们不该再插手，但要把锁解开。
      if (fromInteraction) _releaseSpringLock();
      return;
    }

    final double clampedX = t.x.clamp(-limitX, 0.0).toDouble();
    final double clampedY = t.y.clamp(-limitY, 0.0).toDouble();

    // 重建一个干净矩阵：缩放 + 精确贴边的平移。不用 clone() 再 setTranslationRaw ——
    // 那样会把拖动过程中累积的其它矩阵项带进插值路径，落点偏一点就留黑边。
    final Matrix4 target = Matrix4.identity()
      ..setEntry(0, 0, scale)
      ..setEntry(1, 1, scale)
      ..setEntry(0, 3, clampedX)
      ..setEntry(1, 3, clampedY);
    _animateTo(target);
    if (fromInteraction) _releaseSpringLock();
  }

  /// 回弹动画结束后解除 `panEnabled` 的临时封锁。
  ///
  /// 直接立刻恢复会太早 —— 我们的 `_animateTo` 还要跑 200ms，期间若把
  /// panEnabled 打开，`InteractiveViewer` 又可能接管。所以等动画跑完。
  void _releaseSpringLock() {
    if (!_springingBack) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      // 动画没跑完就再等一帧（`_animateTo` 用同一个 controller）。
      if (_zoomAnimation.isAnimating) {
        _releaseSpringLock();
        return;
      }
      _springingBack = false;
      _draggedOutOfBounds = false;
      if (mounted) setState(() {});
    });
  }

  void _handleTap() {
    if (_isZoomed) return;
    // 单击关闭交给父级 _closeNow，保证系统栏恢复跟返回键走同一条路。
    widget.onTapClose();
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
            //
            // ⚠️ 2026-12-04：回弹期间（`_springingBack`）**必须关掉**。
            // `InteractiveViewer` 松手会启动它自己的回边/惯性动画，和我们的
            // `_animateTo` 抢同一个 controller —— 谁后写谁赢，表现成
            // 「先回弹再闪回带黑边的锁边」。关掉 panEnabled 会打断它内部
            // 那套手势动画，controller 就只剩我们在写。
            panEnabled: _isZoomed && !_springingBack,
            // 允许越过边界再拖一小段，把背景露出来；松手由 _springBack 弹回。
            boundaryMargin: const EdgeInsets.all(_overscrollMargin),
            clipBehavior: Clip.hardEdge,
            onInteractionStart: (_) => _handleInteractionStart(),
            onInteractionUpdate: _handleInteractionUpdate,
             onInteractionEnd: (_) => _handleInteractionEnd(),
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
