import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:agent_bridge_android/models/bridge_models.dart';
import 'package:agent_bridge_android/models/chat_file.dart';
import 'package:agent_bridge_android/models/project_list.dart';
import 'package:agent_bridge_android/models/session_options.dart';
import 'package:agent_bridge_android/screens/chat_screen.dart';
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
  bool running = false;
  final cancelled = <String>[];

  @override
  Future<void> cancelSession(BridgeSessionSummary session) async {
    cancelled.add(session.id);
  }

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
      'running': running,
    }),
  ];
  @override
  Future<void> openSession(
    BridgeSessionSummary session, {
    int limit = 25,
  }) async {}
}

class _SendHost extends _Host {
  _SendHost({String agent = 'codex'}) : super(_Choices(), second: true, primary: agent);
  final receipt = Completer<void>();
  bool needsConfirmation = false;
  int submissions = 0;
  int timelineReads = 0;

  @override
  List<BridgeMessage> messagesFor(String sessionId) {
    timelineReads++;
    return super.messagesFor(sessionId);
  }

  @override
  Future<BridgeSessionSummary?> sendMessage(BridgeSessionSummary session, String text, {
    List<PickedChatFile> files = const [],
    Future<bool> Function()? confirmDesktopSettings,
    VoidCallback? onQueued,
  }) async {
    if (needsConfirmation && !await confirmDesktopSettings!()) {
      throw StateError('已取消排队，草稿已保留');
    }
    submissions++;
    await receipt.future;
    if (session.agentId == 'codex') onQueued!();
    return null;
  }
}

class _ProjectHost extends _SendHost {
  final created = <BridgeSessionSummary>[];

  @override
  List<BridgeWorkspace> get workspaces => [
    ...super.workspaces,
    BridgeWorkspace.fromJson({'id': 'two', 'title': 'Second', 'agentId': 'codex'}),
  ];

  @override
  List<BridgeSessionSummary> get sessions => [...super.sessions, ...created];

  @override
  Future<BridgeSessionSummary> createSession({
    String agentId = 'deepseek-harness', String? workspaceId, String? initialPrompt,
  }) async {
    created.add(BridgeSessionSummary.fromJson({
      'id': 'fresh', 'title': 'Fresh', 'agentId': agentId, 'workspaceId': workspaceId,
    }));
    notifyListeners();
    return created.last;
  }
}

class _VoiceHost extends _Host {
  _VoiceHost() : super(_Choices(), second: true);
  bool otherHost = false;
  @override
  PairedHostConfig get hostConfig => otherHost
      ? const PairedHostConfig(
          id: 'pc2', hostName: 'PC2', activeEndpoint: '', endpoints: [], token: '',
        )
      : super.hostConfig;

  void switchHost() {
    otherHost = !otherHost;
    notifyListeners();
  }

  final sameId = BridgeSessionSummary.fromJson({
    'id': 'original', 'agentId': 'deepseek-harness', 'workspaceId': 'work',
    'title': 'Other agent',
  });
  @override
  List<BridgeSessionSummary> get sessions => [super.sessions.first, sameId, super.sessions.last];
  final result = Completer<Map<String, dynamic>>();
  int calls = 0;
  @override
  Future<Map<String, dynamic>> transcribeVoice({
    Uint8List? wavBytes, Uint8List? pcmBytes, String? sessionId, int offset = 0,
    String mode = 'final', String? draftText, String language = 'auto',
    String? projectTitle, String? agentName, String? recentContext,
    List<String> vocabHints = const [],
  }) {
    calls++;
    return result.future;
  }
}

void _expectChatPosition(WidgetTester tester, {required bool side}) {
  final position = find.byKey(const ValueKey('chat-position'));
  final decoration = tester.widget<Container>(position).decoration! as BoxDecoration;
  final border = decoration.border! as Border;
  expect(tester.getSize(position), const Size.square(18));
  expect(decoration.borderRadius, BorderRadius.circular(2.5));
  expect(border.top.width, 1.6);
  expect(border.bottom.width, 1.6);
  expect(border.left.width, side ? 1.6 : 12);
  expect(border.right.width, side ? 6 : 1.6);
  expect(find.textContaining('侧聊 · '), side ? findsOneWidget : findsNothing);
}

void main() {
  testWidgets('running chats keep stop in the composer only', (tester) async {
    SharedPreferences.setMockInitialValues({});
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('agent_bridge/device'), (call) async => null,
    );
    final settings = AppSettings();
    await settings.load();
    final c = _Host(_Choices())..running = true;
    final key = GlobalKey<WorkspaceHomeScreenState>();
    await tester.pumpWidget(MaterialApp(
      home: WorkspaceHomeScreen(key: key, controller: c, settings: settings),
    ));
    await key.currentState!.openNotification(c.sessions.single);
    await tester.pump();
    expect(find.textContaining('工作中'), findsOneWidget);
    expect(find.byTooltip('侧边聊天'), findsOneWidget);

    Future<void> checkStop() async {
      expect(find.byIcon(Icons.stop_circle_outlined), findsNothing);
      expect(find.byTooltip('停止生成'), findsNothing);
      await tester.tap(find.byIcon(Icons.stop_rounded));
      expect(c.cancelled, ['original']);
      c.cancelled.clear();
    }

    await checkStop();
    await tester.pumpWidget(MaterialApp(home: ChatScreen(controller: c, session: c.sessions.single)));
    await tester.pump();
    await checkStop();
    await tester.pumpWidget(const SizedBox.shrink());
    c.dispose();
    settings.dispose();
  });

  testWidgets('Dot opens the personal chat and sends plain text without creating a session', (tester) async {
    SharedPreferences.setMockInitialValues({});
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('agent_bridge/device'), (call) async => null,
    );
    final settings = AppSettings();
    await settings.load();
    final c = _SendHost(agent: 'dot');
    await tester.pumpWidget(MaterialApp(home: WorkspaceHomeScreen(controller: c, settings: settings)));
    await tester.pumpAndSettle();
    expect(find.text('Original conversation'), findsOneWidget);
    expect(find.byTooltip('发送图片或文件'), findsNothing);
    expect(find.byTooltip('侧边聊天'), findsNothing);
    await tester.enterText(find.byType(EditableText), '你好');
    await tester.pump();
    await tester.tap(find.byTooltip('发送'));
    await tester.pump();
    expect(c.submissions, 1);
    c.receipt.complete();
    await tester.pumpAndSettle();
  });

  for (final change in [false, true]) {
    testWidgets('first send from project picker (change=$change)', (tester) async {
      SharedPreferences.setMockInitialValues({});
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        const MethodChannel('agent_bridge/device'), (call) async => null,
      );
      final settings = AppSettings();
      await settings.load();
      final c = _ProjectHost();
      await tester.pumpWidget(MaterialApp(
        home: WorkspaceHomeScreen(controller: c, settings: settings),
      ));
      await tester.pumpAndSettle();
      final editor = find.byType(EditableText);
      await tester.enterText(editor, 'draft A');
      await tester.pumpAndSettle();
      await tester.tap(find.text('codex project').last);
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(ListTile, change ? 'Second' : 'codex project'));
      await tester.pumpAndSettle();
      expect(tester.widget<EditableText>(editor).controller.text, change ? '' : 'draft A');
      await tester.enterText(editor, 'first message');
      await tester.tap(find.byTooltip('发送'));
      await tester.pump();
      expect(c.created.single.workspaceId, change ? 'two' : 'work');
      expect(c.submissions, 1);
      expect(find.textContaining('发送失败'), findsNothing);
      if (change) expect(settings.inputDraftFor('host::pc::new::codex::work'), 'draft A');
      c.receipt.complete();
      await tester.pump();
      await tester.pumpWidget(const SizedBox.shrink());
      c.dispose();
      settings.dispose();
    });
  }

  for (final scenario in ['queued', 'confirm', 'cancel', 'switch', 'dispose', 'failure', 'dsh']) {
    testWidgets('composer shows scoped send progress without a popup ($scenario)', (tester) async {
      SharedPreferences.setMockInitialValues({});
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        const MethodChannel('agent_bridge/device'), (call) async => null,
      );
      final settings = AppSettings();
      await settings.load();
      final c = _SendHost(agent: scenario == 'dsh' ? 'deepseek-harness' : 'codex')
        ..needsConfirmation = ['confirm', 'cancel', 'switch', 'dispose'].contains(scenario);
      final key = GlobalKey<WorkspaceHomeScreenState>();
      await tester.pumpWidget(MaterialApp(
        home: WorkspaceHomeScreen(key: key, controller: c, settings: settings),
      ));
      await key.currentState!.openNotification(c.sessions.last);
      await tester.pumpAndSettle();
      final editor = find.byType(EditableText);
      String draft() => tester.widget<EditableText>(editor).controller.text;
      final reads = c.timelineReads;
      await tester.enterText(editor, '第');
      await tester.pump();
      await tester.enterText(editor, '第一条');
      await tester.pump();
      expect(c.timelineReads, reads, reason: 'typing should not rebuild message history');
      await tester.tap(find.byTooltip('发送'));
      await tester.pump();
      expect(find.byType(AlertDialog), findsNothing);
      expect(find.textContaining('第一条'), findsOneWidget);
      expect(draft(), isEmpty);
      if (c.needsConfirmation) {
        expect(c.submissions, 0);
        expect(find.byType(CircularProgressIndicator), findsNothing);
        if (scenario == 'dispose') {
          await tester.enterText(editor, '第二条');
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump();
          expect(c.submissions, 0);
          expect(settings.inputDraftFor('host::pc::session::codex::original'), '第一条\n第二条');
          c.dispose();
          settings.dispose();
          return;
        }
        if (scenario == 'switch') {
          await key.currentState!.openNotification(c.sessions.first);
        } else {
          await tester.tap(find.text(scenario == 'cancel' ? '取消' : '仅本条沿用'));
        }
        await tester.pump();
        expect(find.text('仅本条沿用'), findsNothing);
      }
      if (scenario == 'cancel' || scenario == 'switch') {
        expect(c.submissions, 0);
        if (scenario == 'switch') {
          expect(draft(), isEmpty);
          await key.currentState!.openNotification(c.sessions.last);
          await tester.pump();
        }
        expect(draft(), '第一条');
      } else {
        expect(find.text('发送中'), findsOneWidget);
        await tester.enterText(editor, '第二条');
        if (scenario == 'failure') {
          c.receipt.completeError(StateError('连接中断'));
        } else {
          c.receipt.complete();
        }
        await tester.pump();
        expect(c.submissions, 1);
        expect(draft(), scenario == 'failure' ? '第一条\n第二条' : '第二条');
        if (scenario == 'queued' || scenario == 'confirm') {
          expect(find.text('已排队'), findsOneWidget);
          await key.currentState!.openNotification(c.sessions.first);
          await tester.pump();
          expect(find.text('已排队'), findsNothing);
        }
      }
      if (scenario != 'failure') expect(find.byType(SnackBar), findsNothing);
      await tester.pumpWidget(const SizedBox.shrink());
      c.dispose();
      settings.dispose();
    });
  }

  for (final target in ['stay', 'other session', 'other agent', 'other host', 'during stop', 'ASR error']) {
    testWidgets('late voice result belongs to original draft ($target)', (tester) async {
      SharedPreferences.setMockInitialValues({});
      final recording = Completer<Uint8List>();
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        const MethodChannel('agent_bridge/device'), (call) async {
          if (call.method == 'stopRecording') return recording.future;
          if (call.method == 'getAudioLevel') return 0.2;
          return null;
        },
      );
      final settings = AppSettings();
      await settings.load();
      final host = _VoiceHost();
      final key = GlobalKey<WorkspaceHomeScreenState>();
      await tester.pumpWidget(MaterialApp(
        home: WorkspaceHomeScreen(key: key, controller: host, settings: settings),
      ));
      await tester.pumpAndSettle();
      final a = host.sessions.last;
      final b = target == 'other agent' ? host.sameId : host.sessions.first;
      Future<void> show(BridgeSessionSummary session) async {
        await key.currentState!.openNotification(session);
        await tester.pump(const Duration(milliseconds: 200));
        expect(find.text(session.title), findsWidgets);
      }

      final input = find.byType(EditableText);
      String value() => tester.widget<EditableText>(input).controller.text;
      await show(b);
      await tester.enterText(input, 'B');
      await show(a);
      await tester.enterText(input, 'A');
      await tester.pumpAndSettle();
      await tester.tap(find.byIcon(Icons.mic_none_rounded));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      await tester.tap(find.byIcon(Icons.stop_rounded));
      await tester.pump();
      if (target == 'during stop') host.switchHost();
      recording.complete(Uint8List(32044));
      await tester.pump();
      expect(host.calls, target == 'during stop' ? 0 : 1);
      if (target != 'during stop') await tester.enterText(input, 'edited A');
      if (target == 'other host') host.switchHost();
      final switchedHost = host.otherHost;
      final switchedDraft = target == 'other session' || target == 'other agent';
      if (switchedHost) {
        await show(a);
        await tester.enterText(input, 'PC2');
      } else if (switchedDraft) {
        await show(b);
        expect(value(), 'B');
      }
      if (target == 'ASR error') {
        host.result.completeError(TimeoutException('test'));
      } else {
        host.result.complete({'text': 'VOICE-A'});
      }
      await tester.pump(const Duration(milliseconds: 500));
      if (switchedHost) {
        expect(value(), 'PC2');
        host.switchHost();
        await show(a);
      } else if (switchedDraft) {
        expect(value(), 'B');
        await show(a);
      }
      if (switchedHost || target == 'ASR error') {
        expect(value(), target == 'during stop' ? 'A' : 'edited A');
        expect(find.byIcon(Icons.mic_none_rounded), findsOneWidget);
      } else {
        expect(value(), 'edited A VOICE-A');
      }
      await tester.pumpWidget(const SizedBox.shrink());
      host.dispose();
      settings.dispose();
    });
  }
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
    _expectChatPosition(tester, side: false);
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
    _expectChatPosition(tester, side: true);
    await tap(sideChats);
    await tap(find.text('返回主对话'));
    expect(tester.widget<IconButton>(sideChats).isSelected, isFalse);
    _expectChatPosition(tester, side: false);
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
    _expectChatPosition(tester, side: true);
    await tap(menu);
    await tap(find.text('新对话'));
    expect(find.widgetWithText(AppBar, '新对话'), findsOneWidget);
    _expectChatPosition(tester, side: false);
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
    _expectChatPosition(tester, side: true);
    expect(find.text('existing side'), findsOneWidget);
    expect(find.byTooltip('新对话'), findsNothing);
    expect(tester.widget<EditableText>(input).controller.text, isEmpty);
    await tester.enterText(input, 'side draft');
    await tap(button);
    await tap(find.text('返回主对话'));
    _expectChatPosition(tester, side: false);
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
