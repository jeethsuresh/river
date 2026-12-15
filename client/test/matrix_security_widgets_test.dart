import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:river/matrix_messaging.dart';
import 'package:river/matrix_security_widgets.dart';
import 'matrix_messaging_test.dart'
    show MemoryMatrixStorage, FakeMatrixTransport, matrixHarness, matrixProfile;

class SecurityTransport extends FakeMatrixTransport {
  final actions = <String>[];
  List<MatrixJson> devices = [];
  bool activityAvailable = true;
  @override
  Future<MatrixJson> requestVerification(String device) async {
    actions.add('verify $device');
    return {};
  }

  MatrixJson flow = {
    'id': 'flow',
    'ready': true,
    'done': false,
    'started_here': true,
  };
  @override
  Future<MatrixJson> security() async => {
    'devices': devices,
    'device_activity_available': activityAvailable,
    'requests': [flow],
    'device_id': 'THIS',
    'has_identity': true,
  };
  @override
  Future<MatrixJson> verificationQr(String flow) async => {
    'size': 21,
    'pixels': List.generate(21 * 21, (i) => i.isEven),
  };
  @override
  Future<MatrixJson> verificationAction(String flow, String action) async {
    actions.add(action);
    return {};
  }
}

void main() {
  test(
    'sessions require actual activity within the last hour, sorted by ID',
    () {
      final now = DateTime.utc(2026, 1, 1, 0, 15);
      final end = now.millisecondsSinceEpoch;
      final cutoff = now
          .subtract(const Duration(hours: 1))
          .millisecondsSinceEpoch;
      final devices = <MatrixJson>[
        {'device_id': 'Z', 'last_seen_ts': end},
        {'device_id': 'B', 'last_seen_ts': cutoff, 'is_current': true},
        {'device_id': 'A', 'last_seen_ts': cutoff + 1},
        {'device_id': 'OLD', 'last_seen_ts': cutoff - 1},
        {'device_id': 'MISSING'},
        {'device_id': 'UNKNOWN', 'last_seen_ts': null},
        {'device_id': 'INVALID', 'last_seen_ts': 'today'},
        {'device_id': 'FUTURE', 'last_seen_ts': end + 1},
      ];
      expect(recentSessionDevices(devices, now).map((d) => d['device_id']), [
        'A',
        'B',
        'Z',
      ]);
      expect(devices.first['device_id'], 'Z');
      expect(
        recentSessionDevices(devices, now.add(const Duration(hours: 2))),
        isEmpty,
      );
    },
  );

  testWidgets(
    'refresh keeps recent sessions in ID order and verifies the tapped device',
    (tester) async {
      final engine = SecurityTransport();
      final messaging = matrixHarness(MemoryMatrixStorage(), engine);
      await messaging.bind(matrixProfile);
      await messaging.connect();
      final now = DateTime.now().millisecondsSinceEpoch;
      engine.devices = [
        {
          'device_id': 'THIS',
          'is_current': true,
          'name': 'Desktop',
          'last_seen_ts': now,
        },
        {'device_id': 'OLD', 'name': 'Offline', 'last_seen_ts': now - 7200000},
        {'device_id': 'ABC', 'name': 'Phone', 'last_seen_ts': now - 300000},
        {'device_id': 'UNKNOWN', 'name': 'Unknown'},
      ];
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SingleChildScrollView(
              child: MatrixSecurityPanel(messaging: messaging),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      void checkOrder() {
        expect(find.text('Offline'), findsNothing);
        expect(find.text('Unknown'), findsNothing);
        expect(find.text('Verify'), findsOneWidget);
        expect(
          tester.getTopLeft(find.text('Phone')).dy,
          lessThan(tester.getTopLeft(find.text('Desktop (this device)')).dy),
        );
      }

      checkOrder();
      engine.devices = engine.devices.reversed.toList();
      await tester.pump(const Duration(seconds: 3));
      await tester.pumpAndSettle();
      checkOrder();
      await tester.ensureVisible(find.text('Verify'));
      await tester.tap(find.text('Verify'));
      await tester.pumpAndSettle();
      expect(engine.actions, ['verify ABC']);

      engine.devices = [];
      await tester.pump(const Duration(seconds: 3));
      await tester.pumpAndSettle();
      expect(find.text('No devices seen in the last hour.'), findsOneWidget);
      engine.activityAvailable = false;
      await tester.pump(const Duration(seconds: 3));
      await tester.pumpAndSettle();
      expect(
        find.text('Recent device activity is unavailable.'),
        findsOneWidget,
      );
      expect(find.text('No devices seen in the last hour.'), findsNothing);
      expect(find.text('Show QR code'), findsOneWidget);
      expect(find.text('Use recovery key'), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
      messaging.dispose();
    },
  );

  testWidgets(
    'QR trust requires a scan and an explicit confirmation on the displaying device',
    (tester) async {
      final engine = SecurityTransport(), storage = MemoryMatrixStorage();
      final messaging = matrixHarness(storage, engine);
      await messaging.bind(matrixProfile);
      await messaging.connect();
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SingleChildScrollView(
              child: MatrixSecurityPanel(messaging: messaging),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('Yes, trust this device'), findsNothing);
      await tester.tap(find.text('Show QR code'));
      await tester.pumpAndSettle();
      expect(find.byType(CustomPaint), findsWidgets);
      expect(engine.actions, isEmpty);
      engine.flow = {...engine.flow, 'method': 'qr', 'scanned': true};
      await tester.pump(const Duration(seconds: 3));
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.text('Yes, trust this device'));
      await tester.tap(find.text('Yes, trust this device'));
      await tester.pumpAndSettle();
      expect(engine.actions, ['confirm_qr']);
      engine.flow = {...engine.flow, 'done': true};
      await tester.pump(const Duration(seconds: 3));
      await tester.pumpAndSettle();
      expect(find.text('Yes, trust this device'), findsNothing);
      expect(
        find.text(
          'Scan this code with your other device. Keep this screen open.',
        ),
        findsNothing,
      );
      await tester.pumpWidget(const SizedBox());
      messaging.dispose();
    },
  );
}
