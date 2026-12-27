import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:agent_bridge_android/models/model_groups.dart';
import 'package:agent_bridge_android/models/session_options.dart';
import 'package:agent_bridge_android/screens/session_options_sheet.dart';

void main() {
  Map<String, dynamic> row(
    String id,
    String label, [
    String provider = 'antigravity',
  ]) => {'model': id, 'provider': provider, 'label': label};

  final options = SessionOptions.fromJson({
    'models': [
      row('carbon', 'Orchestrator (Carbon)'),
      row('opaque90', 'Claude Opus 5.5 (Low)'),
      row('opaque40', 'Claude Opus 5.5 (Medium)'),
      row('opaque15', 'Claude Opus 5.5 (High)'),
      {
        ...row('astra', 'GPT-6.3-Astra', 'codex'),
        'efforts': [
          'low',
          'medium',
          'high',
          'xhigh',
          'max',
          'ultra',
          'persistent',
        ],
        'defaultEffort': 'medium',
        'supportsPersistent': true,
        'supportsFast': true,
      },
    ],
    'current': {'model': 'opaque40', 'provider': 'antigravity'},
  });

  test('group only variants with unambiguous provider and model routes', () {
    final data = SessionOptions.fromJson({
      'models': [
        row('a/1', 'Nova (XHigh)'),
        row('a/2', 'Nova (Max)'),
        row('b/1', 'Nova (High)'),
        row('a/3', 'Nova (Low)', 'other'),
        row('c', 'Solo Max'),
        row('c', 'Solo Max'),
        row('f1', 'M (High)'),
        row('f2', 'M (High)'),
        row('f3', 'M (Low)'),
      ],
    });
    final groups = ModelGroup.group(data.models);
    expect(groups.map((g) => g.label), [
      'Nova',
      'Nova (High)',
      'Nova (Low)',
      'Solo Max',
      'M (High)',
      'M (High)',
      'M (Low)',
    ]);
    expect(groups.first.levels.keys, ['xhigh', 'max']);
    expect(groups.first.levels['max']!.value, 'a/2');
  });

  test(
    'explicit effort is part of the receipt and unavailable on old catalogs',
    () {
      final model = ModelGroup.group(options.models).last;
      final choice = model.levels['xhigh']!;
      expect(choice.matches(model.levels['max']), isFalse);
      expect(choice.matchesReceipt({'selected': model.model.request}), isFalse);
      expect(
        choice.matchesReceipt({'selected': model.levels['max']!.request}),
        isFalse,
      );
      expect(choice.matchesReceipt({'selected': choice.request}), isTrue);
      final old = SessionOptions.fromJson({
        'models': [row('astra', 'Astra', 'codex')],
      });
      expect(ModelGroup.group(old.models).single.levels, isEmpty);
      expect(old.models.single.request, {
        'provider': 'codex',
        'model': 'astra',
      });
    },
  );

  Future<void> show(
    WidgetTester tester,
    List<SessionChoice> calls, {
    SessionChoice? draft,
  }) async {
    tester.view.physicalSize = const Size(360, 760);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SessionOptionsSheet(
            title: '新对话',
            load: () async => options,
            draft: {OptionKind.model: ?draft},
            select: (item) async {
              calls.add(item);
              return false;
            },
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  testWidgets(
    'one model row, separate effort control and exact Antigravity ID',
    (tester) async {
      final calls = <SessionChoice>[];
      await show(tester, calls);
      expect(find.text('Claude Opus 5.5'), findsOneWidget);
      expect(find.textContaining('(Low)'), findsNothing);
      expect(find.text('Orchestrator (Carbon)'), findsOneWidget);
      expect(find.text('中'), findsOneWidget);
      await tester.tap(find.text('思考强度'));
      await tester.pumpAndSettle();
      expect(find.text('最大'), findsNothing);
      await tester.tap(find.text('高'));
      await tester.pumpAndSettle();
      expect(calls.single.request, {
        'provider': 'antigravity',
        'model': 'opaque15',
      });
      expect(find.text('高'), findsOneWidget);
      await tester.tap(find.text('权限'));
      await tester.pumpAndSettle();
      expect(find.text('思考强度'), findsNothing);
    },
  );

  testWidgets(
    'no request on cancel, switch native effort without changing the model',
    (tester) async {
      final calls = <SessionChoice>[];
      await show(tester, calls);
      await tester.tap(find.text('GPT-6.3-Astra'));
      await tester.pumpAndSettle();
      expect(find.text('持续'), findsOneWidget);
      expect(find.text('Fast'), findsOneWidget);
      expect(find.byType(ChoiceChip), findsNWidgets(6));
      expect(find.textContaining('档思考强度'), findsNothing);
      await tester.tap(find.text('持续'));
      await tester.pumpAndSettle();
      expect(calls, isEmpty);
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(calls, isEmpty);
      expect(find.text('中'), findsOneWidget);
      await tester.tap(find.text('GPT-6.3-Astra'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('极高'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('应用'));
      await tester.pumpAndSettle();
      expect(calls.single.request, {
        'provider': 'codex',
        'model': 'astra',
        'effort': 'xhigh',
        'persistent': false,
        'fast': false,
      });
      await tester.tap(find.text('思考强度'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('最大'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('应用'));
      await tester.pumpAndSettle();
      expect(calls.last.request, {
        'provider': 'codex',
        'model': 'astra',
        'effort': 'max',
        'persistent': false,
        'fast': false,
      });
      expect(find.text('最大'), findsOneWidget);
    },
  );

  testWidgets('high, persistent and Fast apply together and restore independently', (tester) async {
    final calls = <SessionChoice>[];
    await show(tester, calls);
    await tester.tap(find.text('GPT-6.3-Astra'));
    await tester.pumpAndSettle();
    for (final label in ['高', '持续', 'Fast']) {
      await tester.tap(find.text(label));
      await tester.pumpAndSettle();
    }
    expect(calls, isEmpty);
    expect(find.text('持续运行，关闭后恢复「高」'), findsOneWidget);
    await tester.tap(find.text('应用'));
    await tester.pumpAndSettle();
    expect(calls.single.request, {
      'model': 'astra', 'provider': 'codex', 'effort': 'high',
      'persistent': true, 'fast': true,
    });
    expect(calls.single.matchesReceipt({'selected': calls.single.request}), isTrue);
    expect(calls.single.matchesReceipt({'selected': {...calls.single.request, 'fast': false}}), isFalse);
    expect(find.text('高 · 持续 · Fast'), findsOneWidget);
    await tester.tap(find.text('思考强度'));
    await tester.pumpAndSettle();
    expect(tester.widget<ChoiceChip>(find.widgetWithText(ChoiceChip, '高')).selected, isTrue);
    await tester.tap(find.text('持续'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('应用'));
    await tester.pumpAndSettle();
    expect(calls.last.request, {...calls.first.request, 'persistent': false});
    await tester.tap(find.text('Claude Opus 5.5'));
    await tester.pumpAndSettle();
    expect(find.byType(SwitchListTile), findsNothing);
  });

  test('legacy persistent is a switch even when the hub only accepts effort', () {
    final data = SessionOptions.fromJson({
      'models': [
        {...row('astra', 'Astra', 'codex'), 'efforts': ['high','persistent']},
      ],
      'current': {'provider':'codex','model':'astra','effort':'persistent'},
    });
    final group = ModelGroup.group(data.models).single;
    expect(group.levels.keys, ['high']);
    expect(group.supportsPersistent, isTrue);
    expect(data.model!.persistent, isTrue);
    final legacy = group.configured('high', persistent:true, fast:false);
    expect(legacy.request, {'provider':'codex','model':'astra','effort':'persistent'});
    expect(legacy.matchesReceipt({'selected': legacy.request}), isTrue);
    expect(group.configured('high', persistent:false, fast:false).request['effort'], 'high');
  });

  testWidgets(
    'restore pending effort and clear it when choosing a plain model',
    (tester) async {
      final calls = <SessionChoice>[];
      await show(
        tester,
        calls,
        draft: ModelGroup.group(options.models).last.levels['ultra'],
      );
      expect(find.text('超高'), findsOneWidget);
      await tester.tap(find.text('Orchestrator (Carbon)'));
      await tester.pumpAndSettle();
      expect(find.text('思考强度'), findsNothing);
      expect(calls.single.request, {
        'provider': 'antigravity',
        'model': 'carbon',
      });
    },
  );
}
