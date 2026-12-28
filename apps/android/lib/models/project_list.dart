import 'bridge_models.dart';

/// Agent-scoped project membership and order, shared by the drawer and picker.
class ProjectList {
  final byKey = <String, BridgeWorkspace>{};
  final _members = <(String, String), String>{};
  final _latest = <String, int>{};
  final _emptyDates = <String, int>{};
  final _names = <(String, String), int>{};
  late final List<String> keys;

  ProjectList(Iterable<BridgeWorkspace> workspaces, Iterable<BridgeSessionSummary> sessions,
      {String? agentId}) {
    for (final w in workspaces) {
      if (agentId != null && w.agentId != agentId) continue;
      byKey['${w.agentId}::${w.id}'] = w;
    }
    byKey.forEach((key, w) {
      _names.update((w.agentId, w.title), (n) => n + 1, ifAbsent: () => 1);
      for (final id in w.sessionIds) {
        _members[(w.agentId, id)] = key;
      }
      _emptyDates[key] = _timestamp(w.updatedAt) ?? _timestamp(w.createdAt) ?? 0;
    });
    for (final s in sessions) {
      if (s.attachedToThreadId != null || s.archived) continue;
      final key = keyOf(s);
      if (key != null && s.updatedAt > (_latest[key] ?? -1)) _latest[key] = s.updatedAt;
    }
    keys = byKey.keys.toList()..sort(_compare);
  }

  String? keyOf(BridgeSessionSummary session) {
    final key = '${session.agentId}::${session.workspaceId}';
    if (session.workspaceId != null && byKey.containsKey(key)) return key;
    return _members[(session.agentId, session.id)];
  }

  String label(BridgeWorkspace w) {
    if (_names[(w.agentId, w.title)] == 1 || w.path.isEmpty) return w.title;
    return '${w.title} · ${w.path}';
  }

  int _compare(String a, String b) {
    final first = _latest[a];
    final second = _latest[b];
    if ((first == null) != (second == null)) return first == null ? 1 : -1;
    final time = (second ?? _emptyDates[b]!).compareTo(first ?? _emptyDates[a]!);
    if (time != 0) return time;
    final name = byKey[a]!.title.compareTo(byKey[b]!.title);
    return name != 0 ? name : a.compareTo(b);
  }

  static int? _timestamp(String raw) {
    if (raw.isEmpty) return null;
    final value = int.tryParse(raw);
    if (value == null) return DateTime.tryParse(raw)?.millisecondsSinceEpoch;
    return value < 10000000000 ? value * 1000 : value;
  }
}
