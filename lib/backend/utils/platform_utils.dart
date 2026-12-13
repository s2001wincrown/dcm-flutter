import 'dart:ffi';
import 'dart:io';
import 'package:ffi/ffi.dart';
import 'package:flutter/foundation.dart';
import 'package:system_info3/system_info3.dart';

/// MEMORYSTATUSEX (winbase.h)
final class _MemoryStatusEx extends Struct {
  @Uint32()
  external int dwLength;
  @Uint32()
  external int dwMemoryLoad;
  @Uint64()
  external int ullTotalPhys;
  @Uint64()
  external int ullAvailPhys;
  @Uint64()
  external int ullTotalPageFile;
  @Uint64()
  external int ullAvailPageFile;
  @Uint64()
  external int ullTotalVirtual;
  @Uint64()
  external int ullAvailVirtual;
  @Uint64()
  external int ullAvailExtendedVirtual;
}

class PlatformUtils {
  static bool _isWeb() {
    return kIsWeb == true;
  }

  static bool _isAndroid() {
    return _isWeb() ? false : Platform.isAndroid;
  }

  static bool _isIOS() {
    return _isWeb() ? false : Platform.isIOS;
  }

  static bool _isMacOS() {
    return _isWeb() ? false : Platform.isMacOS;
  }

  static bool _isWindows() {
    return _isWeb() ? false : Platform.isWindows;
  }

  static bool _isFuchsia() {
    return _isWeb() ? false : Platform.isFuchsia;
  }

  static bool _isLinux() {
    return _isWeb() ? false : Platform.isLinux;
  }

  static bool _isDesktop() {
    return Platform.isLinux || Platform.isWindows || Platform.isMacOS;
  }

  static bool get isWeb => _isWeb();

  static bool get isAndroid => _isAndroid();

  static bool get isIOS => _isIOS();

  static bool get isMacOS => _isMacOS();

  static bool get isWindows => _isWindows();

  static bool get isFuchsia => _isFuchsia();

  static bool get isLinux => _isLinux();

  static bool get isDesktop => _isDesktop();

  String getMemoryLog() {
    if (Platform.isAndroid) {
      return '';
    }
    if (Platform.isWindows) {
      return _windowsMemoryLog();
    }

    const int megaByte = 1024 * 1024;
    return '''Total physical memory: ${SysInfo.getTotalPhysicalMemory() ~/ megaByte} MB,
     Free physical memory: ${SysInfo.getFreePhysicalMemory() ~/ megaByte} MB,
     Available physical memory: ${SysInfo.getAvailablePhysicalMemory() ~/ megaByte} MB,
     Total virtual memory: ${SysInfo.getTotalVirtualMemory() ~/ megaByte} MB,
     Free virtual memory: ${SysInfo.getFreeVirtualMemory() ~/ megaByte} MB,
     Virtual memory size: ${SysInfo.getVirtualMemorySize() ~/ megaByte} MB''';
  }

  // system_info3 通过 wmic 查询内存，而 wmic 已从 Windows 11 24H2 起被移除，
  // 会向控制台输出 "'wmic' is not recognized" 且所有值返回 0。
  // 改用 kernel32 的 GlobalMemoryStatusEx（FFI 直调，不派生外部进程）。
  static String _windowsMemoryLog() {
    const int megaByte = 1024 * 1024;
    try {
      final memory = _globalMemoryStatusEx();
      return '''Total physical memory: ${memory.$1 ~/ megaByte} MB,
     Free physical memory: ${memory.$2 ~/ megaByte} MB,
     Available physical memory: ${memory.$2 ~/ megaByte} MB,
     Total virtual memory: ${memory.$3 ~/ megaByte} MB,
     Free virtual memory: ${memory.$4 ~/ megaByte} MB,
     Virtual memory size: ${memory.$5 ~/ megaByte} MB''';
    } catch (e) {
      return 'Physical memory info is unavailable: $e';
    }
  }

  /// 返回 (总物理内存, 可用物理内存, 总页面文件, 可用页面文件, 进程虚拟地址空间)。
  static (int, int, int, int, int) _globalMemoryStatusEx() {
    final globalMemoryStatusEx = DynamicLibrary.process()
        .lookup<NativeFunction<Int32 Function(Pointer<_MemoryStatusEx>)>>(
            'GlobalMemoryStatusEx')
        .asFunction<int Function(Pointer<_MemoryStatusEx>)>();

    final pointer = calloc<_MemoryStatusEx>();
    try {
      pointer.ref.dwLength = sizeOf<_MemoryStatusEx>();
      if (globalMemoryStatusEx(pointer) == 0) {
        throw StateError('GlobalMemoryStatusEx failed');
      }
      final ref = pointer.ref;
      return (
        ref.ullTotalPhys,
        ref.ullAvailPhys,
        ref.ullTotalPageFile,
        ref.ullAvailPageFile,
        ref.ullTotalVirtual,
      );
    } finally {
      calloc.free(pointer);
    }
  }
}
