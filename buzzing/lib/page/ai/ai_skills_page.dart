import 'package:buzzing/i18n/strings.g.dart';
import 'package:buzzing/models/idl/ai_local.pb.dart';
import 'package:buzzing/provider/ai_provider.dart';
import 'package:buzzing/service/ai_error.dart';
import 'package:buzzing/service/ai_service.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

/// Workspace-local Skills under `.opencode/skills/<id>/SKILL.md`.
class AiSkillsPage extends ConsumerStatefulWidget {
  const AiSkillsPage({super.key, required this.workspace});

  final String workspace;

  @override
  ConsumerState<AiSkillsPage> createState() => _AiSkillsPageState();
}

class _AiSkillsPageState extends ConsumerState<AiSkillsPage> {
  late final AiService _ai;
  List<SkillInfo> _skills = const [];
  String _scope = 'workspace';
  bool _busy = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    _ai = ref.read(aiServiceProvider);
    _refresh();
  }

  Future<void> _refresh() async {
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final skills = await _ai.skillList(widget.workspace, scope: _scope);
      if (!mounted) return;
      setState(() => _skills = skills.skills);
    } catch (e) {
      if (!mounted) return;
      setState(() => _error = aiErrorMessage(e));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _edit([SkillInfo? skill]) async {
    final id = TextEditingController(text: skill?.id ?? '');
    final name = TextEditingController(text: skill?.name ?? '');
    final description = TextEditingController(text: skill?.description ?? '');
    final content = TextEditingController(text: skill?.content ?? '');
    final saved = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text(skill == null ? t.aiAddSkill : t.aiEditSkill),
        content: SizedBox(
          width: 560,
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                TextField(
                  controller: id,
                  enabled: skill == null,
                  decoration: InputDecoration(
                    labelText: t.aiSkillId,
                    hintText: t.aiSkillIdHint,
                    border: const OutlineInputBorder(),
                  ),
                ),
                const SizedBox(height: 10),
                TextField(
                  controller: name,
                  decoration: InputDecoration(
                    labelText: t.aiSkillName,
                    border: const OutlineInputBorder(),
                  ),
                ),
                const SizedBox(height: 10),
                TextField(
                  controller: description,
                  decoration: InputDecoration(
                    labelText: t.aiSkillDescription,
                    border: const OutlineInputBorder(),
                  ),
                ),
                const SizedBox(height: 10),
                TextField(
                  controller: content,
                  minLines: 8,
                  maxLines: 16,
                  decoration: InputDecoration(
                    labelText: t.aiSkillContent,
                    hintText: t.aiSkillContentHint,
                    border: const OutlineInputBorder(),
                    alignLabelWithHint: true,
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
                final wasEnabled = skill?.enabled ?? true;
                await _ai.skillAdd(
                  workspacePath: widget.workspace,
                  id: id.text.trim(),
                  name: name.text.trim(),
                  description: description.text.trim(),
                  content: content.text,
                  scope: _scope,
                );
                // Editing keeps the previous enabled state.
                if (!wasEnabled) {
                  await _ai.skillSetEnabled(
                    widget.workspace,
                    id.text.trim(),
                    false,
                    scope: _scope,
                  );
                }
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
    description.dispose();
    content.dispose();
    if (saved == true) {
      await _refresh();
      if (!mounted) return;
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text(t.aiSkillSaved)));
    }
  }

  Future<void> _toggle(SkillInfo skill, bool enabled) async {
    try {
      final updated = await _ai.skillSetEnabled(
        widget.workspace,
        skill.id,
        enabled,
        scope: _scope,
      );
      if (!mounted) return;
      setState(
        () => _skills = [
          for (final item in _skills)
            if (item.id == updated.id) updated else item,
        ],
      );
    } catch (e) {
      if (!mounted) return;
      setState(() => _error = aiErrorMessage(e));
    }
  }

  Future<void> _delete(SkillInfo skill) async {
    try {
      await _ai.skillRemove(widget.workspace, skill.id, scope: _scope);
      if (!mounted) return;
      setState(() => _skills = _skills.where((s) => s.id != skill.id).toList());
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text(t.aiSkillDeleted)));
    } catch (e) {
      if (!mounted) return;
      setState(() => _error = aiErrorMessage(e));
    }
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Scaffold(
      appBar: AppBar(
        title: Text(t.aiSkills),
        actions: [
          IconButton(
            tooltip: t.aiRefresh,
            onPressed: _busy ? null : _refresh,
            icon: const Icon(Icons.refresh),
          ),
          IconButton(
            tooltip: t.aiAddSkill,
            onPressed: _busy ? null : () => _edit(),
            icon: const Icon(Icons.add),
          ),
        ],
      ),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          if (_busy) const LinearProgressIndicator(),
          if (_error != null)
            Padding(
              padding: const EdgeInsets.only(bottom: 12),
              child: Text(_error!, style: TextStyle(color: cs.error)),
            ),
          SegmentedButton<String>(
            segments: [
              ButtonSegment(
                value: 'workspace',
                label: Text(t.aiSkillScopeWorkspace),
                icon: const Icon(Icons.folder_outlined),
              ),
              ButtonSegment(
                value: 'global',
                label: Text(t.aiSkillScopeGlobal),
                icon: const Icon(Icons.public),
              ),
            ],
            selected: {_scope},
            showSelectedIcon: false,
            onSelectionChanged: (selection) {
              setState(() => _scope = selection.first);
              _refresh();
            },
          ),
          const SizedBox(height: 8),
          if (_scope == 'workspace')
            Text(
              widget.workspace,
              style: Theme.of(context).textTheme.bodySmall,
            ),
          const SizedBox(height: 12),
          if (_skills.isEmpty)
            Padding(
              padding: const EdgeInsets.all(24),
              child: Center(child: Text(t.aiNoSkills)),
            )
          else
            for (final skill in _skills)
              Card(
                child: ListTile(
                  leading: const Icon(Icons.extension_outlined),
                  title: Text(skill.name.isEmpty ? skill.id : skill.name),
                  subtitle: Text(
                    '${skill.id} · ${skill.description}',
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                  ),
                  trailing: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Switch(
                        value: skill.enabled,
                        onChanged: _busy
                            ? null
                            : (value) => _toggle(skill, value),
                      ),
                      IconButton(
                        tooltip: t.aiEditSkill,
                        onPressed: _busy ? null : () => _edit(skill),
                        icon: const Icon(Icons.edit_outlined),
                      ),
                      IconButton(
                        tooltip: t.aiDelete,
                        onPressed: _busy ? null : () => _delete(skill),
                        icon: const Icon(Icons.delete_outline),
                      ),
                    ],
                  ),
                ),
              ),
        ],
      ),
    );
  }
}
