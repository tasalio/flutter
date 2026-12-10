import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';
import 'dart:ui';

import 'data.dart';
import 'options.dart';

const _os = {'android': 'Android', 'ios': 'iOS', 'macos': 'macOS', 'linux': 'Linux', 'windows': 'Windows', 'fuchsia': 'Fuchsia'};

/// Records kept on disk (`maxQueueSize` caps the count): 5 MiB.
const maxQueueBytes = 5 << 20;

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
    final display = PlatformDispatcher.instance.implicitView!.display;
    final size = display.size / display.devicePixelRatio;
    out[r'$device'] = Platform.isAndroid || Platform.isIOS ? (size.shortestSide >= 600 ? 'tablet' : 'mobile') : 'desktop';
    out[r'$screen_width'] = size.width.round();
    out[r'$screen_height'] = size.height.round();
  });
  read(() => out[r'$locale'] = PlatformDispatcher.instance.locale.toLanguageTag());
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

/// gzip; a large body is compressed on a background isolate so it never costs a frame.
Future<List<int>?> compress(String body) {
  List<int> zip() => gzip.encode(utf8.encode(body));
  if (body.length < 65536) return Future.value(zip());
  return Isolate.run(zip).then<List<int>?>((v) => v, onError: (Object _) => zip());
}

/// `dart:io`'s client: no redirects, and a request still running at the deadline is aborted.
({TasalioTransport send, void Function() close}) transport(int timeoutMs) {
  final deadline = Duration(milliseconds: timeoutMs);
  final http = HttpClient()..connectionTimeout = deadline;
  Future<TasalioReply> send(String method, Uri url, Map<String, String> headers, List<int> body) async {
    HttpClientRequest? req;
    final timer = Timer(deadline, () => req?.abort(TimeoutException('ingest did not answer within ${timeoutMs}ms')));
    try {
      req = await http.openUrl(method, url);
      req
        ..followRedirects = false
        ..contentLength = body.length;
      headers.forEach(req.headers.set);
      req.add(body);
      final res = await req.close();
      final text = await res.transform(const Utf8Decoder(allowMalformed: true)).join();
      final out = <String, String>{};
      res.headers.forEach((name, values) => out[name] = values.join(', '));
      return (status: res.statusCode, headers: out, body: text);
    } finally {
      timer.cancel();
    }
  }

  return (send: send, close: () => http.close(force: true));
}

/// Identity in `tasalio.json` and each unsent record in a file of its own under `tasalio_queue/`, so queueing
/// writes one small file and leaves the rest alone. One engine or process owns the folder at a time; another
/// reads the identity once and keeps its own records in memory. Storage that cannot be read is never written.
class Store {
  Store._(this._dir, this.kv, this.queue, this.writable, this._log, this._release);
  final String _dir;
  final Map<String, String> kv;
  final List<(String, String, String)> queue;
  final bool writable;
  final Log _log;
  final void Function() _release;
  var _chain = Future<void>.value();
  var _seq = 0;

  /// Records not yet on disk and files not yet deleted, written in one pass: a record evicted before
  /// its pass costs nothing.
  final _writes = <String, String>{};
  final _deletes = <String>[];
  String? _writing;
  var _busy = false;

  static Future<Store> open(Future<String> Function() where, Log log) async {
    final dir = await where().timeout(const Duration(seconds: 5));
    final name = 'tasalio:$dir';
    final port = RawReceivePort((Object? m) {
      if (m is SendPort) m.send(true);
    });
    RandomAccessFile? lock;
    void release() {
      if (IsolateNameServer.lookupPortByName(name) == port.sendPort) IsolateNameServer.removePortNameMapping(name);
      port.close();
      lock?.closeSync();
    }

    var owner = IsolateNameServer.registerPortWithName(port.sendPort, name);
    if (!owner) {
      final alive = Completer<bool>();
      final reply = RawReceivePort((_) => alive.isCompleted ? null : alive.complete(true));
      IsolateNameServer.lookupPortByName(name)?.send(reply.sendPort);
      if (!await alive.future.timeout(const Duration(milliseconds: 300), onTimeout: () => false)) {
        IsolateNameServer.removePortNameMapping(name);
        owner = IsolateNameServer.registerPortWithName(port.sendPort, name);
      }
      reply.close();
    }
    var readable = true;
    final kv = <String, String>{};
    final queue = <(String, String, String)>[];
    try {
      await Directory('$dir/tasalio_queue').create(recursive: true);
      if (owner) {
        lock = await File('$dir/tasalio.lock').open(mode: FileMode.append);
        await lock.lock(FileLock.exclusive);
      }
    } catch (e) {
      log.debug('another app process holds the storage, so this one keeps its records in memory: $e');
      owner = false;
    }
    final file = File('$dir/tasalio.json');
    try {
      kv.addAll((jsonDecode(await file.readAsString()) as Map).map((k, v) => MapEntry('$k', '$v')));
    } on PathNotFoundException {
      // the first launch
    } on FileSystemException catch (e) {
      log.debug('storage could not be read, so nothing is written this launch: $e');
      readable = false;
    } catch (_) {
      // a damaged file starts afresh
    }
    if (owner && readable) {
      try {
        final names = [await for (final f in Directory('$dir/tasalio_queue').list()) if (f is File) f.uri.pathSegments.last]..sort();
        for (final n in names) {
          final c = n.substring(n.lastIndexOf('.') + 1);
          queue.add((n, c, await File('$dir/tasalio_queue/$n').readAsString()));
        }
      } catch (e) {
        log.debug('the stored queue could not be read: $e');
      }
    }
    if (!owner) release();
    return Store._(dir, kv, queue, owner && readable, log, owner ? release : () {});
  }

  void _run(Future<void> Function() op) => _chain = _chain.then((_) => op()).catchError((Object e) => _log.debug('storage could not be written: $e'));

  void saveKv(Map<String, String> kv) {
    if (!writable) return;
    final text = kv.isEmpty ? null : jsonEncode(kv);
    _run(() async {
      final file = File('$_dir/tasalio.json');
      if (text == null) return file.exists().then((e) => e ? file.delete().then((_) {}) : null);
      await File('${file.path}.tmp').writeAsString(text);
      await File('${file.path}.tmp').rename(file.path);
    });
  }

  /// Writes one record now; returns its id, or null when this launch does not write.
  String? add(String c, String s) {
    if (!writable) return null;
    final id = '${nowMs().toString().padLeft(15, '0')}-${(_seq++).toString().padLeft(6, '0')}.$c';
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

  void clear() {
    if (!writable) return;
    _writes.clear();
    _deletes.clear();
    _run(() async {
      await for (final f in Directory('$_dir/tasalio_queue').list()) {
        await f.delete();
      }
    });
  }

  Future<void> settle() => _chain;

  Future<void> close() => _chain.whenComplete(_release);
}
