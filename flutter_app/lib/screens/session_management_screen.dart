import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';
import '../models/agent_backend.dart';
import '../models/chat_session.dart';
import '../providers/chat_provider.dart';
import '../services/storage_service.dart';
import 'chat_search_screen.dart';
import '../utils/app_colors.dart';

class SessionManagementScreen extends StatefulWidget {
  const SessionManagementScreen({super.key});

  @override
  State<SessionManagementScreen> createState() => _SessionManagementScreenState();
}

class _SessionManagementScreenState extends State<SessionManagementScreen> {
  bool _isBatchMode = false;
  final Set<String> _selectedIds = {};
  final TextEditingController _searchCtrl = TextEditingController();
  String _searchKeyword = '';
  // 2026-12-23：会话管理也分「普通对话」「DSH 对话」两区，各自可折叠。
  // 普通对话走现有删除 / 备份；DSH 对话不提供删除，只提供「归档 / 取消归档」按钮（转发给电脑端 DSH）。
  bool _ordinaryCollapsed = false;
  bool _dshCollapsed = false;
  final Set<String> _archivingIds = <String>{};

  @override
  void initState() {
    super.initState();
    _searchCtrl.addListener(() {
      setState(() {
        _searchKeyword = _searchCtrl.text.trim().toLowerCase();
      });
    });
  }

  @override
  void dispose() {
    _searchCtrl.dispose();
    super.dispose();
  }

  // 单选删除二次确认
  void _confirmDeleteSingle(ChatSession session) {
    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Row(
          children: [
            Icon(Icons.warning_amber_rounded, color: Colors.redAccent, size: 24),
            SizedBox(width: 8),
            Text('删除会话'),
          ],
        ),
        content: Text(
          '确定要彻底删除会话「${session.title}」及其全部聊天记录吗？\n\n此操作不可逆，请谨慎操作。',
          style: const TextStyle(fontSize: 14, height: 1.5),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('取消'),
          ),
          ElevatedButton(
            style: ElevatedButton.styleFrom(
              backgroundColor: Colors.redAccent,
              foregroundColor: Colors.white,
            ),
            onPressed: () async {
              Navigator.pop(ctx);
              final messenger = ScaffoldMessenger.of(context);
              final ok = await context.read<ChatProvider>().deleteSession(session.id);
              if (!mounted) return;
              messenger
                ..clearSnackBars()
                ..showSnackBar(SnackBar(
                  content: Text(ok
                      ? '已删除会话「${session.title}」'
                      : '连不上服务器，暂时不能删除（离线时不允许删会话）'),
                ));
            },
            child: const Text('确认删除'),
          ),
        ],
      ),
    );
  }

  // 批量删除二次确认
  void _confirmBatchDelete(List<String> ids) {
    if (ids.isEmpty) return;

    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Row(
          children: [
            Icon(Icons.warning_amber_rounded, color: Colors.redAccent, size: 24),
            SizedBox(width: 8),
            Text('批量删除会话'),
          ],
        ),
        content: Text(
          '确定要彻底删除选中的 ${ids.length} 个会话及其全部聊天记录吗？\n\n这些会话的数据将被永久清除，无法恢复。',
          style: const TextStyle(fontSize: 14, height: 1.5),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('取消'),
          ),
          ElevatedButton(
            style: ElevatedButton.styleFrom(
              backgroundColor: Colors.redAccent,
              foregroundColor: Colors.white,
            ),
            onPressed: () async {
              Navigator.pop(ctx);
              final count = ids.length;
              final messenger = ScaffoldMessenger.of(context);
              final ok = await context.read<ChatProvider>().deleteSessions(ids);
              if (!mounted) return;
              if (ok) {
                setState(() {
                  _selectedIds.clear();
                  _isBatchMode = false;
                });
              }
              messenger
                ..clearSnackBars()
                ..showSnackBar(SnackBar(
                  content: Text(ok
                      ? '成功批量删除 $count 个会话'
                      : '连不上服务器，暂时不能删除（离线时不允许删会话）'),
                ));
            },
            child: const Text('确认彻底删除'),
          ),
        ],
      ),
    );
  }

  // 导出全量数据
  void _exportAll() {
    final data = StorageService.instance.exportAllData();
    _showExportResultDialog(data, '全部聊天记录备份');
  }

  // 导出选中的数据
  void _exportSelected(List<String> ids) {
    if (ids.isEmpty) return;
    final data = StorageService.instance.exportSelectedSessions(ids);
    _showExportResultDialog(data, '所选 ${ids.length} 个会话备份');
  }

  void _showExportResultDialog(Map<String, dynamic> data, String title) {
    final jsonStr = const JsonEncoder.withIndent('  ').convert(data);
    final sessionList = (data['sessions'] as List?) ?? [];
    final messageList = (data['messages'] as List?) ?? [];
    final byteCount = utf8.encode(jsonStr).length;
    final kbSize = (byteCount / 1024).toStringAsFixed(1);

    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text('导出成功 - $title'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text('包含会话: ${sessionList.length} 个', style: const TextStyle(fontSize: 14)),
            const SizedBox(height: 4),
            Text('包含消息: ${messageList.length} 条', style: const TextStyle(fontSize: 14)),
            const SizedBox(height: 4),
            Text('数据大小: $kbSize KB', style: TextStyle(fontSize: 14, color: AppColors.secondary(context))),
            const SizedBox(height: 12),
            Container(
              height: 120,
              padding: const EdgeInsets.all(8),
              decoration: BoxDecoration(
                color: Theme.of(context).brightness == Brightness.dark
                    ? const Color(0xFF1E293B)
                    : const Color(0xFFF1F5F9),
                borderRadius: BorderRadius.circular(8),
              ),
              child: SingleChildScrollView(
                child: Text(
                  jsonStr,
                  style: const TextStyle(fontFamily: 'monospace', fontSize: 11),
                ),
              ),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('关闭'),
          ),
          ElevatedButton.icon(
            icon: const Icon(Icons.copy, size: 16),
            label: const Text('复制 JSON 内容'),
            style: ElevatedButton.styleFrom(
              backgroundColor: const Color(0xFF0284C7),
              foregroundColor: Colors.white,
            ),
            onPressed: () {
              Clipboard.setData(ClipboardData(text: jsonStr));
              Navigator.pop(ctx);
              ScaffoldMessenger.of(context)..clearSnackBars()..showSnackBar(
                const SnackBar(content: Text('已将备份 JSON 复制到剪贴板！')),
              );
            },
          ),
        ],
      ),
    );
  }

  // 导入数据
  void _importData() {
    final textCtrl = TextEditingController();
    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('导入合并聊天记录'),
        content: SizedBox(
          width: double.maxFinite,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                '请粘贴导出的 JSON 备份数据：',
                style: TextStyle(fontSize: 13, color: AppColors.secondary(context)),
              ),
              const SizedBox(height: 8),
              TextField(
                controller: textCtrl,
                maxLines: 8,
                decoration: const InputDecoration(
                  hintText: '{\n  "sessions": [...],\n  "messages": [...]\n}',
                  border: OutlineInputBorder(),
                ),
                style: const TextStyle(fontFamily: 'monospace', fontSize: 12),
              ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('取消'),
          ),
          ElevatedButton(
            style: ElevatedButton.styleFrom(
              backgroundColor: const Color(0xFF0284C7),
              foregroundColor: Colors.white,
            ),
            onPressed: () async {
              final raw = textCtrl.text.trim();
              if (raw.isEmpty) return;
              try {
                final parsed = json.decode(raw);
                if (parsed is! Map<String, dynamic>) {
                  throw Exception('JSON 格式必须包含对象根节点');
                }
                final count = await StorageService.instance.importData(parsed);
                if (mounted) {
                  context.read<ChatProvider>().reloadFromStorage();
                  Navigator.pop(ctx);
                  ScaffoldMessenger.of(context)..clearSnackBars()..showSnackBar(
                    SnackBar(content: Text('成功导入 $count 条记录！')),
                  );
                }
              } catch (e) {
                ScaffoldMessenger.of(context)..clearSnackBars()..showSnackBar(
                  SnackBar(content: Text('解析导入失败: $e')),
                );
              }
            },
            child: const Text('确认导入'),
          ),
        ],
      ),
    );
  }

  String _shortWorkspace(String? ws) {
    final s = (ws ?? '').trim();
    if (s.isEmpty) return '默认工作区';
    final parts = s.split(RegExp(r'[\\/]+')).where((p) => p.isNotEmpty).toList();
    return parts.isNotEmpty ? parts.last : s;
  }

  String _timeText(DateTime t) =>
      '${t.month}月${t.day}日 ${t.hour.toString().padLeft(2, '0')}:${t.minute.toString().padLeft(2, '0')}';

  Widget _sectionHeader(
    BuildContext context, {
    required IconData icon,
    required String title,
    required int count,
    required bool collapsed,
    required VoidCallback onToggle,
  }) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final muted = isDark ? const Color(0xFF94A3B8) : const Color(0xFF64748B);
    return InkWell(
      borderRadius: BorderRadius.circular(10),
      onTap: onToggle,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 10),
        child: Row(
          children: [
            Icon(collapsed ? Icons.chevron_right : Icons.expand_more, size: 22, color: muted),
            const SizedBox(width: 4),
            Icon(icon, size: 18, color: muted),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                '$title · $count',
                style: TextStyle(fontSize: 15, fontWeight: FontWeight.w700, color: muted),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _emptyHint(BuildContext context, String text) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    return Padding(
      padding: const EdgeInsets.fromLTRB(8, 8, 8, 16),
      child: Text(
        text,
        style: TextStyle(fontSize: 13, color: isDark ? const Color(0xFF64748B) : const Color(0xFF94A3B8)),
      ),
    );
  }

  Widget _buildOrdinaryCard(
    BuildContext context,
    ChatProvider chat,
    ChatSession s,
    bool isDark,
    ChatSession? currentSession,
  ) {
    final isActive = s.id == currentSession?.id;
    final isSelected = _selectedIds.contains(s.id);
    final msgCount = chat.getMessageCount(s.id);
    final muted = isDark ? const Color(0xFF94A3B8) : const Color(0xFF64748B);

    return Card(
      elevation: isActive ? 2 : 1,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(14),
        side: BorderSide(
          color: isSelected
              ? const Color(0xFF0284C7)
              : isActive
                  ? const Color(0xFF0284C7).withOpacity(0.8)
                  : (isDark ? const Color(0xFF334155) : const Color(0xFFE2E8F0)),
          width: isSelected || isActive ? 2 : 1,
        ),
      ),
      margin: const EdgeInsets.only(bottom: 12),
      child: InkWell(
        borderRadius: BorderRadius.circular(14),
        onTap: () {
          if (_isBatchMode) {
            setState(() {
              if (isSelected) {
                _selectedIds.remove(s.id);
              } else {
                _selectedIds.add(s.id);
              }
            });
          } else {
            if (!isActive) {
              chat.selectSession(s);
              ScaffoldMessenger.of(context)..clearSnackBars()..showSnackBar(
                SnackBar(content: Text('已切换至会话「${s.title}」')),
              );
            }
          }
        },
        child: Padding(
          padding: const EdgeInsets.all(14),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.center,
            children: [
              if (_isBatchMode) ...[
                Checkbox(
                  value: isSelected,
                  activeColor: const Color(0xFF0284C7),
                  onChanged: (val) {
                    setState(() {
                      if (val == true) {
                        _selectedIds.add(s.id);
                      } else {
                        _selectedIds.remove(s.id);
                      }
                    });
                  },
                ),
                const SizedBox(width: 6),
              ],
              Container(
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(
                  color: isActive
                      ? const Color(0xFF0284C7).withOpacity(0.15)
                      : (isDark ? const Color(0xFF1E293B) : const Color(0xFFF1F5F9)),
                  borderRadius: BorderRadius.circular(10),
                ),
                child: Icon(
                  Icons.chat_bubble_outline,
                  color: isActive ? const Color(0xFF0284C7) : Colors.grey,
                  size: 22,
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Flexible(
                          child: Text(
                            s.title,
                            style: TextStyle(
                              fontSize: 15,
                              fontWeight: isActive ? FontWeight.bold : FontWeight.w600,
                            ),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                        if (isActive) ...[
                          const SizedBox(width: 8),
                          Container(
                            padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                            decoration: BoxDecoration(
                              color: const Color(0xFF0284C7),
                              borderRadius: BorderRadius.circular(4),
                            ),
                            child: const Text('当前使用', style: TextStyle(color: Colors.white, fontSize: 10)),
                          ),
                        ],
                      ],
                    ),
                    const SizedBox(height: 4),
                    Row(
                      children: [
                        Text('模型: ${s.model}', style: TextStyle(fontSize: 12, color: muted)),
                        Text(' • ', style: TextStyle(color: AppColors.secondary(context))),
                        Text('$msgCount 条记录', style: TextStyle(fontSize: 12, color: muted)),
                      ],
                    ),
                    const SizedBox(height: 2),
                    Text('更新时间: ${_timeText(s.updatedAt)}',
                        style: TextStyle(fontSize: 11, color: AppColors.secondary(context))),
                  ],
                ),
              ),
              if (!_isBatchMode) ...[
                if (!isActive)
                  TextButton(
                    style: TextButton.styleFrom(
                      visualDensity: VisualDensity.compact,
                      foregroundColor: const Color(0xFF0284C7),
                    ),
                    onPressed: () {
                      chat.selectSession(s);
                      ScaffoldMessenger.of(context)..clearSnackBars()..showSnackBar(
                        SnackBar(content: Text('已切换至「${s.title}」')),
                      );
                    },
                    child: const Text('切换'),
                  ),
                IconButton(
                  icon: const Icon(Icons.delete_outline, size: 20, color: Colors.redAccent),
                  tooltip: '删除会话',
                  onPressed: () => _confirmDeleteSingle(s),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }

  /// DSH 对话卡片：不提供删除；唯一动作是「归档 / 取消归档」—— 按钮转发给电脑端 DSH 执行。
  Widget _buildDshCard(BuildContext context, ChatProvider chat, ChatSession s, bool isDark, ChatSession? currentSession) {
    final isActive = s.id == currentSession?.id;
    final msgCount = chat.getMessageCount(s.id);
    final muted = isDark ? const Color(0xFF94A3B8) : const Color(0xFF64748B);
    final busy = _archivingIds.contains(s.id);
    final archived = s.archived;
    final canArchive = AgentBackends.supports(s.id, (c) => c.archive);

    return Card(
      elevation: isActive ? 2 : 1,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(14),
        side: BorderSide(
          color: isActive
              ? const Color(0xFF0284C7).withOpacity(0.8)
              : (isDark ? const Color(0xFF334155) : const Color(0xFFE2E8F0)),
          width: isActive ? 2 : 1,
        ),
      ),
      margin: const EdgeInsets.only(bottom: 12),
      child: InkWell(
        borderRadius: BorderRadius.circular(14),
        onTap: () {
          if (_isBatchMode) return;
          if (!isActive) {
            chat.selectSession(s);
            ScaffoldMessenger.of(context)..clearSnackBars()..showSnackBar(
              SnackBar(content: Text('已切换至会话「${s.title}」')),
            );
          }
        },
        child: Padding(
          padding: const EdgeInsets.all(14),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.center,
            children: [
              Container(
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(
                  color: isActive
                      ? const Color(0xFF0284C7).withOpacity(0.15)
                      : (isDark ? const Color(0xFF1E293B) : const Color(0xFFF1F5F9)),
                  borderRadius: BorderRadius.circular(10),
                ),
                child: Icon(
                  Icons.folder_outlined,
                  color: isActive ? const Color(0xFF0284C7) : Colors.grey,
                  size: 22,
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Flexible(
                          child: Text(
                            s.title,
                            style: TextStyle(
                              fontSize: 15,
                              fontWeight: isActive ? FontWeight.bold : FontWeight.w600,
                              color: archived ? muted : null,
                            ),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                        if (archived) ...[
                          const SizedBox(width: 6),
                          Container(
                            padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                            decoration: BoxDecoration(
                              color: isDark ? const Color(0xFF334155) : const Color(0xFFE2E8F0),
                              borderRadius: BorderRadius.circular(4),
                            ),
                            child: Text('已归档', style: TextStyle(fontSize: 10, color: muted)),
                          ),
                        ],
                        if (isActive) ...[
                          const SizedBox(width: 6),
                          Container(
                            padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                            decoration: BoxDecoration(
                              color: const Color(0xFF0284C7),
                              borderRadius: BorderRadius.circular(4),
                            ),
                            child: const Text('当前使用', style: TextStyle(color: Colors.white, fontSize: 10)),
                          ),
                        ],
                      ],
                    ),
                    const SizedBox(height: 4),
                    Text(
                      '工作区：${_shortWorkspace(s.workspace)} · 本地缓存 $msgCount 条',
                      style: TextStyle(fontSize: 12, color: muted),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                    const SizedBox(height: 2),
                    Text('更新时间: ${_timeText(s.updatedAt)}',
                        style: TextStyle(fontSize: 11, color: AppColors.secondary(context))),
                  ],
                ),
              ),
              if (canArchive) ...[
              const SizedBox(width: 6),
              OutlinedButton(
                style: OutlinedButton.styleFrom(
                  visualDensity: VisualDensity.compact,
                  padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                  shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
                  foregroundColor: archived ? const Color(0xFF0284C7) : muted,
                ),
                onPressed: busy
                    ? null
                    : () async {
                        final messenger = ScaffoldMessenger.of(context);
                        setState(() => _archivingIds.add(s.id));
                        final err = await chat.setDshSessionArchived(s.id, !archived);
                        if (!mounted) return;
                        setState(() => _archivingIds.remove(s.id));
                        messenger..clearSnackBars()..showSnackBar(
                          SnackBar(content: Text(err == null ? (archived ? '已取消归档' : '已归档') : '操作失败：$err')),
                        );
                      },
                child: Text(archived ? '取消归档' : '归档', style: const TextStyle(fontSize: 12)),
              ),
              ],
            ],
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final chat = context.watch<ChatProvider>();
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final allSessions = chat.sessions;
    final currentSession = chat.currentSession;
    final ordinaryAll = allSessions.where((s) => !AgentBackends.isAgentSession(s.id)).toList();
    final dshAll = allSessions.where((s) => AgentBackends.isAgentSession(s.id)).toList();

    bool matchesSearch(ChatSession s) {
      if (_searchKeyword.isEmpty) return true;
      final modelStr = s.model ?? '';
      final ws = s.workspace ?? '';
      return s.title.toLowerCase().contains(_searchKeyword) ||
          modelStr.toLowerCase().contains(_searchKeyword) ||
          ws.toLowerCase().contains(_searchKeyword);
    }

    final filteredSessions = ordinaryAll.where(matchesSearch).toList();
    final dshFiltered = dshAll.where(matchesSearch).toList();

    final List<Widget> rows = [];
    rows.add(_sectionHeader(
      context,
      icon: Icons.chat_bubble_outline,
      title: '普通对话',
      count: filteredSessions.length,
      collapsed: _ordinaryCollapsed,
      onToggle: () => setState(() => _ordinaryCollapsed = !_ordinaryCollapsed),
    ));
    if (!_ordinaryCollapsed) {
      if (ordinaryAll.isEmpty) {
        rows.add(_emptyHint(context, '暂无普通对话'));
      } else if (filteredSessions.isEmpty) {
        rows.add(_emptyHint(context, '未检索到匹配的普通对话'));
      } else {
        for (final s in filteredSessions) {
          rows.add(_buildOrdinaryCard(context, chat, s, isDark, currentSession));
        }
      }
    }

    rows.add(const SizedBox(height: 6));
    rows.add(_sectionHeader(
      context,
      icon: Icons.folder_copy_outlined,
      title: 'DSH 对话',
      count: dshFiltered.length,
      collapsed: _dshCollapsed,
      onToggle: () => setState(() => _dshCollapsed = !_dshCollapsed),
    ));
    if (!_dshCollapsed) {
      if (dshAll.isEmpty) {
        rows.add(_emptyHint(context, '暂无同步过来的 DSH 会话'));
      } else if (dshFiltered.isEmpty) {
        rows.add(_emptyHint(context, '未检索到匹配的 DSH 对话'));
      } else {
        for (final s in dshFiltered) {
          rows.add(_buildDshCard(context, chat, s, isDark, currentSession));
        }
      }
    }
    rows.add(const SizedBox(height: 24));

    return Scaffold(
      appBar: AppBar(
        title: Text(_isBatchMode ? '已选 ${_selectedIds.length} 项' : '会话管理'),
        actions: [
          if (!_isBatchMode) ...[
            if (ordinaryAll.isNotEmpty)
              TextButton.icon(
                icon: const Icon(Icons.checklist_rtl, size: 18),
                label: const Text('批量管理'),
                onPressed: () {
                  setState(() {
                    _isBatchMode = true;
                    _selectedIds.clear();
                  });
                },
              ),
          ] else ...[
            TextButton(
              onPressed: () {
                setState(() {
                  if (_selectedIds.length == filteredSessions.length) {
                    _selectedIds.clear();
                  } else {
                    _selectedIds.addAll(filteredSessions.map((s) => s.id));
                  }
                });
              },
              child: Text(_selectedIds.length == filteredSessions.length ? '全不选' : '全选'),
            ),
            IconButton(
              icon: const Icon(Icons.close),
              tooltip: '退出批量模式',
              onPressed: () {
                setState(() {
                  _isBatchMode = false;
                  _selectedIds.clear();
                });
              },
            ),
          ],
        ],
      ),
      body: Column(
        children: [
          // 顶部检索与数据备份操作工具条
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 16, 16, 8),
            child: Column(
              children: [
                // 搜索框
                TextField(
                  controller: _searchCtrl,
                  decoration: InputDecoration(
                    hintText: '搜索会话标题、模型或工作区...',
                    prefixIcon: const Icon(Icons.search, size: 20),
                    suffixIcon: _searchKeyword.isNotEmpty
                        ? IconButton(
                            icon: const Icon(Icons.clear, size: 18),
                            onPressed: () => _searchCtrl.clear(),
                          )
                        : null,
                    isDense: true,
                    filled: true,
                    fillColor: isDark ? const Color(0xFF1E293B) : const Color(0xFFF1F5F9),
                    border: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(12),
                      borderSide: BorderSide.none,
                    ),
                  ),
                ),
                if (!_isBatchMode) ...[
                  const SizedBox(height: 10),
                  SingleChildScrollView(
                    scrollDirection: Axis.horizontal,
                    child: Row(
                      children: [
                        OutlinedButton.icon(
                          style: OutlinedButton.styleFrom(
                            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
                          ),
                          icon: const Icon(Icons.manage_search, size: 16),
                          label: const Text('聊天记录检索', style: TextStyle(fontSize: 12)),
                          onPressed: () {
                            Navigator.push(
                              context,
                              MaterialPageRoute(builder: (_) => const ChatSearchScreen()),
                            );
                          },
                        ),
                        const SizedBox(width: 8),
                        OutlinedButton.icon(
                          style: OutlinedButton.styleFrom(
                            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
                          ),
                          icon: const Icon(Icons.file_upload_outlined, size: 16),
                          label: const Text('导出全部记录', style: TextStyle(fontSize: 12)),
                          onPressed: _exportAll,
                        ),
                        const SizedBox(width: 8),
                        OutlinedButton.icon(
                          style: OutlinedButton.styleFrom(
                            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
                          ),
                          icon: const Icon(Icons.file_download_outlined, size: 16),
                          label: const Text('导入备份数据', style: TextStyle(fontSize: 12)),
                          onPressed: _importData,
                        ),
                      ],
                    ),
                  ),
                ],
              ],
            ),
          ),
          const Divider(height: 1),
          Expanded(
            child: ListView(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 16),
              children: rows,
            ),
          ),
        ],
      ),
      bottomNavigationBar: _isBatchMode
          ? Container(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
              decoration: BoxDecoration(
                color: isDark ? const Color(0xFF0F172A) : Colors.white,
                boxShadow: [
                  BoxShadow(
                    color: Colors.black.withOpacity(0.08),
                    blurRadius: 8,
                    offset: const Offset(0, -2),
                  ),
                ],
              ),
              child: SafeArea(
                child: Row(
                  children: [
                    Expanded(
                      child: OutlinedButton.icon(
                        style: OutlinedButton.styleFrom(
                          padding: const EdgeInsets.symmetric(vertical: 12),
                          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
                        ),
                        icon: const Icon(Icons.file_upload_outlined, size: 18),
                        label: Text('导出所选 (${_selectedIds.length})'),
                        onPressed: _selectedIds.isEmpty ? null : () => _exportSelected(_selectedIds.toList()),
                      ),
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: ElevatedButton.icon(
                        style: ElevatedButton.styleFrom(
                          padding: const EdgeInsets.symmetric(vertical: 12),
                          backgroundColor: Colors.redAccent,
                          foregroundColor: Colors.white,
                          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
                        ),
                        icon: const Icon(Icons.delete_sweep_outlined, size: 18),
                        label: Text('批量删除 (${_selectedIds.length})'),
                        onPressed: _selectedIds.isEmpty ? null : () => _confirmBatchDelete(_selectedIds.toList()),
                      ),
                    ),
                  ],
                ),
              ),
            )
          : null,
    );
  }
}
