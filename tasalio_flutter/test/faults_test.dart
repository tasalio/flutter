import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:tasalio_flutter/tasalio_flutter.dart';

/// A local ingest that misbehaves on purpose, in the fault modes spec/fixtures/responses.json names: it is down,
/// never answers (`hang`), accepts no connection (`slow-accept`), answers a byte at a time (`drip`), sends its
/// headers and stops (`headers-then-stall`), resets the connection, answers 500, 429 or 413, or sends bytes that
/// are not HTTP at all.
Future<(String, Future<void> Function())> stub(String mode) async {
  if (mode == 'down' || mode == 'garbage' || mode == 'slow-accept') {
    final socket = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final port = socket.port;
    if (mode == 'down') await socket.close();
    if (mode == 'garbage') {
      socket.listen((c) => c
        ..write('\u0000garbage, not HTTP\r\n\r\n')
        ..close().ignore());
    }
    return ('http://127.0.0.1:$port', socket.close);
  }
  final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  server.listen((req) async {
    try {
      await req.drain<void>();
      final res = req.response;
      switch (mode) {
        case 'hang':
          await Future<void>.delayed(const Duration(seconds: 10));
        case 'drip' || 'headers-then-stall':
          res
            ..statusCode = 202
            ..contentLength = 40;
          for (var i = 0; i < (mode == 'drip' ? 40 : 1); i++) {
            res.write(' ');
            await res.flush();
            await Future<void>.delayed(const Duration(milliseconds: 250));
          }
          await Future<void>.delayed(const Duration(seconds: 10));
          return;
        case 'reset':
          return (await res.detachSocket(writeHeaders: false)).destroy();
        case '429':
          res.headers.set('retry-after', '60');
      }
      res.statusCode = int.tryParse(mode) ?? 202;
      res.write('{}');
      await res.close();
    } catch (_) {
      // the SDK gave up on this request first
    }
  });
  return ('http://127.0.0.1:${server.port}', () => server.close(force: true));
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory dir;
  setUp(() {
    dir = Directory.systemTemp.createTempSync('tasalio');
    Tasalio.storageDirectory = () async => dir.path;
  });
  tearDown(() => dir.deleteSync(recursive: true));

  const modes = ['down', 'hang', 'slow-accept', 'drip', 'headers-then-stall', '500', '429', '413', 'reset', 'garbage'];

  test('every fault of responses.json is played here', () {
    final rows = (jsonDecode(File('../spec/fixtures/responses.json').readAsStringSync())['cases'] as List).cast<Map>();
    expect({for (final r in rows) ?r['fault']}.difference({...modes, 'close-idle-sockets'}), isEmpty);
  });

  test('a kept-alive connection closed while idle costs one resend on a new connection, not a failed flush', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final served = <int, int>{};
    var posts = 0;
    server.listen((req) async {
      await req.drain<void>();
      final nth = served.update(req.connectionInfo!.remotePort, (n) => n + 1, ifAbsent: () => 1);
      if (req.method == 'POST') posts++;
      if (nth > 1) return (await req.response.detachSocket(writeHeaders: false)).destroy();
      req.response
        ..statusCode = 202
        ..write('{"received":1,"rejected":0,"errors":[]}');
      await req.response.close();
    });
    await HttpOverrides.runWithHttpOverrides(() async {
      await Tasalio.init(options: TasalioOptions(key: 'tsl_pk_test', host: 'http://127.0.0.1:${server.port}', defaultIntegrations: false, logger: (_, _) {}))
          .ready;
      Tasalio.track('first');
      expect(await Tasalio.flush(), true);
      Tasalio.track('second');
      expect(await Tasalio.flush(), true);
      await Tasalio.close();
    }, _RealHttp());
    await server.close(force: true);
    expect(served.values.where((n) => n > 1), isNotEmpty, reason: 'a connection was reused and cut');
    expect(posts, greaterThan(2));
  });

  for (final mode in modes) {
    test('ingest $mode: captures never wait, nothing escapes, and flush and close keep their budgets', () async {
      final (host, stop) = await stub(mode);
      await HttpOverrides.runWithHttpOverrides(() async {
        final options = TasalioOptions(
            key: 'tsl_pk_test', host: host, defaultIntegrations: false, requestTimeoutMs: 1000, shutdownTimeoutMs: 1500, flushAt: 5, logger: (_, _) {});
        await Tasalio.init(options: options).ready.timeout(const Duration(seconds: 3));
        final watch = Stopwatch()..start();
        for (var i = 0; i < 100; i++) {
          Tasalio.track('tapped', {'i': i});
        }
        for (var i = 0; i < 20; i++) {
          Tasalio.captureException(StateError('failure $i'));
        }
        expect(watch.elapsedMilliseconds, lessThan(500));
        // A 413 for a single record drops it as invalid, so by now the queue may be empty; every other fault keeps it.
        watch.reset();
        final flushed = await Tasalio.flush(3000);
        if (mode != '413') expect(flushed, false);
        // One deadline for each of the two requests, however the answer trickles in.
        if (mode == 'drip' || mode == 'headers-then-stall') expect(watch.elapsedMilliseconds, lessThan(2500));
        watch.reset();
        expect(await Tasalio.close(), mode == '413' ? isA<bool>() : false);
        expect(watch.elapsedMilliseconds, lessThan(2500));
      }, _RealHttp());
      await stop();
    });
  }
}

/// flutter_test answers every dart:io request with a 400; this lets the tests reach the local stub.
class _RealHttp extends HttpOverrides {}
