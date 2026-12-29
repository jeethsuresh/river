import 'package:flutter/material.dart';

import 'conversation_media.dart';

class ConversationMediaSettings extends StatefulWidget {
  const ConversationMediaSettings({
    super.key,
    required this.media,
    required this.room,
    required this.name,
  });

  final ConversationMedia media;
  final String room, name;

  @override
  State<ConversationMediaSettings> createState() =>
      _ConversationMediaSettingsState();
}

class _ConversationMediaSettingsState extends State<ConversationMediaSettings> {
  bool busy = false;
  String? error;

  Future<void> update({bool? automatic, bool? save}) async {
    setState(() {
      busy = true;
      error = null;
    });
    try {
      await widget.media.update(widget.room, automatic: automatic, save: save);
    } on StateError catch (e) {
      error = e.message;
    } catch (_) {
      error = 'Could not update media settings. Try again.';
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final media = widget.media;
    final prefs = media.forRoom(widget.room);
    final enabled = !busy && media.current && media.available;
    return AlertDialog(
      title: const Text('Conversation media'),
      scrollable: true,
      content: SizedBox(
        width: 400,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(widget.name, style: Theme.of(context).textTheme.titleMedium),
            SwitchListTile.adaptive(
              contentPadding: EdgeInsets.zero,
              title: const Text('Download images automatically'),
              subtitle: Text(
                media.matrix.temporary
                    ? 'Show images in this chat during this temporary session.'
                    : 'Show images in this chat and cache them on this device.',
              ),
              value: prefs.automatic,
              onChanged: enabled ? (value) => update(automatic: value) : null,
            ),
            if (media.canSave)
              SwitchListTile.adaptive(
                contentPadding: EdgeInsets.zero,
                title: const Text('Save to photo library'),
                subtitle: const Text(
                  'Download new photos and videos you receive here and save them outside River. Other apps and cloud backups may access them.',
                ),
                value: prefs.save,
                onChanged: enabled ? (value) => update(save: value) : null,
              ),
            if (!media.available ||
                error != null ||
                media.failures.contains(widget.room))
              Text(
                error ??
                    (!media.available
                        ? 'Media settings are unavailable. Reopen River to try again.'
                        : 'Some media could not be saved. Check photo permissions and available storage.'),
                style: TextStyle(color: Theme.of(context).colorScheme.error),
              ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('Done'),
        ),
      ],
    );
  }
}
