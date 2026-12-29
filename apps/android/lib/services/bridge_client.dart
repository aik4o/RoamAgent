import 'dart:async';
import 'dart:convert';
import 'dart:io' show HandshakeException, HttpClient, zlib;
import 'dart:typed_data';
import 'package:http/http.dart' as http;
import 'package:http/io_client.dart';
import 'package:web_socket_channel/io.dart';
import 'package:web_socket_channel/web_socket_channel.dart';
import '../models/bridge_models.dart';
import '../models/chat_file.dart';
import '../models/session_options.dart';
import 'direct_rpc.dart';
import 'e2ee_v2.dart';

typedef BridgeSocket = (WebSocketChannel, E2eeWsClientState?);

// Limit the expanded data while inflating, before allocating a JSON string.
class _SnapshotBytes implements Sink<List<int>> {
  static const maxSize = 8 * 1024 * 1024;
  final bytes = BytesBuilder(copy: false);

  @override
  void add(List<int> chunk) {
    if (bytes.length + chunk.length > maxSize) {
      throw const FormatException('Snapshot too large');
    }
    bytes.add(chunk);
  }

  @override
  void close() {}
}

class BridgeApiException implements Exception {
  final int statusCode;
  final String message;

  const BridgeApiException(this.statusCode, this.message);

  @override
  String toString() => 'HTTP $statusCode: $message';
}

class BridgeClient {
  static const Map<String, String> _tunnelHeaders = {
    'X-Pinggy-No-Screen': 'true',
    'ngrok-skip-browser-warning': 'true',
    'User-Agent': 'AgentBridgeMobile/1.0',
  };

  // An upgrade following pairing or a fallback probe can reuse its live TLS socket.
  late final HttpClient _transport = HttpClient()..idleTimeout = const Duration(minutes: 1);
  late final http.Client _http;
  PairedHostConfig? _config;
  String? _hubVersion;
  String? get hubVersion => _hubVersion;
  Set<String>? _features;
  Object _generation = Object();
  bool _legacyAttachments = false;
  DirectRpc? _direct;
  DirectRpc? get direct => _direct;

  void stopDirect() {
    _direct?.close(notify: false);
    _direct = null;
  }

  void startDirect(void Function(Map<String, dynamic>) send, void Function() changed) {
    final cfg = _config;
    if (cfg == null || !hasE2ee || _direct != null || !DirectRpc.eligible(cfg.activeEndpoint)) return;
    final link = _direct = DirectRpc(signal: send, changed: changed, probe: (peer) async {
      final reply = await _requestJson('GET', '/api/v1/rtc/probe',
          timeout: const Duration(seconds: 3), probe: peer);
      return identical(peer, _direct) && reply['ok'] == true;
    });
    unawaited(link.start());
  }

  // Absence means a pre-capability Hub. Never infer support from version equality.
  void acceptSnapshot(Map<String, dynamic> snapshot) {
    _legacyAttachments = false;
    final raw = snapshot['features'];
    _features = raw is List ? raw.whereType<String>().toSet() : null;
    _hubVersion = snapshot['hubVersion'] is String ? snapshot['hubVersion'] as String : null;
  }

  bool? supports(String feature) => _features?.contains(feature);

  Future<void> requireAttachments(String agentId) async {
    if (!hasE2ee) throw const BridgeApiException(403, '附件需要 E2EE v2 配对');
    final advertised = supports('attachments');
    if (advertised == true) return;
    if (advertised == null) {
      if (_legacyAttachments) return;
      // 0.1.107 knows this read-only route. Older Hubs return Unknown RPC route.
      final generation = _generation;
      try {
        await _requestJson('GET', '/api/v1/agents/${Uri.encodeComponent(agentId)}/sessions/_probe/attachments/_probe');
      } on BridgeApiException catch (e) {
        if (!identical(_generation, generation)) throw StateError('主机已切换，请重新选择附件');
        if (e.statusCode != 404) rethrow;
        if (e.message.contains('文件引用已过期')) {
          _legacyAttachments = true;
          return;
        }
      }
    }
    throw const BridgeApiException(404, '这台电脑暂不支持附件，请更新 Windows Hub。仍可发送文字。');
  }

  BridgeClient({http.Client? httpClient}) {
    _http = httpClient ?? IOClient(_transport);
  }

  PairedHostConfig? get config => _config;

  void setConfig(PairedHostConfig? config) {
    if (_config?.id != config?.id || _config?.token != config?.token ||
        _config?.relaySecret != config?.relaySecret || _config?.activeEndpoint != config?.activeEndpoint) {
      stopDirect();
    }
    if (_config?.id != config?.id || _config?.token != config?.token) {
      _generation = Object();
      acceptSnapshot(const {});
    }
    _config = config;
  }

  /// Try candidate endpoints in order until one responds to pairing.
  Future<PairedHostConfig> pairFromQr(
    QrPairingPayload payload, {
    String deviceName = 'Android 手机',
  }) async {
    Object? lastError;
    for (final endpoint in payload.endpoints) {
      final clean = endpoint.replaceAll(RegExp(r'/+$'), '');
      try {
        final timeout = Duration(seconds: clean.startsWith('https://') ? 10 : 4);
        final (kPairReq, kPairResp) = await E2eeV2.derivePairKeys(payload.pairToken);
        final reqNonce = E2eeV2.randomNonceHex();
        final innerReq = jsonEncode({
          'pairToken': payload.pairToken,
          'deviceName': deviceName,
          'ts': DateTime.now().millisecondsSinceEpoch,
          'nonce': reqNonce,
        });
        final encryptedReq = await E2eeV2.aeadSeal(
          kPairReq,
          utf8.encode('ab2:pair:req'),
          utf8.encode(innerReq),
        );

        var res = await _http
            .post(
              Uri.parse('$clean/api/v1/e2ee/pair'),
              headers: {
                ..._tunnelHeaders,
                'content-type': 'text/plain; charset=utf-8',
              },
              body: encryptedReq,
            )
            .timeout(timeout);

        Map<String, dynamic>? data;
        if (res.statusCode == 200) {
          final plain = await E2eeV2.aeadOpen(
            kPairResp,
            utf8.encode('ab2:pair:resp:$reqNonce'),
            res.body,
          );
          if (plain == null) {
            throw const BridgeApiException(401, '配对加密响应校验失败');
          }
          data = jsonDecode(utf8.decode(plain)) as Map<String, dynamic>;
        } else if (res.statusCode == 404 && !clean.startsWith('https://')) {
          // Legacy local/LAN Hub fallback without /api/v1/e2ee/pair
          res = await _http
              .post(
                Uri.parse('$clean/api/v1/pair'),
                headers: {
                  ..._tunnelHeaders,
                  'content-type': 'application/json',
                },
                body: jsonEncode({
                  'pairToken': payload.pairToken,
                  'deviceName': deviceName,
                }),
              )
              .timeout(timeout);
          if (res.statusCode == 200) {
            data = jsonDecode(res.body) as Map<String, dynamic>;
          }
        }

        if (data != null) {
          final remoteEndpoints = (data['endpoints'] as List? ?? payload.endpoints)
              .map((e) => e.toString())
              .toList();
          // Preserve the working endpoint alongside remote wireless/LAN endpoints
          final mergedEndpoints = <String>[
            clean,
            ...remoteEndpoints.where((e) => e != clean),
            ...payload.endpoints.where((e) => e != clean && !remoteEndpoints.contains(e)),
          ];
          final hostName = (data['hostName'] ?? payload.hostName).toString();
          final cfg = PairedHostConfig(
            id: hostName,
            hostName: hostName,
            activeEndpoint: clean,
            endpoints: mergedEndpoints,
            token: data['token'].toString(),
            relaySecret: (data['relaySecret'] ?? '').toString(),
            lastConnectedAt: DateTime.now().millisecondsSinceEpoch,
          );
          setConfig(cfg);
          return cfg;
        }
        if (res.statusCode == 401) {
          throw const BridgeApiException(401, '配对二维码已过期，请在电脑端点击“刷新二维码”后重扫');
        }
        lastError = BridgeApiException(res.statusCode, res.body);
      } on BridgeApiException {
        rethrow;
      } catch (e) {
        lastError = e;
      }
    }
    throw Exception('无法连接到电脑主机 (${payload.endpoints.join(", ")}): $lastError');
  }

  static bool isLoopbackEndpoint(String ep) {
    final lower = ep.toLowerCase();
    return lower.contains('://127.0.0.1') || lower.contains('://localhost');
  }

  static bool isEphemeralTunnel(String ep) {
    final lower = ep.toLowerCase();
    return lower.contains('.serveousercontent.com') ||
        lower.contains('.lhr.life') ||
        lower.contains('.trycloudflare.com') ||
        lower.contains('.pinggy.net') ||
        lower.contains('.pinggy.link') ||
        lower.contains('.pinggy-free.link') ||
        lower.contains('.ngrok-free.app') ||
        lower.contains('.ngrok-free.dev') ||
        lower.contains('.ngrok.io') ||
        lower.contains('.ngrok.app') ||
        lower.contains('bore.pub:');
  }

  bool get hasE2ee {
    final cfg = _config;
    return cfg != null && cfg.token.isNotEmpty && cfg.relaySecret.isNotEmpty;
  }

  String? get _currentE2eeKeyId {
    final cfg = _config;
    if (cfg == null || cfg.token.isEmpty || cfg.relaySecret.isEmpty) return null;
    return E2eeV2.deriveDeviceKeyId(E2eeV2.sha256Hex(cfg.token));
  }

  Uint8List? get _currentMasterKey {
    final cfg = _config;
    if (cfg == null || cfg.token.isEmpty || cfg.relaySecret.isEmpty) return null;
    return E2eeV2.deriveDeviceMasterKey(E2eeV2.sha256Hex(cfg.token), cfg.relaySecret);
  }

  /// Fetch latest ChaCha20-Poly1305 encrypted wireless endpoints from ntfy rendezvous channel.
  Future<List<String>> discoverEndpointsFromRelay(String relaySecret) async {
    if (relaySecret.trim().isEmpty) return const [];
    try {
      final topic = E2eeV2.deriveRelayTopic(relaySecret);
      final relayKey = await E2eeV2.deriveRelayKey(relaySecret);
      final relayAad = utf8.encode('ab2:relay:$topic');
      final uri = Uri.parse('https://ntfy.sh/$topic/json?poll=1&since=12h');
      final res = await _http
          .get(uri, headers: const {'User-Agent': 'AgentBridgeMobile/1.0'})
          .timeout(const Duration(seconds: 8));
      if (res.statusCode != 200 || res.body.isEmpty) return const [];

      List<String> bestEndpoints = const [];
      var bestTs = -1;
      for (final line in LineSplitter.split(res.body)) {
        final t = line.trim();
        if (t.isEmpty) continue;
        try {
          final frame = jsonDecode(t);
          if (frame is! Map<String, dynamic>) continue;
          final msg = frame['message']?.toString();
          if (msg == null || !msg.startsWith('ab2.')) continue;
          final plain = await E2eeV2.aeadOpen(relayKey, relayAad, msg);
          if (plain == null) continue;
          final payload = jsonDecode(utf8.decode(plain));
          if (payload is! Map<String, dynamic>) continue;
          final ts = (payload['ts'] as num?)?.toInt() ?? 0;
          final eps = (payload['endpoints'] as List? ?? const [])
              .map((e) => e.toString().replaceAll(RegExp(r'/+$'), ''))
              .where((e) => e.isNotEmpty)
              .toList();
          if (eps.isNotEmpty && ts >= bestTs) {
            bestTs = ts;
            bestEndpoints = eps;
          }
        } catch (_) {}
      }
      return bestEndpoints;
    } catch (_) {
      return const [];
    }
  }

  Future<String?> _probeEndpointsParallel(
    List<String> candidates,
    void Function() onTlsFailure, {
    String? activeEndpoint,
    void Function(BridgeSocket)? onUpgrade,
    Future<List<String>> Function()? discover,
  }) async {
    if (candidates.isEmpty && discover == null) return null;
    final winner = Completer<String?>();
    var remaining = candidates.length;
    Timer? headStart;
    var discoveryStarted = false;
    var discoveryDone = discover == null;

    // Share one winner with the saved WebSocket so a late upgrade is closed.
    Future<void> tryFresh() async {
      if (winner.isCompleted || discoveryStarted) return;
      discoveryStarted = true;
      headStart?.cancel();
      try {
        final fresh = await discover!();
        if (winner.isCompleted || fresh.isEmpty) return;
        final route = await _probeEndpointsParallel(fresh, onTlsFailure);
        if (route != null && !winner.isCompleted) winner.complete(route);
      } catch (_) {
        // Discovery is optional. Keep any saved probes and USB fallback alive.
      } finally {
        discoveryDone = true;
        if (remaining == 0 && !winner.isCompleted) winner.complete(null);
      }
    }

    if (discover != null) {
      if (candidates.isEmpty) {
        unawaited(tryFresh());
      } else if (candidates.any(isEphemeralTunnel)) {
        headStart = Timer(const Duration(milliseconds: 600), tryFresh);
      }
    }

    for (final ep in candidates) {
      () async {
        try {
          final timeout = Duration(milliseconds: ep.startsWith('https://') ? 7500 : 2500);
          // A successful upgrade is itself a reachability check. Only the
          // winning socket is handed to the controller for E2EE verification.
          if (ep == activeEndpoint && onUpgrade != null) {
            final socket = await connectWebSocket();
            var handedOff = false;
            try {
              await socket.$1.ready.timeout(timeout);
              if (!winner.isCompleted) {
                onUpgrade(socket);
                handedOff = true;
                winner.complete(ep);
              }
            } finally {
              if (!handedOff) unawaited(closeSocket(socket.$1));
            }
            return;
          }
          final res = await _http
              .get(Uri.parse('$ep/api/v1/health'), headers: _tunnelHeaders)
              .timeout(timeout);
          if (res.statusCode == 200) {
            final decoded = jsonDecode(res.body);
            if (decoded is Map && decoded['ok'] == true && !winner.isCompleted) {
              winner.complete(ep);
              return;
            }
          }
        } on HandshakeException {
          onTlsFailure();
        } on WebSocketChannelException catch (e) {
          if (e.inner is HandshakeException) onTlsFailure();
        } catch (_) {
          // Ignore unreachable or non-JSON splash endpoints
        } finally {
          remaining -= 1;
          if (remaining == 0 && !winner.isCompleted) {
            if (discoveryDone) {
              winner.complete(null);
            } else if (!discoveryStarted) {
              unawaited(tryFresh());
            }
          }
        }
      }();
    }
    final result = await winner.future;
    headStart?.cancel();
    return result;
  }

  /// Probe wireless endpoints first (so plugging/unplugging USB never interrupts wireless),
  /// automatically falling back to encrypted relay discovery if the tunnel URL rotated,
  /// and finally loopback USB only if no wireless route is reachable.
  Future<PairedHostConfig> resolveReachableEndpoint(
    PairedHostConfig cfg, {
    Set<String> failedUpgrades = const {},
    void Function(BridgeSocket)? onUpgrade,
  }) async {
    var tlsFailure = false;
    void markTlsFailure() => tlsFailure = true;
    final seen = <String>{...failedUpgrades};
    final wirelessCandidates = <String>[];
    final loopbackCandidates = <String>[];
    for (final raw in [cfg.activeEndpoint, ...cfg.endpoints]) {
      final clean = raw.replaceAll(RegExp(r'/+$'), '');
      if (clean.isEmpty || !seen.add(clean)) continue;
      if (isLoopbackEndpoint(clean)) {
        loopbackCandidates.add(clean);
      } else {
        wirelessCandidates.add(clean);
      }
    }

    var mergedEndpoints = [...cfg.endpoints];
    final generation = _generation;
    var fresh = const <String>[];
    String? reachable = await _probeEndpointsParallel(
      wirelessCandidates,
      markTlsFailure,
      activeEndpoint: cfg.activeEndpoint.replaceAll(RegExp(r'/+$'), ''),
      onUpgrade: identical(cfg, _config) && hasE2ee ? onUpgrade : null,
      discover: cfg.relaySecret.isEmpty ? null : () async {
        if (!identical(generation, _generation)) return const <String>[];
        fresh = await discoverEndpointsFromRelay(cfg.relaySecret);
        if (!identical(generation, _generation)) return const <String>[];
        return fresh.where((e) => !isLoopbackEndpoint(e) && seen.add(e)).toList();
      },
    );

    if (reachable != null && !wirelessCandidates.contains(reachable)) {
      mergedEndpoints = <String>[
        ...fresh,
        ...mergedEndpoints.where((e) => !fresh.contains(e) && !isEphemeralTunnel(e)),
      ];
    }

    // A wireless pairing need not contain a loopback address. An explicitly
    // forwarded Hub tunnel port accepts only E2EE v2, even over USB.
    const usb = 'http://127.0.0.1:19528';
    if (cfg.token.isNotEmpty && cfg.relaySecret.isNotEmpty && seen.add(usb)) {
      loopbackCandidates.add(usb);
    }
    reachable ??= await _probeEndpointsParallel(loopbackCandidates, markTlsFailure);
    if (reachable == null && tlsFailure) {
      throw const BridgeApiException(503, '公网 HTTPS 握手失败');
    }
    if (reachable == null) {
      throw const BridgeApiException(503, '暂时没有可用线路，请检查网络或电脑状态');
    }

    // Only the current controller attempt may install the resolved route.
    return cfg.copyWith(
      activeEndpoint: reachable,
      endpoints: mergedEndpoints,
      lastConnectedAt: DateTime.now().millisecondsSinceEpoch,
    );
  }

  static Future<void> closeSocket(WebSocketChannel ch) async {
    try {
      await ch.sink.close().timeout(const Duration(seconds: 1));
    } catch (_) {}
  }

  Future<BridgeSocket> connectWebSocket() async {
    final cfg = _requireConfig();
    final base = Uri.parse(cfg.activeEndpoint);
    final wsScheme = base.scheme == 'https' ? 'wss' : 'ws';
    final kid = _currentE2eeKeyId;
    final master = _currentMasterKey;
    if (kid != null && master != null) {
      final ts = DateTime.now().millisecondsSinceEpoch;
      final nonce = E2eeV2.randomNonceHex();
      final clientKp = await E2eeV2.generateEphemeralX25519();
      final clientEpk = await E2eeV2.extractPublicKeyB64(clientKp);
      final wsAuthKey = await E2eeV2.deriveWsAuthKey(master);
      final sig = E2eeV2.signWsAuthV2(wsAuthKey, kid, ts, nonce, clientEpk);
      final wsUri = base.replace(
        scheme: wsScheme,
        path: '/ws/v1/stream',
        queryParameters: {
          'e2ee': '2',
          'snapshot': 'zlib',
          'kid': kid,
          'ts': ts.toString(),
          'nonce': nonce,
          'epk': clientEpk,
          'sig': sig,
        },
      );
      final state = E2eeWsClientState(
        kid: kid,
        ts: ts,
        nonce: nonce,
        clientEpk: clientEpk,
        masterKey: master,
        wsAuthKey: wsAuthKey,
        clientKeyPair: clientKp,
      );
      return (IOWebSocketChannel.connect(wsUri, headers: _tunnelHeaders, customClient: _transport), state);
    }
    final wsUri = base.replace(
      scheme: wsScheme,
      path: '/ws/v1/stream',
      queryParameters: {'token': cfg.token},
    );
    return (IOWebSocketChannel.connect(wsUri, headers: _tunnelHeaders), null);
  }

  static Map<String, dynamic> decodeSnapshot(Map<String, dynamic> frame, {required bool encrypted}) {
    if (!frame.containsKey('snapshotZlib')) return frame['snapshot'] as Map<String, dynamic>;
    final data = frame['snapshotZlib'];
    if (!encrypted || data is! String || data.length > _SnapshotBytes.maxSize || frame.containsKey('snapshot')) {
      throw const FormatException('Invalid compressed snapshot');
    }
    final output = _SnapshotBytes();
    zlib.decoder.startChunkedConversion(output)
      ..add(base64Decode(data))
      ..close();
    return jsonDecode(utf8.decode(output.bytes.takeBytes())) as Map<String, dynamic>;
  }

  Future<Map<String, dynamic>> fetchSnapshot() async {
    return await _requestJson('GET', '/api/v1/snapshot');
  }

  Future<Map<String, dynamic>> fetchHostDirs({String path = ''}) async {
    final query = path.isEmpty ? '' : '?path=${Uri.encodeQueryComponent(path)}';
    return await _requestJson('GET', '/api/v1/host/dirs$query');
  }

  Future<List<HostAgentInfo>> fetchHostAgents() async {
    final data = await _requestJson('GET', '/api/v1/host/agents');
    return (data['agents'] as List? ?? const [])
        .whereType<Map<String, dynamic>>()
        .map(HostAgentInfo.fromJson)
        .toList();
  }

  Future<void> setAgentConnection(HostAgentInfo agent, String mode) async {
    if (!hasE2ee) throw const BridgeApiException(403, '连接设置需要 E2EE v2 配对');
    if (!agent.connectionModes.contains(mode)) throw StateError('不支持的连接方式');
    final result = await _requestJson(
      'POST',
      '/api/v1/host/agents/${Uri.encodeComponent(agent.id)}/connection',
      body: {'previous': agent.connectionMode, 'mode': mode},
    );
    if (result['id'] != agent.id || result['mode'] != mode) {
      throw const BridgeApiException(502, '主机未确认连接设置');
    }
    if (result['error'] != null) throw StateError(result['error'].toString());
  }

  Future<String> launchHostAgent(String agentId) async {
    final data = await _requestJson(
      'POST',
      '/api/v1/host/agents/${Uri.encodeComponent(agentId)}/launch',
      body: const {},
    );
    return (data['message'] ?? '正在启动...').toString();
  }

  Future<HostTunnelInfo> fetchHostTunnel() async {
    final data = await _requestJson('GET', '/api/v1/host/tunnel');
    return HostTunnelInfo.fromJson(data);
  }

  Future<HostTunnelInfo> updateHostTunnel(TunnelConfig config) async {
    final data = await _requestJson(
      'POST',
      '/api/v1/host/tunnel',
      body: config.toJson(),
    );
    return HostTunnelInfo.fromJson(data);
  }

  Future<Map<String, dynamic>> transcribeVoice({
    Uint8List? wavBytes,
    Uint8List? pcmBytes,
    String? sessionId,
    int offset = 0,
    String mode = 'final',
    String? draftText,
    String language = 'auto',
    String? projectTitle,
    String? agentName,
    String? recentContext,
    List<String> vocabHints = const [],
  }) async {
    final timeout = mode == 'partial' ? const Duration(seconds: 10) : const Duration(seconds: 48);
    return await _requestJson(
      'POST',
      '/api/v1/voice/transcribe',
      body: {
        if (wavBytes != null && wavBytes.isNotEmpty) 'audioBase64': base64Encode(wavBytes),
        if (pcmBytes != null && pcmBytes.isNotEmpty) 'pcmBase64': base64Encode(pcmBytes),
        if (sessionId != null && sessionId.isNotEmpty) 'sessionId': sessionId,
        'offset': offset,
        'mode': mode,
        'draftText': draftText ?? '',
        'language': language,
        'projectTitle': projectTitle ?? '',
        'agentName': agentName ?? '',
        'recentContext': recentContext ?? '',
        'vocabHints': vocabHints,
      },
      timeout: timeout,
    );
  }

  Future<HostVoiceAsrInfo> fetchHostVoiceAsr() async {
    final data = await _requestJson('GET', '/api/v1/host/voice-asr');
    return HostVoiceAsrInfo.fromJson(data);
  }

  Future<HostVoiceAsrInfo> updateHostVoiceAsr(VoiceAsrConfig config) async {
    final data = await _requestJson(
      'POST',
      '/api/v1/host/voice-asr',
      body: config.toRequestJson(),
    );
    return HostVoiceAsrInfo.fromJson(data);
  }

  Future<Map<String, dynamic>> fetchVoicePolishConfig() async {
    return await _requestJson('GET', '/api/v1/host/voice-polish');
  }

  Future<Map<String, dynamic>> updateVoicePolishConfig({
    required bool enabled,
    required String baseUrl,
    required String model,
    String apiKey = '',
  }) async {
    return await _requestJson(
      'POST',
      '/api/v1/host/voice-polish',
      body: {
        'enabled': enabled,
        'baseUrl': baseUrl.trim(),
        'model': model.trim(),
        'apiKey': apiKey.trim(),
      },
    );
  }

  Future<BridgeWorkspace> createWorkspace(
    String agentId,
    String path, {
    String? title,
  }) async {
    final data = await _requestJson(
      'POST',
      '/api/v1/agents/${Uri.encodeComponent(agentId)}/workspaces',
      body: {
        'path': path,
        if (title != null && title.trim().isNotEmpty) 'title': title.trim(),
      },
    );
    return BridgeWorkspace.fromJson(data['workspace'] as Map<String, dynamic>);
  }

  Future<void> deleteWorkspace(String agentId, String workspaceId) async {
    await _requestJson(
      'DELETE',
      '/api/v1/agents/${Uri.encodeComponent(agentId)}/workspaces/${Uri.encodeComponent(workspaceId)}',
    );
  }

  Future<BridgeSessionSummary> createSession(
    String agentId, {
    String? workspaceId,
    String? cwd,
    String? initialPrompt,
  }) async {
    final data = await _requestJson(
      'POST',
      '/api/v1/agents/${Uri.encodeComponent(agentId)}/sessions',
      body: {
        'workspaceId': ?workspaceId,
        if (cwd != null && workspaceId == null) 'cwd': cwd,
        'initialPrompt': ?initialPrompt,
      },
    );
    return BridgeSessionSummary.fromJson(data['session'] as Map<String, dynamic>);
  }

  Future<List<BridgeSessionSummary>> sideChats(String agentId, String parent, {bool create = false}) async {
    if ((agentId != 'codex' && agentId != 'antigravity') ||
        !hasE2ee || supports('$agentId-side-chats') != true) {
      throw const BridgeApiException(403, '侧边聊天需要新版 Hub 和加密配对');
    }
    final data = await _requestJson(
      create ? 'POST' : 'GET',
      '/api/v1/agents/$agentId/sessions/${Uri.encodeComponent(parent)}/side-chats',
    );
    final rows = data['sessions'];
    if (data['attachedToThreadId'] != parent || rows is! List || (create && rows.length != 1)) {
      throw const BridgeApiException(502, '无法确认侧边聊天归属，请刷新');
    }
    return rows.map((row) {
      if (row is! Map<String, dynamic> || row['agentId'] != agentId ||
          (row['attachedToThreadId'] != null && row['attachedToThreadId'] != parent) ||
          row['id'] is! String || row['id'] == '' || row['id'] == parent ||
          row['archived'] == true) {
        throw const BridgeApiException(502, '无效的侧边聊天，请刷新');
      }
      return BridgeSessionSummary.fromJson({...row, 'attachedToThreadId': parent});
    }).toList();
  }

  void _requireEncryptedOptions() {
    if (supports('session-options') == false) {
      throw const BridgeApiException(404, '这台电脑暂不支持对话设置，请更新 Windows Hub。');
    }
    if (_currentE2eeKeyId == null || _currentMasterKey == null) {
      throw const BridgeApiException(403, '对话设置需要 E2EE v2，请更新主机并重新配对');
    }
  }

  Future<SessionOptions> sessionOptions(String agentId, String? sessionId) async {
    _requireEncryptedOptions();
    final query = sessionId == null ? '' : '?sessionId=${Uri.encodeQueryComponent(sessionId)}';
    final path = '/api/v1/agents/${Uri.encodeComponent(agentId)}/session-options';
    final generation = _generation;
    try {
      return SessionOptions.fromJson(await _requestJson('GET', '$path$query'));
    } on BridgeApiException catch (e) {
      // 106/107 can hit a writer lock while reading an existing Codex thread.
      // The directory-only request never resumes the thread or changes its owner.
      if (!identical(_generation, generation) || agentId != 'codex' || sessionId == null ||
          supports('session-options') != null || e.statusCode != 500 ||
          !e.message.contains('already has an active writer')) {
        rethrow;
      }
      final directory = await _requestJson('GET', path);
      return SessionOptions.fromJson({...directory, 'current': null, 'permission': null});
    }
  }

  Future<bool> selectOption(String agentId, String sessionId, SessionChoice choice) async {
    _requireEncryptedOptions();
    final data = await _requestJson(
      'POST',
      '/api/v1/agents/${Uri.encodeComponent(agentId)}/sessions/${Uri.encodeComponent(sessionId)}/${choice.kind.name}',
      body: choice.request,
    );
    if (!choice.matchesReceipt(data)) {
      throw const BridgeApiException(502, '主机没有确认所选设置，请刷新核对');
    }
    return data['appliedToOwner'] == true && data['deferred'] == false;
  }

  Future<void> deleteSession(String agentId, String sessionId) async {
    await _requestJson(
      'DELETE',
      '/api/v1/agents/${Uri.encodeComponent(agentId)}/sessions/${Uri.encodeComponent(sessionId)}',
    );
  }

  Future<String> renameSession(String agentId, String sessionId, String title) async {
    final data = await _requestJson(
      'PATCH',
      '/api/v1/agents/${Uri.encodeComponent(agentId)}/sessions/${Uri.encodeComponent(sessionId)}',
      body: {'title': title},
    );
    return (data['title'] ?? title).toString();
  }

  Future<void> setPinSession(String agentId, String sessionId, bool pinned) async {
    await _requestJson(
      'PATCH',
      '/api/v1/agents/${Uri.encodeComponent(agentId)}/sessions/${Uri.encodeComponent(sessionId)}',
      body: {'pinned': pinned},
    );
  }

  Future<MessagesPage> fetchMessagesPage(
    String agentId,
    String sessionId, {
    int? beforeSeq,
    int limit = 25,
  }) async {
    final params = <String, String>{
      'limit': limit.toString(),
      if (beforeSeq != null) 'beforeSeq': beforeSeq.toString(),
    };
    final query = Uri(queryParameters: params).query;
    final data = await _requestJson(
      'GET',
      '/api/v1/agents/${Uri.encodeComponent(agentId)}/sessions/${Uri.encodeComponent(sessionId)}/messages?$query',
    );
    return MessagesPage.fromJson(data);
  }

  Future<BridgeMessage> fetchMessageDetail(String agentId, String sessionId, int seq) async {
    final data = await _requestJson(
      'GET',
      '/api/v1/agents/${Uri.encodeComponent(agentId)}/sessions/${Uri.encodeComponent(sessionId)}/messages/$seq',
    );
    return BridgeMessage.fromJson(data['message'] as Map<String, dynamic>);
  }

  Future<Uint8List> downloadAttachment(BridgeSessionSummary session, ChatFile file) async {
    if (!hasE2ee) throw const BridgeApiException(403, '附件需要 E2EE v2 配对');
    final data = await _requestJson('GET',
        '/api/v1/agents/${Uri.encodeComponent(session.agentId)}/sessions/${Uri.encodeComponent(session.id)}/attachments/${Uri.encodeComponent(file.id)}',
        timeout: const Duration(seconds: 90));
    return base64Decode(data['data'] as String);
  }

  Future<BridgeSessionSummary?> sendMessage(
    String agentId,
    String sessionId,
    String text, {
    String mode = 'queue',
    List<PickedChatFile> files = const [],
    bool confirmDesktopSettings = false,
    void Function()? onQueued,
  }) async {
    if (confirmDesktopSettings && (!hasE2ee || agentId != 'codex')) {
      throw const BridgeApiException(403, '原对话排队确认需要 Codex 和加密连接');
    }
    final generation = _generation;
    if (files.isNotEmpty) await requireAttachments(agentId);
    if (!identical(generation, _generation)) throw StateError('主机已切换，未发送');
    final route = files.isEmpty ? 'messages' : 'attachments';
    final res = await _requestJson(
      'POST',
      '/api/v1/agents/${Uri.encodeComponent(agentId)}/sessions/${Uri.encodeComponent(sessionId)}/$route',
      body: {
        'text': text,
        if (files.isEmpty) 'mode': mode,
        if (files.isNotEmpty) 'files': files.map((file) => file.encode()).toList(),
        if (confirmDesktopSettings) 'confirmDesktopSettings': true,
      },
      timeout: Duration(seconds: files.isEmpty ? 25 : 90),
    );
    if (agentId == 'codex' && res['queued'] == true) {
      final queueId = res['queueId'];
      if (res['accepted'] != true || queueId is! String || queueId.isEmpty) {
        throw const BridgeApiException(502, '未确认排队结果，请先查看原对话，避免重复发送');
      }
      onQueued?.call();
      return null;
    }
    if (files.isNotEmpty) {
      if (res['ok'] != true && res['accepted'] != true) {
        throw const BridgeApiException(502, '附件发送结果不明，请先查看原对话');
      }
      return null;
    }
    final cont = res['session'];
    if (cont is Map<String, dynamic>) {
      return BridgeSessionSummary.fromJson(cont);
    }
    return null;
  }

  Future<void> answerAntigravityQuestion(
    String sessionId,
    String callId,
    List<Map<String, dynamic>> answers,
  ) async {
    if (!callId.startsWith('ask:')) {
      throw StateError('请更新电脑端 Hub 并重新打开对话后再答题');
    }
    final res = await _requestJson(
      'POST',
      '/api/v1/agents/antigravity/sessions/${Uri.encodeComponent(sessionId)}/messages',
      body: {
        'questionAnswer': {'callId': callId, 'answers': answers},
      },
    );
    if (res['answered'] != true || res['callId'] != callId) {
      throw StateError('反重力未确认本次回答，请刷新原对话核对');
    }
  }

  Future<void> cancelSession(String agentId, String sessionId) async {
    await _requestJson(
      'POST',
      '/api/v1/agents/${Uri.encodeComponent(agentId)}/sessions/${Uri.encodeComponent(sessionId)}/cancel',
    );
  }

  Future<void> respondApproval(String agentId, String requestId, bool allow) async {
    await _requestJson(
      'POST',
      '/api/v1/agents/${Uri.encodeComponent(agentId)}/approvals/${Uri.encodeComponent(requestId)}',
      body: {'decision': allow ? 'allow' : 'reject'},
    );
  }

  PairedHostConfig _requireConfig() {
    final cfg = _config;
    if (cfg == null) throw StateError('未连接到主机');
    return cfg;
  }

  Future<Map<String, dynamic>> _requestJson(
    String method,
    String path, {
    Map<String, dynamic>? body,
    Duration timeout = const Duration(seconds: 25),
    DirectRpc? probe,
  }) async {
    final cfg = _requireConfig();
    final link = _direct;
    final generation = _generation;
    if (probe != null && !identical(link, probe)) throw StateError('连接已更新');
    final kid = _currentE2eeKeyId;
    final master = _currentMasterKey;
    if (kid != null && master != null) {
      final reqNonce = E2eeV2.randomNonceHex();
      final clientKp = await E2eeV2.generateEphemeralX25519();
      final clientEpk = await E2eeV2.extractPublicKeyB64(clientKp);
      final kReq = await E2eeV2.deriveRpcReqKey(master);
      final inner = jsonEncode({
        'method': method,
        'path': path,
        'body': ?body,
        'ts': DateTime.now().millisecondsSinceEpoch,
        'nonce': reqNonce,
      });
      final cipher = await E2eeV2.aeadSeal(
        kReq,
        utf8.encode('ab2:rpc:req:$kid:$clientEpk'),
        utf8.encode(inner),
      );
      if (generation != _generation) throw StateError('主机已切换');
      final direct = link != null && identical(_direct, link) &&
              (probe != null || DirectRpc.supports(method, path))
          ? await link.trySend(clientEpk, cipher, timeout, checking: probe != null)
          : null;
      if (probe != null && direct == null) throw StateError('直连未就绪');
      if (generation != _generation) throw StateError('主机已切换');
      final res = direct ?? await _http
          .post(
            Uri.parse('${cfg.activeEndpoint}/api/v1/e2ee/rpc'),
            headers: {
              ..._tunnelHeaders,
              'x-ab-key-id': kid,
              'x-ab-epk': clientEpk,
              'content-type': 'text/plain; charset=utf-8',
            },
            body: cipher,
          )
          .timeout(timeout);
      if (res.statusCode < 200 || res.statusCode >= 300) {
        String msg = res.body;
        try {
          final decoded = jsonDecode(res.body);
          if (decoded is Map && decoded['error'] != null) {
            msg = decoded['error'].toString();
          }
        } catch (_) {}
        throw BridgeApiException(res.statusCode, msg);
      }
      final serverEpk = res.headers['x-ab-epk']?.trim() ?? '';
      if (serverEpk.isEmpty) {
        throw const BridgeApiException(502, 'E2EE v2 响应缺少临时公钥');
      }
      final dh = await E2eeV2.computeX25519Shared(clientKp, serverEpk);
      if (dh == null) {
        throw const BridgeApiException(502, 'E2EE v2 临时密钥协商失败');
      }
      final kResp = await E2eeV2.deriveRpcRespKey(dh, master, reqNonce);
      final plainBytes = await E2eeV2.aeadOpen(
        kResp,
        utf8.encode('ab2:rpc:resp:$kid:$reqNonce:$serverEpk'),
        res.body,
      );
      if (plainBytes == null) {
        if (direct != null) link?.close();
        throw const BridgeApiException(502, 'E2EE v2 响应解密或完整性校验失败');
      }
      final envelope = jsonDecode(utf8.decode(plainBytes)) as Map<String, dynamic>;
      if (direct != null && probe == null) link?.verified();
      final innerStatus = (envelope['status'] as num?)?.toInt() ?? 500;
      final innerBody = envelope['body'];
      if (innerStatus < 200 || innerStatus >= 300) {
        final errMsg = (innerBody is Map && innerBody['error'] != null)
            ? innerBody['error'].toString()
            : innerBody.toString();
        throw BridgeApiException(innerStatus, errMsg);
      }
      return innerBody is Map<String, dynamic> ? innerBody : <String, dynamic>{};
    }

    final uri = Uri.parse('${cfg.activeEndpoint}$path');
    final headers = <String, String>{
      ..._tunnelHeaders,
      'authorization': 'Bearer ${cfg.token}',
      if (body != null) 'content-type': 'application/json',
    };
    late http.Response res;
    switch (method) {
      case 'GET':
        res = await _http.get(uri, headers: headers).timeout(timeout);
      case 'POST':
        res = await _http
            .post(uri, headers: headers, body: body == null ? null : jsonEncode(body))
            .timeout(timeout);
      case 'PATCH':
        res = await _http
            .patch(uri, headers: headers, body: body == null ? null : jsonEncode(body))
            .timeout(timeout);
      case 'DELETE':
        res = await _http.delete(uri, headers: headers).timeout(timeout);
      default:
        throw UnsupportedError('Unsupported method $method');
    }

    if (res.statusCode < 200 || res.statusCode >= 300) {
      String msg = res.body;
      try {
        final decoded = jsonDecode(res.body);
        if (decoded is Map && decoded['error'] != null) {
          msg = decoded['error'].toString();
        }
      } catch (_) {}
      throw BridgeApiException(res.statusCode, msg);
    }
    if (res.body.isEmpty) return <String, dynamic>{};
    final decoded = jsonDecode(res.body);
    return decoded is Map<String, dynamic> ? decoded : <String, dynamic>{};
  }
}
