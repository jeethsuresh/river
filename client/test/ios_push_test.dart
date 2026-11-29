import 'dart:async';
import 'dart:convert';
import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:river/ios_push.dart';
import 'package:river/matrix_messaging.dart';
import 'matrix_messaging_test.dart'
    show FakeMatrixTransport, MemoryMatrixStorage;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const profile = {
    'issuer': 'https://gravitas.cool',
    'sub': 'alice',
    'user_id': '@alice:gravitas.cool',
  };
  final namespace = sha256.convert(utf8.encode('https://gravitas.cool|alice'));
  final key = 'river_matrix.session.$namespace';
  late MemoryMatrixStorage storage;
  late MatrixMessaging messaging;
  setUp(() {
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    storage = MemoryMatrixStorage();
    storage.values[key] = jsonEncode({
      'homeserver': profile['issuer'],
      'user_id': profile['user_id'],
      'store': '/original/matrix',
      'store_key': 'device-key',
      'session': 'old-dart-snapshot',
    });
  });
  tearDown(() async {
    await messaging.disconnect();
    messaging.dispose();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(IOSPush.channel, null);
    debugDefaultTargetPlatformOverride = null;
  });
  test(
    'iOS restores authoritative native credentials and the shared store',
    () async {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(IOSPush.channel, (call) async {
            expect(call.method, 'prepareMatrix');
            final config = (call.arguments as Map).cast<String, dynamic>();
            expect(config['subject'], 'alice');
            return {
              ...config,
              'store': '/shared/matrix',
              'session': 'rotated-while-closed',
            };
          });
      messaging = MatrixMessaging(
        request: (_, {method = 'GET', body}) async => {},
        changed: () {},
        storage: storage,
        factory: (config) async {
          expect(config['store'], '/shared/matrix');
          expect(config['session'], 'rotated-while-closed');
          return FakeMatrixTransport();
        },
      );
      await messaging.bind(profile, synchronize: false);
      expect(messaging.connected, isTrue);
    },
  );
  test(
    'logout while native preparation is pending never opens the old device',
    () async {
      final started = Completer<void>(),
          prepared = Completer<Map<String, dynamic>>();
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(IOSPush.channel, (call) async {
            started.complete();
            return prepared.future;
          });
      var opens = 0;
      messaging = MatrixMessaging(
        request: (_, {method = 'GET', body}) async => {},
        changed: () {},
        storage: storage,
        factory: (_) async {
          opens++;
          return FakeMatrixTransport();
        },
      );
      final binding = messaging.bind(profile, synchronize: false);
      await started.future;
      await messaging.disconnect(logout: true);
      prepared.complete({'store': '/shared/matrix', 'session': 'late-session'});
      await binding;
      expect(opens, 0);
      expect(messaging.connected, isFalse);
      expect(storage.values[key], isNull);
    },
  );
}
