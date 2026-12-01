import 'package:art3m1s/shell/desktop_shell_mode.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  for (final wasFullScreen in [false, true]) {
    test('exit restores fullscreen=$wasFullScreen from before entry', () async {
      final window = _FakeDesktopWindow()..fullScreen = wasFullScreen;
      final controller = DesktopShellController(window: window);
      addTearDown(controller.dispose);
      final changes = <DesktopShellMode>[];
      controller.addListener(() => changes.add(controller.mode));

      expect(controller.mode, DesktopShellMode.standard);
      expect(await controller.enterBigScreen(), isTrue);
      expect(await controller.enterBigScreen(), isTrue);
      expect(controller.mode, DesktopShellMode.bigScreen);
      expect(window.fullScreen, isTrue);
      expect(window.locked, isTrue);
      expect(await controller.exitBigScreen(), isTrue);
      expect(controller.mode, DesktopShellMode.standard);
      expect(window.fullScreen, wasFullScreen);
      expect(window.locked, isFalse);
      expect(changes, [DesktopShellMode.bigScreen, DesktopShellMode.standard]);
      expect(window.requests, wasFullScreen ? isEmpty : [true, false]);
    });
  }

  test(
    'failed entry clears the native lock and leaves the shell intact',
    () async {
      final window = _FakeDesktopWindow()..failRequest = true;
      final controller = DesktopShellController(window: window);
      addTearDown(controller.dispose);

      expect(await controller.enterBigScreen(), isFalse);
      expect(controller.mode, DesktopShellMode.standard);
      expect(window.fullScreen, isFalse);
      expect(window.locked, isFalse);
    },
  );

  test(
    'external fullscreen exit is repaired without switching shells',
    () async {
      final window = _FakeDesktopWindow();
      final controller = DesktopShellController(window: window);
      addTearDown(controller.dispose);
      expect(await controller.enterBigScreen(), isTrue);

      window.fullScreen = false;
      controller.onWindowLeaveFullScreen();
      await Future<void>.delayed(Duration.zero);
      expect(controller.mode, DesktopShellMode.bigScreen);
      expect(window.fullScreen, isTrue);
      expect(await controller.exitBigScreen(), isTrue);
      expect(window.fullScreen, isFalse);
    },
  );

  test('player fullscreen works in the standard shell only', () async {
    final window = _FakeDesktopWindow();
    final controller = DesktopShellController(window: window);
    addTearDown(controller.dispose);
    final player = Object();

    expect(await controller.enterPlayerFullScreen(player), isTrue);
    expect(await controller.enterPlayerFullScreen(player), isTrue);
    expect(window.requests, [true]);
    expect(window.fullScreen, isTrue);
    expect(controller.mode, DesktopShellMode.standard);
    expect(await controller.togglePlayerFullScreen(Object()), isFalse);
    await controller.releasePlayerFullScreen(player);
    expect(window.fullScreen, isFalse);

    expect(await controller.togglePlayerFullScreen(player), isTrue);
    expect(await controller.enterBigScreen(), isTrue);
    expect(controller.allowsPlayerWindowActions, isFalse);
    expect(await controller.togglePlayerFullScreen(player), isFalse);
    expect(await controller.exitPlayerFullScreen(player), isFalse);
    await controller.releasePlayerFullScreen(player);
    expect(window.fullScreen, isTrue);
    expect(await controller.exitBigScreen(), isTrue);
    expect(window.fullScreen, isTrue);
    expect(controller.allowsPlayerWindowActions, isTrue);
  });
}

class _FakeDesktopWindow implements DesktopWindowApi {
  final requests = <bool>[];
  bool fullScreen = false;
  bool locked = false;
  bool failRequest = false;

  @override
  Future<bool> isFullScreen() async => fullScreen;

  @override
  Future<void> setFullScreen(bool value) async {
    if (failRequest) throw StateError('Fullscreen request failed');
    requests.add(value);
    fullScreen = value;
  }

  @override
  Future<void> setFullScreenLocked(bool locked) async => this.locked = locked;
}
