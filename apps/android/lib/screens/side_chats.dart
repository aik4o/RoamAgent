import 'package:flutter/material.dart';
import '../models/bridge_models.dart';
import '../services/bridge_client.dart';
import '../services/bridge_controller.dart';

class SideChats extends StatefulWidget {
  const SideChats({
    super.key,
    required this.controller,
    required this.parent,
    required this.activeId,
    required this.onOpen,
    required this.tile,
  });

  final BridgeController controller;
  final BridgeSessionSummary parent;
  final String activeId;
  final ValueChanged<BridgeSessionSummary> onOpen;
  final Widget Function(BridgeSessionSummary) tile;

  @override
  State<SideChats> createState() => _SideChatsState();
}

class _SideChatsState extends State<SideChats> {
  bool _busy = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    _request();
  }

  Future<void> _request({bool create = false}) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final rows = await widget.controller.sideChats(widget.parent, create: create);
      if (mounted && create) widget.onOpen(rows.single);
    } catch (e) {
      if (mounted) {
        setState(() => _error = e is BridgeApiException ? e.message : '暂时无法连接电脑，请刷新侧边聊天');
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final parent = widget.parent;
    final inSide = widget.activeId != parent.id;
    final rows = widget.controller.sessions.where((s) =>
        s.agentId == parent.agentId && s.attachedToThreadId == parent.id).toList()
      ..sort((a, b) => b.updatedAt.compareTo(a.updatedAt));
    return ListView(
      padding: const EdgeInsets.fromLTRB(6, 0, 6, 16),
      children: [
        ListTile(
          dense: true,
          leading: Icon(inSide ? Icons.arrow_back_rounded : Icons.chat_bubble_outline_rounded, size: 18),
          minLeadingWidth: 18,
          title: Text(inSide ? '返回主对话' : '主对话'),
          subtitle: Text(parent.title, maxLines: 1, overflow: TextOverflow.ellipsis),
          onTap: () => widget.onOpen(parent),
          trailing: IconButton(
            tooltip: '刷新侧边聊天',
            onPressed: _busy ? null : () => _request(),
            icon: const Icon(Icons.refresh_rounded, size: 19),
          ),
        ),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
          child: FilledButton.tonalIcon(
            onPressed: _busy ? null : () => _request(create: true),
            icon: const Icon(Icons.add_rounded, size: 18),
            label: const Text('新建侧边聊天'),
          ),
        ),
        if (_busy) const LinearProgressIndicator(minHeight: 2),
        if (_error != null || (!_busy && rows.isEmpty))
          Padding(
            padding: const EdgeInsets.all(14),
            child: Text(
              _error ?? '还没有侧边聊天。新建后会沿用主对话的上下文。',
              style: Theme.of(context).textTheme.bodySmall,
            ),
          ),
        for (final row in rows) widget.tile(row),
      ],
    );
  }
}
