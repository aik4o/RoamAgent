import 'dart:convert';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:agent_bridge_android/models/bridge_models.dart';
import 'package:agent_bridge_android/services/bridge_controller.dart';

void main() {
  test('QrPairingPayload parses agentbridge://pair?d=... URI correctly', () {
    final jsonMap = {
      'v': 1,
      'hostName': 'DESKTOP-TEST',
      'endpoints': ['http://192.168.1.50:19527'],
      'pairToken': 'secret-token-123',
    };
    final encoded = base64Url.encode(utf8.encode(jsonEncode(jsonMap))).replaceAll('=', '');
    final parsed = QrPairingPayload.parse('agentbridge://pair?d=$encoded');

    expect(parsed.version, 1);
    expect(parsed.hostName, 'DESKTOP-TEST');
    expect(parsed.endpoints, ['http://192.168.1.50:19527']);
    expect(parsed.pairToken, 'secret-token-123');
  });

  test('MessagesPage decodes paginated messages and truncated tool outputs', () {
    final page = MessagesPage.fromJson({
      'sessionId': 'sess-1',
      'cursor': 10,
      'hasMore': true,
      'nextBeforeSeq': 5,
      'messages': [
        {
          'seq': 6,
          'time': 1000,
          'role': 'tool',
          'blocks': [
            {
              'type': 'tool_result',
              'callId': 'c1',
              'name': 'read_file',
              'isError': false,
              'outputPreview': 'abc...',
              'outputTruncated': true,
              'totalChars': 5000,
            },
          ],
        },
      ],
    });

    expect(page.hasMore, isTrue);
    expect(page.nextBeforeSeq, 5);
    expect(page.messages.length, 1);
    expect(page.messages.first.blocks.first.truncated, isTrue);
    expect(page.messages.first.blocks.first.totalChars, 5000);
  });

  test('BridgeController preserves saved hosts when disconnecting so 1-tap restore works', () async {
    SharedPreferences.setMockInitialValues({
      'agent_bridge_paired_host_v1': jsonEncode({
        'hostName': 'DESKTOP-HOST',
        'activeEndpoint': 'http://127.0.0.1:19527',
        'endpoints': ['http://127.0.0.1:19527', 'http://100.64.0.2:19527'],
        'token': 'persisted-token-abc',
      }),
    });

    final controller = BridgeController();
    // Load legacy v1 host -> migrated to v2 list (skip real network in unit test)
    await controller.restoreSavedHost(autoConnect: false);
    expect(controller.savedHosts.length, 1);
    expect(controller.savedHosts.first.hostName, 'DESKTOP-HOST');

    // Disconnect without forgetting -> host remains persisted for 1-tap reconnect
    await controller.disconnect(forgetHost: false);
    expect(controller.hostConfig, isNull);
    expect(controller.savedHosts.length, 1);
    expect(controller.savedHosts.first.token, 'persisted-token-abc');
    controller.dispose();
  });
}
