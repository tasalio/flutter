import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:tasalio_flutter/src/data.dart';
import 'package:tasalio_flutter/src/io.dart';
import 'package:tasalio_flutter/src/queue.dart';
import 'package:tasalio_flutter/tasalio_flutter.dart';

/// `flutter test test/overhead_benchmark.dart`: what a call costs the app, what the queue holds at its cap, and the send path.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('overhead', () async {
    final dir = Directory.systemTemp.createTempSync('tasalio');
    Tasalio.storageDirectory = () async => dir.path;
    final never = Completer<TasalioReply>();
    await Tasalio.init(
      options: TasalioOptions(
        key: 'tsl_pk_bench',
        host: 'https://ingest.test',
        transport: (_, _, _, _) => never.future,
        requestTimeoutMs: 100,
        defaultIntegrations: false,
        flushAt: 1 << 30,
        flushIntervalMs: 1 << 30,
        tracePropagationTargets: ['api.test'],
        logger: (_, _) {},
      ),
    ).ready;
    double each(int n, void Function(int i) fn) {
      final w = Stopwatch()..start();
      for (var i = 0; i < n; i++) {
        fn(i);
      }
      return w.elapsedMicroseconds / n;
    }

    void track(int i) => Tasalio.track('product_viewed', {'product_id': 'sku-$i', 'price': 19.99, 'currency': 'EUR'});
    final below = each(1000, track);
    final atCap = each(5000, track);
    await Tasalio.client!.save();
    final files = Directory('${dir.path}/tasalio_queue').listSync().whereType<File>().toList();
    final disk = files.fold<int>(0, (n, f) => n + f.lengthSync());
    final error = each(1000, (i) => Tasalio.captureException(StateError('failure $i'), stackTrace: StackTrace.current));
    final headers = each(10000, (_) => Tasalio.traceHeaders(Uri.parse('https://api.test/cart')));

    final d = Dispatcher(send: (_, _, _) async => noReply, log: Log((_, _) {}, false), maxQueueSize: 1000, maxBytes: maxQueueBytes, added: (_) {}, removed: (_) {});
    for (final f in files) {
      d.push('event', f.readAsStringSync());
    }
    final w = Stopwatch()..start();
    final body = d.body(d.routes[1], d.routes[1].q).body;
    final built = w.elapsedMicroseconds;
    final zipped = await compress(body);
    final sent = w.elapsedMicroseconds;
    d.dispose();
    await Tasalio.close(0);
    dir.deleteSync(recursive: true);

    stdout.writeln('''
| What | Cost |
|---|---|
| `track()` | ${below.toStringAsFixed(1)} µs a call, ${atCap.toStringAsFixed(1)} µs once the queue is full |
| `captureException()` with a stack | ${error.toStringAsFixed(1)} µs a call |
| `traceHeaders()` (each `tasalio_http` or `tasalio_dio` request) | ${headers.toStringAsFixed(1)} µs a call |
| Queue at its cap (${files.length} events) | ${(disk / 1024).round()} KiB, held in memory as written and on disk |
| Send path for ${d.routes[1].q.length} events | body ${(built / 1000).toStringAsFixed(1)} ms, gzip ${((sent - built) / 1000).toStringAsFixed(1)} ms off the UI isolate, ${(bytes(body) / 1024).round()} KiB to ${(zipped!.length / 1024).round()} KiB |''');
  });
}
