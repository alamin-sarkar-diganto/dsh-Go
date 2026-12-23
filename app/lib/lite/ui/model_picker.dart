import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../ui/theme/theme.dart';
import 'agent_bridge.dart';
import 'lite_widgets.dart';

/// Readable one-line error for UI surfaces (strips the `Exception: ` /
/// `StateError: ` prefixes Dart adds).
String liteReadableError(Object error) {
  final text = error.toString().trim();
  for (final prefix in ['Exception: ', 'StateError: ', 'Bad state: ']) {
    if (text.startsWith(prefix)) return text.substring(prefix.length);
  }
  return text;
}

/// Model selection bottom sheet: the known model list (fetched live from
/// Gemini when available, fallback list otherwise), tap to select, plus a
/// "Fetch models" action that refreshes the list with the user's own key.
///
/// [apiKey] lets Settings pass the key field's current text; it is saved
/// before fetching so the fetched list always matches the stored key.
/// Without it, the saved key from settings is used.
Future<void> showLiteModelPicker(BuildContext context, {required LiteAgentBridge bridge, String? apiKey}) {
  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    backgroundColor: Colors.transparent,
    builder: (_) => _ModelPickerSheet(bridge: bridge, apiKey: apiKey),
  );
}

class _ModelPickerSheet extends ConsumerStatefulWidget {
  const _ModelPickerSheet({required this.bridge, this.apiKey});

  final LiteAgentBridge bridge;
  final String? apiKey;

  @override
  ConsumerState<_ModelPickerSheet> createState() => _ModelPickerSheetState();
}

class _ModelPickerSheetState extends ConsumerState<_ModelPickerSheet> {
  final _search = TextEditingController();
  String _query = '';
  bool _fetching = false;
  String? _message;
  bool _messageOk = false;

  /// Display names from the last fetch in this sheet, by model id.
  Map<String, String> _displayNames = const {};

  @override
  void dispose() {
    _search.dispose();
    super.dispose();
  }

  bool get _hasKey {
    final passed = widget.apiKey?.trim() ?? '';
    return passed.isNotEmpty || ref.read(liteSettingsProvider).hasGeminiKey;
  }

  Future<void> _fetch() async {
    if (_fetching) return;
    final controller = ref.read(liteSettingsProvider.notifier);
    final passedKey = widget.apiKey?.trim() ?? '';
    final key = passedKey.isNotEmpty ? passedKey : ref.read(liteSettingsProvider).geminiApiKey.trim();
    if (key.isEmpty) {
      setState(() {
        _message = 'Settings e Gemini API key bosaw age';
        _messageOk = false;
      });
      return;
    }
    setState(() {
      _fetching = true;
      _message = null;
    });
    try {
      // Save first so the fetched list matches the stored key.
      if (passedKey.isNotEmpty) await controller.setGeminiApiKey(passedKey);
      final models = await widget.bridge.fetchGeminiModels(key);
      await controller.setFetchedModelIds([for (final model in models) model.id]);
      if (!mounted) return;
      setState(() {
        _displayNames = {
          for (final model in models)
            if (model.displayName.trim().isNotEmpty && model.displayName.trim() != model.id)
              model.id: model.displayName.trim(),
        };
        _message = '${models.length} models fetched';
        _messageOk = true;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _message = liteReadableError(e);
        _messageOk = false;
      });
    } finally {
      if (mounted) setState(() => _fetching = false);
    }
  }

  Future<void> _select(String modelId) async {
    await ref.read(liteSettingsProvider.notifier).setModelId(modelId);
    if (mounted) Navigator.of(context).pop();
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = DshColors.of(context);
    final settings = ref.watch(liteSettingsProvider);
    final known = settings.availableModelIds;
    // A manually typed model id may not be in the list; keep it visible
    // (and checked) at the top instead of hiding the current selection.
    final all = [if (!known.contains(settings.modelId)) settings.modelId, ...known];
    final query = _query.trim().toLowerCase();
    final visible = query.isEmpty
        ? all
        : all
              .where(
                (id) =>
                    id.toLowerCase().contains(query) ||
                    (_displayNames[id]?.toLowerCase().contains(query) ?? false),
              )
              .toList();
    final bottomPad = MediaQuery.viewPaddingOf(context).bottom;

    return Padding(
      padding: EdgeInsets.only(bottom: MediaQuery.viewInsetsOf(context).bottom),
      child: GlassSurface(
        tier: GlassTier.sheet,
        borderRadius: const BorderRadius.vertical(top: Radius.circular(AppShape.xl)),
        child: Padding(
          padding: EdgeInsets.fromLTRB(16, 10, 16, 16 + bottomPad),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Center(
                child: DecoratedBox(
                  decoration: ShapeDecoration(
                    color: theme.colorScheme.onSurface.withValues(alpha: 0.2),
                    shape: const StadiumBorder(),
                  ),
                  child: const SizedBox(width: 36, height: 4),
                ),
              ),
              const SizedBox(height: 14),
              Row(
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(
                          'Model',
                          style: theme.textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w600),
                        ),
                        const SizedBox(height: 2),
                        Text(
                          settings.fetchedModelIds.isEmpty
                              ? 'Fetch kore tomar key diye live model list ano'
                              : '${settings.fetchedModelIds.length} models fetched',
                          style: theme.textTheme.bodySmall?.copyWith(color: Theme.of(context).colorScheme.onSurfaceVariant),
                        ),
                      ],
                    ),
                  ),
                  FilledButton.icon(
                    onPressed: _fetching ? null : _fetch,
                    icon: _fetching
                        ? SizedBox.square(
                            dimension: 16,
                            child: CircularProgressIndicator(strokeWidth: 2, color: theme.colorScheme.onPrimary),
                          )
                        : const Icon(AppIcons.refresh, size: 16),
                    label: Text(_fetching ? 'Fetching…' : 'Fetch models'),
                  ),
                ],
              ),
              if (!_hasKey) ...[
                const SizedBox(height: 10),
                Row(
                  children: [
                    Icon(AppIcons.apiKey, size: 16, color: colors.warning),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        'Settings e Gemini API key bosaw age',
                        style: theme.textTheme.bodySmall?.copyWith(color: colors.warning),
                      ),
                    ),
                  ],
                ),
              ],
              if (_message case final message?) ...[
                const SizedBox(height: 10),
                Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Icon(
                      _messageOk ? AppIcons.success : AppIcons.error,
                      size: 16,
                      color: _messageOk ? colors.success : colors.danger,
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        message,
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: _messageOk ? colors.success : colors.danger,
                          height: 1.45,
                        ),
                      ),
                    ),
                  ],
                ),
              ],
              const SizedBox(height: 14),
              TextField(
                controller: _search,
                autocorrect: false,
                enableSuggestions: false,
                onChanged: (value) => setState(() => _query = value),
                decoration: const InputDecoration(
                  hintText: 'Search models',
                  isDense: true,
                  prefixIcon: Icon(AppIcons.search, size: 18),
                ),
              ),
              const SizedBox(height: 10),
              ConstrainedBox(
                constraints: BoxConstraints(maxHeight: MediaQuery.sizeOf(context).height * 0.5),
                child: visible.isEmpty
                    ? Padding(
                        padding: const EdgeInsets.symmetric(vertical: 24),
                        child: Text(
                          'No model matches "$_query".',
                          textAlign: TextAlign.center,
                          style: theme.textTheme.bodyMedium?.copyWith(color: Theme.of(context).colorScheme.onSurfaceVariant),
                        ),
                      )
                    : Material(
                        type: MaterialType.transparency,
                        child: ListView.builder(
                          shrinkWrap: true,
                          itemCount: visible.length,
                          itemBuilder: (context, index) {
                            final id = visible[index];
                            final selected = id == settings.modelId;
                            return LiteListRow(
                              icon: AppIcons.model,
                              title: id,
                              subtitle: _displayNames[id],
                              selected: selected,
                              chevron: false,
                              trailing: selected
                                  ? Icon(AppIcons.done, size: 18, color: theme.colorScheme.primary)
                                  : null,
                              onTap: () => _select(id),
                            );
                          },
                        ),
                      ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
