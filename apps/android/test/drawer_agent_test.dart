import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:agent_bridge_android/models/bridge_models.dart';
import 'package:agent_bridge_android/models/session_options.dart';
import 'package:agent_bridge_android/screens/workspace_home_screen.dart';
import 'package:agent_bridge_android/services/app_settings.dart';
import 'package:agent_bridge_android/services/bridge_client.dart';
import 'package:agent_bridge_android/services/bridge_controller.dart';

class _Choices extends BridgeClient {
  final targets = <String>[];
  @override
  Future<SessionOptions> sessionOptions(
    String agentId,
    String? sessionId,
  ) async {
    targets.add('$agentId/$sessionId');
    return SessionOptions.fromJson({
      'models': [
        {
          'model': agentId == 'codex' ? 'gpt-6.3-astra' : 'deepseek-flash',
          'provider': agentId,
        },
      ],
    });
  }
}

class _Host extends BridgeController {
  _Host(_Choices api) : super(client: api);

  @override
  ConnectionStatus get status => ConnectionStatus.connected;
  @override
  PairedHostConfig get hostConfig => const PairedHostConfig(
    id: 'pc',
    hostName: 'Laptop',
    activeEndpoint: '',
    endpoints: [],
    token: '',
  );
  @override
  List<AgentDescriptor> get agents => [
    for (final id in ['codex', 'deepseek-harness'])
      AgentDescriptor(id: id, kind: id, displayName: id, available: true),
  ];
  @override
  List<BridgeWorkspace> get workspaces => [
    for (final agent in agents)
      BridgeWorkspace.fromJson({
        'id': 'work',
        'title': '${agent.id} project',
        'agentId': agent.id,
      }),
  ];
  @override
  List<BridgeSessionSummary> get sessions => [
    BridgeSessionSummary.fromJson({
      'id': 'original',
      'title': 'Original conversation',
      'agentId': 'codex',
      'workspaceId': 'work',
    }),
  ];
  @override
  Future<void> openSession(
    BridgeSessionSummary session, {
    int limit = 25,
  }) async {}
}

void main() {
  testWidgets(
    'drawer changes composer and restores drafts without migrating conversations',
    (tester) async {
      SharedPreferences.setMockInitialValues({});
      final settings = AppSettings();
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        const MethodChannel('agent_bridge/device'),
        (call) async => null,
      );
      await settings.load();
      final client = _Choices();
      final controller = _Host(client);
      await tester.pumpWidget(
        MaterialApp(
          home: WorkspaceHomeScreen(controller: controller, settings: settings),
        ),
      );
      await tester.pumpAndSettle();
      Future<void> tap(Finder finder) async {
        await tester.tap(finder.first);
        await tester.pumpAndSettle();
      }

      Future<void> choose(String label) async {
        await tap(find.byTooltip('项目与对话列表'));
        await tap(find.widgetWithText(ChoiceChip, label));
        await tester.tapAt(const Offset(780, 300));
        await tester.pumpAndSettle();
      }

      Future<void> options(String expected, {bool select = false}) async {
        await tap(find.byTooltip('模型与对话权限'));
        expect(client.targets.last, expected);
        if (select) await tap(find.text('gpt-6.3-astra'));
        expect(
          find.byIcon(Icons.check_circle_outline),
          select || expected == 'codex/null' ? findsOneWidget : findsNothing,
        );
        await tester.tapAt(const Offset(20, 20));
        await tester.pumpAndSettle();
      }

      final input = find.byType(EditableText);
      String draft() => tester.widget<EditableText>(input).controller.text;
      await tester.enterText(input, 'codex draft');
      await options('codex/null', select: true);
      await choose('DeepSeek');
      expect(draft(), isEmpty);
      await options('deepseek-harness/null');
      await tester.enterText(input, 'DSH draft');
      await choose('全部');
      expect(draft(), 'DSH draft');
      await choose('Codex');
      expect(draft(), 'codex draft');
      await options('codex/null');
      await tap(find.byTooltip('项目与对话列表'));
      await tap(find.text('Original conversation'));
      await choose('Codex');
      await options('codex/original');
      await tester.enterText(input, 'private thread draft');
      await choose('DeepSeek');
      expect(draft(), 'DSH draft');
      await options('deepseek-harness/null');
      await choose('Codex');
      expect(draft(), 'codex draft');
      await tap(find.byTooltip('项目与对话列表'));
      await tap(find.text('Original conversation'));
      expect(draft(), 'private thread draft');
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpAndSettle();
      controller.dispose();
      settings.dispose();
    },
  );
}
