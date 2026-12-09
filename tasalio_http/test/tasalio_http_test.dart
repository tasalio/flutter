import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:tasalio_flutter/tasalio_flutter.dart';
import 'package:tasalio_http/tasalio_http.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('trace headers reach your API only, the inner client answers and throws as before, and every request leaves a breadcrumb', () async {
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

    final seen = <http.BaseRequest>[];
    const failure = SocketException('down');
    final client = TasalioHttpClient(MockClient((req) async {
      seen.add(req);
      if (req.url.host == 'down.test') throw failure;
      return http.Response('ok', 201);
    }));
    final res = await client.get(Uri.parse('https://user:pass@api.shop.test/carts/48213?secret=1'));
    expect((res.statusCode, res.body), (201, 'ok'));
    expect(seen.single.headers['traceparent'], isNotNull);
    await expectLater(client.get(Uri.parse('https://down.test/')), throwsA(same(failure)));
    expect(seen.last.headers.containsKey('traceparent'), false);

    Tasalio.captureMessage('after requests');
    await Tasalio.flush();
    final crumbs = sent.single['breadcrumbs'] as List;
    expect(crumbs.map((c) => (c['data']['url'], c['data']['status_code'])), [('https://api.shop.test/carts/*', 201), ('https://down.test/', 0)]);
    await Tasalio.close(0);
    dir.deleteSync(recursive: true);
  });
}
