import 'dart:async';
import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:dcm/backend/constants.dart' hide PlayerStatus;
import 'package:dcm/backend/models/app_global.dart';
import 'package:dcm/backend/models/player_global.dart';
import 'package:dcm/backend/net/content_sync_service.dart';
import 'package:dcm/backend/net/message_sync_service.dart';
import 'package:dcm/backend/net/player_log_impl.dart';
import 'package:dcm/backend/net/player_task_file.dart';
import 'package:dcm/backend/utils/log_utils.dart';
import 'package:dcm/backend/utils/server_clock.dart';
import 'package:dcm/proto/websocket_def.pb.dart';
import 'package:fixnum/fixnum.dart';
import 'package:intl/intl.dart';
import 'package:protobuf/protobuf.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

enum CmsConnectionState {
  disconnected,
  connecting,
  connected,
  reconnecting,
  failed
}

typedef CmsMessageHandler = void Function(
  MessageWrapper message,
  GeneratedMessage? payload,
);
typedef CmsDeviceAction = Future<bool> Function();

class CmsWebSocketService {
  CmsWebSocketService({
    WebSocketChannel Function(Uri uri)? channelFactory,
    Map<CommandType, CmsMessageHandler> handlers = const {},
    MessageSyncService? messageSyncService,
    CmsDeviceAction? restartHostAction,
    CmsDeviceAction? shutdownAction,
    void Function()? restartPlayerAction,
    this.initialReconnectDelay = const Duration(seconds: 1),
    this.maxReconnectAttempts,
    this.reconnectJitter = const Duration(seconds: 1),
    this.connectionTimeout = const Duration(seconds: 15),
  })  : _channelFactory = channelFactory ?? WebSocketChannel.connect,
        _handlers = Map.unmodifiable(handlers),
        _messageSyncService = messageSyncService ?? MessageSyncService(),
        _restartHostAction = restartHostAction ?? PlayerLogImpl.restartAction,
        _shutdownAction = shutdownAction ?? PlayerLogImpl.shutdownDevice,
        _restartPlayerAction = restartPlayerAction ??
            (() => notifyMainIsolatePlaylistRefresh(
                PlayerNotice.eCMSREMOTEACTIONNOTICE.index, 0, 'restart_app')) {
    _taskMessageEnqueuer = _enqueueTaskMessage;
    PlayerTaskFile.messageSyncEnqueuer = _taskMessageEnqueuer;
  }

  static const heartbeatInterval = Duration(seconds: 30);
  static const heartbeatResponseTimeout = Duration(seconds: 90);
  static const maxReconnectDelay = Duration(seconds: 60);

  final WebSocketChannel Function(Uri uri) _channelFactory;
  final Map<CommandType, CmsMessageHandler> _handlers;
  final MessageSyncService _messageSyncService;
  final CmsDeviceAction _restartHostAction;
  final CmsDeviceAction _shutdownAction;
  final void Function() _restartPlayerAction;
  final Duration initialReconnectDelay;
  final int? maxReconnectAttempts;
  final Duration reconnectJitter;
  final Duration connectionTimeout;
  final _messages = StreamController<MessageWrapper>.broadcast();
  final _connectionStates = StreamController<CmsConnectionState>.broadcast();
  final _random = Random();
  late final void Function(MessageInfo message) _taskMessageEnqueuer;

  WebSocketChannel? _channel;
  StreamSubscription<dynamic>? _subscription;
  Timer? _heartbeatTimer;
  Timer? _heartbeatTimeoutTimer;
  Timer? _reconnectTimer;
  Future<void>? _connectFuture;
  DateTime? _lastHeartbeatAt;
  int _reconnectAttempt = 0;
  int _generation = 0;
  bool _stopped = true;
  bool _disposed = false;
  bool _syncActionScheduled = false;
  bool _syncActionRequested = false;
  CmsConnectionState _state = CmsConnectionState.disconnected;

  Stream<MessageWrapper> get messages => _messages.stream;
  Stream<CmsConnectionState> get connectionStates => _connectionStates.stream;
  CmsConnectionState get connectionState => _state;

  Future<void> connect() async {
    if (_disposed) {
      return;
    }
    _stopped = false;
    if (_channel != null || _connectFuture != null) {
      return _connectFuture ?? Future<void>.value();
    }
    _reconnectTimer?.cancel();
    _reconnectTimer = null;
    _publishState(CmsConnectionState.connecting);
    final future = _connect();
    _connectFuture = future;
    try {
      await future;
    } finally {
      if (identical(_connectFuture, future)) {
        _connectFuture = null;
      }
    }
  }

  Future<void> _connect() async {
    final uri = _buildUri();
    final generation = ++_generation;
    WebSocketChannel? channel;
    try {
      logD('CMS WebSocket connecting: ${_displayUri(uri)}', syncTag);
      channel = _channelFactory(uri);
      _channel = channel;
      await channel.ready.timeout(connectionTimeout);
      if (_disposed || _stopped || generation != _generation) {
        unawaited(_cleanupConnection(null, channel));
        return;
      }

      _lastHeartbeatAt = DateTime.now();
      _publishState(CmsConnectionState.connected);
      _subscription = channel.stream.listen(
        (event) => _handleEvent(event, generation),
        onError: (Object error, StackTrace stackTrace) {
          logW('CMS WebSocket error: ${error.runtimeType}', syncTag);
          unawaited(_handleDisconnect(generation));
        },
        onDone: () => unawaited(_handleDisconnect(generation)),
        cancelOnError: false,
      );
      _startHeartbeat(generation);
      logI('CMS WebSocket connected: ${uri.host}${uri.path}', syncTag);
    } catch (error, stackTrace) {
      if (generation == _generation) {
        _channel = null;
        logW('CMS WebSocket connection failed: ${_describeError(error)}',
            syncTag);
        logD('CMS WebSocket connection stack: $stackTrace', syncTag);
        _publishState(CmsConnectionState.failed);
        if (!_stopped && !_disposed) {
          _scheduleReconnect();
        }
        unawaited(_cleanupConnection(null, channel));
      } else {
        unawaited(_cleanupConnection(null, channel));
      }
    }
  }

  void send(MessageWrapper message) {
    final channel = _channel;
    if (channel == null || _stopped || _disposed) {
      throw StateError('CMS WebSocket is not connected');
    }
    channel.sink.add(Uint8List.fromList(message.writeToBuffer()));
  }

  void sendHeartbeat(String playerId, String status) {
    final heartbeat = Heartbeat()
      ..playerId = playerId
      ..status = status;
    send(
      MessageWrapper(
        command: CommandType.CMD_HEARTBEAT,
        protocolId: ProtocolId.PROTOCOL_QC,
        payload: heartbeat.writeToBuffer(),
        timestamp: Int64(DateTime.now().millisecondsSinceEpoch),
      ),
    );
  }

  void sendCommand(CommandType command, GeneratedMessage payload) {
    send(
      MessageWrapper(
        command: command,
        protocolId: ProtocolId.PROTOCOL_QC,
        payload: payload.writeToBuffer(),
        timestamp: Int64(DateTime.now().millisecondsSinceEpoch),
      ),
    );
  }

  void _handleEvent(Object? event, int generation) {
    if (generation != _generation) {
      return;
    }
    try {
      if (event is! List<int> || event.isEmpty) {
        throw const FormatException(
            'CMS WebSocket frame must be non-empty binary data');
      }
      final message = MessageWrapper.fromBuffer(event);
      // 每条带时间戳的消息都可用来校准服务器时钟（心跳每 30s 一次）。
      if (message.hasTimestamp()) {
        ServerClock.instance
            .updateFromServerTimestamp(message.timestamp.toInt());
      }
      _dispatch(message);
    } catch (error) {
      logW('Invalid CMS WebSocket message: $error', syncTag);
    }
  }

  /// 处理 CMS 统一下发的同步开播命令：计算到点延时后通知主 isolate。
  ///
  /// 主 isolate 只拿到相对延时与内容标识，无需关心服务器时区与偏移。
  Future<void> _handleSyncPlay(
      SyncPlayCommand command, MessageWrapper wrapper) async {
    if (!ServerClock.instance.hasEstimate) {
      await ServerClock.instance.refineFromNtp();
    }
    final startTime = command.startTime.toInt();
    if (startTime <= 0) {
      logW('CMD_SYNC_PLAY without valid startTime, ignored', syncTag);
      return;
    }
    final delay = ServerClock.instance.delayUntil(startTime);
    final tolerance = command.tolerance > 0 ? command.tolerance : 5000;
    if (delay.inMilliseconds < -tolerance) {
      logW(
          'CMD_SYNC_PLAY expired by ${-delay.inMilliseconds}ms '
          '(tolerance ${tolerance}ms), ignored',
          syncTag);
      return;
    }
    final payload = jsonEncode({
      'startTime': startTime,
      'delayMs': delay.isNegative ? 0 : delay.inMilliseconds,
      'content': command.content,
      'tolerance': tolerance,
    });
    logI(
        'CMD_SYNC_PLAY received: content="${command.content}", '
        'start in ${delay.inMilliseconds}ms',
        syncTag);
    notifyMainIsolatePlaylistRefresh(
        PlayerNotice.eSYNCPLAYNOTICE.index, 0, payload);
  }

  // WebRTC 依赖 EventChannel，只能在主 Isolate 运行；这里统一转交给主 Isolate。

  Future<void> _handleWebRtcStart(StartWebRtcCommand cmd) async {
    final targetId = cmd.targetId.isEmpty ? 'local' : cmd.targetId;
    notifyMainIsolateWebRtc({
      'action': 'start',
      'targetId': targetId,
      'displayId': cmd.hasDisplayId() ? cmd.displayId : null,
      'width': cmd.hasWidth() ? cmd.width : null,
      'height': cmd.hasHeight() ? cmd.height : null,
      'frameRate': cmd.hasFrameRate() ? cmd.frameRate : 30,
      'withAudio': cmd.withAudio,
    });
  }

  Future<void> _handleWebRtcSdp(RtcSdpCommand cmd,
      {required bool isOffer}) async {
    final sdp = cmd.sdp.trim();
    if (sdp.isEmpty) {
      logW('WebRTC SDP empty, target=${cmd.targetId}', syncTag);
      return;
    }
    notifyMainIsolateWebRtc({
      'action': 'sdp',
      'isOffer': isOffer,
      'targetId': cmd.targetId,
      'type': cmd.type,
      'sdp': sdp,
    });
  }

  Future<void> _handleWebRtcIce(RtcIceCommand cmd) async {
    notifyMainIsolateWebRtc({
      'action': 'ice',
      'targetId': cmd.targetId,
      'candidate': cmd.candidate,
      'sdpMid': cmd.sdpMid,
      'sdpMLineIndex': cmd.sdpMLineIndex,
    });
  }

  void _dispatch(MessageWrapper message) {
    switch (message.command) {
      case CommandType.CMD_HEARTBEAT:
        _notify(message, Heartbeat.fromBuffer(message.payload));
        _lastHeartbeatAt = DateTime.now();
        _reconnectAttempt = 0;
        break;
      case CommandType.CMD_DCM_CONTENT:
        final content = DcmContent.fromBuffer(message.payload);
        unawaited(_enqueueDcmContent(content));
        _notify(message, content);
        break;
      case CommandType.CMD_AH_SENDER:
        _notify(message, AhSender.fromBuffer(message.payload));
        break;
      case CommandType.CMD_AH_MESSAGE:
        final messageInfo = MessageInfo.fromBuffer(message.payload);
        unawaited(_enqueueAhMessage(messageInfo));
        _notify(message, messageInfo);
        break;
      case CommandType.CMD_EVENT_MESSAGE:
        _notify(message, DcmEventInfo.fromBuffer(message.payload));
        break;
      case CommandType.CMD_PLAYER_STATUS:
        _notify(message, PlayerStatus.fromBuffer(message.payload));
        break;
      case CommandType.CMD_TRANSFER_STATUS:
        _notify(message, TransferStatus.fromBuffer(message.payload));
        break;
      case CommandType.CMD_SYNC_PLAY:
        final syncPlay = SyncPlayCommand.fromBuffer(message.payload);
        unawaited(_handleSyncPlay(syncPlay, message));
        _notify(message, syncPlay);
        break;
      case CommandType.CMD_WEBRTC_START:
        final startCmd = StartWebRtcCommand.fromBuffer(message.payload);
        unawaited(_handleWebRtcStart(startCmd));
        _notify(message, startCmd);
        break;
      case CommandType.CMD_WEBRTC_STOP:
        notifyMainIsolateWebRtc({'action': 'stop'});
        logI('CMD_WEBRTC_STOP received', syncTag);
        break;
      case CommandType.CMD_WEBRTC_OFFER:
        final sdp = RtcSdpCommand.fromBuffer(message.payload);
        unawaited(_handleWebRtcSdp(sdp, isOffer: true));
        break;
      case CommandType.CMD_WEBRTC_ANSWER:
        final sdp = RtcSdpCommand.fromBuffer(message.payload);
        unawaited(_handleWebRtcSdp(sdp, isOffer: false));
        break;
      case CommandType.CMD_WEBRTC_ICE:
        final ice = RtcIceCommand.fromBuffer(message.payload);
        unawaited(_handleWebRtcIce(ice));
        break;
      case CommandType.CMD_REQUEST_SYNC_TIME:
      case CommandType.CMD_REGISTER_UPDATE:
      case CommandType.CMD_REQUEST_DCM_CONTENT:
      case CommandType.CMD_REGISTER:
      case CommandType.CMD_RESET_TASKS:
      case CommandType.CMD_RESET_SETTINGS:
      case CommandType.CMD_RESET_TRANSFER:
      case CommandType.CMD_WEATHER:
      case CommandType.CMD_CONTENT_LIST:
      case CommandType.CMD_MONITOR:
      case CommandType.CMD_SMS_CONTROL:
      case CommandType.CMD_UNIQUE_NAME:
      case CommandType.CMD_CONNECTION:
      case CommandType.CMD_LIGHT_BOX:
      case CommandType.CMD_REFRESH:
      case CommandType.CMD_DISK_CLEAN:
        logD('CMS WebSocket command: ${message.command}', syncTag);
        _notify(message, null);
        break;
      case CommandType.CMD_RESET_DCM_PLAYER:
        logI('CMS requested application restart', syncTag);
        _restartPlayerAction();
        _notify(message, null);
        break;
      case CommandType.CMD_RESET_HOST:
        logW('CMS requested device restart', syncTag);
        unawaited(_runDeviceAction('device restart', _restartHostAction));
        _notify(message, null);
        break;
      case CommandType.CMD_SHUTDOWN:
        logW('CMS requested device shutdown', syncTag);
        unawaited(_runDeviceAction('device shutdown', _shutdownAction));
        _notify(message, null);
        break;
      case CommandType.CMD_UNKNOWN:
        logW('Ignoring unknown CMS WebSocket command', syncTag);
        return;
    }
    if (!_messages.isClosed) {
      _messages.add(message);
    }
  }

  Future<void> _runDeviceAction(String action, CmsDeviceAction run) async {
    try {
      if (!await run()) {
        logE('CMS $action request failed', syncTag);
      }
    } on Object catch (error, stackTrace) {
      logE('CMS $action request failed: $error', error, stackTrace, syncTag);
    }
  }

  Future<void> _enqueueDcmContent(DcmContent content) async {
    try {
      if (content.task.isEmpty) {
        logW('Ignoring CMS DCM content without task id', syncTag);
        return;
      }
      final task = PlayerJobItem.fromDCMContent(content);
      if (await PlayerLogImpl.isNewTaskSave(task.strJobItem)) {
        final queued = await PlayerTaskFile.queueTask(task);
        if (queued) {
          _requestContentSync();
        } else {
          logW('CMS DCM content task was not queued: ${task.strJobItem}',
              syncTag);
        }
      }
    } catch (error, stackTrace) {
      logW('CMS DCM content task enqueue failed: $error', syncTag);
      logD('CMS DCM content task enqueue stack: $stackTrace', syncTag);
    }
  }

  Future<void> _enqueueAhMessage(MessageInfo messageInfo) async {
    try {
      if (await PlayerLogImpl.isNewTaskSave(messageInfo.task)) {
        if (messageInfo.messageId == 98 || messageInfo.messageId == 99) {
          if (messageInfo.status == 2) {
            var messageDetails = messageInfo.messageName.split(';');
            var messageName = messageDetails[3].split(':');
            if (messageDetails.length > 2) {
              logI('_enqueueAhMessage - Stop Message \'${messageName[0]}\' \n');
              String strTime =
                  DateFormat('dd/MM/yyyy HH:mm:ss').format(DateTime.now());
              //String strEnd = dtCurr.Format('%d/%m/%Y %H:%M:%S');
              //String strCreate = dtCurr.Format('%d/%m/%Y %H:%M:%S');
              String strLevel = '0';
              String strStatus = '2';
              String strEndManual = '1';
              notifyMainIsolatePlaylistRefresh(
                  PlayerNotice.eAHMESSAGENOTICE.index,
                  0,
                  '$strEndManual;$strStatus;${messageDetails[3]};$strTime;$strTime;$strTime;$strLevel');
            } else {
              logE(
                  '_enqueueAhMessage - Invalid message command: ${messageInfo.messageName}');
            }
            return;
          }
        } else {
          var messageDetails = messageInfo.messageName.split(';');
          if (messageDetails.length > 2) {
            notifyMainIsolatePlaylistRefresh(PlayerNotice.eAHDIRECTNOTICE.index,
                0, messageDetails.sublist(3).join(';'));
          } else {
            logE(
                '_enqueueAhMessage - Invalid message command: ${messageInfo.messageName}');
          }
          return;
        }

        final result = await _messageSyncService.enqueue(messageInfo);
        if (result.succeeded) {
          logI(
            'AHMessage sync completed: ${result.messageName}; downloaded: ${result.downloadedCount}; skipped: ${result.skippedCount}.',
            syncTag,
          );
        } else if (!result.cancelled) {
          logW(
            'AHMessage sync completed with failures: ${result.messageName}; failed: ${result.failedCount}; ${result.error ?? ''}',
            syncTag,
          );
        }
      }
    } catch (error, stackTrace) {
      logW('AHMessage enqueue failed: $error', syncTag);
      logD('AHMessage enqueue stack: $stackTrace', syncTag);
    }
  }

  void _enqueueTaskMessage(MessageInfo messageInfo) {
    unawaited(() async {
      try {
        final result = await _messageSyncService.enqueue(messageInfo);
        if (result.succeeded) {
          logI(
            'Queued AHMessage task completed: ${result.messageName}; downloaded: ${result.downloadedCount}; skipped: ${result.skippedCount}.',
            syncTag,
          );
        } else if (!result.cancelled) {
          logW(
            'Queued AHMessage task failed: ${result.messageName}; failed: ${result.failedCount}; ${result.error ?? ''}',
            syncTag,
          );
        }
      } catch (error, stackTrace) {
        logW('Failed to enqueue AHMessage task: $error', syncTag);
        logD('AHMessage task enqueue stack: $stackTrace', syncTag);
      }
    }());
  }

  void _requestContentSync() {
    _syncActionRequested = true;
    if (_syncActionScheduled || _disposed) {
      return;
    }
    _syncActionScheduled = true;
    Timer.run(() async {
      try {
        do {
          _syncActionRequested = false;
          await ContentSyncService().startSyncAction();
        } while (_syncActionRequested && !_disposed);
      } catch (error, stackTrace) {
        logW('CMS content sync start failed: $error', syncTag);
        logD('CMS content sync start stack: $stackTrace', syncTag);
      } finally {
        _syncActionScheduled = false;
      }
    });
  }

  void _notify(MessageWrapper message, GeneratedMessage? payload) {
    final handler = _handlers[message.command];
    if (handler != null) {
      try {
        handler(message, payload);
      } catch (error, stackTrace) {
        logW('CMS WebSocket command handler failed: $error', syncTag);
        logD('CMS WebSocket handler stack: $stackTrace', syncTag);
      }
    }
  }

  void _startHeartbeat(int generation) {
    _heartbeatTimer?.cancel();
    _heartbeatTimeoutTimer?.cancel();
    _lastHeartbeatAt = DateTime.now();
    _heartbeatTimer = Timer.periodic(heartbeatInterval, (_) {
      if (generation != _generation || _stopped || _disposed) {
        return;
      }
      try {
        sendHeartbeat(globalPlayer.strUniqueName, 'online');
      } catch (_) {
        unawaited(_handleDisconnect(generation));
      }
    });
    _heartbeatTimeoutTimer = Timer.periodic(const Duration(seconds: 1), (_) {
      if (generation != _generation || _stopped || _disposed) {
        return;
      }
      final lastHeartbeatAt = _lastHeartbeatAt;
      if (lastHeartbeatAt != null &&
          DateTime.now().difference(lastHeartbeatAt) >=
              heartbeatResponseTimeout) {
        unawaited(_handleDisconnect(generation));
      }
    });
  }

  Future<void> _handleDisconnect(int generation) async {
    if (generation != _generation) {
      return;
    }
    ++_generation;
    _connectFuture = null;
    _heartbeatTimer?.cancel();
    _heartbeatTimer = null;
    _heartbeatTimeoutTimer?.cancel();
    _heartbeatTimeoutTimer = null;
    final subscription = _subscription;
    _subscription = null;
    final channel = _channel;
    _channel = null;
    _publishState(CmsConnectionState.disconnected);
    if (!_stopped && !_disposed) {
      _scheduleReconnect();
    }
    unawaited(_cleanupConnection(subscription, channel));
  }

  void _scheduleReconnect() {
    if (_stopped || _disposed || _reconnectTimer != null || _channel != null) {
      return;
    }
    final maxAttempts = maxReconnectAttempts;
    if (maxAttempts != null && _reconnectAttempt >= maxAttempts) {
      _publishState(CmsConnectionState.failed);
      _stopped = true;
      return;
    }
    final exponentialDelay = initialReconnectDelay.inMilliseconds *
        (1 << min(_reconnectAttempt, 30));
    final delayMilliseconds = min(
      exponentialDelay,
      maxReconnectDelay.inMilliseconds,
    );
    _reconnectAttempt++;
    final jitter = reconnectJitter.inMilliseconds == 0
        ? 0
        : _random.nextInt(reconnectJitter.inMilliseconds + 1);
    _reconnectTimer = Timer(
      Duration(milliseconds: delayMilliseconds + jitter),
      () {
        _reconnectTimer = null;
        _publishState(CmsConnectionState.reconnecting);
        unawaited(connect());
      },
    );
  }

  Future<void> disconnect({bool reconnect = false}) async {
    _stopped = !reconnect;
    _reconnectTimer?.cancel();
    _reconnectTimer = null;
    _generation++;
    _connectFuture = null;
    _heartbeatTimer?.cancel();
    _heartbeatTimer = null;
    _heartbeatTimeoutTimer?.cancel();
    _heartbeatTimeoutTimer = null;
    final subscription = _subscription;
    _subscription = null;
    final channel = _channel;
    _channel = null;
    _publishState(CmsConnectionState.disconnected);
    if (reconnect && !_disposed && !_stopped) {
      _scheduleReconnect();
    }
    await _cleanupConnection(subscription, channel);
  }

  Future<void> _cleanupConnection(
    StreamSubscription<dynamic>? subscription,
    WebSocketChannel? channel,
  ) async {
    try {
      await subscription?.cancel().timeout(connectionTimeout);
    } on Object catch (error) {
      logW('CMS WebSocket subscription cleanup failed: ${error.runtimeType}',
          syncTag);
    }
    try {
      await channel?.sink.close().timeout(connectionTimeout);
    } on Object catch (error) {
      logW('CMS WebSocket channel cleanup failed: ${error.runtimeType}',
          syncTag);
    }
  }

  Future<void> dispose() async {
    if (_disposed) {
      return;
    }
    _disposed = true;
    PlayerTaskFile.clearMessageSyncEnqueuer(_taskMessageEnqueuer);
    await disconnect();
    await _messageSyncService.dispose();
    await _messages.close();
    await _connectionStates.close();
  }

  void _publishState(CmsConnectionState state) {
    _state = state;
    if (!_connectionStates.isClosed) {
      _connectionStates.add(state);
    }
  }

  Uri _buildUri() {
    if (AppGlobal.cmsUrl.isEmpty) {
      throw StateError('AppGlobal.cmsUrl is empty');
    }
    if (AppGlobal.cmsToken.isEmpty) {
      throw StateError('AppGlobal.cmsToken is empty');
    }
    final baseUri = Uri.parse(AppGlobal.cmsUrl);
    final scheme = switch (baseUri.scheme.toLowerCase()) {
      'http' => 'ws',
      'https' => 'wss',
      'ws' || 'wss' => baseUri.scheme.toLowerCase(),
      _ => throw StateError('Unsupported CMS URL scheme: ${baseUri.scheme}'),
    };
    final basePath = baseUri.path.replaceFirst(RegExp(r'/+$'), '');
    final query = <String, String>{
      ...baseUri.queryParameters,
      'uniqueName': globalPlayer.strUniqueName,
      'authentication-token': AppGlobal.cmsToken,
    };
    final uri = Uri(
      scheme: scheme,
      userInfo: baseUri.userInfo,
      host: baseUri.host,
      port: baseUri.port,
      path: '$basePath/ws',
      queryParameters: query,
    );
    if (uri.scheme != 'ws' && uri.scheme != 'wss') {
      throw StateError('Invalid WebSocket URI scheme: ${uri.scheme}');
    }
    return uri;
  }

  String _displayUri(Uri uri) {
    final port = uri.hasPort ? ':${uri.port}' : '';
    return '${uri.scheme}://${uri.host}$port${uri.path}';
  }

  String _describeError(Object error) {
    final text = error.toString();
    final sanitized = text.replaceAllMapped(
      RegExp(r'([?&]authentication-token=)[^&#\s]+'),
      (match) => '${match.group(1)}***',
    );
    return '${error.runtimeType}: $sanitized';
  }
}
