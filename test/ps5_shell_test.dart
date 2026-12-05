import 'dart:io';

import 'package:art3m1s/adaptive/ps5_chrome.dart';
import 'package:art3m1s/adaptive/ps5_menu.dart';
import 'package:art3m1s/controllers/ps5_input.dart';
import 'package:art3m1s/models/game_engine.dart';
import 'package:art3m1s/models/game_entry.dart';
import 'package:art3m1s/providers/library_provider.dart';
import 'package:art3m1s/services/storage_service.dart';
import 'package:art3m1s/shell/ps5_game_library.dart';
import 'package:art3m1s/shell/ps5_shell.dart';
import 'package:art3m1s/widgets/ps5_big_screen_intro.dart';
import 'package:art3m1s/widgets/ps5_file_picker.dart';
import 'package:art3m1s/widgets/render_resolution_dialog.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  testWidgets('remove confirmation uses Material text styles', (tester) async {
    const message = '确定从库中移除该游戏吗？';
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) => Scaffold(
            body: TextButton(
              onPressed: () => showPs5Confirm(
                context,
                title: '移除项目',
                message: message,
                destructive: true,
              ),
              child: const Text('打开确认框'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('打开确认框'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 180));
    final text = tester.widget<RichText>(
      find.descendant(of: find.text(message), matching: find.byType(RichText)),
    );
    expect(text.text.style?.decoration, isNot(TextDecoration.underline));
  });

  test('gamepad keys map to PS5 semantic actions', () {
    expect(
      ps5InputAction(LogicalKeyboardKey.gameButtonA),
      Ps5InputAction.accept,
    );
    expect(
      ps5InputAction(LogicalKeyboardKey.gameButton8),
      Ps5InputAction.accept,
    );
    expect(ps5InputAction(LogicalKeyboardKey.gameButtonB), Ps5InputAction.back);
    expect(ps5InputAction(LogicalKeyboardKey.gameButton9), Ps5InputAction.back);
    expect(ps5InputAction(LogicalKeyboardKey.gameButton16), Ps5InputAction.up);
    expect(
      ps5InputAction(LogicalKeyboardKey.gameButtonStart),
      Ps5InputAction.menu,
    );
  });

  testWidgets('PS5 file picker confirms with a gamepad key', (tester) async {
    final root = Directory.systemTemp.createTempSync('ps5-picker-test');
    Directory('${root.path}${Platform.pathSeparator}game-a').createSync();
    String? selected;
    addTearDown(() {
      if (root.existsSync()) root.deleteSync(recursive: true);
    });

    await tester.pumpWidget(
      MaterialApp(
        home: Ps5ChromeScope(
          enabled: true,
          child: Builder(
            builder: (context) {
              return Scaffold(
                body: Center(
                  child: TextButton(
                    onPressed: () async {
                      selected = await showPs5FilePicker(
                        context,
                        mode: Ps5FilePickerMode.directory,
                        title: '选择游戏文件夹',
                        initialDirectory: root.path,
                      );
                    },
                    child: const Text('open'),
                  ),
                ),
              );
            },
          ),
        ),
      ),
    );
    await tester.tap(find.text('open'));
    await tester.pump();
    for (var attempt = 0; attempt < 20; attempt++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 20)),
      );
      await tester.pump();
      if (find.text('game-a').evaluate().isNotEmpty) break;
    }
    expect(find.byKey(const ValueKey('ps5-file-picker')), findsOneWidget);
    expect(find.text('game-a'), findsOneWidget);

    await tester.sendKeyEvent(LogicalKeyboardKey.gameButtonA);
    await tester.pumpAndSettle();
    expect(selected, root.path);
    expect(find.byKey(const ValueKey('ps5-file-picker')), findsNothing);
  });

  testWidgets('Game Library replaces Media and exposes the PS5 filter menu', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues({});
    await tester.binding.setSurfaceSize(const Size(1600, 1000));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          libraryProvider.overrideWith(
            (ref) => _FakeLibraryNotifier([
              GameEntry(
                name: 'Library sample',
                path: '/tmp/library-sample',
                source: GameSource.directory,
                engine: GameEngineKind.art3m1s,
                addedAt: DateTime(2026, 9, 13),
                screenshotPath: File(
                  'assets/branding/art3m1s-logo-v1.png',
                ).absolute.path,
              ),
            ]),
          ),
        ],
        child: const Ps5ShellApp(),
      ),
    );
    await tester.pump();
    await tester.pump(
      ps5BigScreenIntroDuration + const Duration(milliseconds: 50),
    );

    expect(find.text('Media'), findsNothing);
    expect(find.text('资源库'), findsOneWidget);
    expect(find.byType(Ps5FocusShine), findsWidgets);
    final carousel = tester.widget<Focus>(
      find.byWidgetPredicate(
        (widget) =>
            widget is Focus &&
            widget.focusNode?.debugLabel == 'PS5 home carousel',
      ),
    );
    expect(carousel.focusNode?.hasFocus, isTrue);
    expect(find.text('上次游玩'), findsOneWidget);
    expect(find.text('加入资料库'), findsOneWidget);
    expect(find.text('运行引擎'), findsOneWidget);
    expect(find.text('来源'), findsNothing);
    expect(
      tester
          .widget<AnimatedOpacity>(
            find.byKey(const ValueKey('ps5-home-top-bar-opacity')),
          )
          .opacity,
      1,
    );
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 250));
    await tester.pump();
    expect(find.text('添加游戏'), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 250));
    await tester.pump();
    expect(find.text('添加游戏'), findsNothing);
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pump(const Duration(milliseconds: 250));
    expect(find.text('添加游戏'), findsNothing);
    final carouselOpacity = tester.widget<AnimatedOpacity>(
      find.ancestor(
        of: find.byKey(const ValueKey('ps5-game-tile-/tmp/library-sample')),
        matching: find.byType(AnimatedOpacity),
      ),
    );
    expect(carouselOpacity.opacity, 0);
    expect(
      tester
          .widget<AnimatedOpacity>(
            find.byKey(const ValueKey('ps5-home-top-bar-opacity')),
          )
          .opacity,
      0,
    );
    expect(find.byTooltip('搜索'), findsOneWidget);
    expect(find.byTooltip('设置'), findsOneWidget);
    expect(
      tester
          .widget<Ps5IconButton>(
            find.ancestor(
              of: find.byTooltip('搜索'),
              matching: find.byType(Ps5IconButton),
            ),
          )
          .size,
      60,
    );
    expect(
      find.byKey(const ValueKey('ps5-home-screenshot-/tmp/library-sample')),
      findsOneWidget,
    );
    final collapsedCover = tester.widget<AnimatedPositioned>(
      find.byKey(const ValueKey('ps5-collapsed-game-cover')),
    );
    expect(collapsedCover.left, 56);
    expect(collapsedCover.top, 24);
    expect(collapsedCover.width, 78);
    await tester.pump(const Duration(milliseconds: 500));
    expect(
      tester
          .getRect(
            find.byKey(
              const ValueKey('ps5-home-screenshot-/tmp/library-sample'),
            ),
          )
          .left,
      closeTo(56, 0.1),
    );

    final playAction = tester.widget<FocusableActionDetector>(
      find.byWidgetPredicate(
        (widget) =>
            widget is FocusableActionDetector &&
            widget.focusNode?.debugLabel == 'PS5 home play action',
      ),
    );
    final moreAction = tester.widget<FocusableActionDetector>(
      find.byWidgetPredicate(
        (widget) =>
            widget is FocusableActionDetector &&
            widget.focusNode?.debugLabel == 'PS5 home more action',
      ),
    );
    final screenshotAction = tester.widget<FocusableActionDetector>(
      find.descendant(
        of: find.byKey(
          const ValueKey('ps5-home-screenshot-/tmp/library-sample'),
        ),
        matching: find.byType(FocusableActionDetector),
      ),
    );
    expect(playAction.focusNode?.hasFocus, isTrue);
    expect(screenshotAction.focusNode?.hasFocus, isFalse);

    // 左右键只在操作按钮排内移动，最右侧不能越到上方截图。
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
    await tester.pump();
    expect(moreAction.focusNode?.hasFocus, isTrue);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
    await tester.pump();
    expect(moreAction.focusNode?.hasFocus, isTrue);
    expect(screenshotAction.focusNode?.hasFocus, isFalse);

    // 从任一操作按钮按上方向键进入当前游戏截图。
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
    await tester.pump();
    expect(screenshotAction.focusNode?.hasFocus, isTrue);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pump();
    expect(
      find.byKey(const ValueKey('ps5-screenshot-preview')),
      findsOneWidget,
    );
    expect(
      tester
          .widget<AnimatedOpacity>(
            find.byKey(const ValueKey('ps5-home-top-bar-chrome-opacity')),
          )
          .opacity,
      0,
    );
    final previewImage = tester.widget<Image>(
      find.descendant(
        of: find.byKey(const ValueKey('ps5-screenshot-preview')),
        matching: find.byType(Image),
      ),
    );
    expect(previewImage.alignment, Alignment.center);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pump();
    expect(find.byKey(const ValueKey('ps5-screenshot-preview')), findsNothing);
    expect(
      tester
          .widget<AnimatedOpacity>(
            find.byKey(const ValueKey('ps5-home-top-bar-chrome-opacity')),
          )
          .opacity,
      1,
    );
    expect(screenshotAction.focusNode?.hasFocus, isTrue);
    // 截图卡继续按 Tab 回到轮播；方向上键也保留同样的返回语义。
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 250));
    expect(
      tester
          .widget<AnimatedOpacity>(
            find.ancestor(
              of: find.byKey(
                const ValueKey('ps5-game-tile-/tmp/library-sample'),
              ),
              matching: find.byType(AnimatedOpacity),
            ),
          )
          .opacity,
      1,
    );
    expect(
      tester
          .widget<AnimatedOpacity>(
            find.byKey(const ValueKey('ps5-home-top-bar-opacity')),
          )
          .opacity,
      1,
    );

    await tester.tapAt(
      tester.getCenter(
        find.byKey(const ValueKey('ps5-game-tile-/tmp/library-sample')),
      ),
      buttons: kSecondaryMouseButton,
    );
    await tester.pump(const Duration(milliseconds: 220));
    expect(find.byKey(const ValueKey('ps5-list-menu')), findsNothing);

    await tester.tap(find.byTooltip('项目操作'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 220));
    expect(find.byKey(const ValueKey('ps5-list-menu')), findsOneWidget);
    expect(
      find.descendant(
        of: find.byKey(const ValueKey('ps5-list-menu')),
        matching: find.text('开始游戏'),
      ),
      findsOneWidget,
    );
    expect(find.byType(PopupMenuItem<int>), findsNothing);
    final heroMenu = tester.getRect(
      find.byKey(const ValueKey('ps5-list-menu')),
    );
    final heroMenuButton = tester.getRect(find.byTooltip('项目操作'));
    expect(heroMenu.left, greaterThan(heroMenuButton.right));
    await tester.tapAt(const Offset(1500, 900));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 220));

    await tester.tap(find.text('资源库'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 450));
    expect(find.byKey(const ValueKey('ps5-game-library-page')), findsOneWidget);
    expect(find.text('全部游戏'), findsOneWidget);
    expect(find.text('已安装'), findsWidgets);
    expect(find.text('Kirikiri'), findsOneWidget);
    expect(
      FocusManager.instance.primaryFocus?.debugLabel,
      'PS5 library tab collection',
    );
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
    await tester.pump();
    expect(
      FocusManager.instance.primaryFocus?.debugLabel,
      'PS5 library tab installed',
    );
    await tester.sendKeyEvent(LogicalKeyboardKey.gameButtonA);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 470));
    expect(
      FocusManager.instance.primaryFocus?.debugLabel,
      'PS5 library tab installed',
    );

    await tester.tapAt(
      tester.getCenter(
        find.byKey(const ValueKey('ps5-game-library-tile-/tmp/library-sample')),
      ),
      buttons: kSecondaryMouseButton,
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 250));
    final gridMenu = tester.getRect(
      find.byKey(const ValueKey('ps5-list-menu')),
    );
    expect(gridMenu.center.dx, closeTo(800, 1));
    expect(gridMenu.center.dy, closeTo(500, 1));
    await tester.tapAt(const Offset(1500, 900));
    await tester.pump(const Duration(milliseconds: 220));

    await tester.tap(find.byKey(const ValueKey('ps5-library-filter-button')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 250));
    expect(find.byKey(const ValueKey('ps5-list-menu')), findsOneWidget);
    expect(find.text('排序方式'), findsWidgets);
    expect(find.text('筛选'), findsOneWidget);
    expect(find.text('最近游玩'), findsWidgets);
    expect(find.text('名称（A - Z）'), findsOneWidget);
    expect(find.text('名称（Z - A）'), findsOneWidget);
    expect(find.textContaining('Purchased Date'), findsNothing);
    final filterButton = tester.getRect(
      find.byKey(const ValueKey('ps5-library-filter-button')),
    );
    final filterMenu = tester.getRect(
      find.byKey(const ValueKey('ps5-list-menu')),
    );
    expect(filterMenu.left, greaterThan(filterButton.right));

    await tester.tapAt(const Offset(1500, 900));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 220));
    await tester.tap(find.text('主页'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 450));
    await tester.tap(find.byTooltip('设置'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.byKey(const ValueKey('ps5-settings-screen')), findsOneWidget);
    expect(find.text('关于 Art3m1s'), findsOneWidget);

    await tester.tap(find.text('关于 Art3m1s'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 450));
    expect(find.text('Flutter App'), findsOneWidget);
  });

  testWidgets('library engine tabs and filter share all supported engines', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(1080, 740));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          libraryProvider.overrideWith(
            (ref) => _FakeLibraryNotifier([
              for (final engine in GameEngineKind.values)
                GameEntry(
                  name: '${engine.label} sample',
                  path: '/fixture/${engine.id}',
                  source: GameSource.directory,
                  engine: engine,
                  addedAt: DateTime(2026, 9, 13),
                ),
              GameEntry(
                name: 'Artemis archive',
                path: '/fixture/archive.pfs',
                source: GameSource.pfsArchive,
                engine: GameEngineKind.art3m1s,
                addedAt: DateTime(2026, 9, 13),
              ),
            ]),
          ),
        ],
        child: MaterialApp(
          home: Scaffold(body: Ps5GameLibraryPage(onClose: () {})),
        ),
      ),
    );
    await tester.pump();

    Finder tab(String id) => find.byKey(ValueKey('ps5-library-tab-$id'));
    BoxDecoration tabDecoration(String id) {
      final indicator = tester.widget<AnimatedContainer>(
        find.descendant(of: tab(id), matching: find.byType(AnimatedContainer)),
      );
      return indicator.decoration! as BoxDecoration;
    }

    Color underline(String id) =>
        (tabDecoration(id).border! as Border).bottom.color;

    for (final engine in GameEngineKind.values) {
      expect(tab(engine.id), findsOneWidget);
    }
    expect(underline('collection'), Ps5Colors.text);
    await tester.tap(tab('art3m1s'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 470));
    expect(find.text('全部：2'), findsOneWidget);
    for (final path in ['art3m1s', 'archive.pfs']) {
      expect(
        find.byKey(ValueKey('ps5-game-library-tile-/fixture/$path')),
        findsOneWidget,
      );
    }
    await tester.ensureVisible(tab('sena'));
    await tester.tap(tab('sena'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 470));
    expect(underline('collection'), Colors.transparent);
    expect(underline('sena'), Ps5Colors.text);
    expect(find.text('全部：1'), findsOneWidget);
    expect(
      find.byKey(const ValueKey('ps5-game-library-tile-/fixture/sena')),
      findsOneWidget,
    );

    await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
    await tester.pump();
    expect(
      FocusManager.instance.primaryFocus?.debugLabel,
      'PS5 library tab katze',
    );
    expect(underline('katze'), Colors.transparent);
    expect(underline('sena'), Ps5Colors.text);
    await tester.sendKeyEvent(LogicalKeyboardKey.gameButtonA);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 470));
    expect(underline('katze'), Ps5Colors.text);
    expect(
      tabDecoration('katze').color ?? Colors.transparent,
      Colors.transparent,
    );
    expect(
      find.byKey(const ValueKey('ps5-game-library-tile-/fixture/katze')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey('ps5-game-library-tile-/fixture/sena')),
      findsNothing,
    );

    await tester.ensureVisible(tab('collection'));
    await tester.tap(tab('collection'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 470));
    final menu = find.byKey(const ValueKey('ps5-list-menu'));
    final filterButton = find.byKey(
      const ValueKey('ps5-library-filter-button'),
    );
    Future<void> openEngineFilter() async {
      await tester.tap(filterButton);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));
      await tester.tap(find.byKey(const ValueKey('ps5-menu-item-engine')));
      await tester.pump();
    }

    await openEngineFilter();
    expect(find.text('来源'), findsNothing);
    for (final engine in GameEngineKind.values) {
      expect(
        find.descendant(of: menu, matching: find.text(engine.label)),
        findsOneWidget,
      );
    }
    await tester.tap(
      find.descendant(of: menu, matching: find.text(GameEngineKind.sena.label)),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));
    expect(find.text('全部：1'), findsOneWidget);
    expect(
      find.byKey(const ValueKey('ps5-game-library-tile-/fixture/sena')),
      findsOneWidget,
    );

    await openEngineFilter();
    await tester.tap(find.descendant(of: menu, matching: find.text('全部')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));
    expect(find.text('全部：${GameEngineKind.values.length + 1}'), findsOneWidget);
  });

  testWidgets('only the dedicated exit control leaves big screen', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues({});
    await tester.binding.setSurfaceSize(const Size(1600, 1000));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    var exitCalls = 0;
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          libraryProvider.overrideWith(
            (ref) => _FakeLibraryNotifier([
              GameEntry(
                name: 'Library sample',
                path: '/tmp/library-sample',
                source: GameSource.directory,
                engine: GameEngineKind.art3m1s,
                addedAt: DateTime(2026, 9, 13),
              ),
            ]),
          ),
        ],
        child: Ps5ShellApp(
          onExitBigScreen: () async {
            exitCalls++;
            return true;
          },
        ),
      ),
    );
    await tester.pump();
    await tester.pump(
      ps5BigScreenIntroDuration + const Duration(milliseconds: 50),
    );

    // 首页按 Esc：不退出。
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(exitCalls, 0);

    // 三点菜单打开时按 B：关闭菜单，不退出。
    await tester.tap(find.byTooltip('项目操作'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 260));
    expect(find.byKey(const ValueKey('ps5-list-menu')), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.gameButtonB);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 260));
    expect(exitCalls, 0);
    expect(find.byKey(const ValueKey('ps5-list-menu')), findsNothing);

    // 三点菜单打开时按 Esc：关闭菜单，不退出。
    await tester.tap(find.byTooltip('项目操作'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 260));
    expect(find.byKey(const ValueKey('ps5-list-menu')), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 260));
    expect(exitCalls, 0);
    expect(find.byKey(const ValueKey('ps5-list-menu')), findsNothing);

    // 设置页打开时按 Esc：关闭设置页，不退出大屏。
    await tester.tap(find.byTooltip('设置'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 450));
    expect(find.byKey(const ValueKey('ps5-settings-screen')), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 450));
    expect(exitCalls, 0);
    expect(find.byKey(const ValueKey('ps5-settings-screen')), findsNothing);

    // 设置页打开时按手柄 B：关闭设置页，不退出大屏。
    await tester.tap(find.byTooltip('设置'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 450));
    expect(find.byKey(const ValueKey('ps5-settings-screen')), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.gameButtonB);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 450));
    expect(exitCalls, 0);
    expect(find.byKey(const ValueKey('ps5-settings-screen')), findsNothing);

    await tester.sendKeyEvent(LogicalKeyboardKey.gameButtonB);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(exitCalls, 0);

    await tester.tap(find.byTooltip('退出大屏模式'));
    await tester.pump();
    expect(exitCalls, 1);
  });

  testWidgets(
    'search jumps to game without filtering and B exits content mode',
    (tester) async {
      SharedPreferences.setMockInitialValues({});
      await tester.binding.setSurfaceSize(const Size(1600, 1000));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            libraryProvider.overrideWith(
              (ref) => _FakeLibraryNotifier([
                GameEntry(
                  name: 'Game Alpha',
                  path: '/tmp/game-alpha',
                  source: GameSource.directory,
                  engine: GameEngineKind.art3m1s,
                  addedAt: DateTime(2026, 9, 13),
                ),
                GameEntry(
                  name: 'Game Beta',
                  path: '/tmp/game-beta',
                  source: GameSource.directory,
                  engine: GameEngineKind.art3m1s,
                  addedAt: DateTime(2026, 9, 14),
                ),
              ]),
            ),
          ],
          child: const Ps5ShellApp(),
        ),
      );
      await tester.pump();
      await tester.pump(
        ps5BigScreenIntroDuration + const Duration(milliseconds: 50),
      );

      // 打开搜索并选择 Game Alpha：轮播应跳转到该项，且仍可切回 Game Beta。
      await tester.tap(find.byTooltip('搜索'));
      await tester.pump();
      await tester.tap(
        find
            .descendant(
              of: find.byType(ListView),
              matching: find.text('Game Alpha'),
            )
            .last,
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 550));
      expect(find.text('Game Alpha'), findsWidgets);

      await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 550));
      expect(find.text('Game Beta'), findsWidgets);

      // Tab 进入内容区后按手柄 B 键应返回轮播。
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pump(const Duration(milliseconds: 250));
      expect(
        tester
            .widget<AnimatedOpacity>(
              find.byKey(const ValueKey('ps5-home-top-bar-opacity')),
            )
            .opacity,
        0,
      );
      await tester.sendKeyEvent(LogicalKeyboardKey.gameButtonB);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(
        tester
            .widget<AnimatedOpacity>(
              find.byKey(const ValueKey('ps5-home-top-bar-opacity')),
            )
            .opacity,
        1,
      );
    },
  );

  testWidgets('PS5 render resolution dialog renders and dismisses with B', (
    tester,
  ) async {
    ({int width, int height})? result = (width: 1, height: 1);
    await tester.pumpWidget(
      Ps5ChromeScope(
        enabled: true,
        child: MaterialApp(
          home: Builder(
            builder: (context) => Scaffold(
              body: TextButton(
                onPressed: () async {
                  result = await showPs5RenderResolutionDialog(
                    context,
                    width: 1920,
                    height: 1080,
                  );
                },
                child: const Text('open-resolution'),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('open-resolution'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));
    expect(find.text('自定义输出分辨率'), findsOneWidget);
    expect(find.byType(Ps5Field), findsNWidgets(2));

    await tester.sendKeyEvent(LogicalKeyboardKey.gameButtonB);
    await tester.pumpAndSettle();
    expect(find.text('自定义输出分辨率'), findsNothing);
    expect(result, isNull);
  });

  testWidgets('PS5 list menu does not focus disabled footer on down arrow', (
    tester,
  ) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) => Scaffold(
            body: TextButton(
              onPressed: () => showPs5ListMenu<String>(
                context,
                sections: const [
                  Ps5MenuSection(
                    items: [Ps5MenuItem(id: 'sort', label: '排序方式')],
                  ),
                ],
                footerLabel: '重置筛选',
                footerEnabled: false,
              ),
              child: const Text('open-menu'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('open-menu'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));
    expect(
      find.descendant(
        of: find.byKey(const ValueKey('ps5-menu-item-sort')),
        matching: find.byKey(const ValueKey('ps5-menu-selected')),
      ),
      findsOneWidget,
    );

    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.pump();
    expect(
      find.descendant(
        of: find.byKey(const ValueKey('ps5-menu-item-sort')),
        matching: find.byKey(const ValueKey('ps5-menu-selected')),
      ),
      findsOneWidget,
    );
  });

  testWidgets(
    'PS5 file picker ignores files in directory mode and opens directories in file mode',
    (tester) async {
      final root = Directory.systemTemp.createTempSync('ps5-picker-modes');
      final sub = Directory('${root.path}${Platform.pathSeparator}sub')
        ..createSync();
      File('${root.path}${Platform.pathSeparator}notes.txt').createSync();
      File('${sub.path}${Platform.pathSeparator}inner.json').createSync();
      addTearDown(() {
        if (root.existsSync()) root.deleteSync(recursive: true);
      });

      Future<void> waitForText(String text) async {
        for (var attempt = 0; attempt < 20; attempt++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump();
          if (find.text(text).evaluate().isNotEmpty) return;
        }
        fail('Timed out waiting for $text');
      }

      String? dirResult;
      String? fileResult;
      await tester.pumpWidget(
        MaterialApp(
          home: Ps5ChromeScope(
            enabled: true,
            child: Builder(
              builder: (context) => Scaffold(
                body: Column(
                  children: [
                    TextButton(
                      onPressed: () async {
                        dirResult = await showPs5FilePicker(
                          context,
                          mode: Ps5FilePickerMode.directory,
                          title: '选择目录',
                          initialDirectory: root.path,
                        );
                      },
                      child: const Text('open-dir'),
                    ),
                    TextButton(
                      onPressed: () async {
                        fileResult = await showPs5FilePicker(
                          context,
                          mode: Ps5FilePickerMode.file,
                          title: '选择文件',
                          initialDirectory: root.path,
                          allowedExtensions: const {'json'},
                        );
                      },
                      child: const Text('open-file'),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      );

      // 目录模式下点击文件不应选中或返回文件路径。
      await tester.tap(find.text('open-dir'));
      await tester.pump();
      await waitForText('notes.txt');
      await tester.tap(find.text('notes.txt'));
      await tester.pump();
      await tester.tap(find.text('选择当前文件夹'));
      await tester.pumpAndSettle();
      expect(dirResult, root.path);

      // 文件模式下对子目录按确认键应进入子目录。
      await tester.tap(find.text('open-file'));
      await tester.pump();
      await waitForText('sub');
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.gameButtonA);
      await waitForText('inner.json');
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.gameButtonA);
      await tester.pumpAndSettle();
      expect(fileResult, '${sub.path}${Platform.pathSeparator}inner.json');
    },
  );

  testWidgets('Big Screen intro plays, blocks input, and unmounts cleanly', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues({});
    await tester.binding.setSurfaceSize(const Size(1600, 1000));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          libraryProvider.overrideWith(
            (ref) => _FakeLibraryNotifier([
              GameEntry(
                name: 'Intro sample',
                path: '/tmp/intro-sample',
                source: GameSource.directory,
                engine: GameEngineKind.art3m1s,
                addedAt: DateTime(2026, 9, 13),
              ),
            ]),
          ),
        ],
        child: const Ps5ShellApp(),
      ),
    );

    final introFinder = find.byKey(const ValueKey('ps5-big-screen-intro'));
    expect(introFinder, findsOneWidget);
    expect(
      find.descendant(of: introFinder, matching: find.byType(Text)),
      findsNothing,
    );
    // 过场在开机音效开始播放后的下一帧起步。
    await tester.pump();

    await tester.pump(const Duration(milliseconds: 450));
    expect(introFinder, findsOneWidget);
    await tester.tap(find.byTooltip('搜索'), warnIfMissed: false);
    await tester.pump();
    expect(find.text('搜索游戏库'), findsNothing);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
    await tester.pump();
    expect(find.text('添加游戏'), findsNothing);

    await tester.pump(const Duration(milliseconds: 550));
    expect(introFinder, findsOneWidget);

    await tester.pump(const Duration(milliseconds: 2650));
    expect(introFinder, findsNothing);

    final carousel = tester.widget<Focus>(
      find.byWidgetPredicate(
        (widget) =>
            widget is Focus &&
            widget.focusNode?.debugLabel == 'PS5 home carousel',
      ),
    );
    expect(carousel.focusNode?.hasFocus, isTrue);

    await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 250));
    expect(find.text('添加游戏'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'home shows only the 8 most recent games and search opens older games in library',
    (tester) async {
      SharedPreferences.setMockInitialValues({});
      await tester.binding.setSurfaceSize(const Size(1600, 1000));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final entries = [
        for (var i = 1; i <= 10; i++)
          GameEntry(
            name: 'Recent Game $i',
            path: '/tmp/recent-$i',
            source: GameSource.directory,
            engine: GameEngineKind.art3m1s,
            addedAt: DateTime(2026, 9, i),
            // 让最早加入的 1 号最近游玩过，验证按 lastPlayedAt ?? addedAt 排序。
            lastPlayedAt: i == 1 ? DateTime(2026, 10, 1) : null,
          ),
      ];

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            libraryProvider.overrideWith(
              (ref) => _FakeLibraryNotifier(entries),
            ),
          ],
          child: const Ps5ShellApp(),
        ),
      );
      await tester.pump();
      await tester.pump(
        ps5BigScreenIntroDuration + const Duration(milliseconds: 50),
      );

      // 主页仅显示最近游玩/添加的前 8 个（1、10..4），2 和 3 不在主页。
      expect(
        find.byKey(const ValueKey('ps5-game-tile-/tmp/recent-1')),
        findsOneWidget,
      );
      for (var i = 4; i <= 10; i++) {
        expect(
          find.byKey(ValueKey('ps5-game-tile-/tmp/recent-$i')),
          findsOneWidget,
        );
      }
      expect(
        find.byKey(const ValueKey('ps5-game-tile-/tmp/recent-2')),
        findsNothing,
      );
      expect(
        find.byKey(const ValueKey('ps5-game-tile-/tmp/recent-3')),
        findsNothing,
      );

      // 资源库仍包含全部 10 个游戏。
      await tester.tap(find.text('资源库'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 470));
      expect(find.text('全部：10'), findsOneWidget);

      // 回到主页后搜索不在前 8 内的旧游戏，应切到资源库并定位到该卡片。
      await tester.tap(find.text('主页'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 470));
      await tester.tap(find.byTooltip('搜索'));
      await tester.pump();
      await tester.tap(
        find
            .descendant(
              of: find.byType(ListView),
              matching: find.text('Recent Game 2'),
            )
            .last,
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));
      expect(
        find.byKey(const ValueKey('ps5-game-library-page')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('ps5-game-library-tile-/tmp/recent-2')),
        findsOneWidget,
      );
    },
  );

  testWidgets(
    'selecting add game switches to dedicated add backdrop without keeping previous game state',
    (tester) async {
      SharedPreferences.setMockInitialValues({});
      await tester.binding.setSurfaceSize(const Size(1600, 1000));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            libraryProvider.overrideWith(
              (ref) => _FakeLibraryNotifier([
                GameEntry(
                  name: 'Game With Shot',
                  path: '/tmp/game-with-shot',
                  source: GameSource.directory,
                  engine: GameEngineKind.art3m1s,
                  addedAt: DateTime(2026, 9, 13),
                  screenshotPath: File(
                    'assets/branding/art3m1s-logo-v1.png',
                  ).absolute.path,
                ),
              ]),
            ),
          ],
          child: const Ps5ShellApp(),
        ),
      );
      await tester.pump();
      await tester.pump(
        ps5BigScreenIntroDuration + const Duration(milliseconds: 50),
      );

      expect(
        find.byKey(const ValueKey('ps5-hero-/tmp/game-with-shot')),
        findsOneWidget,
      );
      expect(find.text('上次游玩'), findsOneWidget);

      await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 250));
      await tester.pump(const Duration(milliseconds: 350));

      expect(find.byKey(const ValueKey('ps5-hero-add')), findsOneWidget);
      expect(
        find.byKey(const ValueKey('ps5-hero-/tmp/game-with-shot')),
        findsNothing,
      );
      expect(find.text('上次游玩'), findsNothing);
      expect(
        find.byKey(const ValueKey('ps5-home-screenshot-/tmp/game-with-shot')),
        findsNothing,
      );
      expect(find.text('导入本地游戏项目'), findsOneWidget);
      expect(find.text('选择游戏文件夹'), findsOneWidget);
    },
  );
}

class _FakeLibraryNotifier extends LibraryNotifier {
  _FakeLibraryNotifier(List<GameEntry> entries)
    : super(StorageService.instance) {
    state = entries;
  }
}
