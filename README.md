# tasalio_flutter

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
- **Device:** OS, OS version, model, screen, locale from `dart:io` and the engine, app version and build from `package_info_plus`.
- **Your API:** requests to `tracePropagationTargets` carry `traceparent` and `baggage`, so a backend with a Tasalio SDK joins the app's trace, device and session. Use `TasalioHttpClient()` for `package:http`, or `TasalioDioInterceptor()` from `tasalio_dio` for dio.

```dart
Tasalio.init(
  options: const TasalioOptions(tracePropagationTargets: ['api.example.com']),
  appRunner: () => runApp(const App()),
);
final client = TasalioHttpClient();
```

## Options

Every option is on `TasalioOptions`. These can also come from `--dart-define`: `TASALIO_KEY`, `TASALIO_HOST`, `TASALIO_ENVIRONMENT`, `TASALIO_RELEASE`, `TASALIO_ENABLED`, `TASALIO_DEBUG`.

- `release`: defaults to `TASALIO_RELEASE`, else `<version>+<build number>` from pubspec.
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
