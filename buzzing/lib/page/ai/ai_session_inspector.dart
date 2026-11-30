import 'package:buzzing/i18n/strings.g.dart';
import 'package:buzzing/models/idl/ai_local.pb.dart';
import 'package:flutter/material.dart';

class AiToolDiff {
  AiToolDiff(this.path, this.oldText, this.newText);

  final String path;
  final String oldText;
  final String newText;

  int get removed => oldText.isEmpty ? 0 : oldText.split('\n').length;
  int get added => newText.isEmpty ? 0 : newText.split('\n').length;
}

class AiToolActivity {
  AiToolActivity({
    required this.title,
    required this.status,
    required this.output,
    this.diffs = const [],
  });

  final String title;
  final String status;
  final String output;
  final List<AiToolDiff> diffs;
}

/// Right-side session inspector: overview, changed files, tool timeline.
class AiSessionInspector extends StatefulWidget {
  const AiSessionInspector({
    super.key,
    required this.sessionId,
    required this.workspace,
    required this.title,
    required this.model,
    required this.mode,
    required this.status,
    required this.tools,
    this.usage,
    this.contextUsed = 0,
    this.contextSize = 0,
    this.onClose,
    this.onRevert,
  });

  final String sessionId;
  final String workspace;
  final String title;
  final String model;
  final String mode;
  final String status;
  final List<AiToolActivity> tools;
  final Usage? usage;
  final int contextUsed;
  final int contextSize;
  final VoidCallback? onClose;
  final ValueChanged<AiToolDiff>? onRevert;

  @override
  State<AiSessionInspector> createState() => _AiSessionInspectorState();
}

class _AiSessionInspectorState extends State<AiSessionInspector> {
  int _tab = 0;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Container(
      color: cs.surfaceContainerLow,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(14, 10, 6, 4),
            child: Row(
              children: [
                Text(
                  t.aiInspector,
                  style: Theme.of(context).textTheme.titleSmall,
                ),
                const Spacer(),
                if (widget.onClose != null)
                  IconButton(
                    visualDensity: VisualDensity.compact,
                    tooltip: t.close,
                    onPressed: widget.onClose,
                    icon: const Icon(Icons.close, size: 18),
                  ),
              ],
            ),
          ),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12),
            child: SegmentedButton<int>(
              segments: [
                ButtonSegment(value: 0, label: Text(t.aiOverview)),
                ButtonSegment(value: 1, label: Text(t.aiFilesTab)),
                ButtonSegment(value: 2, label: Text(t.aiToolsTab)),
              ],
              selected: {_tab},
              showSelectedIcon: false,
              style: const ButtonStyle(
                visualDensity: VisualDensity.compact,
                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
              ),
              onSelectionChanged: (selection) =>
                  setState(() => _tab = selection.first),
            ),
          ),
          const SizedBox(height: 6),
          Divider(height: 1, color: cs.outlineVariant),
          Expanded(
            child: switch (_tab) {
              0 => _overview(context),
              1 => _files(context),
              _ => _tools(context),
            },
          ),
        ],
      ),
    );
  }

  Widget _overview(BuildContext context) {
    final rows = <Widget>[
      _row(
        context,
        t.aiSession,
        widget.title.isEmpty ? widget.sessionId : widget.title,
      ),
      _row(context, t.aiWorkspace, widget.workspace),
      _row(context, t.aiModel, widget.model),
      _row(context, t.aiMode, widget.mode),
      _row(context, t.aiStatus, widget.status),
      _row(context, t.aiToolCount, '${widget.tools.length}'),
      if (widget.usage != null)
        _row(
          context,
          t.aiTokens,
          '${widget.usage!.inputTokens} → ${widget.usage!.outputTokens}',
        ),
      if (widget.contextSize > 0)
        _row(
          context,
          t.aiContext,
          '${widget.contextUsed} / ${widget.contextSize}',
        ),
    ];
    return ListView(
      padding: const EdgeInsets.all(14),
      children: [
        Text(t.aiSessionInfo, style: Theme.of(context).textTheme.titleSmall),
        const SizedBox(height: 10),
        ...rows,
      ],
    );
  }

  Widget _row(BuildContext context, String label, String value) {
    final cs = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            label,
            style: Theme.of(context).textTheme.labelSmall
                ?.copyWith(color: cs.outline),
          ),
          const SizedBox(height: 1),
          SelectableText(value, style: Theme.of(context).textTheme.bodySmall),
        ],
      ),
    );
  }

  List<AiToolDiff> get _allDiffs {
    final seen = <String>{};
    final diffs = <AiToolDiff>[];
    for (final tool in widget.tools) {
      for (final diff in tool.diffs) {
        if (seen.add(diff.path)) diffs.add(diff);
      }
    }
    diffs.sort((a, b) => a.path.compareTo(b.path));
    return diffs;
  }

  Widget _files(BuildContext context) {
    final diffs = _allDiffs;
    if (diffs.isEmpty) {
      return Center(child: Text(t.aiNoChanges));
    }
    final cs = Theme.of(context).colorScheme;
    return ListView.builder(
      padding: const EdgeInsets.all(10),
      itemCount: diffs.length,
      itemBuilder: (context, index) {
        final diff = diffs[index];
        return ListTile(
          dense: true,
          leading: const Icon(Icons.description_outlined, size: 18),
          title: Text(
            diff.path,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: Theme.of(context).textTheme.bodySmall,
          ),
          subtitle: Row(
            children: [
              Text('+${diff.added}', style: TextStyle(color: cs.primary)),
              const SizedBox(width: 6),
              Text('-${diff.removed}', style: TextStyle(color: cs.error)),
            ],
          ),
          trailing: widget.onRevert == null
              ? null
              : IconButton(
                  tooltip: t.aiRevert,
                  visualDensity: VisualDensity.compact,
                  icon: const Icon(Icons.undo, size: 18),
                  onPressed: () => widget.onRevert!(diff),
                ),
        );
      },
    );
  }

  Widget _tools(BuildContext context) {
    if (widget.tools.isEmpty) {
      return Center(child: Text(t.aiNoTools));
    }
    final cs = Theme.of(context).colorScheme;
    return ListView.builder(
      padding: const EdgeInsets.fromLTRB(8, 8, 8, 12),
      itemCount: widget.tools.length,
      itemBuilder: (context, index) {
        final tool = widget.tools[index];
        final color = tool.status == 'completed'
            ? cs.primary
            : tool.status == 'error'
            ? cs.error
            : cs.outline;
        return Card(
          margin: const EdgeInsets.only(bottom: 6),
          child: ExpansionTile(
            tilePadding: const EdgeInsets.symmetric(horizontal: 10),
            childrenPadding: const EdgeInsets.fromLTRB(10, 0, 10, 10),
            leading: Container(
              width: 8,
              height: 8,
              decoration: BoxDecoration(color: color, shape: BoxShape.circle),
            ),
            title: Text(
              tool.title,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: Theme.of(context).textTheme.bodySmall,
            ),
            subtitle: Text(
              tool.status,
              style: Theme.of(context).textTheme.labelSmall,
            ),
            children: [
              if (tool.output.isNotEmpty)
                Align(
                  alignment: Alignment.centerLeft,
                  child: SelectableText(
                    tool.output,
                    style: const TextStyle(
                      fontFamily: 'monospace',
                      fontSize: 12,
                    ),
                  ),
                )
              else
                const SizedBox.shrink(),
            ],
          ),
        );
      },
    );
  }
}
