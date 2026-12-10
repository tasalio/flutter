/// Tasalio for package:http: `TasalioHttpClient()`.
library;

import 'package:http/http.dart' as http;
import 'package:tasalio_flutter/tasalio_flutter.dart';

/// A `package:http` client that adds `traceparent` and `baggage` to requests for `tracePropagationTargets`
/// and leaves a breadcrumb for every request. A request that carries its own `traceparent` keeps it. It returns
/// and throws exactly what the inner client does.
class TasalioHttpClient extends http.BaseClient {
  TasalioHttpClient([http.Client? inner]) : _inner = inner ?? http.Client();
  final http.Client _inner;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    request.headers.addAll(Tasalio.traceHeaders(request.url, request.headers['baggage'], request.headers['traceparent']));
    final started = DateTime.now();
    void crumb(int status) => Tasalio.client?.addBreadcrumb(category: 'http', type: 'http', level: status == 0 || status >= 400 ? 'error' : 'info', data: {
          'method': request.method,
          'url': request.url.toString(),
          'status_code': status,
          'duration_ms': DateTime.now().difference(started).inMilliseconds,
        });
    try {
      final response = await _inner.send(request);
      crumb(response.statusCode);
      return response;
    } catch (_) {
      crumb(0);
      rethrow;
    }
  }

  @override
  void close() => _inner.close();
}
