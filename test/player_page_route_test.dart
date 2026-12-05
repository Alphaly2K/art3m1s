import 'dart:async';
import 'dart:io';

import 'package:art3m1s/adaptive/ps5_chrome.dart';
import 'package:art3m1s/controllers/library_actions.dart';
import 'package:art3m1s/engine/engine_runtime.dart';
import 'package:flutter/cupertino.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
// ignore: depend_on_referenced_packages
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:art3m1s/models/game_engine.dart';
import 'package:art3m1s/models/game_entry.dart';
import 'package:art3m1s/providers/settings_provider.dart';
import 'package:art3m1s/screens/player_screen.dart';
import 'package:art3m1s/services/app_data_paths.dart';

import 'package:art3m1s/navigation/player_page_route.dart';

void main() {
  late PathProviderPlatform previousPathProvider;
  late Directory tempAppDataDir;

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    previousPathProvider = PathProviderPlatform.instance;
    tempAppDataDir = Directory.systemTemp.createTempSync(
      'art3m1s-player-route-test-',
    );
    File('${tempAppDataDir.path}/.storage-layout-v2').writeAsStringSync('2\n');
    PathProviderPlatform.instance = _TestPathProvider(tempAppDataDir.path);
    await AppDataPaths.ensureInitialized();
  });

  tearDownAll(() {
    PathProviderPlatform.instance = previousPathProvider;
    if (tempAppDataDir.existsSync()) {
      tempAppDataDir.deleteSync(recursive: true);
    }
  });
  testWidgets('player can close while settings initialization is pending', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues({});
    final ready = Completer<void>();
    final settings = _DeferredSettings(ready.future);
    await settings.loaded;
    final container = ProviderContainer(
      overrides: [settingsProvider.overrideWith((ref) => settings)],
    );
    addTearDown(container.dispose);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          home: PlayerScreen(
            gameId: 'fixture',
            projectPath: 'unused',
            source: GameSource.directory,
            translationEnabled: false,
            translationPatchPath: '',
            environmentPatchEnabled: false,
            addedAt: DateTime(2026),
          ),
        ),
      ),
    );
    await tester.pumpWidget(const SizedBox.shrink());
    ready.complete();
    await tester.pump(const Duration(milliseconds: 600));
    expect(tester.takeException(), isNull);
  });

  test(
    'PlayerPageRoute disables interactive back gestures on every platform',
    () {
      final route = PlayerPageRoute<void>(
        builder: (_) => const SizedBox.shrink(),
      );

      expect(route.popGestureEnabled, isFalse);
    },
  );

  testWidgets('PlayerPageRoute still allows explicit Navigator.pop', (
    WidgetTester tester,
  ) async {
    late PlayerPageRoute<void> playerRoute;
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) => TextButton(
            onPressed: () {
              playerRoute = PlayerPageRoute<void>(
                builder: (_) => const _PlayerPage(),
              );
              Navigator.of(context).push(playerRoute);
            },
            child: const Text('launch'),
          ),
        ),
      ),
    );

    await tester.tap(find.text('launch'));
    await tester.pumpAndSettle();

    expect(playerRoute.popGestureEnabled, isFalse);

    await tester.tap(find.text('exit'));
    await tester.pumpAndSettle();

    expect(find.text('launch'), findsOneWidget);
    expect(find.text('exit'), findsNothing);
  });

  testWidgets('ordinary routes keep their default gesture policy', (
    WidgetTester tester,
  ) async {
    late MaterialPageRoute<void> ordinaryRoute;
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) => TextButton(
            onPressed: () {
              ordinaryRoute = MaterialPageRoute<void>(
                builder: (_) => const _PlayerPage(),
              );
              Navigator.of(context).push(ordinaryRoute);
            },
            child: const Text('launch'),
          ),
        ),
      ),
    );

    await tester.tap(find.text('launch'));
    await tester.pumpAndSettle();

    expect(ordinaryRoute.popGestureEnabled, isTrue);
  });

  testWidgets(
    'PlayerScreen keeps focus and forwards Escape without leaking to host',
    (tester) async {
      SharedPreferences.setMockInitialValues({});
      final runtime = _RecordingEngineRuntime();
      final leakedEscapes = <KeyEvent>[];
      final leakedMetaKeys = <KeyEvent>[];
      late PlayerPageRoute<void> playerRoute;

      await tester.pumpWidget(
        ProviderScope(
          child: Focus(
            canRequestFocus: false,
            onKeyEvent: (_, event) {
              if (event.logicalKey == LogicalKeyboardKey.escape) {
                leakedEscapes.add(event);
              }
              if (event.logicalKey == LogicalKeyboardKey.keyQ) {
                leakedMetaKeys.add(event);
              }
              return KeyEventResult.ignored;
            },
            child: MaterialApp(
              home: Builder(
                builder: (context) => TextButton(
                  onPressed: () {
                    playerRoute = PlayerPageRoute<void>(
                      builder: (_) => PlayerScreen(
                        gameId: 'fixture',
                        projectPath: 'unused',
                        source: GameSource.directory,
                        translationEnabled: false,
                        translationPatchPath: '',
                        environmentPatchEnabled: false,
                        addedAt: DateTime(2026),
                        runtimeOverride: runtime,
                      ),
                    );
                    Navigator.of(context).push(playerRoute);
                  },
                  child: const Text('launch'),
                ),
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.text('launch'));
      await _pumpUntilReady(tester);

      expect(FocusManager.instance.primaryFocus?.debugLabel, 'game-input');

      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pump();

      expect(runtime.keys, [(27, true), (27, false)]);
      expect(leakedEscapes, isEmpty);
      expect(playerRoute.isCurrent, isTrue);

      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await tester.pump();
      expect(FocusManager.instance.primaryFocus?.debugLabel, 'game-input');

      runtime.keys.clear();
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pump();
      expect(runtime.keys, [(27, true), (27, false)]);
      expect(leakedEscapes, isEmpty);

      final previousPlatform = debugDefaultTargetPlatformOverride;
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      try {
        runtime.keys.clear();
        await tester.sendKeyDownEvent(LogicalKeyboardKey.metaLeft);
        await tester.sendKeyEvent(LogicalKeyboardKey.keyQ);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.metaLeft);
        await tester.pump();

        expect(runtime.keys.where((entry) => entry.$1 == 81), isEmpty);
        expect(leakedMetaKeys, isNotEmpty);
      } finally {
        debugDefaultTargetPlatformOverride = previousPlatform;
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(seconds: 1));
      }
    },
  );

  testWidgets(
    'Big screen PlayerScreen forwards Escape to game and uses Esc to close menu',
    (tester) async {
      SharedPreferences.setMockInitialValues({});
      await tester.binding.setSurfaceSize(const Size(1600, 1000));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final runtime = _RecordingEngineRuntime();

      await tester.pumpWidget(
        ProviderScope(
          child: Ps5ChromeScope(
            enabled: true,
            child: MaterialApp(
              home: PlayerScreen(
                gameId: 'fixture',
                title: 'Fixture Game',
                projectPath: 'unused',
                source: GameSource.directory,
                translationEnabled: false,
                translationPatchPath: '',
                environmentPatchEnabled: false,
                ps5BigScreen: true,
                addedAt: DateTime(2026),
                runtimeOverride: runtime,
              ),
            ),
          ),
        ),
      );

      await _pumpUntilReady(tester);
      expect(FocusManager.instance.primaryFocus?.debugLabel, 'game-input');

      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pump();
      expect(runtime.keys, [(27, true), (27, false)]);
      expect(find.byKey(const ValueKey('ps5-player-menu')), findsNothing);

      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pump();
      expect(find.byKey(const ValueKey('ps5-player-menu')), findsOneWidget);

      runtime.keys.clear();
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pump();
      await tester.pump();
      expect(find.byKey(const ValueKey('ps5-player-menu')), findsNothing);
      expect(runtime.keys, isEmpty);
      expect(FocusManager.instance.primaryFocus?.debugLabel, 'game-input');

      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pump();
      expect(runtime.keys, [(27, true), (27, false)]);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds: 1));
    },
  );

  for (final scenario
      in <
        ({
          String name,
          _RecordingEngineRuntime Function() buildRuntime,
          String expectedMessage,
        })
      >[
        (
          name: 'uninitialized runtime',
          buildRuntime: () => _RecordingEngineRuntime(initialized: false),
          expectedMessage: '引擎初始化失败（Artemis）',
        ),
        (
          name: 'null prepareProject',
          buildRuntime: () => _RecordingEngineRuntime(prepareReturnsNull: true),
          expectedMessage: '项目资源挂载失败',
        ),
        (
          name: 'loadProjectBytes returns false',
          buildRuntime: () => _RecordingEngineRuntime(loadResult: false),
          expectedMessage: '项目加载失败',
        ),
        (
          name: 'initialize throws',
          buildRuntime: () =>
              _RecordingEngineRuntime(initializeError: StateError('boom')),
          expectedMessage: '游戏启动失败: Bad state: boom',
        ),
      ]) {
    testWidgets(
      'PlayerScreen exits pushed route on initialization failure (${scenario.name})',
      (tester) async {
        SharedPreferences.setMockInitialValues({});
        final runtime = scenario.buildRuntime();
        var pushed = false;
        var popped = false;

        await tester.pumpWidget(
          ProviderScope(
            child: CupertinoApp(
              localizationsDelegates: const [
                DefaultMaterialLocalizations.delegate,
                DefaultCupertinoLocalizations.delegate,
                DefaultWidgetsLocalizations.delegate,
              ],
              home: Builder(
                builder: (context) => Center(
                  child: CupertinoButton(
                    onPressed: () {
                      final route = PlayerPageRoute<void>(
                        builder: (_) => wrapPlayerRoute(
                          PlayerScreen(
                            gameId: 'fixture',
                            projectPath: 'unused',
                            source: GameSource.directory,
                            translationEnabled: false,
                            translationPatchPath: '',
                            environmentPatchEnabled: false,
                            addedAt: DateTime(2026),
                            runtimeOverride: runtime,
                          ),
                        ),
                      );
                      pushed = true;
                      unawaited(route.popped.then((_) => popped = true));
                      Navigator.of(context, rootNavigator: true).push(route);
                    },
                    child: const Text('launch'),
                  ),
                ),
              ),
            ),
          ),
        );

        await tester.tap(find.text('launch'));
        expect(pushed, isTrue);
        await _pumpUntil(
          tester,
          () => popped && find.byType(PlayerScreen).evaluate().isEmpty,
        );
        await tester.pump();

        expect(find.byType(PlayerScreen), findsNothing);
        expect(find.text('launch'), findsOneWidget);
        expect(find.text(scenario.expectedMessage), findsOneWidget);

        await tester.pump(const Duration(seconds: 4));
      },
    );
  }

  testWidgets(
    'Big screen PlayerScreen ends session and notifies on initialization failure',
    (tester) async {
      SharedPreferences.setMockInitialValues({});
      await tester.binding.setSurfaceSize(const Size(1600, 1000));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final runtime = _RecordingEngineRuntime(prepareReturnsNull: true);
      var sessionEndedCount = 0;
      var active = true;

      await tester.pumpWidget(
        ProviderScope(
          child: Ps5ChromeScope(
            enabled: true,
            child: MaterialApp(
              home: StatefulBuilder(
                builder: (context, setState) => active
                    ? PlayerScreen(
                        gameId: 'fixture',
                        title: 'Fixture Game',
                        projectPath: 'unused',
                        source: GameSource.directory,
                        translationEnabled: false,
                        translationPatchPath: '',
                        environmentPatchEnabled: false,
                        ps5BigScreen: true,
                        onSessionEnded: () {
                          sessionEndedCount++;
                          setState(() => active = false);
                        },
                        addedAt: DateTime(2026),
                        runtimeOverride: runtime,
                      )
                    : const Text('home'),
              ),
            ),
          ),
        ),
      );

      await _pumpUntil(
        tester,
        () => sessionEndedCount == 1 && find.text('home').evaluate().isNotEmpty,
      );

      expect(sessionEndedCount, 1);
      expect(find.byType(PlayerScreen), findsNothing);
      expect(
        find.byKey(const ValueKey('ps5-big-screen-toast')),
        findsOneWidget,
      );
      expect(find.text('项目资源挂载失败'), findsOneWidget);

      await tester.pump(const Duration(seconds: 4));
    },
  );
}

Future<void> _pumpUntil(WidgetTester tester, bool Function() predicate) async {
  for (var i = 0; i < 40; i++) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 10)),
    );
    await tester.pump(const Duration(milliseconds: 30));
    if (predicate()) return;
  }
}

Future<void> _pumpUntilReady(WidgetTester tester) => _pumpUntil(
  tester,
  () =>
      FocusManager.instance.primaryFocus?.debugLabel == 'game-input' &&
      find.byType(Texture).evaluate().isNotEmpty,
);

class _PlayerPage extends StatelessWidget {
  const _PlayerPage();

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: Center(
        child: TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('exit'),
        ),
      ),
    );
  }
}

class _DeferredSettings extends SettingsNotifier {
  _DeferredSettings(this._deferred);
  final Future<void> _deferred;
  Future<void> get loaded => super.ready;
  @override
  Future<void> get ready => _deferred;
}

final class _TestPathProvider extends PathProviderPlatform {
  _TestPathProvider(this.path);

  final String path;

  @override
  Future<String?> getApplicationSupportPath() async => path;

  @override
  Future<String?> getApplicationDocumentsPath() async => path;
}

class _RecordingEngineRuntime extends UnsupportedEngineRuntime
    implements AsyncTextureRuntime {
  _RecordingEngineRuntime({
    this.initialized = true,
    this.initializeError,
    this.prepareReturnsNull = false,
    this.loadResult = true,
  }) : super(GameEngineKind.art3m1s);

  final bool initialized;
  final Object? initializeError;
  final bool prepareReturnsNull;
  final bool loadResult;
  final keys = <(int keyCode, bool pressed)>[];
  int _textureWidth = 64;
  int _textureHeight = 64;

  @override
  bool get isInitialized => initialized;

  @override
  Future<void> initialize() async {
    if (initializeError != null) throw initializeError!;
  }

  @override
  int get stageWidth => 64;

  @override
  int get stageHeight => 64;

  @override
  bool get requiresSharedTexture => true;

  @override
  bool get hasActiveSharedTexture => true;

  @override
  int? get sharedTextureId => 1;

  @override
  int get sharedTextureWidth => _textureWidth;

  @override
  int get sharedTextureHeight => _textureHeight;

  @override
  Future<Uint8List?> prepareProject({
    required String projectPath,
    required bool isArchive,
    required bool environmentPatchEnabled,
    required String platform,
  }) async {
    if (prepareReturnsNull) return null;
    return Uint8List.fromList('[WINDOWS]\nWIDTH=64\nHEIGHT=64\n'.codeUnits);
  }

  @override
  FutureOr<bool> loadProjectBytes(
    Uint8List iniContent, {
    String platform = 'WINDOWS',
  }) => loadResult;

  @override
  Future<int?> enableSharedTexture({
    int? outputWidth,
    int? outputHeight,
  }) async {
    _textureWidth = outputWidth ?? 64;
    _textureHeight = outputHeight ?? 64;
    return 1;
  }

  @override
  Future<bool> advanceTextureBatch(Iterable<int> frameDeltasMs) async => true;

  @override
  void feedKey(int keyCode, bool pressed) {
    keys.add((keyCode, pressed));
  }
}
