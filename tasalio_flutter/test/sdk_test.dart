import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';
import 'dart:ui';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:tasalio_flutter/src/data.dart' hide matches;
import 'package:tasalio_flutter/src/io.dart';
import 'package:tasalio_flutter/src/queue.dart';
import 'package:tasalio_flutter/src/stack.dart';
import 'package:tasalio_flutter/src/version.dart';
import 'package:tasalio_flutter/tasalio_flutter.dart';
import 'package:tasalio_http/tasalio_http.dart';

Map<String, dynamic> contract(String name) => jsonDecode(File('../spec/contracts/$name.json').readAsStringSync()) as Map<String, dynamic>;

/// Records every body sent to ingest; answers 202, or fails the connection while [offline].
class Ingest {
  final sent = <Map>[];
  var offline = false;
  final agents = <String, String?>{};
  final reports = <Map>[];
  var config = '{}';
  Future<String>? configLater;
  Future<TasalioReply> client(String method, Uri url, Map<String, String> headers, List<int> body) async {
    agents[url.path] = '${headers['User-Agent']} | ${headers['Authorization']}';
    if (url.path == '/v1/config') return (status: 200, headers: {'cache-control': 'public, max-age=60'}, body: await (configLater ?? Future.value(config)));
    if (offline) throw const SocketException('Network is unreachable');
    final raw = headers['Content-Encoding'] == 'gzip' ? gzip.decode(body) : body;
    final json = jsonDecode(utf8.decode(raw)) as Map;
    for (final k in ['batch', 'identify', 'errors']) {
      sent.addAll(((json[k] as List?) ?? const []).cast<Map>());
    }
    if (json['client_report'] case final Map report) reports.add(report);
    return (status: 202, headers: <String, String>{}, body: '{"received":1,"rejected":0,"errors":[]}');
  }

  Map? event(String name) => sent.where((e) => e['name'] == name).firstOrNull;
  List<Map> get errors => sent.where((e) => e.containsKey('exceptions')).toList();
}

TasalioOptions options(Ingest ingest,
        {bool defaults = false,
        int maxQueueSize = 1000,
        List<Pattern> targets = const [],
        double? eventSampleRate,
        String key = 'tsl_pk_test',
        String? release,
        int maxErrorsPerMinute = 100,
        int sessionTimeoutMs = 1800000,
        TasalioConsent consent = TasalioConsent.granted}) =>
    TasalioOptions(
      key: key,
      release: release,
      maxErrorsPerMinute: maxErrorsPerMinute,
      sessionTimeoutMs: sessionTimeoutMs,
      maxQueueSize: maxQueueSize,
      consent: consent,
      eventSampleRate: eventSampleRate,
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
    // flutter test compiles in this package's own version as the app's from Flutter 3.50
    Tasalio.build = () => null;
  });
  tearDown(() async {
    await Tasalio.close(0);
    dir.deleteSync(recursive: true);
  });
  final binding = TestWidgetsFlutterBinding.instance;
  // The platform moves through these one step at a time, and a lifecycle listener holds it to that.
  void life(AppLifecycleState to) {
    const order = [AppLifecycleState.resumed, AppLifecycleState.inactive, AppLifecycleState.hidden, AppLifecycleState.paused];
    var i = binding.lifecycleState == null ? -1 : order.indexOf(binding.lifecycleState!);
    if (i < 0) return binding.handleAppLifecycleStateChanged(to);
    while (order[i] != to) {
      binding.handleAppLifecycleStateChanged(order[i += order.indexOf(to) > i ? 1 : -1]);
    }
  }

  Reply reply(int status, {int retryAfter = 0, bool html = false, bool cut = false}) =>
      (status: status, body: null, retryAfter: retryAfter, categories: '', html: html, cut: cut);
  Dispatcher dispatcher(Future<Reply> Function(String body) send, {int maxBatchSize = 50}) => Dispatcher(
      send: (_, body, _) => send(body),
      log: Log((_, _) {}, false),
      maxQueueSize: 1000,
      maxBytes: 1 << 20,
      maxBatchSize: maxBatchSize,
      added: (_) {},
      removed: (_) {});

  test('timestamps are ISO-8601 in UTC with milliseconds', () {
    expect(iso(DateTime.utc(2026, 12, 3, 10, 0, 0, 123, 456)), '2026-12-03T10:00:00.123Z');
    expect(iso(DateTime.utc(2026, 12, 3)), '2026-12-03T00:00:00.000Z');
  });

  const none = (include: <String>{}, exclude: <String>{});

  test('Dart VM stacks become frames: crash last, 0-based columns, every package but Flutter\'s and the excluded in-app', () {
    const stack = '#0      Cart.total (package:shop/cart.dart:12:7)\n'
        '#1      _rootRun (dart:async/zone.dart:1399:13)\n'
        '<asynchronous suspension>\n'
        '#2      Client.send (package:http/src/client.dart:40)\n'
        '#3      State.build (package:flutter/src/widgets/framework.dart:5:2)\n'
        '#4      main (file:///Users/me/app/lib/main.dart:3:1)\n';
    expect(parseStack(stack, (include: {}, exclude: {'http'})).frames, [
      {'file': 'main.dart', 'line': 3, 'col': 0, 'function': 'main', 'in_app': true},
      {'file': 'package:flutter/src/widgets/framework.dart', 'line': 5, 'col': 1, 'function': 'State.build', 'in_app': false, 'package': 'flutter'},
      {'file': 'package:http/src/client.dart', 'line': 40, 'function': 'Client.send', 'in_app': false, 'package': 'http'},
      {'file': 'dart:async/zone.dart', 'line': 1399, 'col': 12, 'function': '_rootRun', 'in_app': false},
      {'file': 'package:shop/cart.dart', 'line': 12, 'col': 6, 'function': 'Cart.total', 'in_app': true, 'package': 'shop'},
    ]);
    expect(parseStack(stack, (include: {'http'}, exclude: {'http'})).frames[2]['in_app'], true);
  });

  test('a Dart 3.14 --split-debug-info stack, which names no isolate snapshot, is all in-app addresses under its build id', () {
    const stack = '*** *** *** *** *** *** *** *** *** *** *** *** *** *** *** ***\n'
        'pid: 26, tid: 281473778708800, name DartWorker\n'
        'os: linux arch: arm64 comp: no sim: no\n'
        "build_id: 'E7F05DEB12A15F4B010F48ABFE87D872'\n"
        'isolate_dso_base: ffffb8c2f000, vm_dso_base: 0\n'
        'isolate_instructions: ffffb8c6f000, vm_instructions: 0\n'
        '    #00 abs 0000ffffb8ca1967 virt 0000000000072967 _kDartSnapshotText+0x32967\n'
        '    #01 abs 0000ffffb8ca187b virt 000000000007287b _kDartSnapshotText+0x3287b\n';
    final parsed = parseStack(stack, none);
    expect(parsed.frames, [
      for (final (addr, offset) in [('0000ffffb8ca187b', '3287b'), ('0000ffffb8ca1967', '32967')])
        {'file': '', 'line': 0, 'function': '_kDartSnapshotText+0x$offset', 'in_app': true, 'instruction_addr': '0x$addr', 'debug_id': 'e7f05deb12a15f4b010f48abfe87d872'},
    ]);
    expect(parsed.image, {'type': 'elf', 'debug_id': 'e7f05deb12a15f4b010f48abfe87d872', 'image_addr': '0xffffb8c2f000', 'arch': 'arm64'});
  });

  test('a --split-debug-info stack keeps its addresses, build id and image, and the raw text', () {
    const stack = '*** *** *** *** *** *** *** *** *** *** *** *** *** *** *** ***\n'
        'pid: 1234, tid: 1250, name 1.ui\n'
        'os: android arch: arm64 comp: yes sim: no\n'
        "build_id: 'bca64abfdfcc84d231bb8f1ccdbfbd8d'\n"
        'isolate_dso_base: 7b25d23000, vm_dso_base: 7b25d23000\n'
        'isolate_instructions: 7b25e0d000, vm_instructions: 7b25e0a000\n'
        '    #00 abs 0000007b25f3c8f3 virt 00000000002198f3 _kDartIsolateSnapshotInstructions+0x12f8f3\n'
        '    #01 abs 0000007b25e0b2a1 _kDartVmSnapshotInstructions+0x12a1\n';
    final e = exceptionsOf(StateError('x'), StackTrace.fromString(stack), none);
    expect(e.exceptions.single['stack'], [
      {'file': '', 'line': 0, 'function': '_kDartVmSnapshotInstructions+0x12a1', 'in_app': true, 'instruction_addr': '0x0000007b25e0b2a1', 'debug_id': 'bca64abfdfcc84d231bb8f1ccdbfbd8d'},
      {'file': '', 'line': 0, 'function': '_kDartIsolateSnapshotInstructions+0x12f8f3', 'in_app': true, 'instruction_addr': '0x0000007b25f3c8f3', 'debug_id': 'bca64abfdfcc84d231bb8f1ccdbfbd8d'},
    ]);
    expect(e.exceptions.single['stack_raw'], stack);
    expect(e.image, {'type': 'elf', 'debug_id': 'bca64abfdfcc84d231bb8f1ccdbfbd8d', 'image_addr': '0x7b25d23000', 'arch': 'arm64'});
  });

  test('exceptions keep their type and message; an unparsable stack is sent raw', () {
    final e = exceptionsOf(Exception('card declined'), StackTrace.fromString('*** obfuscated ***'), none);
    expect(e.exceptions, [{'type': 'Exception', 'value': 'card declined', 'stack': <Props>[], 'stack_raw': '*** obfuscated ***'}]);
    expect(e.synthetic, false);
    expect(exceptionsOf(StateError('bad'), StackTrace.empty, none).exceptions.single['type'], 'StateError');
    final thrown = exceptionsOf({'code': 'PAYMENT_FAILED'}, null, none);
    expect(thrown.exceptions.single['value'], 'Rejected with a non-Error value: {"code":"PAYMENT_FAILED"}');
    expect(thrown.synthetic, true);
  });

  test('the cause chain follows the thrown error: AsyncError unwrapped, each ParallelWaitError failure, a cause getter', () {
    final s = StackTrace.fromString('#0      f (package:shop/a.dart:1:1)');
    final wrapped = Wrapped(StateError('db down'));
    expect([for (final e in exceptionsOf(AsyncError(wrapped, s), null, none).exceptions) e['value']], ['request failed', 'db down']);
    final group = ParallelWaitError<List<int?>, List<AsyncError?>>([1, null, null], [null, AsyncError(StateError('a'), s), AsyncError(wrapped, s)]);
    expect([for (final e in exceptionsOf(group, s, none).exceptions) e['value']].skip(1), ['a', 'request failed', 'db down']);
    final loop = Wrapped(null)..cause = Wrapped(null);
    (loop.cause as Wrapped).cause = loop;
    expect(exceptionsOf(loop, s, none).exceptions, hasLength(maxExceptions));
  });

  test('the trace threshold is the 56-bit formula, computed in halves JavaScript numbers can hold', () {
    final r = Random(1);
    for (var i = 0; i < 2000; i++) {
      final rate = r.nextDouble();
      expect(threshold(rate), ((2 - rate) * pow(2, 56)).toInt().toRadixString(16).substring(1).replaceFirst(RegExp(r'0+$'), ''));
    }
    expect(threshold(0.25), 'c');
  });

  test('the error handlers are in before storage is read; an error then is sent once it is', () async {
    final ingest = Ingest();
    final storage = Completer<String>();
    Tasalio.storageDirectory = () => storage.future;
    final original = FlutterError.onError;
    void previous(FlutterErrorDetails _) {}
    FlutterError.onError = previous;
    try {
      final c = Tasalio.init(options: options(ingest, defaults: true));
      expect(FlutterError.onError, isNot(previous));
      FlutterError.onError!(FlutterErrorDetails(exception: StateError('first frame')));
      storage.complete(dir.path);
      await c.ready;
      await Tasalio.flush();
      expect(ingest.errors.single['exceptions'][0]['value'], 'first frame');
    } finally {
      await Tasalio.close(0);
      FlutterError.onError = original;
    }
  });

  test('storage that fails costs persistence, never capture', () async {
    final ingest = Ingest();
    Tasalio.storageDirectory = () async => throw const FileSystemException('read-only');
    await Tasalio.init(options: options(ingest)).ready;
    Tasalio.captureMessage('still here');
    Tasalio.track('still_here');
    expect(await Tasalio.flush(), true);
    expect(ingest.sent, hasLength(2));
  });

  test('storage that cannot be read is not a first launch: no device id is made up, nothing is announced or written', () async {
    Directory('${dir.path}/tasalio.json').createSync();
    life(AppLifecycleState.resumed);
    final ingest = Ingest();
    await Tasalio.init(options: options(ingest, defaults: true)).ready;
    Tasalio.track('opened');
    expect(Tasalio.getDeviceId(), isNull);
    expect(await Tasalio.flush(), true);
    expect([for (final e in ingest.sent) (e['name'], e['device_id'])], [(r'$app_open', null), ('opened', null)]);
    await Tasalio.close();
    expect(dir.listSync().map((f) => f.path.split('/').last).toSet().difference({'tasalio.json', 'tasalio_queue'}), isEmpty);
    expect(Directory('${dir.path}/tasalio_queue').listSync(), isEmpty);
  });

  test('a launch in the background with unreadable storage holds its calls until the app is opened and storage reads', () async {
    Directory('${dir.path}/tasalio.json').createSync();
    life(AppLifecycleState.paused);
    final ingest = Ingest();
    final client = Tasalio.init(options: options(ingest));
    Tasalio.track('from_a_push');
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(await Tasalio.flush(), false);
    expect(ingest.sent, isEmpty);
    Directory('${dir.path}/tasalio.json').deleteSync();
    File('${dir.path}/tasalio.json').writeAsStringSync('{"tsl_did":"d-known"}');
    life(AppLifecycleState.resumed);
    await client.ready;
    expect(await Tasalio.flush(), true);
    expect(ingest.event('from_a_push')!['device_id'], 'd-known');
  });

  test('close does not wait for storage that never opens', () async {
    Directory('${dir.path}/tasalio.json').createSync();
    life(AppLifecycleState.paused);
    final ingest = Ingest();
    Tasalio.init(options: options(ingest));
    Tasalio.track('from_a_push');
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(await Tasalio.close(1000), true);
    expect(ingest.event('from_a_push')!.containsKey('device_id'), false);
    life(AppLifecycleState.resumed);
  });

  test('an unhandled error is on disk before its capture returns, and the next launch sends it', () async {
    final first = Ingest()..offline = true;
    await Tasalio.init(options: options(first)).ready;
    final id = Tasalio.captureException(StateError('fatal'), handled: false);
    final files = Directory('${dir.path}/tasalio_queue').listSync().whereType<File>().toList();
    expect(files.single.path, endsWith('.error'));
    expect(files.single.readAsStringSync(), contains(id));
    await Tasalio.close(0);
    final second = Ingest();
    await Tasalio.init(options: options(second)).ready;
    expect(await Tasalio.flush(), true);
    expect(second.errors.single['event_id'], id);
  });

  test('stored records belong to the key and host they were made for', () async {
    final a = Ingest()..offline = true;
    await Tasalio.init(options: options(a)).ready;
    Tasalio.track('for_a');
    await Tasalio.close(0);
    final b = Ingest();
    await Tasalio.init(options: options(b, key: 'tsl_pk_other')).ready;
    Tasalio.track('for_b');
    expect(await Tasalio.flush(), true);
    expect([for (final e in b.sent) e['name']], ['for_b']);
    await Tasalio.close();
    a.offline = false;
    await Tasalio.init(options: options(a)).ready;
    expect(await Tasalio.flush(), true);
    expect([for (final e in a.sent) e['name']], ['for_a']);
  });

  test('Android keeps its files in no_backup, and moves what an earlier version kept in files', () async {
    final files = Directory('${dir.path}/files/tasalio_queue')..createSync(recursive: true);
    File('${dir.path}/files/tasalio.json').writeAsStringSync('{"tsl_did":"d1"}');
    File('${files.path}/1.event').writeAsStringSync('{}');
    expect(await unbacked('${dir.path}/files'), '${dir.path}/files');
    final home = await unbacked('${dir.path}/files', android: true);
    expect(home, '${dir.path}/no_backup');
    expect(File('$home/tasalio.json').readAsStringSync(), '{"tsl_did":"d1"}');
    expect(File('$home/tasalio_queue/1.event').existsSync(), true);
    expect(Directory('${dir.path}/files').listSync(), isEmpty);
    expect(await unbacked('${dir.path}/files', android: true), home);
  });

  test('\$app_install once on the first launch, \$app_update when the version changed, neither after reset or opt-out', () async {
    life(AppLifecycleState.resumed);
    Future<List<Map>> launch(String release, [void Function()? then]) async {
      final ingest = Ingest();
      await Tasalio.init(options: options(ingest, defaults: true, release: release)).ready;
      then?.call();
      await Tasalio.close();
      return ingest.sent.where((e) => e['name'] != r'$app_open' && e['name'] != r'$app_background').toList();
    }

    expect([for (final e in await launch('1.0.0+7')) e['name']], [r'$app_install']);
    expect(await launch('1.0.0+7', Tasalio.reset), isEmpty);
    expect(
        await launch('1.0.0+7', () {
          Tasalio.optOut();
          Tasalio.optIn();
        }),
        isEmpty);
    final update = (await launch('1.1.0+8')).single;
    expect(update['name'], r'$app_update');
    expect(update['payload'], {r'$previous_version': '1.0.0', r'$previous_build': '7'});
    expect(await launch('1.1.0+8'), isEmpty);
  });

  test('a damaged identity file, or one an earlier SDK version wrote, is not a first launch', () async {
    life(AppLifecycleState.resumed);
    for (final stored in ['{"tsl_did":', '{"tsl_did":"d-from-0.2"}']) {
      File('${dir.path}/tasalio.json').writeAsStringSync(stored);
      final ingest = Ingest();
      await Tasalio.init(options: options(ingest, defaults: true)).ready;
      await Tasalio.close();
      expect([for (final e in ingest.sent) e['name']], [r'$app_open'], reason: stored);
      File('${dir.path}/tasalio.json').deleteSync();
    }
  });

  test('with consent pending the install is announced at opt-in, the first time anything is stored', () async {
    life(AppLifecycleState.resumed);
    final ingest = Ingest();
    await Tasalio.init(options: options(ingest, defaults: true, consent: TasalioConsent.pending)).ready;
    await Tasalio.flush();
    expect([for (final e in ingest.sent) e['name']], [r'$app_open']);
    Tasalio.optIn();
    await Tasalio.flush();
    expect(ingest.sent.last['name'], r'$app_install');
    expect(ingest.sent.last['device_id'], isNotNull);
  });

  test('\$deep_link carries the link reduced like a page URL, its campaign in the context, from a call or a platform route', () async {
    life(AppLifecycleState.resumed);
    final ingest = Ingest();
    await Tasalio.init(options: options(ingest, defaults: true)).ready;
    Tasalio.deepLink('myapp://dana:pw@login/magic/7f3a9c2e1b7d4f6088aa?token=abc&utm_source=mail&utm_campaign=spring+sale#top');
    await binding.defaultBinaryMessenger.handlePlatformMessage(
        'flutter/navigation', const JSONMethodCodec().encodeMethodCall(const MethodCall('pushRouteInformation', {'location': '/orders/48213?ref=push'})), (_) {});
    await Tasalio.flush();
    final links = ingest.sent.where((e) => e['name'] == r'$deep_link').toList();
    expect([for (final e in links) e['payload'][r'$url']], ['myapp://login/magic/*', '/orders/48213']);
    expect((links[0]['context']['utm_source'], links[0]['context']['utm_campaign']), ('mail', 'spring sale'));
    expect(jsonEncode(ingest.sent), isNot(contains('abc')));
  });

  test('the context is read again when the locale or the screen changes', () async {
    life(AppLifecycleState.resumed);
    addTearDown(binding.platformDispatcher.clearAllTestValues);
    final ingest = Ingest();
    await Tasalio.init(options: options(ingest, defaults: true)).ready;
    Tasalio.track('before');
    binding.platformDispatcher.localeTestValue = const Locale('nl', 'NL');
    binding.platformDispatcher.localesTestValue = const [Locale('nl', 'NL')];
    Tasalio.track('after');
    await Tasalio.flush();
    expect(ingest.event('before')!['context'][r'$locale'], isNot('nl-NL'));
    expect(ingest.event('after')!['context'][r'$locale'], 'nl-NL');
  });

  test('work in the background neither starts nor extends a session', () async {
    life(AppLifecycleState.paused);
    final ingest = Ingest();
    await Tasalio.init(options: options(ingest)).ready;
    Tasalio.track('sync');
    life(AppLifecycleState.resumed);
    Tasalio.track('opened');
    await Tasalio.flush();
    expect(ingest.event('sync')!.containsKey('session_id'), false);
    expect(ingest.event('opened')!['session_id'], isNotNull);
  });

  test('opt-out drops queued events and takes the identity off queued errors', () async {
    final ingest = Ingest()..offline = true;
    await Tasalio.init(options: options(ingest)).ready;
    Tasalio.track('before');
    Tasalio.captureMessage('boom');
    await Tasalio.flush();
    Tasalio.optOut();
    ingest.offline = false;
    expect(await Tasalio.flush(), true);
    expect(ingest.sent.single['exceptions'][0]['value'], 'boom');
    expect(ingest.sent.single.keys.where(const {'user_id', 'device_id', 'session_id'}.contains), isEmpty);
    await Tasalio.client!.save();
    expect(Directory('${dir.path}/tasalio_queue').listSync(), isEmpty);
  });

  test('the error valve: one shape at most maxErrorsPerMinute, an automatic type ten and then a trickle', () async {
    final ingest = Ingest();
    await Tasalio.init(options: options(ingest, maxErrorsPerMinute: 2)).ready;
    for (var i = 0; i < 4; i++) {
      Tasalio.captureMessage('same shape');
      Tasalio.reset();
    }
    for (var i = 0; i < 15; i++) {
      Tasalio.client!.captureException(StateError('automatic $i'), handled: false, mechanism: 'uncaught');
      Tasalio.captureException(ArgumentError('manual $i'));
    }
    await Tasalio.flush();
    final values = [for (final e in ingest.errors) e['exceptions'][0]['value'] as String];
    expect(values.where((v) => v == 'same shape'), hasLength(2));
    expect(values.where((v) => v.contains('automatic')), hasLength(10));
    expect(values.where((v) => v.contains('manual')), hasLength(15));
  });

  test('a caller\'s event id is kept when it is a UUID, so a retry of the call is the same record', () async {
    final ingest = Ingest();
    await Tasalio.init(options: options(ingest)).ready;
    Tasalio.track('paid', null, '0B1C4A52-7F0E-4A49-9C43-3F1D9A6E2B10', DateTime.utc(2026, 12, 1, 9));
    Tasalio.track('paid', null, 'order-1');
    final error = Tasalio.captureMessage('boom', eventId: '1b1c4a52-7f0e-4a49-9c43-3f1d9a6e2b10');
    await Tasalio.flush();
    expect((ingest.sent[1]['event_id'], ingest.sent[1]['timestamp']), ('0b1c4a52-7f0e-4a49-9c43-3f1d9a6e2b10', '2026-12-01T09:00:00.000Z'));
    expect(ingest.sent[2]['event_id'], matches(RegExp(r'^[0-9a-f-]{36}$')));
    expect((error, ingest.errors.single['event_id']), ('1b1c4a52-7f0e-4a49-9c43-3f1d9a6e2b10', '1b1c4a52-7f0e-4a49-9c43-3f1d9a6e2b10'));
  });

  test('a page from a captive portal or a redirect keeps the queue and waits for the network to change, flush or not', () async {
    for (final answer in [reply(200, html: true), reply(302), reply(403)]) {
      var portal = true;
      final d = dispatcher((_) async => portal ? answer : reply(202));
      d.push('event', '{}');
      expect(await d.flush(true), false, reason: '$answer');
      expect((d.size, d.stopped, d.isHeld(const ['event'], true)), (1, false, true));
      portal = false;
      expect(await d.flush(true), false);
      d.online();
      expect(await d.flush(), true);
      d.dispose();
    }
  });

  test('a batch that timed out or was reset is halved, down to one record, and whole again once one is accepted', () async {
    final sizes = <int>[];
    var answer = reply(0);
    final d = dispatcher((body) async {
      sizes.add((jsonDecode(body)['batch'] as List).length);
      return answer;
    }, maxBatchSize: 8);
    for (var i = 0; i < 20; i++) {
      d.push('event', '{"n":$i}');
    }
    await d.flush(true);
    answer = reply(0, cut: true);
    for (var i = 0; i < 5; i++) {
      await d.flush(true);
    }
    answer = reply(202);
    expect(await d.flush(true), true);
    expect(sizes, [8, 8, 4, 2, 1, 1, 1, 8, 8, 3], reason: 'no network at all is no reason to send less');
    d.dispose();
  });

  test('a deadline or a reset is a cut request; a refused connection or a failed lookup is no server', () {
    expect(cutShort(TimeoutException('late')), true);
    expect(cutShort(const SocketException('reset', osError: OSError('Connection reset by peer', 104))), true);
    expect(cutShort(const HttpException('Connection closed before full header was received')), true);
    expect(cutShort(const SocketException('refused', osError: OSError('Connection refused', 111))), false);
    expect(cutShort(const SocketException('Failed host lookup: ingest.test')), false);
  });

  test('an explicit flush tries past the local backoff, never past a wait the server asked for', () async {
    var answer = reply(408);
    var requests = 0;
    final d = dispatcher((_) async {
      requests++;
      return answer;
    });
    d.push('event', '{}');
    await d.flush();
    await d.flush();
    expect(requests, 1);
    await d.flush(true);
    expect(requests, 2);
    answer = reply(503, retryAfter: 30);
    await d.flush(true);
    await d.flush(true);
    expect(requests, 3);
    d.dispose();
  });

  test('appRunner runs in the caller\'s zone, so a binding made before init is no zone mismatch', () {
    Zone? seen;
    Tasalio.init(options: options(Ingest()), appRunner: () => seen = Zone.current);
    expect(seen, same(Zone.current));
  });

  test('init right after an unfinished close takes over the storage', () async {
    await Tasalio.init(options: options(Ingest())).ready;
    Tasalio.track('first');
    final closing = Tasalio.close();
    final ingest = Ingest();
    await Tasalio.init(options: options(ingest)).ready;
    await closing;
    Tasalio.track('second');
    await Tasalio.client!.save();
    expect(Directory('${dir.path}/tasalio_queue').listSync().map((f) => f.path.split('.').last), contains('event'));
  });

  test('a second engine on the same folder reads identity but writes nothing, until the first lets go', () async {
    final log = Log((_, _) {}, false);
    final first = (await Store.open(() async => dir.path, 't', log))!;
    final second = (await Store.open(() async => dir.path, 't', log))!;
    expect([first.writable, second.writable], [true, false]);
    expect(second.add('event', '{}'), isNull);
    await second.close();
    await first.close();
    final third = (await Store.open(() async => dir.path, 't', log))!;
    expect(third.writable, true);
    await third.close();
  });

  test('storage that cannot be read is no store at all, and one that is damaged says so', () async {
    Directory('${dir.path}/tasalio.json').createSync();
    expect(await Store.open(() async => dir.path, 't', Log((_, _) {}, false)), isNull);
    Directory('${dir.path}/tasalio.json').deleteSync();
    File('${dir.path}/tasalio.json').writeAsStringSync('[1');
    final store = (await Store.open(() async => dir.path, 't', Log((_, _) {}, false)))!;
    expect((store.lost, store.writable), (true, true));
    await store.close();
  });

  test('a record cut short by a crash is dropped and the rest is sent', () async {
    final q = Directory('${dir.path}/tasalio_queue')..createSync();
    final event = '{"name":"kept","event_id":"0b1c4a52-7f0e-4a49-9c43-3f1d9a6e2b10","timestamp":"${iso()}","payload":{},"context":{}}';
    File('${q.path}/000000000000001-000000.event').writeAsStringSync(event);
    File('${q.path}/000000000000001-000001.event').writeAsStringSync(event.substring(0, 40));
    final ingest = Ingest();
    await Tasalio.init(options: options(ingest)).ready;
    expect(await Tasalio.flush(), true);
    expect([for (final e in ingest.sent) e['name']], ['kept']);
    await Tasalio.client!.save();
    expect(q.listSync(), isEmpty);
  });

  test('back in the foreground, what waited on the network is retried and what the server held stays held', () async {
    var status = 0;
    final d = Dispatcher(
        send: (_, _, _) async => (status: status, body: null, retryAfter: 60, categories: '', html: false, cut: false),
        log: Log((_, _) {}, false),
        maxQueueSize: 10,
        maxBytes: 1 << 20,
        added: (_) {},
        removed: (_) {});
    d.push('event', '{}');
    await d.flush();
    expect(d.isHeld(const ['event']), true);
    d.online();
    expect(d.isHeld(const ['event']), false);
    status = 429;
    await d.flush();
    d.online();
    expect(d.isHeld(const ['event']), true);
    d.dispose();
  });

  test('the queue is capped by bytes as well as count, and errors are the last to go', () {
    final d = Dispatcher(send: (_, _, _) async => (status: 0, body: null, retryAfter: 0, categories: '', html: false, cut: false), log: Log((_, _) {}, false), maxQueueSize: 1000, maxBytes: 100, added: (_) {}, removed: (_) {});
    d.push('error', '{"e":"${'x' * 30}"}');
    for (var i = 0; i < 5; i++) {
      d.push('event', '{"n":"${'y' * 20}"}');
    }
    expect(d.bytes, lessThanOrEqualTo(100));
    expect(d.route('error').q, hasLength(1));
    d.dispose();
  });

  test('an error reported from inside beforeSend is queued once, without the hook', () async {
    final ingest = Ingest();
    await Tasalio.init(
      options: TasalioOptions(
        key: 'tsl_pk_test',
        host: 'https://ingest.test',
        transport: ingest.client,
        defaultIntegrations: false,
        logger: (_, _) {},
        beforeSend: (e) {
          Tasalio.captureException(StateError('from the hook'));
          return e;
        },
      ),
    ).ready;
    Tasalio.captureException(StateError('outer'));
    await Tasalio.flush();
    expect([for (final e in ingest.errors) e['exceptions'][0]['value']], ['from the hook', 'outer']);
  });

  test('remote config lowers a sample rate the code set', () async {
    final ingest = Ingest()..config = '{"event_sample_rate":0}';
    await Tasalio.init(options: options(ingest, eventSampleRate: 1)).ready;
    Tasalio.track('sampled_out');
    await Tasalio.flush();
    expect(ingest.sent, isEmpty);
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
    expect([maxTraitValue, maxTraitKey, maxTraits, maxTagValue], [traits['maxValueBytes'], traits['maxKeyBytes'], traits['maxKeysPerRequest'], errors['maxTagValueBytes']]);
    expect(sensitiveKeys, contract('redacted-keys')['keys']);
    expect(campaignParams, contract('campaign-params')['params']);
    final patterns = contract('redact-patterns');
    expect((filtered, redactMinBytes), (patterns['mask'], patterns['minBytes']));
    expect([for (final (re, replace, check) in redactPatterns) (re.pattern, re.isCaseSensitive ? '' : 'i', replace, check)],
        [for (final p in patterns['patterns'] as List) (p['pattern'], p['flags'], p['replace'], p['check'])]);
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
    expect(Directory('${dir.path}/tasalio_queue').listSync(), isEmpty);
  });

  test('trace headers go to tracePropagationTargets only, never to ingest, and keep the request\'s baggage', () async {
    await Tasalio.init(options: options(Ingest(), targets: ['api.shop.test'])).ready;
    expect(Tasalio.traceHeaders(Uri.parse('https://api.shop.test/cart'), 'vendor=1', '00-0af7651916cd43dd8448eb211c80319c-b7ad6b7169203331-01').keys, ['baggage'],
        reason: 'the request\'s own traceparent stays');
    final h = Tasalio.traceHeaders(Uri.parse('https://api.shop.test/cart?x=1'), 'vendor=1');
    expect(h['traceparent'], matches(r'^00-[0-9a-f]{32}-[0-9a-f]{16}-01$'));
    expect(h['baggage'], 'vendor=1,tasalio.device_id=${Tasalio.getDeviceId()},tasalio.session_id=${Tasalio.getSessionId()}');
    expect(Tasalio.traceHeaders(Uri.parse('https://payments.test/charge')), isEmpty);
    expect(Tasalio.traceHeaders(Uri.parse('https://ingest.test/v1/batch')), isEmpty);
  });

  test('TasalioHttpOverrides traces dart:io and package:http requests, over the overrides already there', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final seen = <String, Map<String, String?>>{};
    server.listen((req) async {
      seen[req.uri.path] = {for (final k in ['traceparent', 'baggage']) k: req.headers[k]?.join('|')};
      await req.drain<void>();
      await req.response.close();
    });
    await Tasalio.init(options: options(Ingest(), targets: ['127.0.0.1'])).ready;
    final app = _CountingHttp();
    await HttpOverrides.runWithHttpOverrides(
        () => HttpOverrides.runWithHttpOverrides(() async {
              final req = await HttpClient().getUrl(Uri.parse('http://127.0.0.1:${server.port}/io'));
              req.headers.set('baggage', 'vendor=1');
              await (await req.close()).drain<void>();
              await http.get(Uri.parse('http://127.0.0.1:${server.port}/http'));
            }, TasalioHttpOverrides()),
        app);
    await server.close();
    final ids = 'tasalio.device_id=${Tasalio.getDeviceId()},tasalio.session_id=${Tasalio.getSessionId()}';
    expect(seen['/io']!['baggage'], 'vendor=1,$ids');
    expect(seen['/http']!['baggage'], ids);
    for (final h in seen.values) {
      expect(h['traceparent'], matches(r'^00-[0-9a-f]{32}-[0-9a-f]{16}-01$'));
    }
    expect(app.made, 2);
  });

  test('a target matches its host and subdomains, never a host that only contains it', () async {
    await Tasalio.init(options: options(Ingest(), targets: ['api.shop.test', RegExp(r'^https://cdn\.test/api/')])).ready;
    for (final (url, sent) in [
      ('https://api.shop.test/cart', true),
      ('https://eu.api.shop.test/cart', true),
      ('https://api.shop.test.evil.io/cart', false),
      ('https://xapi.shop.test/cart', false),
      ('https://cdn.test/api/x', true),
      ('https://cdn.test/img/api.shop.test', false),
    ]) {
      expect(Tasalio.traceHeaders(Uri.parse(url)).containsKey('traceparent'), sent, reason: url);
    }
  });

  test('traceparent names the span the screen\'s records carry, and events carry that trace', () async {
    final ingest = Ingest();
    await Tasalio.init(options: options(ingest, targets: ['api.shop.test'])).ready;
    Tasalio.screen('cart');
    final parent = Tasalio.traceHeaders(Uri.parse('https://api.shop.test/cart'))['traceparent']!.split('-');
    Tasalio.track('checkout_started');
    Tasalio.captureMessage('boom');
    await Tasalio.flush();
    for (final r in [ingest.event('checkout_started')!, ingest.event(r'$screen')!, ingest.errors.single]) {
      expect([r['trace_id'], r['span_id']], [parent[1], parent[2]]);
    }
  });

  test('the screen event carries the trace and span a request sent on that screen names as its parent', () async {
    final ingest = Ingest();
    await Tasalio.init(options: options(ingest, targets: ['api.shop.test'])).ready;
    Tasalio.screen('cart');
    late List<String> parent;
    await TasalioHttpClient(MockClient((req) async {
      parent = req.headers['traceparent']!.split('-');
      return http.Response('', 204);
    })).get(Uri.parse('https://api.shop.test/cart'));
    await Tasalio.flush();
    final screen = ingest.event(r'$screen')!;
    expect([screen['trace_id'], screen['span_id']], [parent[1], parent[2]]);
  });

  test('a session that ends, by idle timeout or reset, starts a new trace', () async {
    await Tasalio.init(options: options(Ingest(), targets: ['api.shop.test'], sessionTimeoutMs: 50)).ready;
    String trace() => Tasalio.traceHeaders(Uri.parse('https://api.shop.test/cart'))['traceparent']!.split('-')[1];
    final first = (trace(), Tasalio.getSessionId());
    await Future<void>.delayed(const Duration(milliseconds: 100));
    final idle = (trace(), Tasalio.getSessionId());
    expect(idle.$2, isNot(first.$2));
    expect(idle.$1, isNot(first.$1));
    Tasalio.reset();
    expect(trace(), isNot(idle.$1));
  });

  test('before storage is read a request carries traceparent and keeps its own baggage; identity waits', () async {
    final storage = Completer<String>();
    Tasalio.storageDirectory = () => storage.future;
    final c = Tasalio.init(options: options(Ingest(), targets: ['api.shop.test']));
    final early = Tasalio.traceHeaders(Uri.parse('https://api.shop.test/cart'), 'vendor=1');
    expect(early.keys, ['traceparent']);
    storage.complete(dir.path);
    await c.ready;
    expect(Tasalio.traceHeaders(Uri.parse('https://api.shop.test/cart'))['traceparent'], early['traceparent']);
    expect(Tasalio.traceHeaders(Uri.parse('https://api.shop.test/cart'), 'vendor=1,tasalio.device_id=old')['baggage'],
        'vendor=1,tasalio.device_id=${Tasalio.getDeviceId()},tasalio.session_id=${Tasalio.getSessionId()}');
  });

  test('a call made before storage is read keeps the time and trace it was made at', () async {
    final storage = Completer<String>();
    Tasalio.storageDirectory = () => storage.future;
    final ingest = Ingest();
    final c = Tasalio.init(options: options(ingest, targets: ['api.shop.test']));
    final made = DateTime.now();
    Tasalio.track('early');
    final parent = Tasalio.traceHeaders(Uri.parse('https://api.shop.test/cart'))['traceparent']!.split('-');
    await Future<void>.delayed(const Duration(milliseconds: 300));
    Tasalio.screen('later');
    storage.complete(dir.path);
    await c.ready;
    await Tasalio.flush();
    final early = ingest.event('early')!;
    expect(DateTime.parse(early['timestamp'] as String).difference(made).inMilliseconds, lessThan(200));
    expect([early['trace_id'], early['span_id']], [parent[1], parent[2]]);
    expect(early['context'].containsKey(r'$screen_name'), false);
  });

  test('calls that overflow the wait for storage are counted', () async {
    final storage = Completer<String>();
    Tasalio.storageDirectory = () => storage.future;
    final ingest = Ingest();
    final c = Tasalio.init(options: options(ingest, maxQueueSize: 2));
    for (final name in ['a', 'b', 'c']) {
      Tasalio.track(name);
    }
    storage.complete(dir.path);
    await c.ready;
    await Tasalio.flush();
    expect(ingest.sent.map((e) => e['name']), ['b', 'c']);
    expect(ingest.reports.expand((r) => r['discarded'] as List? ?? const []), [
      {'reason': 'queue_overflow', 'category': 'event', 'quantity': 1},
    ]);
  });

  test('nothing is sent before remote config answers, and a kill switch deletes the stored queue', () async {
    final ingest = Ingest();
    final config = Completer<String>();
    ingest.configLater = config.future;
    final c = Tasalio.init(options: options(ingest));
    Tasalio.captureMessage('before the answer');
    Tasalio.track('queued');
    await Future<void>.delayed(const Duration(milliseconds: 100));
    config.complete('{"enabled":false}');
    await c.ready;
    expect(await Tasalio.flush(), true);
    expect(ingest.sent, isEmpty);
    await c.save();
    expect(Directory('${dir.path}/tasalio_queue').listSync(), isEmpty);
  });

  test('a config that no longer turns something off gives the code its value back', () async {
    final first = Ingest()..config = '{"services":{"errors":false},"error_sample_rate":0}';
    await Tasalio.init(options: options(first)).ready;
    Tasalio.captureMessage('off');
    await Tasalio.flush();
    expect(first.errors, isEmpty);
    await Tasalio.close();
    final second = Ingest()..config = '{}';
    await Tasalio.init(options: options(second)).ready;
    Tasalio.captureMessage('on again');
    await Tasalio.flush();
    expect(second.errors.single['exceptions'][0]['value'], 'on again');
  });

  test('an engine brought to the front claims storage: the owner writes what it owes and lets go', () async {
    final log = Log((_, _) {}, false);
    var lost = 0;
    final first = (await Store.open(() async => dir.path, 't', log, onLost: () => lost++))!;
    final second = (await Store.open(() async => dir.path, 't', log))!;
    first.saveKv({'tsl_did': 'd1', 'tsl_uid': 'u1'}, const {});
    first.add('event', '{"n":1}');
    expect(await second.claim(), true);
    expect((first.writable, second.writable, lost), (false, true, 1));
    expect(second.kv, {'tsl_did': 'd1', 'tsl_uid': 'u1'});
    expect(second.queue.map((r) => r.$3), ['{"n":1}']);
    second.saveKv({'tsl_did': 'd2'}, const {'tsl_did', 'tsl_uid'});
    await second.close();
    await first.close();
    expect(jsonDecode(File('${dir.path}/tasalio.json').readAsStringSync()), {'tsl_did': 'd2'});
  });

  test('the engine on screen takes storage from a background engine that opened it first, so its logout is kept', () async {
    final background = (await Store.open(() async => dir.path, 'push', Log((_, _) {}, false)))!;
    background.saveKv({'tsl_did': 'd-push', 'tsl_uid': 'u1'}, const {});
    await background.settle();
    life(AppLifecycleState.resumed);
    await Tasalio.init(options: options(Ingest())).ready;
    expect((background.writable, Tasalio.getDeviceId()), (false, 'd-push'));
    Tasalio.reset();
    await Tasalio.client!.save();
    expect(jsonDecode(File('${dir.path}/tasalio.json').readAsStringSync()).containsKey('tsl_uid'), false);
    await background.close();
  });

  test('an owner too busy to answer at once keeps its storage', () async {
    final ready = ReceivePort(), exit = ReceivePort();
    await Isolate.spawn(_busyOwner, (ready.sendPort, dir.path), onExit: exit.sendPort);
    expect(await ready.first, true);
    final second = (await Store.open(() async => dir.path, 't', Log((_, _) {}, false)))!;
    expect(second.writable, false);
    await second.close();
    await exit.first;
  });

  test('without a binding, as in an isolate the app spawned, flush and close answer and no session starts', () async {
    final result = ReceivePort();
    await Isolate.spawn(_withoutBinding, (result.sendPort, dir.path));
    expect(await result.first.timeout(const Duration(seconds: 10)), [true, true, null]);
  });

  test('an error of another isolate keeps its type and message', () {
    for (final (text, type, value) in [
      ('Bad state: no cart', 'StateError', 'no cart'),
      ('Invalid argument(s): id', 'ArgumentError', 'id'),
      ('FormatException: bad json', 'FormatException', 'bad json'),
      ('Exception: boom', 'Exception', 'boom'),
      ("Instance of 'CartFull'", 'CartFull', "Instance of 'CartFull'"),
      ('Null check operator used on a null value', 'TypeError', 'Null check operator used on a null value'),
      ('something else', 'RemoteError', 'something else'),
    ]) {
      final top = exceptionsOf(IsolateError(text), StackTrace.empty, none).exceptions.first;
      expect([top['type'], top['value']], [type, value], reason: text);
    }
  });

  test('a stale record left by an earlier launch is counted', () {
    final d = Dispatcher(send: (_, _, _) async => (status: 0, body: null, retryAfter: 0, categories: '', html: false, cut: false), log: Log((_, _) {}, false), maxQueueSize: 10, maxBytes: 1 << 20, added: (_) {}, removed: (_) {});
    d.adopt([('a', 'event', '{"timestamp":"2020-01-01T00:00:00.000Z"}'), ('b', 'error', '{"cut')]);
    expect(d.body(d.routes[1], const []).body, contains('"discarded":[{"reason":"send_error","category":"event","quantity":1},{"reason":"invalid","category":"error","quantity":1}]'));
    d.dispose();
  });

  test('a full queue evicts its oldest event without going over the whole queue', () {
    final d = Dispatcher(send: (_, _, _) async => (status: 0, body: null, retryAfter: 0, categories: '', html: false, cut: false), log: Log((_, _) {}, false), maxQueueSize: 10000, maxBytes: 1 << 30, added: (_) {}, removed: (_) {});
    final watch = Stopwatch()..start();
    for (var i = 0; i < 20000; i++) {
      d.push('event', '{}');
    }
    expect(watch.elapsedMilliseconds, lessThan(1500));
    expect(d.size, 10000);
    d.dispose();
  });

  test('the spec version the SDK sends is the vendored one', () {
    expect(specVersion, File('../spec/VERSION').readAsStringSync().trim());
  });

  test('every request to ingest names the SDK in User-Agent and carries the key as a bearer token', () async {
    final ingest = Ingest();
    await Tasalio.init(options: options(ingest)).ready;
    Tasalio.track('signed_up');
    Tasalio.captureMessage('boom');
    expect(await Tasalio.flush(), true);
    expect(ingest.agents, {for (final p in ['/v1/config', '/v1/batch', '/v1/errors']) p: 'tasalio-flutter/$sdkVersion | Bearer tsl_pk_test'});
  });

  test('the default transport sends over dart:io, names the SDK, carries the key as a bearer token and never follows a redirect', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final seen = <String, String?>{};
    server.listen((req) async {
      seen[req.uri.path] = '${req.headers.value('user-agent')} | ${req.headers.value('authorization')}';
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
    expect(seen, {for (final p in ['/v1/config', '/v1/errors']) p: 'tasalio-flutter/$sdkVersion | Bearer tsl_pk_test'});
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

  test('lifecycle: \$app_open once shown and on return, \$app_background on hidden, which desktop and web report too', () async {
    final ingest = Ingest();
    binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    await Tasalio.init(options: options(ingest, defaults: true)).ready;
    expect(await Tasalio.flush(), true);
    expect(ingest.sent, isEmpty, reason: 'an engine that is not shown has not opened the app');
    for (final s in [AppLifecycleState.inactive, AppLifecycleState.resumed, AppLifecycleState.inactive, AppLifecycleState.hidden]) {
      binding.handleAppLifecycleStateChanged(s);
    }
    for (final s in [AppLifecycleState.inactive, AppLifecycleState.resumed]) {
      binding.handleAppLifecycleStateChanged(s);
    }
    await Tasalio.flush();
    expect([for (final e in ingest.sent) (e['name'], e['payload'][r'$from_background'])], [
      (r'$app_install', null),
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
    observer.didReplace(newRoute: page('/below'), oldRoute: user);
    binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    observer.didPush(page('/while-away'), home);
    binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    TasalioNavigatorObserver(nameExtractor: (s) => 'named ${s.name}', routeFilter: (_) => true)
        .didPush(RawDialogRoute<void>(pageBuilder: (_, _, _) => const SizedBox(), settings: const RouteSettings(name: 'dialog')), home);
    TasalioNavigatorObserver(nameExtractor: (_) => throw StateError('app bug')).didPush(page('/x'), home);
    await Tasalio.flush();
    expect([for (final e in ingest.sent) e['payload'][r'$screen_name']], ['/', '/users/:id', '/', 'named dialog']);
    expect(ingest.sent[1]['context'][r'$route'], '/users/:id');
  });

  test('a screen name that is a path is reduced like a page URL: no query or fragment, emails and tokens as *, short ids kept', () async {
    final ingest = Ingest();
    await Tasalio.init(options: options(ingest)).ready;
    TasalioNavigatorObserver().didPush(
        MaterialPageRoute<void>(settings: const RouteSettings(name: '/users/48213?email=dana@example.com#top'), builder: (_) => const SizedBox()), null);
    Tasalio.screen('/reset/dana@example.com?utm_medium=email');
    Tasalio.screen('Checkout?step=2');
    await Tasalio.flush();
    expect([for (final e in ingest.sent) e['payload'][r'$screen_name']], ['/users/48213', '/reset/*', 'Checkout?step=2']);
    expect((ingest.sent[1]['context'][r'$route'], ingest.sent[1]['context']['utm_medium']), ('/reset/*', 'email'));
  });

  test('the context names the IANA time zone, and the app version and build from <version>+<build number>', () async {
    final ingest = Ingest();
    await Tasalio.init(options: options(ingest)).ready;
    Tasalio.track('opened');
    await Tasalio.flush();
    expect(ingest.event('opened')!['context'][r'$timezone'], Platform.isWindows ? isNull : matches(RegExp(r'^(UTC|[A-Z][A-Za-z_-]+(/[A-Za-z0-9_+-]+)+)$')));
    expect(appVersion('1.4.0+12'), {r'$app_version': '1.4.0', r'$app_build': '12'});
    expect(appVersion('1.4.0'), {r'$app_version': '1.4.0'});
    expect(appVersion(null), isEmpty);
  });
}

class Wrapped implements Exception {
  Wrapped(this.cause);
  Object? cause;
  String get message => 'request failed';
}

/// flutter_test answers every dart:io request with a 400; this lets one test reach a local server.
class _RealHttp extends HttpOverrides {}

class _CountingHttp extends HttpOverrides {
  var made = 0;

  @override
  HttpClient createHttpClient(SecurityContext? context) {
    made++;
    return super.createHttpClient(context);
  }
}

Future<void> _busyOwner((SendPort, String) args) async {
  final (ready, path) = args;
  final store = await Store.open(() async => path, 't', Log((_, _) {}, false));
  ready.send(store?.writable);
  final end = DateTime.now().add(const Duration(seconds: 1));
  while (DateTime.now().isBefore(end)) {}
  await store?.close();
}

Future<void> _withoutBinding((SendPort, String) args) async {
  final (result, path) = args;
  Tasalio.storageDirectory = () async => path;
  Tasalio.build = () => null;
  Tasalio.init(
      options: TasalioOptions(
          key: 'tsl_pk_test',
          host: 'https://ingest.test',
          defaultIntegrations: false,
          logger: (_, _) {},
          transport: (_, _, _, _) async => (status: 202, headers: <String, String>{}, body: '{}')));
  Tasalio.track('from_an_isolate');
  result.send([await Tasalio.flush(), await Tasalio.close(1000), Tasalio.getSessionId()]);
}
