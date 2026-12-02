import 'dart:async';
import 'dart:io';

import 'package:art3m1s/controllers/library_actions.dart';
import 'package:art3m1s/controllers/ps5_game_sessions.dart';
import 'package:art3m1s/models/game_engine.dart';
import 'package:art3m1s/models/game_entry.dart';
import 'package:art3m1s/models/translation_settings.dart';
import 'package:art3m1s/providers/library_provider.dart';
import 'package:art3m1s/providers/settings_provider.dart';
import 'package:art3m1s/screens/player_screen.dart';
import 'package:art3m1s/services/storage_service.dart';
import 'package:art3m1s/shell/ps5_shell.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _child = r'''#!/bin/sh
touch "$3/started"
while IFS= read -r command; do
    case "$command" in
        *'"type":"frame"'*) printf 'RNP1\001\000\000\000\001\000\000\000\377\000\000\377' ;;
        *'"suspended":true'*) printf 'RNS1\000\000\000\000\000\000\000\000' ;;
        *'"suspended":false'*) printf 'RNR1\000\000\000\000\000\000\000\000' ;;
        *'"type":"translation-mode","enabled":true'*) touch "$3/translation-enabled" ;;
        *'"type":"translation-mode","enabled":false'*) touch "$3/translation-disabled" ;;
        *'"type":"quit"'*) touch "$3/stopped"; exit 0 ;;
    esac
done
''';

void main() {
  final binding = LiveTestWidgetsFlutterBinding();
  testWidgets(
    'Rapid launches from the ordinary library start only one Ren’Py game',
    (tester) async {
      final root = Directory.systemTemp.createTempSync('art3m1s-renpy-launch-');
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

      await _configureFakeSdk(root, executable: true);

      GameEntry createProject(String name) {
        final project = root.uri.resolve('$name/');
        File.fromUri(
          project.resolve('game/script.rpy'),
        ).createSync(recursive: true);
        return GameEntry(
          name: name,
          path: Directory.fromUri(project).path,
          source: GameSource.directory,
          engine: GameEngineKind.renpy,
          translationEnabled: name == 'first',
          addedAt: DateTime(2026),
        );
      }

      final entries = [createProject('first'), createProject('second')];
      final storage = _HeldStorage();
      bool childMarked(GameEntry entry, String marker) =>
          File.fromUri(Directory(entry.path).uri.resolve(marker)).existsSync();
      Future<void> until(bool Function() check, String reason) async {
        final clock = Stopwatch()..start();
        while (!check() && clock.elapsed < const Duration(seconds: 3)) {
          await tester.pump(const Duration(milliseconds: 30));
        }
        expect(check(), isTrue, reason: reason);
      }

      binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pumpWidget(
        ProviderScope(
          overrides: [storageServiceProvider.overrideWithValue(storage)],
          child: MaterialApp(
            home: Consumer(
              builder: (context, ref, _) => Scaffold(
                body: Column(
                  children: [
                    for (final entry in entries)
                      TextButton(
                        onPressed: () =>
                            LibraryActions(context, ref).launch(entry),
                        child: Text('Play ${entry.name}'),
                      ),
                  ],
                ),
              ),
            ),
          ),
        ),
      );

      try {
        await tester.tap(find.text('Play first'));
        await storage.requested.future.timeout(const Duration(seconds: 3));
        await tester.tap(find.text('Play second'));
        storage.release.complete();
        await until(
          () => childMarked(entries.first, 'started'),
          'first Ren’Py child started',
        );
        await tester.pump(const Duration(milliseconds: 400));

        final players = find.byType(PlayerScreen, skipOffstage: false);
        expect(players, findsOneWidget);
        expect(childMarked(entries.last, 'started'), isFalse);

        final settings = ProviderScope.containerOf(
          tester.element(players),
        ).read(settingsProvider.notifier);
        await settings.setTranslation(
          const TranslationSettings(mode: TranslationMode.patch),
        );
        await until(
          () => childMarked(entries.first, 'translation-enabled'),
          'enabling translation reaches the running game',
        );
        await settings.setTranslation(const TranslationSettings());
        await until(
          () => childMarked(entries.first, 'translation-disabled'),
          'disabling translation reaches the running game',
        );
        expect(childMarked(entries.first, 'stopped'), isFalse);

        tester.state<NavigatorState>(find.byType(Navigator)).pop();
        await until(
          () =>
              players.evaluate().isEmpty &&
              childMarked(entries.first, 'stopped'),
          'first Ren’Py player and child closed',
        );
        await tester.tap(find.text('Play second'));
        await until(
          () => childMarked(entries.last, 'started'),
          'second Ren’Py child started after returning to the library',
        );
        expect(players, findsOneWidget);
      } finally {
        if (!storage.release.isCompleted) storage.release.complete();
        await tester.pumpWidget(const SizedBox.shrink());
        await until(
          () => entries.every(
            (entry) =>
                !childMarked(entry, 'started') || childMarked(entry, 'stopped'),
          ),
          'started Ren’Py children received quit',
        );
      }
    },
    skip: !Platform.isMacOS && !Platform.isLinux,
  );

  testWidgets(
    'Big screen keeps the latest Ren’Py launch when an earlier launch finishes late',
    (tester) async {
      final root = Directory.systemTemp.createTempSync('art3m1s-renpy-choice-');
      addTearDown(() => root.deleteSync(recursive: true));
      await _configureFakeSdk(root);

      GameEntry game(String name) {
        final uri = root.uri.resolve('$name/');
        File.fromUri(
          uri.resolve('game/script.rpy'),
        ).createSync(recursive: true);
        return GameEntry(
          name: name,
          path: Directory.fromUri(uri).path,
          source: GameSource.directory,
          engine: GameEngineKind.renpy,
          addedAt: DateTime(2026),
        );
      }

      final first = game('first');
      final second = game('second');
      final storage = _HeldStorage(heldPath: first.path);
      final activations = <String>[];
      final firstActivation = Completer<String>();
      await tester.pumpWidget(
        ProviderScope(
          overrides: [storageServiceProvider.overrideWithValue(storage)],
          child: MaterialApp(
            home: Ps5GameSessionScope(
              activeSessionId: null,
              sessionIds: const {},
              activate: (entry) {
                activations.add(entry.name);
                if (!firstActivation.isCompleted) {
                  firstActivation.complete(entry.name);
                }
              },
              child: Consumer(
                builder: (context, ref, _) => Scaffold(
                  body: Column(
                    children: [
                      for (final entry in [first, second])
                        TextButton(
                          onPressed: () =>
                              LibraryActions(context, ref).launch(entry),
                          child: Text('Play ${entry.name}'),
                        ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      );

      try {
        await tester.tap(find.text('Play first'));
        await storage.requested.future.timeout(const Duration(seconds: 3));
        await tester.tap(find.text('Play second'));
        expect(
          await firstActivation.future.timeout(const Duration(seconds: 3)),
          second.name,
        );
        storage.release.complete();
        await tester.pump();
        expect(activations, [second.name]);
      } finally {
        if (!storage.release.isCompleted) storage.release.complete();
        await tester.pumpWidget(const SizedBox.shrink());
      }
    },
    skip: !Platform.isMacOS && !Platform.isLinux,
  );

  testWidgets(
    'Big screen exit discards a delayed Ren’Py launch even if the window stays',
    (tester) async {
      final root = Directory.systemTemp.createTempSync('art3m1s-renpy-exit-');
      addTearDown(() => root.deleteSync(recursive: true));
      await _configureFakeSdk(root, executable: true);
      final support = Directory.fromUri(root.uri.resolve('support/'))
        ..createSync();
      File.fromUri(
        support.uri.resolve('.storage-layout-v2'),
      ).writeAsStringSync('2');
      const paths = MethodChannel('plugins.flutter.io/path_provider');
      final messenger = binding.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(paths, (_) async => support.path);
      addTearDown(() => messenger.setMockMethodCallHandler(paths, null));
      await binding.setSurfaceSize(const Size(1600, 1000));
      addTearDown(() => binding.setSurfaceSize(null));
      binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);

      final project = root.uri.resolve('game-project/');
      File.fromUri(
        project.resolve('game/script.rpy'),
      ).createSync(recursive: true);
      final entry = GameEntry(
        id: 'game-project',
        name: 'Ren’Py game',
        path: Directory.fromUri(project).path,
        source: GameSource.directory,
        engine: GameEngineKind.renpy,
        addedAt: DateTime(2026),
      );
      final storage = _HeldStorage(library: [entry]);
      final windowExit = Completer<bool>();
      var exitRequested = false;
      await tester.pumpWidget(
        ProviderScope(
          overrides: [storageServiceProvider.overrideWithValue(storage)],
          child: Ps5ShellApp(
            onExitBigScreen: () {
              exitRequested = true;
              return windowExit.future;
            },
          ),
        ),
      );
      await tester.pump(const Duration(milliseconds: 2100));

      final play = find.text('Play');
      final exit = find.byTooltip('退出大屏模式');
      final players = find.byType(PlayerScreen, skipOffstage: false);
      bool childMarked(String marker) =>
          File.fromUri(project.resolve(marker)).existsSync();
      Future<void> pumpUntil(bool Function() condition) async {
        final clock = Stopwatch()..start();
        while (!condition() && clock.elapsed < const Duration(seconds: 3)) {
          await tester.pump(const Duration(milliseconds: 30));
        }
        expect(condition(), isTrue);
      }

      try {
        await tester.tap(play);
        await storage.requested.future.timeout(const Duration(seconds: 3));
        await tester.tap(exit);
        expect(exitRequested, isTrue);
        storage.release.complete();
        await tester.pump();
        expect(players, findsNothing);

        windowExit.complete(false);
        await tester.pump();
        expect(exit, findsOneWidget);
        expect(players, findsNothing);

        await tester.tap(play);
        await pumpUntil(() => childMarked('started'));
        expect(players, findsOneWidget);
      } finally {
        if (!storage.release.isCompleted) storage.release.complete();
        if (!windowExit.isCompleted) windowExit.complete(false);
        await tester.pumpWidget(const SizedBox.shrink());
        await pumpUntil(
          () => !childMarked('started') || childMarked('stopped'),
        );
      }
    },
    skip: !Platform.isMacOS && !Platform.isLinux,
  );
}

Future<void> _configureFakeSdk(
  Directory root, {
  bool executable = false,
}) async {
  final sdk = root.uri.resolve('sdk/');
  File.fromUri(sdk.resolve('renpy.py')).createSync(recursive: true);
  for (final platform in ['mac-universal', 'linux-x86_64', 'linux-aarch64']) {
    final python = File.fromUri(sdk.resolve('lib/py3-$platform/python'))
      ..createSync(recursive: true);
    if (!executable) continue;
    python.writeAsStringSync(_child);
    final chmod = await Process.run('chmod', ['u+x', python.path]);
    expect(chmod.exitCode, 0, reason: '${chmod.stderr}');
  }
  // ignore: invalid_use_of_visible_for_testing_member
  SharedPreferences.setMockInitialValues({
    'renpy_sdk_path': Directory.fromUri(sdk).path,
  });
}

final class _HeldStorage extends Fake implements StorageService {
  _HeldStorage({this.heldPath, this.library = const []});

  final String? heldPath;
  final List<GameEntry> library;
  final requested = Completer<void>();
  final release = Completer<void>();

  @override
  List<GameEntry> getLibrary() => library;

  @override
  Future<void> updateLastPlayed(String path, {GameEngineKind? engine}) async {
    if (heldPath != null && path != heldPath) return;
    if (!requested.isCompleted) requested.complete();
    await release.future;
  }
}
