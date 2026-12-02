import 'dart:io';

import 'package:art3m1s/engine/engine_runtime.dart';
import 'package:art3m1s/engine/engine_runtime_factory.dart';
import 'package:art3m1s/models/game_engine.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test(
    'RNScripter script menu switches between click and page waits',
    () async {
      final (runtime, windowActions) = await _openScript(r'''
*define
mode_ext
resetmenu
insertmenu "Settings",SUB
insertmenu "Click mode",SUB,1
insertmenu "Normal",CLICKDEF,2
insertmenu "By page",CLICKPAGE,2
game
*start
textspeed 0
click
`First@
menu_full
`Second\
`Third@
menu_window
end
''');

      const enter = 13;
      const escape = 27;
      const down = 40;
      const f10 = 121;
      void press(int key) {
        runtime.feedKey(key, true);
        runtime.feedKey(key, false);
        expect(runtime.advanceWithoutRender(16), isTrue);
      }

      void setPageMode(bool enabled) {
        press(f10);
        press(enter); // Settings
        press(enter); // Click mode
        if (!enabled) press(down);
        press(enter);
        for (var i = 0; i < 3; i++) {
          press(escape);
        }
      }

      setPageMode(true);
      expect(
        windowActions,
        isEmpty,
        reason: 'the standalone click still waits',
      );
      press(enter);
      expect(windowActions, [EngineWindowAction.enterFullscreen]);
      expect(runtime.advanceWithoutRender(16), isTrue);

      setPageMode(false);
      expect(windowActions, [EngineWindowAction.enterFullscreen]);
      press(enter); // Page break after Second
      expect(windowActions, [EngineWindowAction.enterFullscreen]);
      press(enter); // Inline wait after Third
      expect(windowActions, [
        EngineWindowAction.enterFullscreen,
        EngineWindowAction.exitFullscreen,
      ]);
      expect(runtime.advanceWithoutRender(16), isFalse);
      expect(runtime.isExitRequested(), isTrue);
    },
  );

  test('RNScripter keeps the selected F10 submenu row when resuming', () async {
    final (runtime, windowActions) = await _openScript(r'''
*define
resetmenu
insertmenu "Display",SUB
insertmenu "Fullscreen",FULL,1
insertmenu "Windowed",WINDOW,1
game
*start
click
end
''');

    const enter = 13;
    void press(int key) {
      runtime.feedKey(key, true);
      runtime.feedKey(key, false);
      expect(runtime.advanceWithoutRender(16), isTrue);
    }

    press(121); // F10
    press(enter); // Display
    press(40); // Fullscreen
    await runtime.setSessionState(EngineSessionState.frozen);
    // The Windowed row is 36 logical pixels above the selected row.
    runtime.feedMouse(runtime.stageWidth ~/ 2, runtime.stageHeight ~/ 2 - 36);
    await runtime.setSessionState(EngineSessionState.active);

    press(enter);
    expect(windowActions, [EngineWindowAction.enterFullscreen]);
    expect(runtime.advanceWithoutRender(16), isTrue);
    expect(runtime.isExitRequested(), isFalse);
    runtime.feedKey(enter, true);
    runtime.feedKey(enter, false);
    expect(runtime.advanceWithoutRender(16), isFalse);
    expect(runtime.isExitRequested(), isTrue);
  });
}

Future<(EngineRuntime, List<EngineWindowAction>)> _openScript(
  String source,
) async {
  final library = Platform.environment['ART3M1S_RNSCRIPTER_LIBRARY'];
  if (library == null || !File(library).existsSync()) {
    throw StateError(
      'Set ART3M1S_RNSCRIPTER_LIBRARY to the native host library.',
    );
  }
  final root = Directory.systemTemp.createTempSync('art3m1s-rns-script-menu-');
  addTearDown(() => root.deleteSync(recursive: true));
  File('${root.path}/0.txt').writeAsStringSync(source);
  final windowActions = <EngineWindowAction>[];
  late final EngineRuntime runtime;
  runtime = EngineRuntimeFactory.create(
    engine: GameEngineKind.rnscripter,
    onWindowAction: (action) {
      windowActions.add(action);
      runtime.setWindowStateBits(
        fullscreen: action == EngineWindowAction.enterFullscreen,
      );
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

  return (runtime, windowActions);
}
