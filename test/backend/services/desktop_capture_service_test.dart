import 'dart:io';

import 'package:dcm/backend/app.dart';
import 'package:dcm/backend/models/app_global.dart';
import 'package:dcm/backend/services/desktop_capture_service.dart';
import 'package:dcm/backend/utils/log_utils.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets(
    'retries a failed capture startup while capture remains enabled',
    (tester) async {
      final service = DesktopCaptureService.instance;
      final originalCaptureEnable = AppGlobal.captureEnable;
      final originalCaptureRtmpEnable = AppGlobal.captureRtmpEnable;
      final originalCapturePreviewEnable = AppGlobal.capturePreviewEnable;
      final originalCaptureMonitor = AppGlobal.captureMonitor;
      final originalCaptureRtmpUrl = AppGlobal.captureRtmpUrl;
      const channel = MethodChannel('dcm/desktop_capture');
      var startCount = 0;

      initFileLogger(Directory.systemTemp.path);
      AppGlobal.captureEnable = 1;
      AppGlobal.captureRtmpEnable = 1;
      AppGlobal.capturePreviewEnable = 0;
      AppGlobal.captureMonitor = '0';
      AppGlobal.captureRtmpUrl = 'rtmp://127.0.0.1/live/retry-test';
      App().uniqueKey = 'capture-retry-test';
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'start') {
          startCount++;
          if (startCount == 1) return false;
          return true;
        }
        return true;
      });

      try {
        await service.stop();
        await service.startFromSettings();
        await tester.pump(const Duration(seconds: 3));
        await tester.pump();

        expect(startCount, 2);
        expect(service.isRunning, isTrue);
      } finally {
        await service.stop();
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(channel, null);
        AppGlobal.captureEnable = originalCaptureEnable;
        AppGlobal.captureRtmpEnable = originalCaptureRtmpEnable;
        AppGlobal.capturePreviewEnable = originalCapturePreviewEnable;
        AppGlobal.captureMonitor = originalCaptureMonitor;
        AppGlobal.captureRtmpUrl = originalCaptureRtmpUrl;
      }
    },
    skip: !DesktopCaptureService.instance.isSupported,
  );
}
