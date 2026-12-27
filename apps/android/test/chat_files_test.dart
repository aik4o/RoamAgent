import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:agent_bridge_android/models/bridge_models.dart';
import 'package:agent_bridge_android/models/chat_file.dart';
import 'package:agent_bridge_android/screens/chat_files.dart';
import 'package:agent_bridge_android/screens/slash_commands.dart';
import 'package:agent_bridge_android/services/bridge_client.dart';

void main() {
  test('only initial slash and matching commands open the menu', () {
    for (final text in [
      'hello /',
      '/tmp/image.png',
      '/model gpt',
      'https://example.com',
      '',
    ]) {
      expect(ChatCommand.matches(text, running: false), isEmpty);
    }
    expect(ChatCommand.matches('/perm', running: false), [
      ChatCommand.permissions,
    ]);
    expect(ChatCommand.matches('/', running: true), [ChatCommand.stop]);
  });

  testWidgets('slash picker filters in place on a narrow screen', (
    tester,
  ) async {
    final input = TextEditingController(text: '/');
    addTearDown(input.dispose);
    ChatCommand? picked;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SizedBox(
            width: 280,
            child: SlashCommands(
              controller: input,
              running: false,
              onChoose: (cmd) => picked = cmd,
            ),
          ),
        ),
      ),
    );
    expect(find.text('/model'), findsOneWidget);
    input.text = '/fi';
    await tester.pumpAndSettle();
    await tester.tap(find.text('/file'));
    expect(picked, ChatCommand.file);
  });

  test('local file cards hide host paths and retain surrounding text', () {
    const path = 'file:///C:/a%20b/img(1).png';
    final block = MessageBlock.fromJson({
      'type': 'text',
      'text': '图片\n![描述](<$path>)\n[网址](https://example.org)',
      'files': [
        {'id': 'x', 'name': 'img(1).png', 'target': path},
      ],
    });
    expect(block.files.single.isImage, isTrue);
    expect(block.displayText, isNot(contains('C:')));
    expect(block.displayText, contains('网址'));
    expect(
      PickedChatFile('名字', Uint8List.fromList([1, 2])).encode()['data'],
      'AQI=',
    );
  });

  test('attachment traffic refuses a legacy bearer connection', () async {
    final client = BridgeClient();
    client.setConfig(
      const PairedHostConfig(
        id: 'old',
        hostName: 'old',
        activeEndpoint: 'http://127.0.0.1',
        endpoints: [],
        token: 'test',
        lastConnectedAt: 0,
      ),
    );
    await expectLater(
      client.sendMessage(
        'codex',
        's',
        '',
        files: [PickedChatFile('a.png', Uint8List(1))],
      ),
      throwsA(
        isA<BridgeApiException>().having((e) => e.statusCode, 'status', 403),
      ),
    );
  });

  testWidgets(
    'a file downloads only on explicit save and cancellation stays quiet',
    (tester) async {
      const channel = MethodChannel('agent_bridge/device');
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      int loads = 0;
      MethodCall? save;
      messenger.setMockMethodCallHandler(channel, (call) async {
        save = call;
        return null;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: ChatFileCard(
              file: const ChatFile('x', 'report.txt', 'report.txt'),
              load: (_) async {
                loads++;
                return Uint8List.fromList(utf8.encode('QA'));
              },
            ),
          ),
        ),
      );
      expect(loads, 0);
      await tester.tap(find.byTooltip('保存到手机'));
      await tester.pumpAndSettle();
      expect(loads, 1);
      expect(save?.method, 'saveChatFile');
      expect(save?.arguments['bytes'], utf8.encode('QA'));
      expect(find.textContaining('已保存'), findsNothing);
    },
  );
}
