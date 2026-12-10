import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'composer_attachments.dart';
import 'composer_clipboard.dart';
import 'composer_markdown.dart';
import 'media.dart';
import 'media_widgets.dart';
import 'publishing_widgets.dart' show MarkdownShortcuts;

class RichComposer extends StatefulWidget {
  const RichComposer({
    super.key,
    required this.controller,
    this.label = 'Message',
    this.hint = 'Write something…',
    this.maxLength = 16000,
    this.minHeight = 48,
    this.maxHeight = 150,
    this.enabled = true,
    this.compact = true,
    this.onSubmit,
    this.sendOnEnter = false,
    this.onAttach,
    this.attachments,
    this.mediaEnabled = true,
    this.onChanged,
    this.validator,
  });
  final TextEditingController controller;
  final String label, hint;
  final int maxLength;
  final double minHeight, maxHeight;
  final bool enabled, compact, mediaEnabled;
  final bool sendOnEnter;
  final VoidCallback? onSubmit, onAttach;
  final AttachmentDraft? attachments;
  final ValueChanged<String>? onChanged;
  final FormFieldValidator<String>? validator;

  @override
  State<RichComposer> createState() => _RichComposerState();
}

class _RichComposerState extends State<RichComposer> {
  final focus = FocusNode();
  final field = GlobalKey<FormFieldState<String>>();
  late final ComposerMarkdownController editor;
  late final VoidCallback stopBrowserPaste;
  bool syncing = false, importing = false;
  late String loaded;

  bool get canAttach =>
      widget.enabled && widget.mediaEnabled && widget.attachments != null;
  bool get desktopSend =>
      widget.sendOnEnter &&
      const {
        TargetPlatform.linux,
        TargetPlatform.macOS,
        TargetPlatform.windows,
      }.contains(defaultTargetPlatform);

  @override
  void initState() {
    super.initState();
    loaded = widget.controller.text;
    editor = ComposerMarkdownController.fromValue(widget.controller.value)
      ..addListener(editorChanged);
    widget.controller.addListener(sourceChanged);
    widget.attachments?.addListener(attachmentsChanged);
    stopBrowserPaste = listenForBrowserFilePaste(
      () =>
          canAttach &&
          focus.hasFocus &&
          ModalRoute.of(context)?.isCurrent != false,
      (files) => unawaited(import(() => files)),
    );
  }

  void attachmentsChanged() {
    if (mounted) setState(() {});
  }

  void editorChanged() {
    if (syncing) return;
    syncing = true;
    widget.controller.value = editor.value;
    syncing = false;
    textChanged();
  }

  void sourceChanged() {
    if (syncing) return;
    syncing = true;
    editor.value = widget.controller.value;
    syncing = false;
    textChanged();
  }

  void textChanged() {
    if (loaded == editor.text) return;
    loaded = editor.text;
    field.currentState?.didChange(loaded);
    widget.onChanged?.call(loaded);
  }

  @override
  void didUpdateWidget(covariant RichComposer oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controller != widget.controller) {
      oldWidget.controller.removeListener(sourceChanged);
      widget.controller.addListener(sourceChanged);
      sourceChanged();
    }
    if (oldWidget.attachments != widget.attachments) {
      oldWidget.attachments?.removeListener(attachmentsChanged);
      widget.attachments?.addListener(attachmentsChanged);
    }
  }

  void replaceSelection(String value) {
    final start = editor.selection.isValid
        ? editor.selection.start
        : editor.text.length;
    final end = editor.selection.isValid
        ? editor.selection.end
        : editor.text.length;
    final next = editor.text.replaceRange(start, end, value);
    if (next.characters.length > widget.maxLength) return;
    editor.value = TextEditingValue(
      text: next,
      selection: TextSelection.collapsed(offset: start + value.length),
    );
  }

  Future<void> import(
    Future<List<ComposerFile>> Function() read, {
    Future<void> Function()? otherwise,
  }) async {
    if (!canAttach || importing) return;
    final target = widget.attachments!;
    setState(() => importing = true);
    try {
      final files = await read();
      if (!mounted ||
          !canAttach ||
          target != widget.attachments ||
          ModalRoute.of(context)?.isCurrent == false) {
        return;
      }
      if (files.isEmpty) {
        await otherwise?.call();
      } else {
        target.add(files);
      }
    } catch (error) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Could not attach files. $error')),
        );
      }
    } finally {
      if (mounted) setState(() => importing = false);
    }
  }

  Future<void> paste([EditableTextState? state]) => import(
    readClipboardFiles,
    otherwise: () async {
      if (state != null) {
        await state.pasteText(SelectionChangedCause.toolbar);
      } else {
        if (focus.context case final context? when focus.hasFocus) {
          Actions.maybeInvoke(
            context,
            const PasteTextIntent(SelectionChangedCause.keyboard),
          );
        }
      }
    },
  );

  Future<void> mediaMenu() async {
    final target = widget.attachments;
    final action = await showModalBottomSheet<String>(
      context: context,
      builder: (context) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (canAttach) ...[
              ListTile(
                leading: const Icon(Icons.attach_file),
                title: const Text('Choose files'),
                onTap: () => Navigator.pop(context, 'files'),
              ),
              ListTile(
                leading: const Icon(Icons.image_outlined),
                title: const Text('Choose sticker image'),
                onTap: () => Navigator.pop(context, 'stickerFile'),
              ),
            ],
            ListTile(
              leading: const Icon(Icons.auto_awesome_outlined),
              title: const Text('Saved stickers'),
              onTap: () => Navigator.pop(context, 'stickers'),
            ),
            ListTile(
              leading: const Icon(Icons.gif_box_outlined),
              title: const Text('Image or GIF link'),
              onTap: () => Navigator.pop(context, 'link'),
            ),
          ],
        ),
      ),
    );
    if (!mounted || !widget.enabled || target != widget.attachments) return;
    if (action == 'files' || action == 'stickerFile') {
      await import(() => pickComposerFiles(sticker: action == 'stickerFile'));
    } else if (action != null) {
      final sticker = action == 'stickers';
      final url = sticker
          ? await chooseSticker(context)
          : await askMediaLink(context);
      if (url != null &&
          mounted &&
          widget.enabled &&
          target == widget.attachments) {
        replaceSelection('\n\n${mediaMarkdown(url, sticker: sticker)}\n\n');
      }
    }
  }

  @override
  void dispose() {
    stopBrowserPaste();
    widget.controller.removeListener(sourceChanged);
    widget.attachments?.removeListener(attachmentsChanged);
    editor.dispose();
    focus.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => FormField<String>(
    key: field,
    initialValue: widget.controller.text,
    validator: (_) => widget.validator?.call(widget.controller.text),
    builder: (state) => InputDecorator(
      decoration: InputDecoration(
        errorText: state.errorText,
        contentPadding: const EdgeInsets.fromLTRB(8, 4, 8, 4),
        border: OutlineInputBorder(borderRadius: BorderRadius.circular(12)),
        filled: true,
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (widget.attachments?.isNotEmpty == true)
            Padding(
              padding: const EdgeInsets.only(top: 6),
              child: Wrap(
                spacing: 6,
                runSpacing: 4,
                children: [
                  for (final file in widget.attachments!.files)
                    InputChip(
                      avatar: file.isImage
                          ? ClipRRect(
                              borderRadius: BorderRadius.circular(4),
                              child: Image.memory(
                                file.bytes,
                                width: 24,
                                height: 24,
                                fit: BoxFit.cover,
                                cacheWidth: 48,
                                errorBuilder: (_, _, _) =>
                                    const Icon(Icons.image_outlined),
                              ),
                            )
                          : Icon(
                              file.mime.startsWith('audio/')
                                  ? Icons.audio_file_outlined
                                  : file.mime.startsWith('video/')
                                  ? Icons.video_file_outlined
                                  : Icons.attach_file,
                              size: 17,
                            ),
                      label: ConstrainedBox(
                        constraints: const BoxConstraints(maxWidth: 160),
                        child: Text(file.name, overflow: TextOverflow.ellipsis),
                      ),
                      onDeleted: canAttach
                          ? () => widget.attachments!.remove(file)
                          : null,
                    ),
                ],
              ),
            ),
          Row(
            crossAxisAlignment: CrossAxisAlignment.end,
            children: [
              Expanded(
                child: ConstrainedBox(
                  constraints: BoxConstraints(
                    minHeight: widget.minHeight,
                    maxHeight: widget.maxHeight,
                  ),
                  child: CallbackShortcuts(
                    bindings: {
                      if (!kIsWeb && canAttach)
                        for (final meta in [false, true])
                          SingleActivator(
                            LogicalKeyboardKey.keyV,
                            control: !meta,
                            meta: meta,
                          ): paste,
                    },
                    child: MarkdownShortcuts(
                      controller: editor,
                      onSubmit: widget.enabled ? widget.onSubmit : null,
                      sendOnEnter: desktopSend && widget.enabled,
                      child: Semantics(
                        label: widget.label,
                        child: TextField(
                          controller: editor,
                          focusNode: focus,
                          enabled: widget.enabled,
                          minLines: widget.compact ? 1 : 5,
                          maxLines: null,
                          maxLength: widget.maxLength,
                          keyboardType: TextInputType.multiline,
                          textInputAction: TextInputAction.newline,
                          decoration: InputDecoration(
                            labelText: widget.compact ? null : widget.label,
                            hintText: widget.hint,
                            counterText: '',
                            contentPadding: const EdgeInsets.symmetric(
                              vertical: 9,
                              horizontal: 6,
                            ),
                            border: InputBorder.none,
                            filled: false,
                            enabledBorder: InputBorder.none,
                            focusedBorder: InputBorder.none,
                          ),
                          contentInsertionConfiguration: canAttach
                              ? ContentInsertionConfiguration(
                                  onContentInserted: (content) {
                                    final bytes = content.data;
                                    if (bytes == null) return;
                                    final extension = content.mimeType
                                        .split('/')
                                        .last
                                        .replaceAll(
                                          RegExp(r'[^a-zA-Z0-9]'),
                                          '',
                                        );
                                    unawaited(
                                      import(
                                        () async => [
                                          ComposerFile(
                                            'Sticker.$extension',
                                            content.mimeType,
                                            bytes,
                                            sticker: true,
                                          ),
                                        ],
                                      ),
                                    );
                                  },
                                )
                              : null,
                          contextMenuBuilder: !kIsWeb && canAttach
                              ? (context, state) {
                                  final buttons = state.contextMenuButtonItems;
                                  var hasPaste = false;
                                  final updated = [
                                    for (final button in buttons)
                                      if (button.type ==
                                          ContextMenuButtonType.paste)
                                        (() {
                                          hasPaste = true;
                                          return button.copyWith(
                                            onPressed: () {
                                              ContextMenuController.removeAny();
                                              unawaited(paste(state));
                                            },
                                          );
                                        })()
                                      else
                                        button,
                                  ];
                                  if (!hasPaste) {
                                    updated.add(
                                      ContextMenuButtonItem(
                                        type: ContextMenuButtonType.paste,
                                        onPressed: () {
                                          ContextMenuController.removeAny();
                                          unawaited(paste(state));
                                        },
                                      ),
                                    );
                                  }
                                  return AdaptiveTextSelectionToolbar.buttonItems(
                                    anchors: state.contextMenuAnchors,
                                    buttonItems: updated,
                                  );
                                }
                              : (context, state) =>
                                    AdaptiveTextSelectionToolbar.editableText(
                                      editableTextState: state,
                                    ),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
              if (importing)
                const SizedBox.square(
                  dimension: 24,
                  child: CircularProgressIndicator(strokeWidth: 2),
                )
              else
                IconButton(
                  tooltip: 'Attach files',
                  onPressed: widget.enabled
                      ? widget.onAttach ?? mediaMenu
                      : null,
                  icon: const Icon(Icons.add_circle_outline),
                ),
            ],
          ),
        ],
      ),
    ),
  );
}
