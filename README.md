<!-- tasalio:header -->
<p align="center">
  <a href="https://tasalio.com" target="_blank">
    <picture>
      <source srcset=".github/readme/logo-white.svg" media="(prefers-color-scheme: dark)" />
      <img src=".github/readme/logo.svg" alt="Tasalio" width="260" />
    </picture>
  </a>
</p>
<p align="center">Your whole product, run from your coding agent.</p>
<p align="center">
  <a href="https://github.com/tasalio/flutter/actions/workflows/ci.yml"><img src="https://github.com/tasalio/flutter/actions/workflows/ci.yml/badge.svg" alt="CI" /></a>
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-MIT-0E9F5B" alt="MIT licence" /></a>
</p>

# What's Tasalio?

Tasalio is error tracking, session replay, logs, traces, product and web analytics, and uptime checks in one place, built for your coding agent to read and act on. Claude Code, Cursor or Codex connects to the [Tasalio MCP server](https://tasalio.com/docs/mcp), reads the errors, sessions, logs, traces and events of the same users, and writes the fix. After the release, Tasalio checks whether the error came back. Hosted in Helsinki, Finland.

<p align="center">
  <img src=".github/readme/errors.png" width="270" alt="An error with the line that broke" />
  <img src=".github/readme/logs.png" width="270" alt="Logs" />
  <img src=".github/readme/traces.png" width="270" alt="Traces" />
  <img src=".github/readme/web-analytics.png" width="270" alt="Web analytics" />
  <img src=".github/readme/overview.png" width="270" alt="A project at a glance" />
</p>

## Official Tasalio SDKs

<p align="center">
  <a href="https://github.com/tasalio/js"><img src=".github/readme/sdk-pills/javascript.svg" height="40" alt="JavaScript" /></a>
  <a href="https://github.com/tasalio/js"><img src=".github/readme/sdk-pills/next-js.svg" height="40" alt="Next.js" /></a>
  <a href="https://github.com/tasalio/js"><img src=".github/readme/sdk-pills/node-js.svg" height="40" alt="Node.js" /></a>
  <a href="https://github.com/tasalio/js"><img src=".github/readme/sdk-pills/tanstack-start.svg" height="40" alt="TanStack Start" /></a>
  <a href="https://github.com/tasalio/js"><img src=".github/readme/sdk-pills/react-native.svg" height="40" alt="React Native" /></a>
  <a href="https://github.com/tasalio/js"><img src=".github/readme/sdk-pills/nuxt.svg" height="40" alt="Nuxt" /></a>
  <a href="https://github.com/tasalio/js"><img src=".github/readme/sdk-pills/sveltekit.svg" height="40" alt="SvelteKit" /></a>
  <a href="https://github.com/tasalio/js"><img src=".github/readme/sdk-pills/astro.svg" height="40" alt="Astro" /></a>
  <a href="https://github.com/tasalio/js"><img src=".github/readme/sdk-pills/angular.svg" height="40" alt="Angular" /></a>
  <a href="https://github.com/tasalio/js"><img src=".github/readme/sdk-pills/react-router.svg" height="40" alt="React Router" /></a>
  <a href="https://github.com/tasalio/php"><img src=".github/readme/sdk-pills/php.svg" height="40" alt="PHP" /></a>
  <a href="https://github.com/tasalio/php"><img src=".github/readme/sdk-pills/laravel.svg" height="40" alt="Laravel" /></a>
  <a href="https://github.com/tasalio/php"><img src=".github/readme/sdk-pills/symfony.svg" height="40" alt="Symfony" /></a>
  <a href="https://github.com/tasalio/python"><img src=".github/readme/sdk-pills/python.svg" height="40" alt="Python" /></a>
  <a href="https://github.com/tasalio/python"><img src=".github/readme/sdk-pills/django.svg" height="40" alt="Django" /></a>
  <a href="https://github.com/tasalio/python"><img src=".github/readme/sdk-pills/fastapi.svg" height="40" alt="FastAPI" /></a>
  <a href="https://github.com/tasalio/ruby"><img src=".github/readme/sdk-pills/ruby.svg" height="40" alt="Ruby" /></a>
  <a href="https://github.com/tasalio/ruby"><img src=".github/readme/sdk-pills/rails.svg" height="40" alt="Rails" /></a>
  <a href="https://github.com/tasalio/go"><img src=".github/readme/sdk-pills/go.svg" height="40" alt="Go" /></a>
  <a href="https://github.com/tasalio/rust"><img src=".github/readme/sdk-pills/rust.svg" height="40" alt="Rust" /></a>
  <a href="https://github.com/tasalio/flutter"><img src=".github/readme/sdk-pills/flutter.svg" height="40" alt="Flutter" /></a>
  <a href="https://github.com/tasalio/cli"><img src=".github/readme/sdk-pills/cli.svg" height="40" alt="CLI" /></a>
  <a href="https://github.com/tasalio/agent"><img src=".github/readme/sdk-pills/coding-agents.svg" height="40" alt="Coding agents" /></a>
</p>

# Official Tasalio SDK for Flutter
<!-- /tasalio:header -->

Tasalio for Flutter: errors, events, screens, sessions and an offline queue, in Dart. Android and iOS; desktop works with less device detail. MIT.

Needs Flutter 3.38 / Dart 3.10 or newer.

```sh
flutter pub add tasalio_flutter
flutter run --dart-define=TASALIO_KEY=tsl_pk_...
```

Use the public key (`tsl_pk_`). The SDK refuses a secret key (`tsl_sk_`): anything in an app can be read out of it.

```dart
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

With go_router: `GoRouter(observers: [TasalioNavigatorObserver()], ...)`, and give each `GoRoute` a `name`.

```dart
Tasalio.track('checkout_started', {'items': 3});
Tasalio.identify(user.id, set: {'email': user.email});
Tasalio.captureException(error, stackTrace: stack);
```

**Call `Tasalio.reset()` on logout.** It forgets the user and starts a new device id, so the next person on this phone is not counted as the last one.

- **Errors:** `FlutterError.onError` (build, layout, paint), `PlatformDispatcher.onError` and the zone `appRunner` runs in. Handlers that were there before keep working. Other isolates: `Tasalio.client!.watchIsolate(isolate)`.
- **Screens:** a `$screen` per named page route. The name is `$route` on everything after it. Dialogs and unnamed routes are skipped.
- **Lifecycle:** `$app_open` (with `$from_background`) and `$app_background`. Going to the background saves and sends the queue.
- **Offline:** records wait in `tasalio.json` in the app support folder (`tsl_q`) until a send works, across restarts, for up to 7 days.
- **Identity:** `tsl_did`, `tsl_ses`, `tsl_uid`, `tsl_props` and `tsl_consent`, in the same file.
- **Device:** OS, OS version, model, screen and locale from `dart:io` and the engine.
- **Your API:** requests to `tracePropagationTargets` carry `traceparent` and `baggage`, so a backend with a Tasalio SDK joins the app's trace, device and session. Use `TasalioHttpClient()` from `tasalio_http` for `package:http`, or `TasalioDioInterceptor()` from `tasalio_dio` for dio.

```dart
Tasalio.init(
  options: const TasalioOptions(tracePropagationTargets: ['api.example.com']),
  appRunner: () => runApp(const App()),
);
final client = TasalioHttpClient();
```

## Options

Every option is on `TasalioOptions`. These can also come from `--dart-define`: `TASALIO_KEY`, `TASALIO_HOST`, `TASALIO_ENVIRONMENT`, `TASALIO_RELEASE`, `TASALIO_ENABLED`, `TASALIO_DEBUG`.

- `release`: defaults to `TASALIO_RELEASE`, set at build time: `flutter build apk --dart-define=TASALIO_RELEASE=$(npx @tasalio/cli release)` gives the same name the CLI and your backend use. Without one, errors carry no release.
- `errors`, `events`, `errorSampleRate`, `eventSampleRate`, `tracesSampleRate`.
- `beforeSend`, `beforeTrack`, `beforeBreadcrumb`: change a record or return `null` to drop it.
- `redactedKeys` adds to the keys always sent as `[Filtered]` (password, token, cookie and the like). `ignoreErrors` drops errors whose message matches.
- `inAppPackages`: packages that count as your code in stack traces. The package that calls `init` always does.
- `defaultIntegrations: false` turns off the error handlers and lifecycle events.

## Consent

```dart
Tasalio.init(options: const TasalioOptions(consent: TasalioConsent.pending), appRunner: ...);
Tasalio.optIn();  // or Tasalio.optOut();
```

While consent is pending nothing is stored on the device but the answer (`tsl_consent`), and records carry no device or session id. `cookielessMode: TasalioCookieless.always` never stores anything.

## Flushing

Records go in batches every 5 seconds or 20 records. `await Tasalio.flush()` sends now and returns whether everything was accepted; `await Tasalio.close()` sends what it can within 2 seconds, saves the rest for the next launch and stops.

## Obfuscation

Builds with `--obfuscate --split-debug-info` send obfuscated stack traces. Frames that cannot be read go as raw text (`stack_raw`) so nothing is lost, but they are not yet turned back into names.

## Not in v1

- Native crashes: NDK crashes on Android and signals on iOS. Dart errors are caught; a crash in platform code is not.
- Symbolication of `--obfuscate` and `--split-debug-info` builds.
- Session replay.

<!-- tasalio:footer -->
# Resources

- [Documentation](https://tasalio.com/docs)
- [Connect your coding agent](https://tasalio.com/docs/mcp)
- [The wire format](https://tasalio.com/api.md)
- [How every Tasalio SDK behaves](https://github.com/tasalio/spec)
- [Changelog](CHANGELOG.md)
- [Bug tracker](https://github.com/tasalio/flutter/issues)
<!-- /tasalio:footer -->
