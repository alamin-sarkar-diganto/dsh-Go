// SPDX-FileCopyrightText: 2026 CikeSeven
// SPDX-License-Identifier: MIT
// See THIRD_PARTY_NOTICES.md.

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import 'backdrop_frame.dart';
import 'surfaces.dart';

/// Full-screen page background: vertical Mist Glass gradient + two faint
/// glows (accent top-right, haze bottom-left) — the gradient DSH Go painted
/// with no wallpaper / theme-pack picture set. Lite Agent has neither, so
/// those layers and their wallpaper imports are gone; the look is unchanged.
///
/// Carries a transparent [Material] so ink splashes paint above the gradient.
class AppBackdrop extends StatelessWidget {
  const AppBackdrop({super.key, required this.child, this.glow = true});

  final Widget child;

  /// Whether to paint the glows.
  final bool glow;

  @override
  Widget build(BuildContext context) {
    final s = DshSurfaces.of(context);
    return Stack(
      fit: StackFit.expand,
      children: [
        Positioned.fill(
          child: IgnorePointer(
            child: RepaintBoundary(
              child: CustomPaint(
                painter: _BackdropPainter(
                  top: s.backdropTop,
                  bottom: s.backdropBottom,
                  glowPrimary: glow ? s.glowPrimary : null,
                  glowSecondary: glow ? s.glowSecondary : null,
                ),
              ),
            ),
          ),
        ),
        Material(type: MaterialType.transparency, child: child),
      ],
    );
  }
}

/// A band of the same backdrop: solid for [solidHeight] at the bottom (or
/// [BackdropVeil.top] at the top), feathering out beyond it. Sits above
/// scrolling content and below floating controls so content fades into the
/// page instead of seaming behind the glass. Must fill the page and align
/// with its top-left; split-layout columns say where they sit via
/// [BackdropFrame].
class BackdropVeil extends StatelessWidget {
  const BackdropVeil({super.key, required this.solidHeight, double? feather, this.featherListenable, this.glow = true})
    : _feather = feather ?? 14,
      fromTop = false;

  BackdropVeil.top({super.key, required double height, double? feather, this.featherListenable, this.glow = true})
    : solidHeight = _FixedHeight(height),
      _feather = feather ?? 14,
      fromTop = true;

  /// Maps a 0..1 progress listenable into a feather height (repaint only).
  static ValueListenable<double> lerpFeather(ValueListenable<double> progress, double begin, double end) =>
      _LerpDoubleListenable(progress, begin, end);

  /// Solid band height, read at paint time so layout can write it after
  /// placing floating controls without a rebuild.
  final ValueListenable<double> solidHeight;
  final double _feather;

  double get feather => featherListenable?.value ?? _feather;
  final ValueListenable<double>? featherListenable;
  final bool glow;
  final bool fromTop;

  @override
  Widget build(BuildContext context) {
    final s = DshSurfaces.of(context);
    final frame = BackdropFrame.maybeOf(context);
    return IgnorePointer(
      child: RepaintBoundary(
        child: CustomPaint(
          size: Size.infinite,
          painter: _VeilPainter(
            solidHeight: solidHeight,
            feather: featherListenable ?? _FixedHeight(_feather),
            fromTop: fromTop,
            backdrop: _BackdropPainter(
              top: s.backdropTop,
              bottom: s.backdropBottom,
              glowPrimary: glow ? s.glowPrimary : null,
              glowSecondary: glow ? s.glowSecondary : null,
              area: frame?.area ?? MediaQuery.sizeOf(context),
              origin: frame?.origin ?? Offset.zero,
            ),
          ),
        ),
      ),
    );
  }
}

class _LerpDoubleListenable implements ValueListenable<double> {
  _LerpDoubleListenable(this.source, this.begin, this.end);

  final ValueListenable<double> source;
  final double begin;
  final double end;

  @override
  double get value => begin + (end - begin) * source.value.clamp(0.0, 1.0);

  @override
  void addListener(VoidCallback listener) => source.addListener(listener);

  @override
  void removeListener(VoidCallback listener) => source.removeListener(listener);
}

class _FixedHeight implements ValueListenable<double> {
  const _FixedHeight(this.value);

  @override
  final double value;

  @override
  void addListener(VoidCallback listener) {}

  @override
  void removeListener(VoidCallback listener) {}
}

class _VeilPainter extends CustomPainter {
  _VeilPainter({required this.solidHeight, required this.feather, required this.backdrop, this.fromTop = false})
    : super(repaint: feather is _FixedHeight ? solidHeight : Listenable.merge([solidHeight, feather]));

  final ValueListenable<double> solidHeight;
  final ValueListenable<double> feather;
  final _BackdropPainter backdrop;
  final bool fromTop;

  @override
  void paint(Canvas canvas, Size size) {
    final f = feather.value;
    final band = (solidHeight.value + f).clamp(0.0, size.height);
    if (band <= 0) return;
    final rect = fromTop
        ? Rect.fromLTWH(0, 0, size.width, band)
        : Rect.fromLTWH(0, size.height - band, size.width, band);
    final fade = (f / band).clamp(0.0, 1.0);
    // Eased ramp: a linear one reads as a crease at both ends.
    final samples = f > 16 ? 16 : 8;
    final stops = <double>[];
    final colors = <Color>[];
    if (fromTop) {
      stops.add(0);
      colors.add(Colors.black);
    }
    for (var i = 0; i <= samples; i++) {
      final t = i / samples;
      stops.add(fromTop ? 1 - fade + fade * t : fade * t);
      final alpha = Curves.easeInOutCubic.transform(t);
      colors.add(Colors.black.withValues(alpha: fromTop ? 1 - alpha : alpha));
    }
    if (!fromTop) {
      stops.add(1);
      colors.add(Colors.black);
    }
    canvas.saveLayer(rect, Paint());
    if (f <= 0) canvas.clipRect(rect);
    backdrop.paintRegion(canvas, size);
    canvas.drawPaint(
      Paint()
        ..blendMode = BlendMode.dstIn
        ..shader = LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: colors,
          stops: stops,
        ).createShader(rect),
    );
    canvas.restore();
  }

  @override
  bool shouldRepaint(_VeilPainter old) =>
      old.solidHeight != solidHeight ||
      old.feather != feather ||
      old.fromTop != fromTop ||
      backdrop.shouldRepaint(old.backdrop);
}

class _BackdropPainter extends CustomPainter {
  const _BackdropPainter({
    required this.top,
    required this.bottom,
    this.glowPrimary,
    this.glowSecondary,
    this.area,
    this.origin = Offset.zero,
  });

  final Color top;
  final Color bottom;
  final Color? glowPrimary;
  final Color? glowSecondary;

  /// Whole backdrop size when painting only a band of it.
  final Size? area;

  /// Where the canvas sits inside [area].
  final Offset origin;

  @override
  void paint(Canvas canvas, Size canvasSize) => paintRegion(canvas, canvasSize);

  void paintRegion(Canvas canvas, Size canvasSize) {
    final size = area ?? canvasSize;
    if (area != null) {
      canvas.save();
      canvas.clipRect(Offset.zero & canvasSize);
      canvas.translate(-origin.dx, -origin.dy);
    }
    final rect = Offset.zero & size;
    canvas.drawRect(
      rect,
      Paint()
        ..shader = LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: [top, bottom],
        ).createShader(rect),
    );
    final longest = size.longestSide;
    if (glowPrimary case final color?) {
      _glow(canvas, Offset(size.width * 0.92, 0), longest * 0.62, color);
    }
    if (glowSecondary case final color?) {
      _glow(canvas, Offset(0, size.height), longest * 0.55, color);
    }
    if (area != null) canvas.restore();
  }

  void _glow(Canvas canvas, Offset center, double radius, Color color) {
    final bounds = Rect.fromCircle(center: center, radius: radius);
    canvas.drawRect(
      bounds,
      Paint()
        ..shader = RadialGradient(colors: [color, color.withValues(alpha: 0)], stops: const [0, 1]).createShader(bounds),
    );
  }

  @override
  bool shouldRepaint(_BackdropPainter old) =>
      old.top != top ||
      old.bottom != bottom ||
      old.glowPrimary != glowPrimary ||
      old.glowSecondary != glowSecondary ||
      old.area != area ||
      old.origin != origin;
}
