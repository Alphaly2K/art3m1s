import 'dart:async';
import 'dart:ffi';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/services.dart';
import 'package:flutter/foundation.dart';

import '../../../models/game_engine.dart';
import '../../../models/input_gate.dart';
import '../../../services/logger.dart';
import '../../../services/text_translation_service.dart';
import '../../engine_runtime.dart';
import '../../shared/shared_texture_session.dart';
import '../../shared/native_library.dart';
import '../../shared/native_text_translation.dart';
import 'core_siglus_api.dart';

/// Siglus VM with the common art3m1s-render GPU backend. The VM is confined
/// to the same Dart isolate/native thread from creation through destruction.
class SiglusEngineRuntime extends UnsupportedEngineRuntime
    implements EngineTextInput {
  SiglusEngineRuntime({this.onDialogRequested}) : super(GameEngineKind.siglus);

  final void Function(EngineDialogRequest request)? onDialogRequested;
  CoreSiglusUi? _ui;
  NativeTextTranslation? _translationApi;
  TextTranslationService? _translation;
  bool _translationOnline = false;
  CoreSiglusFrames? _frames;
  CoreSiglusOutputClock? _outputClock;
  int? _pendingDialog;

  late final EngineMediaHost _media = _SiglusMediaHost(
    onVolume: (value) {
      if (_runtime != 0) _output?.volume(_runtime, value);
    },
    onSuspended: (value) {
      if (_runtime != 0) _output?.suspend(_runtime, value);
    },
  );

  @override
  EngineMediaHost get media => _media;

  static const MethodChannel _textureChannel = MethodChannel(
    'moe.alphaly.art3m1s/shared_texture',
  );
  CoreSiglusApiV1? _api;
  CoreSiglusOutputV1? _output;
  CoreSiglusDiagnosticsV1? _diagnostics;
  bool _debugEnabled = false;
  int _runtime = 0;
  int _width = 0;
  int _height = 0;
  int _pointerX = 0;
  int _pointerY = 0;
  final Set<int> _buttons = {};
  final Set<int> _keys = {};
  int? _touchId;
  String? _projectPath;
  String? _saveDirectory;
  InputGatePolicy _inputGate = InputGatePolicy.full;
  bool _exitRequested = false;
  int _epoch = 0;
  EngineSessionState _state = EngineSessionState.active;
  Future<void> _transition = Future<void>.value();
  int? _textureId;
  int? _textureKind;
  int _textureWidth = 0;
  int _textureHeight = 0;
  bool _textureAttached = false;
  bool _handlerAttached = false;

  @override
  bool get isInitialized => _api != null;
  @override
  int get stageWidth => _width;
  @override
  int get stageHeight => _height;
  @override
  Set<EngineSessionState> get supportedSessionStates => const {
    EngineSessionState.active,
    EngineSessionState.frozen,
    EngineSessionState.suspended,
  };
  @override
  EngineSessionState get sessionState => _state;

  @override
  Future<EngineSessionState> setSessionState(EngineSessionState state) {
    final target = supportedSessionStates.contains(state)
        ? state
        : EngineSessionState.suspended;
    final pending = _transition.then((_) async {
      if (_state == target) return;
      if (target != EngineSessionState.active) _releaseInputs();
      _state = target;
      await media.setSuspended(target != EngineSessionState.active);
      if (target.releasesPresentation) {
        await SharedTextureSessionCoordinator.release(this);
      }
    });
    _transition = pending.catchError((Object _) {});
    return pending.then((_) => target);
  }

  @override
  Future<void> initialize() async {
    final epoch = ++_epoch;
    try {
      final library = openEngineCoreLibrary();
      final host = CoreSiglusHostV1.tryLoad(library);
      _ui = host?.ui;
      _translationApi = NativeTextTranslation.load(
        library,
        'art3m1s_siglus_get_translation_api_v1',
      );
      _frames = host?.frames;
      _outputClock = host?.outputClock;
      _api = host?.runtime ?? CoreSiglusApiV1.tryLoad(library);
      if (_api == null) {
        throw StateError(
          'art3m1s-core 未导出兼容的 Siglus API，请使用 --features siglus-engine 构建',
        );
      }
      _output = host?.output ?? CoreSiglusOutputV1.tryLoad(library);
      if (_output == null) {
        throw StateError('Siglus 原生音频输出接口不可用；请重新构建 core');
      }
      if (Platform.isAndroid) {
        final context = await const MethodChannel(
          'moe.alphaly.art3m1s/native_ptrs',
        ).invokeMapMethod<String, dynamic>('getAndroidContextPtrs');
        if (_epoch != epoch) return;
        final vm = (context?['vmPtr'] as num?)?.toInt() ?? 0;
        final activity = (context?['contextPtr'] as num?)?.toInt() ?? 0;
        if (_output!.initializeAndroid(vm, activity) != CoreSiglusApiV1.ok) {
          throw StateError('Siglus Android 音频上下文初始化失败');
        }
      }
      _diagnostics =
          host?.diagnostics ?? CoreSiglusDiagnosticsV1.tryLoad(library);
      if (_diagnostics == null) {
        Log.warn('[SiglusEngineRuntime] Siglus 诊断接口不可用');
      }
      final version = _api!.supportsSaveDirectory ? 2 : 1;
      Log.info('[SiglusEngineRuntime] 使用 Siglus ABI v$version');
    } catch (error) {
      if (_epoch != epoch) return;
      _api = null;
      _output = null;
      _diagnostics = null;
      Log.error('[SiglusEngineRuntime] 初始化失败: $error');
    }
  }

  @override
  Future<Uint8List?> prepareProject({
    required String projectPath,
    required bool isArchive,
    required bool environmentPatchEnabled,
    required String platform,
  }) async {
    if (isArchive) throw UnsupportedError('Siglus 不支持 PFS 归档');
    final api = _api;
    if (api == null) return null;
    if (!api.probeProject(projectPath)) {
      throw StateError('目录中没有可识别的 Scene.pck / Gameexe.dat 或 Gameexe.ini');
    }
    _projectPath = projectPath;
    return Uint8List(0);
  }

  @override
  void configureTranslation(TextTranslationService? service) {
    if (identical(service, _translation)) return;
    final previous = _translation;
    _translation = service;
    if (previous != null) unawaited(previous.dispose());
    _syncTranslation();
  }

  void _syncTranslation() {
    _translationOnline = false;
    final session = _runtime;
    if (session == 0) return;
    final api = _translationApi;
    final service = _translation;
    if (service == null || !service.hostTranslationEnabled) {
      api?.configure(session, const {}, online: false);
      return;
    }
    final online = service.hostOnlineEnabled;
    if (api?.configure(session, service.hostReplacementTable, online: online) !=
        true) {
      Log.warn('[SiglusEngineRuntime] 宿主翻译接口不可用或配置失败');
      return;
    }
    _translationOnline = online;
  }

  void _pollTranslations() {
    final api = _translationApi;
    final service = _translation;
    final session = _runtime;
    if (_exitRequested ||
        !_translationOnline ||
        api == null ||
        service == null ||
        session == 0) {
      return;
    }
    final epoch = _epoch;
    api.drain(session, (id, source) {
      service.enqueue(
        source,
        onComplete: (text) {
          if (_runtime == session &&
              _epoch == epoch &&
              identical(_translation, service)) {
            api.complete(session, id, text);
          }
        },
      );
    });
  }

  @override
  void setSaveDir(String dir) => _saveDirectory = dir;

  @override
  void createRuntime(int stageWidth, int stageHeight, {int backend = 0}) {
    final api = _api;
    final path = _projectPath;
    if (api == null || path == null || _runtime != 0) return;
    try {
      final frames = _frames;
      if (frames == null) {
        _runtime = api.createRuntime(
          path,
          backend: backend,
          saveDir: _saveDirectory,
        );
      } else {
        _runtime = frames.createRuntime(path, _saveDirectory, api);
        final status = frames.configurePresenter(_runtime, backend);
        if (status != CoreSiglusApiV1.ok) {
          throw StateError('Siglus 渲染器初始化失败 ($status): ${api.lastError}');
        }
      }
      final ui = _ui;
      if (ui != null &&
          onDialogRequested != null &&
          ui.enableDialogs(_runtime) != CoreSiglusApiV1.ok) {
        throw StateError('Siglus 对话框初始化失败');
      }
      _drainNativeLogs();
      _width = api.stageWidth(_runtime);
      _height = api.stageHeight(_runtime);
      _applyDebug();
      _syncTranslation();
      final audioStatus =
          _outputClock?.start(_runtime) ?? _output!.start(_runtime);
      if (audioStatus != CoreSiglusApiV1.ok) {
        throw StateError('Siglus 音频输出失败: ${api.lastError}');
      }
      _output!.suspend(_runtime, _state != EngineSessionState.active);
      _exitRequested = false;
      Log.info('[SiglusEngineRuntime] 舞台 ${_width}x$_height');
    } catch (error) {
      _drainNativeLogs();
      if (_runtime != 0) api.destroyRuntime(_runtime);
      _runtime = 0;
      Log.error('[SiglusEngineRuntime] 创建失败: $error');
    }
  }

  @override
  bool loadProjectBytes(Uint8List iniContent, {String platform = 'WINDOWS'}) =>
      _runtime != 0;

  @override
  void configureInputGate(InputGatePolicy gate) => _inputGate = gate;

  void _input(int kind, int code, int x, int y, int value) {
    final api = _api;
    if (api == null || _runtime == 0 || _state != EngineSessionState.active) {
      return;
    }
    final status = api.input(_runtime, kind, code, x, y, value);
    if (status != CoreSiglusApiV1.ok) {
      Log.warn('[SiglusEngineRuntime] 输入被拒绝 ($status)');
    }
  }

  @override
  void feedMouse(int x, int y) {
    if (!_inputGate.mouseMove) return;
    _pointerX = x;
    _pointerY = y;
    _input(CoreSiglusApiV1.inputMove, 0, x, y, 0);
  }

  @override
  void feedClick() {
    if (!_inputGate.mouseButtons) return;
    feedMouseButton(1, true);
    feedMouseButton(1, false);
  }

  @override
  void feedMouseButton(int button, bool pressed) {
    if (!_inputGate.mouseButtons || _state != EngineSessionState.active) return;
    if (pressed) {
      _buttons.add(button);
    } else {
      _buttons.remove(button);
    }
    _input(
      CoreSiglusApiV1.inputButton,
      button,
      _pointerX,
      _pointerY,
      pressed ? 1 : 0,
    );
  }

  @override
  void feedTouch(int id, int phase, int x, int y) {
    if (!_inputGate.touch || _state != EngineSessionState.active) return;
    if (phase == 0 && _touchId == null) _touchId = id;
    if (_touchId != id) return;
    if (phase >= 2) _touchId = null;
    _pointerX = x;
    _pointerY = y;
    _input(CoreSiglusApiV1.inputTouch, phase, x, y, 0);
  }

  @override
  void feedKey(int keyCode, bool pressed) {
    final code = _inputGate.filterKey(keyCode);
    if (code != null) {
      _trackKey(code, pressed);
      _input(CoreSiglusApiV1.inputKey, code, 0, 0, pressed ? 1 : 0);
    }
  }

  @override
  bool feedText(String text) {
    if (!_inputGate.keyboard ||
        _state != EngineSessionState.active ||
        _runtime == 0 ||
        _pendingDialog != null ||
        text.runes.any((c) => c < 32 || c == 127)) {
      return false;
    }
    return _ui?.sendText(_runtime, text) ?? false;
  }

  @override
  void feedForwardedKey(int keyCode, bool pressed) {
    final code = _inputGate.filterForwardedKey(keyCode);
    if (code == null) return;
    if (pressed && (code == 136 || code == 137)) {
      feedWheel(0, code == 136 ? 1 : -1);
    } else {
      _trackKey(code, pressed);
      _input(CoreSiglusApiV1.inputKey, code, 0, 0, pressed ? 1 : 0);
    }
  }

  @override
  void feedWheel(double deltaX, double deltaY) {
    if (!deltaY.isFinite) return;
    final delta = deltaY.round();
    if (delta != 0) _input(CoreSiglusApiV1.inputWheel, 0, 0, 0, delta);
  }

  void _trackKey(int code, bool pressed) {
    if (_state != EngineSessionState.active) return;
    if (pressed) {
      _keys.add(code);
    } else {
      _keys.remove(code);
    }
  }

  void _releaseInputs() {
    for (final button in _buttons) {
      _input(CoreSiglusApiV1.inputButton, button, _pointerX, _pointerY, 0);
    }
    for (final key in _keys) {
      _input(CoreSiglusApiV1.inputKey, key, 0, 0, 0);
    }
    if (_touchId != null) {
      _input(CoreSiglusApiV1.inputTouch, 3, _pointerX, _pointerY, 0);
    }
    _buttons.clear();
    _keys.clear();
    _touchId = null;
  }

  bool _tick(int deltaMs, int mode) {
    final api = _api;
    if (api == null || _runtime == 0 || _state != EngineSessionState.active) {
      return false;
    }
    final status = api.tick(_runtime, deltaMs, mode);
    _drainNativeLogs();
    if (status != CoreSiglusApiV1.ok) {
      _exitRequested = true;
      Log.error('[SiglusEngineRuntime] 帧处理失败 ($status): ${api.lastError}');
      return false;
    }
    _exitRequested = api.isExitRequested(_runtime);
    if (!_pumpAudio(deltaMs)) return false;
    _pollDialog();
    _pollTranslations();
    return true;
  }

  bool _pumpAudio(int deltaMs) {
    final clock = _outputClock;
    if (clock == null || _exitRequested) return true;
    final status = clock.pump(_runtime, deltaMs.clamp(0, 100) * 48);
    if (status == CoreSiglusApiV1.ok) return true;
    _exitRequested = true;
    Log.error('[SiglusEngineRuntime] 音频输出失败 ($status): ${_api?.lastError}');
    return false;
  }

  void _pollDialog() {
    final ui = _ui;
    final notify = onDialogRequested;
    if (ui == null || notify == null || _pendingDialog != null) return;
    final session = _runtime;
    final payload = ui.readDialog(session);
    if (payload == null) return;
    final id = payload['id'] as int;
    _pendingDialog = id;
    notify(
      EngineDialogRequest(
        title: payload['title'] as String,
        message: payload['message'] as String,
        hasCancel: false,
        hasTextField: false,
        textFieldSize: null,
        initialText: '',
        choices: [
          for (final button in payload['buttons'] as List<dynamic>)
            (label: button['label'] as String, value: button['value'] as int),
        ],
        onResult: (result) {
          final value = result?.choice;
          if (value == null || _runtime != session || _pendingDialog != id) {
            return;
          }
          final status = ui.submitDialog(session, id, value);
          _pendingDialog = null;
          if (status != CoreSiglusApiV1.ok) {
            Log.warn('[SiglusEngineRuntime] 对话框回复被拒绝 ($status)');
          }
        },
      ),
    );
  }

  @override
  bool advanceWithoutRender(int deltaMs) =>
      _tick(deltaMs, CoreSiglusApiV1.tickAdvance);

  @override
  Uint8List? advanceAndRender(int deltaMs) {
    final api = _api;
    if (api == null || _runtime == 0 || _state != EngineSessionState.active) {
      return null;
    }
    try {
      final size = _width * _height * 4;
      final frames = _frames;
      if (frames != null) {
        if (!_tick(deltaMs, CoreSiglusApiV1.tickAdvance) || _exitRequested) {
          return null;
        }
        return frames.readbackLatest(_runtime, size, api);
      }
      final frame = api.render(_runtime, deltaMs, size);
      _drainNativeLogs();
      _exitRequested = api.isExitRequested(_runtime);
      if (!_pumpAudio(deltaMs)) return null;
      _pollDialog();
      _pollTranslations();
      return frame;
    } catch (error) {
      _drainNativeLogs();
      _exitRequested = true;
      Log.error('[SiglusEngineRuntime] 渲染失败: $error');
      return null;
    }
  }

  @override
  bool isExitRequested() =>
      _exitRequested ||
      (_runtime != 0 && _api?.isExitRequested(_runtime) == true);

  @override
  bool get hasActiveSharedTexture => _textureId != null && _textureAttached;
  @override
  int? get sharedTextureId => _textureId;
  @override
  int get sharedTextureWidth => _textureWidth;
  @override
  int get sharedTextureHeight => _textureHeight;

  @override
  Future<int?> enableSharedTexture({
    int? outputWidth,
    int? outputHeight,
  }) async {
    if (_api == null || _runtime == 0) return null;
    final epoch = _epoch;
    final width = math.max(outputWidth ?? _width, _width);
    final height = math.max(outputHeight ?? _height, _height);
    if (_textureAttached &&
        _textureId != null &&
        _textureWidth == width &&
        _textureHeight == height) {
      return _textureId;
    }
    try {
      final id = await SharedTextureSessionCoordinator.runWithOwnership<int?>(
        this,
        _releaseTexture,
        () async {
          if (_epoch != epoch || _state != EngineSessionState.active) {
            return null;
          }
          if (!_handlerAttached) {
            _textureChannel.setMethodCallHandler(_handleTextureCall);
            _handlerAttached = true;
          }
          _detachTexture();
          final descriptor = await _textureChannel
              .invokeMapMethod<String, dynamic>('create', {
                'width': width,
                'height': height,
              });
          if (_epoch != epoch ||
              _state != EngineSessionState.active ||
              _runtime == 0) {
            await _textureChannel.invokeMethod<void>('release');
            return null;
          }
          if (descriptor == null ||
              !_attachTexture(descriptor, width, height)) {
            Log.warn('[SiglusEngineRuntime] 共享纹理不可用，退回 RGBA');
            return null;
          }
          return _textureId;
        },
      );
      if (id == null) await SharedTextureSessionCoordinator.release(this);
      return id;
    } catch (error) {
      Log.warn('[SiglusEngineRuntime] 共享纹理失败: $error');
      await SharedTextureSessionCoordinator.release(this);
      return null;
    }
  }

  bool _attachTexture(Map<dynamic, dynamic> descriptor, int width, int height) {
    final api = _api;
    final id = (descriptor['textureId'] as num?)?.toInt();
    if (api == null || _runtime == 0 || id == null) return false;
    for (final (kind, handle) in [
      (
        (descriptor['kind'] as num?)?.toInt(),
        (descriptor['handle'] as num?)?.toInt(),
      ),
      (
        (descriptor['fallbackKind'] as num?)?.toInt(),
        (descriptor['fallbackHandle'] as num?)?.toInt(),
      ),
    ]) {
      if (kind == null || handle == null || handle == 0) continue;
      final status = api.setExternalSurface(
        _runtime,
        kind,
        Pointer<Void>.fromAddress(handle),
        width,
        height,
      );
      if (status != CoreSiglusApiV1.ok) continue;
      _textureId = id;
      _textureKind = kind;
      _textureAttached = true;
      _textureWidth = width;
      _textureHeight = height;
      return true;
    }
    return false;
  }

  Future<void> _handleTextureCall(MethodCall call) async {
    switch (call.method) {
      case 'surfaceCleanup':
        _detachTexture();
      case 'surfaceAvailable':
        if (call.arguments case final Map descriptor) {
          if (!_attachTexture(descriptor, _textureWidth, _textureHeight)) {
            Log.warn('[SiglusEngineRuntime] 无法重新绑定共享纹理');
          }
        }
    }
  }

  void _detachTexture() {
    if (_textureAttached && _api != null && _runtime != 0) {
      _api!.setExternalSurface(_runtime, 0, nullptr, 0, 0);
    }
    _textureAttached = false;
  }

  Future<void> _releaseTexture() async {
    _detachTexture();
    if (_textureId != null) {
      try {
        await _textureChannel.invokeMethod<void>('release');
      } catch (error) {
        Log.warn('[SiglusEngineRuntime] 共享纹理释放失败: $error');
      }
    }
    if (_handlerAttached) {
      _textureChannel.setMethodCallHandler(null);
      _handlerAttached = false;
    }
    _textureId = null;
    _textureKind = null;
    _textureWidth = 0;
    _textureHeight = 0;
  }

  @override
  int advanceAndPresent(int deltaMs) {
    if (!_textureAttached) return -1;
    final frames = _frames;
    final mode = frames == null
        ? CoreSiglusApiV1.tickPresent
        : CoreSiglusApiV1.tickAdvance;
    if (!_tick(deltaMs, mode)) {
      _detachTexture();
      return -1;
    }
    if (frames != null) {
      final status = frames.presentLatest(_runtime);
      if (status == CoreSiglusFrames.noFrame) return 0;
      if (status != CoreSiglusApiV1.ok) {
        Log.error('[SiglusEngineRuntime] 呈现失败 ($status): ${_api?.lastError}');
        _detachTexture();
        return -1;
      }
    }
    if (_textureKind == 2 || _textureKind == 3) {
      unawaited(
        _textureChannel
            .invokeMethod<void>('frameAvailable')
            .catchError(
              (Object error) => Log.warn('[SiglusEngineRuntime] 帧通知失败: $error'),
            ),
      );
    }
    return 1;
  }

  @override
  void shutdown() {
    _epoch++;
    _releaseInputs();
    if (_runtime != 0) _output?.stop(_runtime);
    _detachTexture();
    if (_textureId != null) {
      unawaited(_textureChannel.invokeMethod<void>('release'));
    }
    if (_handlerAttached) _textureChannel.setMethodCallHandler(null);
    _handlerAttached = false;
    unawaited(SharedTextureSessionCoordinator.abandon(this));
    if (_runtime != 0) {
      _drainNativeLogs();
      _api?.destroyRuntime(_runtime);
      _drainNativeLogs();
    }
    _runtime = 0;
    _api = null;
    _ui = null;
    _translationApi = null;
    _translationOnline = false;
    configureTranslation(null);
    _frames = null;
    _outputClock = null;
    _pendingDialog = null;
    _output = null;
    _diagnostics = null;
    _textureId = null;
    _textureKind = null;
    _textureWidth = 0;
    _textureHeight = 0;
    _width = 0;
    _height = 0;
    _exitRequested = false;
  }

  @override
  void setDebug(bool enabled) {
    _debugEnabled = enabled;
    _applyDebug();
  }

  void _applyDebug() {
    if (_runtime == 0 || _diagnostics == null) return;
    final status = _diagnostics!.setDebug(_runtime, _debugEnabled);
    if (status != CoreSiglusApiV1.ok) {
      Log.warn('[SiglusEngineRuntime] 调试日志设置失败: $status');
    }
  }

  void _drainNativeLogs() {
    final diagnostics = _diagnostics;
    if (diagnostics == null) return;
    for (var batch = 0; batch < 8; batch++) {
      final records = diagnostics.pollLogs();
      if (records.isEmpty) break;
      for (final record in records) {
        final message = '[Siglus] ${record.message}';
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
}

class _SiglusMediaHost implements EngineMediaHost {
  _SiglusMediaHost({required this.onVolume, required this.onSuspended});
  final void Function(double) onVolume;
  final void Function(bool) onSuspended;
  final ValueNotifier<EngineVideoPlayback?> _videoPlayback = ValueNotifier(
    null,
  );
  final ValueNotifier<bool> _fullscreenVideoBlocking = ValueNotifier(false);
  @override
  ValueListenable<EngineVideoPlayback?> get videoPlayback => _videoPlayback;
  @override
  ValueListenable<bool> get fullscreenVideoBlocking => _fullscreenVideoBlocking;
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
