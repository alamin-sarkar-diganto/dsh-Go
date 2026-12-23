import 'dart:ui';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'lite/ui/appearance.dart';
import 'lite/ui/shell.dart';
import 'ui/theme/theme.dart';

/// Lite Agent entry: Gemini direct-API coding agent, GitHub Actions builds,
/// DSH Go UI. No runtime, no DeepSeek/Codex/Antigravity.
void main() {
  WidgetsFlutterBinding.ensureInitialized();
  // Edge-to-edge with transparent system bars, as the original app.
  SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
  SystemChrome.setSystemUIOverlayStyle(
    dshSystemOverlay(PlatformDispatcher.instance.platformBrightness),
  );
  runApp(const ProviderScope(child: LiteAgentApp()));
}

class LiteAgentApp extends ConsumerWidget {
  const LiteAgentApp({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final appearance = ref.watch(liteAppearanceProvider);
    return MaterialApp(
      title: 'Lite Agent',
      debugShowCheckedModeBanner: false,
      locale: const Locale('en'),
      supportedLocales: const [Locale('en')],
      localizationsDelegates: const [
        GlobalMaterialLocalizations.delegate,
        GlobalWidgetsLocalizations.delegate,
        GlobalCupertinoLocalizations.delegate,
      ],
      theme: buildLightTheme(accent: appearance.accent, locale: const Locale('en')),
      darkTheme: buildDarkTheme(accent: appearance.accent, locale: const Locale('en')),
      themeMode: appearance.themeMode,
      home: const LiteShell(),
    );
  }
}
