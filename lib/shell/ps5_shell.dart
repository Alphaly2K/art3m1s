import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../adaptive/feedback.dart';
import '../adaptive/ps5_chrome.dart';
import '../adaptive/ps5_menu.dart';
import '../adaptive/ps5_sounds.dart';
import '../controllers/library_actions.dart';
import '../controllers/ps5_input.dart';
import '../controllers/ps5_game_sessions.dart';
import '../models/game_engine.dart';
import '../models/game_entry.dart';
import '../models/render_backend.dart';
import '../models/render_output.dart';
import '../providers/library_provider.dart';
import '../providers/settings_provider.dart';
import '../screens/translation_settings_ps5.dart';
import '../screens/player_screen.dart';
import '../services/app_info.dart';
import '../services/logger.dart';
import '../widgets/debug_overlay_host.dart';
import '../widgets/license_data.dart';
import '../widgets/ps5_big_screen_intro.dart';
import '../widgets/ps5_cover_art.dart';
import '../widgets/ps5_osk.dart';
import '../widgets/render_resolution_dialog.dart';
import 'ps5_game_library.dart';

/// 桌面平台的 PS5 风格大屏壳。
///
/// 三平台共用同一套深色大屏布局，输入同时接受鼠标、键盘与手柄按键。
class Ps5ShellApp extends StatelessWidget {
  const Ps5ShellApp({super.key, this.onExitBigScreen});

  final Future<bool> Function()? onExitBigScreen;

  @override
  Widget build(BuildContext context) {
    return Ps5ChromeScope(
      enabled: true,
      child: MaterialApp(
        title: 'Art3m1s',
        debugShowCheckedModeBanner: false,
        themeMode: ThemeMode.dark,
        theme: _ps5Theme(),
        darkTheme: _ps5Theme(),
        builder: (context, child) {
          return Shortcuts(
            shortcuts: ps5GamepadShortcuts,
            child: child ?? const SizedBox.shrink(),
          );
        },
        home: DebugOverlayHost(
          child: _Ps5SessionHost(onExitBigScreen: onExitBigScreen),
        ),
      ),
    );
  }

  ThemeData _ps5Theme() {
    final scheme = const ColorScheme.dark(
      primary: Ps5Colors.accent,
      secondary: Ps5Colors.blue,
      surface: Ps5Colors.backgroundRaised,
      error: Ps5Colors.danger,
    );
    return ThemeData(
      brightness: Brightness.dark,
      colorScheme: scheme,
      scaffoldBackgroundColor: Ps5Colors.background,
      useMaterial3: true,
      splashFactory: InkSparkle.splashFactory,
      dividerColor: Ps5Colors.line,
      dialogTheme: const DialogThemeData(
        backgroundColor: Ps5Colors.panelStrong,
        surfaceTintColor: Colors.transparent,
      ),
      scrollbarTheme: ScrollbarThemeData(
        thumbColor: WidgetStatePropertyAll(
          Ps5Colors.textMuted.withValues(alpha: 0.45),
        ),
        trackColor: const WidgetStatePropertyAll(Colors.transparent),
        radius: const Radius.circular(99),
        thickness: const WidgetStatePropertyAll(4),
      ),
    );
  }
}

class _Ps5SessionHost extends ConsumerStatefulWidget {
  const _Ps5SessionHost({this.onExitBigScreen});

  final Future<bool> Function()? onExitBigScreen;

  @override
  ConsumerState<_Ps5SessionHost> createState() => _Ps5SessionHostState();
}

class _Ps5SessionHostState extends ConsumerState<_Ps5SessionHost> {
  final Ps5GameSessionRegistry _sessions = Ps5GameSessionRegistry();
  final _handoff = Ps5GameSessionHandoff();
  final _homeFocus = FocusScopeNode(debugLabel: 'PS5 home');

  void _activate(GameEntry entry) {
    setState(() => _sessions.activate(entry));
  }

  void _freezeToHome(String gameId) {
    if (_sessions.activeSessionId != gameId) return;
    setState(() => _sessions.freezeToHome(gameId));
    _restoreHomeFocus();
  }

  void _endSession(String gameId) {
    final wasActive = _sessions.activeSessionId == gameId;
    setState(() => _sessions.remove(gameId));
    if (wasActive) _restoreHomeFocus();
  }

  void _restoreHomeFocus() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted &&
          _sessions.activeSessionId == null &&
          ModalRoute.of(context)?.isCurrent == true) {
        _homeFocus.requestFocus();
      }
    });
  }

  @override
  void dispose() {
    _homeFocus.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    ref.listen<List<GameEntry>>(libraryProvider, (previous, next) {
      final prevActive = _sessions.activeSessionId;
      if (_sessions.syncLibrary(next)) {
        setState(() {});
        if (prevActive != null && _sessions.activeSessionId == null) {
          _restoreHomeFocus();
        }
      }
    });
    final activeId = _sessions.activeSessionId;
    return Ps5GameSessionScope(
      activeSessionId: activeId,
      sessionIds: _sessions.sessionIds,
      activate: _activate,
      closeSession: _endSession,
      child: Stack(
        fit: StackFit.expand,
        children: [
          Offstage(
            offstage: activeId != null,
            child: TickerMode(
              enabled: activeId == null,
              child: FocusScope(
                node: _homeFocus,
                canRequestFocus: activeId == null,
                descendantsAreFocusable: activeId == null,
                child: _Ps5Home(onExitBigScreen: widget.onExitBigScreen),
              ),
            ),
          ),
          for (final session in _sessions.sessions)
            Offstage(
              key: ValueKey('ps5-session-${session.entry.id}'),
              offstage: activeId != session.entry.id,
              child: TickerMode(
                enabled: activeId == session.entry.id,
                child: ExcludeFocus(
                  excluding: activeId != session.entry.id,
                  child: PlayerScreen(
                    key: ValueKey('ps5-player-${session.entry.id}'),
                    gameId: session.entry.id,
                    title: session.entry.displayNameOrName,
                    projectPath: session.entry.path,
                    source: session.entry.source,
                    engine: session.entry.engine,
                    translationEnabled: session.entry.translationEnabled,
                    translationPatchPath: session.entry.translationPatchPath,
                    environmentPatchEnabled:
                        session.entry.environmentPatchEnabled,
                    ps5BigScreen: true,
                    sessionState: session.state,
                    sessionHandoff: _handoff,
                    onFreezeToHome: () => _freezeToHome(session.entry.id),
                    onSessionEnded: () => _endSession(session.entry.id),
                    addedAt: session.entry.addedAt,
                    lastPlayedAt: session.entry.lastPlayedAt,
                    screenshotPath: session.entry.screenshotPath,
                    inputGate: session.entry.inputGate,
                    fontOverridePath: session.entry.fontOverridePath,
                    fontOverrideFilePath: session.entry.fontOverrideFilePath,
                    reportedOs: session.entry.reportedOs,
                    runtimePlatform: session.entry.runtimePlatform,
                    krkrEntryXp3: session.entry.krkrEntryXp3,
                    katzeScriptEncoding: session.entry.katzeScriptEncoding,
                    manifestPath: session.entry.manifestPath,
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }
}

class _Ps5Home extends ConsumerStatefulWidget {
  const _Ps5Home({this.onExitBigScreen});

  final Future<bool> Function()? onExitBigScreen;

  @override
  ConsumerState<_Ps5Home> createState() => _Ps5HomeState();
}

class _Ps5HomeState extends ConsumerState<_Ps5Home>
    with SingleTickerProviderStateMixin {
  int _tab = 0;
  bool _searchOpen = false;
  bool _homeContentMode = false;
  bool _homeScreenshotPreviewOpen = false;
  ({String path, int token})? _jumpTarget;
  ({String path, int token})? _libraryJumpTarget;
  int _jumpToken = 0;
  late final AnimationController _intro;
  late final Animation<double> _introFade;
  late final Animation<double> _introScale;
  late final Animation<Offset> _introSlide;
  bool _introActive = true;

  @override
  void initState() {
    super.initState();
    const orbitCurve = Interval(0.875, 1.0, curve: Cubic(0.22, 1.0, 0.36, 1.0));
    _intro = AnimationController(
      vsync: this,
      duration: ps5BigScreenIntroDuration,
    )..addStatusListener(_handleIntroStatus);
    unawaited(
      Ps5UiSounds.boot().whenComplete(() {
        if (mounted) _intro.forward();
      }),
    );
    _introFade = CurvedAnimation(parent: _intro, curve: orbitCurve);
    _introScale = Tween<double>(
      begin: 1.02,
      end: 1.0,
    ).animate(CurvedAnimation(parent: _intro, curve: orbitCurve));
    _introSlide = Tween<Offset>(
      begin: const Offset(0, 0.008),
      end: Offset.zero,
    ).animate(CurvedAnimation(parent: _intro, curve: orbitCurve));
  }

  void _handleIntroStatus(AnimationStatus status) {
    if (status == AnimationStatus.completed && _introActive && mounted) {
      setState(() => _introActive = false);
    }
  }

  @override
  void dispose() {
    Ps5UiSounds.stopBoot();
    _intro.removeStatusListener(_handleIntroStatus);
    _intro.dispose();
    super.dispose();
  }

  void _openSettings() {
    unawaited(
      Navigator.of(
        context,
      ).push<void>(_ps5SettingsRoute(const _Ps5SettingsHome())),
    );
  }

  void _openAbout() {
    unawaited(
      Navigator.of(context).push<void>(
        _ps5SettingsRoute(
          const Ps5SettingsFrame(title: '关于', child: _Ps5AboutPage()),
        ),
      ),
    );
  }

  void _setHomeContentMode(bool value) {
    if (_homeContentMode == value) return;
    setState(() => _homeContentMode = value);
  }

  void _setTab(int value) {
    if (_tab == value) return;
    setState(() {
      _tab = value;
      if (value != 0) {
        _homeContentMode = false;
        _homeScreenshotPreviewOpen = false;
      }
    });
  }

  KeyEventResult _handleRootKey(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent && event is! KeyRepeatEvent) {
      return KeyEventResult.ignored;
    }
    if (_introActive) return KeyEventResult.handled;
    final action = ps5InputAction(event.logicalKey);
    if (_searchOpen && action == Ps5InputAction.back) {
      setState(() => _searchOpen = false);
      return KeyEventResult.handled;
    }
    if (action == Ps5InputAction.back) return KeyEventResult.handled;
    return KeyEventResult.ignored;
  }

  @override
  Widget build(BuildContext context) {
    final games = ref.watch(libraryProvider);
    return Actions(
      actions: {
        Ps5PreviousSectionIntent: CallbackAction<Ps5PreviousSectionIntent>(
          onInvoke: (_) {
            if (_introActive || _searchOpen || _homeScreenshotPreviewOpen) {
              return null;
            }
            _setTab((_tab - 1) % 2);
            return null;
          },
        ),
        Ps5NextSectionIntent: CallbackAction<Ps5NextSectionIntent>(
          onInvoke: (_) {
            if (_introActive || _searchOpen || _homeScreenshotPreviewOpen) {
              return null;
            }
            _setTab((_tab + 1) % 2);
            return null;
          },
        ),
        Ps5MenuIntent: CallbackAction<Ps5MenuIntent>(
          onInvoke: (_) {
            if (_introActive || _searchOpen || _homeScreenshotPreviewOpen) {
              return null;
            }
            Ps5UiSounds.confirm();
            _openSettings();
            return null;
          },
        ),
      },
      child: Focus(
        canRequestFocus: false,
        onKeyEvent: _handleRootKey,
        child: Scaffold(
          backgroundColor: Ps5Colors.background,
          body: Stack(
            children: [
              const Positioned.fill(
                child: ColoredBox(color: Ps5Colors.background),
              ),
              ExcludeFocus(
                excluding: _searchOpen || _introActive,
                child: IgnorePointer(
                  ignoring: _introActive,
                  child: FadeTransition(
                    opacity: _introFade,
                    child: ScaleTransition(
                      scale: _introScale,
                      child: SlideTransition(
                        position: _introSlide,
                        child: SafeArea(
                          child: FocusTraversalGroup(
                            policy: OrderedTraversalPolicy(),
                            child: Stack(
                              children: [
                                Positioned.fill(
                                  child: FocusTraversalOrder(
                                    order: const NumericFocusOrder(1),
                                    child: AnimatedSwitcher(
                                      duration: const Duration(
                                        milliseconds: 360,
                                      ),
                                      switchInCurve: Curves.linear,
                                      switchOutCurve: Curves.linear,
                                      layoutBuilder:
                                          (currentChild, previousChildren) =>
                                              Stack(
                                                fit: StackFit.expand,
                                                children: [
                                                  for (final child in [
                                                    ...previousChildren,
                                                    ?currentChild,
                                                  ])
                                                    ExcludeFocus(
                                                      key: child.key,
                                                      excluding:
                                                          child != currentChild,
                                                      child: IgnorePointer(
                                                        ignoring:
                                                            child !=
                                                            currentChild,
                                                        child: child,
                                                      ),
                                                    ),
                                                ],
                                              ),
                                      transitionBuilder: (child, animation) {
                                        final fade = CurvedAnimation(
                                          parent: animation,
                                          curve: const Interval(
                                            0,
                                            0.78,
                                            curve: Curves.easeOut,
                                          ),
                                          reverseCurve: Curves.easeInCubic,
                                        );
                                        final motion = CurvedAnimation(
                                          parent: animation,
                                          curve: Curves.easeOutBack,
                                          reverseCurve: Curves.easeInCubic,
                                        );
                                        return FadeTransition(
                                          opacity: fade,
                                          child: SlideTransition(
                                            position: Tween<Offset>(
                                              begin: const Offset(0.018, 0.012),
                                              end: Offset.zero,
                                            ).animate(motion),
                                            child: ScaleTransition(
                                              scale: Tween<double>(
                                                begin: 0.992,
                                                end: 1,
                                              ).animate(motion),
                                              child: child,
                                            ),
                                          ),
                                        );
                                      },
                                      child: _tab == 0
                                          ? ClipRect(
                                              key: const ValueKey('games'),
                                              child: _Ps5LibraryPage(
                                                introActive: _introActive,
                                                jumpTarget: _jumpTarget,
                                                onContentModeChanged:
                                                    _setHomeContentMode,
                                                onScreenshotPreviewChanged: (value) {
                                                  if (_homeScreenshotPreviewOpen ==
                                                      value) {
                                                    return;
                                                  }
                                                  setState(
                                                    () =>
                                                        _homeScreenshotPreviewOpen =
                                                            value,
                                                  );
                                                },
                                              ),
                                            )
                                          : Ps5GameLibraryPage(
                                              key: const ValueKey(
                                                'game-library',
                                              ),
                                              jumpTarget: _libraryJumpTarget,
                                              onClose: () => _setTab(0),
                                            ),
                                    ),
                                  ),
                                ),
                                Align(
                                  alignment: Alignment.topCenter,
                                  child: AnimatedOpacity(
                                    key: const ValueKey(
                                      'ps5-home-top-bar-chrome-opacity',
                                    ),
                                    opacity: _homeScreenshotPreviewOpen ? 0 : 1,
                                    duration: const Duration(milliseconds: 180),
                                    child: IgnorePointer(
                                      ignoring: _homeScreenshotPreviewOpen,
                                      child: ExcludeFocus(
                                        excluding: _homeScreenshotPreviewOpen,
                                        child: FocusTraversalOrder(
                                          order: const NumericFocusOrder(0),
                                          child: _Ps5TopBar(
                                            tab: _tab,
                                            hideNavigation: _homeContentMode,
                                            onTab: _setTab,
                                            onSearch: () => setState(
                                              () => _searchOpen = true,
                                            ),
                                            onSettings: _openSettings,
                                            onProfile: _openAbout,
                                            onExitBigScreen:
                                                widget.onExitBigScreen,
                                          ),
                                        ),
                                      ),
                                    ),
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
              Positioned.fill(
                child: Ps5BigScreenIntroOverlay(animation: _intro),
              ),
              if (_searchOpen)
                Positioned.fill(
                  child: FocusTraversalOrder(
                    order: const NumericFocusOrder(-1),
                    child: _Ps5SearchOverlay(
                      games: games,
                      onDismiss: () => setState(() => _searchOpen = false),
                      onSelected: (entry) {
                        final onHome = _recentHomeGames(
                          games,
                        ).any((item) => item.path == entry.path);
                        setState(() {
                          _searchOpen = false;
                          _homeContentMode = false;
                          _homeScreenshotPreviewOpen = false;
                          if (onHome) {
                            _tab = 0;
                            _jumpTarget = (
                              path: entry.path,
                              token: ++_jumpToken,
                            );
                          } else {
                            _tab = 1;
                            _libraryJumpTarget = (
                              path: entry.path,
                              token: ++_jumpToken,
                            );
                          }
                        });
                      },
                    ),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}

class _Ps5StartupLogoPainter extends CustomPainter {
  const _Ps5StartupLogoPainter();

  static const double progress = 1;

  static double _phase(double start, double end, double value) {
    return ((value - start) / (end - start)).clamp(0, 1).toDouble();
  }

  static void _drawPathProgress(
    Canvas canvas,
    Path path,
    Paint paint,
    double progress,
  ) {
    if (progress <= 0) return;
    for (final metric in path.computeMetrics()) {
      canvas.drawPath(metric.extractPath(0, metric.length * progress), paint);
    }
  }

  @override
  void paint(Canvas canvas, Size size) {
    final scale = size.shortestSide / 148;
    canvas.scale(scale, scale);
    final crescentProgress = Curves.easeOutCubic.transform(
      _phase(0, 0.68, progress),
    );
    final threeProgress = Curves.easeOutBack.transform(
      _phase(0.18, 0.82, progress),
    );
    final arrowProgress = Curves.easeOutCubic.transform(
      _phase(0.38, 1, progress),
    );
    final line = Paint()
      ..color = Colors.white.withValues(alpha: 0.9)
      ..style = PaintingStyle.stroke
      ..strokeWidth = 5
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round;

    final crescent = Path()
      ..moveTo(117, 28)
      ..cubicTo(91, 7, 43, 12, 22, 46)
      ..cubicTo(-1, 83, 21, 130, 63, 137)
      ..cubicTo(94, 142, 121, 126, 133, 103)
      ..cubicTo(112, 125, 79, 126, 57, 109)
      ..cubicTo(28, 86, 39, 45, 70, 32)
      ..cubicTo(85, 25, 102, 24, 117, 28);
    canvas.save();
    canvas.translate(74, 74);
    canvas.rotate(-0.13 * (1 - crescentProgress));
    canvas.translate(-74 - 14 * (1 - crescentProgress), -74);
    _drawPathProgress(canvas, crescent, line, crescentProgress);
    canvas.restore();

    final three = Path()
      ..moveTo(68, 57)
      ..cubicTo(101, 45, 114, 70, 91, 80)
      ..cubicTo(119, 82, 116, 112, 80, 113)
      ..cubicTo(70, 113, 62, 111, 56, 108);
    canvas.save();
    canvas.translate(84, 84);
    canvas.scale(0.72 + 0.28 * threeProgress);
    canvas.translate(-84, -84);
    _drawPathProgress(
      canvas,
      three,
      line
        ..strokeWidth = 4.2
        ..color = Colors.white.withValues(alpha: 0.7 * threeProgress),
      _phase(0.1, 0.9, threeProgress),
    );
    canvas.restore();

    final arrow = Path()
      ..moveTo(28, 122)
      ..lineTo(112, 38)
      ..moveTo(96, 40)
      ..lineTo(115, 35)
      ..lineTo(110, 54);
    canvas.save();
    canvas.translate(-18 * (1 - arrowProgress), 16 * (1 - arrowProgress));
    _drawPathProgress(
      canvas,
      arrow,
      line
        ..strokeWidth = 5
        ..color = Colors.white.withValues(alpha: 0.96 * arrowProgress),
      arrowProgress,
    );
    canvas.restore();
  }

  @override
  bool shouldRepaint(_Ps5StartupLogoPainter oldDelegate) => false;
}

class _Ps5TopBar extends StatefulWidget {
  const _Ps5TopBar({
    required this.tab,
    required this.hideNavigation,
    required this.onTab,
    required this.onSearch,
    required this.onSettings,
    required this.onProfile,
    this.onExitBigScreen,
  });

  final int tab;
  final bool hideNavigation;
  final ValueChanged<int> onTab;
  final VoidCallback onSearch;
  final VoidCallback onSettings;
  final VoidCallback onProfile;
  final Future<bool> Function()? onExitBigScreen;

  @override
  State<_Ps5TopBar> createState() => _Ps5TopBarState();
}

class _Ps5TopBarState extends State<_Ps5TopBar> {
  late DateTime _now;
  Timer? _clock;

  @override
  void initState() {
    super.initState();
    _now = DateTime.now();
    _clock = Timer.periodic(const Duration(seconds: 15), (_) {
      final now = DateTime.now();
      if (mounted && (now.minute != _now.minute || now.hour != _now.hour)) {
        setState(() => _now = now);
      }
    });
  }

  @override
  void dispose() {
    _clock?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final hour = _now.hour == 0
        ? 12
        : _now.hour > 12
        ? _now.hour - 12
        : _now.hour;
    final minute = _now.minute.toString().padLeft(2, '0');
    final period = _now.hour >= 12 ? 'PM' : 'AM';
    return SizedBox(
      height: 96,
      child: LayoutBuilder(
        builder: (context, constraints) {
          final compact = constraints.maxWidth < 980;
          return Padding(
            padding: EdgeInsets.fromLTRB(
              Platform.isMacOS ? (compact ? 82 : 104) : (compact ? 20 : 34),
              0,
              compact ? 20 : 34,
              0,
            ),
            child: Row(
              children: [
                TweenAnimationBuilder<double>(
                  tween: Tween(end: widget.hideNavigation ? 0 : 1),
                  duration: const Duration(milliseconds: 420),
                  curve: Curves.easeOutCubic,
                  child: IgnorePointer(
                    ignoring: widget.hideNavigation,
                    child: ExcludeFocus(
                      excluding: widget.hideNavigation,
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          _Ps5TopTab(
                            label: '主页',
                            selected: widget.tab == 0,
                            compact: compact,
                            onPressed: () => widget.onTab(0),
                          ),
                          SizedBox(width: compact ? 16 : 30),
                          _Ps5TopTab(
                            label: '资源库',
                            selected: widget.tab == 1,
                            compact: compact,
                            onPressed: () => widget.onTab(1),
                          ),
                        ],
                      ),
                    ),
                  ),
                  builder: (context, value, child) {
                    return ClipRect(
                      child: Align(
                        widthFactor: value,
                        alignment: Alignment.centerLeft,
                        child: AnimatedOpacity(
                          key: const ValueKey('ps5-home-top-bar-opacity'),
                          opacity: widget.hideNavigation ? 0 : 1,
                          duration: const Duration(milliseconds: 230),
                          child: child,
                        ),
                      ),
                    );
                  },
                ),
                const Spacer(),
                if (widget.onExitBigScreen != null) ...[
                  _TopIconAction(
                    icon: Icons.fullscreen_exit_rounded,
                    tooltip: '退出大屏模式',
                    sound: Ps5UiSound.back,
                    onPressed: () {
                      unawaited(
                        LibraryActions.exitBigScreen(
                          context,
                          widget.onExitBigScreen!,
                        ),
                      );
                    },
                  ),
                  const SizedBox(width: 10),
                ],
                _TopIconAction(
                  icon: Icons.search_rounded,
                  tooltip: '搜索',
                  onPressed: widget.onSearch,
                ),
                const SizedBox(width: 10),
                _TopIconAction(
                  icon: Icons.settings_rounded,
                  tooltip: '设置',
                  onPressed: widget.onSettings,
                ),
                if (!compact) ...[
                  const SizedBox(width: 18),
                  _TopProfileAction(onPressed: widget.onProfile),
                  const SizedBox(width: 22),
                  Text(
                    '$hour:$minute $period',
                    style: const TextStyle(
                      color: Ps5Colors.text,
                      fontSize: 28,
                      fontWeight: FontWeight.w400,
                      letterSpacing: -0.5,
                    ),
                  ),
                ],
              ],
            ),
          );
        },
      ),
    );
  }
}

class _Ps5TopTab extends StatefulWidget {
  const _Ps5TopTab({
    required this.label,
    required this.selected,
    required this.compact,
    required this.onPressed,
  });

  final String label;
  final bool selected;
  final bool compact;
  final VoidCallback onPressed;

  @override
  State<_Ps5TopTab> createState() => _Ps5TopTabState();
}

class _Ps5TopTabState extends State<_Ps5TopTab> {
  bool _focused = false;

  @override
  Widget build(BuildContext context) {
    return FocusableActionDetector(
      onFocusChange: (value) {
        if (value) Ps5UiSounds.tick();
        setState(() => _focused = value);
      },
      shortcuts: const {
        SingleActivator(LogicalKeyboardKey.enter): ActivateIntent(),
        SingleActivator(LogicalKeyboardKey.numpadEnter): ActivateIntent(),
        SingleActivator(LogicalKeyboardKey.space): ActivateIntent(),
        SingleActivator(LogicalKeyboardKey.gameButtonA): ActivateIntent(),
        SingleActivator(LogicalKeyboardKey.gameButton8): ActivateIntent(),
      },
      actions: {
        ActivateIntent: CallbackAction<ActivateIntent>(
          onInvoke: (_) {
            Ps5UiSounds.confirm();
            widget.onPressed();
            return null;
          },
        ),
      },
      child: GestureDetector(
        onTap: () {
          Ps5UiSounds.confirm();
          widget.onPressed();
        },
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 160),
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
          decoration: BoxDecoration(
            border: Border(
              bottom: BorderSide(
                color: widget.selected || _focused
                    ? Ps5Colors.text
                    : Colors.transparent,
                width: 3,
              ),
            ),
          ),
          child: Text(
            widget.label,
            style: TextStyle(
              color: widget.selected || _focused
                  ? Ps5Colors.text
                  : Ps5Colors.textMuted.withValues(alpha: 0.72),
              fontSize: widget.compact ? 24 : 31,
              fontWeight: widget.selected ? FontWeight.w700 : FontWeight.w400,
              height: 1,
            ),
          ),
        ),
      ),
    );
  }
}

class _TopProfileAction extends StatefulWidget {
  const _TopProfileAction({required this.onPressed});

  final VoidCallback onPressed;

  @override
  State<_TopProfileAction> createState() => _TopProfileActionState();
}

class _TopProfileActionState extends State<_TopProfileAction> {
  final _focusSound = Ps5FocusSound();
  bool _focused = false;
  bool _hovered = false;
  bool _pressed = false;

  void _activate() {
    Ps5UiSounds.confirm();
    widget.onPressed();
  }

  @override
  Widget build(BuildContext context) {
    final active = _focused || _hovered;
    return Tooltip(
      message: '关于 Art3m1s',
      child: FocusableActionDetector(
        onFocusChange: (value) {
          _focusSound.onChange(value);
          setState(() => _focused = value);
        },
        mouseCursor: SystemMouseCursors.click,
        shortcuts: const {
          SingleActivator(LogicalKeyboardKey.enter): ActivateIntent(),
          SingleActivator(LogicalKeyboardKey.numpadEnter): ActivateIntent(),
          SingleActivator(LogicalKeyboardKey.space): ActivateIntent(),
          SingleActivator(LogicalKeyboardKey.gameButtonA): ActivateIntent(),
          SingleActivator(LogicalKeyboardKey.gameButton8): ActivateIntent(),
        },
        actions: {
          ActivateIntent: CallbackAction<ActivateIntent>(
            onInvoke: (_) {
              _activate();
              return null;
            },
          ),
        },
        child: MouseRegion(
          onEnter: (_) => setState(() => _hovered = true),
          onExit: (_) => setState(() {
            _hovered = false;
            _pressed = false;
          }),
          child: GestureDetector(
            onTap: _activate,
            onTapDown: (_) => setState(() => _pressed = true),
            onTapUp: (_) => setState(() => _pressed = false),
            onTapCancel: () => setState(() => _pressed = false),
            child: AnimatedScale(
              scale: _pressed
                  ? 0.92
                  : active
                  ? 1.08
                  : 1,
              duration: Duration(milliseconds: _pressed ? 70 : 180),
              curve: _pressed ? Curves.easeOutCubic : Curves.easeOutBack,
              child: Stack(
                children: [
                  Container(
                    width: 48,
                    height: 48,
                    padding: const EdgeInsets.all(2),
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      border: Border.all(
                        color: active ? Ps5Colors.text : Ps5Colors.line,
                      ),
                    ),
                    child: ClipOval(
                      child: Image.asset(AppInfo.logoAsset, fit: BoxFit.cover),
                    ),
                  ),
                  Positioned.fill(
                    child: Ps5AnimatedFocusBorder(
                      active: active,
                      borderRadius: 24,
                      strokeWidth: 1.6,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _TopIconAction extends StatelessWidget {
  const _TopIconAction({
    required this.icon,
    required this.tooltip,
    required this.onPressed,
    this.sound = Ps5UiSound.confirm,
  });

  final IconData icon;
  final String tooltip;
  final VoidCallback onPressed;
  final Ps5UiSound sound;

  @override
  Widget build(BuildContext context) {
    return Ps5IconButton(
      icon: icon,
      tooltip: tooltip,
      onPressed: onPressed,
      size: 60,
      sound: sound,
    );
  }
}

const int _ps5HomeGameLimit = 8;

List<GameEntry> _recentHomeGames(List<GameEntry> library) {
  final sorted = List<GameEntry>.from(library)
    ..sort((a, b) {
      final aPlayed = a.lastPlayedAt ?? a.addedAt;
      final bPlayed = b.lastPlayedAt ?? b.addedAt;
      final played = bPlayed.compareTo(aPlayed);
      return played != 0 ? played : b.addedAt.compareTo(a.addedAt);
    });
  if (sorted.length <= _ps5HomeGameLimit) return sorted;
  return sorted.sublist(0, _ps5HomeGameLimit);
}

class _Ps5LibraryPage extends ConsumerStatefulWidget {
  const _Ps5LibraryPage({
    this.introActive = false,
    this.jumpTarget,
    required this.onContentModeChanged,
    required this.onScreenshotPreviewChanged,
  });

  final bool introActive;
  final ({String path, int token})? jumpTarget;
  final ValueChanged<bool> onContentModeChanged;
  final ValueChanged<bool> onScreenshotPreviewChanged;

  @override
  ConsumerState<_Ps5LibraryPage> createState() => _Ps5LibraryPageState();
}

class _Ps5LibraryPageState extends ConsumerState<_Ps5LibraryPage> {
  static const double _selectedTileScale = 1.22;

  final FocusNode _carouselFocusNode = FocusNode(
    debugLabel: 'PS5 home carousel',
  );
  final FocusNode _screenshotFocusNode = FocusNode(
    debugLabel: 'PS5 home screenshot',
  );
  final FocusNode _playFocusNode = FocusNode(
    debugLabel: 'PS5 home play action',
  );
  int _selectedIndex = 0;
  String? _selectedPath;
  bool _addingSelected = false;
  bool _heroControlsFocused = false;
  bool _screenshotFocused = false;
  bool _contentMode = false;
  bool _screenshotPreviewOpen = false;

  @override
  void initState() {
    super.initState();
    if (widget.jumpTarget != null) {
      _selectedPath = widget.jumpTarget!.path;
    }
    if (!widget.introActive) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && !widget.introActive) _carouselFocusNode.requestFocus();
      });
    }
  }

  @override
  void didUpdateWidget(_Ps5LibraryPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.introActive && !widget.introActive) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && !widget.introActive) _carouselFocusNode.requestFocus();
      });
    }
    if (widget.jumpTarget != oldWidget.jumpTarget &&
        widget.jumpTarget != null) {
      _addingSelected = false;
      _selectedPath = widget.jumpTarget!.path;
      if (_contentMode || _screenshotPreviewOpen) {
        _returnToCarousel();
      } else {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) _carouselFocusNode.requestFocus();
        });
      }
    }
  }

  @override
  void dispose() {
    _carouselFocusNode.dispose();
    _screenshotFocusNode.dispose();
    _playFocusNode.dispose();
    super.dispose();
  }

  void _setContentMode(bool value) {
    if (_contentMode == value) return;
    setState(() => _contentMode = value);
    widget.onContentModeChanged(value);
  }

  void _setHeroControlsFocused(bool value) {
    _heroControlsFocused = value;
    if (value) {
      _setContentMode(true);
      return;
    }
    _deferContentModeSync();
  }

  void _setScreenshotFocused(bool value) {
    _screenshotFocused = value;
    if (value) {
      _setContentMode(true);
      return;
    }
    _deferContentModeSync();
  }

  void _deferContentModeSync() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted ||
          _heroControlsFocused ||
          _screenshotFocused ||
          _screenshotPreviewOpen) {
        return;
      }
      _setContentMode(false);
    });
  }

  void _returnToCarousel() {
    final previewWasOpen = _screenshotPreviewOpen;
    _screenshotPreviewOpen = false;
    if (previewWasOpen) {
      widget.onScreenshotPreviewChanged(false);
    }
    _setContentMode(false);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _carouselFocusNode.requestFocus();
    });
  }

  void _closeScreenshotPreview() {
    if (!_screenshotPreviewOpen) return;
    setState(() => _screenshotPreviewOpen = false);
    widget.onScreenshotPreviewChanged(false);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _screenshotFocusNode.requestFocus();
    });
  }

  void _openScreenshotPreview() {
    if (_screenshotPreviewOpen) return;
    setState(() => _screenshotPreviewOpen = true);
    widget.onScreenshotPreviewChanged(true);
  }

  bool _hasScreenshot(GameEntry entry) {
    final path = entry.screenshotPath;
    return path != null && path.isNotEmpty && File(path).existsSync();
  }

  KeyEventResult _handlePageKey(
    KeyEvent event,
    GameEntry? selected,
    bool addSelected,
  ) {
    if (event is! KeyDownEvent && event is! KeyRepeatEvent) {
      return KeyEventResult.ignored;
    }
    final action = ps5InputAction(event.logicalKey);
    if (_screenshotPreviewOpen &&
        (event.logicalKey == LogicalKeyboardKey.escape ||
            action == Ps5InputAction.back)) {
      Ps5UiSounds.back();
      _closeScreenshotPreview();
      return KeyEventResult.handled;
    }
    if (_contentMode && action == Ps5InputAction.back) {
      Ps5UiSounds.back();
      _returnToCarousel();
      return KeyEventResult.handled;
    }
    if (_screenshotFocused) {
      if (action == Ps5InputAction.up) {
        _returnToCarousel();
        return KeyEventResult.handled;
      }
      if (action == Ps5InputAction.down) {
        _playFocusNode.requestFocus();
        return KeyEventResult.handled;
      }
    }
    if (_heroControlsFocused && action == Ps5InputAction.up) {
      if (!addSelected && selected != null && _hasScreenshot(selected)) {
        _screenshotFocusNode.requestFocus();
      } else {
        _returnToCarousel();
      }
      return KeyEventResult.handled;
    }
    if (event.logicalKey == LogicalKeyboardKey.tab &&
        !HardwareKeyboard.instance.isShiftPressed) {
      if (_screenshotFocused) {
        _returnToCarousel();
        return KeyEventResult.handled;
      }
      if (_heroControlsFocused) {
        if (!addSelected && selected != null && _hasScreenshot(selected)) {
          _screenshotFocusNode.requestFocus();
        } else {
          _returnToCarousel();
        }
        return KeyEventResult.handled;
      }
    }
    return KeyEventResult.ignored;
  }

  void _selectSlot(int index, List<GameEntry> games) {
    _selectedIndex = index.clamp(0, games.length);
    _addingSelected = _selectedIndex == games.length;
    _selectedPath = _addingSelected ? null : games[_selectedIndex].path;
    if (_addingSelected && _screenshotPreviewOpen) {
      _screenshotPreviewOpen = false;
      widget.onScreenshotPreviewChanged(false);
    }
  }

  /// 指针悬停/键盘焦点进入某张卡片时，只朝该卡方向步进一格；卡片滑动后
  /// 指针下的下一张卡会继续触发，从而形成逐卡步进而非跳变。
  void _stepSelectionToward(int index, List<GameEntry> games) {
    if (index == _selectedIndex) return;
    Ps5UiSounds.tick();
    setState(() {
      _selectSlot(_selectedIndex + (index > _selectedIndex ? 1 : -1), games);
    });
  }

  void _moveCarouselSelection(int delta, List<GameEntry> games) {
    final next = (_selectedIndex + delta).clamp(0, games.length);
    if (next == _selectedIndex) return;
    Ps5UiSounds.tick();
    setState(() => _selectSlot(next, games));
  }

  KeyEventResult _handleCarouselKey(
    FocusNode _,
    KeyEvent event,
    List<GameEntry> games,
    LibraryActions actions,
  ) {
    if (event is! KeyDownEvent && event is! KeyRepeatEvent) {
      return KeyEventResult.ignored;
    }
    final action = ps5InputAction(event.logicalKey);
    switch (action) {
      case Ps5InputAction.left:
        _moveCarouselSelection(-1, games);
        return KeyEventResult.handled;
      case Ps5InputAction.right:
        _moveCarouselSelection(1, games);
        return KeyEventResult.handled;
      case Ps5InputAction.accept:
        if (_selectedIndex == games.length) {
          actions.pickDirectory();
        } else {
          actions.launch(games[_selectedIndex]);
        }
        return KeyEventResult.handled;
      default:
        return KeyEventResult.ignored;
    }
  }

  @override
  Widget build(BuildContext context) {
    final library = ref.watch(libraryProvider);
    final games = _recentHomeGames(library);
    if (games.isEmpty) {
      return _EmptyLibrary(
        onAdd: () => LibraryActions(context, ref).pickDirectory(),
      );
    }
    if (_addingSelected) {
      _selectedIndex = games.length;
    } else if (_selectedPath != null) {
      final matched = games.indexWhere((entry) => entry.path == _selectedPath);
      if (matched >= 0) {
        _selectedIndex = matched;
      } else {
        _selectSlot(_selectedIndex, games);
      }
    } else {
      _selectSlot(_selectedIndex, games);
    }
    final addSelected = _selectedIndex == games.length;
    final GameEntry? selected = addSelected ? null : games[_selectedIndex];
    final actions = LibraryActions(context, ref);
    final tileSize = MediaQuery.sizeOf(context).height < 680 ? 156.0 : 184.0;
    final selectedTileSize = tileSize * _selectedTileScale;
    final carouselFocusX = 56 + selectedTileSize / 2;
    final carouselSlotExtent = tileSize + 2;

    return Focus(
      canRequestFocus: false,
      onKeyEvent: (_, event) => _handlePageKey(event, selected, addSelected),
      child: FocusTraversalGroup(
        policy: OrderedTraversalPolicy(),
        child: Stack(
          children: [
            Positioned.fill(
              child: AnimatedSwitcher(
                duration: const Duration(milliseconds: 460),
                switchInCurve: Curves.easeOutCubic,
                switchOutCurve: Curves.easeInCubic,
                layoutBuilder: (currentChild, previousChildren) => Stack(
                  fit: StackFit.expand,
                  children: [...previousChildren, ?currentChild],
                ),
                transitionBuilder: (child, animation) {
                  final scale = Tween<double>(
                    begin: 1.025,
                    end: 1,
                  ).animate(animation);
                  return FadeTransition(
                    opacity: animation,
                    child: ScaleTransition(scale: scale, child: child),
                  );
                },
                child: selected == null
                    ? const _AddGameHeroBackdrop(key: ValueKey('ps5-hero-add'))
                    : KeyedSubtree(
                        key: ValueKey('ps5-hero-${selected.path}'),
                        child: _HeroBackdrop(entry: selected),
                      ),
              ),
            ),
            Positioned.fill(
              child: DecoratedBox(
                decoration: BoxDecoration(
                  gradient: LinearGradient(
                    begin: Alignment.centerLeft,
                    end: Alignment.centerRight,
                    colors: [
                      Ps5Colors.background.withValues(alpha: 0.92),
                      Ps5Colors.background.withValues(alpha: 0.44),
                      Colors.transparent,
                    ],
                    stops: const [0, 0.43, 0.9],
                  ),
                ),
              ),
            ),
            Positioned.fill(
              child: DecoratedBox(
                decoration: BoxDecoration(
                  gradient: LinearGradient(
                    begin: Alignment.bottomCenter,
                    end: Alignment.topCenter,
                    colors: [
                      Ps5Colors.background,
                      Ps5Colors.background.withValues(alpha: 0.42),
                      Colors.transparent,
                    ],
                    stops: const [0, 0.32, 0.72],
                  ),
                ),
              ),
            ),
            if (selected != null && _hasScreenshot(selected))
              Positioned(
                left: 56,
                right: 56,
                top: 176,
                bottom: 190,
                child: AnimatedSlide(
                  offset: _contentMode ? Offset.zero : const Offset(0, 0.06),
                  duration: const Duration(milliseconds: 420),
                  curve: Curves.easeOutCubic,
                  child: AnimatedOpacity(
                    opacity: _contentMode ? 1 : 0,
                    duration: const Duration(milliseconds: 260),
                    child: IgnorePointer(
                      ignoring: !_contentMode,
                      child: ExcludeFocus(
                        excluding: !_contentMode,
                        child: FocusTraversalOrder(
                          order: const NumericFocusOrder(2),
                          child: Align(
                            alignment: Alignment.topLeft,
                            child: _Ps5ScreenshotCard(
                              key: ValueKey(
                                'ps5-home-screenshot-${selected.path}',
                              ),
                              focusNode: _screenshotFocusNode,
                              path: selected.screenshotPath!,
                              onFocusChanged: _setScreenshotFocused,
                              onPressed: _openScreenshotPreview,
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            if (selected != null)
              _CollapsedGameIdentity(entry: selected, collapsed: _contentMode),
            Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const SizedBox(height: 96),
                SizedBox(
                  height: selectedTileSize.ceilToDouble() + 25,
                  child: ExcludeFocus(
                    excluding: _contentMode,
                    child: AnimatedOpacity(
                      duration: const Duration(milliseconds: 260),
                      curve: Curves.easeOutCubic,
                      opacity: _contentMode ? 0 : 1,
                      child: IgnorePointer(
                        ignoring: _contentMode,
                        child: Focus(
                          focusNode: _carouselFocusNode,
                          autofocus: true,
                          onKeyEvent: (node, event) =>
                              _handleCarouselKey(node, event, games, actions),
                          child: LayoutBuilder(
                            builder: (context, constraints) {
                              final sideShift =
                                  (selectedTileSize - tileSize) / 2 + 6;
                              const top = 14.0;
                              final labelTop = top + selectedTileSize - 26;
                              return Stack(
                                clipBehavior: Clip.hardEdge,
                                children: [
                                  for (
                                    var index = 0;
                                    index <= games.length;
                                    index++
                                  )
                                    AnimatedPositioned(
                                      key: ValueKey('ps5-carousel-slot-$index'),
                                      duration: const Duration(
                                        milliseconds: 360,
                                      ),
                                      curve: Curves.easeOutBack,
                                      top: top,
                                      left:
                                          carouselFocusX +
                                          (index - _selectedIndex) *
                                              carouselSlotExtent +
                                          (index == _selectedIndex
                                              ? 0
                                              : index < _selectedIndex
                                              ? -sideShift
                                              : sideShift) -
                                          tileSize / 2,
                                      width: tileSize,
                                      height: tileSize,
                                      child: index == games.length
                                          ? _AddGameTile(
                                              selected: index == _selectedIndex,
                                              onFocus: () =>
                                                  _stepSelectionToward(
                                                    index,
                                                    games,
                                                  ),
                                              onTap: () {
                                                if (_selectedIndex != index) {
                                                  setState(
                                                    () => _selectSlot(
                                                      index,
                                                      games,
                                                    ),
                                                  );
                                                } else {
                                                  actions.pickDirectory();
                                                }
                                              },
                                            )
                                          : _GameTile(
                                              key: ValueKey(
                                                'ps5-game-tile-slot-${games[index].path}',
                                              ),
                                              entry: games[index],
                                              selected: index == _selectedIndex,
                                              onFocus: () =>
                                                  _stepSelectionToward(
                                                    index,
                                                    games,
                                                  ),
                                              onTap: () {
                                                if (_selectedIndex != index) {
                                                  setState(
                                                    () => _selectSlot(
                                                      index,
                                                      games,
                                                    ),
                                                  );
                                                } else {
                                                  actions.launch(games[index]);
                                                }
                                              },
                                            ),
                                    ),
                                  AnimatedPositioned(
                                    duration: const Duration(milliseconds: 360),
                                    curve: Curves.easeOutBack,
                                    left:
                                        carouselFocusX +
                                        selectedTileSize / 2 +
                                        18,
                                    right: 34,
                                    top: labelTop,
                                    height: 30,
                                    child: Align(
                                      alignment: Alignment.bottomLeft,
                                      child: _CarouselTitle(
                                        text: selected == null
                                            ? '添加游戏'
                                            : selected.displayNameOrName,
                                      ),
                                    ),
                                  ),
                                ],
                              );
                            },
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
                const Spacer(),
                Padding(
                  padding: const EdgeInsets.fromLTRB(56, 20, 56, 58),
                  child: FocusTraversalOrder(
                    order: const NumericFocusOrder(1),
                    child: ConstrainedBox(
                      constraints: const BoxConstraints(maxWidth: 680),
                      child: _HeroCopySwitcher(
                        entry: selected,
                        addMode: addSelected,
                        actions: actions,
                        contentMode: _contentMode,
                        playFocusNode: _playFocusNode,
                        onFocusChanged: _setHeroControlsFocused,
                      ),
                    ),
                  ),
                ),
              ],
            ),
            if (_screenshotPreviewOpen &&
                selected != null &&
                _hasScreenshot(selected))
              _Ps5ScreenshotPreview(
                path: selected.screenshotPath!,
                onClose: _closeScreenshotPreview,
              ),
          ],
        ),
      ),
    );
  }
}

/// 轮播选中项标题：文本变化时先完整淡出旧文本，再重建为新文本并播放进入
/// 动画，避免交叉叠化期间新旧文本同帧排版造成的瞬移。
class _CarouselTitle extends StatefulWidget {
  const _CarouselTitle({required this.text});

  final String text;

  @override
  State<_CarouselTitle> createState() => _CarouselTitleState();
}

class _CarouselTitleState extends State<_CarouselTitle>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller;
  late final Animation<double> _fade;
  late final Animation<Offset> _slide;
  late String _shown = widget.text;
  bool _swapping = false;

  @override
  void initState() {
    super.initState();
    _controller = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 300),
      reverseDuration: const Duration(milliseconds: 180),
    )..forward();
    final curved = CurvedAnimation(
      parent: _controller,
      curve: Curves.easeOutCubic,
      reverseCurve: Curves.easeInCubic,
    );
    _fade = curved;
    _slide = Tween<Offset>(
      begin: const Offset(0.025, 0),
      end: Offset.zero,
    ).animate(curved);
  }

  @override
  void didUpdateWidget(_CarouselTitle oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.text == _shown) {
      if (_swapping) {
        _swapping = false;
        _controller.forward();
      }
      return;
    }
    if (_swapping) return;
    _swapping = true;
    _controller.reverse().then((_) {
      if (!mounted ||
          !_swapping ||
          _controller.status != AnimationStatus.dismissed) {
        return;
      }
      setState(() => _shown = widget.text);
      _swapping = false;
      _controller.forward(from: 0);
    });
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return FadeTransition(
      opacity: _fade,
      child: SlideTransition(
        position: _slide,
        child: Text(
          _shown,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(
            color: Ps5Colors.text.withValues(alpha: 0.86),
            fontSize: 22,
            fontWeight: FontWeight.w400,
            shadows: const [
              Shadow(
                color: Color(0x99000000),
                blurRadius: 12,
                offset: Offset(0, 2),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

Future<void> _showGameActionsMenu(
  BuildContext context,
  GameEntry selected,
  LibraryActions actions, {
  Rect? anchor,
}) async {
  final sessionScope = Ps5GameSessionScope.maybeOf(context);
  final resident = sessionScope?.contains(selected.id) == true;
  final result = await showPs5ListMenu<int>(
    context,
    anchor: anchor,
    sections: [
      Ps5MenuSection(
        items: [
          Ps5MenuItem(id: 'play', label: resident ? '继续游玩' : '开始游戏', value: 0),
          const Ps5MenuItem(id: 'edit', label: '编辑项目', value: 1),
          if (resident)
            const Ps5MenuItem(
              id: 'close',
              label: '关闭游戏',
              value: 3,
              destructive: true,
            ),
          const Ps5MenuItem(
            id: 'delete',
            label: '从库中移除',
            value: 2,
            destructive: true,
          ),
        ],
      ),
    ],
  );
  if (!context.mounted || result == null) return;
  switch (result.itemId) {
    case 'play':
      actions.launch(selected);
    case 'edit':
      actions.editGame(selected);
    case 'close':
      sessionScope?.closeSession?.call(selected.id);
    case 'delete':
      actions.confirmDelete(selected);
  }
}

/// 左下角游戏简介（大标题 + meta 行 + 操作按钮）：切换选中游戏时先完整
/// 淡出旧内容，再重建为新内容并播放淡入+上滑动画，避免交叉叠化期间新旧
/// 文本同帧重叠。模式与 [_CarouselTitle] 一致。
class _HeroCopySwitcher extends StatefulWidget {
  const _HeroCopySwitcher({
    required this.entry,
    required this.addMode,
    required this.actions,
    required this.contentMode,
    required this.playFocusNode,
    required this.onFocusChanged,
  });

  final GameEntry? entry;
  final bool addMode;
  final LibraryActions actions;
  final bool contentMode;
  final FocusNode playFocusNode;
  final ValueChanged<bool> onFocusChanged;

  @override
  State<_HeroCopySwitcher> createState() => _HeroCopySwitcherState();
}

class _HeroCopySwitcherState extends State<_HeroCopySwitcher>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller;
  late final Animation<double> _fade;
  late final Animation<Offset> _slide;
  final GlobalKey _gameMenuButtonKey = GlobalKey();
  final FocusNode _menuFocusNode = FocusNode(
    debugLabel: 'PS5 home more action',
  );
  late GameEntry? _shown = widget.entry;
  late bool _shownAddMode = widget.addMode;
  bool _swapping = false;
  bool _controlsFocused = false;

  @override
  void initState() {
    super.initState();
    _controller = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 320),
      reverseDuration: const Duration(milliseconds: 200),
    )..forward();
    final curved = CurvedAnimation(
      parent: _controller,
      curve: Curves.easeOutCubic,
      reverseCurve: Curves.easeInCubic,
    );
    _fade = curved;
    _slide = Tween<Offset>(
      begin: const Offset(0, 0.045),
      end: Offset.zero,
    ).animate(curved);
  }

  @override
  void didUpdateWidget(_HeroCopySwitcher oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.addMode == _shownAddMode && widget.entry?.path == _shown?.path) {
      if (!identical(widget.entry, _shown)) {
        _shown = widget.entry;
      }
      if (_swapping) {
        _swapping = false;
        _controller.forward();
      }
      return;
    }
    if (_swapping) return;
    _swapping = true;
    _controller.reverse().then((_) {
      if (!mounted ||
          !_swapping ||
          _controller.status != AnimationStatus.dismissed) {
        return;
      }
      setState(() {
        _shown = widget.entry;
        _shownAddMode = widget.addMode;
      });
      _swapping = false;
      _controller.forward(from: 0);
    });
  }

  @override
  void dispose() {
    _controller.dispose();
    _menuFocusNode.dispose();
    super.dispose();
  }

  KeyEventResult _handleActionDirection(FocusNode _, KeyEvent event) {
    if (event is! KeyDownEvent && event is! KeyRepeatEvent) {
      return KeyEventResult.ignored;
    }
    switch (ps5InputAction(event.logicalKey)) {
      case Ps5InputAction.left:
        if (_menuFocusNode.hasFocus) widget.playFocusNode.requestFocus();
        return KeyEventResult.handled;
      case Ps5InputAction.right:
        if (!_shownAddMode && _shown != null && widget.playFocusNode.hasFocus) {
          _menuFocusNode.requestFocus();
        }
        // 到按钮排最右侧后停住，不能借空间导航跳到上方截图。
        return KeyEventResult.handled;
      default:
        return KeyEventResult.ignored;
    }
  }

  Rect? _gameMenuAnchor() {
    final box = _gameMenuButtonKey.currentContext?.findRenderObject();
    if (box is! RenderBox || !box.hasSize) return null;
    return box.localToGlobal(Offset.zero) & box.size;
  }

  @override
  Widget build(BuildContext context) {
    final shownEntry = _shown;
    final addMode = _shownAddMode || shownEntry == null;
    final resident =
        !addMode &&
        Ps5GameSessionScope.maybeOf(context)?.contains(shownEntry.id) == true;
    final meta = addMode
        ? ''
        : <String>[
            shownEntry.engine.label,
            if (shownEntry.translationEnabled) '翻译',
          ].join(' · ');
    return Focus(
      canRequestFocus: false,
      onKeyEvent: _handleActionDirection,
      onFocusChange: (focused) {
        if (focused == _controlsFocused) return;
        setState(() => _controlsFocused = focused);
        widget.onFocusChanged(focused);
      },
      child: FadeTransition(
        opacity: _fade,
        child: SlideTransition(
          position: _slide,
          child: addMode
              ? Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Text(
                      '导入本地游戏项目',
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        color: Ps5Colors.text,
                        fontSize: 44,
                        height: 1.04,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                    const SizedBox(height: 14),
                    const Text(
                      '选择一个包含游戏工程的文件夹，Art3m1s 会原地识别并导入。',
                      style: TextStyle(
                        color: Ps5Colors.textMuted,
                        fontSize: 14,
                      ),
                    ),
                    const SizedBox(height: 18),
                    Wrap(
                      spacing: 30,
                      runSpacing: 12,
                      children: [
                        const _AddGameMetaEntry(label: '导入方式', value: '原地识别目录'),
                        _AddGameMetaEntry(
                          label: '支持引擎',
                          value: '${GameEngineKind.values.length} 种视觉小说引擎',
                        ),
                        const _AddGameMetaEntry(
                          label: '封面与元数据',
                          value: '支持自动或手动配置',
                        ),
                      ],
                    ),
                    const SizedBox(height: 24),
                    _HeroActionButton(
                      focusNode: widget.playFocusNode,
                      label: '选择游戏文件夹',
                      icon: Icons.folder_open_rounded,
                      onPressed: widget.actions.pickDirectory,
                      wide: true,
                    ),
                  ],
                )
              : Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    ClipRect(
                      child: AnimatedSize(
                        alignment: Alignment.bottomLeft,
                        duration: const Duration(milliseconds: 420),
                        curve: Curves.easeOutCubic,
                        child: widget.contentMode
                            ? const SizedBox(width: 680)
                            : Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(
                                    shownEntry.displayNameOrName,
                                    maxLines: 2,
                                    overflow: TextOverflow.ellipsis,
                                    style: const TextStyle(
                                      color: Ps5Colors.text,
                                      fontSize: 48,
                                      height: 0.98,
                                      fontWeight: FontWeight.w700,
                                      shadows: [
                                        Shadow(
                                          color: Color(0xAA000000),
                                          blurRadius: 18,
                                          offset: Offset(0, 3),
                                        ),
                                      ],
                                    ),
                                  ),
                                  const SizedBox(height: 14),
                                  Text(
                                    meta,
                                    style: const TextStyle(
                                      color: Ps5Colors.textMuted,
                                      fontSize: 14,
                                    ),
                                  ),
                                  const SizedBox(height: 18),
                                  Ps5GamePlayInfo(
                                    addedAt: shownEntry.addedAt,
                                    lastPlayedAt: shownEntry.lastPlayedAt,
                                    engineLabel: shownEntry.engine.label,
                                  ),
                                  const SizedBox(height: 22),
                                ],
                              ),
                      ),
                    ),
                    Row(
                      children: [
                        _HeroActionButton(
                          focusNode: widget.playFocusNode,
                          label: resident ? '继续游玩' : '开始游戏',
                          icon: Icons.play_arrow_rounded,
                          onPressed: () => widget.actions.launch(shownEntry),
                          wide: true,
                        ),
                        const SizedBox(width: 12),
                        _HeroActionButton(
                          key: _gameMenuButtonKey,
                          focusNode: _menuFocusNode,
                          icon: Icons.more_horiz_rounded,
                          tooltip: '项目操作',
                          onPressed: () => _showGameActionsMenu(
                            context,
                            shownEntry,
                            widget.actions,
                            anchor: _gameMenuAnchor(),
                          ),
                        ),
                      ],
                    ),
                  ],
                ),
        ),
      ),
    );
  }
}

class _AddGameMetaEntry extends StatelessWidget {
  const _AddGameMetaEntry({required this.label, required this.value});

  final String label;
  final String value;

  @override
  Widget build(BuildContext context) {
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          label,
          style: const TextStyle(
            color: Ps5Colors.menuMuted,
            fontSize: 11,
            fontWeight: FontWeight.w500,
          ),
        ),
        const SizedBox(height: 3),
        Text(
          value,
          style: const TextStyle(
            color: Ps5Colors.text,
            fontSize: 14,
            fontWeight: FontWeight.w400,
          ),
        ),
      ],
    );
  }
}

/// 内容区展开时，把轮播当前项平滑收成左上角的游戏身份条。
class _CollapsedGameIdentity extends StatelessWidget {
  const _CollapsedGameIdentity({required this.entry, required this.collapsed});

  final GameEntry entry;
  final bool collapsed;

  @override
  Widget build(BuildContext context) {
    const duration = Duration(milliseconds: 460);
    final compact = MediaQuery.sizeOf(context).width < 980;
    return Positioned.fill(
      child: IgnorePointer(
        child: Stack(
          children: [
            AnimatedPositioned(
              key: const ValueKey('ps5-collapsed-game-cover'),
              duration: duration,
              curve: Curves.easeOutCubic,
              left: collapsed ? 56 : 74,
              top: collapsed ? 24 : 110,
              width: collapsed ? 78 : 190,
              height: collapsed ? 78 : 190,
              child: AnimatedOpacity(
                opacity: collapsed ? 1 : 0,
                duration: const Duration(milliseconds: 220),
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    borderRadius: BorderRadius.circular(5),
                    boxShadow: const [
                      BoxShadow(
                        color: Color(0x8A000000),
                        blurRadius: 20,
                        offset: Offset(0, 8),
                      ),
                    ],
                  ),
                  child: Ps5CoverArt(
                    entry: entry,
                    showTitle: false,
                    showEngineBadge: false,
                  ),
                ),
              ),
            ),
            AnimatedPositioned(
              key: const ValueKey('ps5-collapsed-game-title'),
              duration: duration,
              curve: Curves.easeOutCubic,
              left: collapsed ? 154 : 265,
              right: collapsed ? (compact ? 220 : 490) : 54,
              top: collapsed ? 43 : 273,
              child: AnimatedOpacity(
                opacity: collapsed ? 1 : 0,
                duration: const Duration(milliseconds: 260),
                child: AnimatedDefaultTextStyle(
                  duration: duration,
                  curve: Curves.easeOutCubic,
                  style: TextStyle(
                    color: Ps5Colors.text.withValues(alpha: 0.9),
                    fontSize: collapsed ? 25 : 22,
                    fontWeight: FontWeight.w400,
                    shadows: const [
                      Shadow(color: Color(0xA6000000), blurRadius: 14),
                    ],
                  ),
                  child: Text(
                    entry.displayNameOrName,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _Ps5ScreenshotCard extends StatefulWidget {
  const _Ps5ScreenshotCard({
    super.key,
    required this.focusNode,
    required this.path,
    required this.onFocusChanged,
    required this.onPressed,
  });

  final FocusNode focusNode;
  final String path;
  final ValueChanged<bool> onFocusChanged;
  final VoidCallback onPressed;

  @override
  State<_Ps5ScreenshotCard> createState() => _Ps5ScreenshotCardState();
}

class _Ps5ScreenshotCardState extends State<_Ps5ScreenshotCard> {
  bool _focused = false;
  bool _pressed = false;

  void _activate() {
    Ps5UiSounds.confirm();
    widget.onPressed();
  }

  @override
  Widget build(BuildContext context) {
    final active = _focused;
    return LayoutBuilder(
      builder: (context, constraints) {
        var width = (MediaQuery.sizeOf(context).width * 0.46)
            .clamp(320.0, 760.0)
            .toDouble();
        if (constraints.hasBoundedHeight) {
          final widthForHeight =
              (constraints.maxHeight - 44).clamp(180.0, double.infinity) *
              16 /
              9;
          if (widthForHeight < width) width = widthForHeight;
        }
        return SizedBox(
          width: width,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              const Text(
                '游戏截图',
                style: TextStyle(
                  color: Ps5Colors.textMuted,
                  fontSize: 18,
                  fontWeight: FontWeight.w400,
                ),
              ),
              const SizedBox(height: 13),
              FocusableActionDetector(
                focusNode: widget.focusNode,
                mouseCursor: SystemMouseCursors.click,
                onFocusChange: (value) {
                  if (value) Ps5UiSounds.tick();
                  setState(() => _focused = value);
                  widget.onFocusChanged(value);
                },
                shortcuts: const {
                  SingleActivator(LogicalKeyboardKey.enter): ActivateIntent(),
                  SingleActivator(LogicalKeyboardKey.numpadEnter):
                      ActivateIntent(),
                  SingleActivator(LogicalKeyboardKey.space): ActivateIntent(),
                  SingleActivator(LogicalKeyboardKey.gameButtonA):
                      ActivateIntent(),
                  SingleActivator(LogicalKeyboardKey.gameButton8):
                      ActivateIntent(),
                },
                actions: {
                  ActivateIntent: CallbackAction<ActivateIntent>(
                    onInvoke: (_) {
                      _activate();
                      return null;
                    },
                  ),
                },
                child: Semantics(
                  button: true,
                  label: '查看当前游戏截图',
                  child: MouseRegion(
                    child: GestureDetector(
                      behavior: HitTestBehavior.opaque,
                      onTap: _activate,
                      onTapDown: (_) => setState(() => _pressed = true),
                      onTapUp: (_) => setState(() => _pressed = false),
                      onTapCancel: () => setState(() => _pressed = false),
                      child: AnimatedScale(
                        scale: _pressed
                            ? 0.99
                            : active
                            ? 1.012
                            : 1,
                        duration: const Duration(milliseconds: 180),
                        curve: Curves.easeOutBack,
                        child: AspectRatio(
                          aspectRatio: 16 / 9,
                          child: Stack(
                            fit: StackFit.expand,
                            children: [
                              ClipRRect(
                                borderRadius: BorderRadius.circular(3),
                                child: AnimatedOpacity(
                                  opacity: active ? 1 : 0.72,
                                  duration: const Duration(milliseconds: 160),
                                  child: Image.file(
                                    File(widget.path),
                                    fit: BoxFit.cover,
                                    alignment: Alignment.centerLeft,
                                    filterQuality: FilterQuality.medium,
                                  ),
                                ),
                              ),
                              AnimatedContainer(
                                duration: const Duration(milliseconds: 160),
                                decoration: BoxDecoration(
                                  borderRadius: BorderRadius.circular(3),
                                  border: Border.all(
                                    color: active
                                        ? Ps5Colors.text
                                        : Colors.transparent,
                                    width: active ? 3 : 0,
                                  ),
                                  boxShadow: active
                                      ? const [
                                          BoxShadow(
                                            color: Color(0x73000000),
                                            blurRadius: 30,
                                            offset: Offset(0, 14),
                                          ),
                                        ]
                                      : null,
                                ),
                              ),
                              Ps5FocusShine(active: active, borderRadius: 3),
                            ],
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ],
          ),
        );
      },
    );
  }
}

class _Ps5ScreenshotPreview extends StatelessWidget {
  const _Ps5ScreenshotPreview({required this.path, required this.onClose});

  final String path;
  final VoidCallback onClose;

  @override
  Widget build(BuildContext context) {
    return Positioned.fill(
      key: const ValueKey('ps5-screenshot-preview'),
      child: Focus(
        autofocus: true,
        onKeyEvent: (_, event) {
          if (event is KeyDownEvent &&
              (event.logicalKey == LogicalKeyboardKey.escape ||
                  ps5InputAction(event.logicalKey) == Ps5InputAction.back)) {
            Ps5UiSounds.back();
            onClose();
            return KeyEventResult.handled;
          }
          return KeyEventResult.ignored;
        },
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: onClose,
          child: ColoredBox(
            color: const Color(0xF2000000),
            child: SafeArea(
              child: Stack(
                children: [
                  Positioned.fill(
                    child: Padding(
                      padding: const EdgeInsets.all(58),
                      child: Image.file(
                        File(path),
                        fit: BoxFit.contain,
                        alignment: Alignment.center,
                      ),
                    ),
                  ),
                  const Positioned(
                    right: 34,
                    bottom: 22,
                    child: Text(
                      'ESC / ○  返回',
                      style: TextStyle(
                        color: Ps5Colors.textMuted,
                        fontSize: 13,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _HeroBackdrop extends StatelessWidget {
  const _HeroBackdrop({required this.entry});

  final GameEntry entry;

  @override
  Widget build(BuildContext context) {
    final coverPath = entry.coverPath;
    if (coverPath != null && File(coverPath).existsSync()) {
      return Stack(
        fit: StackFit.expand,
        children: [
          Image.file(
            File(coverPath),
            fit: BoxFit.cover,
            alignment: Alignment.center,
            colorBlendMode: BlendMode.srcOver,
            color: const Color(0x24000000),
            errorBuilder: (context, error, stackTrace) =>
                Ps5CoverBackdropFallback(title: entry.displayNameOrName),
          ),
          const DecoratedBox(
            decoration: BoxDecoration(
              gradient: RadialGradient(
                center: Alignment(0.58, -0.08),
                radius: 0.92,
                colors: [Color(0x08000000), Color(0x77000000)],
              ),
            ),
          ),
        ],
      );
    }
    return Ps5CoverBackdropFallback(title: entry.displayNameOrName);
  }
}

class _AddGameHeroBackdrop extends StatelessWidget {
  const _AddGameHeroBackdrop({super.key});

  @override
  Widget build(BuildContext context) {
    return const CustomPaint(
      painter: _AddGameBackdropPainter(),
      child: SizedBox.expand(),
    );
  }
}

class _AddGameBackdropPainter extends CustomPainter {
  const _AddGameBackdropPainter();

  @override
  void paint(Canvas canvas, Size size) {
    final rect = Offset.zero & size;
    canvas.drawRect(rect, Paint()..color = const Color(0xFF050910));
    canvas.drawRect(
      rect,
      Paint()
        ..shader = ui.Gradient.linear(
          Offset(size.width, 0),
          Offset(0, size.height),
          const [Color(0xFF0E2036), Color(0xFF05080D)],
        ),
    );

    final focal = Offset(size.width * 0.70, size.height * 0.48);
    final extent = math.max(size.width, size.height);
    canvas.drawCircle(
      focal,
      extent * 0.56,
      Paint()
        ..shader = ui.Gradient.radial(
          focal,
          extent * 0.56,
          [
            Ps5Colors.accent.withValues(alpha: 0.15),
            Ps5Colors.blue.withValues(alpha: 0.07),
            Colors.transparent,
          ],
          const [0.0, 0.42, 1.0],
        ),
    );

    // 两道柔和的无边框光浪，给纯暗背景增加主视觉纵深。
    final waveOne = Path()
      ..moveTo(size.width * 0.28, size.height)
      ..cubicTo(
        size.width * 0.44,
        size.height * 0.62,
        size.width * 0.64,
        size.height * 0.36,
        size.width,
        size.height * 0.16,
      )
      ..lineTo(size.width, size.height * 0.56)
      ..cubicTo(
        size.width * 0.72,
        size.height * 0.66,
        size.width * 0.54,
        size.height * 0.84,
        size.width * 0.44,
        size.height,
      )
      ..close();
    canvas.drawPath(
      waveOne,
      Paint()
        ..shader = ui.Gradient.linear(
          Offset(size.width * 0.34, size.height),
          Offset(size.width, size.height * 0.2),
          [Colors.transparent, Ps5Colors.accent.withValues(alpha: 0.075)],
        ),
    );

    final waveTwo = Path()
      ..moveTo(size.width * 0.44, 0)
      ..cubicTo(
        size.width * 0.60,
        size.height * 0.30,
        size.width * 0.80,
        size.height * 0.44,
        size.width,
        size.height * 0.54,
      )
      ..lineTo(size.width, size.height * 0.22)
      ..cubicTo(
        size.width * 0.82,
        size.height * 0.18,
        size.width * 0.68,
        size.height * 0.08,
        size.width * 0.58,
        0,
      )
      ..close();
    canvas.drawPath(
      waveTwo,
      Paint()
        ..shader = ui.Gradient.linear(
          Offset(size.width * 0.48, 0),
          Offset(size.width, size.height * 0.48),
          [Colors.transparent, Ps5Colors.blue.withValues(alpha: 0.085)],
        ),
    );

    final unit = size.shortestSide;
    final markRadius = (unit * 0.14).clamp(44.0, 96.0);
    canvas.drawCircle(
      focal,
      markRadius * 1.45,
      Paint()
        ..shader = ui.Gradient.radial(focal, markRadius * 1.45, [
          Ps5Colors.accent.withValues(alpha: 0.18),
          Colors.transparent,
        ]),
    );

    final plusHalf = markRadius * 0.38;
    final plusPaint = Paint()
      ..strokeWidth = 3.0
      ..strokeCap = StrokeCap.round
      ..color = Ps5Colors.accent.withValues(alpha: 0.72);
    canvas.drawLine(
      focal - Offset(plusHalf, 0),
      focal + Offset(plusHalf, 0),
      plusPaint,
    );
    canvas.drawLine(
      focal - Offset(0, plusHalf),
      focal + Offset(0, plusHalf),
      plusPaint,
    );
  }

  @override
  bool shouldRepaint(_AddGameBackdropPainter oldDelegate) => false;
}

class _HeroActionButton extends StatefulWidget {
  const _HeroActionButton({
    super.key,
    required this.onPressed,
    this.icon,
    this.label,
    this.tooltip,
    this.wide = false,
    this.focusNode,
  });

  final VoidCallback onPressed;
  final IconData? icon;
  final String? label;
  final String? tooltip;
  final bool wide;
  final FocusNode? focusNode;

  @override
  State<_HeroActionButton> createState() => _HeroActionButtonState();
}

class _HeroActionButtonState extends State<_HeroActionButton> {
  bool _focused = false;
  bool _hovered = false;
  bool _pressed = false;

  @override
  Widget build(BuildContext context) {
    final active = _focused || _hovered;
    final button = FocusableActionDetector(
      focusNode: widget.focusNode,
      onFocusChange: (value) {
        if (value) Ps5UiSounds.tick();
        setState(() => _focused = value);
      },
      shortcuts: const {
        SingleActivator(LogicalKeyboardKey.enter): ActivateIntent(),
        SingleActivator(LogicalKeyboardKey.numpadEnter): ActivateIntent(),
        SingleActivator(LogicalKeyboardKey.space): ActivateIntent(),
        SingleActivator(LogicalKeyboardKey.gameButtonA): ActivateIntent(),
        SingleActivator(LogicalKeyboardKey.gameButton8): ActivateIntent(),
      },
      actions: {
        ActivateIntent: CallbackAction<ActivateIntent>(
          onInvoke: (_) {
            Ps5UiSounds.confirm();
            widget.onPressed();
            return null;
          },
        ),
      },
      child: MouseRegion(
        onEnter: (_) => setState(() => _hovered = true),
        onExit: (_) => setState(() {
          _hovered = false;
          _pressed = false;
        }),
        child: AnimatedScale(
          scale: _pressed
              ? 0.965
              : active
              ? 1.035
              : 1,
          duration: Duration(milliseconds: _pressed ? 70 : 210),
          curve: _pressed ? Curves.easeOutCubic : Curves.easeOutBack,
          child: Stack(
            children: [
              Material(
                color: active
                    ? const Color(0xFFD7D9DC)
                    : const Color(0xCC20242A),
                borderRadius: BorderRadius.circular(999),
                child: InkWell(
                  onTap: () {
                    Ps5UiSounds.confirm();
                    widget.onPressed();
                  },
                  onHighlightChanged: (value) =>
                      setState(() => _pressed = value),
                  borderRadius: BorderRadius.circular(999),
                  hoverColor: Colors.transparent,
                  focusColor: Colors.transparent,
                  splashColor: Colors.white.withValues(alpha: 0.08),
                  child: SizedBox(
                    width: widget.wide ? 268 : 68,
                    height: 64,
                    child: Row(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        if (widget.icon != null)
                          Icon(
                            widget.icon,
                            color: active
                                ? Ps5Colors.background
                                : Ps5Colors.text,
                            size: 25,
                          ),
                        if (widget.label != null) ...[
                          const SizedBox(width: 10),
                          Text(
                            widget.label!,
                            style: TextStyle(
                              color: active
                                  ? Ps5Colors.background
                                  : Ps5Colors.text,
                              fontSize: 19,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                        ],
                      ],
                    ),
                  ),
                ),
              ),
              Positioned.fill(
                child: Ps5AnimatedFocusBorder(
                  active: active,
                  borderRadius: 999,
                  strokeWidth: 1.8,
                ),
              ),
            ],
          ),
        ),
      ),
    );
    if (widget.tooltip == null) return button;
    return Tooltip(message: widget.tooltip!, child: button);
  }
}

class _EmptyLibrary extends StatelessWidget {
  const _EmptyLibrary({required this.onAdd});

  final VoidCallback onAdd;

  @override
  Widget build(BuildContext context) {
    return Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 460),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const SizedBox.square(
              dimension: 96,
              child: CustomPaint(painter: _Ps5StartupLogoPainter()),
            ),
            const SizedBox(height: 22),
            const Text(
              '库中暂无项目',
              style: TextStyle(
                color: Ps5Colors.text,
                fontSize: 28,
                fontWeight: FontWeight.w700,
              ),
            ),
            const SizedBox(height: 10),
            const Text(
              '选择一个包含游戏工程的文件夹，Art3m1s 会原地识别并导入。',
              textAlign: TextAlign.center,
              style: TextStyle(
                color: Ps5Colors.textMuted,
                fontSize: 14,
                height: 1.5,
              ),
            ),
            const SizedBox(height: 24),
            Ps5Button(
              primary: true,
              icon: Icons.folder_open_rounded,
              onPressed: onAdd,
              child: const Text('选择游戏文件夹'),
            ),
          ],
        ),
      ),
    );
  }
}

class _Ps5SearchOverlay extends StatefulWidget {
  const _Ps5SearchOverlay({
    required this.games,
    required this.onDismiss,
    required this.onSelected,
  });

  final List<GameEntry> games;
  final VoidCallback onDismiss;
  final ValueChanged<GameEntry> onSelected;

  @override
  State<_Ps5SearchOverlay> createState() => _Ps5SearchOverlayState();
}

class _Ps5SearchOverlayState extends State<_Ps5SearchOverlay> {
  final TextEditingController _controller = TextEditingController();
  final ScrollController _scrollController = ScrollController();
  String _query = '';

  @override
  void dispose() {
    _controller.dispose();
    _scrollController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final results = widget.games
        .where(
          (entry) =>
              _query.isEmpty ||
              entry.displayNameOrName.toLowerCase().contains(_query) ||
              entry.name.toLowerCase().contains(_query),
        )
        .toList();
    void dismiss() {
      Ps5UiSounds.back();
      widget.onDismiss();
    }

    final size = MediaQuery.sizeOf(context);
    final maxWidth = math.min(760.0, math.max(0.0, size.width - 48));
    final maxHeight = math.min(560.0, math.max(0.0, size.height - 100));

    return Focus(
      autofocus: true,
      onKeyEvent: (node, event) {
        if (event is KeyDownEvent &&
            ps5InputAction(event.logicalKey) == Ps5InputAction.back) {
          dismiss();
          return KeyEventResult.handled;
        }
        return KeyEventResult.ignored;
      },
      child: Stack(
        children: [
          Positioned.fill(
            child: GestureDetector(
              onTap: dismiss,
              child: const ColoredBox(color: Color(0xB8000000)),
            ),
          ),
          Align(
            alignment: Alignment.topCenter,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(24, 76, 24, 24),
              child: ConstrainedBox(
                constraints: BoxConstraints(
                  maxWidth: maxWidth,
                  maxHeight: maxHeight,
                ),
                child: Container(
                  padding: const EdgeInsets.all(20),
                  decoration: BoxDecoration(
                    gradient: const LinearGradient(
                      begin: Alignment.topLeft,
                      end: Alignment.bottomRight,
                      colors: [
                        Color(0xF23A373A),
                        Color(0xF21C222D),
                        Color(0xF20C121B),
                      ],
                      stops: [0, 0.48, 1],
                    ),
                    borderRadius: BorderRadius.circular(3),
                    boxShadow: const [
                      BoxShadow(
                        color: Color(0xA6000000),
                        blurRadius: 34,
                        offset: Offset(0, 16),
                      ),
                    ],
                  ),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      _Ps5SearchField(
                        controller: _controller,
                        onChanged: (value) =>
                            setState(() => _query = value.toLowerCase()),
                      ),
                      const SizedBox(height: 14),
                      Flexible(
                        child: results.isEmpty
                            ? const Center(
                                child: Text(
                                  '没有匹配的游戏',
                                  style: TextStyle(
                                    color: Ps5Colors.textMuted,
                                    fontSize: 14,
                                  ),
                                ),
                              )
                            : Scrollbar(
                                controller: _scrollController,
                                thumbVisibility: true,
                                thickness: 3,
                                radius: const Radius.circular(2),
                                child: ListView.builder(
                                  controller: _scrollController,
                                  shrinkWrap: true,
                                  clipBehavior: Clip.none,
                                  padding: const EdgeInsets.only(right: 12),
                                  itemCount: results.length,
                                  itemBuilder: (context, index) {
                                    final entry = results[index];
                                    return _Ps5SearchResultRow(
                                      entry: entry,
                                      onPressed: () => widget.onSelected(entry),
                                    );
                                  },
                                ),
                              ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _Ps5SearchField extends StatefulWidget {
  const _Ps5SearchField({required this.controller, required this.onChanged});

  final TextEditingController controller;
  final ValueChanged<String> onChanged;

  @override
  State<_Ps5SearchField> createState() => _Ps5SearchFieldState();
}

class _Ps5SearchFieldState extends State<_Ps5SearchField> {
  late final FocusNode _focusNode = FocusNode(debugLabel: 'PS5 search field')
    ..addListener(_handleFocusChange);

  void _handleFocusChange() {
    if (!mounted) return;
    if (_focusNode.hasFocus) Ps5UiSounds.tick();
    setState(() {});
  }

  Future<void> _openKeyboard() async {
    Ps5UiSounds.confirm();
    final result = await showPs5OnScreenKeyboard(
      context,
      title: '搜索游戏',
      initialValue: widget.controller.text,
      hintText: '搜索游戏',
    );
    if (!mounted || result == null) return;
    widget.controller.text = result;
    widget.onChanged(result);
  }

  @override
  void dispose() {
    _focusNode
      ..removeListener(_handleFocusChange)
      ..dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final focused = _focusNode.hasFocus;
    return Shortcuts(
      shortcuts: const {
        SingleActivator(LogicalKeyboardKey.enter): ActivateIntent(),
        SingleActivator(LogicalKeyboardKey.numpadEnter): ActivateIntent(),
        SingleActivator(LogicalKeyboardKey.space): ActivateIntent(),
        SingleActivator(LogicalKeyboardKey.gameButtonA): ActivateIntent(),
        SingleActivator(LogicalKeyboardKey.gameButton8): ActivateIntent(),
      },
      child: Actions(
        actions: {
          ActivateIntent: CallbackAction<ActivateIntent>(
            onInvoke: (_) {
              unawaited(_openKeyboard());
              return null;
            },
          ),
        },
        child: Stack(
          children: [
            TextField(
              controller: widget.controller,
              focusNode: _focusNode,
              autofocus: true,
              readOnly: true,
              onTap: () => unawaited(_openKeyboard()),
              style: const TextStyle(color: Ps5Colors.text, fontSize: 20),
              cursorColor: Ps5Colors.accent,
              decoration: InputDecoration(
                hintText: '搜索游戏',
                hintStyle: const TextStyle(color: Ps5Colors.textMuted),
                prefixIcon: const Icon(
                  Icons.search_rounded,
                  color: Ps5Colors.textMuted,
                ),
                filled: true,
                fillColor: focused
                    ? const Color(0xB51B222D)
                    : const Color(0x99101620),
                border: const OutlineInputBorder(
                  borderRadius: BorderRadius.all(Radius.circular(1)),
                  borderSide: BorderSide.none,
                ),
                enabledBorder: const OutlineInputBorder(
                  borderRadius: BorderRadius.all(Radius.circular(1)),
                  borderSide: BorderSide.none,
                ),
                focusedBorder: const OutlineInputBorder(
                  borderRadius: BorderRadius.all(Radius.circular(1)),
                  borderSide: BorderSide.none,
                ),
              ),
            ),
            Positioned.fill(
              child: Ps5AnimatedFocusBorder(
                active: focused,
                borderRadius: 1,
                strokeWidth: 1.7,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _Ps5SearchResultRow extends StatefulWidget {
  const _Ps5SearchResultRow({required this.entry, required this.onPressed});

  final GameEntry entry;
  final VoidCallback onPressed;

  @override
  State<_Ps5SearchResultRow> createState() => _Ps5SearchResultRowState();
}

class _Ps5SearchResultRowState extends State<_Ps5SearchResultRow> {
  bool _focused = false;
  bool _hovered = false;
  bool _pressed = false;

  @override
  Widget build(BuildContext context) {
    final active = _focused || _hovered;
    return Padding(
      padding: const EdgeInsets.only(bottom: 7),
      child: FocusableActionDetector(
        onFocusChange: (value) {
          if (value) Ps5UiSounds.tick();
          setState(() => _focused = value);
        },
        mouseCursor: SystemMouseCursors.click,
        shortcuts: const {
          SingleActivator(LogicalKeyboardKey.enter): ActivateIntent(),
          SingleActivator(LogicalKeyboardKey.numpadEnter): ActivateIntent(),
          SingleActivator(LogicalKeyboardKey.space): ActivateIntent(),
          SingleActivator(LogicalKeyboardKey.gameButtonA): ActivateIntent(),
          SingleActivator(LogicalKeyboardKey.gameButton8): ActivateIntent(),
        },
        actions: {
          ActivateIntent: CallbackAction<ActivateIntent>(
            onInvoke: (_) {
              Ps5UiSounds.confirm();
              widget.onPressed();
              return null;
            },
          ),
        },
        child: MouseRegion(
          onEnter: (_) => setState(() => _hovered = true),
          onExit: (_) => setState(() {
            _hovered = false;
            _pressed = false;
          }),
          child: GestureDetector(
            onTap: () {
              Ps5UiSounds.confirm();
              widget.onPressed();
            },
            onTapDown: (_) => setState(() => _pressed = true),
            onTapUp: (_) => setState(() => _pressed = false),
            onTapCancel: () => setState(() => _pressed = false),
            child: AnimatedScale(
              scale: _pressed
                  ? 0.985
                  : active
                  ? 1.012
                  : 1,
              duration: Duration(milliseconds: _pressed ? 70 : 180),
              curve: _pressed ? Curves.easeOutCubic : Curves.easeOutBack,
              child: Stack(
                children: [
                  AnimatedContainer(
                    duration: const Duration(milliseconds: 150),
                    curve: Curves.easeOutCubic,
                    padding: const EdgeInsets.symmetric(
                      horizontal: 13,
                      vertical: 10,
                    ),
                    decoration: BoxDecoration(
                      color: active
                          ? const Color(0x3D8C929A)
                          : const Color(0x66101620),
                      border: Border.all(
                        color: active
                            ? const Color(0xFF636870)
                            : Colors.transparent,
                      ),
                    ),
                    child: Row(
                      children: [
                        SizedBox.square(
                          dimension: 48,
                          child: Ps5CoverArt(
                            entry: widget.entry,
                            borderRadius: 3,
                            showTitle: false,
                            showEngineBadge: false,
                          ),
                        ),
                        const SizedBox(width: 13),
                        Expanded(
                          child: Text(
                            widget.entry.displayNameOrName,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                              color: Ps5Colors.text,
                              fontSize: 15,
                              fontWeight: FontWeight.w500,
                            ),
                          ),
                        ),
                        const Icon(
                          Icons.chevron_right_rounded,
                          color: Ps5Colors.textMuted,
                        ),
                      ],
                    ),
                  ),
                  Positioned.fill(
                    child: Ps5AnimatedFocusBorder(
                      active: active,
                      borderRadius: 1,
                      strokeWidth: 1.6,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _AddGameTile extends StatelessWidget {
  const _AddGameTile({
    required this.selected,
    required this.onFocus,
    required this.onTap,
  });

  final bool selected;
  final VoidCallback onFocus;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final active = selected;
    return AnimatedScale(
      scale: active ? _Ps5LibraryPageState._selectedTileScale : 1,
      alignment: Alignment.topCenter,
      duration: const Duration(milliseconds: 500),
      curve: Curves.easeOutBack,
      child: MouseRegion(
        onEnter: (_) => onFocus(),
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: () {
            if (active) {
              Ps5UiSounds.confirm();
            } else {
              Ps5UiSounds.tick();
            }
            onTap();
          },
          child: Ps5FocusFrame(
            selected: active,
            child: Stack(
              fit: StackFit.expand,
              children: [
                CustomPaint(painter: _AddGameTilePainter(selected: active)),
                Center(
                  child: Icon(
                    Icons.add_rounded,
                    size: 40,
                    color: active ? Ps5Colors.accent : Ps5Colors.textMuted,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _GameTile extends StatelessWidget {
  const _GameTile({
    super.key,
    required this.entry,
    required this.selected,
    required this.onFocus,
    required this.onTap,
  });

  final GameEntry entry;
  final bool selected;
  final VoidCallback onFocus;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final active = selected;
    return AnimatedScale(
      key: ValueKey('ps5-game-tile-${entry.path}'),
      scale: active ? _Ps5LibraryPageState._selectedTileScale : 1,
      alignment: Alignment.topCenter,
      duration: const Duration(milliseconds: 500),
      curve: Curves.easeOutBack,
      child: MouseRegion(
        onEnter: (_) => onFocus(),
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: () {
            if (active) {
              Ps5UiSounds.confirm();
            } else {
              Ps5UiSounds.tick();
            }
            onTap();
          },
          child: Ps5FocusFrame(
            selected: active,
            child: Ps5CoverArt(
              entry: entry,
              showTitle: true,
              showEngineBadge: true,
            ),
          ),
        ),
      ),
    );
  }
}

class _AddGameTilePainter extends CustomPainter {
  const _AddGameTilePainter({required this.selected});

  final bool selected;

  @override
  void paint(Canvas canvas, Size size) {
    final rect = Offset.zero & size;
    canvas.drawRect(
      rect,
      Paint()
        ..shader =
            ui.Gradient.linear(Offset.zero, Offset(size.width, size.height), [
              selected ? const Color(0xFF132942) : const Color(0xFF0D1826),
              const Color(0xFF060B12),
            ]),
    );
    final center = size.center(Offset.zero);
    canvas.drawCircle(
      center,
      size.shortestSide * 0.56,
      Paint()
        ..shader = ui.Gradient.radial(center, size.shortestSide * 0.56, [
          Ps5Colors.accent.withValues(alpha: selected ? 0.22 : 0.08),
          Colors.transparent,
        ]),
    );
  }

  @override
  bool shouldRepaint(_AddGameTilePainter oldDelegate) =>
      oldDelegate.selected != selected;
}

Route<T> _ps5SettingsRoute<T>(Widget page) {
  return PageRouteBuilder<T>(
    opaque: true,
    transitionDuration: const Duration(milliseconds: 380),
    reverseTransitionDuration: const Duration(milliseconds: 280),
    pageBuilder: (context, animation, secondaryAnimation) => page,
    transitionsBuilder: (context, animation, secondaryAnimation, child) {
      final fade = CurvedAnimation(
        parent: animation,
        curve: Curves.easeOutCubic,
        reverseCurve: Curves.easeInCubic,
      );
      final motion = CurvedAnimation(
        parent: animation,
        curve: Curves.easeOutCubic,
        reverseCurve: Curves.easeInCubic,
      );
      return FadeTransition(
        opacity: fade,
        child: SlideTransition(
          position: Tween<Offset>(
            begin: const Offset(0.075, 0),
            end: Offset.zero,
          ).animate(motion),
          child: child,
        ),
      );
    },
  );
}

class _Ps5SettingsHome extends StatelessWidget {
  const _Ps5SettingsHome();

  void _open(BuildContext context, String title, Widget child) {
    Navigator.of(context).push<void>(
      _ps5SettingsRoute(Ps5SettingsFrame(title: title, child: child)),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Ps5SettingsFrame(
      title: '设置',
      showBack: false,
      child: Align(
        alignment: Alignment.topCenter,
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 1180),
          child: ListView(
            padding: const EdgeInsets.fromLTRB(48, 54, 48, 72),
            children: [
              _Ps5SettingsNavItem(
                icon: Icons.display_settings_outlined,
                label: '图形与显示',
                caption: '图形后端、超分输出与显示选项',
                autofocus: true,
                onPressed: () => _open(
                  context,
                  '图形与显示',
                  const _Ps5SettingsPage(
                    section: _Ps5SettingsSection.rendering,
                  ),
                ),
              ),
              const _Ps5SettingsDivider(),
              _Ps5SettingsNavItem(
                icon: Icons.sports_esports_outlined,
                label: '游戏与辅助',
                caption: '文本翻译与游戏内显示',
                onPressed: () => _open(
                  context,
                  '游戏与辅助',
                  const _Ps5SettingsPage(section: _Ps5SettingsSection.runtime),
                ),
              ),
              const _Ps5SettingsDivider(),
              _Ps5SettingsNavItem(
                icon: Icons.bug_report_outlined,
                label: '开发者与诊断',
                caption: '调试、性能信息与日志导出',
                onPressed: () => _open(
                  context,
                  '开发者与诊断',
                  const _Ps5SettingsPage(section: _Ps5SettingsSection.debug),
                ),
              ),
              const _Ps5SettingsDivider(),
              _Ps5SettingsNavItem(
                icon: Icons.info_outline_rounded,
                label: '关于 Art3m1s',
                caption: '版本、项目仓库与第三方许可证',
                onPressed: () => _open(context, '关于', const _Ps5AboutPage()),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _Ps5SettingsDivider extends StatelessWidget {
  const _Ps5SettingsDivider();

  @override
  Widget build(BuildContext context) {
    return const Padding(
      padding: EdgeInsets.only(left: 84, right: 24),
      child: Divider(height: 1, thickness: 0.6, color: Color(0x28FFFFFF)),
    );
  }
}

class _Ps5SettingsNavItem extends StatefulWidget {
  const _Ps5SettingsNavItem({
    required this.icon,
    required this.label,
    required this.caption,
    required this.onPressed,
    this.autofocus = false,
  });

  final IconData icon;
  final String label;
  final String caption;
  final VoidCallback onPressed;
  final bool autofocus;

  @override
  State<_Ps5SettingsNavItem> createState() => _Ps5SettingsNavItemState();
}

class _Ps5SettingsNavItemState extends State<_Ps5SettingsNavItem> {
  final _focusSound = Ps5FocusSound();
  bool _focused = false;
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final active = _focused || _hovered;
    return FocusableActionDetector(
      autofocus: widget.autofocus,
      onFocusChange: (value) {
        _focusSound.onChange(value, defaultFocus: widget.autofocus);
        setState(() => _focused = value);
      },
      mouseCursor: SystemMouseCursors.click,
      shortcuts: const {
        SingleActivator(LogicalKeyboardKey.enter): ActivateIntent(),
        SingleActivator(LogicalKeyboardKey.numpadEnter): ActivateIntent(),
        SingleActivator(LogicalKeyboardKey.space): ActivateIntent(),
        SingleActivator(LogicalKeyboardKey.gameButtonA): ActivateIntent(),
        SingleActivator(LogicalKeyboardKey.gameButton8): ActivateIntent(),
      },
      actions: {
        ActivateIntent: CallbackAction<ActivateIntent>(
          onInvoke: (_) {
            Ps5UiSounds.confirm();
            widget.onPressed();
            return null;
          },
        ),
      },
      child: MouseRegion(
        onEnter: (_) => setState(() => _hovered = true),
        onExit: (_) => setState(() => _hovered = false),
        child: GestureDetector(
          onTap: () {
            Ps5UiSounds.confirm();
            widget.onPressed();
          },
          child: Stack(
            children: [
              AnimatedContainer(
                duration: const Duration(milliseconds: 160),
                curve: Curves.easeOutCubic,
                constraints: const BoxConstraints(minHeight: 92),
                padding: const EdgeInsets.symmetric(
                  horizontal: 26,
                  vertical: 18,
                ),
                decoration: BoxDecoration(
                  color: active ? const Color(0x2AFFFFFF) : Colors.transparent,
                  border: Border.all(
                    color: active
                        ? const Color(0xFF60656D)
                        : Colors.transparent,
                  ),
                ),
                child: Row(
                  children: [
                    SizedBox(
                      width: 58,
                      child: Icon(
                        widget.icon,
                        color: active ? Ps5Colors.text : Ps5Colors.menuMuted,
                        size: 30,
                      ),
                    ),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        mainAxisAlignment: MainAxisAlignment.center,
                        children: [
                          Text(
                            widget.label,
                            style: const TextStyle(
                              color: Ps5Colors.text,
                              fontSize: 21,
                              fontWeight: FontWeight.w400,
                            ),
                          ),
                          const SizedBox(height: 5),
                          Text(
                            widget.caption,
                            style: const TextStyle(
                              color: Ps5Colors.menuMuted,
                              fontSize: 14,
                            ),
                          ),
                        ],
                      ),
                    ),
                    const Icon(
                      Icons.chevron_right_rounded,
                      color: Ps5Colors.menuMuted,
                      size: 26,
                    ),
                  ],
                ),
              ),
              Positioned.fill(
                child: Ps5AnimatedFocusBorder(
                  active: active,
                  borderRadius: 1,
                  strokeWidth: 2,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

enum _Ps5SettingsSection { rendering, runtime, debug }

class _Ps5SettingsPage extends ConsumerWidget {
  const _Ps5SettingsPage({required this.section});

  final _Ps5SettingsSection section;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final settings = ref.watch(settingsProvider);
    final notifier = ref.read(settingsProvider.notifier);
    final backends = availableBackends();
    final selectedBackend = backends.firstWhere(
      (backend) => backend.value == settings.backend,
      orElse: () => backends.first,
    );

    return Scrollbar(
      thumbVisibility: true,
      child: SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(48, 30, 48, 72),
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 1200),
            child: Column(
              children: [
                if (section == _Ps5SettingsSection.rendering)
                  Ps5Section(
                    title: '渲染',
                    children: [
                      Ps5SettingRow(
                        label: '图形后端',
                        caption: backendName(selectedBackend.value),
                        trailing: selectedBackend.label,
                        autofocus: true,
                        onPressed: () async {
                          final value = await showPs5OptionPicker<int>(
                            context,
                            title: '图形后端',
                            selected: selectedBackend.value,
                            options: [
                              for (final backend in backends)
                                (
                                  value: backend.value,
                                  label: backend.label,
                                  caption: backendName(backend.value),
                                ),
                            ],
                          );
                          if (value != null) notifier.setBackend(value);
                        },
                      ),
                      if (Platform.isMacOS)
                        Ps5SettingRow(
                          label: 'Anime4K',
                          caption: '重建画面细节，可与 MetalFX 同时使用',
                          control: Ps5Switch(
                            value: settings.anime4k,
                            onChanged: notifier.setAnime4k,
                          ),
                          onPressed: () =>
                              notifier.setAnime4k(!settings.anime4k),
                        ),
                      if (supportsSpatialUpscalingSettings(settings.backend))
                        Ps5SettingRow(
                          label: Platform.isMacOS ? 'MetalFX 输出' : '超分输出',
                          caption: renderOutputDescription(
                            settings.renderOutputMode,
                            customWidth: settings.customRenderWidth,
                            customHeight: settings.customRenderHeight,
                          ),
                          trailing: settings.renderOutputMode.label,
                          onPressed: () async {
                            final value =
                                await showPs5OptionPicker<RenderOutputMode>(
                                  context,
                                  title: '超分输出',
                                  selected: settings.renderOutputMode,
                                  options: [
                                    for (final mode in RenderOutputMode.values)
                                      (
                                        value: mode,
                                        label: mode.label,
                                        caption: renderOutputDescription(
                                          mode,
                                          customWidth:
                                              settings.customRenderWidth,
                                          customHeight:
                                              settings.customRenderHeight,
                                        ),
                                      ),
                                  ],
                                );
                            if (value != null) {
                              notifier.setRenderOutputMode(value);
                            }
                          },
                        ),
                      if (supportsSpatialUpscalingSettings(settings.backend) &&
                          settings.renderOutputMode == RenderOutputMode.custom)
                        Ps5SettingRow(
                          label: '自定义分辨率',
                          caption: '输出保持游戏原始宽高比',
                          trailing:
                              '${settings.customRenderWidth} × ${settings.customRenderHeight}',
                          onPressed: () async {
                            final size = await showPs5RenderResolutionDialog(
                              context,
                              width: settings.customRenderWidth,
                              height: settings.customRenderHeight,
                            );
                            if (size != null) {
                              notifier.setCustomRenderSize(
                                size.width,
                                size.height,
                              );
                            }
                          },
                        ),
                    ],
                  ),
                if (section == _Ps5SettingsSection.runtime)
                  Ps5Section(
                    title: '运行时',
                    children: [
                      Ps5SettingRow(
                        label: '文本翻译',
                        caption: '离线补丁与在线翻译服务',
                        trailing: settings.translation.mode.label,
                        autofocus: true,
                        onPressed: () {
                          Navigator.of(context).push(
                            _ps5SettingsRoute<void>(
                              const Ps5TranslationSettingsScreen(),
                            ),
                          );
                        },
                      ),
                      Ps5SettingRow(
                        label: '显示帧率',
                        caption: '在游戏画面上显示实时 FPS',
                        control: Ps5Switch(
                          value: settings.showFps,
                          onChanged: notifier.setShowFps,
                        ),
                        onPressed: () => notifier.setShowFps(!settings.showFps),
                      ),
                    ],
                  ),
                if (section == _Ps5SettingsSection.debug)
                  Ps5Section(
                    title: '调试',
                    children: [
                      Ps5SettingRow(
                        label: '调试模式',
                        caption: '记录详细日志',
                        autofocus: true,
                        control: Ps5Switch(
                          value: settings.debugMode,
                          onChanged: notifier.setDebugMode,
                        ),
                        onPressed: () =>
                            notifier.setDebugMode(!settings.debugMode),
                      ),
                      Ps5SettingRow(
                        label: '脏区着色',
                        caption: '标记实际重绘区域',
                        control: Ps5Switch(
                          value: settings.damageVisualization,
                          onChanged: settings.debugMode
                              ? notifier.setDamageVisualization
                              : null,
                        ),
                        onPressed: settings.debugMode
                            ? () => notifier.setDamageVisualization(
                                !settings.damageVisualization,
                              )
                            : null,
                      ),
                      Ps5SettingRow(
                        label: 'Profiler 浮层',
                        caption: '显示分阶段耗时与内存统计',
                        control: Ps5Switch(
                          value: settings.profilerOverlay,
                          onChanged: settings.debugMode
                              ? notifier.setProfilerOverlay
                              : null,
                        ),
                        onPressed: settings.debugMode
                            ? () => notifier.setProfilerOverlay(
                                !settings.profilerOverlay,
                              )
                            : null,
                      ),
                      Ps5SettingRow(
                        label: '调试面板',
                        caption: '显示浮动监控面板',
                        control: Ps5Switch(
                          value: settings.debugOverlay,
                          onChanged: notifier.setDebugOverlay,
                        ),
                        onPressed: () =>
                            notifier.setDebugOverlay(!settings.debugOverlay),
                      ),
                      Ps5SettingRow(
                        label: '崩溃与错误上报',
                        caption: '上传不含游戏内容的诊断信息，重启后完全生效',
                        control: Ps5Switch(
                          value: settings.crashReportingEnabled,
                          onChanged: notifier.setCrashReportingEnabled,
                        ),
                        onPressed: () => notifier.setCrashReportingEnabled(
                          !settings.crashReportingEnabled,
                        ),
                      ),
                      Ps5SettingRow(
                        label: '导出日志',
                        caption: '把当前会话日志写入文件',
                        trailing: '导出',
                        onPressed: () async {
                          final file = await Log.exportToFile();
                          if (context.mounted) {
                            notify(context, '已导出: ${file.path}');
                          }
                        },
                      ),
                    ],
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _Ps5AboutPage extends StatelessWidget {
  const _Ps5AboutPage();

  static const _appRepository = 'https://github.com/Alphaly2K/art3m1s';
  static const _coreRepository = 'https://github.com/Alphaly2K/art3m1s-core';

  @override
  Widget build(BuildContext context) {
    return Scrollbar(
      thumbVisibility: true,
      child: SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(48, 30, 48, 72),
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 1200),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    const SizedBox.square(
                      dimension: 84,
                      child: CustomPaint(painter: _Ps5StartupLogoPainter()),
                    ),
                    const SizedBox(width: 18),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          const Text(
                            'Art3m1s',
                            style: TextStyle(
                              color: Ps5Colors.text,
                              fontSize: 28,
                              fontWeight: FontWeight.w800,
                            ),
                          ),
                          const SizedBox(height: 6),
                          Text(
                            '版本 ${AppInfo.displayVersion} · MPL-2.0',
                            style: const TextStyle(
                              color: Ps5Colors.textMuted,
                              fontSize: 13,
                            ),
                          ),
                          const SizedBox(height: 10),
                          const Text(
                            '桌面大屏界面 · 本地资料库 · 多引擎运行',
                            style: TextStyle(
                              color: Ps5Colors.textMuted,
                              fontSize: 12,
                              height: 1.5,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 30),
                const Ps5Section(
                  title: '仓库',
                  children: [
                    _RepoRow(
                      label: 'Flutter App',
                      url: _appRepository,
                      autofocus: true,
                    ),
                    _RepoRow(label: 'Rust Core', url: _coreRepository),
                  ],
                ),
                const SizedBox(height: 26),
                Ps5Section(
                  title: '开源与依赖',
                  children: [
                    Ps5SettingRow(
                      label: '第三方许可证',
                      caption: 'Flutter、Dart 与 Rust 依赖的完整许可文本',
                      trailing: '查看',
                      onPressed: () {
                        Navigator.of(context).push(
                          _ps5SettingsRoute<void>(const _Ps5LicensesPage()),
                        );
                      },
                    ),
                    const Ps5SettingRow(
                      label: 'Flutter / Dart',
                      caption:
                          'flutter_riverpod · path_provider · shared_preferences · ffi',
                    ),
                    const Ps5SettingRow(
                      label: 'Rust / Native',
                      caption:
                          'art3m1s-core · asb-interpreter · pfs-upk-rust · mlua · ANGLE',
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _RepoRow extends StatelessWidget {
  const _RepoRow({
    required this.label,
    required this.url,
    this.autofocus = false,
  });

  final String label;
  final String url;
  final bool autofocus;

  @override
  Widget build(BuildContext context) {
    return Ps5SettingRow(
      label: label,
      caption: url,
      trailing: '复制',
      autofocus: autofocus,
      onPressed: () async {
        await Clipboard.setData(ClipboardData(text: url));
        if (context.mounted) notify(context, '已复制');
      },
    );
  }
}

class _Ps5LicensesPage extends StatefulWidget {
  const _Ps5LicensesPage();

  @override
  State<_Ps5LicensesPage> createState() => _Ps5LicensesPageState();
}

class _Ps5LicensesPageState extends State<_Ps5LicensesPage> {
  late final Future<List<PackageLicenses>> _licenses = collectLicenses();

  @override
  Widget build(BuildContext context) {
    return Ps5SettingsFrame(
      title: '第三方许可证',
      child: FutureBuilder<List<PackageLicenses>>(
        future: _licenses,
        builder: (context, snapshot) {
          if (!snapshot.hasData) {
            return const Center(
              child: CircularProgressIndicator(
                color: Ps5Colors.accent,
                strokeWidth: 2.4,
              ),
            );
          }
          final packages = snapshot.data!;
          return Align(
            alignment: Alignment.topCenter,
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 1200),
              child: ListView.separated(
                padding: const EdgeInsets.fromLTRB(48, 10, 48, 72),
                itemCount: packages.length,
                separatorBuilder: (context, index) => const Padding(
                  padding: EdgeInsets.symmetric(horizontal: 20),
                  child: Divider(
                    height: 1,
                    thickness: 0.6,
                    color: Ps5Colors.line,
                  ),
                ),
                itemBuilder: (context, index) {
                  final package = packages[index];
                  return Ps5SettingRow(
                    label: package.package,
                    caption: '${package.licenses.length} 项授权',
                    trailing: '查看',
                    onPressed: () {
                      Navigator.of(context).push(
                        _ps5SettingsRoute<void>(
                          _LicenseDetailPage(package: package),
                        ),
                      );
                    },
                  );
                },
              ),
            ),
          );
        },
      ),
    );
  }
}

class _LicenseDetailPage extends StatelessWidget {
  const _LicenseDetailPage({required this.package});

  final PackageLicenses package;

  @override
  Widget build(BuildContext context) {
    return Ps5SettingsFrame(
      title: package.package,
      child: Scrollbar(
        thumbVisibility: true,
        child: ListView(
          padding: const EdgeInsets.fromLTRB(72, 10, 72, 72),
          children: [
            for (final paragraphs in package.licenses) ...[
              SelectableText(
                licenseText(paragraphs),
                style: const TextStyle(
                  color: Ps5Colors.textMuted,
                  fontSize: 13,
                  height: 1.6,
                ),
              ),
              const SizedBox(height: 28),
            ],
          ],
        ),
      ),
    );
  }
}
