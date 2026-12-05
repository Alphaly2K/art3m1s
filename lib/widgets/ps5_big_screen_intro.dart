import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/material.dart';

/// 过场时间轴与 tool/generate_ps5_sounds.py 合成的开机音效逐拍对应：
/// 白环四次侧面掠过、翻正、破开、圆点划入与锁定的时刻必须与该脚本一致。
const ps5BigScreenIntroDuration = Duration(milliseconds: 3600);

const _totalMs = 3600.0;
const _tumbleStartMs = 250.0;
const _faceOnMs = 1650.0;
const _openStartMs = 1700.0;
const _openEndMs = 1880.0;
const _dotStartMs = 1880.0;
const _lockMs = 2150.0;
const _fadeStartMs = 3150.0;

const _dotColor = Color(0xFF2FC6D8);
const _navy = Color(0xFF4A5BD4);
const _slate = Color(0xFF3A4356);
const _black = Color(0xFF000000);

// 以环半径为单位的新月几何：外圆减去偏向右上的裁切圆。新月两尖按白环的粗细
// 倒成圆头，圆点与内弧同心并内切于外圆，使新月与圆点共用同一个圆形轮廓。
const _thickness = 0.14;
const _tipRadius = _thickness / 2;
const _cutDistance = 0.42;
const _cutAngle = -0.576;
const _cutRadius = 0.84;
const _dotRadius = 1 - _cutDistance;

const _deckEase = Cubic(0.22, 1.0, 0.36, 1.0);

double _phase(double start, double end, double value) {
  if (end <= start) return value >= end ? 1.0 : 0.0;
  return ((value - start) / (end - start)).clamp(0.0, 1.0);
}

double _spring(double dt, double hz, double tau) =>
    dt < 0 ? 0 : math.exp(-dt / tau) * math.cos(2 * math.pi * hz * dt / 1000);

double _sineInOut(double t) => (1 - math.cos(math.pi * t)) / 2;

/// 半径 [outer] 的圆减去圆心距 [distance]、半径 [cut] 的裁切圆，破开处以 [tip] 为半径倒圆。
///
/// 圆头取内缩后两圆的交点为圆心，等价于将尖角新月以圆盘做闭运算；细侧厚度
/// 尚未小于圆头直径时它仍是闭合的环，因此环会在最薄处以两个圆头连续地断开。
Path _crescentPath(double outer, double distance, double cut, double tip) {
  final cutCenter = Offset(math.cos(_cutAngle), math.sin(_cutAngle)) * distance;
  final insetOuter = outer - tip;
  final insetCut = cut + tip;
  if (tip <= 1e-4 || distance <= insetOuter - insetCut + 1e-6) {
    return Path.combine(
      PathOperation.difference,
      Path()..addOval(Rect.fromCircle(center: Offset.zero, radius: outer)),
      Path()..addOval(Rect.fromCircle(center: cutCenter, radius: cut)),
    );
  }
  double wrap(double a) => a % (2 * math.pi);
  final half = math.acos(
    ((insetOuter * insetOuter + distance * distance - insetCut * insetCut) /
            (2 * insetOuter * distance))
        .clamp(-1.0, 1.0),
  );
  final start = _cutAngle + half;
  final end = _cutAngle - half;
  final tipA = Offset(math.cos(start), math.sin(start)) * insetOuter;
  final tipB = Offset(math.cos(end), math.sin(end)) * insetOuter;
  final innerA = (cutCenter - tipA).direction;
  final innerB = (cutCenter - tipB).direction;
  final fromCutA = (tipA - cutCenter).direction;
  final fromCutB = (tipB - cutCenter).direction;
  return Path()
    ..addArc(
      Rect.fromCircle(center: Offset.zero, radius: outer),
      start,
      2 * math.pi - 2 * half,
    )
    ..arcTo(
      Rect.fromCircle(center: tipB, radius: tip),
      end,
      wrap(innerB - end),
      false,
    )
    ..arcTo(
      Rect.fromCircle(center: cutCenter, radius: cut),
      fromCutB,
      -wrap(fromCutB - fromCutA),
      false,
    )
    ..arcTo(
      Rect.fromCircle(center: tipA, radius: tip),
      innerA,
      wrap(start - innerA),
      false,
    )
    ..close();
}

/// 大屏幕开机过场：粗白环由大变小地亮起，在空间里翻转两圈，环上三段彩色
/// 光段流动；翻正后在右上方破开成新月，青色圆点划入凹处锁定，几道细弧甩过
/// 一圈后散去。纯色平涂，过场期间拦截指针、悬停与按键焦点，零文字。
class Ps5BigScreenIntroOverlay extends StatelessWidget {
  const Ps5BigScreenIntroOverlay({super.key, required this.animation});

  final Animation<double> animation;

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: animation,
      builder: (context, _) {
        final t = animation.value.clamp(0.0, 1.0);
        if (t >= 1.0) return const SizedBox.shrink();
        return Focus(
          autofocus: true,
          canRequestFocus: true,
          onKeyEvent: (_, _) => KeyEventResult.handled,
          child: MouseRegion(
            opaque: true,
            hitTestBehavior: HitTestBehavior.opaque,
            child: Listener(
              behavior: HitTestBehavior.opaque,
              child: AbsorbPointer(
                child: SizedBox.expand(
                  key: const ValueKey('ps5-big-screen-intro'),
                  child: CustomPaint(
                    painter: _BootPainter(ms: t * _totalMs),
                    child: const SizedBox.expand(),
                  ),
                ),
              ),
            ),
          ),
        );
      },
    );
  }
}

class _BootPainter extends CustomPainter {
  const _BootPainter({required this.ms});

  final double ms;

  @override
  void paint(Canvas canvas, Size size) {
    final fade = Curves.easeInOutCubic.transform(
      _phase(_fadeStartMs, _totalMs, ms),
    );
    final alpha = 1.0 - fade;
    if (alpha <= 0.005) return;

    canvas.drawRect(
      Offset.zero & size,
      Paint()..color = _black.withValues(alpha: alpha),
    );

    final center = size.center(Offset.zero);
    final radius = (size.shortestSide * 0.095).clamp(40.0, 110.0);
    final recoil = ms > _lockMs
        ? 1 - 0.04 * _spring(ms - _lockMs, 5, 110)
        : 1.0;
    final scale =
        ui.lerpDouble(1.55, 1.25, _deckEase.transform(_phase(0, 900, ms)))! *
        ui.lerpDouble(
          1.0,
          0.8,
          _deckEase.transform(_phase(700, _faceOnMs, ms)),
        )! *
        (1 + 0.035 * _spring(ms - _faceOnMs, 6, 90)) *
        recoil;

    _paintRing(canvas, center, radius, scale, alpha);
    _paintEnding(canvas, center, radius, scale, alpha);
  }

  void _paintRing(
    Canvas canvas,
    Offset center,
    double radius,
    double scale,
    double alpha,
  ) {
    final tumble = _phase(_tumbleStartMs, _faceOnMs, ms);
    final axis = ui.lerpDouble(0.35, 1.25, tumble)!;
    final theta = 4 * math.pi * _sineInOut(tumble);
    // 绕屏幕平面内的倾斜轴翻转，并带透视。
    final transform = Matrix4.translationValues(center.dx, center.dy, 0)
        .multiplied(Matrix4.identity()..setEntry(3, 2, 1 / (6 * radius)))
        .multiplied(Matrix4.rotationZ(axis))
        .multiplied(Matrix4.rotationX(theta))
        .multiplied(Matrix4.rotationZ(-axis))
        .multiplied(Matrix4.diagonal3Values(scale, scale, 1));

    final open = Curves.easeInOutCubic.transform(
      _phase(_openStartMs, _openEndMs, ms),
    );
    final cutRadius = ui.lerpDouble(1 - _thickness, _cutRadius, open)!;
    const breakOpen =
        _thickness / (_cutDistance + _cutRadius - (1 - _thickness));
    final tip = _tipRadius * _phase(breakOpen, 1.0, open) * radius;
    final shape = _crescentPath(
      radius,
      _cutDistance * open * radius,
      cutRadius * radius,
      tip,
    );

    final appear = Curves.easeOutCubic.transform(_phase(0, 320, ms));
    final grey = ui.lerpDouble(40, 255, appear)!.round();

    canvas.save();
    canvas.transform(transform.storage);
    canvas.drawPath(
      shape,
      Paint()
        ..color = Color.fromARGB(
          255,
          grey,
          grey,
          grey,
        ).withValues(alpha: alpha),
    );

    // 沿环流动的三段彩色光段。
    final visible = (_phase(380, 620, ms) - _phase(1500, 1700, ms)).clamp(
      0.0,
      1.0,
    );
    if (visible > 0) {
      final track = Rect.fromCircle(
        center: Offset.zero,
        radius: radius * (1 - _thickness / 2),
      );
      final paint = Paint()
        ..style = PaintingStyle.stroke
        ..strokeCap = StrokeCap.round
        ..strokeWidth = radius * _thickness * 1.05;
      for (final (color, speed, offset) in const [
        (_navy, 2.1, 0.0),
        (_dotColor, -1.4, 2.2),
        (_slate, 1.1, 4.0),
      ]) {
        final head = offset + speed * ms / 1000 * 2.2;
        const span = 0.65;
        paint.color = color.withValues(alpha: visible * alpha);
        canvas.drawArc(
          track,
          speed > 0 ? head - span : head,
          span,
          false,
          paint,
        );
      }
    }
    canvas.restore();
  }

  Offset _dotPosition(Offset center, double radius, double scale, double t) {
    final e = _deckEase.transform(_phase(_dotStartMs, _lockMs, t));
    final start = center + Offset(4.2 * radius, -0.9 * radius);
    final control = center + Offset(2.4 * radius, -1.6 * radius);
    final target =
        center +
        Offset(math.cos(_cutAngle), math.sin(_cutAngle)) *
            (_cutDistance * radius * scale);
    return start * ((1 - e) * (1 - e)) +
        control * (2 * (1 - e) * e) +
        target * (e * e);
  }

  void _paintEnding(
    Canvas canvas,
    Offset center,
    double radius,
    double scale,
    double alpha,
  ) {
    if (ms < _dotStartMs) return;

    final at = _dotPosition(center, radius, scale, ms);
    final pop = 1 + 0.14 * _spring(ms - _lockMs, 5, 120);
    final grow = ui.lerpDouble(
      0.35,
      1,
      Curves.easeOutCubic.transform(_phase(_dotStartMs, _lockMs, ms)),
    )!;
    final r = _dotRadius * radius * grow * pop * scale;
    final dotPaint = Paint()..color = _dotColor.withValues(alpha: alpha);
    if (ms < _lockMs) {
      // 高速飞行时沿速度方向拉长，模拟动态模糊。
      final velocity =
          (at - _dotPosition(center, radius, scale, ms - 16)) * 2.2;
      final stretch = math.min(r * 1.6, velocity.distance);
      canvas.save();
      canvas.translate(at.dx, at.dy);
      canvas.rotate(velocity.direction);
      canvas.drawRRect(
        RRect.fromLTRBR(-stretch - r, -r, r, r, Radius.circular(r)),
        dotPaint,
      );
      canvas.restore();
    } else {
      canvas.drawCircle(at, r, dotPaint);
    }

    // 锁定后甩过一圈并散去的细弧。
    for (final (reach, color, direction, length, delay) in const [
      (1.55, _navy, 1.0, 2.2, 0.0),
      (1.3, _slate, -1.0, 1.6, 40.0),
      (1.75, _dotColor, 1.0, 0.9, 80.0),
    ]) {
      final p = _phase(_lockMs + delay, _lockMs + delay + 760, ms);
      if (p <= 0 || p >= 1) continue;
      final head = direction * (_cutAngle + 4.6 * _deckEase.transform(p));
      final span = length * (1 - p);
      canvas.drawArc(
        Rect.fromCircle(center: center, radius: reach * radius * scale),
        direction > 0 ? head - span : head,
        span,
        false,
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeCap = StrokeCap.round
          ..strokeWidth = 0.07 * radius * scale * (1 - 0.6 * p)
          ..color = color.withValues(alpha: (1 - p * p) * alpha),
      );
    }
  }

  @override
  bool shouldRepaint(_BootPainter oldDelegate) => oldDelegate.ms != ms;
}
