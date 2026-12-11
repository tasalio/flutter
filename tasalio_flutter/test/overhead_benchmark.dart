import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:tasalio_flutter/src/data.dart';
import 'package:tasalio_flutter/src/io.dart';
import 'package:tasalio_flutter/src/queue.dart';
import 'package:tasalio_flutter/tasalio_flutter.dart';

/// Spec section 27's budgets. A counter fails past its budget, and past the base branch's value plus 10%; a timing
/// fails only at twice the base branch's. `BENCH_OUT` names the file the numbers go to, `BENCH_BASE` the base
/// branch's.
const counterBudgets = {'queue_bytes_at_1000_of_1kib': 2 << 20, 'requests_per_1000_events': 20};
const timings = ['track_us', 'capture_first_us', 'capture_deduplicated_us', 'trace_headers_us', 'send_us_per_record'];

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('overhead', () async {
    final dir = Directory.systemTemp.createTempSync('tasalio');
    Tasalio.storageDirectory = () async => dir.path;
    var requests = 0;
    var down = true;
    final never = Completer<TasalioReply>();
    Future<TasalioReply> ingest(String method, Uri url, Map<String, String> headers, List<int> body) async {
      if (url.path == '/v1/config') return (status: 404, headers: const <String, String>{}, body: '');
      if (down) return never.future;
      if (url.path == '/v1/batch') requests++;
      return (status: 202, headers: const <String, String>{}, body: '{"received":1,"rejected":0,"errors":[]}');
    }

    await Tasalio.init(
      options: TasalioOptions(
        key: 'tsl_pk_bench',
        host: 'https://ingest.test',
        transport: ingest,
        requestTimeoutMs: 100,
        defaultIntegrations: false,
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
    each(1000, track);
    final n = <String, num>{
      'track_us': each(5000, track),
      'capture_first_us': each(1000, (i) => Tasalio.captureException(StateError('failure $i'), stackTrace: StackTrace.current)),
      'capture_deduplicated_us': each(1000, (_) => Tasalio.captureException(StateError('the same failure'), stackTrace: StackTrace.current)),
      'trace_headers_us': each(10000, (_) => Tasalio.traceHeaders(Uri.parse('https://api.test/cart'))),
    };

    // The queue at 1,000 records of 1 KiB, held as written, in memory and on disk.
    await Tasalio.close(0);
    dir.deleteSync(recursive: true);
    dir.createSync();
    await Tasalio.init(
      options: TasalioOptions(key: 'tsl_pk_bench', host: 'https://ingest.test', transport: ingest, requestTimeoutMs: 100, defaultIntegrations: false, logger: (_, _) {}),
    ).ready;
    final part = 'x' * 200;
    each(1000, (i) => Tasalio.track('product_viewed', {'product_id': 'sku-$i', for (var p = 0; p < 4; p++) 'note_$p': part}));
    await Tasalio.client!.save();
    final files = Directory('${dir.path}/tasalio_queue').listSync().whereType<File>().toList();
    n['queue_bytes_at_1000_of_1kib'] = files.fold<int>(0, (s, f) => s + f.lengthSync());
    n['queued'] = files.length;

    final d = Dispatcher(send: (_, _, _) async => (status: 0, body: null, retryAfter: 0, categories: '', html: false, cut: false), log: Log((_, _) {}, false), maxQueueSize: 1000, maxBytes: 1 << 20, added: (_) {}, removed: (_) {});
    for (final f in files) {
      d.push('event', f.readAsStringSync());
    }
    final w = Stopwatch()..start();
    final body = d.body(d.routes[1], d.routes[1].q).body;
    n['send_us_per_record'] = w.elapsedMicroseconds / d.size;
    final zipped = await compress(body);
    d.dispose();

    // Requests for 1,000 events tracked in one go, with the default options.
    down = false;
    expect(await Tasalio.flush(), true);
    requests = 0;
    for (var i = 0; i < 1000; i++) {
      track(i);
    }
    expect(await Tasalio.flush(), true);
    n['requests_per_1000_events'] = requests;
    await Tasalio.close(0);
    dir.deleteSync(recursive: true);

    stdout.writeln('''
| What | Cost |
|---|---|
| `track()` | ${n['track_us']!.toStringAsFixed(1)} µs a call |
| `captureException()` with a stack | ${n['capture_first_us']!.toStringAsFixed(1)} µs the first of its kind, ${n['capture_deduplicated_us']!.toStringAsFixed(1)} µs deduplicated |
| `traceHeaders()` (each `tasalio_http` or `tasalio_dio` request) | ${n['trace_headers_us']!.toStringAsFixed(1)} µs a call |
| Queue at 1,000 records of 1 KiB | ${n['queued']} records, ${(n['queue_bytes_at_1000_of_1kib']! / 1024).round()} KiB held as written, in memory and on disk |
| Sending | ${n['send_us_per_record']!.toStringAsFixed(1)} µs a record to build the body; gzip off the UI isolate, ${(bytes(body) / 1024).round()} KiB to ${(zipped!.length / 1024).round()} KiB |
| Requests for 1,000 events | ${n['requests_per_1000_events']} |''');

    final out = Platform.environment['BENCH_OUT'];
    if (out != null) File(out).writeAsStringSync(jsonEncode(n));
    counterBudgets.forEach((k, budget) => expect(n[k], lessThanOrEqualTo(budget), reason: '$k is over its budget'));
    final basePath = Platform.environment['BENCH_BASE'];
    final base = basePath != null && File(basePath).existsSync() ? (jsonDecode(File(basePath).readAsStringSync()) as Map).cast<String, num>() : null;
    if (basePath != null && base == null) stdout.writeln('The base branch wrote no numbers, so only the budgets are checked.');
    if (base == null) return;
    for (final k in counterBudgets.keys) {
      if (base[k] case final num b) expect(n[k], lessThanOrEqualTo(b * 1.1), reason: '$k grew past the base branch\'s $b plus 10%');
    }
    for (final k in timings) {
      if (base[k] case final num b) expect(n[k], lessThan(b * 2), reason: '$k is twice the base branch\'s $b or more');
    }
  });
}
