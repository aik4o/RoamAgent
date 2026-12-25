import 'dart:async';
import 'dart:convert';
import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:web_socket_channel/web_socket_channel.dart';
import '../models/bridge_models.dart';
import 'bridge_client.dart';

enum ConnectionStatus { disconnected, connecting, connected, reconnecting }

class ActiveStreamBuffer {
  final String attemptId;
  final StringBuffer text = StringBuffer();
  final StringBuffer reasoning = StringBuffer();

  ActiveStreamBuffer(this.attemptId);
}

class BridgeController extends ChangeNotifier {
  static const _legacyStorageKey = 'agent_bridge_paired_host_v1';
  static const _savedHostsKey = 'agent_bridge_saved_hosts_v2';
  static const _lastHostIdKey = 'agent_bridge_last_host_id_v2';
  static const _unreadSessionsKeyPrefix = 'agent_bridge_unread_sessions_v1_';

  final BridgeClient client;

  BridgeController({BridgeClient? client}) : client = client ?? BridgeClient();

  ConnectionStatus _status = ConnectionStatus.disconnected;
  ConnectionStatus get status => _status;

  PairedHostConfig? _hostConfig;
  PairedHostConfig? get hostConfig => _hostConfig;

  List<PairedHostConfig> _savedHosts = const [];
  List<PairedHostConfig> get savedHosts => _savedHosts;

  String? _lastError;
  String? get lastError => _lastError;

  List<AgentDescriptor> _agents = const [];
  List<AgentDescriptor> get agents => _agents;

  List<HostAgentInfo> _hostAgents = const [];
  List<HostAgentInfo> get hostAgents => _hostAgents;

  final Set<String> _launchingAgents = {};
  bool isLaunchingAgent(String agentId) => _launchingAgents.contains(agentId);

  List<BridgeWorkspace> _workspaces = const [];
  List<BridgeWorkspace> get workspaces => _workspaces;

  List<BridgeSessionSummary> _sessions = const [];
  List<BridgeSessionSummary> get sessions => _sessions;

  List<PendingApproval> _pendingApprovals = const [];
  List<PendingApproval> get pendingApprovals => _pendingApprovals;

  // Per-session paginated message state (only kept for open/visited sessions)
  final Map<String, List<BridgeMessage>> _messagesBySession = {};
  final Map<String, bool> _hasMoreBySession = {};
  final Map<String, int?> _nextBeforeSeqBySession = {};
  final Map<String, bool> _loadingOlderBySession = {};
  final Map<String, ActiveStreamBuffer> _activeStreamBySession = {};
  final Set<String> _unreadSessionIds = <String>{};
  bool _hasInitialSnapshot = false;

  WebSocketChannel? _channel;
  StreamSubscription? _wsSub;
  Timer? _pingTimer;
  Timer? _reconnectTimer;
  int _reconnectAttempt = 0;
  int _connectGen = 0;
  bool _manualDisconnect = false;

  String? _subscribedAgentId;
  String? _subscribedSessionId;
  String? _activeSessionId;

  List<BridgeMessage> messagesFor(String sessionId) =>
      _messagesBySession[sessionId] ?? const [];

  bool hasMoreFor(String sessionId) => _hasMoreBySession[sessionId] ?? false;

  bool isLoadingOlderFor(String sessionId) => _loadingOlderBySession[sessionId] ?? false;

  ActiveStreamBuffer? activeStreamFor(String sessionId) => _activeStreamBySession[sessionId];

  bool isSessionRunning(BridgeSessionSummary session) =>
      session.running || _activeStreamBySession.containsKey(session.id);

  bool isSessionUnread(String sessionId) => _unreadSessionIds.contains(sessionId);

  int get runningSessionCount =>
      _sessions.where((s) => isSessionRunning(s)).length;

  int get unreadSessionCount =>
      _sessions.where((s) => !isSessionRunning(s) && _unreadSessionIds.contains(s.id)).length;

  void markSessionRead(String sessionId) {
    if (_unreadSessionIds.remove(sessionId)) {
      _persistUnreadForCurrentHost();
      notifyListeners();
    }
  }

  void setActiveViewingSession(String? sessionId) {
    _activeSessionId = sessionId;
    if (sessionId != null && _unreadSessionIds.remove(sessionId)) {
      _persistUnreadForCurrentHost();
      notifyListeners();
    }
  }

  Future<void> _loadUnreadForHost(String hostId) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final saved = prefs.getStringList('$_unreadSessionsKeyPrefix$hostId') ?? const <String>[];
      _unreadSessionIds
        ..clear()
        ..addAll(saved);
    } catch (_) {}
  }

  void _persistUnreadForCurrentHost() {
    final hostId = _hostConfig?.id;
    if (hostId == null || hostId.isEmpty) return;
    final list = _unreadSessionIds.toList();
    () async {
      try {
        final prefs = await SharedPreferences.getInstance();
        await prefs.setStringList('$_unreadSessionsKeyPrefix$hostId', list);
      } catch (_) {}
    }();
  }

  void _clearRuntimeHostState() {
    _agents = const [];
    _hostAgents = const [];
    _launchingAgents.clear();
    _workspaces = const [];
    _sessions = const [];
    _pendingApprovals = const [];
    _messagesBySession.clear();
    _hasMoreBySession.clear();
    _nextBeforeSeqBySession.clear();
    _loadingOlderBySession.clear();
    _activeStreamBySession.clear();
    _subscribedAgentId = null;
    _subscribedSessionId = null;
    _activeSessionId = null;
    _hasInitialSnapshot = false;
    _unreadSessionIds.clear();
  }

  List<PendingApproval> approvalsFor(String sessionId) =>
      _pendingApprovals.where((a) => a.sessionId == sessionId).toList();

  /// Restore persisted hosts (with seamless v1 -> v2 migration) and automatically
  /// reconnect to the last active host without requiring QR rescan.
  Future<void> restoreSavedHost({bool autoConnect = true}) async {
    final prefs = await SharedPreferences.getInstance();
    final loaded = <PairedHostConfig>[];

    final rawList = prefs.getString(_savedHostsKey);
    if (rawList != null && rawList.isNotEmpty) {
      try {
        final decoded = jsonDecode(rawList);
        if (decoded is List) {
          for (final item in decoded.whereType<Map<String, dynamic>>()) {
            final cfg = PairedHostConfig.fromJson(item);
            if (cfg.token.isNotEmpty && cfg.activeEndpoint.isNotEmpty) {
              loaded.add(cfg);
            }
          }
        }
      } catch (_) {}
    }

    // Migrate legacy v1 single-host record if present
    final legacyRaw = prefs.getString(_legacyStorageKey);
    if (legacyRaw != null && legacyRaw.isNotEmpty) {
      try {
        final legacyCfg = PairedHostConfig.fromJson(
          jsonDecode(legacyRaw) as Map<String, dynamic>,
        );
        if (legacyCfg.token.isNotEmpty &&
            legacyCfg.activeEndpoint.isNotEmpty &&
            !loaded.any((h) => h.id == legacyCfg.id)) {
          loaded.insert(0, legacyCfg);
        }
      } catch (_) {}
      await prefs.remove(_legacyStorageKey);
    }

    loaded.sort((a, b) => b.lastConnectedAt.compareTo(a.lastConnectedAt));
    _savedHosts = loaded;
    await _persistSavedHosts(prefs);

    if (loaded.isEmpty) {
      notifyListeners();
      return;
    }

    final lastId = prefs.getString(_lastHostIdKey);
    final target = loaded.cast<PairedHostConfig?>().firstWhere(
          (h) => h?.id == lastId,
          orElse: () => loaded.first,
        );
    if (target != null && autoConnect) {
      await connectToSavedHost(target);
    } else {
      notifyListeners();
    }
  }

  Future<void> _persistSavedHosts([SharedPreferences? existingPrefs]) async {
    final prefs = existingPrefs ?? await SharedPreferences.getInstance();
    await prefs.setString(
      _savedHostsKey,
      jsonEncode(_savedHosts.map((h) => h.toJson()).toList()),
    );
    if (_hostConfig != null) {
      await prefs.setString(_lastHostIdKey, _hostConfig!.id);
    }
  }

  Future<void> _upsertSavedHost(PairedHostConfig cfg) async {
    final next = [
      cfg,
      ..._savedHosts.where((h) => h.id != cfg.id),
    ];
    _savedHosts = next;
    await _persistSavedHosts();
  }

  /// 1-tap restore connection to any previously paired host without rescanning QR.
  Future<void> connectToSavedHost(PairedHostConfig host) async {
    final switchingHost = _hostConfig?.id != host.id;
    _lastError = null;
    _reconnectAttempt = 0;
    if (switchingHost) {
      await _closeSocketOnly();
      _clearRuntimeHostState();
      await _loadUnreadForHost(host.id);
    }
    final updated = host.copyWith(
      lastConnectedAt: DateTime.now().millisecondsSinceEpoch,
    );
    _hostConfig = updated;
    client.setConfig(updated);
    await _upsertSavedHost(updated);
    notifyListeners();
    await connect();
  }

  Future<void> removeSavedHost(String hostId) async {
    if (_hostConfig?.id == hostId) {
      await disconnect(forgetHost: false);
    }
    _savedHosts = _savedHosts.where((h) => h.id != hostId).toList();
    final prefs = await SharedPreferences.getInstance();
    await _persistSavedHosts(prefs);
    if (prefs.getString(_lastHostIdKey) == hostId) {
      if (_savedHosts.isNotEmpty) {
        await prefs.setString(_lastHostIdKey, _savedHosts.first.id);
      } else {
        await prefs.remove(_lastHostIdKey);
      }
    }
    notifyListeners();
  }

  Future<void> pairWithQrString(String rawQr) async {
    final prevHost = _hostConfig;
    final prevStatus = _status;
    _lastError = null;
    if (prevHost == null) {
      _status = ConnectionStatus.connecting;
      notifyListeners();
    }
    try {
      final payload = QrPairingPayload.parse(rawQr);
      final cfg = await client.pairFromQr(payload);
      if (prevHost?.id != cfg.id) {
        await _closeSocketOnly();
        _clearRuntimeHostState();
        await _loadUnreadForHost(cfg.id);
      }
      _hostConfig = cfg;
      _reconnectAttempt = 0;
      await _upsertSavedHost(cfg);
      await connect(manual: true);
    } catch (e) {
      if (prevHost != null) {
        _hostConfig = prevHost;
        client.setConfig(prevHost);
        _status = prevStatus;
      } else {
        _status = ConnectionStatus.disconnected;
      }
      _lastError = e.toString();
      notifyListeners();
      rethrow;
    }
  }

  Future<void> connect({bool manual = false}) async {
    final cfg = _hostConfig;
    if (cfg == null) return;
    _manualDisconnect = false;
    _reconnectTimer?.cancel();
    if (manual) {
      _reconnectAttempt = 0;
    }
    final gen = ++_connectGen;
    _status = _reconnectAttempt == 0 ? ConnectionStatus.connecting : ConnectionStatus.reconnecting;
    _lastError = null;
    notifyListeners();

    try {
      final resolved = await client.resolveReachableEndpoint(cfg);
      if (_manualDisconnect || gen != _connectGen) return;
      _hostConfig = resolved;
      await _upsertSavedHost(resolved);
      if (_manualDisconnect || gen != _connectGen) return;
      await _openWebSocket(gen);
    } catch (e) {
      if (_manualDisconnect || gen != _connectGen) return;
      _lastError = e.toString();
      _scheduleReconnect(gen);
    }
  }

  Future<void> _openWebSocket(int gen) async {
    await _closeSocketOnly();
    if (_manualDisconnect || gen != _connectGen) return;
    final ch = client.connectWebSocket();
    _channel = ch;
    await ch.ready.timeout(const Duration(seconds: 5));
    if (_manualDisconnect || gen != _connectGen) {
      try {
        await ch.sink.close();
      } catch (_) {}
      return;
    }

    _status = ConnectionStatus.connected;
    _reconnectAttempt = 0;
    _lastError = null;
    notifyListeners();

    if (_subscribedAgentId != null && _subscribedSessionId != null) {
      _sendWs({
        'type': 'session.subscribe',
        'agentId': _subscribedAgentId,
        'sessionId': _subscribedSessionId,
      });
    }

    _pingTimer?.cancel();
    _pingTimer = Timer.periodic(const Duration(seconds: 15), (_) {
      _sendWs({'type': 'ping', 'ts': DateTime.now().millisecondsSinceEpoch});
    });

    _wsSub = ch.stream.listen(
      (raw) {
        if (gen != _connectGen) return;
        _handleWsFrame(raw.toString());
      },
      onError: (Object err) {
        if (gen != _connectGen) return;
        _lastError = err.toString();
        _scheduleReconnect(gen);
      },
      onDone: () {
        if (!_manualDisconnect && gen == _connectGen) {
          _scheduleReconnect(gen);
        }
      },
      cancelOnError: false,
    );
  }

  void _scheduleReconnect(int gen) {
    if (_manualDisconnect || _hostConfig == null || gen != _connectGen) return;
    _pingTimer?.cancel();
    _status = ConnectionStatus.reconnecting;
    notifyListeners();

    final delaySeconds = (_reconnectAttempt + 1).clamp(1, 5);
    _reconnectAttempt += 1;
    _reconnectTimer?.cancel();
    _reconnectTimer = Timer(Duration(seconds: delaySeconds), () {
      if (!_manualDisconnect && gen == _connectGen) {
        void connectFuture() async => connect();
        connectFuture();
      }
    });
  }

  /// Disconnect from current host and show the host manager screen.
  /// By default (`forgetHost: false`) ALL paired hosts remain persisted so the
  /// user can restore connection in 1 tap without ever rescanning QR.
  Future<void> disconnect({bool forgetHost = false}) async {
    _manualDisconnect = true;
    _connectGen += 1;
    _reconnectTimer?.cancel();
    await _closeSocketOnly();
    final currentId = _hostConfig?.id;
    _status = ConnectionStatus.disconnected;
    _hostConfig = null;
    client.setConfig(null);
    _clearRuntimeHostState();
    if (forgetHost && currentId != null) {
      _savedHosts = _savedHosts.where((h) => h.id != currentId).toList();
      await _persistSavedHosts();
    }
    notifyListeners();
  }

  Future<void> _closeSocketOnly() async {
    _pingTimer?.cancel();
    await _wsSub?.cancel();
    _wsSub = null;
    try {
      await _channel?.sink.close();
    } catch (_) {}
    _channel = null;
  }

  void _sendWs(Map<String, dynamic> payload) {
    final ch = _channel;
    if (ch == null) return;
    try {
      ch.sink.add(jsonEncode(payload));
    } catch (_) {}
  }

  void _handleWsFrame(String raw) {
    try {
      final map = jsonDecode(raw) as Map<String, dynamic>;
      final type = map['type']?.toString();
      switch (type) {
        case 'hello':
          final incomingEndpoints = (map['endpoints'] as List?)
              ?.map((e) => e.toString())
              .where((e) => e.isNotEmpty)
              .toList();
          final current = _hostConfig;
          if (current != null && incomingEndpoints != null && incomingEndpoints.isNotEmpty) {
            final merged = <String>[
              current.activeEndpoint,
              ...incomingEndpoints.where((e) => e != current.activeEndpoint),
              ...current.endpoints
                  .where((e) => e != current.activeEndpoint && !incomingEndpoints.contains(e)),
            ];
            final updated = current.copyWith(
              endpoints: merged,
              lastConnectedAt: DateTime.now().millisecondsSinceEpoch,
            );
            _hostConfig = updated;
            client.setConfig(updated);
            void save() async => _upsertSavedHost(updated);
            save();
          }
        case 'snapshot':
          _applySnapshot(map['snapshot'] as Map<String, dynamic>);
        case 'workspace.upsert':
          _upsertWorkspace(BridgeWorkspace.fromJson(map['workspace'] as Map<String, dynamic>));
        case 'workspace.remove':
          final wsId = map['workspaceId']?.toString();
          _workspaces = _workspaces.where((w) => w.id != wsId).toList();
          notifyListeners();
        case 'workspace.order':
          final order = (map['workspaceIds'] as List? ?? const []).map((e) => e.toString()).toList();
          final byId = {for (final w in _workspaces) w.id: w};
          final sorted = <BridgeWorkspace>[
            for (final id in order)
              if (byId.containsKey(id)) byId[id]!,
            for (final w in _workspaces)
              if (!order.contains(w.id)) w,
          ];
          _workspaces = sorted;
          notifyListeners();
        case 'session.upsert':
          _upsertSession(BridgeSessionSummary.fromJson(map['session'] as Map<String, dynamic>));
        case 'session.remove':
          final sid = map['sessionId']?.toString();
          if (sid != null) {
            _sessions = _sessions.where((s) => s.id != sid).toList();
            _messagesBySession.remove(sid);
            _activeStreamBySession.remove(sid);
            if (_unreadSessionIds.remove(sid)) {
              _persistUnreadForCurrentHost();
            }
            notifyListeners();
          }
        case 'session.status':
          final sid = map['sessionId']?.toString();
          final running = map['running'] == true;
          if (sid != null) {
            final prev = _sessions.cast<BridgeSessionSummary?>().firstWhere(
                  (s) => s?.id == sid,
                  orElse: () => null,
                );
            if (running) {
              if (_unreadSessionIds.remove(sid)) {
                _persistUnreadForCurrentHost();
              }
            } else if (prev != null && prev.running && sid != _activeSessionId) {
              if (_unreadSessionIds.add(sid)) {
                _persistUnreadForCurrentHost();
              }
            }
          }
          _sessions = _sessions
              .map((s) => s.id == sid ? s.copyWith(running: running) : s)
              .toList();
          notifyListeners();
        case 'session.error':
          _lastError = map['message']?.toString();
          notifyListeners();
        case 'message.committed':
          final sid = map['sessionId']?.toString();
          final msgJson = map['message'] as Map<String, dynamic>?;
          if (sid != null && msgJson != null) {
            final msg = BridgeMessage.fromJson(msgJson);
            _appendCommittedMessage(sid, msg);
          }
        case 'message.stream_start':
          final sid = map['sessionId']?.toString();
          final attemptId = map['attemptId']?.toString() ?? '';
          if (sid != null) {
            _activeStreamBySession[sid] = ActiveStreamBuffer(attemptId);
            notifyListeners();
          }
        case 'message.stream_delta':
          final sid = map['sessionId']?.toString();
          final attemptId = map['attemptId']?.toString() ?? '';
          final channel = map['channel']?.toString() ?? 'text';
          final delta = map['delta']?.toString() ?? '';
          if (sid != null && delta.isNotEmpty) {
            final buf = _activeStreamBySession.putIfAbsent(
              sid,
              () => ActiveStreamBuffer(attemptId),
            );
            if (channel == 'reasoning') {
              buf.reasoning.write(delta);
            } else {
              buf.text.write(delta);
            }
            notifyListeners();
          }
        case 'message.stream_end':
          final sid = map['sessionId']?.toString();
          if (sid != null) {
            _activeStreamBySession.remove(sid);
            notifyListeners();
          }
        case 'approval.requested':
          final approval = PendingApproval.fromJson(map['approval'] as Map<String, dynamic>);
          _pendingApprovals = [
            ..._pendingApprovals.where((a) => a.requestId != approval.requestId),
            approval,
          ];
          notifyListeners();
        case 'approval.resolved':
          final reqId = map['requestId']?.toString();
          _pendingApprovals = _pendingApprovals.where((a) => a.requestId != reqId).toList();
          notifyListeners();
      }
    } catch (_) {
      // Ignore malformed frame
    }
  }

  void _applySnapshot(Map<String, dynamic> snap) {
    final prevById = {for (final s in _sessions) s.id: s};
    _agents = (snap['agents'] as List? ?? const [])
        .whereType<Map<String, dynamic>>()
        .map(AgentDescriptor.fromJson)
        .toList();
    _workspaces = (snap['workspaces'] as List? ?? const [])
        .whereType<Map<String, dynamic>>()
        .map(BridgeWorkspace.fromJson)
        .toList();
    _sessions = (snap['sessions'] as List? ?? const [])
        .whereType<Map<String, dynamic>>()
        .map(BridgeSessionSummary.fromJson)
        .toList();
    _pendingApprovals = (snap['pendingApprovals'] as List? ?? const [])
        .whereType<Map<String, dynamic>>()
        .map(PendingApproval.fromJson)
        .toList();

    var unreadChanged = false;
    final currentIds = {for (final s in _sessions) s.id};
    final beforeLen = _unreadSessionIds.length;
    _unreadSessionIds.retainAll(currentIds);
    if (_unreadSessionIds.length != beforeLen) {
      unreadChanged = true;
    }
    if (_hasInitialSnapshot) {
      for (final s in _sessions) {
        if (s.running) {
          if (_unreadSessionIds.remove(s.id)) unreadChanged = true;
        } else if (s.id != _activeSessionId) {
          final prev = prevById[s.id];
          if (prev != null &&
              (prev.running ||
                  (s.updatedAt > prev.updatedAt &&
                      s.title == prev.title &&
                      s.pinned == prev.pinned))) {
            if (_unreadSessionIds.add(s.id)) unreadChanged = true;
          }
        }
      }
    }
    if (_activeSessionId != null && _unreadSessionIds.remove(_activeSessionId)) {
      unreadChanged = true;
    }
    _hasInitialSnapshot = true;
    if (unreadChanged) {
      _persistUnreadForCurrentHost();
    }

    notifyListeners();
    void loadHostAgents() async => refreshHostAgents();
    loadHostAgents();
  }

  void _upsertWorkspace(BridgeWorkspace ws) {
    final idx = _workspaces.indexWhere((w) => w.id == ws.id);
    final next = [..._workspaces];
    if (idx >= 0) {
      next[idx] = ws;
    } else {
      next.insert(0, ws);
    }
    _workspaces = next;
    notifyListeners();
  }

  void _upsertSession(BridgeSessionSummary session) {
    if (session.archived) {
      _sessions = _sessions.where((s) => s.id != session.id).toList();
      if (_unreadSessionIds.remove(session.id)) {
        _persistUnreadForCurrentHost();
      }
      notifyListeners();
      return;
    }
    final idx = _sessions.indexWhere((s) => s.id == session.id);
    final prev = idx >= 0 ? _sessions[idx] : null;
    if (session.running) {
      if (_unreadSessionIds.remove(session.id)) {
        _persistUnreadForCurrentHost();
      }
    } else if (session.id != _activeSessionId) {
      final finishedFromRunning = prev != null && prev.running;
      final updatedInBackground = _hasInitialSnapshot &&
          prev != null &&
          session.updatedAt > prev.updatedAt &&
          session.title == prev.title &&
          session.pinned == prev.pinned;
      if ((finishedFromRunning || updatedInBackground) &&
          _unreadSessionIds.add(session.id)) {
        _persistUnreadForCurrentHost();
      }
    }
    final next = [..._sessions];
    if (idx >= 0) {
      next[idx] = session;
    } else {
      next.insert(0, session);
    }
    next.sort((a, b) {
      if (a.pinned != b.pinned) return a.pinned ? -1 : 1;
      return b.updatedAt.compareTo(a.updatedAt);
    });
    _sessions = next;
    notifyListeners();
  }

  void _appendCommittedMessage(String sessionId, BridgeMessage msg) {
    final list = [...(_messagesBySession[sessionId] ?? const <BridgeMessage>[])];
    final existingIdx = list.indexWhere((m) => m.seq == msg.seq);
    if (existingIdx >= 0) {
      list[existingIdx] = msg;
    } else {
      list.add(msg);
      list.sort((a, b) => a.seq.compareTo(b.seq));
    }
    _messagesBySession[sessionId] = list;
    if (msg.role == 'assistant') {
      _activeStreamBySession.remove(sessionId);
      if (sessionId != _activeSessionId && _unreadSessionIds.add(sessionId)) {
        _persistUnreadForCurrentHost();
      }
    }
    notifyListeners();
  }

  // ---- High-level User Actions (all sync live to Desktop) ----

  Future<void> refreshSnapshot() async {
    final snap = await client.fetchSnapshot();
    _applySnapshot(snap);
    await refreshHostAgents();
  }

  Future<void> refreshHostAgents() async {
    if (_hostConfig == null) return;
    try {
      _hostAgents = await client.fetchHostAgents();
      notifyListeners();
    } catch (_) {
      // Ignore if connected to an older Hub without /api/v1/host/agents
    }
  }

  Future<String> launchHostAgent(String agentId) async {
    _launchingAgents.add(agentId);
    notifyListeners();
    try {
      final msg = await client.launchHostAgent(agentId);
      // Poll briefly in the background so UI flips to online automatically once desktop client connects
      () async {
        try {
          for (var i = 0; i < 8; i++) {
            await Future<void>.delayed(const Duration(seconds: 2));
            if (_hostConfig == null) break;
            await refreshSnapshot();
            if (_agents.any((a) => a.id == agentId)) break;
          }
        } catch (_) {
        } finally {
          _launchingAgents.remove(agentId);
          notifyListeners();
        }
      }();
      return msg;
    } catch (_) {
      _launchingAgents.remove(agentId);
      notifyListeners();
      rethrow;
    }
  }

  Future<Map<String, dynamic>> fetchHostDirs({String path = ''}) async {
    return await client.fetchHostDirs(path: path);
  }

  Future<BridgeWorkspace> createWorkspace({
    required String agentId,
    required String path,
    String? title,
  }) async {
    final created = await client.createWorkspace(agentId, path, title: title);
    _upsertWorkspace(created);
    return created;
  }

  Future<BridgeSessionSummary> createSession({
    String agentId = 'deepseek-harness',
    String? workspaceId,
    String? initialPrompt,
  }) async {
    final created = await client.createSession(
      agentId,
      workspaceId: workspaceId,
      initialPrompt: initialPrompt,
    );
    _upsertSession(created);
    return created;
  }

  Future<void> deleteSession(BridgeSessionSummary session) async {
    await client.deleteSession(session.agentId, session.id);
    _sessions = _sessions.where((s) => s.id != session.id).toList();
    _messagesBySession.remove(session.id);
    _activeStreamBySession.remove(session.id);
    if (_unreadSessionIds.remove(session.id)) {
      _persistUnreadForCurrentHost();
    }
    notifyListeners();
  }

  Future<void> renameSession(BridgeSessionSummary session, String title) async {
    final accepted = await client.renameSession(session.agentId, session.id, title);
    _upsertSession(session.copyWith(title: accepted));
  }

  Future<void> togglePinSession(BridgeSessionSummary session) async {
    final nextPinned = !session.pinned;
    await client.setPinSession(session.agentId, session.id, nextPinned);
    _upsertSession(session.copyWith(pinned: nextPinned));
  }

  Future<void> openSession(BridgeSessionSummary session, {int limit = 25}) async {
    if (_subscribedSessionId != null && _subscribedAgentId != null) {
      _sendWs({
        'type': 'session.unsubscribe',
        'agentId': _subscribedAgentId,
        'sessionId': _subscribedSessionId,
      });
    }
    _subscribedAgentId = session.agentId;
    _subscribedSessionId = session.id;
    _activeSessionId = session.id;
    if (_unreadSessionIds.remove(session.id)) {
      _persistUnreadForCurrentHost();
    }
    _sendWs({
      'type': 'session.subscribe',
      'agentId': session.agentId,
      'sessionId': session.id,
    });

    // Always load only the latest N messages first — instant even on huge sessions.
    final page = await client.fetchMessagesPage(session.agentId, session.id, limit: limit);
    _messagesBySession[session.id] = page.messages;
    _hasMoreBySession[session.id] = page.hasMore;
    _nextBeforeSeqBySession[session.id] = page.nextBeforeSeq;
    notifyListeners();
  }

  void closeSession(BridgeSessionSummary session) {
    if (_activeSessionId == session.id) {
      _activeSessionId = null;
    }
    if (_subscribedSessionId == session.id) {
      _sendWs({
        'type': 'session.unsubscribe',
        'agentId': session.agentId,
        'sessionId': session.id,
      });
      _subscribedAgentId = null;
      _subscribedSessionId = null;
    }
  }

  Future<void> loadOlderMessages(BridgeSessionSummary session, {int limit = 25}) async {
    final sid = session.id;
    if (!hasMoreFor(sid) || isLoadingOlderFor(sid)) return;
    final beforeSeq = _nextBeforeSeqBySession[sid];
    if (beforeSeq == null) return;

    _loadingOlderBySession[sid] = true;
    notifyListeners();
    try {
      final page = await client.fetchMessagesPage(
        session.agentId,
        sid,
        beforeSeq: beforeSeq,
        limit: limit,
      );
      final current = _messagesBySession[sid] ?? const <BridgeMessage>[];
      final existingSeqs = {for (final m in current) m.seq};
      final merged = <BridgeMessage>[
        ...page.messages.where((m) => !existingSeqs.contains(m.seq)),
        ...current,
      ];
      merged.sort((a, b) => a.seq.compareTo(b.seq));
      _messagesBySession[sid] = merged;
      _hasMoreBySession[sid] = page.hasMore;
      _nextBeforeSeqBySession[sid] = page.nextBeforeSeq;
    } finally {
      _loadingOlderBySession[sid] = false;
      notifyListeners();
    }
  }

  Future<void> expandMessageDetail(BridgeSessionSummary session, int seq) async {
    final detail = await client.fetchMessageDetail(session.agentId, session.id, seq);
    _appendCommittedMessage(session.id, detail);
  }

  Future<void> sendMessage(BridgeSessionSummary session, String text) async {
    await client.sendMessage(session.agentId, session.id, text);
  }

  Future<void> cancelSession(BridgeSessionSummary session) async {
    await client.cancelSession(session.agentId, session.id);
  }

  Future<void> respondApproval(PendingApproval approval, bool allow) async {
    await client.respondApproval(approval.agentId, approval.requestId, allow);
    _pendingApprovals = _pendingApprovals.where((a) => a.requestId != approval.requestId).toList();
    notifyListeners();
  }

  Future<Map<String, dynamic>> transcribeVoice({
    required Uint8List wavBytes,
    String mode = 'final',
    String? draftText,
    String language = 'auto',
    String? projectTitle,
    String? agentName,
    String? recentContext,
    List<String> vocabHints = const [],
  }) async {
    return await client.transcribeVoice(
      wavBytes: wavBytes,
      mode: mode,
      draftText: draftText,
      language: language,
      projectTitle: projectTitle,
      agentName: agentName,
      recentContext: recentContext,
      vocabHints: vocabHints,
    );
  }

  @override
  void dispose() {
    _manualDisconnect = true;
    _reconnectTimer?.cancel();
    _pingTimer?.cancel();
    _wsSub?.cancel();
    _channel?.sink.close();
    super.dispose();
  }
}
