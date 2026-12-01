import 'dart:async';
import 'dart:io';

import 'package:art3m1s/engine/engine_runtime.dart';
import 'package:art3m1s/models/game_engine.dart';
import 'package:art3m1s/models/game_entry.dart';
import 'package:art3m1s/navigation/player_page_route.dart';
import 'package:art3m1s/screens/player_screen.dart';
import 'package:art3m1s/services/logger.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _child = r'''#!/bin/sh
if [ -e "$3/hold-startup" ]; then
    touch "$3/starting"
    while [ ! -e "$3/fail-startup" ]; do
        sleep 0.03
    done
    exit 19
fi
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
  testWidgets('Ren’Py ends the right session when its child exits', (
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
    Directory createProject(String name, {bool holdStartup = false}) {
      final project = Directory.fromUri(root.uri.resolve('$name/'));
      File.fromUri(
        project.uri.resolve('game/script.rpy'),
      ).createSync(recursive: true);
      if (holdStartup) {
        File.fromUri(project.uri.resolve('hold-startup')).createSync();
      }
      return project;
    }

    final game = createProject('project');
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
    PlayerScreen player(
      Directory project, {
      EngineSessionState? sessionState,
    }) => PlayerScreen(
      key: ValueKey(project.path),
      gameId: project.uri.pathSegments.lastWhere(
        (segment) => segment.isNotEmpty,
      ),
      projectPath: project.path,
      source: GameSource.directory,
      engine: GameEngineKind.renpy,
      translationEnabled: false,
      translationPatchPath: '',
      environmentPatchEnabled: false,
      addedAt: DateTime(2026),
      ps5BigScreen: sessionState != null,
      sessionState: sessionState ?? EngineSessionState.active,
      onSessionEnded: sessionState == null ? null : () => ended += 1,
    );
    Widget bigScreen(Directory project, EngineSessionState state) =>
        ProviderScope(
          child: MaterialApp(home: player(project, sessionState: state)),
        );

    Future<void> waitForStartup(Directory project) => until(
      () => File.fromUri(project.uri.resolve('starting')).existsSync(),
      'the child started before producing its first frame',
    );
    void failStartup(Directory project) =>
        File.fromUri(project.uri.resolve('fail-startup')).createSync();

    binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pumpWidget(bigScreen(game, EngineSessionState.active));
    try {
      await until(
        () => find
            .byType(RawImage)
            .evaluate()
            .any((element) => (element.widget as RawImage).image != null),
        'the child delivered a frame while active',
      );
      expect(ended, 0);
      await tester.pumpWidget(bigScreen(game, EngineSessionState.suspended));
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

      final suspendedStartup = createProject('suspended', holdStartup: true);
      await tester.pumpWidget(
        bigScreen(suspendedStartup, EngineSessionState.active),
      );
      await waitForStartup(suspendedStartup);
      await tester.pumpWidget(
        bigScreen(suspendedStartup, EngineSessionState.suspended),
      );
      failStartup(suspendedStartup);
      await until(
        () => ended == 2,
        'a suspended session is released on startup failure',
      );

      final navigatorKey = GlobalKey<NavigatorState>();
      await tester.pumpWidget(
        ProviderScope(
          child: MaterialApp(
            key: const ValueKey('ordinary-library'),
            navigatorKey: navigatorKey,
            home: const Scaffold(body: Text('Library')),
          ),
        ),
      );
      final navigator = navigatorKey.currentState!;
      for (final covered in [false, true]) {
        final project = createProject('ordinary-$covered', holdStartup: true);
        final route = PlayerPageRoute<void>(builder: (_) => player(project));
        unawaited(navigator.push(route));
        await tester.pump();
        await waitForStartup(project);
        final newer = MaterialPageRoute<void>(
          builder: (_) => const Scaffold(body: Text('Newer route')),
        );
        if (covered) {
          unawaited(navigator.push(newer));
          await tester.pump();
          expect(newer.isCurrent, isTrue);
        }
        failStartup(project);
        await until(
          () => !route.isActive,
          'only the failed player route is removed',
        );
        if (covered) {
          expect(newer.isCurrent, isTrue);
          navigator.pop();
        } else {
          await until(
            () => find.textContaining('游戏启动失败').evaluate().isNotEmpty,
            'the ordinary library displays the startup error',
          );
        }
        await until(
          () => find.text('Library').evaluate().isNotEmpty,
          'the ordinary library is visible',
        );
      }
    } finally {
      for (final project in root.listSync().whereType<Directory>()) {
        if (File.fromUri(project.uri.resolve('hold-startup')).existsSync()) {
          failStartup(project);
        }
      }
      await binding.handleRequestAppExit();
      await tester.pumpWidget(const SizedBox.shrink());
    }
  }, skip: !Platform.isMacOS && !Platform.isLinux);
}
