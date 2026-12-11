import 'dart:convert';
import 'dart:typed_data' show BytesBuilder;

import 'package:crypto/crypto.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart';
import 'package:mime/mime.dart';

import 'api.dart';
import 'attachment_limits.dart';

const maxComposerFiles = 8;

class ComposerFile {
  ComposerFile(String name, String? mime, this.bytes, {this.sticker = false})
    : name = cleanFileName(name),
      mime =
          lookupMimeType(name, headerBytes: bytes) ??
          (mime != null && RegExp(r'^[\w.+-]+/[\w.+-]+$').hasMatch(mime)
              ? mime
              : 'application/octet-stream');

  factory ComposerFile.fromChannel(Map<Object?, Object?> data) => ComposerFile(
    data['name'] as String,
    data['mime'] as String?,
    data['bytes'] as Uint8List,
  );

  final String name, mime;
  final Uint8List bytes;
  final bool sticker;
  final transaction = transactionId();

  bool get isImage => mime.startsWith('image/');
}

String cleanFileName(String name) {
  final clean = name
      .split(RegExp(r'[/\\]'))
      .last
      .replaceAll(RegExp(r'[\x00-\x1f\x7f]'), '')
      .trim();
  return clean.isEmpty
      ? 'Attachment'
      : String.fromCharCodes(clean.runes.take(160));
}

Future<List<ComposerFile>> pickComposerFiles({bool sticker = false}) async {
  final picked = await FilePicker.pickFiles(
    allowMultiple: !sticker,
    type: sticker ? FileType.image : FileType.any,
    withData: kIsWeb,
    withReadStream: !kIsWeb,
  );
  if (picked == null) return [];
  checkFileCount(picked.files.length);
  return Future.wait([
    for (final file in picked.files)
      (() async {
        checkAttachmentSize(file.size);
        return ComposerFile(
          file.name,
          null,
          file.bytes ?? await readAttachment(file.readStream!),
          sticker: sticker,
        );
      })(),
  ]);
}

void checkFileCount(int count) {
  if (count > maxComposerFiles) {
    throw StateError('Choose up to $maxComposerFiles files at a time.');
  }
}

void checkAttachmentSize(int size) {
  if (size <= 0 || size > maxAttachmentBytes) {
    throw StateError('Choose non-empty files up to 32 MiB.');
  }
}

Future<Uint8List> readAttachment(Stream<List<int>> input) async {
  final buffer = BytesBuilder(copy: false);
  await for (final chunk in input) {
    if (buffer.length + chunk.length > maxAttachmentBytes) {
      throw StateError('Choose files up to 32 MiB.');
    }
    buffer.add(chunk);
  }
  checkAttachmentSize(buffer.length);
  return buffer.takeBytes();
}

class AttachmentDraft extends ChangeNotifier {
  AttachmentDraft([Iterable<ComposerFile> initial = const []]) {
    _files.addAll(initial);
  }

  final _files = <ComposerFile>[];
  final _uploads = <ComposerFile, Json>{};
  bool _disposed = false;
  List<ComposerFile> get files => List.unmodifiable(_files);
  bool get isNotEmpty => _files.isNotEmpty;

  void add(List<ComposerFile> incoming) {
    if (incoming.isEmpty) return;
    checkFileCount(_files.length + incoming.length);
    var total = 0;
    for (final file in [..._files, ...incoming]) {
      checkAttachmentSize(file.bytes.length);
      total += file.bytes.length;
      if (file.sticker && !file.isImage) {
        throw StateError('Choose an image for the sticker.');
      }
    }
    if (total > maxAttachmentBytes) {
      throw StateError('Choose files totaling up to 32 MiB per draft.');
    }
    _files.addAll(incoming);
    notifyListeners();
  }

  void remove(ComposerFile file) {
    if (_disposed || !_files.remove(file)) return;
    _uploads.remove(file);
    notifyListeners();
  }

  void clear() {
    _files.clear();
    _uploads.clear();
    notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    _files.clear();
    _uploads.clear();
    super.dispose();
  }

  Future<Json> upload(
    RiverApi app,
    ComposerFile file, {
    bool encrypted = true,
  }) async {
    final existing = _uploads[file];
    if (existing != null) return existing;
    final result = await app.uploadComposerFile(file, encrypted: encrypted);
    if (_files.contains(file)) _uploads[file] = result;
    return result;
  }

  Future<String> appendToBody(
    RiverApi app,
    String body, {
    required bool Function() current,
  }) async {
    final parts = [if (body.isNotEmpty) body];
    for (final file in files) {
      if (!current()) throw StateError('The destination changed.');
      final upload = await this.upload(app, file);
      if (!current()) throw StateError('The destination changed.');
      parts.add(composerFileMarkdown(upload, sticker: file.sticker));
    }
    return parts.join('\n\n');
  }
}

const _attachmentStart = '[Attachment](river-media:';
final _attachmentPattern = RegExp(
  r'^\[Attachment\]\(river-media:([\w-]{1,4096})\)$',
);

String composerFileMarkdown(Json content, {required bool sticker}) =>
    '$_attachmentStart${base64Url.encode(utf8.encode(jsonEncode({...content, if (sticker) "sticker": true}))).replaceAll('=', '')})';

Json? composerFileFromMarkdown(String line) {
  final token = _attachmentPattern.firstMatch(line)?[1];
  if (token == null) return null;
  try {
    final content = jsonDecode(
      utf8.decode(base64Url.decode(base64Url.normalize(token))),
    );
    if (content is! Json ||
        content['body'] is! String ||
        !const {
          'm.file',
          'm.image',
          'm.audio',
          'm.video',
        }.contains(content['msgtype']) ||
        content['file'] is! Json ||
        mxcUri((content['file'] as Json)['url']) == null) {
      return null;
    }
    return content;
  } catch (_) {
    return null;
  }
}

Uri? mxcUri(Object? raw) {
  if (raw is! String ||
      !RegExp(
        r'^mxc://[A-Za-z0-9.:-]{1,253}/[A-Za-z0-9_-]{1,255}$',
      ).hasMatch(raw)) {
    return null;
  }
  final uri = Uri.tryParse(raw);
  return uri != null && uri.host.isNotEmpty ? uri : null;
}

String attachmentHash(Uint8List bytes) =>
    base64.encode(sha256.convert(bytes).bytes).replaceAll('=', '');
