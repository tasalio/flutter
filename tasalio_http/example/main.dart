import 'package:flutter/widgets.dart';
import 'package:tasalio_flutter/tasalio_flutter.dart';
import 'package:tasalio_http/tasalio_http.dart';

/// Run with `flutter run --dart-define=TASALIO_KEY=tsl_pk_...`. Requests to api.example.com carry
/// `traceparent` and `baggage`, and every request leaves a breadcrumb.
void main() {
  Tasalio.init(
    options: TasalioOptions(tracePropagationTargets: ['api.example.com']),
    appRunner: () async {
      runApp(const SizedBox());
      final client = TasalioHttpClient();
      await client.get(Uri.parse('https://api.example.com/orders'));
    },
  );
}
