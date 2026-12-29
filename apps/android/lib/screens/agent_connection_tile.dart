import 'package:flutter/material.dart';
import '../models/bridge_models.dart';

class AgentConnectionTile extends StatefulWidget {
  final HostAgentInfo agent;
  final bool enabled;
  final Future<void> Function(String) onChange;
  final Future<String> Function() onLaunch;

  const AgentConnectionTile({
    super.key,
    required this.agent,
    required this.enabled,
    required this.onChange,
    required this.onLaunch,
  });

  @override
  State<AgentConnectionTile> createState() => _AgentConnectionTileState();
}

class _AgentConnectionTileState extends State<AgentConnectionTile> {
  bool busy = false;

  Future<void> _apply(String? mode) async {
    if (busy || !widget.enabled) return;
    setState(() => busy = true);
    try {
      if (mode == null) {
        final result = await widget.onLaunch();
        if (mounted) {
          ScaffoldMessenger.of(
            context,
          ).showSnackBar(SnackBar(content: Text(result)));
        }
      } else {
        await widget.onChange(mode);
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text('连接设置失败：$e')));
      }
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final a = widget.agent;
    final scheme = Theme.of(context).colorScheme;
    final status = !a.enabled
        ? '已关闭'
        : a.connected
        ? '在线'
        : a.installed
        ? '未连接'
        : '未检测到';
    final hint = switch (a.id) {
      'codex' => '桌面和 CLI 共用对话库。合并时按对话 ID 去重。',
      'dot' => '用电脑上已登录的 ChatGPT 查看个人 Dot 主对话，支持文字续聊。',
      'deepseek-harness' => '共用对话库，一次只连接一端。CLI 在后台运行 dsh，无需打开桌面。',
      'antigravity-cli' => '使用 agy 的独立对话库，可与桌面端同时连接。',
      'claude-code' => '读取本机 Claude Code 记录，按对话 ID 续聊。',
      'pi' => '按本机 Pi 会话文件续聊，默认关闭工具。',
      'opencode' => '通过 ACP 连接本机 OpenCode，对话按 ID 去重。',
      'cursor' => '通过 ACP 连接 Cursor CLI。请先运行 cursor-agent login。仅同步 CLI 可见的对话。',
      'antigravity' => '使用反重力桌面端的对话和项目。',
      _ => '连接电脑上已安装的 Agent。',
    };
    const labels = {
      'desktop': '桌面端',
      'cli': 'CLI',
      'both': '桌面 + CLI',
      'off': '关闭',
    };
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  a.displayName,
                  style: Theme.of(context).textTheme.titleMedium,
                ),
              ),
              const SizedBox(width: 8),
              if (busy)
                const SizedBox.square(
                  dimension: 18,
                  child: CircularProgressIndicator(strokeWidth: 2),
                )
              else
                Text(
                  status,
                  style: TextStyle(
                    color: a.connected
                        ? scheme.primary
                        : scheme.onSurfaceVariant,
                  ),
                ),
            ],
          ),
          const SizedBox(height: 4),
          Text(
            hint,
            style: TextStyle(fontSize: 12, color: scheme.onSurfaceVariant),
          ),
          if (a.connectionError != null && a.enabled && !a.connected)
            Text(
              a.connectionError!,
              style: TextStyle(color: scheme.error, fontSize: 12),
            ),
          if (a.connectionModes.isEmpty)
            const Text('已由电脑启动参数禁用')
          else
            Wrap(
              spacing: 6,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                for (final mode in a.connectionModes)
                  ChoiceChip(
                    label: Text(a.id == 'dot' && mode == 'desktop' ? '连接' : labels[mode] ?? mode),
                    selected: a.connectionMode == mode,
                    showCheckmark: false,
                    onSelected: busy || !widget.enabled
                        ? null
                        : (selected) {
                            if (selected) _apply(mode);
                          },
                  ),
                if (a.canLaunch)
                  TextButton(
                    onPressed: busy || !widget.enabled
                        ? null
                        : () => _apply(null),
                    child: Text(a.connectionMode == 'cli' || a.id == 'dot' ? '重连' : '启动'),
                  ),
              ],
            ),
        ],
      ),
    );
  }
}
