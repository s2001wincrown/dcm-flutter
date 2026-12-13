import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dcm/backend/app.dart';
import 'package:dcm/backend/constants.dart';
import 'package:dcm/backend/models/app_global.dart';
import 'package:dcm/backend/models/playitem.dart';
import 'package:dcm/backend/models/product_data.dart';
import 'package:dcm/backend/models/zone_data.dart';
import 'package:dcm/backend/models/zone_rect_data.dart';
import 'package:dcm/backend/net/player_task_file.dart';
import 'package:dcm/backend/services/ah_message_impl.dart';
import 'package:dcm/backend/services/ah_playlist_impl.dart';
import 'package:dcm/backend/services/app_skin_impl.dart';
import 'package:dcm/backend/services/channel_schedule_impl.dart';
import 'package:dcm/backend/services/content_file_impl.dart';
import 'package:dcm/backend/services/floating_player_impl.dart';
import 'package:dcm/backend/services/player_publish.dart';
import 'package:dcm/backend/services/player_zone_impl.dart';
import 'package:dcm/backend/services/schedulelist_impl.dart';
import 'package:dcm/backend/utils/extensions.dart';
import 'package:dcm/backend/utils/file_utils.dart';
import 'package:dcm/backend/utils/log_utils.dart';
import 'package:dcm/backend/utils/multi_screen_service.dart';
import 'package:dcm/backend/utils/platform_utils.dart';
import 'package:dcm/backend/utils/string_utils.dart';
import 'package:dcm/backend/utils/time_utils.dart';
import 'package:dcm/backend/utils/utils.dart';
import 'package:dcm/backend/xml_settings/dcmfile_Impl.dart';
import 'package:dcm/backend/xml_settings/eventfile_impl.dart';
import 'package:dcm/backend/xmlfile/inifile.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_libserialport/flutter_libserialport.dart';
import 'package:flutter_screenutil/flutter_screenutil.dart';
import 'package:intl/intl.dart';
import 'package:nativeapi/nativeapi.dart';
import 'package:path/path.dart' as path;
import 'package:worker_manager/worker_manager.dart';

class PlayerScreenProvider extends ChangeNotifier {
  static PlayerScreenProvider? _instance;
  static PlayerScreenProvider? get instance => _instance;

  PlayerScreenProvider() {
    _instance = this;
    _watchDisplayChanges();
  }

  int currentShowIndex = 0;
  int nextShowIndex = 0;
  Timer? _timer;
  Timer? _playingTimer;
  Timer? _syncPlayTimer;
  final List<PlayerZoneImpl> _playerZones = [];
  List<FloatingPlayerImpl>? _floatingPlayers;

  String? _strDCMFile;
  bool _bValidForPlay = false;
  bool _bScreenLayoutChanged = false;
  bool _bDisplayChanged = false;
  bool _bIsTouchScreen = false;
  bool _bIsSameSkin = false;
  bool _bIsSound = false;
  //Render rect
  Rect _rectPlayer = const Rect.fromLTWH(0, 0, 1920, 1080);
  //最近一次应用到窗口的矩形，避免重复设置导致窗口抖动
  Rect _appliedWindowRect = Rect.zero;

  //显示器热插拔监听
  int? _displayListenerId;
  StreamSubscription<MultiScreenEvent>? _displayEventSub;
  Timer? _displayChangeDebounce;
  String _displaySignature = '';

  int _nSerialControl = 0;

  SerialPort? _pSerialControl;

  int _nPushBtn = 0;
  int _btnEvent = 0;
  bool _bIsPlaying = false;
  bool _bDBClickClose = false;
  bool _bPlayConti = true;
  bool _bIsPause = false;
  bool _bNeedPause = false;
  bool _bNeedRefresh = false;
  int _msgNeedRefresh = cINTMIN;

  String _strTextPath = '';
  String _strBKMusic = '';

  //late 字段只在特定启动路径上被赋值（如 CMS 不可达时 playImm 走 startTimer
  //分支），后续读取会抛 LateInitializationError 并让 OnTimer 陷入异常死循环，
  //界面永远得不到刷新（表现为整屏黑屏）。一律声明时给默认值兜底。
  DateTime _dwSecondTime = DateTime.now();
  DateTime _dwVideoPause = DateTime.now();
  DateTime? _dwLatestUDP;

  int _needBackToSchedule = 0;
  int? _pausedPlaylistProduct;

  bool _bReloadSchedule = false;
  bool _bIsTimeForRefresh = false;
  bool _bIsTimeForStopAH = false;
  bool _bIsTimeForPlayAH = false;
  bool _bIsTimeForNextPlaylist = false;
  bool _bIsTimeForNextGroup = false;
  bool _bNeedPlayNextProduct = false;
  int _isNeedBackToSchedule = 0;
  bool _bIsLoading = false;
  bool _needNotifyListeners = false;

  bool _bIsPushFile = false;

  final String _strSerialCommand = '';

  int _dwUSBImport = 0;
  int _nResetZoneThread = 0;
  int _nTotalZoneThread = 0;

  DateTime _dwStartTime = DateTime.now();
  DateTime _dwFirstTime = DateTime.now();

  int _nCurrProduct = 0;
  int _lVideoStatus = 0;
  int _lTVChannel = -1;

  bool _pollInProgress = false;

  void setPlayFile(String playFile) {
    _strDCMFile = playFile;
  }

  List<PlayerZoneImpl> getPlayerZones() => _playerZones;
  List<PlayerZoneImpl> getPlayingZones() =>
      _playerZones.where((element) => element.getZone() > -1).toList();

  Future<void> addFloatingPlayer(FloatingPlayerImpl player) async {
    _floatingPlayers ??= [];
    if (_floatingPlayers!.contains(player)) {
      logW('addFloatingPlayer - Already registered.');
      return;
    }

    player.setOnStateChanged(notifyListeners);
    player.onBackToSchedule ??=
        (int wParam, int lParam) => requestBackToSchedule(wParam, lParam);
    _floatingPlayers!.add(player);

    player.start();
  }

  Future<void> removeFloatingPlayer(FloatingPlayerImpl player) async {
    if (_floatingPlayers?.remove(player) ?? false) {
      await player.release();
    }
  }

  PlayerZoneImpl? getPlayerZone(int zone) {
    for (var playerZoneImpl in _playerZones) {
      if (playerZoneImpl.getZone() == zone) {
        return playerZoneImpl;
      }
    }

    return null;
  }

  List<PlayerZoneImpl>? getContentListPlayerZones(int zone) {
    PlayerZoneImpl? playerZoneImpl = getPlayerZone(zone);
    if (playerZoneImpl != null &&
        playerZoneImpl.getContentListPlayer() != null) {
      return playerZoneImpl.getContentListPlayer()!.players;
    }

    return null;
  }

  Future<void> playImm() async {
    if (isBlank(_strDCMFile)) {
      _readyForPlay();
    } else {
      if (loadCatalogue(_strDCMFile!, true)) {
        if (!ScheduleList().isCatalogueCanPlay()) {
          _bValidForPlay = false;
        }
      }
      if (_bValidForPlay) {
        await initZoneThread();
      }
    }

    if (!_bValidForPlay) {
      playSkin.loadSkins(0, 'No Frame and No Button', 0);
      Rect rectMonitor = playSkin.monitorRect;
      /*MoveWindow(rectMonitor);
      SetWindowPos(
          null,
          rectMonitor.left,
          rectMonitor.top,
          rectMonitor.Width(),
          rectMonitor.Height(),
          SWP_NOACTIVATE | SWP_NOREPOSITION); //SWP_NOMOVE |*/
      logI(
          'No content to play: $_strDCMFile, rectMonitor: (${rectMonitor.width} x ${rectMonitor.height}).');
      startTimer();
    } else {
      ScheduleList().writePlaylistLog();

      String strPlayStart = path.join(App().dataPath, 'playstart.txt');
      if (await File(strPlayStart).exists()) sendSerialFile(strPlayStart);

      //LoadExtendPrograms();

      _dwStartTime = DateTime.now();
      _dwFirstTime = DateTime.now();
      stopTimer();
      startPlayingTimer();
    }
  }

  void startTimer() {
    //_timer
    if (_timer != null) return;

    _timer = Timer.periodic(const Duration(milliseconds: 10000), (timer) {
      ScheduleList().loadSchedule();
      playImm();
    });
  }

  void stopTimer() {
    // Cancel the timer
    _timer?.cancel();
    _timer = null;
  }

  void startPlayingTimer() {
    // Cancel any pending timer event
    _playingTimer?.cancel();

    _playingTimer =
        Timer.periodic(const Duration(milliseconds: cPLAYINGDURATION), (timer) {
      _zoneStatusCheck();
    });
  }

  void stopPlayingTimer() {
    // Cancel the timer
    _playingTimer?.cancel();
    _playingTimer = null;
  }

  void playAll() {
    resetFirstFinished();
    _bIsPlaying = true;
    _bPlayConti = true;

    playProduct(ScheduleList().getPlayProduct(), true);
  }

  void stopPlay() {
    //_pProductData = null;
    deleteZoneThread(0);
    deleteMessageThreadByOutput(cINTMIN);

    //killPPProcess();
  }

  Future<void> _zoneStatusCheck() async {
    if (_pollInProgress) {
      logW(
          'PlayerScreenProvider - _zoneStatusCheck - Zone play status check InProgress');
      return;
    }
    _pollInProgress = true;
    try {
      await _onTimer();
    } finally {
      _pollInProgress = false;
    }
  }

  Future<void> _onTimer() async {
    //_needNotifyListeners = false;
    /*logD(
        'PlayerScreenProvider - OnTimer - _bValidForPlay: $_bValidForPlay; _bIsPlaying: \'$_bIsPlaying\'');*/
    if (!_bValidForPlay) {
      stopPlayingTimer();
      playImm();
      return;
    }

    try {
      if (_lVideoStatus == 1) {
        videoStatusControl(_lVideoStatus);
        _dwVideoPause = DateTime.now();
        return;
      } else if (_lVideoStatus == 2) {
        videoStatusControl(_lVideoStatus);
        _lVideoStatus = 0;
        return;
      }
      if (_lTVChannel > -1) {
        ScheduleList().changeTVChannel(_lTVChannel);
        tvChannelControl(_lTVChannel);
        _lTVChannel = -1;
        return;
      }

      if (_bNeedRefresh) {
        _bNeedRefresh = false;
        _bIsPause = false;
        reloadSchedule();
        AHPlayList.resetDefaultMessage();
        //UDPNotify(0);
        return;
      }
      if (_bIsPause) {
        saveStatusAndPause();
        isTimeForAHMessage(DateTime.now());
        return;
      }

      if (_bNeedPause) {
        _bNeedPause = false;
        _bIsPause = true;
        stopNotQuit();
        return;
      }

      if (App().playTimeForDemo != null) {
        if (DateTime.now().difference(_dwStartTime).inMinutes >
            App().playTimeForDemo!) {
          stopAll();
          /*EndDialog(IDOK);
          String strMessage;
          strMessage.Format(getStringByID(IDS_STOP_MESSAGE) +'\n' + getStringByID(IDS_STOP_MESSAGE2), App().playTimeForDemo / 60);
          MessageBox(strMessage, APP_TITLE, MB_OK);*/
          return;
        }
      }

      //if (playBtnEvent()) return;

      //if (hideTouchScreen()) return;

      if (_isNeedBackToSchedule > 0) {
        backToSchedule();
        return;
      }

      if (_bNeedPlayNextProduct) {
        _bNeedPlayNextProduct = false;
        /*if (_btnEvent > 0) {
          InitHookProc();
          DBClickRoute();
        }*/

        playNextProduct();
        return;
      }
      /*if (!_bIsLoading && _btnEvent > 0) {
        DBClickRoute(false);
      }*/

      int nFlag = -1;
      if (ScheduleList().isDCMFilePlay() && (_btnEvent == 0)) {
        //not Preview mode
        DateTime dtCurr = DateTime.now();
        if (_bIsPlaying && ScheduleList().isTimeForStop(dtCurr)) {
          logD(
              'ScheduleList().IsTimeForStop ${DateFormat('yyyy-MM-dd HH:mm:ss').format(dtCurr)}.');
          if (isNormalCut()) {
            stopNotQuit();
            _bIsPlaying = false;
            return;
          } else {
            _bIsTimeForRefresh = true;
            ScheduleList().setPlaylistLog();
          }
        } else if (_bIsPlaying && ScheduleList().isTimeForPlayNextEvent()) {
          if (isNormalCut()) {
            stopNotQuit();
            resetFirstFinished();
            //_nCurrProduct = 0;
            stopPlayingTimer();
            playNextProduct();
            return;
          } else {
            //_bIsTimeForRefresh = true;
            _bIsTimeForNextPlaylist = true;
          }
        } else if (_bIsPlaying &&
            isTimeToCut() &&
            ScheduleList().isTimeForPlayNextGroup()) {
          //_bIsTimeForRefresh = true;
          //ScheduleList().SetPlaylistLog();
          _bIsTimeForNextGroup = true;
        }

        var result = ScheduleList().isTimeForLoad(dtCurr, nFlag);
        if (result.status || (!_bValidForPlay)) {
          nFlag = result.nFlag!;
          if (!_bIsPlaying || (isNormalCut() && !isDurationCut())) {
            logD(
                'PlayerScreenProvider - OnTimer - ScheduleList().IsTimeForLoad - IsTimeForPlayAH; _bIsPlaying: \'$_bIsPlaying\'');
            stopNotQuit();
            _bValidForPlay = false;
            var playResult = ScheduleList().playFileList();
            if (!playResult.status) {
              return;
            }

            if (!loadCatalogue(playResult.strDCMFile!)) {
              stopNotQuit();
              return;
            }
            _bValidForPlay = true;
          } else if (isTimeToCut()) {
            if (nFlag == 1) {
              _bIsTimeForPlayAH = true;
              logD('PlayerScreenProvider - OnTimer IsTimeForPlayAH');
            } else if (nFlag == 0) {
              _bIsTimeForStopAH = true;
              logD('PlayerScreenProvider - OnTimer IsTimeForStopAH');
            } else {
              _bIsTimeForRefresh = true;
            }
          } else {
            if (nFlag == 0) {
              _bIsTimeForStopAH = true;
            } else {
              logD(
                  'PlayerScreenProvider - OnTimer - ScheduleList().IsTimeForLoad - IsTimeForPlayAH');
              stopNotQuit();
              _bValidForPlay = false;
              var playResult = ScheduleList().playFileList();
              if (!playResult.status) {
                return;
              }

              if (!loadCatalogue(playResult.strDCMFile!)) {
                stopNotQuit();
                return;
              }
              _bValidForPlay = true;
            }
          }
        }

        if (!_bIsPause) {
          if (!_bIsPlaying && _bValidForPlay) {
            if (ScheduleList().isTimeForPlay(dtCurr)) {
              playAll();
            }
            return;
          }
        }
      } else {
        if (!_bIsPlaying && _bValidForPlay) {
          playAll();
          return;
        }
      }

      if (_bIsPlaying) {
        //logD('PlayerScreenProvider - OnTimer Start zoneThreadCheck');
        bool bSaveState = zoneThreadCheck(_nTotalZoneThread);

        DateTime dtCurr = DateTime.now();
        if (bSaveState) {
          // && !_bIsTimeForStopAH) || (bSaveState && _bIsTimeForPlayAH && ScheduleList().IsPlayingEpisode()))
          if (AppGlobal.processAHConflict == 1) {
            _bIsTimeForPlayAH = ScheduleList().isTimeForPlayEpisode(dtCurr);
          }
          //SaveState(true);
          ScheduleList().saveState();
        }

        isTimeForAHMessage(dtCurr);

        await changePlaylist();
        if (_needNotifyListeners) {
          _needNotifyListeners = false;
          Future.delayed(const Duration(milliseconds: 50), () {
            notifyListeners();
          });
        }
      }
    } catch (e) {
      _bReloadSchedule = false;
      _bIsTimeForRefresh = false;
      _bIsTimeForStopAH = false;
      _bIsTimeForPlayAH = false;
      _bIsTimeForNextPlaylist = false;
      _bIsTimeForNextGroup = false;
      logD('PlayerScreenProvider - OnTimer catch Exception: $e');
      //异常路径也要消费已积累的 UI 刷新请求：zoneThreadCheck 等在抛异常前
      //设置的 _needNotifyListeners 如果不消费，界面将永远停止重建（全黑）。
      if (_needNotifyListeners) {
        _needNotifyListeners = false;
        notifyListeners();
      }
    }
  }

  bool zoneThreadCheck(int nTotalZone) {
    double rtPos = 0;
    bool bSaveState = false;

    DateTime dwSecondTime = DateTime.now();
    //for (i=0; i<nTotalZone; i++)
    bool bNeedSelectedProduct = false;
    PlayerZoneImpl? pThread;
    for (var pThread0 in _playerZones) {
      if (pThread0.getZone() > -1) {
        if (pThread0.isPlaying() && pThread0.isWantStop()) {
          //::PostMessage(pThread0.GetPlayerHWnd(), WM_INFORM_STOP, 0, 0);
          logD(
              'PlayerScreenProvider - zoneThreadCheck, Zone: ${pThread0.getZone()} want to stop, Current TID $pid.');
          _needNotifyListeners = true;
          continue;
        } else if (!pThread0.isPlaying() && !pThread0.isWantStop()) {
          bNeedSelectedProduct = true;
          //::PostMessage(pThread0.GetPlayerHWnd(), WM_INFORM_PLAY, 0, 0);
          logD(
              'PlayerScreenProvider - zoneThreadCheck, Zone: ${pThread0.getZone()} try to play, Current TID $pid.');
          _needNotifyListeners = true;
          continue;
        }

        if (pThread0.hasContent(cTHUMBVIEWTYPE)) {
          pThread = pThread0;
        }

        double rtCurrPos1 = dwSecondTime
            .difference(pThread0.getStartPlayTime())
            .inMilliseconds
            .toDouble();
        var result = pThread0.getCurrentPosition();
        if (!result.status) {
          rtPos = rtCurrPos1 / Duration.millisecondsPerSecond;
        } else {
          rtPos = result.rtPosition!;
          if (rtCurrPos1 > 0 && rtPos < cEPSILON) {
            rtPos = rtCurrPos1 / Duration.millisecondsPerSecond;
          }
        }

        PlayFinish nFinish = PlayFinish.eNOTFINISH;
        //pThread0.SetContentFinished(false);
        var pfResult = pThread0.isPlayerFinish(rtPos, nFinish);
        nFinish = pfResult.nFinish ?? nFinish;
        /*logD(
            'PlayerScreenProvider - zoneThreadCheck, Zone: ${pThread0.getZone()}, rtPos: $rtPos, rtCurrPos1: $rtCurrPos1, pfResult: ${pfResult.status} - ${pfResult.nFinish}.');*/
        if (pfResult.status) {
          logD(
              'PlayerScreenProvider - zoneThreadCheck, Zone: ${pThread0.getZone()}, rtPos: $rtPos, rtCurrPos1: $rtCurrPos1, pfResult: ${pfResult.status} - ${pfResult.nFinish}.');
          pThread0.setPlayingDuration(rtPos);
          pThread0.setStartPlayTime(DateTime.now());
          //pThread0.SetFirstFinished();
          pThread0.setZoneFinish(true);
          pThread0.setContentFinished(true);
          bSaveState = true;
          if (pThread0.getPlayingLine() - pThread0.getPlayingDuration() <
              cPLAYINGINTERVAL) {
            pThread0.setFirstFinished();
          }
        } else {
          if (nFinish == PlayFinish.eCONTENTFINISH) {
            logD(
                'PlayerScreenProvider - zoneThreadCheck, Zone: ${pThread0.getZone()}, rtPos: $rtPos, rtCurrPos1: $rtCurrPos1, pfResult: ${pfResult.status} - ${pfResult.nFinish}.');
            bSaveState = true;
          }

          pThread0.setContentFinished(nFinish == PlayFinish.eCONTENTFINISH);
        }
      }
    }

    if (bNeedSelectedProduct &&
        pThread != null &&
        playSkin.highlightFocusBtn &&
        playSkin.dcmFile.isEmpty) {
      _needNotifyListeners = true;
      //notifyListeners();
      //::PostMessage(pThread.GetPlayerHWnd(), WM_INFORM_PLAY, 2, 0);
    }

    return bSaveState;
  }

  void saveStatusAndPause() {
    if (_bIsPlaying) {
      //HideAllZones();
      ScheduleList().saveState();
      stopNotQuit();
    }
  }

  //play Emergency Message
  Future<void> isTimeForAHMessage(DateTime dtCurr) async {
    if (!App().showAHMessage) {
      return;
    }

    if (_msgNeedRefresh == cINTMAX) {
      _msgNeedRefresh = cINTMIN;
      deleteMessageThreadByOutput(cINTMIN);
      resumePlaylist();
      _needNotifyListeners = true;
    } else if (_msgNeedRefresh >= cWORDMAX) {
      int nLayer = fHIWORD(_msgNeedRefresh);
      _msgNeedRefresh = cINTMIN;
      deleteMessageThreadByLayer(nLayer);
      resumePlaylist();
      _needNotifyListeners = true;
    } else if (_msgNeedRefresh != cINTMIN) {
      int nOutput = _msgNeedRefresh;
      _msgNeedRefresh = cINTMIN;
      await loadMessageThread(nOutput);
      _needNotifyListeners = true;
    }

    int nOutput = cINTMIN;
    int nRet = ScheduleList().isTimeForStopMessage(dtCurr, nOutput);
    if (nRet == 0) {
      deleteMessageThreadByOutput(nOutput);
      resumePlaylist();
      _needNotifyListeners = true;

      return;
    } else if (nRet == 2) {
      await loadMessageThread(nOutput);
      tryStopPlaylist(nOutput);
      _needNotifyListeners = true;
    }

    nOutput = cINTMIN;
    if ((nOutput = await ScheduleList().isTimeForMessage(dtCurr)) != cINTMIN) {
      await createMessageThread(nOutput);
      tryStopPlaylist(nOutput);
      _needNotifyListeners = true;
    }

    nOutput = cINTMIN;
    if ((nOutput = await ScheduleList().isTimeForLoadMessage(dtCurr)) !=
        cINTMIN) {
      await loadMessageThread(nOutput);
      tryStopPlaylist(nOutput);
      _needNotifyListeners = true;
    }
  }

  void resumePlaylist() {
    if (_bIsPause) {
      final pausedProduct = _pausedPlaylistProduct;
      if (pausedProduct != null) {
        ScheduleList().setPlayProduct(pausedProduct);
        _nCurrProduct = pausedProduct;
        _pausedPlaylistProduct = null;
      }
      _needBackToSchedule = 1;
      _bIsPause = false;
    }
  }

  void tryStopPlaylist([int nOutput = -1]) {
    if (ScheduleList().messageList.isStopPlaylist(nOutput)) {
      _pausedPlaylistProduct ??= ScheduleList().getPlayProduct();
      _bIsPause = true;
    }
  }

  List<Future<void>> adjustPlayRect(ProductData pProductData) {
    //logI('PlayerScreenProvider - LoadCatalogue Step: %d, Current TID $pid.', 1, GetCurrentThreadId());
    //MatchZoneThread(nTotalZone);
    final zoneInitFutures = matchZoneThreadByProduct(pProductData);
    //logI('PlayerScreenProvider - LoadCatalogue Step: %d, Current TID $pid.', 2, GetCurrentThreadId());
    if (_bScreenLayoutChanged) {
      _bScreenLayoutChanged = false;
      //StopPlayer();
      hideAllZones();

      //ChangeMessageRect();
      //ChangeMessageRgn(nOutput);
      //ChangePlayerRgn();
      //changeFrameRgn();
      //DigitalSignageScreen.refresh;
    }

    return zoneInitFutures;
  }

  void resetFirstFinished() {
    for (var pThread0 in _playerZones) {
      pThread0.setZoneFinish(false);
      pThread0.setFirstFinished(false);
      pThread0.setContentFinished(false);
    }
  }

  bool isProductFinished() {
    for (var pThread0 in _playerZones) {
      if (pThread0.getZone() > -1) {
        if (!pThread0.isFirstFinished()) {
          return false;
        }
      }
    }

    return true;
  }

  bool isContentFinished() {
    bool bFinished = true;
    for (var pThread0 in _playerZones) {
      if (pThread0.getZone() > -1) {
        if (!pThread0.isContentFinished()) {
          bFinished = false;
          break;
        }
      }
    }

    return bFinished;
  }

  Future<void> changePlaylist() async {
    bool bIsPlayingEpisode = ScheduleList().isPlayingEpisode();
    //int nTotalZone = ScheduleList().getTotalZones();
    if (!isProductFinished()) //Product not finish
    {
      /*if (DateTime.now().difference(_dwSecondTime).inMilliseconds > 1800000) {
        _dwSecondTime = DateTime.now();
        int  nMemStatus = 0; 
        WriteMemoryLog(nMemStatus);
      }*/
      if ((_bReloadSchedule ||
              _bIsTimeForRefresh ||
              _bIsTimeForStopAH ||
              _bIsTimeForPlayAH ||
              _bIsTimeForNextPlaylist ||
              _bIsTimeForNextGroup) &&
          isContentFinished()) {
        // Content is finish
        if (_bReloadSchedule) {
          if (!(ScheduleList().isAHPlaylist() && _bIsTimeForNextPlaylist)) {
            bool bIsAH = false;
            if (!_bIsTimeForPlayAH) {
              bIsAH = bIsPlayingEpisode;
            }
            ScheduleList().incrementContentListIndex(bIsAH);
          }

          logD('start ReloadSchedule, Current TID: $pid.');
          reloadSchedule(false);
        } else if (_bIsTimeForNextPlaylist) {
          if (!ScheduleList().isAHPlaylist()) {
            bool bIsAH = false;
            if (!_bIsTimeForPlayAH) {
              bIsAH = bIsPlayingEpisode;
            }
            ScheduleList().incrementContentListIndex(bIsAH);
          }

          logD('start play next playlist, Current TID: $pid.');
          playNextPlaylist();
        } else if (_bIsTimeForStopAH) {
          logD('stop playing Nomal Ad-hoc, Current TID: $pid.');
          _bValidForPlay = false;
          if (ScheduleList().isWaitForPlayAH()) {
            if (AppGlobal.processAHConflict == 0) {
              DateTime dtAH = DateTime.now();
              ScheduleList().adjustAHTime(dtAH);
            }

            var ahResult = ScheduleList().startPlayAHItem();
            if (ahResult.status) {
              if (loadCatalogue(ahResult.strDCMFile!)) {
                _bValidForPlay = true;
                playProduct(0, true);
              }
            }
          } else {
            var playResult = ScheduleList().returnPlayNormalItem();
            if (playResult.status) {
              if (loadCatalogue(playResult.strDCMFile!)) {
                ScheduleList().setLoadedState(true);
                _bValidForPlay = true;
                playProduct(ScheduleList().getPlayProduct(false), true);
              }
            }
          }
        } else if (_bIsTimeForPlayAH && !_bIsTimeForStopAH) {
          logD('Start playing Nomal Ad-hoc, Current TID: $pid.');
          ScheduleList().incrementContentListIndex(false);
          ScheduleList().saveState();

          if (AppGlobal.processAHConflict == 0) {
            DateTime dtAH = DateTime.now();
            ScheduleList().adjustAHTime(dtAH);
          }

          _bValidForPlay = false;
          var ahResult = ScheduleList().startPlayAHItem();
          if (ahResult.status) {
            if (loadCatalogue(ahResult.strDCMFile!)) {
              _bValidForPlay = true;
              playProduct(0, true);
            }
          }
        } else if (_bIsTimeForNextGroup) {
          logD('start playing next group, Current TID: $pid.');
          _bValidForPlay = false;
          var playResult = ScheduleList().playNextGroup();
          if (playResult.status) {
            if (loadCatalogue(playResult.strDCMFile!)) {
              _bValidForPlay = true;
              ScheduleList().setLoadedState(false);
              playProduct(0, true);
            }
          }
        } else if (_bIsTimeForRefresh) {
          logD('start refresh playlist, Current TID: $pid.');
          ScheduleList().incrementContentListIndex(bIsPlayingEpisode);
          ScheduleList().saveState();

          if (AppGlobal.processAHConflict == 0) {
            DateTime dtAH = DateTime.now();
            ScheduleList().adjustAHTime(dtAH);
          }

          _bValidForPlay = false;
          var playResult = ScheduleList().playFileList();
          if (playResult.status) {
            if (loadCatalogue(playResult.strDCMFile!)) {
              _bValidForPlay = true;
              ScheduleList().setLoadedState(true);
              playProduct(ScheduleList().getPlayProduct(), true);
            }
          }
        }
        logD(
            '''PlayerScreenProvider - ChangePlaylist before, Reload Schedule: $_bReloadSchedule; Time for Refresh: $_bIsTimeForRefresh; Time for Stop ad-hoc: $_bIsTimeForStopAH;
                      Time for Play ad-hoc: $_bIsTimeForPlayAH; Time for play next playlist: $_bIsTimeForNextPlaylist; time for play next group: $_bIsTimeForNextGroup; Current TID: $pid.''');
        _bReloadSchedule = false;
        _bIsTimeForRefresh = false;
        _bIsTimeForStopAH = false;
        _bIsTimeForPlayAH = false;
        _bIsTimeForNextPlaylist = false;
        _bIsTimeForNextGroup = false;
        logD(
            '''PlayerScreenProvider - ChangePlaylist After, Reload Schedule: $_bReloadSchedule; Time for Refresh: $_bIsTimeForRefresh; Time for Stop ad-hoc: $_bIsTimeForStopAH;
                      Time for Play ad-hoc: $_bIsTimeForPlayAH; Time for play next playlist: $_bIsTimeForNextPlaylist; time for play next group: $_bIsTimeForNextGroup; Current TID: $pid.''');
      } else {
        // Play next content in contentlist or replay zone content
        await playNextContent();
      }
    } else {
      //Product finished
      logD(
          '''Catalogue:'$_strDCMFile'; Procduct '${ScheduleList().getPlayProduct()}' playback finished! Current TID: '$pid'.''');
      resetFirstFinished();
      if (_bPlayConti) {
        // Playlist playback
        logD('start play next product, Current TID: $pid!');
        if (ScheduleList().isDCMFilePlay() || isNormalCut()) {
          //Preview mode for DCMFile
          playNextProduct();
        } else {
          //other mode(Playlist mode)
          if (_bReloadSchedule) {
            if (!((ScheduleList().isAHPlaylist() && _bIsTimeForNextPlaylist) ||
                (!ScheduleList().isAHPlaylist() && _bIsTimeForStopAH))) {
              bool bIsAH = false;
              if (!_bIsTimeForPlayAH) {
                bIsAH = bIsPlayingEpisode;
              }
              ScheduleList().playNextProduct(bIsAH);
            }

            logD('start ReloadSchedule, Current TID: $pid.');
            reloadSchedule();
          } else if (_bIsTimeForNextPlaylist) {
            if (!ScheduleList().isAHPlaylist()) {
              if (!_bIsTimeForStopAH) {
                bool bIsAH = false;
                if (!_bIsTimeForPlayAH) {
                  bIsAH = bIsPlayingEpisode;
                }
                ScheduleList().playNextProduct(bIsAH);
              }
            }

            logD('start playing next playlist, Current TID: $pid.');
            playNextPlaylist();
          } else if (_bIsTimeForStopAH) {
            logD('stop playing Nomal Ad-hoc, Current TID: $pid.');
            _bValidForPlay = false;
            if (ScheduleList().isWaitForPlayAH()) {
              if (AppGlobal.processAHConflict == 0) {
                DateTime dtAH = DateTime.now();
                ScheduleList().adjustAHTime(dtAH);
              }

              var ahResult = ScheduleList().startPlayAHItem();
              if (ahResult.status) {
                if (loadCatalogue(ahResult.strDCMFile!)) {
                  _bValidForPlay = true;
                  playProduct(0, true);
                }
              }
            } else {
              var playResult = ScheduleList().returnPlayNormalItem();
              if (playResult.status) {
                if (loadCatalogue(playResult.strDCMFile!)) {
                  _bValidForPlay = true;
                  ScheduleList().setLoadedState(true);
                  playProduct(ScheduleList().getPlayProduct(false), true);
                }
              }
            }
          } else if (_bIsTimeForPlayAH && !_bIsTimeForStopAH) {
            logD('start playing Nomal Ad-hoc, Current TID: $pid.');
            ScheduleList().playNextProduct(false);
            ScheduleList().saveState(); //add by john 3/3

            if (AppGlobal.processAHConflict == 0) {
              DateTime dtAH = DateTime.now();
              ScheduleList().adjustAHTime(dtAH);
            }

            _bValidForPlay = false;
            var ahResult = ScheduleList().startPlayAHItem();
            if (ahResult.status) {
              if (loadCatalogue(ahResult.strDCMFile!)) {
                _bValidForPlay = true;
                playProduct(0, true);
              }
            }
          } else if (_bIsTimeForNextGroup) {
            logD('start playing next group, Current TID: $pid.');
            _bValidForPlay = false;
            var playResult = ScheduleList().playNextGroup();
            if (playResult.status) {
              if (loadCatalogue(playResult.strDCMFile!)) {
                _bValidForPlay = true;
                ScheduleList().setLoadedState(false);
                playProduct(0, true);
              }
            }
          } else if (_bIsTimeForRefresh) {
            logD('start Refresh playlist, Current TID: $pid.');
            ScheduleList().playNextProduct(bIsPlayingEpisode); //add by john 3/3
            ScheduleList().saveState(); //add by john 3/3

            if (AppGlobal.processAHConflict == 0) {
              DateTime dtAH = DateTime.now();
              ScheduleList().adjustAHTime(dtAH);
            }

            _bValidForPlay = false;
            var playResult = ScheduleList().playFileList();
            if (playResult.status) {
              if (loadCatalogue(playResult.strDCMFile!)) {
                _bValidForPlay = true;
                ScheduleList().setLoadedState(true);
                playProduct(ScheduleList().getPlayProduct(), true);
              }
            }
          } else {
            playNextProduct();
          }
        }

        logD(
            '''PlayerScreenProvider - ChangePlaylist before, Reload Schedule: $_bReloadSchedule; Time for Refresh: $_bIsTimeForRefresh; Time for Stop ad-hoc: $_bIsTimeForStopAH;
                      Time for Play ad-hoc: $_bIsTimeForPlayAH; Time for play next playlist: $_bIsTimeForNextPlaylist;
                      time for play next group: $_bIsTimeForNextGroup; Current TID: $pid.''');

        _bReloadSchedule = false;
        _bIsTimeForRefresh = false;
        _bIsTimeForStopAH = false;
        _bIsTimeForPlayAH = false;
        _bIsTimeForNextPlaylist = false;
        _bIsTimeForNextGroup = false;

        logD(
            '''PlayerScreenProvider - ChangePlaylist after, Reload Schedule: $_bReloadSchedule; Time for Refresh: $_bIsTimeForRefresh; Time for Stop ad-hoc: $_bIsTimeForStopAH;
                      Time for Play ad-hoc: $_bIsTimeForPlayAH; Time for play next playlist: $_bIsTimeForNextPlaylist;
                      time for play next group: $_bIsTimeForNextGroup; Current TID: $pid.''');
      } else {
        //touch screen click - play finish, return to playlist
        logD(
            'PlayerScreenProvider - ChangePlaylist after, _dwLatestUDP: ${_dwLatestUDP != null ? DateFormat('yyyy-MM-dd HH:mm:ss').format(_dwLatestUDP!) : 'null'}; _nEventTimeout: ${AppGlobal.eventTimeout}.');
        if ((_dwLatestUDP == null && AppGlobal.eventTimeout == 0) ||
            (_dwLatestUDP != null ||
                (DateTime.now().difference(_dwLatestUDP!).inMilliseconds >
                    AppGlobal.eventTimeout * 1000))) {
          _bPlayConti = true;
          backToSchedule();
        } else {
          playNextProduct();
        }
      } //
    } // Product Finished
  }

  void hideAllZones() {
    for (var pThread in _playerZones) {
      pThread.setZoneFinish(false);
      pThread.setFirstFinished(false);
      /*pThread.canBeVisible(false);
      HWND hwnd = (pThread).GetPlayerHWnd();
      if (hwnd != null)
      {
        ::ShowWindow(hwnd, SW_HIDE);
      }*/
    }
  }

  void playProduct(int nIndex, [bool bStart = false]) {
    // 保持同步签名，内部异步执行：等所有播放区 initZone() 完成后再决策
    // play()/rePlay() 并刷新 UI，避免渲染出黑屏容器且通知被吞掉。
    //whenComplete 兜底：_playProduct 是 fire-and-forget 的，任何未捕获异常
    //都不允许把 _bIsLoading 卡死、把 UI 通知吞掉（画面冻结/黑屏）。
    //正常完成时此处重复复位是幂等的。
    unawaited(_playProduct(nIndex, bStart).whenComplete(() {
      _bIsLoading = false;
      _needNotifyListeners = false;
      notifyListeners();
    }).catchError((Object e, StackTrace s) {
      logE('PlayerScreenProvider - playProduct failed: $e', e, s);
    }));
  }

  Future<void> _playProduct(int nIndex, [bool bStart = false]) async {
    logD(
        'PlayerScreenProvider - PlayProduct - Play Product: $nIndex; ${PlatformUtils().getMemoryLog()}.');
    //ContentMgr.Cleanup();
    int nStatus = 0;
    if (nStatus == 1) {
      _nResetZoneThread = (_nResetZoneThread > 1 ? _nResetZoneThread : 1);
    } else if (nStatus == 2) {
      _bIsPause = true;
      return;
    }

    //logD(' PlayerScreenProvider - PlayProduct step 1 Play Product %d, TID $pid.', nIndex, GetCurrentThreadId());
    _nCurrProduct = nIndex;
    ScheduleList().setPlayProduct(nIndex);

    ProductData? pProductData = ScheduleList().getProductData(nIndex);
    ScheduleList().initPlaylistZone(pProductData);
    //logD(' PlayerScreenProvider - PlayProduct step 2 Play Product %d, TID $pid.', nIndex, GetCurrentThreadId());

    //logD('PlayerScreenProvider - PlayProduct Stop Timer Event %d!!!', GetCurrentThreadId());
    int nTotalZones = ScheduleList().getTotalZones();
    if (pProductData == null || nTotalZones < 1 || nTotalZones > 10000) {
      _bNeedPlayNextProduct = true;
      return;
    }

    if (!DCMFileImpl.isProductValidForPlay(
        pProductData, ScheduleList().getCurrCompany())) {
      _bNeedPlayNextProduct = true;
      return;
    }

    final zoneInitFutures = adjustPlayRect(pProductData);
    if (_nTotalZoneThread < 1) {
      _bNeedPlayNextProduct = true;
      return;
    }

    _bIsLoading = true;
    //stopPlayingTimer();

    // 等所有播放区 initZone() 完成后再进入播放判定循环：
    // play()/rePlay() 依据真实的 isPlaying()/isZoneFinish() 状态决策；
    // initZone 的 finally 不会再覆盖这里设置的播放标志；
    // 尾部 notifyListeners() 触发时播放区已可渲染，首帧不再黑屏。
    // 看门狗：个别 Zone 的 initZone 若因底层媒体命令无响应而挂起，
    // 不能让整个 playProduct 永久停滞（否则 _bIsLoading 卡死、UI 永不
    // 重建导致黑屏）。超时/异常后继续推进播放流程并刷新 UI。
    try {
      await Future.wait(zoneInitFutures)
          .timeout(const Duration(seconds: 30));
    } catch (error, stackTrace) {
      logE('PlayerScreenProvider - playProduct zone init wait failed: $error',
          error, stackTrace);
    }

    //::SetCursorPos(GetSystemMetrics(SM_CXSCREEN)+10000, GetSystemMetrics(SM_CYSCREEN)+10000);
    dcmShowCursor(false);

    int nTransparentZones =
        pProductData.getZoneCount(ZoneEffectType.contentAlpha);
    deleteMessageThread(cTRANSPARENTZONETYPE + nTransparentZones, true);
    //logD(' PlayerScreenProvider - PlayProduct step 3 Play Product %d, TID $pid.', nIndex, GetCurrentThreadId());

    //LockWindowUpdate();
    /*if (::IsWindow(_PlayerFrame.GetSafeHwnd()))
    {
      if (playSkin.getSkinType() != CXMLSkinSetting::HTML)
      {
        _PlayerFrame.SetPlayingProduct(nIndex);
      }
    }*/

    double rtDuration = Utils.getMaxDuration(pProductData);
    logI(
        '''Product Index: '$nIndex'; Start Time '$_dwFirstTime'; duration:'$rtDuration', TID '$pid'.''');
    int nZone = 0;
    bool bShowMessage = false;
    DateTime dwFirstTime0 = DateTime.now();
    _dwSecondTime = dwFirstTime0;
    PlayerZoneImpl? pThumbZoneThread;
    try {
      for (var pZoneThread in _playerZones) {
        nZone = pZoneThread.getZone();
        if (nZone < 0) {
          continue;
        }

        ZoneData? pData = pProductData.getZoneData(nZone);
        if (pData == null) {
          continue;
        }

        if (nZone == 0 &&
            pData.nZoneType != cTHUMBVIEWTYPE &&
            fLOBYTE(ScheduleList().getCatalogue().getBtnAlign()) ==
                ButtonPosition.eTHUMBVIEW.index) {
          pData.strZoneOfflineFile = pData.strZoneFile;
          pData.lFrequency = pData.nZoneType;
          pData.nZoneType = cTHUMBVIEWTYPE;
          pData.strZoneFile = '2';
          //pData.nZoneDuration = 10;
        }
        if (pData.nZoneType == cTHUMBVIEWTYPE) {
          pThumbZoneThread = pZoneThread;
        }
        /*if (pZoneThread.initResetFlag(
            pData.nZoneType, pData.strZoneFile, playSkin.getZoneRect(nZone))) {
          pZoneThread.showZoneWnd(false);
        }*/
        //pZoneThread.SetParent(this.GetSafeHwnd());
        pZoneThread.setStartTime(_dwFirstTime);
        pZoneThread.setContentType(pData.nZoneType);

        var contentListIndex = ScheduleList().getContentListIndex(nZone);
        /*logI(
            '''PlayerScreenProvider - PlayProduct, contentListIndex: '${contentListIndex.status}'; contentListIndex.index: '${contentListIndex.index}'.''');*/
        if (contentListIndex.status) {
          //
          pZoneThread.setPlayStart(contentListIndex.index);
        }

        if (bStart) {
          pZoneThread
              .play(); //(!_bDBClickClose && pData.nZoneType == THUMBVIEW_TYPE) ? 3 : 0
        } else {
          if (!pData.bChkZone) {
            pZoneThread
                .play(); //(!_bDBClickClose && pData.nZoneType == THUMBVIEW_TYPE) ? 3 : 0
          } else {
            if (pZoneThread.isPlaying()) {
              if (pZoneThread.isZoneFinish()) {
                pZoneThread.setZoneFinish(false);
                pZoneThread.rePlay();
              }
            } else {
              pZoneThread
                  .play(); //(!_bDBClickClose && pData.nZoneType == THUMBVIEW_TYPE) ? 3 : 0
            }
          }
        }
        //Sleep(100);
        //pZoneThread.SetThreadPriority(THREAD_PRIORITY_NORMAL);
        //pZoneThread.SetPlayingLine(_rtDuration, !pData.bChkZone);
        pZoneThread.setPlayingLine(pData.nZoneDuration, !pData.bChkZone);
        bShowMessage = (bShowMessage || pZoneThread.isShowMessage());
      }
    } catch (e) {
      logD(
          'PlayerScreenProvider - PlayProduct Play product 0 error, TID $pid, error: $e');
    }
    ScheduleList().setShowMessage(bShowMessage);

    //logD('PlayerScreenProvider - PlayProduct WaitWithMessageLoop: '%d', %s; TID: '%d'!', bWaitOK, DCMMisc::GetErrorString(), GetCurrentThreadId());

    _dwFirstTime =
        _dwFirstTime.add(Duration(milliseconds: (rtDuration * 1000).toInt()));
    //UnlockWindowUpdate();

    try {
      changePlayerRgn();
      //matchTransparentThread(pProductData);
      ScheduleList().saveState();
      //deleteMZThread();
    } catch (e) {
      logD(
          'PlayerScreenProvider - PlayProduct Play product 1 error, TID $pid, error: $e');
    }

    //Sleep(200);
    dcmShowCursor();

    for (var pZoneThread in _playerZones) {
      if (pZoneThread.getZone() > -1) {
        pZoneThread.showZoneWnd(true);
        pZoneThread.setStartPlayTime(dwFirstTime0);
      }
    }

    if (pThumbZoneThread != null &&
        playSkin.highlightFocusBtn &&
        playSkin.dcmFile.isEmpty &&
        !_bDBClickClose) {
      //::PostMessage(pThumbZoneThread.GetPlayerHWnd(), WM_INFORM_PLAY, 2, 0);
    }

    //ListWindowInfo();
    _needNotifyListeners = false;
    notifyListeners();

    //startPlayingTimer();
    //logD('PlayerScreenProvider - PlayProduct Restart Timer Event $pid.');

    _bIsLoading = false;
    /*gShowHideTaskBar(true);
    if (playSkin._bHideCursor)
      SendMouseEvent(GetSystemMetrics(SM_CXSCREEN)+10000, GetSystemMetrics(SM_CYSCREEN)+10000);*/
  }

  Future<int> initZoneThread() async {
    int nZone = 0;
    ProductData? pProductData =
        ScheduleList().getProductData(ScheduleList().getPlayProduct());
    if (pProductData != null) {
      nZone = pProductData.lstZone.length;
      for (var pData in pProductData.lstZone) {
        PlayerZoneImpl? pThread = getZoneThread(pData.nZoneID);
        pThread ??= getZoneThread(-1);
        if (pThread != null) {
          pThread.initResetFlag(pData.nZoneType, pData.strZoneFile,
              playSkin.getZoneRect(pData.nZoneID));
          pThread.setZoneData(pData);
          pThread.setZone(pData.nZoneID);
          pThread.setContentType(pData.nZoneType);
          pThread.setWindowRect(playSkin.getZoneRect(pData.nZoneID));
        } else {
          pThread = _createZoneThread(pData);
        }
        await pThread.initZone();
      }

      /*for(var pThread in _playerZones) {
        if ( pThread.getZone()+ 1 > nZone) {
          if (::IsWindow(hwnd))
          {
            //::SendMessageTimeout(hwnd, WM_INFORM_STOP, 1, 0, SMTO_BLOCK, 10000, 0);
            ::PostMessage(hwnd, WM_INFORM_STOP, 1, 0);
            ::ShowWindow(hwnd, SW_HIDE);
          }
          pThread.setZone(-1);
        } else {
          ::ShowWindow(hwnd, SW_SHOW);
        }
      }*/
    }

    return nZone;
  }

  PlayerZoneImpl? getZoneThread(int nZone, [int nEffect = -1]) {
    PlayerZoneImpl? pThread;
    for (var pThread1 in _playerZones) {
      if (pThread1.getZone() == nZone) {
        pThread = pThread1;
        break;
      }
    }

    if (pThread == null && nEffect > 0) {
      for (var pThread1 in _playerZones) {
        if (pThread1.getZone() < 0 && pThread1.getEffect() == nEffect) {
          pThread = pThread1;
          break;
        }
      }
    }

    return pThread;
  }

  bool isZoneIDInProduct(int nZone) {
    ProductData? pProductData =
        ScheduleList().getProductData(ScheduleList().getPlayProduct());
    if (pProductData != null) {
      for (var pData in pProductData.lstZone) {
        if (pData.nZoneID == nZone) {
          return true;
        }
      }
    }
    return false;
  }

  //#define DCMMATCHZONETHREAD
  Future<void> matchZoneThread(int nTotalZone) async {
    if (nTotalZone <= 0 || nTotalZone > 10000) {
      return;
    }

    logI('Match Thread Count step 0, TID $pid.');
    resetZoneRect(nTotalZone);
    deleteZoneThread(nTotalZone);

    logI('Match Thread Count step 1, TID $pid.');
    logI('Match Thread Count step 2, TID $pid.');
    await initZoneThread();
    logI('Match Thread Count step 3, TID $pid.');
  }

  List<Future<void>> matchZoneThreadByProduct(ProductData pProductData) {
    final zoneInitFutures = <Future<void>>[];
    int i = 0;
    while (i < _playerZones.length) {
      PlayerZoneImpl pThread = _playerZones.elementAt(i);

      // 若该播放区在新旧 Product 中的媒体完全相同，就不要 stopPlay()：
      // media_kit 的 stop() 会卸载媒体，随后 initZone 只能重新 open() 读盘。
      // 跳过它，initZone 会走「原地 seek(0)+play」的快捷路径，不产生重新加载。
      final oldZone = pThread.getZoneData();
      final newZone = pProductData.getZoneData(pThread.getZone());
      final bSameContent = pThread.getZone() > -1 &&
          oldZone != null &&
          newZone != null &&
          newZone.nZoneType >= 0 &&
          newZone.strZoneFile.isNotEmpty &&
          oldZone.nZoneType == newZone.nZoneType &&
          oldZone.strZoneFile == newZone.strZoneFile;
      if (!bSameContent) {
        pThread.stopPlay();
      }

      ZoneData? pData = newZone;
      if (pData != null) {
        if (pThread.getEffect() != pData.getZoneEffect()) {
          pThread.setZone(-1);
        }
      } else {
        pThread.setZone(-1);
      }
      i++;
    }

    for (var pData in pProductData.lstZone) {
      int nEffect = pData.getZoneEffect();
      playSkin.updateZoneEffect(pData.nZoneID, nEffect);
      if (nEffect == ZoneEffectType.noEffect.value) {
        PlayerZoneImpl? pThread = getZoneThread(pData.nZoneID);
        pThread ??= _createZoneThreadByZoneData(pData);
        if (pThread != null) {
          pThread.initResetFlag(pData.nZoneType, pData.strZoneFile,
              playSkin.getZoneRect(pData.nZoneID));
          pThread.setZone(pData.nZoneID);
          pThread.setContentType(pData.nZoneType);
          pThread.setWindowRect(playSkin.getZoneRect(pData.nZoneID));
          pThread.setZoneData(pData);

          zoneInitFutures.add(pThread.initZone());
        }
      }
    }

    _nTotalZoneThread = pProductData.getZoneCount();
    int nZone = _nTotalZoneThread;
    /*if (nZone < AppGlobal.maxZoneThread) {
      nZone = AppGlobal.maxZoneThread;
    }*/

    i = 0;
    while (_playerZones.length > nZone) {
      if (i == _playerZones.length) {
        break;
      }

      PlayerZoneImpl pThread = _playerZones.elementAt(i);
      if (pThread.getZone() < 0) {
        unawaited(_playerZones[i].release());
        _playerZones.removeAt(i);
      } else {
        i++;
      }
    }

    for (var pThread in _playerZones) {
      /*if ( pThread.getZone() < 0) {
        if (::IsWindow(hwnd))
        {
          ::PostMessage(hwnd, WM_INFORM_STOP, 1, 0);
          ::ShowWindow(hwnd, SW_HIDE);
        }
      }
      else
      {
        ::ShowWindow(hwnd, SW_SHOW);
      }*/
    }

    return zoneInitFutures;
  }

  void deleteZoneThread(int nZone) {
    // release all zone thead
    if (nZone == 0) {
      final zones = List<PlayerZoneImpl>.of(_playerZones);
      _playerZones.clear();
      for (final pThread in zones) {
        unawaited(pThread.release());
      }

      return;
    }

    // out of memory
    if (_nResetZoneThread == 1) {
      _nResetZoneThread = 0;
      final zones = List<PlayerZoneImpl>.of(_playerZones);
      _playerZones.clear();
      for (final pThread in zones) {
        unawaited(pThread.release());
      }

      return;
    }

    if (nZone == _playerZones.length) {
      return;
    }

    /*if (nZone < AppGlobal.maxZoneThread) {
      nZone = AppGlobal.maxZoneThread;
    }*/

    int i = 0;
    while (_playerZones.length > nZone) {
      if (i == _playerZones.length) {
        break;
      }

      PlayerZoneImpl pThread = _playerZones.elementAt(i);
      if (pThread.getZone() + 1 > nZone) {
        unawaited(pThread.release());
        _playerZones.removeAt(i);
      } else {
        i++;
      }
    }
    logI('Zone Thread Count ${_playerZones.length}, TID $pid.');
  }

  PlayerZoneImpl? _createZoneThreadByZoneData(ZoneData pZoneData) {
    if (pZoneData.nZoneEffectType > ZoneEffectType.noEffect.value) {
      if (pZoneData.nZoneEffectType == ZoneEffectType.contentAlpha.value) {
        PlayerZoneImpl pZoneThread = PlayerZoneImpl();
        // Start the interface thread.
        pZoneThread.setZoneData(pZoneData);
        pZoneThread.setZone(pZoneData.nZoneID);
        pZoneThread.setContentType(pZoneData.nZoneType);
        pZoneThread.setWindowRect(playSkin.getZoneRect(pZoneData.nZoneID));
        //pZoneThread.initZone();
        _playerZones.add(pZoneThread);

        logI(
            '_createZoneThreadByZoneData: Create Thread for zone: ${pZoneData.nZoneID}, Zone count ${_playerZones.length}.');
        return pZoneThread;
      }
      return null;
    } else {
      return _createZoneThread(pZoneData);
    }
  }

  PlayerZoneImpl _createZoneThread(ZoneData pZoneData) {
    PlayerZoneImpl pZoneThread = PlayerZoneImpl();
    pZoneThread.setZoneData(pZoneData);
    pZoneThread.setZone(pZoneData.nZoneID);
    pZoneThread.setContentType(pZoneData.nZoneType);
    pZoneThread.setWindowRect(playSkin.getZoneRect(pZoneData.nZoneID));
    //pZoneThread.initZone();

    _playerZones.add(pZoneThread);

    logI(
        '_createZoneThread: Create Thread for zone: ${pZoneData.nZoneID}, Zone count ${_playerZones.length}.');

    return pZoneThread;
  }

  void dcmShowCursor([bool bShow = true]) {
    /*if (_pHookMgr != null && !playSkin._bHideCursor) {
      _pHookMgr.IdleTrackerHideCursor(bShow ? false : true);
    }*/
  }

  bool hasPDFContents() {
    for (var pZoneThread in _playerZones) {
      if (pZoneThread.getZone() > -1) {
        if (pZoneThread.hasContent(cPDFTYPE)) {
          return true;
        }
      }
    }

    /*for (nZone=0; nZone<_floatingPlayers.length; nZone++)
    {
      PlayerZone pZoneThread = (PlayerZone )_floatingPlayers[nZone];
      if (pZoneThread != null && pZoneThread.GetZone() > -1)
      {
        if (pZoneThread.hasContent(PDF_TYPE))
        {
          return true;
        }
      }
    }*/

    return false;
  }

  Future<void> playNextContent() async {
    for (var pThread0 in _playerZones) {
      if (pThread0.isZoneFinish()) {
        pThread0.setZoneFinish(false);
        pThread0.setContentFinished(false);
        //::PostMessage(pThread0.GetPlayerHWnd(), WM_INFORM_REPLAY, 0, 0);
        logD(
            'PlayerScreenProvider - playNextContent, Zone: ${pThread0.getZone()} play finished, try to replay, Current TID $pid.');
        await pThread0.rePlay();
        _needNotifyListeners = true;
      } else {
        if (pThread0.isContentFinished()) {
          pThread0.setContentFinished(false);
          logD(
              '''PlayerScreenProvider - playNextContent, Zone: ${pThread0.getZone()} contentlist's content play finished, try to playNextContentListItem, Current TID $pid.''');
          //::PostMessage(pThread0.GetPlayerHWnd(), WM_PLAYNEXT_CONTENTLIST, (WPARAM)CONTENT_FINISH, 0);
          await pThread0.playNextContentListItem(PlayFinish.eCONTENTFINISH);
          //notifyListeners();
          _needNotifyListeners = true;
        }
      }
    }
  }

  void playNextProduct() {
    if (!hasFlag(AppGlobal.playMode, 2) &&
        ScheduleList().count == 0 &&
        !ScheduleList().catalogue.canPlay()) {
      startPlayingTimer();
      return;
    }

    bool bHasPowerPoint =
        ScheduleList().hasPowerPoint(ScheduleList().getPlayProduct());
    logD(
        'PlayerScreenProvider - PlayNextProduct, bHasPowerPoint:$bHasPowerPoint, Current TID $pid.');

    try {
      if (ScheduleList().reachLastProduct()) {
        if (!_bIsPushFile) {
          if (_btnEvent == 0) {
            _nCurrProduct = 0;
            ScheduleList().setProductIndex(0);
          }
        } else {
          _nCurrProduct = _nPushBtn;
          ScheduleList().setProductIndex(_nPushBtn);
          _bIsPushFile = false;
        }
        //logD('PlayerScreenProvider - PlayNextProduct step:%d, Current TID $pid.', 3, GetCurrentThreadId());

        if (!ScheduleList().isDCMFilePlay() && _btnEvent == 0) {
          //not Preview catalogue or event
          if (ScheduleList().hasContentType()) {
            sendSerialMSG('1!\r\n');
          }

          //logD('PlayerScreenProvider - PlayNextProduct step:%d, Current TID $pid.', 4, GetCurrentThreadId());
          if (ScheduleList().count > 1) {
            // multi playlist
            //12/03/2001 John Lee
            //if (ScheduleList().getPlayTimes())// not reach playlist item play times
            {
              var playNextResult = ScheduleList().playNextFile();
              if (playNextResult.status) {
                if (!playNextResult.strDCMFile!.equalsIgnoreCase(_strDCMFile)) {
                  //logD('PlayerScreenProvider - PlayNextProduct step:%d, Current TID $pid.', 51, GetCurrentThreadId());
                  if (!loadCatalogue(playNextResult.strDCMFile!)) {
                    logD(
                        'load DCM file: ${playNextResult.strDCMFile} error; Current TID $pid.');
                    //StopNotQuit();
                    //_bValidForPlay = false;
                    _bNeedPlayNextProduct = true;

                    //StartTimer(PLAYING_TIMER, PLAYING_DURATION);
                    return;
                  }
                } else {
                  _nCurrProduct = 0;
                  ScheduleList().setProductIndex(0);
                }
              }
            }
            //logD('PlayerScreenProvider - PlayNextProduct step:%d, Current Thread ID %d!!!', 52, GetCurrentThreadId());
            /*else
            {
              ScheduleList().SetPlayTimes();
            }*/ //12/03/2001 John lee
            logD('play DCM file: $_strDCMFile; Current TID $pid.');
          } else {
            //Single Playlist play
            String strDCMFile = ScheduleList().getPlayFile();
            if (!strDCMFile.equalsIgnoreCase(_strDCMFile)) {
              //logD('PlayerScreenProvider - PlayNextProduct step:%d, Current TID $pid.', 53, GetCurrentThreadId());
              if (!loadCatalogue(strDCMFile)) {
                logD('load DCM file: $strDCMFile error; Current TID $pid.');
                _bNeedPlayNextProduct = true;
                //StopNotQuit();
                //_bValidForPlay = false;
                //StartTimer(PLAYING_TIMER, PLAYING_DURATION);

                return;
              }
            } else {
              _nCurrProduct = 0;
              ScheduleList().setProductIndex(0);
            }
            //logD('PlayerScreenProvider - PlayNextProduct step:%d, Current TID $pid.', 6, GetCurrentThreadId());
          }
        }
      } else {
        //not reach last product, play next product
        if (_btnEvent == 0) {
          if (!_bIsPushFile) {
            _nCurrProduct++;
            ScheduleList().setProductIndex();
          } else {
            _nCurrProduct = _nPushBtn;
            ScheduleList().setProductIndex(_nPushBtn);
            _bIsPushFile = false;
          }
        }
      }

      /*if (bHasPowerPoint && !Misc::HasFlag(AppGlobal.multiMonitor, MULTI_MONITOR_DV))//((AppGlobal.powerPoint & PP_VIEW_2003) || (AppGlobal.powerPoint & PP_OFFICE)))
      {
        //CSingleLock pLock( &_ZoneThreadLock, true );
        for (int i=0; i<_playerZones.length; i++)
        {
          PlayerZone pThread = (PlayerZone )_playerZones[i];
          if (pThread != null && pThread.GetZone() > -1)
          {
            ::SendMessageTimeout(pThread.GetPlayerHWnd(), WM_INFORM_PAUSE, 0, 0, SMTO_BLOCK, 10000, 0);
          }
        }
      }*/

      //int nCurrProduct = ScheduleList().GetPlayProduct();
      logD(
          '''PlayerScreenProvider - PlayNextProduct finished; Catalogue:'$_strDCMFile'; start Play Product:'$_nCurrProduct' Current TID '$pid'.''');
      playProduct(_nCurrProduct);
    } catch (e) {
      logD(
          'PlayerScreenProvider - PlayNextProduct error: $e; Current TID $pid.');
    }

    //StartTimer(PLAYING_TIMER, PLAYING_DURATION);
  }

  void reloadSchedule([bool bIsProductFinish = true]) {
    if (_btnEvent > 0) {
      //BackToSchedule();
      _isNeedBackToSchedule = 1;
      return;
    }

    logD('Try to reload playlist; Current TID: $pid.');
    stopPlayingTimer();
    try {
      ScheduleList().saveState();

      stopNotQuit();

      _bIsPause = false;
      resetFirstFinished();
      //RecycleInstance.RemoveAllRecycleObj();
      _dwFirstTime = DateTime.now();
      {
        logD('Recieve Content Sync message; Current TID: $pid');
        ScheduleList().resetStartDateTime();
        if (!(_bDisplayChanged &&
            ScheduleList().currEvent.equalsIgnoreCase('StartupWallpaper'))) {
          ScheduleList().currEvent = '';
        }
        ScheduleList().loadSchedule(displayChanged: _bDisplayChanged);
        ScheduleList().integrityCheck(true);

        logD('reload Schedule; Current TID: $pid.');
        //_bIsPlaying = true;
        _readyForPlay();
        if (_bValidForPlay) {
          ScheduleList().writePlaylistLog();
          //PlayProduct(ScheduleList().getPlayProduct(), true);
        }
      }
    } catch (e) {
      logE('reloadSchedule error: $e');
    }
    startPlayingTimer();
    //_bIsPause = false;
  }

  void playNextPlaylist() {
    ScheduleList().saveState();

    //StopNotQuit();
    //stopPlayingTimer();
    resetFirstFinished();

    _bIsPause = false;
    //DateTime dtCurr = DateTime.now();
    var playResult = ScheduleList().playNextPlaylist();
    if (playResult.status) {
      //if (!ScheduleList().IsAHPlaylist())
      ScheduleList().writePlaylistLog();
      if (loadCatalogue(playResult.strDCMFile!)) {
        _bValidForPlay = true;
        //_nCurrProduct = 0;
        if (ScheduleList().isAHPlaylist()) {
          playProduct(0, true);
        } else {
          ScheduleList().setLoadedState(true);
          playProduct(ScheduleList().getPlayProduct(), true);
        }

        _bIsPlaying = true;
      }
    }
    //startPlayingTimer();
  }

  //OnBackToSchedule(WPARAM wParam, LPARAM lParam)
  void requestBackToSchedule(int wParam, int lParam) {
    if (_bDBClickClose) {
      /*WantStopZone(-1);
      if (playSkin.dcmFile.isNotEmpty) {
        selectThumbButton(-1);
      }*/
      _bDBClickClose = false;
      deleteMessageThread(cPOPUPWINDOWTYPE);
    } else {
      if (lParam > 0) {
        if (_bIsPause) {
          _bIsPause = false;
        }
      }
      _needBackToSchedule = lParam > 0 ? 2 : 1;
    }
  }

  void backToSchedule() {
    var needBackToSchedule = _needBackToSchedule;
    _needBackToSchedule = 0;
    if (needBackToSchedule == 2) {
      ScheduleList().messageList.stopAll();
      deleteMessageThreadByOutput(cINTMIN);
      //ResumePlaylist();
      if (_strSerialCommand.isNotEmpty) {
        logD('Sending serial control command:\'$_strSerialCommand\'');
        sendSerialMSG('$_strSerialCommand\r\n');
      }
    } else {
      _bDBClickClose = false;
      deleteMessageThread(cPOPUPWINDOWTYPE);

      _bPlayConti = true;
      _btnEvent = 0;
      ScheduleList().loadSchedule();
      //ScheduleList().LoadState();
      _readyForPlay();
      playProduct(ScheduleList().getPlayProduct());
    }
  }

  bool needBackToSchedule() {
    if (_needBackToSchedule > 0) {
      _needBackToSchedule = 0;
      _bDBClickClose = false;
      deleteMessageThread(cPOPUPWINDOWTYPE);
      _bPlayConti = true;
      _btnEvent = 0;
      ScheduleList().loadSchedule();
      ScheduleList().loadState();
      playNextProduct();

      return true;
    }

    return false;
  }

  void changePlayerRgn() {
    /*for (int i=0; i<_playerZones.length; i++)
    {
      PlayerZone pThread = (PlayerZone )_playerZones[i];
      if (pThread != null && pThread.GetZone() > -1)
      {
        ::SendMessageTimeout(pThread.GetPlayerHWnd(), WM_MAKE_HOLE, 0, 0, SMTO_BLOCK, 10000, 0);
        ::InvalidateRect(pThread.GetPlayerHWnd(), null, true);
      }
    }
    for (int i=0; i<_floatingPlayers.length; i++)
    {
      if (((PlayerZone )_floatingPlayers.elementAt(i)).GetZone() > TRANSPARENTZONE_TYPE - 1)
      {
        PlayerZoneImpl pMessageThread = _floatingPlayers.elementAt(i);
        if (pMessageThread != null)
        {
          pMessageThread.MakeHole();
        }
      }
    }*/
  }

  FloatingPlayerImpl? getFloatingPlayer([int nOutput = -1]) {
    if (nOutput != cINTMIN) {
      return getMessageThread(AHPlayList.getMessageId(nOutput));
    } else {
      if (_floatingPlayers != null) {
        for (final player in _floatingPlayers!) {
          if (AHPlayList.isAHMessage(player.getZone())) {
            return player;
          }
        }
      }
    }

    return null;
  }

  List<FloatingPlayerImpl> getFloatingPlayers() {
    List<FloatingPlayerImpl> result = [];
    if (_floatingPlayers != null) {
      for (final player in _floatingPlayers!) {
        if (AHPlayList.isAHMessage(player.getZone())) {
          result.add(player);
        }
      }
    }

    return result;
  }

  Future<void> loadMessageThread([int nOutput = -1]) async {
    if (nOutput == cINTMIN) {
      final messages = List<FloatingPlayerImpl>.of(
        _floatingPlayers ?? const <FloatingPlayerImpl>[],
      );
      for (final player in messages) {
        if (AHPlayList.isAHMessage(player.getZone())) {
          await _loadMessageThread(player, AHPlayList.getOutput(player.zone));
        }
      }
      return;
    }

    final player = getMessageThread(AHPlayList.getMessageId(nOutput));
    if (player == null) {
      await createMessageThread(nOutput);
      return;
    }
    await _loadMessageThread(player, nOutput);
  }

  Future<void> _loadMessageThread(
    FloatingPlayerImpl player,
    int output,
  ) async {
    final messageList = ScheduleList().messageList;
    final product = messageList.getProductData(output);
    final rect = _getAHMessageRect(output);
    if (product == null || rect.isEmpty) {
      await removeFloatingPlayer(player);
      return;
    }

    AHMessagePos nLayout = messageList.getMessageLayout(output);
    if (nLayout != AHMessagePos.eAHBOTTOMMZ) {
      await player.stopAll();
      player.setCompany(ScheduleList().getCurrCompany());
      //player.setZoneData(PlayList.m_MessageList.GetZoneData());
      player.setProductData(messageList.getProductData(output));
    }

    changeMessageRect(output);
    //changeMessageRgn(output);
    reCalcPlayerRect(output);
    reCalcZoneRect();
    changePlayerRgn();
    //changeFrameRgn();
    if (nLayout != AHMessagePos.eAHBOTTOMMZ) {
      player.start();
    }
  }

  FloatingPlayerImpl? getMessageThread(int nZone) {
    if (_floatingPlayers != null) {
      for (int i = 0; i < _floatingPlayers!.length; i++) {
        if (_floatingPlayers![i].getZone() == nZone) {
          return _floatingPlayers![i];
        }
      }
    }
    return null;
  }

  Future<void> createMessageThread(int nOutput) async {
    int nZone = AHPlayList.getMessageId(nOutput);
    deleteMessageThread(nZone);

    final messageList = ScheduleList().messageList;
    final ahPlayer = FloatingPlayerImpl()
      ..setZone(nZone)
      ..setPlayType(4)
      ..setOutput(nOutput)
      ..setCompany(ScheduleList().getCurrCompany());

    if (AHPlayList.isAHMessage(nZone)) {
      ProductData? pProductData = messageList.getProductData(nOutput);
      if (pProductData != null) {
        //pMessageThread->SetZoneData(PlayList.m_MessageList.GetZoneData());
        ahPlayer.setProductData(pProductData);
        playSkin.setMessageTransparency(messageList.isTransparency(nOutput));

        ahPlayer.setWindowRect(_getAHMessageRect(nOutput));

        reCalcPlayerRect(nOutput);
        reCalcZoneRect();
        changePlayerRgn();
        //changeFrameRgn();

        //todo replace zone
        /*if (nLayout == AHMessagePos.eAHREPLACEZONE) {
          CBaseUIThread *pZoneThread = GetZoneThread(nZone);
          if (pZoneThread != NULL)
          {
            pZoneThread->WantStop();
            ::SendMessageTimeout(pZoneThread->GetPlayerHWnd(), WM_INFORM_STOP, 1, 0, SMTO_BLOCK, 10000, 0);
          }
        }*/
      }
    } else {
      ahPlayer.setWindowRect(playSkin.getZoneRect(nZone));
    }

    await addFloatingPlayer(ahPlayer);
  }

  Rect _getAHMessageRect(int output) {
    final messageList = ScheduleList().messageList;
    final rect = messageList.getMessageRect(output);
    final product = ScheduleList().getProductData(
      ScheduleList().getPlayProduct(),
    );
    if (product == null) {
      return rect;
    }

    playSkin.setAHMessageRectFromProduct(
      product,
      messageList.getMessageLayout(output),
      messageList.getMessageZone(output),
      messageList.getMessageZoneType(output),
      rect,
      output,
    );
    return playSkin.getAHMessageRect(output);
  }

  void changeMessageRect([int nOutput = -1]) {
    FloatingPlayerImpl? pMessageThread =
        getMessageThread(AHPlayList.getMessageId(nOutput));
    if (pMessageThread != null) {
      logI(
          'PlayerScreenProvider - ChangeMessageRect pMessageThread != NULL nOutput \'$nOutput\'');
      pMessageThread.setWindowRect(_getAHMessageRect(nOutput));
    } else {
      logI(
          'PlayerScreenProvider - ChangeMessageRect pMessageThread == NULL nOutput \'$nOutput\'');
      //PlaySkin.SetAHMessageRect(CRect(0, 0, 0, 0), nOutput);
      playSkin.removeAHMessageRect(nOutput);
    }
  }

  void _stopReplacedZone(int output) {
    if (ScheduleList().messageList.getMessageLayout(output) !=
        AHMessagePos.eAHREPLACEZONE) {
      return;
    }

    getPlayerZone(ScheduleList().messageList.getMessageZone(output))
        ?.stopPlay();
  }

  void deleteMessageThreadByOutput([int nOutput = -1]) {
    if (nOutput != cINTMIN) {
      deleteMessageThread(AHPlayList.getMessageId(nOutput));
      return;
    }

    final zones = (_floatingPlayers ?? const <FloatingPlayerImpl>[])
        .where((player) => AHPlayList.isAHMessage(player.zone))
        .map((player) => player.zone)
        .toList();
    for (final zone in zones) {
      deleteMessageThread(zone);
    }
  }

  void deleteMessageThreadByLayer(int nLayer) {
    final zones = (_floatingPlayers ?? const <FloatingPlayerImpl>[])
        .where((player) =>
            AHPlayList.isAHMessage(player.zone) &&
            AHPlayList.getLayer(player.zone) == nLayer)
        .map((player) => player.zone)
        .toList();
    for (final zone in zones) {
      deleteMessageThread(zone);
    }
  }

  void deleteMessageThread(int nZone, [bool bGroup = false]) {
    final players = _floatingPlayers;
    if (players == null || players.isEmpty) {
      return;
    }

    if (nZone < 0) {
      for (final player in players) {
        unawaited(player.release());
      }
      players.clear();
      return;
    }

    final removed = <FloatingPlayerImpl>[];
    players.removeWhere((player) {
      final matches =
          nZone < 0 || (bGroup ? player.zone >= nZone : player.zone == nZone);
      if (matches) {
        removed.add(player);
      }
      return matches;
    });
    for (final player in removed) {
      unawaited(player.release());
    }

    if (removed.isNotEmpty && AHPlayList.isAHMessage(nZone)) {
      int nOutput = AHPlayList.getOutput(nZone);
      logI(
          '''PlayerScreenProvider - DeleteMessageThread refresh window nOutput '$nOutput'.''');
      //PlaySkin.RemoveAHMessageRect(nOutput);
      changeMessageRect(nOutput);
      //changeMessageRgn(nOutput);
      reCalcPlayerRect(nOutput);
      reCalcZoneRect();
      changePlayerRgn();
      //changeFrameRgn();
      _needNotifyListeners = true;
    }
    /*if (removed.isNotEmpty) {
      notifyListeners();
    }*/
  }

  void waitForPlay() {
    DateTime dtStartTime = DateTime.now();
    String strPlayerList = 'AHWait';
    if (ScheduleList().messageList.addAHMessage(
            message: strPlayerList,
            startTime: dtStartTime,
            endTime: dtStartTime,
            createTime: dtStartTime,
            level: 0,
            endManual: true) >
        0) {
      /*ChangeMessageRect();
      ChangePlayerRgn();
      ChangeFrameRgn();*/
    }
    _bIsPause = true;
    stopNotQuit();
  }

  void stopAll() {
    //release all zone thead and stop timers
    if (_bIsPlaying) {
      stopTimer();
      stopPlayingTimer();
      stopPlay();
      _bIsPlaying = false;
      //_bIsFrame = false;
    }
    /*if (!_bClosing)
      Invalidate();*/
  }

  void stopNotQuit() {
    if (_bIsPlaying) {
      resetMusicPlayer();
      stopPlay();
      _bIsPlaying = false;

      ///	_bIsFrame = false;
    }

    /*Invalidate();
    if (::IsWindow(_PlayerFrame.GetSafeHwnd())) {
      _PlayerFrame.ShowWindow(SW_HIDE);
    }*/
  }

  void release() {
    stopTimer();
    stopPlayingTimer();
    resetMusicPlayer();
    deleteZoneThread(0);
    deleteMessageThreadByOutput(cINTMIN);
    for (final player in _floatingPlayers ?? const <FloatingPlayerImpl>[]) {
      unawaited(player.release());
    }
    _floatingPlayers?.clear();
  }

  bool isValidForPlay() => _bValidForPlay;

  bool isNormalCut() {
    return (AppGlobal.playListCut == 0 || AppGlobal.playListCut == 2);
  }

  bool isTimeToCut() {
    return (AppGlobal.playListCut == 1);
  }

  bool isDurationCut() {
    return (AppGlobal.playListCut == 2);
  }

  void _readyForPlay() {
    bool bCanPlay = loadPlayerState();
    if (!bCanPlay) {
      try {
        var playResult = ScheduleList().playFileList();
        if (playResult.status) {
          _strDCMFile = playResult.strDCMFile;
          if (loadCatalogue(_strDCMFile!, true)) {
            bCanPlay = ScheduleList().isCatalogueCanPlay();
          }

          if (!bCanPlay) {
            if (ScheduleList().count > 1) {
              // 有界尝试：playNextFile() 可能一直返回失败（例如整个 playlist
              // 没有可播的 Catalogue），无限循环会让启动卡死在这里。
              final int nMaxTry = ScheduleList().count;
              for (int nTry = 0; nTry < nMaxTry && !bCanPlay; nTry++) {
                var playNextResult = ScheduleList().playNextFile();
                if (!playNextResult.status ||
                    playNextResult.strDCMFile == null) {
                  logW(
                      'PlayerScreenProvider - _readyForPlay: playNextFile failed after $nTry tries.');
                  break;
                }
                if (loadCatalogue(playNextResult.strDCMFile!, true)) {
                  if (ScheduleList().isCatalogueCanPlay()) {
                    bCanPlay = true;
                    _strDCMFile = playNextResult.strDCMFile!;
                  }
                }
              }
            }
          }
          ScheduleList().setPlayTimes();
        }
      } catch (e, stackTrace) {
        logE('PlayerScreenProvider - _readyForPlay error: $e', e, stackTrace);
      }
    }
    _bValidForPlay = bCanPlay;
  }

  bool loadPlayerState() {
    if (AppGlobal.playStartPoint != 0) {
      if (ScheduleList().loadState()) {
        var playResult = ScheduleList().playCurrFile();
        if (playResult.status) {
          _strDCMFile = playResult.strDCMFile;
          if (loadCatalogue(playResult.strDCMFile!)) {
            if (ScheduleList().isCatalogueCanPlay()) {
              return true;
            }
          }
        }
      }
    }

    return false;
  }

  bool loadCatalogue(String strDCMFile, [bool bStart = false]) {
    String strOldLayout = '';
    String strCurrSkin = '';
    int nOldScreen = 0;
    int nTotalZone1 = 0;
    if (!bStart) {
      strCurrSkin = ScheduleList().getCatalogue().strSkinCode;
      strOldLayout = ScheduleList().getCatalogue().strLayoutName;
      nOldScreen = ScheduleList().getCatalogue().nScreenType;
      nTotalZone1 = ScheduleList().getTotalZones();
    }

    if (ScheduleList().loadCatalogue(strDCMFile)) {
      int nTotalZone = ScheduleList().getTotalZones();
      if (nTotalZone <= 0 || nTotalZone > 10000) {
        return false;
      }

      if (ScheduleList().hasContentType()) {
        sendSerialMSG('2!\r\n');
      }
      _bIsSameSkin =
          (strCurrSkin == ScheduleList().getCatalogue().strSkinCode &&
              !_bDisplayChanged);
      String strOldTouch = playSkin.dcmFile;
      if (!_bIsSameSkin) {
        playSkin.loadFromCatalogue(ScheduleList().getCatalogue());
      }

      logD(
          '''PlayerScreenProvider - LoadCatalogue: $_bIsSameSkin - $strCurrSkin - ${ScheduleList().getCatalogue().strSkinCode}, DCMFile:'$strDCMFile'; last Zone Number:'$nTotalZone1'; Now Zone Number:'$nTotalZone'; Current TID $pid.''');
      //	0, strDCMFile, nTotalZone1, nTotalZone, getCurrentThreadId());
      /*bool bIsTwoWindows = playSkin.isTwoWindows;
      bool bIsAutoHide = playSkin.isAutoHidePopupWindow;
      if (!bIsTwoWindows || !bIsAutoHide
        || (bIsTwoWindows && bIsAutoHide && !strOldTouch.equalsIgnoreCase(playSkin.dcmFile))) {
        DeleteTouchScreen();
      }
      
      if (_bIsTouchScreen) {
        CRect rect(0, 0, getSystemMetrics(SM_CXSCREEN), getSystemMetrics(SM_CYSCREEN));
        playSkin.setTouchScreen(true);
        playSkin.setTouchScreenRect(rect);
      }*/
      if (!_bIsSameSkin) {
        loadSkinSetting();
        reCalcPlayerRect();
      } else {
        // 皮肤未变，但窗口可能被其它界面（设置/悬浮窗）改过尺寸，
        // 这里重新贴合一次多屏拼接矩形。
        _changeWindowSize(playSkin.monitorRect);
        _getClientRect();
        reCalcPlayerRect();
      }
      String strCompany = ScheduleList().getCurrCompany();
      playMusic(strCompany);
      resetZoneRect(nTotalZone);

      _bScreenLayoutChanged = (_bDisplayChanged ||
          ScheduleList().getCatalogue().strLayoutName != strOldLayout ||
          ScheduleList().getCatalogue().nScreenType != nOldScreen);
      _bDisplayChanged = false;
      //logD('PlayerScreenProvider - LoadCatalogue Step: %d, Current TID $pid.', 3, getCurrentThreadId());
      ScheduleList().setPlayTimes();
      _strDCMFile = strDCMFile;
      //logD('PlayerScreenProvider - LoadCatalogue Step: %d, Current TID $pid.', 4, getCurrentThreadId());
      return true;
    }

    return false;
  }

  bool sendSerialMSG(String data) {
    if (data.isEmpty) return false;

    if (_nSerialControl == 1 && _pSerialControl != null) {
      //DbgOutStringToFile('Send Com Port Command!!', 'errcom.txt');
      //MessageBox('Send Com Port Command!!');
      List<int> bytes = [];
      for (int i = 0; i < data.length ~/ 2; i++) {
        String hexPair = data.substring(i * 2, (i + 1) * 2);
        bytes.add(int.parse(hexPair, radix: 16));
      }
      return (_pSerialControl!.write(Uint8List.fromList(bytes)) > 0);
      /*if (_pSerialControl.Write(szMsg) == ERROR_SUCCESS)
      {
        //MessageBox('Send Com Port Command successful!!');
        DbgOutStringToFile('Send Com Port Command successful!!', 'errcom.txt');
      }
      else
      {
        //MessageBox('Send Com Port Command failure!!');
        DbgOutStringToFile('Send Com Port Command failure!!', 'errcom.txt');
      }*/
    }
    return false;
  }

  bool sendSerialFile(String szFile) {
    if (_nSerialControl == 1 && _pSerialControl != null) {
      String strFilePath = szFile;
      if (strFilePath.isEmpty) {
        strFilePath = path.join(App().dataPath, 'serial.txt'); //getAppPath();
      }

      // Open the file
      final file = File(strFilePath);
      String strFileData = file.readAsStringSync();
      if (strFileData.isNotEmpty) {
        List<int> bytes = [];
        for (int i = 0; i < strFileData.length ~/ 2; i++) {
          String hexPair = strFileData.substring(i * 2, (i + 1) * 2);
          bytes.add(int.parse(hexPair, radix: 16));
        }
        _pSerialControl!.write(Uint8List.fromList(bytes));
        logD('COM Port: Data sent: $strFileData');
      } else {
        logD('COM Port: Read serial file '
            '$strFilePath'
            ' error or serial file is empty: $strFilePath');
      }
    }

    return true;
  }

  /// 监听显示器配置变化：桌面用 nativeapi 事件，Android 用原生通道事件。
  void _watchDisplayChanges() {
    _displaySignature = _currentDisplaySignature();
    if (PlatformUtils.isDesktop) {
      try {
        _displayListenerId = DisplayManager.instance.addListener((event) {
          _onDisplayConfigChanged();
        });
        logI('PlayerScreenProvider - display listener registered');
      } catch (error) {
        logW('PlayerScreenProvider - watch displays failed: $error');
      }
    } else if (PlatformUtils.isAndroid) {
      _displayEventSub ??=
          MultiScreenService.instance.onDisplaysChanged.listen((event) {
        _onDisplayConfigChanged();
      });
    }
  }

  /// 当前显示器拓扑签名，用于过滤“事件已到达但配置未变”的重复通知。
  String _currentDisplaySignature() {
    try {
      if (PlatformUtils.isAndroid) {
        // 每个引擎只关心自己那块屏，避免其它屏插拔时打断本屏播放。
        final service = MultiScreenService.instance;
        final display =
            service.displayAt(AppGlobal.output) ?? service.primary;
        if (display == null) return '';
        return '${display.displayId}:'
            '${display.size.width.toInt()}x'
            '${display.size.height.toInt()}@${display.rotation}';
      }
      if (PlatformUtils.isDesktop) {
        final parts = DisplayManager.instance
            .getAll()
            .map((display) => '${display.id}:'
                '${display.position.dx},${display.position.dy}:'
                '${display.size.width.toInt()}x'
                '${display.size.height.toInt()}@${display.scaleFactor}')
            .toList()
          ..sort();
        return parts.join('|');
      }
    } catch (error) {
      logW('PlayerScreenProvider - read display info failed: $error');
    }
    return '';
  }

  /// Windows 在热插拔/DPI 切换时会连续抛出多个事件，这里做一次防抖。
  void _onDisplayConfigChanged() {
    _displayChangeDebounce?.cancel();
    _displayChangeDebounce =
        Timer(const Duration(milliseconds: 800), _applyDisplayChange);
  }

  void _applyDisplayChange() {
    final signature = _currentDisplaySignature();
    if (signature.isEmpty || signature == _displaySignature) return;
    _displaySignature = signature;
    _bDisplayChanged = true;
    _bIsSameSkin = false;
    logI('PlayerScreenProvider - display configuration changed: $signature');
    try {
      playSkin.refreshMonitorRect();
      _changeWindowSize(playSkin.monitorRect);
      _getClientRect();
      reCalcPlayerRect();
    } catch (error, stackTrace) {
      logE('PlayerScreenProvider - apply display change failed', error,
          stackTrace);
    }
    // 窗口尺寸已即时生效，分区布局交给播放循环重新加载皮肤后刷新。
    _bNeedRefresh = true;
    notifyListeners();
  }

  void loadSkinSetting() {
    //SetWindowRgn(null, true);

    playSkin.loadFromCatalogue(ScheduleList().getCatalogue());

    //ShowScreenFrame(true);
    _changeWindowSize(playSkin.monitorRect);
    _getClientRect();
  }

  void _changeWindowSize(Rect rectMonitor) {
    if (!PlatformUtils.isDesktop) return;
    if (rectMonitor.isEmpty) return;
    if (rectMonitor == _appliedWindowRect) return;

    final window = WindowManager.instance.getCurrent();
    if (window == null) {
      logE('PlayerScreenProvider - _changeWindowSize: current window not found');
      return;
    }

    // 多屏拼接时 monitorRect 是多个显示器的并集，可能包含负坐标
    // （副屏位于主屏左侧/上方），必须位置与尺寸一起应用，否则窗口只会停留在主屏。
    logD('PlayerScreenProvider - _changeWindowSize: $rectMonitor');
    window.bounds = rectMonitor;
    _appliedWindowRect = rectMonitor;
  }

  void _getClientRect() async {
    if (Platform.isAndroid || Platform.isIOS) {
      _rectPlayer = Rect.fromLTWH(
          0, 0, ScreenUtil().screenWidth, ScreenUtil().screenHeight);
    } else {
      final window = WindowManager.instance.getCurrent();
      if (window != null) {
        _rectPlayer = Rect.fromLTWH(window.position.dx, window.position.dy,
            window.size.width, window.size.height);
      }
    }
    logD('PlayerScreenProvider - GetClientRect: $_rectPlayer');
  }

  void resetMusicPlayer() {
    App().player.stop();
  }

  void playMusic([String? strCompany]) {
    String strImageFile = ScheduleList().getCatalogue().strImageFile;
    if (strImageFile.isNotEmpty) {
      strImageFile = Utils.getFilePath(
          strImageFile, cIMAGETYPE, cDCMSINGLEIMAGETYPE, strCompany);
      /*_pPict = new CPicture();
      if (!_pPict.Load(strImageFile)) {
        SAFE_DELETE(_pPict);
      }*/
    }

    resetMusicPlayer();

    String strText = '';
    if (_bIsSound) {
      String szAppPath = path.join(App().dataPath, configFILENAME);

      IniFile settingFile = IniFile(szAppPath);
      strText = settingFile.readString('Global Setting', 'KeyPadSound', '');
    } else {
      String strMusicFile = ScheduleList().getBGMusicFile();
      if (ScheduleList().hasBGMusic() && strMusicFile.isNotEmpty) {
        strText = Utils.getFilePath(strMusicFile, cVIDEOTYPE, -1, strCompany);
      } else {
        String szAppPath = path.join(App().dataPath, configFILENAME);

        IniFile settingFile = IniFile(szAppPath);
        strText =
            settingFile.readString('Global Setting', 'Background Music', '');
      }
    }
    if (strText.isNotEmpty) {
      strText = FileUtils.validFilePathSync(strText, '', true);
      if (strText.isNotEmpty) {
        App().openMedia(PlayItem(source: strText, title: strText));
      }
    }
  }

  void resetZoneRect(int nTotalZone) {
    playSkin.removeAll();
    for (int nZone = 0; nZone < nTotalZone; nZone++) {
      Rect rect = scaleToVW(nZone);
      ZoneRectData pData = ZoneRectData();
      pData.setZoneRect(rect);
      pData.nZoneID = nZone;
      pData.nLevel = nZone;
      pData.bIsAH = false;
      pData.bIsTS = false;

      playSkin.addZoneRectData(pData);
    }
  }

  void reCalcZoneRect() {
    int nTotalZone = ScheduleList().getTotalZones();
    for (int nZone = 0; nZone < nTotalZone; nZone++) {
      Rect rect = scaleToVW(nZone);
      playSkin.updateZoneRectData(nZone, rect);
    }
  }

  void reCalcPlayerRect([int nOutput = -1]) {
    Rect rectVW1 = playSkin.getPlayerRect();

    //_PlayerFrame.ScaleMediaWindow(rectVW1);
    Rect rectScreen = playSkin.getScreenRect();
    if (playSkin.getPlayerRect() != rectScreen) {
      rectVW1 = rectVW1.shift(rectScreen.topLeft);
    }

    if (!ScheduleList().messageList.isOverlay(nOutput)) {
      Rect rectAH = playSkin.getAHMessageRect(nOutput);
      if (!rectAH.isEmpty) {
        Utils.subtractRect(rectVW1, rectVW1, rectAH);
      }
    }

    setPlayerRect(rectVW1, true);
  }

  void setPlayerRect(Rect rectPlayer, bool bIsFrame) {
    if (!bIsFrame) {
      _getClientRect();
    } else {
      _rectPlayer = rectPlayer;
    }
  }

  Rect scaleToVW(int nZone) {
    return ScheduleList().scaleToVW(nZone, _rectPlayer);
  }

  @override
  void dispose() {
    logI('PlayerScreenProvider dispose');
    _timer?.cancel();
    _playingTimer?.cancel();
    _timer = null;
    _playingTimer = null;
    _syncPlayTimer?.cancel();
    _syncPlayTimer = null;
    _displayChangeDebounce?.cancel();
    _displayChangeDebounce = null;
    _displayEventSub?.cancel();
    _displayEventSub = null;
    if (_displayListenerId != null) {
      try {
        DisplayManager.instance.removeListener(_displayListenerId!);
      } catch (error) {
        logW('PlayerScreenProvider - remove display listener failed: $error');
      }
      _displayListenerId = null;
    }
    deleteZoneThread(0);

    super.dispose();
  }

  /// CMS 统一下发的同步开播：按服务器时刻计算好的延时到点执行。
  /// content 为空表示重载当前排期；非空则播放指定的 DCM 文件。
  void processSyncPlayNotice(String? content) {
    if (content == null || content.isEmpty) {
      logW('PlayerScreenProvider - sync play notice without payload');
      return;
    }
    int delayMs;
    String dcmFile;
    try {
      final map = jsonDecode(content) as Map<String, dynamic>;
      delayMs = (map['delayMs'] as num?)?.toInt() ?? 0;
      dcmFile = map['content'] as String? ?? '';
    } catch (error) {
      logE('PlayerScreenProvider - invalid sync play payload: $content');
      return;
    }

    _syncPlayTimer?.cancel();
    logI(
        'PlayerScreenProvider - sync play scheduled: content="$dcmFile", '
        'start in ${delayMs}ms');
    _syncPlayTimer = Timer(Duration(milliseconds: delayMs), () {
      _syncPlayTimer = null;
      _executeSyncPlay(dcmFile);
    });
  }

  void _executeSyncPlay(String dcmFile) {
    logI('PlayerScreenProvider - execute sync play: "$dcmFile"');
    try {
      if (dcmFile.isEmpty) {
        // 重载当前排期，所有播放器在同一时刻回到排期起点。
        reloadSchedule();
      } else {
        setPlayFile(dcmFile);
        playImm();
      }
    } catch (error, stackTrace) {
      logE('PlayerScreenProvider - sync play failed', error, stackTrace);
    }
  }

  void onMessageAH(int nType, int lParam, [String? content]) {
    logI('''PlayerScreenProvider - OnMessageAH; Type: '$nType'.''');

    var playerNotice = PlayerNotice.fromInt(nType);
    if (playerNotice == null) {
      return;
    }
    switch (playerNotice) {
      case PlayerNotice.ePLAYCLOSENOTICE:
        stopAll();
        //todo exit player
        //DestroyWindow();
        break;

      case PlayerNotice.eONEKEYNOTICE:
        {
          processOneKeyNotice(lParam);
        }
        break;

      case PlayerNotice.eREFRESHNOTICE:
        processRefreshNotice(lParam);
        break;

      case PlayerNotice.eSYNCPLAYNOTICE:
        processSyncPlayNotice(content);
        break;

      case PlayerNotice.eAHDIRECTNOTICE:
        processAHDirectNotice(lParam, content);
        break;
      case PlayerNotice.eBLACKSCRNNOTICE:
        //_bIsPause = true;
        logI('PlayerScreenProvider - OnMessageAH black screen notice.');
        _bNeedPause = true;
        //StopNotQuit();
        break;
      case PlayerNotice.eFORMATDNOTICE:
        processFormatNotice();
        break;

      case PlayerNotice.eUSBIMPFINISHEDNOTICE:
      //logI('PlayerScreenProvider - OnMessageAH USB Import finished notice; SendSerialFile!!!');
      //SendSerialFile();
      case PlayerNotice.eDCMEDITORNOTICE:
      case PlayerNotice.eSyncFINISHEDNOTICE:
        {
          ScheduleList().messageList.stopAll();
          _msgNeedRefresh = cINTMAX;
          int nMessageType = lParam;
          logI(
              '''PlayerScreenProvider - OnMessageAH - Notice has Recieved; Content has been updated:'$nMessageType'.''');
          if (nMessageType == cSyncDDEDATA) {
            logI(
                '''PlayerScreenProvider - OnMessageAH DDE or Contentlist Updated finishing:'$nMessageType'.''');
            processContentUpdateNotice(nMessageType);
          } else {
            if (nMessageType > 0 &&
                ((AppGlobal.globalSetting & settingCONTENTCLEAN) > 0 ||
                    (AppGlobal.globalSetting & settingCONTENTLOG) > 0)) {
              processContentTaskNotice();
            }

            if (isTimeToCut() && _bIsPlaying) {
              //logI('PlayerScreenProvider - OnMessageAH USB Import finished notice; scheduled playlist change!!!');
              _bReloadSchedule = true;
              break;
            }
            _bValidForPlay = true;
            //ReloadSchedule();
            _bNeedRefresh = true;
          }
        }
        break;

      case PlayerNotice.eCHANGEPLAYLISTNOTICE:
        {
          int nHiType = lParam;
          if (nHiType == 99) {
            reloadSchedule();
            return;
          }
          if (content != null && content.isNotEmpty) {
            // read text from memory-mapped file
            String strPlaylist = content;
            if (strPlaylist.isNotEmpty && _isEventValid(strPlaylist)) {
              ChannelScheduleImpl.changeToPlaylist(strPlaylist);
              if (isTimeToCut() && _bIsPlaying) {
                _bReloadSchedule = true;
                break;
              }
              reloadSchedule();
            }
          }
        }
        break;

      default:
        if (content != null && content.isNotEmpty) {
          int nMessageType = lParam;
          if (nMessageType < 0 || nMessageType > 31) {
            nMessageType = 0;
          }

          // read text from memory-mapped file
          String strPlayerList = content;

          logI(
              '''PlayerScreenProvider - OnMessageAH Recieve Ad-hoc message:'$strPlayerList'; Current Output:'${AppGlobal.output}'!''');
          var messageParams = strPlayerList.split(';');
          String strEndManual =
              messageParams.isNotEmpty ? messageParams[0] : '';
          String strStatus = messageParams.length > 1 ? messageParams[1] : '';
          String strMessage = messageParams.length > 2 ? messageParams[2] : '';
          String strStartTime =
              messageParams.length > 3 ? messageParams[3] : '';
          String strEndTime = messageParams.length > 4 ? messageParams[4] : '';
          String strCreateTime =
              messageParams.length > 5 ? messageParams[5] : '';
          String strLevel = messageParams.length > 6 ? messageParams[6] : '';
          int nOutput = cBYTEMAX;
          int nEndType = -1;
          int nDelay = 20;
          if (strMessage.contains(':')) {
            var mParams = strMessage.split(':');
            strMessage = mParams.isNotEmpty ? mParams[0] : '';
            String strOutput = mParams.length > 1 ? mParams[1] : '';
            nOutput = int.tryParse(strOutput) ?? cBYTEMAX;
            String strEndType = mParams.length > 2 ? mParams[2] : '';
            nEndType = int.tryParse(strEndType) ?? -1;
            nDelay = int.tryParse(mParams.length > 3 ? mParams[3] : '') ?? 20;
          }
          int nLevel = int.tryParse(strLevel) ?? 0;
          DateTime dtStartTime =
              fromDateTimeFormat(strStartTime) ?? DateTime.now();
          DateTime? dtEndTime = fromDateTimeFormat(strEndTime);
          DateTime? dtCreateTime = fromDateTimeFormat(strCreateTime);
          if (strStatus == '0' || strStatus == '4') {
            if (strStatus == '4') {
              _msgNeedRefresh = (ScheduleList()
                  .messageList
                  .stopAllAndAddAHMessage(
                      strMessage,
                      dtStartTime,
                      dtEndTime!,
                      dtCreateTime!,
                      nLevel,
                      strEndManual == '1',
                      nOutput,
                      nEndType,
                      nDelay));
            } else {
              _msgNeedRefresh = (ScheduleList().messageList.addAHMessage(
                  message: strMessage,
                  startTime: dtStartTime,
                  endTime: dtEndTime!,
                  createTime: dtCreateTime!,
                  level: nLevel,
                  endManual: strEndManual == '1',
                  nOutput: nOutput,
                  endType: nEndType,
                  delay: nDelay));
            }
          } else if (strStatus == '2') {
            ScheduleList().messageList.stopAHMessage(strMessage, nOutput);
          } else if (strStatus == '99') {
            //ScheduleList().messageList.StopAll();
            ScheduleList().messageList.stop(1);
            //PlaySkin.RemoveAHMessageRect();
            //_msgNeedRefresh = cINTMAX;
            _msgNeedRefresh = fMAKEDWORD(cWORDMAX, 1);
            //ResumePlaylist();
          } else if (strStatus == '999') {
            ScheduleList().messageList.stopAll();
            //PlaySkin.RemoveAHMessageRect();
            _msgNeedRefresh = cINTMAX;
            //ResumePlaylist();
          }
        }
        break;
    }
  }

  bool _isEventValid([String strDCMFile = 'dcmplay', String? strCompany]) {
    if (EventFileImpl.isEventExisted(strDCMFile, company: strCompany)) {
      PlayerPublish objPublish = PlayerPublish();
      objPublish.setIncludeDDEContent(true);
      objPublish.publishEvent(strDCMFile);
      return (objPublish.getErrorMessage().isEmpty);
    }

    return false;
  }

  void processDirectNotice(int nMessageType) {
    logI(
        '''PlayerScreenProvider - ProcessDirectNotice Recieve Notice Directly:'$nMessageType'; Current Output:'${AppGlobal.output}'.''');
    if (nMessageType > 0 && nMessageType < 100) {
      if (AppGlobal.output == 80) {
        if (80 == nMessageType) {
          //todo pause play
          //ShowWindow(SW_SHOW);
        } else {
          //ShowWindow(SW_HIDE);
          //todo pause play
        }
      } else {
        if (AppGlobal.output == nMessageType) {
          _bIsPause = false;
          //ShowWindow(SW_SHOW);
        } else {
          _bIsPause = true;
          //StopNotQuit();
          //ShowWindow(SW_HIDE);

          //_PlayerFrame.ShowWindow(SW_SHOW);
        }
      }
    } else {
      if (nMessageType > 99) {
        for (int i = 0; i < _playerZones.length; i++) {
          PlayerZoneImpl pThread = _playerZones.elementAt(i);
          if (pThread.getZone() == 0) {
            //todo refresh zone notify
            /*HWND hwnd = (pThread).GetPlayerHWnd();
            if (hwnd != null) {
              logI('PlayerScreenProvider - ProcessAHDirectNotice Recieve play Zone:'%d'!', pThread.GetZone());
              ::SendMessageTimeout(hwnd, WM_INFORM_REFRESH, (WPARAM)DDE_TYPE, (LPARAM)nMessageType, SMTO_BLOCK, 10000, 0);
            }*/
            break;
          }
        }

        return;
      }
    }
  }

  void videoStatusControl(int nVideoStatus) {
    for (final playerZone in _playerZones) {
      playerZone.videoStatusControl(nVideoStatus);
    }
    for (final player in _floatingPlayers ?? const <FloatingPlayerImpl>[]) {
      for (final playerZone in player.players) {
        playerZone.videoStatusControl(nVideoStatus);
      }
    }
  }

  void tvChannelControl(int nNewChannel) {
    int i;
    for (i = 0; i < _playerZones.length; i++) {
      //PlayerZoneImpl pThread = _playerZones.elementAt(i);
      //::SendMessageTimeout((pThread).GetPlayerHWnd(), WM_INFORM_PAUSE, 2, nNewChannel, SMTO_BLOCK, 10000, 0);
    }
    /*for (i=0; i<_floatingPlayers.length; i++) {
      PlayerZoneImpl pThread = _floatingPlayers.elementAt(i);
      if (pThread != null && AHPlayList.isAHMessage((pThread).getZone()))
      {
        ::SendMessageTimeout((pThread).GetPlayerHWnd(), WM_INFORM_PAUSE, 2, nNewChannel, SMTO_BLOCK, 10000, 0);
      }
    }*/
  }

  void processAHDirectNotice(int nMessageType, String? strPlayerList) {
    logI(
        '''PlayerScreenProvider - ProcessAHDirectNotice Recieve Ad-hoc message Directly:'$nMessageType'; Current Output:'${AppGlobal.output}'.''');
    if (nMessageType < 0 || nMessageType > 31) {
      nMessageType = 0;
    }

    //logI('PlayerScreenProvider - ProcessAHDirectNotice Recieve Data:'%s'.', strPlayerListFull);
    if (strPlayerList != null && strPlayerList.isNotEmpty) {
      logI(
          '''PlayerScreenProvider - ProcessAHDirectNotice Recieve Ad-hoc message:'$strPlayerList'; Current Output:'${AppGlobal.output}'.''');
      String strMessage = strPlayerList;
      String strStatus = '0';
      bool bHasNext = false;

      List<String> messageParams = strPlayerList.split(';');
      if (messageParams.isNotEmpty) {
        strMessage = messageParams.isNotEmpty ? messageParams[0] : '';
        bHasNext = messageParams.length > 2;
        strStatus = messageParams.length > 1 ? messageParams[1] : '0';
      }
      int nOutput = -1;
      int nEndType = -1;
      int nDelay = 20;
      if (strMessage.contains(':')) {
        var mParams = strMessage.split(':');
        strMessage = mParams.isNotEmpty ? mParams[0] : '';
        if (mParams.length > 1) {
          nOutput = int.tryParse(mParams[1]) ?? -1;
        }
        if (mParams.length > 2) {
          nEndType = int.tryParse(mParams[2]) ?? -1;
        }
        if (mParams.length > 3) {
          nDelay = int.tryParse(mParams[3]) ?? 20;
        }
      }

      int nAction = int.tryParse(strStatus) ?? 0;
      if (!AHMessageImpl.isValidMessage(strMessage, nAction)) {
        logI(
            '''PlayerScreenProvider - ProcessAHDirectNotice - invalid ad-hoc message:'$strMessage'; need to resend from server; Current Output:'${AppGlobal.output}'.''');
        return;
      }

      switch (nAction) {
        case 0:
        case 3:
        case 4:
          {
            if (nAction == 3) {
              if (!ScheduleList().hasContentType(cLIGHTBOXTYPE)) {
                return;
              }
            }

            if (nAction == 4) {
              ScheduleList().messageList.stopAll(nOutput);
            }
            DateTime dtStartTime = DateTime.now();
            DateTime dtEndTime = DateTime.now();
            DateTime dtCreateTime = DateTime.now();
            int nLevel = 0;
            bool bEndManual = true;
            if (bHasNext) {
              bHasNext = messageParams.length > 3;
              String strStartTime =
                  messageParams.length > 2 ? messageParams[2] : '';
              if (strStartTime.isNotEmpty) {
                dtStartTime =
                    fromDateTimeFormat(strStartTime) ?? DateTime.now();
              }
              if (bHasNext) {
                bHasNext = messageParams.length > 4;
                String strEndTime =
                    messageParams.length > 3 ? messageParams[3] : '';
                if (strEndTime.isNotEmpty) {
                  dtEndTime = fromDateTimeFormat(strEndTime) ?? DateTime.now();
                }
                if (bHasNext) {
                  bHasNext = messageParams.length > 5;
                  String strCreateTime =
                      messageParams.length > 4 ? messageParams[4] : '';
                  if (strCreateTime.isNotEmpty) {
                    dtCreateTime =
                        fromDateTimeFormat(strCreateTime) ?? DateTime.now();
                  }
                  if (bHasNext) {
                    bHasNext = messageParams.length > 6;
                    nLevel = int.tryParse(messageParams[5]) ?? 0;
                    if (bHasNext) {
                      bEndManual = messageParams[6] == '0';
                    }
                  }
                }
              }
            }
            _msgNeedRefresh = ScheduleList().messageList.addAHMessage(
                message: strMessage,
                startTime: dtStartTime,
                endTime: dtEndTime,
                createTime: dtCreateTime,
                level: nLevel,
                endManual: bEndManual,
                nOutput: nOutput,
                endType: nEndType,
                delay: nDelay);

            logI(
                '''PlayerScreenProvider - ProcessAHDirectNotice Status: '$strStatus';  Add Ad-hoc message:'$strMessage' to message queue; 
          Current Output:'${AppGlobal.output}', End By: '$nEndType', Delay: '$nDelay'.''');
          }
          break;

        case 2:
          ScheduleList().messageList.stopAHMessage(strMessage, nOutput);
          break;
        case 82:
          logI(
              '''PlayerScreenProvider - Try to pause video, current video status: '$_lVideoStatus'.''');
          if (_lVideoStatus == 0) {
            _lVideoStatus = 1; //pause video
          }
          break;
        case 83:
          logI(
              '''PlayerScreenProvider - Try to resume video, current video status: '$_lVideoStatus'.''');
          if (_lVideoStatus == 1) {
            _lVideoStatus = 2; //resume video
          }
          break;
        case 84:
          logI(
              '''PlayerScreenProvider - Try to change TV channel to: '$strMessage'.''');
          _lTVChannel = int.tryParse(strMessage) ?? 0;
          break;

        case 99:
          //ScheduleList().messageList.StopAll();
          ScheduleList().messageList.stop(1);
          //PlaySkin.RemoveAHMessageRect();
          //_msgNeedRefresh = cINTMAX;
          _msgNeedRefresh = fMAKEDWORD(cWORDMAX, 1);
          //ResumePlaylist();
          break;
        case 999:
          logI('PlayerScreenProvider - return to schedule.');
          ScheduleList().messageList.stopAll();
          //PlaySkin.RemoveAHMessageRect();
          _msgNeedRefresh = cINTMAX;
          if (_lVideoStatus == 1) {
            _lVideoStatus = 2; //resume video
          }
          //ResumePlaylist();
          break;
      }
    }
  }

  void processContentTaskNotice([int nTask = 3]) {
    logI('Starting Content Clean or Log Thread!!!');
    final workerConfig = AppGlobal.snapshot();
    unawaited(() async {
      try {
        await workerManager.executeGentle((_) async {
          AppGlobal.applyWorkerConfig(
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
            dayPath: workerConfig['dayPath']?.toString(),
            contentListPath: workerConfig['contentListPath']?.toString(),
            linkagePath: workerConfig['linkagePath']?.toString(),
            ddeDataPath: workerConfig['ddeDataPath']?.toString(),
            ddeXmlPath: workerConfig['ddeXmlPath']?.toString(),
            siteContentPath: workerConfig['siteContentPath']?.toString(),
            roomEventPath: workerConfig['roomEventPath']?.toString(),
            lobbyPath: workerConfig['lobbyPath']?.toString(),
          );
          await ContentFileImpl.empty().contentClearByCalendar();
        });
      } catch (error, stackTrace) {
        logE('Content cleanup failed: $error', error, stackTrace);
      }
    }());
  }

  void processFormatNotice() {
    logI('Process Format Notice!!!');

    ScheduleList().saveState();
    stopTimer();
    stopNotQuit();

    logI('Starting Format Thread!!!');
    //todo format data disk
    /*try {
      FormatAction.SetNotifyWnd(this.GetSafeHwnd());
      FormatAction.SetTask(1);
      FormatAction.Start();
    }catch(_){}

    for (int i=0; i<_playerZones.length; i++) {
      PlayerZoneImpl pThread = _playerZones.elementAt(i);
      HWND hwnd = (pThread).GetPlayerHWnd();
      if (hwnd != null) {
        ::MoveWindow(hwnd, 0, 0, 0, 0, false);
      }
    }*/
    resetFirstFinished();
    {
      _bIsPause = false;
      ScheduleList().resetStartDateTime();
      ScheduleList().currEvent = '';
      ScheduleList().loadSchedule();

      _bIsPlaying = true;
      _readyForPlay();
    }
    //StartTimer(PLAYING_TIMER, PLAYING_DURATION);
  }

  void processOneKeyNotice(int nKey) {
    logI('''Process One Key Notice; Command ID:'$nKey'.''');
    if (nKey == 0) {
      if (_bIsSound) {
        return;
      }

      _bIsSound = true;
      playMusic();
    } else {
      for (int i = 0; i < _playerZones.length; i++) {
        //todo one key
        /*PlayerZoneImpl pThread = _playerZones.elementAt(i);
        HWND hwnd = (pThread).GetPlayerHWnd();
        if (hwnd != null) {
          logI('Change Zone:'%d' By Command ID:'%d'!!!', pThread.GetZone(), nKey);
          ::PostMessage(hwnd, WM_INFORM_ONEKEY, (WPARAM)nKey, 0);
          //::SendMessageTimeout(hwnd, WM_INFORM_ONEKEY, (WPARAM)nKey, 0, SMTO_BLOCK, 10000, 0);
        }*/
      }
    }
  }

  void processRefreshNotice(int nZone) {
    logI('''Process Refresh Notice; Zone ID:'$nZone'.''');
    //todo refresh notify
    /*if (nZone == 0xFF) {
      for (int i=0; i<_playerZones.length; i++) {
        PlayerZoneImpl pThread = _playerZones.elementAt(i);
        HWND hwnd = (pThread).GetPlayerHWnd();
        if (hwnd != null)
        {
          logI('Refresh Zone:'%d'!!!', pThread.GetZone());
          ::PostMessage(hwnd, WM_INFORM_REFRESH, 0, 0);
        }
      }
    } else{
      for (int i=0; i<_playerZones.length; i++) {
        PlayerZoneImpl pThread = _playerZones.elementAt(i);
        if (pThread.getZone() == nZone)// && pThread.GetContentType() == LIGHTBOX_TYPE
        {
          HWND hwnd = (pThread).GetPlayerHWnd();
          if (hwnd != null)
          {
            logI('Refresh Zone:'%d'!!!', pThread.GetZone());
            ::PostMessage(hwnd, WM_INFORM_REFRESH, 0, 0);
          }
        }
      }
    }*/
  }

  void processContentUpdateNotice(int nMessageType) {
    if (cSyncDDEDATA != nMessageType) {
      return;
    }

    //todo content update notice
    /*for (int i=0; i<_playerZones.length; i++) {
      PlayerZoneImpl pThread = _playerZones.elementAt(i);
      HWND hwnd = (pThread).GetPlayerHWnd();
      if (hwnd != null)
      {
        logI('Zone:'%d' Content Updated!!!', pThread.GetZone());
        ::PostMessage(hwnd, WM_INFORM_REFRESH, (WPARAM)DDE_TYPE, 1);
      }
      //break;
    }*/
  }
}
