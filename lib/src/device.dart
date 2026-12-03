import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:ui';

import 'package:package_info_plus/package_info_plus.dart';

import 'data.dart';

const _os = {'android': 'Android', 'ios': 'iOS', 'macos': 'macOS', 'linux': 'Linux', 'windows': 'Windows', 'fuchsia': 'Fuchsia'};

/// The device from dart:io, the engine and libc, and the app's build from its package info.
/// Each part that cannot be read is left out.
Future<Props> about() async {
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
  try {
    final p = await PackageInfo.fromPlatform().timeout(const Duration(seconds: 5));
    if (p.version.isNotEmpty) {
      out[r'$app_version'] = p.version;
      if (p.buildNumber.isNotEmpty) out[r'$app_build'] = p.buildNumber;
    }
  } catch (_) {
    // no package info: the release comes from options or TASALIO_RELEASE alone
  }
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
