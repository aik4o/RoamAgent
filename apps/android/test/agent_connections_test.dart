import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:agent_bridge_android/models/bridge_models.dart';
import 'package:agent_bridge_android/screens/agent_connection_tile.dart';
import 'package:agent_bridge_android/services/bridge_client.dart';

void main() {
  final dsh = HostAgentInfo.fromJson({
    'id': 'deepseek-harness',
    'displayName': 'DeepSeek Harness',
    'installed': true,
    'launchable': true,
    'connectionMode': 'off',
    'connectionModes': ['desktop', 'cli', 'off'],
  });
  test('legacy hubs keep launch support and disabled agents stay offline', () {
    final old = HostAgentInfo.fromJson({
      'id': 'codex',
      'installed': true,
      'launchable': true,
    });
    expect(old.connectionMode, isNull);
    expect(old.canLaunch, isTrue);
    expect(dsh.canLaunch, isFalse);
    expect(dsh.connectionModes, isNot(contains('both')));
  });
  test('changing a connection requires E2EE', () async {
    await expectLater(
      BridgeClient().setAgentConnection(dsh, 'cli'),
      throwsA(isA<BridgeApiException>()),
    );
  });
  testWidgets('narrow settings tile prevents duplicate requests', (
    tester,
  ) async {
    final wait = Completer<void>();
    final requested = <String>[];
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SizedBox(
            width: 250,
            child: AgentConnectionTile(
              agent: dsh,
              enabled: true,
              onChange: (mode) {
                requested.add(mode);
                return wait.future;
              },
              onLaunch: () async => 'launch',
            ),
          ),
        ),
      ),
    );
    expect(find.text('已关闭'), findsOneWidget);
    expect(find.text('启动'), findsNothing);
    await tester.tap(find.text('CLI'));
    await tester.pump();
    await tester.tap(find.text('桌面端'));
    expect(requested, ['cli']);
    wait.complete();
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });
}
