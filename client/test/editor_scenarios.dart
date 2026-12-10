import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:river/rich_composer.dart';

void editorScenarios() {
  for (final width in [360.0, 768.0, 1440.0]) {
    testWidgets('Markdown renders in the editor at width $width', (
      tester,
    ) async {
      await tester.binding.setSurfaceSize(Size(width, 1000));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final source = TextEditingController();
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: RichComposer(controller: source, compact: false),
          ),
        ),
      );
      const exact =
          '# Heading\n\n**Bold words** and _italic text_ 🫶🏽\n\n- A list\n\n```go\nfmt.Println("River")\n```';
      await tester.enterText(find.byType(TextField), exact);
      await tester.pumpAndSettle();
      final editable = tester.widget<EditableText>(find.byType(EditableText));
      final spans = editable.controller.buildTextSpan(
        context: tester.element(find.byType(EditableText)),
        withComposing: false,
      );
      final styles = <String, TextStyle?>{};
      void record(TextSpan span) {
        if (span.text case final text?) styles[text] = span.style;
        for (final child in span.children ?? const <InlineSpan>[]) {
          if (child is TextSpan) record(child);
        }
      }

      record(spans);
      expect(styles['Bold words']?.fontWeight, FontWeight.bold);
      expect(styles['italic text']?.fontStyle, FontStyle.italic);
      expect(styles['**']?.color, Colors.transparent);
      expect(spans.toPlainText(), exact);
      expect(source.text, exact);
      expect(find.text('Preview'), findsNothing);
      expect(find.byTooltip('Bold'), findsNothing);
      source.clear();
      await tester.pump();
      expect(editable.controller.text, isEmpty);
      await tester.pumpWidget(const SizedBox());
      source.dispose();
    });
  }

  testWidgets('extended Markdown stays editable and never fetches embeds', (
    tester,
  ) async {
    const draft =
        '![private](file:///secret)\n\n| A | B |\n|---|---|\n| 1 | 2 |';
    final source = TextEditingController(text: draft);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(body: RichComposer(controller: source, compact: false)),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.byType(EditableText), findsOneWidget);
    expect(find.byType(Image), findsNothing);
    expect(source.text, draft);
    await tester.pumpWidget(const SizedBox());
    source.dispose();
  });

  testWidgets(
    'form validation and character limit apply to the inline editor',
    (tester) async {
      final source = TextEditingController(text: 'Keep');
      final form = GlobalKey<FormState>();
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Form(
              key: form,
              child: RichComposer(
                controller: source,
                maxLength: 12,
                validator: (value) =>
                    value?.isEmpty == true ? 'Write a message' : null,
              ),
            ),
          ),
        ),
      );
      await tester.enterText(
        find.byType(TextField),
        'Keep this text below twelve characters',
      );
      expect(source.text.characters.length, 12);
      source.clear();
      expect(form.currentState!.validate(), isFalse);
      await tester.pumpAndSettle();
      expect(find.text('Write a message'), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
      source.dispose();
    },
  );

  testWidgets('formatting shortcuts and submit preserve Markdown source', (
    tester,
  ) async {
    final source = TextEditingController(text: 'Selected');
    var submits = 0;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: RichComposer(controller: source, onSubmit: () => submits++),
        ),
      ),
    );
    final editor = tester.widget<EditableText>(find.byType(EditableText));
    editor.focusNode.requestFocus();
    editor.controller.selection = const TextSelection(
      baseOffset: 0,
      extentOffset: 8,
    );
    await tester.pumpAndSettle();
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyB);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await tester.pumpAndSettle();
    expect(source.text, '**Selected**');
    expect(submits, 1);
    await tester.pumpWidget(const SizedBox());
    source.dispose();
  });
}
