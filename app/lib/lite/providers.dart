import 'dart:convert';

import 'package:http/http.dart' as http;

import 'gemini_client.dart';

/// Unified provider system: Gemini native + OpenAI-compatible
/// providers (Groq, NVIDIA NIM, OpenRouter, DeepSeek, custom).
/// Same Project/Playground, same Pi tools — only the model
/// endpoint changes. Keys live in secure storage (lite_settings).
class ProviderPreset {
  const ProviderPreset({
    required this.id,
    required this.label,
    required this.baseUrl,
    required this.defaultModel,
    this.nativeGemini = false,
    this.description = '',
  });
  final String id;
  final String label;

  /// OpenAI-compatible base, e.g. https://api.groq.com/openai/v1
  final String baseUrl;
  final String defaultModel;
  final bool nativeGemini;
  final String description;
}

const providerPresets = <ProviderPreset>[
  ProviderPreset(
    id: 'gemini',
    label: 'Gemini (AI Studio)',
    baseUrl: 'https://generativelanguage.googleapis.com/v1beta',
    defaultModel: 'gemini-2.5-flash',
    description: 'Google Gemini model AI Studio diye — tool calling sobcheye valo ekhane.',
    nativeGemini: true,
  ),
  ProviderPreset(
    id: 'groq',
    label: 'Groq',
    baseUrl: 'https://api.groq.com/openai/v1',
    defaultModel: 'llama-3.3-70b-versatile',
    description: 'Groq hardware e khub fast open model (Llama) — free tier valo.',
  ),
  ProviderPreset(
    id: 'nvidia',
    label: 'NVIDIA NIM',
    baseUrl: 'https://integrate.api.nvidia.com/v1',
    defaultModel: 'meta/llama-3.3-70b-instruct',
    description: 'NVIDIA NIM model — onek open model, free developer credit.',
  ),
  ProviderPreset(
    id: 'openrouter',
    label: 'OpenRouter',
    baseUrl: 'https://openrouter.ai/api/v1',
    defaultModel: 'openrouter/auto',
    description: 'Ek key diye onek provider er model, free model o ache.',
  ),
  ProviderPreset(
    id: 'deepseek',
    label: 'DeepSeek',
    baseUrl: 'https://api.deepseek.com/v1',
    defaultModel: 'deepseek-chat',
    description: 'DeepSeek chat/reasoner model — coding e strong, khoroch kom.',
  ),
  ProviderPreset(
    id: 'ollama',
    label: 'Ollama Cloud',
    baseUrl: 'https://ollama.com/v1',
    defaultModel: 'gpt-oss:120b-cloud',
    description: 'Ollama Cloud model — ollama.com theke API key niye '
        'bosaw, Fetch models diye model bachai koro.',
  ),
  ProviderPreset(
    id: 'ollama-local',
    label: 'Ollama Local',
    baseUrl: 'http://127.0.0.1:11434/v1',
    defaultModel: 'llama3.2',
    description: 'Nijer PC/server e Ollama cholle tar URL dao '
        '(phone theke pouchate hobe). Key lage na.',
  ),
  ProviderPreset(
    id: 'gguf',
    label: 'GGUF local (llama.cpp)',
    baseUrl: 'http://127.0.0.1:8080/v1',
    defaultModel: 'local',
    description: 'Phone ei GGUF model llama.cpp diye — offline, key lage na, ektu slow.',
  ),
  ProviderPreset(
    id: 'custom',
    label: 'Custom (OpenAI-compatible)',
    baseUrl: '',
    defaultModel: '',
    description: 'Je kono OpenAI-compatible endpoint — base URL, key, model id dao.',
  ),
];

ProviderPreset providerById(String id) => providerPresets.firstWhere(
      (p) => p.id == id,
      orElse: () => providerPresets.first,
    );

class ProviderException implements Exception {
  ProviderException(this.message);
  final String message;
  @override
  String toString() => message;
}

/// Converts Gemini functionDeclarations to OpenAI tools format
/// (lowercase JSON-schema types).
List<Map<String, dynamic>> openAiTools(
    List<Map<String, dynamic>> declarations) {
  dynamic lower(dynamic v) {
    if (v is Map) {
      return v.map((k, value) => MapEntry(
            k,
            k == 'type' && value is String
                ? value.toLowerCase()
                : lower(value),
          ));
    }
    if (v is List) return v.map(lower).toList();
    return v;
  }

  return [
    for (final d in declarations)
      {
        'type': 'function',
        'function': {
          'name': d['name'],
          'description': d['description'],
          'parameters': lower(d['parameters']),
        },
      },
  ];
}

/// OpenAI-compatible chat client with the same Pi tool loop.
class OpenAiCompatClient {
  OpenAiCompatClient({
    required this.baseUrl,
    required this.apiKey,
    required this.modelId,
    http.Client? client,
  }) : _client = client ?? http.Client();

  final String baseUrl;
  final String apiKey;
  final String modelId;
  final http.Client _client;

  String get _base => baseUrl.replaceAll(RegExp(r'/+$'), '');

  Map<String, String> get _headers => {
        'Content-Type': 'application/json',
        if (apiKey.trim().isNotEmpty)
          'Authorization': 'Bearer ${apiKey.trim()}',
      };

  Future<List<String>> fetchModels() async {
    final res = await _client
        .get(Uri.parse('$_base/models'), headers: _headers)
        .timeout(const Duration(seconds: 60));
    if (res.statusCode != 200) {
      throw ProviderException(
          'Model fetch failed (HTTP ${res.statusCode}): ${_snippet(res.body)}');
    }
    final decoded = jsonDecode(res.body);
    final data = decoded is Map ? decoded['data'] : null;
    if (data is! List) return const [];
    return [
      for (final m in data)
        if (m is Map && m['id'] != null) '${m['id']}',
    ]..sort();
  }

  static String _snippet(String body) =>
      body.length > 300 ? body.substring(0, 300) : body;

  /// Runs the tool loop. [messages] is mutated (history kept in
  /// OpenAI format by the caller for this run only).
  Future<String> runToolLoop({
    required String systemInstruction,
    required List<Map<String, dynamic>> messages,
    required List<Map<String, dynamic>> declarations,
    required GeminiToolExecutor executeTool,
    int maxIterations = 40,
    void Function(String text)? onAssistantText,
    void Function(GeminiFunctionCall call)? onToolCall,
    void Function(GeminiFunctionCall call, Map<String, dynamic> result)?
        onToolResult,
  }) async {
    final tools = openAiTools(declarations);
    var finalText = '';
    for (var i = 0; i < maxIterations; i++) {
      final res = await _client
          .post(
            Uri.parse('$_base/chat/completions'),
            headers: _headers,
            body: jsonEncode({
              'model': modelId,
              'messages': [
                {'role': 'system', 'content': systemInstruction},
                ...messages,
              ],
              'tools': tools,
              'tool_choice': 'auto',
            }),
          )
          .timeout(const Duration(minutes: 5));
      if (res.statusCode != 200) {
        throw ProviderException(
            'Provider error (HTTP ${res.statusCode}): ${_snippet(res.body)}');
      }
      final decoded = jsonDecode(res.body) as Map<String, dynamic>;
      final choices = decoded['choices'] as List? ?? const [];
      if (choices.isEmpty) throw ProviderException('Provider returned no choices.');
      final message =
          (choices.first as Map)['message'] as Map<String, dynamic>;
      final content = '${message['content'] ?? ''}';
      final toolCalls = message['tool_calls'] as List? ?? const [];
      messages.add({
        'role': 'assistant',
        'content': content.isEmpty ? null : content,
        if (toolCalls.isNotEmpty) 'tool_calls': toolCalls,
      });
      if (content.trim().isNotEmpty) {
        finalText = content;
        onAssistantText?.call(content);
      }
      if (toolCalls.isEmpty) return finalText;
      for (final raw in toolCalls) {
        final tc = raw as Map;
        final fn = tc['function'] as Map? ?? const {};
        Map<String, dynamic> args = {};
        try {
          final parsed = jsonDecode('${fn['arguments'] ?? '{}'}');
          if (parsed is Map<String, dynamic>) args = parsed;
        } catch (_) {}
        final call = GeminiFunctionCall(
          id: '${tc['id'] ?? ''}',
          name: '${fn['name'] ?? ''}',
          args: args,
        );
        onToolCall?.call(call);
        final result = await executeTool(call);
        onToolResult?.call(call, result);
        messages.add({
          'role': 'tool',
          'tool_call_id': call.id,
          'content': jsonEncode(result),
        });
      }
    }
    return finalText.isEmpty
        ? 'Stopped after $maxIterations tool iterations.'
        : finalText;
  }
}
