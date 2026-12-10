/// Tasalio for dio: `dio.interceptors.add(TasalioDioInterceptor())`.
library;

import 'package:dio/dio.dart';
import 'package:tasalio_flutter/tasalio_flutter.dart';

/// Adds `traceparent` and `baggage` to requests for `tracePropagationTargets`, so your API joins the app's
/// trace, device and session, and leaves a breadcrumb for every request. A request that carries its own
/// `traceparent` keeps it. It never changes what dio does.
class TasalioDioInterceptor extends Interceptor {
  static const _started = 'tasalio.started';

  void _safe(void Function() fn) {
    try {
      fn();
    } catch (_) {
      // the SDK's problem, never the request's
    }
  }

  void _crumb(RequestOptions o, int status) => _safe(() => Tasalio.client?.addBreadcrumb(
        category: 'http',
        type: 'http',
        level: status == 0 || status >= 400 ? 'error' : 'info',
        data: {
          'method': o.method,
          'url': o.uri.toString(),
          'status_code': status,
          if (o.extra[_started] case final DateTime t) 'duration_ms': DateTime.now().difference(t).inMilliseconds,
        },
      ));

  @override
  void onRequest(RequestOptions options, RequestInterceptorHandler handler) {
    _safe(() {
      options.headers.addAll(Tasalio.traceHeaders(options.uri, options.headers['baggage']?.toString(), options.headers['traceparent']?.toString()));
      options.extra[_started] = DateTime.now();
    });
    handler.next(options);
  }

  @override
  void onResponse(Response<dynamic> response, ResponseInterceptorHandler handler) {
    _crumb(response.requestOptions, response.statusCode ?? 0);
    handler.next(response);
  }

  @override
  void onError(DioException err, ErrorInterceptorHandler handler) {
    _crumb(err.requestOptions, err.response?.statusCode ?? 0);
    handler.next(err);
  }
}
