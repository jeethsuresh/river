import 'gravitas_navigation.dart';

import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_markdown_plus/flutter_markdown_plus.dart';
import 'package:url_launcher/url_launcher.dart';

import 'api.dart';
import 'matrix_timeline.dart';
import 'device_link_widgets.dart';
import 'comment_tree.dart';
import 'publishing_widgets.dart';

import 'package:flutter/services.dart';

import 'matrix_attachment_widgets.dart';
import 'rich_composer.dart';
import 'composer_attachments.dart';
import 'composer_media_download.dart';
import 'media.dart';
import 'media_widgets.dart';
import 'river_feedback.dart';
import 'river_design.dart';
import 'profile_avatar.dart';

const reactionEmojis = [
  '👍',
  '👎',
  '❤️',
  '😂',
  '🎉',
  '🔥',
  '👀',
  '🙌',
  '✅',
  '🤔',
  '😮',
  '😢',
  '🚀',
  '💯',
  '👏',
  '✨',
  '🫶',
  '🙏',
  '🥰',
  '😎',
  '🤯',
  '💡',
  '🌈',
  '☕',
];
Json rendered(Json e) => e['type'] == 'm.room.encrypted'
    ? {}
    : (e['rendered_content'] ?? e['content']) as Json;

Uri? contentLink(String? value) {
  if (value == null || value.trim().isEmpty) return null;
  final clean = value.trim();
  if (clean.startsWith('//') || clean.contains('\\')) return null;
  var uri = Uri.tryParse(clean);
  if (uri == null) return null;
  if (uri.scheme.isEmpty) uri = Uri.parse(RiverApi.endpoint).resolveUri(uri);
  if (uri.scheme == 'mailto' && uri.path.isNotEmpty) return uri;
  if (!['http', 'https'].contains(uri.scheme) ||
      uri.host.isEmpty ||
      uri.userInfo.isNotEmpty) {
    return null;
  }
  return uri;
}

Future<void> openContentLink(BuildContext context, String? value) async {
  final uri = contentLink(value);
  if (uri == null) return;
  final opened = await launchUrl(uri, mode: LaunchMode.externalApplication);
  if (!opened && context.mounted) {
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(const SnackBar(content: Text('Unable to open this link.')));
  }
}

const contentBodyStyle = TextStyle(fontSize: 16, height: 1.45, color: riverInk);
const contentTitleStyle = TextStyle(
  fontSize: 18,
  height: 1.3,
  fontWeight: FontWeight.w600,
  color: riverInk,
);
const contentMetaStyle = TextStyle(
  fontSize: 11,
  height: 1.4,
  color: riverMuted,
);

ButtonStyle contentActionStyle() => TextButton.styleFrom(
  foregroundColor: riverMuted,
  textStyle: const TextStyle(fontFamily: 'Roboto', fontSize: 11),
  visualDensity: VisualDensity.compact,
  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
  padding: const EdgeInsets.symmetric(horizontal: 3),
  minimumSize: const Size(0, 24),
);

/// A flat reading surface: the writing comes first; context is a small caption.
class EntryPreview extends StatelessWidget {
  const EntryPreview({
    super.key,
    required this.title,
    required this.body,
    required this.metadata,
    required this.open,
  });
  final String title, body;
  final List<String> metadata;
  final VoidCallback open;
  @override
  Widget build(BuildContext context) => InkWell(
    onTap: open,
    child: Container(
      decoration: const BoxDecoration(
        border: Border(bottom: BorderSide(color: riverBorder)),
      ),
      padding: const EdgeInsets.symmetric(vertical: 10),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (title.isNotEmpty) ...[
            Text(title, style: contentTitleStyle),
            const SizedBox(height: 3),
          ],
          if (body.isNotEmpty) RichBody(body),
          const SizedBox(height: 4),
          Wrap(
            spacing: 8,
            runSpacing: 2,
            children: [
              for (final label in metadata)
                Text(label, style: contentMetaStyle),
            ],
          ),
        ],
      ),
    ),
  );
}

class RichBody extends StatelessWidget {
  const RichBody(this.body, {super.key, this.app});
  final RiverApi? app;
  final String body;
  List<Object> get blocks {
    final pieces = <Object>[], buffer = <String>[];
    final lines = body.split('\n');
    final boundary = RegExp(r'^ {0,3}(`{3,}|~{3,})(.*)$');
    String? fence;
    for (final (i, line) in lines.indexed) {
      final match = boundary.firstMatch(line);
      if (match != null) {
        if (fence == null) {
          fence = match[1];
        } else if (match[1]!.startsWith(fence) && match[2]!.trim().isEmpty) {
          fence = null;
        }
      }
      final attachment =
          fence == null &&
              (i == 0 || lines[i - 1].trim().isEmpty) &&
              (i == lines.length - 1 || lines[i + 1].trim().isEmpty)
          ? composerFileFromMarkdown(line)
          : null;
      if (attachment != null) {
        if (buffer.any((line) => line.isNotEmpty)) {
          pieces.add(buffer.join('\n'));
        }
        buffer.clear();
        pieces.add(attachment);
      } else {
        buffer.add(line);
      }
    }
    if (buffer.any((line) => line.isNotEmpty)) pieces.add(buffer.join('\n'));
    return pieces;
  }

  @override
  Widget build(BuildContext context) {
    final chunks = blocks;
    if (chunks.length == 1 && chunks.single is String) {
      return markdown(context, chunks.single as String);
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        for (final block in chunks)
          if (block is String)
            markdown(context, block)
          else if (app != null && block is Json)
            MatrixAttachmentCard(
              key: ValueKey((block['file'] as Json)['url']),
              app: app!,
              content: block,
              sticker: block['sticker'] == true,
              compact: true,
            )
          else if (block is Json)
            Text(block['body'] as String),
      ],
    );
  }

  Widget markdown(BuildContext context, String text) => Align(
    alignment: Alignment.topLeft,
    child: ConstrainedBox(
      constraints: const BoxConstraints(maxWidth: 880),
      child: SelectionArea(
        child: MarkdownBody(
          data: text,
          styleSheet: MarkdownStyleSheet.fromTheme(Theme.of(context)).copyWith(
            p: contentBodyStyle,
            a: contentBodyStyle.copyWith(
              color: riverAccent,
              decoration: TextDecoration.underline,
            ),
            h1: contentTitleStyle.copyWith(fontSize: 22),
            h2: contentTitleStyle.copyWith(fontSize: 20),
            h3: contentTitleStyle,
            blockSpacing: 6,
            listIndent: 20,
            blockquote: contentBodyStyle,
            blockquotePadding: const EdgeInsets.only(left: 10),
            blockquoteDecoration: const BoxDecoration(
              border: Border(left: BorderSide(color: riverBorder, width: 2)),
            ),
          ),
          onTapLink: (_, href, _) => openContentLink(context, href),
          inlineSyntaxes: [MediaLinkSyntax()],
          imageBuilder: (uri, title, alt) => mediaUri('$uri') == null
              ? const Text('Unsupported image link')
              : LinkedMedia(
                  url: '$uri',
                  sticker: title == stickerTitle,
                  label: alt ?? 'Image',
                ),
        ),
      ),
    ),
  );
}

class ReactionBar extends StatefulWidget {
  const ReactionBar({
    super.key,
    required this.summary,
    required this.change,
    this.enabled = true,
    this.app,
  });
  final List<Json> summary;
  final Future<void> Function(String emoji, bool active) change;
  final bool enabled;
  final RiverApi? app;
  @override
  State<ReactionBar> createState() => _ReactionBarState();
}

class _ReactionBarState extends State<ReactionBar> {
  bool busy = false;
  String? pendingEmoji;
  String? confirmedEmoji;
  int confirmedSignal = 0;
  Future<void> react(String emoji) async {
    if (busy || !widget.enabled) return;
    final mine = widget.summary.any(
      (r) => r['key'] == emoji && (r['mine'] == true || r['active'] == true),
    );
    setState(() {
      busy = true;
      pendingEmoji = emoji;
    });
    try {
      await widget.change(emoji, !mine);
      if (mounted) {
        setState(() {
          confirmedEmoji = emoji;
          confirmedSignal++;
        });
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text('$e')));
      }
    } finally {
      if (mounted) {
        setState(() {
          busy = false;
          pendingEmoji = null;
        });
      }
    }
  }

  Future<void> choose() async {
    final app = widget.app, account = widget.app?.accountKey;
    final picked = await showModalBottomSheet<Object>(
      context: context,
      isScrollControlled: true,
      builder: (context) =>
          _ReactionPopover(keyboardStickers: app?.matrixConnected == true),
    );
    if (!mounted || account != app?.accountKey) return;
    if (picked is String) {
      await react(picked);
    } else if (picked is ComposerFile &&
        app != null &&
        !busy &&
        widget.enabled) {
      setState(() => busy = true);
      String? key;
      try {
        final result = await app.uploadComposerFile(picked, encrypted: false);
        final media = mxcUri(result['url'])!;
        final url = app.uri(
          '/api/public/attachment/${media.authority}/${media.pathSegments.single}',
        );
        key = '$stickerReactionPrefix$url';
      } catch (e) {
        if (mounted && account == app.accountKey) {
          ScaffoldMessenger.of(
            context,
          ).showSnackBar(SnackBar(content: Text('$e')));
        }
      } finally {
        if (mounted) setState(() => busy = false);
      }
      if (key != null && mounted && account == app.accountKey) await react(key);
    }
  }

  @override
  Widget build(BuildContext context) => Wrap(
    spacing: 6,
    runSpacing: 4,
    crossAxisAlignment: WrapCrossAlignment.center,
    children: [
      for (final r in widget.summary)
        Builder(
          builder: (context) {
            final selected = r['mine'] == true || r['active'] == true;
            final reaction = r['key'] as String;
            final sticker = stickerReactionUrl(reaction);
            final matrixSticker = widget.app == null || sticker == null
                ? null
                : reactionMatrixUri(widget.app!, sticker);

            return Semantics(
              key: ValueKey('reaction-$reaction'),
              selected: selected,
              child: Tooltip(
                message: selected
                    ? 'Remove ${sticker != null ? 'sticker' : reaction} reaction'
                    : 'React ${sticker != null ? 'with sticker' : reaction}',
                child: RiverPress(
                  enabled: !busy && widget.enabled,
                  child: AnimatedContainer(
                    duration: MediaQuery.disableAnimationsOf(context)
                        ? Duration.zero
                        : const Duration(milliseconds: 160),
                    decoration: BoxDecoration(
                      color: selected
                          ? riverAccent.withValues(alpha: .10)
                          : Colors.transparent,
                      border: Border.all(
                        color: selected
                            ? riverAccent.withValues(alpha: .35)
                            : riverBorder,
                      ),
                      borderRadius: BorderRadius.circular(18),
                    ),
                    child: TextButton(
                      style: TextButton.styleFrom(
                        foregroundColor: selected ? riverAccent : riverMuted,
                        minimumSize: const Size(44, 40),
                        padding: const EdgeInsets.symmetric(
                          horizontal: 10,
                          vertical: 6,
                        ),
                      ),
                      onPressed: busy || !widget.enabled
                          ? null
                          : () => react(reaction),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          ElasticArt(
                            child: ElasticPulse(
                              signal: confirmedEmoji == reaction
                                  ? confirmedSignal
                                  : 0,
                              child: matrixSticker != null
                                  ? _MatrixReactionSticker(
                                      app: widget.app!,
                                      url: matrixSticker,
                                    )
                                  : sticker != null
                                  ? StickerImage(
                                      image: NetworkImage(
                                        mediaFetchUrl(sticker),
                                      ),
                                      size: 20,
                                    )
                                  : Text(reaction),
                            ),
                          ),
                          const SizedBox(width: 5),
                          Text('${r['count']}'),
                          if (pendingEmoji == reaction) ...[
                            const SizedBox(width: 6),
                            const SizedBox(
                              width: 10,
                              height: 10,
                              child: CircularProgressIndicator(
                                strokeWidth: 1.5,
                                semanticsLabel: 'Saving reaction',
                              ),
                            ),
                          ],
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            );
          },
        ),
      IconButton(
        style: IconButton.styleFrom(foregroundColor: riverMuted),
        tooltip: widget.enabled ? 'Add reaction' : 'Sign in to react',
        onPressed: busy || !widget.enabled ? null : choose,
        icon: const Icon(Icons.add_reaction_outlined, size: 18),
      ),
    ],
  );
}

class _ReactionPopover extends StatefulWidget {
  const _ReactionPopover({required this.keyboardStickers});
  final bool keyboardStickers;

  @override
  State<_ReactionPopover> createState() => _ReactionPopoverState();
}

class _ReactionPopoverState extends State<_ReactionPopover> {
  ComposerFile? sticker;
  bool keyboard = false;
  String? error;

  void insert(KeyboardInsertedContent content) {
    final bytes = content.data;
    if (bytes == null) return;
    final file = ComposerFile(
      'Sticker',
      content.mimeType,
      bytes,
      sticker: true,
    );
    setState(() {
      if (!file.isImage || bytes.isEmpty || bytes.length > 2 * 1024 * 1024) {
        sticker = null;
        error = 'Choose a sticker image up to 2 MiB.';
      } else {
        sticker = file;
        error = null;
      }
    });
    FocusScope.of(context).unfocus();
  }

  @override
  Widget build(BuildContext context) => SafeArea(
    child: Padding(
      padding: EdgeInsets.fromLTRB(
        24,
        20,
        24,
        20 + MediaQuery.viewInsetsOf(context).bottom,
      ),
      child: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                TextButton.icon(
                  icon: const Icon(Icons.auto_awesome_outlined),
                  label: const Text('Sticker reaction'),
                  onPressed: () async {
                    final url = await chooseSticker(context);
                    if (url != null && context.mounted) {
                      Navigator.pop(context, '$stickerReactionPrefix$url');
                    }
                  },
                ),
                if (widget.keyboardStickers &&
                    !kIsWeb &&
                    defaultTargetPlatform == TargetPlatform.android)
                  TextButton.icon(
                    icon: const Icon(Icons.keyboard_alt_outlined),
                    label: const Text('Sticker from keyboard'),
                    onPressed: () => setState(() => keyboard = true),
                  ),
                for (final emoji in reactionEmojis)
                  Semantics(
                    label: 'React $emoji',
                    button: true,
                    child: InkWell(
                      onTap: () => Navigator.pop(context, emoji),
                      borderRadius: BorderRadius.circular(12),
                      child: Padding(
                        padding: const EdgeInsets.all(12),
                        child: Text(
                          emoji,
                          style: const TextStyle(fontSize: 26),
                        ),
                      ),
                    ),
                  ),
              ],
            ),
            if (keyboard)
              TextField(
                autofocus: true,
                inputFormatters: [
                  FilteringTextInputFormatter.deny(RegExp(r'.', dotAll: true)),
                ],
                decoration: InputDecoration(
                  labelText: 'Pick a sticker on your keyboard',
                  errorText: error,
                ),
                contentInsertionConfiguration: ContentInsertionConfiguration(
                  onContentInserted: insert,
                ),
              ),
            if (sticker case final file?) ...[
              const SizedBox(height: 12),
              StickerImage(image: MemoryImage(file.bytes), size: 72),
              const Text('Homeservers can read sticker reactions.'),
              FilledButton(
                onPressed: () => Navigator.pop(context, file),
                child: const Text('React with sticker'),
              ),
            ],
          ],
        ),
      ),
    ),
  );
}

class _MatrixReactionSticker extends StatefulWidget {
  const _MatrixReactionSticker({required this.app, required this.url});
  final RiverApi app;
  final String url;

  @override
  State<_MatrixReactionSticker> createState() => _MatrixReactionStickerState();
}

class _MatrixReactionStickerState extends State<_MatrixReactionSticker> {
  late final image = downloadComposerMedia(widget.app, {
    'body': 'Sticker',
    'msgtype': 'm.image',
    'url': widget.url,
  });

  @override
  Widget build(BuildContext context) => FutureBuilder<Uint8List>(
    future: image,
    builder: (context, snapshot) => snapshot.hasData
        ? StickerImage(image: MemoryImage(snapshot.data!), size: 27)
        : const Icon(Icons.auto_awesome_outlined, size: 18),
  );
}

Future<void> requestMissingMessages(
  BuildContext context,
  RiverApi app,
  String room,
  List<Json> events,
) async {
  if (app.requestingMessages || app.readOnly || !app.matrixConnected) return;
  final account = app.accountKey;
  if (app.matrix.deviceVerified != true) {
    await showDeviceCode(context, app.matrix);
    if (!context.mounted ||
        account != app.accountKey ||
        app.matrix.deviceVerified != true) {
      return;
    }
  }
  String text;
  try {
    final result = await app.requestMissingMessages(room, events);
    if (result.sent + result.pending == 0) {
      text =
          'Couldn’t request copies. Check that the sender has a verified device and try again after syncing.';
    } else if (result.unavailable > 0) {
      text =
          'Requested some encrypted copies. Try again after syncing for the others.';
    } else if (result.sent > 0) {
      text = 'Requested encrypted copies from the original senders.';
    } else {
      text = 'Already requested. Waiting for the senders.';
    }
  } catch (_) {
    text = 'Couldn’t request messages. Try again after syncing.';
  }
  if (!context.mounted || account != app.accountKey) return;
  ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(text)));
}

class ContentCard extends StatelessWidget {
  const ContentCard({
    super.key,
    required this.app,
    required this.room,
    required this.event,
    required this.reply,
    this.changed,
    this.publicPostId,
    this.audience,
    this.threadControl,
  });
  final RiverApi app;
  final String room;
  final Json event;
  final VoidCallback reply;
  final Future<void> Function()? changed;
  final String? publicPostId, audience;
  final Widget? threadControl;
  @override
  Widget build(BuildContext context) {
    if (event['type'] == 'm.room.encrypted') return const SizedBox.shrink();
    final c = rendered(event);
    final sent = DateTime.fromMillisecondsSinceEpoch(
      event['origin_server_ts'] as int,
    );
    final time =
        '${sent.hour.toString().padLeft(2, '0')}:${sent.minute.toString().padLeft(2, '0')}';
    final timestamp = DateUtils.isSameDay(sent, DateTime.now())
        ? time
        : '${MaterialLocalizations.of(context).formatShortDate(sent)} $time';
    final summary = ((event['reaction_summary'] as List?) ?? []).cast<Json>();
    final replies = event['reply_count'] as int? ?? 0;
    final canEdit =
        event['sender'] == app.user?['user_id'] &&
        [
          'cool.gravitas.river.post.v1',
          'cool.gravitas.river.discussion.v1',
        ].contains(event['type']);
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 2),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Semantics(
            label:
                'Profile picture for ${app.displayName(event['sender'] as String)}',
            image: true,
            excludeSemantics: true,
            child: RiverProfileAvatar(
              key: ValueKey('content-avatar-${event['event_id']}'),
              app: app,
              name: app.displayName(event['sender'] as String),
              avatarUrl: app.personAvatar(
                event['sender'] as String,
                room: event['group_id'] as String?,
              ),
              size: 30,
            ),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                if (c['title'] != null) ...[
                  Text(c['title'] as String, style: contentTitleStyle),
                  const SizedBox(height: 3),
                ],
                if (event['removed'] == true ||
                    (event['unsigned'] as Json?)?['redacted_because'] != null)
                  const Text('Message removed')
                else if ([
                      'm.file',
                      'm.image',
                      'm.audio',
                      'm.video',
                    ].contains(c['msgtype']) ||
                    event['type'] == 'm.sticker')
                  MatrixAttachmentCard(
                    app: app,
                    content: c,
                    sticker: event['type'] == 'm.sticker',
                  )
                else
                  RichBody(
                    c['body'] as String? ?? '',
                    app: app,
                    key: ValueKey('content-body-${event['event_id']}'),
                  ),
                for (final file
                    in ((c['cool.gravitas.river.attachments'] as List?) ?? [])
                        .cast<Json>())
                  ListTile(
                    contentPadding: EdgeInsets.zero,
                    leading: const Icon(Icons.insert_drive_file_outlined),
                    title: Text(file['name'] as String? ?? 'Attachment'),
                    subtitle: const Text(
                      'This old peer attachment is unavailable. Ask the sender to attach it again.',
                    ),
                  ),
                const SizedBox(height: 2),
                Wrap(
                  key: ValueKey('content-meta-${event['event_id']}'),
                  spacing: 6,
                  runSpacing: 0,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    Text(
                      app.displayName(event['sender'] as String),
                      style: contentMetaStyle.copyWith(
                        fontWeight: FontWeight.w500,
                      ),
                    ),
                    Text(
                      event['edited'] == true
                          ? '$timestamp · edited'
                          : timestamp,
                      style: contentMetaStyle,
                    ),
                    if (event['river_encrypted'] == false &&
                        const [
                          'm.room.message',
                          'm.sticker',
                        ].contains(event['type']))
                      const Text('Unencrypted', style: contentMetaStyle),
                    if (audience != null)
                      Text(audience!, style: contentMetaStyle),
                    if (threadControl != null) threadControl!,
                    TextButton.icon(
                      style: contentActionStyle(),
                      onPressed: app.user == null ? null : reply,
                      icon: const Icon(Icons.reply, size: 14),
                      label: Text(
                        replies == 0
                            ? 'Reply'
                            : replies == 1
                            ? '1 reply'
                            : '$replies replies',
                      ),
                    ),
                    ReactionBar(
                      app: app,
                      summary: summary,
                      enabled: app.user != null,
                      change: (emoji, active) async {
                        if (publicPostId != null ||
                            event['type'] == 'cool.gravitas.river.post.v1') {
                          await app.postReaction(
                            publicPostId ?? event['event_id'] as String,
                            emoji,
                            active,
                            target: publicPostId == null
                                ? null
                                : event['event_id'] as String,
                          );
                          if (changed == null) await app.refresh();
                        } else {
                          await app.react(
                            room,
                            event['event_id'] as String,
                            emoji,
                            active,
                            eventRoom: event['room_id'] as String?,
                          );
                        }
                        await changed?.call();
                      },
                    ),
                    if (event['type'] == 'cool.gravitas.river.post.v1' &&
                        (event['publication'] as Json?)?['visibility'] ==
                            'public')
                      TextButton.icon(
                        style: contentActionStyle(),
                        onPressed: () => Clipboard.setData(
                          ClipboardData(
                            text: postLink(event['event_id'] as String),
                          ),
                        ),
                        icon: const Icon(Icons.link, size: 14),
                        label: const Text('Copy public link'),
                      ),
                    if (canEdit)
                      TextButton.icon(
                        style: contentActionStyle(),
                        onPressed: () async {
                          await showDialog<bool>(
                            context: context,
                            builder: (_) =>
                                EntryEditor(app: app, room: room, entry: event),
                          );
                          await changed?.call();
                        },
                        icon: const Icon(Icons.edit_outlined, size: 14),
                        label: const Text('Edit'),
                      ),
                  ],
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class EntryEditor extends StatefulWidget {
  const EntryEditor({
    super.key,
    required this.app,
    required this.room,
    this.entry,
    this.kind = 'post',
    this.initialFiles = const [],
  });
  final List<ComposerFile> initialFiles;
  final RiverApi app;
  final String room, kind;
  final Json? entry;
  @override
  State<EntryEditor> createState() => _EntryEditorState();
}

class _EntryEditorState extends State<EntryEditor> {
  late final files = AttachmentDraft(widget.initialFiles);
  late final account = widget.app.accountKey;
  bool get current => mounted && account == widget.app.accountKey;

  late final title = TextEditingController(
    text: widget.entry == null
        ? ''
        : rendered(widget.entry!)['title'] as String?,
  );
  late final body = TextEditingController(
    text: widget.entry == null
        ? ''
        : rendered(widget.entry!)['body'] as String?,
  );
  late String visibility =
      (widget.entry?['publication'] as Json?)?['visibility'] as String? ??
      'members';
  late String commentsPolicy =
      (widget.entry?['publication'] as Json?)?['comments_policy'] as String? ??
      'members';
  bool get isPost => widget.entry == null
      ? widget.kind == 'post'
      : widget.entry!['type'] == 'cool.gravitas.river.post.v1';
  String? createdEvent;
  bool busy = false;
  String? error, payload;
  String txn = transactionId();
  final form = GlobalKey<FormState>();
  @override
  void dispose() {
    title.dispose();
    body.dispose();
    files.dispose();
    super.dispose();
  }

  Future<void> save() async {
    if (busy || !form.currentState!.validate()) return;
    setState(() {
      busy = true;
      error = null;
    });
    try {
      final markdown = await files.appendToBody(
        widget.app,
        body.text.trim(),
        current: () => current,
      );
      if (!current) return;
      final content = <String, dynamic>{
        'version': 1,
        'title': title.text.trim(),
        'body': markdown,
      };
      final encoded = jsonEncode(content);
      if (encoded != payload) {
        payload = encoded;
        txn = transactionId();
      }
      final existing = widget.entry?['event_id'] as String? ?? createdEvent;
      if (isPost &&
          existing != null &&
          visibility == 'members' &&
          (widget.entry?['publication'] as Json?)?['visibility'] == 'public') {
        await widget.app.publication(
          widget.room,
          existing,
          visibility,
          commentsPolicy,
          refreshAfter: false,
        );
      }
      if (existing != null) {
        await widget.app.editEntry(
          widget.room,
          existing,
          content['title'] as String,
          content['body'] as String,
          refreshAfter: false,
        );
      } else {
        final result = await widget.app.send(
          widget.room,
          'cool.gravitas.river.${widget.kind}.v1',
          content,
          txn,
          refreshAfter: false,
        );
        createdEvent = result['event_id'] as String;
      }
      if (isPost) {
        await widget.app.publication(
          widget.room,
          existing ?? createdEvent!,
          visibility,
          commentsPolicy,
          refreshAfter: false,
        );
      }
      // Persist the complete ordered mutation before waiting for its read model.
      // A slow snapshot must not strand a new post without its visibility policy.
      await widget.app.refresh();
      if (mounted) Navigator.pop(context, true);
    } catch (e) {
      if (mounted) setState(() => error = '$e · Your draft is kept.');
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    scrollable: true,
    title: Text(
      widget.entry != null
          ? 'Edit ${widget.entry!['type'] == 'cool.gravitas.river.post.v1' ? 'post' : 'discussion'}'
          : 'New ${widget.kind}',
    ),
    content: SizedBox(
      width: 600,
      child: Form(
        key: form,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            TextFormField(
              controller: title,
              autofocus: true,
              maxLength: 160,
              decoration: const InputDecoration(labelText: 'Title'),
              validator: (v) =>
                  v?.trim().isNotEmpty == true ? null : 'Add a title.',
            ),
            const SizedBox(height: 12),
            if (isPost) ...[
              DropdownButtonFormField<String>(
                isExpanded: true,
                initialValue: visibility,
                decoration: const InputDecoration(labelText: 'Post audience'),
                items: const [
                  DropdownMenuItem(
                    value: 'members',
                    child: Text('Space members'),
                  ),
                  DropdownMenuItem(
                    value: 'public',
                    child: Text('Public · anyone with the link'),
                  ),
                ],
                onChanged: busy
                    ? null
                    : (v) => setState(() {
                        visibility = v!;
                        if (v != 'public' && commentsPolicy == 'public') {
                          commentsPolicy = 'members';
                        }
                      }),
              ),
              const SizedBox(height: 12),
              DropdownButtonFormField<String>(
                isExpanded: true,
                key: ValueKey('$visibility:$commentsPolicy'),
                initialValue: commentsPolicy,
                decoration: const InputDecoration(labelText: 'Who can comment'),
                items: [
                  const DropdownMenuItem(
                    value: 'members',
                    child: Text('Space members'),
                  ),
                  if (visibility == 'public')
                    const DropdownMenuItem(
                      value: 'public',
                      child: Text('Anyone signed in with Gravitas'),
                    ),
                  const DropdownMenuItem(
                    value: 'disabled',
                    child: Text('Comments disabled'),
                  ),
                ],
                onChanged: busy
                    ? null
                    : (v) => setState(() => commentsPolicy = v!),
              ),
              if (visibility == 'public')
                const Padding(
                  padding: EdgeInsets.symmetric(vertical: 10),
                  child: Text(
                    'The post and new public comments can be read and copied by anyone. Earlier member comments stay private.',
                  ),
                ),
              const SizedBox(height: 12),
            ],
            RichComposer(
              controller: body,
              attachments: files,
              mediaEnabled: widget.app.matrixConnected,
              label: 'Body',
              compact: false,
              hint: 'Share an idea…',
              maxLength: 40000,
              minHeight: 140,
              maxHeight: 320,
              enabled: !busy,
              onSubmit: save,
              validator: (v) => files.isNotEmpty || v?.trim().isNotEmpty == true
                  ? null
                  : 'Write something first.',
            ),
            if (error != null)
              Semantics(
                liveRegion: true,
                child: Text(
                  error!,
                  style: TextStyle(color: Theme.of(context).colorScheme.error),
                ),
              ),
          ],
        ),
      ),
    ),
    actions: [
      TextButton(
        onPressed: busy ? null : () => Navigator.pop(context),
        child: const Text('Cancel'),
      ),
      FilledButton(
        onPressed: busy ? null : save,
        child: Text(
          busy
              ? 'Saving…'
              : widget.entry == null
              ? 'Post'
              : 'Save changes',
        ),
      ),
    ],
  );
}

class ThreadScreen extends StatefulWidget {
  const ThreadScreen({
    super.key,
    required this.app,
    required this.room,
    required this.rootId,
    this.eventRoom,
    this.initialFiles = const [],
  });
  final RiverApi app;
  final String room, rootId;
  final String? eventRoom;
  final List<ComposerFile> initialFiles;
  @override
  State<ThreadScreen> createState() => _ThreadScreenState();
}

class _ThreadScreenState extends State<ThreadScreen> {
  late final files = AttachmentDraft(widget.initialFiles);

  Json? root, parent;
  List<Json> events = [];
  String? cursor, error, payload;
  bool sentUnencrypted = false;
  String txn = transactionId();
  bool loading = false, loaded = false, again = false, sending = false;
  final draft = TextEditingController(), scroll = ScrollController();
  StreamSubscription<void>? subscription;
  @override
  void initState() {
    super.initState();
    unawaited(load());
    subscription = widget.app.changes.stream.listen((_) {
      if (mounted &&
          widget.app.active &&
          (ModalRoute.of(context)?.isCurrent ?? false)) {
        unawaited(load());
      }
    });
  }

  @override
  void dispose() {
    subscription?.cancel();
    draft.dispose();
    files.dispose();
    scroll.dispose();
    super.dispose();
  }

  void merge(List<Json> incoming, {bool older = false}) {
    if (widget.app.matrixConnected) {
      final updates = {for (final e in incoming) e['event_id']: e};
      final existing = events.map((e) => updates[e['event_id']] ?? e).toList();
      final ids = existing.map((e) => e['event_id']).toSet();
      final added = incoming.where((e) => !ids.contains(e['event_id']));
      events = older ? [...added, ...existing] : [...existing, ...added];
      return;
    }
    final all = {for (final e in events) e['event_id'] as String: e};
    for (final e in incoming) {
      all[e['event_id'] as String] = e;
    }
    events = all.values.toList()
      ..sort((a, b) {
        final ax =
            (a['unsigned'] as Json?)?['cool.gravitas.stream_order'] as String?;
        final bx =
            (b['unsigned'] as Json?)?['cool.gravitas.stream_order'] as String?;
        return ax != null && bx != null
            ? ax.compareTo(bx)
            : (a['origin_server_ts'] as int).compareTo(
                b['origin_server_ts'] as int,
              );
      });
  }

  Future<void> load({bool older = false}) async {
    if (loading) {
      again = true;
      return;
    }
    setState(() => loading = true);
    try {
      final result = await widget.app.thread(
        widget.room,
        widget.rootId,
        before: older ? cursor : null,
        eventRoom: widget.eventRoom,
      );
      if (!mounted) return;
      final incoming = (result['events'] as List).cast<Json>();
      if (!loaded &&
          result['root']?['type'] == 'cool.gravitas.river.discussion.v1') {
        unawaited(
          widget.app
              .readEntry(widget.room, result['root']['event_id'] as String)
              .catchError((Object _) {}),
        );
      }
      final overlap = incoming.any(
        (e) => events.any((old) => old['event_id'] == e['event_id']),
      );
      setState(() {
        root = result['root'] as Json;
        if (!loaded || older || (!overlap && incoming.isNotEmpty)) {
          cursor = result['next_cursor'] as String?;
        }
        loaded = true;
        merge(incoming, older: older);
        error = null;
      });
    } catch (e) {
      if (mounted) {
        setState(() {
          error = '$e';
          if (e is ApiException && [401, 403].contains(e.status)) {
            root = null;
            events = [];
            parent = null;
          }
        });
      }
    } finally {
      if (mounted) {
        setState(() => loading = false);
        if (again) {
          again = false;
          unawaited(load());
        }
      }
    }
  }

  Future<void> send() async {
    if (sending ||
        root == null ||
        (draft.text.trim().isEmpty && !files.isNotEmpty)) {
      return;
    }
    final account = widget.app.accountKey;
    bool current() => mounted && widget.app.accountKey == account;
    final body = draft.text.trim();
    final c = <String, dynamic>{
      'msgtype': 'm.text',
      'body': body,
      'cool.gravitas.river': {'version': 1, 'kind': 'reply'},
      'm.relates_to': {
        'rel_type': 'm.thread',
        'event_id': root!['event_id'],
        'is_falling_back': false,
        'm.in_reply_to': {'event_id': parent?['event_id'] ?? root!['event_id']},
      },
    };
    final encoded = jsonEncode(c);
    if (encoded != payload) {
      payload = encoded;
      txn = transactionId();
    }
    setState(() => sending = true);
    try {
      final filesUnencrypted = files.isNotEmpty
          ? await widget.app.sendComposerFiles(
              widget.room,
              files,
              eventRoom: widget.eventRoom,
              relation: c['m.relates_to'] as Json,
              current: current,
            )
          : false;
      if (!current()) return;
      final result = body.isEmpty
          ? null
          : await widget.app.send(
              widget.room,
              'm.room.message',
              c,
              txn,
              eventRoom: widget.eventRoom,
            );
      if (!mounted) return;
      if (draft.text.trim() == body) draft.clear();
      setState(() {
        parent = null;
        sentUnencrypted =
            filesUnencrypted || result?['river_encrypted'] == false;
      });
      await load();
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && scroll.hasClients) {
          scroll.jumpTo(scroll.position.maxScrollExtent);
        }
      });
    } catch (e) {
      if (mounted) setState(() => error = '$e · Your draft is kept.');
    } finally {
      if (mounted) setState(() => sending = false);
    }
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(
      title: const Text('Thread'),
      actions: [
        if (widget.app.matrixConnected &&
            ((root != null && needsRoomKey(root!)) || events.any(needsRoomKey)))
          IconButton(
            tooltip: 'Request missing messages',
            onPressed: widget.app.readOnly
                ? null
                : () => requestMissingMessages(
                    context,
                    widget.app,
                    widget.room,
                    [if (root != null) root!, ...events],
                  ),
            icon: const Icon(Icons.restore),
          ),
      ],
    ),
    body: Column(
      children: [
        if (error != null)
          MaterialBanner(
            content: Text(error!),
            actions: [
              TextButton(onPressed: () => load(), child: const Text('Retry')),
            ],
          ),
        if (!loaded && loading) const LinearProgressIndicator(),
        Expanded(
          child: ListView(
            controller: scroll,
            padding: const EdgeInsets.all(12),
            children: [
              if (root != null && !needsRoomKey(root!))
                ContentCard(
                  app: widget.app,
                  room: widget.room,
                  event: root!,
                  reply: () => setState(() => parent = null),
                  changed: () => load(),
                ),
              const Divider(height: 20),
              if (cursor != null)
                TextButton(
                  onPressed: loading ? null : () => load(older: true),
                  child: const Text('Load earlier replies'),
                ),
              if (loaded &&
                  events.isEmpty &&
                  root != null &&
                  !needsRoomKey(root!))
                const Padding(
                  padding: EdgeInsets.all(20),
                  child: Text('Start the thread.'),
                ),
              CommentTree(
                events: readableMessages(events),
                parentOf: getReplyParent,
                replyTarget: parent?['event_id'] as String?,
                composer: replyComposer(),
                branchBuilder: (e, control) => ContentCard(
                  app: widget.app,
                  room: widget.room,
                  event: e,
                  threadControl: control,
                  reply: () => setState(() => parent = e),
                  changed: () => load(),
                ),
              ),
            ],
          ),
        ),
        if (root != null && parent == null)
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12),
            child: replyComposer(),
          ),
      ],
    ),
  );
  Widget replyComposer() => SafeArea(
    top: false,
    child: Padding(
      padding: const EdgeInsets.symmetric(vertical: 8),
      child: Column(
        children: [
          if (sentUnencrypted ||
              widget.app.isUnencryptedChat(widget.room, widget.eventRoom))
            Semantics(
              liveRegion: true,
              child: Text(
                sentUnencrypted
                    ? 'Reply sent unencrypted'
                    : 'Replies are unencrypted',
              ),
            ),
          if (parent != null)
            Row(
              children: [
                Expanded(
                  child: Text(
                    'Replying to ${widget.app.displayName(parent!['sender'] as String)}',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
                IconButton(
                  tooltip: 'Cancel quoted reply',
                  onPressed: () => setState(() => parent = null),
                  icon: const Icon(Icons.close),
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
                  label: 'Reply',
                  hint: 'Write a reply…',
                  onSubmit: sending ? null : send,
                ),
              ),
              const SizedBox(width: 10),
              IconButton.filled(
                tooltip: 'Send reply',
                onPressed: sending ? null : send,
                icon: Icon(sending ? Icons.hourglass_top : Icons.arrow_upward),
              ),
            ],
          ),
        ],
      ),
    ),
  );
}

String? getReplyParent(Json e) =>
    (((crossRoomThread(e) ?? (e['content'] as Json)['m.relates_to'])
                as Map?)?['m.in_reply_to']
            as Json?)?['event_id']
        as String?;

class EntryFeed extends StatefulWidget {
  const EntryFeed({
    super.key,
    required this.app,
    required this.room,
    required this.kind,
  });
  final RiverApi app;
  final String room, kind;
  @override
  State<EntryFeed> createState() => _EntryFeedState();
}

class _EntryFeedState extends State<EntryFeed> {
  final events = <Json>[];
  String? cursor, error;
  bool loading = false;
  StreamSubscription<void>? changes;
  @override
  void initState() {
    super.initState();
    unawaited(load());
    changes = widget.app.changes.stream.listen((_) => load());
  }

  @override
  void dispose() {
    changes?.cancel();
    super.dispose();
  }

  Future<void> load({bool more = false}) async {
    if (loading || !mounted) return;
    setState(() => loading = true);
    try {
      final r = await widget.app.request(
        '/api/spaces/${widget.room}/entries?kind=${widget.kind}${more && cursor != null ? '&before=${Uri.encodeQueryComponent(cursor!)}' : ''}',
      );
      if (!mounted) return;
      setState(() {
        final all = {for (final e in events) e['event_id']: e};
        for (final e in (r['events'] as List).cast<Json>()) {
          all[e['event_id']] = e;
        }
        events
          ..clear()
          ..addAll(all.values);
        events.sort(
          (a, b) => '${(b['unsigned'] as Json?)?['cool.gravitas.stream_order']}'
              .compareTo(
                '${(a['unsigned'] as Json?)?['cool.gravitas.stream_order']}',
              ),
        );
        if (more || cursor == null) cursor = r['next_cursor'] as String?;
        error = null;
      });
    } catch (e) {
      if (mounted) setState(() => error = '$e');
    } finally {
      if (mounted) setState(() => loading = false);
    }
  }

  @override
  Widget build(BuildContext context) => ListView(
    padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
    children: [
      if (loading) const LinearProgressIndicator(),
      if (error != null)
        ListTile(
          title: Text(error!),
          trailing: TextButton(onPressed: load, child: const Text('Retry')),
        ),
      if (events.isEmpty && !loading && error == null)
        Text('Start the ${widget.kind == 'post' ? 'posts' : 'discussions'}.'),
      for (final e in events)
        Padding(
          padding: const EdgeInsets.symmetric(vertical: 6),
          child: ContentCard(
            app: widget.app,
            room: widget.room,
            event: e,
            changed: load,
            reply: () async {
              await Navigator.push<void>(
                context,
                HistoryPageRoute(
                  builder: (_) => widget.kind == 'post'
                      ? PostScreen(
                          app: widget.app,
                          event: e['event_id'] as String,
                        )
                      : ThreadScreen(
                          app: widget.app,
                          room: widget.room,
                          rootId: e['event_id'] as String,
                        ),
                ),
              );
              if (mounted) await load();
            },
          ),
        ),
      if (cursor != null)
        TextButton(
          onPressed: loading ? null : () => load(more: true),
          child: const Text('Load older entries'),
        ),
    ],
  );
}
