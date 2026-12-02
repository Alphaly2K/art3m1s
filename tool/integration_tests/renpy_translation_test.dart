import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:art3m1s/engine/backends/renpy/renpy_engine_runtime.dart';
import 'package:art3m1s/engine/engine_runtime.dart';
import 'package:art3m1s/models/translation_settings.dart';
import 'package:art3m1s/services/logger.dart';
import 'package:art3m1s/services/text_translation_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _game = r'''
define config.screen_width = 320
define config.screen_height = 180
define config.save_directory = None
default nicknames = {'汉': 'Lin'}
init python:
    import os
    config.quit_callbacks.append(lambda: record('quit'))
    def record(text):
        with open(os.path.join(config.basedir, 'events.txt'), 'a', encoding='utf-8') as output:
            output.write(renpy.filter_text_tags(text, deny=['font']) + '\n')
screen say(who, what):
    on 'show' action Function(record, 'say ' + what)
    text what id 'what'
    key 'K_RETURN' action Return(True)
screen choice(items):
    on 'show' action Function(record, 'choices ' + '|'.join(item.caption for item in items))
    vbox:
        for item in items:
            textbutton item.caption action item.action
    key 'K_2' action items[1].action
label start:
    "Hello {i}[nicknames['汉']]{/i}!"
    menu:
        'First choice':
            $ record('first')
        'Second choice':
            $ record('second')
    'Stay {b}here{/b}.'
    "Find [nicknames['汉']]."
    'Awaiting pause.'
    'Awaiting quit.'
    $ renpy.pause(hard=True)
''';

const _otherGame = r'''
define config.screen_width = 320
define config.screen_height = 180
define config.save_directory = None
init python:
    import os
    def record(text):
        with open(os.path.join(config.basedir, 'events.txt'), 'a', encoding='utf-8') as output:
            output.write(renpy.filter_text_tags(text, deny=['font']) + '\n')
screen say(who, what):
    on 'show' action Function(record, 'say ' + what)
    text what id 'what'
    key 'K_RETURN' action Return(True)
screen choice(items):
    on 'show' action Function(record, 'choices ' + '|'.join(item.caption for item in items))
    vbox:
        for item in items:
            textbutton item.caption action item.action
    key 'K_2' action items[1].action
label start:
    'Awaiting pause.'
    'Translation enabled later.'
    'Translation disabled again.'
    menu:
        'First choice':
            pass
        'Second choice':
            pass
    'Next config.'
    $ renpy.pause(hard=True)
''';

class _RenpyTestBinding extends AutomatedTestWidgetsFlutterBinding {
  @override
  bool get overrideHttpClient => false;
}

void main() {
  _RenpyTestBinding();
  test(
    'Ren’Py renders translated dialogue and still runs the chosen branch',
    () async {
      final sdk = Platform.environment['RENPY_TEST_SDK'];
      if (sdk == null || sdk.isEmpty) {
        throw StateError('Set RENPY_TEST_SDK to a native Ren’Py 8 SDK root.');
      }
      final root = Directory.systemTemp.createTempSync('art3m1s-renpy-text-');
      addTearDown(() => root.deleteSync(recursive: true));
      File.fromUri(root.uri.resolve('game/script.rpy'))
        ..createSync(recursive: true)
        ..writeAsStringSync(_game);
      final patch = File.fromUri(root.uri.resolve('translation.json'))
        ..writeAsStringSync(
          jsonEncode({
            "Hello {i}[nicknames['汉']]{/i}!": "你好，{i}[nicknames['汉']]{/i}！",
            'Stay {b}here{/b}.': '停一下。',
            "Find [nicknames['汉']].": "找到 [nicknames['汉']。",
          }),
        );
      // ignore: invalid_use_of_visible_for_testing_member
      SharedPreferences.setMockInitialValues({
        RenpyEngineRuntime.sdkPreferenceKey: sdk,
      });
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final delayedRequests = {
        for (final source in ['Awaiting pause.', 'Awaiting quit.'])
          source: Completer<({HttpResponse response, int id})>(),
      };
      final replacementMenuRequested = Completer<void>();
      Future<void> respond(
        HttpResponse response,
        List<Map<String, Object?>> translations,
      ) async {
        response.headers.contentType = ContentType.json;
        response.write(
          jsonEncode({
            'output_text': jsonEncode({'translations': translations}),
          }),
        );
        await response.close();
      }

      server.listen((request) async {
        final body = jsonDecode(await utf8.decoder.bind(request).join()) as Map;
        final input = jsonDecode(body['input'] as String) as Map;
        final segments = (input['segments'] as List).cast<Map>();
        if (request.uri.path == '/replacement/responses') {
          expect(segments.map((segment) => segment['text']), ['Second choice']);
          replacementMenuRequested.complete();
          return;
        }
        if (request.uri.path == '/other/responses') {
          await respond(request.response, [
            for (final segment in segments)
              {
                'id': segment['id'],
                'translation': segment['text'] == 'Translation enabled later.'
                    ? '运行中启用的译文'
                    : '另一局的译文',
              },
          ]);
          return;
        }
        for (final segment in segments) {
          final delayed = delayedRequests[segment['text']];
          if (delayed != null && !delayed.isCompleted) {
            delayed.complete((
              response: request.response,
              id: segment['id'] as int,
            ));
            return;
          }
        }
        await respond(request.response, [
          for (final segment in segments)
            if (segment['text'] == 'Second choice')
              {'id': segment['id'], 'translation': '第二个选项'},
        ]);
      });
      final runtime = RenpyEngineRuntime();
      addTearDown(runtime.close);
      runtime.configureTranslation(
        await TextTranslationService.create(
          settings: TranslationSettings(
            mode: TranslationMode.online,
            endpoint: 'http://127.0.0.1:${server.port}/responses',
            model: 'fixture',
          ),
          patchPath: patch.path,
          cacheFile: File.fromUri(root.uri.resolve('cache.pb')),
        ),
      );
      await runtime.prepareProject(
        projectPath: root.path,
        isArchive: false,
        environmentPatchEnabled: false,
        platform: 'TEST',
      );
      expect(await runtime.loadProjectBytes(Uint8List(0)), isTrue);
      final otherRoot = Directory.fromUri(root.uri.resolve('other/'));
      File.fromUri(otherRoot.uri.resolve('game/script.rpy'))
        ..createSync(recursive: true)
        ..writeAsStringSync(_otherGame);
      Future<void> configureOther(RenpyEngineRuntime other) async {
        other.configureTranslation(
          await TextTranslationService.create(
            settings: TranslationSettings(
              mode: TranslationMode.online,
              endpoint: 'http://127.0.0.1:${server.port}/other/responses',
              model: 'fixture',
            ),
            patchPath: '',
            cacheFile: File.fromUri(otherRoot.uri.resolve('cache.pb')),
          ),
        );
      }

      Future<RenpyEngineRuntime> startOther({bool translate = true}) async {
        final other = RenpyEngineRuntime();
        addTearDown(other.close);
        if (translate) await configureOther(other);
        await other.prepareProject(
          projectPath: otherRoot.path,
          isArchive: false,
          environmentPatchEnabled: false,
          platform: 'TEST',
        );
        expect(await other.loadProjectBytes(Uint8List(0)), isTrue);
        return other;
      }

      List<String> events(Directory project) {
        final journal = File.fromUri(project.uri.resolve('events.txt'));
        return journal.existsSync() ? journal.readAsLinesSync() : const [];
      }

      Future<void> waitFor(
        String event, {
        RenpyEngineRuntime? active,
        Directory? project,
      }) async {
        final game = project ?? root;
        final timer = Stopwatch()..start();
        while (!events(game).contains(event) &&
            timer.elapsed < const Duration(seconds: 6)) {
          (active ?? runtime).advanceAndRender(16);
          await Future<void>.delayed(const Duration(milliseconds: 30));
        }
        expect(
          events(game),
          contains(event),
          reason: [
            for (final file in ['log.txt', 'traceback.txt'])
              if (File.fromUri(game.uri.resolve(file)).existsSync())
                File.fromUri(game.uri.resolve(file)).readAsStringSync(),
            for (final entry in Log.entries) entry.message,
          ].join('\n'),
        );
      }

      void pressKey(int key, {RenpyEngineRuntime? active}) {
        final session = active ?? runtime;
        session.feedKey(key, true);
        session.feedKey(key, false);
      }

      await waitFor('say 你好，{i}Lin{/i}！');
      await Future<void>.delayed(const Duration(milliseconds: 180));
      pressKey(13);
      await waitFor('choices First choice|第二个选项');
      pressKey(50);
      await waitFor('second');
      await waitFor('say Stay {b}here{/b}.');
      expect(events(root), isNot(contains('first')));

      await Future<void>.delayed(const Duration(milliseconds: 200));
      pressKey(13);
      await waitFor('say Find Lin.');
      pressKey(13);
      final late = await delayedRequests['Awaiting pause.']!.future.timeout(
        const Duration(seconds: 6),
      );
      await runtime.setSessionState(EngineSessionState.suspended);
      final other = await startOther();
      await waitFor('say 另一局的译文', active: other, project: otherRoot);
      await respond(late.response, [
        {'id': late.id, 'translation': '上一局的晚到译文'},
      ]);
      await other.close();
      await runtime.setSessionState(EngineSessionState.active);
      final resume = Stopwatch()..start();
      while (!runtime.feedText(' ') &&
          resume.elapsed < const Duration(seconds: 2)) {
        await Future<void>.delayed(const Duration(milliseconds: 30));
      }
      expect(resume.elapsed, lessThan(const Duration(seconds: 2)));
      await waitFor('say Awaiting pause.');

      pressKey(13);
      await delayedRequests['Awaiting quit.']!.future.timeout(
        const Duration(seconds: 6),
      );
      await runtime.close();
      expect(events(root), contains('quit'));
      expect(events(root), isNot(contains('say 上一局的晚到译文')));
      expect(events(otherRoot), ['say 另一局的译文']);
      File.fromUri(otherRoot.uri.resolve('events.txt')).deleteSync();
      final restarted = await startOther();
      await waitFor('say 另一局的译文', active: restarted, project: otherRoot);
      await restarted.close();

      File.fromUri(otherRoot.uri.resolve('events.txt')).deleteSync();
      final live = await startOther(translate: false);
      await waitFor('say Awaiting pause.', active: live, project: otherRoot);
      await live.setSessionState(EngineSessionState.suspended);
      await live.waitForPlaybackToStop();
      await configureOther(live);
      await live.setSessionState(EngineSessionState.active);
      final liveResume = Stopwatch()..start();
      while (!live.isAcceptingInput &&
          liveResume.elapsed < const Duration(seconds: 2)) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      expect(live.isAcceptingInput, isTrue);
      pressKey(13, active: live);
      await waitFor('say 运行中启用的译文', active: live, project: otherRoot);
      live.configureTranslation(null);
      pressKey(13, active: live);
      await waitFor(
        'say Translation disabled again.',
        active: live,
        project: otherRoot,
      );

      final previousPatch = File.fromUri(root.uri.resolve('previous.json'))
        ..writeAsStringSync(jsonEncode({'First choice': '旧配置的选项'}));
      final nextPatch = File.fromUri(root.uri.resolve('next.json'))
        ..writeAsStringSync(jsonEncode({'Next config.': '新配置的对白'}));
      final nextService = await TextTranslationService.create(
        settings: const TranslationSettings(mode: TranslationMode.patch),
        patchPath: nextPatch.path,
        cacheFile: File.fromUri(root.uri.resolve('next-cache.pb')),
      );
      addTearDown(nextService.dispose);
      live.configureTranslation(
        await TextTranslationService.create(
          settings: TranslationSettings(
            mode: TranslationMode.online,
            endpoint: 'http://127.0.0.1:${server.port}/replacement/responses',
            model: 'fixture',
          ),
          patchPath: previousPatch.path,
          cacheFile: File.fromUri(root.uri.resolve('previous-cache.pb')),
        ),
      );
      pressKey(13, active: live);
      await replacementMenuRequested.future.timeout(const Duration(seconds: 4));
      live.configureTranslation(nextService);
      await waitFor(
        'choices First choice|Second choice',
        active: live,
        project: otherRoot,
      );
      pressKey(50, active: live);
      await waitFor('say 新配置的对白', active: live, project: otherRoot);
    },
  );
}
