import 'package:flutter/material.dart';

class ConversationComposer extends StatelessWidget {
  const ConversationComposer({
    super.key,
    required this.expanded,
    required this.editor,
    required this.attach,
    required this.voice,
    required this.send,
  });
  final bool expanded;
  final Widget editor, attach, voice, send;
  @override
  Widget build(BuildContext context) {
    // The keyed editor stays under the same Row while the IME is composing.
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Row(
          crossAxisAlignment: CrossAxisAlignment.end,
          children: [
            if (!expanded) attach,
            Expanded(key: const ValueKey('message-editor'), child: editor),
            if (!expanded) ...[
              const SizedBox(width: 4),
              voice,
              const SizedBox(width: 4),
              send,
            ],
          ],
        ),
        if (expanded)
          Padding(
            padding: const EdgeInsets.only(top: 4),
            child: Row(
              children: [
                attach,
                const Spacer(),
                voice,
                const SizedBox(width: 6),
                send,
              ],
            ),
          ),
      ],
    );
  }
}

class ConversationDetails extends StatelessWidget {
  const ConversationDetails({
    super.key,
    required this.title,
    required this.host,
    required this.software,
    this.project,
    this.path,
    required this.allowSwitch,
    required this.allowOptions,
    this.personalChat = false,
    this.draftModel,
    this.draftPermission,
  });
  final String title, host, software;
  final String? project, path, draftModel, draftPermission;
  final bool allowSwitch, allowOptions;
  final bool personalChat;
  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final folder = path
        ?.split(RegExp(r'[/\\]'))
        .where((s) => s.isNotEmpty)
        .lastOrNull;
    Widget field(
      IconData icon,
      String label,
      String value, {
      String? action,
      String? detail,
    }) => Padding(
      padding: const EdgeInsets.symmetric(vertical: 9),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.only(top: 4),
            child: Icon(icon, size: 21, color: theme.colorScheme.primary),
          ),
          const SizedBox(width: 14),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  label,
                  style: theme.textTheme.labelMedium?.copyWith(
                    color: theme.colorScheme.onSurfaceVariant,
                  ),
                ),
                const SizedBox(height: 3),
                SelectableText(value, style: theme.textTheme.titleMedium),
                if (detail != null && detail.isNotEmpty && detail != value)
                  SelectableText(detail, style: theme.textTheme.bodySmall),
              ],
            ),
          ),
          if (allowSwitch && action != null)
            TextButton(
              onPressed: () => Navigator.pop(context, action),
              child: const Text('切换'),
            ),
        ],
      ),
    );
    Widget option(IconData icon, String label, String action, String? draft) =>
        ListTile(
          contentPadding: EdgeInsets.zero,
          minLeadingWidth: 21,
          horizontalTitleGap: 14,
          leading: Icon(icon, size: 21),
          iconColor: theme.colorScheme.primary,
          title: Text(label),
          subtitle: draft == null ? null : Text('首条消息使用 · $draft'),
          trailing: const Icon(Icons.chevron_right_rounded),
          enabled: allowOptions,
          onTap: allowOptions ? () => Navigator.pop(context, action) : null,
        );
    return SafeArea(
      top: false,
      child: SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(24, 0, 24, 24),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              '对话详情',
              style: theme.textTheme.labelLarge?.copyWith(
                color: theme.colorScheme.primary,
              ),
            ),
            const SizedBox(height: 8),
            SelectableText(
              title,
              style: theme.textTheme.titleLarge?.copyWith(
                fontWeight: FontWeight.w600,
              ),
            ),
            const Divider(height: 28),
            field(Icons.computer_outlined, '主机', host),
            field(
              Icons.smart_toy_outlined,
              '软件',
              software.isEmpty ? '未连接' : software,
              action: 'agent',
            ),
            if (!personalChat) field(
              Icons.folder_outlined,
              '项目',
              project ?? folder ?? '未分组',
              detail: path,
              action: 'project',
            ),
            if (!personalChat) ...[
              const Divider(height: 20),
              option(Icons.auto_awesome_outlined, '模型与思考强度', 'model', draftModel),
              option(Icons.shield_outlined, '对话权限', 'permission', draftPermission),
            ],
          ],
        ),
      ),
    );
  }
}
