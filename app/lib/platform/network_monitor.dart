import 'dart:async';
import 'dart:ffi';
import 'dart:io';

typedef _ConnectedNative = Int32 Function(Pointer<Uint32>, Uint32);
typedef _ConnectedDart = int Function(Pointer<Uint32>, int);
typedef _AllocNative = Pointer<Void> Function(Uint32, UintPtr);
typedef _AllocDart = Pointer<Void> Function(int, int);
typedef _FreeNative = Pointer<Void> Function(Pointer<Void>);
typedef _FreeDart = Pointer<Void> Function(Pointer<Void>);

/// Windows has no Android EventChannel. Observe OS connectivity plus adapter
/// changes while foregrounded; this sends no probe traffic or learning data.
class ForegroundNetworkMonitor {
  ForegroundNetworkMonitor({
    required this.onRestored,
    this.interval = const Duration(seconds: 2),
    Future<String> Function()? snapshotReader,
  }) : // Public injection name supports isolated network-transition tests.
       // ignore: prefer_initializing_formals
       _snapshotReader = snapshotReader;
  final void Function() onRestored;
  final Duration interval;
  final Future<String> Function()? _snapshotReader;
  Timer? _timer;
  String? _previous;
  bool _checking = false, _disposed = false;
  int _epoch = 0;
  Pointer<Uint32>? _flags;
  _ConnectedDart? _connected;
  _FreeDart? _free;

  void setForeground(bool value) {
    _epoch++;
    _timer?.cancel();
    _timer = null;
    if (!value || _disposed) return;
    unawaited(_sample(notify: false));
    _timer = Timer.periodic(interval, (_) => unawaited(_sample()));
  }

  Future<String> _snapshot() async {
    final reader = _snapshotReader;
    if (reader != null) return reader();
    bool? online;
    if (Platform.isWindows) {
      try {
        if (_connected == null) {
          final kernel = DynamicLibrary.open('kernel32.dll');
          final allocate = kernel.lookupFunction<_AllocNative, _AllocDart>(
            'LocalAlloc',
          );
          _free = kernel.lookupFunction<_FreeNative, _FreeDart>('LocalFree');
          _flags = allocate(0, sizeOf<Uint32>()).cast<Uint32>();
          if (_flags!.address == 0) throw StateError('allocation failed');
          _connected = DynamicLibrary.open('wininet.dll')
              .lookupFunction<_ConnectedNative, _ConnectedDart>(
                'InternetGetConnectedState',
              );
        }
        online = _connected!(_flags!, 0) != 0;
      } catch (_) {
        // Adapter observation remains useful if this optional OS API is absent.
      }
    }
    final interfaces = await NetworkInterface.list(includeLoopback: false);
    final addresses = [
      for (final interface in interfaces)
        for (final address in interface.addresses)
          '${interface.name}:${address.address}',
    ]..sort();
    online ??= addresses.isNotEmpty;
    return online ? 'online:${addresses.join('|')}' : 'offline';
  }

  Future<void> _sample({bool notify = true}) async {
    if (_checking || _disposed) return;
    _checking = true;
    final epoch = _epoch;
    try {
      final value = await _snapshot();
      if (_disposed || epoch != _epoch) return;
      final changed = _previous != null && _previous != value;
      _previous = value;
      if (notify && changed && value.startsWith('online:')) onRestored();
    } catch (_) {
      // The regular sync poll still retries, and learning remains local.
    } finally {
      _checking = false;
    }
  }

  void dispose() {
    _disposed = true;
    _epoch++;
    _timer?.cancel();
    final pointer = _flags;
    if (pointer != null && pointer.address != 0) {
      _free?.call(pointer.cast<Void>());
    }
    _flags = null;
  }
}
