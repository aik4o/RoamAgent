import 'package:flutter/material.dart';
import '../models/bridge_models.dart';
import '../services/bridge_controller.dart';
import 'codex_queue.dart';

class ChatScreen extends StatefulWidget {
  final BridgeController controller;
  final BridgeSessionSummary session;

  const ChatScreen({
    super.key,
    required this.controller,
    required this.session,
  });

  @override
  State<ChatScreen> createState() => _ChatScreenState();
}

class _ChatScreenState extends State<ChatScreen> {
  final _input = TextEditingController();
  final _scroll = ScrollController();
  bool _loadingInitial = true;
  bool _sending = false;
  String? _loadError;

  @override
  void initState() {
    super.initState();
    _scroll.addListener(_onScroll);
    _initSession();
  }

  Future<void> _initSession() async {
    try {
      await widget.controller.openSession(widget.session);
      if (mounted) {
        setState(() => _loadingInitial = false);
        WidgetsBinding.instance.addPostFrameCallback((_) => _jumpToBottom());
      }
    } catch (e) {
      if (mounted) {
        setState(() {
          _loadingInitial = false;
          _loadError = e.toString();
        });
      }
    }
  }

  void _onScroll() {
    if (!_scroll.hasClients) return;
    if (_scroll.position.pixels <= 120) {
      widget.controller.loadOlderMessages(widget.session);
    }
  }

  void _jumpToBottom() {
    if (!_scroll.hasClients) return;
    _scroll.jumpTo(_scroll.position.maxScrollExtent);
  }

  Future<void> _send() async {
    final text = _input.text.trim();
    if (text.isEmpty || _sending) return;
    _input.clear();
    setState(() => _sending = true);
    try {
      await widget.controller.sendMessage(
        widget.session, text,
        confirmDesktopSettings: () async => mounted && await confirmCodexQueue(context),
        onQueued: () { if (mounted) showCodexQueued(context); },
      );
      WidgetsBinding.instance.addPostFrameCallback((_) => _jumpToBottom());
    } catch (e) {
      _input.text = text;
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('发送失败: $e')));
      }
    } finally {
      if (mounted) setState(() => _sending = false);
    }
  }

  @override
  void dispose() {
    widget.controller.closeSession(widget.session);
    _scroll.dispose();
    _input.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final c = widget.controller;
    final liveSession = c.sessions.cast<BridgeSessionSummary?>().firstWhere(
          (s) => s?.id == widget.session.id,
          orElse: () => widget.session,
        )!;
    final messages = c.messagesFor(liveSession.id);
    final stream = c.activeStreamFor(liveSession.id);
    final hasMore = c.hasMoreFor(liveSession.id);
    final loadingOlder = c.isLoadingOlderFor(liveSession.id);
    final approvals = c.approvalsFor(liveSession.id);

    final totalCount = messages.length + (hasMore ? 1 : 0) + (stream != null ? 1 : 0);

    return Scaffold(
      appBar: AppBar(
        title: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              liveSession.title,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w600),
            ),
            Text(
              liveSession.running ? '运行中 · 桌面端实时同步' : (liveSession.cwd ?? '已同步'),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 11,
                color: Theme.of(context).colorScheme.onSurfaceVariant,
              ),
            ),
          ],
        ),
        actions: [
          if (liveSession.running)
            IconButton(
              tooltip: '停止生成',
              icon: const Icon(Icons.stop_circle_outlined),
              onPressed: () => c.cancelSession(liveSession),
            ),
        ],
      ),
      body: Column(
        children: [
          for (final approval in approvals)
            _ApprovalBanner(
              approval: approval,
              onDecide: (allow) => c.respondApproval(approval, allow),
            ),
          Expanded(
            child: _loadingInitial
                ? const Center(child: CircularProgressIndicator())
                : _loadError != null
                    ? Center(child: Text('加载失败: $_loadError'))
                    : messages.isEmpty && stream == null
                        ? const Center(child: Text('发送消息开始对话，电脑端界面将同步刷新'))
                        : ListView.builder(
                            controller: _scroll,
                            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 12),
                            itemCount: totalCount,
                            itemBuilder: (context, index) {
                              var cursor = index;
                              if (hasMore) {
                                if (cursor == 0) {
                                  return Padding(
                                    padding: const EdgeInsets.symmetric(vertical: 8),
                                    child: Center(
                                      child: loadingOlder
                                          ? const SizedBox(
                                              width: 20,
                                              height: 20,
                                              child: CircularProgressIndicator(strokeWidth: 2),
                                            )
                                          : TextButton(
                                              onPressed: () => c.loadOlderMessages(liveSession),
                                              child: const Text('加载更早的消息'),
                                            ),
                                    ),
                                  );
                                }
                                cursor -= 1;
                              }
                              if (cursor < messages.length) {
                                final msg = messages[cursor];
                                return _MessageBubble(
                                  message: msg,
                                  onExpand: () => c.expandMessageDetail(liveSession, msg.seq),
                                );
                              }
                              return ListenableBuilder(
                                listenable: stream!,
                                builder: (_, _) => _StreamingBubble(buffer: stream),
                              );
                            },
                          ),
          ),
          SafeArea(
            top: false,
            child: Container(
              padding: const EdgeInsets.fromLTRB(12, 8, 12, 10),
              decoration: BoxDecoration(
                color: Theme.of(context).colorScheme.surface,
                border: Border(
                  top: BorderSide(color: Theme.of(context).dividerColor.withValues(alpha: 0.4)),
                ),
              ),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.end,
                children: [
                  Expanded(
                    child: TextField(
                      controller: _input,
                      minLines: 1,
                      maxLines: 5,
                      textInputAction: TextInputAction.newline,
                      decoration: InputDecoration(
                        hintText: '输入消息',
                        hintMaxLines: 1,
                        filled: true,
                        isDense: true,
                        contentPadding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
                        border: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(20),
                          borderSide: BorderSide.none,
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  if (liveSession.running)
                    IconButton.filledTonal(
                      onPressed: () => c.cancelSession(liveSession),
                      icon: const Icon(Icons.stop_rounded),
                    )
                  else
                    IconButton.filled(
                      onPressed: _sending ? null : _send,
                      icon: const Icon(Icons.arrow_upward_rounded),
                    ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _MessageBubble extends StatelessWidget {
  final BridgeMessage message;
  final VoidCallback onExpand;

  const _MessageBubble({required this.message, required this.onExpand});

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final isUser = message.role == 'user';
    final isTool = message.role == 'tool';

    if (isUser) {
      final text = message.blocks.map((b) => b.text).join('\n');
      return Align(
        alignment: Alignment.centerRight,
        child: Container(
          margin: const EdgeInsets.only(bottom: 10, left: 48),
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
          decoration: BoxDecoration(
            color: scheme.primary,
            borderRadius: BorderRadius.circular(16),
          ),
          child: SelectableText(
            text,
            style: TextStyle(color: scheme.onPrimary, fontSize: 15, height: 1.45),
          ),
        ),
      );
    }

    return Align(
      alignment: Alignment.centerLeft,
      child: Container(
        margin: const EdgeInsets.only(bottom: 10, right: 20),
        padding: const EdgeInsets.all(12),
        decoration: BoxDecoration(
          color: isTool
              ? scheme.surfaceContainerHighest.withValues(alpha: 0.45)
              : scheme.surfaceContainerHigh,
          borderRadius: BorderRadius.circular(14),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            for (final block in message.blocks) _buildBlock(context, block),
            if (message.interrupted)
              Padding(
                padding: const EdgeInsets.only(top: 6),
                child: Text(
                  '已中断',
                  style: TextStyle(fontSize: 11, color: scheme.error),
                ),
              ),
          ],
        ),
      ),
    );
  }

  Widget _buildBlock(BuildContext context, MessageBlock block) {
    final scheme = Theme.of(context).colorScheme;
    switch (block.type) {
      case 'reasoning':
        return ExpansionTile(
          tilePadding: EdgeInsets.zero,
          dense: true,
          title: Text(
            '思考过程 (${block.text.length} 字)',
            style: TextStyle(fontSize: 12, color: scheme.onSurfaceVariant),
          ),
          children: [
            Container(
              width: double.infinity,
              padding: const EdgeInsets.all(8),
              decoration: BoxDecoration(
                color: scheme.surface.withValues(alpha: 0.6),
                borderRadius: BorderRadius.circular(8),
              ),
              child: SelectableText(
                block.text,
                style: TextStyle(fontSize: 12, color: scheme.onSurfaceVariant, height: 1.4),
              ),
            ),
          ],
        );
      case 'tool_call':
        return ExpansionTile(
          tilePadding: EdgeInsets.zero,
          dense: true,
          leading: const Icon(Icons.build_outlined, size: 16),
          title: Text('调用工具: ${block.name}', style: const TextStyle(fontSize: 13)),
          children: [
            SelectableText(
              block.text,
              style: const TextStyle(fontFamily: 'monospace', fontSize: 12),
            ),
            if (block.truncated)
              Align(
                alignment: Alignment.centerLeft,
                child: TextButton(onPressed: onExpand, child: const Text('展开完整参数')),
              ),
          ],
        );
      case 'tool_result':
        return ExpansionTile(
          tilePadding: EdgeInsets.zero,
          dense: true,
          leading: Icon(
            block.isError ? Icons.error_outline : Icons.check_circle_outline,
            size: 16,
            color: block.isError ? scheme.error : Colors.green,
          ),
          title: Text(
            '工具结果${block.name.isNotEmpty ? ": ${block.name}" : ""}'
            '${block.truncated ? " (${block.totalChars} 字)" : ""}',
            style: const TextStyle(fontSize: 13),
          ),
          children: [
            Container(
              width: double.infinity,
              padding: const EdgeInsets.all(8),
              decoration: BoxDecoration(
                color: scheme.surface.withValues(alpha: 0.7),
                borderRadius: BorderRadius.circular(8),
              ),
              child: SelectableText(
                block.text,
                style: const TextStyle(fontFamily: 'monospace', fontSize: 12),
              ),
            ),
            if (block.truncated)
              Align(
                alignment: Alignment.centerLeft,
                child: TextButton(
                  onPressed: onExpand,
                  child: Text('按需加载完整输出 (${block.totalChars} 字)'),
                ),
              ),
          ],
        );
      default:
        return Padding(
          padding: const EdgeInsets.symmetric(vertical: 2),
          child: SelectableText(
            block.text,
            style: const TextStyle(fontSize: 15, height: 1.5),
          ),
        );
    }
  }
}

class _StreamingBubble extends StatelessWidget {
  final ActiveStreamBuffer buffer;

  const _StreamingBubble({required this.buffer});

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final reasoning = buffer.reasoning.toString();
    final text = buffer.text.toString();
    return Align(
      alignment: Alignment.centerLeft,
      child: Container(
        margin: const EdgeInsets.only(bottom: 10, right: 20),
        padding: const EdgeInsets.all(12),
        decoration: BoxDecoration(
          color: scheme.surfaceContainerHigh,
          borderRadius: BorderRadius.circular(14),
          border: Border.all(color: scheme.primary.withValues(alpha: 0.35)),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (reasoning.isNotEmpty)
              Padding(
                padding: const EdgeInsets.only(bottom: 6),
                child: Text(
                  '思考中: $reasoning',
                  style: TextStyle(fontSize: 12, color: scheme.onSurfaceVariant),
                ),
              ),
            Text(
              text.isEmpty ? '正在生成...' : '$text▍',
              style: const TextStyle(fontSize: 15, height: 1.5),
            ),
          ],
        ),
      ),
    );
  }
}

class _ApprovalBanner extends StatelessWidget {
  final PendingApproval approval;
  final void Function(bool allow) onDecide;

  const _ApprovalBanner({required this.approval, required this.onDecide});

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(12),
      color: scheme.tertiaryContainer,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            '请求审批: ${approval.toolName}',
            style: TextStyle(
              fontWeight: FontWeight.bold,
              color: scheme.onTertiaryContainer,
            ),
          ),
          if (approval.reason != null && approval.reason!.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(top: 4),
              child: Text(
                approval.reason!,
                style: TextStyle(fontSize: 12, color: scheme.onTertiaryContainer),
              ),
            ),
          const SizedBox(height: 8),
          Row(
            mainAxisAlignment: MainAxisAlignment.end,
            children: [
              OutlinedButton(
                onPressed: () => onDecide(false),
                child: const Text('拒绝'),
              ),
              const SizedBox(width: 8),
              FilledButton(
                onPressed: () => onDecide(true),
                child: const Text('允许本次'),
              ),
            ],
          ),
        ],
      ),
    );
  }
}
