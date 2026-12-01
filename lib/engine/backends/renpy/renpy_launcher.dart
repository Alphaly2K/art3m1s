import 'dart:ffi';
import 'dart:io';

import 'renpy_installation.dart';

class RenpyLaunchException implements Exception {
  const RenpyLaunchException(this.message);

  final String message;
}

final class RenpySdkRequired extends RenpyLaunchException {
  const RenpySdkRequired(super.message);
}

/// Starts the game's own runtime, or a separately installed SDK for projects.
final class RenpyLauncher {
  const RenpyLauncher._();

  static Future<({String executable, String project, String sdk})>
  embeddedCommand(String path, String? sdkPath) async {
    final game = await _findGame(path);
    if (sdkPath == null || sdkPath.isEmpty) {
      throw const RenpySdkRequired('选择兼容的 Ren’Py 8 SDK，即可在播放器内打开游戏。');
    }
    final sdk = Directory(sdkPath).absolute;
    final script = File.fromUri(sdk.uri.resolve('renpy.py'));
    if (!await script.exists()) {
      throw const RenpySdkRequired('找不到 renpy.py，请选择 Ren’Py SDK 根目录。');
    }
    final candidates = switch (Platform.operatingSystem) {
      'macos' => ['py3-mac-universal/python'],
      'windows' => [
        'py3-windows-x86_64/python.exe',
        'py3-windows-aarch64/python.exe',
      ],
      'linux' => [
        'py3-linux-${Abi.current() == Abi.linuxArm64 ? 'aarch64' : 'x86_64'}/python',
      ],
      _ => const <String>[],
    };
    for (final candidate in candidates) {
      final python = File.fromUri(sdk.uri.resolve('lib/$candidate'));
      if (await python.exists()) {
        return (
          executable: python.path,
          project: game.assets.parent.path,
          sdk: sdk.path,
        );
      }
    }
    throw const RenpySdkRequired('找不到本机可用的 Ren’Py 8 SDK 运行时。');
  }

  static Future<Process> startEmbedded(
    String path, {
    required String? sdkPath,
    required String bridgePath,
    bool translationEnabled = false,
  }) async {
    final command = await embeddedCommand(path, sdkPath);
    return Process.start(command.executable, [
      bridgePath,
      command.sdk,
      command.project,
      if (translationEnabled) '--translate',
    ], workingDirectory: command.sdk);
  }

  static Future<bool> canLaunchPackaged(String path) async {
    final game = await _findGame(path);
    return (Platform.isMacOS && game.application != null) ||
        game.packagedExecutable != null;
  }

  static Future<RenpyInstallation> _findGame(String path) async {
    if (!RenpyInstallation.canLaunch) {
      throw const RenpyLaunchException('Ren’Py 游戏目前支持在桌面端启动。');
    }
    final root = Directory(path).absolute;
    final game = RenpyInstallation.find(
      root,
      await root.list(followLinks: false).toList(),
    );
    if (game == null) {
      throw const RenpyLaunchException('找不到 Ren’Py 游戏资源，请重新导入游戏目录。');
    }
    return game;
  }

  static Future<void> launch(String path, {String? sdkPath}) async {
    final game = await _findGame(path);
    final root = game.root;
    if (game.application case final application? when Platform.isMacOS) {
      final result = await Process.run('/usr/bin/open', [
        '-a',
        application.path,
      ]);
      if (result.exitCode != 0) {
        throw RenpyLaunchException(
          '无法打开 Ren’Py 游戏包：${result.stderr.toString().trim()}',
        );
      }
      return;
    }
    if (RenpyInstallation.isApplicationBundle(root.path)) {
      throw const RenpyLaunchException('这是 macOS 游戏包，请导入适用于当前系统的版本。');
    }
    if (game.packagedExecutable case final executable?) {
      await _start(executable.path, const [], root);
      return;
    }
    if (sdkPath == null || sdkPath.isEmpty) {
      throw const RenpySdkRequired('该游戏需要一个兼容的 Ren’Py SDK。');
    }
    final sdk = Directory(sdkPath).absolute;
    final script = File.fromUri(sdk.uri.resolve('renpy.py'));
    if (!await script.exists()) {
      throw const RenpySdkRequired('找不到 renpy.py，请选择 Ren’Py SDK 根目录。');
    }
    if (Platform.isWindows) {
      final runtime = await _windowsPython(sdk);
      await _start(runtime.path, [script.path, root.path, 'run'], sdk);
    } else {
      final runtime = File.fromUri(sdk.uri.resolve('renpy.sh'));
      if (!await runtime.exists()) {
        throw const RenpySdkRequired('找不到 renpy.sh，请选择此系统的 Ren’Py SDK。');
      }
      await _start(runtime.path, [root.path, 'run'], sdk);
    }
  }

  static Future<File> _windowsPython(Directory sdk) async {
    final lib = Directory.fromUri(sdk.uri.resolve('lib/'));
    final runtimes = [
      'py3-windows-x86_64',
      'py3-windows-aarch64',
      'py2-windows-x86_64',
      'windows-x86_64',
      'windows-i686',
    ];
    for (final runtime in runtimes) {
      final python = File.fromUri(lib.uri.resolve('$runtime/python.exe'));
      if (await python.exists()) return python;
    }
    throw const RenpySdkRequired(
      '该 SDK 缺少 Windows 版 Python，请选择此系统的 Ren’Py SDK。',
    );
  }

  static Future<void> _start(
    String executable,
    List<String> arguments,
    Directory directory,
  ) async {
    await Process.start(
      executable,
      arguments,
      workingDirectory: directory.path,
      mode: ProcessStartMode.detached,
    );
  }
}
