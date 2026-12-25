import 'dart:convert';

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
    this.fetchedModelIds = const [],
    this.playgroundTreeUri = '',
    this.playgroundName = '',
    this.thinkingLevel = defaultThinkingLevel,
    this.extras = const {},
    this.providerKeys = const {},
  });

  /// Default Gemini model (see API_SPEC.md §1.2). User-editable in Settings
  /// so a future model deprecation is a settings change, not an app update.
  static const String defaultModelId = 'gemini-3.8-flash';

  /// Pi-style thinking levels, weakest to strongest.
  static const List<String> thinkingLevels = [
    'off',
    'minimal',
    'low',
    'medium',
    'high',
    'xhigh',
    'max',
  ];

  static const String defaultThinkingLevel = 'medium';

  /// Normalizes a stored/user value to a valid thinking level.
  static String normalizeThinkingLevel(String? value) {
    final v = (value ?? '').trim().toLowerCase();
    return thinkingLevels.contains(v) ? v : defaultThinkingLevel;
  }

  /// Shown in the model picker until the user fetches the live list from
  /// the Gemini API with their own key.
  static const List<String> fallbackModelIds = [
    'gemini-2.5-flash',
    'gemini-2.5-pro',
    'gemini-2.5-flash-lite',
    'gemini-2.0-flash',
  ];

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

  /// Model ids fetched from the Gemini API with the user's key.
  /// Empty = never fetched; the picker falls back to [fallbackModelIds].
  final List<String> fetchedModelIds;

  /// SAF tree URI of the Playground folder on device storage.
  /// Empty = no folder picked.
  final String playgroundTreeUri;

  /// Display name of the Playground folder, for UI / system prompt.
  final String playgroundName;

  /// Thinking level: one of [thinkingLevels]. Mapped to Gemini
  /// thinkingConfig in gemini_client.dart.
  final String thinkingLevel;

  /// v1.2 feature settings (Capability, Appearance, effects, phone
  /// control, prompts...). String map persisted as JSON; use
  /// [boolExtra]/[stringExtra] with defaults at call sites.
  final Map<String, String> extras;

  /// OpenAI-compatible provider API keys by provider id
  /// (groq/nvidia/openrouter/deepseek/custom). Secure storage only.
  final Map<String, String> providerKeys;

  String get activeProvider => stringExtra('activeProvider', fallback: 'gemini');
  String get engine => stringExtra('engine', fallback: 'direct');
  String providerModel(String id, String fallback) =>
      stringExtra('providerModel:$id', fallback: fallback);
  String providerBaseUrl(String id, String fallback) =>
      stringExtra('providerBaseUrl:$id', fallback: fallback);
  String providerKey(String id) => id == 'gguf'
      ? ''
      : id == 'gemini'
          ? geminiApiKey
          : (providerKeys[id] ?? '');

  /// GGUF/native selected: chat runs on-phone, no API key ever.
  bool get ggufSelected => activeProvider == 'gguf';
  String get ggufModelName => stringExtra('ggufModel').trim();

  /// OpenCode choices (`provider/model:role,...`) all local GGUF.
  bool get opencodeAllGguf {
    if (engine != 'opencode') return false;
    final parts = stringExtra('opencodeModels')
        .split(',')
        .map((e) => e.trim())
        .where((e) => e.isNotEmpty)
        .toList();
    return parts.isNotEmpty &&
        parts.every((e) => e.startsWith('gguf/'));
  }

  bool get usesLocalGguf => ggufSelected || opencodeAllGguf;

  /// '' = send allowed. 'gguf-no-model' / 'no-api-key' otherwise.
  /// GGUF selected + no key must pass: native engine, no gate.
  String get sendBlockReason {
    if (usesLocalGguf) {
      final hasChoiceModel = stringExtra('opencodeModels')
          .split(',')
          .any((e) => e.trim().startsWith('gguf/') &&
              e.trim().length > 'gguf/'.length);
      return (ggufModelName.isNotEmpty || hasChoiceModel)
          ? ''
          : 'gguf-no-model';
    }
    return providerKey(activeProvider).trim().isEmpty ? 'no-api-key' : '';
  }

  bool boolExtra(String key, {bool fallback = false}) {
    final v = extras[key];
    if (v == null) return fallback;
    return v == 'true' || v == '1';
  }

  String stringExtra(String key, {String fallback = ''}) =>
      extras[key] ?? fallback;

  double doubleExtra(String key, {double fallback = 0}) =>
      double.tryParse(extras[key] ?? '') ?? fallback;

  bool get hasGeminiKey => geminiApiKey.trim().isNotEmpty;
  bool get hasGithubToken => githubToken.trim().isNotEmpty;
  bool get hasPlayground => playgroundTreeUri.trim().isNotEmpty;

  /// Models the picker offers: the fetched list when there is one, else
  /// [fallbackModelIds]. The selected [modelId] is always present (first)
  /// so the picker can show the current choice even if it is not listed.
  List<String> get availableModelIds {
    final base = fetchedModelIds.isEmpty ? fallbackModelIds : fetchedModelIds;
    if (base.contains(modelId)) return List.unmodifiable(base);
    return List.unmodifiable([modelId, ...base]);
  }

  /// True when the agent can actually run end to end.
  bool get isConfigured => sendBlockReason.isEmpty;

  LiteSettings copyWith({
    bool? loaded,
    String? geminiApiKey,
    String? githubToken,
    String? modelId,
    String? githubOwner,
    String? selectedRepo,
    bool? fullAuto,
    List<String>? fetchedModelIds,
    String? playgroundTreeUri,
    String? playgroundName,
    String? thinkingLevel,
    Map<String, String>? extras,
    Map<String, String>? providerKeys,
  }) {
    return LiteSettings(
      loaded: loaded ?? this.loaded,
      geminiApiKey: geminiApiKey ?? this.geminiApiKey,
      githubToken: githubToken ?? this.githubToken,
      modelId: modelId ?? this.modelId,
      githubOwner: githubOwner ?? this.githubOwner,
      selectedRepo: selectedRepo ?? this.selectedRepo,
      fullAuto: fullAuto ?? this.fullAuto,
      fetchedModelIds: fetchedModelIds ?? this.fetchedModelIds,
      playgroundTreeUri: playgroundTreeUri ?? this.playgroundTreeUri,
      playgroundName: playgroundName ?? this.playgroundName,
      thinkingLevel: thinkingLevel ?? this.thinkingLevel,
      extras: extras ?? this.extras,
      providerKeys: providerKeys ?? this.providerKeys,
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
  static const String _kFetchedModelIds = 'lite.fetched_model_ids';
  static const String _kPlaygroundTreeUri = 'lite.playground_tree_uri';
  static const String _kPlaygroundName = 'lite.playground_name';
  static const String _kThinkingLevel = 'lite.thinking_level';
  static const String _kExtras = 'lite.extras_v12';
  static const String _kProviderKeys = 'lite.provider_keys';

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
      fetchedModelIds: prefs.getStringList(_kFetchedModelIds) ?? const [],
      playgroundTreeUri: prefs.getString(_kPlaygroundTreeUri) ?? '',
      playgroundName: prefs.getString(_kPlaygroundName) ?? '',
      thinkingLevel:
          LiteSettings.normalizeThinkingLevel(prefs.getString(_kThinkingLevel)),
      extras: _decodeExtras(prefs.getString(_kExtras)),
      providerKeys: _decodeExtras(await _secure.read(key: _kProviderKeys)),
    );
  }

  static Map<String, String> _decodeExtras(String? raw) {
    if (raw == null || raw.isEmpty) return const {};
    try {
      final decoded = jsonDecode(raw);
      if (decoded is Map) {
        return decoded.map((k, v) => MapEntry('$k', '$v'));
      }
    } catch (_) {}
    return const {};
  }

  Future<void> setProviderKeys(Map<String, String> keys) async {
    final clean = {
      for (final e in keys.entries)
        if (e.value.trim().isNotEmpty) e.key: e.value.trim(),
    };
    if (clean.isEmpty) {
      await _secure.delete(key: _kProviderKeys);
    } else {
      await _secure.write(key: _kProviderKeys, value: jsonEncode(clean));
    }
  }

  Future<void> setExtras(Map<String, String> extras) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_kExtras, jsonEncode(extras));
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

  Future<void> setFetchedModelIds(List<String> ids) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setStringList(_kFetchedModelIds, ids);
  }

  Future<void> setPlayground({
    required String uri,
    required String name,
  }) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_kPlaygroundTreeUri, uri.trim());
    await prefs.setString(_kPlaygroundName, name.trim());
  }

  Future<void> clearPlayground() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove(_kPlaygroundTreeUri);
    await prefs.remove(_kPlaygroundName);
  }

  Future<void> setThinkingLevel(String value) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
      _kThinkingLevel,
      LiteSettings.normalizeThinkingLevel(value),
    );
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

  Future<void> setFetchedModelIds(List<String> ids) async {
    await _store.setFetchedModelIds(ids);
    state = state.copyWith(fetchedModelIds: List.unmodifiable(ids));
  }

  Future<void> setPlayground({
    required String uri,
    required String name,
  }) async {
    await _store.setPlayground(uri: uri, name: name);
    state = state.copyWith(
      playgroundTreeUri: uri.trim(),
      playgroundName: name.trim(),
    );
  }

  Future<void> clearPlayground() async {
    await _store.clearPlayground();
    state = state.copyWith(playgroundTreeUri: '', playgroundName: '');
  }

  Future<void> setThinkingLevel(String value) async {
    await _store.setThinkingLevel(value);
    state = state.copyWith(
      thinkingLevel: LiteSettings.normalizeThinkingLevel(value),
    );
  }

  Future<void> setExtra(String key, String value) async {
    // State first: back-to-back setExtra calls (ggufModel +
    // activeProvider) compose instead of overwriting each other.
    final next = {...state.extras, key: value};
    state = state.copyWith(extras: Map.unmodifiable(next));
    await _store.setExtras(next);
  }

  Future<void> setBoolExtra(String key, bool value) =>
      setExtra(key, value ? 'true' : 'false');

  Future<void> setProviderKey(String providerId, String value) async {
    final next = {...state.providerKeys, providerId: value.trim()};
    state = state.copyWith(providerKeys: Map.unmodifiable(next));
    await _store.setProviderKeys(next);
  }
}

final liteSettingsStoreProvider = Provider<LiteSettingsStore>(
  (ref) => LiteSettingsStore(),
);

final liteSettingsProvider =
    NotifierProvider<LiteSettingsController, LiteSettings>(
  LiteSettingsController.new,
);
