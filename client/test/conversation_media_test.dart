import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:river/api.dart';
import 'package:river/attachment_limits.dart';
import 'package:river/conversation_media.dart';
import 'package:river/main.dart';
import 'package:river/matrix_attachment_widgets.dart';
import 'package:river/matrix_messaging.dart';
import 'package:river/media_widgets.dart';

import 'matrix_api_test.dart' show connected;
import 'matrix_attachments_test.dart' show AttachmentTransport;
import 'media_test.dart' show ReconnectingImageCache;

const room = '!room:remote', other = '!other:remote';

Json message(String id, {String type = 'm.image', int? time}) => {
  'event_id': '\$$id',
  'sender': '@bob:remote',
  'type': 'm.room.message',
  'room_id': room,
  'origin_server_ts': time ?? DateTime.now().millisecondsSinceEpoch + 100,
  'content': {'msgtype': type, 'body': id, 'url': 'mxc://remote/$id'},
};

class MediaTransport extends AttachmentTransport {
  final incoming = <Json>[], earlier = <Json>[];
  final reads = <String>[];
  bool offline = false, failPrefs = false;
  Completer<void>? gate, started;

  @override
  Future<MatrixJson> sync() async {
    final result = await super.sync();
    final rooms = (result['rooms'] as List).cast<Json>().toList();
    rooms.add({...rooms.single, 'name': 'Other', 'room_id': other});
    return {
      'rooms': rooms,
      'changed': [room, other],
    };
  }

  @override
  Future<Json> history(String wire, String? cursor) async {
    reads.add(wire);
    return {
      'events': wire != room
          ? <Json>[]
          : cursor == null
          ? incoming
          : earlier,
      if (earlier.isNotEmpty && cursor == null) 'next_cursor': 'earlier',
    };
  }

  @override
  Future<Json> action(Json payload) async {
    if (failPrefs && payload['scope'] == 'media_preferences') {
      throw StateError('No storage');
    }
    return super.action(payload);
  }

  @override
  Future<Uint8List> downloadAttachment(Json content) async {
    if (offline) throw StateError('Offline');
    started?.complete();
    await gate?.future;
    return super.downloadAttachment(content);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  late List<MethodCall> calls;
  bool allow = true, failSave = false;
  setUp(() {
    allow = true;
    failSave = false;
    calls = [];
    messenger.setMockMethodCallHandler(photoLibraryChannel, (call) async {
      calls.add(call);
      if (call.method == 'authorize') return allow;
      if (failSave) throw PlatformException(code: 'storage');
      return null;
    });
  });
  tearDown(() => messenger.setMockMethodCallHandler(photoLibraryChannel, null));

  testWidgets(
    'conversation menu keeps both switches local, respects denial and restores settings',
    (tester) async {
      final engine = MediaTransport();
      final api = await connected(engine, []);
      api.loading = false;
      await api.open('local');
      await tester.pumpWidget(RiverApp(api: api, boot: false));
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('Group options'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Conversation media'));
      await tester.pumpAndSettle();
      final media = api.matrix.media!;
      expect(media.forRoom(room).automatic, isTrue);
      expect(media.forRoom(room).save, isFalse);
      expect(calls, isEmpty);
      await tester.tap(find.text('Download images automatically'));
      await tester.pumpAndSettle();
      expect(api.automaticImages('local'), isFalse);
      expect(api.automaticImages(other), isTrue);
      allow = false;
      await tester.tap(find.text('Save to photo library'));
      await tester.pumpAndSettle();
      expect(find.textContaining('Allow River'), findsOneWidget);
      expect(media.forRoom(room).save, isFalse);
      allow = true;
      await tester.tap(find.text('Save to photo library'));
      await tester.pumpAndSettle();
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(find.text('Save to photo library'), findsNothing);
      expect(media.forRoom(room).save, isTrue);
      expect(media.forRoom(other).save, isFalse);
      await tester.pumpWidget(const SizedBox());
      final reopened = await connected(engine, []);
      addTearDown(reopened.dispose);
      expect(reopened.automaticImages('local'), isFalse);
      expect(reopened.matrix.media!.forRoom(room).save, isTrue);
      expect(calls.map((c) => c.method), ['authorize', 'authorize']);
    },
  );

  testWidgets(
    'manual image download retries, reuses bytes offline and never auto-fetches video',
    (tester) async {
      final engine = MediaTransport();
      final api = await connected(engine, []);
      addTearDown(api.dispose);
      Widget view(
        String id, {
        bool automatic = false,
        String type = 'm.image',
      }) => MaterialApp(
        home: Scaffold(
          body: MatrixAttachmentCard(
            app: api,
            automatic: automatic,
            content: message(id, type: type)['content'] as Json,
          ),
        ),
      );
      await tester.pumpWidget(view('manual'));
      expect(engine.downloads, 0);
      engine.offline = true;
      await tester.tap(find.byTooltip('Download attachment'));
      await tester.pumpAndSettle();
      expect(find.textContaining('Try again'), findsOneWidget);
      engine.offline = false;
      await tester.tap(find.byTooltip('Download attachment'));
      await tester.pumpAndSettle();
      expect(find.byType(Image), findsOneWidget);
      await tester.pumpWidget(view('video', automatic: true, type: 'm.video'));
      expect(find.byTooltip('Download attachment'), findsOneWidget);
      expect(find.byType(Image), findsNothing);
      engine.offline = true;
      await tester.pumpWidget(view('manual', automatic: true));
      await tester.pumpAndSettle();
      expect(find.byType(Image), findsOneWidget);
      expect(engine.downloads, 1);
      expect(calls, isEmpty);
    },
  );

  testWidgets('linked images also respect manual downloads', (tester) async {
    final cache = ReconnectingImageCache();
    await tester.pumpWidget(
      MaterialApp(
        home: LinkedImageScope(
          cache: cache,
          child: const Scaffold(
            body: LinkedMedia(url: 'https://host/a.gif', automatic: false),
          ),
        ),
      ),
    );
    expect(cache.loads, 0);
    await tester.tap(find.text('Download image'));
    await tester.pumpAndSettle();
    expect(cache.loads, 1);
  });

  test(
    'sync exports only new incoming photos and videos, once across restarts',
    () async {
      final engine = MediaTransport();
      final api = await connected(engine, []);
      final media = api.matrix.media!;
      expect(api.selected, isNull);
      await media.update(room, save: true);
      engine.incoming.addAll([
        message('old', time: 1),
        message('photo'),
        message('movie', type: 'm.video'),
        message('voice', type: 'm.audio'),
        {...message('sticker'), 'type': 'm.sticker'},
        {...message('mine'), 'sender': api.matrix.userId},
        {
          ...message('removed'),
          'unsigned': {'redacted_because': {}},
        },
      ]);
      await api.matrix.syncNow();
      await Future<void>.delayed(Duration.zero);
      await media.idle;
      expect(engine.reads, [room]);
      expect(engine.downloads, 2);
      final saves = calls.where((c) => c.method == 'save');
      expect(saves.map((c) => c.arguments['video']), [false, true]);
      expect(saves.first.arguments['bytes'], isA<Uint8List>());
      api.dispose();
      final next = await connected(engine, []);
      addTearDown(next.dispose);
      await next.matrix.syncNow();
      await Future<void>.delayed(Duration.zero);
      await next.matrix.media!.idle;
      expect(engine.downloads, 2);
      expect(saves.length, 2);
    },
  );

  test(
    'open chat uses the loaded page and respects redactions across the catch-up boundary',
    () async {
      final engine = MediaTransport();
      final api = await connected(engine, []);
      addTearDown(api.dispose);
      final media = api.matrix.media!;
      await media.update(room, save: true, automatic: false);
      engine.incoming.addAll([
        {
          ...message('remove'),
          'type': 'm.room.redaction',
          'redacts': r'$hidden',
          'content': <String, dynamic>{},
        },
        message('recent'),
      ]);
      engine.earlier.addAll([message('hidden'), message('earlier')]);
      await api.open('local');
      await media.idle;
      expect(engine.reads, [room, room]);
      expect(engine.downloads, 2);
      expect(calls.where((c) => c.method == 'save'), hasLength(2));
      expect(api.automaticImages('local'), isFalse);
      await media.syncRoom(room, room);
      expect(engine.reads, hasLength(3));
      expect(engine.downloads, 2);
    },
  );

  test(
    'concurrent downloads share one request and reject stale device results',
    () async {
      final engine = MediaTransport()
        ..gate = Completer()
        ..started = Completer();
      final api = await connected(engine, []);
      final media = api.matrix.media!;
      final first = message('pending')['content'] as Json;
      final requests = Future.wait([
        media.download(first),
        media.download(first),
      ]);
      await engine.started!.future;
      await api.matrix.disconnect();
      engine.gate!.complete();
      await expectLater(requests, throwsStateError);
      expect(engine.downloads, 1);
      api.dispose();
    },
  );

  test(
    'disabling or switching devices during download cancels the export',
    () async {
      for (final disconnect in [false, true]) {
        final engine = MediaTransport()
          ..gate = Completer()
          ..started = Completer();
        final api = await connected(engine, []);
        final media = api.matrix.media!;
        await media.update(room, save: true);
        media.observe(room, [message('photo')]);
        await engine.started!.future;
        if (disconnect) {
          await api.matrix.disconnect();
        } else {
          await media.update(room, save: false);
        }
        engine.gate!.complete();
        await media.idle;
        expect(calls.where((c) => c.method == 'save'), isEmpty);
        api.dispose();
      }
    },
  );

  test(
    'save failure is retryable, repeated sync and inline loads share bytes',
    () async {
      final engine = MediaTransport();
      final api = await connected(engine, []);
      addTearDown(api.dispose);
      final media = api.matrix.media!;
      await media.update(room, save: true);
      final image = message('photo');
      failSave = true;
      media.observe(room, [image, image]);
      await media.download(image['content'] as Json);
      await media.idle;
      expect(media.failures, contains(room));
      expect(
        engine.localValues.keys.any((k) => k.startsWith('photo_saved:')),
        isFalse,
      );
      failSave = false;
      media.observe(room, [image]);
      await media.idle;
      expect(engine.downloads, 1);
      expect(calls.where((c) => c.method == 'save'), hasLength(2));
    },
  );

  test(
    'invalid media, excessive sizes and settings storage failures fail safely',
    () async {
      final engine = MediaTransport();
      final api = await connected(engine, []);
      addTearDown(api.dispose);
      final media = api.matrix.media!;
      await expectLater(
        media.download({'url': 'https://example.org/test'}),
        throwsFormatException,
      );
      await expectLater(
        media.download({
          'url': 'mxc://remote/big',
          'info': {'size': maxAttachmentBytes + 1},
        }),
        throwsStateError,
      );
      expect(engine.downloads, 0);
      engine.failPrefs = true;
      await expectLater(media.update(room, save: true), throwsStateError);
      expect(media.forRoom(room).save, isFalse);
      final reopened = await connected(engine, []);
      addTearDown(reopened.dispose);
      expect(reopened.automaticImages('local'), isFalse);
      expect(reopened.matrix.media!.saving, isFalse);
    },
  );
}
