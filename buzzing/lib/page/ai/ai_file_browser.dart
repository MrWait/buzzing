import 'dart:async';

import 'package:buzzing/i18n/strings.g.dart';
import 'package:buzzing/models/idl/ai_local.pb.dart';
import 'package:buzzing/service/ai_error.dart';
import 'package:buzzing/service/ai_service.dart';
import 'package:flutter/material.dart';

/// Workspace-scoped file browser. Picking a file returns an [AttachmentRef]
/// so the composer can attach it without touching the filesystem itself.
class AiFileBrowserDialog extends StatefulWidget {
  const AiFileBrowserDialog({
    super.key,
    required this.ai,
    required this.workspace,
  });

  final AiService ai;
  final String workspace;

  @override
  State<AiFileBrowserDialog> createState() => _AiFileBrowserDialogState();
}

class _AiFileBrowserDialogState extends State<AiFileBrowserDialog> {
  String _relative = '';
  List<FsEntry> _entries = const [];
  bool _busy = false;
  String? _error;
  final _search = TextEditingController();
  Timer? _debounce;
  String _query = '';
  String _mode = 'name';
  List<FsEntry> _results = const [];
  List<FsGrepMatch> _grepMatches = const [];
  bool _truncated = false;
  bool _searching = false;

  @override
  void initState() {
    super.initState();
    _load('');
  }

  @override
  void dispose() {
    _debounce?.cancel();
    _search.dispose();
    super.dispose();
  }

  void _onQueryChanged(String value) {
    _debounce?.cancel();
    _debounce = Timer(const Duration(milliseconds: 250), () {
      _runSearch(value.trim());
    });
  }

  Future<void> _runSearch(String query) async {
    if (!mounted) return;
    if (query.isEmpty) {
      setState(() {
        _query = '';
        _results = const [];
        _grepMatches = const [];
        _truncated = false;
        _searching = false;
      });
      return;
    }
    setState(() {
      _query = query;
      _searching = true;
      _error = null;
    });
    try {
      if (_mode == 'name') {
        final result = await widget.ai.fsSearch(widget.workspace, query);
        if (!mounted) return;
        setState(() {
          _results = result.entries;
          _grepMatches = const [];
          _truncated = result.truncated;
        });
      } else {
        final result = await widget.ai.fsGrep(widget.workspace, query);
        if (!mounted) return;
        setState(() {
          _results = const [];
          _grepMatches = result.matches;
          _truncated = result.truncated;
        });
      }
    } catch (e) {
      if (!mounted) return;
      setState(() => _error = aiErrorMessage(e));
    } finally {
      if (mounted) setState(() => _searching = false);
    }
  }

  Future<void> _load(String relative) async {
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final list = await widget.ai.fsList(widget.workspace, relative);
      if (!mounted) return;
      setState(() {
        _relative = relative;
        _entries = list.entries;
        _search.clear();
        _query = '';
        _results = const [];
        _grepMatches = const [];
        _truncated = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() => _error = aiErrorMessage(e));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  String _relativeOf(String path) {
    final root = widget.workspace.endsWith('/')
        ? widget.workspace
        : '${widget.workspace}/';
    return path.startsWith(root) ? path.substring(root.length) : path;
  }

  String get _parent {
    final index = _relative.lastIndexOf('/');
    if (index < 0) return '';
    return _relative.substring(0, index);
  }

  Future<void> _pick(FsEntry entry) => _pickPath(entry.path);

  Future<void> _pickPath(String path) async {
    setState(() => _busy = true);
    try {
      final attachment = await widget.ai.attach(path);
      if (!mounted) return;
      Navigator.pop(context, attachment);
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _error = aiErrorMessage(e);
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final isGrep = _query.isNotEmpty && _mode == 'content';
    final visible = _query.isEmpty ? _entries : _results;
    final total = isGrep ? _grepMatches.length : visible.length;
    return AlertDialog(
      title: Row(
        children: [
          const Icon(Icons.folder_open, size: 20),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              _relative.isEmpty ? t.aiFiles : _relative,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
          ),
          if (_relative.isNotEmpty)
            IconButton(
              tooltip: t.aiParent,
              onPressed: _busy ? null : () => _load(_parent),
              icon: const Icon(Icons.arrow_upward),
            ),
        ],
      ),
      content: SizedBox(
        width: 560,
        height: 420,
        child: Column(
          children: [
            if (_busy) const LinearProgressIndicator(),
            if (_error != null)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 8),
                child: Text(
                  _error!,
                  style: TextStyle(color: Theme.of(context).colorScheme.error),
                ),
              ),
            TextField(
              controller: _search,
              decoration: InputDecoration(
                hintText: t.aiSearchFiles,
                prefixIcon: const Icon(Icons.search),
                isDense: true,
                border: const OutlineInputBorder(),
              ),
              onChanged: _onQueryChanged,
            ),
            const SizedBox(height: 6),
            SegmentedButton<String>(
              segments: [
                ButtonSegment(value: 'name', label: Text(t.aiSearchModeName)),
                ButtonSegment(
                  value: 'content',
                  label: Text(t.aiSearchModeContent),
                ),
              ],
              selected: {_mode},
              showSelectedIcon: false,
              onSelectionChanged: (selection) {
                setState(() => _mode = selection.first);
                if (_query.isNotEmpty) _runSearch(_query);
              },
            ),
            if (_searching) const LinearProgressIndicator(),
            if (_query.isNotEmpty && _truncated)
              Padding(
                padding: const EdgeInsets.only(top: 4),
                child: Text(
                  t.aiSearchTruncated,
                  style: Theme.of(context).textTheme.bodySmall,
                ),
              ),
            const SizedBox(height: 8),
            Expanded(
              child: (total == 0) && !_busy
                  ? Center(
                      child: Text(
                        _query.isEmpty ? t.aiEmptyDir : t.aiNoMatches,
                      ),
                    )
                  : ListView.builder(
                      itemCount: total,
                      itemBuilder: (context, index) {
                        if (isGrep) {
                          final match = _grepMatches[index];
                          return ListTile(
                            dense: true,
                            leading: const Icon(Icons.notes),
                            title: Text(
                              _relativeOf(match.path),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            ),
                            subtitle: Text(
                              'L${match.line}: ${match.preview}',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            ),
                            onTap: _busy ? null : () => _pickPath(match.path),
                          );
                        }
                        final entry = visible[index];
                        return ListTile(
                          dense: true,
                          leading: Icon(
                            entry.isDir
                                ? Icons.folder_outlined
                                : Icons.insert_drive_file_outlined,
                          ),
                          title: Text(
                            entry.name,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                          subtitle: entry.isDir
                              ? null
                              : Text(_size(entry.sizeBytes.toInt())),
                          onTap: _busy
                              ? null
                              : () => entry.isDir
                                    ? _load(_relativeOf(entry.path))
                                    : _pick(entry),
                        );
                      },
                    ),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: Text(t.cancel),
        ),
      ],
    );
  }

  String _size(int bytes) {
    if (bytes < 1024) return '$bytes B';
    if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
    return '${(bytes / 1024 / 1024).toStringAsFixed(1)} MB';
  }
}
