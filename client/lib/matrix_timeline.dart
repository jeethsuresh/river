typedef MatrixEvent = Map<String, dynamic>;

const riverThreadRelation = 'cool.gravitas.river.thread.v1';

Map? crossRoomThread(MatrixEvent event) {
  final relation = (event['content'] as Map?)?[riverThreadRelation];
  return relation is Map &&
          relation['rel_type'] == 'm.thread' &&
          relation['room_id'] is String &&
          relation['event_id'] is String
      ? relation
      : null;
}

/// Render SDK-decrypted events in their supplied DAG order. Edits only apply
/// to the same sender and event type; a relation is never an authorization.
List<MatrixEvent> renderMatrixTimeline(List<MatrixEvent> raw, String? ownUser) {
  final events = [for (final event in raw) Map<String, dynamic>.of(event)];
  final byId = {for (final event in events) event['event_id']: event};
  final reactions = <String, Map<String, Set<String>>>{};
  final replies = <String, Set<String>>{};
  final redactions = {
    for (final event in events)
      if (event['type'] == 'm.room.redaction')
        (
          event['room_id'],
          event['redacts'] ?? (event['content'] as Map?)?['redacts'],
        ),
  };
  bool redacted(MatrixEvent e) =>
      (e['unsigned'] as Map?)?['redacted_because'] != null ||
      redactions.contains((e['room_id'], e['event_id']));
  for (final event in events) {
    if (redacted(event)) {
      event['removed'] = true;
      continue;
    }
    final content = event['content'] as Map? ?? {};
    final thread = crossRoomThread(event);
    if (event['type'] == 'm.room.message' &&
        thread != null &&
        byId[thread['event_id']]?['room_id'] == thread['room_id']) {
      replies
          .putIfAbsent(thread['event_id'] as String, () => {})
          .add(event['event_id'] as String);
    }
    final relation = content['m.relates_to'] as Map? ?? {};
    final target = relation['event_id'];
    final original = byId[target];
    if (original == null ||
        original['room_id'] != event['room_id'] ||
        redacted(original)) {
      continue;
    }
    if (relation['rel_type'] == 'm.replace' &&
        event['sender'] == original['sender'] &&
        event['type'] == original['type'] &&
        content['m.new_content'] is Map) {
      original['rendered_content'] = (content['m.new_content'] as Map)
          .cast<String, dynamic>();
      original['edited'] = true;
      if (event['river_encrypted'] == false) {
        original['river_encrypted'] = false;
      }
    }
    if (event['type'] == 'm.reaction' &&
        relation['rel_type'] == 'm.annotation' &&
        relation['key'] is String &&
        event['sender'] is String) {
      reactions
          .putIfAbsent(target as String, () => {})
          .putIfAbsent(relation['key'] as String, () => {})
          .add(event['sender'] as String);
    }
    if (relation['rel_type'] == 'm.thread' &&
        event['type'] == 'm.room.message') {
      replies
          .putIfAbsent(target as String, () => {})
          .add(event['event_id'] as String);
    }
  }
  for (final event in events) {
    final relation =
        ((event['unsigned'] as Map?)?['m.relations'] as Map?) ?? {};
    final counts = <String, int>{};
    for (final annotation
        in ((relation['m.annotation'] as Map?)?['chunk'] as List? ?? [])) {
      if (annotation is Map &&
          annotation['type'] == 'm.reaction' &&
          annotation['key'] is String &&
          annotation['count'] is int) {
        counts[annotation['key'] as String] = annotation['count'] as int;
      }
    }
    final seen = reactions[event['event_id']] ?? {};
    for (final reaction in seen.entries) {
      if (reaction.value.length > (counts[reaction.key] ?? 0)) {
        counts[reaction.key] = reaction.value.length;
      }
    }
    event['reaction_summary'] = [
      for (final count in counts.entries)
        {
          'key': count.key,
          'count': count.value,
          'mine': seen[count.key]?.contains(ownUser) ?? false,
          'active': seen[count.key]?.contains(ownUser) ?? false,
        },
    ];
    final bundled = (relation['m.thread'] as Map?)?['count'] as int? ?? 0;
    final observed = replies[event['event_id']]?.length ?? 0;
    event['reply_count'] = bundled > observed ? bundled : observed;
  }
  return events
      .where(
        (e) =>
            ((e['content'] as Map?)?['m.relates_to'] as Map?)?['rel_type'] !=
            'm.replace',
      )
      .toList();
}

bool needsRoomKey(MatrixEvent event) =>
    event['type'] == 'm.room.encrypted' &&
    event['removed'] != true &&
    (event['unsigned'] as Map?)?['redacted_because'] == null;

/// A presentation pass over visible rows. Keep each ciphertext in the cache
/// so a subsequent sync can split the run wherever a key has arrived.
List<MatrixEvent> bundleMissingKeys(Iterable<MatrixEvent> visible) {
  final rows = <MatrixEvent>[];
  for (final event in visible) {
    if (!needsRoomKey(event)) {
      rows.add(event);
    } else if (rows.isNotEmpty && needsRoomKey(rows.last)) {
      rows.last['missing_count'] = (rows.last['missing_count'] as int) + 1;
    } else {
      rows.add({...event, 'missing_count': 1});
    }
  }
  return rows;
}

/// Show the most recent observed send per device in this conversation. Names
/// are labels, never evidence of trust. Encryption comes from the SDK or the
/// encrypted wire event, never a boolean supplied by the sender.
Map<String, List<String>> sendingDevices(Iterable<MatrixEvent> events) {
  final byUser = <String, Map<String, String>>{};
  for (final e in events) {
    if (e['removed'] == true ||
        (e['unsigned'] as Map?)?['redacted_because'] != null ||
        ![
          'm.room.message',
          'm.sticker',
          'm.room.encrypted',
        ].contains(e['type'])) {
      continue;
    }
    final user = e['sender'];
    final content = e['content'];
    if (user is! String || content is! Map) continue;
    final locked = needsRoomKey(e);
    final meta = locked ? null : content['cool.gravitas.river.device.v1'];
    final declared = meta is Map ? meta['id'] : null;
    final id =
        e['river_sender_device'] ?? (locked ? content['device_id'] : declared);
    if (id is! String || id.isEmpty || id.length > 255) continue;
    final raw = meta is Map && declared == id ? meta['name'] : null;
    final name =
        raw is String && raw.trim().isNotEmpty && raw.runes.length <= 64
        ? raw.trim()
        : null;
    if (!locked && e['river_encrypted'] is! bool) continue;
    final encrypted = locked || e['river_encrypted'] == true;
    String clean(String value) => value.replaceAll(
      RegExp(r'[\x00-\x1f\x7f-\x9f\u202a-\u202e\u2066-\u2069]'),
      '',
    );
    (byUser[user] ??= {})[id] =
        '${name == null ? clean(id) : "${clean(name)} (${clean(id)})"} · ${encrypted ? "Encrypted" : "Unencrypted"}';
  }
  return {
    for (final entry in byUser.entries) entry.key: entry.value.values.toList(),
  };
}
