import 'dart:js_interop';

import 'package:flutter/foundation.dart';
import 'package:web/web.dart' as web;

import 'composer_attachments.dart';

VoidCallback listenForBrowserFilePaste(
  bool Function() focused,
  void Function(Future<List<ComposerFile>>) pasted,
) {
  final listener = ((web.Event event) {
    if (!focused()) return;
    final files = (event as web.ClipboardEvent).clipboardData?.files;
    if (files == null || files.length == 0) return;
    event.preventDefault();
    event.stopImmediatePropagation();
    pasted(() async {
      checkFileCount(files.length);
      final result = <ComposerFile>[];
      var total = 0;
      for (var i = 0; i < files.length; i++) {
        final file = files.item(i)!;
        total += file.size;
        checkAttachmentSize(file.size);
        checkAttachmentSize(total);
        final bytes = (await file.arrayBuffer().toDart).toDart.asUint8List();
        result.add(ComposerFile(file.name, file.type, bytes));
      }
      return result;
    }());
  }).toJS;
  web.window.addEventListener('paste', listener, true.toJS);
  return () => web.window.removeEventListener('paste', listener, true.toJS);
}

Future<List<ComposerFile>> readClipboardPaths(List<String> paths) async => [];
