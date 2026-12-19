import 'package:flutter/material.dart';
import 'api.dart';
import 'device_link.dart';
import 'device_link_widgets.dart';
import 'matrix_security_widgets.dart';

/// Finishes device setup before the account can enter River's messaging UI.
class MatrixSetup extends StatefulWidget {
  const MatrixSetup({super.key, required this.app});
  final RiverApi app;
  @override
  State<MatrixSetup> createState() => _MatrixSetupState();
}

class _MatrixSetupState extends State<MatrixSetup> {
  bool busy = false;
  String deviceName = defaultDeviceName;
  bool temporary = false;
  int attempt = 0;
  String? error;

  Future<void> connect() async {
    if (busy || widget.app.matrix.connecting) return;
    final current = ++attempt;
    setState(() {
      busy = true;
      error = null;
    });
    try {
      await widget.app.connectMessaging(
        temporary: temporary,
        deviceName: deviceName.trim(),
      );
    } catch (e) {
      if (mounted && current == attempt) setState(() => error = '$e');
    } finally {
      if (mounted && current == attempt) setState(() => busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final app = widget.app;
    final connecting = busy || app.matrix.connecting;
    final verifying = app.matrix.connected;
    final waitingForApproval = app.matrix.awaitingTemporaryApproval;
    return PopScope(
      canPop: false,
      child: Scaffold(
        key: const ValueKey('required-matrix-setup'),
        body: SafeArea(
          child: Center(
            child: SingleChildScrollView(
              padding: const EdgeInsets.all(24),
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 480),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    const Icon(Icons.forum_outlined, size: 48),
                    const SizedBox(height: 20),
                    Text(
                      verifying
                          ? 'Verify this device'
                          : 'Connect messaging to finish signing in',
                      style: Theme.of(context).textTheme.headlineSmall,
                    ),
                    const SizedBox(height: 12),
                    Text(
                      'Signed in as ${app.user?['user_id'] ?? app.user?['username'] ?? ''}.',
                    ),
                    const SizedBox(height: 12),
                    if (verifying) ...[
                      if (app.matrix.temporary)
                        const Text(
                          'Temporary session. Sign out when finished.',
                        ),
                      MatrixSecurityPanel(
                        messaging: app.matrix,
                        onboarding: true,
                      ),
                      if (app.matrix.needsDeviceVerification)
                        TextButton(
                          onPressed: busy
                              ? null
                              : () async {
                                  if (!await confirmLink(
                                        context,
                                        'Continue unencrypted?',
                                        'New messages and files from this device in supported private chats will use a separate unencrypted room. Homeservers can read them. Participants may receive invitations. You can verify later in Settings. Old encrypted messages stay locked.',
                                        'Continue unencrypted',
                                      ) ||
                                      !mounted) {
                                    return;
                                  }
                                  try {
                                    await app.matrix.deferVerification();
                                  } catch (_) {
                                    if (mounted) {
                                      setState(
                                        () => error =
                                            'Unable to save this choice. Try again.',
                                      );
                                    }
                                  }
                                },
                          child: const Text(
                            'Continue without a verified device',
                          ),
                        ),
                      if (error != null) Text(error!),
                    ] else ...[
                      const Text(
                        'Connect this device to send and receive messages.',
                      ),
                      const SizedBox(height: 20),
                      if (connecting) ...[
                        const LinearProgressIndicator(),
                        const SizedBox(height: 12),
                        const Text(
                          'Confirm Matrix messaging in your browser, then return to River.',
                        ),
                      ],
                      if (error ?? app.matrix.error case final message?) ...[
                        const SizedBox(height: 12),
                        Text(
                          message,
                          style: TextStyle(
                            color: Theme.of(context).colorScheme.error,
                          ),
                        ),
                      ],
                      const SizedBox(height: 16),
                      if (!connecting && !waitingForApproval)
                        DeviceNameField(
                          initial: deviceName,
                          onChanged: (name) =>
                              setState(() => deviceName = name),
                        ),
                      if (!connecting && !waitingForApproval)
                        CheckboxListTile(
                          contentPadding: EdgeInsets.zero,
                          value: temporary,
                          onChanged: (value) =>
                              setState(() => temporary = value!),
                          title: const Text('Temporary session'),
                          subtitle: const Text(
                            'On a shared device, keep keys in memory until sign-out.',
                          ),
                        ),
                      if (waitingForApproval)
                        FilledButton(
                          onPressed: connecting
                              ? null
                              : app.matrix.openTemporaryApproval,
                          child: const Text('Open sign-in tab'),
                        )
                      else
                        FilledButton.icon(
                          key: const ValueKey('complete-matrix-setup'),
                          onPressed: connecting || !validDeviceName(deviceName)
                              ? null
                              : connect,
                          icon: const Icon(Icons.lock_outline),
                          label: Text(
                            connecting
                                ? 'Connecting…'
                                : 'Connect Matrix and continue',
                          ),
                        ),
                      if (app.matrix.connecting || waitingForApproval)
                        TextButton(
                          onPressed: () async {
                            await app.matrix.cancelConnect();
                            if (mounted) {
                              setState(() {
                                attempt++;
                                busy = false;
                                error = null;
                              });
                            }
                          },
                          child: const Text('Cancel connection'),
                        ),
                    ],
                    TextButton(
                      onPressed: () async {
                        try {
                          await app.logout();
                        } catch (e) {
                          if (mounted) setState(() => error = '$e');
                        }
                      },
                      child: Text(
                        app.matrix.temporary
                            ? 'End temporary session'
                            : 'Sign out',
                      ),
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
}
