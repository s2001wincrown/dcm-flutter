import 'dart:async';
import 'dart:convert';
import 'dart:isolate';
import 'dart:ui';

import 'package:dcm/backend/app.dart';
import 'package:dcm/backend/constants.dart';
import 'package:dcm/backend/keymap_helper.dart';
import 'package:dcm/backend/models/app_global.dart';
import 'package:dcm/backend/net/netdef.dart';
import 'package:dcm/backend/providers/player_screen_provider.dart';
import 'package:dcm/backend/services/app_watchdog.dart';
import 'package:dcm/backend/services/content_sync_background_service.dart';
import 'package:dcm/backend/services/desktop_capture_service.dart';
import 'package:dcm/backend/services/http_management_server.dart';
import 'package:dcm/backend/services/schedulelist_impl.dart';
import 'package:dcm/backend/services/webrtc_publishing_service.dart';
import 'package:dcm/backend/utils/l10n_utils.dart';
import 'package:dcm/backend/utils/log_utils.dart';
import 'package:dcm/backend/utils/multi_screen_service.dart';
import 'package:dcm/backend/utils/platform_utils.dart';
import 'package:dcm/backend/utils/string_utils.dart';
import 'package:dcm/backend/utils/utils.dart';
import 'package:dcm/pages/multi_partition_screen.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:flutter_screenutil/flutter_screenutil.dart';
import 'package:media_kit/media_kit.dart';
// Android's second engine must not run MediaKit's PID-wide debug handle cleanup.
// ignore: implementation_imports
import 'package:media_kit/src/player/native/core/native_library.dart';
// ignore: implementation_imports
import 'package:media_kit/src/player/native/utils/android_helper.dart';
import 'package:nativeapi/nativeapi.dart' as display_manager;
import 'package:path/path.dart' as path;
import 'package:provider/provider.dart';
import 'package:wakelock_plus/wakelock_plus.dart';
import 'package:window_manager/window_manager.dart';
import 'package:worker_manager/worker_manager.dart';

const String kContentSyncPlayerRefreshPortName =
    'content_sync_player_refresh_port';

final localhostServer = InAppLocalhostServer(documentRoot: 'assets');
WebViewEnvironment? webViewEnvironment;
Size primaryDisplaySize = const Size(1920, 1080);
final ReceivePort _contentSyncPlayerRefreshPort = ReceivePort();

void _registerContentSyncPlayerRefreshPort() {
  IsolateNameServer.removePortNameMapping(kContentSyncPlayerRefreshPortName);
  IsolateNameServer.registerPortWithName(
    _contentSyncPlayerRefreshPort.sendPort,
    kContentSyncPlayerRefreshPortName,
  );

  _contentSyncPlayerRefreshPort.listen((message) {
    MessageInfo? messageInfo;
    try {
      messageInfo = MessageInfo.fromJson(jsonDecode(message));
      logI(
          '''ContentSyncPlayerRefreshPort; Command: '${messageInfo.messageID}'; Type: '${messageInfo.status}'; content: '${messageInfo.messageName}'.''');
    } catch (e) {
      logE('''ContentSyncPlayerRefreshPort receive: '$message', error: $e''');
    }
    if (messageInfo != null) {
      if (messageInfo.messageID == PlayerNotice.eSyncFINISHEDNOTICE.index ||
          messageInfo.messageID == PlayerNotice.eAHMESSAGENOTICE.index ||
          messageInfo.messageID == PlayerNotice.eSYNCPLAYNOTICE.index ||
          messageInfo.messageID == PlayerNotice.eAHDIRECTNOTICE.index) {
        final playerScreenProvider = PlayerScreenProvider.instance;
        if (playerScreenProvider != null) {
          playerScreenProvider.onMessageAH(messageInfo.messageID,
              messageInfo.status, messageInfo.messageName);
        }
      } else if (messageInfo.messageID == PlayerNotice.eWEBRTCNOTICE.index) {
        // WebRTC 只能在主 Isolate 运行，命令由后台 Isolate 转交过来。
        try {
          handleWebRtcCommandInMain(
              jsonDecode(messageInfo.messageName) as Map<String, dynamic>);
        } catch (error, stack) {
          logE('WebRTC command handling failed: $error', error, stack);
        }
      } else if (messageInfo.messageID ==
          PlayerNotice.eCMSREMOTEACTIONNOTICE.index) {
        if (messageInfo.messageName == 'restart_app') {
          unawaited(_restartApplication());
        } else {
          logW(
              'Ignoring unknown CMS remote action: ${messageInfo.messageName}');
        }
      }
    }
  });
}

Future<void> _restartApplication() async {
  try {
    await AppWatchdog.restartApp();
  } on Object catch (error, stackTrace) {
    logE('CMS application restart failed: $error', error, stackTrace);
  }
}

void main(List<String> arguments) async {
  if (await AppWatchdog.runParentIfNeeded(arguments)) {
    return;
  }

  WidgetsFlutterBinding.ensureInitialized();
  MediaKit.ensureInitialized();
  await WakelockPlus.enable();

  await App().init();
  try {
    await HttpManagementServer().start();
  } catch (error, stack) {
    logE('Failed to start HTTP management server: $error', error, stack);
  }
  _registerContentSyncPlayerRefreshPort();
  // 主 Isolate 产生的 WebRTC 信令回传给后台 Isolate 的 CMS WebSocket。
  registerWebRtcWorkerBridge();
  workerManager.log = true;
  await workerManager.init(dynamicSpawning: true);
  await L10n.init();

  if (!kIsWeb && defaultTargetPlatform == TargetPlatform.windows) {
    final availableVersion = await WebViewEnvironment.getAvailableVersion();
    assert(availableVersion != null,
        'Failed to find an installed WebView2 runtime or non-stable Microsoft Edge installation.');

    webViewEnvironment = await WebViewEnvironment.create(
        settings: WebViewEnvironmentSettings(
            userDataFolder: path.join(App().dataPath, 'webviewsettings')));
  }

  if (!kIsWeb && defaultTargetPlatform == TargetPlatform.android) {
    await InAppWebViewController.setWebContentsDebuggingEnabled(kDebugMode);
    await MultiScreenService.instance.init();
  }

  // On desktop, initialize window_manager and force fullscreen on primary display
  if (PlatformUtils.isDesktop) {
    await windowManager.ensureInitialized();
    const displayManager = display_manager.DisplayManager.instance;
    final primaryDisplay = displayManager.getPrimary();
    //final primaryDisplay = await screenRetriever.getPrimaryDisplay();
    var primaryRect = Rect.fromLTWH(
        0, 0, primaryDisplaySize.width, primaryDisplaySize.height);
    if (primaryDisplay != null) {
      primaryDisplaySize = primaryDisplay.size;
      // 起点取显示器实际坐标，避免主屏不在原点时窗口落错位置
      primaryRect = Rect.fromLTWH(
          primaryDisplay.position.dx,
          primaryDisplay.position.dy,
          primaryDisplay.size.width,
          primaryDisplay.size.height);
    }
    logD(
        'main - uniqueKey: ${App().uniqueKey}, windowSize: ${primaryDisplaySize.width * windowManager.getDevicePixelRatio()}x${primaryDisplaySize.height * windowManager.getDevicePixelRatio()}, DevicePixelRatio: ${windowManager.getDevicePixelRatio()}');
    WindowOptions windowOptions = WindowOptions(
      //size: Size(0, 0),
      center: false,
      //minimumSize: Size(0, 0),
      backgroundColor: Utils.fromRGB(AppGlobal.clrBGColor),
      titleBarStyle: TitleBarStyle.hidden,
      fullScreen: false,
      skipTaskbar: true,
      alwaysOnTop: kDebugMode ? false : true,
    );
    windowManager.waitUntilReadyToShow(windowOptions, () async {
      //await windowManager.setFullScreen(true);
      //await windowManager.setAlwaysOnTop(true);
      await windowManager.setAsFrameless();
      await windowManager.setBounds(primaryRect);
      await windowManager.show();
      await windowManager.focus();
      DigitalSignageScreen.refresh?.call();
    });
  }

  KeyMapHelper.init();

  String? playlist;
  String? playfile;
  int? showAHMessage;
  if (arguments.isNotEmpty) {
    var args = Utils.parseArgs(arguments);
    playlist = Utils.getArg<String>(args, 'p', null); //play a playlist
    playfile = Utils.getArg<String>(args, 'd', null); //play a catalogue
    //final int? output = Utils.getArg<int>(args, 'o', null); //output
    //final int? playMode = Utils.getArg<int>(args, 'm', null); //play mode
    showAHMessage = Utils.getArg<int>(args, 'a', null); //Show AHMessage or not
    App().showAHMessage = (showAHMessage == null || showAHMessage == 0);
    /*String mediaToOpen = arguments[0];
    App().openMedia(await LibraryHelper.getItemFromFile(mediaToOpen));
    runApp(const HomePage(playerView: true));*/
  }

  if (showAHMessage == null || showAHMessage == 0) {
    await ScheduleList().messageList.loadAHList();
  }

  if (isNotBlank(playfile)) {
    final playerScreenProvider = PlayerScreenProvider.instance;
    if (playerScreenProvider != null) {
      playerScreenProvider.setPlayFile(playfile!);
    }
  } else if (isNotBlank(playlist)) {
    ScheduleList().loadSchedule(playList: playlist);
  } else {
    ScheduleList().loadSchedule();
  }

  if (!App().needsInitialSetup) {
    await ContentSyncBackgroundService.instance.init();
  }
  await ScreenUtil.ensureScreenSize();

  runApp(
    MultiProvider(
      providers: [
        ChangeNotifierProvider(create: (_) => PlayerScreenProvider()),
      ],
      child: const DigitalSignageApp(),
    ),
  );
  // 桌面采集依赖原生侧与（Android）MediaProjection 授权，放到首帧之后启动。
  WidgetsBinding.instance.addPostFrameCallback((_) {
    unawaited(DesktopCaptureService.instance.startFromSettings());
  });
  AppWatchdog.startUiHeartbeat();
}

/// 次要显示器（Android Presentation）渲染入口。
///
/// 原生 [SecondaryDisplayController] 会为每块扩展屏创建独立的 Flutter 引擎，
/// 并以该屏对应的输出序号作为参数调用本入口。这里只初始化播放所需的本地
/// 状态，不再启动 HTTP 服务、内容同步、看门狗等与进程级资源相关的组件，
/// 避免与主引擎重复。
@pragma('vm:entry-point')
void multiScreenMain(List<String> arguments) async {
  WidgetsFlutterBinding.ensureInitialized();
  if (PlatformUtils.isAndroid) {
    AndroidHelper.ensureInitialized();
    NativeLibrary.ensureInitialized();
  } else {
    MediaKit.ensureInitialized();
  }

  final output = arguments.isEmpty ? 1 : (int.tryParse(arguments.first) ?? 1);
  AppGlobal.output = output;

  await App().init();
  logI('multiScreenMain - start secondary display, output: $output');

  // 每个引擎都需要自己的显示器枚举通道，用于按输出序号确定画布尺寸。
  if (PlatformUtils.isAndroid) {
    await MultiScreenService.instance.init();
  }
  await L10n.init();
  await ScheduleList().messageList.loadAHList();
  ScheduleList().loadSchedule();
  await ScreenUtil.ensureScreenSize();

  runApp(
    MultiProvider(
      providers: [
        ChangeNotifierProvider(create: (_) => PlayerScreenProvider()),
      ],
      child: const DigitalSignageApp(playerOnly: true),
    ),
  );
}
