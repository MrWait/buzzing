import 'dart:io';

import 'package:buzzing/i18n/strings.g.dart';
import 'package:buzzing/models/idl/ai_local.pb.dart';
import 'package:buzzing/provider/sdk_provider.dart';
import 'package:buzzing/res/theme.dart';
import 'package:buzzing/routes/app_routes.dart';
import 'package:buzzing/service/ai_service.dart';
import 'package:buzzing/utils/platform.dart';
import 'package:buzzing/widget/navigate_bar.dart';
import 'package:flutter/material.dart';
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
  RuntimeStatus? _status;
  List<SessionSummary> _sessions = const [];
  String _model = 'opencode/deepseek-v4.1-flash-free';
  bool _busy = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    _ai = AiService(ref.read(sdkProvider));
    _workspace.text = Platform.environment['HOME'] ?? '';
    _refresh();
  }

  @override
  void dispose() {
    _workspace.dispose();
    super.dispose();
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
      final defaultModel = models.models.isEmpty
          ? _model
          : models.models
                .firstWhere(
                  (m) => m.id.contains('deepseek-v4.1-flash-free'),
                  orElse: () => models.models.first,
                )
                .id;
      final sessions = _workspace.text.trim().isEmpty
          ? SessionList.create()
          : await _ai.sessionList(_workspace.text.trim());
      if (!mounted) return;
      setState(() {
        _status = status;
        _model = defaultModel;
        _sessions = sessions.sessions;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() => _error = e.toString());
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
        mode: 'build',
      );
      if (!mounted) return;
      setState(() => _sessions = [..._sessions, session]);
      _open(session);
    } catch (e) {
      if (!mounted) return;
      setState(() => _error = e.toString());
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  void _open(SessionSummary session) {
    context.push(
      AppRoute.AI_CHAT,
      extra: {
        'sessionId': session.id,
        'workspace': _workspace.text.trim(),
        'title': session.title,
      },
    );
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
      setState(() => _error = e.toString());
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
        if (_busy) const LinearProgressIndicator(),
        if (_error != null)
          Padding(
            padding: const EdgeInsets.all(12),
            child: Text(_error!, style: TextStyle(color: cs.error)),
          ),
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 16, 16, 8),
          child: Text(t.aiSession, style: tt.titleSmall),
        ),
        Expanded(
          child: _sessions.isEmpty
              ? Center(child: Text(t.aiNoSessions))
              : ListView.separated(
                  padding: const EdgeInsets.symmetric(horizontal: 12),
                  itemCount: _sessions.length,
                  separatorBuilder: (_, _) => const SizedBox(height: 4),
                  itemBuilder: (context, index) {
                    final session = _sessions[index];
                    return Card(
                      child: ListTile(
                        leading: const Icon(Icons.chat_bubble_outline),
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
                        trailing: IconButton(
                          tooltip: t.aiError,
                          icon: const Icon(Icons.delete_outline),
                          onPressed: () => _delete(session),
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
