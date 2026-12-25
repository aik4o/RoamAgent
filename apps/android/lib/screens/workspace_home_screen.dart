import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_markdown_plus/flutter_markdown_plus.dart';
import '../models/bridge_models.dart';
import '../services/app_settings.dart';
import '../services/bridge_controller.dart';
import 'settings_screen.dart';

class WorkspaceHomeScreen extends StatefulWidget {
  final BridgeController controller;
  final AppSettings settings;

  const WorkspaceHomeScreen({
    super.key,
    required this.controller,
    required this.settings,
  });

  @override
  State<WorkspaceHomeScreen> createState() => _WorkspaceHomeScreenState();
}

class _WorkspaceHomeScreenState extends State<WorkspaceHomeScreen> {
  final GlobalKey<ScaffoldState> _scaffoldKey = GlobalKey<ScaffoldState>();
  final TextEditingController _input = TextEditingController();
  final ScrollController _scroll = ScrollController();

  String? _activeSessionId;
  String? _selectedWorkspaceId;
  String? _selectedAgentId;
  String? _drawerAgentFilter;
  String _drawerQuery = '';

  static const _deviceChannel = MethodChannel('agent_bridge/device');

  bool _loadingSession = false;
  bool _sending = false;
  bool _recording = false;
  bool _transcribing = false;
  bool _partialBusy = false;
  double _micLevel = 0.0;
  String _voiceBaseText = '';
  String _lastLiveDraft = '';
  String? _voiceNotice;
  Timer? _liveStreamTimer;
  Timer? _micLevelTimer;
  Timer? _voiceNoticeTimer;
  String? _sessionError;

  @override
  void initState() {
    super.initState();
    _scroll.addListener(_onScroll);
    widget.controller.addListener(_onControllerChanged);
    _syncDefaultSelections();
  }

  void _onControllerChanged() {
    _syncDefaultSelections();
    // If the currently open session was deleted/archived (from desktop or mobile),
    // smoothly fall back to a fresh new-chat composer.
    if (_activeSessionId != null &&
        !widget.controller.sessions.any((s) => s.id == _activeSessionId)) {
      setState(() {
        _activeSessionId = null;
        _sessionError = null;
      });
    }
  }

  void _syncDefaultSelections() {
    final c = widget.controller;
    if ((_selectedAgentId == null || !c.agents.any((a) => a.id == _selectedAgentId)) &&
        c.agents.isNotEmpty) {
      final preferred = widget.settings.defaultAgentId;
      if (preferred.isNotEmpty && c.agents.any((a) => a.id == preferred)) {
        _selectedAgentId = preferred;
      } else {
        _selectedAgentId = c.agents.first.id;
      }
    }
    final agentWorkspaces = c.workspaces.where((w) => w.agentId == _effectiveAgentId).toList();
    if (agentWorkspaces.isEmpty) {
      _selectedWorkspaceId = null;
    } else if (_selectedWorkspaceId == null ||
        !agentWorkspaces.any((w) => w.id == _selectedWorkspaceId)) {
      _selectedWorkspaceId = agentWorkspaces.first.id;
    }
  }

  BridgeSessionSummary? get _activeSession {
    if (_activeSessionId == null) return null;
    for (final s in widget.controller.sessions) {
      if (s.id == _activeSessionId) return s;
    }
    return null;
  }

  BridgeWorkspace? get _selectedWorkspace {
    final targetId = _activeSession?.workspaceId ?? _selectedWorkspaceId;
    if (targetId == null) return null;
    for (final w in widget.controller.workspaces) {
      if (w.id == targetId) return w;
    }
    return null;
  }

  String get _effectiveAgentId {
    return _activeSession?.agentId ??
        _selectedAgentId ??
        (widget.controller.agents.isNotEmpty
            ? widget.controller.agents.first.id
            : 'deepseek-harness');
  }

  void _onScroll() {
    if (!_scroll.hasClients) return;
    final active = _activeSession;
    if (active != null && _scroll.position.pixels <= 120) {
      widget.controller.loadOlderMessages(active, limit: widget.settings.messagePageSize);
    }
  }

  void _jumpToBottom() {
    if (!_scroll.hasClients) return;
    _scroll.jumpTo(_scroll.position.maxScrollExtent);
  }

  Future<void> _selectExistingSession(BridgeSessionSummary session) async {
    final previous = _activeSession;
    if (previous != null && previous.id != session.id) {
      widget.controller.closeSession(previous);
    }
    setState(() {
      _activeSessionId = session.id;
      _selectedAgentId = session.agentId;
      if (session.workspaceId != null) {
        _selectedWorkspaceId = session.workspaceId;
      }
      _loadingSession = true;
      _sessionError = null;
    });
    if (_scaffoldKey.currentState?.isDrawerOpen ?? false) {
      Navigator.of(context).pop();
    }
    try {
      await widget.controller.openSession(session, limit: widget.settings.messagePageSize);
      if (mounted) {
        setState(() => _loadingSession = false);
        WidgetsBinding.instance.addPostFrameCallback((_) => _jumpToBottom());
      }
    } catch (e) {
      if (mounted) {
        setState(() {
          _loadingSession = false;
          _sessionError = e.toString();
        });
      }
    }
  }

  void _startNewChat({String? agentId, String? workspaceId, bool closeDrawer = false}) {
    final previous = _activeSession;
    if (previous != null) {
      widget.controller.closeSession(previous);
    }
    setState(() {
      _activeSessionId = null;
      _sessionError = null;
      _loadingSession = false;
      if (agentId != null) {
        _selectedAgentId = agentId;
      }
      if (workspaceId != null) {
        _selectedWorkspaceId = workspaceId;
      } else if (agentId != null) {
        final agentWs = widget.controller.workspaces
            .where((w) => w.agentId == agentId)
            .toList();
        _selectedWorkspaceId = agentWs.isNotEmpty ? agentWs.first.id : null;
      }
    });
    if (closeDrawer && (_scaffoldKey.currentState?.isDrawerOpen ?? false)) {
      Navigator.of(context).pop();
    }
  }

  String _buildVoiceContextSnippet() {
    final active = _activeSession;
    final parts = <String>[];
    if (active != null && active.title.isNotEmpty) {
      parts.add(active.title);
      final msgs = widget.controller.messagesFor(active.id);
      final recent = msgs.length > 4 ? msgs.sublist(msgs.length - 4) : msgs;
      for (final m in recent) {
        for (final b in m.blocks) {
          if (b.type == 'text' && b.text.trim().isNotEmpty) {
            final clean = b.text.replaceAll(RegExp(r'\s+'), ' ').trim();
            parts.add(clean.length > 120 ? clean.substring(0, 120) : clean);
          }
        }
      }
    }
    final joined = parts.join(' | ');
    return joined.length > 360 ? joined.substring(joined.length - 360) : joined;
  }

  String _composeVoiceText(String base, String speech) {
    final cleanSpeech = speech.trim();
    if (cleanSpeech.isEmpty) return base;
    if (base.trim().isEmpty) return cleanSpeech;
    return '$base $cleanSpeech';
  }

  void _stopVoiceTimers() {
    _liveStreamTimer?.cancel();
    _liveStreamTimer = null;
    _micLevelTimer?.cancel();
    _micLevelTimer = null;
  }

  void _showVoiceNotice(String msg) {
    _voiceNoticeTimer?.cancel();
    if (!mounted) return;
    setState(() => _voiceNotice = msg);
    _voiceNoticeTimer = Timer(const Duration(seconds: 3), () {
      if (mounted) setState(() => _voiceNotice = null);
    });
  }

  Future<void> _pollLivePartial() async {
    if (!_recording || _partialBusy) return;
    _partialBusy = true;
    try {
      final peek = await _deviceChannel.invokeMapMethod<String, dynamic>('peekRecording');
      if (!_recording || peek == null) return;
      final wav = peek['wav'];
      if (wav is! Uint8List || wav.length < 3244) return;
      final vocab = <String>[
        for (final w in widget.controller.workspaces.take(12)) w.title,
        for (final a in widget.controller.agents) a.displayName,
      ];
      final res = await widget.controller.transcribeVoice(
        wavBytes: wav,
        mode: 'partial',
        language: widget.settings.voiceLanguage,
        projectTitle: _selectedWorkspace?.title,
        agentName: _shortAgentName(_effectiveAgentId),
        recentContext: _buildVoiceContextSnippet(),
        vocabHints: vocab,
      );
      if (!_recording || !mounted) return;
      final partial = (res['text'] ?? '').toString().trim();
      if (partial.isNotEmpty) {
        _lastLiveDraft = partial;
        final next = _composeVoiceText(_voiceBaseText, partial);
        if (_input.text != next) {
          _input.text = next;
          _input.selection = TextSelection.collapsed(offset: next.length);
        }
      }
    } catch (_) {
      // Live preview failure is non-fatal; next tick or final pass will recover
    } finally {
      _partialBusy = false;
    }
  }

  Future<void> _toggleVoiceRecording() async {
    if (_transcribing || _sending) return;
    if (!_recording) {
      try {
        await _deviceChannel.invokeMethod('startRecording');
        if (!mounted) return;
        _voiceBaseText = _input.text;
        _lastLiveDraft = '';
        _partialBusy = false;
        _voiceNoticeTimer?.cancel();
        setState(() {
          _recording = true;
          _micLevel = 0.0;
          _voiceNotice = null;
        });

        // Smooth live mic level bar (every 120ms)
        _micLevelTimer = Timer.periodic(const Duration(milliseconds: 120), (_) async {
          if (!_recording || !mounted) return;
          try {
            final lvl = await _deviceChannel.invokeMethod<double>('getAudioLevel');
            if (_recording && mounted && lvl != null) {
              setState(() => _micLevel = lvl.clamp(0.0, 1.0));
            }
          } catch (_) {}
        });

        // Real-time streaming preview while speaking (every 750ms)
        _liveStreamTimer = Timer.periodic(const Duration(milliseconds: 750), (_) {
          _pollLivePartial();
        });
      } on PlatformException catch (e) {
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text(e.message ?? '无法启动录音')),
          );
        }
      } catch (e) {
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text('录音失败: $e')),
          );
        }
      }
      return;
    }

    // Stop recording -> run Stage 2 context-aware smart polish on full audio
    _stopVoiceTimers();
    setState(() {
      _recording = false;
      _transcribing = true;
      _micLevel = 0.0;
    });
    try {
      final raw = await _deviceChannel.invokeMethod<Uint8List>('stopRecording');
      if (raw == null || raw.length < 44) {
        throw Exception('未检测到有效语音');
      }
      final vocab = <String>[
        for (final w in widget.controller.workspaces.take(12)) w.title,
        for (final a in widget.controller.agents) a.displayName,
      ];
      final res = await widget.controller.transcribeVoice(
        wavBytes: raw,
        mode: 'final',
        draftText: _lastLiveDraft,
        language: widget.settings.voiceLanguage,
        projectTitle: _selectedWorkspace?.title,
        agentName: _shortAgentName(_effectiveAgentId),
        recentContext: _buildVoiceContextSnippet(),
        vocabHints: vocab,
      );
      if (!mounted) return;
      final finalText = (res['text'] ?? '').toString().trim();
      final effective = finalText.isNotEmpty ? finalText : _lastLiveDraft;
      if (effective.isEmpty) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('未识别到清晰语音，请靠近麦克风重试')),
        );
      } else {
        final next = _composeVoiceText(_voiceBaseText, effective);
        _input.text = next;
        _input.selection = TextSelection.collapsed(offset: next.length);
        final polished = res['polished'] == true ||
            (_lastLiveDraft.isNotEmpty && effective != _lastLiveDraft);
        if (polished) {
          _showVoiceNotice('已结合上下文智能精修');
        }
      }
    } catch (e) {
      if (mounted) {
        // Keep any live draft already shown instead of discarding user speech
        if (_lastLiveDraft.isNotEmpty) {
          _showVoiceNotice('已保留实时识别结果');
        } else {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text('语音识别失败: $e')),
          );
        }
      }
    } finally {
      if (mounted) setState(() => _transcribing = false);
    }
  }

  Future<void> _cancelVoiceRecording() async {
    if (!_recording) return;
    _stopVoiceTimers();
    setState(() {
      _recording = false;
      _micLevel = 0.0;
    });
    _input.text = _voiceBaseText;
    _input.selection = TextSelection.collapsed(offset: _voiceBaseText.length);
    _lastLiveDraft = '';
    try {
      await _deviceChannel.invokeMethod('cancelRecording');
    } catch (_) {}
  }

  Future<void> _pickVoiceLangQuick() async {
    final labels = {
      'auto': '自动（中 / 英 / 日混合）',
      'zh': '中文（含英文词）',
      'en': 'English',
      'ja': '日本語',
    };
    final picked = await showModalBottomSheet<String>(
      context: context,
      showDragHandle: true,
      builder: (ctx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            for (final entry in labels.entries)
              ListTile(
                title: Text(entry.value),
                trailing: widget.settings.voiceLanguage == entry.key
                    ? Icon(Icons.check_rounded, color: Theme.of(ctx).colorScheme.primary)
                    : null,
                onTap: () => Navigator.pop(ctx, entry.key),
              ),
          ],
        ),
      ),
    );
    if (picked != null) {
      await widget.settings.setVoiceLanguage(picked);
    }
  }

  Future<void> _send() async {
    final text = _input.text.trim();
    if (text.isEmpty || _sending) return;

    _input.clear();
    setState(() => _sending = true);

    try {
      var session = _activeSession;
      var promptSentOnCreate = false;
      if (session == null) {
        // Direct typing on the main page automatically creates a brand-new session
        // in the currently selected project (immediately synced to Desktop) and sends the prompt.
        final sendWithCreate = _effectiveAgentId == 'antigravity';
        session = await widget.controller.createSession(
          agentId: _effectiveAgentId,
          workspaceId: _selectedWorkspaceId,
          initialPrompt: sendWithCreate ? text : null,
        );
        promptSentOnCreate = sendWithCreate;
        if (!mounted) return;
        setState(() {
          _activeSessionId = session!.id;
          _sessionError = null;
        });
        await widget.controller.openSession(session, limit: widget.settings.messagePageSize);
      }

      if (!promptSentOnCreate) {
        await widget.controller.sendMessage(session, text);
      }
      if (mounted) {
        WidgetsBinding.instance.addPostFrameCallback((_) => _jumpToBottom());
      }
    } catch (e) {
      _input.text = text;
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('发送失败: $e')),
        );
      }
    } finally {
      if (mounted) setState(() => _sending = false);
    }
  }

  Future<void> _showProjectPicker() async {
    final targetAgent = _effectiveAgentId;
    final workspaces = widget.controller.workspaces
        .where((w) => w.agentId == targetAgent)
        .toList();

    final currentWsId = _selectedWorkspace?.id;
    final agentLabel = _shortAgentName(targetAgent);
    final picked = await showModalBottomSheet<BridgeWorkspace>(
      context: context,
      showDragHandle: true,
      builder: (ctx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 4, 12, 8),
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      '选择项目 · $agentLabel',
                      style: Theme.of(ctx).textTheme.titleMedium?.copyWith(
                            fontWeight: FontWeight.w600,
                          ),
                    ),
                  ),
                  TextButton.icon(
                    onPressed: () {
                      Navigator.pop(ctx);
                      _showAddProjectDialog(initialAgentId: targetAgent);
                    },
                    icon: const Icon(Icons.create_new_folder_outlined, size: 18),
                    label: const Text('添加项目'),
                  ),
                ],
              ),
            ),
            if (workspaces.isEmpty)
              const Padding(
                padding: EdgeInsets.fromLTRB(20, 12, 20, 24),
                child: Text('当前 Agent 暂无项目，点击右上角“添加项目”即可新建或导入电脑目录'),
              )
            else
              Flexible(
                child: ListView.builder(
                  shrinkWrap: true,
                  itemCount: workspaces.length,
                  itemBuilder: (_, index) {
                    final ws = workspaces[index];
                    final selected = ws.id == currentWsId;
                    return ListTile(
                      leading: Icon(
                        selected ? Icons.folder_rounded : Icons.folder_outlined,
                        color: selected ? Theme.of(ctx).colorScheme.primary : null,
                      ),
                      title: Text(
                        ws.title,
                        style: TextStyle(
                          fontWeight: selected ? FontWeight.w600 : FontWeight.normal,
                        ),
                      ),
                      subtitle: Text(
                        ws.path,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(fontSize: 12),
                      ),
                      trailing: selected
                          ? Icon(Icons.check_rounded, color: Theme.of(ctx).colorScheme.primary)
                          : null,
                      onTap: () => Navigator.pop(ctx, ws),
                    );
                  },
                ),
              ),
            const SizedBox(height: 8),
          ],
        ),
      ),
    );

    if (picked == null || !mounted) return;
    if (_activeSession != null && _activeSession!.workspaceId != picked.id) {
      // Switching to another project from an existing chat opens a fresh composer for that project.
      _startNewChat(workspaceId: picked.id);
    } else {
      setState(() => _selectedWorkspaceId = picked.id);
    }
  }

  Future<void> _showAddProjectDialog({String? initialAgentId}) async {
    final c = widget.controller;
    final availableAgents = c.agents;
    var selectedAgent = initialAgentId ?? _effectiveAgentId;
    if (availableAgents.isNotEmpty && !availableAgents.any((a) => a.id == selectedAgent)) {
      selectedAgent = availableAgents.first.id;
    }

    final pathCtrl = TextEditingController();
    final titleCtrl = TextEditingController();
    var submitting = false;
    String? errMsg;

    final created = await showDialog<BridgeWorkspace>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDialogState) => AlertDialog(
          title: const Text('添加项目'),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                if (availableAgents.length > 1) ...[
                  const Text('所属 Agent', style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600)),
                  const SizedBox(height: 6),
                  Wrap(
                    spacing: 6,
                    runSpacing: 6,
                    children: [
                      for (final a in availableAgents)
                        ChoiceChip(
                          label: Text(_shortAgentName(a.id), style: const TextStyle(fontSize: 12)),
                          selected: selectedAgent == a.id,
                          visualDensity: VisualDensity.compact,
                          onSelected: submitting
                              ? null
                              : (_) => setDialogState(() => selectedAgent = a.id),
                        ),
                    ],
                  ),
                  const SizedBox(height: 12),
                ],
                TextField(
                  controller: pathCtrl,
                  enabled: !submitting,
                  decoration: InputDecoration(
                    labelText: '项目路径',
                    hintText: r'如 E:\Code\app',
                    hintMaxLines: 1,
                    border: const OutlineInputBorder(),
                    suffixIcon: IconButton(
                      tooltip: '浏览电脑目录',
                      icon: const Icon(Icons.folder_open_rounded),
                      onPressed: submitting
                          ? null
                          : () async {
                              final pickedPath = await showModalBottomSheet<String>(
                                context: ctx,
                                isScrollControlled: true,
                                showDragHandle: true,
                                builder: (_) => _HostDirectoryPickerSheet(controller: c),
                              );
                              if (pickedPath != null && pickedPath.isNotEmpty) {
                                setDialogState(() {
                                  pathCtrl.text = pickedPath;
                                });
                              }
                            },
                    ),
                  ),
                ),
                const SizedBox(height: 10),
                TextField(
                  controller: titleCtrl,
                  enabled: !submitting,
                  decoration: const InputDecoration(
                    labelText: '项目名（可选）',
                    hintText: '留空用文件夹名',
                    hintMaxLines: 1,
                    border: OutlineInputBorder(),
                  ),
                ),
                if (errMsg != null) ...[
                  const SizedBox(height: 10),
                  Text(
                    errMsg!,
                    style: TextStyle(fontSize: 12, color: Theme.of(ctx).colorScheme.error),
                  ),
                ],
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: submitting ? null : () => Navigator.pop(ctx),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: submitting
                  ? null
                  : () async {
                      final p = pathCtrl.text.trim();
                      if (p.isEmpty) {
                        setDialogState(() => errMsg = '请输入或选择电脑文件夹路径');
                        return;
                      }
                      setDialogState(() {
                        submitting = true;
                        errMsg = null;
                      });
                      try {
                        final ws = await c.createWorkspace(
                          agentId: selectedAgent,
                          path: p,
                          title: titleCtrl.text.trim(),
                        );
                        if (ctx.mounted) {
                          Navigator.pop(ctx, ws);
                        }
                      } catch (e) {
                        setDialogState(() {
                          submitting = false;
                          errMsg = e.toString();
                        });
                      }
                    },
              child: submitting
                  ? const SizedBox(
                      width: 16,
                      height: 16,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : const Text('添加'),
            ),
          ],
        ),
      ),
    );

    pathCtrl.dispose();
    titleCtrl.dispose();

    if (created != null && mounted) {
      _startNewChat(agentId: created.agentId, workspaceId: created.id, closeDrawer: true);
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('已添加项目“${created.title}”')),
      );
    }
  }

  Future<void> _launchOfflineAgent(HostAgentInfo agent) async {
    try {
      final msg = await widget.controller.launchHostAgent(agent.id);
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(msg)));
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('启动失败: $e')));
      }
    }
  }

  Future<void> _showAgentPicker() async {
    final c = widget.controller;
    final agents = c.agents;
    final offlineAgents = c.hostAgents
        .where((h) => h.installed && !h.connected && h.launchable)
        .toList();
    if (agents.length + offlineAgents.length <= 1) return;
    final picked = await showModalBottomSheet<AgentDescriptor>(
      context: context,
      showDragHandle: true,
      builder: (ctx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            for (final agent in agents)
              ListTile(
                leading: const Icon(Icons.smart_toy_outlined),
                title: Text(agent.displayName),
                trailing: agent.id == _effectiveAgentId
                    ? Icon(Icons.check_rounded, color: Theme.of(ctx).colorScheme.primary)
                    : null,
                onTap: () => Navigator.pop(ctx, agent),
              ),
            for (final off in offlineAgents)
              ListTile(
                leading: Icon(Icons.play_circle_outline_rounded, color: Colors.orange.shade400),
                title: Text(off.displayName),
                subtitle: const Text('未启动 · 点击远程启动电脑客户端', style: TextStyle(fontSize: 12)),
                trailing: const Text('启动', style: TextStyle(fontWeight: FontWeight.w600)),
                onTap: () {
                  Navigator.pop(ctx);
                  _launchOfflineAgent(off);
                },
              ),
          ],
        ),
      ),
    );
    if (picked != null && mounted) {
      _startNewChat(agentId: picked.id);
    }
  }

  String _shortAgentName(String agentId) {
    if (agentId == 'deepseek-harness') return 'DeepSeek';
    if (agentId == 'codex') return 'Codex';
    if (agentId == 'antigravity') return '反重力';
    for (final a in widget.controller.agents) {
      if (a.id == agentId) return a.displayName;
    }
    return agentId;
  }

  Future<void> _confirmDelete(BridgeSessionSummary session) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('删除会话'),
        content: Text('删除“${session.title}”后，电脑端侧边栏也会立即同步移除。确定继续吗？'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('取消')),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: Theme.of(ctx).colorScheme.error),
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('删除'),
          ),
        ],
      ),
    );
    if (ok != true) return;
    try {
      await widget.controller.deleteSession(session);
      if (_activeSessionId == session.id && mounted) {
        setState(() => _activeSessionId = null);
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('删除失败: $e')));
      }
    }
  }

  Future<void> _promptRename(BridgeSessionSummary session) async {
    final textCtrl = TextEditingController(text: session.title);
    final nextTitle = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('重命名会话'),
        content: TextField(
          controller: textCtrl,
          autofocus: true,
          decoration: const InputDecoration(
            border: OutlineInputBorder(),
            hintText: '输入新标题',
            hintMaxLines: 1,
          ),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('取消')),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, textCtrl.text.trim()),
            child: const Text('保存'),
          ),
        ],
      ),
    );
    textCtrl.dispose();
    if (nextTitle == null || nextTitle.isEmpty || nextTitle == session.title) return;
    try {
      await widget.controller.renameSession(session, nextTitle);
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('重命名失败: $e')));
      }
    }
  }

  void _showSessionActions(BridgeSessionSummary session) {
    showModalBottomSheet<void>(
      context: context,
      builder: (ctx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              leading: Icon(session.pinned ? Icons.push_pin_outlined : Icons.push_pin_rounded),
              title: Text(session.pinned ? '取消置顶（同步桌面）' : '置顶会话（同步桌面）'),
              onTap: () {
                Navigator.pop(ctx);
                widget.controller.togglePinSession(session);
              },
            ),
            ListTile(
              leading: const Icon(Icons.edit_rounded),
              title: const Text('重命名（同步桌面）'),
              onTap: () {
                Navigator.pop(ctx);
                _promptRename(session);
              },
            ),
            ListTile(
              leading: Icon(Icons.delete_outline_rounded, color: Theme.of(ctx).colorScheme.error),
              title: Text(
                '删除会话（同步桌面）',
                style: TextStyle(color: Theme.of(ctx).colorScheme.error),
              ),
              onTap: () {
                Navigator.pop(ctx);
                _confirmDelete(session);
              },
            ),
          ],
        ),
      ),
    );
  }

  String _formatTime(int epochMs) {
    if (epochMs <= 0) return '';
    final dt = DateTime.fromMillisecondsSinceEpoch(epochMs);
    final now = DateTime.now();
    if (dt.year == now.year && dt.month == now.month && dt.day == now.day) {
      return '${dt.hour.toString().padLeft(2, '0')}:${dt.minute.toString().padLeft(2, '0')}';
    }
    return '${dt.month}/${dt.day}';
  }

  @override
  void dispose() {
    _stopVoiceTimers();
    _voiceNoticeTimer?.cancel();
    widget.controller.removeListener(_onControllerChanged);
    final active = _activeSession;
    if (active != null) {
      widget.controller.closeSession(active);
    }
    _scroll.dispose();
    _input.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final c = widget.controller;
    final scheme = Theme.of(context).colorScheme;
    final active = _activeSession;
    final selectedWs = _selectedWorkspace;
    final hostName = c.hostConfig?.hostName ?? 'PC';

    final statusColor = switch (c.status) {
      ConnectionStatus.connected => Colors.green,
      ConnectionStatus.connecting || ConnectionStatus.reconnecting => Colors.orange,
      ConnectionStatus.disconnected => Colors.red,
    };

    final activeApprovals = active != null ? c.approvalsFor(active.id) : c.pendingApprovals;

    return Scaffold(
      key: _scaffoldKey,
      drawerEdgeDragWidth: 48,
      drawer: _buildSidebarDrawer(context, statusColor, hostName),
      appBar: AppBar(
        leading: IconButton(
          tooltip: '项目与对话列表',
          onPressed: () => _scaffoldKey.currentState?.openDrawer(),
          icon: Badge(
            isLabelVisible: c.pendingApprovals.isNotEmpty,
            label: Text('${c.pendingApprovals.length}'),
            child: const Icon(Icons.menu_rounded),
          ),
        ),
        title: Row(
          children: [
            Container(
              width: 8,
              height: 8,
              decoration: BoxDecoration(color: statusColor, shape: BoxShape.circle),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    active?.title ?? '新对话',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w600),
                  ),
                  Text(
                    active != null
                        ? '$hostName · ${_shortAgentName(active.agentId)} · ${active.running ? "运行中" : (selectedWs?.title ?? "未分组")}'
                        : '$hostName · ${_shortAgentName(_effectiveAgentId)} · ${selectedWs?.title ?? "未选项目"}',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontSize: 11, color: scheme.onSurfaceVariant),
                  ),
                ],
              ),
            ),
          ],
        ),
        actions: [
          if (active?.running == true)
            IconButton(
              tooltip: '停止生成',
              icon: const Icon(Icons.stop_circle_outlined),
              onPressed: () => c.cancelSession(active!),
            ),
          if (active != null)
            IconButton(
              tooltip: '新对话',
              icon: const Icon(Icons.add_comment_outlined),
              onPressed: () => _startNewChat(),
            ),
        ],
      ),
      body: GestureDetector(
        behavior: HitTestBehavior.translucent,
        onHorizontalDragEnd: (details) {
          if ((details.primaryVelocity ?? 0) > 280) {
            _scaffoldKey.currentState?.openDrawer();
          }
        },
        child: Column(
          children: [
            if (c.status == ConnectionStatus.reconnecting ||
                c.status == ConnectionStatus.disconnected)
              Material(
                color: scheme.errorContainer,
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 6),
                  child: Row(
                    children: [
                      Icon(Icons.wifi_off_rounded, size: 16, color: scheme.onErrorContainer),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          c.status == ConnectionStatus.reconnecting
                              ? '正在自动重连 $hostName...'
                              : '与 $hostName 已断开',
                          style: TextStyle(fontSize: 12, color: scheme.onErrorContainer),
                        ),
                      ),
                      TextButton(
                        onPressed: () => c.connect(manual: true),
                        child: const Text('立即重连'),
                      ),
                    ],
                  ),
                ),
              ),
            for (final approval in activeApprovals)
              _ApprovalBanner(
                approval: approval,
                onDecide: (allow) => c.respondApproval(approval, allow),
              ),
            Expanded(
              child: active == null
                  ? _buildEmptyNewChatView(context, selectedWs, hostName)
                  : _buildMessagesList(context, active),
            ),
            _buildBottomComposerWithProjectBar(context, active, selectedWs),
          ],
        ),
      ),
    );
  }

  Widget _buildEmptyNewChatView(
    BuildContext context,
    BridgeWorkspace? selectedWs,
    String hostName,
  ) {
    final scheme = Theme.of(context).colorScheme;
    return Center(
      child: SingleChildScrollView(
        padding: const EdgeInsets.symmetric(horizontal: 28, vertical: 20),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              width: 60,
              height: 60,
              decoration: BoxDecoration(
                color: scheme.primaryContainer.withValues(alpha: 0.7),
                borderRadius: BorderRadius.circular(18),
              ),
              child: Icon(
                Icons.auto_awesome_rounded,
                size: 30,
                color: scheme.onPrimaryContainer,
              ),
            ),
            const SizedBox(height: 16),
            Text(
              '准备就绪',
              style: Theme.of(context).textTheme.titleLarge?.copyWith(
                    fontWeight: FontWeight.w600,
                  ),
            ),
            const SizedBox(height: 8),
            Text(
              '直接在下方输入框发消息，就会在所选项目中\n新建一个对话并实时同步到电脑 $hostName',
              textAlign: TextAlign.center,
              style: TextStyle(
                fontSize: 13,
                color: scheme.onSurfaceVariant,
                height: 1.55,
              ),
            ),
            if (selectedWs != null) ...[
              const SizedBox(height: 16),
              InkWell(
                borderRadius: BorderRadius.circular(999),
                onTap: _showProjectPicker,
                child: Container(
                  padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
                  decoration: BoxDecoration(
                    color: scheme.surfaceContainerHigh,
                    borderRadius: BorderRadius.circular(999),
                    border: Border.all(color: scheme.outlineVariant.withValues(alpha: 0.5)),
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(Icons.folder_outlined, size: 16, color: scheme.primary),
                      const SizedBox(width: 6),
                      Flexible(
                        child: Text(
                          selectedWs.title,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w500),
                        ),
                      ),
                      const SizedBox(width: 4),
                      Icon(Icons.expand_more_rounded, size: 16, color: scheme.onSurfaceVariant),
                    ],
                  ),
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }

  Widget _buildMessagesList(BuildContext context, BridgeSessionSummary active) {
    final c = widget.controller;
    if (_loadingSession) {
      return const Center(child: CircularProgressIndicator());
    }
    if (_sessionError != null) {
      return Center(child: Text('加载失败: $_sessionError'));
    }

    final messages = c.messagesFor(active.id);
    final stream = c.activeStreamFor(active.id);
    final hasMore = c.hasMoreFor(active.id);
    final loadingOlder = c.isLoadingOlderFor(active.id);

    if (messages.isEmpty && stream == null) {
      return const Center(child: Text('发送消息开始对话，电脑端将同步刷新'));
    }

    final totalCount = messages.length + (hasMore ? 1 : 0) + (stream != null ? 1 : 0);

    return ListView.builder(
      controller: _scroll,
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 12),
      itemCount: totalCount,
      itemBuilder: (context, index) {
        var cursor = index;
        if (hasMore) {
          if (cursor == 0) {
            return Padding(
              padding: const EdgeInsets.symmetric(vertical: 8),
              child: Center(
                child: loadingOlder
                    ? const SizedBox(
                        width: 20,
                        height: 20,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : TextButton(
                        onPressed: () =>
                            c.loadOlderMessages(active, limit: widget.settings.messagePageSize),
                        child: const Text('加载更早的消息'),
                      ),
              ),
            );
          }
          cursor -= 1;
        }
        if (cursor < messages.length) {
          final msg = messages[cursor];
          return _MessageBubble(
            message: msg,
            autoExpandReasoning: widget.settings.autoExpandReasoning,
            onExpand: () => c.expandMessageDetail(active, msg.seq),
          );
        }
        return _StreamingBubble(buffer: stream!);
      },
    );
  }

  Widget _buildBottomComposerWithProjectBar(
    BuildContext context,
    BridgeSessionSummary? active,
    BridgeWorkspace? selectedWs,
  ) {
    final scheme = Theme.of(context).colorScheme;
    final c = widget.controller;
    final activeAgent = c.agents.cast<AgentDescriptor?>().firstWhere(
          (a) => a?.id == _effectiveAgentId,
          orElse: () => null,
        );

    return SafeArea(
      top: false,
      child: Container(
        padding: const EdgeInsets.fromLTRB(12, 8, 12, 8),
        decoration: BoxDecoration(
          color: scheme.surface,
          border: Border(
            top: BorderSide(color: Theme.of(context).dividerColor.withValues(alpha: 0.35)),
          ),
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (_recording || _transcribing || _voiceNotice != null)
              Container(
                margin: const EdgeInsets.only(bottom: 6),
                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
                decoration: BoxDecoration(
                  color: _recording
                      ? scheme.errorContainer.withValues(alpha: 0.72)
                      : (_transcribing
                          ? scheme.secondaryContainer.withValues(alpha: 0.7)
                          : scheme.primaryContainer.withValues(alpha: 0.55)),
                  borderRadius: BorderRadius.circular(10),
                ),
                child: Row(
                  children: [
                    if (_recording)
                      Icon(Icons.fiber_manual_record_rounded, size: 12, color: scheme.error)
                    else if (_transcribing)
                      const SizedBox(
                        width: 12,
                        height: 12,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    else
                      Icon(Icons.auto_fix_high_rounded, size: 14, color: scheme.primary),
                    const SizedBox(width: 6),
                    Expanded(
                      child: Text(
                        _recording
                            ? '正在实时识别，边说边出字...'
                            : (_transcribing
                                ? '正在结合上下文智能精修...'
                                : (_voiceNotice ?? '')),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 12,
                          color: _recording
                              ? scheme.onErrorContainer
                              : (_transcribing
                                  ? scheme.onSecondaryContainer
                                  : scheme.onPrimaryContainer),
                        ),
                      ),
                    ),
                    if (_recording) ...[
                      SizedBox(
                        width: 34,
                        height: 6,
                        child: ClipRRect(
                          borderRadius: BorderRadius.circular(999),
                          child: LinearProgressIndicator(
                            value: _micLevel.clamp(0.08, 1.0),
                            backgroundColor: scheme.onErrorContainer.withValues(alpha: 0.2),
                            color: scheme.error,
                          ),
                        ),
                      ),
                      const SizedBox(width: 8),
                      GestureDetector(
                        onTap: _cancelVoiceRecording,
                        child: Padding(
                          padding: const EdgeInsets.symmetric(horizontal: 4),
                          child: Text(
                            '取消',
                            style: TextStyle(
                              fontSize: 12,
                              fontWeight: FontWeight.w600,
                              color: scheme.onErrorContainer,
                            ),
                          ),
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            Row(
              crossAxisAlignment: CrossAxisAlignment.end,
              children: [
                GestureDetector(
                  onLongPress: _pickVoiceLangQuick,
                  child: IconButton(
                    tooltip: _recording ? '停止并识别' : '语音输入（长按切换中/英/日）',
                    style: _recording
                        ? IconButton.styleFrom(
                            backgroundColor: scheme.error,
                            foregroundColor: scheme.onError,
                          )
                        : null,
                    onPressed: (_transcribing || _sending) ? null : _toggleVoiceRecording,
                    icon: _transcribing
                        ? const SizedBox(
                            width: 18,
                            height: 18,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                        : Icon(_recording ? Icons.stop_rounded : Icons.mic_none_rounded),
                  ),
                ),
                Expanded(
                  child: TextField(
                    controller: _input,
                    minLines: 1,
                    maxLines: 5,
                    textInputAction: TextInputAction.newline,
                    decoration: InputDecoration(
                      hintText: active == null ? '发消息新开对话...' : '输入消息...',
                      hintMaxLines: 1,
                      filled: true,
                      isDense: true,
                      contentPadding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
                      border: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(20),
                        borderSide: BorderSide.none,
                      ),
                    ),
                  ),
                ),
                const SizedBox(width: 6),
                if (active?.running == true)
                  IconButton.filledTonal(
                    tooltip: '停止',
                    onPressed: () => c.cancelSession(active!),
                    icon: const Icon(Icons.stop_rounded),
                  )
                else
                  IconButton.filled(
                    tooltip: '发送',
                    onPressed: _sending ? null : _send,
                    icon: _sending
                        ? const SizedBox(
                            width: 18,
                            height: 18,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                        : const Icon(Icons.arrow_upward_rounded),
                  ),
              ],
            ),
            const SizedBox(height: 6),
            // Project selector strip directly under the chat input box
            Row(
              children: [
                Expanded(
                  child: InkWell(
                    borderRadius: BorderRadius.circular(10),
                    onTap: _showProjectPicker,
                    child: Container(
                      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                      decoration: BoxDecoration(
                        color: scheme.surfaceContainerHighest.withValues(alpha: 0.55),
                        borderRadius: BorderRadius.circular(10),
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(Icons.folder_outlined, size: 15, color: scheme.primary),
                          const SizedBox(width: 6),
                          Expanded(
                            child: Text(
                              selectedWs != null
                                  ? '项目: ${selectedWs.title}'
                                  : '选择项目...',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: 12,
                                color: scheme.onSurface,
                                fontWeight: FontWeight.w500,
                              ),
                            ),
                          ),
                          Icon(
                            Icons.unfold_more_rounded,
                            size: 16,
                            color: scheme.onSurfaceVariant,
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                InkWell(
                  borderRadius: BorderRadius.circular(10),
                  onTap: (c.agents.length +
                              c.hostAgents.where((h) => h.installed && !h.connected && h.launchable).length) >
                          1
                      ? _showAgentPicker
                      : null,
                  child: Container(
                    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                    decoration: BoxDecoration(
                      color: scheme.secondaryContainer.withValues(alpha: 0.65),
                      borderRadius: BorderRadius.circular(10),
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(
                          activeAgent != null
                              ? _shortAgentName(activeAgent.id)
                              : 'DeepSeek',
                          style: TextStyle(
                            fontSize: 12,
                            fontWeight: FontWeight.w600,
                            color: scheme.onSecondaryContainer,
                          ),
                        ),
                        if ((c.agents.length +
                                c.hostAgents.where((h) => h.installed && !h.connected && h.launchable).length) >
                            1) ...[
                          const SizedBox(width: 2),
                          Icon(
                            Icons.unfold_more_rounded,
                            size: 14,
                            color: scheme.onSecondaryContainer,
                          ),
                        ],
                      ],
                    ),
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildSidebarDrawer(BuildContext context, Color statusColor, String hostName) {
    final c = widget.controller;
    final scheme = Theme.of(context).colorScheme;

    final filteredWorkspaces = c.workspaces.where((w) {
      if (_drawerAgentFilter != null && w.agentId != _drawerAgentFilter) {
        return false;
      }
      return true;
    }).toList();

    final filteredSessions = c.sessions.where((s) {
      if (_drawerAgentFilter != null && s.agentId != _drawerAgentFilter) {
        return false;
      }
      if (_drawerQuery.isNotEmpty) {
        final q = _drawerQuery.toLowerCase();
        return s.title.toLowerCase().contains(q) || (s.cwd?.toLowerCase().contains(q) ?? false);
      }
      return true;
    }).toList();

    final wsMap = {for (final w in filteredWorkspaces) '${w.agentId}::${w.id}': w};
    final grouped = <String, List<BridgeSessionSummary>>{};
    for (final s in filteredSessions) {
      final wsKey = s.workspaceId != null ? '${s.agentId}::${s.workspaceId}' : null;
      final key = (wsKey != null && wsMap.containsKey(wsKey)) ? wsKey : '__other__';
      grouped.putIfAbsent(key, () => []).add(s);
    }

    final orderedKeys = <String>[
      for (final w in filteredWorkspaces)
        if (_drawerQuery.isEmpty || (grouped['${w.agentId}::${w.id}']?.isNotEmpty ?? false))
          '${w.agentId}::${w.id}',
      if (grouped['__other__']?.isNotEmpty ?? false) '__other__',
    ];

    return Drawer(
      width: MediaQuery.of(context).size.width * 0.82,
      child: GestureDetector(
        behavior: HitTestBehavior.translucent,
        onHorizontalDragEnd: (details) {
          if ((details.primaryVelocity ?? 0) < -280) {
            Navigator.of(context).pop();
          }
        },
        child: SafeArea(
          child: Column(
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 12, 8, 8),
              child: Row(
                children: [
                  Container(
                    width: 9,
                    height: 9,
                    decoration: BoxDecoration(color: statusColor, shape: BoxShape.circle),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      hostName,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w600),
                    ),
                  ),
                  IconButton(
                    tooltip: '刷新同步',
                    icon: const Icon(Icons.refresh_rounded, size: 20),
                    onPressed: () => c.refreshSnapshot(),
                  ),
                ],
              ),
            ),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 12),
              child: Row(
                children: [
                  Expanded(
                    child: FilledButton.tonalIcon(
                      style: FilledButton.styleFrom(
                        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 10),
                      ),
                      onPressed: () => _startNewChat(
                        agentId: _drawerAgentFilter ?? _effectiveAgentId,
                        closeDrawer: true,
                      ),
                      icon: const Icon(Icons.add_comment_rounded, size: 17),
                      label: const Text('新对话', maxLines: 1, softWrap: false),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: OutlinedButton.icon(
                      style: OutlinedButton.styleFrom(
                        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 10),
                      ),
                      onPressed: () => _showAddProjectDialog(
                        initialAgentId: _drawerAgentFilter ?? _effectiveAgentId,
                      ),
                      icon: const Icon(Icons.create_new_folder_outlined, size: 17),
                      label: const Text('添加项目', maxLines: 1, softWrap: false),
                    ),
                  ),
                ],
              ),
            ),
            if (c.agents.length > 1 ||
                c.hostAgents.any((h) => h.installed && !h.connected && h.launchable))
              Padding(
                padding: const EdgeInsets.fromLTRB(12, 8, 12, 0),
                child: SizedBox(
                  height: 36,
                  child: ListView(
                    scrollDirection: Axis.horizontal,
                    children: [
                      Padding(
                        padding: const EdgeInsets.only(right: 6),
                        child: ChoiceChip(
                          label: const Text('全部', style: TextStyle(fontSize: 12)),
                          selected: _drawerAgentFilter == null,
                          visualDensity: VisualDensity.compact,
                          onSelected: (_) => setState(() => _drawerAgentFilter = null),
                        ),
                      ),
                      for (final agent in c.agents)
                        Padding(
                          padding: const EdgeInsets.only(right: 6),
                          child: ChoiceChip(
                            label: Text(
                              _shortAgentName(agent.id),
                              style: const TextStyle(fontSize: 12),
                            ),
                            selected: _drawerAgentFilter == agent.id,
                            visualDensity: VisualDensity.compact,
                            onSelected: (_) => setState(() {
                              _drawerAgentFilter = agent.id;
                            }),
                          ),
                        ),
                      for (final off in c.hostAgents
                          .where((h) => h.installed && !h.connected && h.launchable))
                        Padding(
                          padding: const EdgeInsets.only(right: 6),
                          child: ActionChip(
                            avatar: c.isLaunchingAgent(off.id)
                                ? const SizedBox(
                                    width: 14,
                                    height: 14,
                                    child: CircularProgressIndicator(strokeWidth: 2),
                                  )
                                : Icon(
                                    Icons.play_arrow_rounded,
                                    size: 16,
                                    color: Colors.orange.shade400,
                                  ),
                            label: Text(
                              '启动 ${_shortAgentName(off.id)}',
                              style: const TextStyle(fontSize: 12),
                            ),
                            visualDensity: VisualDensity.compact,
                            onPressed: c.isLaunchingAgent(off.id)
                                ? null
                                : () => _launchOfflineAgent(off),
                          ),
                        ),
                    ],
                  ),
                ),
              ),
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 10, 12, 6),
              child: TextField(
                onChanged: (v) => setState(() => _drawerQuery = v.trim()),
                decoration: InputDecoration(
                  prefixIcon: const Icon(Icons.search_rounded, size: 18),
                  hintText: '搜索...',
                  hintMaxLines: 1,
                  isDense: true,
                  filled: true,
                  border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(12),
                    borderSide: BorderSide.none,
                  ),
                ),
              ),
            ),
            Expanded(
              child: orderedKeys.isEmpty
                  ? const Center(child: Text('暂无项目或对话'))
                  : ListView.builder(
                      padding: const EdgeInsets.only(bottom: 16),
                      itemCount: orderedKeys.length,
                      itemBuilder: (context, idx) {
                        final key = orderedKeys[idx];
                        final ws = wsMap[key];
                        final items = grouped[key] ?? const [];
                        return Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Padding(
                              padding: const EdgeInsets.fromLTRB(14, 12, 6, 2),
                              child: Row(
                                children: [
                                  if (ws != null)
                                    Container(
                                      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                                      margin: const EdgeInsets.only(right: 6),
                                      decoration: BoxDecoration(
                                        color: scheme.secondaryContainer.withValues(alpha: 0.7),
                                        borderRadius: BorderRadius.circular(6),
                                      ),
                                      child: Text(
                                        _shortAgentName(ws.agentId),
                                        style: TextStyle(
                                          fontSize: 10,
                                          fontWeight: FontWeight.w600,
                                          color: scheme.onSecondaryContainer,
                                        ),
                                      ),
                                    )
                                  else
                                    Padding(
                                      padding: const EdgeInsets.only(right: 6),
                                      child: Icon(
                                        Icons.folder_outlined,
                                        size: 15,
                                        color: scheme.onSurfaceVariant,
                                      ),
                                    ),
                                  Expanded(
                                    child: Text(
                                      ws?.title ?? '未分组对话',
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: TextStyle(
                                        fontSize: 12,
                                        fontWeight: FontWeight.w600,
                                        color: scheme.onSurfaceVariant,
                                      ),
                                    ),
                                  ),
                                  if (ws != null)
                                    IconButton(
                                      tooltip: '在此项目新建对话',
                                      icon: const Icon(Icons.add_rounded, size: 18),
                                      visualDensity: VisualDensity.compact,
                                      onPressed: () => _startNewChat(
                                        agentId: ws.agentId,
                                        workspaceId: ws.id,
                                        closeDrawer: true,
                                      ),
                                    ),
                                ],
                              ),
                            ),
                            for (final session in items)
                              ListTile(
                                dense: true,
                                selected: session.id == _activeSessionId,
                                selectedTileColor:
                                    scheme.primaryContainer.withValues(alpha: 0.35),
                                shape: RoundedRectangleBorder(
                                  borderRadius: BorderRadius.circular(10),
                                ),
                                contentPadding: const EdgeInsets.symmetric(horizontal: 12),
                                leading: session.running
                                    ? const SizedBox(
                                        width: 16,
                                        height: 16,
                                        child: CircularProgressIndicator(strokeWidth: 2),
                                      )
                                    : Icon(
                                        session.pinned
                                            ? Icons.push_pin_rounded
                                            : Icons.chat_bubble_outline_rounded,
                                        size: 17,
                                        color: session.pinned
                                            ? scheme.primary
                                            : scheme.onSurfaceVariant,
                                      ),
                                title: Text(
                                  session.title,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: const TextStyle(fontSize: 14),
                                ),
                                subtitle: ws == null
                                    ? Text(
                                        '$hostName · ${_shortAgentName(session.agentId)}',
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: TextStyle(
                                          fontSize: 11,
                                          color: scheme.onSurfaceVariant,
                                        ),
                                      )
                                    : null,
                                trailing: Text(
                                  _formatTime(session.updatedAt),
                                  style: TextStyle(
                                    fontSize: 11,
                                    color: scheme.onSurfaceVariant,
                                  ),
                                ),
                                onTap: () => _selectExistingSession(session),
                                onLongPress: () => _showSessionActions(session),
                              ),
                          ],
                        );
                      },
                    ),
            ),
            const Divider(height: 1),
            ListTile(
              dense: true,
              leading: const Icon(Icons.settings_outlined, size: 20),
              title: const Text('设置'),
              subtitle: const Text('主机管理、主题与对话偏好', style: TextStyle(fontSize: 11)),
              trailing: const Icon(Icons.chevron_right_rounded, size: 18),
              onTap: () {
                Navigator.of(context).pop();
                Navigator.of(context).push(
                  MaterialPageRoute(
                    builder: (_) => SettingsScreen(
                      controller: c,
                      settings: widget.settings,
                    ),
                  ),
                );
              },
            ),
          ],
        ),
        ),
      ),
    );
  }
}

class _HostDirectoryPickerSheet extends StatefulWidget {
  final BridgeController controller;

  const _HostDirectoryPickerSheet({required this.controller});

  @override
  State<_HostDirectoryPickerSheet> createState() => _HostDirectoryPickerSheetState();
}

class _HostDirectoryPickerSheetState extends State<_HostDirectoryPickerSheet> {
  String _currentPath = '';
  String? _parentPath;
  List<Map<String, String>> _dirs = const [];
  bool _loading = true;
  String? _error;

  @override
  void initState() {
    super.initState();
    _loadDir('');
  }

  Future<void> _loadDir(String path) async {
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final res = await widget.controller.fetchHostDirs(path: path);
      final rawDirs = (res['dirs'] as List? ?? const []);
      final list = <Map<String, String>>[];
      for (final item in rawDirs) {
        if (item is Map) {
          list.add({
            'name': (item['name'] ?? '').toString(),
            'path': (item['path'] ?? '').toString(),
          });
        }
      }
      if (mounted) {
        setState(() {
          _currentPath = (res['currentPath'] ?? path).toString();
          _parentPath = res['parentPath']?.toString();
          _dirs = list;
          _loading = false;
        });
      }
    } catch (e) {
      if (mounted) {
        setState(() {
          _error = e.toString();
          _loading = false;
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return SafeArea(
      child: SizedBox(
        height: MediaQuery.of(context).size.height * 0.68,
        child: Column(
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 4, 12, 8),
              child: Row(
                children: [
                  if (_currentPath.isNotEmpty)
                    IconButton(
                      tooltip: '上一级',
                      icon: const Icon(Icons.arrow_upward_rounded),
                      onPressed: () => _loadDir(_parentPath ?? ''),
                    ),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        const Text(
                          '浏览电脑文件夹',
                          style: TextStyle(fontSize: 15, fontWeight: FontWeight.w600),
                        ),
                        Text(
                          _currentPath.isEmpty ? '选择磁盘' : _currentPath,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(fontSize: 11, color: scheme.onSurfaceVariant),
                        ),
                      ],
                    ),
                  ),
                  FilledButton(
                    onPressed: _currentPath.isEmpty
                        ? null
                        : () => Navigator.pop(context, _currentPath),
                    child: const Text('选此目录'),
                  ),
                ],
              ),
            ),
            const Divider(height: 1),
            Expanded(
              child: _loading
                  ? const Center(child: CircularProgressIndicator())
                  : _error != null
                      ? Center(
                          child: Padding(
                            padding: const EdgeInsets.all(20),
                            child: Text('读取失败: $_error'),
                          ),
                        )
                      : _dirs.isEmpty
                          ? const Center(child: Text('此目录下没有子文件夹，可直接点右上角“选此目录”'))
                          : ListView.builder(
                              itemCount: _dirs.length,
                              itemBuilder: (_, idx) {
                                final d = _dirs[idx];
                                return ListTile(
                                  dense: true,
                                  leading: Icon(Icons.folder_rounded, color: scheme.primary),
                                  title: Text(
                                    d['name'] ?? '',
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                  ),
                                  trailing: const Icon(Icons.chevron_right_rounded, size: 18),
                                  onTap: () => _loadDir(d['path'] ?? ''),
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

class _MessageBubble extends StatelessWidget {
  final BridgeMessage message;
  final bool autoExpandReasoning;
  final VoidCallback onExpand;

  const _MessageBubble({
    required this.message,
    this.autoExpandReasoning = false,
    required this.onExpand,
  });

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final isUser = message.role == 'user';
    final isTool = message.role == 'tool';

    if (isUser) {
      final text = message.blocks.map((b) => b.text).join('\n');
      return Align(
        alignment: Alignment.centerRight,
        child: Container(
          margin: const EdgeInsets.only(bottom: 10, left: 48),
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
          decoration: BoxDecoration(
            color: scheme.primary,
            borderRadius: BorderRadius.circular(16),
          ),
          child: SelectableText(
            text,
            style: TextStyle(color: scheme.onPrimary, fontSize: 15, height: 1.45),
          ),
        ),
      );
    }

    final hasMainText = message.blocks.any((b) => b.type == 'text' && b.text.trim().isNotEmpty);

    return Align(
      alignment: Alignment.centerLeft,
      child: Container(
        margin: EdgeInsets.only(bottom: hasMainText ? 8 : 4, right: hasMainText ? 12 : 28),
        padding: hasMainText
            ? const EdgeInsets.symmetric(horizontal: 12, vertical: 9)
            : const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
        decoration: BoxDecoration(
          color: (isTool || !hasMainText)
              ? scheme.surfaceContainerHighest.withValues(alpha: 0.32)
              : scheme.surfaceContainerHigh,
          borderRadius: BorderRadius.circular(hasMainText ? 14 : 10),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            for (final block in message.blocks) _buildBlock(context, block),
            if (message.interrupted)
              Padding(
                padding: const EdgeInsets.only(top: 4),
                child: Text(
                  '已中断',
                  style: TextStyle(fontSize: 11, color: scheme.error),
                ),
              ),
          ],
        ),
      ),
    );
  }

  Widget _buildBlock(BuildContext context, MessageBlock block) {
    final scheme = Theme.of(context).colorScheme;
    switch (block.type) {
      case 'reasoning':
        return _CompactCollapsibleBlock(
          icon: Icons.psychology_outlined,
          iconColor: scheme.onSurfaceVariant,
          title: '思考 · ${block.text.length} 字',
          initiallyExpanded: autoExpandReasoning,
          child: Container(
            width: double.infinity,
            margin: const EdgeInsets.only(top: 4, bottom: 2),
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
            decoration: BoxDecoration(
              color: scheme.surface.withValues(alpha: 0.6),
              borderRadius: BorderRadius.circular(8),
            ),
            child: SelectableText(
              block.text,
              style: TextStyle(fontSize: 11.5, color: scheme.onSurfaceVariant, height: 1.38),
            ),
          ),
        );
      case 'tool_call':
        return _CompactCollapsibleBlock(
          icon: Icons.build_outlined,
          iconColor: scheme.onSurfaceVariant,
          title: '工具: ${block.name}',
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Container(
                width: double.infinity,
                margin: const EdgeInsets.only(top: 4),
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
                decoration: BoxDecoration(
                  color: scheme.surface.withValues(alpha: 0.65),
                  borderRadius: BorderRadius.circular(8),
                ),
                child: SelectableText(
                  block.text,
                  style: const TextStyle(fontFamily: 'monospace', fontSize: 11.5),
                ),
              ),
              if (block.truncated)
                TextButton(
                  style: TextButton.styleFrom(
                    padding: const EdgeInsets.symmetric(horizontal: 4),
                    minimumSize: const Size(0, 28),
                    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  ),
                  onPressed: onExpand,
                  child: const Text('展开完整参数', style: TextStyle(fontSize: 11.5)),
                ),
            ],
          ),
        );
      case 'tool_result':
        return _CompactCollapsibleBlock(
          icon: block.isError ? Icons.error_outline : Icons.check_circle_outline,
          iconColor: block.isError ? scheme.error : Colors.green.shade400,
          title: '结果${block.name.isNotEmpty ? ": ${block.name}" : ""}'
              '${block.truncated ? " · ${block.totalChars} 字" : ""}',
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Container(
                width: double.infinity,
                margin: const EdgeInsets.only(top: 4),
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
                decoration: BoxDecoration(
                  color: scheme.surface.withValues(alpha: 0.7),
                  borderRadius: BorderRadius.circular(8),
                ),
                child: SelectableText(
                  block.text,
                  style: const TextStyle(fontFamily: 'monospace', fontSize: 11.5),
                ),
              ),
              if (block.truncated)
                TextButton(
                  style: TextButton.styleFrom(
                    padding: const EdgeInsets.symmetric(horizontal: 4),
                    minimumSize: const Size(0, 28),
                    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  ),
                  onPressed: onExpand,
                  child: Text(
                    '加载完整输出 (${block.totalChars} 字)',
                    style: const TextStyle(fontSize: 11.5),
                  ),
                ),
            ],
          ),
        );
      default:
        return Padding(
          padding: const EdgeInsets.symmetric(vertical: 2),
          child: MarkdownBody(
            data: block.text,
            selectable: true,
            styleSheet: MarkdownStyleSheet.fromTheme(Theme.of(context)).copyWith(
              p: const TextStyle(fontSize: 15, height: 1.5),
              code: TextStyle(
                fontFamily: 'monospace',
                fontSize: 13,
                backgroundColor: scheme.surface.withValues(alpha: 0.7),
              ),
              codeblockDecoration: BoxDecoration(
                color: scheme.surface.withValues(alpha: 0.75),
                borderRadius: BorderRadius.circular(8),
              ),
              tableBorder: TableBorder.all(
                color: scheme.outlineVariant.withValues(alpha: 0.6),
                width: 0.8,
              ),
              tableCellsPadding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
            ),
          ),
        );
    }
  }
}

class _StreamingBubble extends StatelessWidget {
  final ActiveStreamBuffer buffer;

  const _StreamingBubble({required this.buffer});

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final reasoning = buffer.reasoning.toString();
    final text = buffer.text.toString();
    return Align(
      alignment: Alignment.centerLeft,
      child: Container(
        margin: const EdgeInsets.only(bottom: 10, right: 14),
        padding: const EdgeInsets.all(12),
        decoration: BoxDecoration(
          color: scheme.surfaceContainerHigh,
          borderRadius: BorderRadius.circular(14),
          border: Border.all(color: scheme.primary.withValues(alpha: 0.35)),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (reasoning.isNotEmpty)
              Padding(
                padding: const EdgeInsets.only(bottom: 6),
                child: Text(
                  '思考中: $reasoning',
                  style: TextStyle(fontSize: 12, color: scheme.onSurfaceVariant),
                ),
              ),
            Text(
              text.isEmpty ? '正在生成...' : '$text▍',
              style: const TextStyle(fontSize: 15, height: 1.5),
            ),
          ],
        ),
      ),
    );
  }
}

class _ApprovalBanner extends StatelessWidget {
  final PendingApproval approval;
  final void Function(bool allow) onDecide;

  const _ApprovalBanner({required this.approval, required this.onDecide});

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(12),
      color: scheme.tertiaryContainer,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            '请求审批: ${approval.toolName}',
            style: TextStyle(
              fontWeight: FontWeight.bold,
              color: scheme.onTertiaryContainer,
            ),
          ),
          if (approval.reason != null && approval.reason!.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(top: 4),
              child: Text(
                approval.reason!,
                style: TextStyle(fontSize: 12, color: scheme.onTertiaryContainer),
              ),
            ),
          const SizedBox(height: 8),
          Row(
            mainAxisAlignment: MainAxisAlignment.end,
            children: [
              OutlinedButton(
                onPressed: () => onDecide(false),
                child: const Text('拒绝'),
              ),
              const SizedBox(width: 8),
              FilledButton(
                onPressed: () => onDecide(true),
                child: const Text('允许本次'),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

class _CompactCollapsibleBlock extends StatefulWidget {
  final IconData icon;
  final Color iconColor;
  final String title;
  final bool initiallyExpanded;
  final Widget child;

  const _CompactCollapsibleBlock({
    required this.icon,
    required this.iconColor,
    required this.title,
    this.initiallyExpanded = false,
    required this.child,
  });

  @override
  State<_CompactCollapsibleBlock> createState() => _CompactCollapsibleBlockState();
}

class _CompactCollapsibleBlockState extends State<_CompactCollapsibleBlock> {
  late bool _expanded = widget.initiallyExpanded;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 1.5),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          InkWell(
            borderRadius: BorderRadius.circular(6),
            onTap: () => setState(() => _expanded = !_expanded),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 3),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(widget.icon, size: 13, color: widget.iconColor),
                  const SizedBox(width: 5),
                  Flexible(
                    child: Text(
                      widget.title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 11.5,
                        color: scheme.onSurfaceVariant,
                      ),
                    ),
                  ),
                  const SizedBox(width: 3),
                  Icon(
                    _expanded ? Icons.expand_less_rounded : Icons.expand_more_rounded,
                    size: 15,
                    color: scheme.onSurfaceVariant,
                  ),
                ],
              ),
            ),
          ),
          if (_expanded) widget.child,
        ],
      ),
    );
  }
}
