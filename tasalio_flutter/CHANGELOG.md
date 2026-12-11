# Changelog

## Unreleased

- `TasalioHttpOverrides.install()` adds `traceparent` and `baggage` to `dart:io` requests for `tracePropagationTargets`, `HttpClient` and `http.get` included, over the app's own `HttpOverrides`. Opt-in; it does nothing on the web.

## 0.4.0

Implements SDK spec 1.6.0.

### Breaking

- `tracePropagationTargets` strings match a request's host and its subdomains, never a host that only contains them; a `RegExp` is tested against the whole URL.
- `watchIsolate` takes an `Object`, so the package no longer imports `dart:isolate` and builds for the web and WebAssembly.
- `sendDefaultPii` is gone: it never changed anything.

### Behaviour

- Events carry the screen's `trace_id` and `span_id`, and the `traceparent` sent to your API names that span instead of a fresh random one.
- A session that ends, by idle timeout, max age or `reset()`, starts a new trace at once.
- A request made before storage is read carries `traceparent`; `baggage` waits for the identity, and an app's own `baggage` gains Tasalio's members once, never an empty header.
- A call made before storage is read keeps the time, trace and screen it was made at; calls past `maxQueueSize` while waiting are counted `queue_overflow`, and stored records too old or too damaged to send are counted.
- The engine the person sees takes storage over from a push or background engine that opened it first, so its logout and opt-out are kept. An owner that is busy keeps storage; only one that has ended loses it.
- An engine with no view never starts or extends a session; without a binding, `flush` and `close` answer instead of waiting forever.
- On the web each tab writes only the identity keys it changed and follows the other tabs' changes.
- Nothing is sent before remote config answers or fails; its answer is kept for its `max-age`. A kill switch deletes the queue on disk too, and a later config that lifts a restriction gives the code's own value back.
- An uncaught error of a watched isolate keeps its type (`StateError`, `FormatException`, your own class) instead of `RemoteError`.
- `/v1/errors` `suppressed` and `capped` counts are logged.
- A body over 16 KiB is compressed off the UI isolate (it was 64 KiB).
- Redaction: connection strings with an empty user or an `@` in the password, and letters-only `Basic` credentials.

## 0.3.0

Implements SDK spec 1.5.0.

### Breaking

- On the web, requests are simple again: the key goes as `?_k=` and the body as `text/plain`, so no send waits on a preflight (api.md section 1.2). Other platforms keep `Authorization: Bearer`.
- A screen name that is a path or a link is reduced like a page URL: short ids stay (`/users/42`), while a segment holding an `@`, or 16 characters or longer with a digit or only hex digits, still becomes `*`. Its campaign parameters go in the event's context.
- A `3xx` is a network failure, never a reason to stop: the queue waits for the network to change, as it does for an HTML page from a captive portal or a proxy, and for a `401` or `403` that is not ingest's own answer.
- The queue holds at most `maxQueueBytes`, 1 MiB by default (it was 5 MiB on disk).

### Behaviour

- Redaction on every surface, after the `before*` hooks and before strings are cut: exception messages, breadcrumbs, properties, registered properties, traits, tags and context all pass the value patterns of `contracts/redact-patterns.json`. New option `redactValues`, literal strings always filtered, with the SDK's own key. `redactedKeys` takes `RegExp`s too, and keys split at acronyms (`AWSSecretKey`).
- An object the SDK does not read is sent as its type name; its `toString`, `toJson` and getters never run.
- `maxBatchSize` (50): records in one request, halved after a timeout or a reset and whole again after an accepted request. A failed lookup or a refused connection does not halve it.
- A `408` is retried like a `503`, and either without `Retry-After` waits at least 10 s; an explicit `flush()` lifts that and any other wait of the SDK's own, never one the server asked for. `Retry-After` and `X-RateLimit-Categories` waits are capped at an hour, monthly caps at six.
- One deadline per request, the response body included; a kept-alive connection that was closed while idle costs one resend on a new connection.
- Every request carries `sent_at`; `track`, `captureException` and `captureMessage` take an `eventId` (a UUID, so a retry is the same record) and a `timestamp`.
- `optOut()` drops queued events and identifies that carry identity, on disk too, counted with the reason `consent`; queued errors lose their identity.
- `maxErrorsPerMinute` (100) for one error, and at most 10 automatic errors of one type in 10 s, then one per 10 s; the rest are counted.
- An unhandled error is on disk before its capture returns, and the next launch sends it. Each record is a file of its own, tagged with the key and host it was made for; nothing rewrites the whole queue.
- Storage that cannot be read is not a first launch: no device id is made up, nothing is written, and a launch in the background before the phone's first unlock holds its calls until the app is opened.
- Android keeps the SDK's files in `no_backup/` (what 0.2 kept in `files/` moves there), and iOS and macOS mark them excluded from backups, so a restored phone never shares a device id or sends a queue again.
- `$app_install` on the first launch ever, `$app_update` with `$previous_version` and `$previous_build`, and `$deep_link` with its `$url` reduced like a page URL, for the links Flutter routes and the ones `Tasalio.deepLink(url)` is given.
- The device context is read again after the locale or the screen size changes and on each return to the app, so a new time zone shows.
- Work in the background, a push or a sync, carries the session it finds and neither starts nor extends one.
- `traceHeaders(url, baggage, traceparent)`: a request that carries its own `traceparent` keeps it and gets no `tracestate` of ours.
- An error reported from inside a hook or a listener is queued as it is, without the hooks; a `flush` from there answers `false` at once.
- Compiled frames carry `debug_id` and the error's image its `debug_id` (was `code_id`); every address frame counts as the app's own, whatever the Dart version names its snapshot symbols. Upload the symbol files with `npx @tasalio/cli symbols upload` and the server turns them back into names.
- Release detection reads `KAMAL_VERSION` after `SOURCE_VERSION`, and skips `${NAME}` left unexpanded.
- `client_report.overhead`: `init_ms`, `queue_high_water`, `requests` and `bytes_raw`, with the first batch and then once a minute.
- The SDK's own log lines name the key, type and reason, never a value.

## 0.2.1

- A screen name starting with `/`, from `TasalioNavigatorObserver` or `Tasalio.screen`, is reduced like a URL path: its query and fragment go, and each id, email or token segment becomes `*`. Before, a route named `/users/48213?email=…` was sent as written, in `$screen_name` and in the `$route` of what followed.
- The context carries `$timezone`, the device's IANA time zone (Android, iOS, macOS, Linux and the web; left out on Windows), and `$app_version` and `$app_build` from the `<version>+<build number>` the release is detected from.

## 0.2.0

Implements SDK spec 1.4.0.

### Behaviour

- Breaking: the key is sent as `Authorization: Bearer <key>` instead of `X-Tasalio-Key`, on `/v1/config` too. On the web it replaces `?_k=`, and requests are JSON with `Content-Encoding: gzip`, so the browser sends one preflight, which ingest lets it cache.
- A breadcrumb's `data.url` loses its userinfo, query and fragment, and each id, email or token segment of its path becomes `*`.

## 0.1.0

First release: errors, events, screens, sessions, consent and the offline queue on Android, iOS, the web (JavaScript and WebAssembly), macOS, Windows and Linux; `tasalio_http` for `package:http` and `tasalio_dio` for dio.
