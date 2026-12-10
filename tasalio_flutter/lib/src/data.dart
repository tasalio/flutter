import 'dart:convert';
import 'dart:math';

import 'package:flutter/foundation.dart';

typedef Props = Map<String, Object?>;

// Mirrors spec/contracts; test/sdk_test.dart keeps them equal.
const maxBatchItems = 1000;
const maxErrorItems = 50;
const maxBodyBytes = 5242880;
const maxProps = 255;
const maxString = 255;
const maxDepth = 3;
const maxMessage = 8192;
const maxType = 256;
const maxStackRaw = 16384;
const maxFrames = 50;
const maxExceptions = 5;
const maxFrameString = 512;
const maxBreadcrumbs = 50;
const maxTags = 32;
const maxTraitValue = 255;
const maxTraitKey = 128;
const maxTraits = 100;
const maxAge = Duration(days: 7);

const blockedIds = {
  'anonymous', 'guest', 'distinct_id', 'distinctid', 'device_id', 'deviceid', 'user_id', 'userid', 'id', //
  'undefined', 'null', 'nan', 'none', 'true', 'false', '0', '[object object]',
};
const reservedTraits = {r'$email', r'$name', r'$username', r'$avatar', r'$created'};
const traitAliases = {
  'email': r'$email', 'name': r'$name', 'username': r'$username', 'avatar': r'$avatar', //
  'created': r'$created', 'createdat': r'$created',
};
const denyMessages = [
  'ResizeObserver loop limit exceeded',
  'ResizeObserver loop completed with undelivered notifications',
  'Script error.',
  'Non-Error promise rejection captured',
  'Non-Error exception captured',
];
const sensitiveKeys = [
  'password', 'passwd', 'pwd', 'secret', 'token', 'auth', 'authorization', 'api key', 'apikey', 'private key', //
  'jwt', 'bearer', 'session', 'session id', 'sessionid', 'sid', 'cookie', 'set cookie', 'csrf', 'xsrf', //
  'credential', 'credentials', 'card number', 'cvv', 'ssn', 'iban',
];
const filtered = '[Filtered]';

final Random _random = () {
  try {
    return Random.secure();
  } catch (_) {
    return Random();
  }
}();

String hex(int n) => List.generate(n, (_) => _random.nextInt(256).toRadixString(16).padLeft(2, '0')).join();

String uuid() {
  final h = hex(16);
  final variant = ((int.parse(h[16], radix: 16) & 3) | 8).toRadixString(16);
  return '${h.substring(0, 8)}-${h.substring(8, 12)}-4${h.substring(13, 16)}-$variant${h.substring(17, 20)}-${h.substring(20)}';
}

int nowMs() => DateTime.now().millisecondsSinceEpoch;

/// ISO-8601 in UTC with milliseconds, as the other SDKs send it.
String iso([DateTime? t]) => (t ?? DateTime.now()).toUtc().toIso8601String().replaceFirstMapped(RegExp(r'(\.\d{3})\d+Z$'), (m) => '${m[1]}Z');

String str(Object? v) {
  try {
    return '$v';
  } catch (_) {
    return '';
  }
}

int bytes(String s) {
  var n = 0;
  for (var i = 0; i < s.length; i++) {
    final c = s.codeUnitAt(i);
    if (c < 0x80) {
      n += 1;
    } else if (c < 0x800) {
      n += 2;
    } else if (c >= 0xd800 && c <= 0xdbff && i + 1 < s.length && (s.codeUnitAt(i + 1) & 0xfc00) == 0xdc00) {
      n += 4;
      i++;
    } else {
      n += 3;
    }
  }
  return n;
}

/// At most [max] UTF-8 bytes on a character boundary, with lone surrogates replaced.
String cut(String s, int max) {
  final out = StringBuffer();
  var size = 0;
  for (var i = 0; i < s.length; i++) {
    final c = s.codeUnitAt(i);
    final pair = c >= 0xd800 && c <= 0xdbff && i + 1 < s.length && (s.codeUnitAt(i + 1) & 0xfc00) == 0xdc00;
    final lone = !pair && c >= 0xd800 && c <= 0xdfff;
    final n = pair ? 4 : (c < 0x80 ? 1 : (c < 0x800 ? 2 : 3));
    if (size + n > max) break;
    size += n;
    if (lone) {
      out.write('�');
    } else if (pair) {
      out.write(s.substring(i, i + 2));
      i++;
    } else {
      out.writeCharCode(c);
    }
  }
  return out.toString();
}

/// FNV-1a, 32-bit, over UTF-8 bytes, as a number in [0, 1] (spec section 18). The prime is 2^24 + 0x193, multiplied
/// in two parts so no product passes 2^53, where JavaScript numbers lose bits.
double fnv(String unit) {
  var h = 0x811c9dc5;
  for (final b in utf8.encode(unit)) {
    h ^= b;
    h = (h * 0x193 + (h & 0xff) * 0x1000000) % 0x100000000;
  }
  return h / 0xffffffff;
}

/// OpenTelemetry's rejection threshold, `(1 - rate) * 2^56` in 14 hex digits without trailing zeros, computed
/// in two 28-bit halves so JavaScript numbers keep every bit.
String threshold(double rate) {
  final t = ((2 - rate) - 1) * 0x10000000;
  final hi = t.floor();
  final lo = ((t - hi) * 0x10000000).floor();
  return '${hi.toRadixString(16).padLeft(7, '0')}${lo.toRadixString(16).padLeft(7, '0')}'.replaceFirst(RegExp(r'0+$'), '');
}

bool sampled(double rate, [String? unit]) => rate >= 1 || (rate > 0 && (unit == null ? _random.nextDouble() : fnv(unit)) < rate);

String _words(String s) {
  final spaced = s.replaceAllMapped(RegExp(r'([a-z\d])([A-Z])'), (m) => '${m[1]} ${m[2]}').toLowerCase();
  return ' ${spaced.split(RegExp(r'[\s_.\-]+')).where((w) => w.isNotEmpty).join(' ')} ';
}

/// A key matches an entry when the entry's words appear in it as a run: `user_token`, not `author` (spec section 19).
bool sensitive(String key, List<String> extra) {
  final k = _words(key);
  return [...sensitiveKeys, ...extra].any((s) => s.trim().isNotEmpty && k.contains(_listed[s] ??= _words(s)));
}

/// The built-in list and `redactedKeys` as words, worked out once.
final _listed = <String, String>{};

/// `$app_version` and `$app_build` from a `<version>+<build number>`.
Props appVersion(String? build) {
  if (build == null) return {};
  final [version, ...number] = build.split('+');
  return {r'$app_version': version, if (number.isNotEmpty) r'$app_build': number.join('+')};
}

/// Without userinfo, query and fragment, and with each id, email or token segment as `*` (spec section 19).
String reduceUrl(String url) {
  final origin = RegExp(r'^(?:[a-zA-Z][a-zA-Z\d+.\-]*:)?(?://[^/?#]*)?').firstMatch(url)![0]!;
  final path = url.substring(origin.length).split(RegExp('[?#]')).first;
  return origin.replaceFirst(RegExp(r'//[^/?#]*@'), '//') +
      path.split('/').map((s) {
        var d = s;
        try {
          d = Uri.decodeComponent(s);
        } catch (_) {
          // a stray % is read as written
        }
        return RegExp(r'^\d+$').hasMatch(d) || d.contains('@') || (d.runes.length >= 16 && RegExp(r'\d|^[\da-fA-F-]+$').hasMatch(d)) ? '*' : s;
      }).join('/');
}

bool matches(List<Pattern> patterns, String value) => patterns.any((p) {
      try {
        return p is RegExp ? p.hasMatch(value) : value.contains(p);
      } catch (_) {
        return false;
      }
    });

/// A bounded, scrubbed, JSON-safe copy (spec sections 14, 19 and 21): cycles, throwing getters and
/// `toJson`, deep nesting and huge strings each cost at most a placeholder.
Props clean(Object? input, List<String> redact, {int keys = maxProps, int string = maxString}) {
  final out = <String, Object?>{};
  if (input is! Map) return out;
  final b = _Bounds(redact, string);
  try {
    for (final entry in input.entries) {
      if (out.length >= keys) break;
      final key = cut(str(entry.key), 255);
      out[key] = b.value(key, () => entry.value, 1);
    }
  } catch (_) {
    // a map that throws while iterating keeps what was read
  }
  return out;
}

/// One value under [clean]'s rules, for `setContext(name, value)`.
Object? cleanValue(String key, Object? value, List<String> redact) => _Bounds(redact, maxString).value(key, () => value, 1);

class _Bounds {
  _Bounds(this.redact, this.string);
  final List<String> redact;
  final int string;
  final path = Set<Object>.identity();
  var budget = 10000;

  Object? value(String key, Object? Function() read, int depth) {
    if (sensitive(key, redact)) return filtered;
    try {
      return shape(read(), depth);
    } catch (_) {
      return '[Unreadable]';
    }
  }

  Object? shape(Object? v, int depth) {
    budget--;
    if (v == null || v is bool) return v;
    if (v is String) return cut(v, string);
    if (v is num) return v.isFinite ? v : null;
    if (v is DateTime) return iso(v);
    if (v is Enum) return v.name;
    if (v is Function) return '[Function]';
    if (v is Error || v is Exception) return cut(str(v), string);
    if (path.contains(v)) return '[Circular]';
    if (depth >= maxDepth || budget <= 0) return v is Iterable ? '[List]' : '[Object]';
    path.add(v);
    try {
      if (v is Map) {
        final out = <String, Object?>{};
        for (final e in v.entries) {
          if (budget <= 0) break;
          final k = cut(str(e.key), 255);
          out[k] = value(k, () => e.value, depth + 1);
        }
        return out;
      }
      if (v is Iterable) return [for (final x in v.take(100)) if (budget > 0) value('', () => x, depth + 1)];
      return shape((v as dynamic).toJson(), depth + 1);
    } on NoSuchMethodError {
      return cut(str(v), string);
    } finally {
      path.remove(v);
    }
  }
}

/// Tags are flat strings (api.md section 9.2).
String? tagValue(Object? v) => v == null || v is Map || v is Iterable || v is Function ? null : cut(str(v), 200);

/// A user or device id after trimming, or null when it is not one (spec section 4.3). Numbers are ids.
String? validId(Object? v) {
  if (v is num && v.isFinite) v = '$v';
  if (v is! String) return null;
  final id = v.trim();
  return id.isNotEmpty && bytes(id) <= 255 && !blockedIds.contains(id.toLowerCase()) ? id : null;
}

String? traitKey(String key) =>
    key.startsWith(r'$') ? (reservedTraits.contains(key) ? key : null) : traitAliases[key.toLowerCase().replaceAll('_', '')] ?? key;

typedef TraitDrop = ({String key, String code});
typedef Traits = ({Props set, Props setOnce, List<String> unset, List<TraitDrop> drops});

/// spec/fixtures/traits.json: set, setOnce and unset as flat scalars, `$set` winning conflicts.
Traits parseTraits(Object? set, Object? setOnce, Object? unset) {
  final drops = <TraitDrop>[];
  var room = maxTraits;
  String? key(String raw) {
    final k = traitKey(raw);
    if (k == null) {
      drops.add((key: raw, code: 'reserved_key'));
    } else if (bytes(k) > maxTraitKey) {
      drops.add((key: raw, code: 'key_too_large'));
    } else if (room <= 0) {
      drops.add((key: k, code: 'too_many_keys'));
    } else {
      return k;
    }
    return null;
  }

  Props map(Object? input) {
    final out = <String, Object?>{};
    if (input is! Map) return out;
    for (final e in input.entries) {
      final raw = e.key;
      if (raw is! String) continue;
      final v = e.value;
      final bad = v is String ? bytes(v) > maxTraitValue : (v is num ? !v.isFinite : v is! bool);
      if (bad) {
        final k = traitKey(raw);
        drops.add(k == null ? (key: raw, code: 'reserved_key') : (key: k, code: v is String ? 'value_too_large' : 'invalid_type'));
        continue;
      }
      final k = key(raw);
      if (k == null) continue;
      out[k] = v;
      room--;
    }
    return out;
  }

  final s = map(set);
  final once = map(setOnce);
  final gone = <String>[];
  for (final raw in unset is List ? unset : const []) {
    if (raw is! String || raw.isEmpty) {
      drops.add((key: '', code: 'invalid_type'));
      continue;
    }
    final k = key(raw);
    if (k != null && !gone.contains(k)) {
      gone.add(k);
      room--;
    }
  }
  for (final k in once.keys.where(s.containsKey).toList()) {
    once.remove(k);
    drops.add((key: k, code: 'conflicting_op'));
  }
  final kept = gone.where((k) {
    if (!s.containsKey(k) && !once.containsKey(k)) return true;
    drops.add((key: k, code: 'conflicting_op'));
    return false;
  }).toList();
  return (set: s, setOnce: once, unset: kept, drops: drops);
}

typedef TasalioLogger = void Function(String level, String message);

void defaultLogger(String level, String message) => debugPrint('[tasalio] $message');

/// The SDK's own voice: once per cause per minute, never throwing, never recursing.
class Log {
  Log(this.out, this.verbose);
  final TasalioLogger out;
  bool verbose;
  final _seen = <String, int>{};
  var _busy = false;

  void debug(String message) {
    if (verbose) _emit('debug', message);
  }

  void warn(String message, [String? cause]) {
    if (_fresh(cause ?? message)) _emit('warn', message);
  }

  void error(String message, [String? cause]) {
    if (_fresh(cause ?? message)) _emit('error', message);
  }

  bool _fresh(String cause) {
    final t = nowMs();
    final last = _seen[cause];
    if (last != null && t - last < 60000) return verbose;
    if (_seen.length > 200) _seen.clear();
    _seen[cause] = t;
    return true;
  }

  void _emit(String level, String message) {
    if (_busy) return;
    _busy = true;
    try {
      out(level, message);
    } catch (_) {
      // the app's logger failed; there is nowhere left to say so
    } finally {
      _busy = false;
    }
  }
}
