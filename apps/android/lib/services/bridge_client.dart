import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';
import 'package:http/http.dart' as http;
import 'package:web_socket_channel/web_socket_channel.dart';
import '../models/bridge_models.dart';

class BridgeApiException implements Exception {
  final int statusCode;
  final String message;

  const BridgeApiException(this.statusCode, this.message);

  @override
  String toString() => 'HTTP $statusCode: $message';
}

class BridgeClient {
  final http.Client _http;
  PairedHostConfig? _config;

  BridgeClient({http.Client? httpClient}) : _http = httpClient ?? http.Client();

  PairedHostConfig? get config => _config;

  void setConfig(PairedHostConfig? config) {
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
        final uri = Uri.parse('$clean/api/v1/pair');
        final res = await _http
            .post(
              uri,
              headers: {'content-type': 'application/json'},
              body: jsonEncode({
                'pairToken': payload.pairToken,
                'deviceName': deviceName,
              }),
            )
            .timeout(const Duration(seconds: 4));

        if (res.statusCode == 200) {
          final data = jsonDecode(res.body) as Map<String, dynamic>;
          final remoteEndpoints = (data['endpoints'] as List? ?? payload.endpoints)
              .map((e) => e.toString())
              .toList();
          // Preserve the working endpoint (e.g. USB adb reverse 127.0.0.1) alongside remote LAN/Tailscale endpoints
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
            lastConnectedAt: DateTime.now().millisecondsSinceEpoch,
          );
          _config = cfg;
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

  /// Probe all saved endpoints in parallel so the fastest reachable one (USB / Wi-Fi / Tailscale)
  /// wins immediately instead of blocking sequentially on dead virtual interfaces.
  Future<PairedHostConfig> resolveReachableEndpoint(PairedHostConfig cfg) async {
    final seen = <String>{};
    final candidates = <String>[];
    for (final raw in [cfg.activeEndpoint, ...cfg.endpoints]) {
      final clean = raw.replaceAll(RegExp(r'/+$'), '');
      if (clean.isNotEmpty && seen.add(clean)) {
        candidates.add(clean);
      }
    }
    if (candidates.isEmpty) {
      throw Exception('没有可用的主机地址');
    }

    final winner = Completer<String?>();
    var remaining = candidates.length;

    for (final ep in candidates) {
      () async {
        try {
          final res = await _http
              .get(Uri.parse('$ep/api/v1/health'))
              .timeout(const Duration(milliseconds: 2500));
          if (res.statusCode == 200 && !winner.isCompleted) {
            winner.complete(ep);
            return;
          }
        } catch (_) {
          // Ignore unreachable endpoint
        } finally {
          remaining -= 1;
          if (remaining == 0 && !winner.isCompleted) {
            winner.complete(null);
          }
        }
      }();
    }

    final reachable = await winner.future;
    if (reachable == null) {
      throw Exception('无法连接到主机 ${cfg.hostName}（请检查 USB 通道、同一 Wi-Fi 或 Tailscale）');
    }

    final next = cfg.copyWith(
      activeEndpoint: reachable,
      lastConnectedAt: DateTime.now().millisecondsSinceEpoch,
    );
    _config = next;
    return next;
  }

  WebSocketChannel connectWebSocket() {
    final cfg = _requireConfig();
    final base = Uri.parse(cfg.activeEndpoint);
    final wsScheme = base.scheme == 'https' ? 'wss' : 'ws';
    final wsUri = base.replace(
      scheme: wsScheme,
      path: '/ws/v1/stream',
      queryParameters: {'token': cfg.token},
    );
    return WebSocketChannel.connect(wsUri);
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

  Future<String> launchHostAgent(String agentId) async {
    final data = await _requestJson(
      'POST',
      '/api/v1/host/agents/${Uri.encodeComponent(agentId)}/launch',
      body: const {},
    );
    return (data['message'] ?? '正在启动...').toString();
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
    final cfg = _requireConfig();
    final uri = Uri.parse('${cfg.activeEndpoint}/api/v1/voice/transcribe');
    final timeout = mode == 'partial' ? const Duration(seconds: 12) : const Duration(seconds: 65);
    final res = await _http
        .post(
          uri,
          headers: {
            'authorization': 'Bearer ${cfg.token}',
            'content-type': 'application/json',
          },
          body: jsonEncode({
            'audioBase64': base64Encode(wavBytes),
            'mode': mode,
            'draftText': draftText ?? '',
            'language': language,
            'projectTitle': projectTitle ?? '',
            'agentName': agentName ?? '',
            'recentContext': recentContext ?? '',
            'vocabHints': vocabHints,
          }),
        )
        .timeout(timeout);
    if (res.statusCode < 200 || res.statusCode >= 300) {
      String msg = res.body;
      try {
        final err = jsonDecode(res.body);
        if (err is Map && err['error'] != null) {
          msg = err['error'].toString();
        }
      } catch (_) {}
      throw BridgeApiException(res.statusCode, msg);
    }
    return jsonDecode(res.body) as Map<String, dynamic>;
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

  Future<void> sendMessage(
    String agentId,
    String sessionId,
    String text, {
    String mode = 'queue',
  }) async {
    await _requestJson(
      'POST',
      '/api/v1/agents/${Uri.encodeComponent(agentId)}/sessions/${Uri.encodeComponent(sessionId)}/messages',
      body: {'text': text, 'mode': mode},
    );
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
  }) async {
    final cfg = _requireConfig();
    final uri = Uri.parse('${cfg.activeEndpoint}$path');
    final headers = <String, String>{
      'authorization': 'Bearer ${cfg.token}',
      if (body != null) 'content-type': 'application/json',
    };
    late http.Response res;
    switch (method) {
      case 'GET':
        res = await _http.get(uri, headers: headers).timeout(const Duration(seconds: 15));
      case 'POST':
        res = await _http
            .post(uri, headers: headers, body: body == null ? null : jsonEncode(body))
            .timeout(const Duration(seconds: 15));
      case 'PATCH':
        res = await _http
            .patch(uri, headers: headers, body: body == null ? null : jsonEncode(body))
            .timeout(const Duration(seconds: 15));
      case 'DELETE':
        res = await _http.delete(uri, headers: headers).timeout(const Duration(seconds: 15));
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
