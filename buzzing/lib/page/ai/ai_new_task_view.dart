import 'dart:io';

import 'package:buzzing/i18n/strings.g.dart';
import 'package:buzzing/models/idl/ai_local.pb.dart';
import 'package:buzzing/page/ai/ai_file_browser.dart';
import 'package:buzzing/service/ai_error.dart';
import 'package:buzzing/service/ai_service.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';

typedef AiCreateTask = Future<void> Function({
  required String workspacePath,
  required String text,
  required String model,
  required String mode,
  required List<AttachmentRef> attachments,
});

class AiNewTaskView extends StatefulWidget {
  const AiNewTaskView({
    super.key,
    required this.ai,
    required this.groups,
    required this.selectedGroupPath,
    required this.onGroupChanged,
    required this.onCreate,
  });

  final AiService ai;
  final List<WorkspaceGroup> groups;
  final String selectedGroupPath;
  final ValueChanged<String> onGroupChanged;
  final AiCreateTask onCreate;

  @override
  State<AiNewTaskView> createState() => _AiNewTaskViewState();
}

class _AiNewTaskViewState extends State<AiNewTaskView> {
  final _input = TextEditingController();
  final _attachments = <AttachmentRef>[];
  List<String> _models = const [];
  String _model = '';
  String _mode = 'build';
  String _injectedLabel = '';
  String _injectedContext = '';
  AttachmentRef? _injectedAttachment;
  bool _busy = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    _loadModels();
  }

  @override
  void didUpdateWidget(covariant AiNewTaskView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.selectedGroupPath != widget.selectedGroupPath) {
      _injectedLabel = '';
      _injectedContext = '';
      if (_injectedAttachment != null) {
        _attachments.remove(_injectedAttachment);
        _injectedAttachment = null;
      }
    }
  }

  @override
  void dispose() {
    _input.dispose();
    super.dispose();
  }

  Future<void> _loadModels() async {
    try {
      final models = await widget.ai.modelList();
      if (!mounted) return;
      setState(() {
        _models = models.models.map((m) => m.id).toList();
        if (_models.isNotEmpty) {
          _model = _models.firstWhere(
            (id) => id.contains('deepseek-v4.1-flash-free'),
            orElse: () => _models.first,
          );
        }
      });
    } catch (_) {}
  }

  Future<void> _selectTemplate(_TaskTemplate template) async {
    setState(() {
      _mode = template.mode;
      _injectedLabel = '';
      _injectedContext = '';
      if (_injectedAttachment != null) {
        _attachments.remove(_injectedAttachment);
        _injectedAttachment = null;
      }
      _error = null;
    });
    _input.text = template.prompt;
    _input.selection = TextSelection.collapsed(offset: _input.text.length);
    switch (template.context) {
      case _TaskContext.tree:
        try {
          final tree = await widget.ai.fsTree(widget.selectedGroupPath);
          if (!mounted || _input.text != template.prompt) return;
          final lines = tree.entries
              .take(200)
              .map((entry) => '${'  ' * (entry.depth - 1)}${entry.path}')
              .join('\n');
          setState(() {
            _injectedContext = lines;
            _injectedLabel = t.aiInjectedTree;
          });
        } catch (e) {
          if (!mounted) return;
          setState(() => _error = aiErrorMessage(e));
        }
      case _TaskContext.readme:
        try {
          final root = await widget.ai.fsList(widget.selectedGroupPath, '');
          for (final entry in root.entries) {
            if (!entry.isDir && entry.name.toLowerCase() == 'readme.md') {
              final attachment = await widget.ai.attach(entry.path);
              if (!mounted || _input.text != template.prompt) return;
              setState(() {
                _attachments.add(attachment);
                _injectedAttachment = attachment;
                _injectedLabel = t.aiInjectedReadme;
              });
              break;
            }
          }
        } catch (e) {
          if (!mounted) return;
          setState(() => _error = aiErrorMessage(e));
        }
      case _TaskContext.none:
        break;
    }
  }

  void _clearInjection() {
    setState(() {
      _injectedLabel = '';
      _injectedContext = '';
      if (_injectedAttachment != null) {
        _attachments.remove(_injectedAttachment);
        _injectedAttachment = null;
      }
    });
  }

  Future<void> _pickFiles() async {
    try {
      final result = await FilePicker.pickFiles(allowMultiple: true);
      if (result == null) return;
      for (final file in result.files) {
        final path = file.path;
        if (path == null || path.isEmpty) continue;
        final attachment = await widget.ai.attach(path);
        if (!mounted) return;
        setState(() => _attachments.add(attachment));
      }
    } catch (e) {
      if (!mounted) return;
      setState(() => _error = aiErrorMessage(e));
    }
  }

  Future<void> _pickWorkspaceFile() async {
    final attachment = await showDialog<AttachmentRef>(
      context: context,
      builder: (dialogContext) => AiFileBrowserDialog(
        ai: widget.ai,
        workspace: widget.selectedGroupPath,
      ),
    );
    if (attachment == null || !mounted) return;
    setState(() => _attachments.add(attachment));
  }

  Future<void> _send() async {
    final text = _input.text.trim();
    if (text.isEmpty || _busy) return;
    final prompt = _injectedContext.isEmpty
        ? text
        : '$text\n\n项目结构：\n```\n$_injectedContext\n```';
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await widget.onCreate(
        workspacePath: widget.selectedGroupPath,
        text: prompt,
        model: _model,
        mode: _mode,
        attachments: List<AttachmentRef>.from(_attachments),
      );
      if (!mounted) return;
      _input.clear();
      _attachments.clear();
    } catch (e) {
      if (!mounted) return;
      setState(() => _error = aiErrorMessage(e));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final tt = Theme.of(context).textTheme;
    return Center(
      child: SingleChildScrollView(
        padding: const EdgeInsets.symmetric(horizontal: 28, vertical: 24),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 760),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              const SizedBox(height: 20),
              Text(
                t.aiNewTaskTitle,
                textAlign: TextAlign.center,
                style: tt.headlineMedium,
              ),
              const SizedBox(height: 22),
              Wrap(
                alignment: WrapAlignment.center,
                spacing: 8,
                runSpacing: 8,
                children: [
                  for (final template in _templates)
                    ChoiceChip(
                      label: Text(template.label),
                      selected:
                          _mode == template.mode &&
                          _input.text == template.prompt,
                      onSelected: (_) => _selectTemplate(template),
                    ),
                ],
              ),
              const SizedBox(height: 16),
              Container(
                padding: const EdgeInsets.fromLTRB(14, 10, 10, 10),
                decoration: BoxDecoration(
                  color: cs.surfaceContainerLow,
                  borderRadius: BorderRadius.circular(18),
                  border: Border.all(color: cs.outlineVariant),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    if (_injectedLabel.isNotEmpty)
                      Align(
                        alignment: Alignment.centerLeft,
                        child: InputChip(
                          avatar: const Icon(Icons.auto_awesome, size: 16),
                          label: Text(_injectedLabel),
                          onDeleted: _clearInjection,
                        ),
                      ),
                    if (_attachments.isNotEmpty)
                      Wrap(
                        spacing: 6,
                        runSpacing: 6,
                        children: [
                          for (final attachment in _attachments)
                            InputChip(
                              avatar: const Icon(
                                Icons.insert_drive_file,
                                size: 16,
                              ),
                              label: Text(
                                attachment.path
                                    .split(Platform.pathSeparator)
                                    .last,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                              ),
                              tooltip: attachment.path,
                              onDeleted: () => setState(
                                () => _attachments.remove(attachment),
                              ),
                            ),
                        ],
                      ),
                    TextField(
                      key: const ValueKey('ai_new_task_input'),
                      controller: _input,
                      minLines: 4,
                      maxLines: 10,
                      decoration: InputDecoration(
                        hintText: t.aiNewTaskHint,
                        border: InputBorder.none,
                        isDense: true,
                      ),
                    ),
                    const SizedBox(height: 8),
                    Row(
                      children: [
                        IconButton(
                          key: const ValueKey('ai_new_task_attach'),
                          tooltip: t.aiAttach,
                          onPressed: _busy ? null : _pickFiles,
                          icon: const Icon(Icons.add),
                        ),
                        IconButton(
                          tooltip: t.aiFiles,
                          onPressed: _busy ? null : _pickWorkspaceFile,
                          icon: const Icon(Icons.folder_open, size: 20),
                        ),
                        const Spacer(),
                        Icon(
                          Icons.memory,
                          size: 15,
                          color: cs.onSurfaceVariant,
                        ),
                        const SizedBox(width: 6),
                        ConstrainedBox(
                          constraints: const BoxConstraints(maxWidth: 220),
                          child: DropdownButtonHideUnderline(
                            child: DropdownButton<String>(
                              value: _models.contains(_model) ? _model : null,
                              hint: Text(
                                _model.isEmpty ? t.aiModel : _model,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                              ),
                              isDense: true,
                              isExpanded: true,
                              style: tt.bodySmall?.copyWith(
                                color: cs.onSurface,
                              ),
                              items: [
                                for (final model in _models)
                                  DropdownMenuItem(
                                    value: model,
                                    child: Text(
                                      model,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                    ),
                                  ),
                              ],
                              onChanged: _busy
                                  ? null
                                  : (value) {
                                      if (value != null) {
                                        setState(() => _model = value);
                                      }
                                    },
                            ),
                          ),
                        ),
                        const SizedBox(width: 6),
                        IconButton.filled(
                          key: const ValueKey('ai_new_task_send'),
                          onPressed: _busy ? null : _send,
                          tooltip: t.aiSend,
                          icon: _busy
                              ? const SizedBox(
                                  width: 18,
                                  height: 18,
                                  child: CircularProgressIndicator(
                                    strokeWidth: 2,
                                  ),
                                )
                              : const Icon(Icons.send),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 10),
              Row(
                children: [
                  PopupMenuButton<String>(
                    key: const ValueKey('ai_group_selector'),
                    tooltip: t.aiSelectGroup,
                    onSelected: widget.onGroupChanged,
                    itemBuilder: (menuContext) => [
                      for (final group in widget.groups)
                        PopupMenuItem(
                          value: group.workspace.path,
                          child: ListTile(
                            dense: true,
                            leading: Icon(
                              group.workspace.kind == 'global'
                                  ? Icons.public
                                  : Icons.folder_outlined,
                              size: 18,
                            ),
                            title: Text(
                              _groupName(group.workspace),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            ),
                            subtitle: Text(
                              group.workspace.path,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                        ),
                    ],
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(
                          _selectedGroup?.kind == 'global'
                              ? Icons.public
                              : Icons.folder_outlined,
                          size: 16,
                          color: cs.onSurfaceVariant,
                        ),
                        const SizedBox(width: 6),
                        Text(_groupLabel, style: tt.bodySmall),
                        const SizedBox(width: 2),
                        const Icon(Icons.expand_more, size: 16),
                      ],
                    ),
                  ),
                  const SizedBox(width: 14),
                  Icon(
                    Icons.lock_outline,
                    size: 15,
                    color: cs.onSurfaceVariant,
                  ),
                  const SizedBox(width: 5),
                  Flexible(
                    child: Text(
                      t.aiPermissions,
                      style: tt.bodySmall,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                ],
              ),
              if (_error != null)
                Padding(
                  padding: const EdgeInsets.only(top: 8),
                  child: Text(
                    _error!,
                    style: TextStyle(color: cs.error, fontSize: 12),
                  ),
                ),
              const SizedBox(height: 16),
              Text(
                t.aiDisclaimer,
                textAlign: TextAlign.center,
                style: tt.labelSmall,
              ),
            ],
          ),
        ),
      ),
    );
  }

  Workspace? get _selectedGroup {
    for (final group in widget.groups) {
      if (group.workspace.path == widget.selectedGroupPath) {
        return group.workspace;
      }
    }
    return widget.groups.isEmpty ? null : widget.groups.first.workspace;
  }

  String _groupName(Workspace workspace) {
    if (workspace.kind == 'global') return t.aiGlobal;
    if (workspace.name.isEmpty || workspace.name == workspace.path) {
      final parts = workspace.path.split(RegExp(r'[/\\]'));
      return parts.isEmpty ? workspace.path : parts.last;
    }
    return workspace.name;
  }

  String get _groupLabel {
    final group = _selectedGroup;
    return group == null ? t.aiGlobal : _groupName(group);
  }

  List<_TaskTemplate> get _templates => [
    _TaskTemplate(
      id: 'code',
      label: t.aiTemplateCode,
      mode: 'build',
      context: _TaskContext.none,
      prompt: '请帮我实现以下需求，并在完成后说明改动和验证结果：\n\n',
    ),
    _TaskTemplate(
      id: 'analyze',
      label: t.aiTemplateAnalyze,
      mode: 'plan',
      context: _TaskContext.tree,
      prompt: '请分析这个项目的结构、技术栈和关键模块，先不要修改文件。\n\n',
    ),
    _TaskTemplate(
      id: 'doc',
      label: t.aiTemplateDoc,
      mode: 'build',
      context: _TaskContext.readme,
      prompt: '请为以下内容编写文档，包含目标、用法和示例：\n\n',
    ),
    _TaskTemplate(
      id: 'debug',
      label: t.aiTemplateDebug,
      mode: 'build',
      context: _TaskContext.none,
      prompt: '请排查以下问题，先定位原因再修改。\n\n错误信息/复现步骤：\n',
    ),
  ];
}

enum _TaskContext { none, tree, readme }

class _TaskTemplate {
  const _TaskTemplate({
    required this.id,
    required this.label,
    required this.mode,
    required this.context,
    required this.prompt,
  });

  final String id;
  final String label;
  final String mode;
  final _TaskContext context;
  final String prompt;
}
