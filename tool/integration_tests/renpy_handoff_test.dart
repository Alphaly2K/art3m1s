import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:art3m1s/engine/backends/renpy/renpy_engine_runtime.dart';
import 'package:art3m1s/engine/engine_runtime.dart';
import 'package:art3m1s/services/text_translation_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _child = r'''#!/bin/sh
project=$3
check_inherited_pipes() (
    trap '' PIPE
    attempts=0
    while [ ! -e "$project/check-inherited-pipes" ] && [ "$attempts" -lt 150 ]; do
        attempts=$((attempts + 1))
        sleep 0.02
    done
    [ -e "$project/check-inherited-pipes" ] || exit 0
    if printf '%s\n' inherited-output; then touch "$project/stdout-open"; fi
    if printf '%s\n' inherited-error >&2; then touch "$project/stderr-open"; fi
    touch "$project/inherited-pipes-checked"
)
frame() {
    if [ -e "$project/green-frame" ]; then
        printf 'RNP1\001\000\000\000\001\000\000\000\000\377\000\377'
    else
        printf 'RNP1\001\000\000\000\001\000\000\000\377\000\000\377'
    fi
}
touch "$3/started"
if [ -e "$3/request-translation" ]; then
    printf 'RNT1\001\000\000\000\004\000\000\000line'
fi
while IFS= read -r command; do
    case "$command" in
        *'"type":"translation"'*) printf '%s\n' "$command" >> "$3/events" ;;
        *'"type":"frame"'*)
            if [ -e "$3/hold-first-frame" ]; then
                printf '%s\n' requested >> "$3/events"
            else
                frame
            fi
            ;;
        *'"suspended":true'*)
            printf '%s\n' pending >> "$3/events"
            if [ -e "$3/request-translation-on-handoff" ]; then
                printf 'RNT1\002\000\000\000\004\000\000\000late'
            fi
            while [ -e "$3/hold-pause" ]; do sleep 0.02; done
            if [ -e "$3/late-first-frame" ]; then
                rm "$3/hold-first-frame"
                frame
            fi
            printf '%s\n' paused >> "$3/events"
            printf 'RNS1\000\000\000\000\000\000\000\000'
            ;;
        *'"suspended":false'*)
            if [ -e "$3/drop-resume" ]; then
                printf '%s\n' resume-requested >> "$3/events"
                continue
            fi
            if [ -e "$3/hold-resume" ]; then
                printf '%s\n' resume-requested >> "$3/events"
                while [ -e "$3/hold-resume" ]; do sleep 0.02; done
            fi
            printf '%s\n' resumed >> "$3/events"
            printf 'RNR1\000\000\000\000\000\000\000\000'
            if [ -e "$3/request-translation-on-handoff" ]; then
                printf 'RNT1\003\000\000\000\005\000\000\000fresh'
            fi
            if [ -e "$3/hold-frame-after-resume" ]; then
                while [ -e "$3/hold-frame-after-resume" ]; do sleep 0.02; done
                frame
            elif [ -e "$3/hold-first-frame" ] && [ -e "$3/unblock-startup" ]; then
                frame
            fi
            ;;
        *'"type":"key"'*)
            if [ -e "$3/drop-output" ]; then
                exec 1>&-
                printf '%s\n' output-closed >> "$3/events"
            elif [ -e "$3/drop-input" ]; then
                trap 'printf "%s\n" terminated >> "$3/events"; exit 0' TERM
                exec 0<&-
                printf '%s\n' input-closed >> "$3/events"
                while [ -e "$3/drop-input" ]; do sleep 0.02; done
                exit 0
            fi
            if [ -e "$3/record-input" ]; then printf '%s\n' "$command" >> "$3/events"; fi
            ;;
        *'"type":"move"'*)
            if [ -e "$3/discard-move" ]; then
                printf '%s\n' discarded-move >> "$3/events"
            elif [ -e "$3/record-input" ]; then
                printf '%s\n' "$command" >> "$3/events"
            fi
            ;;
        *'"type":"button"'*|*'"type":"text"'*)
            if [ -e "$3/record-input" ]; then printf '%s\n' "$command" >> "$3/events"; fi
            ;;
        *'"type":"quit"'*)
            printf '%s\n' quitting >> "$3/events"
            while [ -e "$3/hold-quit" ]; do sleep 0.02; done
            if [ -e "$3/keep-output-open" ]; then check_inherited_pipes & fi
            exit 0
            ;;
    esac
done
''';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test('Ren’Py waits for a pause before the latest resume', () async {
    final fixture = await _fixture();
    final (:root, :prepare, :events, :until, :started) = fixture;
    final a = await prepare('a');
    final b = await prepare('b');
    final cancelled = await prepare('cancelled');
    expect(await a.loadProjectBytes(Uint8List(0)), isTrue);
    final holdA = File.fromUri(root.uri.resolve('a/hold-pause'))..createSync();
    final hold = File.fromUri(root.uri.resolve('b/hold-pause'))..createSync();
    try {
      await a.setSessionState(EngineSessionState.suspended);
      final loading = b.loadProjectBytes(Uint8List(0));
      final cancelledLoad = cancelled.loadProjectBytes(Uint8List(0));
      await until(() => events('a').contains('pending'));
      await Future<void>.delayed(const Duration(milliseconds: 160));
      expect(started('b'), isFalse);
      expect(started('cancelled'), isFalse);
      await cancelled.close().timeout(const Duration(seconds: 2));
      expect(await cancelledLoad, isFalse);
      holdA.deleteSync();
      expect(await loading, isTrue);
      expect(events('a'), ['pending', 'paused']);
      expect(started('cancelled'), isFalse);

      await b.setSessionState(EngineSessionState.suspended);
      await a.setSessionState(EngineSessionState.active);
      await until(() => events('b').contains('pending'));
      await Future<void>.delayed(const Duration(milliseconds: 160));
      expect(events('a'), isNot(contains('resumed')));

      b.setHostSuspended(true);
      await a.setSessionState(EngineSessionState.suspended);
      await b.setSessionState(EngineSessionState.active);
      hold.deleteSync();
      await until(() => events('b').contains('paused'));
      await Future<void>.delayed(const Duration(milliseconds: 160));
      expect(events('a'), isNot(contains('resumed')));
      expect(events('b'), isNot(contains('resumed')));

      b.setHostSuspended(false);
      await until(() => events('b').lastOrNull == 'resumed');
      expect(events('a'), ['pending', 'paused']);
    } finally {
      if (holdA.existsSync()) holdA.deleteSync();
      if (hold.existsSync()) hold.deleteSync();
    }
  }, skip: !Platform.isMacOS && !Platform.isLinux);
  test('Ren’Py waits for a closing active child before starting', () async {
    final (:root, :prepare, :events, :until, :started) = await _fixture();
    final outgoing = await prepare('a');
    final incoming = await prepare('b');
    expect(await outgoing.loadProjectBytes(Uint8List(0)), isTrue);
    final hold = File.fromUri(root.uri.resolve('a/hold-quit'))..createSync();
    final closing = outgoing.close();
    final loading = incoming.loadProjectBytes(Uint8List(0));
    try {
      await until(() => events('a').contains('quitting'));
      await Future<void>.delayed(const Duration(milliseconds: 160));
      expect(started('b'), isFalse);
    } finally {
      hold.deleteSync();
      await closing;
      await loading;
    }
    expect(await loading, isTrue);
  }, skip: !Platform.isMacOS && !Platform.isLinux);

  test(
    'A Ren’Py child that loses its frame pipe is retired before handoff',
    () async {
      final (:root, :prepare, :events, :until, :started) = await _fixture();
      final outgoing = await prepare('a');
      final incoming = await prepare('b');
      expect(await outgoing.loadProjectBytes(Uint8List(0)), isTrue);
      final hold = File.fromUri(root.uri.resolve('a/hold-quit'))..createSync();
      File.fromUri(root.uri.resolve('a/drop-output')).createSync();
      outgoing.feedKey(13, true);
      try {
        await until(() => events('a').contains('output-closed'));
        await until(() => events('a').contains('quitting'));
        final loading = incoming.loadProjectBytes(Uint8List(0));
        try {
          await Future<void>.delayed(const Duration(milliseconds: 160));
          expect(started('b'), isFalse);
        } finally {
          hold.deleteSync();
          expect(await loading.timeout(const Duration(seconds: 3)), isTrue);
        }
        await outgoing.exited.timeout(const Duration(seconds: 3));
      } finally {
        if (hold.existsSync()) hold.deleteSync();
      }
    },
    skip: !Platform.isMacOS && !Platform.isLinux,
  );

  test(
    'A Ren’Py child that loses its command pipe is retired before handoff',
    () async {
      final (:root, :prepare, :events, :until, :started) = await _fixture();
      final outgoing = await prepare('a');
      final incoming = await prepare('b');
      expect(await outgoing.loadProjectBytes(Uint8List(0)), isTrue);
      final dropInput = File.fromUri(root.uri.resolve('a/drop-input'))
        ..createSync();
      Future<bool>? loading;
      try {
        outgoing.feedKey(13, true);
        await until(() => events('a').contains('input-closed'));
        await outgoing.setSessionState(EngineSessionState.suspended);
        loading = incoming.loadProjectBytes(Uint8List(0));
        await Future<void>.delayed(const Duration(milliseconds: 160));
        expect(started('b'), isFalse);
        await until(() => events('a').contains('terminated'));
        await outgoing.exited.timeout(const Duration(seconds: 3));
        expect(await loading.timeout(const Duration(seconds: 3)), isTrue);
      } finally {
        dropInput.deleteSync();
        await loading;
      }
    },
    skip: !Platform.isMacOS && !Platform.isLinux,
  );

  test('A slow Ren’Py lookup does not delay switching or closing', () async {
    final fixture = await _fixture();
    final first = await fixture.prepare('a');
    final latest = await fixture.prepare('b');
    final directory = _DelayedListing(
      Directory.fromUri(fixture.root.uri.resolve('a/')),
    );
    final ioZone = Zone.current;
    final firstLoad = IOOverrides.runZoned(
      () => first.loadProjectBytes(Uint8List(0)),
      createDirectory: (path) => path == directory.path
          ? directory
          : ioZone.run(() => Directory(path)),
    );

    try {
      await directory.listening.future.timeout(const Duration(seconds: 3));
      await first.setSessionState(EngineSessionState.suspended);
      expect(
        await latest
            .loadProjectBytes(Uint8List(0))
            .timeout(const Duration(seconds: 3)),
        isTrue,
      );
      await first.close().timeout(const Duration(seconds: 1));
      expect(await firstLoad, isFalse);
      expect(fixture.started('a'), isFalse);
    } finally {
      directory.release.complete();
      await first.close();
    }
  }, skip: !Platform.isMacOS && !Platform.isLinux);

  test(
    'Ren’Py releases pending translation when its service changes',
    () async {
      final fixture = await _fixture();
      final runtime = await fixture.prepare('game');
      final service = _HeldTranslation();
      File.fromUri(
        fixture.root.uri.resolve('game/request-translation'),
      ).createSync();
      runtime.configureTranslation(service);
      expect(await runtime.loadProjectBytes(Uint8List(0)), isTrue);
      await service.requested.future.timeout(const Duration(seconds: 3));

      runtime.configureTranslation(null);
      await fixture.until(() => fixture.events('game').isNotEmpty);
      expect(fixture.events('game'), ['{"type":"translation","id":1}']);
    },
    skip: !Platform.isMacOS && !Platform.isLinux,
  );

  test('Ren’Py drops translations from the interrupted playback', () async {
    final (:root, :prepare, :events, :until, started: _) = await _fixture();
    final runtime = await prepare('game');
    final service = _HeldTranslation();
    for (final marker in [
      'request-translation',
      'request-translation-on-handoff',
    ]) {
      File.fromUri(root.uri.resolve('game/$marker')).createSync();
    }
    runtime.configureTranslation(service);
    expect(await runtime.loadProjectBytes(Uint8List(0)), isTrue);
    await service.requested.future.timeout(const Duration(seconds: 3));

    runtime.setHostSuspended(true);
    runtime.setHostSuspended(false);
    service.callbacks['line']!('Late reply');
    await until(() => service.callbacks.containsKey('fresh'));
    service.callbacks['fresh']!('Current reply');
    const currentReply = '{"type":"translation","id":3,"text":"Current reply"}';
    await until(() => events('game').contains(currentReply));

    expect(service.callbacks.keys, ['line', 'fresh']);
    expect(events('game').where((event) => event.startsWith('{')), [
      '{"type":"translation","id":2}',
      currentReply,
    ]);
  }, skip: !Platform.isMacOS && !Platform.isLinux);

  test(
    'Ren’Py releases output pipes on exit when a game helper inherits them',
    () async {
      final (:root, :prepare, :until, events: _, started: _) = await _fixture();
      final runtime = await prepare('game');
      File marker(String name) => File.fromUri(root.uri.resolve('game/$name'));
      marker('keep-output-open').createSync();
      expect(await runtime.loadProjectBytes(Uint8List(0)), isTrue);

      await runtime.close();
      marker('check-inherited-pipes').createSync();
      await until(() => marker('inherited-pipes-checked').existsSync());
      expect(marker('stdout-open').existsSync(), isFalse);
      expect(marker('stderr-open').existsSync(), isFalse);
    },
    skip: !Platform.isMacOS && !Platform.isLinux,
  );

  test('Ren’Py closes a session that fails to resume', () async {
    final (:root, :prepare, :events, :until, started: _) = await _fixture();
    final runtime = await prepare('game');
    File.fromUri(root.uri.resolve('game/drop-resume')).createSync();
    expect(await runtime.loadProjectBytes(Uint8List(0)), isTrue);

    runtime.setHostSuspended(true);
    await until(() => events('game').contains('paused'));
    runZoned(
      () => runtime.setHostSuspended(false),
      zoneSpecification: ZoneSpecification(
        createTimer: (self, parent, zone, duration, callback) =>
            parent.createTimer(
              zone,
              duration == const Duration(seconds: 10)
                  ? const Duration(milliseconds: 200)
                  : duration,
              callback,
            ),
      ),
    );

    await until(() => events('game').contains('resume-requested'));
    await runtime.exited.timeout(const Duration(seconds: 1));
    expect(events('game'), [
      'pending',
      'paused',
      'resume-requested',
      'quitting',
    ]);
  }, skip: !Platform.isMacOS && !Platform.isLinux);

  test('Ren’Py discards input until the child confirms resume', () async {
    final (:root, :prepare, :events, :until, started: _) = await _fixture();
    final runtime = await prepare('game');
    final hold = File.fromUri(root.uri.resolve('game/hold-resume'))
      ..createSync();
    File.fromUri(root.uri.resolve('game/record-input')).createSync();
    expect(await runtime.loadProjectBytes(Uint8List(0)), isTrue);

    try {
      runtime.setHostSuspended(true);
      await until(() => events('game').contains('paused'));
      runtime.setHostSuspended(false);
      await until(() => events('game').contains('resume-requested'));
      runtime.feedKey(65, true);
      runtime.feedKey(65, false);
      runtime.feedClick();
      final wasAccepted = runtime.feedText('during resume');
      hold.deleteSync();
      await until(() => runtime.isAcceptingInput);
      runtime.feedKey(66, true);
      runtime.feedKey(66, false);
      expect(runtime.feedText('after resume'), isTrue);
      await until(
        () => events('game').any((line) => line.contains('after resume')),
      );
      expect(wasAccepted, isFalse);
      expect(events('game'), [
        'pending',
        'paused',
        'resume-requested',
        'resumed',
        '{"type":"key","scancode":5,"down":true}',
        '{"type":"key","scancode":5,"down":false}',
        '{"type":"text","text":"after resume"}',
      ]);
    } finally {
      if (hold.existsSync()) hold.deleteSync();
    }
  }, skip: !Platform.isMacOS && !Platform.isLinux);

  test('Ren’Py refreshes pointer position after confirming resume', () async {
    final (:root, :prepare, :events, :until, started: _) = await _fixture();
    final runtime = await prepare('game');
    final hold = File.fromUri(root.uri.resolve('game/hold-resume'))
      ..createSync();
    File.fromUri(root.uri.resolve('game/record-input')).createSync();
    expect(await runtime.loadProjectBytes(Uint8List(0)), isTrue);

    try {
      runtime.setHostSuspended(true);
      await runtime.waitForPlaybackToStop();
      runtime.feedMouse(0, 1);
      runtime.setHostSuspended(false);
      await until(() => events('game').contains('resume-requested'));
      runtime.feedMouse(1, 0);
      runtime.feedMouseButton(1, true);
      runtime.feedMouseButton(1, false);
      expect(events('game'), ['pending', 'paused', 'resume-requested']);

      hold.deleteSync();
      await until(() => events('game').contains('resumed'));
      await until(
        () => events('game').any((event) => event.contains('"move"')),
      );
      expect(events('game'), [
        'pending',
        'paused',
        'resume-requested',
        'resumed',
        '{"type":"move","x":1.0,"y":0.0}',
      ]);
    } finally {
      if (hold.existsSync()) hold.deleteSync();
    }
  }, skip: !Platform.isMacOS && !Platform.isLinux);

  test('Ren’Py cancels touch ownership across pause and resume', () async {
    final (:root, :prepare, :events, :until, started: _) = await _fixture();
    final runtime = await prepare('game');
    File.fromUri(root.uri.resolve('game/record-input')).createSync();
    expect(await runtime.loadProjectBytes(Uint8List(0)), isTrue);

    runtime.feedTouch(1, 0, 0, 0);
    runtime.setHostSuspended(true);
    await runtime.waitForPlaybackToStop();
    runtime.feedTouch(2, 0, 0, 1);
    runtime.setHostSuspended(false);
    await until(() => runtime.isAcceptingInput);

    runtime.feedTouch(2, 2, 0, 1);
    runtime.feedTouch(3, 0, 1, 1);
    runtime.feedTouch(1, 1, 0, 0);
    runtime.feedTouch(1, 2, 0, 0);
    runtime.feedTouch(3, 1, 1, 0);
    runtime.feedTouch(3, 2, 1, 0);
    runtime.feedMouse(0, 1);
    runtime.feedClick();
    expect(runtime.feedText('done'), isTrue);
    await until(() => events('game').lastOrNull?.contains('done') ?? false);

    expect(events('game'), [
      '{"type":"button","button":1,"down":true,"x":0.0,"y":0.0}',
      'pending',
      'paused',
      'resumed',
      '{"type":"button","button":1,"down":true,"x":1.0,"y":1.0}',
      '{"type":"move","x":1.0,"y":0.0}',
      '{"type":"button","button":1,"down":false,"x":1.0,"y":0.0}',
      '{"type":"move","x":0.0,"y":1.0}',
      '{"type":"button","button":1,"down":true,"x":0.0,"y":1.0}',
      '{"type":"button","button":1,"down":false,"x":0.0,"y":1.0}',
      '{"type":"text","text":"done"}',
    ]);
  }, skip: !Platform.isMacOS && !Platform.isLinux);

  test('Ren’Py restores pointer movement discarded by pause', () async {
    final (:root, :prepare, :events, :until, started: _) = await _fixture();
    final runtime = await prepare('game');
    final discard = File.fromUri(root.uri.resolve('game/discard-move'))
      ..createSync();
    File.fromUri(root.uri.resolve('game/record-input')).createSync();
    expect(await runtime.loadProjectBytes(Uint8List(0)), isTrue);

    runtime.feedMouse(1, 0);
    runtime.setHostSuspended(true);
    await runtime.waitForPlaybackToStop();
    expect(events('game'), ['discarded-move', 'pending', 'paused']);

    discard.deleteSync();
    runtime.setHostSuspended(false);
    const position = '{"type":"move","x":1.0,"y":0.0}';
    await until(() => events('game').contains(position));
    expect(events('game'), [
      'discarded-move',
      'pending',
      'paused',
      'resumed',
      position,
    ]);
  }, skip: !Platform.isMacOS && !Platform.isLinux);

  test('Ren’Py presents only a fresh frame after confirming resume', () async {
    final (:root, :prepare, :events, :until, started: _) = await _fixture();
    final runtime = await prepare('game');
    final hold = File.fromUri(root.uri.resolve('game/hold-resume'))
      ..createSync();
    expect(await runtime.loadProjectBytes(Uint8List(0)), isTrue);

    try {
      runtime.setHostSuspended(true);
      await runtime.waitForPlaybackToStop();
      runtime.setHostSuspended(false);
      await until(() => events('game').contains('resume-requested'));
      expect(
        runtime.advanceAndRender(0),
        isNull,
        reason: 'the child has not resumed',
      );
      File.fromUri(root.uri.resolve('game/green-frame')).createSync();
      hold.deleteSync();
      await until(() => runtime.isAcceptingInput);

      Uint8List? frame;
      await until(() {
        frame ??= runtime.advanceAndRender(0);
        return frame != null;
      });
      expect(frame, [0, 255, 0, 255]);
    } finally {
      if (hold.existsSync()) hold.deleteSync();
    }
  }, skip: !Platform.isMacOS && !Platform.isLinux);

  test('Ren’Py closes a resumed child that stops sending frames', () async {
    final (:root, :prepare, :events, :until, started: _) = await _fixture();
    final runtime = await prepare('game');
    var shortenFrameDeadline = false;
    await runZoned(
      () async {
        expect(await runtime.loadProjectBytes(Uint8List(0)), isTrue);
        runtime.setHostSuspended(true);
        await runtime.waitForPlaybackToStop();
        File.fromUri(root.uri.resolve('game/hold-first-frame')).createSync();
        File.fromUri(root.uri.resolve('game/record-input')).createSync();

        shortenFrameDeadline = true;
        runtime.setHostSuspended(false);
        await until(() => events('game').contains('requested'));
        expect(runtime.advanceAndRender(0), isNull);
        expect(runtime.isAcceptingInput, isFalse);
        runtime.feedKey(65, true);
        runtime.feedKey(65, false);
        runtime.feedClick();
        await until(() => runtime.isExitRequested());
        expect(events('game'), [
          'pending',
          'paused',
          'resumed',
          'requested',
          'quitting',
        ]);
      },
      zoneSpecification: ZoneSpecification(
        createTimer: (self, parent, zone, duration, callback) =>
            parent.createTimer(
              zone,
              shortenFrameDeadline && duration == const Duration(seconds: 45)
                  ? const Duration(milliseconds: 300)
                  : duration,
              callback,
            ),
      ),
    );
  }, skip: !Platform.isMacOS && !Platform.isLinux);

  test('Ren’Py reissues a first frame that arrived during pause', () async {
    final (:root, :prepare, :events, :until, started: _) = await _fixture();
    final runtime = await prepare('game');
    for (final marker in ['hold-first-frame', 'late-first-frame']) {
      File.fromUri(root.uri.resolve('game/$marker')).createSync();
    }
    final loading = runtime.loadProjectBytes(Uint8List(0));
    await until(() => events('game').contains('requested'));
    runtime.setHostSuspended(true);
    await runtime.waitForPlaybackToStop();
    expect(runtime.stageWidth, 0);

    File.fromUri(root.uri.resolve('game/green-frame')).createSync();
    runtime.setHostSuspended(false);
    expect(await loading.timeout(const Duration(seconds: 2)), isTrue);
    expect(runtime.advanceAndRender(0), [0, 255, 0, 255]);
  }, skip: !Platform.isMacOS && !Platform.isLinux);

  test('Ren’Py gives the first frame its own deadline after resume', () async {
    final (:root, :prepare, :events, :until, started: _) = await _fixture();
    final runtime = await prepare('game');
    File marker(String name) => File.fromUri(root.uri.resolve('game/$name'));
    marker('hold-first-frame').createSync();
    final holdResume = marker('hold-resume')..createSync();
    final holdFrame = marker('hold-frame-after-resume')..createSync();
    var shortenDeadlines = false;
    final timeouts = ZoneSpecification(
      createTimer: (self, parent, zone, duration, callback) =>
          parent.createTimer(
            zone,
            shortenDeadlines && duration == const Duration(seconds: 45)
                ? const Duration(milliseconds: 600)
                : duration,
            callback,
          ),
    );
    final loading = runZoned(
      () => runtime.loadProjectBytes(Uint8List(0)),
      zoneSpecification: timeouts,
    );
    loading.ignore();
    try {
      await until(() => events('game').contains('requested'));
      runtime.setHostSuspended(true);
      await runtime.waitForPlaybackToStop();
      shortenDeadlines = true;
      runZoned(
        () => runtime.setHostSuspended(false),
        zoneSpecification: timeouts,
      );
      await until(() => events('game').contains('resume-requested'));
      await Future<void>.delayed(const Duration(milliseconds: 350));
      holdResume.deleteSync();
      await until(() => events('game').contains('resumed'));
      await Future<void>.delayed(const Duration(milliseconds: 350));
      holdFrame.deleteSync();

      expect(await loading.timeout(const Duration(seconds: 3)), isTrue);
      expect(events('game'), [
        'requested',
        'pending',
        'paused',
        'resume-requested',
        'resumed',
      ]);
    } finally {
      for (final hold in [holdResume, holdFrame]) {
        if (hold.existsSync()) hold.deleteSync();
      }
    }
  }, skip: !Platform.isMacOS && !Platform.isLinux);

  test('Ren’Py waits for focus without expiring its first frame', () async {
    final (:root, :prepare, :events, :until, :started) = await _fixture();
    final runtime = await prepare('game');
    File.fromUri(root.uri.resolve('game/hold-first-frame')).createSync();

    Object? outcome;
    final loading = runZoned(
      () => runtime.loadProjectBytes(Uint8List(0)),
      zoneSpecification: ZoneSpecification(
        createTimer: (self, parent, zone, duration, callback) {
          return parent.createTimer(
            zone,
            duration == const Duration(seconds: 45)
                ? const Duration(milliseconds: 450)
                : duration,
            callback,
          );
        },
      ),
    );
    unawaited(
      loading.then<void>(
        (loaded) => outcome = loaded,
        onError: (Object error) => outcome = error,
      ),
    );
    await until(() => started('game') && events('game').contains('requested'));
    runtime.setHostSuspended(true);
    await until(() => events('game').contains('paused'));
    await Future<void>.delayed(const Duration(milliseconds: 540));
    expect(outcome, isNull);

    File.fromUri(root.uri.resolve('game/unblock-startup')).createSync();
    runtime.setHostSuspended(false);
    expect(await loading.timeout(const Duration(seconds: 2)), isTrue);
    expect(events('game'), ['requested', 'pending', 'paused', 'resumed']);
  }, skip: !Platform.isMacOS && !Platform.isLinux);
}

Future<
  ({
    Directory root,
    Future<RenpyEngineRuntime> Function(String) prepare,
    List<String> Function(String) events,
    Future<void> Function(bool Function()) until,
    bool Function(String) started,
  })
>
_fixture() async {
  final root = Directory.systemTemp.createTempSync('art3m1s-renpy-switch-');
  addTearDown(() => root.deleteSync(recursive: true));
  final sdk = root.uri.resolve('sdk/');
  final launcher = File.fromUri(sdk.resolve('renpy.py'))
    ..createSync(recursive: true);
  for (final platform in ['mac-universal', 'linux-x86_64', 'linux-aarch64']) {
    final interpreter = File.fromUri(sdk.resolve('lib/py3-$platform/python'))
      ..createSync(recursive: true)
      ..writeAsStringSync(_child);
    final chmod = await Process.run('chmod', ['u+x', interpreter.path]);
    expect(chmod.exitCode, 0, reason: '${chmod.stderr}');
  }
  // ignore: invalid_use_of_visible_for_testing_member
  SharedPreferences.setMockInitialValues({
    RenpyEngineRuntime.sdkPreferenceKey: launcher.parent.path,
  });

  Future<RenpyEngineRuntime> prepare(String name) async {
    final project = root.uri.resolve('$name/');
    File.fromUri(
      project.resolve('game/script.rpy'),
    ).createSync(recursive: true);
    final runtime = RenpyEngineRuntime();
    addTearDown(runtime.close);
    await runtime.prepareProject(
      projectPath: Directory.fromUri(project).path,
      isArchive: false,
      environmentPatchEnabled: false,
      platform: 'TEST',
    );
    return runtime;
  }

  List<String> events(String game) {
    final journal = File.fromUri(root.uri.resolve('$game/events'));
    return journal.existsSync() ? journal.readAsLinesSync() : const [];
  }

  Future<void> until(bool Function() done) async {
    final deadline = Stopwatch()..start();
    while (!done() && deadline.elapsed < const Duration(seconds: 3)) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    expect(
      done(),
      isTrue,
      reason:
          '${[
            for (final name in ['a', 'b', 'game']) '$name ${events(name)}',
          ]}',
    );
  }

  bool started(String game) =>
      File.fromUri(root.uri.resolve('$game/started')).existsSync();
  return (
    root: root,
    prepare: prepare,
    events: events,
    until: until,
    started: started,
  );
}

final class _DelayedListing extends Fake implements Directory {
  _DelayedListing(this.directory);

  final Directory directory;
  final listening = Completer<void>();
  final release = Completer<void>();

  @override
  String get path => directory.path;

  @override
  Directory get absolute => this;

  @override
  Stream<FileSystemEntity> list({
    bool recursive = false,
    bool followLinks = true,
  }) async* {
    listening.complete();
    await release.future;
    yield* directory.list(recursive: recursive, followLinks: followLinks);
  }
}

final class _HeldTranslation extends Fake implements TextTranslationService {
  final requested = Completer<void>();
  final callbacks = <String, void Function(String?)>{};

  @override
  bool get hostTranslationEnabled => true;

  @override
  void enqueue(
    String source, {
    String? ruby,
    required void Function(String? translation) onComplete,
  }) {
    callbacks[source] = onComplete;
    if (!requested.isCompleted) requested.complete();
  }

  @override
  Future<void> dispose() async {}
}
