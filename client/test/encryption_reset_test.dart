import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:river/api.dart';
import 'package:river/main.dart';
import 'package:river/matrix_security_widgets.dart';

import 'matrix_messaging_test.dart'
    show MemoryMatrixStorage, matrixHarness, matrixProfile;
import 'matrix_security_widgets_test.dart' show SecurityTransport;
import 'unencrypted_conversation_test.dart'
    show FallbackTransport, bob, openConversation, secureRoom;

class _ResetTransport extends SecurityTransport {
  int attempts = 0;
  @override
  Future<Json> action(Json payload) async {
    if (payload['action'] != 'reset_devices') return super.action(payload);
    attempts++;
    if (payload['device'] != 'THIS' ||
        payload['user'] != matrixProfile['user_id']) {
      throw StateError('Unexpected account');
    }
    if (payload['password'] != 'test password') {
      throw StateError('Password confirmation failed.');
    }
    return {'recovery_key': 'test replacement key'};
  }
}

class _ChangedTransport extends FallbackTransport {
  String? pending = 'new identity';
  String? changedAgain;
  final reviewed = <String>[];

  @override
  Future<Json> send(String room, String type, Json content, String txn) async {
    if (pending != null) {
      return {
        'identity_changes': {bob: pending},
      };
    }
    return super.send(room, type, content, txn);
  }

  @override
  Future<Json> action(Json payload) async {
    if (payload['action'] != 'acknowledge_identities') {
      return super.action(payload);
    }
    if (payload['identity_changes'][bob] != pending) {
      throw StateError('Unexpected identity');
    }
    reviewed.add(payload['room'] as String);
    pending = changedAgain;
    return {};
  }
}

void main() {
  testWidgets(
    'reset requires explicit password confirmation and protects the replacement key',
    (tester) async {
      final engine = _ResetTransport();
      final storage = MemoryMatrixStorage();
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
      final open = find.text('Reset encryption and sign out other devices');
      await tester.ensureVisible(open);
      await tester.tap(open);
      await tester.pumpAndSettle();
      final confirm = find.widgetWithText(FilledButton, 'Reset encryption');
      expect(tester.widget<FilledButton>(confirm).onPressed, isNull);
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(engine.attempts, 0);
      await tester.tap(open);
      await tester.pumpAndSettle();
      expect(
        tester.widget<TextField>(find.byType(TextField)).obscureText,
        isTrue,
      );
      await tester.enterText(find.byType(TextField), 'wrong');
      await tester.pump();
      await tester.tap(confirm);
      await tester.pumpAndSettle();
      expect(
        find.textContaining('Password confirmation failed'),
        findsOneWidget,
      );
      expect(find.text('wrong'), findsNothing);
      await tester.enterText(find.byType(TextField), 'test password');
      await tester.pump();
      await tester.tap(confirm);
      await tester.pumpAndSettle();
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(find.text('test replacement key'), findsOneWidget);
      await tester.tap(find.text('I saved my key'));
      await tester.pumpAndSettle();
      expect(engine.attempts, 2);
      expect(find.text('test replacement key'), findsNothing);
      expect(
        storage.values.toString(),
        isNot(contains('test replacement key')),
      );
      expect(storage.values.toString(), isNot(contains('test password')));
      await tester.pumpWidget(const SizedBox());
      messaging.dispose();
    },
  );

  testWidgets(
    'a changed identity waits for approval and cancelling leaves the message unsent',
    (tester) async {
      final engine = _ChangedTransport()..verified = true;
      final app = await openConversation(engine, disposeWithWidget: true);
      await tester.pumpWidget(RiverApp(api: app, boot: false));
      await tester.pumpAndSettle();
      Future<Json> send(String txn) => app.send('direct', 'm.room.message', {
        'body': 'private',
        'msgtype': 'm.text',
      }, txn);
      final cancelled = expectLater(send('same'), throwsStateError);
      await tester.pumpAndSettle();
      expect(find.text('Encryption keys changed'), findsOneWidget);
      expect(find.text(bob), findsWidgets);
      expect(engine.sentEvents, isEmpty);
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      await cancelled;
      expect(engine.reviewed, isEmpty);
      final pending = send('same');
      await tester.pumpAndSettle();
      await tester.tap(find.text('Send with new keys'));
      await tester.pumpAndSettle();
      await pending;
      expect(engine.reviewed, [secureRoom]);
      expect(engine.sentEvents.keys, ['same']);
      await send('next');
      expect(engine.reviewed, [secureRoom]);
      expect(engine.sentEvents.keys, ['same', 'next']);
    },
  );

  test(
    'a second identity change during approval never sends or falls back',
    () async {
      final engine = _ChangedTransport()..changedAgain = 'different key';
      final app = await openConversation(engine);
      app.reviewIdentityChanges = (_) async => true;
      await expectLater(
        app.send('direct', 'm.room.message', {'body': 'private'}, 'once'),
        throwsStateError,
      );
      expect(engine.sentEvents, isEmpty);
      expect(engine.reviewed, [secureRoom]);
      expect(
        engine.actions.where((a) => a['action'] == 'unencrypted_fallback'),
        isEmpty,
      );
    },
  );
}
