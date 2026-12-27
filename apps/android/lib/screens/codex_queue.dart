import 'package:flutter/material.dart';

Future<bool> confirmCodexQueue(BuildContext context) async {
  if (!context.mounted) return false;
  return await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text('沿用原对话设置排队？'),
          content: const Text(
            '另一个 Codex 客户端正在使用这条对话。本条消息将使用它的模型、思考强度、持续模式、Fast 和权限，可能与手机选择的不同。手机暂存的设置会保留。',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('使用原设置排队'),
            ),
          ],
        ),
      ) ??
      false;
}

void showCodexQueued(BuildContext context) {
  if (!context.mounted) return;
  ScaffoldMessenger.of(context).showSnackBar(
    const SnackBar(content: Text('已加入原 Codex 对话队列，等待原客户端处理。无需重发。')),
  );
}
