import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' show PointerDeviceKind;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show LogicalKeyboardKey;
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:markdown/markdown.dart' as md;
import 'package:river/cache_io.dart';
import 'package:river/content_widgets.dart';
import 'package:river/gravitas_navigation.dart';
import 'package:river/media.dart';
import 'package:river/media_widgets.dart';
import 'package:river/rich_composer.dart';

class ReconnectingImageCache extends LinkedImageCache {
  ReconnectingImageCache()
    : super(ByteStore(Directory('unused-in-memory-store')));
  bool available = false;
  int loads = 0;
  @override
  Future<Uint8List> load(String url, {http.Client? client}) async {
    loads++;
    if (!available) throw http.ClientException('offline');
    return base64Decode(
      'R0lGODlhAQABAIAAAAAAAP///yH5BAEAAAAALAAAAAABAAEAAAIBRAA7',
    );
  }
}

void main() {
  test(
    'linked images survive restart offline, verify bytes, and leave unrelated cached data untouched during eviction',
    () async {
      final directory = await Directory.systemTemp.createTemp(
        'river-image-cache-',
      );
      addTearDown(() => directory.delete(recursive: true));
      final store = ByteStore(directory);
      await store.initialize();
      final gif = base64Decode(
        'R0lGODlhAQABAIAAAAAAAP///yH5BAEAAAAALAAAAAABAAEAAAIBRAA7',
      );
      await store.put('unrelated-data', Uint8List.fromList([1, 2, 3]));
      var downloads = 0;
      final online = MockClient((request) async {
        downloads++;
        expect(request.headers.keys, isNot(contains('authorization')));
        return http.Response.bytes(gif, 200);
      });
      final cache = LinkedImageCache(store, budget: gif.length);
      await Future.wait([
        cache.load('https://host/first.gif', client: online),
        cache.load('https://host/first.gif', client: online),
      ]);
      expect(
        downloads,
        1,
        reason: 'Concurrent image requests share the download',
      );
      final offline = MockClient(
        (_) async => throw http.ClientException('offline'),
      );
      final reopened = LinkedImageCache(
        ByteStore(directory),
        budget: gif.length,
      );
      expect(
        await reopened.load('https://host/first.gif', client: offline),
        gif,
      );
      await reopened.load('https://host/second.gif', client: online);
      expect(
        await store.get(
          'image-${sha256.convert(utf8.encode('https://host/first.gif'))}',
        ),
        isNull,
      );
      expect(await store.get('unrelated-data'), [1, 2, 3]);
      final key =
          'image-${sha256.convert(utf8.encode('https://host/second.gif'))}';
      await store.put(key, Uint8List.fromList([0]));
      final corrupt = LinkedImageCache(ByteStore(directory));
      expect(
        await corrupt.load('https://host/second.gif', client: online),
        gif,
      );
      expect(
        downloads,
        3,
        reason: 'Corrupt bytes must be fetched and verified again',
      );
      final invalid = MockClient(
        (_) async => http.Response('<html>not an image</html>', 200),
      );
      await expectLater(
        corrupt.load('https://host/error.gif', client: invalid),
        throwsA(anything),
      );
      await expectLater(
        corrupt.load('https://host/error.gif', client: offline),
        throwsA(isA<http.ClientException>()),
      );
    },
  );

  late Directory widgetImages;
  setUpAll(() async {
    widgetImages = await Directory.systemTemp.createTemp('river-image-widget-');
    final gif = base64Decode(
      'R0lGODlhAQABAIAAAAAAAP///yH5BAEAAAAALAAAAAABAAEAAAIBRAA7',
    );
    await LinkedImageCache(ByteStore(widgetImages)).load(
      'https://host/offline.gif',
      client: MockClient((_) async => http.Response.bytes(gif, 200)),
    );
  });
  tearDownAll(() => widgetImages.delete(recursive: true));

  testWidgets(
    'a linked animated image renders from the persistent cache offline',
    (tester) async {
      await tester.runAsync(() async {
        await tester.pumpWidget(
          MaterialApp(
            home: LinkedImageScope(
              cache: LinkedImageCache(ByteStore(widgetImages)),
              child: const Scaffold(
                body: LinkedMedia(
                  url: 'https://host/offline.gif',
                  sticker: true,
                ),
              ),
            ),
          ),
        );
        await Future<void>.delayed(const Duration(milliseconds: 100));
      });
      await tester.pumpAndSettle();
      expect(find.byType(StickerImage), findsOneWidget);
      expect(find.textContaining('Image unavailable'), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('linked images retry when the connection returns', (
    tester,
  ) async {
    final cache = ReconnectingImageCache();
    Widget view(bool online) => MaterialApp(
      home: LinkedImageScope(
        cache: cache,
        networkAvailable: online,
        child: const Scaffold(
          body: LinkedMedia(url: 'https://host/reconnect.gif'),
        ),
      ),
    );
    await tester.pumpWidget(view(false));
    await tester.pumpAndSettle();
    expect(find.text('Retry image'), findsOneWidget);
    expect(cache.loads, 1);
    cache.available = true;
    await tester.pumpWidget(view(true));
    await tester.pumpAndSettle();
    expect(cache.loads, 2);
    expect(find.text('Retry image'), findsNothing);
    expect(find.byType(Image), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('linked images open fullscreen and preserve Back and Forward', (
    tester,
  ) async {
    final cache = ReconnectingImageCache()..available = true;
    final history = GravitasNavigationObserver();
    final visible = ValueNotifier(true);
    addTearDown(visible.dispose);
    await tester.pumpWidget(
      MaterialApp(
        navigatorObservers: [history],
        home: LinkedImageScope(
          cache: cache,
          child: Scaffold(
            body: ValueListenableBuilder(
              valueListenable: visible,
              builder: (context, showImage, _) => showImage
                  ? const RichBody('![A photo](https://host/preview.gif)')
                  : const Text('Message removed'),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    final inline = find.byType(Image);
    final provider = tester.widget<Image>(inline).image;
    final imageContext = tester.element(inline);
    await tester.runAsync(() => precacheImage(provider, imageContext));
    await tester.pumpAndSettle();

    final open = find.byTooltip('View fullscreen');
    final close = find.byTooltip('Close image preview');
    await tester.tap(open, kind: PointerDeviceKind.mouse);
    await tester.pumpAndSettle();
    expect(close, findsOneWidget);
    final route = history.current! as RawDialogRoute<void>;
    expect(route.opaque, isFalse);
    expect(route.barrierColor, const Color(0xd9000000));
    expect(find.byType(Image), findsNWidgets(2));
    final fullscreen = find.byType(Image).last;
    final fullscreenProvider = tester.widget<Image>(fullscreen).image;
    final fullscreenContext = tester.element(fullscreen);
    await tester.runAsync(
      () => precacheImage(fullscreenProvider, fullscreenContext),
    );
    await tester.pumpAndSettle();
    expect(tester.getRect(fullscreen).height, greaterThan(500));
    await tester.tap(fullscreen);
    await tester.pumpAndSettle();
    expect(close, findsOneWidget);

    history.forward();
    expect(history.current, same(route));
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(close, findsNothing);
    history.forward();
    await tester.pumpAndSettle();
    expect(close, findsOneWidget);
    expect(cache.loads, 1);

    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(close, findsNothing);
    await tester.tap(open);
    await tester.pumpAndSettle();
    await tester.tapAt(const Offset(2, 2));
    await tester.pumpAndSettle();
    expect(close, findsNothing);

    history.forward();
    await tester.pumpAndSettle();
    expect(close, findsOneWidget);
    visible.value = false;
    await tester.pumpAndSettle();
    expect(close, findsNothing);
    history.forward();
    await tester.pumpAndSettle();
    expect(close, findsNothing);
    expect(find.text('Message removed'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  test('media links reject local and executable sources', () {
    for (final url in [
      'file:///secret',
      'assets/a.png',
      'data:image/png;base64,AA',
      'javascript:alert(1)',
      '//host/a.gif',
      'https://u:p@host/a.png',
      r'https://host\a.gif',
    ]) {
      expect(mediaUri(url), isNull);
    }
    expect(isImageLink('https://host/party.GIF?download=1'), isTrue);
    expect(isImageLink('https://host/a.jpg#image'), isTrue);
    expect(isImageLink('https://host/page'), isFalse);
    expect(stickerReactionUrl('sticker:javascript:alert(1)'), isNull);
  });

  test('non-image URLs yield to Markdown without claiming a match', () {
    final syntax = MediaLinkSyntax();
    for (final source in [
      'https://host/page',
      'https://host/page?download=1.',
      'http://host/a.txt',
      'https://user:password@host/a.png',
      'https://host/${'a' * 2048}.png',
    ]) {
      final parser = md.InlineParser(source, md.Document());
      expect(syntax.tryMatch(parser), isFalse, reason: source);
      expect(
        parser.pos,
        0,
        reason: 'Rejected syntax must leave the cursor alone',
      );
    }
  });

  test('web links remain clickable beside image previews and code', () {
    final nodes =
        md.Document(
          extensionSet: md.ExtensionSet.gitHubFlavored,
          inlineSyntaxes: [MediaLinkSyntax()],
        ).parseLines([
          'Read https://example.org/page and [details](https://example.org/details).',
          '',
          'Image: https://host/a.png.,!?;:)',
          '',
          '`https://host/code.png`',
        ]);
    final html = md.renderToHtml(nodes);
    expect(html, contains('<a href="https://example.org/page">'));
    expect(html, contains('<a href="https://example.org/details">details</a>'));
    expect(
      html,
      contains('<img src="https://host/a.png" alt="Image" />.,!?;:)'),
    );
    expect(html, contains('<code>https://host/code.png</code>'));
  });

  test('punctuation-heavy URLs finish without suffix-regex backtracking', () {
    final syntax = MediaLinkSyntax();
    final punctuation = '.,!?;:)' * 4000;
    final source = 'https://host/a.png${punctuation}x';
    final parser = md.InlineParser(source, md.Document());
    final watch = Stopwatch()..start();
    expect(syntax.tryMatch(parser), isFalse);
    expect(watch.elapsed, lessThan(const Duration(seconds: 1)));
    expect(parser.pos, 0);

    final image = 'https://host/a.png$punctuation';
    final nodes = md.Document(
      inlineSyntaxes: [MediaLinkSyntax()],
    ).parseLines([image]);
    expect(
      md.renderToHtml(nodes),
      '<p><img src="https://host/a.png" alt="Image" />$punctuation</p>',
    );
  });

  testWidgets('restored content with an ordinary web link renders', (
    tester,
  ) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: EntryPreview(
            title: 'Saved post',
            body: 'Read https://example.org/page before continuing.',
            metadata: const ['Saved on this device'],
            open: () {},
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('Saved post'), findsOneWidget);
    expect(find.text('Saved on this device'), findsOneWidget);
    expect(find.textContaining('https://example.org/page'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  test('sticker identity and complex URLs survive Markdown round trips', () {
    const url = 'https://host/a(b).gif?size=1&token=x';
    final nodes = md.Document().parseLines([mediaMarkdown(url, sticker: true)]);
    final image = ((nodes.single as md.Element).children!.single as md.Element);
    expect(image.attributes['src'], url);
    expect(image.attributes['title'], stickerTitle);
    expect(mediaMarkdown(url), isNot(contains(stickerTitle)));
  });

  test('saved stickers persist bytes separately and can be removed', () async {
    final directory = await Directory.systemTemp.createTemp(
      'river-sticker-test-',
    );
    addTearDown(() => directory.delete(recursive: true));
    final library = StickerLibrary(() async => ByteStore(directory));
    final bytes = Uint8List.fromList([71, 73, 70, 56, 57, 97]);
    await Future.wait([
      library.save('https://host/a.gif', bytes),
      library.save('https://host/a.gif', bytes),
    ]);
    expect(library.items, hasLength(1));
    final reloaded = StickerLibrary(() async => ByteStore(directory));
    await reloaded.load();
    expect(reloaded.items.single.bytes, bytes);
    await reloaded.remove(reloaded.items.single);
    final empty = StickerLibrary(() async => ByteStore(directory));
    await empty.load();
    expect(empty.items, isEmpty);
    await expectLater(empty.save('file:///secret', bytes), throwsStateError);
    expect(empty.items, isEmpty);
  });

  test(
    'media downloads are anonymous and bounded and retain animated bytes',
    () async {
      final gif = base64Decode(
        'R0lGODlhAQABAIAAAAAAAP///yH5BAEAAAAALAAAAAABAAEAAAIBRAA7',
      );
      final client = MockClient((request) async {
        expect(request.headers.keys, isNot(contains('authorization')));
        return http.Response.bytes(gif, 200);
      });
      expect(await downloadMedia('https://host/a.gif', client: client), gif);
      final oversized = MockClient.streaming(
        (_, _) async => http.StreamedResponse(
          const Stream.empty(),
          200,
          contentLength: maxMediaBytes + 1,
        ),
      );
      await expectLater(
        downloadMedia('https://host/a.gif', client: oversized),
        throwsStateError,
      );
      final failure = MockClient((_) async => http.Response('missing', 404));
      await expectLater(
        downloadMedia('https://host/missing.gif', client: failure),
        throwsStateError,
      );
    },
  );

  testWidgets(
    'bare GIFs and Markdown images render, stickers have a distinct contour and actions',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(1000, 1600));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: RichBody(
              'https://host/a.gif?x=1\n\n![photo](https://host/b.jpg)\n\n${mediaMarkdown('https://host/c.png', sticker: true)}',
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final media = tester
          .widgetList<LinkedMedia>(find.byType(LinkedMedia))
          .toList();
      expect(media, hasLength(3));
      expect(media.where((m) => m.sticker), hasLength(1));
      expect(find.text('Make sticker'), findsNWidgets(2));
      expect(find.text('Save sticker'), findsOneWidget);
      expect(find.textContaining('Convert to image'), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'insert image is available in the shared composer and preserves a failed draft',
    (tester) async {
      final controller = TextEditingController(text: 'Existing draft');
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(body: RichComposer(controller: controller)),
        ),
      );
      await tester.tap(find.byTooltip('Attach files'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Image or GIF link'));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.widgetWithText(TextField, 'Image or GIF URL'),
        'file:///private.png',
      );
      await tester.tap(find.text('Insert'));
      await tester.pumpAndSettle();
      expect(find.text('Use an HTTP or HTTPS image URL.'), findsOneWidget);
      expect(controller.text, 'Existing draft');
      await tester.enterText(
        find.widgetWithText(TextField, 'Image or GIF URL'),
        'https://host/a.gif',
      );
      await tester.tap(find.text('Insert'));
      await tester.pumpAndSettle();
      expect(controller.text, contains('Existing draft'));
      expect(controller.text, contains('![Image](<https://host/a.gif>)'));
      expect(find.text('Markdown'), findsNothing);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
      controller.dispose();
    },
  );

  testWidgets(
    'Matrix and sticker reaction state can be removed; guests cannot mutate',
    (tester) async {
      bool? active;
      const key = 'sticker:https://host/a.gif';
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: ReactionBar(
              summary: const [
                {'key': key, 'count': 1, 'active': true},
              ],
              change: (_, value) async => active = value,
            ),
          ),
        ),
      );
      await tester.tap(find.byTooltip('Remove sticker reaction'));
      await tester.pumpAndSettle();
      expect(active, false);
      active = null;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: ReactionBar(
              enabled: false,
              summary: const [
                {'key': '👍', 'count': 2},
              ],
              change: (_, value) async => active = value,
            ),
          ),
        ),
      );
      expect(
        tester.widget<IconButton>(find.byType(IconButton)).onPressed,
        isNull,
      );
      expect(active, isNull);
      expect(tester.takeException(), isNull);
    },
  );
}
