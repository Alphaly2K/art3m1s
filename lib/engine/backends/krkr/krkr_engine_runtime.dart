import 'dart:async';
import 'dart:ffi';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/animation.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import '../../../models/game_engine.dart';
import '../../../models/input_gate.dart';
import '../../../services/logger.dart';
import '../../../services/profiler_snapshot.dart';
import '../../../services/text_translation_service.dart';
import '../../engine_runtime.dart';
import '../../shared/shared_texture_session.dart';
import '../../shared/native_library.dart';
import 'core_krkr_api.dart';

/// KRKRSDL3 adapter exposed through art3m1s-core's public KRKR ABI.
///
/// The native backend publishes RGBA frames and sends PCM to SDL's output device.
class KrkrEngineRuntime implements EngineRuntime {
  KrkrEngineRuntime({this.engineCursorControlEnabled = true});

  final bool? engineCursorControlEnabled;
  final ValueNotifier<bool> _cursorHidden = ValueNotifier(false);
  final ValueNotifier<AvoidOverlay?> _avoidOverlay = ValueNotifier(null);
  final ValueNotifier<String?> _windowTitle = ValueNotifier(null);
  late final _KrkrMediaHost _media = _KrkrMediaHost(
    onVolume: (volume) {
      if (_runtime != 0) _controls?.volume(_runtime, volume);
    },
    onSuspended: (value) => notifyLifecycle(value ? 1 : 2),
  );

  static const MethodChannel _sharedTextureChannel = MethodChannel(
    'moe.alphaly.art3m1s/shared_texture',
  );

  DynamicLibrary? _library;
  CoreKrkrApiV1? _api;
  bool _supportsCpuFrames = false;
  bool _cpuFrames = false;
  CoreKrkrControlV1? _controls;
  CoreKrkrDiagnosticsV1? _diagnostics;
  bool _debugEnabled = false;
  InputGatePolicy _inputGate = InputGatePolicy.full;
  String? _projectPath;
  CoreKrkrHostV2? _projectHost;
  KrkrProjectSource? _projectSource;
  String? _mountedDirectory;
  String _archiveKey = '';
  List<int>? _fileCallbacks;
  String? _saveDirectory;
  int _runtime = 0;
  int _stageWidth = 0;
  int _stageHeight = 0;
  int _pointerX = 0;
  int _pointerY = 0;
  bool _initialized = false;
  int _epoch = 0;
  EngineSessionState _sessionState = EngineSessionState.active;
  Future<void> _sessionTransition = Future<void>.value();
  bool _exitRequested = false;
  int? _sharedTextureId;
  int? _sharedTextureKind;
  bool _sharedTextureAttached = false;
  bool _sharedTextureHandlerAttached = false;
  int _sharedTextureWidth = 0;
  int _sharedTextureHeight = 0;

  @override
  GameEngineKind get kind => GameEngineKind.krkr;
  @override
  bool get isInitialized => _initialized;
  @override
  int get stageWidth => _stageWidth;
  @override
  int get stageHeight => _stageHeight;
  @override
  ValueListenable<bool> get cursorHidden => _cursorHidden;
  @override
  ValueListenable<AvoidOverlay?> get avoidOverlay => _avoidOverlay;
  @override
  ValueListenable<String?> get windowTitle => _windowTitle;
  @override
  EngineMediaHost get media => _media;
  @override
  Set<EngineSessionState> get supportedSessionStates => const {
    EngineSessionState.active,
    EngineSessionState.frozen,
    EngineSessionState.suspended,
  };
  @override
  EngineSessionState get sessionState => _sessionState;
  @override
  Future<EngineSessionState> setSessionState(EngineSessionState state) {
    final target = supportedSessionStates.contains(state)
        ? state
        : EngineSessionState.suspended;
    final transition = _sessionTransition.then((_) async {
      if (_sessionState == target) return;
      _sessionState = target;
      if (target == EngineSessionState.active) {
        await _media.setSuspended(false);
        return;
      }
      await _media.setSuspended(true);
      if (target.releasesPresentation) {
        await SharedTextureSessionCoordinator.release(this);
      }
    });
    _sessionTransition = transition.catchError((_) {});
    return transition.then((_) => target);
  }

  @override
  Future<void> initialize() async {
    final epoch = ++_epoch;
    try {
      if (defaultTargetPlatform == TargetPlatform.android) {
        final ready = await const MethodChannel(
          'moe.alphaly.art3m1s/native_ptrs',
        ).invokeMethod<bool>('prepareKrkrHost');
        if (_epoch != epoch) return;
        if (ready != true) throw StateError('KRKR Android 原生宿主未准备就绪');
      }
      _library = _openCoreLibrary();
      final host = CoreKrkrHostV2.tryLoad(_library!);
      if (host != null && Platform.isMacOS) {
        final callbacks = await const MethodChannel(
          'art3m1s/krkr_project',
        ).invokeListMethod<int>('fileCallbacks');
        if (_epoch != epoch) return;
        if (callbacks == null ||
            callbacks.length != 3 ||
            callbacks.any((address) => address == 0)) {
          throw StateError('KRKR Host 文件接口不可用');
        }
        _fileCallbacks = callbacks;
        _projectHost = host;
      }
      _supportsCpuFrames = host?.supportsCpuFrames ?? false;
      _api = host?.runtime ?? CoreKrkrApiV1.tryLoad(_library!);
      if (_api == null) {
        throw StateError('art3m1s-core 未导出兼容的 KRKR API v1');
      }
      _controls = host?.controls ?? CoreKrkrControlV1.tryLoad(_library!);
      if (_controls == null) throw StateError('KRKR 原生音频控制接口不可用；请重新构建 core');
      _diagnostics =
          host?.diagnostics ?? CoreKrkrDiagnosticsV1.tryLoad(_library!);
      if (_diagnostics == null) {
        Log.warn('[KrkrEngineRuntime] KRKR 诊断接口不可用');
      }
      _initialized = true;
      Log.info(
        '[KrkrEngineRuntime] 使用 ${_projectHost != null ? 'Host v2' : 'API v1'} 项目入口',
      );
    } catch (error) {
      if (_epoch != epoch) return;
      Log.error('[KrkrEngineRuntime] KRKR 后端加载失败: $error');
      _shutdownNative();
    }
  }

  @override
  void shutdown() {
    _shutdownNative();
  }

  void _shutdownNative() {
    _epoch++;
    final api = _api;
    final runtime = _runtime;
    _detachSharedTexture();
    if (_sharedTextureId != null) {
      unawaited(_sharedTextureChannel.invokeMethod<void>('release'));
    }
    if (_sharedTextureHandlerAttached) {
      _sharedTextureChannel.setMethodCallHandler(null);
      _sharedTextureHandlerAttached = false;
    }
    unawaited(SharedTextureSessionCoordinator.abandon(this));
    _runtime = 0;
    _cpuFrames = false;
    _supportsCpuFrames = false;
    if (api != null && runtime > 0) {
      _drainNativeLogs();
      api.destroyRuntime(runtime);
      _drainNativeLogs();
    }
    _projectSource?.dispose();
    _projectSource = null;
    _mountedDirectory = null;
    _projectHost = null;
    _fileCallbacks = null;
    _archiveKey = '';
    _controls = null;
    _initialized = false;
    _exitRequested = false;
    _api = null;
    _diagnostics = null;
    _library = null;
    _sharedTextureId = null;
    _sharedTextureKind = null;
    _sharedTextureWidth = 0;
    _sharedTextureHeight = 0;
  }

  @override
  Future<Uint8List?> prepareProject({
    required String projectPath,
    required bool isArchive,
    required bool environmentPatchEnabled,
    required String platform,
  }) async {
    if (isArchive) throw UnsupportedError('KRKR 不支持 PFS 归档项目');
    final api = _api;
    if (api == null) return null;
    final probe = api.probeProject(projectPath);
    if (probe == null) {
      throw StateError('KRKR 入口探测失败 (status ${api.lastStatus})');
    }
    if (!probe.isKrkr) {
      throw StateError('目录中没有可识别的 XP3/TJS Kirikiri 入口');
    }
    Log.info('[KrkrEngineRuntime] 启动入口: $projectPath');
    final epoch = _epoch;
    if (_fileCallbacks case final callbacks?) {
      if (_runtime != 0) throw StateError('KRKR 已经挂载了项目');
      final String archiveKey;
      final input = File(projectPath);
      late final Directory root;
      if (await input.exists()) {
        root = input.parent;
        archiveKey = input.uri.pathSegments.last;
      } else {
        root = Directory(projectPath);
        String? data;
        final archives = <String>[];
        var loose = false;
        await for (final entry in root.list()) {
          if (entry is! File) continue;
          final name = entry.uri.pathSegments.last;
          switch (name.toLowerCase()) {
            case 'data.xp3':
              data = name;
            case 'startup.tjs':
              loose = true;
            case final other when other.endsWith('.xp3'):
              archives.add(name);
          }
        }
        archiveKey =
            data ?? (!loose && archives.length == 1 ? archives.single : '');
      }
      final resolved = await root.resolveSymbolicLinks();
      if (epoch != _epoch) return null;
      _archiveKey = archiveKey;
      _mountedDirectory = resolved;
      _projectSource?.dispose();
      _projectSource = KrkrProjectSource(resolved, callbacks);
    }
    _projectPath = projectPath;
    return Uint8List(0);
  }

  @override
  void createRuntime(int stageWidth, int stageHeight, {int backend = 0}) {
    final api = _api;
    final projectPath = _projectPath;
    if (api == null || projectPath == null) return;
    if (_runtime > 0) return;
    final host = _projectHost;
    final source = _projectSource;
    if (host != null && (source == null || _saveDirectory == null)) {
      Log.error('[KrkrEngineRuntime] Host v2 需要项目和存档目录');
      return;
    }
    if (_mountedDirectory case final root?) {
      try {
        _importLegacySaves(root, _saveDirectory!);
      } on IOException catch (error) {
        Log.warn('[KrkrEngineRuntime] 无法导入项目旧存档: $error');
      }
    }
    _runtime = api.createRuntime(
      gameRoot: projectPath,
      saveRoot: _saveDirectory,
      width: stageWidth,
      height: stageHeight,
      backend: backend,
      host: host,
      source: source,
      archiveKey: _archiveKey,
    );
    if (_runtime == 0 &&
        _supportsCpuFrames &&
        api.lastStatus == art3m1sKrkrStatusUnsupported) {
      _runtime = api.createRuntime(
        gameRoot: projectPath,
        saveRoot: _saveDirectory,
        width: stageWidth,
        height: stageHeight,
        cpuFrames: true,
        host: host,
        source: source,
        archiveKey: _archiveKey,
      );
      _cpuFrames = _runtime != 0;
      if (_cpuFrames) Log.info('[KrkrEngineRuntime] 使用软件 RGBA 输出');
    }
    if (_runtime == 0 &&
        host == null &&
        !_supportsCpuFrames &&
        _saveDirectory != null &&
        api.lastStatus == art3m1sKrkrStatusUnsupported) {
      Log.warn('[KrkrEngineRuntime] 当前 Core 使用项目内的 savedata');
      _runtime = api.createRuntime(
        gameRoot: projectPath,
        width: stageWidth,
        height: stageHeight,
        backend: backend,
      );
    }
    _drainNativeLogs();
    if (_runtime <= 0) {
      Log.error(
        '[KrkrEngineRuntime] runtime create failed (${api.lastStatus})',
      );
      return;
    }
    _stageWidth = api.stageWidth(_runtime);
    _stageHeight = api.stageHeight(_runtime);
    _applyDebug();
    _exitRequested = false;
  }

  @override
  bool loadProjectBytes(Uint8List iniContent, {String platform = 'WINDOWS'}) =>
      _runtime > 0;

  @override
  bool advanceWithoutRender(int deltaMs) => _tick(deltaMs);

  @override
  Uint8List? advanceAndRender(int deltaMs) {
    if (_sessionState != EngineSessionState.active) return null;
    if (!_tick(deltaMs)) return null;
    final api = _api;
    if (api == null || _runtime <= 0) return null;
    final frame = api.acquireFrame(_runtime);
    if (frame == null) return null;
    _stageWidth = frame.width;
    _stageHeight = frame.height;
    return frame.pixels;
  }

  bool _tick(int deltaMs) {
    if (_sessionState != EngineSessionState.active) return false;
    final api = _api;
    final runtime = _runtime;
    if (api == null || runtime <= 0) return false;
    final status = api.tick(runtime);

    _drainNativeLogs();
    if (status != art3m1sKrkrStatusOk) {
      _exitRequested = true;
      Log.error('[KrkrEngineRuntime] runtime tick failed ($status)');
      return false;
    }
    return true;
  }

  void _pushInput(List<KrkrCoreInputEvent> events) {
    final api = _api;
    if (api == null || _runtime <= 0 || events.isEmpty) return;
    final status = api.pushInput(_runtime, events);
    if (status != art3m1sKrkrStatusOk) {
      Log.warn('[KrkrEngineRuntime] input rejected ($status)');
    }
  }

  @override
  void feedMouse(int x, int y) {
    if (!_inputGate.mouseMove) return;
    _pointerX = x;
    _pointerY = y;
    _pushInput([
      KrkrCoreInputEvent(
        kind: art3m1sKrkrInputPointerMove,
        phase: art3m1sKrkrInputPhaseMove,
        x: x,
        y: y,
      ),
    ]);
  }

  @override
  void feedClick() {
    if (!_inputGate.mouseButtons) return;
    _pushInput([
      KrkrCoreInputEvent(
        kind: art3m1sKrkrInputPointerButton,
        code: art3m1sKrkrPointerLeft,
        phase: art3m1sKrkrInputPhaseDown,
        x: _pointerX,
        y: _pointerY,
      ),
      KrkrCoreInputEvent(
        kind: art3m1sKrkrInputPointerButton,
        code: art3m1sKrkrPointerLeft,
        phase: art3m1sKrkrInputPhaseUp,
        x: _pointerX,
        y: _pointerY,
      ),
    ]);
  }

  @override
  void feedMouseButton(int button, bool pressed) {
    if (!_inputGate.mouseButtons) return;
    final code = switch (button) {
      2 => art3m1sKrkrPointerRight,
      3 => art3m1sKrkrPointerMiddle,
      _ => art3m1sKrkrPointerLeft,
    };
    _pushInput([
      KrkrCoreInputEvent(
        kind: art3m1sKrkrInputPointerButton,
        code: code,
        phase: pressed ? art3m1sKrkrInputPhaseDown : art3m1sKrkrInputPhaseUp,
        x: _pointerX,
        y: _pointerY,
      ),
    ]);
  }

  @override
  void feedTouch(int id, int phase, int x, int y) {
    if (!_inputGate.touch) return;
    _pointerX = x;
    _pointerY = y;
    final events = <KrkrCoreInputEvent>[
      KrkrCoreInputEvent(
        kind: art3m1sKrkrInputPointerMove,
        phase: art3m1sKrkrInputPhaseMove,
        x: x,
        y: y,
        id: id,
      ),
    ];
    if (phase == 0 || phase == 2) {
      events.add(
        KrkrCoreInputEvent(
          kind: art3m1sKrkrInputPointerButton,
          code: art3m1sKrkrPointerLeft,
          phase: phase == 0
              ? art3m1sKrkrInputPhaseDown
              : art3m1sKrkrInputPhaseUp,
          x: x,
          y: y,
          id: id,
        ),
      );
    }
    _pushInput(events);
  }

  @override
  void feedKey(int keyCode, bool pressed) {
    final mapped = _inputGate.filterKey(keyCode);
    if (mapped != null) _pushKey(mapped, pressed);
  }

  @override
  void feedForwardedKey(int keyCode, bool pressed) {
    final mapped = _inputGate.filterForwardedKey(keyCode);
    if (mapped == null) return;
    // PlayerScreen's legacy wheel forwarding uses these Artemis virtual keys.
    if (pressed && (mapped == 136 || mapped == 137)) {
      feedWheel(0, mapped == 136 ? 1 : -1);
      return;
    }
    _pushKey(mapped, pressed);
  }

  void _pushKey(int keyCode, bool pressed) {
    _pushInput([
      KrkrCoreInputEvent(
        kind: art3m1sKrkrInputKey,
        code: keyCode,
        phase: pressed ? art3m1sKrkrInputPhaseDown : art3m1sKrkrInputPhaseUp,
      ),
    ]);
  }

  @override
  void feedWheel(double deltaX, double deltaY) {
    final value = deltaY.round();
    if (value == 0) return;
    _pushInput([
      KrkrCoreInputEvent(
        kind: art3m1sKrkrInputWheel,
        x: _pointerX,
        y: _pointerY,
        value: value,
      ),
    ]);
  }

  @override
  bool isExitRequested() {
    final api = _api;
    if (_exitRequested) return true;
    if (api == null || _runtime <= 0) return false;
    _exitRequested = api.isExitRequested(_runtime);
    return _exitRequested;
  }

  @override
  void notifyLifecycle(int state) {
    if (state == 0) {
      _pushInput(const [KrkrCoreInputEvent(kind: art3m1sKrkrInputQuit)]);
      return;
    }
    _pushInput([
      KrkrCoreInputEvent(
        kind: art3m1sKrkrInputFocus,
        phase: state == 2 ? art3m1sKrkrInputPhaseDown : art3m1sKrkrInputPhaseUp,
      ),
    ]);
  }

  static void _importLegacySaves(String root, String saveDir) {
    final marker = File('$saveDir/.krkr-imported');
    if (marker.existsSync()) return;
    final legacy = Directory('$root/savedata');
    final destination = Directory(saveDir)..createSync(recursive: true);
    if (FileSystemEntity.typeSync(legacy.path, followLinks: false) ==
        FileSystemEntityType.directory) {
      final oldPath = legacy.resolveSymbolicLinksSync();
      final newPath = destination.resolveSymbolicLinksSync();
      if (newPath == oldPath || newPath.startsWith('$oldPath/')) return;
      for (final file
          in legacy
              .listSync(recursive: true, followLinks: false)
              .whereType<File>()) {
        final target = File(
          '$newPath/${file.path.substring(legacy.path.length + 1)}',
        );
        if (FileSystemEntity.typeSync(target.path, followLinks: false) !=
            FileSystemEntityType.notFound) {
          continue;
        }
        target.parent.createSync(recursive: true);
        file.copySync(target.path);
      }
    }
    marker.writeAsStringSync('1');
  }

  @override
  void setSaveDir(String dir) {
    _saveDirectory = dir;
  }

  @override
  void configureInputGate(InputGatePolicy gate) => _inputGate = gate;
  @override
  void configureTranslation(TextTranslationService? service) {
    if (service != null) unawaited(service.dispose());
  }

  @override
  void registerFileReader() {}
  @override
  void setDebug(bool enabled) {
    _debugEnabled = enabled;
    _applyDebug();
  }

  void _applyDebug() {
    if (_runtime <= 0 || _diagnostics == null) return;
    final status = _diagnostics!.setDebug(_runtime, _debugEnabled);
    if (status != art3m1sKrkrStatusOk) {
      Log.warn('[KrkrEngineRuntime] 调试日志设置失败: $status');
    }
  }

  void _drainNativeLogs() {
    final diagnostics = _diagnostics;
    if (diagnostics == null) return;
    for (var batch = 0; batch < 8; batch++) {
      final records = diagnostics.pollLogs();
      if (records.isEmpty) break;
      for (final record in records) {
        final message = '[KRKR] ${record.message}';
        switch (record.level) {
          case 69: // E
            Log.error(message);
          case 87: // W
            Log.warn(message);
          case 68: // D
            Log.debug(message);
          default:
            Log.info(message);
        }
      }
    }
  }

  @override
  void setDamageVisualization(bool enabled) {}
  @override
  void setReportedOs(String? os) {}
  @override
  bool setFontOverride(Uint8List bytes) => false;
  @override
  void clearFontOverride() {}
  @override
  bool get supportsSpatialUpscaling => false;
  @override
  bool setRenderQuality(EngineRenderQuality quality) => false;
  @override
  bool configureSpatialUpscale(double renderScale, {double sharpness = 0}) =>
      false;
  @override
  bool get hasActiveSharedTexture =>
      _sharedTextureId != null && _sharedTextureAttached;
  @override
  int? get sharedTextureId => _sharedTextureId;
  @override
  int get sharedTextureWidth => _sharedTextureWidth;
  @override
  int get sharedTextureHeight => _sharedTextureHeight;
  @override
  Future<int?> enableSharedTexture({
    int? outputWidth,
    int? outputHeight,
  }) async {
    final api = _api;
    final runtime = _runtime;
    if (api == null || runtime <= 0 || _cpuFrames) return null;
    final epoch = _epoch;
    final width = math.max(outputWidth ?? _stageWidth, _stageWidth);
    final height = math.max(outputHeight ?? _stageHeight, _stageHeight);
    if (_sharedTextureAttached &&
        _sharedTextureId != null &&
        _sharedTextureWidth == width &&
        _sharedTextureHeight == height) {
      return _sharedTextureId;
    }

    try {
      final textureId =
          await SharedTextureSessionCoordinator.runWithOwnership<int?>(
            this,
            _releaseSharedTextureForSession,
            () async {
              if (_epoch != epoch ||
                  _sessionState != EngineSessionState.active) {
                return null;
              }
              if (!_sharedTextureHandlerAttached) {
                _sharedTextureChannel.setMethodCallHandler(
                  _handleSharedTextureCall,
                );
                _sharedTextureHandlerAttached = true;
              }
              _detachSharedTexture();
              final descriptor = await _sharedTextureChannel
                  .invokeMapMethod<String, dynamic>('create', {
                    'width': width,
                    'height': height,
                  });
              if (_epoch != epoch ||
                  _runtime != runtime ||
                  _sessionState != EngineSessionState.active) {
                await _sharedTextureChannel.invokeMethod<void>('release');
                return null;
              }
              if (descriptor == null ||
                  !_attachSharedTexture(
                    descriptor,
                    width: width,
                    height: height,
                  )) {
                Log.warn('[KrkrEngineRuntime] 共享纹理 attach 失败，使用 RGBA 回读');
                return null;
              }
              Log.info(
                '[KrkrEngineRuntime] art3m1s-render 共享纹理已启用: '
                'id=$_sharedTextureId ${width}x$height',
              );
              return _sharedTextureId;
            },
          );
      if (textureId == null) {
        await SharedTextureSessionCoordinator.release(this);
      }
      return textureId;
    } catch (error) {
      Log.warn('[KrkrEngineRuntime] 共享纹理不可用，使用 RGBA 回读: $error');
      _sharedTextureId = null;
      _sharedTextureKind = null;
      await SharedTextureSessionCoordinator.release(this);
      return null;
    }
  }

  bool _attachSharedTexture(
    Map<dynamic, dynamic> descriptor, {
    int? width,
    int? height,
  }) {
    final api = _api;
    final runtime = _runtime;
    final textureId = (descriptor['textureId'] as num?)?.toInt();
    if (api == null || runtime <= 0 || textureId == null) return false;
    final surfaceWidth = width ?? _sharedTextureWidth;
    final surfaceHeight = height ?? _sharedTextureHeight;
    if (surfaceWidth <= 0 || surfaceHeight <= 0) return false;

    final candidates = <(int?, int?)>[
      (
        (descriptor['kind'] as num?)?.toInt(),
        (descriptor['handle'] as num?)?.toInt(),
      ),
      (
        (descriptor['fallbackKind'] as num?)?.toInt(),
        (descriptor['fallbackHandle'] as num?)?.toInt(),
      ),
    ];
    for (final (kind, handle) in candidates) {
      if (kind == null || handle == null || handle == 0) continue;
      final status = api.setExternalSurface(
        runtime,
        kind,
        Pointer<Void>.fromAddress(handle),
        surfaceWidth,
        surfaceHeight,
      );
      if (status != art3m1sKrkrStatusOk) continue;
      _sharedTextureId = textureId;
      _sharedTextureKind = kind;
      _sharedTextureAttached = true;
      _sharedTextureWidth = surfaceWidth;
      _sharedTextureHeight = surfaceHeight;
      return true;
    }
    return false;
  }

  Future<void> _handleSharedTextureCall(MethodCall call) async {
    switch (call.method) {
      case 'surfaceCleanup':
        _detachSharedTexture();
      case 'surfaceAvailable':
        final descriptor = call.arguments;
        if (descriptor is Map && !_attachSharedTexture(descriptor)) {
          Log.warn('[KrkrEngineRuntime] 无法重新绑定共享纹理 surface');
        }
    }
  }

  void _detachSharedTexture() {
    final api = _api;
    final runtime = _runtime;
    if (api != null && runtime > 0 && _sharedTextureAttached) {
      api.clearExternalSurface(runtime);
    }
    _sharedTextureAttached = false;
  }

  Future<void> _releaseSharedTextureForSession() async {
    _detachSharedTexture();
    try {
      if (_sharedTextureId != null) {
        await _sharedTextureChannel.invokeMethod<void>('release');
      }
    } catch (error) {
      Log.warn('[KrkrEngineRuntime] 共享纹理释放失败: $error');
    }
    if (_sharedTextureHandlerAttached) {
      _sharedTextureChannel.setMethodCallHandler(null);
      _sharedTextureHandlerAttached = false;
    }
    _sharedTextureId = null;
    _sharedTextureKind = null;
    _sharedTextureWidth = 0;
    _sharedTextureHeight = 0;
  }

  @override
  int advanceAndPresent(int deltaMs) {
    if (_sessionState != EngineSessionState.active) return -1;
    if (!_sharedTextureAttached) return -1;
    if (!_tick(deltaMs)) {
      _detachSharedTexture();
      return -1;
    }
    if (_sharedTextureKind == 2 || _sharedTextureKind == 3) {
      unawaited(
        _sharedTextureChannel.invokeMethod<void>('frameAvailable').catchError((
          Object error,
        ) {
          Log.warn('[KrkrEngineRuntime] 共享纹理帧通知失败: $error');
        }),
      );
    }
    return 1;
  }

  @override
  bool setProfilerEnabled(bool enabled) => false;
  @override
  ProfilerSnapshot? readProfilerSnapshot() => null;
  @override
  bool submitDialog(bool accepted, String text) => false;
  @override
  void notifyMouseActivity() {}
  @override
  void setWindowStateBits({bool? fullscreen, bool? minimized}) {}

  static DynamicLibrary _openCoreLibrary() => openEngineCoreLibrary();
}

class _KrkrMediaHost implements EngineMediaHost {
  _KrkrMediaHost({required this.onVolume, required this.onSuspended});
  final void Function(double) onVolume;
  final void Function(bool) onSuspended;
  @override
  ValueListenable<EngineVideoPlayback?> get videoPlayback =>
      const AlwaysStoppedAnimation(null);
  @override
  ValueListenable<bool> get fullscreenVideoBlocking =>
      const AlwaysStoppedAnimation(false);
  @override
  bool get isFullscreenVideoBlocking => false;
  @override
  void handleEngineAudioCommand(EngineAudioCommand command) {
    if (command.kind == EngineAudioCommandKind.masterVolume) {
      onVolume(command.volume.clamp(0.0, 1.0));
    }
  }

  @override
  Future<void> setSuspended(bool suspended) async => onSuspended(suspended);
  @override
  Future<void> skipVideo() async {}
}
