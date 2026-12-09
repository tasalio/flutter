import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:tasalio_flutter/tasalio_flutter.dart';

/// A local ingest that misbehaves on purpose: down, slow (10 s), 500, 429, 413, a reset connection, or bytes that
/// are not HTTP at all.
Future<(String, Future<void> Function())> stub(String mode) async {
  if (mode == 'down' || mode == 'garbage') {
    final socket = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final port = socket.port;
    if (mode == 'down') await socket.close();
    socket.listen((c) => c
      ..write('\u0000garbage, not HTTP\r\n\r\n')
      ..close().ignore());
    return ('http://127.0.0.1:$port', socket.close);
  }
  final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  server.listen((req) async {
    try {
      await req.drain<void>();
      final res = req.response;
      switch (mode) {
        case 'slow':
          await Future<void>.delayed(const Duration(seconds: 10));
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

  for (final mode in ['down', 'slow', '500', '429', '413', 'reset', 'garbage']) {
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
        final flushed = await Tasalio.flush(3000);
        if (mode != '413') expect(flushed, false);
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
