import 'dart:async';
import 'dart:math' as math;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_markdown_plus/flutter_markdown_plus.dart';
import '../models/bridge_models.dart';
import '../models/project_list.dart';
import '../models/session_options.dart';
import '../models/chat_file.dart';
import 'chat_files.dart';
import 'conversation_controls.dart';
import 'send_feedback.dart';
import 'side_chats.dart';
import 'slash_commands.dart';
import '../services/app_settings.dart';
import '../services/bridge_controller.dart';
import 'connect_screen.dart';
import 'settings_screen.dart';
import 'session_options_sheet.dart';

class WorkspaceHomeScreen extends StatefulWidget {
  final BridgeController controller;
  final AppSettings settings;

  const WorkspaceHomeScreen({
    super.key,
    required this.controller,
    required this.settings,
  });

  @override
  State<WorkspaceHomeScreen> createState() => WorkspaceHomeScreenState();
}

class WorkspaceHomeScreenState extends State<WorkspaceHomeScreen>
    with SingleTickerProviderStateMixin {
  final TextEditingController _input = TextEditingController();
  final ScrollController _scroll = ScrollController();

  late final AnimationController _drawerController;
  bool _drawerOpenState = false;
  bool _dragStartedOpen = false;
  final _chatScaffold = GlobalKey<ScaffoldState>();
  double _dragDistance = 0;
  String? _lastHostId;

  String? _activeSessionId;
  String? _selectedWorkspaceId;
  String? _selectedAgentId;
  String? _drawerAgentFilter;
  final _lastWorkspaceByAgent = <String, String>{};
  String _drawerQuery = '';
  String? _activeDraftKey;
  bool _restoringDraft = false;
  bool _pendingInitialDraftRestore = false;

  static const _deviceChannel = MethodChannel('agent_bridge/device');

  bool _loadingSession = false;
  bool _sending = false;
  final _fileDrafts = <String, List<PickedChatFile>>{};
  final _draftOptions = <String, Map<OptionKind, SessionChoice>>{};
  final _hasInputText = ValueNotifier(false);
  SendFeedback? _feedback;
  Timer? _feedbackTimer;
  bool _recording = false;
  String? _recordingDraftKey;
  bool _startingRecording = false;
  bool _transcribing = false;
  double _micLevel = 0.0;
  DateTime? _recordingStartedAt;
  int _recordingSeconds = 0;
  String? _voiceNotice;
  Timer? _micLevelTimer;
  Timer? _voiceNoticeTimer;
  String? _sessionError;
  bool _olderLoadArmed = true;
  DateTime? _lastOlderLoadAt;

  @override
  void initState() {
    super.initState();
    _drawerController = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 110),
      reverseDuration: const Duration(milliseconds: 95),
    )..addListener(_onDrawerAnimChanged);
    _lastHostId = widget.controller.hostConfig?.id;
    _input.addListener(_onInputChanged);
    _scroll.addListener(_onScroll);
    widget.controller.addListener(_onControllerChanged);
    widget.settings.addListener(_onSettingsChanged);
    _syncDefaultSelections();
    _activeDraftKey = _currentDraftKey();
    if (_activeDraftKey != null) {
      if (widget.settings.draftsLoaded) {
        final saved = widget.settings.inputDraftFor(_activeDraftKey!);
        if (saved.isNotEmpty) {
          _setInputTextFromDraft(saved);
        }
      } else {
        _pendingInitialDraftRestore = true;
      }
    }
  }

  String _sessionDraftKey(String hostId, String agentId, String sessionId) =>
      'host::$hostId::session::$agentId::$sessionId';

  String? _currentDraftKey() {
    final hostId = widget.controller.hostConfig?.id ?? _lastHostId;
    if (hostId == null || hostId.isEmpty) return null;
    final sid = _activeSessionId;
    if (sid != null && sid.isNotEmpty) {
      return _sessionDraftKey(hostId, _effectiveAgentId, sid);
    }
    if (_effectiveAgentId.isEmpty) return null;
    return 'host::$hostId::new::$_effectiveAgentId::${_selectedWorkspaceId ?? ''}';
  }

  void _setInputTextFromDraft(String text) {
    _restoringDraft = true;
    _input.value = TextEditingValue(
      text: text,
      selection: TextSelection.collapsed(offset: text.length),
    );
    _restoringDraft = false;
  }

  void _onInputChanged() {
    _hasInputText.value = _input.text.isNotEmpty;
    if (_restoringDraft) return;
    final key = _activeDraftKey ?? _currentDraftKey();
    if (key == null) return;
    _activeDraftKey = key;
    widget.settings.setInputDraft(key, _input.text);
  }

  void _clearInputText() {
    _input.value = TextEditingValue.empty;
    final key = _activeDraftKey ?? _currentDraftKey();
    if (key != null) {
      unawaited(widget.settings.removeInputDraft(key));
    }
  }

  void _onSettingsChanged() {
    if (!_pendingInitialDraftRestore || !widget.settings.draftsLoaded) return;
    _pendingInitialDraftRestore = false;
    final key = _activeDraftKey ?? _currentDraftKey();
    if (key == null) return;
    _activeDraftKey = key;
    if (_input.text.isEmpty) {
      final saved = widget.settings.inputDraftFor(key);
      if (saved.isNotEmpty) {
        _setInputTextFromDraft(saved);
      }
    }
  }

  void _syncDraftContext({bool saveCurrent = true, bool flush = true}) {
    final nextKey = _currentDraftKey();
    if (nextKey == _activeDraftKey) return;
    _feedback?.decide(false);
    _feedback = null;
    _feedbackTimer?.cancel();
    if (saveCurrent && _activeDraftKey != null) {
      widget.settings.setInputDraft(_activeDraftKey!, _input.text);
    }
    _activeDraftKey = nextKey;
    final restored = nextKey == null ? '' : widget.settings.inputDraftFor(nextKey);
    _setInputTextFromDraft(restored);
    if (flush) {
      widget.settings.flushInputDrafts();
    }
  }

  void _onDrawerAnimChanged() {
    final open = _drawerController.value > 0.01;
    if (open != _drawerOpenState && mounted) {
      setState(() => _drawerOpenState = open);
    }
  }

  bool get _isDrawerOpen => _drawerController.value > 0.5;

  bool get _hasSideChats => _effectiveAgentId == 'codex' || _effectiveAgentId == 'antigravity';

  void _openSideChats() {
    FocusManager.instance.primaryFocus?.unfocus();
    if (_drawerController.value > 0) _closeDrawer();
    _chatScaffold.currentState?.openEndDrawer();
  }

  void _openDrawer() {
    FocusManager.instance.primaryFocus?.unfocus();
    _drawerController.animateTo(
      1.0,
      duration: const Duration(milliseconds: 110),
      curve: Curves.easeOutCubic,
    );
  }

  void _closeDrawer() {
    _drawerController.animateTo(
      0.0,
      duration: const Duration(milliseconds: 95),
      curve: Curves.easeOutCubic,
    );
  }

  void _onControllerChanged() {
    final currentHostId = widget.controller.hostConfig?.id;
    var hostSwitched = false;
    if (currentHostId != _lastHostId) {
      if (_recording) unawaited(_cancelVoiceRecording());
      hostSwitched = true;
      if (_activeDraftKey != null) {
        widget.settings.setInputDraft(_activeDraftKey!, _input.text);
        widget.settings.flushInputDrafts();
      }
      _lastHostId = currentHostId;
      _chatScaffold.currentState?.closeEndDrawer();
      _fileDrafts.clear();
      _draftOptions.clear();
      _lastWorkspaceByAgent.clear();
      setState(() {
        _activeSessionId = null;
        _selectedWorkspaceId = null;
        _selectedAgentId = null;
        _drawerAgentFilter = null;
        _loadingSession = false;
        _sessionError = null;
      });
    }
    final prevAgent = _selectedAgentId;
    final prevWorkspace = _selectedWorkspaceId;
    final available = widget.controller.agents.map((a) => a.id).toSet();
    final disconnected = prevAgent != null && !available.contains(prevAgent);
    if (!available.contains(_drawerAgentFilter)) _drawerAgentFilter = null;
    if (disconnected) {
      _selectedAgentId = null;
      _draftOptions.clear();
    }
    _syncDefaultSelections();
    if (hostSwitched) {
      _syncDraftContext(saveCurrent: false);
    } else if (disconnected && _activeSessionId == null) {
      _syncDraftContext();
    } else if (_activeSessionId == null &&
        (prevAgent != _selectedAgentId || prevWorkspace != _selectedWorkspaceId)) {
      final nextKey = _currentDraftKey();
      if (nextKey != _activeDraftKey) {
        if (_input.text.isEmpty) {
          _syncDraftContext(saveCurrent: false, flush: false);
        } else {
          final oldKey = _activeDraftKey;
          _activeDraftKey = nextKey;
          if (oldKey != null) {
            widget.settings.setInputDraft(oldKey, '');
          }
          if (nextKey != null) {
            widget.settings.setInputDraft(nextKey, _input.text);
          }
        }
      }
    }
    // If the currently open session was deleted/archived (from desktop or mobile),
    // smoothly fall back to a fresh new-chat composer.
    if (_activeSessionId != null &&
        !widget.controller.sessions.any((s) => s.id == _activeSessionId)) {
      if (_activeDraftKey != null && !disconnected) {
        widget.settings.removeInputDraft(_activeDraftKey!);
      }
      widget.controller.setActiveViewingSession(null);
      setState(() {
        _activeSessionId = null;
        _sessionError = null;
      });
      _syncDraftContext(saveCurrent: disconnected);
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
    if (_selectedAgentId == 'dot' && _activeSessionId == null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && _selectedAgentId == 'dot' && _activeSessionId == null) _openDot();
      });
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
      if (s.id == _activeSessionId && s.agentId == _selectedAgentId) return s;
    }
    return null;
  }

  BridgeWorkspace? get _selectedWorkspace {
    final session = _activeSession;
    final targetId = session == null ? _selectedWorkspaceId : session.workspaceId;
    if (targetId == null) return null;
    for (final w in widget.controller.workspaces) {
      if (w.id == targetId && w.agentId == _effectiveAgentId) return w;
    }
    return null;
  }

  String get _effectiveAgentId {
    return _activeSession?.agentId ??
        _selectedAgentId ??
        (widget.controller.agents.isNotEmpty
            ? widget.controller.agents.first.id
            : '');
  }

  void _onScroll() {
    if (!_scroll.hasClients) return;
    final active = _activeSession;
    if (active == null) return;
    final pos = _scroll.position;
    final distFromTop = pos.extentAfter;
    if (distFromTop > 180) {
      _olderLoadArmed = true;
      return;
    }
    if (pos.maxScrollExtent <= 0 || pos.pixels <= 0) return;
    if (!_olderLoadArmed) return;
    if (!widget.controller.hasMoreFor(active.id) ||
        widget.controller.isLoadingOlderFor(active.id)) {
      return;
    }
    final now = DateTime.now();
    if (_lastOlderLoadAt != null &&
        now.difference(_lastOlderLoadAt!) < const Duration(milliseconds: 900)) {
      return;
    }
    if (distFromTop <= 80) {
      _olderLoadArmed = false;
      _lastOlderLoadAt = now;
      widget.controller.loadOlderMessages(active, limit: widget.settings.messagePageSize);
    }
  }

  void _triggerManualLoadOlder(BridgeSessionSummary active) {
    if (!widget.controller.hasMoreFor(active.id) ||
        widget.controller.isLoadingOlderFor(active.id)) {
      return;
    }
    _olderLoadArmed = false;
    _lastOlderLoadAt = DateTime.now();
    widget.controller.loadOlderMessages(active, limit: widget.settings.messagePageSize);
  }

  void _jumpToBottom() {
    if (!_scroll.hasClients) return;
    _scroll.jumpTo(0);
  }

  Future<void> openNotification(BridgeSessionSummary session) => _selectExistingSession(session);

  Future<void> _selectExistingSession(BridgeSessionSummary session) async {
    _chatScaffold.currentState?.closeEndDrawer();
    if (_recording) {
      unawaited(_cancelVoiceRecording());
    }
    final previous = _activeSession;
    _rememberWorkspace();
    if (previous != null && previous.id != session.id) {
      widget.controller.closeSession(previous);
    }
    setState(() {
      _activeSessionId = session.id;
      _selectedAgentId = session.agentId;
      _selectedWorkspaceId = session.workspaceId;
      if (_drawerAgentFilter != null) _drawerAgentFilter = session.agentId;
      _loadingSession = true;
      _sessionError = null;
      _olderLoadArmed = true;
      _lastOlderLoadAt = null;
    });
    _syncDraftContext();
    if (_isDrawerOpen || _drawerController.value > 0) {
      _closeDrawer();
    }
    widget.controller.setActiveViewingSession(session.id);
    final openedKey = _currentDraftKey();
    try {
      await widget.controller.openSession(session, limit: widget.settings.messagePageSize);
      if (mounted && _currentDraftKey() == openedKey) {
        setState(() => _loadingSession = false);
        WidgetsBinding.instance.addPostFrameCallback((_) => _jumpToBottom());
      }
    } catch (e) {
      if (mounted && _currentDraftKey() == openedKey) {
        setState(() {
          _loadingSession = false;
          _sessionError = e.toString();
        });
      }
    }
  }

  void _rememberWorkspace() {
    final id = _selectedWorkspace?.id;
    if (id != null) _lastWorkspaceByAgent[_effectiveAgentId] = id;
  }

  void _chooseDrawerAgent(String agentId) {
    if (_sending || !widget.controller.agents.any((a) => a.id == agentId)) return;
    setState(() => _drawerAgentFilter = agentId);
    if (agentId == 'dot' || agentId != _effectiveAgentId) _startNewChat(agentId: agentId);
  }

  void _openDot() {
    final room = widget.controller.sessions.where((s) => s.agentId == 'dot').firstOrNull;
    if (room != null) unawaited(_selectExistingSession(room));
  }

  void _startNewChat({String? agentId, String? workspaceId, bool closeDrawer = false}) {
    if ((agentId ?? _effectiveAgentId) == 'dot') return _openDot();
    _rememberWorkspace();
    if (_recording) {
      unawaited(_cancelVoiceRecording());
    }
    final previous = _activeSession;
    if (previous != null) {
      widget.controller.closeSession(previous);
    }
    widget.controller.setActiveViewingSession(null);
    setState(() {
      _activeSessionId = null;
      _sessionError = null;
      _loadingSession = false;
      if (agentId != null) {
        _selectedAgentId = agentId;
        if (_drawerAgentFilter != null) _drawerAgentFilter = agentId;
      }
      if (workspaceId != null) {
        _selectedWorkspaceId = workspaceId;
      } else if (agentId != null) {
        final agentWs = widget.controller.workspaces
            .where((w) => w.agentId == agentId)
            .toList();
        final last = _lastWorkspaceByAgent[agentId];
        _selectedWorkspaceId = agentWs.any((w) => w.id == last) ? last : agentWs.firstOrNull?.id;
      }
    });
    _syncDraftContext();
    if (closeDrawer && (_isDrawerOpen || _drawerController.value > 0)) {
      _closeDrawer();
    }
  }

  String _composeVoiceText(String base, String speech) {
    final cleanSpeech = speech.trim();
    if (cleanSpeech.isEmpty) return base;
    if (base.trim().isEmpty) return cleanSpeech;
    return '$base $cleanSpeech';
  }

  String _formatRecordingDuration(int seconds) {
    final m = (seconds ~/ 60).toString().padLeft(2, '0');
    final s = (seconds % 60).toString().padLeft(2, '0');
    return '$m:$s';
  }

  void _stopVoiceTimers() {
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

  Future<void> _toggleVoiceRecording() async {
    if (_transcribing || _sending || _startingRecording) return;
    if (!_recording) {
      final draftKey = _currentDraftKey();
      if (draftKey == null) {
        _showVoiceNotice('请先连接电脑并选择 Agent');
        return;
      }
      _startingRecording = true;
      try {
        await _deviceChannel.invokeMethod('startRecording');
        if (!mounted || draftKey != _currentDraftKey()) {
          await _deviceChannel.invokeMethod('cancelRecording');
          if (mounted) _showVoiceNotice('录音目标已变化，已取消录音');
          return;
        }
        _recordingDraftKey = draftKey;
        _recordingStartedAt = DateTime.now();
        _voiceNoticeTimer?.cancel();
        setState(() {
          _recording = true;
          _recordingSeconds = 0;
          _micLevel = 0.0;
          _voiceNotice = null;
        });

        // Smooth live mic level bar & recording timer (every 150ms) — never overwrites input text
        _micLevelTimer = Timer.periodic(const Duration(milliseconds: 150), (_) async {
          if (!_recording || !mounted) return;
          final elapsed = _recordingStartedAt == null
              ? 0
              : DateTime.now().difference(_recordingStartedAt!).inSeconds;
          try {
            final lvl = await _deviceChannel.invokeMethod<double>('getAudioLevel');
            if (_recording && mounted) {
              setState(() {
                if (lvl != null) _micLevel = lvl.clamp(0.0, 1.0);
                _recordingSeconds = elapsed;
              });
            }
          } catch (_) {
            if (_recording && mounted && elapsed != _recordingSeconds) {
              setState(() => _recordingSeconds = elapsed);
            }
          }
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
      } finally {
        _startingRecording = false;
      }
      return;
    }

    // Stop recording -> submit complete 16kHz WAV to configured ASR provider
    final draftKey = _recordingDraftKey;
    final host = widget.controller.hostConfig?.id;
    final session = _activeSession;
    if (draftKey == null || host == null || draftKey != _currentDraftKey()) {
      await _cancelVoiceRecording();
      _showVoiceNotice('录音目标已变化，已取消录音');
      return;
    }
    _recordingDraftKey = null;
    _stopVoiceTimers();
    _recordingStartedAt = null;
    setState(() {
      _recording = false;
      _transcribing = true;
      _micLevel = 0.0;
      _recordingSeconds = 0;
    });
    try {
      final wav = await _deviceChannel.invokeMethod<Uint8List>('stopRecording');
      if (!mounted) return;
      if (host != widget.controller.hostConfig?.id) {
        _showVoiceNotice('已切换电脑，未提交录音');
        return;
      }
      if (wav == null || wav.length < 1644) {
        throw Exception('录音时间过短，请重试');
      }
      final res = await widget.controller.transcribeVoice(
        wavBytes: wav,
        mode: 'final',
        language: widget.settings.voiceLanguage,
      );
      if (!mounted) return;
      final finalText = (res['text'] ?? '').toString().trim();
      if (host != widget.controller.hostConfig?.id) {
        _showVoiceNotice('已切换电脑，未写入识别结果');
      } else if (finalText.isEmpty) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('未识别到清晰语音，请靠近麦克风重试')),
        );
      } else if (draftKey != _currentDraftKey()) {
        // A notification can change the visible conversation while ASR is pending.
        if (session != null &&
            !widget.controller.sessions.any(
              (s) => s.agentId == session.agentId && s.id == session.id,
            )) {
          _showVoiceNotice('原对话已不可用，未写入识别结果');
          return;
        }
        final drafts = widget.settings;
        drafts.setInputDraft(
          draftKey,
          _composeVoiceText(drafts.inputDraftFor(draftKey), finalText),
        );
        unawaited(drafts.flushInputDrafts());
        _showVoiceNotice('语音已追加到原草稿');
      } else {
        // Append to CURRENT input text (respecting any manual edits or deletions)
        final next = _composeVoiceText(_input.text, finalText);
        _input.value = TextEditingValue(
          text: next,
          selection: TextSelection.collapsed(offset: next.length),
        );
        final label = (res['engineLabel'] ?? '').toString().trim();
        final ms = (res['durationMs'] as num?)?.toInt();
        final prefix = label.isNotEmpty ? label : '识别完成';
        _showVoiceNotice(ms != null ? '$prefix (${ms}ms)' : prefix);
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('语音识别失败: $e')),
        );
      }
    } finally {
      if (mounted) setState(() => _transcribing = false);
    }
  }

  Future<void> _cancelVoiceRecording() async {
    if (!_recording) return;
    _recordingDraftKey = null;
    _stopVoiceTimers();
    _recordingStartedAt = null;
    setState(() {
      _recording = false;
      _micLevel = 0.0;
      _recordingSeconds = 0;
    });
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

  List<PickedChatFile> _pendingFiles() =>
      _fileDrafts[_currentDraftKey()] ?? const [];

  Future<void> _pickFiles({bool? images}) async {
    final key = _currentDraftKey();
    if (key == null || _sending) return;
    try {
      await widget.controller.client.requireAttachments(_effectiveAgentId);
      if (!mounted || key != _currentDraftKey()) return;
      final picked = await pickChatFiles(context, images: images);
      if (!mounted || key != _currentDraftKey() || picked.isEmpty) return;
      final files = [..._pendingFiles(), ...picked];
      if (files.length > 6 || files.fold<int>(0, (n, f) => n + f.bytes.length) > 8 * 1024 * 1024) {
        throw StateError('每条消息最多 6 个附件，合计不超过 8 MB');
      }
      setState(() => _fileDrafts[key] = files);
    } catch (e) {
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(e is PlatformException ? e.message ?? '无法读取文件' : e.toString())));
    }
  }

  Future<void> _runCommand(ChatCommand command) async {
    if (_sending) return;
    _input.clear();
    FocusScope.of(context).unfocus();
    switch (command) {
      case ChatCommand.model:
        await _showSessionOptions();
      case ChatCommand.permissions:
        await _showSessionOptions(initial: OptionKind.permission);
      case ChatCommand.file:
        await _pickFiles(images: false);
      case ChatCommand.image:
        await _pickFiles(images: true);
      case ChatCommand.project:
        await _showProjectPicker();
      case ChatCommand.agent:
        await _showAgentPicker();
      case ChatCommand.newChat:
        _startNewChat();
      case ChatCommand.stop:
        final active = _activeSession;
        if (active != null) await widget.controller.cancelSession(active);
    }
  }

  bool get _canEditOptions {
    final session = _activeSession;
    final controller = widget.controller;
    return controller.agents.isNotEmpty && !_sending && !_loadingSession &&
        (session == null || !controller.isSessionRunning(session));
  }

  Future<void> _showSessionOptions({OptionKind initial = OptionKind.model}) async {
    final controller = widget.controller;
    final host = controller.hostConfig;
    final key = _currentDraftKey();
    if (host == null || key == null) return;
    final session = _activeSession;
    final agentId = _effectiveAgentId;
    final draft = session == null
        ? _draftOptions.putIfAbsent(key, () => <OptionKind, SessionChoice>{})
        : const <OptionKind, SessionChoice>{};
    void checkTarget() {
      if (!mounted || key != _currentDraftKey() || controller.hostConfig?.id != host.id) {
        throw StateError('目标对话已变化，请重新打开设置');
      }
    }

    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      useSafeArea: true,
      builder: (_) => SessionOptionsSheet(
        initialTab: initial,
        title: '${host.hostName} · ${_shortAgentName(agentId)} · ${session?.title ?? "新对话"}',
        draft: draft,
        load: () async {
          checkTarget();
          final options = await controller.client.sessionOptions(agentId, session?.id);
          checkTarget();
          return options;
        },
        select: (choice) async {
          checkTarget();
          if (session == null) {
            setState(() => draft[choice.kind] = choice);
            return false;
          }
          return controller.selectOption(host.id, session, choice);
        },
      ),
    );
  }

  Future<void> _send() async {
    final text = _input.text.trim();
    if (_sending) return;
    final files = _pendingFiles();
    if (text.isEmpty && files.isEmpty) return;
    if (_effectiveAgentId == 'dot' && _activeSession == null) return;
    if (_effectiveAgentId != 'dot' && text.startsWith('/')) {
      final current = _activeSession;
      final commands = ChatCommand.matches(text, running: current != null && widget.controller.isSessionRunning(current));
      for (final command in commands) {
        if ('/${command.key}' == text.toLowerCase()) return _runCommand(command);
      }
    }

    final sendDraftKey = _activeDraftKey ?? _currentDraftKey();
    if (files.isNotEmpty) {
      try {
        await widget.controller.client.requireAttachments(_effectiveAgentId);
      } catch (error) {
        if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(error.toString())));
        return;
      }
      if (!mounted || _sending || sendDraftKey != _currentDraftKey() || text != _input.text.trim()) return;
    }
    final settings = widget.settings;
    var restoreKey = sendDraftKey;
    final hostId = widget.controller.hostConfig?.id;
    final choices = _activeSession == null
        ? [for (final kind in OptionKind.values) ?_draftOptions[sendDraftKey]?[kind]]
        : const <SessionChoice>[];
    final feedback = SendFeedback(
      sendDraftKey, text.isNotEmpty ? text : files.first.name,
      _activeSessionId == null ? -1 : widget.controller.messagesFor(_activeSessionId!).lastOrNull?.seq ?? -1,
    );
    _feedbackTimer?.cancel();
    _input.clear();
    if (sendDraftKey != null) {
      unawaited(widget.settings.removeInputDraft(sendDraftKey));
    }
    setState(() {
      _sending = true;
      _feedback = feedback;
    });

    try {
      var session = _activeSession;
      var promptSentOnCreate = false;
      if (session == null) {
        // Direct typing on the main page automatically creates a brand-new session
        // in the currently selected project (immediately synced to Desktop) and sends the prompt.
        final sendWithCreate = _effectiveAgentId == 'antigravity' && choices.isEmpty && files.isEmpty;
        session = await widget.controller.createSession(
          agentId: _effectiveAgentId,
          workspaceId: _selectedWorkspaceId,
          initialPrompt: sendWithCreate ? text : null,
        );
        promptSentOnCreate = sendWithCreate;
        if (!mounted) return;
        if (widget.controller.hostConfig?.id != hostId || _currentDraftKey() != sendDraftKey) {
          throw StateError('主机或对话已切换，请检查新建对话');
        }
        setState(() {
          _activeSessionId = session!.id;
          _sessionError = null;
        });
        _activeDraftKey = _currentDraftKey();
        restoreKey = _activeDraftKey;
        feedback.draftKey = restoreKey;
        if (restoreKey != null && _input.text.isNotEmpty) {
          widget.settings.setInputDraft(restoreKey, _input.text);
          if (sendDraftKey != null) widget.settings.setInputDraft(sendDraftKey, '');
        }
        if (files.isNotEmpty && restoreKey != null) {
          _fileDrafts.remove(sendDraftKey);
          _fileDrafts[restoreKey] = files;
        }
        _draftOptions.remove(sendDraftKey);
        await widget.controller.openForFirstPrompt(session, limit: widget.settings.messagePageSize);
        for (final choice in choices) {
          if (!mounted || _activeSessionId != session.id) throw StateError('目标对话已变化，未发送');
          await widget.controller.selectOption(hostId!, session, choice);
        }
      }

      if (!promptSentOnCreate) {
        if (widget.controller.hostConfig?.id != hostId || _activeSessionId != session.id) {
          throw StateError('目标对话已变化，未发送');
        }
        final continued = await widget.controller.sendMessage(
          session, text, files: files,
          confirmDesktopSettings: () async {
            if (!mounted || _feedback != feedback || feedback.draftKey != _currentDraftKey()) return false;
            final decision = Completer<bool>();
            setState(() => feedback.confirmation = decision);
            return decision.future;
          },
          onQueued: () {
            if (!mounted || _feedback != feedback) return;
            feedback.queued = true;
            _feedbackTimer = Timer(const Duration(seconds: 8), () {
              if (mounted && _feedback == feedback) setState(() => _feedback = null);
            });
          },
        );
        if (identical(_fileDrafts[restoreKey], files)) _fileDrafts.remove(restoreKey);
        if (continued != null && mounted) {
          setState(() {
            _activeSessionId = continued.id;
            _selectedAgentId = continued.agentId;
            if (continued.workspaceId != null) {
              _selectedWorkspaceId = continued.workspaceId;
            }
            _sessionError = null;
          });
          _activeDraftKey = _currentDraftKey();
          await widget.controller.openSession(continued, limit: widget.settings.messagePageSize);
          if (mounted) {
            ScaffoldMessenger.of(context).showSnackBar(
              const SnackBar(content: Text('已携带上下文续接对话并发送')),
            );
          }
        }
      }
      if (mounted && _feedback == feedback) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted && restoreKey == _currentDraftKey()) _jumpToBottom();
        });
      }
    } catch (e) {
      if (restoreKey != null && text.isNotEmpty) {
        final next = settings.inputDraftFor(restoreKey);
        final restored = next.isEmpty ? text : '$text\n$next';
        settings.setInputDraft(restoreKey, restored);
        if (mounted && _activeDraftKey == restoreKey) _setInputTextFromDraft(restored);
        unawaited(settings.flushInputDrafts());
      }
      if (mounted && !feedback.cancelled && _feedback == feedback) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('发送失败: $e')),
        );
      }
    } finally {
      if (mounted) {
        setState(() {
          _sending = false;
          if (_feedback == feedback && !feedback.queued) _feedback = null;
        });
      }
    }
  }

  Future<void> _showProjectPicker() async {
    final targetAgent = _effectiveAgentId;
    final origin = _currentDraftKey();
    final projects = ProjectList(widget.controller.workspaces, widget.controller.sessions,
        agentId: targetAgent);
    final workspaces = [for (final key in projects.keys) projects.byKey[key]!];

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

    if (picked == null || !mounted || origin != _currentDraftKey() || currentWsId == picked.id) return;
    // A blank composer also owns a project-specific draft.
    _startNewChat(workspaceId: picked.id);
  }

  Future<void> _showAddProjectDialog({String? initialAgentId}) async {
    final c = widget.controller;
    final availableAgents = c.agents.where((a) => a.id != 'dot').toList();
    if (availableAgents.isEmpty) return;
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

  Future<void> _showHostSwitcher() async {
    final c = widget.controller;
    await showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      builder: (ctx) => AnimatedBuilder(
        animation: c,
        builder: (ctx, _) {
          final scheme = Theme.of(ctx).colorScheme;
          final currentHost = c.hostConfig;
          final connected = c.status == ConnectionStatus.connected;
          final hosts = c.savedHosts;

          return SafeArea(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(20, 4, 16, 8),
                  child: Row(
                    children: [
                      Expanded(
                        child: Text(
                          '切换主机',
                          style: Theme.of(ctx).textTheme.titleMedium?.copyWith(
                                fontWeight: FontWeight.w600,
                              ),
                        ),
                      ),
                      Text(
                        '${hosts.length} 台已配对',
                        style: TextStyle(fontSize: 12, color: scheme.onSurfaceVariant),
                      ),
                    ],
                  ),
                ),
                Flexible(
                  child: ListView(
                    shrinkWrap: true,
                    children: [
                      for (final host in hosts)
                        ListTile(
                          leading: Icon(
                            Icons.computer_rounded,
                            color: host.id == currentHost?.id
                                ? (connected ? Colors.green : Colors.orange)
                                : scheme.onSurfaceVariant,
                          ),
                          title: Text(
                            host.hostName,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontWeight: host.id == currentHost?.id
                                  ? FontWeight.w600
                                  : FontWeight.normal,
                            ),
                          ),
                          subtitle: Text(
                            host.activeEndpoint,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(fontSize: 12),
                          ),
                          trailing: host.id == currentHost?.id
                              ? Container(
                                  padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                                  decoration: BoxDecoration(
                                    color: (connected ? Colors.green : Colors.orange)
                                        .withValues(alpha: 0.16),
                                    borderRadius: BorderRadius.circular(999),
                                  ),
                                  child: Text(
                                    connected ? '当前在线' : '重连中',
                                    style: TextStyle(
                                      fontSize: 11,
                                      fontWeight: FontWeight.w600,
                                      color: connected
                                          ? Colors.green.shade400
                                          : Colors.orange.shade400,
                                    ),
                                  ),
                                )
                              : const Icon(Icons.chevron_right_rounded, size: 18),
                          onTap: () {
                            Navigator.pop(ctx);
                            if (host.id != currentHost?.id) {
                              c.connectToSavedHost(host);
                            } else if (!connected) {
                              c.connect(manual: true);
                            }
                          },
                        ),
                      const Divider(height: 12),
                      ListTile(
                        leading: Icon(Icons.qr_code_scanner_rounded, color: scheme.primary),
                        title: const Text('扫描新主机二维码'),
                        subtitle: const Text('添加并切换到另一台电脑', style: TextStyle(fontSize: 12)),
                        onTap: () {
                          Navigator.pop(ctx);
                          _pairNewHostFromDrawer('qr');
                        },
                      ),
                      ListTile(
                        leading: Icon(Icons.content_paste_rounded, color: scheme.primary),
                        title: const Text('粘贴新主机配对串'),
                        subtitle: const Text('粘贴 agentbridge://pair?d=... 连接', style: TextStyle(fontSize: 12)),
                        onTap: () {
                          Navigator.pop(ctx);
                          _pairNewHostFromDrawer('manual');
                        },
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 8),
              ],
            ),
          );
        },
      ),
    );
  }

  Future<void> _pairNewHostFromDrawer(String mode) async {
    String? rawPair;
    if (mode == 'qr') {
      rawPair = await Navigator.of(context).push<String>(
        MaterialPageRoute(builder: (_) => const QrScannerPage()),
      );
    } else {
      final ctrl = TextEditingController();
      rawPair = await showDialog<String>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text('添加新主机'),
          content: TextField(
            controller: ctrl,
            autofocus: true,
            minLines: 1,
            maxLines: 3,
            decoration: const InputDecoration(
              border: OutlineInputBorder(),
              hintText: '粘贴配对串',
              hintMaxLines: 1,
            ),
          ),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('取消')),
            FilledButton(
              onPressed: () => Navigator.pop(ctx, ctrl.text.trim()),
              child: const Text('配对'),
            ),
          ],
        ),
      );
      ctrl.dispose();
    }

    if (rawPair == null || rawPair.isEmpty || !mounted) return;
    try {
      await widget.controller.pairWithQrString(rawPair);
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('已添加并连接到 ${widget.controller.hostConfig?.hostName ?? "新主机"}'),
          ),
        );
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('配对失败: $e')),
        );
      }
    }
  }

  Future<void> _showAgentPicker() async {
    final c = widget.controller;
    final agents = c.agents;
    final offlineAgents = c.hostAgents
        .where((h) => h.canLaunch)
        .toList();
    if (agents.isEmpty && offlineAgents.isEmpty) return;
    final picked = await showModalBottomSheet<AgentDescriptor>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (ctx) => SafeArea(
        child: ListView(
          shrinkWrap: true,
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
                subtitle: Text(off.connectionMode == 'cli' ? '命令行未连接' : '未启动 · 点击远程启动电脑客户端', style: const TextStyle(fontSize: 12)),
                trailing: Text(off.connectionMode == 'cli' ? '重连' : '启动', style: const TextStyle(fontWeight: FontWeight.w600)),
                onTap: () {
                  Navigator.pop(ctx);
                  _launchOfflineAgent(off);
                },
              ),
          ],
        ),
      ),
    );
    if (picked != null && mounted && picked.id != _effectiveAgentId) {
      _startNewChat(agentId: picked.id);
    }
  }

  String _shortAgentName(String agentId) {
    if (agentId.isEmpty) return '未连接 Agent';
    if (agentId == 'dot') return 'Dot';
    if (agentId == 'antigravity-cli') return '反重力 CLI';
    if (agentId == 'claude-code') return 'Claude Code';
    if (agentId == 'opencode') return 'OpenCode';
    if (agentId == 'cursor') return 'Cursor';
    if (agentId == 'pi') return 'Pi';
    final mode = widget.controller.hostAgents.where((h) => h.id == agentId).firstOrNull?.connectionMode;
    if (agentId == 'deepseek-harness') return mode == 'cli' ? 'DSH CLI' : 'DeepSeek';
    if (agentId == 'codex' && mode == 'cli') return 'Codex CLI';
    if (agentId == 'codex') return mode == 'both' ? 'Codex 双端' : 'Codex';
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
        content: Text(switch (session.agentId) {
          'claude-code' || 'pi' => '将“${session.title}”移入电脑上 RoamAgent 的会话回收目录，原软件也将不再列出。确定继续吗？',
          'opencode' => '将从 OpenCode 删除“${session.title}”和它的子对话。确定继续吗？',
          'antigravity-cli' => '将永久删除电脑上 Antigravity CLI 的对话“${session.title}”。确定继续吗？',
          _ => '删除“${session.title}”后，电脑端侧边栏也会立即同步移除。确定继续吗？',
        }),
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
      final hostId = widget.controller.hostConfig?.id ?? _lastHostId;
      if (hostId != null && hostId.isNotEmpty) {
        unawaited(
          widget.settings.removeInputDraft(
            _sessionDraftKey(hostId, session.agentId, session.id),
          ),
        );
      }
      if (_activeSessionId == session.id && mounted) {
        setState(() => _activeSessionId = null);
        _syncDraftContext(saveCurrent: false);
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
            if (!const {'claude-code', 'pi', 'opencode', 'cursor', 'antigravity-cli'}.contains(session.agentId)) ListTile(
              leading: Icon(session.pinned ? Icons.push_pin_outlined : Icons.push_pin_rounded),
              title: Text(session.pinned ? '取消置顶（同步桌面）' : '置顶会话（同步桌面）'),
              onTap: () {
                Navigator.pop(ctx);
                widget.controller.togglePinSession(session);
              },
            ),
            if (!const {'claude-code', 'pi', 'opencode', 'cursor', 'antigravity-cli'}.contains(session.agentId)) ListTile(
              leading: const Icon(Icons.edit_rounded),
              title: const Text('重命名（同步桌面）'),
              onTap: () {
                Navigator.pop(ctx);
                _promptRename(session);
              },
            ),
            if (session.agentId != 'cursor') ListTile(
              leading: Icon(Icons.delete_outline_rounded, color: Theme.of(ctx).colorScheme.error),
              title: Text(
                const {'claude-code', 'pi', 'opencode', 'antigravity-cli'}.contains(session.agentId) ? '删除会话（同步 CLI）' : '删除会话（同步桌面）',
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
    if (_activeDraftKey != null) {
      widget.settings.setInputDraft(_activeDraftKey!, _input.text);
      unawaited(widget.settings.flushInputDrafts());
    }
    _input.removeListener(_onInputChanged);
    _hasInputText.dispose();
    _feedbackTimer?.cancel();
    _feedback?.decide(false);
    widget.settings.removeListener(_onSettingsChanged);
    _stopVoiceTimers();
    _voiceNoticeTimer?.cancel();
    _drawerController.removeListener(_onDrawerAnimChanged);
    _drawerController.dispose();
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
    final drawerWidth = MediaQuery.of(context).size.width * 0.82;

    final statusColor = switch (c.status) {
      ConnectionStatus.connected => Colors.green,
      ConnectionStatus.connecting || ConnectionStatus.reconnecting => Colors.orange,
      ConnectionStatus.disconnected => Colors.red,
    };

    final activeApprovals = active != null ? c.approvalsFor(active.id) : c.pendingApprovals;
    final activeRunning = active != null && c.isSessionRunning(active);
    final inSideChat = active?.attachedToThreadId != null;
    final hasBgRunning = c.runningSessionCount > (activeRunning ? 1 : 0);
    final hasUnread = c.unreadSessionCount > 0;

    final mainScaffold = Scaffold(
      key: _chatScaffold,
      endDrawerEnableOpenDragGesture: false,
      endDrawer: !_hasSideChats ? null : Drawer(
        width: drawerWidth,
        child: SafeArea(child: Builder(builder: _sideChatPanel)),
      ),
      appBar: AppBar(
        leading: IconButton(
          tooltip: '项目与对话列表',
          onPressed: _openDrawer,
          icon: Badge(
            isLabelVisible: c.pendingApprovals.isNotEmpty || hasBgRunning || hasUnread,
            backgroundColor: c.pendingApprovals.isNotEmpty
                ? scheme.error
                : (hasBgRunning ? scheme.primary : const Color(0xFF10B981)),
            label: c.pendingApprovals.isNotEmpty
                ? Text('${c.pendingApprovals.length}')
                : null,
            child: const Icon(Icons.menu_rounded),
          ),
        ),
        title: InkWell(
          borderRadius: BorderRadius.circular(12),
          onTap: () async {
            final current = _effectiveAgentId;
            final software = c.agents.where((a) => a.id == current).firstOrNull?.displayName;
            final host = c.hostConfig?.id;
            final draftKey = _currentDraftKey();
            final draft = active == null ? _draftOptions[draftKey] : null;
            final action = await showModalBottomSheet<String>(
              context: context,
              showDragHandle: true,
              useSafeArea: true,
              isScrollControlled: true,
              builder: (_) => ConversationDetails(
                title: active?.title ?? '新对话',
                host: hostName,
                software: software ?? _shortAgentName(current),
                project: selectedWs?.title,
                path: active?.cwd ?? selectedWs?.path,
                allowSwitch: c.agents.isNotEmpty,
                allowOptions: _canEditOptions,
                personalChat: current == 'dot',
                draftModel: draft?[OptionKind.model]?.label,
                draftPermission: draft?[OptionKind.permission]?.label,
              ),
            );
            if (!mounted || host != c.hostConfig?.id || _activeSessionId != active?.id) return;
            if (action == 'agent') await _showAgentPicker();
            if (action == 'project') await _showProjectPicker();
            if (action == 'model' || action == 'permission') {
              if (draftKey != _currentDraftKey() || !_canEditOptions) return;
              await _showSessionOptions(
                initial: action == 'model' ? OptionKind.model : OptionKind.permission,
              );
            }
          },
          child: Row(
          children: [
            if (activeRunning)
              _WorkingSpinner(size: 14, color: scheme.primary)
            else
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
                        ? '${inSideChat ? "侧聊 · " : ""}$hostName · ${_shortAgentName(active.agentId)} · ${activeRunning ? "工作中" : (selectedWs?.title ?? "未分组")}'
                        : '$hostName · ${_shortAgentName(_effectiveAgentId)} · ${selectedWs?.title ?? "未选项目"}',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontSize: 11, color: scheme.onSurfaceVariant),
                  ),
                ],
              ),
            ),
            Icon(Icons.expand_more_rounded, size: 18, color: scheme.onSurfaceVariant),
          ],
          ),
        ),
        actions: [
          if (_hasSideChats)
            IconButton(
              tooltip: '侧边聊天',
              isSelected: inSideChat,
              color: inSideChat ? scheme.primary : null,
              icon: const _SideChatIcon(side: false),
              selectedIcon: const _SideChatIcon(side: true),
              onPressed: _openSideChats,
            ),
          if (activeRunning)
            IconButton(
              tooltip: '停止生成',
              icon: const Icon(Icons.stop_circle_outlined),
              onPressed: () => c.cancelSession(active),
            ),
        ],
      ),
      body: Column(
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
                            ? '${c.lastError ?? "连接中断"}，正在重连 $hostName…'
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
                ? c.agents.isEmpty
                    ? const Center(child: Text('暂无在线 Agent'))
                    : _buildEmptyNewChatView(context, selectedWs, hostName)
                : _buildMessagesList(context, active),
          ),
          if (active != null && c.turnError(active) != null)
            Semantics(
              liveRegion: true,
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
                child: Text(c.turnError(active)!, style: TextStyle(color: scheme.error, fontSize: 13)),
              ),
            ),
          if (c.agents.isEmpty)
            SafeArea(child: Padding(
              padding: const EdgeInsets.all(16),
              child: FilledButton.tonalIcon(
                icon: const Icon(Icons.tune),
                label: const Text('选择要连接的 Agent'),
                onPressed: () => Navigator.of(context).push(MaterialPageRoute(
                  builder: (_) => SettingsScreen(controller: c, settings: widget.settings),
                )),
              ),
            ))
          else
            ValueListenableBuilder<bool>(
              valueListenable: _hasInputText,
              builder: (context, hasText, _) => _buildBottomComposer(context, active, hasText),
            ),
        ],
      ),
    );

    return PopScope(
      canPop: !_drawerOpenState,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop && _drawerOpenState) {
          _closeDrawer();
        }
      },
      child: GestureDetector(
        behavior: HitTestBehavior.translucent,
        onHorizontalDragStart: (_) {
          _dragStartedOpen = _drawerController.value > 0.5;
          _dragDistance = 0;
        },
        onHorizontalDragUpdate: (details) {
          if (_chatScaffold.currentState?.isEndDrawerOpen == true) return;
          _dragDistance += details.primaryDelta ?? 0;
          final delta = (details.primaryDelta ?? 0) / drawerWidth;
          final next = (_drawerController.value + delta).clamp(0.0, 1.0);
          if (next != _drawerController.value) {
            if (_drawerController.value == 0.0 && next > 0.0) {
              FocusManager.instance.primaryFocus?.unfocus();
            }
            _drawerController.value = next;
          }
        },
        onHorizontalDragEnd: (details) {
          if (_chatScaffold.currentState?.isEndDrawerOpen == true) return;
          final velocity = details.primaryVelocity ?? 0;
          if (!_dragStartedOpen && _hasSideChats && (_dragDistance <= -48 || velocity < -300)) {
            _openSideChats();
          } else if (velocity > 160) {
            _openDrawer();
          } else if (velocity < -160) {
            _closeDrawer();
          } else if (!_dragStartedOpen) {
            if (_drawerController.value >= 0.18) {
              _openDrawer();
            } else {
              _closeDrawer();
            }
          } else {
            if (_drawerController.value <= 0.82) {
              _closeDrawer();
            } else {
              _openDrawer();
            }
          }
        },
        child: Stack(
          children: [
            mainScaffold,
            AnimatedBuilder(
              animation: _drawerController,
              child: SizedBox(
                width: drawerWidth,
                height: double.infinity,
                child: Material(
                  elevation: 16,
                  color: scheme.surfaceContainerLow,
                  surfaceTintColor: Colors.transparent,
                  child: Builder(builder: (ctx) => _buildSidebarContent(ctx, statusColor, hostName)),
                ),
              ),
              builder: (context, child) {
                final val = _drawerController.value;
                if (val <= 0.0) {
                  return const SizedBox.shrink();
                }
                return Stack(
                  children: [
                    Positioned.fill(
                      child: GestureDetector(
                        behavior: HitTestBehavior.opaque,
                        onTap: _closeDrawer,
                        child: ColoredBox(
                          color: Colors.black.withValues(alpha: 0.45 * val),
                        ),
                      ),
                    ),
                    Positioned(
                      top: 0,
                      bottom: 0,
                      left: 0,
                      width: drawerWidth,
                      child: Transform.translate(
                        offset: Offset((val - 1.0) * drawerWidth, 0),
                        child: child,
                      ),
                    ),
                  ],
                );
              },
            ),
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

    final messages = c.displayMessages(active);
    final stream = c.activeStreamFor(active.id);
    final hasMore = c.hasMoreFor(active.id);
    final loadingOlder = c.isLoadingOlderFor(active.id);

    if (messages.isEmpty && stream == null) {
      return const Center(child: Text('发送消息开始对话，电脑端将同步刷新'));
    }

    final displayItems = _buildChatDisplayItems(messages, active.agentId);
    final hasStream = stream != null;
    final totalCount = (hasStream ? 1 : 0) + displayItems.length + (hasMore ? 1 : 0);

    return NotificationListener<ScrollNotification>(
      onNotification: (notification) {
        if (notification is ScrollEndNotification && _scroll.hasClients) {
          if (_scroll.position.extentAfter > 140) {
            _olderLoadArmed = true;
          }
        }
        return false;
      },
      child: ListView.builder(
        reverse: true,
        controller: _scroll,
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 12),
        itemCount: totalCount,
        itemBuilder: (context, index) {
          var cursor = index;
          if (hasStream) {
            if (cursor == 0) {
              return ListenableBuilder(
                listenable: stream,
                builder: (_, _) => _StreamingBubble(buffer: stream),
              );
            }
            cursor -= 1;
          }
          if (cursor < displayItems.length) {
            final item = displayItems[displayItems.length - 1 - cursor];
            if (item.questionBlock != null) {
              return UserQuestionCard(
                key: ValueKey('uq_${active.id}_${item.keyId}'),
                block: item.questionBlock!,
                answered: item.questionAnswered,
                answerSummary: item.questionAnswerSummary,
                onSubmit: (text, answers) => _submitUserQuestionAnswer(active, item.questionBlock!, text, answers),
              );
            }
            if (item.processSteps != null) {
              return _ProcessDropdownCard(
                key: ValueKey('proc_${item.keyId}'),
                steps: item.processSteps!,
                initiallyExpanded: widget.settings.autoExpandReasoning,
                onExpandSeq: (seq) => c.expandMessageDetail(active, seq),
              );
            }
            final msg = item.message!;
            final host = c.hostConfig?.id;
            return _MessageBubble(
              loadFile: (file) {
                if (host == null || c.client.config?.id != host) throw StateError('主机已切换');
                return c.client.downloadAttachment(active, file);
              },
              key: ValueKey('msg_${item.keyId}'),
              message: msg,
              blocksOverride: item.textBlocks,
              autoExpandReasoning: widget.settings.autoExpandReasoning,
              onExpand: () => c.expandMessageDetail(active, msg.seq),
            );
          }
          return Padding(
            padding: const EdgeInsets.symmetric(vertical: 10),
            child: Center(
              child: loadingOlder
                  ? Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        const SizedBox(
                          width: 15,
                          height: 15,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        ),
                        const SizedBox(width: 8),
                        Text(
                          '正在加载更早 ${widget.settings.messagePageSize} 条消息...',
                          style: TextStyle(
                            fontSize: 12,
                            color: Theme.of(context).colorScheme.onSurfaceVariant,
                          ),
                        ),
                      ],
                    )
                  : TextButton(
                      onPressed: () => _triggerManualLoadOlder(active),
                      child: Text(
                        '已加载 ${messages.length} 条 · 点击加载更早 ${widget.settings.messagePageSize} 条',
                        style: const TextStyle(fontSize: 12.5),
                      ),
                    ),
            ),
          );
        },
      ),
    );
  }

  Future<void> _submitUserQuestionAnswer(
    BridgeSessionSummary session,
    MessageBlock block,
    String answerText,
    List<Map<String, dynamic>> answers,
  ) async {
    final trimmed = answerText.trim();
    if (trimmed.isEmpty) return;
    final continued = await widget.controller.submitQuestionAnswer(session, block, trimmed, answers);
    if (continued != null && mounted) {
      setState(() {
        _activeSessionId = continued.id;
        _selectedAgentId = continued.agentId;
        if (continued.workspaceId != null) {
          _selectedWorkspaceId = continued.workspaceId;
        }
        _sessionError = null;
      });
      _activeDraftKey = _currentDraftKey();
      await widget.controller.openSession(continued, limit: widget.settings.messagePageSize);
    }
    if (mounted) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _jumpToBottom());
    }
  }

  List<_ChatDisplayItem> _buildChatDisplayItems(List<BridgeMessage> messages, String agentId) {
    final items = <_ChatDisplayItem>[];
    final pendingSteps = <_ProcessStep>[];

    void flushProcess() {
      if (pendingSteps.isEmpty) return;
      final first = pendingSteps.first;
      final last = pendingSteps.last;
      items.add(
        _ChatDisplayItem.process(
          keyId: '${first.seq}_${last.seq}_${pendingSteps.length}',
          steps: List<_ProcessStep>.from(pendingSteps),
        ),
      );
      pendingSteps.clear();
    }

    (bool, String?) resolveLiveQuestionAnswer(int msgIdx, MessageBlock block) {
      if (block.answered) {
        return (true, block.answerSummary);
      }
      for (var j = msgIdx + 1; j < messages.length; j++) {
        final later = messages[j];
        if (agentId == 'antigravity') {
          for (final result in later.blocks) {
            if (result.type == 'tool_result' && result.name == 'ask_question' &&
                !result.isError && result.callId == block.callId) {
              final lines = result.text.split('\n').where((l) => RegExp(r'^A\d+:').hasMatch(l));
              return (true, lines.join('\n'));
            }
          }
          continue;
        }
        if (later.role == 'user') {
          final txt = later.blocks
              .where((b) => b.type == 'text' && b.text.trim().isNotEmpty)
              .map((b) => b.text.trim())
              .join('\n');
          if (txt.isNotEmpty) return (true, txt);
        }
        for (final b in later.blocks) {
          if (b.type == 'tool_result' && b.text.contains('A1:')) {
            final ansLines = b.text
                .split('\n')
                .map((l) => l.trim())
                .where((l) => RegExp(r'^A\d+:').hasMatch(l))
                .join('\n');
            if (ansLines.isNotEmpty) return (true, ansLines);
          }
        }
      }
      return (false, null);
    }

    for (var msgIdx = 0; msgIdx < messages.length; msgIdx++) {
      final msg = messages[msgIdx];
      if (msg.role == 'user') {
        flushProcess();
        items.add(_ChatDisplayItem.message(keyId: '${msg.seq}', message: msg));
        continue;
      }

      var textSegmentIdx = 0;
      var questionIdx = 0;
      var hadStructuredQuestion = false;
      final textRun = <MessageBlock>[];

      void flushTextRun() {
        if (textRun.isEmpty) return;
        flushProcess();
        items.add(
          _ChatDisplayItem.message(
            keyId: '${msg.seq}_t$textSegmentIdx',
            message: msg,
            textBlocks: List<MessageBlock>.from(textRun),
          ),
        );
        textSegmentIdx += 1;
        textRun.clear();
      }

      for (final block in msg.blocks) {
        if (block.type == 'user_question' && block.questions.isNotEmpty) {
          flushTextRun();
          flushProcess();
          hadStructuredQuestion = true;
          final (ans, summary) = resolveLiveQuestionAnswer(msgIdx, block);
          items.add(
            _ChatDisplayItem.question(
              keyId: '${msg.seq}_q${questionIdx}_${block.callId}',
              questionBlock: block,
              answered: ans,
              answerSummary: summary,
            ),
          );
          questionIdx += 1;
          continue;
        }
        final isProcess = block.type == 'reasoning' ||
            block.type == 'tool_call' ||
            block.type == 'tool_result';
        if (isProcess) {
          if (textRun.isNotEmpty) {
            flushTextRun();
          }
          pendingSteps.add(_ProcessStep(seq: msg.seq, block: block));
        } else if (block.text.trim().isNotEmpty) {
          textRun.add(block);
        }
      }

      if (textRun.isNotEmpty) {
        flushTextRun();
      } else if (msg.interrupted && pendingSteps.isEmpty && !hadStructuredQuestion) {
        items.add(_ChatDisplayItem.message(keyId: '${msg.seq}_int', message: msg));
      }

      // If the latest assistant message lists A/B/C/D options in plain text, expose a quick-select card too
      if (!hadStructuredQuestion && msgIdx == messages.length - 1) {
        final fullText = msg.blocks
            .where((b) => b.type == 'text')
            .map((b) => b.text)
            .join('\n');
        final inlineQ = extractInlineChoiceQuestion(fullText);
        if (inlineQ != null) {
          flushProcess();
          items.add(
            _ChatDisplayItem.question(
              keyId: '${msg.seq}_inline_q',
              questionBlock: MessageBlock(
                type: 'user_question',
                callId: 'inline_${msg.seq}',
                name: 'inline_choices',
                questions: [inlineQ],
              ),
              answered: false,
            ),
          );
        }
      }
    }

    flushProcess();
    return items;
  }

  Widget _buildBottomComposer(BuildContext context, BridgeSessionSummary? active, bool hasText) {
    final scheme = Theme.of(context).colorScheme;
    final c = widget.controller;
    final feedback = _feedback;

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
            if (feedback != null && feedback.draftKey == _currentDraftKey() &&
                (feedback.confirmation != null || active == null ||
                    !c.messagesFor(active.id).reversed.takeWhile((m) => m.seq > feedback.beforeSeq)
                        .any((m) => m.role == 'user' && m.blocks.any((b) => b.text == feedback.preview))))
              SendFeedbackBar(
                feedback: feedback,
                onDecide: (allow) => setState(() => feedback.decide(allow)),
              ),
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
                            ? '正在录音 ${_formatRecordingDuration(_recordingSeconds)} · 点击停止开始识别'
                            : (_transcribing
                                ? '正在识别语音...'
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
            if (_effectiveAgentId != 'dot' && !_recording && !_transcribing && !_sending)
              SlashCommands(
                controller: _input,
                running: active != null && c.isSessionRunning(active),
                onChoose: _runCommand,
              ),
            if (_pendingFiles().isNotEmpty)
              SizedBox(
                height: 50,
                child: ListView(
                  scrollDirection: Axis.horizontal,
                  children: [
                    for (final file in _pendingFiles())
                      Padding(
                        padding: const EdgeInsets.only(right: 6),
                        child: InputChip(
                          avatar: const Icon(Icons.attachment_rounded, size: 18),
                          label: ConstrainedBox(
                            constraints: const BoxConstraints(maxWidth: 154),
                            child: Text(file.name, overflow: TextOverflow.ellipsis),
                          ),
                          onDeleted: _sending ? null : () => setState(() => _pendingFiles().remove(file)),
                        ),
                      ),
                  ],
                ),
              ),
            ConversationComposer(
              expanded: hasText,
              editor: Container(
                    decoration: BoxDecoration(
                      color: scheme.surfaceContainerHighest.withValues(alpha: 0.65),
                      borderRadius: BorderRadius.circular(20),
                    ),
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.end,
                      children: [
                        Expanded(
                          child: TextField(
                            controller: _input,
                            minLines: hasText && MediaQuery.sizeOf(context).height > 500 ? 2 : 1,
                            maxLines: MediaQuery.viewInsetsOf(context).bottom > 0 ? 5 : 8,
                            textInputAction: TextInputAction.newline,
                            decoration: InputDecoration(
                              hintText: active == null ? '新对话，/ 命令' : '输入消息或 /',
                              hintMaxLines: 1,
                              filled: false,
                              isDense: true,
                              contentPadding: EdgeInsets.fromLTRB(
                                14,
                                10,
                                (hasText && !_recording && !_transcribing) ? 4 : 14,
                                10,
                              ),
                              border: InputBorder.none,
                            ),
                          ),
                        ),
                        if (hasText && !_recording && !_transcribing)
                          Padding(
                            padding: const EdgeInsets.only(right: 4, bottom: 2),
                            child: IconButton(
                              key: const Key('composer_clear_button'),
                              tooltip: '清空输入',
                              padding: EdgeInsets.zero,
                              visualDensity: VisualDensity.compact,
                              constraints: const BoxConstraints(minWidth: 36, minHeight: 36),
                              icon: Icon(
                                Icons.cancel_rounded,
                                size: 19,
                                color: scheme.onSurfaceVariant,
                              ),
                              onPressed: _clearInputText,
                            ),
                          ),
                      ],
                    ),
                  ),
              attach: _effectiveAgentId == 'dot' ? const SizedBox.shrink() : IconButton(
                  tooltip: '发送图片或文件',
                  visualDensity: VisualDensity.compact,
                  onPressed: _sending || _recording || _transcribing ? null : _pickFiles,
                  icon: const Icon(Icons.add_circle_outline_rounded),
                ),
              voice: GestureDetector(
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
              send: active?.running == true
                  ? IconButton.filledTonal(
                    tooltip: '停止',
                    onPressed: () => c.cancelSession(active!),
                    icon: const Icon(Icons.stop_rounded),
                  )
                  : IconButton.filled(
                    tooltip: '发送',
                    onPressed: (_sending || _recording || _transcribing) ? null : _send,
                    icon: _sending && feedback?.confirmation == null
                        ? const SizedBox(
                            width: 18,
                            height: 18,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                        : const Icon(Icons.arrow_upward_rounded),
                  ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _sideChatPanel(BuildContext context) {
    final c = widget.controller;
    final active = _activeSession;
    final parentId = active?.attachedToThreadId ?? active?.id;
    final parent = c.sessions.where((s) => s.agentId == active?.agentId &&
        s.id == parentId && s.attachedToThreadId == null).firstOrNull;
    final hint = parent == null
        ? '请先打开一条 ${_shortAgentName(_effectiveAgentId)} 对话，再向左滑动。'
        : c.client.supports('${parent.agentId}-side-chats') != true
            ? '这台电脑还未提供侧边聊天，请检查连接或更新 RoamAgent。'
            : !c.client.hasE2ee ? '请先与这台电脑完成加密配对。' : null;
    return Column(
      children: [
        ListTile(
          title: Text('侧边聊天', style: Theme.of(context).textTheme.titleMedium),
          trailing: IconButton(
            tooltip: '关闭侧边聊天',
            icon: const Icon(Icons.close_rounded),
            onPressed: () => _chatScaffold.currentState?.closeEndDrawer(),
          ),
        ),
        const Divider(height: 1),
        Expanded(
          child: hint != null
              ? Padding(padding: const EdgeInsets.all(18), child: Text(hint))
              : SideChats(
                  key: ValueKey((c.hostConfig?.id, parent!.agentId, parent.id)),
                  controller: c,
                  parent: parent,
                  activeId: active!.id,
                  onOpen: (session) {
                    if (_chatScaffold.currentState?.isEndDrawerOpen == true) {
                      _selectExistingSession(session);
                    }
                  },
                  tile: (s) => _buildSidebarSessionTile(context, session: s),
                ),
        ),
      ],
    );
  }

  Widget _buildSidebarContent(BuildContext context, Color statusColor, String hostName) {
    final c = widget.controller;
    final scheme = Theme.of(context).colorScheme;

    final projects = ProjectList(c.workspaces, c.sessions, agentId: _drawerAgentFilter);
    final dot = (_drawerAgentFilter ?? _effectiveAgentId) == 'dot';
    final wsMap = projects.byKey;
    final query = _drawerQuery.toLowerCase();
    final isRecentSort = widget.settings.sidebarSortMode == 'recent';
    final matchingProjects = <String>{
      if (query.isNotEmpty && !isRecentSort)
        for (final entry in wsMap.entries)
          if (entry.value.title.toLowerCase().contains(query) ||
              entry.value.path.toLowerCase().contains(query)) entry.key,
    };
    final filteredSessions = <BridgeSessionSummary>[];
    final grouped = <String, List<BridgeSessionSummary>>{};
    for (final s in c.sessions) {
      if (s.attachedToThreadId != null || s.archived) continue;
      if (_drawerAgentFilter != null && s.agentId != _drawerAgentFilter) continue;
      final key = projects.keyOf(s) ?? '__other__';
      if (query.isNotEmpty && !matchingProjects.contains(key) &&
          !s.title.toLowerCase().contains(query) &&
          !(s.cwd?.toLowerCase().contains(query) ?? false)) {
        continue;
      }
      filteredSessions.add(s);
      grouped.putIfAbsent(key, () => []).add(s);
    }
    final orderedKeys = <String>[
      for (final key in projects.keys)
        if (query.isEmpty || matchingProjects.contains(key) || grouped.containsKey(key)) key,
      if (grouped.containsKey('__other__')) '__other__',
    ];

    final showAgentBadge = _drawerAgentFilter == null && c.agents.length > 1;
    final recentSessions = isRecentSort
        ? ([...filteredSessions]..sort((a, b) => b.updatedAt.compareTo(a.updatedAt)))
        : const <BridgeSessionSummary>[];

    final allCollapsed = orderedKeys.isNotEmpty &&
        orderedKeys.every((k) => widget.settings.isWorkspaceCollapsed(k));

    return SafeArea(
      child: Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 10, 12, 8),
            child: InkWell(
              borderRadius: BorderRadius.circular(10),
              onTap: _showHostSwitcher,
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 6),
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
                    const SizedBox(width: 2),
                    Icon(
                      Icons.unfold_more_rounded,
                      size: 18,
                      color: scheme.onSurfaceVariant,
                    ),
                  ],
                ),
              ),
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
                      onPressed: c.agents.isEmpty ? null : () => _startNewChat(
                        agentId: _drawerAgentFilter ?? _effectiveAgentId,
                        closeDrawer: true,
                      ),
                      icon: Icon(dot ? Icons.chat_bubble_outline : Icons.add_comment_rounded, size: 17),
                      label: Text(dot ? '打开主对话' : '新对话', maxLines: 1, softWrap: false),
                    ),
                  ),
                  if (!dot) const SizedBox(width: 8),
                  if (!dot) Expanded(
                    child: OutlinedButton.icon(
                      style: OutlinedButton.styleFrom(
                        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 10),
                      ),
                      onPressed: c.agents.isEmpty ? null : () => _showAddProjectDialog(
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
                c.hostAgents.any((h) => h.canLaunch))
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
                            onSelected: _sending ? null : (_) => _chooseDrawerAgent(agent.id),
                          ),
                        ),
                      for (final off in c.hostAgents
                          .where((h) => h.canLaunch))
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
                              '${off.connectionMode == 'cli' ? '重连' : '启动'} ${_shortAgentName(off.id)}',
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
              padding: const EdgeInsets.fromLTRB(12, 10, 8, 6),
              child: Row(
                children: [
                  Expanded(
                    child: TextField(
                      onChanged: (v) => setState(() => _drawerQuery = v.trim()),
                      decoration: InputDecoration(
                        prefixIcon: const Icon(Icons.search_rounded, size: 18),
                        hintText: isRecentSort ? '搜索会话' : '搜索项目或会话',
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
                  if (!isRecentSort && orderedKeys.length > 1 && _drawerQuery.isEmpty)
                    IconButton(
                      tooltip: allCollapsed ? '展开全部项目' : '折叠全部项目',
                      icon: Icon(
                        allCollapsed ? Icons.unfold_more_rounded : Icons.unfold_less_rounded,
                        size: 20,
                      ),
                      visualDensity: VisualDensity.compact,
                      onPressed: () =>
                          widget.settings.setWorkspacesCollapsed(orderedKeys, !allCollapsed),
                    ),
                ],
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 0, 12, 6),
              child: Row(
                children: [
                  Expanded(
                    child: _SidebarSortToggle(
                      isRecent: isRecentSort,
                      onSelect: widget.settings.setSidebarSortMode,
                    ),
                  ),
                ],
              ),
            ),
            Expanded(
              child: isRecentSort
                    ? (recentSessions.isEmpty
                        ? ListView(
                            children: const [
                              SizedBox(height: 160),
                              Center(child: Text('暂无对话')),
                            ],
                          )
                        : ListView.builder(
                            padding: const EdgeInsets.only(bottom: 16),
                            itemCount: recentSessions.length,
                            itemBuilder: (context, idx) {
                              final session = recentSessions[idx];
                              final ws = wsMap[projects.keyOf(session)];
                              final projectLabel = ws == null ? '未分组' : projects.label(ws);
                              return _buildSidebarSessionTile(
                                context,
                                session: session,
                                subtitleText: showAgentBadge
                                    ? '$projectLabel · ${_shortAgentName(session.agentId)}'
                                    : projectLabel,
                                showProjectIconInSubtitle: true,
                              );
                            },
                          ))
                    : orderedKeys.isEmpty
                    ? ListView(
                        children: const [
                          SizedBox(height: 160),
                          Center(child: Text('暂无项目或对话')),
                        ],
                      )
                    : ListView.builder(
                        padding: const EdgeInsets.only(bottom: 16),
                        itemCount: orderedKeys.length,
                        itemBuilder: (context, idx) {
                        final key = orderedKeys[idx];
                        final ws = wsMap[key];
                        final items = grouped[key] ?? const [];
                        final isCollapsed =
                            _drawerQuery.isEmpty && widget.settings.isWorkspaceCollapsed(key);
                        final runningInWs = items.where((s) => c.isSessionRunning(s)).length;
                        final unreadInWs = items
                            .where((s) => !c.isSessionRunning(s) && c.isSessionUnread(s.id))
                            .length;
                        return Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Padding(
                              padding: const EdgeInsets.fromLTRB(8, 10, 6, 2),
                              child: Row(
                                children: [
                                  Expanded(
                                    child: InkWell(
                                      borderRadius: BorderRadius.circular(8),
                                      onTap: () => widget.settings.toggleWorkspaceCollapsed(key),
                                      child: Padding(
                                        padding: const EdgeInsets.symmetric(
                                          horizontal: 4,
                                          vertical: 4,
                                        ),
                                        child: Row(
                                          children: [
                                            Icon(
                                              isCollapsed
                                                  ? Icons.chevron_right_rounded
                                                  : Icons.expand_more_rounded,
                                              size: 18,
                                              color: scheme.onSurfaceVariant,
                                            ),
                                            const SizedBox(width: 2),
                                            if (ws != null && showAgentBadge)
                                              Container(
                                                padding: const EdgeInsets.symmetric(
                                                  horizontal: 6,
                                                  vertical: 2,
                                                ),
                                                margin: const EdgeInsets.only(right: 6),
                                                decoration: BoxDecoration(
                                                  color: scheme.secondaryContainer
                                                      .withValues(alpha: 0.7),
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
                                                padding: const EdgeInsets.only(right: 5),
                                                child: Icon(
                                                  Icons.folder_outlined,
                                                  size: 14,
                                                  color: scheme.onSurfaceVariant,
                                                ),
                                              ),
                                            Expanded(
                                              child: Text(
                                                ws == null ? '未分组对话' : projects.label(ws),
                                                maxLines: 1,
                                                overflow: TextOverflow.ellipsis,
                                                style: TextStyle(
                                                  fontSize: 12,
                                                  fontWeight: FontWeight.w600,
                                                  color: scheme.onSurfaceVariant,
                                                ),
                                              ),
                                            ),
                                            if (isCollapsed && runningInWs > 0) ...[
                                              const SizedBox(width: 6),
                                              _WorkingSpinner(size: 12, color: scheme.primary),
                                            ],
                                            if (isCollapsed && unreadInWs > 0) ...[
                                              const SizedBox(width: 5),
                                              Container(
                                                width: 7,
                                                height: 7,
                                                decoration: const BoxDecoration(
                                                  color: Color(0xFF10B981),
                                                  shape: BoxShape.circle,
                                                ),
                                              ),
                                            ],
                                            const SizedBox(width: 6),
                                            Text(
                                              '${items.length}',
                                              style: TextStyle(
                                                fontSize: 11,
                                                color: scheme.onSurfaceVariant
                                                    .withValues(alpha: 0.7),
                                              ),
                                            ),
                                          ],
                                        ),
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
                            if (!isCollapsed)
                              for (final session in items)
                                _buildSidebarSessionTile(
                                  context,
                                  session: session,
                                  subtitleText: (ws == null && showAgentBadge)
                                      ? _shortAgentName(session.agentId)
                                      : null,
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
                _closeDrawer();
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
      );
  }

  Widget _buildSidebarSessionTile(
    BuildContext context, {
    required BridgeSessionSummary session,
    String? subtitleText,
    bool showProjectIconInSubtitle = false,
  }) {
    final c = widget.controller;
    final scheme = Theme.of(context).colorScheme;
    final isRunning = c.isSessionRunning(session);
    final isUnread = !isRunning && c.isSessionUnread(session.id);
    final selected = session.id == _activeSessionId;

    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
      child: Material(
        color: selected
            ? scheme.primaryContainer.withValues(alpha: 0.35)
            : Colors.transparent,
        borderRadius: BorderRadius.circular(10),
        child: InkWell(
          borderRadius: BorderRadius.circular(10),
          onTap: () => _selectExistingSession(session),
          onLongPress: session.agentId == 'dot' ? null : () => _showSessionActions(session),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Row(
                  children: [
                    if (isRunning) ...[
                      _WorkingSpinner(size: 13, color: scheme.primary),
                      const SizedBox(width: 6),
                    ] else if (isUnread) ...[
                      Container(
                        width: 7,
                        height: 7,
                        decoration: const BoxDecoration(
                          color: Color(0xFF10B981),
                          shape: BoxShape.circle,
                        ),
                      ),
                      const SizedBox(width: 6),
                    ] else if (session.pinned) ...[
                      Icon(Icons.push_pin_rounded, size: 13, color: scheme.primary),
                      const SizedBox(width: 5),
                    ],
                    Expanded(
                      child: Text(
                        session.title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 13.5,
                          fontWeight: (isRunning || isUnread || selected)
                              ? FontWeight.w600
                              : FontWeight.normal,
                        ),
                      ),
                    ),
                    const SizedBox(width: 6),
                    if (isRunning)
                      Container(
                        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1.5),
                        decoration: BoxDecoration(
                          color: scheme.primary.withValues(alpha: 0.14),
                          borderRadius: BorderRadius.circular(999),
                        ),
                        child: Text(
                          '工作中',
                          style: TextStyle(
                            fontSize: 10,
                            fontWeight: FontWeight.w600,
                            color: scheme.primary,
                          ),
                        ),
                      )
                    else if (isUnread)
                      Container(
                        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1.5),
                        decoration: BoxDecoration(
                          color: const Color(0xFF10B981).withValues(alpha: 0.16),
                          borderRadius: BorderRadius.circular(999),
                        ),
                        child: const Text(
                          '未读',
                          style: TextStyle(
                            fontSize: 10,
                            fontWeight: FontWeight.w600,
                            color: Color(0xFF10B981),
                          ),
                        ),
                      )
                    else
                      Text(
                        _formatTime(session.updatedAt),
                        style: TextStyle(
                          fontSize: 11,
                          color: scheme.onSurfaceVariant,
                        ),
                      ),
                  ],
                ),
                if (subtitleText != null && subtitleText.isNotEmpty) ...[
                  const SizedBox(height: 3),
                  Row(
                    children: [
                      if (showProjectIconInSubtitle) ...[
                        Icon(
                          Icons.folder_outlined,
                          size: 11.5,
                          color: scheme.onSurfaceVariant.withValues(alpha: 0.8),
                        ),
                        const SizedBox(width: 4),
                      ],
                      Expanded(
                        child: Text(
                          subtitleText,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 11,
                            color: scheme.onSurfaceVariant.withValues(alpha: 0.85),
                          ),
                        ),
                      ),
                    ],
                  ),
                ],
              ],
            ),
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

class _ProcessStep {
  final int seq;
  final MessageBlock block;

  const _ProcessStep({required this.seq, required this.block});
}

class _ChatDisplayItem {
  final String keyId;
  final BridgeMessage? message;
  final List<MessageBlock>? textBlocks;
  final List<_ProcessStep>? processSteps;
  final MessageBlock? questionBlock;
  final bool questionAnswered;
  final String? questionAnswerSummary;

  const _ChatDisplayItem._({
    required this.keyId,
    this.message,
    this.textBlocks,
    this.processSteps,
    this.questionBlock,
    this.questionAnswered = false,
    this.questionAnswerSummary,
  });

  factory _ChatDisplayItem.message({
    required String keyId,
    required BridgeMessage message,
    List<MessageBlock>? textBlocks,
  }) =>
      _ChatDisplayItem._(keyId: keyId, message: message, textBlocks: textBlocks);

  factory _ChatDisplayItem.process({
    required String keyId,
    required List<_ProcessStep> steps,
  }) =>
      _ChatDisplayItem._(keyId: keyId, processSteps: steps);

  factory _ChatDisplayItem.question({
    required String keyId,
    required MessageBlock questionBlock,
    bool answered = false,
    String? answerSummary,
  }) =>
      _ChatDisplayItem._(
        keyId: keyId,
        questionBlock: questionBlock,
        questionAnswered: answered,
        questionAnswerSummary: answerSummary,
      );
}

class _SidebarSortToggle extends StatelessWidget {
  final bool isRecent;
  final ValueChanged<String> onSelect;

  const _SidebarSortToggle({
    required this.isRecent,
    required this.onSelect,
  });

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Container(
      padding: const EdgeInsets.all(2),
      decoration: BoxDecoration(
        color: scheme.surfaceContainerHighest.withValues(alpha: 0.55),
        borderRadius: BorderRadius.circular(10),
      ),
      child: Row(
        children: [
          _buildSegment(
            context,
            label: '项目 · 最近更新',
            icon: Icons.folder_outlined,
            selected: !isRecent,
            onTap: () => onSelect('project'),
          ),
          _buildSegment(
            context,
            label: '最近对话',
            icon: Icons.schedule_rounded,
            selected: isRecent,
            onTap: () => onSelect('recent'),
          ),
        ],
      ),
    );
  }

  Widget _buildSegment(
    BuildContext context, {
    required String label,
    required IconData icon,
    required bool selected,
    required VoidCallback onTap,
  }) {
    final scheme = Theme.of(context).colorScheme;
    return Expanded(
      child: InkWell(
        borderRadius: BorderRadius.circular(8),
        onTap: onTap,
        child: Container(
          padding: const EdgeInsets.symmetric(vertical: 5),
          decoration: BoxDecoration(
            color: selected ? scheme.surface : Colors.transparent,
            borderRadius: BorderRadius.circular(8),
          ),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Icon(
                icon,
                size: 13.5,
                color: selected ? scheme.primary : scheme.onSurfaceVariant,
              ),
              const SizedBox(width: 4),
              Flexible(
                child: Text(
                  label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: selected ? FontWeight.w600 : FontWeight.normal,
                    color: selected ? scheme.onSurface : scheme.onSurfaceVariant,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _ProcessDropdownCard extends StatefulWidget {
  final List<_ProcessStep> steps;
  final bool initiallyExpanded;
  final ValueChanged<int> onExpandSeq;

  const _ProcessDropdownCard({
    super.key,
    required this.steps,
    this.initiallyExpanded = false,
    required this.onExpandSeq,
  });

  @override
  State<_ProcessDropdownCard> createState() => _ProcessDropdownCardState();
}

class _ProcessDropdownCardState extends State<_ProcessDropdownCard> {
  late bool _expanded = widget.initiallyExpanded;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    var reasoningCount = 0;
    var reasoningChars = 0;
    var toolCallCount = 0;
    var toolResultCount = 0;
    var errorCount = 0;
    final toolNames = <String>[];
    String latestThoughtPreview = '';

    for (final s in widget.steps) {
      final b = s.block;
      if (b.type == 'reasoning') {
        reasoningCount += 1;
        reasoningChars += b.text.length;
        final cleaned = b.text.replaceAll(RegExp(r'\s+'), ' ').trim();
        if (cleaned.isNotEmpty) {
          latestThoughtPreview = cleaned;
        }
      } else if (b.type == 'tool_call') {
        toolCallCount += 1;
        final n = b.name.trim();
        if (n.isNotEmpty && !toolNames.contains(n)) {
          toolNames.add(n);
        }
      } else if (b.type == 'tool_result') {
        toolResultCount += 1;
        if (b.isError) errorCount += 1;
        final n = b.name.trim();
        if (n.isNotEmpty && !toolNames.contains(n)) {
          toolNames.add(n);
        }
      }
    }

    final totalTools = toolCallCount > 0 ? toolCallCount : toolResultCount;
    final headerTitle = (reasoningCount > 0 && totalTools > 0)
        ? '思考与工具过程'
        : (reasoningCount > 0 ? '思考过程' : '工具调用过程');

    final summaryParts = <String>[];
    if (reasoningCount > 0) {
      summaryParts.add(
        reasoningCount > 1
            ? '已思考 $reasoningCount 段（共 $reasoningChars 字）'
            : '已思考（$reasoningChars 字）',
      );
    }
    if (totalTools > 0) {
      final namesPreview = toolNames.isEmpty
          ? ''
          : '：${toolNames.take(2).join("、")}${toolNames.length > 2 ? " 等" : ""}';
      summaryParts.add('执行 $totalTools 次工具$namesPreview');
    }
    if (errorCount > 0) {
      summaryParts.add('含 $errorCount 项异常');
    }
    final summaryLine = summaryParts.join(' · ');
    final extraNote = latestThoughtPreview.isNotEmpty
        ? latestThoughtPreview
        : '点击下拉查看完整推理与工具执行明细';

    return Align(
      alignment: Alignment.centerLeft,
      child: Container(
        width: double.infinity,
        margin: const EdgeInsets.only(bottom: 6, right: 20),
        decoration: BoxDecoration(
          color: scheme.surfaceContainerHighest.withValues(alpha: 0.36),
          borderRadius: BorderRadius.circular(12),
          border: Border.all(
            color: errorCount > 0
                ? scheme.error.withValues(alpha: 0.35)
                : scheme.outlineVariant.withValues(alpha: 0.45),
          ),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            InkWell(
              borderRadius: BorderRadius.circular(12),
              onTap: () => setState(() => _expanded = !_expanded),
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Padding(
                      padding: const EdgeInsets.only(top: 1),
                      child: Icon(
                        totalTools > 0
                            ? Icons.auto_awesome_motion_outlined
                            : Icons.psychology_outlined,
                        size: 15,
                        color: errorCount > 0 ? scheme.error : scheme.primary,
                      ),
                    ),
                    const SizedBox(width: 7),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Row(
                            children: [
                              Text(
                                headerTitle,
                                style: TextStyle(
                                  fontSize: 12.5,
                                  fontWeight: FontWeight.w600,
                                  color: scheme.onSurface,
                                ),
                              ),
                              const SizedBox(width: 6),
                              Expanded(
                                child: Text(
                                  summaryLine,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontSize: 11,
                                    color: errorCount > 0
                                        ? scheme.error
                                        : scheme.onSurfaceVariant,
                                  ),
                                ),
                              ),
                            ],
                          ),
                          const SizedBox(height: 2),
                          Text(
                            extraNote,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 11,
                              color: scheme.onSurfaceVariant.withValues(alpha: 0.8),
                            ),
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(width: 4),
                    Icon(
                      _expanded ? Icons.expand_less_rounded : Icons.expand_more_rounded,
                      size: 18,
                      color: scheme.onSurfaceVariant,
                    ),
                  ],
                ),
              ),
            ),
            if (_expanded) ...[
              Divider(height: 1, color: scheme.outlineVariant.withValues(alpha: 0.35)),
              Padding(
                padding: const EdgeInsets.fromLTRB(8, 4, 8, 6),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    for (final step in widget.steps) _buildStepItem(context, step),
                  ],
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }

  Widget _buildStepItem(BuildContext context, _ProcessStep step) {
    final scheme = Theme.of(context).colorScheme;
    final block = step.block;
    switch (block.type) {
      case 'reasoning':
        return _CompactCollapsibleBlock(
          icon: Icons.psychology_outlined,
          iconColor: scheme.onSurfaceVariant,
          title: '思考 · ${block.text.length} 字',
          initiallyExpanded: widget.steps.length == 1,
          child: Container(
            width: double.infinity,
            margin: const EdgeInsets.only(top: 4, bottom: 2),
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
            decoration: BoxDecoration(
              color: scheme.surface.withValues(alpha: 0.65),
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
                  onPressed: () => widget.onExpandSeq(step.seq),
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
                  onPressed: () => widget.onExpandSeq(step.seq),
                  child: Text(
                    '加载完整输出 (${block.totalChars} 字)',
                    style: const TextStyle(fontSize: 11.5),
                  ),
                ),
            ],
          ),
        );
      default:
        return const SizedBox.shrink();
    }
  }
}

class _MessageBubble extends StatelessWidget {
  final ChatFileLoader loadFile;
  final BridgeMessage message;
  final List<MessageBlock>? blocksOverride;
  final bool autoExpandReasoning;
  final VoidCallback onExpand;

  const _MessageBubble({
    super.key,
    required this.loadFile,
    required this.message,
    this.blocksOverride,
    this.autoExpandReasoning = false,
    required this.onExpand,
  });

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final isUser = message.role == 'user';
    final isTool = message.role == 'tool';
    final blocks = blocksOverride ?? message.blocks;

    if (isUser) {
      final text = blocks.map((b) => b.displayText).join('\n');
      return Align(
        alignment: Alignment.centerRight,
        child: Container(
          margin: const EdgeInsets.only(bottom: 10, left: 48),
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
          decoration: BoxDecoration(
            color: scheme.primary,
            borderRadius: BorderRadius.circular(16),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (text.isNotEmpty) SelectableText(
                text,
                style: TextStyle(color: scheme.onPrimary, fontSize: 15, height: 1.45),
              ),
              for (final block in blocks) ..._cards(block),
            ],
          ),
        ),
      );
    }

    final hasMainText = blocks.any((b) => b.type == 'text' && b.text.trim().isNotEmpty);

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
            for (final block in blocks) ...[
              if (block.files.isEmpty || block.displayText.isNotEmpty) _buildBlock(context, block),
              ..._cards(block),
            ],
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

  Iterable<Widget> _cards(MessageBlock block) => block.files.map((file) =>
      ChatFileCard(key: ObjectKey(file), file: file, load: loadFile));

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
            data: block.displayText,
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
                borderRadius: BorderRadius.circular(8),
              ),
              tableColumnWidth: const BoundedIntrinsicColumnWidth(
                minWidth: 72,
                maxWidth: 220,
              ),
              tableScrollbarThumbVisibility: true,
              tablePadding: const EdgeInsets.only(top: 4, bottom: 10),
              tableHeadAlign: TextAlign.left,
              tableHead: const TextStyle(fontSize: 13.5, fontWeight: FontWeight.w600, height: 1.35),
              tableBody: const TextStyle(fontSize: 13.5, height: 1.4),
              tableHeadCellsPadding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
              tableCellsPadding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
              tableHeadCellsDecoration: BoxDecoration(
                color: scheme.surfaceContainerHighest.withValues(alpha: 0.85),
              ),
              tableCellsDecoration: BoxDecoration(
                color: scheme.surface.withValues(alpha: 0.35),
              ),
              tableVerticalAlignment: TableCellVerticalAlignment.top,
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
                child: _CompactCollapsibleBlock(
                  icon: Icons.psychology_outlined,
                  iconColor: scheme.primary,
                  title: '思考中 · ${reasoning.length} 字（点击展开实时推理）',
                  child: Container(
                    width: double.infinity,
                    margin: const EdgeInsets.only(top: 4),
                    padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
                    decoration: BoxDecoration(
                      color: scheme.surface.withValues(alpha: 0.65),
                      borderRadius: BorderRadius.circular(8),
                    ),
                    child: SelectableText(
                      reasoning,
                      style: TextStyle(fontSize: 11.5, color: scheme.onSurfaceVariant, height: 1.38),
                    ),
                  ),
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

class _SideChatIcon extends StatelessWidget {
  const _SideChatIcon({required this.side});

  final bool side;

  @override
  Widget build(BuildContext context) {
    const size = 18.0;
    const sideWidth = 6.0;
    final edge = BorderSide(color: IconTheme.of(context).color!, width: 1.6);
    return Semantics(
      label: side ? '当前为侧边聊天' : '当前为主对话',
      child: Container(
        key: const ValueKey('chat-position'),
        width: size,
        height: size,
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(2.5),
          border: Border(
            top: edge,
            bottom: edge,
            left: side ? edge : edge.copyWith(width: size - sideWidth),
            right: side ? edge.copyWith(width: sideWidth) : edge,
          ),
        ),
      ),
    );
  }
}

class _WorkingSpinner extends StatefulWidget {
  final double size;
  final Color color;

  const _WorkingSpinner({
    this.size = 16,
    required this.color,
  });

  @override
  State<_WorkingSpinner> createState() => _WorkingSpinnerState();
}

class _WorkingSpinnerState extends State<_WorkingSpinner>
    with SingleTickerProviderStateMixin {
  late final AnimationController _anim;

  @override
  void initState() {
    super.initState();
    _anim = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 950),
    )..repeat();
  }

  @override
  void dispose() {
    _anim.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      width: widget.size,
      height: widget.size,
      child: AnimatedBuilder(
        animation: _anim,
        builder: (context, _) {
          return CustomPaint(
            painter: _WorkingSpinnerPainter(
              progress: _anim.value,
              color: widget.color,
            ),
          );
        },
      ),
    );
  }
}

class _WorkingSpinnerPainter extends CustomPainter {
  final double progress;
  final Color color;

  const _WorkingSpinnerPainter({
    required this.progress,
    required this.color,
  });

  @override
  void paint(Canvas canvas, Size size) {
    final stroke = (size.width * 0.14).clamp(1.6, 2.4);
    final rect = Offset.zero & size;
    final insetRect = rect.deflate(stroke / 2);

    final trackPaint = Paint()
      ..color = color.withValues(alpha: 0.22)
      ..style = PaintingStyle.stroke
      ..strokeWidth = stroke;
    canvas.drawOval(insetRect, trackPaint);

    final arcPaint = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = stroke
      ..strokeCap = StrokeCap.round;

    final startAngle = progress * math.pi * 2 - math.pi / 2;
    const sweepAngle = math.pi * 1.15;
    canvas.drawArc(insetRect, startAngle, sweepAngle, false, arcPaint);
  }

  @override
  bool shouldRepaint(_WorkingSpinnerPainter oldDelegate) =>
      oldDelegate.progress != progress || oldDelegate.color != color;
}

class BoundedIntrinsicColumnWidth extends IntrinsicColumnWidth {
  final double minWidth;
  final double maxWidth;

  const BoundedIntrinsicColumnWidth({
    this.minWidth = 72,
    this.maxWidth = 220,
  });

  @override
  double minIntrinsicWidth(Iterable<RenderBox> cells, double containerWidth) {
    final w = super.minIntrinsicWidth(cells, containerWidth);
    return w.clamp(minWidth, maxWidth);
  }

  @override
  double maxIntrinsicWidth(Iterable<RenderBox> cells, double containerWidth) {
    final w = super.maxIntrinsicWidth(cells, containerWidth);
    return w.clamp(minWidth, maxWidth);
  }
}

/// Detect explicit A/B/C/D choice lists at the end of a plain-text assistant message.
UserQuestionItem? extractInlineChoiceQuestion(String text) {
  final lines = text.split('\n');
  final found = <String, String>{};
  final pattern = RegExp(r'^\s*(?:[-*]\s*)?(?:\*\*)?([A-F])(?:\*\*)?\s*[.、:：)\]]\s*(.+?)\s*$');
  String? promptLine;
  for (final raw in lines) {
    final line = raw.trim();
    if (line.isEmpty) continue;
    final m = pattern.firstMatch(line);
    if (m != null) {
      final letter = m.group(1)!;
      final body = m.group(2)!.replaceAll(RegExp(r'^\*\*|\*\*$'), '').trim();
      if (body.isNotEmpty) {
        found[letter] = body;
      }
    } else if (found.isEmpty) {
      promptLine = line;
    }
  }
  if (!found.containsKey('A') || !found.containsKey('B')) return null;
  final ordered = <String>[];
  for (final letter in ['A', 'B', 'C', 'D', 'E', 'F']) {
    if (found.containsKey(letter)) {
      ordered.add(found[letter]!);
    } else {
      break;
    }
  }
  if (ordered.length < 2) return null;
  return UserQuestionItem(
    question: (promptLine != null && promptLine.length <= 120) ? promptLine : '请选择一项或输入你的回答',
    options: ordered,
    isMultiSelect: false,
  );
}

class UserQuestionCard extends StatefulWidget {
  final MessageBlock block;
  final bool answered;
  final String? answerSummary;
  final Future<void> Function(String answerText, List<Map<String, dynamic>> answers) onSubmit;

  const UserQuestionCard({
    super.key,
    required this.block,
    required this.answered,
    this.answerSummary,
    required this.onSubmit,
  });

  @override
  State<UserQuestionCard> createState() => _UserQuestionCardState();
}

class _UserQuestionCardState extends State<UserQuestionCard> {
  final Map<int, Set<int>> _selectedByQuestion = {};
  final Map<int, bool> _otherSelectedByQuestion = {};
  final Map<int, TextEditingController> _otherCtrls = {};
  bool _submitting = false;
  bool _submittedLocally = false;
  String? _localAnswerSummary;
  String? _submitError;

  static const _letters = ['A', 'B', 'C', 'D', 'E', 'F', 'G', 'H'];

  String _letterFor(int idx) => idx < _letters.length ? _letters[idx] : '${idx + 1}';

  TextEditingController _otherControllerFor(int qIdx) {
    return _otherCtrls.putIfAbsent(qIdx, () => TextEditingController());
  }

  @override
  void dispose() {
    for (final ctrl in _otherCtrls.values) {
      ctrl.dispose();
    }
    super.dispose();
  }

  bool get _isAnswered => widget.answered || _submittedLocally;

  bool get _canSubmit {
    if (_submitting || _isAnswered) return false;
    final qs = widget.block.questions;
    if (qs.isEmpty) return false;
    for (var i = 0; i < qs.length; i++) {
      final sel = _selectedByQuestion[i] ?? const <int>{};
      final otherOn = _otherSelectedByQuestion[i] == true;
      final otherText = _otherCtrls[i]?.text.trim() ?? '';
      if (sel.isEmpty && (!otherOn || otherText.isEmpty)) {
        return false;
      }
    }
    return true;
  }

  String _formatAnswer() {
    final qs = widget.block.questions;
    final parts = <String>[];
    for (var i = 0; i < qs.length; i++) {
      final q = qs[i];
      final sel = (_selectedByQuestion[i] ?? const <int>{}).toList()..sort();
      final chosen = <String>[
        for (final optIdx in sel)
          if (optIdx >= 0 && optIdx < q.options.length)
            '${_letterFor(optIdx)}. ${q.options[optIdx]}',
      ];
      final otherOn = _otherSelectedByQuestion[i] == true;
      final otherText = _otherCtrls[i]?.text.trim() ?? '';
      if (otherOn && otherText.isNotEmpty) {
        chosen.add(otherText);
      }
      final joined = chosen.join('；');
      if (qs.length == 1) {
        parts.add(joined);
      } else {
        parts.add('Q${i + 1}: $joined');
      }
    }
    return parts.join('\n');
  }

  Future<void> _handleSubmit() async {
    if (!_canSubmit) return;
    final answer = _formatAnswer();
    if (answer.trim().isEmpty) return;
    setState(() {
      _submitting = true;
      _submitError = null;
    });
    try {
      final answers = [
        for (var i = 0; i < widget.block.questions.length; i++)
          <String, dynamic>{
            'selectedIndices': (_selectedByQuestion[i] ?? const <int>{}).toList()..sort(),
            if (_otherSelectedByQuestion[i] == true)
              'writeInResponse': _otherCtrls[i]?.text.trim() ?? '',
          },
      ];
      await widget.onSubmit(answer, answers);
      if (!mounted) return;
      setState(() {
        _submitting = false;
        _submittedLocally = true;
        _localAnswerSummary = answer;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _submitting = false;
        _submitError = e.toString();
      });
    }
  }

  void _toggleOption(int qIdx, int optIdx, bool multi) {
    if (_isAnswered || _submitting) return;
    setState(() {
      final current = _selectedByQuestion.putIfAbsent(qIdx, () => <int>{});
      if (multi) {
        if (current.contains(optIdx)) {
          current.remove(optIdx);
        } else {
          current.add(optIdx);
        }
      } else {
        current
          ..clear()
          ..add(optIdx);
        _otherSelectedByQuestion[qIdx] = false;
      }
    });
  }

  void _toggleOther(int qIdx, bool multi) {
    if (_isAnswered || _submitting) return;
    setState(() {
      final next = !(_otherSelectedByQuestion[qIdx] == true);
      _otherSelectedByQuestion[qIdx] = next;
      if (!multi && next) {
        _selectedByQuestion[qIdx]?.clear();
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final qs = widget.block.questions;
    final answered = _isAnswered;
    final summary = widget.answerSummary ?? _localAnswerSummary;

    return Container(
      margin: const EdgeInsets.only(bottom: 12),
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: scheme.surfaceContainerHigh,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(
          color: answered
              ? Colors.green.withValues(alpha: 0.45)
              : scheme.primary.withValues(alpha: 0.55),
          width: 1.2,
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(
                answered ? Icons.check_circle_outline_rounded : Icons.help_outline_rounded,
                size: 18,
                color: answered ? Colors.green : scheme.primary,
              ),
              const SizedBox(width: 6),
              const Expanded(
                child: Text(
                  'Agent 向你提问',
                  style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w700),
                ),
              ),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                decoration: BoxDecoration(
                  color: (answered ? Colors.green : scheme.primary).withValues(alpha: 0.14),
                  borderRadius: BorderRadius.circular(999),
                ),
                child: Text(
                  answered ? '已回答' : '待选择',
                  style: TextStyle(
                    fontSize: 11,
                    fontWeight: FontWeight.w600,
                    color: answered ? Colors.green.shade400 : scheme.primary,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 10),
          for (var qIdx = 0; qIdx < qs.length; qIdx++) ...[
            if (qIdx > 0) const Divider(height: 20),
            Text(
              qs.length > 1
                  ? '${qIdx + 1}. ${qs[qIdx].question}${qs[qIdx].isMultiSelect ? "（可多选）" : ""}'
                  : '${qs[qIdx].question}${qs[qIdx].isMultiSelect ? "（可多选）" : ""}',
              style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w600, height: 1.4),
            ),
            const SizedBox(height: 8),
            for (var optIdx = 0; optIdx < qs[qIdx].options.length; optIdx++)
              Padding(
                padding: const EdgeInsets.only(bottom: 6),
                child: InkWell(
                  borderRadius: BorderRadius.circular(11),
                  onTap: answered
                      ? null
                      : () => _toggleOption(qIdx, optIdx, qs[qIdx].isMultiSelect),
                  child: Container(
                    width: double.infinity,
                    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 9),
                    decoration: BoxDecoration(
                      color: (_selectedByQuestion[qIdx]?.contains(optIdx) == true)
                          ? scheme.primaryContainer.withValues(alpha: 0.72)
                          : scheme.surface.withValues(alpha: 0.72),
                      borderRadius: BorderRadius.circular(11),
                      border: Border.all(
                        color: (_selectedByQuestion[qIdx]?.contains(optIdx) == true)
                            ? scheme.primary
                            : scheme.outlineVariant.withValues(alpha: 0.5),
                      ),
                    ),
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Container(
                          width: 24,
                          height: 24,
                          alignment: Alignment.center,
                          decoration: BoxDecoration(
                            color: (_selectedByQuestion[qIdx]?.contains(optIdx) == true)
                                ? scheme.primary
                                : scheme.surfaceContainerHighest,
                            borderRadius: BorderRadius.circular(7),
                          ),
                          child: Text(
                            _letterFor(optIdx),
                            style: TextStyle(
                              fontSize: 12,
                              fontWeight: FontWeight.w700,
                              color: (_selectedByQuestion[qIdx]?.contains(optIdx) == true)
                                  ? scheme.onPrimary
                                  : scheme.onSurface,
                            ),
                          ),
                        ),
                        const SizedBox(width: 10),
                        Expanded(
                          child: Padding(
                            padding: const EdgeInsets.only(top: 2),
                            child: Text(
                              qs[qIdx].options[optIdx],
                              style: const TextStyle(fontSize: 13.5, height: 1.35),
                            ),
                          ),
                        ),
                        if (_selectedByQuestion[qIdx]?.contains(optIdx) == true)
                          Icon(Icons.check_rounded, size: 18, color: scheme.primary),
                      ],
                    ),
                  ),
                ),
              ),
            if (!answered) ...[
              InkWell(
                borderRadius: BorderRadius.circular(11),
                onTap: () => _toggleOther(qIdx, qs[qIdx].isMultiSelect),
                child: Container(
                  width: double.infinity,
                  padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                  decoration: BoxDecoration(
                    color: (_otherSelectedByQuestion[qIdx] == true)
                        ? scheme.primaryContainer.withValues(alpha: 0.6)
                        : scheme.surface.withValues(alpha: 0.5),
                    borderRadius: BorderRadius.circular(11),
                    border: Border.all(
                      color: (_otherSelectedByQuestion[qIdx] == true)
                          ? scheme.primary
                          : scheme.outlineVariant.withValues(alpha: 0.45),
                    ),
                  ),
                  child: Row(
                    children: [
                      Icon(
                        Icons.edit_outlined,
                        size: 16,
                        color: (_otherSelectedByQuestion[qIdx] == true)
                            ? scheme.primary
                            : scheme.onSurfaceVariant,
                      ),
                      const SizedBox(width: 8),
                      const Text('其他 / 自定义输入', style: TextStyle(fontSize: 13)),
                    ],
                  ),
                ),
              ),
              if (_otherSelectedByQuestion[qIdx] == true)
                Padding(
                  padding: const EdgeInsets.only(top: 8),
                  child: TextField(
                    controller: _otherControllerFor(qIdx),
                    minLines: 1,
                    maxLines: 3,
                    onChanged: (_) => setState(() {}),
                    decoration: const InputDecoration(
                      border: OutlineInputBorder(),
                      isDense: true,
                      hintText: '输入你的自定义回答...',
                    ),
                  ),
                ),
            ],
          ],
          if (answered && summary != null && summary.trim().isNotEmpty) ...[
            const SizedBox(height: 8),
            Container(
              width: double.infinity,
              padding: const EdgeInsets.all(10),
              decoration: BoxDecoration(
                color: Colors.green.withValues(alpha: 0.1),
                borderRadius: BorderRadius.circular(10),
              ),
              child: Text(
                '已提交回答：$summary',
                style: TextStyle(fontSize: 12.5, color: Colors.green.shade400, height: 1.4),
              ),
            ),
          ],
          if (!answered && _submitError != null) ...[
            const SizedBox(height: 8),
            Text(
              '提交失败：$_submitError',
              style: TextStyle(fontSize: 12, color: scheme.error),
            ),
          ],
          if (!answered) ...[
            const SizedBox(height: 12),
            SizedBox(
              width: double.infinity,
              child: FilledButton.icon(
                onPressed: _canSubmit ? _handleSubmit : null,
                icon: _submitting
                    ? const SizedBox(
                        width: 16,
                        height: 16,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : const Icon(Icons.send_rounded, size: 17),
                label: Text(_submitting ? '正在提交...' : '提交回答'),
              ),
            ),
          ],
        ],
      ),
    );
  }
}
