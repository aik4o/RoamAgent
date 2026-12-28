import 'package:agent_bridge_android/models/bridge_models.dart';
import 'package:agent_bridge_android/services/conversation_alerts.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  const target = (host: 'pc', agent: 'codex', session: 'one', parent: null);
  const side = (host: 'pc', agent: 'codex', session: 'two', parent: 'one');
  late ConversationAlerts alerts;
  late List<(AlertTarget, AlertKind)> events;

  setUp(() {
    events = [];
    alerts = ConversationAlerts()..onAlert = (t, k) => events.add((t, k));
  });
  tearDown(() => alerts.reset());

  test('tap contains only the conversation address', () {
    expect(parseTarget(encodeTarget(side)), side);
    expect(parseTarget(encodeTarget(target)), target);
    for (final raw in [null, '', '{}', '[]', '["","codex","id",null]', '["pc","a","id",4]']) {
      expect(parseTarget(raw), isNull);
    }
  });

  testWidgets('initial and repeated idle rows stay silent, one completion per turn', (tester) async {
    alerts.status(target, false);
    await tester.pump(const Duration(seconds: 1));
    expect(events, isEmpty);
    alerts.status(target, true);
    alerts.status(target, false);
    alerts.status(target, false);
    await tester.pump(const Duration(seconds: 1));
    expect(events, [(target, AlertKind.completed)]);
    alerts.status(target, true);
    alerts.status(target, false);
    alerts.interrupt(target);
    alerts.interrupt(target);
    await tester.pump(const Duration(seconds: 1));
    expect(events.last, (target, AlertKind.interrupted));
    expect(events, hasLength(2));
  });

  testWidgets('desktop and direct reports coalesce, another turn alerts again', (tester) async {
    alerts.result(target, 'turn1', interrupted: false);
    await tester.pump(const Duration(seconds: 1));
    alerts.result(target, 'turn1', interrupted: false);
    alerts.result(target, 'turn2', interrupted: true);
    alerts.result(target, 'turn2', interrupted: true);
    await tester.pump(const Duration(seconds: 1));
    expect(events, [(target, AlertKind.completed), (target, AlertKind.interrupted)]);
  });

  testWidgets('pending questions and approvals do not become successful turns', (tester) async {
    alerts.status(target, true);
    alerts.status(side, true);
    alerts.approval(side, 'a');
    alerts.approval(side, 'a');
    alerts.question(target, 'q');
    alerts.message(target, const BridgeMessage(seq: 1, time: 1, role: 'assistant', blocks: [
      MessageBlock(type: 'user_question', callId: 'q'),
      MessageBlock(type: 'user_question', callId: 'done', answered: true),
    ]));
    alerts.status(target, false);
    alerts.status(side, false);
    await tester.pump(const Duration(seconds: 1));
    expect(events, [(side, AlertKind.approval), (target, AlertKind.question)]);
    alerts.message(target, const BridgeMessage(seq: 2, time: 2, role: 'assistant',
        blocks: [], interrupted: true));
    expect(events.last, (target, AlertKind.interrupted));
  });

  testWidgets('forgetting a host or removing a row cancels pending notices', (tester) async {
    alerts.status(target, true);
    alerts.status(target, false);
    alerts.remove(target);
    alerts.status(side, true);
    alerts.status(side, false);
    alerts.reset();
    await tester.pump(const Duration(seconds: 1));
    expect(events, isEmpty);
  });
}
