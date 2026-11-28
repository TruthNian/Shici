import 'dart:ffi';
import 'dart:io';

typedef _AllocC = Pointer<Void> Function(Uint32, UintPtr);
typedef _AllocD = Pointer<Void> Function(int, int);
typedef _FreeC = Pointer<Void> Function(Pointer<Void>);
typedef _FreeD = Pointer<Void> Function(Pointer<Void>);
// Signature verified against the installed Windows SDK icu.h, line 29552.
typedef _ZoneC = Int32 Function(
  Pointer<Uint16>,
  Int32,
  Pointer<Char>,
  Pointer<Uint16>,
  Int32,
  Pointer<Int32>,
);
typedef _ZoneD = int Function(
  Pointer<Uint16>,
  int,
  Pointer<Char>,
  Pointer<Uint16>,
  int,
  Pointer<Int32>,
);

class DeviceTimeZoneResult {
  const DeviceTimeZoneResult({this.iana, this.systemId, this.warning});
  final String? iana, systemId, warning;
  String get initialZone => iana ?? 'UTC';
}

class DeviceTimeZone {
  static DeviceTimeZoneResult fromWindowsId(String id) {
    final name = id.trim().replaceFirst(RegExp(r'_dstoff$'), '');
    String? iana;
    if (Platform.isWindows) {
      // Reuse the OS ICU/CLDR mapping, never a guessed offset or fixed region.
      final allocated = <Pointer<Void>>[];
      _FreeD? free;
      try {
        final kernel = DynamicLibrary.open('kernel32.dll');
        final alloc = kernel.lookupFunction<_AllocC, _AllocD>('LocalAlloc');
        free = kernel.lookupFunction<_FreeC, _FreeD>('LocalFree');
        Pointer<T> memory<T extends NativeType>(int bytes) {
          final pointer = alloc(0, bytes);
          if (pointer.address == 0) throw StateError('allocation failed');
          allocated.add(pointer);
          return pointer.cast<T>();
        }

        final input = memory<Uint16>((name.codeUnits.length + 1) * 2);
        input.asTypedList(name.codeUnits.length + 1).setAll(0, [
          ...name.codeUnits,
          0,
        ]);
        final output = memory<Uint16>(512);
        final status = memory<Int32>(4)..value = 0;
        final convert = DynamicLibrary.open('icu.dll')
            .lookupFunction<_ZoneC, _ZoneD>('ucal_getTimeZoneIDForWindowsID');
        final length = convert(
          input,
          name.codeUnits.length,
          nullptr,
          output,
          256,
          status,
        );
        if (status.value <= 0 && length > 0 && length < 256) {
          iana = String.fromCharCodes(output.asTypedList(length));
        }
      } catch (_) {
        // Preserve a visible fallback if an older OS omits the mapping API.
      } finally {
        for (final pointer in allocated) {
          free?.call(pointer);
        }
      }
    }
    return DeviceTimeZoneResult(
      iana: iana,
      systemId: name,
      warning: iana == null
          ? '未识别本机 Windows 时区，请在设置中选择学习时区；暂用 UTC。'
          : id.trim().endsWith('_dstoff')
          ? '系统已禁用夏令时，请确认共享学习时区的夏令时规则。'
          : null,
    );
  }

  static Future<DeviceTimeZoneResult> readWindows() async {
    if (!Platform.isWindows) {
      return const DeviceTimeZoneResult(warning: '无法读取设备时区，请在设置中选择；暂用 UTC。');
    }
    try {
      final systemRoot = Platform.environment['SystemRoot'];
      if (systemRoot == null || systemRoot.isEmpty) {
        throw const FormatException();
      }
      final result = await Process.run('$systemRoot/System32/tzutil.exe', [
        '/g',
      ]).timeout(const Duration(seconds: 3));
      if (result.exitCode != 0) throw const FormatException();
      return fromWindowsId(result.stdout.toString());
    } catch (_) {
      return const DeviceTimeZoneResult(
        warning: '读取本机时区失败，请在设置中选择学习时区；暂用 UTC。',
      );
    }
  }
}
