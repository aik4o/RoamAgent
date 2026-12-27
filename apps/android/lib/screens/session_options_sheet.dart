import 'package:flutter/material.dart';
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
      _selected.clear();
      _error = e is BridgeApiException && e.statusCode == 404
          ? '主机尚不支持对话设置，请更新 Hub 和对应插件。'
          : e.toString();
    } finally {
      if (mounted) setState(() => _busy = false);
    }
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
    final entries = isModel
        ? data?.models ?? const <SessionChoice>[]
        : data?.permissions ?? const <SessionChoice>[];
    final current = _selected[_tab];
    final unavailable =
        current != null && !entries.any((e) => e.matches(current));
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
              child: entries.isEmpty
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
                      itemCount: entries.length,
                      itemBuilder: (context, i) {
                        final option = entries[i];
                        final checked = option.matches(current);
                        final detail =
                            option.description ??
                            (option.recommended ? '服务推荐' : null);
                        return ListTile(
                          selected: checked,
                          selectedTileColor: scheme.primaryContainer.withValues(
                            alpha: 0.3,
                          ),
                          title: Text(option.label),
                          subtitle: detail == null ? null : Text(detail),
                          trailing: checked
                              ? const Icon(Icons.check_circle_outline)
                              : null,
                          onTap: _busy ? null : () => _pick(option),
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
