import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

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
    def tick():
        record('tick')
        position = renpy.music.get_pos(channel='music')
        if position is not None and position >= 0:
            record('audio ' + str(round(position * 1000)))
    config.periodic_callbacks.append(tick)
    config.quit_callbacks.append(lambda: record('quit'))
screen probe():
    key 'K_a' action Function(record, 'key')
label start:
    $ record('start')
    scene expression Solid('#b6379e')
    play music 'session.wav' loop
    call screen probe
''';

// Silent PCM exercises the SDK's playback clock without needing game assets.
Uint8List _sessionAudio() {
  const sampleRate = 22050;
  const payloadSize = 30 * sampleRate * 2;
  final bytes = Uint8List(44 + payloadSize);
  final header = ByteData.sublistView(bytes);
  bytes.setRange(0, 4, ascii.encode('RIFF'));
  header.setUint32(4, bytes.length - 8, Endian.little);
  bytes.setRange(8, 16, ascii.encode('WAVEfmt '));
  header.setUint32(16, 16, Endian.little);
  header.setUint16(20, 1, Endian.little); // PCM format.
  header.setUint16(22, 1, Endian.little); // Mono.
  header.setUint32(24, sampleRate, Endian.little);
  header.setUint32(28, sampleRate * 2, Endian.little);
  header.setUint16(32, 2, Endian.little);
  header.setUint16(34, 16, Endian.little);
  bytes.setRange(36, 40, ascii.encode('data'));
  header.setUint32(40, payloadSize, Endian.little);
  return bytes;
}

void main() {
  final binding = LiveTestWidgetsFlutterBinding();
  testWidgets('Ren’Py stays resident through the menu and game switches', (
    tester,
  ) async {
    final sdk = Platform.environment['RENPY_TEST_SDK'];
    if (sdk == null || sdk.isEmpty) {
      throw StateError('Set RENPY_TEST_SDK to a native Ren’Py 8 SDK root.');
    }
    final sdkRoot = Directory(sdk).absolute;
    if (!File.fromUri(sdkRoot.uri.resolve('renpy.py')).existsSync()) {
      throw StateError(
        'RENPY_TEST_SDK must point to the directory containing renpy.py.',
      );
    }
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
    SharedPreferences.setMockInitialValues({'renpy_sdk_path': sdkRoot.path});
    final audio = _sessionAudio();

    GameEntry createGame(String id) {
      final directory = Directory.fromUri(root.uri.resolve('$id/game/'));
      directory.createSync(recursive: true);
      File.fromUri(
        directory.uri.resolve('script.rpy'),
      ).writeAsStringSync(_fixture);
      File.fromUri(
        directory.uri.resolve('session.wav'),
      ).writeAsBytesSync(audio);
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
    List<String> events(GameEntry entry) {
      final file = File.fromUri(
        Directory(entry.path).uri.resolve('events.txt'),
      );
      return file.existsSync() ? file.readAsLinesSync() : const [];
    }

    int read(GameEntry entry, String event) =>
        events(entry).where((line) => line == event).length;

    List<int> audioPositions(GameEntry entry) => [
      for (final line in events(entry))
        if (line.startsWith('audio ')) ?int.tryParse(line.substring(6)),
    ];

    bool isPlaying(GameEntry entry) =>
        read(entry, 'start') == 1 &&
        (audioPositions(entry).lastOrNull ?? 0) >= 300;

    String diagnostics() => [
      'lifecycle=${binding.lifecycleState}',
      for (final entry in [one, two]) ...[
        '${entry.id}: starts=${read(entry, 'start')} ticks=${read(entry, 'tick')} audio=${audioPositions(entry).lastOrNull}ms quits=${read(entry, 'quit')}',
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

    Future<({int count, int position})> expectPaused(GameEntry entry) async {
      await passTime(200);
      final ticks = read(entry, 'tick');
      final positions = audioPositions(entry);
      expect(positions, isNotEmpty, reason: '${entry.id} did not play audio');
      await passTime(360);
      expect(
        read(entry, 'tick'),
        ticks,
        reason: '${entry.id} advanced while paused',
      );
      return (count: positions.length, position: positions.last);
    }

    Future<void> expectAudioResumed(
      GameEntry entry,
      ({int count, int position}) paused,
    ) async {
      List<int> afterResume() =>
          audioPositions(entry).skip(paused.count).toList();
      await until(
        () => (afterResume().lastOrNull ?? 0) >= paused.position + 150,
        '${entry.id} audio advances after resuming',
      );
      expect(
        afterResume().first,
        inInclusiveRange(paused.position, paused.position + 300),
        reason: '${entry.id} audio should continue from its paused position',
      );
    }

    binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pumpWidget(const ProviderScope(child: Ps5ShellApp()));
    try {
      activate(one);
      await tester.pump();
      await until(() => isPlaying(one), 'first Ren’Py session startup');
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
      await until(() => isPlaying(two), 'second Ren’Py session startup');
      final onePaused = await expectPaused(one);

      activate(one);
      await tester.pump();
      final twoPaused = await expectPaused(two);
      await expectAudioResumed(one, onePaused);
      expect(read(one, 'start'), 1);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyA);
      await until(() => read(one, 'key') == 2, 'resumed session key');

      await menu();
      binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      tester.widget<Ps5PlayerMenu>(find.byType(Ps5PlayerMenu)).onResume();
      await tester.pump();
      final oneBackgrounded = await expectPaused(one);
      binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await expectAudioResumed(one, oneBackgrounded);
      await expectPaused(two);

      activate(two);
      await tester.pump();
      await expectAudioResumed(two, twoPaused);
      expect(read(two, 'start'), 1);
      await expectPaused(one);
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
