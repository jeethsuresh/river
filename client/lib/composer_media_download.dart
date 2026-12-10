import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:pointycastle/export.dart';

import 'api.dart';
import 'composer_attachments.dart';

Future<Uint8List> downloadComposerMedia(RiverApi app, Json content) async {
  if (app.matrixConnected) {
    return app.matrix.transport.downloadAttachment(content);
  }
  final file = content['file'] as Json?;
  final mxc = mxcUri(file?['url'] ?? content['url']);
  if (mxc == null) throw const FormatException('Invalid Matrix media source.');
  final client = http.Client();
  try {
    final uri = app.uri(
      '/api/public/attachment/${mxc.authority}/${mxc.pathSegments.single}',
    );
    final response = await client
        .send(http.Request('GET', uri)..followRedirects = false)
        .timeout(const Duration(seconds: 15));
    if (response.statusCode != 200) throw StateError('Attachment unavailable.');
    final bytes = await readAttachment(
      response.stream.timeout(const Duration(seconds: 15)),
    );
    return file == null ? bytes : decryptComposerMedia(file, bytes);
  } finally {
    client.close();
  }
}

Uint8List decryptComposerMedia(Json file, Uint8List ciphertext) {
  final key = file['key'] as Json;
  final hash = (file['hashes'] as Json)['sha256'];
  if (file['v'] != 'v2' ||
      key['alg'] != 'A256CTR' ||
      hash != attachmentHash(ciphertext)) {
    throw const FormatException('Matrix attachment verification failed.');
  }
  final secret = base64Url.decode(base64Url.normalize(key['k'] as String));
  final iv = base64.decode(base64.normalize(file['iv'] as String));
  if (secret.length != 32 || iv.length != 16) {
    throw const FormatException('Invalid Matrix attachment key.');
  }
  final cipher = SICStreamCipher(AESEngine())
    ..init(false, ParametersWithIV(KeyParameter(secret), iv));
  return cipher.process(ciphertext);
}

String? reactionMatrixUri(RiverApi app, String source) {
  final candidate = Uri.tryParse(source), base = app.uri('/');
  if (candidate == null ||
      !const {'http', 'https'}.contains(candidate.scheme) ||
      candidate.origin != base.origin) {
    return null;
  }
  final parts = candidate.pathSegments;
  if (parts.length != 5 ||
      parts[0] != 'api' ||
      parts[1] != 'public' ||
      parts[2] != 'attachment') {
    return null;
  }
  return mxcUri('mxc://${parts[3]}/${parts[4]}')?.toString();
}
