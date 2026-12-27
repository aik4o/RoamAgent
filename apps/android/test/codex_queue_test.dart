import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:agent_bridge_android/models/bridge_models.dart';
import 'package:agent_bridge_android/models/chat_file.dart';
import 'package:agent_bridge_android/services/bridge_client.dart';
import 'package:agent_bridge_android/services/bridge_controller.dart';

class _Writer extends BridgeClient {
  final attempts = <bool>[];
  int reads = 0;
  int? failure = 412;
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
    onQueued?.call();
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
