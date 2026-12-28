import 'dart:async';
import 'dart:convert';

import '../models/bridge_models.dart';

enum AlertKind {
  completed('对话已完成'),
  question('有问题等你回答'),
  approval('有操作等你审批'),
  interrupted('对话已中断');

  final String title;
  const AlertKind(this.title);
}

typedef AlertTarget = ({String host, String agent, String session, String? parent});

String encodeTarget(AlertTarget target) =>
    jsonEncode([target.host, target.agent, target.session, target.parent]);

AlertTarget? parseTarget(String? raw) {
  if (raw == null) return null;
  try {
    if (jsonDecode(raw) case [String host, String agent, String session, String? parent]) {
      if (host.isNotEmpty && agent.isNotEmpty && session.isNotEmpty) {
        return (host: host, agent: agent, session: session, parent: parent);
      }
    }
  } on FormatException {
    return null;
  }
  return null;
}

// One turn may arrive as a status frame, a list update and a final message.
// Wait briefly for a more specific reason before announcing success.
class ConversationAlerts {
  void Function(AlertTarget, AlertKind)? onAlert;
  final _running = <AlertTarget>{};
  final _finished = <AlertTarget>{};
  final _turns = <(AlertTarget, String)>{};
  final _questions = <AlertTarget, String>{};
  final _approvals = <String, AlertTarget>{};
  final _pending = <AlertTarget, Timer>{};

  void status(AlertTarget target, bool running) {
    if (running) {
      if (_running.add(target)) {
        _pending.remove(target)?.cancel();
        _finished.remove(target);
        _questions.remove(target);
      }
    } else if (_running.remove(target) && !_finished.contains(target)) {
      _pending[target] = Timer(const Duration(milliseconds: 650), () {
        _pending.remove(target);
        if (!_approvals.containsValue(target) && !_questions.containsKey(target)) {
          _finished.add(target);
          onAlert?.call(target, AlertKind.completed);
        }
      });
    }
  }

  void interrupt(AlertTarget target) {
    _pending.remove(target)?.cancel();
    _running.remove(target);
    _questions.remove(target);
    if (_finished.add(target)) onAlert?.call(target, AlertKind.interrupted);
  }

  void result(AlertTarget target, String? turn, {required bool interrupted}) {
    if (turn != null && turn.isNotEmpty) {
      if (!_turns.add((target, turn))) return;
      if (_turns.length > 256) _turns.remove(_turns.first);
      // A desktop-owned turn may never have sent a running frame.
      if (!_running.contains(target) && !_pending.containsKey(target) &&
          _turns.any((item) => item.$1 == target && item.$2 != turn)) {
        _finished.remove(target);
      }
    }
    if (interrupted) return interrupt(target);
    if (_finished.contains(target)) return;
    _questions.remove(target);
    _running.add(target);
    _pending.remove(target)?.cancel();
    status(target, false);
  }

  void question(AlertTarget target, String key, {bool approval = false}) {
    if (_questions[target] == key) return;
    _finished.remove(target);
    _questions[target] = key;
    onAlert?.call(target, approval ? AlertKind.approval : AlertKind.question);
  }

  void approval(AlertTarget target, String id) {
    if (id.isEmpty || _approvals[id] == target) return;
    _approvals[id] = target;
    onAlert?.call(target, AlertKind.approval);
  }

  void resolve(String id) => _approvals.remove(id);

  void reconcileApprovals(Set<String> ids) =>
      _approvals.removeWhere((key, _) => !ids.contains(key));

  void message(AlertTarget target, BridgeMessage message) {
    if (message.interrupted) return interrupt(target);
    for (final block in message.blocks) {
      if (block.type == 'user_question' && !block.answered) {
        question(target, block.callId.isEmpty ? 'seq-${message.seq}' : block.callId);
      } else if (block.type == 'tool_result' || block.answered) {
        if (block.callId == _questions[target]) _questions.remove(target);
      }
    }
  }

  void remove(AlertTarget target) {
    _turns.removeWhere((item) => item.$1 == target);
    _pending.remove(target)?.cancel();
    _questions.remove(target);
    _approvals.removeWhere((_, item) => item == target);
    _running.remove(target);
    _finished.remove(target);
  }

  void reset() {
    for (final timer in _pending.values) {
      timer.cancel();
    }
    _pending.clear();
    _running.clear();
    _turns.clear();
    _finished.clear();
    _questions.clear();
    _approvals.clear();
  }
}
