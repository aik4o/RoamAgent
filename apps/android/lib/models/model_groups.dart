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
  'ex': '极高',
};

String effortLabel(String id) {
  return _labels[id.toLowerCase()] ?? id;
}

// Some providers encode effort in distinct opaque model IDs. Only fold known
// label suffixes with siblings. Never rebuild an ID from the visible text.
final _suffix = RegExp(
  r'^(.+?)(?:\s*[(（\[]|\s+|\s*[-_:·]\s*)(minimal|low|medium|high|x[- ]?high|extra[- ]?high|ex|max|ultra|最低|低|中|高|极高|超高|最大)[)）\]]?$',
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
      (model.provider == current?.provider && model.value == current?.value) ||
      selectedLevel(current) != null;

  bool get supportsPersistent => model.supportsPersistent ||
      (model.provider == 'codex' && model.supportedEfforts.contains('persistent'));

  bool get hasSwitches => supportsPersistent || model.supportsFast;

  SessionChoice configured(String? level, {required bool persistent, required bool fast}) {
    final base = levels[level] ?? model;
    if (!hasSwitches) return base;
    return SessionChoice(
      OptionKind.model,
      base.value,
      [
        label,
        if (level != null) effortLabel(level),
        if (supportsPersistent && persistent) '持续',
        if (model.supportsFast && fast) 'Fast',
      ].join(' · '),
      provider: base.provider,
      effort: base.effort,
      persistent: supportsPersistent ? persistent : null,
      fast: model.supportsFast ? fast : null,
      legacyPersistent: supportsPersistent && !model.supportsPersistent,
    );
  }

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
            if (level != 'persistent')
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
