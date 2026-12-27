import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:agent_bridge_android/models/bridge_models.dart';
import 'package:agent_bridge_android/models/session_options.dart';
import 'package:agent_bridge_android/screens/session_options_sheet.dart';
import 'package:agent_bridge_android/services/bridge_client.dart';

void main() {
  final options = SessionOptions.fromJson({
    'models': [
      {'model': 'alpha', 'provider': 'a', 'label': 'Alpha'},
      {'model': 'alpha', 'provider': 'b', 'label': 'Beta'},
    ],
    'current': {'provider': 'a', 'model': 'alpha'},
    'permissions': [
      {'value': 'read-only', 'name': '只读'},
      {'value': 'custom', 'name': '自定义'},
      {'value': 'workspace-write', 'name': '项目内写入'},
    ],
    'permission': 'read-only',
    'modelDeferred': true,
  });

  test(
    'model routes and permission receipts must match the requested selection',
    () {
      expect(options.permissions, hasLength(2));
      expect(options.models.last.matches(options.model), false);
      expect(
        options.models.first.matchesReceipt({
          'selected': options.models.last.request,
        }),
        false,
      );
      expect(
        options.permissions.first.matchesReceipt({'preset': 'read-only'}),
        true,
      );
      expect(
        options.permissions.first.matchesReceipt({'preset': 'other'}),
        false,
      );
    },
  );

  test('permission updates never use legacy bearer transport', () async {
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
      client.selectOption('codex', 'session', options.permissions.first),
      throwsA(
        isA<BridgeApiException>().having((e) => e.statusCode, 'status', 403),
      ),
    );
  });

  testWidgets(
    'switching model and confirming a permission affects only the chosen option',
    (tester) async {
      tester.view.physicalSize = const Size(360, 760);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final calls = <SessionChoice>[];
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SessionOptionsSheet(
              title: 'host · test',
              load: () async => options,
              select: (option) async {
                calls.add(option);
                return false;
              },
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('Beta'));
      await tester.pumpAndSettle();
      expect(calls.single.provider, 'b');
      expect(find.textContaining('从手机下一条消息起生效'), findsOneWidget);
      await tester.tap(find.text('权限'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('项目内写入'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();
      expect(calls, hasLength(1));
      await tester.tap(find.text('项目内写入'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('确认切换'));
      await tester.pumpAndSettle();
      expect(calls.last.request, {
        'preset': 'workspace-write',
        'confirmed': true,
      });
      expect(calls, hasLength(2));
      expect(find.text('已切换为「项目内写入」'), findsOneWidget);
    },
  );

  testWidgets('only a verified owner receipt overrides deferred status', (tester) async {
    await tester.pumpWidget(MaterialApp(home: Scaffold(body: SessionOptionsSheet(
      title: 'Codex',
      load: () async => options,
      select: (_) async => true,
    ))));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Beta'));
    await tester.pumpAndSettle();
    expect(find.textContaining('已同步到电脑原对话'), findsOneWidget);
    expect(find.textContaining('已暂存'), findsNothing);
  });

  testWidgets('failed requests keep the previous model selected', (
    tester,
  ) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SessionOptionsSheet(
            title: 'test',
            load: () async => options,
            select: (_) async => throw Exception('拒绝切换'),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Beta'));
    await tester.pumpAndSettle();
    expect(find.textContaining('拒绝切换'), findsOneWidget);
    expect(
      tester.widget<ListTile>(find.widgetWithText(ListTile, 'Alpha')).selected,
      isTrue,
    );
  });
}
