# tasalio_dio

Tasalio for dio: requests to `tracePropagationTargets` carry `traceparent` and `baggage`, and every request leaves a breadcrumb. Needs `tasalio_flutter`. MIT.

```dart
final dio = Dio()..interceptors.add(TasalioDioInterceptor());
```
