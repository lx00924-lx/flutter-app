import 'dart:async';

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../models/agent_backend.dart';
import '../providers/chat_provider.dart';
import '../providers/settings_provider.dart';
import '../services/sync_service.dart';

/// 「Agent 快捷栏」：2026-12-30 起聊天页使用 compact 模式，只把「模型 / 思考深度 / 权限」
/// 三个下拉放进输入框内部底部；完整模式保留原布局但不再在聊天页渲染。
///
/// 只在 Agent 模式打开时显示。完整模式保留四个选项：
///   工作区 / 目标会话 / 思考深度 / 执行权限；聊天页用的 compact 模式只保留后三个。
/// 关闭 Agent 模式后整条自动隐藏（由调用方判断，见 chat_input_bar）。
///
/// 工作区与会话列表与「设置 → 本地 Agent 宿主」共用 `SettingsProvider` 里的
/// 同一份缓存：都是电脑端宿主的真实目录，取不到就显示"暂无"，不编假选项。
class AgentQuickBar extends StatefulWidget {
  const AgentQuickBar({super.key, this.compact = false});

  /// 2026-12-30：紧凑模式只保留「模型 / 思考深度 / 权限」三个下拉，
  /// 塞进聊天输入框底部；工作区/会话/新建会话已在侧边栏有入口，不再重复占一行。
  final bool compact;

  @override
  State<AgentQuickBar> createState() => _AgentQuickBarState();
}

class _AgentQuickBarState extends State<AgentQuickBar> {
  bool _isCreatingSession = false;
  bool _requestedCatalog = false;

  /// 打开下拉菜单前，输入焦点在哪个节点上（null = 当时输入法没开）。
  ///
  /// 为什么需要：PopupMenuButton 关闭时 Flutter 会把焦点还给"上一个焦点节点"，
  /// 于是点一下模型 / 思考深度 / 权限这些选项，软键盘就被顶起来 —— 而用户可能只是
  /// 顺手改个档位，根本没打算打字。这里按打开前的真实状态恢复：
  /// 原本没开键盘就收回焦点，原本开着就还给原来那个输入框，绝不擅自改变状态。
  FocusNode? _imeNodeBeforeMenu;

  void _rememberImeState() {
    final focus = FocusManager.instance.primaryFocus;
    final isInput = focus != null && focus != FocusManager.instance.rootScope && focus.hasFocus;
    _imeNodeBeforeMenu = isInput ? focus : null;
  }

  void _restoreImeState() {
    final node = _imeNodeBeforeMenu;
    // 等菜单路由彻底关闭、焦点完成一轮回收之后再恢复，否则会被随后的焦点恢复覆盖
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (node != null) {
        if (!node.hasFocus) node.requestFocus();
      } else {
        FocusManager.instance.primaryFocus?.unfocus();
      }
    });
  }

  // 档位标签统一放在 SettingsProvider（聊天输入区的 /effort 也用同一份，别再两处各写）。
  static const Map<String, String> _reasoningLabels =
      SettingsProvider.reasoningEffortLabels;

  static const Map<String, String> _permissionLabels = {
    // 本机宿主真实存在的三个权限预设（由插件 /v1/permission-presets 确认）
    'read-only': '只读',
    'workspace-write': '工作区可写',
    'danger-full-access': '完全访问',
  };

  /// 工作区下拉里的哨兵项：点了打开「手输路径」对话框（不可能是真实目录名）
  static const String _customWorkspaceKey = '__custom_workspace__';

  /// 模型下拉项：按 provider（电脑端的 API 分组）分组展示，组间插入不可点的
  /// 分组标题行。以前是 Map<id, label> 拍平成一条列表，不同 API 分组的模型
  /// 全部混在一起、肉眼分不出谁是谁——数据里其实一直带着 provider 字段，
  /// 只是建下拉项这一步把它丢了。
  List<PopupMenuEntry<String>> _modelMenuEntries(SettingsProvider sp, String current) {
    final models = sp.agentModels;
    if (models.isEmpty) {
      return const [
        PopupMenuItem<String>(
          value: '',
          height: 38,
          child: Text('暂无模型（点右侧刷新）', style: TextStyle(fontSize: 13)),
        ),
      ];
    }
    // 按 provider 分组，组的先后顺序＝模型在目录里出现的先后顺序（即电脑端的分组顺序）。
    final order = <String>[];
    final byProvider = <String, List<Map<String, dynamic>>>{};
    for (final m in models) {
      final id = m['id']?.toString().trim() ?? '';
      if (id.isEmpty) continue;
      final providerName = m['providerName']?.toString().trim() ?? '';
      final providerRaw = providerName.isNotEmpty ? providerName : (m['provider']?.toString().trim() ?? '');
      final provider = providerRaw.isNotEmpty ? providerRaw : '默认';
      if (!byProvider.containsKey(provider)) {
        byProvider[provider] = [];
        order.add(provider);
      }
      byProvider[provider]!.add(m);
    }
    final entries = <PopupMenuEntry<String>>[];
    final seenIds = <String>{};
    for (final provider in order) {
      entries.add(PopupMenuItem<String>(
        enabled: false,
        height: 28,
        child: Text(
          provider,
          style: const TextStyle(fontSize: 11, fontWeight: FontWeight.w700, color: Color(0xFF64748B)),
        ),
      ));
      for (final m in byProvider[provider]!) {
        final id = m['id']?.toString().trim() ?? '';
        if (id.isEmpty) continue;
        seenIds.add(id);
        entries.add(PopupMenuItem<String>(
          value: id,
          height: 36,
          child: Text(SettingsProvider.agentModelLabel(m), style: const TextStyle(fontSize: 13)),
        ));
      }
    }
    final cur = current.trim();
    // 当前值不在目录里（还没刷新过 / 电脑端换了模型）也要显示，否则下拉空白像丢了设置
    if (cur.isNotEmpty && !seenIds.contains(cur)) {
      entries.add(const PopupMenuDivider());
      entries.add(PopupMenuItem<String>(
        value: cur,
        height: 36,
        child: Text('$cur（不在电脑端目录中）', style: const TextStyle(fontSize: 13)),
      ));
    }
    return entries;
  }

  /// 快捷栏上显示的模型名（尽量短，取不到就原样显示 id）。
  String _modelLabel(SettingsProvider sp, String current) {
    final cur = current.trim();
    if (cur.isEmpty) return '默认模型';
    for (final m in sp.agentModels) {
      if (m['id']?.toString().trim() == cur) return SettingsProvider.agentModelLabel(m);
    }
    return cur;
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => _ensureCatalog());
  }

  /// 目录为空且还没取过时，自动拉一次（不打扰用户）。
  Future<void> _ensureCatalog() async {
    if (!mounted || _requestedCatalog) return;
    final sp = context.read<SettingsProvider>();
    if (sp.agentCatalogLoaded || sp.agentCatalogLoading) return;
    _requestedCatalog = true;
    await sp.refreshAgentCatalog();
    if (mounted) setState(() {});
  }

  Future<void> _pickWorkspace(String value) async {
    final sp = context.read<SettingsProvider>();
    // 「自定义路径…」：设置页那张卡删掉后，手输路径的入口挪到这里
    if (value == _customWorkspaceKey) {
      final typed = await _promptWorkspacePath();
      if (typed == null || !mounted) return;
      final s = sp.settings;
      setState(() {
        s.targetWorkspace = typed.trim();
        s.targetSessionId = '';
      });
      sp.updateSettings(s);
      return;
    }
    final s = sp.settings;
    setState(() {
      s.targetWorkspace = value;
      // 换了工作区，原会话基本不属于它了，回到「新建会话」
      s.targetSessionId = '';
    });
    sp.updateSettings(s);
  }

  /// 手输工作区路径（例如电脑上任意目录）。
  Future<String?> _promptWorkspacePath() async {
    final ctrl = TextEditingController(
      text: context.read<SettingsProvider>().settings.targetWorkspace,
    );
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('自定义工作区路径', style: TextStyle(fontSize: 17, fontWeight: FontWeight.bold)),
        content: TextField(
          controller: ctrl,
          autofocus: true,
          decoration: const InputDecoration(
            labelText: '工作区路径 / 名称',
            hintText: r'例如 C:\workspace（留空则用电脑端默认工作区）',
            border: OutlineInputBorder(),
            isDense: true,
          ),
          onSubmitted: (_) => Navigator.pop(ctx, true),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('取消')),
          FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('确定')),
        ],
      ),
    );
    final text = ctrl.text;
    ctrl.dispose();
    if (ok != true) return null;
    return text;
  }

  /// 选择会话。
  ///
  /// `value` 为空 = **不指定会话**：清空绑定，由中继/宿主自动分配。
  /// 这是最稳的模式 —— 以前一直用它，所以从不需要手动选会话。
  ///
  /// 为什么必须留这条"回到自动"的路：一旦绑定了某个具体会话 id，而宿主重启后
  /// 该会话不复存在（DSH 的会话 id 每次重启都会重新生成），那一轮任务就会被宿主
  /// 以 session-not-found 拒掉，进而退化成"主通道不可用 + HTTP 404"这种完全指错
  /// 方向的报错 —— 实测为此排查了很久。给用户一条自救通道，比任何自动修复都可靠。
  Future<void> _pickSession(String value) async {
    final sp = context.read<SettingsProvider>();
    final s = sp.settings;
    s.targetSessionId = value.trim();
    sp.updateSettings(s);
    setState(() {});
    if (value.trim().isEmpty) {
      _toast('已改为自动选择会话（下一条消息由电脑端分配）', isError: false);
    }
  }

  /// 「新建会话」：先问名字，再在电脑端建一个并选中，之后消息都发进它。
  Future<void> _createSession() async {
    final sp = context.read<SettingsProvider>();
    // 2026-12-30：不再用本地缓存的 isHarnessOnline 硬拦（可能滞后），
    // 直接请求中继，真连不上时用服务端返回的真实原因提示。
    final title = await _promptSessionName();
    if (title == null || !mounted) return; // 用户取消
    setState(() => _isCreatingSession = true);
    try {
      final result = await sp.createAgentSessionOnPcDetailed(
        workspace: sp.settings.targetWorkspace,
        title: title,
      );
      final newId = result.sessionId;
      if (!mounted) return;
      if (newId == null) {
        _toast('新建会话失败：${result.error ?? '未知原因'}', isError: true);
        return;
      }
      sp.settings.targetSessionId = newId;
      sp.updateSettings(sp.settings);
      setState(() {});
      _toast('已新建并选中会话', isError: false);
    } finally {
      if (mounted) setState(() => _isCreatingSession = false);
    }
  }

  /// 询问会话名称（留空则由电脑端自动命名）。
  Future<String?> _promptSessionName() async {
    final ctrl = TextEditingController();
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('新建会话', style: TextStyle(fontSize: 17, fontWeight: FontWeight.bold)),
        content: TextField(
          controller: ctrl,
          autofocus: true,
          maxLength: 40,
          decoration: const InputDecoration(
            labelText: '会话名称',
            hintText: '留空则自动命名',
            border: OutlineInputBorder(),
            isDense: true,
          ),
          onSubmitted: (_) => Navigator.pop(ctx, true),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('取消')),
          FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('创建')),
        ],
      ),
    );
    final name = ctrl.text.trim();
    ctrl.dispose();
    if (ok != true) return null;
    return name;
  }

  /// 立即把当前会话的「模型 / 思考深度 / 权限预设」下发到电脑端。
  ///
  /// 拿不到会话 id 时不报错：下一轮对话会把这几个设置一并带过去。
  Future<void> _applyOption(String kind, {String? what}) async {
    final label = what ?? (kind == 'permission' ? '权限' : '思考深度');
    final sp = context.read<SettingsProvider>();
    final s = sp.settings;
    // 侧边栏选中的 DSH 会话就是当前会话：优先取它，避免 targetSessionId 未同步时落空/改错。
    final chat = context.read<ChatProvider>();
    final curId = chat.currentSession?.id ?? '';
    final sessionId = AgentBackends.isAgentSession(curId)
        ? AgentBackends.rawSessionId(curId)
        : s.targetSessionId.trim();
    if (sessionId.isEmpty) {
      _toast('$label已保存，下一条消息生效', isError: false);
      return;
    }
    // 当前模型没声明档位时，不能把设置里存着的 reasoningEffort 原样发出去：
    // 宿主会回 `does not support reasoning effort "max"`，中继再转成 502。
    // 空串 = 请求体里不带这个字段。
    final supportsEffort = sp.reasoningEffortsFor(s.agentModel).isNotEmpty;
    final res = await SyncService.instance.applyAgentSessionOption(
      token: s.harnessToken,
      userId: sp.syncUserId,
      kind: kind,
      sessionId: sessionId,
      permission: s.agentPermission,
      reasoningEffort: supportsEffort ? s.agentReasoningEffort : '',
      model: s.agentModel,
      harnessUrl: s.harnessServiceUrl,
    );
    if (!mounted) return;
    if (res.ok) {
      _toast('✅ 已切换电脑端$label', isError: false);
    } else {
      _toast('切换失败：${res.message}', isError: true);
    }
  }

  void _toast(String text, {required bool isError}) {    if (!mounted) return;
    ScaffoldMessenger.of(context)..clearSnackBars()..showSnackBar(
      SnackBar(
        content: Text(text),
        backgroundColor: isError ? Colors.redAccent : Colors.green,
        duration: const Duration(seconds: 2),
        behavior: SnackBarBehavior.floating,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final sp = context.watch<SettingsProvider>();
    final s = sp.settings;
    final isDark = Theme.of(context).brightness == Brightness.dark;

    if (widget.compact) {
      // 只保留模型 / 思考深度 / 权限；模型目录为空时 initState 里的 _ensureCatalog 仍会自动拉一次。
      return SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.only(left: 12, right: 12, bottom: 2),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            _chip(
              icon: Icons.memory_outlined,
              label: _modelLabel(sp, s.agentModel),
              tooltip: '智能体模型（电脑端真实模型目录）',
              isDark: isDark,
              dense: true,
              onSelected: (v) {
                if (v.isEmpty) return;
                s.agentModel = v;
                sp.markAgentModelPicked();
                final efforts = sp.reasoningEffortsFor(v);
                if (efforts.isNotEmpty && !efforts.contains(s.agentReasoningEffort)) {
                  s.agentReasoningEffort = efforts.contains('high') ? 'high' : efforts.first;
                }
                sp.updateSettings(s);
                setState(() {});
                unawaited(_applyOption('model', what: '模型'));
              },
              entries: _modelMenuEntries(sp, s.agentModel),
            ),
            const SizedBox(width: 6),
            if (sp.reasoningEffortsFor(s.agentModel).isNotEmpty)
              _chip(
                icon: Icons.psychology_outlined,
                label: _reasoningLabels[s.agentReasoningEffort] ?? s.agentReasoningEffort,
                tooltip: '思考链预算 / Reasoning Effort（档位随模型而定）',
                isDark: isDark,
                dense: true,
                onSelected: (v) {
                  s.agentReasoningEffort = v;
                  sp.updateSettings(s);
                  unawaited(_applyOption('model', what: '思考深度'));
                },
                items: {
                  for (final e in sp.reasoningEffortsFor(s.agentModel))
                    e: _reasoningLabels[e] ?? e,
                },
              )
            else
              _staticChip(
                icon: Icons.psychology_outlined,
                label: '不支持调档',
                tooltip: '当前模型没有声明思考深度档位，这一项不会写进请求',
                isDark: isDark,
                dense: true,
              ),
            const SizedBox(width: 6),
            _chip(
              icon: Icons.shield_outlined,
              label: _permissionLabels[s.agentPermission] ?? s.agentPermission,
              tooltip: '本地执行权限（宿主权限预设）',
              isDark: isDark,
              dense: true,
              onSelected: (v) {
                s.agentPermission = v;
                sp.updateSettings(s);
                unawaited(_applyOption('permission', what: '权限'));
              },
              items: _permissionLabels,
            ),
            const SizedBox(width: 4),
            // 模型目录刷新入口保留（侧边栏没有对应入口）；空目录时用户能直接补拉一次。
            Tooltip(
              message: '刷新电脑端模型目录',
              child: InkWell(
                canRequestFocus: false,
                borderRadius: BorderRadius.circular(8),
                onTap: sp.agentCatalogUserLoading
                    ? null
                    : () async {
                        _requestedCatalog = true;
                        final ok = await sp.refreshAgentCatalog();
                        if (!mounted) return;
                        if (!ok) {
                          _toast(
                            '没取到模型目录：${sp.lastCatalogError.isNotEmpty ? sp.lastCatalogError : '电脑端桥接不在线'}',
                            isError: true,
                          );
                        }
                      },
                child: Padding(
                  padding: const EdgeInsets.all(4),
                  child: sp.agentCatalogUserLoading
                      ? const SizedBox(
                          width: 13,
                          height: 13,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : const Icon(Icons.refresh, size: 16, color: Color(0xFF64748B)),
                ),
              ),
            ),
          ],
        ),
      );
    }

    final workspaces = sp.agentWorkspaces;
    final sessions = sp.sessionsForWorkspace(s.targetWorkspace);

    final String workspaceLabel =
        s.targetWorkspace.trim().isEmpty ? '默认工作区' : _shortName(s.targetWorkspace);

    String sessionLabel;
    if (_isCreatingSession) {
      sessionLabel = '新建中…';
    } else if (s.targetSessionId.trim().isEmpty) {
      sessionLabel = '新建会话';
    } else {
      final hit = sessions.where((e) => e['id']?.toString() == s.targetSessionId).toList();
      // 绑定了一个电脑端已经不存在的会话：这会让每一轮任务都被宿主拒掉
      // （session-not-found → 主通道不可用 → 备用通道 404 兜底失败）。
      // 必须明确说出来，而不是像以前那样含糊地显示"已选会话" ——
      // 用户盯着那四个字根本看不出问题在哪，实测为此绕了很久。
      sessionLabel = hit.isEmpty
          ? '⚠ 会话已失效，请重选'
          : SettingsProvider.agentSessionLabel(hit.first);
    }

    return Container(
      margin: const EdgeInsets.only(bottom: 8),
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
      decoration: BoxDecoration(
        color: isDark ? const Color(0xFF0B1220) : const Color(0xFFF1F5F9),
        borderRadius: BorderRadius.circular(10),
        border: Border.all(
          color: isDark ? const Color(0xFF1E293B) : const Color(0xFFE2E8F0),
        ),
      ),
      child: Row(
        children: [
          const Icon(Icons.smart_toy_outlined, size: 15, color: Color(0xFF0284C7)),
          const SizedBox(width: 6),
          Expanded(
            child: SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              child: Row(
                children: [
                  _chip(
                    icon: Icons.folder_outlined,
                    label: workspaceLabel,
                    tooltip: '选择工作区（电脑端真实目录，末项可手输路径）',
                    isDark: isDark,
                    onSelected: (v) => _pickWorkspace(v),
                    items: {
                      if (workspaces.isEmpty) '': '暂无目录（点右侧刷新）',
                      for (final w in workspaces) w: _shortName(w),
                      _customWorkspaceKey: '✏️ 自定义路径…',
                    },
                  ),
                  const SizedBox(width: 6),
                  _chip(
                    icon: Icons.forum_outlined,
                    label: sessionLabel,
                    tooltip: '选择会话（只列电脑端真实存在的会话）',
                    isDark: isDark,
                    onSelected: (v) => _pickSession(v),
                    items: {
                      // 「自动」放在最前：清空绑定，交给电脑端分配。
                      // 以前一直走这条路（字段是空的），所以从没需要手动选会话；
                      // 它也是唯一不会因为"宿主重启导致会话 id 失效"而出问题的模式。
                      '': '🔄 自动（不指定，推荐）',
                      for (final sess in sessions)
                        if ((sess['id']?.toString() ?? '').isNotEmpty)
                          sess['id'].toString(): SettingsProvider.agentSessionLabel(sess),
                    },
                  ),
                  // 「新建会话」独立成按钮：可以顺手起名字，也不再混进下拉选项里
                  const SizedBox(width: 4),
                  _iconButton(
                    icon: Icons.add,
                    tooltip: '新建会话（可命名）',
                    isDark: isDark,
                    busy: _isCreatingSession,
                    onTap: _createSession,
                  ),
                  const SizedBox(width: 6),
                  // 智能体模型：设置页那张「宿主智能体执行选项」卡已删除，
                  // 模型选择收敛到这里（换模型后档位集合可能变化，顺手对齐一次）
                  _chip(
                    icon: Icons.memory_outlined,
                    label: _modelLabel(sp, s.agentModel),
                    tooltip: '智能体模型（电脑端真实模型目录）',
                    isDark: isDark,
                    onSelected: (v) {
                      if (v.isEmpty) return;
                      s.agentModel = v;
                      sp.markAgentModelPicked();
                      final efforts = sp.reasoningEffortsFor(v);
                      if (efforts.isNotEmpty && !efforts.contains(s.agentReasoningEffort)) {
                        s.agentReasoningEffort = efforts.contains('high') ? 'high' : efforts.first;
                      }
                      sp.updateSettings(s);
                      setState(() {});
                      unawaited(_applyOption('model', what: '模型'));
                    },
                    entries: _modelMenuEntries(sp, s.agentModel),
                  ),
                  const SizedBox(width: 6),
                  // 模型没声明任何档位时不显示可点的下拉：
                  // ① 空 items 会让 PopupMenu 断言失败；
                  // ② 真发出去会被宿主拒绝（502 的来源）。用灰态说明它现在不能调。
                  if (sp.reasoningEffortsFor(s.agentModel).isNotEmpty)
                    _chip(
                      icon: Icons.psychology_outlined,
                      label: _reasoningLabels[s.agentReasoningEffort] ?? s.agentReasoningEffort,
                      tooltip: '思考链预算 / Reasoning Effort（档位随模型而定）',
                      isDark: isDark,
                      onSelected: (v) {
                        s.agentReasoningEffort = v;
                        sp.updateSettings(s);
                        unawaited(_applyOption('model', what: '思考深度'));
                      },
                      items: {
                        for (final e in sp.reasoningEffortsFor(s.agentModel))
                          e: _reasoningLabels[e] ?? e,
                      },
                    )
                  else
                    _staticChip(
                      icon: Icons.psychology_outlined,
                      label: '不支持调档',
                      tooltip: '当前模型没有声明思考深度档位，这一项不会写进请求',
                      isDark: isDark,
                    ),
                  const SizedBox(width: 6),
                  _chip(
                    icon: Icons.shield_outlined,
                    label: _permissionLabels[s.agentPermission] ?? s.agentPermission,
                    tooltip: '本地执行权限（宿主权限预设）',
                    isDark: isDark,
                    onSelected: (v) {
                      s.agentPermission = v;
                      sp.updateSettings(s);
                      unawaited(_applyOption('permission', what: '权限'));
                    },
                    items: _permissionLabels,
                  ),
                ],
              ),
            ),
          ),
          const SizedBox(width: 4),
          IconButton(
            visualDensity: VisualDensity.compact,
            padding: EdgeInsets.zero,
            constraints: const BoxConstraints(minWidth: 30, minHeight: 30),
            icon: sp.agentCatalogUserLoading
                ? const SizedBox(
                    width: 13,
                    height: 13,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                : const Icon(Icons.refresh, size: 16),
            tooltip: '重新获取电脑端工作区/会话',
            onPressed: sp.agentCatalogUserLoading
                ? null
                : () async {
                    _requestedCatalog = true;
                    final ok = await sp.refreshAgentCatalog();
                    if (!mounted) return;
                    if (!ok) {
                      // 按真实原因给提示：以前一律说"请确认电脑端桥接在线"，
                      // 网络抖动时会把用户指向错误的方向（实测过一次）。
                      // 同理，"在线但目录为空"绝大多数是**电脑端刚上线、首份目录还在路上**
                      // （实测注册成功到目录到位约 4 秒，refreshAgentCatalog 已自动重试两次），
                      // 不该让用户去怀疑宿主忙。
                      final why = sp.lastCatalogError.isNotEmpty
                          ? sp.lastCatalogError
                          : (sp.lastCatalogOnline
                              ? (sp.agentRecentlyCameOnline
                                  ? '电脑端刚上线，目录正在同步（约几秒），稍后再试'
                                  : '电脑端在线，但目录仍为空：请确认电脑端宿主（本地 Agent）正常工作')
                              : '电脑端桥接不在线：请先在电脑上启动桥接');
                      _toast('没取到目录：$why', isError: true);
                    } else {
                      // 成功也要出声：这个按钮以前只在失败时提示，用户点完毫无反应
                      // 会以为"没生效 / 按钮坏了"（实测被问了两次）。
                      _toast(
                        '已同步电脑端目录：${sp.agentWorkspaces.length} 个工作区 / '
                        '${sp.agentSessions.length} 个会话',
                        isError: false,
                      );
                    }
                  },
          ),
        ],
      ),
    );
  }

  /// 目录可能是很长的路径，只显示最后一段，避免把整条快捷栏撑爆。
  static String _shortName(String value) {
    final v = value.trim().replaceAll('\\', '/');
    if (v.isEmpty) return value;
    final parts = v.split('/').where((e) => e.isNotEmpty).toList();
    return parts.isEmpty ? value : parts.last;
  }

  Widget _chip({
    required IconData icon,
    required String label,
    required String tooltip,
    required bool isDark,
    Map<String, String>? items,
    List<PopupMenuEntry<String>>? entries,
    required void Function(String) onSelected,
    bool dense = false,
  }) {
    assert(items != null || entries != null, '_chip 需要 items 或 entries 其中之一');
    // Listener 只旁听指针按下（不消费事件），在菜单弹出、焦点被改掉之前先记下
    // 输入法状态；菜单关闭后再按原状态恢复。
    return Listener(
      onPointerDown: (_) => _rememberImeState(),
      child: PopupMenuButton<String>(
        tooltip: tooltip,
        position: PopupMenuPosition.over,
        onSelected: (value) {
          _restoreImeState();
          onSelected(value);
        },
        onCanceled: _restoreImeState,
        itemBuilder: (ctx) => entries ??
            items!.entries
                .map(
                  (e) => PopupMenuItem<String>(
                    value: e.key,
                    height: 38,
                    child: Text(e.value, style: const TextStyle(fontSize: 13)),
                  ),
                )
                .toList(),
        child: Container(
          padding: EdgeInsets.symmetric(
            horizontal: dense ? 6 : 8,
            vertical: dense ? 3 : 5,
          ),
          decoration: BoxDecoration(
            color: isDark ? const Color(0xFF1E293B) : Colors.white,
            borderRadius: BorderRadius.circular(8),
            border: Border.all(
              color: isDark ? const Color(0xFF334155) : const Color(0xFFCBD5E1),
            ),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(icon, size: dense ? 13 : 14, color: const Color(0xFF0284C7)),
              SizedBox(width: dense ? 3 : 4),
              ConstrainedBox(
                constraints: BoxConstraints(maxWidth: dense ? 96 : 108),
                child: Text(
                  label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: dense ? 11.5 : 12,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              Icon(Icons.arrow_drop_down, size: dense ? 15 : 16),
            ],
          ),
        ),
      ),
    );
  }

  /// 不可点的 chip：用于「当前模型不支持调档」这类说明，替代会断言的空下拉。
  Widget _staticChip({
    required IconData icon,
    required String label,
    required String tooltip,
    required bool isDark,
    bool dense = false,
  }) {
    return Tooltip(
      message: tooltip,
      child: Container(
        padding: EdgeInsets.symmetric(
          horizontal: dense ? 6 : 8,
          vertical: dense ? 3 : 5,
        ),
        decoration: BoxDecoration(
          color: isDark ? const Color(0xFF1E293B) : Colors.white,
          borderRadius: BorderRadius.circular(8),
          border: Border.all(
            color: isDark ? const Color(0xFF334155) : const Color(0xFFCBD5E1),
          ),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: dense ? 13 : 14, color: const Color(0xFF94A3B8)),
            SizedBox(width: dense ? 3 : 4),
            Text(
              label,
              style: TextStyle(
                fontSize: dense ? 11.5 : 12,
                fontWeight: FontWeight.w600,
                color: const Color(0xFF94A3B8),
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// 快捷栏里的独立小按钮（新建会话用）。
  Widget _iconButton({
    required IconData icon,
    required String tooltip,
    required bool isDark,
    required bool busy,
    required VoidCallback onTap,
  }) {
    return Tooltip(
      message: tooltip,
      child: InkWell(
        borderRadius: BorderRadius.circular(8),
        onTap: busy ? null : onTap,
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 5),
          decoration: BoxDecoration(
            color: isDark ? const Color(0xFF1E293B) : Colors.white,
            borderRadius: BorderRadius.circular(8),
            border: Border.all(
              color: isDark ? const Color(0xFF334155) : const Color(0xFFCBD5E1),
            ),
          ),
          child: busy
              ? const SizedBox(
                  width: 14,
                  height: 14,
                  child: CircularProgressIndicator(strokeWidth: 2),
                )
              : Icon(icon, size: 15, color: const Color(0xFF0284C7)),
        ),
      ),
    );
  }
}
