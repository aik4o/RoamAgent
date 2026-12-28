import 'dart:async';
import 'dart:io';

import 'package:agent_bridge_android/models/bridge_models.dart';
import 'package:agent_bridge_android/services/bridge_client.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('a fallback probe and E2EE upgrade share one live transport', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final ports = <int>[];
    final peer = Completer<WebSocket>();
    server.listen((request) async {
      ports.add(request.connectionInfo!.remotePort);
      if (request.uri.path == '/api/v1/health') {
        request.response.write('{"ok":true}');
        await request.response.close();
        return;
      }
      expect(request.uri.path, '/ws/v1/stream');
      expect(request.uri.queryParameters['e2ee'], '2');
      expect(request.uri.queryParameters['snapshot'], 'zlib');
      expect(request.uri.queryParameters.containsKey('token'), isFalse);
      peer.complete(await WebSocketTransformer.upgrade(request));
    });
    final client = BridgeClient();
    final host = PairedHostConfig(
      id: 'pc',
      hostName: 'pc',
      activeEndpoint: 'http://127.0.0.1:${server.port}',
      endpoints: const [],
      token: 'test',
    );
    // Keep the fixture isolated from discovery and the machine's forwarded USB port.
    final route = await client.resolveReachableEndpoint(host);
    client.setConfig(route.copyWith(relaySecret: 'paired'));
    final (socket, state) = await client.connectWebSocket();
    await socket.ready;
    final remote = await peer.future;
    addTearDown(() async {
      await remote.close();
      await BridgeClient.closeSocket(socket);
    });
    expect(state?.isReady, isFalse);
    expect(ports, hasLength(2));
    expect(ports.last, ports.first);
  });
}
