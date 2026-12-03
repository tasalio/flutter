import 'dart:math';

import 'data.dart';

final _frame = RegExp(r'^#\d+\s+(.+?) \((.+?)(?::(\d+))?(?::(\d+))?\)$');

String? packageOf(String file) => file.startsWith('package:') ? file.substring(8).split('/').first : null;

/// Dart VM stack text to wire frames: crash last, 0-based columns, `in_app` for the app's own packages
/// and its `file:` sources (spec section 7.1).
List<Props> parseStack(String stack, Set<String> app) {
  final frames = <Props>[];
  for (final line in stack.split('\n')) {
    final m = _frame.firstMatch(line.trim());
    if (m == null) continue;
    final file = m[2]!;
    final package = packageOf(file);
    frames.add({
      'file': cut(file, maxFrameString),
      'line': int.tryParse(m[3] ?? '') ?? 0,
      if (m[4] != null) 'col': max(0, int.parse(m[4]!) - 1),
      'function': cut(m[1]!, maxFrameString),
      'in_app': package != null ? app.contains(package) : !file.startsWith('dart:') && !file.startsWith('org-dartlang'),
      'package': ?package,
    });
    if (frames.length >= maxFrames) break;
  }
  return frames.reversed.toList();
}

/// The package that called `init`, skipping the SDK's own frames and `dart:` ones: the app.
String? callerPackage() => parseStack(StackTrace.current.toString(), const {})
    .reversed
    .firstWhere((f) => !(f['file'] as String).startsWith('dart:') && f['package'] != 'tasalio_flutter', orElse: () => const {})['package'] as String?;

String _message(Object error) {
  try {
    final m = (error as dynamic).message;
    if (m is String && m.isNotEmpty) return m;
  } catch (_) {
    // no message getter: the text is the whole description
  }
  return str(error);
}

/// The thrown value as the wire's one exception, and whether the SDK made up its stack.
({Props exception, bool synthetic}) exceptionOf(Object? error, StackTrace? stack, Set<String> app) {
  final real = error is Error || error is Exception;
  final type = real ? error.runtimeType.toString().replaceFirst(RegExp(r'^_'), '') : 'Error';
  final value = error is Object && real ? _message(error) : (error is String ? error : 'Rejected with a non-Error value: ${str(error)}');
  final trace = stack ?? (error is Error ? error.stackTrace : null);
  final text = trace?.toString() ?? '';
  var frames = parseStack(text, app);
  if (trace == null || trace == StackTrace.empty) {
    frames = parseStack(StackTrace.current.toString(), app).where((f) => f['in_app'] == true && f['package'] != 'tasalio_flutter').toList();
  }
  return (
    exception: {
      'type': cut(type, maxType),
      'value': cut(value, maxMessage),
      'stack': frames,
      if (frames.isEmpty && text.isNotEmpty) 'stack_raw': cut(text, maxStackRaw),
    },
    synthetic: !real && trace == null,
  );
}
