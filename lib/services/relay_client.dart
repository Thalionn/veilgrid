import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:encrypt/encrypt.dart' as encrypt;
import 'package:web_socket_channel/web_socket_channel.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';

import 'diagnostics_log.dart';
import 'veilid_service.dart';
import '../utilities/encryption_utils.dart';

/// Optional self-hosted relay: store-and-forward for receipts and locations.
///
/// End-to-end encrypted: the relay sees only ciphertext. The family key and
/// family id travel in a single invite code, so configuration is one paste.
class RelayClient {
  RelayClient._();
  static final RelayClient instance = RelayClient._();

  static const _codePref = 'relay_code';
  static const _enabledPref = 'relay_enabled';
  static const _cursorPref = 'relay_cursor_id';
  static const _deviceTokenPref = 'relay_device_token';
  static const _pushTopicPref = 'relay_push_topic';
  static const _pendingPref = 'relay_pending_payloads';
  static const _pushEndpointPref = 'relay_push_endpoint';

  String? _baseUrl;
  String? _familyId;
  String? _familyKey; // base64 32 bytes
  String? _token; // family/invite token, used to join
  String? _deviceToken; // per-device token, used for all API calls
  String? _cursor;
  int? _cursorId;
  bool _enabled = false;
  bool _busy = false;
  bool _memberOk = false;
  bool _parked = false;
  Timer? _timer;
  String? _pushTopic;
  String? _pushEndpoint;
  bool _pushRegistered = false;
  WebSocketChannel? _ws;
  Timer? _wsRetry;
  int _wsFailures = 0;
  bool _wsClosedByUs = false;
  Duration get _pollEvery =>
      _parked ? const Duration(minutes: 2) : const Duration(seconds: 45);

  bool get enabled => _enabled;
  String? get pushEndpoint => _pushEndpoint;
  bool get configured =>
      _baseUrl != null && _familyId != null && _familyKey != null;
  bool get memberOk => _memberOk;
  String? get familyId => _familyId;
  String? get baseUrl => _baseUrl;

  Future<void> load({bool start = true}) async {
    final prefs = await SharedPreferences.getInstance();
    _enabled = prefs.getBool(_enabledPref) ?? false;
    _deviceToken = prefs.getString(_deviceTokenPref);
    var topic = prefs.getString(_pushTopicPref);
    if (topic == null || topic.isEmpty) {
      topic = base64UrlEncode(
              List<int>.generate(24, (_) => Random.secure().nextInt(256)))
          .replaceAll('=', '');
      await prefs.setString(_pushTopicPref, topic);
    }
    _pushTopic = topic;
    _pushEndpoint = prefs.getString(_pushEndpointPref);
    final code = prefs.getString(_codePref);
    if (code != null && code.isNotEmpty) _applyCode(code);
    final fid = _familyId;
    if (fid != null) {
      _cursorId =
          prefs.getInt('${_cursorPref}_$fid') ?? prefs.getInt(_cursorPref);
    }
    if (start && _enabled && configured) _start();
  }

  String encodeCode() {
    final raw = jsonEncode({
      'u': _baseUrl,
      'f': _familyId,
      'k': _familyKey,
      't': _token,
    });
    return base64UrlEncode(utf8.encode(raw)).replaceAll('=', '');
  }

  /// Reads the relay URL and family id from an invite code without applying
  /// it, so the UI can ask before switching families.
  static Map<String, String?> preview(String code) {
    final padded = code.trim().padRight((code.trim().length + 3) ~/ 4 * 4, '=');
    final map = jsonDecode(utf8.decode(base64Url.decode(padded)))
        as Map<String, dynamic>;
    return {
      'u': map['u'] as String?,
      'f': map['f'] as String?,
    };
  }

  void _applyCode(String code) {
    try {
      final padded = code.padRight((code.length + 3) ~/ 4 * 4, '=');
      final map = jsonDecode(utf8.decode(base64Url.decode(padded)));
      final nextFamily = map['f'] as String?;
      // A cursor is only meaningful inside the family it was read from.
      if (_familyId != null && nextFamily != _familyId) {
        _cursor = null;
        _cursorId = null;
      }
      _baseUrl = map['u'] as String?;
      _familyId = nextFamily;
      _familyKey = map['k'] as String?;
      _token = map['t'] as String?;
    } catch (e) {
      DiagnosticsLog.instance.log('RELAY', 'bad invite code: $e');
    }
  }

  Future<void> clear() async {
    _enabled = false;
    _timer?.cancel();
    _timer = null;
    _stopPushListener();
    _pushRegistered = false;
    _baseUrl = null;
    _familyId = null;
    _familyKey = null;
    _token = null;
    _deviceToken = null;
    _cursor = null;
    _cursorId = null;
    _memberOk = false;
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove(_codePref);
    await prefs.remove(_enabledPref);
    await prefs.remove(_cursorPref);
    await prefs.remove(_deviceTokenPref);
    final fid = _familyId;
    if (fid != null) await prefs.remove('${_cursorPref}_$fid');
  }

  Future<void> setEnabled(bool value) async {
    _enabled = value;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_enabledPref, value);
    if (value && configured) {
      _start();
      unawaited(poll());
    } else {
      _timer?.cancel();
      _timer = null;
      _stopPushListener();
    }
    DiagnosticsLog.instance.log('RELAY', value ? 'enabled' : 'disabled');
  }

  /// Create a family on [baseUrl] and return the invite code to share.
  Future<String> createFamily(String baseUrl) async {
    _baseUrl = baseUrl.trim().replaceAll(RegExp(r'/+$'), '');
    final address = await VeilidService.instance.myAddress();
    final res = await _post(
        '/v1/families', {'name': 'VeilGrid Family', 'address': address}, null);
    _familyId = res['id'] as String;
    _token = res['token'] as String;
    _deviceToken = res['device_token'] as String?;
    _memberOk = true; // the creator is inserted as the family admin
    final rnd = Random.secure();
    _familyKey = base64Encode(List<int>.generate(32, (_) => rnd.nextInt(256)));
    final prefs = await SharedPreferences.getInstance();
    final code = encodeCode();
    await prefs.setString(_codePref, code);
    await prefs.setString(_deviceTokenPref, _deviceToken ?? '');
    await prefs.setBool(_enabledPref, true);
    _enabled = true;
    _start();
    DiagnosticsLog.instance.log(
        'RELAY', 'family created ${_familyId!.substring(0, 8)}…');
    return code;
  }

  /// Rotates the family token, invalidating every existing invite code.
  ///
  /// Other devices keep the old token and lose relay access until they are
  /// given the new code. Returns the new code to share.
  Future<String> rotate() async {
    if (!configured || _token == null) {
      throw StateError('No relay configured');
    }
    final res = await _post('/v1/families/$_familyId/rotate', const {}, _token);
    _token = res['token'] as String;
    final prefs = await SharedPreferences.getInstance();
    final code = encodeCode();
    await prefs.setString(_codePref, code);
    DiagnosticsLog.instance.log('RELAY', 'family token rotated');
    return code;
  }

  /// Join a family from an invite code (base URL is in the code).
  Future<void> join(String code) async {
    final oldBase = _baseUrl;
    final oldFamily = _familyId;
    final oldKey = _familyKey;
    final oldToken = _token;
    final oldDevice = _deviceToken;
    final oldMemberOk = _memberOk;
    final oldEnabled = _enabled;
    _applyCode(code.trim());
    try {
      if (!configured || _token == null) {
        throw StateError('Invalid relay invite code');
      }
      final joined = await _post('/v1/families/$_familyId/join',
          {'address': await VeilidService.instance.myAddress()}, _token);
      _deviceToken = joined['device_token'] as String?;
      _memberOk = true;
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_codePref, encodeCode());
      await prefs.setString(_deviceTokenPref, _deviceToken ?? '');
      await prefs.setBool(_enabledPref, true);
      _enabled = true;
      _start();
      DiagnosticsLog.instance.log(
          'RELAY', 'joined family ${_familyId!.substring(0, 8)}…');
    } catch (e) {
      // Never leave a half-applied invite pointing at a family we did not
      // actually join.
      _baseUrl = oldBase;
      _familyId = oldFamily;
      _familyKey = oldKey;
      _token = oldToken;
      _deviceToken = oldDevice;
      _memberOk = oldMemberOk;
      _enabled = oldEnabled;
      rethrow;
    }
  }

  void _start() {
    _timer?.cancel();
    _timer = Timer.periodic(_pollEvery, (_) => poll());
    unawaited(_bootstrap());
  }

  /// Stores the UnifiedPush endpoint (a full URL) with the relay.
  Future<void> setPushEndpoint(String endpoint) async {
    if (!_enabled || !configured || _deviceToken == null) return;
    if (endpoint.isEmpty) return;
    try {
      await _post('/v1/push', {'endpoint': endpoint}, _authToken);
      _pushRegistered = true;
      _pushEndpoint = endpoint;
      _stopPushListener();
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_pushEndpointPref, endpoint);
      DiagnosticsLog.instance.log('RELAY', 'push endpoint registered');
    } catch (e) {
      DiagnosticsLog.instance.log('RELAY', 'push endpoint failed: $e');
    }
  }

  /// Fetches and stores envelopes without touching Veilid. Runs in the
  /// UnifiedPush background isolate; the UI verifies them on next start.
  Future<void> pollLight() async {
    if (!configured || _token == null || _deviceToken == null) return;
    DiagnosticsLog.instance.log('RELAY', 'push poll (background)');
    try {
      final q = StringBuffer('/v1/envelopes?family=$_familyId');
      if (_cursorId != null) q.write('&since_id=$_cursorId');
      final res = await _get(q.toString());
      final envs = (res['envelopes'] as List?) ?? const [];
      final prefs = await SharedPreferences.getInstance();
      final pending = <Map<String, dynamic>>[];
      final raw = prefs.getString(_pendingPref);
      if (raw != null && raw.isNotEmpty) {
        try {
          pending.addAll((jsonDecode(raw) as List).whereType<Map<String, dynamic>>());
        } catch (_) {}
      }
      for (final e in envs) {
        if (e is! Map<String, dynamic>) continue;
        final ct = e['ciphertext'] as String?;
        final id = e['id'];
        if (ct != null) {
          try {
            final parts = ct.split(':');
            if (parts.length == 2) {
              final inner = decryptTextAead(parts[1], _familyKey!, parts[0]);
              final map = jsonDecode(inner) as Map<String, dynamic>;
              if (map['type'] == 'relay-message') {
                final payload = map['payload'];
                if (payload is Map<String, dynamic>) pending.add(payload);
              }
            }
          } catch (_) {}
        }
        if (id is num) _cursorId = id.toInt();
      }
      while (pending.length > 50) {
        pending.removeAt(0);
      }
      await prefs.setString(_pendingPref, jsonEncode(pending));
      await _persistCursor();
      if (pending.isNotEmpty) {
        DiagnosticsLog.instance.log('RELAY', 'push fetched ${envs.length} env(s)');
      }
    } catch (e) {
      DiagnosticsLog.instance.log('RELAY', 'light poll failed: $e');
    }
  }

  /// Verifies and applies payloads fetched by the background isolate.
  Future<void> processPending() async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(_pendingPref);
    if (raw == null || raw.isEmpty) return;
    List<dynamic> list;
    try {
      list = jsonDecode(raw) as List;
    } catch (_) {
      await prefs.remove(_pendingPref);
      return;
    }
    await prefs.remove(_pendingPref);
    await VeilidService.instance.myAddress();
    for (final p in list.whereType<Map<String, dynamic>>()) {
      await VeilidService.instance.acceptRelayedPayload(p);
    }
  }

  Future<void> _registerPush() async {
    if (!_enabled || !configured || _deviceToken == null) return;
    if (_pushRegistered) return;
    // UnifiedPush owns the endpoint; never overwrite it with the legacy topic.
    if (_pushEndpoint != null) return;
    try {
      await _post('/v1/push', {'topic': _pushTopic}, _authToken);
      _pushRegistered = true;
    } catch (e) {
      DiagnosticsLog.instance.log('RELAY', 'push registration failed: $e');
    }
  }

  /// One long-lived socket to the relay's ntfy: a new envelope pings every
  /// device, and each ping triggers an immediate poll. The periodic poll
  /// stays as a safety net.
  void _startPushListener() {
    if (!_enabled || !configured || _pushTopic == null) return;
    // UnifiedPush (the distributor) owns the wake connection; a second socket
    // would only duplicate wakeups and battery cost.
    if (_pushEndpoint != null) return;
    _wsClosedByUs = false;
    final wsBase = _baseUrl!
        .replaceFirst('https://', 'wss://')
        .replaceFirst('http://', 'ws://');
    final uri = Uri.parse('$wsBase/ntfy/$_pushTopic/ws');
    try {
      final channel = WebSocketChannel.connect(uri);
      _ws = channel;
      // Connection failures surface on `ready`, not at connect().
      unawaited(channel.ready.catchError((Object e) {
        DiagnosticsLog.instance.log('RELAY', 'push socket failed: $e');
        if (!_wsClosedByUs) _schedulePushRetry();
      }));
      channel.stream.listen(
      (_) => unawaited(poll()),
      onDone: () {
        if (!_wsClosedByUs) _schedulePushRetry();
      },
        onError: (Object e) {
          DiagnosticsLog.instance.log('RELAY', 'push socket error: $e');
          if (!_wsClosedByUs) _schedulePushRetry();
        },
      );
    } catch (e) {
      DiagnosticsLog.instance.log('RELAY', 'push socket connect failed: $e');
      _schedulePushRetry();
    }
  }

  void _schedulePushRetry() {
    _wsRetry?.cancel();
    _wsFailures = min(_wsFailures + 1, 6);
    _wsRetry = Timer(Duration(seconds: 5 * _wsFailures), () {
      _wsRetry = null;
      _startPushListener();
    });
  }

  void _stopPushListener() {
    _wsClosedByUs = true;
    _wsRetry?.cancel();
    _wsRetry = null;
    try {
      _ws?.sink.close();
    } catch (_) {}
    _ws = null;
  }

  /// Slows polling while the node is parked: a parked phone has nothing to
  /// send, and a 45-second poll keeps the radio and CPU busy for little gain.
  void setParked(bool parked) {
    if (_parked == parked) return;
    _parked = parked;
    if (_enabled && configured) _start();
  }

  Future<void> _bootstrap() async {
    // A stored device token survives restarts; re-join only when there is
    // none (first run, migration) or after a 401 clears it.
    if (_deviceToken == null) await _ensureMember();
    await _registerPush();
    await processPending();
    _startPushListener();
    await poll();
  }

  /// Registers this device's address in the family member list.
  ///
  /// Posting envelopes requires membership, and membership is what lets the
  /// relay (and the family) tell one device from another. The call is
  /// idempotent, so it is safe on every start.
  Future<void> _ensureMember() async {
    if (_token == null || _familyId == null) return;
    try {
      final joined = await _post('/v1/families/$_familyId/join',
          {'address': await VeilidService.instance.myAddress()}, _token);
      final device = joined['device_token'] as String?;
      if (device != null && device.isNotEmpty) {
        _deviceToken = device;
        _pushRegistered = false;
        final prefs = await SharedPreferences.getInstance();
        await prefs.setString(_deviceTokenPref, device);
        unawaited(_registerPush());
      }
      if (!_memberOk) {
        _memberOk = true;
        DiagnosticsLog.instance.log('RELAY', 'member registered');
      }
    } catch (e) {
      _memberOk = false;
      DiagnosticsLog.instance.log('RELAY', 'member registration failed: $e');
    }
  }

  String? get _authToken => _deviceToken ?? _token;

  Future<Map<String, dynamic>> _post(
      String path, Map<String, dynamic> body, String? token,
      {Duration timeout = const Duration(seconds: 20)}) async {
    token ??= _authToken;
    final res = await http
        .post(Uri.parse('$_baseUrl$path'),
            headers: {
              'Content-Type': 'application/json',
              if (token != null) 'Authorization': 'Bearer $token',
            },
            body: jsonEncode(body))
        .timeout(timeout);
    if (res.statusCode >= 400) {
      throw StateError('relay $path ${res.statusCode}: ${res.body}');
    }
    if (res.body.isEmpty) return const {};
    return jsonDecode(res.body) as Map<String, dynamic>;
  }

  Future<Map<String, dynamic>> _get(String path) async {
    final auth = _authToken;
    final res = await http.get(Uri.parse('$_baseUrl$path'), headers: {
      if (auth != null) 'Authorization': 'Bearer $auth',
    }).timeout(const Duration(seconds: 20));
    if (res.statusCode >= 400) {
      throw StateError('relay $path ${res.statusCode}: ${res.body}');
    }
    return jsonDecode(res.body) as Map<String, dynamic>;
  }

  Future<bool> _reissueDevice() async {
    if (_token == null) return false;
    try {
      await _ensureMember();
      return _deviceToken != null;
    } catch (e) {
      DiagnosticsLog.instance.log('RELAY', 'device re-registration failed: $e');
      return false;
    }
  }

  bool _isAuthError(Object e) {
    final text = e.toString();
    return text.contains('401') || text.contains('403');
  }

  /// Devices in this family, with role and revocation state.
  Future<List<Map<String, dynamic>>> members() async {
    if (!configured || _familyId == null) return const [];
    final res = await _get('/v1/families/$_familyId/members');
    final list = res['members'];
    if (list is! List) return const [];
    return list.whereType<Map<String, dynamic>>().toList();
  }

  /// Revokes another device's token and returns the new invite code.
  Future<String?> revoke(String address) async {
    if (!configured || _familyId == null) return null;
    final res = await _post(
        '/v1/families/$_familyId/members/${Uri.encodeComponent(address)}/revoke',
        const {},
        _authToken);
    final invite = res['invite_token'] as String?;
    if (invite != null && invite.isNotEmpty) {
      _token = invite;
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_codePref, encodeCode());
    }
    DiagnosticsLog.instance.log('RELAY', 'device revoked');
    return invite;
  }

  /// Allows a previously removed device to join again with a current invite.
  Future<void> unrevoke(String address) async {
    if (!configured || _familyId == null) return;
    await _post(
        '/v1/families/$_familyId/members/${Uri.encodeComponent(address)}/unrevoke',
        const {},
        _authToken);
    DiagnosticsLog.instance.log('RELAY', 'device unrevoked');
  }

  Future<void> poll() async {
    if (!_enabled || !configured || _busy) return;
    _busy = true;
    try {
      if (_token == null) return;
      if (!_memberOk) await _ensureMember();
      final q = StringBuffer('/v1/envelopes?family=$_familyId');
      if (_cursorId != null) {
        q.write('&since_id=$_cursorId');
      } else if (_cursor != null) {
        q.write('&since=${Uri.encodeQueryComponent(_cursor!)}');
      }
      Map<String, dynamic> res;
      try {
        res = await _get(q.toString());
      } catch (e) {
        if (_isAuthError(e) && await _reissueDevice()) {
          res = await _get(q.toString());
        } else {
          rethrow;
        }
      }
      final envs = (res['envelopes'] as List?) ?? const [];
      if (envs.isNotEmpty) {
        DiagnosticsLog.instance.log(
            'RELAY', 'poll ${envs.length} env(s) since=${_cursorId ?? '-'}');
      }
      final me = await VeilidService.instance.myAddress();
      for (final raw in envs) {
        if (raw is! Map<String, dynamic>) continue;
        final id = raw['id'];
        final ts = raw['ts'] as String?;
        final ct = raw['ciphertext'] as String?;
        if (ct != null) await _handleEnvelope(ct, me);
        if (id is num) _cursorId = id.toInt();
        if (ts != null) _cursor = ts;
      }
      await _persistCursor();
    } catch (e) {
      DiagnosticsLog.instance.log('RELAY', 'poll failed: $e');
    } finally {
      _busy = false;
    }
  }

  /// Consumes one envelope. Failures are logged and skipped rather than
  /// retried, so one undecryptable envelope cannot block everything behind it.
  Future<void> _handleEnvelope(String ct, String me) async {
    try {
      final parts = ct.split(':');
      if (parts.length != 2) return;
      final inner = decryptTextAead(parts[1], _familyKey!, parts[0]);
      final map = jsonDecode(inner) as Map<String, dynamic>;

      // v2 envelopes wrap the original signed message, addressed to one
      // device. The signed payload is verified by VeilidService.
      if (map['type'] == 'relay-message') {
        final to = map['to'];
        if (to is String && to != me) return;
        final payload = map['payload'];
        if (payload is! Map<String, dynamic>) return;
        if (payload['from'] == me) return; // our own message
        await VeilidService.instance.acceptRelayedPayload(payload);
        return;
      }

      // Anything else (including the unsigned 2.3.21 receipt envelope) is
      // ignored: only signed payloads may mark a message delivered.
    } catch (e) {
      DiagnosticsLog.instance.log('RELAY', 'decrypt failed: $e');
    }
  }

  /// Publishes one already-signed message to [to] through the relay.
  ///
  /// [payloadJson] is kept verbatim so the receiver can run the same
  /// signature, freshness and replay checks as on the direct path.
  Future<bool> publishPayload(String to, String payloadJson) async {
    if (!_enabled || !configured || _token == null) return false;
    try {
      final from = await VeilidService.instance.myAddress();
      final ts = DateTime.now().toUtc().toIso8601String();
      final nonce = base64UrlEncode(
              List<int>.generate(16, (_) => Random.secure().nextInt(256)))
          .replaceAll('=', '');
      final inner = jsonEncode({
        'type': 'relay-message',
        'from': from,
        'to': to,
        'payload': jsonDecode(payloadJson),
        'ts': ts,
      });
      final iv = encrypt.IV.fromSecureRandom(12);
      final ct = '${iv.base64}:${encryptTextAead(inner, _familyKey!, iv)}';
      Future<void> post() => _post('/v1/envelopes', {
            'family': _familyId,
            'from': from,
            'ts': ts,
            'nonce': nonce,
            'ciphertext': ct,
            'signature': '',
          }, _authToken, timeout: const Duration(seconds: 10));
      try {
        await post();
      } catch (e) {
        if (!_isAuthError(e) || !await _reissueDevice()) rethrow;
        await post();
      }
      return true;
    } catch (e) {
      DiagnosticsLog.instance.log('RELAY', 'publish failed: $e');
      return false;
    }
  }

  Future<void> _persistCursor() async {
    final id = _cursorId;
    final fid = _familyId;
    if (id == null || fid == null) return;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setInt('${_cursorPref}_$fid', id);
  }

}
