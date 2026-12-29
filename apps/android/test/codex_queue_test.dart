import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:agent_bridge_android/models/bridge_models.dart';
import 'package:agent_bridge_android/models/chat_file.dart';
import 'package:agent_bridge_android/services/bridge_client.dart';
import 'package:agent_bridge_android/services/bridge_controller.dart';

class _Writer extends BridgeClient {
  String? previous;
  final attempts = <bool>[];
  int reads = 0;
  int? failure = 412;
  bool queued = true;
  @override
  bool get hasE2ee => true;

  @override
  Future<MessagesPage> fetchMessagesPage(
    String agentId,
    String sessionId, {
    int? beforeSeq,
    int limit = 25,
  }) async {
    reads++;
    return MessagesPage(
      sessionId: sessionId,
      cursor: 0,
      hasMore: false,
      messages: [
        if (previous != null)
          BridgeMessage(
            seq: 0,
            time: 97,
            role: 'user',
            blocks: [MessageBlock(type: 'text', text: previous!)],
          ),
        if (reads > 1)
          const BridgeMessage(
            seq: 1,
            time: 98,
            role: 'assistant',
            blocks: [MessageBlock(type: 'text', text: 'earlier reply')],
          ),
        if (reads > 2)
          const BridgeMessage(
            seq: 2,
            time: 99,
            role: 'user',
            blocks: [MessageBlock(type: 'text', text: 'text')],
          ),
        if (reads > 2)
          const BridgeMessage(
            seq: 3,
            time: 100,
            role: 'assistant',
            blocks: [MessageBlock(type: 'text', text: 'reply')],
          ),
      ],
    );
  }

  @override
  Future<BridgeSessionSummary?> sendMessage(
    String agentId,
    String sessionId,
    String text, {
    String mode = 'queue',
    List<PickedChatFile> files = const [],
    bool confirmDesktopSettings = false,
    void Function()? onQueued,
  }) async {
    attempts.add(confirmDesktopSettings);
    if (failure != null && !confirmDesktopSettings) {
      throw BridgeApiException(failure!, 'occupied');
    }
    if (queued) onQueued?.call();
    return null;
  }
}

class _Controller extends BridgeController {
  _Controller(BridgeClient api) : super(client: api);
  @override
  Future<void> connect({bool manual = false}) async {}
}

void main() {
  final session = BridgeSessionSummary.fromJson({
    'id': 'one',
    'agentId': 'codex',
    'title': 'test',
  });
  test('a new blank Codex session can send before any history request, normal opens still read', () async {
    final api = _Writer()..failure = null;
    final c = _Controller(api);
    final empty = session.copyWith(blank: true);
    await c.openForFirstPrompt(empty, limit: 25);
    var queued = false;
    await c.sendMessage(empty, 'text', onQueued: () => queued = true);
    expect(api.attempts, [false]);
    expect(queued, isTrue);
    expect(api.reads, 0);
    await c.openSession(empty);
    expect(api.reads, 1);
    await c.openForFirstPrompt(session, limit: 25);
    expect(api.reads, 2);
    await c.openForFirstPrompt(BridgeSessionSummary.fromJson({
      'id': 'other', 'title': 'other', 'agentId': 'deepseek-harness', 'blank': true,
    }), limit: 25);
    expect(api.reads, 3);
    c.dispose();
  });
  for (final leave in [false, true]) {
    testWidgets('accepted first message before subscription recovers from history (leave=$leave)', (tester) async {
      SharedPreferences.setMockInitialValues({});
      final api = _Writer()
        ..failure = null
        ..queued = false;
      final c = _Controller(api);
      await c.connectToSavedHost(const PairedHostConfig(
        id: 'test', hostName: 'test', activeEndpoint: 'http://localhost', endpoints: [], token: '',
      ));
      final empty = session.copyWith(blank: true);
      await c.openForFirstPrompt(empty, limit: 25);
      await c.sendMessage(empty, 'text', onQueued: () => fail('not queued'));
      expect(api.reads, 0);
      expect(c.messagesFor('one'), isEmpty);
      expect(c.displayMessages(empty).single.blocks.single.text, 'text');
      if (leave) c.closeSession(empty);
      if (leave) expect(c.displayMessages(empty), isEmpty);
      await tester.pump(const Duration(milliseconds: 500));
      expect(api.reads, leave ? 0 : 1);
      await tester.pump(const Duration(seconds: 20));
      expect(api.attempts, [false]);
      expect(api.reads, leave ? 0 : 3);
      expect(c.messagesFor('one').where((m) => m.role == 'user').length, leave ? 0 : 1);
      expect(c.displayMessages(empty).where((m) => m.role == 'user').length, leave ? 0 : 1);
      c.dispose();
    });
  }
  testWidgets('first queued check starts within half a second without resubmitting', (tester) async {
    SharedPreferences.setMockInitialValues({});
    final api = _Writer()..failure = null;
    final c = _Controller(api);
    await c.connectToSavedHost(const PairedHostConfig(
      id: 'test', hostName: 'test', activeEndpoint: 'http://localhost', endpoints: [], token: '',
    ));
    await c.openSession(session);
    await c.sendMessage(session, 'text');
    await tester.pump(const Duration(milliseconds: 500));
    expect(api.reads, 2);
    expect(api.attempts, [false]);
    c.closeSession(session);
    await tester.pump(const Duration(seconds: 4));
    expect(api.reads, 2);
    c.dispose();
  });
  testWidgets(
    'only an explicit answer permits inheriting desktop settings and the queued reply refreshes',
    (tester) async {
      final client = _Writer();
      SharedPreferences.setMockInitialValues({});
      final c = _Controller(client);
      await c.connectToSavedHost(
        const PairedHostConfig(
          id: 'test',
          hostName: 'test',
          activeEndpoint: 'http://localhost',
          endpoints: [],
          token: 'test',
        ),
      );
      await c.openSession(session);
      var notices = 0;
      await c.sendMessage(
        session,
        'text',
        confirmDesktopSettings: () async => true,
        onQueued: () => notices++,
      );
      expect(client.attempts, [false, true]);
      expect(notices, 1);
      expect(c.messagesFor(session.id), isEmpty);
      await tester.pump(const Duration(seconds: 3));
      expect(c.messagesFor(session.id).last.blocks.first.text, 'earlier reply');
      await tester.pump(const Duration(seconds: 3));
      expect(c.messagesFor(session.id).last.blocks.first.text, 'reply');
      c.dispose();
    },
  );
  for (final previous in ['another request', 'text with more words', 'text']) {
    testWidgets('queued text after "$previous" waits for its own reply', (tester) async {
      SharedPreferences.setMockInitialValues({});
      final client = _Writer()
        ..previous = previous
        ..failure = null;
      final c = _Controller(client);
      await c.connectToSavedHost(const PairedHostConfig(
        id: 'test', hostName: 'test', activeEndpoint: 'http://localhost',
        endpoints: [], token: '',
      ));
      await c.openSession(session);
      expect(c.messagesFor(session.id).single.blocks.first.text, previous);
      await c.sendMessage(session, 'text');
      await tester.pump(const Duration(seconds: 3));
      expect(c.messagesFor(session.id).last.blocks.first.text, 'earlier reply');
      await tester.pump(const Duration(seconds: 3));
      expect(c.messagesFor(session.id).last.blocks.first.text, 'reply');
      await tester.pump(const Duration(seconds: 3));
      expect(client.reads, 3);
      expect(client.attempts, [false]);
      c.dispose();
    });
  }
  test(
    'cancel, changed target and unrelated errors never submit again',
    () async {
      for (final scenario in ['cancel', 'close', 'error']) {
        final client = _Writer();
        final c = BridgeController(client: client);
        await c.openSession(session);
        if (scenario == 'error') client.failure = 409;
        var dialogs = 0;
        await expectLater(
          c.sendMessage(
            session,
            'test',
            confirmDesktopSettings: () async {
              dialogs++;
              if (scenario == 'close') c.closeSession(session);
              return scenario != 'cancel';
            },
          ),
          throwsA(anything),
        );
        expect(dialogs, scenario == 'error' ? 0 : 1);
        expect(client.attempts, [false]);
        c.dispose();
      }
    },
  );
  testWidgets(
    'a normal queue receipt needs no permission change and closing stops refresh',
    (tester) async {
      final client = _Writer()..failure = null;
      final c = BridgeController(client: client);
      await c.openSession(session);
      await c.sendMessage(
        session,
        'test',
        confirmDesktopSettings: () async => fail('unexpected dialog'),
      );
      c.closeSession(session);
      await tester.pump(const Duration(seconds: 5));
      expect(client.attempts, [false]);
      expect(client.reads, 1);
      c.dispose();
    },
  );
}
