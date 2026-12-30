import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'live_updates.dart';
import 'performance.dart';
import 'native_broker.dart';
import 'connection_health.dart';
import 'matrix_messaging.dart';
import 'device_link.dart';
import 'matrix_conversations.dart';
import 'matrix_timeline.dart';
import 'secure_storage.dart';
import 'store_notifications.dart';
import 'ios_push.dart';
import 'calls.dart';
import 'media.dart' show LinkedImageCache;
import 'attachment_limits.dart';
import 'composer_attachments.dart';
import 'cache_io.dart'
    if (dart.library.js_interop) 'cache_web.dart'
    as media_store;

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:url_launcher/url_launcher.dart';

typedef Json = Map<String, dynamic>;
String transactionId() => base64Url
    .encode(List<int>.generate(24, (_) => Random.secure().nextInt(256)))
    .replaceAll('=', '');

class ApiException implements Exception {
  ApiException(this.status, this.code);
  final int status;
  final String code;
  @override
  String toString() => switch (code) {
    'insufficient_scope' =>
      'Reconnect with Gravitas to approve the new permissions.',
    'forbidden' => 'You no longer have permission for this action.',
    'invalid_membership' =>
      'This request has already changed. Refresh and try again.',
    'transaction_conflict' => 'This action has changed. Please try again.',
    'invalid_member' ||
    'invalid_request' => 'Check the name or person and try again.',
    'too_many_requests' => 'Too many requests. Please try again later.',
    'session_changed' => 'Your account changed. Please try again.',
    _ =>
      status == 401
          ? 'Please sign in again.'
          : 'Unable to connect. Please try again.',
  };
}

class RiverApi extends ChangeNotifier {
  RiverApi({
    http.Client? client,
    bool? live,
    MatrixFactory? matrixFactory,
    MatrixStorage? matrixStorage,
    Future<String> Function(String)? matrixStoreLocation,
    bool? matrixEnabled,
    this.authLaunch,
    this.brokerAuthorize,
  }) : client = client ?? http.Client(),
       liveEnabled = live ?? client == null,
       matrixEnabled = matrixEnabled ?? (live ?? client == null),
       _matrixFactory = matrixFactory,
       _matrixStorage = matrixStorage,
       _matrixStoreLocation = matrixStoreLocation;
  Future<bool> Function(List<String> users)? reviewIdentityChanges;
  final bool liveEnabled;
  final bool matrixEnabled;
  final Future<bool> Function(Uri)? authLaunch;
  final Future<Json?> Function(
    String challenge,
    String state,
    String? username,
  )?
  brokerAuthorize;
  Future<void>? _nativeExchange;
  Future<void>? _booting;
  bool _signingIn = false;
  final MatrixFactory? _matrixFactory;
  final MatrixStorage? _matrixStorage;
  final Future<String> Function(String)? _matrixStoreLocation;
  MatrixMessaging? _matrix;
  MatrixMessaging get matrix => _matrix ??= (MatrixMessaging(
    request: request,
    origin: uri('/').origin,
    factory: _matrixFactory,
    storage: _matrixStorage,
    storeLocation: _matrixStoreLocation,
    launch: authLaunch == null
        ? null
        : (url) async {
            if (!await authLaunch!(url)) {
              throw StateError('Unable to open Matrix sign-in');
            }
          },
    syncEnabled: liveEnabled,
    changed: () {
      if (!_disposed && !_restoringLocal && user != null && active) {
        changes.add(null);
        final oldSelection = selected == null ? null : matrixRoom(selected!);
        final participants = selected == null
            ? null
            : group(selected!)?['participant_key'];
        groups = _matrixGroups(_delegatedGroups);
        if (oldSelection != null) {
          _restoreConversationSelection(oldSelection, participants);
        }
        _pruneDetachedHistory();
        if (oldSelection != null && !_viewingHistory) {
          final replacement = matrix.roomList
              .where((r) => r['room_id'] == oldSelection)
              .firstOrNull?['replacement_room'];
          final target = groups
              .where(
                (g) => g['room_id'] == replacement && g['membership'] == 'join',
              )
              .firstOrNull;
          if (target != null) {
            unawaited(open(target['id'] as String));
            return;
          }
        }
        if (selected != null &&
            !groups.any(
              (g) => g['id'] == selected && g['membership'] == 'join',
            )) {
          _selectionRevision++;
          selected = null;
          _viewingHistory = false;
          _matrixEvents = [];
          _historyCursors.clear();
          _pendingEchoes.clear();
          events = [];
          nextCursor = null;
        }
        unawaited(
          _loadSelected().catchError((Object e) {
            error = _backgroundError(e);
            notifyListeners();
          }),
        );
        notifyListeners();
      }
    },
  )..addListener(notifyListeners));
  final MatrixStorage _fallbackIdentity = const SecureMatrixStorage();
  MatrixStorage get _identity => _matrixStorage ?? _fallbackIdentity;
  bool _restoringLocal = false, _offlineSession = false;
  late final _apiConnection = ConnectionHealth(notifyListeners);
  bool get reconnecting =>
      _apiConnection.retrying || (_matrix?.reconnecting ?? false);
  bool get networkUnavailable =>
      (_offlineSession && _apiConnection.retrying) ||
      _apiConnection.unavailable ||
      (_matrix?.networkUnavailable ?? false);
  bool get readOnly => _offlineSession || (_matrix?.reconnecting ?? false);
  String? get connectionWarning {
    if (_offlineSession && _apiConnection.retrying) {
      return 'Network unavailable';
    }
    final api = _apiConnection.unavailable;
    final messaging = _matrix?.networkUnavailable ?? false;
    if (api && messaging) return 'River and Matrix messaging are reconnecting…';
    if (messaging) return 'Matrix messaging is reconnecting…';
    if (api) return 'River is reconnecting…';
    return null;
  }

  Future<void> retryConnections() async {
    await Future.wait<void>([
      refresh(),
      if (matrixConnected)
        matrix.syncNow().catchError((Object e) {
          if (!matrixNetworkFailure(e)) throw e;
        }),
    ]);
  }

  String? cacheError;
  final _cacheFailures = <String>{};
  int _historyRevision = 0;
  LinkedImageCache? linkedImages;

  void requireNetwork() {
    // Cached startup credentials need fresh authorization before any write.
    // An already validated session may retry a failed operation to probe recovery.
    if (_offlineSession) {
      throw StateError('Network unavailable. Reconnect to make changes.');
    }
  }

  String? _backgroundError(Object error) {
    final transportFailure =
        error is http.ClientException ||
        error is TimeoutException ||
        matrixNetworkFailure(error) ||
        (error is ApiException && [502, 503, 504].contains(error.status));
    return transportFailure ? null : '$error';
  }

  Future<void> _saveLocal(
    String scope,
    Json? value, {
    String? room,
    String? event,
  }) async {
    if (!matrixConnected) return;
    final account = accountKey;
    try {
      await matrix.writeLocal(scope, value, room: room, event: event);
      if (account == accountKey) {
        _cacheFailures.remove('$scope:$room:$event');
        if (_cacheFailures.isEmpty) cacheError = null;
      }
    } catch (_) {
      if (account == accountKey) {
        _cacheFailures.add('$scope:$room:$event');
        cacheError =
            'Changes could not be saved on this device. Check available storage.';
        notifyListeners();
      }
    }
  }

  Future<Json?> draft(String room) =>
      matrixConnected ? matrix.readLocal('draft', room: room) : Future.value();
  Future<void> saveDraft(String room, Json? value) =>
      _saveLocal('draft', value, room: room);

  Future<void> _saveOverview() => _saveLocal('overview', {
    'groups': groups,
    'delegated_groups': _delegatedGroups,
    'recent': recent,
    'selected': selected,
  });

  Future<void> _saveHistory(String id) async {
    final wire = matrixRoom(id);
    if (!matrixConnected || wire == null) return;
    await _saveLocal('history', {
      'events': _matrixEvents,
      'next_cursor': nextCursor,
      'room_cursors': _historyCursors,
    }, room: wire);
  }

  Future<void> _loadHistory(String id) async {
    final wire = matrixRoom(id), account = accountKey;
    final revision = _historyRevision;
    if (!matrixConnected ||
        wire == null ||
        group(id)?['membership'] != 'join' ||
        !matrix.roomList.any(
          (room) => room['room_id'] == wire && room['membership'] == 'join',
        )) {
      return;
    }
    final cached = await matrix.readLocal('history', room: wire);
    if (cached != null &&
        account == accountKey &&
        selected == id &&
        revision == _historyRevision) {
      _mergeEvents((cached['events'] as List).cast<Json>());
      final cursors = cached['room_cursors'] as Json?;
      _historyCursors.addAll({
        for (final room in conversationWires(id))
          if (cursors?.containsKey(room) ?? room == wire)
            room:
                (cursors == null ? cached['next_cursor'] : cursors[room])
                    as String?,
      });
      _setHistoryCursor();
      notifyListeners();
    }
  }

  Future<void> _initializeMediaCache() async {
    if (!liveEnabled || linkedImages != null || user == null) return;
    final account = accountKey;
    final namespace = sha256.convert(
      utf8.encode('${uri('/').origin}:$account'),
    );
    final store = await media_store.createStore('$namespace');
    if (account != accountKey) return;
    linkedImages = LinkedImageCache(store);
  }

  Future<void> _rememberIdentity() async {
    if (matrixEnabled && user != null) {
      final snapshot = jsonEncode({'origin': uri('/').origin, 'profile': user});
      final generation = _generation;
      await _sessionStorage(() async {
        if (generation == _generation && user != null) {
          await _identity.write('river.offline_profile', snapshot);
        }
      });
      await refreshStoreNotifications();
    }
  }

  bool get storeNotificationsSupported => StoreNotifications.supported;
  bool storeNotificationsEnabled = false, notificationStoreInstalled = false;
  bool storeBubblesSupported = false;
  Future<void> openStoreBubbleSettings() async {
    await StoreNotifications.call('bubbleSettings');
  }

  Future<void> refreshStoreNotifications() async {
    if (user == null) return;
    if (IOSPush.supported) {
      if (uri('/').origin == 'https://chat.gravitas.cool') {
        unawaited(IOSPush.bind(token));
      }
      return;
    }
    final account = accountKey;
    final result = await StoreNotifications.bind(user!);
    if (account != accountKey) return;
    storeNotificationsEnabled = result['enabled'] == true;
    notificationStoreInstalled = result['storeInstalled'] == true;
    storeBubblesSupported = result['bubblesSupported'] == true;
    notifyListeners();
  }

  Future<void> enableStoreNotifications(bool enabled) async {
    final account = accountKey;
    final result = await StoreNotifications.call('enable', {
      'enabled': enabled,
    });
    if (account != accountKey) return;
    storeNotificationsEnabled = result['enabled'] == true;
    notificationStoreInstalled = result['storeInstalled'] == true;
    storeBubblesSupported = result['bubblesSupported'] == true;
    notifyListeners();
  }

  int _notificationOpenRevision = 0;

  /// Called only by the authenticated native notification runtime. A cold
  /// background engine restores just the encrypted identity and Matrix device;
  /// it does not refresh the workspace, launch authentication, or start polling.
  Future<Json> notificationPreview(
    Json notification, {
    bool restore = false,
  }) async {
    final generation = _generation;
    if (restore && user == null) {
      final saved = await _identity.read('river.offline_profile');
      if (saved == null || generation != _generation || _disposed) return {};
      final record = jsonDecode(saved) as Json;
      final profile = record['profile'] as Json;
      if (record['origin'] != uri('/').origin ||
          profile['issuer'] != 'https://gravitas.cool' ||
          profile['sub'] != notification['subject'] ||
          profile['user_id'] is! String) {
        return {};
      }
      user = profile;
      _offlineSession = true;
    }
    final account = accountKey;
    if (user?['issuer'] != 'https://gravitas.cool' ||
        notification['subject'] != user?['sub'] ||
        notification['room_id'] is! String ||
        notification['event_id'] is! String) {
      return {};
    }
    if (restore && !matrix.connected && !matrix.connecting) {
      matrix.active = false;
      await matrix.bind(
        user!,
        synchronize: false,
        loadRooms: false,
        resumeLink: false,
      );
    }
    // Foreground boot may still be opening the same saved device.
    for (
      var i = 0;
      i < 100 && matrix.connecting && account == accountKey;
      i++
    ) {
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    if (!matrixConnected ||
        account != accountKey ||
        generation != _generation) {
      return {};
    }
    final preview = await matrix.notificationPreview(
      notification['room_id'] as String,
      notification['event_id'] as String,
    );
    if (_disposed || account != accountKey || generation != _generation) {
      return {};
    }
    return preview;
  }

  Future<void> openStoreNotification(Json notification) async {
    final account = accountKey;
    if (notification['subject'] != user?['sub'] ||
        user?['issuer'] != 'https://gravitas.cool' ||
        notification['room_id'] is! String) {
      return;
    }
    final revision = ++_notificationOpenRevision;
    for (
      var i = 0;
      i < 100 && matrix.connecting && account == accountKey;
      i++
    ) {
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    if (account != accountKey || revision != _notificationOpenRevision) return;
    if (matrixConnected) await matrix.syncNow();
    if (account != accountKey || revision != _notificationOpenRevision) return;
    await refresh();
    if (account != accountKey || revision != _notificationOpenRevision) return;
    final target = conversationForWire(notification['room_id'] as String);
    if (target != null && ['join', 'invite'].contains(target['membership'])) {
      await open(target['id'] as String);
    }
  }

  Future<void> _restoreLocal() async {
    if (!matrixEnabled) return;
    _restoringLocal = true;
    final generation = _generation;
    try {
      final saved = await _identity.read('river.offline_profile');
      if (saved == null || generation != _generation) return;
      final record = jsonDecode(saved) as Json;
      final profile = record['profile'] as Json;
      if (record['origin'] != uri('/').origin ||
          profile['issuer'] is! String ||
          profile['sub'] is! String ||
          profile['user_id'] is! String) {
        return;
      }
      user = profile;
      _offlineSession = true;
      await loadMessagingPreferences();
      await matrix.bind(profile, synchronize: false);
      if (!matrixConnected) {
        user = null;
        return;
      }
      final cached = await matrix.readLocal('overview');
      if (generation != _generation) return;
      _delegatedGroups =
          ((cached?['delegated_groups'] ?? cached?['groups']) as List? ?? [])
              .cast<Json>();
      groups = _matrixGroups(_delegatedGroups);
      recent = ((cached?['recent'] as List?) ?? []).cast<Json>();
      selected = cached?['selected'] as String?;
      if (!groups.any((g) => g['id'] == selected)) selected = null;
      await _initializeMediaCache();
      if (selected != null) await _loadHistory(selected!);
      loading = false;
      notifyListeners();
    } catch (_) {
      // A broken local record must not prevent normal online sign-in.
      if (generation == _generation) {
        cacheError = 'Some saved data could not be opened on this device.';
      }
    } finally {
      if (generation == _generation && user != null && matrixConnected) {
        loading = false;
        notifyListeners();
      }
      _restoringLocal = false;
    }
  }

  bool get matrixConnected => _matrix?.connected ?? false;
  bool get requiresMatrixSetup =>
      user != null &&
      matrixEnabled &&
      (!matrixConnected || matrix.needsDeviceVerification);
  bool get finishingNativeSignIn => !kIsWeb && user == null && token != null;

  DeviceLink? signingInWithCode;
  String? linkError;
  void dismissLinkError() {
    linkError = null;
    notifyListeners();
  }

  Map<String, List<String>> get memberDevices => sendingDevices(events);

  Future<void> finishQrSignIn(DeviceLink link, Json hello) async {
    if (_signingIn || user != null || _disposed) return;
    _signingIn = true;
    signingInWithCode = link;
    linkError = null;
    notifyListeners();
    final generation = _generation;
    try {
      final grant = await link.redeem(hello);
      if (generation != _generation || _disposed || user != null) return;
      if (!kIsWeb) {
        await _sessionStorage(() async {
          if (generation != _generation || _disposed) return;
          await storage.write(
            key: 'river_session',
            value: grant['session'] as String,
          );
          if (generation != _generation || _disposed) return;
          token = grant['session'] as String;
          await storage.delete(key: 'river_native_pending');
        });
      }
      if (generation != _generation || _disposed) return;
      await boot();
      if (generation != _generation ||
          _disposed ||
          user?['user_id'] != hello['user'] ||
          user?['issuer'] != hello['issuer']) {
        throw StateError('Account changed');
      }
      await matrix.connectWithGrant(grant);
      await link.receive(hello);
    } catch (_) {
      await link.close();
      if (!_disposed && generation == _generation) {
        linkError = user == null
            ? 'QR sign-in did not finish. Please try again.'
            : 'Signed in. Device verification did not finish. Try linking again or use your recovery key.';
      }
    } finally {
      _signingIn = false;
      signingInWithCode = null;
      if (!_disposed) notifyListeners();
    }
  }

  Future<void> connectMessaging({
    bool temporary = false,
    String? deviceName,
  }) async {
    final profile = user;
    if (profile == null || !matrixEnabled) return;
    final account = accountKey;
    final generation = _generation;
    await matrix.bind(profile, resumeSaved: !temporary);
    if (account != accountKey || generation != _generation || _disposed) return;
    await matrix.connect(temporary: temporary, deviceName: deviceName);
    if (account == accountKey && generation == _generation && matrixConnected) {
      await refresh();
    }
  }

  bool enterSendsMessages = true;
  String get _enterSendsKey =>
      'river.enter_sends.${sha256.convert(utf8.encode(accountKey ?? ''))}';

  Future<void> loadMessagingPreferences() async {
    final account = accountKey;
    try {
      final value = await _identity.read(_enterSendsKey);
      if (account == accountKey) enterSendsMessages = value != '0';
    } catch (_) {
      // A preference read failure must not prevent sign-in or offline access.
    }
  }

  Future<void> setEnterSendsMessages(bool enabled) async {
    final account = accountKey;
    if (account == null) return;
    await _identity.write(_enterSendsKey, enabled ? '1' : '0');
    if (account == accountKey && !_disposed) {
      enterSendsMessages = enabled;
      notifyListeners();
    }
  }

  Json? group(String id) => groups.where((g) => g['id'] == id).firstOrNull;
  String displayName(String id) {
    final people = <Json>[
      if (user != null) user!,
      ...friends,
      ...otherContacts,
      for (final g in groups) ...(g['members'] as List? ?? []).cast<Json>(),
      for (final g in groups) ...(g['heroes'] as List? ?? []).cast<Json>(),
    ];
    for (final person in people) {
      if (person['user_id'] == id || person['username'] == id) {
        final name =
            person['display_name'] ??
            person['displayname'] ??
            person['name'] ??
            person['username'];
        if (name is String && name.isNotEmpty && !name.startsWith('@')) {
          return name;
        }
      }
    }
    final local = id.startsWith('@') ? id.substring(1).split(':').first : id;
    return local.replaceAll(RegExp(r'[._]'), ' ');
  }

  String? personAvatar(String id, {String? room}) {
    final people = <Json>[
      if (room != null)
        ...(group(room)?['members'] as List? ?? []).cast<Json>(),
      if (user != null) user!,
      ...friends,
      ...otherContacts,
      for (final g in groups) ...(g['members'] as List? ?? []).cast<Json>(),
      for (final g in groups) ...(g['heroes'] as List? ?? []).cast<Json>(),
    ];
    for (final person in people) {
      if (person['user_id'] == id || person['username'] == id) {
        final avatar = person['avatar_url'];
        if (avatar is String && avatar.startsWith('mxc://')) return avatar;
      }
    }
    return null;
  }

  String get _favouritesKey =>
      'river.favourites.${sha256.convert(utf8.encode(accountKey ?? ''))}';

  Future<Set<String>> favouritePeople() async {
    final value = await _identity.read(_favouritesKey);
    return value == null
        ? <String>{}
        : (jsonDecode(value) as List).cast<String>().toSet();
  }

  Future<void> saveFavouritePeople(Set<String> people) =>
      _identity.write(_favouritesKey, jsonEncode(people.toList()..sort()));

  String? matrixRoom(String id) => group(id)?['room_id'] as String?;
  bool encrypted(String id) => group(id)?['encrypted'] == true;

  List<String> conversationWires(String id) {
    final room = group(id);
    return (room?['history_rooms'] as List?)?.cast<String>() ??
        [if (room?['room_id'] case final String wire) wire];
  }

  Json? conversationForWire(String wire) => groups
      .where(
        (g) =>
            g['room_id'] == wire ||
            (g['history_rooms'] as List?)?.contains(wire) == true,
      )
      .firstOrNull;

  void _restoreConversationSelection(String wire, Object? participants) {
    final sameParticipants = participants == null
        ? null
        : groups.where((g) => g['participant_key'] == participants).firstOrNull;
    selected =
        (sameParticipants ?? conversationForWire(wire))?['id'] as String? ??
        selected;
  }

  String? _secureWire(String id) {
    final room = group(id);
    if (room?['matrix_only'] == true && room?['secure_room'] is String) {
      return room!['secure_room'] as String;
    }
    return room?['encrypted'] == true && room?['is_fallback_room'] != true
        ? (room?['room_id'] as String?)
        : null;
  }

  bool canSendUnencrypted(String id) {
    if (!matrixConnected) return false;
    final secure = _secureWire(id);
    return ['dm', 'group'].contains(group(id)?['kind']) &&
        matrix.roomList.any(
          (r) => r['room_id'] == secure && r['can_use_fallback'] == true,
        );
  }

  final _encryptedOverrides = <String>{};

  bool sendingUnencrypted(String id) =>
      _unencryptedRoutes.containsKey(id) ||
      (canSendUnencrypted(id) &&
          matrix.verificationDeferred &&
          !_encryptedOverrides.contains(id));

  // Opening a conversation (including via Forward) must never create a room
  // or invite someone. Resolve a deferred choice only on an explicit send.
  Future<void> prepareSendMode(String id) async {
    if (sendingUnencrypted(id) && !_unencryptedRoutes.containsKey(id)) {
      await chooseUnencrypted(id);
    }
  }

  String? composerWire(String id) =>
      _unencryptedRoutes[id] ?? _secureWire(id) ?? matrixRoom(id);

  String? messageWire(String id) {
    final fallback = _unencryptedRoutes[id];
    if (fallback != null &&
        (group(id)?['fallback_rooms'] as List?)?.contains(fallback) != true) {
      throw StateError(
        'The unencrypted route changed. Choose a send mode again.',
      );
    }
    return composerWire(id);
  }

  bool wireEncrypted(String? wire) =>
      matrix.roomList
          .where((r) => r['room_id'] == wire)
          .firstOrNull?['encrypted'] ==
      true;

  bool isUnencryptedChat(String id, String? wire) =>
      matrixConnected &&
      ['dm', 'group'].contains(group(id)?['kind']) &&
      matrix.roomList.any(
        (r) => r['room_id'] == wire && r['encrypted'] == false,
      );

  Future<void> chooseUnencrypted(String id) async {
    requireNetwork();
    final secure = _secureWire(id);
    if (secure == null || !canSendUnencrypted(id)) {
      throw StateError(
        'Unencrypted sending is unavailable in this conversation.',
      );
    }
    final wire = await _openUnencryptedRoute(secure);
    _encryptedOverrides.remove(id);
    _unencryptedRoutes[id] = wire;
    notifyListeners();
    await _saveOverview();
  }

  Future<String> _openUnencryptedRoute(String secure) async {
    final generation = _generation;
    final result = await matrix.transport.action({
      'action': 'unencrypted_fallback',
      'room': secure,
    });
    if (generation != _generation) throw ApiException(409, 'session_changed');
    final wire = result['room_id'] as String;
    await matrix.ensureJoinedRoom(wire, fallbackFor: secure);
    if (generation != _generation) throw ApiException(409, 'session_changed');
    groups = _matrixGroups(_delegatedGroups);
    notifyListeners();
    return wire;
  }

  void chooseEncrypted(String id) {
    _encryptedOverrides.add(id);
    _unencryptedRoutes.remove(id);
    notifyListeners();
  }

  String? _eventWire(String id, String? wire) {
    if (wire == null || !matrixConnected) return matrixRoom(id);
    if (!conversationWires(id).contains(wire)) {
      throw StateError(
        'This message’s room is unavailable in the conversation.',
      );
    }
    return wire;
  }

  void requireSpace(String id) {
    if (group(id)?['kind'] != 'space') {
      throw StateError('Posts and discussions belong to a space.');
    }
  }

  List<Json> _matrixGroups(List<Json> delegated, {String? preferredWire}) {
    if (!matrixConnected) return delegated;
    final byWire = <String, Json>{
      for (final g in delegated)
        if (g['room_id'] is String)
          g['room_id'] as String: {...g}
            ..remove('history_rooms')
            ..remove('secure_room')
            ..remove('fallback_rooms'),
    };
    for (final room in matrix.roomList) {
      final wire = room['room_id'] as String;
      final old = byWire[wire];
      if (!['join', 'invite', 'knock'].contains(room['membership'])) {
        byWire.remove(wire);
        continue;
      }
      final profiles = (room['heroes'] as List? ?? []).cast<Json>();
      final members = (old?['members'] as List? ?? []).cast<Json>().map((
        member,
      ) {
        final profile = profiles
            .where((p) => p['user_id'] == member['user_id'])
            .firstOrNull;
        return <String, dynamic>{
          ...member,
          if (profile != null) 'avatar_url': profile['avatar_url'],
        };
      }).toList();
      byWire[wire] = {
        if (old != null) ...old,
        'id': old?['id'] ?? wire,
        'room_id': wire,
        'name': room['replacement_room'] is String
            ? 'History: ${room['name']}'
            : room['name'],
        'description': room['description'] ?? old?['description'] ?? '',
        'avatar_url': room['avatar_url'],
        'heroes': profiles,
        'channel_kind': room['channel_kind'] ?? old?['channel_kind'],
        'membership': room['membership'],
        'kind': old?['kind'] ?? room['kind'],
        'members': members,
        'owner_id': room['can_manage'] == true ? (user?['sub']) : null,
        'owner': room['can_manage'] == true,
        'can_manage': room['can_manage'],
        'can_encrypt': room['can_encrypt'],
        'encrypted': room['encrypted'],
        'direct_peer': room['direct_peer'],
        'conversation_participants': room['conversation_participants'],
        'fallback_for': room['fallback_for'],
        'is_fallback_room': room['is_fallback_room'],
        'can_use_fallback': room['can_use_fallback'],
        'replacement_room': room['replacement_room'],
        'upgrade_pending': room['upgrade_pending'],
        'unread_count': room['unread_count'],
        'matrix_only': old == null || old['matrix_only'] == true,
        'matrix_parents': room['parents'] ?? [],
      };
    }
    for (final room in byWire.values) {
      final parents = room['matrix_parents'] as List? ?? [];
      final parentId = parents
          .where((p) => byWire[p]?['kind'] == 'space')
          .firstOrNull;
      if (parentId != null && room['kind'] != 'space') {
        final parent = byWire[parentId]!;
        room['parent_id'] = parent['id'];
        room['kind'] = 'channel';
        room['channel_kind'] ??= 'text';
      }
    }
    return combineMatrixConversations(
      byWire,
      matrix.userId,
      preferredWire:
          preferredWire ?? (selected == null ? null : matrixRoom(selected!)),
    );
  }

  LiveUpdates? _live;
  final changes = StreamController<void>.broadcast();
  Set<String> online = {};
  RiverCalls? _calls;
  RiverCalls get calls => _calls ??= RiverCalls(this);
  List<Json> activeCalls = [];
  final http.Client client;
  final storage = riverSecureStorage;
  String defaultDomain = const String.fromEnvironment(
    'GRAVITAS_IDENTITY_DOMAIN',
    defaultValue: 'gravitas.cool',
  );
  String? token;
  Json? user;
  String? get accountKey =>
      user == null ? null : "${user?['issuer']}|${user?['sub']}";
  List<Json> _matrixEvents = [];
  List<Json> _delegatedGroups = [];
  final _historyCursors = <String, String?>{};
  final _unencryptedRoutes = <String, String>{};
  final _pendingSendWires = <String, String>{};
  final _conversationSetup = <String, Future<void>>{};
  final _pendingEchoes = <String>{};
  List<Json> groups = [],
      events = [],
      recent = [],
      friends = [],
      otherContacts = [],
      requests = [],
      blocked = [],
      catchUp = [],
      threads = [];
  String? friendsError, nextCursor;
  int? friendsStatus;
  bool loadingOlder = false;
  int _generation = 0;
  int _credentialRevision = 0;
  Future<void>? _renewing;
  Future<void> _sessionStorageQueue = Future.value();
  bool _disposed = false;
  final _transactions = <String, String>{};
  final _read = <String, String>{};

  Iterable<Json> get spaces => groups.where(
    (g) =>
        g['kind'] != 'dm' &&
        g['kind'] != 'group' &&
        g['kind'] != 'channel' &&
        g['kind'] != 'post_comments' &&
        g['kind'] != 'call_chat',
  );
  Iterable<Json> channels(String parent) =>
      groups.where((g) => g['parent_id'] == parent);
  int get incomingRequests =>
      requests.where((r) => r['direction'] == 'incoming').length;
  void _clear() {
    unawaited(StoreNotifications.clear());
    storeNotificationsEnabled = false;
    enterSendsMessages = true;
    _apiConnection.reset();
    if (_matrix != null) unawaited(_matrix!.disconnect());
    _live?.close();
    _live = null;
    unawaited(_calls?.leave());
    activeCalls = [];
    linkedImages = null;
    online = {};
    groups = [];
    _delegatedGroups = [];
    _matrixEvents = [];
    _historyCursors.clear();
    _unencryptedRoutes.clear();
    _encryptedOverrides.clear();
    _pendingSendWires.clear();
    _conversationSetup.clear();
    _pendingEchoes.clear();
    events = [];
    recent = [];
    catchUp = [];
    threads = [];
    friends = [];
    otherContacts = [];
    requests = [];
    blocked = [];
    selected = null;
    nextCursor = null;
    friendsError = null;
    friendsStatus = null;
    _transactions.clear();
    _read.clear();
    _cacheFailures.clear();
    cacheError = null;
  }

  void _expired() {
    unawaited(_sessionStorage(() => _identity.delete('river.offline_profile')));
    _offlineSession = false;
    _generation++;
    _credentialRevision++;
    user = null;
    token = null;
    _clear();
    if (!kIsWeb) {
      unawaited(_sessionStorage(() => storage.delete(key: 'river_session')));
    }
    notifyListeners();
  }

  String? selected, error, pairingLabel;
  bool loading = true, busy = false, _active = true, again = false;
  Completer<void>? _queuedRefresh;
  bool get active => _active;
  set active(bool value) {
    final transition = _active != value;
    if (transition) _apiConnection.reset();
    _active = value;
    _matrix?.active = value;
    if (!value) {
      _live?.close();
      _live = null;
    } else if (user != null) {
      startLive();
      unawaited(refresh());
    }
    if (transition) notifyListeners();
  }

  void startLive() {
    if (!liveEnabled || !active || _live != null || user == null) return;
    _live = LiveUpdates(
      url: uri('/api/live'),
      prepare: () async {
        await request('/api/session');
      },
      headers: () => {
        if (!kIsWeb && token != null) 'Authorization': 'Bearer $token',
      },
      changed: () {
        if (active && user != null) {
          changes.add(null);
          unawaited(refresh());
        }
      },
      revoked: _expired,
    );
    unawaited(_live!.connect());
  }

  Timer? timer;
  static const endpoint = String.fromEnvironment(
    'RIVER_URL',
    defaultValue: 'https://chat.gravitas.cool',
  );
  Uri uri(String path) =>
      kIsWeb ? Uri.base.resolve(path) : Uri.parse('$endpoint$path');
  Future<Json> request(String path, {String method = 'GET', Json? body}) async {
    if (method != 'GET' &&
        path.startsWith('/api/') &&
        !path.startsWith('/api/native/') &&
        path != '/api/session/refresh') {
      requireNetwork();
    }
    final generation = _generation;
    final revision = _credentialRevision;
    var response = await _send(path, method: method, body: body);
    if (response.statusCode == 401 &&
        path.startsWith('/api/') &&
        !path.startsWith('/api/native/') &&
        path != '/api/session/refresh') {
      if (revision == _credentialRevision) await _renewSession();
      if (generation != _generation) throw ApiException(409, 'session_changed');
      response = await _send(path, method: method, body: body);
    }
    if (response.statusCode == 401 ||
        (path == '/api/session' && response.statusCode == 403)) {
      _expired();
    }
    return _responseData(response);
  }

  Future<void> _sessionStorage(Future<void> Function() operation) {
    final result = _sessionStorageQueue.then((_) => operation());
    _sessionStorageQueue = result.then<void>(
      (_) {},
      onError: (Object _, StackTrace _) {},
    );
    return result;
  }

  Future<void> _renewSession() async {
    if (_renewing != null) return _renewing!;
    final pending = _performRenewal();
    _renewing = pending;
    try {
      await pending;
    } finally {
      if (identical(_renewing, pending)) _renewing = null;
    }
  }

  Future<void> _performRenewal() async {
    final generation = _generation;
    final response = await _send('/api/session/refresh', method: 'POST');
    if (response.statusCode == 401) _expired();
    final data = _responseData(response);
    if (!kIsWeb) {
      final renewed = data['session'];
      if (renewed is! String || renewed.isEmpty) {
        throw ApiException(502, 'invalid_response');
      }
      await _sessionStorage(() async {
        if (generation != _generation) {
          throw ApiException(409, 'session_changed');
        }
        await storage.write(key: 'river_session', value: renewed);
        if (generation != _generation) {
          throw ApiException(409, 'session_changed');
        }
        token = renewed;
      });
    }
    if (generation != _generation) throw ApiException(409, 'session_changed');
    _credentialRevision++;
    if (user != null) await refreshStoreNotifications();
  }

  Json _responseData(http.Response response) {
    Json data;
    try {
      data = jsonDecode(response.body) as Json;
    } catch (_) {
      throw ApiException(502, 'invalid_response');
    }
    if (response.statusCode >= 400) {
      throw ApiException(
        response.statusCode,
        data['error'] as String? ?? 'unavailable',
      );
    }
    return data;
  }

  Future<http.Response> _send(
    String path, {
    String method = 'GET',
    Json? body,
  }) => RiverPerformance.measure(
    'http.$method.${Uri.parse(path).pathSegments.elementAtOrNull(1) ?? "root"}',
    () => _sendUnprofiled(path, method: method, body: body),
  );

  Future<http.Response> _sendUnprofiled(
    String path, {
    String method = 'GET',
    Json? body,
  }) async {
    final generation = _generation;
    final account = accountKey;
    final observation = _apiConnection.begin();
    final r = http.Request(method, uri(path));
    r.headers.addAll({
      'Content-Type': 'application/json',
      'X-Gravitas-CSRF': '1',
      if (!kIsWeb && token != null) 'Authorization': 'Bearer $token',
    });
    if (body != null) r.body = jsonEncode(body);
    late http.Response response;
    try {
      response = await client
          .send(r)
          .then(http.Response.fromStream)
          .timeout(const Duration(seconds: 20));
      if (generation == _generation && account == accountKey) {
        final unavailable = [502, 503, 504].contains(response.statusCode);
        if (unavailable) {
          _apiConnection.failed(observation);
        } else {
          _apiConnection.succeeded(observation);
        }
      }
    } on Object catch (e) {
      if ((e is http.ClientException || e is TimeoutException) &&
          generation == _generation &&
          account == accountKey) {
        _apiConnection.failed(observation);
      }
      rethrow;
    }
    if (generation != _generation || account != accountKey) {
      throw ApiException(409, 'session_changed');
    }
    return response;
  }

  Future<void> _loadLoginConfig() async {
    try {
      final config = await request('/auth/gravitas/config');
      if (config['defaultDomain'] is String) {
        defaultDomain = config['defaultDomain'] as String;
      }
    } catch (_) {}
  }

  Future<void> boot() => _booting ??= RiverPerformance.measure(
    'app.boot',
    _boot,
  ).whenComplete(() => _booting = null);

  Future<void> _boot() async {
    if (user == null) {
      loading = true;
      notifyListeners();
    }
    if (signingInWithCode == null) await _restoreLocal();
    if (!kIsWeb) {
      token = await storage.read(key: 'river_session');
      final pending = await storage.read(key: 'river_native_pending');
      if (pending != null) {
        try {
          await _exchangeNative(
            (jsonDecode(pending) as Map).cast<String, dynamic>(),
          );
        } catch (e) {
          error = '$e';
        }
      }
    }
    unawaited(_loadLoginConfig());
    try {
      final data = await request('/api/session');
      final next = data['user'] as Json;
      if (accountKey != "${next['issuer']}|${next['sub']}") _clear();
      user = next;
      _offlineSession = false;
      error = null;
      await loadMessagingPreferences();
      await _rememberIdentity();
      if (matrixEnabled) {
        final binding = matrix
            .bind(next, resumeLink: signingInWithCode == null)
            .then((_) {
              if (accountKey == "${next['issuer']}|${next['sub']}") {
                matrix.active = active;
              }
            });
        if (signingInWithCode != null) {
          await binding;
        } else {
          unawaited(binding);
        }
      }
      await _initializeMediaCache();
      await refresh();
    } catch (e) {
      error = _backgroundError(e);
    }
    loading = false;
    notifyListeners();
    startLive();
    if (liveEnabled) {
      timer ??= Timer.periodic(const Duration(seconds: 10), (_) {
        if (!_disposed && active && user != null && !busy && reconnecting) {
          unawaited(refresh());
        }
      });
    }
  }

  Future<void> refresh() async {
    if (busy) {
      again = true;
      // A mutation can finish while an older read is still in flight. Its
      // caller must wait for the queued fresh read, rather than use old state.
      return (_queuedRefresh ??= Completer<void>()).future;
    }
    busy = true;
    final account = accountKey;
    try {
      if (_offlineSession) {
        final session = await request('/api/session');
        if (account != accountKey) return;
        final profile = session['user'] as Json;
        if (account != "${profile['issuer']}|${profile['sub']}") {
          _clear();
          user = profile;
          await loadMessagingPreferences();
          await matrix.bind(profile);
          await _initializeMediaCache();
        }
        _offlineSession = false;
        await _rememberIdentity();
        if (matrixEnabled) matrix.active = active;
      }
      final result = await request('/api/overview');
      if (account != accountKey) return;
      final selectedWire = selected == null ? null : matrixRoom(selected!);
      final participants = selected == null
          ? null
          : group(selected!)?['participant_key'];
      _delegatedGroups = (result['groups'] as List).cast<Json>();
      groups = _matrixGroups(_delegatedGroups);
      // A native Matrix room may subsequently acquire its delegated River ID.
      // Keep the open conversation when that metadata arrives.
      if (selectedWire != null) {
        _restoreConversationSelection(selectedWire, participants);
      }
      await _saveOverview();
      _pruneDetachedHistory();
      recent = (result['recent'] as List).cast<Json>();
      if (selected != null && !groups.any((g) => g['id'] == selected)) {
        selected = null;
        _viewingHistory = false;
        _selectionRevision++;
        _matrixEvents = [];
        _historyCursors.clear();
        events = [];
        nextCursor = null;
      }
      // Make the account shell usable as soon as its room list is available.
      loading = false;
      notifyListeners();
      await Future.wait<void>([
        _loadSelected(),
        (() async {
          try {
            final social = await request('/api/friends');
            if (account != accountKey) return;
            friends = (social['friends'] as List).cast<Json>();
            otherContacts = ((social['other_contacts'] as List?) ?? [])
                .cast<Json>();
            requests = (social['requests'] as List).cast<Json>();
            blocked = (social['blocked'] as List).cast<Json>();
            friendsError = null;
            friendsStatus = null;
          } on ApiException catch (e) {
            if (account != accountKey) return;
            friendsError = '$e';
            friendsStatus = e.status;
            if (e.status == 403) {
              friends = [];
              otherContacts = [];
              requests = [];
              blocked = [];
            }
          }
        })(),
        if (liveEnabled) ...[
          (() async {
            final home = await request('/api/home');
            if (account != accountKey) return;
            catchUp = ((home['catch_up'] as List?) ?? []).cast<Json>();
            threads = ((home['threads'] as List?) ?? []).cast<Json>();
            final entries = ((home['recent_entries'] as List?) ?? [])
                .cast<Json>();
            final entryIds = entries.map((e) => e['event_id']).toSet();
            recent = [
              ...entries,
              ...recent.where((e) => !entryIds.contains(e['event_id'])),
            ];
          })(),
          (() async {
            try {
              final result = await request('/api/calls');
              if (account != accountKey) return;
              activeCalls = (result['calls'] as List).cast<Json>();
            } on ApiException {
              if (account == accountKey) activeCalls = [];
            }
          })(),
          (() async {
            try {
              final presence = await request('/api/presence');
              if (account != accountKey) return;
              online = ((presence['online'] as List?) ?? [])
                  .cast<String>()
                  .toSet();
            } on ApiException catch (e) {
              if (account == accountKey && e.status == 403) online = {};
            }
          })(),
        ],
      ]);
      if (account != accountKey) return;
      await _saveOverview();
      error = null;
    } catch (e) {
      error = _backgroundError(e);
    } finally {
      final queued = _queuedRefresh;
      _queuedRefresh = null;
      busy = false;
      if (again && user != null) {
        again = false;
        // Start before notifying listeners so another request cannot overtake
        // this queued pass. Each waiter finishes after its pass, even if more
        // invalidations arrive while that pass runs.
        unawaited(refresh().whenComplete(() => queued?.complete()));
      } else {
        again = false;
        queued?.complete();
      }
      notifyListeners();
    }
  }

  int _selectionRevision = 0;
  int? _loadingOpenHistory;
  bool get loadingOpenHistory =>
      selected != null && _loadingOpenHistory == _selectionRevision;
  bool _viewingHistory = false;

  Future<Json> _historyPage(String wire, String? cursor) async {
    final page = await matrix.readNetwork((t) => t.history(wire, cursor));
    return {
      ...page,
      'events': [
        for (final event in (page['events'] as List).cast<Json>())
          {...event, 'room_id': wire},
      ],
    };
  }

  Future<Map<String, Json>> _historyPages(Map<String, String?> cursors) async {
    Object? failure;
    StackTrace? trace;
    final pages = <String, Json>{};
    await Future.wait([
      for (final entry in cursors.entries)
        (() async {
          try {
            pages[entry.key] = await _historyPage(entry.key, entry.value);
          } catch (e, stack) {
            failure ??= e;
            trace ??= stack;
          }
        })(),
    ]);
    if (pages.isEmpty && failure != null) {
      Error.throwWithStackTrace(failure!, trace!);
    }
    return pages;
  }

  void _setHistoryCursor() {
    nextCursor = _historyCursors.values.whereType<String>().firstOrNull;
  }

  void _pruneDetachedHistory() {
    final id = selected;
    if (!matrixConnected || id == null) return;
    final rooms = conversationWires(id);
    if (rooms.isEmpty) return;
    if (_matrixEvents.any(
      (event) => event['room_id'] != null && !rooms.contains(event['room_id']),
    )) {
      _mergeEvents([]);
      _historyCursors.removeWhere((room, _) => !rooms.contains(room));
      _setHistoryCursor();
    }
  }

  int? _requestGeneration;
  bool get requestingMessages => _requestGeneration == _generation;

  Future<({int sent, int pending, int unavailable})> requestMissingMessages(
    String id,
    Iterable<Json> source,
  ) async {
    requireNetwork();
    if (requestingMessages ||
        !matrixConnected ||
        matrix.deviceVerified != true) {
      throw StateError(
        'Verify this device before requesting encrypted copies.',
      );
    }
    final generation = _generation, engine = matrix.transport;
    final rooms = conversationWires(id).where(wireEncrypted).toSet();
    final missing = <(String, String)>{
      for (final e in source.where(needsRoomKey))
        if (e['room_id'] case final String room when rooms.contains(room))
          if (e['event_id'] case final String event) (room, event),
    }.toList().reversed.toList();
    void guard() {
      if (_disposed ||
          generation != _generation ||
          !matrixConnected ||
          engine != matrix.transport ||
          !conversationWires(id).toSet().containsAll(rooms)) {
        throw ApiException(409, 'session_changed');
      }
    }

    _requestGeneration = generation;
    notifyListeners();
    var sent = 0, pending = 0;
    try {
      for (var start = 0; start < missing.length; start += 20) {
        guard();
        final result = await engine.action({
          'action': 'request_messages',
          'events': [
            for (final (room, event) in missing.skip(start).take(20))
              {'room': room, 'event': event},
          ],
        });
        guard();
        sent += result['sent'] as int? ?? 0;
        pending += result['pending'] as int? ?? 0;
      }
      return (
        sent: sent,
        pending: pending,
        unavailable: missing.length - sent - pending,
      );
    } finally {
      if (_requestGeneration == generation) {
        _requestGeneration = null;
        if (!_disposed) notifyListeners();
      }
    }
  }

  int _retryOffset = 0;
  bool _retryingKeys = false;

  Future<void> _retryOlderKeys(
    String id,
    int revision,
    Set<Object?> latest,
  ) async {
    if (_retryingKeys || !matrixConnected) {
      return;
    }
    final locked = events
        .where((e) => needsRoomKey(e) && !latest.contains(e['event_id']))
        .toList();
    if (locked.isEmpty) return;
    final batch = locked.skip(_retryOffset % locked.length).take(50).toList();
    _retryOffset = (_retryOffset + batch.length) % locked.length;
    final engine = matrix.transport;
    _retryingKeys = true;
    try {
      final page = await engine.action({
        'action': 'retry_decryption',
        'events': batch,
      });
      if (selected != id ||
          revision != _selectionRevision ||
          !matrixConnected ||
          engine != matrix.transport) {
        return;
      }
      final restored = (page['events'] as List?)?.cast<Json>() ?? [];
      final missing = events
          .where(needsRoomKey)
          .map((e) => e['event_id'])
          .toSet();
      final updates = restored
          .where((e) => missing.contains(e['event_id']))
          .toList();
      if (updates.isNotEmpty) {
        _mergeEvents(updates);
        notifyListeners();
        await _saveHistory(id);
      }
    } catch (_) {
      // Leave the original ciphertext in place for the next sync.
    } finally {
      _retryingKeys = false;
    }
  }

  Future<void> _loadSelected({bool roster = false}) async {
    final account = accountKey;
    final selectedId = selected;
    final selectionRevision = _selectionRevision;
    if (selectedId != null &&
        groups.any((g) => g['id'] == selectedId && g['membership'] == 'join')) {
      final wire = matrixRoom(selectedId);
      if (matrixConnected && wire != null) {
        final rooms = conversationWires(selectedId);
        await matrix.ensureJoinedRoom(wire);
        final pages = await _historyPages({
          for (final room in rooms) room: null,
        });
        if (account == accountKey &&
            selectedId == selected &&
            selectionRevision == _selectionRevision &&
            listEquals(rooms, conversationWires(selectedId))) {
          final known = _matrixEvents.map((e) => e['event_id']).toSet();
          final latest = <Json>[];
          _historyCursors.removeWhere((room, _) => !rooms.contains(room));
          for (final room in rooms) {
            final result = pages[room];
            if (result == null) continue;
            final page = (result['events'] as List).cast<Json>();
            if (!_historyCursors.containsKey(room) ||
                (page.isNotEmpty &&
                    !page.any((e) => known.contains(e['event_id'])))) {
              _historyCursors[room] = result['next_cursor'] as String?;
            }
            latest.addAll(page);
          }
          _mergeEvents(latest);
          _setHistoryCursor();
          notifyListeners();
          await _saveHistory(selectedId);
          if (selectedId == selected &&
              selectionRevision == _selectionRevision) {
            unawaited(
              _retryOlderKeys(
                selectedId,
                selectionRevision,
                latest.map((e) => e['event_id']).toSet(),
              ),
            );
          }
          if (roster) {
            unawaited(
              _loadRoster(selectedId, wire, account, selectionRevision),
            );
          }
        }
        return;
      }
      final data = await request('/api/groups/$selectedId/events');
      if (account == accountKey &&
          selectedId == selected &&
          selectionRevision == _selectionRevision) {
        final latest = (data['events'] as List).cast<Json>();
        final initial = events.isEmpty;
        final known = events.map((e) => e['event_id']).toSet();
        final overlap = latest.any((e) => known.contains(e['event_id']));
        _mergeEvents(latest);
        if (initial || (!overlap && latest.isNotEmpty)) {
          nextCursor = data['next_cursor'] as String?;
        }
      }
      notifyListeners();
      if (account == accountKey &&
          selectedId == selected &&
          selectionRevision == _selectionRevision) {
        await _saveHistory(selectedId);
      }
    }
  }

  Future<void> _loadRoster(
    String id,
    String wire,
    String? account,
    int revision,
  ) async {
    try {
      final data = await matrix.transport.members(wire);
      if (account == accountKey &&
          selected == id &&
          revision == _selectionRevision) {
        group(id)?['members'] = data['members'];
        notifyListeners();
      }
    } catch (_) {
      // Timeline availability is independent of optional roster enrichment.
    }
  }

  Future<void> open(String? id) =>
      RiverPerformance.measure('conversation.open', () => _open(id));

  Future<void> _open(
    String? id, {
    bool immediate = false,
    Future<void>? setup,
  }) async {
    final revision = ++_selectionRevision;
    _historyRevision++;
    selected = id;
    _viewingHistory = id != null && group(id)?['replacement_room'] is String;
    _matrixEvents = [];
    _historyCursors.clear();
    _pendingEchoes.clear();
    events = [];
    nextCursor = null;
    final account = accountKey;
    if (immediate) {
      _loadingOpenHistory = revision;
      notifyListeners();
    }
    final load = _loadOpenedConversation(id, account, revision, setup);
    if (immediate) {
      unawaited(
        load.whenComplete(() {
          if (_loadingOpenHistory != revision) return;
          _loadingOpenHistory = null;
          if (_selectionRevision == revision) notifyListeners();
        }),
      );
    } else {
      await load;
    }
  }

  Future<void> _loadOpenedConversation(
    String? id,
    String? account,
    int revision,
    Future<void>? setup,
  ) async {
    bool current() =>
        !_disposed &&
        account == accountKey &&
        id == selected &&
        revision == _selectionRevision;
    try {
      if (id != null) await _loadHistory(id);
      if (current()) await _saveOverview();
    } catch (_) {
      if (current()) {
        cacheError = 'Some saved messages could not be opened on this device.';
      }
    }
    if (!current()) return;
    notifyListeners();
    try {
      if (setup != null) await setup;
      if (!current()) return;
      // Unknown group IDs need their delegated metadata before reading.
      if (id != null && group(id) == null) await refresh();
      if (!current()) return;
      await _loadSelected(roster: true);
      if (current()) error = null;
    } catch (e) {
      if (current()) error = _backgroundError(e);
    }
    if (current()) notifyListeners();
  }

  Future<void> login({
    String? next,
    String? username,
    bool register = false,
  }) async {
    if (_signingIn) return;
    _signingIn = true;
    try {
      await _login(next: next, username: username, register: register);
    } finally {
      _signingIn = false;
    }
  }

  bool get grantAccessRequired =>
      kIsWeb &&
      const {
        'consent_required',
        'access_denied',
      }.contains(Uri.base.queryParameters['gravitas']);

  bool get accessDenied =>
      kIsWeb && Uri.base.queryParameters['gravitas'] == 'access_denied';

  Future<void> _login({
    String? next,
    String? username,
    required bool register,
  }) async {
    if (!register) username ??= user?['user_id'] as String?;
    if (kIsWeb) {
      await launchUrl(
        uri(
          Uri(
            path: register ? '/auth/gravitas/register' : '/auth/gravitas/start',
            queryParameters: {
              if (next != null) 'next': next,
              if (username != null) 'username': username,
            },
          ).toString(),
        ),
        webOnlyWindowName: '_self',
      );
      return;
    }
    final verifier = transactionId() + transactionId();
    final proof = verifier.substring(0, 43);
    final challenge = base64Url
        .encode(sha256.convert(utf8.encode(proof)).bytes)
        .replaceAll('=', '');
    final generation = _generation;
    if (!register) {
      final broker =
          await (brokerAuthorize ??
              ((challenge, state, username) => authorizeNativeBroker(
                challenge,
                state,
                username,
                appOrigin: uri('/').origin,
              )))(
            challenge,
            transactionId() + transactionId().substring(0, 11),
            username,
          );
      if (generation != _generation || _disposed) {
        throw ApiException(409, 'session_changed');
      }
      if (broker != null) {
        Json? authorized;
        final response = await _send(
          '/api/native/broker',
          method: 'POST',
          body: {
            'code': broker['code'],
            'code_verifier': proof,
            'sub': broker['sub'],
            'session_id': broker['session_id'],
            if (username != null) 'username': username,
          },
        );
        // Older relays may return plain-text 404s or require a session for an
        // unknown API route. Neither response invalidates the current account.
        if (![400, 401, 403, 404, 405].contains(response.statusCode)) {
          authorized = _responseData(response);
        }
        if (authorized != null) {
          final session = authorized['session'];
          if (session is! String || session.isEmpty) {
            throw ApiException(502, 'invalid_response');
          }
          await _sessionStorage(() async {
            if (generation != _generation || _disposed) {
              throw ApiException(409, 'session_changed');
            }
            await storage.write(key: 'river_session', value: session);
            if (generation != _generation || _disposed) {
              throw ApiException(409, 'session_changed');
            }
            token = session;
            await storage.delete(key: 'river_native_pending');
          });
          await boot();
          return;
        }
      }
    }
    if (generation != _generation || _disposed) {
      throw ApiException(409, 'session_changed');
    }
    final pair = await request(
      '/api/native/new',
      method: 'POST',
      body: {
        'challenge': challenge,
        if (username != null) 'username': username,
        if (register) 'register': true,
      },
    );
    pairingLabel = pair['label'] as String;
    notifyListeners();
    final pending = <String, dynamic>{
      'id': pair['id'],
      'verifier': proof,
      'label': pair['label'],
      'expires_at': DateTime.now()
          .add(const Duration(minutes: 5))
          .millisecondsSinceEpoch,
    };
    await _sessionStorage(
      () => storage.write(
        key: 'river_native_pending',
        value: jsonEncode(pending),
      ),
    );
    try {
      final url = Uri.parse(pair['url'] as String);
      final opened =
          await (authLaunch?.call(url) ??
              launchUrl(url, mode: LaunchMode.externalApplication));
      if (!opened) {
        await _sessionStorage(
          () => storage.delete(key: 'river_native_pending'),
        );
        throw StateError('Unable to open sign-in. Please try again.');
      }
      await _exchangeNative(pending);
      await boot();
    } finally {
      pairingLabel = null;
      notifyListeners();
    }
  }

  Future<void> _exchangeNative(Json pending) {
    return _nativeExchange ??= _pollNative(
      pending,
    ).whenComplete(() => _nativeExchange = null);
  }

  Future<void> _pollNative(Json pending) async {
    final generation = _generation;
    pairingLabel = pending['label'] as String?;
    notifyListeners();
    try {
      while (DateTime.now().millisecondsSinceEpoch <
          (pending['expires_at'] as int)) {
        if (generation != _generation || _disposed) {
          throw ApiException(409, 'session_changed');
        }
        late final Json result;
        try {
          result = await request(
            '/api/native/session',
            method: 'POST',
            body: {'id': pending['id'], 'verifier': pending['verifier']},
          );
        } catch (e) {
          // Android may suspend the app's connection while the system browser
          // is open. Keep the saved verifier and retry within its original TTL.
          final temporary =
              e is http.ClientException ||
              e is TimeoutException ||
              (e is ApiException && [502, 503, 504].contains(e.status));
          if (!temporary || generation != _generation || _disposed) rethrow;
          await Future<void>.delayed(const Duration(seconds: 2));
          continue;
        }
        if (result['session'] is String) {
          await _sessionStorage(() async {
            if (generation != _generation || _disposed) {
              throw ApiException(409, 'session_changed');
            }
            await storage.write(
              key: 'river_session',
              value: result['session'] as String,
            );
            if (generation != _generation || _disposed) {
              throw ApiException(409, 'session_changed');
            }
            token = result['session'] as String;
            await storage.delete(key: 'river_native_pending');
          });
          return;
        }
        if (result['status'] == 'access_denied') {
          await _sessionStorage(
            () => storage.delete(key: 'river_native_pending'),
          );
          throw StateError('Access was declined.');
        }
        await Future<void>.delayed(const Duration(seconds: 2));
      }
      await _sessionStorage(() => storage.delete(key: 'river_native_pending'));
      throw StateError('Device link expired. Start sign-in again.');
    } on ApiException catch (e) {
      if (generation == _generation && (e.status == 400 || e.status == 403)) {
        await _sessionStorage(
          () => storage.delete(key: 'river_native_pending'),
        );
      }
      rethrow;
    } finally {
      if (generation == _generation) {
        pairingLabel = null;
        notifyListeners();
      }
    }
  }

  Future<void> resumeAuthentication() async {
    if (!kIsWeb && _nativeExchange == null) {
      final pending = await storage.read(key: 'river_native_pending');
      if (pending != null) {
        try {
          await _exchangeNative(
            (jsonDecode(pending) as Map).cast<String, dynamic>(),
          );
          await boot();
        } catch (e) {
          error = '$e';
          notifyListeners();
        }
      }
    }
    // Approval can finish while Android is in the browser. If loading the
    // approved session then failed, there is no pending link left to redeem.
    if (finishingNativeSignIn) await boot();
    if (user == null) return;
    if (matrixEnabled && !matrixConnected) {
      await matrix.bind(user!);
    }
    await refresh();
  }

  Future<void> logout() async {
    await StoreNotifications.clear();
    final renewal = _renewing;
    _generation++;
    await IOSPush.unbind();
    if (!kIsWeb) {
      token = null;
      await _sessionStorage(() async {
        await storage.delete(key: 'river_native_pending');
        await storage.delete(key: 'river_session');
        await _identity.delete('river.offline_profile');
      });
    }
    // Browsers apply Set-Cookie before Dart sees the response. Clear the cookie
    // after an in-flight renewal finishes so it cannot undo an explicit logout.
    if (kIsWeb && renewal != null) {
      try {
        await renewal;
      } catch (_) {}
    }
    try {
      await _matrix?.disconnect(logout: true);
    } catch (_) {}
    await IOSPush.clearMatrix();
    if (kIsWeb) {
      await request('/auth/logout', method: 'POST');
    } else {
      token = null;
      await _sessionStorage(() => storage.delete(key: 'river_session'));
    }
    _expired();
    await _sessionStorage(() => _identity.delete('river.offline_profile'));
    if (kIsWeb) await launchUrl(uri('/?auto=off'), webOnlyWindowName: '_self');
  }

  Future<void> create(String name, String kind) async {
    final result = await request(
      '/api/groups',
      method: 'POST',
      body: {
        'name': name,
        'kind': kind,
        'txn_id': _transactions.putIfAbsent(
          'create:$name:$kind',
          transactionId,
        ),
      },
    );
    _transactions.remove('create:$name:$kind');
    if (matrixConnected) await matrix.syncNow();
    await open(result['id'] as String);
    if (kind == 'space') {
      final lobby = channels(
        selected!,
      ).where((c) => c['channel_kind'] == 'text').firstOrNull;
      if (lobby != null) await open(lobby['id'] as String);
    }
  }

  void _mergeEvents(List<Json> incoming, {bool older = false}) {
    _historyRevision++;
    if (matrixConnected) {
      final rooms = selected == null
          ? <String>[]
          : conversationWires(selected!);
      bool visible(Json event) =>
          rooms.isEmpty ||
          event['room_id'] == null ||
          rooms.contains(event['room_id']);
      final updates = {
        for (final e in incoming.where(visible)) e['event_id'] as String: e,
      };
      final confirmed = updates.keys.toSet();
      final previous = _matrixEvents
          .where(visible)
          .where(
            (e) =>
                !_pendingEchoes.contains(e['event_id']) ||
                !confirmed.contains(e['event_id']),
          )
          .map((e) => updates[e['event_id']] ?? e)
          .toList();
      _pendingEchoes.removeAll(confirmed);
      final known = previous.map((e) => e['event_id']).toSet();
      final added = updates.values.where((e) => !known.contains(e['event_id']));
      _matrixEvents = interleaveMatrixHistory(
        older ? [...added, ...previous] : [...previous, ...added],
        rooms,
      );
      events = renderMatrixTimeline(_matrixEvents, user?['user_id'] as String?);
      return;
    }
    final merged = <String, Json>{
      for (final e in events) e['event_id'] as String: e,
    };
    for (final e in incoming) {
      merged[e['event_id'] as String] = e;
    }
    events = merged.values.toList()
      ..sort((a, b) {
        final ax =
            (a['unsigned'] as Json?)?['cool.gravitas.stream_order'] as String?;
        final bx =
            (b['unsigned'] as Json?)?['cool.gravitas.stream_order'] as String?;
        if (ax != null && bx != null) return ax.compareTo(bx);
        final t = (a['origin_server_ts'] as int).compareTo(
          b['origin_server_ts'] as int,
        );
        return t == 0
            ? (a['event_id'] as String).compareTo(b['event_id'] as String)
            : t;
      });
  }

  Future<void> older() async {
    final cursor = nextCursor, room = selected, account = accountKey;
    final revision = _selectionRevision;
    if (cursor == null || room == null || loadingOlder) return;
    requireNetwork();
    loadingOlder = true;
    notifyListeners();
    try {
      final wire = matrixRoom(room);
      if (matrixConnected && wire != null) {
        final rooms = conversationWires(room);
        final cursors = {
          for (final wire in rooms)
            if (_historyCursors[wire] case final String page) wire: page,
        };
        final pages = await _historyPages(cursors);
        if (account == accountKey &&
            room == selected &&
            revision == _selectionRevision &&
            listEquals(rooms, conversationWires(room))) {
          _mergeEvents([
            for (final room in cursors.keys)
              if (pages[room] case final page?)
                ...(page['events'] as List).cast<Json>(),
          ], older: true);
          for (final entry in cursors.entries) {
            final page = pages[entry.key];
            if (page != null && _historyCursors[entry.key] == entry.value) {
              _historyCursors[entry.key] = page['next_cursor'] as String?;
            }
          }
          _setHistoryCursor();
          await _saveHistory(room);
        }
        return;
      }
      final data = await request(
        '/api/groups/$room/events?before=${Uri.encodeQueryComponent(cursor)}',
      );
      if (account == accountKey &&
          room == selected &&
          revision == _selectionRevision) {
        _mergeEvents((data['events'] as List).cast<Json>(), older: true);
        nextCursor = data['next_cursor'] as String?;
        await _saveHistory(room);
      }
    } finally {
      loadingOlder = false;
      notifyListeners();
    }
  }

  Future<void> markRead(String room, String event) async {
    if (readOnly) return;
    final wire = _eventWire(
      room,
      _matrixEvents.where((e) => e['event_id'] == event).firstOrNull?['room_id']
          as String?,
    );
    final readKey = wire ?? room;
    if (_read[readKey] == event) return;
    final account = accountKey;
    _read[readKey] = event;
    try {
      if (matrixConnected && wire != null) {
        await matrix.transport.action({
          'action': 'read',
          'room': wire,
          'event': event,
        });
      } else {
        await request(
          '/api/groups/$room/read',
          method: 'POST',
          body: {'event_id': event},
        );
      }
      if (account == accountKey && wire != null) {
        await StoreNotifications.call('read', {'room_id': wire});
      }
      if (account == accountKey &&
          selected == room &&
          events.lastOrNull?['event_id'] == event) {
        for (final g in groups.where((g) => g['id'] == room)) {
          g['unread_count'] = 0;
        }
        notifyListeners();
      }
    } catch (_) {
      if (_read[readKey] == event) _read.remove(readKey);
      rethrow;
    }
  }

  Future<void> createChannel(String parent, String name, String kind) async {
    final key = 'channel:$parent:$name:$kind';
    final result = await request(
      '/api/groups/$parent/channels',
      method: 'POST',
      body: {
        'name': name,
        'kind': kind,
        'txn_id': _transactions.putIfAbsent(key, transactionId),
      },
    );
    _transactions.remove(key);
    if (matrixConnected) await matrix.syncNow();
    await open(result['id'] as String);
  }

  String userId(String value) {
    final entered = value.trim();
    if (entered.startsWith('@') && entered.contains(':')) return entered;
    final v = entered.toLowerCase();
    final domain =
        user?['domain'] as String? ??
        (user?['user_id'] as String?)?.split(':').skip(1).join(':') ??
        'gravitas.cool';
    return '@${v.replaceFirst(RegExp(r'^@'), '')}:$domain';
  }

  Future<void> friendAction(String person, String action) async {
    final id = userId(person), key = 'friend:$action:$id';
    final account = accountKey, generation = _generation;
    await request(
      '/api/friends',
      method: 'POST',
      body: {
        'user_id': id,
        'action': action,
        'txn_id': _transactions.putIfAbsent(key, transactionId),
      },
    );
    if (account != accountKey || generation != _generation) {
      throw ApiException(409, 'session_changed');
    }
    _transactions.remove(key);
    await refresh();
  }

  Future<void> messageFriend(String person) async {
    requireNetwork();
    final account = accountKey, generation = _generation;
    final peer = userId(person);
    if (matrixConnected && !friends.any((f) => f['user_id'] == peer)) {
      final result = await matrix.transport.action({
        'action': 'direct',
        'user': peer,
        if (matrix.deviceVerified == false) 'prefer_encryption': false,
      });
      await _openCreatedConversation(result, account, generation);
      return;
    }
    final result = await request(
      '/api/direct',
      method: 'POST',
      body: {'user_id': peer},
    );
    await _openCreatedConversation(
      result,
      account,
      generation,
      preferEncryption: true,
    );
  }

  Future<void> _openCreatedConversation(
    Json room,
    String? account,
    int generation, {
    bool preferEncryption = false,
  }) async {
    void guard() {
      if (account != accountKey || generation != _generation) {
        throw ApiException(409, 'session_changed');
      }
    }

    guard();
    final id = room['id'] as String?;
    var wire = room['room_id'] as String?;
    if (id != null && wire == null) {
      await refresh();
      guard();
      wire = matrixRoom(id);
    } else if (id != null) {
      _delegatedGroups = [
        ..._delegatedGroups.where((group) => group['id'] != id),
        room,
      ];
      final localMembership = matrixConnected
          ? (matrix.roomList
                .where((r) => r['room_id'] == wire)
                .firstOrNull?['membership'])
          : null;
      if (wire != null &&
          room['membership'] == 'join' &&
          (localMembership == null || localMembership == 'join')) {
        final route = wire;
        final setup =
            matrixConnected &&
                preferEncryption &&
                matrix.deviceVerified != false &&
                !wireEncrypted(route)
            ? _conversationSetup.putIfAbsent(
                route,
                () => _prepareFriendRoom(route, guard).whenComplete(() {
                  if (generation == _generation) {
                    _conversationSetup.remove(route);
                  }
                }),
              )
            : null;
        groups = _matrixGroups(_delegatedGroups, preferredWire: route);
        await _open(
          conversationForWire(route)?['id'] as String? ?? id,
          immediate: true,
          setup: setup,
        );
        return;
      }
    }
    if (matrixConnected) {
      try {
        if (preferEncryption && matrix.deviceVerified != false) {
          await matrix.syncNow();
          guard();
        }
        await matrix.refreshRooms();
        guard();
        final route = wire;
        if (route != null) {
          await matrix.ensureJoinedRoom(route);
          guard();
          final joined = matrix.roomList
              .where((r) => r['room_id'] == route)
              .firstOrNull;
          if (preferEncryption &&
              joined?['encrypted'] == false &&
              joined?['can_encrypt'] == true &&
              matrix.deviceVerified != false) {
            await matrix.transport.action({'action': 'encrypt', 'room': route});
            await matrix.refreshRooms();
          }
        }
      } catch (_) {
        // The conversation already exists. The normal timeline and sync
        // paths can finish opening it even if this follow-up fails.
        guard();
      }
    }
    guard();
    groups = _matrixGroups(_delegatedGroups);
    await open(
      (wire == null ? null : conversationForWire(wire)?['id'] as String?) ??
          id ??
          wire,
    );
  }

  Future<void> _prepareFriendRoom(String wire, void Function() guard) async {
    try {
      // The device's synced encryption state and power levels are authoritative.
      await matrix.syncNow();
      guard();
      await matrix.ensureJoinedRoom(wire);
      guard();
      final joined = matrix.roomList
          .where((room) => room['room_id'] == wire)
          .firstOrNull;
      if (joined?['encrypted'] == false &&
          joined?['can_encrypt'] == true &&
          matrix.deviceVerified != false) {
        await matrix.transport.action({'action': 'encrypt', 'room': wire});
        guard();
        await matrix.refreshRooms();
      }
    } catch (_) {
      // The send path still checks the live room state.
    }
  }

  Future<Json> subgroups(String id) => request('/api/groups/$id/subgroups');

  Future<void> conversation(
    String name,
    List<String> members, {
    String? contextId,
  }) async {
    if (members.length == 1 && contextId == null) {
      return messageFriend(members.single);
    }
    final account = accountKey, generation = _generation;
    final roster = members.map(userId).toSet().toList()..sort();
    final ownUser = user?['user_id'] as String?;
    if (contextId == null && ownUser != null && !roster.contains(ownUser)) {
      final participants = matrixParticipantKey([ownUser, ...roster]);
      final existing = groups
          .where(
            (group) =>
                group['kind'] == 'group' &&
                group['matrix_only'] != true &&
                group['participant_key'] == participants,
          )
          .firstOrNull;
      if (existing != null) {
        await _open(existing['id'] as String, immediate: true);
        return;
      }
    }
    final key = 'conversation:$contextId:$name:${roster.join(',')}';
    final result = await request(
      '/api/conversations',
      method: 'POST',
      body: {
        'name': name,
        'member_ids': roster,
        if (contextId != null) 'context_id': contextId,
        'txn_id': _transactions.putIfAbsent(key, transactionId),
      },
    );
    if (account == accountKey && generation == _generation) {
      _transactions.remove(key);
    }
    await _openCreatedConversation(result, account, generation);
  }

  Future<void> inviteSpace(String conversation, String space) async {
    final key = 'invite:$conversation:$space';
    await request(
      '/api/groups/$conversation/invitations',
      method: 'POST',
      body: {
        'space_id': space,
        'txn_id': _transactions.putIfAbsent(key, transactionId),
      },
    );
    _transactions.remove(key);
    await refresh();
  }

  Future<void> readEntry(String room, String event) async {
    await request(
      '/api/groups/$room/entry/read',
      method: 'POST',
      body: {'event_id': event},
    );
    catchUp.removeWhere((e) => e['event_id'] == event);
    notifyListeners();
  }

  int _threadRetryOffset = 0;

  Future<Json> thread(
    String room,
    String event, {
    String? before,
    String? eventRoom,
  }) async {
    final wire = _eventWire(room, eventRoom);
    // Space entries and their authored edits are custom Matrix objects rendered
    // by the space content API, alongside ordinary thread replies.
    final managedSpace =
        group(room)?['kind'] == 'space' && group(room)?['matrix_only'] != true;
    if (matrixConnected && wire != null && !managedSpace) {
      final generation = _generation, engine = matrix.transport;
      void guard() {
        if (_disposed ||
            generation != _generation ||
            !matrixConnected ||
            engine != matrix.transport) {
          throw ApiException(409, 'session_changed');
        }
      }

      Json? cached;
      try {
        cached = await matrix.readLocal('thread', room: wire, event: event);
      } catch (_) {}
      guard();
      Json result;
      if (readOnly) {
        result =
            cached ??
            (throw StateError(
              'This thread is not saved on this device. Connect to load it.',
            ));
      } else {
        try {
          result = await matrix.readNetwork(
            (transport) => transport.thread(wire, event, before),
          );
          guard();
          final page = (result['events'] as List).cast<Json>();
          final previous = ((cached?['events'] as List?) ?? []).cast<Json>();
          final updates = {for (final e in page) e['event_id']: e};
          // Older thread pages aren't returned by a refresh. Apply arriving
          // keys and device replies to those saved rows too.
          final locked = previous
              .where(
                (e) => needsRoomKey(e) && !updates.containsKey(e['event_id']),
              )
              .toList();
          if (locked.isNotEmpty) {
            final batch = locked
                .skip(_threadRetryOffset % locked.length)
                .take(50)
                .toList();
            _threadRetryOffset =
                (_threadRetryOffset + batch.length) % locked.length;
            try {
              final restored = await engine.action({
                'action': 'retry_decryption',
                'events': [
                  for (final e in batch) {...e, 'room_id': wire},
                ],
              });
              for (final e
                  in (restored['events'] as List? ?? []).cast<Json>()) {
                if (e['room_id'] == wire &&
                    batch.any((b) => b['event_id'] == e['event_id'])) {
                  updates[e['event_id']] = e;
                }
              }
            } catch (_) {
              // Keep the encrypted rows for a later sync.
            }
            guard();
          }
          final known = previous.map((e) => e['event_id']).toSet();
          final kept = [for (final e in previous) updates[e['event_id']] ?? e];
          final added = page.where((e) => !known.contains(e['event_id']));
          result = {
            ...result,
            'events': before == null
                ? [...kept, ...added]
                : [...added, ...kept],
          };
          await _saveLocal('thread', result, room: wire, event: event);
        } catch (e) {
          if (!matrixNetworkFailure(e) || cached == null) rethrow;
          notifyListeners();
          result = cached;
        }
      }
      guard();
      final rendered = renderMatrixTimeline([
        {...result['root'] as Json, 'room_id': wire},
        for (final reply in (result['events'] as List).cast<Json>())
          {...reply, 'room_id': wire},
        ..._matrixEvents.where(
          (e) =>
              conversationWires(room).contains(e['room_id']) &&
              crossRoomThread(e)?['room_id'] == wire &&
              crossRoomThread(e)?['event_id'] == event,
        ),
        ..._matrixEvents.where(
          (e) => e['type'] == 'm.reaction' || e['type'] == 'm.room.redaction',
        ),
      ], user?['user_id'] as String?);
      final root = rendered.first;
      final replyIds = {
        for (final e in (result['events'] as List).cast<Json>()) e['event_id'],
        for (final e in rendered)
          if (crossRoomThread(e)?['room_id'] == wire &&
              crossRoomThread(e)?['event_id'] == event)
            e['event_id'],
      };
      return {
        ...result,
        'root': root,
        'events': interleaveMatrixHistory([
          for (final e in rendered.skip(1))
            if (replyIds.remove(e['event_id'])) e,
        ], conversationWires(room)),
      };
    }
    return request(
      '/api/groups/$room/thread?event_id=${Uri.encodeQueryComponent(event)}${before == null ? '' : '&before=${Uri.encodeQueryComponent(before)}'}',
    );
  }

  Future<void> react(
    String room,
    String event,
    String emoji,
    bool active, {
    String? eventRoom,
  }) async {
    requireNetwork();
    final key = 'reaction:$room:$event:$emoji:$active';
    final wire = _eventWire(room, eventRoom);
    if (matrixConnected && wire != null) {
      await matrix.transport.action({
        'action': 'reaction',
        'room': wire,
        'event': event,
        'key': emoji,
        'active': active,
        'transaction': _transactions.putIfAbsent(key, transactionId),
      });
      _transactions.remove(key);
      await refresh();
      return;
    }
    await request(
      '/api/groups/$room/reactions',
      method: 'POST',
      body: {
        'event_id': event,
        'key': emoji,
        'active': active,
        'txn_id': _transactions.putIfAbsent(key, transactionId),
      },
    );
    _transactions.remove(key);
    await refresh();
  }

  Future<void> editEntry(
    String room,
    String event,
    String title,
    String body, {
    bool refreshAfter = true,
  }) async {
    requireSpace(room);
    final key = 'edit:$room:$event:$title:$body';
    await request(
      '/api/spaces/$room/entry',
      method: 'POST',
      body: {
        'event_id': event,
        'title': title,
        'body': body,
        'txn_id': _transactions.putIfAbsent(key, transactionId),
      },
    );
    _transactions.remove(key);
    if (refreshAfter) await refresh();
  }

  Future<void> updateGroup(
    String id, {
    String? name,
    String? description,
  }) async {
    requireNetwork();
    final wire = matrixRoom(id);
    if (matrixConnected && wire != null) {
      if (name != null) {
        await matrix.transport.action({
          'action': 'rename',
          'room': wire,
          'name': name,
        });
      }
      if (description != null) {
        await matrix.transport.action({
          'action': 'state',
          'room': wire,
          'type': 'm.room.topic',
          'content': {'topic': description},
        });
      }
      await matrix.refreshRooms();
    } else {
      await request(
        '/api/groups/$id',
        method: 'PATCH',
        body: {
          if (name != null) 'name': name,
          if (description != null) 'description': description,
        },
      );
    }
    await refresh();
  }

  Future<void> enableEncryption(String id) async {
    requireNetwork();
    final wire = matrixRoom(id);
    if (!matrixConnected || wire == null) {
      throw StateError('Connect Matrix messaging first.');
    }
    await matrix.transport.action({'action': 'encrypt', 'room': wire});
    await matrix.refreshRooms();
    await refresh();
  }

  Future<void> joinMatrixRoom(String target) async {
    requireNetwork();
    if (!matrixConnected) throw StateError('Connect Matrix messaging first.');
    final url = Uri.tryParse(target.trim());
    final String room;
    final List<String> via;
    if (url?.host == 'matrix.to') {
      final link = Uri.parse(url!.fragment);
      room = Uri.decodeComponent(link.path.replaceFirst(RegExp(r'^/'), ''));
      via = link.queryParametersAll['via'] ?? [];
    } else {
      room = target.trim();
      via = [];
    }
    if (!room.startsWith('!') && !room.startsWith('#')) {
      throw StateError('Enter a Matrix room ID, alias or matrix.to room link.');
    }
    final result = await matrix.transport.action({
      'action': 'join',
      'room': room,
      'via': via,
    });
    await matrix.refreshRooms();
    await refresh();
    final joined = groups
        .where((g) => g['room_id'] == result['room_id'])
        .firstOrNull;
    if (joined != null) await open(joined['id'] as String);
  }

  Future<void> membership(String id, String action, [String? person]) async {
    requireNetwork();
    final wire = matrixRoom(id);
    final accepting = action == 'accept' || action == 'join';
    // A delegated local invitation also grants River access to calls/publishing.
    // Keep that explicit approval path for local invitations.
    if (matrixConnected &&
        wire != null &&
        (!accepting || group(id)?['matrix_only'] == true)) {
      await matrix.transport.action({
        'action': switch (action) {
          'accept' => 'join',
          'remove' => 'kick',
          _ => action,
        },
        'room': wire,
        if (person != null) 'user': userId(person),
      });
      await matrix.refreshRooms();
      await refresh();
      return;
    }
    await request(
      '/api/groups/$id/membership',
      method: 'POST',
      body: {
        'action': accepting ? 'accept' : action,
        if (person != null) 'user_id': userId(person),
      },
    );
    if (matrixConnected) await matrix.syncNow();
    if (matrixConnected && accepting && wire != null) {
      await matrix.ensureJoinedRoom(wire);
    }
    await refresh();
  }

  Future<Json> send(
    String id,
    String type,
    Json content,
    String txn, {
    bool refreshAfter = true,
    String? eventRoom,
    String? expectedWire,
  }) => RiverPerformance.measure(
    'message.send',
    () => _sendMessage(
      id,
      type,
      content,
      txn,
      refreshAfter: refreshAfter,
      eventRoom: eventRoom,
      expectedWire: expectedWire,
    ),
  );

  Future<Json> _sendMessage(
    String id,
    String type,
    Json content,
    String txn, {
    bool refreshAfter = true,
    String? eventRoom,
    String? expectedWire,
  }) async {
    requireNetwork();
    final account = accountKey;
    final delegatedContent = [
      'cool.gravitas.river.post.v1',
      'cool.gravitas.river.discussion.v1',
    ].contains(type);
    var wire = delegatedContent
        ? matrixRoom(id)
        : eventRoom == null
        ? messageWire(id)
        : _eventWire(id, eventRoom);
    if (expectedWire != null && wire != expectedWire) {
      throw StateError(
        'The send mode changed. Review your draft before sending.',
      );
    }
    if (delegatedContent) {
      requireSpace(id);
      content = {...content, if (wire != null) 'space_id': wire};
    }
    if (delegatedContent && encrypted(id)) {
      throw StateError(
        'Public posts and discussions cannot be created in an encrypted room. Use encrypted chat instead.',
      );
    }
    if (!delegatedContent &&
        matrixEnabled &&
        (!matrixConnected || wire == null)) {
      throw StateError(
        'Connect Matrix messaging and wait for this room to sync before sending.',
      );
    }
    if (encrypted(id) && !matrixConnected) {
      throw StateError(
        'Reconnect Matrix messaging to send to this encrypted room.',
      );
    }
    final legacyFiles = content['cool.gravitas.river.attachments'];
    if (legacyFiles != null &&
        (legacyFiles is! List || legacyFiles.isNotEmpty)) {
      throw StateError(
        'Peer attachments are no longer supported. Attach the file again with Matrix.',
      );
    }
    if (!delegatedContent &&
        eventRoom == null &&
        sendingUnencrypted(id) &&
        !_unencryptedRoutes.containsKey(id)) {
      if (expectedWire != null || _pendingSendWires.containsKey(txn)) {
        throw StateError('Check the send mode before retrying this message.');
      }
      await prepareSendMode(id);
      wire = messageWire(id);
    }
    final result = !delegatedContent && matrixConnected && wire != null
        ? await _sendOnMatrix(
            wire,
            txn,
            (route, engine) => engine.send(route, type, content, txn),
          )
        : await request(
            delegatedContent
                ? '/api/spaces/$id/entries/$type/$txn'
                : '/api/groups/$id/events/$type/$txn',
            method: 'PUT',
            body: {'content': content},
          );
    if (account != accountKey) throw ApiException(409, 'session_changed');
    wire = result['river_room_id'] as String? ?? wire;
    if (refreshAfter) {
      if (!delegatedContent && selected == id && result['event_id'] is String) {
        _mergeEvents([
          {
            'event_id': result['event_id'],
            'room_id': wire ?? id,
            'sender': user?['user_id'],
            'type': type,
            'content': content,
            'origin_server_ts': DateTime.now().millisecondsSinceEpoch,
            'river_encrypted': result['river_encrypted'] ?? wireEncrypted(wire),
          },
        ]);
        if (matrixConnected) {
          _pendingEchoes.add(result['event_id'] as String);
          unawaited(_saveHistory(id));
        }
        notifyListeners();
      }
      if (delegatedContent) await refresh();
    }
    return result;
  }

  Future<Json> _sendOnMatrix(
    String wire,
    String txn,
    Future<Json> Function(String wire, MatrixTransport engine) send,
  ) async {
    final generation = _generation;
    final engine = matrix.transport;
    void guard() {
      if (generation != _generation ||
          !matrixConnected ||
          matrix.transport != engine) {
        throw ApiException(409, 'session_changed');
      }
    }

    final attemptedWire = _pendingSendWires[txn];
    if (attemptedWire != null && wire != attemptedWire) {
      throw StateError(
        'This draft was already attempted in another send mode. Switch back to retry it.',
      );
    }
    final setup = _conversationSetup[wire];
    if (setup != null) {
      await setup;
      guard();
    }
    await matrix.ensureWritableRoom(wire);
    guard();
    _pendingSendWires[txn] = wire;
    var result = await send(wire, engine);
    guard();
    // The adapter returns this only BEFORE submitting a room event. Never
    // redirect a retry or automatically acknowledge another identity.
    if (result['identity_changes'] case final Map changes) {
      if (attemptedWire != null) {
        throw StateError(
          'Delivery is unconfirmed. Check this conversation before sending again.',
        );
      }
      _pendingSendWires.remove(txn);
      final review = reviewIdentityChanges;
      if (review == null ||
          !await review(changes.keys.cast<String>().toList())) {
        throw StateError('Message not sent. Encryption keys changed.');
      }
      guard();
      await engine.action({
        'action': 'acknowledge_identities',
        'room': wire,
        'identity_changes': changes,
      });
      guard();
      _pendingSendWires[txn] = wire;
      result = await send(wire, engine);
      guard();
      if (result['identity_changes'] != null) {
        _pendingSendWires.remove(txn);
        throw StateError(
          'Encryption keys changed again. Review your draft before sending.',
        );
      }
    }
    if (result['encryption_unavailable'] == true) {
      if (attemptedWire != null) {
        throw StateError(
          'Delivery is unconfirmed. Check this conversation before sending again.',
        );
      }
      _pendingSendWires.remove(txn);
      if (result['no_verified_recipient'] == true) {
        throw StateError(
          'No recipient has a verified device yet. Your message was not sent.',
        );
      }
      throw StateError(
        'Encryption is unavailable. Try sending again once this conversation is ready.',
      );
    }
    _pendingSendWires.remove(txn);
    return {
      ...result,
      'river_room_id': wire,
      'river_encrypted': result['river_encrypted'] ?? wireEncrypted(wire),
    };
  }

  Future<Json> uploadComposerFile(
    ComposerFile file, {
    required bool encrypted,
  }) async {
    requireNetwork();
    checkAttachmentSize(file.bytes.length);
    if (!matrixConnected) throw StateError('Connect Matrix messaging first.');
    final account = accountKey, engine = matrix.transport;
    final source = await engine.action({
      'action': 'composer_upload',
      'bytes': base64Encode(file.bytes),
      'mime': file.mime,
      'encrypted': encrypted,
    });
    if (account != accountKey ||
        !matrixConnected ||
        matrix.transport != engine) {
      throw ApiException(409, 'session_changed');
    }
    if (encrypted
        ? mxcUri((source['file'] as Json?)?['url']) == null
        : mxcUri(source['url']) == null) {
      throw StateError('The media server did not acknowledge the upload.');
    }
    return {
      'body': file.name,
      'msgtype': switch (file.mime.split('/').first) {
        'image' => 'm.image',
        'audio' => 'm.audio',
        'video' => 'm.video',
        _ => 'm.file',
      },
      'info': {'mimetype': file.mime, 'size': file.bytes.length},
      ...source,
    };
  }

  Future<bool> sendComposerFiles(
    String room,
    AttachmentDraft draft, {
    String? eventRoom,
    Json? relation,
    required bool Function() current,
  }) async {
    final account = accountKey;
    if (eventRoom == null) await prepareSendMode(room);
    final wire = eventRoom == null
        ? messageWire(room)
        : _eventWire(room, eventRoom);
    if (wire == null || !matrixConnected) {
      throw StateError('Connect Matrix messaging first.');
    }
    bool valid() =>
        current() &&
        account == accountKey &&
        wire ==
            (eventRoom == null
                ? messageWire(room)
                : _eventWire(room, eventRoom));
    var sentUnencrypted = false;
    for (final file in draft.files) {
      if (!valid()) throw StateError('The destination or send mode changed.');
      final content = await draft.upload(this, file);
      if (!valid()) throw StateError('The destination or send mode changed.');
      final result = await send(
        room,
        file.sticker ? 'm.sticker' : 'm.room.message',
        {...content, if (relation != null) 'm.relates_to': relation},
        file.transaction,
        expectedWire: wire,
        eventRoom: eventRoom,
      );
      if (account != accountKey) throw ApiException(409, 'session_changed');
      sentUnencrypted |= result['river_encrypted'] == false;
      draft.remove(file);
    }
    return sentUnencrypted;
  }

  Future<bool> sendMatrixFile(
    String id,
    String name,
    String mime,
    Uint8List bytes, {
    String? expectedWire,
  }) async {
    requireNetwork();
    if (bytes.isEmpty || bytes.length > maxAttachmentBytes) {
      throw StateError('Choose a non-empty file up to 32 MiB.');
    }
    final wire = messageWire(id), account = accountKey;
    if (!matrixConnected || wire == null) {
      throw StateError('Connect Matrix messaging first.');
    }
    if (expectedWire != null && expectedWire != wire) {
      throw StateError('The send mode changed. Confirm the attachment again.');
    }
    if (sendingUnencrypted(id) && !_unencryptedRoutes.containsKey(id)) {
      await prepareSendMode(id);
    }
    if (account != accountKey || !matrixConnected) {
      throw ApiException(409, 'session_changed');
    }
    final route = messageWire(id)!;
    final key = 'file:$route:$name:$mime:${sha256.convert(bytes)}';
    final txn = _transactions.putIfAbsent(key, transactionId);
    final result = await _sendOnMatrix(
      route,
      txn,
      (route, engine) => engine.sendAttachment(route, name, mime, bytes, txn),
    );
    if (account != accountKey) throw ApiException(409, 'session_changed');
    _transactions.remove(key);
    if (selected == id) {
      // Delivery is already acknowledged. A history outage must not turn a
      // successful attachment into an apparent failure and invite duplicates.
      unawaited(
        _loadSelected().catchError((Object e) {
          if (account == accountKey && selected == id) {
            error = _backgroundError(e);
            notifyListeners();
          }
        }),
      );
    }
    return result['river_encrypted'] == true;
  }

  Future<Json> publicPost(String event, {String? before}) => request(
    '/api/public/posts/${Uri.encodeComponent(event)}${before == null ? '' : '?before=${Uri.encodeQueryComponent(before)}'}',
  );
  Future<Json> blog(String room, {String? before}) => request(
    '/api/public/spaces/$room/posts${before == null ? '' : '?before=${Uri.encodeQueryComponent(before)}'}',
  );
  Future<void> publication(
    String room,
    String event,
    String visibility,
    String comments, {
    bool refreshAfter = true,
  }) async {
    final key = 'publish:$room:$event:$visibility:$comments';
    await request(
      '/api/groups/$room/publication',
      method: 'POST',
      body: {
        'event_id': event,
        'visibility': visibility,
        'comments_policy': comments,
        'txn_id': _transactions.putIfAbsent(key, transactionId),
      },
    );
    _transactions.remove(key);
    if (refreshAfter) await refresh();
  }

  Future<void> postComment(
    String event,
    String body,
    String txn, {
    String? parent,
    required String audience,
  }) async {
    await request(
      '/api/posts/${Uri.encodeComponent(event)}/comment',
      method: 'POST',
      body: {
        'body': body,
        'audience': audience,
        'txn_id': txn,
        if (parent != null) 'parent_id': parent,
      },
    );
    await refresh();
  }

  Future<void> postReaction(
    String event,
    String emoji,
    bool active, {
    String? target,
  }) async {
    if (user == null) throw ApiException(401, 'login_required');
    final key = 'public-reaction:$event:$target:$emoji:$active';
    await request(
      '/api/posts/${Uri.encodeComponent(event)}/reactions',
      method: 'POST',
      body: {
        'key': emoji,
        'active': active,
        if (target != null) 'target_id': target,
        'txn_id': _transactions.putIfAbsent(key, transactionId),
      },
    );
    _transactions.remove(key);
  }

  @override
  void notifyListeners() {
    if (!_disposed) super.notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    _generation++;
    _apiConnection.dispose();
    timer?.cancel();
    _live?.close();
    _calls?.dispose();
    _matrix?.dispose();
    changes.close();
    client.close();
    super.dispose();
  }
}
