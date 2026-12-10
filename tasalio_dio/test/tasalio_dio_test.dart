import 'dart:convert';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tasalio_dio/tasalio_dio.dart';
import 'package:tasalio_flutter/tasalio_flutter.dart';

class Adapter implements HttpClientAdapter {
  final seen = <RequestOptions>[];
  @override
  Future<ResponseBody> fetch(RequestOptions options, Stream<List<int>>? requestStream, Future<void>? cancelFuture) async {
    seen.add(options);
    return ResponseBody.fromString('{"ok":true}', options.uri.path == '/missing' ? 404 : 200, headers: {
      'content-type': ['application/json'],
    });
  }

  @override
  void close({bool force = false}) {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('trace headers reach your API only, dio behaves as before, and every request leaves a breadcrumb', () async {
    final dir = Directory.systemTemp.createTempSync('tasalio');
    Tasalio.storageDirectory = () async => dir.path;
    final sent = <Map>[];
    Future<TasalioReply> ingest(String method, Uri url, Map<String, String> headers, List<int> body) async {
      if (url.path != '/v1/config') {
        final raw = headers['Content-Encoding'] == 'gzip' ? gzip.decode(body) : body;
        sent.addAll(((jsonDecode(utf8.decode(raw)) as Map)['errors'] as List? ?? const []).cast<Map>());
      }
      return (status: 202, headers: <String, String>{}, body: '{}');
    }

    await Tasalio.init(
      options: TasalioOptions(key: 'tsl_pk_test', host: 'https://ingest.test', transport: ingest, defaultIntegrations: false, tracePropagationTargets: ['api.shop.test']),
    ).ready;

    final adapter = Adapter();
    final dio = Dio()
      ..httpClientAdapter = adapter
      ..interceptors.add(TasalioDioInterceptor());
    final res = await dio.get<Map<String, dynamic>>('https://user:pass@api.shop.test/carts/48213?token=1');
    expect(res.data, {'ok': true});
    expect(adapter.seen.single.headers['traceparent'], isNotNull);
    expect(adapter.seen.single.headers['baggage'], contains('tasalio.device_id='));
    const own = '00-0af7651916cd43dd8448eb211c80319c-b7ad6b7169203331-01';
    await dio.get<void>('https://api.shop.test/cart', options: Options(headers: {'TraceParent': own, 'Baggage': 'vendor=1'}));
    final h = adapter.seen.last.headers;
    expect(h.keys.where((k) => k.toLowerCase() == 'traceparent' || k.toLowerCase() == 'tracestate').map((k) => h[k]), [own], reason: 'the app\'s own trace stays');
    expect(h.keys.where((k) => k.toLowerCase() == 'baggage').map((k) => h[k]), [startsWith('vendor=1,tasalio.device_id=')]);
    await expectLater(dio.get<void>('https://other.test/missing'), throwsA(isA<DioException>()));
    expect(adapter.seen.last.headers.containsKey('traceparent'), false);

    Tasalio.captureMessage('after requests');
    await Tasalio.flush();
    final crumbs = sent.single['breadcrumbs'] as List;
    expect(crumbs.map((c) => (c['data']['url'], c['data']['status_code'])), [('https://api.shop.test/carts/*', 200), ('https://api.shop.test/cart', 200), ('https://other.test/missing', 404)]);
    await Tasalio.close(0);
    dir.deleteSync(recursive: true);
  });
}
