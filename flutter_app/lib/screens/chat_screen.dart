import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:provider/provider.dart';
import '../models/agent_backend.dart';
import '../models/app_settings.dart';
import '../models/chat_message.dart';
import '../models/chat_session.dart';
import '../providers/chat_provider.dart';
import '../providers/settings_provider.dart';
import '../services/tts_service.dart';
import '../services/file_transfer_service.dart';
import '../services/storage_service.dart';
import '../widgets/music_mini_player.dart';
import '../widgets/chat_input_bar.dart';
import '../widgets/message_bubble.dart';
import 'log_console_screen.dart';
import 'session_management_screen.dart';
import 'settings_screen.dart';
import 'file_transfer_screen.dart';
import 'voice_call_screen.dart';

class ChatScreen extends StatefulWidget {
  const ChatScreen({super.key});

  @override
  State<ChatScreen> createState() => _ChatScreenState();
}

class _ChatScreenState extends State<ChatScreen> {
  final ScrollController _scrollController = ScrollController();

  /// 指向「最后一条用户消息」的锚点。
  ///
  /// 发消息后滚到这里（**顶部对齐**），而不是滚到列表最底 ——
  /// 否则用户自己那条会被 AI 的长回复顶出屏幕，读回复前得先往上滑一下。
  /// 这是 Gemini 的做法：用户消息钉在顶上，回答从下面长出来。
  final GlobalKey _lastUserMsgKey = GlobalKey();

  /// 首屏进来有没有做过「初始滚到底」。只做一次，之后由用户自己的滚动决定位置。
  ///
  /// ⚠️ 用户 2026-11-16 反馈「启动应用停在中间，不是最上也不是最下」。两层原因：
  ///   1. 走的是 `_scrollToBottom(animate:true)`，被 `distFromBottom > 30` 那个
  ///      「别抢用户正在翻历史」的守卫挡住了 —— 启动时 offset=0、离底很远，误判成用户在上翻；
  ///   2. 就算滚了也只滚到当时的 `maxScrollExtent`：列表懒加载，首帧算出来的高度偏小，
  ///      数据排完实际更高，于是停在中间。
  /// 所以要 force + 补一次延后校正。
  bool _didInitialScroll = false;
  int _lastMessageCount = 0;
  String? _lastSessionId;
  bool _userScrolledUp = false;
  bool _isUserInteracting = false;
  /// 程序化跳底/校正期间为 true：滚动监听不要把它误判成「用户上滑」再 setState。
  bool _isProgrammaticScroll = false;

  /// QQ 式消息分页：进入会话先只渲染最近这么多条消息，滑到顶后继续下拉
  /// （或点顶部提示）再按页把更早的历史放进渲染窗口。
  ///
  /// 为什么不直接渲染全部：DSH 会话动辄几百条消息、每条还带很长的过程时间线，
  /// 一次性全塞进 ListView 会在切会话 / 新建会话时掉帧。只改渲染窗口，
  /// `ChatProvider._messages` 仍是完整列表，同步、搜索、重试等逻辑都不受影响。
  static const int _messagePageSize = 30;
  static const double _loadMorePullThreshold = 48;
  int _visibleMessageCount = 0;
  double _topPullDistance = 0;
  bool _releaseToLoadOlder = false;

  /// 「贴底校正」这一轮的世代号。
  ///
  /// 每开一轮 `settle()` 就 +1；正在跑的那一轮发现世代号变了就**自己退出**。
  /// 为什么需要：以前校正循环只有「首屏」会跑一次（`_didInitialScroll` 是个一次性闸）。
  /// 换会话时只 `jumpTo(maxScrollExtent)` 一次，而那一刻列表还是懒加载的估算高度、
  /// 图片也还在占位 —— 跳完实际又长高了，于是**有时到底、有时差一点**，
  /// 这正是用户说的「切换会话有时候不在最底部」。
  int _settleGeneration = 0;

  /// 打开「选择模型」底部面板 / 会话抽屉之前，输入焦点在哪个节点上（null = 当时键盘没开）。
  ///
  /// 为什么需要：这两个入口都会让 Flutter 把焦点挪走（抽屉抢焦点、bottom sheet 是新 route），
  /// 于是**软键盘被收起来**；用户只是一个顺手改档位 / 翻一下会话列表，回来还得再点一次
  /// 输入框才能接着打字。这里按打开前的真实状态恢复：原本开着就还给原来那个输入框，
  /// 原本没开就什么都不做 —— 绝不擅自改变用户的状态。
  ///
  /// 和 `agent_quick_bar.dart` 的 `_imeNodeBeforeMenu` 是同一套做法（那边管下拉菜单，
  /// 这边管抽屉和底部面板）。
  FocusNode? _imeNodeBeforePanel;
  ChatSession? _pendingSessionSelection;

  /// 侧边栏最上面的「文件互传」：它就是一个普通聊天会话的入口，
  /// 只是当前页面由 FileTransferScreen 提供聊天内容，不向任何模型发消息。
  bool _fileTransferMode = false;

  // 2026-12-23 侧边栏（抽屉）：普通对话区 + DSH 会话区（按工作区）各自可折叠；DSH 区还有归档筛选。
  bool _ordinaryCollapsed = false;
  bool _dshCollapsed = false;
  final Set<String> _collapsedDshWorkspaces = <String>{};
  /// 0 = 隐藏已归档（默认）；1 = 全部对话（显示已归档）；2 = 仅显示已归档。
  int _dshArchiveFilter = 0;

  /// 记下当前输入法状态（键盘开着记节点，没开记 null）
  void _rememberImeState() {
    final focus = FocusManager.instance.primaryFocus;
    // 只认真正的输入框（TextField 自己的 FocusNode）。FocusScopeNode 是「焦点作用域」
    // 本身拿着焦点 —— 它不代表有输入框在用键盘，记下它再 requestFocus 只会把焦点乱搬
    // （比如从设置页返回后，记到的就是 Navigator 的 FocusScopeNode）。
    final isInput = focus != null &&
        focus is! FocusScopeNode &&
        focus != FocusManager.instance.rootScope &&
        focus.hasFocus;
    _imeNodeBeforePanel = isInput ? focus : null;
  }

  /// 面板/抽屉关掉之后按原状态恢复焦点。
  ///
  /// 用 `addPostFrameCallback` 等一帧：面板路由关闭时 Flutter 自己也会做一轮焦点回收，
  /// 抢在它前面恢复会被覆盖掉。
  ///
  /// ⚠️ 但**只有在人还留在聊天页时才恢复**（这是 bug #53 的根因）：
  /// 抽屉里的「系统设置 / 会话管理」是**边关抽屉边导航**的，抽屉关闭时
  /// `onDrawerChanged(false)` 照样会走到这里。那一刻设置页已经压在聊天页上面，
  /// `requestFocus` 不会立刻生效，却会把聊天输入框登记成聊天页路由的「当前焦点子节点」；
  /// 等设置页 pop 回来，Flutter 按这份记录把焦点还给输入框 → 输入法自己弹出来
  /// （用户实测：进设置页返回后点侧边栏，键盘跟着起）。
  void _restoreImeState() {
    final node = _imeNodeBeforePanel;
    // 一次性消费：不管这次恢不恢复，都不要把节点留到下一次（它可能已经销毁）
    _imeNodeBeforePanel = null;
    if (node == null) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || node.context == null) return;
      // 已经导航去别的页面了（见上面的 ⚠️）：绝不在聊天页背后抢焦点
      if (!(ModalRoute.of(context)?.isCurrent ?? true)) return;
      if (!node.hasFocus) node.requestFocus();
    });
  }

  @override
  void initState() {
    super.initState();
    _scrollController.addListener(_onScroll);
  }

  void _onScroll() {
    if (_isProgrammaticScroll) return;
    if (!_scrollController.hasClients) return;
    final maxScroll = _scrollController.position.maxScrollExtent;
    final currentScroll = _scrollController.offset;
    final distFromBottom = maxScroll - currentScroll;
    // 若距离底部超过 30 像素，视为用户主动向上翻阅，暂停流式自动吸底
    if (distFromBottom > 30) {
      if (!_userScrolledUp) {
        setState(() {
          _userScrolledUp = true;
        });
      }
    } else if (distFromBottom <= 10) {
      if (_userScrolledUp) {
        setState(() {
          _userScrolledUp = false;
        });
      }
    }
  }

  @override
  void dispose() {
    _scrollController.removeListener(_onScroll);
    _scrollController.dispose();
    super.dispose();
  }

  /// 滚到「最后一条用户消息」的顶部（对齐 Gemini 的阅读位置）。
  ///
  /// ⚠️ 必须等一帧：消息刚加进列表时它还没被 build，`currentContext` 是 null。
  void _scrollToLastUserMessage() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final ctxKey = _lastUserMsgKey.currentContext;
      if (ctxKey == null || !mounted) return;
      Scrollable.ensureVisible(
        ctxKey,
        alignment: 0.0, // 0 = 顶到可视区顶部
        duration: const Duration(milliseconds: 280),
        curve: Curves.easeOut,
      );
    });
  }

  void _scrollToBottom({bool animate = true, bool force = false}) {
    // 🛡️ 核心防手势打断：
    // 1. 若用户手指正在触摸/拖拽屏幕(_isUserInteracting)，严禁调用 jumpTo/animateTo，否则会瞬间强行杀死手势！
    // 2. 若用户已向上滑动翻看历史(_userScrolledUp)，且非强制（如发新消息/换会话），保持视口静止自由翻阅！
    if (!force) {
      if (_isUserInteracting || _userScrolledUp) return;
      if (_scrollController.hasClients) {
        final distFromBottom = _scrollController.position.maxScrollExtent - _scrollController.offset;
        if (distFromBottom > 30) return;
      }
    }

    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!_scrollController.hasClients) return;
      // 帧回调内部二次校验，避免在回调延迟微秒内用户手指触碰而被强行打断
      if (!force && (_isUserInteracting || _userScrolledUp)) return;

      final maxScroll = _scrollController.position.maxScrollExtent;
      if (animate) {
        _scrollController.animateTo(
          maxScroll,
          duration: const Duration(milliseconds: 250),
          curve: Curves.easeOut,
        );
      } else {
        // jumpTo 会同步触发滚动监听：期间用标记屏蔽 _onScroll 的 setState，
        // 避免换会话校正时一秒内反复重建整个聊天页。
        _isProgrammaticScroll = true;
        try {
          _scrollController.jumpTo(maxScroll);
        } finally {
          _isProgrammaticScroll = false;
        }
      }
    });
  }

  bool _isSameDay(DateTime a, DateTime b) =>
      a.year == b.year && a.month == b.month && a.day == b.day;

  /// 开一轮「跳到底 → 量差距 → 还差就再跳」，最多 8 次，间隔 140ms。
  ///
  /// 首屏和**换会话**都走它。以前只有首屏跑（`_didInitialScroll` 一次性闸），
  /// 换会话只跳一次 —— 那一下列表还是估算高度，图片也还在占位，所以
  /// 「有时候到底、有时候不在最底部」。现在换会话也校正。
  ///
  /// 三条约束：
  /// 1. **手指在屏上（`_isUserInteracting`）就停手**，绝不跟用户抢位置；
  /// 2. 每轮带一个世代号，新一轮开跑时旧的那轮自己退出 —— 否则连续换两次会话，
  ///    两条循环会同时往不同方向跳，最后停在哪取决于谁后跑；
  /// 3. 收尾时清掉 `_userScrolledUp` 那个假状态（程序化跳转会被误判成用户上翻）。
  void _startSettleLoop() {
    final int generation = ++_settleGeneration;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      void settle(int attempt) {
        // 被更新的一轮顶掉了 / 页面没了 → 静默退出
        if (!mounted || generation != _settleGeneration) return;
        if (attempt > 3) {
          // 收尾：确实已经在底部了，把假的上翻状态清掉
          if (_userScrolledUp) {
            setState(() => _userScrolledUp = false);
          }
          return;
        }
        if (_isUserInteracting) return;
        _scrollToBottom(animate: false, force: true);
        Future.delayed(const Duration(milliseconds: 140), () {
          if (!mounted || !_scrollController.hasClients) return;
          if (generation != _settleGeneration) return;
          if (_isUserInteracting) return;
          final dist =
              _scrollController.position.maxScrollExtent - _scrollController.offset;
          if (dist > 4) settle(attempt + 1);
        });
      }

      settle(0);
    });
  }

  /// 把更早的一页消息放进渲染窗口（QQ 式「到顶后再下拉加载」）。
  ///
  /// 加载后用 `maxScrollExtent` 的增量把视口钉回原来的第一条可见消息，
  /// 否则新插到顶部的历史会把当前阅读位置往下顶走。
  /// 由「松开手指」或点击顶部提示触发，不在拖拽过程中 `jumpTo`（会打断手势）。
  void _loadOlderMessages() {
    final chat = context.read<ChatProvider>();
    final total = chat.messages.length;
    if (_visibleMessageCount >= total) return;
    final position = _scrollController.hasClients ? _scrollController.position : null;
    final beforeMax = position?.maxScrollExtent;
    final beforePixels = position?.pixels;
    final next = _visibleMessageCount + _messagePageSize;
    setState(() {
      _visibleMessageCount = next > total ? total : next;
      _releaseToLoadOlder = false;
      _topPullDistance = 0;
    });
    if (beforeMax == null || beforePixels == null) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_scrollController.hasClients) return;
      final afterMax = _scrollController.position.maxScrollExtent;
      final delta = afterMax - beforeMax;
      if (delta <= 0) return;
      final target = (beforePixels + delta).clamp(
        _scrollController.position.minScrollExtent,
        _scrollController.position.maxScrollExtent,
      );
      _scrollController.jumpTo(target.toDouble());
    });
  }

  int _clampVisibleMessageCount(int count, int total) {
    if (count < 0) return 0;
    if (count > total) return total;
    return count;
  }

  /// 重命名会话弹窗。
  ///
  /// DSH 会话要等电脑端 DSH 确认改名；保存期间弹窗保持打开并显示 loading、
  /// 禁止重复提交/返回，成功后才关闭，失败留在弹窗里显示原因。这样快速重开
  /// 或重复点保存不会并发发请求，也不会让早先失败的回滚盖掉后一次成功的标题。
  void _showRenameSessionDialog(BuildContext context, ChatSession session) {
    final chat = context.read<ChatProvider>();
    final controller = TextEditingController(text: session.title);
    var saving = false;
    String? errorText;
    showDialog(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDialogState) {
          Future<void> submit() async {
            if (saving) return;
            final newTitle = controller.text.trim();
            if (newTitle.isEmpty) {
              setDialogState(() => errorText = '标题不能为空');
              return;
            }
            setDialogState(() {
              saving = true;
              errorText = null;
            });
            final error = await chat.renameSession(session.id, newTitle);
            if (!ctx.mounted) return;
            if (error == null) {
              Navigator.pop(ctx);
            } else {
              setDialogState(() {
                saving = false;
                errorText = error;
              });
            }
          }

          return PopScope(
            canPop: !saving,
            child: AlertDialog(
              title: const Row(
                children: [
                  Icon(Icons.edit_outlined, color: Color(0xFF0284C7), size: 22),
                  SizedBox(width: 8),
                  Text('重命名会话', style: TextStyle(fontSize: 17, fontWeight: FontWeight.bold)),
                ],
              ),
              content: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  TextField(
                    controller: controller,
                    autofocus: true,
                    enabled: !saving,
                    decoration: InputDecoration(
                      hintText: '请输入会话名称',
                      border: OutlineInputBorder(borderRadius: BorderRadius.circular(10)),
                      contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                    ),
                    onSubmitted: (_) {
                      if (!saving) submit();
                    },
                  ),
                  if (errorText != null) ...[
                    const SizedBox(height: 8),
                    Text(
                      '重命名失败：$errorText',
                      style: const TextStyle(color: Color(0xFFDC2626), fontSize: 12),
                    ),
                  ],
                ],
              ),
              actions: [
                TextButton(
                  onPressed: saving ? null : () => Navigator.pop(ctx),
                  child: const Text('取消'),
                ),
                FilledButton(
                  onPressed: saving
                      ? null
                      : () {
                          submit();
                        },
                  child: saving
                      ? const SizedBox(
                          width: 16,
                          height: 16,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : const Text('保存'),
                ),
              ],
            ),
          );
        },
      ),
    );
  }

  // ==================== 2026-12-23 侧边栏：普通对话区 + DSH 会话区（按工作区） ====================

  String _dshWorkspaceLabel(String? workspace) {
    final ws = (workspace ?? '').trim();
    if (ws.isEmpty) return '默认工作区';
    final parts = ws.split(RegExp(r'[\\/]+')).where((p) => p.isNotEmpty).toList();
    return parts.isNotEmpty ? parts.last : ws;
  }

  String _relativeTimeLabel(DateTime t) {
    final diff = DateTime.now().difference(t);
    if (diff.inMinutes < 1) return '刚刚';
    if (diff.inHours < 1) return '${diff.inMinutes}分钟';
    if (diff.inDays < 1) return '${diff.inHours}小时';
    return '${diff.inDays}天';
  }

  bool _dshVisibleByArchive(ChatSession s) {
    if (_dshArchiveFilter == 0) return !s.archived;
    if (_dshArchiveFilter == 2) return s.archived;
    return true;
  }

  void _selectSessionFromDrawer(BuildContext context, ChatSession session) {
    FocusManager.instance.primaryFocus?.unfocus();
    // 2026-12-30：切换会话不再自动弹出输入法 —— 抽屉打开时记下的输入框焦点不再恢复。
    _imeNodeBeforePanel = null;
    if (_fileTransferMode) setState(() => _fileTransferMode = false);
    _pendingSessionSelection = session;
    Navigator.pop(context);
  }

  void _selectFileTransferFromDrawer(BuildContext context) {
    FocusManager.instance.primaryFocus?.unfocus();
    _imeNodeBeforePanel = null;
    _pendingSessionSelection = null;
    setState(() => _fileTransferMode = true);
    Navigator.pop(context);
  }

  Widget _drawerSectionHeader({
    required BuildContext context,
    required IconData icon,
    required String title,
    required int count,
    required bool collapsed,
    required VoidCallback onToggle,
    List<Widget> trailing = const [],
  }) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final muted = isDark ? const Color(0xFF94A3B8) : const Color(0xFF64748B);
    return InkWell(
      onTap: onToggle,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(8, 8, 4, 2),
        child: Row(
          children: [
            Icon(collapsed ? Icons.chevron_right : Icons.expand_more, size: 20, color: muted),
            Icon(icon, size: 17, color: muted),
            const SizedBox(width: 5),
            Expanded(
              child: Text(
                '$title · $count',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600, color: muted),
              ),
            ),
            ...trailing,
          ],
        ),
      ),
    );
  }

  Widget _drawerNewSessionButton(String tooltip, VoidCallback onTap) {
    return IconButton(
      icon: const Icon(Icons.add, size: 20),
      tooltip: tooltip,
      visualDensity: VisualDensity.compact,
      constraints: const BoxConstraints(minWidth: 34, minHeight: 34),
      padding: EdgeInsets.zero,
      onPressed: onTap,
    );
  }

  Widget _drawerSessionTile(BuildContext context, ChatProvider chat, ChatSession session, {bool indented = false}) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final isSelected = !_fileTransferMode && chat.currentSession?.id == session.id;
    final muted = isDark ? const Color(0xFF94A3B8) : const Color(0xFF64748B);
    return ListTile(
      dense: true,
      visualDensity: VisualDensity.compact,
      contentPadding: EdgeInsets.only(left: indented ? 38 : 18, right: 12, top: 0, bottom: 0),
      horizontalTitleGap: 6,
      minLeadingWidth: 0,
      selected: isSelected,
      selectedTileColor: isDark ? const Color(0xFF1E293B) : const Color(0xFFE0F2FE),
      title: Text(
        session.title,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: TextStyle(
          fontSize: 14,
          color: session.archived ? muted : null,
          fontWeight: isSelected ? FontWeight.bold : FontWeight.normal,
        ),
      ),
      trailing: Text(
        _relativeTimeLabel(session.updatedAt),
        style: TextStyle(fontSize: 11, color: muted),
      ),
      onTap: () => _selectSessionFromDrawer(context, session),
            // 侧边栏消息仅支持长按重命名，严禁删除（DSH 会话的归档 / 取消归档在会话管理页里）
            onLongPress: AgentBackends.supports(session.id, (c) => c.rename)
                ? () => _showRenameSessionDialog(context, session)
                : null,
    );
  }

  /// 侧边栏最上面的「文件互传」：样式和操作跟普通会话条目一致（点一下选中并进入），
  /// 只是它没有模型后端，右侧时间取文件互传会话里最后一条消息的时间。
  Widget _drawerFileTransferTile(BuildContext context, ChatProvider chat) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final muted = isDark ? const Color(0xFF94A3B8) : const Color(0xFF64748B);
    final messages = StorageService.instance.getMessagesForSession(kFileTransferSessionId);
    final lastAt = messages.isEmpty ? null : messages.last.createdAt;
    return ListTile(
      dense: true,
      visualDensity: VisualDensity.compact,
      contentPadding: const EdgeInsets.only(left: 18, right: 12, top: 0, bottom: 0),
      horizontalTitleGap: 6,
      minLeadingWidth: 0,
      selected: _fileTransferMode,
      selectedTileColor: isDark ? const Color(0xFF1E293B) : const Color(0xFFE0F2FE),
      title: Text(
        '文件互传',
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: TextStyle(
          fontSize: 14,
          fontWeight: _fileTransferMode ? FontWeight.bold : FontWeight.normal,
        ),
      ),
      trailing: lastAt == null
          ? null
          : Text(
              _relativeTimeLabel(lastAt),
              style: TextStyle(fontSize: 11, color: muted),
            ),
      onTap: () => _selectFileTransferFromDrawer(context),
    );
  }

  Widget _drawerEmptyHint(BuildContext context, String text) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    return Padding(
      padding: const EdgeInsets.fromLTRB(38, 4, 16, 8),
      child: Text(
        text,
        style: TextStyle(fontSize: 12, color: isDark ? const Color(0xFF64748B) : const Color(0xFF94A3B8)),
      ),
    );
  }

  void _handleDrawerChanged(bool isOpen) {
    // 打开时记下输入法状态，关闭时按原样还回去 —— 顺手翻一下会话列表再回来，
    // 键盘应该还在，不用重新点输入框（以前这里无条件 unfocus，等于每次都踢掉键盘）。
    if (isOpen) {
      _rememberImeState();
    } else {
      _restoreImeState();
      final pending = _pendingSessionSelection;
      _pendingSessionSelection = null;
      if (pending != null) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) context.read<ChatProvider>().selectSession(pending);
        });
      }
    }
  }

  Widget _buildDrawer(BuildContext context, ChatProvider chat) {
    return Drawer(
      child: SafeArea(
        child: Column(
          children: [
            Padding(
              padding: const EdgeInsets.all(16),
              child: Row(
                children: [
                  const Icon(Icons.chat_bubble_outline, color: Color(0xFF0284C7)),
                  const SizedBox(width: 12),
                  const Text(
                    '历史对话',
                    style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold),
                  ),
                  const Spacer(),
                ],
              ),
            ),
            const Divider(height: 1),
            Expanded(
              // 用 Builder 把抽屉内容的构建推迟到抽屉真正打开时：
              // DrawerController 关闭时不会 build child，但以前 `_buildSessionDrawerList`
              // 在 ChatScreen.build 里就被直接调用了 —— 每次流式刷新 / 切会话都要把
              // 全部会话分组排序并 new 出上百个 ListTile，白白卡主线程。
              child: Builder(
                builder: (drawerContext) => _buildSessionDrawerList(drawerContext, chat),
              ),
            ),
            const Divider(height: 1),
            ListTile(
              // 气泡类图标（会话）。刻意不用 `chat_bubble_outline` —— 那正是本抽屉
              // 顶部「历史对话」用的图标，同一个抽屉里出现两个一样的不合适；
              // 也不用原来的 `tune_outlined`（滑块），它和下面的「系统设置」齿轮观感太像，
              // 用户反馈过"都用设置图标，有点误导"。
              leading: const Icon(Icons.forum_outlined, size: 20),
              title: const Text('会话管理与备份', style: TextStyle(fontSize: 13)),
              trailing: const Icon(Icons.chevron_right, size: 18),
              onTap: () async {
                FocusManager.instance.primaryFocus?.unfocus();
                Navigator.pop(context);
                await Navigator.push(
                  context,
                  MaterialPageRoute(builder: (_) => const SessionManagementScreen()),
                );
                FocusManager.instance.primaryFocus?.unfocus();
              },
            ),
            ListTile(
              leading: const Icon(Icons.settings_outlined, size: 20),
              title: const Text('系统设置', style: TextStyle(fontSize: 13)),
              trailing: const Icon(Icons.chevron_right, size: 18),
              onTap: () async {
                FocusManager.instance.primaryFocus?.unfocus();
                Navigator.pop(context);
                await Navigator.push(
                  context,
                  MaterialPageRoute(builder: (_) => const SettingsScreen()),
                );
                FocusManager.instance.primaryFocus?.unfocus();
              },
            ),
          ],
        ),
      ),
    );
  }

  Future<void> _refreshFileTransfer(SettingsProvider settingsProvider) async {
    final userId = settingsProvider.settings.loginAccount.trim();
    final sessionId = settingsProvider.settings.clientSessionId.trim();
    if (userId.isNotEmpty) {
      try {
        await FileTransferService.instance.refreshList(
          userId: userId,
          clientSessionId: sessionId,
        );
      } catch (_) {
        // 刷新失败不阻断页面；FileTransferScreen 自己的定时轮询会继续重试。
      }
    }
    FileTransferService.instance.notifyLocalChanged();
  }

  /// 「文件互传」作为普通会话选中时的页面：和普通聊天页共用抽屉/标题栏，
  /// 内容由文件互传自己的聊天视图提供，不向任何模型发消息。
  Widget _buildFileTransferScaffold(BuildContext context, ChatProvider chat) {
    final isWindowsDesktop =
        Theme.of(context).platform == TargetPlatform.windows;
    final canPop = Navigator.canPop(context);
    final settingsProvider = context.read<SettingsProvider>();
    return Scaffold(
      onDrawerChanged: _handleDrawerChanged,
      appBar: AppBar(
        leading: isWindowsDesktop && canPop ? const BackButton() : null,
        title: const Text(
          '文件互传',
          style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold),
        ),
        actions: [
          if (isWindowsDesktop)
            Builder(
              builder: (ctx) => IconButton(
                icon: const Icon(Icons.menu),
                tooltip: '会话列表',
                onPressed: () => Scaffold.of(ctx).openDrawer(),
              ),
            ),
          IconButton(
            tooltip: '刷新',
            icon: const Icon(Icons.refresh),
            onPressed: () => unawaited(_refreshFileTransfer(settingsProvider)),
          ),
        ],
      ),
      drawer: _buildDrawer(context, chat),
      body: const FileTransferScreen(embedded: true),
    );
  }

  Widget _buildSessionDrawerList(BuildContext context, ChatProvider chat) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final muted = isDark ? const Color(0xFF94A3B8) : const Color(0xFF64748B);

    final ordinary = chat.sessions.where((s) => !AgentBackends.isAgentSession(s.id)).toList()
      ..sort((a, b) => b.updatedAt.compareTo(a.updatedAt));
    final dshAll = chat.sessions.where((s) => AgentBackends.isAgentSession(s.id)).toList();
    final dshShown = dshAll.where(_dshVisibleByArchive).toList();
    final groups = <String, List<ChatSession>>{};
    for (final s in dshShown) {
      groups.putIfAbsent((s.workspace ?? '').trim(), () => []).add(s);
    }
    for (final list in groups.values) {
      list.sort((a, b) => b.updatedAt.compareTo(a.updatedAt));
    }
    final wsKeys = groups.keys.toList()
      ..sort((a, b) {
        final ta = groups[a]!.first.updatedAt;
        final tb = groups[b]!.first.updatedAt;
        return tb.compareTo(ta);
      });

    // 懒构建：抽屉里的会话可能上百条，只把当前视口内的条目建成 Widget。
    // 以前这里把全部 ListTile 一次性 new 出来，抽屉打开 / 新建会话触发重建时
    // 会在主线程卡一下。
    final entries = <Widget Function()>[];

    // ---- 普通会话区 ----
    // 文件互传固定排在最上面：它就是一个普通聊天会话，只是不向模型发消息。
    entries.add(() => _drawerFileTransferTile(context, chat));
    entries.add(() => const Divider(height: 8, indent: 12, endIndent: 12));
    entries.add(() => _drawerSectionHeader(
          context: context,
          icon: Icons.chat_bubble_outline,
          title: '普通对话',
          count: ordinary.length,
          collapsed: _ordinaryCollapsed,
          onToggle: () => setState(() => _ordinaryCollapsed = !_ordinaryCollapsed),
          trailing: [
            _drawerNewSessionButton('新建会话', () {
              FocusManager.instance.primaryFocus?.unfocus();
              // 2026-12-30：新建会话后侧边栏保持打开、方便看到新条目；同时不再恢复输入法。
              _imeNodeBeforePanel = null;
              chat.createNewSession();
            }),
          ],
        ));
    if (!_ordinaryCollapsed) {
      if (ordinary.isEmpty) {
        entries.add(() => _drawerEmptyHint(context, '暂无普通对话'));
      } else {
        for (final s in ordinary) {
          entries.add(() => _drawerSessionTile(context, chat, s));
        }
      }
    }

    entries.add(() => const Divider(height: 16, indent: 12, endIndent: 12));

    // ---- DSH 会话区（直接同步电脑端 DSH；按工作区组，可折叠；带归档三态筛选） ----
    entries.add(() => _drawerSectionHeader(
          context: context,
          icon: Icons.folder_copy_outlined,
          title: 'DSH 会话',
          count: dshShown.length,
          collapsed: _dshCollapsed,
          onToggle: () => setState(() => _dshCollapsed = !_dshCollapsed),
          trailing: [
            PopupMenuButton<int>(
              tooltip: '筛选会话',
              initialValue: _dshArchiveFilter,
              padding: EdgeInsets.zero,
              icon: Icon(Icons.filter_list, size: 19, color: _dshArchiveFilter == 0 ? muted : const Color(0xFF0284C7)),
              onSelected: (v) => setState(() => _dshArchiveFilter = v),
              itemBuilder: (_) => [
                CheckedPopupMenuItem<int>(
                  value: 0,
                  checked: _dshArchiveFilter == 0,
                  child: const Text('隐藏已归档', style: TextStyle(fontSize: 13)),
                ),
                CheckedPopupMenuItem<int>(
                  value: 1,
                  checked: _dshArchiveFilter == 1,
                  child: const Text('全部对话（显示已归档）', style: TextStyle(fontSize: 13)),
                ),
                CheckedPopupMenuItem<int>(
                  value: 2,
                  checked: _dshArchiveFilter == 2,
                  child: const Text('仅显示已归档', style: TextStyle(fontSize: 13)),
                ),
              ],
            ),
          ],
        ));
    if (!_dshCollapsed) {
      if (dshAll.isEmpty) {
        entries.add(() => _drawerEmptyHint(context, '暂无同步过来的 DSH 会话'));
      } else if (wsKeys.isEmpty) {
        entries.add(() => _drawerEmptyHint(
              context,
              _dshArchiveFilter == 2 ? '没有已归档的 DSH 会话' : '没有未归档的 DSH 会话',
            ));
      } else {
        for (final wsKey in wsKeys) {
          final collapsedWs = _collapsedDshWorkspaces.contains(wsKey);
          entries.add(() => InkWell(
                onTap: () => setState(() {
                  if (collapsedWs) {
                    _collapsedDshWorkspaces.remove(wsKey);
                  } else {
                    _collapsedDshWorkspaces.add(wsKey);
                  }
                }),
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(20, 6, 6, 2),
                  child: Row(
                    children: [
                      Icon(collapsedWs ? Icons.chevron_right : Icons.expand_more, size: 18, color: muted),
                      const Icon(Icons.folder_outlined, size: 17, color: Color(0xFF0284C7)),
                      const SizedBox(width: 6),
                      Expanded(
                        child: Text(
                          _dshWorkspaceLabel(wsKey),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
                        ),
                      ),
                      _drawerNewSessionButton('在这个工作区新建会话', () async {
                        final messenger = ScaffoldMessenger.of(context);
                        FocusManager.instance.primaryFocus?.unfocus();
                        // 2026-12-30：不再自动收起侧边栏和恢复输入法；新会话直接出现在列表里。
                        _imeNodeBeforePanel = null;
                        final created = await chat.createDshSessionInWorkspace(wsKey);
                        if (created.session == null) {
                          messenger.showSnackBar(
                            SnackBar(content: Text('新建会话失败：${created.error ?? '未知原因'}')),
                          );
                        }
                      }),
                    ],
                  ),
                ),
              ));
          if (!collapsedWs) {
            for (final s in groups[wsKey]!) {
              entries.add(() => _drawerSessionTile(context, chat, s, indented: true));
            }
          }
        }
      }
    }
    entries.add(() => const SizedBox(height: 12));
    return ListView.builder(
      padding: EdgeInsets.zero,
      itemCount: entries.length,
      itemBuilder: (_, index) => entries[index](),
    );
  }

  void _showModelSelector(BuildContext context) {
    // 先记下输入法状态，选完按原样恢复（以前这里直接 unfocus，选个模型就把键盘踢掉）
    _rememberImeState();
    final settingsProvider = context.read<SettingsProvider>();
    final endpoints = settingsProvider.settings.apiEndpoints;

    showModalBottomSheet(
      context: context,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (ctx) {
        return SafeArea(
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: 16),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Padding(
                  padding: EdgeInsets.symmetric(horizontal: 20, vertical: 8),
                  child: Text(
                    '选择对话模型',
                    style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold),
                  ),
                ),
                if (endpoints.isEmpty)
                  const Padding(
                    padding: EdgeInsets.all(20),
                    child: Text('暂无可用模型，请在设置中添加 API 端点'),
                  )
                else
                  ...endpoints.map((ep) {
                    final isSelected = settingsProvider.activeEndpointId == ep.id;
                    return ListTile(
                      leading: Icon(
                        Icons.bolt,
                        color: isSelected ? const Color(0xFF0284C7) : null,
                      ),
                      title: Text(
                        ep.cardName,
                        style: TextStyle(
                          fontWeight: isSelected ? FontWeight.bold : FontWeight.normal,
                          color: isSelected ? const Color(0xFF0284C7) : null,
                        ),
                      ),
                      subtitle: Text(
                        '${ep.modelName} · ${ep.endpoint}',
                        style: const TextStyle(fontSize: 12),
                      ),
                      trailing: isSelected
                          ? const Icon(Icons.check, color: Color(0xFF0284C7))
                          : null,
                      onTap: () {
                        settingsProvider.selectEndpoint(ep);
                        Navigator.pop(ctx);
                      },
                    );
                  }),
              ],
            ),
          ),
        );
      },
    ).then((_) {
      // 面板关掉了：原来键盘开着就还给它，原来没开就什么都不做
      _restoreImeState();
    });
  }

  /// 消息为空时的占位：普通会话显示欢迎页；DSH 镜像会话区分
  /// 「正在从电脑端读取 / 读取失败可重试 / 确实没有消息」，不再把失败静默画成空白欢迎页。
  Widget _buildEmptyChatView(
    BuildContext context,
    ChatProvider chat,
    AppSettings settings,
    bool isDark,
  ) {
    final sid = chat.currentSession?.id;
    if (AgentBackends.isAgentSession(sid ?? '')) {
      final loading = chat.isDshHistoryLoading(sid);
      final error = chat.dshHistoryErrorFor(sid);
      final loaded = chat.isDshHistoryLoaded(sid);
      final muted = isDark ? const Color(0xFF94A3B8) : const Color(0xFF64748B);
      if (error != null && !loading) {
        return Center(
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 32),
            child: Column(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Icon(Icons.cloud_off_outlined, size: 42, color: muted),
                const SizedBox(height: 12),
                const Text('读取聊天记录失败', style: TextStyle(fontSize: 17, fontWeight: FontWeight.bold)),
                const SizedBox(height: 8),
                Text(
                  error,
                  textAlign: TextAlign.center,
                  style: TextStyle(fontSize: 13, color: muted, height: 1.4),
                ),
                const SizedBox(height: 16),
                OutlinedButton.icon(
                  onPressed: () => chat.retryCurrentDshMirrorHistory(),
                  icon: const Icon(Icons.refresh, size: 18),
                  label: const Text('重试'),
                ),
              ],
            ),
          ),
        );
      }
      if (loading) {
        return Center(
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              const SizedBox(
                width: 28,
                height: 28,
                child: CircularProgressIndicator(strokeWidth: 2.6),
              ),
              const SizedBox(height: 14),
              Text('正在从电脑端读取聊天记录…', style: TextStyle(fontSize: 14, color: muted)),
            ],
          ),
        );
      }
      if (!loaded) {
        // 例如另一条会话正在生成时，历史拉取会被暂缓；不能一直转圈假装在加载。
        return Center(
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 32),
            child: Column(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Icon(Icons.history_toggle_off, size: 40, color: muted),
                const SizedBox(height: 12),
                Text('暂时没有读取到聊天记录', style: TextStyle(fontSize: 15, color: muted)),
                const SizedBox(height: 6),
                Text(
                  '生成任务进行中或电脑端暂时忙碌时会先跳过，稍后会自动重试。',
                  textAlign: TextAlign.center,
                  style: TextStyle(fontSize: 12.5, color: muted, height: 1.4),
                ),
                const SizedBox(height: 14),
                OutlinedButton.icon(
                  onPressed: () => chat.retryCurrentDshMirrorHistory(),
                  icon: const Icon(Icons.refresh, size: 18),
                  label: const Text('重试'),
                ),
              ],
            ),
          ),
        );
      }
      return Center(
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Icon(Icons.chat_bubble_outline, size: 40, color: muted),
            const SizedBox(height: 12),
            Text('这条会话还没有消息', style: TextStyle(fontSize: 15, color: muted)),
          ],
        ),
      );
    }
    return Center(
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          Container(
            width: 64,
            height: 64,
            decoration: BoxDecoration(
              gradient: const LinearGradient(
                colors: [Color(0xFF0284C7), Color(0xFF2563EB)],
              ),
              borderRadius: BorderRadius.circular(20),
            ),
            child: const Icon(Icons.auto_awesome, color: Colors.white, size: 36),
          ),
          const SizedBox(height: 16),
          Text(
            '随时向 ${settings.aiName.isNotEmpty ? settings.aiName : 'AI'} 提问',
            style: const TextStyle(fontSize: 18, fontWeight: FontWeight.bold),
          ),
          const SizedBox(height: 8),
          Text(
            '原生 Flutter 驱动 · 支持超长思考链 · 毫秒级流式响应',
            style: TextStyle(
              color: isDark ? const Color(0xFF64748B) : const Color(0xFF94A3B8),
              fontSize: 13,
            ),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final chat = context.watch<ChatProvider>();
    final settingsProvider = context.watch<SettingsProvider>();
    final settings = settingsProvider.settings;
    final isDark = Theme.of(context).brightness == Brightness.dark;

    if (_fileTransferMode) {
      return _buildFileTransferScaffold(context, chat);
    }

    // 自动滚动监测：新消息到来、会话切换时滑到底部。
    //
    // ⚠️ **生成中不再吸底**（用户 2026-10-20 决定去掉）。
    //    理由：现在文字是"匀速流出 + 底部渐隐"，视觉上自己就在动；
    //    列表每 50ms 再跟着跳一下，等于两套动作叠在一起，反而打断阅读。
    //    用户可以自己往下滑看新内容，想看最新就点右下角那个「回到底部」按钮。
    //    （之前这里有个 `else if (chat.isGenerating) _scrollToBottom(animate: false);`
    //      —— 那是打字机时代留下来的，那时气泡高度是一跳一跳长上去的。）
    if (chat.messages.length != _lastMessageCount || chat.currentSession?.id != _lastSessionId) {
      final isSessionSwitched = chat.currentSession?.id != _lastSessionId;
      final previousCount = _lastMessageCount;
      final currentCount = chat.messages.length;
      _lastMessageCount = chat.messages.length;
      _lastSessionId = chat.currentSession?.id;
      if (isSessionSwitched) {
        // 换会话：重新从第一页开始渲染（QQ 式分页，不把几百条历史一次性塞进列表）。
        _visibleMessageCount = currentCount < _messagePageSize ? currentCount : _messagePageSize;
        _topPullDistance = 0;
        _releaseToLoadOlder = false;
      } else {
        // 同一会话里消息增删：保持当前渲染窗口的顶部不动，追加到末尾的新消息自动进入窗口。
        final delta = currentCount - previousCount;
        if ((previousCount == 0 && currentCount > 0) ||
            (delta >= _messagePageSize && _visibleMessageCount <= _messagePageSize)) {
          // 会话刚打开时本地还是空的，随后按需历史/同步一次性灌进来一大批：
          // 仍然只渲染最近一页，不能因为条数从 0 涨到 N 就把 N 条全塞进列表。
          _visibleMessageCount = currentCount < _messagePageSize ? currentCount : _messagePageSize;
        } else {
          _visibleMessageCount = _clampVisibleMessageCount(
            _visibleMessageCount + delta,
            currentCount,
          );
        }
      }
      // 会话切换或收到新消息时，重置用户上滑与手势交互状态并强制吸底。
      //
      // 但"消息条数变了"并不都是用户自己发的：云端迟到的回答、另一端同步过来的
      // 消息也会让条数变化 —— 以前一律 force:true，等于把正在往上翻历史的用户
      // 硬拽回底部（用户实测反馈："消息框位置不对"）。现在只有**本机正在生成**
      // （= 用户刚发了消息）或切换会话时才强制吸底，其余情况尊重用户当前位置。
      _userScrolledUp = false;
      _isUserInteracting = false;
      if (isSessionSwitched) {
        // 换会话 → 直接看最新的。
        // ⚠️ 不能只跳一次：换会话那一刻列表是懒加载的估算高度、图片还在占位，
        //    跳完实际又长高，于是有时到底、有时差一点（用户实测「切换会话有时候不在最底部」）。
        //    所以换会话也要走一遍「跳→量→再跳」的校正循环（`_startSettleLoop`）。
        _scrollToBottom(animate: false, force: true);
        _startSettleLoop();
      } else if (chat.isGenerating) {
        // 本机刚发了消息 → 把用户那条钉到顶部，回答往下长
        _scrollToLastUserMessage();
      } else {
        // 云端迟到的 / 另一端同步来的消息 → 尊重原有行为
        _scrollToBottom(animate: true);
      }
    }

    // 首屏：消息一到位就强制滚到底，然后**反复校正直到真的到底**。
    //
    // 为什么不能只跳一次：列表懒加载，`maxScrollExtent` 一开始是估算值（偏小），
    // 数据排完、图片量出高度之后实际更高 —— 跳一次就停在了「差一点点」的位置
    // （用户 2026-11-16 实测：「不是最低，但差的很少」，正是这个）。
    //
    // ⚠️ 2026-11-27 补两条（用户反馈「对话没有正常拉到底」）：
    //   ① 校正里**只认 `_isUserInteracting`（真的手指在屏上）**，不再看 `_userScrolledUp`。
    //      原因是校正过程本身是程序化跳转，跳完到下一次量差距之间只要 extent 又长了一点，
    //      距离就会 > 30px，被 ScrollUpdateNotification 判成「用户上翻」——
    //      于是校正自己把自己掐死，停在差一截的地方。而图片那边现在会提前占位
    //      （见 `MessageBubble._reserveSize`），撑开幅度的不确定性已经小很多。
    //   ② 收尾时把 `_userScrolledUp` 复位：这一轮结束的位置就是底部，
    //      不该留一个「用户在翻历史」的假状态挡住后续的自动吸底。
    if (!_didInitialScroll && chat.messages.isNotEmpty) {
      _didInitialScroll = true;
      _startSettleLoop();
    }

    // 当前渲染窗口（只渲染 messages 末尾的 _visibleMessageCount 条）。
    final totalMessageCount = chat.messages.length;
    if (totalMessageCount > 0 && _visibleMessageCount <= 0) {
      _visibleMessageCount = totalMessageCount < _messagePageSize ? totalMessageCount : _messagePageSize;
    }
    final windowStart = totalMessageCount > _visibleMessageCount
        ? totalMessageCount - _visibleMessageCount
        : 0;
    final hasOlderMessages = windowStart > 0;
    final historyHeaderCount = hasOlderMessages ? 1 : 0;
    final lastAssistantIndex = totalMessageCount == 0
        ? -1
        : chat.messages.lastIndexWhere((m) => m.role == MessageRole.assistant);
    final lastUserIndex = totalMessageCount == 0
        ? -1
        : chat.messages.lastIndexWhere((m) => m.role == MessageRole.user);

    final displayName = settings.aiName.isNotEmpty
        ? '${settings.aiName} (${settings.activeModelDisplayName})'
        : settings.activeModelDisplayName;

    // Windows 上**没有系统返回手势**（手机靠右滑/返回键）。而 Scaffold 带 drawer 时
    // Flutter 会把 AppBar 的 leading 自动换成菜单按钮 —— 桌面用户进来就出不去了。
    // 桌面端把 leading 让给返回键，抽屉入口挪到 actions 第一位。
    final isWindowsDesktop =
        Theme.of(context).platform == TargetPlatform.windows;
    final canPop = Navigator.canPop(context);

    return Scaffold(
      onDrawerChanged: _handleDrawerChanged,
      appBar: AppBar(
        // 桌面：显式给返回键（画一个「←」，点了回主界面）。
        // 手机保持 null → Flutter 继续用默认的抽屉按钮（手势返回也在）。
        leading: isWindowsDesktop && canPop ? const BackButton() : null,
        title: InkWell(
          onTap: () => _showModelSelector(context),
          borderRadius: BorderRadius.circular(8),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  displayName,
                  style: const TextStyle(fontSize: 16, fontWeight: FontWeight.bold),
                ),
                const SizedBox(width: 4),
                const Icon(Icons.keyboard_arrow_down, size: 20),
              ],
            ),
          ),
        ),
        actions: [
          // 桌面：抽屉（会话列表）入口从 leading 挪到这里，否则它被返回键顶掉后
          // 桌面上就没有任何地方能打开会话列表了。
          if (isWindowsDesktop)
            Builder(
              builder: (ctx) => IconButton(
                icon: const Icon(Icons.menu),
                tooltip: '会话列表',
                onPressed: () => Scaffold.of(ctx).openDrawer(),
              ),
            ),
          IconButton(
            icon: Icon(
              settings.autoSpeakResponse ? Icons.volume_up : Icons.volume_off_outlined,
              color: settings.autoSpeakResponse ? const Color(0xFF0284C7) : null,
            ),
            tooltip: settings.autoSpeakResponse ? '自动朗读：已开启 (点击关闭/打断)' : '自动朗读：已关闭 (点击开启)',
            onPressed: () {
              if (settings.autoSpeakResponse) {
                // 处于开启状态或朗读中，点击关闭并立即中断当前朗读
                TtsService.instance.stop();
                settingsProvider.setAutoSpeakResponse(false);
              } else {
                // 处于关闭状态，点击开启
                settingsProvider.setAutoSpeakResponse(true);
              }
            },
          ),
          IconButton(
            icon: const Icon(Icons.phone_in_talk_outlined),
            tooltip: '实时语音通话',
            onPressed: () async {
              FocusManager.instance.primaryFocus?.unfocus();
              await Navigator.push(
                context,
                MaterialPageRoute(builder: (_) => const VoiceCallScreen()),
              );
              FocusManager.instance.primaryFocus?.unfocus();
            },
          ),
        ],
      ),
      drawer: _buildDrawer(context, chat),
      // 实装悬浮调试球 (根据设置项 showDebugFab 动态控制)
      floatingActionButton: settings.showDebugFab
          ? FloatingActionButton.small(
              heroTag: 'debug_console_fab',
              backgroundColor: const Color(0xFF0284C7).withOpacity(0.9),
              foregroundColor: Colors.white,
              tooltip: '打开检修控制台',
              onPressed: () async {
                FocusManager.instance.primaryFocus?.unfocus();
                await Navigator.push(
                  context,
                  MaterialPageRoute(builder: (_) => const LogConsoleScreen()),
                );
                FocusManager.instance.primaryFocus?.unfocus();
              },
              child: const Icon(Icons.bug_report, size: 20),
            )
          : null,
      body: GestureDetector(
        behavior: HitTestBehavior.translucent,
        onTap: () {
          FocusManager.instance.primaryFocus?.unfocus();
        },
        child: Stack(
          children: [
            // 自定义背景图片渲染（支持暗夜模式开关与透明度，使用缓存内存图节约解码开销）
            if (settings.customBackground.isNotEmpty &&
                (!isDark || settings.showBackgroundInDarkMode) &&
                settingsProvider.customBackgroundBytes != null) ...[
              Positioned.fill(
                child: Opacity(
                  opacity: (settings.backgroundOpacity / 100).clamp(0.0, 1.0),
                  child: Image.memory(
                    settingsProvider.customBackgroundBytes!,
                    fit: BoxFit.cover,
                    // 解码期间保持上一帧（与 AppAvatar 对齐）：背景铺满全屏，
                    // 默认行为会在重新解码时把整屏露成底色。
                    gaplessPlayback: true,
                  ),
                ),
              ),
            ],
            Column(
              children: [
                Expanded(
                  child: chat.messages.isEmpty
                      ? _buildEmptyChatView(context, chat, settings, isDark)
                      : NotificationListener<ScrollNotification>(
                          onNotification: (notification) {
                            if (notification is ScrollStartNotification) {
                              if (notification.dragDetails != null) {
                                _isUserInteracting = true;
                                _topPullDistance = 0;
                                if (_releaseToLoadOlder) {
                                  setState(() => _releaseToLoadOlder = false);
                                }
                              }
                            } else if (notification is UserScrollNotification) {
                              if (notification.direction != ScrollDirection.idle) {
                                _isUserInteracting = true;
                              }
                            } else if (notification is OverscrollNotification) {
                              // 手指在顶部继续往下拉：累计到位后先提示“松开加载”，
                              // 等松手（ScrollEnd）再真正加页，避免拖拽中途 jumpTo 打断手势。
                              if (hasOlderMessages &&
                                  notification.dragDetails != null &&
                                  notification.overscroll < 0 &&
                                  !_releaseToLoadOlder) {
                                _topPullDistance += -notification.overscroll;
                                if (_topPullDistance >= _loadMorePullThreshold) {
                                  setState(() => _releaseToLoadOlder = true);
                                }
                              }
                            } else if (notification is ScrollUpdateNotification) {
                              final metrics = notification.metrics;
                              // 2026-12-30：滚动位置→_userScrolledUp 只由 _onScroll 一处维护，
                              // 这里不再重复 setState（两套监听互相打架会把整页反复重建）。
                              // iOS 回弹把 pixels 拉成负数时同样按阈值提示，
                              // 松手后加载（Android 的 clamping 走上面的 OverscrollNotification）。
                              if (hasOlderMessages &&
                                  notification.dragDetails != null &&
                                  metrics.pixels < -_loadMorePullThreshold &&
                                  !_releaseToLoadOlder) {
                                setState(() => _releaseToLoadOlder = true);
                              }
                            } else if (notification is ScrollEndNotification) {
                              _isUserInteracting = false;
                              final shouldLoadOlder = _releaseToLoadOlder;
                              _releaseToLoadOlder = false;
                              _topPullDistance = 0;
                              if (shouldLoadOlder) {
                                _loadOlderMessages();
                              }
                            }
                            return false;
                          },
                          child: Stack(
                            children: [
                              ListView.builder(
                                // 换会话换一个 ListView key：旧会话的 child element（含 GlobalKey 锚点）
                                // 不能带进新会话的列表里复用 —— 那正是切会话后整片空白的根因之一。
                                key: ValueKey('chat_messages_${chat.currentSession?.id ?? ''}'),
                                controller: _scrollController,
                                padding: const EdgeInsets.symmetric(vertical: 12),
                                cacheExtent: 600,
                                addRepaintBoundaries: true,
                                itemCount: totalMessageCount - windowStart + historyHeaderCount,
                                findChildIndexCallback: (key) {
                                  // 最后一条用户消息挂的是 GlobalKey 锚点，不在 ValueKey 分支里；
                                  // 加载更早一页后它的下标也会后移，同样要告诉 Sliver 新位置。
                                  if (identical(key, _lastUserMsgKey)) {
                                    if (lastUserIndex < 0 || lastUserIndex < windowStart) return null;
                                    return lastUserIndex - windowStart + historyHeaderCount;
                                  }
                                  if (key is! ValueKey) return null;
                                  final messageId = key.value;
                                  if (messageId is! String) return null;
                                  // 只在当前渲染窗口里找：窗口外的旧消息本来就不该有 child，
                                  // 找不到就返回 null，也省得每次从头扫完整段历史。
                                  var idx = -1;
                                  for (var i = windowStart; i < chat.messages.length; i++) {
                                    if (chat.messages[i].id == messageId) {
                                      idx = i;
                                      break;
                                    }
                                  }
                                  // ⚠️ 找不到必须返回 null（Flutter 的契约），
                                  // 以前直接返回 -1 会让 Sliver 子节点索引越界，
                                  // 跨会话切换后列表持续抛异常、整片消息区变空白。
                                  if (idx < 0) return null;
                                  return idx - windowStart + historyHeaderCount;
                                },
                                itemBuilder: (ctx, index) {
                                  if (hasOlderMessages && index == 0) {
                                    return _HistoryLoadHint(
                                      releaseToLoad: _releaseToLoadOlder,
                                      onTap: _loadOlderMessages,
                                    );
                                  }
                                  final msgIndex = windowStart + index - historyHeaderCount;
                                  final msg = chat.messages[msgIndex];
                                  // 「重新生成 / 重试」出不出，规则只在 ChatProvider 里一处：
                                  // 先按"是不是最后一轮"筛（每行不用都去算一遍），再问它。
                                  final isLatestAssistant =
                                      msg.role == MessageRole.assistant && msgIndex == lastAssistantIndex;
                                  final prev = msgIndex > 0 ? chat.messages[msgIndex - 1] : null;
                                  final bubble = MessageBubble(
                                    message: msg,
                                    canRegenerate: isLatestAssistant && chat.canRegenerateMessage(msg),
                                    // 同一发送者的连续消息收紧间距（微信/QQ 那种分组观感），
                                    // 换人时留出更明显的间隔
                                    groupedWithPrev: prev != null && prev.role == msg.role,
                                  );
                                  // 跨天时插一条居中日期分隔（微信/QQ 都有），长会话里定位快很多
                                  Widget row;
                                  if (prev != null && _isSameDay(prev.createdAt, msg.createdAt)) {
                                    row = bubble;
                                  } else {
                                    row = Column(
                                      crossAxisAlignment: CrossAxisAlignment.stretch,
                                      children: [
                                        _DateDivider(dateTime: msg.createdAt, isDark: isDark),
                                        bubble,
                                      ],
                                    );
                                  }
                                  row = KeyedSubtree(key: ValueKey(msg.id), child: row);
                                  // 最后一条用户消息挂锚点：发消息后滚到它顶部
                                  final isLastUser =
                                      msg.role == MessageRole.user && msgIndex == lastUserIndex;
                                  if (isLastUser) {
                                    return KeyedSubtree(
                                        key: _lastUserMsgKey, child: row);
                                  }
                                  return row;
                                },
                              ),
                              // 向上翻历史时给一个"回到最新"的入口：以前只能自己一路划回去
                              if (_userScrolledUp)
                                Positioned(
                                  right: 12,
                                  bottom: 10,
                                  child: Material(
                                    color: isDark ? const Color(0xFF1E293B) : Colors.white,
                                    elevation: 3,
                                    shape: const CircleBorder(),
                                    child: InkWell(
                                      customBorder: const CircleBorder(),
                                      onTap: () {
                                        _isUserInteracting = false;
                                        if (_userScrolledUp) {
                                          setState(() => _userScrolledUp = false);
                                        }
                                        _scrollToBottom(animate: true, force: true);
                                      },
                                      child: const Padding(
                                        padding: EdgeInsets.all(8),
                                        child: Icon(
                                          Icons.keyboard_double_arrow_down,
                                          size: 20,
                                          color: Color(0xFF0284C7),
                                        ),
                                      ),
                                    ),
                                  ),
                                ),
                            ],
                          ),
                        ),
                ),
                const MusicMiniPlayer(),
                ChatInputBar(
                  // ⚠️ 必须包 try/catch：`sendMessage` 会在"语音没转成文字"时抛 StateError
                  //    主动中止发送（那样才拦得住空 prompt 打到宿主）。这里负责把它翻成
                  //    用户看得懂的一句提示，否则异常只会进 console、界面上什么都不动。
                  onSend: (text, {attachments, dshImages}) async {
                    try {
                      await chat.sendMessage(
                        text,
                        attachments: attachments,
                        dshImages: dshImages,
                      );
                    } catch (e) {
                      if (!mounted) return;
                      final msg = e is StateError ? e.message : '发送失败：$e';
                      ScaffoldMessenger.of(context)
                        ..clearSnackBars()
                        ..showSnackBar(SnackBar(
                          content: Text(msg),
                          duration: const Duration(seconds: 6),
                        ));
                      rethrow;
                    }
                  },
                  onStop: () async {
                    final err = await chat.stopCurrentTurn();
                    if (err != null && mounted) {
                      ScaffoldMessenger.of(context)
                        ..clearSnackBars()
                        ..showSnackBar(SnackBar(
                          content: Text('终止失败：$err'),
                          duration: const Duration(seconds: 4),
                        ));
                    }
                  },
                  isGenerating: chat.isGenerating,
                  isMirrorRunning: chat.isAgentRunning,
                  // 生成中发送：输入栏弹出「插话 / 排队」选择后回调到这里
                  onInterject: (text, {attachments, dshImages}) async {
                    try {
                      await chat.interjectMessage(
                        text,
                        attachments: attachments,
                        dshImages: dshImages,
                      );
                    } catch (e) {
                      if (!mounted) return;
                      final msg = e is StateError ? e.message : '插话失败：$e';
                      ScaffoldMessenger.of(context)
                        ..clearSnackBars()
                        ..showSnackBar(SnackBar(
                          content: Text(msg),
                          duration: const Duration(seconds: 6),
                        ));
                      rethrow;
                    }
                  },
                  onEnqueue: (text, {attachments, dshImages}) => chat.enqueueMessage(
                    text,
                    attachments: attachments,
                    dshImages: dshImages,
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

/// 消息列表顶部的「加载更早消息」提示（QQ 式分页）。
///
/// 列表只渲染最近一页；滑到顶部后继续下拉、松手才会加载上一页。
/// 桌面端没法手指下拉，所以这里同时可点击。
class _HistoryLoadHint extends StatelessWidget {
  const _HistoryLoadHint({required this.releaseToLoad, required this.onTap});

  final bool releaseToLoad;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final color = releaseToLoad
        ? const Color(0xFF0284C7)
        : (isDark ? const Color(0xFF94A3B8) : const Color(0xFF64748B));
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Center(
        child: InkWell(
          borderRadius: BorderRadius.circular(16),
          onTap: onTap,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(Icons.keyboard_arrow_down, size: 16, color: color),
                const SizedBox(width: 4),
                Text(
                  releaseToLoad ? '松开加载更早的消息' : '下拉或点击加载更早的消息',
                  style: TextStyle(fontSize: 12, color: color),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// 跨天时的居中日期分隔条（今天 / 昨天 / 6月12日 / 2025年6月12日）。
///
/// 微信、QQ 以及各家大模型 App 都有这条：长会话里一眼能看出"这是哪天的对话"，
/// 比以前只靠每条消息下方的时刻去推算要直观得多。
class _DateDivider extends StatelessWidget {
  const _DateDivider({required this.dateTime, required this.isDark});

  final DateTime dateTime;
  final bool isDark;

  String get _label {
    final now = DateTime.now();
    final today = DateTime(now.year, now.month, now.day);
    final day = DateTime(dateTime.year, dateTime.month, dateTime.day);
    final diff = today.difference(day).inDays;
    if (diff == 0) return '今天';
    if (diff == 1) return '昨天';
    if (diff == 2) return '前天';
    if (dateTime.year == now.year) return '${dateTime.month}月${dateTime.day}日';
    return '${dateTime.year}年${dateTime.month}月${dateTime.day}日';
  }

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(top: 6, bottom: 2),
      child: Center(
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 3),
          decoration: BoxDecoration(
            color: isDark ? const Color(0xFF1E293B) : const Color(0xFFE2E8F0),
            borderRadius: BorderRadius.circular(20),
          ),
          child: Text(
            _label,
            style: TextStyle(
              fontSize: 11,
              fontWeight: FontWeight.w500,
              color: isDark ? const Color(0xFF94A3B8) : const Color(0xFF64748B),
            ),
          ),
        ),
      ),
    );
  }
}
