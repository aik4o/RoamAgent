import 'dart:async';
import 'package:flutter/material.dart';

// A local preview never enters the server-sequenced transcript or paging cursor.
class SendFeedback {
  SendFeedback(this.draftKey, this.preview, this.beforeSeq);
  String? draftKey;
  final String preview;
  final int beforeSeq;
  bool queued = false;
  bool cancelled = false;
  Completer<bool>? confirmation;

  void decide(bool allow) {
    final waiting = confirmation;
    if (waiting == null) return;
    confirmation = null;
    cancelled = !allow;
    waiting.complete(allow);
  }
}

class SendFeedbackBar extends StatelessWidget {
  const SendFeedbackBar({super.key, required this.feedback, required this.onDecide});
  final SendFeedback feedback;
  final ValueChanged<bool> onDecide;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final confirm = feedback.confirmation != null;
    final label = confirm ? '沿用电脑设置排队？' : feedback.queued ? '已排队' : '发送中';
    return Semantics(
      liveRegion: true,
      child: Container(
        margin: const EdgeInsets.only(bottom: 6),
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
        decoration: BoxDecoration(
          color: confirm ? colors.primaryContainer.withValues(alpha: 0.48) : colors.surfaceContainerLow,
          borderRadius: BorderRadius.circular(12),
        ),
        child: DefaultTextStyle(
          style: theme.textTheme.bodySmall!.copyWith(
            color: confirm ? colors.onSurface : colors.onSurfaceVariant,
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(children: [
                Icon(confirm ? Icons.tune_rounded : feedback.queued
                    ? Icons.schedule_rounded : Icons.arrow_upward_rounded,
                    size: 16, color: colors.primary),
                const SizedBox(width: 6),
                Text(label, style: const TextStyle(fontWeight: FontWeight.w600)),
                const SizedBox(width: 10),
                Expanded(child: Text(feedback.preview, maxLines: 1, overflow: TextOverflow.ellipsis)),
              ]),
              if (confirm) ...[
                const SizedBox(height: 4),
                const Text('电脑正在使用这条对话。本条将沿用电脑的模型、思考强度、持续模式、Fast 和权限。手机设置会保留。'),
                Wrap(
                  alignment: WrapAlignment.end,
                  spacing: 8,
                  children: [
                    TextButton(onPressed: () => onDecide(false), child: const Text('取消')),
                    FilledButton(onPressed: () => onDecide(true), child: const Text('仅本条沿用')),
                  ],
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}
