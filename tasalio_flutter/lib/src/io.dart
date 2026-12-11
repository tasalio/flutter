import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';
import 'dart:ui' show IsolateNameServer;

import 'package:flutter/widgets.dart';

import 'client.dart';
import 'data.dart';
import 'options.dart';
import 'stack.dart';

const _os = {'android': 'Android', 'ios': 'iOS', 'macos': 'macOS', 'linux': 'Linux', 'windows': 'Windows', 'fuchsia': 'Fuchsia'};

/// The device from dart:io, the engine and libc. Each part that cannot be read is left out.
Props about() {
  final out = <String, Object?>{r'$os': _os[Platform.operatingSystem] ?? Platform.operatingSystem};
  void read(void Function() fn) {
    try {
      fn();
    } catch (_) {
      // this part of the context is not available here
    }
  }

  read(() {
    out[r'$os_version'] = Platform.isAndroid
        ? _native(DynamicLibrary.open('libc.so'), 'ro.build.version.release')
        : RegExp(r'\d+(\.\d+)+').firstMatch(Platform.operatingSystemVersion)?[0];
  });
  read(() {
    out[r'$device_model'] = Platform.isAndroid
        ? _native(DynamicLibrary.open('libc.so'), 'ro.product.model')
        : Platform.environment['SIMULATOR_MODEL_IDENTIFIER'] ??
            (Platform.isIOS || Platform.isMacOS ? _native(DynamicLibrary.process(), Platform.isIOS ? 'hw.machine' : 'hw.model') : null);
  });
  read(() {
    final display = WidgetsBinding.instance.platformDispatcher.implicitView!.display;
    final size = display.size / display.devicePixelRatio;
    out[r'$device'] = Platform.isAndroid || Platform.isIOS ? (size.shortestSide >= 600 ? 'tablet' : 'mobile') : 'desktop';
    out[r'$screen_width'] = size.width.round();
    out[r'$screen_height'] = size.height.round();
  });
  read(() => out[r'$locale'] = WidgetsBinding.instance.platformDispatcher.locale.toLanguageTag());
  read(() {
    out[r'$timezone'] = Platform.isAndroid
        ? _native(DynamicLibrary.open('libc.so'), 'persist.sys.timezone')
        : Platform.isIOS || Platform.isMacOS
            ? _appleZone()
            : RegExp(r'zoneinfo/+(.+)$').firstMatch(Link('/etc/localtime').targetSync())?[1];
  });
  out.removeWhere((_, v) => v == null || v == '');
  return out;
}

/// An Android system property, or a `sysctlbyname` value on Apple platforms.
String? _native(DynamicLibrary libc, String name) {
  final malloc = libc.lookupFunction<Pointer<Uint8> Function(IntPtr), Pointer<Uint8> Function(int)>('malloc');
  final free = libc.lookupFunction<Void Function(Pointer<Uint8>), void Function(Pointer<Uint8>)>('free');
  final mem = malloc(512);
  try {
    final key = utf8.encode('$name\u0000');
    mem.asTypedList(key.length).setAll(0, key);
    final size = (mem + 256).cast<IntPtr>()..value = 240;
    final value = mem + 272;
    value.asTypedList(240).fillRange(0, 240, 0);
    if (Platform.isAndroid) {
      libc.lookupFunction<Int32 Function(Pointer<Uint8>, Pointer<Uint8>), int Function(Pointer<Uint8>, Pointer<Uint8>)>('__system_property_get')(mem, value);
    } else {
      libc.lookupFunction<Int32 Function(Pointer<Uint8>, Pointer<Uint8>, Pointer<IntPtr>, Pointer<Void>, IntPtr),
          int Function(Pointer<Uint8>, Pointer<Uint8>, Pointer<IntPtr>, Pointer<Void>, int)>('sysctlbyname')(mem, value, size, nullptr, 0);
    }
    final text = value.asTypedList(240);
    final end = text.indexOf(0);
    return utf8.decode(text.sublist(0, end < 0 ? 239 : end), allowMalformed: true).trim();
  } finally {
    free(mem);
  }
}

/// The IANA name of the device's time zone, from CoreFoundation.
String? _appleZone() {
  final cf = DynamicLibrary.process();
  final zone = cf.lookupFunction<Pointer<Void> Function(), Pointer<Void> Function()>('CFTimeZoneCopyDefault')();
  final malloc = cf.lookupFunction<Pointer<Uint8> Function(IntPtr), Pointer<Uint8> Function(int)>('malloc');
  final free = cf.lookupFunction<Void Function(Pointer<Uint8>), void Function(Pointer<Uint8>)>('free');
  final mem = malloc(256);
  try {
    final name = cf.lookupFunction<Pointer<Void> Function(Pointer<Void>), Pointer<Void> Function(Pointer<Void>)>('CFTimeZoneGetName')(zone);
    const utf8Encoding = 0x08000100;
    final ok = cf.lookupFunction<Bool Function(Pointer<Void>, Pointer<Uint8>, IntPtr, Uint32), bool Function(Pointer<Void>, Pointer<Uint8>, int, int)>(
        'CFStringGetCString')(name, mem, 256, utf8Encoding);
    if (!ok) return null;
    final text = mem.asTypedList(256);
    return utf8.decode(text.sublist(0, text.indexOf(0)));
  } finally {
    free(mem);
    cf.lookupFunction<Void Function(Pointer<Void>), void Function(Pointer<Void>)>('CFRelease')(zone);
  }
}

String? env(String name) {
  try {
    return Platform.environment[name];
  } catch (_) {
    return null;
  }
}

/// `<version>+<build number>` from a Linux bundle's `data/flutter_assets/version.json`.
String? bundleVersion() {
  try {
    if (!Platform.isLinux) return null;
    final file = File('${File(Platform.resolvedExecutable).parent.path}/data/flutter_assets/version.json');
    if (!file.existsSync()) return null;
    final v = jsonDecode(file.readAsStringSync()) as Map;
    final name = '${v['version'] ?? ''}', build = '${v['build_number'] ?? ''}';
    return name.isEmpty ? null : (build.isEmpty ? name : '$name+$build');
  } catch (_) {
    return null;
  }
}

/// gzip; a body over 16 KiB is compressed on a background isolate so it never costs a frame (spec section 27).
Future<List<int>?> compress(String body) {
  List<int> zip() => gzip.encode(utf8.encode(body));
  if (body.length <= 16384) return Future.value(zip());
  return Isolate.run(zip).then<List<int>?>((v) => v, onError: (Object _) => zip());
}

/// A request that timed out or whose connection was reset once it was made: ECONNRESET or EPIPE, or dart:io's own
/// word for a peer that closed mid-answer. A refused connection or a failed lookup is no server at all.
bool cutShort(Object e) =>
    e is TimeoutException ||
    (e is SocketException && const {32, 54, 104, 10053, 10054}.contains(e.osError?.errorCode)) ||
    (e is HttpException && e.message.startsWith('Connection closed'));

/// `dart:io`'s client: no redirects, and one deadline for the whole request, the response body included. A request
/// on a kept-alive connection that ends before any answer is sent again at once on a new one, once: an idle
/// socket is closed by a NAT or a frozen server without a word (spec section 15.2).
({TasalioTransport send, void Function() close}) transport(int timeoutMs) {
  final deadline = Duration(milliseconds: timeoutMs);
  final http = HttpClient()..connectionTimeout = deadline;
  final used = <int>{};
  Future<TasalioReply> send(String method, Uri url, Map<String, String> headers, List<int> body) async {
    HttpClientRequest? req;
    StreamSubscription<List<int>>? reading;
    final late = Completer<Never>();
    final timer = Timer(deadline, () {
      final e = TimeoutException('ingest did not answer within ${timeoutMs}ms');
      req?.abort(e);
      reading?.cancel();
      late.completeError(e);
    });
    late.future.ignore();
    try {
      for (var again = false;; again = true) {
        var reused = false, answered = false;
        try {
          final r = req = await http.openUrl(method, url);
          r
            ..followRedirects = false
            ..contentLength = body.length;
          headers.forEach(r.headers.set);
          final port = r.connectionInfo?.localPort;
          reused = port != null && !used.add(port);
          if (used.length > 64) used.clear();
          r.add(body);
          final res = await r.close();
          answered = true;
          // Ingest answers in a few hundred bytes; a page from something else is read no further than this.
          final text = BytesBuilder(copy: false);
          final done = Completer<void>();
          reading = res.listen((chunk) {
            if (text.length < 65536) text.add(chunk);
          }, onError: done.completeError, onDone: done.complete, cancelOnError: true);
          await Future.any([done.future, late.future]);
          final out = <String, String>{};
          res.headers.forEach((name, values) => out[name] = values.join(', '));
          return (status: res.statusCode, headers: out, body: utf8.decode(text.takeBytes(), allowMalformed: true));
        } on TimeoutException {
          rethrow;
        } catch (_) {
          if (again || !reused || answered || late.isCompleted) rethrow;
        }
      }
    } finally {
      timer.cancel();
    }
  }

  return (send: send, close: () => http.close(force: true));
}

/// Android backs up `files/` and restores it onto another phone, which would then share this one's device id and
/// send its queue again. `no_backup/` beside it is never backed up: what an earlier version kept in `files/` moves.
Future<String> unbacked(String dir, {bool android = false}) async {
  final files = Directory(dir);
  if (!android || files.uri.pathSegments.where((p) => p.isNotEmpty).lastOrNull != 'files') return dir;
  final home = '${files.parent.path}/no_backup';
  await Directory(home).create(recursive: true);
  for (final name in ['tasalio.json', 'tasalio_queue']) {
    final type = await FileSystemEntity.type('$dir/$name');
    if (type == FileSystemEntityType.notFound || await FileSystemEntity.type('$home/$name') != FileSystemEntityType.notFound) continue;
    await (type == FileSystemEntityType.directory ? Directory('$dir/$name') : File('$dir/$name')).rename('$home/$name');
  }
  return home;
}

/// Keeps a file or a folder out of iCloud and device backups, so a restore never clones a device id or a queue.
void _excludeFromBackup(String path) {
  if (!Platform.isIOS && !Platform.isMacOS) return;
  try {
    final cf = DynamicLibrary.process();
    final malloc = cf.lookupFunction<Pointer<Uint8> Function(IntPtr), Pointer<Uint8> Function(int)>('malloc');
    final free = cf.lookupFunction<Void Function(Pointer<Uint8>), void Function(Pointer<Uint8>)>('free');
    final name = utf8.encode(path);
    final mem = malloc(name.length + 1);
    try {
      mem.asTypedList(name.length).setAll(0, name);
      final url = cf.lookupFunction<Pointer<Void> Function(Pointer<Void>, Pointer<Uint8>, IntPtr, Bool), Pointer<Void> Function(Pointer<Void>, Pointer<Uint8>, int, bool)>(
          'CFURLCreateFromFileSystemRepresentation')(nullptr, mem, name.length, FileSystemEntity.isDirectorySync(path));
      if (url == nullptr) return;
      cf.lookupFunction<Bool Function(Pointer<Void>, Pointer<Void>, Pointer<Void>, Pointer<Void>), bool Function(Pointer<Void>, Pointer<Void>, Pointer<Void>, Pointer<Void>)>(
          'CFURLSetResourcePropertyForKey')(url, cf.lookup<Pointer<Void>>('kCFURLIsExcludedFromBackupKey').value, cf.lookup<Pointer<Void>>('kCFBooleanTrue').value, nullptr);
      cf.lookupFunction<Void Function(Pointer<Void>), void Function(Pointer<Void>)>('CFRelease')(url);
    } finally {
      free(mem);
    }
  } catch (_) {
    // the files are still the app's own; only the backup exclusion is missing
  }
}

/// Reports the uncaught errors of an isolate the app spawned until it exits or the returned function is called.
void Function() watchErrors(Object isolate, void Function(Object error, StackTrace stack) report, void Function() ended) {
  final target = isolate as Isolate;
  late final RawReceivePort errors, exit;
  void stop() {
    ended();
    try {
      target.removeErrorListener(errors.sendPort);
    } catch (_) {
      // the isolate has already ended
    }
    errors.close();
    exit.close();
  }

  errors = RawReceivePort((Object? message) {
    if (message is! List || message.length != 2) return;
    report(IsolateError(str(message[0])), StackTrace.fromString(str(message[1] ?? '')));
  });
  exit = RawReceivePort((_) => stop());
  target.addErrorListener(errors.sendPort);
  target.addOnExitListener(exit.sendPort);
  return stop;
}

/// Identity in `tasalio.json` and each unsent record in a file of its own under `tasalio_queue/`, so queueing
/// writes one small file and leaves the rest alone. A record's file carries the tag of the key and host it was
/// made for, and is only read back for them. One engine or process owns the folder at a time; another reads the
/// identity once and keeps its own records in memory, until it [claim]s the folder.
class Store {
  Store._(this._dir, this._tag, this._log, this._lost);
  final String _dir;
  final String _tag;
  final Log _log;
  final void Function()? _lost;
  final kv = <String, String>{};
  final queue = <(String, String, String)>[];
  var writable = false;

  /// The identity file was there and could not be parsed: it starts afresh, and this is not a first launch.
  var lost = false;
  late final _name = 'tasalio:$_dir';
  late final _isolateName = 'tasalio:$_dir#isolate';
  RawReceivePort? _port;
  RandomAccessFile? _lock;
  var _chain = Future<void>.value();
  var _seq = 0;

  /// Records not yet on disk and files not yet deleted, written in one pass: a record evicted before
  /// its pass costs nothing.
  final _writes = <String, String>{};
  final _deletes = <String>[];
  String? _writing;
  var _busy = false;

  /// Null when the storage is there and cannot be read, as before a phone's first unlock: that is not an empty
  /// storage, and nothing may be made up or written in its place. [onLost] runs when another engine claims the
  /// folder, while this one can still write.
  static Future<Store?> open(Future<String> Function() where, String tag, Log log,
      {void Function()? onLost, void Function(Map<String, String> kv)? onChange}) async {
    final store = Store._(await unbacked(await where().timeout(const Duration(seconds: 5)), android: Platform.isAndroid), tag, log, onLost);
    if (!await store._readKv()) return null;
    store.writable = await store._own();
    if (store.writable) await store._readQueue();
    return store;
  }

  /// Takes the folder when no live engine of this process has it and no other process holds its lock.
  Future<bool> _own() async {
    final port = _port ??= RawReceivePort((Object? m) => m is SendPort ? _handoff(m) : null);
    if (!IsolateNameServer.registerPortWithName(port.sendPort, _name)) {
      if (await _alive()) {
        _release();
        return false;
      }
      IsolateNameServer.removePortNameMapping(_name);
      if (!IsolateNameServer.registerPortWithName(port.sendPort, _name)) {
        _release();
        return false;
      }
    }
    IsolateNameServer.removePortNameMapping(_isolateName);
    IsolateNameServer.registerPortWithName(Isolate.current.controlPort, _isolateName);
    try {
      final lock = _lock = await File('$_dir/tasalio.lock').open(mode: FileMode.append);
      await lock.lock(FileLock.exclusive);
      return true;
    } catch (e) {
      _log.debug('another app process holds the storage, so this one keeps its records in memory: $e');
      _release();
      return false;
    }
  }

  /// The owner's isolate answers an immediate ping however busy its event loop is; only one that ended is silent.
  Future<bool> _alive() async {
    final control = IsolateNameServer.lookupPortByName(_isolateName);
    if (control == null) return true;
    final answered = Completer<bool>();
    final reply = RawReceivePort((_) => answered.isCompleted ? null : answered.complete(true));
    Isolate(control).ping(reply.sendPort, priority: Isolate.immediate);
    final alive = await answered.future.timeout(const Duration(milliseconds: 300), onTimeout: () => false);
    reply.close();
    return alive;
  }

  void _release() {
    final port = _port;
    if (port != null && IsolateNameServer.lookupPortByName(_name) == port.sendPort) {
      IsolateNameServer.removePortNameMapping(_name);
      IsolateNameServer.removePortNameMapping(_isolateName);
    }
    port?.close();
    _port = null;
    _lock?.closeSync();
    _lock = null;
  }

  /// Another engine claims the folder: what this one owes is written, then it lets go and answers.
  void _handoff(SendPort to) {
    if (writable) {
      _lost?.call();
      writable = false;
      _pass();
    }
    _chain.whenComplete(() {
      _release();
      to.send(true);
    });
  }

  /// Takes the folder from the engine that has it, once that one has written what it owes, and reads the identity
  /// and the queue again as it left them. An owner that is alive and does not let go keeps it.
  Future<bool> claim() async {
    if (writable) return true;
    final owner = IsolateNameServer.lookupPortByName(_name);
    if (owner != null) {
      final done = Completer<void>();
      final reply = RawReceivePort((_) => done.isCompleted ? null : done.complete());
      owner.send(reply.sendPort);
      await done.future.timeout(const Duration(seconds: 5), onTimeout: () {});
      reply.close();
    }
    if (!await _own()) return false;
    if (!await _readKv()) {
      _release();
      return false;
    }
    await _readQueue();
    return writable = true;
  }

  Future<bool> _readKv() async {
    kv.clear();
    lost = false;
    final file = File('$_dir/tasalio.json');
    try {
      await Directory('$_dir/tasalio_queue').create(recursive: true);
      try {
        kv.addAll((jsonDecode(await file.readAsString()) as Map).map((k, v) => MapEntry('$k', '$v')));
      } on PathNotFoundException {
        // the first launch
      } on FormatException {
        lost = true;
      } on TypeError {
        lost = true;
      }
    } on FileSystemException catch (e) {
      _log.debug('storage cannot be read now: $e');
      return false;
    }
    return true;
  }

  Future<void> _readQueue() async {
    queue.clear();
    _excludeFromBackup('$_dir/tasalio_queue');
    final old = DateTime.now().subtract(maxAge).millisecondsSinceEpoch;
    try {
      final names = [await for (final f in Directory('$_dir/tasalio_queue').list()) if (f is File) f.uri.pathSegments.last]..sort();
      for (final n in names) {
        final parts = n.split('.');
        final path = '$_dir/tasalio_queue/$n';
        try {
          // A file of another key or host waits for its own client, for as long as the server would take it.
          if (parts.length == 3 && parts[1] != _tag) {
            if ((int.tryParse(n.split('-').first) ?? 0) < old) await File(path).delete();
          } else {
            queue.add((n, parts.last, await File(path).readAsString()));
          }
        } catch (e) {
          _log.debug('a stored record could not be read and is left out: $e');
        }
      }
    } catch (e) {
      _log.debug('the stored queue could not be listed: $e');
    }
  }

  void _run(Future<void> Function() op) => _chain = _chain.then((_) => op()).catchError((Object e) => _log.debug('storage could not be written: $e'));

  /// One engine writes, so the whole identity goes as it is.
  void saveKv(Map<String, String> kv, Set<String> changed) {
    if (!writable) return;
    final text = kv.isEmpty ? null : jsonEncode(kv);
    _run(() async {
      final file = File('$_dir/tasalio.json');
      if (text == null) return file.exists().then((e) => e ? file.delete().then((_) {}) : null);
      await File('${file.path}.tmp').writeAsString(text);
      _excludeFromBackup('${file.path}.tmp');
      await File('${file.path}.tmp').rename(file.path);
    });
  }

  /// Stores one record and returns its id, or null when this launch does not write. With [now] it is on disk
  /// before this returns, for an error the process may not outlive; a record over 64 KiB still waits its turn.
  String? add(String c, String s, {bool now = false}) {
    if (!writable) return null;
    final id = '${nowMs().toString().padLeft(15, '0')}-${(_seq++).toString().padLeft(6, '0')}.$_tag.$c';
    if (now && bytes(s) <= 65536) {
      try {
        File('$_dir/tasalio_queue/$id').writeAsStringSync(s);
        return id;
      } catch (_) {
        // the pass below tries again
      }
    }
    _writes[id] = s;
    _pass();
    return id;
  }

  void remove(Iterable<String> ids) {
    if (!writable) return;
    for (final id in ids) {
      if (_writes.remove(id) == null || id == _writing) _deletes.add(id);
    }
    _pass();
  }

  void _pass() {
    if (_busy) return;
    _busy = true;
    _run(() async {
      try {
        while (_writes.isNotEmpty || _deletes.isNotEmpty) {
          if (_writes.isNotEmpty) {
            final MapEntry(:key, :value) = _writes.entries.first;
            _writes.remove(_writing = key);
            await File('$_dir/tasalio_queue/$key').writeAsString(value);
          } else {
            await File('$_dir/tasalio_queue/${_deletes.removeLast()}').delete().then((_) {}, onError: (Object _) {});
          }
        }
      } finally {
        _writing = null;
        _busy = false;
      }
    });
  }

  /// Deletes this key's and host's stored records; another project's are not this client's to delete.
  void clear() {
    if (!writable) return;
    _writes.clear();
    _deletes.clear();
    _run(() async {
      await for (final f in Directory('$_dir/tasalio_queue').list()) {
        final parts = f.uri.pathSegments.last.split('.');
        if (parts.length != 3 || parts[1] == _tag) await f.delete();
      }
    });
  }

  Future<void> settle() => _chain;

  Future<void> close() => _chain.whenComplete(_release);
}

/// Adds `traceparent` and `baggage` to `dart:io` requests for `tracePropagationTargets`, `package:http`'s
/// `http.get` included, by the rules `TasalioHttpClient` follows. It wraps the overrides in place when it is made.
class TasalioHttpOverrides extends HttpOverrides {
  TasalioHttpOverrides() : _inner = HttpOverrides.current;

  final HttpOverrides? _inner;

  /// Installs it as `HttpOverrides.global`, over the overrides already there. Does nothing on the web.
  static void install() => HttpOverrides.global = TasalioHttpOverrides();

  @override
  HttpClient createHttpClient(SecurityContext? context) =>
      _TracedClient(_inner?.createHttpClient(context) ?? super.createHttpClient(context));

  @override
  String findProxyFromEnvironment(Uri url, Map<String, String>? environment) =>
      _inner?.findProxyFromEnvironment(url, environment) ?? super.findProxyFromEnvironment(url, environment);
}

class _TracedClient implements HttpClient {
  _TracedClient(this._c);

  final HttpClient _c;

  Future<HttpClientRequest> _traced(Future<HttpClientRequest> r) => r.then(_TracedRequest.new);

  @override
  Future<HttpClientRequest> open(String method, String host, int port, String path) => _traced(_c.open(method, host, port, path));
  @override
  Future<HttpClientRequest> openUrl(String method, Uri url) => _traced(_c.openUrl(method, url));
  @override
  Future<HttpClientRequest> get(String host, int port, String path) => _traced(_c.get(host, port, path));
  @override
  Future<HttpClientRequest> getUrl(Uri url) => _traced(_c.getUrl(url));
  @override
  Future<HttpClientRequest> post(String host, int port, String path) => _traced(_c.post(host, port, path));
  @override
  Future<HttpClientRequest> postUrl(Uri url) => _traced(_c.postUrl(url));
  @override
  Future<HttpClientRequest> put(String host, int port, String path) => _traced(_c.put(host, port, path));
  @override
  Future<HttpClientRequest> putUrl(Uri url) => _traced(_c.putUrl(url));
  @override
  Future<HttpClientRequest> delete(String host, int port, String path) => _traced(_c.delete(host, port, path));
  @override
  Future<HttpClientRequest> deleteUrl(Uri url) => _traced(_c.deleteUrl(url));
  @override
  Future<HttpClientRequest> patch(String host, int port, String path) => _traced(_c.patch(host, port, path));
  @override
  Future<HttpClientRequest> patchUrl(Uri url) => _traced(_c.patchUrl(url));
  @override
  Future<HttpClientRequest> head(String host, int port, String path) => _traced(_c.head(host, port, path));
  @override
  Future<HttpClientRequest> headUrl(Uri url) => _traced(_c.headUrl(url));

  @override
  Duration get idleTimeout => _c.idleTimeout;
  @override
  set idleTimeout(Duration v) => _c.idleTimeout = v;
  @override
  Duration? get connectionTimeout => _c.connectionTimeout;
  @override
  set connectionTimeout(Duration? v) => _c.connectionTimeout = v;
  @override
  int? get maxConnectionsPerHost => _c.maxConnectionsPerHost;
  @override
  set maxConnectionsPerHost(int? v) => _c.maxConnectionsPerHost = v;
  @override
  bool get autoUncompress => _c.autoUncompress;
  @override
  set autoUncompress(bool v) => _c.autoUncompress = v;
  @override
  String? get userAgent => _c.userAgent;
  @override
  set userAgent(String? v) => _c.userAgent = v;
  @override
  set authenticate(Future<bool> Function(Uri url, String scheme, String? realm)? f) => _c.authenticate = f;
  @override
  set authenticateProxy(Future<bool> Function(String host, int port, String scheme, String? realm)? f) => _c.authenticateProxy = f;
  @override
  set connectionFactory(Future<ConnectionTask<Socket>> Function(Uri url, String? proxyHost, int? proxyPort)? f) => _c.connectionFactory = f;
  @override
  set findProxy(String Function(Uri url)? f) => _c.findProxy = f;
  @override
  set badCertificateCallback(bool Function(X509Certificate cert, String host, int port)? callback) => _c.badCertificateCallback = callback;
  @override
  set keyLog(Function(String line)? callback) => _c.keyLog = callback;
  @override
  void addCredentials(Uri url, String realm, HttpClientCredentials credentials) => _c.addCredentials(url, realm, credentials);
  @override
  void addProxyCredentials(String host, int port, String realm, HttpClientCredentials credentials) =>
      _c.addProxyCredentials(host, port, realm, credentials);
  @override
  void close({bool force = false}) => _c.close(force: force);
}

/// Adds the headers just before they are sent, so the ones the app set itself count, as they do for the other clients.
class _TracedRequest implements HttpClientRequest {
  _TracedRequest(this._r);

  final HttpClientRequest _r;
  var _sent = false;

  HttpClientRequest get _ready {
    if (!_sent) {
      _sent = true;
      final h = _r.headers;
      Tasalio.traceHeaders(_r.uri, h['baggage']?.join(','), h['traceparent']?.first).forEach(h.set);
    }
    return _r;
  }

  @override
  void add(List<int> data) => _ready.add(data);
  @override
  void addError(Object error, [StackTrace? stackTrace]) => _r.addError(error, stackTrace);
  @override
  Future<void> addStream(Stream<List<int>> stream) => _ready.addStream(stream);
  @override
  Future<void> flush() => _ready.flush();
  @override
  void write(Object? object) => _ready.write(object);
  @override
  void writeAll(Iterable<dynamic> objects, [String separator = '']) => _ready.writeAll(objects, separator);
  @override
  void writeln([Object? object = '']) => _ready.writeln(object);
  @override
  void writeCharCode(int charCode) => _ready.writeCharCode(charCode);
  @override
  Future<HttpClientResponse> close() => _ready.close();
  @override
  void abort([Object? exception, StackTrace? stackTrace]) => _r.abort(exception, stackTrace);

  @override
  Future<HttpClientResponse> get done => _r.done;
  @override
  HttpConnectionInfo? get connectionInfo => _r.connectionInfo;
  @override
  List<Cookie> get cookies => _r.cookies;
  @override
  HttpHeaders get headers => _r.headers;
  @override
  String get method => _r.method;
  @override
  Uri get uri => _r.uri;
  @override
  Encoding get encoding => _r.encoding;
  @override
  set encoding(Encoding v) => _r.encoding = v;
  @override
  bool get bufferOutput => _r.bufferOutput;
  @override
  set bufferOutput(bool v) => _r.bufferOutput = v;
  @override
  int get contentLength => _r.contentLength;
  @override
  set contentLength(int v) => _r.contentLength = v;
  @override
  bool get followRedirects => _r.followRedirects;
  @override
  set followRedirects(bool v) => _r.followRedirects = v;
  @override
  int get maxRedirects => _r.maxRedirects;
  @override
  set maxRedirects(int v) => _r.maxRedirects = v;
  @override
  bool get persistentConnection => _r.persistentConnection;
  @override
  set persistentConnection(bool v) => _r.persistentConnection = v;
}
