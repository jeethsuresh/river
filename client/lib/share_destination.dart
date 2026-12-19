import 'dart:convert';

import 'package:flutter/material.dart';

import 'api.dart';
import 'composer_attachments.dart';
import 'content_widgets.dart';
import 'publishing_widgets.dart';
import 'rich_composer.dart';
import 'destination_widgets.dart' show isMatrixGroup;

Future<void> chooseShareDestination(
  BuildContext context,
  RiverApi app,
  List<ComposerFile> files,
) async {
  final account = app.accountKey;

  final rooms = app.groups
      .where(
        (room) =>
            room['membership'] == 'join' &&
            room['channel_kind'] != 'drop_in' &&
            (app.messageWire(room['id'] as String) != null ||
                (room['kind'] == 'space' && !isMatrixGroup(app, room))),
      )
      .toList();
  final destination = await showDialog<Json>(
    context: context,
    builder: (context) => SimpleDialog(
      title: const Text('Share to River'),
      children: [
        if (rooms.isEmpty)
          const Padding(
            padding: EdgeInsets.all(24),
            child: Text('No available conversations or communities.'),
          ),
        for (final room in rooms)
          SimpleDialogOption(
            onPressed: () => Navigator.pop(context, room),
            child: ListTile(
              leading: Icon(
                room['kind'] == 'space'
                    ? Icons.groups_outlined
                    : Icons.chat_bubble_outline,
              ),
              title: Text(room['name'] as String? ?? 'Conversation'),
              contentPadding: EdgeInsets.zero,
            ),
          ),
      ],
    ),
  );
  if (destination == null || !context.mounted || account != app.accountKey) {
    return;
  }
  final room = destination['id'] as String;
  final hasEntries =
      destination['kind'] == 'space' &&
      !isMatrixGroup(app, destination) &&
      !app.encrypted(room);
  final action = !hasEntries
      ? 'chat'
      : await showDialog<String>(
          context: context,
          builder: (context) => SimpleDialog(
            title: Text(destination['name'] as String? ?? 'Community'),
            children: [
              for (final (value, title) in [
                if (app.messageWire(room) != null) ('chat', 'Community chat'),
                ('new:discussion', 'New forum discussion'),
                ('discussion', 'Reply in a forum discussion'),
                ('new:post', 'New post'),
                ('post', 'Comment on a post'),
              ])
                SimpleDialogOption(
                  onPressed: () => Navigator.pop(context, value),
                  child: Text(title),
                ),
            ],
          ),
        );
  if (action == null || !context.mounted || account != app.accountKey) return;
  if (action == 'chat') {
    await showDialog<void>(
      context: context,
      builder: (_) =>
          _ShareChat(app: app, destination: destination, initialFiles: files),
    );
  } else if (action.startsWith('new:')) {
    await showDialog<bool>(
      context: context,
      builder: (_) => EntryEditor(
        app: app,
        room: room,
        kind: action.substring(4),
        initialFiles: files,
      ),
    );
  } else {
    final event = await showDialog<Json>(
      context: context,
      builder: (_) => _ShareEntryList(app: app, room: room, kind: action),
    );
    if (event == null || !context.mounted || account != app.accountKey) return;
    final id = event['event_id'] as String;
    // A share is transient. Forward navigation must not re-open its payload.
    await Navigator.of(context).push<void>(
      MaterialPageRoute(
        builder: (_) => action == 'post'
            ? PostScreen(app: app, event: id, initialFiles: files)
            : ThreadScreen(
                app: app,
                room: room,
                rootId: id,
                initialFiles: files,
              ),
      ),
    );
  }
}

class _ShareEntryList extends StatefulWidget {
  const _ShareEntryList({
    required this.app,
    required this.room,
    required this.kind,
  });
  final RiverApi app;
  final String room, kind;

  @override
  State<_ShareEntryList> createState() => _ShareEntryListState();
}

class _ShareEntryListState extends State<_ShareEntryList> {
  final entries = <Json>[];
  String? before, error;
  bool busy = false;

  @override
  void initState() {
    super.initState();
    load();
  }

  Future<void> load() async {
    setState(() {
      busy = true;
      error = null;
    });
    try {
      final page = await widget.app.request(
        '/api/spaces/${widget.room}/entries?kind=${widget.kind}'
        '${before == null ? '' : '&before=${Uri.encodeQueryComponent(before!)}'}',
      );
      if (!mounted) return;
      setState(() {
        entries.addAll((page['events'] as List).cast<Json>());
        before = page['next_cursor'] as String?;
      });
    } catch (_) {
      if (mounted) setState(() => error = 'Could not load destinations.');
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  @override
  Widget build(BuildContext context) => SimpleDialog(
    title: Text(
      widget.kind == 'post' ? 'Choose a post' : 'Choose a forum discussion',
    ),
    children: [
      for (final entry in entries)
        SimpleDialogOption(
          onPressed: () => Navigator.pop(context, entry),
          child: Text(rendered(entry)['title'] as String? ?? 'Untitled'),
        ),
      if (busy)
        const Center(child: CircularProgressIndicator())
      else if (error != null)
        SimpleDialogOption(onPressed: load, child: Text('$error Retry'))
      else if (before != null)
        SimpleDialogOption(onPressed: load, child: const Text('Load more'))
      else if (entries.isEmpty)
        const Padding(
          padding: EdgeInsets.all(24),
          child: Text('No entries yet.'),
        ),
    ],
  );
}

class _ShareChat extends StatefulWidget {
  const _ShareChat({
    required this.app,
    required this.destination,
    required this.initialFiles,
  });
  final RiverApi app;
  final Json destination;
  final List<ComposerFile> initialFiles;

  @override
  State<_ShareChat> createState() => _ShareChatState();
}

class _ShareChatState extends State<_ShareChat> {
  late final files = AttachmentDraft(widget.initialFiles);
  late final account = widget.app.accountKey;
  final draft = TextEditingController();
  String? payload, error;
  String txn = transactionId();
  bool sending = false;
  String get room => widget.destination['id'] as String;

  Future<void> send() async {
    final body = draft.text.trim();
    if (sending || (body.isEmpty && !files.isNotEmpty)) return;
    var wire = widget.app.messageWire(room);
    bool current() =>
        mounted &&
        account == widget.app.accountKey &&
        wire == widget.app.messageWire(room);
    setState(() {
      sending = true;
      error = null;
    });
    try {
      await widget.app.prepareSendMode(room);
      wire = widget.app.messageWire(room);
      if (!current()) return;
      if (files.isNotEmpty) {
        await widget.app.sendComposerFiles(room, files, current: current);
      }
      if (!current()) return;
      if (body.isNotEmpty) {
        final content = {'body': body, 'msgtype': 'm.text'};
        final encoded = jsonEncode(content);
        if (encoded != payload) {
          payload = encoded;
          txn = transactionId();
        }
        await widget.app.send(
          room,
          'm.room.message',
          content,
          txn,
          expectedWire: wire,
        );
      }
      if (mounted && current()) Navigator.pop(context);
    } catch (e) {
      if (mounted) setState(() => error = '$e');
    } finally {
      if (mounted) setState(() => sending = false);
    }
  }

  @override
  void dispose() {
    files.dispose();
    draft.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: Text('Share to ${widget.destination['name']}'),
    scrollable: true,
    content: SizedBox(
      width: 480,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (widget.app.canSendUnencrypted(room) ||
              !widget.app.encrypted(room))
            const Padding(
              padding: EdgeInsets.only(bottom: 12),
              child: Text(
                'Homeservers can read files sent unencrypted. Check the conversation’s send mode before sharing.',
              ),
            ),
          RichComposer(
            controller: draft,
            attachments: files,
            enabled: !sending,
            onSubmit: send,
          ),
          if (error != null) Text(error!),
        ],
      ),
    ),
    actions: [
      TextButton(
        onPressed: sending ? null : () => Navigator.pop(context),
        child: const Text('Cancel'),
      ),
      FilledButton(
        onPressed: sending ? null : send,
        child: Text(sending ? 'Sending…' : 'Send'),
      ),
    ],
  );
}
