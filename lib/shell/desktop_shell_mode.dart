import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:window_manager/window_manager.dart';

enum DesktopShellMode { standard, bigScreen }

class DesktopShellScope extends InheritedWidget {
  const DesktopShellScope({
    required this.controller,
    required super.child,
    super.key,
  });

  final DesktopShellController controller;

  static DesktopShellController? maybeOf(BuildContext context) => context
      .dependOnInheritedWidgetOfExactType<DesktopShellScope>()
      ?.controller;

  @override
  bool updateShouldNotify(DesktopShellScope oldWidget) =>
      controller != oldWidget.controller;
}

/// 窗口全屏能力的窄接口，便于在不启动桌面插件的情况下测试切换逻辑。
abstract interface class DesktopWindowApi {
  Future<bool> isFullScreen();

  Future<void> setFullScreen(bool value);

  Future<void> setFullScreenLocked(bool locked);
}

class WindowManagerDesktopWindowApi implements DesktopWindowApi {
  static const _macosWindow = MethodChannel('art3m1s/desktop_window');
  @override
  Future<bool> isFullScreen() => windowManager.isFullScreen();

  @override
  Future<void> setFullScreen(bool value) => Platform.isMacOS
      ? _macosWindow.invokeMethod<void>('setFullScreen', value)
      : windowManager.setFullScreen(value);

  @override
  Future<void> setFullScreenLocked(bool locked) async {
    if (Platform.isMacOS) {
      await _macosWindow.invokeMethod<void>('setFullScreenLocked', locked);
    }
  }
}

class DesktopShellController extends ChangeNotifier with WindowListener {
  DesktopShellController({DesktopWindowApi? window})
    : _window = window ?? WindowManagerDesktopWindowApi(),
      _listensToWindow = window == null {
    if (_listensToWindow) windowManager.addListener(this);
  }

  static const _transitionTimeout = Duration(seconds: 2);
  static const _pollInterval = Duration(milliseconds: 50);

  final DesktopWindowApi _window;
  final bool _listensToWindow;
  DesktopShellMode _mode = DesktopShellMode.standard;
  bool _transitioning = false;
  bool _disposed = false;
  bool? _bigScreenPreviousFullScreen;
  Object? _playerWindowOwner;
  bool? _playerPreviousFullScreen;

  DesktopShellMode get mode => _mode;

  bool get allowsPlayerWindowActions =>
      !_disposed && !_transitioning && _mode == DesktopShellMode.standard;

  Future<bool> enterBigScreen() async {
    if (_disposed || _transitioning) return false;
    if (_mode == DesktopShellMode.bigScreen) return true;
    _transitioning = true;
    try {
      final wasFullScreen = await _window.isFullScreen();
      await _window.setFullScreenLocked(true);
      try {
        if (!await _applyFullScreen(true) || _disposed) {
          await _applyFullScreen(wasFullScreen);
          return false;
        }
        _bigScreenPreviousFullScreen = wasFullScreen;
      } finally {
        if (_bigScreenPreviousFullScreen == null) {
          await _window.setFullScreenLocked(false);
        }
      }
      _mode = DesktopShellMode.bigScreen;
      notifyListeners();
      return true;
    } catch (_) {
      return false;
    } finally {
      _transitioning = false;
    }
  }

  Future<bool> exitBigScreen() async {
    if (_disposed || _transitioning) return false;
    final previous = _bigScreenPreviousFullScreen;
    if (previous == null) return true;
    _transitioning = true;
    try {
      if (!await _applyFullScreen(previous) || _disposed) return false;
      await _window.setFullScreenLocked(false);
      _bigScreenPreviousFullScreen = null;
      _mode = DesktopShellMode.standard;
      notifyListeners();
      return true;
    } catch (_) {
      await _applyFullScreen(true);
      return false;
    } finally {
      _transitioning = false;
    }
  }

  @override
  void onWindowLeaveFullScreen() {
    if (_disposed || _transitioning || _mode != DesktopShellMode.bigScreen) {
      return;
    }
    // A window manager can end fullscreen independently of app commands.
    unawaited(_restoreBigScreenFullScreen());
  }

  Future<void> _restoreBigScreenFullScreen() async {
    _transitioning = true;
    try {
      await _applyFullScreen(true);
    } finally {
      _transitioning = false;
    }
  }

  Future<bool> togglePlayerFullScreen(Object player) =>
      _changePlayerFullScreen(player);

  Future<bool> enterPlayerFullScreen(Object player) =>
      _changePlayerFullScreen(player, expected: true);

  Future<bool> exitPlayerFullScreen(Object player) =>
      _changePlayerFullScreen(player, expected: false);

  Future<bool> _changePlayerFullScreen(Object player, {bool? expected}) async {
    if (!allowsPlayerWindowActions) return false;
    if (_playerWindowOwner != null && !identical(_playerWindowOwner, player)) {
      return false;
    }
    _transitioning = true;
    try {
      final wasFullScreen = await _readFullScreenState();
      if (_disposed || wasFullScreen == null) return false;
      final target = expected ?? !wasFullScreen;
      if (wasFullScreen == target) return true;
      _playerPreviousFullScreen ??= wasFullScreen;
      _playerWindowOwner = player;
      return await _applyFullScreen(target);
    } finally {
      _transitioning = false;
    }
  }

  Future<void> releasePlayerFullScreen(Object player) async {
    if (_disposed || !identical(_playerWindowOwner, player)) return;
    final previousFullScreen = _playerPreviousFullScreen!;
    _playerWindowOwner = null;
    _playerPreviousFullScreen = null;
    if (!allowsPlayerWindowActions) return;
    _transitioning = true;
    try {
      await _applyFullScreen(previousFullScreen);
    } finally {
      _transitioning = false;
    }
  }

  Future<bool> _applyFullScreen(bool expected) async {
    try {
      if (await _window.isFullScreen() == expected) return true;
      await _window.setFullScreen(expected);
      return await _waitForFullScreen(expected);
    } catch (_) {
      return false;
    }
  }

  Future<bool?> _readFullScreenState() async {
    try {
      return await _window.isFullScreen();
    } catch (_) {
      return null;
    }
  }

  Future<bool> _waitForFullScreen(bool expected) async {
    final deadline = DateTime.now().add(_transitionTimeout);
    while (DateTime.now().isBefore(deadline)) {
      if (await _readFullScreenState() == expected) return true;
      await Future<void>.delayed(_pollInterval);
    }
    return await _readFullScreenState() == expected;
  }

  @override
  void dispose() {
    _disposed = true;
    if (_listensToWindow) windowManager.removeListener(this);
    super.dispose();
  }
}
