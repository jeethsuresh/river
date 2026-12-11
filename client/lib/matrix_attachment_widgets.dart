import 'dart:typed_data';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:mime/mime.dart';
import 'api.dart';
import 'attachment_limits.dart';
import 'media_widgets.dart';
import 'composer_media_download.dart';
import 'composer_attachments.dart' show cleanFileName;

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
        '${file.name}\n${app.canSendUnencrypted(room) && app.wireEncrypted(wire)
            ? 'If encryption is unavailable, River will send this file unencrypted. Homeservers can read unencrypted files.'
            : app.wireEncrypted(wire)
            ? 'Encrypted for this room’s members'
            : 'Unencrypted. Homeservers can read this file.'}',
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
    this.compact = false,
  });
  final RiverApi app;
  final Json content;
  final bool sticker, compact;
  @override
  State<MatrixAttachmentCard> createState() => _MatrixAttachmentCardState();
}

class _MatrixAttachmentCardState extends State<MatrixAttachmentCard> {
  Uint8List? bytes;
  bool busy = false;
  String? error;
  @override
  void initState() {
    super.initState();
    if (widget.sticker) download();
  }

  Future<void> download() async {
    final account = widget.app.accountKey;
    setState(() {
      busy = true;
      error = null;
    });
    try {
      final result = await downloadComposerMedia(widget.app, {
        if (widget.sticker) 'msgtype': 'm.image',
        ...widget.content,
      });
      if (mounted && account == widget.app.accountKey) {
        setState(() => bytes = result);
      }
    } catch (_) {
      if (mounted) {
        setState(
          () => error =
              'Unable to download and verify this attachment. Try again.',
        );
      }
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      if (bytes != null && widget.sticker)
        StickerImage(image: MemoryImage(bytes!))
      else if (bytes != null && widget.content['msgtype'] == 'm.image')
        Image.memory(
          bytes!,
          height: 240,
          fit: BoxFit.contain,
          cacheWidth: 1000,
          errorBuilder: (_, _, _) => const Text(
            'This image cannot be displayed. You can save a copy.',
          ),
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
        title: Text(
          widget.content['filename'] as String? ??
              widget.content['body'] as String? ??
              'Attachment',
        ),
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
                            fileName: cleanFileName(
                              widget.content['filename'] as String? ??
                                  widget.content['body'] as String? ??
                                  'attachment',
                            ),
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
