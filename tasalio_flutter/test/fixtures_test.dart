import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:ui' show AppLifecycleState;

import 'package:flutter_test/flutter_test.dart';
import 'package:tasalio_flutter/src/client.dart' show detectRelease;
import 'package:tasalio_flutter/src/data.dart';
import 'package:tasalio_flutter/src/queue.dart';
import 'package:tasalio_flutter/src/stack.dart';
import 'package:tasalio_flutter/tasalio_flutter.dart';

Map<String, dynamic> load(String name) => jsonDecode(File(name).readAsStringSync()) as Map<String, dynamic>;
final skipped = (load('../tasalio-spec.json')['skipped'] as Map).cast<String, String>();
final capabilities = (load('../tasalio-spec.json')['capabilities'] as List).cast<String>();
List<Map<String, dynamic>> cases(String file, String key) => (load('../spec/fixtures/$file.json')[key] as List).cast<Map<String, dynamic>>();
const key = 'tsl_pk_test';
const secret = 'paid with xyz_sk_4eC39HqLyjWDarjtT1zdp7dc';

class Wire {
  Wire(this.endpoint, this.kind, this.value);
  final String endpoint, kind;
  final Map value;
}

/// An in-process ingest: answers scripted responses in order, then 202, and keeps every request.
class Ingest {
  Ingest(List? respond, this.config, this.configStatus) : respond = [...?respond];
  final List respond;
  final Object? config;
  final int configStatus;
  final requests = <({String path, Map json})>[];
  final wire = <Wire>[];
  final reports = <Map>[];
  final bodies = <String>[];
  var unreachable = false;

  Future<TasalioReply> client(String method, Uri url, Map<String, String> headers, List<int> body) async {
    if (url.path == '/v1/config') {
      return (status: configStatus, headers: <String, String>{}, body: jsonEncode(config ?? {}));
    }
    if (unreachable) await Completer<void>().future;
    final raw = headers['Content-Encoding'] == 'gzip' ? gzip.decode(body) : body;
    bodies.add(utf8.decode(raw));
    final json = jsonDecode(bodies.last) as Map;
    final path = url.path;
    requests.add((path: path, json: json));
    void push(String kind, Object? list) => wire.addAll([for (final v in (list as List? ?? const [])) Wire(path, kind, v as Map)]);
    if (path == '/v1/batch') {
      push('item', json['batch']);
      push('identify', json['identify']);
      reports.addAll(((json['client_report'] as Map?)?['discarded'] as List? ?? const []).cast<Map>());
    } else {
      push('item', json['errors']);
    }
    final i = respond.indexWhere((r) => r['endpoint'] == null || r['endpoint'] == path);
    final r = i >= 0 ? respond.removeAt(i) as Map : {'status': 202, 'body': {'received': 1, 'rejected': 0, 'errors': []}};
    if (r['status'] == 0) throw TimeoutException('no answer');
    final answer = {for (final MapEntry(:key, :value) in ((r['headers'] as Map?) ?? const {}).entries) '$key'.toLowerCase(): '$value'};
    return (status: r['status'] as int, headers: answer, body: r['body'] == null ? '' : jsonEncode(r['body']));
  }

  int count(String endpoint) => requests.where((r) {
        if (r.path != endpoint) return false;
        if (endpoint != '/v1/batch') return true;
        return (r.json['batch'] as List).length + (r.json['identify'] as List).length > 0;
      }).length;
}

/// The runner's clock for `advance`: a timer made inside [run] waits for it, and so does the SDK's monotonic clock.
/// Nothing else moves it, so only `advance` fires a hold, a backoff or the sender's timers.
class FakeClock {
  final _base = mono();
  var _now = 0;
  final _timers = <_FakeTimer>[];

  int read() => _base + _now;

  Future<T> run<T>(Future<T> Function() body) async {
    final real = mono;
    mono = read;
    try {
      return await runZoned(body,
          zoneSpecification: ZoneSpecification(
            createTimer: (self, parent, zone, d, f) =>
                d <= Duration.zero ? parent.createTimer(zone, d, f) : _add(d, null, zone.bindCallback(f)),
            createPeriodicTimer: (self, parent, zone, d, f) => _add(d, zone.bindUnaryCallback(f), null),
          ));
    } finally {
      mono = real;
    }
  }

  _FakeTimer _add(Duration d, void Function(Timer)? periodic, void Function()? once) {
    final t = _FakeTimer(this, _now + d.inMilliseconds, d.inMilliseconds, periodic, once);
    _timers.add(t);
    return t;
  }

  Future<void> advance(int ms) async {
    final end = _now + ms;
    for (;;) {
      final due = _timers.where((t) => t.at <= end).toList()..sort((a, b) => a.at.compareTo(b.at));
      if (due.isEmpty) break;
      final t = due.first;
      _now = max(_now, t.at);
      t.fire();
      for (var i = 0; i < 20; i++) {
        await Future<void>.delayed(Duration.zero);
      }
    }
    _now = end;
  }
}

class _FakeTimer implements Timer {
  _FakeTimer(this._clock, this.at, this._every, this._periodic, this._once);
  final FakeClock _clock;
  int at;
  final int _every;
  final void Function(Timer)? _periodic;
  final void Function()? _once;
  @override
  var tick = 0;

  void fire() {
    tick++;
    if (_periodic == null) {
      _clock._timers.remove(this);
      _once!();
    } else {
      at += max(1, _every);
      _periodic(this);
    }
  }

  @override
  bool get isActive => _clock._timers.contains(this);

  @override
  void cancel() => _clock._timers.remove(this);
}

bool empty(Object? v) => v == null || v == '' || (v is List && v.isEmpty) || (v is Map && v.isEmpty);

bool matchesWant(Object? want, Object? have, Map<String, Object?> memory) {
  if (want == null) return empty(have);
  if (want == 'any') return !empty(have);
  if (want is List) return have is List && [for (var i = 0; i < want.length; i++) i < have.length && matchesWant(want[i], have[i], memory)].every((x) => x);
  if (want is Map) {
    if (want.containsKey('contains')) return have is String && have.contains('${want['contains']}');
    if (want.containsKey('pattern')) return have is String && RegExp('${want['pattern']}').hasMatch(have);
    if (want.containsKey('equals')) return have == memory[want['equals']];
    return have is Map && want.entries.every((e) => matchesWant(e.value, have[e.key], memory));
  }
  return want == have;
}

void check(Map ex, Ingest ingest, List<String> logged, Directory dir) {
  final memory = <String, Object?>{};
  Wire? find(Map entry) => ingest.wire.where((w) {
        if (entry['endpoint'] != null && w.endpoint != entry['endpoint']) return false;
        final kind = ['item', 'identify'].where(entry.containsKey).firstOrNull;
        if (kind == null || w.kind != kind || !matchesWant(entry[kind], w.value, memory)) return false;
        for (final MapEntry(:key, :value) in ((entry['same'] as Map?) ?? const {}).entries) {
          if (w.value[key] != memory[value]) return false;
        }
        for (final MapEntry(:key, :value) in ((entry['differs'] as Map?) ?? const {}).entries) {
          if (empty(w.value[key]) || w.value[key] == memory[value]) return false;
        }
        final keys = entry['maxTopLevelKeys'] as Map?;
        if (keys != null && {for (final f in keys['of'] as List) ...((w.value[f] as Map?) ?? const {}).keys}.length > (keys['max'] as int)) return false;
        return true;
      }).firstOrNull;
  final shown = jsonEncode([for (final w in ingest.wire) w.value]);
  for (final entry in (ex['sent'] as List? ?? const []).cast<Map>()) {
    final w = find(entry);
    expect(w, isNotNull, reason: 'sent ${jsonEncode(entry)}\nwire: ${shown.length > 3000 ? shown.substring(0, 3000) : shown}');
    for (final MapEntry(:key, :value) in ((entry['capture'] as Map?) ?? const {}).entries) {
      memory['$value'] = w!.value[key];
    }
  }
  for (final entry in (ex['notSent'] as List? ?? const []).cast<Map>()) {
    expect(find(entry), isNull, reason: 'notSent ${jsonEncode(entry)}');
  }
  for (final MapEntry(:key, :value) in ((ex['requests'] as Map?) ?? const {}).entries) {
    expect(ingest.count('$key'), value, reason: 'requests $key');
  }
  for (final MapEntry(:key, :value) in ((ex['errorCount'] as Map?) ?? const {}).entries) {
    expect(ingest.wire.where((w) => w.endpoint == '/v1/errors' && (w.value['exceptions'] as List).first['value'] == key).length, value, reason: 'errorCount $key');
  }
  for (final r in (ex['report'] as List? ?? const []).cast<Map>()) {
    final sum = ingest.reports.where((x) => x['reason'] == r['reason'] && x['category'] == r['category']).fold<num>(0, (s, x) => s + (x['quantity'] as num));
    expect(sum, r['quantity'] ?? greaterThan(0), reason: 'report ${jsonEncode(r)} in ${jsonEncode(ingest.reports)}');
  }
  for (final MapEntry(:key, :value) in ((ex['itemCount'] as Map?) ?? const {}).entries) {
    expect(ingest.wire.where((w) => w.endpoint == key && w.kind == 'item').length, value, reason: 'itemCount $key');
  }
  for (final s in (ex['neverSent'] as List? ?? const []).cast<String>()) {
    for (final body in ingest.bodies) {
      expect(body.contains(s.replaceAll(r'$key', key)), false, reason: 'neverSent $s in ${body.length > 2000 ? body.substring(0, 2000) : body}');
    }
  }
  if (ex['strictJson'] == true) {
    for (final body in ingest.bodies) {
      final bare = body.replaceAll(RegExp(r'"(?:[^"\\]|\\.)*"'), '""');
      expect(RegExp(r'NaN|Infinity').hasMatch(bare), false, reason: 'strict JSON: $bare');
      expect(RegExp(r'\\ud[89ab][0-9a-f]{2}(?!\\ud[c-f])', caseSensitive: false).hasMatch(body), false, reason: 'a lone surrogate was sent');
    }
  }
  if (ex['maxStringBytes'] case final int max) {
    void walk(Object? v) {
      if (v is String) expect(bytes(v), lessThanOrEqualTo(max), reason: v);
      if (v is Map) v.values.forEach(walk);
      if (v is List) v.forEach(walk);
    }

    ingest.wire.where((w) => w.endpoint == '/v1/batch').forEach((w) => walk(w.value));
  }
  if (ex['sideEffects'] case final int n) expect(sideEffects, n, reason: 'the app\'s code ran while its data was read');
  final want = ex['logged'];
  if (want is List) {
    for (final level in want) {
      expect(logged, contains(level), reason: 'logged $level');
    }
  } else if (want is Map) {
    expect(logged.where((l) => l == want['level']).length, want['count'], reason: 'logged $want');
  }
  final file = File('${dir.path}/tasalio.json');
  final stored = file.existsSync() ? (jsonDecode(file.readAsStringSync()) as Map).keys.toList() : const [];
  final queue = Directory('${dir.path}/tasalio_queue');
  if (ex['storage'] == 'empty') expect([...stored, if (queue.existsSync()) ...queue.listSync()], isEmpty, reason: 'storage empty');
  if (ex['storage'] is List) expect(stored.where((k) => !(ex['storage'] as List).contains(k)), isEmpty, reason: 'storage holds only the listed keys');
}

class Thrown implements Exception {
  Thrown(this.message);
  final String message;
}

/// Every access throws: a getter or serialiser that fails.
class ThrowingMap extends MapBase<String, Object?> {
  Never _no() => throw StateError('this accessor throws');
  @override
  Object? operator [](Object? key) => _no();
  @override
  void operator []=(String key, Object? value) => _no();
  @override
  void clear() => _no();
  @override
  Iterable<String> get keys => _no();
  @override
  Object? remove(Object? key) => _no();
  @override
  String toString() => _no();
}

class SelfReplicating {
  SelfReplicating toJson() => SelfReplicating();
}

var sideEffects = 0;

/// Every hook a Dart object has counts a call.
class SideEffect {
  String get label => '${++sideEffects}';
  Map<String, Object?> toJson() => {'n': ++sideEffects};
  @override
  String toString() => '${++sideEffects}';
  @override
  int get hashCode => ++sideEffects;
  @override
  bool operator ==(Object other) => ++sideEffects < 0;
  @override
  Type get runtimeType {
    sideEffects++;
    return SideEffect;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => ++sideEffects;
}

/// An error and the stack it is reported with.
class Stacked {
  Stacked(this.error, this.stack);
  final Object error;
  final StackTrace stack;
}

Object? hostile(String kind) {
  switch (kind) {
    case 'cycle':
      final m = <String, Object?>{};
      m['a'] = {'b': m};
      return m;
    case 'throwing_accessor':
      return ThrowingMap();
    case 'self_replicating':
      return SelfReplicating();
    case 'no_json_form':
      return {'nan': double.nan, 'inf': double.infinity, 'fn': () {}, 'sym': #sym, 'big': BigInt.one};
    case 'deep':
      Object v = 'bottom';
      for (var i = 0; i < 20000; i++) {
        v = [v];
      }
      return v;
    case 'huge':
      return 'x' * (5 << 20);
    case 'bad_text':
      return 'a${String.fromCharCode(0xd800)}b';
    case 'integer':
      return 42;
    case 'object':
      return <String, Object?>{};
    case 'list_of_null':
      return [null];
    case 'side_effect':
      return SideEffect();
    case 'huge_stack':
      return Stacked(Exception('huge'), StackTrace.fromString('#0      ${'x' * (10 << 20)} (package:shop/cart.dart:1:1)'));
  }
  return null;
}

/// `error(m)`, `props(n)`, `hostile(kind)`, `repeat(s,n)` and `$key` in fixture args.
Object? render(Object? v) {
  if (v is String) {
    String fill(String s) => s.replaceAllMapped(RegExp(r'repeat\(([^,)]*),(\d+)\)'), (m) => m[1]! * int.parse(m[2]!)).replaceAll(r'$key', key);
    final m = RegExp(r'^(error|props|hostile)\((.*)\)$', dotAll: true).firstMatch(v);
    if (m?[1] == 'error') return Exception(fill(m![2]!));
    if (m?[1] == 'props') return {for (var i = 0; i < int.parse(m![2]!); i++) 'p$i': 'v$i'};
    if (m?[1] == 'hostile') return hostile(m![2]!);
    return fill(v);
  }
  if (v is List) return v.map(render).toList();
  if (v is Map) return <String, Object?>{for (final e in v.entries) '${e.key}': render(e.value)};
  return v;
}

/// The nearest value of each Dart parameter type, as the fixtures' notes ask for typed languages.
String text(Object? v) => v is String ? v : (v == null ? '' : (v is int ? '$v' : '[object]'));
Map<String, Object?>? map(Object? v) => v is Map<String, Object?> ? v : null;
Map readable(Object? v) => v is Map && v is! ThrowingMap ? v : const {};

TasalioOptions options(Map o, Ingest ingest, List<String> logged) {
  final hooks = o['hooks'];
  final throws = hooks == 'allThrow';
  Map<String, Object?>? fail(Map<String, Object?> _) => throw StateError('hook');
  Map<String, Object?>? reenter(Map<String, Object?> e) {
    Tasalio.track('from a hook');
    Tasalio.captureMessage('from a hook');
    Tasalio.flush();
    return e;
  }

  final TasalioHook? send = switch (hooks) {
    'allThrow' => fail,
    'reentrant' => reenter,
    'addSecret' => (e) => {...e, 'exceptions': [{...(e['exceptions'] as List).first as Map, 'value': secret}, ...(e['exceptions'] as List).skip(1)]},
    _ => null,
  };
  final TasalioHook? track = switch (hooks) {
    'allThrow' => fail,
    'reentrant' => reenter,
    'addSecret' => (e) => {...e, 'payload': {...e['payload'] as Map, 'note': secret}},
    'poisonProperty' => (e) => e['name'] == 'poison' ? {...e, 'poison': BigInt.one} : e,
    _ => null,
  };
  return TasalioOptions(
    key: o.containsKey('key') ? o['key'] as String? : key,
    host: 'https://ingest.test',
    enabled: o['enabled'] as bool? ?? true,
    transport: o['transport'] == 'throws' ? (_, _, _, _) => throw StateError('transport') : ingest.client,
    logger: o['logger'] == 'throws' ? (_, _) => throw StateError('logger') : (level, _) => logged.add(level),
    consent: TasalioConsent.values.byName(o['consent'] as String? ?? 'granted'),
    cookielessMode: const {'always': TasalioCookieless.always, 'never': TasalioCookieless.never}[o['cookielessMode']] ?? TasalioCookieless.onReject,
    eventSampleRate: (o['eventSampleRate'] as num?)?.toDouble(),
    release: o['release'] as String?,
    shutdownTimeoutMs: o['shutdownTimeoutMs'] as int? ?? 2000,
    maxBatchSize: o['maxBatchSize'] as int? ?? 50,
    redactValues: (o['redactValues'] as List?)?.cast<String>() ?? const [],
    beforeSend: send,
    beforeBreadcrumb: throws ? fail : null,
    beforeTrack: track,
    defaultIntegrations: false,
  );
}

/// The fake clock of a scenario that has an `advance` step.
FakeClock? clock;

/// A cold start of the app, `{version, build, storage}`: the scenario's test sets it up.
late Future<void> Function(Map app) launch;

dynamic call(Map step, List args, Future<Object?> Function(List steps) nested, {TasalioScope? scope}) {
  Object? a(int i) => i < args.length ? args[i] : null;
  final s = scope;
  switch (step['do']) {
    case 'track':
      return Tasalio.track(text(a(0)), map(a(1)), readable(a(2))['eventId'] as String?);
    case 'identify':
      return Tasalio.identify(a(0) is int ? a(0)! : text(a(0)), set: map(a(1)), setOnce: map(a(2)));
    case 'setUser':
      final v = a(0);
      return s == null ? Tasalio.setUser(v is Map<String, Object?> && v is! ThrowingMap ? v['id'] : v) : null;
    case 'register':
      return s == null ? Tasalio.register(map(a(0)) ?? {}) : null;
    case 'registerOnce':
      return s == null ? Tasalio.registerOnce(map(a(0)) ?? {}) : null;
    case 'unregister':
      return Tasalio.unregister(text(a(0)));
    case 'setTag':
      return (s?.setTag ?? Tasalio.setTag)(text(a(0)), a(1) ?? '');
    case 'setTags':
      return (s?.setTags ?? Tasalio.setTags)({for (final e in readable(a(0)).entries) '${e.key}': e.value ?? ''});
    case 'setContext':
      if (args.length == 1 && a(0) is Map) {
        for (final e in readable(a(0)).entries) {
          (s?.setContext ?? Tasalio.setContext)('${e.key}', e.value);
        }
        return null;
      }
      return (s?.setContext ?? Tasalio.setContext)(text(a(0)), a(1));
    case 'addBreadcrumb':
      final c = readable(a(0));
      return (s?.addBreadcrumb ?? Tasalio.addBreadcrumb)(message: c.isEmpty ? text(a(0)) : '${c['message']}', data: map(c['data']));
    case 'captureException':
      final h = readable(a(1));
      final e = a(0);
      return Tasalio.captureException(e is Stacked ? e.error : e,
          stackTrace: e is Stacked ? e.stack : null,
          handled: h['handled'] != false,
          context: map(h['context']),
          tags: (h['tags'] as Map?)?.map((k, v) => MapEntry('$k', v as Object)),
          eventId: h['eventId'] as String?);
    case 'captureMessage':
      return Tasalio.captureMessage(text(a(0)), handled: readable(a(1))['handled'] != false);
    case 'withScope':
      return step['steps'] == null ? null : Tasalio.withScope((_) => nested(step['steps'] as List));
    case 'scope':
      return Tasalio.withScope((scope) async {
        for (final inner in (step['steps'] as List).cast<Map>()) {
          await call(inner, render(inner['args'] ?? []) as List, nested, scope: scope);
        }
      });
    case 'flush':
      return Tasalio.flush(a(0) is int ? a(0) as int : null);
    case 'close':
      return Tasalio.close(a(0) is int ? a(0) as int : null);
    case 'reset':
      return Tasalio.reset();
    case 'optIn':
      return Tasalio.optIn();
    case 'optOut':
      return Tasalio.optOut();
    case 'launch':
      return launch(readable(a(0)));
    case 'openDeepLink':
      return Tasalio.deepLink(text(a(0)));
  }
  return null; // a method this SDK does not have: page, enterScope, scopeFromRequest, addPendingWork, flushIfServerless
}

Future<Object?> run(List steps, Map<String, Future<Object?>?> state) async {
  for (final step in steps.cast<Map>()) {
    final cap = step['capability'];
    if (cap != null && !capabilities.contains(cap)) continue;
    switch (step['do']) {
      case 'value':
        return (step['args'] as List).first;
      case 'throw':
        throw Thrown('${(step['args'] as List).first}');
      case 'yield':
        await Future<void>.delayed(Duration.zero);
        continue;
      case 'advance':
        await clock!.advance((step['args'] as List).first as int);
        continue;
      case 'awaitClose':
        final out = await state['closing'];
        if (step.containsKey('returns')) expect(out, step['returns']);
        continue;
      case 'parallel':
        await Future.wait([for (final b in step['branches'] as List) run(b as List, state)]);
        continue;
      case 'repeat':
        for (var i = 0; i < ((step['args'] as List).first as int); i++) {
          await run(step['steps'] as List, state);
        }
        continue;
    }
    Object? out;
    Object? threw;
    final args = render(step['args'] ?? []) as List;
    final watch = Stopwatch()..start();
    try {
      final pending = call(step, args, (s) => run(s, state));
      if (step['do'] == 'close' && step['await'] == false) {
        state['closing'] = pending;
        continue;
      }
      out = await pending;
    } catch (e) {
      threw = e;
    }
    if (step['withinMs'] != null) expect(watch.elapsedMilliseconds, lessThan(step['withinMs'] as int), reason: '${step['do']} blocked');
    if (step['throws'] != null) {
      expect(threw is Thrown ? threw.message : '$threw', step['throws'], reason: '${step['do']} throws');
    } else if (threw != null) {
      throw threw;
    }
    if (step.containsKey('returns')) expect(out, step['returns'], reason: '${step['do']} returns');
  }
  return null;
}

void main() {
  final binding = TestWidgetsFlutterBinding.ensureInitialized();
  late Directory dir;
  setUp(() {
    dir = Directory.systemTemp.createTempSync('tasalio');
    Tasalio.storageDirectory = () async => dir.path;
    // flutter test compiles in this package's own version as the app's from Flutter 3.50
    Tasalio.build = () => null;
  });
  tearDown(() async {
    await Tasalio.close(0);
    dir.deleteSync(recursive: true);
  });

  final all = [
    for (final f in ['scenarios', 'consent', 'config', 'redaction']) ...cases(f, 'scenarios'),
    ...cases('hostile', 'cases'),
  ].where((s) => capabilities.contains(s['capability']));
  for (final s in all) {
    test(s['name'], skip: skipped[s['name']], () async {
      final config = s['config'] as Map?;
      final min = config?['min_sdk_version'] as Map?;
      final served = min == null ? config : {...config!, 'min_sdk_version': {'tasalio-flutter': min[r'$lib']}};
      final ingest = Ingest(s['respond'] as List?, served, s['configStatus'] as int? ?? 200);
      final o = render(s['options'] ?? {}) as Map;
      // A transport stands for the whole request, name resolution included.
      ingest.unreachable = const ['unreachableHost', 'unresolvableHost'].contains(o[r'$runtime']);
      final logged = <String>[];
      sideEffects = 0;
      launch = (app) async {
        await Tasalio.close(0);
        if (app['storage'] == 'fresh' || app['storage'] == 'unreadable') {
          for (final f in dir.listSync()) {
            f.deleteSync(recursive: true);
          }
        }
        if (app['storage'] == 'unreadable') Directory('${dir.path}/tasalio.json').createSync();
        if (binding.lifecycleState != AppLifecycleState.resumed) binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
        final c = Tasalio.init(options: options({...o, 'release': '${app['version']}+${app['build']}'}, ingest, logged));
        await c.ready;
        c.use(TasalioIntegration.lifecycle());
      };
      Future<void> scenario() async {
        if (!(s['steps'] as List).any((step) => (step as Map)['do'] == 'launch')) await Tasalio.init(options: options(o, ingest, logged)).ready;
        // An app has no page URL: its screen name is the string of that length it sends with every event.
        if (o[r'$runtime'] == 'longUrl') Tasalio.screen('/${'p' * 600}');
        await run(s['steps'] as List, {});
        await Tasalio.client!.save();
      }

      final advancing = jsonEncode(s['steps']).contains('"do":"advance"');
      clock = advancing ? FakeClock() : null;
      await (clock?.run(scenario) ?? scenario());
      check((s['expect'] as Map?) ?? const {}, ingest, logged, dir);
    });
  }

  group('traits.json', () {
    for (final c in cases('traits', 'cases')) {
      test(c['name'], () {
        String fill(String v) => v.replaceAllMapped(RegExp(r'^<<(\d+) x( quoted)?>>$'), (m) {
              final x = 'x' * int.parse(m[1]!);
              return m[2] == null ? x : jsonEncode(x);
            });
        Object? expand(Object? v) => v is String ? fill(v) : (v is Map ? v.map((k, x) => MapEntry(k, expand(x))) : v);
        final input = expand(c['in']) as Map;
        final out = parseTraits(input[r'$set'], input[r'$set_once'], input[r'$unset']);
        final want = expand(c['out']) as Map;
        expect(out.set.map((k, v) => MapEntry(k, jsonEncode(v))), want['set']);
        expect(out.setOnce.map((k, v) => MapEntry(k, jsonEncode(v))), want['setOnce']);
        expect(out.unset, want['unset']);
        expect([for (final d in out.drops) '${d.key}|${d.code}']..sort(), [for (final d in want['drops'] as List) '${d['key']}|${d['code']}']..sort());
      });
    }
  });

  test('sampling.json', () {
    for (final c in cases('sampling', 'cases')) {
      expect(fnv(c['unit'] as String), closeTo(c['hash'] as num, 1e-12), reason: c['unit'] as String);
    }
  });

  group('privacy.json', () {
    Pattern entry(String e) {
      final m = RegExp(r'^/(.+)/([a-z]*)$').firstMatch(e);
      return m == null ? e : RegExp(m[1]!, caseSensitive: !m[2]!.contains('i'));
    }

    final run = <String, Object? Function(String, Map)>{
      'url': (s, _) => reduceUrl(s),
      'page': (s, _) => reduceUrl(s, page: true),
      'screen': (s, _) => reduceScreen(s),
      'text': (s, c) => redactText(s, (c['redactValues'] as List?)?.cast<String>() ?? const []),
      'key': (s, c) => sensitive(s, [for (final e in c['redactedKeys'] as List) entry(e as String)]),
    };
    for (final c in cases('privacy', 'cases').where((c) => capabilities.contains(c['capability']))) {
      test(c['name'], () => expect(run[c['kind']]!(c['in'] as String, c), c['out'] ?? c['filtered']));
    }
  });

  group('responses.json', () {
    // A row with a `fault` is played against a socket that misbehaves that way, in test/faults_test.dart.
    for (final c in cases('responses', 'cases').where((c) => c['fault'] == null)) {
      test(c['name'], () async {
        final want = {...c, ...?(c['client'] as Map?)};
        final h = {
          for (final MapEntry(:key, :value) in ((c['headers'] as Map?) ?? const {}).entries)
            '$key'.toLowerCase(): '$value'.replaceAllMapped(
                RegExp(r'^<<now\+(\d+)s as HTTP-date>>$'), (m) => HttpDate.format(DateTime.now().add(Duration(seconds: int.parse(m[1]!))))),
        };
        final d = decide(c['status'] as int, c['body'], retryAfter(h['retry-after']), h['x-ratelimit-categories'] ?? '', isHtml(h['content-type']));
        expect(d.action, want['action']);
        if (want['wait'] case final int wait) expect(d.wait, wait);
        if (want['wait'] == 'escalating') expect(d.wait, 0);
        expect(d.network, want['wait'] == 'network');
        if (c['categories'] != null) expect(held(c['endpoint'] == '/v1/errors' ? const ['error'] : const ['event', 'identify'], d.categories), c['categories']);
        if (c['billing'] != null) expect(d.billing, c['billing']);
        if (c['surface'] case final String surface) {
          final said = <String>[];
          final q = Dispatcher(
              send: (_, _, _) async => (status: c['status'] as int, body: c['body'], retryAfter: 0, categories: '', html: false, cut: false),
              log: Log((_, m) => said.add(m), false),
              maxQueueSize: 10,
              maxBytes: 1 << 20,
              added: (_) {},
              removed: (_) {});
          q.push(c['endpoint'] == '/v1/errors' ? 'error' : 'event', '{}');
          await q.flush();
          q.dispose();
          expect(said.join('\n'), contains(surface));
        }
      });
    }
  });

  group('release.json', () {
    for (final c in cases('release', 'cases')) {
      test(c['name'], () {
        final env = (c['env'] as Map).cast<String, String>();
        expect(detectRelease((c['options'] as Map?)?['release'] as String?, (name) => env[name]), c['release']);
      });
    }
  });

  group('stacks.json', () {
    for (final c in cases('stacks', 'cases')) {
      test(c['name'], skip: skipped[c['name']], () {
        final parsed = parseStack(c['stack'] as String, (include: {}, exclude: {}));
        expect(parsed.frames, c['frames']);
        expect(parsed.image, c['image']);
      });
    }
  });

  test('every skipped case names a case of the fixtures', () {
    final names = {
      for (final f in ['scenarios', 'consent', 'config', 'redaction']) ...cases(f, 'scenarios').map((c) => c['name']),
      for (final f in ['hostile', 'stacks']) ...cases(f, 'cases').map((c) => c['name']),
    };
    expect(skipped.keys.where((k) => !names.contains(k)), isEmpty);
  });
}
