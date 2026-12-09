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

  test('requests carry the key as a bearer token, identity is kept, and bodies are gzipped', () async {
    final seen = <(Uri, Map<String, String>)>[];
    final options = TasalioOptions(
      key: 'tsl_pk_test',
      host: 'https://ingest.test',
      defaultIntegrations: false,
      transport: (_, url, headers, _) async {
        seen.add((url, headers));
        return (status: 202, headers: <String, String>{}, body: '{}');
      },
    );
    await Tasalio.init(options: options).ready;
    Tasalio.track('on_the_web');
    expect(await Tasalio.flush(), true);
    expect(seen.last.$1.hasQuery, false);
    expect(seen.last.$2, {'Content-Type': 'application/json', 'Authorization': 'Bearer tsl_pk_test'});
    final device = Tasalio.getDeviceId();
    expect(device, isNotNull);
    await Tasalio.close();
    await Tasalio.init(options: options).ready;
    expect(Tasalio.getDeviceId(), device);
    await Tasalio.close();
    expect((await compress('x' * 2000))!.take(2), [0x1f, 0x8b]);
  });
}
