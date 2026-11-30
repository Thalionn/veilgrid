import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:encrypt/encrypt.dart' as encrypt;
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

  String? _baseUrl;
  String? _familyId;
  String? _familyKey; // base64 32 bytes
  String? _token;
  String? _cursor;
  bool _enabled = false;
  bool _busy = false;
  Timer? _timer;
  StreamSubscription<Map<String, dynamic>>? _locSub;

  bool get enabled => _enabled;
  bool get configured => _baseUrl != null && _familyId != null && _familyKey != null;
  String? get familyId => _familyId;
  String? get baseUrl => _baseUrl;

  Future<void> load() async {
    final prefs = await SharedPreferences.getInstance();
    _enabled = prefs.getBool(_enabledPref) ?? false;
    final code = prefs.getString(_codePref);
    if (code != null && code.isNotEmpty) _applyCode(code);
    if (_enabled && configured) _start();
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

  void _applyCode(String code) {
    try {
      final padded = code.padRight((code.length + 3) ~/ 4 * 4, '=');
      final map = jsonDecode(utf8.decode(base64Url.decode(padded)));
      _baseUrl = map['u'] as String?;
      _familyId = map['f'] as String?;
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
    _locSub?.cancel();
    _locSub = null;
    _baseUrl = null;
    _familyId = null;
    _familyKey = null;
    _token = null;
    _cursor = null;
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove(_codePref);
    await prefs.remove(_enabledPref);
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
    final rnd = Random.secure();
    _familyKey = base64Encode(List<int>.generate(32, (_) => rnd.nextInt(256)));
    final prefs = await SharedPreferences.getInstance();
    final code = encodeCode();
    await prefs.setString(_codePref, code);
    await prefs.setBool(_enabledPref, true);
    _enabled = true;
    _start();
    DiagnosticsLog.instance.log('RELAY', 'family created ${_familyId!.substring(0, 8)}…');
    return code;
  }

  /// Join a family from an invite code (base URL is in the code).
  Future<void> join(String code) async {
    _applyCode(code.trim());
    if (!configured || _token == null) {
      throw StateError('Invalid relay invite code');
    }
    await _post('/v1/families/$_familyId/join',
        {'address': await VeilidService.instance.myAddress()}, _token);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_codePref, encodeCode());
    await prefs.setBool(_enabledPref, true);
    _enabled = true;
    _start();
    DiagnosticsLog.instance.log(
        'RELAY', 'joined family ${_familyId!.substring(0, 8)}…');
  }

  void _start() {
    _locSub ??= VeilidService.instance.locationUpdates.listen((loc) {
      final from = loc['from'];
      final nonce = loc['nonce'];
      if (from is String && nonce is String) {
        unawaited(sendReceipt(from, nonce));
      }
    });
    _timer?.cancel();
    _timer = Timer.periodic(const Duration(seconds: 60), (_) => poll());
    unawaited(poll());
  }


  Future<Map<String, dynamic>> _post(
      String path, Map<String, dynamic> body, String? token) async {
    final res = await http
        .post(Uri.parse('$_baseUrl$path'),
            headers: {
              'Content-Type': 'application/json',
              if (token != null) 'Authorization': 'Bearer $token',
            },
            body: jsonEncode(body))
        .timeout(const Duration(seconds: 20));
    if (res.statusCode >= 400) {
      throw StateError('relay $path ${res.statusCode}: ${res.body}');
    }
    if (res.body.isEmpty) return const {};
    return jsonDecode(res.body) as Map<String, dynamic>;
  }

  Future<Map<String, dynamic>> _get(String path) async {
    final res = await http.get(Uri.parse('$_baseUrl$path'), headers: {
      if (_token != null) 'Authorization': 'Bearer $_token',
    }).timeout(const Duration(seconds: 20));
    if (res.statusCode >= 400) {
      throw StateError('relay $path ${res.statusCode}: ${res.body}');
    }
    return jsonDecode(res.body) as Map<String, dynamic>;
  }

  Future<void> poll() async {
    if (!_enabled || !configured || _busy) return;
    _busy = true;
    try {
      if (_token == null) return;
      final q = StringBuffer('/v1/envelopes?family=$_familyId');
      if (_cursor != null) q.write('&since=${Uri.encodeQueryComponent(_cursor!)}');
      final res = await _get(q.toString());
      final envs = (res['envelopes'] as List?) ?? const [];
      final me = await VeilidService.instance.myAddress();
      for (final raw in envs) {
        if (raw is! Map<String, dynamic>) continue;
        final ts = raw['ts'] as String?;
        final ct = raw['ciphertext'] as String?;
        if (ct == null) continue;
        _cursor = ts;
        try {
          final parts = ct.split(':');
          if (parts.length != 2) continue;
          final inner = decryptTextAead(parts[1], _familyKey!, parts[0]);
          final map = jsonDecode(inner) as Map<String, dynamic>;
          if (map['from'] == me) continue; // our own envelope
          if (map['type'] == 'receipt') {
            final from = map['from'] as String?;
            final ref = map['ref'] as String?;
            if (from != null && ref != null) {
              VeilidService.instance.markDelivered(from, ref);
              DiagnosticsLog.instance.log(
                  'RELAY', 'receipt from ${from.split(':').last.substring(0, 6)}…');
            }
          }
        } catch (e) {
          DiagnosticsLog.instance.log('RELAY', 'decrypt failed: $e');
        }
      }
    } catch (e) {
      DiagnosticsLog.instance.log('RELAY', 'poll failed: $e');
    } finally {
      _busy = false;
    }
  }

  /// Send a receipt for a location we accepted, E2E encrypted.
  Future<void> sendReceipt(String to, String ref) async {
    if (!_enabled || !configured || ref.isEmpty) return;
    try {
      if (_token == null) return;
      final from = await VeilidService.instance.myAddress();
      final ts = DateTime.now().toUtc().toIso8601String();
      final nonce = base64UrlEncode(
          List<int>.generate(16, (_) => Random.secure().nextInt(256)))
          .replaceAll('=', '');
      final inner = jsonEncode({
        'type': 'receipt',
        'from': from,
        'to': to,
        'ref': ref,
        'ts': ts,
        'nonce': nonce,
      });
      final iv = encrypt.IV.fromSecureRandom(12);
      final ct = '${iv.base64}:${encryptTextAead(inner, _familyKey!, iv)}';
      await _post('/v1/envelopes', {
        'family': _familyId,
        'from': from,
        'ts': ts,
        'nonce': nonce,
        'ciphertext': ct,
        'signature': '',
      }, _token);
      DiagnosticsLog.instance.log('RELAY', 'receipt sent');
    } catch (e) {
      DiagnosticsLog.instance.log('RELAY', 'receipt send failed: $e');
    }
  }
}
