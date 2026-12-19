import 'dart:async';
import 'dart:convert';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import 'api.dart';
import 'device_link.dart';
import 'matrix_messaging.dart';
import 'matrix_security_widgets.dart' show MatrixQrCamera, MatrixQrPainter;

String get defaultDeviceName => kIsWeb
    ? 'Web browser'
    : switch (defaultTargetPlatform) {
        TargetPlatform.iOS => 'iPhone or iPad',
        TargetPlatform.macOS => 'Mac',
        TargetPlatform.windows => 'Windows PC',
        TargetPlatform.android => 'Android device',
        TargetPlatform.linux => 'Linux computer',
        _ => 'River device',
      };

class DeviceNameField extends StatelessWidget {
  const DeviceNameField({
    super.key,
    required this.initial,
    required this.onChanged,
  });
  final String initial;
  final ValueChanged<String> onChanged;
  @override
  Widget build(BuildContext context) => TextFormField(
    initialValue: initial,
    maxLength: 64,
    onChanged: onChanged,
    decoration: const InputDecoration(
      labelText: 'Device name',
      helperText: 'Shown to people you message',
      helperMaxLines: 2,
    ),
  );
}

Future<bool> confirmLink(
  BuildContext context,
  String title,
  String description,
  String button,
) async =>
    await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        scrollable: true,
        title: Text(title),
        content: Text(description),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: Text(button),
          ),
        ],
      ),
    ) ??
    false;

Future<void> showDeviceCode(
  BuildContext context,
  MatrixMessaging messaging, {
  RiverApi? signIn,
  Future<void> Function()? unencrypted,
  String? deviceName,
}) async {
  final result = await showDialog<String>(
    context: context,
    barrierDismissible: false,
    builder: (_) => _LinkDialog(
      messaging: messaging,
      app: signIn,
      offerFallback: unencrypted != null,
      name: deviceName,
    ),
  );
  if (result == 'unencrypted' && context.mounted) await unencrypted?.call();
}

Future<Uint8List?> readDeviceImage(
  BuildContext context, {
  required bool camera,
}) async {
  if (camera) {
    return showDialog<Uint8List>(
      context: context,
      builder: (_) => const MatrixQrCamera(),
    );
  }
  final file = await FilePicker.pickFiles(
    type: FileType.custom,
    allowedExtensions: ['png', 'jpg', 'jpeg', 'webp'],
    withData: true,
  );
  final image = file?.files.single;
  if (image != null && image.size > 16 * 1024 * 1024) {
    throw StateError('Choose an image smaller than 16 MiB.');
  }
  return image?.bytes;
}

Future<void> scanDeviceCode(
  BuildContext context,
  MatrixMessaging messaging,
  bool camera,
) async {
  final engine = messaging.transport;
  final image = await readDeviceImage(context, camera: camera);
  if (!context.mounted || image == null) return;
  final result = await engine.action({
    'action': 'read_link_image',
    'image': base64Encode(image),
  });
  if (!context.mounted ||
      !messaging.connected ||
      messaging.transport != engine) {
    return;
  }
  final code = DeviceCode.parse(result['code'] as String, messaging.origin);
  await showDialog<String>(
    context: context,
    barrierDismissible: false,
    builder: (_) => _LinkDialog(messaging: messaging, scanned: code),
  );
}

class _LinkDialog extends StatefulWidget {
  const _LinkDialog({
    required this.messaging,
    this.app,
    this.scanned,
    this.offerFallback = false,
    this.name,
  });
  final MatrixMessaging messaging;
  final RiverApi? app;
  final DeviceCode? scanned;
  final bool offerFallback;
  final String? name;
  @override
  State<_LinkDialog> createState() => _LinkDialogState();
}

class _LinkDialogState extends State<_LinkDialog> {
  late String name =
      widget.name ?? widget.messaging.deviceName ?? defaultDeviceName;
  late final link = DeviceLink(
    widget.messaging,
    update,
    (title, text, button) async =>
        mounted && await confirmLink(context, title, text, button),
  );
  String status = 'Preparing a one-time code…';
  MatrixJson? pixels;
  bool started = false, finished = false, handedOff = false;
  @override
  void initState() {
    super.initState();
    if (widget.app == null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) unawaited(start());
      });
    }
  }

  void update(String value) {
    if (mounted) {
      setState(() {
        status = value;
        pixels = null;
      });
    }
  }

  @override
  void dispose() {
    if (!handedOff) unawaited(link.close());
    super.dispose();
  }

  Future<void> start() async {
    if (started) return;
    setState(() => started = true);
    try {
      if (widget.scanned case final DeviceCode scanned) {
        await link.approve(scanned, (url) async {
          if (!mounted ||
              kIsWeb &&
                  !await confirmLink(
                    context,
                    'Approve in your browser',
                    'Finish Gravitas and Matrix sign-in in your browser. Then return here to share your keys.',
                    'Open browser',
                  )) {
            throw StateError('Sign-in cancelled.');
          }
          await widget.messaging.launchTemporaryApproval(url);
        });
        update('Device verified. Encrypted keys can now sync.');
      } else {
        final app = widget.app;
        final code = await link.create(
          app == null
              ? 'verify'
              : kIsWeb
              ? 'web'
              : 'native',
          validDeviceName(name) ? name.trim() : defaultDeviceName,
        );
        if (!mounted) return;
        setState(() {
          pixels = code.pixels();
          status =
              'On your verified device, open Settings → Encryption and devices → Scan device code. This code expires in five minutes. Keep it private.';
        });
        final hello = await link.waitForApproval();
        if (!mounted) return;
        if (app != null) {
          handedOff = true;
          Navigator.pop(context);
          unawaited(app.finishQrSignIn(link, hello));
          return;
        }
        await link.receive(hello);
        update('Device verified. Available messages will appear as keys sync.');
      }
    } catch (e) {
      update(
        e is StateError
            ? e.message
            : 'Could not link this device. Check your connection and try a new code.',
      );
      unawaited(link.close());
    } finally {
      if (mounted) setState(() => finished = true);
    }
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    scrollable: true,
    insetPadding: const EdgeInsets.all(16),
    title: Text(
      widget.app != null
          ? 'Sign in with a QR code'
          : widget.scanned == null
          ? 'Verify session'
          : 'Link a device',
    ),
    content: SizedBox(
      width: 350,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (widget.app != null && !started)
            DeviceNameField(
              initial: name,
              onChanged: (v) => setState(() => name = v),
            )
          else ...[
            if (pixels != null)
              Center(
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 310),
                  child: AspectRatio(
                    aspectRatio: 1,
                    child: Semantics(
                      image: true,
                      label: 'One-time River device QR code',
                      child: CustomPaint(painter: MatrixQrPainter(pixels!)),
                    ),
                  ),
                ),
              ),
            if (!finished && pixels == null) const LinearProgressIndicator(),
            const SizedBox(height: 12),
            Semantics(liveRegion: true, child: Text(status)),
          ],
        ],
      ),
    ),
    actions: [
      if (widget.offerFallback)
        TextButton(
          onPressed: () => Navigator.pop(context, 'unencrypted'),
          child: const Text('Continue unencrypted'),
        ),
      TextButton(
        onPressed: () => Navigator.pop(context),
        child: Text(finished ? 'Close' : 'Cancel'),
      ),
      if (widget.app != null && !started)
        FilledButton(
          onPressed: validDeviceName(name) ? start : null,
          child: const Text('Show sign-in code'),
        ),
    ],
  );
}

class QrSignInProgress extends StatelessWidget {
  const QrSignInProgress({super.key, required this.app});
  final RiverApi app;
  @override
  Widget build(BuildContext context) => PopScope(
    canPop: false,
    child: Scaffold(
      body: SafeArea(
        child: Center(
          child: SingleChildScrollView(
            padding: const EdgeInsets.all(24),
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 380),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const Icon(Icons.devices, size: 48),
                  const SizedBox(height: 16),
                  Text(
                    app.linkError ??
                        'Keep both devices open. Confirm the link on your trusted device to sync your encryption keys.',
                    textAlign: TextAlign.center,
                  ),
                  const SizedBox(height: 16),
                  if (app.signingInWithCode != null) ...[
                    const LinearProgressIndicator(),
                    TextButton(
                      onPressed: () => app.signingInWithCode?.close(),
                      child: const Text('Cancel verification'),
                    ),
                  ] else
                    FilledButton(
                      onPressed: app.dismissLinkError,
                      child: const Text('Continue'),
                    ),
                ],
              ),
            ),
          ),
        ),
      ),
    ),
  );
}
