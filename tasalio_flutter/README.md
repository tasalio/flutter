# tasalio_flutter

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
- **Screens:** a `$screen` per named page route. The name is `$route` on everything after it. A name that is a path or a link is reduced like a page URL: its query and fragment go, its campaign parameters (`utm_source` and the like) go in the event's context, and each email or token segment becomes `*`, while short ids such as `/users/42` stay. Dialogs, unnamed routes and navigation while the app is in the background are left out. `TasalioNavigatorObserver(nameExtractor: ..., routeFilter: ...)` changes both.
- **Lifecycle:** `$app_open` (with `$from_background`) once the app is shown, and `$app_background` when it is hidden, on every platform. Losing focus or going away saves and sends the queue. An engine that never shows a screen, such as a push-message handler's, sends neither.
- **Installs and updates:** `$app_install` on the first launch ever, and `$app_update` with `$previous_version` and `$previous_build` on the first launch of a new version. A launch whose storage cannot be read sends neither, since it cannot tell a new install from an old one.
- **Deep links:** `$deep_link` with `$url` reduced like a screen path, its campaign parameters in the context, for each link Flutter routes to the app. For links a plugin such as `app_links` hands you, call `Tasalio.deepLink(uri.toString())`.
- **Sessions:** a new session at each cold start, kept across the background for 30 minutes of inactivity, 24 hours at most.
- **Device:** OS, OS version, model, screen size, locale, time zone and app version and build, from `dart:io`, the engine, libc and CoreFoundation, with no plugin. They are read again when the locale or the screen size changes and on each return to the app.
- **Your API:** requests to `tracePropagationTargets` carry `traceparent` and `baggage`, so a backend with a Tasalio SDK joins the app's trace, device and session. A target is a host and matches its subdomains too (`api.example.com` matches `eu.api.example.com`, never `api.example.com.evil.io`); a `RegExp` is tested against the whole URL. The parent span in `traceparent` is the one the screen's own errors and events carry, so a backend's spans lead back to them. A request that sets its own `traceparent` keeps it, and one with its own `baggage` keeps its members and gains Tasalio's once. Until storage is read a request carries `traceparent` alone. `TasalioHttpClient()` from `tasalio_http` does it for `package:http`, `TasalioDioInterceptor()` from `tasalio_dio` for dio; both leave a breadcrumb per request, its URL without userinfo, query and fragment and with ids and tokens as `*`. For everything else on `dart:io`, `HttpClient` and `http.get` included, call `TasalioHttpOverrides.install()` once: it becomes `HttpOverrides.global` and passes every client through the overrides that were there before it, so install your own first. It adds the headers by the same rules and leaves no breadcrumb; on the web it does nothing.
- **Privacy:** every string sent passes the value patterns Tasalio's server runs (private keys, URL passwords, secret query parameters, `key=value` secrets, JWTs, provider API keys, `Bearer` credentials, card numbers and IBANs), and every value under a key like `password`, `token` or `cookie` is `[Filtered]`, after your `before*` hooks and before anything is cut. An object the SDK does not know is sent as its type name: its `toString`, `toJson` and getters never run.

```dart
Tasalio.init(
  options: const TasalioOptions(tracePropagationTargets: ['api.example.com']),
  appRunner: () => runApp(const App()),
);
final client = TasalioHttpClient();
```

## Offline and storage

Records wait on the device until a send works, across restarts, for up to 7 days: each one is a file of its own under `tasalio_queue/` in the app support folder, written when it is made and never rewritten, and an unhandled error is on disk before its capture returns, so the next launch sends it. Identity (`tsl_did`, `tsl_uid`, `tsl_props`, `tsl_consent`, `tsl_app`) is in `tasalio.json` beside it. The queue holds at most `maxQueueSize` records and `maxQueueBytes`; when it is full, events go first and errors last. On the web each record is a `localStorage` entry of its own.

The SDK's files are left out of backups: on Android they live in `no_backup/`, on iOS and macOS they are marked excluded, so a phone restored from a backup never shares a device id or sends an old queue again.

One engine owns the folder at a time. A second one in the same app (add-to-app, a push-message or `workmanager` handler) or a second copy of a desktop app reads the identity, keeps its own records in memory and writes nothing, so it can never overwrite the first. When the engine the person sees comes to the front while a background engine owns the folder, it takes it over: the background engine writes what it owes and lets go, and the front one reads the identity and the queue again, so a logout there is kept. An engine with no view, such as a push handler's, never starts or extends a session. On the web every tab writes only the identity keys it changed and follows the changes of the others, so a tab left open never brings back a user who logged out or opted out elsewhere.

Remote config is asked for at start, and nothing is sent before it answers or fails: a project switched off drops what is queued, on disk too. Its answer is kept for its `max-age`, and the next answer replaces it, so a product turned back on, or a sample rate raised back, returns to what your code set. Storage that cannot be read is never taken for an empty one: that launch makes up no device id, writes nothing and announces no install. A launch in the background before the phone's first unlock holds its calls until the app is opened and storage can be read.

A 429 or a monthly cap holds what the server named until it says so, even across a return to the foreground; a failed connection never uses up a record's retries. A batch that times out is halved for the next request. A captive portal's page or a redirect keeps the queue until the network changes.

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
| `maxQueueSize`, `maxQueueBytes` | `1000`, 1 MiB | Records kept while offline |
| `maxBatchSize` | `50` | Records in one request; halved after a timeout or a reset |
| `maxErrorsPerMinute` | `100` | Occurrences of one error sent in a minute; the rest are counted |
| `requestTimeoutMs`, `shutdownTimeoutMs` | `10000`, `2000` | One deadline per request; the whole budget of `close()` |
| `redactedKeys` | `[]` | Added to the keys always sent as `[Filtered]` (password, token, cookie and the like): a string is words, `'customer ref'` matches `customerRef`; a `RegExp` matches the key as written |
| `redactValues` | `[]` | Strings of 8 bytes or more that become `[Filtered]` wherever they appear |
| `ignoreErrors` | `[]` | Strings or `RegExp`s matched against an error's type and message |
| `beforeSend`, `beforeTrack`, `beforeBreadcrumb` | none | Change a record or return `null` to drop it |
| `integrations`, `defaultIntegrations` | `[]`, `true` | `false` drops the error handlers and lifecycle events |
| `tracePropagationTargets` | `[]` | Hosts that receive `traceparent` and `baggage`, with their subdomains, or `RegExp`s of the whole URL |
| `inAppPackages`, `inAppExcludes` | `[]` | Packages that are, or are not, your code in stack traces |
| `reportSilentFlutterErrors` | `false` | Also report the errors Flutter marks silent, such as image loading failures |
| `logger` | `debugPrint` | Where the SDK's own messages go |
| `persistence` | `storage` | `memory` keeps nothing on the device |
| `consent`, `cookielessMode` | `granted`, `onReject` | See below |
| `sessionTimeoutMs`, `sessionMaxMs` | 30 minutes, 24 hours | |
| `transport` | `dart:io` or `fetch` | Sends each request to ingest |

**Release.** Unset, it is `TASALIO_RELEASE`, else `<version>+<build number>` from the `FLUTTER_BUILD_NAME` and `FLUTTER_BUILD_NUMBER` defines where your build passes them (a Linux bundle's `version.json` otherwise), else the CI variables `GITHUB_SHA` and the like where the app can read them. On mobile, pass it: `flutter build apk --dart-define=TASALIO_RELEASE=1.4.0+12`. It must match the name your symbol and source map uploads use.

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

With `--split-debug-info` (and `--obfuscate`), Dart prints addresses instead of names. Each frame is sent with its `instruction_addr` and `debug_id` (the build id), the error with the build's image (`debug_id`, `image_addr`, arch), and the raw text is kept, so nothing is lost; known types such as `StateError` or `PlatformException` keep their names. Upload the symbol files of each build and Tasalio turns the addresses back into functions, files and lines:

```sh
flutter build apk --obfuscate --split-debug-info=build/symbols
npx @tasalio/cli symbols upload build/symbols --release 1.4.0+12
```

## Overhead

`flutter test test/overhead_benchmark.dart` in Linux on an Apple silicon laptop, on the Dart VM in debug (JIT) mode, where everything is slower than in a release build:

| What | Cost |
|---|---|
| `track()` | 43 µs a call, against a budget of 0.5 ms on the UI thread |
| `captureException()` with a stack | 132 µs the first of its kind, 65 µs deduplicated |
| `traceHeaders()` (each `tasalio_http` or `tasalio_dio` request) | 3.4 µs a call |
| Queue at 1,000 records of 1 KiB | 841 records, 1,023 KiB held as written, in memory and on disk (`maxQueueBytes`); the budget is 2 MiB |
| Sending | 1.6 µs a record to build the body; gzip off the UI isolate, 1,024 KiB to 30 KiB |
| Requests for 1,000 events | 20 |

CI runs it on every change: the queue's bytes and the requests per 1,000 events fail past their budgets and past the base branch's plus 10%, and on a pull request every timing fails at twice the base branch's.

File writes run on `dart:io`'s own threads, and a body over 16 KiB is compressed on a background isolate, so the UI isolate never waits on either. With ingest down, slow, failing or answering garbage, captures stay as fast and nothing reaches your app: `test/faults_test.dart` proves it against a local stub.

## Platform setup

- **Android:** a release build needs `<uses-permission android:name="android.permission.INTERNET"/>` in `android/app/src/main/AndroidManifest.xml`. Debug and profile builds get it from Flutter, so a missing one shows only in release.
- **macOS:** the app sandbox blocks outgoing connections. Add `<key>com.apple.security.network.client</key><true/>` to both `macos/Runner/DebugProfile.entitlements` and `macos/Runner/Release.entitlements`.
- **iOS privacy manifest:** the SDK is pure Dart, so App Store Connect asks your app's `PrivacyInfo.xcprivacy` to declare what it collects: crash data, other diagnostic data and product interaction, used for app functionality and analytics, not for tracking; the device id (`NSPrivacyCollectedDataTypeDeviceID`), and the user id when you call `identify`, both linked to the user. The SDK calls no required-reason API of its own.

## What it does not capture

- Native crashes: NDK crashes on Android and signals on iOS. Dart errors are caught; a crash in platform code is not.
- ANRs on Android and app hangs on iOS.
- Out-of-memory kills: the system ends the process without a word to Dart.

## Support and stability

Flutter stable releases of the last 12 months, Flutter 3.38 / Dart 3.10 and newer today; CI tests the oldest, the newest stable and beta. A raise of the minimum comes in a minor release before 1.0 and a major one after. Until 1.0 the API may change in a minor release, each change listed in the changelog; from 1.0 it follows semver.

## Not supported yet

- Session replay.
