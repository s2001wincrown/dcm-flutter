import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:dcm/backend/utils/log_utils.dart';

/// 桌面采集的 MJPEG 预览路由。
///
/// 不再单独监听端口，而是由 [HttpManagementServer] 在 `/preview` 前缀下转发：
/// - `/preview` 与 `/preview/1` 预览第一个采集；
/// - `/preview/<n>` 预览第 n 个采集；
/// - `/preview/<n>/stream` 输出连续的 MJPEG 流；
/// - 只配置一路采集时，任意数字路径都别名到该采集。
///
/// 流参数通过查询串指定，缺省为 `width=640`、`height=360`、`quality=70`、
/// `max_fps=15`。width/height/quality 由原生按参数编码，同一路采集的观看者
/// 共用一套编码参数（后连接的请求会切换该采集的预览参数）；`max_fps` 由本层
/// 按客户端分别限速。
class MjpegPreviewServer {
  static const int defaultWidth = 640;
  static const int defaultHeight = 360;
  static const int defaultQuality = 70;
  static const int defaultMaxFps = 15;

  int _captureCount = 0;
  final Map<int, Uint8List> _latest = {};
  final Map<int, Set<_PreviewClient>> _clients = {};
  final Map<int, _StreamParams> _appliedParams = {};

  /// 把 width/height/quality 下发给原生。index 为采集序号（0 开始）。
  Future<void> Function(int index, int width, int height, int quality)?
      onStreamParams;

  /// 预览是否可用（采集路数大于 0）。
  bool get isRunning => _captureCount > 0;

  int get captureCount => _captureCount;

  /// 设置当前采集路数（从 1 开始编号）。
  void start({required int captureCount}) {
    _captureCount = captureCount <= 0 ? 0 : captureCount;
    _appliedParams.clear();
    logI('MJPEG preview ready at /preview, captures: $_captureCount');
  }

  /// 停止预览：关闭所有客户端并清空缓存帧。
  void stop() {
    _captureCount = 0;
    for (final subscribers in _clients.values) {
      for (final client in subscribers.toList(growable: false)) {
        client.close();
      }
    }
    _clients.clear();
    _latest.clear();
    _appliedParams.clear();
  }

  /// 广播一帧 JPEG。[index] 为采集序号（0 开始）。
  void publish(int index, Uint8List jpeg) {
    if (!isRunning || index < 0 || index >= _captureCount || jpeg.isEmpty) {
      return;
    }
    _latest[index] = jpeg;
    final subscribers = _clients[index];
    if (subscribers == null || subscribers.isEmpty) return;
    for (final client in subscribers.toList(growable: false)) {
      client.push(jpeg);
    }
  }

  /// 处理 `/preview` 前缀的请求。返回 false 表示不是预览路由。
  Future<bool> handle(HttpRequest request) async {
    final segments = request.uri.pathSegments;
    if (segments.isEmpty || segments.first != 'preview') return false;
    if (request.method != 'GET' && request.method != 'HEAD') {
      request.response.statusCode = HttpStatus.methodNotAllowed;
      await request.response.close();
      return true;
    }
    if (_captureCount <= 0) {
      await _writeText(request.response, HttpStatus.serviceUnavailable,
          'Desktop capture preview is disabled.');
      return true;
    }
    if (segments.length == 1) {
      await _writePage(request, 1);
      return true;
    }
    // 单路采集时 /preview/stream 等价于唯一那一路（与 /preview/1/stream 等价）。
    if (_captureCount <= 1 && segments.length == 2 && segments[1] == 'stream') {
      await _writeStream(request, 0);
      return true;
    }
    final capture = _resolveCapture(segments[1]);
    if (capture == null) {
      await _writeNotFound(request.response, HttpStatus.notFound);
      return true;
    }
    if (segments.length == 2) {
      await _writePage(request, capture);
      return true;
    }
    if (segments.length == 3 && segments[2] == 'stream') {
      await _writeStream(request, capture - 1);
      return true;
    }
    await _writeNotFound(request.response, HttpStatus.notFound);
    return true;
  }

  /// 把 URL 中的数字段解析为采集序号（1 开始）。单路采集时任意数字都别名到它。
  int? _resolveCapture(String segment) {
    final value = int.tryParse(segment);
    if (value == null || value <= 0) return null;
    if (_captureCount <= 1) return 1;
    if (value > _captureCount) return null;
    return value;
  }

  Future<void> _writePage(HttpRequest request, int capture) async {
    final query = request.uri.query.isEmpty ? '' : '?${request.uri.query}';
    // 单路采集统一使用 /preview/stream，多路才带序号。
    final streamPath = _captureCount <= 1
        ? '/preview/stream$query'
        : '/preview/$capture/stream$query';
    final html = '''
<!doctype html>
<html lang="zh-CN">
<meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<title>DCM 桌面采集预览 $capture</title>
<style>
body{margin:0;background:#000;color:#ddd;font:14px system-ui,sans-serif}
header{padding:8px 12px;background:#111}
img{display:block;margin:0 auto;max-width:100%;height:auto}
</style>
<header>桌面采集 $capture / $_captureCount（MJPEG，参数 width/height/quality/max_fps）</header>
<img src="$streamPath" alt="desktop capture $capture">
</html>
''';
    request.response
      ..statusCode = HttpStatus.ok
      ..headers.contentType = ContentType.html
      ..headers.set(HttpHeaders.cacheControlHeader, 'no-store');
    if (request.method != 'HEAD') {
      request.response.write(html);
    }
    await request.response.close();
  }

  Future<void> _writeNotFound(HttpResponse response, int status) async {
    await _writeText(
        response,
        status,
        status == HttpStatus.serviceUnavailable
            ? 'Desktop capture preview is disabled.'
            : 'No such capture. Configured captures: $_captureCount.');
  }

  Future<void> _writeText(
      HttpResponse response, int status, String body) async {
    response
      ..statusCode = status
      ..headers.contentType = ContentType.text;
    response.write(body);
    await response.close();
  }

  Future<void> _writeStream(HttpRequest request, int index) async {
    final params = _StreamParams.parse(request.uri.queryParameters);
    final applied = _appliedParams[index];
    if (applied == null || !applied.sameEncoding(params)) {
      _appliedParams[index] = params;
      final callback = onStreamParams;
      if (callback != null) {
        unawaited(Future<void>.sync(() async {
          try {
            await callback(index, params.width, params.height, params.quality);
          } on Object catch (error, stack) {
            logE('MJPEG preview - apply native preview params failed: $error',
                error, stack);
          }
        }));
      }
    }

    const boundary = 'dcmframe';
    final response = request.response
      ..statusCode = HttpStatus.ok
      ..bufferOutput = false
      ..headers
          .set('Content-Type', 'multipart/x-mixed-replace; boundary=$boundary')
      ..headers.set(HttpHeaders.cacheControlHeader, 'no-store')
      ..headers.set('Pragma', 'no-cache')
      ..headers.set('Connection', 'close');
    if (request.method == 'HEAD') {
      await response.close();
      return;
    }

    final client = _PreviewClient(response, boundary, params.frameInterval);
    _clients.putIfAbsent(index, () => <_PreviewClient>{}).add(client);
    final latest = _latest[index];
    if (latest != null) client.push(latest);
    try {
      await client.done;
    } finally {
      _clients[index]?.remove(client);
      if (_clients[index]?.isEmpty ?? false) {
        _clients.remove(index);
      }
    }
  }
}

/// 一路 MJPEG 流的参数。
class _StreamParams {
  const _StreamParams({
    required this.width,
    required this.height,
    required this.quality,
    required this.maxFps,
  });

  final int width;
  final int height;
  final int quality;
  final int maxFps;

  Duration get frameInterval =>
      Duration(microseconds: 1000000 ~/ (maxFps < 1 ? 1 : maxFps));

  factory _StreamParams.parse(Map<String, String> query) => _StreamParams(
        width: _int(query['width'], MjpegPreviewServer.defaultWidth, 16, 4096),
        height:
            _int(query['height'], MjpegPreviewServer.defaultHeight, 16, 4096),
        quality:
            _int(query['quality'], MjpegPreviewServer.defaultQuality, 10, 95),
        maxFps: _int(query['max_fps'], MjpegPreviewServer.defaultMaxFps, 1, 60),
      );

  /// 编码参数是否一致（max_fps 只影响本客户端，无需重新配置原生）。
  bool sameEncoding(_StreamParams other) =>
      width == other.width &&
      height == other.height &&
      quality == other.quality;

  static int _int(String? raw, int fallback, int min, int max) {
    final value = int.tryParse(raw?.trim() ?? '');
    if (value == null) return fallback;
    return value < min ? min : (value > max ? max : value);
  }
}

/// 单个 MJPEG 客户端。客户端处理不过来时直接丢弃新帧，避免内存堆积。
class _PreviewClient {
  _PreviewClient(this._response, this._boundary, this._minInterval) {
    _done = Completer<void>();
    _response.done.catchError((Object _) {}).whenComplete(() {
      if (!_done.isCompleted) _done.complete();
    });
  }

  final HttpResponse _response;
  final String _boundary;
  final Duration _minInterval;
  late final Completer<void> _done;
  DateTime? _lastPush;
  bool _busy = false;
  bool _closed = false;

  Future<void> get done => _done.future;

  void push(Uint8List jpeg) {
    if (_busy || _closed) return;
    final now = DateTime.now();
    final last = _lastPush;
    if (last != null && now.difference(last) < _minInterval) return;
    _lastPush = now;
    _busy = true;
    unawaited(_write(jpeg));
  }

  Future<void> _write(Uint8List jpeg) async {
    try {
      final header = '--$_boundary\r\n'
          'Content-Type: image/jpeg\r\n'
          'Content-Length: ${jpeg.length}\r\n\r\n';
      _response.add(header.codeUnits);
      _response.add(jpeg);
      _response.add(const [13, 10]);
      await _response.flush();
    } catch (error) {
      logW('MJPEG preview client write failed: $error');
      close();
    } finally {
      _busy = false;
    }
  }

  void close() {
    if (_closed) return;
    _closed = true;
    try {
      unawaited(_response.close().catchError((Object _) {}));
    } catch (_) {}
    if (!_done.isCompleted) _done.complete();
  }
}
