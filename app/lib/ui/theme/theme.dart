/// Lite Agent theme barrel: only the design system Lite ships.
///
/// Trimmed from the DSH Go barrel so importing the theme never pulls
/// companion / remote / phone / wallpaper code. The kept files form a
/// closed graph inside `ui/theme/` + `themes/` (app_theme still uses the
/// theme-internal page_transitions / ink_glow, theme_style the
/// theme-internal highlight_theme; neither is re-exported).
library;

export 'accent.dart';
export 'app_icons.dart';
export 'app_theme.dart';
export 'backdrop.dart';
export 'glass.dart';
export 'motion.dart';
export 'palette.dart';
export 'semantic_colors.dart';
export 'shapes.dart';
export 'squircle.dart';
export 'surfaces.dart';
export 'theme_style.dart';
export 'typography.dart';
