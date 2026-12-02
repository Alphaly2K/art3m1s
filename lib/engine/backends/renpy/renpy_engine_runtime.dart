import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' show AppExitResponse;

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart' show WidgetsBinding;
import 'package:shared_preferences/shared_preferences.dart';

import '../../../models/game_engine.dart';
import '../../../models/input_gate.dart';
import '../../../services/logger.dart';
import '../../../services/text_translation_service.dart';
import '../../engine_runtime.dart';
import 'renpy_frame_stream.dart';
import 'renpy_launcher.dart';

final class RenpyEngineRuntime extends UnsupportedEngineRuntime
    implements EngineTextInput {
  RenpyEngineRuntime({this.isFramePresented}) : super(GameEngineKind.renpy);

  final bool Function()? isFramePresented;

  static const sdkPreferenceKey = 'renpy_sdk_path';
  static const _bridgeAsset = 'assets/renpy/art3m1s_bridge.py';
  // Starting or resuming one child must wait for the outgoing child to pause.
  static final _playbackBarriers = <Future<void>>{};
  static final _appExit = _RenpyAppExit();
  static const _startupTimeout = Duration(seconds: 45);
  final _stopping = Completer<void>();
  final Stopwatch _clock = Stopwatch();
  final _exit = Completer<void>();
  Process? _process;
  Future<void>? _processCleanup;
  Directory? _temporary;
  Future<void>? _temporaryCleanup;
  String? _project;
  RenpyFrame? _latestFrame;
  Completer<void>? _startup;
  Timer? _firstFrameTimer;
  bool _initialized = false;
  bool _closed = false;
  Future<bool>? _loading;
  Future<void>? _closing;
  Future<void>? _launching;
  bool _framePending = false;
  bool _hostSuspended = false;
  bool _sentSuspended = false;
  bool _resumeQueued = false;
  Completer<void>? _pauseApplied;
  Completer<void>? _activation;
  Timer? _pauseTimeout;
  Timer? _resumeTimeout;
  EngineSessionState _sessionState = EngineSessionState.active;
  int _nextFrameAtMs = 0;
  int _width = 0;
  int _height = 0;
  double _x = 0;
  double _y = 0;
  bool _hasPointerPosition = false;
  int? _activeTouch;
  bool _primaryMouseDown = false;
  InputGatePolicy _inputGate = InputGatePolicy.full;
  TextTranslationService? _translation;
  final _pendingTranslations = <int>{};

  @override
  bool get isInitialized => _initialized;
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
  EngineSessionState get sessionState => _sessionState;

  @override
  Future<EngineSessionState> setSessionState(EngineSessionState state) async {
    _sessionState = state == EngineSessionState.hibernated
        ? EngineSessionState.suspended
        : state;
    _syncSuspension();
    return _sessionState;
  }

  /// Waits for this child's pause to reach Ren’Py or for the child to exit.
  Future<void> waitForPlaybackToStop() async {
    await _launching;
    if (_process == null || _exit.isCompleted) return;
    if (_pauseApplied case final pending?) {
      await pending.future;
    } else if (!_sentSuspended || _closed) {
      await close();
    }
  }

  void setHostSuspended(bool suspended) {
    _hostSuspended = suspended;
    _syncSuspension();
  }

  bool get _suspended => _hostSuspended || !_sessionState.isRunning;

  void _syncSuspension() {
    if (!_suspended) {
      _activation?.complete();
      _activation = null;
      if (_sentSuspended && !_resumeQueued && !_closed && !_exit.isCompleted) {
        _resumeQueued = true;
        unawaited(_resumeAfterPauses());
      }
      return;
    }
    _activeTouch = null;
    _primaryMouseDown = false;
    if (_process == null || _sentSuspended) return;
    if (!_send({'type': 'suspend', 'suspended': true})) return;
    _sentSuspended = true;
    _pendingTranslations.clear();
    _latestFrame = null;
    _completeResume();
    _cancelFirstFrameTimeout();
    final applied = _pauseApplied = Completer<void>();
    _playbackBarriers.add(applied.future);
    _pauseTimeout = Timer(
      _width == 0 ? _startupTimeout : const Duration(seconds: 10),
      () {
        Log.warn('[Ren’Py] 等待暂停确认超时');
        unawaited(close());
      },
    );
  }

  void _completePause() {
    _pauseTimeout?.cancel();
    _pauseTimeout = null;
    final applied = _pauseApplied;
    if (applied == null) return;
    _pauseApplied = null;
    _playbackBarriers.remove(applied.future);
    applied.complete();
  }

  void _completeResume() {
    _resumeTimeout?.cancel();
    _resumeTimeout = null;
  }

  void _onResumed() {
    _completeResume();
    if (!_playbackReady) return;
    // The bridge may have discarded a move that was still queued at pause.
    if (_hasPointerPosition && _inputGate.mouseMove) _sendPointerPosition();
    _startFirstFrameTimeout();
    _nextFrameAtMs = 0;
    _requestFrame();
  }

  Future<void> _resumeAfterPauses() async {
    // Widget updates can mark the incoming session active in the same turn
    // in which they tell the outgoing session to pause.
    try {
      await Future<void>.value();
      while (_playbackBarriers.isNotEmpty && !_suspended && !_closed) {
        await Future.wait(_playbackBarriers.toList());
      }
      if (!_suspended && _send({'type': 'suspend', 'suspended': false})) {
        _sentSuspended = false;
        _resumeTimeout = Timer(
          _width == 0 ? _startupTimeout : const Duration(seconds: 10),
          () {
            Log.warn('[Ren’Py] 等待恢复确认超时');
            unawaited(close());
          },
        );
      }
    } finally {
      _resumeQueued = false;
    }
  }

  @override
  Future<void> initialize() async {
    if (_closed || !_appExit.track(this)) return;
    _initialized = true;
  }

  @override
  Future<Uint8List?> prepareProject({
    required String projectPath,
    required bool isArchive,
    required bool environmentPatchEnabled,
    required String platform,
  }) async {
    if (isArchive) throw ArgumentError('请选择 Ren’Py 游戏目录');
    _project = projectPath;
    return Uint8List(0);
  }

  @override
  Future<bool> loadProjectBytes(
    Uint8List iniContent, {
    String platform = 'WINDOWS',
  }) {
    final project = _project;
    if (project == null || _closed || !_appExit.track(this)) {
      return Future.value(false);
    }
    return _loading ??= _loadProject(project);
  }

  Future<bool> _loadProject(String project) async {
    final preferences = await SharedPreferences.getInstance();
    if (_closed) return false;
    final temp = await Directory.systemTemp.createTemp('art3m1s-renpy-');
    _temporary = temp;
    try {
      if (_closed) return false;
      final bridge = await rootBundle.loadString(_bridgeAsset);
      if (_closed) return false;
      final script = File.fromUri(temp.uri.resolve('bridge.py'));
      await script.writeAsString(bridge);
      if (_closed) return false;
      final startup = await _startWhenActive(
        project,
        sdkPath: preferences.getString(sdkPreferenceKey),
        scriptPath: script.path,
      );
      if (startup == null) return false;
      await startup.future;
      return _width != 0 && !_closed;
    } catch (_) {
      if (_process != null) await close();
      rethrow;
    } finally {
      if (_process == null) await _removeTemporary();
    }
  }

  Future<Completer<void>?> _startWhenActive(
    String project, {
    required String? sdkPath,
    required String scriptPath,
  }) async {
    // Closing can discard the lookup while the filesystem is still responding.
    final command = await Future.any([
      RenpyLauncher.embeddedCommand(project, sdkPath),
      _stopping.future.then((_) => null),
    ]);
    if (command == null) return null;
    while (!_closed) {
      if (_appExit.launchBlockedUntil case final decision?) {
        await Future.any([_stopping.future, decision]);
      } else if (_suspended) {
        await (_activation ??= Completer<void>()).future;
      } else if (_playbackBarriers.isNotEmpty) {
        await Future.any([
          _stopping.future,
          Future.wait(_playbackBarriers.toList()),
        ]);
      } else {
        break;
      }
    }
    if (_closed) return null;
    final launching = Completer<void>();
    _playbackBarriers.add(_launching = launching.future);
    try {
      final translateAtLaunch = _translationEnabled;
      final process = await Process.start(command.executable, [
        scriptPath,
        command.sdk,
        command.project,
        if (translateAtLaunch) '--translate',
      ], workingDirectory: command.sdk);
      if (_closed) {
        process.kill();
        await _waitForExit(process);
        return null;
      }
      _process = process;
      final startup = _startup = Completer<void>();
      startup.future.ignore();
      final frames = RenpyFrameStream(
        (frame) {
          _framePending = false;
          if (!_playbackReady) return;
          _latestFrame = frame;
          if (_startup != null) {
            _width = frame.width;
            _height = frame.height;
            _finishStartup();
          } else {
            _cancelFirstFrameTimeout();
          }
        },
        onPaused: _completePause,
        onResumed: _onResumed,
        onTranslation: _translate,
      );
      var bridgeFailed = false;
      void closeBrokenBridge(Object error) {
        if (_closed || _exit.isCompleted) return;
        bridgeFailed = true;
        _finishStartup(error);
        unawaited(close());
      }

      unawaited(
        process.stdin.done.then<void>(
          (_) => closeBrokenBridge(StateError('Ren’Py 控制连接已关闭')),
          onError: (Object error, StackTrace _) => closeBrokenBridge(error),
        ),
      );
      final stdout = process.stdout.listen(
        (chunk) {
          if (_closed || _exit.isCompleted) return;
          try {
            frames.add(chunk);
          } on FormatException catch (error) {
            closeBrokenBridge(error);
          }
        },
        onError: closeBrokenBridge,
        onDone: () => closeBrokenBridge(StateError('Ren’Py 画面连接已关闭')),
      );
      var stderrTail = '';
      final stderr = process.stderr
          .transform(const Utf8Decoder(allowMalformed: true))
          .listen((chunk) {
            stderrTail += chunk;
            if (stderrTail.length > 4096) {
              stderrTail = stderrTail.substring(stderrTail.length - 4096);
            }
          });
      _processCleanup = process.exitCode.then((code) async {
        if (code != 0 && (!_closed || bridgeFailed)) {
          Log.warn('[Ren’Py] $code: $stderrTail');
        }
        _fail(StateError('Ren’Py 进程退出（$code）'));
        _completePause();
        _completeResume();
        // A game helper can inherit the write ends after Ren’Py exits.
        await Future.wait([
          stdout.cancel(),
          stderr.cancel(),
          _removeTemporary(),
        ]);
      });
      _clock.start();
      if (translateAtLaunch != _translationEnabled) _sendTranslationMode();
      _requestFrame();
      _syncSuspension();
      if (!_sentSuspended) _startFirstFrameTimeout();
      return startup;
    } finally {
      _playbackBarriers.remove(launching.future);
      _launching = null;
      launching.complete();
    }
  }

  void _startFirstFrameTimeout() {
    _firstFrameTimer ??= Timer(_startupTimeout, () {
      if (_startup != null) {
        _finishStartup(StateError('等待 Ren’Py 画面超时'));
      } else {
        Log.warn('[Ren’Py] 等待恢复后画面超时');
        unawaited(close());
      }
    });
  }

  void _cancelFirstFrameTimeout() {
    _firstFrameTimer?.cancel();
    _firstFrameTimer = null;
  }

  void _finishStartup([Object? error]) {
    _cancelFirstFrameTimeout();
    final startup = _startup;
    if (startup == null) return;
    _startup = null;
    if (error != null) {
      startup.completeError(error);
    } else {
      startup.complete();
    }
  }

  void _fail(Object error) {
    _finishStartup(error);
    if (!_exit.isCompleted) _exit.complete();
  }

  Future<void> _removeTemporary() => _temporaryCleanup ??= _deleteBridge();

  Future<void> _deleteBridge() async {
    final temp = _temporary;
    if (temp == null) return;
    try {
      await temp.delete(recursive: true);
    } on FileSystemException catch (error) {
      Log.warn('[Ren’Py] $error');
    }
  }

  @override
  void shutdown() => unawaited(close());

  Future<void> close() => _closing ??= _shutdown();

  Future<void> _shutdown() async {
    try {
      await _stopProcess();
    } finally {
      _appExit.untrack(this);
    }
  }

  Future<void> _stopProcess() async {
    _send(const {'type': 'quit'});
    _closed = true;
    _completeResume();
    configureTranslation(null);
    _stopping.complete();
    _activation?.complete();
    _activation = null;
    _latestFrame = null;
    _finishStartup();
    final process = _process;
    if (process == null) {
      // A launch can still be allocating the bridge or returning a child.
      try {
        await _loading;
      } catch (_) {
        // The loader reports the error to its caller.
      }
      return;
    }
    // A child can keep playing until it processes quit. A suspended child
    // already has a pause barrier until it acknowledges or exits.
    final playbackEnded = _sentSuspended
        ? null
        : process.exitCode.then<void>((_) {});
    if (playbackEnded != null) _playbackBarriers.add(playbackEnded);
    try {
      await process.exitCode.timeout(const Duration(seconds: 2));
    } on TimeoutException {
      process.kill();
      await _waitForExit(process);
    } finally {
      _playbackBarriers.remove(playbackEnded);
      await _processCleanup;
    }
  }

  Future<void> _waitForExit(Process process) async {
    try {
      await process.exitCode.timeout(const Duration(seconds: 2));
    } on TimeoutException {
      process.kill(ProcessSignal.sigkill);
      await process.exitCode;
    }
  }

  bool _send(Map<String, Object> message) {
    final process = _process;
    if (process == null || _closed || _exit.isCompleted) return false;
    try {
      process.stdin.writeln(jsonEncode(message));
      return true;
    } on StateError {
      return false;
    }
  }

  bool get _playbackReady =>
      !_suspended &&
      !_sentSuspended &&
      _resumeTimeout == null &&
      !_closed &&
      !_exit.isCompleted;

  /// Game actions need a fresh frame from the current playback period.
  bool get isAcceptingInput =>
      _width != 0 &&
      _playbackReady &&
      _firstFrameTimer == null &&
      (isFramePresented?.call() ?? true);

  bool _sendInput(Map<String, Object> message) =>
      isAcceptingInput && _send(message);

  void _requestFrame() {
    final now = _clock.elapsedMilliseconds;
    if (_framePending || now < _nextFrameAtMs) return;
    _framePending = _send(const {'type': 'frame'});
    _nextFrameAtMs = now + 33;
  }

  Future<void> get exited => _exit.future;

  @override
  bool isExitRequested() => _exit.isCompleted;

  @override
  Uint8List? advanceAndRender(int deltaMs) {
    if (!_playbackReady) return null;
    final frame = _latestFrame;
    _latestFrame = null;
    _requestFrame();
    if (frame == null) return null;
    _width = frame.width;
    _height = frame.height;
    return frame.pixels;
  }

  @override
  void configureTranslation(TextTranslationService? service) {
    final previous = _translation;
    if (identical(service, previous)) return;
    final wasEnabled = _translationEnabled;
    _translation = service;
    if (wasEnabled || _translationEnabled) _sendTranslationMode();
    for (final id in _pendingTranslations) {
      _replyToTranslation(id, null);
    }
    _pendingTranslations.clear();
    if (previous != null) unawaited(previous.dispose());
  }

  bool get _translationEnabled => _translation?.hostTranslationEnabled ?? false;

  void _sendTranslationMode() =>
      _send({'type': 'translation-mode', 'enabled': _translationEnabled});

  void _replyToTranslation(int id, String? text) {
    _send({
      'type': 'translation',
      'id': id,
      if (text != null && text.length <= 65536) 'text': text,
    });
  }

  void _translate(int id, String source) {
    final service = _translation;
    if (service == null || !service.hostTranslationEnabled || !_playbackReady) {
      _replyToTranslation(id, null);
      return;
    }
    _pendingTranslations.add(id);
    service.enqueue(
      source,
      onComplete: (text) {
        if (identical(_translation, service) &&
            _pendingTranslations.remove(id)) {
          _replyToTranslation(id, text);
        }
      },
    );
  }

  @override
  void configureInputGate(InputGatePolicy gate) => _inputGate = gate;

  @override
  void feedMouse(int x, int y) {
    if (!_inputGate.mouseMove ||
        _width == 0 ||
        _height == 0 ||
        _activeTouch != null) {
      return;
    }
    _x = (x / _width).clamp(0.0, 1.0);
    _y = (y / _height).clamp(0.0, 1.0);
    _hasPointerPosition = true;
    _sendPointerPosition();
  }

  void leaveStage() {
    if (!_inputGate.mouseMove || _x < 0 || _activeTouch != null) return;
    _x = _y = -1;
    _hasPointerPosition = true;
    _sendPointerPosition();
  }

  void _sendPointerPosition() {
    if (_width == 0 || !_playbackReady) return;
    _send({'type': 'move', 'x': _x, 'y': _y});
  }

  @override
  void feedMouseButton(int button, bool pressed) {
    if (!_inputGate.mouseButtons || (pressed && _x < 0)) return;
    if (button == 1 && (_activeTouch != null || _primaryMouseDown == pressed)) {
      return;
    }
    final sdlButton = switch (button) {
      2 => 3,
      3 => 2,
      _ => button,
    };
    if (_sendInput({
          'type': 'button',
          'button': sdlButton,
          'down': pressed,
          'x': _x,
          'y': _y,
        }) &&
        button == 1) {
      _primaryMouseDown = pressed;
    }
  }

  @override
  void feedClick() {
    feedMouseButton(1, true);
    feedMouseButton(1, false);
  }

  @override
  void feedTouch(int id, int phase, int x, int y) {
    if (!_inputGate.touch || _width == 0 || _height == 0 || _primaryMouseDown) {
      return;
    }
    if (phase == 0 ? _activeTouch != null : _activeTouch != id) return;
    final nextX = (x / _width).clamp(0.0, 1.0);
    final nextY = (y / _height).clamp(0.0, 1.0);
    if (_sendInput({
      'type': phase == 1 ? 'move' : 'button',
      if (phase != 1) ...{'button': 1, 'down': phase == 0},
      'x': nextX,
      'y': nextY,
    })) {
      _x = nextX;
      _y = nextY;
      if (phase != 1) _activeTouch = phase == 0 ? id : null;
    }
  }

  void cancelTouch([int? id]) {
    if (_activeTouch == null || (id != null && _activeTouch != id)) return;
    _activeTouch = null;
    _sendInput(const {'type': 'cancel-touch'});
  }

  @override
  void feedKey(int keyCode, bool pressed) =>
      _key(_inputGate.filterKey(keyCode), pressed);

  @override
  void feedForwardedKey(int keyCode, bool pressed) =>
      _key(_inputGate.filterForwardedKey(keyCode), pressed);

  void _key(int? key, bool pressed) {
    if (key == null) return;
    final scancode = switch (key) {
      >= 65 && <= 90 => key - 65 + 4,
      >= 49 && <= 57 => key - 49 + 30,
      >= 112 && <= 123 => key - 112 + 58,
      48 => 39,
      13 => 40,
      27 => 41,
      8 => 42,
      9 => 43,
      32 => 44,
      33 => 75,
      34 => 78,
      39 => 79,
      37 => 80,
      40 => 81,
      38 => 82,
      17 => 224,
      16 => 225,
      18 => 226,
      _ => null,
    };
    if (scancode != null) {
      _sendInput({'type': 'key', 'scancode': scancode, 'down': pressed});
    }
  }

  @override
  void feedWheel(double deltaX, double deltaY) {
    if (_inputGate.wheelToKeys && _x >= 0) {
      _sendInput({'type': 'wheel', 'x': deltaX.round(), 'y': deltaY.round()});
    }
  }

  @override
  bool feedText(String text) =>
      _inputGate.keyboard &&
      text.runes.every((rune) => rune >= 32 && rune != 127) &&
      _sendInput({'type': 'text', 'text': text});
}

/// Reject new Ren’Py sessions throughout Flutter's app exit callbacks.
mixin RenpyAppExitBinding on WidgetsBinding {
  @override
  Future<AppExitResponse> handleRequestAppExit() =>
      RenpyEngineRuntime._appExit.handleRequest(super.handleRequestAppExit);
}

final class _RenpyAppExit {
  final _sessions = <RenpyEngineRuntime>{};
  int _exitRequests = 0;
  Completer<void>? _exitFinished;

  Future<void>? get launchBlockedUntil => _exitFinished?.future;

  bool track(RenpyEngineRuntime runtime) {
    if (_exitRequests != 0) return false;
    _sessions.add(runtime);
    return true;
  }

  void untrack(RenpyEngineRuntime runtime) => _sessions.remove(runtime);

  Future<AppExitResponse> handleRequest(
    Future<AppExitResponse> Function() handleExit,
  ) async {
    _exitRequests++;
    _exitFinished ??= Completer<void>();
    try {
      final response = await handleExit();
      if (response == AppExitResponse.exit) {
        await Future.wait([
          for (final runtime in _sessions.toList()) runtime.close(),
        ]);
      }
      return response;
    } finally {
      if (--_exitRequests == 0) {
        _exitFinished!.complete();
        _exitFinished = null;
      }
    }
  }
}
