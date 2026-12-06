import 'dart:async';
import 'dart:convert';
import 'dart:ui' show DartPluginRegistrant, RootIsolateToken;

import 'package:flutter/widgets.dart';

import 'log.dart';
import 'wire.dart';

/// An untrusted push payload. Never navigate, evaluate code or authenticate from it.
final class ValencePushMessage {
  /// Creates metadata for the bridge. Images are metadata, never fetched by Dart.
  ///
  /// [hasNotification] is required because `false` is the permissive answer: it is what makes
  /// [isSyncHint] accept a payload and run a sync. Core used to derive it itself from the provider's
  /// envelope, but §6.4 now invites a host to supply its own transport, and a default would let one that
  /// never thought about the field turn every notification carrying `{"valence":"sync"}` into a sync.
  /// A transport states the fact; it does not get to omit it.
  const ValencePushMessage({
    required this.hasNotification,
    this.id,
    this.data = const {},
    this.title,
    this.body,
    this.image,
  });

  /// Whether the native envelope contains a notification, even with empty text.
  /// Used only for exact data-only sync hints; never sent over the bridge.
  final bool hasNotification;

  /// Provider message id; may be absent.
  final String? id;

  /// Untrusted application data, not a command except for the exact sync hint.
  final Map<String, dynamic> data;

  /// Notification title, if any.
  final String? title;

  /// Notification body, if any.
  final String? body;

  /// Optional image metadata. Only HTTPS image URLs are exposed.
  final String? image;

  /// The schema-12 wire record.
  Map<String, Object?> toJson() {
    final uri = image == null ? null : Uri.tryParse(image!);
    return {
      'id': id,
      'data': data,
      'title': title,
      'body': body,
      'image':
          uri?.scheme == 'https' && uri!.host.isNotEmpty && uri.userInfo.isEmpty
          ? image
          : null,
    };
  }
}

/// Provider-neutral transport; Firebase lives in the opt-in valence_push package.
abstract interface class ValencePushTransport {
  /// Foreground delivery only.
  Stream<ValencePushMessage> get received;

  /// Notification taps that resume an existing process.
  Stream<ValencePushMessage> get tapped;

  /// Rotated FCM registration tokens.
  Stream<String> get tokens;

  /// The notification that started a fresh process, if any.
  Future<ValencePushMessage?> initial();

  /// Current settings, or a user-facing permission request when requested.
  Future<String> permission({required bool request});

  /// FCM registration token, also on iOS. Null before APNs registration.
  Future<String?> token();
}

/// Opt-in remote push, contracts §6.4. Supply a store-configured transport.
///
/// This object subscribes and captures the initial tap without requesting permission
/// or fetching a registration token during offline startup. Call [dispose] when the
/// host is permanently discarded. Background callbacks use [handleBackground],
/// never a UI runtime or this instance.
final class ValencePush {
  /// Creates a push service with an explicit native transport.
  ValencePush({required this._transport, this._log = defaultValenceLogger});

  final ValencePushTransport _transport;
  final ValenceLogger _log;
  final List<StreamSubscription<dynamic>> _subscriptions = [];
  ValencePushMessage? _pendingTap;
  bool _pendingIsLaunch = false;
  bool _live = false;
  bool _started = false;
  bool _disposed = false;
  bool _tapDuringStart = false;
  Future<void>? _starting;
  void Function(String)? _emit;
  Future<void> Function()? _sync;

  /// Captures OS events. Does not contact Firebase for a token or prompt the user.
  /// Calling it twice attaches no duplicate listeners.
  Future<void> start({
    required void Function(String) emit,
    required Future<void> Function() sync,
  }) {
    if (_disposed) throw StateError('push was disposed');
    if (_started) return _starting!;
    _started = true;
    _emit = emit;
    _sync = sync;
    return _starting = _start();
  }

  Future<void> _start() async {
    void onError(Object _) => _log('push: platform event unavailable');
    _subscriptions.add(
      _transport.received.listen((message) {
        _event('push.received', {'message': message.toJson()});
        if (isSyncHint(
          message.data,
          hasNotification: message.hasNotification,
        )) {
          unawaited(_runSync());
        }
      }, onError: onError),
    );
    _subscriptions.add(
      _transport.tapped.listen((message) {
        _tapDuringStart = true;
        _tap(message);
      }, onError: onError),
    );
    _subscriptions.add(
      _transport.tokens.listen((token) {
        _event('push.tokenChanged', {'token': token});
      }, onError: onError),
    );
    try {
      final message = await _transport.initial();
      if (!_disposed && !_tapDuringStart && message != null) {
        _tap(message);
        _pendingIsLaunch = _pendingTap != null;
      }
    } catch (_) {
      _log('push: initial notification unavailable');
    }
  }

  Future<void> _runSync() async {
    try {
      await _sync?.call();
    } catch (_) {
      // Do not expose push contents, tokens, or a native request error to logs.
      _log('push: sync hint failed; normal sync will retry');
    }
  }

  void _tap(ValencePushMessage message) {
    final record = message;
    if (!_fits('push.tapped', {'message': record.toJson()})) return;
    if (_live) {
      _event('push.tapped', {'message': record.toJson()});
    } else {
      // ponytail: retain only the latest pre-subscription tap, not a durable inbox.
      _pendingTap = record;
      _pendingIsLaunch = false;
    }
  }

  bool _fits(String name, Map<String, Object?> payload) {
    try {
      if (utf8.encode(eventScript(name, payload)).length <= maxMessageBytes) {
        return true;
      }
    } catch (_) {
      // Reject non-JSON transport data as well as oversized envelopes.
    }
    _log('push: invalid or oversized event dropped');
    return false;
  }

  void _event(String name, Map<String, Object?> payload) {
    if (!_disposed && _fits(name, payload)) {
      _emit?.call(eventScript(name, payload));
    }
  }

  /// Whether a launch tap is waiting for the page to drain it (§4.8).
  ///
  /// Read, never consumed, and it does not await [_starting] or set [_live]: the host asks between
  /// `Valence.open` — which awaits `start` — and the first page load, to decide whether a restored
  /// route is still the destination the user asked for.
  bool get hasInitial => _pendingTap != null;

  /// Called with the launch tap's identity when the page drains it (§4.8).
  void Function(String identity)? onLaunchDelivered;

  /// The pending tap's identity if it came from the message that started the process, else null.
  ///
  /// Only a launch tap can be the stale one Android replays into a restored task; a tap that resumed
  /// this process is new by definition.
  String? get launchIdentity =>
      _pendingIsLaunch ? _identity(_pendingTap!) : null;

  // The platform channel does not promise data-key order across processes, so sort it.
  static String _identity(ValencePushMessage message) => jsonEncode({
    ...message.toJson(),
    'data': {
      for (final key in message.data.keys.toList()..sort())
        key: message.data[key],
    },
  });

  /// Drops the launch tap a previous process in this task already delivered (§4.8).
  void discardLaunch() {
    if (!_pendingIsLaunch) return;
    _pendingTap = null;
    _pendingIsLaunch = false;
  }

  /// Consumes the initial tap after subscriptions have been installed by the page.
  Future<ValencePushMessage?> initial() async {
    await _starting;
    _live = true;
    final result = _pendingTap;
    if (result != null && _pendingIsLaunch) {
      onLaunchDelivered?.call(_identity(result));
    }
    _pendingTap = null;
    _pendingIsLaunch = false;
    return result;
  }

  /// Permission inspection never prompts; requests happen only on explicit opt-in.
  Future<String> permission({bool request = false}) =>
      _transport.permission(request: request);

  /// Registration token, never the R1 login token. No automatic backend upload.
  Future<String?> token() async {
    final status = await permission();
    if (status != 'authorized' && status != 'provisional') return null;
    return _transport.token();
  }

  /// The only accepted remote command: an exact data-only sync hint.
  static bool isSyncHint(
    Map<String, dynamic> data, {
    required bool hasNotification,
  }) => !hasNotification && data.length == 1 && data['valence'] == 'sync';

  /// Runs in the app's top-level Firebase background callback. Never opens a UI
  /// runtime, starts a server, consumes a trial, or trusts payload-supplied config.
  static Future<void> handleBackground(
    Map<String, dynamic> data, {
    required bool hasNotification,
    required Future<void> Function() sync,
  }) async {
    if (!isSyncHint(data, hasNotification: hasNotification)) return;
    WidgetsFlutterBinding.ensureInitialized();
    if (RootIsolateToken.instance == null) {
      DartPluginRegistrant.ensureInitialized();
    }
    await sync();
  }

  /// Stops subscriptions. Does not delete the provider registration or any data.
  Future<void> dispose() async {
    _disposed = true;
    _pendingTap = null;
    _emit = null;
    _sync = null;
    for (final subscription in _subscriptions) {
      await subscription.cancel();
    }
    _subscriptions.clear();
  }
}
