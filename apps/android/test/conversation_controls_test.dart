import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:agent_bridge_android/screens/conversation_controls.dart';

void main() {
  testWidgets(
    'editing expands the composer without replacing the IME or losing selection',
    (tester) async {
      final input = TextEditingController();
      final focus = FocusNode();
      addTearDown(input.dispose);
      addTearDown(focus.dispose);
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SizedBox(
              width: 315,
              child: ValueListenableBuilder(
                valueListenable: input,
                builder: (context, value, _) => ConversationComposer(
                  expanded: value.text.isNotEmpty,
                  attach: const Icon(Icons.add),
                  voice: const Icon(Icons.mic),
                  send: const Icon(Icons.send),
                  editor: TextField(
                    controller: input,
                    focusNode: focus,
                    minLines: 1,
                    maxLines: 5,
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      final field = find.byType(TextField);
      final send = find.byIcon(Icons.send);
      final small = tester.getSize(field).width;
      expect(
        tester.getCenter(send).dy,
        lessThanOrEqualTo(tester.getBottomLeft(field).dy),
      );
      await tester.showKeyboard(field);
      const editing = TextEditingValue(
        text: 'ni',
        selection: TextSelection.collapsed(offset: 2),
        composing: TextRange(start: 0, end: 2),
      );
      tester.testTextInput.updateEditingValue(editing);
      await tester.pump();
      expect(input.value, editing);
      expect(focus.hasFocus, isTrue);
      expect(tester.getSize(field).width, greaterThan(small));
      for (final icon in [Icons.add, Icons.mic, Icons.send]) {
        expect(
          tester.getCenter(find.byIcon(icon)).dy,
          greaterThan(tester.getBottomLeft(field).dy),
        );
      }
      await tester.enterText(field, '');
      await tester.pump();
      expect(tester.getSize(field).width, small);
      expect(focus.hasFocus, isTrue);
      expect(tester.takeException(), isNull);
    },
  );
  testWidgets(
    'header sheet reveals the full title, host, agent, project and path',
    (tester) async {
      final title = List.filled(14, '完整对话标题').join();
      final path = 'D:/Code/${List.filled(25, 'Project').join()}';
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SizedBox(
              width: 280,
              height: 380,
              child: ConversationDetails(
                title: title,
                host: 'Test host',
                project: 'Current project',
                software: 'Claude Code',
                path: path,
                allowSwitch: true,
                allowOptions: false,
              ),
            ),
          ),
        ),
      );
      for (final text in [
        title,
        'Test host',
        'Claude Code',
        'Current project',
        path,
      ]) {
        expect(find.text(text), findsOneWidget);
      }
      for (final label in ['模型与思考强度', '对话权限']) {
        final row = find.widgetWithText(ListTile, label);
        await tester.ensureVisible(row);
        expect(tester.widget<ListTile>(row).enabled, isFalse);
      }
      expect(find.text('切换'), findsNWidgets(2));
      expect(tester.takeException(), isNull);
    },
  );
}
