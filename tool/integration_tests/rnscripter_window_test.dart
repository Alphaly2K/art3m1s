import 'dart:async';
import 'dart:io';

import 'package:art3m1s/engine/engine_runtime.dart';
import 'package:art3m1s/engine/engine_runtime_factory.dart';
import 'package:art3m1s/models/game_engine.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('RNScripter waits for window actions before advancing', () async {
    final library = Platform.environment['ART3M1S_RNSCRIPTER_LIBRARY'];
    if (library == null || !File(library).existsSync()) {
      throw StateError(
        'Set ART3M1S_RNSCRIPTER_LIBRARY to the native host library.',
      );
    }
    final root = Directory.systemTemp.createTempSync('art3m1s-rns-window-');
    addTearDown(() => root.deleteSync(recursive: true));
    File('${root.path}/0.txt').writeAsStringSync('''*define
mode_ext
game
*start
menu_full
isfull %0
if %0!=1 goto *unexpected
menu_window
isfull %0
if %0!=0 goto *unexpected
end
*unexpected
click
''');
    final actions = <EngineWindowAction>[];
    final requestFinished = Completer<void>();
    late final EngineRuntime runtime;
    runtime = EngineRuntimeFactory.create(
      engine: GameEngineKind.rnscripter,
      onWindowAction: (action) {
        actions.add(action);
        if (action == EngineWindowAction.enterFullscreen) {
          return requestFinished.future.then((_) {
            runtime.setWindowStateBits(fullscreen: true);
          });
        }
        runtime.setWindowStateBits(fullscreen: false);
      },
    );
    addTearDown(runtime.shutdown);
    await runtime.initialize();
    final script = await runtime.prepareProject(
      projectPath: root.path,
      isArchive: false,
      environmentPatchEnabled: false,
      platform: 'MACOS',
    );
    expect(await runtime.loadProjectBytes(script!), isTrue);
    expect(runtime.advanceWithoutRender(0), isTrue);
    expect(runtime.advanceWithoutRender(16), isTrue);
    expect(actions, [EngineWindowAction.enterFullscreen]);
    expect(runtime.isExitRequested(), isFalse);

    requestFinished.complete();
    await Future<void>.delayed(Duration.zero);
    expect(runtime.advanceWithoutRender(16), isTrue);
    expect(actions, [
      EngineWindowAction.enterFullscreen,
      EngineWindowAction.exitFullscreen,
    ]);
    expect(runtime.advanceWithoutRender(16), isFalse);
    expect(runtime.isExitRequested(), isTrue);
  });
}
