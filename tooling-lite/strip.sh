#!/usr/bin/env bash
# Lite Agent strip: remove everything that is not the lite app.
# Idempotent; run by CI on the lite-agent branch, commits the result back.
set -euo pipefail
cd "$(git rev-parse --show-toplevel)"

# Whole subsystems that Lite Agent does not ship.
rm -rf runtime market sdk services site infra examples docs tooling \
  packages app/ios app/macos app/windows app/linux app/ohos app/web \
  app/integration_test app/tool app/l10n.yaml app/shaders/fx/voice_ring_refract.frag \
  app/shaders/fx/metal_liquid.frag app/shaders/fx/distortion_wave_lens.frag \
  app/shaders/fx/distortion_wave_band.frag app/shaders/fx/img_fx_field.frag \
  app/shaders/fx/img_fx_mosaic.frag

# Tests: keep only Lite Agent tests.
find app/test -mindepth 1 -maxdepth 1 ! -name 'lite_*_test.dart' ! -name 'flutter_test_config.dart' -exec rm -rf {} +

# Feature UI + state that Lite Agent does not ship (UI lock: kept screens stay).
# Keep only ui/theme, ui/common and the settings tile pattern; every other
# screen is replaced by app/lib/lite/ui (same components, new backend).
find app/lib/ui -mindepth 1 -maxdepth 1 ! -name theme ! -name common -exec rm -rf {} +
find app/lib/ui/common -mindepth 1 -maxdepth 1 ! -name empty_view.dart -exec rm -rf {} +
# Theme files Lite actually reaches (barrel-trimmed); the rest pull removed code.
for f in app/lib/ui/theme/*.dart; do
  case "$(basename "$f")" in
    accent.dart|app_icons.dart|app_theme.dart|backdrop.dart|backdrop_frame.dart|\
    dsh_glyphs.dart|glass.dart|highlight_theme.dart|ink_glow.dart|motion.dart|\
    oklch.dart|page_transitions.dart|palette.dart|semantic_colors.dart|shapes.dart|\
    sheet_recede.dart|squircle.dart|surfaces.dart|theme.dart|theme_style.dart|\
    typography.dart) ;;
    *) rm -f "$f" ;;
  esac
done
for f in app/lib/themes/*.dart; do
  case "$(basename "$f")" in
    accent.dart|oklch.dart|palette.dart|semantic_colors.dart|surfaces.dart|\
    theme_pack.dart|theme_contrast_guard.dart) ;;
    *) rm -f "$f" ;;
  esac
done
rm -rf app/lib/l10n app/lib/feel
for d in tavern companion pets forum phone plugins remote runtime desktop \
         wallpaper whale_island share_hosted links launch dev diagnostics \
         media notify performance root state usage ui_config clipboard \
         share_code workshop speech voice update secrets; do
  rm -rf "app/lib/$d"
done
rm -f app/lib/app.dart

# Brand assets (ASSETS.md: name/logo/mascot are not AGPL) + heavy assets.
rm -rf app/assets/brand app/assets/pets app/assets/whale app/assets/tavern \
  app/assets/star app/assets/islands app/assets/companion app/assets/whale_island \
  app/assets/sounds app/assets/skills app/assets/community app/assets/connectors \
  app/assets/agents app/assets/engine app/assets/web app/assets/tiles \
  app/assets/fonts/WhaleIslandSerif-Regular.ttf \
  app/assets/fonts/WhaleIslandSerif-SemiBold.ttf \
  app/assets/fonts/WhaleIslandItalic.ttf

# Native code: only Lite Agent's MainActivity remains.
find app/android/app/src -mindepth 1 -maxdepth 1 ! -name main -exec rm -rf {} +
rm -rf app/android/app/src/main/assets app/android/app/src/main/kotlin/io \
  app/android/app/src/main/res/layout app/android/app/src/main/res/xml-v33 \
  app/android/app/src/main/res/values-es app/android/app/src/main/res/values-ja \
  app/android/app/src/main/res/values-ko app/android/app/src/main/res/values-ru \
  app/android/app/src/main/res/values-zh
# Legacy launcher PNGs are the DSH mark; adaptive icon (API 26+) is ours.
rm -rf app/android/app/src/main/res/mipmap-hdpi app/android/app/src/main/res/mipmap-mdpi \
  app/android/app/src/main/res/mipmap-xhdpi app/android/app/src/main/res/mipmap-xxhdpi \
  app/android/app/src/main/res/mipmap-xxxhdpi
for f in app/android/app/src/main/res/mipmap-anydpi-v26/*.xml; do
  case "$f" in *ic_launcher.xml|*ic_launcher_round.xml) ;; *) rm -f "$f";; esac
done
# String resources for removed features; keep styles/colors/entry.
find app/android/app/src/main/res/values app/android/app/src/main/res/values-night \
     app/android/app/src/main/res/values-v31 app/android/app/src/main/res/values-night-v31 \
     -type f ! -name 'styles.xml' ! -name 'colors.xml' ! -name 'entry_colors.xml' \
     ! -name 'entry_strings.xml' ! -name 'ids.xml' -delete 2>/dev/null || true
find app/android/app/src/main/res/drawable app/android/app/src/main/res/drawable-nodpi \
     app/android/app/src/main/res/drawable-v21 -type f \
     ! -name 'ic_launcher_background.xml' ! -name 'ic_launcher_foreground.xml' \
     ! -name 'launch_background.xml' -delete 2>/dev/null || true
find app/android/app/src/main/res/xml -type f ! -name 'file_paths.xml' \
  ! -name 'lite_accessibility_config.xml' -delete 2>/dev/null || true

# Other CI workflows target the full app; Lite branch keeps only its own.
find .github/workflows -type f ! -name 'lite-agent-build.yml' -delete
rm -rf .github/scripts .github/ISSUE_TEMPLATE .github/PULL_REQUEST_TEMPLATE.md \
  .github/APPROVED_CONTRIBUTORS .agents

echo "strip done"

# Lite Agent logo: icons ship as base64 text (binary push route unavailable);
# decode into mipmap densities so launcher/adaptive/splash use the final logo.
for f in tooling-lite/logo/*.b64; do
  [ -e "$f" ] || continue
  base=$(basename "$f" .b64)
  density=${base%%-*}
  name=${base#*-}
  mkdir -p "app/android/app/src/main/res/mipmap-$density"
  base64 -d "$f" > "app/android/app/src/main/res/mipmap-$density/$name"
done
