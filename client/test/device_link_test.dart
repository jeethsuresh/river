import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:river/api.dart';
import 'package:river/device_link.dart';
import 'package:river/device_link_widgets.dart';
import 'package:river/gravitas_navigation.dart';
import 'package:river/matrix_messaging.dart';
import 'package:river/matrix_timeline.dart';

import 'matrix_messaging_test.dart'
    show MemoryMatrixStorage, FakeMatrixTransport, matrixProfile;

class _Verification {
  bool requested = false,
      accepted = false,
      scanned = false,
      confirmed = false,
      cancelled = false;
}

class _Device extends FakeMatrixTransport {
  _Device(this.id, this.flow);
  final String id;
  final _Verification flow;
  bool alreadyVerified = false;
  String? name;
  bool get trusted => id == 'A';
  @override
  Future<Json> security() async => {
    'user_id': matrixProfile['user_id'],
    'device_id': id,
    'fingerprint': 'public-$id',
    'device_verified': trusted || alreadyVerified || flow.confirmed,
    'has_private_identity': trusted || alreadyVerified || flow.confirmed,
    'devices': [
      {'device_id': 'A'},
      {'device_id': 'B'},
    ],
    'requests': [
      if (flow.requested)
        {
          'device_id': trusted ? 'B' : 'A',
          'id': 'txn',
          'started_here': trusted,
          'ready': flow.accepted,
          'scanned': flow.scanned,
          'done': flow.confirmed,
          'cancelled': flow.cancelled,
        },
    ],
  };
  @override
  Future<Json> requestVerification(String device) async {
    expect(device, 'B');
    flow.requested = true;
    return {'id': 'txn'};
  }

  @override
  Future<Json> verificationAction(String flowId, String action) async {
    expect(flowId, 'txn');
    if (action == 'accept') flow.accepted = true;
    if (action == 'cancel') flow.cancelled = true;
    if (action == 'confirm_qr') {
      expect(trusted && flow.scanned, true);
      flow.confirmed = true;
    }
    return {};
  }

  @override
  Future<Json> action(Json payload) async {
    switch (payload['action']) {
      case 'rename_device':
        name = payload['name'];
      case 'link_payload':
        expect(payload['fingerprint'], 'public-B');
        expect(flow.accepted, true);
        return {'code': 'private SDK verification code'};
      case 'receive_link':
        expect(payload['fingerprint'], 'public-A');
        expect(payload['code'], 'private SDK verification code');
        flow.scanned = true;
    }
    return super.action(payload);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() => FlutterSecureStorage.setMockInitialValues({}));
  test('local QR binds the relay, purpose, step, device name and origin', () {
    final code = DeviceCode(
      'i' * 43,
      'https://example.org',
      'verify',
      'My phone',
      'A' * 43,
    );
    final peer = DeviceCode.parse(code.data, code.origin);
    final body = code.seal('flow', {'flow': 'private'});
    expect(peer.open('flow', body), {'flow': 'private'});
    expect(body, isNot(contains('private')));
    expect(() => peer.open('payload', body), throwsA(anything));
    expect(
      () => DeviceCode.parse(code.data, 'https://other.test'),
      throwsFormatException,
    );
    for (final substitution in [
      {'verify': 'web'},
      {'My phone': 'Someone else'},
      {'i' * 43: 'j' * 43},
      {'A' * 43: 'B' * 42 + 'A'},
    ]) {
      final other = DeviceCode.parse(
        code.data.replaceFirst(
          substitution.keys.first,
          substitution.values.first,
        ),
        code.origin,
      );
      expect(() => other.open('flow', body), throwsA(anything));
    }
    expect(validDeviceName('  '), false);
    expect(validDeviceName('bad\nname'), false);
    expect(validDeviceName('X' * 65), false);
    expect(validDeviceName('Pixel 9'), true);
  });

  for (final login in [true, false]) {
    test(
      'one scan links a ${login ? "new" : "signed-in"} device, with no readable keys on the relay',
      () async {
        final flow = _Verification();
        final first = _Device('A', flow), second = _Device('B', flow);
        second.alreadyVerified = !login;
        final relay = <String, dynamic>{};
        final sent = <Json>[];
        Future<Json> request(
          String path, {
          String method = 'GET',
          Json? body,
        }) async {
          if (path == '/api/matrix/link') {
            return {
              'id': 'matrix',
              'url': 'https://example.org',
              'user_id': matrixProfile['user_id'],
              'homeserver': matrixProfile['issuer'],
              'expires_at': DateTime.now().millisecondsSinceEpoch ~/ 1000 + 120,
            };
          }
          if (path == '/api/matrix/poll') {
            return {
              'user_id': matrixProfile['user_id'],
              'homeserver': matrixProfile['issuer'],
              'login_token': 'one-use',
            };
          }
          if (path == '/api/session') return {'user': matrixProfile};
          if (path == '/api/overview') return {'groups': [], 'recent': []};
          if (!path.endsWith('/qr')) return {};
          sent.add(body!);
          final step = body['step'];
          switch (step) {
            case 'new':
              return {'id': 'i' * 43};
            case 'claim':
              relay['hello'] = body['envelope'];
              return {'path': '/auth/gravitas/start?next=grant'};
            case 'poll':
            case 'wait':
              return Map.of(relay);
            case 'redeem':
              return {
                'id': 'matrix',
                if (!kIsWeb) 'session': 'separate-grant',
                'user_id': matrixProfile['user_id'],
                'homeserver': matrixProfile['issuer'],
                'expires_at':
                    DateTime.now().millisecondsSinceEpoch ~/ 1000 + 120,
              };
            case 'cancel':
              return {};
            default:
              relay[step] = body['envelope'];
              return {};
          }
        }

        Future<void> connectedDevice(MatrixMessaging messaging) async {
          await messaging.bind(matrixProfile);
          await messaging.connect();
          if (kIsWeb) {
            // Resume the persisted data after the separate SSO tab returns.
            final pending = (messaging.storage as MemoryMatrixStorage).values;
            await messaging.connectWithGrant(
              jsonDecode(pending.values.single) as Json,
            );
          }
          expect(messaging.connected, isTrue);
        }

        final old = MatrixMessaging(
          origin: kIsWeb
              ? Uri.base.origin
              : Uri.parse(RiverApi.endpoint).origin,
          request: request,
          changed: () {},
          storage: MemoryMatrixStorage(),
          factory: (_) async => first,
          storeLocation: (path) async => path,
          syncEnabled: false,
          launch: (_) async {},
        );
        addTearDown(old.dispose);
        await connectedDevice(old);
        final storage = MemoryMatrixStorage();
        final app = RiverApi(
          matrixEnabled: true,
          live: false,
          matrixStorage: storage,
          matrixStoreLocation: (path) async => path,
          matrixFactory: (_) async => second,
          authLaunch: (_) async => true,
          client: MockClient(
            (r) async => http.Response(
              jsonEncode(
                await request(
                  r.url.path,
                  body: r.body.isEmpty ? null : jsonDecode(r.body) as Json,
                ),
              ),
              200,
            ),
          ),
        );
        addTearDown(app.dispose);
        if (!login) {
          app.user = Map.of(matrixProfile);
          await connectedDevice(app.matrix);
        }
        DeviceLink link(MatrixMessaging m) => DeviceLink(
          m,
          (_) {},
          (_, _, _) async => true,
          interval: const Duration(milliseconds: 2),
        );
        final receiver = link(app.matrix), scanner = link(old);
        final code = await receiver.create(
          login ? (kIsWeb ? 'web' : 'native') : 'verify',
          'Work computer',
        );
        final approval = scanner.approve(
          DeviceCode.parse(code.data, old.origin),
          (url) async {
            expect(login, true);
            expect(url.origin, old.origin);
            relay['approved'] = true;
          },
        );
        final hello = await receiver.waitForApproval();
        if (login) {
          await app.finishQrSignIn(receiver, hello);
          expect(app.linkError, isNull);
          expect(second.name, 'Work computer');
        } else {
          await receiver.receive(hello);
          expect(
            flow.confirmed,
            true,
            reason: 'Wait for this link even when already verified',
          );
        }
        await approval;
        expect(relay['confirmed'], isNotEmpty);
        expect(flow.confirmed, true);
        expect(app.matrix.needsDeviceVerification, false);
        expect(app.matrix.deviceVerified, isNot(false));
        final serialized = jsonEncode(sent);
        for (final private in [
          code.secret,
          'private SDK verification code',
          'public-A',
          'public-B',
          'one-use',
          'separate-grant',
        ]) {
          expect(serialized, isNot(contains(private)));
        }
        expect(jsonEncode(storage.values), isNot(contains(code.secret)));
      },
      timeout: const Timeout(Duration(seconds: 10)),
    );
  }

  test(
    'missing runs split when keys arrive, preserving source events and per-device send mode',
    () {
      final locked = <String, dynamic>{
        'type': 'm.room.encrypted',
        'sender': '@a:x',
        'content': {'device_id': 'A'},
      };
      final clear = <String, dynamic>{
        'type': 'm.room.message',
        'sender': '@a:x',
        'content': {
          'cool.gravitas.river.device.v1': {
            'id': 'B',
            'name': 'Desk',
            'encrypted': true,
          },
        },
        'river_encrypted': false,
      };
      final events = [locked, locked, locked, clear, locked];
      expect(bundleMissingKeys(events).map((e) => e['missing_count']), [
        3,
        null,
        1,
      ]);
      expect(locked.containsKey('missing_count'), false);
      events[1] = clear;
      expect(bundleMissingKeys(events).length, 5);
      expect(sendingDevices(events)['@a:x'], [
        'A · Encrypted',
        'Desk (B) · Unencrypted',
      ]);
      expect(
        sendingDevices([
          ...events,
          {...clear, 'river_encrypted': true},
        ])['@a:x']!.last,
        'Desk (B) · Encrypted',
      );
      expect(
        sendingDevices([
          {...clear, 'river_sender_device': 'C', 'river_encrypted': true},
        ])['@a:x'],
        ['C · Encrypted'],
      );
    },
  );

  testWidgets(
    'Back dismisses a device code and Forward never restarts linking',
    (tester) async {
      var created = 0, cancelled = 0;
      final history = GravitasNavigationObserver();
      final m = MatrixMessaging(
        storage: MemoryMatrixStorage(),
        changed: () {},
        request: (_, {method = 'GET', body}) async {
          if (body!['step'] == 'new') {
            created++;
            return {'id': 'i' * 43};
          }
          if (body['step'] == 'cancel') cancelled++;
          return {};
        },
      );
      final app = RiverApi(live: false);
      addTearDown(app.dispose);
      addTearDown(m.dispose);
      await tester.pumpWidget(
        MaterialApp(
          navigatorObservers: [history],
          home: Builder(
            builder: (context) => Scaffold(
              body: TextButton(
                onPressed: () => showDeviceCode(context, m, signIn: app),
                child: const Text('Open'),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('Open'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Show sign-in code'));
      await tester.pumpAndSettle();
      expect(
        find.bySemanticsLabel('One-time River device QR code'),
        findsOneWidget,
      );
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      history.forward();
      await tester.pump(const Duration(seconds: 2));
      expect(created, 1);
      expect(cancelled, 1);
      expect(find.text('Show sign-in code'), findsNothing);
    },
  );
}
