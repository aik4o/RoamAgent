import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:agent_bridge_android/models/bridge_models.dart';
import 'package:agent_bridge_android/models/project_list.dart';
import 'package:agent_bridge_android/models/session_options.dart';
import 'package:agent_bridge_android/screens/workspace_home_screen.dart';
import 'package:agent_bridge_android/screens/settings_screen.dart';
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
  Future<List<BridgeSessionSummary>> sideChats(String agentId, String parent, {bool create = false}) async {
    sideCalls.add('$agentId/$parent/$create');
    return [
      for (final id in create ? ['created'] : ['existing'])
        BridgeSessionSummary.fromJson({
          'id': '$parent/$id',
          'title': '$id side',
          'agentId': agentId,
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
      'permissions': [
        {'value': 'read-only', 'name': '只读'},
      ],
    });
  }
}

class _Host extends BridgeController {
  _Host(_Choices api, {this.second = false, this.primary = 'codex'}) : super(client: api);
  final String primary;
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
    for (final id in [primary, 'deepseek-harness'])
      AgentDescriptor(id: id, kind: id, displayName: id, available: true),
  ];
  @override
  List<HostAgentInfo> get hostAgents => [
    HostAgentInfo.fromJson({
      'id': primary, 'displayName': 'Desktop agent', 'installed': true,
      'connectionMode': 'desktop', 'connectionModes': ['desktop','off'],
    }),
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
      'agentId': primary,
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
  test('project order follows latest main conversation, keeping scoped IDs and empty projects', () {
    final workspaces = [
      for (final (agent, id, title, time) in [
        ('codex', 'empty', 'Empty', '2026-12-01T00:00:00Z'),
        ('codex', 'older', 'Work', '1699000000000'),
        ('codex', 'work', 'Work', '1700000000000'),
        ('other', 'work', 'Other', ''),
        ('codex', 'empty2', 'Empty2', '1699000000'),
      ])
        BridgeWorkspace.fromJson({
          'id': id, 'agentId': agent, 'title': title, 'updatedAt': time,
          'path': '/projects/$id', if (id == 'work') 'sessionIds': ['s'],
        }),
    ];
    final sessions = [
      for (final (id, agent, ws, time) in [
        ('pinned', 'codex', 'work', 1),
        ('s', 'other', null, 3),
        ('new', 'codex', 'work', 4),
        ('older', 'codex', 'older', 2),
        ('side', 'codex', 'older', 5),
        ('archived', 'codex', 'empty', 6),
      ])
        BridgeSessionSummary.fromJson({
          'id': id, 'agentId': agent, 'workspaceId': ws, 'updatedAt': time,
          'pinned': id == 'pinned', 'archived': id == 'archived',
          if (id == 'side') 'attachedToThreadId': 'older',
        }),
    ];
    final order = ProjectList(workspaces, sessions);
    expect(order.keys, ['codex::work', 'other::work', 'codex::older', 'codex::empty', 'codex::empty2']);
    expect(order.label(workspaces[1]), contains('/projects/older'));
    sessions[3] = sessions[3].copyWith(updatedAt: 7);
    final refreshed = ProjectList(workspaces.reversed, sessions, agentId: 'codex');
    expect(refreshed.keys, ['codex::older', 'codex::work', 'codex::empty', 'codex::empty2']);
  });

  testWidgets('project view can find an empty project by name', (tester) async {
    SharedPreferences.setMockInitialValues({});
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('agent_bridge/device'), (call) async => null,
    );
    final settings = AppSettings();
    await settings.load();
    final controller = _Host(_Choices());
    await tester.pumpWidget(MaterialApp(
      home: WorkspaceHomeScreen(controller: controller, settings: settings),
    ));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('项目与对话列表'));
    await tester.pumpAndSettle();
    expect(find.text('项目 · 最近更新'), findsOneWidget);
    Finder inDrawer(String text) => find.descendant(of: find.byType(ListView), matching: find.text(text));
    expect(inDrawer('codex project'), findsOneWidget);
    final search = find.byWidgetPredicate(
      (w) => w is TextField && w.decoration?.hintText == '搜索项目或会话',
    );
    await tester.enterText(search, 'deepseek');
    await tester.pumpAndSettle();
    expect(inDrawer('deepseek-harness project'), findsOneWidget);
    expect(inDrawer('codex project'), findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
    controller.dispose();
    settings.dispose();
  });

  testWidgets('Agent connection and default are on a separate settings page', (tester) async {
    SharedPreferences.setMockInitialValues({});
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('agent_bridge/device'), (call) async => null,
    );
    final settings = AppSettings();
    await settings.load();
    final controller = _Host(_Choices());
    await tester.pumpWidget(MaterialApp(home: SettingsScreen(controller: controller, settings: settings)));
    await tester.pumpAndSettle();
    expect(find.text('默认 Agent'), findsNothing);
    expect(find.text('Desktop agent'), findsNothing);
    await tester.tap(find.text('Agent 选择'));
    await tester.pumpAndSettle();
    expect(find.text('Agent 连接 · Laptop'), findsOneWidget);
    expect(find.text('Desktop agent'), findsOneWidget);
    await tester.tap(find.text('默认 Agent'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('codex'));
    await tester.pumpAndSettle();
    expect(settings.defaultAgentId, 'codex');
    await tester.pageBack();
    await tester.pumpAndSettle();
    expect(find.text('默认 · codex'), findsOneWidget);
    expect(find.text('Desktop agent'), findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
    controller.dispose();
    settings.dispose();
  });

  testWidgets('a notification selects the addressed conversation and preserves the previous draft', (tester) async {
    SharedPreferences.setMockInitialValues({});
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('agent_bridge/device'), (call) async => null,
    );
    final settings = AppSettings();
    await settings.load();
    expect(settings.backgroundConnection, isFalse);
    final controller = _Host(_Choices(), second: true);
    final key = GlobalKey<WorkspaceHomeScreenState>();
    await tester.pumpWidget(MaterialApp(
      home: WorkspaceHomeScreen(key: key, controller: controller, settings: settings),
    ));
    await tester.pumpAndSettle();
    final original = controller.sessions.last;
    await key.currentState!.openNotification(original);
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(EditableText), 'unsent draft');
    await key.currentState!.openNotification(controller.sessions.first);
    await tester.pumpAndSettle();
    expect(find.text('Other conversation'), findsWidgets);
    expect(tester.widget<EditableText>(find.byType(EditableText)).controller.text, isEmpty);
    await key.currentState!.openNotification(original);
    await tester.pumpAndSettle();
    expect(tester.widget<EditableText>(find.byType(EditableText)).controller.text, 'unsent draft');
    await tester.pumpWidget(const SizedBox.shrink());
    controller.dispose();
    settings.dispose();
  });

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
    final sideChats = find.byWidgetPredicate(
      (widget) => widget is IconButton && widget.tooltip == '侧边聊天',
    );
    final menu = find.byTooltip('项目与对话列表');
    final input = find.byType(EditableText);
    const center = Offset(215, 360);
    await tap(menu);
    await tap(find.text('Original conversation'));
    expect(find.text('侧聊'), findsNothing);
    expect(find.byTooltip('新对话'), findsNothing);
    expect(find.byIcon(Icons.add_comment_outlined), findsNothing);
    expect(tester.widget<IconButton>(sideChats).isSelected, isFalse);
    await tap(sideChats);
    expect(find.textContaining('更新 RoamAgent'), findsOneWidget);
    expect(client.sideCalls, isEmpty);
    await tap(close);
    client.acceptSnapshot({'features': ['codex-side-chats']});
    await tester.enterText(input, 'unsent');
    await swipe(center, const Offset(-130, 0));
    expect(close, findsOneWidget);
    expect(tester.getTopLeft(find.byType(Drawer)).dx, greaterThan(0));
    expect(find.text('existing side'), findsOneWidget);
    expect(client.sideCalls, ['codex/original/false']);
    await tap(find.text('existing side'));
    expect(close, findsNothing);
    expect(find.text('existing side'), findsOneWidget);
    expect(tester.widget<IconButton>(sideChats).isSelected, isTrue);
    await tap(sideChats);
    await tap(find.text('返回主对话'));
    expect(tester.widget<IconButton>(sideChats).isSelected, isFalse);
    expect(tester.widget<EditableText>(input).controller.text, 'unsent');
    await swipe(center, const Offset(-25, 0));
    expect(close, findsNothing);
    await swipe(center, const Offset(130, 0));
    expect(find.text('最近对话'), findsOneWidget);
    await swipe(tester.getCenter(find.text('Other conversation')), const Offset(-105, 0));
    expect(client.sideCalls.last, 'codex/original/false');
    expect(close, findsNothing);
    expect(find.text('最近对话'), findsNothing);
    await tap(sideChats);
    await tap(find.text('新建侧边聊天'));
    expect(client.sideCalls.last, 'codex/original/true');
    expect(find.text('created side'), findsOneWidget);
    expect(tester.widget<IconButton>(sideChats).isSelected, isTrue);
    await tap(menu);
    await tap(find.text('新对话'));
    expect(find.widgetWithText(AppBar, '新对话'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pumpAndSettle();
    controller.dispose();
    settings.dispose();
  });

  testWidgets('Antigravity keeps side chats out of the sidebar and preserves drafts', (tester) async {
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
    final controller = _Host(client, primary: 'antigravity');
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
    final button = find.byTooltip('侧边聊天');
    await tap(button);
    expect(find.textContaining('更新 RoamAgent'), findsOneWidget);
    await tap(find.byTooltip('关闭侧边聊天'));
    client.acceptSnapshot({'features': ['antigravity-side-chats']});
    await tester.enterText(input, 'main draft');
    await tester.dragFrom(const Offset(215, 360), const Offset(-130, 0));
    await tester.pumpAndSettle();
    expect(client.sideCalls, ['antigravity/original/false']);
    await tap(find.text('existing side'));
    expect(find.text('existing side'), findsOneWidget);
    expect(find.byTooltip('新对话'), findsNothing);
    expect(tester.widget<EditableText>(input).controller.text, isEmpty);
    await tester.enterText(input, 'side draft');
    await tap(button);
    await tap(find.text('返回主对话'));
    expect(tester.widget<EditableText>(input).controller.text, 'main draft');
    await tap(menu);
    expect(find.text('existing side'), findsNothing);
    expect(tab, findsNothing);
    await tester.tapAt(const Offset(345, 380));
    await tester.pumpAndSettle();
    await tap(button);
    await tap(find.text('existing side'));
    expect(tester.widget<EditableText>(input).controller.text, 'side draft');
    await tap(button);
    await tap(find.text('新建侧边聊天'));
    expect(client.sideCalls.last, 'antigravity/original/true');
    expect(find.text('created side'), findsOneWidget);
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

      final details = find.descendant(
        of: find.byType(AppBar),
        matching: find.byIcon(Icons.expand_more_rounded),
      );
      Future<void> options(String expected, {bool select = false}) async {
        final requests = client.targets.length;
        await tap(details);
        expect(find.text('对话详情'), findsOneWidget);
        expect(client.targets, hasLength(requests));
        await tap(find.text('模型与思考强度'));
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
      expect(find.byIcon(Icons.tune_rounded), findsNothing);
      await tester.enterText(input, 'codex draft');
      await options('codex/null', select: true);
      await tap(details);
      expect(find.text('首条消息使用 · gpt-6.3-astra'), findsOneWidget);
      await tap(find.text('对话权限'));
      expect(client.targets.last, 'codex/null');
      expect(find.text('只读'), findsOneWidget);
      await tester.tapAt(const Offset(20, 20));
      await tester.pumpAndSettle();
      await choose('DeepSeek');
      expect(find.byTooltip('侧边聊天'), findsNothing);
      expect(find.byType(EndDrawerButton), findsNothing);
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
