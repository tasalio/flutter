import 'package:dio/dio.dart';
import 'package:flutter/widgets.dart';
import 'package:tasalio_dio/tasalio_dio.dart';
import 'package:tasalio_flutter/tasalio_flutter.dart';

/// Run with `flutter run --dart-define=TASALIO_KEY=tsl_pk_...`. Requests to api.example.com carry
/// `traceparent` and `baggage`, and every request leaves a breadcrumb.
void main() {
  Tasalio.init(
    options: TasalioOptions(tracePropagationTargets: ['api.example.com']),
    appRunner: () async {
      runApp(const SizedBox());
      final dio = Dio()..interceptors.add(TasalioDioInterceptor());
      await dio.get<void>('https://api.example.com/orders');
    },
  );
}
