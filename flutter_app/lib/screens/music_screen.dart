import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../models/music_playlist.dart';
import '../models/music_track.dart';
import '../providers/music_player_provider.dart';
import '../services/artwork_reader.dart';
import '../services/music_cover_cache.dart';
import '../services/music_download_service.dart';
import '../services/music_upload_service.dart';
import '../widgets/lyrics_view.dart';

/// 歌单/红心操作失败（多是离线）时把原因明确弹给用户（2026-12-16）。
///
/// 服务器管理的操作**只在成功后改界面**；失败时控件保持原样，这里负责补一句
/// 「连不上服务器，暂时不能…」—— 不许静默无反应，也不许假装成功。
/// 长提示留足阅读时间（10 秒）。
void _showPlaylistNoticeIfAny(
    BuildContext context, MusicPlayerProvider player) {
  final notice = player.takePlaylistNotice();
  if (notice == null) return;
  ScaffoldMessenger.of(context)
    ..hideCurrentSnackBar()
    ..showSnackBar(SnackBar(
      content: Text(notice),
      duration: const Duration(seconds: 10),
    ));
}

// ⚠️ 2026-12-02：Hero 那条路**已经整个拆掉了**（迷你条和沉浸页两头的
// Hero 都删了）。原因是它和「跟手浮层」这套机制打架 —— 见下：
//
// 用户当天报的原话：「手不放、迷你条往上托，mini 的图到沉浸的图最后还是很大，
// 松手后才显示为沉浸页该有的大小。」
//
// 也就是说发胀只发生在**按住拖动的过程中**，一松手就好。而松手那一刻唯一
// 变化的东西就是**路由转场结束**。当时的实况是：
//   1. 拖到一半压住不松手 → 再轻点一下（tap），`onTap` 触发 push 歌词屏
//      → Hero 开始飞行；
//   2. 但这时音乐页那一层的 `_sheetProgress` 还在 0~1 之间，
//      飞行结束后 Hero 又落回**飞行封面正在用的那个矩形**——
//      它由 `Curves.easeOutCubic` 变换，进度过半之后就已经涨到接近终点，
//      手里感觉就是"还没松手，图已经胀到最终大小了"；
//   3. 一旦松手、进度真正走到 1，Hero 回到正常布局，看起来才"恢复"。
// 只要这一层还在，Hero 和飞行封面就是两个画同一张图的东西，迟早再打架。
// 现在封面**只有一个来源**：Stack 顶层的飞行封面，位置由进度直接算。
class MusicScreen extends StatefulWidget {
  const MusicScreen({super.key});

  @override
  State<MusicScreen> createState() => _MusicScreenState();
}

class _MusicScreenState extends State<MusicScreen>
    with SingleTickerProviderStateMixin {
  /// 三个 Tab（文件夹 / 云端 / 歌单）的翻页控制。
  ///
  /// 用户 2026-12-02：「新增一个歌单分组，三个标签可以左右滑动」。
  final PageController _tabCtrl = PageController();

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      context.read<MusicPlayerProvider>().init();
    });
  }

  @override
  void dispose() {
    _tabCtrl.dispose();
    _sheetCtrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final player = context.watch<MusicPlayerProvider>();
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final track = player.currentTrack;

    // 飞行快照的作废点（2026-12-11）：进度落到两端（不在飞），或屏幕尺寸变了
    // （旋转 / 窗口缩放），快照就丢掉，下一次起飞重新取。
    final screenSize = MediaQuery.sizeOf(context);
    final media = MediaQuery.of(context);
    final screenH = media.size.height;
    if (!_flyMid || _flySnapSize != screenSize) {
      _flySnap = null;
      _flyTextSize.clear();
    }
    _flySnapSize = screenSize;

    // 浮层展开时，返回键应该先收起浮层 —— 它已经不是路由了，
    // 不拦的话按返回会直接把整个音乐页退出（用户会觉得是"返回键失灵"）。
    // 2026-12-17 最终：顶部栏**不缩、不塌**（用户否掉「最后 15% 平滑收窄到 0」：
    // 「不加 15% 平滑收窄到 0，覆盖就行」）。AppBar 始终按正常高度保留；
    // 沉浸页浮层改放到 Scaffold 外的根 Stack，从状态栏下沿开始、直接盖在它上面，
    // 所以顶部那排是被**盖住**而不是高度变 0，状态栏仍然露着。
    return PopScope(
      canPop: _sheetProgress == 0,
      onPopInvokedWithResult: (didPop, _) {
        if (didPop) return;
        _sheetCtrl.value = _sheetProgress;
        _sheetCtrl.animateTo(0, curve: Curves.easeOutCubic);
      },
      child: Stack(
        key: _stackKey,
        children: [
          Scaffold(
          // 沉浸页浮层升起时盖住 AppBar 这一排，只给系统状态栏留位置（2026-12-11 晚最终确认）
          //
          // 历史（别再走回头路）：
          // - 2026-12-02 的要求是「盖住顶部那排 —— 返回 / 音乐 / 文件夹 / 三个点」，
          //   当时做成了把整个 AppBar 塌成 `Size.zero` —— 连状态栏一起盖了，
          //   结果是**沉浸页和状态栏重合**。
          // - `fd32168` 改成只塌工具栏（`toolbarHeight: 0`）：AppBar 仍在、仍用自己的
          //   底色画状态栏那一条，body 从状态栏下沿开始。方向是对的。
          // - `282cf01` 又把它撤成「AppBar 全程保留」—— 矫枉过正。用户 2026-12-11 23:12
          //   用截图澄清：要的是盖住这一排，不是留着它；状态栏露出来就行。
          //
          // ⚠️ 所以两种错法都别再犯：
          //   ① 改成 AppBar 全程保留 → 沉浸页被压到工具栏下面（用户报的「改回第一版」）；
          //   ② 把整个 AppBar 塌成零尺寸 → 连状态栏一起盖，沉浸页和状态栏重合。
          // 2026-12-17 最终：AppBar 始终正常高度（不随进度收窄），沉浸页在根 Stack 里
          // 从状态栏下沿盖上来 —— 「覆盖就行」，状态栏仍由 AppBar 的底色托着。
          appBar: AppBar(
            title: const Text('音乐'),
            actions: [
          // ⚠️ 工具栏只留**高频**操作。原来这里堆了 6 个 IconButton
          // （歌词 / 刷新服务器 / 清理 / 上传 / 逐首导入 / 导入文件夹），
          // 每个 48dp，手机上光按钮就 288dp —— 窄屏（V60 是 1080px/3x ≈ 360dp）
          // 标题会被挤没，靠右那颗还可能被系统手势区吃掉。
          //
          // 判断留谁的标准：**一次听歌会用到的**留在外面，
          // 「整理曲库/往服务器搬东西」这种低频的收进菜单。
          // 歌词按钮已移除（用户 2026-12-02：「右上角的那个点击查看歌词不要」）——
          // 改成**沉浸页单击进入歌词屏**，见 _ImmersivePlayerScreen.onOpenLyrics。
          IconButton(
            // 用户 2026-11-30：歌是按专辑/歌手分文件夹放的，
            // 一首首挑几百次不现实，要能整目录导入。
            tooltip: '导入文件夹',
            icon: const Icon(Icons.folder_open_outlined),
            onPressed: player.isBusy ? null : () => _importFolder(context),
          ),
          // 其余低频操作收进溢出菜单 —— 不删功能，只降层级。
          PopupMenuButton<String>(
            tooltip: '更多',
            onSelected: (v) {
              switch (v) {
                case 'refresh':
                  player.refreshServerLibrary();
                  break;
                case 'importFiles':
                  // 走包装方法：它会 await 并在结束时给出「已导入 N 首 / 没有新增」。
                  // 直接调 player.importFiles() 的话，一首都没进来时界面毫无反应。
                  _importFiles(context);
                  break;
                case 'upload':
                  _upload(context);
                  break;
                case 'importLyrics':
                  _importLyrics(context);
                  break;
                case 'clean':
                  _cleanMissing(context);
                  break;
              }
            },
            itemBuilder: (context) => [
              if (player.hasServerAccess)
                PopupMenuItem(
                  value: 'refresh',
                  enabled: !player.isRefreshingLibrary,
                  child: ListTile(
                    dense: true,
                    contentPadding: EdgeInsets.zero,
                    leading: player.isRefreshingLibrary
                        ? const SizedBox(
                            width: 18,
                            height: 18,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                        : const Icon(Icons.cloud_download_outlined),
                    title: const Text('刷新服务器曲库'),
                  ),
                ),
              PopupMenuItem(
                value: 'importFiles',
                enabled: !player.isBusy,
                child: const ListTile(
                  dense: true,
                  contentPadding: EdgeInsets.zero,
                  leading: Icon(Icons.library_music_outlined),
                  title: Text('导入本地音乐（逐首选）'),
                ),
              ),
              PopupMenuItem(
                value: 'upload',
                // 上传任务化后只把这个入口置灰防重复点，不再跟 isBusy 绑在一起锁全页。
                enabled: !player.isUploading && player.hasServerAccess,
                child: const ListTile(
                  dense: true,
                  contentPadding: EdgeInsets.zero,
                  leading: Icon(Icons.cloud_upload_outlined),
                  title: Text('上传音乐到服务器'),
                ),
              ),
              // 批量导入歌词：放溢出菜单，不挤工具栏（所有者说 UI 之后自己重做）。
              PopupMenuItem(
                value: 'importLyrics',
                enabled: !player.isBusy && player.hasServerAccess,
                child: const ListTile(
                  dense: true,
                  contentPadding: EdgeInsets.zero,
                  leading: Icon(Icons.lyrics_outlined),
                  title: Text('批量导入歌词'),
                ),
              ),
              PopupMenuItem(
                value: 'clean',
                enabled: player.tracks.isNotEmpty,
                child: const ListTile(
                  dense: true,
                  contentPadding: EdgeInsets.zero,
                  leading: Icon(Icons.cleaning_services_outlined),
                  title: Text('清理不存在的文件'),
                ),
              ),
            ],
          ),
            ],
          ),
          body: Column(
            children: [
          if (player.error != null) _ErrorBanner(message: player.error!),
          // Tab 栏（用户 2026-12-01：LG 的「文件夹/专辑/播放列表/歌曲」
          // 改成「文件夹 / 云端」）。放在 body 顶部而不是 AppBar.bottom，
          // 是因为迷你条也要占底、AppBar 已经有两个 action 了。
          _MusicTabBar(
            index: _tab,
            onChanged: (i) {
              setState(() => _tab = i);
              _tabCtrl.animateToPage(
                i,
                duration: const Duration(milliseconds: 220),
                curve: Curves.easeOut,
              );
            },
            isDark: isDark,
          ),
          Expanded(
            // 空曲库时仍允许停在「歌单」页（歌单本身可能已有内容）。
            // 歌单现在是第 0 页（空曲库也该能进去看歌单）
            child: player.tracks.isEmpty && _tab != 0
                ? _EmptyMusicLibrary(onImport: () => _importFiles(context))
                : PageView(
                    controller: _tabCtrl,
                    onPageChanged: (i) => setState(() => _tab = i),
                    // 顺序必须和 `_MusicTabBar._labels` 一一对应：
                    // 歌单(0) / 云端(1) / 文件夹(2)
                    children: [
                      _buildPlaylistTab(player, isDark),
                      _buildCloudTab(context, player, track, isDark),
                      _buildLocalTab(context, player, track, isDark),
                    ],
                  ),
          ),
          // 底部迷你播放条常驻（用户 2026-12-01 定了「跟 LG 一样」）。
          _MiniPlayer(
            player: player,
            track: track,
            isDark: isDark,
            onOpenFavorites: () => _jumpToFavorites(context),
            coverKey: _miniCoverKey,
            flyKeys: _miniFly,
            flyHidden: _flyHidden,
            // 2026-12-11：进度离开 0 就冻结（拖动的第一帧、点击动画的第一帧都会走到这里），
            // 回到 0 就解冻并重新测量。冻结前最后一次测量用的是静止状态下的正常宽度。
            textFrozen: _sheetProgress > 0,
            onSheetProgressDelta: _nudgeSheet,
            coverHidden: _sheetProgress > 0.01 && _sheetProgress < 0.99,
            onSheetSettle: _settleSheet,
            onSheetOpen: () {
              _sheetCtrl.value = _sheetProgress;
              _sheetCtrl.animateTo(1, curve: Curves.easeOutCubic);
            },
          ),
            ],
          ),
        ),

          // 沉浸页浮层：进度 0 时完全不构建（省一层开销）。
          // 用 Transform 而不是路由，才能跟着手指走。它现在是根 Stack 的孩子，
          // 画在 Scaffold 之后 → 直接盖住 AppBar（顶部栏本身仍在、高度正常）。
          // 从状态栏下沿开始（外层 Padding(top: 状态栏高) + 内层去掉重复 top padding），
          // 所以只给状态栏留位置，顶部内容不会被压到状态栏上。
          if (_sheetProgress > 0)
            Positioned.fill(
              child: Padding(
                padding: EdgeInsets.only(top: media.padding.top),
                child: MediaQuery.removePadding(
                  context: context,
                  removeTop: true,
                  child: Transform.translate(
                    offset: Offset(
                        0, (1 - _sheetProgress) * screenH),
                    child: _ImmersivePlayerScreen(
                      key: _sheetKey,
                      sheetProgress: _sheetProgress,
                      coverKey: _bigCoverKey,
                      flyKeys: _bigFly,
                      flyHidden: _flyHidden,
                      coverHidden:
                          _sheetProgress > 0.01 && _sheetProgress < 0.99,
                      onOpenLyrics: () => _openLyricsScreen(context, () {
                        _sheetCtrl.stop();
                        _sheetCtrl.value = _sheetProgress;
                        _sheetCtrl.animateTo(0, curve: Curves.easeOutCubic);
                      }),
                      // 下拉和迷你条上滑走同一条进度（2026-12-07）：
                      // 以前下拉先用沉浸页自己的 `_drag` 平移/缩放，松手才交给进度，
                      // 于是「先上下动画、松手再飞封面」两段。现在手一动进度就减，
                      // 飞行封面全程跟手。
                      onDragDelta: _nudgeSheet,
                      onDragSettle: _settleSheetDown,
                      onCollapseTap: () {
                        _sheetCtrl.stop();
                        _sheetCtrl.value = _sheetProgress;
                        _sheetCtrl.animateTo(0, curve: Curves.easeOutCubic);
                      },
                    ),
                  ),
                ),
              ),
            ),

          // 拖动中间的「飞行封面」：从迷你条那张 44x44，插值长成沉浸页的居中方块。
          //
          // 只在 0 < 进度 < 1 时出现 —— 两端都交给各自的正常布局，
          // 这样不会出现「两个封面同时画」的重影。
          //
          // ⚠️ 它画在**最上层**、用屏幕坐标，所以不受沉浸页那层
          // `Transform.translate` 影响；起点和终点都由 [_miniCoverRect] /
          // [_bigCoverRect] 直接算出来，不依赖 GlobalKey（沉浸页在移动时
          // `localToGlobal` 拿到的是"正在走的位置"，不是终点）。
          //
          // ## 为什么插值用**线性**、不是 easeOutCubic（2026-12-02）
          //
          // 用户报的是：「手不放、mini 图往上托，mini 的图到沉浸的图最后还是很大，
          // 松手后才显示为沉浸页该有的大小。」
          //
          // 上下两层用的曲线本来就不一样：
          //   - 整页升起（上面那个 `Transform.translate`）用的是**原始进度**，
          //     手指拖多少、它就升多少（跟手，这是他明确要的）；
          //   - 封面这里是 `easeOutCubic`，它在进度 0.35 时就已经跑完 72% 的行程。
          // 于是**手还按着、整页才升起三分之一，封面已经快涨到终点了** ——
          // 看上去就是"图特别大、和整页不成比例"，一松手整页补满才恢复正常。
          //
          // 换成 `t`（线性）：封面和整页同步上升，拖多少长多少，松手那一刻
          // 它正好就在终点上，不会再有"最后缩一下"的跳变。
          if (track != null &&
              _sheetProgress > 0.01 &&
              _sheetProgress < 0.99)
            Positioned.fromRect(
              // 起点、终点都**实测**（2026-12-07）；量不到（首帧）才退回手算。
              rect: Rect.lerp(
                _measure(_miniCoverKey, _stackKey) ?? _miniCoverRect(context),
                // 沉浸页在根 Stack 里从状态栏下沿开始；量到的是相对沉浸页左上角的
                // 局部坐标，换成根 Stack 坐标要加回状态栏高度。
                (_measure(_bigCoverKey, _sheetKey)
                        ?.shift(Offset(0, media.padding.top))) ??
                    _bigCoverRect(context),
                _sheetProgress,
              )!,
              child: ClipRRect(
                // 10 = 迷你条圆角，14 = `_CoverArt` 圆角。
                borderRadius: BorderRadius.circular(
                  10 + 4 * _sheetProgress,
                ),
                child: player.artwork != null
                    ? Image.memory(
                        player.artwork!,
                        fit: BoxFit.cover,
                        gaplessPlayback: true,
                      )
                    : ColoredBox(
                        color: isDark
                            ? const Color(0xFF1E293B)
                            : const Color(0xFFE2E8F0),
                      ),
              ),
            ),
          // 迷你条其余元素的飞行副本（2026-12-07），规则同上。
          if (track != null && _flyMid)
            ..._flyingElements(player, track, isDark),
        ],
      ),
    );
  }

  /// 0 = 文件夹，1 = 云端。
  int _tab = 0;

  /// 沉浸页浮层的展开进度：0 = 收起（只剩迷你条），1 = 完全展开。
  ///
  /// ## 为什么不再用路由（2026-12-02）
  ///
  /// 用户要的是「迷你条拖着走、整页跟着升起来、音乐图片也从迷你条那张小图跟手变成大方块」。
  /// 路由转场是**离散**的（要么没开、要么开着），手拖到一半插不进去；
  /// Hero 这条路试了三轮都没出效果（桌面端也没有设备可验）。
  /// 改成音乐页 Stack 里的一层浮层，由这个 0→1 的进度驱动：
  /// 拖多少它就升起多少，松手再按手势决定补满还是退回。
  double _sheetProgress = 0;

  /// 飞行封面所在的 Stack（起点换算用）。
  final GlobalKey _stackKey = GlobalKey();

  /// 迷你条那张 44x44 封面。
  final GlobalKey _miniCoverKey = GlobalKey();

  /// 沉浸页整层（在 `Transform.translate` 里面）。
  final GlobalKey _sheetKey = GlobalKey();

  /// 沉浸页当前歌那一页的大封面。
  final GlobalKey _bigCoverKey = GlobalKey();

  /// 歌名 / 歌手 / 红心 / 上一首 / 播放 / 下一首：迷你条一份、沉浸页一份。
  final _FlyKeys _miniFly = _FlyKeys();
  final _FlyKeys _bigFly = _FlyKeys();

  bool get _flyMid => _sheetProgress > 0.01 && _sheetProgress < 0.99;

  /// 拖动中间且 12 个位置都量到了，才把两头真元素藏起来交给飞行层。
  bool get _flyHidden => _flyMid && _flyRects() != null;

  /// 起飞时的端点快照（2026-12-11）。
  ///
  /// 原来 `_flyRects()` 每帧重新 `_measure()`，拖动中迷你条自己在变形，
  /// 起点 rect 跟着漂。现在第一次在飞行中量齐就存下来，整段飞行（含松手回弹、
  /// 取消退回）都用它；进度回到 0/1 或屏幕尺寸变化时在 build 开头作废。
  List<Rect>? _flySnap;
  Size? _flySnapSize;

  /// 起飞时锁定的文本：飞行中途换歌不让飞行副本跳字，落地后真元素自然同步。
  String _flySnapTitle = '';
  String _flySnapArtist = '';

  /// 每段文字在「较宽那端」排一次版的结果尺寸，跟快照同生同灭。
  final Map<int, Size> _flyTextSize = {};

  /// 按 [_FlyKeys.all] 顺序返回 [起点0, 终点0, 起点1, 终点1, ...]；
  /// 任何一个量不到就返回 null（整组不飞，真元素照常显示）。
  /// 飞行中优先返回快照（见 [_flySnap]）。
  List<Rect>? _flyRects() {
    if (_flySnap != null) return _flySnap;
    final live = _measureFlyRects();
    if (live != null && _flyMid) {
      _flySnap = live;
      _flyTextSize.clear();
      // ⚠️ 这里在 build 期间被调用（经 _flyHidden / _flyingElements），
      // 不能用 context.read（provider 在 debug 下会断言），用 listen:false。
      final tr = Provider.of<MusicPlayerProvider>(context, listen: false)
          .currentTrack;
      _flySnapTitle = tr?.title ?? '';
      _flySnapArtist =
          (tr != null && tr.artist.isNotEmpty) ? tr.artist : '未知歌手';
    }
    return live;
  }

  /// 实测 12 个位置（不走快照）。
  List<Rect>? _measureFlyRects() {
    final a = _miniFly.all, b = _bigFly.all;
    final out = <Rect>[];
    // 沉浸页现在从状态栏下沿开始（根 Stack 里盖住 AppBar）；`_measure(_, _sheetKey)`
    // 给的是相对沉浸页左上角的坐标，换成根 Stack 坐标要补上状态栏高度。
    final topInset = MediaQuery.paddingOf(context).top;
    for (var i = 0; i < a.length; i++) {
      final ra = _measure(a[i], _stackKey);
      final rbLocal = _measure(b[i], _sheetKey);
      if (ra == null || rbLocal == null) return null;
      final rb = rbLocal.shift(Offset(0, topInset));
      out
        ..add(ra)
        ..add(rb);
    }
    return out;
  }

  /// 迷你条元素的飞行副本，插值规则同飞行封面（线性跟手）。
  List<Widget> _flyingElements(
      MusicPlayerProvider player, MusicTrack track, bool isDark) {
    final r = _flyRects();
    if (r == null) return const [];
    final t = _sheetProgress;
    final accent = isDark ? const Color(0xFF7DD3FC) : const Color(0xFF0284C7);
    final fav = player.isCurrentFavorite;
    final favColor = fav
        ? const Color(0xFFE11D48)
        : (isDark ? Colors.white54 : Colors.black45);
    Rect at(int i) => Rect.lerp(r[i * 2], r[i * 2 + 1], t)!;
    final scaler = MediaQuery.textScalerOf(context);
    final dir = Directionality.of(context);
    // 飞行层是根 Stack 里 Scaffold 的兄弟，没有 Material 提供的 DefaultTextStyle；
    // 不显式给颜色/去掉装饰时 Text 会落到 Flutter 的 fallback 样式（红字黄下划线）。
    final baseTextColor = Theme.of(context).textTheme.bodyMedium?.color ??
        (isDark ? Colors.white : const Color(0xFF0F172A));
    // 文字：排一次版 + 等比缩放（2026-12-11）。
    //
    // 以前是 `overflow: ellipsis` + 字号 14→20 插值：宽度每帧在变，
    // 「放不放得下」是二态，跨线那一帧完整↔省略号翻转 —— 展开、收起都闪。
    // 现在：在两端中**较宽那端**、用**那端的字号**排一次版（宽度固定，
    // 省略与否在这里一次定死），飞行中只做单一比例的等比缩放，不分别拉伸宽高。
    // 两个方向用同一份排版（快照决定，与拖动方向无关）。
    Widget text(int i, String s, TextStyle from, TextStyle to) {
      final a = r[i * 2], b = r[i * 2 + 1];
      final wideTo = b.width >= a.width;
      final wide = wideTo ? b : a;
      final wideStyle = wideTo ? to : from;
      final narrowStyle = wideTo ? from : to;
      final box = _flyTextSize.putIfAbsent(i, () {
        // ⚠️ 必须传 textScaler，否则量出来的宽和真实渲染不一致。
        final tp = TextPainter(
          text: TextSpan(text: s, style: wideStyle),
          textDirection: dir,
          textScaler: scaler,
          maxLines: 1,
          ellipsis: '…',
        )..layout(maxWidth: wide.width);
        final sz = tp.size;
        tp.dispose();
        return sz;
      });
      final cur = at(i);
      if (box.width <= 0 || box.height <= 0) {
        return Positioned.fromRect(rect: cur, child: const SizedBox.shrink());
      }
      // 比例：宽端 = 1，窄端 = 两端字号比（落地时字形大小与真元素一致），
      // 中间线性；再按当前高度封顶，避免竖向溢出。只有一个 k，字不会变形。
      final kNarrow =
          (narrowStyle.fontSize ?? 14) / (wideStyle.fontSize ?? 14);
      final p = wideTo ? t : 1 - t; // 1 = 在宽端
      var k = kNarrow + (1 - kNarrow) * p;
      if (box.height * k > cur.height) k = cur.height / box.height;
      final fromColor = from.color ?? baseTextColor;
      final toColor = to.color ?? baseTextColor;
      return Positioned.fromRect(
        rect: cur,
        child: ClipRect(
          child: Align(
            alignment:
                Alignment.lerp(Alignment.centerLeft, Alignment.center, t)!,
            child: SizedBox(
              width: box.width * k,
              height: box.height * k,
              child: OverflowBox(
                alignment: Alignment.topLeft,
                minWidth: wide.width,
                maxWidth: wide.width,
                minHeight: box.height,
                maxHeight: box.height,
                child: Transform.scale(
                  scale: k,
                  alignment: Alignment.topLeft,
                  // 宽度恒为 wide.width：省略号只在这一个宽度下判一次，
                  // 飞行中不会再翻转。颜色是连续量，照常插值。
                  child: Text(s,
                      maxLines: 1,
                      softWrap: false,
                      overflow: TextOverflow.ellipsis,
                      style: wideStyle.copyWith(
                          color: Color.lerp(fromColor, toColor, t),
                          decoration: TextDecoration.none)),
                ),
              ),
            ),
          ),
        ),
      );
    }
    Widget icon(int i, IconData d, double from, double to, Color? c,
            {Color? bg}) =>
        Positioned.fromRect(
          rect: at(i),
          child: Container(
            alignment: Alignment.center,
            decoration: bg == null
                ? null
                : BoxDecoration(color: bg, shape: BoxShape.circle),
            child: Icon(d, size: from + (to - from) * t, color: c),
          ),
        );
    return [
      // 文本用起飞时锁定的那份（中途换歌不跳字）。
      text(0, _flySnapTitle,
          const TextStyle(fontSize: 14, fontWeight: FontWeight.w600),
          const TextStyle(fontSize: 20, fontWeight: FontWeight.w700)),
      text(
          1,
          _flySnapArtist,
          TextStyle(
              fontSize: 11, color: isDark ? Colors.white60 : Colors.black54),
          TextStyle(
              fontSize: 13, color: isDark ? Colors.white70 : Colors.black54)),
      icon(2, fav ? Icons.favorite_rounded : Icons.favorite_border_rounded,
          22, 24, favColor),
      icon(3, Icons.skip_previous, 26, 34, null),
      icon(
          4,
          player.isPlaying ? Icons.pause_rounded : Icons.play_arrow_rounded,
          28,
          40,
          accent,
          bg: accent.withValues(alpha: 0.14 * t)),
      icon(5, Icons.skip_next, 26, 34, null),
    ];
  }

  /// 量 [key] 相对 [ancestorKey] 的矩形。
  ///
  /// 大封面相对的是**沉浸页自身**而不是 Stack：沉浸页 `Positioned.fill`
  /// 原点就是 Stack 的 (0,0)，所以相对它量出来的正好是进度 = 1 时的终点，
  /// 和它此刻被 `Transform.translate` 推到哪里无关（build 里拿到的是上一帧的
  /// 布局，若用屏幕坐标再减当前位移，会差一帧，快动画时终点会抖）。
  Rect? _measure(GlobalKey key, GlobalKey ancestorKey) {
    final box = key.currentContext?.findRenderObject();
    final anc = ancestorKey.currentContext?.findRenderObject();
    if (box is! RenderBox || anc is! RenderBox) return null;
    if (!box.attached || !anc.attached || !box.hasSize) return null;
    return box.localToGlobal(Offset.zero, ancestor: anc) & box.size;
  }

  /// 沉浸页下拉松手：拖过 1/4 屏高（进度 < 0.75）或向下甩速 > 900 就收起，
  /// 否则弹回 —— 阈值沿用原来 `_drag` 那套。
  void _settleSheetDown(double velocity) {
    final collapse = _sheetProgress < 0.75 || velocity > 900;
    _sheetCtrl.value = _sheetProgress;
    _sheetCtrl.animateTo(collapse ? 0 : 1, curve: Curves.easeOutCubic);
  }

  /// 点迷你条（不是拖）时，把进度平滑推到 1 / 拉回 0。
  late final AnimationController _sheetCtrl = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 260),
  )..addListener(() {
      if (!mounted) return;
      setState(() => _sheetProgress = _sheetCtrl.value);
    });

  /// 拖拽跟手时直接改进度（不走 controller，避免两边打架）。
  void _nudgeSheet(double delta) {
    _sheetCtrl.stop();
    final v = (_sheetProgress + delta).clamp(0.0, 1.0);
    if (v == _sheetProgress) return;
    setState(() => _sheetProgress = v);
  }

  /// 迷你条那张小封面在屏幕上的位置。
  ///
  /// 迷你条是 Column 末尾的一条：`SafeArea(top:false)` 里
  /// `Padding(12, 8, 4, 8)` 包着 44x44 的封面，所以它距屏幕底是
  /// `bottomPadding + 8 + 44 + 8`，我们只关心封面的左上角。
  Rect _miniCoverRect(BuildContext context) {
    final mq = MediaQuery.of(context);
    const barH = 60.0; // 8 + 44 + 8
    return Rect.fromLTWH(
      12,
      mq.size.height - mq.padding.bottom - barH + 8,
      44,
      44,
    );
  }

  /// 沉浸页大封面的目标位置（进度 = 1 时）。
  ///
  /// 版面来自 `_ImmersivePlayerScreen` 的 `Column`，逐层算：
  ///
  /// ```
  /// SafeArea(top)                       ← 起点 = padding.top
  ///   _topBar                           ← Row 里是 48dp 的 IconButton + 上下 4dp
  ///   Expanded(flex: 10)  ← 封面区
  ///   Expanded(flex: 11)  ← 下方区
  ///   SizedBox(height: 16)
  /// ```
  ///
  /// 封面区高 = (可用高 − 顶栏 − 16) × 10 / 21，里面再套
  /// `Padding(vertical: 8)` + `AspectRatio(1)` + `Center`，
  /// 所以边长 = min(封面区高 − 16, 屏宽 − 20)。
  ///
  /// ⚠️ 2026-12-02 第二次修这个函数。上一轮把"扁矩形"改成正方形，但**漏了顶栏**
  /// —— 直接把 `availH × 10/21` 当成封面区高。实际顶栏还占掉约 52dp，
  /// 于是这里算出来的正方形比沉浸页里真正那张**大了一圈、位置也偏高**。
  /// 表现就是用户这次报的：「手不放、mini 图到沉浸的图最后还是很大，
  /// 松手后才显示为沉浸页该有的大小」—— 插值终点偏大，进度走到 1 时
  /// 换回真正的封面就缩了一下。
  Rect _bigCoverRect(BuildContext context) {
    final mq = MediaQuery.of(context);
    // 顶栏：`_topBar` 是 `Padding(4,4,4,0)` 包一个 Row，
    // Row 里的 IconButton 默认 48dp 高 → 合计 52。
    const topBarH = 52.0;
    // Column 末尾那个 `SizedBox(height: 16)`。
    const tailH = 16.0;

    final availH = mq.size.height - mq.padding.top - mq.padding.bottom;
    final areaH = ((availH - topBarH - tailH) * 10 / 21).clamp(0.0, availH);

    // 封面是**正方形**（`AspectRatio(1)` 套 `Center`），边长只有一个数：
    // 宽度上限（屏宽 - 20，PageView 每页左右各 10）和高度上限
    // （封面区高 - 16，每页上下各 8）取小。
    // ⚠️ PageView 是 `viewportFraction: 0.8`，每页宽 = 屏宽 × 0.8（2026-12-07 补上，
    // 之前漏了，兜底终点偏大约 11%）。
    final side = (areaH - 16).clamp(0.0, mq.size.width * 0.8 - 20);
    return Rect.fromLTWH(
      (mq.size.width - side) / 2,
      mq.padding.top + topBarH + (areaH - side) / 2,
      side,
      side,
    );
  }
  /// mini 条红心提示里那句「去看看」：直接打开「我喜欢的音乐」。
  ///
  /// ⚠️ 必须先收掉沉浸页浮层再 push。不收的话压上去的详情页底下还挂着
  /// 播放浮层，返回时会先掉回浮层、再掉回音乐页，像浏览器叠栈
  /// （用户 2026-11-30 报过同一个形状）。
  ///
  /// ⚠️ 动画是异步的：不能 `await` 它再 push —— 用户要的是"点了立刻看到"，
  /// 260ms 的收起动画等着会显得迟钝。所以这里**只启动收起动画、紧接着 push**，
  /// 浮层在详情页底下收，用户返回时它已经收完了。
  void _jumpToFavorites(BuildContext context) {
    final fav = context.read<MusicPlayerProvider>().favoritesPlaylist;
    if (fav == null) return;
    if (_sheetProgress > 0) {
      _sheetCtrl.stop();
      _sheetCtrl.value = _sheetProgress;
      _sheetCtrl.animateTo(0, curve: Curves.easeOutCubic);
    }
    Navigator.push(
      context,
      MaterialPageRoute<void>(
        builder: (_) => _PlaylistDetailScreen(playlistId: fav.id),
      ),
    );
  }

  /// 松手后收口：过半或甩速够就补满，否则退回。
  void _settleSheet(double velocity) {
    final expand = _sheetProgress > 0.35 || velocity < -700;
    if (expand) {
      _sheetCtrl.value = _sheetProgress;
      _sheetCtrl.animateTo(1, curve: Curves.easeOutCubic);
    } else {
      _sheetCtrl.value = _sheetProgress;
      _sheetCtrl.animateTo(0, curve: Curves.easeOutCubic);
    }
  }

  /// 「文件夹」Tab：本地文件夹列表 + 歌单区。
  ///
  /// 用 `CustomScrollView` 而不是 `ListView(children: [...])`：
  /// 歌单区是横向滚动的，嵌在竖向列表里必须是独立的 sliver，
  /// 否则会在 `Column`/`ListView` 里得到「无界高度」的布局错误。
  Widget _buildLocalTab(
    BuildContext context,
    MusicPlayerProvider player,
    MusicTrack? current,
    bool isDark,
  ) {
    final grouped = player.localTracksByFolder;
    final folders = grouped.keys.toList();

    return CustomScrollView(
      slivers: [
        if (folders.isEmpty)
          const SliverToBoxAdapter(
            child: Padding(
              padding: EdgeInsets.all(32),
              child: Center(
                child: Text(
                  '还没有本地音乐。点右上角的文件夹图标导入。',
                  textAlign: TextAlign.center,
                ),
              ),
            ),
          )
        else
          SliverList(
            delegate: SliverChildBuilderDelegate(
              (_, i) {
                final folder = folders[i];
                final items = grouped[folder]!;
                return Padding(
                  padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
                  child: _FolderRow(
                    name: folder,
                    count: items.length,
                    playingHere:
                        current != null && items.any((t) => t.id == current.id),
                    isDark: isDark,
                    onOpen: () {
                      Navigator.push(
                        context,
                        MaterialPageRoute<void>(
                          builder: (_) => _FolderSongsScreen(folder: folder),
                        ),
                      );
                    },
                    onPlayAll: () {
                      // ⚠️ 带上队列：点了这个文件夹的歌，下一首接这个文件夹的。
                      if (items.isNotEmpty) {
                        player.playTrack(items.first, queue: items, label: '文件夹：$folder');
                      }
                    },
                  ),
                );
              },
              childCount: folders.length,
            ),
          ),

        const SliverPadding(padding: EdgeInsets.only(bottom: 16)),
      ],
    );
  }

  /// 「歌单」Tab（用户 2026-12-02：新增歌单分组，三个标签可左右滑动）。
  ///
  /// 「我的歌单」原来在文件夹页底部，现在独立成一格 ——
  /// 歌单混在文件夹列表里不好找，文件夹多了还要滚很久才看得到。
  Widget _buildPlaylistTab(MusicPlayerProvider player, bool isDark) {
    return CustomScrollView(
      slivers: [
        SliverToBoxAdapter(
          child: _PlaylistSection(player: player, isDark: isDark),
        ),
        const SliverPadding(padding: EdgeInsets.only(bottom: 16)),
      ],
    );
  }

  /// 「云端」Tab：服务器曲目平铺。
  Widget _buildCloudTab(
    BuildContext context,
    MusicPlayerProvider player,
    MusicTrack? current,
    bool isDark,
  ) {
    final items = player.serverTracks;
    // 上传中的条目排在真实曲目前面。已完成的那条要等列表里**真的出现**这首歌
    // （serverId 对上）才藏起来 —— 否则会闪一下消失、刷新后又出现。
    final serverIds = items.map((t) => t.serverId).toSet();
    final uploads = player.uploadTasks
        .where((u) => !(u.state == UploadState.done &&
            u.serverId != null &&
            serverIds.contains(u.serverId)))
        .toList();
    final headline = player.uploadHeadline;
    if (items.isEmpty && uploads.isEmpty && headline == null) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(32),
          child: Text(
            player.hasServerAccess
                ? '云端还没有歌。可以点右上角菜单里的「上传音乐到服务器」。'
                : '还没连上服务器。',
            textAlign: TextAlign.center,
            style: TextStyle(
              color: isDark ? Colors.white60 : Colors.black54,
            ),
          ),
        ),
      );
    }
    const actionCount = 1;
    final headerCount = headline == null ? 0 : 1;
    return ListView.builder(
      padding: const EdgeInsets.fromLTRB(16, 8, 16, 16),
      itemCount: actionCount + headerCount + uploads.length + items.length,
      itemBuilder: (_, i) {
        if (i == 0) {
          return _CloudDownloadActionBar(
            player: player,
            onDownloadAll: () => _downloadAllCloudTracks(context, player),
            onPauseAll: () => _pauseAllCloudDownloads(context, player),
            onResumeAll: () => _resumeAllCloudDownloads(context, player),
          );
        }
        final j = i - actionCount;
        if (j < headerCount) {
          return _UploadHeadline(
            text: headline!,
            progress:
                player.isUploadQueueActive ? player.uploadTotalProgress : null,
            isDark: isDark,
          );
        }
        final k = j - headerCount;
        if (k < uploads.length) {
          final u = uploads[k];
          // ⚠️ 上传条目不是服务器曲目：不给 onTap，不走播放 / 下载，只给重试 / 取消。
          return Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child: _UploadTaskTile(
              task: u,
              isDark: isDark,
              onRetry: () => player.retryUpload(u.id),
              onCancel: () => player.cancelUpload(u.id),
            ),
          );
        }
        final item = items[k - uploads.length];
        return Padding(
          padding: const EdgeInsets.only(bottom: 8),
          child: _TrackTile(
            track: item,
            selected: item.id == current?.id,
            playing: item.id == current?.id && player.isPlaying,
            downloaded: player.isDownloaded(item),
            cached: player.isCached(item),
            // ⚠️ 点云端歌 = 队列是云端列表（用户：「点击云端的歌就放云端的」）。
            onTap: () => player.playTrack(item, queue: items, label: '云端'),
            onDelete: () => player.removeTrack(item),
            // 真下载（2026-12-13）：直接入队，进度显示在这一行上，不再弹「已保存」。
            onDownload: () => player.downloadTrack(item),
          ),
        );
      },
    );
  }

  Future<void> _downloadAllCloudTracks(
    BuildContext context,
    MusicPlayerProvider player,
  ) async {
    await player.downloadAllServerTracks();
    if (!context.mounted) return;
    final notice = player.takeNotice();
    if (notice != null) {
      ScaffoldMessenger.of(context)
        ..clearSnackBars()
        ..showSnackBar(SnackBar(content: Text(notice)));
    }
  }

  void _pauseAllCloudDownloads(
    BuildContext context,
    MusicPlayerProvider player,
  ) {
    player.pauseAllDownloads();
    final notice = player.takeNotice();
    if (context.mounted && notice != null) {
      ScaffoldMessenger.of(context)
        ..clearSnackBars()
        ..showSnackBar(SnackBar(content: Text(notice)));
    }
  }

  Future<void> _resumeAllCloudDownloads(
    BuildContext context,
    MusicPlayerProvider player,
  ) async {
    await player.resumeAllDownloads();
    if (!context.mounted) return;
    final notice = player.takeNotice();
    if (notice != null) {
      ScaffoldMessenger.of(context)
        ..clearSnackBars()
        ..showSnackBar(SnackBar(content: Text(notice)));
    }
  }

  Future<void> _cleanMissing(BuildContext context) async {
    final player = context.read<MusicPlayerProvider>();
    await player.clearMissingFiles();
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..clearSnackBars()
      ..showSnackBar(const SnackBar(content: Text('已清理不存在的音乐文件')));
  }

  /// 整目录导入，并把结果说清楚。
  ///
  /// ⚠️ 必须区分「没找到音频」和「都在库里了」—— 用户点了按钮一首没加时，
  /// 如果只弹一句「完成」，他只会以为功能坏了。这两种情况的原因完全不同，
  /// 补救动作也不同（前者去换个目录，后者本来就没事）。
  /// 逐首挑选本地音乐（菜单 / 空曲库两个入口都走这里）。
  ///
  /// 2026-12-01 之前，这两个入口都是直接 `player.importFiles()` ——
  /// **不 await、不提示**。而隔壁 [_importFolder] 一直是给了提示的
  /// （「已导入 N 首」/ 失败原因 / 「没有新增」）。同一个页面两个导入入口
  /// 反馈不一致，用户点「导入本地音乐」时如果一首都没进来，屏幕上什么都不会发生。
  ///
  /// 这很可能就是他 2026-11-30 报「**选择本地歌曲有问题**」的那部分 ——
  /// 当时他急着出门，只留了这一句话，没展开具体现象。
  /// 现在和文件夹导入用同一套说法，至少"没成功"这件事会明确说出来。
  Future<void> _importFiles(BuildContext context) async {
    final player = context.read<MusicPlayerProvider>();
    final before = player.tracks.length;
    await player.importFiles();
    if (!context.mounted) return;
    final added = player.tracks.length - before;

    final String msg;
    if (player.error != null) {
      msg = player.error!;
    } else if (player.permissionDenied) {
      // ⚠️ 这一支必须单独说：没权限和"没有文件"表现完全一样（都是一首没进来），
      // 但处置完全不同 —— 一个要去系统设置里开权限，一个要换文件夹。
      msg = '没有读取音频的权限，请在系统设置里允许「音乐和音频」访问后重试';
    } else if (added > 0) {
      msg = '已导入 $added 首';
    } else if (added == 0 && player.lastImportCount == 0) {
      // 三种情况都会走到这里，且都**必须说出来**，否则就是"点了没反应"：
      // ① 用户点了取消（FilePicker 返回 null）；
      // ② 选中的文件读不到（Android 上 file_picker 某些来源给的是
      //    content:// 或缓存路径，`File(path).existsSync()` 为假，
      //    那些文件会被静默跳过）；
      // ③ 全是曲库里已经有的（按路径去重）。
      msg = '没有新增音频（可能已全部导入过，或选中文件读不到）';
    } else {
      msg = '已导入 $added 首';
    }

    ScaffoldMessenger.of(context)
      ..clearSnackBars()
      ..showSnackBar(SnackBar(content: Text(msg)));
  }

  Future<void> _importFolder(BuildContext context) async {
    final player = context.read<MusicPlayerProvider>();
    final before = player.tracks.length;
    await player.importFolder();
    if (!context.mounted) return;
    final after = player.tracks.length;
    final added = after - before;
    final String msg;
    if (player.error != null) {
      msg = player.error!;
    } else if (player.permissionDenied) {
      msg = '没有读取音频的权限，请在系统设置里允许「音乐和音频」访问后重试';
    } else if (added > 0) {
      msg = '已导入 $added 首';
    } else {
      msg = '这个文件夹里没有新增音频（可能都已导入，或不含支持的格式）';
    }
    ScaffoldMessenger.of(context)
      ..clearSnackBars()
      ..showSnackBar(SnackBar(content: Text(msg)));
  }

  Future<void> _upload(BuildContext context) async {
    final player = context.read<MusicPlayerProvider>();
    await player.uploadToServer();
    if (!context.mounted) return;
    // 任务化后这里只报「入队了几首」，进度和最终汇总在云端列表顶部那一行。
    // lastActionMessage 带「含 N 份歌词」的汇总；都为空时（如取消）不弹提示。
    final n = player.lastUploadEnqueued;
    final msg = player.error ??
        (n > 0 ? '已加入上传队列 $n 首，进度见「云端」列表' : null);
    if (msg == null) return;
    // 长文案给更长的停留时间：4 秒读不完「K 首歌词没传 + 原因」，
    // 一闪而过等于没报。短文案保持默认，免得每条提示都赖在屏幕上。
    final long = msg.length > 40;
    ScaffoldMessenger.of(context)
      ..clearSnackBars()
      ..showSnackBar(SnackBar(
        content: Text(msg),
        duration:
            long ? const Duration(seconds: 10) : const Duration(seconds: 4),
      ));
  }

  Future<void> _importLyrics(BuildContext context) async {
    final player = context.read<MusicPlayerProvider>();
    ScaffoldMessenger.of(context)
      ..clearSnackBars()
      ..showSnackBar(const SnackBar(content: Text('正在导入歌词，选完目录后请稍等')));
    await player.importLyricsFromFolder();
    if (!context.mounted) return;
    final msg = player.error ?? player.lastActionMessage;
    final messenger = ScaffoldMessenger.of(context)..clearSnackBars();
    // 两者都空 = 用户取消了选目录，不弹提示。
    if (msg != null) {
      // 长文案给更长的停留时间：4 秒读不完「K 首歌词没传 + 原因」，
      // 一闪而过等于没报。短文案保持默认，免得每条提示都赖在屏幕上。
      final long = msg.length > 40;
      messenger.showSnackBar(SnackBar(
        content: Text(msg),
        duration:
            long ? const Duration(seconds: 10) : const Duration(seconds: 4),
      ));
    }
  }

  /// 歌词面板：全屏滚动歌词 + 导入 / 删除 / 重读。
  ///
  /// 用 `showModalBottomSheet` 而不是新页面：歌词是「看一眼正在唱什么」，
  /// 不是一条独立的导航路径，退出去还得再找音乐页。
  /// 沉浸页单击 → 整屏歌词页。
  ///
  /// 浮层还在底下那条不收起：从歌词屏**单击**返回时应该回到沉浸页原样，
  /// 而不是先掉回音乐页。所以这里只是压一个新路由上去。
  ///
  /// `onCollapse` 透传给歌词屏：歌词屏的收起按钮要和沉浸页的**同一个行为**
  /// —— 收起整个播放浮层（回音乐页），而不是只退回沉浸页。
  /// 两条路分工（用户 2026-12-02 指定）：
  ///   单击屏幕      → 只回沉浸页
  ///   收起按钮/下滑  → 收掉整个浮层
  void _openLyricsScreen(BuildContext context, VoidCallback onCollapse) {
    Navigator.of(context).push(
      PageRouteBuilder<void>(
        opaque: true,
        transitionDuration: const Duration(milliseconds: 240),
        pageBuilder: (_, __, ___) => _LyricsScreen(onCollapse: onCollapse),
        // 从下往上淡入，和沉浸页浮层升起的方向一致。
        transitionsBuilder: (_, anim, __, child) {
          final curved = CurvedAnimation(parent: anim, curve: Curves.easeOutCubic);
          return FadeTransition(
            opacity: curved,
            child: SlideTransition(
              position: Tween<Offset>(
                begin: const Offset(0, 0.06),
                end: Offset.zero,
              ).animate(curved),
              child: child,
            ),
          );
        },
      ),
    );
  }

}

/// 打开「播放列表」面板：当前队列，点一首就跳过去放。
///
/// 用户 2026-12-02：「沉浸页下方加三个按钮：红心、播放列表、功能栏」。
///
/// ## 为什么要用 `ChangeNotifierProvider.value`
///
/// `showModalBottomSheet` 的 builder 拿到的是**一个新的 context**，
/// 它在 Navigator 那一层，不在本页的 ProviderScope 下面 ——
/// 直接 `context.watch` 会抛 "Could not find the correct Provider"。
/// 和 [_openLyricsSheet] 用的是同一招。
///
/// ⚠️ 队列用 `currentOrder` 而不是 `tracks`：用户此刻在听的是**某条队列**
/// （某个文件夹 / 某个歌单 / 云端全部），跟着下一首走的也是这条队列。
/// 列整个曲库会让"点了怎么不是下一首"变成一个谜。
Future<void> _showQueueSheet(
  BuildContext context,
  MusicPlayerProvider player,
  bool isDark,
) async {
  await showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    showDragHandle: true,
    backgroundColor: isDark ? const Color(0xFF0F172A) : Colors.white,
    builder: (_) => ChangeNotifierProvider<MusicPlayerProvider>.value(
      value: player,
      child: _QueueSheet(isDark: isDark),
    ),
  );
}

/// 「播放列表」面板的内容：队列 + 当前那首高亮。
class _QueueSheet extends StatelessWidget {
  const _QueueSheet({required this.isDark});

  final bool isDark;

  @override
  Widget build(BuildContext context) {
    final player = context.watch<MusicPlayerProvider>();
    final order = player.currentOrder;
    final currentId = player.currentTrack?.id;
    final accent = isDark ? const Color(0xFF7DD3FC) : const Color(0xFF0284C7);
    final sub = isDark ? Colors.white60 : Colors.black54;

    final header = Padding(
      padding: const EdgeInsets.fromLTRB(20, 0, 20, 8),
      child: Row(
        children: [
          Expanded(
            child: Text(
              player.queueLabel.isEmpty ? '播放列表' : player.queueLabel,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(fontWeight: FontWeight.w700, fontSize: 16),
            ),
          ),
          Text('${order.length} 首', style: TextStyle(fontSize: 12, color: sub)),
        ],
      ),
    );

    if (order.isEmpty) {
      return Padding(
        padding: const EdgeInsets.fromLTRB(0, 0, 0, 32),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            header,
            const SizedBox(height: 24),
            Text('播放列表是空的', style: TextStyle(color: sub)),
            const SizedBox(height: 24),
          ],
        ),
      );
    }

    return SafeArea(
      top: false,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          header,
          // 限高 + 可滚：歌单可能几百首，不封顶会把整块屏幕顶掉。
          ConstrainedBox(
            constraints: BoxConstraints(
              maxHeight: MediaQuery.of(context).size.height * 0.6,
            ),
            child: ListView.builder(
              shrinkWrap: true,
              itemCount: order.length,
              itemBuilder: (_, i) {
                final t = order[i];
                final on = t.id == currentId;
                return ListTile(
                  dense: true,
                  selected: on,
                  leading: SizedBox(
                    width: 24,
                    child: on
                        // 当前那首给个喇叭，比只改颜色更一眼看出来。
                        ? Icon(Icons.volume_up_rounded,
                            size: 18, color: accent)
                        : Text(
                            '${i + 1}',
                            textAlign: TextAlign.center,
                            style: TextStyle(fontSize: 12, color: sub),
                          ),
                  ),
                  title: Text(
                    t.title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontWeight: on ? FontWeight.w600 : FontWeight.normal,
                      color: on ? accent : null,
                    ),
                  ),
                  subtitle: t.artist.isEmpty
                      ? null
                      : Text(
                          t.artist,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(fontSize: 11, color: sub),
                        ),
                  onTap: () {
                    // 先关面板再播：播放会 notifyListeners 触发整棵树重建，
                    // 面板还开着会看到它闪一下。
                    Navigator.of(context).maybePop();
                    player.playTrack(t, queue: order, label: player.queueLabel);
                  },
                );
              },
            ),
          ),
        ],
      ),
    );
  }
}

/// 打开歌词面板。**主页面和播放详情页共用**。
///
/// 2026-12-01 从 `_MusicScreenState` 的方法提成顶层函数：大播放器挪进详情页之后，
/// 用户在详情页听歌想开歌词，原来得先返回主页面 —— 那正是「多一层页面 =
/// 多一次返回」的代价，不该让高频操作（看歌词）承担。
// 2026-12-16 晚：沉浸页右上角歌词按钮已按所有者要求移除；整屏歌词仍由沉浸页
// 单击进入，这份旧的底部面板 / 入口先原样保留（含注释），不接线。
// ignore: unused_element
Future<void> _openLyricsSheet(BuildContext context) async {
  final player = context.read<MusicPlayerProvider>();
  await showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    showDragHandle: true,
    builder: (sheetContext) => ChangeNotifierProvider.value(
      value: player,
      child: _LyricsSheet(parentContext: context),
    ),
  );
}

/// 歌词底部面板。
///
/// ⚠️ 这里 `watch` 的是**同一个** MusicPlayerProvider（上面用 `.value` 传进来），
/// 所以 position 一直在更新、高亮会跟着走；但 `sheetContext` 是独立的，
/// 关掉面板不会影响音乐页。
class _LyricsSheet extends StatelessWidget {
  const _LyricsSheet({required this.parentContext});

  /// 用来在面板里弹 SnackBar —— 面板自己的 context 关掉后就没了，
  /// 提示要挂在音乐页上才看得见。
  final BuildContext parentContext;

  @override
  Widget build(BuildContext context) {
    final player = context.watch<MusicPlayerProvider>();
    final track = player.currentTrack;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final accent = isDark ? const Color(0xFF7DD3FC) : const Color(0xFF0284C7);
    final height = MediaQuery.of(context).size.height * 0.72;

    return SizedBox(
      height: height,
      child: Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(20, 0, 12, 4),
            child: Row(
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        track?.title ?? '未在播放',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                            fontSize: 16, fontWeight: FontWeight.w700),
                      ),
                      Text(
                        player.lyricsLoading
                            ? '正在读取歌词…'
                            : (player.lyrics.isEmpty
                                ? (player.lyrics.error ?? '暂无歌词（可导入 .lrc）')
                                : '${player.lyrics.length} 行歌词'),
                        style: TextStyle(
                          fontSize: 11,
                          color: Theme.of(context).colorScheme.outline,
                        ),
                      ),
                    ],
                  ),
                ),
                IconButton(
                  tooltip: '导入 .lrc 歌词',
                  icon: const Icon(Icons.file_open_outlined),
                  onPressed: track == null
                      ? null
                      : () async {
                          final count = await player.importLyrics();
                          if (!parentContext.mounted) return;
                          final msg = switch (count) {
                            null => '已取消',
                            -1 => player.error ?? '导入失败',
                            _ => '已导入 $count 行歌词',
                          };
                          ScaffoldMessenger.of(parentContext)
                            ..clearSnackBars()
                            ..showSnackBar(SnackBar(content: Text(msg)));
                        },
                ),
                IconButton(
                  tooltip: '重新读取歌词',
                  icon: const Icon(Icons.refresh),
                  onPressed:
                      track == null ? null : () => player.reloadLyrics(),
                ),
                IconButton(
                  tooltip: '删除歌词',
                  icon: const Icon(Icons.delete_outline),
                  onPressed: player.lyrics.isEmpty
                      ? null
                      : () async {
                          final ok = await player.removeLyrics();
                          if (!parentContext.mounted) return;
                          // 失败时把具体原因念出来（服务器删失败 / 写盘失败），
                          // 不要一律「删除失败」—— 用户分不清是网络还是别的（2026-12-15）。
                          ScaffoldMessenger.of(parentContext)
                            ..clearSnackBars()
                            ..showSnackBar(SnackBar(
                              content: Text(ok
                                  ? '已删除歌词'
                                  : (player.error ?? '删除失败')),
                            ));
                        },
                ),
              ],
            ),
          ),
          Divider(height: 1, color: accent.withValues(alpha: 0.18)),
          Expanded(
            child: LyricsView(
              lyrics: player.lyrics,
              // 时钟用真实播放位置。暂停时它不动，歌词也就停住 —— 这是对的。
              position: player.position,
              activeIndexOverride: player.nativeLyricIndex,
              onSeek: (at) async {
                await player.seek(at);
                await player.play();
              },
              emptyPlaceholder:
                  '这首歌还没有歌词。\n点右上角文件夹图标导入一个 .lrc 文件；\n也可以把同名 .lrc 放在音频旁边，再点刷新。',
            ),
          ),
        ],
      ),
    );
  }
}

/// 曲目行左侧的圆形头像（2026-12-14 新增）。
///
/// 只给云端曲目取封面：本地歌列表行原来就是图标，按「不改 UI」保持原样。
/// 键是 serverId，取图回来时核对 serverId 没变才 setState —— 列表复用 State 时防串图。
class _TrackAvatar extends StatefulWidget {
  const _TrackAvatar({
    required this.track,
    required this.playing,
    required this.color,
  });

  final MusicTrack track;
  final bool playing;
  final Color color;

  @override
  State<_TrackAvatar> createState() => _TrackAvatarState();
}

class _TrackAvatarState extends State<_TrackAvatar> {
  Uint8List? _art;

  @override
  void initState() {
    super.initState();
    // 2026-12-15：凭据晚于列表行注入时，首取拿到 null 后要能重取（见 credentialsRevision）。
    MusicCoverCache.instance.credentialsRevision.addListener(_onCredentials);
    _load();
  }

  @override
  void dispose() {
    MusicCoverCache.instance.credentialsRevision.removeListener(_onCredentials);
    super.dispose();
  }

  void _onCredentials() {
    // 已有图就不动；没图的再走一次 get（有负缓存/磁盘缓存时不联网）。
    if (!mounted || _art != null) return;
    setState(_load);
  }

  @override
  void didUpdateWidget(covariant _TrackAvatar old) {
    super.didUpdateWidget(old);
    if (old.track.serverId != widget.track.serverId ||
        old.track.isServer != widget.track.isServer) {
      _art = null;
      _load();
    }
  }

  void _load() {
    final t = widget.track;
    if (!t.isServer || t.serverId.isEmpty) return;
    final want = t.serverId;
    _art = MusicCoverCache.instance.peek(want);
    MusicCoverCache.instance.get(t).then((art) {
      if (!mounted || widget.track.serverId != want) return;
      if (art == null || art.isEmpty) return;
      setState(() => _art = art);
    }).catchError((Object _) {});
  }

  @override
  Widget build(BuildContext context) {
    // 2026-12-14：首次取图失败（未登录 / 断网）后 _art 一直为 null、也不会重取；
    // 这里每次 build 再窥一眼内存缓存（只读、不发网络，键是 serverId 不会串图），
    // 别处（沉浸页）取到后列表行随下一次重建就能显示。
    final t = widget.track;
    final art = _art ??
        (t.isServer && t.serverId.isNotEmpty
            ? MusicCoverCache.instance.peek(t.serverId)
            : null);
    final showArt = art != null && !widget.playing;
    return CircleAvatar(
      backgroundColor: widget.color.withOpacity(0.12),
      backgroundImage: showArt ? MemoryImage(art) : null,
      child: showArt
          ? null
          : Icon(
              widget.playing ? Icons.equalizer : Icons.music_note_outlined,
              color: widget.color,
            ),
    );
  }
}

/// 歌单里「本地和云端都没有」的那一行（2026-12-14 所有者口径）。
///
/// 刻意复用 [_TrackTile] 的行结构（同一 Material 圆角底、ListTile 带 title+subtitle，
/// 行高/字体一致），只整体降透明度；不加新图标/角标/按钮。
/// 点击只弹提示：不跳转、不发网络请求、不尝试播放。
class _MissingTrackTile extends StatelessWidget {
  const _MissingTrackTile({required this.title});

  final String title;

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final color = isDark ? const Color(0xFF7DD3FC) : const Color(0xFF0284C7);
    return Opacity(
      opacity: 0.45,
      child: Material(
        color: isDark ? const Color(0xFF1E293B) : Colors.white,
        borderRadius: BorderRadius.circular(16),
        child: ListTile(
          shape:
              RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
          leading: CircleAvatar(
            backgroundColor: color.withValues(alpha: 0.12),
            child: Icon(Icons.music_note_outlined, color: color),
          ),
          title: Text(title, maxLines: 1, overflow: TextOverflow.ellipsis),
          subtitle: const Text('暂无可播放来源',
              maxLines: 1, overflow: TextOverflow.ellipsis),
          onTap: () {
            ScaffoldMessenger.of(context)
              ..clearSnackBars()
              ..showSnackBar(SnackBar(
                  content: Text('「$title」本机和云端都没有这首歌的文件，暂时无法播放')));
          },
        ),
      ),
    );
  }
}

/// 曲目行上的小标签（「已下载」/「已缓存」共用同一套字号和底色）。
class _TrackTag extends StatelessWidget {
  const _TrackTag({required this.text, required this.color});

  final String text;
  final Color color;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.12),
        borderRadius: BorderRadius.circular(4),
      ),
      child: Text(text, style: TextStyle(fontSize: 10, color: color)),
    );
  }
}

class _CloudDownloadActionBar extends StatelessWidget {
  const _CloudDownloadActionBar({
    required this.player,
    required this.onDownloadAll,
    required this.onPauseAll,
    required this.onResumeAll,
  });

  final MusicPlayerProvider player;
  final VoidCallback onDownloadAll;
  final VoidCallback onPauseAll;
  final VoidCallback onResumeAll;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 10),
      child: Wrap(
        spacing: 8,
        runSpacing: 8,
        children: [
          OutlinedButton.icon(
            onPressed: !player.isBulkDownloadBusy &&
                    player.hasDownloadableServerTracks
                ? onDownloadAll
                : null,
            icon: const Icon(Icons.cloud_download_outlined, size: 18),
            label: const Text('全部下载'),
          ),
          OutlinedButton.icon(
            onPressed: !player.isBulkDownloadBusy && player.hasActiveDownloads
                ? onPauseAll
                : null,
            icon: const Icon(Icons.pause, size: 18),
            label: const Text('暂停全部'),
          ),
          OutlinedButton.icon(
            onPressed: !player.isBulkDownloadBusy &&
                    player.hasResumableDownloads
                ? onResumeAll
                : null,
            icon: const Icon(Icons.play_arrow, size: 18),
            label: const Text('继续全部'),
          ),
        ],
      ),
    );
  }
}

class _TrackTile extends StatelessWidget {
  const _TrackTile({
    required this.track,
    required this.selected,
    required this.playing,
    required this.onTap,
    required this.onDelete,
    required this.downloaded,
    required this.cached,
    required this.onDownload,
  });

  final MusicTrack track;
  final bool selected;
  final bool playing;
  final bool downloaded;
  final bool cached;
  final VoidCallback onTap;
  final VoidCallback onDelete;
  final Future<void> Function() onDownload;

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final color = isDark ? const Color(0xFF7DD3FC) : const Color(0xFF0284C7);
    // 下载状态直接从 provider 读：它已转发下载服务的通知，这里不用自己挂监听。
    final player = context.watch<MusicPlayerProvider>();
    final task = player.downloadTaskOf(track);
    return Material(
      color: selected
          ? (isDark ? const Color(0xFF164E63) : const Color(0xFFE0F2FE))
          : (isDark ? const Color(0xFF1E293B) : Colors.white),
      borderRadius: BorderRadius.circular(16),
      child: ListTile(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
        // 2026-12-14：云端曲目在原有圆形位里显示封面（尺寸/形状不变）；
        // 正在播放时仍显示均衡器图标，没封面时保持原占位。
        leading: _TrackAvatar(track: track, playing: playing, color: color),
        title: Text(track.title, maxLines: 1, overflow: TextOverflow.ellipsis),
        subtitle: Row(
          children: [
            Icon(
              track.isServer ? Icons.cloud_outlined : Icons.folder_outlined,
              size: 13,
              color: color.withOpacity(0.7),
            ),
            const SizedBox(width: 4),
            Expanded(
              child: Text(
                track.artist.isEmpty ? '未知歌手' : track.artist,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
            ),
            // 标签顺序固定：已下载 → 已缓存（2026-12-16 #93）。两者可同时在。
            // 都接在 Expanded 歌手区后面：整簇靠右对齐；掉一个时只是歌手区自然变宽，
            // 剩下的标签仍贴最右，不会被挤到中间，上面的标题也不动。
            if (downloaded) ...[
              const SizedBox(width: 6),
              _TrackTag(text: '已下载', color: color),
            ],
            if (cached) ...[
              const SizedBox(width: 6),
              _TrackTag(text: '已缓存', color: color),
            ],
            // done / 无任务保持原样：已下载的歌不常驻「100%」标签。
            if (task != null && task.state != DownloadState.done) ...[
              const SizedBox(width: 6),
              _DownloadStatus(task: task, color: color, player: player),
            ],
          ],
        ),
        trailing: IconButton(
          tooltip: '更多',
          icon: const Icon(Icons.more_vert),
          onPressed: () async {
            // 两个动作放一起：下载只在服务器曲目上有意义；
            // 本地文件本来就在磁盘上，不需要"下载"。
            // （2026-12-13 起改为真下载，不再要求「已缓存」—— 原「先播放一遍才能下载」已删。）
            final canDownload = track.isServer;
            final action = await showModalBottomSheet<String>(
              context: context,
              builder: (context) => SafeArea(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    if (canDownload)
                      ListTile(
                        leading: const Icon(Icons.download_outlined),
                        title: const Text('下载'),
                        subtitle: const Text('存一份永久副本，不受缓存上限约束'),
                        onTap: () => Navigator.pop(context, 'download'),
                      ),
                    // 下载中/排队中可以取消（会删掉没下完的 .part）。
                    if (task != null && task.state != DownloadState.done)
                      ListTile(
                        leading: const Icon(Icons.cancel_outlined),
                        title: const Text('取消下载'),
                        onTap: () => Navigator.pop(context, 'cancel'),
                      ),
                    // 两个歌词按钮的区别：上传 = 存服务器（换设备还在）；
                    // 选择本地 = 只在这台设备（不上传）。
                    ListTile(
                      leading: const Icon(Icons.cloud_upload_outlined),
                      title: const Text('上传歌词文件'),
                      subtitle: Text(track.isServer
                          ? '存到服务器，换设备也能看到'
                          : '这首歌不在服务器上，不适用'),
                      onTap: () => Navigator.pop(context, 'lyrics_upload'),
                    ),
                    ListTile(
                      leading: const Icon(Icons.lyrics_outlined),
                      title: const Text('选择本地歌词文件'),
                      subtitle: const Text('只在这台设备上使用，不上传'),
                      onTap: () => Navigator.pop(context, 'lyrics_local'),
                    ),
                    ListTile(
                      leading: const Icon(Icons.remove_circle_outline),
                      title: const Text('从播放列表移除'),
                      subtitle: track.isServer
                          ? const Text('同时删掉服务器上这份')
                          : null,
                      onTap: () => Navigator.pop(context, 'remove'),
                    ),
                  ],
                ),
              ),
            );
            if (action == 'download') {
              await onDownload();
              // 「本地已有这首歌」这类中性提示走 SnackBar，不走红底错误条
              // （provider 那边专门用 _notice 而不是 _error 就是为了这个）。
              if (!context.mounted) return;
              final notice = player.takeNotice();
              if (notice != null) {
                ScaffoldMessenger.of(context)
                  ..clearSnackBars()
                  ..showSnackBar(SnackBar(content: Text(notice)));
              }
            } else if (action == 'lyrics_upload' ||
                action == 'lyrics_local') {
              final msg = action == 'lyrics_upload'
                  ? await player.uploadLyricsFor(track)
                  : await player.useLocalLyricsFor(track);
              if (msg == null || !context.mounted) return;
              ScaffoldMessenger.of(context)
                ..clearSnackBars()
                ..showSnackBar(SnackBar(content: Text(msg)));
            } else if (action == 'cancel' && task != null) {
              await player.cancelDownload(task.serverId);
            } else if (action == 'remove') {
              onDelete();
            }
          },
        ),
        onTap: onTap,
      ),
    );
  }
}

/// 列表行上的下载状态（2026-12-13）。所有者说 UI 之后会重做，这里只求信息齐、
/// 不挤掉行尾的「更多」按钮：放在副标题行里，宽度受限、文字可截断。
/// 云端 Tab 顶部的上传总进度 / 汇总。[progress] 为 null 表示已结束，不画进度条。
class _UploadHeadline extends StatelessWidget {
  const _UploadHeadline({
    required this.text,
    required this.progress,
    required this.isDark,
  });

  final String text;
  final double? progress;
  final bool isDark;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            text,
            style: TextStyle(
              fontSize: 13,
              color: isDark ? Colors.white70 : Colors.black87,
            ),
          ),
          if (progress != null) ...[
            const SizedBox(height: 4),
            LinearProgressIndicator(value: progress),
          ],
        ],
      ),
    );
  }
}

/// 一条上传任务。刻意不复用 [_TrackTile]：那个点了会播放、菜单里有下载 / 删除，
/// 而上传中的条目在服务器上还不存在，只能重试 / 取消。
class _UploadTaskTile extends StatelessWidget {
  const _UploadTaskTile({
    required this.task,
    required this.isDark,
    required this.onRetry,
    required this.onCancel,
  });

  final UploadTask task;
  final bool isDark;
  final VoidCallback onRetry;
  final VoidCallback onCancel;

  @override
  Widget build(BuildContext context) {
    final failed = task.state == UploadState.failed;
    final cancellable = task.state == UploadState.queued ||
        task.state == UploadState.uploading;
    final String status;
    if (task.state == UploadState.queued) {
      status = '等待上传';
    } else if (task.state == UploadState.uploading) {
      status = '上传中 ${(task.progress * 100).floor()}%';
    } else if (task.state == UploadState.done) {
      status = task.lyricsError == null
          ? '已上传'
          : '已上传（歌词没传：${task.lyricsError}）';
    } else {
      status = '上传失败：${task.error ?? '未知原因'}';
    }
    return Container(
      decoration: BoxDecoration(
        color: isDark ? Colors.white10 : Colors.black12,
        borderRadius: BorderRadius.circular(12),
      ),
      child: ListTile(
        dense: true,
        leading: Icon(
          failed ? Icons.error_outline : Icons.cloud_upload_outlined,
          color: failed ? Colors.redAccent : null,
        ),
        title: Text(
          task.fileName,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
        ),
        subtitle: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              status,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(color: failed ? Colors.redAccent : null),
            ),
            if (task.state == UploadState.uploading) ...[
              const SizedBox(height: 4),
              LinearProgressIndicator(value: task.progress),
            ],
          ],
        ),
        trailing: (failed || cancellable)
            ? Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  // 每条失败的单独一个「重试」，不做一键全部重试（本批不做）。
                  if (failed)
                    TextButton(onPressed: onRetry, child: const Text('重试')),
                  PopupMenuButton<String>(
                    onSelected: (v) {
                      if (v == 'retry') onRetry();
                      if (v == 'cancel') onCancel();
                    },
                    itemBuilder: (_) => [
                      if (failed)
                        const PopupMenuItem(value: 'retry', child: Text('重试')),
                      if (cancellable)
                        const PopupMenuItem(value: 'cancel', child: Text('取消')),
                    ],
                  ),
                ],
              )
            : null,
      ),
    );
  }
}

class _DownloadStatus extends StatelessWidget {
  const _DownloadStatus({
    required this.task,
    required this.color,
    required this.player,
  });

  final DownloadTask task;
  final Color color;
  final MusicPlayerProvider player;

  String get _pct => task.total > 0 ? '${(task.progress * 100).floor()}%' : '';

  @override
  Widget build(BuildContext context) {
    final style = TextStyle(fontSize: 10, color: color);
    Widget button(IconData icon, String tip, VoidCallback onTap) => InkWell(
          onTap: onTap,
          child: Tooltip(
            message: tip,
            child: Padding(
              padding: const EdgeInsets.all(2),
              child: Icon(icon, size: 16, color: color),
            ),
          ),
        );

    switch (task.state) {
      case DownloadState.queued:
        return Text('排队中', style: style);
      case DownloadState.downloading:
        return Row(mainAxisSize: MainAxisSize.min, children: [
          SizedBox(
            width: 12,
            height: 12,
            child: CircularProgressIndicator(
              strokeWidth: 2,
              // 总长未知时转圈，不编一个假的百分比。
              value: task.total > 0 ? task.progress : null,
              color: color,
            ),
          ),
          const SizedBox(width: 4),
          Text(_pct, style: style),
          button(Icons.pause, '暂停', () => player.pauseDownload(task.serverId)),
        ]);
      case DownloadState.paused:
        return Row(mainAxisSize: MainAxisSize.min, children: [
          Text(_pct.isEmpty ? '已暂停' : '已暂停 · $_pct', style: style),
          button(Icons.play_arrow, '继续',
              () => player.resumeDownload(task.serverId)),
        ]);
      case DownloadState.failed:
        return Row(mainAxisSize: MainAxisSize.min, children: [
          ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 110),
            child: Text(
              task.error ?? '下载失败',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: style.copyWith(color: Colors.redAccent),
            ),
          ),
          button(Icons.refresh, '重试',
              () => player.resumeDownload(task.serverId)),
        ]);
      case DownloadState.done:
        return const SizedBox.shrink();
    }
  }
}

class _EmptyMusicLibrary extends StatelessWidget {
  const _EmptyMusicLibrary({required this.onImport});

  final VoidCallback onImport;

  @override
  Widget build(BuildContext context) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(32),
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Icon(Icons.library_music_outlined,
                size: 64, color: Theme.of(context).colorScheme.primary),
            const SizedBox(height: 16),
            const Text('播放列表还是空的',
                style: TextStyle(fontSize: 18, fontWeight: FontWeight.w700)),
            const SizedBox(height: 8),
            const Text(
                '导入本地音频文件（只记路径、不复制），或者把歌上传到服务器曲库、'
                '让它跟着账号走。',
                textAlign: TextAlign.center),
            const SizedBox(height: 20),
            FilledButton.icon(
                onPressed: onImport,
                icon: const Icon(Icons.add),
                label: const Text('导入音乐')),
          ],
        ),
      ),
    );
  }
}

class _ErrorBanner extends StatelessWidget {
  const _ErrorBanner({required this.message});

  final String message;

  @override
  Widget build(BuildContext context) {
    return Container(
      width: double.infinity,
      margin: const EdgeInsets.symmetric(horizontal: 16),
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: Theme.of(context).colorScheme.errorContainer,
        borderRadius: BorderRadius.circular(12),
      ),
      child: Text(message,
          style:
              TextStyle(color: Theme.of(context).colorScheme.onErrorContainer)),
    );
  }
}


/// 首页的一行文件夹（LG 那种：一行一个，右边有个箭头）。
///
/// ⚠️ 这里曾经有一个 `_FolderHeader`（折叠式：点一下在这一页展开/收起）。
/// 2026-12-01 用户拍板「跟 lg 一样」，改成了导航式 —— 点一下进二级页
/// （见 `_FolderSongsScreen`）。折叠那版已整体删除，别再找它。
class _FolderRow extends StatelessWidget {
  const _FolderRow({
    required this.name,
    required this.count,
    required this.playingHere,
    required this.isDark,
    required this.onOpen,
    required this.onPlayAll,
  });

  final String name;
  final int count;
  final bool playingHere;
  final bool isDark;
  final VoidCallback onOpen;
  final VoidCallback onPlayAll;

  @override
  Widget build(BuildContext context) {
    final accent = isDark ? const Color(0xFF7DD3FC) : const Color(0xFF0284C7);
    return Material(
      // 正在播放的那一组给个浅底，扫一眼就知道「现在放的是这个文件夹的」。
      color: playingHere
          ? (isDark ? const Color(0xFF164E63) : const Color(0xFFE0F2FE))
          : (isDark ? const Color(0xFF1E293B) : Colors.white),
      borderRadius: BorderRadius.circular(16),
      child: InkWell(
        borderRadius: BorderRadius.circular(16),
        onTap: onOpen,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(14, 12, 6, 12),
          child: Row(
            children: [
              Icon(
                playingHere ? Icons.folder_special : Icons.folder_outlined,
                color: accent,
                size: 26,
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                          fontSize: 15, fontWeight: FontWeight.w600),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      '$count 首',
                      style: TextStyle(
                        fontSize: 12,
                        color: isDark ? Colors.white60 : Colors.black54,
                      ),
                    ),
                  ],
                ),
              ),
              // 「整组播放」：不进去也能直接从这个文件夹开播。
              IconButton(
                tooltip: '播放这个文件夹',
                icon: Icon(Icons.play_circle_outline, color: accent),
                onPressed: onPlayAll,
              ),
              Icon(
                Icons.chevron_right,
                color: isDark ? Colors.white38 : Colors.black26,
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// 底部常驻的迷你播放条（LG 那种）。
///
/// ## 为什么常驻在底部而不是顶部
///
/// 原来顶部那个大播放器卡片占 ~230dp（接近窄屏的三分之一），列表只剩
/// 一屏五六行。LG 的做法是底部一条 64dp，点它才进沉浸式播放页。
///
/// ## 为什么点按钮区不算「进详情」
///
/// 播放/暂停、下一首是可点的，外面那圈才是"进详情"。整条都可点会让人
/// 想暂停却跳进了详情页 —— 这类误触在小按钮上特别容易发生。
/// 迷你条 ↔ 沉浸页一起飞的 6 个元素的 key（封面另有 `coverKey`）。
class _FlyKeys {
  final GlobalKey title = GlobalKey();
  final GlobalKey artist = GlobalKey();
  final GlobalKey fav = GlobalKey();
  final GlobalKey prev = GlobalKey();
  final GlobalKey play = GlobalKey();
  final GlobalKey next = GlobalKey();

  /// 顺序和 `_flyingElements` 里的下标一一对应，别调换。
  List<GlobalKey> get all => [title, artist, fav, prev, play, next];
}

class _MiniPlayer extends StatelessWidget {
  const _MiniPlayer({
    required this.player,
    required this.track,
    required this.isDark,
    required this.onSheetOpen,
    required this.onSheetProgressDelta,
    required this.onSheetSettle,
    this.onOpenFavorites,
    this.coverHidden = false,
    this.coverKey,
    this.flyKeys,
    this.flyHidden = false,
    this.textFrozen = false,
  });

  /// 挂在 44x44 封面上，给外层实测飞行封面的起点。
  final GlobalKey? coverKey;

  /// 歌名、歌手、四个按钮的 key，给外层量飞行起点。
  final _FlyKeys? flyKeys;

  /// 拖动中间藏起这 6 个元素（外层在画飞行副本），布局保留。
  final bool flyHidden;

  /// 展开/收起期间冻结歌名、歌手的滚动和省略号判定（见 [_MarqueeText.frozen]）。
  final bool textFrozen;

  Widget _fly(GlobalKey? k, Widget child) => Opacity(
        opacity: flyHidden ? 0 : 1,
        child: KeyedSubtree(key: k, child: child),
      );

  final MusicPlayerProvider player;
  final MusicTrack? track;
  final bool isDark;

  /// 点红心后的提示里那句「去看看」→ 打开「我喜欢的音乐」。
  ///
  /// ⚠️ 必须是回调，不能在这里自己 `Navigator.push`：收沉浸页浮层要用到
  /// `_sheetProgress` / `_sheetCtrl`，它们都在 `_MusicScreenState` 上。
  final VoidCallback? onOpenFavorites;

  /// 点迷你条 → 把沉浸页浮层展开。
  final VoidCallback onSheetOpen;

  /// 拖动中：把**增量**推进度（见 [_MiniPlayerDragArea]）。
  final ValueChanged<double> onSheetProgressDelta;

  /// 松手：把甩速交出去，由外层收口。
  final ValueChanged<double> onSheetSettle;

  /// 拖动中隐藏这张小封面 —— 那一刻外层正在画「飞行封面」，
  /// 两个都显示会出现重影。
  final bool coverHidden;

  @override
  Widget build(BuildContext context) {
    final accent = isDark ? const Color(0xFF7DD3FC) : const Color(0xFF0284C7);
    final hasTrack = track != null;

    return Material(
      color: isDark ? const Color(0xFF0F172A) : Colors.white,
      child: SafeArea(
        top: false,
        child: Container(
          decoration: BoxDecoration(
            border: Border(
              top: BorderSide(
                color: isDark ? const Color(0xFF1E293B) : const Color(0xFFE2E8F0),
              ),
            ),
          ),
          child: InkWell(
            // ⚠️ 必须和 [_MiniPlayerDragArea] 的 onTap 走**同一个回调**。
            // 以前这里接的是 `onOpenDetail`（老的路由版沉浸页：一整页
            // SlideTransition 从下滑上来，没有封面飞行、也没有跟手），而
            // 内层拖区接的是 `onSheetOpen`（浮层版，有飞行封面）。于是
            // 点封面和点空白进了两条不同的路 —— 用户 2026-12-06 报的
            // 「点图片有动画、点空白没动画」就是这个分裂。
            onTap: hasTrack ? onSheetOpen : null,
          // 上滑展开：**跟手**，不是"识别一次手势"。
          //
          // 用户 2026-12-01：「上滑有了，你做的好像是手势，和下滑不一样」——
          // 下滑是拖着走，上滑却是"甩一下才触发"，手感对不上。
          // `_MiniPlayer` 是 StatelessWidget 存不了位移，所以把这段隔离成
          // 一个有状态的 [_MiniPlayerDragArea]：它自己记偏移、自己跟手，
          // 外面的布局完全不用改。
          child: _MiniPlayerDragArea(
            onOpen: hasTrack ? onSheetOpen : null,
            onDragDelta: hasTrack ? onSheetProgressDelta : null,
            onDragSettle: hasTrack ? onSheetSettle : null,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(12, 8, 4, 8),
              child: Row(
                children: [
                  // 2026-12-02：这一层的 Hero 已拆（原因见文件头
                  // `_kCoverHeroTag` 那段注释）。封面在拖动中间由音乐页顶层的
                  // 飞行封面负责，这里只负责**不**把它画第二遍。
                  Opacity(
                    opacity: coverHidden ? 0 : 1,
                    child: ClipRRect(
                      borderRadius: BorderRadius.circular(10),
                      child: SizedBox(
                        key: coverKey,
                        width: 44,
                        height: 44,
                        child: player.artwork != null
                            ? Image.memory(
                                player.artwork!,
                                fit: BoxFit.cover,
                                gaplessPlayback: true,
                                errorBuilder: (_, __, ___) =>
                                    _miniPlaceholder(accent),
                              )
                            : _miniPlaceholder(accent),
                      ),
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        _fly(
                          flyKeys?.title,
                          _MarqueeText(
                            frozen: textFrozen,
                            text: track?.title ?? '还没有正在播放的音乐',
                            style: const TextStyle(
                                fontSize: 14, fontWeight: FontWeight.w600),
                          ),
                        ),
                        const SizedBox(height: 1),
                        _fly(
                          flyKeys?.artist,
                          _MarqueeText(
                            frozen: textFrozen,
                            text: hasTrack
                                ? (track!.artist.isNotEmpty
                                    ? track!.artist
                                    : '未知歌手')
                                : '导入音乐后点这里',
                            style: TextStyle(
                              fontSize: 11,
                              color: isDark ? Colors.white60 : Colors.black54,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                  _fly(flyKeys?.fav, IconButton(
                    // 用户 2026-12-02：「音乐页的 mini 播放器加上一首、加红心，
                    // 点了红心之后进入我喜欢的音乐」。
                    tooltip: player.isCurrentFavorite ? '取消喜欢' : '喜欢',
                    onPressed: hasTrack
                        ? () async {
                            await player.toggleFavorite();
                            if (!context.mounted) return;
                            final failure = player.takePlaylistNotice();
                            if (failure != null) {
                              ScaffoldMessenger.of(context)
                                ..hideCurrentSnackBar()
                                ..showSnackBar(SnackBar(
                                  content: Text(failure),
                                  duration: const Duration(seconds: 10),
                                ));
                              return;
                            }
                            // 「点了红心之后进入我喜欢的音乐」—— 只做提示，
                            // **不跳页**。跳页会把他从正在听的界面拽走，
                            // 而他点红心的本意通常是"记一下这首"。
                            // ⚠️ 提示里的点名直接从 provider 读，别在这里拼字符串
                            // 猜歌单被改成什么名字了。
                            final name = player.favoritesPlaylist?.name ??
                                MusicPlayerProvider.kFavoritesPlaylistName;
                            ScaffoldMessenger.of(context)
                              ..hideCurrentSnackBar()
                              ..showSnackBar(SnackBar(
                                content: Text(player.isCurrentFavorite
                                    ? '已加入「$name」'
                                    : '已从「$name」移除'),
                                duration: const Duration(seconds: 2),
                                // 点了提示里的「去看看」才进歌单
                                action: player.isCurrentFavorite
                                    ? SnackBarAction(
                                        label: '去看看',
                                        onPressed: onOpenFavorites ?? () {},
                                      )
                                    : null,
                              ));
                          }
                        : null,
                    icon: Icon(
                      player.isCurrentFavorite
                          ? Icons.favorite_rounded
                          : Icons.favorite_border_rounded,
                      size: 22,
                      color: player.isCurrentFavorite
                          ? const Color(0xFFE11D48)
                          : (isDark ? Colors.white54 : Colors.black45),
                    ),
                  )),
                  _fly(flyKeys?.prev, IconButton(
                    tooltip: '上一首',
                    onPressed: hasTrack ? player.previous : null,
                    icon: const Icon(Icons.skip_previous_rounded, size: 26),
                  )),
                  _fly(flyKeys?.play, IconButton(
                    tooltip: player.isPlaying ? '暂停' : '播放',
                    onPressed: hasTrack ? player.togglePlayPause : null,
                    icon: Icon(
                      player.isPlaying
                          ? Icons.pause_rounded
                          : Icons.play_arrow_rounded,
                      size: 28,
                      color: accent,
                    ),
                  )),
                  _fly(flyKeys?.next, IconButton(
                    tooltip: '下一首',
                    onPressed: hasTrack ? player.next : null,
                    icon: const Icon(Icons.skip_next_rounded, size: 26),
                  )),
                ],
              ),
            ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _miniPlaceholder(Color accent) => Container(
        color: accent.withOpacity(0.12),
        child: Icon(Icons.music_note, color: accent, size: 22),
      );
}

/// 二级页：某个文件夹里的歌（LG 那种「点进去才看歌」）。
///
/// 用 `context.watch` 而不是把 items 传进来 —— 播放/删除会改变曲库，
/// 传进来的快照不会跟着更新，会出现「删了一首但界面还挂着」。
class _FolderSongsScreen extends StatelessWidget {
  const _FolderSongsScreen({required this.folder});

  final String folder;

  @override
  Widget build(BuildContext context) {
    final player = context.watch<MusicPlayerProvider>();
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final current = player.currentTrack;
    final items = player.tracksByFolder[folder] ?? const <MusicTrack>[];

    return Scaffold(
      appBar: AppBar(
        title: Text(folder, maxLines: 1, overflow: TextOverflow.ellipsis),
        actions: [
          IconButton(
            tooltip: '播放这个文件夹',
            icon: const Icon(Icons.play_circle_outline),
            onPressed: items.isEmpty
                ? null
                : () => player.playTrack(items.first,
                    queue: items, label: '文件夹：$folder'),
          ),
        ],
      ),
      body: items.isEmpty
          // 这个文件夹被删空了（用户在二级页里把歌全删了）→ 说清楚，
          // 别留一个空白页让人以为卡住。
          ? Center(
              child: Padding(
                padding: const EdgeInsets.all(32),
                child: Text(
                  '这个文件夹里已经没有歌了',
                  style: TextStyle(
                    color: isDark ? Colors.white60 : Colors.black54,
                  ),
                ),
              ),
            )
          : ListView.builder(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 16),
              itemCount: items.length,
              itemBuilder: (_, i) {
                final item = items[i];
                return Padding(
                  padding: const EdgeInsets.only(bottom: 8),
                  child: _TrackTile(
                    track: item,
                    selected: item.id == current?.id,
                    playing: item.id == current?.id && player.isPlaying,
                    downloaded: player.isDownloaded(item),
                    cached: player.isCached(item),
                    // ⚠️ 带上这个文件夹的队列：点了文件夹里的歌，
                    // 「下一首」该接这个文件夹的，不是整个曲库的。
                    // （用户 2026-12-01：「点击本地的就选择本地那个文件夹的」）
                    onTap: () => player.playTrack(item,
                        queue: items, label: '文件夹：$folder'),
                    onDelete: () => player.removeTrack(item),
                    // 真下载（2026-12-13）：直接入队，进度显示在这一行上。
                    onDownload: () => player.downloadTrack(item),
                  ),
                );
              },
            ),
      bottomNavigationBar: _MiniPlayer(
        player: player,
        track: current,
        isDark: isDark,
        // ⚠️ 这一页（文件夹里的歌曲列表）**没有**跟手浮层：浮层挂在音乐首页的
        // Stack 上，而这里是另一个路由的 Scaffold。所以三个回调给空实现，
        // 点开仍走老的路由跳转。等以后把浮层抽成公共组件再接上来。
        onSheetOpen: () {
          if (current == null) return;
          openImmersivePlayer(context);
        },
        onSheetProgressDelta: (_) {},
        onSheetSettle: (_) {},
      ),
    );
  }
}

/// 音乐页顶部的两个 Tab：「文件夹 / 云端」。
///
/// 用户 2026-12-01：「图中 lg 的文件夹，专辑，播放列表，歌曲可以改为文件夹，云端」。
/// 所以这里只要两个 —— 不要为了"看起来像 LG"把专辑/播放列表也搬过来，
/// 那两样在本项目里没有对应数据。
class _MusicTabBar extends StatelessWidget {
  const _MusicTabBar({
    required this.index,
    required this.onChanged,
    required this.isDark,
  });

  final int index;
  final ValueChanged<int> onChanged;
  final bool isDark;

  // 用户 2026-12-02：「导航栏排序为歌单，云端，文件夹」。
  static const _labels = ['歌单', '云端', '文件夹'];

  @override
  Widget build(BuildContext context) {
    final accent = isDark ? const Color(0xFF7DD3FC) : const Color(0xFF0284C7);
    final dim = isDark ? Colors.white60 : Colors.black54;
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
      child: Row(
        children: [
          for (var i = 0; i < _labels.length; i++)
            Padding(
              padding: const EdgeInsets.only(right: 8),
              child: InkWell(
                borderRadius: BorderRadius.circular(18),
                onTap: () => onChanged(i),
                child: Container(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 16, vertical: 7),
                  decoration: BoxDecoration(
                    color: i == index ? accent.withOpacity(0.14) : null,
                    borderRadius: BorderRadius.circular(18),
                  ),
                  child: Text(
                    _labels[i],
                    style: TextStyle(
                      fontSize: 14,
                      fontWeight:
                          i == index ? FontWeight.w600 : FontWeight.normal,
                      color: i == index ? accent : dim,
                    ),
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }
}

/// 歌单区（「文件夹」Tab 的下半部分，网易云那种横向卡片）。
///
/// 用户 2026-12-01：「中下部分空白的地方可以加歌单，类似于网易云」。
class _PlaylistSection extends StatelessWidget {
  const _PlaylistSection({required this.player, required this.isDark});

  final MusicPlayerProvider player;
  final bool isDark;

  @override
  Widget build(BuildContext context) {
    final lists = player.playlists;
    final accent = isDark ? const Color(0xFF7DD3FC) : const Color(0xFF0284C7);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 20, 8, 8),
          child: Row(
            children: [
              const Expanded(
                child: Text(
                  '我的歌单',
                  style:
                      TextStyle(fontSize: 16, fontWeight: FontWeight.w600),
                ),
              ),
              IconButton(
                tooltip: '新建歌单',
                icon: Icon(Icons.add_circle_outline, color: accent),
                onPressed: () => _createPlaylist(context),
              ),
            ],
          ),
        ),
        if (lists.isEmpty)
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 4, 16, 0),
            child: Text(
              '还没有歌单。点 + 新建，从云端或本地挑歌进去。',
              style: TextStyle(
                fontSize: 13,
                color: isDark ? Colors.white60 : Colors.black54,
              ),
            ),
          )
        else
          SizedBox(
            height: 168,
            child: ListView.builder(
              scrollDirection: Axis.horizontal,
              padding: const EdgeInsets.symmetric(horizontal: 16),
              itemCount: lists.length,
              itemBuilder: (_, i) {
                final p = lists[i];
                return Padding(
                  padding: const EdgeInsets.only(right: 12),
                  child: _PlaylistCard(
                    playlist: p,
                    player: player,
                    isDark: isDark,
                    onTap: () => _openPlaylist(context, p),
                  ),
                );
              },
            ),
          ),
      ],
    );
  }

  Future<void> _createPlaylist(BuildContext context) async {
    final created = await Navigator.push<MusicPlaylist>(
      context,
      MaterialPageRoute<MusicPlaylist>(
        builder: (_) => const _CreatePlaylistScreen(),
      ),
    );
    if (created != null && context.mounted) {
      ScaffoldMessenger.of(context)
        ..clearSnackBars()
        ..showSnackBar(SnackBar(content: Text('已创建歌单「${created.name}」')));
    }
  }

  void _openPlaylist(BuildContext context, MusicPlaylist p) {
    Navigator.push(
      context,
      MaterialPageRoute<void>(
        builder: (_) => _PlaylistDetailScreen(playlistId: p.id),
      ),
    );
  }

  }

/// 一张歌单卡片：封面 + 名称 + 首数。
class _PlaylistCard extends StatelessWidget {
  const _PlaylistCard({
    required this.playlist,
    required this.player,
    required this.isDark,
    required this.onTap,
  });

  final MusicPlaylist playlist;
  final MusicPlayerProvider player;
  final bool isDark;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final accent = isDark ? const Color(0xFF7DD3FC) : const Color(0xFF0284C7);
    // 封面那首歌的本地路径（云端歌没有本地文件 → 给图标占位）。
    final coverId = playlist.effectiveCoverTrackId;
    String coverPath = '';
    MusicTrack? coverServerTrack;
    for (final t in player.tracks) {
      // 2026-12-14：歌单里存的是 stableKey（`s:`/`h:`/`l:`），原来拿它比 `t.id`
      // 永远对不上 —— 这就是「歌单行连本地歌都没封面」的根因。两种都认，兼容未迁移的老数据。
      if (t.stableKey == coverId || t.id == coverId) {
        coverPath = t.isServer ? '' : t.path;
        if (t.isServer) coverServerTrack = t;
        break;
      }
    }

    return InkWell(
      borderRadius: BorderRadius.circular(14),
      onTap: onTap,
      child: SizedBox(
        width: 116,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            _PlaylistCover(
              path: coverPath,
              serverTrack: coverServerTrack,
              accent: accent,
              size: 116,
            ),
            const SizedBox(height: 6),
            Text(
              playlist.name,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(
                  fontSize: 13, fontWeight: FontWeight.w600),
            ),
            Text(
              // 2026-12-14：数能播的条数，不数 trackIds（见 playableCount 注释）。
              '${player.playableCount(playlist)} 首',
              style: TextStyle(
                fontSize: 11,
                color: isDark ? Colors.white60 : Colors.black54,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// 歌单封面：**异步**读内嵌图，读不到就显示图标。
///
/// ⚠️ 不能直接在 build 里调 `ArtworkReader.read()` —— 它是同步的，
/// 首次读要解析几百 KB 的音频文件头，在 build 里做会把滚动卡成幻灯片。
class _PlaylistCover extends StatefulWidget {
  const _PlaylistCover({
    required this.path,
    this.serverTrack,
    required this.accent,
    required this.size,
  });

  final String path;

  /// 封面那首是云端曲目时传进来，走 [MusicCoverCache]（2026-12-14）。
  final MusicTrack? serverTrack;
  final Color accent;
  final double size;

  @override
  State<_PlaylistCover> createState() => _PlaylistCoverState();
}

class _PlaylistCoverState extends State<_PlaylistCover> {
  Uint8List? _art;

  @override
  void initState() {
    super.initState();
    // 2026-12-15：同 _TrackAvatar —— 凭据晚注入时首取为 null，收到通知再取一次。
    MusicCoverCache.instance.credentialsRevision.addListener(_onCredentials);
    _load();
  }

  @override
  void dispose() {
    MusicCoverCache.instance.credentialsRevision.removeListener(_onCredentials);
    super.dispose();
  }

  void _onCredentials() {
    if (!mounted || _art != null || widget.serverTrack == null) return;
    setState(_load);
  }

  @override
  void didUpdateWidget(covariant _PlaylistCover old) {
    super.didUpdateWidget(old);
    if (old.path != widget.path ||
        old.serverTrack?.serverId != widget.serverTrack?.serverId) {
      _art = null;
      _load();
    }
  }

  void _load() {
    final st = widget.serverTrack;
    if (st != null) {
      final want = st.serverId;
      _art = MusicCoverCache.instance.peek(want);
      MusicCoverCache.instance.get(st).then((art) {
        // 取图期间换了歌单封面就丢弃，防串图。
        if (!mounted || widget.serverTrack?.serverId != want) return;
        if (art == null || art.isEmpty) return;
        setState(() => _art = art);
      }).catchError((Object _) {});
      return;
    }
    final p = widget.path;
    if (p.isEmpty) return;
    // 丢到事件循环里读，别阻塞首帧。
    Future<Uint8List?>(() => ArtworkReader.instance.read(p)).then((art) {
      if (!mounted || art == null || art.isEmpty) return;
      setState(() => _art = art);
    }).catchError((Object _) {});
  }

  @override
  Widget build(BuildContext context) {
    return ClipRRect(
      borderRadius: BorderRadius.circular(14),
      child: SizedBox(
        width: widget.size,
        height: widget.size,
        child: _art != null
            ? Image.memory(
                _art!,
                fit: BoxFit.cover,
                gaplessPlayback: true,
                errorBuilder: (_, __, ___) => _placeholder(),
              )
            : _placeholder(),
      ),
    );
  }

  Widget _placeholder() => Container(
        color: widget.accent.withOpacity(0.12),
        child: Icon(Icons.queue_music, color: widget.accent, size: 34),
      );
}

/// 新建歌单：**只填名字**（2026-12-16 晚所有者改规矩）。
///
/// 旧要求「没有内容不允许确认」已作废：现在建的是空歌单，之后进歌单详情点
/// 「选择音乐」往里面加。名字框仍不预填占位名（不加占位符那条照旧）。
class _CreatePlaylistScreen extends StatefulWidget {
  const _CreatePlaylistScreen();

  @override
  State<_CreatePlaylistScreen> createState() => _CreatePlaylistScreenState();
}

class _CreatePlaylistScreenState extends State<_CreatePlaylistScreen> {
  final _nameCtrl = TextEditingController();
  bool _saving = false;

  @override
  void dispose() {
    _nameCtrl.dispose();
    super.dispose();
  }

  /// 确认按钮能不能点：只要名字非空（2026-12-16 晚起不再要求先选歌）。
  bool get _canConfirm => _nameCtrl.text.trim().isNotEmpty && !_saving;

  Future<void> _confirm() async {
    if (!_canConfirm) return;
    setState(() => _saving = true);
    final player = context.read<MusicPlayerProvider>();
    final created = await player.createPlaylist(
      name: _nameCtrl.text,
      trackIds: const [],
    );
    if (!mounted) return;
    setState(() => _saving = false);
    if (created == null) {
      // 空名字（理论上 UI 已经挡住），或服务器操作失败（离线等）。
      // 失败必须把真实原因说出来，不能一律报「请填写歌单名称」。
      final failure = player.takePlaylistNotice();
      ScaffoldMessenger.of(context)
        ..clearSnackBars()
        ..showSnackBar(SnackBar(
          content: Text(failure ?? '请填写歌单名称'),
          duration: Duration(seconds: failure != null ? 10 : 2),
        ));
      return;
    }
    Navigator.pop(context, created);
  }

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;

    return Scaffold(
      appBar: AppBar(
        title: const Text('新建歌单'),
        actions: [
          TextButton(
            onPressed: _canConfirm ? _confirm : null,
            child: const Text('确认'),
          ),
        ],
      ),
      body: Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 12, 16, 4),
            child: TextField(
              controller: _nameCtrl,
              autofocus: true,
              maxLength: 30,
              // 「不加占位符」：不预填默认名，只给 hint。
              decoration: const InputDecoration(
                hintText: '歌单名称',
                counterText: '',
              ),
              // 名字一改就要重算确认按钮的可用性。
              onChanged: (_) => setState(() {}),
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 6, 16, 0),
            child: Text(
              '创建后进入歌单，点「选择音乐」往里面加歌。',
              style: TextStyle(
                fontSize: 13,
                color: isDark ? Colors.white60 : Colors.black54,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// 「选择音乐」：把曲库里的歌加到指定歌单（2026-12-16 晚新增）。
///
/// 新建歌单不再挑歌，所以进歌单详情后由这里多选添加。每选一首加一首 =
/// 一条服务器操作（[MusicPlayerProvider.addTrackToPlaylist]）；中途失败立刻停，
/// 把真因弹出来（已加成功的那些保留），不假装后面的也加上了。
class _AddTracksToPlaylistScreen extends StatefulWidget {
  const _AddTracksToPlaylistScreen({required this.playlistId});

  final String playlistId;

  @override
  State<_AddTracksToPlaylistScreen> createState() =>
      _AddTracksToPlaylistScreenState();
}

class _AddTracksToPlaylistScreenState
    extends State<_AddTracksToPlaylistScreen> {
  final _selected = <String>{};
  bool _saving = false;

  Future<void> _confirm(MusicPlayerProvider player) async {
    if (_saving || _selected.isEmpty) return;
    setState(() => _saving = true);
    var added = 0;
    String? failure;
    for (final id in _selected.toList()) {
      final ok = await player.addTrackToPlaylist(widget.playlistId, id);
      if (!ok) {
        failure = player.takePlaylistNotice() ?? '添加失败';
        break;
      }
      added++;
      _selected.remove(id);
    }
    if (!mounted) return;
    setState(() => _saving = false);
    if (failure != null) {
      ScaffoldMessenger.of(context)
        ..clearSnackBars()
        ..showSnackBar(SnackBar(
          content: Text(added > 0 ? '已添加 $added 首，后续失败：$failure' : failure),
          duration: const Duration(seconds: 10),
        ));
      return;
    }
    if (added > 0) Navigator.pop(context, added);
  }

  @override
  Widget build(BuildContext context) {
    final player = context.watch<MusicPlayerProvider>();
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final playlist = player.playlistById(widget.playlistId);
    if (playlist == null) {
      return Scaffold(
        appBar: AppBar(title: const Text('选择音乐')),
        body: const Center(child: Text('这个歌单已经不在了')),
      );
    }
    final local = player.localTracks;
    final cloud = player.serverTracks;

    Widget sectionLabel(String text) => Padding(
          padding: const EdgeInsets.fromLTRB(16, 10, 16, 4),
          child: Text(
            text,
            style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w600),
          ),
        );

    Widget tile(MusicTrack t) {
      final already = player.isTrackInPlaylist(playlist, t);
      final checked = already || _selected.contains(t.id);
      final source = t.isServer ? '云端' : (t.folderName.isEmpty ? '本地' : t.folderName);
      return CheckboxListTile(
        dense: true,
        value: checked,
        title: Text(t.title, maxLines: 1, overflow: TextOverflow.ellipsis),
        subtitle: Text(
          already ? '$source · 已在歌单里' : source,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
        ),
        onChanged: (already || _saving)
            ? null
            : (v) => setState(() {
                  if (v == true) {
                    _selected.add(t.id);
                  } else {
                    _selected.remove(t.id);
                  }
                }),
      );
    }

    return Scaffold(
      appBar: AppBar(
        title: const Text('选择音乐'),
        actions: [
          TextButton(
            onPressed: (_selected.isNotEmpty && !_saving)
                ? () => _confirm(player)
                : null,
            child: Text(_saving
                ? '添加中…'
                : (_selected.isEmpty ? '添加' : '添加（${_selected.length}）')),
          ),
        ],
      ),
      body: (local.isEmpty && cloud.isEmpty)
          ? const Center(child: Text('曲库是空的，先导入音乐'))
          : ListView(
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 8, 16, 2),
                  child: Text(
                    '要加到「${playlist.name}」的歌',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 13,
                      color: isDark ? Colors.white60 : Colors.black54,
                    ),
                  ),
                ),
                if (cloud.isNotEmpty) ...[
                  sectionLabel('云端'),
                  ...cloud.map(tile),
                ],
                if (local.isNotEmpty) ...[
                  sectionLabel('本地'),
                  ...local.map(tile),
                ],
              ],
            ),
    );
  }
}

/// 歌单详情：整个歌单的歌 + 播放全部 + 删歌。
class _PlaylistDetailScreen extends StatelessWidget {
  const _PlaylistDetailScreen({required this.playlistId});

  final String playlistId;

  @override
  Widget build(BuildContext context) {
    final player = context.watch<MusicPlayerProvider>();
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final playlist = player.playlistById(playlistId);

    if (playlist == null) {
      // 被删掉了（另一处删除后返回）—— 别留一个空壳页面。
      return Scaffold(
        appBar: AppBar(title: const Text('歌单')),
        body: const Center(child: Text('这个歌单已经不在了')),
      );
    }

    final items = player.playlistTracks(playlist);
    // 2026-12-14：本地和云端都没有的条目 → 灰行（排在能播的后面）。
    // 行数 = items + missing，与卡片上的 playableCount 口径一致。
    final missing = player.missingPlaylistTracks(playlist);
    final current = player.currentTrack;

    return Scaffold(
      appBar: AppBar(
        title: Text(playlist.name, maxLines: 1, overflow: TextOverflow.ellipsis),
        actions: [
          IconButton(
            tooltip: '选择音乐',
            icon: const Icon(Icons.playlist_add),
            onPressed: () => _addMusic(context, player, playlist),
          ),
          IconButton(
            tooltip: '播放全部',
            icon: const Icon(Icons.play_circle_outline),
            onPressed: items.isEmpty ? null : () => player.playPlaylist(playlist),
          ),
          // ⚠️ 2026-12-04 用户需求：「歌单右上角编辑修改为三个点，点击后的
          // 功能是修改歌单名称和修改歌单封面」。
          //
          // 原来这里是一颗「重命名」铅笔 + 一颗删除，写死了功能。
          // 改成三点菜单：改名 / 换封面 / 删歌单。
          // `setPlaylistCover` 早就在 provider 里（和当初的 `deletePlaylist`
          // 一样，属于"能力有了、UI 没挂"），这次一并接上。
          PopupMenuButton<String>(
            tooltip: '更多',
            icon: const Icon(Icons.more_vert),
            onSelected: (v) {
              switch (v) {
                case 'rename':
                  _rename(context, playlist);
                case 'cover':
                  _pickCover(context, player, playlist);
                case 'delete':
                  _delete(context, player, playlist);
              }
            },
            itemBuilder: (_) => [
              const PopupMenuItem(
                value: 'rename',
                child: ListTile(
                  leading: Icon(Icons.drive_file_rename_outline),
                  title: Text('修改歌单名称'),
                  contentPadding: EdgeInsets.zero,
                ),
              ),
              PopupMenuItem(
                value: 'cover',
                // 空歌单没有歌可选封面 —— 置灰，别点进去给个空列表。
                enabled: items.isNotEmpty,
                child: ListTile(
                  leading: const Icon(Icons.image_outlined),
                  title: const Text('修改歌单封面'),
                  subtitle: items.isEmpty ? const Text('歌单里还没有歌') : null,
                  contentPadding: EdgeInsets.zero,
                ),
              ),
              // 「我喜欢的音乐」不给删除项 —— 它删不掉，就别画出来让人点。
              if (playlist.id != MusicPlayerProvider.kFavoritesPlaylistId)
                const PopupMenuItem(
                  value: 'delete',
                  child: ListTile(
                    leading: Icon(Icons.delete_outline),
                    title: Text('删除歌单'),
                    contentPadding: EdgeInsets.zero,
                  ),
                ),
            ],
          ),
        ],
      ),
      // 2026-12-14：只有能播的和灰行都没有时才显示空态；有灰行就把灰行画出来。
      body: items.isEmpty && missing.isEmpty
          ? Center(
              child: Padding(
                padding: const EdgeInsets.all(32),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      playlist.trackIds.isEmpty
                          ? '这个歌单还是空的'
                          : '这个歌单里的歌都不在了（可能被删了）',
                      textAlign: TextAlign.center,
                      style: TextStyle(
                        color: isDark ? Colors.white60 : Colors.black54,
                      ),
                    ),
                    const SizedBox(height: 12),
                    FilledButton.icon(
                      onPressed: () => _addMusic(context, player, playlist),
                      icon: const Icon(Icons.playlist_add),
                      label: const Text('选择音乐'),
                    ),
                  ],
                ),
              ),
            )
          : ListView.builder(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 16),
              itemCount: items.length + missing.length,
              itemBuilder: (_, i) {
                // 2026-12-14：能播的排前面，灰行排在后面。
                if (i >= items.length) {
                  final m = missing[i - items.length];
                  return Padding(
                    padding: const EdgeInsets.only(bottom: 8),
                    child: _MissingTrackTile(title: m.title),
                  );
                }
                final item = items[i];
                return Padding(
                  padding: const EdgeInsets.only(bottom: 8),
                  child: _TrackTile(
                    track: item,
                    selected: item.id == current?.id,
                    playing: item.id == current?.id && player.isPlaying,
                    downloaded: player.isDownloaded(item),
                    cached: player.isCached(item),
                    // 点歌单里的某首 → 队列是整个歌单（和「播放全部」一致）。
                    onTap: () => player.playTrack(item,
                        queue: items, label: '歌单：${playlist.name}'),
                    onDelete: () async {
                      final removed = await player.removeTrackFromPlaylist(
                          playlist.id, item.id);
                      if (!removed && context.mounted) {
                        _showPlaylistNoticeIfAny(context, player);
                      }
                    },
                    // 真下载（2026-12-13）：直接入队，进度显示在这一行上。
                    onDownload: () => player.downloadTrack(item),
                  ),
                );
              },
            ),
    );
  }

  /// 打开「选择音乐」并把选中的歌逐首加到当前歌单，2026-12-16 晚新增。
  Future<void> _addMusic(
    BuildContext context,
    MusicPlayerProvider player,
    MusicPlaylist p,
  ) async {
    final added = await Navigator.push<int>(
      context,
      MaterialPageRoute<int>(
        builder: (_) => _AddTracksToPlaylistScreen(playlistId: p.id),
      ),
    );
    if (added == null || !context.mounted) return;
    ScaffoldMessenger.of(context)
      ..clearSnackBars()
      ..showSnackBar(SnackBar(content: Text('已添加 $added 首到「${p.name}」')));
  }

  /// 选一首歌当歌单封面（2026-12-04 用户要的功能）。
  ///
  /// 为什么是「选歌」而不是「选图」：`MusicPlaylist` 存的是
  /// `coverTrackId`（一首歌的 id），封面图是从那首歌里抠出来的内嵌图。
  /// 想支持任选一张图，得给模型加图片字段 + 走设置那套 2MB 预算，
  /// 那是另一件事。这里按现有数据结构做。
  Future<void> _pickCover(
    BuildContext context,
    MusicPlayerProvider player,
    MusicPlaylist p,
  ) async {
    final items = player.playlistTracks(p);
    if (items.isEmpty) return;
    final picked = await showModalBottomSheet<String>(
      context: context,
      isScrollControlled: true,
      builder: (ctx) {
        final isDark = Theme.of(ctx).brightness == Brightness.dark;
        return SafeArea(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 16, 20, 8),
                child: Row(
                  children: [
                    const Expanded(
                      child: Text('选一首歌当封面', style: TextStyle(fontSize: 16)),
                    ),
                    Text(
                      '现在是「${_coverLabel(p, items)}」',
                      style: TextStyle(
                        fontSize: 12,
                        color: isDark ? Colors.white54 : Colors.black45,
                      ),
                    ),
                  ],
                ),
              ),
              Flexible(
                child: ListView.builder(
                  shrinkWrap: true,
                  itemCount: items.length,
                  itemBuilder: (_, i) {
                    final t = items[i];
                    // coverTrackId 存的是跨端 stableKey（2026-12-16 起）；
                    // 老数据可能是本机 id，两种都认。空 = 自动取第一首。
                    final selected = p.coverTrackId.isNotEmpty
                        ? (t.stableKey == p.coverTrackId || t.id == p.coverTrackId)
                        : t.stableKey == p.effectiveCoverTrackId;
                    return ListTile(
                      leading: Icon(
                        selected
                            ? Icons.radio_button_checked
                            : Icons.radio_button_unchecked,
                        size: 20,
                      ),
                      title: Text(t.title, maxLines: 1, overflow: TextOverflow.ellipsis),
                      subtitle: t.artist.isEmpty
                          ? null
                          : Text(t.artist,
                              maxLines: 1, overflow: TextOverflow.ellipsis),
                      onTap: () => Navigator.pop(ctx, t.id),
                    );
                  },
                ),
              ),
            ],
          ),
        );
      },
    );
    if (picked == null || !context.mounted) return;
    final ok = await player.setPlaylistCover(p.id, picked);
    if (!ok && context.mounted) _showPlaylistNoticeIfAny(context, player);
  }

  /// 底稿上那句「现在是 X」的措辞 —— 让用户知道当前按哪首算，
  /// 而不是只给一个列表让他猜。
  String _coverLabel(MusicPlaylist p, List<MusicTrack> items) {
    if (p.coverTrackId.isEmpty) {
      final first = items.first;
      return '自动（${first.title}）';
    }
    for (final t in items) {
      if (t.id == p.coverTrackId || t.stableKey == p.coverTrackId) return t.title;
    }
    return '自动（${items.first.title}）';
  }

  Future<void> _rename(BuildContext context, MusicPlaylist p) async {
    final ctrl = TextEditingController(text: p.name);
    final name = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('重命名歌单'),
        content: TextField(
          controller: ctrl,
          autofocus: true,
          maxLength: 30,
          decoration: const InputDecoration(counterText: ''),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('取消')),
          TextButton(
            onPressed: () => Navigator.pop(ctx, ctrl.text),
            child: const Text('保存'),
          ),
        ],
      ),
    );
    ctrl.dispose();
    if (name == null || !context.mounted) return;
    final player = context.read<MusicPlayerProvider>();
    final ok = await player.renamePlaylist(p.id, name);
    if (!ok && context.mounted) _showPlaylistNoticeIfAny(context, player);
  }

  /// 删歌单：先确认，删完退回歌单列表。
  ///
  /// ⚠️ 「我喜欢的音乐」走不到这里（按钮不给它画），这里再挡一道 ——
  /// 万一以后别处也调，不该靠"UI 没画按钮"来保证。
  Future<void> _delete(
    BuildContext context,
    MusicPlayerProvider player,
    MusicPlaylist p,
  ) async {
    if (p.id == MusicPlayerProvider.kFavoritesPlaylistId) return;
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('删除歌单'),
        content: Text(
          player.playableCount(p) == 0
              ? '删除「${p.name}」？'
              : '删除「${p.name}」？\n\n歌单里有 ${player.playableCount(p)} 首歌，'
                  '删除歌单不会删掉歌曲本身。',
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('取消')),
          TextButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('删除'),
          ),
        ],
      ),
    );
    if (ok != true) return;
    final deleted = await player.deletePlaylist(p.id);
    if (!deleted) {
      if (context.mounted) _showPlaylistNoticeIfAny(context, player);
      return;
    }
    if (!context.mounted) return;
    // 删的是当前这个页面的歌单 —— 留着会变成「这个歌单已经不在了」的空壳页。
    Navigator.of(context).pop();
  }
}

/// 沉浸式播放页（LG 那张图的样子）。
///
/// ## 用户 2026-12-01 的原话，逐条对着做
///
/// > 「迷你播放条点击后进去沉浸式专辑页面，左右滑动切歌，可以上下拖拽，
/// >   不是手势，是可以抓着不松，松手的时候有个判定值决定收起还是展开，
/// >   也可以点击展开，滑动展开，拖动收起预览。」
///
/// | 要求 | 实现 |
/// |---|---|
/// | 左右滑动切歌 | `PageView`，`viewportFraction: 0.8` 让两侧露出相邻封面 |
/// | 上下拖拽、**抓着不松** | `onVerticalDragUpdate` 跟手位移（不是 `Dismissible` 那种松手才动） |
/// | 松手判定值 | 拖过 1/4 屏高**或**向下甩速 > 900px/s → 收起；否则弹回 |
/// | 点击展开 | 点封面区以外的空白也能收起？—— 不，按 LG 是**顶部下箭头**收起 |
/// | 拖动收起预览 | 路由是 `opaque: false`，往下拖时能看见背后音乐页的迷你条 |
///
/// ⚠️ 为什么必须 `opaque: false`：`MaterialPageRoute` 全屏不透明，
/// 往下拖动时背后是黑的，「收起预览」根本看不见 —— 那不叫预览。
class _ImmersivePlayerScreen extends StatefulWidget {
  const _ImmersivePlayerScreen({
    super.key,
    this.onCollapseTap,
    this.sheetProgress = 1.0,
    this.coverHidden = false,
    this.onOpenLyrics,
    this.onDragDelta,
    this.onDragSettle,
    this.coverKey,
    this.flyKeys,
    this.flyHidden = false,
  });

  /// 歌名、歌手、红心、上一首、播放、下一首的 key，给外层量飞行终点。
  final _FlyKeys? flyKeys;

  /// 拖动中间藏起这 6 个元素（外层在画飞行副本），布局保留。
  final bool flyHidden;

  /// 浮层模式：下拉增量交给外层进度（正数向上，1.0 = 一整屏高）。
  /// 非空时不再用 `_drag` 自己平移，也不走 `Navigator.pop`。
  final ValueChanged<double>? onDragDelta;

  /// 浮层模式：松手甩速（px/s，正数向下）。
  final ValueChanged<double>? onDragSettle;

  /// 挂在当前歌那页大封面上，给外层实测飞行封面的终点。
  final GlobalKey? coverKey;

  /// 顶栏 `⌄` 收起：浮层模式由外层把进度收到 0；为空（路由版）时才 pop。
  final VoidCallback? onCollapseTap;

  /// 浮层模式：外层的展开进度（0~1）。下拉不再改 `_drag`，
  /// UI 渐隐改按它折算出的等效下拉距离算。
  final double sheetProgress;

  /// 单击（不是拖）时回调 —— 用户 2026-12-02 要的是「沉浸页单击进入第二屏歌词页」。
  final VoidCallback? onOpenLyrics;

  /// 拖动中隐藏整块封面区 —— 那一刻音乐页在画「飞行封面」。
  final bool coverHidden;

  @override
  State<_ImmersivePlayerScreen> createState() => _ImmersivePlayerScreenState();
}

class _ImmersivePlayerScreenState extends State<_ImmersivePlayerScreen> {
  PageController? _pageCtrl;

  Widget _fly(GlobalKey? k, Widget child) => Opacity(
        opacity: widget.flyHidden ? 0 : 1,
        child: KeyedSubtree(key: k, child: child),
      );

  /// 当前往下拖了多少像素（跟手，不松手就一直在变）。
  double _drag = 0;

  /// PageView 翻页会触发 `playTrack`，而 `playTrack` 又会 `notifyListeners`，
  /// 后者可能让 PageView 被重建 —— 加个标记避免自己触发自己。
  bool _syncingPage = false;

  /// 上一次把 PageView 同步到哪首歌了。
  ///
  /// 用来区分「歌真的变了」和「同一首歌又通知了一次」——
  /// 后者在播放进度每秒更新时会发生几十次，不做这个判断会疯狂 animate。
  String? _lastSyncedTrackId;

  // 2026-12-02：`_initialIndex` 已删 —— 它的唯一用途是把 Hero 钉在
  // "进入时的那一页"，而 Hero 这一整套已经拆了（原因见文件头注释）。
  // 现在封面由音乐页顶层的飞行封面绘制，PageView 只管横向翻页。

  @override
  void dispose() {
    _pageCtrl?.dispose();
    super.dispose();
  }

  /// 只在**首次**建 PageController；之后的位置变化由 [build] 里那段同步负责。
  ///
  /// ⚠️ 第一版这里写的是 `if (ctrl == null || ctrl.initialPage != idx)`，
  /// 但内层只处理 `ctrl == null` —— 外层条件成了死代码，还**掩盖了一个真 bug**：
  /// 点沉浸页的「下一首」按钮时歌换了、PageView 却停在原页，
  /// 封面和实际在放的歌对不上。修法见 build 里的 `_lastSyncedTrackId`。
  PageController _ensureController(int initialIndex) {
    return _pageCtrl ??= PageController(
      initialPage: initialIndex,
      viewportFraction: 0.8,
    );
  }

  /// 手指松开、页面停稳之后，才把"现在停在哪一页"提交成切歌。
  ///
  /// ## 为什么不用 `onPageChanged`（2026-12-01 用户反馈）
  ///
  /// > 「滑动没有松手也切换歌曲了」
  ///
  /// `onPageChanged` 是**页面滚过一半就触发**的 —— 手指还按着屏幕、只是滑过了
  /// 中线，歌就换了。手感是"滑到哪儿它自己就跳"，不是用户选的。
  ///
  /// 现在挂在 `ScrollEndNotification` 上：松手、惯性滚动停稳，才提交一次。
  ///
  /// ⚠️ `animateToPage`（点「下一首」触发的那个同步）结束时也会发
  /// `ScrollEndNotification` —— 那时目标歌 == 当前歌，下面的守卫直接返回，
  /// 不会重复播放。
  void _commitVisiblePage() {
    if (_syncingPage) return;
    final page = _pageCtrl?.page?.round();
    if (page == null) return;
    final player = context.read<MusicPlayerProvider>();
    final order = player.currentOrder;
    if (page < 0 || page >= order.length) return;
    final target = order[page];
    if (target.id == player.currentTrack?.id) return;
    _syncingPage = true;
    player.playTrack(target).whenComplete(() {
      _syncingPage = false;
    });
  }

  @override
  Widget build(BuildContext context) {
    final player = context.watch<MusicPlayerProvider>();
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final order = player.currentOrder;
    final track = player.currentTrack;
    final media = MediaQuery.of(context);
    final screenH = media.size.height;
    final screenW = media.size.width;

    // 往下拖时的视觉反馈：内容跟手下移 + 轻微缩小（让背后露得更多）。
    final progress = (_drag / (screenH * 0.5)).clamp(0.0, 1.0);
    // 0.22 而不是 0.12：原来只缩 12%，实际拖动时几乎看不出来 ——
    // 用户 2026-12-01 报「下滑没有封面和按钮动画」。
    // 现在拖到底缩到 0.78，配合下方的 UI 渐隐，变化就明显了。
    final scale = 1.0 - progress * 0.22;

    // LG 的做法（用户 2026-12-01：「lg 拖动某个程度多余ui会隐藏」）：
    // 往下拖到一定深度，顶栏 / 标题 / 进度 / 控制**全部渐隐**，只留封面。
    // 这样拖到底时屏幕上只剩封面向下走，背后迷你条自然显出来。
    //
    // 用 0.18 屏高做满隐距离：比"收起判定"的 0.25 略短，
    // 于是"UI 已经全没了"永远早于"松手会收起"，视觉上不会卡在中间态。
    // 浮层模式下 `_drag` 恒为 0，渐隐改用进度折算的等效下拉距离（2026-12-07）。
    final dragPx = widget.onDragDelta != null
        ? (1 - widget.sheetProgress) * screenH
        : _drag;
    final uiOpacity = (1.0 - dragPx / (screenH * 0.15)).clamp(0.0, 1.0);

    if (order.isEmpty || track == null) {
      return const Scaffold(
        backgroundColor: Colors.transparent,
        body: Center(child: Text('还没有正在播放的音乐')),
      );
    }

    final idx =
        player.currentOrderIndex.clamp(0, order.length == 0 ? 0 : order.length - 1);
    final ctrl = _ensureController(idx);

    // ## 当前歌变了就把 PageView 跟过去
    //
    // 场景：点沉浸页的「下一首」/「上一首」按钮、或从通知栏切歌 ——
    // 歌换了但 PageView 不会自己动，封面和实际在放的歌就对不上。
    //
    // ⚠️ 两个必须的守卫：
    // - `_syncingPage`：**用户滑动**引起的换歌不要在这里再 animate 一次，
    //   否则会和手指抢、把页面拽回去。
    // - `hasClients` / `mounted`：首帧 PageView 还没挂上，直接调会抛。
    if (!_syncingPage && _lastSyncedTrackId != track.id) {
      _lastSyncedTrackId = track.id;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted || !ctrl.hasClients) return;
        // 已经在那一页了就别动（避免打断正在进行的滑动动画）。
        if (ctrl.page?.round() == idx) return;
        ctrl.animateToPage(
          idx,
          duration: const Duration(milliseconds: 260),
          curve: Curves.easeOutCubic,
        );
      });
    }

    return Scaffold(
      // 透明背景：拖下去时能看见背后的音乐页（「拖动收起预览」）。
      backgroundColor: Colors.transparent,
      body: GestureDetector(
        // 单击 → 进歌词屏。用 onTap 而不是 onTapUp：它会和下面的
        // onVerticalDrag* 一起进手势竞技场，真拖动时 tap 会被取消（不会误触）。
        onTap: widget.onOpenLyrics,
        // ⚠️ 用 onVerticalDrag* 而不是 onPan*：
        // PageView 自己要横向拖动，`onPan` 会跟它抢手势导致左右滑卡住。
        // 纵向和横向在手势竞技场里按首次移动方向分配，能共存。
        onVerticalDragUpdate: (d) {
          final delta = widget.onDragDelta;
          if (delta != null) {
            delta(-d.delta.dy / screenH);
            return;
          }
          // 只允许往下拖（往上拖没有内容可露，直接忽略）。
          //
          // ⚠️ 要 clamp 上限：不封顶的话用户一路往下拖能把内容拖出屏幕很远，
          // 松手弹回时画面会"嗖"地窜回来，看着像 bug。
          final next = _drag + d.delta.dy;
          setState(() {
            _drag = next < 0 ? 0 : (next > screenH * 0.9 ? screenH * 0.9 : next);
          });
        },
        onVerticalDragEnd: (d) {
          final settle = widget.onDragSettle;
          if (widget.onDragDelta != null) {
            settle?.call(d.velocity.pixelsPerSecond.dy);
            return;
          }
          final thresh = screenH * 0.25;
          final flung = d.velocity.pixelsPerSecond.dy > 900;
          if (_drag > thresh || flung) {
            // 浮层模式在上面 onDragDelta 分支就返回了，走到这里的只有路由版。
            Navigator.pop(context);
          } else {
            setState(() => _drag = 0);
          }
        },
        child: Transform.translate(
          offset: Offset(0, _drag),
          child: Transform.scale(
            scale: scale,
            child: Stack(
              children: [
                // 背景：**纯色**，跟 LG 截图一致（2026-12-01 对比后改）。
                // LG 的沉浸页背景就是一片纯色，不铺封面 —— 沉浸感来自那张大封面。
                // ⚠️ 必须 `Positioned.fill`：`ColoredBox` 没有子级，
                // 在 Stack 里不给位置就会塌成 0×0 —— 表现是"背景丢了"，
                // 露出的其实是底下音乐页。
                Positioned.fill(
                  child: ColoredBox(
                    color: Theme.of(context).scaffoldBackgroundColor,
                  ),
                ),
                // ## 为什么要盖一条顶栏高度的实心色块（2026-12-02）
                //
                // 用户报：「拖动进入沉浸页不覆盖顶部，点击会覆盖，应该都覆盖」——
                // 他要的是**返回箭头、标题、文件夹/更多图标那一排**也被沉浸页盖住。
                //
                // 根因：本页是音乐页 `Stack` 里的一层浮层，而音乐页本身是
                // `Scaffold(appBar: AppBar(...))`。沉浸页 `Positioned.fill`
                // 铺的只是 **body** 的范围 —— body 从 AppBar 下沿开始，
                // 状态栏和 AppBar 那一整条根本不在浮层的坐标系里，所以盖不住。
                // 点迷你条（`onSheetOpen` 动画到 1）和拖动松手（`_settleSheet`）
                // 走的是同一条 `_sheetProgress` 路径，差别只在"盖住了多少画面"：
                // 动画到 1 时人是全屏专注看的，拖动时手指还压在迷你条上、
                // 视线停在封面，于是同一件事看起来像两个症状。
                //
                // 修法：让**音乐页在浮层起来时把自己的 AppBar 工具栏让开**
                // （见音乐页 `Scaffold` 的 `_sheetProgress` 判定）。
                //
                // ### 原来这里那条「状态栏高度的底色块」为什么删了（2026-12-11）
                //
                // 原先 AppBar 是连状态栏一起塌成 0 的，顶上会露空，于是这里补了一条
                // `top: 0, height: media.padding.top` 的 scaffoldBackgroundColor 色块。
                // 结果它**正好盖在状态栏上**，颜色又和音乐页 AppBar 不同 ——
                // 用户靠这个色差发现「沉浸页全屏覆盖了状态栏」。
                // 现在音乐页只塌工具栏、状态栏那条仍由 AppBar 自己画，
                // 本页从状态栏下沿开始，顶上不再露空，这个色块就不需要了。
                // ⚠️ 别再加回来：要盖的是 AppBar 那排，不是状态栏。
                SafeArea(
                  child: Column(
                    children: [
                      Opacity(
                        opacity: uiOpacity,
                        child: _topBar(context),
                      ),
                      // 大封面区（PageView 左右滑动切歌）
                      //
                      // ⚠️ **故意不设 `onPageChanged`**（2026-12-01 用户反馈
                      // 「滑动没有松手也切换歌曲了」）：
                      // `onPageChanged` 是页面滚过一半就触发的，手指还按着屏幕
                      // 歌就换了 —— 手感是"滑到哪儿它就自己跳"。
                      // 改成听 `ScrollEndNotification`：**松手、页面停稳之后**
                      // 才提交切歌。
                      // 封面区 : 下方 = 1 : 1.1
                      // （LG sliding_player 里 player_screen_*_weight 的实测值）
                      Expanded(
                        flex: 10,
                        child: Opacity(
                        opacity: widget.coverHidden ? 0 : 1,
                        child: NotificationListener<ScrollEndNotification>(
                          onNotification: (n) {
                            _commitVisiblePage();
                            return false;
                          },
                          // ⚠️ 这里**没有** Hero（2026-12-02 拆掉，原因见文件头
                          // `_kCoverHeroTag` 那段注释）。拖动中间由音乐页顶层的
                          // 飞行封面绘制，`widget.coverHidden` 负责把这块让开。
                          child: PageView.builder(
                            controller: ctrl,
                            itemCount: order.length,
                            itemBuilder: (_, i) {
                              final t = order[i];
                              final cover = _CoverArt(
                                // 只有当前歌那页挂 key（GlobalKey 不能重复）。
                                coverKey: t.id == track.id
                                    ? widget.coverKey
                                    : null,
                                // 每页自己读自己的封面（读不到就退回
                                // 当前播放的封面）—— 见 [_CoverArt] 的注释。
                                path: t.isServer ? '' : t.path,
                                serverTrack: t.isServer ? t : null,
                                // ⚠️ **只有当前页**才拿保守底图。
                                // 原来所有页都传 `player.artwork`，结果每页读不到
                                // 封面时都退回"当前歌的封面" —— 用户看到的就是
                                // 「左右滑都是同一张图」。
                                //
                                // 非当前页：读不到就显示图标占位（语义正确 ——
                                // 那首歌本来就没有封面）。
                                fallback: t.id == track.id
                                    ? player.artwork
                                    : null,
                                accent: isDark
                                    ? const Color(0xFF7DD3FC)
                                    : const Color(0xFF0284C7),
                              );
                              return Padding(
                                padding: const EdgeInsets.symmetric(
                                    horizontal: 10, vertical: 8),
                                child: cover,
                              );
                            },
                          ),
                        ),
                        ),
                      ),
                      // 下方（信息 + 控制）= weight 1.1；内部 标题区:控制区 = 22 : 36
                      Expanded(
                        flex: 11,
                        child: Opacity(
                          opacity: uiOpacity,
                          child: Column(
                          // 这块的比例**全部来自 LG 的实测值**（`aapt2 dump resources`
                          // 解出来的 `dimen/player_screen_*_weight`，xxxhdpi 那一档）：
                          //
                          //   标题+歌手区 22 : 控制按钮区 36 : 进度条区 14 :
                          //   工具按钮区 15 : 空底区 17        （合计 104）
                          //
                          // 2026-12-02 之前我写的是「全贴底、没有空底」—— 用户说的
                          // 「排版还是差一点」就是这个：LG 底部那 17/104 ≈ 16% 是空的，
                          // 内容整体比贴底高一截。
                          //
                          // ⚠️ 工具按钮区那 15 本来是空的（均衡器那种按钮不抄），所以我把它并进
                          // 空底、按 22+36+14+32=104 对齐。
                          //
                          // 2026-12-02 用户要「沉浸页下方加三个按钮：红心、播放列表、
                          // 功能栏（功能栏先空着）」—— 正好用回这 15：**总权重不变**，
                          // 只是把那块空底切成「工具区 15 + 空底 17」，排版比例仍是 LG 的。
                          children: [
                            Expanded(
                              flex: 22,
                              child: Align(
                                alignment: Alignment.bottomCenter,
                                child: _titleBlock(track, isDark),
                              ),
                            ),
                            Expanded(
                              flex: 36,
                              child: Align(
                                alignment: Alignment.center,
                                child: _controls(player, isDark),
                              ),
                            ),
                            Expanded(
                              flex: 14,
                              child: Align(
                                alignment: Alignment.center,
                                child: _progressBlock(player, isDark, screenW),
                              ),
                            ),
                            Expanded(
                              flex: 15,
                              child: Align(
                                alignment: Alignment.center,
                                child: _toolBar(player, isDark),
                              ),
                            ),
                            const Spacer(flex: 17),
                          ],
                        ),
                        ),
                      ),
                      const SizedBox(height: 16),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  /// 沉浸页顶栏。2026-12-16 晚所有者要求：去掉顶上的「云端/歌单」来源文字
  /// 和右上角歌词按钮 —— 只留左上角收起箭头，进来就是专注看歌词/封面。
  Widget _topBar(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(4, 4, 4, 0),
      child: Align(
        alignment: Alignment.centerLeft,
        child: IconButton(
          tooltip: '收起',
          icon: const Icon(Icons.keyboard_arrow_down, size: 28),
          // ⚠️ 2026-12-02：这里原来写的是 `Navigator.pop(context)` ——
          // 浮层模式下它根本没有中间路由可 pop，按下去会把**整个音乐页**弹掉。
          // 和下滑收起走同一条路：有 onCollapseTap 就交给它，没有（二级页那种
          // 还走路由的场景）才真的 pop。
          onPressed: () {
            final collapse = widget.onCollapseTap;
            if (collapse != null) {
              collapse();
            } else {
              Navigator.pop(context);
            }
          },
        ),
      ),
    );
  }

  Widget _titleBlock(MusicTrack track, bool isDark) {
    return Padding(
      // LG：title_and_artist_area_side_margin = 16dp，title_text_bottom_margin = 1dp。
      padding: const EdgeInsets.fromLTRB(16, 0, 16, 1),
      child: Column(
        children: [
          _fly(widget.flyKeys?.title, Text(
            track.title,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            textAlign: TextAlign.center,
            style: const TextStyle(
              fontSize: 20,
              fontWeight: FontWeight.w700,
            ),
          )),
          const SizedBox(height: 4),
          _fly(widget.flyKeys?.artist, Text(
            track.artist.isNotEmpty ? track.artist : '未知歌手',
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            textAlign: TextAlign.center,
            style: TextStyle(
              fontSize: 13,
              color: isDark ? Colors.white70 : Colors.black54,
            ),
          )),
        ],
      ),
    );
  }

  Widget _progressBlock(
    MusicPlayerProvider player,
    bool isDark,
    double screenW,
  ) {
    final dur = player.duration.inMilliseconds;
    // ⚠️ 2026-12-04：夹取规则统一收在 `MusicPlayerProvider.displayPosition`
    // 里（带测试），这里不再自己写一份 clamp —— 之前就是各写一份、其中
    // 一份把 `dur == 0` 的上限当成 1 毫秒，于是「进度条往后闪」。
    final shown = MusicPlayerProvider.displayPosition(
      player.position,
      player.duration,
    );
    final pos = shown.inMilliseconds.toDouble();
    final accent = isDark ? const Color(0xFF7DD3FC) : const Color(0xFF0284C7);
    return Padding(
      // LG：seek_bar_side_margin = 21dp，seek_bar_max_height = 2.5dp。
      padding: const EdgeInsets.symmetric(horizontal: 21),
      child: Column(
        children: [
          SliderTheme(
            data: SliderTheme.of(context).copyWith(
              trackHeight: 2.5,
              thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 6),
              overlayShape: const RoundSliderOverlayShape(overlayRadius: 14),
              activeTrackColor: accent,
              inactiveTrackColor: accent.withOpacity(0.25),
              thumbColor: accent,
            ),
            child: Slider(
              value: pos,
              // 时长未知时 max 必须 >= value（Slider 会断言），
              // 且不能让 1 毫秒这种假上限把滑块钉在左边 —— 所以取
              // 「位置本身」当上限，滑块就停在右端且禁用拖动，
              // 视觉上比「钉在最左」诚实：位置是对的，只是总长还不知道。
              max: dur > 0 ? dur.toDouble() : (pos > 0 ? pos : 1),
              onChanged: dur <= 0
                  ? null
                  : (v) => player.seek(Duration(milliseconds: v.round())),
            ),
          ),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16),
            child: Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                Text(_fmt(player.position), style: _timeStyle(isDark)),
                // 总时长未知（曲库里没存、也还没播过）时显示 "--:--"，
                // 而不是 "00:00" —— 后者会被读成"这首歌时长就是 0"。
                // 2026-12-02：冷启动恢复上次曲目时正是这个状态。
                Text(
                  player.duration > Duration.zero
                      ? _fmt(player.duration)
                      : '--:--',
                  style: _timeStyle(isDark),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  TextStyle _timeStyle(bool isDark) => TextStyle(
        fontSize: 11,
        color: isDark ? Colors.white54 : Colors.black45,
      );

  Widget _controls(MusicPlayerProvider player, bool isDark) {
    final accent = isDark ? const Color(0xFF7DD3FC) : const Color(0xFF0284C7);
    return Padding(
      // LG：control_buttons_side_margin = 21dp。
      padding: const EdgeInsets.fromLTRB(21, 0, 21, 0),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.spaceEvenly,
        children: [
          IconButton(
            tooltip: '随机',
            icon: Icon(
              Icons.shuffle,
              color: player.shuffle ? accent : null,
            ),
            onPressed: player.toggleShuffle,
          ),
          _fly(widget.flyKeys?.prev, IconButton(
            tooltip: '上一首',
            iconSize: 34,
            icon: const Icon(Icons.skip_previous),
            onPressed: player.previous,
          )),
          // 主播放键：大一号、圆形底
          _fly(widget.flyKeys?.play, Container(
            decoration: BoxDecoration(
              color: accent.withOpacity(0.14),
              shape: BoxShape.circle,
            ),
            child: IconButton(
              tooltip: player.isPlaying ? '暂停' : '播放',
              iconSize: 40,
              icon: Icon(
                player.isPlaying
                    ? Icons.pause_rounded
                    : Icons.play_arrow_rounded,
                color: accent,
              ),
              onPressed: player.togglePlayPause,
            ),
          )),
          _fly(widget.flyKeys?.next, IconButton(
            tooltip: '下一首',
            iconSize: 34,
            icon: const Icon(Icons.skip_next),
            onPressed: player.next,
          )),
          IconButton(
            tooltip: '循环',
            icon: Icon(
              player.repeatMode == MusicRepeatMode.one
                  ? Icons.repeat_one
                  : Icons.repeat,
              color: player.repeatMode == MusicRepeatMode.off ? null : accent,
            ),
            onPressed: player.cycleRepeatMode,
          ),
        ],
      ),
    );
  }

  String _fmt(Duration d) {
    final m = d.inMinutes.remainder(60).toString().padLeft(2, '0');
    final s = d.inSeconds.remainder(60).toString().padLeft(2, '0');
    return '$m:$s';
  }

  /// 沉浸页下方那排工具按钮（用户 2026-12-02）。
  ///
  void _showMoreSnack(String message, {int seconds = 4}) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(
        content: Text(message),
        duration: Duration(seconds: seconds),
      ));
  }

  /// 右下角「…」的功能面板（2026-12-16 晚起不再是占位）。
  ///
  /// 所有者要求的三项：添加到歌单（选一个已有歌单）、上传歌词到云端
  /// （云端没有这首歌就直说不能上传）、上传歌词到本地（从本机选 `.lrc`，
  /// 只在这台设备生效）。
  Future<void> _openMoreActions(
      MusicPlayerProvider player, bool isDark) async {
    final track = player.currentTrack;
    if (track == null) return;
    final action = await showModalBottomSheet<String>(
      context: context,
      showDragHandle: true,
      backgroundColor: isDark ? const Color(0xFF0F172A) : Colors.white,
      builder: (ctx) => SafeArea(
        top: false,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              leading: const Icon(Icons.playlist_add),
              title: const Text('添加到歌单'),
              subtitle: const Text('把这首歌加到你选的歌单里'),
              onTap: () => Navigator.pop(ctx, 'playlist'),
            ),
            ListTile(
              leading: const Icon(Icons.cloud_upload_outlined),
              title: const Text('上传歌词到云端'),
              subtitle: Text(track.isServer
                  ? '存到服务器，换设备也能看到'
                  : '云端没有这首歌，不能上传到云端'),
              onTap: () => Navigator.pop(ctx, 'lyrics_cloud'),
            ),
            ListTile(
              leading: const Icon(Icons.lyrics_outlined),
              title: const Text('上传歌词到本地'),
              subtitle: const Text('从本机选择 .lrc 文件，只在这台设备生效'),
              onTap: () => Navigator.pop(ctx, 'lyrics_local'),
            ),
          ],
        ),
      ),
    );
    if (action == null || !mounted) return;
    if (action == 'playlist') {
      await _addTrackToPlaylistPicker(player, track);
      return;
    }
    if (action == 'lyrics_cloud' || action == 'lyrics_local') {
      final msg = action == 'lyrics_cloud'
          ? await player.uploadLyricsFor(track)
          : await player.useLocalLyricsFor(track);
      if (msg == null || !mounted) return;
      // 「已…」是成功/中性提示；其余（云端没有这首歌 / 不是 UTF-8 / 上传失败）
      // 留够时间让用户看清。
      _showMoreSnack(msg, seconds: msg.startsWith('已') ? 4 : 10);
    }
  }

  /// 「添加到歌单」：列出现有歌单；已经在这首歌的歌单里就置灰并写明，
  /// 不让人点了之后才从提示里发现没加进去。
  Future<void> _addTrackToPlaylistPicker(
      MusicPlayerProvider player, MusicTrack track) async {
    final playlists = player.playlists;
    if (playlists.isEmpty) {
      _showMoreSnack('还没有歌单，先在音乐页新建一个');
      return;
    }
    final chosen = await showModalBottomSheet<MusicPlaylist>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (ctx) => SafeArea(
        top: false,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Padding(
              padding: EdgeInsets.fromLTRB(20, 0, 20, 8),
              child: Align(
                alignment: Alignment.centerLeft,
                child: Text('添加到歌单',
                    style:
                        TextStyle(fontSize: 16, fontWeight: FontWeight.w700)),
              ),
            ),
            ConstrainedBox(
              constraints: BoxConstraints(
                maxHeight: MediaQuery.of(ctx).size.height * 0.55,
              ),
              child: ListView(
                shrinkWrap: true,
                children: [
                  for (final p in playlists)
                    ListTile(
                      leading: Icon(player.isTrackInPlaylist(p, track)
                          ? Icons.check_circle_outline
                          : Icons.queue_music),
                      title: Text(p.name, maxLines: 1,
                          overflow: TextOverflow.ellipsis),
                      subtitle: Text(player.isTrackInPlaylist(p, track)
                          ? '已在这个歌单里'
                          : '${player.playableCount(p)} 首'),
                      enabled: !player.isTrackInPlaylist(p, track),
                      onTap: player.isTrackInPlaylist(p, track)
                          ? null
                          : () => Navigator.pop(ctx, p),
                    ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
    if (chosen == null || !mounted) return;
    final ok = await player.addTrackToPlaylist(chosen.id, track.id);
    if (!mounted) return;
    if (!ok) {
      _showMoreSnack(player.takePlaylistNotice() ?? '添加失败', seconds: 10);
      return;
    }
    _showMoreSnack('已添加到歌单「${chosen.name}」');
  }

  /// 三颗，从左到右：
  ///   1. **红心** —— 和 mini 条那颗是同一个 `toggleFavorite`；
  ///   2. **播放列表** —— 弹出当前队列，能点着跳；
  ///   3. **更多** —— 2026-12-16 晚起：添加到歌单 / 上传歌词到云端 /
  ///      上传歌词到本地（见 [_openMoreActions]）。
  Widget _toolBar(MusicPlayerProvider player, bool isDark) {
    final dim = isDark ? Colors.white60 : Colors.black45;
    final favColor = player.isCurrentFavorite
        ? const Color(0xFFE11D48)
        : dim;
    return Padding(
      // 和 _controls 同一套边距，保证这排按钮和上面控制键左对齐。
      padding: const EdgeInsets.fromLTRB(21, 0, 21, 0),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: [
          IconButton(
            tooltip: player.isCurrentFavorite ? '取消喜欢' : '喜欢',
            icon: _fly(widget.flyKeys?.fav, Icon(
              player.isCurrentFavorite
                  ? Icons.favorite_rounded
                  : Icons.favorite_border_rounded,
              color: favColor,
              size: 24,
            )),
            onPressed: player.currentTrack == null
                ? null
                : () async {
                    await player.toggleFavorite();
                    if (!mounted) return;
                    final failure = player.takePlaylistNotice();
                    if (failure != null) {
                      ScaffoldMessenger.of(context)
                        ..hideCurrentSnackBar()
                        ..showSnackBar(SnackBar(
                          content: Text(failure),
                          duration: const Duration(seconds: 10),
                        ));
                      return;
                    }
                    final name = player.favoritesPlaylist?.name ??
                        MusicPlayerProvider.kFavoritesPlaylistName;
                    ScaffoldMessenger.of(context)
                      ..hideCurrentSnackBar()
                      ..showSnackBar(SnackBar(
                        content: Text(player.isCurrentFavorite
                            ? '已加入「$name」'
                            : '已从「$name」移除'),
                        duration: const Duration(seconds: 2),
                      ));
                  },
          ),
          IconButton(
            tooltip: '播放列表',
            icon: Icon(Icons.queue_music_rounded, color: dim, size: 24),
            onPressed: player.currentTrack == null
                ? null
                : () => _showQueueSheet(context, player, isDark),
          ),
          IconButton(
            tooltip: '更多功能',
            icon: Icon(Icons.more_horiz_rounded, color: dim, size: 24),
            onPressed: player.currentTrack == null
                ? null
                : () => _openMoreActions(player, isDark),
          ),
        ],
      ),
    );
  }
}


/// 沉浸页的大封面（方形）。
///
/// ## 为什么每页自己读，而不是只用 `player.artwork`（2026-12-01 修）
///
/// 用户原话：「沉浸切换下一首的时候有个切换了才显示封面」。
///
/// 原因：`player.artwork` **只有当前播放那首的**。翻到相邻页时那一页还不是
/// "当前歌"，拿不到图 → 显示占位图标；松手切歌后 `_loadArtwork` 才异步解出封面 →
/// 这时才"刷"地一下换成真图。看着就像"切了之后才显示封面"。
///
/// 现在每页自己 `ArtworkReader.read(path)`（**有 60 条 LRU 缓存**，第二次直接命中），
/// 翻过去时图早就备好了。
///
/// [fallback] 再兜一层：读不到（云端歌没本地文件 / 解析失败）时退回当前播放那首的封面，
/// 而不是一个空占位 —— 翻页时不会闪白块。
class _CoverArt extends StatefulWidget {
  const _CoverArt({
    required this.path,
    this.serverTrack,
    required this.fallback,
    required this.accent,
    this.coverKey,
  });

  /// 云端曲目（没有本地文件）时传进来，从 [MusicCoverCache] 取（2026-12-14）。
  final MusicTrack? serverTrack;

  /// 挂在方形封面（`AspectRatio`）上，给音乐页实测飞行终点。
  final GlobalKey? coverKey;

  /// 本地文件路径。云端歌传空串（没有本地文件可解析）。
  final String path;

  /// 读不到时用哪张图顶上。
  final Uint8List? fallback;

  final Color accent;

  @override
  State<_CoverArt> createState() => _CoverArtState();
}

class _CoverArtState extends State<_CoverArt> {
  Uint8List? _art;

  @override
  void initState() {
    super.initState();
    // 2026-12-15：同 _TrackAvatar —— 凭据晚注入时首取为 null，收到通知再取一次。
    MusicCoverCache.instance.credentialsRevision.addListener(_onCredentials);
    _load();
  }

  @override
  void dispose() {
    MusicCoverCache.instance.credentialsRevision.removeListener(_onCredentials);
    super.dispose();
  }

  void _onCredentials() {
    if (!mounted || _art != null || widget.serverTrack == null) return;
    setState(_load);
  }

  @override
  void didUpdateWidget(covariant _CoverArt old) {
    super.didUpdateWidget(old);
    if (old.path != widget.path ||
        old.serverTrack?.serverId != widget.serverTrack?.serverId) {
      _art = null;
      _load();
    }
  }

  void _load() {
    final st = widget.serverTrack;
    if (st != null) {
      final want = st.serverId;
      _art = MusicCoverCache.instance.peek(want);
      MusicCoverCache.instance.get(st).then((art) {
        // 翻页/切歌后这页已换成别的歌：丢弃，防「封面和歌不是同一首」。
        if (!mounted || widget.serverTrack?.serverId != want) return;
        if (art == null || art.isEmpty) return;
        setState(() => _art = art);
      }).catchError((Object _) {});
      return;
    }
    final p = widget.path;
    if (p.isEmpty) return;
    // 丢到事件循环里读：`read()` 是同步的，首次要解析几百 KB 文件头。
    Future<Uint8List?>(() => ArtworkReader.instance.read(p)).then((art) {
      if (!mounted || art == null || art.isEmpty) return;
      setState(() => _art = art);
    }).catchError((Object _) {});
  }

  Uint8List? get _shown => _art ?? widget.fallback;

  @override
  Widget build(BuildContext context) {
    final art = _shown;
    // 方形（用户 2026-12-01：「封面和 lg 一样方形就行」）。
    //
    // ⚠️ ⚠️ **必须包 `Center`** —— 这是 2026-12-01 晚用户第二次指出的：
    // 「你说是方的但你做的是长方形」。
    //
    // 原因：`PageView` 给每页的是**紧约束**（宽高都定死），而 `AspectRatio`
    // 的实现第一行就是 `if (constraints.isTight) return constraints.smallest;`
    // —— 紧约束下它**根本不按比例算**，直接把页面的宽高原样交出去。
    // 于是"1:1"变成了「页宽 × 页高」的长方形。
    //
    // 包一层 `Center` 后子级拿到的是 loose 约束（0..max），AspectRatio 才会
    // 真的按 1:1 算，并在高度不够时缩小宽度。
    return Center(
      child: AspectRatio(
        key: widget.coverKey,
        aspectRatio: 1,
        child: ClipRRect(
          borderRadius: BorderRadius.circular(14),
          child: art != null
              ? Image.memory(
                  art,
                  fit: BoxFit.cover,
                  gaplessPlayback: true,
                  errorBuilder: (_, __, ___) => _placeholder(),
                )
              : _placeholder(),
        ),
      ),
    );
  }

  Widget _placeholder() => Container(
        color: widget.accent.withOpacity(0.10),
        child: Icon(Icons.album, color: widget.accent, size: 64),
      );
}


/// 打开沉浸式播放页（迷你条 / 二级页的迷你条都走这里）。
///
/// ## 为什么路由要 `opaque: false`
///
/// 沉浸页支持「往下拖动收起」，拖的时候**必须能看见背后音乐页的迷你条** ——
/// 用户原话叫「拖动收起预览」。`MaterialPageRoute` 全屏不透明，
/// 拖下去背后是一片黑，那不叫预览。
///
/// ## 为什么转场是从下往上
///
/// 用户 2026-12-01 描述迷你条的点击动画「是从下往上」—— 保持这个方向。
void openImmersivePlayer(BuildContext context) {
  final player = context.read<MusicPlayerProvider>();
  if (player.currentTrack == null) return;
  Navigator.of(context).push(
    PageRouteBuilder<void>(
      opaque: false,
      // ⚠️ **不要**加 `barrierColor`（2026-12-01 用户反馈）。
      // 加了半透明黑遮罩之后，往下拖动时露出的那块是「深灰」，
      // 而背后音乐页是浅色 —— 一眼看出是两层皮，不"顺滑"。
      // 现在两层底色一样（沉浸页背景取 `Theme.scaffoldBackgroundColor`），
      // 拖动时看起来像同一张纸在缩放。
      barrierColor: Colors.transparent,
      transitionDuration: const Duration(milliseconds: 260),
      reverseTransitionDuration: const Duration(milliseconds: 220),
      pageBuilder: (_, __, ___) => const _ImmersivePlayerScreen(),
      transitionsBuilder: (_, anim, __, child) {
        final curved =
            CurvedAnimation(parent: anim, curve: Curves.easeOutCubic);
        return SlideTransition(
          position: Tween<Offset>(
            begin: const Offset(0, 1),
            end: Offset.zero,
          ).animate(curved),
          child: child,
        );
      },
    ),
  );
}


/// 单行文字：**放得下就不动，放不下才慢慢来回滚**（跑马灯）。
///
/// ## 为什么自己写（2026-12-01）
///
/// 用户 13:45：「音乐名称过长 app 音乐播放界面下面的音乐迷你条和通知栏和小组件
/// 会滚动展示」。而当时迷你条是 `overflow: ellipsis` —— **省略号，不滚**。
///
/// 引第三方 marquee 包要动依赖（他不愿意随便加包），所以自己写一个：
/// 用 `LayoutBuilder` 量一次宽度，只在**真的超出**时启动动画，短文本完全静止。
///
/// ## 动画节奏
///
/// 停 1.6s（让人看清开头）→ 匀速滚到尾部 → 停 1.2s → 回到开头 → 重复。
/// 循环是无缝的：每次跳回开头时续上，不会闪。
///
/// ⚠️ 宽度只在**文本或约束变化时**重量一次。每帧调 `TextPainter.layout()`
/// 在这台 2 核机器上是实打实的开销。
class _MarqueeText extends StatefulWidget {
  const _MarqueeText({
    required this.text,
    required this.style,
    this.frozen = false,
  });

  final String text;
  final TextStyle style;

  /// 冻结「滚不滚 / 省略号」的判定（2026-12-11）。
  ///
  /// 展开/收起动画期间 mini 条的可用宽度是被挤压过的失真值，拿它判断
  /// 「放不放得下」没有意义，`overflow` 在 0 附近抖时会在完整文字和省略号之间闪。
  /// 所以 frozen 为 true 时沿用冻结前最后一次正常测量的结果，不重新测量、不切换分支；
  /// frozen 从 true 变回 false 时强制重新测量（见 didUpdateWidget），不会一直用旧值。
  final bool frozen;

  @override
  State<_MarqueeText> createState() => _MarqueeTextState();
}

class _MarqueeTextState extends State<_MarqueeText>
    with SingleTickerProviderStateMixin {
  AnimationController? _ctrl;

  /// 文本实际宽度（没量过是 null）。
  double? _textWidth;

  /// 上一次量宽度时的约束宽度，变了要重量。
  double? _lastMaxWidth;

  /// 当前是否处于滚动态（用于滞后判定，见 build 里的说明）。
  bool _scrolling = false;

  /// 最后一次正常（非冻结）测量得到的 overflow，冻结期间滚动距离用它。
  double _lastOverflow = 0;

  @override
  void dispose() {
    _ctrl?.dispose();
    super.dispose();
  }

  @override
  void didUpdateWidget(covariant _MarqueeText old) {
    super.didUpdateWidget(old);
    if (old.text != widget.text || old.style != widget.style) {
      _textWidth = null; // 文本变了，下次 build 重量
      _stop();
    }
    // 解冻：动画结束、宽度回到真值，强制重新测量一次，避免一直沿用冻结前的结果。
    if (old.frozen && !widget.frozen) {
      _textWidth = null;
    }
  }

  void _stop() {
    _scrolling = false;
    _ctrl?.stop();
    _ctrl?.dispose();
    _ctrl = null;
  }

  /// 按需启动动画：滚动距离 = 文本宽 - 容器宽。
  void _ensureAnimation(double overflow) {
    final running = _ctrl != null;
    if (running) return;
    // 距离越长停得越久一点，读起来不至于太赶。
    final seconds = (overflow / 28).clamp(3.0, 12.0);
    final ctrl = AnimationController(
      vsync: this,
      // 三段：停顿 + 滚 + 停顿，用一个 0..1 的控制器统一算。
      duration: Duration(milliseconds: (seconds * 1000).round() + 2800),
    );
    _ctrl = ctrl;
    // 无限往返：每次到终点停一下再从头来，用 repeat 会闪，所以手写状态机。
    ctrl.addStatusListener((s) {
      if (s == AnimationStatus.completed && mounted) {
        ctrl.forward(from: 0);
      }
    });
    ctrl.forward(from: 0);
    // ⚠️ **这里绝对不能 setState**：本方法是从 `LayoutBuilder` 的 builder 里
    // 调过来的，还在 build 阶段 —— build 中 setState 会直接抛
    // "setState() called during build"（`flutter analyze` 查不出来）。
    //
    // 也不需要：`AnimatedBuilder` 自己监听 controller，下一帧就接上了；
    // 而本次 build 里 `final ctrl = _ctrl` 已经拿到刚建好的实例。
  }

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final maxW = constraints.maxWidth;
        if (maxW.isInfinite || maxW <= 0) {
          return Text(widget.text, style: widget.style, maxLines: 1);
        }

        // 冻结生效的前提是之前正常测量过；没测量过（例如动画中途换了歌）就照常测量。
        final frozen =
            widget.frozen && _textWidth != null && _lastMaxWidth != null;

        // 只在文本或宽度变了时重量。
        // （冻结期间跳过：此时 maxW 是动画里的失真值，见 [_MarqueeText.frozen]。）
        if (!frozen && (_textWidth == null || _lastMaxWidth != maxW)) {
          _lastMaxWidth = maxW;
          final tp = TextPainter(
            text: TextSpan(text: widget.text, style: widget.style),
            maxLines: 1,
            textDirection: Directionality.of(context),
            // ⚠️ 不带 textScaler 的话，系统字体放大时 TextPainter 量出来
            // 的宽度比实际渲染窄 → 误判"放得下"→ 永不滚动。
            textScaler: MediaQuery.textScalerOf(context),
          )..layout();
          _textWidth = tp.width;
        }

        final overflow = frozen ? _lastOverflow : (_textWidth ?? 0) - maxW;
        // 2026-12-11 曾在这里加过「滞后」：进入滚动要 overflow > 8、退出要 <= 0，
        // 本意是防飞行动画期间 maxW 每帧变化导致的来回翻转。
        // ⚠️ 2026-12-11 晚撤回：那次的真凶不在这一层 —— 闪的是**飞行副本**
        // （`_flyingElements` 里那个普通 Text），不是迷你条本体自己。
        // 飞行副本已改成「按宽端排一次版 + 等比缩放」，本循环里也不再判断。
        // 滞后留着只剩坏处：静态时宽度并不变化、本来就不会跳，却会让
        // 超出 0~8dp 的文字不滚动、被裁掉约 8dp。所以恢复成单一阈值。
        final shouldScroll = frozen ? _scrolling : overflow > 1;
        if (!frozen) _lastOverflow = overflow;
        if (!shouldScroll) {
          // 放得下（或处于滞后带内且原本就是静态）：静态文本（不滚，也不起动画）。
          _stop();
          final text = Text(
            widget.text,
            style: widget.style,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          );
          if (!frozen) return text;
          // 冻结时：Text 自己的省略号也会随实际宽度变，所以按冻结前的宽度排版，
          // 超出部分直接裁掉 —— 有没有省略号和冻结前完全一致。
          return UnconstrainedBox(
            constrainedAxis: Axis.vertical,
            alignment: Alignment.centerLeft,
            clipBehavior: Clip.hardEdge,
            child: SizedBox(width: _lastMaxWidth, child: text),
          );
        }

        _scrolling = true;
        _ensureAnimation(overflow);
        final ctrl = _ctrl;
        if (ctrl == null) {
          return Text(widget.text, style: widget.style, maxLines: 1);
        }

        return ClipRect(
          child: AnimatedBuilder(
            animation: ctrl,
            builder: (context, child) {
              // 时间轴：0..0.18 停 → 0.18..0.82 滚 → 0.82..1 停
              final t = ctrl.value;
              double progress;
              if (t < 0.18) {
                progress = 0;
              } else if (t > 0.82) {
                progress = 1;
              } else {
                progress = (t - 0.18) / 0.64;
              }
              final dx = -overflow * progress;
              return Transform.translate(
                offset: Offset(dx, 0),
                child: child,
              );
            },
            child: Align(
              alignment: Alignment.centerLeft,
              child: Text(
                widget.text,
                style: widget.style,
                maxLines: 1,
                softWrap: false,
              ),
            ),
          ),
        );
      },
    );
  }
}


/// 迷你条的上滑手势区：**跟手**把迷你条往上推，松手按阈值决定展开还是弹回。
///
/// 为什么不直接把 `_MiniPlayer` 改成 StatefulWidget：它被三处地方用，
/// 改成 Stateful 要动构造签名和所有调用点。这里只隔离手势这一小块，
/// 外层布局一行都不用改。
///
/// ## 判定
///
/// 「拖过 24dp」**或**「向上甩速 > 300」就展开 —— 和沉浸页下滑收起的
/// 判定风格保持一致（位移 + 甩速双条件），只是方向相反。
/// 迷你条上的拖拽区：把手指位移**直接换算成整页的展开进度**。
///
/// ## 2026-12-02 改了一次性质
///
/// 之前这里只跟手挪 72dp，松手才 push 沉浸页 —— 用户的原话是
/// 「迷你条只能拖这么多」，他要的是**拖着走、整页跟着升起来**。
///
/// 所以现在它不再自己记偏移、也不再限位：
/// - 拖动中把**增量**交给外层（onDragDelta，正数=向上、单位是"屏高的几分之一"），
///   外层累加到 0→1 的进度上。用增量而不是绝对值，是因为拖到一半松手再拖时，
///   绝对值会让进度跳回去。
/// - 松手把甩速交出去（onDragSettle），由外层决定补满还是退回。
class _MiniPlayerDragArea extends StatefulWidget {
  const _MiniPlayerDragArea({
    required this.child,
    this.onOpen,
    this.onDragDelta,
    this.onDragSettle,
  });

  final Widget child;

  /// 点一下展开。为空表示当前没有歌，手势不响应。
  final VoidCallback? onOpen;

  /// 拖动中：增量进度（正数向上，1.0 = 一整屏高）。
  final ValueChanged<double>? onDragDelta;

  /// 松手：甩速（负数=向上甩）。
  final ValueChanged<double>? onDragSettle;

  @override
  State<_MiniPlayerDragArea> createState() => _MiniPlayerDragAreaState();
}

class _MiniPlayerDragAreaState extends State<_MiniPlayerDragArea> {
  /// 本次拖拽是否由 App 接管。起点落在系统手势区时为 false，整次拖拽都不响应。
  bool _active = false;

  /// 本次拖拽是否已经把增量交给过外层（没交过就不必 settle）。
  bool _moved = false;

  /// 本次拖拽累计交给外层的增量，被系统抢走时原样撤回。
  double _accum = 0;

  @override
  Widget build(BuildContext context) {
    final mq = MediaQuery.of(context);
    final screenH = mq.size.height;
    // 2026-12-11：系统手势与 App 手势的边界。
    // 屏幕最底部 systemGestureInsets.bottom（手势导航的上滑多任务区）归系统；
    // 三键导航时该值为 0，再用 viewPadding.bottom 兜底，留出导航栏高度。
    // 起点在此线以下的拖拽一律放给系统，起点在迷你条本体上（此线以上）照常跟手展开。
    final systemEdge = screenH -
        (mq.systemGestureInsets.bottom > mq.viewPadding.bottom
            ? mq.systemGestureInsets.bottom
            : mq.viewPadding.bottom);
    return GestureDetector(
      // ⚠️ 必须 opaque：Row 里图标之间的空白 hit test 打不穿，
      // 从那儿开始上滑就收不到事件（这正是 2026-12-01 之前"上滑没反应"的根因）。
      behavior: HitTestBehavior.opaque,
      onVerticalDragStart: (d) {
        _active = d.globalPosition.dy < systemEdge;
        _moved = false;
        _accum = 0;
      },
      onVerticalDragUpdate: (d) {
        if (!_active) return;
        final cb = widget.onDragDelta;
        if (cb == null) return;
        _moved = true;
        final v = -d.delta.dy / screenH;
        _accum += v;
        cb(v);
      },
      onVerticalDragEnd: (d) {
        if (_active && _moved) {
          widget.onDragSettle?.call(d.primaryVelocity ?? 0);
        }
        _active = false;
        _moved = false;
      },
      // 被取消 = 手势被系统（多任务/返回）抢走了。原来传 0，外层会按已累积进度
      // 判定，可能直接补满进沉浸页。
      // ⚠️ 不能靠传"向下甩速"来强制退回：外层 _settleSheet 是
      // `progress > 0.35 || velocity < -700`，甩速只能促成展开、压不住进度。
      // 所以先把本次交出去的增量原样撤回，进度回到拖拽前，再 settle(0) 必然退回。
      onVerticalDragCancel: () {
        if (_active && _moved) {
          widget.onDragDelta?.call(-_accum);
          widget.onDragSettle?.call(0);
        }
        _active = false;
        _moved = false;
        _accum = 0;
      },
      child: GestureDetector(
        onTap: widget.onOpen,
        child: widget.child,
      ),
    );
  }
}


/// 整屏歌词页（沉浸页单击进入）。
///
/// ## 为什么是独立一屏而不是底部弹面板
///
/// 用户 2026-12-02：「沉浸页单击进入第二屏歌词页，你可以参考一下网易云」。
/// 原来的 `_LyricsSheet` 是 `showModalBottomSheet`，占屏 72%，而且那几个
/// 导入/刷新/删除按钮对他没什么用 —— 这里是**只读**的看词页面。
///
/// ## 布局
///
/// 顶栏：收起箭头 + 歌名/歌手（两行，居中）。
/// 中间：整块歌词，当前行高亮、上下渐隐（复用 [LyricsView]，它按播放位置滚动）。
/// 底部：**不留控制条** —— 他要求「很多按钮功能我用不到，不用必须和他一样多」，
/// 而这时候音乐在沉浸页上已经能暂停/切歌，进歌词屏就是纯看词。
///
/// 2026-12-16 晚改成类网易云的新交互（他明确推翻旧的「点歌词就播放」）：
///   - **单击歌词 / 空白处** → 返回沉浸页，不再从那一句播放；
///   - 手动翻歌词后停在某处 → 暂停自动跟随，右侧出现「从此句播放」按钮，
///     点它才 seek 到那一句并播放；
///   - 翻动后 **3 秒无操作**自动回到当前播放进度并恢复跟随（他先说 3m，随即更正 3s）。
class _LyricsScreen extends StatelessWidget {
  const _LyricsScreen({this.onCollapse});

  /// 收起按钮要做的事 —— 和沉浸页的收起**同一个行为**（收掉整个播放浮层）。
  ///
  /// 用户 2026-12-02：「再次单击返回沉浸页，而不是现在的点击收起按钮或返回键
  /// 返回沉浸页，歌词页的收起按钮应该和沉浸页一样收起界面。」
  ///
  /// 所以两件事必须分开：
  ///   - 点屏幕空白处（`GestureDetector.onTap`）→ 只 `maybePop` 回沉浸页，
  ///     **保留浮层**，用户能继续看封面；
  ///   - 顶栏那颗 `⌄` → 先 pop 掉歌词路由，再调 `onCollapse` 把浮层收掉，
  ///     和沉浸页那颗按钮落到同一个结果（回到音乐页）。
  final VoidCallback? onCollapse;

  @override
  Widget build(BuildContext context) {
    final player = context.watch<MusicPlayerProvider>();
    final track = player.currentTrack;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final fg = isDark ? Colors.white : const Color(0xFF0F172A);
    final sub = isDark ? const Color(0xFF94A3B8) : const Color(0xFF64748B);

    return Scaffold(
      backgroundColor: isDark ? const Color(0xFF0B1220) : const Color(0xFFF8FAFC),
      body: SafeArea(
        child: GestureDetector(
          // 单击任意空白处或歌词行都回沉浸页（2026-12-16 晚）。
          // `behavior: opaque` 是必须的 —— 否则点在没有子控件覆盖的地方
          // （行与行之间的空隙）不触发，用户会觉得"点了没反应"。
          // `LyricsView` 2026-12-16 起**不再**给歌词行挂点击 seek，点击会原样冒泡到这里。
          behavior: HitTestBehavior.opaque,
          onTap: () => Navigator.of(context).maybePop(),
          child: Column(
          children: [
            // 顶栏
            Padding(
              padding: const EdgeInsets.fromLTRB(4, 4, 4, 8),
              child: Row(
                children: [
                  IconButton(
                    tooltip: '收起',
                    icon: const Icon(Icons.keyboard_arrow_down_rounded, size: 30),
                    color: fg,
                    onPressed: () {
                      // 先退出歌词这一层，再收掉底下的播放浮层。
                      // 顺序不能反：浮层收起是动画，叠在歌词路由底下看不见。
                      Navigator.of(context).maybePop();
                      onCollapse?.call();
                    },
                  ),
                  Expanded(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(
                          track?.title ?? '未在播放',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          textAlign: TextAlign.center,
                          style: TextStyle(
                            fontSize: 17,
                            fontWeight: FontWeight.w700,
                            color: fg,
                          ),
                        ),
                        const SizedBox(height: 2),
                        Text(
                          track == null
                              ? ''
                              : (track.artist.isEmpty
                                  ? '未知歌手'
                                  : track.artist),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          textAlign: TextAlign.center,
                          style: TextStyle(fontSize: 12, color: sub),
                        ),
                      ],
                    ),
                  ),
                  // 和左边箭头等宽的占位，保证标题真正居中
                  const SizedBox(width: 48),
                ],
              ),
            ),
            // 歌词
            Expanded(
              child: player.lyricsLoading
                  ? Center(
                      child: Text('正在读取歌词…',
                          style: TextStyle(fontSize: 13, color: sub)),
                    )
                  : LyricsView(
                      lyrics: player.lyrics,
                      position: player.position,
                      activeIndexOverride: player.nativeLyricIndex,
                      // 2026-12-16 晚：只有右侧「从此句播放」按钮才调它；
                      // 单击歌词行留给外层 GestureDetector → 返回沉浸页。
                      onSeek: (at) async {
                        await player.seek(at);
                        await player.play();
                      },
                      emptyPlaceholder: '暂时没有歌词请添加歌词文件',
                    ),
            ),
          ],
        ),
        ),
      ),
    );
  }
}
