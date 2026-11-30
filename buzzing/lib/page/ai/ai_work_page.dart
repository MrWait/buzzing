import 'dart:async';

import 'package:buzzing/i18n/strings.g.dart';
import 'package:buzzing/models/idl/ai_local.pb.dart';
import 'package:buzzing/page/ai/ai_chat_view.dart';
import 'package:buzzing/page/ai/ai_new_task_view.dart';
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

/// Desktop AI workspace: grouped session sidebar + chat pane.
class AiWorkPage extends ConsumerStatefulWidget {
  const AiWorkPage({super.key, this.showNavigation = true});

  final bool showNavigation;

  @override
  ConsumerState<AiWorkPage> createState() => _AiWorkPageState();
}

class _AiWorkPageState extends ConsumerState<AiWorkPage> {
  late final AiService _ai;
  final _search = TextEditingController();
  Timer? _searchDebounce;

  List<WorkspaceGroup> _groups = const [];
  List<SessionSummary> _searchResults = const [];
  SessionSummary? _selected;
  RuntimeStatus? _status;
  String _groupPath = '';
  String _model = 'opencode/deepseek-v4.1-flash-free';
  String _query = '';
  String? _pendingPrompt;
  List<AttachmentRef> _pendingAttachments = const [];
  final Set<String> _collapsed = {};
  bool _sidebarHidden = false;
  bool _searchOpen = false;
  bool _busy = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    _ai = ref.read(aiServiceProvider);
    _refresh();
  }

  @override
  void dispose() {
    _searchDebounce?.cancel();
    _search.dispose();
    super.dispose();
  }

  WorkspaceGroup? get _globalGroup {
    for (final group in _groups) {
      if (group.workspace.kind == 'global') return group;
    }
    return _groups.isEmpty ? null : _groups.first;
  }

  String get _globalPath => _globalGroup?.workspace.path ?? '';

  WorkspaceGroup? _groupForPath(String path) {
    for (final group in _groups) {
      if (group.workspace.path == path) return group;
    }
    return null;
  }

  String _groupName(Workspace workspace) {
    if (workspace.kind == 'global') return t.aiGlobal;
    if (workspace.name.isEmpty || workspace.name == workspace.path) {
      final parts = workspace.path.split(RegExp(r'[/\\]'));
      return parts.isEmpty ? workspace.path : parts.last;
    }
    return workspace.name;
  }

  String _groupPathForSession(SessionSummary session) {
    for (final group in _groups) {
      if (group.workspace.id == session.workspaceId) {
        return group.workspace.path;
      }
    }
    return _globalPath;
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
      final groups = (await _ai.workspaceGroups()).groups;
      final modelIds = models.models.map((m) => m.id).toList();
      final model = modelIds.isEmpty
          ? _model
          : modelIds.contains(_model)
          ? _model
          : modelIds.firstWhere(
              (id) => id.contains('deepseek-v4.1-flash-free'),
              orElse: () => modelIds.first,
            );
      var groupPath = _groupPath;
      if (_groupForPathIn(groups, groupPath) == null) {
        groupPath = _globalPathIn(groups);
      }
      SessionSummary? selected;
      if (_selected != null) {
        for (final group in groups) {
          for (final session in group.sessions) {
            if (session.id == _selected!.id) {
              selected = session;
              groupPath = group.workspace.path;
              break;
            }
          }
          if (selected != null) break;
        }
      }
      if (!mounted) return;
      setState(() {
        _status = status;
        _groups = groups;
        _model = model;
        _groupPath = groupPath;
        _selected = selected;
      });
      if (_query.isNotEmpty) {
        await _runSearch(_query);
      }
    } catch (e) {
      if (!mounted) return;
      setState(() => _error = aiErrorMessage(e));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  WorkspaceGroup? _groupForPathIn(List<WorkspaceGroup> groups, String path) {
    for (final group in groups) {
      if (group.workspace.path == path) return group;
    }
    return null;
  }

  String _globalPathIn(List<WorkspaceGroup> groups) {
    for (final group in groups) {
      if (group.workspace.kind == 'global') return group.workspace.path;
    }
    return groups.isEmpty ? '' : groups.first.workspace.path;
  }

  void _onSearchChanged(String value) {
    _searchDebounce?.cancel();
    _searchDebounce = Timer(const Duration(milliseconds: 250), () {
      _runSearch(value.trim());
    });
  }

  Future<void> _runSearch(String query) async {
    if (query.isEmpty) {
      setState(() {
        _query = '';
        _searchResults = const [];
      });
      return;
    }
    setState(() => _query = query);
    try {
      final result = await _ai.search(query);
      if (!mounted || _query != query) return;
      setState(() => _searchResults = result.sessions);
    } catch (e) {
      if (!mounted) return;
      setState(() => _error = aiErrorMessage(e));
    }
  }

  void _startNewTask() {
    setState(() {
      _selected = null;
      _groupPath = _globalPath;
      _pendingPrompt = null;
      _pendingAttachments = const [];
    });
  }

  Future<void> _selectWorkspace(String path) async {
    final next = path.trim();
    if (next.isEmpty) return;
    setState(() {
      _groupPath = next;
      _selected = null;
      _pendingPrompt = null;
      _pendingAttachments = const [];
    });
    try {
      final opened = await _ai.workspaceOpen(next);
      if (mounted && opened.path.isNotEmpty) {
        setState(() => _groupPath = opened.path);
      }
    } catch (e) {
      if (mounted) setState(() => _error = aiErrorMessage(e));
      return;
    }
    await _refresh();
  }

  Future<void> _chooseWorkspace() async {
    final path = await FilePicker.getDirectoryPath(
      dialogTitle: t.aiWorkspace,
      initialDirectory: _groupPath.isEmpty ? null : _groupPath,
    );
    if (path != null && path.isNotEmpty) {
      await _selectWorkspace(path);
    }
  }

  Future<void> _createInGroup(String groupPath) async {
    if (groupPath.isEmpty) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final session = await _ai.sessionCreate(
        workspacePath: groupPath,
        model: _model,
        mode: 'build',
      );
      if (!mounted) return;
      setState(() {
        _selected = session;
        _groupPath = groupPath;
        _pendingPrompt = null;
        _pendingAttachments = const [];
        _busy = false;
      });
      if (!isDesktop) {
        await _pushChat(session);
      } else {
        await _refresh();
      }
    } catch (e) {
      if (!mounted) return;
      setState(() => _error = aiErrorMessage(e));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _createFromDraft({
    required String workspacePath,
    required String text,
    required String model,
    required String mode,
    required List<AttachmentRef> attachments,
  }) async {
    final session = await _ai.sessionCreate(
      workspacePath: workspacePath,
      model: model,
      mode: mode,
    );
    if (!mounted) return;
    setState(() {
      _selected = session;
      _groupPath = workspacePath;
      _pendingPrompt = text;
      _pendingAttachments = attachments;
    });
    if (!isDesktop) {
      await _pushChat(
        session,
        prompt: text,
        attachments: attachments,
        model: model,
        mode: mode,
      );
    } else {
      await _refresh();
    }
  }

  Future<void> _open(SessionSummary session) async {
    final workspacePath = _groupPathForSession(session);
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      if (workspacePath.isNotEmpty) {
        await _ai.loadSession(session.id, workspacePath);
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
      _groupPath = workspacePath;
      _pendingPrompt = null;
      _pendingAttachments = const [];
      _busy = false;
    });
    if (!isDesktop) {
      await _pushChat(session);
    }
  }

  Future<void> _pushChat(
    SessionSummary session, {
    String prompt = '',
    List<AttachmentRef> attachments = const [],
    String model = '',
    String mode = '',
  }) async {
    await context.push(
      AppRoute.AI_CHAT,
      extra: {
        'sessionId': session.id,
        'workspace': _groupPathForSession(session),
        'title': session.title,
        'prompt': prompt,
        'attachments': attachments,
        'model': model,
        'mode': mode,
      },
    );
    if (mounted) await _refresh();
  }

  Future<void> _renameGroup(WorkspaceGroup group) async {
    final controller = TextEditingController(text: group.workspace.name);
    final name = await showDialog<String>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text(t.aiRenameGroup),
        content: TextField(
          controller: controller,
          autofocus: true,
          decoration: InputDecoration(
            labelText: t.aiGroupName,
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
    final trimmed = name?.trim() ?? '';
    if (trimmed.isEmpty) return;
    try {
      await _ai.workspaceRename(group.workspace.path, trimmed);
      await _refresh();
    } catch (e) {
      if (!mounted) return;
      setState(() => _error = aiErrorMessage(e));
    }
  }

  Future<void> _removeGroup(WorkspaceGroup group) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text(t.aiRemoveGroup),
        content: Text(t.aiRemoveGroupConfirm),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: Text(t.cancel),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(dialogContext, true),
            child: Text(t.aiRemoveGroup),
          ),
        ],
      ),
    );
    if (ok != true) return;
    try {
      await _ai.workspaceRemove(group.workspace.path);
      if (!mounted) return;
      setState(() {
        if (_groupPath == group.workspace.path) {
          _selected = null;
          _groupPath = _globalPath;
        }
      });
      await _refresh();
      if (!mounted) return;
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text(t.aiGroupRemoved)));
    } catch (e) {
      if (!mounted) return;
      setState(() => _error = aiErrorMessage(e));
    }
  }

  Future<void> _toggleGroupPin(WorkspaceGroup group) async {
    try {
      await _ai.workspacePin(group.workspace.path, !group.workspace.pinned);
      await _refresh();
    } catch (e) {
      if (!mounted) return;
      setState(() => _error = aiErrorMessage(e));
    }
  }

  Future<void> _revealGroup(WorkspaceGroup group) async {
    try {
      await _ai.workspaceReveal(group.workspace.path);
    } catch (e) {
      if (!mounted) return;
      setState(() => _error = aiErrorMessage(e));
    }
  }

  Future<void> _renameSession(SessionSummary session) async {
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
      await _ai.rename(session.id, trimmed);
      await _refresh();
    } catch (e) {
      if (!mounted) return;
      setState(() => _error = aiErrorMessage(e));
    }
  }

  Future<void> _toggleSessionPin(SessionSummary session) async {
    try {
      await _ai.setPinned(session.id, !session.pinned);
      await _refresh();
    } catch (e) {
      if (!mounted) return;
      setState(() => _error = aiErrorMessage(e));
    }
  }

  Future<void> _forkSession(SessionSummary session) async {
    final workspacePath = _groupPathForSession(session);
    try {
      final forked = await _ai.forkSession(session.id, workspacePath);
      if (!mounted) return;
      setState(() {
        _selected = forked;
        _groupPath = workspacePath;
        _pendingPrompt = null;
        _pendingAttachments = const [];
      });
      if (!isDesktop) {
        await _pushChat(forked);
      } else {
        await _refresh();
      }
    } catch (e) {
      if (!mounted) return;
      setState(() => _error = aiErrorMessage(e));
    }
  }

  Future<void> _exportSession(SessionSummary session) async {
    final workspacePath = _groupPathForSession(session);
    try {
      final markdown = await _ai.export(session.id, workspacePath);
      await Clipboard.setData(ClipboardData(text: markdown));
      if (!mounted) return;
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text(t.aiExportCopied)));
    } catch (e) {
      if (!mounted) return;
      setState(() => _error = aiErrorMessage(e));
    }
  }

  Future<void> _deleteSession(SessionSummary session) async {
    try {
      await _ai.delete(session.id);
      if (!mounted) return;
      if (_selected?.id == session.id) {
        setState(() => _selected = null);
      }
      await _refresh();
    } catch (e) {
      if (!mounted) return;
      setState(() => _error = aiErrorMessage(e));
    }
  }

  void _openSkills() {
    context.push(AppRoute.AI_SKILLS, extra: {'workspace': _groupPath});
  }

  @override
  Widget build(BuildContext context) {
    if (!isDesktop) {
      return Scaffold(
        appBar: AppBar(
          title: Text(t.aiWork),
          actions: [
            IconButton(
              tooltip: t.aiSearchHint,
              onPressed: () => setState(() => _searchOpen = !_searchOpen),
              icon: const Icon(Icons.search),
            ),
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

    final cs = Theme.of(context).colorScheme;
    final workspace = LayoutBuilder(
      builder: (context, constraints) {
        final width = _sidebarHidden
            ? 0.0
            : (constraints.maxWidth < 900 ? 250.0 : 290.0);
        final content = Row(
          children: [
            if (width > 0) SizedBox(width: width, child: _sidebar(context)),
            if (width > 0) VerticalDivider(width: 1, color: cs.outlineVariant),
            Expanded(child: _chatPane(context)),
          ],
        );
        return content;
      },
    );
    if (!widget.showNavigation) {
      return Scaffold(backgroundColor: cs.surface, body: workspace);
    }
    return Scaffold(
      backgroundColor: cs.surface,
      body: Row(
        children: [
          const NaviBar(),
          Expanded(child: workspace),
        ],
      ),
    );
  }

  Widget _sidebar(BuildContext context, {bool mobile = false}) {
    final cs = Theme.of(context).colorScheme;
    return Material(
      color: cs.surfaceContainerLow,
      child: Column(
        children: [
          Padding(
            padding: EdgeInsets.fromLTRB(mobile ? 16 : 14, 12, 6, 4),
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
                  key: const ValueKey('ai_search_toggle'),
                  tooltip: _searchOpen ? t.cancel : t.aiSearchHint,
                  visualDensity: VisualDensity.compact,
                  onPressed: () => setState(() {
                    _searchOpen = !_searchOpen;
                    if (!_searchOpen) {
                      _search.clear();
                      _query = '';
                      _searchResults = const [];
                    }
                  }),
                  icon: Icon(
                    _searchOpen ? Icons.close : Icons.search,
                    size: 20,
                  ),
                ),
                if (!mobile)
                  IconButton(
                    key: const ValueKey('ai_sidebar_collapse'),
                    tooltip: t.aiCollapseSidebar,
                    visualDensity: VisualDensity.compact,
                    onPressed: () => setState(() => _sidebarHidden = true),
                    icon: const Icon(Icons.chevron_left, size: 20),
                  ),
              ],
            ),
          ),
          if (_searchOpen)
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 2, 12, 6),
              child: TextField(
                key: const ValueKey('ai_search_input'),
                controller: _search,
                autofocus: true,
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
                onChanged: _onSearchChanged,
              ),
            ),
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 4, 12, 8),
            child: SizedBox(
              width: double.infinity,
              child: FilledButton.tonalIcon(
                key: const ValueKey('ai_new_task'),
                onPressed: _startNewTask,
                icon: const Icon(Icons.add, size: 18),
                label: Text(t.aiNewTask),
              ),
            ),
          ),
          if (_busy) const LinearProgressIndicator(minHeight: 2),
          if (_error != null)
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 6, 12, 0),
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      _error!,
                      style: TextStyle(color: cs.error, fontSize: 12),
                    ),
                  ),
                  TextButton(
                    key: const ValueKey('ai_retry'),
                    onPressed: _busy ? null : _refresh,
                    child: Text(t.aiRetry),
                  ),
                ],
              ),
            ),
          Expanded(
            child: _query.isNotEmpty
                ? _searchList(context)
                : (_groups.isEmpty
                      ? _emptyGroups(context)
                      : _groupList(context)),
          ),
          Divider(height: 1, color: cs.outlineVariant),
          Padding(
            padding: const EdgeInsets.fromLTRB(8, 4, 12, 8),
            child: Row(
              children: [
                IconButton(
                  tooltip: t.aiSkills,
                  visualDensity: VisualDensity.compact,
                  onPressed: _openSkills,
                  icon: const Icon(Icons.extension_outlined, size: 19),
                ),
                IconButton(
                  tooltip: t.aiChooseFolder,
                  visualDensity: VisualDensity.compact,
                  onPressed: _chooseWorkspace,
                  icon: const Icon(Icons.create_new_folder_outlined, size: 19),
                ),
                const Spacer(),
                _statusPill(context, compact: true),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _groupList(BuildContext context) {
    return ListView.builder(
      padding: const EdgeInsets.fromLTRB(6, 4, 6, 8),
      itemCount: _groups.length,
      itemBuilder: (context, index) => _groupSection(context, _groups[index]),
    );
  }

  Widget _searchList(BuildContext context) {
    if (_searchResults.isEmpty) {
      return Center(child: Text(t.aiNoSessions));
    }
    return ListView.builder(
      padding: const EdgeInsets.fromLTRB(6, 4, 6, 8),
      itemCount: _searchResults.length,
      itemBuilder: (context, index) {
        final session = _searchResults[index];
        final groupPath = _groupPathForSession(session);
        final group = _groupForPath(groupPath);
        return _sessionRow(
          context,
          session,
          groupPath,
          groupLabel: group?.workspace.kind == 'global'
              ? t.aiGlobal
              : group == null
              ? null
              : _groupName(group.workspace),
        );
      },
    );
  }

  Widget _emptyGroups(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.folder_outlined, size: 30, color: cs.outline),
            const SizedBox(height: 8),
            Text(t.aiNoGroups, style: Theme.of(context).textTheme.bodySmall),
            const SizedBox(height: 8),
            TextButton(
              onPressed: _chooseWorkspace,
              child: Text(t.aiChooseFolder),
            ),
          ],
        ),
      ),
    );
  }

  Widget _groupSection(BuildContext context, WorkspaceGroup group) {
    final cs = Theme.of(context).colorScheme;
    final workspace = group.workspace;
    final isGlobal = workspace.kind == 'global';
    final collapsed = _collapsed.contains(workspace.path);
    final selectedHere =
        _selected != null && _groupPathForSession(_selected!) == workspace.path;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Material(
          color: selectedHere
              ? cs.primary.withValues(alpha: 0.06)
              : Colors.transparent,
          borderRadius: BorderRadius.circular(8),
          child: InkWell(
            borderRadius: BorderRadius.circular(8),
            onTap: () {
              setState(() {
                if (collapsed) {
                  _collapsed.remove(workspace.path);
                } else {
                  _collapsed.add(workspace.path);
                }
              });
            },
            child: Padding(
              padding: const EdgeInsets.fromLTRB(4, 5, 2, 5),
              child: Row(
                children: [
                  Icon(
                    collapsed ? Icons.chevron_right : Icons.expand_more,
                    size: 18,
                    color: cs.onSurfaceVariant,
                  ),
                  Icon(
                    isGlobal ? Icons.public : Icons.folder_outlined,
                    size: 17,
                    color: cs.primary,
                  ),
                  const SizedBox(width: 7),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          _groupName(workspace),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: Theme.of(context).textTheme.titleSmall,
                        ),
                        if (!isGlobal)
                          Text(
                            workspace.path,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: Theme.of(context).textTheme.labelSmall,
                          ),
                      ],
                    ),
                  ),
                  IconButton(
                    key: ValueKey('ai_group_add_${workspace.path}'),
                    tooltip: t.aiNewSession,
                    visualDensity: VisualDensity.compact,
                    onPressed: () => _createInGroup(workspace.path),
                    icon: const Icon(Icons.add, size: 18),
                  ),
                  if (!isGlobal)
                    PopupMenuButton<String>(
                      key: ValueKey('ai_group_menu_${workspace.path}'),
                      icon: const Icon(Icons.more_horiz, size: 18),
                      padding: EdgeInsets.zero,
                      onSelected: (action) {
                        switch (action) {
                          case 'pin':
                            _toggleGroupPin(group);
                          case 'reveal':
                            _revealGroup(group);
                          case 'rename':
                            _renameGroup(group);
                          case 'remove':
                            _removeGroup(group);
                        }
                      },
                      itemBuilder: (menuContext) => [
                        PopupMenuItem(
                          value: 'pin',
                          child: ListTile(
                            dense: true,
                            leading: Icon(
                              workspace.pinned
                                  ? Icons.push_pin
                                  : Icons.push_pin_outlined,
                              size: 18,
                            ),
                            title: Text(workspace.pinned ? t.aiUnpin : t.aiPin),
                          ),
                        ),
                        PopupMenuItem(
                          value: 'reveal',
                          child: ListTile(
                            dense: true,
                            leading: const Icon(Icons.folder_open, size: 18),
                            title: Text(t.aiOpenFolder),
                          ),
                        ),
                        PopupMenuItem(
                          value: 'rename',
                          child: ListTile(
                            dense: true,
                            leading: const Icon(Icons.edit_outlined, size: 18),
                            title: Text(t.aiRenameGroup),
                          ),
                        ),
                        PopupMenuItem(
                          value: 'remove',
                          child: ListTile(
                            dense: true,
                            leading: const Icon(
                              Icons.remove_circle_outline,
                              size: 18,
                            ),
                            title: Text(t.aiRemoveGroup),
                          ),
                        ),
                      ],
                    ),
                ],
              ),
            ),
          ),
        ),
        if (!collapsed)
          for (final session in group.sessions)
            _sessionRow(context, session, workspace.path, indented: true),
      ],
    );
  }

  Widget _sessionRow(
    BuildContext context,
    SessionSummary session,
    String groupPath, {
    bool indented = false,
    String? groupLabel,
  }) {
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
      padding: EdgeInsets.only(left: indented ? 28 : 4, right: 2, bottom: 1),
      child: Material(
        key: ValueKey('ai_session_${session.id}'),
        color: selected
            ? cs.primary.withValues(alpha: 0.10)
            : Colors.transparent,
        borderRadius: BorderRadius.circular(8),
        child: InkWell(
          borderRadius: BorderRadius.circular(8),
          onTap: () => _open(session),
          child: Padding(
            padding: const EdgeInsets.fromLTRB(8, 7, 0, 7),
            child: Row(
              children: [
                Icon(
                  session.pinned ? Icons.push_pin : Icons.chat_bubble_outline,
                  size: 15,
                  color: selected ? cs.primary : cs.onSurfaceVariant,
                ),
                const SizedBox(width: 8),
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
                      const SizedBox(height: 1),
                      Row(
                        children: [
                          Container(
                            width: 5,
                            height: 5,
                            decoration: BoxDecoration(
                              color: statusColor,
                              shape: BoxShape.circle,
                            ),
                          ),
                          const SizedBox(width: 4),
                          Flexible(
                            child: Text(
                              groupLabel ?? session.model.split('/').last,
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
                  icon: const Icon(Icons.more_horiz, size: 17),
                  padding: EdgeInsets.zero,
                  onSelected: (action) {
                    switch (action) {
                      case 'pin':
                        _toggleSessionPin(session);
                      case 'rename':
                        _renameSession(session);
                      case 'fork':
                        _forkSession(session);
                      case 'export':
                        _exportSession(session);
                      case 'delete':
                        _deleteSession(session);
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
      final view = AiNewTaskView(
        ai: _ai,
        groups: _groups,
        selectedGroupPath: _groupPath,
        onGroupChanged: (path) => setState(() {
          _groupPath = path;
        }),
        onCreate: _createFromDraft,
      );
      if (!_sidebarHidden) return view;
      return Stack(
        children: [
          view,
          Positioned(
            top: 6,
            left: 8,
            child: IconButton.filledTonal(
              key: const ValueKey('ai_sidebar_expand'),
              tooltip: t.aiExpandSidebar,
              onPressed: () => setState(() => _sidebarHidden = false),
              icon: const Icon(Icons.menu_open, size: 20),
            ),
          ),
        ],
      );
    }
    return AiChatView(
      key: ValueKey(selected.id),
      sessionId: selected.id,
      workspace: _groupPathForSession(selected),
      title: selected.title,
      initialPrompt: _pendingPrompt ?? '',
      initialAttachments: _pendingAttachments,
      onExpandSidebar: _sidebarHidden
          ? () => setState(() => _sidebarHidden = false)
          : null,
      onInspectorOpened: () {
        final width = MediaQuery.sizeOf(context).width;
        if (width < 1100) {
          setState(() => _sidebarHidden = true);
        }
      },
      onSessionChanged: () {
        setState(() {
          _pendingPrompt = null;
          _pendingAttachments = const [];
        });
        _refresh();
      },
      onSessionOpened: (forked) {
        setState(() {
          _selected = forked;
          _groupPath = _groupPathForSession(forked);
          _pendingPrompt = null;
          _pendingAttachments = const [];
        });
        _refresh();
      },
    );
  }

  Widget _statusPill(BuildContext context, {bool compact = false}) {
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
          if (!compact) ...[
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
        ],
      ),
    );
  }
}
