import 'gravitas_navigation.dart';
import 'username_login.dart';

import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'api.dart';
import 'comment_tree.dart';
import 'content_widgets.dart';
import 'rich_composer.dart';
import 'composer_attachments.dart';

String postPath(String event) => '/posts/${Uri.encodeComponent(event)}';
String postLink(String event) => '${RiverApi.endpoint}${postPath(event)}';

class PostScreen extends StatefulWidget {
  const PostScreen({
    super.key,
    required this.app,
    required this.event,
    this.initialFiles = const [],
  });
  final List<ComposerFile> initialFiles;
  final RiverApi app;
  final String event;
  @override
  State<PostScreen> createState() => _PostScreenState();
}

class _PostScreenState extends State<PostScreen> {
  Json? data, parent;
  final comments = <Json>[];
  final draft = TextEditingController();
  late final files = AttachmentDraft(widget.initialFiles);
  String? cursor, error, payload;
  String txn = transactionId();
  String? draftAudience;
  bool loading = false, sending = false;
  StreamSubscription<void>? changes;
  @override
  void initState() {
    super.initState();
    draft.addListener(captureAudience);
    files.addListener(captureAudience);
    unawaited(load());
    changes = widget.app.changes.stream.listen((_) => load());
  }

  void captureAudience() {
    if (!mounted) return;
    setState(() {
      if (draft.text.isEmpty && !files.isNotEmpty) {
        draftAudience = null;
      } else {
        draftAudience ??= commentAudience;
      }
    });
  }

  @override
  void dispose() {
    changes?.cancel();
    draft.removeListener(captureAudience);
    draft.dispose();
    files.dispose();
    super.dispose();
  }

  Future<void> load({bool older = false}) async {
    if (loading || !mounted) return;
    setState(() => loading = true);
    try {
      final result = await widget.app.publicPost(
        widget.event,
        before: older ? cursor : null,
      );
      if (!mounted) return;
      setState(() {
        if (data == null && result['member'] == true) {
          unawaited(
            widget.app
                .readEntry(
                  (result['space'] as Json)['id'] as String,
                  widget.event,
                )
                .catchError((Object _) {}),
          );
        }
        data = result;
        final all = {for (final c in comments) c['event_id']: c};
        for (final c in (result['comments'] as List).cast<Json>()) {
          all[c['event_id']] = c;
        }
        if (!older) {
          // A changed policy or account must immediately remove private comments.
          if (result['can_view_comments'] != true) all.clear();
          if (result['member'] != true) {
            all.removeWhere((_, c) => c['audience'] == 'members');
          }
        }
        comments
          ..clear()
          ..addAll(all.values);
        comments.sort(
          (a, b) => '${(a['unsigned'] as Json?)?['cool.gravitas.stream_order']}'
              .compareTo(
                '${(b['unsigned'] as Json?)?['cool.gravitas.stream_order']}',
              ),
        );
        if (older || cursor == null) cursor = result['next_cursor'] as String?;
        error = null;
      });
    } catch (e) {
      if (mounted) {
        setState(() {
          error = '$e';
          if (e is ApiException && [401, 403, 404].contains(e.status)) {
            data = null;
            comments.clear();
            parent = null;
          }
        });
      }
    } finally {
      if (mounted) setState(() => loading = false);
    }
  }

  Future<void> send() async {
    final body = draft.text.trim();
    if ((body.isEmpty && !files.isNotEmpty) || sending) return;
    final account = widget.app.accountKey;
    bool current() => mounted && widget.app.accountKey == account;
    final audience = draftAudience ?? commentAudience;
    final target = parent?['event_id'] as String?;
    setState(() => sending = true);
    try {
      final markdown = await files.appendToBody(
        widget.app,
        body,
        current: current,
      );
      if (!current()) return;
      final nextPayload = '$markdown:$target:$audience';
      if (payload != nextPayload) {
        payload = nextPayload;
        txn = transactionId();
      }
      await widget.app.postComment(
        widget.event,
        markdown,
        txn,
        parent: target,
        audience: audience,
      );
      if (!current()) return;
      files.clear();
      if (draft.text.trim() == body) {
        draft.clear();
        draftAudience = null;
      }
      setState(() => parent = null);
      await load();
    } catch (e) {
      if (mounted) setState(() => error = '$e · Your draft is kept.');
    } finally {
      if (mounted) setState(() => sending = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final entry = data?['entry'] as Json?;
    final policy = data?['publication'] as Json?;
    return Scaffold(
      appBar: AppBar(
        title: const Text('Post'),
        actions: [
          IconButton(
            tooltip: 'Refresh post',
            onPressed: loading ? null : load,
            icon: const Icon(Icons.refresh),
          ),
          if (policy?['visibility'] == 'public')
            IconButton(
              tooltip: 'Copy public link',
              onPressed: () async {
                await Clipboard.setData(
                  ClipboardData(text: postLink(widget.event)),
                );
                if (context.mounted) {
                  ScaffoldMessenger.of(context).showSnackBar(
                    const SnackBar(content: Text('Public link copied.')),
                  );
                }
              },
              icon: const Icon(Icons.link),
            ),
        ],
      ),
      body: Column(
        children: [
          if (loading) const LinearProgressIndicator(),
          if (error != null)
            MaterialBanner(
              content: Text(error!),
              actions: [
                TextButton(onPressed: load, child: const Text('Retry')),
              ],
            ),
          Expanded(
            child: Center(
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 880),
                child: ListView(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 16,
                    vertical: 12,
                  ),
                  children: [
                    if (entry != null) ...[
                      Text(
                        (entry['content'] as Json)['title'] as String,
                        style: contentTitleStyle.copyWith(fontSize: 22),
                      ),
                      const SizedBox(height: 6),
                      RichBody(
                        (entry['content'] as Json)['body'] as String,
                        app: widget.app,
                      ),
                      const SizedBox(height: 4),
                      Wrap(
                        spacing: 8,
                        crossAxisAlignment: WrapCrossAlignment.center,
                        children: [
                          Text(
                            widget.app.displayName(entry['sender'] as String),
                            style: contentMetaStyle,
                          ),
                          Text(
                            policy?['visibility'] == 'public'
                                ? 'Public post'
                                : 'Members only',
                            style: contentMetaStyle,
                          ),
                          ReactionBar(
                            app: widget.app,
                            enabled: widget.app.user != null,
                            summary:
                                ((data?['reaction_summary'] as List?) ?? [])
                                    .cast<Json>(),
                            change: (emoji, active) async {
                              await widget.app.postReaction(
                                widget.event,
                                emoji,
                                active,
                              );
                              await load();
                            },
                          ),
                          if (data?['member'] == true &&
                              entry['sender'] == widget.app.user?['user_id'])
                            TextButton.icon(
                              style: contentActionStyle(),
                              onPressed: () async {
                                await showDialog<bool>(
                                  context: context,
                                  builder: (_) => EntryEditor(
                                    app: widget.app,
                                    room:
                                        (data!['space'] as Json)['id']
                                            as String,
                                    entry: {...entry, 'publication': policy},
                                  ),
                                );
                                await load();
                              },
                              icon: const Icon(Icons.edit_outlined, size: 14),
                              label: const Text('Edit post and audience'),
                            ),
                          TextButton.icon(
                            style: contentActionStyle(),
                            onPressed: () => Navigator.push<void>(
                              context,
                              HistoryPageRoute(
                                builder: (_) => BlogScreen(
                                  app: widget.app,
                                  room:
                                      (data!['space'] as Json)['id'] as String,
                                ),
                              ),
                            ),
                            icon: const Icon(
                              Icons.library_books_outlined,
                              size: 14,
                            ),
                            label: Text(
                              'More from ${(data!['space'] as Json)['name']}',
                            ),
                          ),
                        ],
                      ),
                      const Divider(height: 20),
                      Text(
                        'Comments',
                        style: contentMetaStyle.copyWith(
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      if (data?['can_view_comments'] != true)
                        const Text(
                          'Only space members can see these comments.',
                        ),
                      if (policy?['comments_policy'] == 'disabled')
                        const Text('New comments are disabled.'),
                      if (cursor != null)
                        TextButton(
                          onPressed: loading ? null : () => load(older: true),
                          child: const Text('Load older comments'),
                        ),
                      CommentTree(
                        events: comments,
                        parentOf: replyParent,
                        replyTarget: parent?['event_id'] as String?,
                        composer: data?['can_comment'] == true
                            ? replyComposer()
                            : null,
                        branchBuilder: (c, control) => ContentCard(
                          app: widget.app,
                          room: c['comment_room'] as String,
                          event: c,
                          threadControl: control,
                          audience: c['audience'] == 'members'
                              ? 'Space members only'
                              : 'Public comment',
                          publicPostId: widget.event,
                          changed: load,
                          reply: () => setState(() {
                            parent = c;
                            if (c['audience'] == 'members') {
                              draftAudience = 'members';
                            }
                          }),
                        ),
                      ),
                      if (widget.app.user == null)
                        UsernameLogin(
                          defaultDomain: widget.app.defaultDomain,
                          onContinue: !kIsWeb || widget.app.grantAccessRequired
                              ? () => widget.app.login(
                                  next: postPath(widget.event),
                                )
                              : null,
                          accessRequired: widget.app.grantAccessRequired,
                          accessDenied: widget.app.accessDenied,
                          onSubmit: (username) => widget.app.login(
                            username: username,
                            next: postPath(widget.event),
                          ),
                          onRegister: () => widget.app.login(
                            register: true,
                            next: postPath(widget.event),
                          ),
                        ),
                    ] else if (!loading && error == null)
                      const Text('This post is unavailable.'),
                  ],
                ),
              ),
            ),
          ),
          if (data?['can_comment'] == true && parent == null)
            Center(
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 880),
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 20),
                  child: replyComposer(),
                ),
              ),
            ),
        ],
      ),
    );
  }

  Widget replyComposer() => SafeArea(
    top: false,
    child: Padding(
      padding: const EdgeInsets.symmetric(vertical: 8),
      child: Column(
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  (draftAudience ?? commentAudience) == 'members'
                      ? 'Your reply is visible to space members.'
                      : 'Your reply is public.',
                ),
              ),
              if (parent != null)
                TextButton(
                  onPressed: () => setState(() => parent = null),
                  child: const Text('Cancel reply'),
                ),
            ],
          ),
          Row(
            crossAxisAlignment: CrossAxisAlignment.end,
            children: [
              Expanded(
                child: RichComposer(
                  controller: draft,
                  attachments: files,
                  mediaEnabled: widget.app.matrixConnected,
                  enabled: !sending,
                  label: 'Write a comment',
                  onSubmit: sending ? null : send,
                ),
              ),
              IconButton(
                tooltip: 'Send comment',
                onPressed: sending ? null : send,
                icon: const Icon(Icons.send),
              ),
            ],
          ),
        ],
      ),
    ),
  );

  String get commentAudience =>
      parent?['audience'] == 'members' ||
          (data?['publication'] as Json?)?['comments_policy'] != 'public'
      ? 'members'
      : 'public';

  String replyLabel(Json e) {
    final parent = comments
        .where((c) => c['event_id'] == replyParent(e))
        .firstOrNull;
    return parent == null
        ? 'Reply to an earlier comment'
        : 'Reply to ${parent['sender']}: ${rendered(parent)['body']}';
  }

  String? replyParent(Json e) =>
      ((e['content'] as Json)['cool.gravitas.river.reply']
              as Json?)?['event_id']
          as String? ??
      ((e['content'] as Json)['m.relates_to']
              as Json?)?['m.in_reply_to']?['event_id']
          as String?;
}

class BlogScreen extends StatefulWidget {
  const BlogScreen({super.key, required this.app, required this.room});
  final RiverApi app;
  final String room;
  @override
  State<BlogScreen> createState() => _BlogScreenState();
}

class _BlogScreenState extends State<BlogScreen> {
  final posts = <Json>[];
  String? cursor, error, name;
  bool loading = false;
  @override
  void initState() {
    super.initState();
    unawaited(load());
  }

  Future<void> load({bool more = false}) async {
    if (loading) return;
    setState(() => loading = true);
    try {
      final r = await widget.app.blog(
        widget.room,
        before: more ? cursor : null,
      );
      if (!mounted) return;
      setState(() {
        if (!more) posts.clear();
        posts.addAll((r['posts'] as List).cast<Json>());
        cursor = r['next_cursor'] as String?;
        name = (r['space'] as Json)['name'] as String;
        error = null;
      });
    } catch (e) {
      if (mounted) setState(() => error = '$e');
    } finally {
      if (mounted) setState(() => loading = false);
    }
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(
      title: Text(name ?? 'Space posts'),
      actions: [
        IconButton(
          tooltip: 'Refresh posts',
          onPressed: loading ? null : load,
          icon: const Icon(Icons.refresh),
        ),
        IconButton(
          tooltip: 'Copy space blog link',
          onPressed: () => Clipboard.setData(
            ClipboardData(
              text: '${RiverApi.endpoint}/spaces/${widget.room}/posts',
            ),
          ),
          icon: const Icon(Icons.link),
        ),
      ],
    ),
    body: ListView(
      padding: const EdgeInsets.all(20),
      children: [
        if (loading) const LinearProgressIndicator(),
        if (error != null) Text(error!),
        for (final post in posts)
          EntryPreview(
            title: post['title'] as String,
            body: post['preview'] as String,
            metadata: const [],
            open: () => Navigator.push<void>(
              context,
              HistoryPageRoute(
                builder: (_) => PostScreen(
                  app: widget.app,
                  event: post['event_id'] as String,
                ),
              ),
            ),
          ),
        if (cursor != null)
          TextButton(
            onPressed: loading ? null : () => load(more: true),
            child: const Text('Load more posts'),
          ),
      ],
    ),
  );
}

class MarkdownShortcuts extends StatelessWidget {
  const MarkdownShortcuts({
    super.key,
    required this.controller,
    required this.child,
    this.onSubmit,
    this.sendOnEnter = false,
  });
  final TextEditingController controller;
  final Widget child;
  final VoidCallback? onSubmit;
  final bool sendOnEnter;
  @override
  Widget build(BuildContext context) {
    final tools = MarkdownToolbar(controller: controller);
    return ListenableBuilder(
      listenable: controller,
      builder: (context, _) => CallbackShortcuts(
        bindings: {
          if (sendOnEnter &&
              onSubmit != null &&
              !(controller.value.composing.isValid &&
                  !controller.value.composing.isCollapsed))
            for (final key in [
              LogicalKeyboardKey.enter,
              LogicalKeyboardKey.numpadEnter,
            ])
              SingleActivator(key, includeRepeats: false): onSubmit!,
          for (final meta in [false, true]) ...{
            SingleActivator(
              LogicalKeyboardKey.keyB,
              control: !meta,
              meta: meta,
            ): () =>
                tools.insert('**', '**'),
            SingleActivator(
              LogicalKeyboardKey.keyI,
              control: !meta,
              meta: meta,
            ): () =>
                tools.insert('_', '_'),
            SingleActivator(
              LogicalKeyboardKey.keyX,
              control: !meta,
              meta: meta,
              shift: true,
            ): () =>
                tools.insert('~~', '~~'),
            if (onSubmit != null)
              SingleActivator(
                LogicalKeyboardKey.enter,
                control: !meta,
                meta: meta,
              ): onSubmit!,
          },
        },
        child: child,
      ),
    );
  }
}

class MarkdownToolbar extends StatelessWidget {
  const MarkdownToolbar({
    super.key,
    required this.controller,
    this.inline = false,
    this.enabled = true,
  });
  final bool inline, enabled;
  final TextEditingController controller;
  void insert(String before, String after) {
    final s = controller.selection;
    final start = s.isValid ? s.start : controller.text.length,
        end = s.isValid ? s.end : controller.text.length;
    final selected = controller.text.substring(start, end);
    controller.value = TextEditingValue(
      text: controller.text.replaceRange(start, end, '$before$selected$after'),
      selection: TextSelection(
        baseOffset: start + before.length,
        extentOffset: start + before.length + selected.length,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final row = Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (!inline)
          IconButton(
            tooltip: 'Preview formatting',
            icon: const Icon(Icons.visibility_outlined, size: 19),
            onPressed: () => showDialog<void>(
              context: context,
              builder: (context) => AlertDialog(
                title: const Text('Preview'),
                scrollable: true,
                content: SizedBox(width: 600, child: RichBody(controller.text)),
                actions: [
                  TextButton(
                    onPressed: () => Navigator.pop(context),
                    child: const Text('Close'),
                  ),
                ],
              ),
            ),
          ),
        for (final item in <(String, IconData, String, String)>[
          ('Bold', Icons.format_bold, '**', '**'),
          ('Italic', Icons.format_italic, '_', '_'),
          ('Strikethrough', Icons.format_strikethrough, '~~', '~~'),
          ('Heading', Icons.title, '\n## ', ''),
          ('Link', Icons.link, '[', '](https://)'),
          ('Quote', Icons.format_quote, '\n> ', ''),
          ('Code', Icons.code, '`', '`'),
          ('Code block', Icons.data_object, '\n```\n', '\n```'),
          ('Bullet list', Icons.format_list_bulleted, '\n- ', ''),
          ('Numbered list', Icons.format_list_numbered, '\n1. ', ''),
        ])
          IconButton(
            tooltip: item.$1,
            onPressed: enabled ? () => insert(item.$3, item.$4) : null,
            icon: Icon(item.$2, size: 19),
          ),
      ],
    );
    return inline
        ? row
        : SingleChildScrollView(scrollDirection: Axis.horizontal, child: row);
  }
}
