import '../lite_settings.dart';

/// UI language: Bangladeshi Bangla (Banglish) by default for now;
/// production-ready English when the user switches. Stored in the
/// settings extras map as `uiLang` ('bn' default, 'en').
class LiteLang {
  const LiteLang(this.code);
  final String code;
  bool get isBn => code != 'en';

  /// Pick the label for the active language.
  String t(String bn, String en) => isBn ? bn : en;

  static LiteLang of(LiteSettings settings) =>
      LiteLang(settings.stringExtra('uiLang', fallback: 'bn'));
}
