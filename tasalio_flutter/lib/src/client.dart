import 'dart:async';
import 'dart:convert';
import 'dart:isolate';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:path_provider/path_provider.dart';

import 'data.dart';
import 'options.dart';
import 'platform.dart';
import 'queue.dart' hide Route;
import 'stack.dart';
import 'version.dart';

const lib = 'tasalio-flutter';
const _userAgent = '$lib/$sdkVersion';
const _envRelease = String.fromEnvironment('TASALIO_RELEASE');
const _buildName = String.fromEnvironment('FLUTTER_BUILD_NAME');
const _buildNumber = String.fromEnvironment('FLUTTER_BUILD_NUMBER');
const _envTracesRate = String.fromEnvironment('TASALIO_TRACES_SAMPLE_RATE');
const _scopeKey = #tasalio.scope;

/// Spec section 23's hosting and CI variables, for an app that can read its environment (desktop, tests).
const _releaseVars = [
  'TASALIO_RELEASE', 'VERCEL_GIT_COMMIT_SHA', 'CF_PAGES_COMMIT_SHA', 'RENDER_GIT_COMMIT', 'RAILWAY_GIT_COMMIT_SHA', //
  'HEROKU_SLUG_COMMIT', 'HEROKU_BUILD_COMMIT', 'SOURCE_VERSION', 'GITHUB_SHA', 'CI_MERGE_REQUEST_SOURCE_BRANCH_SHA', 'CI_COMMIT_SHA',
  'BITBUCKET_COMMIT', 'CIRCLE_SHA1', 'BUILD_SOURCEVERSION', 'CODEBUILD_RESOLVED_SOURCE_VERSION', 'AWS_COMMIT_ID', 'BUILDKITE_COMMIT',
  'DRONE_COMMIT_SHA', 'SEMAPHORE_GIT_SHA', 'CIRRUS_CHANGE_IN_REPO', 'CM_COMMIT', 'GIT_CLONE_COMMIT_HASH', 'TRAVIS_PULL_REQUEST_SHA',
  'COMMIT_REF', 'GIT_COMMIT', 'BUILD_VCS_NUMBER',
];

/// The pubspec's `<version>+<build number>`, compiled in, else a Linux bundle's.
String? _build() => _buildName.isEmpty ? bundleVersion() : (_buildNumber.isEmpty ? _buildName : '$_buildName+$_buildNumber');

/// The `release` option, `TASALIO_RELEASE`, the build's own `<version>+<build number>`, then the environment.
String? detectRelease(String? given) {
  String? usable(String? v, [String name = '']) {
    final t = v?.trim() ?? '';
    return t.isEmpty || t == name || t == '\$$name' ? null : t;
  }

  return usable(given) ??
      usable(_envRelease) ??
      _build() ??
      [for (final k in _releaseVars) usable(env(k), k)].nonNulls.firstOrNull;
}

typedef _Trace = ({String id, String span, bool sampled, String? state});

/// A named piece of setup that may return its teardown (spec section 13).
class TasalioIntegration {
  const TasalioIntegration(this.name, this.setup);
  final String name;
  final void Function()? Function(TasalioClient client) setup;

  /// `FlutterError.onError` and `PlatformDispatcher.onError`, chained to the handlers already there.
  factory TasalioIntegration.errors() => TasalioIntegration('errors', (c) => c._errorHandlers());

  /// `$app_open` and `$app_background`; going to the background saves and sends the queue.
  factory TasalioIntegration.lifecycle() => TasalioIntegration('lifecycle', (c) => c._lifecycle());
}

/// Tags, context and breadcrumbs for errors. `withScope` hands out a copy that lasts for its callback,
/// asynchronous parts included.
class TasalioScope {
  TasalioScope._(this._c);
  final TasalioClient _c;
  var _tags = <String, String>{};
  var _context = <String, Object?>{};
  var _crumbs = <Props>[];

  TasalioScope _copy() => TasalioScope._(_c)
    .._tags = {..._tags}
    .._context = {..._context}
    .._crumbs = [..._crumbs];

  void setTag(String key, Object value) => _c._guard('setTag', () {
        final v = tagValue(value);
        if (key.isEmpty || v == null) return _c._log.warn('setTag takes a key and a scalar value; ignored');
        if (!_tags.containsKey(key) && _tags.length >= maxTags) return _c._log.warn('at most $maxTags tags; "$key" was ignored');
        _tags[cut(key, 32)] = sensitive(key, _c._redact) ? filtered : v;
      });

  void setTags(Map<String, Object> tags) => _c._guard('setTags', () => tags.forEach(setTag));

  /// `null` removes the entry.
  void setContext(String name, Object? value) => _c._guard('setContext', () {
        if (name.isEmpty) return _c._log.warn('setContext takes a name; ignored');
        if (value == null) {
          _context.remove(name);
        } else {
          _context[cut(name, 255)] = cleanValue(name, value, _c._redact);
        }
      });

  void addBreadcrumb({String? message, String category = 'manual', String? level, String? type, Map<String, Object?>? data}) =>
      _c._guard('addBreadcrumb', () {
        Props? crumb = {
          'timestamp': iso(),
          'category': cut(category, 64),
          if (message != null) 'message': cut(message, 1024),
          'level': ?level,
          'type': ?type,
          if (data != null) 'data': clean({...data, if (data['url'] case final String url) 'url': reduceUrl(url)}, _c._redact, string: 1024),
        };
        final hook = _c._o.beforeBreadcrumb;
        if (hook != null) crumb = hook(crumb);
        if (crumb == null) return;
        _crumbs.add(crumb);
        if (_crumbs.length > maxBreadcrumbs) _crumbs.removeRange(0, _crumbs.length - maxBreadcrumbs);
        _c._emit('breadcrumb', crumb);
      });
}

/// One app's client: identity, consent and the unsent queue kept in a file in the app's support folder,
/// read once at start; calls made before that run as soon as it is read. Nothing here throws into the app.
class TasalioClient {
  TasalioClient._(this._o, [this._previous]) {
    _log = Log(_o.logger ?? defaultLogger, _o.debug);
    _redact = _o.redactedKeys;
    _errorRate = _rate(_o.errorSampleRate, 'errorSampleRate');
    _eventRate = _rate(_o.eventSampleRate, 'eventSampleRate');
    _tracesRate = _rate(_o.tracesSampleRate ?? double.tryParse(_envTracesRate), 'tracesSampleRate');
    _app = (include: _o.inAppPackages.toSet(), exclude: _o.inAppExcludes.toSet());
    _trace = _newTrace();
    final key = _o.key ?? '';
    if (!_o.enabled) return;
    if (key.isEmpty) {
      _log.error('no key was given (option `key` or --dart-define=TASALIO_KEY), so nothing is sent');
      return;
    }
    if (key.contains('_sk_')) {
      _log.error('a secret key (tsl_sk_) must never be shipped in an app; nothing is sent. Use the public key, tsl_pk_');
      return;
    }
    _d = Dispatcher(send: _send, log: _log, maxQueueSize: _o.maxQueueSize, maxBytes: maxQueueBytes, added: _stored, removed: _unstored);
    _waiting = [];
    _info = {...?_guard('device context', about), ...appVersion(_build())};
    _release = _guard<String?>('release', () => detectRelease(_o.release));
    _d!.context = jsonEncode({r'$lib': lib, r'$lib_version': sdkVersion, r'$spec': specVersion, r'$environment': _o.environment, r'$release': ?_release});
    // The error handlers go in before anything waits, so an error while storage is read is still caught.
    if (_o.defaultIntegrations) use(TasalioIntegration.errors());
    ready = _start();
  }

  final TasalioOptions _o;

  /// The client this one replaces, still closing: its storage is let go before this one reads it.
  final Future<bool>? _previous;
  late final Log _log;
  late final _net = _o.transport != null ? (send: _o.transport!, close: () {}) : transport(_o.requestTimeoutMs);
  late final List<String> _redact;
  late final InApp _app;
  late double _errorRate, _eventRate, _tracesRate;
  late bool _errors = _o.errors, _events = _o.events;
  late final String _host = _o.host.replaceFirst(RegExp(r'/+$'), '');
  late final TasalioScope _page = TasalioScope._(this);
  late _Trace _trace;
  Dispatcher? _d;
  List<void Function()>? _waiting;
  final _go = Completer<void>();
  Future<bool>? _closing;
  String? _release;
  Props _info = {};
  String? _screen;
  String? _user;
  final Props _props = {};
  TasalioConsent _consent = TasalioConsent.granted;
  var _open = false;
  Store? _store;
  final _kv = <String, String>{};
  String? _ses;
  Timer? _saveTimer;
  final _seen = Expando<bool>();
  final _recent = <String, int>{};
  final _teardowns = <String, void Function()?>{};
  final _listeners = <String, List<void Function(Object?)>>{};
  final _watching = <void Function()>{};

  /// An error raised while one is reported, by a hook or a listener, is not reported: it would recurse.
  var _reporting = false;

  /// Completes once storage is read and remote config has answered or failed.
  Future<void> ready = Future.value();

  double _rate(double? v, String name) {
    if (v == null || (v >= 0 && v <= 1)) return v ?? 1;
    _log.warn('option "$name" must be from 0 to 1; the default 1 is used');
    return 1;
  }

  /// Each step stands alone: one that fails costs its own part and never the error handlers.
  Future<void> _start() async {
    await _previous;
    if (_o.persistence == TasalioPersistence.storage) {
      try {
        final store = _store = await Store.open(Tasalio.storageDirectory, _log);
        _kv.addAll(store.kv);
      } catch (e) {
        _log.debug('storage could not be opened, so this launch keeps everything in memory: $e');
      }
    }
    _guard('consent', () => _begin(_kv['tsl_consent']));
    for (final i in [if (_o.defaultIntegrations) TasalioIntegration.lifecycle(), ..._o.integrations]) {
      use(i);
    }
    final calls = _waiting ?? const [];
    _waiting = null;
    _go.complete();
    for (final fn in calls) {
      _guard('a call made before start', fn);
    }
    await _config();
  }

  Future<void> _config() async {
    Object? body;
    try {
      final headers = {'Authorization': 'Bearer ${_o.key}', if (!kIsWeb) 'User-Agent': _userAgent};
      final res = await _net.send('GET', Uri.parse('$_host/v1/config'), headers, const []).timeout(Duration(milliseconds: _o.requestTimeoutMs));
      if (res.status == 200) body = jsonDecode(res.body);
    } catch (_) {
      // the local options stand
    }
    final b = body;
    if (b is Map) _guard('remote config', () => _apply(b));
  }

  /// The server turns things down or fills what the code left unset; it never raises what the code set (spec section 22).
  void _apply(Map body) {
    final d = _d;
    if (d == null) return;
    final floor = body['min_sdk_version'];
    final wanted = floor is Map ? str(floor[lib] ?? '') : '';
    final off = body['enabled'] == false;
    if (off || (wanted.isNotEmpty && _newer(wanted, sdkVersion))) {
      if (!off) _log.warn('this SDK ($lib $sdkVersion) is below the project\'s minimum version $wanted and sends nothing; please upgrade');
      for (final r in d.routes) {
        r.q.clear();
      }
      d.stopped = true;
      d.dispose();
      _d = null;
      _dirty();
      return;
    }
    final services = body['services'] is Map ? body['services'] as Map : const {};
    if (services['events'] == false) {
      _events = false;
      d.remove(d.route('event').q.where((e) => e.c == 'event').toList());
    }
    if (services['errors'] == false) {
      _errors = false;
      d.remove(d.route('error').q.toList());
    }
    double rate(String key, double? given, double current) {
      final v = body[key];
      return v is num && v >= 0 && v <= 1 ? (given == null ? v.toDouble() : min(v.toDouble(), current)) : current;
    }

    _eventRate = rate('event_sample_rate', _o.eventSampleRate, _eventRate);
    _errorRate = rate('error_sample_rate', _o.errorSampleRate, _errorRate);
    _tracesRate = rate('traces_sample_rate', _o.tracesSampleRate, _tracesRate);
    _emit('config', body);
  }

  static bool _newer(String want, String have) {
    List<int> parts(String v) => v.split(RegExp(r'[.\-+]')).map((p) => int.tryParse(p) ?? 0).toList()..addAll([0, 0, 0]);
    final a = parts(want), b = parts(have);
    for (var i = 0; i < 3; i++) {
      if (a[i] != b[i]) return a[i] > b[i];
    }
    return false;
  }

  Future<Reply> _send(String path, String body, bool zip) async {
    try {
      Future<TasalioReply> post() async {
        final zipped = zip && body.length >= 1024 ? await compress(body) : null;
        final headers = {
          'Content-Type': 'application/json',
          'Authorization': 'Bearer ${_o.key}',
          if (!kIsWeb) 'User-Agent': _userAgent,
          if (zipped != null) 'Content-Encoding': 'gzip',
        };
        return _net.send('POST', Uri.parse('$_host$path'), headers, zipped ?? utf8.encode(body));
      }

      final res = await post().timeout(Duration(milliseconds: _o.requestTimeoutMs));
      Object? json;
      try {
        json = res.body.isEmpty ? null : jsonDecode(res.body);
      } catch (_) {
        // a body that is not JSON carries no code
      }
      return (status: res.status, body: json, retryAfter: retryAfter(res.headers['retry-after']), categories: res.headers['x-ratelimit-categories'] ?? '');
    } catch (_) {
      return noReply;
    }
  }

  T? _guard<T>(String name, T Function() fn) {
    try {
      return fn();
    } catch (e) {
      _log.warn('$name failed inside the SDK and was skipped: ${str(e)}', name);
      return null;
    }
  }

  /// Runs [fn] now, or once storage has been read.
  void _when(void Function() fn) {
    final w = _waiting;
    w != null ? w.add(fn) : _guard('call', fn);
  }

  void _emit(String event, [Object? payload]) {
    for (final fn in [...?_listeners[event]]) {
      _guard('$event listener', () => fn(payload));
    }
  }

  /// Listens to `error`, `event`, `identify`, `breadcrumb`, `consent`, `config`, `flush` or `reset`. Returns the unsubscribe.
  void Function() on(String event, void Function(Object? payload) listener) {
    (_listeners[event] ??= []).add(listener);
    return () => _listeners[event]?.remove(listener);
  }

  /// Adds an integration; a second one with the same name is a no-op.
  void use(TasalioIntegration integration) => _guard('integration', () {
        if (_d == null || _closing != null) return;
        if (_teardowns.containsKey(integration.name)) return _log.debug('integration ${integration.name} is already installed');
        _teardowns[integration.name] = null;
        _teardowns[integration.name] = _guard<void Function()?>('integration ${integration.name}', () => integration.setup(this));
      });

  TasalioScope get _scope => Zone.current[_scopeKey] as TasalioScope? ?? _page;

  _Trace _newTrace() {
    final id = hex(16);
    final rate = _tracesRate;
    return (
      id: id,
      span: hex(8),
      sampled: rate >= 1 || (rate > 0 && fnv(id) < rate),
      state: rate > 0 && rate < 1 ? 'ot=th:${threshold(rate)}' : null,
    );
  }

  // Identity and storage (spec sections 4, 6.3 and 17).

  bool get _identified => _consent == TasalioConsent.granted && _o.cookielessMode != TasalioCookieless.always;

  void _begin(String? stored) {
    final given = _o.consent;
    _consent = stored == '0' ? TasalioConsent.denied : (stored != '1' && given != TasalioConsent.granted ? given : TasalioConsent.granted);
    _openStore();
  }

  void _openStore() {
    if (!_identified || _open) return;
    _open = true;
    _user = validId(_kv['tsl_uid']);
    try {
      _props.addAll((jsonDecode(_kv['tsl_props'] ?? '{}') as Map).cast<String, Object?>());
    } catch (_) {
      // unreadable registered properties start empty
    }
    final d = _d, store = _store;
    if (d == null || store == null) return;
    for (final r in d.routes) {
      for (final e in r.q) {
        e.file ??= store.add(e.c, e.s);
      }
    }
    d.adopt([...store.queue]);
    store.queue.clear();
  }

  void _stored(Entry e) {
    if (_open) e.file = _store?.add(e.c, e.s);
  }

  void _unstored(List<Entry> entries) => _store?.remove([for (final e in entries) ?e.file]);

  void _set(String key, String value) {
    if (_kv[key] == value) return;
    _kv[key] = value;
    _dirty();
  }

  void _del(String key) {
    if (_kv.remove(key) != null) _dirty();
  }

  void _dirty() => _saveTimer ??= Timer(const Duration(seconds: 1), save);

  /// Writes identity now instead of within the second, and waits for every record written so far.
  Future<void> save() {
    _saveTimer?.cancel();
    _saveTimer = null;
    final store = _store;
    if (store == null) return Future.value();
    store.saveKv(Map.of(_kv));
    return store.settle();
  }

  String? _device() {
    if (!_open || _o.persistence == TasalioPersistence.memory) return null;
    final id = validId(_kv['tsl_did']);
    if (id != null) return id;
    final fresh = uuid();
    _set('tsl_did', fresh);
    return fresh;
  }

  /// `<id>.<start>.<last activity>`, in memory only: a cold start is a new session (spec section 4.5), and a
  /// clock that goes back ends it.
  String? _session() {
    if (!_open || _o.persistence == TasalioPersistence.memory) return null;
    final t = nowMs();
    final parts = (_ses ?? '').split('.');
    final id = parts[0];
    final start = int.tryParse(parts.elementAtOrNull(1) ?? '') ?? 0;
    final last = int.tryParse(parts.elementAtOrNull(2) ?? '') ?? 0;
    final alive = id.isNotEmpty && t - last < _o.sessionTimeoutMs && t - start < _o.sessionMaxMs && t >= last - 1000;
    final sid = alive ? id : uuid();
    _ses = '$sid.${alive ? start : t}.$t';
    return sid;
  }

  Map<String, String> _actor() {
    if (!_identified) return {};
    final device = _device(), session = _session();
    return {'user_id': ?_user, 'device_id': ?device, 'session_id': ?session};
  }

  bool _allowed(String kind) {
    final never = _o.cookielessMode == TasalioCookieless.never && _consent != TasalioConsent.granted;
    return kind == 'error' ? !(never && _consent == TasalioConsent.denied) : !never;
  }

  void _setUser(Object? user) {
    if (user == null) return _reset();
    final id = validId(user);
    if (id == null) return _log.warn('setUser takes a user id; ignored');
    if (!_identified) return;
    if (_user != null && _user != id) _log.warn('identify("$id") after "$_user" on one device: the first link wins. Call reset() on logout');
    _user = id;
    _set('tsl_uid', id);
  }

  void _reset() {
    _user = null;
    _props.clear();
    _page
      .._tags = {}
      .._context = {}
      .._crumbs = [];
    _ses = null;
    if (_open) {
      _del('tsl_uid');
      _del('tsl_props');
      _set('tsl_did', uuid());
    }
    _emit('reset');
  }

  void _propsChanged() {
    if (_open) _set('tsl_props', jsonEncode(_props));
  }

  /// The decision itself is the one thing stored while consent is withheld.
  void _setConsent(TasalioConsent consent) {
    _consent = consent;
    if (consent == TasalioConsent.granted) {
      _openStore();
    } else {
      if (_open) {
        ['tsl_did', 'tsl_uid', 'tsl_props'].forEach(_del);
        _store?.clear();
        for (final r in _d?.routes ?? const []) {
          for (final e in r.q) {
            e.file = null;
          }
        }
      }
      _open = false;
      _user = null;
      _ses = null;
    }
    if (_o.cookielessMode != TasalioCookieless.always) _set('tsl_consent', consent == TasalioConsent.granted ? '1' : '0');
    _emit('consent', consent);
  }

  // The record pipeline (spec section 14).

  Props _context() => {..._info, if (_screen != null) r'$screen_name': _screen, if (_screen != null) r'$route': _screen};

  String? _noise(Props record) {
    final top = (record['exceptions'] as List?)?.firstOrNull;
    if (top is! Map) return null;
    final message = str(top['value']), type = str(top['type']);
    if (denyMessages.any(message.contains)) return 'known noise';
    final ignore = _o.ignoreErrors;
    if (matches(ignore, message) || matches(ignore, type) || matches(ignore, '$type: $message')) return 'ignoreErrors';
    return null;
  }

  bool _submit(String category, Props record, [TasalioHook? hook, double rate = 1, String? unit]) {
    final d = _d;
    if (d == null || _closing != null || d.stopped) return false;
    final why = category == 'error' ? _noise(record) : null;
    if (why != null) {
      _log.debug('dropped an error: $why');
      d.count('event_processor', category);
      return false;
    }
    Props? r = record;
    if (hook != null) {
      try {
        r = hook(record);
      } catch (e) {
        _log.warn('a before-hook threw, so its record was dropped: ${str(e)}', 'hook threw');
        r = null;
      }
      if (r == null) {
        _log.debug('a before-hook dropped a $category');
        d.count('before_send', category);
        return false;
      }
    }
    if (!sampled(rate, unit)) {
      _log.debug('a $category was sampled out');
      d.count('sample_rate', category);
      return false;
    }
    final String s;
    try {
      s = jsonEncode(r);
    } catch (e) {
      _log.warn('a record could not be serialised (${str(e)}) and was dropped', 'serialise');
      d.count('invalid', category);
      return false;
    }
    if (!d.push(category, s)) return false;
    _emit(category, r);
    d.schedule(category == 'error' || d.size >= _o.flushAt ? 0 : _o.flushIntervalMs);
    return true;
  }

  void _track(String name, Map<String, Object?>? properties, [bool internal = false]) {
    final d = _d;
    if (d == null || !_events) return;
    if (name.isEmpty || (name.startsWith(r'$') && !internal)) {
      _log.warn(name.isEmpty ? 'track needs an event name; nothing was sent' : 'event names starting with \$ are reserved; "$name" was not sent');
      return d.count('invalid', 'event');
    }
    if (!_allowed('event')) return;
    final who = _actor();
    final context = _context();
    final payload = clean({..._props, ...?properties}, _redact, keys: maxProps - context.length - 5);
    final record = {'name': name, 'event_id': uuid(), 'timestamp': iso(), ...who, 'payload': payload, 'context': context};
    _submit('event', record, _o.beforeTrack, _eventRate, who['user_id'] ?? who['device_id']);
  }

  /// Sends set, setOnce and unset exactly as given, never merged with earlier calls (spec section 5).
  void _traits(String? user, Object? set, Object? setOnce, Object? unset) {
    final d = _d;
    if (d == null) return;
    final parsed = parseTraits(set, setOnce, unset);
    for (final drop in parsed.drops) {
      _log.warn('trait "${cut(drop.key, 40)}" was dropped: ${drop.code}', 'trait ${drop.code}');
    }
    final nulls = [set, setOnce].whereType<Map>().expand((m) => m.keys.where((k) => m[k] == null));
    if (nulls.isNotEmpty) _log.warn('null trait values were refused (${nulls.join(', ')}); use unsetTraits to remove a key');
    final who = _actor();
    final id = user ?? who['user_id'];
    if (id == null && who['device_id'] == null) return _log.warn('traits need a known user or device; nothing was sent');
    if (user == null && parsed.set.isEmpty && parsed.setOnce.isEmpty && parsed.unset.isEmpty) return;
    _submit('identify', {
      'device_id': ?who['device_id'],
      'user_id': ?id,
      'timestamp': iso(),
      if (parsed.set.isNotEmpty) r'$set': parsed.set,
      if (parsed.setOnce.isNotEmpty) r'$set_once': parsed.setOnce,
      if (parsed.unset.isNotEmpty) r'$unset': parsed.unset,
    });
  }

  String _capture(Object? error, StackTrace? stack, bool handled, String level, String mechanism, Map<String, Object>? tags,
      Map<String, Object?>? context, List<String>? fingerprint, {bool message = false}) {
    final d = _d;
    if (d == null || !_errors || !_allowed('error')) return '';
    if (!message && error != null) {
      try {
        if (_seen[error] == true) return '';
        _seen[error] = true;
      } catch (_) {
        // strings, numbers and booleans cannot be marked; they are reported each time
      }
    }
    final e = exceptionsOf(error, stack, _app);
    final ex = e.exceptions.first;
    if (message) ex['type'] = 'Message';
    final who = _actor();
    final crash = (ex['stack'] as List).lastOrNull as Props?;
    final shape = '${ex['type']}|${ex['value']}|${crash?['file']}|${crash?['line']}|${who['user_id']}|${who['device_id']}';
    final t = nowMs();
    _recent.removeWhere((_, at) => t - at > 5000);
    if (_recent.containsKey(shape)) {
      d.count('deduplicated', 'error');
      return '';
    }
    _recent[shape] = t;
    final scope = _scope;
    final record = <String, Object?>{
      'event_id': uuid(),
      'timestamp': iso(),
      'level': level,
      'environment': _o.environment,
      'release': ?_release,
      ...who,
      'trace_id': _trace.id,
      'span_id': _trace.span,
      'exceptions': e.exceptions,
      if (e.image != null) 'debug_meta': {'images': [e.image]},
      'mechanism': {'type': mechanism, 'handled': handled, 'synthetic': e.synthetic},
      'breadcrumbs': [...scope._crumbs],
      'tags': {
        ...scope._tags,
        for (final MapEntry(:key, :value) in (tags ?? const <String, Object>{}).entries) cut(key, 32): ?tagValue(value),
      },
      'context': {..._context(), ...scope._context, ...clean(context, _redact)},
      if (fingerprint != null) 'fingerprint': [for (final p in fingerprint.take(8)) cut(p, 128)],
    };
    if (_reporting) return '';
    _reporting = true;
    try {
      return _submit('error', record, _o.beforeSend, _errorRate) ? record['event_id'] as String : '';
    } finally {
      _reporting = false;
    }
  }

  // Default integrations.

  void Function() _errorHandlers() {
    final flutterPrevious = FlutterError.onError;
    void onFlutterError(FlutterErrorDetails details) {
      if (!details.silent || _o.reportSilentFlutterErrors) {
        captureException(details.exception, stackTrace: details.stack, handled: false, mechanism: 'framework', context: {
          'flutter': {
            'library': details.library,
            'context': _guard('context', () => details.context?.toDescription()),
            'information': _guard('information', () => details.informationCollector?.call().join('\n')),
          },
        });
      }
      flutterPrevious?.call(details);
    }

    final dispatcher = PlatformDispatcher.instance;
    final previous = dispatcher.onError;
    bool onError(Object error, StackTrace stack) {
      captureException(error, stackTrace: stack, handled: false, mechanism: 'uncaught');
      return previous?.call(error, stack) ?? false;
    }

    FlutterError.onError = onFlutterError;
    dispatcher.onError = onError;
    return () {
      if (FlutterError.onError == onFlutterError) FlutterError.onError = flutterPrevious;
      if (dispatcher.onError == onError) dispatcher.onError = previous;
    };
  }

  /// `$app_open` on the first `resumed` and on each return; `$app_background` on `hidden`, which every platform
  /// reports (`paused` is mobile only). Losing focus or going away saves and sends the queue. An engine that never
  /// shows a screen, such as a push handler's, sends neither.
  void Function() _lifecycle() {
    var away = true, opened = false;
    void open() {
      if (!away) return;
      away = false;
      if (opened) _d?.online();
      _track(r'$app_open', {r'$from_background': opened}, true);
      opened = true;
    }

    if (WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed) open();
    final listener = AppLifecycleListener(
      onStateChange: (state) => _guard('lifecycle', () {
        if (state == AppLifecycleState.resumed) return open();
        if (state == AppLifecycleState.hidden && !away) {
          away = true;
          _track(r'$app_background', null, true);
        }
        if (state == AppLifecycleState.inactive || state == AppLifecycleState.hidden) {
          save();
          flush();
        }
      }),
    );
    return listener.dispose;
  }

  // The public API. Every call is guarded, and calls made before storage is read wait for it.

  void track(String name, [Map<String, Object?>? properties]) => _when(() => _track(name, properties));

  /// A screen view: `$screen` with the screen's name, which also becomes `$route` on what follows, and a new trace.
  /// A name starting with `/` is a path, reduced like a URL path (spec section 19).
  void screen(String name, [Map<String, Object?>? properties]) => _when(() {
        if (name.startsWith('/')) name = reduceUrl(name);
        if (name.isEmpty) return _log.warn('screen needs a name; nothing was sent');
        if (name == _screen) return;
        _page.addBreadcrumb(category: 'navigation', data: {'from': ?_screen, 'to': name});
        _screen = name;
        _trace = _newTrace();
        _track(r'$screen', {...?properties, r'$screen_name': name}, true);
      });

  /// Links this device to a person and sets traits. A number is an id too.
  void identify(Object userId, {Map<String, Object?>? set, Map<String, Object?>? setOnce}) => _when(() {
        final d = _d;
        if (d == null) return;
        final id = validId(userId);
        if (id == null) {
          _log.warn('identify was given "${cut(str(userId), 40)}", which is not a user id; nothing was sent');
          return d.count('invalid', 'identify');
        }
        if (!_allowed('event')) return;
        _setUser(id);
        if (_actor()['user_id'] == null) return;
        _traits(id, set, setOnce, null);
      });

  void setTraits({Map<String, Object?>? set, Map<String, Object?>? setOnce}) => _when(() => _traits(null, set, setOnce, null));

  void unsetTraits(List<String> keys) => _when(() => _traits(null, null, null, keys));

  /// `setUser(null)` is `reset()`: logout.
  void setUser(Object? userId) => _when(() => _setUser(userId));

  /// Logout: a new device id, no user, session, registered properties, tags or breadcrumbs. Consent stays.
  void reset() => _when(_reset);

  /// Properties added to every event, kept across launches.
  void register(Map<String, Object?> properties) => _when(() {
        _props.addAll(clean(properties, _redact));
        _propsChanged();
      });

  void registerOnce(Map<String, Object?> properties) => _when(() {
        clean(properties, _redact).forEach((k, v) => _props.putIfAbsent(k, () => v));
        _propsChanged();
      });

  void unregister(String key) => _when(() {
        _props.remove(key);
        _propsChanged();
      });

  void setTag(String key, Object value) => _scope.setTag(key, value);

  void setTags(Map<String, Object> tags) => _scope.setTags(tags);

  void setContext(String name, Object? value) => _scope.setContext(name, value);

  void addBreadcrumb({String? message, String category = 'manual', String? level, String? type, Map<String, Object?>? data}) =>
      _scope.addBreadcrumb(message: message, category: category, level: level, type: type, data: data);

  /// Runs [fn] with tags, context and breadcrumbs that last until it ends, asynchronous parts included.
  /// Returns what [fn] returns; its exception goes through unreported.
  T withScope<T>(T Function(TasalioScope scope) fn) {
    final scope = _scope._copy();
    return runZoned(() => fn(scope), zoneValues: {_scopeKey: scope});
  }

  /// Returns the error's `event_id`, or '' when it was dropped or reported before storage was read.
  String captureException(Object? error,
      {StackTrace? stackTrace, bool handled = true, TasalioLevel level = TasalioLevel.error, String mechanism = 'manual', Map<String, Object>? tags,
      Map<String, Object?>? context, List<String>? fingerprint}) {
    String run() => _guard('captureException', () => _capture(error, stackTrace, handled, level.name, mechanism, tags, context, fingerprint)) ?? '';
    if (_waiting == null) return run();
    _when(run);
    return '';
  }

  String captureMessage(String message,
      {TasalioLevel level = TasalioLevel.info, bool handled = true, Map<String, Object>? tags, Map<String, Object?>? context, List<String>? fingerprint}) {
    String run() {
      if (message.isEmpty) {
        _log.warn('captureMessage needs a message');
        return '';
      }
      return _guard('captureMessage', () => _capture(message, null, handled, level.name, 'manual', tags, context, fingerprint, message: true)) ?? '';
    }

    if (_waiting == null) return run();
    _when(run);
    return '';
  }

  /// `true` when every record queued now was accepted (spec section 16.2).
  Future<bool> flush([int? timeoutMs]) async {
    if (!_go.isCompleted && _waiting != null) await _go.future;
    final d = _d;
    if (d == null) return true;
    if (_closing != null || d.stopped) return false;
    _emit('flush');
    final p = d.flush();
    return timeoutMs != null && timeoutMs >= 0 ? p.timeout(Duration(milliseconds: timeoutMs), onTimeout: () => false) : p;
  }

  /// A final flush within one budget, then stops for good. What is still unsent is kept for the next launch.
  Future<bool> close([int? timeoutMs]) => _closing ??= _close(timeoutMs);

  Future<bool> _close(int? timeoutMs) async {
    try {
      for (final MapEntry(:key, :value) in _teardowns.entries) {
        _guard('integration $key', () => value?.call());
      }
      _teardowns.clear();
      for (final stop in [..._watching]) {
        stop();
      }
      final d = _d;
      if (d == null) return true;
      if (!_go.isCompleted) await _go.future;
      if (d.stopped) return false;
      _emit('flush');
      final ok = await d.flush().timeout(Duration(milliseconds: timeoutMs ?? _o.shutdownTimeoutMs), onTimeout: () => false);
      for (final r in d.routes) {
        for (final e in r.q) {
          d.count('send_error', e.c);
        }
      }
      if (d.size > 0) _log.warn('${d.size} record(s) were still unsent at close; they are kept for the next launch');
      d.stopped = true;
      d.dispose();
      await save();
      await _store?.close();
      _net.close();
      return ok && d.size == 0;
    } catch (_) {
      return false;
    }
  }

  void optIn() => _when(() => _setConsent(TasalioConsent.granted));

  void optOut() => _when(() => _setConsent(TasalioConsent.denied));

  String? getDeviceId() => _waiting == null ? _actor()['device_id'] : null;

  String? getSessionId() => _waiting == null ? _actor()['session_id'] : null;

  /// Replay is not in this SDK yet.
  String? getReplayId() => null;

  /// `traceparent` and `baggage` for a request to [url] when it matches `tracePropagationTargets`, else nothing.
  /// [baggage] is the request's own, kept in front of Tasalio's entries.
  Map<String, String> traceHeaders(Object url, [String? baggage]) =>
      _guard('traceHeaders', () {
        final u = str(url);
        final targets = _o.tracePropagationTargets;
        final aimed = matches(targets, u) || matches(targets, Uri.tryParse(u)?.host ?? '');
        if (_d == null || _waiting != null || u.startsWith(_host) || !aimed) return const <String, String>{};
        final ids = _actor();
        final kept = [
          for (final p in (baggage ?? '').split(',').map((p) => p.trim()))
            if (p.isNotEmpty && !p.startsWith('tasalio.')) p,
          for (final k in ['device_id', 'session_id'])
            if (ids[k] != null) 'tasalio.$k=${Uri.encodeComponent(ids[k]!)}',
        ];
        return {
          'traceparent': '00-${_trace.id}-${hex(8)}-${_trace.sampled ? '01' : '00'}',
          if (kept.isNotEmpty) 'baggage': kept.join(','),
          'tracestate': ?_trace.state,
        };
      }) ??
      const {};

  /// Reports uncaught errors of an isolate the app spawned, until it exits or the returned function is called.
  /// The root isolate is covered by the error handlers; Tasalio calls inside another isolate do nothing there.
  void Function() watchIsolate(Isolate isolate) =>
      _guard('watchIsolate', () {
        late final RawReceivePort errors, exit;
        void stop() {
          _watching.remove(stop);
          _guard('watchIsolate', () => isolate.removeErrorListener(errors.sendPort));
          errors.close();
          exit.close();
        }

        errors = RawReceivePort((Object? message) {
          if (message is! List || message.length != 2) return;
          final stack = str(message[1] ?? '');
          captureException(RemoteError(str(message[0]), stack), stackTrace: StackTrace.fromString(stack), handled: false, mechanism: 'uncaught');
        });
        exit = RawReceivePort((_) => stop());
        _watching.add(stop);
        isolate.addErrorListener(errors.sendPort);
        isolate.addOnExitListener(exit.sendPort);
        return stop;
      }) ??
      () {};
}

/// The app's one Tasalio client, behind static calls that are safe before `init` and after `close`.
abstract final class Tasalio {
  static TasalioClient? _client;
  static var _warned = false;

  /// Where identity and the unsent queue are kept. Tests point it elsewhere.
  @visibleForTesting
  static Future<String> Function() storageDirectory = () async => (await getApplicationSupportDirectory()).path;

  static TasalioClient? get client => _client;

  /// Starts Tasalio. Never throws; without a key it does nothing and says so once. [appRunner] runs right after,
  /// in the same zone; on the web, where `PlatformDispatcher.onError` misses async errors, it runs in a guarded
  /// zone when `init` is called from the root zone.
  static TasalioClient init({TasalioOptions options = const TasalioOptions(), void Function()? appRunner}) {
    final existing = _client;
    if (existing != null && existing._closing == null) {
      existing._log.warn('init was called twice; the first client is kept');
      return existing;
    }
    TasalioClient start() {
      try {
        WidgetsFlutterBinding.ensureInitialized();
      } catch (_) {
        // no binding: platform channels may be missing, which costs context, not errors
      }
      return _client = TasalioClient._(options, existing?._closing);
    }

    if (appRunner == null) return start();
    if (!kIsWeb || Zone.current != Zone.root) {
      final c = start();
      appRunner();
      return c;
    }
    late final TasalioClient c;
    runZonedGuarded(() {
      c = start();
      appRunner();
    }, (error, stack) {
      _client?.captureException(error, stackTrace: stack, handled: false, mechanism: 'uncaught');
      FlutterError.dumpErrorToConsole(FlutterErrorDetails(exception: error, stack: stack));
    });
    return c;
  }

  static TasalioClient? _get() {
    final c = _client;
    if (c == null && !_warned) {
      _warned = true;
      debugPrint('[tasalio] called before init(); nothing was recorded');
    }
    return c;
  }

  static void track(String name, [Map<String, Object?>? properties]) => _get()?.track(name, properties);
  static void screen(String name, [Map<String, Object?>? properties]) => _get()?.screen(name, properties);
  static void identify(Object userId, {Map<String, Object?>? set, Map<String, Object?>? setOnce}) =>
      _get()?.identify(userId, set: set, setOnce: setOnce);
  static void setTraits({Map<String, Object?>? set, Map<String, Object?>? setOnce}) => _get()?.setTraits(set: set, setOnce: setOnce);
  static void unsetTraits(List<String> keys) => _get()?.unsetTraits(keys);
  static void setUser(Object? userId) => _get()?.setUser(userId);
  static void reset() => _get()?.reset();
  static void register(Map<String, Object?> properties) => _get()?.register(properties);
  static void registerOnce(Map<String, Object?> properties) => _get()?.registerOnce(properties);
  static void unregister(String key) => _get()?.unregister(key);
  static void setTag(String key, Object value) => _get()?.setTag(key, value);
  static void setTags(Map<String, Object> tags) => _get()?.setTags(tags);
  static void setContext(String name, Object? value) => _get()?.setContext(name, value);
  static void addBreadcrumb({String? message, String category = 'manual', String? level, String? type, Map<String, Object?>? data}) =>
      _get()?.addBreadcrumb(message: message, category: category, level: level, type: type, data: data);
  static T? withScope<T>(T Function(TasalioScope? scope) fn) {
    final c = _get();
    return c == null ? fn(null) : c.withScope(fn);
  }

  static String captureException(Object? error,
          {StackTrace? stackTrace, bool handled = true, TasalioLevel level = TasalioLevel.error, Map<String, Object>? tags, Map<String, Object?>? context,
          List<String>? fingerprint}) =>
      _get()?.captureException(error, stackTrace: stackTrace, handled: handled, level: level, tags: tags, context: context, fingerprint: fingerprint) ?? '';
  static String captureMessage(String message,
          {TasalioLevel level = TasalioLevel.info, bool handled = true, Map<String, Object>? tags, Map<String, Object?>? context, List<String>? fingerprint}) =>
      _get()?.captureMessage(message, level: level, handled: handled, tags: tags, context: context, fingerprint: fingerprint) ?? '';
  static Future<bool> flush([int? timeoutMs]) => _get()?.flush(timeoutMs) ?? Future.value(true);
  static Future<bool> close([int? timeoutMs]) => _get()?.close(timeoutMs) ?? Future.value(true);
  static void optIn() => _get()?.optIn();
  static void optOut() => _get()?.optOut();
  static String? getDeviceId() => _get()?.getDeviceId();
  static String? getSessionId() => _get()?.getSessionId();
  static String? getReplayId() => null;
  static Map<String, String> traceHeaders(Object url, [String? baggage]) => _client?.traceHeaders(url, baggage) ?? const {};
  static void Function() watchIsolate(Isolate isolate) => _get()?.watchIsolate(isolate) ?? () {};
  static void addIntegration(TasalioIntegration integration) => _get()?.use(integration);
}
