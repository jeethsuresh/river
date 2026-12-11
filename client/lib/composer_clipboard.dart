import 'package:flutter/foundation.dart'
    show TargetPlatform, defaultTargetPlatform;
import 'package:flutter/services.dart';
import 'package:pasteboard/pasteboard.dart';

import 'composer_attachments.dart';
import 'composer_clipboard_stub.dart'
    if (dart.library.js_interop) 'composer_clipboard_web.dart'
    as browser;
import 'shared_files.dart';

typedef PastedFiles = void Function(Future<List<ComposerFile>> files);

VoidCallback listenForBrowserFilePaste(
  bool Function() focused,
  PastedFiles pasted,
) => browser.listenForBrowserFilePaste(focused, pasted);

Future<List<ComposerFile>> readClipboardFiles() async {
  if (supportsSystemFileShare) return nativeFiles('paste');
  try {
    if (defaultTargetPlatform == TargetPlatform.iOS) {
      final files = await nativeFiles('paste');
      if (files.isNotEmpty) return files;
    }
    final paths = await Pasteboard.files();
    checkFileCount(paths.length);
    if (paths.isNotEmpty) {
      return await browser.readClipboardPaths(paths);
    }
    final image = await Pasteboard.image;
    if (image != null && image.isNotEmpty) {
      checkAttachmentSize(image.length);
      return [ComposerFile('Pasted image.png', 'image/png', image)];
    }
  } on MissingPluginException {
    // A host that offers only plain text still uses Flutter's regular paste.
  }
  return [];
}
