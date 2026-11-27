import 'dart:io';

import 'package:buzzing/i18n/strings.g.dart';
import 'package:buzzing/models/idl/ai_local.pb.dart';
import 'package:buzzing/provider/ai_provider.dart';
import 'package:buzzing/res/theme.dart';
import 'package:buzzing/routes/app_routes.dart';
import 'package:buzzing/service/ai_error.dart';
import 'package:buzzing/service/ai_service.dart';
import 'package:buzzing/utils/platform.dart';
import 'package:buzzing/widget/navigate_bar.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

class AiPage extends ConsumerStatefulWidget {
  const AiPage({super.key});

  @override
  ConsumerState<AiPage> createState() => _AiPageState();
}

class _AiPageState extends ConsumerState<AiPage> {
  late final AiService _ai;
  final _workspace = TextEditingController();
  final _search = TextEditingController();
  RuntimeStatus? _status;
  List<SessionSummary> _sessions = const [];
  List<ModelInfo> _models = const [];
  List<Workspace> _recent = const [];
  String _model = 'opencode/deepseek-v4.1-flash-free';
  String _mode = 'build';
  bool _busy = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    _ai = ref.read(aiServiceProvider);
    _workspace.text = Platform.environment['HOME'] ?? '';
    _refresh();
  }

  @override
  void dispose() {
    _workspace.dispose();
    _search.dispose();
    super.dispose();
  }

  /// Sessions matching the local filter box. The SDK search covers all
  /// workspaces; the page filters the current list by title/id/model so it
  /// stays instant while typing.
  List<SessionSummary> get _filteredSessions {
    final query = _search.text.trim().toLowerCase();
    if (query.isEmpty) return _sessions;
    return _sessions
        .where(
          (s) =>
              s.title.toLowerCase().contains(query) ||
              s.id.toLowerCase().contains(query) ||
              s.model.toLowerCase().contains(query),
        )
        .toList();
  }

  Future<void> _refresh() async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final status = await _ai.runtimeStatus();
      final models = await _ai.modelList();
      final recent = await _ai.workspaceList();
      final modelIds = models.models.map((m) => m.id).toList();
      final defaultModel = modelIds.isEmpty
          ? _model
          : modelIds.contains(_model)
          ? _model
          : (modelIds.firstWhere(
              (id) => id.contains('deepseek-v4.1-flash-free'),
              orElse: () => modelIds.first,
            ));
      final workspace = _workspace.text.trim();
      if (workspace.isNotEmpty) {
        // Record the workspace in the recent list; failures here are not fatal.
        try {
          await _ai.workspaceOpen(workspace);
        } catch (_) {}
      }
      final sessions = workspace.isEmpty
          ? SessionList.create()
          : await _ai.sessionList(workspace);
      if (!mounted) return;
      setState(() {
        _status = status;
        _models = models.models;
        _recent = recent.workspaces.take(8).toList();
        _model = defaultModel;
        _sessions = sessions.sessions;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() => _error = aiErrorMessage(e));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _create() async {
    final workspace = _workspace.text.trim();
    if (workspace.isEmpty) {
      setState(() => _error = t.aiWorkspaceHint);
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final session = await _ai.sessionCreate(
        workspacePath: workspace,
        model: _model,
        mode: _mode,
      );
      if (!mounted) return;
      setState(() => _sessions = [..._sessions, session]);
      _open(session);
    } catch (e) {
      if (!mounted) return;
      setState(() => _error = aiErrorMessage(e));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _open(SessionSummary session) async {
    final workspace = _workspace.text.trim();
    // Restore the runtime-side session before showing history. A stale index
    // entry should surface an error instead of opening a broken chat.
    if (workspace.isNotEmpty) {
      setState(() {
        _busy = true;
        _error = null;
      });
      try {
        await _ai.loadSession(session.id, workspace);
      } catch (e) {
        if (!mounted) return;
        setState(() {
          _error = aiErrorMessage(e);
          _busy = false;
        });
        return;
      }
      if (!mounted) return;
      setState(() => _busy = false);
    }
    if (!mounted) return;
    await context.push(
      AppRoute.AI_CHAT,
      extra: {
        'sessionId': session.id,
        'workspace': workspace,
        'title': session.title,
      },
    );
    // Titles/status may have changed while chatting.
    if (mounted) await _refresh();
  }

  Future<void> _rename(SessionSummary session) async {
    final controller = TextEditingController(
      text: session.title.isEmpty ? session.id : session.title,
    );
    final title = await showDialog<String>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text(t.aiRename),
        content: TextField(
          controller: controller,
          autofocus: true,
          decoration: InputDecoration(
            labelText: t.aiSession,
            hintText: t.aiRenameHint,
            border: const OutlineInputBorder(),
          ),
          onSubmitted: (value) => Navigator.pop(dialogContext, value),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext),
            child: Text(t.cancel),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(dialogContext, controller.text),
            child: Text(t.save),
          ),
        ],
      ),
    );
    controller.dispose();
    final trimmed = title?.trim() ?? '';
    if (trimmed.isEmpty) return;
    try {
      final renamed = await _ai.rename(session.id, trimmed);
      if (!mounted) return;
      setState(
        () => _sessions = [
          for (final item in _sessions)
            if (item.id == renamed.id) renamed else item,
        ],
      );
    } catch (e) {
      if (!mounted) return;
      setState(() => _error = aiErrorMessage(e));
    }
  }

  Future<void> _fork(SessionSummary session) async {
    final workspace = _workspace.text.trim();
    if (workspace.isEmpty) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final forked = await _ai.forkSession(session.id, workspace);
      if (!mounted) return;
      setState(() => _sessions = [..._sessions, forked]);
      await _open(forked);
    } catch (e) {
      if (!mounted) return;
      setState(() => _error = aiErrorMessage(e));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _togglePin(SessionSummary session) async {
    try {
      final updated = await _ai.setPinned(session.id, !session.pinned);
      if (!mounted) return;
      final next = [
        for (final item in _sessions)
          if (item.id == updated.id) updated else item,
      ];
      // Keep pinned sessions first, otherwise preserve the server order.
      next.sort((a, b) {
        if (a.pinned == b.pinned) return 0;
        return a.pinned ? -1 : 1;
      });
      setState(() => _sessions = next);
    } catch (e) {
      if (!mounted) return;
      setState(() => _error = aiErrorMessage(e));
    }
  }

  Future<void> _export(SessionSummary session) async {
    final workspace = _workspace.text.trim();
    if (workspace.isEmpty) return;
    try {
      final markdown = await _ai.export(session.id, workspace);
      await Clipboard.setData(ClipboardData(text: markdown));
      if (!mounted) return;
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text(t.aiExportCopied)));
    } catch (e) {
      if (!mounted) return;
      setState(() => _error = aiErrorMessage(e));
    }
  }

  Future<void> _delete(SessionSummary session) async {
    try {
      await _ai.delete(session.id);
      if (!mounted) return;
      setState(
        () => _sessions = _sessions.where((s) => s.id != session.id).toList(),
      );
    } catch (e) {
      if (!mounted) return;
      setState(() => _error = aiErrorMessage(e));
    }
  }

  @override
  Widget build(BuildContext context) {
    final body = _buildBody(context);
    if (isDesktop) {
      return Row(
        children: [
          const NaviBar(),
          Expanded(child: body),
        ],
      );
    }
    return Scaffold(
      appBar: AppBar(title: Text(t.aiWork)),
      body: body,
    );
  }

  Widget _buildBody(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final tt = Theme.of(context).textTheme;
    final sessions = _filteredSessions;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 12, 16, 8),
          child: Row(
            children: [
              Text(t.aiWork, style: tt.titleLarge),
              const SizedBox(width: 12),
              _statusChip(context),
              const Spacer(),
              IconButton(
                tooltip: t.aiSkills,
                onPressed: () => context.push(
                  AppRoute.AI_SKILLS,
                  extra: {'workspace': _workspace.text.trim()},
                ),
                icon: const Icon(Icons.extension_outlined),
              ),
              IconButton(
                tooltip: t.aiSettings,
                onPressed: () => context.push(AppRoute.AI_SETTINGS),
                icon: const Icon(Icons.settings_outlined),
              ),
              IconButton(
                tooltip: t.aiRefresh,
                onPressed: _busy ? null : _refresh,
                icon: const Icon(Icons.refresh),
              ),
            ],
          ),
        ),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16),
          child: Row(
            children: [
              Expanded(
                child: TextField(
                  controller: _workspace,
                  decoration: InputDecoration(
                    labelText: t.aiWorkspace,
                    hintText: t.aiWorkspaceHint,
                    prefixIcon: const Icon(Icons.folder_open),
                    border: const OutlineInputBorder(),
                    isDense: true,
                  ),
                  onSubmitted: (_) => _refresh(),
                ),
              ),
              const SizedBox(width: 8),
              FilledButton.icon(
                onPressed: _busy ? null : _refresh,
                icon: const Icon(Icons.check),
                label: Text(t.aiOpen),
              ),
              const SizedBox(width: 8),
              FilledButton.icon(
                onPressed: _busy ? null : _create,
                icon: const Icon(Icons.add),
                label: Text(t.aiNewSession),
              ),
            ],
          ),
        ),
        if (_recent.isNotEmpty)
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 10, 16, 0),
            child: Wrap(
              spacing: 6,
              runSpacing: 6,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                Text(t.aiRecent, style: tt.bodySmall),
                for (final workspace in _recent)
                  ActionChip(
                    avatar: const Icon(Icons.history, size: 16),
                    label: Text(
                      workspace.name.isEmpty ? workspace.path : workspace.name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                    tooltip: workspace.path,
                    onPressed: () {
                      _workspace.text = workspace.path;
                      _refresh();
                    },
                  ),
              ],
            ),
          ),
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 10, 16, 0),
          child: Row(
            children: [
              const Icon(Icons.memory, size: 18),
              const SizedBox(width: 6),
              Expanded(
                child: DropdownButton<String>(
                  isExpanded: true,
                  value: _models.any((m) => m.id == _model) ? _model : null,
                  hint: Text(_model),
                  items: [
                    for (final model in _models)
                      DropdownMenuItem(
                        value: model.id,
                        child: Text(
                          model.id,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                  ],
                  onChanged: (value) {
                    if (value != null) setState(() => _model = value);
                  },
                ),
              ),
              const SizedBox(width: 12),
              Text(t.aiMode, style: tt.bodySmall),
              const SizedBox(width: 6),
              SegmentedButton<String>(
                segments: [
                  ButtonSegment(value: 'build', label: Text(t.aiModeBuild)),
                  ButtonSegment(value: 'plan', label: Text(t.aiModePlan)),
                ],
                selected: {_mode},
                showSelectedIcon: false,
                onSelectionChanged: (selection) =>
                    setState(() => _mode = selection.first),
              ),
            ],
          ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 10, 16, 0),
          child: TextField(
            controller: _search,
            decoration: InputDecoration(
              hintText: t.aiSearchHint,
              prefixIcon: const Icon(Icons.search),
              border: const OutlineInputBorder(),
              isDense: true,
            ),
            onChanged: (_) => setState(() {}),
          ),
        ),
        if (_busy) const LinearProgressIndicator(),
        if (_error != null)
          Padding(
            padding: const EdgeInsets.all(12),
            child: Text(_error!, style: TextStyle(color: cs.error)),
          ),
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 16, 16, 8),
          child: Text(
            '${t.aiSession} (${sessions.length})',
            style: tt.titleSmall,
          ),
        ),
        Expanded(
          child: sessions.isEmpty
              ? Center(child: Text(t.aiNoSessions))
              : ListView.separated(
                  padding: const EdgeInsets.symmetric(horizontal: 12),
                  itemCount: sessions.length,
                  separatorBuilder: (_, _) => const SizedBox(height: 4),
                  itemBuilder: (context, index) {
                    final session = sessions[index];
                    return Card(
                      child: ListTile(
                        leading: Icon(
                          session.pinned
                              ? Icons.push_pin
                              : Icons.chat_bubble_outline,
                        ),
                        title: Text(
                          session.title.isEmpty ? session.id : session.title,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                        subtitle: Text(
                          '${session.model} · ${session.status}',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                        trailing: PopupMenuButton<String>(
                          onSelected: (action) {
                            switch (action) {
                              case 'pin':
                                _togglePin(session);
                              case 'rename':
                                _rename(session);
                              case 'fork':
                                _fork(session);
                              case 'export':
                                _export(session);
                              case 'delete':
                                _delete(session);
                            }
                          },
                          itemBuilder: (menuContext) => [
                            PopupMenuItem(
                              value: 'pin',
                              child: ListTile(
                                leading: Icon(
                                  session.pinned
                                      ? Icons.push_pin
                                      : Icons.push_pin_outlined,
                                ),
                                title: Text(
                                  session.pinned ? t.aiUnpin : t.aiPin,
                                ),
                              ),
                            ),
                            PopupMenuItem(
                              value: 'rename',
                              child: ListTile(
                                leading: const Icon(Icons.edit_outlined),
                                title: Text(t.aiRename),
                              ),
                            ),
                            PopupMenuItem(
                              value: 'fork',
                              child: ListTile(
                                leading: const Icon(Icons.call_split),
                                title: Text(t.aiFork),
                              ),
                            ),
                            PopupMenuItem(
                              value: 'export',
                              child: ListTile(
                                leading: const Icon(Icons.copy_all_outlined),
                                title: Text(t.aiExport),
                              ),
                            ),
                            PopupMenuItem(
                              value: 'delete',
                              child: ListTile(
                                leading: const Icon(Icons.delete_outline),
                                title: Text(t.aiDelete),
                              ),
                            ),
                          ],
                        ),
                        onTap: () => _open(session),
                      ),
                    );
                  },
                ),
        ),
      ],
    );
  }

  Widget _statusChip(BuildContext context) {
    final bt = Theme.of(context).extension<BuzzingTheme>();
    final state = _status?.state ?? '';
    final ready = state == 'ready';
    final starting = state == 'starting' || state == 'not_started';
    final color = ready
        ? (bt?.success ?? Colors.green)
        : starting
        ? (bt?.warning ?? Colors.orange)
        : (Theme.of(context).colorScheme.error);
    final label = ready
        ? t.aiRuntimeReady
        : starting
        ? t.aiRuntimeStarting
        : t.aiRuntimeUnavailable;
    return Chip(
      avatar: Icon(Icons.circle, size: 10, color: color),
      label: Text(label),
      visualDensity: VisualDensity.compact,
    );
  }
}
