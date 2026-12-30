import 'dart:convert';
import 'dart:typed_data';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:mime/mime.dart';
import 'api.dart';
import 'attachment_limits.dart';
import 'composer_attachments.dart' show cleanFileName;
import 'composer_media_download.dart';
import 'image_preview.dart';
import 'media_widgets.dart';

Future<void> sendMatrixAttachment(
  BuildContext context,
  RiverApi app,
  String room, {
  bool Function()? canSend,
}) async {
  final engine = app.matrix.transport;
  final wire = app.messageWire(room);
  final account = app.accountKey;
  if (wire == null) throw StateError('Room is not available.');
  final picked = await FilePicker.pickFiles(withData: true);
  if (picked == null || !context.mounted) return;
  final file = picked.files.single;
  if (file.size < 1 || file.size > maxAttachmentBytes || file.bytes == null) {
    throw StateError('Choose a non-empty file up to 32 MiB.');
  }
  final confirmed = await showDialog<bool>(
    context: context,
    builder: (ctx) => AlertDialog(
      title: const Text('Send attachment'),
      content: Text(
        '${file.name}\n${!app.sendingUnencrypted(room) && app.wireEncrypted(wire) ? 'Encrypted for this room’s members' : 'Unencrypted. Homeservers can read this file.'}',
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(ctx, false),
          child: const Text('Cancel'),
        ),
        FilledButton(
          onPressed: () => Navigator.pop(ctx, true),
          child: const Text('Send'),
        ),
      ],
    ),
  );
  if (confirmed != true || canSend?.call() == false) return;
  if (account != app.accountKey || app.matrix.transport != engine) {
    throw StateError('Your account changed.');
  }
  final encrypted = await app.sendMatrixFile(
    room,
    file.name,
    lookupMimeType(file.name, headerBytes: file.bytes) ??
        'application/octet-stream',
    file.bytes!,
    expectedWire: wire,
  );
  if (!encrypted && context.mounted && app.accountKey == account) {
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(content: Text('Attachment sent unencrypted')),
    );
  }
}

class MatrixAttachmentCard extends StatefulWidget {
  const MatrixAttachmentCard({
    super.key,
    required this.app,
    required this.content,
    this.sticker = false,
    this.automatic = true,
    this.compact = false,
  });
  final RiverApi app;
  final Json content;
  final bool sticker, compact, automatic;
  @override
  State<MatrixAttachmentCard> createState() => _MatrixAttachmentCardState();
}

class _MatrixAttachmentCardState extends State<MatrixAttachmentCard> {
  Uint8List? bytes;
  bool busy = false;
  String? error;
  int revision = 0;
  Object? source;
  Object get identity => (
    widget.app,
    widget.app.accountKey,
    widget.app.matrixConnected ? widget.app.matrix.transport : null,
    widget.sticker,
    jsonEncode([
      widget.content['msgtype'],
      widget.content['file'],
      widget.content['url'],
    ]),
  );
  bool get automatic =>
      widget.sticker ||
      (widget.automatic && widget.content['msgtype'] == 'm.image');

  @override
  void initState() {
    super.initState();
    source = identity;
    if (automatic) download();
  }

  @override
  void didUpdateWidget(MatrixAttachmentCard oldWidget) {
    super.didUpdateWidget(oldWidget);
    final next = identity;
    if (source != next) {
      source = next;
      revision++;
      bytes = null;
      busy = false;
      error = null;
      if (automatic) download();
    } else if (!oldWidget.automatic && automatic && bytes == null && !busy) {
      download();
    }
  }

  Future<void> download() async {
    final request = ++revision;
    bool current() => mounted && revision == request && source == identity;
    setState(() {
      busy = true;
      error = null;
    });
    try {
      final result = await downloadComposerMedia(widget.app, {
        ...widget.content,
        if (widget.sticker) 'msgtype': 'm.image',
      });
      if (current()) setState(() => bytes = result);
    } catch (_) {
      if (current()) {
        setState(
          () => error =
              'Unable to download and verify this attachment. Try again.',
        );
      }
    } finally {
      if (current()) setState(() => busy = false);
    }
  }

  String? get _filename =>
      widget.content['filename'] as String? ??
      widget.content['body'] as String?;

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      if (bytes case final data?
          when widget.sticker || widget.content['msgtype'] == 'm.image')
        ImagePreview(
          image: MemoryImage(data),
          label: widget.sticker ? 'Sticker' : _filename ?? 'Image',
          height: 240,
          thumbnail: widget.sticker
              ? StickerImage(image: MemoryImage(data))
              : null,
          errorMessage: 'This image cannot be displayed. You can save a copy.',
        ),
      ListTile(
        dense: widget.compact,
        contentPadding: EdgeInsets.zero,
        leading: Icon(switch (widget.content['msgtype']) {
          'm.image' => Icons.image_outlined,
          'm.video' => Icons.video_file_outlined,
          'm.audio' => Icons.audio_file_outlined,
          _ => Icons.attach_file,
        }),
        title: Text(_filename ?? 'Attachment'),
        subtitle: Text(
          error ??
              (widget.content['file'] != null
                  ? 'Encrypted Matrix attachment'
                  : 'Matrix attachment'),
        ),
        trailing: busy
            ? const CircularProgressIndicator()
            : IconButton(
                tooltip: bytes == null ? 'Download attachment' : 'Save a copy',
                icon: Icon(bytes == null ? Icons.download : Icons.save_alt),
                onPressed: bytes == null
                    ? download
                    : () async {
                        try {
                          await FilePicker.saveFile(
                            fileName: cleanFileName(_filename ?? 'attachment'),
                            bytes: bytes,
                          );
                        } catch (_) {
                          if (mounted) {
                            setState(
                              () => error =
                                  'Unable to save this copy. Try again.',
                            );
                          }
                        }
                      },
              ),
      ),
    ],
  );
}
