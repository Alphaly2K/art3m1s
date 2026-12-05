import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui show AppExitResponse, Image, PointerDeviceKind;

import 'package:art3m1s/controllers/ps5_game_sessions.dart';
import 'package:art3m1s/engine/backends/renpy/renpy_engine_runtime.dart';
import 'package:art3m1s/engine/engine_runtime.dart';
import 'package:art3m1s/models/game_engine.dart';
import 'package:art3m1s/models/game_entry.dart';
import 'package:art3m1s/navigation/player_page_route.dart';
import 'package:art3m1s/screens/player_screen.dart';
import 'package:art3m1s/services/logger.dart';
import 'package:art3m1s/shell/ps5_shell.dart';
import 'package:art3m1s/widgets/ps5_player_menu.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _child = r'''#!/bin/sh
touch "$3/started"
if [ -e "$3/hold-startup" ]; then
    touch "$3/starting"
    while [ ! -e "$3/fail-startup" ]; do
        sleep 0.03
    done
    exit 19
fi
while IFS= read -r command; do
    if [ -e "$3/record-pointer" ]; then
        case "$command" in
            *'"type":"button"'*|*'"type":"move"'*|*'"type":"cancel-touch"'*) printf '%s\n' "$command" >> "$3/pointer-events" ;;
        esac
    fi
    case "$command" in
        *'"type":"frame"'*)
            while [ -e "$3/gate-frames" ] && [ ! -e "$3/send-frame" ]; do sleep 0.02; done
            if [ -e "$3/send-frame" ]; then rm "$3/send-frame"; fi
            if [ -e "$3/wide-frame" ]; then
                printf 'RNP1\002\000\000\000\001\000\000\000\000\377\000\377\000\377\000\377'
            else
                printf 'RNP1\001\000\000\000\001\000\000\000\377\000\000\377'
            fi
            ;;
        *'"suspended":true'*)
            if [ ! -e "$3/resident" ]; then exit 17; fi
            touch "$3/paused"
            printf 'RNS1\000\000\000\000\000\000\000\000'
            ;;
        *'"suspended":false'*)
            printf 'RNR1\000\000\000\000\000\000\000\000'
            if [ -e "$3/check-resume-clicks" ]; then
                printf 'RNP1\001\000\000\000\001\000\000\000\000\377\000\377'
                printf 'RNT1\001\000\000\000\004\000\000\000line'
            fi
            ;;
        *'"type":"translation"'*) touch "$3/resume-frame-received" ;;
        *'"type":"button"'*'"button":3'*'"down":true'*) printf 'right click\n' >> "$3/right-clicks" ;;
        *'"type":"button"'*'"down":true'*) printf 'click\n' >> "$3/clicks" ;;
        *'"type":"key"'*'"down":false'*) touch "$3/input-drained" ;;
        *'"type":"quit"'*)
            touch "$3/quit-requested"
            while [ -e "$3/hold-quit" ]; do sleep 0.02; done
            touch "$3/quit-finished"
            exit 0
            ;;
    esac
done
''';

void main() {
  final binding = _RenpyExitTestBinding();
  testWidgets('a frame decoded during pause cannot replace the game image', (
    tester,
  ) async {
    final root = await _prepareSdk(binding);
    final project = Directory.fromUri(root.uri.resolve('game/'));
    File.fromUri(
      project.uri.resolve('game/script.rpy'),
    ).createSync(recursive: true);
    File.fromUri(project.uri.resolve('resident')).createSync();
    final gate = File.fromUri(project.uri.resolve('gate-frames'))..createSync();
    final sendFrame = File.fromUri(project.uri.resolve('send-frame'));

    final image = find.descendant(
      of: find.byType(PlayerScreen),
      matching: find.byType(RawImage),
    );
    ui.Image? currentFrame() =>
        tester.widgetList<RawImage>(image).firstOrNull?.image;
    Future<void> until(bool Function() check, String reason) async {
      final clock = Stopwatch()..start();
      while (!check() && clock.elapsed < const Duration(seconds: 4)) {
        await tester.pump(const Duration(milliseconds: 20));
      }
      expect(check(), isTrue, reason: reason);
    }

    final onImageCreate = ui.Image.onCreate;
    binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pumpWidget(
      ProviderScope(
        child: MaterialApp(
          home: PlayerScreen(
            gameId: 'decode-on-pause',
            projectPath: project.path,
            source: GameSource.directory,
            engine: GameEngineKind.renpy,
            translationEnabled: false,
            translationPatchPath: '',
            environmentPatchEnabled: false,
            addedAt: DateTime(2026),
          ),
        ),
      ),
    );
    try {
      sendFrame.createSync();
      await until(() => currentFrame() != null, 'the first frame appeared');
      final previousFrame = currentFrame();
      ui.Image? lateFrame;
      ui.Image.onCreate = (decoded) {
        onImageCreate?.call(decoded);
        if (decoded.width != 1 || decoded.height != 1 || lateFrame != null) {
          return;
        }
        lateFrame = decoded;
        binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      };
      sendFrame.createSync();
      await until(() => lateFrame != null, 'another game frame was decoded');
      await tester.pump();
      expect(
        identical(currentFrame(), previousFrame),
        isTrue,
        reason: 'the late frame must not replace the last presented frame',
      );
      expect(lateFrame!.debugDisposed, isTrue);
      gate.deleteSync();
      binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await until(
        () => currentFrame() != null && currentFrame() != previousFrame,
        'a fresh frame appeared after resume',
      );
    } finally {
      if (gate.existsSync()) gate.deleteSync();
      ui.Image.onCreate = onImageCreate;
      binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await binding.handleRequestAppExit();
      await tester.pumpWidget(const SizedBox.shrink());
    }
  }, skip: !Platform.isMacOS && !Platform.isLinux);
  testWidgets('Ren’Py accepts clicks after displaying the resized frame', (
    tester,
  ) async {
    final root = await _prepareSdk(binding);
    final project = Directory.fromUri(root.uri.resolve('resize/'));
    File marker(String name) => File.fromUri(project.uri.resolve(name));
    marker('game/script.rpy').createSync(recursive: true);
    marker('resident').createSync();
    final gate = marker('gate-frames')..createSync();
    final firstFrame = marker('send-frame');
    final image = find.descendant(
      of: find.byType(PlayerScreen),
      matching: find.byType(RawImage),
    );
    ui.Image? currentFrame() =>
        tester.widgetList<RawImage>(image).firstOrNull?.image;
    Future<void> until(bool Function() ready) async {
      final clock = Stopwatch()..start();
      while (!ready() && clock.elapsed < const Duration(seconds: 3)) {
        await tester.pump(const Duration(milliseconds: 20));
      }
      expect(ready(), isTrue);
    }

    binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pumpWidget(
      ProviderScope(
        child: MaterialApp(
          home: PlayerScreen(
            gameId: 'resize-renpy',
            projectPath: project.path,
            source: GameSource.directory,
            engine: GameEngineKind.renpy,
            translationEnabled: false,
            translationPatchPath: '',
            environmentPatchEnabled: false,
            addedAt: DateTime(2026),
          ),
        ),
      ),
    );
    final originalOnCreate = ui.Image.onCreate;
    try {
      firstFrame.createSync();
      await until(() => currentFrame()?.width == 1);
      final previous = currentFrame();
      final center = tester.getCenter(image);
      var clickedDuringDecode = false;
      bool displayedOldFrame = false;
      ui.Image.onCreate = (decoded) {
        originalOnCreate?.call(decoded);
        if (decoded.width != 2 || clickedDuringDecode) return;
        clickedDuringDecode = true;
        final displayed = image.evaluate().firstOrNull?.widget as RawImage?;
        displayedOldFrame = identical(displayed?.image, previous);
        binding.handlePointerEventForSource(
          PointerDownEvent(
            pointer: 42,
            kind: ui.PointerDeviceKind.mouse,
            position: center,
            buttons: kPrimaryMouseButton,
          ),
          source: TestBindingEventSource.test,
        );
        binding.handlePointerEventForSource(
          PointerUpEvent(
            pointer: 42,
            kind: ui.PointerDeviceKind.mouse,
            position: center,
          ),
          source: TestBindingEventSource.test,
        );
      };
      marker('wide-frame').createSync();
      firstFrame.createSync();
      await until(() => currentFrame()?.width == 2);
      expect(clickedDuringDecode && displayedOldFrame, isTrue);
      gate.deleteSync();
      await tester.tap(image, kind: ui.PointerDeviceKind.mouse);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyB);
      await until(marker('input-drained').existsSync);
      expect(marker('clicks').readAsLinesSync(), ['click']);
    } finally {
      if (gate.existsSync()) gate.deleteSync();
      ui.Image.onCreate = originalOnCreate;
      await binding.handleRequestAppExit();
      await tester.pumpWidget(const SizedBox.shrink());
    }
  }, skip: !Platform.isMacOS && !Platform.isLinux);

  testWidgets('Ren’Py drops stale clicks and gestures across pause', (
    tester,
  ) async {
    final previousPolicy = binding.framePolicy;
    binding.framePolicy = LiveTestWidgetsFlutterBindingFramePolicy.onlyPumps;
    addTearDown(() => binding.framePolicy = previousPolicy);
    final root = await _prepareSdk(binding);
    final project = Directory.fromUri(root.uri.resolve('game/'));
    File.fromUri(
      project.uri.resolve('game/script.rpy'),
    ).createSync(recursive: true);
    File marker(String name) => File.fromUri(project.uri.resolve(name));
    marker('resident').createSync();
    marker('check-resume-clicks').createSync();

    final image = find.descendant(
      of: find.byType(PlayerScreen),
      matching: find.byType(RawImage),
    );
    ui.Image? currentFrame() =>
        tester.widgetList<RawImage>(image).firstOrNull?.image;
    Future<void> until(bool Function() check, {required bool pump}) async {
      final clock = Stopwatch()..start();
      while (!check() && clock.elapsed < const Duration(seconds: 4)) {
        if (pump) {
          await tester.pump(const Duration(milliseconds: 20));
        } else {
          await Future<void>.delayed(const Duration(milliseconds: 20));
        }
      }
    }

    binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pumpWidget(
      ProviderScope(
        child: MaterialApp(
          home: PlayerScreen(
            gameId: 'click-on-resume',
            projectPath: project.path,
            source: GameSource.directory,
            engine: GameEngineKind.renpy,
            translationEnabled: false,
            translationPatchPath: '',
            environmentPatchEnabled: false,
            addedAt: DateTime(2026),
          ),
        ),
      ),
    );
    try {
      await until(() => currentFrame() != null, pump: true);
      final previousFrame = currentFrame();
      expect(previousFrame, isNotNull);
      binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      await until(marker('paused').existsSync, pump: false);
      expect(marker('paused').existsSync(), isTrue);
      binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      // The child asks for a translation after writing the new frame.
      await until(marker('resume-frame-received').existsSync, pump: false);
      expect(marker('resume-frame-received').existsSync(), isTrue);
      expect(currentFrame(), same(previousFrame));
      await tester.tap(image.first, kind: ui.PointerDeviceKind.mouse);

      await until(() => currentFrame() != previousFrame, pump: true);
      expect(currentFrame(), isNot(same(previousFrame)));
      await tester.tap(image.first, kind: ui.PointerDeviceKind.mouse);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyB);
      await until(marker('input-drained').existsSync, pump: false);
      expect(marker('input-drained').existsSync(), isTrue);
      expect(marker('clicks').readAsLinesSync(), ['click']);

      final center = tester.getCenter(image.first);
      final first = await tester.startGesture(center);
      final second = await tester.startGesture(center + const Offset(8, 0));
      marker('paused').deleteSync();
      marker('input-drained').deleteSync();
      binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      await until(marker('paused').existsSync, pump: false);
      expect(marker('paused').existsSync(), isTrue);
      final pausedFrame = currentFrame();
      binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await until(() => currentFrame() != pausedFrame, pump: true);
      expect(currentFrame(), isNot(same(pausedFrame)));
      await tester.pump();
      await second.up();
      await first.up();
      await tester.sendKeyEvent(LogicalKeyboardKey.keyB);
      await until(marker('input-drained').existsSync, pump: false);
      expect(marker('input-drained').existsSync(), isTrue);
      expect(marker('right-clicks').existsSync(), isFalse);

      final nextFirst = await tester.startGesture(center);
      final nextSecond = await tester.startGesture(center + const Offset(8, 0));
      await nextSecond.up();
      await nextFirst.up();
      await until(marker('right-clicks').existsSync, pump: false);
      expect(marker('right-clicks').readAsLinesSync(), ['right click']);

      marker('record-pointer').createSync();
      final journal = marker('pointer-events');
      Future<List<String>> pointerEvents() async {
        final drained = marker('input-drained');
        if (drained.existsSync()) drained.deleteSync();
        await tester.sendKeyEvent(LogicalKeyboardKey.keyB);
        await until(drained.existsSync, pump: false);
        expect(drained.existsSync(), isTrue);
        if (!journal.existsSync()) return [];
        final records = [
          for (final line in journal.readAsLinesSync())
            jsonDecode(line) as Map<String, Object?>,
        ];
        journal.deleteSync();
        return [
          for (final record in records)
            if (record['type'] == 'button')
              '${record['button']}:${record['down'] == true ? 'down' : 'up'}'
            else
              record['type']! as String,
        ];
      }

      await tester.tapAt(center, kind: ui.PointerDeviceKind.touch);
      expect(await pointerEvents(), ['1:down', '1:up']);

      final cancelled = await tester.startGesture(center);
      await cancelled.cancel();
      expect(await pointerEvents(), ['1:down', 'cancel-touch']);

      final gestureFirst = await tester.startGesture(center);
      final gestureSecond = await tester.startGesture(
        center + const Offset(8, 0),
      );
      await gestureSecond.up();
      await gestureFirst.up();
      expect(await pointerEvents(), [
        '1:down',
        'cancel-touch',
        '3:down',
        '3:up',
      ]);

      final mouse = await tester.startGesture(
        center,
        kind: ui.PointerDeviceKind.mouse,
      );
      final competingTouch = await tester.startGesture(
        center + const Offset(8, 0),
      );
      await competingTouch.cancel();
      await mouse.up();
      expect((await pointerEvents()).where((event) => event != 'move'), [
        '1:down',
        '1:up',
      ]);

      final touch = await tester.startGesture(center);
      await tester.tapAt(
        center + const Offset(8, 0),
        kind: ui.PointerDeviceKind.mouse,
      );
      await touch.up();
      expect(await pointerEvents(), ['1:down', '1:up']);

      final old = await tester.startGesture(center);
      marker('paused').deleteSync();
      binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      await until(marker('paused').existsSync, pump: false);
      expect(marker('paused').existsSync(), isTrue);
      final beforeResume = currentFrame();
      binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await until(() => currentFrame() != beforeResume, pump: true);
      expect(currentFrame(), isNot(same(beforeResume)));
      await tester.pump();
      await pointerEvents();

      final owner = await tester.startGesture(center + const Offset(8, 0));
      await old.moveBy(const Offset(4, 0));
      await old.up();
      await owner.moveBy(const Offset(3, 0));
      await owner.up();
      expect(await pointerEvents(), ['1:down', 'move', '1:up']);
    } finally {
      binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await binding.handleRequestAppExit();
      await tester.pumpWidget(const SizedBox.shrink());
    }
  }, skip: !Platform.isMacOS && !Platform.isLinux);

  testWidgets('Ren’Py can return home while waiting for its first image', (
    tester,
  ) async {
    final root = await _prepareSdk(binding);
    final project = Directory.fromUri(root.uri.resolve('loading/'));
    File.fromUri(
      project.uri.resolve('game/script.rpy'),
    ).createSync(recursive: true);
    File marker(String name) => File.fromUri(project.uri.resolve(name));
    marker('hold-startup').createSync();
    final game = GameEntry(
      id: 'loading',
      name: 'Loading game',
      path: project.path,
      source: GameSource.directory,
      engine: GameEngineKind.renpy,
      addedAt: DateTime(2026),
    );
    binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pumpWidget(const ProviderScope(child: Ps5ShellApp()));
    final scope = find.byType(Ps5GameSessionScope);
    Ps5GameSessionScope sessions() => tester.widget<Ps5GameSessionScope>(scope);
    try {
      sessions().activate(game);
      final deadline = Stopwatch()..start();
      while (!marker('starting').existsSync() &&
          deadline.elapsed < const Duration(seconds: 4)) {
        await tester.pump(const Duration(milliseconds: 20));
      }
      expect(marker('starting').existsSync(), isTrue);
      expect(sessions().activeSessionId, game.id);

      final menu = find.byType(Ps5PlayerMenu);
      for (var attempt = 0; attempt < 2; attempt++) {
        await tester.sendKeyEvent(LogicalKeyboardKey.gameButtonStart);
        await tester.pump();
        expect(menu, findsOneWidget);
        if (attempt == 0) {
          await tester.sendKeyEvent(LogicalKeyboardKey.gameButtonStart);
          await tester.pump();
          expect(menu, findsNothing);
        }
      }
      await tester.tap(find.byKey(const ValueKey('ps5-player-action-home')));
      await tester.pump();
      expect(sessions().activeSessionId, isNull);
      expect(sessions().contains(game.id), isTrue);
    } finally {
      marker('fail-startup').createSync();
      await binding.handleRequestAppExit();
      await tester.pumpWidget(const SizedBox.shrink());
    }
  }, skip: !Platform.isMacOS && !Platform.isLinux);

  testWidgets('app exit blocks the first Ren’Py child until it is cancelled', (
    tester,
  ) async {
    final root = await _prepareSdk(binding);
    final project = Directory.fromUri(root.uri.resolve('late/'));
    File.fromUri(
      project.uri.resolve('game/script.rpy'),
    ).createSync(recursive: true);
    File.fromUri(project.uri.resolve('resident')).createSync();

    Widget player() => PlayerScreen(
      gameId: 'late-launch',
      projectPath: project.path,
      source: GameSource.directory,
      engine: GameEngineKind.renpy,
      translationEnabled: false,
      translationPatchPath: '',
      environmentPatchEnabled: false,
      addedAt: DateTime(2026),
    );

    final observer = _HeldExitObserver();
    binding.addObserver(observer);
    final launch = Completer<void>();
    binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pumpWidget(
      ProviderScope(
        child: MaterialApp(
          home: FutureBuilder<void>(
            future: launch.future,
            builder: (_, snapshot) =>
                snapshot.connectionState == ConnectionState.done
                ? player()
                : const SizedBox.shrink(),
          ),
        ),
      ),
    );

    final exit = binding.handleRequestAppExit();
    final blocked = find.text('引擎初始化失败（Ren’Py）');
    bool hasFrame() => tester
        .widgetList<RawImage>(find.byType(RawImage))
        .any((image) => image.image != null);
    Future<void> until(bool Function() check) async {
      final clock = Stopwatch()..start();
      while (!check() && clock.elapsed < const Duration(seconds: 3)) {
        await tester.pump(const Duration(milliseconds: 20));
      }
    }

    try {
      await observer.entered.future.timeout(const Duration(seconds: 2));
      launch.complete();
      await until(() => blocked.evaluate().isNotEmpty || hasFrame());
      expect(blocked, findsOneWidget);
      expect(hasFrame(), isFalse);
      final started = File.fromUri(project.uri.resolve('started'));
      expect(started.existsSync(), isFalse);

      observer.release.complete();
      expect(await exit, ui.AppExitResponse.cancel);
      final retry = RenpyEngineRuntime();
      addTearDown(retry.close);
      await retry.initialize();
      expect(retry.isInitialized, isTrue);
      final bytes = await retry.prepareProject(
        projectPath: project.path,
        isArchive: false,
        environmentPatchEnabled: false,
        platform: 'TEST',
      );
      expect(await retry.loadProjectBytes(bytes!), isTrue);
      expect(started.existsSync(), isTrue);
    } finally {
      if (!observer.release.isCompleted) observer.release.complete();
      await exit;
      binding.removeObserver(observer);
      await binding.handleRequestAppExit();
      await tester.pumpWidget(const SizedBox.shrink());
    }
  }, skip: !Platform.isMacOS && !Platform.isLinux);

  for (final response in ui.AppExitResponse.values) {
    test(
      'Ren’Py waits for a pending exit decision before launch (${response.name})',
      () async {
        final root = await _prepareSdk(binding);
        final project = Directory.fromUri(root.uri.resolve('resolving/'));
        File.fromUri(
          project.uri.resolve('game/script.rpy'),
        ).createSync(recursive: true);
        final started = File.fromUri(project.uri.resolve('started'));
        final runtime = RenpyEngineRuntime();
        addTearDown(runtime.close);
        final bytes = await runtime.prepareProject(
          projectPath: project.path,
          isArchive: false,
          environmentPatchEnabled: false,
          platform: 'TEST',
        );
        final listing = _HeldProjectListing(project);
        final ioZone = Zone.current;
        final loading = IOOverrides.runZoned(
          () => runtime.loadProjectBytes(bytes!),
          createDirectory: (path) => path == project.path
              ? listing
              : ioZone.run(() => Directory(path)),
        );
        final observer = _HeldExitObserver(response);
        binding.addObserver(observer);
        Future<ui.AppExitResponse>? exit;
        try {
          await listing.entered.future.timeout(const Duration(seconds: 2));
          exit = binding.handleRequestAppExit();
          await observer.entered.future.timeout(const Duration(seconds: 2));
          listing.release.complete();
          await expectLater(
            loading.timeout(const Duration(milliseconds: 500)),
            throwsA(isA<TimeoutException>()),
          );
          expect(started.existsSync(), isFalse);
          observer.release.complete();
          expect(await exit.timeout(const Duration(seconds: 3)), response);
          final cancelled = response == ui.AppExitResponse.cancel;
          expect(await loading.timeout(const Duration(seconds: 3)), cancelled);
          expect(started.existsSync(), cancelled);
        } finally {
          if (!listing.release.isCompleted) listing.release.complete();
          if (!observer.release.isCompleted) observer.release.complete();
          binding.removeObserver(observer);
          await exit;
        }
      },
      skip: !Platform.isMacOS && !Platform.isLinux,
    );
  }

  testWidgets('cancelled exit keeps Ren’Py sessions', (tester) async {
    final root = await _prepareSdk(binding);
    GameEntry resident(String id) {
      final project = Directory.fromUri(root.uri.resolve('$id/'));
      File.fromUri(
        project.uri.resolve('game/script.rpy'),
      ).createSync(recursive: true);
      File.fromUri(project.uri.resolve('resident')).createSync();
      File.fromUri(project.uri.resolve('hold-quit')).createSync();
      return GameEntry(
        id: id,
        name: id,
        path: project.path,
        source: GameSource.directory,
        engine: GameEngineKind.renpy,
        addedAt: DateTime(2026),
      );
    }

    File marker(GameEntry game, String name) => File('${game.path}/$name');
    Future<void> until(
      bool Function() check,
      String reason, {
      Duration timeout = const Duration(seconds: 4),
    }) async {
      final clock = Stopwatch()..start();
      while (!check() && clock.elapsed < timeout) {
        await tester.pump(const Duration(milliseconds: 20));
      }
      expect(check(), isTrue, reason: reason);
    }

    final outgoing = resident('outgoing');
    final active = resident('active');
    final detached = resident('detached');
    binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pumpWidget(const ProviderScope(child: Ps5ShellApp()));
    final scope = find.byType(Ps5GameSessionScope);
    Future<void> activate(GameEntry game) async {
      tester.widget<Ps5GameSessionScope>(scope).activate(game);
      await tester.pump();
      await until(
        () => find
            .descendant(
              of: find.byType(PlayerScreen),
              matching: find.byType(RawImage),
            )
            .evaluate()
            .any((element) => (element.widget as RawImage).image != null),
        '${game.id} presented its first frame',
      );
    }

    Future<ui.AppExitResponse>? exit;
    try {
      await activate(outgoing);
      await activate(active);
      expect(marker(outgoing, 'paused').existsSync(), isTrue);

      final observer = _HeldExitObserver();
      binding.addObserver(observer);
      try {
        exit = binding.handleRequestAppExit();
        observer.release.complete();
        expect(await exit, ui.AppExitResponse.cancel);
        expect(marker(outgoing, 'quit-requested').existsSync(), isFalse);
        expect(marker(active, 'quit-requested').existsSync(), isFalse);
        await tester.sendKeyEvent(LogicalKeyboardKey.keyB);
        await until(
          marker(active, 'input-drained').existsSync,
          'the active game still receives input after cancellation',
        );
      } finally {
        binding.removeObserver(observer);
      }

      var exitReady = false;
      exit = binding.handleRequestAppExit().then((response) {
        exitReady = true;
        return response;
      });
      await until(
        () =>
            marker(outgoing, 'quit-requested').existsSync() &&
            marker(active, 'quit-requested').existsSync(),
        'both children receive quit while the older child is still closing',
        timeout: const Duration(milliseconds: 1200),
      );
      expect(exitReady, isFalse);
      marker(outgoing, 'hold-quit').deleteSync();
      await until(
        () => marker(outgoing, 'quit-finished').existsSync(),
        'older child closed',
      );
      expect(exitReady, isFalse, reason: 'the active child is still closing');
      marker(active, 'hold-quit').deleteSync();
      expect(await exit, ui.AppExitResponse.exit);
      expect(marker(active, 'quit-finished').existsSync(), isTrue);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpWidget(const ProviderScope(child: Ps5ShellApp()));
      await activate(detached);
      await tester.pumpWidget(const SizedBox.shrink());
      await until(
        () => marker(detached, 'quit-requested').existsSync(),
        'closing the player requests quit',
      );
      exitReady = false;
      exit = binding.handleRequestAppExit().then((response) {
        exitReady = true;
        return response;
      });
      await tester.pump(const Duration(milliseconds: 100));
      expect(exitReady, isFalse, reason: 'the detached child is still closing');
      marker(detached, 'hold-quit').deleteSync();
      expect(await exit, ui.AppExitResponse.exit);
      expect(marker(detached, 'quit-finished').existsSync(), isTrue);
    } finally {
      for (final game in [outgoing, active, detached]) {
        final hold = marker(game, 'hold-quit');
        if (hold.existsSync()) hold.deleteSync();
      }
      await exit;
      await binding.handleRequestAppExit();
      await tester.pumpWidget(const SizedBox.shrink());
    }
  }, skip: !Platform.isMacOS && !Platform.isLinux);

  testWidgets('Ren’Py ends the right session when its child exits', (
    tester,
  ) async {
    final root = await _prepareSdk(binding);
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

final class _RenpyExitTestBinding extends LiveTestWidgetsFlutterBinding
    with RenpyAppExitBinding {}

final class _HeldProjectListing extends Fake implements Directory {
  _HeldProjectListing(this.directory);

  final Directory directory;
  final entered = Completer<void>();
  final release = Completer<void>();

  @override
  Directory get absolute => this;

  @override
  String get path => directory.path;

  @override
  Stream<FileSystemEntity> list({
    bool recursive = false,
    bool followLinks = true,
  }) async* {
    entered.complete();
    await release.future;
    yield* directory.list(recursive: recursive, followLinks: followLinks);
  }
}

final class _HeldExitObserver with WidgetsBindingObserver {
  _HeldExitObserver([this.response = ui.AppExitResponse.cancel]);

  final ui.AppExitResponse response;
  final entered = Completer<void>();
  final release = Completer<void>();

  @override
  Future<ui.AppExitResponse> didRequestAppExit() async {
    entered.complete();
    await release.future;
    return response;
  }
}

Future<Directory> _prepareSdk(LiveTestWidgetsFlutterBinding binding) async {
  final root = Directory.systemTemp.createTempSync('art3m1s-renpy-exit-');
  addTearDown(() => root.deleteSync(recursive: true));
  final support = Directory.fromUri(root.uri.resolve('support/'))..createSync();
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
  // ignore: invalid_use_of_visible_for_testing_member
  SharedPreferences.setMockInitialValues({
    'renpy_sdk_path': launcher.parent.path,
  });
  return root;
}
