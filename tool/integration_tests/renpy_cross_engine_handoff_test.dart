import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui show Image, PointerDeviceKind;

import 'package:art3m1s/controllers/ps5_game_sessions.dart';
import 'package:art3m1s/engine/backends/renpy/renpy_engine_runtime.dart';
import 'package:art3m1s/models/game_engine.dart';
import 'package:art3m1s/models/game_entry.dart';
import 'package:art3m1s/providers/library_provider.dart';
import 'package:art3m1s/screens/player_screen.dart';
import 'package:art3m1s/services/logger.dart';
import 'package:art3m1s/services/storage_service.dart';
import 'package:art3m1s/shell/ps5_shell.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _child = r'''#!/bin/sh
while IFS= read -r command; do
    case "$command" in
        *'"type":"frame"'*) printf 'RNP1\001\000\000\000\001\000\000\000\377\000\000\377' ;;
        *'"suspended":true'*)
            printf '%s\n' pausing >> "$3/events"
            while [ -e "$3/hold-pause" ]; do sleep 0.02; done
            printf 'RNS1\000\000\000\000\000\000\000\000'
            ;;
        *'"suspended":false'*)
            printf '%s\n' resume-requested >> "$3/events"
            while [ -e "$3/hold-resume" ]; do sleep 0.02; done
            printf '%s\n' resumed >> "$3/events"
            printf 'RNR1\000\000\000\000\000\000\000\000'
            ;;
        *'"type":"key","scancode":43,"down":true'*) printf '%s\n' tab-down >> "$3/events" ;;
        *'"type":"key","scancode":43,"down":false'*) printf '%s\n' tab-up >> "$3/events" ;;
        *'"type":"key","scancode":82,"down":true'*) printf '%s\n' arrow-down >> "$3/events" ;;
        *'"type":"key","scancode":82,"down":false'*) printf '%s\n' arrow-up >> "$3/events" ;;
        *'"type":"quit"'*) exit 0 ;;
    esac
done
''';

void main() {
  final binding = LiveTestWidgetsFlutterBinding();
  testWidgets('big screen waits for Ren’Py before playing RNScripter', (
    tester,
  ) async {
    final library = Platform.environment['ART3M1S_RNSCRIPTER_LIBRARY'];
    if (library == null || !File(library).existsSync()) {
      throw StateError(
        'Set ART3M1S_RNSCRIPTER_LIBRARY to the native host library.',
      );
    }
    final root = Directory.systemTemp.createTempSync('art3m1s-cross-handoff-');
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
    final sdk = Directory.fromUri(root.uri.resolve('sdk/'))..createSync();
    File.fromUri(sdk.uri.resolve('renpy.py')).createSync();
    for (final platform in ['mac-universal', 'linux-x86_64', 'linux-aarch64']) {
      final interpreter =
          File.fromUri(sdk.uri.resolve('lib/py3-$platform/python'))
            ..createSync(recursive: true)
            ..writeAsStringSync(_child);
      final chmod = await Process.run('chmod', ['u+x', interpreter.path]);
      expect(chmod.exitCode, 0, reason: '${chmod.stderr}');
    }
    // ignore: invalid_use_of_visible_for_testing_member
    SharedPreferences.setMockInitialValues({
      RenpyEngineRuntime.sdkPreferenceKey: sdk.path,
    });

    GameEntry game(String id, GameEngineKind engine) => GameEntry(
      id: id,
      name: id,
      path: Directory.fromUri(root.uri.resolve('$id/')).path,
      source: GameSource.directory,
      engine: engine,
      addedAt: DateTime(2026),
    );
    final renpy = game('renpy', GameEngineKind.renpy);
    final rns = game('rns', GameEngineKind.rnscripter);
    File('${renpy.path}/game/script.rpy').createSync(recursive: true);
    File('${rns.path}/0.txt')
      ..createSync(recursive: true)
      ..writeAsStringSync('''*define
game
*start
bg #112233,1
click
bg #445566,1
click
bg #778899,1
click
end
''');
    final held = File('${renpy.path}/hold-pause');
    final holdResume = File('${renpy.path}/hold-resume');
    final journal = File('${renpy.path}/events');
    int events(String event) => journal.existsSync()
        ? journal.readAsLinesSync().where((line) => line == event).length
        : 0;
    final scope = find.byType(Ps5GameSessionScope);
    Future<void> activate(GameEntry game) async {
      tester.widget<Ps5GameSessionScope>(scope).activate(game);
      await tester.pump();
    }

    final image = find.descendant(
      of: find.byType(PlayerScreen),
      matching: find.byType(RawImage),
    );
    ui.Image? visibleImage() => tester
        .widgetList<RawImage>(image)
        .map((widget) => widget.image)
        .nonNulls
        .firstOrNull;
    bool visibleFrame() => visibleImage() != null;
    Future<int?> visibleColor() async =>
        (await visibleImage()?.toByteData())?.getUint32(0);

    Future<void> clickFrame() =>
        tester.tap(image.first, kind: ui.PointerDeviceKind.mouse);
    Future<void> until(
      FutureOr<bool> Function() condition,
      String description,
    ) async {
      final clock = Stopwatch()..start();
      while (clock.elapsed < const Duration(seconds: 4)) {
        if (await condition()) return;
        await tester.pump(const Duration(milliseconds: 30));
      }
      fail(
        [
          description,
          'Lifecycle state: ${binding.lifecycleState}',
          if (journal.existsSync()) journal.readAsStringSync(),
          for (final entry in Log.entries) entry.message,
        ].join('\n'),
      );
    }

    Future<void> settleInput() async {
      for (var i = 0; i < 10; i++) {
        await tester.pump(const Duration(milliseconds: 30));
      }
    }

    await binding.setSurfaceSize(const Size(1600, 1000));
    addTearDown(() => binding.setSurfaceSize(null));
    binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          libraryProvider.overrideWith((_) => _FixtureLibrary([renpy, rns])),
        ],
        child: const Ps5ShellApp(),
      ),
    );
    final homeFocus = tester
        .widget<Focus>(
          find.byWidgetPredicate(
            (widget) =>
                widget is Focus &&
                widget.focusNode?.debugLabel == 'PS5 home carousel',
          ),
        )
        .focusNode!;
    try {
      homeFocus.requestFocus();
      await tester.pump();
      await activate(renpy);
      await until(visibleFrame, 'Ren’Py presented its first frame');
      held.createSync();
      tester.widget<PlayerScreen>(find.byType(PlayerScreen)).onFreezeToHome!();
      await until(() => homeFocus.hasFocus, 'the home carousel regained focus');
      await activate(rns);
      await until(
        () => events('pausing') == 1,
        'Ren’Py received the pause request',
      );
      await settleInput();
      expect(
        visibleFrame(),
        isFalse,
        reason:
            'RNScripter started before the old Ren’Py process acknowledged pause',
      );
      await tester.sendKeyEvent(LogicalKeyboardKey.gameButtonStart);
      await settleInput();
      expect(find.text('图形与显示'), findsNothing);
      held.deleteSync();
      await until(
        () async => await visibleColor() == 0x112233ff,
        'RNScripter presented after Ren’Py paused',
      );
      await clickFrame();
      await until(
        () async => await visibleColor() == 0x445566ff,
        'RNScripter accepted input after starting',
      );

      holdResume.createSync();
      await activate(renpy);
      await until(
        () => events('resume-requested') == 1,
        'Ren’Py received the resume request',
      );
      await until(
        () => FocusManager.instance.primaryFocus?.debugLabel == 'game-input',
        'the returning game regained keyboard focus',
      );
      final gameFocus = FocusManager.instance.primaryFocus;
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
      await tester.pump();
      expect(FocusManager.instance.primaryFocus, same(gameFocus));
      await tester.sendKeyDownEvent(LogicalKeyboardKey.tab);
      await tester.pump();
      await tester.sendKeyUpEvent(LogicalKeyboardKey.tab);
      expect(FocusManager.instance.primaryFocus, same(gameFocus));
      expect(events('tab-down'), 0);
      expect(events('tab-up'), 0);

      final previousImage = visibleImage();
      holdResume.deleteSync();
      await until(
        () =>
            events('resumed') == 1 &&
            visibleFrame() &&
            !identical(visibleImage(), previousImage),
        'Ren’Py displayed its resumed frame after RNScripter',
      );
      await tester.sendKeyDownEvent(LogicalKeyboardKey.tab);
      await tester.pump();
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.tab);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      expect(FocusManager.instance.primaryFocus, same(gameFocus));
      await until(
        () => events('tab-down') == 1 && events('tab-up') == 1,
        'a Tab already pressed in the game releases even with menu modifiers',
      );

      held.createSync();
      await activate(rns);
      await until(
        () => events('pausing') == 2,
        'Ren’Py was asked to pause again',
      );
      await activate(renpy);
      await settleInput();
      expect(
        events('resumed'),
        1,
        reason: 'Ren’Py must still confirm its own pause',
      );
      await activate(rns);
      await clickFrame();
      await settleInput();
      expect(
        await visibleColor(),
        0x445566ff,
        reason:
            'the resident RNScripter player must ignore input while waiting',
      );

      held.deleteSync();
      await settleInput();
      expect(
        events('resumed'),
        1,
        reason: 'the superseded Ren’Py request must not resume',
      );
      expect(
        await visibleColor(),
        0x445566ff,
        reason: 'input sent while waiting must not be replayed',
      );
      await clickFrame();
      await until(
        () async => await visibleColor() == 0x778899ff,
        'the resident RNScripter player resumed and accepted new input',
      );

      holdResume.createSync();
      await activate(renpy);
      await until(
        () => events('resume-requested') == 2,
        'Ren’Py was asked to resume again',
      );
      held.createSync();
      await activate(rns);
      holdResume.deleteSync();
      await until(
        () => events('resumed') == 2 && events('pausing') == 3,
        'the superseded resume finished and Ren’Py received its next pause',
      );
      await clickFrame();
      await settleInput();
      expect(
        await visibleColor(),
        0x778899ff,
        reason: 'a superseded resume must not release the new pause barrier',
      );
      await activate(renpy);
      await settleInput();
      expect(events('resume-requested'), 2);
      held.deleteSync();
      await until(
        () => events('resumed') == 3,
        'the final choice can resume after its own outstanding pause',
      );
      expect(events('tab-down'), 1);
      expect(events('tab-up'), 1);
      expect(events('arrow-down'), 0);
      expect(events('arrow-up'), 0);
    } finally {
      if (held.existsSync()) held.deleteSync();
      if (holdResume.existsSync()) holdResume.deleteSync();
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(milliseconds: 100));
    }
  });
}

final class _FixtureLibrary extends LibraryNotifier {
  _FixtureLibrary(List<GameEntry> entries) : super(StorageService.instance) {
    state = entries;
  }
}
