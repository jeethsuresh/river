import 'dart:async';
import 'dart:convert';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:river/api.dart';
import 'package:river/main.dart';
import 'package:river/matrix_messaging.dart';
import 'package:river/rich_composer.dart';
import 'matrix_messaging_test.dart'
    show FakeMatrixTransport, MemoryMatrixStorage, matrixProfile;

class SetupTransport extends FakeMatrixTransport {
  bool verified = false;
  final verification = <String>[];

  @override
  Future<MatrixJson> security() async => {
    'device_id': 'LAPTOP',
    'device_verified': verified,
    'has_identity': true,
    'devices': [
      {'device_id': 'PHONE', 'name': 'Trusted phone', 'cross_signed': true},
    ],
    'requests': [
      if (verification.contains('PHONE'))
        {
          'id': 'verification',
          'device_id': 'PHONE',
          'ready': true,
          'done': verification.contains('confirm_sas'),
          'started_here': true,
          if (verification.contains('sas')) ...{
            'method': 'sas',
            'numbers': [1234, 2345, 3456],
          },
        },
    ],
  };

  @override
  Future<MatrixJson> recover(String key) async {
    if (key != 'valid recovery key') throw StateError('Invalid recovery key');
    verified = true;
    return {};
  }

  @override
  Future<MatrixJson> requestVerification(String device) async {
    verification.add(device);
    return {};
  }

  @override
  Future<MatrixJson> verificationAction(String flow, String action) async {
    verification.add(action);
    if (flow == 'verification' && action == 'confirm_sas') verified = true;
    return {};
  }
}

class SetupFixture {
  Future<void> start(WidgetTester tester) async {
    final button = find.byKey(const ValueKey('complete-matrix-setup'));
    await tester.ensureVisible(button);
    await tester.tap(button);
    if (!kIsWeb || !openBrowser) return;
    await tester.pump();
    if (poll == null) {
      await resumeWeb();
    } else {
      unawaited(expectLater(resumeWeb(), throwsStateError));
    }
  }

  // The browser normally reloads after SSO. Feed the pending grant back
  // into the real poll/login path without navigating the test runner.
  Future<void> resumeWeb() async {
    if (!kIsWeb) return;
    final grant = jsonDecode(storage.values.values.single) as MatrixJson;
    expect(grant['id'], 'setup');
    await api.matrix.connectWithGrant(grant);
  }

  final storage = MemoryMatrixStorage();
  final engine = SetupTransport();
  int launches = 0;
  bool openBrowser = true;
  Completer<void>? poll;
  late final api =
      RiverApi(
          live: false,
          matrixEnabled: true,
          matrixStorage: storage,
          matrixFactory: (_) async => engine,
          matrixStoreLocation: (name) async => name,
          authLaunch: (_) async {
            launches++;
            return openBrowser;
          },
          client: MockClient((request) async {
            final value = switch (request.url.path) {
              '/api/matrix/link' => {
                'id': 'setup',
                'url': 'https://river.example/matrix/link',
                'expires_at':
                    DateTime.now().millisecondsSinceEpoch ~/ 1000 + 300,
                'homeserver': matrixProfile['issuer'],
                'user_id': matrixProfile['user_id'],
              },
              '/api/matrix/poll' => await (() async {
                await poll?.future;
                return {
                  'login_token': 'one-use',
                  'homeserver': matrixProfile['issuer'],
                  'user_id': matrixProfile['user_id'],
                };
              })(),
              _ => {
                'groups': [],
                'recent': [],
                'friends': [],
                'requests': [],
                'blocked': [],
              },
            };
            return http.Response(jsonEncode(value), 200);
          }),
        )
        ..user = {...matrixProfile, 'username': 'Alice'}
        ..loading = false;
}

void main() {
  setUp(() => FlutterSecureStorage.setMockInitialValues({}));

  for (final width in [320.0, 1200.0]) {
    testWidgets(
      'first login requires Matrix before opening conversations at $width',
      (tester) async {
        await tester.binding.setSurfaceSize(Size(width, 760));
        addTearDown(() => tester.binding.setSurfaceSize(null));
        final f = SetupFixture();
        await tester.pumpWidget(RiverApp(api: f.api, boot: false));
        await tester.pumpAndSettle();
        expect(
          find.byKey(const ValueKey('required-matrix-setup')),
          findsOneWidget,
        );
        expect(find.byType(RiverShell), findsNothing);
        expect(find.byType(RichComposer), findsNothing);
        expect(f.launches, 0);
        await tester.binding.handlePopRoute();
        await tester.pumpAndSettle();
        expect(
          find.byKey(const ValueKey('required-matrix-setup')),
          findsOneWidget,
        );
        await f.start(tester);
        await tester.pumpAndSettle();
        expect(f.api.matrixConnected, true);
        expect(f.launches, 1);
        expect(find.byType(RiverShell), findsNothing);
        expect(find.text('Use recovery key'), findsOneWidget);
        f.engine.verified = true;
        await tester.pump(const Duration(seconds: 3));
        await tester.pumpAndSettle();
        await tester.ensureVisible(find.text('Continue to River'));
        await tester.tap(find.text('Continue to River'));
        await tester.pumpAndSettle();
        expect(
          find.byKey(const ValueKey('required-matrix-setup')),
          findsNothing,
        );
        expect(find.byType(RiverShell), findsOneWidget);
        await tester.pumpWidget(const SizedBox());
      },
    );
  }

  testWidgets('declining verification is explicit and never grants trust', (
    tester,
  ) async {
    final f = SetupFixture();
    await tester.pumpWidget(RiverApp(api: f.api, boot: false));
    await tester.pumpAndSettle();
    await f.start(tester);
    await tester.pumpAndSettle();
    final skip = find.text('Continue without a verified device');
    await tester.ensureVisible(skip);
    await tester.tap(skip);
    await tester.pumpAndSettle();
    expect(find.textContaining('Homeservers can read'), findsOneWidget);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(f.api.requiresMatrixSetup, true);
    await tester.tap(skip);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Continue unencrypted'));
    await tester.pumpAndSettle();
    expect(f.api.matrix.verificationDeferred, true);
    expect(f.api.matrix.deviceVerified, false);
    expect(f.engine.verification, isEmpty);
    expect(find.byType(RiverShell), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('failed browser approval stays in setup and can retry', (
    tester,
  ) async {
    final f = SetupFixture()..openBrowser = false;
    await tester.pumpWidget(RiverApp(api: f.api, boot: false));
    await tester.pumpAndSettle();
    await f.start(tester);
    await tester.pumpAndSettle();
    expect(find.byType(RiverShell), findsNothing);
    expect(
      find.text('Matrix sign-in failed. Please try again.'),
      findsOneWidget,
    );
    f.openBrowser = true;
    await f.start(tester);
    await tester.pumpAndSettle();
    expect(f.api.matrixConnected, true);
    expect(find.text('Use recovery key'), findsOneWidget);
    expect(find.byType(RiverShell), findsNothing);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('cancelled Matrix approval never unlocks the account', (
    tester,
  ) async {
    final f = SetupFixture()..poll = Completer<void>();
    await tester.pumpWidget(RiverApp(api: f.api, boot: false));
    await tester.pumpAndSettle();
    await f.start(tester);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    await tester.tap(find.text('Cancel connection'));
    await tester.pump();
    f.poll!.complete();
    await tester.pumpAndSettle();
    expect(f.api.matrixConnected, false);
    expect(find.byType(RiverShell), findsNothing);
    expect(find.byKey(const ValueKey('required-matrix-setup')), findsOneWidget);
    expect(
      tester
          .widget<FilledButton>(
            find.byKey(const ValueKey('complete-matrix-setup')),
          )
          .onPressed,
      isNotNull,
    );
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets(
    'upgrade restores a pre-onboarding Matrix device without a second approval',
    (tester) async {
      final f = SetupFixture();
      await f.api.connectMessaging();
      await f.resumeWeb();
      expect(f.launches, 1);
      final sessionKey = f.storage.values.keys.single;
      final oldConfig =
          (jsonDecode(f.storage.values[sessionKey]!) as MatrixJson)
            ..remove('onboarding_pending');
      f.storage.values[sessionKey] = jsonEncode(oldConfig);
      final opened = <MatrixJson>[];
      final restored =
          RiverApi(
              live: false,
              matrixEnabled: true,
              matrixStorage: f.storage,
              matrixFactory: (config) async {
                opened.add(config);
                return FakeMatrixTransport();
              },
            )
            ..user = Map.of(matrixProfile)
            ..loading = false;
      await restored.matrix.bind(matrixProfile);
      await tester.pumpWidget(RiverApp(api: restored, boot: false));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('required-matrix-setup')), findsNothing);
      expect(find.byType(RiverShell), findsOneWidget);
      expect(f.launches, 1);
      expect(opened.single, oldConfig);
      expect(jsonDecode(f.storage.values[sessionKey]!), oldConfig);
      await tester.pumpWidget(const SizedBox());
      f.api.dispose();
    },
  );

  testWidgets('number comparison verifies the signed-in device', (
    tester,
  ) async {
    final f = SetupFixture();
    await tester.pumpWidget(RiverApp(api: f.api, boot: false));
    await tester.pumpAndSettle();
    await f.start(tester);
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.text('Verify'));
    await tester.tap(find.text('Verify'));
    await tester.pumpAndSettle();
    expect(find.text('Show QR code'), findsOneWidget);
    expect(find.text('Scan with camera'), findsOneWidget);
    await tester.ensureVisible(find.text('Compare numbers instead'));
    await tester.tap(find.text('Compare numbers instead'));
    await tester.pumpAndSettle();
    expect(find.text('1234   2345   3456'), findsOneWidget);
    expect(find.byType(RiverShell), findsNothing);
    f.engine.verified = true;
    await tester.pump(const Duration(seconds: 3));
    await tester.pumpAndSettle();
    expect(find.text('Continue to River'), findsNothing);
    await tester.ensureVisible(find.text('All numbers match'));
    await tester.tap(find.text('All numbers match'));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.text('Continue to River'));
    await tester.tap(find.text('Continue to River'));
    await tester.pumpAndSettle();
    expect(f.engine.verification, ['PHONE', 'sas', 'confirm_sas']);
    expect(find.byType(RiverShell), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('recovery key approves a device without a verification request', (
    tester,
  ) async {
    final f = SetupFixture();
    await tester.pumpWidget(RiverApp(api: f.api, boot: false));
    await tester.pumpAndSettle();
    await f.start(tester);
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.text('Use recovery key'));
    await tester.tap(find.text('Use recovery key'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    await tester.enterText(find.byType(TextField), 'wrong recovery key');
    await tester.tap(find.text('Continue'));
    await tester.pumpAndSettle();
    expect(find.textContaining('Invalid recovery key'), findsOneWidget);
    expect(find.byType(RiverShell), findsNothing);
    await tester.tap(find.text('Use recovery key'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    await tester.enterText(find.byType(TextField), 'valid recovery key');
    await tester.tap(find.text('Continue'));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.text('Continue to River'));
    await tester.tap(find.text('Continue to River'));
    await tester.pumpAndSettle();
    expect(f.engine.verification, isEmpty);
    expect(find.byType(RiverShell), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 1));
  });

  testWidgets('signing out from required setup returns to login', (
    tester,
  ) async {
    final f = SetupFixture();
    await tester.pumpWidget(RiverApp(api: f.api, boot: false));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.text('Sign out'));
    await tester.tap(find.text('Sign out'));
    await tester.pumpAndSettle();
    expect(f.api.user, isNull);
    expect(
      find.text(kIsWeb ? 'Username' : 'Continue with Gravitas'),
      findsOneWidget,
    );
    expect(find.byKey(const ValueKey('required-matrix-setup')), findsNothing);
    await tester.pumpWidget(const SizedBox());
  });
}
