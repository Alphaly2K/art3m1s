import 'dart:io';

import 'package:art3m1s/engine/backends/renpy/renpy_launcher.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('finds the Python interpreter bundled in the macOS SDK app', () async {
    final root = await Directory.systemTemp.createTemp('renpy-sdk-layout-');
    addTearDown(() => root.delete(recursive: true));
    final sdk = Directory.fromUri(root.uri.resolve('sdk/'));
    final interpreter = File.fromUri(
      sdk.uri.resolve('renpy.app/Contents/MacOS/python'),
    );
    await interpreter.create(recursive: true);
    await File.fromUri(sdk.uri.resolve('renpy.py')).create();
    final project = Directory.fromUri(root.uri.resolve('project/'));
    await File.fromUri(
      project.uri.resolve('game/script.rpy'),
    ).create(recursive: true);

    final command = await RenpyLauncher.embeddedCommand(project.path, sdk.path);

    expect(command.executable, interpreter.path);
  }, skip: !Platform.isMacOS);
}
