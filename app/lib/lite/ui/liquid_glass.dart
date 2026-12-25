import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/physics.dart';

import '../lite_settings.dart';

/// Editable liquid-glass card configuration (Settings > Appearance >
/// Liquid Glass). Real BackdropFilter blur + translucent fill +
/// specular border + spring squish press. Performance-safe on the
/// Innova 30: blur sigma capped, one BackdropFilter per card, and
/// the whole effect is opt-in (default off).
class LiquidGlassConfig {
  const LiquidGlassConfig({
    this.enabled = false,
    this.blur = 14,
    this.opacity = 0.55,
    this.squish = 0.04,
    this.stiffness = 320,
    this.damping = 18,
    this.durationMs = 420,
  });

  final bool enabled;

  /// Backdrop blur sigma (0..30).
  final double blur;

  /// Fill opacity (0.1..0.95). Lower = more transparent.
  final double opacity;

  /// Press squish intensity: scale goes to 1 - squish (0..0.12).
  final double squish;

  /// Spring stiffness (80..600).
  final double stiffness;

  /// Spring damping (5..40). Lower = bouncier.
  final double damping;

  /// Nominal animation duration in ms (150..900), used as the
  /// spring settle budget.
  final int durationMs;

  static LiquidGlassConfig fromSettings(LiteSettings settings) {
    return LiquidGlassConfig(
      enabled: settings.boolExtra('liquidGlass') ||
          settings.stringExtra('themeOption', fallback: 'default') != 'default',
      blur: settings.doubleExtra('liquidGlassBlur', fallback: 14).clamp(0, 30),
      opacity:
          settings.doubleExtra('liquidGlassOpacity', fallback: 0.55).clamp(0.1, 0.95),
      squish:
          settings.doubleExtra('liquidGlassSquish', fallback: 0.04).clamp(0, 0.12),
      stiffness:
          settings.doubleExtra('liquidGlassStiffness', fallback: 320).clamp(80, 600),
      damping:
          settings.doubleExtra('liquidGlassDamping', fallback: 18).clamp(5, 40),
      durationMs:
          settings.doubleExtra('liquidGlassDuration', fallback: 420).round().clamp(150, 900),
    );
  }

  static const presets = <String, LiquidGlassConfig>{
    'Subtle': LiquidGlassConfig(
        enabled: true, blur: 8, opacity: 0.75, squish: 0.02, stiffness: 420, damping: 26, durationMs: 300),
    'Classic': LiquidGlassConfig(enabled: true),
    'Jelly': LiquidGlassConfig(
        enabled: true, blur: 18, opacity: 0.45, squish: 0.09, stiffness: 180, damping: 9, durationMs: 650),
    'Crystal': LiquidGlassConfig(
        enabled: true, blur: 26, opacity: 0.3, squish: 0.05, stiffness: 260, damping: 14, durationMs: 500),
  };
}

class LiquidGlassCard extends StatefulWidget {
  const LiquidGlassCard({
    super.key,
    required this.config,
    required this.child,
    this.borderRadius = const BorderRadius.all(Radius.circular(28)),
    this.onTap,
  });

  final LiquidGlassConfig config;
  final Widget child;
  final BorderRadius borderRadius;
  final VoidCallback? onTap;

  @override
  State<LiquidGlassCard> createState() => _LiquidGlassCardState();
}

class _LiquidGlassCardState extends State<LiquidGlassCard>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller;
  double _scale = 1;

  @override
  void initState() {
    super.initState();
    _controller = AnimationController.unbounded(vsync: this)
      ..addListener(() {
        if (mounted) setState(() => _scale = _controller.value);
      });
    _controller.value = 1;
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  void _springTo(double target) {
    final config = widget.config;
    final simulation = SpringSimulation(
      SpringDescription(
        mass: 1,
        stiffness: config.stiffness,
        damping: config.damping,
      ),
      _controller.value,
      target,
      0,
    );
    _controller.animateWith(simulation);
  }

  @override
  Widget build(BuildContext context) {
    final config = widget.config;
    final scheme = Theme.of(context).colorScheme;
    final dark = Theme.of(context).brightness == Brightness.dark;
    final fill = (dark ? Colors.white : Colors.white)
        .withValues(alpha: dark ? config.opacity * 0.35 : config.opacity);
    final specular = LinearGradient(
      begin: Alignment.topLeft,
      end: Alignment.bottomRight,
      colors: [
        Colors.white.withValues(alpha: dark ? 0.55 : 0.9),
        Colors.white.withValues(alpha: 0.08),
        scheme.primary.withValues(alpha: 0.25),
        Colors.white.withValues(alpha: dark ? 0.35 : 0.6),
      ],
      stops: const [0, 0.35, 0.75, 1],
    );

    Widget card = ClipRRect(
      borderRadius: widget.borderRadius,
      child: BackdropFilter(
        filter: ui.ImageFilter.blur(
          sigmaX: config.blur,
          sigmaY: config.blur,
          tileMode: ui.TileMode.clamp,
        ),
        child: DecoratedBox(
          decoration: BoxDecoration(
            color: fill,
            borderRadius: widget.borderRadius,
            border: Border.all(color: Colors.white.withValues(alpha: 0.35)),
            gradient: LinearGradient(
              begin: Alignment.topCenter,
              end: Alignment.bottomCenter,
              colors: [
                Colors.white.withValues(alpha: dark ? 0.14 : 0.35),
                Colors.white.withValues(alpha: 0.02),
              ],
            ),
          ),
          child: CustomPaint(
            foregroundPainter: _SpecularPainter(
              gradient: specular,
              radius: widget.borderRadius.topLeft.x,
            ),
            child: widget.child,
          ),
        ),
      ),
    );

    card = Transform.scale(scale: _scale, child: card);
    return GestureDetector(
      behavior: HitTestBehavior.translucent,
      onTapDown: (_) => _springTo(1 - config.squish),
      onTapUp: (_) {
        _springTo(1);
        widget.onTap?.call();
      },
      onTapCancel: () => _springTo(1),
      child: card,
    );
  }
}

class _SpecularPainter extends CustomPainter {
  _SpecularPainter({required this.gradient, required this.radius});
  final Gradient gradient;
  final double radius;

  @override
  void paint(Canvas canvas, Size size) {
    final rect = Offset.zero & size;
    final paint = Paint()
      ..shader = gradient.createShader(rect)
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.4;
    canvas.drawRRect(
      RRect.fromRectAndRadius(rect.deflate(0.7), Radius.circular(radius)),
      paint,
    );
    // Top highlight streak (refraction feel).
    final highlight = Paint()
      ..shader = LinearGradient(
        colors: [
          Colors.white.withValues(alpha: 0),
          Colors.white.withValues(alpha: 0.5),
          Colors.white.withValues(alpha: 0),
        ],
      ).createShader(Rect.fromLTWH(0, 0, size.width, 18));
    canvas.drawRRect(
      RRect.fromRectAndCorners(
        Rect.fromLTWH(size.width * 0.12, 1, size.width * 0.76, 10),
        topLeft: Radius.circular(radius),
        topRight: Radius.circular(radius),
      ),
      highlight,
    );
  }

  @override
  bool shouldRepaint(_SpecularPainter old) =>
      old.gradient != gradient || old.radius != radius;
}
