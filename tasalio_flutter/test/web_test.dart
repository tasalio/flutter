@TestOn('browser')
library;

import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:tasalio_flutter/src/data.dart';
import 'package:tasalio_flutter/src/platform.dart';
import 'package:tasalio_flutter/tasalio_flutter.dart';

/// `flutter test --platform chrome [--wasm] --dart-define=SAMPLING=$(jq -c .cases ../spec/fixtures/sampling.json | base64 -w0) test/web_test.dart`
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('FNV sampling and the trace threshold are exact on JavaScript numbers', () {
    final cases = jsonDecode(utf8.decode(base64Decode(const String.fromEnvironment('SAMPLING')))) as List;
    expect(cases, isNotEmpty);
    for (final c in cases) {
      expect(fnv(c['unit'] as String), closeTo(c['hash'] as num, 1e-12), reason: c['unit'] as String);
    }
    expect([threshold(0.25), threshold(0.1), threshold(0.333)], ['c', 'e666666666666', 'aac083126e979']);
  });

  test('requests are simple requests with the key in the query (spec section 15.2), identity is kept, and bodies are gzipped', () async {
    final seen = <(Uri, Map<String, String>, List<int>)>[];
    final options = TasalioOptions(
      key: 'tsl_pk_test',
      host: 'https://ingest.test',
      defaultIntegrations: false,
      transport: (_, url, headers, body) async {
        seen.add((url, headers, body));
        return (status: 202, headers: <String, String>{}, body: '{}');
      },
    );
    await Tasalio.init(options: options).ready;
    Tasalio.track('on_the_web');
    expect(await Tasalio.flush(), true);
    final (url, headers, body) = seen.last;
    expect(url.queryParameters, {'_k': 'tsl_pk_test', if (body.length > 1 && body[0] == 0x1f && body[1] == 0x8b) 'compression': 'gzip'});
    expect(headers, {'Content-Type': 'text/plain'});
    final device = Tasalio.getDeviceId();
    expect(device, isNotNull);
    await Tasalio.close();
    await Tasalio.init(options: options).ready;
    expect(Tasalio.getDeviceId(), device);
    await Tasalio.close();
    expect((await compress('x' * 2000))!.take(2), [0x1f, 0x8b]);
  });

  test('a tab writes only what it changed, so one that is behind never brings back a logout', () async {
    final log = Log((_, _) {}, false);
    final stale = (await Store.open(() async => '', 't', log))!;
    final other = (await Store.open(() async => '', 't', log))!;
    other.saveKv({'tsl_did': 'd1', 'tsl_uid': 'u1'}, const {'tsl_did', 'tsl_uid'});
    other.saveKv({'tsl_did': 'd2'}, const {'tsl_did', 'tsl_uid'});
    stale.saveKv({'tsl_did': 'd1', 'tsl_uid': 'u1', 'tsl_props': '{}'}, const {'tsl_props'});
    final fresh = (await Store.open(() async => '', 't', log))!;
    expect(fresh.kv, {'tsl_did': 'd2', 'tsl_props': '{}'});
    await stale.close();
  });
}
