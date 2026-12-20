import 'dart:async';
import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:pointycastle/export.dart'
    show AEADParameters, AESEngine, GCMBlockCipher, KeyParameter;
import 'package:qr/qr.dart';

import 'matrix_messaging.dart';

Uint8List _random(int count) {
  final rng = Random.secure();
  return Uint8List.fromList(List.generate(count, (_) => rng.nextInt(256)));
}

String _secret() => base64UrlEncode(_random(32)).replaceAll('=', '');

bool validDeviceName(String value) =>
    value.trim().isNotEmpty &&
    value.runes.length <= 64 &&
    !RegExp(r'[\x00-\x1f\x7f-\x9f\u202a-\u202e\u2066-\u2069]').hasMatch(value);

/// This is a local optical channel. Only the ID goes to River. The random
/// secret protects the SDK verification payload even from the rendezvous host.
class DeviceCode {
  DeviceCode(this.id, this.origin, this.platform, this.name, this.secret);
  final String id, origin, platform, name, secret;

  String get data =>
      'RIVER1:${jsonEncode([id, origin, platform, name, secret])}';
  bool get login => platform != 'verify';

  static DeviceCode parse(String text, String origin) {
    if (text.startsWith('RIVER1:') && text.length <= 1024) {
      final fields = jsonDecode(text.substring(7));
      final token = RegExp(r'^[a-zA-Z0-9_-]{43}$');
      if (fields case [
        String id,
        String host,
        String platform,
        String name,
        String key,
      ]) {
        if (host == origin &&
            ['web', 'native', 'verify'].contains(platform) &&
            token.hasMatch(id) &&
            token.hasMatch(key) &&
            validDeviceName(name)) {
          return DeviceCode(id, host, platform, name, key);
        }
      }
    }
    throw const FormatException('Scan a River code from this server.');
  }

  MatrixJson pixels() {
    final qr = QrImage(
      QrCode.fromData(data: data, errorCorrectLevel: QrErrorCorrectLevel.M),
    );
    return {
      'size': qr.moduleCount,
      'pixels': [
        for (var row = 0; row < qr.moduleCount; row++)
          for (var col = 0; col < qr.moduleCount; col++) qr.isDark(row, col),
      ],
    };
  }

  GCMBlockCipher _cipher(bool encrypt, String step, Uint8List nonce) =>
      GCMBlockCipher(AESEngine())..init(
        encrypt,
        AEADParameters(
          KeyParameter(base64Url.decode(base64Url.normalize(secret))),
          128,
          nonce,
          utf8.encode(
            jsonEncode([
              'River device link v1',
              origin,
              id,
              platform,
              name,
              step,
            ]),
          ),
        ),
      );

  String seal(String step, MatrixJson message) {
    final nonce = _random(12);
    final bytes = _cipher(
      true,
      step,
      nonce,
    ).process(utf8.encode(jsonEncode(message)));
    return base64Encode([...nonce, ...bytes]);
  }

  MatrixJson open(String step, String envelope) {
    final bytes = base64Decode(envelope);
    if (bytes.length < 29 || bytes.length > 3072) throw const FormatException();
    final clear = _cipher(
      false,
      step,
      bytes.sublist(0, 12),
    ).process(bytes.sublist(12));
    return jsonDecode(utf8.decode(clear)) as MatrixJson;
  }
}

typedef LinkConfirm =
    Future<bool> Function(String title, String description, String button);

/// A single foreground attempt. Disposing the dialog cancels the SDK request
/// as well as the short-lived relay. No partial state is restored from history.
class DeviceLink {
  DeviceLink(
    this.messaging,
    this.status,
    this.confirm, {
    this.interval = const Duration(seconds: 1),
  });
  final MatrixMessaging messaging;
  final void Function(String) status;
  final LinkConfirm confirm;
  final Duration interval;
  DeviceCode? code;
  MatrixTransport? _engine;
  String? _proof, _flow;
  bool _anonymous = false, _closed = false;
  final DateTime _end = DateTime.now().add(const Duration(minutes: 5));

  void _check() {
    if (_closed ||
        !DateTime.now().isBefore(_end) ||
        (_engine != null &&
            (!messaging.connected || messaging.transport != _engine))) {
      throw StateError('This code expired or the device changed. Start again.');
    }
  }

  Future<MatrixJson> _post(String step, [MatrixJson? message]) async {
    _check();
    final result = await messaging.request(
      _anonymous ? '/api/native/qr' : '/api/qr',
      method: 'POST',
      body: {
        'id': code!.id,
        'platform': code!.platform,
        'step': step,
        if (_proof != null) 'verifier': _proof,
        if (message != null)
          'envelope': code!.seal(step == 'claim' ? 'hello' : step, message),
      },
    );
    _check();
    if (result['declined'] == true) throw StateError('Sign-in was declined.');
    return result;
  }

  Future<T> _wait<T extends Object>(Future<T?> Function() read) async {
    while (true) {
      _check();
      if (messaging.active) {
        final result = await read();
        _check();
        if (result != null) return result;
      }
      await Future<void>.delayed(interval);
    }
  }

  Future<MatrixJson> _message(String step) => _wait(() async {
    final response = await _post(step == 'device' ? 'wait' : 'poll');
    final value = response[step] as String?;
    return value == null || value.isEmpty ? null : code!.open(step, value);
  });

  Future<MatrixJson> _identity({bool trusted = false}) async {
    _check();
    _engine ??= messaging.transport;
    final state = await _engine!.security();
    _check();
    if (trusted &&
        (state['device_verified'] != true ||
            state['has_private_identity'] != true)) {
      throw StateError(
        'Use a verified device with your encryption keys to approve the link.',
      );
    }
    if (state['user_id'] != messaging.userId ||
        state['fingerprint'] is! String ||
        state['device_id'] is! String) {
      throw StateError('Reconnect Matrix before linking a device.');
    }
    return {
      'user': state['user_id'],
      'issuer': messaging.issuer,
      'device': state['device_id'],
      'fingerprint': state['fingerprint'],
    };
  }

  void _checkPeer(MatrixJson peer, MatrixJson own) {
    if (peer['user'] != own['user'] ||
        peer['issuer'] != own['issuer'] ||
        peer['device'] == own['device'] ||
        peer['device'] is! String ||
        peer['fingerprint'] is! String) {
      throw StateError('Use a different device signed in to this account.');
    }
  }

  Future<MatrixJson> _until(String device, bool Function(MatrixJson) test) =>
      _wait(() async {
        final state = await _engine!.security();
        final flow = (state['requests'] as List)
            .cast<MatrixJson>()
            .where((r) => r['id'] == _flow)
            .firstOrNull;
        if (flow == null) return null;
        if (flow['cancelled'] == true ||
            (flow['device_id'] != null && flow['device_id'] != device)) {
          throw StateError('Device verification was cancelled or changed.');
        }
        return test(flow) ? flow : null;
      });

  Future<DeviceCode> create(String platform, String name) async {
    if (!validDeviceName(name)) {
      throw StateError('Enter a device name of 1 to 64 characters.');
    }
    _anonymous = platform != 'verify';
    if (!_anonymous) _engine = messaging.transport;
    _proof = _secret();
    final created = await messaging.request(
      _anonymous ? '/api/native/qr' : '/api/qr',
      method: 'POST',
      body: {
        'step': 'new',
        'platform': platform,
        'challenge': base64UrlEncode(
          sha256.convert(utf8.encode(_proof!)).bytes,
        ).replaceAll('=', ''),
      },
    );
    _check();
    return code = DeviceCode(
      created['id'] as String,
      messaging.origin,
      platform,
      name,
      _secret(),
    );
  }

  /// Sign in once, then resume this same optical channel with the new
  /// authenticated device. The verifier, unlike the QR secret, is never shown.
  Future<MatrixJson> waitForApproval() async {
    final hello = await _message('hello');
    if (code!.login) {
      status('Waiting for browser approval on your other device…');
      await _wait(
        () async => (await _post('poll'))['approved'] == true ? true : null,
      );
      if (!await confirm(
        'Sign in as ${hello['user']}?',
        'Continue only if you scanned this code yourself on your trusted device.',
        'Sign in',
      )) {
        throw StateError('Sign-in cancelled.');
      }
    } else {
      _checkPeer(hello, await _identity());
    }
    return hello;
  }

  Future<MatrixJson> redeem(MatrixJson hello) async {
    final grant = await _post('redeem');
    if (grant['user_id'] != hello['user'] ||
        grant['homeserver'] != hello['issuer']) {
      throw StateError('The approved account changed.');
    }
    _anonymous = false;
    return {...grant, 'verifier': _proof, 'name': code!.name};
  }

  Future<void> receive(MatrixJson hello) async {
    final own = await _identity();
    _checkPeer(hello, own);
    status('Verifying with your other device…');
    await _post('device', own);
    final request = await _message('flow');
    final device = hello['device'] as String;
    _flow = request['flow'] as String;
    await _until(
      device,
      (r) => r['started_here'] == false && r['device_id'] == device,
    );
    await _engine!.verificationAction(_flow!, 'accept');
    final data = await _message('payload');
    if (data['flow'] != _flow) {
      throw StateError('The verification request changed.');
    }
    await _engine!.action({
      'action': 'receive_link',
      'flow': _flow,
      'device': device,
      'fingerprint': hello['fingerprint'],
      'code': data['code'],
    });
    status(
      'Confirm the link on your trusted device. Keys will sync automatically.',
    );
    // A previously verified device can already have its private identity
    // while missing room keys. Wait for approval of this specific link even
    // if the SDK has already retired the completed request.
    final confirmation = await _message('confirmed');
    if (confirmation['flow'] != _flow) {
      throw StateError('The verification request changed.');
    }
    await _wait(() async {
      final state = await _engine!.security();
      if ((state['requests'] as List).cast<MatrixJson>().any(
        (r) => r['id'] == _flow && r['cancelled'] == true,
      )) {
        throw StateError('Device verification was cancelled.');
      }
      return matrixDeviceVerificationComplete(state) &&
              state['has_private_identity'] == true
          ? true
          : null;
    });
    await messaging.completeDeviceVerification();
    await messaging.refreshRooms();
    await close(success: true);
  }

  Future<void> approve(
    DeviceCode scanned,
    Future<void> Function(Uri) launch,
  ) async {
    code = scanned;
    final own = await _identity(trusted: true);
    if (!await confirm(
      scanned.login ? 'Sign in on ${scanned.name}?' : 'Link ${scanned.name}?',
      'Only approve a code shown on your own device. It will get access to ${own['user']} and encrypted history. Never scan a code someone sent you.',
      scanned.login ? 'Approve sign-in' : 'Link device',
    )) {
      throw StateError('Link cancelled.');
    }
    final result = await _post('claim', own);
    if (scanned.login) {
      final path = result['path'] as String;
      if (!path.startsWith('/auth/gravitas/start?')) {
        throw const FormatException();
      }
      status(
        'Finish approval in your browser, then return here. Confirm sign-in on the new device.',
      );
      await launch(Uri.parse(messaging.origin).resolve(path));
    } else {
      status('Waiting for your other device…');
    }
    final target = await _message('device');
    _checkPeer(target, own);
    final device = target['device'] as String;
    status('Checking ${scanned.name}…');
    await _wait(() async {
      final state = await _engine!.security();
      return (state['devices'] as List).cast<MatrixJson>().any(
            (d) => d['device_id'] == device,
          )
          ? true
          : null;
    });
    _flow = (await _engine!.requestVerification(device))['id'] as String;
    await _post('flow', {'flow': _flow});
    await _until(device, (r) => r['ready'] == true && r['device_id'] == device);
    final payload = await _engine!.action({
      'action': 'link_payload',
      'flow': _flow,
      'device': device,
      'fingerprint': target['fingerprint'],
    });
    await _post('payload', {'flow': _flow, 'code': payload['code']});
    await _until(
      device,
      (r) => r['scanned'] == true && r['device_id'] == device,
    );
    if (!await confirm(
      'Trust ${scanned.name}?',
      'Check that ${scanned.name} is asking you to confirm. This shares your encrypted history with device $device.',
      'Trust device',
    )) {
      throw StateError('Verification cancelled.');
    }
    _check();
    await _engine!.verificationAction(_flow!, 'confirm_qr');
    await _post('confirmed', {'flow': _flow});
    await close(success: true);
  }

  Future<void> close({bool success = false}) async {
    if (_closed) return;
    _closed = true;
    if (!success && _flow != null) {
      try {
        await _engine?.verificationAction(_flow!, 'cancel');
      } catch (_) {}
    }
    if (code != null && (!success || _proof != null)) {
      try {
        await messaging.request(
          _anonymous ? '/api/native/qr' : '/api/qr',
          method: 'POST',
          body: {
            'id': code!.id,
            'step': 'cancel',
            if (_proof != null) 'verifier': _proof,
          },
        );
      } catch (_) {}
    }
  }
}
