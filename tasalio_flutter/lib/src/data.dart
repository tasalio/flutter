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
const maxTagValue = 200;
const maxCrumbString = 1024;
const maxAge = Duration(days: 7);

/// A string is cut to its limit plus this, redacted, then cut to its limit, so a secret that straddles the limit
/// is still seen whole (spec section 19.3).
const slack = 1024;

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
  'password', 'passwd', 'pwd', 'passphrase', 'secret', 'token', 'auth', 'authorization', 'api key', 'apikey', 'private key', //
  'jwt', 'bearer', 'session', 'session id', 'sessionid', 'sid', 'cookie', 'set cookie', 'csrf', 'xsrf', //
  'credential', 'credentials', 'signature', 'dsn', 'connection string', 'card number', 'cvv', 'cvc', 'pin', 'otp', 'ssn', 'iban',
];
const campaignParams = ['utm_source', 'utm_medium', 'utm_campaign', 'utm_term', 'utm_content'];
const filtered = '[Filtered]';
const redactMinBytes = 8;

/// contracts/redact-patterns.json, in its order: the pattern, what a match becomes, and the check it must pass.
final redactPatterns = <(RegExp, String, String?)>[
  (RegExp(r'-----BEGIN[A-Z ]*PRIVATE KEY-----(?:[\s\S]*?-----END[A-Z ]*PRIVATE KEY-----|[\s\S]*$)'), '[Filtered]', null),
  (RegExp(r'([A-Za-z][A-Za-z0-9+.-]*://)[^/\s:@]*:[^/\s?#]*@'), r'$1[Filtered]@', null),
  (
    RegExp(r'''([?&#;][^=&#\s]*(?:token|passw|pwd|secret|api[_-]?key|access[_-]?key|signature|credential|auth)[^=&#\s]*=|[?&#;](?:sig|key|code)=)[^&#\s"'<>]+''',
        caseSensitive: false),
    r'$1[Filtered]',
    null,
  ),
  (
    RegExp(
        r'''([A-Za-z0-9_.-]*(?:password|passwd|passphrase|secret|api[_-]?key|token|private[_-]?key|credential)[A-Za-z0-9_.-]*["']?[ \t]*[:=][ \t]*["']?)([^\s"',;&{}\[][^\s"',;&{}]{3,})''',
        caseSensitive: false),
    r'$1[Filtered]',
    null,
  ),
  (RegExp(r'\beyJ[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{2,}(?:\.[A-Za-z0-9_-]*)?'), '[Filtered]', null),
  (
    RegExp(
        r'\b(?:[sr]k_(?:live|test)_[A-Za-z0-9]{10,}|[a-z]{3}_sk_[A-Za-z0-9]{10,}|sk-(?:ant-|proj-)?[A-Za-z0-9_-]{20,}|(?:AKIA|ASIA)[0-9A-Z]{16}|AIza[0-9A-Za-z_-]{35}|gh[pousr]_[A-Za-z0-9]{36,}|github_pat_[A-Za-z0-9_]{22,}|glpat-[A-Za-z0-9_-]{20,}|xox[abeoprs]-[A-Za-z0-9-]{10,}|shp(?:at|ca|pa|ss)_[a-fA-F0-9]{32}|npm_[A-Za-z0-9]{36}|SG\.[A-Za-z0-9_-]{22}\.[A-Za-z0-9_-]{43})'),
    '[Filtered]',
    null,
  ),
  (RegExp(r'\b(Bearer|Basic)[ \t]+([A-Za-z0-9._~+/=-]{12,})', caseSensitive: false), r'$1 [Filtered]', 'credential'),
  (RegExp(r'\b[2-6](?:[ -]?[0-9]){12,18}\b'), '[Filtered]', 'luhn'),
  (RegExp(r'\b[A-Z]{2}[0-9]{2}(?:[ ]?[A-Z0-9]){11,30}\b'), '[Filtered]', 'iban_mod97'),
];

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

final _clock = Stopwatch()..start();

/// Milliseconds on a clock that never goes back, for holds, backoff, rate valves and durations. The fixture runner
/// moves it with its own timers.
int Function() mono = () => _clock.elapsedMilliseconds;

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

final _lower = RegExp(r'([a-z\d])([A-Z])');
final _acronym = RegExp(r'([A-Z]+)([A-Z][a-z])');
final _breaks = RegExp(r'[\s_.\-]+');

/// Lowercase words, split at `_`, `-`, `.`, spaces and case boundaries: `AWSSecretKey` is `aws secret key`.
String _words(String s) {
  String apart(Match m) => '${m[1]} ${m[2]}';
  final spaced = s.replaceAllMapped(_lower, apart).replaceAllMapped(_acronym, apart).toLowerCase();
  return ' ${spaced.split(_breaks).where((w) => w.isNotEmpty).join(' ')} ';
}

final _builtIn = sensitiveKeys.map(_words).toList();
final _known = <String, bool>{};

/// A key matches an entry when the entry's words appear in it as a run (`user_token`, not `author`), or when an
/// entry that is a `RegExp` matches it as written (spec section 19.2).
bool sensitive(String key, List<Pattern> extra) {
  if (_known.length > 2000) _known.clear();
  if (_known[key] ??= _builtIn.any(_words(key).contains)) return true;
  if (extra.isEmpty) return false;
  final k = _words(key);
  return extra.any((e) => e is RegExp ? e.hasMatch(key) : (e is String && e.trim().isNotEmpty && k.contains(_words(e))));
}

final _notDigit = RegExp(r'\D');
const _doubled = [0, 2, 4, 6, 8, 1, 3, 5, 7, 9];

bool _luhn(String text) {
  final d = text.replaceAll(_notDigit, '');
  var sum = 0;
  for (var i = 0; i < d.length; i++) {
    final n = d.codeUnitAt(d.length - 1 - i) - 0x30;
    sum += i.isOdd ? _doubled[n] : n;
  }
  return d.length >= 13 && d.length <= 19 && sum % 10 == 0;
}

bool _iban(String text) {
  final s = text.replaceAll(' ', '');
  if (s.length < 15 || s.length > 34) return false;
  var r = 0;
  for (final c in '${s.substring(4)}${s.substring(0, 4)}'.codeUnits) {
    r = c > 0x39 ? (r * 100 + c - 55) % 97 : (r * 10 + c - 0x30) % 97;
  }
  return r == 1;
}

final _checks = <String, bool Function(Match m, String text)>{
  'credential': (m, _) {
    final g = m[2] ?? '';
    return RegExp(r'[0-9._~+/=-]').hasMatch(g) || (RegExp('[A-Z]').hasMatch(g.substring(1)) && RegExp('[a-z]').hasMatch(g));
  },
  'luhn': (m, text) =>
      !RegExp(r'\d\.$').hasMatch(text.substring(0, m.start)) && !RegExp(r'^\.\d').hasMatch(text.substring(m.end)) && _luhn(m[0]!),
  'iban_mod97': (m, _) => _iban(m[0]!),
};

/// A pattern that begins with a run it keeps (a URL scheme, the start of a name) is run from what follows the run:
/// a backtracking engine would otherwise read the run again from each of its characters. What is replaced is the same.
const _schemeLead = '([A-Za-z][A-Za-z0-9+.-]*';
const _nameLead = '([A-Za-z0-9_.-]*';
final _run = [
  for (final (re, _, _) in redactPatterns)
    switch ([_schemeLead, _nameLead].where(re.pattern.startsWith).firstOrNull) {
      final lead? => RegExp('(${re.pattern.substring(lead.length)}', caseSensitive: re.isCaseSensitive),
      null => re,
    },
];
final _schemeChar = RegExp(r'[A-Za-z0-9+.\-]');
final _letter = RegExp(r'[A-Za-z]');

bool _schemeEndsAt(String text, int at) {
  for (var i = at - 1; i >= 0 && _schemeChar.hasMatch(text[i]); i--) {
    if (_letter.hasMatch(text[i])) return true;
  }
  return false;
}

final _seen = <String, String>{};

String _patterns(String text) {
  var out = text;
  for (var n = 0; n < _run.length; n++) {
    final (re, replace, check) = redactPatterns[n];
    final scheme = re.pattern.startsWith(_schemeLead);
    out = out.replaceAllMapped(_run[n], (m) {
      if ((check != null && !_checks[check]!(m, m.input)) || (scheme && !_schemeEndsAt(m.input, m.start))) return m[0]!;
      return replace.replaceFirst(r'$1', m.groupCount > 0 ? m[1] ?? '' : '');
    });
  }
  return out;
}

/// The value patterns of contracts/redact-patterns.json, after the caller's literals (spec section 19.3).
String redactText(String text, [List<String> literals = const []]) {
  for (final v in literals) {
    if (text.contains(v)) text = text.replaceAll(v, filtered);
  }
  if (text.length < redactMinBytes && bytes(text) < redactMinBytes) return text;
  // A screen name, a time zone, a plan's name: most short strings come again, so their answer is kept.
  if (text.length >= 256) return _patterns(text);
  if (_seen.length >= 1000) _seen.clear();
  return _seen[text] ??= _patterns(text);
}

/// `redactedKeys`, and the literals of `redactValues` with the SDK's own key.
typedef Redact = ({List<Pattern> keys, List<String> values});

/// One string, redacted before it is cut to its limit.
String redacted(Redact r, String s, int limit) => cut(redactText(cut(s, limit + slack), r.values), limit);

/// Keys and string values of plain data, however nested.
Object? redactDeep(Redact r, Object? v, int limit, [int depth = 0]) {
  if (v is String) return redacted(r, v, limit);
  if (depth > 8) return v;
  if (v is List) return [for (final x in v) redactDeep(r, x, limit, depth + 1)];
  if (v is! Map) return v;
  return <String, Object?>{
    for (final MapEntry(:key, :value) in v.entries)
      if (key is String) key: sensitive(key, r.keys) ? filtered : redactDeep(r, value, limit, depth + 1),
  };
}

/// Redaction over a whole record, after the before-hook and before the queue (spec section 14). Ids, names, types
/// and a frame's file and function stay as they are.
Props scrub(Redact r, String category, Props record) {
  final out = {...record};
  void on(Props o, String key, int limit) {
    if (o[key] case final String s) o[key] = redacted(r, s, limit);
  }

  void deep(String key, int limit) {
    if (out[key] != null) out[key] = redactDeep(r, out[key], limit);
  }

  void each(String key, void Function(Props) fn) {
    if (out[key] case final List list) {
      out[key] = [
        for (final x in list)
          if (x is Map) <String, Object?>{...x.cast<String, Object?>()}.also(fn) else x,
      ];
    }
  }

  if (category == 'event') {
    deep('payload', maxString);
    deep('context', maxString);
  } else if (category == 'identify') {
    deep(r'$set', maxTraitValue);
    deep(r'$set_once', maxTraitValue);
  } else {
    each('exceptions', (x) {
      on(x, 'value', maxMessage);
      on(x, 'stack_raw', maxStackRaw);
    });
    each('breadcrumbs', (x) {
      on(x, 'message', maxCrumbString);
      if (x['data'] != null) x['data'] = redactDeep(r, x['data'], maxCrumbString);
    });
    if (out['tags'] case final Map tags) {
      out['tags'] = {
        for (final MapEntry(:key, :value) in tags.entries)
          if (key is String) key: sensitive(key, r.keys) ? filtered : (value is String ? redacted(r, value, maxTagValue) : value),
      };
    }
    deep('context', maxString);
  }
  return out;
}

extension on Props {
  Props also(void Function(Props) fn) {
    fn(this);
    return this;
  }
}

/// `$app_version` and `$app_build` from a `<version>+<build number>`.
Props appVersion(String? build) {
  if (build == null) return {};
  final [version, ...number] = build.split('+');
  return {r'$app_version': version, if (number.isNotEmpty) r'$app_build': number.join('+')};
}

final _origin = RegExp(r'^(?:[a-zA-Z][a-zA-Z\d+.\-]*:)?(?://[^/?#]*)?');
final _link = RegExp(r'^/|^[a-zA-Z][a-zA-Z\d+.\-]*://');

/// Without userinfo, query and fragment, and with each email or token segment as `*` (spec section 19.5). A span
/// or breadcrumb URL loses its numeric ids too; a [page], a screen or a deep link keeps them for product analytics.
String reduceUrl(String url, {bool page = false}) {
  final origin = _origin.firstMatch(url)![0]!;
  final path = url.substring(origin.length).split(RegExp('[?#]')).first;
  return origin.replaceFirst(RegExp(r'//[^/?#]*@'), '//') +
      path.split('/').map((s) {
        var d = s;
        try {
          d = Uri.decodeComponent(s);
        } catch (_) {
          // a stray % is read as written
        }
        final id = !page && RegExp(r'^\d+$').hasMatch(d);
        return id || d.contains('@') || (d.runes.length >= 16 && RegExp(r'\d|^[\da-fA-F-]+$').hasMatch(d)) ? '*' : s;
      }).join('/');
}

/// A deep link reduced like a page URL and cut like any context string, never inside a `%XX` escape.
String reduceLink(String url) {
  final reduced = reduceUrl(url, page: true);
  final short = cut(reduced, maxString);
  return short.length < reduced.length ? short.replaceFirst(RegExp(r'%[\da-fA-F]?$'), '') : short;
}

/// A screen name that is a path or a link is reduced like one; any other name stays as it is.
String reduceScreen(String name) => _link.hasMatch(name) ? reduceLink(name) : name;

/// The campaign parameters of a link's query, which go in the event's context before the link is reduced.
Props campaign(String url) {
  final query = url.split('#').first.split('?').skip(1).join('?');
  final out = <String, Object?>{};
  for (final pair in query.split('&')) {
    final i = pair.indexOf('=');
    final k = i < 0 ? pair : pair.substring(0, i);
    if (i < 0 || !campaignParams.contains(k)) continue;
    final v = pair.substring(i + 1).replaceAll('+', ' ');
    try {
      out[k] = Uri.decodeComponent(v);
    } catch (_) {
      out[k] = v;
    }
  }
  return out;
}

/// spec section 4.4: a string is a host that matches itself and its subdomains, never a host that only contains it;
/// a `RegExp` is tested against the whole URL.
bool aimedAt(List<Pattern> targets, Uri url) {
  final host = url.host.toLowerCase();
  return targets.any((t) {
    if (t is RegExp) return t.hasMatch('$url');
    if (t is! String || t.trim().isEmpty) return false;
    final want = (Uri.tryParse(t.contains('://') ? t : 'x://$t')?.host ?? t).toLowerCase();
    return want.isNotEmpty && (host == want || host.endsWith('.$want'));
  });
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
Props clean(Object? input, List<Pattern> redact, {int keys = maxProps, int string = maxString}) {
  final out = <String, Object?>{};
  if (input is! Map) return out;
  final b = _Bounds(redact, string + slack);
  try {
    for (final entry in input.entries) {
      if (out.length >= keys) break;
      final key = cut(keyName(entry.key), 255);
      out[key] = b.value(key, () => entry.value, 1);
    }
  } catch (_) {
    // a map that throws while iterating keeps what was read
  }
  return out;
}

/// One value under [clean]'s rules, for `setContext(name, value)` and for a thrown value that is no error.
Object? cleanValue(String key, Object? value, List<Pattern> redact) => _Bounds(redact, maxString + slack).value(key, () => value, 1);

/// An object the SDK does not read is sent as the name of its type, found without running its `toString`,
/// `runtimeType` or any other code of the app (spec section 19.7).
String typeName(Object v) => '[${RegExp("'(.+)'").firstMatch(Error.safeToString(v))?[1] ?? 'Object'}]';

/// For the SDK's own log lines and for a thrown value that is no error: an error's message is read the language's
/// way, and nothing else of the app's is run.
String describe(Object? v) => switch (v) {
      null || num() || bool() => '$v',
      String() => v,
      Error() || Exception() => str(v),
      Map() || Iterable() => jsonEncode(cleanValue('', v, const [])),
      _ => typeName(v),
    };

String keyName(Object? k) => k is String ? k : (k == null || k is num || k is bool ? '$k' : typeName(k));

class _Bounds {
  _Bounds(this.redact, this.string);
  final List<Pattern> redact;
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
    if (v is BigInt || v is Uri || v is Duration) return cut('$v', string);
    if (v is Function) return '[Function]';
    if (v is Error || v is Exception) return cut(str(v), string);
    if (v is! Map && v is! Iterable) return typeName(v);
    if (path.contains(v)) return '[Circular]';
    if (depth >= maxDepth || budget <= 0) return v is Iterable ? '[List]' : '[Object]';
    path.add(v);
    try {
      if (v is Map) {
        final out = <String, Object?>{};
        for (final e in v.entries) {
          if (budget <= 0) break;
          final k = cut(keyName(e.key), 255);
          out[k] = value(k, () => e.value, depth + 1);
        }
        return out;
      }
      return [for (final x in (v as Iterable).take(100)) if (budget > 0) value('', () => x, depth + 1)];
    } finally {
      path.remove(v);
    }
  }
}

/// Tags are flat strings (api.md section 9.2): a string, a number, a boolean or an enum's name.
String? tagValue(Object? v) => switch (v) {
      String() => cut(v, maxTagValue + slack),
      num() || bool() => '$v',
      Enum() => v.name,
      _ => null,
    };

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
