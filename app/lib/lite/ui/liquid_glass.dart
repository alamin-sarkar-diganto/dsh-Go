import 'dart:ui' as ui;

import 'package:flutter/rendering.dart';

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
  final _cardKey = GlobalKey();
  Rect? _rectPx;
  ScrollPosition? _scrollPos;

  static ui.FragmentProgram? _program;
  static bool _programRequested = false;

  static void _ensureProgram(void Function() onReady) {
    if (_program != null || !ui.ImageFilter.isShaderFilterSupported) return;
    if (_programRequested) return;
    _programRequested = true;
    ui.FragmentProgram.fromAsset('shaders/fx/liquid_glass.frag').then(
      (p) {
        _program = p;
        onReady();
      },
      onError: (Object _) {},
    );
  }

  void _measure() {
    final ctx = _cardKey.currentContext;
    if (ctx == null) return;
    final box = ctx.findRenderObject() as RenderBox?;
    if (box == null || !box.hasSize) return;
    final dpr = MediaQuery.devicePixelRatioOf(context);
    final offset = box.localToGlobal(Offset.zero);
    final rect = Rect.fromLTWH(offset.dx * dpr, offset.dy * dpr,
        box.size.width * dpr, box.size.height * dpr);
    if (rect != _rectPx && mounted) setState(() => _rectPx = rect);
  }

  @override
  void initState() {
    super.initState();
    _controller = AnimationController.unbounded(vsync: this)
      ..addListener(() {
        if (mounted) setState(() => _scale = _controller.value);
      });
    _controller.value = 1;
    _ensureProgram(() {
      if (mounted) setState(() {});
    });
    WidgetsBinding.instance.addPostFrameCallback((_) => _measure());
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final pos = Scrollable.maybeOf(context)?.position;
    if (pos != _scrollPos) {
      _scrollPos?.removeListener(_measure);
      _scrollPos = pos;
      _scrollPos?.addListener(_measure);
    }
    WidgetsBinding.instance.addPostFrameCallback((_) => _measure());
  }

  @override
  void dispose() {
    _scrollPos?.removeListener(_measure);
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
    // Audit (v1.6.1 user verdict "ekbare baje"): flat white fill +
    // uniform border read as translucent plastic, not liquid glass.
    // Fix: tinted surface fill, backdrop vibrancy (saturation boost)
    // composed with blur, chromatic edge refraction strokes, inner
    // glow/shadow, diagonal specular sweep, press morph (scaleX/Y).
    // Fill khub halka: beshi opacity dile flat gray card hoye jay,
    // refraction dekha jay na (user screenshot). Glass mane
    // pichoner rong bend hoye dekhabe.
    final fill = scheme.primary
        .withValues(alpha: (dark ? 0.05 : 0.03) + config.opacity * 0.08);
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

    final dpr = MediaQuery.devicePixelRatioOf(context);
    final program = _program;
    final rect = _rectPx;
    ui.ImageFilter? shaderFilter;
    if (program != null && rect != null) {
      // BackdropFilter shader coord card-local (0,0 theke shuru),
      // global rect dile SDF bhul jaygay pore refraction hoy na.
      final shader = program.fragmentShader()
        ..setFloat(2, 0)
        ..setFloat(3, 0)
        ..setFloat(4, rect.width)
        ..setFloat(5, rect.height)
        ..setFloat(6, widget.borderRadius.topLeft.x * dpr)
        ..setFloat(7, config.blur * 0.9 * dpr)
        ..setFloat(8, 22.0 * dpr);
      shaderFilter = ui.ImageFilter.shader(shader);
    }
    Widget card = ClipRRect(
      key: _cardKey,
      borderRadius: widget.borderRadius,
      child: BackdropFilter(
        filter: shaderFilter ??
            ui.ImageFilter.compose(
          outer: ui.ImageFilter.blur(
            sigmaX: config.blur,
            sigmaY: config.blur,
            tileMode: ui.TileMode.clamp,
          ),
          inner: const ColorFilter.matrix(<double>[
            1.35, -0.18, -0.18, 0, 0, //
            -0.18, 1.35, -0.18, 0, 0, //
            -0.18, -0.18, 1.35, 0, 0, //
            0, 0, 0, 1, 0,
          ]),
        ),
        child: DecoratedBox(
          decoration: BoxDecoration(
            color: fill,
            borderRadius: widget.borderRadius,
            gradient: LinearGradient(
              begin: Alignment.topLeft,
              end: Alignment.bottomRight,
              colors: [
                Colors.white.withValues(alpha: dark ? 0.10 : 0.20),
                fill,
                Colors.white.withValues(alpha: 0),
              ],
              stops: const [0, 0.45, 1],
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

    // Liquid morph: squish vertically, bulge horizontally.
    card = Transform(
      alignment: Alignment.center,
      transform: Matrix4.diagonal3Values(
          2 - _scale > 1 ? 1 + (1 - _scale) * 0.6 : _scale,
          _scale,
          1),
      child: DecoratedBox(
        decoration: BoxDecoration(
          borderRadius: widget.borderRadius,
          boxShadow: [
            BoxShadow(
              color: Colors.black.withValues(alpha: dark ? 0.45 : 0.16),
              blurRadius: 24,
              offset: const Offset(0, 10),
            ),
            BoxShadow(
              color: scheme.primary.withValues(alpha: 0.10),
              blurRadius: 32,
              offset: const Offset(0, 4),
            ),
          ],
        ),
        child: card,
      ),
    );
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
    // Dag/line na: age top highlight streak + chromatic rim stroke
    // card er upore shokto dag banaito (user point kore bolse).
    // Ekhon sudhu norom diagonal alo, edge shader er rim thekei ashe.
    final rect = Offset.zero & size;
    final sweep = Paint()
      ..shader = LinearGradient(
        begin: Alignment.topLeft,
        end: Alignment.bottomRight,
        colors: [
          Colors.white.withValues(alpha: 0.13),
          Colors.white.withValues(alpha: 0),
          Colors.white.withValues(alpha: 0.05),
          Colors.white.withValues(alpha: 0),
        ],
        stops: const [0, 0.42, 0.72, 1],
      ).createShader(rect);
    canvas.drawRRect(
      RRect.fromRectAndRadius(rect, Radius.circular(radius)),
      sweep,
    );
  }

  @override
  bool shouldRepaint(_SpecularPainter old) =>
      old.gradient != gradient || old.radius != radius;
}
