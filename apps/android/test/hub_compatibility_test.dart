import 'package:flutter_test/flutter_test.dart';
import 'package:agent_bridge_android/services/bridge_client.dart';
import 'package:agent_bridge_android/models/bridge_models.dart';

void main() {
  const host = PairedHostConfig(
    id: 'one',
    hostName: 'one',
    activeEndpoint: 'http://127.0.0.1',
    endpoints: [],
    token: 'test',
    relaySecret: 'test',
  );
  test(
    'capabilities follow the host and are independent of release numbers',
    () async {
      final client = BridgeClient()..setConfig(host);
      client.acceptSnapshot({
        'hubVersion': '0.1.190',
        'features': ['attachments', 'new-field'],
      });
      expect(client.hubVersion, '0.1.190');
      await client.requireAttachments('codex');
      expect(client.supports('session-options'), false);
      await expectLater(
        client.sessionOptions('codex', null),
        throwsA(isA<BridgeApiException>()),
      );
      client.setConfig(host.copyWith(token: 'other-host'));
      expect(client.hubVersion, isNull);
      expect(client.supports('attachments'), isNull);
      client.acceptSnapshot({
        'features': ['session-options'],
      });
      await expectLater(
        client.requireAttachments('codex'),
        throwsA(isA<BridgeApiException>()),
      );
      client.acceptSnapshot({'agents': []});
      expect(client.supports('session-options'), isNull);
      expect(client.hasE2ee, isTrue);
    },
  );

  test(
    'capability advertisement never authorizes a plaintext attachment',
    () async {
      final client = BridgeClient()..setConfig(host.copyWith(relaySecret: ''));
      client.acceptSnapshot({
        'features': ['attachments'],
      });
      await expectLater(
        client.requireAttachments('codex'),
        throwsA(
          isA<BridgeApiException>().having((e) => e.statusCode, 'code', 403),
        ),
      );
    },
  );
}
