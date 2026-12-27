enum OptionKind { model, permission }

class SessionChoice {
  final OptionKind kind;
  final String value;
  final String label;
  final String? provider;
  final String? description;
  final bool recommended;

  const SessionChoice(
    this.kind,
    this.value,
    this.label, {
    this.provider,
    this.description,
    this.recommended = false,
  });

  bool matches(SessionChoice? other) =>
      other != null &&
      kind == other.kind &&
      value == other.value &&
      provider == other.provider;

  Map<String, dynamic> get request => kind == OptionKind.permission
      ? {'preset': value, 'confirmed': true}
      : {'model': value, 'provider': provider};

  bool matchesReceipt(Map<String, dynamic> data) {
    if (kind == OptionKind.permission) return data['preset'] == value;
    final selected = data['selected'];
    return selected is Map &&
        selected['model'] == value &&
        selected['provider'] == provider;
  }
}

class SessionOptions {
  final List<SessionChoice> models;
  final List<SessionChoice> permissions;
  final SessionChoice? model;
  final SessionChoice? permission;
  final String? modelError;
  final String? permissionError;
  final bool modelDeferred;
  final bool permissionDeferred;

  const SessionOptions({
    required this.models,
    required this.permissions,
    this.model,
    this.permission,
    this.modelError,
    this.permissionError,
    this.modelDeferred = false,
    this.permissionDeferred = false,
  });

  factory SessionOptions.fromJson(Map<String, dynamic> json) {
    final models = <SessionChoice>[];
    final permissions = <SessionChoice>[];
    for (final row in (json['models'] as List? ?? const []).whereType<Map>()) {
      final id = row['model'];
      final provider = row['provider'];
      if (id is! String ||
          id.isEmpty ||
          provider is! String ||
          provider.isEmpty) {
        continue;
      }
      models.add(
        SessionChoice(
          OptionKind.model,
          id,
          row['label'] as String? ?? id,
          provider: provider,
          recommended: row['recommended'] == true,
        ),
      );
    }
    for (final row
        in (json['permissions'] as List? ?? const []).whereType<Map>()) {
      final value = row['value'];
      if (value is! String || value.isEmpty || value == 'custom') continue;
      permissions.add(
        SessionChoice(
          OptionKind.permission,
          value,
          row['name'] as String? ?? value,
          description: row['description'] as String?,
        ),
      );
    }
    final current = json['current'];
    final id = current is Map ? current['model'] : null;
    return SessionOptions(
      models: models,
      permissions: permissions,
      model: id is String && current is Map
          ? SessionChoice(
              OptionKind.model,
              id,
              id,
              provider: current['provider'] as String?,
            )
          : null,
      permission: permissions
          .where((p) => p.value == json['permission'])
          .firstOrNull,
      modelError: json['modelError'] as String?,
      permissionError: json['permissionError'] as String?,
      modelDeferred: json['modelDeferred'] == true,
      permissionDeferred: json['permissionDeferred'] == true,
    );
  }
}
