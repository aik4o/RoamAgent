import 'package:flutter/material.dart';
import '../models/bridge_models.dart';
import '../services/bridge_controller.dart';
import 'chat_screen.dart';

class SessionsScreen extends StatefulWidget {
  final BridgeController controller;

  const SessionsScreen({super.key, required this.controller});

  @override
  State<SessionsScreen> createState() => _SessionsScreenState();
}

class _SessionsScreenState extends State<SessionsScreen> {
  String _query = '';
  String? _selectedAgentId;
  bool _creating = false;

  Future<void> _createNewSession({String? workspaceId}) async {
    if (_creating) return;
    setState(() => _creating = true);
    try {
      final agentId = _selectedAgentId ??
          (widget.controller.agents.isNotEmpty
              ? widget.controller.agents.first.id
              : 'deepseek-harness');
      final targetWsId = workspaceId ??
          (widget.controller.workspaces.isNotEmpty
              ? widget.controller.workspaces.first.id
              : null);
      final session = await widget.controller.createSession(
        agentId: agentId,
        workspaceId: targetWsId,
      );
      if (!mounted) return;
      await Navigator.of(context).push(
        MaterialPageRoute(
          builder: (_) => ChatScreen(controller: widget.controller, session: session),
        ),
      );
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('新建会话失败: $e')),
        );
      }
    } finally {
      if (mounted) setState(() => _creating = false);
    }
  }

  Future<void> _confirmDelete(BridgeSessionSummary session) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('删除会话'),
        content: Text('删除“${session.title}”后，电脑端 DeepSeek Harness 侧边栏也会立即同步移除该会话。确定继续吗？'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('取消')),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: Theme.of(ctx).colorScheme.error),
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('删除'),
          ),
        ],
      ),
    );
    if (ok != true) return;
    try {
      await widget.controller.deleteSession(session);
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('删除失败: $e')));
      }
    }
  }

  Future<void> _promptRename(BridgeSessionSummary session) async {
    final textCtrl = TextEditingController(text: session.title);
    final nextTitle = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('重命名会话'),
        content: TextField(
          controller: textCtrl,
          autofocus: true,
          decoration: const InputDecoration(border: OutlineInputBorder(), hintText: '输入新标题'),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('取消')),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, textCtrl.text.trim()),
            child: const Text('保存'),
          ),
        ],
      ),
    );
    textCtrl.dispose();
    if (nextTitle == null || nextTitle.isEmpty || nextTitle == session.title) return;
    try {
      await widget.controller.renameSession(session, nextTitle);
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('重命名失败: $e')));
      }
    }
  }

  void _showSessionActions(BridgeSessionSummary session) {
    showModalBottomSheet<void>(
      context: context,
      builder: (ctx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              leading: Icon(session.pinned ? Icons.push_pin_outlined : Icons.push_pin_rounded),
              title: Text(session.pinned ? '取消置顶（同步桌面）' : '置顶会话（同步桌面）'),
              onTap: () {
                Navigator.pop(ctx);
                widget.controller.togglePinSession(session);
              },
            ),
            ListTile(
              leading: const Icon(Icons.edit_rounded),
              title: const Text('重命名（同步桌面）'),
              onTap: () {
                Navigator.pop(ctx);
                _promptRename(session);
              },
            ),
            ListTile(
              leading: Icon(Icons.delete_outline_rounded, color: Theme.of(ctx).colorScheme.error),
              title: Text(
                '删除会话（同步桌面）',
                style: TextStyle(color: Theme.of(ctx).colorScheme.error),
              ),
              onTap: () {
                Navigator.pop(ctx);
                _confirmDelete(session);
              },
            ),
          ],
        ),
      ),
    );
  }

  String _formatTime(int epochMs) {
    if (epochMs <= 0) return '';
    final dt = DateTime.fromMillisecondsSinceEpoch(epochMs);
    final now = DateTime.now();
    if (dt.year == now.year && dt.month == now.month && dt.day == now.day) {
      return '${dt.hour.toString().padLeft(2, '0')}:${dt.minute.toString().padLeft(2, '0')}';
    }
    return '${dt.month}/${dt.day}';
  }

  @override
  Widget build(BuildContext context) {
    final c = widget.controller;
    final scheme = Theme.of(context).colorScheme;
    final hostName = c.hostConfig?.hostName ?? 'PC';

    final filteredSessions = c.sessions.where((s) {
      if (_selectedAgentId != null && s.agentId != _selectedAgentId) return false;
      if (_query.isNotEmpty) {
        final q = _query.toLowerCase();
        return s.title.toLowerCase().contains(q) || (s.cwd?.toLowerCase().contains(q) ?? false);
      }
      return true;
    }).toList();

    final wsMap = {for (final w in c.workspaces) w.id: w};
    final grouped = <String, List<BridgeSessionSummary>>{};
    for (final s in filteredSessions) {
      final key = (s.workspaceId != null && wsMap.containsKey(s.workspaceId))
          ? s.workspaceId!
          : '__other__';
      grouped.putIfAbsent(key, () => []).add(s);
    }

    // Preserve desktop workspace display order
    final orderedKeys = <String>[
      for (final w in c.workspaces)
        if (_query.isEmpty || (grouped[w.id]?.isNotEmpty ?? false)) w.id,
      if (grouped['__other__']?.isNotEmpty ?? false) '__other__',
    ];

    final statusColor = switch (c.status) {
      ConnectionStatus.connected => Colors.green,
      ConnectionStatus.connecting || ConnectionStatus.reconnecting => Colors.orange,
      ConnectionStatus.disconnected => Colors.red,
    };

    return Scaffold(
      appBar: AppBar(
        title: Row(
          children: [
            Container(
              width: 9,
              height: 9,
              decoration: BoxDecoration(color: statusColor, shape: BoxShape.circle),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                hostName,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(fontSize: 17, fontWeight: FontWeight.w600),
              ),
            ),
          ],
        ),
        actions: [
          IconButton(
            tooltip: '刷新',
            icon: const Icon(Icons.refresh_rounded),
            onPressed: () => c.refreshSnapshot(),
          ),
          PopupMenuButton<String>(
            onSelected: (value) {
              if (value == 'forget') {
                c.disconnect(forgetHost: true);
              }
            },
            itemBuilder: (_) => const [
              PopupMenuItem(value: 'forget', child: Text('断开并重新扫码配对')),
            ],
          ),
        ],
      ),
      body: Column(
        children: [
          if (c.pendingApprovals.isNotEmpty)
            Material(
              color: scheme.tertiaryContainer,
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
                child: Row(
                  children: [
                    Icon(Icons.shield_outlined, size: 18, color: scheme.onTertiaryContainer),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        '有 ${c.pendingApprovals.length} 个工具操作等待审批',
                        style: TextStyle(
                          color: scheme.onTertiaryContainer,
                          fontWeight: FontWeight.w600,
                          fontSize: 13,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 8, 12, 6),
            child: TextField(
              onChanged: (v) => setState(() => _query = v.trim()),
              decoration: InputDecoration(
                prefixIcon: const Icon(Icons.search_rounded, size: 20),
                hintText: '搜索会话',
                hintMaxLines: 1,
                isDense: true,
                filled: true,
                border: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(12),
                  borderSide: BorderSide.none,
                ),
              ),
            ),
          ),
          if (c.agents.length > 1)
            SizedBox(
              height: 40,
              child: ListView(
                scrollDirection: Axis.horizontal,
                padding: const EdgeInsets.symmetric(horizontal: 12),
                children: [
                  Padding(
                    padding: const EdgeInsets.only(right: 8),
                    child: FilterChip(
                      label: const Text('全部 Agent'),
                      selected: _selectedAgentId == null,
                      onSelected: (_) => setState(() => _selectedAgentId = null),
                    ),
                  ),
                  for (final agent in c.agents)
                    Padding(
                      padding: const EdgeInsets.only(right: 8),
                      child: FilterChip(
                        label: Text(agent.displayName),
                        selected: _selectedAgentId == agent.id,
                        onSelected: (_) => setState(() => _selectedAgentId = agent.id),
                      ),
                    ),
                ],
              ),
            ),
          Expanded(
            child: RefreshIndicator(
              onRefresh: () => c.refreshSnapshot(),
              child: orderedKeys.isEmpty
                  ? ListView(
                      children: const [
                        SizedBox(height: 120),
                        Center(child: Text('暂无会话，点击右下角 + 新建会话（桌面端将同步出现）')),
                      ],
                    )
                  : ListView.builder(
                      padding: const EdgeInsets.only(bottom: 84),
                      itemCount: orderedKeys.length,
                      itemBuilder: (context, idx) {
                        final key = orderedKeys[idx];
                        final ws = wsMap[key];
                        final items = grouped[key] ?? const [];
                        return Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Padding(
                              padding: const EdgeInsets.fromLTRB(16, 14, 8, 4),
                              child: Row(
                                children: [
                                  Icon(
                                    Icons.folder_outlined,
                                    size: 16,
                                    color: scheme.onSurfaceVariant,
                                  ),
                                  const SizedBox(width: 6),
                                  Expanded(
                                    child: Text(
                                      ws?.title ?? '未分组会话',
                                      style: TextStyle(
                                        fontSize: 13,
                                        fontWeight: FontWeight.w600,
                                        color: scheme.onSurfaceVariant,
                                      ),
                                      overflow: TextOverflow.ellipsis,
                                    ),
                                  ),
                                  if (ws != null)
                                    IconButton(
                                      icon: const Icon(Icons.add_rounded, size: 20),
                                      tooltip: '在此工作区新建会话',
                                      visualDensity: VisualDensity.compact,
                                      onPressed: () => _createNewSession(workspaceId: ws.id),
                                    ),
                                ],
                              ),
                            ),
                            for (final session in items)
                              Dismissible(
                                key: ValueKey(session.id),
                                direction: DismissDirection.endToStart,
                                confirmDismiss: (_) async {
                                  await _confirmDelete(session);
                                  return false;
                                },
                                background: Container(
                                  color: scheme.errorContainer,
                                  alignment: Alignment.centerRight,
                                  padding: const EdgeInsets.symmetric(horizontal: 20),
                                  child: Icon(Icons.delete_outline, color: scheme.onErrorContainer),
                                ),
                                child: ListTile(
                                  dense: false,
                                  leading: session.running
                                      ? const SizedBox(
                                          width: 20,
                                          height: 20,
                                          child: CircularProgressIndicator(strokeWidth: 2),
                                        )
                                      : Icon(
                                          session.pinned
                                              ? Icons.push_pin_rounded
                                              : Icons.chat_bubble_outline_rounded,
                                          size: 20,
                                          color: session.pinned
                                              ? scheme.primary
                                              : scheme.onSurfaceVariant,
                                        ),
                                  title: Text(
                                    session.title,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                  ),
                                  subtitle: Text(
                                    session.running ? '正在执行中...' : (session.cwd ?? session.agentId),
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      fontSize: 12,
                                      color: session.running
                                          ? scheme.primary
                                          : scheme.onSurfaceVariant,
                                    ),
                                  ),
                                  trailing: Text(
                                    _formatTime(session.updatedAt),
                                    style: TextStyle(
                                      fontSize: 11,
                                      color: scheme.onSurfaceVariant,
                                    ),
                                  ),
                                  onTap: () {
                                    Navigator.of(context).push(
                                      MaterialPageRoute(
                                        builder: (_) => ChatScreen(
                                          controller: c,
                                          session: session,
                                        ),
                                      ),
                                    );
                                  },
                                  onLongPress: () => _showSessionActions(session),
                                ),
                              ),
                          ],
                        );
                      },
                    ),
            ),
          ),
        ],
      ),
      floatingActionButton: FloatingActionButton.extended(
        onPressed: _creating ? null : () => _createNewSession(),
        icon: const Icon(Icons.add_comment_rounded),
        label: const Text('新建会话'),
      ),
    );
  }
}
