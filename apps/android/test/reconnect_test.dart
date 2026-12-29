import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:agent_bridge_android/models/bridge_models.dart';
import 'package:agent_bridge_android/services/bridge_client.dart';
import 'package:agent_bridge_android/services/bridge_controller.dart';
import 'package:agent_bridge_android/services/conversation_alerts.dart';
import 'package:agent_bridge_android/services/e2ee_v2.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

const _host = PairedHostConfig(
  id: 'pc',
  hostName: 'pc',
  token: 'test',
  activeEndpoint: 'https://primary.test',
  endpoints: ['https://primary.test', 'https://lan.test'],
);

class _Sink implements WebSocketSink {
  final sent = <dynamic>[];
  final closed = Completer<void>();
  bool hang = false;

  @override
  void add(dynamic data) => sent.add(data);

  @override
  Future<void> close([int? code, String? reason]) {
    if (!hang && !closed.isCompleted) closed.complete();
    return closed.future;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Channel implements WebSocketChannel {
  _Channel({Future<void>? ready}) : ready = ready ?? Future.value();

  final input = StreamController<dynamic>();
  @override
  final _Sink sink = _Sink();
  @override
  Stream<dynamic> get stream => input.stream;
  @override
  final Future<void> ready;
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Handshake implements E2eeWsClientState {
  @override
  Future<bool> completeServerHandshake(String rawFrame) async => rawFrame == 'verified';

  @override
  Future<String?> openIncoming(String rawFrame) async {
    if (rawFrame == 'encrypted-list') {
      return '{"type":"snapshot","snapshot":{"sessions":[{"id":"one","agentId":"codex"}]}}';
    }
    if (rawFrame == 'encrypted-zlib') {
      return jsonEncode({
        'type': 'snapshot',
        'snapshotZlib': base64Encode(zlib.encode(utf8.encode(jsonEncode({
          'features': ['attachments'],
          'sessions': [
            for (var i = 0; i < 315; i++) {'id': '$i', 'agentId': 'codex', 'title': '对话 $i'},
          ],
        })))),
      });
    }
    return null;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Client extends BridgeClient {
  _Client({Future<http.Response> Function(http.Request)? probe})
      : super(httpClient: MockClient(probe ?? (_) async => http.Response('{"ok":true}', 200)));

  final sockets = <_Channel>[];
  final attempts = <String>[];
  bool rejectFirst = false;
  Future<void>? firstReady;
  int discoveries = 0;

  @override
  Future<List<String>> discoverEndpointsFromRelay(String relaySecret) async {
    discoveries++;
    return _host.endpoints;
  }
  Future<Map<String, dynamic>> Function()? snapshot;

  @override
  Future<(WebSocketChannel, E2eeWsClientState?)> connectWebSocket() async {
    attempts.add(config!.activeEndpoint);
    if (rejectFirst && attempts.length == 1) throw StateError('upgrade failed');
    final ch = _Channel(ready: attempts.length == 1 ? firstReady : null);
    sockets.add(ch);
    return (ch, hasE2ee ? _Handshake() : null);
  }

  @override
  Future<Map<String, dynamic>> fetchSnapshot() async => snapshot == null ? {} : await snapshot!();

  @override
  Future<List<HostAgentInfo>> fetchHostAgents() async => [];
}

void main() {
  testWidgets('a rotated tunnel can win before the old TLS timeout and late upgrades close', (tester) async {
    final gate = Completer<void>();
    final client = _Client()..firstReady = gate.future;
    final config = _host.copyWith(
      activeEndpoint: 'https://old.trycloudflare.com', endpoints: [], relaySecret: 'test',
    );
    client.setConfig(config);
    var upgrades = 0;
    PairedHostConfig? result;
    final attempt = client.resolveReachableEndpoint(config, onUpgrade: (_) => upgrades++)
        .then((v) => result = v);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 350));
    expect(client.discoveries, 0);
    await tester.pump(const Duration(milliseconds: 350));
    expect(result?.activeEndpoint, _host.activeEndpoint);
    expect(client.discoveries, 1);
    gate.complete();
    await tester.pump();
    await attempt;
    expect(client.sockets.single.sink.closed.isCompleted, isTrue);
    expect(upgrades, 0);
  });

  testWidgets('fast saved tunnel uses no discovery, even after the head start expires', (tester) async {
    final client = _Client();
    final config = _host.copyWith(
      activeEndpoint: 'https://ok.trycloudflare.com', endpoints: [], relaySecret: 'test',
    );
    client.setConfig(config);
    expect((await client.resolveReachableEndpoint(config)).activeEndpoint, config.activeEndpoint);
    await tester.pump(const Duration(seconds: 1));
    expect(client.discoveries, 0);
  });

  testWidgets('failed fresh probes do not strand the USB fallback after the saved timeout', (tester) async {
    final gate = Completer<void>();
    final client = _Client(probe: (r) async => r.url.host == '127.0.0.1'
        ? http.Response('{"ok":true}', 200) : http.Response('', 503))
      ..firstReady = gate.future;
    final config = _host.copyWith(
      activeEndpoint: 'https://old.trycloudflare.com', endpoints: [], relaySecret: 'test',
    );
    client.setConfig(config);
    PairedHostConfig? result;
    final attempt = client.resolveReachableEndpoint(config, onUpgrade: (_) => fail('late upgrade'))
        .then((v) => result = v);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 650));
    expect(client.discoveries, 1);
    expect(result, isNull);
    await tester.pump(const Duration(seconds: 7));
    expect(result?.activeEndpoint, 'http://127.0.0.1:19528');
    gate.complete();
    await attempt;
    expect(client.sockets.single.sink.closed.isCompleted, isTrue);
  });

  setUp(() => SharedPreferences.setMockInitialValues({}));

  testWidgets('a burst of deltas only repaints the live bubble and finish is immediate', (tester) async {
    final api = _Client();
    final c = BridgeController(client: api);
    await c.connectToSavedHost(_host);
    final input = api.sockets.single.input;
    void frame(String type, [int? index]) => input.add(jsonEncode({
      'type': 'message.stream_$type', 'agentId': 'codex', 'sessionId': 'one', 'attemptId': 'a',
      if (index != null) ...{'channel': index.isEven ? 'text' : 'reasoning', 'delta': '$index '},
    }));
    frame('start');
    await tester.pump();
    final buffer = c.activeStreamFor('one')!;
    var global = 0, local = 0;
    c.addListener(() => global++);
    buffer.addListener(() => local++);
    for (var i = 0; i < 100; i++) {
      frame('delta', i);
    }
    await tester.pump();
    expect(global, 0);
    expect(local, 1);
    await tester.pump(const Duration(milliseconds: 50));
    expect(local, 2);
    expect(buffer.text.toString(), [for (var i = 0; i < 100; i += 2) '$i '].join());
    expect(buffer.reasoning.toString(), [for (var i = 1; i < 100; i += 2) '$i '].join());
    frame('delta', 100);
    frame('end');
    await tester.pump();
    expect(c.activeStreamFor('one'), isNull);
    expect(global, 1);
    await tester.pump(const Duration(milliseconds: 60));
    expect(local, 2);
    c.dispose();
  });

  testWidgets('live events notify once and resolve the correct paired host and agent', (tester) async {
    final api = _Client();
    final c = BridgeController(client: api);
    final notices = <(AlertTarget, AlertKind)>[];
    c.alerts.onAlert = (t, k) => notices.add((t, k));
    await c.connectToSavedHost(_host);
    final input = api.sockets.single.input;
    const rows = [
      {'agentId': 'antigravity', 'id': 'a'},
      {'agentId': 'codex', 'id': 'a', 'running': true},
    ];
    input.add(jsonEncode({'type': 'snapshot', 'snapshot': {'sessions': rows}}));
    input.add('{"type":"session.status","agentId":"codex","sessionId":"a","running":false}');
    input.add('{"type":"session.upsert","session":{"agentId":"codex","id":"a","running":false}}');
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    expect(notices.single.$2, AlertKind.completed);
    final target = notices.single.$1;
    expect(target, (host: 'pc', agent: 'codex', session: 'a', parent: null));
    expect(c.sessions, hasLength(2));
    input.add('{"type":"session.question","agentId":"codex","sessionId":"a","callId":"q"}');
    input.add('{"type":"session.error","agentId":"codex","sessionId":"a","turnId":"t","message":"model_not_found private"}');
    input.add('{"type":"session.status","agentId":"codex","sessionId":"a","turnId":"t","running":false,"interrupted":true}');
    await tester.pump();
    expect(notices.map((e) => e.$2), [AlertKind.completed, AlertKind.question, AlertKind.interrupted]);
    final failed = c.sessions.singleWhere((s) => s.agentId == 'codex');
    expect(c.turnError(failed), contains('切换模型'));
    expect(c.turnError(failed), isNot(contains('private')));
    expect(c.turnError(c.sessions.singleWhere((s) => s.agentId == 'antigravity')), isNull);
    expect(c.lastError, isNull);
    input.add('{"type":"session.status","agentId":"codex","sessionId":"a","running":true}');
    await tester.pump();
    expect(c.turnError(failed), isNull);
    await c.connectToSavedHost(const PairedHostConfig(
      id: 'other', hostName: 'other', activeEndpoint: 'https://other.test', endpoints: [], token: 'test'));
    api.snapshot = () async => {'sessions': rows};
    expect((await c.resolveAlert(target))?.agentId, 'codex');
    expect(c.hostConfig?.id, 'pc');
    api.snapshot = () async => {'sessions': [rows.first]};
    expect(await c.resolveAlert(target), isNull);
    await c.removeSavedHost('pc');
    expect(await c.resolveAlert(target), isNull);
    c.dispose();
  });

  testWidgets('verified compressed snapshot populates the entire live list', (tester) async {
    final api = _Client();
    final c = BridgeController(client: api);
    final pending = c.connectToSavedHost(_host.copyWith(relaySecret: 'test', endpoints: []));
    await tester.pump();
    api.sockets.single.input
      ..add('verified')
      ..add('encrypted-zlib');
    await pending;
    await tester.pump();
    expect(c.sessions, hasLength(315));
    expect(c.sessions.last.title, '对话 314');
    expect(api.supports('attachments'), isTrue);
    await tester.pump(const Duration(seconds: 5));
    expect(c.sessions, hasLength(315));
    c.dispose();
  });

  test('compressed snapshots reject plaintext, mixed payloads and oversized output', () {
    final data = base64Encode(zlib.encode(utf8.encode('{}')));
    expect(() => BridgeClient.decodeSnapshot({'snapshotZlib': data}, encrypted: false), throwsFormatException);
    expect(() => BridgeClient.decodeSnapshot({'snapshotZlib': data, 'snapshot': {}}, encrypted: true),
        throwsFormatException);
    expect(() => BridgeClient.decodeSnapshot({'snapshotZlib': 'not-zlib!'}, encrypted: true), throwsFormatException);
    final oversized = base64Encode(zlib.encode(utf8.encode('{"title":"${'a' * (8 * 1024 * 1024)}"}')));
    expect(() => BridgeClient.decodeSnapshot({'snapshotZlib': oversized}, encrypted: true), throwsFormatException);
  });

  testWidgets('cold restore leaves saved hosts alone and waits for a live list', (tester) async {
    const key = 'agent_bridge_saved_hosts_v2';
    final host = _host.copyWith(relaySecret: 'test', endpoints: []);
    final saved = ' ${jsonEncode([host.toJson()])} ';
    SharedPreferences.setMockInitialValues({key: saved});
    final prefs = await SharedPreferences.getInstance();
    final api = _Client();
    final c = BridgeController(client: api);
    await c.restoreSavedHost(autoConnect: false);
    expect(prefs.getString(key), saved);
    final pending = c.restoreSavedHost();
    await tester.pump();
    api.sockets.single.input.add('verified');
    await pending;
    expect(c.sessions, isEmpty);
    api.sockets.single.input.add('encrypted-list');
    await tester.pump();
    expect(c.sessions.single.id, 'one');
    expect(prefs.getKeys(), {key, 'agent_bridge_last_host_id_v2'});
    expect(jsonDecode(prefs.getString(key)!), [c.hostConfig!.toJson()]);
    c.dispose();
  });

  testWidgets('saved E2EE route loads the list over one verified socket without a health request', (tester) async {
    final probes = <String>[];
    final api = _Client(probe: (req) async {
      probes.add(req.url.host);
      return http.Response('{"ok":true}', 200);
    });
    final c = BridgeController(client: api);
    final pending = c.connectToSavedHost(_host.copyWith(relaySecret: 'test', endpoints: []));
    await tester.pump();
    expect(probes, isEmpty);
    expect(api.attempts, [_host.activeEndpoint]);
    expect(c.isWsConnected, isFalse);
    final resumed = c.onAppResumed();
    api.sockets.single.input
      ..add('verified')
      ..add('encrypted-list');
    await Future.wait([pending, resumed]);
    await tester.pump();
    expect(api.sockets, hasLength(1));
    expect(c.isWsConnected, isTrue);
    expect(c.sessions.single.id, 'one');
    c.dispose();
  });

  testWidgets('a faster LAN probe wins while the previous encrypted route is still opening', (tester) async {
    final gate = Completer<void>();
    final probes = <String>[];
    final api = _Client(probe: (req) async {
      probes.add(req.url.host);
      return http.Response('{"ok":true}', 200);
    })..firstReady = gate.future;
    final c = BridgeController(client: api);
    final pending = c.connectToSavedHost(_host.copyWith(relaySecret: 'test'));
    await tester.pump();
    expect(probes, ['lan.test']);
    expect(api.attempts, _host.endpoints);
    api.sockets.last.input.add('verified');
    await pending;
    gate.complete();
    await tester.pump();
    expect(api.sockets.first.sink.closed.isCompleted, isTrue);
    expect(api.sockets.first.input.hasListener, isFalse);
    expect(c.hostConfig?.activeEndpoint, _host.endpoints.last);
    expect(c.isWsConnected, isTrue);
    c.dispose();
  });

  testWidgets('an upgrade failure falls back in the same attempt without waiting for retry', (tester) async {
    final api = _Client()..rejectFirst = true;
    final c = BridgeController(client: api);
    final pending = c.connectToSavedHost(_host.copyWith(relaySecret: 'test'));
    await tester.pump();
    expect(api.attempts, _host.endpoints);
    api.sockets.single.input.add('verified');
    await pending;
    expect(c.isWsConnected, isTrue);
    c.dispose();
  });

  testWidgets('a cancelled direct upgrade cannot attach a socket after disconnect', (tester) async {
    final gate = Completer<void>();
    final api = _Client()..firstReady = gate.future;
    final c = BridgeController(client: api);
    final pending = c.connectToSavedHost(_host.copyWith(relaySecret: 'test', endpoints: []));
    await tester.pump();
    await c.disconnect();
    gate.complete();
    await pending;
    expect(api.sockets.single.sink.closed.isCompleted, isTrue);
    expect(api.config, isNull);
    expect(c.status, ConnectionStatus.disconnected);
    c.dispose();
  });

  testWidgets('a stalled direct upgrade times out before encrypted USB fallback', (tester) async {
    final gate = Completer<void>();
    final api = _Client(probe: (req) async {
      if (req.url.host == '127.0.0.1') return http.Response('{"ok":true}', 200);
      return http.Response('', 503);
    })..firstReady = gate.future;
    final c = BridgeController(client: api);
    final pending = c.connectToSavedHost(_host.copyWith(relaySecret: 'test'));
    await tester.pump();
    expect(api.attempts, [_host.activeEndpoint]);
    await tester.pump(const Duration(milliseconds: 7500));
    expect(api.attempts, [_host.activeEndpoint, 'http://127.0.0.1:19528']);
    expect(api.sockets.first.sink.closed.isCompleted, isTrue);
    expect(c.isWsConnected, isFalse);
    api.sockets.last.input.add('verified');
    await pending;
    gate.complete();
    await tester.pump();
    expect(c.isWsConnected, isTrue);
    c.dispose();
  });

  testWidgets('workspace order from one agent preserves other agents with identical IDs', (tester) async {
    final api = _Client();
    final c = BridgeController(client: api);
    await c.connectToSavedHost(_host);
    api.sockets.single.input.add('{"type":"snapshot","snapshot":{"workspaces":['
        '{"id":"same","agentId":"codex"},{"id":"same","agentId":"other"}]}}');
    await tester.pump();
    api.sockets.single.input.add('{"type":"workspace.order","agentId":"other","workspaceIds":["same"]}');
    await tester.pump();
    expect(c.workspaces.map((w) => w.agentId), unorderedEquals(['codex', 'other']));
    c.dispose();
  });

  testWidgets('resume during startup shares the same pending connection', (tester) async {
    final gate = Completer<void>();
    var probes = 0;
    final api = _Client(probe: (_) async {
      probes++;
      await gate.future;
      return http.Response('{"ok":true}', 200);
    });
    final c = BridgeController(client: api);
    final initial = c.connectToSavedHost(_host);
    await tester.pump();
    final resumed = c.onAppResumed();
    await tester.pump();
    gate.complete();
    await Future.wait([initial, resumed]);
    await tester.pump(const Duration(seconds: 4));
    expect(probes, 2);
    expect(c.isWsConnected, isTrue);
    c.dispose();
  });

  testWidgets('a responsive socket survives a failed resume snapshot', (tester) async {
    final api = _Client();
    final c = BridgeController(client: api);
    await c.connectToSavedHost(_host);
    final pending = Completer<Map<String, dynamic>>();
    api.snapshot = () => pending.future;
    final resume = c.onAppResumed();
    api.sockets.first.input.add('{"type":"pong"}');
    await tester.pump();
    pending.completeError(TimeoutException('snapshot timeout'));
    await resume;
    api.snapshot = null;
    await tester.pump(const Duration(seconds: 12));
    expect(c.isWsConnected, isTrue);
    expect(api.sockets, hasLength(1));
    c.dispose();
  });

  testWidgets('an idle broken socket cannot hold the next connection open', (tester) async {
    final api = _Client();
    final c = BridgeController(client: api);
    await c.connectToSavedHost(_host);
    final old = api.sockets.single;
    old.sink.hang = true;
    await c.onAppResumed();
    await tester.pump(const Duration(seconds: 10));
    await tester.pump(const Duration(seconds: 2));
    old.sink.closed.complete();
    await tester.pump(const Duration(seconds: 4));
    expect(c.isWsConnected, isTrue);
    expect(api.sockets, hasLength(2));
    c.dispose();
  });

  testWidgets('a healthy HTTP endpoint that fails upgrade yields to another route', (tester) async {
    final api = _Client()..rejectFirst = true;
    final c = BridgeController(client: api);
    await c.connectToSavedHost(_host);
    await tester.pump(const Duration(seconds: 1));
    await tester.pump(const Duration(seconds: 4));
    expect(api.attempts, ['https://primary.test', 'https://lan.test']);
    expect(c.isWsConnected, isTrue);
    c.dispose();
  });

  testWidgets('late discovery cannot replace a newly selected host', (tester) async {
    final gate = Completer<void>();
    final api = _Client(probe: (req) async {
      if (req.url.host != 'other.test') await gate.future;
      return http.Response('{"ok":true}', 200);
    });
    final c = BridgeController(client: api);
    final old = c.connectToSavedHost(_host);
    await tester.pump();
    await c.connectToSavedHost(const PairedHostConfig(
      id: 'other', hostName: 'other', token: 'second', activeEndpoint: 'https://other.test', endpoints: [],
    ));
    gate.complete();
    await old;
    await tester.pump(const Duration(seconds: 4));
    expect(api.config?.id, 'other');
    expect(c.hostConfig?.id, 'other');
    expect(api.attempts, ['https://other.test']);
    c.dispose();
  });

  testWidgets('a direct upgrade requires an authenticated handshake before going online', (tester) async {
    final api = _Client();
    final c = BridgeController(client: api);
    final attempt = c.connectToSavedHost(_host.copyWith(relaySecret: 'test', endpoints: []));
    await tester.pump();
    expect(c.isWsConnected, isFalse);
    final socket = api.sockets.single;
    socket.input.add('{"type":"snapshot","snapshot":{"features":["attachments"]}}');
    await attempt;
    expect(c.status, ConnectionStatus.reconnecting);
    expect(c.lastError, contains('握手'));
    expect(api.supports('attachments'), isNull);
    expect(socket.sink.sent, isEmpty);
    c.dispose();
  });

  testWidgets('one disconnect creates one retry, even when error and done both fire', (tester) async {
    final api = _Client();
    final c = BridgeController(client: api);
    await c.connectToSavedHost(_host);
    final channel = api.sockets.single;
    channel.input.addError(StateError('closed'));
    unawaited(channel.input.close());
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    expect(api.attempts, hasLength(2));
    expect(c.isWsConnected, isTrue);
    await tester.pump(const Duration(seconds: 4));
    c.dispose();
  });

  testWidgets('a snapshot from the previous connection never overwrites the active host', (tester) async {
    final api = _Client();
    final c = BridgeController(client: api);
    await c.connectToSavedHost(_host);
    final response = Completer<Map<String, dynamic>>();
    api.snapshot = () => response.future;
    final refresh = c.onAppResumed();
    await c.connectToSavedHost(const PairedHostConfig(
      id: 'second', hostName: 'second', token: 'second', activeEndpoint: 'https://other.test', endpoints: [],
    ));
    response.complete({'features':['wrong-host']});
    await refresh;
    expect(api.supports('wrong-host'), isNull);
    c.dispose();
  });

  test('a previously wireless E2EE pairing can use a forwarded dedicated USB port', () async {
    final requests = <String>[];
    final api = _Client(probe: (req) async {
      requests.add(req.url.authority);
      if (req.url.host == '127.0.0.1') return http.Response('{"ok":true}', 200);
      throw const HandshakeException('reset');
    });
    final route = await api.resolveReachableEndpoint(_host.copyWith(relaySecret:'test'));
    expect(route.activeEndpoint, 'http://127.0.0.1:19528');
    expect(route.endpoints, _host.endpoints);
    expect(requests.last, '127.0.0.1:19528');
    requests.clear();
    await expectLater(api.resolveReachableEndpoint(_host), throwsA(isA<BridgeApiException>()));
    expect(requests, isNot(contains('127.0.0.1:19528')));
  });

  testWidgets('TLS reset is distinguished from an offline host without leaking URLs', (tester) async {
    final api = _Client(probe: (req) async => throw HandshakeException('reset ${req.url}'));
    final c = BridgeController(client: api);
    await c.connectToSavedHost(_host);
    expect(c.lastError, contains('HTTPS'));
    expect(c.lastError, isNot(contains('.test')));
    expect(api.sockets, isEmpty);
    c.dispose();
  });

  testWidgets('a failed direct TLS upgrade closes the socket and hides the signed URL', (tester) async {
    final gate = Completer<void>();
    final api = _Client(probe: (_) async => http.Response('', 503))..firstReady = gate.future;
    final c = BridgeController(client: api);
    final pending = c.connectToSavedHost(_host.copyWith(relaySecret: 'test'));
    await tester.pump();
    gate.completeError(WebSocketChannelException.from(const HandshakeException('reset wss://primary.test')));
    await pending;
    expect(api.sockets.single.sink.closed.isCompleted, isTrue);
    expect(c.lastError, contains('HTTPS'));
    expect(c.lastError, isNot(contains('.test')));
    expect(c.isWsConnected, isFalse);
    c.dispose();
  });
}
