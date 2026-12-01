import 'dart:io';

import 'package:art3m1s/engine/engine_runtime.dart';
import 'package:art3m1s/models/game_engine.dart';
import 'package:art3m1s/models/game_entry.dart';
import 'package:art3m1s/screens/player_screen.dart';
import 'package:art3m1s/services/logger.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _child = r'''#!/bin/sh
while IFS= read -r command; do
    case "$command" in
        *'"type":"frame"'*) printf 'RNP1\001\000\000\000\001\000\000\000\377\000\000\377' ;;
        *'"suspended":true'*) exit 17 ;;
        *'"type":"quit"'*) exit 0 ;;
    esac
done
''';

void main() {
  final binding = LiveTestWidgetsFlutterBinding();
  testWidgets('a suspended Ren’Py player ends when its child exits', (
    tester,
  ) async {
    final root = Directory.systemTemp.createTempSync('art3m1s-renpy-exit-');
    addTearDown(() => root.deleteSync(recursive: true));
    final support = Directory.fromUri(root.uri.resolve('support/'))
      ..createSync();
    File.fromUri(
      support.uri.resolve('.storage-layout-v2'),
    ).writeAsStringSync('2');
    const paths = MethodChannel('plugins.flutter.io/path_provider');
    final messenger = binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(paths, (_) async => support.path);
    addTearDown(() => messenger.setMockMethodCallHandler(paths, null));

    final sdk = root.uri.resolve('sdk/');
    final launcher = File.fromUri(sdk.resolve('renpy.py'));
    launcher.createSync(recursive: true);
    // Supply the synthetic interpreter under each supported Unix SDK layout.
    for (final platform in ['mac-universal', 'linux-x86_64', 'linux-aarch64']) {
      final interpreter = File.fromUri(sdk.resolve('lib/py3-$platform/python'))
        ..createSync(recursive: true)
        ..writeAsStringSync(_child);
      final chmod = await Process.run('chmod', ['u+x', interpreter.path]);
      expect(chmod.exitCode, 0, reason: '${chmod.stderr}');
    }
    final game = Directory.fromUri(root.uri.resolve('project/game/'))
      ..createSync(recursive: true);
    File.fromUri(game.uri.resolve('script.rpy')).createSync();
    // ignore: invalid_use_of_visible_for_testing_member
    SharedPreferences.setMockInitialValues({
      'renpy_sdk_path': launcher.parent.path,
    });

    Future<void> until(bool Function() check, String description) async {
      final clock = Stopwatch()..start();
      while (!check() && clock.elapsed < const Duration(seconds: 3)) {
        await tester.pump(const Duration(milliseconds: 30));
      }
      expect(check(), isTrue, reason: description);
    }

    var ended = 0;
    Widget player(EngineSessionState state) => ProviderScope(
      child: MaterialApp(
        home: PlayerScreen(
          gameId: 'renpy-exit',
          projectPath: game.parent.path,
          source: GameSource.directory,
          engine: GameEngineKind.renpy,
          translationEnabled: false,
          translationPatchPath: '',
          environmentPatchEnabled: false,
          addedAt: DateTime(2026),
          ps5BigScreen: true,
          sessionState: state,
          onSessionEnded: () => ended += 1,
        ),
      ),
    );

    binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pumpWidget(player(EngineSessionState.active));
    try {
      await until(
        () => find
            .byType(RawImage)
            .evaluate()
            .any((element) => (element.widget as RawImage).image != null),
        'the child delivered a frame while active',
      );
      expect(ended, 0);
      await tester.pumpWidget(player(EngineSessionState.suspended));
      await until(
        () => Log.entries.any(
          (entry) => entry.message.startsWith('[Ren’Py] 17:'),
        ),
        'the child process returned exit code 17',
      );
      await until(
        () => ended == 1,
        'the child exited while the ticker was paused',
      );
    } finally {
      await binding.handleRequestAppExit();
      await tester.pumpWidget(const SizedBox.shrink());
    }
  }, skip: !Platform.isMacOS && !Platform.isLinux);
}
