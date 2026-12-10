import 'package:flutter/foundation.dart';

import 'client.dart';
import 'data.dart';

enum TasalioConsent { granted, pending, denied }

/// When events go out without a device and session: `always`, `onReject` (default) or `never`.
enum TasalioCookieless { always, onReject, never }

/// `storage` keeps identity and the unsent queue in the app's support folder; `memory` keeps nothing.
enum TasalioPersistence { storage, memory }

enum TasalioLevel { fatal, error, warning, info }

/// What ingest answered: the status, the response headers with lowercase names, and the body.
typedef TasalioReply = ({int status, Map<String, String> headers, String body});

/// Sends one request to ingest without following redirects. The default uses `dart:io`'s `HttpClient`.
typedef TasalioTransport = Future<TasalioReply> Function(String method, Uri url, Map<String, String> headers, List<int> body);

/// Returns the record, changed or not, or null to drop it.
typedef TasalioHook = Map<String, Object?>? Function(Map<String, Object?> record);

/// Every option of spec section 1 that a mobile app has. Values from `--dart-define` fill what the code leaves unset.
class TasalioOptions {
  const TasalioOptions({
    this.key = const String.fromEnvironment('TASALIO_KEY'),
    this.host = const String.fromEnvironment('TASALIO_HOST', defaultValue: 'https://in.tasalio.com'),
    this.enabled = const bool.fromEnvironment('TASALIO_ENABLED', defaultValue: true),
    this.debug = const bool.fromEnvironment('TASALIO_DEBUG'),
    this.release,
    this.environment = const String.fromEnvironment('TASALIO_ENVIRONMENT', defaultValue: kReleaseMode ? 'production' : 'development'),
    this.errors = true,
    this.events = true,
    this.errorSampleRate,
    this.eventSampleRate,
    this.tracesSampleRate,
    this.flushAt = 20,
    this.flushIntervalMs = 5000,
    this.maxQueueSize = 1000,
    this.maxQueueBytes = 1048576,
    this.maxBatchSize = 50,
    this.maxErrorsPerMinute = 100,
    this.requestTimeoutMs = 10000,
    this.shutdownTimeoutMs = 2000,
    this.sendDefaultPii = false,
    this.redactedKeys = const [],
    this.redactValues = const [],
    this.ignoreErrors = const [],
    this.beforeSend,
    this.beforeTrack,
    this.beforeBreadcrumb,
    this.integrations = const [],
    this.defaultIntegrations = true,
    this.tracePropagationTargets = const [],
    this.inAppPackages = const [],
    this.inAppExcludes = const [],
    this.reportSilentFlutterErrors = false,
    this.logger,
    this.persistence = TasalioPersistence.storage,
    this.consent = TasalioConsent.granted,
    this.cookielessMode = TasalioCookieless.onReject,
    this.sessionTimeoutMs = 1800000,
    this.sessionMaxMs = 86400000,
    this.transport,
  });

  /// The project's public key, `tsl_pk_…`. `TASALIO_KEY`.
  final String? key;

  /// `TASALIO_HOST`.
  final String host;

  /// `false` makes the SDK inert without a word. `TASALIO_ENABLED`.
  final bool enabled;

  /// Logs every drop, hold and response. `TASALIO_DEBUG`.
  final bool debug;

  /// Default: `TASALIO_RELEASE`, else `<version>+<build number>` from the `FLUTTER_BUILD_NAME` and
  /// `FLUTTER_BUILD_NUMBER` defines where the build passes them, else a Linux bundle's `version.json`, else the CI
  /// variables of spec section 23 where the app can read them.
  final String? release;

  /// `TASALIO_ENVIRONMENT`. Default: `production` in release builds, else `development`.
  final String environment;
  final bool errors;
  final bool events;

  /// Random per occurrence. Default 1.
  final double? errorSampleRate;

  /// Deterministic per person. Default 1.
  final double? eventSampleRate;

  /// The sampled flag of the `traceparent` sent to your API. Default 1. `TASALIO_TRACES_SAMPLE_RATE`.
  final double? tracesSampleRate;

  /// Records that trigger a send.
  final int flushAt;
  final int flushIntervalMs;
  final int maxQueueSize;

  /// Bytes of unsent records kept, in memory and in storage: the oldest event goes first, an error last.
  final int maxQueueBytes;

  /// Records in one request. Halved after a timeout or a reset, back to this after an accepted request.
  final int maxBatchSize;

  /// Occurrences of one error sent in a minute; the rest are counted and dropped.
  final int maxErrorsPerMinute;

  /// One deadline for a whole request: connecting, compression, the upload and the response.
  final int requestTimeoutMs;

  /// The whole budget of `close()`.
  final int shutdownTimeoutMs;

  /// Accepted for parity with the other SDKs; the app sends no IPs, cookies or bodies either way.
  final bool sendDefaultPii;

  /// Added to the built-in list of keys whose values become `[Filtered]`. A string is words (`'customer ref'`
  /// matches `customerRef` and `customer_ref`); a `RegExp` is matched against the key as written.
  final List<Pattern> redactedKeys;

  /// Strings of 8 bytes or more that become `[Filtered]` wherever they appear in what is sent.
  final List<String> redactValues;

  /// Substrings or `RegExp`s matched against an error's type and message.
  final List<Pattern> ignoreErrors;
  final TasalioHook? beforeSend;
  final TasalioHook? beforeTrack;
  final TasalioHook? beforeBreadcrumb;
  final List<TasalioIntegration> integrations;

  /// `false` drops the default error handlers and lifecycle events.
  final bool defaultIntegrations;

  /// Hosts (substrings or `RegExp`s of the URL) that receive `traceparent` and `baggage`. None by default.
  final List<Pattern> tracePropagationTargets;

  /// Packages whose frames are the app's own even when excluded.
  final List<String> inAppPackages;

  /// Packages whose frames are not the app's own. Every package is, except Flutter's and Tasalio's.
  final List<String> inAppExcludes;

  /// Also report the errors Flutter marks silent, such as image loading failures.
  final bool reportSilentFlutterErrors;

  /// Where the SDK writes its own messages. Default: `debugPrint`.
  final TasalioLogger? logger;
  final TasalioPersistence persistence;

  /// `pending` sends without identity until `optIn()`.
  final TasalioConsent consent;
  final TasalioCookieless cookielessMode;
  final int sessionTimeoutMs;
  final int sessionMaxMs;

  /// Sends every request to ingest.
  final TasalioTransport? transport;
}
