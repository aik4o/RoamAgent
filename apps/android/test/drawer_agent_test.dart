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
  final sideCalls = <String>[];
  bool available = false;

  @override
  bool get hasE2ee => available;

  @override
  Future<List<BridgeSessionSummary>> codexSideChats(String parent, {bool create = false}) async {
    sideCalls.add('$parent/$create');
    return [
      for (final id in create ? ['created'] : ['existing'])
        BridgeSessionSummary.fromJson({
          'id': '$parent/$id',
          'title': '$id side',
          'agentId': 'codex',
          'workspaceId': 'work',
          'attachedToThreadId': parent,
        }).copyWith(running: false),
    ];
  }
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
  _Host(_Choices api, {this.second = false}) : super(client: api);
  final bool second;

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
    ...super.sessions,
    if (second)
      BridgeSessionSummary.fromJson({
        'id': 'other',
        'title': 'Other conversation',
        'agentId': 'codex',
        'workspaceId': 'work',
      }),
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
  testWidgets('left swipe or button opens the right side panel without changing the chat', (tester) async {
    tester.view.physicalSize = const Size(360, 780);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    SharedPreferences.setMockInitialValues({});
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('agent_bridge/device'), (call) async => null,
    );
    final settings = AppSettings();
    await settings.load();
    final client = _Choices()..available = true;
    final controller = _Host(client, second: true);
    await tester.pumpWidget(MaterialApp(
      home: WorkspaceHomeScreen(controller: controller, settings: settings),
    ));
    await tester.pumpAndSettle();
    Future<void> tap(Finder target) async {
      await tester.tap(target.first);
      await tester.pumpAndSettle();
    }
    Future<void> swipe(Offset start, Offset distance) async {
      await tester.dragFrom(start, distance);
      await tester.pumpAndSettle();
    }

    final close = find.byTooltip('关闭侧边聊天');
    final menu = find.byTooltip('项目与对话列表');
    final input = find.byType(EditableText);
    const center = Offset(215, 360);
    await tap(menu);
    await tap(find.text('Original conversation'));
    await tap(find.text('侧聊'));
    expect(find.textContaining('更新 RoamAgent'), findsOneWidget);
    expect(client.sideCalls, isEmpty);
    await tap(close);
    client.acceptSnapshot({'features': ['codex-side-chats']});
    await tester.enterText(input, 'unsent');
    await swipe(center, const Offset(-130, 0));
    expect(close, findsOneWidget);
    expect(tester.getTopLeft(find.byType(Drawer)).dx, greaterThan(0));
    expect(find.text('existing side'), findsOneWidget);
    expect(client.sideCalls, ['original/false']);
    await tap(find.text('existing side'));
    expect(close, findsNothing);
    expect(find.text('侧聊 · existing side'), findsOneWidget);
    await tap(find.text('侧聊'));
    await tap(find.text('返回主对话'));
    expect(tester.widget<EditableText>(input).controller.text, 'unsent');
    await swipe(center, const Offset(-25, 0));
    expect(close, findsNothing);
    await swipe(center, const Offset(130, 0));
    expect(find.text('最近对话'), findsOneWidget);
    await swipe(tester.getCenter(find.text('Other conversation')), const Offset(-105, 0));
    expect(close, findsOneWidget);
    expect(find.text('主对话'), findsOneWidget);
    expect(client.sideCalls.last, 'other/false');
    await swipe(const Offset(105, 360), const Offset(230, 0));
    expect(close, findsNothing);
    expect(find.text('最近对话'), findsNothing);
    await tap(find.text('侧聊'));
    await tap(find.text('新建侧边聊天'));
    expect(client.sideCalls.last, 'original/true');
    expect(find.text('侧聊 · created side'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pumpAndSettle();
    controller.dispose();
    settings.dispose();
  });

  testWidgets('Codex side chats stay under the active parent and preserve drafts', (tester) async {
    tester.view.physicalSize = const Size(360, 780);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    SharedPreferences.setMockInitialValues({});
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('agent_bridge/device'), (call) async => null,
    );
    final settings = AppSettings();
    await settings.load();
    final client = _Choices()..available = true;
    final controller = _Host(client);
    await tester.pumpWidget(MaterialApp(
      home: WorkspaceHomeScreen(controller: controller, settings: settings),
    ));
    await tester.pumpAndSettle();
    Future<void> tap(Finder finder) async {
      await tester.tap(finder.first);
      await tester.pumpAndSettle();
    }

    final menu = find.byTooltip('项目与对话列表');
    final tab = find.text('侧边聊天');
    final input = find.byType(EditableText);
    await tap(menu);
    expect(tab, findsNothing);
    await tap(find.text('Original conversation'));
    await tap(menu);
    expect(tab, findsNothing);
    await tester.tapAt(const Offset(345, 380));
    await tester.pumpAndSettle();
    client.acceptSnapshot({'features': ['codex-side-chats']});
    await tester.enterText(input, 'main draft');
    await tap(menu);
    await tap(tab);
    expect(client.sideCalls, ['original/false']);
    await tap(find.text('existing side'));
    expect(find.text('侧聊 · existing side'), findsOneWidget);
    expect(tester.widget<EditableText>(input).controller.text, isEmpty);
    await tester.enterText(input, 'side draft');
    await tap(menu);
    await tap(find.text('返回主对话'));
    expect(tester.widget<EditableText>(input).controller.text, 'main draft');
    await tap(menu);
    expect(find.text('existing side'), findsNothing);
    await tap(tab);
    await tap(find.text('existing side'));
    expect(tester.widget<EditableText>(input).controller.text, 'side draft');
    await tap(menu);
    await tap(find.text('新建侧边聊天'));
    expect(client.sideCalls.last, 'original/true');
    expect(find.text('侧聊 · created side'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pumpAndSettle();
    controller.dispose();
    settings.dispose();
  });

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
