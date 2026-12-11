import 'dart:async';
import 'dart:convert';
import 'dart:js_interop';
import 'dart:js_interop_unsafe';

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';

import 'data.dart';
import 'options.dart';

Props about() {
  final out = <String, Object?>{r'$os': const {'android': 'Android', 'iOS': 'iOS', 'macOS': 'macOS', 'linux': 'Linux', 'windows': 'Windows'}[defaultTargetPlatform.name]};
  try {
    final display = WidgetsBinding.instance.platformDispatcher.implicitView!.display;
    final size = display.size / display.devicePixelRatio;
    out[r'$device'] = size.shortestSide < 600 ? 'mobile' : 'desktop';
    out[r'$screen_width'] = size.width.round();
    out[r'$screen_height'] = size.height.round();
    out[r'$locale'] = WidgetsBinding.instance.platformDispatcher.locale.toLanguageTag();
  } catch (_) {
    // no view yet
  }
  try {
    out[r'$timezone'] = ((globalContext['Intl'] as JSObject).callMethod<JSObject>('DateTimeFormat'.toJS).callMethod<JSObject>('resolvedOptions'.toJS)['timeZone'] as JSString?)?.toDart;
  } catch (_) {
    // no Intl time zone in this browser
  }
  out.removeWhere((_, v) => v == null);
  return out;
}

String? env(String name) => null;

String? bundleVersion() => null;

JSObject _new(String name, [JSAny? arg]) => (globalContext[name] as JSFunction).callAsConstructor<JSObject>(arg);

/// `CompressionStream` where the browser has it.
Future<List<int>?> compress(String body) async {
  if (!globalContext.has('CompressionStream')) return null;
  final stream = _new('Blob', [utf8.encode(body).toJS].toJS).callMethod<JSObject>('stream'.toJS).callMethod<JSObject>('pipeThrough'.toJS, _new('CompressionStream', 'gzip'.toJS));
  final buffer = await _new('Response', stream).callMethod<JSPromise<JSArrayBuffer>>('arrayBuffer'.toJS).toDart;
  return buffer.toDart.asUint8List();
}

/// A browser tells a reset connection from no network not at all, so only a request past its deadline counts.
bool cutShort(Object e) => e is TimeoutException;

/// `fetch` that never follows a redirect, aborted at the deadline; small bodies use `keepalive` so they outlive the
/// page, and the page's path and query never reach ingest as a referrer.
({TasalioTransport send, void Function() close}) transport(int timeoutMs) {
  Future<TasalioReply> send(String method, Uri url, Map<String, String> headers, List<int> body) async {
    final abort = _new('AbortController');
    final timer = Timer(Duration(milliseconds: timeoutMs), () => abort.callMethod<JSAny?>('abort'.toJS));
    try {
      final init = JSObject()
        ..['method'] = method.toJS
        ..['headers'] = headers.jsify()
        ..['redirect'] = 'manual'.toJS
        ..['referrerPolicy'] = 'strict-origin'.toJS
        ..['keepalive'] = (body.length < 60000).toJS
        ..['signal'] = abort['signal'];
      if (method != 'GET') init['body'] = Uint8List.fromList(body).toJS;
      final res = await globalContext.callMethod<JSPromise<JSObject>>('fetch'.toJS, url.toString().toJS, init).toDart;
      final redirected = (res['type'] as JSString).toDart == 'opaqueredirect';
      final h = res['headers'] as JSObject;
      return (
        status: redirected ? 307 : (res['status'] as JSNumber).toDartInt,
        headers: {
          for (final n in ['retry-after', 'x-ratelimit-categories', 'content-type']) n: ?h.callMethod<JSString?>('get'.toJS, n.toJS)?.toDart,
        },
        body: (await res.callMethod<JSPromise<JSString>>('text'.toJS).toDart).toDart,
      );
    } catch (_) {
      if (!timer.isActive) throw TimeoutException('ingest did not answer within ${timeoutMs}ms');
      rethrow;
    } finally {
      timer.cancel();
    }
  }

  return (send: send, close: () {});
}

/// A browser runs no other isolate.
void Function() watchErrors(Object isolate, void Function(Object error, StackTrace stack) report, void Function() ended) => () {};

Map<String, String> _parse(String? identity) => (jsonDecode(identity ?? '{}') as Map).map((k, v) => MapEntry('$k', '$v'));

/// Identity in localStorage `tasalio` and each unsent record under a key of its own, `tsl_q.<key and host>.<id>`,
/// so queueing writes one small value and leaves the rest alone. Every tab writes, so each writes only what it
/// changed, and hears what the others change.
class Store {
  Store._(this._tag, this.kv, this.queue, this.lost, this._log);
  final String _tag;
  final Map<String, String> kv;
  final List<(String, String, String)> queue;
  final bool lost;
  final Log _log;
  final writable = true;
  var _seq = 0;
  JSFunction? _listener;

  static JSObject get _ls => globalContext['localStorage'] as JSObject;

  static String? _get(String k) => _ls.callMethod<JSString?>('getItem'.toJS, k.toJS)?.toDart;

  bool _set(String k, String? v) {
    try {
      v == null ? _ls.callMethod<JSAny?>('removeItem'.toJS, k.toJS) : _ls.callMethod<JSAny?>('setItem'.toJS, k.toJS, v.toJS);
      return true;
    } catch (e) {
      _log.debug('storage could not be written: $e');
      return false;
    }
  }

  /// Null when the browser refuses localStorage: that is not an empty storage.
  static Future<Store?> open(Future<String> Function() where, String tag, Log log,
      {void Function()? onLost, void Function(Map<String, String> kv)? onChange}) async {
    final kv = <String, String>{};
    final queue = <(String, String, String)>[];
    var lost = false;
    final String? identity;
    final names = <String>[];
    try {
      identity = _get('tasalio');
      final n = (_ls['length'] as JSNumber).toDartInt;
      for (var i = 0; i < n; i++) {
        final k = _ls.callMethod<JSString?>('key'.toJS, i.toJS)?.toDart;
        if (k != null && k.startsWith('tsl_q.$tag.')) names.add(k);
      }
    } catch (e) {
      log.debug('storage cannot be read: $e');
      return null;
    }
    try {
      kv.addAll(_parse(identity));
    } catch (_) {
      lost = true;
    }
    final store = Store._(tag, kv, queue, lost, log);
    for (final k in names..sort()) {
      final s = _get(k);
      if (s != null) queue.add((k, k.substring(k.lastIndexOf('.') + 1), s));
    }
    // What 0.2 kept as one value moves to a key a record.
    try {
      for (final item in jsonDecode(_get('tasalio_q') ?? '[]') as List) {
        final [String _, String c, String s] = item as List;
        final id = store.add(c, s);
        if (id != null) queue.add((id, c, s));
      }
    } catch (_) {
      // an unreadable old queue is left behind
    }
    store._set('tasalio_q', null);
    if (onChange != null) {
      store._listener = ((JSObject e) {
        final key = (e['key'] as JSString?)?.toDart;
        if (key != null && key != 'tasalio') return;
        try {
          onChange(_parse((e['newValue'] as JSString?)?.toDart));
        } catch (_) {
          // another tab wrote something unreadable: this one keeps what it has
        }
      }).toJS;
      globalContext.callMethod<JSAny?>('addEventListener'.toJS, 'storage'.toJS, store._listener);
    }
    return store;
  }

  Future<bool> claim() async => true;

  /// Only the keys this tab [changed], over what is stored now: a tab that is behind never brings back a user who
  /// logged out or an identity that was opted out in another.
  void saveKv(Map<String, String> kv, Set<String> changed) {
    Map<String, String> stored;
    try {
      stored = _parse(_get('tasalio'));
    } catch (_) {
      stored = {};
    }
    for (final k in changed) {
      final v = kv[k];
      v == null ? stored.remove(k) : stored[k] = v;
    }
    _set('tasalio', stored.isEmpty ? null : jsonEncode(stored));
  }

  /// localStorage writes on the UI thread, so a record over 64 KiB stays in memory (spec section 27), as does
  /// one the quota refuses.
  String? add(String c, String s, {bool now = false}) {
    if (s.length > 65536 ~/ 3 && bytes(s) > 65536) return null;
    final id = 'tsl_q.$_tag.${nowMs().toString().padLeft(15, '0')}-${(_seq++).toString().padLeft(6, '0')}.$c';
    return _set(id, s) ? id : null;
  }

  void remove(Iterable<String> ids) {
    for (final id in ids) {
      _set(id, null);
    }
  }

  void clear() {
    try {
      final n = (_ls['length'] as JSNumber).toDartInt;
      remove([
        for (var i = 0; i < n; i++)
          if (_ls.callMethod<JSString?>('key'.toJS, i.toJS)?.toDart case final String k when k.startsWith('tsl_q.$_tag.')) k,
      ]);
    } catch (e) {
      _log.debug('storage could not be cleared: $e');
    }
  }

  Future<void> settle() async {}

  Future<void> close() async {
    if (_listener != null) globalContext.callMethod<JSAny?>('removeEventListener'.toJS, 'storage'.toJS, _listener);
  }
}

abstract final class TasalioHttpOverrides {
  static void install() {}
}
