import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';

import 'matrix_messaging_test.dart'
    show
        MemoryMatrixStorage,
        VerifiedMatrixTransport,
        matrixHarness,
        matrixProfile;

void main() {
  test(
    'temporary sign-in leaves an existing local Matrix device intact',
    () async {
      final account = "${matrixProfile['issuer']}|${matrixProfile['sub']}";
      final namespace = sha256.convert(utf8.encode(account));
      final key = 'river_matrix.session.$namespace';
      final saved = jsonEncode({
        'homeserver': matrixProfile['issuer'],
        'user_id': matrixProfile['user_id'],
        'store': 'existing-encrypted-store',
        'store_key': 'existing-store-key',
        'session': 'existing-session',
      });
      final storage = MemoryMatrixStorage()..values[key] = saved;
      final configurations = <Map<String, dynamic>>[];
      final matrix = matrixHarness(
        storage,
        VerifiedMatrixTransport(),
        configurations: configurations,
      );
      await matrix.bind(matrixProfile, resumeSaved: false);
      expect(configurations, isEmpty);
      await matrix.connect(temporary: true);
      if (kIsWeb) await matrix.openTemporaryApproval();
      await matrix.completeDeviceVerification();
      await matrix.disconnect(logout: true);
      expect(storage.values, {key: saved});
      await matrix.bind(matrixProfile);
      expect(configurations.last['store'], 'existing-encrypted-store');
      expect(configurations.last['session'], 'existing-session');
      matrix.dispose();
    },
  );

  test(
    'temporary Matrix sign-in never writes credentials and revokes on end',
    () async {
      final storage = MemoryMatrixStorage()
        ..failSessionWrite = true
        ..failDelete = true;
      final device = VerifiedMatrixTransport();
      final configurations = <Map<String, dynamic>>[];
      final requests = <Map<String, dynamic>>[];
      final matrix = matrixHarness(
        storage,
        device,
        configurations: configurations,
        requests: requests,
      );
      await matrix.bind(matrixProfile);
      await matrix.connect(temporary: true);
      if (kIsWeb) {
        expect(matrix.awaitingTemporaryApproval, isTrue);
        expect(requests.single['body']['platform'], 'web_temporary');
        expect(storage.values, isEmpty);
        await matrix.openTemporaryApproval();
      }
      expect(matrix.temporary, isTrue);
      expect(matrix.needsDeviceVerification, isTrue);
      expect(configurations.single['store'], isEmpty);
      expect(configurations.single.containsKey('session'), isFalse);
      await matrix.completeDeviceVerification();
      expect(matrix.needsDeviceVerification, isFalse);
      expect(storage.values, isEmpty);
      await matrix.disconnect();
      expect(device.closed, [true]);
      expect(matrix.connected, isFalse);
      await matrix.bind(matrixProfile);
      expect(configurations, hasLength(1));
      expect(matrix.connected, isFalse);
      matrix.dispose();
    },
  );
}
