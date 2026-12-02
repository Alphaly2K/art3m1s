import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:art3m1s/controllers/ps5_game_sessions.dart';
import 'package:art3m1s/engine/backends/renpy/renpy_engine_runtime.dart';
import 'package:art3m1s/engine/engine_runtime.dart';
import 'package:art3m1s/models/game_engine.dart';
import 'package:art3m1s/models/game_entry.dart';
import 'package:art3m1s/screens/player_screen.dart';
import 'package:art3m1s/services/logger.dart';
import 'package:art3m1s/shell/ps5_shell.dart';
import 'package:art3m1s/widgets/ps5_player_menu.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _fixture = r'''
define config.screen_width = 320
define config.screen_height = 180
define config.save_directory = None
define config.sound_buffer_size = 1024
init python:
    import os
    import threading
    import time
    from pygame import KEYDOWN, KEYUP, K_b, MOUSEBUTTONDOWN, MOUSEBUTTONUP
    def record(event):
        with open(os.path.join(config.basedir, 'events.txt'), 'a') as output:
            output.write(event + '\n')
    def record_music_position(event):
        position = renpy.music.get_pos(channel='music')
        if position is not None and position >= 0:
            record(event + ' ' + str(round(position * 1000)))
    # Periodic callbacks may run well before pause or after resuming.
    def record_host_pause(pause=renpy.audio.audio.pause_all):
        pause()
        record_music_position('audio-paused')
    def record_host_resume(resume=renpy.audio.audio.unpause_all):
        record_music_position('audio-resuming')
        resume()
    def resume_script_music():
        record_music_position('audio-resuming')
        renpy.music.set_pause(False)
    renpy.audio.audio.pause_all = record_host_pause
    renpy.audio.audio.unpause_all = record_host_resume
    def tick():
        hold = os.path.join(config.basedir, 'hold-for-quit')
        if os.path.exists(hold):
            os.unlink(hold)
            record('holding for quit')
            deadline = time.monotonic() + 4
            while time.monotonic() < deadline:
                if all(thread.name != 'art3m1s-input' for thread in threading.enumerate()):
                    record('quit received while held')
                    break
                time.sleep(0.01)
        record('tick')
        record('skipping' if renpy.is_skipping() else 'not skipping')
        record_music_position('audio')
        if renpy.music.get_pause(channel='music'):
            get_state = getattr(renpy.music, 'get_state', None)
            record('script pause ' + (get_state(channel='music') if get_state else 'unreported'))
    config.periodic_callbacks.append(tick)
    config.quit_callbacks.append(lambda: record('quit'))
    class InputProbe(renpy.Displayable):
        def render(self, width, height, st, at):
            return renpy.Render(320, 180)
        def event(self, event, x, y, st):
            if event.type in (KEYDOWN, KEYUP) and event.key == K_b:
                record('b down' if event.type == KEYDOWN else 'b up')
            if event.type in (MOUSEBUTTONDOWN, MOUSEBUTTONUP) and event.button == 1:
                record('mouse down' if event.type == MOUSEBUTTONDOWN else 'mouse up')
screen probe():
    add InputProbe()
    button:
        xpos 0
        ypos 72
        xysize (48, 36)
        background Solid('#444444')
        hover_background Solid('#888888')
        action Function(record, 'edge clicked')
        hovered Function(record, 'edge hovered')
        unhovered Function(record, 'edge unhovered')
    key 'K_a' action Function(record, 'key')
    key 'K_p' action Function(renpy.music.set_pause, True)
    key 'K_u' action Function(resume_script_music)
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

final class _RenpySessionTestBinding extends LiveTestWidgetsFlutterBinding
    with RenpyAppExitBinding {}

void main() {
  final binding = _RenpySessionTestBinding();
  test(
    'Ren’Py drops queued gameplay input when Host closes the game',
    () async {
      final sdk = Platform.environment['RENPY_TEST_SDK'];
      if (sdk == null || sdk.isEmpty) {
        throw StateError('Set RENPY_TEST_SDK to a native Ren’Py 8 SDK root.');
      }
      final project = Directory.systemTemp.createTempSync(
        'art3m1s-renpy-quit-',
      );
      addTearDown(() => project.deleteSync(recursive: true));
      File.fromUri(project.uri.resolve('game/script.rpy'))
        ..createSync(recursive: true)
        ..writeAsStringSync(_fixture);
      File.fromUri(
        project.uri.resolve('game/session.wav'),
      ).writeAsBytesSync(_sessionAudio());
      // ignore: invalid_use_of_visible_for_testing_member
      SharedPreferences.setMockInitialValues({
        RenpyEngineRuntime.sdkPreferenceKey: sdk,
      });
      final runtime = RenpyEngineRuntime();
      addTearDown(runtime.close);
      await runtime.prepareProject(
        projectPath: project.path,
        isArchive: false,
        environmentPatchEnabled: false,
        platform: 'TEST',
      );
      expect(await runtime.loadProjectBytes(Uint8List(0)), isTrue);
      final journal = File.fromUri(project.uri.resolve('events.txt'));
      List<String> events() =>
          journal.existsSync() ? journal.readAsLinesSync() : [];
      Future<void> waitFor(String event) async {
        final timer = Stopwatch()..start();
        while (!events().contains(event) &&
            timer.elapsed < const Duration(seconds: 6)) {
          runtime.advanceAndRender(16);
          await Future<void>.delayed(const Duration(milliseconds: 20));
        }
        expect(events(), contains(event));
      }

      await waitFor('start');
      runtime.feedKey(65, true);
      runtime.feedKey(65, false);
      await waitFor('key');
      File.fromUri(project.uri.resolve('hold-for-quit')).createSync();
      await waitFor('holding for quit');
      expect(runtime.isAcceptingInput, isTrue);
      runtime.feedKey(66, true);
      runtime.feedKey(66, false);
      await runtime.close();
      expect(
        events(),
        containsAllInOrder(['quit received while held', 'quit']),
      );
      expect(events(), isNot(contains('b down')));
    },
    skip: !Platform.isMacOS && !Platform.isLinux,
  );

  test('Ren’Py resumes a movie at the paused frame', () async {
    final sdk = Platform.environment['RENPY_TEST_SDK'];
    if (sdk == null || sdk.isEmpty) {
      throw StateError('Set RENPY_TEST_SDK to a native Ren’Py 8 SDK root.');
    }
    final project = Directory.systemTemp.createTempSync('art3m1s-renpy-movie-');
    addTearDown(() => project.deleteSync(recursive: true));
    final game = Directory.fromUri(project.uri.resolve('game/'))..createSync();
    File.fromUri(game.uri.resolve('script.rpy')).writeAsStringSync('''
define config.screen_width = 128
define config.screen_height = 72
define config.save_directory = None
image probe = Movie(play='probe.webm', loop=False)
screen probe_view():
    add 'probe'
label start:
    scene expression Solid('#000000')
    call screen probe_view
''');
    // The clip's gray level rises by 20 per second, with a continuous tone.
    File(
      'tool/integration_tests/fixtures/renpy_pause.webm',
    ).copySync(game.uri.resolve('probe.webm').toFilePath());
    // ignore: invalid_use_of_visible_for_testing_member
    SharedPreferences.setMockInitialValues({
      RenpyEngineRuntime.sdkPreferenceKey: sdk,
    });
    final runtime = RenpyEngineRuntime();
    addTearDown(runtime.close);
    await runtime.prepareProject(
      projectPath: project.path,
      isArchive: false,
      environmentPatchEnabled: false,
      platform: 'TEST',
    );
    expect(await runtime.loadProjectBytes(Uint8List(0)), isTrue);

    Future<int> nextGray() async {
      final elapsed = Stopwatch()..start();
      while (elapsed.elapsed < const Duration(seconds: 5)) {
        final pixels = runtime.advanceAndRender(16);
        if (pixels != null) {
          final center =
              runtime.stageHeight ~/ 2 * runtime.stageWidth +
              runtime.stageWidth ~/ 2;
          return pixels[center * 4];
        }
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      throw StateError('Ren’Py did not provide a movie frame.');
    }

    final startup = Stopwatch()..start();
    var before = await nextGray();
    while (before < 24 && startup.elapsed < const Duration(seconds: 5)) {
      before = await nextGray();
    }
    expect(before, inInclusiveRange(24, 65));
    await runtime.setSessionState(EngineSessionState.frozen);
    await runtime.waitForPlaybackToStop();
    await Future<void>.delayed(const Duration(seconds: 3));
    await runtime.setSessionState(EngineSessionState.active);

    for (var i = 0; i < 9; i++) {
      final after = await nextGray();
      expect(after, inInclusiveRange(before - 3, before + 25));
      if (i == 8) expect(after, greaterThan(before));
      await Future<void>.delayed(const Duration(milliseconds: 55));
    }
  });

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
    await binding.setSurfaceSize(const Size(900, 450));
    addTearDown(() => binding.setSurfaceSize(null));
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

    List<int> audioPositions(GameEntry entry, [String event = 'audio']) => [
      for (final line in events(entry))
        if (line.startsWith('$event '))
          ?int.tryParse(line.substring(event.length + 1)),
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

    final gameImage = find
        .descendant(
          of: find.byType(PlayerScreen),
          matching: find.byType(RawImage),
        )
        .first;

    Future<TestGesture> holdControls(GameEntry entry) async {
      final mouseDowns = read(entry, 'mouse down');
      final keyDowns = read(entry, 'b down');
      final skipTicks = read(entry, 'skipping');
      final pointer = await tester.startGesture(
        tester.getCenter(gameImage),
        kind: PointerDeviceKind.mouse,
      );
      await tester.sendKeyDownEvent(LogicalKeyboardKey.keyB);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await until(
        () =>
            read(entry, 'mouse down') == mouseDowns + 1 &&
            read(entry, 'b down') == keyDowns + 1 &&
            read(entry, 'skipping') > skipTicks,
        '${entry.id} received the held controls and began skipping',
      );
      return pointer;
    }

    void synchronizeKey(
      PhysicalKeyboardKey physical,
      LogicalKeyboardKey logical,
    ) {
      for (final type in [ui.KeyEventType.down, ui.KeyEventType.up]) {
        tester.platformDispatcher.onKeyData!(
          ui.KeyData(
            timeStamp: Duration.zero,
            type: type,
            physical: physical.usbHidUsage,
            logical: logical.keyId,
            character: null,
            synthesized: true,
          ),
        );
      }
    }

    Future<void> inputBarrier(GameEntry entry) async {
      final presses = read(entry, 'key');
      await tester.sendKeyEvent(LogicalKeyboardKey.keyA);
      await until(
        () => read(entry, 'key') == presses + 1,
        '${entry.id} accepts new input',
      );
    }

    Future<({int count, int position, int resumeCount})> expectPaused(
      GameEntry entry,
    ) async {
      await passTime(200);
      final ticks = read(entry, 'tick');
      final positions = audioPositions(entry, 'audio-paused');
      expect(positions, isNotEmpty, reason: '${entry.id} did not pause audio');
      final paused = (
        count: audioPositions(entry).length,
        position: positions.last,
        resumeCount: audioPositions(entry, 'audio-resuming').length,
      );
      await passTime(360);
      expect(
        read(entry, 'tick'),
        ticks,
        reason: '${entry.id} advanced while paused',
      );
      return paused;
    }

    Future<void> expectAudioResumed(
      GameEntry entry,
      ({int count, int position, int resumeCount}) paused,
    ) async {
      List<int> resumingPositions() => audioPositions(entry, 'audio-resuming');
      await until(
        () => resumingPositions().length > paused.resumeCount,
        '${entry.id} resumes audio',
      );
      expect(
        resumingPositions()[paused.resumeCount],
        paused.position,
        reason: '${entry.id} audio changed position while paused',
      );
      await until(
        () => audioPositions(entry)
            .skip(paused.count)
            .any((position) => position >= paused.position + 150),
        '${entry.id} audio advances after resuming',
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
      await inputBarrier(one);

      final frameRect = tester.getRect(find.byType(RawImage).first);
      final edge = Offset(frameRect.left + 4, frameRect.center.dy);
      final margin = Offset(frameRect.left - 10, edge.dy);
      expect(margin.dx, greaterThan(0));
      final edgePointer = await tester.createGesture(
        kind: PointerDeviceKind.mouse,
      );
      await edgePointer.addPointer(location: margin);
      try {
        await edgePointer.moveTo(edge);
        await until(
          () => read(one, 'edge hovered') == 1,
          'edge button hovered',
        );
        await edgePointer.moveTo(margin);
        await until(
          () => read(one, 'edge unhovered') == 1,
          'moving into the letterbox cleared Ren’Py hover',
        );
        final releases = read(one, 'mouse up');
        await edgePointer.down(margin);
        await edgePointer.up();
        await inputBarrier(one);
        expect(read(one, 'edge clicked'), 0);
        expect(read(one, 'mouse up'), releases);
        await edgePointer.moveTo(edge);
        await until(() => read(one, 'edge hovered') == 2, 'pointer reentered');
        await edgePointer.moveTo(Offset(-1, edge.dy));
        await until(
          () => read(one, 'edge unhovered') == 2,
          'leaving the window cleared Ren’Py hover',
        );
        await edgePointer.moveTo(edge);
        await until(() => read(one, 'edge hovered') == 3, 'pointer reentered');
        binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
        await expectPaused(one);
        await edgePointer.moveTo(margin);
        binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
        await until(
          () => read(one, 'edge unhovered') == 3,
          'resuming with the pointer outside cleared hover',
        );
      } finally {
        await edgePointer.removePointer();
      }

      await menu();
      expect(find.byType(Ps5PlayerMenu), findsOneWidget);
      synchronizeKey(PhysicalKeyboardKey.escape, LogicalKeyboardKey.escape);
      await tester.pump();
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

      final heldBeforeSwitch = await holdControls(two);
      final idleBeforeSwitch = read(two, 'not skipping');
      activate(one);
      await tester.pump();
      final twoPaused = await expectPaused(two);
      expect(
        read(two, 'mouse up'),
        0,
        reason: 'switching games must not send mouse-up',
      );
      await tester.sendKeyUpEvent(LogicalKeyboardKey.keyB);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await expectAudioResumed(one, onePaused);
      expect(read(one, 'start'), 1);
      await inputBarrier(one);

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
      expect(read(two, 'not skipping'), greaterThan(idleBeforeSwitch));
      await heldBeforeSwitch.moveBy(const Offset(8, 0));
      await heldBeforeSwitch.up();
      await inputBarrier(two);
      expect(read(one, 'b up'), 0);
      expect(
        read(two, 'mouse down'),
        1,
        reason: 'resuming must not re-press the held mouse',
      );
      expect(read(two, 'mouse up'), 0);
      expect(read(two, 'b up'), 0);

      final heldBeforeBlur = await holdControls(two);
      final idleBeforeBlur = read(two, 'not skipping');
      binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      await tester.pump();
      final blurred = await expectPaused(two);
      binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await expectAudioResumed(two, blurred);
      expect(read(two, 'not skipping'), greaterThan(idleBeforeBlur));
      await heldBeforeBlur.moveBy(const Offset(8, 0));
      await heldBeforeBlur.up();
      await tester.sendKeyRepeatEvent(LogicalKeyboardKey.keyB);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.keyB);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await inputBarrier(two);
      expect(read(two, 'mouse down'), 2);
      expect(read(two, 'mouse up'), 0);
      expect(read(two, 'b down'), 2);
      expect(read(two, 'b up'), 0);

      synchronizeKey(PhysicalKeyboardKey.keyB, LogicalKeyboardKey.keyB);
      await inputBarrier(two);
      expect(read(two, 'b down'), 2);
      expect(read(two, 'b up'), 0);

      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
      synchronizeKey(PhysicalKeyboardKey.tab, LogicalKeyboardKey.tab);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pump();
      expect(find.byType(Ps5PlayerMenu), findsNothing);

      final freshPointer = await tester.startGesture(
        tester.getCenter(gameImage),
        kind: PointerDeviceKind.mouse,
      );
      await freshPointer.up();
      await tester.sendKeyEvent(LogicalKeyboardKey.keyB);
      await until(
        () => read(two, 'mouse up') == 1 && read(two, 'b up') == 1,
        'new mouse and key presses include their releases after resuming',
      );

      activate(one);
      await tester.pump();
      activate(two);
      await tester.pump();
      binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      activate(one);
      await tester.pump();
      final switchedWhileInactive = await expectPaused(one);
      final outgoing = await expectPaused(two);
      binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await expectAudioResumed(one, switchedWhileInactive);
      await inputBarrier(one);
      expect(audioPositions(two), hasLength(outgoing.count));

      List<String> scriptPauseStates() => [
        for (final line in events(one))
          if (line.startsWith('script pause ')) line.substring(13),
      ];
      await tester.sendKeyEvent(LogicalKeyboardKey.keyP);
      await until(
        () => scriptPauseStates().length >= 5,
        'the first game pauses its own audio track',
      );
      final scriptPausePosition = audioPositions(one).last;
      expect(scriptPauseStates().last, anyOf('unreported', 'paused'));
      activate(two);
      await tester.pump();
      await expectAudioResumed(two, outgoing);
      final scriptPauseCount = scriptPauseStates().length;
      activate(one);
      await tester.pump();
      await until(
        () => scriptPauseStates().length >= scriptPauseCount + 4,
        'the first game resumes with its audio track still paused by the script',
      );
      expect(audioPositions(one).last, scriptPausePosition);
      expect(
        scriptPauseStates().skip(scriptPauseCount),
        everyElement(anyOf('unreported', 'paused')),
      );
      final scriptPaused = (
        count: audioPositions(one).length,
        position: scriptPausePosition,
        resumeCount: audioPositions(one, 'audio-resuming').length,
      );
      await tester.sendKeyEvent(LogicalKeyboardKey.keyU);
      await expectAudioResumed(one, scriptPaused);
      expect(read(one, 'start'), 1);
      expect(read(two, 'start'), 1);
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
