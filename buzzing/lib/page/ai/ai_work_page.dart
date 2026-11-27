import 'dart:io';

import 'package:buzzing/i18n/strings.g.dart';
import 'package:buzzing/models/idl/ai_local.pb.dart';
import 'package:buzzing/page/ai/ai_chat_view.dart';
import 'package:buzzing/provider/ai_provider.dart';
import 'package:buzzing/res/theme.dart';
import 'package:buzzing/routes/app_routes.dart';
import 'package:buzzing/service/ai_error.dart';
import 'package:buzzing/service/ai_service.dart';
import 'package:buzzing/utils/platform.dart';
import 'package:buzzing/widget/navigate_bar.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

/// Desktop AI workspace: session sidebar + chat pane. Narrow screens fall back
/// to a session list that pushes the chat route.
class AiWorkPage extends ConsumerStatefulWidget {
  const AiWorkPage({super.key, this.showNavigation = true});

  /// Tests render the workspace without the shared NaviBar.
  final bool showNavigation;

  @override
  ConsumerState<AiWorkPage> createState() => _AiWorkPageState();
}

class _AiWorkPageState extends ConsumerState<AiWorkPage> {
  late final AiService _ai;
  final _search = TextEditingController();
  String _workspace = '';
  List<SessionSummary> _sessions = const [];
  List<Workspace> _recent = const [];
  SessionSummary? _selected;
  RuntimeStatus? _status;
  String _model = 'opencode/deepseek-v4.1-flash-free';
  bool _busy = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    _ai = ref.read(aiServiceProvider);
    _workspace = Platform.environment['HOME'] ?? '';
    _refresh();
  }

  @override
  void dispose() {
    _search.dispose();
    super.dispose();
  }

  List<SessionSummary> get _filtered {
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
          : modelIds.firstWhere(
              (id) => id.contains('deepseek-v4.1-flash-free'),
              orElse: () => modelIds.first,
            );
      if (_workspace.isNotEmpty) {
        try {
          await _ai.workspaceOpen(_workspace);
        } catch (_) {}
      }
      final sessions = _workspace.isEmpty
          ? SessionList.create()
          : await _ai.sessionList(_workspace);
      final list = sessions.sessions;
      SessionSummary? selected;
      if (_selected != null) {
        for (final session in list) {
          if (session.id == _selected!.id) {
            selected = session;
            break;
          }
        }
      }
      if (!mounted) return;
      setState(() {
        _status = status;
        _recent = recent.workspaces.take(8).toList();
        _model = defaultModel;
        _sessions = list;
        _selected = selected;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() => _error = aiErrorMessage(e));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _selectWorkspace(String path) async {
    final next = path.trim();
    if (next.isEmpty) return;
    setState(() {
      _workspace = next;
      _selected = null;
      _sessions = const [];
    });
    await _refresh();
  }

  Future<void> _chooseWorkspace() async {
    final path = await FilePicker.getDirectoryPath(
      dialogTitle: t.aiWorkspace,
      initialDirectory: _workspace.isEmpty ? null : _workspace,
    );
    if (path != null && path.isNotEmpty) {
      await _selectWorkspace(path);
    }
  }

  Future<void> _inputWorkspace() async {
    final controller = TextEditingController(text: _workspace);
    final path = await showDialog<String>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text(t.aiWorkspace),
        content: TextField(
          controller: controller,
          autofocus: true,
          decoration: InputDecoration(
            hintText: t.aiWorkspaceHint,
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
            child: Text(t.aiOpen),
          ),
        ],
      ),
    );
    controller.dispose();
    if (path != null && path.trim().isNotEmpty) {
      await _selectWorkspace(path);
    }
  }

  Future<void> _create() async {
    if (_workspace.isEmpty) {
      setState(() => _error = t.aiWorkspaceHint);
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final session = await _ai.sessionCreate(
        workspacePath: _workspace,
        model: _model,
        mode: 'build',
      );
      if (!mounted) return;
      setState(() {
        _sessions = [session, ..._sessions];
        _selected = session;
      });
      if (!isDesktop) {
        await _pushChat(session);
      }
    } catch (e) {
      if (!mounted) return;
      setState(() => _error = aiErrorMessage(e));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _open(SessionSummary session) async {
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      if (_workspace.isNotEmpty) {
        await _ai.loadSession(session.id, _workspace);
      }
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = aiErrorMessage(e);
        _busy = false;
      });
      return;
    }
    if (!mounted) return;
    setState(() {
      _selected = session;
      _busy = false;
    });
    if (!isDesktop) {
      await _pushChat(session);
    }
  }

  Future<void> _pushChat(SessionSummary session) async {
    await context.push(
      AppRoute.AI_CHAT,
      extra: {
        'sessionId': session.id,
        'workspace': _workspace,
        'title': session.title,
      },
    );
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
      setState(() {
        _sessions = [
          for (final item in _sessions)
            if (item.id == renamed.id) renamed else item,
        ];
        if (_selected?.id == renamed.id) _selected = renamed;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() => _error = aiErrorMessage(e));
    }
  }

  Future<void> _fork(SessionSummary session) async {
    if (_workspace.isEmpty) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final forked = await _ai.forkSession(session.id, _workspace);
      if (!mounted) return;
      setState(() {
        _sessions = [forked, ..._sessions];
        _selected = forked;
      });
      if (!isDesktop) await _pushChat(forked);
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
      next.sort((a, b) {
        if (a.pinned == b.pinned) return 0;
        return a.pinned ? -1 : 1;
      });
      setState(() {
        _sessions = next;
        if (_selected?.id == updated.id) _selected = updated;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() => _error = aiErrorMessage(e));
    }
  }

  Future<void> _export(SessionSummary session) async {
    if (_workspace.isEmpty) return;
    try {
      final markdown = await _ai.export(session.id, _workspace);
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
      setState(() {
        _sessions = _sessions.where((s) => s.id != session.id).toList();
        if (_selected?.id == session.id) _selected = null;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() => _error = aiErrorMessage(e));
    }
  }

  void _openSkills() {
    context.push(AppRoute.AI_SKILLS, extra: {'workspace': _workspace});
  }

  @override
  Widget build(BuildContext context) {
    if (!isDesktop) {
      return Scaffold(
        appBar: AppBar(
          title: Text(t.aiWork),
          actions: [
            IconButton(
              tooltip: t.aiSkills,
              onPressed: _openSkills,
              icon: const Icon(Icons.extension_outlined),
            ),
          ],
        ),
        body: SafeArea(child: _sidebar(context, mobile: true)),
      );
    }
    final workspace = LayoutBuilder(
      builder: (context, constraints) {
        final sidebarWidth = constraints.maxWidth < 760 ? 240.0 : 280.0;
        return Row(
          children: [
            SizedBox(width: sidebarWidth, child: _sidebar(context)),
            VerticalDivider(
              width: 1,
              color: Theme.of(context).colorScheme.outlineVariant,
            ),
            Expanded(child: _chatPane(context)),
          ],
        );
      },
    );
    if (!widget.showNavigation) return workspace;
    return Row(
      children: [
        const NaviBar(),
        Expanded(child: workspace),
      ],
    );
  }

  Widget _sidebar(BuildContext context, {bool mobile = false}) {
    final cs = Theme.of(context).colorScheme;
    final sessions = _filtered;
    return Material(
      color: cs.surfaceContainerLow,
      child: Column(
        children: [
          Padding(
            padding: EdgeInsets.fromLTRB(mobile ? 16 : 16, 14, 8, 6),
            child: Row(
              children: [
                if (!mobile)
                  Expanded(
                    child: Text(
                      t.aiWork,
                      style: Theme.of(context).textTheme.titleMedium,
                    ),
                  )
                else
                  const Spacer(),
                IconButton(
                  tooltip: t.aiRefresh,
                  visualDensity: VisualDensity.compact,
                  onPressed: _busy ? null : _refresh,
                  icon: const Icon(Icons.refresh, size: 20),
                ),
              ],
            ),
          ),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12),
            child: _workspaceSelector(context),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 10, 12, 8),
            child: SizedBox(
              width: double.infinity,
              child: FilledButton.icon(
                onPressed: _busy ? null : _create,
                icon: const Icon(Icons.add, size: 18),
                label: Text(t.aiNewSession),
              ),
            ),
          ),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12),
            child: TextField(
              controller: _search,
              decoration: InputDecoration(
                hintText: t.aiSearchHint,
                prefixIcon: const Icon(Icons.search, size: 20),
                filled: true,
                fillColor: cs.surface,
                isDense: true,
                border: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(10),
                  borderSide: BorderSide.none,
                ),
              ),
              onChanged: (_) => setState(() {}),
            ),
          ),
          if (_busy) const LinearProgressIndicator(minHeight: 2),
          if (_error != null)
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 8, 12, 0),
              child: Text(
                _error!,
                style: TextStyle(color: cs.error, fontSize: 12),
              ),
            ),
          Expanded(
            child: sessions.isEmpty
                ? _sidebarEmpty(context)
                : ListView.builder(
                    padding: const EdgeInsets.fromLTRB(8, 8, 8, 8),
                    itemCount: sessions.length,
                    itemBuilder: (context, index) =>
                        _sessionRow(context, sessions[index]),
                  ),
          ),
          Divider(height: 1, color: cs.outlineVariant),
          Padding(
            padding: const EdgeInsets.fromLTRB(8, 6, 12, 8),
            child: Row(
              children: [
                IconButton(
                  tooltip: t.aiSkills,
                  visualDensity: VisualDensity.compact,
                  onPressed: _openSkills,
                  icon: const Icon(Icons.extension_outlined, size: 19),
                ),
                const SizedBox(width: 2),
                Expanded(
                  child: Align(
                    alignment: Alignment.centerRight,
                    child: _statusPill(context),
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _workspaceSelector(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final tt = Theme.of(context).textTheme;
    final name = _workspace.split(Platform.pathSeparator).last;
    return PopupMenuButton<String>(
      tooltip: t.aiSwitchWorkspace,
      onSelected: (value) {
        if (value == '__choose') {
          _chooseWorkspace();
        } else if (value == '__input') {
          _inputWorkspace();
        } else if (value == '__refresh') {
          _refresh();
        } else {
          _selectWorkspace(value);
        }
      },
      itemBuilder: (menuContext) => [
        for (final workspace in _recent)
          PopupMenuItem(
            value: workspace.path,
            child: ListTile(
              dense: true,
              leading: const Icon(Icons.history, size: 18),
              title: Text(
                workspace.name.isEmpty ? workspace.path : workspace.name,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
              subtitle: Text(
                workspace.path,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
            ),
          ),
        if (_recent.isNotEmpty) const PopupMenuDivider(),
        PopupMenuItem(
          value: '__choose',
          child: ListTile(
            dense: true,
            leading: const Icon(Icons.folder_open, size: 18),
            title: Text(t.aiChooseFolder),
          ),
        ),
        PopupMenuItem(
          value: '__input',
          child: ListTile(
            dense: true,
            leading: const Icon(Icons.edit_outlined, size: 18),
            title: Text(t.aiInputPath),
          ),
        ),
        PopupMenuItem(
          value: '__refresh',
          child: ListTile(
            dense: true,
            leading: const Icon(Icons.refresh, size: 18),
            title: Text(t.aiRefresh),
          ),
        ),
      ],
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
        decoration: BoxDecoration(
          color: cs.surface,
          borderRadius: BorderRadius.circular(10),
        ),
        child: Row(
          children: [
            Icon(Icons.folder_open, size: 18, color: cs.primary),
            const SizedBox(width: 8),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    name.isEmpty ? t.aiWorkspace : name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: tt.titleSmall,
                  ),
                  Text(
                    _workspace,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: tt.bodySmall,
                  ),
                ],
              ),
            ),
            const Icon(Icons.expand_more, size: 18),
          ],
        ),
      ),
    );
  }

  Widget _sidebarEmpty(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.forum_outlined, size: 30, color: cs.outline),
            const SizedBox(height: 8),
            Text(
              t.aiNoSessions,
              style: Theme.of(context).textTheme.bodySmall,
              textAlign: TextAlign.center,
            ),
          ],
        ),
      ),
    );
  }

  Widget _sessionRow(BuildContext context, SessionSummary session) {
    final cs = Theme.of(context).colorScheme;
    final tt = Theme.of(context).textTheme;
    final selected = _selected?.id == session.id;
    final statusColor = switch (session.status) {
      'running' =>
        Theme.of(context).extension<BuzzingTheme>()?.warning ?? Colors.orange,
      'error' => cs.error,
      _ => Theme.of(context).extension<BuzzingTheme>()?.success ?? Colors.green,
    };
    return Padding(
      padding: const EdgeInsets.only(bottom: 2),
      child: Material(
        color: selected
            ? cs.primary.withValues(alpha: 0.08)
            : Colors.transparent,
        borderRadius: BorderRadius.circular(10),
        child: InkWell(
          borderRadius: BorderRadius.circular(10),
          onTap: () => _open(session),
          child: Padding(
            padding: const EdgeInsets.fromLTRB(10, 9, 2, 9),
            child: Row(
              children: [
                Icon(
                  session.pinned ? Icons.push_pin : Icons.chat_bubble_outline,
                  size: 17,
                  color: selected ? cs.primary : cs.onSurfaceVariant,
                ),
                const SizedBox(width: 9),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        session.title.isEmpty ? session.id : session.title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: tt.bodyMedium?.copyWith(
                          fontWeight: selected
                              ? FontWeight.w600
                              : FontWeight.w400,
                        ),
                      ),
                      const SizedBox(height: 2),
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
                              session.model.split('/').last,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: tt.labelSmall,
                            ),
                          ),
                        ],
                      ),
                    ],
                  ),
                ),
                PopupMenuButton<String>(
                  icon: const Icon(Icons.more_horiz, size: 18),
                  padding: EdgeInsets.zero,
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
                      child: Text(session.pinned ? t.aiUnpin : t.aiPin),
                    ),
                    PopupMenuItem(value: 'rename', child: Text(t.aiRename)),
                    PopupMenuItem(value: 'fork', child: Text(t.aiFork)),
                    PopupMenuItem(value: 'export', child: Text(t.aiExport)),
                    PopupMenuItem(value: 'delete', child: Text(t.aiDelete)),
                  ],
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _chatPane(BuildContext context) {
    final selected = _selected;
    if (selected == null) {
      final cs = Theme.of(context).colorScheme;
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
              Text(
                t.aiSelectSession,
                style: Theme.of(context).textTheme.titleSmall,
                textAlign: TextAlign.center,
              ),
              const SizedBox(height: 8),
              TextButton.icon(
                onPressed: _busy ? null : _create,
                icon: const Icon(Icons.add, size: 18),
                label: Text(t.aiNewSession),
              ),
            ],
          ),
        ),
      );
    }
    return AiChatView(
      key: ValueKey(selected.id),
      sessionId: selected.id,
      workspace: _workspace,
      title: selected.title,
      onSessionChanged: _refresh,
      onSessionOpened: (forked) {
        setState(() => _selected = forked);
        _refresh();
      },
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
    return Tooltip(
      message: label,
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Container(
            width: 7,
            height: 7,
            decoration: BoxDecoration(color: color, shape: BoxShape.circle),
          ),
          const SizedBox(width: 5),
          Flexible(
            child: Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: Theme.of(context).textTheme.labelSmall
                  ?.copyWith(color: color),
            ),
          ),
        ],
      ),
    );
  }
}
