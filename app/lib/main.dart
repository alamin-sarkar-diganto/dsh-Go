import 'dart:convert';
import 'dart:ui';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'lite/capabilities.dart';
import 'lite/ui/appearance.dart';
import 'lite/ui/shell.dart';
import 'ui/theme/theme.dart';

/// Lite Agent entry: Gemini direct-API coding agent, GitHub Actions builds,
/// DSH Go UI. No runtime, no DeepSeek/Codex/Antigravity.
void main() {
  WidgetsFlutterBinding.ensureInitialized();
  // In-app crash handler: show the error instead of a blank/grey screen
  // so a phone screenshot carries the actual failure.
  ErrorWidget.builder = (details) => Material(
        child: SafeArea(
          child: SingleChildScrollView(
            padding: const EdgeInsets.all(16),
            child: SelectableText(
              'Lite Agent error\n\n${details.exceptionAsString()}\n\n'
              '${details.stack ?? ''}',
            ),
          ),
        ),
      );
  FlutterError.onError = FlutterError.presentError;
  // Edge-to-edge with transparent system bars, as the original app.
  SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
  SystemChrome.setSystemUIOverlayStyle(
    dshSystemOverlay(PlatformDispatcher.instance.platformBrightness),
  );
  runApp(const ProviderScope(child: LiteAgentApp()));
  _applyRefreshRate();
}

/// Best effort: re-apply the saved refresh-rate choice on start.
/// Chat size is per-chat UI state, not a global text scale.
Future<void> _applyRefreshRate() async {
  try {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString('lite.extras_v12');
    if (raw == null || raw.isEmpty) return;
    final decoded = jsonDecode(raw);
    if (decoded is! Map) return;
    final hz = double.tryParse('${decoded['refreshRate'] ?? ''}');
    if (hz != null && hz > 0) await NativeLite.setRefreshRate(hz);
  } catch (_) {
    // Display may not support it; Settings shows the honest result.
  }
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
