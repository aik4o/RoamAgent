import 'package:flutter/material.dart';
import '../models/model_groups.dart';
import '../models/session_options.dart';
import '../services/bridge_client.dart';

class SessionOptionsSheet extends StatefulWidget {
  final String title;
  final OptionKind initialTab;
  final Future<SessionOptions> Function() load;
  final Future<void> Function(SessionChoice) select;
  final Map<OptionKind, SessionChoice> draft;

  const SessionOptionsSheet({
    super.key,
    required this.title,
    this.initialTab = OptionKind.model,
    required this.load,
    required this.select,
    this.draft = const {},
  });

  @override
  State<SessionOptionsSheet> createState() => _SessionOptionsSheetState();
}

class _SessionOptionsSheetState extends State<SessionOptionsSheet> {
  SessionOptions? _data;
  List<ModelGroup> _models = const [];
  late OptionKind _tab = widget.initialTab;
  final _selected = <OptionKind, SessionChoice>{};
  bool _busy = false;
  String? _error;
  String? _notice;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    setState(() {
      _busy = true;
      _error = null;
      _notice = null;
    });
    try {
      final data = await widget.load();
      if (!mounted) return;
      _data = data;
      _models = ModelGroup.group(data.models);
      _selected
        ..clear()
        ..addAll({
          if (data.model != null) OptionKind.model: data.model!,
          if (data.permission != null) OptionKind.permission: data.permission!,
          ...widget.draft,
        });
      if (data.models.isEmpty &&
          data.modelError == null &&
          data.permissions.isNotEmpty) {
        _tab = OptionKind.permission;
      }
    } catch (e) {
      _data = null;
      _models = const [];
      _selected.clear();
      _error = e is BridgeApiException && e.statusCode == 404
          ? '主机尚不支持对话设置，请更新 Hub 和对应插件。'
          : e.toString();
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _chooseModel(ModelGroup group) async {
    if (_busy) return;
    if (group.levels.isEmpty) return _pick(group.model);
    final level = group.selectedLevel(_selected[OptionKind.model]);
    final choice = await showModalBottomSheet<SessionChoice>(
      context: context,
      showDragHandle: true,
      isScrollControlled: true,
      useSafeArea: true,
      builder: (ctx) => SafeArea(
        child: ListView(
          shrinkWrap: true,
          children: [
            ListTile(
              title: const Text('思考强度'),
              subtitle: Text(group.label),
            ),
            for (final entry in group.levels.entries)
              ListTile(
                title: Text(effortLabel(entry.key)),
                selected: entry.key == level,
                trailing: entry.key == level
                    ? const Icon(Icons.check_circle_outline)
                    : entry.key == group.model.defaultEffort
                    ? const Text('默认')
                    : null,
                onTap: () => Navigator.pop(ctx, entry.value),
              ),
          ],
        ),
      ),
    );
    if (choice != null && mounted) await _pick(choice);
  }

  Future<void> _pick(SessionChoice item) async {
    if (_busy) return;
    if (item.kind == OptionKind.permission) {
      final approved = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: Text('切换为「${item.label}」？'),
          content: Text(
            '${widget.title}\n\n${item.description ?? "应用桌面端的权限预设。"}\n\n仅影响这条对话，请确认允许的操作范围。',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('确认切换'),
            ),
          ],
        ),
      );
      if (approved != true || !mounted) return;
    }
    setState(() {
      _busy = true;
      _notice = null;
      _error = null;
    });
    try {
      await widget.select(item);
      if (!mounted) return;
      _selected[item.kind] = item;
      _notice = widget.draft.isNotEmpty
          ? '已选「${item.label}」，发送首条消息时应用'
          : (item.kind == OptionKind.model
                ? _data!.modelDeferred
                : _data!.permissionDeferred)
          ? '已选「${item.label}」，从手机下一条消息起生效'
          : '已切换为「${item.label}」';
    } catch (e) {
      _error = e.toString();
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final data = _data;
    final isModel = _tab == OptionKind.model;
    final permissions = data?.permissions ?? const <SessionChoice>[];
    final count = isModel ? _models.length : permissions.length;
    final current = _selected[_tab];
    final active = isModel
        ? _models.where((group) => group.contains(current)).firstOrNull
        : null;
    final level = active?.selectedLevel(current);
    final unavailable = isModel && current != null && active == null;
    final warning =
        _error ??
        (isModel ? data?.modelError : data?.permissionError) ??
        (unavailable ? '当前模型 ${current.value} 已不可用，请重新选择' : null);
    return SafeArea(
      child: SizedBox(
        height: MediaQuery.sizeOf(context).height * 0.72,
        child: Column(
          children: [
            ListTile(
              title: const Text('对话设置'),
              subtitle: Text(
                widget.title,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
              trailing: IconButton(
                tooltip: '刷新选项',
                onPressed: _busy ? null : _load,
                icon: const Icon(Icons.refresh),
              ),
            ),
            SegmentedButton<OptionKind>(
              segments: const [
                ButtonSegment(
                  value: OptionKind.model,
                  label: Text('模型'),
                  icon: Icon(Icons.auto_awesome_outlined),
                ),
                ButtonSegment(
                  value: OptionKind.permission,
                  label: Text('权限'),
                  icon: Icon(Icons.shield_outlined),
                ),
              ],
              selected: {_tab},
              onSelectionChanged: _busy
                  ? null
                  : (selection) => setState(() {
                      _tab = selection.single;
                      _notice = null;
                    }),
            ),
            const SizedBox(height: 10),
            if (active != null && active.levels.isNotEmpty)
              ListTile(
                dense: true,
                title: const Text('思考强度'),
                trailing: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(level == null ? '选择强度' : effortLabel(level)),
                    const Icon(Icons.expand_more),
                  ],
                ),
                onTap: _busy ? null : () => _chooseModel(active),
              ),
            if (_busy) const LinearProgressIndicator(),
            if (warning != null || _notice != null)
              Flexible(
                flex: 1,
                child: SingleChildScrollView(
                  padding: const EdgeInsets.fromLTRB(18, 4, 18, 6),
                  child: Text(
                    warning ?? _notice!,
                    style: TextStyle(
                      color: warning == null ? scheme.primary : scheme.error,
                    ),
                  ),
                ),
              ),
            Expanded(
              flex: 6,
              child: count == 0
                  ? Center(
                      child: Padding(
                        padding: const EdgeInsets.all(20),
                        child: Text(
                          _busy || warning != null
                              ? ''
                              : isModel
                              ? '没有可用模型，请检查桌面端登录状态'
                              : '当前适配器未提供对话权限预设，请在桌面端切换。',
                        ),
                      ),
                    )
                  : ListView.builder(
                      key: ValueKey(_tab),
                      itemCount: count,
                      itemBuilder: (context, i) {
                        final group = isModel ? _models[i] : null;
                        final option = group?.model ?? permissions[i];
                        final checked = group?.contains(current) ?? option.matches(current);
                        final detail = group != null && group.levels.isNotEmpty
                            ? '${group.levels.length} 档思考强度${option.recommended ? " · 服务推荐" : ""}'
                            : option.description ?? (option.recommended ? '服务推荐' : null);
                        return ListTile(
                          selected: checked,
                          selectedTileColor: scheme.primaryContainer.withValues(
                            alpha: 0.3,
                          ),
                          title: Text(group?.label ?? option.label),
                          subtitle: detail == null ? null : Text(detail),
                          trailing: checked
                              ? const Icon(Icons.check_circle_outline)
                              : group != null && group.levels.isNotEmpty
                              ? const Icon(Icons.chevron_right)
                              : null,
                          onTap: _busy
                              ? null
                              : () => group == null
                                  ? _pick(option)
                                  : _chooseModel(group),
                        );
                      },
                    ),
            ),
          ],
        ),
      ),
    );
  }
}
