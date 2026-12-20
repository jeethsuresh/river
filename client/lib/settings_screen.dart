import 'package:flutter/material.dart';
import 'package:url_launcher/url_launcher.dart';

import 'api.dart';
import 'matrix_security_widgets.dart';
import 'profile_avatar.dart';
import 'release_details.dart';

class SettingsScreen extends StatefulWidget {
  const SettingsScreen({
    super.key,
    required this.app,
    required this.onSignOut,
    this.showSecurity = false,
  });

  final RiverApi app;
  final VoidCallback onSignOut;
  final bool showSecurity;

  @override
  State<SettingsScreen> createState() => _SettingsScreenState();
}

class _SettingsScreenState extends State<SettingsScreen> {
  final security = GlobalKey();
  RiverApi get app => widget.app;

  @override
  void initState() {
    super.initState();
    if (widget.showSecurity) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        final target = security.currentContext;
        if (target != null) Scrollable.ensureVisible(target);
      });
    }
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: const Text('Settings')),
    body: SafeArea(
      child: Align(
        alignment: Alignment.topCenter,
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 760),
          child: SingleChildScrollView(
            key: const PageStorageKey('settings'),
            padding: const EdgeInsets.fromLTRB(16, 20, 16, 32),
            child: ListenableBuilder(
              listenable: app,
              builder: (context, _) => sections(context),
            ),
          ),
        ),
      ),
    ),
  );

  Widget sections(BuildContext context) {
    final username = app.user?['username'] as String? ?? '';
    final userId = app.user?['user_id'] as String?;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _Section(
          title: 'Account',
          child: Card(
            child: Column(
              children: [
                ListTile(
                  leading: RiverProfileAvatar(
                    app: app,
                    name: username,
                    avatarUrl: app.personAvatar(userId ?? ''),
                    size: 40,
                  ),
                  title: Text(
                    username,
                    style: Theme.of(context).textTheme.titleMedium,
                  ),
                  subtitle: Text(userId ?? 'Gravitas account'),
                ),
                const Divider(),
                ListTile(
                  leading: const Icon(Icons.manage_accounts_outlined),
                  title: const Text('Password and app permissions'),
                  subtitle: const Text(
                    'Manage your shared account in Gravitas',
                  ),
                  trailing: const Icon(Icons.open_in_new),
                  onTap: () => launchUrl(
                    Uri.parse('https://gravitas.cool/settings'),
                    mode: LaunchMode.externalApplication,
                  ),
                ),
                ListTile(
                  leading: const Icon(Icons.contacts_outlined),
                  title: const Text('Gravitas contacts'),
                  subtitle: const Text(
                    'Manage your shared contacts and requests',
                  ),
                  trailing: const Icon(Icons.open_in_new),
                  onTap: () => launchUrl(
                    Uri.parse('https://gravitas.cool/contacts'),
                    mode: LaunchMode.externalApplication,
                  ),
                ),
                ListTile(
                  leading: const Icon(Icons.refresh),
                  title: const Text('Reconnect with Gravitas'),
                  subtitle: const Text('Approve new River permissions'),
                  onTap: app.login,
                ),
              ],
            ),
          ),
        ),
        _Section(
          title: 'Messaging',
          child: Card(
            child: SwitchListTile(
              key: const ValueKey('enter-sends-messages'),
              title: const Text('Enter sends messages on desktop'),
              subtitle: const Text(
                'Use Shift+Enter for a new line. Turn off to use Enter for new lines.',
              ),
              value: app.enterSendsMessages,
              onChanged: (enabled) async {
                try {
                  await app.setEnterSendsMessages(enabled);
                } catch (e) {
                  if (context.mounted) {
                    ScaffoldMessenger.of(
                      context,
                    ).showSnackBar(SnackBar(content: Text('$e')));
                  }
                }
              },
            ),
          ),
        ),
        if (app.storeNotificationsSupported)
          _Section(
            title: 'Notifications',
            child: Card(
              child: Column(
                children: [
                  SwitchListTile(
                    title: const Text('Message notifications'),
                    subtitle: Text(
                      app.notificationStoreInstalled
                          ? 'Enable App notifications in Private Store with the same Gravitas account. Message contents stay private.'
                          : 'Install Private Store and enable App notifications to receive messages while River is closed.',
                    ),
                    value: app.storeNotificationsEnabled,
                    onChanged: (enabled) async {
                      try {
                        await app.enableStoreNotifications(enabled);
                      } catch (_) {
                        if (context.mounted) {
                          ScaffoldMessenger.of(context).showSnackBar(
                            const SnackBar(
                              content: Text('Unable to update notifications.'),
                            ),
                          );
                        }
                      }
                    },
                  ),
                  if (app.storeBubblesSupported) ...[
                    const Divider(),
                    ListTile(
                      leading: const Icon(Icons.bubble_chart_outlined),
                      title: const Text('Conversation bubbles'),
                      subtitle: const Text(
                        'Choose which conversations can float over other apps in Android settings.',
                      ),
                      onTap: app.openStoreBubbleSettings,
                    ),
                  ],
                ],
              ),
            ),
          ),
        if (app.matrixEnabled)
          _Section(
            key: security,
            title: 'Encryption and devices',
            child: MatrixSecurityPanel(messaging: app.matrix),
          ),
        const _Section(
          title: 'Version',
          child: Card(
            child: Padding(padding: EdgeInsets.all(16), child: ReleaseDetails()),
          ),
        ),
        OutlinedButton.icon(
          onPressed: widget.onSignOut,
          icon: const Icon(Icons.logout),
          label: Text(
            app.matrixEnabled && app.matrix.temporary
                ? 'End temporary session'
                : 'Sign out of River',
          ),
        ),
      ],
    );
  }
}

class _Section extends StatelessWidget {
  const _Section({super.key, required this.title, required this.child});
  final String title;
  final Widget child;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.only(bottom: 24),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Semantics(
          header: true,
          child: Text(title, style: Theme.of(context).textTheme.titleLarge),
        ),
        const SizedBox(height: 8),
        child,
      ],
    ),
  );
}
