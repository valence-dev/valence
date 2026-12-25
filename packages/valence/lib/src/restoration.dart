import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter/services.dart';

import 'server.dart';
import 'wire.dart';

/// Task-local UI state (contracts §4.8). Never written to the app's database.
final class ValenceRestoration extends ChangeNotifier {
  int? _seq;
  String _route = '/';
  String? _json;
  String? _account;
  int _accountRevision = 0;
  List<String> _delivered = const [];

  /// Records that the page drained a launch link or tap, so a task the OS later restores with the same
  /// launch intent does not deliver it again (§4.8). Only a SHA-256 of [identity] is kept: a link can
  /// carry an auth code, and the OS stores this envelope outside the app's control.
  void markDelivered(String identity) {
    final fingerprint = sha256.convert(utf8.encode(identity)).toString();
    if (_delivered.contains(fingerprint)) return;
    // ponytail: the newest 8; a task has one launch intent, so more is only defence in depth.
    final next = [..._delivered, fingerprint];
    _delivered = next.sublist(next.length > 8 ? next.length - 8 : 0);
    notifyListeners();
  }

  /// Whether a previous process in this task already delivered [identity] to its page.
  bool wasDelivered(String identity) =>
      _delivered.contains(sha256.convert(utf8.encode(identity)).toString());

  /// Invalidates route captures that began before an account change.
  int get accountRevision => _accountRevision;

  /// Discards an untrusted snapshot when its native account cannot be checked.
  void clear() {
    _accountRevision++;
    _account = null;
    _route = '/';
    _json = null;
    notifyListeners();
  }

  /// Binds the snapshot to the native account, never its bearer token.
  /// First-account adoption retains the live draft; restored mismatches never do.
  void bindAccount(String? account, {bool adopt = false}) {
    final fingerprint = account == null
        ? null
        : sha256.convert(utf8.encode(account)).toString();
    if (_account == fingerprint) return;
    _accountRevision++;
    _account = fingerprint;
    if (!adopt) {
      _route = '/';
      _json = null;
    }
    notifyListeners();
  }

  /// Current safe path, query and fragment, without any origin.
  String get route => _route;

  /// Latest saved blob, decoded afresh so callers cannot mutate the snapshot.
  Object? restore() => _json == null ? null : jsonDecode(_json!);

  /// Rejects oversize JSON before replacing the previous state.
  void save(Object? value) {
    final encoded = value == null ? null : jsonEncode(value);
    if (encoded != null && utf8.encode(encoded).length > 65536) {
      throw const BridgeError(
        BridgeErrorCode.params,
        'state.save exceeds 65536 UTF-8 bytes',
      );
    }
    _json = encoded;
    notifyListeners();
  }

  /// Drops the restored route, and only the route, for a launch that carries its own destination.
  ///
  /// The blob stays: a half-finished draft is the user's work, and nothing about tapping a reminder
  /// says to throw it away. What the tap does say is where to go, which makes the saved route a stale
  /// third answer to a question §6.3 already gives the page two (§4.8).
  void preemptRoute() {
    if (_route == '/') return;
    _route = '/';
    notifyListeners();
  }

  /// Drops UI state across an update/rollback, while leaving OTA state untouched.
  void activate(int seq) {
    if (_seq == seq) return;
    _seq = seq;
    _route = '/';
    _json = null;
    notifyListeners();
  }

  /// Accepts a route only after checking the current loopback origin.
  void observe(String url, String origin) {
    final uri = Uri.tryParse(url);
    final base = Uri.tryParse(origin);
    if (uri == null ||
        base == null ||
        !const {'http', 'https'}.contains(uri.scheme) ||
        !const {'http', 'https'}.contains(base.scheme) ||
        uri.origin != base.origin ||
        uri.userInfo.isNotEmpty) {
      return;
    }
    final route =
        '${uri.path}${uri.hasQuery ? '?${uri.query}' : ''}${uri.hasFragment ? '#${uri.fragment}' : ''}';
    if (!safeRoute(route) || route == _route) return;
    _route = route;
    notifyListeners();
  }

  /// A restored route must never reach host files or choose another origin.
  static bool safeRoute(String route) {
    if (utf8.encode(route).length > 4096 ||
        !route.startsWith('/') ||
        route.startsWith('//')) {
      return false;
    }
    try {
      final full = Uri.decodeComponent(route);
      if (full.contains('\\') || full.runes.any((c) => c < 32 || c == 127)) {
        return false;
      }
      final uri = Uri.parse(route);
      if (uri.hasScheme || uri.hasAuthority) return false;
      final decoded = Uri.decodeComponent(route.split(RegExp(r'[?#]')).first);
      if (decoded.startsWith('//') ||
          decoded.contains('\\') ||
          decoded.contains('%') ||
          decoded.runes.any((c) => c < 32 || c == 127)) {
        return false;
      }
      final segments = decoded.split('/');
      if (segments.any((s) => s == '.' || s == '..') ||
          segments.contains('_host')) {
        return false;
      }
      return normaliseRequestPath(decoded) != null;
    } on FormatException {
      return false;
    }
  }

  /// Internal OS restoration envelope. The origin and nonce are never included.
  String snapshot() => jsonEncode({
    'seq': _seq,
    'route': _route,
    'json': _json,
    'account': _account,
    if (_delivered.isNotEmpty) 'delivered': _delivered,
  });

  /// Validates OS data as untrusted input before it can influence navigation.
  ///
  /// [initial] is false for a replacement envelope handed to a scope that is
  /// already running. That path never reaches `prepareRestoration` again, so the
  /// envelope must carry the account and the bundle sequence startup already
  /// checked; anything else is another account's draft or an older bundle's blob,
  /// and is dropped instead of being served through `state.restore`.
  void hydrate(String? snapshot, {bool initial = true}) {
    final envelope = _decode(snapshot);
    if (!initial) {
      if (envelope == null ||
          envelope.seq != _seq ||
          envelope.account != _account) {
        return;
      }
      if (envelope.route == _route && envelope.json == _json) return;
      _route = envelope.route;
      _json = envelope.json;
      notifyListeners();
      return;
    }
    _seq = envelope?.seq;
    _route = envelope?.route ?? '/';
    _json = envelope?.json;
    _account = envelope?.account;
    _delivered = envelope?.delivered ?? const [];
  }

  /// Strict decoding of one OS envelope; null for anything that fails a check,
  /// which a first restoration turns into an empty task.
  static ({
    int seq,
    String route,
    String? json,
    String? account,
    List<String> delivered,
  })?
  _decode(String? snapshot) {
    if (snapshot == null || utf8.encode(snapshot).length > 450000) return null;
    try {
      final data = jsonDecode(snapshot);
      if (data is! Map<String, dynamic> ||
          data['seq'] is! int ||
          data['route'] is! String ||
          !safeRoute(data['route'] as String)) {
        return null;
      }
      final blob = data['json'];
      final account = data['account'];
      if (account != null &&
          (account is! String ||
              !RegExp(r'^[0-9a-f]{64}$').hasMatch(account))) {
        return null;
      }
      if (blob != null &&
          (blob is! String || utf8.encode(blob).length > 65536)) {
        return null;
      }
      if (blob != null) jsonDecode(blob as String);
      final delivered = data.containsKey('delivered')
          ? data['delivered']
          : const <Object?>[];
      if (delivered is! List ||
          delivered.length > 8 ||
          delivered.any(
            (f) => f is! String || !RegExp(r'^[0-9a-f]{64}$').hasMatch(f),
          )) {
        return null;
      }
      return (
        seq: data['seq'] as int,
        route: data['route'] as String,
        json: blob as String?,
        account: account as String?,
        delivered: List<String>.unmodifiable(delivered),
      );
    } on FormatException {
      // Corrupt or obsolete restoration data starts fresh.
      return null;
    }
  }
}

/// Bridges the task-local model to Flutter's native restoration bucket.
class ValenceRestorationScope extends StatefulWidget {
  /// Internal host wiring; [onReady] runs after OS data has arrived.
  const ValenceRestorationScope({
    required this.model,
    required this.onReady,
    required this.child,
    super.key,
  });

  /// The runtime's UI model.
  final ValenceRestoration model;

  /// Starts the host once restoration is available.
  final VoidCallback onReady;

  /// The host content.
  final Widget child;

  @override
  State<ValenceRestorationScope> createState() =>
      _ValenceRestorationScopeState();
}

class _ValenceRestorationScopeState extends State<ValenceRestorationScope>
    with RestorationMixin {
  final _snapshot = RestorableStringN(null);
  @override
  String get restorationId => 'page';

  @override
  void restoreState(RestorationBucket? oldBucket, bool initialRestore) {
    registerForRestoration(_snapshot, 'snapshot');
    widget.model.hydrate(_snapshot.value, initial: initialRestore);
    if (initialRestore) {
      widget.model.addListener(_save);
      widget.onReady();
    } else {
      // A refused replacement envelope must not be left in the OS bucket.
      _save();
    }
  }

  void _save() {
    _snapshot.value = widget.model.snapshot();
    // A platform WebView update need not schedule a Flutter frame.
    ServicesBinding.instance.restorationManager.flushData();
  }

  @override
  void dispose() {
    widget.model.removeListener(_save);
    _snapshot.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => widget.child;
}
