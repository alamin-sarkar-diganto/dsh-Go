import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../ui/theme/theme.dart';

/// Lite Agent appearance: theme mode + accent preset, persisted locally.
/// The backend settings store owns keys/tokens; appearance is UI-only, so
/// it lives here instead of in lite_settings.dart.
class LiteAppearance {
  const LiteAppearance({this.themeMode = ThemeMode.system, this.accent = AppAccent.mist});

  final ThemeMode themeMode;
  final AppAccent accent;

  LiteAppearance copyWith({ThemeMode? themeMode, AppAccent? accent}) =>
      LiteAppearance(themeMode: themeMode ?? this.themeMode, accent: accent ?? this.accent);
}

class LiteAppearanceController extends Notifier<LiteAppearance> {
  static const _kThemeMode = 'lite.theme_mode';
  static const _kAccentId = 'lite.accent_id';

  @override
  LiteAppearance build() {
    Future.microtask(_load);
    return const LiteAppearance();
  }

  Future<void> _load() async {
    final prefs = await SharedPreferences.getInstance();
    state = LiteAppearance(
      themeMode: switch (prefs.getString(_kThemeMode)) {
        'light' => ThemeMode.light,
        'dark' => ThemeMode.dark,
        _ => ThemeMode.system,
      },
      accent: AppAccent.preset(prefs.getString(_kAccentId)),
    );
  }

  Future<void> setThemeMode(ThemeMode mode) async {
    state = state.copyWith(themeMode: mode);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_kThemeMode, mode.name);
  }

  Future<void> setAccent(AppAccent accent) async {
    state = state.copyWith(accent: accent);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_kAccentId, accent.id);
  }
}

final liteAppearanceProvider = NotifierProvider<LiteAppearanceController, LiteAppearance>(
  LiteAppearanceController.new,
);
