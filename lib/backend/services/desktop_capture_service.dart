import 'dart:async';

import 'package:dcm/backend/app.dart';
import 'package:dcm/backend/models/app_global.dart';
import 'package:dcm/backend/services/mjpeg_preview_server.dart';
import 'package:dcm/backend/utils/log_utils.dart';
import 'package:dcm/backend/utils/platform_utils.dart';
import 'package:flutter/services.dart';

/// 一路桌面采集的配置。
class DesktopCaptureTask {
  const DesktopCaptureTask({
    required this.index,
    required this.displayId,
    required this.allDisplays,
    required this.rect,
    required this.rtmpUrl,
    required this.bitrate,
    required this.fps,
    required this.gop,
    required this.width,
    required this.height,
  });

  /// 采集序号（0 开始），与预览路径 `/<index + 1>` 对应。
  final int index;

  /// 目标 displayId；[allDisplays] 为 true 时该值仅用于 URL 占位。
  final int displayId;

  /// 是否采集所有桌面（monitor = -1）。
  final bool allDisplays;

  /// 预定义的采集区域；null 表示整个显示器。
  final Rect? rect;

  /// RTMP 推送地址（已替换占位符）。
  final String rtmpUrl;

  final int bitrate;
  final int fps;
  final int gop;
  final int width;
  final int height;

  Map<String, Object?> toMap() => {
        'index': index,
        'displayId': displayId,
        'allDisplays': allDisplays,
        'rect': rect == null
            ? null
            : [rect!.left, rect!.top, rect!.width, rect!.height],
        'rtmpUrl': rtmpUrl,
        'encoder': 'x264',
        'bitrate': bitrate,
        'fps': fps,
        'gop': gop,
        'width': width,
        'height': height,
      };

  @override
  String toString() => 'DesktopCaptureTask(index: $index, '
      'displayId: $displayId, all: $allDisplays, rect: $rect, '
      'url: $rtmpUrl, ${width}x$height@$fps, ${bitrate}kbps, gop: $gop)';
}

/// 原生上报的显示器信息。
class CaptureDisplay {
  const CaptureDisplay({
    required this.displayId,
    required this.name,
    required this.bounds,
  });

  final int displayId;
  final String name;
  final Rect bounds;

  factory CaptureDisplay.fromMap(Map<Object?, Object?> map) {
    final left = (map['left'] as num?)?.toDouble() ?? 0;
    final top = (map['top'] as num?)?.toDouble() ?? 0;
    final width = (map['width'] as num?)?.toDouble() ?? 0;
    final height = (map['height'] as num?)?.toDouble() ?? 0;
    return CaptureDisplay(
      displayId: (map['displayId'] as num?)?.toInt() ?? 0,
      name: map['name'] as String? ?? '',
      bounds: Rect.fromLTWH(left, top, width, height),
    );
  }
}

/// 桌面采集 + RTMP 推流 + MJPEG 预览的统一入口。
///
/// 采集、编码（H.264）、FLV 封装与 RTMP 推送由 Windows/Android 原生实现，
/// Dart 层只负责解析 dcm.dat 配置、下发采集任务，并把原生送回的 JPEG 帧
/// 交给 [MjpegPreviewServer] 提供 HTTP 预览。
class DesktopCaptureService {
  DesktopCaptureService._();

  static final DesktopCaptureService instance = DesktopCaptureService._();

  static const MethodChannel _channel = MethodChannel('dcm/desktop_capture');
  static const EventChannel _previewChannel =
      EventChannel('dcm/desktop_capture/preview');
  static const EventChannel _statusChannel =
      EventChannel('dcm/desktop_capture/status');

  static const int _initialRestartDelaySeconds = 3;
  static const int _maxRestartDelaySeconds = 48;

  final MjpegPreviewServer previewServer = MjpegPreviewServer();

  StreamSubscription<dynamic>? _previewSubscription;
  StreamSubscription<dynamic>? _statusSubscription;
  Timer? _restartTimer;
  int _restartAttempt = 0;
  int _operationGeneration = 0;
  bool _running = false;
  bool _starting = false;
  bool _previewFrameLogged = false;
  bool _previewStreamFailedDuringStart = false;
  String? _authorizationRequiredDuringStart;
  String? _restartableFailureDuringStart;

  bool get isRunning => _running;

  bool get isSupported =>
      !PlatformUtils.isWeb &&
      (PlatformUtils.isWindows || PlatformUtils.isAndroid);

  /// 按 dcm.dat 的 Global Setting 配置启动采集。重复调用会先停止再重启。
  Future<void> startFromSettings() async {
    if (!isSupported) return;
    if (AppGlobal.captureEnable == 0 ||
        (AppGlobal.captureRtmpEnable == 0 &&
            AppGlobal.capturePreviewEnable == 0)) {
      _operationGeneration++;
      _cancelRestart(resetAttempts: true);
      await _stopInternal();
      return;
    }
    if (_starting) {
      logW('DesktopCapture - start ignored, initialization in progress');
      return;
    }
    _cancelRestart(resetAttempts: true);
    final generation = ++_operationGeneration;
    await _startFromSettings(generation);
  }

  Future<void> _startFromSettings(
    int generation, {
    bool automaticRetry = false,
  }) async {
    if (!isSupported || generation != _operationGeneration) return;
    if (AppGlobal.captureEnable == 0) {
      await _stopInternal();
      return;
    }
    if (_starting) {
      logW('DesktopCapture - start ignored, initialization in progress');
      return;
    }
    _starting = true;
    String? retryReason;
    try {
      final rtmpEnabled = AppGlobal.captureRtmpEnable != 0;
      final previewEnabled = AppGlobal.capturePreviewEnable != 0;
      if (!rtmpEnabled && !previewEnabled) {
        logW('DesktopCapture - RTMP push and MJPEG preview are both disabled');
        await _stopInternal();
        return;
      }
      final tasks = await _buildTasks(rtmpEnabled: rtmpEnabled);
      if (generation != _operationGeneration) return;
      if (tasks.isEmpty) {
        logW('DesktopCapture - no capture task configured');
        await _stopInternal();
        return;
      }
      await _cleanupDartState();
      if (generation != _operationGeneration) return;
      _previewStreamFailedDuringStart = false;
      _authorizationRequiredDuringStart = null;
      _restartableFailureDuringStart = null;
      _listenCaptureStatus();

      if (previewEnabled) {
        previewServer.onStreamParams = _applyStreamParams;
        previewServer.start(captureCount: tasks.length);
        _listenPreview();
      } else {
        previewServer.onStreamParams = null;
      }

      for (final task in tasks) {
        logI('DesktopCapture - task: $task');
      }
      final started = await _channel.invokeMethod<bool>('start', {
        'tasks': tasks.map((task) => task.toMap()).toList(growable: false),
        'automaticRetry': automaticRetry,
        'previewFps':
            previewEnabled ? _positive(AppGlobal.capturePreviewFps, 15) : 0,
        'previewWidth': _positive(AppGlobal.capturePreviewWidth, 640),
        'previewHeight': _positive(AppGlobal.capturePreviewHeight, 360),
        'previewQuality': _clamp(AppGlobal.capturePreviewQuality, 10, 95, 70),
      });
      if (generation != _operationGeneration) {
        await _stopInternal();
        return;
      }
      if (_authorizationRequiredDuringStart != null) {
        logW('DesktopCapture - interrupted during startup: '
            '$_authorizationRequiredDuringStart; waiting for manual restart');
        await _cleanupDartState();
        return;
      }
      if (_restartableFailureDuringStart != null) {
        retryReason = _restartableFailureDuringStart;
        await _cleanupDartState();
        return;
      }
      if (_previewStreamFailedDuringStart) {
        retryReason = 'preview stream failed during startup';
        await _cleanupDartState();
        return;
      }
      _running = started ?? false;
      logI('DesktopCapture - started: $_running, tasks: ${tasks.length}, '
          'rtmp: $rtmpEnabled, preview: $previewEnabled');
      if (_running) {
        _restartAttempt = 0;
      } else {
        await _cleanupDartState();
        retryReason = 'native start returned false';
      }
    } on MissingPluginException {
      logW('DesktopCapture - native channel is not implemented on this build');
      await _cleanupDartState();
    } on PlatformException catch (error, stack) {
      logE('DesktopCapture - start failed: $error', error, stack);
      await _cleanupDartState();
      if (!_requiresUserAuthorization(error.code)) {
        retryReason = 'start failed (${error.code})';
      }
    } on Object catch (error, stack) {
      logE('DesktopCapture - start failed: $error', error, stack);
      await _cleanupDartState();
      if (error is Error) rethrow;
      retryReason = 'start failed';
    } finally {
      _starting = false;
      if (retryReason != null && generation == _operationGeneration) {
        _scheduleRestart(generation, retryReason);
      }
    }
  }

  Future<void> stop() async {
    _operationGeneration++;
    _cancelRestart(resetAttempts: true);
    await _stopInternal();
  }

  Future<void> _stopInternal() async {
    try {
      await _channel.invokeMethod<bool>('stop');
    } on MissingPluginException {
      // 原生未实现时忽略。
    } on Object catch (error, stack) {
      logE('DesktopCapture - stop failed: $error', error, stack);
    }
    await _cleanupDartState();
    _running = false;
  }

  Future<void> _cleanupDartState() async {
    await _previewSubscription?.cancel();
    _previewSubscription = null;
    await _statusSubscription?.cancel();
    _statusSubscription = null;
    previewServer.stop();
    previewServer.onStreamParams = null;
    _running = false;
  }

  bool _requiresUserAuthorization(String code) =>
      code == 'permission_denied' ||
      code == 'authorization_required' ||
      code == 'activity_unavailable' ||
      code == 'permission_request_failed';

  void _scheduleRestart(int generation, String reason) {
    if (_restartTimer != null ||
        generation != _operationGeneration ||
        AppGlobal.captureEnable == 0 ||
        (AppGlobal.captureRtmpEnable == 0 &&
            AppGlobal.capturePreviewEnable == 0)) {
      return;
    }
    final exponent = _restartAttempt < 4 ? _restartAttempt : 4;
    final delaySeconds = _initialRestartDelaySeconds * (1 << exponent);
    _restartAttempt++;
    final delay = Duration(
      seconds: delaySeconds > _maxRestartDelaySeconds
          ? _maxRestartDelaySeconds
          : delaySeconds,
    );
    logW('DesktopCapture - $reason; retrying in ${delay.inSeconds}s '
        '(attempt $_restartAttempt)');
    _restartTimer = Timer(delay, () {
      _restartTimer = null;
      unawaited(_startFromSettings(generation, automaticRetry: true));
    });
  }

  void _cancelRestart({required bool resetAttempts}) {
    _restartTimer?.cancel();
    _restartTimer = null;
    if (resetAttempts) _restartAttempt = 0;
  }

  /// 枚举可采集的显示器，仅用于日志与诊断。
  Future<List<CaptureDisplay>> listDisplays() async {
    if (!isSupported) return const [];
    try {
      final raw = await _channel.invokeMethod<List<Object?>>('listDisplays');
      final displays = (raw ?? const [])
          .whereType<Map<Object?, Object?>>()
          .map(CaptureDisplay.fromMap)
          .toList(growable: false);
      for (final display in displays) {
        logI('DesktopCapture - display ${display.displayId}: "${display.name}" '
            '${display.bounds.width.toInt()}x${display.bounds.height.toInt()} '
            'at ${display.bounds.left.toInt()},${display.bounds.top.toInt()}');
      }
      return displays;
    } on MissingPluginException {
      return const [];
    } on Object catch (error, stack) {
      logE('DesktopCapture - listDisplays failed: $error', error, stack);
      return const [];
    }
  }

  void _listenPreview() {
    _previewSubscription?.cancel();
    _previewFrameLogged = false;
    _previewSubscription = _previewChannel.receiveBroadcastStream().listen(
      (event) {
        if (event is! Map) return;
        final index = (event['index'] as num?)?.toInt() ?? 0;
        final jpeg = event['jpeg'];
        if (jpeg is! Uint8List) return;
        if (!_previewFrameLogged) {
          logI('DesktopCapture - first preview frame received: capture $index, '
              '${jpeg.length} bytes');
          _previewFrameLogged = true;
        }
        previewServer.publish(index, jpeg);
      },
      onError: (Object error, StackTrace stack) {
        logE('DesktopCapture - preview stream error: $error', error, stack);
        if (_starting) {
          _previewStreamFailedDuringStart = true;
          return;
        }
        if (!_running) return;
        final generation = _operationGeneration;
        _running = false;
        unawaited(_cleanupDartState());
        _scheduleRestart(generation, 'preview stream error');
      },
    );
  }

  void _listenCaptureStatus() {
    if (!PlatformUtils.isAndroid) return;
    _statusSubscription = _statusChannel.receiveBroadcastStream().listen(
      (event) {
        if (event is! Map) return;
        final state = event['state']?.toString();
        final reason = event['reason']?.toString() ?? 'native capture stopped';
        if (state == 'authorization_required') {
          if (_starting) {
            _authorizationRequiredDuringStart = reason;
            return;
          }
          _operationGeneration++;
          _cancelRestart(resetAttempts: true);
          _running = false;
          logW('DesktopCapture - $reason; waiting for manual restart');
          unawaited(_cleanupDartState());
        } else if (state == 'restartable_failure') {
          if (_starting) {
            _restartableFailureDuringStart = reason;
            return;
          }
          final generation = _operationGeneration;
          _running = false;
          logE('DesktopCapture - $reason');
          unawaited(_cleanupDartState());
          _scheduleRestart(generation, reason);
        }
      },
      onError: (Object error, StackTrace stack) {
        logE('DesktopCapture - status stream error: $error', error, stack);
      },
    );
  }

  /// 把 MJPEG 流请求的编码参数下发给原生（同一路采集共享）。
  Future<void> _applyStreamParams(
      int index, int width, int height, int quality) async {
    if (!_running) return;
    try {
      await _channel.invokeMethod<bool>('setPreviewParams', {
        'index': index,
        'width': width,
        'height': height,
        'quality': quality,
      });
    } on MissingPluginException {
      // 原生未实现时忽略。
    } on Object catch (error, stack) {
      logE('DesktopCapture - setPreviewParams failed: $error', error, stack);
    }
  }

  /// 解析 dcm.dat 配置并展开为采集任务列表。
  ///
  /// monitor：
  /// - `-1`：枚举所有输出，每个 displayId 各一路采集；
  /// - `0`：只采集 displayId=0；
  /// - `0,1`：分别为 displayId 0 和 1 各启动一路采集。
  ///
  /// RTMP 命名：多路时追加 `_0{displayId}`（不足两位补 0），单路时不加后缀。
  Future<List<DesktopCaptureTask>> _buildTasks(
      {required bool rtmpEnabled}) async {
    final monitorIds = parseMonitorIds(AppGlobal.captureMonitor);
    if (monitorIds.isEmpty) return const [];
    final displayIds = await _resolveDisplayIds(monitorIds);
    if (displayIds.isEmpty) return const [];
    final rect = parseRect(AppGlobal.captureRect);
    final fps = _positive(AppGlobal.captureFps, 25);
    final gop = _positive(AppGlobal.captureGop, 50);
    final bitrate = _positive(AppGlobal.captureBitrate, 4000);
    final width = AppGlobal.captureWidth < 0 ? 0 : AppGlobal.captureWidth;
    final height = AppGlobal.captureHeight < 0 ? 0 : AppGlobal.captureHeight;
    _warnUnsupportedEncoder();

    final multi = displayIds.length > 1;
    final tasks = <DesktopCaptureTask>[];
    for (var index = 0; index < displayIds.length; index++) {
      final displayId = displayIds[index];
      tasks.add(DesktopCaptureTask(
        index: index,
        displayId: displayId,
        allDisplays: false,
        rect: rect,
        rtmpUrl: rtmpEnabled ? _buildRtmpUrl(displayId, multi: multi) : '',
        bitrate: bitrate,
        fps: fps,
        gop: gop,
        width: width,
        height: height,
      ));
    }
    return tasks;
  }

  /// `monitor=-1` 展开为系统全部输出；显式配置则原样使用其中的 displayId。
  Future<List<int>> _resolveDisplayIds(List<int> monitorIds) async {
    if (monitorIds.length == 1 && monitorIds.first < 0) {
      final displays = await listDisplays();
      final ids =
          displays.map((display) => display.displayId).toList(growable: false);
      if (ids.isEmpty) {
        logW('DesktopCapture - monitor=-1 resolved no display, fallback to 0');
        return const [0];
      }
      return ids;
    }
    final ids = monitorIds.where((id) => id >= 0).toList(growable: false);
    if (ids.isEmpty) {
      logW('DesktopCapture - monitor has no valid displayId: '
          '${AppGlobal.captureMonitor}');
    }
    return ids;
  }

  /// 解析 monitor 参数，保持配置顺序并去重。
  static List<int> parseMonitorIds(String raw) {
    final ids = <int>[];
    for (final part in raw.split(',')) {
      final value = int.tryParse(part.trim());
      if (value == null) continue;
      if (!ids.contains(value)) ids.add(value);
    }
    return ids;
  }

  /// 解析 Rect 参数，格式为 `left,top,width,height`。
  static Rect? parseRect(String raw) {
    final values = raw
        .split(',')
        .map((part) => double.tryParse(part.trim()))
        .toList(growable: false);
    if (values.length != 4 || values.any((value) => value == null)) {
      return null;
    }
    final rect = Rect.fromLTWH(values[0]!, values[1]!, values[2]!, values[3]!);
    if (rect.width <= 0 || rect.height <= 0) return null;
    return rect;
  }

  /// 替换 RTMP 地址占位符并生成多路推流名。
  ///
  /// - 模板含 `{displayId}` 时按两位补零替换（由调用方决定是否多路）；
  /// - 多路且模板不含 `{displayId}` 时，在流名后追加 `_0{displayId}`；
  /// - 单路时不追加后缀。
  static String buildRtmpUrlFor(String template, int displayId,
      {bool multi = false}) {
    final name = App().uniqueKey ?? '';
    final padded = displayId.toString().padLeft(2, '0');
    if (template.contains('{displayId}')) {
      return template
          .replaceAll('{uniqueName}', name)
          .replaceAll('{displayId}', padded);
    }
    final base = template.replaceAll('{uniqueName}', name);
    return multi ? '${base}_0$padded' : base;
  }

  String _buildRtmpUrl(int displayId, {required bool multi}) => buildRtmpUrlFor(
        AppGlobal.captureRtmpUrl,
        displayId,
        multi: multi,
      );

  void _warnUnsupportedEncoder() {
    final encoder = AppGlobal.captureEncoder.trim().toLowerCase();
    if (encoder.isEmpty ||
        encoder == 'x264' ||
        encoder == 'h264' ||
        encoder == 'avc') {
      return;
    }
    logW('DesktopCapture - encoder "$encoder" is not supported by the native '
        'pipeline, falling back to H.264');
  }

  int _positive(int value, int fallback) => value > 0 ? value : fallback;

  int _clamp(int value, int min, int max, int fallback) {
    if (value < min || value > max) {
      return fallback < min || fallback > max ? min : fallback;
    }
    return value;
  }
}
