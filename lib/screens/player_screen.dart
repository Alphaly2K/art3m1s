import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';
import 'package:macos_window_utils/macos/ns_window_delegate.dart';
import 'package:macos_window_utils/ns_window_delegate_handler/ns_window_delegate_handle.dart';
import 'package:macos_window_utils/window_manipulator.dart';
import 'package:window_manager/window_manager.dart';

import '../adaptive/feedback.dart';
import '../controllers/mobile_touchpad.dart';
import '../controllers/ps5_game_sessions.dart';
import '../controllers/ps5_input.dart';
import '../controllers/two_finger_gesture.dart';
import '../controllers/wheel_input.dart';
import '../engine/backends/artemis/art3m1s_engine_runtime.dart';
import '../engine/backends/artemis/artemis_v2_engine_runtime.dart';
import '../engine/backends/katze/katze_engine_runtime.dart';
import '../engine/backends/rfvp/rfvp_engine_runtime.dart';
import '../engine/backends/renpy/renpy_engine_runtime.dart';
import '../engine/backends/ethornell/ethornell_engine_runtime.dart';
import '../engine/backends/rnscripter/rnscripter_engine_runtime.dart';
import '../engine/backends/sena/sena_engine_runtime.dart';
import '../engine/backends/siglus/siglus_engine_runtime.dart';
import '../engine/engine_runtime.dart';
import '../engine/engine_runtime_factory.dart';
import '../models/game_engine.dart';
import '../models/game_entry.dart';
import '../models/input_gate.dart';
import '../models/render_output.dart';
import '../models/translation_settings.dart';
import '../providers/library_provider.dart';
import '../providers/settings_provider.dart';
import '../services/app_data_paths.dart';
import '../services/game_manifest.dart';
import '../services/logger.dart';
import '../services/profiler_snapshot.dart';
import '../services/text_translation_service.dart';
import '../shell/desktop_shell_mode.dart';
import '../widgets/engine_dialog.dart';
import '../widgets/mobile_game_cursor.dart';
import '../widgets/mobile_touchpad_surface.dart';
import '../widgets/player_hud.dart';
import '../widgets/ps5_player_menu.dart';
import '../widgets/profiler_overlay.dart';

class PlayerScreen extends ConsumerStatefulWidget {
  final String gameId;
  final String? title;
  final String projectPath;
  final GameSource source;
  final GameEngineKind engine;
  final bool translationEnabled;
  final String translationPatchPath;
  final bool environmentPatchEnabled;
  final bool ps5BigScreen;
  final EngineSessionState sessionState;
  final Ps5GameSessionHandoff? sessionHandoff;
  final VoidCallback? onFreezeToHome;
  final VoidCallback? onSessionEnded;
  final DateTime addedAt;
  final DateTime? lastPlayedAt;
  final String? screenshotPath;

  /// 输入门控策略（来自资料库条目/项目补丁），默认全放行。
  final InputGatePolicy inputGate;

  /// 项目清单指定的覆盖字体（游戏内相对路径）；空串表示无。
  final String fontOverridePath;

  /// 用户在宿主侧选择的覆盖字体文件（沙箱托管绝对路径）；空串表示无。
  final String fontOverrideFilePath;

  /// 上报给脚本的机种串覆盖（来自资料库条目/项目补丁）；空串跟随项目平台。
  final String reportedOs;

  /// system.ini 启动段（来自该游戏的 manifest）。
  final String runtimePlatform;

  /// KRKR 启动归档的根目录文件名；游戏身份仍由 projectPath 目录决定。
  final String krkrEntryXp3;
  final String katzeScriptEncoding;

  final String? manifestPath;

  @visibleForTesting
  final EngineRuntime? runtimeOverride;

  const PlayerScreen({
    super.key,
    required this.gameId,
    this.title,
    required this.projectPath,
    required this.source,
    this.engine = GameEngineKind.art3m1s,
    required this.translationEnabled,
    required this.translationPatchPath,
    required this.environmentPatchEnabled,
    this.ps5BigScreen = false,
    this.sessionState = EngineSessionState.active,
    this.sessionHandoff,
    this.onFreezeToHome,
    this.onSessionEnded,
    required this.addedAt,
    this.lastPlayedAt,
    this.screenshotPath,
    this.inputGate = InputGatePolicy.full,
    this.fontOverridePath = '',
    this.fontOverrideFilePath = '',
    this.reportedOs = '',
    this.runtimePlatform = 'WINDOWS',
    this.krkrEntryXp3 = '',
    this.katzeScriptEncoding = '',
    this.manifestPath,
    this.runtimeOverride,
  });

  @override
  ConsumerState<PlayerScreen> createState() => _PlayerScreenState();
}

class _PlayerScreenState extends ConsumerState<PlayerScreen>
    with WidgetsBindingObserver, SingleTickerProviderStateMixin {
  late final EngineRuntime _bridge;
  late final int? _artemisMacBackend;
  late final Ticker _gameTicker;
  late final DateTime _sessionStartedAt;
  late final GlobalKey _gameCaptureKey = GlobalKey(debugLabel: 'game-capture');
  late String? _latestScreenshotPath = widget.screenshotPath;
  double _masterVolume = 1;
  bool _screenshotBusy = false;
  String? _screenshotMessage;
  Timer? _screenshotMessageTimer;
  ui.Image? _frameImage;
  bool _sharedTextureReady = false;
  bool _sharedTextureRequested = false;
  bool _sharedTextureResizeInFlight = false;
  bool _sharedTextureResizePending = false;
  Timer? _sharedTextureResizeTimer;
  bool _frameInFlight = false;
  int _pixelFrameGeneration = 0;
  int? _renpyPresentedFrameGeneration;
  (int, int)? _renpyPresentedStage;
  bool _closing = false;
  GameEntry? _activeConfig;
  Future<void>? _translationUpdate;
  int _translationRevision = 0;
  int _stageW = 1280;
  int _stageH = 720;
  final FocusNode _gameFocusNode = FocusNode(debugLabel: 'game-input');
  final Set<int> _mouseButtonsDown = <int>{};
  final Set<int> _cancelledPointerButtons = {};
  final Set<PhysicalKeyboardKey> _sessionHeldKeys = {};
  final Set<int> _activePointers = {};

  /// 各活动指针的最近位置（双指手势中点计算用）。
  final Map<int, Offset> _pointerPositions = {};
  final TwoFingerGestureTracker _twoFingerGesture = TwoFingerGestureTracker();
  final WheelInputQueue _wheelInput = WheelInputQueue();
  bool _twoFingerPointerRouting = false;
  late final MobileTouchpadPointer _touchpadPointer;
  late final ValueNotifier<Offset> _touchpadCursorPosition;
  bool _touchpadDragging = false;

  final _keyboardNode = FocusNode(
    debugLabel: 'hidden-keyboard',
    skipTraversal: true,
    canRequestFocus: false,
  );
  final _keyboardCtrl = TextEditingController();
  String _keyboardLast = '';
  bool _keyboardShown = false;
  bool _engineDialogOpen = false;
  bool _hadGameFocusSurface = false;

  // FPS
  final ValueNotifier<double> _fpsNotifier = ValueNotifier(0);
  final ValueNotifier<ProfilerSnapshot?> _profilerNotifier = ValueNotifier(
    null,
  );
  Timer? _profilerTimer;
  bool _profilerEnabled = false;
  bool _appActive = true;
  bool _windowMinimized = false;
  NSWindowDelegateHandle? _windowDelegate;
  bool _artemisFullscreen = false;
  Completer<void>? _artemisFullscreenExit;
  bool _sessionReadyToRun = false;
  bool _runtimeStarting = false;
  Completer<void> _sessionChanged = Completer<void>();
  bool _gameLoopStarted = false;
  bool _ps5MenuOpen = false;
  DesktopShellController? _desktopShell;
  Future<void> _engineWindowWork = Future<void>.value();
  final Stopwatch _frameClock = Stopwatch();
  int _nextFrameUs = 0;
  int _frameIndex = 0;
  int _fpsWindowStartUs = 0;
  int _fpsWindowFrames = 0;
  static const int _targetFrameUs = 1000000 ~/ 60;
  static const int _maxCatchUpTicks = 8;

  static const _upscalerChannel = MethodChannel('art3m1s/upscaling');
  ({int id, bool anime4k, int width, int height})? _hostUpscaling;

  bool get _useAnime4k =>
      Platform.isMacOS && ref.read(settingsProvider).anime4k;

  bool get _reportsEngineWindowState =>
      _bridge is ArtemisV2EngineRuntime ||
      (_bridge is KatzeEngineRuntime && _isDesktopPlatform);

  bool get _reportsEngineFullscreen =>
      _reportsEngineWindowState || _bridge is RnscripterEngineRuntime;

  @override
  void initState() {
    super.initState();
    Log.startRuntimeSession();
    _sessionReadyToRun =
        widget.sessionHandoff == null && widget.sessionState.isRunning;
    _sessionStartedAt = DateTime.now();
    _artemisMacBackend =
        Platform.isMacOS && widget.engine == GameEngineKind.art3m1s
        ? ref.read(settingsProvider).backend
        : null;
    _bridge =
        widget.runtimeOverride ??
        EngineRuntimeFactory.create(
          engine: widget.engine,
          renderBackend: _artemisMacBackend ?? 3,
          onDialogRequested: _showEngineDialog,
          onWindowAction: _handleEngineWindowAction,
          isRenpyFramePresented: () =>
              _renpyPresentedFrameGeneration == _pixelFrameGeneration,
        );
    if (_bridge is RenpyEngineRuntime) {
      final lifecycle = WidgetsBinding.instance.lifecycleState;
      _appActive = lifecycle == null || lifecycle == AppLifecycleState.resumed;
    }
    if (_reportsEngineWindowState && Platform.isMacOS) {
      _syncArtemisVisibility(WidgetsBinding.instance.lifecycleState);
    }
    if (_reportsEngineFullscreen && Platform.isMacOS) {
      _windowDelegate = WindowManipulator.addNSWindowDelegate(
        _ArtemisPlayerWindowDelegate((minimized) {
          if (_reportsEngineWindowState) _setWindowMinimized(minimized);
        }, _setArtemisFullscreen),
      );
    }
    if (Platform.isMacOS) {
      ref.listenManual(
        settingsProvider.select(
          (settings) => (
            anime4k: settings.anime4k,
            mode: settings.renderOutputMode,
            width: settings.customRenderWidth,
            height: settings.customRenderHeight,
          ),
        ),
        (_, settings) {
          if (!_gameLoopStarted || _closing) return;
          if (settings.anime4k) _sharedTextureRequested = true;
          _scheduleSharedTextureResize();
        },
      );
    }
    _gameTicker = createTicker(_onGameTick);
    _bridge.media.fullscreenVideoBlocking.addListener(_syncGameTicker);
    _touchpadPointer = MobileTouchpadPointer(
      stageWidth: _stageW,
      stageHeight: _stageH,
    );
    _touchpadCursorPosition = ValueNotifier(_touchpadPointer.position);
    WidgetsBinding.instance.addObserver(this);
    _keyboardCtrl.addListener(_onKeyboardInput);
    _lockOrientation();
    _syncGameTicker();
    _init();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _desktopShell = DesktopShellScope.maybeOf(context);
  }

  @override
  void didUpdateWidget(PlayerScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (_closing) return;
    if (_canRefreshTranslation &&
        (oldWidget.translationEnabled != widget.translationEnabled ||
            oldWidget.translationPatchPath != widget.translationPatchPath)) {
      _activeConfig = _activeConfig?.copyWith(
        translationEnabled: widget.translationEnabled,
        translationPatchPath: widget.translationPatchPath,
      );
      if (_translationUpdate != null) {
        _updateTranslation(ref.read(settingsProvider).translation);
      }
    }
    if (oldWidget.sessionState == widget.sessionState) return;
    _sessionChanged.complete();
    _sessionChanged = Completer<void>();
    _sessionReadyToRun = false;
    _releasePointerButtons(suspending: true);
    _endTouchpadDrag();
    if (!widget.sessionState.isRunning) {
      unawaited(_releaseEngineWindow());
      if (_ps5MenuOpen) _ps5MenuOpen = false;
      final handoff = widget.sessionHandoff;
      if (handoff == null) {
        unawaited(_bridge.setSessionState(widget.sessionState));
      } else if (_runtimeStarting) {
        handoff.trackStop(_parkSession(widget.sessionState));
      }
      _syncGameTicker();
      return;
    }
    if (widget.sessionHandoff == null || _runtimeStarting) {
      unawaited(_resumeSession());
    }
  }

  Future<void> _parkSession(EngineSessionState state) async {
    try {
      await _bridge.setSessionState(state);
      if (_bridge case final RenpyEngineRuntime runtime) {
        await runtime.waitForPlaybackToStop();
      }
    } catch (error, stackTrace) {
      Log.error('[Player] 暂停游戏会话失败: $error\n$stackTrace');
      try {
        await _shutdownRuntime();
      } finally {
        if (mounted) _closePlayer();
      }
    }
  }

  Future<void> _resumeSession() async {
    final change = _sessionChanged;
    if (widget.sessionHandoff case final handoff?) {
      await Future.any([handoff.waitForStops(), change.future]);
      if (!mounted || _closing || change != _sessionChanged) return;
    }
    if (_canRefreshTranslation && _translationUpdate != null) {
      await Future.any([_waitForTranslation(), change.future]);
      if (!mounted || _closing || change != _sessionChanged) return;
    }
    final applied = await _bridge.setSessionState(EngineSessionState.active);
    if (!mounted || _closing || change != _sessionChanged) return;
    if (!applied.isRunning) return;
    await _applyFontOverride();
    if (!mounted || _closing || change != _sessionChanged) return;
    _sessionReadyToRun = true;
    _scheduleSharedTextureResize();
    _syncGameTicker();
    _requestGameFocus();
  }

  @override
  Future<ui.AppExitResponse> didRequestAppExit() async {
    if (_bridge case final ArtemisV2EngineRuntime runtime) {
      _closing = true;
      _syncGameTicker();
      await runtime.close();
    }
    return ui.AppExitResponse.exit;
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    final managedVisibility = _reportsEngineWindowState && Platform.isMacOS;
    if (managedVisibility) _syncArtemisVisibility(state);
    // 生命周期 → core：驱动 [autosave allow=1]（切后台自动存档）+ 同步最小化位。
    switch (state) {
      case AppLifecycleState.resumed:
        _appActive = true;
        _syncGameTicker();
        if (widget.sessionState.isRunning) {
          _scheduleSharedTextureResize();
          if (_hadGameFocusSurface && !_gameFocusNode.hasFocus) {
            _requestGameFocus();
          }
          if (!managedVisibility) {
            _bridge.setWindowStateBits(minimized: false);
            _bridge.notifyLifecycle(2); // 回前台
          }
        }
      case AppLifecycleState.paused:
      case AppLifecycleState.hidden:
        _appActive = false;
        _syncGameTicker();
        _endTouchpadDrag();
        if (!managedVisibility) {
          _bridge.setWindowStateBits(minimized: true);
          _bridge.notifyLifecycle(1); // 切后台
        }
      case AppLifecycleState.inactive:
        if (!managedVisibility) _appActive = false;
        _syncGameTicker();
        _endTouchpadDrag();
      case AppLifecycleState.detached:
        _appActive = false;
        _syncGameTicker();
        _endTouchpadDrag();
        if (!managedVisibility) _bridge.notifyLifecycle(0); // 退出
    }
  }

  void _syncArtemisVisibility(AppLifecycleState? state) {
    final lifecycle = switch (state) {
      AppLifecycleState.detached => 0,
      AppLifecycleState.hidden || AppLifecycleState.paused => 1,
      _ => 2,
    };
    _appActive = lifecycle == 2;
    _bridge.notifyLifecycle(_windowMinimized && _appActive ? 1 : lifecycle);
  }

  void _setWindowMinimized(bool minimized) {
    if (_closing || _windowMinimized == minimized) return;
    _windowMinimized = minimized;
    _bridge.setWindowStateBits(minimized: minimized);
    _syncArtemisVisibility(WidgetsBinding.instance.lifecycleState);
    if (minimized) {
      _endTouchpadDrag();
    } else {
      _scheduleSharedTextureResize();
    }
    _syncGameTicker();
  }

  @override
  void didChangeMetrics() {
    _scheduleSharedTextureResize();
  }

  Future<void> _showEngineDialog(EngineDialogRequest request) async {
    if (!mounted || _closing || _engineDialogOpen) return;
    _engineDialogOpen = true;
    try {
      final result = await showEngineDialog(context, request);
      if (mounted && !_closing) {
        if (request.onResult case final submit?) {
          submit(result);
        } else {
          _bridge.submitDialog(result?.accepted == true, result?.text ?? '');
        }
      }
    } finally {
      _engineDialogOpen = false;
      _requestGameFocus();
    }
  }

  Future<void> _init() async {
    try {
      await _initializePlayer();
    } catch (error, stackTrace) {
      Log.error('[Player] 初始化失败: $error\n$stackTrace');
      _bridge.shutdown();
      _reportStartupFailure('游戏启动失败: $error');
    }
  }

  void _reportStartupFailure(String message) {
    if (!mounted || _closing) return;
    if (widget.sessionState.isRunning &&
        ModalRoute.isCurrentOf(context) != false) {
      notify(context, message);
    }
    _closePlayer();
  }

  bool get _canRefreshTranslation =>
      _bridge is RenpyEngineRuntime || _bridge is RnscripterEngineRuntime;

  void _updateTranslation(TranslationSettings settings) {
    final config = _activeConfig!;
    final revision = ++_translationRevision;
    final update = _configureTranslation(config, settings, revision);
    _translationUpdate = _canRefreshTranslation
        ? update.catchError((Object error) {
            Log.warn('[${_bridge.kind.label}] 更新翻译设置失败: $error');
          })
        : update;
  }

  Future<void> _configureTranslation(
    GameEntry config,
    TranslationSettings settings,
    int revision,
  ) async {
    if (!config.translationEnabled ||
        (_canRefreshTranslation && settings.mode == TranslationMode.off)) {
      _bridge.configureTranslation(null);
      return;
    }
    final directory = await AppDataPaths.translationsDirectory();
    if (!mounted || _closing || revision != _translationRevision) return;
    final service = await TextTranslationService.create(
      settings: settings,
      patchPath: config.translationPatchPath,
      cacheFile: File(
        '${directory.path}${Platform.pathSeparator}${config.id}.pb',
      ),
    );
    if (!mounted || _closing || revision != _translationRevision) {
      await service.dispose();
      return;
    }
    _bridge.configureTranslation(service);
  }

  Future<void> _waitForTranslation() async {
    while (mounted && !_closing) {
      final pending = _translationUpdate;
      await pending;
      if (identical(pending, _translationUpdate)) return;
    }
  }

  Future<void> _initializePlayer() async {
    await ref.read(settingsProvider.notifier).ready;
    if (!mounted || _closing) return;
    await _bridge.initialize();
    if (!mounted || _closing) {
      _bridge.shutdown();
      return;
    }
    if (!_bridge.isInitialized) {
      _reportStartupFailure('引擎初始化失败（${_bridge.kind.label}）');
      return;
    }
    final handoff = widget.sessionHandoff;
    if (handoff == null) {
      final appliedState = await _bridge.setSessionState(widget.sessionState);
      if (!mounted || _closing) return;
      _sessionReadyToRun = appliedState.isRunning;
    }
    if (_reportsEngineWindowState) {
      final [fullscreen, minimized] = await Future.wait([
        windowManager.isFullScreen(),
        windowManager.isMinimized(),
      ]);
      if (!mounted || _closing) return;
      _setArtemisFullscreen(fullscreen);
      _setWindowMinimized(minimized);
    } else if (_reportsEngineFullscreen) {
      await _syncEngineFullscreen();
      if (!mounted || _closing) return;
    }

    final settings = ref.read(settingsProvider);
    final baseConfig = GameEntry(
      id: widget.gameId,
      name: widget.gameId,
      path: widget.projectPath,
      source: widget.source,
      engine: widget.engine,
      addedAt: DateTime.fromMillisecondsSinceEpoch(0),
      translationEnabled: widget.translationEnabled,
      translationPatchPath: widget.translationPatchPath,
      environmentPatchEnabled: widget.environmentPatchEnabled,
      inputGate: widget.inputGate,
      fontOverridePath: widget.fontOverridePath,
      fontOverrideFilePath: widget.fontOverrideFilePath,
      reportedOs: widget.reportedOs,
      runtimePlatform: widget.runtimePlatform,
      krkrEntryXp3: widget.krkrEntryXp3,
      katzeScriptEncoding: widget.katzeScriptEncoding,
      manifestPath: widget.manifestPath,
    );
    final config = await GameManifest.loadEntrySettings(baseConfig);
    if (!mounted || _closing) return;
    _activeConfig =
        _canRefreshTranslation &&
            (baseConfig.translationEnabled != widget.translationEnabled ||
                baseConfig.translationPatchPath != widget.translationPatchPath)
        ? config.copyWith(
            translationEnabled: widget.translationEnabled,
            translationPatchPath: widget.translationPatchPath,
          )
        : config;
    _bridge.setDebug(settings.debugMode);
    _bridge.setDamageVisualization(
      settings.debugMode && settings.damageVisualization,
    );
    final runtimePlatform = config.runtimePlatform;

    // Artemis v1 stages files in a process-wide FileProvider until mounting.
    final usesGlobalMount = handoff != null && _bridge is Art3m1sEngineRuntime;
    final prepared = usesGlobalMount ? null : await _prepareProject(config);
    if (!mounted || _closing || (!usesGlobalMount && prepared == null)) return;

    // 存档目录：统一放应用沙箱内，不分 PFS/目录模式。
    // iOS 使用 Documents/Art3m1s/Saves，方便通过 Files app 导入导出。
    //
    // 注意：core 侧已把 s.savepath 前缀拼进相对路径（形如 `savedata/save0001.dat`），
    // 故这里的 saveDir 只是**每个游戏的基准目录**，不再追加 savePath，否则会双重前缀。
    // 用资料库映射中的稳定游戏 ID 作子目录，避免多游戏存档串档。
    await AppDataPaths.ensureInitialized();
    if (!mounted || _closing) {
      _bridge.shutdown();
      return;
    }
    // 资料库 ID 才是游戏身份；不能使用 root.pfs 等常见 basename，
    // 否则不同游戏会共用存档与翻译缓存。
    final gameId = widget.gameId;
    final saves = await AppDataPaths.savesDirectory();
    if (!mounted || _closing) return;
    final saveDir = '${saves.path}${Platform.pathSeparator}$gameId';
    if (!usesGlobalMount) _bridge.setSaveDir(saveDir);

    if (_canRefreshTranslation || config.translationEnabled) {
      final provider = settingsProvider.select(
        (settings) => settings.translation,
      );
      _updateTranslation(ref.read(provider));
      if (_canRefreshTranslation) {
        ref.listenManual(provider, (_, settings) {
          if (!_closing) _updateTranslation(settings);
        });
      }
      await _waitForTranslation();
      if (!mounted || _closing) return;
    }
    // 覆盖字体按局显式安装或清除：Artemis 是进程级全局设置，不能残留到下一局；
    // RFVP 是 per-runtime，后端会在 createRuntime 后自行推送。
    if (handoff != null) {
      if (!await _waitToStartSession(handoff)) return;
    } else if (widget.sessionState.isRunning) {
      await _applyFontOverride();
    }
    if (!mounted || _closing) return;
    final iniContent = usesGlobalMount
        ? await _prepareProject(config)
        : prepared;
    if (!mounted || _closing || iniContent == null) return;
    if (usesGlobalMount) _bridge.setSaveDir(saveDir);
    _parseStageSize(iniContent);

    // 输入门控：项目补丁/资料库条目的环境特化过滤，在 bridge 出口统一生效。
    _bridge.configureInputGate(config.inputGate);

    _bridge.registerFileReader();
    final renderBackend =
        _artemisMacBackend ?? ref.read(settingsProvider).backend;
    _bridge.createRuntime(_stageW, _stageH, backend: renderBackend);
    // 机种上报覆盖（runtime 已建、项目未加载；空串=跟随平台）。
    _bridge.setReportedOs(config.reportedOs);
    _setProfilerEnabled(settings.debugMode && settings.profilerOverlay);
    final loaded = await _bridge.loadProjectBytes(
      iniContent,
      platform: runtimePlatform,
    );
    if (!mounted || _closing) return;
    if (!loaded) {
      _reportStartupFailure('项目加载失败');
      return;
    }

    if (_bridge case final RenpyEngineRuntime runtime) {
      unawaited(
        runtime.exited.then((_) {
          if (mounted) _closePlayer();
        }),
      );
    }

    // 从引擎适配层获取实际舞台尺寸（native 端解析 INI 后的准确值）。
    _stageW = _bridge.stageWidth;
    _stageH = _bridge.stageHeight;
    _touchpadPointer.updateStageSize(_stageW, _stageH);
    _touchpadCursorPosition.value = _touchpadPointer.position;

    // 移动端和 macOS native/ANGLE 把 core 的最终输出提交给 Flutter 外部纹理。
    // macOS CGL 保留原 RGBA 回读路径，旧 core/旧宿主也会自动回退。
    final wantsSharedTexture = switch (_bridge) {
      RenpyEngineRuntime() => false,
      RnscripterEngineRuntime runtime => runtime.supportsSharedTexture,
      EthornellEngineRuntime runtime => runtime.supportsSharedTexture,
      _ =>
        _bridge is AsyncTextureRuntime ||
            Platform.isAndroid ||
            Platform.isIOS ||
            (Platform.isMacOS &&
                (renderBackend != 0 ||
                    _useAnime4k ||
                    widget.engine == GameEngineKind.siglus ||
                    widget.engine == GameEngineKind.sena ||
                    widget.engine == GameEngineKind.katze)),
    };
    if (wantsSharedTexture) {
      _sharedTextureRequested = true;
      if (widget.sessionState.isRunning) await _syncSharedTextureExtent();
    } else {
      _bridge.setRenderQuality(EngineRenderQuality.native);
    }

    if (!mounted || _closing) {
      _bridge.shutdown();
      return;
    }
    _startGameLoop();
    setState(() {});
  }

  Future<Uint8List?> _prepareProject(GameEntry config) async {
    try {
      var runtimeProjectPath = widget.projectPath;
      if (widget.engine == GameEngineKind.krkr &&
          config.krkrEntryXp3.isNotEmpty) {
        final entry = config.krkrEntryXp3;
        if (entry.contains('/') ||
            entry.contains('\\') ||
            !entry.toLowerCase().endsWith('.xp3')) {
          throw StateError('KRKR 启动 XP3 必须是游戏根目录中的文件名');
        }
        final archive = File(
          '${widget.projectPath}${Platform.pathSeparator}$entry',
        );
        if (!await archive.exists()) {
          throw StateError('KRKR 启动 XP3 不存在: $entry');
        }
        runtimeProjectPath = archive.path;
      }
      if (_bridge case final KatzeEngineRuntime runtime) {
        runtime.scriptEncoding = config.katzeScriptEncoding;
      }
      final content = await _bridge.prepareProject(
        projectPath: runtimeProjectPath,
        isArchive: widget.source == GameSource.pfsArchive,
        environmentPatchEnabled: config.environmentPatchEnabled,
        platform: config.runtimePlatform,
      );
      if (content == null) {
        if (mounted && !_closing) {
          Log.error('[Player] 项目资源挂载失败: 未找到可启动的项目入口');
          _reportStartupFailure('项目资源挂载失败');
        }
        return null;
      }
      return content;
    } catch (error) {
      Log.error('[Player] 项目资源挂载失败: $error');
      _reportStartupFailure('项目资源挂载失败: $error');
      return null;
    }
  }

  Future<bool> _waitToStartSession(Ps5GameSessionHandoff handoff) async {
    while (mounted && !_closing) {
      final change = _sessionChanged;
      if (!widget.sessionState.isRunning) {
        await change.future;
        continue;
      }
      await Future.any([handoff.waitForStops(), change.future]);
      if (!mounted || _closing || change != _sessionChanged) continue;
      if (_canRefreshTranslation && _translationUpdate != null) {
        await Future.any([_waitForTranslation(), change.future]);
        if (!mounted || _closing || change != _sessionChanged) continue;
      }
      final applied = await _bridge.setSessionState(EngineSessionState.active);
      if (!mounted || _closing || change != _sessionChanged) continue;
      if (!applied.isRunning) {
        _reportStartupFailure('引擎会话启动失败（${_bridge.kind.label}）');
        return false;
      }
      await _applyFontOverride();
      if (!mounted || _closing || change != _sessionChanged) continue;
      _runtimeStarting = true;
      _sessionReadyToRun = true;
      _syncGameTicker();
      return true;
    }
    return false;
  }

  /// 安装本局覆盖字体；无可用来源或安装失败时清除（Artemis 的覆盖是 core
  /// 进程级全局设置，不能残留到下一局）。
  Future<void> _applyFontOverride() async {
    final resolved = await _resolveFontOverrideBytes();
    if (!mounted || _closing || !widget.sessionState.isRunning) return;
    if (resolved == null) {
      _bridge.clearFontOverride();
      return;
    }
    final (bytes, source) = resolved;
    if (_bridge.setFontOverride(bytes)) {
      Log.info('[字体] 已安装覆盖字体: $source');
    } else {
      Log.warn('[字体] 覆盖字体安装失败（core 过旧或字体非法）: $source');
      _bridge.clearFontOverride();
    }
  }

  /// 覆盖字体字节来源：该游戏条目里用户显式选择的字体文件优先，
  /// 其次是项目清单自带的游戏内字体；都没有返回 null。
  Future<(Uint8List, String)?> _resolveFontOverrideBytes() async {
    final config = _activeConfig;
    if (config == null) return null;
    if (config.fontOverrideFilePath.isNotEmpty) {
      final path = config.fontOverrideFilePath;
      try {
        return (await File(path).readAsBytes(), path);
      } catch (error) {
        Log.warn('[字体] 覆盖字体读取失败: $path: $error');
        return null;
      }
    }
    if (config.fontOverridePath.isNotEmpty) {
      final bytes = await GameManifest.readGameFile(
        config.path,
        config.source,
        config.fontOverridePath,
        engine: config.engine,
      );
      if (bytes == null) {
        Log.warn('[字体] 清单覆盖字体读取失败: ${config.fontOverridePath}');
        return null;
      }
      return (bytes, config.fontOverridePath);
    }
    return null;
  }

  void _parseStageSize(Uint8List ini) {
    final asciiCompatible = String.fromCharCodes(
      ini.map((byte) => byte < 0x80 ? byte : 0x20),
    );
    for (final line in asciiCompatible.split('\n')) {
      final trimmed = line.trim().toUpperCase();
      if (trimmed.startsWith('WIDTH=')) {
        _stageW = int.tryParse(trimmed.split('=').last.trim()) ?? 1280;
      }
      if (trimmed.startsWith('HEIGHT=')) {
        _stageH = int.tryParse(trimmed.split('=').last.trim()) ?? 720;
      }
    }
  }

  void _startGameLoop() {
    _frameClock
      ..reset()
      ..start();
    _nextFrameUs = _targetFrameUs;
    _frameIndex = 0;
    _fpsWindowStartUs = 0;
    _fpsWindowFrames = 0;
    _gameLoopStarted = true;
    _syncGameTicker();
  }

  ({int width, int height}) _renderOutputExtent(RenderOutputMode mode) {
    final physicalSize = View.of(context).physicalSize;
    final settings = ref.read(settingsProvider);
    return resolveRenderOutputExtent(
      mode: mode,
      stageWidth: _stageW,
      stageHeight: _stageH,
      physicalViewWidth: physicalSize.width,
      physicalViewHeight: physicalSize.height,
      customWidth: settings.customRenderWidth,
      customHeight: settings.customRenderHeight,
    );
  }

  ({int width, int height}) _desiredSharedTextureExtent() {
    final mode = ref.read(settingsProvider).renderOutputMode;
    final denseText =
        _bridge is ArtemisV2EngineRuntime ||
        _bridge is RfvpEngineRuntime ||
        _bridge is SiglusEngineRuntime;
    if (Platform.isMacOS ? !denseText : !_bridge.supportsSpatialUpscaling) {
      return _renderOutputExtent(RenderOutputMode.original);
    }
    if (!Platform.isMacOS) return _renderOutputExtent(mode);
    final target = _renderOutputExtent(mode);
    final fit = math.min(target.width / _stageW, target.height / _stageH);
    // Use some of the output pixel budget for native text and leave the
    // remaining scale to the Host's post-processing passes.
    final density = math.min(2.0, math.sqrt(fit));
    return (
      width: (_stageW * density).floor(),
      height: (_stageH * density).floor(),
    );
  }

  void _configureRenderOutput(({int width, int height}) extent) {
    final hasLargerTarget = extent.width > _stageW && extent.height > _stageH;
    if (Platform.isMacOS ||
        !_bridge.hasActiveSharedTexture ||
        !hasLargerTarget ||
        !_bridge.supportsSpatialUpscaling) {
      _bridge.setRenderQuality(EngineRenderQuality.native);
      return;
    }
    final renderScale = authoredSceneRenderScale(
      stageWidth: _stageW,
      stageHeight: _stageH,
      outputWidth: extent.width,
      outputHeight: extent.height,
    );
    if (!_bridge.configureSpatialUpscale(renderScale)) {
      Log.warn('[MetalFX] spatial 配置失败，回退 native render');
      _bridge.setRenderQuality(EngineRenderQuality.native);
      return;
    }
    Log.info(
      '[MetalFX] Host target=${extent.width}x${extent.height} '
      'source=${_stageW}x$_stageH scale=${renderScale.toStringAsFixed(4)}',
    );
  }

  Future<void> _configureHostUpscaling() async {
    if (!Platform.isMacOS) return;
    final id = _bridge.sharedTextureId;
    if (id == null) return;
    final target = _renderOutputExtent(
      ref.read(settingsProvider).renderOutputMode,
    );
    final request = (
      id: id,
      anime4k: _useAnime4k,
      width: target.width,
      height: target.height,
    );
    if (_hostUpscaling == request) return;
    try {
      final configured = await _upscalerChannel
          .invokeMethod<bool>('configure', {
            'textureId': id,
            'anime4k': request.anime4k,
            'width': request.width,
            'height': request.height,
          });
      _hostUpscaling = configured == true ? request : null;
    } on Exception catch (error) {
      _hostUpscaling = null;
      Log.warn('[Upscaling] 无法配置超分，使用原始输出: $error');
    }
  }

  void _scheduleSharedTextureResize() {
    if (!_sharedTextureRequested ||
        !widget.sessionState.isRunning ||
        _closing ||
        !mounted) {
      return;
    }
    _sharedTextureResizeTimer?.cancel();
    _sharedTextureResizeTimer = Timer(const Duration(milliseconds: 120), () {
      if (mounted && !_closing) unawaited(_syncSharedTextureExtent());
    });
  }

  Future<void> _syncSharedTextureExtent() async {
    if (!_sharedTextureRequested ||
        !widget.sessionState.isRunning ||
        _closing ||
        !mounted) {
      return;
    }
    if (_sharedTextureResizeInFlight) {
      _sharedTextureResizePending = true;
      return;
    }
    _sharedTextureResizeInFlight = true;
    try {
      do {
        _sharedTextureResizePending = false;
        if (!widget.sessionState.isRunning) break;
        final extent = _desiredSharedTextureExtent();
        if (_bridge.hasActiveSharedTexture &&
            _bridge.sharedTextureWidth == extent.width &&
            _bridge.sharedTextureHeight == extent.height) {
          await _configureHostUpscaling();
          continue;
        }
        if (_sharedTextureReady && mounted) {
          _sharedTextureReady = false;
          setState(() {});
        }
        final bridge = _bridge;
        if (Platform.isMacOS && bridge is ArtemisV2EngineRuntime) {
          await bridge.enableSharedTexture(
            outputWidth: extent.width,
            outputHeight: extent.height,
            nativeResolution: true,
          );
        } else {
          await bridge.enableSharedTexture(
            outputWidth: extent.width,
            outputHeight: extent.height,
          );
        }
        _hostUpscaling = null;
        await _configureHostUpscaling();
        if (_bridge is! AsyncTextureRuntime) _configureRenderOutput(extent);
        // The external texture ID changes on every recreation. Rebuild now;
        // visibility is restored only after Core presents its first new frame.
        if (mounted && !_closing) setState(() {});
      } while (_sharedTextureResizePending && mounted && !_closing);
    } finally {
      _sharedTextureResizeInFlight = false;
    }
  }

  bool get _canRunGame =>
      !_closing &&
      _appActive &&
      !_windowMinimized &&
      _sessionReadyToRun &&
      !_ps5MenuOpen &&
      !_bridge.media.isFullscreenVideoBlocking;

  bool get _canSendGameInput =>
      _canRunGame &&
      (_bridge is! RenpyEngineRuntime || _bridge.isAcceptingInput);

  bool get _pointerGeometryReady =>
      _bridge is! RenpyEngineRuntime ||
      _renpyPresentedStage == (_stageW, _stageH);

  bool get _usesSessionInput =>
      _bridge is RenpyEngineRuntime ||
      _bridge is RnscripterEngineRuntime ||
      _bridge is EthornellEngineRuntime;

  void _syncGameTicker() {
    final canRun = _canRunGame;
    final bridge = _bridge;
    if (bridge is RenpyEngineRuntime) {
      bridge.setHostSuspended(!canRun);
    } else if (bridge is RnscripterEngineRuntime) {
      bridge.setHostSuspended(!canRun);
    } else if (bridge is EthornellEngineRuntime) {
      bridge.setHostSuspended(!canRun);
    }
    if (!canRun && _usesSessionInput) {
      _twoFingerGesture.reset();
      if (_activePointers.isNotEmpty) _twoFingerPointerRouting = true;
      _wheelInput.clear();
      _sessionHeldKeys.clear();
      _releasePointerButtons(suspending: true);
    }
    if (canRun && _gameLoopStarted) {
      if (_gameTicker.isActive) return;
      // Paused/background/fullscreen-video time does not belong to the script
      // clock. Resume at the next vsync instead of catching paused time up.
      _nextFrameUs = _frameClock.elapsedMicroseconds;
      _gameTicker.start();
    } else if (_gameTicker.isActive) {
      _pixelFrameGeneration++;
      _gameTicker.stop();
    }
  }

  void _onGameTick(Duration _) {
    if (_closing || !mounted) return;
    try {
      _advanceGameTick();
    } catch (error, stack) {
      _stopOnFrameError(error, stack);
    }
  }

  void _advanceGameTick() {
    final runtime = _bridge;
    // A busy asynchronous presenter must leave its next deadline intact.
    if (_frameInFlight &&
        (runtime is AsyncTextureRuntime || runtime is AsyncPixelRuntime)) {
      return;
    }
    final nowUs = _frameClock.elapsedMicroseconds;
    if (nowUs < _nextFrameUs) return;
    final overdueUs = nowUs - _nextFrameUs;
    final dueTicks = (1 + overdueUs ~/ _targetFrameUs).clamp(
      1,
      _maxCatchUpTicks,
    );
    _nextFrameUs += _targetFrameUs * dueTicks;
    if (nowUs - _nextFrameUs > _targetFrameUs * 2) {
      _nextFrameUs = nowUs + _targetFrameUs;
    }

    if (_bridge.isExitRequested()) {
      Log.info('[PlayerScreen] exit requested, popping...');
      _closePlayer();
      return;
    }

    _drainWheelInput();

    if (runtime is AsyncTextureRuntime) {
      if (runtime.hasActiveSharedTexture) {
        _frameInFlight = true;
        unawaited(_advanceTexture(runtime, nowUs, dueTicks));
        return;
      }
      if (runtime.requiresSharedTexture) return;
    }
    if (runtime is AsyncPixelRuntime && runtime.supportsAsyncPixels) {
      _frameInFlight = true;
      unawaited(_advancePixels(runtime, nowUs, dueTicks));
      return;
    }

    // 口型 CSV 以 60 Hz 每次 onEnterFrame 消费一个采样。显示链繁忙或一次
    // vsync 回调迟到时，先补齐逻辑 tick，只在最后一次尝试回读和显示画面。
    for (var tick = 0; tick < dueTicks - 1; tick++) {
      _bridge.advanceWithoutRender(_nextFrameDeltaMs());
    }
    if (_bridge.hasActiveSharedTexture) {
      final deltaMs = _nextFrameDeltaMs();
      _trackFps(nowUs);
      final result = _bridge.advanceAndPresent(deltaMs.clamp(0, 100));
      if (_bridge.isExitRequested() && mounted) {
        _closePlayer();
        return;
      }
      if (result > 0 && !_sharedTextureReady && mounted) {
        _sharedTextureReady = true;
        setState(() {});
      }
      return;
    }
    if (_frameInFlight) {
      _bridge.advanceWithoutRender(_nextFrameDeltaMs());
      return;
    }

    _frameInFlight = true;
    final deltaMs = _nextFrameDeltaMs();
    _trackFps(nowUs);
    if (Platform.isMacOS && runtime is SenaEngineRuntime) {
      final output = _renderOutputExtent(
        ref.read(settingsProvider).renderOutputMode,
      );
      runtime.preferDenseText =
          output.width > _stageW && output.height > _stageH;
    }
    _showPixels(_bridge.advanceAndRender(deltaMs.clamp(0, 100)));
  }

  void _showPixels(Uint8List? pixels) {
    if (_bridge.isExitRequested() && mounted) {
      _frameInFlight = false;
      _closePlayer();
      return;
    }
    if (pixels != null && mounted) {
      // KRKR 等后端的内容尺寸会随游戏进程变化（例如标题菜单出现后窗口
      // 内容从 957 变为 958）。解码必须始终使用当前帧尺寸，否则
      // decodeImageFromPixels 因长度不符抛异常，_frameInFlight 卡死。
      final frameW = _bridge.stageWidth;
      final frameH = _bridge.stageHeight;
      if (frameW > 0 &&
          frameH > 0 &&
          (frameW != _stageW || frameH != _stageH)) {
        _stageW = frameW;
        _stageH = frameH;
        _touchpadPointer.updateStageSize(frameW, frameH);
      }
      _decodeFrame(pixels);
    } else {
      _frameInFlight = false;
    }
  }

  Iterable<int> _dueFrameDeltas(int ticks) sync* {
    for (var i = 0; i < ticks && _gameTicker.isActive; i++) {
      yield _nextFrameDeltaMs();
    }
  }

  Future<void> _advanceTexture(
    AsyncTextureRuntime runtime,
    int nowUs,
    int dueTicks,
  ) async {
    try {
      final presented = await runtime.advanceTextureBatch(
        _dueFrameDeltas(dueTicks),
      );
      if (!mounted || _closing) return;
      if (runtime.isExitRequested()) {
        _closePlayer();
      } else if (presented) {
        _trackFps(nowUs);
        if (!_sharedTextureReady) setState(() => _sharedTextureReady = true);
      }
    } catch (error, stack) {
      _stopOnFrameError(error, stack);
    } finally {
      _frameInFlight = false;
    }
  }

  Future<void> _advancePixels(
    AsyncPixelRuntime runtime,
    int nowUs,
    int dueTicks,
  ) async {
    final generation = _pixelFrameGeneration;
    try {
      final pixels = await runtime.advancePixelBatch(_dueFrameDeltas(dueTicks));
      if (!mounted || _closing || generation != _pixelFrameGeneration) {
        _frameInFlight = false;
        return;
      }
      if (pixels != null) _trackFps(nowUs);
      _showPixels(pixels);
    } catch (error, stack) {
      _stopOnFrameError(error, stack);
    }
  }

  void _stopOnFrameError(Object error, StackTrace stack) {
    Log.error('[Player] Frame update failed $error\n$stack');
    _frameInFlight = false;
    _gameLoopStarted = false;
    if (!mounted || _closing) return;
    _gameTicker.stop();
    notify(context, '画面更新失败\n$error');
  }

  int _nextFrameDeltaMs() {
    final previousMs = (_frameIndex * 1000) ~/ 60;
    _frameIndex += 1;
    final currentMs = (_frameIndex * 1000) ~/ 60;
    return currentMs - previousMs;
  }

  void _trackFps(int nowUs) {
    _fpsWindowFrames += 1;
    final elapsedUs = nowUs - _fpsWindowStartUs;
    if (elapsedUs < 1000000) return;
    _fpsNotifier.value = _fpsWindowFrames * 1000000 / elapsedUs;
    _fpsWindowStartUs = nowUs;
    _fpsWindowFrames = 0;
  }

  void _setProfilerEnabled(bool enabled) {
    if (_profilerEnabled == enabled || !_bridge.isInitialized) return;
    _profilerTimer?.cancel();
    _profilerTimer = null;
    _profilerEnabled = enabled && _bridge.setProfilerEnabled(enabled);
    if (!_profilerEnabled) {
      _bridge.setProfilerEnabled(false);
      _profilerNotifier.value = null;
      return;
    }
    _profilerTimer = Timer.periodic(const Duration(milliseconds: 500), (_) {
      if (_closing || !mounted) return;
      final snapshot = _bridge.readProfilerSnapshot();
      if (snapshot != null) _profilerNotifier.value = snapshot;
    });
  }

  void _decodeFrame(Uint8List pixels) {
    if (_closing || !mounted) {
      _frameInFlight = false;
      return;
    }
    final runtime = _bridge;
    final density = runtime is SenaEngineRuntime ? runtime.frameDensity : 1;
    final w = _stageW * density;
    final h = _stageH * density;
    // Decoding can complete after the ticker has stopped and restarted.
    final generation = _pixelFrameGeneration;
    try {
      ui.decodeImageFromPixels(pixels, w, h, ui.PixelFormat.rgba8888, (image) {
        try {
          if (!mounted || _closing || generation != _pixelFrameGeneration) {
            image.dispose();
            return;
          }
          final old = _frameImage;
          _frameImage = image;
          old?.dispose();
          setState(() {});
          if (runtime is RenpyEngineRuntime &&
              (_renpyPresentedFrameGeneration != generation ||
                  _renpyPresentedStage != (w, h))) {
            WidgetsBinding.instance.addPostFrameCallback((_) {
              if (mounted &&
                  _canRunGame &&
                  generation == _pixelFrameGeneration &&
                  _stageW == w &&
                  _stageH == h) {
                _renpyPresentedFrameGeneration = generation;
                _renpyPresentedStage = (w, h);
              }
            });
          }
        } finally {
          _frameInFlight = false;
        }
      });
    } catch (error) {
      // 帧尺寸与缓冲区不符等解码前置错误不能卡死帧循环
      _frameInFlight = false;
      Log.warn('[PlayerScreen] frame decode rejected: $error');
    }
  }

  Future<void> _shutdownRuntime() async {
    switch (_bridge) {
      case final RenpyEngineRuntime runtime:
        await runtime.close();
      case final ArtemisV2EngineRuntime runtime:
        await runtime.close();
      default:
        try {
          await _bridge.setSessionState(EngineSessionState.suspended);
        } finally {
          _bridge.shutdown();
        }
    }
  }

  @override
  void dispose() {
    _closing = true;
    if (!_sessionChanged.isCompleted) _sessionChanged.complete();
    unawaited(_releaseEngineWindow());
    _windowDelegate?.removeFromHandler();
    WidgetsBinding.instance.removeObserver(this);
    _unlockOrientation();
    _bridge.media.fullscreenVideoBlocking.removeListener(_syncGameTicker);
    _gameTicker.dispose();
    _profilerTimer?.cancel();
    _sharedTextureResizeTimer?.cancel();
    _screenshotMessageTimer?.cancel();
    if (_profilerEnabled) _bridge.setProfilerEnabled(false);
    _endTouchpadDrag();
    _touchpadCursorPosition.dispose();
    _fpsNotifier.dispose();
    _profilerNotifier.dispose();
    _frameImage?.dispose();
    _gameFocusNode.dispose();
    _keyboardCtrl.removeListener(_onKeyboardInput);
    _keyboardCtrl.dispose();
    _keyboardNode.dispose();
    final handoff = widget.sessionHandoff;
    if (handoff != null && _runtimeStarting) {
      handoff.trackStop(_shutdownRuntime());
    } else {
      _bridge.shutdown();
    }
    Log.endRuntimeSession();
    super.dispose();
  }

  void _closePlayer() {
    if (_closing) return;
    _closing = true;
    if (!_sessionChanged.isCompleted) _sessionChanged.complete();
    _syncGameTicker();
    final onSessionEnded = widget.onSessionEnded;
    if (onSessionEnded != null) {
      onSessionEnded();
      return;
    }
    if (!mounted) return;
    final navigator = Navigator.maybeOf(context);
    if (navigator == null) return;
    final route = ModalRoute.of(context);
    if (route != null) {
      if (!route.isActive) return;
      if (!route.isCurrent) {
        navigator.removeRoute(route);
        return;
      }
    }
    if (navigator.canPop()) {
      navigator.pop();
    }
  }

  void _freezeToHome() {
    final callback = widget.onFreezeToHome;
    if (callback == null) {
      _closePlayer();
      return;
    }
    if (_bridge is RenpyEngineRuntime) {
      _sessionReadyToRun = false;
      _syncGameTicker();
    }
    if (_ps5MenuOpen) setState(() => _ps5MenuOpen = false);
    callback();
  }

  void _lockOrientation() {
    if (!Platform.isAndroid && !Platform.isIOS) return;
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
    SystemChrome.setPreferredOrientations([
      DeviceOrientation.landscapeLeft,
      DeviceOrientation.landscapeRight,
    ]);
  }

  void _unlockOrientation() {
    if (!Platform.isAndroid && !Platform.isIOS) return;
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
    SystemChrome.setPreferredOrientations(DeviceOrientation.values);
  }

  void _requestGameFocus() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted ||
          _closing ||
          _ps5MenuOpen ||
          _engineDialogOpen ||
          _keyboardShown ||
          !widget.sessionState.isRunning ||
          ModalRoute.isCurrentOf(context) == false) {
        return;
      }
      _gameFocusNode.requestFocus();
    });
  }

  void _toggleKeyboard() {
    setState(() {
      _keyboardShown = !_keyboardShown;
      _keyboardNode.canRequestFocus = _keyboardShown;
      if (_keyboardShown) {
        _keyboardNode.requestFocus();
      } else {
        _keyboardNode.unfocus();
        _requestGameFocus();
      }
    });
  }

  void _setPs5MenuOpen(bool open) {
    if (_ps5MenuOpen == open || _closing) return;
    _endTouchpadDrag();
    _releasePointerButtons(suspending: true);
    if (open) {
      _gameFocusNode.unfocus();
      _keyboardNode.unfocus();
    }
    setState(() => _ps5MenuOpen = open);
    _syncGameTicker();
    if (!open) _requestGameFocus();
  }

  Future<void> _captureScreenshot() async {
    if (_screenshotBusy || _closing) return;
    setState(() {
      _screenshotBusy = true;
      _screenshotMessage = null;
    });
    try {
      final bytes = await _captureGamePng();
      final directory = await AppDataPaths.screenshotsDirectory();
      final safeGameId = widget.gameId.replaceAll(
        RegExp(r'[^A-Za-z0-9._-]'),
        '_',
      );
      final file = File(
        '${directory.path}${Platform.pathSeparator}'
        '$safeGameId-${DateTime.now().millisecondsSinceEpoch}.png',
      );
      await file.writeAsBytes(bytes, flush: true);
      if (!mounted || _closing) return;
      await ref
          .read(libraryProvider.notifier)
          .setScreenshot(widget.gameId, file.path);
      if (!mounted || _closing) return;
      _latestScreenshotPath = file.path;
      _setScreenshotMessage('截图已保存');
    } catch (error, stackTrace) {
      Log.error('[Player] 截图失败: $error\n$stackTrace');
      if (mounted && !_closing) {
        _setScreenshotMessage('截图失败');
      }
    } finally {
      if (mounted && !_closing) {
        setState(() => _screenshotBusy = false);
      }
    }
  }

  Future<Uint8List> _captureGamePng() async {
    final renderObject = _gameCaptureKey.currentContext?.findRenderObject();
    if (renderObject is RenderRepaintBoundary) {
      final pixelRatio = MediaQuery.devicePixelRatioOf(context).clamp(1.0, 2.0);
      final image = await renderObject.toImage(pixelRatio: pixelRatio);
      try {
        final data = await image.toByteData(format: ui.ImageByteFormat.png);
        if (data != null) {
          return data.buffer.asUint8List(
            data.offsetInBytes,
            data.lengthInBytes,
          );
        }
      } finally {
        image.dispose();
      }
    }

    final frame = _frameImage;
    if (frame != null) {
      final data = await frame.toByteData(format: ui.ImageByteFormat.png);
      if (data != null) {
        return data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes);
      }
    }
    throw StateError('当前画面尚未准备好');
  }

  void _setScreenshotMessage(String message) {
    _screenshotMessageTimer?.cancel();
    setState(() => _screenshotMessage = message);
    _screenshotMessageTimer = Timer(const Duration(seconds: 3), () {
      if (!mounted || _closing) return;
      setState(() => _screenshotMessage = null);
    });
  }

  void _setMasterVolume(double value) {
    final volume = value.clamp(0.0, 1.0);
    setState(() => _masterVolume = volume);
    _bridge.media.handleEngineAudioCommand(
      EngineAudioCommand(
        kind: EngineAudioCommandKind.masterVolume,
        streamId: 0,
        id: 'master',
        channel: 'master',
        payload: Uint8List(0),
        volume: volume,
      ),
    );
  }

  bool get _isDesktopPlatform =>
      Platform.isMacOS || Platform.isWindows || Platform.isLinux;

  bool get _canHandleEngineWindowAction =>
      mounted &&
      _isDesktopPlatform &&
      !_closing &&
      widget.sessionState.isRunning;

  Future<void> _handleEngineWindowAction(EngineWindowAction action) {
    return _engineWindowWork = _engineWindowWork.then((_) async {
      if (!_canHandleEngineWindowAction ||
          _desktopShell?.allowsPlayerWindowActions == false) {
        return;
      }
      try {
        switch (action) {
          case EngineWindowAction.toggleFullscreen:
            await _desktopShell?.togglePlayerFullScreen(this);
            await _syncEngineFullscreen();
          case EngineWindowAction.enterFullscreen:
            await _desktopShell?.enterPlayerFullScreen(this);
            await _syncEngineFullscreen();
          case EngineWindowAction.exitFullscreen:
            await _desktopShell?.exitPlayerFullScreen(this);
            await _syncEngineFullscreen();
          case EngineWindowAction.minimize:
            final shell = _desktopShell;
            if (Platform.isMacOS && shell != null) {
              if (!await _exitFullscreenForMinimize(shell) ||
                  !_canHandleEngineWindowAction) {
                return;
              }
              await _syncEngineFullscreen();
            }
            if (!_canHandleEngineWindowAction ||
                shell?.allowsPlayerWindowActions == false) {
              return;
            }
            await windowManager.minimize();
        }
      } catch (error) {
        Log.warn('[Player] Window action failed: $error');
      }
    });
  }

  void _setArtemisFullscreen(bool fullscreen) {
    _artemisFullscreen = fullscreen;
    _bridge.setWindowStateBits(fullscreen: fullscreen);
    if (!fullscreen) {
      _artemisFullscreenExit?.complete();
      _artemisFullscreenExit = null;
    }
  }

  Future<bool> _exitFullscreenForMinimize(DesktopShellController shell) async {
    // AppKit can report a cleared fullscreen flag before its animation ends.
    Completer<void>? exited;
    if (_reportsEngineWindowState &&
        (_artemisFullscreen || await windowManager.isFullScreen())) {
      exited = _artemisFullscreenExit = Completer<void>();
    }
    try {
      if (!await shell.exitPlayerFullScreen(this)) return false;
      await exited?.future.timeout(const Duration(seconds: 2));
      return true;
    } finally {
      if (identical(_artemisFullscreenExit, exited)) {
        _artemisFullscreenExit = null;
      }
    }
  }

  Future<void> _syncEngineFullscreen() async {
    if (!_reportsEngineFullscreen || !_isDesktopPlatform) return;
    try {
      final fullscreen = await windowManager.isFullScreen();
      if (mounted && !_closing) {
        _bridge.setWindowStateBits(fullscreen: fullscreen);
      }
    } catch (error) {
      Log.warn('[Player] Could not read fullscreen state: $error');
    }
  }

  Future<void> _releaseEngineWindow() {
    final shell = _desktopShell;
    return _engineWindowWork = _engineWindowWork.then((_) async {
      await shell?.releasePlayerFullScreen(this);
    });
  }

  Future<void> _exitBigScreenFromPlayer() async {
    if (_closing) return;
    final exited = await _desktopShell?.exitBigScreen();
    if (!mounted || _closing) return;
    if (exited == true) {
      _closePlayer();
    } else {
      notify(context, '无法退出大屏模式，请重试');
    }
  }

  Future<void> _closeArt3m1s() async {
    if (_isDesktopPlatform) {
      await windowManager.close();
      return;
    }
    await SystemNavigator.pop();
  }

  void _onKeyboardInput() {
    final input = _keyboardCtrl.value;
    if (input.isComposingRangeValid && !input.composing.isCollapsed) return;
    final text = input.text;
    if (text == _keyboardLast) return;

    if (text.length > _keyboardLast.length) {
      final added = text.substring(_keyboardLast.length);
      final engine = _bridge;
      if (engine is! EngineTextInput ||
          !(engine as EngineTextInput).feedText(added)) {
        for (final char in added.runes) {
          final key = _charToKey(char);
          if (key != null) {
            engine.feedKey(key, true);
            engine.feedKey(key, false);
          }
        }
      }
    } else if (text.length < _keyboardLast.length) {
      _bridge.feedKey(8, true);
      _bridge.feedKey(8, false);
    }

    _keyboardLast = '';
    _keyboardCtrl.clear();
  }

  int? _charToKey(int char) {
    if (char == 0x0A) return 13; // enter
    if (char == 0x20) return 32; // space
    if (char == 0x08) return 8; // backspace
    if (char >= 0x30 && char <= 0x39) return char;
    if (char >= 0x41 && char <= 0x5A) return char;
    if (char >= 0x61 && char <= 0x7A) return char - 32;
    return null;
  }

  @override
  Widget build(BuildContext context) {
    final ps5BigScreen = widget.ps5BigScreen;
    final displayTitle =
        (widget.title != null && widget.title!.trim().isNotEmpty)
        ? widget.title!
        : widget.projectPath.split(RegExp(r'[/\\]')).last;
    final showFps = ref.watch(settingsProvider.select((s) => s.showFps));
    final showProfiler = ref.watch(
      settingsProvider.select((s) => s.debugMode && s.profilerOverlay),
    );
    final touchpadEnabled = ref.watch(
      settingsProvider.select((s) => s.mobileTouchpadEnabled),
    );
    if (showProfiler != _profilerEnabled) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && !_closing) _setProfilerEnabled(showProfiler);
      });
    }

    final hasGameFrame =
        (_sharedTextureReady && _bridge.sharedTextureId != null) ||
        _frameImage != null;
    final hasGameFocusSurface =
        hasGameFrame ||
        _gameLoopStarted ||
        (ps5BigScreen && _bridge is RenpyEngineRuntime);
    if (hasGameFocusSurface && !_hadGameFocusSurface) {
      _hadGameFocusSurface = true;
      _requestGameFocus();
    } else if (!hasGameFocusSurface) {
      _hadGameFocusSurface = false;
    }
    final player = Scaffold(
      backgroundColor: Colors.black,
      body: Stack(
        children: [
          RepaintBoundary(
            key: _gameCaptureKey,
            child: Stack(
              fit: StackFit.expand,
              children: [
                if (hasGameFocusSurface)
                  ExcludeFocus(
                    excluding: _ps5MenuOpen,
                    child: Focus(
                      focusNode: _gameFocusNode,
                      autofocus: true,
                      onKeyEvent: (_, event) => _handleKeyEvent(event),
                      child: hasGameFrame
                          ? _buildCursorAwareGameView()
                          : const Center(child: CircularProgressIndicator()),
                    ),
                  )
                else
                  const Center(child: CircularProgressIndicator()),
                _buildVideoLayer(),
              ],
            ),
          ),
          if (showFps) _buildFpsDisplay(),
          if (showProfiler) ProfilerOverlay(snapshot: _profilerNotifier),
          if (!ps5BigScreen)
            ExcludeFocus(
              child: PlayerHud(
                title: displayTitle,
                showFps: showFps,
                keyboardShown: _keyboardShown,
                touchpadEnabled: touchpadEnabled,
                showTouchpadToggle: Platform.isAndroid || Platform.isIOS,
                showKeyboardToggle: Platform.isAndroid || Platform.isIOS,
                onShowFpsChanged: (value) =>
                    ref.read(settingsProvider.notifier).setShowFps(value),
                onToggleKeyboard: _toggleKeyboard,
                onTouchpadChanged: _setTouchpadEnabled,
                onExit: _closePlayer,
              ),
            ),
          _buildHiddenKeyboard(),
          if (ps5BigScreen && _ps5MenuOpen)
            Ps5PlayerMenu(
              title: displayTitle,
              showFps: showFps,
              addedAt: widget.addedAt,
              lastPlayedAt: widget.lastPlayedAt,
              sessionStartedAt: _sessionStartedAt,
              engineLabel: widget.engine.label,
              screenshotPath: _latestScreenshotPath,
              screenshotBusy: _screenshotBusy,
              screenshotMessage: _screenshotMessage,
              masterVolume: _masterVolume,
              onShowFpsChanged: (value) =>
                  ref.read(settingsProvider.notifier).setShowFps(value),
              onResume: () => _setPs5MenuOpen(false),
              onExit: _freezeToHome,
              onScreenshot: _captureScreenshot,
              onVolumeChanged: _setMasterVolume,
              onCloseGame: _closePlayer,
              onExitBigScreen: _exitBigScreenFromPlayer,
              onCloseApp: _closeArt3m1s,
            ),
          _buildAvoidOverlay(),
        ],
      ),
    );
    if (!ps5BigScreen) return player;
    // 大屏游戏内只允许通过菜单或引擎退出；避免 Esc/系统返回意外弹出播放器。
    return Ps5PlayerRouteGuard(
      onToggleMenu: () => _setPs5MenuOpen(!_ps5MenuOpen),
      child: player,
    );
  }

  Widget _buildCursorAwareGameView() {
    return ValueListenableBuilder<bool>(
      valueListenable: _bridge.cursorHidden,
      builder: (context, cursorHidden, child) => MouseRegion(
        cursor: cursorHidden ? SystemMouseCursors.none : MouseCursor.defer,
        onExit: _bridge is RnscripterEngineRuntime
            ? (_) => _bridge.leaveStage()
            : null,
        child: child,
      ),
      child: _buildGameView(),
    );
  }

  /// 紧急回避覆盖（[avoid] + keyconfig role15）：core 触发时静音并发 ui_command，
  /// 宿主即时以全屏不透明遮罩隐藏画面（避免旁人看到游戏内容）。再次触发时撤除。
  Widget _buildAvoidOverlay() {
    return ValueListenableBuilder<AvoidOverlay?>(
      valueListenable: _bridge.avoidOverlay,
      builder: (context, avoid, _) {
        if (avoid == null) return const SizedBox.shrink();
        return const Positioned.fill(child: ColoredBox(color: Colors.black));
      },
    );
  }

  /// Immersive mode zeros [MediaQuery.padding], so overlays must use
  /// [MediaQuery.viewPadding]. Large-radius screens also need a floor so
  /// the badge is not clipped by the corner curve.
  EdgeInsets _overlaySafeInset(BuildContext context) {
    final view = MediaQuery.viewPaddingOf(context);
    const gap = 8.0;
    final extraTop = Platform.isMacOS ? 28.0 : 0.0;
    final corner = (Platform.isIOS || Platform.isAndroid) ? 20.0 : 8.0;
    double axis(double inset, [double extra = 0]) =>
        (inset > corner ? inset : corner) + gap + extra;

    return EdgeInsets.only(
      left: axis(view.left),
      top: axis(view.top, extraTop),
      right: axis(view.right),
      bottom: axis(view.bottom),
    );
  }

  Widget _buildFpsDisplay() {
    final inset = _overlaySafeInset(context);
    return Positioned(
      top: inset.top,
      left: inset.left,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
        decoration: BoxDecoration(
          color: Colors.black54,
          borderRadius: BorderRadius.circular(4),
        ),
        child: ValueListenableBuilder<double>(
          valueListenable: _fpsNotifier,
          builder: (context, fps, _) => Text(
            '${fps.toStringAsFixed(0)} fps',
            style: const TextStyle(
              color: Colors.lime,
              fontSize: 12,
              fontFamily: 'monospace',
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildHiddenKeyboard() {
    return Positioned(
      left: -1,
      top: -1,
      width: 1,
      height: 1,
      child: Opacity(
        opacity: 0,
        child: TextField(
          focusNode: _keyboardNode,
          controller: _keyboardCtrl,
          maxLines: 1,
          autofocus: false,
          showCursor: false,
          enableInteractiveSelection: false,
          decoration: const InputDecoration(
            border: InputBorder.none,
            contentPadding: EdgeInsets.zero,
            isDense: true,
          ),
        ),
      ),
    );
  }

  Widget _buildGameView() {
    final touchpadEnabled =
        (Platform.isAndroid || Platform.isIOS) &&
        ref.watch(settingsProvider.select((s) => s.mobileTouchpadEnabled));
    final touchRuntime = switch (_bridge) {
      final RenpyEngineRuntime runtime when _effectiveInputGate.touch =>
        runtime,
      _ => null,
    };

    return LayoutBuilder(
      builder: (context, constraints) {
        final cw = constraints.maxWidth;
        final ch = constraints.maxHeight;

        // Calculate the actual display rect for the game content
        final scaleX = cw / _stageW;
        final scaleY = ch / _stageH;
        final scale = scaleX < scaleY ? scaleX : scaleY;
        final dw = _stageW * scale;
        final dh = _stageH * scale;
        final ox = (cw - dw) / 2;
        final oy = (ch - dh) / 2;

        Widget gameInput = Listener(
          behavior: HitTestBehavior.translucent,
          onPointerHover: (event) {
            if (!_twoFingerPointerRouting) {
              _feedPointerPosition(event, ox, oy, scale);
            }
          },
          onPointerMove: (event) {
            if (touchpadEnabled && event.kind == PointerDeviceKind.touch) {
              return;
            }
            if (event.kind == PointerDeviceKind.touch) {
              _pointerPositions[event.pointer] = event.localPosition;
              if (_twoFingerPointerRouting) _handleTwoFingerMove();
              if (_twoFingerPointerRouting || touchRuntime != null) {
                _feedTouch(event, 1, ox, oy, scale);
                return;
              }
            }
            _feedPointerPosition(event, ox, oy, scale);
            _feedTouch(event, 1, ox, oy, scale);
            _syncPointerButtons(event.buttons);
          },
          onPointerDown: (event) {
            if (touchpadEnabled && event.kind == PointerDeviceKind.touch) {
              _gameFocusNode.requestFocus();
              return;
            }
            if (event.kind == PointerDeviceKind.touch) {
              _pointerPositions[event.pointer] = event.localPosition;
              _activePointers.add(event.pointer);
              _beginTwoFingerGesture();
            }
            _gameFocusNode.requestFocus();
            if (event.kind == PointerDeviceKind.touch && touchRuntime != null) {
              if (!_twoFingerGesture.active) {
                _feedTouch(event, 0, ox, oy, scale);
              }
              return;
            }
            if (!_twoFingerPointerRouting || touchRuntime != null) {
              _feedPointerPosition(event, ox, oy, scale);
              _syncPointerButtons(event.buttons, newPress: true);
            }
            _feedTouch(event, 0, ox, oy, scale);
          },
          onPointerUp: (event) {
            if (touchpadEnabled && event.kind == PointerDeviceKind.touch) {
              return;
            }
            final routed =
                event.kind == PointerDeviceKind.touch &&
                (_twoFingerPointerRouting || touchRuntime != null);
            if (event.kind == PointerDeviceKind.touch) {
              _endTwoFingerGesture();
              _activePointers.remove(event.pointer);
              _pointerPositions.remove(event.pointer);
            }
            if (!routed) {
              _feedPointerPosition(event, ox, oy, scale);
              _syncPointerButtons(event.buttons);
            }
            _feedTouch(event, 2, ox, oy, scale);
            if (_activePointers.isEmpty) {
              _twoFingerPointerRouting = false;
            }
          },
          onPointerCancel: (event) {
            if (touchpadEnabled && event.kind == PointerDeviceKind.touch) {
              return;
            }
            if (event.kind == PointerDeviceKind.touch) {
              _endTwoFingerGesture(cancelled: true);
              _activePointers.remove(event.pointer);
              _pointerPositions.remove(event.pointer);
            }
            if (event.kind == PointerDeviceKind.touch && touchRuntime != null) {
              touchRuntime.cancelTouch(event.pointer);
            } else {
              _feedTouch(event, 2, ox, oy, scale);
              _releasePointerButtons();
            }
            if (_activePointers.isEmpty) {
              _twoFingerPointerRouting = false;
            }
          },
          onPointerSignal: _handlePointerSignal,
          child: Center(
            child: SizedBox(
              width: dw,
              height: dh,
              child:
                  _bridge.hasActiveSharedTexture &&
                      _bridge.sharedTextureId != null
                  ? Texture(
                      textureId: _bridge.sharedTextureId!,
                      filterQuality: FilterQuality.medium,
                    )
                  : RawImage(image: _frameImage, fit: BoxFit.fill),
            ),
          ),
        );

        if (_bridge case final RenpyEngineRuntime runtime) {
          gameInput = MouseRegion(
            onEnter: (event) => _feedPointerPosition(event, ox, oy, scale),
            onExit: (_) => runtime.leaveStage(),
            child: gameInput,
          );
        }

        if (touchpadEnabled) {
          gameInput = MobileTouchpadSurface(
            onTap: _tapTouchpad,
            onMove: (delta) => _moveTouchpad(delta, scale),
            onDragStart: _beginTouchpadDrag,
            onDragEnd: _endTouchpadDrag,
            child: gameInput,
          );
          gameInput = Stack(
            fit: StackFit.expand,
            children: [
              gameInput,
              IgnorePointer(
                child: ValueListenableBuilder<Offset>(
                  valueListenable: _touchpadCursorPosition,
                  builder: (context, position, _) {
                    return Stack(
                      fit: StackFit.expand,
                      children: [
                        Positioned(
                          left: ox + position.dx * scale,
                          top: oy + position.dy * scale,
                          child: const MobileGameCursor(),
                        ),
                      ],
                    );
                  },
                ),
              ),
            ],
          );
        }

        return gameInput;
      },
    );
  }

  Widget _buildVideoLayer() {
    return ValueListenableBuilder(
      valueListenable: _bridge.media.videoPlayback,
      builder: (context, playback, _) {
        if (playback == null) {
          return const SizedBox.shrink();
        }
        final video = Center(
          child: AspectRatio(
            aspectRatio: playback.aspectRatio,
            child: playback.view,
          ),
        );

        final fullscreen = video;
        if (!playback.isFullscreen) {
          return Positioned.fill(child: AbsorbPointer(child: fullscreen));
        }

        if (!playback.skippable && playback.onMenuSkip == null) {
          return Positioned.fill(child: AbsorbPointer(child: fullscreen));
        }
        return Positioned.fill(
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: playback.skippable ? _bridge.media.skipVideo : null,
            onSecondaryTapUp: playback.onMenuSkip == null
                ? null
                : (details) async {
                    final overlay =
                        Overlay.of(context).context.findRenderObject()
                            as RenderBox;
                    final point = overlay.globalToLocal(details.globalPosition);
                    final skip = await showMenu<bool>(
                      context: context,
                      position: RelativeRect.fromRect(
                        point & Size.zero,
                        Offset.zero & overlay.size,
                      ),
                      items: const [
                        PopupMenuItem(value: true, child: Text('跳过视频')),
                      ],
                    );
                    if (skip == true &&
                        mounted &&
                        !_closing &&
                        identical(
                          _bridge.media.videoPlayback.value,
                          playback,
                        )) {
                      playback.onMenuSkip?.call();
                    }
                  },
            child: fullscreen,
          ),
        );
      },
    );
  }

  void _feedPointerPosition(
    PointerEvent event,
    double ox,
    double oy,
    double scale,
  ) {
    if (event.kind == PointerDeviceKind.mouse ||
        event.kind == PointerDeviceKind.trackpad) {
      _bridge.notifyMouseActivity();
      final insideStage = Rect.fromLTWH(
        ox,
        oy,
        _stageW * scale,
        _stageH * scale,
      ).contains(event.localPosition);
      if (!insideStage) {
        switch (_bridge) {
          case final RenpyEngineRuntime runtime:
            runtime.leaveStage();
            return;
          case final RnscripterEngineRuntime runtime:
            runtime.leaveStage();
            return;
          case final EthornellEngineRuntime runtime:
            runtime.leaveStage();
            return;
        }
      }
    }
    final point = _stagePoint(event.localPosition, ox, oy, scale);
    _touchpadPointer.setPosition(point);
    _touchpadCursorPosition.value = point;
    _bridge.feedMouse(point.dx.toInt(), point.dy.toInt());
  }

  void _moveTouchpad(Offset delta, double scale) {
    final point = _touchpadPointer.moveBy(delta, scale);
    _touchpadCursorPosition.value = point;
    _bridge.feedMouse(point.dx.toInt(), point.dy.toInt());
  }

  void _tapTouchpad() {
    if (!_pointerGeometryReady) return;
    _bridge.feedMouseButton(1, true);
    _bridge.feedMouseButton(1, false);
  }

  void _beginTouchpadDrag() {
    if (_touchpadDragging || !_pointerGeometryReady) return;
    _touchpadDragging = true;
    _bridge.feedMouseButton(1, true);
  }

  void _endTouchpadDrag() {
    if (!_touchpadDragging) return;
    _touchpadDragging = false;
    _bridge.feedMouseButton(1, false);
  }

  void _setTouchpadEnabled(bool enabled) {
    _endTouchpadDrag();
    _releasePointerButtons();
    _activePointers.clear();
    _pointerPositions.clear();
    _twoFingerGesture.reset();
    _wheelInput.clear();
    _twoFingerPointerRouting = false;
    ref.read(settingsProvider.notifier).setMobileTouchpadEnabled(enabled);
  }

  /// 把真实触摸事件转发给 core（驱动 getTouchCount/Point、flick、多点触控）。
  /// 只对触摸类指针发；鼠标/触控板仍走原鼠标路径。phase：0=down/1=move/2=up。
  void _feedTouch(
    PointerEvent event,
    int phase,
    double ox,
    double oy,
    double scale,
  ) {
    if (event.kind != PointerDeviceKind.touch ||
        (phase == 0 && !_pointerGeometryReady)) {
      return;
    }
    final point = _stagePoint(event.localPosition, ox, oy, scale);
    _bridge.feedTouch(event.pointer, phase, point.dx.toInt(), point.dy.toInt());
  }

  Offset _stagePoint(Offset localPosition, double ox, double oy, double scale) {
    final mx = ((localPosition.dx - ox) / scale).clamp(
      0.0,
      _stageW.toDouble() - 1,
    );
    final my = ((localPosition.dy - oy) / scale).clamp(
      0.0,
      _stageH.toDouble() - 1,
    );
    return Offset(mx, my);
  }

  InputGatePolicy get _effectiveInputGate =>
      _activeConfig?.inputGate ?? widget.inputGate;

  List<Offset> get _activePointerPositions => [
    for (final pointer in _activePointers) _pointerPositions[pointer]!,
  ];

  /// 右键不在第二指落下时发出；等到抬起才判定是点按还是拖动。
  void _beginTwoFingerGesture() {
    if (_usesSessionInput) {
      if (!_canSendGameInput || !_pointerGeometryReady) {
        _twoFingerGesture.reset();
        _twoFingerPointerRouting = true;
        return;
      }
      // A cancelled sequence stays routed here until all contacts are lifted.
      if (_twoFingerPointerRouting && !_twoFingerGesture.active) return;
    }
    if (_activePointers.length < 2) return;
    _twoFingerPointerRouting = true;
    if (_bridge case final RenpyEngineRuntime runtime
        when _effectiveInputGate.touch) {
      runtime.cancelTouch();
    } else {
      _releasePointerButtons();
    }
    _twoFingerGesture.begin(_activePointerPositions);
  }

  void _endTwoFingerGesture({bool cancelled = false}) {
    final tapped = _twoFingerGesture.end(cancelled: cancelled);
    if (tapped &&
        _pointerGeometryReady &&
        _effectiveInputGate.twoFingerRightClick) {
      _bridge.feedMouseButton(2, true);
      _bridge.feedMouseButton(2, false);
    }
  }

  void _handleTwoFingerMove() {
    if (_activePointers.length != 2) return;
    for (final key in _twoFingerGesture.move(
      _activePointerPositions,
      scrollEnabled:
          Platform.isAndroid ||
          Platform.isIOS ||
          _effectiveInputGate.twoFingerScrollWheel,
    )) {
      _wheelInput.addKey(key);
    }
  }

  void _drainWheelInput() {
    final key = _wheelInput.take();
    if (key != null) _emitForwardedWheelKey(key);
  }

  void _emitForwardedWheelKey(int vk) {
    if (_bridge.kind == GameEngineKind.rfvp ||
        _bridge.kind == GameEngineKind.renpy ||
        _bridge.kind == GameEngineKind.rnscripter ||
        _bridge.kind == GameEngineKind.ethornell) {
      _bridge.feedWheel(0, vk == WheelInputQueue.wheelUpKey ? 1 : -1);
      return;
    }
    _bridge.feedForwardedKey(vk, true);
    _bridge.feedForwardedKey(vk, false);
  }

  void _syncPointerButtons(int buttons, {bool newPress = false}) {
    final pressed = <int>{
      if ((buttons & kPrimaryMouseButton) != 0) 1,
      if ((buttons & kSecondaryMouseButton) != 0) 2,
      if ((buttons & kMiddleMouseButton) != 0) 3,
    };
    if (_usesSessionInput) {
      if (newPress) {
        _cancelledPointerButtons.clear();
      } else {
        _cancelledPointerButtons.retainAll(pressed);
      }
      if (!_canSendGameInput) {
        _cancelledPointerButtons.addAll(pressed);
        return;
      }
      if (!_pointerGeometryReady) {
        _cancelledPointerButtons.addAll(pressed.difference(_mouseButtonsDown));
      }
      pressed.removeAll(_cancelledPointerButtons);
    }
    for (final button in pressed.difference(_mouseButtonsDown)) {
      _bridge.feedMouseButton(button, true);
    }
    for (final button in _mouseButtonsDown.difference(pressed).toList()) {
      _bridge.feedMouseButton(button, false);
    }
    _mouseButtonsDown
      ..clear()
      ..addAll(pressed);
  }

  void _releasePointerButtons({bool suspending = false}) {
    final bridge = _bridge;
    if (bridge is RnscripterEngineRuntime) {
      bridge.cancelPointerButtons();
      _cancelledPointerButtons.addAll(_mouseButtonsDown);
    } else if (bridge is EthornellEngineRuntime) {
      bridge.cancelPointerButtons();
      _cancelledPointerButtons.addAll(_mouseButtonsDown);
    } else if (suspending && bridge is RenpyEngineRuntime) {
      // The child cancels held buttons when suspension takes effect.
      _cancelledPointerButtons.addAll(_mouseButtonsDown);
    } else {
      for (final button in _mouseButtonsDown) {
        _bridge.feedMouseButton(button, false);
      }
    }
    _mouseButtonsDown.clear();
  }

  void _handlePointerSignal(PointerSignalEvent event) {
    // 核心没有独立滚轮入口；宿主保留 Artemis 的滚轮键码 136/137。
    if (!_effectiveInputGate.wheelToKeys) return;
    if (event is! PointerScrollEvent) return;
    if (_bridge is RenpyEngineRuntime && !_canSendGameInput) return;
    _wheelInput.addScrollDelta(event.scrollDelta.dy);
  }

  KeyEventResult _handleKeyEvent(KeyEvent event) {
    // A key pressed in the game still belongs to it when modifiers change.
    final releasesGameKey =
        event is KeyUpEvent && _sessionHeldKeys.contains(event.physicalKey);
    if (widget.ps5BigScreen &&
        !releasesGameKey &&
        Ps5PlayerRouteGuard.opensMenu(event)) {
      return KeyEventResult.ignored;
    }
    if (widget.ps5BigScreen && _ps5MenuOpen) {
      // 交给 Ps5PlayerRouteGuard 统一处理，避免子节点和路由守卫重复切换。
      return KeyEventResult.ignored;
    }
    if (defaultTargetPlatform == TargetPlatform.macOS &&
        !releasesGameKey &&
        HardwareKeyboard.instance.isMetaPressed) {
      return KeyEventResult.ignored;
    }

    final vk =
        _virtualKey(event.logicalKey) ??
        (_usesSessionInput
            ? switch (ps5InputAction(event.logicalKey)) {
                Ps5InputAction.accept => 13,
                Ps5InputAction.back => 27,
                Ps5InputAction.left => 37,
                Ps5InputAction.up => 38,
                Ps5InputAction.right => 39,
                Ps5InputAction.down => 40,
                _ => null,
              }
            : null);
    if (!_canSendGameInput) {
      // Keep game keys from triggering Flutter shortcuts or exiting fullscreen.
      return vk == null ? KeyEventResult.ignored : KeyEventResult.handled;
    }
    if (_usesSessionInput) {
      final key = event.physicalKey;
      if (event is KeyDownEvent) {
        if (event.synthesized) return KeyEventResult.handled;
        _sessionHeldKeys.add(key);
      } else if (event is KeyUpEvent) {
        if (!_sessionHeldKeys.remove(key)) return KeyEventResult.handled;
      } else if (event is KeyRepeatEvent && !_sessionHeldKeys.contains(key)) {
        return KeyEventResult.handled;
      }
    }

    if (event is KeyDownEvent || event is KeyRepeatEvent) {
      final engine = _bridge;
      if (vk != null) engine.feedKey(vk, true);
      final text = event.character;
      if (engine is EngineTextInput &&
          text != null &&
          (vk == null || _effectiveInputGate.filterKey(vk) == vk)) {
        if ((engine as EngineTextInput).feedText(text)) {
          return KeyEventResult.handled;
        }
      }
    } else if (event is KeyUpEvent && vk != null) {
      _bridge.feedKey(vk, false);
    }
    return vk == null ? KeyEventResult.ignored : KeyEventResult.handled;
  }

  int? _virtualKey(LogicalKeyboardKey key) {
    if (key == LogicalKeyboardKey.enter ||
        key == LogicalKeyboardKey.numpadEnter) {
      return 13;
    }
    if (key == LogicalKeyboardKey.escape) return 27;
    if (key == LogicalKeyboardKey.backspace) return 8;
    if (key == LogicalKeyboardKey.tab) return 9;
    if (key == LogicalKeyboardKey.space) return 32;
    if (key == LogicalKeyboardKey.arrowLeft) return 37;
    if (key == LogicalKeyboardKey.arrowUp) return 38;
    if (key == LogicalKeyboardKey.arrowRight) return 39;
    if (key == LogicalKeyboardKey.arrowDown) return 40;
    if (key == LogicalKeyboardKey.pageUp) return 33;
    if (key == LogicalKeyboardKey.pageDown) return 34;
    if (key == LogicalKeyboardKey.insert) return 45;
    if (key == LogicalKeyboardKey.controlLeft ||
        key == LogicalKeyboardKey.controlRight) {
      return 17;
    }
    if (key == LogicalKeyboardKey.altLeft ||
        key == LogicalKeyboardKey.altRight) {
      return 18;
    }
    if (key == LogicalKeyboardKey.shiftLeft ||
        key == LogicalKeyboardKey.shiftRight) {
      return 16;
    }
    if (key == LogicalKeyboardKey.f1) return 112;
    if (key == LogicalKeyboardKey.f2) return 113;
    if (key == LogicalKeyboardKey.f3) return 114;
    if (key == LogicalKeyboardKey.f4) return 115;
    if (key == LogicalKeyboardKey.f5) return 116;
    if (key == LogicalKeyboardKey.f6) return 117;
    if (key == LogicalKeyboardKey.f7) return 118;
    if (key == LogicalKeyboardKey.f8) return 119;
    if (key == LogicalKeyboardKey.f9) return 120;
    if (key == LogicalKeyboardKey.f10) return 121;
    if (key == LogicalKeyboardKey.f11) return 122;
    if (key == LogicalKeyboardKey.f12) return 123;

    final label = key.keyLabel;
    if (label.length == 1) {
      final code = label.toUpperCase().codeUnitAt(0);
      if (code >= 0x30 && code <= 0x39) return code;
      if (code >= 0x41 && code <= 0x5A) return code;
    }
    return null;
  }
}

final class _ArtemisPlayerWindowDelegate extends NSWindowDelegate {
  _ArtemisPlayerWindowDelegate(this.onMinimized, this.onFullscreen);

  final ValueChanged<bool> onMinimized;
  final ValueChanged<bool> onFullscreen;

  @override
  void windowDidMiniaturize() => onMinimized(true);

  @override
  void windowDidDeminiaturize() => onMinimized(false);

  @override
  void windowDidEnterFullScreen() => onFullscreen(true);

  @override
  void windowDidExitFullScreen() => onFullscreen(false);
}
