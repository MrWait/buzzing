import 'package:buzzing/i18n/strings.g.dart';
import 'package:buzzing/models/idl/ai_local.pb.dart';
import 'package:buzzing/provider/ai_provider.dart';
import 'package:buzzing/service/ai_error.dart';
import 'package:buzzing/service/ai_service.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

/// Runtime diagnostics and BYOK provider settings. Keys are written to the OS
/// keychain and never read back; only a "has key" flag is shown.
class AiSettingsContent extends ConsumerStatefulWidget {
  const AiSettingsContent({super.key, this.showTitle = true});

  /// Settings tab already has its own chrome; route wrappers show the title.
  final bool showTitle;

  @override
  ConsumerState<AiSettingsContent> createState() => _AiSettingsContentState();
}

class _AiSettingsContentState extends ConsumerState<AiSettingsContent> {
  late final AiService _ai;
  RuntimeStatus? _status;
  List<ProviderInfo> _providers = const [];
  PermissionPolicy? _policy;
  bool _busy = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    _ai = ref.read(aiServiceProvider);
    _refresh();
  }

  Future<void> _refresh() async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final status = await _ai.runtimeStatus();
      final providers = await _ai.providerList();
      final policy = await _ai.permissionGet();
      if (!mounted) return;
      setState(() {
        _status = status;
        _providers = providers.providers;
        _policy = policy;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() => _error = aiErrorMessage(e));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _restart() async {
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await _ai.runtimeRestart();
      final status = await _ai.runtimeStatus();
      if (!mounted) return;
      setState(() => _status = status);
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text(t.aiRuntimeRestarted)));
    } catch (e) {
      if (!mounted) return;
      setState(() => _error = aiErrorMessage(e));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _savePermissions(PermissionPolicy policy) async {
    setState(() => _busy = true);
    try {
      await _ai.permissionSet(policy);
      if (!mounted) return;
      setState(() => _policy = policy);
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text(t.aiPermSaved)));
    } catch (e) {
      if (!mounted) return;
      setState(() => _error = aiErrorMessage(e));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _diagnose() async {
    setState(() => _busy = true);
    try {
      final json = await _ai.runtimeDiagnose();
      if (!mounted) return;
      await showDialog<void>(
        context: context,
        builder: (dialogContext) => AlertDialog(
          title: Text(t.aiDiagnoseTitle),
          content: SizedBox(
            width: 560,
            child: SingleChildScrollView(
              child: SelectableText(
                json,
                style: const TextStyle(fontFamily: 'monospace', fontSize: 12),
              ),
            ),
          ),
          actions: [
            TextButton(
              onPressed: () {
                Clipboard.setData(ClipboardData(text: json));
                Navigator.pop(dialogContext);
              },
              child: Text(t.aiCopy),
            ),
            TextButton(
              onPressed: () => Navigator.pop(dialogContext),
              child: Text(t.close),
            ),
          ],
        ),
      );
    } catch (e) {
      if (!mounted) return;
      setState(() => _error = aiErrorMessage(e));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _edit([ProviderInfo? provider]) async {
    final id = TextEditingController(text: provider?.id ?? '');
    final name = TextEditingController(text: provider?.name ?? '');
    final baseUrl = TextEditingController(text: provider?.baseUrl ?? '');
    final models = TextEditingController(
      text: provider?.models.join('\n') ?? '',
    );
    final apiKey = TextEditingController();

    final saved = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text(provider == null ? t.aiAddProvider : t.aiEditProvider),
        content: SizedBox(
          width: 480,
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                TextField(
                  controller: id,
                  enabled: provider == null,
                  decoration: InputDecoration(
                    labelText: t.aiProviderId,
                    hintText: t.aiProviderIdHint,
                    border: const OutlineInputBorder(),
                  ),
                ),
                const SizedBox(height: 10),
                TextField(
                  controller: name,
                  decoration: InputDecoration(
                    labelText: t.aiProviderName,
                    border: const OutlineInputBorder(),
                  ),
                ),
                const SizedBox(height: 10),
                TextField(
                  controller: baseUrl,
                  decoration: InputDecoration(
                    labelText: t.aiProviderBaseUrl,
                    hintText: t.aiProviderBaseUrlHint,
                    border: const OutlineInputBorder(),
                  ),
                ),
                const SizedBox(height: 10),
                TextField(
                  controller: models,
                  minLines: 3,
                  maxLines: 6,
                  decoration: InputDecoration(
                    labelText: t.aiProviderModels,
                    hintText: t.aiProviderModelsHint,
                    border: const OutlineInputBorder(),
                  ),
                ),
                const SizedBox(height: 10),
                TextField(
                  controller: apiKey,
                  obscureText: true,
                  decoration: InputDecoration(
                    labelText: t.aiProviderKey,
                    hintText: t.aiProviderKeyHint,
                    border: const OutlineInputBorder(),
                  ),
                ),
              ],
            ),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: Text(t.cancel),
          ),
          FilledButton(
            onPressed: () async {
              try {
                await _ai.providerSet(
                  id: id.text.trim(),
                  name: name.text.trim(),
                  baseUrl: baseUrl.text.trim(),
                  apiKey: apiKey.text,
                  models: models.text
                      .split('\n')
                      .map((line) => line.trim())
                      .where((line) => line.isNotEmpty)
                      .toList(),
                );
                if (dialogContext.mounted) Navigator.pop(dialogContext, true);
              } catch (e) {
                if (!dialogContext.mounted) return;
                ScaffoldMessenger.of(dialogContext)
                    .showSnackBar(SnackBar(content: Text(aiErrorMessage(e))));
              }
            },
            child: Text(t.save),
          ),
        ],
      ),
    );
    id.dispose();
    name.dispose();
    baseUrl.dispose();
    models.dispose();
    apiKey.dispose();
    if (saved == true) {
      await _refresh();
      if (!mounted) return;
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text(t.aiProviderSaved)));
    }
  }

  Future<void> _test(ProviderInfo provider) async {
    setState(() => _busy = true);
    try {
      final result = await _ai.providerTest(provider.id);
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('${t.aiTest}: ${result.message}'),
          backgroundColor: result.ok
              ? Theme.of(context).colorScheme.primary
              : Theme.of(context).colorScheme.error,
        ),
      );
    } catch (e) {
      if (!mounted) return;
      setState(() => _error = aiErrorMessage(e));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _delete(ProviderInfo provider) async {
    try {
      await _ai.providerDelete(provider.id);
      if (!mounted) return;
      setState(
        () =>
            _providers = _providers.where((p) => p.id != provider.id).toList(),
      );
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text(t.aiProviderDeleted)));
    } catch (e) {
      if (!mounted) return;
      setState(() => _error = aiErrorMessage(e));
    }
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final tt = Theme.of(context).textTheme;
    return ListView(
      padding: const EdgeInsets.all(16),
      children: [
        if (widget.showTitle) ...[
          Row(
            children: [
              Text(t.aiSettings, style: tt.titleMedium),
              const Spacer(),
              IconButton(
                tooltip: t.aiRefresh,
                onPressed: _busy ? null : _refresh,
                icon: const Icon(Icons.refresh),
              ),
            ],
          ),
          const SizedBox(height: 8),
        ],
        if (_busy) const LinearProgressIndicator(),
        if (_error != null)
          Padding(
            padding: const EdgeInsets.only(bottom: 12),
            child: Text(_error!, style: TextStyle(color: cs.error)),
          ),
        Card(
          child: Padding(
            padding: const EdgeInsets.all(14),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Text(t.aiRuntime, style: tt.titleMedium),
                    const SizedBox(width: 10),
                    Text(
                      _status?.state ?? '',
                      style: TextStyle(
                        color: _status?.state == 'ready'
                            ? cs.primary
                            : cs.error,
                      ),
                    ),
                    const Spacer(),
                    OutlinedButton.icon(
                      onPressed: _busy ? null : _diagnose,
                      icon: const Icon(Icons.medical_information_outlined),
                      label: Text(t.aiDiagnose),
                    ),
                    const SizedBox(width: 8),
                    OutlinedButton.icon(
                      onPressed: _busy ? null : _restart,
                      icon: const Icon(Icons.restart_alt),
                      label: Text(t.aiRestartRuntime),
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                _kv(t.aiVersion, _status?.version ?? ''),
                _kv(t.aiBinary, _status?.bin ?? ''),
                if ((_status?.error ?? '').isNotEmpty)
                  _kv(t.aiError, _status!.error),
              ],
            ),
          ),
        ),
        if (_policy != null)
          Card(
            child: Padding(
              padding: const EdgeInsets.all(14),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Text(t.aiPermissions, style: tt.titleMedium),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          t.aiPermHint,
                          style: tt.bodySmall?.copyWith(color: cs.outline),
                        ),
                      ),
                      FilledButton(
                        onPressed: _busy
                            ? null
                            : () => _savePermissions(_policy!),
                        child: Text(t.save),
                      ),
                    ],
                  ),
                  const SizedBox(height: 8),
                  _permRow(
                    t.aiPermEdit,
                    _policy!.edit,
                    (value) =>
                        setState(() => _policy = _copyPolicy(edit: value)),
                  ),
                  _permRow(
                    t.aiPermShell,
                    _policy!.shell,
                    (value) =>
                        setState(() => _policy = _copyPolicy(shell: value)),
                  ),
                  _permRow(
                    t.aiPermExternal,
                    _policy!.externalDirectory,
                    (value) => setState(
                      () => _policy = _copyPolicy(externalDirectory: value),
                    ),
                  ),
                  _permRow(
                    t.aiPermReadEnv,
                    _policy!.readEnv,
                    (value) =>
                        setState(() => _policy = _copyPolicy(readEnv: value)),
                  ),
                ],
              ),
            ),
          ),
        Padding(
          padding: const EdgeInsets.fromLTRB(4, 20, 4, 8),
          child: Row(
            children: [
              Text(t.aiProviders, style: tt.titleMedium),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  t.aiRestartHint,
                  style: tt.bodySmall?.copyWith(color: cs.outline),
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              const SizedBox(width: 8),
              FilledButton.icon(
                onPressed: _busy ? null : () => _edit(),
                icon: const Icon(Icons.add),
                label: Text(t.aiAddProvider),
              ),
            ],
          ),
        ),
        if (_providers.isEmpty)
          Padding(
            padding: const EdgeInsets.all(24),
            child: Center(child: Text(t.aiNoProviders)),
          )
        else
          for (final provider in _providers)
            Card(
              child: ListTile(
                leading: const Icon(Icons.hub_outlined),
                title: Text(
                  provider.name.isEmpty ? provider.id : provider.name,
                ),
                subtitle: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(provider.baseUrl),
                    const SizedBox(height: 2),
                    Text(
                      '${provider.id} · ${provider.models.length} ${t.aiModels} · '
                      '${provider.hasKey ? t.aiProviderHasKey : t.aiProviderNoKey}',
                    ),
                  ],
                ),
                isThreeLine: true,
                trailing: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    IconButton(
                      tooltip: t.aiTest,
                      onPressed: _busy ? null : () => _test(provider),
                      icon: const Icon(Icons.wifi_tethering),
                    ),
                    IconButton(
                      tooltip: t.aiEditProvider,
                      onPressed: _busy ? null : () => _edit(provider),
                      icon: const Icon(Icons.edit_outlined),
                    ),
                    IconButton(
                      tooltip: t.aiDelete,
                      onPressed: _busy ? null : () => _delete(provider),
                      icon: const Icon(Icons.delete_outline),
                    ),
                  ],
                ),
              ),
            ),
      ],
    );
  }

  PermissionPolicy _copyPolicy({
    String? edit,
    String? shell,
    String? externalDirectory,
    String? readEnv,
  }) {
    final base = _policy ?? PermissionPolicy.create();
    return PermissionPolicy.create()
      ..edit = edit ?? base.edit
      ..shell = shell ?? base.shell
      ..externalDirectory = externalDirectory ?? base.externalDirectory
      ..readEnv = readEnv ?? base.readEnv;
  }

  String _permLabel(String value) {
    return switch (value) {
      'allow' => t.aiPermAllow,
      'deny' => t.aiPermDeny,
      _ => t.aiPermAsk,
    };
  }

  Widget _permRow(String label, String value, ValueChanged<String> onChanged) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 2),
      child: Row(
        children: [
          SizedBox(width: 160, child: Text(label)),
          DropdownButton<String>(
            value: const {'allow', 'ask', 'deny'}.contains(value)
                ? value
                : 'ask',
            items: [
              for (final effect in const ['allow', 'ask', 'deny'])
                DropdownMenuItem(
                  value: effect,
                  child: Text(_permLabel(effect)),
                ),
            ],
            onChanged: (next) {
              if (next != null) onChanged(next);
            },
          ),
        ],
      ),
    );
  }

  Widget _kv(String key, String value) {
    return Padding(
      padding: const EdgeInsets.only(top: 2),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(width: 96, child: Text(key)),
          Expanded(child: SelectableText(value)),
        ],
      ),
    );
  }
}

/// Route wrapper retained for mobile and deep links.
class AiSettingsPage extends StatelessWidget {
  const AiSettingsPage({super.key});

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: Text(t.aiSettings)),
      body: const AiSettingsContent(showTitle: false),
    );
  }
}
