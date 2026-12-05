import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/material.dart';

import '../adaptive/ps5_chrome.dart';
import '../models/game_entry.dart';

class _Ps5CoverTheme {
  const _Ps5CoverTheme({
    required this.baseTop,
    required this.baseBottom,
    required this.glow,
    required this.accent,
    required this.variant,
  });

  final Color baseTop;
  final Color baseBottom;
  final Color glow;
  final Color accent;
  final int variant;

  static const _palettes = [
    (
      baseTop: Color(0xFF11243B),
      baseBottom: Color(0xFF070E18),
      glow: Color(0xFF3CE7FF),
      accent: Color(0xFF60A5FA),
    ),
    (
      baseTop: Color(0xFF191E42),
      baseBottom: Color(0xFF080A17),
      glow: Color(0xFF818CF8),
      accent: Color(0xFF38BDF8),
    ),
    (
      baseTop: Color(0xFF0D2930),
      baseBottom: Color(0xFF061015),
      glow: Color(0xFF2DD4BF),
      accent: Color(0xFF3CE7FF),
    ),
    (
      baseTop: Color(0xFF14223B),
      baseBottom: Color(0xFF080D16),
      glow: Color(0xFF60A5FA),
      accent: Color(0xFF93C5FD),
    ),
    (
      baseTop: Color(0xFF241736),
      baseBottom: Color(0xFF0B0814),
      glow: Color(0xFFC084FC),
      accent: Color(0xFF60A5FA),
    ),
    (
      baseTop: Color(0xFF271E17),
      baseBottom: Color(0xFF0B0A0C),
      glow: Color(0xFFF5B971),
      accent: Color(0xFF60A5FA),
    ),
  ];

  factory _Ps5CoverTheme.forTitle(String title) {
    final normalized = title.trim();
    var hash = 0x811c9dc5;
    for (final unit in normalized.codeUnits) {
      hash ^= unit;
      hash = (hash * 0x01000193) & 0xFFFFFFFF;
    }
    final palette = _palettes[hash % _palettes.length];
    return _Ps5CoverTheme(
      baseTop: palette.baseTop,
      baseBottom: palette.baseBottom,
      glow: palette.glow,
      accent: palette.accent,
      variant: (hash ~/ _palettes.length) % 3,
    );
  }
}

String _coverInitial(String title) {
  final trimmed = title.trim();
  if (trimmed.isEmpty) return 'A';
  return String.fromCharCode(trimmed.runes.first).toUpperCase();
}

void _paintLunarEmblem({
  required Canvas canvas,
  required Offset center,
  required double radius,
  required Color glow,
  required Color accent,
  required double fillAlpha,
}) {
  const cutAngle = -0.576;
  final cutOffset =
      Offset(math.cos(cutAngle), math.sin(cutAngle)) * (radius * 0.42);
  final crescent = Path.combine(
    PathOperation.difference,
    Path()..addOval(Rect.fromCircle(center: center, radius: radius)),
    Path()..addOval(
      Rect.fromCircle(center: center + cutOffset, radius: radius * 0.84),
    ),
  );
  canvas.drawPath(
    crescent,
    Paint()
      ..shader = ui.Gradient.linear(
        center - Offset(radius, radius),
        center + Offset(radius * 0.4, radius),
        [
          glow.withValues(alpha: fillAlpha),
          accent.withValues(alpha: fillAlpha * 0.55),
        ],
      ),
  );
  canvas.drawCircle(
    center + cutOffset,
    radius * 0.34,
    Paint()..color = glow.withValues(alpha: fillAlpha * 0.7),
  );
}

class Ps5CoverArt extends StatelessWidget {
  const Ps5CoverArt({
    super.key,
    required this.entry,
    this.borderRadius = 5,
    this.showTitle = true,
    this.showEngineBadge = false,
  });

  final GameEntry entry;
  final double borderRadius;
  final bool showTitle;
  final bool showEngineBadge;

  @override
  Widget build(BuildContext context) {
    final fallback = Ps5CoverFallback(
      title: entry.displayNameOrName,
      engineLabel: showEngineBadge ? entry.engine.label : null,
      showTitle: showTitle,
    );
    final coverPath = entry.coverPath;
    final content = coverPath != null && File(coverPath).existsSync()
        ? Image.file(
            File(coverPath),
            width: double.infinity,
            height: double.infinity,
            fit: BoxFit.cover,
            errorBuilder: (context, error, stackTrace) => fallback,
          )
        : fallback;
    return ClipRRect(
      borderRadius: BorderRadius.circular(borderRadius),
      child: content,
    );
  }
}

class Ps5CoverFallback extends StatelessWidget {
  const Ps5CoverFallback({
    super.key,
    required this.title,
    this.engineLabel,
    this.showTitle = true,
  });

  final String title;
  final String? engineLabel;
  final bool showTitle;

  @override
  Widget build(BuildContext context) {
    final theme = _Ps5CoverTheme.forTitle(title);
    final initial = _coverInitial(title);
    return LayoutBuilder(
      builder: (context, constraints) {
        final width = constraints.maxWidth.isFinite
            ? constraints.maxWidth
            : 184.0;
        final height = constraints.maxHeight.isFinite
            ? constraints.maxHeight
            : 184.0;
        final minSide = math.min(width, height);
        final compact = width < 96 || height < 96;
        return Stack(
          fit: StackFit.expand,
          children: [
            CustomPaint(
              painter: _CoverFallbackPainter(
                theme: theme,
                compact: compact,
                initial: initial,
              ),
            ),
            if (compact)
              Center(
                child: Text(
                  initial,
                  style: TextStyle(
                    color: Ps5Colors.text.withValues(alpha: 0.92),
                    fontSize: (minSide * 0.44).clamp(16.0, 34.0),
                    fontWeight: FontWeight.w700,
                    shadows: const [
                      Shadow(
                        color: Color(0x88000000),
                        blurRadius: 8,
                        offset: Offset(0, 2),
                      ),
                    ],
                  ),
                ),
              )
            else ...[
              if (engineLabel != null && engineLabel!.isNotEmpty)
                Positioned(
                  left: 12,
                  right: 12,
                  top: 11,
                  child: Text(
                    engineLabel!,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      color: Ps5Colors.text.withValues(alpha: 0.56),
                      fontSize: 10,
                      fontWeight: FontWeight.w500,
                      letterSpacing: 0.4,
                    ),
                  ),
                ),
              if (showTitle)
                Positioned(
                  left: 0,
                  right: 0,
                  bottom: 0,
                  height: height * 0.48,
                  child: DecoratedBox(
                    decoration: const BoxDecoration(
                      gradient: LinearGradient(
                        begin: Alignment.topCenter,
                        end: Alignment.bottomCenter,
                        colors: [Colors.transparent, Color(0xD805080D)],
                        stops: [0.0, 0.92],
                      ),
                    ),
                    child: Padding(
                      padding: const EdgeInsets.fromLTRB(12, 0, 12, 11),
                      child: Align(
                        alignment: Alignment.bottomLeft,
                        child: Text(
                          title,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            color: Ps5Colors.text.withValues(alpha: 0.94),
                            fontSize: (minSide * 0.074).clamp(11.5, 14.5),
                            fontWeight: FontWeight.w600,
                            height: 1.24,
                            shadows: const [
                              Shadow(
                                color: Color(0xB3000000),
                                blurRadius: 8,
                                offset: Offset(0, 1),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
            ],
          ],
        );
      },
    );
  }
}

class _CoverFallbackPainter extends CustomPainter {
  const _CoverFallbackPainter({
    required this.theme,
    required this.compact,
    required this.initial,
  });

  final _Ps5CoverTheme theme;
  final bool compact;
  final String initial;

  @override
  void paint(Canvas canvas, Size size) {
    final rect = Offset.zero & size;
    final minSide = size.shortestSide;
    canvas.drawRect(
      rect,
      Paint()
        ..shader = ui.Gradient.linear(
          Offset.zero,
          Offset(size.width, size.height),
          [theme.baseTop, theme.baseBottom],
        ),
    );

    final primaryCenter = Offset(size.width * 0.78, size.height * 0.22);
    canvas.drawCircle(
      primaryCenter,
      minSide * 0.78,
      Paint()
        ..shader = ui.Gradient.radial(primaryCenter, minSide * 0.78, [
          theme.glow.withValues(alpha: compact ? 0.28 : 0.24),
          Colors.transparent,
        ]),
    );

    final secondaryCenter = Offset(size.width * 0.16, size.height * 0.86);
    canvas.drawCircle(
      secondaryCenter,
      minSide * 0.65,
      Paint()
        ..shader = ui.Gradient.radial(secondaryCenter, minSide * 0.65, [
          theme.accent.withValues(alpha: 0.11),
          Colors.transparent,
        ]),
    );

    // 柔和的斜向高光带，给纯暗卡面增加控制台玻璃质感。
    final sheenPath = Path()
      ..moveTo(size.width * 0.18, 0)
      ..lineTo(size.width * 0.54, 0)
      ..lineTo(size.width * 0.12, size.height)
      ..lineTo(-size.width * 0.12, size.height)
      ..close();
    canvas.drawPath(
      sheenPath,
      Paint()
        ..shader = ui.Gradient.linear(
          Offset(size.width * 0.3, 0),
          Offset(0, size.height),
          [Colors.white.withValues(alpha: 0.05), Colors.transparent],
        ),
    );

    if (!compact) {
      final orbitCenters = [
        Offset(size.width * 0.76, size.height * 0.28),
        Offset(size.width * 0.72, size.height * 0.34),
        Offset(size.width * 0.80, size.height * 0.24),
      ];
      _paintLunarEmblem(
        canvas: canvas,
        center: orbitCenters[theme.variant],
        radius: minSide * 0.19,
        glow: theme.glow,
        accent: theme.accent,
        fillAlpha: 0.13,
      );

      final fontSize = (minSide * 0.56).clamp(56.0, 118.0);
      final tp = TextPainter(
        text: TextSpan(
          text: initial,
          style: TextStyle(
            fontSize: fontSize,
            fontWeight: FontWeight.w800,
            height: 1.0,
            color: Colors.white,
          ),
        ),
        textDirection: TextDirection.ltr,
      )..layout();
      final pos = Offset(
        (size.width - tp.width) * 0.66,
        (size.height - tp.height) * 0.46,
      );
      TextPainter(
          text: TextSpan(
            text: initial,
            style: TextStyle(
              fontSize: fontSize,
              fontWeight: FontWeight.w800,
              height: 1.0,
              foreground: Paint()
                ..shader = ui.Gradient.linear(pos, pos + Offset(0, tp.height), [
                  Colors.white.withValues(alpha: 0.20),
                  Colors.white.withValues(alpha: 0.03),
                ]),
            ),
          ),
          textDirection: TextDirection.ltr,
        )
        ..layout()
        ..paint(canvas, pos);
    }
  }

  @override
  bool shouldRepaint(_CoverFallbackPainter oldDelegate) {
    return oldDelegate.theme.baseTop != theme.baseTop ||
        oldDelegate.theme.variant != theme.variant ||
        oldDelegate.compact != compact ||
        oldDelegate.initial != initial;
  }
}

class Ps5CoverBackdropFallback extends StatelessWidget {
  const Ps5CoverBackdropFallback({super.key, required this.title});

  final String title;

  @override
  Widget build(BuildContext context) {
    final theme = _Ps5CoverTheme.forTitle(title);
    final initial = _coverInitial(title);
    return CustomPaint(
      painter: _CoverBackdropPainter(theme: theme, initial: initial),
      child: const SizedBox.expand(),
    );
  }
}

class _CoverBackdropPainter extends CustomPainter {
  const _CoverBackdropPainter({required this.theme, required this.initial});

  final _Ps5CoverTheme theme;
  final String initial;

  @override
  void paint(Canvas canvas, Size size) {
    final rect = Offset.zero & size;
    canvas.drawRect(rect, Paint()..color = Ps5Colors.background);
    canvas.drawRect(
      rect,
      Paint()
        ..shader = ui.Gradient.linear(
          Offset(size.width, 0),
          Offset(0, size.height),
          [theme.baseTop.withValues(alpha: 0.65), Ps5Colors.background],
        ),
    );

    final focal = Offset(size.width * 0.70, size.height * 0.40);
    final extent = math.max(size.width, size.height);
    canvas.drawCircle(
      focal,
      extent * 0.56,
      Paint()
        ..shader = ui.Gradient.radial(
          focal,
          extent * 0.56,
          [
            theme.glow.withValues(alpha: 0.16),
            theme.accent.withValues(alpha: 0.06),
            Colors.transparent,
          ],
          const [0.0, 0.45, 1.0],
        ),
    );

    final secondary = Offset(size.width * 0.48, size.height * 0.78);
    canvas.drawCircle(
      secondary,
      extent * 0.36,
      Paint()
        ..shader = ui.Gradient.radial(secondary, extent * 0.36, [
          theme.accent.withValues(alpha: 0.08),
          Colors.transparent,
        ]),
    );

    final unit = size.shortestSide;
    _paintLunarEmblem(
      canvas: canvas,
      center: focal + Offset(unit * (theme.variant - 1) * 0.04, 0),
      radius: unit * 0.17,
      glow: theme.glow,
      accent: theme.accent,
      fillAlpha: 0.10,
    );

    final fontSize = (unit * 0.48).clamp(220.0, 340.0);
    final measure = TextPainter(
      text: TextSpan(
        text: initial,
        style: TextStyle(
          fontSize: fontSize,
          fontWeight: FontWeight.w800,
          height: 1.0,
          color: Colors.white,
        ),
      ),
      textDirection: TextDirection.ltr,
    )..layout();
    final pos = Offset(
      (size.width - measure.width) * 0.79,
      (size.height - measure.height) * 0.47,
    );
    TextPainter(
        text: TextSpan(
          text: initial,
          style: TextStyle(
            fontSize: fontSize,
            fontWeight: FontWeight.w800,
            height: 1.0,
            foreground: Paint()
              ..shader = ui.Gradient.linear(
                pos,
                pos + Offset(0, measure.height),
                [
                  theme.glow.withValues(alpha: 0.08),
                  theme.glow.withValues(alpha: 0.03),
                  Colors.transparent,
                ],
                const [0.0, 0.62, 1.0],
              ),
          ),
        ),
        textDirection: TextDirection.ltr,
      )
      ..layout()
      ..paint(canvas, pos);
  }

  @override
  bool shouldRepaint(_CoverBackdropPainter oldDelegate) {
    return oldDelegate.theme.baseTop != theme.baseTop ||
        oldDelegate.theme.variant != theme.variant ||
        oldDelegate.initial != initial;
  }
}
