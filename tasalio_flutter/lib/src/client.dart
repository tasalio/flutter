import 'dart:async';
import 'dart:convert';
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
const _sendingKey = #tasalio.sending;
final _uuid = RegExp(r'^[\da-f]{8}-[\da-f]{4}-[\da-f]{4}-[\da-f]{4}-[\da-f]{12}$', caseSensitive: false);
final _unexpanded = RegExp(r'^\$\{?\w+\}?$');

/// The caller's id when it is a UUID, so a retry of the same call is the same record (spec section 15.4).
String _eventId(String? given) => given != null && _uuid.hasMatch(given) ? given.toLowerCase() : uuid();

/// Spec section 23's hosting and CI variables, for an app that can read its environment (desktop, tests).
const _releaseVars = [
  'TASALIO_RELEASE', 'VERCEL_GIT_COMMIT_SHA', 'CF_PAGES_COMMIT_SHA', 'RENDER_GIT_COMMIT', 'RAILWAY_GIT_COMMIT_SHA', //
  'HEROKU_SLUG_COMMIT', 'HEROKU_BUILD_COMMIT', 'SOURCE_VERSION', 'KAMAL_VERSION', 'GITHUB_SHA', 'CI_MERGE_REQUEST_SOURCE_BRANCH_SHA', 'CI_COMMIT_SHA',
  'BITBUCKET_COMMIT', 'CIRCLE_SHA1', 'BUILD_SOURCEVERSION', 'CODEBUILD_RESOLVED_SOURCE_VERSION', 'AWS_COMMIT_ID', 'BUILDKITE_COMMIT',
  'DRONE_COMMIT_SHA', 'SEMAPHORE_GIT_SHA', 'CIRRUS_CHANGE_IN_REPO', 'CM_COMMIT', 'GIT_CLONE_COMMIT_HASH', 'TRAVIS_PULL_REQUEST_SHA',
  'COMMIT_REF', 'GIT_COMMIT', 'BUILD_VCS_NUMBER',
];

/// A value that is empty, its own variable's name or a `$NAME` nothing expanded is no release.
String? _usable(String? v, [String name = '']) {
  final t = v?.trim() ?? '';
  return t.isEmpty || t == name || _unexpanded.hasMatch(t) ? null : t;
}

/// The `release` option, `TASALIO_RELEASE`, the build's own `<version>+<build number>`, then the environment.
String? detectRelease(String? given, [String? Function(String name) read = env]) =>
    _usable(given) ?? _usable(_envRelease) ?? Tasalio.build() ?? [for (final k in _releaseVars) _usable(read(k), k)].nonNulls.firstOrNull;

typedef _Trace = ({String id, String span, bool sampled, String? state});

/// When a call was made, and the trace and screen it was made in: a call that waits for storage is recorded as made then.
typedef _Then = ({DateTime at, _Trace trace, String? screen});

/// The engine's lifecycle, or null without a binding (an isolate the app spawned) or before the first report.
AppLifecycleState? get _state {
  try {
    return WidgetsBinding.instance.lifecycleState;
  } catch (_) {
    return null;
  }
}

/// On screen. An engine without a view, such as a push or `workmanager` handler's, never is.
bool get _foreground {
  final s = _state;
  if (s != null) return s == AppLifecycleState.resumed || s == AppLifecycleState.inactive;
  try {
    return PlatformDispatcher.instance.views.isNotEmpty;
  } catch (_) {
    return false;
  }
}

/// A named piece of setup that may return its teardown (spec section 13).
class TasalioIntegration {
  const TasalioIntegration(this.name, this.setup);
  final String name;
  final void Function()? Function(TasalioClient client) setup;

  /// `FlutterError.onError` and `PlatformDispatcher.onError`, chained to the handlers already there.
  factory TasalioIntegration.errors() => TasalioIntegration('errors', (c) => c._errorHandlers());

  /// `$app_open` and `$app_background`, `$app_install` and `$app_update`, `$deep_link`; going to the background
  /// saves and sends the queue, and coming back reads the device's context again.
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
        if (!_tags.containsKey(key) && _tags.length >= maxTags) return _c._log.warn('at most $maxTags tags; one was ignored');
        _tags[cut(key, 32)] = sensitive(key, _c._redact) ? filtered : redacted(_c._r, v, maxTagValue);
      });

  void setTags(Map<String, Object> tags) => _c._guard('setTags', () => tags.forEach(setTag));

  /// `null` removes the entry.
  void setContext(String name, Object? value) => _c._guard('setContext', () {
        if (name.isEmpty) return _c._log.warn('setContext takes a name; ignored');
        if (value == null) {
          _context.remove(name);
        } else {
          _context[cut(name, 255)] = redactDeep(_c._r, cleanValue(name, value, _c._redact), maxString);
        }
      });

  void addBreadcrumb({String? message, String category = 'manual', String? level, String? type, Map<String, Object?>? data}) =>
      _c._guard('addBreadcrumb', () {
        Props? crumb = {
          'timestamp': iso(),
          'category': cut(category, 64),
          if (message != null) 'message': redacted(_c._r, message, maxCrumbString),
          'level': ?level,
          'type': ?type,
          if (data != null)
            'data': redactDeep(
                _c._r, clean({...data, if (data['url'] case final String url) 'url': reduceUrl(url)}, _c._redact, string: maxCrumbString), maxCrumbString),
        };
        final hook = _c._o.beforeBreadcrumb;
        if (hook != null) crumb = _c._hooked<Props?>(() => hook(crumb!));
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
    final watch = Stopwatch()..start();
    _log = Log(_o.logger ?? defaultLogger, _o.debug);
    _redact = _o.redactedKeys;
    _errorRate = _rate(_o.errorSampleRate, 'errorSampleRate');
    _eventRate = _rate(_o.eventSampleRate, 'eventSampleRate');
    _tracesRate = _rate(_tracesGiven, 'tracesSampleRate');
    _code = (error: _errorRate, event: _eventRate, traces: _tracesRate);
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
    _r = (keys: _redact, values: [for (final v in [..._o.redactValues, key]) if (bytes(v) >= redactMinBytes) v]);
    _d = Dispatcher(
        send: _send,
        log: _log,
        maxQueueSize: _o.maxQueueSize,
        maxBytes: _o.maxQueueBytes,
        maxBatchSize: max(1, _o.maxBatchSize),
        added: _stored,
        removed: _unstored);
    _waiting = [];
    _release = _guard<String?>('release', () => detectRelease(_o.release));
    _d!.gate = _configured.future;
    _d!.context = jsonEncode({r'$lib': lib, r'$lib_version': sdkVersion, r'$spec': specVersion, r'$environment': _o.environment, r'$release': ?_release});
    // The error handlers go in before anything waits, so an error while storage is read is still caught.
    if (_o.defaultIntegrations) use(TasalioIntegration.errors());
    _d!.initMs = watch.elapsedMicroseconds / 1000;
    ready = _start();
  }

  final TasalioOptions _o;

  /// The client this one replaces, still closing: its storage is let go before this one reads it.
  final Future<bool>? _previous;
  late final Log _log;
  late final _net = _o.transport != null ? (send: _o.transport!, close: () {}) : transport(_o.requestTimeoutMs);
  late final List<Pattern> _redact;
  Redact _r = (keys: const [], values: const []);
  late final InApp _app;
  late double _errorRate, _eventRate, _tracesRate;
  late final double? _tracesGiven = _o.tracesSampleRate ?? double.tryParse(_envTracesRate);

  /// The rates the code set, which remote config may lower and give back.
  late final ({double error, double event, double traces}) _code;
  late bool _errors = _o.errors, _events = _o.events;
  late final String _host = _o.host.replaceFirst(RegExp(r'/+$'), '');
  late final TasalioScope _page = TasalioScope._(this);
  late _Trace _trace;
  Dispatcher? _d;

  /// Calls made before storage was read, with the category a dropped one is counted under.
  List<(void Function(), String?, _Then)>? _waiting;
  _Then? _then;
  final _go = Completer<void>();
  final _configured = Completer<void>();
  Future<bool>? _closing;
  String? _release;

  /// The device's context, read when first needed and again after it changed.
  Props? _info;
  String? _screen;
  String? _user;
  final Props _props = {};
  TasalioConsent _consent = TasalioConsent.granted;
  var _open = false;

  /// Nothing is kept across launches: the app asked for that, or storage could not be read.
  late var _memory = _o.persistence == TasalioPersistence.memory;

  /// Completes when the app comes to the front or closes, while storage it could not read is waited for.
  Completer<void>? _front;
  var _announce = false, _launched = false;
  Store? _store;
  final _kv = <String, String>{};

  /// Keys changed since the last save: a browser tab writes only these over what other tabs stored.
  final _changed = <String>{};
  String? _ses;
  Timer? _saveTimer;
  final _seen = Expando<bool>();
  final _recent = <String, int>{};
  final _valve = <String, (int, int)>{};
  var _link = ('', 0);
  final _teardowns = <String, void Function()?>{};
  final _listeners = <String, List<void Function(Object?)>>{};
  final _watching = <void Function()>{};

  /// Inside a hook or a listener of the app's: what it records is queued as it is, without the hooks and listeners
  /// that would call it again, and its `flush` answers false at once (spec section 14).
  var _inside = 0;

  /// Calls made before storage was read are being run: a `close` that came meanwhile refuses new work, not these.
  var _replaying = false;

  /// An unhandled error is being recorded: its record is on disk before the capture returns.
  var _fatal = false;

  /// Remote config switched sending off: nothing is owed, so `flush` and `close` answer true.
  var _off = false;

  /// Completes once storage is read and remote config has answered or failed.
  Future<void> ready = Future.value();

  double _rate(double? v, String name) {
    if (v == null || (v >= 0 && v <= 1)) return v ?? 1;
    _log.warn('option "$name" must be from 0 to 1; the default 1 is used');
    return 1;
  }

  /// Each step stands alone: one that fails costs its own part and never the error handlers, and the calls that
  /// waited run whatever happened.
  Future<void> _start() async {
    try {
      await _previous;
      if (!_memory) await _openStorage();
      _guard('consent', () => _begin(_kv['tsl_consent']));
      _guard('remote config', _cachedConfig);
      for (final i in [if (_o.defaultIntegrations) TasalioIntegration.lifecycle(), ..._o.integrations]) {
        use(i);
      }
    } catch (e) {
      _log.warn('starting failed inside the SDK: ${describe(e)}');
    } finally {
      final calls = _waiting ?? const [];
      _waiting = null;
      _go.complete();
      _replaying = true;
      for (final (fn, _, then) in calls) {
        _then = then;
        _guard('a call made before start', fn);
      }
      _then = null;
      _replaying = false;
    }
    await _config();
  }

  Future<void> _openStorage() async {
    var store = await _read();
    final state = _state;
    // A launch in the background before the phone's first unlock: its storage is there, and opens with the app.
    if (store == null && state != null && state != AppLifecycleState.resumed && _closing == null) {
      _log.debug('storage cannot be read yet, so calls wait until the app is opened');
      final front = _front = Completer<void>();
      final listener = AppLifecycleListener(onStateChange: (s) => s != AppLifecycleState.resumed || front.isCompleted ? null : front.complete());
      await front.future;
      listener.dispose();
      if (_closing == null) store = await _read();
    }
    if (store == null) {
      _log.warn('storage cannot be read, so this launch keeps nothing and sends without a device id');
      _memory = true;
      return;
    }
    // The engine the person sees owns storage: one a push or a background task started first hands it over.
    if (!store.writable && _state == AppLifecycleState.resumed) await store.claim();
    _store = store;
    _kv.addAll(store.kv);
    if (store.writable) return;
    final listener = AppLifecycleListener(onResume: () => unawaited(_claim()));
    _watching.add(listener.dispose);
  }

  Future<void> _claim() async {
    final store = _store;
    if (store == null || store.writable || _closing != null) return;
    if (!await store.claim() || _closing != null) return;
    _kv
      ..clear()
      ..addAll(store.kv);
    _open = false;
    _props.clear();
    _guard('consent', () => _begin(_kv['tsl_consent']));
  }

  /// Another engine claimed storage: what is stored is its to send now, and what is not yet saved is written first.
  void _lost() {
    save();
    final d = _d;
    if (d == null) return;
    final stored = [for (final r in d.routes) ...r.q.where((e) => e.file != null)];
    for (final e in stored) {
      e.file = null;
    }
    d.remove(stored);
  }

  /// Another browser tab changed the identity: a logout, a reset or a consent decision there holds here too.
  void _external(Map<String, String> stored) => _guard('storage', () {
        final device = _kv['tsl_did'];
        _kv
          ..removeWhere((k, _) => !_changed.contains(k))
          ..addAll({for (final MapEntry(:key, :value) in stored.entries) if (!_changed.contains(key)) key: value});
        final consent = _kv['tsl_consent'];
        if (consent == '0' && _consent != TasalioConsent.denied) return _setConsent(TasalioConsent.denied);
        if (consent == '1' && _consent != TasalioConsent.granted) return _setConsent(TasalioConsent.granted);
        if (!_open) return;
        _user = validId(_kv['tsl_uid']);
        _props.clear();
        try {
          _props.addAll((jsonDecode(_kv['tsl_props'] ?? '{}') as Map).cast<String, Object?>());
        } catch (_) {
          // unreadable registered properties start empty
        }
        if (_kv['tsl_did'] != device) _ses = null;
      });

  /// The store, or null when storage is there and cannot be read: that is never an empty storage.
  Future<Store?> _read() async {
    try {
      return await Store.open(Tasalio.storageDirectory, (fnv('${_o.key}|$_host') * 0xffffffff).round().toRadixString(36), _log,
          onLost: _lost, onChange: _external);
    } catch (e) {
      _log.debug('storage could not be opened: ${describe(e)}');
      return null;
    }
  }

  /// A browser sends simple requests, the key in the query and no header of its own, so it never asks permission
  /// first (api.md section 1.2); everything else sends the key as a bearer token.
  Uri _url(String path, [bool zipped = false]) =>
      Uri.parse(kIsWeb ? '$_host$path?_k=${Uri.encodeQueryComponent(_o.key!)}${zipped ? '&compression=gzip' : ''}' : '$_host$path');

  /// Nothing is sent before this answers or fails. The answer is kept for its `max-age`, so the next launch starts
  /// from it while it asks again.
  Future<void> _config() async {
    try {
      final headers = kIsWeb ? const <String, String>{} : {'Authorization': 'Bearer ${_o.key}', 'User-Agent': _userAgent};
      final res = await _sending(() => _net.send('GET', _url('/v1/config'), headers, const [])).timeout(Duration(milliseconds: _o.requestTimeoutMs));
      final body = res.status == 200 ? jsonDecode(res.body) : null;
      if (body is! Map) return;
      _guard('remote config', () => _apply(body));
      final age = int.tryParse(RegExp(r'max-age=(\d+)').firstMatch(res.headers['cache-control'] ?? '')?[1] ?? '') ?? 0;
      if (_open && age > 0) _set('tsl_config', jsonEncode({'until': nowMs() + age * 1000, 'body': body}));
    } catch (_) {
      // the local options stand
    } finally {
      _configured.complete();
    }
  }

  void _cachedConfig() {
    final cached = jsonDecode(_kv['tsl_config'] ?? 'null');
    if (cached is Map && cached['body'] is Map && (cached['until'] is num) && (cached['until'] as num) > nowMs()) _apply(cached['body'] as Map);
  }

  /// Each config replaces the last (spec section 22): the server turns things down or fills what the code left
  /// unset, never above what the code set, and one that no longer turns something down gives the code's value back.
  void _apply(Map body) {
    final d = _d;
    if (d == null || _closing != null) return;
    final floor = body['min_sdk_version'];
    final wanted = floor is Map ? str(floor[lib] ?? '') : '';
    final below = wanted.isNotEmpty && _newer(wanted, sdkVersion);
    if (below) _log.warn('this SDK ($lib $sdkVersion) is below the project\'s minimum version $wanted and sends nothing; please upgrade');
    d.stopped = _off = below || body['enabled'] == false;
    if (_off) d.remove([for (final r in d.routes) ...r.q]);
    final services = body['services'] is Map ? body['services'] as Map : const {};
    _events = _o.events && services['events'] != false;
    _errors = _o.errors && services['errors'] != false;
    if (!_events) d.remove(d.route('event').q.where((e) => e.c == 'event').toList());
    if (!_errors) d.remove(d.route('error').q.toList());
    double rate(String key, double? given, double code) {
      final v = body[key];
      return v is num && v >= 0 && v <= 1 ? (given == null ? v.toDouble() : min(v.toDouble(), code)) : code;
    }

    _eventRate = rate('event_sample_rate', _o.eventSampleRate, _code.event);
    _errorRate = rate('error_sample_rate', _o.errorSampleRate, _code.error);
    _tracesRate = rate('traces_sample_rate', _tracesGiven, _code.traces);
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
        final headers = kIsWeb
            ? const {'Content-Type': 'text/plain'}
            : {
                'Content-Type': 'application/json',
                'Authorization': 'Bearer ${_o.key}',
                'User-Agent': _userAgent,
                if (zipped != null) 'Content-Encoding': 'gzip',
              };
        return _net.send('POST', _url(path, zipped != null), headers, zipped ?? utf8.encode(body));
      }

      final res = await _sending(post).timeout(Duration(milliseconds: _o.requestTimeoutMs));
      Object? json;
      try {
        json = res.body.isEmpty ? null : jsonDecode(res.body);
      } catch (_) {
        // a body that is not JSON carries no code
      }
      return (
        status: res.status,
        body: json,
        retryAfter: retryAfter(res.headers['retry-after']),
        categories: res.headers['x-ratelimit-categories'] ?? '',
        html: isHtml(res.headers['content-type']),
        cut: false,
      );
    } catch (e) {
      return (status: 0, body: null, retryAfter: 0, categories: '', html: false, cut: cutShort(e));
    }
  }

  /// The app's transport, marked so a `flush` it makes answers false instead of waiting on itself.
  Future<T> _sending<T>(Future<T> Function() fn) => runZoned(fn, zoneValues: {_sendingKey: this});

  T _hooked<T>(T Function() fn) {
    _inside++;
    try {
      return fn();
    } finally {
      _inside--;
    }
  }

  T? _guard<T>(String name, T Function() fn) {
    try {
      return fn();
    } catch (e) {
      _log.warn('$name failed inside the SDK and was skipped: ${describe(e)}', name);
      return null;
    }
  }

  /// Runs [fn] now, or once storage has been read, as made now. While that waits for the app to be opened, the
  /// oldest call makes room for the newest, and a record it would have made is counted under its [category].
  void _when(void Function() fn, [String? category]) {
    final w = _waiting;
    if (w == null) {
      _guard('call', fn);
      return;
    }
    if (w.length >= _o.maxQueueSize) {
      final (_, dropped, _) = w.removeAt(0);
      if (dropped != null) _d?.count('queue_overflow', dropped);
    }
    w.add((fn, category, (at: DateTime.now(), trace: _trace, screen: _screen)));
  }

  DateTime get _now => _then?.at ?? DateTime.now();

  _Trace get _current => _then?.trace ?? _trace;

  void _emit(String event, [Object? payload]) {
    if (_inside > 0) return;
    for (final fn in [...?_listeners[event]]) {
      _guard('$event listener', () => _hooked(() => fn(payload)));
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
    _launch();
  }

  /// `$app_install` on the first launch this storage has seen and `$app_update` when the app's version is not the
  /// last one's, from a marker that outlives `reset()` and `optOut()`. Storage that was damaged or could not be
  /// read is never a first launch.
  void _launch() {
    final store = _store;
    if (!_announce || _launched || !_open || store == null || !store.writable) return;
    _launched = true;
    final now = Tasalio.build() ?? _usable(_o.release) ?? _usable(_envRelease);
    final was = _kv['tsl_app'];
    if (was == null) {
      if (_kv['tsl_did'] == null && !store.lost) _track(r'$app_install', null, internal: true);
    } else if (was.isNotEmpty && now != null && was != now) {
      final previous = appVersion(was);
      _track(r'$app_update', {r'$previous_version': previous[r'$app_version'], r'$previous_build': ?previous[r'$app_build']}, internal: true);
    }
    if (now != null || was == null) _set('tsl_app', now ?? '');
  }

  void _stored(Entry e) {
    if (_open) e.file = _store?.add(e.c, e.s, now: _fatal);
  }

  void _unstored(List<Entry> entries) => _store?.remove([for (final e in entries) ?e.file]);

  void _set(String key, String value) {
    if (_kv[key] == value) return;
    _kv[key] = value;
    _changed.add(key);
    _dirty();
  }

  void _del(String key) {
    if (_kv.remove(key) == null) return;
    _changed.add(key);
    _dirty();
  }

  void _dirty() => _saveTimer ??= Timer(const Duration(seconds: 1), save);

  /// Writes identity now instead of within the second, and waits for every record written so far.
  Future<void> save() {
    _saveTimer?.cancel();
    _saveTimer = null;
    final store = _store;
    if (store == null) return Future.value();
    store.saveKv(Map.of(_kv), {..._changed});
    _changed.clear();
    return store.settle();
  }

  String? _device() {
    if (!_open || _memory) return null;
    final id = validId(_kv['tsl_did']);
    if (id != null) return id;
    final fresh = uuid();
    _set('tsl_did', fresh);
    return fresh;
  }

  /// `<id>.<start>.<last activity>`, in memory only: a cold start is a new session (spec section 4.5), and a
  /// clock that goes back ends it. Work in the background, a push or a sync, carries the session it finds and
  /// neither extends nor starts one, so a phone in a pocket is not a day-long visit.
  /// A session that ends starts a new trace (spec section 4.4).
  String? _session() {
    if (!_open || _memory) return null;
    final t = nowMs();
    final parts = (_ses ?? '').split('.');
    final id = parts[0];
    final start = int.tryParse(parts.elementAtOrNull(1) ?? '') ?? 0;
    final last = int.tryParse(parts.elementAtOrNull(2) ?? '') ?? 0;
    final alive = id.isNotEmpty && t - last < _o.sessionTimeoutMs && t - start < _o.sessionMaxMs && t >= last - 1000;
    if (!_foreground) return alive ? id : null;
    if (!alive && id.isNotEmpty) _trace = _newTrace();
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
    if (_user != null && _user != id) _log.warn('identify was called for a second user on one device: the first link wins. Call reset() on logout');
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
    _trace = _newTrace();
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
        ['tsl_did', 'tsl_uid', 'tsl_props', 'tsl_config'].forEach(_del);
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
      if (consent == TasalioConsent.denied) _d?.forget();
    }
    if (_o.cookielessMode != TasalioCookieless.always) _set('tsl_consent', consent == TasalioConsent.granted ? '1' : '0');
    _emit('consent', consent);
  }

  // The record pipeline (spec section 14).

  Props _context() {
    final screen = _then == null ? _screen : _then!.screen;
    return {
      ...(_info ??= {...?_guard('device context', about), ...appVersion(Tasalio.build())}),
      r'$screen_name': ?screen,
      r'$route': ?screen,
    };
  }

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
    if (d == null || (_closing != null && !_replaying) || d.stopped) return false;
    final why = category == 'error' ? _noise(record) : null;
    if (why != null) {
      _log.debug('dropped an error: $why');
      d.count('event_processor', category);
      return false;
    }
    Props? r = record;
    if (hook != null && _inside == 0) {
      try {
        r = _hooked<Props?>(() => hook(record));
      } catch (e) {
        _log.warn('a before-hook threw, so its record was dropped: ${describe(e)}', 'hook threw');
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
      r = scrub(_r, category, r);
      s = jsonEncode(r);
    } catch (e) {
      _log.warn('a record could not be serialised (${describe(e)}) and was dropped', 'serialise');
      d.count('invalid', category);
      return false;
    }
    if (!d.push(category, s)) return false;
    _emit(category, r);
    d.schedule(category == 'error' || d.size >= _o.flushAt ? 0 : _o.flushIntervalMs);
    return true;
  }

  void _track(String name, Map<String, Object?>? properties, {bool internal = false, String? eventId, DateTime? timestamp, Props? campaign}) {
    final d = _d;
    if (d == null || !_events) return;
    if (name.isEmpty || (name.startsWith(r'$') && !internal)) {
      _log.warn(name.isEmpty ? 'track needs an event name; nothing was sent' : 'event names starting with \$ are reserved; one was not sent');
      return d.count('invalid', 'event');
    }
    if (!_allowed('event')) return;
    final who = _actor();
    final context = {..._context(), ...?campaign};
    final payload = clean({..._props, ...?properties}, _redact, keys: maxProps - context.length - 5);
    final trace = _current;
    final record = {
      'name': name,
      'event_id': _eventId(eventId),
      'timestamp': iso(timestamp ?? _now),
      ...who,
      'trace_id': trace.id,
      'span_id': trace.span,
      'payload': payload,
      'context': context,
    };
    _submit('event', record, _o.beforeTrack, _eventRate, who['user_id'] ?? who['device_id']);
  }

  /// Sends set, setOnce and unset exactly as given, never merged with earlier calls (spec section 5).
  void _traits(String? user, Object? set, Object? setOnce, Object? unset) {
    final d = _d;
    if (d == null) return;
    final parsed = parseTraits(set, setOnce, unset);
    for (final drop in parsed.drops) {
      _log.warn('a trait was dropped: ${drop.code}', 'trait ${drop.code}');
    }
    if ([set, setOnce].whereType<Map>().any((m) => m.values.contains(null))) {
      _log.warn('null trait values were refused; use unsetTraits to remove a key');
    }
    final who = _actor();
    final id = user ?? who['user_id'];
    if (id == null && who['device_id'] == null) return _log.warn('traits need a known user or device; nothing was sent');
    if (user == null && parsed.set.isEmpty && parsed.setOnce.isEmpty && parsed.unset.isEmpty) return;
    _submit('identify', {
      'device_id': ?who['device_id'],
      'user_id': ?id,
      'timestamp': iso(_now),
      if (parsed.set.isNotEmpty) r'$set': parsed.set,
      if (parsed.setOnce.isNotEmpty) r'$set_once': parsed.setOnce,
      if (parsed.unset.isNotEmpty) r'$unset': parsed.unset,
    });
  }

  /// The error valve (spec section 7.4): [limit] of one [key] a window, or with [trickle] [limit] and then one a
  /// window. At most 50 keys are remembered, the least recently seen forgotten first.
  bool _admit(String key, int limit, int windowMs, [bool trickle = false]) {
    final t = mono();
    var (sent, since) = _valve.remove(key) ?? (0, t);
    final due = t - since >= windowMs;
    if (due && !trickle) (sent, since) = (0, t);
    final ok = sent < limit || (trickle && due);
    _valve[key] = (sent + 1, trickle && ok ? t : since);
    if (_valve.length > 50) _valve.remove(_valve.keys.first);
    return ok;
  }

  String _capture(Object? error, StackTrace? stack, bool handled, String level, String mechanism, Map<String, Object>? tags,
      Map<String, Object?>? context, List<String>? fingerprint, {bool message = false, String? eventId, DateTime? timestamp}) {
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
    final what = '${ex['type']}|${ex['value']}|${crash?['file']}|${crash?['line'] ?? crash?['instruction_addr']}';
    final shape = '$what|${who['user_id']}|${who['device_id']}';
    final t = mono();
    _recent.removeWhere((_, at) => t - at > 5000);
    if (_recent.containsKey(shape)) {
      d.count('deduplicated', 'error');
      return '';
    }
    _recent[shape] = t;
    if (!_admit(what, _o.maxErrorsPerMinute, 60000) || (mechanism != 'manual' && !_admit('type ${ex['type']}', 10, 10000, true))) {
      d.count('ratelimit', 'error');
      return '';
    }
    final scope = _scope;
    final record = <String, Object?>{
      'event_id': _eventId(eventId),
      'timestamp': iso(timestamp ?? _now),
      'level': level,
      'environment': _o.environment,
      'release': ?_release,
      ...who,
      'trace_id': _current.id,
      'span_id': _current.span,
      'exceptions': e.exceptions,
      if (e.image != null) 'debug_meta': {'images': [e.image]},
      'mechanism': {'type': mechanism, 'handled': handled, 'synthetic': e.synthetic},
      'breadcrumbs': [...scope._crumbs],
      'tags': {
        ...scope._tags,
        for (final MapEntry(:key, :value) in (tags ?? const <String, Object>{}).entries)
          if (key.isNotEmpty) cut(key, 32): ?(sensitive(key, _redact) ? filtered : tagValue(value)),
      },
      'context': {..._context(), ...scope._context, ...clean(context, _redact)},
      if (fingerprint != null) 'fingerprint': [for (final p in fingerprint.take(8)) cut(p, 128)],
    };
    _fatal = !handled;
    try {
      return _submit('error', record, _o.beforeSend, _errorRate) ? record['event_id'] as String : '';
    } finally {
      _fatal = false;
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
  /// shows a screen, such as a push handler's, sends neither. The first time the app is shown, a first launch or
  /// a new version is announced, and a URL that opens the app is a `$deep_link`.
  void Function() _lifecycle() {
    var away = true, opened = false;
    void open() {
      if (!away) return;
      away = false;
      // The time zone has no change event, so the context is read again on every return.
      _info = null;
      if (opened) _d?.online();
      _announce = true;
      _launch();
      _track(r'$app_open', {r'$from_background': opened}, internal: true);
      opened = true;
    }

    final binding = WidgetsBinding.instance;
    if (binding.lifecycleState == AppLifecycleState.resumed) open();
    final listener = AppLifecycleListener(
      onStateChange: (state) => _guard('lifecycle', () {
        if (state == AppLifecycleState.resumed) return open();
        if (state == AppLifecycleState.hidden && !away) {
          away = true;
          _track(r'$app_background', null, internal: true);
        }
        if (state == AppLifecycleState.inactive || state == AppLifecycleState.hidden) {
          save();
          _d?.flush();
        }
      }),
    );
    final changes = _Changes(this);
    binding.addObserver(changes);
    // In a browser every address is a route, and the first screen says where the visit began.
    final first = kIsWeb ? '/' : binding.platformDispatcher.defaultRouteName;
    if (first.isNotEmpty && first != '/') deepLink(first);
    return () {
      _announce = false;
      listener.dispose();
      binding.removeObserver(changes);
    };
  }

  // The public API. Every call is guarded, and calls made before storage is read wait for it.

  /// [eventId], a UUID, makes a retry of the same call the same event; [timestamp] is when it happened, when
  /// that is not now.
  void track(String name, [Map<String, Object?>? properties, String? eventId, DateTime? timestamp]) =>
      _when(() => _track(name, properties, eventId: eventId, timestamp: timestamp), 'event');

  /// A screen view: `$screen` with the screen's name, which also becomes `$route` on what follows, and a new trace,
  /// which requests made from now on carry even before storage is read.
  /// A name that is a path or a link is reduced like a page URL (spec section 19.5): no query or fragment, each
  /// email or token segment `*`, its campaign parameters in the event's context.
  void screen(String name, [Map<String, Object?>? properties]) => _guard('screen', () {
        final from = campaign(name);
        name = reduceScreen(name);
        if (name.isEmpty) return _log.warn('screen needs a name; nothing was sent');
        if (name == _screen) return;
        _page.addBreadcrumb(category: 'navigation', data: {'from': ?_screen, 'to': name});
        _screen = name;
        _trace = _newTrace();
        _when(() => _track(r'$screen', {...?properties, r'$screen_name': name}, internal: true, campaign: from), 'event');
      });

  /// `$deep_link` for a URL that opened the app, with `$url` reduced like a page URL and its campaign parameters
  /// in the event's context. The lifecycle integration calls this for the links Flutter routes; call it for the
  /// ones a plugin hands you.
  void deepLink(String url) => _when(() {
        final reduced = reduceLink(url);
        final t = mono();
        if (url.isEmpty || (reduced == _link.$1 && t - _link.$2 < 1000)) return;
        _link = (reduced, t);
        _track(r'$deep_link', {r'$url': reduced}, internal: true, campaign: campaign(url));
      }, 'event');

  /// Links this device to a person and sets traits. A number is an id too.
  void identify(Object userId, {Map<String, Object?>? set, Map<String, Object?>? setOnce}) => _when(() {
        final d = _d;
        if (d == null) return;
        final id = validId(userId);
        if (id == null) {
          _log.warn('identify was given something that is not a user id; nothing was sent');
          return d.count('invalid', 'identify');
        }
        if (!_allowed('event')) return;
        _setUser(id);
        if (_actor()['user_id'] == null) return;
        _traits(id, set, setOnce, null);
      }, 'identify');

  void setTraits({Map<String, Object?>? set, Map<String, Object?>? setOnce}) => _when(() => _traits(null, set, setOnce, null), 'identify');

  void unsetTraits(List<String> keys) => _when(() => _traits(null, null, null, keys), 'identify');

  /// `setUser(null)` is `reset()`: logout.
  void setUser(Object? userId) => _when(() => _setUser(userId));

  /// Logout: a new device id, no user, session, registered properties, tags or breadcrumbs. Consent stays.
  void reset() => _when(_reset);

  /// Properties added to every event, kept across launches.
  void register(Map<String, Object?> properties) => _when(() {
        _props.addAll(redactDeep(_r, clean(properties, _redact), maxString) as Props);
        _propsChanged();
      });

  void registerOnce(Map<String, Object?> properties) => _when(() {
        (redactDeep(_r, clean(properties, _redact), maxString) as Props).forEach((k, v) => _props.putIfAbsent(k, () => v));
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

  /// Returns the error's `event_id`, or '' when it was dropped or reported before storage was read. [eventId], a
  /// UUID, makes a retry of the same call the same occurrence.
  String captureException(Object? error,
      {StackTrace? stackTrace, bool handled = true, TasalioLevel level = TasalioLevel.error, String mechanism = 'manual', Map<String, Object>? tags,
      Map<String, Object?>? context, List<String>? fingerprint, String? eventId, DateTime? timestamp}) {
    String run() =>
        _guard('captureException',
            () => _capture(error, stackTrace, handled, level.name, mechanism, tags, context, fingerprint, eventId: eventId, timestamp: timestamp)) ??
        '';
    if (_waiting == null) return run();
    _when(run, 'error');
    return '';
  }

  String captureMessage(String message,
      {TasalioLevel level = TasalioLevel.info, bool handled = true, Map<String, Object>? tags, Map<String, Object?>? context, List<String>? fingerprint,
      String? eventId, DateTime? timestamp}) {
    String run() {
      if (message.isEmpty) {
        _log.warn('captureMessage needs a message');
        return '';
      }
      return _guard('captureMessage',
              () => _capture(message, null, handled, level.name, 'manual', tags, context, fingerprint, message: true, eventId: eventId, timestamp: timestamp)) ??
          '';
    }

    if (_waiting == null) return run();
    _when(run, 'error');
    return '';
  }

  /// `true` when every record queued now was accepted (spec section 16.2). It tries at once, past the SDK's own
  /// backoff, never past a wait the server asked for. Called from a hook, a listener or the transport it answers
  /// `false` at once, and so it does while storage waits for the app to be opened.
  Future<bool> flush([int? timeoutMs]) async {
    if (_inside > 0 || Zone.current[_sendingKey] == this || !(_front?.isCompleted ?? true)) return false;
    if (!_go.isCompleted && _waiting != null) await _go.future;
    final d = _d;
    if (d == null || _off) return true;
    if (_closing != null || d.stopped) return false;
    _emit('flush');
    final p = d.flush(true);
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
      if (!(_front?.isCompleted ?? true)) _front!.complete();
      if (!_go.isCompleted) await _go.future;
      var ok = _off;
      if (!d.stopped) {
        _emit('flush');
        ok = await d.flush(true).timeout(Duration(milliseconds: timeoutMs ?? _o.shutdownTimeoutMs), onTimeout: () => false);
        if (d.size > 0) _log.warn('${d.size} record(s) were still unsent at close; they are kept for the next launch');
      }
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

  /// `traceparent` and `baggage` for a request to [url] when its host is one of `tracePropagationTargets` or a
  /// subdomain of one, else nothing (spec section 4.4). The parent id is the span id the app's own records carry
  /// on this screen. [baggage] is the request's own: its members are kept and Tasalio's added once; with no identity,
  /// as before storage is read, it is left as it is. A request that already carries a [traceparent] keeps it, and
  /// gets no `tracestate` of ours.
  Map<String, String> traceHeaders(Object url, [String? baggage, String? traceparent]) =>
      _guard('traceHeaders', () {
        final u = url is Uri ? url : Uri.tryParse(str(url));
        if (_d == null || u == null || '$u'.startsWith(_host) || !aimedAt(_o.tracePropagationTargets, u)) return const <String, String>{};
        final own = traceparent == null || traceparent.trim().isEmpty;
        final ids = _waiting == null ? _actor() : const <String, String>{};
        final ours = [
          for (final k in ['device_id', 'session_id'])
            if (ids[k] != null) 'tasalio.$k=${Uri.encodeComponent(ids[k]!)}',
        ];
        return {
          if (own) 'traceparent': '00-${_trace.id}-${_trace.span}-${_trace.sampled ? '01' : '00'}',
          if (ours.isNotEmpty)
            'baggage': [
              for (final p in (baggage ?? '').split(',').map((p) => p.trim()))
                if (p.isNotEmpty && !p.startsWith('tasalio.')) p,
              ...ours,
            ].join(','),
          if (own) 'tracestate': ?_trace.state,
        };
      }) ??
      const {};

  /// Reports uncaught errors of an isolate the app spawned, until it exits or the returned function is called.
  /// The root isolate is covered by the error handlers; Tasalio calls inside another isolate do nothing there.
  void Function() watchIsolate(Object isolate) =>
      _guard('watchIsolate', () {
        late final void Function() stop;
        stop = watchErrors(isolate, (e, s) => captureException(e, stackTrace: s, handled: false, mechanism: 'uncaught'), () => _watching.remove(stop));
        _watching.add(stop);
        return stop;
      }) ??
      () {};
}

/// Screen size and locale changes, and the links the platform routes to a running app.
class _Changes with WidgetsBindingObserver {
  _Changes(this._c);
  final TasalioClient _c;

  @override
  void didChangeMetrics() => _c._info = null;

  @override
  void didChangeLocales(List<Locale>? locales) => _c._info = null;

  @override
  Future<bool> didPushRouteInformation(RouteInformation routeInformation) async {
    if (!kIsWeb) _c.deepLink(routeInformation.uri.toString());
    return false;
  }
}

/// The app's one Tasalio client, behind static calls that are safe before `init` and after `close`.
abstract final class Tasalio {
  static TasalioClient? _client;
  static var _warned = false;

  /// Where identity and the unsent queue are kept. Tests point it elsewhere.
  @visibleForTesting
  static Future<String> Function() storageDirectory = () async => (await getApplicationSupportDirectory()).path;

  /// The app's `<version>+<build number>`: the pubspec's, compiled in, else a Linux bundle's.
  @visibleForTesting
  static String? Function() build = () => _buildName.isEmpty ? bundleVersion() : (_buildNumber.isEmpty ? _buildName : '$_buildName+$_buildNumber');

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

  static void track(String name, [Map<String, Object?>? properties, String? eventId, DateTime? timestamp]) =>
      _get()?.track(name, properties, eventId, timestamp);
  static void screen(String name, [Map<String, Object?>? properties]) => _get()?.screen(name, properties);
  static void deepLink(String url) => _get()?.deepLink(url);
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
          List<String>? fingerprint, String? eventId, DateTime? timestamp}) =>
      _get()?.captureException(error,
          stackTrace: stackTrace, handled: handled, level: level, tags: tags, context: context, fingerprint: fingerprint, eventId: eventId, timestamp: timestamp) ??
      '';
  static String captureMessage(String message,
          {TasalioLevel level = TasalioLevel.info, bool handled = true, Map<String, Object>? tags, Map<String, Object?>? context, List<String>? fingerprint,
          String? eventId, DateTime? timestamp}) =>
      _get()?.captureMessage(message,
          level: level, handled: handled, tags: tags, context: context, fingerprint: fingerprint, eventId: eventId, timestamp: timestamp) ??
      '';
  static Future<bool> flush([int? timeoutMs]) => _get()?.flush(timeoutMs) ?? Future.value(true);
  static Future<bool> close([int? timeoutMs]) => _get()?.close(timeoutMs) ?? Future.value(true);
  static void optIn() => _get()?.optIn();
  static void optOut() => _get()?.optOut();
  static String? getDeviceId() => _get()?.getDeviceId();
  static String? getSessionId() => _get()?.getSessionId();
  static String? getReplayId() => null;
  static Map<String, String> traceHeaders(Object url, [String? baggage, String? traceparent]) =>
      _client?.traceHeaders(url, baggage, traceparent) ?? const {};
  static void Function() watchIsolate(Object isolate) => _get()?.watchIsolate(isolate) ?? () {};
  static void addIntegration(TasalioIntegration integration) => _get()?.use(integration);
}
