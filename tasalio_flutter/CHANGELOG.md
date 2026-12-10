# Changelog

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
