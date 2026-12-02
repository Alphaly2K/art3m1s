import 'dart:async';
import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';

import '../../../models/game_engine.dart';
import '../../../models/input_gate.dart';
import '../../../services/logger.dart';
import '../../engine_runtime.dart';
import '../../shared/shared_texture_session.dart';

final class EthornellEngineRuntime extends UnsupportedEngineRuntime {
  EthornellEngineRuntime() : super(GameEngineKind.ethornell);

  _EthornellApi? _api;
  Pointer<Void> _session = nullptr;
  Pointer<Uint8> _pixels = nullptr;
  String? _project;
  String? _saves;
  int _width = 0;
  int _height = 0;
  int _x = -1;
  int _y = -1;
  bool _hostSuspended = false;
  bool _framePending = false;
  bool _hasFrame = false;
  bool _ended = false;
  int _textureEpoch = 0;
  int? _textureId;
  EngineSessionState _state = EngineSessionState.active;
  InputGatePolicy _gate = InputGatePolicy.full;

  @override
  bool get isInitialized => _api != null;
  @override
  int get stageWidth => _width;
  @override
  int get stageHeight => _height;
  @override
  EngineSessionState get sessionState => _state;
  @override
  Set<EngineSessionState> get supportedSessionStates => const {
    EngineSessionState.active,
    EngineSessionState.frozen,
    EngineSessionState.suspended,
  };

  @override
  Future<void> initialize() async {
    if (_api != null) return;
    final configured = Platform.environment['ART3M1S_ETHORNELL_LIBRARY'];
    if (configured != null && configured.isNotEmpty) {
      _api = _EthornellApi(DynamicLibrary.open(configured));
      return;
    }
    if (Platform.isMacOS) {
      final executable = File(Platform.resolvedExecutable).parent;
      final library =
          '${executable.parent.path}/Frameworks/libart3m1s_ethornell_host.dylib';
      if (File(library).existsSync()) {
        _api = _EthornellApi(DynamicLibrary.open(library));
        return;
      }
    }
    throw StateError('当前应用构建未包含 Ethornell 播放组件');
  }

  @override
  Future<Uint8List?> prepareProject({
    required String projectPath,
    required bool isArchive,
    required bool environmentPatchEnabled,
    required String platform,
  }) async {
    if (isArchive || !await Directory(projectPath).exists()) return null;
    _project = projectPath;
    return Uint8List(0);
  }

  @override
  void setSaveDir(String dir) => _saves = dir;

  @override
  bool loadProjectBytes(Uint8List iniContent, {String platform = 'WINDOWS'}) {
    final api = _api;
    final project = _project;
    final saves = _saves;
    if (api == null || project == null || saves == null) return false;
    _closeSession();
    final session = using(
      (arena) => api.open(
        project.toNativeUtf8(allocator: arena),
        saves.toNativeUtf8(allocator: arena),
      ),
    );
    if (session == nullptr) throw StateError(api.errorMessage());
    _session = session;
    try {
      _syncStageSize();
    } catch (_) {
      _closeSession();
      rethrow;
    }
    _syncPause();
    return true;
  }

  bool get _paused => _hostSuspended || !_state.isRunning;

  @override
  Future<EngineSessionState> setSessionState(EngineSessionState state) async {
    _state = state == EngineSessionState.hibernated
        ? EngineSessionState.suspended
        : state;
    _syncPause();
    if (!_state.isRunning) {
      _textureEpoch++;
      await SharedTextureSessionCoordinator.release(this);
    }
    return _state;
  }

  void setHostSuspended(bool suspended) {
    if (_hostSuspended == suspended) return;
    _hostSuspended = suspended;
    _syncPause();
  }

  void _syncPause() {
    if (_session != nullptr) _api!.setPaused(_session, _paused);
  }

  void _syncStageSize() {
    final width = _api!.width(_session);
    final height = _api!.height(_session);
    if (width <= 0 || width > 8192 || height <= 0 || height > 8192) {
      throw StateError('Ethornell 游戏画面尺寸无效');
    }
    if (width == _width && height == _height) return;
    if (_textureId != null) _fallbackToReadback();
    if (_pixels != nullptr) {
      calloc.free(_pixels);
      _pixels = nullptr;
    }
    _width = width;
    _height = height;
  }

  bool get supportsSharedTexture => Platform.isMacOS;

  @override
  bool get hasActiveSharedTexture => _textureId != null;
  @override
  int? get sharedTextureId => _textureId;
  @override
  int get sharedTextureWidth => hasActiveSharedTexture ? _width : 0;
  @override
  int get sharedTextureHeight => hasActiveSharedTexture ? _height : 0;

  @override
  Future<int?> enableSharedTexture({int? outputWidth, int? outputHeight}) {
    if (!supportsSharedTexture || _session == nullptr || !_state.isRunning) {
      return Future.value(null);
    }
    final epoch = _textureEpoch;
    bool current() => epoch == _textureEpoch && _state.isRunning && !_ended;
    return SharedTextureSessionCoordinator.runWithOwnership<int?>(
      this,
      _releaseSharedTexture,
      () async {
        if (!current()) return null;
        if (_textureId != null) return _textureId;
        final width = _width;
        final height = _height;
        try {
          final texture = await SharedTextureHost.create(width, height);
          if (current() &&
              width == _width &&
              height == _height &&
              texture != null) {
            final id = texture['textureId'];
            final handle = texture['handle'];
            if (id is int &&
                id >= 0 &&
                texture['kind'] == 2 &&
                handle is int &&
                handle != 0 &&
                _api!.attachSurface(
                      _session,
                      Pointer.fromAddress(handle),
                      width,
                      height,
                    ) ==
                    0) {
              _textureId = id;
              _framePending = _hasFrame;
              return id;
            }
          }
        } catch (error) {
          Log.warn('[Ethornell] 无法创建共享纹理: $error');
        }
        await _releaseSharedTexture();
        return null;
      },
    );
  }

  void _detachSharedTexture() {
    if (_textureId == null) return;
    _api!.detachSurface(_session);
    _textureId = null;
    _framePending = _hasFrame;
  }

  Future<void> _releaseSharedTexture() async {
    _detachSharedTexture();
    try {
      await SharedTextureHost.release();
    } catch (error) {
      Log.warn('[Ethornell] 无法释放共享纹理: $error');
    }
  }

  void _fallbackToReadback() {
    _textureEpoch++;
    _detachSharedTexture();
    unawaited(SharedTextureSessionCoordinator.release(this));
  }

  @override
  bool isExitRequested() => _ended;

  @override
  bool advanceWithoutRender(int deltaMs) {
    if (_session == nullptr || _paused || _ended) return false;
    final api = _api!;
    final result = api.tick(_session, deltaMs.clamp(0, 1000));
    if (result < 0) throw StateError(api.errorMessage());
    if (result == 2) {
      _ended = true;
      return false;
    }
    if (result == 1) {
      _syncStageSize();
      _hasFrame = _framePending = true;
    }
    return true;
  }

  @override
  int advanceAndPresent(int deltaMs) {
    if (!advanceWithoutRender(deltaMs) ||
        !_framePending ||
        !hasActiveSharedTexture) {
      return 0;
    }
    final api = _api!;
    if (api.present(_session) != 0) {
      Log.warn('[Ethornell] 无法呈现共享纹理: ${api.errorMessage()}');
      _fallbackToReadback();
      return 0;
    }
    _framePending = false;
    final epoch = _textureEpoch;
    unawaited(
      SharedTextureHost.frameAvailable().catchError((Object error) {
        if (epoch != _textureEpoch || !hasActiveSharedTexture) return;
        Log.warn('[Ethornell] 无法通知共享纹理新帧: $error');
        _framePending = true;
        _fallbackToReadback();
      }),
    );
    return 1;
  }

  @override
  Uint8List? advanceAndRender(int deltaMs) {
    if (!advanceWithoutRender(deltaMs) || !_framePending) return null;
    final length = _width * _height * 4;
    if (_pixels == nullptr) _pixels = calloc<Uint8>(length);
    final api = _api!;
    if (api.readRgba(_session, _pixels, length) != 0) {
      throw StateError(api.errorMessage());
    }
    _framePending = false;
    return Uint8List.fromList(_pixels.asTypedList(length));
  }

  void _send(int kind, {int code = 0, double value = 0}) {
    if (_session == nullptr || _paused) return;
    _api!.input(_session, kind, _x.toDouble(), _y.toDouble(), code, value);
  }

  @override
  void configureInputGate(InputGatePolicy gate) {
    cancelPointerButtons();
    _gate = gate;
  }

  void cancelPointerButtons() => _send(7);

  void leaveStage() {
    if (_x == -1 && _y == -1) return;
    _x = _y = -1;
    if (_gate.mouseMove) _send(1);
  }

  @override
  void feedMouse(int x, int y) {
    if (!_gate.mouseMove) return;
    _x = x;
    _y = y;
    _send(1);
  }

  @override
  void feedMouseButton(int button, bool pressed) {
    if (_gate.mouseButtons && (button >= 1 && button <= 3)) {
      _send(pressed ? 2 : 3, code: button);
    }
  }

  @override
  void feedClick() {
    feedMouseButton(1, true);
    feedMouseButton(1, false);
  }

  @override
  void feedKey(int keyCode, bool pressed) {
    final code = _gate.filterKey(keyCode);
    if (code != null) feedForwardedKey(code, pressed);
  }

  @override
  void feedForwardedKey(int keyCode, bool pressed) =>
      _send(pressed ? 4 : 5, code: keyCode);

  @override
  void feedWheel(double deltaX, double deltaY) {
    if (_gate.wheelToKeys && deltaY != 0) _send(6, value: deltaY);
  }

  void _closeSession() {
    _fallbackToReadback();
    if (_session != nullptr) {
      _api!.close(_session);
      _session = nullptr;
    }
    if (_pixels != nullptr) {
      calloc.free(_pixels);
      _pixels = nullptr;
    }
    _width = _height = 0;
    _x = _y = -1;
    _hasFrame = _framePending = _ended = false;
  }

  @override
  void shutdown() {
    _closeSession();
    _api = null;
  }
}

final class _EthornellApi {
  _EthornellApi(this._library);

  final DynamicLibrary _library;

  late final open = _library
      .lookupFunction<
        Pointer<Void> Function(Pointer<Utf8>, Pointer<Utf8>),
        Pointer<Void> Function(Pointer<Utf8>, Pointer<Utf8>)
      >('aeth_open');
  late final close = _library
      .lookupFunction<
        Void Function(Pointer<Void>),
        void Function(Pointer<Void>)
      >('aeth_close');
  late final width = _library
      .lookupFunction<
        Uint32 Function(Pointer<Void>),
        int Function(Pointer<Void>)
      >('aeth_width');
  late final height = _library
      .lookupFunction<
        Uint32 Function(Pointer<Void>),
        int Function(Pointer<Void>)
      >('aeth_height');
  late final tick = _library
      .lookupFunction<
        Int32 Function(Pointer<Void>, Uint32),
        int Function(Pointer<Void>, int)
      >('aeth_tick');
  late final readRgba = _library
      .lookupFunction<
        Int32 Function(Pointer<Void>, Pointer<Uint8>, Size),
        int Function(Pointer<Void>, Pointer<Uint8>, int)
      >('aeth_read_rgba');
  late final setPaused = _library
      .lookupFunction<
        Void Function(Pointer<Void>, Bool),
        void Function(Pointer<Void>, bool)
      >('aeth_set_paused');
  late final input = _library
      .lookupFunction<
        Void Function(Pointer<Void>, Uint32, Float, Float, Int32, Float),
        void Function(Pointer<Void>, int, double, double, int, double)
      >('aeth_input');
  late final attachSurface = _library
      .lookupFunction<
        Int32 Function(Pointer<Void>, Pointer<Void>, Uint32, Uint32),
        int Function(Pointer<Void>, Pointer<Void>, int, int)
      >('aeth_attach_iosurface');
  late final detachSurface = _library
      .lookupFunction<
        Void Function(Pointer<Void>),
        void Function(Pointer<Void>)
      >('aeth_detach_iosurface');
  late final present = _library
      .lookupFunction<
        Int32 Function(Pointer<Void>),
        int Function(Pointer<Void>)
      >('aeth_present');
  late final _lastError = _library
      .lookupFunction<Pointer<Utf8> Function(), Pointer<Utf8> Function()>(
        'aeth_last_error',
      );

  String errorMessage() {
    final error = _lastError();
    return error == nullptr ? 'Ethornell 播放失败' : error.toDartString();
  }
}
