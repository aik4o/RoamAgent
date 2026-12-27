import 'package:flutter/material.dart';

enum ChatCommand {
  model('model', '切换模型', Icons.auto_awesome_outlined),
  permissions('permissions', '对话权限', Icons.shield_outlined),
  image('image', '选择图片', Icons.photo_library_outlined),
  file('file', '添加文件', Icons.attach_file),
  newChat('new', '新建对话', Icons.add_comment_outlined),
  project('project', '切换项目', Icons.folder_open),
  agent('agent', '切换 Agent', Icons.swap_horiz),
  stop('stop', '停止生成', Icons.stop_circle_outlined);

  const ChatCommand(this.key, this.label, this.icon);
  final String key;
  final String label;
  final IconData icon;

  static List<ChatCommand> matches(String input, {required bool running}) {
    if (!input.startsWith('/') || input.contains(RegExp(r'[\s/]'), 1)) {
      return [];
    }
    final prefix = input.substring(1).toLowerCase();
    return values
        .where(
          (c) =>
              (running ? c == stop : c != stop) &&
              (c.key.startsWith(prefix) ||
                  c.label.toLowerCase().contains(prefix)),
        )
        .toList();
  }
}

class SlashCommands extends StatelessWidget {
  final TextEditingController controller;
  final bool running;
  final ValueChanged<ChatCommand> onChoose;
  const SlashCommands({
    super.key,
    required this.controller,
    required this.running,
    required this.onChoose,
  });

  @override
  Widget build(BuildContext context) =>
      ValueListenableBuilder<TextEditingValue>(
        valueListenable: controller,
        builder: (context, input, _) {
          final commands = ChatCommand.matches(input.text, running: running);
          if (commands.isEmpty) return const SizedBox.shrink();
          final available =
              MediaQuery.sizeOf(context).height -
              MediaQuery.viewInsetsOf(context).bottom;
          return ConstrainedBox(
            constraints: BoxConstraints(
              maxHeight: (available - 270).clamp(48, 194).toDouble(),
            ),
            child: Material(
              color: Theme.of(context).colorScheme.surfaceContainerLow,
              borderRadius: BorderRadius.circular(14),
              clipBehavior: Clip.antiAlias,
              child: ListView.builder(
                shrinkWrap: true,
                primary: false,
                itemExtent: 46,
                itemCount: commands.length,
                itemBuilder: (context, i) {
                  final command = commands[i];
                  return InkWell(
                    onTap: () => onChoose(command),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 12),
                      child: Row(
                        children: [
                          Icon(command.icon, size: 19),
                          const SizedBox(width: 10),
                          Text(
                            '/${command.key}',
                            style: const TextStyle(fontWeight: FontWeight.w600),
                          ),
                          const SizedBox(width: 12),
                          Expanded(
                            child: Text(
                              command.label,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                          const Icon(Icons.north_west, size: 15),
                        ],
                      ),
                    ),
                  );
                },
              ),
            ),
          );
        },
      );
}
