<!-- tasalio:header -->
<p align="center">
  <a href="https://tasalio.com" target="_blank">
    <picture>
      <source srcset="https://raw.githubusercontent.com/tasalio/flutter/main/.github/readme/logo-white.svg" media="(prefers-color-scheme: dark)" />
      <img src="https://raw.githubusercontent.com/tasalio/flutter/main/.github/readme/logo.svg" alt="Tasalio" width="260" />
    </picture>
  </a>
</p>
<p align="center">Your whole product, run from your coding agent.</p>
<p align="center">
  <a href="https://github.com/tasalio/flutter/actions/workflows/ci.yml"><img src="https://github.com/tasalio/flutter/actions/workflows/ci.yml/badge.svg" alt="CI" /></a>
  <a href="https://github.com/tasalio/flutter/blob/main/LICENSE"><img src="https://img.shields.io/badge/license-MIT-0E9F5B" alt="MIT licence" /></a>
</p>

# What's Tasalio?

Tasalio is error tracking, session replay, logs, traces, product and web analytics, and uptime checks in one place, built for your coding agent to read and act on. Claude Code, Cursor or Codex connects to the [Tasalio MCP server](https://tasalio.com/docs/mcp), reads the errors, sessions, logs, traces and events of the same users, and writes the fix. After the release, Tasalio checks whether the error came back. Hosted in Gravelines, France.

<p align="center">
  <img src="https://raw.githubusercontent.com/tasalio/flutter/main/.github/readme/errors.png" width="270" alt="An error with the line that broke" />
  <img src="https://raw.githubusercontent.com/tasalio/flutter/main/.github/readme/logs.png" width="270" alt="Logs" />
  <img src="https://raw.githubusercontent.com/tasalio/flutter/main/.github/readme/traces.png" width="270" alt="Traces" />
  <img src="https://raw.githubusercontent.com/tasalio/flutter/main/.github/readme/web-analytics.png" width="270" alt="Web analytics" />
  <img src="https://raw.githubusercontent.com/tasalio/flutter/main/.github/readme/overview.png" width="270" alt="A project at a glance" />
</p>

## Official Tasalio SDKs

- [JavaScript](https://github.com/tasalio/js): browser, React, Vue, Angular, Node.js, Next.js, Nuxt, SvelteKit, Astro, TanStack Start, React Router, Bun, Deno, Cloudflare Workers
- [React Native and Expo](https://github.com/tasalio/js/tree/main/packages/react-native): iOS, Android and the web
- [PHP](https://github.com/tasalio/php): Laravel, Symfony, plain PHP
- [Python](https://github.com/tasalio/python): Django, FastAPI, Flask, Celery
- [Ruby](https://github.com/tasalio/ruby): Rails, Sidekiq, Sinatra
- [Go](https://github.com/tasalio/go): net/http, Chi, Gin, Echo, Fiber
- [Rust](https://github.com/tasalio/rust): Axum, Actix, tower, tracing
- [Flutter](https://github.com/tasalio/flutter): iOS, Android, web and desktop
- [CLI and bundler plugins](https://github.com/tasalio/cli): Vite, webpack, Rollup, esbuild, Rspack, Turbopack, Metro
- [Coding agents](https://github.com/tasalio/agent): Claude Code, Cursor, Codex

# Official Tasalio SDK for Flutter
<!-- /tasalio:header -->

Tasalio for Flutter: errors, events, screens, sessions and an offline queue, in pure Dart. One `init` line on Android, iOS, the web (JavaScript and WebAssembly), macOS, Windows and Linux. MIT.

## Install

```sh
flutter pub add tasalio_flutter
flutter run --dart-define=TASALIO_KEY=tsl_pk_...
```

Use the public key (`tsl_pk_`). The SDK refuses a secret key (`tsl_sk_`): anything in an app can be read out of it.

```dart
import 'package:flutter/material.dart';
import 'package:tasalio_flutter/tasalio_flutter.dart';

void main() {
  Tasalio.init(appRunner: () => runApp(const App()));
}

class App extends StatelessWidget {
  const App({super.key});

  @override
  Widget build(BuildContext context) => MaterialApp(navigatorObservers: [TasalioNavigatorObserver()], home: const Home());
}
```

`init` never throws and never waits: the error handlers go in at once, storage is read in the background, and calls made meanwhile run as soon as it is. Calling `WidgetsFlutterBinding.ensureInitialized()` or setting up Firebase before `init` is fine: `appRunner` runs in your zone.

```dart
Tasalio.track('checkout_started', {'items': 3});
Tasalio.identify(user.id, set: {'email': user.email});
Tasalio.captureException(error, stackTrace: stack);
```

**Call `Tasalio.reset()` on logout.** It forgets the user and starts a new device id, so the next person on this phone is not counted as the last one.

### go_router

```dart
GoRouter(observers: [TasalioNavigatorObserver()], routes: [...]);
```

- Give each `GoRoute` a `name`, and a `pageBuilder` page `name: state.name`; the screen is that name.
- Use one observer per navigator: a `ShellRoute` takes its own in `observers: [TasalioNavigatorObserver()]`.
- Switching tabs in a `StatefulShellRoute` is no navigation: call `Tasalio.screen('orders')` from `onTap`.

## What it sends by default

- **Errors:** `FlutterError.onError` (build, layout, paint) and `PlatformDispatcher.onError`, chained to the handlers already there, which keep working. Each error carries its cause chain (`AsyncError`, every `ParallelWaitError` failure, a `cause` or `error` getter such as `DioException`'s), Flutter's own description of what went wrong, breadcrumbs, tags and the current screen. Every package's frames count as your code except Flutter's and Tasalio's; `inAppExcludes` takes more out. On the web, where `PlatformDispatcher.onError` misses async errors, `appRunner` runs in a guarded zone.
- **Other isolates:** `final stop = Tasalio.watchIsolate(isolate);` reports its uncaught errors until it exits. Tasalio calls made inside another isolate do nothing: report from the root isolate.
- **Screens:** a `$screen` per named page route. The name is `$route` on everything after it. Dialogs, unnamed routes and navigation while the app is in the background are left out. `TasalioNavigatorObserver(nameExtractor: ..., routeFilter: ...)` changes both.
- **Lifecycle:** `$app_open` (with `$from_background`) once the app is shown, and `$app_background` when it is hidden, on every platform. Losing focus or going away saves and sends the queue. An engine that never shows a screen, such as a push-message handler's, sends neither.
- **Sessions:** a new session at each cold start, kept across the background for 30 minutes of inactivity, 24 hours at most.
- **Device:** OS, OS version, model, screen size and locale, from `dart:io`, the engine and libc, with no plugin.
- **Your API:** requests to `tracePropagationTargets` carry `traceparent` and `baggage`, so a backend with a Tasalio SDK joins the app's trace, device and session. `TasalioHttpClient()` from `tasalio_http` does it for `package:http`, `TasalioDioInterceptor()` from `tasalio_dio` for dio; both leave a breadcrumb per request.

```dart
Tasalio.init(
  options: const TasalioOptions(tracePropagationTargets: ['api.example.com']),
  appRunner: () => runApp(const App()),
);
final client = TasalioHttpClient();
```

## Offline and storage

Records wait on the device until a send works, across restarts, for up to 7 days: each one is a file of its own under `tasalio_queue/` in the app support folder, written when it is made, so an uncaught error is on disk before the app can die. Identity (`tsl_did`, `tsl_uid`, `tsl_props`, `tsl_consent`) is in `tasalio.json` beside it. The queue holds at most `maxQueueSize` records and 5 MiB; when it is full, events go first and errors last. On the web both live in `localStorage` (1 MiB for the queue).

One engine owns the folder at a time. A second one in the same app (add-to-app, a push-message or `workmanager` handler) or a second copy of a desktop app reads the identity, keeps its own records in memory and writes nothing, so it can never overwrite the first. Storage that cannot be read (a phone not yet unlocked, a full disk) is never written over: that launch keeps everything in memory.

A 429 or a monthly cap holds what the server named until it says so, even across a return to the foreground; a failed connection never uses up a record's retries.

## Options

Every option is on `TasalioOptions`. `TASALIO_KEY`, `TASALIO_HOST`, `TASALIO_ENVIRONMENT`, `TASALIO_RELEASE`, `TASALIO_ENABLED`, `TASALIO_DEBUG` and `TASALIO_TRACES_SAMPLE_RATE` can also come from `--dart-define`.

| Option | Default | |
|---|---|---|
| `key` | `TASALIO_KEY` | The public key |
| `host` | `https://in.tasalio.com` | Ingest, or your own proxy |
| `enabled` | `true` | `false` makes the SDK inert without a word |
| `debug` | `false` | Logs every drop, hold, retry and response |
| `release` | detected | See below |
| `environment` | `production` in release builds, else `development` | |
| `errors`, `events` | `true` | Turn one off |
| `errorSampleRate`, `eventSampleRate`, `tracesSampleRate` | `1` | Events sample per person, errors per occurrence |
| `flushAt`, `flushIntervalMs` | `20`, `5000` | A send when either is reached; errors go at once |
| `maxQueueSize` | `1000` | Records kept while offline |
| `requestTimeoutMs`, `shutdownTimeoutMs` | `10000`, `2000` | One deadline per request; the whole budget of `close()` |
| `redactedKeys` | `[]` | Added to the keys always sent as `[Filtered]` (password, token, cookie and the like) |
| `ignoreErrors` | `[]` | Strings or `RegExp`s matched against an error's type and message |
| `beforeSend`, `beforeTrack`, `beforeBreadcrumb` | none | Change a record or return `null` to drop it |
| `integrations`, `defaultIntegrations` | `[]`, `true` | `false` drops the error handlers and lifecycle events |
| `tracePropagationTargets` | `[]` | Hosts that receive `traceparent` and `baggage` |
| `inAppPackages`, `inAppExcludes` | `[]` | Packages that are, or are not, your code in stack traces |
| `reportSilentFlutterErrors` | `false` | Also report the errors Flutter marks silent, such as image loading failures |
| `logger` | `debugPrint` | Where the SDK's own messages go |
| `persistence` | `storage` | `memory` keeps nothing on the device |
| `consent`, `cookielessMode` | `granted`, `onReject` | See below |
| `sessionTimeoutMs`, `sessionMaxMs` | 30 minutes, 24 hours | |
| `sendDefaultPii` | `false` | The app sends no IPs, cookies or bodies either way |
| `transport` | `dart:io` or `fetch` | Sends each request to ingest |

**Release.** Unset, it is `TASALIO_RELEASE`, else `<version>+<build number>` from your pubspec, which Flutter 3.47 and later compile in as `FLUTTER_BUILD_NAME` and `FLUTTER_BUILD_NUMBER` (a Linux bundle's `version.json` on older Flutter), else the CI variables `GITHUB_SHA` and the like where the app can read them. On older Flutter for mobile, pass it: `flutter build apk --dart-define=TASALIO_RELEASE=1.4.0+12`. It must match the name your symbol and source map uploads use.

## Consent

```dart
Tasalio.init(options: const TasalioOptions(consent: TasalioConsent.pending), appRunner: ...);
Tasalio.optIn();  // or Tasalio.optOut();
```

While consent is pending nothing is stored on the device but the answer (`tsl_consent`), and records carry no device or session id. `cookielessMode: TasalioCookieless.always` never stores anything.

## Flushing

Records go in batches every 5 seconds or 20 records. `await Tasalio.flush()` sends now and returns whether everything was accepted; `await Tasalio.close()` sends what it can within 2 seconds, keeps the rest for the next launch and stops. A `false` is news, not a failure: nothing here throws into your app.

## Debugging

`--dart-define=TASALIO_DEBUG=true` (or `debug: true`) logs every request's answer, each hold and retry, and why a record was dropped. Without it the SDK says only what you must act on, once a minute at most: a missing or secret key, a refused key, a redirecting host, a monthly cap.

## Obfuscated builds

With `--split-debug-info` (and `--obfuscate`), Dart prints addresses instead of names. Each frame is sent with its `instruction_addr` and the build id, the error with the build's image (`build_id`, `isolate_dso_base`, arch), and the raw text is kept, so nothing is lost; known types such as `StateError` or `PlatformException` keep their names. Turning addresses back into names needs the uploaded symbols, which Tasalio does not read yet.

## Overhead

`flutter test test/overhead_benchmark.dart` on an Apple silicon laptop, on the Dart VM in debug (JIT) mode, where everything is slower than in a release build; the first calls include compiling them:

| What | Cost |
|---|---|
| `track()` | 53 µs a call, 41 µs once the queue is full |
| `captureException()` with a stack | 94 µs a call |
| `traceHeaders()` (each `tasalio_http` or `tasalio_dio` request) | 3.3 µs a call |
| Queue at its cap (1000 events) | 402 KiB, held in memory as written and on disk |
| Send path for 1000 events | body 0.9 ms; gzip 9.6 ms on a background isolate, 403 KiB to 29 KiB |

File writes run on `dart:io`'s own threads, and a body over 64 KiB is compressed on a background isolate, so the UI isolate never waits on either. With ingest down, slow, failing or answering garbage, captures stay as fast and nothing reaches your app: `test/faults_test.dart` proves it against a local stub.

## Support and stability

Flutter stable releases of the last 12 months, Flutter 3.38 / Dart 3.10 and newer today; CI tests the oldest, the newest stable and beta. A raise of the minimum comes in a minor release before 1.0 and a major one after. Until 1.0 the API may change in a minor release, each change listed in the changelog; from 1.0 it follows semver.

## Not in v1

- Native crashes: NDK crashes on Android and signals on iOS. Dart errors are caught; a crash in platform code is not.
- Turning `--split-debug-info` addresses and obfuscated names back into code.
- Session replay.

<!-- tasalio:footer -->
# Resources

- [Documentation](https://tasalio.com/docs)
- [Connect your coding agent](https://tasalio.com/docs/mcp)
- [The wire format](https://tasalio.com/api.md)
- [How every Tasalio SDK behaves](https://github.com/tasalio/spec)
- [Changelog](https://github.com/tasalio/flutter/blob/main/CHANGELOG.md)
- [Bug tracker](https://github.com/tasalio/flutter/issues)
<!-- /tasalio:footer -->
