import 'dart:convert';
import 'dart:io';
import 'dart:ui';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tasalio_flutter/src/data.dart' hide matches;
import 'package:tasalio_flutter/src/stack.dart';
import 'package:tasalio_flutter/tasalio_flutter.dart';

Map<String, dynamic> contract(String name) => jsonDecode(File('spec/contracts/$name.json').readAsStringSync()) as Map<String, dynamic>;

/// Records every body sent to ingest; answers 202, or fails the connection while [offline].
class Ingest {
  final sent = <Map>[];
  var offline = false;
  final agents = <String, String?>{};
  Future<TasalioReply> client(String method, Uri url, Map<String, String> headers, List<int> body) async {
    agents[url.path] = headers['User-Agent'];
    if (url.path == '/v1/config') return (status: 200, headers: <String, String>{}, body: '{}');
    if (offline) throw const SocketException('Network is unreachable');
    final raw = headers['Content-Encoding'] == 'gzip' ? gzip.decode(body) : body;
    final json = jsonDecode(utf8.decode(raw)) as Map;
    for (final k in ['batch', 'identify', 'errors']) {
      sent.addAll(((json[k] as List?) ?? const []).cast<Map>());
    }
    return (status: 202, headers: <String, String>{}, body: '{"received":1,"rejected":0,"errors":[]}');
  }

  Map? event(String name) => sent.where((e) => e['name'] == name).firstOrNull;
  List<Map> get errors => sent.where((e) => e.containsKey('exceptions')).toList();
}

TasalioOptions options(Ingest ingest, {bool defaults = false, List<Pattern> targets = const []}) => TasalioOptions(
      key: 'tsl_pk_test',
      host: 'https://ingest.test',
      transport: ingest.client,
      defaultIntegrations: defaults,
      tracePropagationTargets: targets,
      logger: (_, _) {},
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory dir;
  setUp(() {
    dir = Directory.systemTemp.createTempSync('tasalio');
    Tasalio.storageDirectory = () async => dir.path;
  });
  tearDown(() async {
    await Tasalio.close(0);
    dir.deleteSync(recursive: true);
  });

  test('timestamps are ISO-8601 in UTC with milliseconds', () {
    expect(iso(DateTime.utc(2026, 12, 3, 10, 0, 0, 123, 456)), '2026-12-03T10:00:00.123Z');
    expect(iso(DateTime.utc(2026, 12, 3)), '2026-12-03T00:00:00.000Z');
  });

  test('Dart VM stacks become frames: crash last, 0-based columns, the app in-app', () {
    const stack = '#0      Cart.total (package:shop/cart.dart:12:7)\n'
        '#1      _rootRun (dart:async/zone.dart:1399:13)\n'
        '<asynchronous suspension>\n'
        '#2      Client.send (package:http/src/client.dart:40)\n'
        '#3      main (file:///app/lib/main.dart:3:1)\n';
    expect(parseStack(stack, {'shop'}), [
      {'file': 'file:///app/lib/main.dart', 'line': 3, 'col': 0, 'function': 'main', 'in_app': true},
      {'file': 'package:http/src/client.dart', 'line': 40, 'function': 'Client.send', 'in_app': false, 'package': 'http'},
      {'file': 'dart:async/zone.dart', 'line': 1399, 'col': 12, 'function': '_rootRun', 'in_app': false},
      {'file': 'package:shop/cart.dart', 'line': 12, 'col': 6, 'function': 'Cart.total', 'in_app': true, 'package': 'shop'},
    ]);
  });

  test('exceptions keep their type and message; an unparsable stack is sent raw', () {
    final e = exceptionOf(Exception('card declined'), StackTrace.fromString('*** obfuscated ***'), const {});
    expect(e.exception, {'type': 'Exception', 'value': 'card declined', 'stack': <Props>[], 'stack_raw': '*** obfuscated ***'});
    expect(e.synthetic, false);
    expect(exceptionOf(StateError('bad'), StackTrace.empty, const {}).exception['type'], 'StateError');
    final thrown = exceptionOf({'code': 'PAYMENT_FAILED'}, null, const {});
    expect(thrown.exception['value'], 'Rejected with a non-Error value: {code: PAYMENT_FAILED}');
    expect(thrown.synthetic, true);
  });

  test('the package version is the one the SDK sends', () {
    expect(RegExp(r'^version: (\S+)', multiLine: true).firstMatch(File('pubspec.yaml').readAsStringSync())![1], sdkVersion);
  });

  test('limits and lists mirror spec/contracts', () {
    final limits = contract('limits');
    final batch = limits['batch'] as Map, errors = limits['errors'] as Map, traits = limits['traits'] as Map;
    expect([maxBatchItems, maxErrorItems, maxBodyBytes, maxProps, maxString, maxDepth], [
      batch['maxItems'], errors['maxItems'], (limits['request'] as Map)['maxBodyBytes'], //
      batch['maxPropertiesPerEvent'], batch['maxStringBytes'], batch['maxNestingDepth'],
    ]);
    expect([maxMessage, maxType, maxStackRaw, maxFrames, maxFrameString, maxBreadcrumbs, maxTags], [
      errors['maxMessageBytes'], errors['maxTypeBytes'], errors['maxStackRawBytes'], errors['maxFrames'], //
      errors['maxFrameStringBytes'], errors['maxBreadcrumbs'], errors['maxTags'],
    ]);
    expect([maxTraitValue, maxTraitKey, maxTraits], [traits['maxValueBytes'], traits['maxKeyBytes'], traits['maxKeysPerRequest']]);
    expect(blockedIds, (contract('blocked-ids')['blocked'] as List).toSet());
    expect(reservedTraits, (contract('reserved-traits')['canonical'] as List).toSet());
    expect(traitAliases, contract('reserved-traits')['aliases']);
    expect(denyMessages, contract('inbound-filter')['denyMessageSubstrings']);
  });

  test('records made offline survive a relaunch with their ids, and failed connections never drop them', () async {
    final first = Ingest()..offline = true;
    await Tasalio.init(options: options(first)).ready;
    Tasalio.track('made_offline');
    for (var i = 0; i < 4; i++) {
      expect(await Tasalio.flush(), false);
    }
    final device = Tasalio.getDeviceId();
    expect(await Tasalio.close(0), false);

    final second = Ingest();
    await Tasalio.init(options: options(second)).ready;
    expect(await Tasalio.flush(), true);
    expect(second.event('made_offline')?['device_id'], device);
    await Tasalio.client!.save();
    expect((jsonDecode(File('${dir.path}/tasalio.json').readAsStringSync()) as Map).containsKey('tsl_q'), false);
  });

  test('trace headers go to tracePropagationTargets only, never to ingest, and keep the request\'s baggage', () async {
    await Tasalio.init(options: options(Ingest(), targets: ['api.shop.test'])).ready;
    final h = Tasalio.traceHeaders(Uri.parse('https://api.shop.test/cart?x=1'), 'vendor=1');
    expect(h['traceparent'], matches(r'^00-[0-9a-f]{32}-[0-9a-f]{16}-01$'));
    expect(h['baggage'], 'vendor=1,tasalio.device_id=${Tasalio.getDeviceId()},tasalio.session_id=${Tasalio.getSessionId()}');
    expect(Tasalio.traceHeaders(Uri.parse('https://payments.test/charge')), isEmpty);
    expect(Tasalio.traceHeaders(Uri.parse('https://ingest.test/v1/batch')), isEmpty);
  });

  test('every request to ingest names the SDK in User-Agent', () async {
    final ingest = Ingest();
    await Tasalio.init(options: options(ingest)).ready;
    Tasalio.track('signed_up');
    Tasalio.captureMessage('boom');
    expect(await Tasalio.flush(), true);
    expect(ingest.agents, {for (final p in ['/v1/config', '/v1/batch', '/v1/errors']) p: 'tasalio-flutter/$sdkVersion'});
  });

  test('the default transport sends over dart:io, names the SDK and never follows a redirect', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final seen = <String, String?>{};
    server.listen((req) async {
      seen[req.uri.path] = req.headers.value('user-agent');
      await req.drain<void>();
      req.response.statusCode = req.uri.path == '/v1/errors' ? 307 : 202;
      if (req.uri.path == '/v1/errors') req.response.headers.set('location', '/v1/elsewhere');
      req.response.write('{"received":1,"rejected":0,"errors":[]}');
      await req.response.close();
    });
    await HttpOverrides.runWithHttpOverrides(() async {
      await Tasalio.init(options: TasalioOptions(key: 'tsl_pk_test', host: 'http://127.0.0.1:${server.port}', defaultIntegrations: false, logger: (_, _) {})).ready;
      Tasalio.captureMessage('boom');
      await Tasalio.flush();
      await Tasalio.close(0);
    }, _RealHttp());
    await server.close();
    expect(seen, {for (final p in ['/v1/config', '/v1/errors']) p: 'tasalio-flutter/$sdkVersion'});
  });

  test('the error handlers report, chain to the handlers already there, and step aside on close', () async {
    final ingest = Ingest();
    final flutterSeen = <FlutterErrorDetails>[];
    final originalFlutter = FlutterError.onError;
    final dispatcher = PlatformDispatcher.instance;
    final originalDispatcher = dispatcher.onError;
    void previousFlutter(FlutterErrorDetails d) => flutterSeen.add(d);
    bool previousDispatcher(Object e, StackTrace s) => true;
    FlutterError.onError = previousFlutter;
    dispatcher.onError = previousDispatcher;
    try {
      await Tasalio.init(options: options(ingest, defaults: true)).ready;
      final details = FlutterErrorDetails(exception: StateError('build failed'), stack: StackTrace.current, library: 'widgets library');
      FlutterError.onError!(details);
      expect(flutterSeen.single, same(details));
      expect(dispatcher.onError!(ArgumentError('async failure'), StackTrace.current), true);
      await Tasalio.flush();
      expect(ingest.errors.map((e) => (e['exceptions'][0]['value'], e['mechanism']['type'], e['mechanism']['handled'])), [
        ('build failed', 'framework', false),
        ('async failure', 'uncaught', false),
      ]);
      await Tasalio.close(0);
      expect(FlutterError.onError, previousFlutter);
      expect(dispatcher.onError, previousDispatcher);
    } finally {
      FlutterError.onError = originalFlutter;
      dispatcher.onError = originalDispatcher;
    }
  });

  test('lifecycle: \$app_open at start and on return, \$app_background on leaving', () async {
    final ingest = Ingest();
    await Tasalio.init(options: options(ingest, defaults: true)).ready;
    final binding = TestWidgetsFlutterBinding.instance;
    for (final s in [AppLifecycleState.inactive, AppLifecycleState.hidden, AppLifecycleState.paused]) {
      binding.handleAppLifecycleStateChanged(s);
    }
    for (final s in [AppLifecycleState.hidden, AppLifecycleState.inactive, AppLifecycleState.resumed]) {
      binding.handleAppLifecycleStateChanged(s);
    }
    await Tasalio.flush();
    expect([for (final e in ingest.sent) (e['name'], e['payload'][r'$from_background'])], [
      (r'$app_open', false),
      (r'$app_background', null),
      (r'$app_open', true),
    ]);
  });

  test('the navigator observer sends a \$screen per named page and skips dialogs', () async {
    final ingest = Ingest();
    await Tasalio.init(options: options(ingest)).ready;
    final observer = TasalioNavigatorObserver();
    PageRoute<void> page(String name) => MaterialPageRoute(settings: RouteSettings(name: name), builder: (_) => const SizedBox());
    final home = page('/'), user = page('/users/:id');
    observer.didPush(home, null);
    observer.didPush(user, home);
    observer.didPush(RawDialogRoute<void>(pageBuilder: (_, _, _) => const SizedBox(), settings: const RouteSettings(name: 'dialog')), user);
    observer.didPop(user, home);
    await Tasalio.flush();
    expect([for (final e in ingest.sent) e['payload'][r'$screen_name']], ['/', '/users/:id', '/']);
    expect(ingest.sent[1]['context'][r'$route'], '/users/:id');
  });
}

/// flutter_test answers every dart:io request with a 400; this lets one test reach a local server.
class _RealHttp extends HttpOverrides {}
