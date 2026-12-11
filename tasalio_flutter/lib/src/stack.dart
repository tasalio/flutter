import 'dart:async';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import 'data.dart';

final _frame = RegExp(r'^#\d+\s+(.+?) \((.+?)(?::(\d+))?(?::(\d+))?\)$');
final _abs = RegExp(r'^#\d+\s+abs ([0-9a-f]+)(?: virt [0-9a-f]+)?\s*(.*)$');

/// Packages that are never the app's own; every other one is, unless listed in `inAppExcludes`.
const _notApp = {'flutter', 'flutter_test', 'tasalio_flutter', 'tasalio_http', 'tasalio_dio'};

typedef InApp = ({Set<String> include, Set<String> exclude});

String? packageOf(String file) => file.startsWith('package:') ? file.substring(8).split('/').first : null;

/// Dart VM stack text to wire frames: crash last, 0-based columns, `in_app` for every package but Flutter's,
/// the SDK's and the excluded ones (spec section 7.1). A `--split-debug-info` build prints `abs` addresses under
/// a `build_id` header instead: those become `instruction_addr` frames and the image they are resolved against,
/// each the app's own until the server has read its symbols.
({List<Props> frames, Props? image}) parseStack(String stack, InApp app) {
  final frames = <Props>[];
  var native = false;
  // ponytail: one image for the whole stack; a deferred loading unit has its own build id and would need its own.
  for (final line in cut(stack, 4 * maxStackRaw).split('\n')) {
    final text = line.trim();
    final a = _abs.firstMatch(text);
    if (a != null) {
      native = true;
      frames.add({'file': '', 'line': 0, 'function': cut(a[2]!, maxFrameString), 'in_app': true, 'instruction_addr': '0x${a[1]}'});
    } else if (_frame.firstMatch(text) case final m?) {
      final file = m[2]!;
      final package = packageOf(file);
      frames.add({
        'file': cut(file.startsWith('file:') ? file.substring(file.lastIndexOf('/') + 1) : file, maxFrameString),
        'line': int.tryParse(m[3] ?? '') ?? 0,
        if (m[4] != null) 'col': max(0, int.parse(m[4]!) - 1),
        'function': cut(m[1]!, maxFrameString),
        'in_app': package != null
            ? app.include.contains(package) || !(app.exclude.contains(package) || _notApp.contains(package))
            : !file.startsWith('dart:') && !file.startsWith('org-dartlang'),
        'package': ?package,
      });
    }
    if (frames.length >= maxFrames) break;
  }
  Props? image;
  if (native) {
    final id = RegExp(r"build_id: '([0-9a-fA-F]+)'").firstMatch(stack)?[1]?.toLowerCase();
    final base = RegExp(r'isolate_dso_base: ([0-9a-f]+)').firstMatch(stack)?[1];
    image = {'type': 'elf', 'debug_id': ?id, if (base != null) 'image_addr': '0x$base', 'arch': ?RegExp(r'arch: (\w+)').firstMatch(stack)?[1]};
    if (id != null) {
      for (final f in frames) {
        f['debug_id'] = cut(id, 64);
      }
    }
  }
  return (frames: frames.reversed.toList(), image: image);
}

String _message(Object error) {
  try {
    final m = (error as dynamic).message;
    if (m is String && m.isNotEmpty) return m;
  } catch (_) {
    // no message getter: the text is the whole description
  }
  return describe(error);
}

/// How Dart prints its errors, so an error of another isolate, which arrives as that text, keeps its type and message.
/// A null type is the pattern's first group.
final _printed = <(RegExp, String?)>[
  (RegExp(r'^Bad state: '), 'StateError'),
  (RegExp(r'^Invalid argument(?:\(s\)| \([^)]*\))?: '), 'ArgumentError'),
  (RegExp(r'^RangeError(?: \([^)]*\))?: '), 'RangeError'),
  (RegExp(r'^Unsupported operation: '), 'UnsupportedError'),
  (RegExp(r'^Concurrent modification during iteration'), 'ConcurrentModificationError'),
  (RegExp(r'^Null check operator|^type .+ is not a subtype of'), 'TypeError'),
  (RegExp(r'^Stack Overflow'), 'StackOverflowError'),
  (RegExp(r'^Out of Memory'), 'OutOfMemoryError'),
  (RegExp(r'^Exception: '), 'Exception'),
  (RegExp(r"^Instance of '_?([^']+)'"), null),
  (RegExp(r'^_?([A-Za-z]\w*(?:Error|Exception))(?:: |\b)'), null),
];

/// An uncaught error of another isolate, which arrives as the text it printed.
class IsolateError implements Exception {
  factory IsolateError(String text) {
    for (final (re, type) in _printed) {
      final m = re.firstMatch(text);
      if (m != null) return IsolateError._(type ?? m[1]!, m[0]!.endsWith(': ') ? text.substring(m.end) : text);
    }
    return IsolateError._('RemoteError', text);
  }
  IsolateError._(this.type, this.message);
  final String type;
  final String message;

  @override
  String toString() => message;
}

/// An obfuscated or minified build renames types, so known ones are named by what they are.
final _renamed = '$FlutterError' != 'FlutterError';
final _known = <(bool Function(Object), String)>[
  ((e) => e is FlutterError, 'FlutterError'),
  ((e) => e is MissingPluginException, 'MissingPluginException'),
  ((e) => e is PlatformException, 'PlatformException'),
  ((e) => e is RangeError, 'RangeError'),
  ((e) => e is ArgumentError, 'ArgumentError'),
  ((e) => e is StateError, 'StateError'),
  ((e) => e is TypeError, 'TypeError'),
  ((e) => e is FormatException, 'FormatException'),
  ((e) => e is TimeoutException, 'TimeoutException'),
  ((e) => e is UnimplementedError, 'UnimplementedError'),
  ((e) => e is UnsupportedError, 'UnsupportedError'),
  ((e) => e is NoSuchMethodError, 'NoSuchMethodError'),
  ((e) => e is ConcurrentModificationError, 'ConcurrentModificationError'),
  ((e) => e is AssertionError, 'AssertionError'),
  ((e) => e is StackOverflowError, 'StackOverflowError'),
  ((e) => e is OutOfMemoryError, 'OutOfMemoryError'),
];

String _type(Object error) {
  if (error is IsolateError) return error.type;
  if (_renamed) {
    for (final (test, name) in _known) {
      if (test(error)) return name;
    }
  }
  return error.runtimeType.toString().replaceFirst(RegExp(r'^_'), '');
}

/// What an exception wraps: `cause`, or an `error` getter such as DioException's.
Object? _causeOf(Object error) {
  for (final read in [(Object e) => (e as dynamic).cause, (Object e) => (e as dynamic).error]) {
    try {
      final c = read(error);
      if (!identical(c, error) && (c is Error || c is Exception)) return c;
    } catch (_) {
      // no such getter
    }
  }
  return null;
}

/// The thrown value and what it wraps, thrown first (spec section 7.1): an `AsyncError` is unwrapped, a
/// `ParallelWaitError` is followed by each failure, and a cause getter adds its cause. Also whether the SDK
/// made up the stack, and the debug image of a `--split-debug-info` build.
({List<Props> exceptions, bool synthetic, Props? image}) exceptionsOf(Object? error, StackTrace? stack, InApp app) {
  final out = <Props>[];
  var synthetic = false;
  Props? image;
  void add(Object? error, StackTrace? stack) {
    if (out.length >= maxExceptions) return;
    if (error is AsyncError) return add(error.error, stack ?? error.stackTrace);
    final top = out.isEmpty;
    final real = error is Error || error is Exception;
    final trace = stack ?? (error is Error ? error.stackTrace : null);
    final text = cut(trace?.toString() ?? '', 4 * maxStackRaw);
    var parsed = parseStack(text, app);
    if (top && (trace == null || trace == StackTrace.empty)) {
      parsed = (frames: parseStack(StackTrace.current.toString(), app).frames.where((f) => f['in_app'] == true).toList(), image: null);
      synthetic = !real && trace == null;
    }
    image ??= parsed.image;
    out.add({
      'type': cut(real ? _type(error!) : 'Error', maxType),
      'value': cut(real ? _message(error!) : (error is String ? error : 'Rejected with a non-Error value: ${describe(error)}'), maxMessage + slack),
      'stack': parsed.frames,
      if ((parsed.frames.isEmpty || parsed.image != null) && text.isNotEmpty) 'stack_raw': cut(text, maxStackRaw + slack),
    });
    if (error is ParallelWaitError && error.errors is List) {
      for (final e in error.errors as List) {
        if (e != null) add(e, null);
      }
    }
    final cause = real ? _causeOf(error!) : null;
    if (cause != null) add(cause, null);
  }

  add(error, stack);
  return (exceptions: out, synthetic: synthetic, image: image);
}
