import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';

import '../../../models/game_engine.dart';
import '../../../models/input_gate.dart';
import '../../../services/logger.dart';
import '../../../services/text_translation_service.dart';
import '../../engine_runtime.dart';
import '../../shared/shared_texture_session.dart';

class RnscripterEngineRuntime extends UnsupportedEngineRuntime {
  RnscripterEngineRuntime({this.onWindowAction})
    : super(GameEngineKind.rnscripter);

  final FutureOr<void> Function(EngineWindowAction action)? onWindowAction;
  Future<void>? _windowWork;

  static const _maxTranslationRequestBytes = 65536;
  static const _maxTranslationRequestsPerTick = 4;

  _RnscripterApi? _api;
  Pointer<Void> _runtime = nullptr;
  Pointer<Uint8> _pixels = nullptr;
  int _width = 0;
  int _height = 0;
  int _pointerX = 0;
  int _pointerY = 0;
  bool _pointerMovePending = false;
  bool _framePending = false;
  bool _hasRenderedFrame = false;
  int _surfaceEpoch = 0;
  int? _sharedTextureId;
  bool _exited = false;
  bool _leftPressed = false;
  bool _hostSuspended = false;
  bool _fullscreen = false;
  String? _root;
  String? _saveDir;
  TextTranslationService? _translation;
  Pointer<Uint8> _translationRequest = nullptr;
  int _translationGeneration = 0;
  bool _translationCacheDirty = false;
  InputGatePolicy _inputGate = InputGatePolicy.full;
  EngineSessionState _sessionState = EngineSessionState.active;

  @override
  bool get isInitialized => _api != null;
  @override
  int get stageWidth => _width;
  @override
  int get stageHeight => _height;
  @override
  EngineSessionState get sessionState => _sessionState;
  @override
  Set<EngineSessionState> get supportedSessionStates => const {
    EngineSessionState.active,
    EngineSessionState.frozen,
  };

  @override
  Future<EngineSessionState> setSessionState(EngineSessionState state) async {
    final applied = state == EngineSessionState.active
        ? state
        : EngineSessionState.frozen;
    if (_sessionState != applied) {
      _sessionState = applied;
      _syncPause();
      if (!applied.isRunning) {
        _invalidateSharedTexture();
        await SharedTextureSessionCoordinator.release(this);
      }
    }
    return _sessionState;
  }

  void setHostSuspended(bool suspended) {
    if (_hostSuspended == suspended) return;
    _hostSuspended = suspended;
    _syncPause();
  }

  bool get _paused => _hostSuspended || !_sessionState.isRunning;

  void _syncPause() {
    if (_paused) _leftPressed = false;
    if (_runtime == nullptr) return;
    _api!.setPaused(_runtime, _paused);
    if (_acceptsInput && _pointerMovePending) {
      _pointerMovePending = false;
      if (_inputGate.mouseMove) {
        final outside =
            _pointerX < 0 ||
            _pointerY < 0 ||
            _pointerX >= _width ||
            _pointerY >= _height;
        final sync = _api!.syncPointer ?? (outside ? _api!.pointerMove : null);
        sync?.call(_runtime, _pointerX, _pointerY);
      }
    }
  }

  @override
  Future<void> initialize() async {
    if (_api != null) return;
    final configured = Platform.environment['ART3M1S_RNSCRIPTER_LIBRARY'];
    if (configured != null && configured.isNotEmpty) {
      _api = _RnscripterApi(DynamicLibrary.open(configured));
      return;
    }
    if (!Platform.isMacOS) {
      throw StateError('当前平台的应用构建未包含 RNScripter 播放组件');
    }
    final executable = File(Platform.resolvedExecutable).parent;
    final library =
        '${executable.parent.path}/Frameworks/'
        'libart3m1s_rnscripter_host.dylib';
    if (!File(library).existsSync()) {
      throw StateError('当前应用构建未包含 RNScripter 播放组件');
    }
    _api = _RnscripterApi(DynamicLibrary.open(library));
  }

  @override
  Future<Uint8List?> prepareProject({
    required String projectPath,
    required bool isArchive,
    required bool environmentPatchEnabled,
    required String platform,
  }) async {
    if (isArchive) throw StateError('请选择 RNScripter 游戏目录');
    _root = projectPath;
    return Uint8List(0);
  }

  @override
  void setWindowStateBits({bool? fullscreen, bool? minimized}) {
    if (fullscreen == null || _fullscreen == fullscreen) return;
    _fullscreen = fullscreen;
    if (_runtime != nullptr) _api?.setFullscreen?.call(_runtime, fullscreen);
  }

  @override
  void setSaveDir(String dir) => _saveDir = dir;

  @override
  bool loadProjectBytes(Uint8List iniContent, {String platform = 'WINDOWS'}) {
    final api = _api;
    final root = _root;
    if (api == null || root == null) return false;
    _closeRuntime();
    final runtime = using(
      (arena) => api.open(root.toNativeUtf8(allocator: arena)),
    );
    if (runtime == nullptr) return false;
    _runtime = runtime;
    _width = api.width(runtime);
    _height = api.height(runtime);
    if (_width <= 0 || _width > 4096 || _height <= 0 || _height > 4096) {
      _closeRuntime();
      return false;
    }
    final saveDir = _saveDir;
    if (saveDir != null && saveDir.isNotEmpty) {
      final result = using(
        (arena) => api.setSaveDirectory(
          runtime,
          saveDir.toNativeUtf8(allocator: arena),
        ),
      );
      if (result != 0) {
        _closeRuntime();
        throw StateError('无法打开 RNScripter 游戏的存档目录');
      }
    }
    _pixels = malloc<Uint8>(_width * _height * 4);
    _exited = false;
    _configureNativeTranslation();
    api.setFullscreen?.call(runtime, _fullscreen);
    _syncPause();
    return true;
  }

  void _closeRuntime() {
    _windowWork = null;
    _invalidateSharedTexture();
    unawaited(SharedTextureSessionCoordinator.release(this));
    _translationGeneration++;
    _translationCacheDirty = false;
    _freeTranslationBuffer();
    if (_runtime != nullptr) {
      _api?.close(_runtime);
      _runtime = nullptr;
    }
    if (_pixels != nullptr) {
      malloc.free(_pixels);
      _pixels = nullptr;
    }
    _framePending = false;
    _hasRenderedFrame = false;
    _width = 0;
    _height = 0;
    _pointerX = 0;
    _pointerY = 0;
    _pointerMovePending = false;
    _leftPressed = false;
  }

  @override
  void shutdown() {
    _closeRuntime();
    configureTranslation(null);
    _api = null;
    _root = null;
    _saveDir = null;
  }

  @override
  void configureTranslation(TextTranslationService? service) {
    final previous = _translation;
    if (identical(previous, service)) return;
    _translationGeneration++;
    if (_translationRequest != nullptr) _stopNativeTranslationRequests();
    _translation = service;
    _configureNativeTranslation();
    if (previous != null) unawaited(previous.dispose());
  }

  void _configureNativeTranslation() {
    if (_runtime == nullptr) return;
    _syncTranslationCache();
    if (_translation?.hostOnlineEnabled != true) return;
    final setOnlineTranslation = _api!.setOnlineTranslation;
    if (setOnlineTranslation == null) {
      Log.warn('[RNScripter] 此版本的播放组件仅支持翻译补丁和缓存');
      return;
    }
    if (setOnlineTranslation(_runtime, true) != 0) {
      Log.warn('[RNScripter] 无法启用在线翻译');
      return;
    }
    _translationRequest = malloc<Uint8>(_maxTranslationRequestBytes);
  }

  void _stopNativeTranslationRequests() {
    _api!.setOnlineTranslation!(_runtime, false);
    _freeTranslationBuffer();
  }

  void _freeTranslationBuffer() {
    if (_translationRequest == nullptr) return;
    malloc.free(_translationRequest);
    _translationRequest = nullptr;
  }

  void _syncTranslationCache() {
    _translationCacheDirty = false;
    final service = _translation;
    final replacements = service != null && service.hostTranslationEnabled
        ? service.hostReplacementTable
        : const <String, String>{};
    final status = using(
      (arena) => _api!.setTranslation(
        _runtime,
        jsonEncode(replacements).toNativeUtf8(allocator: arena),
      ),
    );
    if (status != 0) Log.warn('[RNScripter] 无法加载翻译对照表');
  }

  void _drainTranslationRequests() {
    final service = _translation;
    if (service == null || _translationRequest == nullptr) return;
    final generation = _translationGeneration;
    for (var i = 0; i < _maxTranslationRequestsPerTick; i++) {
      final length = _api!.takeTranslationRequest!(
        _runtime,
        _translationRequest,
        _maxTranslationRequestBytes,
      );
      if (length == 0) return;
      if (length < 0 || length > _maxTranslationRequestBytes) {
        Log.warn('[RNScripter] 无法读取在线翻译请求');
        _stopNativeTranslationRequests();
        return;
      }
      final source = utf8.decode(_translationRequest.asTypedList(length));
      service.enqueue(
        source,
        onComplete: (value) {
          if (generation == _translationGeneration &&
              !_exited &&
              value != null &&
              value.isNotEmpty) {
            _translationCacheDirty = true;
          }
        },
      );
    }
  }

  bool get _acceptsInput => _runtime != nullptr && !_exited && !_paused;

  bool get supportsSharedTexture => Platform.isMacOS && _api?.surface != null;

  @override
  bool get hasActiveSharedTexture => _sharedTextureId != null;
  @override
  int? get sharedTextureId => _sharedTextureId;
  @override
  int get sharedTextureWidth => hasActiveSharedTexture ? _width : 0;
  @override
  int get sharedTextureHeight => hasActiveSharedTexture ? _height : 0;

  @override
  Future<int?> enableSharedTexture({int? outputWidth, int? outputHeight}) {
    final surface = _api?.surface;
    final runtime = _runtime;
    if (!Platform.isMacOS ||
        surface == null ||
        runtime == nullptr ||
        !_sessionState.isRunning ||
        _exited) {
      return Future.value(null);
    }
    final epoch = _surfaceEpoch;
    bool stillActive() =>
        epoch == _surfaceEpoch && _sessionState.isRunning && !_exited;
    return SharedTextureSessionCoordinator.runWithOwnership<int?>(
      this,
      _releaseSharedTexture,
      () async {
        if (!stillActive()) return null;
        if (_sharedTextureId != null) return _sharedTextureId;
        try {
          final descriptor = await SharedTextureHost.create(_width, _height);
          if (stillActive() && descriptor != null) {
            final id = descriptor['textureId'];
            final handle = descriptor['handle'];
            if (id is int &&
                id >= 0 &&
                descriptor['kind'] == 2 &&
                handle is int &&
                handle != 0) {
              final status = surface.attach(
                runtime,
                Pointer.fromAddress(handle),
                _width,
                _height,
              );
              if (status == 0) {
                _sharedTextureId = id;
                _framePending = _hasRenderedFrame;
                return id;
              }
              surface.detach(runtime);
            }
            Log.warn('[RNScripter] 无法绑定共享纹理，使用 RGBA 回读');
          }
        } catch (error) {
          Log.warn('[RNScripter] 无法创建共享纹理，使用 RGBA 回读: $error');
        }
        await _releaseSharedTexture();
        return null;
      },
    );
  }

  void _invalidateSharedTexture() {
    _surfaceEpoch++;
    _detachSharedTexture();
  }

  void _detachSharedTexture() {
    if (_sharedTextureId == null) return;
    _api!.surface!.detach(_runtime);
    _sharedTextureId = null;
    _framePending = _hasRenderedFrame;
  }

  Future<void> _releaseSharedTexture() async {
    _detachSharedTexture();
    try {
      await SharedTextureHost.release();
    } catch (error) {
      Log.warn('[RNScripter] 无法释放共享纹理: $error');
    }
  }

  void _fallbackToReadback() {
    _invalidateSharedTexture();
    unawaited(SharedTextureSessionCoordinator.release(this));
  }

  bool _advance(int deltaMs) {
    if (!_acceptsInput) return false;
    if (_windowWork != null) return true;
    if (_translationCacheDirty) _syncTranslationCache();
    final status = _api!.tick(_runtime, deltaMs.clamp(0, 1000));
    if (status == 1) {
      _hasRenderedFrame = true;
      _framePending = true;
    }
    if (status == 2 || status < 0) {
      if (status < 0) Log.error('[RNScripter] 游戏运行失败');
      _exited = true;
      return false;
    }
    final fullscreen = _api!.takeFullscreenRequest?.call(_runtime);
    if (fullscreen == 0 || fullscreen == 1) {
      final work = onWindowAction?.call(
        fullscreen == 1
            ? EngineWindowAction.enterFullscreen
            : EngineWindowAction.exitFullscreen,
      );
      if (work is Future<void>) {
        _windowWork = work;
        unawaited(
          work
              .catchError((Object error) {
                Log.warn('[RNScripter] Window request failed: $error');
              })
              .whenComplete(() {
                if (identical(_windowWork, work)) _windowWork = null;
              }),
        );
      }
    }
    _drainTranslationRequests();
    return true;
  }

  @override
  bool isExitRequested() => _exited;

  @override
  bool advanceWithoutRender(int deltaMs) => _advance(deltaMs);

  @override
  int advanceAndPresent(int deltaMs) {
    if (!hasActiveSharedTexture || !_advance(deltaMs) || !_framePending) {
      return 0;
    }
    if (_api!.surface!.present(_runtime) != 0) {
      Log.warn('[RNScripter] 无法呈现共享纹理，使用 RGBA 回读');
      _fallbackToReadback();
      return -1;
    }
    _framePending = false;
    final epoch = _surfaceEpoch;
    final textureId = _sharedTextureId;
    unawaited(
      SharedTextureHost.frameAvailable().catchError((Object error) {
        if (_surfaceEpoch != epoch || _sharedTextureId != textureId) return;
        Log.warn('[RNScripter] 无法通知共享纹理新帧，使用 RGBA 回读: $error');
        _fallbackToReadback();
      }),
    );
    return 1;
  }

  @override
  Uint8List? advanceAndRender(int deltaMs) {
    if (!_advance(deltaMs) || !_framePending) return null;
    _framePending = false;
    final length = _width * _height * 4;
    final status = _api!.readRgba(_runtime, _pixels, length);
    return status == 0 ? Uint8List.fromList(_pixels.asTypedList(length)) : null;
  }

  @override
  void configureInputGate(InputGatePolicy gate) => _inputGate = gate;

  @override
  void feedMouse(int x, int y) {
    if (!_inputGate.mouseMove) return;
    _pointerX = x;
    _pointerY = y;
    if (_acceptsInput) {
      _api!.pointerMove?.call(_runtime, x, y);
    } else if (_paused) {
      _pointerMovePending = true;
    }
  }

  void leaveStage() => feedMouse(-1, -1);

  @override
  void feedClick() {
    if (_inputGate.mouseButtons && _acceptsInput) {
      _api!.click(_runtime, _pointerX, _pointerY);
    }
  }

  @override
  void feedMouseButton(int button, bool pressed) {
    if (!_acceptsInput || !_inputGate.mouseButtons) return;
    final pointerButton = _api!.pointerButton;
    if (pointerButton != null) {
      pointerButton(_runtime, button, pressed, _pointerX, _pointerY);
      return;
    }
    if (button == 1) {
      if (!pressed && _leftPressed) feedClick();
      _leftPressed = pressed;
    }
  }

  @override
  void feedWheel(double deltaX, double deltaY) {
    if (_acceptsInput && _inputGate.wheelToKeys && deltaY != 0) {
      _api!.wheel?.call(_runtime, deltaY > 0);
    }
  }

  void cancelPointerButtons() {
    _leftPressed = false;
    if (_runtime != nullptr) _api!.cancelPointerButtons?.call(_runtime);
  }

  @override
  void feedKey(int keyCode, bool pressed) {
    _sendKey(_inputGate.filterKey(keyCode), pressed);
  }

  @override
  void feedForwardedKey(int keyCode, bool pressed) {
    _sendKey(_inputGate.filterForwardedKey(keyCode), pressed);
  }

  void _sendKey(int? keyCode, bool pressed) {
    if (!_acceptsInput || keyCode == null || keyCode < 0 || keyCode > 0xff) {
      return;
    }
    final keyEvent = _api!.keyEvent;
    if (keyEvent != null) {
      keyEvent(_runtime, keyCode, pressed);
    } else if (pressed) {
      _api!.key(_runtime, keyCode);
    }
  }
}

class _RnscripterApi {
  _RnscripterApi(DynamicLibrary library)
    : surface = _RnscripterSurfaceApi.load(library),
      open = library
          .lookupFunction<
            Pointer<Void> Function(Pointer<Utf8>),
            Pointer<Void> Function(Pointer<Utf8>)
          >('arns_open'),
      close = library
          .lookupFunction<
            Void Function(Pointer<Void>),
            void Function(Pointer<Void>)
          >('arns_close'),
      width = library
          .lookupFunction<
            Uint32 Function(Pointer<Void>),
            int Function(Pointer<Void>)
          >('arns_width'),
      height = library
          .lookupFunction<
            Uint32 Function(Pointer<Void>),
            int Function(Pointer<Void>)
          >('arns_height'),
      tick = library
          .lookupFunction<
            Int32 Function(Pointer<Void>, Uint32),
            int Function(Pointer<Void>, int)
          >('arns_tick'),
      click = library
          .lookupFunction<
            Void Function(Pointer<Void>, Int32, Int32),
            void Function(Pointer<Void>, int, int)
          >('arns_click'),
      key = library
          .lookupFunction<
            Void Function(Pointer<Void>, Uint32),
            void Function(Pointer<Void>, int)
          >('arns_key'),
      readRgba = library
          .lookupFunction<
            Int32 Function(Pointer<Void>, Pointer<Uint8>, Size),
            int Function(Pointer<Void>, Pointer<Uint8>, int)
          >('arns_read_rgba'),
      setTranslation = library
          .lookupFunction<
            Int32 Function(Pointer<Void>, Pointer<Utf8>),
            int Function(Pointer<Void>, Pointer<Utf8>)
          >('arns_set_translation'),
      setSaveDirectory = library
          .lookupFunction<
            Int32 Function(Pointer<Void>, Pointer<Utf8>),
            int Function(Pointer<Void>, Pointer<Utf8>)
          >('arns_set_save_directory'),
      setPaused = library
          .lookupFunction<
            Void Function(Pointer<Void>, Bool),
            void Function(Pointer<Void>, bool)
          >('arns_set_paused') {
    const setWindowState = 'arns_set_fullscreen';
    setFullscreen = library.providesSymbol(setWindowState)
        ? library.lookupFunction<
            Void Function(Pointer<Void>, Bool),
            void Function(Pointer<Void>, bool)
          >(setWindowState)
        : null;
    const fullscreen = 'arns_take_fullscreen_request';
    takeFullscreenRequest = library.providesSymbol(fullscreen)
        ? library.lookupFunction<
            Int32 Function(Pointer<Void>),
            int Function(Pointer<Void>)
          >(fullscreen)
        : null;
    const keyboard = 'arns_key_event';
    keyEvent = library.providesSymbol(keyboard)
        ? library.lookupFunction<
            Void Function(Pointer<Void>, Uint32, Bool),
            void Function(Pointer<Void>, int, bool)
          >(keyboard)
        : null;
    const move = 'arns_pointer_move';
    const button = 'arns_pointer_button';
    const cancel = 'arns_cancel_pointer_buttons';
    const scroll = 'arns_wheel';
    wheel = library.providesSymbol(scroll)
        ? library.lookupFunction<
            Void Function(Pointer<Void>, Bool),
            void Function(Pointer<Void>, bool)
          >(scroll)
        : null;
    pointerMove = library.providesSymbol(move)
        ? library.lookupFunction<
            Void Function(Pointer<Void>, Int32, Int32),
            void Function(Pointer<Void>, int, int)
          >(move)
        : null;
    const sync = 'arns_sync_pointer';
    syncPointer = library.providesSymbol(sync)
        ? library.lookupFunction<
            Void Function(Pointer<Void>, Int32, Int32),
            void Function(Pointer<Void>, int, int)
          >(sync)
        : null;
    if (library.providesSymbol(button) && library.providesSymbol(cancel)) {
      pointerButton = library
          .lookupFunction<
            Void Function(Pointer<Void>, Uint32, Bool, Int32, Int32),
            void Function(Pointer<Void>, int, bool, int, int)
          >(button);
      cancelPointerButtons = library
          .lookupFunction<
            Void Function(Pointer<Void>),
            void Function(Pointer<Void>)
          >(cancel);
    } else {
      pointerButton = null;
      cancelPointerButtons = null;
    }
    const enable = 'arns_set_online_translation';
    const request = 'arns_take_translation_request';
    if (library.providesSymbol(enable) && library.providesSymbol(request)) {
      setOnlineTranslation = library
          .lookupFunction<
            Int32 Function(Pointer<Void>, Bool),
            int Function(Pointer<Void>, bool)
          >(enable);
      takeTranslationRequest = library
          .lookupFunction<
            IntPtr Function(Pointer<Void>, Pointer<Uint8>, Size),
            int Function(Pointer<Void>, Pointer<Uint8>, int)
          >(request);
    } else {
      setOnlineTranslation = null;
      takeTranslationRequest = null;
    }
  }

  final _RnscripterSurfaceApi? surface;
  final Pointer<Void> Function(Pointer<Utf8>) open;
  final void Function(Pointer<Void>) close;
  final int Function(Pointer<Void>) width, height;
  final int Function(Pointer<Void>, int) tick;
  late final int Function(Pointer<Void>)? takeFullscreenRequest;
  late final void Function(Pointer<Void>, bool)? setFullscreen;
  final void Function(Pointer<Void>, int, int) click;
  late final void Function(Pointer<Void>, int, int)? pointerMove;
  late final void Function(Pointer<Void>, int, int)? syncPointer;
  late final void Function(Pointer<Void>, int, bool, int, int)? pointerButton;
  late final void Function(Pointer<Void>)? cancelPointerButtons;
  late final void Function(Pointer<Void>, bool)? wheel;
  final void Function(Pointer<Void>, int) key;
  late final void Function(Pointer<Void>, int, bool)? keyEvent;
  final int Function(Pointer<Void>, Pointer<Uint8>, int) readRgba;
  final int Function(Pointer<Void>, Pointer<Utf8>) setTranslation;
  late final int Function(Pointer<Void>, bool)? setOnlineTranslation;
  late final int Function(Pointer<Void>, Pointer<Uint8>, int)?
  takeTranslationRequest;
  final int Function(Pointer<Void>, Pointer<Utf8>) setSaveDirectory;
  final void Function(Pointer<Void>, bool) setPaused;
}

final class _RnscripterSurfaceApi {
  _RnscripterSurfaceApi(this.attach, this.detach, this.present);

  static _RnscripterSurfaceApi? load(DynamicLibrary library) {
    const attach = 'arns_attach_iosurface';
    const detach = 'arns_detach_iosurface';
    const present = 'arns_present';
    if (![attach, detach, present].every(library.providesSymbol)) return null;
    return _RnscripterSurfaceApi(
      library.lookupFunction<
        Int32 Function(Pointer<Void>, Pointer<Void>, Uint32, Uint32),
        int Function(Pointer<Void>, Pointer<Void>, int, int)
      >(attach),
      library.lookupFunction<
        Void Function(Pointer<Void>),
        void Function(Pointer<Void>)
      >(detach),
      library.lookupFunction<
        Int32 Function(Pointer<Void>),
        int Function(Pointer<Void>)
      >(present),
    );
  }

  final int Function(Pointer<Void>, Pointer<Void>, int, int) attach;
  final void Function(Pointer<Void>) detach;
  final int Function(Pointer<Void>) present;
}
