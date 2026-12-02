import 'dart:io';
import 'dart:ui' as ui;

import 'package:art3m1s/controllers/ps5_game_sessions.dart';
import 'package:art3m1s/engine/backends/rnscripter/rnscripter_engine_runtime.dart';
import 'package:art3m1s/engine/engine_runtime.dart';
import 'package:art3m1s/models/game_engine.dart';
import 'package:art3m1s/models/game_entry.dart';
import 'package:art3m1s/shell/ps5_shell.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  final binding = LiveTestWidgetsFlutterBinding();
  testWidgets('RNScripter keeps pointer and controller button focus in sync', (
    tester,
  ) async {
    final library = Platform.environment['ART3M1S_RNSCRIPTER_LIBRARY'];
    if (library == null || !File(library).existsSync()) {
      throw StateError(
        'Set ART3M1S_RNSCRIPTER_LIBRARY to the native host library.',
      );
    }
    final root = Directory.systemTemp.createTempSync('art3m1s-rns-pointer-');
    addTearDown(() => root.deleteSync(recursive: true));
    File('${root.path}/.storage-layout-v2').writeAsStringSync('2');
    const paths = MethodChannel('plugins.flutter.io/path_provider');
    final messenger = binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(paths, (_) async => root.path);
    addTearDown(() => messenger.setMockMethodCallHandler(paths, null));
    // ignore: invalid_use_of_visible_for_testing_member
    SharedPreferences.setMockInitialValues({});
    await binding.setSurfaceSize(const Size(900, 500));
    addTearDown(() => binding.setSurfaceSize(null));

    final game = Directory('${root.path}/game')..createSync();
    File('${game.path}/0.txt').writeAsStringSync('''*define
selectcolor #ff0000,#00ff00
game
*start
bg #112233,1
csel "HHHHHH",*picked
*customsel
cselbtn 0,17,0,60
selectbtnwait %0
if %0=17 cselgoto 0
getmousepos %1,%2
if %0=0 & %1>0 bg #442200,1
selectbtnwait %0
if %0=17 cselgoto 0
click
end
*picked
bg #224466,1
click
end
''');
    binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pumpWidget(const ProviderScope(child: Ps5ShellApp()));
    addTearDown(() async {
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
    });
    tester
        .widget<Ps5GameSessionScope>(find.byType(Ps5GameSessionScope))
        .activate(
          GameEntry(
            id: 'rns-pointer-test',
            name: 'Pointer test',
            path: game.path,
            source: GameSource.directory,
            engine: GameEngineKind.rnscripter,
            addedAt: DateTime.utc(2026),
          ),
        );
    final image = find.byType(RawImage);
    Future<ui.Image> frame() async {
      for (var attempt = 0; attempt < 40; attempt++) {
        await tester.pump(const Duration(milliseconds: 30));
        final frame = tester.widgetList<RawImage>(image).firstOrNull?.image;
        if (frame != null) return frame;
      }
      throw StateError('No game frame was rendered');
    }

    Future<bool> hasGlyphColor(int color) async {
      final rendered = await frame();
      final pixels = (await rendered.toByteData())!;
      for (var y = 60; y < 96; y++) {
        for (var x = 0; x < 100; x++) {
          if (pixels.getUint32((y * rendered.width + x) * 4) == color) {
            return true;
          }
        }
      }
      return false;
    }

    Future<void> expectGlyphColor(int color, String reason) async {
      for (var attempt = 0; attempt < 20; attempt++) {
        if (await hasGlyphColor(color)) return;
      }
      fail(reason);
    }

    await expectGlyphColor(
      0x00ff00ff,
      'The choice starts with its normal color',
    );
    final rect = tester.getRect(image);
    final rendered = tester.widget<RawImage>(image).image!;
    final inside = Offset(
      rect.left + 2,
      rect.top + 63 / rendered.height * rect.height,
    );
    final margin = Offset(rect.left - 10, inside.dy);
    expect(margin.dx, greaterThan(0));
    final mouse = await tester.createGesture(kind: ui.PointerDeviceKind.mouse);
    await mouse.addPointer(location: inside);
    addTearDown(mouse.removePointer);
    await mouse.moveTo(inside + const Offset(1, 0));
    await expectGlyphColor(0xff0000ff, 'The visible choice is highlighted');
    await mouse.moveTo(margin);
    await expectGlyphColor(0x00ff00ff, 'Letterbox must clear hover');
    await mouse.moveTo(inside);
    await expectGlyphColor(0xff0000ff, 'The visible choice is highlighted');
    binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    await tester.pump();
    await mouse.moveTo(margin);
    binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await expectGlyphColor(
      0x00ff00ff,
      'Resume clears hover after a stage exit',
    );
    await mouse.moveTo(inside);
    await expectGlyphColor(0xff0000ff, 'The visible choice is highlighted');
    await mouse.moveTo(Offset(-1, inside.dy));
    await expectGlyphColor(0x00ff00ff, 'Window exit must clear hover');
    await mouse.down(margin);
    await mouse.up();
    Future<void> expectBackground(int color, String reason) async {
      for (var attempt = 0; attempt < 20; attempt++) {
        if ((await (await frame()).toByteData())!.getUint32(0) == color) return;
      }
      fail(reason);
    }

    await expectBackground(
      0x442200ff,
      'A letterbox click must miss and preserve the last stage position',
    );
    await tester.sendKeyEvent(LogicalKeyboardKey.gameButton16);
    await expectGlyphColor(0xff0000ff, 'The controller focuses the choice');
    await tester.sendKeyEvent(LogicalKeyboardKey.gameButtonA);
    await expectBackground(
      0x224466ff,
      'The controller confirms the focused choice',
    );
  });
  test(
    'RNScripter does not activate a hover button from suspended input',
    () async {
      final root = Directory.systemTemp.createTempSync('art3m1s-rns-hover-');
      addTearDown(() => root.deleteSync(recursive: true));
      File('${root.path}/0.txt').writeAsStringSync('''*define
selectcolor #ff0000,#00ff00
game
*start
bg #112233,1
csel "HHHHHH",*picked
*customsel
cselbtn 0,17,20,60
getmouseover 17,17
selectbtnwait %0
if %0=17 cselgoto 0
click
end
*picked
bg #224466,1
click
end
''');
      final runtime = RnscripterEngineRuntime();
      addTearDown(runtime.shutdown);
      await runtime.initialize();
      final script = await runtime.prepareProject(
        projectPath: root.path,
        isArchive: false,
        environmentPatchEnabled: false,
        platform: 'MACOS',
      );
      expect(runtime.loadProjectBytes(script!), isTrue);
      final initial = runtime.advanceAndRender(0)!;
      expect(initial.take(4), [0x11, 0x22, 0x33, 0xff]);

      await runtime.setSessionState(EngineSessionState.frozen);
      runtime.feedMouse(26, 63);
      expect(runtime.advanceAndRender(16), isNull);
      await runtime.setSessionState(EngineSessionState.active);
      final resumed = runtime.advanceAndRender(0)!;
      expect(resumed.take(4), [0x11, 0x22, 0x33, 0xff]);
      expect(
        resumed,
        isNot(equals(initial)),
        reason: 'The pointer still updates hover',
      );

      runtime.feedMouse(27, 63);
      expect(runtime.advanceAndRender(0)!.take(4), [0x22, 0x44, 0x66, 0xff]);
    },
  );
}
