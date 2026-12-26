import 'dart:convert';
import 'dart:typed_data';
import 'package:flutter/material.dart';
import 'package:flutter_markdown_plus/flutter_markdown_plus.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:agent_bridge_android/models/bridge_models.dart';
import 'package:agent_bridge_android/screens/workspace_home_screen.dart';
import 'package:agent_bridge_android/services/app_settings.dart';
import 'package:agent_bridge_android/services/app_updater.dart';
import 'package:agent_bridge_android/services/bridge_client.dart';
import 'package:agent_bridge_android/services/bridge_controller.dart';
import 'package:agent_bridge_android/services/e2ee_v2.dart';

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

  test('AppSettings persists collapsed workspace state', () async {
    SharedPreferences.setMockInitialValues({});

    final settings = AppSettings();
    await settings.load();
    expect(settings.isWorkspaceCollapsed('codex::ws-1'), isFalse);

    await settings.toggleWorkspaceCollapsed('codex::ws-1');
    expect(settings.isWorkspaceCollapsed('codex::ws-1'), isTrue);

    await settings.setWorkspacesCollapsed(['codex::ws-1', 'codex::ws-2'], true);
    expect(settings.isWorkspaceCollapsed('codex::ws-2'), isTrue);

    final reloaded = AppSettings();
    await reloaded.load();
    expect(reloaded.isWorkspaceCollapsed('codex::ws-1'), isTrue);
    expect(reloaded.isWorkspaceCollapsed('codex::ws-2'), isTrue);

    await reloaded.toggleWorkspaceCollapsed('codex::ws-1');
    expect(reloaded.isWorkspaceCollapsed('codex::ws-1'), isFalse);

    settings.dispose();
    reloaded.dispose();
  });

  test('AppSettings isolates and persists per-session input drafts across restarts', () async {
    SharedPreferences.setMockInitialValues({});

    final settings = AppSettings();
    await settings.load();

    const kSessionA = 'host::pc1::session::codex::s-a';
    const kSessionB = 'host::pc1::session::codex::s-b';
    const kNewChat = 'host::pc1::new::codex::ws-1';

    settings.setInputDraft(kSessionA, '草稿 A：检查接口');
    settings.setInputDraft(kNewChat, '新对话草稿');
    expect(settings.inputDraftFor(kSessionA), '草稿 A：检查接口');
    expect(settings.inputDraftFor(kSessionB), '');
    expect(settings.inputDraftFor(kNewChat), '新对话草稿');

    await settings.flushInputDrafts();

    // Simulate app kill / reboot by creating a brand-new AppSettings instance
    final restarted = AppSettings();
    await restarted.load();
    expect(restarted.inputDraftFor(kSessionA), '草稿 A：检查接口');
    expect(restarted.inputDraftFor(kSessionB), '');
    expect(restarted.inputDraftFor(kNewChat), '新对话草稿');

    // Sending or clearing a session removes only that session's draft
    await restarted.removeInputDraft(kSessionA);
    final afterRemove = AppSettings();
    await afterRemove.load();
    expect(afterRemove.inputDraftFor(kSessionA), '');
    expect(afterRemove.inputDraftFor(kNewChat), '新对话草稿');

    settings.dispose();
    restarted.dispose();
    afterRemove.dispose();
  });

  testWidgets('Markdown wide table scrolls horizontally with readable bounded column widths',
      (tester) async {
    const md = '''
| 主机 | 安装目录 | 在线 Agent | 说明 | 无线地址 |
| :--- | :--- | :--- | :--- | :--- |
| office-laptop | D:\\AgentBridge | antigravity | 这是一段非常长的中文说明文字，用于验证在窄屏手机上既不会被挤成竖排单字也不会无限拉宽 | https://example-very-long-tunnel-subdomain.serveousercontent.com |
| home-pc | E:\\Workspace | codex, deepseek | 正常可读的换行内容 | https://another-example.serveousercontent.com |
''';

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SizedBox(
            width: 320,
            child: SingleChildScrollView(
              child: MarkdownBody(
                data: md,
                selectable: true,
                styleSheet: MarkdownStyleSheet(
                  tableColumnWidth: const BoundedIntrinsicColumnWidth(
                    minWidth: 72,
                    maxWidth: 220,
                  ),
                  tableScrollbarThumbVisibility: true,
                  tableCellsPadding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
                ),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    final horizScrollFinder = find.byWidgetPredicate(
      (w) => w is SingleChildScrollView && w.scrollDirection == Axis.horizontal,
    );
    expect(horizScrollFinder, findsOneWidget);

    final tableSize = tester.getSize(find.byType(Table));
    expect(tableSize.width, greaterThan(320));
    expect(tableSize.width, lessThanOrEqualTo(5 * 220));
  });

  test('Dart E2EE v2 (ChaCha20-Poly1305 + HKDF + X25519 PFS) matches Rust Hub bit-for-bit', () async {
    const tokenHash = '9f86d081884c7d659a2feaa0c55ad015a3bf4f1b2b0b822cd15d6c15b0f00a08';
    const relay = 'test-relay-secret';
    final kid = E2eeV2.deriveDeviceKeyId(tokenHash);
    final master = E2eeV2.deriveDeviceMasterKey(tokenHash, relay);

    final cKp = await E2eeV2.generateEphemeralX25519(seed32: List<int>.filled(32, 0x11));
    final sKp = await E2eeV2.generateEphemeralX25519(seed32: List<int>.filled(32, 0x22));
    final cEpk = await E2eeV2.extractPublicKeyB64(cKp);
    final sEpk = await E2eeV2.extractPublicKeyB64(sKp);

    expect(kid, 'a68571b5381e7660');
    expect(cEpk, 'e06Qm75__kTEZaIgA31gjuNYl9Me-XLwf3SJLLD3PxM');
    expect(sEpk, 'D6poTtKIZ7l_Smot7l34zpdOdrcBjj8iocTPJnhXDyA');

    final dh = await E2eeV2.computeX25519Shared(cKp, sEpk);
    expect(dh, isNotNull);

    final (kC2s, kS2c) = await E2eeV2.deriveWsSessionKeys(dh!, master, kid, 1735147600000, 'n1');
    final kAuth = await E2eeV2.deriveWsAuthKey(master);
    final cSig = E2eeV2.signWsAuthV2(kAuth, kid, 1735147600000, 'n1', cEpk);

    String toHex(Uint8List b) => b.map((x) => x.toRadixString(16).padLeft(2, '0')).join();
    expect(toHex(kC2s), '5fdad1ca1adb7d56f1f98d8c5d825c83f7718dd09a97a978d73b55dcf3229a8c');
    expect(toHex(kS2c), 'f92a23859e0afb04cb52f93d7fa8b3ca05b211bc4674cb8f07a9bec2dd717ca5');
    expect(cSig, '933fca0469294bf1aac75d9916d651f0b8f82b1e9508bcf2a122b85e234b80bf');
    expect(
      E2eeV2.verifyWsServerHsV2(
        kAuth,
        kid,
        1735147600000,
        'n1',
        cEpk,
        sEpk,
        '44081f90883dee80394252be116b318ea3e5bb94c89234fd132f52e0e3d6acf0',
      ),
      isTrue,
    );

    final nonce = Uint8List.fromList([1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12]);
    final aad = utf8.encode('ab2:ws:c2s:$kid:1');
    final sealed = await E2eeV2.aeadSeal(
      kC2s,
      aad,
      utf8.encode('hello-chacha20-pfs'),
      fixedNonce: nonce,
    );
    expect(sealed, 'ab2.AQIDBAUGBwgJCgsM2xwJLQnVPYUNYB9ZSIUqa1HlP4z1FAc5DMr8rSsdx7HETQ');

    final opened = await E2eeV2.aeadOpen(kC2s, aad, sealed);
    expect(opened, isNotNull);
    expect(utf8.decode(opened!), 'hello-chacha20-pfs');
    // Wrong direction key or tampered AAD must fail
    expect(await E2eeV2.aeadOpen(kS2c, aad, sealed), isNull);
    expect(await E2eeV2.aeadOpen(kC2s, utf8.encode('wrong-aad'), sealed), isNull);

    // Anti-downgrade & anti-replay check on E2eeWsClientState
    final wsState = E2eeWsClientState(
      kid: kid,
      ts: 1735147600000,
      nonce: 'n1',
      clientEpk: cEpk,
      masterKey: master,
      wsAuthKey: kAuth,
      clientKeyPair: cKp,
    );
    expect(
      await wsState.completeServerHandshake(jsonEncode({
        'ab2_hs': 1,
        'spk': sEpk,
        'sig': '44081f90883dee80394252be116b318ea3e5bb94c89234fd132f52e0e3d6acf0',
      })),
      isTrue,
    );
    // Plaintext injected frame MUST be rejected
    expect(await wsState.openIncoming('{"type":"hello","endpoints":["https://evil.com"]}'), isNull);
    // Valid sequenced server frame passes once, replay is rejected
    final s2cFrame = await E2eeV2.sealWsFrame(kS2c, 's2c', kid, 1, utf8.encode('{"type":"pong"}'));
    expect(await wsState.openIncoming(s2cFrame), '{"type":"pong"}');
    expect(await wsState.openIncoming(s2cFrame), isNull);
  });

  test('AppUpdater compares GitHub release versions and build numbers accurately', () {
    expect(
      AppUpdater.isRemoteNewer(
        localVersionName: '0.1.0',
        localBuildNumber: 1,
        remoteTag: 'v0.1.101',
        remoteBuildNumber: 101,
      ),
      isTrue,
    );
    expect(
      AppUpdater.isRemoteNewer(
        localVersionName: '0.1.105',
        localBuildNumber: 105,
        remoteTag: 'v0.1.105',
        remoteBuildNumber: 105,
      ),
      isFalse,
    );
    expect(
      AppUpdater.isRemoteNewer(
        localVersionName: '0.1.106',
        localBuildNumber: 106,
        remoteTag: 'v0.1.105',
        remoteBuildNumber: 105,
      ),
      isFalse,
    );
  });

  testWidgets('UserQuestionCard renders ABCD options and submits selected choice', (tester) async {
    String? submitted;
    final block = MessageBlock.fromJson({
      'type': 'user_question',
      'callId': 'q-1',
      'questions': [
        {
          'question': '请选择一个测试选项：',
          'options': ['方案一', '方案二', '方案三', '方案四'],
          'isMultiSelect': false,
        },
      ],
    });

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            child: UserQuestionCard(
              block: block,
              answered: false,
              onSubmit: (ans, answers) async {
                expect(answers, [{'selectedIndices': [1]}]);
                submitted = ans;
              },
            ),
          ),
        ),
      ),
    );

    expect(find.text('A'), findsOneWidget);
    expect(find.text('B'), findsOneWidget);
    expect(find.text('C'), findsOneWidget);
    expect(find.text('D'), findsOneWidget);
    expect(find.text('方案二'), findsOneWidget);

    await tester.tap(find.text('方案二'));
    await tester.pump();
    await tester.tap(find.text('提交回答'));
    await tester.pumpAndSettle();

    expect(submitted, 'B. 方案二');
    expect(find.text('已回答'), findsOneWidget);
  });

  testWidgets('Antigravity submits structured choices and only accepts a matching receipt', (tester) async {
    final requests = <Map<String, dynamic>>[];
    final client = BridgeClient(httpClient: MockClient((req) async {
      expect(req.url.path, '/api/v1/agents/antigravity/sessions/test/messages');
      requests.add(jsonDecode(utf8.decode(req.bodyBytes)) as Map<String, dynamic>);
      final id = requests.length == 1 ? 'another' : 'ask:2:example';
      return http.Response(jsonEncode({'answered': true, 'callId': id}), 200);
    }));
    client.setConfig(const PairedHostConfig(
      id: 'test', hostName: 'test', activeEndpoint: 'http://127.0.0.1', endpoints: [], token: 'test',
    ));
    final controller = BridgeController(client: client);
    addTearDown(controller.dispose);
    final session = BridgeSessionSummary.fromJson({'agentId': 'antigravity', 'id': 'test'});
    const block = MessageBlock(
      type: 'user_question', callId: 'ask:2:example',
      questions: [
        UserQuestionItem(question: '颜色', options: ['红', '蓝']),
        UserQuestionItem(question: '水果', options: ['苹果', '梨', '香蕉'], isMultiSelect: true),
      ],
    );
    await tester.pumpWidget(MaterialApp(home: Scaffold(body: SingleChildScrollView(
      child: UserQuestionCard(
        block: block, answered: false,
        onSubmit: (text, answers) async {
          await controller.submitQuestionAnswer(session, block, text, answers);
        },
      ),
    ))));
    Future<void> tap(Finder finder) async {
      await tester.ensureVisible(finder);
      await tester.tap(finder);
      await tester.pumpAndSettle();
    }
    await tap(find.text('蓝'));
    await tap(find.text('香蕉'));
    await tap(find.text('苹果'));
    await tap(find.text('其他 / 自定义输入').last);
    await tester.enterText(find.byType(TextField), '葡萄');
    await tester.pumpAndSettle();
    await tap(find.text('提交回答'));
    expect(requests.single, {
      'questionAnswer': {
        'callId': 'ask:2:example',
        'answers': [
          {'selectedIndices': [1]},
          {'selectedIndices': [0, 2], 'writeInResponse': '葡萄'},
        ],
      },
    });
    expect(find.text('已回答'), findsNothing);
    expect(find.textContaining('未确认'), findsOneWidget);
    await tap(find.text('提交回答'));
    expect(requests.length, 2);
    expect(find.text('已回答'), findsOneWidget);
    expect(find.textContaining('未确认'), findsNothing);

    await controller.submitQuestionAnswer(session,
      const MessageBlock(type: 'user_question', name: 'inline_choices'), 'A. 文本', []);
    expect(requests.last, {'text': 'A. 文本', 'mode': 'queue'});
  });

  test('extractInlineChoiceQuestion detects plain-text ABCD options', () {
    const md = '''
你想先验证哪一项？
A. 语音识别准确率
B. 多会话输入框记忆
C. 互动选择题卡片
D. 自动更新弹窗
''';
    final q = extractInlineChoiceQuestion(md);
    expect(q, isNotNull);
    expect(q!.options.length, 4);
    expect(q.options[0], '语音识别准确率');
    expect(q.options[3], '自动更新弹窗');
  });
}
