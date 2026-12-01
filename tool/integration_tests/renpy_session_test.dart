import 'dart:convert';
import 'dart:io';

import 'package:art3m1s/controllers/ps5_game_sessions.dart';
import 'package:art3m1s/models/game_engine.dart';
import 'package:art3m1s/models/game_entry.dart';
import 'package:art3m1s/screens/player_screen.dart';
import 'package:art3m1s/services/logger.dart';
import 'package:art3m1s/shell/ps5_shell.dart';
import 'package:art3m1s/widgets/ps5_player_menu.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _fixture = r'''
define config.screen_width = 320
define config.screen_height = 180
define config.save_directory = None
init python:
    import os
    def record(event):
        with open(os.path.join(config.basedir, 'events.txt'), 'a') as output:
            output.write(event + '\n')
    config.periodic_callbacks.append(lambda: record('tick'))
    config.quit_callbacks.append(lambda: record('quit'))
screen probe():
    key 'K_a' action Function(record, 'key')
label start:
    $ record('start')
    scene expression Solid('#b6379e')
    call screen probe
''';

void main() {
  final binding = LiveTestWidgetsFlutterBinding();
  testWidgets('Ren’Py stays resident through the menu and game switches', (
    tester,
  ) async {
    final sdk = Platform.environment['RENPY_TEST_SDK'];
    if (sdk == null) throw StateError('Set RENPY_TEST_SDK to a Ren’Py 8 SDK.');
    final root = Directory.systemTemp.createTempSync('art3m1s-renpy-test-');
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
    // ignore: invalid_use_of_visible_for_testing_member
    SharedPreferences.setMockInitialValues({'renpy_sdk_path': sdk});

    GameEntry createGame(String id) {
      final directory = Directory.fromUri(root.uri.resolve('$id/game/'));
      directory.createSync(recursive: true);
      File.fromUri(
        directory.uri.resolve('script.rpy'),
      ).writeAsStringSync(_fixture);
      return GameEntry(
        id: id,
        name: id,
        path: directory.parent.path,
        source: GameSource.directory,
        engine: GameEngineKind.renpy,
        addedAt: DateTime(2026),
      );
    }

    final one = createGame('one');
    final two = createGame('two');
    int read(GameEntry entry, String event) {
      final file = File('${entry.path}/events.txt');
      if (!file.existsSync()) return 0;
      return const LineSplitter()
          .convert(file.readAsStringSync())
          .where((line) => line == event)
          .length;
    }

    String diagnostics() => [
      'lifecycle=${binding.lifecycleState}',
      for (final entry in [one, two]) ...[
        '${entry.id}: starts=${read(entry, 'start')} ticks=${read(entry, 'tick')} quits=${read(entry, 'quit')}',
        for (final name in ['log.txt', 'traceback.txt'])
          if (File('${entry.path}/$name').existsSync())
            File('${entry.path}/$name').readAsStringSync(),
      ],
      for (final entry in Log.entries) entry.message,
    ].join('\n');

    Future<void> passTime(int milliseconds) =>
        tester.pump(Duration(milliseconds: milliseconds));

    Future<void> until(bool Function() done, String description) async {
      final clock = Stopwatch()..start();
      while (!done() && clock.elapsed < const Duration(seconds: 12)) {
        await passTime(30);
      }
      expect(done(), isTrue, reason: '$description\n${diagnostics()}');
    }

    final scope = find.byType(Ps5GameSessionScope);
    void activate(GameEntry entry) =>
        tester.widget<Ps5GameSessionScope>(scope).activate(entry);

    Future<void> menu() async {
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pump();
    }

    Future<void> expectPaused(GameEntry entry) async {
      await passTime(200);
      final ticks = read(entry, 'tick');
      await passTime(260);
      expect(
        read(entry, 'tick'),
        ticks,
        reason: '${entry.id} advanced while paused',
      );
    }

    binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pumpWidget(const ProviderScope(child: Ps5ShellApp()));
    try {
      activate(one);
      await tester.pump();
      await until(
        () => read(one, 'start') == 1 && read(one, 'tick') >= 10,
        'first Ren’Py session startup',
      );
      await until(
        () => find
            .byType(RawImage)
            .evaluate()
            .any((element) => (element.widget as RawImage).image != null),
        'first game frame',
      );
      await tester.sendKeyEvent(LogicalKeyboardKey.keyA);
      await until(() => read(one, 'key') == 1, 'first game key');

      await menu();
      expect(find.byType(Ps5PlayerMenu), findsOneWidget);
      await expectPaused(one);
      tester.widget<Ps5PlayerMenu>(find.byType(Ps5PlayerMenu)).onExit();
      await tester.pump();
      expect(find.byType(PlayerScreen), findsNothing);
      await expectPaused(one);

      activate(two);
      await tester.pump();
      await until(
        () => read(two, 'start') == 1 && read(two, 'tick') >= 10,
        'second Ren’Py session startup',
      );
      await expectPaused(one);

      activate(one);
      await tester.pump();
      final ticks = read(one, 'tick');
      await until(() => read(one, 'tick') > ticks, 'first session resumes');
      expect(read(one, 'start'), 1);
      await expectPaused(two);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyA);
      await until(() => read(one, 'key') == 2, 'resumed session key');

      await menu();
      binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      tester.widget<Ps5PlayerMenu>(find.byType(Ps5PlayerMenu)).onResume();
      await tester.pump();
      await expectPaused(one);
      binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      final afterBackground = read(one, 'tick');
      await until(
        () => read(one, 'tick') > afterBackground,
        'foreground resumes only the active session',
      );
      await expectPaused(two);
    } finally {
      await binding.handleRequestAppExit();
      await tester.pumpWidget(const SizedBox());
      await until(
        () =>
            (read(one, 'start') == 0 || read(one, 'quit') == 1) &&
            (read(two, 'start') == 0 || read(two, 'quit') == 1),
        'both Ren’Py sessions quit',
      );
    }
  });
}
