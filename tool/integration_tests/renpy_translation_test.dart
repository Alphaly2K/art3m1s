import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:art3m1s/engine/backends/renpy/renpy_engine_runtime.dart';
import 'package:art3m1s/models/translation_settings.dart';
import 'package:art3m1s/services/logger.dart';
import 'package:art3m1s/services/text_translation_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _game = r'''
define config.screen_width = 320
define config.screen_height = 180
define config.save_directory = None
default nickname = 'Lin'
init python:
    import os
    config.quit_callbacks.append(lambda: record('quit'))
    def record(text):
        with open(os.path.join(config.basedir, 'events.txt'), 'a', encoding='utf-8') as output:
            output.write(text + '\n')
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
    'Hello {i}[nickname]{/i}!'
    menu:
        'First choice':
            $ record('first')
        'Second choice':
            $ record('second')
    'Stay {w=0.1} here.'
    'Awaiting pause.'
    'Awaiting quit.'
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
            'Hello {i}[nickname]{/i}!': '你好，{i}[nickname]{/i}！',
            'Stay {w=0.1} here.': '停一下。',
          }),
        );
      // ignore: invalid_use_of_visible_for_testing_member
      SharedPreferences.setMockInitialValues({
        RenpyEngineRuntime.sdkPreferenceKey: sdk,
      });
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final delayedRequests = {
        'Awaiting pause.': Completer<void>(),
        'Awaiting quit.': Completer<void>(),
      };
      server.listen((request) async {
        final body = jsonDecode(await utf8.decoder.bind(request).join()) as Map;
        final input = jsonDecode(body['input'] as String) as Map;
        final segments = (input['segments'] as List).cast<Map>();
        for (final segment in segments) {
          final delayed = delayedRequests[segment['text']];
          if (delayed != null) {
            delayed.complete();
            return;
          }
        }
        request.response.headers.contentType = ContentType.json;
        request.response.write(
          jsonEncode({
            'output_text': jsonEncode({
              'translations': [
                for (final segment in segments)
                  if (segment['text'] == 'Second choice')
                    {'id': segment['id'], 'translation': '第二个选项'},
              ],
            }),
          }),
        );
        await request.response.close();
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
      final journal = File.fromUri(root.uri.resolve('events.txt'));
      List<String> events() =>
          journal.existsSync() ? journal.readAsLinesSync() : const [];
      Future<void> waitFor(String event) async {
        final timer = Stopwatch()..start();
        while (!events().contains(event) &&
            timer.elapsed < const Duration(seconds: 6)) {
          runtime.advanceAndRender(16);
          await Future<void>.delayed(const Duration(milliseconds: 30));
        }
        expect(
          events(),
          contains(event),
          reason: [
            for (final file in ['log.txt', 'traceback.txt'])
              if (File.fromUri(root.uri.resolve(file)).existsSync())
                File.fromUri(root.uri.resolve(file)).readAsStringSync(),
            for (final entry in Log.entries) entry.message,
          ].join('\n'),
        );
      }

      void pressKey(int key) {
        runtime.feedKey(key, true);
        runtime.feedKey(key, false);
      }

      await waitFor('say 你好，{i}Lin{/i}！');
      await Future<void>.delayed(const Duration(milliseconds: 180));
      pressKey(13);
      await waitFor('choices First choice|第二个选项');
      pressKey(50);
      await waitFor('second');
      await waitFor('say Stay {w=0.1} here.');
      expect(events(), isNot(contains('first')));

      await Future<void>.delayed(const Duration(milliseconds: 200));
      pressKey(13);
      await delayedRequests['Awaiting pause.']!.future.timeout(
        const Duration(seconds: 6),
      );
      runtime.setHostSuspended(true);
      runtime.setHostSuspended(false);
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
      expect(events(), contains('quit'));
    },
  );
}
