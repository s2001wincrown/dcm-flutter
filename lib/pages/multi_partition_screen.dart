import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui';

import 'package:dcm/backend/app.dart';
import 'package:dcm/backend/constants.dart';
import 'package:dcm/backend/models/app_global.dart';
import 'package:dcm/backend/models/player_global.dart';
import 'package:dcm/backend/net/netdef.dart';
import 'package:dcm/backend/providers/player_screen_provider.dart';
import 'package:dcm/backend/services/app_watchdog.dart';
import 'package:dcm/backend/services/app_skin_impl.dart';
import 'package:dcm/backend/services/content_imp_instance.dart';
import 'package:dcm/backend/services/player_register_impl.dart';
import 'package:dcm/backend/utils/disk_manager.dart';
import 'package:dcm/backend/utils/l10n_utils.dart';
import 'package:dcm/backend/utils/log_utils.dart';
import 'package:dcm/backend/utils/utils.dart';
import 'package:dcm/backend/xmlfile/inifile.dart';
import 'package:dcm/pages/home.dart';
import 'package:dcm/pages/initial_setup_page.dart';
import 'package:dcm/pages/settings/settings_page.dart';
import 'package:dcm/widgets/floating_player.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_screenutil/flutter_screenutil.dart';
import 'package:path/path.dart' as path;
import 'package:provider/provider.dart';
import 'package:worker_manager/worker_manager.dart';

const String kContentSyncCommandPortName = 'content_sync_command_port';
void _notifyContentSyncIsolateCommand(int nCmd, int ntype, [String? content]) {
  final SendPort? sendPort =
      IsolateNameServer.lookupPortByName(kContentSyncCommandPortName);
  logI(
      'multi_partition_screen _notifyContentSyncIsolateCommand: sendPort ${sendPort != null}, nCmd: $nCmd, ntype: $ntype, content: $content');
  var messageInfo = MessageInfo();
  messageInfo.messageID = nCmd;
  messageInfo.status = ntype;
  messageInfo.messageName = content ?? '';
  String msgInfo = jsonEncode(messageInfo.toJson());
  sendPort?.send(msgInfo);
}

class DigitalSignageApp extends StatelessWidget {
  const DigitalSignageApp({Key? key, this.playerOnly = false}) : super(key: key);

  /// 次要显示器引擎直接进入播放界面，不显示初始设置页
  /// （初始设置只由主引擎负责）。
  final bool playerOnly;

  @override
  Widget build(BuildContext context) {
    ScreenUtil.init(context);
    return MaterialApp(
      shortcuts: {
        // override the default behavior of arrow and space key
        LogicalKeySet(LogicalKeyboardKey.arrowLeft): const NoOpIntent(),
        LogicalKeySet(LogicalKeyboardKey.arrowRight): const NoOpIntent(),
        LogicalKeySet(LogicalKeyboardKey.arrowUp): const NoOpIntent(),
        LogicalKeySet(LogicalKeyboardKey.arrowDown): const NoOpIntent(),
        LogicalKeySet(LogicalKeyboardKey.space): const NoOpIntent(),
      },
      actions: {
        // bind Intent to NoOpAction
        NoOpIntent: NoOpAction(),
      },
      title: 'Digital Signage Player',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        primarySwatch: Colors.blue,
      ),
      home: playerOnly
          ? const DigitalSignageScreen()
          : (App().needsInitialSetup
              ? InitialSetupPage(
                  onCompleted: (context) {
                    Navigator.of(context).pushReplacement(
                      MaterialPageRoute(
                        builder: (_) => const DigitalSignageScreen(),
                      ),
                    );
                  },
                )
              : const DigitalSignageScreen()),
    );
  }
}

class DigitalSignageScreen extends StatefulWidget {
  const DigitalSignageScreen({Key? key}) : super(key: key);

  @override
  State<DigitalSignageScreen> createState() => _DigitalSignageScreenState();

  static void Function()? refresh;
}

bool shouldTriggerDoubleTapExit({
  required DateTime now,
  required DateTime? lastTap,
  required Duration window,
  required bool mounted,
  required bool isExiting,
}) {
  if (!mounted || isExiting || lastTap == null) {
    return false;
  }
  return now.difference(lastTap) <= window;
}

class _DigitalSignageScreenState extends State<DigitalSignageScreen> {
  int currentShowIndex = 0;
  int nextShowIndex = 0;
  static const Duration _doubleTapWindow = Duration(milliseconds: 300);
  static const Duration _menuTimeout = Duration(seconds: 5);
  final _focusNode = FocusNode();
  Timer? _menuTimer;
  Timer? _removableStorageTimer;
  DateTime? _lastTap;
  bool _showMenu = false;
  bool _isExiting = false;
  bool _forceRebuild = false;
  bool _isCheckingRemovableStorage = false;
  Set<String> _knownRemovableStoragePaths = {};

  /// 只有主输出（主引擎）负责系统级操作：沉浸模式、U 盘导入、菜单与退出。
  bool get _isPrimaryOutput => AppGlobal.output == 0;

  @override
  void initState() {
    super.initState();
    if (_isPrimaryOutput) {
      _hideSystemUI();
      _startRemovableStorageMonitoring();
    }
    DigitalSignageScreen.refresh = () => setState(() => _forceRebuild = true);
    // Preload uses `context` (e.g. `precacheImage`), so run it after
    // the first frame to avoid accessing InheritedWidgets during initState.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      // playImm 链路中的 native_window_set_bounds（Window.bounds=）会在原生
      // 侧同步回调 Flutter 帧调度（ffiClosure -> PlatformDispatcher._beginFrame）。
      // 若在 postFrameCallback（帧处理进行中）内同步执行，调度器重入触发
      // 'schedulerPhase == SchedulerPhase.idle' 断言，playImm 被中断，
      // 启动停在开始画面。延迟到当前帧完全结束后再启动播放链。
      Future<void>.delayed(Duration.zero, () {
        Provider.of<PlayerScreenProvider>(context, listen: false)
            .playImm()
            .catchError((Object e, StackTrace s) {
          logE('DigitalSignageScreen - playImm failed: $e', e, s);
        });
      });
      _focusNode.requestFocus();
      //_preloadAllContents();
    });

    //_startPlaylist();
  }

  // 隐藏系统UI元素
  void _hideSystemUI() {
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
    SystemChrome.setPreferredOrientations([
      DeviceOrientation.landscapeRight,
      DeviceOrientation.landscapeLeft,
    ]);
  }

  String _normalizeStoragePath(String storagePath) {
    final normalized = path.normalize(storagePath);
    return Platform.isWindows ? normalized.toLowerCase() : normalized;
  }

  Future<void> _startRemovableStorageMonitoring() async {
    try {
      final storagePaths = await DiskManager.getRemovableStoragePaths();
      if (!mounted) return;
      _knownRemovableStoragePaths =
          storagePaths.map(_normalizeStoragePath).toSet();
      _removableStorageTimer = Timer.periodic(
        const Duration(seconds: 5),
        (_) => _checkForNewRemovableStorage(),
      );
    } on Object catch (error, stackTrace) {
      logE('Failed to start removable storage monitoring: $error', error,
          stackTrace);
    }
  }

  Future<void> _checkForNewRemovableStorage() async {
    if (!mounted || _isExiting || _isCheckingRemovableStorage) return;

    _isCheckingRemovableStorage = true;
    try {
      final storagePaths = await DiskManager.getRemovableStoragePaths();
      if (!mounted) return;

      final currentPaths = storagePaths.map(_normalizeStoragePath).toSet();
      final insertedPaths = storagePaths
          .where((storagePath) => !_knownRemovableStoragePaths
              .contains(_normalizeStoragePath(storagePath)))
          .toList();
      _knownRemovableStoragePaths = currentPaths;

      for (final storagePath in insertedPaths) {
        await _handleInsertedStorage(storagePath);
        if (!mounted || _isExiting) return;
      }
    } on Object catch (error, stackTrace) {
      logE('Failed to check removable storage: $error', error, stackTrace);
    } finally {
      _isCheckingRemovableStorage = false;
    }
  }

  Future<void> _handleInsertedStorage(String storagePath) async {
    final importedServer = await _importServerSettings(storagePath);
    if (importedServer) {
      try {
        await _reinitializePlayerSettings();
      } on Object catch (error, stackTrace) {
        logE('Failed to reinitialize player from removable Server.txt: $error',
            error, stackTrace);
      }
    }
    await _startUsbContentImport(storagePath);
  }

  Future<bool> _importServerSettings(String storagePath) async {
    final sourcePath =
        path.join(storagePath, PlayerRegisterImpl.serverConfigFileName);
    final source = File(sourcePath);
    if (!await source.exists()) return false;

    try {
      final serverFile = IniFile();
      await serverFile.loadFile(sourcePath);
      if (serverFile.sections.isEmpty) return false;

      final settings =
          await PlayerRegisterImpl.getPlayerInformation(storagePath);
      final serverUri = Uri.tryParse(settings.pHttpLink.trim());
      if (serverUri == null ||
          !serverUri.isAbsolute ||
          serverUri.host.isEmpty ||
          (serverUri.scheme != 'http' && serverUri.scheme != 'https')) {
        return false;
      }

      final targetPath = path.join(
          AppGlobal.appDataPath, PlayerRegisterImpl.serverConfigFileName);
      await Directory(path.dirname(targetPath)).create(recursive: true);
      await source.copy(targetPath);
      logI('Imported Server.txt from removable storage: $sourcePath');
      return true;
    } on Object catch (error, stackTrace) {
      logE('Failed to import Server.txt from $sourcePath: $error', error,
          stackTrace);
      return false;
    }
  }

  Future<void> _reinitializePlayerSettings() async {
    await resetPlayerSettings();
    if (!await checkAppSetting()) {
      throw StateError(
          'Failed to initialize settings from removable Server.txt');
    }
    if (!await loadAppSetting(App().uniqueKey)) {
      throw StateError('Failed to load settings from removable Server.txt');
    }
    PlayerScreenProvider.instance?.reloadSchedule();
  }

  Future<void> _startUsbContentImport(String storagePath) async {
    final desktopIniPath = path.join(storagePath, 'desktop.ini');
    final desktopIniFile = File(desktopIniPath);
    if (!await desktopIniFile.exists()) return;

    try {
      final iniFile = IniFile(desktopIniPath);
      final platformFolder =
          iniFile.readString('.ShellClassInfo', 'DCMPlatformFolder');
      if (platformFolder.trim().isEmpty) return;

      final strTaskFile = path.join(AppGlobal.settingPath, 'DCMtask.xml');
      final config = AppGlobal.snapshot();
      unawaited(workerManager.executeGentle((_) async {
        try {
          AppGlobal.applyWorkerConfig(
            appDataPath: config['appDataPath'] as String?,
            openPath: config['openPath'] as String?,
            imagePath: config['imagePath'] as String?,
            vcdPath: config['vcdPath'] as String?,
            ppPath: config['ppPath'] as String?,
            flashPath: config['flashPath'] as String?,
            webPath: config['webPath'] as String?,
            textPath: config['textPath'] as String?,
            imageSettingPath: config['imageSettingPath'] as String?,
            clockPath: config['clockPath'] as String?,
            weatherPath: config['weatherPath'] as String?,
            siteContentPath: config['siteContentPath'] as String?,
            dayPath: config['dayPath'] as String?,
            settingPath: config['settingPath'] as String?,
            tempPath: config['tempPath'] as String?,
            logPath: config['logPath'] as String?,
            contentListPath: config['contentListPath'] as String?,
            linkagePath: config['linkagePath'] as String?,
            ddeDataPath: config['ddeDataPath'] as String?,
            ddeXmlPath: config['ddeXmlPath'] as String?,
            roomEventPath: config['roomEventPath'] as String?,
            lobbyPath: config['lobbyPath'] as String?,
            globalSetting: config['globalSetting'] as int?,
            copyFileRetries: config['copyFileRetries'] as int?,
          );
          initFileLogger(AppGlobal.appDataPath);
          App().contentTypeManager.loadContentTypes();
          await ContentImpInstance.processTask(
            storagePath,
            '',
            strTaskFile,
            USBImportStatus.notImport,
            0,
          );
        } on Object catch (error, stackTrace) {
          logE('USB content import failed from $storagePath: $error', error,
              stackTrace);
        }
      }));
      logI('Started USB content import from $storagePath');
    } on Object catch (error, stackTrace) {
      logE('Failed to start USB content import from $storagePath: $error',
          error, stackTrace);
    }
  }

  Future<void> _exitApplication() async {
    logI('multi_partition_screen _exitApplication: _isExiting $_isExiting');
    if (!mounted || _isExiting) {
      return;
    }

    _isExiting = true;
    _menuTimer?.cancel();
    _removableStorageTimer?.cancel();

    // Notify the supervisor before cleanup, which can fail in release builds.
    await AppWatchdog.markUserExit();
    try {
      PlayerScreenProvider.instance?.release();
    } on Object catch (error, stackTrace) {
      logE('multi_partition_screen player release failed: $error', error,
          stackTrace);
    }
    try {
      _notifyContentSyncIsolateCommand(PlayerNotice.ePLAYCLOSENOTICE.index, 0);
    } on Object catch (error, stackTrace) {
      logE('multi_partition_screen content sync shutdown failed: $error', error,
          stackTrace);
    }
    await Future<void>.delayed(const Duration(seconds: 1));

    if (Platform.isAndroid || Platform.isIOS) {
      try {
        await SystemNavigator.pop();
      } on Object catch (error, stackTrace) {
        logE('multi_partition_screen platform exit failed: $error', error,
            stackTrace);
        exit(0);
      }
    } else {
      exit(0);
    }
  }

  void _showFloatingMenu() {
    if (!mounted || _isExiting) return;
    _menuTimer?.cancel();
    setState(() => _showMenu = true);
    _menuTimer = Timer(_menuTimeout, _hideFloatingMenu);
  }

  void _hideFloatingMenu() {
    _menuTimer?.cancel();
    if (mounted) {
      setState(() => _showMenu = false);
    }
  }

  Future<void> _openSettings() async {
    _hideFloatingMenu();
    await Navigator.of(context).push(
      MaterialPageRoute(builder: (_) => const SettingsPage()),
    );
    if (mounted) {
      _focusNode.requestFocus();
    }
  }

  Future<void> _reinitialize() async {
    _hideFloatingMenu();
    await Navigator.of(context).pushReplacement(
      MaterialPageRoute(
        builder: (_) => InitialSetupPage(
          reloadSettings: true,
          onCompleted: (context) {
            Navigator.of(context).pushReplacement(
              MaterialPageRoute(
                builder: (_) => const DigitalSignageScreen(),
              ),
            );
          },
        ),
      ),
    );
  }

  Future<void> _handleScreenTap() async {
    if (!mounted || _isExiting) {
      return;
    }

    // 次要输出不提供设置/退出菜单，避免多个引擎同时操作配置。
    if (!_isPrimaryOutput) {
      return;
    }

    SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);

    final now = DateTime.now();
    final lastTap = _lastTap;
    _lastTap = now;

    if (shouldTriggerDoubleTapExit(
      now: now,
      lastTap: lastTap,
      window: _doubleTapWindow,
      mounted: mounted,
      isExiting: _isExiting,
    )) {
      _showFloatingMenu();
    }
  }

  void _handleKeyEvent(KeyEvent event) {
    if (!_isPrimaryOutput) {
      return;
    }
    if (event is KeyDownEvent &&
        event.logicalKey == LogicalKeyboardKey.escape) {
      _exitApplication();
    }
  }

  // Handle the platform back action separately from the on-screen menu.
  Future<void> _onPopInvokedWithResult(bool didPop, Object? result) async {
    if (didPop) return;
    await _exitApplication();
  }

  @override
  void dispose() {
    logI('multi_partition_screen dispose');
    _isExiting = true;
    _menuTimer?.cancel();
    _removableStorageTimer?.cancel();
    _focusNode.dispose();
    if (_isPrimaryOutput) {
      workerManager.dispose();
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (_forceRebuild) {
      _forceRebuild = false;
      void rebuild(Element e) {
        e.markNeedsBuild();
        e.visitChildren(rebuild);
      }

      (context as Element).visitChildren(rebuild);
    }

    double screenWidth;
    double screenHeight;
    final mq = MediaQuery.of(context);
    logD(
        'multi_partition_screen - MediaQuery size: (${mq.size.width} x ${mq.size.height}), devicePixelRatio: ${mq.devicePixelRatio}, _forceRebuild: $_forceRebuild');
    if (playSkin.monitorRect.isEmpty) {
      playSkin.setMonitorRect(mq.size);
      screenWidth = mq.size.width;
      screenHeight = mq.size.height;
    } else {
      screenWidth = playSkin.monitorRect.width;
      screenHeight = playSkin.monitorRect.height;
    }
    logD(
        'multi_partition_screen - main screen size: ($screenWidth x $screenHeight), player screen size: (${playSkin.monitorRect.width} x ${playSkin.monitorRect.height})');

    return KeyboardListener(
      focusNode: _focusNode,
      onKeyEvent: _handleKeyEvent,
      child: PopScope(
        canPop: false,
        onPopInvokedWithResult: _onPopInvokedWithResult,
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: _handleScreenTap,
          child: Scaffold(
            backgroundColor: Utils.fromRGB(AppGlobal.clrBGColor),
            body: Consumer<PlayerScreenProvider>(
              builder:
                  (BuildContext context, playerScreenProvider, Widget? child) {
                if (!playerScreenProvider.isValidForPlay()) {
                  return Stack(
                    children: [
                      Container(color: Utils.fromRGB(AppGlobal.clrBGColor)),
                      _floatingMenuOverlay(),
                    ],
                  );
                }
                return LayoutBuilder(
                  builder: (context, constraints) {
                    return SizedBox(
                      width: double.infinity,
                      height: double.infinity,
                      child: Stack(
                        children: <Widget>[
                          Positioned.fill(
                            child: Builder(
                              builder: (context) {
                                final currentLayout =
                                    playerScreenProvider.getPlayingZones();

                                return Stack(
                                  children: currentLayout.map((partition) {
                                    final left = partition.getRect().left;
                                    final top = partition.getRect().top;
                                    final w = partition.getRect().width;
                                    final h = partition.getRect().height;
                                    /*var left = 0.00;
                                  var top = 0.00;
                                  var w = mq.size.width / 2;
                                  var h = mq.size.height;
                                  if (partition.getZone() > 0) {
                                    left = mq.size.width / 2;
                                    top = 0;
                                    w = mq.size.width / 2;
                                    h = mq.size.height;
                                    }*/

                                    /*logD(
                                      'multi_partition_screen - Render partition ${partition.getZone()} at ($left, $top) with size ($w x $h)');*/

                                    return Positioned(
                                      left: left,
                                      top: top,
                                      width: w,
                                      height: h,
                                      child: Container(
                                        width: w,
                                        height: h,
                                        decoration: BoxDecoration(
                                          color: Utils.fromRGB(
                                              AppGlobal.clrBGColor),
                                          border: null,
                                          borderRadius: BorderRadius.zero,
                                        ),
                                        child: SizedBox(
                                          width: w,
                                          height: h,
                                          child: partition.renderZone(),
                                        ),
                                      ),
                                    );
                                  }).toList(),
                                );
                              },
                            ),
                          ),
                          Positioned.fill(
                            child: Builder(
                              builder: (context) {
                                final floatingPlayers =
                                    playerScreenProvider.getFloatingPlayers();
                                return Stack(
                                  children: floatingPlayers.map((player) {
                                    final rect = player.playerRect;
                                    logD(
                                        'multi_partition_screen - Render floating player ${player.getZone()} at (${rect.left}, ${rect.top}) with size (${rect.width} x ${rect.height})');
                                    return Positioned.fromRect(
                                      rect: rect,
                                      child: SizedBox(
                                        width: rect.width,
                                        height: rect.height,
                                        child: FloatingPlayer(
                                          output: player.output,
                                        ),
                                      ),
                                    );
                                  }).toList(),
                                );
                              },
                            ),
                          ),
                          _floatingMenuOverlay(),
                        ],
                      ),
                    );
                  },
                );
              },
            ),
          ),
        ),
      ),
    );
  }

  Widget _floatingMenuOverlay() {
    if (!_showMenu) return const SizedBox.shrink();

    return Positioned(
      left: 0,
      right: 0,
      bottom: 32,
      child: Center(
        child: Card(
          margin: EdgeInsets.zero,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                _menuButton(Icons.settings_outlined, '设置'.l10n, _openSettings),
                _menuButton(Icons.refresh, '重新初始化'.l10n, _reinitialize),
                _menuButton(Icons.exit_to_app, '退出'.l10n, _exitApplication),
                _menuButton(Icons.arrow_back, '返回'.l10n, _hideFloatingMenu),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _menuButton(IconData icon, String label, VoidCallback onPressed) {
    return TextButton.icon(
      onPressed: onPressed,
      icon: Icon(icon),
      label: Text(label),
    );
  }
}
