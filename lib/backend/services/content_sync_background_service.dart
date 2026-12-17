import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:ui';

import 'package:dcm/backend/constants.dart';
import 'package:dcm/backend/models/app_global.dart';
import 'package:dcm/backend/models/player_global.dart';
import 'package:dcm/backend/net/content_sync_service.dart';
import 'package:dcm/backend/net/cms_websocket_service.dart';
import 'package:dcm/backend/net/netdef.dart';
import 'package:dcm/backend/net/play_log_post.dart';
import 'package:dcm/backend/net/player_path_service.dart';
import 'package:dcm/backend/net/player_task_file.dart';
import 'package:dcm/backend/net/sync_http_client.dart';
import 'package:dcm/backend/utils/log_utils.dart';
import 'package:dcm/proto/websocket_def.pb.dart'
    show CommandType, RtcSdpCommand, RtcIceCommand;
import 'package:flutter/services.dart';
import 'package:path/path.dart' as path;
import 'package:worker_manager/worker_manager.dart';

const String kContentSyncCommandPortName = 'content_sync_command_port';
const int kHttpManagementSyncCommandId = 0x7ffffffe;

class ContentSyncBackgroundService {
  ContentSyncBackgroundService._();

  static final ContentSyncBackgroundService instance =
      ContentSyncBackgroundService._();

  bool _started = false;

  bool requestImmediateSync() {
    final sendPort =
        IsolateNameServer.lookupPortByName(kContentSyncCommandPortName);
    if (sendPort == null) return false;
    final message = MessageInfo()
      ..messageID = kHttpManagementSyncCommandId
      ..status = 0
      ..messageName = '';
    sendPort.send(jsonEncode(message.toJson()));
    return true;
  }

  Future<void> reinitialize() async {
    _started = false;
    init();
  }

  Future<void> init() async {
    if (_started) {
      return;
    }

    if (!AppGlobal.autoContentUpdate) {
      logW(
          '''Auto sync data width CMS is disabled, please check setting: 'Global.AutoContentUpdate'.''');
      return;
    }

    if (AppGlobal.cmsUrl.isEmpty) {
      logW(
          '''Initialization settings failed for auto sync data, please check file 'server.txt' or settings in Server.''');
      return;
    }

    final workerConfig = AppGlobal.snapshot();
    final snapshot = snapshotPlayer();
    // 1. 获取主 Isolate 的 Token
    final rootIsolateToken = RootIsolateToken.instance;
    final logPostValue = PlayLogPostService.logPostFlags;
    final lastSyncTime = PlayerTaskFile.dtSyncTime;

    try {
      _started = true;
      unawaited(workerManager.executeGentle((_) async {
        if (rootIsolateToken != null) {
          BackgroundIsolateBinaryMessenger.ensureInitialized(rootIsolateToken);
        }
        // 3. 【核心】使用 Completer 保持后台任务存活
        final completer = Completer<String>();
        final cmsWebSocket = CmsWebSocketService();
        var syncReady = false;
        var syncRequestedBeforeReady = false;

        void triggerManualSync() {
          unawaited(() async {
            try {
              await ContentSyncService().startSyncAction();
            } catch (error, stack) {
              logE('Manual CMS sync request failed: $error', error, stack,
                  syncTag);
            }
          }());
        }

        //WidgetsFlutterBinding.ensureInitialized();
        // Apply AppGlobal config inside worker
        AppGlobal.applyWorkerConfig(
          cscPath: workerConfig['cscPath']?.toString(),
          appDataPath: workerConfig['appDataPath']?.toString(),
          ddServerPath: workerConfig['ddServerPath']?.toString(),
          openPath: workerConfig['openPath']?.toString(),
          imagePath: workerConfig['imagePath']?.toString(),
          vcdPath: workerConfig['vcdPath']?.toString(),
          ppPath: workerConfig['ppPath']?.toString(),
          flashPath: workerConfig['flashPath']?.toString(),
          webPath: workerConfig['webPath']?.toString(),
          textPath: workerConfig['textPath']?.toString(),
          imageSettingPath: workerConfig['imageSettingPath']?.toString(),
          clockPath: workerConfig['clockPath']?.toString(),
          weatherPath: workerConfig['weatherPath']?.toString(),
          siteContentPath: workerConfig['siteContentPath']?.toString(),
          layoutImagePath: workerConfig['layoutImagePath']?.toString(),
          skinsPath: workerConfig['skinsPath']?.toString(),
          rltContentPath: workerConfig['rltContentPath']?.toString(),
          dynamicDataPath: workerConfig['dynamicDataPath']?.toString(),
          skinFile: workerConfig['skinFile']?.toString(),
          graphicsPath: workerConfig['graphicsPath']?.toString(),
          dayPath: workerConfig['dayPath']?.toString(),
          ahPlaylistPath: workerConfig['ahPlaylistPath']?.toString(),
          monthPath: workerConfig['monthPath']?.toString(),
          calendarPath: workerConfig['calendarPath']?.toString(),
          settingPath: workerConfig['settingPath']?.toString(),
          ftpSettingPath: workerConfig['ftpSettingPath']?.toString(),
          tempPath: workerConfig['tempPath']?.toString(),
          logPath: workerConfig['logPath']?.toString(),
          contentListPath: workerConfig['contentListPath']?.toString(),
          linkagePath: workerConfig['linkagePath']?.toString(),
          ddeOthersPath: workerConfig['ddeOthersPath']?.toString(),
          ddeDataPath: workerConfig['ddeDataPath']?.toString(),
          ddeXmlPath: workerConfig['ddeXmlPath']?.toString(),
          messagePath: workerConfig['messagePath']?.toString(),
          roomEventPath: workerConfig['roomEventPath']?.toString(),
          roomPath: workerConfig['roomPath']?.toString(),
          lobbyPath: workerConfig['lobbyPath']?.toString(),
          preDataPath: workerConfig['preDataPath']?.toString(),
          updateFilePath: workerConfig['updateFilePath']?.toString(),
          availableACUStart: workerConfig['availableACUStart']?.toString(),
          availableACUEnd: workerConfig['availableACUEnd']?.toString(),
          cmsUrl: workerConfig['cmsUrl']?.toString(),
          cmsToken: workerConfig['cmsToken']?.toString(),
          organization: workerConfig['organization']?.toString(),
          enableTaskCheck: workerConfig['enableTaskCheck'] as bool?,
          autoContentUpdate: workerConfig['autoContentUpdate'] as bool?,
          fileTransferRetries: workerConfig['fileTransferRetries'] as int?,
          taskTransferRetries: workerConfig['taskTransferRetries'] as int?,
          tempFileCopyRetries: workerConfig['tempFileCopyRetries'] as int?,
          logUploadInterval: workerConfig['logUploadInterval'] as int?,
          logUploadPeriod: workerConfig['logUploadPeriod'] as int?,
          statusCheckInterval: workerConfig['statusCheckInterval'] as int?,
          httpRetryTimes: workerConfig['httpRetryTimes'] as int?,
          fileIntegrityCheck: workerConfig['fileIntegrityCheck'] as bool?,
          deleteContentIfFTPFail:
              workerConfig['deleteContentIfFTPFail'] as bool?,
          retryInterval: workerConfig['retryInterval'] as int?,
          autoSyncTime: workerConfig['autoSyncTime'] as bool?,
          timeServerUrl: workerConfig['timeServerUrl']?.toString(),
        );
        initFileLogger(AppGlobal.appDataPath);
        syncHttpClientFactory.dispose();
        final workerReceivePort = ReceivePort();

        IsolateNameServer.removePortNameMapping(kContentSyncCommandPortName);
        IsolateNameServer.registerPortWithName(
          workerReceivePort.sendPort,
          kContentSyncCommandPortName,
        );

        // 主 Isolate 产生的 WebRTC 信令通过同一端口回传，由本 Isolate 的
        // WebSocket 发送给 CMS。
        void forwardWebRtcSignal(String content) {
          try {
            final map = jsonDecode(content) as Map<String, dynamic>;
            switch (map['action']) {
              case 'emitSdp':
                final type = map['type']?.toString() ?? 'offer';
                cmsWebSocket.sendCommand(
                  type == 'answer'
                      ? CommandType.CMD_WEBRTC_ANSWER
                      : CommandType.CMD_WEBRTC_OFFER,
                  RtcSdpCommand()
                    ..targetId = map['targetId']?.toString() ?? ''
                    ..fromId = ''
                    ..type = type
                    ..sdp = map['sdp']?.toString() ?? '',
                );
                break;
              case 'emitIce':
                cmsWebSocket.sendCommand(
                  CommandType.CMD_WEBRTC_ICE,
                  RtcIceCommand()
                    ..targetId = map['targetId']?.toString() ?? ''
                    ..fromId = ''
                    ..candidate = map['candidate']?.toString() ?? ''
                    ..sdpMid = map['sdpMid']?.toString() ?? ''
                    ..sdpMLineIndex =
                        (map['sdpMLineIndex'] as num?)?.toInt() ?? 0,
                );
                break;
              default:
                logW('unknown WebRTC signal action: ${map['action']}', syncTag);
            }
          } catch (error, stack) {
            logE('WebRTC signal forward failed: $error', error, stack, syncTag);
          }
        }

        // 监听来自主 Isolate 的消息
        workerReceivePort.listen((message) {
          MessageInfo? messageInfo;
          try {
            messageInfo = MessageInfo.fromJson(jsonDecode(message));
            logI(
                '''workerReceivePort; Command: '${messageInfo.messageID}'; Type: '${messageInfo.status}'; content: '${messageInfo.messageName}'.''',
                syncTag);
          } catch (e) {
            logE('''workerReceivePort receive: '$message', error: $e''',
                syncTag);
          }
          if (messageInfo != null) {
            if (messageInfo.messageID == PlayerNotice.ePLAYCLOSENOTICE.index) {
              workerReceivePort.close();
              unawaited(cmsWebSocket.dispose());
              completer.complete(messageInfo.messageName);
            } else if (messageInfo.messageID == kHttpManagementSyncCommandId) {
              if (syncReady) {
                triggerManualSync();
              } else {
                syncRequestedBeforeReady = true;
              }
            } else if (messageInfo.messageID ==
                PlayerNotice.eWEBRTCNOTICE.index) {
              forwardWebRtcSignal(messageInfo.messageName);
            }
          }
        });

        // transfer player snapshot into worker and apply
        try {
          // `executeGentle` worker closure inherits isolate-local args via captured variables
          // but ensure applyWorkerPlayer is invoked inside the worker context.
          applyWorkerPlayer(snapshot);

          logI(
              'starting workerManager: ${globalPlayer.strUniqueName} - ${AppGlobal.statusCheckInterval}',
              syncTag);

          await PlayerPathService().init();
          PlayerTaskFile.strPlayerTaskFile =
              path.join(AppGlobal.ftpSettingPath, 'synctask.xml');
          PlayerTaskFile.dtSyncTime = lastSyncTime;
          PlayerTaskFile.init();

          PlayLogPostService.processLogPostFlag(logPostValue);

          await ContentSyncService().init();
          await ContentSyncService().startPolling();
          syncReady = true;
          if (syncRequestedBeforeReady) triggerManualSync();
          await cmsWebSocket.connect();
        } catch (e) {
          logE('Failed to apply player snapshot in worker: $e', syncTag);
          await cmsWebSocket.dispose();
        }

        logD('await completer.future', syncTag);
        // 5. 等待 Completer 完成，防止后台 Isolate 提前销毁
        await completer.future;
        logI('ContentSyncBackgroundService: completer.future end', syncTag);
      }));
    } catch (e, stack) {
      _started = false;
      logE('ContentSyncBackgroundService.init() failed: $e', syncTag);
      stderr.writeln(stack);
    }
  }
}
