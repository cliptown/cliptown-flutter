import 'dart:async';

import 'package:flutter/material.dart';

import '../history/embeddings/embedding_provider.dart';
import '../history/storage/local_clip_database.dart';
import '../src/clip_store.dart';
import 'app_settings.dart';

/// Settings (item 12): capture, history limits, local storage, semantic
/// search providers and API keys, and cloud backup. Opened from the bottom-left
/// Settings button, the macOS application menu (⌘,) and the tray menu.
class SettingsPage extends StatefulWidget {
  const SettingsPage({
    super.key,
    required this.settings,
    required this.store,
    required this.captureOn,
    required this.onCaptureChanged,
    this.storageStats,
    this.onRetryLegacyImport,
  });

  final SettingsRepository settings;
  final ClipStore store;
  final bool captureOn;
  final Future<void> Function(bool enabled) onCaptureChanged;
  final LocalStorageStats? Function()? storageStats;
  final Future<String?> Function()? onRetryLegacyImport;

  @override
  State<SettingsPage> createState() => _SettingsPageState();
}

class _SettingsPageState extends State<SettingsPage> {
  late bool _captureOn = widget.captureOn;
  late final TextEditingController _historyLimit = TextEditingController(
    text: '${widget.settings.settings.maxHistoryItems}',
  );
  late final TextEditingController _storageGb = TextEditingController(
    text: _formatGb(widget.settings.settings.maxStorageBytes),
  );
  late final TextEditingController _ignoredApps = TextEditingController(
    text: widget.settings.settings.ignoredApplications.join(', '),
  );
  late final TextEditingController _model = TextEditingController(
    text: widget.settings.settings.embeddingModel ?? '',
  );
  late final TextEditingController _baseUrl = TextEditingController(
    text: widget.settings.settings.embeddingBaseUrl ?? '',
  );
  final TextEditingController _apiKey = TextEditingController();
  bool _showKey = false;
  String? _message;
  bool _busy = false;

  AppSettings get _settings => widget.settings.settings;

  static String _formatGb(int bytes) {
    final gb = bytes / 1e9;
    return gb == gb.roundToDouble()
        ? gb.toStringAsFixed(0)
        : gb.toStringAsFixed(1);
  }

  @override
  void dispose() {
    for (final controller in <TextEditingController>[
      _historyLimit,
      _storageGb,
      _ignoredApps,
      _model,
      _baseUrl,
      _apiKey,
    ]) {
      controller.dispose();
    }
    super.dispose();
  }

  Future<void> _guard(Future<void> Function() action, String success) async {
    setState(() {
      _busy = true;
      _message = null;
    });
    try {
      await action();
      if (mounted) setState(() => _message = success);
    } on FormatException catch (error) {
      if (mounted) setState(() => _message = error.message);
    } on Object {
      if (mounted) setState(() => _message = 'That change could not be saved.');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _saveHistory() => _guard(() async {
    final limit = int.tryParse(_historyLimit.text.trim());
    if (limit == null || limit < 1 || limit > 100000) {
      throw const FormatException('Keep between 1 and 100,000 items.');
    }
    final gb = double.tryParse(_storageGb.text.trim());
    if (gb == null || gb < 0.064 || gb > 64) {
      throw const FormatException(
        'Local storage must be between 0.064 and 64 GB.',
      );
    }
    final bytes = (gb * 1e9).round();
    final ignored = _ignoredApps.text
        .split(',')
        .map((value) => value.trim())
        .where((value) => value.isNotEmpty)
        .toSet();
    widget.settings.update(
      _settings.copyWith(
        maxHistoryItems: limit,
        maxStorageBytes: bytes,
        ignoredApplications: ignored,
      ),
    );
    widget.store.setIgnoredApplications(ignored);
    await widget.store.setHistoryLimit(limit);
    await widget.store.setMaxStorageBytes(bytes);
  }, 'History limits saved. Older items are retired one at a time.');

  Future<void> _saveProvider(EmbeddingProviderId provider) => _guard(() async {
    final model = _model.text.trim();
    final baseUrl = _baseUrl.text.trim();
    if (baseUrl.isNotEmpty && !isSafeProviderUrl(baseUrl)) {
      throw const FormatException('Use an https:// URL (or http://localhost).');
    }
    if (_apiKey.text.trim().isNotEmpty) {
      widget.settings.setApiKey(provider, _apiKey.text);
      _apiKey.clear();
    }
    widget.settings.update(
      _settings.copyWith(
        embeddingProvider: provider,
        embeddingModel: model.isEmpty ? null : model,
        clearEmbeddingModel: model.isEmpty,
        embeddingBaseUrl: baseUrl.isEmpty ? null : baseUrl,
        clearEmbeddingBaseUrl: baseUrl.isEmpty,
      ),
    );
  }, 'Semantic search provider saved.');

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final provider = _settings.embeddingProvider;
    final spec = embeddingProviderSpecs[provider];
    final stats = widget.storageStats?.call();
    return Scaffold(
      key: const Key('settings-page'),
      appBar: AppBar(title: const Text('Settings'), centerTitle: false),
      body: ListenableBuilder(
        listenable: widget.settings,
        builder: (context, _) => ListView(
          padding: const EdgeInsets.fromLTRB(20, 12, 20, 40),
          children: <Widget>[
            if (_message case final message?)
              Padding(
                padding: const EdgeInsets.only(bottom: 12),
                child: Text(
                  message,
                  key: const Key('settings-message'),
                  style: theme.textTheme.bodyMedium?.copyWith(
                    color: theme.colorScheme.primary,
                  ),
                ),
              ),
            _Section(
              title: 'Capture',
              children: <Widget>[
                SwitchListTile(
                  key: const Key('settings-capture-toggle'),
                  contentPadding: EdgeInsets.zero,
                  title: const Text('Capture clipboard'),
                  subtitle: const Text('Save what you copy to local history.'),
                  value: _captureOn,
                  onChanged: _busy
                      ? null
                      : (value) {
                          setState(() => _captureOn = value);
                          widget.settings.update(
                            _settings.copyWith(captureEnabled: value),
                          );
                          unawaited(widget.onCaptureChanged(value));
                        },
                ),
                SwitchListTile(
                  key: const Key('settings-sensitive-toggle'),
                  contentPadding: EdgeInsets.zero,
                  title: const Text('Keep likely sensitive text'),
                  subtitle: const Text(
                    'Off by default: tokens, keys and card-number-shaped text are skipped.',
                  ),
                  value: _settings.captureLikelySensitive,
                  onChanged: (value) {
                    widget.settings.update(
                      _settings.copyWith(captureLikelySensitive: value),
                    );
                    widget.store.setCaptureLikelySensitive(value);
                  },
                ),
              ],
            ),
            _Section(
              title: 'History and local storage',
              children: <Widget>[
                TextField(
                  key: const Key('settings-history-limit'),
                  controller: _historyLimit,
                  keyboardType: TextInputType.number,
                  decoration: const InputDecoration(
                    labelText: 'Maximum unpinned items to keep',
                    helperText: 'Pinned clips are never removed automatically.',
                  ),
                ),
                const SizedBox(height: 12),
                TextField(
                  key: const Key('settings-storage-gb'),
                  controller: _storageGb,
                  keyboardType: const TextInputType.numberWithOptions(
                    decimal: true,
                  ),
                  decoration: const InputDecoration(
                    labelText: 'Local storage limit (GB)',
                    helperText:
                        'When full, items backed up to the cloud go first (largest first); '
                        'otherwise the oldest, one at a time.',
                  ),
                ),
                const SizedBox(height: 12),
                TextField(
                  key: const Key('settings-ignored-apps'),
                  controller: _ignoredApps,
                  decoration: const InputDecoration(
                    labelText: 'Never capture from these apps',
                    helperText: 'Comma-separated application identifiers.',
                  ),
                ),
                if (stats != null) ...<Widget>[
                  const SizedBox(height: 12),
                  Text(
                    '${stats.items} items • ${(stats.payloadBytes / 1e6).toStringAsFixed(1)} MB of clips • '
                    '${(stats.fileBytes / 1e6).toStringAsFixed(1)} MB on disk • '
                    '${stats.backedUpToBoth} backed up to both clouds',
                    key: const Key('settings-storage-stats'),
                    style: theme.textTheme.bodySmall,
                  ),
                ],
                const SizedBox(height: 12),
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: <Widget>[
                    FilledButton(
                      key: const Key('settings-save-history'),
                      onPressed: _busy ? null : _saveHistory,
                      child: const Text('Save limits'),
                    ),
                    if (widget.onRetryLegacyImport case final retry?)
                      OutlinedButton(
                        key: const Key('settings-retry-import'),
                        onPressed: _busy
                            ? null
                            : () => _guard(() async {
                                final message = await retry();
                                if (message != null) {
                                  throw FormatException(message);
                                }
                              }, 'Old history import finished.'),
                        child: const Text('Retry old-history import'),
                      ),
                  ],
                ),
              ],
            ),
            _Section(
              title: 'Semantic search',
              children: <Widget>[
                const Text(
                  'On-device search always works. Add an API key to also search by '
                  'meaning with a provider of your choice. Clip text is sent only to '
                  'the provider you pick, over HTTPS.',
                ),
                const SizedBox(height: 12),
                DropdownButtonFormField<EmbeddingProviderId>(
                  key: const Key('settings-provider'),
                  initialValue: provider,
                  decoration: const InputDecoration(labelText: 'Provider'),
                  items: <DropdownMenuItem<EmbeddingProviderId>>[
                    const DropdownMenuItem(
                      value: EmbeddingProviderId.none,
                      child: Text('None (on-device only)'),
                    ),
                    for (final entry in embeddingProviderSpecs.values)
                      DropdownMenuItem(
                        value: entry.id,
                        child: Text(entry.label),
                      ),
                  ],
                  onChanged: (value) {
                    if (value == null) return;
                    widget.settings.update(
                      _settings.copyWith(
                        embeddingProvider: value,
                        clearEmbeddingModel: true,
                        clearEmbeddingBaseUrl: true,
                      ),
                    );
                    _model.clear();
                    _baseUrl.clear();
                    setState(() {});
                  },
                ),
                if (spec != null) ...<Widget>[
                  if (spec.note case final note?)
                    Padding(
                      padding: const EdgeInsets.only(top: 8),
                      child: Text(note, style: theme.textTheme.bodySmall),
                    ),
                  const SizedBox(height: 12),
                  TextField(
                    key: const Key('settings-api-key'),
                    controller: _apiKey,
                    obscureText: !_showKey,
                    autocorrect: false,
                    enableSuggestions: false,
                    decoration: InputDecoration(
                      labelText: widget.settings.hasApiKey(provider)
                          ? 'API key (saved ${widget.settings.apiKeyHint(provider)}; type to replace)'
                          : 'API key',
                      suffixIcon: IconButton(
                        tooltip: _showKey ? 'Hide key' : 'Show key',
                        icon: Icon(
                          _showKey ? Icons.visibility_off : Icons.visibility,
                        ),
                        onPressed: () => setState(() => _showKey = !_showKey),
                      ),
                    ),
                  ),
                  const SizedBox(height: 12),
                  TextField(
                    key: const Key('settings-model'),
                    controller: _model,
                    decoration: InputDecoration(
                      labelText: 'Model',
                      hintText: spec.defaultModel.isEmpty
                          ? 'required'
                          : spec.defaultModel,
                    ),
                  ),
                  if (spec.requiresBaseUrl ||
                      provider == EmbeddingProviderId.kimi) ...<Widget>[
                    const SizedBox(height: 12),
                    TextField(
                      key: const Key('settings-base-url'),
                      controller: _baseUrl,
                      decoration: InputDecoration(
                        labelText: 'Base URL',
                        hintText: spec.baseUrl.isEmpty
                            ? 'https://…/v1'
                            : spec.baseUrl,
                      ),
                    ),
                  ],
                  const SizedBox(height: 12),
                  Wrap(
                    spacing: 8,
                    children: <Widget>[
                      FilledButton(
                        key: const Key('settings-save-provider'),
                        onPressed: _busy ? null : () => _saveProvider(provider),
                        child: const Text('Save provider'),
                      ),
                      if (widget.settings.hasApiKey(provider))
                        TextButton(
                          key: const Key('settings-remove-key'),
                          onPressed: () => _guard(
                            () async =>
                                widget.settings.setApiKey(provider, null),
                            'API key removed.',
                          ),
                          child: const Text('Remove key'),
                        ),
                    ],
                  ),
                ],
              ],
            ),
          ],
        ),
      ),
    );
  }
}

class _Section extends StatelessWidget {
  const _Section({required this.title, required this.children});

  final String title;
  final List<Widget> children;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.only(bottom: 28),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        Text(title, style: Theme.of(context).textTheme.titleMedium),
        const SizedBox(height: 8),
        ...children,
      ],
    ),
  );
}
