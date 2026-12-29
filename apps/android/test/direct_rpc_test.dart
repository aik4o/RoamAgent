import 'dart:async';
import 'dart:convert';

import 'package:agent_bridge_android/services/direct_rpc.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('agent_bridge/rtc');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  const duration = Duration(seconds: 2);
  const base = '/api/v1/agents/codex/sessions';

  test('only public HTTPS hosts and short chat writes qualify', () {
    expect(DirectRpc.eligible('https://hub.example.com'), isTrue);
    for (final host in [
      'http://hub.example.com',
      'https://127.0.0.1:19528',
      'https://10.0.0.2',
      'https://[::1]',
      'https://office.local',
      'https://test.ts.net',
    ]) {
      expect(DirectRpc.eligible(host), isFalse);
    }
    expect(DirectRpc.supports('POST', base), isTrue);
    expect(DirectRpc.supports('POST', '$base/id/messages'), isTrue);
    expect(DirectRpc.supports('GET', '$base/id/messages'), isFalse);
    expect(DirectRpc.supports('POST', '$base/id/attachments'), isFalse);
    expect(DirectRpc.supports('POST', '$base/id/cancel'), isFalse);
  });

  late DirectRpc direct;
  late List<MethodCall> calls;
  late Completer<bool> proof;
  late String epoch;
  late List<String> signals;
  setUp(() {
    calls = [];
    signals = [];
    proof = Completer<bool>();
    direct = DirectRpc(
      signal: (m) => signals.add(m['type']),
      probe: (_) => proof.future,
      changed: () {},
    );
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'start') epoch = call.arguments['id'];
      calls.add(call);
      return true;
    });
  });
  tearDown(() {
    direct.close();
    messenger.setMockMethodCallHandler(channel, null);
  });
  Future<void> event(String type, {String? token, String? data}) async {
    await messenger.handlePlatformMessage(
      channel.name,
      channel.codec.encodeMethodCall(
        MethodCall(type, {'id': token ?? epoch, 'data': data}),
      ),
      (_) {},
    );
    await Future<void>.delayed(Duration.zero);
  }

  test(
    'no waiting before verification, no stale peer, single ordered response',
    () async {
      await direct.start();
      await event('open', token: 'obsolete');
      expect(
        await direct.trySend('k', 'sealed', duration, checking: true),
        isNull,
      );
      await event('open');
      expect(await direct.trySend('k', 'sealed', duration), isNull);
      proof.complete(true);
      await Future<void>.delayed(Duration.zero);
      expect(direct.ready, isTrue);
      expect(await direct.trySend('k', 'x' * 12289, duration), isNull);
      final response = direct.trySend('k', 'sealed', duration);
      expect(await direct.trySend('k', 'another', duration), isNull);
      final sent = calls.where((c) => c.method == 'send').single;
      final id = jsonDecode(sent.arguments['data'])['id'];
      direct.accept({
        'type': 'rtc.result',
        'id': id - 1,
        'epk': 'wrong',
        'body': 'old',
      });
      await event(
        'message',
        data: jsonEncode({
          'type': 'rtc.result',
          'id': id,
          'epk': 'reply',
          'body': 'current',
        }),
      );
      expect((await response)?.body, 'current');
      await event('closed', token: 'obsolete');
      expect(direct.ready, isTrue);
    },
  );
  test(
    'failed probe keeps the original route available without a business submission',
    () async {
      await direct.start();
      proof.complete(false);
      await event('open');
      expect(direct.ready, isFalse);
      expect(await direct.trySend('k', 'sealed', duration), isNull);
      expect(calls.where((c) => c.method == 'send'), isEmpty);
      expect(signals, ['rtc.close']);
    },
  );
  test(
    'disconnect after native submission reports uncertainty and never resubmits',
    () async {
      await direct.start();
      proof.complete(true);
      await event('open');
      final check = expectLater(
        direct.trySend('k', 'sealed', duration),
        throwsStateError,
      );
      await event('closed');
      await check;
      expect(await direct.trySend('k', 'later', duration), isNull);
      expect(calls.where((c) => c.method == 'send'), hasLength(1));
    },
  );
}
