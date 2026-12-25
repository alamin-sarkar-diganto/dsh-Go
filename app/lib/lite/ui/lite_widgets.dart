import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../lite_settings.dart';
import 'liquid_glass.dart';

import '../../ui/theme/theme.dart';

/// Lite-local copies of the DSH Go component patterns (settings_widgets.dart,
/// list_page_row.dart, status_chip.dart, segmented_pill.dart, app_sheet.dart
/// SheetGroup), with the same geometry and theme tokens.
///
/// Why not import the originals: they pull feel (sounds/haptics), the l10n
/// catalogs, the settings index, gooey FX and sheet machinery — exactly the
/// removed-feature graph Lite must not ship. The visuals here follow the
/// source measurements: 52/64 rows, 32 icon disc, 16 inset, lg-radius group
/// card with 2dp row gaps, status pill 24 high.

TextStyle? liteRowTitleStyle(BuildContext context) => Theme.of(context).textTheme.bodyLarge?.copyWith(
      fontSize: 15,
      height: 1.4,
      color: Theme.of(context).colorScheme.onSurface,
    );

/// Round tinted icon for a settings row (SettingsIcon pattern): one of the
/// 8 identity container pairs from [DshColors].
class LiteSettingsIcon extends StatelessWidget {
  const LiteSettingsIcon(this.icon, {super.key, this.tint = 0, this.danger = false});

  final IconData icon;
  final int tint;
  final bool danger;

  @override
  Widget build(BuildContext context) {
    final colors = DshColors.of(context);
    final bg = danger ? colors.dangerContainer : colors.identity[tint % colors.identity.length];
    final fg = danger ? colors.onDangerContainer : colors.onIdentity[tint % colors.onIdentity.length];
    return DecoratedBox(
      decoration: ShapeDecoration(color: bg, shape: const CircleBorder()),
      child: SizedBox.square(
        dimension: 32,
        child: Icon(icon, size: 18, color: fg),
      ),
    );
  }
}

/// A group of rows: small faint title above an lg-radius glass card,
/// optional footnote under it (SettingsSection pattern). Groups sit 24
/// apart, flush with the 16 page gutter.
class LiteSettingsSection extends ConsumerWidget {
  const LiteSettingsSection({super.key, this.title, required this.children, this.footer, this.margin});

  final String? title;
  final List<Widget> children;
  final Widget? footer;
  final EdgeInsetsGeometry? margin;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final theme = Theme.of(context);
    final glass = LiquidGlassConfig.fromSettings(ref.watch(liteSettingsProvider));
    return Padding(
      padding: margin ?? const EdgeInsets.fromLTRB(16, 0, 16, 24),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          if (title case final title?)
            Padding(
              padding: const EdgeInsets.fromLTRB(8, 0, 8, 8),
              child: Semantics(
                header: true,
                child: Text(
                  title,
                  style: theme.textTheme.labelLarge?.copyWith(color: theme.colorScheme.onSurfaceVariant, fontWeight: FontWeight.w600),
                ),
              ),
            ),
          if (glass.enabled)
            LiquidGlassCard(
              config: glass,
              child: Material(
                type: MaterialType.transparency,
                clipBehavior: Clip.antiAlias,
                shape: const RoundedSuperellipseBorder(borderRadius: AppShape.radiusLg),
                child: Padding(
                  padding: const EdgeInsets.symmetric(vertical: 4),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      for (final (index, child) in children.indexed) ...[if (index > 0) const SizedBox(height: 2), child],
                    ],
                  ),
                ),
              ),
            )
          else
          GlassSurface(
            tier: GlassTier.card,
            borderRadius: AppShape.radiusLg,
            child: Material(
              type: MaterialType.transparency,
              clipBehavior: Clip.antiAlias,
              shape: const RoundedSuperellipseBorder(borderRadius: AppShape.radiusLg),
              child: Padding(
                padding: const EdgeInsets.symmetric(vertical: 4),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    for (final (index, child) in children.indexed) ...[if (index > 0) const SizedBox(height: 2), child],
                  ],
                ),
              ),
            ),
          ),
          if (footer case final footer?)
            Padding(
              padding: const EdgeInsets.fromLTRB(8, 8, 8, 0),
              child: DefaultTextStyle.merge(
                style: theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.onSurfaceVariant, height: 1.55),
                child: footer,
              ),
            ),
        ],
      ),
    );
  }
}

/// One settings row: icon disc · title (+ subtitle) · value · chevron or
/// trailing (SettingsTile pattern). 52 tall, 64 with a subtitle.
class LiteSettingsTile extends StatelessWidget {
  const LiteSettingsTile({
    super.key,
    this.icon,
    this.leading,
    required this.title,
    this.subtitle,
    this.value,
    this.trailing,
    this.onTap,
    this.onLongPress,
    this.tint = 0,
    this.danger = false,
    this.chevron,
    this.titleMaxLines,
  });

  final IconData? icon;
  final Widget? leading;
  final String title;
  final String? subtitle;
  final Widget? value;
  final Widget? trailing;
  final VoidCallback? onTap;
  final VoidCallback? onLongPress;
  final int tint;
  final bool danger;
  final bool? chevron;
  final int? titleMaxLines;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final colors = DshColors.of(context);
    final showChevron = chevron ?? (onTap != null && trailing == null);
    final endsInGlyph = showChevron || trailing != null;
    return InkWell(
      onTap: onTap,
      onLongPress: onLongPress,
      highlightColor: scheme.onSurface.withValues(alpha: 0.05),
      child: ConstrainedBox(
        constraints: BoxConstraints(minHeight: subtitle == null ? 52 : 64),
        child: Padding(
          padding: EdgeInsets.fromLTRB(16, 6, endsInGlyph ? 12 : 16, 6),
          child: Row(
            children: [
              if (leading != null) ...[
                SizedBox.square(dimension: 32, child: Center(child: leading)),
                const SizedBox(width: 12),
              ] else if (icon != null) ...[
                LiteSettingsIcon(icon!, tint: tint, danger: danger),
                const SizedBox(width: 12),
              ],
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      title,
                      maxLines: titleMaxLines,
                      overflow: titleMaxLines == null ? null : TextOverflow.ellipsis,
                      style: liteRowTitleStyle(context)?.copyWith(color: danger ? colors.danger : scheme.onSurface),
                    ),
                    if (subtitle case final sub?) ...[
                      const SizedBox(height: 1),
                      Text(sub, style: theme.textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant, height: 1.4)),
                    ],
                  ],
                ),
              ),
              if (value case final value?) ...[
                const SizedBox(width: 12),
                DefaultTextStyle.merge(
                  style: theme.textTheme.bodyMedium?.copyWith(color: scheme.onSurfaceVariant),
                  child: value,
                ),
              ],
              if (trailing case final trailing?) ...[
                const SizedBox(width: 8),
                SwitchTheme(
                  data: SwitchTheme.of(context).copyWith(materialTapTargetSize: MaterialTapTargetSize.shrinkWrap),
                  child: trailing,
                ),
              ],
              if (showChevron) ...[
                const SizedBox(width: 4),
                Icon(AppIcons.disclosure, size: 16, color: scheme.onSurfaceVariant),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

/// Row with a switch; the whole row toggles (SettingsSwitchTile pattern).
class LiteSettingsSwitchTile extends StatelessWidget {
  const LiteSettingsSwitchTile({
    super.key,
    this.icon,
    required this.title,
    this.subtitle,
    required this.value,
    required this.onChanged,
    this.tint = 0,
  });

  final IconData? icon;
  final String title;
  final String? subtitle;
  final bool value;
  final ValueChanged<bool>? onChanged;
  final int tint;

  @override
  Widget build(BuildContext context) {
    return MergeSemantics(
      child: LiteSettingsTile(
        icon: icon,
        title: title,
        subtitle: subtitle,
        tint: tint,
        onTap: onChanged == null ? null : () => onChanged!(!value),
        trailing: Switch.adaptive(value: value, onChanged: onChanged),
      ),
    );
  }
}

/// Plain label/value row for read-only facts (InfoRow pattern).
class LiteInfoRow extends StatelessWidget {
  const LiteInfoRow({super.key, required this.label, required this.value, this.mono = false});

  final String label;
  final String value;
  final bool mono;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    return ConstrainedBox(
      constraints: const BoxConstraints(minHeight: 52),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
        child: Align(
          alignment: Alignment.centerLeft,
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.baseline,
            textBaseline: TextBaseline.alphabetic,
            children: [
              Text(label, style: liteRowTitleStyle(context)?.copyWith(color: scheme.onSurface)),
              const SizedBox(width: 16),
              Expanded(
                child: Text(
                  value,
                  textAlign: TextAlign.end,
                  style: mono
                      ? AppType.monoLabel(color: scheme.onSurfaceVariant).copyWith(height: 1.6)
                      : AppType.tabular(theme.textTheme.bodyMedium!.copyWith(color: scheme.onSurfaceVariant)),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// List-page row (ListPageRow pattern): 32 glyph slot with a 20 line icon,
/// title/subtitle, meta or trailing on the right, optional chevron.
class LiteListRow extends StatelessWidget {
  const LiteListRow({
    super.key,
    this.icon,
    this.leading,
    required this.title,
    this.subtitle,
    this.meta,
    this.trailing,
    this.onTap,
    this.onLongPress,
    this.chevron,
    this.danger = false,
    this.selected = false,
  });

  final IconData? icon;
  final Widget? leading;
  final String title;
  final String? subtitle;
  final String? meta;
  final Widget? trailing;
  final VoidCallback? onTap;
  final VoidCallback? onLongPress;
  final bool? chevron;
  final bool danger;
  final bool selected;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final colors = DshColors.of(context);
    final showChevron = chevron ?? (onTap != null && trailing == null);
    final two = subtitle != null && subtitle!.isNotEmpty;
    final glyph =
        leading ??
        (icon == null
            ? null
            : Icon(icon, size: 20, color: danger ? colors.danger : scheme.onSurfaceVariant));
    return InkWell(
      onTap: onTap,
      onLongPress: onLongPress,
      highlightColor: scheme.onSurface.withValues(alpha: 0.05),
      child: ConstrainedBox(
        constraints: BoxConstraints(minHeight: two ? 64 : 52),
        child: Padding(
          padding: EdgeInsets.fromLTRB(16, 10, showChevron || trailing != null ? 12 : 16, 10),
          child: Row(
            children: [
              if (glyph != null) ...[
                SizedBox(width: 32, child: Center(child: glyph)),
                const SizedBox(width: 12),
              ],
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.bodyLarge?.copyWith(
                        fontSize: 15,
                        height: 1.4,
                        fontWeight: selected ? FontWeight.w600 : null,
                        color: danger ? colors.danger : scheme.onSurface,
                      ),
                    ),
                    if (two) ...[
                      const SizedBox(height: 2),
                      Text(
                        subtitle!,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant, height: 1.4),
                      ),
                    ],
                  ],
                ),
              ),
              if (meta case final meta? when meta.isNotEmpty) ...[
                const SizedBox(width: 12),
                Text(
                  meta,
                  style: AppType.tabular(theme.textTheme.bodySmall!.copyWith(color: scheme.onSurfaceVariant)),
                ),
              ],
              if (trailing case final trailing?) ...[const SizedBox(width: 12), trailing],
              if (showChevron) ...[
                const SizedBox(width: 4),
                Icon(AppIcons.disclosure, size: 16, color: scheme.onSurfaceVariant),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

enum LiteStatusTone { ok, busy, warn, error, idle }

/// Status pill: dot + one word (StatusChip pattern), 24 high, stadium.
class LiteStatusChip extends StatelessWidget {
  const LiteStatusChip({super.key, required this.tone, required this.label, this.onTap});

  final LiteStatusTone tone;
  final String label;
  final VoidCallback? onTap;

  static Color dotColor(BuildContext context, LiteStatusTone tone) {
    final colors = DshColors.of(context);
    return switch (tone) {
      LiteStatusTone.ok => colors.success,
      LiteStatusTone.busy => Theme.of(context).colorScheme.primary,
      LiteStatusTone.warn => colors.warning,
      LiteStatusTone.error => colors.danger,
      LiteStatusTone.idle => Theme.of(context).colorScheme.outline,
    };
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = DshColors.of(context);
    final dark = theme.brightness == Brightness.dark;
    final dot = dotColor(context, tone);
    final (bg, fg) = switch (tone) {
      LiteStatusTone.idle => (
        dark
            ? theme.colorScheme.onSurface.withValues(alpha: 0.08)
            : theme.colorScheme.onSurface.withValues(alpha: 0.06),
        colors.textTertiary,
      ),
      LiteStatusTone.ok => (dot.withValues(alpha: dark ? 0.2 : 0.12), dark ? colors.onSuccessContainer : colors.success),
      LiteStatusTone.warn => (
        dot.withValues(alpha: dark ? 0.2 : 0.12),
        dark ? colors.onWarningContainer : colors.warning,
      ),
      LiteStatusTone.error => (
        dot.withValues(alpha: dark ? 0.2 : 0.12),
        dark ? colors.onDangerContainer : colors.danger,
      ),
      LiteStatusTone.busy => (
        dot.withValues(alpha: dark ? 0.2 : 0.1),
        dark ? theme.colorScheme.onPrimaryContainer : theme.colorScheme.primary,
      ),
    };
    Widget chip = AnimatedContainer(
      duration: AppMotion.of(context, AppMotion.standard),
      curve: AppMotion.std,
      constraints: const BoxConstraints(minHeight: 24),
      padding: const EdgeInsets.symmetric(horizontal: 10),
      decoration: ShapeDecoration(color: bg, shape: const StadiumBorder()),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          DecoratedBox(
            decoration: ShapeDecoration(color: dot, shape: const CircleBorder()),
            child: const SizedBox.square(dimension: 6),
          ),
          const SizedBox(width: 6),
          Text(
            label,
            maxLines: 1,
            softWrap: false,
            style: AppType.tabular(theme.textTheme.labelMedium!.copyWith(color: fg, height: 1.2)),
          ),
        ],
      ),
    );
    if (onTap != null) {
      chip = Material(
        type: MaterialType.transparency,
        shape: const StadiumBorder(),
        clipBehavior: Clip.antiAlias,
        child: InkWell(onTap: onTap, child: chip),
      );
    }
    return Semantics(container: true, button: onTap != null, onTap: onTap, label: label, excludeSemantics: true, child: chip);
  }
}

class LitePillSegment<T> {
  const LitePillSegment(this.value, this.label);
  final T value;
  final String label;
}

/// Capsule segmented control (SegmentedPill pattern): stadium track, equal
/// segments, sliding thumb, inset 3, height 36. Tap to pick; no gooey FX.
class LiteSegmentedPill<T> extends StatelessWidget {
  const LiteSegmentedPill({super.key, required this.segments, required this.selected, required this.onChanged});

  final List<LitePillSegment<T>> segments;
  final T selected;
  final ValueChanged<T>? onChanged;

  static const _inset = 3.0;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final dark = theme.brightness == Brightness.dark;
    final enabled = onChanged != null;
    final n = segments.length;
    final index = math.max(0, segments.indexWhere((s) => s.value == selected));
    final track = dark ? scheme.onSurface.withValues(alpha: 0.07) : scheme.onSurface.withValues(alpha: 0.06);
    final thumb = dark ? scheme.onSurface.withValues(alpha: 0.2) : scheme.surfaceContainerLowest;
    final style = theme.textTheme.labelLarge!.copyWith(fontSize: 13.5, height: 1.2, letterSpacing: 0.1);
    final height = math.max(
      36.0,
      MediaQuery.textScalerOf(context).scale(style.fontSize!) * style.height! + 2 * _inset + 14,
    );
    return Opacity(
      opacity: enabled ? 1 : 0.5,
      child: Container(
        height: height,
        decoration: ShapeDecoration(color: track, shape: const StadiumBorder()),
        child: LayoutBuilder(
          builder: (context, constraints) {
            final segment = (constraints.maxWidth - 2 * _inset) / n;
            return Stack(
              children: [
                AnimatedPositioned(
                  duration: AppMotion.of(context, AppMotion.standard),
                  curve: AppMotion.std,
                  left: _inset + index * segment,
                  top: _inset,
                  bottom: _inset,
                  width: segment,
                  child: DecoratedBox(
                    decoration: ShapeDecoration(color: thumb, shape: const StadiumBorder()),
                  ),
                ),
                Row(
                  children: [
                    for (final (i, seg) in segments.indexed)
                      Expanded(
                        child: InkWell(
                          customBorder: const StadiumBorder(),
                          onTap: enabled ? () => onChanged!(seg.value) : null,
                          child: Center(
                            child: Text(
                              seg.label,
                              maxLines: 1,
                              style: style.copyWith(
                                fontWeight: i == index ? FontWeight.w600 : FontWeight.w400,
                                color: i == index ? scheme.onSurface : scheme.onSurfaceVariant,
                              ),
                            ),
                          ),
                        ),
                      ),
                  ],
                ),
              ],
            );
          },
        ),
      ),
    );
  }
}

/// Secondary page frame: backdrop, top capsule bar (back key + title pill),
/// scrolling body. Mirrors the chat header's floating capsule chrome.
class LitePage extends ConsumerWidget {
  const LitePage({super.key, required this.title, required this.child, this.actions = const []});

  final String title;
  final Widget child;
  final List<Widget> actions;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final theme = Theme.of(context);
    final topPad = MediaQuery.paddingOf(context).top;
    final settings = ref.watch(liteSettingsProvider);
    final themeOption = settings.stringExtra('themeOption', fallback: 'default');
    final photoPath = settings.stringExtra('liquidGlassPhoto');
    final photoBlur =
        settings.doubleExtra('liquidGlassPhotoBlur', fallback: 12).clamp(0, 40);
    final photoDim =
        settings.doubleExtra('liquidGlassPhotoDim', fallback: 0.35).clamp(0, 0.85);
    final showPhoto = themeOption == 'photo' &&
        photoPath.isNotEmpty &&
        File(photoPath).existsSync();
    return Scaffold(
      backgroundColor: Colors.transparent,
      // Full screen page: top bar fixed, content niche scroll.
      body: Stack(
        fit: StackFit.expand,
        children: [
          if (showPhoto)
            Positioned.fill(
              child: ImageFiltered(
                imageFilter: ui.ImageFilter.blur(
                    sigmaX: photoBlur.toDouble(), sigmaY: photoBlur.toDouble()),
                child: Image.file(File(photoPath), fit: BoxFit.cover),
              ),
            ),
          if (showPhoto)
            Positioned.fill(
              child: ColoredBox(
                  color: Colors.black.withValues(alpha: photoDim.toDouble())),
            ),
          Positioned.fill(
            child: AppBackdrop(
        child: Column(
          children: [
            SizedBox(height: topPad + 8),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 12),
              child: Row(
                children: [
                  GlassSurface(
                    tier: GlassTier.chrome,
                    circle: true,
                    onTap: () => Navigator.of(context).maybePop(),
                    child: SizedBox.square(
                      dimension: 48,
                      child: Icon(AppIcons.back, size: 20, color: theme.colorScheme.onSurface),
                    ),
                  ),
                  const SizedBox(width: 8),
                  GlassSurface(
                    tier: GlassTier.chrome,
                    stadium: true,
                    padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
                    child: Text(
                      title,
                      style: theme.textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w600),
                    ),
                  ),
                  const Spacer(),
                  ...actions,
                ],
              ),
            ),
            const SizedBox(height: 12),
            Expanded(child: child),
          ],
        ),
            ),
          ),
        ],
      ),
    );
  }
}

/// Mono code well (code_block pattern): md radius, codeWell colors, JetBrains
/// Mono 13/1.55, selectable, optional header line.
class LiteCodeBlock extends StatelessWidget {
  const LiteCodeBlock({super.key, required this.code, this.header, this.maxHeight});

  final String code;
  final String? header;
  final double? maxHeight;

  @override
  Widget build(BuildContext context) {
    final colors = DshColors.of(context);
    Widget body = Padding(
      padding: const EdgeInsets.all(12),
      child: SelectableText(code, style: AppType.mono(color: colors.codeWellFg)),
    );
    if (maxHeight != null) {
      body = ConstrainedBox(
        constraints: BoxConstraints(maxHeight: maxHeight!),
        child: SingleChildScrollView(child: body),
      );
    }
    return DecoratedBox(
      decoration: ShapeDecoration(
        color: colors.codeWellBg,
        shape: AppShape.outlined(colors.codeWellBorder, radius: AppShape.md),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          if (header case final header?)
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 8, 12, 0),
              child: Text(header, style: AppType.monoLabel(color: Theme.of(context).colorScheme.onSurfaceVariant)),
            ),
          body,
        ],
      ),
    );
  }
}
