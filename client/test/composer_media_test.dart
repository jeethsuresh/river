import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:river/api.dart';
import 'package:river/composer_attachments.dart';
import 'package:river/composer_media_download.dart';
import 'package:river/content_widgets.dart';
import 'package:river/rich_composer.dart';
import 'package:river/share_destination.dart';

Uint8List hex(String source) => Uint8List.fromList([
  for (var i = 0; i < source.length; i += 2)
    int.parse(source.substring(i, i + 2), radix: 16),
]);

class ShareApi extends RiverApi {
  ShareApi() : super(live: false) {
    user = {'sub': 'alice', 'username': 'Alice'};
    groups = [
      {
        'id': 'chat',
        'name': 'Project chat',
        'membership': 'join',
        'kind': 'group',
      },
    ];
  }

  @override
  String? messageWire(String id) => '!chat:example.org';

  @override
  bool encrypted(String id) => true;
}

class StickerApi extends RiverApi {
  StickerApi() : super(live: false);
  final uploads = <ComposerFile>[];

  @override
  bool get matrixConnected => true;

  @override
  Future<Json> uploadComposerFile(
    ComposerFile file, {
    required bool encrypted,
  }) async {
    expect(encrypted, isFalse);
    uploads.add(file);
    return {'url': 'mxc://gravitas.cool/cat'};
  }
}

final image = base64Decode(
  'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVQIHWP4z8DwHwAFgAI/ScLbtAAAAABJRU5ErkJggg==',
);

void main() {
  test('Matrix v2 files verify against ciphertext before decrypting', () {
    final key = hex(
      '603deb1015ca71be2b73aef0857d77811f352c073b6108d72d9810a30914dff4',
    );
    final iv = hex('f0f1f2f3f4f5f6f7f8f9fafbfcfdfeff');
    final ciphertext = hex('601ec313775789a5b7a7f504bbf3d228');
    final descriptor = <String, dynamic>{
      'key': {'alg': 'A256CTR', 'k': base64Url.encode(key)},
      'iv': base64.encode(iv),
      'hashes': {'sha256': attachmentHash(ciphertext)},
      'v': 'v2',
    };
    expect(
      decryptComposerMedia(descriptor, ciphertext),
      hex('6bc1bee22e409f96e93d7e117393172a'),
    );
    ciphertext[0] = 0;
    expect(
      () => decryptComposerMedia(descriptor, ciphertext),
      throwsFormatException,
    );
  });

  test(
    'attachments round-trip in post bodies and fenced code stays literal',
    () {
      final content = {
        'body': 'Report [v2].pdf',
        'msgtype': 'm.file',
        'file': {'url': 'mxc://gravitas.cool/someFile'},
      };
      final link = composerFileMarkdown(content, sticker: false);
      expect(composerFileFromMarkdown(link), content);
      final chunks = RichBody(
        'Before\n\n```\n$link\n```\n\n$link\n\nAfter',
      ).blocks;
      expect(chunks.whereType<Json>().single, content);
      expect(chunks.first, contains(link));
    },
  );

  testWidgets('the text menu copies and pastes Markdown without attachments', (
    tester,
  ) async {
    String? clipboard;
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') {
        clipboard = (call.arguments as Map)['text'] as String;
      } else if (call.method == 'Clipboard.getData') {
        return {'text': clipboard};
      } else if (call.method == 'Clipboard.hasStrings') {
        return {'value': clipboard?.isNotEmpty == true};
      }
      return null;
    });
    final draft = TextEditingController(text: '**copy**');
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(body: RichComposer(controller: draft)),
      ),
    );
    final field = find.byType(EditableText);
    await tester.showKeyboard(field);
    final state = tester.state<EditableTextState>(field);
    final editor = tester.widget<EditableText>(field).controller;
    editor.value = const TextEditingValue(
      text: '**copy**',
      selection: TextSelection(baseOffset: 0, extentOffset: 8),
    );
    expect(state.showToolbar(), isTrue);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Copy'));
    await tester.pumpAndSettle();
    expect(clipboard, '**copy**');

    editor.value = const TextEditingValue(
      text: 'New: ',
      selection: TextSelection.collapsed(offset: 5),
    );
    expect(state.showToolbar(), isTrue);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Paste'));
    await tester.pumpAndSettle();
    expect(draft.text, 'New: **copy**');
    await tester.pumpWidget(const SizedBox());
    draft.dispose();
  }, variant: const TargetPlatformVariant({TargetPlatform.android}));

  testWidgets(
    'keyboard paste uses the normal text field when no files are copied',
    (tester) async {
      final messenger = tester.binding.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(
        const MethodChannel('pasteboard'),
        (call) async => call.method == 'files' ? <String>[] : null,
      );
      messenger.setMockMethodCallHandler(
        SystemChannels.platform,
        (call) async =>
            call.method == 'Clipboard.getData' ? {'text': '**text**'} : null,
      );
      final draft = TextEditingController();
      final files = AttachmentDraft();
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: RichComposer(controller: draft, attachments: files),
          ),
        ),
      );
      final field = find.byType(TextField);
      await tester.enterText(field, 'Before Replace');
      tester.widget<TextField>(field).controller!.selection =
          const TextSelection(baseOffset: 7, extentOffset: 14);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyV);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pumpAndSettle();
      expect(draft.text, 'Before **text**');
      expect(files.isNotEmpty, isFalse);
      await tester.pumpWidget(const SizedBox());
      files.dispose();
      draft.dispose();
    },
    variant: const TargetPlatformVariant({TargetPlatform.linux}),
  );

  testWidgets('keyboard stickers stage in the composer with no text mutation', (
    tester,
  ) async {
    final draft = TextEditingController(text: 'Caption');
    final files = AttachmentDraft();
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: RichComposer(controller: draft, attachments: files),
        ),
      ),
    );
    tester
        .widget<TextField>(find.byType(TextField))
        .contentInsertionConfiguration!
        .onContentInserted(
          KeyboardInsertedContent(
            mimeType: 'image/png',
            uri: 'content://palette/cat',
            data: image,
          ),
        );
    await tester.pumpAndSettle();
    expect(files.files.single.sticker, isTrue);
    expect(draft.text, 'Caption');
    await tester.tap(find.byTooltip('Delete'));
    await tester.pumpAndSettle();
    expect(files.isNotEmpty, isFalse);
    await tester.pumpWidget(const SizedBox());
    files.dispose();
    draft.dispose();
  });

  testWidgets('keyboard sticker reaction waits for explicit submission', (
    tester,
  ) async {
    final app = StickerApi();
    addTearDown(app.dispose);
    final reactions = <String>[];
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: ReactionBar(
            app: app,
            summary: const [],
            change: (key, active) async {
              if (active) reactions.add(key);
            },
          ),
        ),
      ),
    );
    await tester.tap(find.byTooltip('Add reaction'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Sticker from keyboard'));
    await tester.pumpAndSettle();
    tester
        .widget<TextField>(find.byType(TextField))
        .contentInsertionConfiguration!
        .onContentInserted(
          KeyboardInsertedContent(
            mimeType: 'image/png',
            uri: 'content://palette/cat',
            data: image,
          ),
        );
    await tester.pumpAndSettle();
    expect(app.uploads, isEmpty);
    expect(reactions, isEmpty);
    await tester.tap(find.text('React with sticker'));
    await tester.pumpAndSettle();
    expect(app.uploads, hasLength(1));
    expect(
      reactions.single,
      endsWith('/api/public/attachment/gravitas.cool/cat'),
    );
  }, variant: const TargetPlatformVariant({TargetPlatform.android}));

  testWidgets(
    'Android Back from the share draft leaves no Forward action to send',
    (tester) async {
      final app = ShareApi();
      addTearDown(app.dispose);
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Builder(
              builder: (context) => FilledButton(
                onPressed: () => chooseShareDestination(context, app, [
                  ComposerFile(
                    'Report.pdf',
                    'application/pdf',
                    Uint8List.fromList([1, 2]),
                  ),
                ]),
                child: const Text('Open share'),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('Open share'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Project chat'));
      await tester.pumpAndSettle();
      expect(find.text('Report.pdf'), findsOneWidget);
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(find.text('Report.pdf'), findsNothing);
      expect(find.text('Open share'), findsOneWidget);
    },
  );
}
