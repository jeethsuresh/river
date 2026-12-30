import 'dart:async';
import 'dart:convert';
import 'dart:math' show max;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import 'gravitas_navigation.dart';

import 'package:flutter/services.dart';

import 'api.dart';
import 'store_notifications.dart';
import 'ios_push.dart';
import 'notification_runtime.dart';
import 'username_login.dart';
import 'publishing_widgets.dart';
import 'friends_sidebar.dart';
import 'friends_view.dart';
import 'content_widgets.dart';
import 'workspace_widgets.dart';
import 'settings_screen.dart';
import 'home_widgets.dart';
import 'river_feedback.dart';
import 'river_design.dart';
import 'profile_avatar.dart';
import 'destination_widgets.dart';
import 'matrix_setup.dart';
import 'matrix_security_widgets.dart' show confirmIdentityChanges;
import 'device_link_widgets.dart';
import 'matrix_timeline.dart';
import 'call_widgets.dart';
import 'rich_composer.dart';
import 'composer_attachments.dart';
import 'share_destination.dart';
import 'shared_files.dart';
import 'media_widgets.dart';
import 'conversation_media_settings.dart';

import 'package:flutter_quill/flutter_quill.dart'
    show FlutterQuillLocalizations;

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  if (StoreNotifications.supported) {
    final app = RiverApi()..active = false;
    await NotificationRuntime(app, (startup) {
      runApp(RiverApp(api: app, startup: startup));
    }).start();
  } else {
    runApp(const RiverApp());
  }
}

const blue = riverAccent, ink = riverInk, muted = riverMuted;

class RiverApp extends StatefulWidget {
  const RiverApp({super.key, this.api, this.boot = true, this.startup});
  final RiverApi? api;
  final bool boot;
  final Future<void>? startup;
  @override
  State<RiverApp> createState() => _RiverAppState();
}

class _RiverAppState extends State<RiverApp> with WidgetsBindingObserver {
  late final app = widget.api ?? RiverApi();
  Future<void> _startup = Future.value();
  int _notificationRequest = 0;
  bool _receivingShare = false;
  bool _shareQueued = false;
  GravitasNavigationObserver _history = GravitasNavigationObserver();
  var _navigator = GlobalKey<NavigatorState>();
  String? _navigationAccount;
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    app.reviewIdentityChanges = (users) async {
      final context = _navigator.currentContext;
      if (!mounted || context == null) return false;
      return confirmIdentityChanges(context, users);
    };
    if (supportsSystemFileShare && widget.boot) {
      sharedFilesChannel.setMethodCallHandler((call) async {
        if (call.method == 'received') await receiveShare();
      });
    }
    if (StoreNotifications.supported) {
      StoreNotifications.channel.setMethodCallHandler((call) async {
        if (call.method == 'opened' && call.arguments is Map) {
          await openNotification(resumeAuthentication: true);
        }
      });
    }
    if (IOSPush.supported) {
      IOSPush.channel.setMethodCallHandler((call) async {
        if (call.method == 'opened') {
          await openNotification(resumeAuthentication: true);
        }
      });
    }
    if (widget.boot) {
      _startup = widget.startup ?? app.boot();
      unawaited(
        _startup.then((_) async {
          if (!mounted) return;
          app.active =
              WidgetsBinding.instance.lifecycleState ==
              AppLifecycleState.resumed;
          await openNotification();
          await receiveShare();
        }),
      );
    }
  }

  Future<void> receiveShare() async {
    if (!supportsSystemFileShare || !widget.boot) return;
    if (_receivingShare) {
      _shareQueued = true;
      return;
    }
    _receivingShare = true;
    try {
      await _startup;
      await WidgetsBinding.instance.endOfFrame;
      final account = app.accountKey;
      final context = _navigator.currentState?.overlay?.context;
      if (!mounted || context == null || app.loading) return;
      final files = await nativeFiles('takeShare');
      if (!context.mounted ||
          !mounted ||
          account != app.accountKey ||
          files.isEmpty) {
        return;
      }
      if (app.user == null || !app.matrixConnected) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text(
              'Sign in and connect Matrix in River, then share the files again.',
            ),
          ),
        );
        return;
      }
      await chooseShareDestination(context, app, files);
    } catch (error) {
      final context = _navigator.currentState?.overlay?.context;
      if (context != null && context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Could not open shared files. $error')),
        );
      }
    } finally {
      _receivingShare = false;
      if (_shareQueued && mounted) {
        _shareQueued = false;
        unawaited(receiveShare());
      }
    }
  }

  Future<void> openNotification({bool resumeAuthentication = false}) async {
    // A bubble can take the shared engine during its first account restoration.
    await _startup;
    if (!mounted) return;
    final notification = IOSPush.supported
        ? await IOSPush.takeOpen()
        : await StoreNotifications.call('takeOpen');
    if (notification.isEmpty || !mounted) return;
    final request = ++_notificationRequest;
    if (resumeAuthentication) await app.resumeAuthentication();
    if (!mounted || request != _notificationRequest) return;
    await _openNotificationConversation(notification);
  }

  Future<void> _openNotificationConversation(Json notification) async {
    final account = app.accountKey;
    await app.openStoreNotification(notification);
    if (mounted &&
        account == app.accountKey &&
        app.user?['issuer'] == 'https://gravitas.cool' &&
        notification['subject'] == app.user?['sub'] &&
        app.selected != null &&
        app
            .conversationWires(app.selected!)
            .contains(notification['room_id'])) {
      // A shared engine can still have a thread or dialog over its chat shell.
      _navigator.currentState?.popUntil((route) => route.isFirst);
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed) {
      app.active = false;
    } else {
      unawaited(
        _startup.then((_) async {
          if (!mounted ||
              WidgetsBinding.instance.lifecycleState !=
                  AppLifecycleState.resumed) {
            return;
          }
          app.active = true;
          await app.resumeAuthentication();
          await app.refreshStoreNotifications();
          await openNotification();
          await receiveShare();
        }),
      );
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    if (supportsSystemFileShare && widget.boot) {
      sharedFilesChannel.setMethodCallHandler(null);
    }
    app.dispose();
    if (StoreNotifications.supported) {
      StoreNotifications.channel.setMethodCallHandler(null);
    }
    if (IOSPush.supported) {
      IOSPush.channel.setMethodCallHandler(null);
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AnimatedBuilder(
    animation: app,
    builder: (_, _) {
      if (_navigationAccount != app.accountKey) {
        _navigationAccount = app.accountKey;
        _history.clear();
        _history = GravitasNavigationObserver();
        _navigator = GlobalKey<NavigatorState>();
      }
      return MaterialApp(
        key: ValueKey(app.accountKey),
        navigatorKey: _navigator,
        navigatorObservers: [_history],
        title: 'River',
        builder: (context, child) => LinkedImageScope(
          cache: app.linkedImages,
          memoryOnly: app.matrixConnected && app.matrix.temporary,
          networkAvailable: !app.networkUnavailable,
          child: GravitasNavigation(observer: _history, child: child!),
        ),
        localizationsDelegates:
            FlutterQuillLocalizations.localizationsDelegates,
        debugShowCheckedModeBanner: false,
        theme: riverTheme(),
        home: app.signingInWithCode != null || app.linkError != null
            ? QrSignInProgress(app: app)
            : app.loading
            ? const Scaffold(body: Center(child: CircularProgressIndicator()))
            : app.requiresMatrixSetup
            ? MatrixSetup(app: app)
            : deepLink() ?? RiverShell(key: ValueKey(app.accountKey), app: app),
      );
    },
  );
  Widget? deepLink() {
    final parts = Uri.base.pathSegments;
    if (parts.length == 2 && parts[0] == 'posts' && parts[1].startsWith(r'$')) {
      return PostScreen(app: app, event: parts[1]);
    }
    if (parts.length == 3 && parts[0] == 'spaces' && parts[2] == 'posts') {
      return BlogScreen(app: app, room: parts[1]);
    }
    return null;
  }
}

class RiverShell extends StatefulWidget {
  const RiverShell({super.key, required this.app});
  final RiverApi app;
  @override
  State<RiverShell> createState() => _RiverShellState();
}

class _RiverShellState extends State<RiverShell> {
  RiverApi get app => widget.app;
  final destinationHistory = GlobalKey<HistoryBoundaryState>();
  String section = 'Home', filter = 'Chat', conversationQuery = '';
  String? friendsPerson;
  bool searchOpen = false, spaceChat = false;
  final draft = TextEditingController();
  final timeline = ScrollController();
  String? renderedList, renderedLast;
  bool newMessages = false;
  final knownMessageIds = <String>{};
  final arrivingMessageIds = <String, DateTime>{};
  String? sendStatus, sendStatusRoom;
  Timer? sendStatusTimer;
  final collapsed = <String>{};
  @override
  void initState() {
    super.initState();
    timeline.addListener(scrolled);
    draft.addListener(composerChanged);
  }

  void scrolled() {
    if (timeline.hasClients && timeline.position.extentBefore < 60) {
      if (newMessages) setState(() => newMessages = false);
      markVisibleRead();
    }
  }

  void markVisibleRead() {
    if (!app.active || !(ModalRoute.of(context)?.isCurrent ?? true)) return;
    final id = app.selected;
    if (id == null) return;
    final seen = <String?>{};
    for (final event in app.events.reversed) {
      if (event['event_id'] case final String eventId
          when seen.add(event['room_id'] as String?)) {
        unawaited(action(() => app.markRead(id, eventId)));
      }
    }
  }

  void scrollLatest(String id) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || app.selected != id || !timeline.hasClients) return;
      timeline.jumpTo(timeline.position.minScrollExtent);
      markVisibleRead();
    });
  }

  bool _bindingComposer = false;
  int _composerRevision = 0;
  String? _composerAccount;
  final _lastDraftWrites = <String, String>{};
  String? retryTxn, retryPayload, retryWire;

  Json composerSnapshot() => {
    'text': draft.text,
    'txn': retryTxn,
    'payload': retryPayload,
    'wire': retryWire,
  };

  void composerChanged() {
    if (!_bindingComposer) {
      _composerRevision++;
      unawaited(persistComposer());
    }
  }

  Future<void> persistComposer() async {
    final room = composerRoom;
    if (room != null) await saveComposer(room, composerSnapshot());
  }

  Future<void> saveComposer(String room, Json value) async {
    if (!app.matrixConnected || _composerAccount != app.accountKey) return;
    final encoded = jsonEncode(value);
    if (_lastDraftWrites[room] == encoded) return;
    _lastDraftWrites[room] = encoded;
    await app.saveDraft(
      room,
      value['text'] == '' && value['txn'] == null ? null : value,
    );
    if (app.cacheError != null && _lastDraftWrites[room] == encoded) {
      _lastDraftWrites.remove(room);
    }
  }

  String? composerRoom;
  final attachmentDrafts = <String, AttachmentDraft>{};
  AttachmentDraft get composerFiles =>
      attachmentDrafts.putIfAbsent(composerRoom ?? '', AttachmentDraft.new);

  final drafts =
      <String, ({String text, String? txn, String? payload, String? wire})>{};

  void bindComposer() {
    final id = app.selected;
    final room = id == null ? null : app.matrixRoom(id) ?? id;
    if (_composerAccount != app.accountKey) {
      drafts.clear();
      for (final draft in attachmentDrafts.values) {
        draft.dispose();
      }
      attachmentDrafts.clear();
      _lastDraftWrites.clear();
      composerRoom = null;
      _composerAccount = app.accountKey;
    }
    if (room == composerRoom) return;
    unawaited(persistComposer());
    _bindingComposer = true;
    if (composerRoom != null) {
      drafts[composerRoom!] = (
        text: draft.text,
        txn: retryTxn,
        payload: retryPayload,
        wire: retryWire,
      );
    }
    final saved = drafts.remove(room);
    composerRoom = room;
    draft.text = saved?.text ?? '';
    retryTxn = saved?.txn;
    retryPayload = saved?.payload;
    retryWire = saved?.wire;
    _bindingComposer = false;
    final revision = ++_composerRevision, account = app.accountKey;
    if (saved == null && room != null && app.matrixConnected) {
      unawaited(
        (() async {
          try {
            final value = await app.draft(room);
            if (!mounted ||
                account != app.accountKey ||
                room != composerRoom ||
                revision != _composerRevision ||
                value == null) {
              return;
            }
            setState(() {
              _bindingComposer = true;
              draft.text = value['text'] as String? ?? '';
              retryTxn = value['txn'] as String?;
              retryPayload = value['payload'] as String?;
              retryWire = value['wire'] as String?;
              _bindingComposer = false;
            });
            if ((value['files'] as List?)?.isNotEmpty ?? false) {
              ScaffoldMessenger.of(context).showSnackBar(
                const SnackBar(
                  content: Text(
                    'Old peer attachments were removed from this draft. Attach the files again.',
                  ),
                ),
              );
              await persistComposer();
            }
          } catch (_) {
            // Keep an editable composer when local storage cannot be opened.
          }
        })(),
      );
    }
  }

  final scaffold = GlobalKey<ScaffoldState>();
  bool continuingBack = false;
  bool sending = false;

  Future<void> handleBack(Object? result, {bool wide = false}) async {
    if (continuingBack) return;
    final shell = scaffold.currentState;
    if (shell == null) return;
    if (shell.isDrawerOpen &&
        destinationHistory.currentState?.hasBack == true) {
      shell.closeDrawer();
      return;
    }
    if (destinationHistory.currentState?.back() == true) {
      shell.closeDrawer();
      return;
    }
    if (!wide && !shell.isDrawerOpen) {
      shell.openDrawer();
      return;
    }

    final navigator = Navigator.of(context);
    final route = ModalRoute.of(context);
    // Remove the drawer's local history before continuing the original Back.
    // Otherwise the second gesture would only close the drawer.
    shell.closeDrawer();
    setState(() => continuingBack = true);
    await WidgetsBinding.instance.endOfFrame;
    try {
      if (mounted && route?.isCurrent == true) {
        if (!await navigator.maybePop(result)) await SystemNavigator.pop();
      }
    } finally {
      if (mounted) setState(() => continuingBack = false);
    }
  }

  @override
  void dispose() {
    sendStatusTimer?.cancel();
    timeline.dispose();
    draft.dispose();
    for (final draft in attachmentDrafts.values) {
      draft.dispose();
    }
    super.dispose();
  }

  Future<void> action(Future<void> Function() operation) async {
    try {
      await operation();
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text('$e')));
      }
    }
  }

  String get activeDestination {
    final group = app.selected == null ? null : app.group(app.selected!);
    if (group == null) return section;
    if (supportsRiverEntries(app, group) &&
        ['Forums', 'Posts'].contains(section)) {
      return section;
    }
    return roomDestination(app, group);
  }

  void open(String? id, {String? destination, String? friend}) {
    scaffold.currentState?.closeDrawer();
    final group = id == null ? null : app.group(id);
    final target =
        destination ?? (group == null ? 'Home' : roomDestination(app, group));
    setState(() {
      section = target;
      friendsPerson = friend;
      filter = target == 'Posts'
          ? 'Posts'
          : target == 'Forums'
          ? 'Discussions'
          : 'Chat';
      spaceChat = false;
    });
    unawaited(app.open(id));
  }

  Future<void> composeEntry(String destination) async {
    final spaces = destinationGroups(
      app,
      destination,
    ).where((g) => g['membership'] == 'join').toList();
    final room = await showDialog<String>(
      context: context,
      builder: (ctx) => SimpleDialog(
        title: Text(
          destination == 'Posts'
              ? 'Post to a community'
              : 'Start a community discussion',
        ),
        children: [
          if (spaces.isEmpty)
            const Padding(
              padding: EdgeInsets.all(20),
              child: Text('Join or create a River community first.'),
            ),
          for (final space in spaces)
            SimpleDialogOption(
              onPressed: () => Navigator.pop(ctx, space['id']),
              child: Text(space['name'] as String),
            ),
        ],
      ),
    );
    if (room == null || !mounted) return;
    open(room, destination: destination);
    await showDialog<bool>(
      context: context,
      builder: (_) => EntryEditor(
        app: app,
        room: room,
        kind: destination == 'Posts' ? 'post' : 'discussion',
      ),
    );
  }

  Future<String?> ask(String title, String label, {int maxLength = 160}) async {
    final c = TextEditingController();
    final result = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(title),
        content: TextField(
          controller: c,
          autofocus: true,
          maxLength: maxLength,
          decoration: InputDecoration(labelText: label),
          onSubmitted: (v) {
            if (v.trim().isNotEmpty) Navigator.pop(ctx, v.trim());
          },
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () {
              if (c.text.trim().isNotEmpty) {
                Navigator.pop(ctx, c.text.trim());
              }
            },
            child: const Text('Continue'),
          ),
        ],
      ),
    );
    await Future<void>.delayed(const Duration(milliseconds: 300));
    c.dispose();
    return result;
  }

  Future<void> create(String kind) async {
    if (kind == 'dm' || kind == 'matrix') {
      final created = await showDialog<bool>(
        context: context,
        builder: (_) =>
            ConversationPicker(app: app, matrixOnly: kind == 'matrix'),
      );
      if (created == true && mounted) {
        setState(() {
          final group = app.selected == null ? null : app.group(app.selected!);
          section = group == null ? 'Chats' : roomDestination(app, group);
          filter = 'Chat';
        });
      }
      return;
    }
    final name = await ask(
      kind == 'space' ? 'Create community' : 'New conversation',
      kind == 'space' ? 'Community name' : 'Conversation name',
    );
    if (name != null) {
      await action(() => app.create(name, kind));
      if (mounted) {
        setState(() {
          section = kind == 'space' ? 'Communities' : 'Chats';
          filter = 'Chat';
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    if (app.user == null) {
      return app.finishingNativeSignIn ? finishSignIn() : welcome();
    }
    bindComposer();
    final group = app.groups.where((g) => g['id'] == app.selected).firstOrNull;
    return LayoutBuilder(
      builder: (context, box) {
        final wide = box.maxWidth >= 1000;
        final body = Column(
          children: [
            if (app.connectionWarning case final warning?)
              MaterialBanner(
                key: const ValueKey('network-unavailable'),
                leading: const Icon(Icons.sync_problem),
                content: Text(warning),
                actions: [
                  TextButton(
                    onPressed: () => action(app.retryConnections),
                    child: const Text('Retry'),
                  ),
                ],
              ),
            if (app.cacheError != null)
              MaterialBanner(
                content: Text(app.cacheError!),
                actions: [
                  TextButton(
                    onPressed: () => app.refresh(),
                    child: const Text('Retry'),
                  ),
                ],
              ),
            if (app.matrixEnabled && !app.matrixConnected)
              MaterialBanner(
                content: Text(
                  app.matrix.error ??
                      (app.matrix.connecting
                          ? 'Confirm Matrix messaging in your browser, then return to River.'
                          : 'Connect this device to send encrypted messages. Your draft stays here.'),
                ),
                actions: [
                  TextButton(
                    key: const ValueKey('connect-matrix'),
                    onPressed: app.matrix.connecting
                        ? null
                        : () => action(() async {
                            if (app.user != null) {
                              await app.matrix.bind(app.user!);
                            }
                            await app.matrix.connect();
                            if (app.matrixConnected) await app.refresh();
                          }),
                    child: Text(
                      app.matrix.connecting ? 'Connecting…' : 'Connect',
                    ),
                  ),
                  TextButton(
                    onPressed: () => settings(showSecurity: true),
                    child: const Text('Device security'),
                  ),
                ],
              ),
            if (app.friendsStatus == 403)
              MaterialBanner(
                content: const Text(
                  'Reconnect with Gravitas to approve contacts access and find your River friends.',
                ),
                actions: [
                  TextButton(
                    onPressed: () => action(app.login),
                    child: const Text('Reconnect'),
                  ),
                ],
              ),
            if (app.error != null)
              MaterialBanner(
                content: Text(app.error!),
                actions: [
                  TextButton(
                    onPressed: () => app.refresh(),
                    child: const Text('Retry'),
                  ),
                ],
              ),
            if (!wide) RiverCallBar(api: app),
            Expanded(
              child: group != null
                  ? groupView(group)
                  : section == 'Friends'
                  ? FriendsView(
                      key: ValueKey(friendsPerson),
                      app: app,
                      initialQuery: friendsPerson ?? '',
                      onConversation: () => setState(() {
                        section = 'Chats';
                        filter = 'Chat';
                        friendsPerson = null;
                      }),
                    )
                  : riverDestinations.any((d) => d.name == section)
                  ? RiverDestinationView(
                      key: ValueKey(section),
                      app: app,
                      destination: section,
                      open: (id) => open(id, destination: section),
                      create: create,
                      friends: () => open(null, destination: 'Friends'),
                      compose: () => composeEntry(section),
                      thread: (room, event) =>
                          openRiverThread(context, app, room, event),
                    )
                  : home(),
            ),
          ],
        );
        return HistoryBoundary(
          key: destinationHistory,
          interceptBack: false,
          value: (
            section: section,
            room: app.selected,
            filter: filter,
            spaceChat: spaceChat,
            friendsPerson: friendsPerson,
          ),
          restore: (visit) {
            setState(() {
              section = visit.section;
              filter = visit.filter;
              spaceChat = visit.spaceChat;
              friendsPerson = visit.friendsPerson;
            });
            unawaited(app.open(visit.room));
          },
          child: PopScope<Object?>(
            canPop: continuingBack,
            onPopInvokedWithResult: (didPop, result) {
              if (!didPop) unawaited(handleBack(result, wide: wide));
            },
            child: Scaffold(
              key: scaffold,
              appBar: wide || group?['membership'] == 'join'
                  ? null
                  : AppBar(
                      title: Text(
                        group?['name'] as String? ?? 'River',
                        style: const TextStyle(fontWeight: FontWeight.w800),
                      ),
                      actions: [
                        IconButton(
                          tooltip: 'Refresh',
                          onPressed: () => app.refresh(),
                          icon: const Icon(Icons.refresh),
                        ),
                      ],
                    ),
              bottomNavigationBar: wide || group != null
                  ? null
                  : mobileDestinations(),
              drawer: wide
                  ? null
                  : Drawer(child: SafeArea(child: navigation())),
              // Android's system Back gesture owns the edge swipe. Letting the
              // drawer also recognize it can open it before Back is committed,
              // causing that same gesture to continue navigation as well.
              drawerEnableOpenDragGesture:
                  kIsWeb ||
                  Theme.of(context).platform != TargetPlatform.android,
              body: SafeArea(
                bottom: false,
                child: Row(
                  children: [
                    if (wide) SizedBox(width: 248, child: navigation()),
                    if (wide) const VerticalDivider(width: 1),
                    Expanded(child: body),
                  ],
                ),
              ),
            ),
          ),
        );
      },
    );
  }

  Widget finishSignIn() => Scaffold(
    key: const ValueKey('finish-native-sign-in'),
    body: SafeArea(
      child: Center(
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(28),
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 480),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              mainAxisSize: MainAxisSize.min,
              children: [
                const Icon(Icons.waves_rounded, color: blue, size: 64),
                const SizedBox(height: 20),
                Text(
                  'Finish signing in',
                  style: Theme.of(context).textTheme.headlineSmall,
                ),
                const SizedBox(height: 12),
                const Text(
                  'Your River device is linked. River could not load your account. Retry to continue with the sign-in you already approved.',
                ),
                if (app.error != null) ...[
                  const SizedBox(height: 12),
                  Text(
                    app.error!,
                    style: TextStyle(
                      color: Theme.of(context).colorScheme.error,
                    ),
                  ),
                ],
                const SizedBox(height: 20),
                FilledButton(
                  onPressed: () => action(app.boot),
                  child: const Text('Retry sign-in'),
                ),
                TextButton(
                  onPressed: () => action(app.logout),
                  child: const Text('Sign out'),
                ),
              ],
            ),
          ),
        ),
      ),
    ),
  );

  Widget welcome() => Scaffold(
    body: Center(
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(28),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 480),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Icon(Icons.waves_rounded, color: blue, size: 64),
              const SizedBox(height: 20),
              const Text(
                'river',
                style: TextStyle(
                  fontSize: 52,
                  fontWeight: FontWeight.w800,
                  color: ink,
                  letterSpacing: -2,
                ),
              ),
              const SizedBox(height: 18),
              const Text(
                'A little closer,\nwherever you are.',
                style: TextStyle(
                  fontSize: 32,
                  fontWeight: FontWeight.w700,
                  height: 1.15,
                ),
              ),
              const SizedBox(height: 16),
              const Text(
                'Your Gravitas spaces, conversations and ideas, together in one place.',
                style: TextStyle(fontSize: 17, color: muted),
              ),
              const SizedBox(height: 32),
              UsernameLogin(
                defaultDomain: app.defaultDomain,
                onContinue: !kIsWeb || app.grantAccessRequired
                    ? () => app.login()
                    : null,
                accessRequired: app.grantAccessRequired,
                accessDenied: app.accessDenied,
                onSubmit: (username) => app.login(username: username),
                onRegister: () => app.login(register: true),
              ),
              if (app.matrixEnabled && app.pairingLabel == null)
                OutlinedButton.icon(
                  onPressed: () =>
                      showDeviceCode(context, app.matrix, signIn: app),
                  icon: const Icon(Icons.qr_code),
                  label: const Text('Sign in with a QR code'),
                ),
              if (app.pairingLabel != null)
                Padding(
                  padding: const EdgeInsets.only(top: 20),
                  child: Text(
                    'In your browser, confirm device ${app.pairingLabel}. Then return here.',
                  ),
                ),
              const SizedBox(height: 24),
              const Text(
                'Messages, ideas and calls, connected through Gravitas.',
                style: TextStyle(color: muted, fontSize: 12),
              ),
            ],
          ),
        ),
      ),
    ),
  );

  void settings({bool showSecurity = false}) {
    scaffold.currentState?.closeDrawer();
    // Forward restores the scroll position, never a QR code or recovery key.
    final scroll = PageStorageBucket();
    Navigator.of(context).push<void>(
      HistoryPageRoute(
        settings: const RouteSettings(name: '/settings'),
        builder: (context) => PageStorage(
          bucket: scroll,
          child: SettingsScreen(
            app: app,
            showSecurity: showSecurity,
            onSignOut: () {
              Navigator.pop(context);
              unawaited(action(app.logout));
            },
          ),
        ),
      ),
    );
  }

  Widget mobileDestinations() => Material(
    color: Colors.white,
    child: SafeArea(
      top: false,
      child: Container(
        decoration: const BoxDecoration(
          border: Border(top: BorderSide(color: riverBorder)),
        ),
        child: Row(
          children: [
            for (final d in riverDestinations)
              Expanded(
                child: InkWell(
                  key: ValueKey('mobile-${d.name}'),
                  onTap: () => open(null, destination: d.name),
                  child: Semantics(
                    selected: activeDestination == d.name,
                    button: true,
                    child: Padding(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 3,
                        vertical: 10,
                      ),
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(
                            d.icon,
                            size: 21,
                            color: activeDestination == d.name ? blue : muted,
                          ),
                          const SizedBox(height: 4),
                          FittedBox(
                            child: Text(
                              d.name,
                              style: TextStyle(
                                fontSize: 10,
                                color: activeDestination == d.name
                                    ? blue
                                    : muted,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
          ],
        ),
      ),
    ),
  );

  Widget navigation() => Material(
    color: const Color(0xfff3f5fa),
    child: ListTileTheme(
      data: ListTileThemeData(
        dense: true,
        minTileHeight: 36,
        minLeadingWidth: 20,
        horizontalTitleGap: 10,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
        contentPadding: const EdgeInsets.symmetric(horizontal: 10),
        visualDensity: VisualDensity.compact,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(14, 12, 8, 8),
            child: Row(
              children: [
                const Icon(Icons.waves_rounded, color: blue, size: 24),
                const SizedBox(width: 8),
                const Expanded(
                  child: Text(
                    'river',
                    style: TextStyle(
                      fontWeight: FontWeight.w800,
                      fontSize: 24,
                      letterSpacing: -1,
                    ),
                  ),
                ),
                IconButton(
                  tooltip: searchOpen ? 'Close search' : 'Search',
                  icon: Icon(searchOpen ? Icons.close : Icons.search, size: 19),
                  onPressed: () => setState(() {
                    searchOpen = !searchOpen;
                    if (!searchOpen) conversationQuery = '';
                  }),
                ),
              ],
            ),
          ),
          Expanded(
            child: ListView(
              padding: const EdgeInsets.symmetric(horizontal: 8),
              children: [
                ListTile(
                  selected: app.selected == null && section == 'Home',
                  leading: const Icon(Icons.inbox_outlined, size: 19),
                  title: const Text('Home'),
                  onTap: () => open(null),
                ),
                for (final d in riverDestinations)
                  Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 8,
                      vertical: 1,
                    ),
                    child: ListTile(
                      key: ValueKey('destination-${d.name}'),
                      selected: activeDestination == d.name,
                      leading: Icon(d.icon, size: 19),
                      title: Text(
                        d.name,
                        style: const TextStyle(
                          fontSize: 13,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      trailing:
                          destinationGroups(
                            app,
                            d.name,
                          ).any((g) => (g['unread_count'] as int? ?? 0) > 0)
                          ? const Icon(Icons.circle, size: 6, color: blue)
                          : null,
                      onTap: () => open(null, destination: d.name),
                    ),
                  ),
                FriendsSidebar(
                  app: app,
                  selected: section == 'Friends' && app.selected == null,
                  selectedPerson: friendsPerson,
                  onOpen: () => open(null, destination: 'Friends'),
                  onPerson: (id) =>
                      open(null, destination: 'Friends', friend: id),
                ),
                const Padding(
                  padding: EdgeInsets.symmetric(horizontal: 14, vertical: 10),
                  child: Divider(),
                ),
                if (searchOpen)
                  Padding(
                    padding: const EdgeInsets.fromLTRB(8, 0, 8, 8),
                    child: TextField(
                      key: const ValueKey('conversation-search'),
                      autofocus: true,
                      decoration: const InputDecoration(
                        hintText: 'Search all rooms and people',
                        prefixIcon: Icon(Icons.search, size: 18),
                      ),
                      onChanged: (v) => setState(
                        () => conversationQuery = v.trim().toLowerCase(),
                      ),
                    ),
                  ),
                if (searchOpen && conversationQuery.isNotEmpty) ...[
                  navHeading('SEARCH RESULTS'),
                  for (final g in app.groups.where(
                    (g) =>
                        !['call_chat', 'post_comments'].contains(g['kind']) &&
                        conversationMatches(g, conversationQuery),
                  ))
                    navigationGroup(g, 'search'),
                  if (!app.groups.any(
                    (g) => conversationMatches(g, conversationQuery),
                  ))
                    empty('No matching rooms or people.'),
                ] else ...[
                  navHeading(
                    switch (activeDestination) {
                      'Chats' => 'CONVERSATIONS',
                      'Forums' || 'Posts' => 'BY COMMUNITY',
                      _ => 'YOUR COMMUNITIES',
                    },
                    add: () =>
                        create(activeDestination == 'Chats' ? 'dm' : 'space'),
                  ),
                  for (final g in destinationGroups(app, activeDestination))
                    navigationGroup(g, g['kind'] == 'space' ? 'space' : 'dm'),
                  if (destinationGroups(app, activeDestination).isEmpty)
                    empty(switch (activeDestination) {
                      'Chats' => 'Start a conversation with a friend.',
                      _ => 'Your communities will appear here.',
                    }),
                ],
              ],
            ),
          ),
          RiverCallBar(api: app),
          const Divider(),
          ListTile(
            leading: RiverProfileAvatar(
              app: app,
              name: app.user?['username'] as String? ?? '',
              avatarUrl: app.personAvatar(
                app.user?['user_id'] as String? ?? '',
              ),
              size: 30,
            ),
            title: Text(
              app.displayName(
                app.user?['user_id'] as String? ??
                    app.user?['username'] as String? ??
                    '',
              ),
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w600),
            ),
            trailing: IconButton(
              tooltip: 'Settings',
              icon: const Icon(Icons.settings_outlined, size: 18),
              onPressed: settings,
            ),
            onTap: settings,
          ),
          const SizedBox(height: 4),
        ],
      ),
    ),
  );

  Widget navHeading(String text, {VoidCallback? add}) => Padding(
    padding: const EdgeInsets.only(left: 10, top: 2, bottom: 6),
    child: Row(
      children: [
        Expanded(
          child: Text(
            text,
            style: const TextStyle(
              fontSize: 10,
              fontWeight: FontWeight.w700,
              color: muted,
              letterSpacing: .8,
            ),
          ),
        ),
        if (add != null)
          IconButton(
            tooltip: activeDestination == 'Chats'
                ? 'New conversation'
                : 'New space',
            constraints: const BoxConstraints.tightFor(width: 30, height: 30),
            padding: EdgeInsets.zero,
            onPressed: add,
            icon: const Icon(Icons.add, size: 17),
          ),
      ],
    ),
  );

  Widget navigationGroup(Json g, String kind) => Column(
    children: [
      ListTile(
        selected: app.selected == g['id'],
        leading: RiverProfileAvatar(
          app: app,
          name: g['name'] as String,
          avatarUrl: g['avatar_url'] as String?,
          matrix: isMatrixGroup(app, g),
          icon: g['membership'] == 'invite'
              ? Icons.mark_email_unread_outlined
              : kind == 'space'
              ? Icons.grid_view_outlined
              : Icons.chat_bubble_outline,
          size: 28,
        ),
        title: Text(g['name'] as String, overflow: TextOverflow.ellipsis),
        subtitle: g['membership'] == 'invite' ? const Text('Invitation') : null,
        trailing: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            if ((g['unread_count'] as int? ?? 0) > 0)
              Badge(label: Text('${g['unread_count']}')),
            if (kind == 'space')
              IconButton(
                constraints: const BoxConstraints.tightFor(
                  width: 28,
                  height: 28,
                ),
                padding: EdgeInsets.zero,
                tooltip: collapsed.contains(g['id'])
                    ? 'Expand channels'
                    : 'Collapse channels',
                onPressed: () => setState(() {
                  if (!collapsed.add(g['id'] as String)) {
                    collapsed.remove(g['id']);
                  }
                }),
                icon: Icon(
                  collapsed.contains(g['id'])
                      ? Icons.chevron_right
                      : Icons.expand_more,
                ),
              ),
          ],
        ),
        onLongPress: kind == 'space'
            ? () => setState(() {
                if (!collapsed.add(g['id'] as String)) {
                  collapsed.remove(g['id']);
                }
              })
            : null,
        onTap: () => open(
          g['id'] as String,
          destination:
              supportsRiverEntries(app, g) &&
                  ['Posts', 'Forums'].contains(activeDestination)
              ? activeDestination
              : null,
        ),
      ),
      if (kind == 'space' &&
          !['Posts', 'Forums'].contains(activeDestination) &&
          !collapsed.contains(g['id']) &&
          g['membership'] == 'join')
        if (isMatrixGroup(app, g))
          MatrixRoomList(app: app, space: g['id'] as String, open: open)
        else
          SpaceChannels(
            app: app,
            space: g['id'] as String,
            open: open,
            thread: (event) {
              scaffold.currentState?.closeDrawer();
              unawaited(
                openRiverThread(
                  context,
                  app,
                  event['group_id'] as String,
                  event,
                ),
              );
            },
          ),
    ],
  );

  Widget panel(String title, IconData icon, List<Widget> children) => Card(
    child: Padding(
      padding: const EdgeInsets.all(22),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(icon, size: 20, color: blue),
              const SizedBox(width: 10),
              Expanded(
                child: Text(
                  title,
                  style: const TextStyle(
                    fontWeight: FontWeight.w700,
                    fontSize: 17,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 18),
          ...children,
        ],
      ),
    ),
  );
  Widget empty(String text) => Padding(
    padding: const EdgeInsets.symmetric(vertical: 12),
    child: Text(text, style: const TextStyle(color: muted, height: 1.5)),
  );
  Widget home() => RiverHome(
    app: app,
    open: open,
    create: create,
    navigate: (destination) => open(null, destination: destination),
  );
  Future<void> members(Json g) async {
    final devices = app.memberDevices;
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      builder: (ctx) => SafeArea(
        child: SizedBox(
          height: MediaQuery.sizeOf(ctx).height * .65,
          child: ListView(
            padding: const EdgeInsets.all(24),
            children: [
              Text(
                '${g['name']} · Members',
                style: const TextStyle(
                  fontSize: 22,
                  fontWeight: FontWeight.w700,
                ),
              ),
              if (g['kind'] == 'channel')
                const Padding(
                  padding: EdgeInsets.symmetric(vertical: 12),
                  child: Text('Channel members are managed by the space.'),
                ),
              if (app.matrixConnected)
                const Padding(
                  padding: EdgeInsets.symmetric(vertical: 12),
                  child: Text(
                    'Devices show the last send in loaded messages. Device names are provided by participants.',
                  ),
                ),
              for (final m in (g['members'] as List).cast<Json>())
                ListTile(
                  leading: RiverProfileAvatar(
                    app: app,
                    name: m['username'] as String,
                    avatarUrl: m['avatar_url'] as String?,
                  ),
                  title: Text(m['username'] as String),
                  subtitle: app.matrixConnected
                      ? Text(
                          devices[m['user_id'] ??
                                      app.userId(m['username'] as String)]
                                  ?.join('\n') ??
                              'No device information yet',
                        )
                      : null,
                  trailing:
                      g['owner'] == true &&
                          g['kind'] != 'channel' &&
                          (m['user_id'] == null ||
                              m['user_id'] != app.user?['user_id']) &&
                          (m['principal_id'] == null ||
                              m['principal_id'] != app.user?['sub'])
                      ? IconButton(
                          tooltip: 'Remove ${m['username']}',
                          icon: const Icon(Icons.person_remove_outlined),
                          onPressed: () {
                            Navigator.pop(ctx);
                            action(
                              () => app.membership(
                                g['id'] as String,
                                'remove',
                                m['user_id'] as String? ??
                                    app.userId(m['username'] as String),
                              ),
                            );
                          },
                        )
                      : null,
                ),
            ],
          ),
        ),
      ),
    );
  }

  Widget groupView(Json g) {
    final matrixOnly = isMatrixGroup(app, g);
    if (g['membership'] == 'invite') {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Icon(Icons.mail_outline, size: 48, color: blue),
              Text(
                'Join ${g['name']}?',
                style: const TextStyle(
                  fontSize: 28,
                  fontWeight: FontWeight.w700,
                ),
              ),
              const SizedBox(height: 16),
              FilledButton(
                onPressed: () =>
                    action(() => app.membership(g['id'] as String, 'accept')),
                child: const Text('Accept invitation'),
              ),
              TextButton(
                onPressed: () =>
                    action(() => app.membership(g['id'] as String, 'leave')),
                child: const Text('Decline'),
              ),
            ],
          ),
        ),
      );
    }
    final viewFilter =
        g['kind'] != 'space' || matrixOnly || g['encrypted'] == true
        ? 'Chat'
        : filter;
    final directory =
        g['kind'] == 'space' && viewFilter == 'Chat' && !spaceChat;
    final voiceRoom = !matrixOnly && g['channel_kind'] == 'drop_in';
    final needsMessaging = app.matrixEnabled && !app.matrixConnected;
    final items = bundleMissingKeys(
      app.events.where((e) {
        if (viewFilter == 'Chat') {
          final relation = (e['content'] as Json)['m.relates_to'] as Json?;
          return (e['type'] == 'm.room.encrypted' ||
                  e['type'] == 'm.room.message' ||
                  e['type'] == 'm.sticker' ||
                  e['type'] == 'cool.gravitas.river.invitation.v1') &&
              relation?['rel_type'] != 'm.thread' &&
              crossRoomThread(e) == null;
        }
        return e['type'] ==
            'cool.gravitas.river.${viewFilter == 'Posts' ? 'post' : 'discussion'}.v1';
      }),
    );
    final listKey = '${app.accountKey}:${g['id']}:$viewFilter:$spaceChat';
    final last = items.lastOrNull?['event_id'] as String?;
    final now = DateTime.now();
    arrivingMessageIds.removeWhere(
      (_, at) => now.difference(at) > const Duration(seconds: 2),
    );
    if (renderedList != listKey || renderedLast == null) {
      knownMessageIds.clear();
      arrivingMessageIds.clear();
    } else if (last != renderedLast) {
      final oldIndex = items.indexWhere((e) => e['event_id'] == renderedLast);
      // Newer events follow the previously rendered tail; earlier history does not.
      if (oldIndex >= 0) {
        for (final e in items.skip(oldIndex + 1)) {
          final id = e['event_id'] as String;
          if (!knownMessageIds.contains(id)) arrivingMessageIds[id] = now;
        }
      }
    }
    knownMessageIds.addAll(items.map((e) => e['event_id'] as String));
    if (renderedList != listKey || renderedLast != last) {
      final stick =
          renderedList != listKey ||
          !timeline.hasClients ||
          timeline.position.extentBefore < 100;
      renderedList = listKey;
      renderedLast = last;
      if (stick) {
        newMessages = false;
        scrollLatest(g['id'] as String);
      } else {
        newMessages = true;
      }
    }
    return Column(
      children: [
        Container(
          decoration: const BoxDecoration(
            color: Colors.white,
            border: Border(bottom: BorderSide(color: riverBorder)),
          ),
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
          child: Column(
            children: [
              Row(
                children: [
                  if (MediaQuery.sizeOf(context).width < 1000)
                    IconButton(
                      tooltip: 'Open navigation menu',
                      onPressed: () => scaffold.currentState?.openDrawer(),
                      icon: const Icon(Icons.menu),
                    ),
                  IconButton(
                    tooltip: 'Home',
                    onPressed: () => open(null),
                    icon: const Icon(Icons.arrow_back),
                  ),
                  const SizedBox(width: 8),
                  RiverProfileAvatar(
                    app: app,
                    name: g['name'] as String,
                    avatarUrl: g['avatar_url'] as String?,
                    matrix: matrixOnly,
                    size: 32,
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          g['name'] as String,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            fontSize: 17,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                        Text(
                          '${['dm', 'group'].contains(g['kind'])
                              ? 'Conversation'
                              : g['kind'] == 'channel'
                              ? 'Chatroom'
                              : 'Community'} · ${(g['members'] as List? ?? []).length} members',
                          style: const TextStyle(color: muted, fontSize: 12),
                        ),
                      ],
                    ),
                  ),
                  if (!matrixOnly &&
                      (['dm', 'group'].contains(g['kind']) ||
                          g['channel_kind'] == 'drop_in'))
                    IconButton(
                      tooltip: 'Join call',
                      icon: const Icon(Icons.call_outlined),
                      onPressed: () => joinRiverCall(context, app, g),
                    ),
                  PopupMenuButton<String>(
                    tooltip: 'Group options',
                    onSelected: (v) => action(() async {
                      if (v == 'media' && mounted && app.matrixConnected) {
                        final media = app.matrix.media!;
                        await showDialog<void>(
                          context: context,
                          builder: (_) => ConversationMediaSettings(
                            media: media,
                            room: g['room_id'] as String,
                            name: g['name'] as String,
                          ),
                        );
                      }
                      if (v == 'unencrypted') {
                        await changeSendMode(g['id'] as String);
                      }
                      if (v == 'channel' || v == 'drop_in') {
                        final name = await ask(
                          'Create a channel',
                          'Channel name',
                        );
                        if (name != null) {
                          await app.createChannel(
                            g['id'] as String,
                            name,
                            v == 'channel' ? 'text' : 'drop_in',
                          );
                          if (mounted) {
                            setState(() {
                              filter = 'Chat';
                              draft.clear();
                            });
                          }
                        }
                      }
                      if (v == 'share-space') {
                        final spaces = app.spaces
                            .where(
                              (x) =>
                                  x['owner'] == true &&
                                  x['membership'] == 'join',
                            )
                            .toList();
                        if (mounted) {
                          final id = await showDialog<String>(
                            context: context,
                            builder: (ctx) => SimpleDialog(
                              title: const Text('Invite to a space'),
                              children: [
                                if (spaces.isEmpty)
                                  const Padding(
                                    padding: EdgeInsets.all(20),
                                    child: Text('Create a space first.'),
                                  ),
                                for (final space in spaces)
                                  SimpleDialogOption(
                                    onPressed: () =>
                                        Navigator.pop(ctx, space['id']),
                                    child: Text(space['name'] as String),
                                  ),
                              ],
                            ),
                          );
                          if (id != null) {
                            await app.inviteSpace(g['id'] as String, id);
                          }
                        }
                      }
                      if (v == 'description') {
                        final description = await ask(
                          'Space description',
                          'Description',
                          maxLength: 500,
                        );
                        if (description != null) {
                          await app.updateGroup(
                            g['id'] as String,
                            description: description,
                          );
                          await app.refresh();
                        }
                      }
                      if (v == 'conversation' && mounted) {
                        await showDialog<bool>(
                          context: context,
                          builder: (_) =>
                              ConversationPicker(app: app, contextGroup: g),
                        );
                      }
                      if (v == 'subgroups' && mounted) {
                        await showDialog<void>(
                          context: context,
                          builder: (_) =>
                              SubgroupDetails(app: app, group: g, open: open),
                        );
                      }
                      if (v == 'members') {
                        await members(g);
                      }
                      if (v == 'invite') {
                        final u = await ask(
                          'Invite a person',
                          '@username:gravitas.cool',
                        );
                        if (u != null) {
                          await app.membership(g['id'] as String, 'invite', u);
                        }
                      }
                      if (v == 'rename') {
                        final name = await ask('Rename group', 'Name');
                        if (name != null) {
                          await app.updateGroup(g['id'] as String, name: name);
                          await app.refresh();
                        }
                      }
                      if (v == 'encrypt' && mounted) {
                        final confirmed = await showDialog<bool>(
                          context: context,
                          builder: (ctx) => AlertDialog(
                            title: const Text('Enable end-to-end encryption?'),
                            content: const Text(
                              'Future messages and new Matrix attachments will be encrypted on your devices. Encryption cannot be turned off. Existing messages and room details remain as they are. Calls use their own security settings.',
                            ),
                            actions: [
                              TextButton(
                                onPressed: () => Navigator.pop(ctx, false),
                                child: const Text('Cancel'),
                              ),
                              FilledButton(
                                onPressed: () => Navigator.pop(ctx, true),
                                child: const Text('Enable encryption'),
                              ),
                            ],
                          ),
                        );
                        if (confirmed == true) {
                          await app.enableEncryption(g['id'] as String);
                        }
                      }
                      if (v == 'leave') {
                        await app.membership(g['id'] as String, 'leave');
                      }
                    }),
                    itemBuilder: (_) => [
                      if (app.matrixConnected && g['room_id'] is String)
                        const PopupMenuItem(
                          value: 'media',
                          child: Text('Conversation media'),
                        ),
                      if (!app.readOnly &&
                          app.matrix.deviceVerified != false &&
                          !app.sendingUnencrypted(g['id'] as String) &&
                          app.canSendUnencrypted(g['id'] as String))
                        PopupMenuItem(
                          enabled: !sending,
                          value: 'unencrypted',
                          child: const Text('Send unencrypted'),
                        ),
                      if (app.matrixConnected &&
                          g['can_encrypt'] == true &&
                          g['encrypted'] != true &&
                          g['kind'] != 'space')
                        const PopupMenuItem(
                          value: 'encrypt',
                          child: Text('Enable encryption'),
                        ),
                      if (!matrixOnly) ...[
                        const PopupMenuItem(
                          value: 'subgroups',
                          child: Text('Group hierarchy'),
                        ),
                        if (g['kind'] != 'channel')
                          const PopupMenuItem(
                            value: 'conversation',
                            child: Text('Conversation with selected members'),
                          ),
                      ],
                      const PopupMenuItem(
                        value: 'members',
                        child: Text('Members'),
                      ),
                      if (!matrixOnly && ['dm', 'group'].contains(g['kind']))
                        const PopupMenuItem(
                          value: 'share-space',
                          child: Text('Invite to a space'),
                        ),
                      if (g['kind'] == 'space' &&
                          g['owner'] == true &&
                          !matrixOnly) ...[
                        const PopupMenuItem(
                          value: 'description',
                          child: Text('Edit description'),
                        ),
                        const PopupMenuItem(
                          value: 'channel',
                          child: Text('New text channel'),
                        ),
                        const PopupMenuItem(
                          value: 'drop_in',
                          child: Text('New drop-in channel'),
                        ),
                      ],
                      if (g['owner'] == true && g['kind'] != 'channel')
                        const PopupMenuItem(
                          value: 'invite',
                          child: Text('Invite member'),
                        ),
                      if (g['owner'] == true)
                        const PopupMenuItem(
                          value: 'rename',
                          child: Text('Rename'),
                        ),
                      if (g['kind'] != 'channel')
                        const PopupMenuItem(
                          value: 'leave',
                          child: Text('Leave group'),
                        ),
                    ],
                  ),
                ],
              ),
              if ((g['description'] as String? ?? '').isNotEmpty)
                Align(
                  alignment: Alignment.centerLeft,
                  child: Padding(
                    padding: const EdgeInsets.all(8),
                    child: Text(g['description'] as String),
                  ),
                ),
              if (app.groups.any(
                (room) =>
                    room['context_id'] == g['id'] &&
                    room['membership'] == 'join',
              ))
                Align(
                  alignment: Alignment.centerLeft,
                  child: Wrap(
                    children: [
                      for (final room in app.groups.where(
                        (room) =>
                            room['context_id'] == g['id'] &&
                            room['membership'] == 'join',
                      ))
                        TextButton.icon(
                          onPressed: () => open(room['id'] as String),
                          icon: const Icon(Icons.forum_outlined, size: 16),
                          label: Text(room['name'] as String),
                        ),
                    ],
                  ),
                ),
              if (g['context_id'] != null &&
                  app.group(g['context_id'] as String) != null)
                Align(
                  alignment: Alignment.centerLeft,
                  child: TextButton.icon(
                    onPressed: () => open(g['context_id'] as String),
                    icon: const Icon(Icons.arrow_upward, size: 16),
                    label: Text(
                      'In ${app.group(g['context_id'] as String)!['name']}',
                    ),
                  ),
                ),
              if (g['parent_id'] != null)
                Align(
                  alignment: Alignment.centerLeft,
                  child: TextButton.icon(
                    onPressed: () => open(g['parent_id'] as String),
                    icon: const Icon(Icons.grid_view_outlined, size: 16),
                    label: const Text('Back to space'),
                  ),
                ),
              if (spaceChat && g['kind'] == 'space')
                TextButton.icon(
                  onPressed: () => setState(() => spaceChat = false),
                  icon: const Icon(Icons.arrow_back, size: 16),
                  label: const Text('Back to rooms'),
                ),
              if (g['kind'] == 'space' && !matrixOnly && g['encrypted'] != true)
                SegmentedButton<String>(
                  segments: const [
                    ButtonSegment(
                      value: 'Chat',
                      label: Text('Rooms'),
                      icon: Icon(Icons.tag),
                    ),
                    ButtonSegment(value: 'Discussions', label: Text('Forums')),
                    ButtonSegment(value: 'Posts', label: Text('Posts')),
                  ],
                  selected: {filter},
                  onSelectionChanged: (v) => setState(() {
                    filter = v.first;
                    section = filter == 'Posts'
                        ? 'Posts'
                        : filter == 'Discussions'
                        ? 'Forums'
                        : 'Communities';
                    spaceChat = false;
                  }),
                ),
            ],
          ),
        ),
        if (newMessages && !directory && !voiceRoom)
          TextButton.icon(
            onPressed: () {
              setState(() => newMessages = false);
              scrollLatest(g['id'] as String);
            },
            icon: const Icon(Icons.arrow_downward, size: 16),
            label: const Text('New messages'),
          ),
        if (app.nextCursor != null &&
            !directory &&
            !voiceRoom &&
            viewFilter == 'Chat')
          TextButton.icon(
            onPressed: app.loadingOlder ? null : () => action(app.older),
            icon: const Icon(Icons.history, size: 16),
            label: Text(
              app.loadingOlder ? 'Loading…' : 'Load earlier messages',
            ),
          ),
        Expanded(
          child: directory
              ? ListView(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 12,
                    vertical: 8,
                  ),
                  children: [
                    if (matrixOnly)
                      MatrixRoomList(
                        app: app,
                        space: g['id'] as String,
                        open: open,
                      )
                    else
                      SpaceRoomList(
                        app: app,
                        space: g['id'] as String,
                        open: open,
                        openSpaceChat: () => setState(() => spaceChat = true),
                      ),
                  ],
                )
              : voiceRoom
              ? Center(
                  child: VoiceRoomTile(app: app, channel: g),
                )
              : viewFilter != 'Chat'
              ? EntryFeed(
                  key: ValueKey('${g['id']}:$viewFilter'),
                  app: app,
                  room: g['id'] as String,
                  kind: viewFilter == 'Posts' ? 'post' : 'discussion',
                )
              : items.isEmpty
              ? Center(
                  child: Text(
                    app.loadingOpenHistory
                        ? 'Loading messages…'
                        : 'Start the conversation.',
                    style: const TextStyle(color: muted),
                  ),
                )
              : ListView.builder(
                  key: const ValueKey('message-timeline'),
                  controller: timeline,
                  reverse: true,
                  padding: const EdgeInsets.symmetric(
                    horizontal: 12,
                    vertical: 4,
                  ),
                  itemCount: items.length,
                  findChildIndexCallback: (key) {
                    final index = items.indexWhere(
                      (event) => ValueKey(event['event_id']) == key,
                    );
                    return index < 0 ? null : items.length - 1 - index;
                  },
                  itemBuilder: (context, index) =>
                      eventCard(items[items.length - 1 - index], g),
                ),
        ),
        if (!voiceRoom && !directory)
          SafeArea(
            top: false,
            child: Container(
              color: Colors.white,
              padding: const EdgeInsets.all(8),
              child: Column(
                children: [
                  if (viewFilter != 'Chat')
                    FilledButton.icon(
                      onPressed: () => showDialog<bool>(
                        context: context,
                        builder: (_) => EntryEditor(
                          app: app,
                          room: g['id'] as String,
                          kind: viewFilter == 'Posts' ? 'post' : 'discussion',
                        ),
                      ),
                      icon: const Icon(Icons.edit_outlined),
                      label: Text(
                        viewFilter == 'Posts' ? 'New post' : 'New discussion',
                      ),
                    )
                  else ...[
                    sendMode(g['id'] as String),
                    Row(
                      crossAxisAlignment: CrossAxisAlignment.end,
                      children: [
                        Expanded(
                          child: RichComposer(
                            controller: draft,
                            sendOnEnter: app.enterSendsMessages,
                            attachments: composerFiles,
                            mediaEnabled:
                                !sending &&
                                !needsMessaging &&
                                app.matrixConnected,
                            label: 'Message',
                            hint: 'Message ${g['name']}…',
                            onSubmit: sending || needsMessaging
                                ? null
                                : () => send(g),
                          ),
                        ),
                        const SizedBox(width: 10),
                        RiverPress(
                          enabled: !sending && !needsMessaging,
                          child: Semantics(
                            liveRegion: true,
                            child: IconButton.filled(
                              key: const ValueKey('message-send'),
                              tooltip:
                                  sendStatusRoom == composerRoom &&
                                      sendStatus != null
                                  ? sendStatus!
                                  : app.sendingUnencrypted(g['id'] as String) ||
                                        app.isUnencryptedChat(
                                          g['id'] as String,
                                          app.composerWire(g['id'] as String),
                                        )
                                  ? 'Send unencrypted'
                                  : 'Send',
                              onPressed: sending || needsMessaging
                                  ? null
                                  : () => send(g),
                              icon: ElasticArt(
                                child: ElasticPulse(
                                  signal:
                                      sendStatusRoom == composerRoom &&
                                          sendStatus?.startsWith('Sent') == true
                                      ? 1
                                      : 0,
                                  child: Icon(
                                    sending
                                        ? Icons.hourglass_top
                                        : sendStatusRoom == composerRoom &&
                                              (sendStatus?.contains('failed') ??
                                                  false)
                                        ? Icons.error_outline
                                        : sendStatusRoom == composerRoom &&
                                              sendStatus?.startsWith('Sent') ==
                                                  true
                                        ? Icons.check
                                        : Icons.arrow_upward,
                                  ),
                                ),
                              ),
                            ),
                          ),
                        ),
                      ],
                    ),
                  ],
                ],
              ),
            ),
          ),
      ],
    );
  }

  Widget eventCard(Json e, Json g) => Padding(
    key: ValueKey(e['event_id']),
    padding: const EdgeInsets.symmetric(vertical: 3),
    child: RiverMessageArrival(
      animate:
          arrivingMessageIds[e['event_id']] != null &&
          DateTime.now().difference(arrivingMessageIds[e['event_id']]!) <
              const Duration(seconds: 2),
      child: e['type'] == 'cool.gravitas.river.invitation.v1'
          ? InvitationCard(app: app, event: e)
          : ContentCard(
              app: app,
              room: g['id'] as String,
              event: e,
              unencrypted:
                  app.canSendUnencrypted(g['id'] as String) &&
                      !app.sendingUnencrypted(g['id'] as String)
                  ? () => changeSendMode(g['id'] as String)
                  : null,
              reply: () async {
                final relation =
                    (e['content'] as Json)['m.relates_to'] as Json?;
                final rootId = relation?['rel_type'] == 'm.thread'
                    ? relation!['event_id'] as String
                    : e['event_id'] as String;
                await Navigator.of(context).push<void>(
                  HistoryPageRoute(
                    builder: (_) => e['type'] == 'cool.gravitas.river.post.v1'
                        ? PostScreen(app: app, event: rootId)
                        : ThreadScreen(
                            app: app,
                            room: g['id'] as String,
                            rootId: rootId,
                            eventRoom: e['room_id'] as String?,
                          ),
                  ),
                );
                if (mounted) await app.refresh();
              },
            ),
    ),
  );

  Widget sendMode(String id) {
    final fallback = app.sendingUnencrypted(id);
    final unencrypted = app.isUnencryptedChat(id, app.composerWire(id));
    final offerFallback =
        app.canSendUnencrypted(id) &&
        app.matrix.deviceVerified == false &&
        !app.events.any(needsRoomKey);
    if (!fallback && !unencrypted && !offerFallback) {
      return const SizedBox.shrink();
    }
    return Align(
      alignment: AlignmentDirectional.centerStart,
      child: Wrap(
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          if (unencrypted || fallback)
            Padding(
              padding: const EdgeInsetsDirectional.only(start: 8),
              child: Semantics(
                liveRegion: true,
                child: const Text('Messages are unencrypted'),
              ),
            ),
          if (fallback || offerFallback)
            RiverPress(
              enabled: !sending && !app.readOnly,
              child: TextButton.icon(
                onPressed: sending || app.readOnly
                    ? null
                    : () => changeSendMode(id),
                icon: Icon(
                  fallback ? Icons.lock_outline : Icons.lock_open,
                  size: 16,
                ),
                label: Text(fallback ? 'Use encryption' : 'Send unencrypted'),
              ),
            ),
        ],
      ),
    );
  }

  Future<void> changeSendMode(String id) async {
    if (sending || app.selected != id) return;
    final fallback = app.sendingUnencrypted(id);
    final earlierAttempt = retryWire != null && draft.text.trim().isNotEmpty;
    if (!fallback || earlierAttempt) {
      final confirmed = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: Text(fallback ? 'Use encryption?' : 'Send unencrypted?'),
          content: Text(
            [
              if (!fallback)
                'Homeservers can read messages and files sent in this mode. Participants may receive an invitation to the unencrypted room.',
              if (earlierAttempt)
                'Your last send may have gone through. Check the conversation before sending the draft to another room.',
            ].join('\n\n'),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('Cancel'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: Text(fallback ? 'Use encryption' : 'Continue unencrypted'),
            ),
          ],
        ),
      );
      if (confirmed != true || !mounted || app.selected != id) return;
    }
    setState(() => sending = true);
    try {
      await action(() async {
        if (fallback) {
          app.chooseEncrypted(id);
        } else {
          await app.chooseUnencrypted(id);
        }
        if (!mounted ||
            app.selected != id ||
            !earlierAttempt ||
            retryWire == app.composerWire(id)) {
          return;
        }
        setState(() {
          retryTxn = retryPayload = retryWire = null;
          sendStatus = null;
        });
        await persistComposer();
      });
    } finally {
      if (mounted) setState(() => sending = false);
    }
  }

  Future<void> send(Json g) async {
    final room = composerRoom, account = app.accountKey;
    final submitted = draft.text;
    final body = submitted.trim();
    final files = composerFiles;
    if ((body.isEmpty && !files.isNotEmpty) || sending) return;
    bool current() =>
        mounted && account == app.accountKey && composerRoom == room;
    const type = 'm.room.message';
    final content = <String, dynamic>{
      'body': body,
      'msgtype': 'm.text',
      'cool.gravitas.river': {'version': 1, 'kind': 'message'},
    };
    sendStatusTimer?.cancel();
    setState(() {
      sending = true;
      sendStatusRoom = room;
      sendStatus = 'Sending…';
    });
    final payload = jsonEncode(content);
    if (body.isNotEmpty && payload != retryPayload) {
      retryTxn = transactionId();
      retryPayload = payload;
      retryWire = null;
    }
    var confirmed = false;
    try {
      final id = g['id'] as String;
      if (retryWire == null) await app.prepareSendMode(id);
      if (!current()) return;
      final wire = app.messageWire(id);
      if (retryWire != null && retryWire != wire) {
        throw StateError(
          'Switch to the previous send mode to retry this draft.',
        );
      }
      final filesUnencrypted = files.isNotEmpty
          ? await app.sendComposerFiles(id, files, current: current)
          : false;
      if (!current()) return;
      if (body.isEmpty) {
        confirmed = true;
        setState(
          () => sendStatus = filesUnencrypted ? 'Sent unencrypted' : 'Sent',
        );
        sendStatusTimer = Timer(const Duration(seconds: 2), () {
          if (mounted) setState(() => sendStatus = null);
        });
        return;
      }
      retryTxn ??= transactionId();
      retryWire = wire;
      await persistComposer();
      if (!mounted || account != app.accountKey) return;
      if (composerRoom != room) return;
      final txn = retryTxn!;
      final result = await app.send(id, type, content, txn, expectedWire: wire);
      confirmed = true;
      if (!mounted || account != app.accountKey) return;

      if (composerRoom == room && retryTxn == txn) {
        retryTxn = retryPayload = retryWire = null;
        final value = draft.value;
        if (value.text.startsWith(submitted)) {
          final length = submitted.length;
          int shift(int offset) =>
              offset < 0 ? offset : max(0, offset - length);
          draft.value = value.copyWith(
            text: value.text.substring(length),
            selection: value.selection.copyWith(
              baseOffset: shift(value.selection.baseOffset),
              extentOffset: shift(value.selection.extentOffset),
            ),
            composing: value.composing.start >= length
                ? TextRange(
                    start: shift(value.composing.start),
                    end: shift(value.composing.end),
                  )
                : TextRange.empty,
          );
        }
        await persistComposer();
      } else if (room != null && drafts[room]?.txn == txn) {
        final saved = drafts[room]!;
        final remaining = saved.text.startsWith(submitted)
            ? saved.text.substring(submitted.length)
            : saved.text;
        drafts[room] = (text: remaining, txn: null, payload: null, wire: null);
        await saveComposer(room, {
          'text': remaining,
          'txn': null,
          'payload': null,
          'wire': null,
        });
      }
      if (mounted && account == app.accountKey) {
        setState(
          () => sendStatus =
              filesUnencrypted ||
                  (result['river_encrypted'] == false &&
                      app.canSendUnencrypted(id))
              ? 'Sent unencrypted'
              : 'Sent',
        );
        sendStatusTimer = Timer(const Duration(seconds: 2), () {
          if (mounted) setState(() => sendStatus = null);
        });
      }
    } catch (e) {
      if (mounted && account == app.accountKey) {
        setState(
          () => sendStatus = confirmed
              ? 'Sent · draft cleanup failed'
              : 'Send failed',
        );
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              confirmed
                  ? 'Message sent. Could not clear its saved draft on this device.'
                  : '$e · Your draft is kept.',
            ),
            action: confirmed
                ? null
                : SnackBarAction(
                    label: 'Retry',
                    onPressed: () {
                      if (app.selected == g['id'] &&
                          draft.text.trim() == body) {
                        unawaited(send(g));
                      }
                    },
                  ),
          ),
        );
      }
    } finally {
      if (mounted) setState(() => sending = false);
    }
  }
}
