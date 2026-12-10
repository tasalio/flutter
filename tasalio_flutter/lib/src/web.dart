import 'dart:async';
import 'dart:convert';
import 'dart:js_interop';
import 'dart:js_interop_unsafe';

import 'package:flutter/foundation.dart';

import 'data.dart';
import 'options.dart';

/// localStorage holds about 5 MB for the whole site: the queue takes at most 1 MiB of it.
const maxQueueBytes = 1 << 20;

Props about() {
  final out = <String, Object?>{r'$os': const {'android': 'Android', 'iOS': 'iOS', 'macOS': 'macOS', 'linux': 'Linux', 'windows': 'Windows'}[defaultTargetPlatform.name]};
  try {
    final display = PlatformDispatcher.instance.implicitView!.display;
    final size = display.size / display.devicePixelRatio;
    out[r'$device'] = size.shortestSide < 600 ? 'mobile' : 'desktop';
    out[r'$screen_width'] = size.width.round();
    out[r'$screen_height'] = size.height.round();
    out[r'$locale'] = PlatformDispatcher.instance.locale.toLanguageTag();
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

/// `fetch` that never follows a redirect, aborted at the deadline; small bodies use `keepalive` so they outlive the page.
({TasalioTransport send, void Function() close}) transport(int timeoutMs) {
  Future<TasalioReply> send(String method, Uri url, Map<String, String> headers, List<int> body) async {
    final abort = _new('AbortController');
    final timer = Timer(Duration(milliseconds: timeoutMs), () => abort.callMethod<JSAny?>('abort'.toJS));
    try {
      final init = JSObject()
        ..['method'] = method.toJS
        ..['headers'] = headers.jsify()
        ..['redirect'] = 'manual'.toJS
        ..['keepalive'] = (body.length < 60000).toJS
        ..['signal'] = abort['signal'];
      if (method != 'GET') init['body'] = Uint8List.fromList(body).toJS;
      final res = await globalContext.callMethod<JSPromise<JSObject>>('fetch'.toJS, url.toString().toJS, init).toDart;
      final redirected = (res['type'] as JSString).toDart == 'opaqueredirect';
      final h = res['headers'] as JSObject;
      return (
        status: redirected ? 307 : (res['status'] as JSNumber).toDartInt,
        headers: {
          for (final n in ['retry-after', 'x-ratelimit-categories']) n: ?h.callMethod<JSString?>('get'.toJS, n.toJS)?.toDart,
        },
        body: (await res.callMethod<JSPromise<JSString>>('text'.toJS).toDart).toDart,
      );
    } finally {
      timer.cancel();
    }
  }

  return (send: send, close: () {});
}

/// Identity in localStorage `tasalio`, the unsent queue in `tasalio_q`, written at most once a second.
class Store {
  Store._(this.kv, this.queue, this._log) {
    for (final (id, c, s) in queue) {
      _q[id] = (c, s);
    }
  }
  final Map<String, String> kv;
  final List<(String, String, String)> queue;
  final Log _log;
  final writable = true;
  final _q = <String, (String, String)>{};
  Timer? _timer;
  var _seq = 0;

  static JSObject get _ls => globalContext['localStorage'] as JSObject;

  static String? _get(String k) => _ls.callMethod<JSString?>('getItem'.toJS, k.toJS)?.toDart;

  void _set(String k, String? v) {
    try {
      v == null ? _ls.callMethod<JSAny?>('removeItem'.toJS, k.toJS) : _ls.callMethod<JSAny?>('setItem'.toJS, k.toJS, v.toJS);
    } catch (e) {
      _log.debug('storage could not be written: $e');
    }
  }

  static Future<Store> open(Future<String> Function() where, Log log) async {
    final kv = <String, String>{};
    final queue = <(String, String, String)>[];
    try {
      kv.addAll((jsonDecode(_get('tasalio') ?? '{}') as Map).map((k, v) => MapEntry('$k', '$v')));
      for (final item in jsonDecode(_get('tasalio_q') ?? '[]') as List) {
        final [String id, String c, String s] = item as List;
        queue.add((id, c, s));
      }
    } catch (_) {
      // unreadable storage starts afresh
    }
    return Store._(kv, queue, log);
  }

  void saveKv(Map<String, String> kv) => _set('tasalio', kv.isEmpty ? null : jsonEncode(kv));

  void _dirty() => _timer ??= Timer(const Duration(seconds: 1), settle);

  String? add(String c, String s) {
    final id = '${nowMs()}-${_seq++}';
    _q[id] = (c, s);
    _dirty();
    return id;
  }

  void remove(Iterable<String> ids) {
    ids.forEach(_q.remove);
    _dirty();
  }

  void clear() {
    _q.clear();
    _dirty();
  }

  Future<void> settle() async {
    _timer?.cancel();
    _timer = null;
    _set('tasalio_q', _q.isEmpty ? null : jsonEncode([for (final MapEntry(:key, :value) in _q.entries) [key, value.$1, value.$2]]));
  }

  Future<void> close() => settle();
}
