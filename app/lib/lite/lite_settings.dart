import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Lite Agent settings.
///
/// Secrets (Gemini API key, GitHub PAT) live in [FlutterSecureStorage]
/// (Android Keystore backed). Everything else lives in [SharedPreferences].
/// No key/token is ever hardcoded or logged.
class LiteSettings {
  const LiteSettings({
    this.loaded = false,
    this.geminiApiKey = '',
    this.githubToken = '',
    this.modelId = defaultModelId,
    this.githubOwner = '',
    this.selectedRepo = '',
    this.fullAuto = false,
  });

  /// Default Gemini model (see API_SPEC.md §1.2). User-editable in Settings
  /// so a future model deprecation is a settings change, not an app update.
  static const String defaultModelId = 'gemini-3.8-flash';

  /// False until [LiteSettingsStore.load] has completed once.
  final bool loaded;

  /// User's own Google AI Studio API key. Empty = not set.
  final String geminiApiKey;

  /// User's own GitHub PAT (classic `repo` + `workflow` scopes recommended).
  /// Empty = not set.
  final String githubToken;

  /// Gemini model id, e.g. `gemini-3.8-flash`.
  final String modelId;

  /// GitHub login that owns the project repos (filled after "test token").
  final String githubOwner;

  /// Currently selected project repo, full name `owner/repo`. Empty = none.
  final String selectedRepo;

  /// Approval mode: true = full auto (push/build without asking),
  /// false = ask the user before github_push / build_apk.
  final bool fullAuto;

  bool get hasGeminiKey => geminiApiKey.trim().isNotEmpty;
  bool get hasGithubToken => githubToken.trim().isNotEmpty;

  /// True when the agent can actually run end to end.
  bool get isConfigured => hasGeminiKey && hasGithubToken;

  LiteSettings copyWith({
    bool? loaded,
    String? geminiApiKey,
    String? githubToken,
    String? modelId,
    String? githubOwner,
    String? selectedRepo,
    bool? fullAuto,
  }) {
    return LiteSettings(
      loaded: loaded ?? this.loaded,
      geminiApiKey: geminiApiKey ?? this.geminiApiKey,
      githubToken: githubToken ?? this.githubToken,
      modelId: modelId ?? this.modelId,
      githubOwner: githubOwner ?? this.githubOwner,
      selectedRepo: selectedRepo ?? this.selectedRepo,
      fullAuto: fullAuto ?? this.fullAuto,
    );
  }
}

/// Persistence for [LiteSettings]. Safe to construct anywhere; all state is
/// in platform storage.
class LiteSettingsStore {
  LiteSettingsStore({FlutterSecureStorage? secureStorage})
      : _secure = secureStorage ?? const FlutterSecureStorage();

  final FlutterSecureStorage _secure;

  static const String _kGeminiKey = 'lite.gemini_api_key';
  static const String _kGithubToken = 'lite.github_token';
  static const String _kModelId = 'lite.model_id';
  static const String _kGithubOwner = 'lite.github_owner';
  static const String _kSelectedRepo = 'lite.selected_repo';
  static const String _kFullAuto = 'lite.full_auto';

  Future<LiteSettings> load() async {
    final prefs = await SharedPreferences.getInstance();
    final geminiKey = await _secure.read(key: _kGeminiKey) ?? '';
    final githubToken = await _secure.read(key: _kGithubToken) ?? '';
    final modelId = (prefs.getString(_kModelId) ?? '').trim();
    return LiteSettings(
      loaded: true,
      geminiApiKey: geminiKey,
      githubToken: githubToken,
      modelId: modelId.isEmpty ? LiteSettings.defaultModelId : modelId,
      githubOwner: prefs.getString(_kGithubOwner) ?? '',
      selectedRepo: prefs.getString(_kSelectedRepo) ?? '',
      fullAuto: prefs.getBool(_kFullAuto) ?? false,
    );
  }

  Future<void> setGeminiApiKey(String value) async {
    final v = value.trim();
    if (v.isEmpty) {
      await _secure.delete(key: _kGeminiKey);
    } else {
      await _secure.write(key: _kGeminiKey, value: v);
    }
  }

  Future<void> setGithubToken(String value) async {
    final v = value.trim();
    if (v.isEmpty) {
      await _secure.delete(key: _kGithubToken);
    } else {
      await _secure.write(key: _kGithubToken, value: v);
    }
  }

  Future<void> setModelId(String value) async {
    final prefs = await SharedPreferences.getInstance();
    final v = value.trim();
    if (v.isEmpty) {
      await prefs.remove(_kModelId);
    } else {
      await prefs.setString(_kModelId, v);
    }
  }

  Future<void> setGithubOwner(String value) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_kGithubOwner, value.trim());
  }

  Future<void> setSelectedRepo(String fullName) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_kSelectedRepo, fullName.trim());
  }

  Future<void> setFullAuto(bool value) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_kFullAuto, value);
  }
}

/// Riverpod controller the UI watches. State starts as
/// `LiteSettings(loaded: false)` and is replaced once storage is read.
class LiteSettingsController extends Notifier<LiteSettings> {
  LiteSettingsStore get _store => ref.read(liteSettingsStoreProvider);

  @override
  LiteSettings build() {
    // Kick off the async load; state updates when it lands.
    Future.microtask(_load);
    return const LiteSettings();
  }

  Future<void> _load() async {
    state = await _store.load();
  }

  /// Re-read everything from storage (e.g. after returning to Settings).
  Future<void> reload() => _load();

  Future<void> setGeminiApiKey(String value) async {
    await _store.setGeminiApiKey(value);
    state = state.copyWith(geminiApiKey: value.trim());
  }

  Future<void> setGithubToken(String value) async {
    await _store.setGithubToken(value);
    state = state.copyWith(githubToken: value.trim());
  }

  Future<void> setModelId(String value) async {
    await _store.setModelId(value);
    final v = value.trim();
    state = state.copyWith(
      modelId: v.isEmpty ? LiteSettings.defaultModelId : v,
    );
  }

  Future<void> setGithubOwner(String value) async {
    await _store.setGithubOwner(value);
    state = state.copyWith(githubOwner: value.trim());
  }

  Future<void> setSelectedRepo(String fullName) async {
    await _store.setSelectedRepo(fullName);
    state = state.copyWith(selectedRepo: fullName.trim());
  }

  Future<void> setFullAuto(bool value) async {
    await _store.setFullAuto(value);
    state = state.copyWith(fullAuto: value);
  }
}

final liteSettingsStoreProvider = Provider<LiteSettingsStore>(
  (ref) => LiteSettingsStore(),
);

final liteSettingsProvider =
    NotifierProvider<LiteSettingsController, LiteSettings>(
  LiteSettingsController.new,
);
