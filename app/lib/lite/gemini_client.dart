import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;

/// Gemini (AI Studio / Generative Language API) client with function calling.
/// Non-streaming `generateContent`, per API_SPEC.md §1.
class GeminiException implements Exception {
  GeminiException(this.message, {this.statusCode});
  final String message;
  final int? statusCode;
  @override
  String toString() => message;
}

/// One function call the model asked for.
class GeminiFunctionCall {
  const GeminiFunctionCall({this.id, required this.name, required this.args});

  /// Present on Gemini 3-series; must be echoed in the functionResponse.
  final String? id;
  final String name;
  final Map<String, dynamic> args;
}

/// One model turn.
class GeminiTurn {
  const GeminiTurn({
    required this.content,
    required this.text,
    required this.functionCalls,
    required this.finishReason,
  });

  /// The model's `content` object EXACTLY as received. Append this verbatim
  /// to history — it carries `thoughtSignature`, which Gemini 3 validates
  /// strictly on the next turn (API_SPEC.md §1.4).
  final Map<String, dynamic> content;

  /// Concatenated text parts (may be empty on a pure tool-call turn).
  final String text;

  final List<GeminiFunctionCall> functionCalls;

  /// STOP / MAX_TOKENS / SAFETY / ... (null if absent).
  final String? finishReason;
}

/// One model the API key can call with `generateContent`.
class GeminiModelInfo {
  const GeminiModelInfo({
    required this.id,
    required this.displayName,
    required this.description,
  });

  /// Model id without the `models/` prefix, e.g. `gemini-2.5-flash`.
  final String id;
  final String displayName;
  final String description;
}

/// Executes one tool call, returns the JSON object sent back as the
/// functionResponse `response` (must be an object, e.g. `{"ok": true}`).
typedef GeminiToolExecutor = Future<Map<String, dynamic>> Function(
  GeminiFunctionCall call,
);

class GeminiClient {
  GeminiClient({
    required this.apiKey,
    required this.modelId,
    this.thinkingLevel = 'medium',
    http.Client? httpClient,
  }) : _http = httpClient ?? http.Client();

  final String apiKey;
  final String modelId;

  /// Pi-style thinking level: off/minimal/low/medium/high/xhigh/max.
  final String thinkingLevel;
  final http.Client _http;

  static const String _base = 'https://generativelanguage.googleapis.com/v1beta';
  static const Duration _timeout = Duration(seconds: 120);

  Map<String, String> get _headers => {
        'Content-Type': 'application/json',
        'x-goog-api-key': apiKey,
      };

  /// Validates the API key and returns the model ids it can use
  /// (without the `models/` prefix). Throws [GeminiException] with a
  /// user-readable message on a bad key.
  Future<List<String>> listModels() async {
    final models = await fetchModels();
    return models.map((m) => m.id).toList();
  }

  /// Fetches every model this key can call with `generateContent`
  /// (embedding / image-only models are filtered out), following
  /// `nextPageToken` pagination. Sorted flash first, then pro, then the
  /// rest, newer versions first within each group.
  Future<List<GeminiModelInfo>> fetchModels() async {
    final found = <GeminiModelInfo>[];
    String? pageToken;
    // Bounded loop: the catalogue is a few pages; never spin forever on a
    // token the server keeps handing back.
    for (var page = 0; page < 10; page++) {
      final uri = Uri.parse('$_base/models').replace(queryParameters: {
        'pageSize': '100',
        if (pageToken != null) 'pageToken': pageToken,
      });
      final http.Response res;
      try {
        res = await _http.get(uri, headers: _headers).timeout(_timeout);
      } on TimeoutException {
        throw GeminiException(
          'Gemini request timed out. Check your connection.',
        );
      } on http.ClientException catch (e) {
        throw GeminiException('Network error talking to Gemini: ${e.message}');
      }
      if (res.statusCode != 200) {
        throw GeminiException(_errorMessage(res), statusCode: res.statusCode);
      }
      final decoded = jsonDecode(res.body) as Map<String, dynamic>;
      final models = decoded['models'];
      if (models is List) {
        for (final model in models.whereType<Map<String, dynamic>>()) {
          final methods = model['supportedGenerationMethods'];
          if (methods is! List || !methods.contains('generateContent')) {
            continue;
          }
          final id =
              (model['name'] as String? ?? '').replaceFirst('models/', '');
          if (id.isEmpty) continue;
          found.add(GeminiModelInfo(
            id: id,
            displayName: model['displayName'] as String? ?? id,
            description: model['description'] as String? ?? '',
          ));
        }
      }
      pageToken = decoded['nextPageToken'] as String?;
      if (pageToken == null || pageToken.isEmpty) break;
    }
    found.sort(_compareModels);
    return found;
  }

  static int _compareModels(GeminiModelInfo a, GeminiModelInfo b) {
    final group = _modelGroup(a.id).compareTo(_modelGroup(b.id));
    if (group != 0) return group;
    final version = _modelVersion(b.id).compareTo(_modelVersion(a.id));
    if (version != 0) return version;
    return a.id.compareTo(b.id);
  }

  /// flash (incl. flash-lite) first, then pro, then everything else.
  static int _modelGroup(String id) {
    if (id.contains('flash')) return 0;
    if (id.contains('pro')) return 1;
    return 2;
  }

  /// `gemini-2.5-flash` -> 2.5; unversioned ids sort last in their group.
  static double _modelVersion(String id) {
    final match = RegExp(r'gemini-(\d+(?:\.\d+)?)').firstMatch(id);
    return match == null ? 0 : double.tryParse(match.group(1)!) ?? 0;
  }

  /// Gemini thinkingConfig for [thinkingLevel], or null to omit it.
  ///
  /// Gemini 3-series takes a named `thinkingLevel`
  /// (minimal/low/medium/high; xhigh/max clamp to high, off omits the
  /// config entirely — the safe way to ask for no/minimal thinking).
  /// Other models take a numeric `thinkingBudget` (-1 = dynamic/max).
  Map<String, dynamic>? get _thinkingConfig {
    final level = thinkingLevel.trim().toLowerCase();
    if (modelId.contains('gemini-3')) {
      return switch (level) {
        'off' => null,
        'minimal' => {'thinkingLevel': 'minimal'},
        'low' => {'thinkingLevel': 'low'},
        'high' || 'xhigh' || 'max' => {'thinkingLevel': 'high'},
        _ => {'thinkingLevel': 'medium'},
      };
    }
    final budget = switch (level) {
      'off' => 0,
      'minimal' => 512,
      'low' => 1024,
      'high' => 16384,
      'xhigh' => 32768,
      'max' => -1,
      _ => 4096,
    };
    return {'thinkingBudget': budget};
  }

  /// One `generateContent` turn. Pass an empty [tools] list for a plain
  /// text call (e.g. context compaction): tools/toolConfig are omitted.
  /// Retries 429/500/503 with backoff; never retries 400/401/403/404.
  Future<GeminiTurn> generate({
    required String systemInstruction,
    required List<Map<String, dynamic>> contents,
    required List<Map<String, dynamic>> tools,
    int maxOutputTokens = 65536,
  }) async {
    final uri = Uri.parse('$_base/models/$modelId:generateContent');
    final thinking = _thinkingConfig;
    final body = jsonEncode({
      'systemInstruction': {
        'parts': [
          {'text': systemInstruction},
        ],
      },
      'contents': contents,
      if (tools.isNotEmpty) ...{
        'tools': [
          {'functionDeclarations': tools},
        ],
        'toolConfig': {
          'functionCallingConfig': {'mode': 'AUTO'},
        },
      },
      'generationConfig': {
        'maxOutputTokens': maxOutputTokens,
        if (thinking != null) 'thinkingConfig': thinking,
      },
    });

    const backoffs = [Duration(seconds: 2), Duration(seconds: 5), Duration(seconds: 15)];
    for (var attempt = 0;; attempt++) {
      final http.Response res;
      try {
        res = await _http
            .post(uri, headers: _headers, body: body)
            .timeout(_timeout);
      } on TimeoutException {
        throw GeminiException(
          'Gemini request timed out after 120s. Try again.',
        );
      } on http.ClientException catch (e) {
        throw GeminiException('Network error talking to Gemini: ${e.message}');
      }

      if (res.statusCode == 200) return _parseTurn(res.body);

      final retryable =
          res.statusCode == 429 || res.statusCode == 500 || res.statusCode == 503;
      if (retryable && attempt < backoffs.length) {
        await Future<void>.delayed(backoffs[attempt]);
        continue;
      }
      throw GeminiException(_errorMessage(res), statusCode: res.statusCode);
    }
  }

  GeminiTurn _parseTurn(String responseBody) {
    final decoded = jsonDecode(responseBody) as Map<String, dynamic>;

    final feedback = decoded['promptFeedback'];
    if (feedback is Map<String, dynamic> && feedback['blockReason'] != null) {
      throw GeminiException(
        'Gemini blocked this prompt (${feedback['blockReason']}). '
        'Rephrase and try again.',
      );
    }

    final candidates = decoded['candidates'];
    if (candidates is! List || candidates.isEmpty) {
      throw GeminiException('Gemini returned no answer. Try again.');
    }
    final candidate = candidates.first as Map<String, dynamic>;
    final finishReason = candidate['finishReason'] as String?;
    final content = candidate['content'];
    if (content is! Map<String, dynamic>) {
      throw GeminiException(
        'Gemini returned an empty answer'
        '${finishReason == null ? '' : ' (finishReason: $finishReason)'}. '
        'Try again.',
      );
    }

    final textParts = <String>[];
    final calls = <GeminiFunctionCall>[];
    final parts = content['parts'];
    if (parts is List) {
      for (final part in parts.whereType<Map<String, dynamic>>()) {
        final text = part['text'];
        if (text is String) textParts.add(text);
        final call = part['functionCall'];
        if (call is Map<String, dynamic>) {
          final args = call['args'];
          calls.add(GeminiFunctionCall(
            id: call['id'] as String?,
            name: call['name'] as String? ?? '',
            args: args is Map<String, dynamic>
                ? args
                : Map<String, dynamic>.from(args as Map? ?? const {}),
          ));
        }
      }
    }

    return GeminiTurn(
      content: content,
      text: textParts.join(),
      functionCalls: calls,
      finishReason: finishReason,
    );
  }

  String _errorMessage(http.Response res) {
    var detail = '';
    try {
      final decoded = jsonDecode(res.body) as Map<String, dynamic>;
      final error = decoded['error'];
      if (error is Map<String, dynamic>) {
        detail = error['message'] as String? ?? '';
      }
    } on FormatException {
      detail = res.body;
    }
    final suffix = detail.isEmpty ? '' : ' ($detail)';
    switch (res.statusCode) {
      case 400:
        return 'Gemini rejected the request$suffix';
      case 401:
      case 403:
        return 'Gemini API key is invalid or restricted. '
            'Check the key in Settings.$suffix';
      case 404:
        return 'Gemini model "$modelId" was not found (it may have been '
            'retired). Change the model in Settings.$suffix';
      case 429:
        return 'Gemini rate limit / quota reached. Wait a bit and try again, '
            'or check your AI Studio quota.$suffix';
      default:
        return 'Gemini error ${res.statusCode}.$suffix';
    }
  }

  /// Full tool loop: sends [contents], executes any function calls via
  /// [executeTool], feeds results back, repeats until the model answers
  /// with text only. Mutates [contents] in place (verbatim model turns +
  /// functionResponse turns), so the caller can persist it as history.
  /// Returns the final assistant text.
  Future<String> runToolLoop({
    required String systemInstruction,
    required List<Map<String, dynamic>> contents,
    required List<Map<String, dynamic>> tools,
    required GeminiToolExecutor executeTool,
    int maxIterations = 40,
    void Function(String text)? onAssistantText,
    void Function(GeminiFunctionCall call)? onToolCall,
    void Function(GeminiFunctionCall call, Map<String, dynamic> result)?
        onToolResult,
  }) async {
    for (var iteration = 0; iteration < maxIterations; iteration++) {
      final turn = await generate(
        systemInstruction: systemInstruction,
        contents: contents,
        tools: tools,
      );
      // Verbatim append: preserves thoughtSignature (API_SPEC.md §1.4).
      contents.add(turn.content);

      if (turn.text.trim().isNotEmpty) onAssistantText?.call(turn.text);

      if (turn.functionCalls.isEmpty) {
        if (turn.finishReason == 'SAFETY' || turn.finishReason == 'RECITATION') {
          throw GeminiException(
            'Gemini stopped this answer (${turn.finishReason}). '
            'Rephrase and try again.',
          );
        }
        return turn.text;
      }

      final responseParts = <Map<String, dynamic>>[];
      for (final call in turn.functionCalls) {
        final Map<String, dynamic> result;
        if (turn.finishReason == 'MAX_TOKENS') {
          // Truncated call: args may be partial — never execute them.
          result = {
            'ok': false,
            'error': 'Your previous response hit the output token limit and '
                'this tool call was truncated, so it was not executed. '
                'Write smaller files, or split large files into parts.',
          };
        } else {
          onToolCall?.call(call);
          result = await executeTool(call);
          onToolResult?.call(call, result);
        }
        responseParts.add({
          'functionResponse': {
            if (call.id != null) 'id': call.id,
            'name': call.name,
            'response': result,
          },
        });
      }
      contents.add({'role': 'user', 'parts': responseParts});
    }
    throw GeminiException(
      'Stopped after $maxIterations tool turns without a final answer. '
      'Send a message to continue.',
    );
  }
}
