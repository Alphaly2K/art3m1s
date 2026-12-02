import 'dart:io';

import 'package:art3m1s/controllers/ps5_game_sessions.dart';
import 'package:art3m1s/models/game_engine.dart';
import 'package:art3m1s/models/game_entry.dart';
import 'package:art3m1s/models/translation_settings.dart';
import 'package:art3m1s/providers/settings_provider.dart';
import 'package:art3m1s/screens/player_screen.dart';
import 'package:art3m1s/shell/ps5_shell.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  final binding = LiveTestWidgetsFlutterBinding();
  testWidgets('resident RNScripter applies translation settings on resume', (
    tester,
  ) async {
    final library = Platform.environment['ART3M1S_RNSCRIPTER_LIBRARY'];
    if (library == null || !File(library).existsSync()) {
      throw StateError(
        'Set ART3M1S_RNSCRIPTER_LIBRARY to the native Host library.',
      );
    }
    final root = Directory.systemTemp.createTempSync('rnscripter-translation-');
    addTearDown(() => root.deleteSync(recursive: true));
    File('${root.path}/.storage-layout-v2').writeAsStringSync('2');
    const paths = MethodChannel('plugins.flutter.io/path_provider');
    final messenger = binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(paths, (_) async => root.path);
    addTearDown(() => messenger.setMockMethodCallHandler(paths, null));
    // ignore: invalid_use_of_visible_for_testing_member
    SharedPreferences.setMockInitialValues({});

    final game = Directory('${root.path}/game')..createSync();
    File('${game.path}/0.txt').writeAsStringSync('''*define
selectcolor #ff0000,#00ff00
game
*start
bg #112233,1
csel "H",*picked
*customsel
cselbtn 0,17,0,60
selectbtnwait %0
cselgoto 0
*picked
bg #224466,1
click
end
''');
    final patch = File('${root.path}/patch.json')
      ..writeAsStringSync('{"H":"HHHHHHHHHHHH"}');
    final entry = GameEntry(
      id: 'rns-translation-test',
      name: 'Translation test',
      path: game.path,
      source: GameSource.directory,
      engine: GameEngineKind.rnscripter,
      translationPatchPath: patch.path,
      addedAt: DateTime.utc(2026),
    );
    binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pumpWidget(const ProviderScope(child: Ps5ShellApp()));
    addTearDown(() async {
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
    });
    final scope = find.byType(Ps5GameSessionScope);
    final player = find.byType(PlayerScreen);
    final frames = find.descendant(of: player, matching: find.byType(RawImage));
    void activate(GameEntry game) =>
        tester.widget<Ps5GameSessionScope>(scope).activate(game);
    activate(entry);

    Future<void> expectCaption(int minRight, int maxRight) async {
      for (var attempt = 0; attempt < 50; attempt++) {
        await tester.pump(const Duration(milliseconds: 30));
        final image = tester.widgetList<RawImage>(frames).firstOrNull?.image;
        if (image == null) continue;
        final pixels = (await image.toByteData())!;
        var right = -1;
        for (var y = 60; y < 96; y++) {
          for (var x = 0; x < 180; x++) {
            final color = pixels.getUint32((y * image.width + x) * 4);
            if (color != 0xff0000ff && color != 0x00ff00ff) continue;
            if (x > right) right = x;
          }
        }
        if (right >= minRight && right <= maxRight) return;
      }
      fail('Expected the choice label to extend to x=$minRight–$maxRight');
    }

    await expectCaption(0, 40);
    final session = tester.state(player);
    final settings = ProviderScope.containerOf(
      tester.element(player),
    ).read(settingsProvider.notifier);
    tester.widget<PlayerScreen>(player).onFreezeToHome!();
    await tester.pump();
    expect(player, findsNothing);
    expect(find.byType(PlayerScreen, skipOffstage: false), findsOneWidget);
    await settings.setTranslation(
      const TranslationSettings(mode: TranslationMode.patch),
    );
    final translatedEntry = entry.copyWith(translationEnabled: true);
    activate(translatedEntry);
    await expectCaption(100, 179);
    expect(tester.state(player), same(session));
    Future<void> freeze() async {
      tester.widget<PlayerScreen>(player).onFreezeToHome!();
      await tester.pump();
      expect(player, findsNothing);
    }

    final shorterPatch = File('${root.path}/shorter.json')
      ..writeAsStringSync('{"H":"HHHHHH"}');
    await freeze();
    activate(translatedEntry.copyWith(translationPatchPath: shorterPatch.path));
    await expectCaption(41, 99);
    expect(tester.state(player), same(session));

    await freeze();
    activate(translatedEntry);
    await expectCaption(100, 179);
    await settings.setTranslation(const TranslationSettings());
    await expectCaption(0, 40);
    await settings.setTranslation(
      const TranslationSettings(mode: TranslationMode.patch),
    );
    await expectCaption(100, 179);

    await freeze();
    activate(entry);
    await expectCaption(0, 40);
    expect(tester.state(player), same(session));
  });
}
