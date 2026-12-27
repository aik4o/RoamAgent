import 'package:flutter/material.dart';
import '../models/model_groups.dart';
import '../models/session_options.dart';
import '../services/bridge_client.dart';

class SessionOptionsSheet extends StatefulWidget {
  final String title;
  final OptionKind initialTab;
  final Future<SessionOptions> Function() load;
  final Future<bool> Function(SessionChoice) select;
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
    if (group.levels.isEmpty && !group.hasSwitches) return _pick(group.model);
    final selected = _selected[OptionKind.model];
    final sameModel = group.contains(selected);
    var level = group.selectedLevel(selected);
    if (group.hasSwitches) {
      level ??= group.levels.containsKey(group.model.defaultEffort)
          ? group.model.defaultEffort
          : group.levels.keys.firstOrNull;
    }
    var persistent = sameModel && selected?.persistent == true;
    var fast = sameModel && selected?.fast == true;
    final choice = await showModalBottomSheet<SessionChoice>(
      context: context,
      showDragHandle: true,
      isScrollControlled: true,
      useSafeArea: true,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, update) => SafeArea(
          child: SingleChildScrollView(
            padding: const EdgeInsets.fromLTRB(20, 0, 20, 16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text(group.label, style: Theme.of(ctx).textTheme.titleLarge),
                if (group.levels.isNotEmpty) ...[
                  const SizedBox(height: 18),
                  const Text('思考强度'),
                  const SizedBox(height: 6),
                  LayoutBuilder(builder: (context, constraints) {
                    final columns = group.levels.length == 4 ? 2 : 3;
                    final width = (constraints.maxWidth - 8 * (columns - 1)) / columns;
                    return Wrap(
                      spacing: 8,
                      children: [
                        for (final entry in group.levels.entries)
                          ChoiceChip(
                            padding: const EdgeInsets.symmetric(vertical: 9),
                            labelPadding: EdgeInsets.zero,
                            label: SizedBox(
                              width: width - 2,
                              child: Text(effortLabel(entry.key), textAlign: TextAlign.center),
                            ),
                            selected: entry.key == level,
                            showCheckmark: false,
                            onSelected: (_) {
                              if (group.hasSwitches) {
                                update(() => level = entry.key);
                              } else {
                                Navigator.pop(ctx, entry.value);
                              }
                            },
                          ),
                      ],
                    );
                  }),
                ],
                if (group.hasSwitches) ...[
                  const Divider(height: 24),
                  if (group.supportsPersistent)
                    SwitchListTile(
                      contentPadding: EdgeInsets.zero,
                      title: const Text('持续'),
                      subtitle: Text(persistent && level != null
                          ? '持续运行，关闭后恢复「${effortLabel(level!)}」'
                          : '持续处理长时间任务'),
                      value: persistent,
                      onChanged: (value) => update(() => persistent = value),
                    ),
                  if (group.model.supportsFast)
                    SwitchListTile(
                      contentPadding: EdgeInsets.zero,
                      title: const Text('Fast'),
                      subtitle: const Text('加快响应，可能消耗更多额度'),
                      value: fast,
                      onChanged: (value) => update(() => fast = value),
                    ),
                  const SizedBox(height: 14),
                  FilledButton(
                    onPressed: () => Navigator.pop(
                      ctx,
                      group.configured(level, persistent: persistent, fast: fast),
                    ),
                    child: const Text('应用'),
                  ),
                ],
              ],
            ),
          ),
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
      final appliedToOwner = await widget.select(item);
      if (!mounted) return;
      _selected[item.kind] = item;
      _notice = widget.draft.isNotEmpty
          ? '已选「${item.label}」，发送首条消息时应用'
          : appliedToOwner
          ? '已同步到电脑原对话「${item.label}」'
          : (item.kind == OptionKind.model
                ? _data!.modelDeferred
                : _data!.permissionDeferred)
          ? '已暂存「${item.label}」，从手机下一条消息起生效'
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
            if (active != null && (active.levels.isNotEmpty || active.hasSwitches))
              ListTile(
                dense: true,
                title: const Text('思考强度'),
                trailing: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text([
                      if (level != null) effortLabel(level),
                      if (current?.persistent == true) '持续',
                      if (current?.fast == true) 'Fast',
                      if (level == null && current?.persistent != true && current?.fast != true)
                        '选择强度',
                    ].join(' · ')),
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
                        final detail = option.description ?? (option.recommended ? '服务推荐' : null);
                        return ListTile(
                          selected: checked,
                          selectedTileColor: scheme.primaryContainer.withValues(
                            alpha: 0.3,
                          ),
                          title: Text(group?.label ?? option.label),
                          subtitle: detail == null ? null : Text(detail),
                          trailing: checked
                              ? const Icon(Icons.check_circle_outline)
                              : group != null && (group.levels.isNotEmpty || group.hasSwitches)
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
