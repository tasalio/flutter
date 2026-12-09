import 'dart:async';

import 'package:flutter/material.dart';
import 'package:tasalio_flutter/tasalio_flutter.dart';
import 'package:tasalio_http/tasalio_http.dart';

/// Run with `flutter run --dart-define=TASALIO_KEY=tsl_pk_...`; add `--dart-define=TASALIO_HOST=...` for a local ingest
/// and `--dart-define=API_URL=...` for your own API, which then receives `traceparent` and `baggage`.
const api = String.fromEnvironment('API_URL', defaultValue: 'https://example.com/');

void main() {
  Tasalio.init(
    options: TasalioOptions(tracePropagationTargets: [Uri.parse(api).host]),
    appRunner: () => runApp(const ExampleApp()),
  );
}

class ExampleApp extends StatelessWidget {
  const ExampleApp({super.key});

  @override
  Widget build(BuildContext context) => MaterialApp(
        title: 'Tasalio example',
        navigatorObservers: [TasalioNavigatorObserver()],
        routes: {'/': (_) => const Home(), '/details': (_) => const Details()},
      );
}

class Home extends StatefulWidget {
  const Home({super.key});

  @override
  State<Home> createState() => _HomeState();
}

class _HomeState extends State<Home> {
  var status = 'ready';
  final http = TasalioHttpClient();

  void show(String s) => setState(() => status = s);

  @override
  Widget build(BuildContext context) {
    final actions = <String, FutureOr<void> Function()>{
      'Track event': () {
        Tasalio.track('button_tapped', {'screen': 'home'});
        show('tracked button_tapped');
      },
      'Identify': () {
        Tasalio.identify('user_42', set: {'email': 'user42@example.com', 'plan': 'pro'});
        show('identified user_42');
      },
      'Capture message': () => show('message ${Tasalio.captureMessage('Hello from the example app')}'),
      'Throw error': () => throw StateError('Tapped the error button'),
      'Async error': () {
        Future<void>.delayed(Duration.zero, () => throw StateError('An async error nobody awaited'));
        show('threw an async error');
      },
      'Call API': () async {
        final res = await http.get(Uri.parse(api));
        show('API answered ${res.statusCode}');
      },
      'Open details': () => Navigator.pushNamed(context, '/details'),
      'Log out': () {
        Tasalio.reset();
        show('logged out');
      },
      'Flush': () async => show('flushed: ${await Tasalio.flush()}'),
    };
    return Scaffold(
      appBar: AppBar(title: const Text('Tasalio example')),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          for (final MapEntry(:key, :value) in actions.entries)
            Padding(padding: const EdgeInsets.only(bottom: 8), child: FilledButton(onPressed: value, child: Text(key))),
          const SizedBox(height: 16),
          Text(status, key: const Key('status')),
          Text('device ${Tasalio.getDeviceId() ?? '-'}', key: const Key('device')),
        ],
      ),
    );
  }
}

class Details extends StatelessWidget {
  const Details({super.key});

  @override
  Widget build(BuildContext context) => Scaffold(
        appBar: AppBar(title: const Text('Details')),
        body: Center(child: FilledButton(onPressed: () => Navigator.pop(context), child: const Text('Back'))),
      );
}
