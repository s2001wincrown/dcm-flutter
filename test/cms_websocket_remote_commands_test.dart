import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:dcm/backend/models/app_global.dart';
import 'package:dcm/backend/net/cms_websocket_service.dart';
import 'package:dcm/backend/utils/log_utils.dart';
import 'package:dcm/proto/websocket_def.pb.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:web_socket_channel/io.dart';

void main() {
  test('dispatches CMS app restart, device restart, and shutdown commands',
      () async {
    final originalCmsUrl = AppGlobal.cmsUrl;
    final originalCmsToken = AppGlobal.cmsToken;
    AppGlobal.cmsUrl = 'http://cms.example.com';
    AppGlobal.cmsToken = 'test-token';
    initFileLogger(Directory.systemTemp.path);

    final actionsHandled = Completer<void>();
    HttpServer? server;
    WebSocket? socket;
    CmsWebSocketService? service;
    var appRestartCount = 0;
    var deviceRestartCount = 0;
    var shutdownCount = 0;

    try {
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final localServer = server;
      localServer.listen((request) async {
        socket = await WebSocketTransformer.upgrade(request);
        await Future<void>.delayed(const Duration(milliseconds: 20));
        for (final command in [
          CommandType.CMD_RESET_DCM_PLAYER,
          CommandType.CMD_RESET_HOST,
          CommandType.CMD_SHUTDOWN,
        ]) {
          socket!.add(Uint8List.fromList(
            MessageWrapper(command: command).writeToBuffer(),
          ));
        }
      });

      service = CmsWebSocketService(
        channelFactory: (_) => IOWebSocketChannel.connect(
          Uri.parse('ws://127.0.0.1:${localServer.port}/ws'),
        ),
        restartPlayerAction: () {
          appRestartCount++;
          _completeIfHandled(
            actionsHandled,
            appRestartCount,
            deviceRestartCount,
            shutdownCount,
          );
        },
        restartHostAction: () async {
          deviceRestartCount++;
          _completeIfHandled(
            actionsHandled,
            appRestartCount,
            deviceRestartCount,
            shutdownCount,
          );
          return true;
        },
        shutdownAction: () async {
          shutdownCount++;
          _completeIfHandled(
            actionsHandled,
            appRestartCount,
            deviceRestartCount,
            shutdownCount,
          );
          return true;
        },
      );

      await service.connect();
      await actionsHandled.future.timeout(const Duration(seconds: 5));

      expect(appRestartCount, 1);
      expect(deviceRestartCount, 1);
      expect(shutdownCount, 1);
    } finally {
      await service?.dispose();
      await socket?.close();
      await server?.close(force: true);
      AppGlobal.cmsUrl = originalCmsUrl;
      AppGlobal.cmsToken = originalCmsToken;
    }
  });
}

void _completeIfHandled(
  Completer<void> completer,
  int appRestartCount,
  int deviceRestartCount,
  int shutdownCount,
) {
  if (appRestartCount == 1 &&
      deviceRestartCount == 1 &&
      shutdownCount == 1 &&
      !completer.isCompleted) {
    completer.complete();
  }
}
