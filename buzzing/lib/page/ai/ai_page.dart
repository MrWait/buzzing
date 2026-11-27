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
      await _open(session);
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
    final sessions = _filteredSessions;
    return ColoredBox(
      color: cs.surface,
      child: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 980),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              _header(context),
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 4, 20, 0),
                child: _workspaceCard(context),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 14, 20, 0),
                child: _filterRow(context),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 12, 20, 0),
                child: TextField(
                  controller: _search,
                  decoration: InputDecoration(
                    hintText: t.aiSearchHint,
                    prefixIcon: const Icon(Icons.search),
                    filled: true,
                    fillColor: cs.surfaceContainerLow,
                    border: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(12),
                      borderSide: BorderSide.none,
                    ),
                    isDense: true,
                  ),
                  onChanged: (_) => setState(() {}),
                ),
              ),
              if (_busy) const LinearProgressIndicator(minHeight: 2),
              if (_error != null)
                Padding(
                  padding: const EdgeInsets.fromLTRB(20, 10, 20, 0),
                  child: _errorBanner(context, _error!),
                ),
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 18, 20, 8),
                child: Row(
                  children: [
                    Text(
                      t.aiSession,
                      style: Theme.of(context).textTheme.titleSmall,
                    ),
                    const SizedBox(width: 8),
                    _countBadge(context, sessions.length),
                    const Spacer(),
                    if (_search.text.trim().isNotEmpty)
                      Text(
                        '${sessions.length} / ${_sessions.length}',
                        style: Theme.of(context).textTheme.bodySmall,
                      ),
                  ],
                ),
              ),
              Expanded(
                child: sessions.isEmpty
                    ? _emptyState(context)
                    : ListView.separated(
                        padding: const EdgeInsets.fromLTRB(20, 0, 20, 20),
                        itemCount: sessions.length,
                        separatorBuilder: (_, _) => const SizedBox(height: 8),
                        itemBuilder: (context, index) =>
                            _sessionTile(context, sessions[index]),
                      ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _header(BuildContext context) {
    final tt = Theme.of(context).textTheme;
    return Padding(
      padding: const EdgeInsets.fromLTRB(20, 18, 12, 10),
      child: Row(
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(t.aiWork, style: tt.headlineMedium),
                const SizedBox(height: 2),
                Text(
                  t.aiSubtitle,
                  style: tt.bodySmall,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ],
            ),
          ),
          const SizedBox(width: 12),
          _statusPill(context),
          const SizedBox(width: 4),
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
    );
  }

  Widget _workspaceCard(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final tt = Theme.of(context).textTheme;
    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: cs.surfaceContainerLow,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: cs.outlineVariant),
      ),
      child: LayoutBuilder(
        builder: (context, constraints) {
          final compact = constraints.maxWidth < 620;
          final field = Row(
            children: [
              Container(
                width: 38,
                height: 38,
                decoration: BoxDecoration(
                  color: cs.primaryContainer,
                  borderRadius: BorderRadius.circular(10),
                ),
                child: Icon(
                  Icons.folder_open,
                  size: 20,
                  color: cs.onPrimaryContainer,
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: TextField(
                  controller: _workspace,
                  decoration: InputDecoration(
                    labelText: t.aiWorkspace,
                    hintText: t.aiWorkspaceHint,
                    border: InputBorder.none,
                    isDense: true,
                  ),
                  onSubmitted: (_) => _refresh(),
                ),
              ),
            ],
          );
          final actions = Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              OutlinedButton.icon(
                onPressed: _busy ? null : _refresh,
                icon: const Icon(Icons.check, size: 18),
                label: Text(t.aiOpen),
              ),
              const SizedBox(width: 8),
              FilledButton.icon(
                onPressed: _busy ? null : _create,
                icon: const Icon(Icons.add, size: 18),
                label: Text(t.aiNewSession),
              ),
            ],
          );
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (compact) ...[
                field,
                const SizedBox(height: 10),
                Align(alignment: Alignment.centerRight, child: actions),
              ] else
                Row(
                  children: [
                    Expanded(child: field),
                    const SizedBox(width: 12),
                    actions,
                  ],
                ),
              if (_recent.isNotEmpty) ...[
                const SizedBox(height: 10),
                Wrap(
                  spacing: 6,
                  runSpacing: 6,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    Text(t.aiRecent, style: tt.bodySmall),
                    for (final workspace in _recent)
                      ActionChip(
                        avatar: const Icon(Icons.history, size: 16),
                        label: Text(
                          workspace.name.isEmpty
                              ? workspace.path
                              : workspace.name,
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
              ],
            ],
          );
        },
      ),
    );
  }

  Widget _filterRow(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final tt = Theme.of(context).textTheme;
    return Row(
      children: [
        Icon(Icons.memory, size: 18, color: cs.onSurfaceVariant),
        const SizedBox(width: 6),
        Expanded(
          child: DropdownButtonHideUnderline(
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
          style: ButtonStyle(
            visualDensity: VisualDensity.compact,
            tapTargetSize: MaterialTapTargetSize.shrinkWrap,
          ),
          onSelectionChanged: (selection) =>
              setState(() => _mode = selection.first),
        ),
      ],
    );
  }

  Widget _sessionTile(BuildContext context, SessionSummary session) {
    final cs = Theme.of(context).colorScheme;
    final tt = Theme.of(context).textTheme;
    final statusColor = switch (session.status) {
      'running' =>
        Theme.of(context).extension<BuzzingTheme>()?.warning ?? Colors.orange,
      'error' => cs.error,
      _ => Theme.of(context).extension<BuzzingTheme>()?.success ?? Colors.green,
    };
    return Material(
      color: cs.surfaceContainerLow,
      borderRadius: BorderRadius.circular(14),
      child: InkWell(
        borderRadius: BorderRadius.circular(14),
        onTap: () => _open(session),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(14, 12, 6, 12),
          child: Row(
            children: [
              Container(
                width: 38,
                height: 38,
                decoration: BoxDecoration(
                  color: session.pinned
                      ? cs.primaryContainer
                      : cs.surfaceContainerHighest,
                  borderRadius: BorderRadius.circular(10),
                ),
                child: Icon(
                  session.pinned ? Icons.push_pin : Icons.chat_bubble_outline,
                  size: 19,
                  color: session.pinned
                      ? cs.onPrimaryContainer
                      : cs.onSurfaceVariant,
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      session.title.isEmpty ? session.id : session.title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: tt.titleSmall,
                    ),
                    const SizedBox(height: 4),
                    Row(
                      children: [
                        Container(
                          width: 6,
                          height: 6,
                          decoration: BoxDecoration(
                            color: statusColor,
                            shape: BoxShape.circle,
                          ),
                        ),
                        const SizedBox(width: 5),
                        Flexible(
                          child: Text(
                            session.status,
                            style: tt.bodySmall,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                        const SizedBox(width: 8),
                        Flexible(
                          child: Text(
                            session.model,
                            style: tt.bodySmall,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
              PopupMenuButton<String>(
                icon: const Icon(Icons.more_horiz),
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
                      title: Text(session.pinned ? t.aiUnpin : t.aiPin),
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
            ],
          ),
        ),
      ),
    );
  }

  Widget _emptyState(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final tt = Theme.of(context).textTheme;
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(32),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              width: 64,
              height: 64,
              decoration: BoxDecoration(
                color: cs.primaryContainer,
                shape: BoxShape.circle,
              ),
              child: Icon(
                Icons.auto_awesome,
                size: 30,
                color: cs.onPrimaryContainer,
              ),
            ),
            const SizedBox(height: 14),
            Text(t.aiNoSessions, style: tt.titleSmall),
            const SizedBox(height: 4),
            Text(
              t.aiSessionHint,
              style: tt.bodySmall,
              textAlign: TextAlign.center,
            ),
          ],
        ),
      ),
    );
  }

  Widget _errorBanner(BuildContext context, String message) {
    final cs = Theme.of(context).colorScheme;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      decoration: BoxDecoration(
        color: cs.errorContainer,
        borderRadius: BorderRadius.circular(10),
      ),
      child: Row(
        children: [
          Icon(Icons.error_outline, size: 18, color: cs.onErrorContainer),
          const SizedBox(width: 8),
          Expanded(
            child: Text(message, style: TextStyle(color: cs.onErrorContainer)),
          ),
        ],
      ),
    );
  }

  Widget _countBadge(BuildContext context, int count) {
    final cs = Theme.of(context).colorScheme;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
      decoration: BoxDecoration(
        color: cs.surfaceContainerHighest,
        borderRadius: BorderRadius.circular(20),
      ),
      child: Text('$count', style: Theme.of(context).textTheme.labelSmall),
    );
  }

  Widget _statusPill(BuildContext context) {
    final bt = Theme.of(context).extension<BuzzingTheme>();
    final state = _status?.state ?? '';
    final ready = state == 'ready';
    final starting = state == 'starting' || state == 'not_started';
    final color = ready
        ? (bt?.success ?? Colors.green)
        : starting
        ? (bt?.warning ?? Colors.orange)
        : Theme.of(context).colorScheme.error;
    final label = ready
        ? t.aiRuntimeReady
        : starting
        ? t.aiRuntimeStarting
        : t.aiRuntimeUnavailable;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.12),
        borderRadius: BorderRadius.circular(20),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Container(
            width: 7,
            height: 7,
            decoration: BoxDecoration(color: color, shape: BoxShape.circle),
          ),
          const SizedBox(width: 6),
          Text(
            label,
            style: Theme.of(context).textTheme.bodySmall
                ?.copyWith(color: color, fontWeight: FontWeight.w500),
          ),
        ],
      ),
    );
  }
}
