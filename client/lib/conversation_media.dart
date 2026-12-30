import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import 'attachment_limits.dart';
import 'composer_attachments.dart';
import 'matrix_messaging.dart';
import 'matrix_timeline.dart';

const photoLibraryChannel = MethodChannel('cool.gravitas.river/photo-library');

bool get supportsPhotoLibrary =>
    !kIsWeb &&
    (defaultTargetPlatform == TargetPlatform.android ||
        defaultTargetPlatform == TargetPlatform.iOS);

class MediaPreferences {
  const MediaPreferences({this.automatic = true, this.since});
  final bool automatic;
  final int? since;
  bool get save => since != null;
  MatrixJson toJson() => {'auto': automatic, 'since': since};
}

/// One instance per Matrix device. Only the SDK stores file bytes on disk.
/// In-memory requests are shared between the timeline and the library writer.
class ConversationMedia {
  ConversationMedia(this.matrix, this.engine, this.changed);
  final VoidCallback changed;
  final MatrixMessaging matrix;
  final MatrixTransport engine;
  bool get current => matrix.connected && identical(matrix.transport, engine);
  bool get canSave => supportsPhotoLibrary && !matrix.temporary;

  final _preferences = <String, MediaPreferences>{};
  final _enabling = <String>{};
  final _checkpoints = <String, Map<String, String>>{};
  bool available = false;
  MediaPreferences forRoom(String? room) =>
      _preferences[room] ?? MediaPreferences(automatic: available);
  bool get saving => canSave && _preferences.values.any((p) => p.save);

  Future<void> restore() async {
    try {
      final data = await engine.action({
        'action': 'local_read',
        'scope': 'media_preferences',
      });
      final values = data['value'] as MatrixJson?;
      for (final entry in (values ?? <String, dynamic>{}).entries) {
        final value = entry.value as MatrixJson;
        if (value['last'] case final Map last) {
          _checkpoints[entry.key] = Map<String, String>.from(last);
        }
        _preferences[entry.key] = MediaPreferences(
          automatic: value['auto'] == true,
          since: value['since'] as int?,
        );
      }
      available = true;
    } catch (_) {
      // Never silently re-enable downloads or exports on a failed read.
      _preferences.clear();
    }
  }

  bool _joined(String room) =>
      current &&
      matrix.roomList.any(
        (r) => r['room_id'] == room && r['membership'] == 'join',
      );

  Future<void> _persist() => matrix.writeLocal('media_preferences', {
    for (final item in _preferences.entries)
      if (!item.value.automatic || item.value.save)
        item.key: {
          ...item.value.toJson(),
          if (item.value.save) 'last': _checkpoints[item.key],
        },
  });

  Future<void> update(String room, {bool? automatic, bool? save}) async {
    if (!available || !_joined(room)) {
      throw StateError('Conversation unavailable.');
    }
    final previous = forRoom(room);
    if (save == true && !previous.save) {
      if (!canSave ||
          await photoLibraryChannel.invokeMethod<bool>('authorize') != true) {
        throw StateError(
          'Allow River to add photos and videos in device settings.',
        );
      }
    }
    if (!_joined(room)) throw StateError('Conversation unavailable.');
    final value = MediaPreferences(
      automatic: automatic ?? previous.automatic,
      since: save == null
          ? previous.since
          : save
          ? previous.since ?? DateTime.now().millisecondsSinceEpoch
          : null,
    );
    // Stop pending writes immediately, including while the setting is saved.
    if (value.save && !previous.save) _enabling.add(room);
    _preferences[room] = value;
    try {
      await _persist();
    } catch (_) {
      _preferences[room] = previous;
      throw StateError('Could not save your media settings. Try again.');
    } finally {
      _enabling.remove(room);
    }
    if (!value.save) {
      failures.remove(room);
      _checkpoints.remove(room);
    }
    if (current) changed();
  }

  final _pending = <String, Future<Uint8List>>{};
  final _recent = <String, Uint8List>{};
  int _bytes = 0;
  Future<Uint8List> download(MatrixJson content) async {
    if (!current) throw StateError('Device changed.');
    final file = content['file'];
    final source = file is Map ? file['url'] : content['url'];
    if (mxcUri(source) == null) {
      throw const FormatException('Invalid media source.');
    }
    final info = content['info'];
    if (info is Map &&
        info['size'] is int &&
        info['size'] > maxAttachmentBytes) {
      throw StateError('Attachment too large.');
    }
    final key = jsonEncode([content['msgtype'], file ?? source]);
    final cached = _recent.remove(key);
    if (cached != null) return _recent[key] = cached;
    return _pending.putIfAbsent(key, () async {
      try {
        final bytes = await engine.downloadAttachment(content);
        checkAttachmentSize(bytes.length);
        if (!current) throw StateError('Device changed.');
        const budget = 32 * 1024 * 1024;
        if (content['msgtype'] == 'm.image') {
          while (_recent.length >= 64 || _bytes + bytes.length > budget) {
            _bytes -= _recent.remove(_recent.keys.first)!.length;
          }
          _recent[key] = bytes;
          _bytes += bytes.length;
        }
        return bytes;
      } finally {
        _pending.remove(key);
      }
    });
  }

  final failures = <String>{};
  final _queued = <(String, String)>{};
  final _saved = <(String, String)>{};
  Future<void> _writes = Future.value();
  Future<void> get idle async {
    await Future.wait(_scans.values.toList());
    await _writes;
  }

  // Drive exports from synced events, never from widget builds, scrolling or
  // history navigation. A durable receipt also covers app restarts.
  void observe(String room, Iterable<MatrixJson> events) {
    final since = forRoom(room).since;
    if (since == null ||
        !canSave ||
        _enabling.contains(room) ||
        !_joined(room)) {
      return;
    }
    for (final e in events) {
      final id = e['event_id'],
          wire = e['room_id'],
          sent = e['origin_server_ts'];
      final content = e['content'];
      if (id is! String ||
          wire is! String ||
          sent is! int ||
          sent <= since ||
          e['type'] != 'm.room.message' ||
          e['removed'] == true ||
          (e['unsigned'] is Map && e['unsigned']['redacted_because'] != null) ||
          e['sender'] is! String ||
          e['sender'] == matrix.userId ||
          content is! MatrixJson ||
          !const {'m.image', 'm.video'}.contains(content['msgtype'])) {
        continue;
      }
      final key = (wire, id);
      if (_saved.contains(key) || !_queued.add(key)) continue;
      bool allowed() =>
          _joined(room) && _joined(wire) && forRoom(room).since == since;
      _writes = _writes.then((_) async {
        try {
          if (!allowed()) return;
          if (await matrix.readLocal('photo_saved', room: wire, event: id) ==
              null) {
            if (!allowed()) return;
            final bytes = await download(content);
            if (!allowed()) return;
            await photoLibraryChannel.invokeMethod<void>('save', {
              'bytes': bytes,
              'video': content['msgtype'] == 'm.video',
            });
            if (!current) return;
            _saved.add(key);
            await matrix.writeLocal('photo_saved', {}, room: wire, event: id);
          }
          _saved.add(key);
          if (_saved.length > 1024) _saved.remove(_saved.first);
        } catch (_) {
          if (allowed() && failures.add(room)) changed();
        } finally {
          _queued.remove(key);
        }
      });
    }
  }

  final _scans = <String, Future<void>>{};

  // Only opted-in rooms need a timeline read when another chat is open.
  Future<void> syncRoom(
    String room,
    String wire, {
    MatrixJson? firstPage,
  }) async {
    final since = forRoom(room).since;
    if (since == null ||
        !canSave ||
        _enabling.contains(room) ||
        !_joined(room) ||
        !_joined(wire)) {
      return;
    }
    final running = _scans[wire];
    if (running != null) await running;
    await _scans.putIfAbsent(
      wire,
      () => Future.microtask(() async {
        bool allowed() =>
            _joined(room) && _joined(wire) && forRoom(room).since == since;
        try {
          String? cursor, newest;
          final last = _checkpoints[room]?[wire];
          final seen = <String?>{};
          final batch = <MatrixJson>[];
          while (allowed() && seen.add(cursor)) {
            final page = cursor == null && firstPage != null
                ? firstPage
                : await engine.history(wire, cursor);
            if (!allowed()) return;
            final rows = (page['events'] as List).cast<MatrixJson>();
            if (rows.isEmpty) break;
            newest ??= rows.last['event_id'] as String?;
            // Keep redactions across page boundaries. Discard unrelated content
            // while catching up after a long time offline.
            for (final e in rows) {
              final content = e['content'];
              if (e['type'] == 'm.room.redaction' ||
                  (content is Map &&
                      const {
                        'm.image',
                        'm.video',
                      }.contains(content['msgtype']))) {
                batch.add({...e, 'room_id': wire});
              }
            }
            cursor = page['next_cursor'] as String?;
            if (cursor == null ||
                rows.any((e) => e['event_id'] == last) ||
                (rows.first['origin_server_ts'] as int? ?? 0) <= since) {
              break;
            }
          }
          if (!allowed() || newest == null) return;
          failures.remove(room);
          observe(room, renderMatrixTimeline(batch, matrix.userId));
          await _writes;
          if (!allowed() || failures.contains(room) || newest == last) return;
          (_checkpoints[room] ??= {})[wire] = newest;
          await _persist();
        } catch (_) {
          if (allowed() && failures.add(room)) changed();
        } finally {
          _scans.remove(wire);
        }
      }),
    );
  }
}
