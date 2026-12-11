import 'dart:io';

import 'package:flutter/foundation.dart';

import 'composer_attachments.dart';

VoidCallback listenForBrowserFilePaste(
  bool Function() focused,
  void Function(Future<List<ComposerFile>>) pasted,
) => () {};

Future<List<ComposerFile>> readClipboardPaths(List<String> paths) async {
  final files = <ComposerFile>[];
  var total = 0;
  for (final path in paths) {
    final file = File(path);
    if (await FileSystemEntity.type(file.path, followLinks: false) !=
        FileSystemEntityType.file) {
      throw StateError('The clipboard contains an unreadable file.');
    }
    total += await file.length();
    checkAttachmentSize(total);
    files.add(
      ComposerFile(
        file.uri.pathSegments.last,
        null,
        await readAttachment(file.openRead()),
      ),
    );
  }
  return files;
}
