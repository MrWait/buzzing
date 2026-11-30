import 'dart:async';
import 'dart:convert';

import 'dart:io';

import 'package:buzzing/i18n/strings.g.dart';
import 'package:buzzing/models/idl/ai_local.pb.dart';
import 'package:buzzing/page/ai/ai_file_browser.dart';
import 'package:buzzing/page/ai/ai_session_inspector.dart';
import 'package:buzzing/provider/ai_provider.dart';
import 'package:buzzing/routes/app_routes.dart';
import 'package:buzzing/service/ai_error.dart';
import 'package:buzzing/service/ai_service.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

class AiChatView extends ConsumerStatefulWidget {
  const AiChatView({
    super.key,
    required this.sessionId,
    required this.workspace,
    required this.title,
    this.showBack = false,
    this.onSessionChanged,
    this.onSessionOpened,
    this.onExpandSidebar,
    this.onInspectorOpened,
    this.initialPrompt = '',
    this.initialAttachments = const [],
  });

  final String sessionId;
  final String workspace;
  final String title;
  final bool showBack;
  final VoidCallback? onExpandSidebar;
  final VoidCallback? onInspectorOpened;
  final String initialPrompt;
  final List<AttachmentRef> initialAttachments;

  /// Called when the session list needs a refresh (title/status changed).
  final VoidCallback? onSessionChanged;

  /// Embedded mode uses this instead of navigating to a new route.
  final ValueChanged<SessionSummary>? onSessionOpened;

  @override
  ConsumerState<AiChatView> createState() => _AiChatViewState();
}

enum _MessageKind { user, assistant, tool, plan }

class _ChatMessage {
  _ChatMessage(
    this.text, {
    required this.kind,
    this.detail = '',
    this.diffs = const [],
    this.output = '',
  });

  final String text;
  final _MessageKind kind;
  final String detail;
  final List<AiToolDiff> diffs;
  final String output;

  bool get user => kind == _MessageKind.user;
  bool get tool => kind == _MessageKind.tool;
}

class _AiChatViewState extends ConsumerState<AiChatView> {
  late final AiService _ai;
  final _input = TextEditingController();
  final _inputFocus = FocusNode();
  final _scroll = ScrollController();
  final _messages = <_ChatMessage>[];
  final _toolEntries = <AiToolActivity>[];
  bool _busy = false;
  bool _inspectorOpen = false;
  bool _initialSent = false;
  String? _lastError;
  String? _lastUserMessageId;
  String? _lastAgentMessageId;
  StreamSubscription<AiLocalEvent>? _events;
  int? _streamingIndex;
  String _streamingText = '';
  bool _permissionOpen = false;
  String _model = '';
  String _mode = '';
  List<String> _modelOptions = const [];
  List<SkillInfo> _skills = const [];
  final _attachments = <AttachmentRef>[];
  String? _lastUserText;
  Usage? _usage;
  int _contextUsed = 0;
  int _contextSize = 0;

  @override
  void initState() {
    super.initState();
    _ai = ref.read(aiServiceProvider);
    _events = _ai.events.listen(_onEvent);
    // Replay loaded history before live events so reopening a session is not
    // blank. The subscription above closes the gap with the live stream.
    for (final event in _ai.bufferedEvents(widget.sessionId)) {
      _onEvent(event);
    }
    _streamingIndex = null;
    _streamingText = '';
    _loadConfig().then((_) {
      if (!mounted || _initialSent || widget.initialPrompt.isEmpty) return;
      _initialSent = true;
      _sendText(
        widget.initialPrompt,
        attachments: List<AttachmentRef>.from(widget.initialAttachments),
      );
    });
  }

  Future<void> _loadConfig() async {
    try {
      final config = await _ai.configGet(widget.sessionId);
      final models = await _ai.modelList();
      final skills = widget.workspace.isEmpty
          ? SkillList.create()
          : await _ai.skillList(widget.workspace);
      if (!mounted) return;
      setState(() {
        _model = config.model;
        _mode = config.mode;
        _modelOptions = models.models.map((m) => m.id).toList();
        _skills = skills.skills.where((s) => s.enabled).toList();
      });
    } catch (_) {
      // Session metadata is optional for the chat surface.
    }
  }

  Future<void> _setMode(String next) async {
    if (next == _mode || _busy) return;
    try {
      await _ai.configSet(widget.sessionId, configId: 'mode', value: next);
      if (!mounted) return;
      setState(() => _mode = next);
    } catch (e) {
      if (!mounted) return;
      setState(
        () => _messages.add(
          _ChatMessage(aiErrorMessage(e), kind: _MessageKind.assistant),
        ),
      );
    }
  }

  Future<void> _switchModel(String model) async {
    try {
      await _ai.configSet(widget.sessionId, configId: 'model', value: model);
      if (!mounted) return;
      setState(() => _model = model);
    } catch (e) {
      if (!mounted) return;
      setState(
        () => _messages.add(
          _ChatMessage(aiErrorMessage(e), kind: _MessageKind.assistant),
        ),
      );
    }
  }

  @override
  void dispose() {
    _events?.cancel();
    _inputFocus.dispose();
    _input.dispose();
    _scroll.dispose();
    super.dispose();
  }

  void _onEvent(AiLocalEvent event) {
    if (event.sessionId.isNotEmpty && event.sessionId != widget.sessionId) {
      return;
    }
    if (event.eventType == 'user_message_chunk') {
      // The optimistic user bubble already exists while a prompt is running.
      if (_busy) return;
      final chunk = _payloadChunk(event.payloadJson, 'UserMessageChunk');
      final text = chunk.text;
      if (text == null || text.isEmpty) return;
      final sameMessage =
          chunk.messageId != null && chunk.messageId == _lastUserMessageId;
      _lastUserMessageId = chunk.messageId;
      setState(() {
        final last = _messages.isEmpty ? null : _messages.last;
        if (sameMessage && last != null && last.kind == _MessageKind.user) {
          _messages[_messages.length - 1] = _ChatMessage(
            last.text + text,
            kind: _MessageKind.user,
          );
        } else {
          _messages.add(_ChatMessage(text, kind: _MessageKind.user));
        }
      });
      return;
    }
    if (event.eventType == 'agent_message_chunk') {
      final chunk = _payloadChunk(event.payloadJson, 'AgentMessageChunk');
      final text = chunk.text;
      if (text == null || text.isEmpty) return;
      if (chunk.messageId != null && chunk.messageId != _lastAgentMessageId) {
        _streamingIndex = null;
        _streamingText = '';
        _lastAgentMessageId = chunk.messageId;
      }
      _streamingText += text;
      if (_streamingIndex == null) {
        setState(() {
          _messages.add(
            _ChatMessage(_streamingText, kind: _MessageKind.assistant),
          );
          _streamingIndex = _messages.length - 1;
        });
      } else {
        setState(() {
          _messages[_streamingIndex!] = _ChatMessage(
            _streamingText,
            kind: _MessageKind.assistant,
          );
        });
      }
      _scrollToBottom();
    } else if (event.eventType == 'tool_call' ||
        event.eventType == 'tool_call_update') {
      final tool = _payloadTool(event.payloadJson);
      if (tool != null) {
        setState(() {
          _messages.add(
            _ChatMessage(
              tool.title,
              kind: _MessageKind.tool,
              detail: tool.detail,
              diffs: tool.diffs,
              output: tool.output,
            ),
          );
          _toolEntries.add(
            AiToolActivity(
              title: tool.title,
              status: tool.status,
              output: tool.output,
              diffs: tool.diffs,
            ),
          );
        });
        _scrollToBottom();
      }
    } else if (event.eventType == 'plan') {
      _addPlan(event.payloadJson);
    } else if (event.eventType == 'usage') {
      try {
        final decoded = jsonDecode(event.payloadJson);
        final usage = decoded is Map ? decoded['Usage'] : null;
        if (usage is Map) {
          setState(() {
            _contextUsed = (usage['used'] as num?)?.toInt() ?? 0;
            _contextSize = (usage['size'] as num?)?.toInt() ?? 0;
          });
        }
      } catch (_) {}
    } else if (event.eventType == 'permission_request') {
      _showPermission(event.payloadJson);
    }
  }

  Future<void> _showPermission(String payload) async {
    if (_permissionOpen || !mounted) return;
    try {
      final decoded = jsonDecode(payload);
      final request = decoded is Map ? decoded['PermissionRequest'] : null;
      if (request is! Map) return;
      final requestId = request['request_id']?.toString() ?? '';
      final options = (request['options'] as List?) ?? const [];
      if (requestId.isEmpty || options.isEmpty) return;

      final tool = request['tool_call'];
      final title = tool is Map
          ? (tool['title'] ?? t.aiPermission)
          : t.aiPermission;
      final diffs = tool is Map ? _diffsFromTool(tool) : const <AiToolDiff>[];
      _permissionOpen = true;
      await showDialog<void>(
        context: context,
        builder: (dialogContext) => AlertDialog(
          title: Text(t.aiPermission),
          content: SizedBox(
            width: 560,
            child: SingleChildScrollView(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text('$title\n\n${t.aiPermissionHint}'),
                  for (final diff in diffs) _DiffView(diff: diff),
                ],
              ),
            ),
          ),
          actions: [
            for (final option in options)
              if (option is Map)
                TextButton(
                  onPressed: () {
                    Navigator.pop(dialogContext);
                    _ai.respondPermission(
                      requestId,
                      option['optionId']?.toString() ?? '',
                    );
                  },
                  child: Text(
                    option['name']?.toString() ??
                        option['optionId']?.toString() ??
                        t.aiPermission,
                  ),
                ),
          ],
        ),
      );
    } finally {
      _permissionOpen = false;
    }
  }

  ({String? text, String? messageId}) _payloadChunk(
    String payload,
    String key,
  ) {
    try {
      final decoded = jsonDecode(payload);
      if (decoded is! Map) return (text: null, messageId: null);
      final chunk = decoded[key];
      if (chunk is! Map) return (text: null, messageId: null);
      return (
        text: chunk['text'] as String?,
        messageId: chunk['message_id'] as String?,
      );
    } catch (_) {
      return (text: null, messageId: null);
    }
  }

  void _addPlan(String payload) {
    try {
      final decoded = jsonDecode(payload);
      if (decoded is! Map) return;
      final entries = decoded['Plan']?['entries'];
      if (entries is! List || entries.isEmpty) return;
      final lines = <String>[];
      for (final entry in entries) {
        if (entry is! Map) continue;
        final status = entry['status']?.toString() ?? '';
        final content = entry['content']?.toString() ?? '';
        final icon = switch (status) {
          'completed' => '✓',
          'in_progress' => '▶',
          _ => '•',
        };
        lines.add('$icon $content');
      }
      if (lines.isEmpty) return;
      setState(
        () => _messages.add(
          _ChatMessage(
            t.aiPlan,
            kind: _MessageKind.plan,
            detail: lines.join('\n'),
          ),
        ),
      );
      _scrollToBottom();
    } catch (_) {}
  }

  List<AiToolDiff> _diffsFromTool(Map tool) {
    final diffs = <AiToolDiff>[];
    final content = tool['content'];
    if (content is List) {
      for (final item in content) {
        if (item is Map && item['type'] == 'diff') {
          diffs.add(
            AiToolDiff(
              item['path']?.toString() ?? '',
              item['oldText']?.toString() ?? '',
              item['newText']?.toString() ?? '',
            ),
          );
        }
      }
    }
    return diffs;
  }

  ({
    String title,
    String status,
    String detail,
    List<AiToolDiff> diffs,
    String output,
  })?
  _payloadTool(String payload) {
    try {
      final decoded = jsonDecode(payload);
      if (decoded is! Map) return null;
      final call =
          decoded['ToolCall']?['call'] ?? decoded['ToolCallUpdate']?['call'];
      if (call is! Map) return null;
      final title = call['title'] ?? call['kind'] ?? call['id'] ?? t.aiTool;
      final status = call['status'] ?? '';
      final detail = const JsonEncoder.withIndent('  ').convert(call);
      final diffs = <AiToolDiff>[];
      final output = StringBuffer();
      final rawOutput = call['rawOutput'];
      if (rawOutput is String && rawOutput.isNotEmpty) {
        output.write(rawOutput);
      } else if (rawOutput is Map || rawOutput is List) {
        output.write(const JsonEncoder.withIndent('  ').convert(rawOutput));
      }
      final content = call['content'];
      if (content is List) {
        for (final item in content) {
          if (item is Map && item['type'] == 'diff') {
            diffs.add(
              AiToolDiff(
                item['path']?.toString() ?? '',
                item['oldText']?.toString() ?? '',
                item['newText']?.toString() ?? '',
              ),
            );
          } else if (item is Map && item['type'] == 'content') {
            final nested = item['content'];
            if (nested is Map && nested['text'] is String) {
              output.writeln(nested['text']);
            }
          } else if (item is Map && item['type'] == 'text') {
            if (item['text'] is String) output.writeln(item['text']);
          }
        }
      }
      return (
        title: '$title · $status',
        status: status,
        detail: detail,
        diffs: diffs,
        output: output.toString().trim(),
      );
    } catch (_) {
      return null;
    }
  }

  Future<void> _send() async {
    final text = _input.text.trim();
    if (text.isEmpty || _busy) return;
    await _sendText(text, attachments: List<AttachmentRef>.from(_attachments));
  }

  Future<void> _retry() async {
    final text = _lastUserText;
    if (text == null || text.isEmpty || _busy) return;
    await _sendText(text);
  }

  Future<void> _sendText(
    String text, {
    List<AttachmentRef> attachments = const [],
  }) async {
    if (_busy) return;
    setState(() {
      _messages.add(_ChatMessage(text, kind: _MessageKind.user));
      _input.clear();
      _attachments.clear();
      _busy = true;
      _streamingIndex = null;
      _streamingText = '';
      _lastUserText = text;
      _usage = null;
      _lastAgentMessageId = null;
    });
    _scrollToBottom();
    try {
      final result = await _ai.prompt(
        widget.sessionId,
        text,
        attachments: attachments,
      );
      if (!mounted) return;
      // The final payload is authoritative: streaming can be partial if the
      // UI subscribed late, so prefer it whenever it is non-empty.
      final finalText = result.text.isNotEmpty ? result.text : _streamingText;
      final textToShow = finalText.isEmpty ? t.aiNoText : finalText;
      debugPrint(
        '[AI] prompt finished stop=${result.stopReason} '
        'text=${result.text.length} stream=${_streamingText.length}',
      );
      setState(() {
        if (_streamingIndex == null) {
          _messages.add(_ChatMessage(textToShow, kind: _MessageKind.assistant));
        } else {
          _messages[_streamingIndex!] = _ChatMessage(
            textToShow,
            kind: _MessageKind.assistant,
          );
        }
        _streamingIndex = null;
        _streamingText = '';
        _usage = result.hasUsage() ? result.usage : null;
        _lastError = null;
      });
      widget.onSessionChanged?.call();
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _lastError = e.toString();
        _messages.add(
          _ChatMessage(aiErrorMessage(e), kind: _MessageKind.assistant),
        );
      });
    } finally {
      if (mounted) setState(() => _busy = false);
      _scrollToBottom();
    }
  }

  Future<void> _pickSkill() async {
    if (_skills.isEmpty) return;
    final skill = await showDialog<SkillInfo>(
      context: context,
      builder: (dialogContext) => SimpleDialog(
        title: Text(t.aiSkills),
        children: [
          for (final skill in _skills)
            SimpleDialogOption(
              onPressed: () => Navigator.pop(dialogContext, skill),
              child: ListTile(
                leading: const Icon(Icons.extension_outlined),
                title: Text(skill.name.isEmpty ? skill.id : skill.name),
                subtitle: Text(
                  skill.description,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
            ),
        ],
      ),
    );
    if (skill == null || !mounted) return;
    final mention = '@${skill.id} ';
    final text = _input.text;
    final selection = _input.selection;
    final offset = selection.isValid ? selection.start : text.length;
    final next = text.replaceRange(offset, offset, mention);
    _input.value = TextEditingValue(
      text: next,
      selection: TextSelection.collapsed(offset: offset + mention.length),
    );
    _inputFocus.requestFocus();
  }

  String _slug(String value) {
    final slug = value
        .toLowerCase()
        .replaceAll(RegExp(r'[^a-z0-9]+'), '-')
        .replaceAll(RegExp(r'^-+|-+$'), '');
    if (slug.length >= 3) {
      return slug.substring(0, slug.length > 40 ? 40 : slug.length);
    }
    return 'skill-${DateTime.now().millisecondsSinceEpoch}';
  }

  Future<void> _saveAsSkill() async {
    final lastUser = _messages.lastWhere(
      (m) => m.kind == _MessageKind.user && m.text.trim().isNotEmpty,
      orElse: () => _ChatMessage('', kind: _MessageKind.user),
    );
    final lastAssistant = _messages.lastWhere(
      (m) => m.kind == _MessageKind.assistant && m.text.trim().isNotEmpty,
      orElse: () => _ChatMessage('', kind: _MessageKind.assistant),
    );
    final id = TextEditingController(
      text: _slug(lastUser.text.isEmpty ? widget.title : lastUser.text),
    );
    final name = TextEditingController(
      text: widget.title.isEmpty ? t.aiSaveSkill : widget.title,
    );
    final description = TextEditingController(
      text: lastUser.text.isEmpty
          ? t.aiSaveSkillHint
          : lastUser.text.split('\n').first,
    );
    final content = TextEditingController(
      text: [
        t.aiSaveSkillHint,
        '',
        '## Example request',
        lastUser.text,
        '',
        '## Expected result',
        lastAssistant.text,
      ].join('\n'),
    );
    final saved = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text(t.aiSaveSkill),
        content: SizedBox(
          width: 560,
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                TextField(
                  controller: id,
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
                await _ai.skillAdd(
                  workspacePath: widget.workspace,
                  id: id.text.trim(),
                  name: name.text.trim(),
                  description: description.text.trim(),
                  content: content.text,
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
    description.dispose();
    content.dispose();
    if (saved == true && mounted) {
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text(t.aiSkillSaved)));
    }
  }

  Future<void> _confirmRevert(AiToolDiff diff) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text(t.aiRevert),
        content: Text('${t.aiRevertConfirm}\n\n${diff.path}'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: Text(t.cancel),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(dialogContext, true),
            child: Text(t.aiRevert),
          ),
        ],
      ),
    );
    if (ok != true) return;
    try {
      await _ai.revertFile(widget.workspace, diff.path, diff.oldText);
      if (!mounted) return;
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text(t.aiReverted)));
    } catch (e) {
      if (!mounted) return;
      setState(
        () => _messages.add(
          _ChatMessage(aiErrorMessage(e), kind: _MessageKind.assistant),
        ),
      );
    }
  }

  Future<void> _pickWorkspaceFile() async {
    final attachment = await showDialog<AttachmentRef>(
      context: context,
      builder: (dialogContext) =>
          AiFileBrowserDialog(ai: _ai, workspace: widget.workspace),
    );
    if (attachment == null || !mounted) return;
    setState(() => _attachments.add(attachment));
  }

  Future<void> _pickFiles() async {
    try {
      final result = await FilePicker.pickFiles(allowMultiple: true);
      if (result == null) return;
      for (final file in result.files) {
        final path = file.path;
        if (path == null || path.isEmpty) continue;
        final attachment = await _ai.attach(path);
        if (!mounted) return;
        setState(() => _attachments.add(attachment));
      }
    } catch (e) {
      if (!mounted) return;
      setState(
        () => _messages.add(
          _ChatMessage(aiErrorMessage(e), kind: _MessageKind.assistant),
        ),
      );
    }
  }

  Future<void> _fork() async {
    if (widget.workspace.isEmpty) return;
    try {
      final forked = await _ai.forkSession(widget.sessionId, widget.workspace);
      if (!mounted) return;
      if (widget.onSessionOpened != null) {
        widget.onSessionOpened!(forked);
        widget.onSessionChanged?.call();
        return;
      }
      context.pushReplacement(
        AppRoute.AI_CHAT,
        extra: {
          'sessionId': forked.id,
          'workspace': widget.workspace,
          'title': forked.title,
        },
      );
    } catch (e) {
      if (!mounted) return;
      setState(
        () => _messages.add(
          _ChatMessage(aiErrorMessage(e), kind: _MessageKind.assistant),
        ),
      );
    }
  }

  Future<void> _export() async {
    if (widget.workspace.isEmpty) return;
    try {
      final markdown = await _ai.export(widget.sessionId, widget.workspace);
      await Clipboard.setData(ClipboardData(text: markdown));
      if (!mounted) return;
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text(t.aiExportCopied)));
    } catch (e) {
      if (!mounted) return;
      setState(
        () => _messages.add(
          _ChatMessage(aiErrorMessage(e), kind: _MessageKind.assistant),
        ),
      );
    }
  }

  Future<void> _copyLast() async {
    final last = _messages.lastWhere(
      (m) => m.kind == _MessageKind.assistant && m.text.trim().isNotEmpty,
      orElse: () => _ChatMessage('', kind: _MessageKind.assistant),
    );
    if (last.text.isEmpty) return;
    await Clipboard.setData(ClipboardData(text: last.text));
    if (!mounted) return;
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text(t.aiCopied)));
  }

  Future<void> _copy(String text) async {
    if (text.isEmpty) return;
    await Clipboard.setData(ClipboardData(text: text));
    if (!mounted) return;
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text(t.aiCopied)));
  }

  void _scrollToBottom() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!_scroll.hasClients) return;
      _scroll.animateTo(
        _scroll.position.maxScrollExtent + 120,
        duration: const Duration(milliseconds: 180),
        curve: Curves.easeOut,
      );
    });
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Column(
      children: [
        _header(context),
        Expanded(
          child: LayoutBuilder(
            builder: (context, constraints) {
              final chat = SafeArea(
                top: false,
                child: Column(
                  children: [
                    Expanded(
                      child: Center(
                        child: ConstrainedBox(
                          constraints: const BoxConstraints(maxWidth: 900),
                          child: _messages.isEmpty
                              ? _emptyChat(context)
                              : ListView.builder(
                                  controller: _scroll,
                                  padding: const EdgeInsets.fromLTRB(
                                    20,
                                    16,
                                    20,
                                    12,
                                  ),
                                  itemCount: _messages.length,
                                  itemBuilder: (context, index) =>
                                      _messageItem(context, _messages[index]),
                                ),
                        ),
                      ),
                    ),
                    if (_busy || _usage != null || _contextSize > 0)
                      Padding(
                        padding: const EdgeInsets.only(bottom: 6),
                        child: _statusLine(context),
                      ),
                    _composer(context),
                  ],
                ),
              );
              final showInspector =
                  _inspectorOpen && constraints.maxWidth >= 700;
              if (!showInspector) return chat;
              return Row(
                children: [
                  Expanded(child: chat),
                  VerticalDivider(width: 1, color: cs.outlineVariant),
                  SizedBox(
                    width: 320,
                    child: AiSessionInspector(
                      sessionId: widget.sessionId,
                      workspace: widget.workspace,
                      title: widget.title,
                      model: _model,
                      mode: _mode,
                      status: _busy
                          ? 'running'
                          : (_lastError == null ? 'idle' : 'error'),
                      tools: _toolEntries,
                      usage: _usage,
                      contextUsed: _contextUsed,
                      contextSize: _contextSize,
                      onClose: () => setState(() => _inspectorOpen = false),
                      onRevert: _confirmRevert,
                    ),
                  ),
                ],
              );
            },
          ),
        ),
      ],
    );
  }

  Widget _header(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final tt = Theme.of(context).textTheme;
    return Container(
      height: 58,
      padding: EdgeInsets.only(left: widget.showBack ? 4 : 20, right: 8),
      decoration: BoxDecoration(
        color: cs.surface,
        border: Border(bottom: BorderSide(color: cs.outlineVariant)),
      ),
      child: Row(
        children: [
          if (widget.onExpandSidebar != null)
            IconButton(
              key: const ValueKey('ai_sidebar_expand_chat'),
              tooltip: t.aiExpandSidebar,
              icon: const Icon(Icons.menu_open),
              onPressed: widget.onExpandSidebar,
            ),
          if (widget.showBack)
            IconButton(
              icon: const Icon(Icons.arrow_back),
              onPressed: () => Navigator.of(context).maybePop(),
            ),
          Expanded(
            child: Column(
              mainAxisAlignment: MainAxisAlignment.center,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  widget.title.isEmpty ? t.aiSession : widget.title,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: tt.titleSmall,
                ),
                const SizedBox(height: 2),
                Text(
                  _model.isEmpty
                      ? widget.workspace
                      : '${widget.workspace} · $_model${_mode.isEmpty ? '' : ' · $_mode'}',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: tt.bodySmall,
                ),
              ],
            ),
          ),
          IconButton(
            key: const ValueKey('ai_inspector_toggle'),
            tooltip: t.aiInspector,
            isSelected: _inspectorOpen,
            onPressed: () => setState(() => _inspectorOpen = !_inspectorOpen),
            icon: const Icon(Icons.vertical_split_outlined),
          ),
          PopupMenuButton<String>(
            icon: const Icon(Icons.more_vert),
            onSelected: (action) {
              switch (action) {
                case 'fork':
                  _fork();
                case 'export':
                  _export();
                case 'copy':
                  _copyLast();
                case 'retry':
                  _retry();
                case 'skill':
                  _saveAsSkill();
              }
            },
            itemBuilder: (menuContext) => [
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
                value: 'skill',
                child: ListTile(
                  leading: const Icon(Icons.extension_outlined),
                  title: Text(t.aiSaveSkill),
                ),
              ),
              PopupMenuItem(
                value: 'retry',
                child: ListTile(
                  leading: const Icon(Icons.refresh),
                  title: Text(t.aiRetry),
                ),
              ),
              PopupMenuItem(
                value: 'copy',
                child: ListTile(
                  leading: const Icon(Icons.copy),
                  title: Text(t.aiCopy),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _emptyChat(BuildContext context) {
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
            Text(t.aiWelcomeTitle, style: tt.titleMedium),
            const SizedBox(height: 4),
            Text(
              t.aiWelcomeHint,
              textAlign: TextAlign.center,
              style: tt.bodySmall,
            ),
          ],
        ),
      ),
    );
  }

  Widget _statusLine(BuildContext context) {
    final tt = Theme.of(context).textTheme;
    if (_busy) {
      return Row(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          const SizedBox(
            width: 14,
            height: 14,
            child: CircularProgressIndicator(strokeWidth: 2),
          ),
          const SizedBox(width: 8),
          Text(t.aiThinking, style: tt.bodySmall),
        ],
      );
    }
    final cs = Theme.of(context).colorScheme;
    final label = _usage != null
        ? '${t.aiTokens}: ${_usage!.inputTokens} → ${_usage!.outputTokens}'
        : '${t.aiContext}: $_contextUsed / $_contextSize';
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
      decoration: BoxDecoration(
        color: cs.surfaceContainerHighest,
        borderRadius: BorderRadius.circular(20),
      ),
      child: Text(label, style: tt.bodySmall),
    );
  }

  Widget _messageItem(BuildContext context, _ChatMessage message) {
    if (message.kind == _MessageKind.plan) {
      return Padding(
        padding: const EdgeInsets.only(left: 40, bottom: 8),
        child: _planCard(context, message),
      );
    }
    if (message.tool) {
      return Padding(
        padding: const EdgeInsets.only(left: 40, bottom: 8),
        child: _toolCard(context, message),
      );
    }
    return _bubble(context, message);
  }

  Widget _bubble(BuildContext context, _ChatMessage message) {
    final cs = Theme.of(context).colorScheme;
    final bubble = GestureDetector(
      onLongPress: () => _copy(message.text),
      child: Container(
        constraints: const BoxConstraints(maxWidth: 680),
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 11),
        decoration: BoxDecoration(
          color: message.user ? cs.primaryContainer : cs.surfaceContainerLow,
          borderRadius: BorderRadius.only(
            topLeft: const Radius.circular(16),
            topRight: const Radius.circular(16),
            bottomLeft: Radius.circular(message.user ? 16 : 4),
            bottomRight: Radius.circular(message.user ? 4 : 16),
          ),
          border: message.user ? null : Border.all(color: cs.outlineVariant),
        ),
        child: SelectableText(
          message.text,
          style: Theme.of(context).textTheme.bodyMedium,
        ),
      ),
    );
    if (message.user) {
      return Padding(
        padding: const EdgeInsets.only(bottom: 12),
        child: Row(
          mainAxisAlignment: MainAxisAlignment.end,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [Flexible(child: bubble)],
        ),
      );
    }
    return Padding(
      padding: const EdgeInsets.only(bottom: 12),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          _avatar(context, Icons.auto_awesome),
          const SizedBox(width: 10),
          Flexible(child: bubble),
        ],
      ),
    );
  }

  Widget _avatar(BuildContext context, IconData icon) {
    final cs = Theme.of(context).colorScheme;
    return Container(
      width: 30,
      height: 30,
      decoration: BoxDecoration(
        color: cs.primaryContainer,
        borderRadius: BorderRadius.circular(9),
      ),
      child: Icon(icon, size: 16, color: cs.onPrimaryContainer),
    );
  }

  Widget _planCard(BuildContext context, _ChatMessage message) {
    final cs = Theme.of(context).colorScheme;
    return Container(
      decoration: BoxDecoration(
        color: cs.surfaceContainerLow,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: cs.outlineVariant),
      ),
      padding: const EdgeInsets.fromLTRB(14, 12, 14, 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(Icons.checklist, size: 18, color: cs.primary),
              const SizedBox(width: 8),
              Text(message.text, style: Theme.of(context).textTheme.titleSmall),
            ],
          ),
          const SizedBox(height: 8),
          Text(message.detail, style: Theme.of(context).textTheme.bodyMedium),
        ],
      ),
    );
  }

  Widget _toolCard(BuildContext context, _ChatMessage message) {
    final cs = Theme.of(context).colorScheme;
    return Material(
      color: cs.surfaceContainerLow,
      clipBehavior: Clip.antiAlias,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(14),
        side: BorderSide(color: cs.outlineVariant),
      ),
      child: ExpansionTile(
        leading: Container(
          width: 28,
          height: 28,
          decoration: BoxDecoration(
            color: cs.surfaceContainerHighest,
            borderRadius: BorderRadius.circular(8),
          ),
          child: Icon(Icons.build_outlined, size: 16, color: cs.primary),
        ),
        title: Text(
          message.text,
          style: Theme.of(context).textTheme.bodyMedium,
        ),
        tilePadding: const EdgeInsets.symmetric(horizontal: 12),
        childrenPadding: const EdgeInsets.fromLTRB(12, 0, 12, 10),
        children: [
          for (final diff in message.diffs)
            _DiffView(diff: diff, onRevert: () => _confirmRevert(diff)),
          if (message.output.isNotEmpty)
            Container(
              width: double.infinity,
              margin: const EdgeInsets.only(bottom: 8),
              padding: const EdgeInsets.all(8),
              decoration: BoxDecoration(
                color: cs.surfaceContainerHighest,
                borderRadius: BorderRadius.circular(8),
              ),
              child: SelectableText(
                message.output,
                style: const TextStyle(fontFamily: 'monospace', fontSize: 12),
              ),
            ),
          if (message.diffs.isEmpty && message.output.isEmpty)
            Align(
              alignment: Alignment.centerLeft,
              child: SelectableText(
                message.detail,
                style: const TextStyle(fontFamily: 'monospace', fontSize: 12),
              ),
            ),
        ],
      ),
    );
  }

  Widget _composer(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.fromLTRB(20, 4, 20, 16),
      child: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 900),
          child: Material(
            color: cs.surfaceContainerLow,
            clipBehavior: Clip.antiAlias,
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(18),
              side: BorderSide(color: cs.outlineVariant),
            ),
            child: Padding(
              padding: const EdgeInsets.all(8),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  if (_attachments.isNotEmpty)
                    Padding(
                      padding: const EdgeInsets.only(bottom: 8, left: 4),
                      child: Wrap(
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
                    ),
                  Row(
                    crossAxisAlignment: CrossAxisAlignment.end,
                    children: [
                      if (_skills.isNotEmpty)
                        IconButton(
                          tooltip: t.aiSkills,
                          onPressed: _busy ? null : _pickSkill,
                          icon: const Icon(Icons.extension_outlined, size: 20),
                        ),
                      IconButton(
                        tooltip: t.aiFiles,
                        onPressed: _busy ? null : _pickWorkspaceFile,
                        icon: const Icon(Icons.folder_open, size: 20),
                      ),
                      IconButton(
                        tooltip: t.aiAttach,
                        onPressed: _busy ? null : _pickFiles,
                        icon: const Icon(Icons.attach_file, size: 20),
                      ),
                      Expanded(
                        child: TextField(
                          controller: _input,
                          focusNode: _inputFocus,
                          decoration: InputDecoration(
                            hintText: t.aiInputHint,
                            border: InputBorder.none,
                            isDense: true,
                            contentPadding: const EdgeInsets.symmetric(
                              horizontal: 4,
                              vertical: 10,
                            ),
                          ),
                          minLines: 1,
                          maxLines: 5,
                          onSubmitted: (_) => _send(),
                        ),
                      ),
                      const SizedBox(width: 6),
                      if (_busy)
                        IconButton.filledTonal(
                          onPressed: () => _ai.cancel(widget.sessionId),
                          icon: const Icon(Icons.stop),
                          tooltip: t.aiStop,
                        )
                      else
                        IconButton.filled(
                          onPressed: _send,
                          icon: const Icon(Icons.send),
                          tooltip: t.aiSend,
                        ),
                    ],
                  ),
                  const SizedBox(height: 2),
                  Row(
                    children: [
                      const SizedBox(width: 8),
                      Icon(Icons.memory, size: 15, color: cs.onSurfaceVariant),
                      const SizedBox(width: 6),
                      Expanded(
                        child: _modelOptions.isEmpty
                            ? Text(
                                _model,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: Theme.of(context).textTheme.bodySmall,
                              )
                            : DropdownButtonHideUnderline(
                                child: DropdownButton<String>(
                                  value: _modelOptions.contains(_model)
                                      ? _model
                                      : null,
                                  hint: Text(
                                    _model,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                  ),
                                  isExpanded: true,
                                  isDense: true,
                                  style: Theme.of(context).textTheme.bodySmall
                                      ?.copyWith(color: cs.onSurface),
                                  items: [
                                    for (final model in _modelOptions)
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
                                            _switchModel(value);
                                          }
                                        },
                                ),
                              ),
                      ),
                      const SizedBox(width: 8),
                      SegmentedButton<String>(
                        segments: [
                          ButtonSegment(
                            value: 'build',
                            label: Text(t.aiModeBuild),
                          ),
                          ButtonSegment(
                            value: 'plan',
                            label: Text(t.aiModePlan),
                          ),
                        ],
                        selected: {_mode == 'plan' ? 'plan' : 'build'},
                        showSelectedIcon: false,
                        style: const ButtonStyle(
                          visualDensity: VisualDensity.compact,
                          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                        ),
                        onSelectionChanged: _busy
                            ? null
                            : (selection) => _setMode(selection.first),
                      ),
                      const SizedBox(width: 4),
                    ],
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _DiffView extends StatelessWidget {
  const _DiffView({required this.diff, this.onRevert});

  final AiToolDiff diff;
  final VoidCallback? onRevert;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final oldLines = diff.oldText.split('\n');
    final newLines = diff.newText.split('\n');
    final rows = <Widget>[
      for (final line in oldLines.take(200))
        _diffRow(context, '- $line', cs.errorContainer, cs.onErrorContainer),
      for (final line in newLines.take(200))
        _diffRow(
          context,
          '+ $line',
          cs.primaryContainer,
          cs.onPrimaryContainer,
        ),
    ];
    return Card(
      color: cs.surfaceContainer,
      margin: const EdgeInsets.only(bottom: 8),
      child: Padding(
        padding: const EdgeInsets.all(8),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Expanded(
                  child: Text(
                    diff.path,
                    style: Theme.of(context).textTheme.bodySmall,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
                if (onRevert != null)
                  IconButton(
                    tooltip: t.aiRevert,
                    visualDensity: VisualDensity.compact,
                    onPressed: onRevert,
                    icon: const Icon(Icons.undo, size: 18),
                  ),
              ],
            ),
            const SizedBox(height: 4),
            ...rows,
          ],
        ),
      ),
    );
  }

  Widget _diffRow(
    BuildContext context,
    String text,
    Color background,
    Color foreground,
  ) {
    return Container(
      color: background,
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
      child: SelectableText(
        text,
        style: TextStyle(
          fontFamily: 'monospace',
          fontSize: 12,
          color: foreground,
        ),
      ),
    );
  }
}
