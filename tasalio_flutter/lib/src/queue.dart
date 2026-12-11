import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'data.dart';

/// `html` is an answer whose `Content-Type` is `text/html`, so not ingest's. `cut` is no answer because the request
/// timed out or its connection was reset, as opposed to one that never reached a server.
typedef Reply = ({int status, Object? body, int retryAfter, String categories, bool html, bool cut});

/// `network` is an answer from something between the app and ingest, a captive portal or a proxy: the queue waits
/// for the network to change.
typedef Decision = ({String action, int wait, String code, List<String>? categories, bool billing, bool network});

const _monthlyHold = 21600;
const _maxHold = 3600;
const _portalMs = 300000;

bool isHtml(String? contentType) => (contentType ?? '').toLowerCase().contains('text/html');

/// spec/fixtures/responses.json as a function, for a client runtime. `wait` is seconds; 0 lets the local schedule decide.
Decision decide(int status, Object? body, [int retryAfter = 0, String rateLimitCategories = '', bool html = false]) {
  final b = body is Map ? body : const {};
  final named = switch (b['error'] ?? b['message']) { final String s => s, _ => '' };
  final code = named.isNotEmpty ? named : (status > 0 ? 'http_$status' : 'network');
  Decision d(String action, [int wait = 0, String? c, bool network = false]) =>
      (action: action, wait: wait, code: c ?? code, categories: null, billing: false, network: network);
  if (status == 0) return d('retry');
  if (html || (status >= 300 && status < 400)) return d('retry', 0, 'portal', true);
  if (status < 300) return d('drop', 0, 'ok');
  if (status == 400) return d(code.toLowerCase().contains('gzip') ? 'degrade' : 'drop');
  // Only ingest's own envelope stops sending: a proxy's 403 says nothing about the key.
  if (status == 401 || status == 403) return named.isEmpty ? d('retry', 0, code, true) : d('shutdown');
  if (status == 413) return d('split');
  if (status == 429) {
    final billing = RegExp(r'monthly_(error_|replay_)?cap_exceeded$').hasMatch(code);
    final i = rateLimitCategories.indexOf(':');
    final secs = int.tryParse(i < 0 ? rateLimitCategories : rateLimitCategories.substring(0, i)) ?? 0;
    final wait = secs > 0 ? secs : retryAfter;
    final cats = i < 0 ? <String>[] : rateLimitCategories.substring(i + 1).split(';').map((c) => c.trim()).where((c) => c.isNotEmpty).toList();
    return (
      action: 'hold',
      wait: billing ? min(wait > 0 ? wait : _monthlyHold, _monthlyHold) : min(wait, _maxHold),
      code: code,
      categories: cats.isEmpty ? null : cats,
      billing: billing,
      network: false,
    );
  }
  if (status < 500 && status != 408) return d('drop');
  return d('retry', min((status == 503 || status == 408) && retryAfter == 0 ? 10 : retryAfter, _maxHold));
}

/// A hold covers the endpoint's own categories, narrowed (never widened) by the server's list.
List<String> held(List<String> own, List<String>? named) {
  final narrowed = named == null ? const <String>[] : own.where(named.contains).toList();
  return narrowed.isNotEmpty ? narrowed : own;
}

/// `Retry-After` as delta-seconds or an HTTP-date; 0 when absent or unreadable.
int retryAfter(String? header, [DateTime? at]) {
  if (header == null || header.trim().isEmpty) return 0;
  final n = num.tryParse(header.trim());
  if (n != null) return max(0, n.ceil());
  final m = RegExp(r'(\d{1,2}) (Jan|Feb|Mar|Apr|May|Jun|Jul|Aug|Sep|Oct|Nov|Dec) (\d{4}) (\d\d):(\d\d):(\d\d) GMT').firstMatch(header);
  if (m == null) return 0;
  final p = [for (final i in [3, 1, 4, 5, 6]) int.parse(m[i]!)];
  final t = DateTime.utc(p[0], 'JanFebMarAprMayJunJulAugSepOctNovDec'.indexOf(m[2]!) ~/ 3 + 1, p[1], p[2], p[3], p[4]);
  return max(0, (t.difference(at ?? DateTime.now()).inMilliseconds / 1000).ceil());
}

class Entry {
  Entry(this.c, this.s) : n = bytes(s);
  final String c;
  final String s;
  final int n;
  int tries = 0;

  /// Where the record is stored, when it is.
  String? file;
}

class Route {
  Route(this.path, this.cats, this.max);
  final String path;
  final List<String> cats;
  final int max;
  List<Entry> q = [];
}

typedef Send = Future<Reply> Function(String path, String body, bool gzip);

enum _Result { ok, failed, split, retry, stop }

const _evict = ['event', 'identify', 'error'];

/// The two ingest queues, holds, retries and the client report (spec sections 15, 16 and 20).
class Dispatcher {
  Dispatcher({
    required this.send,
    required this.log,
    required this.maxQueueSize,
    required this.maxBytes,
    required this.added,
    required this.removed,
    this.maxBatchSize = 50,
  }) : _batch = maxBatchSize;
  final Send send;
  final Log log;
  final int maxQueueSize;
  final int maxBytes;
  final int maxBatchSize;
  final void Function(Entry) added;
  final void Function(List<Entry>) removed;

  /// Records in the next request: halved after a timeout or a reset, whole again after an acceptance.
  int _batch;

  /// Until when a captive portal or a proxy's page stands between the app and ingest.
  var _portal = 0;

  /// What the SDK cost the app since the last report (api.md section 5).
  double? initMs;
  var _high = 0;
  var _requests = 0;
  var _raw = 0;
  int? _reported;

  /// Body-level `context` for both endpoints, as JSON.
  String context = '{}';

  /// Nothing is sent before this completes: remote config may turn sending off or down first.
  Future<void> gate = Future.value();
  final routes = [Route('/v1/errors', ['error'], maxErrorItems), Route('/v1/batch', ['event', 'identify'], maxBatchItems)];
  final _counts = <String, int>{};
  final _until = <String, int>{};
  final _strikes = <String, int>{};

  /// Holds the server asked for (429), which coming back to the foreground does not lift.
  final _firm = <String, int>{};
  final inflight = <Entry>{};
  Future<bool>? _chain;
  Timer? _wake;
  int _wakeAt = 0;
  Timer? _reportTimer;
  var _gzip = true;
  var _billingSaid = false;
  var stopped = false;
  var bytes = 0;

  Route route(String c) => routes.firstWhere((r) => r.cats.contains(c));

  int get size => routes.fold(0, (n, r) => n + r.q.length);

  bool push(String c, String s, [String? file]) {
    if (stopped) return false;
    final e = Entry(c, s)..file = file;
    route(c).q.add(e);
    bytes += e.n;
    if (file == null) added(e);
    _high = max(_high, size);
    while (size > maxQueueSize || bytes > maxBytes) {
      Entry? victim;
      for (final cat in _evict) {
        final q = route(cat).q;
        final i = q.indexWhere((e) => e.c == cat && !inflight.contains(e));
        if (i < 0) continue;
        victim = q.removeAt(i);
        break;
      }
      if (victim == null) break;
      bytes -= victim.n;
      removed([victim]);
      count('queue_overflow', victim.c);
      log.debug('the queue is full, so its oldest ${victim.c} was dropped');
    }
    return true;
  }

  void count(String reason, String c, [int n = 1]) {
    _counts.update('$reason|$c', (v) => v + n, ifAbsent: () => n);
    _reportTimer ??= Timer(const Duration(minutes: 1), () {
      _reportTimer = null;
      flush();
    });
  }

  void remove(Iterable<Entry> entries) {
    final gone = entries.toSet();
    final out = <Entry>[];
    for (final r in routes) {
      out.addAll(r.q.where(gone.contains));
      r.q.removeWhere(gone.contains);
    }
    bytes -= out.fold(0, (n, e) => n + e.n);
    inflight.removeAll(gone);
    if (out.isNotEmpty) removed(out);
  }

  /// An opt-out reaches what is already queued, retries included: an event or an identify that carries identity
  /// is dropped and counted, and an error goes on without it (spec section 17).
  void forget() {
    const ids = ['user_id', 'device_id', 'session_id'];
    for (final r in routes) {
      for (final e in [...r.q]) {
        Map? record;
        try {
          record = jsonDecode(e.s) as Map;
        } catch (_) {
          // a record that cannot be read is not kept on trust
        }
        if (record != null && !ids.any(record.containsKey)) continue;
        final at = r.q.indexOf(e);
        remove([e]);
        if (e.c != 'error' || record == null) {
          count('consent', e.c);
          continue;
        }
        ids.forEach(record.remove);
        final bare = Entry(e.c, jsonEncode(record))..tries = e.tries;
        r.q.insert(at, bare);
        bytes += bare.n;
        added(bare);
      }
    }
  }

  /// [firm] asks only about the holds an explicit flush does not lift: the server's own, and a captive portal.
  bool isHeld(List<String> cats, [bool firm = false]) {
    final t = mono();
    return _portal > t || cats.any((c) => ((firm ? _firm : _until)[c] ?? 0) > t);
  }

  /// Milliseconds until the first route with work is free to send, or -1 when there is none.
  int nextIn() {
    final t = mono();
    final waits = [for (final r in routes) if (r.q.isNotEmpty) r.cats.map((c) => max(0, max(_portal, _until[c] ?? 0) - t)).reduce(max)];
    return waits.isEmpty ? -1 : waits.reduce(min);
  }

  /// [firm] is a wait the server asked for, which an explicit flush never lifts; a bare `408` or `503`'s 10 s is
  /// the SDK's own floor, and it does.
  void _hold(List<String> cats, int seconds, bool floor, [bool firm = true]) {
    for (final c in cats) {
      final n = _strikes.update(c, (v) => v + 1, ifAbsent: () => 1);
      final raw = min(1800000, 3000 * pow(2, n - 1).toInt());
      final local = max(1500, (raw + (Random().nextDouble() - 0.5) * raw).ceil());
      final server = min(seconds * 1000, 21600000);
      final wait = floor ? max(server, local) : (server > 0 ? server : local);
      _until[c] = max(_until[c] ?? 0, mono() + wait);
      if (firm && server > 0) _firm[c] = _until[c]!;
    }
  }

  void _clear(List<String> cats) {
    for (final c in cats) {
      _until.remove(c);
      _strikes.remove(c);
      _firm.remove(c);
    }
  }

  /// Back in the foreground: what waited on the network or behind a captive portal is tried at once; what the server
  /// held stays held (spec section 15.1).
  void online() {
    final t = mono();
    _portal = 0;
    _until.removeWhere((c, _) => (_firm[c] ?? 0) <= t);
    _strikes.clear();
    schedule(0);
  }

  void schedule(int ms) {
    if (stopped || ms < 0 || (_wake != null && _wakeAt <= mono() + ms)) return;
    _wake?.cancel();
    _wakeAt = mono() + ms;
    _wake = Timer(Duration(milliseconds: ms), () {
      _wake = null;
      flush().then((_) {
        final next = nextIn();
        if (next >= 0) schedule(max(next, 1000));
      });
    });
  }

  void dispose() {
    _wake?.cancel();
    _reportTimer?.cancel();
  }

  /// Every record queued when this is called was accepted. One drain at a time. [explicit] is the app asking: it
  /// tries past the local backoff, never past a wait the server asked for.
  Future<bool> flush([bool explicit = false]) {
    Future<bool> run() => _drain(explicit).catchError((Object _) => false);
    final previous = _chain;
    final p = previous == null ? run() : previous.then((_) => run());
    _chain = p;
    p.then((_) {
      if (identical(_chain, p)) _chain = null;
    });
    return p;
  }

  Future<bool> _drain(bool explicit) async {
    await gate;
    if (stopped) return false;
    final owed = {for (final r in routes) ...r.q};
    var ok = true;
    var sentBatch = false;
    for (final r in routes) {
      if (!r.q.any(owed.contains)) continue;
      if (r.path == '/v1/batch') sentBatch = true;
      if (!await _drainRoute(r, owed, explicit)) ok = false;
    }
    if (!sentBatch && _counts.isNotEmpty && !stopped && !isHeld(const ['event'])) await _request(routes[1], const []);
    return ok && !stopped;
  }

  Future<bool> _drainRoute(Route r, Set<Entry> owed, bool explicit) async {
    var limit = min(r.max, _batch);
    var ok = true;
    while (!stopped && !isHeld(r.cats, explicit)) {
      final pending = r.q.where((e) => owed.contains(e) && !inflight.contains(e)).toList();
      if (pending.isEmpty) break;
      final chunk = <Entry>[];
      var size = 0;
      for (final e in pending.take(limit)) {
        if (chunk.isNotEmpty && size + e.n > maxBodyBytes) break;
        chunk.add(e);
        size += e.n;
      }
      final result = await _request(r, chunk);
      if (result == _Result.split) {
        if (chunk.length == 1) {
          _drop(chunk, 'invalid', 'a ${r.path} record the server refused as too large');
          ok = false;
        } else {
          limit = max(1, chunk.length >> 1);
        }
        continue;
      }
      limit = min(r.max, _batch);
      if (result == _Result.failed) ok = false;
      if (result == _Result.stop || result == _Result.retry) return false;
      owed.removeAll(chunk);
    }
    return ok && !r.q.any(owed.contains);
  }

  void _drop(List<Entry> entries, String reason, String what) {
    remove(entries);
    for (final e in entries) {
      count(reason, e.c);
    }
    log.warn('dropped ${entries.length} $what', what);
  }

  /// A request body for a route; a batch carries the pending client report, and what the SDK cost the app with
  /// the first batch and then once a minute.
  ({String body, ({Map<String, int> counts, bool overhead})? taken}) body(Route r, List<Entry> entries) {
    final b = StringBuffer(r.path == '/v1/errors'
        ? '{"errors":[${entries.map((e) => e.s).join(',')}]'
        : '{"batch":[${entries.where((e) => e.c == 'event').map((e) => e.s).join(',')}],"identify":[${entries.where((e) => e.c == 'identify').map((e) => e.s).join(',')}]');
    b.write(',"context":$context,"sent_at":"${iso()}"');
    final overhead = _reported == null || mono() - _reported! >= 60000;
    if (r.path != '/v1/batch' || (_counts.isEmpty && !overhead)) return (body: '$b}', taken: null);
    final counts = Map.of(_counts);
    final report = {
      if (counts.isNotEmpty)
        'discarded': [
          for (final MapEntry(:key, :value) in counts.entries) {'reason': key.split('|')[0], 'category': key.split('|')[1], 'quantity': value},
        ],
      if (overhead) 'overhead': {'init_ms': ?initMs, 'queue_high_water': _high, 'requests': _requests, 'bytes_raw': _raw},
    };
    return (body: '$b,"client_report":${jsonEncode(report)}}', taken: (counts: counts, overhead: overhead));
  }

  void _commit(({Map<String, int> counts, bool overhead})? taken) {
    if (taken == null) return;
    if (taken.overhead) {
      _reported = mono();
      initMs = null;
      _high = size;
      _requests = _raw = 0;
    }
    for (final MapEntry(:key, :value) in taken.counts.entries) {
      final left = (_counts[key] ?? 0) - value;
      left > 0 ? _counts[key] = left : _counts.remove(key);
    }
  }

  Future<_Result> _request(Route r, List<Entry> entries) async {
    inflight.addAll(entries);
    try {
      final built = body(r, entries);
      for (;;) {
        _requests++;
        _raw += built.body.length;
        final reply = await send(r.path, built.body, _gzip);
        final d = decide(reply.status, reply.body, reply.retryAfter, reply.categories, reply.html);
        log.debug('${r.path} answered ${reply.status} (${d.code})');
        if (d.action == 'degrade' && _gzip) {
          _gzip = false;
          log.warn('the server could not inflate a compressed request; sending uncompressed from now on');
          continue;
        }
        if (d.network) {
          _portal = mono() + _portalMs;
          log.warn('${r.path} was answered by something other than ingest (a captive portal or a proxy); the queue is kept', 'portal');
          schedule(_portalMs);
          return _Result.retry;
        }
        if (d.action == 'drop' || d.action == 'degrade') {
          _clear(r.cats);
          if (d.code == 'ok') {
            _batch = maxBatchSize;
            _commit(built.taken);
          }
          final refused = d.code == 'ok' ? _rejected(r, entries, reply.body) : entries;
          remove(entries);
          for (final e in refused) {
            count('invalid', e.c);
          }
          if (d.code != 'ok' && entries.isNotEmpty) log.warn('the server refused ${entries.length} ${r.path} record(s) (${d.code}); they were dropped', d.code);
          return refused.isEmpty ? _Result.ok : _Result.failed;
        }
        if (d.action == 'split') return _Result.split;
        if (d.action == 'shutdown') {
          stopped = true;
          log.error('the key was refused (${d.code}); nothing more is sent');
          for (final q in routes) {
            _drop(q.q.toList(), 'send_error', 'queued record(s) after the key was refused');
          }
          return _Result.stop;
        }
        if (d.action == 'hold') {
          final cats = held(r.cats, d.categories);
          _hold(cats, d.wait, false);
          for (final c in cats) {
            _firm[c] = _until[c]!;
          }
          if (d.billing && !_billingSaid) {
            _billingSaid = true;
            log.error('the monthly cap was reached (${d.code}); sending pauses and is retried at most every six hours');
          } else {
            log.debug('${r.path} held: ${cats.join(', ')} (${d.code})');
          }
          schedule(nextIn());
          return _Result.retry;
        }
        // A phone is offline often and says so rarely: a failed connection never uses up the retry budget (spec
        // section 15.2). A batch that timed out on a slow link would time out again, so the next one is half the size.
        if (reply.status == 0) {
          if (reply.cut && entries.isNotEmpty) _batch = max(1, min(_batch, entries.length) >> 1);
        } else {
          var tries = 0;
          for (final e in entries) {
            tries = max(tries, ++e.tries);
          }
          if (tries >= 10) {
            _clear(r.cats);
            _drop(entries, 'send_error', '${r.path} record(s) after $tries failed attempts (${d.code})');
            return _Result.failed;
          }
        }
        _hold(r.cats, d.wait, true, reply.retryAfter > 0);
        schedule(nextIn());
        return _Result.retry;
      }
    } finally {
      inflight.removeAll(entries);
    }
  }

  List<Entry> _rejected(Route r, List<Entry> entries, Object? body) {
    if (body is! Map) return const [];
    for (final key in ['traits_dropped', 'identify_ignored', 'errors', 'suppressed', 'capped']) {
      final v = body[key];
      if ((v is List && v.isNotEmpty) || (v is num && v > 0)) log.warn('${r.path} $key: ${cut(jsonEncode(v), 500)}', key);
    }
    final list = body['errors'];
    if (list is! List) return const [];
    final positional = entries.where((e) => e.c != 'identify').toList();
    return [
      for (final x in list)
        if (x is Map && x['index'] is int && (x['index'] as int) >= 0 && (x['index'] as int) < positional.length) positional[x['index'] as int],
    ];
  }

  /// Queues what an earlier launch stored, within the server's 7-day window, with its own ids and timestamps.
  /// A record cut short by a crash mid-write is dropped and counted `invalid`, one past the window `send_error`.
  void adopt(List<(String, String, String)> stored) {
    final oldest = DateTime.now().subtract(maxAge);
    final stale = <Entry>[];
    for (final (file, c, s) in stored) {
      final t = DateTime.tryParse(RegExp(r'"timestamp":"([^"]+)"').firstMatch(s)?[1] ?? '');
      final known = routes.any((r) => r.cats.contains(c));
      final whole = s.startsWith('{') && s.endsWith('}') && known;
      if (whole && t != null && t.isAfter(oldest)) {
        push(c, s, file);
        continue;
      }
      stale.add(Entry(c, s)..file = file);
      if (known) count(whole && t != null ? 'send_error' : 'invalid', c);
    }
    if (stale.isNotEmpty) removed(stale);
    if (size > 0) schedule(0);
  }
}
