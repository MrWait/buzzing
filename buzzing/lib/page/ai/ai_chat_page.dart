import 'dart:async';
import 'dart:convert';

import 'dart:io';

import 'package:buzzing/i18n/strings.g.dart';
import 'package:buzzing/models/idl/ai_local.pb.dart';
import 'package:buzzing/provider/ai_provider.dart';
import 'package:buzzing/routes/app_routes.dart';
import 'package:buzzing/service/ai_error.dart';
import 'package:buzzing/service/ai_service.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

class AiChatPage extends ConsumerStatefulWidget {
  const AiChatPage({
    super.key,
    required this.sessionId,
    required this.workspace,
    required this.title,
  });

  final String sessionId;
  final String workspace;
  final String title;

  @override
  ConsumerState<AiChatPage> createState() => _AiChatPageState();
}

class _ChatMessage {
  _ChatMessage(this.text, {required this.user});
  final String text;
  final bool user;
}

class _AiChatPageState extends ConsumerState<AiChatPage> {
  late final AiService _ai;
  final _input = TextEditingController();
  final _scroll = ScrollController();
  final _messages = <_ChatMessage>[];
  bool _busy = false;
  StreamSubscription<AiLocalEvent>? _events;
  int? _streamingIndex;
  String _streamingText = '';
  bool _permissionOpen = false;
  String _model = '';
  String _mode = '';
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
    _loadConfig();
  }

  Future<void> _loadConfig() async {
    try {
      final config = await _ai.configGet(widget.sessionId);
      if (!mounted) return;
      setState(() {
        _model = config.model;
        _mode = config.mode;
      });
    } catch (_) {
      // Session metadata is optional for the chat surface.
    }
  }

  @override
  void dispose() {
    _events?.cancel();
    _input.dispose();
    _scroll.dispose();
    super.dispose();
  }

  void _onEvent(AiLocalEvent event) {
    if (event.sessionId.isNotEmpty && event.sessionId != widget.sessionId) {
      return;
    }
    if (event.eventType == 'agent_message_chunk') {
      final text = _payloadText(event.payloadJson);
      if (text == null || text.isEmpty) return;
      _streamingText += text;
      if (_streamingIndex == null) {
        setState(() {
          _messages.add(_ChatMessage(_streamingText, user: false));
          _streamingIndex = _messages.length - 1;
        });
      } else {
        setState(() {
          _messages[_streamingIndex!] = _ChatMessage(
            _streamingText,
            user: false,
          );
        });
      }
      _scrollToBottom();
    } else if (event.eventType == 'tool_call' ||
        event.eventType == 'tool_call_update') {
      final tool = _payloadTool(event.payloadJson);
      if (tool.isNotEmpty) {
        setState(() => _messages.add(_ChatMessage(tool, user: false)));
        _scrollToBottom();
      }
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
      _permissionOpen = true;
      await showDialog<void>(
        context: context,
        builder: (dialogContext) => AlertDialog(
          title: Text(t.aiPermission),
          content: Text('$title\n\n${t.aiPermissionHint}'),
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

  String? _payloadText(String payload) {
    try {
      final decoded = jsonDecode(payload);
      if (decoded is! Map) return null;
      final chunk = decoded['AgentMessageChunk'];
      if (chunk is Map) return chunk['text'] as String?;
      return null;
    } catch (_) {
      return null;
    }
  }

  String _payloadTool(String payload) {
    try {
      final decoded = jsonDecode(payload);
      if (decoded is! Map) return '';
      final call =
          decoded['ToolCall']?['call'] ?? decoded['ToolCallUpdate']?['call'];
      if (call is! Map) return '';
      final title = call['title'] ?? call['id'] ?? 'tool';
      final status = call['status'] ?? '';
      final content = call['content'];
      if (content is List) {
        for (final item in content) {
          if (item is Map && item['type'] == 'diff') {
            return '[tool] $title $status · diff ${item['path']}';
          }
        }
      }
      return '[tool] $title $status';
    } catch (_) {
      return '';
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
      _messages.add(_ChatMessage(text, user: true));
      _input.clear();
      _attachments.clear();
      _busy = true;
      _streamingIndex = null;
      _streamingText = '';
      _lastUserText = text;
      _usage = null;
    });
    _scrollToBottom();
    try {
      final result = await _ai.prompt(
        widget.sessionId,
        text,
        attachments: attachments,
      );
      if (!mounted) return;
      setState(() {
        final finalText = _streamingText.isEmpty ? result.text : _streamingText;
        final textToShow = finalText.isEmpty ? t.aiNoText : finalText;
        if (_streamingIndex == null) {
          _messages.add(_ChatMessage(textToShow, user: false));
        } else if (_streamingText.isEmpty) {
          _messages[_streamingIndex!] = _ChatMessage(textToShow, user: false);
        }
        _streamingIndex = null;
        _streamingText = '';
        _usage = result.hasUsage() ? result.usage : null;
      });
    } catch (e) {
      if (!mounted) return;
      setState(
        () => _messages.add(_ChatMessage(aiErrorMessage(e), user: false)),
      );
    } finally {
      if (mounted) setState(() => _busy = false);
      _scrollToBottom();
    }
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
        () => _messages.add(_ChatMessage(aiErrorMessage(e), user: false)),
      );
    }
  }

  Future<void> _fork() async {
    if (widget.workspace.isEmpty) return;
    try {
      final forked = await _ai.forkSession(widget.sessionId, widget.workspace);
      if (!mounted) return;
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
        () => _messages.add(_ChatMessage(aiErrorMessage(e), user: false)),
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
        () => _messages.add(_ChatMessage(aiErrorMessage(e), user: false)),
      );
    }
  }

  Future<void> _copyLast() async {
    final last = _messages.lastWhere(
      (m) => !m.user && m.text.trim().isNotEmpty,
      orElse: () => _ChatMessage('', user: false),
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
    return Scaffold(
      appBar: AppBar(
        title: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(widget.title.isEmpty ? t.aiSession : widget.title),
            Text(
              _model.isEmpty
                  ? widget.workspace
                  : '${widget.workspace} · $_model${_mode.isEmpty ? '' : ' · $_mode'}',
              style: Theme.of(context).textTheme.bodySmall,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
          ],
        ),
        actions: [
          PopupMenuButton<String>(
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
      body: Column(
        children: [
          if (_busy) const LinearProgressIndicator(),
          Expanded(
            child: ListView.builder(
              controller: _scroll,
              padding: const EdgeInsets.all(16),
              itemCount: _messages.length,
              itemBuilder: (context, index) {
                final message = _messages[index];
                return Align(
                  alignment: message.user
                      ? Alignment.centerRight
                      : Alignment.centerLeft,
                  child: GestureDetector(
                    onLongPress: () => _copy(message.text),
                    child: Container(
                      constraints: const BoxConstraints(maxWidth: 720),
                      margin: const EdgeInsets.only(bottom: 10),
                      padding: const EdgeInsets.symmetric(
                        horizontal: 14,
                        vertical: 10,
                      ),
                      decoration: BoxDecoration(
                        color: message.user
                            ? cs.primaryContainer
                            : cs.surfaceContainerHighest,
                        borderRadius: BorderRadius.circular(12),
                      ),
                      child: SelectableText(
                        message.text,
                        style: Theme.of(context).textTheme.bodyMedium,
                      ),
                    ),
                  ),
                );
              },
            ),
          ),
          if (_busy)
            Padding(
              padding: const EdgeInsets.only(bottom: 6),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  const SizedBox(
                    width: 14,
                    height: 14,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  ),
                  const SizedBox(width: 8),
                  Text(
                    t.aiThinking,
                    style: Theme.of(context).textTheme.bodySmall,
                  ),
                ],
              ),
            )
          else if (_usage != null || _contextSize > 0)
            Padding(
              padding: const EdgeInsets.only(bottom: 6),
              child: Text(
                _usage != null
                    ? '${t.aiTokens}: ${_usage!.inputTokens} → ${_usage!.outputTokens}'
                    : '${t.aiContext}: $_contextUsed / $_contextSize',
                textAlign: TextAlign.center,
                style: Theme.of(context).textTheme.bodySmall,
              ),
            ),
          SafeArea(
            top: false,
            child: Padding(
              padding: const EdgeInsets.all(12),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  if (_attachments.isNotEmpty)
                    Padding(
                      padding: const EdgeInsets.only(bottom: 8),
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
                    children: [
                      IconButton(
                        tooltip: t.aiAttach,
                        onPressed: _busy ? null : _pickFiles,
                        icon: const Icon(Icons.attach_file),
                      ),
                      Expanded(
                        child: TextField(
                          controller: _input,
                          decoration: InputDecoration(
                            hintText: t.aiInputHint,
                            border: const OutlineInputBorder(),
                            isDense: true,
                          ),
                          minLines: 1,
                          maxLines: 5,
                          onSubmitted: (_) => _send(),
                        ),
                      ),
                      const SizedBox(width: 8),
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
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}
