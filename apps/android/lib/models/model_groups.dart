import 'session_options.dart';

const _labels = {
  'none': '关闭',
  'minimal': '最低',
  'low': '低',
  'medium': '中',
  'high': '高',
  'xhigh': '极高',
  'max': '最大',
  'ultra': '超高',
  'persistent': '持续',
};

String effortLabel(String id) {
  final key = id.toLowerCase();
  if (key == 'ex') return 'EX';
  final name = _labels[key];
  if (name == null) return id;
  final english = key == 'xhigh'
      ? 'XHigh'
      : key[0].toUpperCase() + key.substring(1);
  return '$name · $english';
}

// Some providers encode effort in distinct opaque model IDs. Only fold known
// label suffixes with siblings. Never rebuild an ID from the visible text.
final _suffix = RegExp(
  r'^(.+?)(?:\s*[(（\[]|\s+|\s*[-_:·]\s*)(minimal|low|medium|high|x[- ]?high|extra[- ]?high|ex|max|ultra|persistent|最低|低|中|高|极高|超高|最大)[)）\]]?$',
  caseSensitive: false,
);

typedef _Family = (String?, String, String);

(_Family, String)? _variant(SessionChoice model) {
  final match = _suffix.firstMatch(model.label.trim());
  if (match == null || model.supportedEfforts.isNotEmpty) return null;
  var level = match[2]!.toLowerCase().replaceAll(RegExp('[- ]'), '');
  if (level == 'extrahigh') level = 'xhigh';
  for (final entry in _labels.entries) {
    if (entry.value == level) level = entry.key;
  }
  final path = model.value;
  final namespace = path.substring(0, path.lastIndexOf('/') + 1);
  return ((model.provider, namespace, match[1]!.trim()), level);
}

class ModelGroup {
  final String label;
  final SessionChoice model;
  final Map<String, SessionChoice> levels;

  const ModelGroup(this.label, this.model, this.levels);

  String? selectedLevel(SessionChoice? current) =>
      levels.entries.where((e) => e.value.matches(current)).firstOrNull?.key;

  bool contains(SessionChoice? current) =>
      model.matches(current) || selectedLevel(current) != null;

  static List<ModelGroup> group(List<SessionChoice> models) {
    final unique = <(String?, String), SessionChoice>{};
    for (final model in models) {
      unique[(model.provider, model.value)] = model;
    }
    final variants = <_Family, Map<String, SessionChoice>>{};
    final ambiguous = <_Family>{};
    for (final model in unique.values) {
      final variant = _variant(model);
      if (variant == null) continue;
      final (family, level) = variant;
      final levels = variants[family] ??= {};
      if (levels.containsKey(level)) ambiguous.add(family);
      levels[level] = model;
    }
    final result = <ModelGroup>[];
    for (final model in unique.values) {
      final family = _variant(model)?.$1;
      final levels = variants[family];
      if (family != null &&
          levels != null &&
          levels.length > 1 &&
          !ambiguous.contains(family)) {
        if (levels.values.first == model) {
          result.add(ModelGroup(family.$3, model, levels));
        }
        continue;
      }
      result.add(
        ModelGroup(model.label, model, {
          for (final level in model.supportedEfforts)
            level: SessionChoice(
              OptionKind.model,
              model.value,
              '${model.label} · ${effortLabel(level)}',
              provider: model.provider,
              effort: level,
            ),
        }),
      );
    }
    return result;
  }
}
