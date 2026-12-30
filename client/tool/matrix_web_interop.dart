// Test-only positive browser/IndexedDB/QR interoperability entry point.
import 'dart:convert';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:http/http.dart' as http;
import 'package:river_matrix/river_matrix.dart';
import 'package:web/web.dart' as web;
import 'package:river/matrix_security_widgets.dart' show MatrixQrPainter;

typedef Json = Map<String, dynamic>;
const homeserver = 'https://native.test:8448';
final client = http.Client();
final prefix = DateTime.now().microsecondsSinceEpoch.toString();
var sequence = 0;
Future<Json> request(
  String method,
  String path, {
  Json? body,
  String? token,
  int? expectedStatus,
}) async {
  final response = await client.send(
    http.Request(method, Uri.parse('$homeserver$path'))
      ..headers.addAll({
        'Content-Type': 'application/json',
        if (token != null) 'Authorization': 'Bearer $token',
      })
      ..body = body == null ? '' : jsonEncode(body),
  );
  final data = jsonDecode(await response.stream.bytesToString()) as Json;
  if (expectedStatus != null
      ? response.statusCode != expectedStatus
      : response.statusCode >= 400) {
    throw StateError(
      '$method $path returned HTTP ${response.statusCode} (${data['errcode']})',
    );
  }
  return data;
}

Future<Json> login(String device, {String user = 'deactclient'}) => request(
  'POST',
  '/_matrix/client/v3/login',
  body: {
    'type': 'm.login.password',
    'identifier': {'type': 'm.id.user', 'user': user},
    'password': 'password123',
    'device_id': 'WEB-$device-$prefix',
  },
);
Future<void> waitForHomeserver() async {
  // Chromium can cancel requests while it observes a new container interface.
  // Wait with a read-only request before starting the test's state changes.
  for (var attempt = 1; ; attempt++) {
    await Future<void>.delayed(const Duration(seconds: 2));
    try {
      await request('GET', '/_matrix/client/versions', expectedStatus: 200);
      return;
    } on http.ClientException {
      if (attempt == 5) rethrow;
    }
  }
}

Future<MatrixConnection> open(Json session, String name) =>
    MatrixConnection.open(
      homeserver: homeserver,
      expectedUser: session['user_id'] as String,
      store: 'river-browser-$prefix-$name',
      storeKey: 'isolated-browser-store-key-$prefix-long-enough',
      session: jsonEncode(session),
    );
Future<void> sync(MatrixConnection engine, Json session) async {
  // A harmless test-only event makes long-polls return immediately, while
  // exercising the exact production binary and its normal 20-second timeout.
  await request(
    'PUT',
    '/_matrix/client/v3/sendToDevice/cool.gravitas.test.heartbeat/$prefix-${sequence++}',
    token: session['access_token'] as String,
    body: {
      'messages': {
        session['user_id']: {session['device_id']: {}},
      },
    },
  );
  await engine.sync_();
}

Future<void> verify(bool condition, String detail) async {
  if (!condition) throw StateError(detail);
}

Future<bool> hasBody(MatrixConnection engine, String room) async {
  final history = jsonDecode(await engine.history(room: room)) as Json;
  return (history['events'] as List).any(
    (e) => e['content']['body'] == 'browser history before QR',
  );
}

Future<void> main() async {
  final result = web.document.createElement('pre')..id = 'matrix-interop';
  web.document.body!.append(result);
  var phase = 'initialize';
  void progress(String value) {
    phase = value;
    result.textContent = 'RIVER_MATRIX_WEB_PENDING: $value';
  }

  progress(phase);
  try {
    await RustLib.init();
    progress('homeserver readiness');
    await waitForHomeserver();
    progress('first device login');
    final firstSession = await login('A');
    var first = await open(firstSession, 'A');
    await sync(first, firstSession);
    // The native first-send test signs a device for this fixture account,
    // then signs out. Exercise recovery from an unverified browser without
    // the old private identity before testing setup and QR transfer.
    final initial = jsonDecode(await first.security()) as Json;
    if (initial['has_identity'] == true) {
      progress('reset encryption from a new browser');
      await verify(
        initial['device_verified'] == false,
        'A new browser inherited device trust',
      );
      final reset = await first.action(
        payload: jsonEncode({
          'action': 'reset_devices',
          'user': firstSession['user_id'],
          'device': firstSession['device_id'],
          'password': 'password123',
        }),
      );
      final restored = jsonDecode(await first.security()) as Json;
      await verify(
        (jsonDecode(reset) as Json)['recovery_key'] is String &&
            restored['device_verified'] == true &&
            restored['backup_enabled'] == true,
        'Browser reset did not restore trust and enable recovery',
      );
    }
    progress('setup encrypted recovery');
    var setup = jsonDecode(await first.setupRecovery()) as Json;
    if (setup['authentication'] is Map) {
      setup =
          jsonDecode(
                await first.setupRecovery(
                  authentication: jsonEncode({
                    'type': 'm.login.password',
                    'session': setup['authentication']['session'],
                    'identifier': {
                      'type': 'm.id.user',
                      'user': firstSession['user_id'],
                    },
                    'password': 'password123',
                  }),
                ),
              )
              as Json;
    }
    await verify(setup['recovery_key'] is String, 'Recovery was not enabled');
    progress('encrypted send');
    final created = await request(
      'POST',
      '/_matrix/client/v3/createRoom',
      token: firstSession['access_token'] as String,
      body: {
        'preset': 'private_chat',
        'initial_state': [
          {
            'type': 'm.room.encryption',
            'state_key': '',
            'content': {'algorithm': 'm.megolm.v1.aes-sha2'},
          },
        ],
      },
    );
    final room = created['room_id'] as String;
    await sync(first, firstSession);
    final sent =
        jsonDecode(
              await first.send(
                room: room,
                eventType: 'm.room.message',
                content: jsonEncode({
                  'msgtype': 'm.text',
                  'body': 'browser history before QR',
                }),
                transaction: 'browser-$prefix',
              ),
            )
            as Json;
    final eventPath =
        '/_matrix/client/v3/rooms/${Uri.encodeComponent(room)}/event/${Uri.encodeComponent(sent['event_id'] as String)}';
    final raw = await request(
      'GET',
      eventPath,
      token: firstSession['access_token'] as String,
    );
    await verify(
      raw['type'] == 'm.room.encrypted' &&
          !jsonEncode(raw['content']).contains('browser history before QR'),
      'Homeserver received plaintext',
    );
    await sync(first, firstSession);
    final cachedHistory = jsonDecode(await first.history(room: room)) as Json;
    for (final scope in ['history', 'draft']) {
      await first.action(
        payload: jsonEncode({
          'action': 'local_write',
          'scope': scope,
          'room': room,
          'value': scope == 'history'
              ? cachedHistory
              : {'text': 'durable browser draft', 'txn': 'retry-browser'},
        }),
      );
    }
    progress('encrypted IndexedDB reopen');
    final saved = jsonDecode(await first.credentials()) as Json;
    await first.close(logout: false);
    first.dispose();
    first = await open(saved, 'A');
    // No sync or history HTTP call is allowed before checking restored UI data.
    for (final scope in ['history', 'draft']) {
      final record =
          jsonDecode(
                await first.action(
                  payload: jsonEncode({
                    'action': 'local_read',
                    'scope': scope,
                    'room': room,
                  }),
                ),
              )
              as Json;
      await verify(
        scope == 'history'
            ? jsonEncode(record['value']).contains('browser history before QR')
            : record['value']['text'] == 'durable browser draft',
        'IndexedDB $scope was not restored offline',
      );
    }
    await sync(first, saved);
    await verify(
      await hasBody(first, room),
      'Encrypted local state was not restored',
    );
    progress('QR verification');
    final secondSession = await login('B');
    final second = await open(secondSession, 'B');
    await sync(second, secondSession);
    final flow =
        (jsonDecode(
                  await first.requestVerification(
                    device: secondSession['device_id'] as String,
                  ),
                )
                as Json)['id']
            as String;
    await sync(second, secondSession);
    await second.verificationAction(flow: flow, action: 'accept');
    await sync(first, saved);
    final code = jsonDecode(await first.verificationQr(flow: flow)) as Json;
    final recorder = ui.PictureRecorder();
    MatrixQrPainter(code).paint(ui.Canvas(recorder), const ui.Size(400, 400));
    final image = await recorder.endRecording().toImage(400, 400);
    final png = await image.toByteData(format: ui.ImageByteFormat.png);
    image.dispose();
    await second.scanVerificationImage(
      flow: flow,
      bytes: png!.buffer.asUint8List(),
    );
    await sync(first, saved);
    final before = jsonDecode(await first.security()) as Json;
    await verify(
      (before['requests'] as List).any(
        (r) => r['id'] == flow && r['scanned'] == true,
      ),
      'The production QR painter was not scanned',
    );
    await verify(
      !(before['devices'] as List).any(
        (d) =>
            d['device_id'] == secondSession['device_id'] &&
            d['verified'] == true,
      ),
      'Scanning granted trust without confirmation',
    );
    await first.verificationAction(flow: flow, action: 'confirm_qr');
    progress('QR key transfer and historical decryption');
    var recovered = false;
    for (var attempt = 0; attempt < 20; attempt++) {
      await sync(second, secondSession);
      await sync(first, saved);
      final status = jsonDecode(await second.security()) as Json;
      if (status['device_verified'] == true &&
          status['has_private_identity'] == true &&
          await hasBody(second, room)) {
        recovered = true;
        break;
      }
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    await verify(recovered, 'QR did not verify the device and restore history');
    progress('encrypted attachment');
    final attachment =
        jsonDecode(
              await first.sendAttachment(
                room: room,
                name: 'proof.bin',
                contentType: 'application/octet-stream',
                bytes: Uint8List.fromList([7, 8, 9]),
                transaction: 'file-$prefix',
              ),
            )
            as Json;
    await verify(
      attachment['event_id'] is String && attachment['river_encrypted'] == true,
      'The attachment was not sent encrypted',
    );
    // The room event and its to-device key can arrive in separate syncs.
    Json? file;
    for (var attempt = 0; attempt < 20 && file == null; attempt++) {
      await sync(second, secondSession);
      final history = jsonDecode(await second.history(room: room)) as Json;
      for (final event in (history['events'] as List).cast<Json>()) {
        if (event['event_id'] == attachment['event_id'] &&
            event['type'] == 'm.room.message' &&
            event['river_encrypted'] == true &&
            event['content']['msgtype'] == 'm.file') {
          file = event;
          break;
        }
      }
    }
    if (file == null) throw StateError('Verified device did not decrypt file');
    final bytes = await second.downloadAttachment(
      content: jsonEncode(file['content']),
    );
    await verify(
      base64Encode(bytes) == base64Encode([7, 8, 9]),
      'Browser attachment decryption failed',
    );

    progress('private room account isolation');
    final outsider = await login('outsider', user: 'cryptoalice');
    final outsiderToken = outsider['access_token'] as String;
    final denied = await request(
      'GET',
      eventPath,
      token: outsiderToken,
      expectedStatus: 404,
    );
    await verify(
      denied['errcode'] == 'M_NOT_FOUND',
      'An unrelated account must not see private room events',
    );
    await request('POST', '/_matrix/client/v3/logout', token: outsiderToken);

    progress('independent device logout');
    await first.close(logout: true);
    first.dispose();
    final revoked = await request(
      'GET',
      '/_matrix/client/v3/account/whoami',
      token: saved['access_token'] as String,
      expectedStatus: 401,
    );
    await verify(
      revoked['errcode'] == 'M_UNKNOWN_TOKEN',
      'Closing with logout must revoke that browser device',
    );
    final active = await request(
      'GET',
      '/_matrix/client/v3/account/whoami',
      token: secondSession['access_token'] as String,
    );
    await verify(
      active['device_id'] == secondSession['device_id'],
      'Signing out the first device must preserve the second device',
    );
    await second.close(logout: true);
    second.dispose();
    result.textContent = 'RIVER_MATRIX_WEB_CRYPTO_PASS';
  } catch (e) {
    result.textContent = 'RIVER_MATRIX_WEB_CRYPTO_FAIL ($phase): $e';
  } finally {
    client.close();
  }
}
