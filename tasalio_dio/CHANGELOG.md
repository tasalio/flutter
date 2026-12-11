# Changelog

## 0.4.0

- Requires tasalio_flutter 0.4.0 (spec 1.6.0).

## 0.3.0

### Behaviour

- A request that carries its own `traceparent` keeps it: the app's trace is never replaced, and the request gets no `tracestate` of Tasalio's. Its `baggage` is kept in front of Tasalio's entries. Needs `tasalio_flutter` 0.3.0.

## 0.2.0

### Behaviour

- A request's breadcrumb URL loses its userinfo as well as its query and fragment, and ids and tokens in its path become `*`. Needs `tasalio_flutter` 0.2.0.

## 0.1.0

First release.
