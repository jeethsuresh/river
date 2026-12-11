import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import 'composer_attachments.dart';

const sharedFilesChannel = MethodChannel('cool.gravitas.river/shared-files');

bool get supportsSystemFileShare =>
    !kIsWeb && defaultTargetPlatform == TargetPlatform.android;

Future<List<ComposerFile>> nativeFiles(String action) async {
  try {
    final items = await sharedFilesChannel
        .invokeListMethod<Map<Object?, Object?>>(action);
    return [
      for (final item in items ?? const []) ComposerFile.fromChannel(item),
    ];
  } on MissingPluginException {
    return [];
  }
}
